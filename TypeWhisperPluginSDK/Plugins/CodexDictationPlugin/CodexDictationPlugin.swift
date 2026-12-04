import Foundation
import os
import SwiftUI
import TypeWhisperPluginSDK

@objc(CodexDictationPlugin)
final class CodexDictationPlugin: NSObject, TranscriptPreviewFallbackPolicyProviding, @unchecked Sendable {
    static let pluginId = "com.kazim.typewhisper.codex-dictation"
    static let pluginName = "Codex Dictation"
    private static let modelID = "codex-dictation"
    private static let consentKey = "allowChatGPTAudioUploads"
    private let lock = NSLock()
    private var activeHost: (any HostServices)?
    private var host: (any HostServices)? { lock.withLock { activeHost } }

    required override init() { super.init() }
    func activate(host: any HostServices) {
        lock.withLock { activeHost = host }
        DictationDiagnostics.lifecycle.notice("plugin_activated version=\(DictationDiagnostics.version, privacy: .public) upload_allowed=\(self.uploadAllowed, privacy: .public)")
    }

    func deactivate() {
        lock.withLock { activeHost = nil }
        DictationDiagnostics.lifecycle.notice("plugin_deactivated")
    }

    var providerId: String { Self.modelID }
    var providerDisplayName: String { Self.pluginName }
    var isConfigured: Bool { uploadAllowed && loginFound }
    var supportsTranslation: Bool { false }
    var supportsStreaming: Bool { false }
    var allowsTranscriptPreviewFallback: Bool { false }
    var transcriptionModels: [PluginModelInfo] {
        [PluginModelInfo(id: Self.modelID, displayName: "Codex Dictation (Auto language)", downloaded: true, loaded: true)]
    }
    var selectedModelId: String? { Self.modelID }
    func selectModel(_ modelId: String) {} // Only one service; Codex does not send a model ID.

    fileprivate var uploadAllowed: Bool { host?.userDefault(forKey: Self.consentKey) as? Bool ?? false }
    fileprivate var loginFound: Bool { (try? CodexCredentials.load()) != nil }

    fileprivate func setUploadAllowed(_ allowed: Bool) {
        guard let host else { return }
        guard allowed != uploadAllowed else { return }
        host.setUserDefault(allowed, forKey: Self.consentKey)
        DictationDiagnostics.lifecycle.notice("upload_consent_changed allowed=\(allowed, privacy: .public)")
        host.notifyCapabilitiesChanged()
    }

    fileprivate func checkLocalSignIn() -> Bool {
        let found = loginFound
        DictationDiagnostics.lifecycle.notice("local_sign_in_checked found=\(found, privacy: .public)")
        host?.notifyCapabilitiesChanged()
        return found
    }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        let attempt = UUID().uuidString
        let logger = DictationDiagnostics.transcription
        let start = ContinuousClock.now
        logger.notice("transcription_start attempt=\(attempt, privacy: .public) audio_bytes=\(audio.wavData.count, privacy: .public)")
        do {
            guard uploadAllowed else { throw CodexDictationError.consentRequired }
            guard !translate else { throw CodexDictationError.translationUnavailable }
            try PluginHTTPClient.ensureNetworkAccessIsAllowed()
            try Task.checkCancellation()
            let credentials = try CodexCredentials.load()
            let text = try await CodexDictationClient().transcribe(wav: audio.wavData, credentials: credentials, attempt: attempt)
            let elapsed = DictationDiagnostics.elapsedMilliseconds(since: start)
            logger.notice("transcription_finished attempt=\(attempt, privacy: .public) elapsed_ms=\(elapsed, privacy: .public) has_text=\(!text.isEmpty, privacy: .public)")
            return PluginTranscriptionResult(text: text, detectedLanguage: nil)
        } catch {
            let reason = DictationDiagnostics.describeFailure(error)
            let elapsed = DictationDiagnostics.elapsedMilliseconds(since: start)
            if reason == "cancelled" {
                logger.notice("transcription_cancelled attempt=\(attempt, privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
            } else {
                logger.warning("transcription_failed attempt=\(attempt, privacy: .public) reason=\(reason, privacy: .public) elapsed_ms=\(elapsed, privacy: .public)")
            }
            throw error
        }
    }

    @MainActor var settingsView: AnyView? { AnyView(CodexDictationSettings(plugin: self)) }
}

private struct CodexDictationSettings: View {
    let plugin: CodexDictationPlugin
    @State private var allowed = false
    @State private var signedIn = false
    @State private var lastSignInCheck: Date?

    var body: some View {
        Form {
            Section("ChatGPT audio uploads") {
                Toggle("Allow TypeWhisper to send audio to ChatGPT", isOn: $allowed)
                    .onChange(of: allowed) { _, newValue in plugin.setUploadAllowed(newValue) }
                Text("Audio leaves your Mac. Transcription starts after you stop recording. ChatGPT detects the spoken language; TypeWhisper’s language setting is not sent.")
                    .foregroundStyle(.secondary)
            }
            Section("Codex sign-in") {
                LabeledContent("Local sign-in", value: signedIn ? "Found" : "Not found")
                Button("Check Sign-in", action: checkSignIn)
                if let lastSignInCheck {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(
                            signedIn ? "Codex sign-in found on this Mac." : "No usable Codex sign-in found. Run codex login with a ChatGPT account, then check again.",
                            systemImage: signedIn ? "checkmark.circle" : "exclamationmark.circle"
                        )
                        Text("Last checked: \(lastSignInCheck, format: .dateTime.hour().minute().second())")
                            .foregroundStyle(.secondary)
                    }
                }
                Text("This check reads your local Codex sign-in file only. It doesn’t verify account access or send audio.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Text("Experimental: uses the same dictation endpoint as Codex, but it is not a supported third-party API.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 380)
        .onAppear {
            allowed = plugin.uploadAllowed
            signedIn = plugin.loginFound
        }
    }

    private func checkSignIn() {
        lastSignInCheck = .now
        signedIn = plugin.checkLocalSignIn()
    }
}
