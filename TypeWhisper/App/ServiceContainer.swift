import Foundation
import Combine
import os
import TypeWhisperModuleKit

/// Launch-phase signposts for Instruments. They appear in the Points of Interest
/// lane of the Time Profiler and App Launch templates.
///
/// Payloads are content-free: static names, plus the manifest id for per-plugin
/// intervals. Nothing is recorded unless a signpost-aware tool is capturing.
enum LaunchSignposts {
    static let signposter = OSSignposter(
        logHandle: OSLog(subsystem: AppConstants.loggerSubsystem, category: .pointsOfInterest)
    )

    @MainActor private static var launchState: OSSignpostIntervalState?
    @MainActor private static var firstIdleObserver: CFRunLoopObserver?

    /// Opens the whole-launch interval and closes it at the first time the main run
    /// loop is about to wait, marked by the `Launch.firstIdle` event. This can happen
    /// before the delayed initial window opens, so it is not a rendered-frame marker.
    @MainActor
    static func beginLaunch() {
        guard launchState == nil else { return }
        launchState = signposter.beginInterval("Launch")

        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            false,
            CFIndex.max
        ) { _, _ in
            MainActor.assumeIsolated {
                finishLaunch()
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        firstIdleObserver = observer
    }

    @MainActor
    private static func finishLaunch() {
        firstIdleObserver = nil
        signposter.emitEvent("Launch.firstIdle")
        if let launchState {
            signposter.endInterval("Launch", launchState)
        }
    }
}

@MainActor
final class ServiceContainer: ObservableObject {
    static let shared = ServiceContainer()

    // Services
    let managedPolicyService: ManagedPolicyService
    let managedUpdateCoordinator: ManagedUpdateCoordinator
    let launchAtLoginController: LaunchAtLoginPolicyController
    let modelManagerService: ModelManagerService
    let audioFileService: AudioFileService
    let audioRecordingService: AudioRecordingService
    let hotkeyService: HotkeyService
    let textInsertionService: TextInsertionService
    let historyService: HistoryService
    let historySyncPreferences: HistorySyncPreferences
    let historySearchIndexer: HistorySearchIndexer
    let askHistorySession: AskHistorySession
    let usageStatisticsService: UsageStatisticsService
    let recentTranscriptionStore: RecentTranscriptionStore
    let textDiffService: TextDiffService
    let profileService: ProfileService
    let workflowService: WorkflowService
    let translationService: AnyObject? // TranslationService (macOS 15+)
    let audioDuckingService: AudioDuckingService
    let mediaPlaybackService: MediaPlaybackService
    let dictionaryService: DictionaryService
    let dictionaryTrainingService: DictionaryTrainingService
    let targetAppCorrectionLearningService: TargetAppCorrectionLearningService
    /// Made on first use, so a launch without the contacts update builds nothing.
    lazy var contactsDictionaryImportService = ContactsDictionaryImportService(dictionaryService: dictionaryService)
    let snippetService: SnippetService
    let userDataSyncStore: TypeWhisperUserDataSyncStore
    let cloudFolderSyncController: CloudFolderSyncController
    let soundService: SoundService
    let audioDeviceService: AudioDeviceService
    let promptActionService: PromptActionService
    let promptProcessingService: PromptProcessingService
    let pluginManager: PluginManager
    let apiKeySyncService: APIKeySyncService
    let pluginRegistryService: PluginRegistryService
    let termPackRegistryService: TermPackRegistryService
    let localTermPackStore: LocalTermPackStore
    let widgetDataService: WidgetDataService
    let memoryService: MemoryService
    let appFormatterService: AppFormatterService
    let dictationPunctuationProfileStore: DictationPunctuationProfileStore
    let punctuationRulesLoader: PunctuationRulesLoader
    let punctuationStrategyResolver: PunctuationStrategyResolver
    let punctuationVerificationService: PunctuationVerificationService
    let audioRecorderService: AudioRecorderService
    let recorderFolderStore: RecorderFolderStore
    let watchFolderService: WatchFolderService
    let accessibilityAnnouncementService: AccessibilityAnnouncementService
    let speechFeedbackService: SpeechFeedbackService
    let errorLogService: ErrorLogService
    let licenseService: LicenseService
    let premiumAccountService: PremiumAccountService
    #if APPSTORE
    let appStorePremiumService: AppStorePremiumService
    #endif
    let supporterDiscordService: SupporterDiscordService
    let speakerTranscriptCoordinator: SpeakerTranscriptCoordinator
    let speakerVoiceProfileService: SpeakerVoiceProfileService
    let calendarMeetingCountdownModel: CalendarMeetingCountdownModel
    let calendarMeetingAutomationController: CalendarMeetingAutomationController
    let moduleRegistry: ModuleRegistry
    /// Erases and exports the data modules registered with the user's data.
    let moduleUserData: AppModuleUserDataLifecycle

    // HTTP API
    let httpServer: HTTPServer
    let apiServerViewModel: APIServerViewModel
    let remoteLinkServer: RemoteLinkServer
    let remoteLinkViewModel: RemoteLinkViewModel

