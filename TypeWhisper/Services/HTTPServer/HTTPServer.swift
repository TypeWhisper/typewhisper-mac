import Foundation
import Network

enum HTTPServerError: LocalizedError, Equatable {
    case portInUse(UInt16)
    case listenerFailed(String)

    var errorDescription: String? {
        switch self {
        case .portInUse(let port):
            return localizedAppText(
                "Port \(String(port)) is already in use.",
                de: "Port \(String(port)) ist bereits belegt.",
                ja: "ポート \(String(port)) はすでに使用されています。",
                zh: "端口 \(String(port)) 已被占用。",
                es: "El puerto \(String(port)) ya está en uso.",
                ru: "Порт \(String(port)) уже занят."
            )
        case .listenerFailed(let reason):
            return reason
        }
    }
}

/// One client connection. Everything except `connection` is only used on the
/// server queue.
private final class HTTPConnectionState: @unchecked Sendable {
    enum Phase {
        /// Waiting for the complete request line and headers.
        case head
        /// The headers were accepted; the body is arriving.
        case body
        /// The request is with its handler.
        case routing
        /// A response is on its way out.
        case closing
    }

    let connection: NWConnection
    var phase = Phase.head
    /// Header bytes while in `.head`, then only the body. Appending in place
    /// keeps the buffer unique, so a large upload is not copied again for
    /// every chunk that arrives.
    var buffer = Data()
    var searchedBytes = 0
    var head: HTTPRequestHead?
    var deadline: DispatchWorkItem?

    init(connection: NWConnection) {
        self.connection = connection
    }

    var id: ObjectIdentifier { ObjectIdentifier(connection) }
}

final class HTTPServer: @unchecked Sendable {
    /// Connections whose headers are not accepted yet. They cost nothing to
    /// open, so the oldest one makes room when the limit is reached; a real
    /// client sends its headers right away and is not affected.
    static let maxPendingConnections = 16
    /// Requests that passed the header checks and are uploading or running.
    static let maxActiveRequests = 32

    private let router: APIRouter
    /// Guarded by `activeWork`, like `generation`.
    private var listener: NWListener?
    /// Changes on every start and stop, so a listener that was replaced or
    /// stopped cannot report over the current one.
    private var generation = 0
    private let serverQueue = DispatchQueue(label: "com.typewhisper.httpserver")
    private let activeWork = NSLock()
    private var connections: [ObjectIdentifier: HTTPConnectionState] = [:]
    /// Connections still in the header phase, oldest first.
    private var pendingConnections: [ObjectIdentifier] = []
    private var activeRequests: Set<ObjectIdentifier> = []
    private var activeRouteTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    /// Time a client has to send its complete headers.
    var headerTimeout: TimeInterval = 10
    /// Longest pause between two pieces of a body.
    var bodyIdleTimeout: TimeInterval = 30
    /// Time a refused client gets to stop sending and read the response.
    var lingerTimeout: TimeInterval = 5

    /// Called when a listener fails after the server started. The server is
    /// stopped by then.
    var onUnexpectedStop: (() -> Void)?

    init(router: APIRouter) {
        self.router = router
    }

    /// True from the start of `start(port:)` until `stop()` or a failure.
    var isListening: Bool {
        activeWork.withLock { listener != nil }
    }

    /// The port the server listens on, also when it was started with port 0.
    var port: UInt16? {
        activeWork.withLock { listener?.port?.rawValue }
    }

