import Combine
import Foundation
import SwiftUI
@preconcurrency import AVFoundation
import Speech
import TypeWhisperPluginSDK
import os

// MARK: - Plugin Entry Point

@available(macOS 26, *)
@objc(SpeechAnalyzerPlugin)
final class SpeechAnalyzerPlugin: NSObject, LiveTranscriptionCapablePlugin, TranscriptionModelCatalogProviding, DictionaryTermsCapabilityProviding, DictionaryTermsBudgetProviding, PluginSettingsActivityReporting, PassiveModelRestoreProviding, @unchecked Sendable {
    static let pluginId = "com.typewhisper.speechanalyzer"
    static let pluginName = "Apple Speech"
    private static let logger = Logger(subsystem: "com.typewhisper.speechanalyzer", category: "Plugin")
    private static let maxContextualTerms = 100
    /// Apple's preset for live audio (`progressiveTranscription`) uses these options. Without
    /// `fastResults` the first volatile result only arrives once the input ends, so the live
    /// preview stays empty for the whole recording (#2204).
    static let liveSessionReportingOptions: Set<SpeechTranscriber.ReportingOption> = [
        .volatileResults,
        .fastResults,
    ]

    fileprivate var host: HostServices?
    fileprivate var currentLocale: Locale?
    fileprivate var loadedModelId: String?
    fileprivate var modelState: SpeechModelState = .notLoaded
    fileprivate var downloadProgress: Double = 0
    fileprivate var cachedModels: [SpeechModelDef] = []
    private var releaseTask: Task<Void, Never>?

    private let passiveRestoreController = PluginPassiveModelRestoreController()
    private let modelLoadGate = PluginLocalInferenceGate()

    func requestPassiveModelRestore() {
        passiveRestoreController.request { [weak self] in
            guard let self else { return }
            await self.restoreLoadedModel(allowDownloads: false, passively: true)
        }
    }

    required override init() {
        super.init()
    }

    func activate(host: HostServices) {
        self.host = host
        Task {
            await populateModels()
            host.notifyCapabilitiesChanged()
            if host.shouldRestoreLoadedModelsPassively {
                requestPassiveModelRestore()
            }
        }
    }

    func deactivate() {
        passiveRestoreController.cancel()
        if let locale = currentLocale {
            releaseTask = Task { await AssetInventory.release(reservedLocale: locale) }
        }
        currentLocale = nil
        loadedModelId = nil
        modelState = .notLoaded
        host = nil
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { "speechAnalyzer" }
    var providerDisplayName: String { "Apple Speech" }

    var isConfigured: Bool {
        currentLocale != nil && loadedModelId != nil
    }

    var transcriptionModels: [PluginModelInfo] {
        guard let selectedModelId else { return [] }
        return cachedModels
            .filter { $0.id == selectedModelId }
            .map {
                PluginModelInfo(
                    id: $0.id,
                    displayName: $0.displayName,
                    sizeDescription: "System-managed",
                    languageCount: 1,
                    loaded: $0.id == loadedModelId
                )
            }
    }

    var availableModels: [PluginModelInfo] {
        cachedModels.map { def in
            PluginModelInfo(
                id: def.id,
                displayName: def.displayName,
                sizeDescription: "System-managed",
                languageCount: 1,
                loaded: def.id == loadedModelId
            )
        }
    }

    var selectedModelId: String? {
        Self.selectedModelId(loadedModelId: loadedModelId, host: host)
    }

    static func selectedModelId(loadedModelId: String?, host: HostServices?) -> String? {
        loadedModelId ?? (host?.userDefault(forKey: "loadedModel") as? String)
    }

    func selectModel(_ modelId: String) {
        // Selecting a different model requires unloading and reloading
        if modelId != loadedModelId {
            Task {
                if cachedModels.isEmpty {
                    await populateModels()
                    host?.notifyCapabilitiesChanged()
                }
                if let modelDef = cachedModels.first(where: { $0.id == modelId }) {
                    await loadModel(modelDef)
                }
            }
        }
    }

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }
    var dictionaryTermsBudget: DictionaryTermsBudget { DictionaryTermsBudget(maxTerms: Self.maxContextualTerms) }

