import Foundation
import os
import TypeWhisperPluginSDK

// MARK: - OpenAI-Compatible Realtime Transcription

// Provider-agnostic protocol support scoped to this plugin bundle so it remains
// loadable against released v1 host SDKs. The caller builds the endpoint-specific
// request; these types own the WebSocket lifecycle, session configuration, PCM
// resampling/encoding, and transcript assembly.

public enum PluginOpenAILiveTranscriptionDelay: String, CaseIterable, Sendable {
    case minimal
    case low
    case medium
    case high
    case xhigh

    public var displayName: String {
        switch self {
        case .minimal:
            "Minimal"
        case .low:
            "Low"
        case .medium:
            "Medium"
        case .high:
            "High"
        case .xhigh:
            "X High"
        }
    }
}

public struct PluginOpenAIRealtimeTranscriptionConfiguration: Sendable {
    public let modelID: String
    public let languageSelection: PluginLanguageSelection
    public let prompt: String?
    public let keywords: [String]
    public let delay: PluginOpenAILiveTranscriptionDelay?
    public let usesContextAwareHints: Bool
    /// A piece of a finished recording, see `OpenAICompatibleRealtimeRecording`.
    public internal(set) var isRecordingPiece = false

    public init(
        modelID: String,
        languageSelection: PluginLanguageSelection,
        prompt: String?,
        keywords: [String],
        delay: PluginOpenAILiveTranscriptionDelay?,
        usesContextAwareHints: Bool
    ) {
        self.modelID = modelID
        self.languageSelection = languageSelection
        self.prompt = prompt
        self.keywords = keywords
        self.delay = delay
        self.usesContextAwareHints = usesContextAwareHints
    }

    public var fallbackLanguage: String? {
        if let requestedLanguage = languageSelection.requestedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !requestedLanguage.isEmpty {
            return requestedLanguage
        }

        let languages = Self.normalizedLanguages(from: languageSelection)
        return languages.count == 1 ? languages[0] : nil
    }

    public static func normalizedLanguages(from selection: PluginLanguageSelection) -> [String] {
        var seen = Set<String>()
        var languages: [String] = []
        let candidates = [selection.requestedLanguage].compactMap { $0 } + selection.languageHints

        for candidate in candidates {
            let language = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !language.isEmpty else { continue }
            let dedupeKey = language.lowercased()
            guard seen.insert(dedupeKey).inserted else { continue }
            languages.append(language)
        }

        return languages
    }

    /// Filters dictionary term hints down to the realtime `keywords` array shape:
    /// deduplicated, and excluding characters (`<`, `>`, `\r`, `\n`) the realtime
    /// transcription protocol does not accept in keyword strings.
    public static func normalizedRealtimeKeywords(from dictionaryTermHints: [PluginDictionaryTermHint]) -> [String] {
        PluginDictionaryTerms.normalizedTermHints(from: dictionaryTermHints)
            .map(\.text)
            .filter { keyword in
                !keyword.contains("<")
                    && !keyword.contains(">")
                    && !keyword.contains("\r")
                    && !keyword.contains("\n")
            }
    }
}

