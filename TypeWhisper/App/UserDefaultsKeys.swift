import Foundation

/// Central registry for all UserDefaults keys used throughout the app.
/// Prevents typo-induced bugs and makes keys discoverable via autocomplete.
enum UserDefaultsKeys {
    // MARK: - Dictation
    static let audioDuckingEnabled = "audioDuckingEnabled"
    static let audioDuckingLevel = "audioDuckingLevel"
    static let soundFeedbackEnabled = "soundFeedbackEnabled"
    /// Volume of TypeWhisper's sound cues, 0 to 1 (#1999). The system volume stays unchanged.
    static let soundFeedbackVolume = "soundFeedbackVolume"
    static let soundRecordingStarted = "soundRecordingStarted"
    static let soundTranscriptionSuccess = "soundTranscriptionSuccess"
    static let soundError = "soundError"
    static let indicatorStyle = "indicatorStyle"
    static let indicatorTheme = "indicatorTheme"
    static let indicatorHideAfterInsertion = "indicatorHideAfterInsertion"
    static let indicatorVisibleInScreenCaptures = "indicatorVisibleInScreenCaptures"
    static let indicatorTranscriptPreviewEnabled = "indicatorTranscriptPreviewEnabled"
    static let liveFieldTranscriptEnabled = "liveFieldTranscriptEnabled"
    static let indicatorTranscriptPreviewFontSizeOffset = "indicatorTranscriptPreviewFontSizeOffset"
    static let livePreviewEngineId = "livePreviewEngineId"
    static let preserveClipboard = "preserveClipboard"
    /// Bundle identifiers of terminals the user added to the built-in ones (#1974).
    static let terminalAppBundleIdentifiers = "terminalAppBundleIdentifiers"
    static let mediaPauseEnabled = "mediaPauseEnabled"
    static let dictationHotkeysPaused = "dictationHotkeysPaused"
    static let toggleDictationSilenceStopEnabled = "toggleDictationSilenceStopEnabled"
    static let toggleDictationSilenceStopDuration = "toggleDictationSilenceStopDuration"
    static let transcribeShortQuietClipsAggressively = "transcribeShortQuietClipsAggressively"
    /// Legacy Whisper Mode toggle. Still written for older builds and backups.
    static let microphoneBoostEnabled = "microphoneBoostEnabled"
    static let microphoneGainMode = "microphoneGainMode"
    static let microphoneManualGainDB = "microphoneManualGainDB"
    static let cancellationBehavior = "cancellationBehavior"
    // Legacy preference, retained for migration and old settings backups.
    static let requireSecondEscapeToCancelRecording = "requireSecondEscapeToCancelRecording"

    // MARK: - Hotkey (JSON-encoded UnifiedHotkey per slot, legacy mirror for first binding)
    static let hybridHotkey = "hybridHotkey"
    static let pttHotkey = "pttHotkey"
    static let toggleHotkey = "toggleHotkey"
    static let promptPaletteHotkey = "promptPaletteHotkey"
    static let recentTranscriptionsHotkey = "recentTranscriptionsHotkey"
    static let copyLastTranscriptionHotkey = "copyLastTranscriptionHotkey"
    static let pasteLastTranscriptionHotkey = "pasteLastTranscriptionHotkey"
    static let recorderToggleHotkey = "recorderToggleHotkey"
    static let undoLastDictationHotkey = "undoLastDictationHotkey"
    static let restoreRawTranscriptHotkey = "restoreRawTranscriptHotkey"
    static let correctLastDictationHotkey = "correctLastDictationHotkey"
    static let askHistoryHotkey = "askHistoryHotkey"
    /// Never written: modules' actions keep their shortcuts under `moduleActionHotkeysPrefix`.
    static let moduleActionHotkey = "moduleActionHotkey"

