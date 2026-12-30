import SwiftUI
import TypeWhisperPluginSDK
import os

@objc(KirinkiGlobalPlugin)
final class KirinkiGlobalPlugin: NSObject, TranscriptionEnginePlugin, PluginDownloadedModelManaging, PassiveModelRestoreProviding, PluginSettingsActivityReporting, @unchecked Sendable {
    static let pluginId = "com.typewhisper.kirinki"
    static let pluginName = "Kirinki"
    private static let modelID = "kirinki-global-v1"

    private struct Session: Sendable {
        let engine: KirinkiEngine
        let host: any HostServices
        let preparing = OSAllocatedUnfairLock(initialState: 0)
        var loading: Bool { preparing.withLock { $0 > 0 } }
        let loadFailure = OSAllocatedUnfairLock<String?>(initialState: nil)
    }

    private let state = OSAllocatedUnfairLock<Session?>(initialState: nil)
    private var session: Session? { state.withLock { $0 } }
    private let passiveRestore = PluginPassiveModelRestoreController()

    func activate(host: any HostServices) {
        let engine = KirinkiEngine(directory: host.pluginDataDirectory, open: { try KirinkiHandle(file: $0) }) {
            try PluginHTTPClient.ensureNetworkAccessIsAllowed()
            try host.requireModelDownloadAllowed()
        }
        let session = Session(engine: engine, host: host)
        state.withLock { $0 = session }
        Self.rememberModel(session)
        if host.shouldRestoreLoadedModelsPassively { requestPassiveModelRestore() }
    }

    func deactivate() {
        passiveRestore.cancel()
        let previous = state.withLock { value in
            defer { value = nil }
            return value
        }
        Task { await previous?.engine.unload(stop: true) }
    }

    var providerId: String { "kirinki" }
    var providerDisplayName: String { Self.pluginName }
    // As for other local engines: true while the model is in memory. The app loads an installed model
    // through `triggerRestoreModel` and checks this after `triggerAutoUnload`.
    var isConfigured: Bool { session?.engine.isLoaded == true }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
    var supportedLanguages: [String] { KirinkiAudio.languages }
    var selectedModelId: String? { Self.modelID }
    var transcriptionModels: [PluginModelInfo] {
        let engine = session?.engine
        return [PluginModelInfo(id: Self.modelID, displayName: "Kirinki Global", sizeDescription: "133 MB",
                                languageCount: supportedLanguages.count, downloaded: engine?.installed == true,
                                loaded: engine?.isLoaded == true)]
    }

    var downloadedModels: [PluginModelInfo] { transcriptionModels.filter { $0.downloaded == true } }

    func selectModel(_ modelId: String) {
        guard modelId == Self.modelID, let session else { return }
        Self.startLoading(session)
    }

    // Only an installed model, so that a dictation never starts a download.
    @objc func triggerRestoreModel() {
        guard let session, session.engine.installed else { return }
        Self.startLoading(session)
    }

    @objc(triggerRestoreModelForModel:)
    func triggerRestoreModel(forModel modelId: NSString?) {
        if let modelId { selectModel(modelId as String) }
    }

    func requestPassiveModelRestore() {
        passiveRestore.request { [weak self] in
            guard let session = self?.session, session.host.shouldRestoreLoadedModelsPassively,
                  session.engine.installed, !session.engine.isLoaded else { return }
            _ = await Self.startLoading(session).result
        }
    }

    // The app only loads a model for a dictation when the plugin has stored it as restorable.
    private static func rememberModel(_ session: Session) {
        session.host.setUserDefault(session.engine.installed ? modelID : nil, forKey: "loadedModel")
    }

    var currentSettingsActivity: PluginSettingsActivity? {
        guard let session else { return nil }
        if let fraction = session.engine.progress {
            return PluginSettingsActivity(message: kirinkiString("Downloading…"), progress: fraction)
        }
        if session.loading { return PluginSettingsActivity(message: kirinkiString("Loading…")) }
        if let message = session.loadFailure.withLock({ $0 }) {
            return PluginSettingsActivity(message: message, isError: true)
        }
        return nil
    }