    var supportedLanguages: [String] {
        AppleSpeechModelSelection.supportedLanguages(fromModelIds: cachedModels.map(\.id))
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        guard let locale = currentLocale else {
            throw PluginTranscriptionError.notConfigured
        }
        if translate {
            throw PluginTranscriptionError.apiError("Apple Speech does not support translation")
        }
        guard !audio.samples.isEmpty else {
            return Self.emptyResult(locale: locale)
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.setContext(Self.analysisContext(from: prompt))

        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        let stream = Self.analyzerInputs(from: audio.samples, format: format)

        let resultTask = Task<String, Error> {
            var fullText = ""
            for try await result in transcriber.results {
                if result.isFinal {
                    fullText += String(result.text.characters)
                }
            }
            return fullText
        }

        try await analyzer.start(inputSequence: stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()

        let text = try await resultTask.value

        return PluginTranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            detectedLanguage: locale.language.languageCode?.identifier
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        guard let locale = currentLocale else {
            throw PluginTranscriptionError.notConfigured
        }
        if translate {
            throw PluginTranscriptionError.apiError("Apple Speech does not support translation")
        }
        guard !audio.samples.isEmpty else {
            return Self.emptyResult(locale: locale)
        }

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults],
            attributeOptions: []
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.setContext(Self.analysisContext(from: prompt))

        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        let stream = Self.analyzerInputs(from: audio.samples, format: format)

        let resultTask = Task<String, Error> {
            var fullText = ""
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    fullText += text
                } else {
                    let combined = fullText + text
                    if !onProgress(combined) { break }
                }
            }
            return fullText
        }

