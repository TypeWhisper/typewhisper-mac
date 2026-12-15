import Foundation
import Security
import SwiftUI
import os
import TypeWhisperPluginSDK

// Keep this policy plugin-local because the SDK network guard was added after TypeWhisper 1.6.0.
enum DeepgramNetworkAccessPolicy {
    static func ensureAccessIsAllowed(
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) throws {
        guard !arguments.contains("--store-screenshots") else {
            throw URLError(.notConnectedToInternet)
        }
    }
}

// MARK: - Raw WebSocket Client (RFC 6455)
// Apple's URLSessionWebSocketTask and NWConnection+NWProtocolWebSocket negotiate HTTP/2
// via TLS ALPN, which is incompatible with Deepgram's server (advertises h2 but doesn't
// support RFC 8441 WebSocket-over-HTTP/2).
// This client uses URLSessionStreamTask for raw TCP+TLS (no ALPN negotiation)
// and performs a manual HTTP/1.1 WebSocket upgrade handshake + RFC 6455 frame encoding.

private final class RawWebSocket: @unchecked Sendable {
    enum WSError: Error, LocalizedError {
        case upgradeFailed(String)
        case closed

        var errorDescription: String? {
            switch self {
            case .upgradeFailed(let msg): return "WebSocket upgrade failed: \(msg)"
            case .closed: return "WebSocket closed"
            }
        }
    }

    enum Opcode: UInt8 {
        case continuation = 0x0
        case text = 0x1
        case binary = 0x2
        case close = 0x8
        case ping = 0x9
        case pong = 0xA
    }

    struct Frame {
        let opcode: Opcode
        let payload: Data
    }

    private let streamTask: URLSessionStreamTask
    private let hostName: String
    private let hostHeader: String
    private let usesTLS: Bool
    private let path: String
    private let extraHeaders: [(String, String)]
    private let logger = Logger(subsystem: "com.typewhisper.deepgram", category: "WebSocket")

    private let buffer = OSAllocatedUnfairLock(initialState: Data())

    init(
        host: String,
        hostHeader: String,
        port: Int,
        usesTLS: Bool,
        path: String,
        headers: [(String, String)]
    ) {
        self.hostName = host
        self.hostHeader = hostHeader
        self.usesTLS = usesTLS
        self.path = path
        self.extraHeaders = headers

        self.streamTask = URLSession.shared.streamTask(withHostName: host, port: port)
    }

    // MARK: - Connect + Upgrade

    func connect() async throws {
        try DeepgramNetworkAccessPolicy.ensureAccessIsAllowed()
        if usesTLS {
            streamTask.startSecureConnection()
        }
        streamTask.resume()
        logger.info("Stream task started, performing WebSocket upgrade to \(self.hostName)")
        try await performUpgrade()
        logger.info("WebSocket upgrade successful")
    }

    private func performUpgrade() async throws {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &keyBytes)
        let wsKey = Data(keyBytes).base64EncodedString()

        var request = "GET \(path) HTTP/1.1\r\n"
        request += "Host: \(hostHeader)\r\n"
        request += "Upgrade: websocket\r\n"
        request += "Connection: Upgrade\r\n"
        request += "Sec-WebSocket-Key: \(wsKey)\r\n"
        request += "Sec-WebSocket-Version: 13\r\n"
        for (name, value) in extraHeaders {
            request += "\(name): \(value)\r\n"
        }
        request += "\r\n"

        logger.debug("Sending upgrade request")
        try await writeRaw(Data(request.utf8))

