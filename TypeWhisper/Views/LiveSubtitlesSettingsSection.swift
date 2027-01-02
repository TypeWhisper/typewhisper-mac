import SwiftUI
import TypeWhisperPluginSDK

/// Live Subtitles settings on the Recorder page.
struct LiveSubtitlesSettingsSection: View {
    @ObservedObject var service: LiveSubtitlesService
    @ObservedObject private var pluginManager = PluginManager.shared
    @ObservedObject private var modelManager = ServiceContainer.shared.modelManagerService

    private var engines: [TranscriptionEnginePlugin] { pluginManager.transcriptionEngines }

    private var resolvedEngine: TranscriptionEnginePlugin? {
        let id = service.engineChoice ?? modelManager.defaultEngine?.providerId
        return engines.first { $0.providerId == id }
    }

    private var spokenLanguageOptions: [(code: String, name: String)] {
        let codes = resolvedEngine?.supportedLanguages ?? []
        guard !codes.isEmpty else { return SettingsViewModel.shared.availableLanguages }
        return localizedAppLanguageOptions(for: codes)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { (code: $0.code, name: $0.name) }
    }

    private var targetLanguageOptions: [(code: String, name: String)] {
        localizedAppLanguageOptions(for: Self.translationTargets)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map { (code: $0.code, name: $0.name) }
    }

    /// Languages Apple Translation offers.
    static let translationTargets = [
        "ar", "de", "en", "es", "fr", "hi", "id", "it", "ja", "ko", "nl", "pl", "pt", "ru", "th", "tr", "uk", "vi", "zh"
    ]

    var body: some View {
        Section(String(localized: "liveSubtitles.section")) {
            HStack {
                Button {
                    service.toggle()
                } label: {
                    Label(
                        service.isActive
                            ? String(localized: "liveSubtitles.button.stop")
                            : String(localized: "liveSubtitles.button.start"),
                        systemImage: service.isActive ? "stop.fill" : "captions.bubble"
                    )
                }
                if service.state == .listening {
                    Label(String(localized: "liveSubtitles.status.listening"), systemImage: "waveform")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if case .failed(let message) = service.state {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if service.isActive, let failure = service.lineFailure {
                VStack(alignment: .leading, spacing: 2) {
                    Label(String(localized: "liveSubtitles.status.lineFailed"), systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                    Text(failure)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if service.isActive, let refusal = service.translationRefusal {
                ManagedByOrganizationLabel(text: refusal)
            }

            Text(String(localized: "liveSubtitles.description"))
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(String(localized: "liveSubtitles.startWithRecorder"), isOn: $service.startsWithRecorder)

            Picker(String(localized: "liveSubtitles.targetLanguage"), selection: $service.targetLanguageSetting) {
                Text(String(localized: "liveSubtitles.targetLanguage.system")).tag(nil as String?)
                Text(String(localized: "liveSubtitles.targetLanguage.none")).tag(LiveSubtitleLanguages.noTranslation as String?)
                Divider()
                ForEach(targetLanguageOptions, id: \.code) { option in
                    Text(option.name).tag(option.code as String?)
                }
            }

            Picker(String(localized: "liveSubtitles.spokenLanguage"), selection: $service.spokenLanguage) {
                Text(String(localized: "liveSubtitles.spokenLanguage.auto")).tag(nil as String?)
                Divider()
                ForEach(spokenLanguageOptions, id: \.code) { option in
                    Text(option.name).tag(option.code as String?)
                }
            }
            .disabled(service.isActive)

            Picker(String(localized: "Engine"), selection: $service.engineChoice) {
                Text(DefaultEngineChoice.title(engineName: modelManager.defaultEngine?.providerDisplayName))
                    .tag(nil as String?)
                Divider()
                ForEach(engines, id: \.providerId) { engine in
                    EngineNameLabel(engine: engine, note: nil)
                        .tag(engine.providerId as String?)
                }
            }
            .disabled(service.isActive)

            if let engine = resolvedEngine,
               !modelManager.supportsLiveTranscriptionSession(engineOverrideId: engine.providerId) {
                Label(String(localized: "liveSubtitles.engineWithoutStreamingHint"), systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker(String(localized: "liveSubtitles.textSize"), selection: $service.textSize) {
                ForEach(LiveSubtitlesTextSize.allCases, id: \.self) { size in
                    Text(size.title).tag(size)
                }
            }
            Toggle(String(localized: "liveSubtitles.highContrast"), isOn: $service.highContrast)
            Toggle(String(localized: "liveSubtitles.showOriginal"), isOn: $service.showsOriginal)
        }
    }
}