    // ViewModels
    let fileTranscriptionViewModel: FileTranscriptionViewModel
    /// File transcription for the Speakers page: every file gets a speaker transcript.
    let speakerTranscriptionViewModel: FileTranscriptionViewModel
    let dictationRecoveryViewModel: DictationRecoveryViewModel
    let settingsViewModel: SettingsViewModel
    let dictationViewModel: DictationViewModel
    let historyViewModel: HistoryViewModel
    lazy var historyRetranscriptionService = HistoryRetranscriptionEnvironment.makeService(self)
    /// Made on first use, so the launch builds no panel.
    lazy var askHistoryPanelController = AskHistoryPanelController(
        session: askHistorySession,
        environment: AskHistoryPanelEnvironment(
            hasPremiumAccess: { [licenseService, premiumAccountService] in
                AskHistoryPremiumAccess.isGranted(
                    hasCommercialLicense: licenseService.hasCommercialLicense,
                    hasPremiumEntitlement: premiumAccountService.hasPremiumEntitlement
                )
            },
            cloudProviders: { [promptProcessingService] in promptProcessingService.historyCloudProviders() },
            prewarm: { [promptProcessingService] in promptProcessingService.prewarmWorkflowLLMProvider(providerOverride: nil) },
            openRecord: { id, seconds in
                HistoryViewModel.shared.requestOpenRecord(withID: id, at: seconds)
                ManagedAppWindowOpener.shared.open(id: "history")
            },
            openLanguageModelSettings: {
                SettingsNavigationCoordinator.shared.navigate(to: .workflows)
                ManagedAppWindowOpener.shared.open(id: "settings")
            },
            openPremium: { PremiumSettingsWindowManager.shared.present(.access) },
            isAllowedByPolicy: { [managedPolicyService] in
                ManagedAskHistoryPolicy.allowsAskHistory(managedPolicyService.current)
            },
            accessChanges: Publishers.Merge3(
                licenseService.objectWillChange.map { _ in () },
                premiumAccountService.objectWillChange.map { _ in () },
                managedPolicyService.objectWillChange.map { _ in () }
            )
            .eraseToAnyPublisher()
        )
    )
    let installedAppsViewModel: InstalledAppsViewModel
    let dictionaryViewModel: DictionaryViewModel
    let snippetsViewModel: SnippetsViewModel
    let homeViewModel: HomeViewModel
    let statisticsViewModel: StatisticsViewModel
    let audioRecorderViewModel: AudioRecorderViewModel
    let liveSubtitlesService: LiveSubtitlesService
    let watchFolderViewModel: WatchFolderViewModel

#if !APPSTORE
    private var siriPanelSubscription: AnyCancellable?
#endif
    private var managedPolicySubscription: AnyCancellable?
    /// Premium access as modules read it; plugins get a copy through `PremiumAccessSnapshotStore`.
    private let premiumAccessReading: AppPremiumAccessReading
    private var premiumAccessSubscription: AnyCancellable?
    private var recorderSpeakerFilesSubscription: AnyCancellable?

