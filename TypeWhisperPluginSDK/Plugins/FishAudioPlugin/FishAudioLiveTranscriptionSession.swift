import Foundation
import os
import TypeWhisperPluginSDK

/// The WebSocket a live session talks to, so tests can play the server.
protocol FishAudioLiveSocket: Sendable {
    func send(_ data: Data) async throws
    /// The next binary message; throws once the socket is closed.
    func receive() async throws -> Data
    func close()
}

/// Fish Audio answered the WebSocket upgrade with an HTTP error instead of
/// opening the session: 401 for a wrong key, 402 without API credit, 429 at the
/// account's limit of parallel sessions or when the service is at capacity.
struct FishAudioUpgradeRefusal: Error, Equatable {
    let statusCode: Int
    /// The `X-Fish-Error-Code` header, such as `insufficient_balance`.
    let errorCode: String?
    /// The `x-request-id` header. Fish Audio assigns one only once the account
    /// passed its checks, so a 429 with it means the service is at capacity and
    /// a 429 without it the account's limit of parallel sessions.
    var requestId: String? = nil
}

/// Fish Audio refused the session settings (`invalid_config`).
struct FishAudioConfigRejection: Error, Equatable {
    let message: String
}

final class URLSessionFishAudioLiveSocket: FishAudioLiveSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        task = URLSession.shared.webSocketTask(with: request)
        task.resume()
    }

    func send(_ data: Data) async throws {
        do {
            try await task.send(.data(data))
        } catch {
            throw upgradeRefusal ?? error
        }
    }

    func receive() async throws -> Data {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                throw upgradeRefusal ?? error
            }
            switch message {
            case .data(let data):
                return data
            case .string:
                // Fish Audio sends MessagePack in binary frames only.
                continue
            @unknown default:
                continue
            }
        }
    }

    func close() {
        // `receive()` ignores task cancellation; only closing the socket ends it.
        task.cancel(with: .normalClosure, reason: nil)
    }

    /// The HTTP answer of a refused upgrade, which URLSession reports only as a
    /// bad server response.
    private var upgradeRefusal: FishAudioUpgradeRefusal? {
        guard let response = task.response as? HTTPURLResponse,
              response.statusCode >= 400 else {
            return nil
        }
        return FishAudioUpgradeRefusal(
            statusCode: response.statusCode,
            errorCode: response.value(forHTTPHeaderField: "X-Fish-Error-Code"),
            requestId: response.value(forHTTPHeaderField: "x-request-id")
        )
    }
}