    /// Listens on 127.0.0.1 and returns once the port is bound, so a caller
    /// can rely on this server answering there. Throws if the port is taken.
    func start(port: UInt16) async throws {
        stop()
        let generation = activeWork.withLock {
            self.generation += 1
            return self.generation
        }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let started = RemoteLinkResumeOnce(continuation)
            let wasReady = RemoteLinkLockedValue(false)
            listener.stateUpdateHandler = { [weak self] state in
                let failure: Error
                switch state {
                case .ready:
                    wasReady.set(true)
                    started.resume(with: .success(()))
                    return
                case .failed(.posix(.EADDRINUSE)), .waiting(.posix(.EADDRINUSE)):
                    failure = HTTPServerError.portInUse(port)
                case .failed(let error), .waiting(let error):
                    failure = HTTPServerError.listenerFailed(error.localizedDescription)
                case .cancelled:
                    failure = CancellationError()
                default:
                    return
                }
                listener.cancel()
                if !started.resume(with: .failure(failure)), wasReady.get() {
                    // The listener was ready and stopped on its own.
                    self?.listenerStopped(generation: generation)
                } else {
                    self?.stop(generation: generation)
                }
            }
            let isCurrent = activeWork.withLock {
                guard self.generation == generation else { return false }
                self.listener = listener
                return true
            }
            guard isCurrent else {
                started.resume(with: .failure(CancellationError()))
                return
            }
            listener.start(queue: serverQueue)
        }
    }

    private func listenerStopped(generation: Int) {
        guard stop(generation: generation) else { return }
        onUnexpectedStop?()
    }

    func stop() {
        stop(generation: nil)
    }

    /// With a generation, stops only if that start is still the current one.
    @discardableResult
    private func stop(generation: Int?) -> Bool {
        let (isCurrent, stopped): (Bool, NWListener?) = activeWork.withLock {
            guard generation == nil || generation == self.generation else { return (false, nil) }
            self.generation += 1
            defer { listener = nil }
            return (true, listener)
        }
        stopped?.cancel()
        return isCurrent
    }

    /// Stops accepting requests and aborts the ones already accepted, so no
    /// request can write an upload to disk afterwards.
    func stopAndCancelActiveRequests() {
        stop()
        activeWork.lock()
        let open = Array(connections.values)
        let tasks = Array(activeRouteTasks.values)
        connections.removeAll()
        pendingConnections.removeAll()
        activeRequests.removeAll()
        activeRouteTasks.removeAll()
        activeWork.unlock()
        tasks.forEach { $0.cancel() }
        open.forEach { $0.connection.cancel() }
    }

    // MARK: - Connections

    private func handleConnection(_ connection: NWConnection) {
        let state = HTTPConnectionState(connection: connection)
        activeWork.lock()
        let evicted = pendingConnections.count >= Self.maxPendingConnections
            ? connections[pendingConnections[0]]
            : nil
        connections[state.id] = state
        pendingConnections.append(state.id)
        activeWork.unlock()
        if let evicted {
            close(evicted)
        }

        connection.start(queue: serverQueue)
        armDeadline(for: state, after: headerTimeout)
        receive(on: state)
    }

    private func receive(on state: HTTPConnectionState) {
        state.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else {
                state.connection.cancel()
                return
            }
            // A deadline or an eviction may have answered in the meantime.
            guard state.phase == .head || state.phase == .body else { return }
            guard error == nil else {
                self.close(state)
                return
            }

            if let content {
                state.buffer.append(content)
            }
            if state.phase == .head {
                self.readHead(of: state, isComplete: isComplete)
            } else {
                self.readBody(of: state, isComplete: isComplete)
            }
        }
    }

    /// Looks for the end of the headers and decides from them alone whether
    /// the request may continue. Nothing beyond `maxHeaderSize` is buffered
    /// for a request that has not passed these checks.
    private func readHead(of state: HTTPConnectionState, isComplete: Bool) {
        let headerEnd: Int?
        do {
            headerEnd = try HTTPRequestParser.headerEnd(in: state.buffer, searchedBytes: state.searchedBytes)
        } catch {
            respond(.error(status: 431, message: "Request headers too large"), to: state)
            return
        }
        guard let headerEnd else {
            state.searchedBytes = state.buffer.count
            if isComplete {
                respond(.error(status: 400, message: "Incomplete request"), to: state)
            } else {
                receive(on: state)
            }
            return
        }

        let head: HTTPRequestHead
        do {
            head = try HTTPRequestParser.parseHead(state.buffer.prefix(headerEnd))
        } catch HTTPParseError.bodyTooLarge {
            respond(
                .error(status: 413, message: "Payload too large. Maximum request body size is 256 MiB."),
                to: state
            )
            return
        } catch {
            respond(.error(status: 400, message: "Malformed request"), to: state)
            return
        }
        state.buffer.removeSubrange(..<(headerEnd + 4))

        switch router.admission(for: head) {
        case .respond(let response):
            respond(response, to: state, unreadBodyBytes: head.contentLength - state.buffer.count)
        case .readBody:
            guard admit(state) else {
                respond(
                    .error(status: 503, message: "Too many requests in progress"),
                    to: state,
                    unreadBodyBytes: head.contentLength - state.buffer.count
                )
                return
            }
            state.head = head
            state.phase = .body
            // One allocation for the body instead of regrowing it while it arrives.
            state.buffer.reserveCapacity(head.contentLength)
            if head.headers["expect"]?.lowercased() == "100-continue", state.buffer.count < head.contentLength {
                state.connection.send(
                    content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                    completion: .contentProcessed { _ in }
                )
            }
            readBody(of: state, isComplete: isComplete)
        }
    }

    private func readBody(of state: HTTPConnectionState, isComplete: Bool) {
        guard let head = state.head else { return }
        guard state.buffer.count >= head.contentLength else {
            if isComplete {
                respond(.error(status: 400, message: "Incomplete request"), to: state)
            } else {
                armDeadline(for: state, after: bodyIdleTimeout)
                receive(on: state)
            }
            return
        }

        state.deadline?.cancel()
        state.deadline = nil
        state.phase = .routing
        var body = state.buffer
        state.buffer = Data()
        if body.count > head.contentLength {
            body.removeLast(body.count - head.contentLength)
        }
        let request = HTTPRequest(head: head, body: body)
        let router = self.router
        let serverQueue = self.serverQueue
        let task = Task {
            let response = await router.route(request)
            serverQueue.async {
                self.respond(response, to: state)
            }
        }
        activeWork.lock()
        // Only while the connection is still tracked: a stop that cancels
        // active requests may have run in between.
        let isTracked = connections[state.id] != nil
        if isTracked {
            activeRouteTasks[state.id] = task
        }
        activeWork.unlock()
        if !isTracked {
            task.cancel()
        }
    }

    /// Moves a connection from the header phase to the active requests.
    private func admit(_ state: HTTPConnectionState) -> Bool {
        activeWork.lock()
        defer { activeWork.unlock() }
        guard connections[state.id] != nil, activeRequests.count < Self.maxActiveRequests else { return false }
        pendingConnections.removeAll { $0 == state.id }
        activeRequests.insert(state.id)
        return true
    }

    private func armDeadline(for state: HTTPConnectionState, after timeout: TimeInterval) {
        state.deadline?.cancel()
        let deadline = DispatchWorkItem { [weak self, weak state] in
            guard let self, let state, state.phase == .head || state.phase == .body else { return }
            self.respond(.error(status: 408, message: "Request timed out"), to: state)
        }
        state.deadline = deadline
        serverQueue.asyncAfter(deadline: .now() + timeout, execute: deadline)
    }

    /// Sends the response and closes the connection. `unreadBodyBytes` is the
    /// part of the body the client may still be sending: closing while it
    /// arrives would reset the connection before the client reads the
    /// response, so that much is read and dropped first, for a short time.
    private func respond(_ response: HTTPResponse, to state: HTTPConnectionState, unreadBodyBytes: Int = 0) {
        guard state.phase != .closing else { return }
        state.phase = .closing
        state.deadline?.cancel()
        state.deadline = nil
        state.buffer = Data()
        state.connection.send(content: response.serialized(), completion: .contentProcessed { [state] error in
            guard error == nil, unreadBodyBytes > 0 else {
                self.close(state)
                return
            }
            let deadline = DispatchWorkItem { [weak state] in
                guard let state else { return }
                self.close(state)
            }
            state.deadline = deadline
            self.serverQueue.asyncAfter(deadline: .now() + self.lingerTimeout, execute: deadline)
            self.discard(unreadBodyBytes, from: state)
        })
    }

    private func discard(_ remaining: Int, from state: HTTPConnectionState) {
        state.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, isComplete, error in
            let left = remaining - (content?.count ?? 0)
            guard error == nil, !isComplete, left > 0 else {
                self.close(state)
                return
            }
            self.discard(left, from: state)
        }
    }

    private func close(_ state: HTTPConnectionState) {
        state.phase = .closing
        state.deadline?.cancel()
        state.deadline = nil
        state.buffer = Data()
        state.connection.cancel()
        activeWork.lock()
        connections[state.id] = nil
        pendingConnections.removeAll { $0 == state.id }
        activeRequests.remove(state.id)
        activeRouteTasks[state.id] = nil
        activeWork.unlock()
    }
}
