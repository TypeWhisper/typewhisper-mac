import Foundation
import SwiftUI
import TypeWhisperPluginSDK

// MARK: - Plugin Entry Point

@objc(CerebrasPlugin)
final class CerebrasPlugin: NSObject, LLMProviderPlugin, LLMTemperatureAndEffortControllableProvider, LLMModelSelectable, @unchecked Sendable {
    static let pluginId = "com.typewhisper.cerebras"
    static let pluginName = "Cerebras"
    static let reasoningEffortsKey = "reasoningEfforts"

    fileprivate var host: HostServices?
    fileprivate var _apiKey: String?
    fileprivate var _selectedLLMModelId: String?
    fileprivate var _llmTemperatureModeRaw: String = PluginLLMTemperatureMode.providerDefault.rawValue
    fileprivate var _llmTemperatureValue: Double = 0.3
    fileprivate var _fetchedModels: [CerebrasFetchedModel] = []
    /// The Reasoning Effort picked in the plugin settings, per model ID. The
    /// settings write it on the main thread while requests read it, so every
    /// access goes through `reasoningEffortsLock`.
    private var _reasoningEfforts: [String: String] = [:]
    private let reasoningEffortsLock = NSLock()

    private let chatHelper = PluginOpenAIChatHelper(
        baseURL: "https://api.cerebras.ai"
    )

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        _apiKey = host.loadSecret(key: "api-key")
        if let data = host.userDefault(forKey: "fetchedModels") as? Data,
           let models = try? JSONDecoder().decode([CerebrasFetchedModel].self, from: data) {
            _fetchedModels = models
        }
        _selectedLLMModelId = (host.userDefault(forKey: "selectedLLMModel") as? String)
            .map(Self.currentModelId(for:))
        _llmTemperatureModeRaw = host.userDefault(forKey: "llmTemperatureMode") as? String
            ?? PluginLLMTemperatureMode.providerDefault.rawValue
        _llmTemperatureValue = host.userDefault(forKey: "llmTemperatureValue") as? Double
            ?? 0.3
        let savedEfforts = host.userDefault(forKey: Self.reasoningEffortsKey) as? [String: String] ?? [:]
        reasoningEffortsLock.withLock { _reasoningEfforts = savedEfforts }
    }

    func deactivate() {
        host = nil
    }

    // MARK: - LLMProviderPlugin

    var providerName: String { "Cerebras" }

    var isAvailable: Bool {
        guard let key = _apiKey else { return false }
        return !key.isEmpty
    }

    // Nice display names for known model IDs
    private static let displayNames: [String: String] = [
        "llama3.1-8b": "Llama 3.1 8B",
        "gpt-oss-120b": "GPT-OSS 120B",
        "qwen-3-235b-a22b-instruct-2507": "Qwen 3 235B",
        "zai-glm-4.7": "ZAI GLM 4.7",
        "qwen-3.8-27b": "Qwen 3.8 27B",
        "kimi-k3": "Kimi K3",
        "kimi-k3.1-pro": "Kimi K3.1 Pro",
        "zai-glm-5.3-flash": "ZAI GLM 5.3 Flash",
        "gemma-4-31b": "Gemma 4 31B",
    ]

    private static let fallbackModels: [PluginModelInfo] = [
        PluginModelInfo(id: "gpt-oss-120b", displayName: "GPT-OSS 120B"),
    ]

    /// Models Cerebras deprecated, mapped to the model it recommends instead.
    /// The saved selection and a model list fetched before the deprecation use
    /// the replacement.
    private static let replacedModelIds: [String: String] = [
        "llama3.1-8b": "gpt-oss-120b",
        "qwen-3-235b-a22b-instruct-2507": "gpt-oss-120b",
        "zai-glm-4.7": "gpt-oss-120b",
    ]

    static func currentModelId(for modelId: String) -> String {
        replacedModelIds[modelId] ?? modelId
    }

    var supportedModels: [PluginModelInfo] {
        if _fetchedModels.isEmpty {
            return Self.fallbackModels
        }
        // A list fetched before Cerebras retired a model can still hold it.
        var seen = Set<String>()
        return _fetchedModels.compactMap { model in
            let id = Self.currentModelId(for: model.id)
            guard seen.insert(id).inserted else { return nil }
            return PluginModelInfo(id: id, displayName: Self.displayNames[id] ?? id)
        }
    }

    func process(systemPrompt: String, userText: String, model: String?) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting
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

    func process(systemPrompt: String, userText: String, model: String?, effort: String?) async throws -> String {
        try await process(
            systemPrompt: systemPrompt,
            userText: userText,
            model: model,
            temperatureDirective: .inheritProviderSetting,
            effort: effort
        )
    }

    func process(
        systemPrompt: String,
        userText: String,
        model: String?,
        temperatureDirective: PluginLLMTemperatureDirective,
        effort: String?
    ) async throws -> String {
        guard let apiKey = _apiKey, !apiKey.isEmpty else {
            throw PluginChatError.notConfigured
        }
        let modelId = llmModelId(for: model)
        return try await chatHelper.process(
            apiKey: apiKey,
            model: modelId,
            systemPrompt: systemPrompt,
            userText: userText,
            reasoningEffort: requestReasoningEffort(effort, forModelId: modelId),
            temperature: providerTemperatureDirective.resolvedTemperature(applying: temperatureDirective)
        )
    }

    private func llmModelId(for model: String?) -> String {
        Self.currentModelId(for: model ?? _selectedLLMModelId ?? supportedModels.first!.id)
    }

    // MARK: - Reasoning Effort

    func supportedEfforts(for model: String?) -> [PluginLLMEffortInfo] {
        let bundle = Bundle(for: CerebrasPlugin.self)
        return CerebrasReasoningEffort.supportedEfforts(forModelId: llmModelId(for: model)).map { effort in
            PluginLLMEffortInfo(id: effort, displayName: Self.effortDisplayName(effort, bundle: bundle))
        }
    }

    /// The level a request without an explicit effort uses: the one picked in the
    /// plugin settings for that model, otherwise Cerebras' own default.
    func defaultEffortId(for model: String?) -> String? {
        savedReasoningEffort(forModelId: llmModelId(for: model))
    }

    func savedReasoningEffort(forModelId modelId: String) -> String? {
        let supported = CerebrasReasoningEffort.supportedEfforts(forModelId: modelId)
        if let saved = storedReasoningEffort(forModelId: modelId), supported.contains(saved) {
            return saved
        }
        return CerebrasReasoningEffort.providerDefault(forModelId: modelId)
    }

    func setReasoningEffort(_ effort: String, forModelId modelId: String) {
        let efforts = reasoningEffortsLock.withLock {
            _reasoningEfforts[modelId] = effort
            return _reasoningEfforts
        }
        host?.setUserDefault(efforts, forKey: Self.reasoningEffortsKey)
    }

    private func storedReasoningEffort(forModelId modelId: String) -> String? {
        reasoningEffortsLock.withLock { _reasoningEfforts[modelId] }
    }

    /// The `reasoning_effort` a request sends: the workflow's level, else the one
    /// picked in the plugin settings. Nil leaves the field out, so a model keeps
    /// Cerebras' default until a level is picked, and models without reasoning
    /// levels never get the field.
    func requestReasoningEffort(_ requested: String?, forModelId modelId: String) -> String? {
        let supported = CerebrasReasoningEffort.supportedEfforts(forModelId: modelId)
        if let requested, supported.contains(requested) {
            return requested
        }
        if let saved = storedReasoningEffort(forModelId: modelId), supported.contains(saved) {
            return saved
        }
        return nil
    }

    static func effortDisplayName(_ effort: String, bundle: Bundle) -> String {
        switch effort {
        case "none": String(localized: "Off", bundle: bundle)
        case "low": String(localized: "Low", bundle: bundle)
        case "medium": String(localized: "Medium", bundle: bundle)
        case "high": String(localized: "High", bundle: bundle)
        case "max": String(localized: "Max", bundle: bundle)
        default: effort
        }
    }

    func selectLLMModel(_ modelId: String) {
        _selectedLLMModelId = modelId
        host?.setUserDefault(modelId, forKey: "selectedLLMModel")
    }

    var selectedLLMModelId: String? { _selectedLLMModelId }
    @objc var preferredModelId: String? { _selectedLLMModelId }
    var llmTemperatureMode: PluginLLMTemperatureMode {
        PluginLLMTemperatureMode(rawValue: _llmTemperatureModeRaw) ?? .providerDefault
    }
    var llmTemperatureValue: Double { _llmTemperatureValue }
    fileprivate var providerTemperatureDirective: PluginLLMTemperatureDirective {
        PluginLLMTemperatureDirective(mode: llmTemperatureMode, value: _llmTemperatureValue)
    }

    func setLLMTemperatureMode(_ mode: PluginLLMTemperatureMode) {
        _llmTemperatureModeRaw = mode.rawValue
        host?.setUserDefault(mode.rawValue, forKey: "llmTemperatureMode")
    }

    func setLLMTemperatureValue(_ value: Double) {
        let clamped = min(max(value, 0.0), 2.0)
        _llmTemperatureValue = clamped
        host?.setUserDefault(clamped, forKey: "llmTemperatureValue")
    }

    // MARK: - Settings View

    var settingsView: AnyView? {
        AnyView(CerebrasSettingsView(plugin: self))
    }

    // Internal methods for settings
    func setApiKey(_ key: String) {
        _apiKey = key
        if let host {
            do {
                try host.storeSecret(key: "api-key", value: key)
            } catch {
                print("[CerebrasPlugin] Failed to store API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func removeApiKey() {
        _apiKey = nil
        if let host {
            do {
                try host.storeSecret(key: "api-key", value: "")
            } catch {
                print("[CerebrasPlugin] Failed to delete API key: \(error)")
            }
            host.notifyCapabilitiesChanged()
        }
    }

    func validateApiKey(_ key: String) async -> Bool {
        guard !key.isEmpty,
              let url = URL(string: "https://api.cerebras.ai/v1/models") else { return false }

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

    func setFetchedModels(_ models: [CerebrasFetchedModel]) {
        _fetchedModels = models
        if let data = try? JSONEncoder().encode(models) {
            host?.setUserDefault(data, forKey: "fetchedModels")
        }
        host?.notifyCapabilitiesChanged()
    }

    fileprivate func fetchModels() async -> [CerebrasFetchedModel] {
        guard let apiKey = _apiKey, !apiKey.isEmpty,
              let url = URL(string: "https://api.cerebras.ai/v1/models") else { return [] }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await PluginHTTPClient.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return [] }

            struct ModelsResponse: Decodable {
                let data: [CerebrasFetchedModel]
            }

            let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
            return decoded.data.sorted { $0.id < $1.id }
        } catch {
            return []
        }
    }
}

// MARK: - Reasoning Effort Catalog

/// The `reasoning_effort` levels Cerebras documents per model, in the order the
/// settings list them, and the level Cerebras uses when the field is missing.
/// Other models get no picker and no field.
enum CerebrasReasoningEffort {
    private static let catalog: [String: (efforts: [String], providerDefault: String)] = [
        "gpt-oss-120b": (["low", "medium", "high"], "medium"),
        "qwen-3.8-27b": (["none", "low", "medium", "high"], "high"),
        "kimi-k3": (["low", "high", "max"], "max"),
        "kimi-k3.1-pro": (["low", "medium", "high", "max"], "max"),
        "zai-glm-5.3-flash": (["low", "high", "max"], "max"),
        // Gemma 4 reasons the same at low, medium and high, so it only switches on.
        "gemma-4-31b": (["none", "high"], "none"),
    ]

    static func supportedEfforts(forModelId modelId: String) -> [String] {
        catalog[modelId]?.efforts ?? []
    }

    static func providerDefault(forModelId modelId: String) -> String? {
        catalog[modelId]?.providerDefault
    }
}

// MARK: - Fetched Model

struct CerebrasFetchedModel: Codable, Sendable {
    let id: String
    let displayName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case owned_by
    }

    init(id: String, displayName: String?) {
        self.id = id
        self.displayName = displayName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        _ = try container.decodeIfPresent(String.self, forKey: .owned_by)
        displayName = nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
    }
}

