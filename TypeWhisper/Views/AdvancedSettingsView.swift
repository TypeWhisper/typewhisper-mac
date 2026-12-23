import SwiftUI
import UniformTypeIdentifiers

struct AdvancedSettingsView: View {
    @ObservedObject private var viewModel = APIServerViewModel.shared
    @ObservedObject private var memoryService = ServiceContainer.shared.memoryService
    @ObservedObject private var promptProcessingService = ServiceContainer.shared.promptProcessingService
    @ObservedObject private var modelManager = ServiceContainer.shared.modelManagerService
    @ObservedObject private var workflowService = ServiceContainer.shared.workflowService
    @ObservedObject private var dictation = DictationViewModel.shared
    @ObservedObject private var speechFeedbackService = ServiceContainer.shared.speechFeedbackService
    @ObservedObject private var pluginManager = PluginManager.shared
    @ObservedObject private var errorLogService = ServiceContainer.shared.errorLogService
    @ObservedObject private var managedPolicyService = ServiceContainer.shared.managedPolicyService
    @State private var cliInstalled = false
    @State private var cliSymlinkTarget = ""
    @State private var raycastInstalled = false
    @AppStorage(UserDefaultsKeys.browserExtensionConnected) private var browserExtensionConnected = false
    @State private var showClearMemoryConfirmation = false
    @State private var showClearUsageStatisticsConfirmation = false
    @State private var showRenewAPITokenConfirmation = false
    @State private var showDiagnosticsExportError = false
    @State private var diagnosticsExportErrorMessage = ""
    @StateObject private var copyConfirmation = ActionConfirmation(duration: .seconds(2))
    @StateObject private var diagnosticsExportConfirmation = ActionConfirmation(duration: .seconds(4))

    @State private var showBackupError = false
    @State private var backupErrorMessage = ""
    @State private var showBackupImportResult = false
    @State private var backupImportResultMessage = ""
    @State private var isImportingBackup = false
    @State private var exportBackupDraft: ExportBackupDraft?
    @State private var showImportSheet = false
    @State private var isExportingAllData = false
    @State private var isDeletingAllData = false
    @State private var showDeleteAllDataConfirmation = false