public actor PluginOpenAIRealtimeTranscriptCollector {
    private static let unidentifiedItemID = "__typewhisper_unidentified_item__"

    private var completedOrder: [String] = []
    private var completedTexts: [String: String] = [:]
    private var deltaTexts: [String: String] = [:]
    private var serverError: String?
    private var connectionFailure: String?
    private var sessionReady = false
    private var lastTextAt: ContinuousClock.Instant?
    /// A turn without speech is reported as complete with an empty transcript.
    private(set) var heardNothing = false
    /// Items the server announced and has not completed.
    private var pendingItems: Set<String> = []
    private var sentCommit = false
    private var commitHadNoSpeech = false
    /// The server ends turns itself, so an empty turn says nothing about the audio after it.
    private var serverEndsTurns = false

    public init() {}

    @discardableResult
    public func applyEvent(_ data: Data) throws -> String? {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            throw PluginTranscriptionError.apiError("Invalid OpenAI realtime event")
        }

        trackItem(type: type, json: json)
        switch type {
        case "conversation.item.input_audio_transcription.delta":
            let itemID = json["item_id"] as? String ?? Self.unidentifiedItemID
            let delta = json["delta"] as? String ?? ""
            deltaTexts[itemID, default: ""].append(delta)
            lastTextAt = .now
            return currentText()
        case "conversation.item.input_audio_transcription.completed":
            let itemID = json["item_id"] as? String ?? Self.unidentifiedItemID
            let transcript = (json["transcript"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !transcript.isEmpty {
                if completedTexts[itemID] == nil {
                    completedOrder.append(itemID)
                }
                completedTexts[itemID] = transcript
                deltaTexts[itemID] = nil
            }
            lastTextAt = .now
            heardNothing = completedOrder.isEmpty
            return currentText()
        case "session.updated", "transcription_session.updated":
            sessionReady = true
            return nil
        case "conversation.item.input_audio_transcription.failed":
            let message = Self.errorMessage(from: json) ?? "OpenAI realtime transcription failed"
            serverError = message
            throw PluginTranscriptionError.apiError(message)
        case "error":
            let message = Self.errorMessage(from: json) ?? "Unknown OpenAI realtime error"
            serverError = message
            throw PluginTranscriptionError.apiError(message)
        default:
            return nil
        }
    }

    private func trackItem(type: String, json: [String: Any]) {
        let itemID = json["item_id"] as? String ?? ""
        switch type {
        case "input_audio_buffer.speech_started", "conversation.item.input_audio_transcription.delta":
            pendingItems.insert(itemID)
        case "input_audio_buffer.speech_stopped", "input_audio_buffer.committed":
            pendingItems.insert(itemID)
            if !sentCommit { serverEndsTurns = true }
        case "conversation.item.input_audio_transcription.completed":
            if !sentCommit { serverEndsTurns = true }
            // Without a transcript it stays open whether the server heard words.
            guard let transcript = json["transcript"] as? String else {
                pendingItems.insert(itemID)
                return
            }
            pendingItems.remove(itemID)
            if sentCommit, transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                commitHadNoSpeech = true
            }
        default:
            break
        }
    }

    func willCommit() {
        sentCommit = true
    }

    /// The server answered the commit with an empty transcript, never wrote a word and owes
    /// no other turn. Any doubt keeps the wait for words.
    var confirmedSilence: Bool {
        commitHadNoSpeech && pendingItems.isEmpty && !serverEndsTurns && currentText().isEmpty
    }

    public func currentText() -> String {
        var parts = completedOrder.compactMap { completedTexts[$0] }
        let interim = deltaTexts
            .filter { completedTexts[$0.key] == nil }
            .sorted { $0.key < $1.key }
            .map(\.value)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        parts.append(contentsOf: interim)
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func finalResult(fallbackLanguage: String?) -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: currentText(), detectedLanguage: fallbackLanguage)
    }

    public func recordConnectionFailure(_ message: String) {
        if serverError == nil {
            connectionFailure = message
        }
    }

    public var hasCompletedTranscript: Bool {
        !completedOrder.isEmpty
    }

    /// How long the server has written nothing, counted from `start` at the earliest.
    func quietTime(since start: ContinuousClock.Instant) -> Duration {
        ContinuousClock.now - max(start, lastTextAt ?? start)
    }

    public var isSessionReady: Bool {
        sessionReady
    }

    public var error: String? {
        serverError ?? connectionFailure
    }

    private static func errorMessage(from json: [String: Any]) -> String? {
        if let error = json["error"] as? [String: Any] {
            return error["message"] as? String ?? error["type"] as? String
        }
        return json["message"] as? String
    }
}

public final class PluginOpenAIRealtimeWebSocketOpenWaiter: @unchecked Sendable {
    private struct State {
        var opened = false
        var failure: Error?
        var continuations: [CheckedContinuation<Void, Error>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func waitForOpen() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Void, Error>? in
                    if state.opened {
                        return .success(())
                    }
                    if let failure = state.failure {
                        return .failure(failure)
                    }
                    state.continuations.append(continuation)
                    return nil
                }
                if let result {
                    continuation.resume(with: result)
                }
            }
        } onCancel: {
            markFailed(CancellationError())
        }
    }

    public func markOpened() {
        let continuations = state.withLock { state -> [CheckedContinuation<Void, Error>] in
            guard !state.opened, state.failure == nil else { return [] }
            state.opened = true
            let continuations = state.continuations
            state.continuations = []
            return continuations
        }
        continuations.forEach { $0.resume() }
    }

    public func markFailed(_ error: Error) {
        let continuations = state.withLock { state -> [CheckedContinuation<Void, Error>] in
            guard !state.opened, state.failure == nil else { return [] }
            state.failure = error
            let continuations = state.continuations
            state.continuations = []
            return continuations
        }
        continuations.forEach { $0.resume(throwing: error) }
    }
}

private final class PluginOpenAIRealtimeWebSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let openWaiter: PluginOpenAIRealtimeWebSocketOpenWaiter

    init(openWaiter: PluginOpenAIRealtimeWebSocketOpenWaiter) {
        self.openWaiter = openWaiter
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        openWaiter.markOpened()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            openWaiter.markFailed(error)
        }
    }
}

/// A `LiveTranscriptionSession` that streams 24 kHz PCM audio to an OpenAI-compatible
/// realtime transcription endpoint over a WebSocket. The plugin supplies a fully
/// formed `URLRequest` containing the endpoint path, query, and authorization.
public final class PluginOpenAIRealtimeTranscriptionSession: LiveTranscriptionSession, @unchecked Sendable {
    public static let sourceSampleRate = 16_000
    public static let targetSampleRate = 24_000
    public static let socketOpenTimeoutNanoseconds: UInt64 = 10_000_000_000
    public static let sessionReadyTimeoutNanoseconds: UInt64 = 3_000_000_000
    private static let quietBeforeCommit: Duration = .seconds(2)
    /// Ends the wait for a server that never stops writing.
    private static let maximumWaitForQuiet: Duration = .seconds(60)

    private struct State {
        var finished = false
        var cancelled = false
    }

    private let urlSession: URLSession?
    private let webSocketTask: URLSessionWebSocketTask?
    private let receiveTask: Task<Void, Never>?
    private let collector: PluginOpenAIRealtimeTranscriptCollector
    private let fallbackLanguage: String?
    private let isRecordingPiece: Bool
    private let onProgress: @Sendable (String) -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(
        urlSession: URLSession? = nil,
        webSocketTask: URLSessionWebSocketTask?,
        receiveTask: Task<Void, Never>?,
        collector: PluginOpenAIRealtimeTranscriptCollector,
        language: String?,
        isRecordingPiece: Bool = false,
        onProgress: @Sendable @escaping (String) -> Bool
    ) {
        self.urlSession = urlSession
        self.webSocketTask = webSocketTask
        self.receiveTask = receiveTask
        self.collector = collector
        self.fallbackLanguage = language
        self.isRecordingPiece = isRecordingPiece
        self.onProgress = onProgress
    }