    // MARK: - Hotkeys (JSON-encoded [UnifiedHotkey] per slot)
    static let hybridHotkeys = "hybridHotkeys"
    static let pttHotkeys = "pttHotkeys"
    static let toggleHotkeys = "toggleHotkeys"
    static let promptPaletteHotkeys = "promptPaletteHotkeys"
    static let recentTranscriptionsHotkeys = "recentTranscriptionsHotkeys"
    static let copyLastTranscriptionHotkeys = "copyLastTranscriptionHotkeys"
    static let pasteLastTranscriptionHotkeys = "pasteLastTranscriptionHotkeys"
    static let recorderToggleHotkeys = "recorderToggleHotkeys"
    static let undoLastDictationHotkeys = "undoLastDictationHotkeys"
    static let restoreRawTranscriptHotkeys = "restoreRawTranscriptHotkeys"
    static let correctLastDictationHotkeys = "correctLastDictationHotkeys"
    static let askHistoryHotkeys = "askHistoryHotkeys"
    /// Never written, see `moduleActionHotkey`.
    static let moduleActionHotkeys = "moduleActionHotkeys"
    /// Followed by the identifier of a module's hotkey action: its `[UnifiedHotkey]`.
    static let moduleActionHotkeysPrefix = "moduleHotkeys."

    // MARK: - Model / Engine
    static let selectedEngine = "selectedEngine"
    /// The selected engine's id once it was seen to be local; see `ModelManagerService.restoreProviderSelection()`.
    static let selectedLocalEngine = "selectedLocalEngine"
    static let selectedModelId = "selectedModelId"
    static let loadedModelIds = "loadedModelIds"
    static let modelAutoUnloadSeconds = "modelAutoUnloadSeconds"

    // MARK: - Settings
    static let selectedLanguage = "selectedLanguage"
    static let selectedTask = "selectedTask"
    static let translationEnabled = "translationEnabled"
    static let translationTargetLanguage = "translationTargetLanguage"
    /// The workflow that replaced the translation setting, so a later backup import updates it.
    static let migratedTranslationWorkflowId = "migratedTranslationWorkflowId"
    static let preferredAppLanguage = "preferredAppLanguage"

    // MARK: - API Server
    static let apiServerEnabled = "apiServerEnabled"
    static let apiServerPort = "apiServerPort"
    static let apiServerRequiresAuthentication = "apiServerRequiresAuthentication"
    static let apiServerTokenRequirementNoticePending = "apiServerTokenRequirementNoticePending"
    static let browserExtensionConnected = "browserExtensionConnected"
    static let updateChannel = "updateChannel"

    // MARK: - Remote Link
    static let remoteLinkEnabled = "remoteLinkEnabled"
    static let remoteLinkServerID = "remoteLinkServerID"
    static let remoteLinkDevices = "remoteLinkDevices"
    static let remoteLinkWritingAllowed = "remoteLinkWritingAllowed"

    // MARK: - Audio Device
    static let selectedInputDeviceUID = "selectedInputDeviceUID"
    static let inputDevicePriorityList = "inputDevicePriorityList"
    static let airPodsInstantStartEnabled = "airPodsInstantStartEnabled"
    /// Keeps a built-in or wired/USB input running between dictations and prepends the last
    /// half second to the next recording. Default off; the macOS microphone indicator stays on.
    static let microphonePrerollEnabled = "microphonePrerollEnabled"

    // MARK: - Home / Setup
    static let setupWizardCompleted = "setupWizardCompleted"
    static let setupWizardCurrentStep = "setupWizardCurrentStep"
    /// Exact provider/model selections tested through the real dictation path.
    /// Older provider-only records cannot establish which model was tested.
    static let setupWizardTestedSelections = "setupWizardTestedSelections"
    /// Dev-tool launch mode that defers startup reads of privacy-protected app data.
    static let devPrivacyQuietMode = "devPrivacyQuietMode"

    // MARK: - Dictionary
    static let activatedTermPacks = "activatedTermPacks" // Legacy - kept for migration cleanup
    static let activatedTermPackStates = "activatedTermPackStates"
    static let termPackPreciseBoostingMigrated = "termPackPreciseBoostingMigrated"
    static let termPackEntryOverrides = "termPackEntryOverrides"
    static let termPackRegistryLastUpdateCheck = "termPackRegistryLastUpdateCheck"
    static let selectedIndustryPreset = "selectedIndustryPreset"
    static let dismissedDictionaryTermsSettingSuggestions = "dismissedDictionaryTermsSettingSuggestions"
    static let targetAppCorrectionLearningEnabled = "targetAppCorrectionLearningEnabled"
    static let targetAppCorrectionLearningLatestAttempt = "targetAppCorrectionLearningLatestAttempt"
    static let targetAppCorrectionLearningRequiredObservations = "targetAppCorrectionLearningRequiredObservations"
    static let targetAppCorrectionLearningPendingObservations = "targetAppCorrectionLearningPendingObservations"
    /// Contacts import (machine-local; intentionally not synced/exported).
    static let contactsDictionaryUpdateAtLaunch = "contactsDictionaryUpdateAtLaunch"
    static let contactsDictionaryIncludeCompanies = "contactsDictionaryIncludeCompanies"
    /// SHA-256 digests of the sync IDs of the names last read from Contacts, never the names.
    static let contactsDictionarySeenNameDigests = "contactsDictionarySeenNameDigests"

