import Foundation
import Network
import os

/// Bytes received so far on one connection. Only used on the server queue.
/// Appending through a reference keeps the buffer unique, so a large upload is
/// not copied again for every chunk that arrives.
private final class ReceiveBuffer: @unchecked Sendable {
    var data = Data()
    /// The length of the whole request once its header arrived. Until that many
    /// bytes are here, chunks are appended without parsing the header again.
    var expectedLength: Int?
}

final class HTTPServer: @unchecked Sendable {
    private let router: APIRouter
    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "com.typewhisper.httpserver")
    /// Increases with every start and stop. A listener reports its state only while its
    /// generation is current, so a replaced listener cannot report on behalf of the new one.
    private let listenerGeneration = OSAllocatedUnfairLock(initialState: 0)
    private let activeWork = NSLock()
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var activeRouteTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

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
        let connections = Array(activeConnections.values)
        let tasks = Array(activeRouteTasks.values)
        activeConnections.removeAll()
        activeRouteTasks.removeAll()
        activeWork.unlock()
        tasks.forEach { $0.cancel() }
        connections.forEach { $0.cancel() }
    }

    private func handleConnection(_ connection: NWConnection) {
        activeWork.lock()
        activeConnections[ObjectIdentifier(connection)] = connection
        activeWork.unlock()
        connection.start(queue: serverQueue)
        receiveData(on: connection, buffer: ReceiveBuffer())
    }

    private func receiveData(on connection: NWConnection, buffer: ReceiveBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            if let content {
                buffer.data.append(content)
            }

            // Guard against oversized requests before parsing
            if buffer.data.count > HTTPRequestParser.maxBodySize + 8192 {
                let response = HTTPResponse.error(status: 413, message: "Payload too large")
                self.send(response, on: connection)
                return
            }

            if let expectedLength = buffer.expectedLength,
               buffer.data.count < expectedLength,
               !isComplete, error == nil {
                self.receiveData(on: connection, buffer: buffer)
                return
            }

            do {
                let request = try HTTPRequestParser.parse(buffer.data)
                let router = self.router
                let task = Task {
                    let response = await router.route(request)
                    self.send(response, on: connection)
                }
                self.activeWork.lock()
                self.activeRouteTasks[ObjectIdentifier(connection)] = task
                self.activeWork.unlock()
            } catch HTTPParseError.incomplete {
                if isComplete || error != nil {
                    let response = HTTPResponse.error(status: 400, message: "Incomplete request")
                    self.send(response, on: connection)
                } else {
                    if buffer.expectedLength == nil,
                       let expectedLength = HTTPRequestParser.expectedLength(of: buffer.data) {
                        buffer.expectedLength = expectedLength
                        // One allocation for the body instead of regrowing it while it arrives.
                        buffer.data.reserveCapacity(expectedLength)
                    }
                    self.receiveData(on: connection, buffer: buffer)
                }
            } catch HTTPParseError.bodyTooLarge {
                let response = HTTPResponse.error(status: 413, message: "Payload too large. Maximum request body size is 256 MiB.")
                self.send(response, on: connection)
            } catch {
                let response = HTTPResponse.error(status: 400, message: "Malformed request")
                self.send(response, on: connection)
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        let data = response.serialized()
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            connection.cancel()
            guard let self else { return }
            self.activeWork.lock()
            self.activeConnections[ObjectIdentifier(connection)] = nil
            self.activeRouteTasks[ObjectIdentifier(connection)] = nil
            self.activeWork.unlock()
        })
    }
}