    private init() {
        // Managed preferences are read before any service that may consult them.
        managedPolicyService = ManagedPolicyService(
            source: AppConstants.isRunningTests ? EmptyManagedPolicySource() : ManagedPreferencesPolicySource(),
            snapshotStore: .shared
        )
        managedPolicyService.refresh()
        managedUpdateCoordinator = ManagedUpdateCoordinator(policyService: managedPolicyService)
        launchAtLoginController = LaunchAtLoginPolicyController(snapshot: managedPolicyService.current)

        // Services
        let inputActivationGuard = AudioInputDeviceActivationGuard()
        modelManagerService = ModelManagerService()
        audioFileService = AudioFileService()
        audioRecordingService = AudioRecordingService(
            inputActivationGuard: inputActivationGuard,
            recoveryAudioStore: DictationRecoveryAudioStore(
                retentionPolicy: DictationRecoveryRetentionPolicy.load(from: .standard)
            )
        )
        hotkeyService = HotkeyService()
        textInsertionService = TextInsertionService()
        let historyPreferences = HistorySyncPreferences()
        historySyncPreferences = historyPreferences
        historyService = HistoryService(
            historySyncPreferences: historyPreferences
        )
        usageStatisticsService = UsageStatisticsService()
        recentTranscriptionStore = RecentTranscriptionStore()
        textDiffService = TextDiffService()
        profileService = ProfileService()
        workflowService = WorkflowService()
        workflowService.onScreenContextWorkflowsAvailable = {
            // Asynchronous, so the system prompt never interrupts a save or app startup.
            DispatchQueue.main.async { ScreenContextService.requestPermissionIfNeeded() }
        }
        promptActionService = PromptActionService()
        #if canImport(Translation)
        if #available(macOS 15, *) {
            translationService = TranslationService()
        } else {
            translationService = nil
        }
        #else
        translationService = nil
        #endif
        audioDuckingService = AudioDuckingService()
        mediaPlaybackService = MediaPlaybackService()
        dictionaryService = DictionaryService()
        targetAppCorrectionLearningService = TargetAppCorrectionLearningService(
            textInsertionService: textInsertionService,
            textDiffService: textDiffService,
            dictionaryService: dictionaryService
        )
        snippetService = SnippetService()
        userDataSyncStore = TypeWhisperUserDataSyncStore(
            dictionaryService: dictionaryService,
            snippetService: snippetService,
            historyService: historyService,
            historySyncPreferences: historyPreferences
        )
        soundService = SoundService()
        audioDeviceService = AudioDeviceService(
            inputActivationGuard: inputActivationGuard
        )
        promptProcessingService = PromptProcessingService()
        pluginManager = PluginManager()
        apiKeySyncService = APIKeySyncService()
        pluginRegistryService = PluginRegistryService.debugRegistryBaseURL
            .map { PluginRegistryService(registryBaseURL: $0) } ?? PluginRegistryService()
        termPackRegistryService = TermPackRegistryService()
        localTermPackStore = LocalTermPackStore(
            directory: AppConstants.appSupportDirectory
                .appendingPathComponent(LocalTermPackStore.directoryName, isDirectory: true)
        )
        widgetDataService = WidgetDataService(
            historyService: historyService,
            usageStatisticsService: usageStatisticsService
        )
        memoryService = MemoryService(promptProcessingService: promptProcessingService)
        appFormatterService = AppFormatterService()
        dictationPunctuationProfileStore = DictationPunctuationProfileStore()
        punctuationRulesLoader = PunctuationRulesLoader()
        punctuationStrategyResolver = PunctuationStrategyResolver(profileStore: dictationPunctuationProfileStore)
        punctuationVerificationService = PunctuationVerificationService(rulesLoader: punctuationRulesLoader)
        recorderFolderStore = RecorderFolderStore()
        audioRecorderService = AudioRecorderService(
            inputActivationGuard: inputActivationGuard,
            folderStore: recorderFolderStore
        )
        promptProcessingService.memoryService = memoryService
        promptProcessingService.requiresHistoryConsent = true
        promptProcessingService.isHistoryAskAllowed = { [managedPolicyService] in
            // A profile change would reach the snapshot only on the next refresh, up to
            // 30 seconds later. A changed policy is also published, which stops the panel.
            ManagedAskHistoryPolicy.allowsAskHistoryNow(managedPolicyService)
        }
        promptProcessingService.modelManagerService = modelManagerService
        watchFolderService = WatchFolderService(audioFileService: audioFileService, modelManagerService: modelManagerService)
        accessibilityAnnouncementService = AccessibilityAnnouncementService()
        pluginRegistryService.accessibilityAnnouncementService = accessibilityAnnouncementService
        speechFeedbackService = SpeechFeedbackService()
        errorLogService = ErrorLogService()
        licenseService = LicenseService()
        premiumAccountService = AppConstants.isRunningTests
            ? PremiumAccountService(
                isSignedInOverride: false,
                automaticallyRefresh: false
            )
            : PremiumAccountService()
        #if !APPSTORE
        // A commercial license is enough; an account needs to be signed in with Premium.
        pluginRegistryService.premiumPluginDownloads = PluginRegistryService.PremiumPluginDownloads(
            hasAccess: { [licenseService, premiumAccountService] in
                licenseService.hasCommercialLicense
                    || (premiumAccountService.isSignedIn && premiumAccountService.hasPremiumEntitlement)
            },
            authorizedRequest: { [licenseService, premiumAccountService] url in
                if premiumAccountService.isSignedIn, premiumAccountService.hasPremiumEntitlement {
                    return premiumAccountService.authorizedDownloadRequest(for: url)
                }
                // Read from the Keychain only here, when a download starts.
                guard let proof = licenseService.commercialLicenseProofForAccountLink else { return nil }
                return premiumAccountService.licenseDownloadRequest(for: url, proof: proof)
            }
        )
        #endif
        #if APPSTORE
        appStorePremiumService = AppStorePremiumService(
            licenseService: licenseService,
            premiumAccountService: premiumAccountService
        )
        // The sync controller below reads Premium access while it starts.
        AppStorePremiumService.shared = appStorePremiumService
        #endif
        supporterDiscordService = SupporterDiscordService(licenseService: licenseService)
        cloudFolderSyncController = CloudFolderSyncController(
            premiumAccountService: premiumAccountService,
            syncStore: userDataSyncStore,
            historyService: historyService,
            historySyncPreferences: historyPreferences
        )

