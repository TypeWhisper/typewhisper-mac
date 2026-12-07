import Foundation
import SwiftUI
import TypeWhisperPluginSDK

// MARK: - Supported Languages

// The 14 languages of Cohere Transcribe (docs.cohere.com/docs/transcribe), as in the
// Cohere Transcribe (Local) plugin. All three models cover the same languages.
private let cohereSupportedLanguages = [
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl",
    "pl", "pt", "vi", "zh",
]

// MARK: - Models

struct CohereTranscriptionModel: Equatable, Sendable {
    let id: String
    let displayName: String
    /// The API detects the spoken language itself when it gets `language=auto`.
    let detectsLanguage: Bool
    /// The API returns word times with `response_format=verbose_json` and `timestamp_granularities[]=word`.
    let returnsWordTimestamps: Bool
    /// `transcript_mode` to send: `clean` drops fillers such as "um". 03-2026 rejects the field.
    let transcriptMode: String?
}

enum CohereModelCatalog {
    static let transcribe2 = CohereTranscriptionModel(
        id: "cohere-transcribe-2.0",
        displayName: "Cohere Transcribe 2",
        detectsLanguage: true,
        returnsWordTimestamps: true,
        transcriptMode: "clean"
    )
    static let transcribe2Nano = CohereTranscriptionModel(
        id: "cohere-transcribe-2.0-nano",
        displayName: "Cohere Transcribe 2 Nano",
        detectsLanguage: true,
        returnsWordTimestamps: true,
        transcriptMode: "clean"
    )
    static let transcribe032026 = CohereTranscriptionModel(
        id: "cohere-transcribe-03-2026",
        displayName: "Cohere Transcribe 03-2026",
        detectsLanguage: false,
        returnsWordTimestamps: false,
        transcriptMode: nil
    )

    static let all = [transcribe2, transcribe2Nano, transcribe032026]
    static let defaultModel = transcribe2

    /// The model for a saved ID. Plugin 1.1.0 saved none, so its users get the default.
    static func resolve(_ id: String?) -> CohereTranscriptionModel {
        all.first { $0.id == id } ?? defaultModel
    }
}

// MARK: - Plugin Entry Point

