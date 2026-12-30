import SwiftUI
import TypeWhisperPluginSDK
import os

@objc(KirinkiGlobalPlugin)
final class KirinkiGlobalPlugin: NSObject, TranscriptionEnginePlugin, PluginDownloadedModelManaging, PluginSettingsActivityReporting, @unchecked Sendable {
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

    func activate(host: any HostServices) {
        let engine = KirinkiEngine(directory: host.pluginDataDirectory, open: { try KirinkiHandle(file: $0) }) {
            try PluginHTTPClient.ensureNetworkAccessIsAllowed()
            try host.requireModelDownloadAllowed()
        }
        state.withLock { $0 = Session(engine: engine, host: host) }
    }

    func deactivate() {
        let previous = state.withLock { value in
            defer { value = nil }
            return value
        }
        Task { await previous?.engine.unload(stop: true) }
    }

    var providerId: String { "kirinki" }
    var providerDisplayName: String { Self.pluginName }
    // Without the model, the app must not pick Kirinki as a stand-in and start a download mid-dictation.
    // An installed model that is not loaded counts: `transcribe` loads it.
    var isConfigured: Bool { session?.engine.installed == true }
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
        Task {
            try? await Self.load(session)
        }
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

    private static func load(_ session: Session) async throws {
        session.preparing.withLock { $0 += 1 }
        defer {
            session.preparing.withLock { $0 -= 1 }
            session.host.notifyCapabilitiesChanged()
        }
        session.loadFailure.withLock { $0 = nil }
        do {
            try await session.engine.prepare()
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                let message = (error as? CocoaError)?.code == .fileWriteOutOfSpace
                    ? kirinkiString("Free up disk space and try again.") : error.localizedDescription
                session.loadFailure.withLock { $0 = message }
            }
            throw error
        }
    }

    @objc func triggerAutoUnload() {
        guard let session else { return }
        Task {
            await session.engine.unload()
            session.host.notifyCapabilitiesChanged()
        }
    }

    func deleteDownloadedModel(_ modelId: String) async throws {
        guard modelId == Self.modelID, let session else { return }
        try await session.engine.remove()
        session.host.notifyCapabilitiesChanged()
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
                            try await session.engine.remove()
                            session.loadFailure.withLock { $0 = nil }
                            session.host.notifyCapabilitiesChanged()
                        } catch { removalError = error.localizedDescription }
                    }
                }
            } else {
                Button(kirinkiString("Download")) {
                    Task { try? await KirinkiGlobalPlugin.load(session) }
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