    // Counts as loading at once: the app must not read the failure of an earlier attempt as this one's.
    @discardableResult
    private static func startLoading(_ session: Session) -> Task<Void, Never> {
        session.preparing.withLock { $0 += 1 }
        session.loadFailure.withLock { $0 = nil }
        return Task {
            do {
                try await session.engine.prepare()
                rememberModel(session)
            } catch {
                if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    let message = (error as? CocoaError)?.code == .fileWriteOutOfSpace
                        ? kirinkiString("Free up disk space and try again.") : error.localizedDescription
                    session.loadFailure.withLock { $0 = message }
                }
            }
            session.preparing.withLock { $0 -= 1 }
            session.host.notifyCapabilitiesChanged()
        }
    }

    @objc func triggerAutoUnload() {
        guard let session else { return }
        session.engine.requestUnload()
        Task {
            await session.engine.finishRequestedUnload()
            session.host.notifyCapabilitiesChanged()
        }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        guard modelId == Self.modelID, let session else { return }
        try await Self.remove(session)
    }

    private static func remove(_ session: Session) async throws {
        defer {
            rememberModel(session)
            session.host.notifyCapabilitiesChanged()
        }
        try await session.engine.remove()
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        guard let session else { throw CancellationError() }
        let code = try KirinkiAudio.language(language, preferred: Locale.preferredLanguages)
        let wasLoaded = session.engine.isLoaded
        let text = try await session.engine.transcribe(audio.samples, language: code)
        if !wasLoaded && session.engine.isLoaded { session.host.notifyCapabilitiesChanged() }
        return PluginTranscriptionResult(text: text, detectedLanguage: code)
    }

    @MainActor var settingsView: AnyView? {
        guard let session else { return nil }
        return AnyView(Settings(session: session))
    }

    private struct Settings: View {
        let session: Session
        @State private var status = Status()

        private struct Status: Equatable {
            var progress: Double?
            var loading = false
            var installed = false
            var loaded = false
            var failure: String?
        }

        private var snapshot: Status {
            Status(progress: session.engine.progress, loading: session.loading,
                   installed: session.engine.installed, loaded: session.engine.isLoaded,
                   failure: session.loadFailure.withLock { $0 })
        }

        @State private var removing = false
        @State private var removalError: String?

        var body: some View {
            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Text(kirinkiString("Model")).font(.headline)
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Kirinki Global")
                            Text("133 MB · " + kirinkiString("12 languages"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        actions
                    }
                    Divider()
                    Text(kirinkiString("Automatic uses the first supported language in your system settings."))
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let message = removalError ?? status.failure {
                        Text(message).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                }.padding(6)
            }.padding()
            .task {
                while !Task.isCancelled {
                    let next = snapshot
                    if next != status { status = next }
                    try? await Task.sleep(for: .milliseconds(next.progress == nil ? 500 : 150))
                }
            }
        }

        @ViewBuilder private var actions: some View {
            if let fraction = status.progress {
                ProgressView(value: fraction).frame(width: 76)
                    .accessibilityLabel(kirinkiString("Downloading…"))
                Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                    .font(.caption.monospacedDigit())
                Button(kirinkiString("Cancel")) {
                    Task { await session.engine.unload() }
                }
            } else if status.loading || removing {
                ProgressView().controlSize(.small)
                Text(kirinkiString("Loading…"))
            } else if status.installed {
                let loaded = status.loaded
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(kirinkiString(loaded ? "Loaded" : "Downloaded")).font(.caption)
                Button(kirinkiString("Remove"), role: .destructive) {
                    removing = true
                    removalError = nil
                    Task {
                        defer { removing = false }
                        do {
                            try await KirinkiGlobalPlugin.remove(session)
                            session.loadFailure.withLock { $0 = nil }
                        } catch { removalError = error.localizedDescription }
                    }
                }
            } else {
                Button(kirinkiString("Download")) {
                    KirinkiGlobalPlugin.startLoading(session)
                }.buttonStyle(.borderedProminent)
            }
        }
    }
}

// Owned exclusively by the engine actor. No suspension while using the C handle.
private final class KirinkiHandle: KirinkiDecoder {
    private let pointer: OpaquePointer

    init(file: URL) throws {
        try KirinkiFiles.verify(file, hash: KirinkiFiles.modelHash)
        var config = kirinki_config_default()
        config.profile = KIRINKI_PROFILE_MAIN_APP_15S
        config.num_threads = 4
        config.big_core_affinity = 0
        var handle: OpaquePointer?
        guard kirinki_global_open(file.path, &config, &handle) == KIRINKI_OK, let handle else {
            throw KirinkiError.message(String(cString: kirinki_last_error()))
        }
        pointer = handle
    }

    deinit { kirinki_global_destroy(pointer) }

    func decode(_ samples: ArraySlice<Float>, language: String) throws -> String {
        var options = kirinki_global_options_default()
        options.mode = KIRINKI_MODE_CLEAN
        options.language = kirinki_language_from_code(language)
        var result = kirinki_result_t()
        defer { kirinki_result_free(&result) }
        return try samples.withUnsafeBufferPointer { buffer in
            guard kirinki_global_transcribe_f32(pointer, buffer.baseAddress, buffer.count, &options, &result) == KIRINKI_OK else {
                throw KirinkiError.message(String(cString: kirinki_last_error()))
            }
            return String(cString: result.text).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
