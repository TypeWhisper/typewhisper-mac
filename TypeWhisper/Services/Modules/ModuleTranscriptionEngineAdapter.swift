import Combine
import Foundation
import os
import SwiftUI
import TypeWhisperModuleKit
import TypeWhisperPluginSDK

/// Presents a module's transcription engine to the app as the engine of a
/// built-in plugin.
///
/// `PluginManager` registers it with a local manifest, so the engine pickers,
/// dictation, the Recorder, file transcription, watch folders, the local API
/// and the managed settings treat it like the engine of a plugin. Modules
/// depend on ModuleKit only; this type keeps the plugin interface in the app.
///
/// The engine's state lives on the main actor. The adapter keeps a copy that
/// it refreshes when the engine reports a change, because the plugin interface
/// is also read from other threads.
final class ModuleTranscriptionEngineAdapter: NSObject,
    DictionaryTermHintSourceProgressTranscriptionEnginePlugin,
    TranscriptionModelCatalogProviding,
    DictionaryTermsCapabilityProviding,
    HostLanguageDetectionEnginePlugin,
    PluginSettingsActivityReporting,
    PluginDownloadedModelManaging,
    PluginAuthRoleStatusProviding,
    PassiveModelRestoreProviding,
    @unchecked Sendable
{
    static var pluginId: String { "com.typewhisper.module-transcription-engine" }
    static var pluginName: String { "Module Transcription Engine" }

    /// The engine's state as the adapter last read it.
    struct Snapshot: Equatable, Sendable {
        var displayName: String
        var availability: ModuleTranscriptionAvailability
        var models: [ModuleTranscriptionModel]
        var selectedModelID: String?

        @MainActor
        init(_ engine: any ModuleTranscriptionEngine) {
            displayName = engine.displayName
            availability = engine.availability
            models = engine.models
            selectedModelID = engine.selectedModelID
        }

        var selectedModel: ModuleTranscriptionModel? {
            selectedModelID.flatMap { id in models.first { $0.id == id } }
        }

        var isAvailable: Bool { availability == .available }

        /// The same state apart from download progress, which changes too
        /// often to notify the app about each step.
        func differsBeyondProgress(from other: Snapshot) -> Bool {
            func withoutProgress(_ snapshot: Snapshot) -> Snapshot {
                var copy = snapshot
                copy.models = copy.models.map { model in
                    var model = model
                    if case .downloading = model.state { model.state = .downloading(fraction: nil) }
                    return model
                }
                return copy
            }
            return withoutProgress(self) != withoutProgress(other)
        }
    }

    private struct State {
        var snapshot: Snapshot
        var host: (any HostServices)?
        /// Why the last preparation the app asked for failed, until the next one.
        var preparationError: String?
        /// The model a preparation the app asked for is getting ready, reported
        /// as an activity from the moment it was asked, so the app waits for it.
        var preparingModelID: String?
        var restorableModelID: String?
    }

    let engine: any ModuleTranscriptionEngine
    /// Called on the main actor after the engine's state changed beyond download progress.
    var onStateChange: (@MainActor () -> Void)?

    private let state: OSAllocatedUnfairLock<State>
    private let passiveRestore = PluginPassiveModelRestoreController()
    /// Main actor only.
    private var changeObservation: AnyCancellable?
    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "ModuleTranscriptionEngine")

    @MainActor
    init(engine: any ModuleTranscriptionEngine) {
        self.engine = engine
        state = OSAllocatedUnfairLock(initialState: State(snapshot: Snapshot(engine)))
        super.init()
        changeObservation = engine.observeChanges { [weak self] in
            self?.refresh()
        }
    }

    /// Adapters are made with `init(engine:)`; the plugin loader never makes one.
    required override init() {
        preconditionFailure("ModuleTranscriptionEngineAdapter needs an engine.")
    }

    var snapshot: Snapshot {
        state.withLock { $0.snapshot }
    }

    /// Reads the engine's state again and tells the app when it changed.
    @MainActor
    func refresh() {
        let new = Snapshot(engine)
        let (old, host, restorableChanged) = state.withLock { state in
            let old = state.snapshot
            state.snapshot = new
            let restorable = Self.restorableModelID(in: new)
            let changed = restorable != state.restorableModelID
            state.restorableModelID = restorable
            return (old, state.host, changed)
        }
        if restorableChanged {
            persistRestorableModel(new, host: host)
        }
        if new.differsBeyondProgress(from: old) {
            onStateChange?()
        }
    }

    /// The selected model when its files are on this Mac, so it can load without a download.
    private static func restorableModelID(in snapshot: Snapshot) -> String? {
        guard let model = snapshot.selectedModel else { return nil }
        switch model.state {
        case .downloaded, .loading, .loaded:
            return model.id
        case .notDownloaded, .downloading:
            return nil
        }
    }

    /// Local plugins keep the model they restore under `loadedModel`; the app
    /// reads it to tell whether a selected engine can get ready.
    private func persistRestorableModel(_ snapshot: Snapshot, host: (any HostServices)?) {
        host?.setUserDefault(Self.restorableModelID(in: snapshot), forKey: "loadedModel")
    }

    // MARK: - TypeWhisperPlugin

    func activate(host: any HostServices) {
        let snapshot = state.withLock { state in
            state.host = host
            state.restorableModelID = Self.restorableModelID(in: state.snapshot)
            return state.snapshot
        }
        persistRestorableModel(snapshot, host: host)
        if host.shouldRestoreLoadedModelsPassively {
            requestPassiveModelRestore()
        }
    }

    func deactivate() {
        passiveRestore.cancel()
        state.withLock { state in
            state.host = nil
            state.preparationError = nil
        }
        onMain { adapter in
            adapter.engine.unload()
            adapter.refresh()
        }
    }

    @MainActor
    var settingsView: AnyView? {
        engine.makeSettingsContent()
    }

    // MARK: - TranscriptionEnginePlugin

    var providerId: String { engine.id }
    var providerDisplayName: String { snapshot.displayName }

    var isConfigured: Bool {
        let snapshot = snapshot
        return snapshot.isAvailable && snapshot.selectedModel?.state == .loaded
    }

    var transcriptionModels: [PluginModelInfo] { availableModels }

    var availableModels: [PluginModelInfo] {
        snapshot.models.map(Self.pluginModelInfo)
    }

    var downloadedModels: [PluginModelInfo] {
        snapshot.models.filter(Self.isDownloaded).map(Self.pluginModelInfo)
    }

    var selectedModelId: String? { snapshot.selectedModelID }

    func selectModel(_ modelId: String) {
        state.withLock { $0.preparationError = nil }
        onMain { adapter in
            adapter.engine.selectModel(modelId)
            adapter.refresh()
        }
    }

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }

    var supportedLanguages: [String] {
        let snapshot = snapshot
        if let model = snapshot.selectedModel {
            return model.languages
        }
        var seen = Set<String>()
        return snapshot.models.flatMap(\.languages).filter { seen.insert($0).inserted }
    }

    @objc(supportedLanguagesForModelId:)
    func supportedLanguages(forModelId modelId: String?) -> [String] {
        model(withID: modelId)?.languages ?? supportedLanguages
    }

    var dictionaryTermsSupport: DictionaryTermsSupport {
        snapshot.selectedModel?.features.contains(.vocabulary) == true ? .supported : .unsupported
    }

    @objc(supportsDictionaryTermsForModelId:)
    func supportsDictionaryTerms(forModelId modelId: String?) -> NSNumber {
        NSNumber(value: model(withID: modelId)?.features.contains(.vocabulary) == true)
    }

    var languagesForHostDetection: [String] {
        guard let model = snapshot.selectedModel, !model.detectsLanguage else { return [] }
        return model.languages
    }

    private func model(withID modelId: String?) -> ModuleTranscriptionModel? {
        let snapshot = snapshot
        guard let modelId else { return snapshot.selectedModel }
        return snapshot.models.first { $0.id == modelId }
    }

    // MARK: - Status

    func authStatus(for role: PluginAuthRole) -> PluginAuthRoleStatus {
        guard role == .transcription, case .unavailable(let reason) = snapshot.availability else {
            return .available
        }
        return .unavailable(reason: reason)
    }

    var currentSettingsActivity: PluginSettingsActivity? {
        let (snapshot, error, preparing) = state.withLock { ($0.snapshot, $0.preparationError, $0.preparingModelID) }
        if let error {
            return PluginSettingsActivity(message: error, isError: true)
        }
        guard let model = snapshot.selectedModel else { return nil }
        switch model.state {
        case .downloading(let fraction):
            return PluginSettingsActivity(
                message: String(localized: "Downloading \(model.displayName)"),
                progress: fraction
            )
        case .loading:
            return PluginSettingsActivity(message: String(localized: "Loading model…"))
        case .notDownloaded, .downloaded:
            return preparing == model.id ? PluginSettingsActivity(message: String(localized: "Loading model…")) : nil
        case .loaded:
            return nil
        }
    }

    // MARK: - Model lifecycle

    @objc func triggerRestoreModel() {
        guard let modelID = snapshot.selectedModelID else { return }
        startPreparation(of: modelID)
    }

    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        guard let modelId = modelId as String? else {
            triggerRestoreModel()
            return
        }
        guard snapshot.models.contains(where: { $0.id == modelId }) else { return }
        state.withLock { $0.preparationError = nil }
        onMain { adapter in
            if adapter.engine.selectedModelID != modelId {
                adapter.engine.selectModel(modelId)
                adapter.refresh()
            }
            adapter.startPreparation(of: modelId)
        }
    }

    @objc func triggerAutoUnload() {
        onMain { adapter in
            adapter.engine.unload()
            adapter.refresh()
        }
    }

    @objc func triggerPrewarmModel() {
        engine.prewarm()
    }

    func requestPassiveModelRestore() {
        passiveRestore.request { [weak self] in
            await self?.restorePassively()
        }
    }

    @MainActor
    private func restorePassively() async {
        guard let host = state.withLock({ $0.host }), host.shouldRestoreLoadedModelsPassively else { return }
        let snapshot = snapshot
        guard snapshot.isAvailable, let model = snapshot.selectedModel, model.state == .downloaded else { return }
        do {
            try await engine.prepare(modelID: model.id)
        } catch {
            logger.error("Restoring \(model.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        refresh()
    }

    /// Downloads and loads a model in the background. The app follows the
    /// model's state and `currentSettingsActivity` while it waits.
    private func startPreparation(of modelID: String) {
        let snapshot = snapshot
        if case .unavailable(let reason) = snapshot.availability {
            state.withLock { $0.preparationError = reason }
            onMain { $0.onStateChange?() }
            return
        }
        if snapshot.models.first(where: { $0.id == modelID })?.state == .loaded { return }
        state.withLock { state in
            state.preparationError = nil
            state.preparingModelID = modelID
        }
        Task { [weak self, engine] in
            let failure: String?
            do {
                try await engine.prepare(modelID: modelID)
                failure = nil
            } catch is CancellationError {
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            self?.state.withLock { state in
                if state.preparingModelID == modelID { state.preparingModelID = nil }
                if let failure { state.preparationError = failure }
            }
            await MainActor.run {
                self?.refresh()
                // An error or an ended activity changes no model state; the app still has to see it.
                self?.onStateChange?()
            }
        }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        try await engine.deleteModel(modelId)
        await refresh()
    }

    // MARK: - Transcription

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio,
            language: language,
            translate: translate,
            prompt: prompt,
            dictionaryTermHints: [],
            onProgress: onProgress,
            onSourceProgress: { _ in true }
        )
    }

    /// `prompt` carries the dictionary terms, comma-separated, when the host
    /// passes no term hints.
    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        onProgress: @Sendable @escaping (String) -> Bool,
        onSourceProgress: @Sendable @escaping (PluginTranscriptionSourceProgress) -> Bool
    ) async throws -> PluginTranscriptionResult {
        let snapshot = snapshot
        if case .unavailable(let reason) = snapshot.availability {
            throw TranscriptionEngineError.engineUnavailable(engineName: snapshot.displayName, reason: reason)
        }
        guard !translate else {
            throw TranscriptionEngineError.transcriptionFailed("\(snapshot.displayName) does not translate.")
        }
        guard let model = snapshot.selectedModel else {
            throw TranscriptionEngineError.modelNotLoaded
        }
        if model.state != .loaded {
            try await engine.prepare(modelID: model.id)
            await refresh()
        }

        let wantsWords = model.features.contains(.wordTimestamps) && PluginWordTimings.collector != nil
        let request = ModuleTranscriptionRequest(
            modelID: model.id,
            samples: audio.samples,
            language: Self.requestLanguage(language, for: model),
            vocabulary: model.features.contains(.vocabulary)
                ? Self.vocabulary(hints: dictionaryTermHints, prompt: prompt)
                : [],
            wantsWordTimestamps: wantsWords
        )
        guard !request.samples.isEmpty else {
            return PluginTranscriptionResult(text: "", detectedLanguage: request.language)
        }

        let engine = engine
        return try await PluginLocalInferenceGate.shared.withLock {
            try Task.checkCancellation()
            let result = try await engine.transcribe(request) { progress in
                let continuesSource = onSourceProgress(PluginTranscriptionSourceProgress(
                    processedDuration: progress.processedSeconds,
                    totalDuration: progress.totalSeconds,
                    previewText: progress.previewText
                ))
                let continuesPreview = progress.previewText.map(onProgress) ?? true
                return continuesSource && continuesPreview
            }
            try Task.checkCancellation()
            if wantsWords {
                PluginWordTimings.report(result.words.map {
                    PluginWordTiming(text: $0.text, start: $0.start, end: $0.end)
                })
            }
            return PluginTranscriptionResult(
                text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
                detectedLanguage: result.detectedLanguage ?? request.language,
                segments: result.segments.map {
                    PluginTranscriptionSegment(text: $0.text, start: $0.start, end: $0.end)
                }
            )
        }
    }

    /// The language as the model lists it: "de-DE" becomes "de" for a model
    /// that lists "de". A language the model does not list goes through
    /// unchanged, except for models that detect the language themselves.
    static func requestLanguage(_ language: String?, for model: ModuleTranscriptionModel) -> String? {
        guard let language, !language.isEmpty, language != "auto" else { return nil }
        if model.languages.contains(language) { return language }
        let base = String(language.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "").lowercased()
        if model.languages.contains(base) { return base }
        return model.detectsLanguage ? nil : language
    }

    static func vocabulary(hints: [PluginDictionaryTermHint], prompt: String?) -> [String] {
        hints.isEmpty
            ? PluginDictionaryTerms.terms(fromPrompt: prompt)
            : PluginDictionaryTerms.normalizedTermHints(from: hints).map(\.text)
    }

    // MARK: - Helpers

    private static func isDownloaded(_ model: ModuleTranscriptionModel) -> Bool {
        switch model.state {
        case .downloaded, .loading, .loaded:
            return true
        case .notDownloaded, .downloading:
            return false
        }
    }

    private static func pluginModelInfo(_ model: ModuleTranscriptionModel) -> PluginModelInfo {
        PluginModelInfo(
            id: model.id,
            displayName: model.displayName,
            sizeDescription: model.detail,
            languageCount: model.languages.count,
            downloaded: isDownloaded(model),
            loaded: model.state == .loaded
        )
    }

    /// Runs `body` right away on the main thread, else soon on the main actor.
    private func onMain(_ body: @escaping @MainActor (ModuleTranscriptionEngineAdapter) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body(self) }
        } else {
            Task { @MainActor [self] in body(self) }
        }
    }
}