    // MARK: - Calendar Meeting Automation (machine-local; intentionally not synced/exported)
    static let calendarMeetingStartMode = "calendarMeetingStartMode"
    static let calendarMeetingAutoStopEnabled = "calendarMeetingAutoStopEnabled"
    /// Seconds the stop warning runs before an automatic stop; one of the configuration's choices.
    static let calendarMeetingAutoStopCountdownSeconds = "calendarMeetingAutoStopCountdownSeconds"
    /// Off records meetings without countdowns or the Recorder indicator (#1079). Default on.
    static let calendarMeetingShowsIndicator = "calendarMeetingShowsIndicator"
    static let calendarMeetingShowsNextInMenu = "calendarMeetingShowsNextInMenu"
    /// The user confirmed once to tell others before recording them.
    static let meetingRecordingNoticeConfirmed = "meetingRecordingNoticeConfirmed"
    /// The user confirmed once that recordings start without a question.
    static let automaticRecordingNoticeConfirmed = "automaticRecordingNoticeConfirmed"
    /// Name the user gave their own microphone speaker; empty means "Me".
    static let speakerOwnName = "speakerOwnName"
    static let calendarMeetingDetectAdHoc = "calendarMeetingDetectAdHoc"
    static let calendarMeetingConfirmSoloEvents = "calendarMeetingConfirmSoloEvents"
    static let calendarMeetingSelectedCalendarIDs = "calendarMeetingSelectedCalendarIDs"
    static let calendarMeetingCalendarSelectionInitialized = "calendarMeetingCalendarSelectionInitialized"
    static let calendarMeetingEnabledProviderIDs = "calendarMeetingEnabledProviderIDs"
    static let calendarMeetingKnownProviderIDs = "calendarMeetingKnownProviderIDs"
    static let calendarMeetingSuppressedOccurrenceDigests = "calendarMeetingSuppressedOccurrenceDigests"
    static let calendarMeetingReminderRequestDigests = "calendarMeetingReminderRequestDigests"
    static let calendarMeetingNotificationsConfigured = "calendarMeetingNotificationsConfigured"

    // MARK: - History
    static let historyEnabled = "historyEnabled"
    static let historyRetentionDays = "historyRetentionDays"
    /// Whether History's search index is kept. Off until a feature that searches it is used.
    static let historySearchIndexEnabled = "historySearchIndexEnabled"
    /// IDs of the cloud providers the user allowed Ask History to send excerpts to.
    static let askHistoryCloudConsents = "askHistoryCloudConsents"
    static let saveAudioWithHistory = "saveAudioWithHistory"
    /// Whether History's version comparison marks the words that differ. On by default.
    static let historyComparisonHighlightsDifferences = "historyComparisonHighlightsDifferences"

    // MARK: - Notch Indicator
    static let overlayPosition = "overlayPosition"
    static let notchIndicatorVisibility = "notchIndicatorVisibility"
    static let notchIndicatorLeftContent = "notchIndicatorLeftContent"
    static let notchIndicatorRightContent = "notchIndicatorRightContent"
    static let notchIndicatorDisplay = "notchIndicatorDisplay"

    // MARK: - Appearance
    static let showMenuBarIcon = "showMenuBarIcon"
    static let dockIconBehaviorWhenMenuBarHidden = "dockIconBehaviorWhenMenuBarHidden"
    static let menuBarIconHiddenAlertShown = "menuBarIconHiddenAlertShown"

    // MARK: - Memory
    static let memoryEnabled = "memoryEnabled"
    static let memoryExtractionProvider = "memoryExtractionProvider"
    static let memoryExtractionModel = "memoryExtractionModel"
    static let memoryMinTextLength = "memoryMinTextLength"
    static let memoryExtractionPrompt = "memoryExtractionPrompt"
    static let memoryCaptureScope = "memoryCaptureScope"