// MARK: - Settings View

private struct CerebrasSettingsView: View {
    let plugin: CerebrasPlugin
    @State private var apiKeyInput = ""
    @State private var isValidating = false
    @State private var validationResult: Bool?
    @State private var showApiKey = false
    @State private var selectedModel: String = ""
    @State private var llmTemperatureMode: PluginLLMTemperatureMode = .providerDefault
    @State private var llmTemperatureValue: Double = 0.3
    @State private var fetchedModels: [CerebrasFetchedModel] = []
    @State private var reasoningEffort: String = ""
    private let bundle = Bundle(for: CerebrasPlugin.self)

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

                    if plugin.isAvailable {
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

                Link(String(localized: "Get API Key", bundle: bundle),
                     destination: URL(string: "https://app.typewhisper.com/go/api-key/cerebras")!)
                    .font(.caption)
            }

            if plugin.isAvailable {
                Divider()

                // LLM Model Selection
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("LLM Model", bundle: bundle)
                            .font(.headline)

                        Spacer()

                        Button {
                            refreshModels()
                        } label: {
                            Label(String(localized: "Refresh", bundle: bundle), systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Refresh LLM models", bundle: bundle))
                    }

                    Picker(String(localized: "LLM Model", bundle: bundle), selection: $selectedModel) {
                        ForEach(plugin.supportedModels, id: \.id) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: selectedModel) {
                        plugin.selectLLMModel(selectedModel)
                        showReasoningEffort()
                    }

                    if fetchedModels.isEmpty {
                        Text("Using default models. Press Refresh to fetch all available models.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !reasoningEfforts.isEmpty {
                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Reasoning Effort", bundle: bundle)
                            .font(.headline)

                        Picker(selection: Binding(
                            get: { reasoningEffort },
                            set: { effort in
                                reasoningEffort = effort
                                plugin.setReasoningEffort(effort, forModelId: selectedModel)
                            }
                        )) {
                            ForEach(reasoningEfforts, id: \.self) { effort in
                                Text(CerebrasPlugin.effortDisplayName(effort, bundle: bundle)).tag(effort)
                            }
                        } label: {
                            Text("Reasoning Effort", bundle: bundle)
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()

                        Text("Lower levels answer faster and use fewer tokens. Workflows can pick their own level.", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Temperature", bundle: bundle)
                        .font(.headline)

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
            selectedModel = plugin.selectedLLMModelId ?? plugin.supportedModels.first?.id ?? ""
            llmTemperatureMode = plugin.llmTemperatureMode
            llmTemperatureValue = plugin.llmTemperatureValue
            fetchedModels = plugin._fetchedModels
            showReasoningEffort()
        }
    }

    private var reasoningEfforts: [String] {
        CerebrasReasoningEffort.supportedEfforts(forModelId: selectedModel)
    }

    private func showReasoningEffort() {
        reasoningEffort = plugin.savedReasoningEffort(forModelId: selectedModel) ?? ""
    }

    private func saveApiKey() {
        let trimmedKey = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        plugin.setApiKey(trimmedKey)

        isValidating = true
        validationResult = nil
        Task {
            let isValid = await plugin.validateApiKey(trimmedKey)
            if isValid {
                let models = await plugin.fetchModels()
                await MainActor.run {
                    isValidating = false
                    validationResult = true
                    if !models.isEmpty {
                        fetchedModels = models
                        plugin.setFetchedModels(models)
                    }
                }
            } else {
                await MainActor.run {
                    isValidating = false
                    validationResult = false
                }
            }
        }
    }

    private func refreshModels() {
        Task {
            let models = await plugin.fetchModels()
            await MainActor.run {
                if !models.isEmpty {
                    fetchedModels = models
                    plugin.setFetchedModels(models)
                    if !models.contains(where: { $0.id == selectedModel }),
                       let first = models.first {
                        selectedModel = first.id
                        plugin.selectLLMModel(first.id)
                    }
                }
            }
        }
    }
}