        try await analyzer.start(inputSequence: stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()

        let text = try await resultTask.value

        return PluginTranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            detectedLanguage: locale.language.languageCode?.identifier
        )
    }

    /// Without any audio, `transcriber.results` does not end after the analyzer finished.
    fileprivate static func emptyResult(locale: Locale) -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "", detectedLanguage: locale.language.languageCode?.identifier)
    }

    static func analysisContext(from prompt: String?) -> AnalysisContext {
        let context = AnalysisContext()
        let terms = PluginDictionaryTerms.terms(fromPrompt: prompt)
        let limitedTerms = Array(terms.prefix(Self.maxContextualTerms))
        if limitedTerms.count < terms.count {
            logger.warning("Apple Speech limited dictionary terms to \(Self.maxContextualTerms) entries")
        }
        if !limitedTerms.isEmpty {
            context.contextualStrings[.general] = limitedTerms
        }
        return context
    }

    func createLiveTranscriptionSession(
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        guard let locale = currentLocale else {
            throw PluginTranscriptionError.notConfigured
        }
        if translate {
            throw PluginTranscriptionError.apiError("Apple Speech does not support translation")
        }

        let session = SpeechAnalyzerLiveSession(locale: locale, prompt: prompt, onProgress: onProgress)
        try await session.start()
        return session
    }

    // MARK: - Model Management

    fileprivate func populateModels() async {
        let locales = await SpeechTranscriber.supportedLocales
        cachedModels = locales.compactMap { locale in
            let localeId = locale.identifier
            guard !localeId.isEmpty else { return nil }
            let name = Locale.current.localizedString(forIdentifier: localeId) ?? localeId
            return SpeechModelDef(id: "speechanalyzer-\(localeId)", displayName: name, locale: locale)
        }.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    fileprivate func loadModel(_ modelDef: SpeechModelDef, passively: Bool = false) async {
        try? await modelLoadGate.withLock { [self] in
            guard host != nil else { return }
            if passively {
                guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
            }
            guard !(isConfigured && loadedModelId == modelDef.id) else { return }
            await performModelLoad(modelDef, allowDownloads: !passively)
        }
    }

    private func performModelLoad(_ modelDef: SpeechModelDef, allowDownloads: Bool) async {
        modelState = .downloading
        downloadProgress = 0.1

        do {
            // Wait for any pending release
            await releaseTask?.value

            downloadProgress = 0.2

            let transcriber = SpeechTranscriber(locale: modelDef.locale, preset: .transcription)

            // Download assets if needed
            if let downloader = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                guard allowDownloads else {
                    modelState = .notLoaded
                    return
                }
                try host?.requireModelDownloadAllowed()
                let downloadProgressObj = downloader.progress
                let progressTask = Task.detached { [downloadProgressObj] in
                    while !downloadProgressObj.isFinished && !Task.isCancelled {
                        let fraction = 0.2 + downloadProgressObj.fractionCompleted * 0.6
                        self.downloadProgress = fraction
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                defer { progressTask.cancel() }
                try await downloader.downloadAndInstall()
            }

            downloadProgress = 0.9
            try await AssetInventory.reserve(locale: modelDef.locale)

            guard !Task.isCancelled, host != nil else {
                await AssetInventory.release(reservedLocale: modelDef.locale)
                return
            }
            currentLocale = modelDef.locale
            loadedModelId = modelDef.id
            downloadProgress = 1.0
            modelState = .ready

            host?.setUserDefault(modelDef.id, forKey: "loadedModel")
            host?.notifyCapabilitiesChanged()
        } catch {
            guard !Task.isCancelled, host != nil else { return }
            modelState = .error(error.localizedDescription)
            downloadProgress = 0
        }
    }

    @objc func triggerAutoUnload() { unloadModel(clearPersistence: false) }
    @objc func triggerRestoreModel() { Task { await restoreLoadedModel(allowDownloads: true) } }
    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        guard let modelId = modelId.map(String.init) else { return }
        if loadedModelId != nil, loadedModelId != modelId {
            unloadModel(clearPersistence: false)
        }
        // Saved before it loads, so a failed load falls back to this model and not to the one just
        // unloaded: after a model override, such as the Recorder's, that one is the override's.
        host?.setUserDefault(modelId, forKey: "loadedModel")
        Task {
            if cachedModels.isEmpty {
                await populateModels()
            }
            guard let modelDef = cachedModels.first(where: { $0.id == modelId }) else {
                modelState = .error("Unknown Apple Speech model '\(modelId)'.")
                host?.notifyCapabilitiesChanged()
                return
            }
            await loadModel(modelDef)
        }
    }
    @objc(triggerRestoreModelForLanguage:)
    func triggerRestoreModel(forLanguage languageCode: NSString?) {
        let requestedLanguage = languageCode as String?
        Task { await prepareModelForTranscription(languageCode: requestedLanguage) }
    }

    func unloadModel(clearPersistence: Bool = true) {
        if let locale = currentLocale {
            releaseTask = Task { await AssetInventory.release(reservedLocale: locale) }
        }
        currentLocale = nil
        loadedModelId = nil
        modelState = .notLoaded
        downloadProgress = 0
        if clearPersistence {
            host?.setUserDefault(nil, forKey: "loadedModel")
        }
        host?.notifyCapabilitiesChanged()
    }

    func restoreLoadedModel(allowDownloads: Bool = true, passively: Bool = false) async {
        guard !Task.isCancelled else { return }
        if passively {
            guard host?.shouldRestoreLoadedModelsPassively == true, !isConfigured else { return }
        }
        if cachedModels.isEmpty {
            await populateModels()
            host?.notifyCapabilitiesChanged()
        }

        guard let savedId = host?.userDefault(forKey: "loadedModel") as? String,
              let modelDef = cachedModels.first(where: { $0.id == savedId }) else {
            return
        }
        if !allowDownloads {
            let hasInstalledAssets = await self.hasInstalledAssets(for: modelDef)
            guard hasInstalledAssets else { return }
        }
        await loadModel(modelDef, passively: passively)
    }

    func prepareModelForTranscription(languageCode: String?) async {
        if cachedModels.isEmpty {
            await populateModels()
            host?.notifyCapabilitiesChanged()
        }

        let trimmedLanguage = languageCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLanguage = trimmedLanguage?.isEmpty == false ? trimmedLanguage : nil

        if let normalizedLanguage,
           let modelDef = preferredModel(forLanguageCode: normalizedLanguage) {
            if loadedModelId != modelDef.id {
                await loadModel(modelDef)
            }
            return
        }

        if isConfigured {
            return
        }

        if normalizedLanguage == nil,
           let savedId = host?.userDefault(forKey: "loadedModel") as? String,
           let modelDef = cachedModels.first(where: { $0.id == savedId }) {
            await loadModel(modelDef)
            return
        }

        guard normalizedLanguage == nil,
              let modelDef = preferredSystemLocaleModel() else {
            return
        }
        await loadModel(modelDef)
    }

    private func preferredModel(forLanguageCode languageCode: String) -> SpeechModelDef? {
        guard let modelId = AppleSpeechModelSelection.preferredModelId(
            fromModelIds: cachedModels.map(\.id),
            localeIdentifier: languageCode,
            languageCode: languageCode,
            preferredModelId: selectedModelId,
            fallbackLocaleIdentifier: Locale.current.identifier,
            fallbackToFirst: false
        ) else {
            return nil
        }
        return cachedModels.first { $0.id == modelId }
    }

    private func preferredSystemLocaleModel() -> SpeechModelDef? {
        guard let modelId = AppleSpeechModelSelection.preferredModelId(
            fromModelIds: cachedModels.map(\.id)
        ) else {
            return nil
        }
        return cachedModels.first { $0.id == modelId }
    }

    private func hasInstalledAssets(for modelDef: SpeechModelDef) async -> Bool {
        let transcriber = SpeechTranscriber(locale: modelDef.locale, preset: .transcription)
        do {
            return try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) == nil
        } catch {
            return false
        }
    }

    // MARK: - Audio Helpers

    nonisolated static func createBuffer(from samples: [Float]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            buffer.floatChannelData![0].update(from: ptr.baseAddress!, count: samples.count)
        }
        return buffer
    }

    /// The most audio one `AnalyzerInput` gets: 10 seconds at 16 kHz. From a buffer longer than
    /// about 2.5 minutes, SpeechAnalyzer transcribes only the end and reports no error (#2370).
    static let maxInputSampleCount = 160_000

    /// Consecutive ranges of at most `maxInputSampleCount` that cover all samples in order.
    static func inputRanges(sampleCount: Int) -> [Range<Int>] {
        stride(from: 0, to: sampleCount, by: maxInputSampleCount).map { start in
            start..<min(start + maxInputSampleCount, sampleCount)
        }
    }

    /// All samples in order as inputs for SpeechAnalyzer. Each one is converted only when the
    /// analyzer asks for it. The analyzer joins them without a gap, so a word may span two.
    static func analyzerInputs(from samples: [Float], format: AVAudioFormat?) -> AsyncStream<AnalyzerInput> {
        let remainingRanges = OSAllocatedUnfairLock(initialState: inputRanges(sampleCount: samples.count)[...])
        return AsyncStream {
            guard let range = remainingRanges.withLock({ $0.popFirst() }) else { return nil }
            return AnalyzerInput(buffer: prepareBuffer(Array(samples[range]), targetFormat: format))
        }
    }

    fileprivate static func prepareBuffer(_ samples: [Float], targetFormat: AVAudioFormat?) -> AVAudioPCMBuffer {
        let sourceBuffer = createBuffer(from: samples)

        guard let targetFormat else {
            return sourceBuffer
        }

        guard sourceBuffer.format != targetFormat else {
            return sourceBuffer
        }

        guard let converter = AVAudioConverter(from: sourceBuffer.format, to: targetFormat) else {
            return sourceBuffer
        }

        let sampleRateRatio = targetFormat.sampleRate / sourceBuffer.format.sampleRate
        let frameCapacity = AVAudioFrameCount(
            (Double(sourceBuffer.frameLength) * sampleRateRatio).rounded(.up)
        )
        guard let convertedBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat, frameCapacity: frameCapacity
        ) else {
            return sourceBuffer
        }

        let consumedLock = OSAllocatedUnfairLock(initialState: false)
        var conversionError: NSError?
        converter.convert(to: convertedBuffer, error: &conversionError) { _, statusPtr in
            let wasConsumed = consumedLock.withLock { consumed in
                let prev = consumed
                consumed = true
                return prev
            }
            if wasConsumed {
                statusPtr.pointee = .noDataNow
                return nil
            }
            statusPtr.pointee = .haveData
            return sourceBuffer
        }

        if conversionError != nil {
            return sourceBuffer
        }

        return convertedBuffer
    }

    // MARK: - Settings View

    var currentSettingsActivity: PluginSettingsActivity? {
        switch modelState {
        case .notLoaded, .ready:
            return nil
        case .downloading:
            return PluginSettingsActivity(
                message: String(localized: "Downloading language model", bundle: Bundle(for: Self.self)),
                progress: downloadProgress
            )
        case .error(let message):
            return PluginSettingsActivity(message: message, isError: true)
        }
    }

    var settingsView: AnyView? {
        AnyView(SpeechAnalyzerSettingsView(plugin: self))
    }
}

