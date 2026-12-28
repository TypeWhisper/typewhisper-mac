import Foundation
import os
import SwiftUI
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

enum TinyASRPluginError: LocalizedError, Equatable {
    case noPackInstalled
    case languageNotInstalled(String)
    case languageUnavailable(String)
    case translationUnsupported
    case downloadFailed
    case verificationFailed(String)
    case invalidArchive

    var errorDescription: String? {
        let bundle = TinyASRPlugin.localizationBundle
        switch self {
        case .noPackInstalled:
            return String(localized: "Download a language pack in the TinyASR settings first.", bundle: bundle)
        case .languageNotInstalled(let code):
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            return String.localizedStringWithFormat(
                String(localized: "Download the language pack for %@ in the TinyASR settings first.", bundle: bundle), name
            )
        case .languageUnavailable(let code):
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            return String.localizedStringWithFormat(
                String(localized: "TinyASR does not support %@.", bundle: bundle), name
            )
        case .translationUnsupported:
            return String(localized: "TinyASR does not translate.", bundle: bundle)
        case .downloadFailed:
            return String(localized: "The language pack could not be downloaded.", bundle: bundle)
        case .verificationFailed, .invalidArchive:
            return String(localized: "The downloaded language pack is damaged. Try again.", bundle: bundle)
        }
    }
}

@objc(TinyASRPlugin)
final class TinyASRPlugin: NSObject, LanguageHintDictionaryTermHintTranscriptionEnginePlugin, LiveLanguageHintDictionaryTermHintTranscriptionCapablePlugin, DictionaryTermsCapabilityProviding, DictionaryTermsBudgetProviding, LiveTranscriptionProgressModeProviding, HostModelLifecyclePolicyAwarePlugin, PluginDownloadedModelManaging, PluginSettingsActivityReporting, @unchecked Sendable {
    static let pluginId = "com.typewhisper.tinyasr"
    static let pluginName = "TinyASR"
    static let modelId = "tinyasr"

    static var localizationBundle: Bundle {
        #if SWIFT_PACKAGE
        .module
        #else
        Bundle(for: TinyASRPlugin.self)
        #endif
    }

    enum Download: Sendable, Equatable {
        case running(Double)
        case failed(String)
    }

    private struct State {
        var host: (any HostServices)?
        var store: TinyASRPackStore?
        var installed: [TinyASRPack] = []
        var downloads: [String: Download] = [:]
        var tasks: [String: Task<Void, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let runtime: TinyASRRuntime

    required override convenience init() {
        // The helper is a program of its own: this bundle contains no recognition code.
        let helper = Bundle(for: TinyASRPlugin.self).bundleURL.appendingPathComponent("Contents/Helpers/tinyasr-helper")
        self.init(runtime: TinyASRRuntime(engine: TinyASRHelperEngine(executable: helper)))
    }

    init(runtime: TinyASRRuntime) {
        self.runtime = runtime
        super.init()
    }

    func activate(host: any HostServices) {
        activate(host: host, store: TinyASRPackStore(pluginDataDirectory: host.pluginDataDirectory))
    }

    func activate(host: any HostServices, store: TinyASRPackStore) {
        let installed = store.installedPacks()
        state.withLock {
            $0.host = host
            $0.store = store
            $0.installed = installed
        }
    }

    func deactivate() {
        let tasks = state.withLock { state in
            defer { state = State() }
            return Array(state.tasks.values)
        }
        tasks.forEach { $0.cancel() }
        triggerAutoUnload()
    }

    // MARK: - Engine

    var providerId: String { "tinyasr" }
    var providerDisplayName: String { Self.pluginName }

    /// A pack loads in a fraction of a second when a transcription starts, so the engine is ready
    /// as soon as one is installed.
    var isConfigured: Bool { !installedPacks.isEmpty }

    var transcriptionModels: [PluginModelInfo] {
        [
            PluginModelInfo(
                id: Self.modelId,
                displayName: Self.pluginName,
                sizeDescription: Self.sizeDescription(TinyASRCatalog.packs[0]),
                languageCount: supportedLanguages.count
            ),
        ]
    }

    var selectedModelId: String? { Self.modelId }
    func selectModel(_ modelId: String) {}

    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { true }
    var liveTranscriptionProgressMode: LiveTranscriptionProgressMode { .completeSnapshot }

    var dictionaryTermsSupport: DictionaryTermsSupport { .supported }
    /// The helper chooses from a long list what resembles the audio.
    var dictionaryTermsBudget: DictionaryTermsBudget { DictionaryTermsBudget(maxTerms: 1000) }

    /// The languages of the installed packs, or of all packs while none is installed.
    var supportedLanguages: [String] {
        let installed = installedPacks
        return TinyASRCatalog.languageCodes(of: installed.isEmpty ? TinyASRCatalog.packs : installed)
    }

    @objc func triggerAutoUnload() {
        Task { [runtime] in await runtime.unload() }
    }

    // MARK: - Transcription

    func transcribe(
        audio: AudioData, language: String?, translate: Bool, prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(audio: audio, language: language, translate: translate, prompt: prompt) { _ in true }
    }

    func transcribe(
        audio: AudioData, language: String?, translate: Bool, prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio, languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate, prompt: prompt, onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData, languageSelection: PluginLanguageSelection, translate: Bool, prompt: String?
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio, languageSelection: languageSelection, translate: translate, prompt: prompt
        ) { _ in true }
    }