    // MARK: - Formatting
    static let appFormattingEnabled = "appFormattingEnabled"
    static let stripFinalPeriodFromStandaloneValuesEnabled = "stripFinalPeriodFromStandaloneValuesEnabled"
    static let greetingCommaRemovalEnabled = "greetingCommaRemovalEnabled"
    static let greetingLineBreaksEnabled = "greetingLineBreaksEnabled"
    static let automaticParagraphsEnabled = "automaticParagraphsEnabled"
    static let transcriptionNumberNormalizationEnabled = "transcriptionNumberNormalizationEnabled"
    static let transcriptionNumberNormalizationMinimumValue = "transcriptionNumberNormalizationMinimumValue"
    static let dictationPunctuationProfiles = "dictationPunctuationProfiles"

    // MARK: - Accessibility
    static let spokenFeedbackEnabled = "spokenFeedbackEnabled"
    static let spokenFeedbackProviderId = "spokenFeedbackProviderId"

    // MARK: - Plugin Registry
    static let pluginRegistryLastFetch = "pluginRegistryLastFetch"
    static let improveTypeWhisperCaptureEnabled = "plugin.com.typewhisper.improve.collectCorrections"

    // MARK: - Recorder
    static let recorderMicEnabled = "recorderMicEnabled"
    static let recorderSystemAudioEnabled = "recorderSystemAudioEnabled"
    static let recorderOutputFormat = "recorderOutputFormat"
    static let recorderTranscriptionEnabled = "recorderTranscriptionEnabled"
    static let recorderLivePreviewEnabled = "recorderLivePreviewEnabled"
    static let recorderTranscriptionEngine = "recorderTranscriptionEngine"
    static let recorderTranscriptionModel = "recorderTranscriptionModel"
    static let recorderTranscriptionLanguage = "recorderTranscriptionLanguage"
    /// The language the Recorder translates into, for engines with a choice of target.
    static let recorderTranslationTarget = "recorderTranslationTarget"
    // MARK: - Live Subtitles
    /// Whether subtitles start and stop with the Recorder.
    static let liveSubtitlesStartWithRecorder = "liveSubtitlesStartWithRecorder"
    /// Language code subtitles are translated into, "none", or absent for the system language.
    static let liveSubtitlesTargetLanguage = "liveSubtitlesTargetLanguage"
    /// Language code the others speak; absent lets the engine detect it.
    static let liveSubtitlesSpokenLanguage = "liveSubtitlesSpokenLanguage"
    /// Engine id for subtitles; absent for the default engine.
    static let liveSubtitlesEngine = "liveSubtitlesEngine"
    static let liveSubtitlesShowOriginal = "liveSubtitlesShowOriginal"
    /// Bottom-left corner of the subtitle bar, as `NSStringFromPoint`.
    static let liveSubtitlesPanelOrigin = "liveSubtitlesPanelOrigin"
    static let recorderMicDuckingMode = "recorderMicDuckingMode"
    static let recorderTrackMode = "recorderTrackMode"
    static let recorderDetectSpeakers = "recorderDetectSpeakers"
    /// Recording IDs that could not be written beside their recording, by audio path:
    /// `[String: String]`. A transcript made later still gets the ID.
    static let recorderUnsavedRecordingIDs = "recorderUnsavedRecordingIDs"
    /// Set once the transcripts of earlier recordings were added to History.
    static let recorderHistoryImportCompleted = "recorderHistoryImportCompleted"
    /// Security-scoped bookmark of the folder for new recordings; absent for the default folder.
    static let recorderFolderBookmark = "recorderFolderBookmark"
    static let recorderFolderPath = "recorderFolderPath"
    /// JSON list of folders recordings were saved to before, which the Recorder keeps listing.
    static let recorderEarlierFolders = "recorderEarlierFolders"
    static let calendarMeetingDetectSpeakers = "calendarMeetingDetectSpeakers"
    static let speakerStripCollapsed = "speakerStripCollapsed"

    // MARK: - File Transcription
    static let fileTranscriptionEngine = "fileTranscriptionEngine"
    static let fileTranscriptionModel = "fileTranscriptionModel"
    static let fileTranscriptionLanguage = "fileTranscriptionLanguage"
    static let fileTranscriptionTranslationTarget = "fileTranscriptionTranslationTarget"
    static let fileTranscriptionAutoSave = "fileTranscriptionAutoSave"
    static let fileTranscriptionAutoSaveFormat = "fileTranscriptionAutoSaveFormat"
    static let fileTranscriptionAutoSaveFolderBookmark = "fileTranscriptionAutoSaveFolderBookmark"