        // ViewModels (created before HTTP API so DictationViewModel is available)
        fileTranscriptionViewModel = FileTranscriptionViewModel(
            modelManager: modelManagerService,
            audioFileService: audioFileService,
            dictionaryService: dictionaryService,
            accessibilityAnnouncementService: accessibilityAnnouncementService
        )
        let recoveryViewModel = DictationRecoveryViewModel(
            audioRecordingService: audioRecordingService,
            modelManager: modelManagerService,
            historyService: historyService,
            audioFileService: audioFileService,
            usageStatisticsRecorder: usageStatisticsService,
            licenseService: licenseService,
            premiumAccountService: premiumAccountService
        )
        dictationRecoveryViewModel = recoveryViewModel
        settingsViewModel = SettingsViewModel(modelManager: modelManagerService)
        dictionaryTrainingService = DictionaryTrainingService(
            audioRecordingService: audioRecordingService,
            modelManager: modelManagerService,
            settingsViewModel: settingsViewModel,
            dictionaryService: dictionaryService
        )
        dictationViewModel = DictationViewModel(
            audioRecordingService: audioRecordingService,
            textInsertionService: textInsertionService,
            hotkeyService: hotkeyService,
            modelManager: modelManagerService,
            settingsViewModel: settingsViewModel,
            historyService: historyService,
            recentTranscriptionStore: recentTranscriptionStore,
            profileService: profileService,
            workflowService: workflowService,
            translationService: translationService,
            audioDuckingService: audioDuckingService,
            dictionaryService: dictionaryService,
            licenseService: licenseService,
            premiumAccountService: premiumAccountService,
            targetAppCorrectionLearningService: targetAppCorrectionLearningService,
            snippetService: snippetService,
            soundService: soundService,
            audioDeviceService: audioDeviceService,
            promptActionService: promptActionService,
            promptProcessingService: promptProcessingService,
            appFormatterService: appFormatterService,
            punctuationStrategyResolver: punctuationStrategyResolver,
            speechPunctuationService: SpeechPunctuationService(rulesLoader: punctuationRulesLoader),
            speechFeedbackService: speechFeedbackService,
            accessibilityAnnouncementService: accessibilityAnnouncementService,
            errorLogService: errorLogService,
            mediaPlaybackService: mediaPlaybackService,
            usageStatisticsRecorder: usageStatisticsService,
            recoveryFallbackConfigurationProvider: { [recoveryViewModel] primaryEngineId, task in
                recoveryViewModel.automaticFallbackConfiguration(
                    excluding: primaryEngineId,
                    task: task
                )
            },
            recoveryHedgeThresholdProvider: { [recoveryViewModel] in
                recoveryViewModel.automaticHedgeThreshold
            }
        )
        audioRecorderViewModel = AudioRecorderViewModel(
            recorderService: audioRecorderService,
            modelManager: modelManagerService,
            dictionaryService: dictionaryService,
            audioFileService: audioFileService,
            audioDeviceService: audioDeviceService,
            accessibilityAnnouncementService: accessibilityAnnouncementService
        )
        liveSubtitlesService = LiveSubtitlesService(modelManager: modelManagerService)
        liveSubtitlesService.observeRecorder(audioRecorderViewModel.$state.eraseToAnyPublisher())

#if !APPSTORE
        let siriPanel = SiriPanelMonitor.shared
        hotkeyService.microphoneSiriPanelRoute = { siriPanel.routeForPress() }
        hotkeyService.setMicrophoneSiriTapRoute { siriPanel.routeForTap() }
        hotkeyService.onBlockedMicrophoneSiriPress = { siriPanel.requestRefreshForBlockedPress() }
        hotkeyService.confirmMicrophoneSiriStart = { finish in
            // Hotkey actions are dispatched to main after the event tap returns.
            MainActor.assumeIsolated { siriPanel.confirmHiddenForTap(finish) }
        }
        siriPanelSubscription = hotkeyService.$microphoneKeyHoldForSiri
            .combineLatest(hotkeyService.$moduleActionHotkeysRevision)
            .map { [weak hotkeyService] enabled, _ in enabled && hotkeyService?.microphoneKeySlot == .toggle }
            .removeDuplicates()
            .sink { siriPanel.setEnabled($0) }
        dictationViewModel.configureMicrophoneKeySiri(otherAudioIsIdle: { [weak audioRecorderViewModel, weak liveSubtitlesService] in
            audioRecorderViewModel?.state == .idle && liveSubtitlesService?.isActive == false
        }, activate: { SiriMenuButton.activateIfAvailable(whileAllowed: $0) })
#endif
        let speakerCoordinator = SpeakerTranscriptCoordinator(
            historyService: historyService,
            providerSource: { PluginManager.shared?.speakerDiarizationProviders.first },
            premiumAccess: { [licenseService, premiumAccountService] in
                SpeakerWorkspacePremiumAccess.isGranted(
                    hasCommercialLicense: licenseService.hasCommercialLicense,
                    hasPremiumEntitlement: premiumAccountService.hasPremiumEntitlement
                )
            }
        )
        speakerCoordinator.observePremiumChanges([
            licenseService.objectWillChange.eraseToAnyPublisher(),
            premiumAccountService.objectWillChange.eraseToAnyPublisher(),
        ])
        let speechRegionDetector = SoundAnalysisSpeechRegionDetector()
        // Parakeet reports when each word is spoken and runs on this Mac, so
        // it gives timing whatever engine wrote the text. Nil when it can't run.
        let parakeetTimingPass: @MainActor (URL, String?) async throws -> TranscriptionResult? = {
            [audioFileService, modelManagerService, speechRegionDetector] url, language in
            let engineID = "parakeet"
            let log = Logger(subsystem: AppConstants.loggerSubsystem, category: "SpeakerTranscript")
            guard let engine = PluginManager.shared?.transcriptionEngine(for: engineID) else {
                log.info("Timing pass with Parakeet skipped: Parakeet is not installed")
                return nil
            }
            guard modelManagerService.canPrepareForTranscription(engine) else {
                log.info("Timing pass with Parakeet skipped: Parakeet has no model to load")
                return nil
            }
            // Engines store a code or a name ("de", "German").
            let language = SpeakerTranscriptBuilder.languageCode(from: language)
            let languages = engine.supportedLanguages
            if let language, !languages.isEmpty,
               !languages.contains(where: { language.hasPrefix($0) || $0.hasPrefix(language) }) {
                log.info("Timing pass with Parakeet skipped: Parakeet does not support \(language, privacy: .public)")
                return nil
            }
            let samples = try await audioFileService.loadAudioSamples(from: url)
            return try await speechRegionDetector.transcribingSpeechOnly(of: samples, logger: log) { speech in
                try await modelManagerService.transcribe(
                    audioSamples: speech,
                    languageSelection: language.map(LanguageSelection.exact) ?? .auto,
                    task: .transcribe,
                    engineOverrideId: engineID,
                    onProgress: { _ in true },
                    onSourceProgress: { _ in true }
                )
            }
        }
        speakerCoordinator.timingSource = {
            [audioFileService, modelManagerService, speechRegionDetector] url, language in
            let log = Logger(subsystem: AppConstants.loggerSubsystem, category: "SpeakerTranscript")
            // Engines such as Qwen3 return text without timestamps; the
            // selected engine would then return none a second time.
            do {
                if let result = try await parakeetTimingPass(url, language), !result.segments.isEmpty {
                    return result
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.info("Timing pass with Parakeet failed: \(error.localizedDescription, privacy: .public)")
            }
            let samples = try await audioFileService.loadAudioSamples(from: url)
            return try await speechRegionDetector.transcribingSpeechOnly(of: samples, logger: log) { speech in
                try await modelManagerService.transcribe(
                    audioSamples: speech,
                    languageSelection: language.map(LanguageSelection.exact) ?? .auto,
                    task: .transcribe,
                    onProgress: { _ in true },
                    onSourceProgress: { _ in true }
                )
            }
        }
        speakerCoordinator.wordTimingSource = { url, language in
            guard let result = try await parakeetTimingPass(url, language) else { return [] }
            // The words are matched to another engine's text, which may
            // punctuate differently.
            return result.words.compactMap { word in
                let text = word.text.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                return text.isEmpty ? nil : TranscriptionWord(text: text, start: word.start, end: word.end)
            }
        }
        speakerVoiceProfileService = SpeakerVoiceProfileService(
            store: VoiceProfileStore(),
            historyService: historyService,
            premiumAccess: { [speakerCoordinator] in speakerCoordinator.hasPremiumAccess }
        )
        speakerCoordinator.voices = speakerVoiceProfileService
        speakerTranscriptCoordinator = speakerCoordinator
        watchFolderService.speakerLabeler = { [speakerCoordinator] result, samples in
            try await speakerCoordinator.labelingSpeakers(in: result, samples: samples)
        }
        // One index for writing and searching, so a search sees the indexer's
        // last write and both share one connection.
        let historySearchIndex = HistorySearchIndex()
        // Modules read the index only while the indexer may fill it.
        let historySearchIndexIsEnabled: @MainActor () -> Bool = { [speakerCoordinator, managedPolicyService] in
            UserDefaults.standard.bool(forKey: UserDefaultsKeys.historySearchIndexEnabled)
                && speakerCoordinator.hasPremiumAccess
                && ManagedAskHistoryPolicy.allowsAskHistory(managedPolicyService.current)
        }
        let historySearchIndexer = HistorySearchIndexer(
            historyService: historyService,
            index: historySearchIndex,
            isEnabled: historySearchIndexIsEnabled,
            isBusy: { [dictationViewModel, audioRecorderViewModel] in
                let isDictating = switch dictationViewModel.state {
                case .recording, .processing, .inserting, .promptProcessing: true
                case .idle, .promptSelection, .error: false
                }
                return isDictating || audioRecorderViewModel.state != .idle || audioRecorderViewModel.isTranscribing
            }
        )
        self.historySearchIndexer = historySearchIndexer
        askHistorySession = AskHistorySession(
            index: historySearchIndex,
            retriever: HistoryRetriever(index: historySearchIndex, reader: historyService.searchRecordReader),
            service: promptProcessingService,
            prepareIndex: { [managedPolicyService] in
                guard ManagedAskHistoryPolicy.allowsAskHistory(managedPolicyService.current) else { return }
                // Ask keeps the index from its first use on.
                UserDefaults.standard.set(true, forKey: UserDefaultsKeys.historySearchIndexEnabled)
                await historySearchIndexer.reconcile()
                await historySearchIndexer.waitForQueuedWork()
            }
        )
        speakerTranscriptionViewModel = FileTranscriptionViewModel(
            modelManager: modelManagerService,
            audioFileService: audioFileService,
            dictionaryService: dictionaryService,
            detectsSpeakers: true,
            accessibilityAnnouncementService: accessibilityAnnouncementService
        )
        speakerTranscriptionViewModel.speakerRecordIntake = { [speakerCoordinator] in
            await speakerCoordinator.addRecording($0)
        }
        speakerTranscriptionViewModel.speakerRecordRemoval = { [speakerCoordinator, historyService] recordID in
            speakerCoordinator.cancel(recordID: recordID)
            historyService.deleteRecord(withID: recordID)
        }
        audioRecorderViewModel.speakerRecordIntake = { [speakerCoordinator] in
            await speakerCoordinator.addRecording($0)
        }
        audioRecorderViewModel.recorderTranscriptIntake = { [historyService] in
            historyService.saveRecorderTranscript($0)
        }
        audioRecorderViewModel.recorderTranscriptImport = { [historyService] in
            historyService.importRecorderTranscripts($0)
        }
        audioRecorderViewModel.addingRecorderSpeakers = { [speakerCoordinator] payload, waits in
            await speakerCoordinator.addingSpeakers(to: payload, waitsForDetection: waits)
        }
        // A transcript made again in History becomes the recording's own, so that
        // the speakers detected for it reach its files too.
        historyService.onTranscriptionVersionPromoted = { [weak audioRecorderViewModel] record in
            audioRecorderViewModel?.useHistoryTranscript(of: record)
        }
        // Text edited in History, and speakers named, merged, confirmed or detected
        // again, reach the files beside the recording and plugins that keep a copy
        // of its transcript. Speakers being detected write the files once they are done.
        recorderSpeakerFilesSubscription = historyService.changes.sink {
            [historyService, audioRecorderViewModel] change in
            guard case .upserted(let ids) = change else { return }
            // One fetch for the whole change: a synced or imported batch reports every record.
            for record in historyService.records(withIDs: Array(ids)) {
                guard record.source == .recorder,
                      let recordingID = record.recorderRecordingID,
                      record.speakerTranscriptState != .pending,
                      // A record without speakers of a recording that is not on this Mac,
                      // as one synced from another, has no files here to write.
                      record.speakerTranscriptState == .ready || record.audioFileName != nil
                        || record.recorderAudioAvailable else { continue }
                audioRecorderViewModel.refreshSpeakerTranscriptFiles(ofRecordingID: recordingID, title: record.appName)
            }
        }
        calendarMeetingCountdownModel = CalendarMeetingCountdownModel(
            hotkeyService: hotkeyService,
            onButtonAction: {
                ManagedAppReopenSuppression.shared.markBackgroundInteraction()
            }
        )
        calendarMeetingAutomationController = CalendarMeetingAutomationController(
            licenseService: licenseService,
            premiumAccountService: premiumAccountService,
            recorderViewModel: audioRecorderViewModel,
            dictationViewModel: dictationViewModel,
            countdownModel: calendarMeetingCountdownModel
        )


        // HTTP API
        let apiAuthenticator = LocalAPIAuthenticator()
        let router = APIRouter(
            authenticationProvider: apiAuthenticator.authenticationRequirement,
            tokenProvider: apiAuthenticator.currentToken
        )
        let settingsBackupService = SettingsBackupAutomationService(
            workflowService: workflowService,
            dictionaryService: dictionaryService,
            snippetService: snippetService,
            profileService: profileService,
            promptActionService: promptActionService,
            pluginManager: pluginManager,
            pluginRegistryService: pluginRegistryService,
            historyService: historyService,
            usageStatisticsService: usageStatisticsService,
            liveFieldTranscriptEnabledDidChange: { [dictationViewModel] enabled in
                dictationViewModel.liveFieldTranscriptEnabled = enabled
            },
            recoveryRetentionPolicyDidChange: { [audioRecordingService] policy in
                _ = audioRecordingService.updateRecoveryRetentionPolicy(policy)
            },
            cancellationBehaviorDidChange: { [dictationViewModel] behavior in
                dictationViewModel.cancellationBehavior = behavior
            },
            microphoneGainDidChange: { [dictationViewModel] mode, gainDB in
                dictationViewModel.microphoneGainMode = mode
                dictationViewModel.microphoneManualGainDB = gainDB
            },
            indicatorThemeDidChange: { [dictationViewModel] theme in
                dictationViewModel.indicatorTheme = theme
            },
            dictationRecoveryPreferencesDidChange: { [recoveryViewModel] in
                recoveryViewModel.reloadPreferencesFromDefaults()
            },
            hotkeysDidChange: { [dictationViewModel] in
                dictationViewModel.reloadHotkeysFromDefaults()
            }
        )
        let handlers = APIHandlers(
            modelManager: modelManagerService,
            audioFileService: audioFileService,
            translationService: translationService,
            historyService: historyService,
            workflowService: workflowService,
            dictionaryService: dictionaryService,
            dictationViewModel: dictationViewModel,
            audioRecorderViewModel: audioRecorderViewModel,
            audioDeviceService: audioDeviceService,
            settingsBackupService: settingsBackupService,
            speakerCoordinator: speakerTranscriptCoordinator,
            speakerVoices: speakerVoiceProfileService
        )
        handlers.register(on: router)
        TextProcessingAPI.live(
            promptProcessingService: promptProcessingService,
            workflowService: workflowService,
            workflowTextProcessor: WorkflowTextProcessingService(
                promptProcessingService: promptProcessingService,
                translationService: translationService,
                workflowService: workflowService,
                vocabularyProvider: { [dictionaryService] in dictionaryService.vocabularyForPrompt() }
            ),
            isRemoteWritingAllowed: { UserDefaults.standard.bool(forKey: UserDefaultsKeys.remoteLinkWritingAllowed) }
        ).register(on: router)
        httpServer = HTTPServer(router: router)
        apiServerViewModel = APIServerViewModel(httpServer: httpServer, apiAuthenticator: apiAuthenticator)
        remoteLinkServer = RemoteLinkServer(router: router)
        remoteLinkViewModel = RemoteLinkViewModel(
            server: remoteLinkServer,
            premiumAccess: { [licenseService, premiumAccountService] in
                CalendarMeetingPremiumAccess.isGranted(
                    hasCommercialLicense: licenseService.hasCommercialLicense,
                    hasPremiumEntitlement: premiumAccountService.hasPremiumEntitlement
                )
            }
        )
        remoteLinkViewModel.observePremiumChanges([
            licenseService.objectWillChange.eraseToAnyPublisher(),
            premiumAccountService.objectWillChange.eraseToAnyPublisher(),
        ])
        historyViewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: textDiffService,
            dictionaryService: dictionaryService,
            syncController: cloudFolderSyncController
        )
        historyViewModel.recorderFolders = { [audioRecorderService] in audioRecorderService.recordingsDirectories }
        historyViewModel.observeRecorderRecordings(audioRecorderViewModel.$recordings.dropFirst().map { _ in })
        installedAppsViewModel = InstalledAppsViewModel()
        dictionaryViewModel = DictionaryViewModel(
            dictionaryService: dictionaryService,
            licenseService: licenseService,
            premiumAccountService: premiumAccountService,
            termPackRegistryService: termPackRegistryService,
            localTermPackStore: localTermPackStore,
            selectedTranscriptionEngine: { [modelManagerService] in
                modelManagerService.selectedProviderId.flatMap {
                    PluginManager.shared?.transcriptionEngine(for: $0)
                }
            }
        )
        snippetsViewModel = SnippetsViewModel(snippetService: snippetService)
        homeViewModel = HomeViewModel(
            historyService: historyService,
            usageStatisticsService: usageStatisticsService
        )
        statisticsViewModel = StatisticsViewModel(
            usageStatisticsService: usageStatisticsService
        )
        watchFolderViewModel = WatchFolderViewModel(
            watchFolderService: watchFolderService,
            modelManager: modelManagerService
        )

