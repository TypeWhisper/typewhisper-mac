import Foundation
import Network
import os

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
    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "com.typewhisper.httpserver")
    /// Increases with every start and stop. A listener reports its state only while its
    /// generation is current, so a replaced listener cannot report on behalf of the new one.
    private let listenerGeneration = OSAllocatedUnfairLock(initialState: 0)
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

    var onStateChange: ((Bool) -> Void)?

    init(router: APIRouter) {
        self.router = router
    }

    func start(port: UInt16) throws {
        stop()

        let nwPort = NWEndpoint.Port(rawValue: port)!
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        let newListener = try NWListener(using: params)
        let generation = listenerGeneration.withLock { value in
            value += 1
            return value
        }

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self, self.listenerGeneration.withLock({ $0 }) == generation else { return }
            switch state {
            case .ready:
                self.onStateChange?(true)
            case .failed, .cancelled:
                self.onStateChange?(false)
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }

        newListener.start(queue: serverQueue)
        self.listener = newListener
    }

    /// A stopped listener reports `.cancelled` later on the server queue. It must not reach
    /// `onStateChange`, or a restart could see the old listener's stop after the new one is
    /// ready and remove the new server's discovery files.
    func stop() {
        listenerGeneration.withLock { $0 += 1 }
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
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
        state.connection.send(content: response.serialized(), completion: .contentProcessed { error in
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
