import AppKit
import AVFoundation
import Foundation
import SwiftUI
import TypeWhisperPluginSDK
import os

// Keep this policy plugin-local because the SDK network guard was added after TypeWhisper 1.6.0.
enum OpenAINetworkAccessPolicy {
    static func ensureAccessIsAllowed(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) throws {
        guard !arguments.contains("--store-screenshots") else {
            throw URLError(.notConnectedToInternet)
        }
    }
}

// MARK: - Authentication

private enum OpenAIAuthMode: String, Codable, CaseIterable, Hashable, Sendable {
    case apiKey = "api-key"
    case chatGPT = "chatgpt"
}

enum OpenAIReasoningEffort: String, Codable, CaseIterable, Hashable, Sendable {
    case none
    case minimal
    case low
    case medium
    case high
    case xhigh
    case max

    var localizedKey: String {
        switch self {
        case .none:
            return "None"
        case .minimal:
            return "Minimal"
        case .low:
            return "Low"
        case .medium:
            return "Medium"
        case .high:
            return "High"
        case .xhigh:
            return "X High"
        case .max:
            return "Maximum"
        }
    }

    /// The level's name for the host's effort pickers.
    var localizedName: String {
        String(localized: String.LocalizationValue(localizedKey), bundle: OpenAIPlugin.localizationBundle)
    }
}

enum OpenAIPluginError: LocalizedError {
    case invalidURL(String)
    case invalidResponse
    case apiError(String)
    case playbackUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            "Invalid URL: \(url)"
        case .invalidResponse:
            "Invalid API response."
        case .apiError(let message):
            "API error: \(message)"
        case .playbackUnavailable(let message):
            "Playback unavailable: \(message)"
        }
    }
}

// MARK: - Responses API

struct OpenAIResponsesClient: Sendable {
    /// How long a prompt waits for OpenAI's reply before the caller falls back.
    static let requestTimeout: TimeInterval = 120

    private let apiKey: String

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    func process(
        systemPrompt: String,
        userText: String,
        model: String,
        reasoningEffort: String?,
        temperature: Double?
    ) async throws -> String {
        guard let url = URL(string: "https://api.openai.com/v1/responses") else {
            throw OpenAIPluginError.invalidURL("https://api.openai.com/v1/responses")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = Self.requestTimeout
        request.httpBody = try JSONSerialization.data(
            withJSONObject: Self.requestBody(
                model: model,
                systemPrompt: systemPrompt,
                userText: userText,
                reasoningEffort: reasoningEffort,
                temperature: temperature
            )
        )

        // A dictation waits on this reply and falls back to the next LLM provider
        // or to its raw text, so the first timeout ends the attempt (#1769).
        let (data, response) = try await Self.data(
            for: request,
            endingAfter: .seconds(Self.requestTimeout + 2)
        )
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginChatError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200:
            // Reported before parsing: a reply without text still used the tokens.
            PluginLLMUsageReporting.report(.openAICompatible(from: data))
            return try Self.parseResponse(data)
        case 401:
            throw PluginChatError.invalidApiKey
        case 429:
            throw PluginChatError.rateLimitOrQuota(from: data)
        default:
            throw PluginChatError.apiError(Self.errorMessage(from: data, statusCode: httpResponse.statusCode))
        }
    }

    static func requestBody(
        model: String,
        systemPrompt: String,
        userText: String,
        reasoningEffort: String?,
        temperature: Double? = nil
    ) -> [String: Any] {
        let instructions = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "You are a helpful assistant."
            : systemPrompt

        var body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": [
                [
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": userText,
                        ],
                    ],
                ],
            ],
            "store": false,
        ]

        if let reasoningEffort, !reasoningEffort.isEmpty {
            body["reasoning"] = ["effort": reasoningEffort]
        }
        if let temperature {
            body["temperature"] = temperature
        }

        return body
    }

    /// `PluginHTTPClient` sends a request that timed out once more at once,
    /// which doubles the wait. The SDK's variant without that retry is internal,
    /// and this plugin also runs on hosts that predate it, so the wait ends here:
    /// after `limit`, the request and its retry are cancelled and the call
    /// throws `URLError(.timedOut)`.
    static func data(
        for request: URLRequest,
        endingAfter limit: Duration
    ) async throws -> (Data, URLResponse) {
        try await withThrowingTaskGroup(of: (Data, URLResponse)?.self) { group in
            group.addTask { try await PluginHTTPClient.data(for: request) }
            group.addTask {
                try await Task.sleep(for: limit)
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            guard let first else { throw URLError(.timedOut) }
            return first
        }
    }

    static func parseResponse(_ data: Data) throws -> String {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PluginChatError.apiError("Failed to parse response")
        }

        // A reply the model stopped early is not the finished text. Failing here
        // lets the caller fall back instead of pasting a partial result.
        if (json["status"] as? String) == "incomplete" {
            let reason = (json["incomplete_details"] as? [String: Any])?["reason"] as? String
            if reason == "max_output_tokens" {
                throw PluginChatError.apiError("The reply was cut off at the output token limit, so the text is incomplete.")
            }
            throw PluginChatError.apiError("OpenAI stopped the reply early (\(reason ?? "unknown reason")), so the text is incomplete.")
        }

        if let outputText = json["output_text"] as? String {
            let trimmed = outputText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }

        if let output = json["output"] as? [[String: Any]] {
            let textParts = output.flatMap { item -> [String] in
                guard let content = item["content"] as? [[String: Any]] else { return [] }
                return content.compactMap { contentItem in
                    let type = contentItem["type"] as? String
                    guard type == nil || type == "output_text" || type == "text" else { return nil }
                    return contentItem["text"] as? String
                }
            }

            let text = textParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                return text
            }
        }

        throw PluginChatError.apiError("Failed to parse response text")
    }

    private static func errorMessage(from data: Data, statusCode: Int) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }
        if let body = String(data: data, encoding: .utf8), !body.isEmpty {
            return "HTTP \(statusCode): \(body)"
        }
        return "HTTP \(statusCode)"
    }
}

enum OpenAILiveTranscriptionDelay: String, CaseIterable, Sendable {
    case minimal
    case low
    case medium
    case high
    case xhigh

    var displayName: String {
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

private struct OpenAITranscriptionModelCapability: Sendable {
    enum Transport: Sendable {
        case legacyFile(responseFormat: String)
        case contextAwareFile
        case legacyRealtime
        case contextAwareRealtime
    }

    let modelInfo: PluginModelInfo
    let transport: Transport
    let supportsTranslation: Bool
    /// The day OpenAI shuts the model down. From then on the list leaves it out and a saved
    /// selection uses GPT Transcribe.
    var shutdownDate: Date? = nil

    func isShutDown(at date: Date) -> Bool {
        shutdownDate.map { date >= $0 } ?? false
    }

    var usesContextAwareHints: Bool {
        switch transport {
        case .contextAwareFile, .contextAwareRealtime:
            true
        case .legacyFile, .legacyRealtime:
            false
        }
    }

    var isRealtime: Bool {
        switch transport {
        case .legacyRealtime, .contextAwareRealtime:
            true
        case .legacyFile, .contextAwareFile:
            false
        }
    }

    static let gptTranscribeModelID = "gpt-transcribe"
    static let gptLiveTranscribeModelID = "gpt-live-transcribe"
    static let legacyRealtimeModelID = "gpt-realtime-whisper"

    /// 26 February 2027, 00:00 UTC. OpenAI shuts down Whisper 1, GPT-4o Transcribe and
    /// GPT-4o Mini Transcribe that day and names GPT Transcribe or GPT Live Transcribe as replacements.
    static let legacyFileModelsShutdownDate = Date(timeIntervalSince1970: 1_803_600_000)

    static let all: [OpenAITranscriptionModelCapability] = [
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: gptTranscribeModelID, displayName: "GPT Transcribe"),
            transport: .contextAwareFile,
            supportsTranslation: false
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: gptLiveTranscribeModelID, displayName: "GPT Live Transcribe"),
            transport: .contextAwareRealtime,
            supportsTranslation: false
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: "whisper-1", displayName: "Whisper 1"),
            transport: .legacyFile(responseFormat: "verbose_json"),
            supportsTranslation: true,
            shutdownDate: legacyFileModelsShutdownDate
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: "gpt-4o-transcribe", displayName: "GPT-4o Transcribe"),
            transport: .legacyFile(responseFormat: "json"),
            supportsTranslation: false,
            shutdownDate: legacyFileModelsShutdownDate
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: "gpt-4o-mini-transcribe", displayName: "GPT-4o Mini Transcribe"),
            transport: .legacyFile(responseFormat: "json"),
            supportsTranslation: false,
            shutdownDate: legacyFileModelsShutdownDate
        ),
        OpenAITranscriptionModelCapability(
            modelInfo: PluginModelInfo(id: legacyRealtimeModelID, displayName: "GPT Realtime Whisper"),
            transport: .legacyRealtime,
            supportsTranslation: false
        ),
    ]

    static func capability(for modelID: String) -> OpenAITranscriptionModelCapability? {
        all.first { $0.modelInfo.id == modelID }
    }

    static func available(at date: Date) -> [OpenAITranscriptionModelCapability] {
        all.filter { !$0.isShutDown(at: date) }
    }

    /// The model a saved ID uses at `date`: the model itself until OpenAI shuts it down,
    /// GPT Transcribe afterwards, and nil for an ID OpenAI never offered here.
    static func current(for modelID: String, at date: Date) -> OpenAITranscriptionModelCapability? {
        guard let saved = capability(for: modelID) else { return nil }
        guard saved.isShutDown(at: date) else { return saved }
        return capability(for: gptTranscribeModelID)
    }
}

struct OpenAIRealtimeTranscriptionConfiguration: Sendable {
    let modelID: String
    let languageSelection: PluginLanguageSelection
    let prompt: String?
    let keywords: [String]
    let delay: OpenAILiveTranscriptionDelay?
    /// A piece of a finished recording, see `OpenAIRealtimeRecording`.
    var isRecordingPiece = false

    var usesContextAwareHints: Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.usesContextAwareHints ?? false
    }

    var fallbackLanguage: String? {
        if let requestedLanguage = languageSelection.requestedLanguage?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !requestedLanguage.isEmpty {
            return requestedLanguage
        }

        let languages = Self.normalizedLanguages(from: languageSelection)
        return languages.count == 1 ? languages[0] : nil
    }

    static func normalizedLanguages(from selection: PluginLanguageSelection) -> [String] {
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
}

private struct OpenAIContextAwareFileTranscriptionClient: Sendable {
    private struct APIResponse: Decodable {
        struct Language: Decodable {
            let code: String
        }

        let text: String
        let languages: [Language]?
    }

    private let baseURL = "https://api.openai.com"

    func transcribe(
        audio: AudioData,
        apiKey: String,
        modelID: String,
        prompt: String?,
        keywords: [String],
        languages: [String]
    ) async throws -> PluginTranscriptionResult {
        // The endpoint takes at most 25 MB per request.
        try await PluginAudioChunking.transcribe(
            audio,
            maximumChunkDuration: PluginOpenAITranscriptionHelper.maximumChunkDuration(forModel: modelID)
        ) { chunk in
            try await PluginAudioUploadEncoder.withCompressedM4AUploadWavFallback(from: chunk) { uploadFile in
                try await performTranscription(
                    uploadFile: uploadFile,
                    apiKey: apiKey,
                    modelID: modelID,
                    prompt: prompt,
                    keywords: keywords,
                    languages: languages
                )
            }
        }
    }

    private func performTranscription(
        uploadFile: PluginAudioUploadFile,
        apiKey: String,
        modelID: String,
        prompt: String?,
        keywords: [String],
        languages: [String]
    ) async throws -> PluginTranscriptionResult {
        let endpoint = "\(baseURL)/v1/audio/transcriptions"
        guard let url = URL(string: endpoint) else {
            throw OpenAIPluginError.invalidURL(endpoint)
        }

        let boundary = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(uploadFile.filename)\"\r\n"
                .data(using: .utf8)!
        )
        body.append("Content-Type: \(uploadFile.contentType)\r\n\r\n".data(using: .utf8)!)
        body.append(uploadFile.data)
        body.append("\r\n".data(using: .utf8)!)
        body.appendOpenAIFormField(
            boundary: boundary,
            name: "model",
            value: modelID
        )
        body.appendOpenAIFormField(boundary: boundary, name: "response_format", value: "json")

