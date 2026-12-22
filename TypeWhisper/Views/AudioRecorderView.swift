import SwiftUI
import TypeWhisperPluginSDK

struct AudioRecorderView: View {
    @ObservedObject var viewModel: AudioRecorderViewModel
    @ObservedObject private var pluginManager = PluginManager.shared
    @ObservedObject private var modelManager = ServiceContainer.shared.modelManagerService
    @ObservedObject private var settingsNavigation = SettingsNavigationCoordinator.shared

    private var isEditingLocked: Bool {
        viewModel.state != .idle
    }

    private func transcriptionAuthNotice(for engines: [TranscriptionEnginePlugin]) -> String? {
        engines
            .map { modelManager.transcriptionAuthStatus(for: $0) }
            .first { !$0.isAvailable }?
            .unavailableReason
    }

    @ViewBuilder
    private func enginePickerLabel(for engine: TranscriptionEnginePlugin) -> some View {
        let authStatus = modelManager.transcriptionAuthStatus(for: engine)
        EngineNameLabel(
            engine: engine,
            note: !authStatus.isAvailable
                ? String(localized: "unavailable")
                : (!engine.isConfigured ? String(localized: "not ready") : nil)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(String(localized: "settings.tab.recorder"))
            Divider()

            if settingsNavigation.recorderPart == .meetings {
                SettingsPremiumPart(
                    backTitle: String(localized: "settings.tab.recorder"),
                    onBack: { settingsNavigation.recorderPart = .recorder }
                ) {
                    PremiumCalendarMeetingSettingsWindow(
                        licenseService: .shared,
                        premiumAccount: ServiceContainer.shared.premiumAccountService,
                        controllerFactory: { ServiceContainer.shared.calendarMeetingAutomationController },
                        onManageAccess: { PremiumSettingsWindowManager.shared.present(.access) }
                    )
                }
            } else {
            PremiumActiveFeatureOverview.link(to: .calendarMeeting)
                .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
                .padding(.top, SettingsLayoutMetrics.pagePadding)

            Form {
            // Recording Controls
            Section {
                VStack(spacing: SettingsLayoutMetrics.sectionSpacing) {
                    // Duration display
                    Text(viewModel.formattedDuration(viewModel.duration))
                        .font(.system(size: 48, weight: .light, design: .monospaced))
                        .foregroundStyle(viewModel.state == .recording ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(localizedAppText(
                            "Recording time",
                            de: "Aufnahmezeit",
                            ja: "録音時間",
                            zh: "录音时长"
                        ))
                        .accessibilityValue(recorderSpokenDuration(viewModel.duration))
                        .accessibilityAddTraits(.updatesFrequently)

                    // Record/Stop button
                    Button {
                        viewModel.toggleRecording()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: viewModel.state == .recording ? "stop.fill" : "record.circle")
                                .font(.title2)
                                .accessibilityHidden(true)
                            Text(recordButtonTitle)
                        }
                        .frame(minWidth: 200)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(viewModel.state == .recording ? .red : .accentColor)
                    .controlSize(.large)
                    .disabled(!viewModel.canToggleRecording)
                    .accessibilityLabel(recordButtonTitle)
                    .accessibilityValue(recorderStateDescription)

                    if viewModel.isHistoryRetranscribing {
                        Label(String(localized: "history.retranscribe.busy"), systemImage: "hourglass")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    // Level meters
                    if viewModel.state == .recording {
                        RecorderLevelMeters(
                            levels: viewModel.inputLevels,
                            micEnabled: viewModel.micEnabled,
                            systemAudioEnabled: viewModel.systemAudioEnabled
                        )
                        .padding(.top, 4)
                    }
                }
                .padding(.vertical, 8)

                if let error = viewModel.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .font(.callout)
                        .accessibilityElement(children: .ignore)
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityLabel(String(localized: "Error: \(error)"))
                }

                if let warning = viewModel.systemAudioWarningMessage {
                    warningLabel(warning, systemImage: "speaker.slash")
                }

                if let warning = viewModel.microphoneWarningMessage {
                    warningLabel(warning, systemImage: "mic.slash")
                }
            }

            // Transcribing indicator after stop
            if viewModel.state == .finalizing {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(String(localized: "recorder.transcribing"))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityLabel(String(localized: "recorder.transcribing"))
                }
            }

            // Transcripts of stopped recordings, made one at a time in the background
            if !viewModel.pendingTranscriptions.isEmpty {
                Section(String(localized: "recorder.transcriptionQueue")) {
                    ForEach(viewModel.pendingTranscriptions) { pending in
                        PendingTranscriptionRow(pending: pending)
                    }
                    if viewModel.isLivePreviewWaiting {
                        Text(String(localized: "recorder.livePreviewWaitsForQueue"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Audio Sources
            Section(String(localized: "recorder.sources")) {
                Toggle(String(localized: "recorder.mic"), isOn: $viewModel.micEnabled)
                    .disabled(isEditingLocked)

                Toggle(String(localized: "recorder.systemAudio"), isOn: $viewModel.systemAudioEnabled)
                    .disabled(isEditingLocked)

                if viewModel.systemAudioEnabled {
                    Label(
                        String(localized: "recorder.systemAudioPermission"),
                        systemImage: "info.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Picker(String(localized: "recorder.format"), selection: $viewModel.outputFormat) {
                    Text(String(localized: "WAV")).tag(AudioRecorderService.OutputFormat.wav)
                    Text(String(localized: "M4A")).tag(AudioRecorderService.OutputFormat.m4a)
                }
                .disabled(isEditingLocked)

                if viewModel.micEnabled && viewModel.systemAudioEnabled {
                    Picker(String(localized: "recorder.trackMode"), selection: $viewModel.trackMode) {
                        ForEach(AudioRecorderService.TrackMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .disabled(isEditingLocked)
                }

                Picker(String(localized: "Echo Handling"), selection: $viewModel.micDuckingMode) {
                    ForEach(AudioRecorderService.MicDuckingMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .disabled(
                    isEditingLocked
                    || !viewModel.micEnabled
                    || !viewModel.systemAudioEnabled
                    || viewModel.trackMode == .separate
                )

                Text(String(localized: "Affects only TypeWhisper recordings and transcriptions, not your live meeting microphone."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Transcription Settings
            Section(String(localized: "recorder.transcription")) {
                Toggle(String(localized: "recorder.createTranscriptAfterRecording"), isOn: $viewModel.transcriptionEnabled)
                    .disabled(isEditingLocked)

                Text(String(localized: "recorder.createTranscriptAfterRecording.description"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 4) {
                    recorderSummaryRow(
                        title: String(localized: "recorder.effectiveEngine"),
                        value: viewModel.activeEngineName ?? String(localized: "recorder.noEngineSelected")
                    )
                    recorderSummaryRow(
                        title: String(localized: "recorder.effectiveModel"),
                        value: viewModel.activeModelName ?? String(localized: "watchFolder.model.default")
                    )
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                let engines = pluginManager.transcriptionEngines
                Picker(String(localized: "Engine"), selection: $viewModel.engineChoice) {
                    Text(DefaultEngineChoice.title(engineName: modelManager.defaultEngine?.providerDisplayName))
                        .tag(nil as String?)
                    Divider()
                    ForEach(engines, id: \.providerId) { engine in
                        enginePickerLabel(for: engine)
                            .tag(engine.providerId as String?)
                            .disabled(!viewModel.canUseForTranscription(engine))
                    }
                }
                .disabled(isEditingLocked || !viewModel.transcriptionEnabled)

                if viewModel.engineChoice == nil {
                    DefaultEngineSettingsLink()
                        .disabled(isEditingLocked || !viewModel.transcriptionEnabled)
                }

                if let notice = transcriptionAuthNotice(for: engines) {
                    Label(notice, systemImage: "key")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let engine = viewModel.resolvedEngine,
                   viewModel.canUseForTranscription(engine) {
                    let models = engine.transcriptionModels
                    if models.count > 1 {
                        Picker(String(localized: "Model"), selection: $viewModel.modelChoice) {
                            Text(String(localized: "watchFolder.model.default")).tag(nil as String?)
                            Divider()
                            ForEach(models, id: \.id) { model in
                                Text(model.displayName).tag(model.id as String?)
                            }
                        }
                        .disabled(isEditingLocked || !viewModel.transcriptionEnabled)
                    }
                }

                let languageOptions: [(code: String, name: String)] = {
                    let supportedLanguages = viewModel.selectedEngineSupportedLanguages
                    guard !supportedLanguages.isEmpty else {
                        return SettingsViewModel.shared.availableLanguages
                    }
                    return localizedAppLanguageOptions(for: supportedLanguages)
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                        .map { (code: $0.code, name: $0.name) }
                }()

                LanguageSelectionEditor(
                    selection: $viewModel.languageSelection,
                    availableLanguages: languageOptions,
                    hintBehavior: LanguageSelectionHintBehavior(engine: viewModel.resolvedEngine),
                    autoDetectionBehavior: LanguageAutoDetectionBehavior(engine: viewModel.resolvedEngine)
                )
                .disabled(isEditingLocked || !viewModel.transcriptionEnabled)

                if viewModel.supportsTranslation {
                    TranscriptionTaskPicker(
                        task: $viewModel.selectedTask,
                        translationTarget: $viewModel.translationTarget,
                        translationTargets: viewModel.translationTargets
                    )
                    .disabled(isEditingLocked || !viewModel.transcriptionEnabled)
                }

                if !viewModel.transcriptionEnabled {
                    Label(String(localized: "recorder.transcriptionSettingsDisabledHint"), systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                SpeakerDetectionToggle(
                    isOn: $viewModel.detectSpeakers,
                    isDisabled: isEditingLocked || !viewModel.transcriptionEnabled
                )

                Toggle(String(localized: "recorder.showLiveTranscriptWhileRecording"), isOn: $viewModel.livePreviewEnabled)
                    .disabled(isEditingLocked || !viewModel.transcriptionEnabled)

                if viewModel.livePreviewEnabled {
                    if let engine = viewModel.resolvedEngine,
                       !modelManager.supportsLiveTranscriptionSession(
                           engineOverrideId: engine.providerId,
                           cloudModelOverride: viewModel.availableSelectedModel
                       ) {
                        Label(
                            String(localized: "recorder.livePreviewLightweightHint"),
                            systemImage: "info.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    if isLiveTranscriptPluginActive {
                        Label(
                            String(localized: "recorder.liveTranscriptActive"),
                            systemImage: "text.quote"
                        )
                        .font(.caption)
                        .foregroundStyle(.green)
                    } else {
                        Label(
                            String(localized: "recorder.liveTranscriptHint"),
                            systemImage: "info.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .onAppear {
                modelManager.restoreProviderSelection()
                viewModel.reconcileSelectionWithAvailablePlugins()
            }

            if let liveSubtitles = LiveSubtitlesService.shared {
                LiveSubtitlesSettingsSection(service: liveSubtitles)
            }

            RecorderFolderSettingsSection(
                store: ServiceContainer.shared.recorderFolderStore,
                isLocked: isEditingLocked || viewModel.retranscribingRecordingURL != nil
                    || !viewModel.cloudTranscriptions.isEmpty,
                watchFolderPath: { ServiceContainer.shared.watchFolderViewModel.watchFolderPath },
                onFoldersChanged: { viewModel.loadRecordings() }
            )

            // Recordings list
            Section {
                if viewModel.recordings.isEmpty {
                    Text(String(localized: "recorder.noRecordings"))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 20)
                } else {
                    ForEach(viewModel.recordings) { item in
                        RecordingRow(item: item, viewModel: viewModel)
                    }
                }
            } header: {
                HStack {
                    Text(String(localized: "recorder.recordings"))
                    Spacer()
                    if !viewModel.recordings.isEmpty {
                        Button {
                            viewModel.openRecordingsFolder()
                        } label: {
                            Label(String(localized: "recorder.revealInFinder"), systemImage: "folder")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            }
            .formStyle(.grouped)
            .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
            .padding(.bottom, SettingsLayoutMetrics.pagePadding)
            }
        }
        .frame(minWidth: 500, minHeight: 400)
        // Coming back to the page later starts on the page itself.
        .onDisappear { settingsNavigation.recorderPart = .recorder }
        .onAppear {
            viewModel.loadRecordingsIfNeeded()
        }
    }

    private var recordButtonTitle: String {
        viewModel.state == .recording
            ? String(localized: "recorder.stopRecording")
            : String(localized: "recorder.startRecording")
    }

    /// Spoken state of the recorder, so VoiceOver does not depend on the button tint.
    private var recorderStateDescription: String {
        switch viewModel.state {
        case .idle:
            localizedAppText("Stopped", de: "Gestoppt", ja: "停止中", zh: "已停止")
        case .recording:
            localizedAppText("Recording", de: "Aufnahme läuft", ja: "録音中", zh: "正在录音")
        case .finalizing:
            String(localized: "recorder.transcribing")
        }
    }

    private var isLiveTranscriptPluginActive: Bool {
        pluginManager.loadedPlugins.contains { $0.manifest.id == "com.typewhisper.livetranscript" && $0.isEnabled }
    }

    private func warningLabel(_ warning: String, systemImage: String) -> some View {
        Label(warning, systemImage: systemImage)
            .foregroundStyle(.orange)
            .font(.callout)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isStaticText)
            .accessibilityLabel(localizedAppText(
                "Warning: \(warning)",
                de: "Warnung: \(warning)",
                ja: "警告: \(warning)",
                zh: "警告：\(warning)",
                es: "Advertencia: \(warning)",
                ru: "Предупреждение: \(warning)"
            ))
    }

    private func recorderSummaryRow(title: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Level Meter Row

/// The level meters observe only the input levels, so level updates re-render them
/// instead of the whole Recorder page.
private struct RecorderLevelMeters: View {
    @ObservedObject var levels: RecorderInputLevels
    let micEnabled: Bool
    let systemAudioEnabled: Bool

    var body: some View {
        VStack(spacing: 8) {
            if micEnabled {
                LevelMeterRow(
                    label: String(localized: "recorder.mic"),
                    icon: "mic.fill",
                    level: levels.mic
                )
            }
            if systemAudioEnabled {
                LevelMeterRow(
                    label: String(localized: "recorder.systemAudio"),
                    icon: "speaker.wave.2.fill",
                    level: levels.system
                )
            }
        }
    }
}

private struct LevelMeterRow: View {
    let label: String
    let icon: String
    let level: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let maxRms: Float = 0.8

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .font(.caption)
                .frame(width: 16)
                .accessibilityHidden(true)

            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .leading)

            GeometryReader { geo in
                let levelWidth = max(0, geo.size.width * CGFloat(normalizedLevel))

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(.quaternary)

                    RoundedRectangle(cornerRadius: 3)
                        .fill(levelColor(level).gradient)
                        .frame(width: levelWidth)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: level)
                }
            }
            .frame(height: 6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(localizedAppText(
            "\(label) input level",
            de: "Eingangspegel \(label)",
            ja: "\(label)の入力レベル",
            zh: "\(label)输入电平",
            es: "Nivel de entrada de \(label)",
            ru: "Уровень входного сигнала: \(label)"
        ))
        .accessibilityValue(accessibilityLevelValue)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var normalizedLevel: Float {
        min(max(level, 0), Self.maxRms) / Self.maxRms
    }

    /// Mirrors the meter colors (green, yellow, red) as words plus a percentage.
    private var accessibilityLevelValue: String {
        let band: String
        if level > 0.7 {
            band = localizedAppText("High", de: "Hoch", ja: "高", zh: "高")
        } else if level > 0.4 {
            band = localizedAppText("Medium", de: "Mittel", ja: "中", zh: "中")
        } else {
            band = localizedAppText("Low", de: "Niedrig", ja: "低", zh: "低")
        }
        let percent = Double(normalizedLevel).formatted(
            .percent.precision(.fractionLength(0)).locale(Locale(identifier: preferredAppLanguageCode()))
        )
        return "\(band), \(percent)"
    }

    private func levelColor(_ level: Float) -> Color {
        if level > 0.7 {
            return .red
        } else if level > 0.4 {
            return .yellow
        }
        return .green
    }
}

// MARK: - Pending Transcription Row

private struct PendingTranscriptionRow: View {
    let pending: AudioRecorderViewModel.PendingTranscription

    var body: some View {
        HStack(spacing: 8) {
            Group {
                switch pending.status {
                case .transcribing, .downloading:
                    ProgressView()
                        .controlSize(.small)
                case .waiting:
                    Image(systemName: "clock")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 18)
            .accessibilityHidden(true)

            Text(pending.fileName)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer()

            Text(recorderTranscriptionStatusTitle(pending.status, hasTranscript: false))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The status shown for a recording whose transcript is not saved yet.
private func recorderTranscriptionStatusTitle(
    _ status: AudioRecorderViewModel.PendingTranscription.Status,
    hasTranscript: Bool
) -> String {
    switch status {
    case .transcribing:
        hasTranscript ? String(localized: "recorder.retranscribing") : String(localized: "recorder.transcribing")
    case .waiting:
        String(localized: "recorder.transcriptionWaiting")
    case .downloading:
        localizedAppText(
            "Downloading from iCloud…",
            de: "Wird aus iCloud geladen…",
            ja: "iCloudからダウンロード中…",
            zh: "正在从 iCloud 下载…",
            es: "Descargando de iCloud…",
            ru: "Загрузка из iCloud…"
        )
    }
}

// MARK: - Recording Row

private struct RecordingRow: View {
    let item: AudioRecorderViewModel.RecordingItem
    @ObservedObject var viewModel: AudioRecorderViewModel
    @State private var showTranscript = false
    @State private var showRetranscriptionConfirmation = false
    @State private var showDeletionConfirmation = false
    @State private var showsMeetingPicker = false

    private var cancelTranscriptionTitle: String {
        localizedAppText(
            "Cancel transcription",
            de: "Transkription abbrechen",
            ja: "文字起こしをキャンセル",
            zh: "取消转录",
            es: "Cancelar la transcripción",
            ru: "Отменить расшифровку"
        )
    }

    /// The transcript is being made, or waits in the queue.
    private var transcriptionStatus: AudioRecorderViewModel.PendingTranscription.Status? {
        viewModel.transcriptionStatus(for: item)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.fileName)
                        .font(.body)
                        .lineLimit(1)

                    HStack(spacing: 12) {
                        Label(formattedDate(item.startedAt), systemImage: "calendar")
                        if item.isDurationKnown {
                            Label(viewModel.formattedDuration(item.duration), systemImage: "clock")
                                .accessibilityLabel(localizedAppText(
                                    "Duration \(recorderSpokenDuration(item.duration))",
                                    de: "Dauer \(recorderSpokenDuration(item.duration))",
                                    ja: "長さ \(recorderSpokenDuration(item.duration))",
                                    zh: "时长 \(recorderSpokenDuration(item.duration))",
                                    es: "Duración \(recorderSpokenDuration(item.duration))",
                                    ru: "Длительность: \(recorderSpokenDuration(item.duration))"
                                ))
                        } else {
                            // The length is read from the audio, which iCloud Drive keeps in the cloud.
                            Label(
                                localizedAppText(
                                    "In iCloud",
                                    de: "In iCloud",
                                    ja: "iCloud内",
                                    zh: "在 iCloud 中",
                                    es: "En iCloud",
                                    ru: "В iCloud"
                                ),
                                systemImage: "icloud"
                            )
                            .help(localizedAppText(
                                "The audio is in iCloud Drive and downloads when you transcribe the recording.",
                                de: "Die Audiodatei liegt in iCloud Drive und wird geladen, wenn du die Aufnahme transkribierst.",
                                ja: "音声はiCloud Driveにあり、録音を文字起こしするときにダウンロードされます。",
                                zh: "音频位于 iCloud 云盘中，转录录音时会下载。",
                                es: "El audio está en iCloud Drive y se descarga al transcribir la grabación.",
                                ru: "Аудио находится в iCloud Drive и загрузится, когда вы расшифруете запись."
                            ))
                        }
                        Label(viewModel.formattedFileSize(item.fileSize), systemImage: "doc")
                        if item.transcript != nil {
                            Label(String(localized: "recorder.hasTranscript"), systemImage: "text.quote")
                        }
                        if item.transcriptionFailure != nil {
                            Label(String(localized: "recorder.transcriptionFailed"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let meeting = item.calendarEvent {
                        Label(recordingMeetingTitle(meeting), systemImage: "person.2")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .accessibilityLabel(recordingMeetingSpokenTitle(meeting))
                    }
                }
                .accessibilityElement(children: .combine)

                Spacer()

                HStack(spacing: 4) {
                    if let transcript = item.transcript {
                        Button {
                            showTranscript.toggle()
                        } label: {
                            Image(systemName: showTranscript ? "text.quote" : "text.quote")
                                .foregroundStyle(showTranscript ? .accent : .secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(String(localized: "recorder.showTranscript"))
                        .accessibilityLabel(showTranscript
                            ? localizedAppText(
                                "Hide transcript of \(item.fileName)",
                                de: "Transkript von \(item.fileName) ausblenden",
                                ja: "\(item.fileName)の文字起こしを非表示",
                                zh: "隐藏\(item.fileName)的转录",
                                es: "Ocultar la transcripción de \(item.fileName)",
                                ru: "Скрыть расшифровку «\(item.fileName)»"
                            )
                            : localizedAppText(
                                "Show transcript of \(item.fileName)",
                                de: "Transkript von \(item.fileName) anzeigen",
                                ja: "\(item.fileName)の文字起こしを表示",
                                zh: "显示\(item.fileName)的转录",
                                es: "Mostrar la transcripción de \(item.fileName)",
                                ru: "Показать расшифровку «\(item.fileName)»"
                            ))

                        Button {
                            viewModel.copyTranscript(transcript)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help(String(localized: "recorder.copyTranscript"))
                        .accessibilityLabel(localizedAppText(
                            "Copy transcript of \(item.fileName)",
                            de: "Transkript von \(item.fileName) kopieren",
                            ja: "\(item.fileName)の文字起こしをコピー",
                            zh: "复制\(item.fileName)的转录",
                            es: "Copiar la transcripción de \(item.fileName)",
                            ru: "Скопировать расшифровку «\(item.fileName)»"
                        ))
                        .accessibilityIdentifier("recorder.recording.copyTranscript")
                    }

                    if let transcriptionStatus {
                        let statusTitle = recorderTranscriptionStatusTitle(
                            transcriptionStatus,
                            hasTranscript: item.transcript != nil
                        )
                        HStack(spacing: 5) {
                            if transcriptionStatus == .waiting {
                                Image(systemName: "clock")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            if item.transcript == nil {
                                Text(statusTitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .help(statusTitle)
                        .accessibilityElement(children: .ignore)
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityLabel(statusTitle)

                        if viewModel.isCloudTranscription(item) {
                            Button {
                                viewModel.cancelCloudTranscription(of: item)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help(cancelTranscriptionTitle)
                            .accessibilityLabel(localizedAppText(
                                "Cancel transcription of \(item.fileName)",
                                de: "Transkription von \(item.fileName) abbrechen",
                                ja: "\(item.fileName)の文字起こしをキャンセル",
                                zh: "取消转录\(item.fileName)",
                                es: "Cancelar la transcripción de \(item.fileName)",
                                ru: "Отменить расшифровку «\(item.fileName)»"
                            ))
                            .accessibilityIdentifier("recorder.recording.cancelTranscription")
                        }
                    } else if item.transcript == nil {
                        Button {
                            requestTranscription()
                        } label: {
                            Label(transcriptionActionTitle, systemImage: "text.viewfinder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .help(transcriptionActionTitle)
                        .disabled(!viewModel.canTranscribeRecording(item))
                        .accessibilityIdentifier("recorder.recording.transcribe")
                    } else {
                        Button {
                            requestTranscription()
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.borderless)
                        .help(transcriptionActionTitle)
                        .disabled(!viewModel.canTranscribeRecording(item))
                        .accessibilityLabel(localizedAppText(
                            "Re-transcribe \(item.fileName)",
                            de: "\(item.fileName) erneut transkribieren",
                            ja: "\(item.fileName)を再文字起こし",
                            zh: "重新转录\(item.fileName)",
                            es: "Volver a transcribir \(item.fileName)",
                            ru: "Повторно расшифровать «\(item.fileName)»"
                        ))
                    }

                    if offersMeetingChoice {
                        Button {
                            showsMeetingPicker = true
                        } label: {
                            Image(systemName: item.calendarEvent == nil ? "calendar.badge.plus" : "calendar.badge.checkmark")
                        }
                        .buttonStyle(.borderless)
                        .help(meetingActionTitle)
                        .disabled(!viewModel.canChangeMeeting(of: item))
                        .accessibilityLabel(item.calendarEvent == nil
                            ? localizedAppText(
                                "Choose meeting of \(item.fileName)",
                                de: "Meeting von \(item.fileName) auswählen",
                                ja: "\(item.fileName)の会議を選択",
                                zh: "选择\(item.fileName)的会议",
                                es: "Elegir la reunión de \(item.fileName)",
                                ru: "Выбрать встречу для «\(item.fileName)»"
                            )
                            : localizedAppText(
                                "Change meeting of \(item.fileName)",
                                de: "Meeting von \(item.fileName) ändern",
                                ja: "\(item.fileName)の会議を変更",
                                zh: "更改\(item.fileName)的会议",
                                es: "Cambiar la reunión de \(item.fileName)",
                                ru: "Изменить встречу для «\(item.fileName)»"
                            ))
                        .popover(isPresented: $showsMeetingPicker, arrowEdge: .bottom) {
                            meetingPicker
                        }
                    }

                    Button {
                        viewModel.revealInFinder(item)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "recorder.revealInFinder"))
                    .disabled(viewModel.isRetranscribing(item))
                    .accessibilityLabel(localizedAppText(
                        "Show \(item.fileName) in Finder",
                        de: "\(item.fileName) im Finder anzeigen",
                        ja: "\(item.fileName)をFinderで表示",
                        zh: "在访达中显示\(item.fileName)",
                        es: "Mostrar \(item.fileName) en el Finder",
                        ru: "Показать «\(item.fileName)» в Finder"
                    ))

                    Button(role: .destructive) {
                        showDeletionConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "recorder.delete"))
                    // The recording keeps its files until its transcript is done.
                    .disabled(transcriptionStatus != nil)
                    .accessibilityLabel(localizedAppText(
                        "Delete \(item.fileName)",
                        de: "\(item.fileName) löschen",
                        ja: "\(item.fileName)を削除",
                        zh: "删除\(item.fileName)",
                        es: "Eliminar \(item.fileName)",
                        ru: "Удалить «\(item.fileName)»"
                    ))
                }
            }

            if !viewModel.isRetranscribing(item), !viewModel.isCloudTranscription(item),
               let failureSummary = viewModel.transcriptionFailureSummary(for: item) {
                Label(failureSummary, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .selectableTextAccessibilityLabel(String(localized: "Error: \(failureSummary)"))
            }

            // Expandable transcript
            if showTranscript, let transcript = item.transcript {
                VStack(alignment: .leading, spacing: 4) {
                    Text(transcript)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    Button {
                        viewModel.copyTranscript(transcript)
                    } label: {
                        Label(String(localized: "recorder.copyTranscript"), systemImage: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.top, 4)
                .padding(.leading, 4)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.fileName)
        .contextMenu {
            if let transcript = item.transcript {
                Button(String(localized: "recorder.copyTranscript")) {
                    viewModel.copyTranscript(transcript)
                }
                Divider()
            }
            if viewModel.isCloudTranscription(item) {
                Button(cancelTranscriptionTitle) {
                    viewModel.cancelCloudTranscription(of: item)
                }
            } else {
                Button(transcriptionActionTitle) {
                    requestTranscription()
                }
                .disabled(!viewModel.canTranscribeRecording(item))
            }
            Button(String(localized: "recorder.revealInFinder")) {
                viewModel.revealInFinder(item)
            }
            .disabled(viewModel.isRetranscribing(item))
            if offersMeetingChoice {
                Divider()
                Button(meetingActionTitle + "…") {
                    showsMeetingPicker = true
                }
                .disabled(!viewModel.canChangeMeeting(of: item))
                if item.calendarEvent != nil {
                    Button(recordingMeetingRemoveTitle) {
                        _ = viewModel.setMeeting(nil, for: item)
                    }
                    .disabled(!viewModel.canChangeMeeting(of: item))
                }
            }
            Divider()
            Button(String(localized: "recorder.delete"), role: .destructive) {
                showDeletionConfirmation = true
            }
            .disabled(transcriptionStatus != nil)
        }
        .confirmationDialog(
            String(localized: "recorder.retranscribeConfirmation.title"),
            isPresented: $showRetranscriptionConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "recorder.retranscribe"), role: .destructive) {
                viewModel.transcribeRecording(item)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(
                String(
                    format: String(localized: "recorder.retranscribeConfirmation.message"),
                    item.fileName
                )
            )
        }
        .confirmationDialog(
            String(format: String(localized: "recorder.deleteConfirmation.title"), item.fileName),
            isPresented: $showDeletionConfirmation,
            titleVisibility: .visible
        ) {
            Button(String(localized: "recorder.moveToTrash"), role: .destructive) {
                viewModel.deleteRecording(item)
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "recorder.deleteConfirmation.message"))
        }
    }

    /// Calendar recordings with Premium; a linked meeting can always be removed.
    private var offersMeetingChoice: Bool {
        item.calendarEvent != nil || ServiceContainer.shared.calendarMeetingAutomationController.hasPremiumAccess
    }

    private var meetingActionTitle: String {
        recordingMeetingActionTitle(hasMeeting: item.calendarEvent != nil)
    }

    private var meetingPicker: some View {
        RecordingMeetingPicker(
            item: item,
            choose: { viewModel.setMeeting($0, for: item) },
            // `dismiss` does not close a popover on macOS; its presenting state does.
            close: { showsMeetingPicker = false }
        )
    }

    private var transcriptionActionTitle: String {
        item.transcript == nil
            ? String(localized: "recorder.transcribe")
            : String(localized: "recorder.retranscribe")
    }

    private func requestTranscription() {
        if item.transcript == nil {
            viewModel.transcribeRecording(item)
        } else {
            showRetranscriptionConfirmation = true
        }
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// Spells out a duration ("1 minute, 5 seconds") for VoiceOver instead of "1:05".
private func recorderSpokenDuration(_ duration: TimeInterval) -> String {
    Duration.seconds(max(0, Int(duration))).formatted(
        .units(allowed: [.hours, .minutes, .seconds], width: .wide)
            .locale(Locale(identifier: preferredAppLanguageCode()))
    )
}

// MARK: - Meeting of a recording

func recordingMeetingTitle(_ meeting: CalendarMeetingTranscriptMetadata) -> String {
    let title = meeting.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty
        ? localizedAppText(
            "Untitled Event",
            de: "Termin ohne Titel",
            ja: "無題のイベント",
            zh: "无标题事件",
            es: "Evento sin título",
            ru: "Событие без названия"
        )
        : title
}

/// "Meeting: <title>", for VoiceOver.
func recordingMeetingSpokenTitle(_ meeting: CalendarMeetingTranscriptMetadata) -> String {
    let title = recordingMeetingTitle(meeting)
    return localizedAppText(
        "Meeting: \(title)",
        de: "Meeting: \(title)",
        ja: "会議: \(title)",
        zh: "会议：\(title)",
        es: "Reunión: \(title)",
        ru: "Встреча: \(title)"
    )
}

/// The button that opens the fields for a meeting entered by hand.
func recordingMeetingManualEntryTitle(isEdit: Bool) -> String {
    isEdit
        ? localizedAppText(
            "Edit Meeting…",
            de: "Meeting bearbeiten…",
            ja: "会議を編集…",
            zh: "编辑会议…",
            es: "Editar reunión…",
            ru: "Редактировать встречу…"
        )
        : localizedAppText(
            "Enter Meeting Manually…",
            de: "Meeting von Hand eintragen…",
            ja: "会議を手動で入力…",
            zh: "手动输入会议…",
            es: "Introducir reunión manualmente…",
            ru: "Указать встречу вручную…"
        )
}

private var recordingMeetingSaveFailedText: String {
    localizedAppText(
        "The meeting could not be saved. Try again.",
        de: "Das Meeting konnte nicht gespeichert werden. Versuche es noch einmal.",
        ja: "会議を保存できませんでした。もう一度お試しください。",
        zh: "无法保存会议。请重试。",
        es: "No se pudo guardar la reunión. Inténtalo de nuevo.",
        ru: "Не удалось сохранить встречу. Попробуйте ещё раз."
    )
}

var recordingMeetingRemoveTitle: String {
    localizedAppText(
        "Remove Meeting",
        de: "Meeting entfernen",
        ja: "会議を解除",
        zh: "移除会议",
        es: "Quitar reunión",
        ru: "Убрать встречу"
    )
}

/// "Choose Meeting" for a recording without a meeting, else "Change Meeting".
func recordingMeetingActionTitle(hasMeeting: Bool) -> String {
    hasMeeting
        ? localizedAppText(
            "Change Meeting",
            de: "Meeting ändern",
            ja: "会議を変更",
            zh: "更改会议",
            es: "Cambiar reunión",
            ru: "Изменить встречу"
        )
        : localizedAppText(
            "Choose Meeting",
            de: "Meeting auswählen",
            ja: "会議を選択",
            zh: "选择会议",
            es: "Elegir reunión",
            ru: "Выбрать встречу"
        )
}

/// Lists the calendar events of the recording's day to link it to, those during the
/// recording first, with the linked one checked, a way to enter a meeting that is in
/// no calendar by hand, and a way to remove the link.
struct RecordingMeetingPicker: View {
    let recording: DateInterval
    /// False for audio in iCloud Drive whose length nothing on this Mac records;
    /// `recording` then ends where it starts.
    let isLengthKnown: Bool
    let load: () async -> RecordingMeetingCandidates
    let requestAccess: () async -> Void
    let openCalendarSettings: () -> Void
    /// Links the recording to the event, or removes the link; `false` if that failed.
    let choose: (CalendarMeetingTranscriptMetadata?) -> Bool
    let close: () -> Void
    @State private var candidates: RecordingMeetingCandidates?
    /// The linked event, which follows a choice while the picker is still visible.
    @State private var current: CalendarMeetingTranscriptMetadata?

    init(
        current: CalendarMeetingTranscriptMetadata?,
        recording: DateInterval,
        isLengthKnown: Bool = true,
        load: @escaping () async -> RecordingMeetingCandidates,
        requestAccess: @escaping () async -> Void,
        openCalendarSettings: @escaping () -> Void,
        choose: @escaping (CalendarMeetingTranscriptMetadata?) -> Bool,
        close: @escaping () -> Void
    ) {
        self.recording = recording
        self.isLengthKnown = isLengthKnown
        self.load = load
        self.requestAccess = requestAccess
        self.openCalendarSettings = openCalendarSettings
        self.choose = choose
        self.close = close
        _current = State(initialValue: current)
    }

    @State private var entersMeeting = false
    /// The meeting being entered by hand. Not optional: the fields still read it while
    /// they disappear, and a binding to an unwrapped optional crashes then.
    @State private var manualDraft = ManualMeetingDraft()

    private struct ManualMeetingDraft {
        var title = ""
        var attendees = ""
        var couldNotSave = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(localizedAppText(
                "Meeting of This Recording",
                de: "Meeting dieser Aufnahme",
                ja: "この録音の会議",
                zh: "此录音的会议",
                es: "Reunión de esta grabación",
                ru: "Встреча этой записи"
            ))
            .font(.headline)

            if entersMeeting {
                manualForm
            } else {
                content

                if offersManualEntry {
                    Divider()
                    if manualMeetingTime == nil {
                        note(localizedAppText(
                            "The audio is in iCloud Drive, and its length is not known yet. To enter a meeting by hand, transcribe the recording first.",
                            de: "Die Audiodatei liegt in iCloud Drive, und ihre Länge ist noch nicht bekannt. Transkribiere die Aufnahme zuerst, um ein Meeting von Hand einzutragen.",
                            ja: "音声はiCloud Driveにあり、長さはまだわかりません。会議を手動で入力するには、先に録音を文字起こししてください。",
                            zh: "音频位于 iCloud 云盘中，时长尚不清楚。要手动输入会议，请先转录该录音。",
                            es: "El audio está en iCloud Drive y todavía no se conoce su duración. Para introducir una reunión manualmente, transcribe primero la grabación.",
                            ru: "Аудио находится в iCloud Drive, и его длительность пока неизвестна. Чтобы указать встречу вручную, сначала расшифруйте запись."
                        ))
                    } else {
                        RecordingMeetingActionButton(
                            title: recordingMeetingManualEntryTitle(isEdit: current?.isManual == true),
                            systemImage: "square.and.pencil"
                        ) {
                            manualDraft = ManualMeetingDraft(
                                title: current?.isManual == true ? current?.title ?? "" : "",
                                attendees: current?.isManual == true ? ManualMeetingAttendees.text(of: current?.attendees ?? []) : ""
                            )
                            entersMeeting = true
                        }
                    }
                }

                if current != nil {
                    Divider()
                    RecordingMeetingActionButton(
                        title: recordingMeetingRemoveTitle,
                        systemImage: "calendar.badge.minus",
                        role: .destructive
                    ) { select(nil) }
                }
            }
        }
        .padding(12)
        .frame(width: 320, alignment: .leading)
        .task { candidates = await load() }
    }

    /// A meeting can be entered by hand once the list is loaded, also without
    /// calendar access, but like choosing one it requires Premium, also to edit it.
    private var offersManualEntry: Bool {
        switch candidates {
        case nil, .needsPremium: false
        case .events, .needsCalendarAccess, .unavailable: true
        }
    }

    /// The time of a meeting entered by hand: the recording's. While its length is not
    /// known, a meeting already entered keeps its time, and a new one has none.
    private var manualMeetingTime: DateInterval? {
        if isLengthKnown { return recording }
        guard let current, current.isManual, current.endDate > current.startDate else { return nil }
        return DateInterval(start: current.startDate, end: current.endDate)
    }

    /// Title and attendees of a meeting entered by hand.
    private var manualForm: some View {
        let meetingTime = manualMeetingTime
        let meeting = meetingTime.flatMap {
            CalendarMeetingTranscriptMetadata.manual(
                title: manualDraft.title,
                attendees: ManualMeetingAttendees.parse(manualDraft.attendees),
                recording: $0,
                identifier: current?.isManual == true ? current?.eventIdentifier : nil
            )
        }
        let save = {
            guard let meeting else { return }
            // A failed save keeps the fields, so nothing has to be typed again.
            guard choose(meeting) else {
                manualDraft.couldNotSave = true
                return
            }
            current = meeting
            entersMeeting = false
            close()
        }
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(Self.titleLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(Self.titleLabel, text: $manualDraft.title)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(Self.attendeesLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(
                    Self.attendeesLabel,
                    text: $manualDraft.attendees,
                    prompt: Text(localizedAppText(
                        "Names or email addresses, separated by commas",
                        de: "Namen oder E-Mail-Adressen, durch Kommas getrennt",
                        ja: "名前またはメールアドレス（カンマ区切り）",
                        zh: "姓名或电子邮件地址，用逗号分隔",
                        es: "Nombres o direcciones de correo, separados por comas",
                        ru: "Имена или адреса электронной почты через запятую"
                    )),
                    axis: .vertical
                )
                .labelsHidden()
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
            }
            let time = timeRange(meetingTime ?? recording)
            Label(
                localizedAppText(
                    "Time of the recording: \(time)",
                    de: "Zeit der Aufnahme: \(time)",
                    ja: "録音の時間: \(time)",
                    zh: "录音时间：\(time)",
                    es: "Hora de la grabación: \(time)",
                    ru: "Время записи: \(time)"
                ),
                systemImage: "clock"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            if manualDraft.couldNotSave {
                Label(recordingMeetingSaveFailedText, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { entersMeeting = false }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save"), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(meeting == nil)
            }
        }
    }

    private static var titleLabel: String {
        localizedAppText("Title", de: "Titel", ja: "タイトル", zh: "标题", es: "Título", ru: "Название")
    }

    private static var attendeesLabel: String {
        localizedAppText(
            "Attendees (optional)",
            de: "Teilnehmer (optional)",
            ja: "参加者（任意）",
            zh: "参会者（可选）",
            es: "Asistentes (opcional)",
            ru: "Участники (необязательно)"
        )
    }

    private func timeRange(_ interval: DateInterval) -> String {
        let formatter = DateIntervalFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: interval.start, to: interval.end)
    }

    @ViewBuilder
    private var content: some View {
        switch candidates {
        case nil:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity)
        case .needsPremium:
            if let current { eventList([current]) }
            note(localizedAppText(
                "Choosing a meeting requires TypeWhisper Premium.",
                de: "Ein Meeting auszuwählen erfordert TypeWhisper Premium.",
                ja: "会議を選択するには TypeWhisper Premium が必要です。",
                zh: "选择会议需要 TypeWhisper Premium。",
                es: "Elegir una reunión requiere TypeWhisper Premium.",
                ru: "Чтобы выбрать встречу, нужен TypeWhisper Premium."
            ))
        case let .needsCalendarAccess(canAsk):
            if let current { eventList([current]) }
            note(localizedAppText(
                "TypeWhisper needs access to your calendars to list their events.",
                de: "TypeWhisper braucht Zugriff auf deine Kalender, um ihre Termine anzuzeigen.",
                ja: "予定を表示するには、TypeWhisper にカレンダーへのアクセスを許可してください。",
                zh: "TypeWhisper 需要访问你的日历才能列出其中的事件。",
                es: "TypeWhisper necesita acceso a tus calendarios para mostrar sus eventos.",
                ru: "Чтобы показать события, TypeWhisper нужен доступ к вашим календарям."
            ))
            if canAsk {
                Button(String(localized: "calendarMeeting.settings.requestCalendarAccess")) {
                    Task {
                        await requestAccess()
                        candidates = await load()
                    }
                }
            } else {
                Button(String(localized: "calendarMeeting.settings.openCalendarSettings")) {
                    openCalendarSettings()
                }
            }
        case .unavailable:
            if let current { eventList([current]) }
            note(localizedAppText(
                "The calendar events could not be read.",
                de: "Die Kalendertermine konnten nicht gelesen werden.",
                ja: "カレンダーのイベントを読み込めませんでした。",
                zh: "无法读取日历事件。",
                es: "No se pudieron leer los eventos del calendario.",
                ru: "Не удалось прочитать события календаря."
            ))
        case let .events(events):
            let all = current.map { current in
                events.contains { $0.isSameEvent(as: current) } ? events : [current] + events
            } ?? events
            if all.isEmpty {
                note(localizedAppText(
                    "No calendar events on this day.",
                    de: "An diesem Tag gibt es keine Kalendertermine.",
                    ja: "この日のカレンダーイベントはありません。",
                    zh: "这一天没有日历事件。",
                    es: "No hay eventos de calendario ese día.",
                    ru: "В этот день нет событий в календаре."
                ))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        let during = all.filter { RecordingMeetingMatching.overlaps($0, recording: recording) }
                        let others = all.filter { !RecordingMeetingMatching.overlaps($0, recording: recording) }
                        if !during.isEmpty {
                            section(localizedAppText(
                                "During the Recording",
                                de: "Während der Aufnahme",
                                ja: "録音中",
                                zh: "录音期间",
                                es: "Durante la grabación",
                                ru: "Во время записи"
                            ), during)
                        }
                        if !others.isEmpty {
                            section(localizedAppText(
                                "Same Day",
                                de: "Am selben Tag",
                                ja: "同じ日",
                                zh: "同一天",
                                es: "El mismo día",
                                ru: "В тот же день"
                            ), others)
                        }
                    }
                }
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ title: String, _ events: [CalendarMeetingTranscriptMetadata]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            eventList(events)
        }
    }

    private func eventList(_ events: [CalendarMeetingTranscriptMetadata]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(events, id: \.eventKey) { event in
                RecordingMeetingRow(
                    event: event,
                    time: timeRange(of: event),
                    isCurrent: current?.isSameEvent(as: event) == true
                ) {
                    select(event)
                }
            }
        }
    }

    private func select(_ event: CalendarMeetingTranscriptMetadata?) {
        if choose(event) { current = event }
        close()
    }

    private func timeRange(of event: CalendarMeetingTranscriptMetadata) -> String {
        let formatter = DateIntervalFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = Calendar.current.isDate(event.startDate, inSameDayAs: recording.start) ? .none : .medium
        return formatter.string(from: event.startDate, to: event.endDate)
    }
}

extension RecordingMeetingPicker {
    /// The picker for a recording of the Recorder, with the calendar's events.
    init(
        item: AudioRecorderViewModel.RecordingItem,
        choose: @escaping (CalendarMeetingTranscriptMetadata?) -> Bool,
        close: @escaping () -> Void
    ) {
        let controller = ServiceContainer.shared.calendarMeetingAutomationController
        let recording = DateInterval(start: item.startedAt, duration: max(0, item.duration))
        self.init(
            current: item.calendarEvent,
            recording: recording,
            isLengthKnown: item.isDurationKnown,
            load: { await controller.meetingCandidates(forRecordingFrom: recording.start, duration: recording.duration) },
            requestAccess: { await controller.requestCalendarAccessForRecordings() },
            openCalendarSettings: { controller.openCalendarPrivacySettings() },
            choose: choose,
            close: close
        )
    }
}

private struct RecordingMeetingRow: View {
    let event: CalendarMeetingTranscriptMetadata
    let time: String
    let isCurrent: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .opacity(isCurrent ? 1 : 0)
                VStack(alignment: .leading, spacing: 1) {
                    Text(recordingMeetingTitle(event))
                        .lineLimit(2)
                    Text(time)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(isHovered ? 0.08 : 0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

/// An action below the events, highlighted on hover like the event rows above it.
private struct RecordingMeetingActionButton: View {
    let title: String
    let systemImage: String
    var role: ButtonRole?
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
                .foregroundStyle(role == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.primary.opacity(isHovered ? 0.08 : 0))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private extension CalendarMeetingTranscriptMetadata {
    var eventKey: String { "\(eventIdentifier)\u{0}\(startDate.timeIntervalSince1970)" }
}
