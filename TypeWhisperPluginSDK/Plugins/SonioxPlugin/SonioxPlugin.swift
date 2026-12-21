import AVFoundation
import Foundation
import SwiftUI
import os
import TypeWhisperPluginSDK

private func isSonioxTranscriptSentinel(_ text: String) -> Bool {
    switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "<fin>", "<end>", "<eos>":
        true
    default:
        false
    }
}

private enum SonioxDefaultsKey {
    static let apiKey = "api-key"
    static let selectedModel = "selectedModel"
    static let selectedRegion = "selectedRegion"
    static let selectedVoice = "selectedVoice"
    static let selectedTTSModel = "selectedTTSModel"
    static let fetchedModels = "fetchedModels"
    static let fetchedTTSModels = "fetchedTTSModels"
    static let transcriptionContext = "transcriptionContext"
}

private enum SonioxModelSelection {
    static let automatic = "automatic"
}

private enum SonioxPluginError: LocalizedError {
    case invalidURL(String)
    case apiError(String)
    case playbackUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            "Invalid URL: \(url)"
        case .apiError(let message):
            "API error: \(message)"
        case .playbackUnavailable(let message):
            "Playback unavailable: \(message)"
        }
    }
}

// MARK: - Supported Languages

private let sonioxSupportedLanguages = [
    "af", "am", "ar", "az", "be", "bg", "bn", "bs", "ca", "cs",
    "cy", "da", "de", "el", "en", "es", "et", "fa", "fi", "fr",
    "gl", "gu", "ha", "he", "hi", "hr", "hu", "hy", "id", "is",
    "it", "ja", "ka", "kk", "km", "kn", "ko", "lo", "lt", "lv",
    "mk", "ml", "mn", "mr", "ms", "my", "ne", "nl", "no", "pa",
    "pl", "pt", "ro", "ru", "sk", "sl", "so", "sq", "sr", "sv",
    "sw", "ta", "te", "th", "tr", "uk", "ur", "uz", "vi", "zh",
]

private let sonioxTTSSupportedLanguages = [
    "af", "ar", "az", "be", "bg", "bn", "bs", "ca", "cs", "cy",
    "da", "de", "el", "en", "es", "et", "eu", "fa", "fi", "fr",
    "gl", "gu", "he", "hi", "hr", "hu", "id", "is", "it", "ja",
    "kk", "kn", "ko", "lt", "lv", "mk", "ml", "mr", "ms", "nl",
    "no", "pa", "pl", "pt", "ro", "ru", "sk", "sl", "sq", "sr",
    "su", "sv", "sw", "ta", "te", "th", "tl", "tr", "uk", "ur",
    "vi", "zh",
]

struct SonioxRegion: Sendable, Hashable, Identifiable {
    let id: String
    let displayNameKey: String
    let apiHost: String
    let sttRealtimeHost: String
    let ttsHost: String

    static let unitedStates = SonioxRegion(
        id: "us",
        displayNameKey: "United States",
        apiHost: "api.soniox.com",
        sttRealtimeHost: "stt-rt.soniox.com",
        ttsHost: "tts-rt.soniox.com"
    )
    static let europeanUnion = SonioxRegion(
        id: "eu",
        displayNameKey: "European Union",
        apiHost: "api.eu.soniox.com",
        sttRealtimeHost: "stt-rt.eu.soniox.com",
        ttsHost: "tts-rt.eu.soniox.com"
    )
    static let japan = SonioxRegion(
        id: "jp",
        displayNameKey: "Japan",
        apiHost: "api.jp.soniox.com",
        sttRealtimeHost: "stt-rt.jp.soniox.com",
        ttsHost: "tts-rt.jp.soniox.com"
    )

    static let all = [unitedStates, europeanUnion, japan]

    static func resolved(_ storedRegionId: String?, host: HostServices?) -> SonioxRegion {
        let trimmed = storedRegionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let region = trimmed.flatMap { id in all.first { $0.id == id } } ?? .unitedStates
        if region.id != storedRegionId {
            host?.setUserDefault(region.id, forKey: SonioxDefaultsKey.selectedRegion)
        }
        return region
    }

    var apiBaseURL: String {
        "https://\(apiHost)"
    }

    var sttRealtimeWebSocketURL: String {
        "wss://\(sttRealtimeHost)/transcribe-websocket"
    }

    var ttsURL: String {
        "https://\(ttsHost)/tts"
    }
}

private struct SonioxAsyncTranscriptionRequest: Sendable {
    let region: SonioxRegion
    let modelID: String
    let language: String?
    let languageHints: [String]
    let translate: Bool
    let apiKey: String
    let prompt: String?
    let contextText: String?
    let pollAttempts: Int
}

private struct SonioxUploadedAudio: Sendable {
    let fileID: String
    let format: String
}

private struct SonioxAsyncJobFailure: Error, Sendable {
    let errorType: String?
    let transcriptionError: PluginTranscriptionError
}

private enum SonioxCleanupDeletionResult: Sendable {
    case deleted
    case stillProcessing
    case failed
}

struct SonioxFetchedLanguage: Codable, Equatable, Sendable {
    let code: String
    let name: String?
}

struct SonioxFetchedVoice: Codable, Equatable, Sendable {
    let id: String
    let description: String?
    let gender: String?
}

struct SonioxFetchedModel: Codable, Equatable, Sendable {
    let id: String
    let aliasedModelId: String?
    let name: String?
    let transcriptionMode: String?
    let languages: [SonioxFetchedLanguage]

    enum CodingKeys: String, CodingKey {
        case id
        case aliasedModelId = "aliased_model_id"
        case name
        case transcriptionMode = "transcription_mode"
        case languages
    }
}

struct SonioxFetchedTTSModel: Codable, Equatable, Sendable {
    let id: String
    let aliasedModelId: String?
    let name: String?
    let languages: [SonioxFetchedLanguage]
    let voices: [SonioxFetchedVoice]

    enum CodingKeys: String, CodingKey {
        case id
        case aliasedModelId = "aliased_model_id"
        case name
        case languages
        case voices
    }
}

protocol SonioxTTSAudioPlayback: AnyObject, Sendable {
    var onDrained: (@Sendable () -> Void)? { get set }
    func start(sampleRate: Int) throws
    func appendPCM16(_ data: Data) throws
    func finishInput()
    func stop()
}

final class SonioxTTSPlaybackSession: TTSPlaybackSession, @unchecked Sendable {
    private struct State {
        var isActive = true
        var onFinish: (@Sendable () -> Void)?
    }

    private let audioPlayback: SonioxTTSAudioPlayback
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(audioPlayback: SonioxTTSAudioPlayback) {
        self.audioPlayback = audioPlayback
        audioPlayback.onDrained = { [weak self] in
            self?.finish()
        }
    }

    var isActive: Bool {
        state.withLock { $0.isActive }
    }

    var onFinish: (@Sendable () -> Void)? {
        get { state.withLock { $0.onFinish } }
        set {
            let shouldNotify = state.withLock { state in
                state.onFinish = newValue
                return !state.isActive
            }
            if shouldNotify {
                newValue?()
            }
        }
    }

    func stop() {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            guard state.isActive else { return nil }
            state.isActive = false
            return state.onFinish
        }
        audioPlayback.stop()
        callback?()
    }

    func finish() {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            guard state.isActive else { return nil }
            state.isActive = false
            return state.onFinish
        }
        callback?()
    }
}

private final class SonioxAVAudioPlayback: SonioxTTSAudioPlayback, @unchecked Sendable {
    private struct State {
        var onDrained: (@Sendable () -> Void)?
        var pendingBuffers = 0
        var inputFinished = false
        var stopped = false
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var format: AVAudioFormat?

    var onDrained: (@Sendable () -> Void)? {
        get { state.withLock { $0.onDrained } }
        set { state.withLock { $0.onDrained = newValue } }
    }

    func start(sampleRate: Int) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw SonioxPluginError.playbackUnavailable("Could not create audio format")
        }
        self.format = format

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.play()
    }

    func appendPCM16(_ data: Data) throws {
        guard !state.withLock({ $0.stopped }) else { return }
        guard let format else {
            throw SonioxPluginError.playbackUnavailable("Audio playback was not started")
        }
        guard data.count.isMultiple(of: MemoryLayout<Int16>.size) else {
            throw SonioxPluginError.playbackUnavailable("PCM16 audio data must contain whole samples.")
        }

        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frameCount)
              ),
              let channel = buffer.floatChannelData?[0] else {
            return
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { rawBuffer in
            let int16Buffer = rawBuffer.bindMemory(to: Int16.self)
            for index in 0..<frameCount {
                channel[index] = Float(Int16(littleEndian: int16Buffer[index])) / Float(Int16.max)
            }
        }

        state.withLock { $0.pendingBuffers += 1 }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.markBufferPlayed()
        }
        if !player.isPlaying {
            player.play()
        }
    }

    func finishInput() {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            state.inputFinished = true
            return state.pendingBuffers == 0 && !state.stopped ? state.onDrained : nil
        }
        callback?()
    }

    func stop() {
        state.withLock { $0.stopped = true }
        player.stop()
        engine.stop()
        engine.detach(player)
    }

    private func markBufferPlayed() {
        let callback = state.withLock { state -> (@Sendable () -> Void)? in
            state.pendingBuffers = max(0, state.pendingBuffers - 1)
            guard state.inputFinished, state.pendingBuffers == 0, !state.stopped else { return nil }
            return state.onDrained
        }
        callback?()
    }
}

// MARK: - Transcript Collector

