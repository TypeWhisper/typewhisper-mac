import Foundation
import os
import SwiftUI
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

enum TinyASRPluginError: LocalizedError, Equatable {
    case noLanguageInstalled
    case languageNotInstalled(String)
    case languageUnavailable(String)
    case translationUnsupported
    case downloadFailed
    case verificationFailed(String)
    case invalidArchive

    var errorDescription: String? {
        let bundle = TinyASRPlugin.localizationBundle
        switch self {
        case .noLanguageInstalled:
            return String(localized: "Add a language in the TinyASR settings first.", bundle: bundle)
        case .languageNotInstalled(let code):
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            return String.localizedStringWithFormat(
                String(localized: "Add %@ in the TinyASR settings first.", bundle: bundle), name
            )
        case .languageUnavailable(let code):
            let name = Locale.current.localizedString(forLanguageCode: code) ?? code
            return String.localizedStringWithFormat(
                String(localized: "TinyASR does not support %@.", bundle: bundle), name
            )
        case .translationUnsupported:
            return String(localized: "TinyASR does not translate.", bundle: bundle)
        case .downloadFailed:
            return String(localized: "The language could not be downloaded.", bundle: bundle)
        case .verificationFailed, .invalidArchive:
            return String(localized: "The downloaded file is damaged. Try again.", bundle: bundle)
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
        case running(TinyASRDownloadProgress)
        case failed(String)
    }

    enum LanguageStatus: Equatable {
        case ready
        case download(Download)
        /// Its files are gone, or TypeWhisper quit during the download.
        case missing
    }

    private static let languagesKey = "languages"

    private struct RunningDownload {
        /// Tells it from another download of the same pack that took its place.
        let id: UUID
        let task: Task<Void, Never>
    }

    private struct State {
        var host: (any HostServices)?
        var store: TinyASRPackStore?
        /// The codes of the languages the user added. Packs only appear where they are downloaded and stored.
        var languages: [String] = []
        var installed: [TinyASRPack] = []
        var downloads: [String: Download] = [:]
        var tasks: [String: RunningDownload] = [:]

        /// The pack for a language: one that is here or on its way, before another is downloaded.
        func pack(for code: String) -> TinyASRPack? {
            let coming = TinyASRCatalog.packs.filter { tasks[$0.id] != nil }
            return [installed, coming, TinyASRCatalog.packs].lazy
                .compactMap { TinyASRCatalog.target(for: code, in: $0)?.pack }.first
        }

        /// The languages that can be transcribed now.
        var ready: [TinyASRTarget] { languages.compactMap { TinyASRCatalog.target(for: $0, in: installed) } }

        func isUsed(_ pack: TinyASRPack) -> Bool { languages.contains { self.pack(for: $0) == pack } }

        /// Installed or loading for a language the user removed.
        var unusedPacks: [TinyASRPack] {
            TinyASRCatalog.packs.filter { (installed.contains($0) || downloads[$0.id] != nil) && !isUsed($0) }
        }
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
        let languages = host.userDefault(forKey: Self.languagesKey) as? [String] ?? Self.likelyLanguages(of: installed)
        state.withLock {
            $0.host = host
            $0.store = store
            $0.languages = languages
            $0.installed = installed
        }
    }

    /// For packs that are here without a choice of languages: the user's macOS languages, or the first of a pack.
    private static func likelyLanguages(of packs: [TinyASRPack]) -> [String] {
        let preferred = Set(Locale.preferredLanguages.map(TinyASRCatalog.baseCode))
        var seen = Set<String>()
        return packs.flatMap { pack in
            let likely = pack.languages.filter { preferred.contains($0.code) }
            return likely.isEmpty ? [pack.languages[0]] : likely
        }.map(\.code).filter { seen.insert($0).inserted }
    }

    func deactivate() {
        let tasks = state.withLock { state in
            defer { state = State() }
            return state.tasks.values.map(\.task)
        }
        tasks.forEach { $0.cancel() }
        triggerAutoUnload()
    }

    // MARK: - Engine

    var providerId: String { "tinyasr" }
    var providerDisplayName: String { Self.pluginName }

    /// A model loads in a fraction of a second when a transcription starts, so the engine is ready
    /// as soon as one language is.
    var isConfigured: Bool { state.withLock { !$0.ready.isEmpty } }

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

    /// The languages the user added, or all while none is ready.
    var supportedLanguages: [String] {
        let ready = state.withLock { $0.ready }
        return TinyASRCatalog.languageCodes(of: ready.isEmpty ? TinyASRCatalog.packs.flatMap { pack in
            pack.languages.map { TinyASRTarget(pack: pack, language: $0) }
        } : ready)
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
            let detector = targets.count > 1 ? try await runtime.languageDetector(store: store) : nil
            func recognize(_ target: TinyASRTarget) async throws -> [RecognizedWord] {
                try await runtime.model(for: target.pack, store: store).transcribe(
                    audio.samples, language: target.language.engineCode, terms: terms.texts
                ) {
                    onProgress(terms.applySpelling(to: $0).transcript)
                }
            }
            let likeliest = if let detector { try await detector.likeliest(of: targets, in: audio.samples) } else { targets[0] }
            guard var target = likeliest else {
                // Nothing was said.
                return PluginTranscriptionResult(text: "")
            }
            var words = try await recognize(target)
            // No words in spite of speech often means that the language was wrong.
            if words.isEmpty, let next = try await detector?.likeliest(
                of: targets.filter({ $0.language != target.language }), in: audio.samples
            ) {
                words = try await recognize(next)
                if !words.isEmpty { target = next }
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

    /// The requested language, or the languages to choose from: the ones selected in TypeWhisper, or
    /// all the user added here.
    private func targets(for selection: PluginLanguageSelection) throws -> ([TinyASRTarget], TinyASRPackStore) {
        guard let store = state.withLock({ $0.store }) else { throw TinyASRPluginError.noLanguageInstalled }
        let installed = refreshInstalledPacks(store)
        let ready = state.withLock { $0.ready }
        guard !ready.isEmpty else { throw TinyASRPluginError.noLanguageInstalled }
        let isAutomatic: (String) -> Bool = { ["", "auto", "und"].contains($0.lowercased()) }
        if let code = selection.requestedLanguage, !isAutomatic(code) {
            guard let target = TinyASRCatalog.target(for: code, in: installed) else {
                throw TinyASRCatalog.target(for: code, in: TinyASRCatalog.packs) == nil
                    ? TinyASRPluginError.languageUnavailable(code) : .languageNotInstalled(code)
            }
            return ([target], store)
        }
        let hints = selection.languageHints.filter { !isAutomatic($0) }
        let targets = TinyASRCatalog.detectionTargets(among: hints.isEmpty ? ready.map(\.language.code) : hints, in: installed)
        guard !targets.isEmpty else { throw TinyASRPluginError.languageNotInstalled(hints[0]) }
        return (targets, store)
    }

    // MARK: - Languages

    var languages: [TinyASRLanguage] {
        let codes = state.withLock { $0.languages }
        return codes.compactMap { code in TinyASRCatalog.languages.first { $0.code == code } }
    }

    func status(of language: TinyASRLanguage) -> LanguageStatus {
        state.withLock { state in
            guard let pack = state.pack(for: language.code), !state.installed.contains(pack) else { return .ready }
            return state.downloads[pack.id].map(LanguageStatus.download) ?? .missing
        }
    }

    var installedBytes: Int64 { state.withLock { $0.store }?.installedBytes ?? 0 }

    /// Downloads what the language needs, unless another language brought it.
    func add(_ language: TinyASRLanguage) {
        updateLanguages { if !$0.contains(language.code) { $0.append(language.code) } }
        download(language)
    }

    /// Only a click in the settings starts a download.
    func download(_ language: TinyASRLanguage) {
        let pack = state.withLock { state in state.pack(for: language.code).flatMap { state.installed.contains($0) ? nil : $0 } }
        if let pack { download(pack) }
    }

    /// Deletes the files as well when no other language needs them.
    func remove(_ language: TinyASRLanguage) async {
        updateLanguages { $0.removeAll { $0 == language.code } }
        for pack in state.withLock({ $0.unusedPacks }) {
            let download = cancelDownload(pack)
            await runtime.unload(packId: pack.id)
            // It may still be writing a file.
            await download?.value
            // The language may be back already.
            let (store, isDownloading) = state.withLock { ($0.isUsed(pack) ? nil : $0.store, !$0.tasks.isEmpty) }
            try? store?.remove(pack, whileDownloading: isDownloading)
        }
        if let store = state.withLock({ $0.store }) { refreshInstalledPacks(store) }
    }

    private func updateLanguages(_ change: @Sendable (inout [String]) -> Void) {
        let (languages, host) = state.withLock { state in
            change(&state.languages)
            return (state.languages, state.host)
        }
        host?.setUserDefault(languages, forKey: Self.languagesKey)
        host?.notifyCapabilitiesChanged()
    }

    /// Looks at the files again: they may have been removed in the Finder.
    @discardableResult
    private func refreshInstalledPacks(_ store: TinyASRPackStore) -> [TinyASRPack] {
        let installed = store.installedPacks()
        let changedHost = state.withLock { state in
            defer { state.installed = installed }
            return state.installed == installed ? nil : state.host
        }
        changedHost?.notifyCapabilitiesChanged()
        return installed
    }

    var downloadedModels: [PluginModelInfo] {
        let (installed, ready) = state.withLock { ($0.installed, $0.ready) }
        return installed.map { pack in
            let added = ready.filter { $0.pack == pack }.map(\.language)
            return PluginModelInfo(
                id: pack.id,
                displayName: "\(Self.pluginName): " + (added.isEmpty ? pack.languages : added).map { $0.displayName() }.joined(separator: ", "),
                sizeDescription: Self.sizeDescription(pack),
                languageCount: added.count,
                downloaded: true
            )
        }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        guard let pack = TinyASRCatalog.pack(modelId), let store = state.withLock({ $0.store }) else { return }
        await runtime.unload(packId: modelId)
        try store.remove(pack, whileDownloading: state.withLock { !$0.tasks.isEmpty })
        let gone = state.withLock { state in
            state.ready.filter { $0.pack == pack && TinyASRCatalog.target(for: $0.language.code, in: store.installedPacks()) == nil }
        }.map(\.language.code)
        updateLanguages { $0.removeAll(where: gone.contains) }
        refreshInstalledPacks(store)
    }

    private func download(_ pack: TinyASRPack) {
        state.withLock { state in
            guard state.tasks[pack.id] == nil, let host = state.host, let store = state.store else { return }
            state.downloads[pack.id] = .running(.init(done: 0, total: store.missingFiles(for: pack).reduce(0) { $0 + $1.size }))
            let id = UUID()
            state.tasks[pack.id] = RunningDownload(id: id, task: Task { [weak self] in
                let failure: String?
                do {
                    try host.requireModelDownloadAllowed()
                    try await store.install(pack) { [weak self] progress in
                        self?.state.withLock {
                            if $0.tasks[pack.id]?.id == id { $0.downloads[pack.id] = .running(progress) }
                        }
                    }
                    failure = nil
                } catch {
                    failure = error.localizedDescription
                }
                guard let self else { return }
                let installed = store.installedPacks()
                let isActive = self.state.withLock { state in
                    // Not after it was cancelled. Another download may have taken its place.
                    guard state.tasks[pack.id]?.id == id else { return false }
                    state.tasks[pack.id] = nil
                    state.downloads[pack.id] = failure.map(Download.failed)
                    state.installed = installed
                    return true
                }
                if isActive { host.notifyCapabilitiesChanged() }
            })
        }
    }

    /// Returns the task, which may take a moment to end.
    private func cancelDownload(_ pack: TinyASRPack) -> Task<Void, Never>? {
        let task = state.withLock { state in
            state.downloads[pack.id] = nil
            return state.tasks.removeValue(forKey: pack.id)?.task
        }
        task?.cancel()
        return task
    }

    static func sizeDescription(_ pack: TinyASRPack) -> String {
        ByteCountFormatter.string(fromByteCount: pack.file.size, countStyle: .file)
    }

    // MARK: - Settings

    var currentSettingsActivity: PluginSettingsActivity? {
        for case .running(let progress) in state.withLock({ $0.downloads }).values {
            return PluginSettingsActivity(
                message: String(localized: "Downloading language", bundle: Self.localizationBundle),
                progress: progress.fraction
            )
        }
        return nil
    }

    @MainActor var settingsView: AnyView? { AnyView(TinyASRSettingsView(plugin: self)) }
}