    func transcribe(
        audio: AudioData, languageSelection: PluginLanguageSelection, translate: Bool, prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio, languageSelection: languageSelection, translate: translate, prompt: prompt,
            dictionaryTermHints: [], onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData, language: String?, translate: Bool, prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio, language: language, translate: translate, prompt: prompt,
            dictionaryTermHints: dictionaryTermHints
        ) { _ in true }
    }

    func transcribe(
        audio: AudioData, language: String?, translate: Bool, prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint], onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio, languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate, prompt: prompt, dictionaryTermHints: dictionaryTermHints, onProgress: onProgress
        )
    }

    func transcribe(
        audio: AudioData, languageSelection: PluginLanguageSelection, translate: Bool, prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> PluginTranscriptionResult {
        try await transcribe(
            audio: audio, languageSelection: languageSelection, translate: translate, prompt: prompt,
            dictionaryTermHints: dictionaryTermHints
        ) { _ in true }
    }

    func transcribe(
        audio: AudioData, languageSelection: PluginLanguageSelection, translate: Bool, prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint], onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        guard !translate else { throw TinyASRPluginError.translationUnsupported }
        let (targets, store) = try targets(for: languageSelection)
        guard !audio.samples.isEmpty else { return PluginTranscriptionResult(text: "") }
        let terms = terms(from: dictionaryTermHints, prompt: prompt)

        return try await runtime.withRestart { [runtime] in
            var target = targets[0]
            if targets.count > 1 {
                let detector = try await runtime.languageDetector(store: store)
                guard let detected = try await detector.detect(in: audio.samples, among: targets.map(\.language.engineCode)),
                      let match = targets.first(where: { $0.language.engineCode == detected.code }) else {
                    // Nothing was said.
                    return PluginTranscriptionResult(text: "")
                }
                target = match
            }
            let model = try await runtime.model(for: target.pack, store: store)
            let words = try await model.transcribe(
                audio.samples, language: target.language.engineCode, terms: terms.texts
            ) {
                onProgress(terms.applySpelling(to: $0).transcript)
            }
            return TinyASRResult.make(terms.applySpelling(to: words), language: target.language)
        }
    }

    func createLiveTranscriptionSession(
        language: String?, translate: Bool, prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate, prompt: prompt, onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection, translate: Bool, prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: languageSelection, translate: translate, prompt: prompt,
            dictionaryTermHints: [], onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        language: String?, translate: Bool, prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint], onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        try await createLiveTranscriptionSession(
            languageSelection: PluginLanguageSelection(requestedLanguage: language),
            translate: translate, prompt: prompt, dictionaryTermHints: dictionaryTermHints, onProgress: onProgress
        )
    }

    func createLiveTranscriptionSession(
        languageSelection: PluginLanguageSelection, translate: Bool, prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint], onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        guard !translate else { throw TinyASRPluginError.translationUnsupported }
        let (targets, store) = try targets(for: languageSelection)
        let terms = terms(from: dictionaryTermHints, prompt: prompt)
        return try await runtime.withRestart { [runtime] in
            let detector = targets.count > 1 ? try await runtime.languageDetector(store: store) : nil
            return try await TinyASRLiveTranscription(targets: targets, detector: detector, terms: terms, open: { target in
                try await runtime.withRestart {
                    try await runtime.model(for: target.pack, store: store)
                        .makeLiveSession(language: target.language.engineCode, terms: terms.texts)
                }
            }, onProgress: onProgress)
        }
    }

    /// Hosts without term hints put the dictionary terms into the prompt.
    private func terms(from hints: [PluginDictionaryTermHint], prompt: String?) -> TinyASRTerms {
        let hints = hints.isEmpty ? PluginDictionaryTerms.termHints(fromPrompt: prompt) : hints
        return TinyASRTerms(PluginDictionaryTerms.clippedTermHints(from: hints, budget: dictionaryTermsBudget).map(\.text))
    }

    /// The requested language, or the languages to choose from: the user's selected ones, or all
    /// installed ones.
    private func targets(for selection: PluginLanguageSelection) throws -> ([TinyASRTarget], TinyASRPackStore) {
        guard let store = state.withLock({ $0.store }) else { throw TinyASRPluginError.noPackInstalled }
        let installed = refreshInstalledPacks(store)
        guard !installed.isEmpty else { throw TinyASRPluginError.noPackInstalled }
        let isAutomatic: (String) -> Bool = { ["", "auto", "und"].contains($0.lowercased()) }
        if let code = selection.requestedLanguage, !isAutomatic(code) {
            guard let target = TinyASRCatalog.target(for: code, in: installed) else {
                throw TinyASRCatalog.target(for: code, in: TinyASRCatalog.packs) == nil
                    ? TinyASRPluginError.languageUnavailable(code) : .languageNotInstalled(code)
            }
            return ([target], store)
        }
        let hints = selection.languageHints.filter { !isAutomatic($0) }
        let targets = TinyASRCatalog.detectionTargets(among: hints, in: installed)
        guard !targets.isEmpty else { throw TinyASRPluginError.languageNotInstalled(hints[0]) }
        return (targets, store)
    }

    // MARK: - Language packs

    /// Looks at the files again: they may have been removed in the Finder.
    private func refreshInstalledPacks(_ store: TinyASRPackStore) -> [TinyASRPack] {
        let installed = store.installedPacks()
        let changedHost = state.withLock { state in
            defer { state.installed = installed }
            return state.installed == installed ? nil : state.host
        }
        changedHost?.notifyCapabilitiesChanged()
        return installed
    }

    var installedPacks: [TinyASRPack] { state.withLock { $0.installed } }
    var downloads: [String: Download] { state.withLock { $0.downloads } }

    var downloadedModels: [PluginModelInfo] {
        installedPacks.map {
            PluginModelInfo(
                id: $0.id,
                displayName: "\(Self.pluginName): \($0.displayName())",
                sizeDescription: Self.sizeDescription($0),
                languageCount: $0.languages.count,
                downloaded: true
            )
        }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        guard let pack = TinyASRCatalog.pack(modelId) else { return }
        let (store, host) = state.withLock { ($0.store, $0.host) }
        guard let store else { return }
        await runtime.unload(packId: modelId)
        try store.remove(pack)
        state.withLock { $0.installed = store.installedPacks() }
        host?.notifyCapabilitiesChanged()
    }

    /// Only a click in the settings starts a download.
    func download(_ pack: TinyASRPack) {
        state.withLock { state in
            guard state.tasks[pack.id] == nil, let host = state.host, let store = state.store else { return }
            state.downloads[pack.id] = .running(0)
            state.tasks[pack.id] = Task { [weak self] in
                let failure: String?
                do {
                    try host.requireModelDownloadAllowed()
                    try await store.install(pack) { [weak self] fraction in
                        self?.state.withLock {
                            if case .running = $0.downloads[pack.id] { $0.downloads[pack.id] = .running(fraction) }
                        }
                    }
                    failure = nil
                } catch {
                    failure = Task.isCancelled ? nil : error.localizedDescription
                }
                guard let self else { return }
                let installed = store.installedPacks()
                let isActive = self.state.withLock { state in
                    // A cancelled download may already have been replaced by a new one.
                    guard state.host != nil, !Task.isCancelled else { return false }
                    state.tasks[pack.id] = nil
                    state.downloads[pack.id] = failure.map(Download.failed)
                    state.installed = installed
                    return true
                }
                if isActive { host.notifyCapabilitiesChanged() }
            }
        }
    }

    func cancelDownload(_ pack: TinyASRPack) {
        let task = state.withLock { state in
            state.downloads[pack.id] = nil
            return state.tasks.removeValue(forKey: pack.id)
        }
        task?.cancel()
    }

    static func sizeDescription(_ pack: TinyASRPack) -> String {
        ByteCountFormatter.string(fromByteCount: pack.file.size, countStyle: .file)
    }

    // MARK: - Settings

    var currentSettingsActivity: PluginSettingsActivity? {
        for case .running(let progress) in downloads.values {
            return PluginSettingsActivity(
                message: String(localized: "Downloading language pack", bundle: Self.localizationBundle),
                progress: progress
            )
        }
        return nil
    }

    @MainActor var settingsView: AnyView? { AnyView(TinyASRSettingsView(plugin: self)) }
}