actor SonioxTranscriptCollector {
    private struct PreferredFinalText {
        let text: String
        let usedInterimPreview: Bool
    }

    private var finalTranscript: String = ""
    private var interim: String = ""
    private var lastInterimPreview: String = ""
    private var lastInterimLanguage: String?
    private var _detectedLanguage: String?
    private var _error: String?

    func addFinal(_ text: String, language: String? = nil) {
        if !text.isEmpty {
            finalTranscript.append(text)
        }
        interim = ""
        if let language, !language.isEmpty {
            _detectedLanguage = language
        }
    }

    func setInterim(_ text: String, language: String? = nil) {
        interim = text
        let preview = currentText()
        if !preview.isEmpty {
            lastInterimPreview = preview
        }
        if let language, !language.isEmpty {
            lastInterimLanguage = language
            _detectedLanguage = language
        }
    }

    func setError(_ message: String) {
        _error = message
    }

    var error: String? { _error }

    @discardableResult
    func applyWebSocketResponse(_ data: Data, translating: Bool) throws -> String? {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        if let message = Self.errorMessage(from: json) {
            _error = message
            throw PluginTranscriptionError.apiError(message)
        }

        // The finished response can still carry remaining final tokens; process
        // them before clearing the interim state.
        if json["finished"] as? Bool == true {
            interim = ""
        }

        guard let tokens = json["tokens"] as? [[String: Any]] else {
            return nil
        }

        var finalText: [String] = []
        var interimText: [String] = []
        var tokenLanguage: String?

        for token in tokens {
            guard let tokenText = token["text"] as? String,
                  !tokenText.isEmpty else {
                continue
            }

            if isSonioxTranscriptSentinel(tokenText) {
                interim = ""
                continue
            }

            if translating {
                let status = token["translation_status"] as? String
                if status == "original" {
                    continue
                }
            }

            if tokenLanguage == nil {
                if let sourceLanguage = token["source_language"] as? String, !sourceLanguage.isEmpty {
                    tokenLanguage = sourceLanguage
                } else if let language = token["language"] as? String, !language.isEmpty {
                    tokenLanguage = language
                }
            }

            if token["is_final"] as? Bool == true {
                finalText.append(tokenText)
            } else {
                interimText.append(tokenText)
            }
        }

        if !finalText.isEmpty {
            addFinal(finalText.joined(), language: tokenLanguage)
        }
        if !interimText.isEmpty {
            setInterim(interimText.joined(), language: tokenLanguage)
        }

        let text = currentText()
        return text.isEmpty ? nil : text
    }

    func currentText() -> String {
        var text = finalTranscript
        if !interim.isEmpty {
            text.append(interim)
        }
        return text
    }

    func finalResult() -> String {
        finalTranscript
    }

    func detectedLanguage(fallback: String?) -> String? {
        _detectedLanguage ?? fallback
    }

    func finalTranscriptionResult(fallbackLanguage: String?) -> PluginTranscriptionResult {
        let preferred = Self.preferredFinalText(
            finalText: finalResult(),
            currentText: currentText(),
            lastInterimPreview: lastInterimPreview
        )
        let language = preferred.usedInterimPreview
            ? (lastInterimLanguage ?? fallbackLanguage)
            : detectedLanguage(fallback: fallbackLanguage)
        return PluginTranscriptionResult(
            text: preferred.text,
            detectedLanguage: language
        )
    }

    private static func preferredFinalText(
        finalText: String,
        currentText: String,
        lastInterimPreview: String
    ) -> PreferredFinalText {
        let final = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = lastInterimPreview.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = current.isEmpty ? preview : current

        guard !final.isEmpty else {
            return PreferredFinalText(text: fallback, usedInterimPreview: current.isEmpty && !preview.isEmpty)
        }
        guard shouldPreferInterimPreview(final: final, preview: preview) else {
            return PreferredFinalText(text: final, usedInterimPreview: false)
        }
        return PreferredFinalText(text: preview, usedInterimPreview: true)
    }

    private static func shouldPreferInterimPreview(final: String, preview: String) -> Bool {
        guard !final.isEmpty, !preview.isEmpty, final != preview else { return false }
        guard !preview.contains(final), !final.contains(preview) else { return false }

        let finalLength = transcriptContentLength(final)
        let previewLength = transcriptContentLength(preview)
        let previewWordCount = transcriptWords(in: preview).count

        guard previewLength >= 12 || previewWordCount >= 2 else { return false }

        let finalLooksTiny = finalLength <= 8
        let previewIsMuchLonger = previewLength >= max(12, finalLength * 4)
        return finalLooksTiny && previewIsMuchLonger
    }

    private static func transcriptContentLength(_ text: String) -> Int {
        text.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }.count
    }

    private static func transcriptWords(in text: String) -> [String] {
        var words: [String] = []
        var wordStart: String.Index?

        var index = text.startIndex
        while index < text.endIndex {
            let scalar = text[index].unicodeScalars.first
            let isWordCharacter = scalar.map {
                CharacterSet.alphanumerics.contains($0) || $0 == "'"
            } ?? false

            if isWordCharacter {
                if wordStart == nil { wordStart = index }
            } else if let start = wordStart {
                let word = String(text[start..<index])
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                if !word.isEmpty {
                    words.append(word)
                }
                wordStart = nil
            }

            index = text.index(after: index)
        }

        if let start = wordStart {
            let word = String(text[start..<text.endIndex])
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            if !word.isEmpty {
                words.append(word)
            }
        }

        return words
    }

    private static func errorMessage(from json: [String: Any]) -> String? {
        if json["error_code"] != nil || json["error_type"] != nil {
            return (json["error_message"] as? String)
                ?? (json["error_type"] as? String)
                ?? "Unknown Soniox error"
        }

        if let message = json["error_message"] as? String, !message.isEmpty {
            return message
        }

        if let error = json["error"] as? [String: Any] {
            return (error["message"] as? String)
                ?? (error["error_message"] as? String)
                ?? (error["type"] as? String)
                ?? "Unknown Soniox error"
        }

        if let error = json["error"] as? String, !error.isEmpty {
            return error
        }

        return nil
    }
}

// MARK: - Live STT Session

final class SonioxLiveTranscriptionSession: LiveTranscriptionSession, @unchecked Sendable {
    private struct State {
        var finished = false
        var cancelled = false
    }

    private static let logger = Logger(subsystem: "com.typewhisper.soniox", category: "LiveSession")

    private let webSocketTask: URLSessionWebSocketTask
    private let receiveTask: Task<Void, Never>
    private let collector: SonioxTranscriptCollector
    private let language: String?
    private let finishTimeout: Duration
    private let state = OSAllocatedUnfairLock(initialState: State())

    private init(
        webSocketTask: URLSessionWebSocketTask,
        receiveTask: Task<Void, Never>,
        collector: SonioxTranscriptCollector,
        language: String?,
        finishTimeout: Duration
    ) {
        self.webSocketTask = webSocketTask
        self.receiveTask = receiveTask
        self.collector = collector
        self.language = language
        self.finishTimeout = finishTimeout
    }

    static func connect(
        apiKey: String,
        region: SonioxRegion,
        modelId: String,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        contextText: String? = nil,
        onProgress: @Sendable @escaping (String) -> Bool,
        webSocketURLOverride: URL? = nil,
        finishTimeout: Duration = .milliseconds(800)
    ) async throws -> SonioxLiveTranscriptionSession {
        try PluginHTTPClient.ensureNetworkAccessIsAllowed()
        guard let url = webSocketURLOverride ?? URL(string: region.sttRealtimeWebSocketURL) else {
            throw PluginTranscriptionError.apiError("Invalid Soniox WebSocket URL")
        }

        let request = SonioxPlugin.makeRealtimeWebSocketRequest(url: url, apiKey: apiKey)
        let webSocketTask = URLSession.shared.webSocketTask(with: request)
        let collector = SonioxTranscriptCollector()
        let receiveTask = Task { [webSocketTask, collector, onProgress] in
            do {
                while !Task.isCancelled {
                    let message = try await webSocketTask.receive()
                    guard let data = Self.data(from: message) else { continue }
                    if let text = try await collector.applyWebSocketResponse(data, translating: translate),
                       !text.isEmpty {
                        _ = onProgress(text)
                    }
                    if Self.endsTranscript(data, translating: translate) {
                        break
                    }
                }
            } catch is CancellationError {
                return
            } catch is PluginTranscriptionError {
                // applyWebSocketResponse stores normalized Soniox API errors in
                // the collector before throwing; do not store localizedDescription
                // here or the final error gets prefixed twice.
                return
            } catch {
                // A deliberate teardown (finish timeout / cancel) cancels this task
                // before cancelling the socket; the resulting receive error must not
                // poison the collected transcript.
                if Task.isCancelled { return }
                await collector.setError(error.localizedDescription)
            }
        }

        webSocketTask.resume()

        do {
            try await webSocketTask.send(.string(try SonioxPlugin.makeRealtimeConfigMessage(
                modelID: modelId,
                language: languageSelection.requestedLanguage,
                languageHints: languageSelection.languageHints,
                translate: translate,
                prompt: prompt,
                contextText: contextText
            )))
        } catch {
            receiveTask.cancel()
            webSocketTask.cancel(with: .goingAway, reason: nil)
            throw error
        }

        return SonioxLiveTranscriptionSession(
            webSocketTask: webSocketTask,
            receiveTask: receiveTask,
            collector: collector,
            language: languageSelection.requestedLanguage,
            finishTimeout: finishTimeout
        )
    }

    func appendAudio(samples: [Float]) async throws {
        guard !state.withLock({ $0.finished || $0.cancelled }) else { return }
        if let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }

        let data = SonioxPlugin.floatToPCM16(samples)
        guard !data.isEmpty else { return }
        do {
            try await webSocketTask.send(.data(data))
        } catch {
            if let collectorError = await collector.error {
                throw PluginTranscriptionError.apiError(collectorError)
            }
            if let pluginError = error as? PluginTranscriptionError {
                throw pluginError
            }
            await collector.setError(error.localizedDescription)
            throw PluginTranscriptionError.networkError(error.localizedDescription)
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        let shouldFinish = state.withLock { state in
            guard !state.finished else { return false }
            state.finished = true
            return !state.cancelled
        }

        if shouldFinish {
            let finishStart = CFAbsoluteTimeGetCurrent()
            do {
                try await webSocketTask.send(.string(#"{"type":"finalize"}"#))
                // Only an empty text frame ends the stream. Soniox takes an empty binary
                // frame for an empty audio chunk and never answers with `finished`.
                try await webSocketTask.send(.string(""))
            } catch {
                if let collectorError = await collector.error {
                    throw PluginTranscriptionError.apiError(collectorError)
                }
                if let pluginError = error as? PluginTranscriptionError {
                    throw pluginError
                }
                await collector.setError(error.localizedDescription)
                throw PluginTranscriptionError.networkError(error.localizedDescription)
            }
            let finishedCleanly = await waitForReceiveTask()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - finishStart) * 1000
            if finishedCleanly {
                Self.logger.info("Live finish: transcript final in \(String(format: "%.0f", elapsedMs), privacy: .public)ms")
            } else {
                // The finalize response tokens have already been collected; do not
                // block insertion on the server closing the socket.
                Self.logger.warning("Live finish: server did not confirm the end within timeout, returning collected transcript after \(String(format: "%.0f", elapsedMs), privacy: .public)ms")
            }
        }

        receiveTask.cancel()
        webSocketTask.cancel(with: .normalClosure, reason: nil)

        if let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }
        return await collector.finalTranscriptionResult(fallbackLanguage: language)
    }

    func cancel() async {
        let shouldCancel = state.withLock { state in
            guard !state.cancelled else { return false }
            state.cancelled = true
            return true
        }
        guard shouldCancel else { return }
        receiveTask.cancel()
        webSocketTask.cancel(with: .goingAway, reason: nil)
    }

    /// Waits for the receive loop to observe the response that ends the transcript.
    /// Returns `false` on timeout. The task group cannot exit while the receive
    /// loop is still blocked in `receive()` — awaiting `receiveTask.value` does
    /// not react to cancellation — so on timeout the socket is torn down first
    /// to unblock the receive loop; otherwise this method would silently wait
    /// until the server closes the connection (~10s) despite the timeout.
    private func waitForReceiveTask() async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { [receiveTask] in
                await receiveTask.value
                return true
            }
            group.addTask { [finishTimeout] in
                try? await Task.sleep(for: finishTimeout)
                return false
            }

            let finishedCleanly = await group.next() ?? false
            if !finishedCleanly {
                receiveTask.cancel()
                webSocketTask.cancel(with: .normalClosure, reason: nil)
            }
            group.cancelAll()
            return finishedCleanly
        }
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

    /// Whether `data` is the last response the transcript needs. `<fin>` answers the
    /// finalize message `finish()` sends and marks all audio before it as final, so a
    /// transcription ends there, some 170 ms before `finished`. Soniox does not say whether
    /// translated tokens can follow `<fin>`, so a translation waits for `finished`.
    private static func endsTranscript(_ data: Data, translating: Bool) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        if json["finished"] as? Bool == true { return true }
        guard !translating, let tokens = json["tokens"] as? [[String: Any]] else { return false }
        return tokens.contains { ($0["text"] as? String)?.trimmingCharacters(in: .whitespaces) == "<fin>" }
    }
}

// MARK: - Plugin Entry Point