@available(macOS 26, *)
actor SpeechAnalyzerLiveSession: LiveTranscriptionSession {
    private let locale: Locale
    private let prompt: String?
    private let onProgress: @Sendable (String) -> Bool
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let stream: AsyncStream<AnalyzerInput>
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private let resultTask: Task<String, Error>
    private var didFinish = false
    private var hasSentAudio = false

    init(locale: Locale, prompt: String?, onProgress: @escaping @Sendable (String) -> Bool) {
        self.locale = locale
        self.prompt = prompt
        self.onProgress = onProgress
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: SpeechAnalyzerPlugin.liveSessionReportingOptions,
            attributeOptions: []
        )
        self.transcriber = transcriber
        self.analyzer = SpeechAnalyzer(modules: [transcriber])
        let streamParts = AsyncStream<AnalyzerInput>.makeStream()
        self.stream = streamParts.stream
        self.continuation = streamParts.continuation
        let progressHandler = onProgress
        self.resultTask = Task<String, Error> {
            var fullText = ""
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    fullText += text
                } else {
                    let combined = fullText + text
                    if !progressHandler(combined) { break }
                }
            }
            return fullText
        }
    }

    func start() async throws {
        try await analyzer.setContext(SpeechAnalyzerPlugin.analysisContext(from: prompt))
        try await analyzer.start(inputSequence: stream)
    }

    func appendAudio(samples: [Float]) async throws {
        guard !didFinish, !samples.isEmpty else { return }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        guard !didFinish else { return }
        hasSentAudio = true
        // The first append can bring all the audio recorded while the session opened.
        for range in SpeechAnalyzerPlugin.inputRanges(sampleCount: samples.count) {
            let buffer = SpeechAnalyzerPlugin.prepareBuffer(Array(samples[range]), targetFormat: format)
            continuation.yield(AnalyzerInput(buffer: buffer))
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        guard !didFinish else {
            let text = try await resultTask.value
            return PluginTranscriptionResult(
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                detectedLanguage: locale.language.languageCode?.identifier
            )
        }

        didFinish = true
        continuation.finish()
        guard hasSentAudio else {
            resultTask.cancel()
            await analyzer.cancelAndFinishNow()
            return SpeechAnalyzerPlugin.emptyResult(locale: locale)
        }
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let text = try await resultTask.value

        return PluginTranscriptionResult(
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            detectedLanguage: locale.language.languageCode?.identifier
        )
    }

    func cancel() async {
        didFinish = true
        continuation.finish()
        resultTask.cancel()
    }
}