    private var browserExtensionInfoText: String {
        if browserExtensionConnected {
            return localizedAppText(
                "A browser extension has connected to TypeWhisper. It reports the active website, so website workflows match the page you are on.",
                de: "Eine Browser-Erweiterung hat sich mit TypeWhisper verbunden. Sie meldet die aktive Website, damit Website-Workflows zur geöffneten Seite passen."
            )
        }
#if APPSTORE
        return localizedAppText(
            "Dictate into text fields in Chrome, Firefox and Safari. In this edition, website workflows need the extension, because TypeWhisper cannot read browser addresses itself. The Safari extension comes with TypeWhisper and connects by itself. Requires the API server to be running.",
            de: "Diktiere in Textfelder in Chrome, Firefox und Safari. In dieser Edition brauchen Website-Workflows die Erweiterung, weil TypeWhisper Browser-Adressen nicht selbst lesen kann. Die Safari-Erweiterung ist in TypeWhisper enthalten und verbindet sich selbst. Der API-Server muss laufen.",
            ja: "Chrome、Firefox、Safari のテキストフィールドに音声入力できます。このエディションでは TypeWhisper がブラウザのアドレスを読み取れないため、Web サイトのワークフローには拡張機能が必要です。Safari 拡張機能は TypeWhisper に含まれており、自動的に接続します。API サーバーが動作している必要があります。",
            zh: "在 Chrome、Firefox 和 Safari 的文本字段中听写。在此版本中，网站工作流需要该扩展，因为 TypeWhisper 无法自行读取浏览器地址。Safari 扩展随 TypeWhisper 提供，并会自动连接。需要运行 API 服务器。",
            es: "Dicta en campos de texto de Chrome, Firefox y Safari. En esta edición, los flujos de trabajo por sitio web necesitan la extensión, porque TypeWhisper no puede leer las direcciones del navegador por sí mismo. La extensión de Safari viene con TypeWhisper y se conecta sola. Requiere que el servidor de API esté en marcha.",
            ru: "Диктуйте текст в поля ввода Chrome, Firefox и Safari. В этой версии для сценариев по сайтам нужно расширение, поскольку TypeWhisper не может сам читать адреса страниц. Расширение Safari поставляется с TypeWhisper и подключается автоматически. Для работы запустите API-сервер."
        )
#else
        return localizedAppText(
            "Dictate into text fields in Chrome, Firefox and Safari, and let website workflows match the page you are on. The Safari extension comes with TypeWhisper and connects by itself. Requires the API server to be running.",
            de: "Diktiere in Textfelder in Chrome, Firefox und Safari und lass Website-Workflows zur geöffneten Seite passen. Die Safari-Erweiterung ist in TypeWhisper enthalten und verbindet sich selbst. Der API-Server muss laufen.",
            ja: "Chrome、Firefox、Safari のテキストフィールドに音声入力し、Web サイトのワークフローを開いているページに合わせます。Safari 拡張機能は TypeWhisper に含まれており、自動的に接続します。API サーバーが動作している必要があります。",
            zh: "在 Chrome、Firefox 和 Safari 的文本字段中听写，并让网站工作流匹配当前页面。Safari 扩展随 TypeWhisper 提供，并会自动连接。需要运行 API 服务器。",
            es: "Dicta en campos de texto de Chrome, Firefox y Safari, y haz que los flujos de trabajo por sitio web coincidan con la página abierta. La extensión de Safari viene con TypeWhisper y se conecta sola. Requiere que el servidor de API esté en marcha.",
            ru: "Диктуйте текст в поля ввода Chrome, Firefox и Safari. Сценарии могут срабатывать в зависимости от открытой страницы. Расширение Safari поставляется с TypeWhisper и подключается автоматически. Для работы запустите API-сервер."
        )
#endif
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(String(localized: "Advanced"))
            Divider()

            Form {
                if ManagedSettingsSection.isVisible(managedPolicyService.current) {
                    ManagedSettingsSection(
                        policyService: managedPolicyService,
                        updateCoordinator: ServiceContainer.shared.managedUpdateCoordinator
                    )
                }

                // MARK: - Support Diagnostics
                Section(localizedAppText("Support Diagnostics", de: "Support-Diagnose")) {
                HStack {
                    Button {
                        exportDiagnostics()
                    } label: {
                        Label(
                            localizedAppText("Export Diagnostics", de: "Diagnose exportieren"),
                            systemImage: "square.and.arrow.up"
                        )
                    }

                    SettingsInfoButton(text: localizedAppText(
                        "Creates a JSON support report with app, system, permission, plugin, settings and audio device diagnostics.",
                        de: "Erstellt einen JSON-Supportbericht mit App-, System-, Berechtigungs-, Plugin-, Einstellungs- und Audiogeräte-Diagnose."
                    ), topic: localizedAppText("Export Diagnostics", de: "Diagnose exportieren"))

                    if let message = diagnosticsExportConfirmation.message {
                        ActionConfirmationLabel(message: message)
                    }
                }
            }

                // MARK: - Backup & Restore
                Section(localizedAppText("Backup & Restore", de: "Sicherung & Wiederherstellung")) {
                HStack {
                    Button {
                        beginExport()
                    } label: {
                        Label(
                            localizedAppText("Export Settings", de: "Einstellungen exportieren"),
                            systemImage: "square.and.arrow.up"
                        )
                    }
                    .disabled(isImportingBackup || isDeletingAllData)

                    Button {
                        showImportSheet = true
                    } label: {
                        Label(
                            localizedAppText("Import Settings", de: "Einstellungen importieren"),
                            systemImage: "square.and.arrow.down"
                        )
                    }
                    .disabled(isImportingBackup || isDeletingAllData || isExportingAllData)

                    if isImportingBackup {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(localizedAppText(
                                "Importing settings",
                                de: "Einstellungen werden importiert",
                                ja: "設定を読み込み中",
                                zh: "正在导入设置"
                            ))
                    }

                    SettingsInfoButton(text: localizedAppText(
                        "Exports workflows, dictionary entries, snippets, profiles, prompt actions, hotkey bindings, installed community plugins, transcription history (text only, no saved audio), the update channel, and preferences from the General, Dictation, Dictation Recovery, File Transcription, and Recorder tabs to a single file you can import on another Mac. Reinstalled plugins fetch whatever version is currently latest in the marketplace, and installing them requires network access. Provider API keys, license, Launch at Login, selected engines/models, and other machine-specific settings are not included.",
                        de: "Exportiert Workflows, Wörterbucheinträge, Snippets, Profile, Prompt-Aktionen, Hotkey-Zuordnungen, installierte Community-Plugins, den Transkriptionsverlauf (nur Text, keine gespeicherten Audioaufnahmen), den Update-Kanal sowie Einstellungen aus den Tabs Allgemein, Diktat, Diktat-Wiederherstellung, Dateitranskription und Recorder in eine Datei, die du auf einem anderen Mac importieren kannst. Wiederhergestellte Plugins laden die jeweils aktuelle Marketplace-Version, das Installieren erfordert eine Internetverbindung. Anbieter-API-Schlüssel, Lizenz, „Bei Anmeldung öffnen“, ausgewählte Engines/Modelle und andere gerätespezifische Einstellungen sind nicht enthalten."
                    ), topic: localizedAppText("Backup & Restore", de: "Sicherung & Wiederherstellung"))
                }
            }

                // MARK: - Your Data
                Section(localizedAppText("Your Data", de: "Deine Daten", ja: "あなたのデータ", zh: "你的数据")) {
                HStack {
                    Button {
                        exportAllData()
                    } label: {
                        Label(
                            localizedAppText("Export All Data", de: "Alle Daten exportieren"),
                            systemImage: "square.and.arrow.up"
                        )
                    }
                    .disabled(isExportingAllData || isDeletingAllData || isImportingBackup)

                    Button(role: .destructive) {
                        showDeleteAllDataConfirmation = true
                    } label: {
                        Label(
                            localizedAppText("Delete All Data…", de: "Alle Daten löschen…"),
                            systemImage: "trash"
                        )
                    }
                    .disabled(isExportingAllData || isDeletingAllData || isImportingBackup)

                    if isExportingAllData || isDeletingAllData {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(isDeletingAllData
                                ? localizedAppText("Deleting all data", de: "Alle Daten werden gelöscht", ja: "すべてのデータを削除中", zh: "正在删除所有数据")
                                : localizedAppText("Exporting all data", de: "Alle Daten werden exportiert", ja: "すべてのデータを書き出し中", zh: "正在导出所有数据"))
                    }

                    SettingsInfoButton(text: localizedAppText(
                        "Export creates a ZIP archive with everything TypeWhisper stores on this Mac: history with saved audio, dictionary, snippets, workflows, profiles, plugin data, logs, all preferences and an importable settings backup. API keys, license activations, downloaded and imported models and installed plugins are not included. Delete removes all of this data from this Mac, including API keys and downloaded and imported models, and quits TypeWhisper.",
                        de: "Der Export erstellt ein ZIP-Archiv mit allem, was TypeWhisper auf diesem Mac speichert: Verlauf mit gespeicherten Audioaufnahmen, Wörterbuch, Snippets, Workflows, Profile, Plugin-Daten, Protokolle, alle Einstellungen und eine importierbare Einstellungssicherung. API-Schlüssel, Lizenzaktivierungen, heruntergeladene und importierte Modelle sowie installierte Plugins sind nicht enthalten. Löschen entfernt all diese Daten von diesem Mac, auch API-Schlüssel sowie heruntergeladene und importierte Modelle, und beendet TypeWhisper."
                    ), topic: localizedAppText("Your Data", de: "Deine Daten", ja: "あなたのデータ", zh: "你的数据"))
                }
                .confirmationDialog(
                    localizedAppText("Delete All Data?", de: "Alle Daten löschen?"),
                    isPresented: $showDeleteAllDataConfirmation
                ) {
                    Button(localizedAppText("Delete All Data and Quit", de: "Alle Daten löschen und beenden"), role: .destructive) {
                        deleteAllData()
                    }
                } message: {
                    Text(localizedAppText(
                        "TypeWhisper deletes its history and audio, dictionary, snippets, workflows, profiles, settings, plugins, downloaded and imported models, API keys and license activation on this Mac, then quits. Imported models are not part of the data export. Data in iCloud, a cloud sync folder, on other devices and recordings saved by the recorder stay untouched. This cannot be undone.",
                        de: "TypeWhisper löscht Verlauf und Audioaufnahmen, Wörterbuch, Snippets, Workflows, Profile, Einstellungen, Plugins, heruntergeladene und importierte Modelle, API-Schlüssel und die Lizenzaktivierung auf diesem Mac und beendet sich danach. Importierte Modelle sind nicht im Datenexport enthalten. Daten in iCloud, in einem Cloud-Sync-Ordner, auf anderen Geräten und vom Recorder gespeicherte Aufnahmen bleiben erhalten. Das kann nicht rückgängig gemacht werden."
                    ))
                }
            }

                // MARK: - Memory
                Section(String(localized: "Memory")) {
                Toggle(isOn: $memoryService.isEnabled) {
                    SettingsInfoLabel(
                        title: String(localized: "Enable Memory"),
                        info: String(localized: "Automatically extracts facts, preferences and patterns from your transcriptions using an LLM. Memories are injected into prompt context.")
                    )
                }

                if memoryService.isEnabled {
                    Picker(selection: $memoryService.captureScope) {
                        ForEach(MemoryCaptureScope.allCases) { scope in
                            Text(scope.localizedTitle).tag(scope)
                        }
                    } label: {
                        SettingsInfoLabel(
                            title: String(localized: "Capture From"),
                            info: memoryService.captureScope.localizedDescription
                        )
                    }

                    Picker(String(localized: "Extraction Provider"), selection: $memoryService.extractionProviderId) {
                        Text(String(localized: "None")).tag("")
                        ForEach(promptProcessingService.availableProviders, id: \.id) { provider in
                            Text(provider.displayName).tag(provider.id)
                        }
                    }

                    if !memoryService.extractionProviderId.isEmpty {
                        let models = promptProcessingService.modelsForProvider(memoryService.extractionProviderId)
                        if !models.isEmpty {
                            Picker(String(localized: "Extraction Model"), selection: $memoryService.extractionModel) {
                                Text(String(localized: "Default")).tag("")
                                ForEach(models, id: \.id) { model in
                                    Text(model.displayName).tag(model.id)
                                }
                            }
                        }
                    }

                    Stepper(value: $memoryService.minimumTextLength, in: 10...200, step: 10) {
                        HStack {
                            SettingsInfoLabel(
                                title: String(localized: "Min. text length"),
                                info: String(localized: "Transcriptions shorter than this are skipped for memory extraction.")
                            )
                            Spacer()
                            Text("\(memoryService.minimumTextLength)")
                                .foregroundStyle(.secondary)
                        }
                    }

                    DisclosureGroup(String(localized: "Extraction Prompt")) {
                        TextEditor(text: $memoryService.extractionPrompt)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 120)
                            .border(.separator)
                            .accessibilityLabel(String(localized: "Extraction Prompt"))

                        Button(String(localized: "Reset to Default")) {
                            memoryService.extractionPrompt = MemoryService.defaultExtractionPrompt
                        }
                        .font(.caption)
                    }

                    let pluginCount = PluginManager.shared.memoryStoragePlugins.count
                    HStack {
                        Image(systemName: "circle.fill")
                            .foregroundStyle(pluginCount > 0 && !memoryService.extractionProviderId.isEmpty ? .green : .orange)
                            .font(.caption2)
                            .accessibilityHidden(true)
                        if pluginCount == 0 {
                            Text(String(localized: "No memory storage plugins active. Enable one in Integrations."))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else if memoryService.extractionProviderId.isEmpty {
                            Text(String(localized: "Select an extraction provider to start collecting memories."))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(String(localized: "\(pluginCount) storage plugin(s) active"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button(role: .destructive) {
                        showClearMemoryConfirmation = true
                    } label: {
                        Label(String(localized: "Clear All Memories"), systemImage: "trash")
                    }
                    .confirmationDialog(
                        String(localized: "Clear All Memories?"),
                        isPresented: $showClearMemoryConfirmation
                    ) {
                        Button(String(localized: "Clear All"), role: .destructive) {
                            Task { await memoryService.clearAllMemories() }
                        }
                    } message: {
                        Text(String(localized: "This will permanently delete all stored memories from all plugins. This cannot be undone."))
                    }
                }
            }

                // MARK: - Recording
                Section(String(localized: "Recording")) {
                Picker(selection: Binding(
                    get: { modelManager.autoUnloadSeconds },
                    set: { modelManager.autoUnloadSeconds = $0 }
                )) {
                    Text(String(localized: "Never")).tag(0)
                    Divider()
                    Text(String(localized: "Immediate")).tag(-1)
                    Text(String(localized: "After 2 minutes")).tag(120)
                    Text(String(localized: "After 5 minutes")).tag(300)
                    Text(String(localized: "After 10 minutes")).tag(600)
                    Text(String(localized: "After 30 minutes")).tag(1800)
                    Text(String(localized: "After 1 hour")).tag(3600)
                } label: {
                    SettingsInfoLabel(
                        title: String(localized: "Auto-unload model"),
                        info: String(localized: "Automatically unloads local models from memory after inactivity. It reloads when needed. Does not affect cloud engines.")
                    )
                }

                Toggle(isOn: $dictation.transcribeShortQuietClipsAggressively) {
                    SettingsInfoLabel(
                        title: String(localized: "Transcribe short / quiet clips more aggressively"),
                        info: String(localized: "Still discards accidental ultra-short taps, but keeps more very short or quiet recordings instead of classifying them as no speech.")
                    )
                }

                Picker(selection: $dictation.cancellationBehavior) {
                    ForEach(CancellationBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.title).tag(behavior)
                    }
                } label: {
#if APPSTORE
                    // Without an event-suppressing tap, Esc reaches the active app as well.
                    SettingsInfoLabel(
                        title: String(localized: "Cancellation behavior"),
                        info: localizedAppText(
                            "Double: press Esc twice to cancel. Single: press Esc once. Both show a cancellation banner for 1.5 seconds. Instant: press Esc once without a banner. Disabled: Esc never cancels. Applies to recording and processing. Unless disabled, Esc also closes a message in the indicator. Esc always reaches the active app as well. In other apps, it needs Input Monitoring.",
                            de: "Doppelt: Esc zweimal drücken, um abzubrechen. Einfach: Esc einmal drücken. Beide zeigen 1,5 Sekunden lang einen Abbruch-Hinweis. Sofort: Esc einmal drücken, ohne Hinweis. Deaktiviert: Esc bricht nie ab. Gilt für Aufnahme und Verarbeitung. Außer bei „Deaktiviert“ schließt Esc auch eine Meldung im Indikator. Esc erreicht immer auch die aktive App. In anderen Apps ist dafür Eingabeüberwachung nötig."
                        )
                    )
#else
                    SettingsInfoLabel(
                        title: String(localized: "Cancellation behavior"),
                        info: String(localized: "Double: press Esc twice to cancel. Single: press Esc once. Both show a cancellation banner for 1.5 seconds. Instant: press Esc once without a banner. Disabled: Esc never cancels and passes through to the app. Applies to recording and processing. Unless disabled, Esc also closes a message in the indicator.")
                    )
#endif
                }

#if !APPSTORE
                // Live updates write into other apps through the Accessibility API.
                Toggle(isOn: $dictation.liveFieldTranscriptEnabled) {
                    SettingsInfoLabel(
                        title: String(localized: "Show live transcript in the active text field"),
                        info: String(localized: "Works in standard macOS text fields, such as in Notes and TextEdit. Text fields on web pages, Microsoft Office, Electron apps and terminals ignore live updates and receive the transcript when you stop. When TypeWhisper can read the field focused at the start of the recording, that field stays the final insertion target, also in apps that require paste. Otherwise, the transcript goes to the field focused when you stop. If the start field can no longer be restored safely, the final transcript remains in Recent Transcriptions.")
                    )
                }
#endif

                LabeledContent {
                    HStack(spacing: 8) {
                        if workflowService.shortTranscriptionMinimumWords > 0 {
                            Text(localizedAppText("under", de: "unter"))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        TextField(
                            "",
                            value: $workflowService.shortTranscriptionMinimumWords,
                            format: .number
                        )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 44)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel(localizedAppText("Minimum words", de: "Mindestanzahl Wörter"))

                        Text(workflowService.shortTranscriptionMinimumWords == 0
                             ? localizedAppText("Off", de: "Aus")
                             : localizedAppText("words", de: "Wörtern"))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                } label: {
                    SettingsInfoLabel(
                        title: localizedAppText(
                            "Skip AI post-processing",
                            de: "KI-Nachbearbeitung überspringen"
                        ),
                        info: localizedAppText(
                            "For short dictations, the matched workflow still controls output and actions, but the AI enhancement step is skipped. Values are limited to 0-50 words; 0 disables the skip.",
                            de: "Bei kurzen Diktaten steuert der erkannte Workflow weiterhin Ausgabe und Aktionen, aber die KI-Nachbearbeitung wird übersprungen. Werte sind auf 0-50 Wörter begrenzt; 0 deaktiviert das Überspringen."
                        )
                    )
                }

                if speechFeedbackService.hasAvailableProviders {
                    Toggle(isOn: $dictation.spokenFeedbackEnabled) {
                        SettingsInfoLabel(
                            title: String(localized: "Spoken feedback"),
                            info: String(localized: "Reads back the final transcribed text after each dictation using the selected speech provider. Recording, error, and prompt announcements are only spoken through VoiceOver accessibility announcements.")
                        )
                    }

                    if dictation.spokenFeedbackEnabled {
                        let providerSelection = Binding(
                            get: { speechFeedbackService.effectiveProviderId ?? speechFeedbackService.selectedProviderId },
                            set: { speechFeedbackService.selectedProviderId = $0 }
                        )

                        Picker(String(localized: "Speech Provider"), selection: providerSelection) {
                            ForEach(speechFeedbackService.availableProviders, id: \.id) { provider in
                                Text(provider.displayName).tag(provider.id)
                            }
                        }

                        if let summary = speechFeedbackService.currentSettingsSummary {
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let activeProviderId = speechFeedbackService.effectiveProviderId,
                           let plugin = pluginManager.loadedTTSPlugin(for: activeProviderId),
                           plugin.instance.settingsView != nil {
                            Button(String(localized: "Configure Voice & Speed…")) {
                                SettingsNavigationCoordinator.shared.navigate(
                                    to: .installedPlugin(pluginId: plugin.id)
                                )
                            }
                        }
                    }
                }
            }

                SpokenPunctuationSettingsSection()

                Section(String(localized: "Usage Statistics")) {
                    Button(role: .destructive) {
                        showClearUsageStatisticsConfirmation = true
                    } label: {
                        Label(String(localized: "Clear Usage Statistics"), systemImage: "trash")
                    }
                    .confirmationDialog(
                        String(localized: "Clear Usage Statistics?"),
                        isPresented: $showClearUsageStatisticsConfirmation
                    ) {
                        Button(String(localized: "Clear Statistics"), role: .destructive) {
                            ServiceContainer.shared.usageStatisticsService.clearUsageStatistics()
                        }
                    } message: {
                        Text(String(localized: "This will permanently delete aggregate word, app, time-saved, and activity statistics. Transcription history entries are unchanged."))
                    }
                }

                // MARK: - API Server
                Section(String(localized: "API Server")) {
                Toggle(isOn: $viewModel.isEnabled) {
                    SettingsInfoLabel(
                        title: String(localized: "Enable API Server"),
                        info: String(localized: "Advanced automation interface for local tools. Disabled by default and bound to 127.0.0.1 only.")
                    )
                }
                    .onChange(of: viewModel.isEnabled) { _, enabled in
                        if enabled {
                            viewModel.startServer()
                        } else {
                            viewModel.stopServer()
                        }
                    }

                if viewModel.isEnabled && viewModel.showsTokenRequirementNotice {
                    HStack(alignment: .firstTextBaseline) {
                        Label(
                            localizedAppText(
                                "The API no longer runs without a token. Your scripts and the browser extension now have to send it.",
                                de: "Die API läuft nicht mehr ohne Token. Deine Skripte und die Browser-Erweiterung müssen ihn jetzt mitschicken.",
                                ja: "API はトークンなしでは動作しなくなりました。スクリプトとブラウザ拡張機能はトークンを送信する必要があります。",
                                zh: "API 不再支持无令牌运行。你的脚本和浏览器扩展现在必须发送令牌。",
                                es: "La API ya no funciona sin token. Tus scripts y la extensión del navegador ahora tienen que enviarlo.",
                                ru: "API больше не работает без токена. Теперь ваши скрипты и расширение браузера должны его передавать."
                            ),
                            systemImage: "key.fill"
                        )
                        .foregroundStyle(.orange)
                        .font(.callout)
                        Spacer()
                        Button(localizedAppText("Got It", de: "Verstanden", ja: "了解", zh: "知道了", es: "Entendido", ru: "Понятно")) {
                            viewModel.dismissTokenRequirementNotice()
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if viewModel.isRunning, let apiToken = viewModel.currentAPIToken {
                    HStack {
                        SettingsInfoLabel(
                            title: localizedAppText(
                                "API Token",
                                de: "API-Token",
                                ja: "API トークン",
                                zh: "API 令牌",
                                es: "Token de API",
                                ru: "Токен API"
                            ),
                            info: localizedAppText(
                                "Clients must send the API token as a bearer token. The command line tool, the Raycast extension and other local tools read it from api-discovery.json in TypeWhisper's Application Support folder.",
                                de: "Clients müssen den API-Token als Bearer-Token mitschicken. Das Kommandozeilen-Tool, die Raycast-Erweiterung und andere lokale Tools lesen ihn aus api-discovery.json im Application-Support-Ordner von TypeWhisper.",
                                ja: "クライアントは API トークンを Bearer トークンとして送信する必要があります。コマンドラインツール、Raycast 拡張機能、その他のローカルツールは、TypeWhisper の Application Support フォルダにある api-discovery.json からトークンを読み取ります。",
                                zh: "客户端必须以 Bearer 令牌的形式发送 API 令牌。命令行工具、Raycast 扩展和其他本地工具会从 TypeWhisper 的 Application Support 文件夹中的 api-discovery.json 读取令牌。"
                            )
                        )

                        Spacer()

                        if let message = copyConfirmation.message(for: Self.apiTokenCopySource) {
                            ActionConfirmationLabel(message: message)
                        }

                        Button(localizedAppText("Copy API Token", de: "API-Token kopieren", ja: "API トークンをコピー", zh: "复制 API 令牌")) {
                            copyToPasteboard(apiToken, source: Self.apiTokenCopySource)
                        }

                        Button(localizedAppText("Renew…", de: "Erneuern …", ja: "更新…", zh: "更新…", es: "Renovar…", ru: "Обновить…")) {
                            showRenewAPITokenConfirmation = true
                        }
                        .accessibilityLabel(localizedAppText(
                            "Renew API Token",
                            de: "API-Token erneuern",
                            ja: "API トークンを更新",
                            zh: "更新 API 令牌",
                            es: "Renovar token de API",
                            ru: "Обновить токен API"
                        ))
                        .confirmationDialog(
                            localizedAppText(
                                "Renew API Token?",
                                de: "API-Token erneuern?",
                                ja: "API トークンを更新しますか？",
                                zh: "要更新 API 令牌吗？",
                                es: "¿Renovar el token de API?",
                                ru: "Обновить токен API?"
                            ),
                            isPresented: $showRenewAPITokenConfirmation
                        ) {
                            Button(localizedAppText(
                                "Renew Token",
                                de: "Token erneuern",
                                ja: "トークンを更新",
                                zh: "更新令牌",
                                es: "Renovar token",
                                ru: "Обновить токен"
                            )) {
                                viewModel.renewToken()
                            }
                        } message: {
                            Text(localizedAppText(
                                "The current token stops working. Tools that read it from api-discovery.json continue to work; scripts with a copied token need the new one.",
                                de: "Der bisherige Token wird ungültig. Tools, die ihn aus api-discovery.json lesen, funktionieren weiter; Skripte mit einem kopierten Token brauchen den neuen.",
                                ja: "現在のトークンは使えなくなります。api-discovery.json からトークンを読み取るツールは引き続き動作しますが、コピーしたトークンを使うスクリプトには新しいトークンが必要です。",
                                zh: "当前令牌将失效。从 api-discovery.json 读取令牌的工具可继续使用；使用已复制令牌的脚本需要换成新令牌。",
                                es: "El token actual dejará de funcionar. Las herramientas que lo leen de api-discovery.json siguen funcionando; los scripts con un token copiado necesitan el nuevo.",
                                ru: "Текущий токен перестанет работать. Инструменты, которые считывают его из api-discovery.json, продолжат работать; скриптам со скопированным токеном понадобится новый."
                            ))
                        }
                    }
                }

                if viewModel.isEnabled {
                    let serverStatus = viewModel.isRunning
                        ? String(localized: "Running on port \(String(viewModel.port))")
                        : String(localized: "Not running")
                    HStack {
                        Image(systemName: "circle.fill")
                            .foregroundStyle(viewModel.isRunning ? .green : .orange)
                            .font(.caption2)
                            .accessibilityHidden(true)
                        Text(serverStatus)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    // The status line has no visible subject; name it so
                    // "Not running" is not read out of context.
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(localizedAppText(
                        "API server status",
                        de: "Status des API-Servers",
                        ja: "API サーバーの状態",
                        zh: "API 服务器状态"
                    ))
                    .accessibilityValue(serverStatus)

                    if let error = viewModel.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.callout)
                            .accessibilityLabel(String(localized: "Error: \(error)"))
                    }
                }
            }

                // MARK: - Command Line Tool
                #if !APPSTORE
                Section(String(localized: "Command Line Tool")) {
                HStack {
                    Image(systemName: "circle.fill")
                        .foregroundStyle(cliInstalled ? .green : .orange)
                        .font(.caption2)
                        .accessibilityHidden(true)
                    if cliInstalled {
                        Text(String(localized: "Installed at /usr/local/bin/typewhisper"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(String(localized: "Not installed"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(localizedAppText(
                    "Command line tool status",
                    de: "Status des Kommandozeilen-Tools",
                    ja: "コマンドラインツールの状態",
                    zh: "命令行工具状态"
                ))
                .accessibilityValue(cliInstalled
                    ? String(localized: "Installed at /usr/local/bin/typewhisper")
                    : String(localized: "Not installed"))

                if cliInstalled {
                    Button(String(localized: "Uninstall")) {
                        uninstallCLI()
                    }
                    .accessibilityLabel(localizedAppText(
                        "Uninstall command line tool",
                        de: "Kommandozeilen-Tool deinstallieren",
                        ja: "コマンドラインツールをアンインストール",
                        zh: "卸载命令行工具"
                    ))
                } else {
                    HStack {
                        Button(String(localized: "Install Command Line Tool")) {
                            installCLI()
                        }

                        SettingsInfoButton(
                            text: String(localized: "Requires the API server to be running. The CLI tool connects to TypeWhisper's API for fast transcription without model cold starts."),
                            topic: String(localized: "Command Line Tool")
                        )
                    }
                }
            }
                #endif

                // MARK: - Usage Examples
                if viewModel.isEnabled {
                    Section(String(localized: "Usage Examples")) {
                    if cliInstalled {
                        cliExamples
                    } else {
                        curlExamples
                    }
                    }
                }

                // MARK: - Integrations
                Section(String(localized: "Integrations")) {
                let raycastTitle = String(localized: "Raycast Extension")
                integrationRow(systemImage: "command.square", title: raycastTitle) {
                    if raycastInstalled {
                        HStack {
                            Button(String(localized: "Open in Raycast")) {
                                NSWorkspace.shared.open(URL(string: "raycast://extensions/SeoFood/typewhisper")!)
                            }

                            SettingsInfoButton(
                                text: String(localized: "Start dictation, search history and switch profiles directly from Raycast. Requires the API server to be running."),
                                topic: raycastTitle
                            )
                        }
                    } else {
                        HStack {
                            Button(String(localized: "Learn More")) {
                                NSWorkspace.shared.open(URL(string: "https://www.raycast.com/SeoFood/typewhisper")!)
                            }
                            .accessibilityLabel(learnMoreAccessibilityLabel(about: raycastTitle))

                            SettingsInfoButton(
                                text: String(localized: "TypeWhisper works with Raycast. Start dictation and more directly from your launcher. Requires the API server to be running."),
                                topic: raycastTitle
                            )
                        }
                    }
                }

                let browserExtensionTitle = localizedAppText("Browser Extension", de: "Browser-Erweiterung", ja: "ブラウザ拡張機能", zh: "浏览器扩展")
                integrationRow(systemImage: "globe", title: browserExtensionTitle) {
                    HStack {
                        SafariExtensionButton()

                        Button(localizedAppText("Learn More", de: "Mehr erfahren")) {
                            NSWorkspace.shared.open(URL(string: "https://www.typewhisper.com/extensions#browser")!)
                        }
                        .accessibilityLabel(learnMoreAccessibilityLabel(about: browserExtensionTitle))

                        SettingsInfoButton(text: browserExtensionInfoText, topic: browserExtensionTitle)
                    }
                }

                let companionAppTitle = localizedAppText("iPhone & iPad App", de: "iOS- und iPad-App", ja: "iPhone・iPad アプリ", zh: "iPhone 和 iPad App")
                integrationRow(systemImage: "iphone", title: companionAppTitle) {
                    HStack {
                        Button(localizedAppText("Show", de: "Anzeigen", ja: "表示", zh: "显示")) {
                            IOSCompanionPromoCoordinator.shared.requestManualPresentation()
                        }
                        .accessibilityLabel(localizedAppText(
                            "Show \(companionAppTitle)",
                            de: "Anzeigen: \(companionAppTitle)",
                            ja: "\(companionAppTitle)を表示",
                            zh: "显示\(companionAppTitle)",
                            es: "Mostrar \(companionAppTitle)",
                            ru: "Показать \(companionAppTitle)"
                        ))

                        SettingsInfoButton(text: localizedAppText(
                            "Show the TypeWhisper companion app for iPhone and iPad again.",
                            de: "Zeigt die TypeWhisper-App für iPhone und iPad erneut an."
                        ), topic: companionAppTitle)
                    }
                }
                }
            }
            .formStyle(.grouped)
            .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
            .padding(.bottom, SettingsLayoutMetrics.pagePadding)
        }
        .frame(minWidth: 500, minHeight: 300)
        .onAppear {
            raycastInstalled = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: "com.raycast.macos"
            ) != nil
            checkCLIInstallation()
            syncSpeechFeedbackAvailability()
        }
        .onReceive(pluginManager.$registryRevision) { _ in
            syncSpeechFeedbackAvailability()
        }
        .alert(localizedAppText("Export Failed", de: "Export fehlgeschlagen"), isPresented: $showDiagnosticsExportError) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(diagnosticsExportErrorMessage)
        }
        .alert(localizedAppText("Backup Failed", de: "Sicherung fehlgeschlagen"), isPresented: $showBackupError) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(backupErrorMessage)
        }
        .alert(localizedAppText("Import Complete", de: "Import abgeschlossen"), isPresented: $showBackupImportResult) {
            Button(String(localized: "OK"), role: .cancel) {}
        } message: {
            Text(backupImportResultMessage)
        }
        .sheet(item: $exportBackupDraft) { draft in
            BackupExportSheet(backup: draft.backup) { categories in
                performBackupExport(draft.backup, categories: categories)
            }
        }
        .sheet(isPresented: $showImportSheet) {
            BackupImportSheet { backup, categories, mode in
                isImportingBackup = true
                Task {
                    await performBackupImport(backup, categories: categories, mode: mode)
                    isImportingBackup = false
                }
            }
        }
    }

    // MARK: - Integrations

    /// One integration with its decorative icon hidden; grouped under its
    /// name so VoiceOver announces which integration a "Learn More" belongs to.
    private func integrationRow<Content: View>(
        systemImage: String,
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.headline)

                content()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func learnMoreAccessibilityLabel(about title: String) -> String {
        localizedAppText(
            "Learn More about \(title)",
            de: "Mehr erfahren: \(title)",
            ja: "\(title)の詳細を見る",
            zh: "进一步了解\(title)",
            es: "Más información sobre \(title)",
            ru: "Подробнее о \(title)"
        )
    }

    // MARK: - Examples

    private var cliExamples: some View {
        VStack(alignment: .leading, spacing: 8) {
            exampleRow(String(localized: "Show help:"), "typewhisper --help")
            Divider()
            exampleRow(String(localized: "Check status:"), "typewhisper status")
            Divider()
            exampleRow(String(localized: "Transcribe audio:"), "typewhisper transcribe audio.wav")
            Divider()
            exampleRow(String(localized: "Transcribe with language:"), "typewhisper transcribe audio.wav --language de")
            Divider()
            exampleRow(String(localized: "JSON output:"), "typewhisper transcribe audio.wav --json")
            Divider()
            exampleRow(String(localized: "Pipe to clipboard:"), "typewhisper transcribe audio.wav | pbcopy")
            Divider()
            exampleRow(String(localized: "List models:"), "typewhisper models")
        }
    }

    private var curlExamples: some View {
        VStack(alignment: .leading, spacing: 8) {
            exampleRow(
                localizedAppText("Read the API token:", de: "API-Token auslesen:", ja: "API トークンを読み取る:", zh: "读取 API 令牌："),
                "export TYPEWHISPER_API_TOKEN=\"$(jq -r .token \"\(apiDiscoveryFilePath)\")\""
            )
            Divider()
            exampleRow(String(localized: "Check status:"), "curl http://127.0.0.1:\(viewModel.port)/v1/status")
            Divider()
            exampleRow(String(localized: "Transcribe audio:"), "curl -X POST http://127.0.0.1:\(viewModel.port)/v1/transcribe \(curlAuthorizationArgument)\\\n  -F \"file=@audio.wav\"")
            Divider()
            exampleRow(String(localized: "List models:"), "curl \(curlAuthorizationArgument)http://127.0.0.1:\(viewModel.port)/v1/models")
        }
    }

    private var apiDiscoveryFilePath: String {
        AppConstants.appSupportDirectory.appendingPathComponent("api-discovery.json").path
    }

    private var curlAuthorizationArgument: String {
        "-H \"Authorization: Bearer $TYPEWHISPER_API_TOKEN\" "
    }

    private func exampleRow(_ label: String, _ command: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Text(command)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Spacer()
                if let message = copyConfirmation.message(for: command) {
                    ActionConfirmationLabel(message: message)
                }
                Button {
                    copyToPasteboard(command, source: command)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Copy"))
                .accessibilityLabel(copyCommandAccessibilityLabel(for: label))
            }
        }
    }

    /// "Copy Check status command" instead of a row of identical "Copy" buttons.
    private func copyCommandAccessibilityLabel(for label: String) -> String {
        let name = label.trimmingCharacters(in: CharacterSet(charactersIn: ":：").union(.whitespaces))
        return localizedAppText(
            "Copy \(name) command",
            de: "Befehl „\(name)“ kopieren",
            ja: "「\(name)」のコマンドをコピー",
            zh: "复制“\(name)”命令",
            es: "Copiar el comando \(name)",
            ru: "Скопировать команду для \(name)"
        )
    }

    private static let apiTokenCopySource = "api-token"

    /// Confirms the copy next to the button that did it, and for VoiceOver.
    private func copyToPasteboard(_ string: String, source: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        copyConfirmation.show(String(localized: "Copied to clipboard"), source: source)
    }

    // MARK: - Support Diagnostics

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.title = localizedAppText("Export Diagnostics", de: "Diagnose exportieren")
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = diagnosticsFilename()

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try await errorLogService.exportDiagnostics(to: url)
                    diagnosticsExportConfirmation.show(
                        String(localized: "Diagnostics exported to \(url.lastPathComponent)")
                    )
                } catch {
                    diagnosticsExportErrorMessage = error.localizedDescription
                    showDiagnosticsExportError = true
                }
            }
        }
    }

    private func diagnosticsFilename() -> String {
        let timestamp = ISO8601DateFormatter()
            .string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        return "typewhisper-diagnostics-\(timestamp).json"
    }

    // MARK: - Backup & Restore

    /// Builds a snapshot of the current live state and opens the category
    /// selection sheet. The backup is built eagerly (rather than in the
    /// sheet's `onExport` callback) so the sheet can show per-category counts
    /// right away.
    private func beginExport() {
        let container = ServiceContainer.shared
        do {
            let backup = try SettingsBackupExporter.buildBackup(
                workflowService: container.workflowService,
                dictionaryService: container.dictionaryService,
                snippetService: container.snippetService,
                profileService: container.profileService,
                promptActionService: container.promptActionService,
                pluginManager: container.pluginManager,
                historyService: container.historyService
            )
            exportBackupDraft = ExportBackupDraft(backup: backup)
        } catch {
            backupErrorMessage = error.localizedDescription
            showBackupError = true
        }
    }

    private func performBackupExport(_ backup: SettingsBackupExporter.SettingsBackup, categories: Set<SettingsBackupExporter.Category>) {
        guard let url = SettingsBackupExporter.presentSavePanel() else { return }
        do {
            try SettingsBackupExporter.saveToFile(SettingsBackupExporter.filtered(backup, to: categories), to: url)
        } catch {
            backupErrorMessage = error.localizedDescription
            showBackupError = true
        }
    }

    private func performBackupImport(
        _ backup: SettingsBackupExporter.SettingsBackup,
        categories: Set<SettingsBackupExporter.Category>,
        mode: SettingsBackupExporter.ImportMode
    ) async {
        let container = ServiceContainer.shared
        let result = await SettingsBackupExporter.importBackup(
            SettingsBackupExporter.filtered(backup, to: categories),
            mode: mode,
            workflowService: container.workflowService,
            dictionaryService: container.dictionaryService,
            snippetService: container.snippetService,
            profileService: container.profileService,
            promptActionService: container.promptActionService,
            pluginManager: container.pluginManager,
            pluginRegistryService: container.pluginRegistryService,
            historyService: container.historyService,
            usageStatisticsService: container.usageStatisticsService,
            liveFieldTranscriptEnabledDidChange: { enabled in
                dictation.liveFieldTranscriptEnabled = enabled
            },
            cancellationBehaviorDidChange: { behavior in
                dictation.cancellationBehavior = behavior
            },
            microphoneGainDidChange: { mode, gainDB in
                dictation.microphoneGainMode = mode
                dictation.microphoneManualGainDB = gainDB
            },
            indicatorThemeDidChange: { theme in
                dictation.indicatorTheme = theme
            },
            recoveryRetentionPolicyDidChange: { policy in
                _ = container.audioRecordingService.updateRecoveryRetentionPolicy(policy)
            },
            dictationRecoveryPreferencesDidChange: {
                DictationRecoveryViewModel.shared.reloadPreferencesFromDefaults()
            },
            hotkeysDidChange: {
                dictation.reloadHotkeysFromDefaults()
            }
        )

        backupImportResultMessage = backupImportSummary(result)
        showBackupImportResult = true
    }

    private func backupImportSummary(_ result: SettingsBackupExporter.ImportResult) -> String {
        var lines: [String] = []
        lines.append(String(format: String(localized: "Workflows: %d imported"), result.workflowsImported))
        appendUpdatedAndSkipped(
            to: &lines,
            updated: result.workflowsUpdated,
            skipped: result.workflowsSkipped,
            category: String(localized: "Workflows")
        )
        lines.append(String(format: String(localized: "Dictionary: %d imported, %d skipped (already present)"), result.dictionaryImported, result.dictionarySkipped))
        lines.append(String(format: String(localized: "Snippets: %d imported, %d skipped (already present)"), result.snippetsImported, result.snippetsSkipped))
        lines.append(String(format: String(localized: "Prompt Actions: %d imported"), result.promptActionsImported))
        appendUpdatedAndSkipped(
            to: &lines,
            updated: result.promptActionsUpdated,
            skipped: result.promptActionsSkipped,
            category: String(localized: "Prompt Actions")
        )
        lines.append(String(format: String(localized: "Profiles: %d imported"), result.profilesImported))
        appendUpdatedAndSkipped(
            to: &lines,
            updated: result.profilesUpdated,
            skipped: result.profilesSkipped,
            category: String(localized: "Profiles")
        )
        lines.append(String(format: String(localized: "Hotkeys: %d applied, %d skipped (already bound)"), result.hotkeysApplied, result.hotkeysSkipped))
        lines.append(String(format: String(localized: "Plugins: %d installed, %d skipped (already installed or unavailable)"), result.pluginsInstalled, result.pluginsSkipped))
        if result.pluginsRegistryFetchFailed {
            lines.append(localizedAppText(
                "Could not reach the plugin marketplace — some plugins may have been skipped due to a network error, not because they're unavailable.",
                de: "Der Plugin-Marktplatz konnte nicht erreicht werden. Einige Plugins wurden möglicherweise wegen eines Netzwerkfehlers übersprungen, nicht weil sie nicht verfügbar sind."
            ))
        }
        lines.append(String(format: String(localized: "History: %d imported"), result.historyImported))
        if result.historySkippedByRetention > 0 {
            lines.append(String(format: String(localized: "History: %d skipped (older than your retention setting)"), result.historySkippedByRetention))
        }
        if result.historySkippedUnreadableDestination > 0 {
            lines.append(String(format: localizedAppText(
                "History: %d skipped (the existing history could not be read)",
                de: "Verlauf: %d übersprungen (der vorhandene Verlauf konnte nicht gelesen werden)",
                ja: "履歴: %d件をスキップ（既存の履歴を読み込めませんでした）",
                zh: "历史记录：已跳过 %d 条（无法读取现有历史记录）"
            ), result.historySkippedUnreadableDestination))
        }
        if result.historySkippedAsDuplicate > 0 {
            lines.append(String(format: localizedAppText(
                "History: %d skipped (already present)",
                de: "Verlauf: %d übersprungen (bereits vorhanden)",
                ja: "履歴: %d件をスキップ（登録済み）",
                zh: "历史记录：已跳过 %d 条（已存在）"
            ), result.historySkippedAsDuplicate))
        }
        if result.updateChannelApplied {
            lines.append(String(localized: "Update channel applied"))
        }
        if result.preferencesApplied > 0 {
            lines.append(String(format: String(localized: "Preferences: %d applied"), result.preferencesApplied))
        }
        return lines.joined(separator: "\n")
    }

    private func appendUpdatedAndSkipped(to lines: inout [String], updated: Int, skipped: Int, category: String) {
        guard updated > 0 || skipped > 0 else { return }
        lines.append(String(format: localizedAppText(
            "%@: %d updated, %d skipped (already present)",
            de: "%@: %d aktualisiert, %d übersprungen (bereits vorhanden)",
            ja: "%@: %d件を更新、%d件をスキップ（登録済み）",
            zh: "%@：已更新 %d 个，跳过 %d 个（已存在）"
        ), category, updated, skipped))
    }

    // MARK: - Your Data

    private func exportAllData() {
        guard let url = UserDataExportService.presentSavePanel() else { return }
        let container = ServiceContainer.shared
        let settingsBackup: Data
        do {
            settingsBackup = try SettingsBackupExporter.encodedJSON(SettingsBackupExporter.buildBackup(
                workflowService: container.workflowService,
                dictionaryService: container.dictionaryService,
                snippetService: container.snippetService,
                profileService: container.profileService,
                promptActionService: container.promptActionService,
                pluginManager: container.pluginManager,
                historyService: container.historyService
            ))
        } catch {
            backupErrorMessage = error.localizedDescription
            showBackupError = true
            return
        }

        isExportingAllData = true
        Task {
            defer { isExportingAllData = false }
            do {
                try await UserDataExportService.export(
                    to: url,
                    settingsBackup: settingsBackup,
                    moduleFiles: ServiceContainer.shared.moduleUserData.exportFiles()
                )
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                backupErrorMessage = error.localizedDescription
                showBackupError = true
            }
        }
    }

    private func deleteAllData() {
        isDeletingAllData = true
        Task {
            let preparation = await UserDataEraser.prepareForErase(
                apiServer: viewModel,
                container: ServiceContainer.shared
            )
            UserDataEraser.eraseAllAndQuit(preparation)
        }
    }

    // MARK: - CLI Installation

    private static let symlinkPath = "/usr/local/bin/typewhisper"

    private var cliBinaryPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/typewhisper-cli").path
    }

    private func checkCLIInstallation() {
        let fm = FileManager.default
        guard let dest = try? fm.destinationOfSymbolicLink(atPath: Self.symlinkPath) else {
            cliInstalled = false
            return
        }
        cliSymlinkTarget = dest
        cliInstalled = dest == cliBinaryPath
    }

    private func installCLI() {
        runOsascript(CommandLineToolInstallScript.arguments(target: cliBinaryPath, link: Self.symlinkPath)) {
            checkCLIInstallation()
        }
    }

    private func uninstallCLI() {
        let link = Self.symlinkPath
        let script = """
            do shell script "rm -f '\(link)'" with administrator privileges
            """
        runOsascript(["-e", script]) {
            checkCLIInstallation()
        }
    }

    private func runOsascript(_ arguments: [String], completion: @escaping @MainActor @Sendable () -> Void) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = arguments
        process.terminationHandler = { _ in
            Task { @MainActor in completion() }
        }
        try? process.run()
    }

    private func syncSpeechFeedbackAvailability() {
        guard !speechFeedbackService.hasAvailableProviders else { return }
        if dictation.spokenFeedbackEnabled {
            dictation.spokenFeedbackEnabled = false
        } else {
            _ = speechFeedbackService.disableIfNoProvidersAvailable()
        }
    }
}

/// The osascript call that links the command line tool into `/usr/local/bin`.
enum CommandLineToolInstallScript {
    /// The paths travel as arguments and AppleScript quotes them for the shell. The app's location
    /// must never become part of the script text, which runs with administrator privileges.
    static func arguments(target: String, link: String, asAdministrator: Bool = true) -> [String] {
        let script = """
            on run argv
                set targetPath to quoted form of item 1 of argv
                set linkPath to quoted form of item 2 of argv
                set linkFolder to quoted form of item 3 of argv
                do shell script "mkdir -p " & linkFolder & " && ln -sf " & targetPath & " " & linkPath\(asAdministrator ? " with administrator privileges" : "")
            end run
            """
        return ["-e", script, target, link, (link as NSString).deletingLastPathComponent]
    }
}

/// Wraps a built `SettingsBackup` snapshot with a stable identity so the
/// export sheet can be driven by `.sheet(item:)` instead of a separate
/// `Bool` + optional pair — `.sheet(item:)` never presents until the item is
/// non-nil, which rules out the sheet ever appearing with no content to show.
private struct ExportBackupDraft: Identifiable {
    let id = UUID()
    let backup: SettingsBackupExporter.SettingsBackup
}

struct SettingsInfoLabel: View {
    let title: String
    let info: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            SettingsInfoButton(text: info, topic: title)
        }
    }
}

struct SettingsInfoButton: View {
    let text: String
    /// What the button explains, e.g. the setting's title. VoiceOver and other
    /// assistive apps then hear "More information about Enable Memory" instead
    /// of a row of identical "More information" buttons.
    let topic: String?

    @State private var isPresented = false

    init(text: String, topic: String? = nil) {
        self.text = text
        self.topic = topic
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .imageScale(.small)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .help(text)
        .accessibilityLabel(infoAccessibilityLabel)
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(width: 300, alignment: .leading)
        }
    }

    private var infoAccessibilityLabel: String {
        guard let topic = topic?.trimmingCharacters(in: .whitespacesAndNewlines), !topic.isEmpty else {
            return localizedAppText("More information", de: "Weitere Informationen", ja: "詳細情報", zh: "更多信息")
        }
        return localizedAppText(
            "More information about \(topic)",
            de: "Weitere Informationen zu \(topic)",
            ja: "\(topic)の詳細情報",
            zh: "关于“\(topic)”的更多信息",
            es: "Más información sobre \(topic)",
            ru: "Подробнее о \(topic)"
        )
    }
}