        let responseData = try await readUntilHeaderEnd()
        guard let responseStr = String(data: responseData, encoding: .utf8) else {
            throw WSError.upgradeFailed("Invalid response encoding")
        }
        logger.debug("Upgrade response: \(responseStr.prefix(200))")
        guard responseStr.contains("101") else {
            throw WSError.upgradeFailed(String(responseStr.prefix(200)))
        }
    }

    // MARK: - Raw I/O via URLSessionStreamTask

    private func writeRaw(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            streamTask.write(data, timeout: 30) { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            }
        }
    }

    private func readRaw(maxLength: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            streamTask.readData(ofMinLength: 1, maxLength: maxLength, timeout: 60) { data, atEOF, error in
                if let error {
                    cont.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else {
                    cont.resume(throwing: WSError.closed)
                }
            }
        }
    }

    private func readUntilHeaderEnd() async throws -> Data {
        var accumulated = Data()
        let headerEnd = Data([0x0D, 0x0A, 0x0D, 0x0A])

        while true {
            let chunk = try await readRaw(maxLength: 4096)
            accumulated.append(chunk)
            if let range = accumulated.range(of: headerEnd) {
                let afterHeaders = Data(accumulated[range.upperBound...])
                if !afterHeaders.isEmpty {
                    buffer.withLock { $0.append(afterHeaders) }
                }
                return Data(accumulated[..<range.upperBound])
            }
            if accumulated.count > 65536 {
                throw WSError.upgradeFailed("Response headers too large")
            }
        }
    }

    private func readExact(count: Int) async throws -> Data {
        var result = buffer.withLock { buf -> Data in
            let available = min(count, buf.count)
            let data = Data(buf.prefix(available))
            buf.removeFirst(available)
            return data
        }

        while result.count < count {
            let needed = count - result.count
            let chunk = try await readRaw(maxLength: max(needed, 16384))
            if chunk.count <= needed {
                result.append(chunk)
            } else {
                result.append(chunk.prefix(needed))
                // Wrap in Data() to avoid Slice index issues
                buffer.withLock { $0 = Data(chunk.suffix(from: chunk.startIndex + needed)) }
            }
        }

        return result
    }

    // MARK: - Send WebSocket Frames (Client-Masked per RFC 6455)

    func sendText(_ text: String) async throws {
        try await sendFrame(opcode: .text, payload: Data(text.utf8))
    }

    func sendBinary(_ data: Data) async throws {
        try await sendFrame(opcode: .binary, payload: data)
    }

    func sendClose() async throws {
        // Close frame with status code 1000 (normal closure)
        var payload = Data()
        payload.append(0x03)
        payload.append(0xE8)
        try? await sendFrame(opcode: .close, payload: payload)
    }

    private func sendFrame(opcode: Opcode, payload: Data) async throws {
        var frame = Data()

        // FIN | opcode
        frame.append(0x80 | opcode.rawValue)

        // MASK | payload length
        let length = payload.count
        if length < 126 {
            frame.append(0x80 | UInt8(length))
        } else if length <= 65535 {
            frame.append(0x80 | 126)
            frame.append(UInt8((length >> 8) & 0xFF))
            frame.append(UInt8(length & 0xFF))
        } else {
            frame.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((length >> shift) & 0xFF))
            }
        }

        // Random 4-byte masking key
        var maskKey = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, 4, &maskKey)
        frame.append(contentsOf: maskKey)

        // XOR payload with mask
        var masked = Data(capacity: length)
        for (i, byte) in payload.enumerated() {
            masked.append(byte ^ maskKey[i % 4])
        }
        frame.append(masked)

        try await writeRaw(frame)
    }

    // MARK: - Receive WebSocket Frames (Server-Unmasked)

    func receiveFrame() async throws -> Frame {
        let header = try await readExact(count: 2)
        let byte0 = header[0]
        let byte1 = header[1]

        let opcodeRaw = byte0 & 0x0F
        let isMasked = (byte1 & 0x80) != 0
        var payloadLength = UInt64(byte1 & 0x7F)

        if payloadLength == 126 {
            let ext = try await readExact(count: 2)
            payloadLength = UInt64(ext[0]) << 8 | UInt64(ext[1])
        } else if payloadLength == 127 {
            let ext = try await readExact(count: 8)
            payloadLength = 0
            for byte in ext { payloadLength = payloadLength << 8 | UInt64(byte) }
        }

        var maskKey: [UInt8]?
        if isMasked {
            let keyData = try await readExact(count: 4)
            maskKey = Array(keyData)
        }

        var payload = payloadLength > 0 ? try await readExact(count: Int(payloadLength)) : Data()
        if let mask = maskKey {
            for i in 0..<payload.count { payload[i] ^= mask[i % 4] }
        }

        // Auto-reply to pings
        if opcodeRaw == Opcode.ping.rawValue {
            try await sendFrame(opcode: .pong, payload: payload)
            return try await receiveFrame()
        }

        let opcode = Opcode(rawValue: opcodeRaw) ?? .text
        return Frame(opcode: opcode, payload: payload)
    }

    func cancel() {
        streamTask.cancel()
    }
}

// MARK: - Serialized Live Audio Output

actor DeepgramLiveOutboundOperationQueue {
    typealias AudioSender = @Sendable (Data) async throws -> Void
    typealias CloseStreamSender = @Sendable () async throws -> Void
    typealias Canceller = @Sendable () -> Void

    private let sendAudio: AudioSender
    private let sendCloseStream: CloseStreamSender
    private let cancelSocket: Canceller
    private var tailTask: Task<Void, Error>?
    private var isFinishing = false
    private var isCancelled = false

    init(
        sendAudio: @escaping AudioSender,
        sendCloseStream: @escaping CloseStreamSender,
        cancel: @escaping Canceller
    ) {
        self.sendAudio = sendAudio
        self.sendCloseStream = sendCloseStream
        self.cancelSocket = cancel
    }

    func appendAudio(samples: [Float]) async throws {
        guard !isFinishing, !isCancelled else { return }

        let data = DeepgramPlugin.floatToPCM16(samples)
        guard !data.isEmpty else { return }

        let sendAudio = self.sendAudio
        let task = enqueue {
            try await sendAudio(data)
        }
        try await task.value
    }

    func finishIfNeeded() async throws -> Bool {
        guard !isFinishing else { return false }
        isFinishing = true
        guard !isCancelled else { return false }

        let sendCloseStream = self.sendCloseStream
        let task = enqueue {
            try await sendCloseStream()
        }
        try await task.value
        return true
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        tailTask?.cancel()
        cancelSocket()
    }

    private func enqueue(
        _ operation: @escaping @Sendable () async throws -> Void
    ) -> Task<Void, Error> {
        let previousTask = tailTask
        let task = Task {
            if let previousTask {
                try await previousTask.value
            }
            try Task.checkCancellation()
            try await operation()
        }
        tailTask = task
        return task
    }
}

