import Foundation
import Network

/// Plays fixed Realtime transcription events over a local WebSocket.
@_spi(Testing) public final class PluginTestRealtimeServer: @unchecked Sendable {
    public struct Event: Sendable {
        let json: String
        let delay: Duration

        /// `type` is written without the prefix of the event family.
        public init(_ type: String, item: String? = nil, _ fields: [String: String] = [:], after delay: Duration = .zero) {
            let prefix = switch type {
            case "delta", "completed": "conversation.item.input_audio_transcription."
            case "committed", "speech_started", "speech_stopped": "input_audio_buffer."
            default: ""
            }
            var event = fields
            event["type"] = prefix + type
            event["item_id"] = item
            json = String(decoding: (try? JSONEncoder().encode(event)) ?? Data(), as: UTF8.self)
            self.delay = delay
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "PluginTestRealtimeServer")
    private let onAudio: [Event]
    private let onCommit: [Event]
    // Used on `queue` only.
    private var connections: [NWConnection] = []

    /// Answers the first audio of a session with `onAudio` and the commit with `onCommit`.
    public init(onAudio: [Event] = [], onCommit: [Event]) throws {
        self.onAudio = onAudio
        self.onCommit = onCommit
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
    }

    /// The port on 127.0.0.1.
    public func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connections.append(connection)
            connection.start(queue: queue)
            receive(on: connection, heardAudio: false)
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    public func stop() {
        queue.async { self.connections.forEach { $0.cancel() } }
        listener.cancel()
    }

    private func receive(on connection: NWConnection, heardAudio: Bool) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            var heardAudio = heardAudio
            let event = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            switch event?["type"] as? String {
            case "session.update":
                send([Event("session.updated")], to: connection)
            case "input_audio_buffer.append" where !heardAudio:
                heardAudio = true
                send(onAudio, to: connection)
            case "input_audio_buffer.commit":
                send(onCommit, to: connection)
            default:
                break
            }
            receive(on: connection, heardAudio: heardAudio)
        }
    }

    private func send(_ events: [Event], to connection: NWConnection) {
        for event in events {
            let context = NWConnection.ContentContext(
                identifier: "text",
                metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
            )
            let send = {
                connection.send(
                    content: Data(event.json.utf8), contentContext: context, completion: .contentProcessed { _ in }
                )
            }
            if event.delay == .zero {
                send()
            } else {
                let milliseconds = Int(event.delay / .milliseconds(1))
                queue.asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: send)
            }
        }
    }
}