/// Streams a dictation to Fish Audio's Transcribe Stream 2 while it is recorded.
///
/// Every message is a MessagePack map in a binary frame. The session sends
/// `config` with manual turn detection (the turn ends when the recording does)
/// and waits for `session_started` before any audio. Audio goes out as 16 kHz
/// PCM16 in `audio` messages of 100 ms. `draft` holds the live text of the open
/// turn, `committed` the final text of a turn. When the recording stops, the
/// session sends `audio_done` and waits for `session_done`, which follows the
/// last `committed` (0.2 s after the stop in our tests).
/// https://docs.fish.audio/api-reference/endpoint/websocket/asr-realtime
actor FishAudioLiveTranscriptionSession: LiveTranscriptionSession {
    static let sampleRate = 16_000
    static let chunkSampleCount = sampleRate / 10
    static let startTimeout: Duration = .seconds(10)
    /// A turn of up to a minute gets a final pass after `audio_done`.
    static let finishTimeout: Duration = .seconds(15)

    private static let logger = Logger(subsystem: "com.typewhisper.fish-audio", category: "LiveSession")

    private let socket: any FishAudioLiveSocket
    private let pinnedLanguage: String?
    private let onProgress: @Sendable (String) -> Bool
    /// Ends when the session stops reading, which tests wait for.
    private(set) var receiveTask: Task<Void, Never>?

    private var isStarted = false
    private var isDone = false
    private var isClosed = false
    private var isCancelled = false
    private var failure: Error?
    private var pendingSamples: [Float] = []
    private var committed: [Int: String] = [:]
    private var drafts: [Int: String] = [:]
    private var detectedLanguage: String?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init(
        socket: any FishAudioLiveSocket,
        pinnedLanguage: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) {
        self.socket = socket
        self.pinnedLanguage = pinnedLanguage
        self.onProgress = onProgress
    }

    /// Opens the session and returns once Fish Audio started it, so a wrong key,
    /// missing credit or refused settings fail here instead of during the
    /// recording.
    static func connect(
        socket: any FishAudioLiveSocket,
        request: FishAudioStreamRequest,
        startTimeout: Duration = startTimeout,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> FishAudioLiveTranscriptionSession {
        let session = FishAudioLiveTranscriptionSession(
            socket: socket,
            pinnedLanguage: request.languageHints.count == 1 ? request.languageHints[0] : nil,
            onProgress: onProgress
        )
        await session.startReceiving()
        try await withTaskCancellationHandler {
            try await session.start(config: request.config, timeout: startTimeout)
        } onCancel: {
            socket.close()
        }
        return session
    }

    /// The final text of every committed turn and the draft of the open one, in
    /// turn order.
    var currentText: String {
        let turns = Set(committed.keys).union(drafts.keys).sorted()
        return Self.joinedText(turns.compactMap { committed[$0] ?? drafts[$0] })
    }

    /// Joins turn texts with a space, except between Chinese or Japanese
    /// characters, which are written without spaces.
    static func joinedText(_ texts: [String]) -> String {
        var joined = ""
        for text in texts where !text.isEmpty {
            if let last = joined.last, let first = text.first,
               !(isWrittenWithoutSpaces(last) && isWrittenWithoutSpaces(first)) {
                joined += " "
            }
            joined += text
        }
        return joined
    }

    /// Chinese and Japanese put no spaces between words or after their
    /// punctuation. Korean does, so Hangul is not included.
    private static func isWrittenWithoutSpaces(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x303F, // CJK symbols and punctuation
             0x3040...0x30FF, // Hiragana and Katakana
             0x3400...0x4DBF, // CJK extension A
             0x4E00...0x9FFF, // CJK ideographs
             0xF900...0xFAFF, // CJK compatibility ideographs
             0xFF00...0xFFEF, // Halfwidth and fullwidth forms
             0x20000...0x323AF: // CJK extensions B to H
            return true
        default:
            return false
        }
    }

    func appendAudio(samples: [Float]) async throws {
        try throwIfEnded()
        guard !samples.isEmpty else { return }
        pendingSamples.append(contentsOf: samples)
        try await sendPendingAudio(flush: false)
    }

    func finish() async throws -> PluginTranscriptionResult {
        do {
            try throwIfEnded()
            try await sendPendingAudio(flush: true)
            try await send(["type": "audio_done"])
        } catch {
            close()
            throw error
        }

        let isComplete = await wait(timeout: Self.finishTimeout) { $0.isDone }
        close()
        guard isComplete else {
            // Without `session_done` the end of the speech may be missing;
            // TypeWhisper then transcribes the whole recording instead.
            throw failure ?? PluginTranscriptionError.apiError("Fish Audio did not finish the live transcript")
        }
        Self.logger.info("Live session finished")
        return PluginTranscriptionResult(
            text: currentText,
            detectedLanguage: detectedLanguage ?? pinnedLanguage
        )
    }

    func cancel() async {
        guard !isCancelled else { return }
        isCancelled = true
        pendingSamples = []
        close()
        Self.logger.info("Live session cancelled")
    }

    // MARK: Sending

    private func start(config: MessagePackValue, timeout: Duration) async throws {
        do {
            try await send(config)
        } catch {
            // `connect` throws, so no caller is left to close the socket.
            close()
            throw error
        }
        guard await wait(timeout: timeout, until: { $0.isStarted }) else {
            close()
            if Task.isCancelled { throw CancellationError() }
            throw failure ?? PluginTranscriptionError.networkError("Fish Audio live session did not start")
        }
        // The session may have failed between `session_started` and this check.
        if let failure {
            close()
            throw failure
        }
    }

    /// Sends buffered audio in 100 ms messages; `flush` also sends the rest.
    private func sendPendingAudio(flush: Bool) async throws {
        while pendingSamples.count >= Self.chunkSampleCount || (flush && !pendingSamples.isEmpty) {
            let count = min(pendingSamples.count, Self.chunkSampleCount)
            let chunk = Array(pendingSamples.prefix(count))
            pendingSamples.removeFirst(count)
            try await send(Self.audioMessage(chunk))
        }
    }

    static func audioMessage(_ samples: [Float]) -> MessagePackValue {
        ["type": "audio", "data": .binary(pcm16(samples))]
    }

    private func send(_ message: MessagePackValue) async throws {
        do {
            try await socket.send(try MessagePack.encode(message))
        } catch {
            let failure = self.failure ?? Self.transcriptionError(for: error)
            fail(failure)
            throw failure
        }
    }

    static func pcm16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var value = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: Receiving

    private func startReceiving() {
        let socket = self.socket
        receiveTask = Task {
            do {
                // A message that waits behind an unreadable one must not complete the session.
                while !self.isClosed {
                    let message = try await socket.receive()
                    self.handle(message)
                }
            } catch {
                self.receiveEnded(error)
            }
        }
    }

    func handle(_ data: Data) {
        let message: MessagePackValue
        do {
            message = try MessagePack.decode(data)
        } catch {
            // A lost `committed` would leave its draft as the final text, so an
            // unreadable frame ends the session and TypeWhisper transcribes the
            // whole recording instead.
            Self.logger.error("Unreadable live message: \(String(describing: error), privacy: .public)")
            fail(PluginTranscriptionError.apiError("Fish Audio sent a live message TypeWhisper could not read"))
            close()
            return
        }
        guard let type = message["type"]?.stringValue else { return }

        switch type {
        case "session_started":
            isStarted = true
            resumeWaiters()
        case "draft":
            guard let turn = message["turn_index"]?.intValue, committed[turn] == nil else { return }
            drafts[turn] = Self.trimmed(message["text"])
            reportProgress()
        case "committed":
            let turn = message["turn_index"]?.intValue ?? (committed.keys.max() ?? -1) + 1
            committed[turn] = Self.trimmed(message["text"])
            drafts[turn] = nil
            if let language = message["language_code"]?.stringValue, !language.isEmpty {
                detectedLanguage = language
            }
            if message["degraded"]?.boolValue == true {
                Self.logger.warning("Turn \(turn) was transcribed in degraded mode")
            }
            reportProgress()
        case "session_done":
            isDone = true
            resumeWaiters()
        case "error":
            handleError(message)
        default:
            break
        }
    }

    private func handleError(_ message: MessagePackValue) {
        let errorType = message["error_type"]?.stringValue ?? ""
        let detail = message["message"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown live error"
        // A recoverable error keeps the session; after `engine_error` a degraded
        // `committed` follows. `server_restarting` asks for a new session, which
        // would miss the speech so far.
        if message["recoverable"]?.boolValue == true, errorType != "server_restarting" {
            Self.logger.warning("Live session error \(errorType, privacy: .public): \(detail, privacy: .public)")
            return
        }
        Self.logger.warning("Live session failed with \(errorType, privacy: .public): \(detail, privacy: .public)")
        if errorType == "invalid_config", !isStarted {
            fail(FishAudioConfigRejection(message: detail))
        } else {
            fail(PluginTranscriptionError.apiError(detail))
        }
        close()
    }

    private static func trimmed(_ value: MessagePackValue?) -> String {
        (value?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func reportProgress() {
        let text = currentText
        guard !text.isEmpty, !isCancelled else { return }
        _ = onProgress(text)
    }

    private func receiveEnded(_ error: Error) {
        isClosed = true
        if failure == nil, !isCancelled, !isDone {
            fail(Self.transcriptionError(for: error))
        }
        resumeWaiters()
    }

    /// The error for a socket failure: a refused upgrade says why, anything
    /// else is a network error.
    static func transcriptionError(for error: Error) -> Error {
        guard let refusal = error as? FishAudioUpgradeRefusal else {
            return PluginTranscriptionError.networkError("Fish Audio live session closed: \(error.localizedDescription)")
        }
        switch refusal.statusCode {
        case 401, 403:
            return PluginTranscriptionError.invalidApiKey
        case 402:
            return PluginTranscriptionError.apiError(FishAudioAPIClient.noCreditMessage)
        case 429 where refusal.requestId?.isEmpty == false:
            return PluginTranscriptionError.apiError(FishAudioAPIClient.serviceBusyMessage)
        case 429:
            return PluginTranscriptionError.apiError(FishAudioAPIClient.concurrencyLimitMessage)
        default:
            return PluginTranscriptionError.networkError("Fish Audio refused the live session (HTTP \(refusal.statusCode))")
        }
    }

    // MARK: State

    private func throwIfEnded() throws {
        if isCancelled { throw CancellationError() }
        if let failure { throw failure }
        if isClosed { throw PluginTranscriptionError.networkError("Fish Audio live session closed") }
    }

    private func fail(_ error: Error) {
        if failure == nil {
            failure = error
        }
        resumeWaiters()
    }

    private func close() {
        isClosed = true
        socket.close()
        receiveTask?.cancel()
        resumeWaiters()
    }

    /// Waits until `condition` holds, the session fails or closes, or `timeout` passes.
    private func wait(
        timeout: Duration,
        until condition: (isolated FishAudioLiveTranscriptionSession) -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            self.resumeWaiters()
        }
        defer { timer.cancel() }

        return await withTaskCancellationHandler {
            while !condition(self) {
                guard failure == nil, !isClosed, !isCancelled, !Task.isCancelled,
                      ContinuousClock.now < deadline else {
                    return false
                }
                await withCheckedContinuation { waiters.append($0) }
            }
            return true
        } onCancel: {
            Task { await self.resumeWaiters() }
        }
    }

    private func resumeWaiters() {
        let waiting = waiters
        waiters.removeAll()
        waiting.forEach { $0.resume() }
    }
}