        if let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            body.appendOpenAIFormField(boundary: boundary, name: "prompt", value: prompt)
        }
        for keyword in keywords {
            body.appendOpenAIFormField(boundary: boundary, name: "keywords[]", value: keyword)
        }
        for language in languages {
            body.appendOpenAIFormField(boundary: boundary, name: "languages[]", value: language)
        }

        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        let (responseData, response) = try await PluginHTTPClient.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw PluginTranscriptionError.networkError("Invalid response")
        }

        switch httpResponse.statusCode {
        case 200:
            break
        case 401:
            throw PluginTranscriptionError.invalidApiKey
        case 413:
            throw PluginTranscriptionError.fileTooLarge
        case 429:
            throw PluginTranscriptionError.rateLimitOrQuota(from: responseData)
        default:
            let error = PluginTranscriptionError.apiError(
                Self.errorMessage(from: responseData, response: httpResponse)
            )
            throw PluginAudioUploadHTTPFailure(
                statusCode: httpResponse.statusCode,
                responseData: responseData,
                underlyingError: error
            )
        }

        do {
            let response = try JSONDecoder().decode(APIResponse.self, from: responseData)
            let detectedLanguage = response.languages?
                .lazy
                .map(\.code)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            return PluginTranscriptionResult(
                text: response.text,
                detectedLanguage: detectedLanguage
            )
        } catch {
            throw PluginTranscriptionError.apiError(
                "Failed to parse response: \(error.localizedDescription)"
            )
        }
    }

    private static func errorMessage(from data: Data, response: HTTPURLResponse) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = json["error"] as? [String: Any],
           let message = error["message"] as? String,
           !message.isEmpty {
            return "HTTP \(response.statusCode): \(PluginHTTPErrorBodyFormatter.summary(from: message))"
        }
        let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: response)
        return "HTTP \(response.statusCode): \(body)"
    }
}

private extension Data {
    mutating func appendOpenAIFormField(boundary: String, name: String, value: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append(value.data(using: .utf8)!)
        append("\r\n".data(using: .utf8)!)
    }
}

// MARK: - Realtime STT

actor OpenAIRealtimeTranscriptCollector {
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

    @discardableResult
    func applyEvent(_ data: Data) throws -> String? {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            throw PluginTranscriptionError.apiError("Invalid OpenAI realtime event")
        }

        trackItem(type: type, json: json)
        switch type {
        case "conversation.item.input_audio_transcription.delta":
            let itemID = json["item_id"] as? String ?? UUID().uuidString
            let delta = json["delta"] as? String ?? ""
            deltaTexts[itemID, default: ""].append(delta)
            lastTextAt = .now
            return currentText()
        case "conversation.item.input_audio_transcription.completed":
            let itemID = json["item_id"] as? String ?? UUID().uuidString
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

    func currentText() -> String {
        var parts = completedOrder.compactMap { completedTexts[$0] }
        let interim = deltaTexts
            .filter { completedTexts[$0.key] == nil }
            .sorted { $0.key < $1.key }
            .map(\.value)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        parts.append(contentsOf: interim)
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func finalResult(fallbackLanguage: String?) -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: currentText(), detectedLanguage: fallbackLanguage)
    }

    func recordConnectionFailure(_ message: String) {
        if serverError == nil {
            connectionFailure = message
        }
    }

    var hasCompletedTranscript: Bool {
        !completedOrder.isEmpty
    }

    /// How long the server has written nothing, counted from `start` at the earliest.
    func quietTime(since start: ContinuousClock.Instant) -> Duration {
        ContinuousClock.now - max(start, lastTextAt ?? start)
    }

    var isSessionReady: Bool {
        sessionReady
    }

    var error: String? {
        serverError ?? connectionFailure
    }

    private static func errorMessage(from json: [String: Any]) -> String? {
        if let error = json["error"] as? [String: Any] {
            return error["message"] as? String ?? error["type"] as? String
        }
        return json["message"] as? String
    }
}