@objc(CoherePlugin)
final class CoherePlugin: NSObject, TranscriptionEnginePlugin, DictionaryTermsCapabilityProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.cohere"
    static let pluginName = "Cohere"
    static let selectedModelKey = "selectedModel"

    fileprivate var host: HostServices?
    fileprivate var _apiKey: String?
    fileprivate var selectedModel = CohereModelCatalog.defaultModel

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _apiKey = host.loadSecret(key: "api-key")
        selectedModel = CohereModelCatalog.resolve(host.userDefault(forKey: Self.selectedModelKey) as? String)
    }

    func deactivate() {
        host = nil
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "cohere" }
    var providerDisplayName: String { "Cohere" }

    var isConfigured: Bool {
        guard let key = _apiKey else { return false }
        return !key.isEmpty
    }

    var transcriptionModels: [PluginModelInfo] {
        CohereModelCatalog.all.map { PluginModelInfo(id: $0.id, displayName: $0.displayName) }
    }

    var selectedModelId: String? { selectedModel.id }

    func selectModel(_ modelId: String) {
        let model = CohereModelCatalog.resolve(modelId)
        let detectionChanged = model.detectsLanguage != selectedModel.detectsLanguage
        selectedModel = model
        host?.setUserDefault(model.id, forKey: Self.selectedModelKey)
        if detectionChanged {
            // Whether the host picks the language depends on the model.
            host?.notifyCapabilitiesChanged()
        }
    }

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
    var dictionaryTermsSupport: DictionaryTermsSupport { .unsupported }

    var supportedLanguages: [String] { cohereSupportedLanguages }

    // MARK: - Transcription

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginTranscriptionError.notConfigured
        }

        let model = selectedModel
        guard let lang = Self.requestLanguage(for: language, model: model) else {
            // 03-2026 has no language detection. For automatic detection the host picks one of
            // `languagesForHostDetection`; without one of them the request fails here instead of sending English.
            throw CoherePluginError.explicitLanguageRequired(supportedLanguages: cohereSupportedLanguages)
        }
        // The host asks for word times when it keeps them, for example for subtitles or speakers.
        let wantsWordTimestamps = model.returnsWordTimestamps && PluginWordTimings.collector != nil

        guard let url = URL(string: "https://api.cohere.com/v2/audio/transcriptions") else {
            throw PluginTranscriptionError.apiError("Invalid Cohere API URL")
        }

        // The API takes at most 25 MB per request, about 13 minutes of WAV.
        return try await PluginAudioChunking.transcribe(audio) { chunk in
            let boundary = UUID().uuidString
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 120
            request.httpBody = Self.formBody(
                boundary: boundary,
                model: model.id,
                language: lang,
                transcriptMode: model.transcriptMode,
                wordTimestamps: wantsWordTimestamps,
                wavData: chunk.wavData
            )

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
                let errorBody = PluginHTTPErrorBodyFormatter.summary(from: responseData, response: httpResponse)
                throw PluginTranscriptionError.apiError("HTTP \(httpResponse.statusCode): \(errorBody)")
            }

            if let htmlPageSummary = PluginHTTPErrorBodyFormatter.htmlPageSummary(
                from: responseData,
                response: httpResponse
            ) {
                throw PluginTranscriptionError.apiError(
                    "Failed to parse Cohere response: \(htmlPageSummary)"
                )
            }

            guard let parsed = Self.parseResponse(responseData) else {
                throw PluginTranscriptionError.apiError("Failed to parse Cohere response")
            }
            if wantsWordTimestamps {
                PluginWordTimings.report(parsed.words)
            }

            // With `auto` the API answers "auto", not the language it heard.
            return PluginTranscriptionResult(text: parsed.text, detectedLanguage: lang == "auto" ? nil : lang)
        }
    }

    /// The `language` field for a host language code: the Cohere code, `auto` when the model
    /// detects the language itself, or nil when the model needs a language it did not get.
    static func requestLanguage(for language: String?, model: CohereTranscriptionModel) -> String? {
        if let code = cohereLanguage(for: language) {
            return code
        }
        return model.detectsLanguage ? "auto" : nil
    }

    /// The base ISO 639-1 code Cohere accepts for a host language code, or nil when there is none.
    static func cohereLanguage(for language: String?) -> String? {
        guard let language else { return nil }
        let normalized = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty, normalized != "auto", normalized != "und" else { return nil }
        let baseCode = normalized.split(separator: "-", omittingEmptySubsequences: true).first.map(String.init)
        let canonicalCode = baseCode == "cmn" ? "zh" : baseCode
        guard let canonicalCode, cohereSupportedLanguages.contains(canonicalCode) else { return nil }
        return canonicalCode
    }

    /// The multipart form: `model`, `language`, the transcript mode, the word timestamp fields when asked for,
    /// and the audio.
    static func formBody(
        boundary: String,
        model: String,
        language: String,
        transcriptMode: String? = nil,
        wordTimestamps: Bool,
        wavData: Data
    ) -> Data {
        var fields = [("model", model), ("language", language)]
        if let transcriptMode {
            fields.append(("transcript_mode", transcriptMode))
        }
        if wordTimestamps {
            fields.append(("response_format", "verbose_json"))
            fields.append(("timestamp_granularities[]", "word"))
        }

        var body = Data()
        for (name, value) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(wavData)
        body.append("\r\n".data(using: .utf8)!)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }

    /// The text and, in a `verbose_json` answer, the word times in seconds.
    static func parseResponse(_ data: Data) -> (text: String, words: [PluginWordTiming])? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = json["text"] as? String else {
            return nil
        }
        let words = (json["words"] as? [[String: Any]] ?? []).compactMap { word -> PluginWordTiming? in
            guard let text = word["word"] as? String,
                  let start = (word["start"] as? NSNumber)?.doubleValue,
                  let end = (word["end"] as? NSNumber)?.doubleValue else {
                return nil
            }
            return PluginWordTiming(text: text, start: start, end: end)
        }
        return (text, words)
    }

    // MARK: - API Key Validation

    fileprivate func validateApiKey(_ key: String) async -> Bool {
        guard let url = URL(string: "https://api.cohere.com/v2/models") else { return false }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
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
        AnyView(CohereSettingsView(plugin: self))
    }

    // MARK: - Internal Methods for Settings

    fileprivate func setApiKey(_ key: String) {
        _apiKey = key
        if let host {
            do {
                try host.storeSecret(key: "api-key", value: key)
            } catch {
                print("[CoherePlugin] Failed to store API key: \(error)")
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
                print("[CoherePlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }
}

// MARK: - Host Language Detection

extension CoherePlugin: HostLanguageDetectionEnginePlugin {
    /// Empty for Transcribe 2 and 2 Nano, which detect the language themselves.
    var languagesForHostDetection: [String] {
        selectedModel.detectsLanguage ? [] : cohereSupportedLanguages
    }
}

// MARK: - Errors

enum CoherePluginError: LocalizedError {
    case explicitLanguageRequired(supportedLanguages: [String])

    var errorDescription: String? {
        switch self {
        case .explicitLanguageRequired(let supportedLanguages):
            let message = Bundle(for: CoherePlugin.self).localizedString(
                forKey: "Cohere Transcribe 03-2026 requires an explicitly selected supported language. Automatic language detection needs Cohere Transcribe 2 or 2 Nano. Supported languages:",
                value: nil,
                table: nil
            )
            return "\(message) \(supportedLanguages.joined(separator: ", "))."
        }
    }
}

// MARK: - Settings View

private struct CohereSettingsView: View {
    let plugin: CoherePlugin
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var selectedModelId = ""
    private let bundle = Bundle(for: CoherePlugin.self)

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

                VStack(alignment: .leading, spacing: 8) {
                    Text("Model", bundle: bundle)
                        .font(.headline)

                    Picker(String(localized: "Model", bundle: bundle), selection: $selectedModelId) {
                        ForEach(plugin.transcriptionModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedModelId) {
                        plugin.selectModel(selectedModelId)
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
            }
            selectedModelId = plugin.selectedModelId ?? CohereModelCatalog.defaultModel.id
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