// MARK: - Model Types

struct SpeechModelDef: Identifiable {
    let id: String
    let displayName: String
    let locale: Locale
}

@available(macOS 26, *)
enum SpeechModelState: Equatable {
    case notLoaded
    case downloading
    case ready
    case error(String)
}

// MARK: - Settings View

@available(macOS 26, *)
private struct SpeechAnalyzerSettingsView: View {
    let plugin: SpeechAnalyzerPlugin
    private let bundle = Bundle(for: SpeechAnalyzerPlugin.self)
    @State private var models: [SpeechModelDef] = []
    @State private var modelState: SpeechModelState = .notLoaded
    @State private var loadedModelId: String?
    @State private var onDemandModelId: String?
    @State private var searchText = ""
    @State private var isPolling = false

    private let pollTimer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var filteredModels: [SpeechModelDef] {
        if searchText.isEmpty {
            return models
        }
        return models.filter {
            $0.displayName.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("On-device speech recognition via Apple's Speech framework with streaming support. Select a language model below - only one can be active at a time.", bundle: bundle)
                .font(.callout)
                .foregroundStyle(.secondary)

            if case .ready = modelState, let loadedId = loadedModelId {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    let modelName = models.first(where: { $0.id == loadedId })?.displayName ?? loadedId
                    Text("Active: \(modelName)", bundle: bundle)
                        .font(.callout)

                    Spacer()

                    Button(String(localized: "Unload", bundle: bundle)) {
                        plugin.unloadModel()
                        syncState()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(Text("Unload \(modelName)", bundle: bundle))
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(.green.opacity(0.1)))
            }

            if case .downloading = modelState {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Downloading language model...", bundle: bundle)
                        .font(.callout)
                }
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

            Divider()

            TextField(String(localized: "Search languages...", bundle: bundle), text: $searchText)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(Text("Search languages", bundle: bundle))

            if models.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading available languages...", bundle: bundle)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(filteredModels) { modelDef in
                            languageRow(modelDef)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .padding()
        .task {
            if plugin.cachedModels.isEmpty {
                await plugin.populateModels()
            }
            syncState()
        }
        .onReceive(pollTimer) { _ in
            onDemandModelId = plugin.host?.modelIdLoadedOnDemand
            guard isPolling else {
                // The host may unload the model while the settings stay open.
                modelState = plugin.modelState
                loadedModelId = plugin.loadedModelId
                return
            }
            let pluginState = plugin.modelState
            if pluginState != .notLoaded {
                modelState = pluginState
                loadedModelId = plugin.loadedModelId
            }
            if case .ready = pluginState { isPolling = false }
            else if case .error = pluginState { isPolling = false }
        }
    }

    private func syncState() {
        models = plugin.cachedModels
        modelState = plugin.modelState
        loadedModelId = plugin.loadedModelId
        onDemandModelId = plugin.host?.modelIdLoadedOnDemand
    }

    @ViewBuilder
    private func languageRow(_ modelDef: SpeechModelDef) -> some View {
        HStack {
            Text(modelDef.displayName)
                .font(.callout)

            Spacer()

            if loadedModelId == modelDef.id {
                Image(systemName: "checkmark")
                    .foregroundStyle(.green)
                    .font(.caption)
                    .accessibilityLabel(Text("Active", bundle: bundle))
            } else if modelDef.id == onDemandModelId, modelState == .notLoaded {
                PluginModelLoadsOnDemandStatus(bundle: bundle)
            } else {
                Button(String(localized: "Select", bundle: bundle)) {
                    modelState = .downloading
                    isPolling = true
                    Task {
                        await plugin.loadModel(modelDef)
                        isPolling = false
                        syncState()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(modelState == .downloading)
                .accessibilityLabel(Text("Select \(modelDef.displayName)", bundle: bundle))
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 8)
    }
}