    /// Opens the WebSocket described by `request`, sends the `session.update` event
    /// derived from `configuration`, and waits for the server to confirm the session
    /// before returning. `request` must already carry provider-specific authorization
    /// headers (for example, `Authorization: Bearer <token>` or `api-key: <key>`).
    public static func connect(
        request: URLRequest,
        configuration: PluginOpenAIRealtimeTranscriptionConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginOpenAIRealtimeTranscriptionSession {
        try PluginHTTPClient.ensureNetworkAccessIsAllowed()
        let openWaiter = PluginOpenAIRealtimeWebSocketOpenWaiter()
        let delegate = PluginOpenAIRealtimeWebSocketDelegate(openWaiter: openWaiter)
        let urlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let webSocketTask = urlSession.webSocketTask(with: request)
        let collector = PluginOpenAIRealtimeTranscriptCollector()
        var receiveTask: Task<Void, Never>?

        do {
            webSocketTask.resume()
            try await waitForSocketOpen(openWaiter)

            receiveTask = Task { [webSocketTask, collector, onProgress] in
                do {
                    while !Task.isCancelled {
                        let message = try await webSocketTask.receive()
                        guard let data = Self.data(from: message) else { continue }
                        if let text = try await collector.applyEvent(data), !text.isEmpty {
                            _ = onProgress(text)
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    await collector.recordConnectionFailure(realtimeErrorDescription(error))
                }
            }

            try await webSocketTask.send(
                .string(try jsonString(sessionUpdatePayload(configuration: configuration)))
            )
            try await waitForSessionReady(collector)

            return PluginOpenAIRealtimeTranscriptionSession(
                urlSession: urlSession,
                webSocketTask: webSocketTask,
                receiveTask: receiveTask,
                collector: collector,
                language: configuration.fallbackLanguage,
                isRecordingPiece: configuration.isRecordingPiece,
                onProgress: onProgress
            )
        } catch {
            receiveTask?.cancel()
            webSocketTask.cancel(with: .goingAway, reason: nil)
            urlSession.finishTasksAndInvalidate()
            if let collectorError = await collector.error {
                throw PluginTranscriptionError.apiError(collectorError)
            }
            throw error
        }
    }

    private static func waitForSessionReady(_ collector: PluginOpenAIRealtimeTranscriptCollector) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    if await collector.isSessionReady {
                        return
                    }
                    if let error = await collector.error {
                        throw PluginTranscriptionError.apiError(error)
                    }
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: sessionReadyTimeoutNanoseconds)
                throw PluginTranscriptionError.networkError("Realtime API did not confirm the transcription session.")
            }

            defer { group.cancelAll() }
            try await group.next()
        }
    }

    public static func sessionUpdatePayload(
        configuration: PluginOpenAIRealtimeTranscriptionConfiguration
    ) -> [String: Any] {
        var transcription: [String: Any] = ["model": configuration.modelID]

        if configuration.usesContextAwareHints {
            let languages = PluginOpenAIRealtimeTranscriptionConfiguration.normalizedLanguages(
                from: configuration.languageSelection
            )
            if !languages.isEmpty {
                transcription["languages"] = languages
            }
            if let prompt = configuration.prompt?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                transcription["prompt"] = prompt
            }
            if !configuration.keywords.isEmpty {
                transcription["keywords"] = configuration.keywords
            }
            if let delay = configuration.delay {
                transcription["delay"] = delay.rawValue
            }
        } else if let language = configuration.languageSelection.requestedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines),
                  !language.isEmpty {
            transcription["language"] = language
        }

        return [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": targetSampleRate,
                        ],
                        "transcription": transcription,
                        "turn_detection": NSNull(),
                    ],
                ],
            ],
        ]
    }

    public static func pcm16DataForRealtime(_ samples: [Float]) -> Data {
        let resampled = resample16kTo24k(samples)
        var data = Data(capacity: resampled.count * MemoryLayout<Int16>.size)
        for sample in resampled {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    public func appendAudio(samples: [Float]) async throws {
        guard !state.withLock({ $0.finished || $0.cancelled }) else { return }
        guard let webSocketTask else { return }
        if let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }
        let data = Self.pcm16DataForRealtime(samples)
        guard !data.isEmpty else { return }
        do {
            try await webSocketTask.send(.string(try Self.jsonString([
                "type": "input_audio_buffer.append",
                "audio": data.base64EncodedString(),
            ])))
        } catch {
            if let collectorError = await collector.error {
                throw PluginTranscriptionError.apiError(collectorError)
            }
            let message = Self.realtimeErrorDescription(error)
            await collector.recordConnectionFailure(message)
            throw PluginTranscriptionError.networkError(message)
        }
    }

    var confirmedSilence: Bool {
        get async { await collector.confirmedSilence }
    }

    public func finish() async throws -> PluginTranscriptionResult {
        let shouldFinish = state.withLock { state in
            guard !state.finished else { return false }
            state.finished = true
            return !state.cancelled
        }

        if shouldFinish, let webSocketTask {
            defer {
                receiveTask?.cancel()
                webSocketTask.cancel(with: .normalClosure, reason: nil)
                urlSession?.finishTasksAndInvalidate()
            }
            if isRecordingPiece {
                try await waitForQuiet()
            }
            if !(await collector.hasCompletedTranscript) {
                await collector.willCommit()
                try? await webSocketTask.send(.string(#"{"type":"input_audio_buffer.commit"}"#))
            }
            try await waitForCompletedTranscript()
        }

        if let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }

        let result = await collector.finalResult(fallbackLanguage: fallbackLanguage)
        if result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, webSocketTask != nil, !isRecordingPiece,
           !(await collector.confirmedSilence) {
            throw PluginTranscriptionError.apiError("Realtime API returned no transcript")
        }
        return result
    }

    public func cancel() async {
        let shouldCancel = state.withLock { state in
            guard !state.cancelled else { return false }
            state.cancelled = true
            return true
        }
        guard shouldCancel else { return }
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        urlSession?.finishTasksAndInvalidate()
    }

    private static func waitForSocketOpen(_ waiter: PluginOpenAIRealtimeWebSocketOpenWaiter) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await waiter.waitForOpen()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: socketOpenTimeoutNanoseconds)
                throw PluginTranscriptionError.networkError("Realtime WebSocket did not open.")
            }

            defer { group.cancelAll() }
            try await group.next()
        }
    }

    /// Waits until the server has stopped writing, see `OpenAICompatibleRealtimeRecording`.
    private func waitForQuiet() async throws {
        let start = ContinuousClock.now
        while await collector.quietTime(since: start) < Self.quietBeforeCommit {
            if let error = await collector.error {
                throw PluginTranscriptionError.apiError(error)
            }
            guard ContinuousClock.now - start < Self.maximumWaitForQuiet else {
                throw PluginTranscriptionError.networkError("Realtime API did not complete the transcript.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func waitForCompletedTranscript() async throws {
        for _ in 0..<100 {
            if await collector.hasCompletedTranscript {
                return
            }
            if isRecordingPiece, await collector.heardNothing {
                return
            }
            if await collector.confirmedSilence {
                return
            }
            if let error = await collector.error {
                throw PluginTranscriptionError.apiError(error)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PluginTranscriptionError.networkError("Realtime API did not complete the transcript.")
    }

    private static func resample16kTo24k(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let ratio = Double(targetSampleRate) / Double(sourceSampleRate)
        let targetCount = max(1, Int((Double(samples.count) * ratio).rounded()))
        guard samples.count > 1 else {
            return Array(repeating: samples[0], count: targetCount)
        }

        return (0..<targetCount).map { targetIndex in
            let sourcePosition = Double(targetIndex) * Double(sourceSampleRate) / Double(targetSampleRate)
            let lowerIndex = min(Int(sourcePosition.rounded(.down)), samples.count - 1)
            let upperIndex = min(lowerIndex + 1, samples.count - 1)
            let fraction = Float(sourcePosition - Double(lowerIndex))
            return samples[lowerIndex] + (samples[upperIndex] - samples[lowerIndex]) * fraction
        }
    }

    private static func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let string = String(data: data, encoding: .utf8) else {
            throw PluginTranscriptionError.apiError("Failed to encode realtime event")
        }
        return string
    }

    private static func data(from message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .string(let text):
            return text.data(using: .utf8)
        case .data(let data):
            return data
        @unknown default:
            return nil
        }
    }

    private static func realtimeErrorDescription(_ error: Error) -> String {
        if let transcriptionError = error as? PluginTranscriptionError {
            return transcriptionError.localizedDescription
        }
        return error.localizedDescription
    }
}

/// Transcribes a finished recording over the realtime endpoint.
///
/// OpenAI reports a turn as complete about six seconds after the commit, with the
/// words it has by then. A live dictation is transcribed while it is spoken, so
/// nothing is missing. A finished recording arrives faster than it is transcribed:
/// 20 seconds took up to 7 seconds, and of 30 seconds the end was missing
/// (December 2026). A longer recording is therefore sent in pieces.
enum OpenAICompatibleRealtimeRecording {
    typealias Connect = @Sendable (
        _ isRecordingPiece: Bool,
        _ onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession

    private static let sampleRate = PluginOpenAIRealtimeTranscriptionSession.sourceSampleRate
    /// Transcribed in about four seconds, so it needs no pieces and no wait.
    private static let maximumDirectSampleCount = 10 * sampleRate
    /// Complete even if a long pause ends the wait for the last words too early.
    private static let maximumPieceSampleCount = 20 * sampleRate
    private static let minimumLastPieceSampleCount = 2 * sampleRate
    private static let maximumParallelPieces = 3

    static func transcribe(
        _ samples: [Float],
        chunkSampleCount: Int,
        onProgress: @Sendable @escaping (String) -> Bool,
        connect: @escaping Connect
    ) async throws -> PluginTranscriptionResult {
        guard samples.count > maximumDirectSampleCount else {
            return try await transcribe(samples[...], chunkSampleCount: chunkSampleCount) {
                try await connect(false, onProgress)
            }.result
        }

        let pieces = pieces(of: samples)
        let texts = OSAllocatedUnfairLock(initialState: [String](repeating: "", count: pieces.count))
        let silentPieceCount = OSAllocatedUnfairLock(initialState: 0)
        let detectedLanguage = try await withThrowingTaskGroup(of: String?.self) { group in
            for (index, piece) in pieces.enumerated() {
                if index >= maximumParallelPieces {
                    _ = try await group.next()
                }
                group.addTask {
                    let (result, isSilent) = try await transcribe(samples[piece], chunkSampleCount: chunkSampleCount) {
                        try await connect(true) { text in
                            onProgress(texts.withLock { texts in
                                texts[index] = text
                                return joinedText(texts)
                            })
                        }
                    }
                    texts.withLock { $0[index] = result.text }
                    if isSilent { silentPieceCount.withLock { $0 += 1 } }
                    return result.detectedLanguage
                }
            }
            return try await group.reduce(nil) { $0 ?? $1 }
        }

        let text = joinedText(texts.withLock { $0 })
        guard !text.isEmpty || silentPieceCount.withLock({ $0 }) == pieces.count else {
            throw PluginTranscriptionError.apiError("Realtime API returned no transcript")
        }
        return PluginTranscriptionResult(text: text, detectedLanguage: detectedLanguage)
    }

    private static func transcribe(
        _ samples: ArraySlice<Float>,
        chunkSampleCount: Int,
        connect: () async throws -> any LiveTranscriptionSession
    ) async throws -> (result: PluginTranscriptionResult, isSilent: Bool) {
        let session = try await connect()
        let realtimeSession = session as? PluginOpenAIRealtimeTranscriptionSession
        do {
            for start in stride(from: samples.startIndex, to: samples.endIndex, by: chunkSampleCount) {
                let end = min(start + chunkSampleCount, samples.endIndex)
                try await session.appendAudio(samples: Array(samples[start..<end]))
            }
            let result = try await session.finish()
            return (result, await realtimeSession?.confirmedSilence ?? false)
        } catch {
            await session.cancel()
            throw error
        }
    }

    /// Pieces that end at the quietest point of their second half.
    static func pieces(of samples: [Float]) -> [Range<Int>] {
        var pieces: [Range<Int>] = []
        var start = 0
        while samples.count - start > maximumPieceSampleCount {
            let latestCut = min(
                start + maximumPieceSampleCount,
                samples.count - minimumLastPieceSampleCount
            )
            let cut = quietestPoint(in: samples, range: (start + maximumPieceSampleCount / 2)..<latestCut)
            pieces.append(start..<cut)
            start = cut
        }
        pieces.append(start..<samples.count)
        return pieces
    }

    /// The middle of the 200 ms stretch with the least energy, compared in steps of 20 ms.
    private static func quietestPoint(in samples: [Float], range: Range<Int>) -> Int {
        let frameLength = sampleRate / 50
        let energies = stride(from: range.lowerBound, to: range.upperBound - frameLength, by: frameLength).map { start in
            samples[start..<(start + frameLength)].reduce(Float.zero) { $0 + $1 * $1 }
        }
        let stretch = 10
        let energy = { (first: Int) in energies[first..<(first + stretch)].reduce(0, +) }
        let quietest = (0...(energies.count - stretch)).min { energy($0) < energy($1) } ?? 0
        return range.lowerBound + (quietest + stretch / 2) * frameLength
    }

    static func joinedText(_ texts: [String]) -> String {
        texts.reduce(into: "") { joined, text in
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let first = text.first else { return }
            if let last = joined.last, !(isWrittenWithoutSpaces(last) && isWrittenWithoutSpaces(first)) {
                joined += " "
            }
            joined += text
        }
    }

    /// Chinese and Japanese put no spaces between words or after their punctuation. Korean does.
    private static func isWrittenWithoutSpaces(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x323AF:
            return true
        default:
            return false
        }
    }
}