@objc(SonioxPlugin)
final class SonioxPlugin: NSObject,
    SourceProgressLanguageHintTranscriptionEnginePlugin,
    LiveLanguageHintTranscriptionCapablePlugin,
    LiveTranscriptionProgressModeProviding,
    DictionaryTermsCapabilityProviding,
    DictionaryTermsBudgetProviding,
    TTSProviderPlugin,
    PluginAuthRoleStatusProviding,
    @unchecked Sendable {
    static let pluginId = "com.typewhisper.soniox"
    static let pluginName = "Soniox"
    static let defaultAsyncModelId = "stt-async-v6"
    static let defaultRealtimeModelId = "stt-rt-v6"
    static let defaultTTSModelId = "tts-rt-v1"
    static let ttsSampleRate = 24_000
    static let defaultVoiceId = "Maya"
    // Soniox rejects a context object above ~10,000 characters; the custom text shares that
    // allowance with the dictionary terms.
    static let maxContextChars = 10_000
    static let maxTranscriptionContextChars = 6_000
    private static let cleanupLogger = Logger(subsystem: "com.typewhisper.soniox", category: "RESTCleanup")
    static let fallbackVoices: [PluginVoiceInfo] = [
        PluginVoiceInfo(id: "Maya", displayName: "Maya"),
        PluginVoiceInfo(id: "Daniel", displayName: "Daniel"),
        PluginVoiceInfo(id: "Noah", displayName: "Noah"),
        PluginVoiceInfo(id: "Nina", displayName: "Nina"),
        PluginVoiceInfo(id: "Emma", displayName: "Emma"),
        PluginVoiceInfo(id: "Jack", displayName: "Jack"),
        PluginVoiceInfo(id: "Adrian", displayName: "Adrian"),
        PluginVoiceInfo(id: "Claire", displayName: "Claire"),
        PluginVoiceInfo(id: "Grace", displayName: "Grace"),
        PluginVoiceInfo(id: "Owen", displayName: "Owen"),
        PluginVoiceInfo(id: "Mina", displayName: "Mina"),
        PluginVoiceInfo(id: "Kenji", displayName: "Kenji"),
        PluginVoiceInfo(id: "Rafael", displayName: "Rafael"),
        PluginVoiceInfo(id: "Mateo", displayName: "Mateo"),
        PluginVoiceInfo(id: "Lucia", displayName: "Lucia"),
        PluginVoiceInfo(id: "Sofia", displayName: "Sofia"),
        PluginVoiceInfo(id: "Oliver", displayName: "Oliver"),
        PluginVoiceInfo(id: "Arthur", displayName: "Arthur"),
        PluginVoiceInfo(id: "Isla", displayName: "Isla"),
        PluginVoiceInfo(id: "Victoria", displayName: "Victoria"),
        PluginVoiceInfo(id: "Cooper", displayName: "Cooper"),
        PluginVoiceInfo(id: "Mason", displayName: "Mason"),
        PluginVoiceInfo(id: "Ruby", displayName: "Ruby"),
        PluginVoiceInfo(id: "Elise", displayName: "Elise"),
        PluginVoiceInfo(id: "Arjun", displayName: "Arjun"),
        PluginVoiceInfo(id: "Rohan", displayName: "Rohan"),
        PluginVoiceInfo(id: "Priya", displayName: "Priya"),
        PluginVoiceInfo(id: "Meera", displayName: "Meera"),
    ]

    fileprivate var host: HostServices?
    fileprivate var _apiKey: String?
    fileprivate var _selectedModelId: String?
    fileprivate var _selectedRegion = SonioxRegion.unitedStates
    fileprivate var _selectedTTSModelId: String?
    fileprivate var _selectedVoiceId: String?
    fileprivate var _transcriptionContext: String = ""
    fileprivate var _fetchedModels: [SonioxFetchedModel] = []
    fileprivate var _fetchedTTSModels: [SonioxFetchedTTSModel] = []
    private(set) var modelCatalogRefreshTask: Task<Void, Never>?
    private var modelCatalogRefreshGeneration = 0

    private let logger = Logger(subsystem: "com.typewhisper.soniox", category: "Plugin")

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _apiKey = host.loadSecret(key: SonioxDefaultsKey.apiKey)
        _selectedModelId = Self.resolvedRealtimeModelId(
            host.userDefault(forKey: SonioxDefaultsKey.selectedModel) as? String,
            host: host
        )
        _selectedRegion = SonioxRegion.resolved(
            host.userDefault(forKey: SonioxDefaultsKey.selectedRegion) as? String,
            host: host
        )
        _selectedTTSModelId = Self.resolvedTTSModelId(
            host.userDefault(forKey: SonioxDefaultsKey.selectedTTSModel) as? String,
            host: host
        )
        _selectedVoiceId = Self.resolvedVoiceId(
            host.userDefault(forKey: SonioxDefaultsKey.selectedVoice) as? String,
            host: host
        )
        _transcriptionContext = host.userDefault(forKey: SonioxDefaultsKey.transcriptionContext) as? String ?? ""
        if let data = host.userDefault(forKey: SonioxDefaultsKey.fetchedModels) as? Data {
            _fetchedModels = (try? JSONDecoder().decode([SonioxFetchedModel].self, from: data)) ?? []
        }
        if let data = host.userDefault(forKey: SonioxDefaultsKey.fetchedTTSModels) as? Data {
            _fetchedTTSModels = (try? JSONDecoder().decode([SonioxFetchedTTSModel].self, from: data)) ?? []
        }
        refreshOutdatedModelCatalogIfNeeded()
    }

    func deactivate() {
        modelCatalogRefreshGeneration += 1
        modelCatalogRefreshTask?.cancel()
        modelCatalogRefreshTask = nil
        host = nil
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "soniox" }
    var providerDisplayName: String { "Soniox" }
    var liveTranscriptionProgressMode: LiveTranscriptionProgressMode { .completeSnapshot }

    var isConfigured: Bool {
        guard let key = normalizedAPIKey else { return false }
        return !key.isEmpty
    }

    var transcriptionModels: [PluginModelInfo] {
        let models = Self.realtimeModels(from: _fetchedModels)
        guard !models.isEmpty else {
            return [Self.pluginModelInfo(
                id: Self.defaultRealtimeModelId,
                displayName: "STT RT v6",
                languages: []
            )]
        }
        return models.map { model in
            Self.pluginModelInfo(
                id: model.id,
                displayName: model.name ?? model.id,
                languages: model.languages
            )
        }
    }

    var selectedModelId: String? { effectiveRealtimeModelId }

    func selectModel(_ modelId: String) {
        let resolvedModelId = Self.resolvedRealtimeModelId(modelId, host: host)
        _selectedModelId = resolvedModelId
        host?.setUserDefault(resolvedModelId, forKey: SonioxDefaultsKey.selectedModel)
    }

    var supportsTranslation: Bool { true }
    var supportsStreaming: Bool { true }
    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }
    var dictionaryTermsBudget: DictionaryTermsBudget {
        DictionaryTermsBudget(
            maxTotalChars: Self.maxContextChars - (normalizedTranscriptionContext?.count ?? 0)
        )
    }

    var supportedLanguages: [String] { sonioxSupportedLanguages }

    var transcriptionContext: String { _transcriptionContext }

    func setTranscriptionContext(_ context: String) {
        _transcriptionContext = context
        host?.setUserDefault(context, forKey: SonioxDefaultsKey.transcriptionContext)
    }

    private var normalizedTranscriptionContext: String? {
        Self.normalizedContextText(_transcriptionContext)
    }

    private var normalizedAPIKey: String? {
        guard let apiKey = _apiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            return nil
        }
        return apiKey
    }

    // MARK: - PluginAuthRoleStatusProviding

    func authStatus(for role: PluginAuthRole) -> PluginAuthRoleStatus {
        switch role {
        case .transcription, .tts:
            return PluginAuthRoleStatus.legacyFallback(
                isConfigured: isConfigured,
                unavailableReason: "Soniox API key is required.",
                requiredCredentialLabel: "Soniox API key"
            )
        case .llm:
            return .unavailable(reason: "Soniox does not provide LLM capabilities.")
        }
    }

    // MARK: - TTSProviderPlugin

    var availableVoices: [PluginVoiceInfo] {
        if let model = _fetchedTTSModels.first(where: { $0.id == effectiveTTSModelId }),
           !model.voices.isEmpty {
            return model.voices.map { PluginVoiceInfo(id: $0.id, displayName: $0.id) }
        }
        return Self.fallbackVoices
    }

    var ttsModels: [PluginModelInfo] {
        guard !_fetchedTTSModels.isEmpty else {
            return [PluginModelInfo(id: Self.defaultTTSModelId, displayName: "TTS v1")]
        }
        return _fetchedTTSModels.map { model in
            PluginModelInfo(id: model.id, displayName: model.name ?? model.id)
        }
    }

    private var effectiveRealtimeModelId: String {
        guard _selectedModelId == SonioxModelSelection.automatic else {
            return _selectedModelId ?? Self.defaultRealtimeModelId
        }
        return Self.preferredSTTModelId(
            from: _fetchedModels,
            transcriptionMode: "real_time",
            fallback: Self.defaultRealtimeModelId
        )
    }

    private var effectiveAsyncModelId: String {
        Self.preferredSTTModelId(
            from: _fetchedModels,
            transcriptionMode: "async",
            fallback: Self.defaultAsyncModelId
        )
    }

    private var effectiveTTSModelId: String {
        guard _selectedTTSModelId == SonioxModelSelection.automatic else {
            return _selectedTTSModelId ?? Self.defaultTTSModelId
        }
        return Self.preferredTTSModelId(from: _fetchedTTSModels, fallback: Self.defaultTTSModelId)
    }

    var selectedVoiceId: String? {
        let voices = availableVoices
        if let selected = _selectedVoiceId, voices.contains(where: { $0.id == selected }) {
            return selected
        }
        if voices.contains(where: { $0.id == Self.defaultVoiceId }) {
            return Self.defaultVoiceId
        }
        return voices.first?.id ?? Self.defaultVoiceId
    }

    var settingsSummary: String? {
        let region = String(localized: String.LocalizationValue(_selectedRegion.displayNameKey), bundle: Bundle(for: SonioxPlugin.self))
        let voice = availableVoices.first { $0.id == selectedVoiceId }?.displayName ?? selectedVoiceId ?? Self.defaultVoiceId
        let format = String(localized: "Region: %@; Voice: %@; Soniox", bundle: Bundle(for: SonioxPlugin.self))
        return String(format: format, region, voice)
    }

    func selectVoice(_ voiceId: String?) {
        _selectedVoiceId = Self.resolvedVoiceId(voiceId, host: host)
        host?.notifyCapabilitiesChanged()
    }

    func speak(_ request: TTSSpeakRequest) async throws -> any TTSPlaybackSession {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw SonioxPluginError.apiError("TTS text is empty.")
        }

        let urlRequest = try Self.makeTTSRequest(
            apiKey: apiKey,
            text: text,
            voiceId: selectedVoiceId ?? Self.defaultVoiceId,
            language: Self.resolvedTTSLanguage(request.language),
            modelID: effectiveTTSModelId,
            regionID: _selectedRegion.id
        )

        let (data, response) = try await PluginHTTPClient.data(for: urlRequest)
        try Self.validateHTTPResponse(data: data, response: response)

        let playback = SonioxAVAudioPlayback()
        do {
            try playback.start(sampleRate: Self.ttsSampleRate)
            let session = SonioxTTSPlaybackSession(audioPlayback: playback)
            try playback.appendPCM16(data)
            playback.finishInput()
            return session
        } catch {
            playback.stop()
            throw error
        }
    }

    // MARK: - Transcription (REST Fallback)

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        return try await transcribeREST(
            audio: audio,
            language: language,
            translate: translate,
            apiKey: apiKey,
            prompt: prompt
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        let effectiveHints = Self.resolvedLanguageHints(
            requestedLanguage: languageSelection.requestedLanguage,
            languageHints: languageSelection.languageHints
        )

        return try await transcribeREST(
            audio: audio,
            language: languageSelection.requestedLanguage,
            languageHints: effectiveHints,
            translate: translate,
            apiKey: apiKey,
            prompt: prompt
        )
    }

    // MARK: - Transcription (WebSocket Streaming)

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        do {
            return try await transcribeWebSocket(
                audio: audio, language: language, translate: translate,
                modelId: effectiveRealtimeModelId, prompt: prompt, apiKey: apiKey,
                onProgress: onProgress
            )
        } catch {
            logger.warning("WebSocket streaming failed, falling back to REST: \(error.localizedDescription)")
            return try await transcribeREST(
                audio: audio,
                language: language,
                translate: translate,
                apiKey: apiKey,
                prompt: prompt
            )
        }
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        let result = try await transcribeREST(
            audio: audio,
            language: language,
            translate: translate,
            apiKey: apiKey,
            prompt: prompt
        )
        Self.emitFinalProgress(result, onProgress: onProgress)
        return result
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        let effectiveHints = Self.resolvedLanguageHints(
            requestedLanguage: languageSelection.requestedLanguage,
            languageHints: languageSelection.languageHints
        )

        do {
            return try await transcribeWebSocket(
                audio: audio,
                language: languageSelection.requestedLanguage,
                languageHints: effectiveHints,
                translate: translate,
                modelId: effectiveRealtimeModelId,
                prompt: prompt,
                apiKey: apiKey,
                onProgress: onProgress
            )
        } catch {
            logger.warning("WebSocket streaming failed, falling back to REST: \(error.localizedDescription)")
            return try await transcribeREST(
                audio: audio,
                language: languageSelection.requestedLanguage,
                languageHints: effectiveHints,
                translate: translate,
                apiKey: apiKey,
                prompt: prompt
            )
        }
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        let effectiveHints = Self.resolvedLanguageHints(
            requestedLanguage: languageSelection.requestedLanguage,
            languageHints: languageSelection.languageHints
        )

        let result = try await transcribeREST(
            audio: audio,
            language: languageSelection.requestedLanguage,
            languageHints: effectiveHints,
            translate: translate,
            apiKey: apiKey,
            prompt: prompt
        )
        Self.emitFinalProgress(result, onProgress: onProgress)
        return result
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        return try await createStreamingSession(
            apiKey: apiKey,
            modelId: effectiveRealtimeModelId,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            onProgress: onProgress
        )
    }

    // MARK: - WebSocket Implementation

    private func transcribeWebSocket(
        audio: AudioData,
        language: String?,
        languageHints: [String] = [],
        translate: Bool,
        modelId: String,
        prompt: String?,
        apiKey: String,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let session = try await createStreamingSession(
            apiKey: apiKey,
            modelId: modelId,
            languageSelection: PluginLanguageSelection(
                requestedLanguage: language,
                languageHints: languageHints
            ),
            translate: translate,
            prompt: prompt,
            onProgress: onProgress
        )

        let chunkSize = 4_096
        var offset = 0
        do {
            while offset < audio.samples.count {
                let end = min(offset + chunkSize, audio.samples.count)
                try await session.appendAudio(samples: Array(audio.samples[offset..<end]))
                offset = end
            }
            return try await session.finish()
        } catch {
            await session.cancel()
            throw error
        }
    }

    private func createStreamingSession(
        apiKey: String,
        modelId: String,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> SonioxLiveTranscriptionSession {
        try await SonioxLiveTranscriptionSession.connect(
            apiKey: apiKey,
            region: _selectedRegion,
            modelId: modelId,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            contextText: normalizedTranscriptionContext,
            onProgress: onProgress
        )
    }

    static func sourceProgress(
        fromTokens tokens: [[String: Any]],
        totalDuration: TimeInterval
    ) -> PluginTranscriptionSourceProgress? {
        guard totalDuration.isFinite, totalDuration > 0 else { return nil }
        let latestFinalEndMs = tokens.compactMap { token -> Double? in
            guard token["is_final"] as? Bool == true else { return nil }
            if (token["translation_status"] as? String) == "translation" {
                return nil
            }
            return doubleValue(token["end_ms"])
        }.max()

        guard let latestFinalEndMs, latestFinalEndMs > 0 else { return nil }
        return PluginTranscriptionSourceProgress(
            processedDuration: min(latestFinalEndMs / 1000.0, totalDuration),
            totalDuration: totalDuration
        )
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double {
            return value
        }
        if let value = value as? NSNumber {
            return value.doubleValue
        }
        if let value = value as? String {
            return Double(value)
        }
        return nil
    }

    // MARK: - REST Implementation (4-Step Async)

    /// Soniox rejects files over 300 minutes and cannot raise that limit, so
    /// longer recordings go out in parts of at most four and a half hours.
    static let maximumChunkDuration: TimeInterval = 270 * 60


    /// Soniox returns an hour of audio within a few minutes, depending on load.
    /// One poll per second for a quarter of the audio duration, at least five
    /// minutes and at most an hour.
    static func pollAttempts(forAudioDuration duration: TimeInterval) -> Int {
        Int(min(max(duration / 4, 300), 3_600))
    }

    private func transcribeREST(
        audio: AudioData,
        language: String?,
        languageHints: [String] = [],
        translate: Bool,
        apiKey: String,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await PluginAudioChunking.transcribe(audio, maximumChunkDuration: Self.maximumChunkDuration) { chunk in
            try await transcribeRESTChunk(
                audio: chunk,
                language: language,
                languageHints: languageHints,
                translate: translate,
                apiKey: apiKey,
                prompt: prompt
            )
        }
    }

    private func transcribeRESTChunk(
        audio: AudioData,
        language: String?,
        languageHints: [String],
        translate: Bool,
        apiKey: String,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        let request = SonioxAsyncTranscriptionRequest(
            region: _selectedRegion,
            modelID: effectiveAsyncModelId,
            language: language,
            languageHints: languageHints,
            translate: translate,
            apiKey: apiKey,
            prompt: prompt,
            contextText: normalizedTranscriptionContext,
            pollAttempts: Self.pollAttempts(forAudioDuration: audio.duration)
        )
        let uploadAudio = PluginAudioUploadEncoder.normalizedAudioForUpload(audio)

        do {
            let uploadedAudio = try await PluginAudioUploadEncoder.withCompressedM4AUploadWavFallback(
                from: uploadAudio
            ) { upload in
                SonioxUploadedAudio(
                    fileID: try await uploadFile(uploadFile: upload, request: request),
                    format: upload.format
                )
            }

            do {
                return try await completeRESTTransaction(
                    fileID: uploadedAudio.fileID,
                    request: request
                )
            } catch let failure as SonioxAsyncJobFailure
                where uploadedAudio.format == "m4a" && failure.errorType == "invalid_audio_file" {
                return try await transcribeRESTTransaction(
                    uploadFile: PluginAudioUploadEncoder.wavUpload(from: uploadAudio),
                    request: request
                )
            }
        } catch let failure as SonioxAsyncJobFailure {
            throw failure.transcriptionError
        }
    }

    private func transcribeRESTTransaction(
        uploadFile upload: PluginAudioUploadFile,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async throws -> PluginTranscriptionResult {
        let fileID = try await uploadFile(uploadFile: upload, request: configuration)
        return try await completeRESTTransaction(fileID: fileID, request: configuration)
    }

    private func completeRESTTransaction(
        fileID: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async throws -> PluginTranscriptionResult {
        var transcriptionID: String?

        do {
            let createdTranscriptionID = try await createTranscription(
                fileID: fileID,
                request: configuration
            )
            transcriptionID = createdTranscriptionID
            try await pollUntilCompleted(id: createdTranscriptionID, request: configuration)
            let result = try await fetchTranscript(id: createdTranscriptionID, request: configuration)
            await cleanupRESTResources(
                fileID: fileID,
                transcriptionID: createdTranscriptionID,
                request: configuration
            )
            return result
        } catch {
            await cleanupRESTResources(
                fileID: fileID,
                transcriptionID: transcriptionID,
                request: configuration
            )
            throw error
        }
    }

    private func cleanupRESTResources(
        fileID: String,
        transcriptionID: String?,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async {
        await Task.detached(priority: .utility) {
            await Self.performRESTCleanup(
                fileID: fileID,
                transcriptionID: transcriptionID,
                request: configuration
            )
        }.value
    }

    private static func performRESTCleanup(
        fileID: String,
        transcriptionID: String?,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async {
        let transcriptionResult: SonioxCleanupDeletionResult
        if let transcriptionID {
            transcriptionResult = await deleteTranscription(
                id: transcriptionID,
                request: configuration
            )
        } else {
            transcriptionResult = .deleted
        }

        await deleteFile(id: fileID, request: configuration)

        guard case .stillProcessing = transcriptionResult,
              let transcriptionID else {
            return
        }

        await retryTranscriptionDeletionWithinCleanupWindow(
            id: transcriptionID,
            request: configuration
        )
    }

    private static func retryTranscriptionDeletionWithinCleanupWindow(
        id transcriptionID: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async {
        let resolved = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(1))
                    } catch {
                        return true
                    }

                    guard let status = await cleanupTranscriptionStatus(
                        id: transcriptionID,
                        request: configuration
                    ) else {
                        continue
                    }

                    if status == "missing" {
                        return true
                    }

                    guard ["completed", "error", "failed"].contains(status) else {
                        continue
                    }

                    let retryResult = await deleteTranscription(
                        id: transcriptionID,
                        request: configuration
                    )
                    if case .stillProcessing = retryResult {
                        cleanupLogger.warning("Soniox cleanup could not delete a still-processing transcription")
                    }
                    return true
                }

                return true
            }

            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(10))
                    return false
                } catch {
                    return true
                }
            }

            let firstResult = await group.next() ?? false
            group.cancelAll()
            return firstResult
        }

        if !resolved {
            cleanupLogger.warning("Soniox cleanup timed out waiting for a transcription to become terminal")
        }
    }

    private static func deleteTranscription(
        id: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async -> SonioxCleanupDeletionResult {
        guard let url = URL(string: "\(configuration.region.apiBaseURL)/v1/transcriptions/\(id)") else {
            cleanupLogger.warning("Soniox cleanup could not construct the transcription deletion URL")
            return .failed
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            // Teardown that a finished transcript is awaited behind. Retrying here would
            // delay a result the user already has.
            let (_, response) = try await PluginHTTPClient.data(for: request, retry: .disabled)
            guard let httpResponse = response as? HTTPURLResponse else {
                cleanupLogger.warning("Soniox transcription cleanup received a non-HTTP response")
                return .failed
            }

            switch httpResponse.statusCode {
            case 204, 404:
                return .deleted
            case 409:
                return .stillProcessing
            default:
                cleanupLogger.warning("Soniox transcription cleanup returned HTTP \(httpResponse.statusCode)")
                return .failed
            }
        } catch {
            cleanupLogger.warning("Soniox transcription cleanup request failed")
            return .failed
        }
    }

    private static func deleteFile(
        id: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async {
        guard let url = URL(string: "\(configuration.region.apiBaseURL)/v1/files/\(id)") else {
            cleanupLogger.warning("Soniox cleanup could not construct the file deletion URL")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            let (_, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                cleanupLogger.warning("Soniox file cleanup received a non-HTTP response")
                return
            }

            guard [204, 404].contains(httpResponse.statusCode) else {
                cleanupLogger.warning("Soniox file cleanup returned HTTP \(httpResponse.statusCode)")
                return
            }
        } catch {
            cleanupLogger.warning("Soniox file cleanup request failed")
        }
    }

    private static func cleanupTranscriptionStatus(
        id: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async -> String? {
        guard let url = URL(string: "\(configuration.region.apiBaseURL)/v1/transcriptions/\(id)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return nil
            }
            if httpResponse.statusCode == 404 {
                return "missing"
            }
            guard httpResponse.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return json["status"] as? String
        } catch {
            return nil
        }
    }

    private func uploadFile(
        uploadFile: PluginAudioUploadFile,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async throws -> String {
        guard let url = URL(string: "\(configuration.region.apiBaseURL)/v1/files") else {
            throw PluginTranscriptionError.apiError("Invalid upload URL")
        }

        let boundary = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(uploadFile.filename)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(uploadFile.contentType)\r\n\r\n".data(using: .utf8)!)
        body.append(uploadFile.data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let (data, response) = try await PluginHTTPClient.data(
            for: request,
            resourceTimeout: PluginHTTPClient.resourceTimeout(forUploadOf: body.count)
        )

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.apiError("No HTTP response")
        }

        switch httpResponse.statusCode {
        case 200, 201: break
        case 401: throw PluginTranscriptionError.invalidApiKey
        case 413: throw PluginTranscriptionError.fileTooLarge
        case 429: throw Self.rateLimitError(from: data)
        default:
            let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: httpResponse)
            throw PluginAudioUploadHTTPFailure(
                statusCode: httpResponse.statusCode,
                responseData: data,
                underlyingError: PluginTranscriptionError.apiError(
                    "Upload failed HTTP \(httpResponse.statusCode): \(body)"
                )
            )
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fileId = json["id"] as? String else {
            throw PluginTranscriptionError.apiError("Invalid upload response")
        }

        return fileId
    }

    private func createTranscription(
        fileID: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async throws -> String {
        let request = try Self.makeCreateTranscriptionRequest(
            fileId: fileID,
            language: configuration.language,
            languageHints: configuration.languageHints,
            translate: configuration.translate,
            apiKey: configuration.apiKey,
            prompt: configuration.prompt,
            contextText: configuration.contextText,
            modelID: configuration.modelID,
            regionID: configuration.region.id
        )

        let (data, response) = try await PluginHTTPClient.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.apiError("No HTTP response")
        }

        switch httpResponse.statusCode {
        case 200, 201: break
        case 401: throw PluginTranscriptionError.invalidApiKey
        case 429: throw Self.rateLimitError(from: data)
        default:
            let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: httpResponse)
            throw PluginTranscriptionError.apiError("Create transcription failed HTTP \(httpResponse.statusCode): \(body)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? String else {
            throw PluginTranscriptionError.apiError("Invalid transcription creation response")
        }

        return id
    }

    static func makeCreateTranscriptionRequest(
        fileId: String,
        language: String?,
        languageHints: [String] = [],
        translate: Bool,
        apiKey: String,
        prompt: String?,
        contextText: String? = nil,
        modelID: String = SonioxPlugin.defaultAsyncModelId,
        regionID: String? = nil
    ) throws -> URLRequest {
        let region = SonioxRegion.resolved(regionID, host: nil)
        guard let url = URL(string: "\(region.apiBaseURL)/v1/transcriptions") else {
            throw PluginTranscriptionError.apiError("Invalid transcriptions URL")
        }

        var body: [String: Any] = [
            "file_id": fileId,
            "model": modelID,
        ]

        let effectiveHints = Self.resolvedLanguageHints(requestedLanguage: language, languageHints: languageHints)
        if !effectiveHints.isEmpty {
            body["language_hints"] = effectiveHints
        }

        if translate {
            body["translation"] = [
                "type": "one_way",
                "target_language": "en",
            ]
        }
        if let context = Self.contextPayload(prompt: prompt, contextText: contextText) {
            body["context"] = context
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 30
        return request
    }

    // Soniox stops accepting `api_key` in the start message on 2027-01-15;
    // the key travels in the upgrade request's Authorization header instead.
    static func makeRealtimeWebSocketRequest(url: URL, apiKey: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    static func makeRealtimeConfigPayload(
        modelID: String = SonioxPlugin.defaultRealtimeModelId,
        language: String?,
        languageHints: [String] = [],
        translate: Bool,
        prompt: String?,
        contextText: String? = nil
    ) -> [String: Any] {
        var config: [String: Any] = [
            "model": modelID,
            "audio_format": "s16le",
            "sample_rate": 16_000,
            "num_channels": 1,
            "enable_endpoint_detection": true,
            "enable_language_identification": true,
        ]

        let effectiveHints = Self.resolvedLanguageHints(
            requestedLanguage: language,
            languageHints: languageHints
        )
        if !effectiveHints.isEmpty {
            config["language_hints"] = effectiveHints
        }

        if translate {
            config["translation"] = [
                "type": "one_way",
                "target_language": "en",
            ]
        }
        if let context = Self.contextPayload(prompt: prompt, contextText: contextText) {
            config["context"] = context
        }

        return config
    }

    static func makeRealtimeConfigMessage(
        modelID: String = SonioxPlugin.defaultRealtimeModelId,
        language: String?,
        languageHints: [String] = [],
        translate: Bool,
        prompt: String?,
        contextText: String? = nil
    ) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: makeRealtimeConfigPayload(
            modelID: modelID,
            language: language,
            languageHints: languageHints,
            translate: translate,
            prompt: prompt,
            contextText: contextText
        ))
        guard let string = String(data: data, encoding: .utf8) else {
            throw PluginTranscriptionError.apiError("Failed to encode Soniox realtime config")
        }
        return string
    }

    static func makeTTSRequest(
        apiKey: String,
        text: String,
        voiceId: String,
        language: String?,
        modelID: String = SonioxPlugin.defaultTTSModelId,
        regionID: String? = nil
    ) throws -> URLRequest {
        let region = SonioxRegion.resolved(regionID, host: nil)
        guard let url = URL(string: region.ttsURL) else {
            throw SonioxPluginError.invalidURL(region.ttsURL)
        }

        let body: [String: Any] = [
            "model": modelID,
            "language": Self.resolvedTTSLanguage(language),
            "voice": voiceId,
            "audio_format": "pcm_s16le",
            "text": text,
            "sample_rate": Self.ttsSampleRate,
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func validateHTTPResponse(data: Data, response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200, 201:
            return
        case 401, 403:
            throw PluginTranscriptionError.invalidApiKey
        case 413:
            throw PluginTranscriptionError.fileTooLarge
        case 429:
            throw rateLimitError(from: data)
        default:
            throw PluginTranscriptionError.apiError(errorMessage(from: data, response: httpResponse))
        }
    }

    // MARK: - Model Catalog

    fileprivate func refreshModels(apiKey: String? = nil) async -> Bool {
        guard let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? normalizedAPIKey else {
            return false
        }

        let fetchedSTTModels = await fetchSTTModels(apiKey: key)
        let fetchedTTSModels = await fetchTTSModels(apiKey: key)

        var didFetch = false
        if !fetchedSTTModels.isEmpty {
            setFetchedModels(fetchedSTTModels)
            didFetch = true
        }
        if !fetchedTTSModels.isEmpty {
            setFetchedTTSModels(fetchedTTSModels)
            didFetch = true
        }
        return didFetch
    }

    fileprivate func fetchSTTModels(apiKey: String) async -> [SonioxFetchedModel] {
        do {
            let request = try Self.makeSTTModelsRequest(apiKey: apiKey, regionID: _selectedRegion.id)
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return [] }
            return try Self.parseSTTModelsResponse(data)
        } catch {
            return []
        }
    }

    fileprivate func fetchTTSModels(apiKey: String) async -> [SonioxFetchedTTSModel] {
        do {
            let request = try Self.makeTTSModelsRequest(apiKey: apiKey, regionID: _selectedRegion.id)
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return [] }
            return try Self.parseTTSModelsResponse(data)
        } catch {
            return []
        }
    }

    /// A model list saved before Soniox released the plugin's default model keeps
    /// Automatic on the older model until someone presses Refresh. Refresh such a
    /// list once in the background when the plugin starts.
    private func refreshOutdatedModelCatalogIfNeeded() {
        guard let apiKey = normalizedAPIKey,
              Self.modelCatalogPredatesDefaultModel(_fetchedModels) else { return }

        let generation = modelCatalogRefreshGeneration
        modelCatalogRefreshTask = Task { [weak self] in
            guard let self else { return }
            let models = await self.fetchSTTModels(apiKey: apiKey)
            guard !Task.isCancelled, !models.isEmpty else { return }
            await MainActor.run {
                // Drop a result that arrives after deactivation or a key change.
                guard self.modelCatalogRefreshGeneration == generation,
                      self.normalizedAPIKey == apiKey else { return }
                self.setFetchedModels(models)
            }
        }
    }

    /// True when Automatic would pick a real-time or async model from a saved
    /// list that is older than that mode's default. An alias counts as the
    /// model it points to.
    static func modelCatalogPredatesDefaultModel(_ models: [SonioxFetchedModel]) -> Bool {
        func predates(_ scoped: [SonioxFetchedModel], mode: String, defaultModelId: String) -> Bool {
            guard !scoped.isEmpty else { return false }
            let picked = preferredSTTModelId(from: models, transcriptionMode: mode, fallback: defaultModelId)
            let target = scoped.first { $0.id == picked }?.aliasedModelId ?? picked
            return compareModelIDs(target, defaultModelId)
        }
        return predates(realtimeModels(from: models), mode: "real_time", defaultModelId: defaultRealtimeModelId)
            || predates(asyncModels(from: models), mode: "async", defaultModelId: defaultAsyncModelId)
    }

    fileprivate func setFetchedModels(_ models: [SonioxFetchedModel]) {
        _fetchedModels = Self.sortedModels(models)
        if let data = try? JSONEncoder().encode(_fetchedModels) {
            host?.setUserDefault(data, forKey: SonioxDefaultsKey.fetchedModels)
        }
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func setFetchedTTSModels(_ models: [SonioxFetchedTTSModel]) {
        _fetchedTTSModels = models.sorted { Self.compareModelIDs($0.id, $1.id) }
        if let data = try? JSONEncoder().encode(_fetchedTTSModels) {
            host?.setUserDefault(data, forKey: SonioxDefaultsKey.fetchedTTSModels)
        }
        host?.notifyCapabilitiesChanged()
    }

    static func makeSTTModelsRequest(apiKey: String, regionID: String? = nil) throws -> URLRequest {
        let region = SonioxRegion.resolved(regionID, host: nil)
        guard let url = URL(string: "\(region.apiBaseURL)/v1/models") else {
            throw SonioxPluginError.invalidURL("\(region.apiBaseURL)/v1/models")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        return request
    }

    static func makeTTSModelsRequest(apiKey: String, regionID: String? = nil) throws -> URLRequest {
        let region = SonioxRegion.resolved(regionID, host: nil)
        guard let url = URL(string: "\(region.apiBaseURL)/v1/tts-models") else {
            throw SonioxPluginError.invalidURL("\(region.apiBaseURL)/v1/tts-models")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        return request
    }

    static func parseSTTModelsResponse(_ data: Data) throws -> [SonioxFetchedModel] {
        struct ModelsResponse: Decodable {
            let models: [SonioxFetchedModel]
        }
        return sortedModels(try JSONDecoder().decode(ModelsResponse.self, from: data).models)
    }

    static func parseTTSModelsResponse(_ data: Data) throws -> [SonioxFetchedTTSModel] {
        struct ModelsResponse: Decodable {
            let models: [SonioxFetchedTTSModel]
        }
        return try JSONDecoder().decode(ModelsResponse.self, from: data).models
            .sorted { compareModelIDs($0.id, $1.id) }
    }

    private static func contextPayload(prompt: String?, contextText: String?) -> [String: Any]? {
        var context: [String: Any] = [:]
        let terms = PluginDictionaryTerms.terms(fromPrompt: prompt)
        if !terms.isEmpty {
            context["terms"] = terms
        }
        if let text = normalizedContextText(contextText) {
            context["text"] = text
        }
        return context.isEmpty ? nil : context
    }

    static func normalizedContextText(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return String(text.prefix(maxTranscriptionContextChars))
    }

    private static func resolvedLanguageHints(requestedLanguage: String?, languageHints: [String]) -> [String] {
        if !languageHints.isEmpty {
            return languageHints
        }
        if let requestedLanguage, !requestedLanguage.isEmpty {
            return [requestedLanguage]
        }
        return []
    }

    private static func emitFinalProgress(
        _ result: PluginTranscriptionResult,
        onProgress: @Sendable (String) -> Bool
    ) {
        _ = onProgress(result.text)
    }

    private static func resolvedRealtimeModelId(_ storedModelId: String?, host: HostServices?) -> String {
        let trimmedModelId = storedModelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelId: String
        switch trimmedModelId {
        case nil, "", "stt-rt-v3", "stt-rt-v4", "stt-rt-v5", Self.defaultRealtimeModelId:
            modelId = SonioxModelSelection.automatic
        case let value?:
            modelId = value
        }

        if modelId != storedModelId {
            host?.setUserDefault(modelId, forKey: SonioxDefaultsKey.selectedModel)
        }

        return modelId
    }

    private static func resolvedTTSModelId(_ storedModelId: String?, host: HostServices?) -> String {
        let trimmedModelId = storedModelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelId: String
        switch trimmedModelId {
        case nil, "", Self.defaultTTSModelId:
            modelId = SonioxModelSelection.automatic
        case let value?:
            modelId = value
        }

        if modelId != storedModelId {
            host?.setUserDefault(modelId, forKey: SonioxDefaultsKey.selectedTTSModel)
        }

        return modelId
    }

    private static func resolvedVoiceId(_ storedVoiceId: String?, host: HostServices?) -> String {
        let trimmedVoiceId = storedVoiceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let supportedIds = Set(fallbackVoices.map(\.id))
        let voiceId = trimmedVoiceId.flatMap { supportedIds.contains($0) ? $0 : nil }
            ?? Self.defaultVoiceId

        if voiceId != storedVoiceId {
            host?.setUserDefault(voiceId, forKey: SonioxDefaultsKey.selectedVoice)
        }

        return voiceId
    }

    private static func realtimeModels(from models: [SonioxFetchedModel]) -> [SonioxFetchedModel] {
        sortedModels(models.filter { $0.transcriptionMode == "real_time" })
    }

    private static func pluginModelInfo(
        id: String,
        displayName: String,
        languages: [SonioxFetchedLanguage]
    ) -> PluginModelInfo {
        let languageCount = languages.isEmpty ? sonioxSupportedLanguages.count : languages.count
        return PluginModelInfo(
            id: id,
            displayName: displayName,
            sizeDescription: "Cloud",
            languageCount: languageCount
        )
    }

    private static func asyncModels(from models: [SonioxFetchedModel]) -> [SonioxFetchedModel] {
        sortedModels(models.filter { $0.transcriptionMode == "async" })
    }

    private static func preferredSTTModelId(
        from models: [SonioxFetchedModel],
        transcriptionMode: String,
        fallback: String
    ) -> String {
        let scoped = transcriptionMode == "async" ? asyncModels(from: models) : realtimeModels(from: models)
        return preferredModelId(
            from: scoped.map { (id: $0.id, aliasedModelId: $0.aliasedModelId) },
            fallback: fallback
        )
    }

    private static func preferredTTSModelId(from models: [SonioxFetchedTTSModel], fallback: String) -> String {
        preferredModelId(
            from: models.map { (id: $0.id, aliasedModelId: $0.aliasedModelId) },
            fallback: fallback
        )
    }

    private static func preferredModelId(
        from models: [(id: String, aliasedModelId: String?)],
        fallback: String
    ) -> String {
        let aliases = models.filter { $0.aliasedModelId != nil }
        if let preferredAlias = aliases.first(where: { model in
            let lowercased = model.id.lowercased()
            return lowercased.contains("latest") || lowercased.contains("default") || lowercased.contains("recommended")
        }) {
            return preferredAlias.id
        }
        return models.max { lhs, rhs in
            compareModelIDs(lhs.id, rhs.id)
        }?.id ?? fallback
    }

    private static func sortedModels(_ models: [SonioxFetchedModel]) -> [SonioxFetchedModel] {
        models.sorted { lhs, rhs in
            compareModelIDs(lhs.id, rhs.id)
        }
    }

    private static func compareModelIDs(_ lhs: String, _ rhs: String) -> Bool {
        let lhsNumbers = versionNumbers(in: lhs)
        let rhsNumbers = versionNumbers(in: rhs)
        if lhsNumbers != rhsNumbers {
            return lhsNumbers.lexicographicallyPrecedes(rhsNumbers)
        }
        return lhs.localizedStandardCompare(rhs) == .orderedAscending
    }

    private static func versionNumbers(in id: String) -> [Int] {
        id.split(whereSeparator: { !$0.isNumber })
            .compactMap { Int($0) }
    }

    private static func resolvedTTSLanguage(_ language: String?) -> String {
        let supported = Set(sonioxTTSSupportedLanguages)
        let trimmed = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, supported.contains(trimmed) {
            return trimmed
        }
        if let prefix = trimmed?.split(separator: "-").first.map(String.init),
           supported.contains(prefix) {
            return prefix
        }
        return "en"
    }

    private func pollUntilCompleted(
        id: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async throws {
        guard let url = URL(string: "\(configuration.region.apiBaseURL)/v1/transcriptions/\(id)") else {
            throw PluginTranscriptionError.apiError("Invalid poll URL")
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 15

        for _ in 0..<configuration.pollAttempts {
            try await Task.sleep(for: .seconds(1))

            let (data, response) = try await PluginHTTPClient.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                continue
            }

            switch httpResponse.statusCode {
            case 200:
                break
            case 401, 403:
                throw PluginTranscriptionError.invalidApiKey
            case 429:
                throw Self.rateLimitError(from: data)
            default:
                continue
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let status = json["status"] as? String else {
                continue
            }

            switch status {
            case "completed":
                return
            case "error", "failed":
                // Try multiple error field formats
                let errorMsg: String
                if let errStr = json["error"] as? String {
                    errorMsg = errStr
                } else if let errObj = json["error"] as? [String: Any], let msg = errObj["message"] as? String {
                    errorMsg = msg
                } else if let errMsg = json["error_message"] as? String {
                    errorMsg = errMsg
                } else {
                    // Log full response for debugging
                    let responseStr = String(data: data, encoding: .utf8) ?? ""
                    logger.error("Soniox transcription failed, full response: \(responseStr)")
                    errorMsg = "Transcription failed (status: \(status))"
                }
                throw SonioxAsyncJobFailure(
                    errorType: json["error_type"] as? String,
                    transcriptionError: PluginTranscriptionError.apiError(errorMsg)
                )
            default:
                continue
            }
        }

        throw PluginTranscriptionError.apiError("Transcription timed out after \(configuration.pollAttempts / 60) minutes")
    }

    private func fetchTranscript(
        id: String,
        request configuration: SonioxAsyncTranscriptionRequest
    ) async throws -> PluginTranscriptionResult {
        guard let url = URL(string: "\(configuration.region.apiBaseURL)/v1/transcriptions/\(id)/transcript") else {
            throw PluginTranscriptionError.apiError("Invalid transcript URL")
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        let (data, response) = try await PluginHTTPClient.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.apiError("No HTTP response")
        }

        switch httpResponse.statusCode {
        case 200:
            break
        case 401, 403:
            throw PluginTranscriptionError.invalidApiKey
        case 429:
            throw Self.rateLimitError(from: data)
        default:
            let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: httpResponse)
            throw PluginTranscriptionError.apiError("Fetch transcript failed HTTP \(httpResponse.statusCode): \(body)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PluginTranscriptionError.apiError("Invalid transcript response")
        }

        // Extract full text from tokens or top-level text field
        let text: String
        if let tokens = json["tokens"] as? [[String: Any]] {
            text = tokens.compactMap { token -> String? in
                guard let tokenText = token["text"] as? String,
                      !isSonioxTranscriptSentinel(tokenText) else {
                    return nil
                }
                return tokenText
            }.joined()
        } else {
            text = json["text"] as? String ?? ""
        }

        return PluginTranscriptionResult(text: text, detectedLanguage: configuration.language)
    }

    // MARK: - Audio Conversion

    static func floatToPCM16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: - API Key Validation

    func validateApiKey(_ key: String) async -> Bool {
        let request: URLRequest
        do {
            request = try Self.makeAPIKeyValidationRequest(apiKey: key, regionID: _selectedRegion.id)
        } catch {
            return false
        }

        do {
            let (_, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return false }
            return httpResponse.statusCode == 200
        } catch {
            return false
        }
    }

    static func makeAPIKeyValidationRequest(apiKey: String, regionID: String? = nil) throws -> URLRequest {
        let region = SonioxRegion.resolved(regionID, host: nil)
        guard let url = URL(string: "\(region.apiBaseURL)/v1/files") else {
            throw SonioxPluginError.invalidURL("\(region.apiBaseURL)/v1/files")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        return request
    }

    private static func providerErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = nonEmptyString(json["message"]) {
                return PluginHTTPErrorBodyFormatter.summary(from: message)
            }
            if let message = nonEmptyString(json["error_message"]) {
                return PluginHTTPErrorBodyFormatter.summary(from: message)
            }
            if let error = json["error"] as? [String: Any],
               let message = nonEmptyString(error["message"]) {
                return PluginHTTPErrorBodyFormatter.summary(from: message)
            }
        }
        return nil
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func rateLimitError(from data: Data) -> PluginTranscriptionError {
        guard let message = providerErrorMessage(from: data) else {
            return .rateLimited
        }
        return .apiError(message)
    }

    private static func errorMessage(from data: Data, response: HTTPURLResponse) -> String {
        if let message = providerErrorMessage(from: data) {
            return "HTTP \(response.statusCode): \(message)"
        }
        let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: response)
        return "HTTP \(response.statusCode): \(body)"
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(SonioxSettingsView(plugin: self))
    }

    // MARK: - Internal Methods for Settings

    fileprivate func setApiKey(_ key: String) {
        _apiKey = key
        if let host {
            do {
                try host.storeSecret(key: SonioxDefaultsKey.apiKey, value: key)
            } catch {
                print("[SonioxPlugin] Failed to store API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    fileprivate func removeApiKey() {
        _apiKey = nil
        if let host {
            do {
                try host.storeSecret(key: SonioxDefaultsKey.apiKey, value: "")
            } catch {
                print("[SonioxPlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    fileprivate var selectedRegionIdForSettings: String { _selectedRegion.id }
    fileprivate var selectedModelIdForSettings: String { _selectedModelId ?? SonioxModelSelection.automatic }
    fileprivate var selectedTTSModelIdForSettings: String { _selectedTTSModelId ?? SonioxModelSelection.automatic }
    fileprivate var selectedVoiceIdForSettings: String { selectedVoiceId ?? Self.defaultVoiceId }

    func selectRegion(_ regionId: String) {
        let region = SonioxRegion.resolved(regionId, host: nil)
        _selectedRegion = region
        host?.setUserDefault(region.id, forKey: SonioxDefaultsKey.selectedRegion)
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func selectTTSModel(_ modelId: String) {
        _selectedTTSModelId = Self.resolvedTTSModelId(modelId, host: host)
        host?.setUserDefault(_selectedTTSModelId, forKey: SonioxDefaultsKey.selectedTTSModel)
        host?.notifyCapabilitiesChanged()
    }
}

// MARK: - Settings View

private struct SonioxSettingsView: View {
    let plugin: SonioxPlugin
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var originalApiKeyInput = ""
    @State private var selectedModel: String = ""
    @State private var selectedTTSModel: String = ""
    @State private var selectedRegion: String = ""
    @State private var selectedVoice: String = ""
    @State private var transcriptionContext: String = ""
    @State private var isRefreshingModels = false
    private let bundle = Bundle(for: SonioxPlugin.self)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // API Key Section
            VStack(alignment: .leading, spacing: 8) {
                Text("API Key", bundle: bundle)
                    .font(.headline)

                HStack(spacing: 8) {
                    if showApiKey {
                        TextField("API Key", text: $apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.body, design: .monospaced))
                            .accessibilityLabel(Text("API Key", bundle: bundle))
                    } else {
                        SecureField("API Key", text: $apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text("API Key", bundle: bundle))
                    }

                    Button {
                        showApiKey.toggle()
                    } label: {
                        Image(systemName: showApiKey ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(showApiKey ? Text("Hide API key", bundle: bundle) : Text("Show API key", bundle: bundle))

                    if plugin.isConfigured, !hasPendingApiKeyChange {
                        Button(String(localized: "Check", bundle: bundle)) {
                            checkApiKey()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(trimmedApiKeyInput.isEmpty || isValidating)

                        Button(String(localized: "Remove", bundle: bundle)) {
                            apiKeyInput = ""
                            originalApiKeyInput = ""
                            validationResult = nil
                            plugin.removeApiKey()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .foregroundStyle(.red)
                        .accessibilityLabel(Text("Remove API key", bundle: bundle))
                    } else {
                        Button(String(localized: "Save", bundle: bundle)) {
                            saveApiKey()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(trimmedApiKeyInput.isEmpty || isValidating)
                        .accessibilityLabel(Text("Save API key", bundle: bundle))

                        if plugin.isConfigured {
                            Button(String(localized: "Remove", bundle: bundle)) {
                                apiKeyInput = ""
                                originalApiKeyInput = ""
                                validationResult = nil
                                plugin.removeApiKey()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .foregroundStyle(.red)
                            .accessibilityLabel(Text("Remove API key", bundle: bundle))
                        }
                    }
                }

                if isValidating {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("Validating...", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let result = validationResult {
                    HStack(spacing: 4) {
                        Image(systemName: result ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(result ? .green : .red)
                            .accessibilityHidden(true)
                        Text(result ? String(localized: "Valid API Key", bundle: bundle) : String(localized: "Invalid API Key", bundle: bundle))
                            .font(.caption)
                            .foregroundStyle(result ? .green : .red)
                    }
                }

                Picker(String(localized: "Region", bundle: bundle), selection: $selectedRegion) {
                    ForEach(SonioxRegion.all) { region in
                        Text(String(localized: String.LocalizationValue(region.displayNameKey), bundle: bundle))
                            .tag(region.id)
                    }
                }
                .onChange(of: selectedRegion) {
                    plugin.selectRegion(selectedRegion)
                    validationResult = nil
                    if plugin.isConfigured {
                        refreshModels()
                    }
                }
            }

            if plugin.isConfigured {
                Divider()

                // Model Selection
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Realtime model", bundle: bundle)
                            .font(.headline)

                        Spacer()

                        Button {
                            refreshModels()
                        } label: {
                            Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isRefreshingModels)
                        .accessibilityLabel(Text("Refresh models", bundle: bundle))
                    }

                    Picker(String(localized: "Realtime model", bundle: bundle), selection: $selectedModel) {
                        Text("Automatic (Latest)", bundle: bundle).tag(SonioxModelSelection.automatic)
                        ForEach(plugin.transcriptionModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedModel) {
                        plugin.selectModel(selectedModel)
                    }

                    Text("File transcription uses the latest async STT model automatically.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("Transcription Context", bundle: bundle)
                        .font(.subheadline.weight(.medium))

                    TextField(
                        String(
                            localized: "Describe the recording topic, setting, or relevant context.",
                            bundle: bundle
                        ),
                        text: $transcriptionContext,
                        axis: .vertical
                    )
                    .lineLimit(3...6)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: transcriptionContext) {
                        plugin.setTranscriptionContext(transcriptionContext)
                    }
                    .accessibilityLabel(Text("Transcription Context", bundle: bundle))

                    Text("Sent to Soniox with every transcription. Dictionary terms are added automatically.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if isRefreshingModels {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.small)
                            Text("Refreshing models...", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Text-to-Speech Model", bundle: bundle)
                        .font(.headline)

                    Picker(String(localized: "Text-to-Speech Model", bundle: bundle), selection: $selectedTTSModel) {
                        Text("Automatic (Latest)", bundle: bundle).tag(SonioxModelSelection.automatic)
                        ForEach(plugin.ttsModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .onChange(of: selectedTTSModel) {
                        plugin.selectTTSModel(selectedTTSModel)
                        selectedVoice = plugin.selectedVoiceIdForSettings
                    }

                    Text("Text-to-Speech Voice", bundle: bundle)
                        .font(.headline)

                    Picker(String(localized: "Text-to-Speech Voice", bundle: bundle), selection: $selectedVoice) {
                        ForEach(plugin.availableVoices, id: \.id) { voice in
                            Text(voice.displayName).tag(voice.id)
                        }
                    }
                    .onChange(of: selectedVoice) {
                        plugin.selectVoice(selectedVoice)
                    }
                }
            }

            Text("API keys are stored securely in the Keychain", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .onAppear {
            if let key = plugin._apiKey, !key.isEmpty {
                apiKeyInput = key
                originalApiKeyInput = key
            }
            selectedModel = plugin.selectedModelIdForSettings
            selectedTTSModel = plugin.selectedTTSModelIdForSettings
            selectedRegion = plugin.selectedRegionIdForSettings
            selectedVoice = plugin.selectedVoiceIdForSettings
            transcriptionContext = plugin.transcriptionContext
        }
    }

    private var trimmedApiKeyInput: String {
        apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasPendingApiKeyChange: Bool {
        trimmedApiKeyInput != originalApiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveApiKey() {
        let trimmedKey = trimmedApiKeyInput
        guard !trimmedKey.isEmpty else { return }

        isValidating = true
        validationResult = nil
        Task {
            let isValid = await plugin.validateApiKey(trimmedKey)
            await MainActor.run {
                isValidating = false
                validationResult = isValid
                guard isValid else { return }

                plugin.setApiKey(trimmedKey)
                originalApiKeyInput = trimmedKey
                refreshModels()
            }
        }
    }

    private func checkApiKey() {
        let trimmedKey = trimmedApiKeyInput
        guard !trimmedKey.isEmpty else { return }

        isValidating = true
        validationResult = nil
        Task {
            let isValid = await plugin.validateApiKey(trimmedKey)
            await MainActor.run {
                isValidating = false
                validationResult = isValid
                if isValid {
                    refreshModels()
                }
            }
        }
    }

    private func refreshModels() {
        isRefreshingModels = true
        Task {
            _ = await plugin.refreshModels(apiKey: trimmedApiKeyInput)
            await MainActor.run {
                isRefreshingModels = false
                selectedModel = plugin.selectedModelIdForSettings
                selectedTTSModel = plugin.selectedTTSModelIdForSettings
                selectedVoice = plugin.selectedVoiceIdForSettings
            }
        }
    }
}