        // The stub package, linked by default, has no modules.
        let moduleUserData = AppModuleUserDataLifecycle()
        #if APPSTORE
        let premiumAccessReading = AppPremiumAccessReading(
            appStorePremiumService: appStorePremiumService,
            licenseService: licenseService,
            premiumAccountService: premiumAccountService
        )
        #else
        let premiumAccessReading = AppPremiumAccessReading(
            licenseService: licenseService,
            premiumAccountService: premiumAccountService
        )
        #endif
        self.premiumAccessReading = premiumAccessReading
        self.moduleUserData = moduleUserData
        moduleRegistry = ModuleRegistry(host: AppModuleHost(
            historyReading: AppHistoryReading(historyService: historyService),
            historySearching: AppHistorySearching(
                index: historySearchIndex,
                isEnabled: historySearchIndexIsEnabled
            ) {
                UserDefaults.standard.set(true, forKey: UserDefaultsKeys.historySearchIndexEnabled)
                await historySearchIndexer.reconcile()
                await historySearchIndexer.waitForQueuedWork()
            },
            languageModelAnswering: AppLanguageModelAnswering(service: promptProcessingService),
            managedPolicyReading: AppModuleManagedPolicyReading(service: managedPolicyService),
            premiumAccessReading: premiumAccessReading,
            userDataLifecycle: moduleUserData,
            recordingSessionReading: AppRecordingSessionReading(recorder: audioRecorderViewModel),
            speakerTranscriptReading: AppSpeakerTranscriptReading(historyService: historyService) {
                [voiceStore = speakerVoiceProfileService.store] in voiceStore.profile(withID: $0)?.name
            }
        ))
        historyViewModel.setModuleSidebarGroups(moduleRegistry.contributions.historySidebarGroups)
        if !moduleRegistry.contributions.managedPolicyKeys.isEmpty {
            moduleRegistry.registerManagedPolicyKeys()
            managedPolicyService.refresh()
        }
        hotkeyService.registerModuleHotkeyActions(moduleRegistry.contributions.hotkeyActions.map(\.id))
        hotkeyService.onModuleHotkeyAction = { [moduleRegistry] id in
            MainActor.assumeIsolated { moduleRegistry.performHotkeyAction(withID: id) }
        }

