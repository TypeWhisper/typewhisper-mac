import Foundation
import os
import TypeWhisperPluginSDK

/// The WebSocket of one dictation, so tests can play the server.
protocol SpeechifyDictationSocket: Sendable {
    func send(text: String) async throws
    func send(data: Data) async throws
    /// The next text message; throws once the socket is closed.
    func receive() async throws -> String
    func close()
}

/// Speechify answered the WebSocket upgrade with an HTTP error instead of opening
/// the dictation: 401 for a wrong key, 402 without balance, 403 for a key without
/// the dictation scope or a plan without Dictation, 429 at the account's limit.
struct SpeechifyUpgradeRefusal: Error, Equatable {
    let statusCode: Int
}

final class URLSessionSpeechifyDictationSocket: SpeechifyDictationSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(request: URLRequest) {
        task = URLSession.shared.webSocketTask(with: request)
        task.resume()
    }

    func send(text: String) async throws {
        do {
            try await task.send(.string(text))
        } catch {
            throw upgradeRefusal ?? error
        }
    }

    func send(data: Data) async throws {
        do {
            try await task.send(.data(data))
        } catch {
            throw upgradeRefusal ?? error
        }
    }

    func receive() async throws -> String {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                throw upgradeRefusal ?? error
            }
            switch message {
            case .string(let text):
                return text
            case .data(let data):
                // Speechify sends JSON in text frames only.
                if let text = String(data: data, encoding: .utf8) { return text }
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
    private var upgradeRefusal: SpeechifyUpgradeRefusal? {
        guard let response = task.response as? HTTPURLResponse,
              response.statusCode >= 400 else {
            return nil
        }
        return SpeechifyUpgradeRefusal(statusCode: response.statusCode)
    }
}

/// What `dictation.done` reports.
struct SpeechifyDictationResult: Sendable, Equatable {
    /// `closed` after `input.close`; `idle`, `session_limit` or `shutdown` when
    /// Speechify ended the dictation on its own with the text so far.
    let reason: String
    /// The formatted text: filler words and false starts removed, numbers, lists
    /// and punctuation formatted.
    let text: String
    /// The words as heard, before formatting.
    let transcript: String
    let audioDurationMs: Int?
    let requestId: String?

