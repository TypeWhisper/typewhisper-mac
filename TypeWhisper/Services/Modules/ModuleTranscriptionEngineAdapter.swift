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
        var summary: String
        var availability: ModuleTranscriptionAvailability
        var models: [ModuleTranscriptionModel]
        var selectedModelID: String?

        @MainActor
        init(_ engine: any ModuleTranscriptionEngine) {
            displayName = engine.displayName
            summary = engine.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            availability = engine.availability
            models = engine.models
            selectedModelID = engine.selectedModelID
        }

        var selectedModel: ModuleTranscriptionModel? {
            selectedModelID.flatMap { id in models.first { $0.id == id } }
        }

        var isAvailable: Bool { availability.isAvailable }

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
        /// The preparations the app asked for, so deactivating can stop them.
        var preparations: [UUID: Task<Void, Never>] = [:]
        /// The last preparation the app asked for. Only it ends the activity
        /// and reports its error; deactivating clears it.
        var currentPreparation: UUID?
        /// Counts deactivations. A transcription that started before one does
        /// not load its model again, even when the engine is active again.
        var activation = 0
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
        let preparations = state.withLock { state in
            state.host = nil
            state.preparationError = nil
            state.preparingModelID = nil
            state.currentPreparation = nil
            state.activation += 1
            defer { state.preparations = [:] }
            return Array(state.preparations.values)
        }
        for preparation in preparations {
            preparation.cancel()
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

    /// The engine's logo, or nil for the app's generic icon.
    @MainActor
    func makeIcon() -> AnyView? {
        engine.makeIcon()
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
        guard role == .transcription, let reason = snapshot.availability.unavailableReason else {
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
        unloadIfDeactivated()
        refresh()
    }

    /// An engine may finish loading after the app deactivated it; the model
    /// must not stay in memory then.
    @MainActor
    private func unloadIfDeactivated() {
        if state.withLock({ $0.host == nil }) {
            engine.unload()
        }
    }

    /// Downloads and loads a model in the background. The app follows the
    /// model's state and `currentSettingsActivity` while it waits.
    private func startPreparation(of modelID: String) {
        let snapshot = snapshot
        if let reason = snapshot.availability.unavailableReason {
            state.withLock { $0.preparationError = reason }
            onMain { $0.onStateChange?() }
            return
        }
        if snapshot.models.first(where: { $0.id == modelID })?.state == .loaded { return }
        if let refusal = downloadRefusal(for: modelID) {
            state.withLock { $0.preparationError = refusal }
            onMain { $0.onStateChange?() }
            return
        }
        let token = UUID()
        // The task is stored under the lock it needs to finish, so it is
        // always stored before it removes itself.
        state.withLock { state in
            state.preparationError = nil
            state.preparingModelID = modelID
            state.currentPreparation = token
            state.preparations[token] = Task { [weak self, engine] in
                let failure: String?
                do {
                    try await engine.prepare(modelID: modelID)
                    failure = nil
                } catch is CancellationError {
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                }
                await self?.finishPreparation(token, failure: failure)
            }
        }
    }

    private func finishPreparation(_ token: UUID, failure: String?) async {
        let isCurrent = state.withLock { state in
            state.preparations[token] = nil
            guard state.currentPreparation == token else { return false }
            state.currentPreparation = nil
            state.preparingModelID = nil
            if let failure { state.preparationError = failure }
            return true
        }
        await MainActor.run {
            if !isCurrent {
                unloadIfDeactivated()
            }
            refresh()
            // An error or an ended activity changes no model state; the app still has to see it.
            onStateChange?()
        }
    }

    /// Why the managed settings refuse preparing a model whose files are not
    /// on this Mac yet. Loading a downloaded model stays allowed.
    private func downloadRefusal(for modelID: String) -> String? {
        let (snapshot, host) = state.withLock { ($0.snapshot, $0.host) }
        guard let model = snapshot.models.first(where: { $0.id == modelID }), !Self.isDownloaded(model) else {
            return nil
        }
        if let host {
            return host.modelDownloadRefusal
        }
        return ManagedPolicySnapshotStore.shared.providerPolicy.modelDownloadRefusal
    }

    /// Whether the engine is active and was not deactivated since `activation`.
    private func isActive(since activation: Int) -> Bool {
        state.withLock { $0.host != nil && $0.activation == activation }
    }

    /// Loads the model unless the engine has it loaded, downloading it first
    /// when the managed settings allow that.
    private func loadIfNeeded(_ modelID: String) async throws {
        let engine = engine
        let isLoaded = await MainActor.run { engine.models.first { $0.id == modelID }?.state == .loaded }
        guard !isLoaded else { return }
        if let refusal = downloadRefusal(for: modelID) {
            throw ManagedPolicyRefusal(reason: refusal)
        }
        try await engine.prepare(modelID: modelID)
        await refresh()
    }

    /// Runs a transcription that waited for its turn. It loads the model again
    /// if the engine unloaded it meanwhile, but downloads nothing, so a model
    /// deleted meanwhile stays deleted. It gives up when the app deactivated
    /// the engine since the transcription started. On the main actor, so the
    /// app cannot deactivate the engine between the last check and the start.
    @MainActor
    private func transcribeAfterWaiting(
        _ request: ModuleTranscriptionRequest,
        activation: Int,
        progress: @escaping @Sendable (ModuleTranscriptionProgress) -> Bool
    ) async throws -> ModuleTranscriptionResult {
        let model = engine.models.first { $0.id == request.modelID }
        try requireActive(since: activation)
        guard let model, Self.isDownloaded(model) else { throw TranscriptionEngineError.modelNotLoaded }
        if model.state != .loaded {
            try await engine.prepare(modelID: request.modelID)
            refresh()
            try requireActive(since: activation)
        }
        return try await engine.transcribe(request, progress: progress)
    }

    @MainActor
    private func requireActive(since activation: Int) throws {
        guard isActive(since: activation) else {
            unloadIfDeactivated()
            throw TranscriptionEngineError.engineUnavailable(engineName: snapshot.displayName, reason: nil)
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
        let activation = state.withLock { $0.activation }
        let snapshot = snapshot
        if let reason = snapshot.availability.unavailableReason {
            throw TranscriptionEngineError.engineUnavailable(engineName: snapshot.displayName, reason: reason)
        }
        guard !translate else {
            throw TranscriptionEngineError.transcriptionFailed("\(snapshot.displayName) does not translate.")
        }
        guard let model = snapshot.selectedModel else {
            throw TranscriptionEngineError.modelNotLoaded
        }
        try await loadIfNeeded(model.id)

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

        return try await PluginLocalInferenceGate.shared.withLock {
            try Task.checkCancellation()
            let result = try await self.transcribeAfterWaiting(request, activation: activation) { progress in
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
    /// that lists "de". A model that detects the language itself gets nil
    /// instead of a language it does not list. Any other model always gets
    /// one of its languages: the first of the user's preferred languages it
    /// lists, else its first.
    static func requestLanguage(
        _ language: String?,
        for model: ModuleTranscriptionModel,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String? {
        if let listed = listedLanguage(language, in: model.languages) { return listed }
        guard !model.detectsLanguage else { return nil }
        return preferredLanguages.lazy.compactMap { listedLanguage($0, in: model.languages) }.first
            ?? model.languages.first
    }

    private static func listedLanguage(_ language: String?, in languages: [String]) -> String? {
        guard let language, !language.isEmpty, language != "auto" else { return nil }
        if languages.contains(language) { return language }
        let base = String(language.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "").lowercased()
        return languages.contains(base) ? base : nil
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