        // Set shared references
        FileTranscriptionViewModel._shared = fileTranscriptionViewModel
        DictationRecoveryViewModel._shared = dictationRecoveryViewModel
        SettingsViewModel._shared = settingsViewModel
        DictationViewModel._shared = dictationViewModel
        APIServerViewModel._shared = apiServerViewModel
        RemoteLinkViewModel._shared = remoteLinkViewModel
        HistoryViewModel._shared = historyViewModel
        DictionaryViewModel._shared = dictionaryViewModel
        SnippetsViewModel._shared = snippetsViewModel
        HomeViewModel._shared = homeViewModel
        StatisticsViewModel._shared = statisticsViewModel
        AudioRecorderViewModel._shared = audioRecorderViewModel
        LiveSubtitlesService._shared = liveSubtitlesService
        WatchFolderViewModel._shared = watchFolderViewModel

        // License
        LicenseService.shared = licenseService
        SupporterDiscordService.shared = supporterDiscordService

        // Plugin system
        EventBus.shared = EventBus()
        PluginManager.shared = pluginManager
        PluginRegistryService.shared = pluginRegistryService
        TermPackRegistryService.shared = termPackRegistryService
        apiKeySyncService.pluginKeys = { [pluginManager] in pluginManager.syncablePluginKeys }
        apiKeySyncService.reloadPlugins = { [pluginManager] pluginIds in
            pluginManager.reloadCredentials(ofPluginIds: pluginIds)
        }