    // MARK: - Dictation Recovery
    static let dictationRecoveryEngine = "dictationRecoveryEngine"
    static let dictationRecoveryModel = "dictationRecoveryModel"
    static let dictationRecoveryLanguage = "dictationRecoveryLanguage"
    static let dictationRecoveryTranslationTarget = "dictationRecoveryTranslationTarget"
    static let dictationRecoveryAutomaticFallbackEnabled = "dictationRecoveryAutomaticFallbackEnabled"
    static let dictationRecoveryHedgeEnabled = "dictationRecoveryHedgeEnabled"
    static let dictationRecoveryHedgeThresholdSeconds = "dictationRecoveryHedgeThresholdSeconds"
    static let dictationRecoveryRetentionDays = "dictationRecoveryRetentionDays"

    // MARK: - Watch Folder
    static let watchFolderBookmark = "watchFolderBookmark"
    static let watchFolderOutputBookmark = "watchFolderOutputBookmark"
    static let watchFolderOutputFormat = "watchFolderOutputFormat"
    static let watchFolderDeleteSource = "watchFolderDeleteSource"
    static let watchFolderAutoStart = "watchFolderAutoStart"
    static let watchFolderDetectSpeakers = "watchFolderDetectSpeakers"
    static let watchFolderLanguage = "watchFolderLanguage"
    static let watchFolderEngine = "watchFolderEngine"
    static let watchFolderModel = "watchFolderModel"

    // MARK: - Workflows
    static let llmFallbackPriorityList = "llmFallbackPriorityList"
    // Legacy values retained solely as migration inputs for llmFallbackPriorityList.
    static let workflowDefaultLLMProviderId = "workflowDefaultLLMProviderId"
    static let workflowDefaultLLMCloudModel = "workflowDefaultLLMCloudModel"
    static let workflowShortTranscriptionMinimumWords = "workflowShortTranscriptionMinimumWords"

    // MARK: - Licensing
    static let managedLicenseKey = "ManagedLicenseKey"
    static let usageIntent = "usageIntent"
    static let userType = "userType"
    static let licenseStatus = "licenseStatus"
    static let licenseTier = "licenseTier"
    static let lastLicenseValidation = "lastLicenseValidation"
    static let licenseIsLifetime = "licenseIsLifetime"
    static let welcomeSheetShown = "welcomeSheetShown"
    static let workUsagePromptDismissed = "workUsagePromptDismissed"
    static let lastSeenReleaseFingerprint = "lastSeenReleaseFingerprint"
    static let lastAcknowledgedPostUpdatePromptRelease = "lastAcknowledgedPostUpdatePromptRelease"
    static let lastSeenWhatsNewContentVersion = "lastSeenWhatsNewContentVersion"
    static let iOSCompanionPromoCampaign = "iOSCompanionPromoCampaign"
    /// The Settings page a restart from Settings opens again; read once by the next launch.
    static let relaunchSettingsPage = "relaunchSettingsPage"

    // MARK: - Managed settings
    /// The login item state before an enforced `LaunchAtLogin` policy changed it; restored once
    /// the policy is removed.
    static let managedLaunchAtLoginRetainedState = "managedLaunchAtLoginRetainedState"
    /// The user's own Launch at Login choice in TypeWhisper. A recommendation never replaces it.
    static let launchAtLoginUserChoice = "launchAtLoginUserChoice"
    /// Set once a recommended `LaunchAtLogin` value has been applied to a new profile.
    static let managedLaunchAtLoginRecommendationApplied = "managedLaunchAtLoginRecommendationApplied"
    /// Engine provider ID → the model the user had selected before an enforced transcription pair
    /// changed it; restored once the pair is removed.
    static let managedTranscriptionModelRetention = "managedTranscriptionModelRetention"
    /// Set once a recommended transcription pair has become the initial selection.
    static let managedTranscriptionRecommendationApplied = "managedTranscriptionRecommendationApplied"
    /// Set once a recommended LLM pair has become the initial default language model.
    static let managedLlmRecommendationApplied = "managedLlmRecommendationApplied"

    // MARK: - Supporter
    static let supporterTier = "supporterTier"
    static let supporterStatus = "supporterStatus"
    static let lastSupporterValidation = "lastSupporterValidation"
    static let supporterDiscordClaimStatus = "supporterDiscordClaimStatus"
    static let supporterDiscordSessionId = "supporterDiscordSessionId"
}
