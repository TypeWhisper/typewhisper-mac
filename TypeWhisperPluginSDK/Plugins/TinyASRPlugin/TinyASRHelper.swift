import Darwin
import Foundation
import os

/// The helper program in a process of its own. It holds the recognition library; this side only
/// writes requests and audio to its standard input and reads JSON lines from its standard output.
/// `Vendor/TinyASRHelper/PROTOCOL.md` describes both.
///
/// The process lives as long as something refers to this object. It also ends when the app does,
/// however that happens, because the end of its standard input ends it.
final class TinyASRHelper: @unchecked Sendable {
    struct Reply: Decodable {
        struct Word: Decodable {
            let text: String
            let start: Double
            let end: Double
            let join: Bool?

            var recognized: RecognizedWord {
                RecognizedWord(text: text, start: start, end: end, joinsPrevious: join ?? false)
            }
        }

        struct Event: Decodable {
            let type: String
            let words: [Word]?
            let open: [Word]?
            let tail: [Word]?
        }

        struct Detected: Decodable {
            let language: String
            let probability: Double
        }

        struct Failure: Decodable {
            let code: String
            let message: String
        }

        let id: UInt64
        let languages: [String]?
        let words: [Word]?
        let events: [Event]?
        let speech: Double?
        let detected: Detected?
        let error: Failure?
    }

    /// A request without its audio. The names are the ones of the protocol.
    private struct Request: Encodable {
        var op: String
        var id: UInt64?
        var handle: UInt64?
        var model: Model?
        var vad: String?
        var threads: Int?
        var session: UInt64?
        var detector: UInt64?
        var language: String?
        var mode: String?
        var terms: [String]?
        var candidates: [String]?
        var samples: Int?

