import SwiftUI
import TypeWhisperPluginSDK

struct LocalLLMSettingsView: View {
    @ObservedObject var plugin: LocalLLMPlugin
    private let bundle = Bundle(for: LocalLLMPlugin.self)
    @State private var modelState: LocalLLMModelState = .notLoaded
    @State private var selectedModelId: String = ""
    @State private var llmTemperatureMode: PluginLLMTemperatureMode = .custom
    @State private var generationTemperature: Double = LocalLLMPlugin.defaultGenerationTemperature
    @State private var downloadProgress: Double = 0
    @State private var hfTokenInput = ""
    @State private var isValidatingToken = false
    @State private var tokenValidationResult: Bool?
    @State private var loadTask: Task<Void, Never>?

    private var trimmedHfTokenInput: String {
        hfTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var storedHfToken: String {
        plugin.huggingFaceToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var hasStoredHfToken: Bool {
        !storedHfToken.isEmpty
    }

    private let hostMemoryGB = LocalLLMPlugin.hostMemoryGB
    private let recommendedModel = LocalLLMPlugin.recommendedModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(LocalLLMPlugin.pluginName)
                .font(.headline)

            Text("Local LLM on Apple Silicon with Gemma 4, Qwen3.5, and LFM2.5 models. No API key required.", bundle: bundle)
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Generation", bundle: bundle)
                    .font(.subheadline)
                    .fontWeight(.medium)

                Picker(String(localized: "Temperature Mode", bundle: bundle), selection: $llmTemperatureMode) {
                    Text("Provider Default", bundle: bundle).tag(PluginLLMTemperatureMode.providerDefault)
                    Text("Custom", bundle: bundle).tag(PluginLLMTemperatureMode.custom)
                }
                .onChange(of: llmTemperatureMode) { _, newValue in
                    plugin.setLLMTemperatureMode(newValue)
                }

                if llmTemperatureMode == .custom {
                    HStack {
                        Text("Temperature", bundle: bundle)
                        Spacer()
                        Text(generationTemperature, format: .number.precision(.fractionLength(2)))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .font(.caption)

                    Slider(value: $generationTemperature, in: 0...1, step: 0.05)
                        .onChange(of: generationTemperature) { _, newValue in
                            plugin.setGenerationTemperature(newValue)
                        }
                        .accessibilityLabel(Text("Temperature", bundle: bundle))

                    HStack {
                        Text("Precise", bundle: bundle)
                        Spacer()
                        Text("Creative", bundle: bundle)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else {
                    Text("Uses the model's built-in default temperature.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("HuggingFace Token", bundle: bundle)
                    .font(.subheadline)
                    .fontWeight(.medium)

                Text("Optional. Increases download rate limits. Free at [huggingface.co/settings/tokens](https://app.typewhisper.com/go/api-key/local-llm-mlx)", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    SecureField("hf_...", text: $hfTokenInput)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text("Hugging Face token", bundle: bundle))

                    Button(String(localized: "Save", bundle: bundle)) {
                        validateAndSaveHuggingFaceToken()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(trimmedHfTokenInput.isEmpty || isValidatingToken)
                    .accessibilityLabel(Text("Save Hugging Face token", bundle: bundle))

                    if hasStoredHfToken {
                        Button(String(localized: "Remove", bundle: bundle)) {
                            hfTokenInput = ""
                            tokenValidationResult = nil
                            isValidatingToken = false
                            plugin.clearHuggingFaceToken()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Remove Hugging Face token", bundle: bundle))
                    }
                }

                if isValidatingToken {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("Validating token...", bundle: bundle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let tokenValidationResult {
                    HStack(spacing: 4) {
                        Image(systemName: tokenValidationResult ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(tokenValidationResult ? .green : .red)
                            .accessibilityHidden(true)
                        Text(
                            tokenValidationResult
                                ? String(localized: "Valid HuggingFace Token", bundle: bundle)
                                : String(localized: "Invalid HuggingFace Token", bundle: bundle)
                        )
                        .font(.caption)
                        .foregroundStyle(tokenValidationResult ? .green : .red)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Model", bundle: bundle)
                    .font(.subheadline)
                    .fontWeight(.medium)

                ForEach(LocalLLMPlugin.availableModels) { modelDef in
                    modelRow(modelDef)
                }
            }

            if let recommendedModel {
                Text("For this Mac with \(hostMemoryGB) GB of memory, \(recommendedModel.displayName) is recommended. Smaller models respond faster but follow instructions less reliably.", bundle: bundle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if case .error(let message) = modelState {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityLabel(Text("Error", bundle: bundle))
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .onAppear {
            modelState = plugin.modelState
            selectedModelId = plugin.selectedLLMModelId ?? LocalLLMPlugin.availableModels.first?.id ?? ""
            llmTemperatureMode = plugin.llmTemperatureMode
            generationTemperature = plugin.generationTemperature
            downloadProgress = plugin.currentDownloadProgress
            if let token = plugin.huggingFaceToken, !token.isEmpty {
                hfTokenInput = token
            }
        }
        .task {
            if case .notLoaded = plugin.modelState, plugin.shouldRestoreLoadedModelsPassively {
                await plugin.restoreLoadedModel(allowDownloads: false)
                modelState = plugin.modelState
                downloadProgress = plugin.currentDownloadProgress
            }
        }
        .onReceive(plugin.$modelState) { newValue in
            modelState = newValue
        }
        .onReceive(plugin.$downloadProgress) { newValue in
            downloadProgress = newValue
        }
        .onChange(of: hfTokenInput) { _, newValue in
            let trimmedValue = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedValue != storedHfToken {
                tokenValidationResult = nil
            }
        }
    }

    @ViewBuilder
    private func modelRow(_ modelDef: LocalLLMModelDef) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(modelDef.displayName)
                        .font(.body)
                    if modelDef.id == recommendedModel?.id {
                        Text("Recommended for this Mac", bundle: bundle)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.blue.opacity(0.15), in: Capsule())
                            .foregroundStyle(.blue)
                    }
                }
                if !modelDef.usageHint.isEmpty {
                    Text(LocalizedStringKey(modelDef.usageHint), bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("\(modelDef.sizeDescription) - RAM: \(modelDef.ramRequirement)")
                    .font(.caption)
                    .foregroundStyle(modelDef.minimumMemoryGB > hostMemoryGB ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                if modelDef.minimumMemoryGB > hostMemoryGB {
                    Text("This Mac has \(hostMemoryGB) GB of memory, less than this model needs.", bundle: bundle)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            // The taller experimental column would otherwise be read before the model name.
            .accessibilitySortPriority(1)

            Spacer()

            let isDownloaded = plugin.isModelDownloaded(modelDef)
            let hasCachedModelFiles = plugin.hasCachedModelFiles(modelDef)

            if case .downloading = modelState, selectedModelId == modelDef.id {
                HStack(spacing: 8) {
                    if plugin.hasVisibleDownloadProgress {
                        ProgressView(value: downloadProgress)
                            .frame(width: 80)
                            .accessibilityLabel(Text("Downloading \(modelDef.displayName)", bundle: bundle))
                        Text("\(Int(downloadProgress * 100))%")
                            .font(.caption)
                            .monospacedDigit()
                            .accessibilityHidden(true)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(Text("Downloading \(modelDef.displayName)", bundle: bundle))
                    }
                    Button(String(localized: "Cancel", bundle: bundle)) {
                        cancelCurrentLoad()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Cancel loading \(modelDef.displayName)", bundle: bundle))
                }
            } else if case .loading = modelState, selectedModelId == modelDef.id {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Loading \(modelDef.displayName)", bundle: bundle))
                    Button(String(localized: "Cancel", bundle: bundle)) {
                        cancelCurrentLoad()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Cancel loading \(modelDef.displayName)", bundle: bundle))
                }
            } else if case .ready(let loadedId) = modelState, loadedId == modelDef.id {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel(Text("Loaded", bundle: bundle))
                    Button(String(localized: "Unload", bundle: bundle)) {
                        unloadCurrentModel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Unload \(modelDef.displayName)", bundle: bundle))

                    Button(String(localized: "Remove", bundle: bundle), role: .destructive) {
                        removeDownloadedModel(modelDef)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Remove \(modelDef.displayName)", bundle: bundle))
                }
            } else if isRecoverableCachedModelError(for: modelDef) {
                Button(String(localized: "Delete cached model", bundle: bundle)) {
                    resetCachedModel(modelDef)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(Text("Delete cached model \(modelDef.displayName)", bundle: bundle))
            } else if isDownloaded || hasCachedModelFiles {
                HStack(spacing: 8) {
                    if isDownloaded, modelDef.id == plugin.modelIdLoadedOnDemand, modelState == .notLoaded {
                        PluginModelLoadsOnDemandStatus(bundle: bundle)
                    } else {
                        Button(
                            isDownloaded
                                ? String(localized: "Load", bundle: bundle)
                                : String(localized: "Download & Load", bundle: bundle)
                        ) {
                            startLoading(modelDef)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(modelState == .downloading || modelState == .loading)
                        .accessibilityLabel(
                            isDownloaded
                                ? Text("Load \(modelDef.displayName)", bundle: bundle)
                                : Text("Download and load \(modelDef.displayName)", bundle: bundle)
                        )
                    }

                    Button(String(localized: "Remove", bundle: bundle), role: .destructive) {
                        removeDownloadedModel(modelDef)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(modelState == .downloading || modelState == .loading)
                    .accessibilityLabel(Text("Remove \(modelDef.displayName)", bundle: bundle))
                }
            } else if let experimentalWarning = modelDef.experimentalWarning {
                VStack(alignment: .trailing, spacing: 6) {
                    Text("Experimental", bundle: bundle)
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.orange)
                    Text(LocalizedStringKey(experimentalWarning), bundle: bundle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 220, alignment: .trailing)

                    Button(String(localized: "Try anyway", bundle: bundle)) {
                        startLoading(modelDef)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(modelState == .downloading || modelState == .loading)
                    .accessibilityLabel(Text("Try \(modelDef.displayName) anyway", bundle: bundle))
                }
            } else {
                Button(String(localized: "Download & Load", bundle: bundle)) {
                    startLoading(modelDef)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(modelState == .downloading || modelState == .loading)
                .accessibilityLabel(Text("Download and load \(modelDef.displayName)", bundle: bundle))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private func isRecoverableCachedModelError(for modelDef: LocalLLMModelDef) -> Bool {
        if case .error = modelState,
           plugin.loadErrorSuggestsCacheReset,
           selectedModelId == modelDef.id,
           plugin.hasCachedModelFiles(modelDef) {
            return true
        }
        return false
    }

    private func resetCachedModel(_ modelDef: LocalLLMModelDef) {
        loadTask?.cancel()
        loadTask = nil
        plugin.resetCachedModel(modelDef)
        modelState = plugin.modelState
        downloadProgress = plugin.currentDownloadProgress
    }

    private func unloadCurrentModel() {
        loadTask?.cancel()
        loadTask = nil
        plugin.unloadModel()
        modelState = plugin.modelState
        downloadProgress = plugin.currentDownloadProgress
    }

    private func removeDownloadedModel(_ modelDef: LocalLLMModelDef) {
        loadTask?.cancel()
        loadTask = nil
        Task {
            do {
                try await plugin.deleteDownloadedModel(modelDef.id)
                await MainActor.run {
                    if selectedModelId == modelDef.id {
                        selectedModelId = plugin.selectedLLMModelId ?? LocalLLMPlugin.availableModels.first?.id ?? ""
                    }
                    modelState = plugin.modelState
                    downloadProgress = plugin.currentDownloadProgress
                }
            } catch {
                await MainActor.run {
                    modelState = .error(error.localizedDescription)
                    downloadProgress = plugin.currentDownloadProgress
                }
            }
        }
    }

    private func startLoading(_ modelDef: LocalLLMModelDef) {
        selectedModelId = modelDef.id
        let alreadyDownloaded = plugin.isModelDownloaded(modelDef)
        plugin.beginModelLoad(for: modelDef, isAlreadyDownloaded: alreadyDownloaded)
        modelState = plugin.modelState
        downloadProgress = plugin.currentDownloadProgress
        loadTask?.cancel()
        loadTask = Task {
            do {
                try await plugin.loadModel(modelDef)
            } catch is CancellationError {
            } catch {
            }

            await MainActor.run {
                modelState = plugin.modelState
                downloadProgress = plugin.currentDownloadProgress
                loadTask = nil
            }
        }
    }

    private func cancelCurrentLoad() {
        loadTask?.cancel()
        loadTask = nil
        plugin.cancelModelLoad()
        modelState = plugin.modelState
        downloadProgress = plugin.currentDownloadProgress
    }

    private func validateAndSaveHuggingFaceToken() {
        let trimmedToken = trimmedHfTokenInput
        guard !trimmedToken.isEmpty else { return }

        isValidatingToken = true
        tokenValidationResult = nil

        Task {
            let isValid = await plugin.validateHuggingFaceToken(trimmedToken)
            await MainActor.run {
                isValidatingToken = false
                tokenValidationResult = isValid
                if isValid {
                    hfTokenInput = trimmedToken
                    plugin.saveHuggingFaceToken(trimmedToken)
                }
            }
        }
    }
}