// MARK: - Transcript Collector

private actor TranscriptCollector {
    private var finals: [String] = []
    private var interim: String = ""
    private var _error: String?

    func addFinal(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            finals.append(trimmed)
        }
        interim = ""
    }

    func setInterim(_ text: String) {
        interim = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setError(_ message: String) {
        _error = message
    }

    var error: String? { _error }

    func currentText() -> String {
        var parts = finals
        if !interim.isEmpty {
            parts.append(interim)
        }
        return parts.joined(separator: " ")
    }

    func finalResult() -> String {
        finals.joined(separator: " ")
    }

    func finalTranscriptionResult(fallbackLanguage: String?) -> PluginTranscriptionResult {
        let finalText = finalResult()
        return PluginTranscriptionResult(
            text: finalText.isEmpty ? currentText() : finalText,
            detectedLanguage: fallbackLanguage
        )
    }
}

// MARK: - Live STT Session

private final class DeepgramLiveTranscriptionSession: LiveTranscriptionSession, @unchecked Sendable {
    private static let finishTimeoutNanoseconds: UInt64 = 2_000_000_000
    private static let logger = Logger(subsystem: "com.typewhisper.deepgram", category: "LiveSession")

    private let outbound: DeepgramLiveOutboundOperationQueue
    private let receiveTask: Task<Void, Never>
    private let receiveCompletion: AsyncStream<Void>
    private let collector: TranscriptCollector
    private let language: String?

    private init(
        outbound: DeepgramLiveOutboundOperationQueue,
        receiveTask: Task<Void, Never>,
        receiveCompletion: AsyncStream<Void>,
        collector: TranscriptCollector,
        language: String?
    ) {
        self.outbound = outbound
        self.receiveTask = receiveTask
        self.receiveCompletion = receiveCompletion
        self.collector = collector
        self.language = language
    }

    static func connect(
        webSocket: RawWebSocket,
        language: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> DeepgramLiveTranscriptionSession {
        try await webSocket.connect()

        let collector = TranscriptCollector()
        let (receiveCompletion, receiveCompletionContinuation) = AsyncStream<Void>.makeStream()
        let receiveTask = Task { [webSocket, collector, onProgress, receiveCompletionContinuation] in
            defer { receiveCompletionContinuation.finish() }
            do {
                while !Task.isCancelled {
                    let frame = try await webSocket.receiveFrame()
                    if frame.opcode == .close { break }
                    guard frame.opcode == .text,
                          let json = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any] else {
                        continue
                    }

                    if let type = json["type"] as? String {
                        if type == "Error" {
                            await collector.setError(DeepgramPlugin.webSocketErrorMessage(from: json))
                            break
                        }
                        if type != "Results" { continue }
                    }

                    let transcript = DeepgramPlugin.extractWSTranscript(from: json)
                    if DeepgramPlugin.isFinalResult(json) {
                        await collector.addFinal(transcript)
                    } else {
                        await collector.setInterim(transcript)
                    }

                    let currentText = await collector.currentText()
                    if !currentText.isEmpty {
                        _ = onProgress(currentText)
                    }
                }
            } catch RawWebSocket.WSError.closed {
                return
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                await collector.setError(error.localizedDescription)
            }
        }

        return DeepgramLiveTranscriptionSession(
            outbound: DeepgramLiveOutboundOperationQueue(
                sendAudio: { [webSocket] data in
                    try await webSocket.sendBinary(data)
                },
                sendCloseStream: { [webSocket] in
                    try await webSocket.sendText(#"{"type":"CloseStream"}"#)
                },
                cancel: { [webSocket] in
                    webSocket.cancel()
                }
            ),
            receiveTask: receiveTask,
            receiveCompletion: receiveCompletion,
            collector: collector,
            language: language
        )
    }

    func appendAudio(samples: [Float]) async throws {
        if let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }

        do {
            try await outbound.appendAudio(samples: samples)
        } catch {
            let normalizedError = Self.normalizedError(error)
            await collector.setError(normalizedError.localizedDescription)
            throw normalizedError
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        let shouldWaitForResults: Bool
        do {
            shouldWaitForResults = try await outbound.finishIfNeeded()
        } catch {
            let normalizedError = Self.normalizedError(error)
            await collector.setError(normalizedError.localizedDescription)
            receiveTask.cancel()
            await outbound.cancel()

            let result = await collector.finalTranscriptionResult(fallbackLanguage: language)
            if !result.text.isEmpty {
                return result
            }
            throw normalizedError
        }

        if shouldWaitForResults {
            let finishedCleanly = await waitForReceiveTask()
            if !finishedCleanly {
                Self.logger.warning("Live finish: Deepgram did not close within timeout; returning collected transcript")
            }
        }

        receiveTask.cancel()
        await outbound.cancel()

        let result = await collector.finalTranscriptionResult(fallbackLanguage: language)
        if result.text.isEmpty, let error = await collector.error {
            throw PluginTranscriptionError.apiError(error)
        }
        return result
    }

    func cancel() async {
        receiveTask.cancel()
        await outbound.cancel()
    }

    private func waitForReceiveTask() async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { [receiveCompletion] in
                var iterator = receiveCompletion.makeAsyncIterator()
                _ = await iterator.next()
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: Self.finishTimeoutNanoseconds)
                return false
            }