        enum Model: Encodable {
            case path(String)
            case handle(UInt64)

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .path(let path): try container.encode(path)
                case .handle(let handle): try container.encode(handle)
                }
            }
        }
    }

    enum SessionMode: String {
        case live, file
    }

    private struct Hello: Decodable {
        let `protocol`: Int
    }

    private struct Pending {
        let session: UInt64?
        let continuation: CheckedContinuation<Reply, Error>
    }

    private struct State {
        var isRunning = true
        var lastId: UInt64 = 0
        var pending: [UInt64: Pending] = [:]
        var sessions: Set<UInt64> = []
    }

    private static let protocolVersion = 1
    private static let logger = Logger(subsystem: TinyASRPlugin.pluginId, category: "Helper")

    let processIdentifier: pid_t
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let input: Input

    /// Starts the process. Blocks for a few milliseconds.
    init(executable: URL) throws(SpeechEngineError) {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = []
        process.environment = [:]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .userInitiated
        // Another child process of the app must not keep the pipes open after the app ended.
        let ends = [input.fileHandleForWriting.fileDescriptor, output.fileHandleForReading.fileDescriptor]
        ends.forEach { _ = fcntl($0, F_SETFD, FD_CLOEXEC) }
        do {
            try process.run()
        } catch {
            Self.logger.error("The helper could not be started: \(error.localizedDescription, privacy: .public)")
            throw .engineStopped
        }
        processIdentifier = process.processIdentifier
        self.input = Input(input.fileHandleForWriting)
        Thread.detachNewThread { [weak self] in
            Self.read(output.fileHandleForReading) { line in self?.receive(line) }
            self?.stopped()
            process.waitUntilExit()
            Self.logger.info("The helper ended with status \(process.terminationStatus)")
        }
    }

    var isRunning: Bool { state.withLock { $0.isRunning } }
    /// Requests without an answer, for tests.
    var waitingRequestCount: Int { state.withLock { $0.pending.count } }

    // MARK: - Requests

    /// Returns the handle of the model and its languages.
    func loadModel(recognizer: URL, voiceActivity: URL, threads: Int) async throws -> (handle: UInt64, languages: [String]) {
        let reply = try await send(Request(
            op: "load", model: .path(recognizer.path), vad: voiceActivity.path, threads: threads
        ))
        return (reply.id, reply.languages ?? [])
    }

    func loadDetector(model: URL, voiceActivity: URL, threads: Int) async throws -> UInt64 {
        try await send(Request(
            op: "loadDetector", model: .path(model.path), vad: voiceActivity.path, threads: threads
        )).id
    }

    func openSession(
        model: UInt64, language: String, terms: [String], mode: SessionMode
    ) async throws -> UInt64 {
        try await send(
            Request(
                op: "open", model: .handle(model), language: language, mode: mode.rawValue,
                terms: terms.isEmpty ? nil : terms
            ),
            opensSession: true
        ).id
    }

    func push(_ samples: ArraySlice<Float>, to session: UInt64) async throws -> Reply {
        try await send(Request(op: "push", session: session), samples: samples)
    }

    func finish(_ session: UInt64) async throws -> Reply {
        try await send(Request(op: "finish", session: session))
    }

    func speechDuration(in samples: ArraySlice<Float>, detector: UInt64) async throws -> Double {
        try await send(Request(op: "speech", detector: detector), samples: samples).speech ?? 0
    }

    func detect(
        in samples: ArraySlice<Float>, among candidates: [String], detector: UInt64
    ) async throws -> Reply.Detected? {
        try await send(Request(op: "detect", detector: detector, candidates: candidates), samples: samples).detected
    }

    /// Frees a model, detector or session. Requests of a session that still wait for their answer
    /// end with a `CancellationError`.
    func close(_ handle: UInt64) {
        let waiting = state.withLock { state in
            state.sessions.remove(handle)
            let waiting = state.pending.filter { $0.value.session == handle }
            waiting.keys.forEach { state.pending[$0] = nil }
            if state.isRunning { write(Request(op: "close", handle: handle), samples: []) }
            return waiting.values.map(\.continuation)
        }
        waiting.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func send(
        _ request: Request, samples: ArraySlice<Float> = [], opensSession: Bool = false
    ) async throws -> Reply {
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Reply, Error>) in
            let failure: (any Error)? = state.withLock { state in
                guard state.isRunning else { return SpeechEngineError.engineStopped }
                if let session = request.session, !state.sessions.contains(session) { return CancellationError() }
                state.lastId += 1
                let id = state.lastId
                if opensSession { state.sessions.insert(id) }
                state.pending[id] = Pending(session: opensSession ? id : request.session, continuation: continuation)
                var request = request
                request.id = id
                if request.op == "push" || request.op == "speech" || request.op == "detect" { request.samples = samples.count }
                // Under the lock, so requests are written in the order of their numbers.
                write(request, samples: samples)
                return nil
            }
            if let failure { continuation.resume(throwing: failure) }
        }
        guard let failure = reply.error else { return reply }
        switch failure.code {
        case "load": throw SpeechEngineError.loadFailed(failure.message)
        case "language": throw SpeechEngineError.unsupportedLanguage(request.language ?? "")
        default: throw SpeechEngineError.invalidOutput
        }
    }

    private func write(_ request: Request, samples: ArraySlice<Float>) {
        guard var data = try? JSONEncoder().encode(request) else { return }
        data.append(0x0a)
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        input.write(data)
    }

    // MARK: - Answers

    private func receive(_ line: Data) {
        let decoder = JSONDecoder()
        guard let reply = try? decoder.decode(Reply.self, from: line) else {
            // The first line tells the version.
            if (try? decoder.decode(Hello.self, from: line))?.protocol != Self.protocolVersion {
                Self.logger.error("The helper speaks another protocol")
                kill(processIdentifier, SIGKILL)
            }
            return
        }
        let pending = state.withLock { state in
            if reply.error != nil { state.sessions.remove(reply.id) }
            return state.pending.removeValue(forKey: reply.id)
        }
        pending?.continuation.resume(returning: reply)
    }

    private func stopped() {
        let pending = state.withLock { state in
            state.isRunning = false
            state.sessions = []
            defer { state.pending = [:] }
            return state.pending.values.map(\.continuation)
        }
        pending.forEach { $0.resume(throwing: SpeechEngineError.engineStopped) }
    }

    /// Hands over every line until the other end closes.
    private static func read(_ handle: FileHandle, _ onLine: (Data) -> Void) {
        var rest = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            rest.append(contentsOf: buffer[..<count])
            while let end = rest.firstIndex(of: 0x0a) {
                onLine(rest[rest.startIndex..<end])
                rest.removeSubrange(rest.startIndex...end)
            }
        }
    }
}

/// Writes in the background, so a caller never waits for the pipe. Closes it with the last
/// reference, after everything was written.
private final class Input: @unchecked Sendable {
    private let handle: FileHandle
    private let queue = DispatchQueue(label: "com.typewhisper.tinyasr.helper-input", qos: .userInitiated)

    init(_ handle: FileHandle) {
        self.handle = handle
        // Writing to a process that is gone is an error, not a signal that ends the app.
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    deinit { try? handle.close() }

    func write(_ data: Data) {
        queue.async { [self] in
            data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(handle.fileDescriptor, bytes.baseAddress! + offset, bytes.count - offset)
                    if count < 0, errno == EINTR { continue }
                    // The reading side notices the end of the process and fails what is waiting.
                    guard count > 0 else { return }
                    offset += count
                }
            }
        }
    }
}