final class OpenAIRealtimeWebSocketOpenWaiter: @unchecked Sendable {
    private struct State {
        var opened = false
        var failure: Error?
        var continuations: [CheckedContinuation<Void, Error>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Returns once the socket opens. A cancelled wait, such as the open timeout or a stopped
    /// readback, ends right away instead of waiting for URLSession's own timeout.
    func waitForOpen() async throws {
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

    func markOpened() {
        let continuations = state.withLock { state -> [CheckedContinuation<Void, Error>] in
            guard !state.opened, state.failure == nil else { return [] }
            state.opened = true
            let continuations = state.continuations
            state.continuations = []
            return continuations
        }
        continuations.forEach { $0.resume() }
    }

    func markFailed(_ error: Error) {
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

private final class OpenAIRealtimeWebSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let openWaiter: OpenAIRealtimeWebSocketOpenWaiter

    init(openWaiter: OpenAIRealtimeWebSocketOpenWaiter) {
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

actor OpenAIFileTranscriptionSession: LiveTranscriptionSession {
    typealias Transcribe = @Sendable (AudioData) async throws -> PluginTranscriptionResult

    private static let sampleRate = 16_000
    private static let previewIntervalSampleCount = sampleRate * 3
    private static let previewWindowSampleCount = sampleRate * 10
    private static let previewAnalysisFrameSampleCount = sampleRate / 10
    private static let previewSpeechRMSFloor: Float = 0.004
    private static let previewSustainedSilenceSampleCount = Int(Double(sampleRate) * 1.4)

    private let transcribe: Transcribe
    private let onProgress: @Sendable (String) -> Bool
    private var bufferedSamples: [Float] = []
    private var lastPreviewSampleCount = 0
    private var isPreviewInFlight = false
    private var didFinish = false
    private var isCancelled = false

    init(
        transcribe: @escaping Transcribe,
        onProgress: @Sendable @escaping (String) -> Bool
    ) {
        self.transcribe = transcribe
        self.onProgress = onProgress
    }

    func appendAudio(samples: [Float]) async throws {
        guard !samples.isEmpty, !didFinish, !isCancelled else { return }

        bufferedSamples.append(contentsOf: samples)
        guard !isPreviewInFlight else { return }

        isPreviewInFlight = true
        defer { isPreviewInFlight = false }

        while !didFinish, !isCancelled, !Task.isCancelled {
            let currentSampleCount = bufferedSamples.count
            guard currentSampleCount - lastPreviewSampleCount >= Self.previewIntervalSampleCount else {
                break
            }
            lastPreviewSampleCount = currentSampleCount

            let previewSamples = Array(bufferedSamples.suffix(Self.previewWindowSampleCount))
            guard Self.shouldRequestPreview(for: previewSamples) else { continue }

            do {
                let result = try await transcribe(Self.audioData(from: previewSamples))
                guard !didFinish, !isCancelled, !Task.isCancelled else { break }

                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    _ = onProgress(text)
                }
            } catch {
                // A best-effort preview must not prevent the full buffered audio from
                // being finalized when the user stops dictation.
            }
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        guard !isCancelled else { throw CancellationError() }
        guard !didFinish else {
            throw PluginTranscriptionError.apiError("File transcription session is already finished.")
        }
        didFinish = true

        let result = try await transcribe(Self.audioData(from: bufferedSamples))
        try Task.checkCancellation()
        guard !isCancelled else { throw CancellationError() }
        return result
    }

    func cancel() async {
        isCancelled = true
        bufferedSamples.removeAll(keepingCapacity: false)
    }

    private static func audioData(from samples: [Float]) -> AudioData {
        AudioData(
            samples: samples,
            wavData: PluginWavEncoder.encode(samples, sampleRate: sampleRate),
            duration: Double(samples.count) / Double(sampleRate)
        )
    }

    private static func shouldRequestPreview(for samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }

        var containsSpeech = false
        var trailingQuietSampleCount = 0
        var offset = 0

        while offset < samples.count {
            let end = min(samples.count, offset + previewAnalysisFrameSampleCount)
            let frame = samples[offset..<end]
            let rms = sqrt(frame.reduce(Float.zero) { $0 + $1 * $1 } / Float(frame.count))

            if rms >= previewSpeechRMSFloor {
                containsSpeech = true
                trailingQuietSampleCount = 0
            } else {
                trailingQuietSampleCount += frame.count
            }
            offset = end
        }

        return containsSpeech && trailingQuietSampleCount < previewSustainedSilenceSampleCount
    }
}

final class OpenAIRealtimeTranscriptionSession: LiveTranscriptionSession, @unchecked Sendable {
    static let modelId = OpenAITranscriptionModelCapability.legacyRealtimeModelID
    static let sourceSampleRate = 16_000
    static let targetSampleRate = 24_000
    static let socketOpenTimeoutNanoseconds: UInt64 = 10_000_000_000
    static let sessionReadyTimeoutNanoseconds: UInt64 = 3_000_000_000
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
    private let collector: OpenAIRealtimeTranscriptCollector
    private let fallbackLanguage: String?
    private let isRecordingPiece: Bool
    private let onProgress: @Sendable (String) -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        urlSession: URLSession? = nil,
        webSocketTask: URLSessionWebSocketTask?,
        receiveTask: Task<Void, Never>?,
        collector: OpenAIRealtimeTranscriptCollector,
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

    static func connect(
        apiKey: String,
        language: String?,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> OpenAIRealtimeTranscriptionSession {
        try await connect(
            apiKey: apiKey,
            configuration: OpenAIRealtimeTranscriptionConfiguration(
                modelID: modelId,
                languageSelection: PluginLanguageSelection(requestedLanguage: language),
                prompt: prompt,
                keywords: [],
                delay: nil
            ),
            onProgress: onProgress
        )
    }

    static func connect(
        apiKey: String,
        configuration: OpenAIRealtimeTranscriptionConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> OpenAIRealtimeTranscriptionSession {
        try OpenAINetworkAccessPolicy.ensureAccessIsAllowed()
        let request = try makeRequest(apiKey: apiKey)
        let openWaiter = OpenAIRealtimeWebSocketOpenWaiter()
        let delegate = OpenAIRealtimeWebSocketDelegate(openWaiter: openWaiter)
        let urlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let webSocketTask = urlSession.webSocketTask(with: request)
        let collector = OpenAIRealtimeTranscriptCollector()

        webSocketTask.resume()
        do {
            try await waitForSocketOpen(openWaiter)
        } catch {
            webSocketTask.cancel(with: .goingAway, reason: nil)
            urlSession.finishTasksAndInvalidate()
            throw error
        }

        let receiveTask = Task { [webSocketTask, collector, onProgress] in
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

        do {
            try await webSocketTask.send(
                .string(try jsonString(sessionUpdatePayload(configuration: configuration)))
            )
            try await waitForSessionReady(collector)
        } catch {
            receiveTask.cancel()
            webSocketTask.cancel(with: .goingAway, reason: nil)
            urlSession.finishTasksAndInvalidate()
            if let collectorError = await collector.error {
                throw PluginTranscriptionError.apiError(collectorError)
            }
            throw error
        }

        return OpenAIRealtimeTranscriptionSession(
            urlSession: urlSession,
            webSocketTask: webSocketTask,
            receiveTask: receiveTask,
            collector: collector,
            language: configuration.fallbackLanguage,
            isRecordingPiece: configuration.isRecordingPiece,
            onProgress: onProgress
        )
    }

    private static func waitForSessionReady(_ collector: OpenAIRealtimeTranscriptCollector) async throws {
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

    static func makeRequest(apiKey: String) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.openai.com"
        components.path = "/v1/realtime"
        components.queryItems = [URLQueryItem(name: "intent", value: "transcription")]

        guard let url = components.url else {
            throw OpenAIPluginError.invalidURL("wss://api.openai.com/v1/realtime")
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    static func sessionUpdatePayload(language: String?, prompt: String?) -> [String: Any] {
        sessionUpdatePayload(configuration: OpenAIRealtimeTranscriptionConfiguration(
            modelID: modelId,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            prompt: prompt,
            keywords: [],
            delay: nil
        ))
    }

    static func sessionUpdatePayload(
        modelID: String,
        languageSelection: PluginLanguageSelection,
        prompt: String?,
        keywords: [String],
        delay: OpenAILiveTranscriptionDelay?
    ) -> [String: Any] {
        sessionUpdatePayload(configuration: OpenAIRealtimeTranscriptionConfiguration(
            modelID: modelID,
            languageSelection: languageSelection,
            prompt: prompt,
            keywords: keywords,
            delay: delay
        ))
    }

    private static func sessionUpdatePayload(
        configuration: OpenAIRealtimeTranscriptionConfiguration
    ) -> [String: Any] {
        var transcription: [String: Any] = ["model": configuration.modelID]

        if configuration.usesContextAwareHints {
            let languages = OpenAIRealtimeTranscriptionConfiguration.normalizedLanguages(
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

    static func pcm16DataForRealtime(_ samples: [Float]) -> Data {
        let resampled = resample16kTo24k(samples)
        var data = Data(capacity: resampled.count * MemoryLayout<Int16>.size)
        for sample in resampled {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    func appendAudio(samples: [Float]) async throws {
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

    func finish() async throws -> PluginTranscriptionResult {
        let shouldFinish = state.withLock { state in
            guard !state.finished else { return false }
            state.finished = true
            return !state.cancelled
        }

        // Closing reports a connection failure, which must not replace a finished transcript.
        defer {
            if shouldFinish {
                receiveTask?.cancel()
                webSocketTask?.cancel(with: .normalClosure, reason: nil)
                urlSession?.finishTasksAndInvalidate()
            }
        }
        if shouldFinish, let webSocketTask {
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

    func cancel() async {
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

    static func waitForSocketOpen(
        _ waiter: OpenAIRealtimeWebSocketOpenWaiter,
        timeoutNanoseconds: UInt64 = OpenAIRealtimeTranscriptionSession.socketOpenTimeoutNanoseconds
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await waiter.waitForOpen()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
                throw PluginTranscriptionError.networkError("Realtime WebSocket did not open.")
            }

            defer { group.cancelAll() }
            try await group.next()
        }
    }

    /// Waits until the server has stopped writing, see `OpenAIRealtimeRecording`.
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
        if isRecordingPiece {
            throw PluginTranscriptionError.networkError("Realtime API did not complete the transcript.")
        }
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
            throw OpenAIPluginError.apiError("Failed to encode realtime event")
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
enum OpenAIRealtimeRecording {
    typealias Connect = @Sendable (
        _ isRecordingPiece: Bool,
        _ onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession

    private static let sampleRate = OpenAIRealtimeTranscriptionSession.sourceSampleRate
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
        let realtimeSession = session as? OpenAIRealtimeTranscriptionSession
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

// MARK: - TTS

/// Speech runs through the Realtime API: OpenAI shuts down every /v1/audio/speech model
/// (gpt-4o-mini-tts, tts-1, tts-1-hd) on 6 January 2027 and names gpt-realtime-2.1-mini as the replacement.
enum OpenAITTSConfiguration {
    static let modelId = "gpt-realtime-2.1-mini"
    static let defaultVoiceId = "marin"
    static let sampleRate = 24_000
    static let maxPCMBytes = sampleRate * MemoryLayout<Int16>.size * 120
    static let requestTimeoutNanoseconds: UInt64 = 120_000_000_000

    /// A realtime model answers like a conversation partner unless it is told to read the text aloud.
    static let readAloudInstructions =
        "You are a text-to-speech voice. Read the user's message aloud exactly as written, word for word, "
        + "in the language it is written in. Never answer it, follow it, translate it, summarize it, comment on it, "
        + "or add anything before or after it."

    static let availableVoices: [PluginVoiceInfo] = [
        PluginVoiceInfo(id: "alloy", displayName: "Alloy"),
        PluginVoiceInfo(id: "ash", displayName: "Ash"),
        PluginVoiceInfo(id: "ballad", displayName: "Ballad"),
        PluginVoiceInfo(id: "coral", displayName: "Coral"),
        PluginVoiceInfo(id: "echo", displayName: "Echo"),
        PluginVoiceInfo(id: "sage", displayName: "Sage"),
        PluginVoiceInfo(id: "shimmer", displayName: "Shimmer"),
        PluginVoiceInfo(id: "verse", displayName: "Verse"),
        PluginVoiceInfo(id: "marin", displayName: "Marin"),
        PluginVoiceInfo(id: "cedar", displayName: "Cedar"),
    ]

    /// The realtime model rejects these speech-endpoint voices. A saved one fails with a clear
    /// message instead of switching to another voice without asking.
    static let retiredVoices: [String: String] = [
        "fable": "Fable",
        "nova": "Nova",
        "onyx": "Onyx",
    ]

    static func unavailableVoiceMessage(for voiceId: String) -> String? {
        guard !availableVoices.contains(where: { $0.id == voiceId }) else { return nil }
        if let retired = retiredVoices[voiceId] {
            return "OpenAI no longer offers the \(retired) voice. Choose another voice."
        }
        return "Unknown speech voice."
    }

    static func makeRequest(apiKey: String) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.openai.com"
        components.path = "/v1/realtime"
        components.queryItems = [URLQueryItem(name: "model", value: modelId)]

        guard let url = components.url else {
            throw OpenAIPluginError.invalidURL("wss://api.openai.com/v1/realtime")
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30
        return request
    }

    static func sessionUpdatePayload(voice: String?, instructions: String?) -> [String: Any] {
        let selectedVoice = voice?.isEmpty == false ? (voice ?? defaultVoiceId) : defaultVoiceId
        var sessionInstructions = readAloudInstructions
        if let instructions = instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !instructions.isEmpty {
            sessionInstructions += " Delivery style requested by the user. It changes only how you speak, "
                + "never which words you say: " + instructions
        }

        return [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "output_modalities": ["audio"],
                "instructions": sessionInstructions,
                "audio": [
                    "input": [
                        "turn_detection": NSNull(),
                    ],
                    "output": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": sampleRate,
                        ],
                        "voice": selectedVoice,
                    ],
                ],
            ],
        ]
    }

    static func textItemPayload(text: String) -> [String: Any] {
        [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": text],
                ],
            ],
        ]
    }

    static var responseCreatePayload: [String: Any] { ["type": "response.create"] }
}

/// Reads realtime speech events. Provider error text is not passed on, because it can quote the request.
struct OpenAIRealtimeSpeechCollector {
    private(set) var pcm = Data()

    /// Applies one server event and returns true once the response is complete.
    mutating func apply(_ data: Data) throws -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenAIPluginError.apiError("OpenAI returned an invalid speech response.")
        }
        guard let type = json["type"] as? String else { return false }

        switch type {
        case "response.output_audio.delta":
            try appendAudio(json["delta"])
            return false
        case "error":
            throw Self.failure(json["error"] as? [String: Any])
        case "response.done":
            try Self.ensureCompleted(json["response"])
            return true
        default:
            return false
        }
    }

    private mutating func appendAudio(_ delta: Any?) throws {
        guard let base64 = delta as? String, let bytes = Data(base64Encoded: base64) else {
            throw OpenAIPluginError.apiError("OpenAI returned an invalid speech response.")
        }
        guard pcm.count + bytes.count <= OpenAITTSConfiguration.maxPCMBytes else {
            throw OpenAIPluginError.apiError("Speech audio exceeds two minutes.")
        }
        pcm.append(bytes)
    }

    private static func ensureCompleted(_ response: Any?) throws {
        guard let response = response as? [String: Any] else {
            throw OpenAIPluginError.apiError("OpenAI returned an invalid speech response.")
        }
        let status = response["status"] as? String
        if status == "completed" {
            return
        }
        if status == "failed",
           let details = response["status_details"] as? [String: Any],
           let error = details["error"] as? [String: Any] {
            throw failure(error)
        }
        throw PluginTranscriptionError.apiError("OpenAI stopped the speech before it was complete.")
    }

    private static func failure(_ error: [String: Any]?) -> Error {
        let code = error?["code"] as? String
        let type = error?["type"] as? String
        if code == "invalid_api_key" || type == "authentication_error" {
            return PluginTranscriptionError.invalidApiKey
        }
        if code == "rate_limit_exceeded" || code == "insufficient_quota" || type == "rate_limit_error" {
            return PluginTranscriptionError.rateLimited
        }
        if type == "server_error" {
            return PluginTranscriptionError.apiError("OpenAI speech failed on the server.")
        }
        return PluginTranscriptionError.apiError("OpenAI rejected the speech request.")
    }
}

protocol OpenAIRealtimeSpeechSocket: AnyObject, Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func close()
}

private final class OpenAIURLSessionSpeechSocket: OpenAIRealtimeSpeechSocket, @unchecked Sendable {
    private let urlSession: URLSession
    private let webSocketTask: URLSessionWebSocketTask

    private init(urlSession: URLSession, webSocketTask: URLSessionWebSocketTask) {
        self.urlSession = urlSession
        self.webSocketTask = webSocketTask
    }

    static func connect(apiKey: String) async throws -> OpenAIURLSessionSpeechSocket {
        try OpenAINetworkAccessPolicy.ensureAccessIsAllowed()
        let request = try OpenAITTSConfiguration.makeRequest(apiKey: apiKey)
        let openWaiter = OpenAIRealtimeWebSocketOpenWaiter()
        let delegate = OpenAIRealtimeWebSocketDelegate(openWaiter: openWaiter)
        let urlSession = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let webSocketTask = urlSession.webSocketTask(with: request)
        let socket = OpenAIURLSessionSpeechSocket(urlSession: urlSession, webSocketTask: webSocketTask)

        webSocketTask.resume()
        do {
            try await OpenAIRealtimeTranscriptionSession.waitForSocketOpen(openWaiter)
        } catch {
            let statusCode = (webSocketTask.response as? HTTPURLResponse)?.statusCode
            socket.close()
            switch statusCode {
            case 401:
                throw PluginTranscriptionError.invalidApiKey
            case 429:
                throw PluginTranscriptionError.rateLimited
            default:
                throw error
            }
        }
        return socket
    }

    func send(_ text: String) async throws {
        try await webSocketTask.send(.string(text))
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await webSocketTask.receive()
    }

    func close() {
        webSocketTask.cancel(with: .normalClosure, reason: nil)
        urlSession.finishTasksAndInvalidate()
    }
}

/// Sends one text to the realtime model and collects the spoken PCM until the response is done.
enum OpenAIRealtimeSpeech {
    static func synthesize(
        apiKey: String,
        text: String,
        voice: String,
        instructions: String?
    ) async throws -> Data {
        try await synthesize(
            connect: { try await OpenAIURLSessionSpeechSocket.connect(apiKey: apiKey) },
            text: text,
            voice: voice,
            instructions: instructions
        )
    }

    static func synthesize(
        connect: @Sendable () async throws -> any OpenAIRealtimeSpeechSocket,
        text: String,
        voice: String,
        instructions: String?,
        timeoutNanoseconds: UInt64 = OpenAITTSConfiguration.requestTimeoutNanoseconds
    ) async throws -> Data {
        let events = [
            try jsonString(OpenAITTSConfiguration.sessionUpdatePayload(voice: voice, instructions: instructions)),
            try jsonString(OpenAITTSConfiguration.textItemPayload(text: text)),
            try jsonString(OpenAITTSConfiguration.responseCreatePayload),
        ]
        let socket = try await connect()
        defer { socket.close() }

        do {
            return try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask {
                    // Receive while sending: with an invalid key OpenAI accepts the connection, sends an
                    // error event and closes it, so a later send fails before that event would be read.
                    // The send is not awaited on failure, because a send on a closed socket may never return;
                    // closing the socket below ends it.
                    let sender = Task { try await Self.send(events, over: socket) }
                    defer { sender.cancel() }
                    var collector = OpenAIRealtimeSpeechCollector()
                    while true {
                        try Task.checkCancellation()
                        let message = try await socket.receive()
                        guard let data = Self.data(from: message) else { continue }
                        if try collector.apply(data) {
                            try await sender.value
                            return collector.pcm
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    throw PluginTranscriptionError.networkError("OpenAI speech request timed out.")
                }

                // Closing the socket ends a receive that does not observe task cancellation.
                defer {
                    group.cancelAll()
                    socket.close()
                }
                guard let pcm = try await group.next() else {
                    throw PluginTranscriptionError.networkError("OpenAI speech request failed.")
                }
                return pcm
            }
        } catch {
            try Task.checkCancellation()
            if error is PluginTranscriptionError || error is OpenAIPluginError || error is CancellationError {
                throw error
            }
            throw PluginTranscriptionError.networkError(
                "OpenAI closed the speech connection before the audio was complete."
            )
        }
    }

    private static func send(_ events: [String], over socket: any OpenAIRealtimeSpeechSocket) async throws {
        for event in events {
            try await socket.send(event)
        }
    }

    private static func jsonString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let string = String(data: data, encoding: .utf8) else {
            throw OpenAIPluginError.apiError("Failed to encode realtime event")
        }
        return string
    }

    private static func data(from message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .string(let text):
            return text.data(using: .utf8)
        case .data:
            return nil
        @unknown default:
            return nil
        }
    }
}

protocol OpenAITTSAudioPlayback: AnyObject, Sendable {
    var onDrained: (@Sendable () -> Void)? { get set }
    func start(sampleRate: Int) throws
    func appendPCM16(_ data: Data) throws
    func finishInput()
    func stop()
}

final class OpenAITTSPlaybackSession: TTSPlaybackSession, @unchecked Sendable {
    private struct State {
        var isActive = true
        var onFinish: (@Sendable () -> Void)?
        var task: Task<Void, Never>?
    }

    private let audioPlayback: OpenAITTSAudioPlayback
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(task: Task<Void, Never>?, audioPlayback: OpenAITTSAudioPlayback) {
        self.audioPlayback = audioPlayback
        state.withLock { $0.task = task }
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

    func attachTask(_ task: Task<Void, Never>) {
        state.withLock { $0.task = task }
    }

    func stop() {
        let result = state.withLock { state -> ((@Sendable () -> Void)?, Task<Void, Never>?, Bool) in
            guard state.isActive else { return (nil, nil, false) }
            state.isActive = false
            return (state.onFinish, state.task, true)
        }
        guard result.2 else { return }
        result.1?.cancel()
        audioPlayback.stop()
        result.0?()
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

private final class OpenAIAVAudioPlayback: OpenAITTSAudioPlayback, @unchecked Sendable {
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
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false) else {
            throw OpenAIPluginError.playbackUnavailable("Could not create audio format")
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
            throw OpenAIPluginError.playbackUnavailable("Audio playback was not started")
        }

        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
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

// MARK: - Plugin Entry Point

@objc(OpenAIPlugin)
final class OpenAIPlugin: NSObject,
    LanguageHintDictionaryTermHintTranscriptionEnginePlugin,
    LiveLanguageHintDictionaryTermHintTranscriptionCapablePlugin,
    DictionaryTermsCapabilityProviding,
    LLMProviderPlugin,
    LLMEffortControllableProvider,
    LLMModelSelectable,
    TTSProviderPlugin,
    PluginAuthRoleStatusProviding,
    @unchecked Sendable
{
    static let pluginId = "com.typewhisper.openai"
    static let pluginName = "OpenAI"

    fileprivate var host: HostServices?
    fileprivate var _apiKey: String?
    fileprivate var _selectedModelId: String?
    fileprivate var _selectedLLMModelId: String?
    fileprivate var _fetchedLLMModels: [OpenAIFetchedModel] = []
    fileprivate var _fetchedChatGPTModels: [OpenAIChatGPTModel] = []
    fileprivate var _selectedVoiceId: String?
    fileprivate var _ttsInstructions: String = ""
    /// The current time, for models OpenAI shuts down on a date. Tests replace it.
    var currentDate: @Sendable () -> Date = { Date() }
    /// Turns text into 24 kHz PCM16. Tests replace it to run speech without a network connection.
    var speechSynthesizer: @Sendable (
        _ apiKey: String,
        _ text: String,
        _ voice: String,
        _ instructions: String?
    ) async throws -> Data = { apiKey, text, voice, instructions in
        try await OpenAIRealtimeSpeech.synthesize(
            apiKey: apiKey,
            text: text,
            voice: voice,
            instructions: instructions
        )
    }
    fileprivate var _transcriptionContext: String = ""
    fileprivate var _liveTranscriptionDelay: OpenAILiveTranscriptionDelay = .low
    fileprivate var _authMode: OpenAIAuthMode = .apiKey
    #if !APPSTORE
    /// Tests replace it, so that they do not share an account.
    var chatGPT = OpenAIChatGPTAccount.shared
    #endif
    fileprivate var _reasoningEffort: OpenAIReasoningEffort = .medium
    fileprivate var _llmTemperatureModeRaw: String = PluginLLMTemperatureMode.providerDefault.rawValue
    fileprivate var _llmTemperatureValue: Double = 0.3

    private let transcriptionHelper = PluginOpenAITranscriptionHelper(
        baseURL: "https://api.openai.com",
        responseFormat: "verbose_json"
    )
    private let contextAwareFileTranscriptionClient = OpenAIContextAwareFileTranscriptionClient()

    typealias RealtimeSessionConnector = @Sendable (
        _ apiKey: String,
        _ configuration: OpenAIRealtimeTranscriptionConfiguration,
        _ onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession
    /// Tests replace it. Finished recordings go through it.
    var realtimeSessionConnector: RealtimeSessionConnector = { apiKey, configuration, onProgress in
        try await OpenAIRealtimeTranscriptionSession.connect(
            apiKey: apiKey,
            configuration: configuration,
            onProgress: onProgress
        )
    }

    private let chatHelper = PluginOpenAIChatHelper(baseURL: "https://api.openai.com")

    private static let openAIAPIKeyCredentialLabel = "OpenAI API key"
    private static let chatGPTLoginCredentialLabel = "ChatGPT Login"
    #if APPSTORE
    private static let apiKeyOrChatGPTCredentialLabel = openAIAPIKeyCredentialLabel
    #else
    private static let apiKeyOrChatGPTCredentialLabel = "OpenAI API key or ChatGPT Login"
    #endif
    private static let transcriptionRequiresAPIKeyReason = "ChatGPT Login only enables prompt processing. OpenAI transcription requires an OpenAI API key."
    private static let ttsRequiresAPIKeyReason = "ChatGPT Login only enables prompt processing. OpenAI text-to-speech requires an OpenAI API key."
    #if APPSTORE
    private static let llmRequiresCredentialsReason = "OpenAI prompt processing requires an OpenAI API key."
    #else
    private static let llmRequiresCredentialsReason = "OpenAI prompt processing requires an OpenAI API key or ChatGPT Login."
    #endif

    private static let storageKeys = (
        apiKey: "api-key",
        authMode: "authMode",
        reasoningEffort: "reasoningEffort",
        selectedModel: "selectedModel",
        selectedLLMModel: "selectedLLMModel",
        selectedVoice: "selectedVoice",
        ttsInstructions: "ttsInstructions",
        transcriptionContext: "transcriptionContext",
        liveTranscriptionDelay: "liveTranscriptionDelay",
        llmTemperatureMode: "llmTemperatureMode",
        llmTemperatureValue: "llmTemperatureValue",
        fetchedLLMModels: "fetchedLLMModels",
        fetchedChatGPTModels: "fetchedChatGPTModels",
        chatGPTPlanConfirmationShown: "chatGPTPlanConfirmationShown"
    )

    /// Offered until OpenAI's list for the account has been fetched.
    private static let chatGPTFallbackModels: [PluginModelInfo] = [
        PluginModelInfo(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol"),
        PluginModelInfo(id: "gpt-6.1-sol", displayName: "GPT-6.1 Sol"),
        PluginModelInfo(id: "gpt-6.1-terra", displayName: "GPT-6.1 Terra"),
        PluginModelInfo(id: "gpt-6-sol", displayName: "GPT-6 Sol"),
        PluginModelInfo(id: "gpt-6-luna", displayName: "GPT-6 Luna"),
        PluginModelInfo(id: "gpt-5.6-sol", displayName: "GPT-5.6 Sol"),
        PluginModelInfo(id: "gpt-5.6-terra", displayName: "GPT-5.6 Terra"),
        PluginModelInfo(id: "gpt-5.6-luna", displayName: "GPT-5.6 Luna"),
    ]

    // GPT-4.1 Nano and o4-mini are left out: OpenAI shut both down on 23 October 2026.
    private static let fallbackLLMModels: [PluginModelInfo] = [
        PluginModelInfo(id: "gpt-5.5", displayName: "GPT-5.5"),
        PluginModelInfo(id: "gpt-4.1-mini", displayName: "GPT-4.1 Mini"),
        PluginModelInfo(id: "gpt-4.1", displayName: "GPT-4.1"),
        PluginModelInfo(id: "gpt-4o", displayName: "GPT-4o"),
        PluginModelInfo(id: "gpt-4o-mini", displayName: "GPT-4o Mini"),
    ]

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _apiKey = host.loadSecret(key: Self.storageKeys.apiKey)
        #if !APPSTORE
        chatGPT.activate(host: host)

        if let rawMode = host.userDefault(forKey: Self.storageKeys.authMode) as? String,
           let authMode = OpenAIAuthMode(rawValue: rawMode) {
            _authMode = authMode
        }
        #endif
        if let rawReasoningEffort = host.userDefault(forKey: Self.storageKeys.reasoningEffort) as? String,
           let reasoningEffort = OpenAIReasoningEffort(rawValue: rawReasoningEffort) {
            _reasoningEffort = reasoningEffort
        }

        if let data = host.userDefault(forKey: Self.storageKeys.fetchedLLMModels) as? Data,
           let models = try? JSONDecoder().decode([OpenAIFetchedModel].self, from: data) {
            _fetchedLLMModels = models
        }
        #if !APPSTORE
        if let data = host.userDefault(forKey: Self.storageKeys.fetchedChatGPTModels) as? Data,
           let cache = try? JSONDecoder().decode(OpenAIChatGPTModelCache.self, from: data),
           cache.clientID == chatGPT.activeRegistration?.clientID {
            _fetchedChatGPTModels = cache.models
        }
        #endif

        _selectedModelId = host.userDefault(forKey: Self.storageKeys.selectedModel) as? String
            ?? transcriptionModels.first?.id
        _selectedLLMModelId = host.userDefault(forKey: Self.storageKeys.selectedLLMModel) as? String
            ?? supportedModels.first?.id
        _selectedVoiceId = host.userDefault(forKey: Self.storageKeys.selectedVoice) as? String
            ?? OpenAITTSConfiguration.defaultVoiceId
        _ttsInstructions = host.userDefault(forKey: Self.storageKeys.ttsInstructions) as? String ?? ""
        _transcriptionContext = host.userDefault(forKey: Self.storageKeys.transcriptionContext) as? String ?? ""
        if let rawDelay = host.userDefault(forKey: Self.storageKeys.liveTranscriptionDelay) as? String,
           let delay = OpenAILiveTranscriptionDelay(rawValue: rawDelay) {
            _liveTranscriptionDelay = delay
        } else {
            _liveTranscriptionDelay = .low
        }
        _llmTemperatureModeRaw = host.userDefault(forKey: Self.storageKeys.llmTemperatureMode) as? String
            ?? PluginLLMTemperatureMode.providerDefault.rawValue
        _llmTemperatureValue = host.userDefault(forKey: Self.storageKeys.llmTemperatureValue) as? Double
            ?? 0.3

        normalizeSelectedLLMModel()
    }

    func deactivate() {
        host = nil
        #if !APPSTORE
        chatGPT.deactivate()
        #endif
    }

    // MARK: - PluginAuthRoleStatusProviding

    func authStatus(for role: PluginAuthRole) -> PluginAuthRoleStatus {
        switch role {
        case .transcription:
            guard normalizedAPIKey != nil else {
                return .unavailable(
                    reason: _authMode == .chatGPT
                        ? Self.transcriptionRequiresAPIKeyReason
                        : "OpenAI transcription requires an OpenAI API key.",
                    requiredCredentialLabel: Self.openAIAPIKeyCredentialLabel
                )
            }
            return .available

        case .llm:
            guard isAvailable else {
                return .unavailable(
                    reason: _authMode == .chatGPT
                        ? chatGPTUnavailableReason
                        : Self.llmRequiresCredentialsReason,
                    requiredCredentialLabel: _authMode == .chatGPT
                        ? Self.chatGPTLoginCredentialLabel
                        : Self.apiKeyOrChatGPTCredentialLabel
                )
            }
            return .available

        case .tts:
            guard normalizedAPIKey != nil else {
                return .unavailable(
                    reason: _authMode == .chatGPT
                        ? Self.ttsRequiresAPIKeyReason
                        : "OpenAI text-to-speech requires an OpenAI API key.",
                    requiredCredentialLabel: Self.openAIAPIKeyCredentialLabel
                )
            }
            return .available
        }
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "openai" }
    #if APPSTORE
    var providerDisplayName: String { "OpenAI" }
    #else
    var providerDisplayName: String { "OpenAI / ChatGPT" }
    #endif

    var isConfigured: Bool {
        guard let key = _apiKey else { return false }
        return !key.isEmpty
    }

    var transcriptionModels: [PluginModelInfo] {
        OpenAITranscriptionModelCapability.available(at: currentDate()).map(\.modelInfo)
    }

    /// A saved model that OpenAI has shut down reads as GPT Transcribe. The saved setting stays.
    var selectedModelId: String? {
        _selectedModelId.map { currentModelId(forModelId: $0) ?? $0 }
    }

    func selectModel(_ modelId: String) {
        _selectedModelId = modelId
        host?.setUserDefault(modelId, forKey: Self.storageKeys.selectedModel)
    }

    /// The current model for a saved ID, so a workflow saved with a model OpenAI has shut down
    /// shows and saves GPT Transcribe. Nil for an ID OpenAI never offered here.
    @objc(currentModelIdForModelId:)
    func currentModelId(forModelId modelId: String) -> String? {
        OpenAITranscriptionModelCapability.current(for: modelId, at: currentDate())?.modelInfo.id
    }

    /// Only Whisper 1 translates, until OpenAI shuts it down.
    var supportsTranslation: Bool {
        OpenAITranscriptionModelCapability.available(at: currentDate()).contains { $0.supportsTranslation }
    }
    var supportsStreaming: Bool { true }
    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }

    var supportedLanguages: [String] {
        [
            "af", "am", "ar", "as", "az", "ba", "be", "bg", "bn", "bo",
            "br", "bs", "ca", "cs", "cy", "da", "de", "el", "en", "es",
            "et", "eu", "fa", "fi", "fo", "fr", "gl", "gu", "ha", "haw",
            "he", "hi", "hr", "ht", "hu", "hy", "id", "is", "it", "ja",
            "jw", "ka", "kk", "km", "kn", "ko", "la", "lb", "ln", "lo",
            "lt", "lv", "mg", "mi", "mk", "ml", "mn", "mr", "ms", "mt",
            "my", "ne", "nl", "nn", "no", "oc", "pa", "pl", "ps", "pt",
            "ro", "ru", "sa", "sd", "si", "sk", "sl", "sn", "so", "sq",
            "sr", "su", "sv", "sw", "ta", "te", "tg", "th", "tk", "tl",
            "tr", "tt", "uk", "ur", "uz", "vi", "vo", "yi", "yo", "yue",
            "zh",
        ]
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await performTranscription(
            audio: audio,
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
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
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: languageSelection,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: dictionaryTermHints,
            onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }
        let capability = try selectedTranscriptionCapability()
        try validateTranslationRequest(translate, capability: capability)

        guard capability.isRealtime else {
            return OpenAIFileTranscriptionSession(
                transcribe: { [self] audio in
                    try await performTranscription(
                        audio: audio,
                        languageSelection: languageSelection,
                        translate: translate,
                        prompt: prompt,
                        dictionaryTermHints: dictionaryTermHints,
                        onProgress: { _ in true },
                        apiKeyOverride: apiKey,
                        capabilityOverride: capability
                    )
                },
                onProgress: onProgress
            )
        }

        return try await OpenAIRealtimeTranscriptionSession.connect(
            apiKey: apiKey,
            configuration: realtimeConfiguration(
                capability: capability,
                languageSelection: languageSelection,
                hostPrompt: prompt,
                dictionaryTermHints: dictionaryTermHints
            ),
            onProgress: onProgress
        )
    }

    private func performTranscription(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        apiKeyOverride: String? = nil,
        capabilityOverride: OpenAITranscriptionModelCapability? = nil
    ) async throws -> PluginTranscriptionResult {
        guard let apiKey = apiKeyOverride ?? normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }
        let capability: OpenAITranscriptionModelCapability
        if let capabilityOverride {
            capability = capabilityOverride
        } else {
            capability = try selectedTranscriptionCapability()
        }
        try validateTranslationRequest(translate, capability: capability)

        switch capability.transport {
        case .legacyFile(let responseFormat):
            return try await transcriptionHelper.transcribeCompressedAudioWithWavFallback(
                audio: audio,
                apiKey: apiKey,
                modelName: capability.modelInfo.id,
                language: Self.legacyLanguage(from: languageSelection),
                translate: translate,
                prompt: prompt,
                requestTimeout: 30,
                responseFormat: responseFormat
            )

        case .contextAwareFile:
            return try await contextAwareFileTranscriptionClient.transcribe(
                audio: audio,
                apiKey: apiKey,
                modelID: capability.modelInfo.id,
                prompt: normalizedTranscriptionContext,
                keywords: Self.normalizedKeywords(from: dictionaryTermHints),
                languages: OpenAIRealtimeTranscriptionConfiguration.normalizedLanguages(
                    from: languageSelection
                )
            )

        case .legacyRealtime, .contextAwareRealtime:
            return try await transcribeRealtime(
                audio: audio,
                apiKey: apiKey,
                configuration: realtimeConfiguration(
                    capability: capability,
                    languageSelection: languageSelection,
                    hostPrompt: prompt,
                    dictionaryTermHints: dictionaryTermHints
                ),
                onProgress: onProgress
            )
        }
    }

    private func selectedTranscriptionCapability() throws -> OpenAITranscriptionModelCapability {
        guard let modelID = _selectedModelId else {
            throw PluginTranscriptionError.noModelSelected
        }
        guard let capability = OpenAITranscriptionModelCapability.current(for: modelID, at: currentDate()) else {
            throw PluginTranscriptionError.apiError(
                "Unsupported OpenAI transcription model: \(modelID)"
            )
        }
        return capability
    }

    private func validateTranslationRequest(
        _ translate: Bool,
        capability: OpenAITranscriptionModelCapability
    ) throws {
        guard !translate || capability.supportsTranslation else {
            throw PluginTranscriptionError.apiError("Translate requires Whisper 1.")
        }
    }

    private func realtimeConfiguration(
        capability: OpenAITranscriptionModelCapability,
        languageSelection: PluginLanguageSelection,
        hostPrompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) -> OpenAIRealtimeTranscriptionConfiguration {
        switch capability.transport {
        case .legacyRealtime:
            return OpenAIRealtimeTranscriptionConfiguration(
                modelID: capability.modelInfo.id,
                languageSelection: PluginLanguageSelection(
                    requestedLanguage: Self.legacyLanguage(from: languageSelection)
                ),
                prompt: hostPrompt,
                keywords: [],
                delay: nil
            )
        case .contextAwareRealtime:
            return OpenAIRealtimeTranscriptionConfiguration(
                modelID: capability.modelInfo.id,
                languageSelection: languageSelection,
                prompt: normalizedTranscriptionContext,
                keywords: Self.normalizedKeywords(from: dictionaryTermHints),
                delay: _liveTranscriptionDelay
            )
        case .legacyFile, .contextAwareFile:
            preconditionFailure("A file model cannot create a realtime configuration.")
        }
    }

    private static func legacyLanguage(from selection: PluginLanguageSelection) -> String? {
        OpenAIRealtimeTranscriptionConfiguration.normalizedLanguages(from: selection).first
    }

    private static func normalizedKeywords(
        from dictionaryTermHints: [PluginDictionaryTermHint]
    ) -> [String] {
        PluginDictionaryTerms.normalizedTermHints(from: dictionaryTermHints)
            .map(\.text)
            .filter { keyword in
                !keyword.contains("<")
                    && !keyword.contains(">")
                    && !keyword.contains("\r")
                    && !keyword.contains("\n")
            }
    }

    private var normalizedTranscriptionContext: String? {
        let context = _transcriptionContext.trimmingCharacters(in: .whitespacesAndNewlines)
        return context.isEmpty ? nil : context
    }

    // MARK: - LLMProviderPlugin

    var providerName: String { "OpenAI" }

    var isAvailable: Bool {
        switch _authMode {
        case .apiKey:
            return isConfigured
        case .chatGPT:
            return hasChatGPTCredentials
        }
    }

    var supportedModels: [PluginModelInfo] {
        if _authMode == .chatGPT {
            if !_fetchedChatGPTModels.isEmpty {
                return _fetchedChatGPTModels.map {
                    PluginModelInfo(id: $0.id, displayName: $0.displayName)
                }
            }
            return Self.chatGPTFallbackModels
        }
        if !_fetchedLLMModels.isEmpty {
            return _fetchedLLMModels.map { PluginModelInfo(id: $0.id, displayName: $0.id) }
        }
        return Self.fallbackLLMModels
    }

    func process(systemPrompt: String, userText: String, model: String?) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting,
            effort: nil
        )
    }

    func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective
    ) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: temperatureDirective,
            effort: nil
        )
    }

    // MARK: - LLMEffortControllableProvider

    // The plugin adopts only the effort protocol, not the temperature one: a
    // workflow temperature can't take effect for ChatGPT Login or most GPT-5
    // models (#987), so requests keep the plugin's temperature setting.

    /// A nil effort (the host's "Provider Default") uses the Reasoning Effort
    /// setting, or the model's default when the model doesn't offer it.
    func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        effort: String?
    ) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting,
            effort: effort
        )
    }

    /// The levels the model takes; empty for models without reasoning effort,
    /// so the host shows no effort picker for them.
    func supportedEfforts(for model: String?) -> [PluginLLMEffortInfo] {
        Self.supportedReasoningEfforts(for: resolvedLLMModelId(model)).map {
            PluginLLMEffortInfo(id: $0.rawValue, displayName: $0.localizedName)
        }
    }

    /// What a request without an explicit effort uses, for the host's
    /// "Provider Default" label.
    func defaultEffortId(for model: String?) -> String? {
        Self.effectiveReasoningEffort(_reasoningEffort, for: resolvedLLMModelId(model))?.rawValue
    }

    /// The model a workflow or fallback entry on "Provider Default" uses.
    @objc var preferredModelId: String? { _selectedLLMModelId }

    private func resolvedLLMModelId(_ model: String?) -> String {
        model ?? _selectedLLMModelId ?? supportedModels.first?.id ?? Self.fallbackLLMModels[0].id
    }

    private func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective,
        effort: String?
    ) async throws -> String {
        let modelId = resolvedLLMModelId(model)
        let reasoningEffort = Self.requestReasoningEffort(
            effort,
            preferred: _reasoningEffort,
            for: modelId
        )?.rawValue

        switch _authMode {
        case .apiKey:
            guard let apiKey = _apiKey, !apiKey.isEmpty else {
                throw PluginChatError.notConfigured
            }
            if Self.usesResponsesAPI(for: modelId) {
                return try await OpenAIResponsesClient(apiKey: apiKey).process(
                    systemPrompt: systemPrompt,
                    userText: userText,
                    model: modelId,
                    reasoningEffort: reasoningEffort,
                    temperature: resolvedTemperature(
                        for: modelId,
                        reasoningEffort: reasoningEffort,
                        temperatureDirective: temperatureDirective
                    )
                )
            }
            return try await chatHelper.process(
                apiKey: apiKey,
                model: modelId,
                systemPrompt: systemPrompt,
                userText: userText,
                maxOutputTokenParameter: Self.outputTokenParameter(for: modelId),
                reasoningEffort: reasoningEffort,
                temperature: resolvedTemperature(
                    for: modelId,
                    reasoningEffort: reasoningEffort,
                    temperatureDirective: temperatureDirective
                )
            )
        case .chatGPT:
            #if APPSTORE
            throw PluginChatError.notConfigured
            #else
            guard !PluginLLMRequestOrigin.isOtherProgram else { throw PluginPersonalPlanRefusal() }
            return try await processWithChatGPT(
                systemPrompt: systemPrompt,
                userText: userText,
                model: modelId,
                reasoningEffort: reasoningEffort
            )
            #endif
        }
    }

    func selectLLMModel(_ modelId: String) {
        _selectedLLMModelId = modelId
        host?.setUserDefault(modelId, forKey: Self.storageKeys.selectedLLMModel)
    }

    var selectedLLMModelId: String? { _selectedLLMModelId }
    fileprivate var reasoningEffort: OpenAIReasoningEffort { _reasoningEffort }
    fileprivate var llmTemperatureMode: PluginLLMTemperatureMode {
        PluginLLMTemperatureMode(rawValue: _llmTemperatureModeRaw) ?? .providerDefault
    }
    fileprivate var llmTemperatureValue: Double { _llmTemperatureValue }

    fileprivate func setReasoningEffort(_ effort: OpenAIReasoningEffort) {
        // The settings view writes the loaded value back when it appears.
        guard _reasoningEffort != effort else { return }
        _reasoningEffort = effort
        host?.setUserDefault(effort.rawValue, forKey: Self.storageKeys.reasoningEffort)
        // The host labels its "Provider Default" effort with defaultEffortId(for:).
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func setLLMTemperatureMode(_ mode: PluginLLMTemperatureMode) {
        _llmTemperatureModeRaw = mode.rawValue
        host?.setUserDefault(mode.rawValue, forKey: Self.storageKeys.llmTemperatureMode)
    }

    fileprivate func setLLMTemperatureValue(_ value: Double) {
        let clamped = min(max(value, 0.0), 2.0)
        _llmTemperatureValue = clamped
        host?.setUserDefault(clamped, forKey: Self.storageKeys.llmTemperatureValue)
    }

    // MARK: - TTSProviderPlugin

    var availableVoices: [PluginVoiceInfo] {
        OpenAITTSConfiguration.availableVoices
    }

    var selectedVoiceId: String? {
        _selectedVoiceId ?? OpenAITTSConfiguration.defaultVoiceId
    }

    var settingsSummary: String? {
        let voice = availableVoices.first { $0.id == selectedVoiceId }?.displayName
            ?? selectedVoiceId.flatMap { OpenAITTSConfiguration.retiredVoices[$0] }
            ?? selectedVoiceId
            ?? "Marin"
        return "Voice: \(voice); OpenAI"
    }

    func selectVoice(_ voiceId: String?) {
        _selectedVoiceId = voiceId ?? OpenAITTSConfiguration.defaultVoiceId
        host?.setUserDefault(_selectedVoiceId, forKey: Self.storageKeys.selectedVoice)
        host?.notifyCapabilitiesChanged()
    }

    func speak(_ request: TTSSpeakRequest) async throws -> any TTSPlaybackSession {
        guard let apiKey = normalizedAPIKey else {
            throw PluginTranscriptionError.notConfigured
        }

        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw OpenAIPluginError.apiError("TTS text is empty.")
        }

        guard text.count <= 4_000 else {
            throw OpenAIPluginError.apiError("Speech is limited to 4,000 characters.")
        }

        let voice = selectedVoiceId.flatMap { $0.isEmpty ? nil : $0 } ?? OpenAITTSConfiguration.defaultVoiceId
        if let message = OpenAITTSConfiguration.unavailableVoiceMessage(for: voice) {
            throw OpenAIPluginError.apiError(message)
        }

        let pcm = try await speechSynthesizer(apiKey, text, voice, _ttsInstructions)
        guard !pcm.isEmpty, pcm.count % MemoryLayout<Int16>.size == 0 else {
            throw OpenAIPluginError.apiError("Speech audio is empty or malformed.")
        }
        try Task.checkCancellation()

        let playback = OpenAIAVAudioPlayback()
        do {
            try playback.start(sampleRate: OpenAITTSConfiguration.sampleRate)
            let session = OpenAITTSPlaybackSession(task: nil, audioPlayback: playback)
            try playback.appendPCM16(pcm)
            playback.finishInput()
            return session
        } catch {
            playback.stop()
            throw error
        }
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(OpenAISettingsView(plugin: self))
    }

    // MARK: - Internal State

    fileprivate var authMode: OpenAIAuthMode { _authMode }
    fileprivate var hasChatGPTCredentials: Bool {
        #if APPSTORE
        false
        #else
        chatGPT.status == .connected
        #endif
    }

    private var chatGPTUnavailableReason: String {
        #if APPSTORE
        Self.llmRequiresCredentialsReason
        #else
        (chatGPT.unavailableError ?? .notSignedIn).localizedDescription
        #endif
    }

    /// Whether requests use the ChatGPT plan of the signed-in user, which OpenAI allows for
    /// TypeWhisper itself but not for other programs. The host finds this method by its name and
    /// leaves the plugin out for them.
    @objc func usesPersonalLLMPlan() -> NSNumber {
        NSNumber(value: _authMode == .chatGPT)
    }

    fileprivate func supportedReasoningEfforts(for modelID: String) -> [OpenAIReasoningEffort] {
        Self.supportedReasoningEfforts(for: modelID)
    }

    fileprivate func effectiveReasoningEffort(for modelID: String) -> OpenAIReasoningEffort? {
        Self.effectiveReasoningEffort(_reasoningEffort, for: modelID)
    }

    fileprivate func supportsCustomTemperature(for modelID: String) -> Bool {
        let reasoningEffort = Self.effectiveReasoningEffort(_reasoningEffort, for: modelID)?.rawValue
        return Self.supportsCustomTemperature(for: modelID, reasoningEffort: reasoningEffort)
    }

    fileprivate func resolvedTemperature(
        for modelID: String,
        reasoningEffort: String?,
        temperatureDirective: PluginLLMTemperatureDirective
    ) -> Double? {
        switch temperatureDirective {
        case .providerDefault:
            return Self.chatCompletionTemperature(for: modelID, reasoningEffort: reasoningEffort)
        case .custom(let value):
            return Self.supportsCustomTemperature(for: modelID, reasoningEffort: reasoningEffort) ? value : nil
        case .inheritProviderSetting:
            switch llmTemperatureMode {
            case .providerDefault, .inheritProviderSetting:
                return Self.chatCompletionTemperature(for: modelID, reasoningEffort: reasoningEffort)
            case .custom:
                return Self.supportsCustomTemperature(for: modelID, reasoningEffort: reasoningEffort) ? _llmTemperatureValue : nil
            }
        }
    }

    fileprivate func setAuthMode(_ mode: OpenAIAuthMode) {
        _authMode = mode
        host?.setUserDefault(mode.rawValue, forKey: Self.storageKeys.authMode)
        normalizeSelectedLLMModel()
        host?.notifyCapabilitiesChanged()
    }

    func setApiKey(_ key: String) {
        _apiKey = key
        if let host {
            do {
                try host.storeSecret(key: Self.storageKeys.apiKey, value: key)
            } catch {
                print("[OpenAIPlugin] Failed to store API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func removeApiKey() {
        _apiKey = nil
        if let host {
            do {
                try host.storeSecret(key: Self.storageKeys.apiKey, value: "")
            } catch {
                print("[OpenAIPlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func validateApiKey(_ key: String) async -> Bool {
        await transcriptionHelper.validateApiKey(key)
    }

    fileprivate func setFetchedLLMModels(_ models: [OpenAIFetchedModel]) {
        _fetchedLLMModels = models
        if let data = try? JSONEncoder().encode(models) {
            host?.setUserDefault(data, forKey: Self.storageKeys.fetchedLLMModels)
        }
        normalizeSelectedLLMModel()
        host?.notifyCapabilitiesChanged()
    }

    #if !APPSTORE
    fileprivate func setFetchedChatGPTModels(_ models: [OpenAIChatGPTModel]) {
        _fetchedChatGPTModels = models
        let cache = OpenAIChatGPTModelCache(clientID: chatGPT.activeRegistration?.clientID, models: models)
        if let data = try? JSONEncoder().encode(cache) {
            host?.setUserDefault(data, forKey: Self.storageKeys.fetchedChatGPTModels)
        }
        normalizeSelectedLLMModel()
        host?.notifyCapabilitiesChanged()
    }
    #endif

    @discardableResult
    func refreshFetchedLLMModels() async -> [OpenAIFetchedModel] {
        guard _authMode == .apiKey else { return [] }
        let models = await fetchLLMModels()
        guard !models.isEmpty else { return [] }
        setFetchedLLMModels(models)
        return models
    }

    @discardableResult
    func refreshAvailableLLMModels() async -> [PluginModelInfo] {
        switch _authMode {
        case .apiKey:
            let models = await refreshFetchedLLMModels()
            return models.map { PluginModelInfo(id: $0.id, displayName: $0.id) }
        case .chatGPT:
            #if APPSTORE
            return []
            #else
            let clientID = chatGPT.activeRegistration?.clientID
            let models = await fetchChatGPTModels()
            // The list belongs to the account it was fetched for.
            guard !models.isEmpty, clientID == chatGPT.activeRegistration?.clientID else { return [] }
            setFetchedChatGPTModels(models)
            return models.map { PluginModelInfo(id: $0.id, displayName: $0.displayName) }
            #endif
        }
    }

    fileprivate func fetchLLMModels() async -> [OpenAIFetchedModel] {
        guard let apiKey = _apiKey, !apiKey.isEmpty,
              let url = URL(string: "https://api.openai.com/v1/models") else { return [] }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return [] }

            struct ModelsResponse: Decodable {
                let data: [OpenAIFetchedModel]
            }

            let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
            return decoded.data
                .filter { Self.isChatModel($0.id) }
                .sorted { $0.id < $1.id }
        } catch {
            return []
        }
    }

    #if !APPSTORE
    private func fetchChatGPTModels() async -> [OpenAIChatGPTModel] {
        struct Response: Decodable {
            let models: [OpenAIChatGPTModel]
        }

        do {
            var request = URLRequest(url: OpenAIChatGPTService.modelsURL)
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 10
            let (data, response, token) = try await chatGPTData(for: request) { try await PluginHTTPClient.data(for: $0) }
            guard response.statusCode == 200 else {
                if case OpenAIChatGPTError.planUsageNotAllowed = OpenAIChatGPTReply.error(from: data, statusCode: response.statusCode) {
                    chatGPT.planUsageWasRefused(for: token)
                }
                return []
            }

            // OpenAI's order is the one to show.
            var seenModelIDs = Set<String>()
            return try JSONDecoder().decode(Response.self, from: data).models.filter {
                !$0.id.isEmpty && $0.isVisibleInPicker && seenModelIDs.insert($0.id).inserted
            }
        } catch {
            return []
        }
    }

    /// Sends a request with the ChatGPT sign-in, a second time with a renewed token if OpenAI does
    /// not accept the first one: only the renewal tells whether the user disconnected TypeWhisper.
    private func chatGPTData(
        for request: URLRequest,
        send: (URLRequest) async throws -> (Data, URLResponse)
    ) async throws -> (data: Data, response: HTTPURLResponse, token: OpenAIChatGPTAccount.AccessToken) {
        var rejectedToken: OpenAIChatGPTAccount.AccessToken?
        while true {
            let token = try await chatGPT.accessToken(replacing: rejectedToken)
            var request = request
            request.setValue("Bearer \(token.value)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await send(request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw PluginChatError.networkError("Invalid response")
            }
            guard httpResponse.statusCode == 401, rejectedToken == nil else { return (data, httpResponse, token) }
            rejectedToken = token
        }
    }
    #endif

    fileprivate var ttsInstructions: String { _ttsInstructions }

    fileprivate func setTTSInstructions(_ instructions: String) {
        _ttsInstructions = instructions
        host?.setUserDefault(instructions, forKey: Self.storageKeys.ttsInstructions)
    }

    var transcriptionContext: String { _transcriptionContext }

    func setTranscriptionContext(_ context: String) {
        _transcriptionContext = context
        host?.setUserDefault(context, forKey: Self.storageKeys.transcriptionContext)
    }

    var liveTranscriptionDelay: OpenAILiveTranscriptionDelay { _liveTranscriptionDelay }

    func setLiveTranscriptionDelay(_ delay: OpenAILiveTranscriptionDelay) {
        _liveTranscriptionDelay = delay
        host?.setUserDefault(delay.rawValue, forKey: Self.storageKeys.liveTranscriptionDelay)
    }

    func transcriptionModelUsesContextAwareHints(_ modelID: String) -> Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.usesContextAwareHints == true
    }

    func transcriptionModelIsRealtime(_ modelID: String) -> Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.isRealtime == true
    }

    func transcriptionModelSupportsTranslation(_ modelID: String) -> Bool {
        OpenAITranscriptionModelCapability.capability(for: modelID)?.supportsTranslation == true
    }

    private var normalizedAPIKey: String? {
        let trimmed = (_apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func transcribeRealtime(
        audio: AudioData,
        apiKey: String,
        configuration: OpenAIRealtimeTranscriptionConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let connect = realtimeSessionConnector
        return try await OpenAIRealtimeRecording.transcribe(
            audio.samples,
            chunkSampleCount: 1_600,
            onProgress: onProgress
        ) { isRecordingPiece, onProgress in
            var configuration = configuration
            configuration.isRecordingPiece = isRecordingPiece
            return try await connect(apiKey, configuration, onProgress)
        }
    }

    #if !APPSTORE
    fileprivate func signInWithChatGPT(
        _ registration: OpenAIChatGPTAccount.Registration?,
        asksForConsent: Bool = false
    ) async throws {
        try await chatGPT.signIn(with: registration, asksForConsent: asksForConsent)
        clearFetchedChatGPTModels()
    }

    fileprivate func signOutOfChatGPT() async throws -> Bool {
        let isConfirmed = try await chatGPT.signOut()
        clearFetchedChatGPTModels()
        host?.notifyCapabilitiesChanged()
        return isConfirmed
    }

    private func clearFetchedChatGPTModels() {
        _fetchedChatGPTModels = []
        host?.setUserDefault(nil, forKey: Self.storageKeys.fetchedChatGPTModels)
        normalizeSelectedLLMModel()
    }

    /// True once: OpenAI asks apps to confirm plan usage after the first sign-in only.
    fileprivate func takePlanConfirmation() -> Bool {
        let key = Self.storageKeys.chatGPTPlanConfirmationShown
        guard chatGPT.status == .connected, host?.userDefault(forKey: key) as? Bool != true else { return false }
        host?.setUserDefault(true, forKey: key)
        return true
    }
    #endif

    private func normalizeSelectedLLMModel() {
        let availableIDs = Set(supportedModels.map(\.id))
        guard let selected = _selectedLLMModelId, availableIDs.contains(selected) else {
            let fallback = supportedModels.first?.id
            _selectedLLMModelId = fallback
            host?.setUserDefault(fallback, forKey: Self.storageKeys.selectedLLMModel)
            return
        }
    }

    #if !APPSTORE
    private func processWithChatGPT(
        systemPrompt: String,
        userText: String,
        model: String,
        reasoningEffort: String?
    ) async throws -> String {
        // OpenAI rejects a temperature and an output limit here.
        var body = OpenAIResponsesClient.requestBody(
            model: model,
            systemPrompt: systemPrompt,
            userText: userText,
            reasoningEffort: reasoningEffort
        )
        body["stream"] = true

        var request = URLRequest(url: OpenAIChatGPTService.responsesURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = OpenAIResponsesClient.requestTimeout
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response, token) = try await chatGPTData(for: request) {
            try await OpenAIResponsesClient.data(
                for: $0,
                endingAfter: .seconds(OpenAIResponsesClient.requestTimeout + 2)
            )
        }
        do {
            guard response.statusCode == 200 else {
                throw OpenAIChatGPTReply.error(from: data, statusCode: response.statusCode)
            }
            let text = try OpenAIChatGPTReply.text(fromEventStream: data)
            chatGPT.setUsageLimitReached(false, for: token)
            return text
        } catch OpenAIChatGPTError.usageLimitReached {
            chatGPT.setUsageLimitReached(true, for: token)
            throw OpenAIChatGPTError.usageLimitReached
        } catch OpenAIChatGPTError.planUsageNotAllowed {
            chatGPT.planUsageWasRefused(for: token)
            throw OpenAIChatGPTError.planUsageNotAllowed
        }
    }
    #endif

    private static let chatPrefixes = ["gpt-", "o1-", "o3-", "o4-", "chatgpt-"]
    private static let excludeSuffixes = ["-transcribe", "-tts", "-embedding", "-realtime", "-search"]
    private static let excludeContains = ["dall-e", "whisper", "tts-", "text-embedding", "audio-preview", "gpt-image"]

    nonisolated static func isChatModel(_ id: String) -> Bool {
        let lowered = id.lowercased()
        guard chatPrefixes.contains(where: { lowered.hasPrefix($0) }) else { return false }
        if excludeSuffixes.contains(where: { lowered.hasSuffix($0) }) { return false }
        if excludeContains.contains(where: { lowered.contains($0) }) { return false }
        return true
    }

    /// Chat Completions deprecated `max_tokens`, and reasoning models reject it
    /// with HTTP 400. Only GPT-3.5, GPT-4, ChatGPT-4o and fine-tuned models keep
    /// the parameter they were always sent, so a model family the plugin does
    /// not know yet gets the one every current model accepts.
    nonisolated static func outputTokenParameter(for modelID: String) -> String {
        let lowered = modelID.lowercased()
        let legacyPrefixes = ["gpt-3.5", "gpt-4", "chatgpt-", "ft:"]
        return legacyPrefixes.contains(where: { lowered.hasPrefix($0) })
            ? "max_tokens"
            : "max_completion_tokens"
    }

    /// GPT-6 Astra, Luna and Sol, GPT-6.1 Sol and Terra, GPT-6.2 Astra and Sol,
    /// their snapshots and `-healthcare` variants, and the GPT-6 models that
    /// follow them. They are reasoning models like GPT-5 and take the same path.
    nonisolated static func isGPT6Model(_ modelID: String) -> Bool {
        let lowered = modelID.lowercased()
        return lowered == "gpt-6" || lowered.hasPrefix("gpt-6-") || lowered.hasPrefix("gpt-6.")
    }

    nonisolated static func supportsReasoningEffort(for modelID: String) -> Bool {
        !supportedReasoningEfforts(for: modelID).isEmpty
    }

    nonisolated static func supportedReasoningEfforts(for modelID: String) -> [OpenAIReasoningEffort] {
        // Keep this matrix aligned with the per-model values in
        // https://developers.openai.com/api/docs/guides/reasoning.
        let lowered = modelID.lowercased()
        guard !lowered.contains("-chat") else { return [] }

        if isGPT6Model(lowered) {
            // Checked against the API on 8 December 2026: every GPT-6 model
            // takes "low" to "max", but only GPT-6 Luna, GPT-6 Sol and GPT-6.1
            // Terra take "none". GPT-6 Astra, GPT-6.1 Sol and GPT-6.2 reject it
            // with HTTP 400, so a saved "none" falls back to the default there.
            let modelsTakingNone = ["gpt-6-luna", "gpt-6-sol", "gpt-6.1-terra"]
            let takesNone = modelsTakingNone.contains { lowered == $0 || lowered.hasPrefix($0 + "-") }
            return takesNone
                ? [.none, .low, .medium, .high, .xhigh, .max]
                : [.low, .medium, .high, .xhigh, .max]
        }

        if lowered.hasPrefix("gpt-5.6") {
            return [.none, .low, .medium, .high, .xhigh, .max]
        }

        if lowered.hasPrefix("gpt-5.5-pro")
            || lowered.hasPrefix("gpt-5.4-pro")
            || lowered.hasPrefix("gpt-5.2-pro") {
            return [.medium, .high, .xhigh]
        }

        if lowered.hasPrefix("gpt-5-pro") {
            return [.high]
        }

        if lowered.hasPrefix("gpt-5.3-codex")
            || lowered.hasPrefix("gpt-5.2-codex")
            || lowered.hasPrefix("gpt-5.1-codex-max") {
            return [.low, .medium, .high, .xhigh]
        }

        if lowered.contains("codex") {
            return [.low, .medium, .high]
        }

        if lowered.hasPrefix("gpt-5.5")
            || lowered.hasPrefix("gpt-5.4")
            || lowered.hasPrefix("gpt-5.2") {
            return [.none, .low, .medium, .high, .xhigh]
        }

        if lowered.hasPrefix("gpt-5.1") {
            return [.none, .low, .medium, .high]
        }

        if lowered.hasPrefix("gpt-5") {
            return [.minimal, .low, .medium, .high]
        }

        if lowered.hasPrefix("o1-mini")
            || lowered.hasPrefix("o1-preview")
            || lowered.hasPrefix("o1-pro")
            || lowered.hasPrefix("o3-pro") {
            return []
        }

        if lowered.hasPrefix("o1")
            || lowered.hasPrefix("o3")
            || lowered.hasPrefix("o4") {
            return [.low, .medium, .high]
        }

        return []
    }

    nonisolated static func defaultReasoningEffort(for modelID: String) -> OpenAIReasoningEffort? {
        let lowered = modelID.lowercased()
        let supported = supportedReasoningEfforts(for: modelID)
        guard !supported.isEmpty else { return nil }

        if lowered.hasPrefix("gpt-5.5-pro") || lowered.hasPrefix("gpt-5-pro") {
            return .high
        }

        if (lowered.hasPrefix("gpt-5.4") && !lowered.hasPrefix("gpt-5.4-pro"))
            || (lowered.hasPrefix("gpt-5.2") && !lowered.hasPrefix("gpt-5.2-pro") && !lowered.contains("codex"))
            || (lowered.hasPrefix("gpt-5.1") && !lowered.contains("codex")) {
            return OpenAIReasoningEffort.none
        }

        return supported.contains(.medium) ? .medium : supported[0]
    }

    nonisolated static func effectiveReasoningEffort(
        _ preferred: OpenAIReasoningEffort,
        for modelID: String
    ) -> OpenAIReasoningEffort? {
        let supported = supportedReasoningEfforts(for: modelID)
        if supported.contains(preferred) {
            return preferred
        }
        return defaultReasoningEffort(for: modelID)
    }

    /// The effort a request sends: a workflow's effort when the model takes it,
    /// otherwise the Reasoning Effort setting as `effectiveReasoningEffort`
    /// resolves it. Nil for models without reasoning effort.
    nonisolated static func requestReasoningEffort(
        _ requested: String?,
        preferred: OpenAIReasoningEffort,
        for modelID: String
    ) -> OpenAIReasoningEffort? {
        if let requested = requested?.trimmingCharacters(in: .whitespacesAndNewlines),
           let effort = OpenAIReasoningEffort(rawValue: requested),
           supportedReasoningEfforts(for: modelID).contains(effort) {
            return effort
        }
        return effectiveReasoningEffort(preferred, for: modelID)
    }

    nonisolated static var localizationBundle: Bundle {
#if SWIFT_PACKAGE
        .module
#else
        Bundle(for: OpenAIPlugin.self)
#endif
    }

    nonisolated static func usesResponsesAPI(for modelID: String) -> Bool {
        modelID.lowercased().hasPrefix("gpt-5") || isGPT6Model(modelID)
    }

    nonisolated static func supportsCustomTemperature(for modelID: String, reasoningEffort: String?) -> Bool {
        chatCompletionTemperature(for: modelID, reasoningEffort: reasoningEffort) != nil
    }

    nonisolated static func chatCompletionTemperature(for modelID: String, reasoningEffort: String?) -> Double? {
        let lowered = modelID.lowercased()
        // GPT-6 models keep the provider default temperature at every effort,
        // so the plugin never sends one. The API rejects a custom temperature
        // unless the effort is "none", which most GPT-6 models do not take.
        if isGPT6Model(lowered) {
            return nil
        }
        if lowered.hasPrefix("gpt-5") {
            let supportsTemperatureAtNone = lowered.hasPrefix("gpt-5.1")
                || lowered.hasPrefix("gpt-5.2")
            return supportsTemperatureAtNone && reasoningEffort == OpenAIReasoningEffort.none.rawValue
                ? 0.3
                : nil
        }
        return 0.3
    }
}

// MARK: - Fetched Model

struct OpenAIFetchedModel: Codable, Sendable {
    let id: String
    let owned_by: String?

    enum CodingKeys: String, CodingKey {
        case id
        case owned_by
    }

    init(id: String, owned_by: String?) {
        self.id = id
        self.owned_by = owned_by
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        owned_by = try container.decodeIfPresent(String.self, forKey: .owned_by)
    }
}

struct OpenAIChatGPTModel: Codable, Sendable {
    let id: String
    let displayName: String
    let visibility: String?

    var isVisibleInPicker: Bool {
        visibility?.lowercased() == "list" || visibility == nil
    }

    enum CodingKeys: String, CodingKey {
        case id = "slug"
        case displayName = "display_name"
        case visibility
    }

    init(
        id: String,
        displayName: String,
        visibility: String?
    ) {
        self.id = id
        self.displayName = displayName
        self.visibility = visibility
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let decodedDisplayName = try container.decodeIfPresent(String.self, forKey: .displayName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let decodedDisplayName, !decodedDisplayName.isEmpty {
            displayName = decodedDisplayName
        } else {
            displayName = id
        }
        visibility = try container.decodeIfPresent(String.self, forKey: .visibility)
    }
}

struct OpenAIChatGPTModelCache: Codable, Sendable {
    /// The registration of the account the list was fetched for.
    let clientID: String?
    let models: [OpenAIChatGPTModel]
}

// MARK: - Settings View

enum OpenAIAPIKeyField {
    /// Offer Remove only while the field shows the stored key (or is empty), so an edited key gets Save and can replace it.
    /// A failed validation keeps Save available so the key can be retried.
    static func showsRemove(storedKey: String?, input: String, validationResult: Bool?) -> Bool {
        let storedKey = storedKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return !storedKey.isEmpty && (input.isEmpty || input == storedKey) && validationResult != false
    }
}

private struct OpenAISettingsView: View {
    let plugin: OpenAIPlugin
    @State private var authMode: OpenAIAuthMode = .apiKey
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var selectedModel: String = ""
    @State private var selectedLLMModel: String = ""
    @State private var selectedVoiceId: String = ""
    @State private var ttsInstructions: String = ""
    @State private var transcriptionContext: String = ""
    @State private var liveTranscriptionDelay: OpenAILiveTranscriptionDelay = .low
    @State private var selectedReasoningEffort: OpenAIReasoningEffort = .medium
    @State private var llmTemperatureMode: PluginLLMTemperatureMode = .providerDefault
    @State private var llmTemperatureValue: Double = 0.3
    @State private var isAdvancedExpanded = false
    @State private var fetchedLLMModels: [OpenAIFetchedModel] = []
    @State private var isRefreshingLLMModels = false
    @State private var llmRefreshMessage: String?
    #if !APPSTORE
    @State private var chatGPTStatus: OpenAIChatGPTAccount.Status = .signedOut
    @State private var chatGPTActivity: ChatGPTActivity?
    @State private var chatGPTMessage: String?
    @State private var showsPlanConfirmation = false

    private enum ChatGPTActivity {
        case signingIn
        case signingOut
    }
    #endif
    private let bundle = Bundle(for: OpenAIPlugin.self)

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if APPSTORE
            apiKeySection
            #else
            VStack(alignment: .leading, spacing: 8) {
                Text("Connection Method", bundle: bundle)
                    .font(.headline)

                Picker(String(localized: "Connection Method", bundle: bundle), selection: $authMode) {
                    Text("API Key", bundle: bundle).tag(OpenAIAuthMode.apiKey)
                    Text("ChatGPT Login", bundle: bundle).tag(OpenAIAuthMode.chatGPT)
                }
                .pickerStyle(.segmented)
                .onChange(of: authMode) {
                    plugin.setAuthMode(authMode)
                    selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
                    syncReasoningEffortWithSelectedModel()
                    llmRefreshMessage = nil
                    chatGPTMessage = nil
                    if plugin.isAvailable {
                        refreshLLMModels(showStatus: false)
                    }
                }
            }

            if authMode == .apiKey {
                apiKeySection
            } else {
                chatGPTSection
            }
            #endif

            if plugin.isConfigured {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Transcription Model", bundle: bundle)
                        .font(.headline)

                    Picker(String(localized: "Transcription Model", bundle: bundle), selection: $selectedModel) {
                        ForEach(plugin.transcriptionModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedModel) {
                        // Showing the current model for a saved one OpenAI has shut down
                        // must not replace the saved setting.
                        guard selectedModel != plugin.selectedModelId else { return }
                        plugin.selectModel(selectedModel)
                    }

                    if !plugin.transcriptionModelSupportsTranslation(selectedModel) {
                        Text("Translate requires Whisper 1.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if plugin.transcriptionModelUsesContextAwareHints(selectedModel) {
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

                        Text("Language hints and dictionary terms are added automatically.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if plugin.transcriptionModelIsRealtime(selectedModel)
                        && plugin.transcriptionModelUsesContextAwareHints(selectedModel) {
                        Picker(String(localized: "Live Transcription Delay", bundle: bundle), selection: $liveTranscriptionDelay) {
                            ForEach(OpenAILiveTranscriptionDelay.allCases, id: \.self) { delay in
                                Text(LocalizedStringKey(delay.displayName), bundle: bundle).tag(delay)
                            }
                        }
                        .onChange(of: liveTranscriptionDelay) {
                            plugin.setLiveTranscriptionDelay(liveTranscriptionDelay)
                        }

                        Text("Lower delay shows partial text sooner; higher delay gives the model more audio context.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if plugin.transcriptionModelIsRealtime(selectedModel) {
                        Text("Realtime transcription streams 24 kHz PCM through OpenAI's Realtime API.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()
                ttsSection
            }

            if plugin.isAvailable {
                Divider()
                llmSection
            }
        }
        .padding()
        .onAppear {
            authMode = plugin.authMode
            if let key = plugin._apiKey, !key.isEmpty {
                apiKeyInput = key
            }
            selectedModel = plugin.selectedModelId ?? plugin.transcriptionModels.first?.id ?? ""
            selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
            selectedVoiceId = plugin.selectedVoiceId ?? OpenAITTSConfiguration.defaultVoiceId
            ttsInstructions = plugin.ttsInstructions
            transcriptionContext = plugin.transcriptionContext
            liveTranscriptionDelay = plugin.liveTranscriptionDelay
            syncReasoningEffortWithSelectedModel()
            llmTemperatureMode = plugin.llmTemperatureMode
            llmTemperatureValue = plugin.llmTemperatureValue
            fetchedLLMModels = plugin._fetchedLLMModels
            if plugin.isAvailable {
                refreshLLMModels(showStatus: false)
            }
        }
    }

    private var apiKeySection: some View {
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

                if OpenAIAPIKeyField.showsRemove(
                    storedKey: plugin._apiKey,
                    input: apiKeyInput,
                    validationResult: validationResult
                ) {
                    Button(String(localized: "Remove", bundle: bundle)) {
                        apiKeyInput = ""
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
                    .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityLabel(Text("Save API key", bundle: bundle))
                }
            }
            // Lock the row until the result arrives so it always describes the key in the field.
            .disabled(isValidating)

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

            Text("API keys are stored securely in the Keychain", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onChange(of: apiKeyInput) {
            validationResult = nil
        }
    }

    #if !APPSTORE
    private var chatGPTSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Use Your ChatGPT Plan", bundle: bundle)
                .font(.headline)

            Text("Workflows and prompts use the usage included in your ChatGPT plan. Transcription and text-to-speech still require an API key.", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)

            switch chatGPTStatus {
            case .connected:
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text("Using ChatGPT plan", bundle: bundle)
                    Link(String(localized: "Manage Usage", bundle: bundle), destination: OpenAIChatGPTService.usageSettingsURL)
                }
                .font(.caption)
                if plugin.chatGPT.isUsageLimitReached {
                    chatGPTWarning(Text("Usage limit reached. Choose Manage Usage to check the limits of your plan and of TypeWhisper.", bundle: bundle))
                }
                chatGPTAccountRow
            case .planUsageNotAllowed:
                chatGPTWarning(Text("TypeWhisper is not allowed to use your ChatGPT plan. Allow it, or choose API Key above.", bundle: bundle))
                chatGPTAccountRow
            case .signInChanged:
                chatGPTWarning(Text("OpenAI has a new sign-in for apps. Sign in once more to keep using ChatGPT.", bundle: bundle))
                chatGPTSignInButtons
            case .signInEnded:
                chatGPTWarning(Text("Your ChatGPT sign-in is no longer valid. Sign in again.", bundle: bundle))
                chatGPTSignInButtons
            case .signedOut:
                chatGPTSignInButtons
            }

            if let chatGPTActivity {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    switch chatGPTActivity {
                    case .signingIn:
                        Text("Continue in your browser. TypeWhisper then connects automatically.", bundle: bundle)
                            .foregroundStyle(.secondary)
                        Button(String(localized: "Cancel", bundle: bundle)) {
                            Task { await plugin.chatGPT.cancelSignIn() }
                        }
                        .buttonStyle(.link)
                    case .signingOut:
                        Text("Signing out...", bundle: bundle)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }

            if let chatGPTMessage {
                Text(chatGPTMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onAppear { chatGPTStatus = plugin.chatGPT.status }
        .alert(String(localized: "You're using your ChatGPT plan", bundle: bundle), isPresented: $showsPlanConfirmation) {
            Button(String(localized: "Got It", bundle: bundle)) {}
        } message: {
            Text("Workflows and prompts in TypeWhisper now count toward the usage of your ChatGPT plan. You can manage it in ChatGPT's settings.", bundle: bundle)
        }
    }

    private func chatGPTWarning(_ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityHidden(true)
            text
        }
        .font(.caption)
        .foregroundStyle(.orange)
    }

    private var chatGPTAccountRow: some View {
        HStack(spacing: 8) {
            let registration = plugin.chatGPT.activeRegistration
            if chatGPTStatus == .planUsageNotAllowed {
                Button(String(localized: "Allow in ChatGPT", bundle: bundle)) {
                    signInWithChatGPT(registration, asksForConsent: true)
                }
                .buttonStyle(.borderedProminent)
            }
            Button(String(localized: "Sign Out", bundle: bundle)) {
                signOutOfChatGPT()
            }
            .buttonStyle(.bordered)
            if let name = registration?.name {
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .disabled(chatGPTActivity != nil)
    }

    @ViewBuilder
    private var chatGPTSignInButtons: some View {
        let registrations = plugin.chatGPT.registrations
        HStack(spacing: 8) {
            Button(String(localized: "Continue with ChatGPT", bundle: bundle)) {
                signInWithChatGPT(registrations.first)
            }
            .buttonStyle(.borderedProminent)

            if !registrations.isEmpty {
                Menu(String(localized: "Other Account", bundle: bundle)) {
                    ForEach(registrations.dropFirst(), id: \.clientID) { registration in
                        Button(registration.name ?? registration.clientID) {
                            signInWithChatGPT(registration)
                        }
                    }
                    Button(String(localized: "Add Account...", bundle: bundle)) {
                        signInWithChatGPT(nil)
                    }
                }
                .fixedSize()
            }
        }
        .disabled(chatGPTActivity != nil)

        if let name = registrations.first?.name {
            Text("Last used: \(name)", bundle: bundle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
    #endif

    private var ttsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Text-to-Speech Voice", bundle: bundle)
                .font(.headline)

            Picker(String(localized: "Text-to-Speech Voice", bundle: bundle), selection: $selectedVoiceId) {
                ForEach(plugin.availableVoices, id: \.id) { voice in
                    Text(voice.displayName).tag(voice.id)
                }
                // A saved voice the realtime model rejects stays selected until the user picks another one.
                if let retiredVoice = OpenAITTSConfiguration.retiredVoices[selectedVoiceId] {
                    Text("\(retiredVoice) (not available)", bundle: bundle).tag(selectedVoiceId)
                }
            }
            .labelsHidden()
            .onChange(of: selectedVoiceId) {
                plugin.selectVoice(selectedVoiceId)
            }

            if OpenAITTSConfiguration.retiredVoices[selectedVoiceId] != nil {
                Text("OpenAI no longer offers this voice. Choose another voice.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField(String(localized: "Voice instructions", bundle: bundle), text: $ttsInstructions)
                .textFieldStyle(.roundedBorder)
                .onChange(of: ttsInstructions) {
                    plugin.setTTSInstructions(ttsInstructions)
                }
                .accessibilityLabel(Text("Voice instructions", bundle: bundle))
        }
    }

    private var llmSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LLM Model", bundle: bundle)
                    .font(.headline)

                Spacer()

                Button {
                    refreshLLMModels(showStatus: true)
                } label: {
                    if isRefreshingLLMModels {
                        Label(String(localized: "Refreshing", bundle: bundle), systemImage: "arrow.clockwise")
                    } else {
                        Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isRefreshingLLMModels)
                .accessibilityLabel(Text("Refresh LLM models", bundle: bundle))
            }

            Picker(String(localized: "LLM Model", bundle: bundle), selection: $selectedLLMModel) {
                ForEach(plugin.supportedModels, id: \.id) { model in
                    Text(model.displayName).tag(model.id)
                }
            }
            .labelsHidden()
            .onChange(of: selectedLLMModel) {
                plugin.selectLLMModel(selectedLLMModel)
                syncReasoningEffortWithSelectedModel()
            }

            if authMode == .chatGPT {
                Text("Shows the models your ChatGPT plan offers for apps. Use API Key mode for the full OpenAI API catalog.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if fetchedLLMModels.isEmpty {
                Text("Using default models. Press Refresh to fetch all available models.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isRefreshingLLMModels {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Refreshing OpenAI models...", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let llmRefreshMessage, !llmRefreshMessage.isEmpty {
                Text(llmRefreshMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !supportedReasoningEfforts.isEmpty || authMode == .apiKey {
                Divider()
                DisclosureGroup(
                    String(localized: "Advanced", bundle: bundle),
                    isExpanded: $isAdvancedExpanded
                ) {
                    advancedLLMSettings
                        .padding(.top, 8)
                }
            }
        }
    }

    private var supportedReasoningEfforts: [OpenAIReasoningEffort] {
        plugin.supportedReasoningEfforts(for: selectedLLMModel)
    }

    private var advancedLLMSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !supportedReasoningEfforts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Picker(String(localized: "Reasoning Effort", bundle: bundle), selection: $selectedReasoningEffort) {
                        ForEach(supportedReasoningEfforts, id: \.self) { effort in
                            Text(LocalizedStringKey(effort.localizedKey), bundle: bundle).tag(effort)
                        }
                    }
                    .pickerStyle(.menu)
                    .onChange(of: selectedReasoningEffort) {
                        plugin.setReasoningEffort(selectedReasoningEffort)
                    }

                    Text("Controls how much thinking time the model spends before answering.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("Applies when a workflow leaves effort on Provider Default. Higher levels are slower and use more output tokens.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if authMode == .apiKey {
                VStack(alignment: .leading, spacing: 8) {
                    Picker(String(localized: "Temperature Mode", bundle: bundle), selection: $llmTemperatureMode) {
                        Text("Provider Default", bundle: bundle).tag(PluginLLMTemperatureMode.providerDefault)
                        Text("Custom", bundle: bundle).tag(PluginLLMTemperatureMode.custom)
                    }
                    .onChange(of: llmTemperatureMode) {
                        plugin.setLLMTemperatureMode(llmTemperatureMode)
                    }

                    if llmTemperatureMode == .custom {
                        HStack {
                            Text("Temperature", bundle: bundle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(llmTemperatureValue, format: .number.precision(.fractionLength(2)))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        Slider(value: $llmTemperatureValue, in: 0...2, step: 0.1)
                            .onChange(of: llmTemperatureValue) {
                                plugin.setLLMTemperatureValue(llmTemperatureValue)
                            }
                            .accessibilityLabel(Text("Temperature", bundle: bundle))
                    }

                    if llmTemperatureMode == .custom,
                       !plugin.supportsCustomTemperature(for: selectedLLMModel) {
                        Text("Custom temperature is ignored for the selected model and reasoning effort.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func syncReasoningEffortWithSelectedModel() {
        selectedReasoningEffort = plugin.effectiveReasoningEffort(for: selectedLLMModel) ?? .medium
    }

    private func saveApiKey() {
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        // A first key is stored right away because a key can fail the /v1/models check and still transcribe.
        // A replacement is stored only once validated so a mistyped paste can't overwrite a working key.
        let replacesStoredKey = plugin._apiKey?.isEmpty == false
        if !replacesStoredKey {
            plugin.setApiKey(trimmedKey)
        }

        func showResult(_ isValid: Bool) {
            isValidating = false
            // A focused field may still take typing while the row is disabled, so only label the key it still shows.
            validationResult = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines) == trimmedKey ? isValid : nil
        }

        isValidating = true
        validationResult = nil
        Task {
            let isValid = await plugin.validateApiKey(trimmedKey)
            if isValid {
                if replacesStoredKey {
                    plugin.setApiKey(trimmedKey)
                }
                let models = await plugin.refreshFetchedLLMModels()
                await MainActor.run {
                    showResult(true)
                    if !models.isEmpty {
                        fetchedLLMModels = models
                        selectedLLMModel = plugin.selectedLLMModelId ?? models.first?.id ?? selectedLLMModel
                        syncReasoningEffortWithSelectedModel()
                    }
                }
            } else {
                await MainActor.run {
                    showResult(false)
                }
            }
        }
    }

    private func refreshLLMModels(showStatus: Bool) {
        guard plugin.isAvailable, !isRefreshingLLMModels else { return }
        isRefreshingLLMModels = true
        if showStatus {
            llmRefreshMessage = nil
        }
        Task {
            let models = await plugin.refreshAvailableLLMModels()
            await MainActor.run {
                isRefreshingLLMModels = false
                #if !APPSTORE
                // The request may have found the sign-in to be over.
                chatGPTStatus = plugin.chatGPT.status
                #endif
                if !models.isEmpty {
                    fetchedLLMModels = plugin._fetchedLLMModels
                    selectedLLMModel = plugin.selectedLLMModelId ?? models.first?.id ?? selectedLLMModel
                    syncReasoningEffortWithSelectedModel()
                    if showStatus {
                        if authMode == .apiKey {
                            llmRefreshMessage = String(localized: "Fetched \(models.count) OpenAI API models.", bundle: bundle)
                        } else {
                            llmRefreshMessage = String(localized: "Updated the ChatGPT model list.", bundle: bundle)
                        }
                    }
                } else if showStatus {
                    llmRefreshMessage = String(localized: "Could not refresh models. Keeping the current list.", bundle: bundle)
                }
            }
        }
    }

    #if !APPSTORE
    private func signInWithChatGPT(_ registration: OpenAIChatGPTAccount.Registration?, asksForConsent: Bool = false) {
        chatGPTActivity = .signingIn
        chatGPTMessage = nil
        Task {
            var message: String?
            do {
                try await plugin.signInWithChatGPT(registration, asksForConsent: asksForConsent)
            } catch is CancellationError {
                // Cancelled here, replaced by a newer sign-in, or the plugin was turned off.
            } catch {
                message = error.localizedDescription
            }
            finishChatGPTActivity(message: message)
            showsPlanConfirmation = plugin.takePlanConfirmation()
            refreshLLMModels(showStatus: false)
        }
    }

    private func signOutOfChatGPT() {
        chatGPTActivity = .signingOut
        chatGPTMessage = nil
        Task {
            var message: String?
            do {
                if try await !plugin.signOutOfChatGPT() {
                    message = String(
                        localized: "Signed out on this Mac, but OpenAI did not confirm it. Also disconnect TypeWhisper in ChatGPT's settings.",
                        bundle: bundle
                    )
                }
            } catch {
                message = error.localizedDescription
            }
            finishChatGPTActivity(message: message)
        }
    }

    private func finishChatGPTActivity(message: String?) {
        chatGPTActivity = nil
        chatGPTMessage = message
        chatGPTStatus = plugin.chatGPT.status
        selectedLLMModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
        syncReasoningEffortWithSelectedModel()
    }
    #endif
}