        modelManagerService.observePluginManager()
        promptProcessingService.observePluginManager()
        fileTranscriptionViewModel.observePluginManager()
        speakerTranscriptionViewModel.observePluginManager()
        dictationRecoveryViewModel.observePluginManager()
        settingsViewModel.observePluginManager()
        audioRecorderViewModel.observePluginManager()
        watchFolderViewModel.observePluginManager()
    }

    /// Applies policy effects that are not evaluated on use: the plugin restrictions, the login item
    /// and, for a changed managed license key, a new activation pass.
    private func applyManagedPolicy(_ snapshot: ManagedPolicySnapshot, previous: ManagedPolicySnapshot?) {
        // Runs before plugins are scanned at launch, so refused plugins never load.
        pluginManager.applyProviderPolicy(ManagedProviderPolicy(snapshot: snapshot))
        pluginManager.applySelectionPolicy(ManagedSelectionPolicy(snapshot: snapshot))
        if previous != nil {
            // At launch these run after the plugins are loaded.
            modelManagerService.restoreProviderSelection()
            promptProcessingService.applyRecommendedLlmPairIfNeeded()
            // At launch API key sync reads the policy right before plugins activate.
            apiKeySyncService.applyManagedPolicy(snapshot)
        }
        launchAtLoginController.apply(
            snapshot,
            setupCompleted: UserDefaults.standard.bool(forKey: UserDefaultsKeys.setupWizardCompleted)
        )
        #if !APPSTORE
        let key = ManagedPolicyKeys.managedLicenseKey
        if let previous, previous.enforced(key) != snapshot.enforced(key) {
            Task { await licenseService.validateIfNeeded() }
        }
        #endif
    }