    func output(verbatim: Bool) -> String {
        (verbatim ? transcript : text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A server message of the dictation WebSocket.
enum SpeechifyServerEvent: Equatable {
    case started
    case partial(String)
    case speechStarted
    case speechEnded
    case done(SpeechifyDictationResult)
    case error(code: String, message: String)
    case other

    static func parse(_ text: String) -> SpeechifyServerEvent? {
        guard let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = json["type"] as? String else {
            return nil
        }
        switch type {
        case "dictation.started":
            return .started
        case "dictation.partial":
            return .partial(json["text"] as? String ?? "")
        case "dictation.speech_started":
            return .speechStarted
        case "dictation.speech_ended":
            return .speechEnded
        case "dictation.done":
            return .done(SpeechifyDictationResult(
                reason: json["reason"] as? String ?? "",
                text: json["text"] as? String ?? "",
                transcript: json["transcript"] as? String ?? "",
                audioDurationMs: json["audio_duration_ms"] as? Int,
                requestId: json["request_id"] as? String
            ))
        case "dictation.error":
            let error = json["error"] as? [String: Any] ?? [:]
            return .error(
                code: error["code"] as? String ?? "",
                message: error["message"] as? String ?? ""
            )
        default:
            return .other
        }
    }
}

/// Speechify ended a dictation with `dictation.error` before it started, which
/// another attempt may get past.
struct SpeechifyRetryableRefusal: Error {
    let underlying: Error
}

enum SpeechifyErrors {
    static let noBalanceMessage = "Your Speechify balance is used up. Add credit at speechify.ai, or wait until your free balance renews."
    static let noAccessMessage = "Speechify refused the dictation. The API key needs the audio:dictation or audio:all scope, and the workspace needs a plan that includes Dictation."
    static let busyMessage = "Speechify's limit of parallel dictations for your account is reached. Try again in a moment."
    static let unavailableMessage = "Speechify is not available right now. Try again in a moment."

    /// The error for a `dictation.error` code.
    static func error(code: String, message: String) -> Error {
        let detail = message.isEmpty ? code : message
        switch code {
        case "unauthorized":
            return PluginTranscriptionError.invalidApiKey
        case "forbidden", "insufficient_scope":
            return PluginTranscriptionError.apiError(noAccessMessage)
        case "payment_required", "spend_cap_exceeded":
            return PluginTranscriptionError.apiError(noBalanceMessage)
        case "rate_limited", "concurrency_limit_reached":
            return PluginTranscriptionError.apiError(busyMessage)
        case "upstream_failure", "internal_error", "service_unavailable":
            return PluginTranscriptionError.apiError(unavailableMessage)
        default:
            return PluginTranscriptionError.apiError("Speechify: \(detail)")
        }
    }

    /// Codes for which a new dictation may succeed.
    static func isRetryable(code: String) -> Bool {
        ["rate_limited", "concurrency_limit_reached", "upstream_failure", "internal_error", "service_unavailable"].contains(code)
    }

    /// The error for a socket failure: a refused upgrade says why, anything else
    /// is a network error.
    static func error(forSocketFailure error: Error) -> Error {
        guard let refusal = error as? SpeechifyUpgradeRefusal else {
            return PluginTranscriptionError.networkError("Speechify dictation closed: \(error.localizedDescription)")
        }
        switch refusal.statusCode {
        case 401:
            return PluginTranscriptionError.invalidApiKey
        case 402:
            return PluginTranscriptionError.apiError(noBalanceMessage)
        case 403:
            return PluginTranscriptionError.apiError(noAccessMessage)
        case 429:
            return PluginTranscriptionError.apiError(busyMessage)
        case 500...599:
            return PluginTranscriptionError.apiError(unavailableMessage)
        default:
            return PluginTranscriptionError.networkError("Speechify refused the dictation (HTTP \(refusal.statusCode))")
        }
    }

    static func isRetryable(socketFailure error: Error) -> Bool {
        guard let refusal = error as? SpeechifyUpgradeRefusal else { return false }
        return refusal.statusCode == 429 || (500...599).contains(refusal.statusCode)
    }
}

/// One Speechify dictation: the WebSocket from `dictation.started` to
/// `dictation.done`.
///
/// Audio goes out as 16 kHz PCM16 in binary frames of at most 256 KiB. The
/// context (dictionary terms and, when allowed, the text around the cursor)
/// follows `dictation.started` before any audio. `dictation.partial` replaces the
/// text so far; `input.close` asks for `dictation.done`, which carries the
/// formatted `text` and the verbatim `transcript`.
/// https://docs.speechify.ai/build/guides/dictation
actor SpeechifyDictation {
    static let sampleRate = 16_000
    /// 256 KiB, Speechify's largest frame, rounded down to whole samples.
    static let maximumFrameSampleCount = 256 * 1024 / 2
    static let startTimeout: Duration = .seconds(10)

    private static let logger = Logger(subsystem: "com.typewhisper.speechify", category: "Dictation")

    private let socket: any SpeechifyDictationSocket
    private let onPartial: @Sendable (String) -> Void
    /// Called with false when Speechify hears a pause and with true when speech
    /// goes on.
    private let onSpeech: @Sendable (Bool) -> Void
    private var receiveTask: Task<Void, Never>?

    private var isStarted = false
    private var isClosed = false
    private var hasSentClose = false
    private var result: SpeechifyDictationResult?
    private var failure: Error?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Samples sent so far.
    private(set) var sentSampleCount = 0

    private init(
        socket: any SpeechifyDictationSocket,
        onPartial: @Sendable @escaping (String) -> Void,
        onSpeech: @Sendable @escaping (Bool) -> Void
    ) {
        self.socket = socket
        self.onPartial = onPartial
        self.onSpeech = onSpeech
    }

    /// Opens the dictation and returns once Speechify started it and took the
    /// context, so a wrong key or a refused setting fails here instead of during
    /// the recording.
    ///
    /// `context` runs while the socket opens, so reading the text field costs no time.
    static func open(
        socket: any SpeechifyDictationSocket,
        startTimeout: Duration = startTimeout,
        context: @Sendable @escaping () async -> SpeechifyDictationContext = { SpeechifyDictationContext() },
        onPartial: @Sendable @escaping (String) -> Void = { _ in },
        onSpeech: @Sendable @escaping (Bool) -> Void = { _ in }
    ) async throws -> SpeechifyDictation {
        let dictation = SpeechifyDictation(socket: socket, onPartial: onPartial, onSpeech: onSpeech)
        let contextTask = Task { await context() }
        await dictation.startReceiving()
        try await withTaskCancellationHandler {
            try await dictation.start(context: contextTask, timeout: startTimeout)
        } onCancel: {
            contextTask.cancel()
            socket.close()
        }
        return dictation
    }

    /// The `input.context` message, or nil when there is nothing to send.
    static func contextMessage(_ context: SpeechifyDictationContext) -> String? {
        guard let json = context.json,
              let data = try? JSONSerialization.data(
                withJSONObject: ["type": "input.context", "context": json],
                options: [.sortedKeys, .withoutEscapingSlashes]
              ) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Sends `samples` in frames of at most `maximumFrameSampleCount`.
    func send(samples: [Float], maximumFrameSampleCount: Int = maximumFrameSampleCount) async throws {
        try throwIfEnded()
        var offset = 0
        let frameCount = max(1, min(maximumFrameSampleCount, Self.maximumFrameSampleCount))
        while offset < samples.count {
            let end = min(offset + frameCount, samples.count)
            try await send(data: Self.pcm16(samples[offset..<end]))
            sentSampleCount += end - offset
            offset = end
        }
    }

    /// Sends `input.close` and waits for `dictation.done`.
    func finish(timeout: Duration) async throws -> SpeechifyDictationResult {
        if result == nil {
            try throwIfEnded()
            hasSentClose = true
            try await send(text: #"{"type":"input.close"}"#)
        }
        let isComplete = await wait(timeout: timeout) { $0.result != nil }
        close()
        guard isComplete, let result else {
            throw failure ?? PluginTranscriptionError.networkError("Speechify did not finish the dictation")
        }
        // Idle, session limit or a restart end the dictation with the text so far,
        // which misses the rest of the audio.
        guard result.reason == "closed" else {
            throw failure ?? PluginTranscriptionError.apiError("Speechify ended the dictation early (\(result.reason))")
        }
        return result
    }

    /// Ends the dictation without waiting for its text.
    nonisolated func abort() {
        socket.close()
    }

    /// The audio duration sent so far.
    var sentDuration: TimeInterval {
        Double(sentSampleCount) / Double(Self.sampleRate)
    }

    // MARK: Sending

    private func start(context: Task<SpeechifyDictationContext, Never>, timeout: Duration) async throws {
        guard await wait(timeout: timeout, until: { $0.isStarted }) else {
            context.cancel()
            close()
            if Task.isCancelled { throw CancellationError() }
            throw failure ?? PluginTranscriptionError.networkError("Speechify dictation did not start")
        }
        if let contextMessage = Self.contextMessage(await context.value) {
            do {
                try await send(text: contextMessage)
            } catch {
                close()
                throw error
            }
        }
        if let failure {
            close()
            throw failure
        }
    }

    private func send(text: String) async throws {
        do {
            try await socket.send(text: text)
        } catch {
            throw fail(withSocketFailure: error)
        }
    }

    private func send(data: Data) async throws {
        do {
            try await socket.send(data: data)
        } catch {
            throw fail(withSocketFailure: error)
        }
    }

    private func fail(withSocketFailure error: Error) -> Error {
        let failure = self.failure ?? (
            SpeechifyErrors.isRetryable(socketFailure: error)
                ? SpeechifyRetryableRefusal(underlying: SpeechifyErrors.error(forSocketFailure: error))
                : SpeechifyErrors.error(forSocketFailure: error)
        )
        fail(failure)
        return failure
    }

    static func pcm16(_ samples: ArraySlice<Float>) -> Data {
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
                while true {
                    let message = try await socket.receive()
                    self.handle(message)
                }
            } catch {
                self.receiveEnded(error)
            }
        }
    }

    func handle(_ message: String) {
        guard let event = SpeechifyServerEvent.parse(message) else {
            Self.logger.warning("Unreadable dictation message")
            return
        }
        switch event {
        case .started:
            isStarted = true
            resumeWaiters()
        case .partial(let text):
            guard result == nil else { return }
            onPartial(text.trimmingCharacters(in: .whitespacesAndNewlines))
        case .speechStarted:
            onSpeech(true)
        case .speechEnded:
            onSpeech(false)
        case .done(let done):
            result = done
            if done.reason != "closed" {
                Self.logger.warning("Dictation ended with reason \(done.reason, privacy: .public)")
                if !hasSentClose {
                    // The rest of the recording would go nowhere.
                    fail(PluginTranscriptionError.apiError("Speechify ended the dictation early (\(done.reason))"))
                }
            }
            resumeWaiters()
        case .error(let code, let message):
            Self.logger.warning("Dictation failed with \(code, privacy: .public): \(message, privacy: .public)")
            let error = SpeechifyErrors.error(code: code, message: message)
            fail(!isStarted && SpeechifyErrors.isRetryable(code: code) ? SpeechifyRetryableRefusal(underlying: error) : error)
            close()
        case .other:
            break
        }
    }

    private func receiveEnded(_ error: Error) {
        isClosed = true
        if failure == nil, result == nil {
            fail(SpeechifyErrors.isRetryable(socketFailure: error)
                ? SpeechifyRetryableRefusal(underlying: SpeechifyErrors.error(forSocketFailure: error))
                : SpeechifyErrors.error(forSocketFailure: error))
        }
        resumeWaiters()
    }

    // MARK: State

    private func throwIfEnded() throws {
        if let failure { throw failure }
        if result != nil || isClosed {
            throw PluginTranscriptionError.networkError("Speechify dictation closed")
        }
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

    /// Waits until `condition` holds, the dictation fails or closes, or `timeout` passes.
    private func wait(
        timeout: Duration,
        until condition: (isolated SpeechifyDictation) -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            self.resumeWaiters()
        }
        defer { timer.cancel() }

        return await withTaskCancellationHandler {
            while !condition(self) {
                guard failure == nil, !isClosed, !Task.isCancelled,
                      ContinuousClock.now < deadline else {
                    return condition(self)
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

/// Unwraps the error a retry wrapper hides.
extension Error {
    var speechifyUnwrapped: Error {
        (self as? SpeechifyRetryableRefusal)?.underlying ?? self
    }
}