            let finishedCleanly = await group.next() ?? false
            if !finishedCleanly {
                receiveTask.cancel()
                await outbound.cancel()
            }
            group.cancelAll()
            return finishedCleanly
        }
    }

    private static func normalizedError(_ error: Error) -> PluginTranscriptionError {
        if let pluginError = error as? PluginTranscriptionError {
            return pluginError
        }
        return .networkError(error.localizedDescription)
    }
}

// MARK: - Plugin Entry Point

@objc(DeepgramPlugin)
final class DeepgramPlugin: NSObject,
    LanguageHintTranscriptionEnginePlugin,
    LiveLanguageHintTranscriptionCapablePlugin,
    DictionaryTermsCapabilityProviding,
    DictionaryTermsBudgetProviding,
    @unchecked Sendable {
    static let pluginId = "com.typewhisper.deepgram"
    static let pluginName = "Deepgram"
    private static let logger = Logger(subsystem: "com.typewhisper.deepgram", category: "Plugin")
    private static let maxDictionaryTerms = 100
    // Deepgram rejects a Nova-3 request when its keyterms exceed 500 tokens in total
    // ("Keyterm limit exceeded"). Its tokenizer is not public. Measured against the API,
    // each keyterm costs about 5 tokens plus at most one token per UTF-8 byte of its text.
    // The estimate counts 6 tokens per keyterm plus one per byte and keeps 20 tokens spare.
    static let keytermTokenLimit = 500
    static let keytermTokenBudget = 480
    static let estimatedTokensPerKeyterm = 6

    fileprivate var host: HostServices?
    fileprivate var _apiKey: String?
    fileprivate var _selectedModelId: String?
    fileprivate var _customBaseURL: String?
    fileprivate var _customAuthHeader: String?

    private static let defaultBaseURL = "https://api.deepgram.com"

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _apiKey = host.loadSecret(key: "api-key")
        _selectedModelId = host.userDefault(forKey: "selectedModel") as? String
            ?? transcriptionModels.first?.id
        _customBaseURL = host.userDefault(forKey: "customBaseURL") as? String
        _customAuthHeader = host.userDefault(forKey: "customAuthHeader") as? String
    }

    func deactivate() {
        host = nil
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "deepgram" }
    var providerDisplayName: String { "Deepgram" }

    var isConfigured: Bool {
        guard let key = _apiKey else { return false }
        return !key.isEmpty
    }

    var transcriptionModels: [PluginModelInfo] {
        [
            PluginModelInfo(id: "nova-3", displayName: "Nova-3"),
            PluginModelInfo(id: "nova-2", displayName: "Nova-2"),
        ]
    }

    var selectedModelId: String? { _selectedModelId }

    func selectModel(_ modelId: String) {
        _selectedModelId = modelId
        host?.setUserDefault(modelId, forKey: "selectedModel")
    }

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }
    var dictionaryTermsBudget: DictionaryTermsBudget { DictionaryTermsBudget(maxTerms: Self.maxDictionaryTerms) }

    var supportedLanguages: [String] {
        supportedLanguages(forModelId: _selectedModelId)
    }

    // Lets the host resolve languages for a per-flow model override. It is looked up through the
    // Objective-C runtime, so the plugin stays loadable by hosts that do not know about it.
    @objc(supportedLanguagesForModelId:)
    func supportedLanguages(forModelId modelId: String?) -> [String] {
        if modelId?.lowercased().hasPrefix("nova-2") == true {
            return Self.nova2SupportedLanguages
        }
        return Self.nova3SupportedLanguages
    }

    // Deepgram's documented language codes per model:
    // https://developers.deepgram.com/docs/models-languages-overview
    static let nova3SupportedLanguages = [
        "af", "af-ZA", "ar", "ar-AE", "ar-DZ", "ar-EG", "ar-IQ", "ar-IR", "ar-JO", "ar-KW",
        "ar-LB", "ar-MA", "ar-PS", "ar-QA", "ar-SA", "ar-SD", "ar-SY", "ar-TD", "ar-TN", "as",
        "as-IN", "be", "bg", "bn", "bs", "ca", "cs", "cs-CZ", "da", "da-DK",
        "de", "de-CH", "el", "en", "en-AU", "en-GB", "en-IN", "en-NZ", "en-US", "es",
        "es-419", "et", "fa", "fi", "fr", "fr-CA", "gu", "gu-IN", "he", "hi",
        "hr", "hu", "hy", "id", "it", "ja", "ka", "ka-GE", "kk", "kk-KZ",
        "kn", "ko", "ko-KR", "lt", "lv", "mk", "mn", "mr", "ms", "multi",
        "ne", "nl", "nl-BE", "no", "pa", "pa-IN", "pl", "ps", "ps-AF", "pt",
        "pt-BR", "pt-PT", "ro", "ru", "sk", "sl", "sr", "sv", "sv-SE", "ta",
        "te", "th", "th-TH", "tl", "tr", "tr-TR", "uk", "ur", "vi", "zh",
        "zh-CN", "zh-Hans", "zh-Hant", "zh-HK", "zh-TW",
    ]

    static let nova2SupportedLanguages = [
        "bg", "ca", "cs", "da", "da-DK", "de", "de-CH", "el", "en", "en-AU",
        "en-GB", "en-IN", "en-NZ", "en-US", "es", "es-419", "et", "fi", "fr", "fr-CA",
        "hi", "hu", "id", "it", "ja", "ko", "ko-KR", "lt", "lv", "ms",
        "multi", "nl", "nl-BE", "no", "pl", "pt", "pt-BR", "pt-PT", "ro", "ru",
        "sk", "sv", "sv-SE", "th", "th-TH", "tr", "uk", "vi", "zh", "zh-CN",
        "zh-Hans", "zh-Hant", "zh-HK", "zh-TW",
    ]

    // MARK: - URL Helpers

    private var effectiveBaseURL: String {
        if let custom = _customBaseURL, !custom.isEmpty {
            var url = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            while url.hasSuffix("/") { url = String(url.dropLast()) }
            return url
        }
        return Self.defaultBaseURL
    }

    private var effectiveWSBaseURL: String {
        effectiveBaseURL
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
    }

    private var effectiveAuthHeader: String {
        if let custom = _customAuthHeader, !custom.isEmpty {
            return custom.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "Authorization"
    }

    private func authHeaderValue(apiKey: String) -> String {
        if effectiveAuthHeader == "Authorization" {
            return "Token \(apiKey)"
        }
        return apiKey
    }

    static func restRequestURL(
        baseURL: String,
        modelId: String,
        language: String?,
        prompt: String?
    ) throws -> URL {
        guard var components = URLComponents(string: baseURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            throw PluginTranscriptionError.apiError("Invalid base URL: \(baseURL)")
        }

        let basePath = components.percentEncodedPath
        components.percentEncodedPath = basePath.hasSuffix("/")
            ? "\(basePath)v1/listen"
            : "\(basePath)/v1/listen"

        var queryItems = components.queryItems ?? []
        queryItems.append(contentsOf: [
            URLQueryItem(name: "model", value: modelId),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
        ])
        queryItems.append(URLQueryItem(name: "language", value: requestLanguage(language)))
        queryItems.append(contentsOf: dictionaryQueryItems(prompt: prompt, modelId: modelId))
        components.queryItems = queryItems

        guard let requestURL = components.url else {
            throw PluginTranscriptionError.apiError("Invalid base URL: \(baseURL)")
        }
        return requestURL
    }

    static func streamingRequestURL(
        baseURL: String,
        modelId: String,
        language: String?,
        prompt: String?
    ) throws -> URL {
        guard var components = URLComponents(string: baseURL),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            throw PluginTranscriptionError.apiError("Invalid base URL: \(baseURL)")
        }

        let basePath = components.percentEncodedPath
        components.percentEncodedPath = basePath.hasSuffix("/")
            ? "\(basePath)v1/listen"
            : "\(basePath)/v1/listen"

        var queryItems = components.queryItems ?? []
        queryItems.append(contentsOf: [
            URLQueryItem(name: "model", value: modelId),
            URLQueryItem(name: "encoding", value: "linear16"),
            URLQueryItem(name: "sample_rate", value: "16000"),
            URLQueryItem(name: "channels", value: "1"),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "punctuate", value: "true"),
            URLQueryItem(name: "interim_results", value: "true"),
            URLQueryItem(name: "endpointing", value: "300"),
        ])
        queryItems.append(URLQueryItem(name: "language", value: requestLanguage(language)))
        queryItems.append(contentsOf: dictionaryQueryItems(prompt: prompt, modelId: modelId))
        components.queryItems = queryItems

        guard let requestURL = components.url else {
            throw PluginTranscriptionError.apiError("Invalid base URL: \(baseURL)")
        }
        return requestURL
    }

    /// Without a language, Deepgram assumes English. `multi` recognizes and
    /// switches between languages on Nova-2 and Nova-3, for streams and files.
    /// https://developers.deepgram.com/docs/multilingual-code-switching
    static func requestLanguage(_ language: String?) -> String {
        language.flatMap { $0.isEmpty ? nil : $0 } ?? "multi"
    }

    /// The language to send for the user's selection. One language hint is
    /// sent as that language; two or more leave it open, so Deepgram uses
    /// `multi` instead of transcribing every language as the first one.
    static func requestLanguage(for selection: PluginLanguageSelection) -> String? {
        if let requested = selection.requestedLanguage, !requested.isEmpty {
            return requested
        }
        let hints = selection.languageHints.filter { !$0.isEmpty }
        return hints.count == 1 ? hints[0] : nil
    }

    // MARK: - Long Recordings

    /// Deepgram reads a stream at no more than 1.25x real time, so a two-hour
    /// file would stream for over 90 minutes, while the REST endpoint needs
    /// seconds. Longer files skip the stream.
    /// https://developers.deepgram.com/docs/recovering-from-connection-errors-and-timeouts-when-live-streaming-audio
    static let maximumStreamedAudioDuration: TimeInterval = 5 * 60

    /// Deepgram answers a REST request once the whole file is transcribed,
    /// about 600 times faster than real time with Nova-3, and gives up with a
    /// 504 after 10 minutes. The answer gets 2 s per audio minute, the whole
    /// request 4 s per audio minute more for the upload.
    /// https://developers.deepgram.com/docs/pre-recorded-audio
    static func restTimeouts(forAudioDuration duration: TimeInterval) -> (request: TimeInterval, resource: TimeInterval) {
        let minutes = duration / 60
        return (
            request: min(max(60, minutes * 2), 600),
            resource: min(max(600, minutes * 6), 7_200)
        )
    }

    // MARK: - Transcription (REST Fallback)

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        guard let modelId = _selectedModelId else {
            throw PluginTranscriptionError.noModelSelected
        }

        return try await transcribeREST(
            audio: audio,
            language: language,
            modelId: modelId,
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
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        guard let modelId = _selectedModelId else {
            throw PluginTranscriptionError.noModelSelected
        }

        if audio.duration > Self.maximumStreamedAudioDuration {
            return try await transcribeREST(
                audio: audio,
                language: language,
                modelId: modelId,
                apiKey: apiKey,
                prompt: prompt
            )
        }

        do {
            return try await transcribeWebSocket(
                audio: audio, language: language, modelId: modelId,
                prompt: prompt,
                apiKey: apiKey, onProgress: onProgress
            )
        } catch {
            // Fallback to REST on WebSocket failure
            return try await transcribeREST(
                audio: audio,
                language: language,
                modelId: modelId,
                apiKey: apiKey,
                prompt: prompt
            )
        }
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }
        guard let modelId = _selectedModelId else {
            throw PluginTranscriptionError.noModelSelected
        }

        let webSocket = try makeStreamingWebSocket(
            language: language,
            modelId: modelId,
            prompt: prompt,
            apiKey: apiKey
        )
        return try await DeepgramLiveTranscriptionSession.connect(
            webSocket: webSocket,
            language: language,
            onProgress: onProgress
        )
    }

    // MARK: - Language Hints

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: Self.requestLanguage(for: languageSelection),
            translate: translate,
            prompt: prompt
        )
    }

    func transcribe(
        audio: AudioData,
        languageSelection: PluginLanguageSelection,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: Self.requestLanguage(for: languageSelection),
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
        try await createLiveTranscriptionSession(
            language: Self.requestLanguage(for: languageSelection),
            translate: translate,
            prompt: prompt,
            onProgress: onProgress
        )
    }

    // MARK: - REST Implementation

    private func transcribeREST(
        audio: AudioData,
        language: String?,
        modelId: String,
        apiKey: String,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        let requestURL = try Self.restRequestURL(
            baseURL: effectiveBaseURL,
            modelId: modelId,
            language: language,
            prompt: prompt
        )
        let timeouts = Self.restTimeouts(forAudioDuration: audio.duration)

        return try await PluginAudioUploadEncoder.withCompressedM4AUploadWavFallback(from: audio) { uploadFile in
            var request = URLRequest(url: requestURL)
            request.httpMethod = "POST"
            request.setValue(authHeaderValue(apiKey: apiKey), forHTTPHeaderField: effectiveAuthHeader)
            request.setValue(uploadFile.contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = uploadFile.data
            request.timeoutInterval = timeouts.request

            let (data, response) = try await PluginHTTPClient.data(for: request, resourceTimeout: timeouts.resource)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw PluginTranscriptionError.apiError("No HTTP response")
            }

            switch httpResponse.statusCode {
            case 200: break
            case 401: throw PluginTranscriptionError.invalidApiKey
            case 429: throw PluginTranscriptionError.rateLimited
            default:
                let body = PluginHTTPErrorBodyFormatter.summary(from: data, response: httpResponse)
                throw PluginAudioUploadHTTPFailure(
                    statusCode: httpResponse.statusCode,
                    responseData: data,
                    underlyingError: PluginTranscriptionError.apiError(
                        "HTTP \(httpResponse.statusCode): \(body)"
                    )
                )
            }

            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let transcript = Self.extractTranscript(from: json)

            return PluginTranscriptionResult(text: transcript, detectedLanguage: language)
        }
    }

    // MARK: - WebSocket Implementation (Raw RFC 6455)

    private func transcribeWebSocket(
        audio: AudioData,
        language: String?,
        modelId: String,
        prompt: String?,
        apiKey: String,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let ws = try makeStreamingWebSocket(
            language: language,
            modelId: modelId,
            prompt: prompt,
            apiKey: apiKey
        )

        try await ws.connect()

        let collector = TranscriptCollector()
        let chunkSize = 8192
        let pcmData = Self.floatToPCM16(audio.samples)

        // Receive loop in background
        let receiveTask = Task {
            do {
                while !Task.isCancelled {
                    let frame = try await ws.receiveFrame()

                    if frame.opcode == .close { break }
                    guard frame.opcode == .text else { continue }

                    guard let json = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any] else {
                        continue
                    }

                    if let type = json["type"] as? String {
                        if type == "Error" { break }
                        if type != "Results" { continue }
                    }

                    let transcript = Self.extractWSTranscript(from: json)
                    let isFinal = Self.isFinalResult(json)

                    if isFinal {
                        await collector.addFinal(transcript)
                    } else {
                        await collector.setInterim(transcript)
                    }

                    let currentText = await collector.currentText()
                    if !currentText.isEmpty {
                        _ = onProgress(currentText)
                    }
                }
            } catch {
                // Connection closed or error - stop receiving
            }
        }

        // Send audio in chunks as binary frames
        var offset = 0
        while offset < pcmData.count {
            let end = min(offset + chunkSize, pcmData.count)
            let chunk = pcmData.subdata(in: offset..<end)
            try await ws.sendBinary(chunk)
            offset = end
        }

        // Signal end of audio
        try await ws.sendText("{\"type\":\"CloseStream\"}")

        // Wait for server to finish sending results
        _ = await receiveTask.result

        // Graceful close
        try await ws.sendClose()
        ws.cancel()

        let finalText = await collector.finalResult()
        return PluginTranscriptionResult(text: finalText, detectedLanguage: language)
    }

    private func makeStreamingWebSocket(
        language: String?,
        modelId: String,
        prompt: String?,
        apiKey: String
    ) throws -> RawWebSocket {
        let requestURL = try Self.streamingRequestURL(
            baseURL: effectiveBaseURL,
            modelId: modelId,
            language: language,
            prompt: prompt
        )
        guard let urlComponents = URLComponents(url: requestURL, resolvingAgainstBaseURL: false),
              let scheme = urlComponents.scheme?.lowercased(),
              let host = urlComponents.host,
              !host.isEmpty else {
            throw PluginTranscriptionError.apiError("Invalid streaming URL")
        }
        let usesTLS = scheme == "https"
        let port = urlComponents.port ?? (usesTLS ? 443 : 80)
        let hostHeader = Self.webSocketHostHeader(host: host, port: port, usesTLS: usesTLS)

        // Build the path+query for the HTTP upgrade request
        var pathWithQuery = urlComponents.percentEncodedPath
        if let query = urlComponents.percentEncodedQuery, !query.isEmpty {
            pathWithQuery += "?\(query)"
        }

        return RawWebSocket(
            host: host,
            hostHeader: hostHeader,
            port: port,
            usesTLS: usesTLS,
            path: pathWithQuery,
            headers: [(effectiveAuthHeader, authHeaderValue(apiKey: apiKey))]
        )
    }

    internal static func webSocketHostHeader(host: String, port: Int, usesTLS: Bool) -> String {
        let formattedHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        let defaultPort = usesTLS ? 443 : 80
        return port == defaultPort ? formattedHost : "\(formattedHost):\(port)"
    }

    internal static func dictionaryQueryItems(prompt: String?, modelId: String) -> [URLQueryItem] {
        let terms = PluginDictionaryTerms.terms(fromPrompt: prompt)
        guard !terms.isEmpty else { return [] }

        let limitedTerms = Array(terms.prefix(Self.maxDictionaryTerms))
        if limitedTerms.count < terms.count {
            logger.warning(
                "Deepgram limited dictionary terms to \(Self.maxDictionaryTerms) entries for model \(modelId, privacy: .public)"
            )
        }

        guard modelId.lowercased().hasPrefix("nova-3") else {
            return limitedTerms.map { URLQueryItem(name: "keywords", value: $0) }
        }

        let keyterms = keytermsWithinTokenBudget(limitedTerms)
        if keyterms.count < limitedTerms.count {
            logger.warning(
                "Deepgram limited keyterms to \(keyterms.count) of \(limitedTerms.count) entries to stay under the \(Self.keytermTokenLimit)-token keyterm limit for model \(modelId, privacy: .public)"
            )
        }
        return keyterms.map { URLQueryItem(name: "keyterm", value: $0) }
    }

    /// Conservative estimate of the tokens one keyterm uses of Deepgram's keyterm limit.
    internal static func estimatedKeytermTokens(_ term: String) -> Int {
        estimatedTokensPerKeyterm + term.utf8.count
    }

    /// Keeps keyterms in order and skips each term that would push the estimated total
    /// over the budget, so one long term does not drop the shorter terms after it.
    internal static func keytermsWithinTokenBudget(_ terms: [String]) -> [String] {
        var keyterms: [String] = []
        var totalTokens = 0
        for term in terms {
            let nextTotal = totalTokens + estimatedKeytermTokens(term)
            guard nextTotal <= keytermTokenBudget else { continue }
            keyterms.append(term)
            totalTokens = nextTotal
        }
        return keyterms
    }

    // MARK: - JSON Parsing Helpers

    fileprivate static func extractTranscript(from json: [String: Any]?) -> String {
        guard let json,
              let results = json["results"] as? [String: Any],
              let channels = results["channels"] as? [[String: Any]],
              let firstChannel = channels.first,
              let alternatives = firstChannel["alternatives"] as? [[String: Any]],
              let firstAlt = alternatives.first,
              let transcript = firstAlt["transcript"] as? String else {
            return ""
        }
        return transcript
    }

    // WebSocket responses have different structure: channel.alternatives[0].transcript
    fileprivate static func extractWSTranscript(from json: [String: Any]?) -> String {
        guard let json,
              let channel = json["channel"] as? [String: Any],
              let alternatives = channel["alternatives"] as? [[String: Any]],
              let firstAlt = alternatives.first,
              let transcript = firstAlt["transcript"] as? String else {
            return ""
        }
        return transcript
    }

    fileprivate static func isFinalResult(_ json: [String: Any]?) -> Bool {
        guard let json else { return false }
        return json["is_final"] as? Bool ?? false
    }

    fileprivate static func webSocketErrorMessage(from json: [String: Any]) -> String {
        (json["description"] as? String)
            ?? (json["message"] as? String)
            ?? (json["error"] as? String)
            ?? "Unknown Deepgram streaming error"
    }

    // MARK: - Audio Conversion

    fileprivate static func floatToPCM16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            var int16 = Int16(clamped * 32767.0)
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: - API Key Validation

    fileprivate func validateApiKey(_ key: String) async -> Bool {
        guard let url = URL(string: "\(effectiveBaseURL)/v1/projects") else { return false }
        var request = URLRequest(url: url)
        request.setValue(authHeaderValue(apiKey: key), forHTTPHeaderField: effectiveAuthHeader)
        request.timeoutInterval = 10

        do {
            let (_, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { return false }
            return httpResponse.statusCode == 200
        } catch {
            return false
        }
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(DeepgramSettingsView(plugin: self))
    }

    // MARK: - Internal Methods for Settings

    fileprivate func setApiKey(_ key: String) {
        _apiKey = key
        if let host {
            do {
                try host.storeSecret(key: "api-key", value: key)
            } catch {
                print("[DeepgramPlugin] Failed to store API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    fileprivate func removeApiKey() {
        _apiKey = nil
        if let host {
            do {
                try host.storeSecret(key: "api-key", value: "")
            } catch {
                print("[DeepgramPlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    fileprivate func setCustomBaseURL(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        _customBaseURL = trimmed.isEmpty ? nil : trimmed
        host?.setUserDefault(trimmed.isEmpty ? nil : trimmed, forKey: "customBaseURL")
    }

    fileprivate func setCustomAuthHeader(_ header: String) {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        _customAuthHeader = trimmed.isEmpty ? nil : trimmed
        host?.setUserDefault(trimmed.isEmpty ? nil : trimmed, forKey: "customAuthHeader")
    }
}

// MARK: - Settings View

private struct DeepgramSettingsView: View {
    let plugin: DeepgramPlugin
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var selectedModel: String = ""
    @State private var showAdvanced = false
    @State private var customBaseURL = ""
    @State private var customAuthHeader = ""
    private let bundle = Bundle(for: DeepgramPlugin.self)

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

                    if plugin.isConfigured {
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
            }

            if plugin.isConfigured {
                Divider()

                // Model Selection
                VStack(alignment: .leading, spacing: 8) {
                    Text("Model", bundle: bundle)
                        .font(.headline)

                    Picker(String(localized: "Model", bundle: bundle), selection: $selectedModel) {
                        ForEach(plugin.transcriptionModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedModel) {
                        plugin.selectModel(selectedModel)
                        // Nova-2 and Nova-3 support different languages.
                        plugin.host?.notifyCapabilitiesChanged()
                    }
                }
            }

            Divider()

            // Advanced Section
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showAdvanced.toggle()
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("Advanced", bundle: bundle)

                        Spacer()

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showAdvanced ? 90 : 0))
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showAdvanced {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Custom Base URL", bundle: bundle)
                                .font(.subheadline)

                            TextField("https://api.deepgram.com", text: $customBaseURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .onChange(of: customBaseURL) {
                                    plugin.setCustomBaseURL(customBaseURL)
                                }
                                .accessibilityLabel(Text("Custom Base URL", bundle: bundle))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Custom Auth Header", bundle: bundle)
                                .font(.subheadline)

                            TextField("Authorization", text: $customAuthHeader)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .onChange(of: customAuthHeader) {
                                    plugin.setCustomAuthHeader(customAuthHeader)
                                }
                                .accessibilityLabel(Text("Custom Auth Header", bundle: bundle))
                        }

                        Text("For Cloudflare AI Gateway or custom proxies", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 8)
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
            }
            selectedModel = plugin.selectedModelId ?? plugin.transcriptionModels.first?.id ?? ""
            customBaseURL = plugin._customBaseURL ?? ""
            customAuthHeader = plugin._customAuthHeader ?? ""
            showAdvanced = !customBaseURL.isEmpty || !customAuthHeader.isEmpty
        }
    }

    private func saveApiKey() {
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        plugin.setApiKey(trimmedKey)

        isValidating = true
        validationResult = nil
        Task {
            let isValid = await plugin.validateApiKey(trimmedKey)
            await MainActor.run {
                isValidating = false
                validationResult = isValid
            }
        }
    }
}