    /// Copies the Premium access into the store plugins read, and tells them when it changed.
    private func publishPremiumAccessForPlugins() {
        let state = premiumAccessReading.current
        let changed = PremiumAccessSnapshotStore.shared.update(PremiumAccessSnapshotStore.Snapshot(
            hasPremiumAccess: state.hasPremiumAccess,
            hasCommercialLicense: state.hasCommercialLicense,
            signedAccountEntitlement: state.signedAccountEntitlement
        ))
        if changed {
            NotificationCenter.default.post(name: .typeWhisperPremiumAccessDidChange, object: nil)
        }
    }

    func initialize() async {
        guard !AppConstants.isRunningTests else { return }

        let signposter = LaunchSignposts.signposter
        let initializeState = signposter.beginInterval("Launch.initialize")
        defer { signposter.endInterval("Launch.initialize", initializeState) }

        managedPolicyService.startMonitoring()
        applyManagedPolicy(managedPolicyService.current, previous: nil)
        managedPolicySubscription = managedPolicyService.$current
            .dropFirst()
            .scan((ManagedPolicySnapshot?.none, managedPolicyService.current)) { ($0.1, $1) }
            .sink { [weak self] previous, current in
                self?.applyManagedPolicy(current, previous: previous)
            }

        #if APPSTORE
        // Listen for App Store transactions as early as possible.
        appStorePremiumService.start()
        #endif

        calendarMeetingAutomationController.initialize()
        historyService.failInterruptedSpeakerTranscripts()
        speakerVoiceProfileService.removeEmbeddingsOfDeletedRecordings()
        historySearchIndexer.checkAfterLaunch()

        #if APPSTORE
        DirectInsertionShortcut.start()
        #endif
        hotkeyService.setup()
        dictationViewModel.registerInitialTriggerHotkeys()
        usageStatisticsService.backfillFromHistoryIfNeeded {
            try historyService.allRecordsThrowing()
        }
        let retentionDays = UserDefaults.standard.integer(forKey: UserDefaultsKeys.historyRetentionDays)
        if retentionDays > 0 { historyService.purgeOldRecords(retentionDays: retentionDays) }

        if apiServerViewModel.isEnabled {
            apiServerViewModel.startServer()
        } else {
            // Removes discovery files that an earlier run left behind.
            apiServerViewModel.stopServer()
        }
        remoteLinkViewModel.startIfEnabled()

        pluginManager.setRuleNamesProvider { [weak self] in
            self?.workflowService.availableRuleNames ?? []
        }
        pluginManager.setWorkflowProvider { [weak self] in
            self?.workflowService.workflows.map(\.pluginWorkflowInfo) ?? []
        }
        // Plugins read their API key while they activate; with API key sync on it comes from
        // iCloud Keychain. Returns at once while sync is off.
        await apiKeySyncService.prepareForPluginActivation(policy: managedPolicyService.current)
        // Before the scan, so plugins read the current access while they activate.
        publishPremiumAccessForPlugins()
        premiumAccessSubscription = premiumAccessReading.observeChanges { [weak self] _ in
            self?.publishPremiumAccessForPlugins()
            // Updates of Premium-only plugins count only while this Mac can download them.
            self?.pluginRegistryService.updateAvailableUpdatesCount()
        }
        // Before the scan, so a plugin bundle cannot take an engine's identifier.
        pluginManager.registerModuleTranscriptionEngines(moduleRegistry.contributions.transcriptionEngines)
        pluginManager.scanAndLoadPlugins()
        apiKeySyncService.pluginsDidLoad()

        // Activation hydrates credentials and custom profiles before selection can settle.
        // Reconciliation also requests passive restore from the final selected engine.
        signposter.withIntervalSignpost("Launch.modelRestore") {
            modelManagerService.restoreProviderSelection()
        }
        audioRecorderViewModel.reconcileSelectionWithAvailablePlugins()
        watchFolderViewModel.reconcileSelectionWithAvailablePlugins()
        statisticsViewModel.refresh()

        // Validate LLM provider selection against loaded plugins
        promptProcessingService.validateSelectionAfterPluginLoad()

        pluginRegistryService.checkForUpdatesInBackground()

        // Start memory service
        memoryService.startListening()

        #if !APPSTORE
        // Validate license if needed
        await licenseService.validateIfNeeded()
        await licenseService.validateSupporterIfNeeded()
        await supporterDiscordService.refreshStatusIfNeeded()
        #endif

        if ContactsDictionaryImportService.isUpdateAtLaunchEnabled() {
            Task(priority: .utility) { [contactsDictionaryImportService] in
                await contactsDictionaryImportService.updateAtLaunch()
            }
        }

        // Auto-start watch folder if configured
        if UserDefaults.standard.bool(forKey: UserDefaultsKeys.watchFolderAutoStart),
           let bookmark = UserDefaults.standard.data(forKey: UserDefaultsKeys.watchFolderBookmark) {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope, bookmarkDataIsStale: &isStale) {
                watchFolderService.startWatching(folderURL: url)
            }
        }

    }
}
