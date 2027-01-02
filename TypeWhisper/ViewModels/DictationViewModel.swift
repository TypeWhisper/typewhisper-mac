import AppKit
import ApplicationServices
import Foundation
import Combine
import os
import TypeWhisperPluginSDK

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "DictationViewModel")

private struct CorrectionContributionContext: Sendable {
    let language: String?
    let engineId: String
    let modelId: String?
}

struct DictationSessionTranscription: Sendable, Equatable {
    var text: String
    let rawText: String
    let timestamp: Date
    let appName: String?
    let appBundleIdentifier: String?
    let appURL: String?
    let duration: Double
    let language: String?
    let engine: String
    let model: String?
    var wordsCount: Int
}

struct DictationSessionSnapshot: Sendable, Equatable {
    enum Status: String, Sendable {
        case recording
        case processing
        case completed
        case failed
    }

    let id: UUID
    let status: Status
    let transcription: DictationSessionTranscription?
    let error: String?
}

struct DictationInsertionCompletion: Sendable, Equatable {
    let id: UUID
    let providerId: String
    let modelId: String?
}

@MainActor
enum DictationLanguageResolver {
    static func resolve(
        workflow: Workflow?,
        globalLanguageSelection: LanguageSelection
    ) -> LanguageSelection {
        if let workflow {
            let workflowSelection = workflow.inputLanguageSelection
            if workflowSelection != .inheritGlobal {
                return workflowSelection
            }
        }

        return globalLanguageSelection
    }
}

@MainActor
enum DictationTranscriptionOverrideResolver {
    static func engineId(for workflow: Workflow?) -> String? {
        guard workflow?.template == .dictation else { return nil }
        return trimmed(workflow?.behavior.transcriptionEngineId)
    }

    static func modelId(for workflow: Workflow?) -> String? {
        guard engineId(for: workflow) != nil else { return nil }
        return trimmed(workflow?.behavior.transcriptionModelId)
    }

    private static func trimmed(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
}

enum AutomaticRecoveryFallbackErrorPolicy {
    static func shouldAttempt(after error: Error, taskIsCancelled: Bool = Task.isCancelled) -> Bool {
        guard !(error is CancellationError), !taskIsCancelled else { return false }

        if let pluginError = error as? PluginTranscriptionError {
            switch pluginError {
            case .fileTooLarge:
                return false
            case .notConfigured,
                 .noModelSelected,
                 .invalidApiKey,
                 .rateLimited,
                 .apiError(_),
                 .networkError(_):
                return true
            }
        }

        if let transcriptionError = error as? TranscriptionEngineError {
            switch transcriptionError {
            case .noEngineSelected,
                 .engineUnavailable(_, _),
                 // The recovery engine is checked against the managed settings in turn.
                 .managedPolicyRefused(_, _),
                 .modelNotLoaded,
                 .appleSpeechModelNotLoaded,
                 .transcriptionFailed(_),
                 .modelLoadFailed(_),
                 .modelDownloadFailed(_),
                 // The fallback engine may offer the saved language.
                 .languageNotOffered(_, _, _):
                return true
            }
        }

        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }

        return false
    }
}

/// Orchestrates the dictation flow: recording → transcription → text insertion.
@MainActor
final class DictationViewModel: ObservableObject {
    typealias RecoveryFallbackConfigurationProvider = @MainActor (
        _ primaryEngineId: String?,
        _ task: TranscriptionTask
    ) -> DictationRecoveryFallbackConfiguration?
    typealias RecoveryFallbackRunner = @MainActor (
        _ samples: [Float],
        _ languageSelection: LanguageSelection,
        _ task: TranscriptionTask,
        _ configuration: DictationRecoveryFallbackConfiguration,
        _ prompt: String?,
        _ dictionaryTermHints: [PluginDictionaryTermHint],
        _ normalizeNumbers: Bool?
    ) async throws -> TranscriptionResult
    typealias RecoveryHedgeThresholdProvider = @MainActor () -> TimeInterval?
    /// Upper bound, in seconds, on the whole final-transcription phase (primary,
    /// hedge, and sequential fallback together) for a recording of the given
    /// duration. `nil` disables the bound.
    typealias TranscriptionDeadlineProvider = @MainActor (_ audioDurationSeconds: TimeInterval) -> TimeInterval?
    /// Waits until the primary engine's model is loaded, before the final transcription's
    /// deadline starts.
    typealias PrimaryModelLoadWaiter = @MainActor (
        _ engineOverrideId: String?,
        _ cloudModelOverride: String?
    ) async throws -> Void
    typealias PrimaryTranscriptionRunner = @MainActor (
        _ samples: [Float],
        _ languageSelection: LanguageSelection,
        _ task: TranscriptionTask,
        _ engineOverrideId: String?,
        _ cloudModelOverride: String?,
        _ prompt: String?,
        _ dictionaryTermHints: [PluginDictionaryTermHint],
        _ normalizeNumbers: Bool?
    ) async throws -> TranscriptionResult

    private struct FinalTranscriptionOutput: Sendable {
        let result: TranscriptionResult
        let modelId: String?
        let modelDisplayName: String?
        let usedRecoveryFallback: Bool
    }

    struct AutomaticRecoveryFallbackFailure: LocalizedError {
        let primaryError: Error
        let fallbackDescription: String

        var errorDescription: String? {
            let primaryDescription = primaryError.localizedDescription
            return localizedAppText(
                "Primary transcription failed: \(primaryDescription). Recovery fallback failed: \(fallbackDescription)",
                de: "Primäre Transkription fehlgeschlagen: \(primaryDescription). Recovery-Fallback fehlgeschlagen: \(fallbackDescription)",
                es: "Falló la transcripción principal: \(primaryDescription). Falló el respaldo de recuperación: \(fallbackDescription)",
                ru: "Ошибка основного распознавания: \(primaryDescription). Ошибка резервного распознавания: \(fallbackDescription)"
            )
        }
    }

    struct TranscriptionDeadlineExceeded: LocalizedError, Equatable {
        let seconds: TimeInterval

        // Describes the timeout only. Whether a recovery recording exists is
        // decided by the failure path (retention policy, file move), which
        // appends the recovery confirmation and action itself when one does.
        var errorDescription: String? {
            let rounded = Int(seconds.rounded())
            return localizedAppText(
                "Transcription timed out after \(rounded) seconds.",
                de: "Die Transkription hat nach \(rounded) Sekunden das Zeitlimit überschritten.",
                es: "Se agotó el tiempo de espera de la transcripción después de \(rounded) segundos.",
                ru: "Время ожидания расшифровки истекло (\(rounded) с)."
            )
        }
    }

    /// Default final-transcription bound: a minute of headroom plus the
    /// recording's own length, so long recordings on slow local engines are not
    /// cut off while a hung cloud request can never pin the app in "Transcribing".
    nonisolated static func defaultTranscriptionDeadline(forAudioDuration duration: TimeInterval) -> TimeInterval {
        60 + max(0, duration)
    }

    nonisolated(unsafe) static var _shared: DictationViewModel?
    static var shared: DictationViewModel {
        guard let instance = _shared else {
            fatalError("DictationViewModel not initialized")
        }
        return instance
    }

    enum State: Equatable {
        case idle
        case recording
        case processing
        case inserting
        case promptSelection(String)    // text ready, user picks a prompt
        case promptProcessing(String)   // prompt name, LLM running
        case error(String)
    }

    /// A failed dictation as the menu bar shows it: the message and, for setup
    /// problems, the Settings page that fixes them.
    struct ErrorSummary: Equatable {
        let message: String
        let settingsTab: SettingsTab?
    }

    private enum CancelWarningTarget {
        case recording
        case processing
    }

    private enum ActionFeedbackAction {
        case undoLearnedCorrections([LearnedDictionaryCorrection])
        case openDictationRecovery
        case openSettings(SettingsTab)
        case insertUndeliveredTranscript(UndeliveredTranscript)

        /// The Settings page the menu bar offers for this error, if the action opens one.
        var settingsTab: SettingsTab? {
            switch self {
            case .openSettings(let tab):
                tab
            case .openDictationRecovery:
                .dictationRecovery
            case .undoLearnedCorrections, .insertUndeliveredTranscript:
                nil
            }
        }

        var title: String {
            switch self {
            case .undoLearnedCorrections:
                String(localized: "Undo")
            case .openDictationRecovery:
                String(localized: "Open Recovery")
            case .openSettings:
                String(localized: "Open Settings")
            case .insertUndeliveredTranscript:
                String(localized: "Insert")
            }
        }
    }

    /// A dictation whose text was inserted, for the bookkeeping that follows the insertion.
    private struct CompletedDictationInsertion {
        /// `dictationInsertionGeneration` when the text was inserted.
        let generation: Int
        /// `dictationRecordingGeneration` when the text was inserted.
        let recordingGeneration: Int
        let completion: DictationInsertionCompletion
        let rawTranscript: String
        let insertedText: String
        let appName: String?
        let bundleIdentifier: String?
        /// False for text left on the clipboard: it is not inserted until the user pastes it.
        let emitsTextInserted: Bool
    }

    /// A finished transcript that did not reach a text field. The indicator offers to insert it
    /// into the field the user focuses next.
    private struct UndeliveredTranscript {
        enum Reason {
            case noTextField
            case textFieldChanged
        }

        let text: String
        let rawTranscript: String
        let outputFormat: String?
        let reason: Reason
        /// Recorded as the latest successful dictation once Insert lands.
        let completion: DictationInsertionCompletion

        func with(reason: Reason) -> UndeliveredTranscript {
            UndeliveredTranscript(
                text: text,
                rawTranscript: rawTranscript,
                outputFormat: outputFormat,
                reason: reason,
                completion: completion
            )
        }

        func with(text: String) -> UndeliveredTranscript {
            UndeliveredTranscript(
                text: text,
                rawTranscript: rawTranscript,
                outputFormat: outputFormat,
                reason: reason,
                completion: completion
            )
        }
    }

    /// Long enough to focus another text field before clicking Insert. Hovering pauses it.
    static let undeliveredTranscriptFeedbackDuration: TimeInterval = 30

    private struct PendingHotkeyDictationStart {
        let forcedWorkflowId: UUID?
        let requestUptimeNanoseconds: UInt64
    }

    // Sample the preference after insertion. The wizard and API still see the full inserting interval.
    private(set) var hideIndicatorAfterInsertion = false

    @Published var state: State = .idle {
        didSet {
#if !APPSTORE
            showingCompletedDictationFeedbackForSiri = false
#endif
            if state != .inserting { hideIndicatorAfterInsertion = false }
            refreshCancellationAvailability()
            updateSubmitOnEnterAvailability()
            clearCancelWarningIfStateNoLongerMatches()
            clearRejectedShortcutWarningIfStateNoLongerMatches()
            if state != .recording, state != .processing {
                modelManager.endDictationModelPrewarm()
            }
        }
    }
    /// Only the indicator's recording dot and waveform observe the input level, so a
    /// level update at about 30 Hz does not re-render every view of this view model.
    let indicatorLevelMeter = IndicatorLevelMeter()
    var audioLevel: Float {
        get { indicatorLevelMeter.level }
        set { indicatorLevelMeter.update(newValue) }
    }
    @Published var recordingDuration: TimeInterval = 0
    @Published var hotkeyMode: HotkeyService.HotkeyMode?
    @Published var partialText: String = ""
    @Published var isStreaming: Bool = false
    @Published private(set) var externalStreamingDisplayCount: Int = 0
    @Published var audioDuckingEnabled: Bool {
        didSet { UserDefaults.standard.set(audioDuckingEnabled, forKey: UserDefaultsKeys.audioDuckingEnabled) }
    }
    @Published var audioDuckingLevel: Double {
        didSet { UserDefaults.standard.set(audioDuckingLevel, forKey: UserDefaultsKeys.audioDuckingLevel) }
    }
    @Published var soundFeedbackEnabled: Bool {
        didSet { UserDefaults.standard.set(soundFeedbackEnabled, forKey: UserDefaultsKeys.soundFeedbackEnabled) }
    }
    @Published var soundFeedbackVolume: Double {
        didSet { UserDefaults.standard.set(soundFeedbackVolume, forKey: UserDefaultsKeys.soundFeedbackVolume) }
    }
    @Published var indicatorTranscriptPreviewEnabled: Bool {
        didSet { Self.persistIndicatorTranscriptPreviewEnabled(indicatorTranscriptPreviewEnabled) }
    }
    @Published var liveFieldTranscriptEnabled: Bool {
        didSet { Self.persistLiveFieldTranscriptEnabled(liveFieldTranscriptEnabled) }
    }
    @Published var indicatorVisibleInScreenCaptures: Bool {
        didSet { Self.persistIndicatorVisibleInScreenCaptures(indicatorVisibleInScreenCaptures) }
    }
    /// Engine override for the live transcript preview only. `nil` = follow the
    /// dictation engine (prior behavior). Lets the preview run a fast local
    /// streaming engine while the final transcription uses a cloud engine.
    @Published var livePreviewEngineId: String? {
        didSet { Self.persistLivePreviewEngineId(livePreviewEngineId) }
    }
    @Published var indicatorTranscriptPreviewFontSizeOffset: Int {
        didSet {
            let clampedOffset = Self.clampedIndicatorTranscriptPreviewFontSizeOffset(indicatorTranscriptPreviewFontSizeOffset)
            if clampedOffset != indicatorTranscriptPreviewFontSizeOffset {
                indicatorTranscriptPreviewFontSizeOffset = clampedOffset
                return
            }

            Self.persistIndicatorTranscriptPreviewFontSizeOffset(clampedOffset)
        }
    }
    @Published var preserveClipboard: Bool {
        didSet { UserDefaults.standard.set(preserveClipboard, forKey: UserDefaultsKeys.preserveClipboard) }
    }
    @Published var mediaPauseEnabled: Bool {
        didSet { UserDefaults.standard.set(mediaPauseEnabled, forKey: UserDefaultsKeys.mediaPauseEnabled) }
    }
    @Published var transcribeShortQuietClipsAggressively: Bool {
        didSet { Self.persistTranscribeShortQuietClipsAggressively(transcribeShortQuietClipsAggressively) }
    }
    @Published var cancellationBehavior: CancellationBehavior {
        didSet {
            Self.persistCancellationBehavior(cancellationBehavior)
            refreshCancellationAvailability()
            // A Double-mode cancel warning must not survive the switch to
            // Disabled: Escape can't cancel anymore, so the "press Esc again"
            // indicator would lie.
            if cancellationBehavior == .disabled {
                clearCancelWarning()
            }
        }
    }
    @Published var microphoneGainMode: MicrophoneGainMode {
        didSet {
            Self.persistMicrophoneGainMode(microphoneGainMode)
            applyEffectiveMicrophoneGainToAudioServices()
        }
    }
    @Published var microphoneManualGainDB: Double {
        didSet {
            // Assigning inside didSet does not run the observer again, so continue below.
            let clamped = MicrophoneGainSetting.clampedGainDB(microphoneManualGainDB)
            if clamped != microphoneManualGainDB {
                microphoneManualGainDB = clamped
            }
            Self.persistMicrophoneManualGainDB(microphoneManualGainDB)
            applyEffectiveMicrophoneGainToAudioServices()
        }
    }
    @Published var spokenFeedbackEnabled: Bool {
        didSet { speechFeedbackService.spokenFeedbackEnabled = spokenFeedbackEnabled }
    }
    /// Ends a toggle-mode dictation after sustained silence once speech was heard (#1023).
    @Published var toggleSilenceStopEnabled: Bool {
        didSet {
            Self.persistToggleSilenceStopEnabled(toggleSilenceStopEnabled)
            // Turning it off also ends the watch and the countdown of a running recording.
            if !toggleSilenceStopEnabled {
                stopSilenceEndpointMonitor()
            }
        }
    }
    /// Seconds of silence after speech that end a toggle dictation. Applies from the next recording.
    @Published var toggleSilenceStopDuration: TimeInterval {
        didSet {
            let clampedDuration = DictationSilenceEndpointDetector.clampedSilenceDuration(toggleSilenceStopDuration)
            // Assigning inside didSet does not run didSet again, so persist here in both cases.
            if clampedDuration != toggleSilenceStopDuration {
                toggleSilenceStopDuration = clampedDuration
            }
            Self.persistToggleSilenceStopDuration(clampedDuration)
        }
    }
    @Published private(set) var lastTranscribedText: String?
    @Published private(set) var lastTranscriptionLanguage: String?
    /// Updated only by the completed text-insertion path, never by indicator feedback.
    @Published private(set) var lastSuccessfulDictationInsertion: DictationInsertionCompletion?
    @Published var hotkeyLabelsVersion = 0
    var hybridHotkeyLabel: String { Self.loadHotkeyLabel(for: .hybrid) }
    var pttHotkeyLabel: String { Self.loadHotkeyLabel(for: .pushToTalk) }
    var toggleHotkeyLabel: String { Self.loadHotkeyLabel(for: .toggle) }
    var promptPaletteHotkeyLabel: String { Self.loadHotkeyLabel(for: .promptPalette) }
    var recentTranscriptionsHotkeyLabel: String { Self.loadHotkeyLabel(for: .recentTranscriptions) }
    var copyLastTranscriptionHotkeyLabel: String { Self.loadHotkeyLabel(for: .copyLastTranscription) }
    var pasteLastTranscriptionHotkeyLabel: String { Self.loadHotkeyLabel(for: .pasteLastTranscription) }
    var recorderToggleHotkeyLabel: String { Self.loadHotkeyLabel(for: .recorderToggle) }
    var undoLastDictationHotkeyLabel: String { Self.loadHotkeyLabel(for: .undoLastDictation) }
    var restoreRawTranscriptHotkeyLabel: String { Self.loadHotkeyLabel(for: .restoreRawTranscript) }
    var correctLastDictationHotkeyLabel: String { Self.loadHotkeyLabel(for: .correctLastDictation) }
    var askHistoryHotkeyLabel: String { Self.loadHotkeyLabel(for: .askHistory) }
    @Published var activeRuleName: String?
    @Published var activeRuleReasonLabel: String?
    @Published var activeRuleExplanation: String?
    @Published var processingPhase: String?
    @Published private(set) var isModelLoading = false
    @Published private(set) var isRecordingInputReady = false
    /// The running recording has delivered only digital silence so far: a muted microphone
    /// or a dead input stream. Shown while recording instead of only after the stop (#1606).
    @Published private(set) var isRecordingInputSilent = false
    /// Whole seconds until silence ends the toggle recording, nil outside that countdown (#1023).
    @Published private(set) var silenceStopCountdownSeconds: Int?
    @Published var actionFeedbackMessage: String? {
        didSet { refreshFeedbackEscape() }
    }
    @Published var actionFeedbackIcon: String?
    @Published var actionFeedbackIsError: Bool = false
    @Published private(set) var actionFeedbackActionTitle: String?
    @Published private(set) var actionFeedbackRemainingFraction: Double = 0
    @Published private(set) var actionFeedbackIsPaused = false
    /// Kept after the indicator feedback has faded, until the next dictation starts
    /// or the user acts on it from the menu bar.
    @Published private(set) var lastDictationError: ErrorSummary?
    @Published private var isProcessingStandaloneWorkflow = false {
        didSet { refreshFeedbackEscape() }
    }
    @Published var activeAppIcon: NSImage?
    private var actionDisplayDuration: TimeInterval = 3.5
    private let indicatorFeedbackLifetime = IndicatorFeedbackLifetime()
    /// Whether an indicator panel is on screen. A banner can stay hidden, with the indicator set
    /// to Never or over a fullscreen app, and must not take Escape from that app then.
    var isIndicatorOnScreen: () -> Bool = { false } {
        didSet { refreshFeedbackEscape() }
    }
    private var actionFeedbackAction: ActionFeedbackAction?
    private var isInsertingUndeliveredTranscript = false {
        didSet { refreshFeedbackEscape() }
    }
    /// Counts dictation insertions, so a paste verification that finishes after a later
    /// insertion leaves that insertion's undo snapshot and feedback alone.
    private var dictationInsertionGeneration = 0
    /// Counts recording starts, so a paste that turns out to have missed does not offer its
    /// transcript again once another dictation started, even one that was cancelled.
    private var dictationRecordingGeneration = 0
    /// The latest `finishDictationInsertion` run, for tests.
    private var deferredInsertionFinish: Task<Void, Never>?
    /// The Insert offer the latest deferred paste verification shows if the paste missed. A
    /// correction made while the verification runs updates it.
    private var deferredUndeliveredTranscript: UndeliveredTranscript?

    @Published var indicatorStyle: IndicatorStyle {
        didSet { Self.persistIndicatorStyle(indicatorStyle) }
    }

    @Published var indicatorTheme: IndicatorTheme {
        didSet { Self.persistIndicatorTheme(indicatorTheme) }
    }

    @Published var notchIndicatorVisibility: NotchIndicatorVisibility {
        didSet { UserDefaults.standard.set(notchIndicatorVisibility.rawValue, forKey: UserDefaultsKeys.notchIndicatorVisibility) }
    }

    @Published var notchIndicatorLeftContent: NotchIndicatorContent {
        didSet { UserDefaults.standard.set(notchIndicatorLeftContent.rawValue, forKey: UserDefaultsKeys.notchIndicatorLeftContent) }
    }

    @Published var notchIndicatorRightContent: NotchIndicatorContent {
        didSet { UserDefaults.standard.set(notchIndicatorRightContent.rawValue, forKey: UserDefaultsKeys.notchIndicatorRightContent) }
    }

    @Published var notchIndicatorDisplay: NotchIndicatorDisplay {
        didSet { UserDefaults.standard.set(notchIndicatorDisplay.rawValue, forKey: UserDefaultsKeys.notchIndicatorDisplay) }
    }

    @Published var overlayPosition: OverlayPosition {
        didSet { UserDefaults.standard.set(overlayPosition.rawValue, forKey: UserDefaultsKeys.overlayPosition) }
    }

    private let audioRecordingService: AudioRecordingService
    private let textInsertionService: TextInsertionService
    private let hotkeyService: HotkeyService
    private let modelManager: ModelManagerService
    private let settingsViewModel: SettingsViewModel
    private let historyService: HistoryService
    private let usageStatisticsRecorder: UsageStatisticsRecording?
    private let recentTranscriptionStore: RecentTranscriptionStore
    private let profileService: ProfileService
    private let workflowService: WorkflowService
    private let translationService: AnyObject? // TranslationService (macOS 15+)
    private let audioDuckingService: AudioDuckingService
    private let dictionaryService: DictionaryService
    private let licenseService: LicenseService?
    private let premiumAccountService: PremiumAccountService?
    private let targetAppCorrectionLearningService: TargetAppCorrectionLearningService
    private let snippetService: SnippetService
    private let soundService: SoundService
    private let audioDeviceService: AudioDeviceService
    private let promptActionService: PromptActionService
    private let promptProcessingService: PromptProcessingService
    private let workflowTextProcessingService: WorkflowTextProcessingService
    private let speechFeedbackService: SpeechFeedbackService
    private let accessibilityAnnouncementService: AccessibilityAnnouncementService
    private let errorLogService: ErrorLogService
    private let mediaPlaybackService: MediaPlaybackService
    private let postProcessingPipeline: PostProcessingPipeline
    private let recoveryFallbackConfigurationProvider: RecoveryFallbackConfigurationProvider
    private let recoveryFallbackRunner: RecoveryFallbackRunner
    private let recoveryHedgeThresholdProvider: RecoveryHedgeThresholdProvider
    private let transcriptionDeadlineProvider: TranscriptionDeadlineProvider
    private let primaryTranscriptionRunner: PrimaryTranscriptionRunner
    private let primaryModelLoadWaiter: PrimaryModelLoadWaiter
    private var matchedWorkflow: Workflow?
    private var activeWorkflowMatch: WorkflowMatchResult?
    private var forcedWorkflowId: UUID?
    private var capturedActiveApp: (name: String?, bundleId: String?, url: String?)?
    private var capturedSelectedText: String?
    /// Text read from the target window at recording start, for workflows with screen context.
    private var screenContextTask: Task<String?, Never>?
    /// Reads the target window's text. Tests replace it so no real screen is captured.
    var screenContextCapture: @Sendable (String?) async -> String? = { bundleIdentifier in
        await ScreenContextService.captureFrontWindowText(bundleIdentifier: bundleIdentifier)
    }

    /// Session-only safe undo / raw-transcript restore for the most recent
    /// direct text insertion (issue #999). Independent of history settings.
    private(set) lazy var dictationUndoService: DictationUndoService = {
        DictationUndoService(
            textInsertionService: textInsertionService,
            isPersistencePending: { [weak self] id in
                guard let self else { return true }
                // The indicator may already be idle while this dictation is still
                // awaiting URL/audio persistence. Gate the relevant ID, including
                // history-disabled sessions, before reflecting a verified restore.
                return pendingPostInsertionDictationIndex(id: id) != nil
            },
            isDictationBusy: { [weak self] in
                guard let self else { return true }
                switch state {
                case .idle, .error:
                    return false
                case .recording, .processing, .inserting,
                     .promptSelection, .promptProcessing:
                    return true
                }
            },
            didRestoreRawTranscript: { [weak self] id, rawText in
                self?.reflectRawTranscriptRestore(id: id, rawText: rawText)
            }
        )
    }()

    private let lastDictationCorrectionPresenter: any LastDictationCorrectionPresenting
    /// Correct Last Dictation (issue #1020): edits the latest dictation inside TypeWhisper,
    /// learns from the edit and copies the result. The text in the target app stays as inserted.
    private(set) lazy var lastDictationCorrectionHandler: LastDictationCorrectionHandler = {
        let learningService = targetAppCorrectionLearningService
        let handler = LastDictationCorrectionHandler(
            historyService: historyService,
            recentTranscriptionStore: recentTranscriptionStore,
            presenter: lastDictationCorrectionPresenter,
            learningAvailability: { [weak self] in
                self?.lastDictationCorrectionLearningAvailability ?? .notOffered
            },
            learnCorrection: { originalText, correctedText in
                learningService.learnFromConfirmedCorrection(
                    originalText: originalText,
                    correctedText: correctedText
                )
            },
            pasteboardProvider: { [weak self] in
                self?.pasteboardProvider() ?? .general
            },
            accessibilityAnnouncementService: accessibilityAnnouncementService
        )
        handler.onCorrectionApplied = { [weak self] id, correctedText in
            self?.reflectCorrectedLastDictation(id: id, correctedText: correctedText)
        }
        return handler
    }()

    private var cancellables = Set<AnyCancellable>()
    private var recordingTimer: Timer?
    private var recordingStartTime: Date?
    /// Keeps the display awake from the recording's start until it stops, is cancelled or fails,
    /// as a dictation takes no keyboard or mouse input (#1942). Only display sleep: the
    /// transcription afterwards and system sleep settings are not affected.
    var beginRecordingDisplayActivity: () -> NSObjectProtocol = {
        ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "Recording a dictation")
    }
    var endRecordingDisplayActivity: (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }
    private var recordingDisplayActivity: NSObjectProtocol?
    private let silenceEndpointMonitor: DictationSilenceEndpointMonitor
    private let speechGate: DictationSpeechGate
    private let streamingHandler: StreamingHandler
    private let promptPaletteHandler: PromptPaletteHandler
    private let recentTranscriptionPaletteHandler: RecentTranscriptionPaletteHandler
    private let settingsHandler: DictationSettingsHandler
    private var transcriptionTask: Task<Void, Never>?
    private var recordingStartTask: Task<Void, Never>?
    private var submitAvailabilityMonitor: Task<Void, Never>?
    // A new capture must wait until the previous recorder has stopped and discarded its audio.
    private var recordingCleanupTask: Task<Void, Never>?
    private var stopFinalizationTask: Task<Void, Never>?
    private var targetAppCorrectionLearningTask: Task<Void, Never>?
    private var targetAppAccessibilityObservationLease: TargetAppAccessibilityObservationLease?
    private var errorResetTask: Task<Void, Never>?
    private var insertingResetTask: Task<Void, Never>?
    private var pendingHotkeyStartTask: Task<Void, Never>?
    @Published private var cancelWarningTarget: CancelWarningTarget?
    private var cancelWarningResetTask: Task<Void, Never>?
    private var cancelConfirmationWindow: Duration = .seconds(3)
    private struct RejectedShortcutWarning {
        let id = UUID()
        let message: String
        let state: State
    }
    /// An undo or restore rejected during a recording or transcription. A banner would
    /// end the active operation, so the indicator shows it briefly in place of its status.
    @Published private var rejectedShortcutWarning: RejectedShortcutWarning?
    private var rejectedShortcutWarningResetTask: Task<Void, Never>?
    private var rejectedShortcutWarningDuration: Duration = .seconds(3)
    private let cancelConfirmationClock = ContinuousClock()
    private var cancelWarningDeadline: ContinuousClock.Instant?
    /// Resolves the browser URL after recording starts and returns it, so work after insertion
    /// can still use a URL that was not awaited before insertion.
    private var urlResolutionTask: Task<String?, Never>?
    private var metadataCaptureTask: Task<Void, Never>?
    /// Persists completed dictations (history, completion events, usage statistics) after the
    /// text was inserted. Chained so records keep their completion order.
    private var postInsertionPersistenceTask: Task<Void, Never>?
    /// Inserted dictations that `postInsertionPersistenceTask` has not persisted yet, in completion
    /// order. `flushPendingPostInsertionPersistence()` persists them when the app terminates first.
    private var pendingPostInsertionDictations: [CompletedDictation] = []
    var pasteboardProvider: () -> NSPasteboard = { .general }
    /// Snapshot of the streaming params used in the most recent `streamingHandler.start(...)`.
    /// Used to detect when an on-the-fly rule refinement (e.g. browser URL resolution)
    /// changes the effective engine/language selection/task/cloud-model so the live
    /// session can be restarted and stay consistent with the final transcription
    /// (release review K3).
    private struct StreamingParamsSnapshot: Equatable {
        let engineOverrideId: String?
        let providerId: String?
        let languageSelection: LanguageSelection
        let task: TranscriptionTask
        let cloudModelOverride: String?
        let normalizeNumbers: Bool?
    }
    private var lastStreamingParams: StreamingParamsSnapshot?
    /// Params of a recording whose preview was skipped so that a cloud engine would not get
    /// the audio again (#1771). A website workflow that changes them gets another chance.
    private var skippedCloudPreviewParams: StreamingParamsSnapshot?
    /// Whether the most recent `streamingHandler.start(...)` ran the preview on the
    /// dictation engine. When false (a distinct preview engine), the live session's
    /// text is display-only and must never be promoted to the final transcription.
    private var lastPreviewFollowsDictationEngine = true
    /// Whether the most recent live session ran with the preview hidden. Its partial
    /// text then never replaces a failed finalization; the full recording is
    /// transcribed instead.
    private var lastStreamingPreviewHidden = false
    /// A website workflow may still switch the engine once the browser URL resolves,
    /// so a hidden live-dictation session waits for that instead of streaming audio
    /// to the global engine first.
    private var hiddenLiveSessionAwaitsWebsiteWorkflow = false
    private var liveFieldTranscriptSession: LiveFieldTranscriptSession?
    /// Workflow LLM segments processed while recording (opt-in per workflow).
    /// Belongs to the current recording; the stop path takes ownership of it.
    private var incrementalWorkflowPostProcessing: WorkflowIncrementalPostProcessingSession?
    private struct PendingLiveFieldCapture {
        let activeApp: (name: String?, bundleId: String?, url: String?)
        let pinnedTarget: TextInsertionService.PinnedInsertionTarget
        let liveFieldTarget: TextInsertionService.LiveFieldTarget?
    }
    private var pendingLiveFieldCapture: PendingLiveFieldCapture?
    private var pinnedInsertionTarget: TextInsertionService.PinnedInsertionTarget?
#if !APPSTORE
    private var showingCompletedDictationFeedbackForSiri = false
    // A stop can hand off to transcription, or cancellation can overlap hardware
    // cleanup. Finishing one task must not release another task's output target.
    private var dictationFocusOwners = Set<UUID>()
#endif
    private var isStopInFlight = false
    private var activeDictationSessionID: UUID?
    private var pendingHotkeyDictationStart: PendingHotkeyDictationStart?
    private var pendingPushToTalkDiscardMessage: String?
    private var recordingStartCuePending = false
    private var firstRecordingAudioBufferSeen = false
    private var pendingRecordingStartedPayload: RecordingStartedPayload?
    private var shouldPlayRecordingStartSoundWhenReady = false
    private var pendingRecordingAudioDuckingLevel: Float?
    private var pendingRecordingAudioDuckingTask: Task<Void, Never>?
    private var recordingUsesBluetoothInput = false
    private var recordingRestoresSystemAudio = false
    private var dictationSessions: [UUID: DictationSessionSnapshot] = [:]
    private var dictationSessionOrder: [UUID] = []
    private let maxTrackedDictationSessions = 100
    private var dictationLatencyTraces: [UUID: DictationLatencyTrace] = [:]

    var cancelWarningMessage: String? {
        switch (state, cancelWarningTarget) {
        case (.recording, .recording):
            return String(localized: "Press Esc again to cancel recording")
        case (.processing, .processing):
            return String(localized: "Press Esc again to cancel transcription")
        default:
            return nil
        }
    }

    var silentInputWarningMessage: String? {
        guard state == .recording, isRecordingInputSilent else { return nil }
        return String(localized: "No sound from the microphone. Is it muted?")
    }

    /// Countdown before silence ends a toggle recording. Text, not only an indicator color,
    /// says that the recording is about to stop and how to keep it going.
    var silenceStopWarningMessage: String? {
        guard state == .recording, !isStopInFlight, let seconds = silenceStopCountdownSeconds else { return nil }
        let remaining = Self.formattedSilenceDuration(TimeInterval(seconds))
        return String(localized: "Stopping in \(remaining). Keep talking to continue.")
    }

    var rejectedShortcutWarningMessage: String? {
        guard let rejectedShortcutWarning, rejectedShortcutWarning.state == state else { return nil }
        return rejectedShortcutWarning.message
    }

    /// Shown by the indicator in place of its regular status. The Esc confirmation comes
    /// first, since it expires; a silent microphone is shown again once the others are gone.
    /// The silence countdown cannot coincide with a silent microphone, which has no speech.
    var indicatorWarningMessage: String? {
        cancelWarningMessage
            ?? rejectedShortcutWarningMessage
            ?? silenceStopWarningMessage
            ?? silentInputWarningMessage
    }

    init(
        audioRecordingService: AudioRecordingService,
        textInsertionService: TextInsertionService,
        hotkeyService: HotkeyService,
        modelManager: ModelManagerService,
        settingsViewModel: SettingsViewModel,
        historyService: HistoryService,
        recentTranscriptionStore: RecentTranscriptionStore,
        profileService: ProfileService,
        workflowService: WorkflowService,
        translationService: AnyObject?,
        audioDuckingService: AudioDuckingService,
        dictionaryService: DictionaryService,
        licenseService: LicenseService? = nil,
        premiumAccountService: PremiumAccountService? = nil,
        targetAppCorrectionLearningService: TargetAppCorrectionLearningService? = nil,
        snippetService: SnippetService,
        soundService: SoundService,
        audioDeviceService: AudioDeviceService,
        promptActionService: PromptActionService,
        promptProcessingService: PromptProcessingService,
        workflowTextProcessingService: WorkflowTextProcessingService? = nil,
        appFormatterService: AppFormatterService,
        punctuationStrategyResolver: PunctuationStrategyResolver,
        speechPunctuationService: SpeechPunctuationService,
        speechFeedbackService: SpeechFeedbackService,
        accessibilityAnnouncementService: AccessibilityAnnouncementService,
        errorLogService: ErrorLogService,
        mediaPlaybackService: MediaPlaybackService,
        usageStatisticsRecorder: UsageStatisticsRecording? = nil,
        recoveryFallbackConfigurationProvider: RecoveryFallbackConfigurationProvider? = nil,
        recoveryFallbackRunner: RecoveryFallbackRunner? = nil,
        recoveryHedgeThresholdProvider: RecoveryHedgeThresholdProvider? = nil,
        primaryTranscriptionRunner: PrimaryTranscriptionRunner? = nil,
        primaryModelLoadWaiter: PrimaryModelLoadWaiter? = nil,
        transcriptionDeadlineProvider: TranscriptionDeadlineProvider? = nil,
        lastDictationCorrectionPresenter: (any LastDictationCorrectionPresenting)? = nil,
        speechGate: DictationSpeechGate = DictationSpeechGate()
    ) {
        self.speechGate = speechGate
        self.audioRecordingService = audioRecordingService
        self.textInsertionService = textInsertionService
        self.hotkeyService = hotkeyService
        self.modelManager = modelManager
        self.settingsViewModel = settingsViewModel
        self.historyService = historyService
        self.usageStatisticsRecorder = usageStatisticsRecorder
        self.recentTranscriptionStore = recentTranscriptionStore
        self.profileService = profileService
        self.workflowService = workflowService
        self.translationService = translationService
        self.audioDuckingService = audioDuckingService
        self.dictionaryService = dictionaryService
        self.licenseService = licenseService
        self.premiumAccountService = premiumAccountService
        self.targetAppCorrectionLearningService = targetAppCorrectionLearningService
            ?? TargetAppCorrectionLearningService(
                textInsertionService: textInsertionService,
                textDiffService: TextDiffService(),
                dictionaryService: dictionaryService
            )
        self.snippetService = snippetService
        self.soundService = soundService
        self.audioDeviceService = audioDeviceService
        self.promptActionService = promptActionService
        self.promptProcessingService = promptProcessingService
        self.workflowTextProcessingService = workflowTextProcessingService
            ?? WorkflowTextProcessingService(
                promptProcessingService: promptProcessingService,
                translationService: translationService,
                workflowService: workflowService,
                vocabularyProvider: { [dictionaryService] in dictionaryService.vocabularyForPrompt() }
            )
        self.speechFeedbackService = speechFeedbackService
        self.accessibilityAnnouncementService = accessibilityAnnouncementService
        self.errorLogService = errorLogService
        self.mediaPlaybackService = mediaPlaybackService
        self.recoveryFallbackConfigurationProvider = recoveryFallbackConfigurationProvider ?? { _, _ in nil }
        self.recoveryHedgeThresholdProvider = recoveryHedgeThresholdProvider ?? { nil }
        self.transcriptionDeadlineProvider = transcriptionDeadlineProvider ?? { duration in
            Self.defaultTranscriptionDeadline(forAudioDuration: duration)
        }
        self.primaryTranscriptionRunner = primaryTranscriptionRunner ?? { [modelManager] samples, languageSelection, task, engineOverrideId, cloudModelOverride, prompt, dictionaryTermHints, normalizeNumbers in
            // Dictated text has no speaker labels, so engines leave out the diarization they bill for.
            try await PluginSpeakerLabels.$areRequested.withValue(false) {
                try await modelManager.transcribe(
                    audioSamples: samples,
                    languageSelection: languageSelection,
                    task: task,
                    engineOverrideId: engineOverrideId,
                    cloudModelOverride: cloudModelOverride,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints,
                    normalizeNumbers: normalizeNumbers
                )
            }
        }
        self.primaryModelLoadWaiter = primaryModelLoadWaiter ?? { [modelManager] engineOverrideId, cloudModelOverride in
            try await modelManager.waitForDictationModelLoad(
                engineOverrideId: engineOverrideId,
                cloudModelOverride: cloudModelOverride
            )
        }
        self.recoveryFallbackRunner = recoveryFallbackRunner ?? { [modelManager] samples, languageSelection, task, configuration, prompt, dictionaryTermHints, normalizeNumbers in
            try await PluginSpeakerLabels.$areRequested.withValue(false) {
                try await modelManager.transcribe(
                    audioSamples: samples,
                    languageSelection: languageSelection,
                    task: task,
                    engineOverrideId: configuration.engineId,
                    cloudModelOverride: configuration.modelId,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints,
                    normalizeNumbers: normalizeNumbers
                )
            }
        }
        self.postProcessingPipeline = PostProcessingPipeline(
            snippetService: snippetService,
            dictionaryService: dictionaryService,
            appFormatterService: appFormatterService,
            speechPunctuationService: speechPunctuationService,
            punctuationStrategyResolver: punctuationStrategyResolver
        )
        self.streamingHandler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [weak audioRecordingService] in
                audioRecordingService?.getCurrentBuffer() ?? []
            },
            recentBufferProvider: { [weak audioRecordingService] maxDuration in
                audioRecordingService?.getRecentBuffer(maxDuration: maxDuration) ?? []
            },
            bufferDeltaProvider: { [weak audioRecordingService] offset in
                audioRecordingService?.getBufferDelta(since: offset) ?? ([], offset)
            },
            bufferedDurationProvider: { [weak audioRecordingService] in
                audioRecordingService?.totalBufferDuration ?? 0
            },
            requestsSpeakerLabels: false,
            allowsDictationContext: true
        )
        self.silenceEndpointMonitor = DictationSilenceEndpointMonitor { [weak audioRecordingService] offset in
            audioRecordingService?.getBufferDelta(since: offset) ?? ([], offset)
        }
        self.promptPaletteHandler = PromptPaletteHandler(
            textInsertionService: textInsertionService,
            workflowService: workflowService,
            historyService: historyService,
            recentTranscriptionStore: recentTranscriptionStore,
            promptProcessingService: promptProcessingService,
            workflowTextProcessingService: self.workflowTextProcessingService,
            soundService: soundService,
            accessibilityAnnouncementService: accessibilityAnnouncementService
        )
        self.recentTranscriptionPaletteHandler = RecentTranscriptionPaletteHandler(
            textInsertionService: textInsertionService,
            historyService: historyService,
            recentTranscriptionStore: recentTranscriptionStore
        )
        self.lastDictationCorrectionPresenter = lastDictationCorrectionPresenter
            ?? LastDictationCorrectionPanelController()
        self.settingsHandler = DictationSettingsHandler(
            hotkeyService: hotkeyService,
            audioRecordingService: audioRecordingService,
            textInsertionService: textInsertionService,
            profileService: profileService,
            workflowService: workflowService
        )
        self.audioDuckingEnabled = UserDefaults.standard.bool(forKey: UserDefaultsKeys.audioDuckingEnabled)
        self.audioDuckingLevel = UserDefaults.standard.object(forKey: UserDefaultsKeys.audioDuckingLevel) as? Double ?? 0.2
        self.soundFeedbackEnabled = UserDefaults.standard.object(forKey: UserDefaultsKeys.soundFeedbackEnabled) as? Bool ?? true
        self.soundFeedbackVolume = Double(SoundService.volume(
            fromStoredValue: UserDefaults.standard.object(forKey: UserDefaultsKeys.soundFeedbackVolume)
        ))
        self.indicatorTranscriptPreviewEnabled = Self.loadIndicatorTranscriptPreviewEnabled()
        self.liveFieldTranscriptEnabled = Self.loadLiveFieldTranscriptEnabled()
        self.indicatorVisibleInScreenCaptures = Self.loadIndicatorVisibleInScreenCaptures()
        self.indicatorTranscriptPreviewFontSizeOffset = Self.loadIndicatorTranscriptPreviewFontSizeOffset()
        self.livePreviewEngineId = Self.loadLivePreviewEngineId()
        self.preserveClipboard = UserDefaults.standard.bool(forKey: UserDefaultsKeys.preserveClipboard)
        self.mediaPauseEnabled = UserDefaults.standard.bool(forKey: UserDefaultsKeys.mediaPauseEnabled)
        self.transcribeShortQuietClipsAggressively = Self.loadTranscribeShortQuietClipsAggressively()
        self.cancellationBehavior = Self.loadCancellationBehavior()
        self.microphoneGainMode = Self.loadMicrophoneGainMode()
        self.microphoneManualGainDB = Self.loadMicrophoneManualGainDB()
        self.spokenFeedbackEnabled = UserDefaults.standard.bool(forKey: UserDefaultsKeys.spokenFeedbackEnabled)
        self.toggleSilenceStopEnabled = Self.loadToggleSilenceStopEnabled()
        self.toggleSilenceStopDuration = Self.loadToggleSilenceStopDuration()
        self.indicatorStyle = Self.loadIndicatorStyle()
        self.indicatorTheme = Self.loadIndicatorTheme()
        self.notchIndicatorVisibility = UserDefaults.standard.string(forKey: UserDefaultsKeys.notchIndicatorVisibility)
            .flatMap { NotchIndicatorVisibility(rawValue: $0) } ?? .duringActivity
        self.notchIndicatorLeftContent = UserDefaults.standard.string(forKey: UserDefaultsKeys.notchIndicatorLeftContent)
            .flatMap { NotchIndicatorContent(rawValue: $0) } ?? .timer
        self.notchIndicatorRightContent = UserDefaults.standard.string(forKey: UserDefaultsKeys.notchIndicatorRightContent)
            .flatMap { NotchIndicatorContent(rawValue: $0) } ?? .waveform
        self.notchIndicatorDisplay = UserDefaults.standard.string(forKey: UserDefaultsKeys.notchIndicatorDisplay)
            .flatMap { NotchIndicatorDisplay(rawValue: $0) } ?? .activeScreen
        self.overlayPosition = UserDefaults.standard.string(forKey: UserDefaultsKeys.overlayPosition)
            .flatMap { OverlayPosition(rawValue: $0) } ?? .bottom
        applyEffectiveMicrophoneGainToAudioServices()

        setupBindings()

        streamingHandler.onPartialTextUpdate = { [weak self] text in
            guard let self else { return }
            if let liveFieldTranscriptSession = self.liveFieldTranscriptSession,
               liveFieldTranscriptSession.sessionID == self.activeDictationSessionID {
                liveFieldTranscriptSession.receivePartial(text)
            }
            if self.partialText != text {
                self.partialText = text
                if self.state == .recording,
                   !self.isStopInFlight,
                   self.streamingHandler.hasActiveLiveTranscriptionSession {
                    self.incrementalWorkflowPostProcessing?.ingest(confirmedText: text)
                }
                let elapsed = self.recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
                EventBus.shared.emit(.partialTranscriptionUpdate(PartialTranscriptionPayload(
                    text: text,
                    elapsedSeconds: elapsed
                )))
            }
        }
        streamingHandler.onStreamingStateChange = { [weak self] streaming in
            self?.isStreaming = streaming
        }
        audioRecordingService.onFirstRecordingAudioBuffer = { [weak self] uptimeNanoseconds in
            self?.handleFirstRecordingAudioBuffer(at: uptimeNanoseconds)
        }
        silenceEndpointMonitor.onPhaseChange = { [weak self] sessionID, phase in
            self?.handleSilenceEndpointPhase(phase, sessionID: sessionID)
        }
        silenceEndpointMonitor.onEndpoint = { [weak self] sessionID in
            self?.handleSilenceEndpoint(sessionID: sessionID)
        }

        promptPaletteHandler.onWorkflowProcessingChanged = { [weak self] isProcessing in
            self?.setStandaloneWorkflowProcessing(isProcessing)
        }
        promptPaletteHandler.onShowNotchFeedback = { [weak self] message, icon, duration, isError, category in
            self?.showPaletteFeedback(
                message: message, icon: icon, duration: duration, isError: isError, category: category
            )
        }
        promptPaletteHandler.onShowError = { [weak self] message in
            self?.showPaletteError(message)
        }
        promptPaletteHandler.executeActionPlugin = { [weak self] plugin, pluginId, text, activeApp, originalText, language in
            try await self?.executeActionPlugin(plugin, pluginId: pluginId, text: text, activeApp: activeApp, language: language, originalText: originalText)
        }
        promptPaletteHandler.getActionFeedback = { [weak self] in
            (self?.actionFeedbackMessage, self?.actionFeedbackIcon, self?.actionDisplayDuration ?? 3.5)
        }
        promptPaletteHandler.getPreserveClipboard = { [weak self] in
            self?.preserveClipboard ?? false
        }
        recentTranscriptionPaletteHandler.onShowNotchFeedback = { [weak self] message, icon, duration, isError, category in
            self?.showPaletteFeedback(
                message: message, icon: icon, duration: duration, isError: isError, category: category
            )
        }
        recentTranscriptionPaletteHandler.getPreserveClipboard = { [weak self] in
            self?.preserveClipboard ?? false
        }

        settingsHandler.onObjectWillChange = { [weak self] in
            self?.objectWillChange.send()
        }
        settingsHandler.onHotkeyLabelsChanged = { [weak self] in
            self?.hotkeyLabelsVersion += 1
        }
        hotkeyService.discardPushToTalkRecordingOnExtraKeyPress = true
    }

    /// True when the selected engine can transcribe, or when the automatic recovery
    /// engine can stand in for it after the primary attempt fails.
    var canDictate: Bool {
        modelManager.canTranscribe
            || recoveryFallbackConfigurationProvider(modelManager.selectedProviderId, effectiveTask) != nil
    }

    @available(*, deprecated, renamed: "activeRuleName")
    var activeProfileName: String? { activeRuleName }

    nonisolated static func loadIndicatorTranscriptPreviewEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: UserDefaultsKeys.indicatorTranscriptPreviewEnabled) as? Bool ?? true
    }

    nonisolated static func persistIndicatorTranscriptPreviewEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: UserDefaultsKeys.indicatorTranscriptPreviewEnabled)
    }

    nonisolated static func loadLiveFieldTranscriptEnabled(defaults: UserDefaults = .standard) -> Bool {
        #if APPSTORE
        // Needs Accessibility access to the target field, which the sandbox does
        // not allow; a value restored from a backup must not turn it on.
        return false
        #else
        return defaults.object(forKey: UserDefaultsKeys.liveFieldTranscriptEnabled) as? Bool ?? false
        #endif
    }

    nonisolated static func persistLiveFieldTranscriptEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: UserDefaultsKeys.liveFieldTranscriptEnabled)
    }

    nonisolated static func loadIndicatorHideAfterInsertion(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: UserDefaultsKeys.indicatorHideAfterInsertion)
    }

    nonisolated static func loadIndicatorVisibleInScreenCaptures(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: UserDefaultsKeys.indicatorVisibleInScreenCaptures) as? Bool ?? true
    }

    nonisolated static func persistIndicatorVisibleInScreenCaptures(_ visible: Bool, defaults: UserDefaults = .standard) {
        defaults.set(visible, forKey: UserDefaultsKeys.indicatorVisibleInScreenCaptures)
    }

    nonisolated static func loadLivePreviewEngineId(defaults: UserDefaults = .standard) -> String? {
        guard let engineId = defaults.string(forKey: UserDefaultsKeys.livePreviewEngineId),
              !engineId.isEmpty else {
            return nil
        }
        return engineId
    }

    nonisolated static func persistLivePreviewEngineId(_ engineId: String?, defaults: UserDefaults = .standard) {
        if let engineId, !engineId.isEmpty {
            defaults.set(engineId, forKey: UserDefaultsKeys.livePreviewEngineId)
        } else {
            defaults.removeObject(forKey: UserDefaultsKeys.livePreviewEngineId)
        }
    }

    nonisolated static func loadIndicatorTranscriptPreviewFontSizeOffset(defaults: UserDefaults = .standard) -> Int {
        guard let storedValue = defaults.object(forKey: UserDefaultsKeys.indicatorTranscriptPreviewFontSizeOffset) else {
            return 0
        }

        guard let number = storedValue as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return 0
        }

        return Self.clampedIndicatorTranscriptPreviewFontSizeOffset(number.intValue)
    }

    nonisolated static func persistIndicatorTranscriptPreviewFontSizeOffset(_ offset: Int, defaults: UserDefaults = .standard) {
        defaults.set(Self.clampedIndicatorTranscriptPreviewFontSizeOffset(offset), forKey: UserDefaultsKeys.indicatorTranscriptPreviewFontSizeOffset)
    }

    nonisolated static func loadIndicatorStyle(defaults: UserDefaults = .standard) -> IndicatorStyle {
        defaults.string(forKey: UserDefaultsKeys.indicatorStyle)
            .flatMap { IndicatorStyle(rawValue: $0) } ?? .notch
    }

    nonisolated static func persistIndicatorStyle(_ style: IndicatorStyle, defaults: UserDefaults = .standard) {
        defaults.set(style.rawValue, forKey: UserDefaultsKeys.indicatorStyle)
    }

    nonisolated static func loadIndicatorTheme(defaults: UserDefaults = .standard) -> IndicatorTheme {
        defaults.string(forKey: UserDefaultsKeys.indicatorTheme)
            .flatMap { IndicatorTheme(rawValue: $0) } ?? .classic
    }

    nonisolated static func persistIndicatorTheme(_ theme: IndicatorTheme, defaults: UserDefaults = .standard) {
        defaults.set(theme.rawValue, forKey: UserDefaultsKeys.indicatorTheme)
    }

    nonisolated static func loadTranscribeShortQuietClipsAggressively(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: UserDefaultsKeys.transcribeShortQuietClipsAggressively) as? Bool ?? true
    }

    nonisolated static func persistTranscribeShortQuietClipsAggressively(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: UserDefaultsKeys.transcribeShortQuietClipsAggressively)
    }

    nonisolated static func loadCancellationBehavior(defaults: UserDefaults = .standard) -> CancellationBehavior {
        if let rawValue = defaults.string(forKey: UserDefaultsKeys.cancellationBehavior),
           let behavior = CancellationBehavior(rawValue: rawValue) {
            return behavior
        }
        let requiresConfirmation = defaults.object(forKey: UserDefaultsKeys.requireSecondEscapeToCancelRecording) as? Bool ?? true
        return requiresConfirmation ? .doubleEscape : .singleEscape
    }

    nonisolated static func persistCancellationBehavior(_ behavior: CancellationBehavior, defaults: UserDefaults = .standard) {
        defaults.set(behavior.rawValue, forKey: UserDefaultsKeys.cancellationBehavior)
    }

    /// Reads the gain mode, migrating the former Whisper Mode toggle when no mode is stored.
    nonisolated static func loadMicrophoneGainMode(defaults: UserDefaults = .standard) -> MicrophoneGainMode {
        if let mode = defaults.string(forKey: UserDefaultsKeys.microphoneGainMode)
            .flatMap(MicrophoneGainMode.init(rawValue:)) {
            return mode
        }
        let legacyBoostEnabled = defaults.object(forKey: UserDefaultsKeys.microphoneBoostEnabled) as? Bool ?? false
        return legacyBoostEnabled ? .automatic : .off
    }

    /// Also writes the former Whisper Mode toggle, so older builds and backups keep working.
    nonisolated static func persistMicrophoneGainMode(_ mode: MicrophoneGainMode, defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: UserDefaultsKeys.microphoneGainMode)
        defaults.set(mode == .automatic, forKey: UserDefaultsKeys.microphoneBoostEnabled)
    }

    nonisolated static func loadMicrophoneManualGainDB(defaults: UserDefaults = .standard) -> Double {
        guard let value = defaults.object(forKey: UserDefaultsKeys.microphoneManualGainDB) as? Double else {
            return MicrophoneGainSetting.defaultManualGainDB
        }
        return MicrophoneGainSetting.clampedGainDB(value)
    }

    nonisolated static func persistMicrophoneManualGainDB(_ gainDB: Double, defaults: UserDefaults = .standard) {
        defaults.set(MicrophoneGainSetting.clampedGainDB(gainDB), forKey: UserDefaultsKeys.microphoneManualGainDB)
    }

    nonisolated static func loadToggleSilenceStopEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: UserDefaultsKeys.toggleDictationSilenceStopEnabled)
    }

    nonisolated static func persistToggleSilenceStopEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: UserDefaultsKeys.toggleDictationSilenceStopEnabled)
    }

    /// A stored value outside the offered range, or not a number, falls back into it.
    nonisolated static func loadToggleSilenceStopDuration(defaults: UserDefaults = .standard) -> TimeInterval {
        DictationSilenceEndpointDetector.clampedSilenceDuration(
            defaults.object(forKey: UserDefaultsKeys.toggleDictationSilenceStopDuration) as? Double
        )
    }

    nonisolated static func persistToggleSilenceStopDuration(_ duration: TimeInterval, defaults: UserDefaults = .standard) {
        defaults.set(duration, forKey: UserDefaultsKeys.toggleDictationSilenceStopDuration)
    }

    /// "3 seconds" or "2.5 seconds" in the app language, with its plural form.
    nonisolated static func formattedSilenceDuration(
        _ seconds: TimeInterval,
        locale: Locale = Locale(identifier: preferredAppLanguageCode())
    ) -> String {
        let isWholeSecond = seconds.rounded() == seconds
        return Duration.milliseconds(Int64((seconds * 1000).rounded())).formatted(
            .units(
                allowed: [.seconds],
                width: .wide,
                fractionalPart: isWholeSecond ? .hide : .show(length: 1)
            )
            .locale(locale)
        )
    }

    nonisolated static func indicatorTranscriptPreviewFontSize(for style: IndicatorStyle, offset: Int) -> CGFloat {
        style.transcriptPreviewBaseFontSize + CGFloat(Self.clampedIndicatorTranscriptPreviewFontSizeOffset(offset))
    }

    nonisolated static func indicatorTranscriptPreviewExpandedHeight(for style: IndicatorStyle, offset: Int) -> CGFloat {
        let fontSize = Self.indicatorTranscriptPreviewFontSize(for: style, offset: offset)
        return style.scaledTranscriptPreviewMetric(style.transcriptPreviewBaseExpandedHeight, fontSize: fontSize)
    }

    func indicatorTranscriptPreviewFontSize(for style: IndicatorStyle) -> CGFloat {
        Self.indicatorTranscriptPreviewFontSize(for: style, offset: indicatorTranscriptPreviewFontSizeOffset)
    }

    func indicatorTranscriptPreviewExpandedHeight(for style: IndicatorStyle) -> CGFloat {
        Self.indicatorTranscriptPreviewExpandedHeight(for: style, offset: indicatorTranscriptPreviewFontSizeOffset)
    }

    nonisolated private static func clampedIndicatorTranscriptPreviewFontSizeOffset(_ offset: Int) -> Int {
        min(max(offset, 0), 8)
    }

    nonisolated private static func elapsedMilliseconds(from start: UInt64, to end: UInt64) -> Double? {
        guard end >= start else { return nil }
        return Double(end - start) / 1_000_000
    }

    nonisolated private static func formatMilliseconds(_ value: Double?) -> String {
        guard let value else { return "n/a" }
        return String(format: "%.1f", value)
    }

    var needsMicPermission: Bool {
        if AppConstants.isScreenshotAutomation { return false }
        return !audioRecordingService.hasMicrophonePermission
    }

    var needsAccessibilityPermission: Bool {
#if APPSTORE
        // This edition copies the text and never asks for the permission.
        return false
#else
        if AppConstants.isScreenshotAutomation { return false }
        return !textInsertionService.isAccessibilityGranted
#endif
    }

#if APPSTORE
    /// Input Monitoring is only needed for shortcuts that Carbon cannot register.
    var needsInputMonitoringPermission: Bool {
        if AppConstants.isScreenshotAutomation { return false }
        return hotkeyService.requiresEventObservation && !AppStoreInputAccess.canListenToEvents
    }

    var isInputMonitoringGranted: Bool {
        AppStoreInputAccess.canListenToEvents
    }

    func requestInputMonitoringPermission() { settingsHandler.requestInputMonitoringPermission() }

    /// Rechecks permissions, e.g. when the user returns from System Settings.
    func refreshInputPermissions() { settingsHandler.pollPermissionStatus() }
#endif

    /// - Parameter leadingMessage: Shown before the paste hint, e.g. a post-processing failure.
    private func showManualPasteFeedback(leadingMessage: String? = nil) {
        var message = [leadingMessage, TextInsertionService.manualPasteMessage]
            .compactMap { $0 }
            .joined(separator: " ")
#if APPSTORE
        if let restartMessage = DirectInsertionShortcut.restartMessage {
            message += "\n" + restartMessage
        }
#endif
        showNotchFeedback(
            message: message,
            icon: "doc.on.clipboard.fill",
            duration: 4.0,
            action: TextInsertionService.canEnableAutomaticPaste ? .openSettings(.home) : nil
        )
    }

    // MARK: - HTTP API

    var isRecording: Bool {
        state == .recording
    }

    var canStartAPIRecording: Bool {
        // A queued hotkey start runs first, even after the reset has already set the state to
        // idle, so an API start cannot drop it and its workflow.
        HistoryRetranscriptionActivity.recordID == nil
            && pendingHotkeyDictationStart == nil
            && (state == .idle || canReplaceUndeliveredTranscriptOffer || canDismissActionFeedback)
    }

    /// The Insert offer stays up for a while, so a new dictation replaces it, as the dictation
    /// hotkey does. A running Insert must finish first, or its paste could land during the
    /// new dictation.
    private var canReplaceUndeliveredTranscriptOffer: Bool {
        guard state == .inserting,
              !isInsertingUndeliveredTranscript,
              case .insertUndeliveredTranscript? = actionFeedbackAction else {
            return false
        }
        return true
    }

    var activeWorkflowId: UUID? {
        matchedWorkflow?.id
    }

    var apiStateName: String {
        switch state {
        case .idle: "idle"
        case .recording: "recording"
        case .processing: "processing"
        case .inserting: "inserting"
        case .promptSelection: "prompt_selection"
        case .promptProcessing: "prompt_processing"
        case .error: "error"
        }
    }

    var apiActiveModelId: String? {
        modelManager.resolvedModelId(
            engineOverrideId: effectiveEngineOverrideId,
            cloudModelOverride: effectiveCloudModelOverride
        )
    }

    func apiStartRecording(forcedWorkflowId: UUID? = nil) -> UUID {
        // A new API dictation replaces a passive feedback banner, such as "No speech
        // recognized", as the dictation hotkey does (#1959).
        if canReplaceUndeliveredTranscriptOffer || canDismissActionFeedback {
            indicatorFeedbackLifetime.finishImmediately()
            if state == .inserting {
                resetDictationState()
            }
        }
        let sessionID = UUID()
        startRecording(
            forcedWorkflowId: forcedWorkflowId,
            sessionID: sessionID,
            requestUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
        )
        return sessionID
    }

    func apiStartRecordingAwaitingReadiness(forcedWorkflowId: UUID? = nil) async -> UUID {
        let sessionID = apiStartRecording(forcedWorkflowId: forcedWorkflowId)
        await apiWaitForRecordingReadiness()
        return sessionID
    }

    func apiWaitForRecordingReadiness() async {
        let startTask = recordingStartTask
        await startTask?.value
    }

#if DEBUG
    func testingWaitForRecordingCleanup() async {
        await recordingCleanupTask?.value
    }

    func testingWaitForDeferredInsertionFinish() async {
        let finishTask = deferredInsertionFinish
        await finishTask?.value
    }

    func testingWaitForFeedbackReset() async {
        await insertingResetTask?.value
    }

    func testingWaitForRecordingStart() async {
        let startTask = recordingStartTask
        await startTask?.value
    }

    func testingUpdateRecordingInputSilence(recordingDuration: TimeInterval) {
        self.recordingDuration = recordingDuration
        updateRecordingInputSilence(recordingDuration: recordingDuration)
    }

    /// Tests pass a long interval and step the silence watch with `testingPollSilenceEndpoint`.
    func testingSetSilenceEndpointPollInterval(_ interval: Duration) {
        silenceEndpointMonitor.pollInterval = interval
    }

    var testingSilenceEndpointSessionID: UUID? {
        silenceEndpointMonitor.monitoredSessionID
    }

    /// One poll of the silence watch for `sessionID`, by default the watched session.
    func testingPollSilenceEndpoint(sessionID: UUID? = nil) {
        guard let sessionID = sessionID ?? silenceEndpointMonitor.monitoredSessionID else { return }
        silenceEndpointMonitor.poll(sessionID: sessionID)
    }

    /// Delivers an endpoint report as the watch would, including a late one for an old session.
    func testingReportSilenceEndpoint(sessionID: UUID) {
        handleSilenceEndpoint(sessionID: sessionID)
    }

    func testingWaitForPostInsertionPersistence() async {
        await postInsertionPersistenceTask?.value
    }

    /// Called when post-processing starts to wait for the browser URL.
    var testingBrowserURLWaitStarted: (() -> Void)?

    var testingTranscriptionTask: Task<Void, Never>? {
        transcriptionTask
    }

    func prepareScreenshotIndicatorFixture(partialText: String = "") {
        guard AppConstants.isScreenshotAutomation else { return }

        indicatorStyle = .overlay
        indicatorTheme = .classic
        indicatorTranscriptPreviewEnabled = true
        indicatorVisibleInScreenCaptures = true
        notchIndicatorVisibility = .duringActivity
        notchIndicatorLeftContent = .timer
        notchIndicatorRightContent = .waveform
        overlayPosition = .bottom
        recordingDuration = 83
        audioLevel = 0.46
        activeRuleName = localizedAppText("Polish Dictation", de: "Diktat glätten")
        isRecordingInputReady = true
        state = .recording
        self.partialText = partialText
        // Shows the countdown before a silence stop (#1023) for screenshots of that state.
        if ProcessInfo.processInfo.arguments.contains("--screenshot-silence-stop-countdown") {
            silenceStopCountdownSeconds = 2
        }
    }
#endif

    func apiStopRecording() -> UUID? {
        let sessionID = activeDictationSessionID
        // The shortcut that started this dictation no longer counts as active, so its next press
        // starts a new one. While a dictation is processed, the active shortcut belongs to the
        // one waiting behind it.
        if state == .recording {
            hotkeyService.cancelDictation()
        }
        stopDictation()
        return sessionID
    }

#if APPSTORE
    /// The dictation a stop would transcribe, for `DictationTextService`.
    var recordingDictationSessionID: UUID? {
        state == .recording && !isStopInFlight ? activeDictationSessionID : nil
    }
#endif

    /// Hands the text to the frontmost app when that app asked for it and inserts it itself.
    /// Only the App Store edition gets such requests.
    private func answerOpenTextRequest(with text: String, outputFormat: String?, sessionID: UUID?) -> Bool {
#if APPSTORE
        guard !Task.isCancelled, let sessionID else { return false }
        return DictationTextService.shared.deliver(text, outputFormat: outputFormat, sessionID: sessionID)
#else
        return false
#endif
    }

    func apiDictationSession(id: UUID) -> DictationSessionSnapshot? {
        if let session = dictationSessions[id] {
            return session
        }
        if let record = historyService.record(withID: id) {
            return DictationSessionSnapshot(
                id: id,
                status: .completed,
                transcription: DictationSessionTranscription(
                    text: record.finalText,
                    rawText: record.rawText,
                    timestamp: record.timestamp,
                    appName: record.appName,
                    appBundleIdentifier: record.appBundleIdentifier,
                    appURL: record.appURL,
                    duration: record.durationSeconds,
                    language: record.language,
                    engine: record.engineUsed,
                    model: record.modelUsed,
                    wordsCount: record.wordsCount
                ),
                error: nil
            )
        }
        return nil
    }

    func apiDictationLatency(id: UUID) -> DictationLatencyTrace? {
        dictationLatencyTraces[id]
    }

    private func beginDictationSession(id: UUID) {
#if !APPSTORE
        hotkeyService.abandonMicrophoneSiriOutputHold()
#endif
        activeDictationSessionID = id
        storeDictationSession(DictationSessionSnapshot(id: id, status: .recording, transcription: nil, error: nil))
    }

    private func markActiveDictationSessionProcessingIfNeeded() {
        guard let sessionID = activeDictationSessionID else { return }
        storeDictationSession(DictationSessionSnapshot(id: sessionID, status: .processing, transcription: nil, error: nil))
    }

    private func completeDictationSession(id: UUID, transcription: DictationSessionTranscription) {
        storeDictationSession(DictationSessionSnapshot(id: id, status: .completed, transcription: transcription, error: nil))
        if activeDictationSessionID == id {
            activeDictationSessionID = nil
        }
    }

    private struct CompletedDictation {
        let sessionID: UUID?
        let transcriptionID: UUID
        let timestamp: Date
        let rawText: String
        /// Changed by Correct Last Dictation when the dictation is corrected before it was persisted.
        var finalText: String
        let appName: String?
        let appBundleIdentifier: String?
        var appURL: String?
        let durationSeconds: Double
        let language: String?
        let detectedLanguage: String?
        let engineUsed: String
        let modelUsed: String?
        let ruleName: String?
        let wordsCount: Int
        let historyEnabled: Bool
        /// `HistoryService.clearGeneration` at insertion. Clearing history afterwards drops the record.
        let historyClearGeneration: Int
        let audioSamples: [Float]?
        let pipelineSteps: [String]?
        let llmUsage: HistoryLLMUsage?
        /// Stop to transcript and the Workflow's time, which History shows with the entry.
        let timing: HistoryDictationTiming?
        /// Set when `.transcriptionCompleted` went out before persistence, so it is emitted once.
        var completionEventEmitted = false
    }

    /// Persists a dictation after its text was inserted, so history audio encoding, SwiftData
    /// saves, and statistics no longer delay insertion or the next recording. The session is
    /// reported as completed only after its history record exists.
    private func schedulePostInsertionPersistence(
        _ dictation: CompletedDictation,
        pendingURLResolution: Task<String?, Never>?
    ) {
        let dictationID = dictation.transcriptionID
        pendingPostInsertionDictations.append(dictation)
        let previousTask = postInsertionPersistenceTask
        postInsertionPersistenceTask = Task { @MainActor [weak self] in
            await previousTask?.value
            guard let self else { return }
            saveDeferredPostProcessingUsageCounts()
            // After each wait, stop if the termination flush already persisted the dictation.
            if dictation.appURL == nil, let pendingURLResolution {
                let resolvedURL = await pendingURLResolution.value
                guard let index = pendingPostInsertionDictationIndex(id: dictationID) else { return }
                pendingPostInsertionDictations[index].appURL = resolvedURL
            }
            var historyAudioFileName: String?
            if storesHistoryRecord(for: dictation), let audioSamples = dictation.audioSamples {
                historyAudioFileName = await historyService.writeAudioFileInBackground(
                    audioSamples,
                    forRecordID: dictationID
                )
            }
            guard let index = pendingPostInsertionDictationIndex(id: dictationID) else { return }
            let pendingDictation = pendingPostInsertionDictations.remove(at: index)
            persistCompletedDictation(pendingDictation, historyAudioFileName: historyAudioFileName)
        }
    }

    /// Emits `.transcriptionCompleted` for dictations whose persistence still waits, for
    /// example for the browser URL, before a new recording starts. Subscribers then see the
    /// previous completion before the next `.recordingStarted`. The events carry the metadata
    /// known now, so the URL may be nil; the history record still gets the URL later.
    private func emitPendingTranscriptionCompletedEvents() {
        for index in pendingPostInsertionDictations.indices
        where !pendingPostInsertionDictations[index].completionEventEmitted {
            emitTranscriptionCompleted(for: pendingPostInsertionDictations[index])
            pendingPostInsertionDictations[index].completionEventEmitted = true
        }
    }

    private func emitTranscriptionCompleted(for dictation: CompletedDictation) {
        EventBus.shared.emit(.transcriptionCompleted(TranscriptionCompletedPayload(
            timestamp: dictation.timestamp,
            rawText: dictation.rawText,
            finalText: dictation.finalText,
            language: dictation.language,
            engineUsed: dictation.engineUsed,
            modelUsed: dictation.modelUsed,
            durationSeconds: dictation.durationSeconds,
            appName: dictation.appName,
            bundleIdentifier: dictation.appBundleIdentifier,
            url: dictation.appURL,
            ruleName: dictation.ruleName
        )))
    }

    private func pendingPostInsertionDictationIndex(id: UUID) -> Int? {
        pendingPostInsertionDictations.firstIndex { $0.transcriptionID == id }
    }

    /// History cleared after insertion drops the record; statistics and the completion event
    /// are still recorded, as clearing history does not clear them.
    private func storesHistoryRecord(for dictation: CompletedDictation) -> Bool {
        dictation.historyEnabled && dictation.historyClearGeneration == historyService.clearGeneration
    }

    /// Synchronously persists dictations still waiting for the optional browser URL lookup or
    /// the background history audio write, for example before the app terminates. They are
    /// persisted with the metadata known at this point.
    func flushPendingPostInsertionPersistence() {
        guard !pendingPostInsertionDictations.isEmpty else { return }
        let dictations = pendingPostInsertionDictations
        pendingPostInsertionDictations.removeAll()
        saveDeferredPostProcessingUsageCounts()
        for dictation in dictations {
            var historyAudioFileName: String?
            if storesHistoryRecord(for: dictation) {
                historyAudioFileName = dictation.audioSamples.flatMap {
                    historyService.writeAudioFile($0, forRecordID: dictation.transcriptionID)
                }
            } else if dictation.audioSamples != nil {
                // History was cleared after insertion, so no record will reference the audio.
                // Remove a file the background write already created and stop one still running.
                historyService.discardAudioFile(forRecordID: dictation.transcriptionID)
            }
            persistCompletedDictation(dictation, historyAudioFileName: historyAudioFileName)
        }
    }

    /// Snippet and correction usage counters are saved after insertion, not during post-processing.
    private func saveDeferredPostProcessingUsageCounts() {
        snippetService.saveDeferredUsageCounts()
        dictionaryService.saveDeferredUsageCounts()
    }

    private func persistCompletedDictation(_ dictation: CompletedDictation, historyAudioFileName: String?) {
        let appURL = dictation.appURL
        if dictation.historyEnabled {
            // Also rejects the record, and removes its audio file, if history was cleared
            // while the audio was written in the background.
            historyService.addRecord(
                id: dictation.transcriptionID,
                timestamp: dictation.timestamp,
                rawText: dictation.rawText,
                finalText: dictation.finalText,
                appName: dictation.appName,
                appBundleIdentifier: dictation.appBundleIdentifier,
                appURL: appURL,
                durationSeconds: dictation.durationSeconds,
                language: dictation.language,
                engineUsed: dictation.engineUsed,
                modelUsed: dictation.modelUsed,
                audioFileName: historyAudioFileName,
                pipelineSteps: dictation.pipelineSteps,
                llmUsage: dictation.llmUsage,
                dictationTiming: dictation.timing,
                capturedInClearGeneration: dictation.historyClearGeneration
            )
        }

        if !dictation.completionEventEmitted {
            emitTranscriptionCompleted(for: dictation)
        }

        usageStatisticsRecorder?.recordTranscription(
            timestamp: dictation.timestamp,
            wordsCount: dictation.wordsCount,
            durationSeconds: dictation.durationSeconds,
            appBundleIdentifier: dictation.appBundleIdentifier,
            appName: dictation.appName,
            engineUsed: dictation.engineUsed,
            modelUsed: dictation.modelUsed
        )

        if let sessionID = dictation.sessionID {
            completeDictationSession(
                id: sessionID,
                transcription: DictationSessionTranscription(
                    text: dictation.finalText,
                    rawText: dictation.rawText,
                    timestamp: dictation.timestamp,
                    appName: dictation.appName,
                    appBundleIdentifier: dictation.appBundleIdentifier,
                    appURL: appURL,
                    duration: dictation.durationSeconds,
                    language: dictation.detectedLanguage,
                    engine: dictation.engineUsed,
                    model: dictation.modelUsed,
                    wordsCount: dictation.wordsCount
                )
            )
        }
    }

    private func failDictationSession(id: UUID, error: String) {
        storeDictationSession(DictationSessionSnapshot(id: id, status: .failed, transcription: nil, error: error))
        if dictationLatencyTraces[id]?.isComplete == false {
            dictationLatencyTraces[id]?.failed = true
            // Once text was inserted, `finishLatencyTraceAfterInsertion` completes the trace
            // after the paste verification and clipboard restore resolved.
            if dictationLatencyTraces[id]?.insertion == nil {
                finishLatencyTrace(sessionID: id)
            }
        }
        if activeDictationSessionID == id {
            activeDictationSessionID = nil
        }
    }

    private func cancelActiveDictationSessionIfNeeded(message: String = String(localized: "Cancelled")) {
        guard let sessionID = activeDictationSessionID else { return }
        failDictationSession(id: sessionID, error: message)
    }

    private func restoreRecordingSideEffects() {
        audioDuckingService.restoreAudio()
        mediaPlaybackService.resumeIfWePaused()
        recordingUsesBluetoothInput = false
        recordingRestoresSystemAudio = false
    }

    private var bluetoothStopBehavior: AudioRecordingService.BluetoothStopBehavior {
        Self.bluetoothStopBehavior(
            usesBluetoothInput: recordingUsesBluetoothInput,
            restoresSystemAudio: recordingRestoresSystemAudio
        )
    }

    /// The stop policy of a stop that transcribes the recording. Key stops add the release
    /// tail; API and silence stops do not, since nobody spoke right up to them.
    nonisolated static func finalizingStopPolicy(capturesReleaseTail: Bool) -> AudioRecordingService.StopPolicy {
        .finalizeShortSpeech(releaseTail: capturesReleaseTail ? .hotkeyStop : nil)
    }

    static func bluetoothStopBehavior(
        usesBluetoothInput: Bool,
        restoresSystemAudio: Bool
    ) -> AudioRecordingService.BluetoothStopBehavior {
        usesBluetoothInput && restoresSystemAudio ? .release : .keepPrepared
    }

    static func digitalSilenceMessage(usedBluetoothInput: Bool) -> String {
        if usedBluetoothInput {
            return String(localized: "The Bluetooth microphone sent only silence. Check that it is not muted, or reconnect it.")
        }
        return String(localized: "The microphone sent only silence. Check that it is not muted and TypeWhisper has microphone access.")
    }

    private func prepareRecordingStartCue(playsSound: Bool) {
        isRecordingInputReady = false
        recordingStartCuePending = true
        firstRecordingAudioBufferSeen = false
        pendingRecordingStartedPayload = nil
        shouldPlayRecordingStartSoundWhenReady = playsSound
    }

    private func updateRecordingStartCuePayload(activeApp: (name: String?, bundleId: String?, url: String?)?) {
        pendingRecordingStartedPayload = RecordingStartedPayload(
            appName: activeApp?.name,
            bundleIdentifier: activeApp?.bundleId
        )
        emitRecordingStartCueIfReady()
    }

    private func handleFirstRecordingAudioBuffer(at uptimeNanoseconds: UInt64) {
        firstRecordingAudioBufferSeen = true
        updateLatencyTrace(sessionID: activeDictationSessionID) { trace in
            if trace.firstAudioBufferUptimeNanoseconds == nil {
                trace.firstAudioBufferUptimeNanoseconds = uptimeNanoseconds
            }
        }
        emitRecordingStartCueIfReady()
    }

    private func emitRecordingStartCueIfReady() {
        guard recordingStartCuePending,
              firstRecordingAudioBufferSeen,
              state == .recording,
              let payload = pendingRecordingStartedPayload else {
            return
        }

        recordingStartCuePending = false
        isRecordingInputReady = true
        if shouldPlayRecordingStartSoundWhenReady {
            let startSoundDuration = soundService.playbackDuration(for: .recordingStarted, enabled: soundFeedbackEnabled)
            if !soundService.play(.recordingStarted, enabled: soundFeedbackEnabled) {
                applyPendingRecordingAudioDuckingIfNeeded()
            } else {
                applyPendingRecordingAudioDuckingIfNeeded(after: startSoundDuration)
            }
        } else {
            applyPendingRecordingAudioDuckingIfNeeded()
        }
        accessibilityAnnouncementService.announceRecordingStarted()
        EventBus.shared.emit(.recordingStarted(payload))
    }

    private func applyPendingRecordingAudioDuckingIfNeeded(after delay: TimeInterval? = nil) {
        guard let level = pendingRecordingAudioDuckingLevel else { return }
        pendingRecordingAudioDuckingLevel = nil
        pendingRecordingAudioDuckingTask?.cancel()
        guard let delay, delay > 0 else {
            audioDuckingService.duckAudio(to: level)
            return
        }

        let nanoseconds = UInt64((delay * 1_000_000_000).rounded(.up))
        pendingRecordingAudioDuckingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled else { return }
            self?.audioDuckingService.duckAudio(to: level)
            self?.pendingRecordingAudioDuckingTask = nil
        }
    }

    private func clearRecordingStartCueState(resetReadiness: Bool = true) {
        if resetReadiness {
            isRecordingInputReady = false
        }
        recordingStartCuePending = false
        firstRecordingAudioBufferSeen = false
        pendingRecordingStartedPayload = nil
        shouldPlayRecordingStartSoundWhenReady = false
        pendingRecordingAudioDuckingLevel = nil
        pendingRecordingAudioDuckingTask?.cancel()
        pendingRecordingAudioDuckingTask = nil
    }

    private func clearDeferredRecordingContext() {
        metadataCaptureTask?.cancel()
        metadataCaptureTask = nil
        clearScreenContextCapture()
        urlResolutionTask?.cancel()
        urlResolutionTask = nil
        cancelIncrementalWorkflowPostProcessing()
        lastStreamingParams = nil
        skippedCloudPreviewParams = nil
        pendingLiveFieldCapture = nil
        pinnedInsertionTarget = nil
    }

    /// Reserve focus synchronously before scheduling a task. This also covers
    /// early returns (empty speech, recovery, cancellation), not just inserted text.
    private func dictationFocusTask(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
#if !APPSTORE
        let owner = UUID()
        dictationFocusOwners.insert(owner)
        return Task { [weak self] in
            defer {
                if let self {
                    dictationFocusOwners.remove(owner)
                    if dictationFocusOwners.isEmpty { hotkeyService.resumePendingMicrophoneSiriHoldIfReady() }
                }
            }
            await work()
        }
#else
        return Task { await work() }
#endif
    }

    private func abortActiveRecordingImmediately(sessionMessage: String, preserveRecoveryAudio: Bool = false) {
        let pendingStartTask = recordingStartTask
        if pendingStartTask != nil {
            pendingStartTask?.cancel()
            audioRecordingService.cancelPendingRecordingStart()
        }
        clearRecordingStartCueState()
        clearDeferredRecordingContext()
        endTargetAppAccessibilityObservation()
        cancelLiveFieldTranscriptSession()
        streamingHandler.stop()
        speechGate.cancel()
        stopRecordingTimer()
        let previousCleanup = recordingCleanupTask
        recordingCleanupTask = dictationFocusTask { [self] in
            await previousCleanup?.value
            await pendingStartTask?.value
            _ = await audioRecordingService.stopRecording(
                policy: .immediate,
                bluetoothBehavior: bluetoothStopBehavior
            )
            restoreRecordingSideEffects()
            if preserveRecoveryAudio {
                audioRecordingService.preserveActiveRecoveryRecording()
            } else {
                audioRecordingService.discardActiveRecoveryRecording()
            }
        }
        cancelActiveDictationSessionIfNeeded(message: sessionMessage)
        hotkeyService.cancelDictation()
    }

    private func storeDictationSession(_ session: DictationSessionSnapshot) {
        dictationSessions[session.id] = session
        dictationSessionOrder.removeAll { $0 == session.id }
        dictationSessionOrder.append(session.id)

        while dictationSessionOrder.count > maxTrackedDictationSessions {
            let removedID = dictationSessionOrder.removeFirst()
            dictationSessions.removeValue(forKey: removedID)
            dictationLatencyTraces.removeValue(forKey: removedID)
        }
    }

    private func updateLatencyTrace(
        sessionID: UUID?,
        _ update: (inout DictationLatencyTrace) -> Void
    ) {
        guard let sessionID, var trace = dictationLatencyTraces[sessionID], !trace.isComplete else { return }
        update(&trace)
        dictationLatencyTraces[sessionID] = trace
    }

    private func finishLatencyTrace(sessionID: UUID) {
        guard var trace = dictationLatencyTraces[sessionID], !trace.isComplete else { return }
        trace.isComplete = true
        dictationLatencyTraces[sessionID] = trace
        logger.notice("Dictation latency: \(trace.logDescription, privacy: .public)")
    }

    /// Completes the latency trace once a paste's verification and clipboard restore, which
    /// run after `insertText` returned, have resolved. Must run right after the insertion so
    /// the pending restore still belongs to it.
    /// `deferredPasteVerification` is the verification of a paste that `insertText` did not
    /// wait for, needed when no clipboard restore waits for it either.
    private func finishLatencyTraceAfterInsertion(
        sessionID: UUID?,
        deferredPasteVerification: Task<TextInsertionService.PasteVerification, Never>? = nil
    ) {
        guard let sessionID, let trace = dictationLatencyTraces[sessionID] else { return }
        let pending = trace.insertion == .paste ? textInsertionService.pendingClipboardRestoreTasks() : nil
        guard trace.insertion == .paste,
              let verificationTask = pending?.verification ?? deferredPasteVerification else {
            finishLatencyTrace(sessionID: sessionID)
            return
        }
        Task { @MainActor [weak self] in
            let verification = await verificationTask.value
            self?.updateLatencyTrace(sessionID: sessionID) { trace in
                if trace.pasteVerification == .notChecked {
                    trace.recordPasteVerification(verification, at: DispatchTime.now().uptimeNanoseconds)
                }
            }
            if let pending, await pending.restore.value.restored {
                self?.updateLatencyTrace(sessionID: sessionID) { trace in
                    trace.clipboardRestoredUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                }
            }
            self?.finishLatencyTrace(sessionID: sessionID)
        }
    }

#if !APPSTORE
    var microphoneSiriReadiness: HotkeyService.MicrophoneSiriReadiness {
        guard recordingStartTask == nil, pendingHotkeyDictationStart == nil,
              !isInsertingUndeliveredTranscript, !isProcessingStandaloneWorkflow,
              !promptPaletteHandler.ownsKeyboardFocus, !recentTranscriptionPaletteHandler.ownsKeyboardFocus,
              !lastDictationCorrectionPresenter.isEditorVisible
        else { return .blocked }
        switch state {
        case .recording, .promptSelection, .promptProcessing, .error:
            return .blocked
        case .idle, .processing, .inserting:
            break
        }
        // A held gesture may wait for our existing dictation output, never for a
        // new recording or an unrelated operation that still needs keyboard focus.
        if !dictationFocusOwners.isEmpty { return .waitingForOutput }
        guard !audioRecordingService.isRecording, !textInsertionService.hasActiveInsertion else { return .blocked }
        if state == .idle || showingCompletedDictationFeedbackForSiri || canDismissActionFeedback {
            return .ready
        }
        return .blocked
    }

    var canAskSiriFromMicrophoneKey: Bool {
        hotkeyService.canInvokeMicrophoneSiri && microphoneSiriReadiness == .ready
    }

    func configureMicrophoneKeySiri(
        otherAudioIsIdle: @escaping @MainActor @Sendable () -> Bool,
        activate: @escaping @MainActor @Sendable (@escaping @MainActor @Sendable () -> Bool) -> Void
    ) {
        hotkeyService.microphoneSiriReadiness = { [weak self] in
            otherAudioIsIdle() ? self?.microphoneSiriReadiness ?? .blocked : .blocked
        }
        hotkeyService.onMicrophoneKeySiriHold = { [weak self] in
            guard let self else { return }
            let generation = self.hotkeyService.microphoneSiriGeneration
            let gestureStart = self.hotkeyService.currentSiriRequestStartedAt
            let pasteID = self.textInsertionService.latestPasteID
            let captureGeneration = self.dictationRecordingGeneration
            let waitsForPaste = self.textInsertionService.hasPasteAwaitingSafeFocus
            let mustRemainHeld = self.hotkeyService.currentSiriRequestRequiresHold || waitsForPaste
            let stillCurrent: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return self.hotkeyService.microphoneSiriGeneration == generation
                    && self.hotkeyService.microphoneSiriInputUninterrupted(since: gestureStart)
                    && self.dictationRecordingGeneration == captureGeneration && self.canAskSiriFromMicrophoneKey
                    && self.textInsertionService.latestPasteID == pasteID
                    && !self.textInsertionService.readablePasteFailed(since: gestureStart)
                    && otherAudioIsIdle() && (!mustRemainHeld || self.hotkeyService.microphoneSiriKeyIsStillHeld)
            }
            let mayFocusSiri: @MainActor @Sendable () -> Bool = { [weak self] in
                stillCurrent() && self?.textInsertionService.hasPasteAwaitingSafeFocus == false
            }
            if waitsForPaste {
                Task { @MainActor [weak self] in
                    guard let self, stillCurrent() else { return }
                    do { try await self.textInsertionService.settlePendingPasteBeforeFocusChange(while: stillCurrent) } catch { return }
                    if mayFocusSiri() { activate(mayFocusSiri) }
                }
            } else if mayFocusSiri() {
                activate(mayFocusSiri)
            }
        }
    }
#endif

    private func setupBindings() {
        Publishers.CombineLatest3(
            audioDeviceService.$selectedDeviceUID.removeDuplicates(),
            audioDeviceService.$inputDevices,
            audioDeviceService.$systemDefaultInputDeviceID.removeDuplicates()
        )
        .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
        .sink { [weak self] _, _, _ in
            self?.refreshRecordingInputConfiguration()
        }
        .store(in: &cancellables)

        audioDeviceService.audioServiceRestarts
            .sink { [weak self] in
                guard let self else { return }
                self.audioRecordingService.handleAudioServiceRestart()
                self.refreshRecordingInputConfiguration()
            }
            .store(in: &cancellables)

        modelManager.$isDictationModelLoading
            .removeDuplicates()
            .sink { [weak self] isLoading in
                self?.isModelLoading = isLoading
            }
            .store(in: &cancellables)

        indicatorFeedbackLifetime.$remainingFraction
            .removeDuplicates()
            .sink { [weak self] remainingFraction in
                self?.actionFeedbackRemainingFraction = remainingFraction
            }
            .store(in: &cancellables)

        indicatorFeedbackLifetime.$isPaused
            .removeDuplicates()
            .sink { [weak self] isPaused in
                self?.actionFeedbackIsPaused = isPaused
            }
            .store(in: &cancellables)

        hotkeyService.onDictationStart = { [weak self] requestTimestamp in
            guard let self else { return }
            logger.info("hotkey→onDictationStart (state=\(String(describing: self.state), privacy: .public))")
            self.handleHotkeyDictationStart(requestUptimeNanoseconds: requestTimestamp)
        }

        hotkeyService.onDictationStop = { [weak self] in
            guard let self else { return }
            logger.info("hotkey→onDictationStop (state=\(String(describing: self.state), privacy: .public), stopInFlight=\(String(describing: self.isStopInFlight), privacy: .public))")
            if self.pendingHotkeyDictationStart != nil {
                logger.info("Cancelling queued dictation start")
                self.pendingHotkeyDictationStart = nil
                self.pendingHotkeyStartTask?.cancel()
                self.pendingHotkeyStartTask = nil
                return
            }
            // The user lets go of (or presses) the shortcut right after the last word.
            self.stopDictation(capturesReleaseTail: true)
        }

        hotkeyService.onDictationHandOver = { [weak self] in
            self?.dropDictationForWorkflowShortcut()
        }

        hotkeyService.onWorkflowDictationStart = { [weak self] workflowId, requestTimestamp in
            self?.handleHotkeyDictationStart(
                forcedWorkflowId: workflowId,
                requestUptimeNanoseconds: requestTimestamp
            )
        }

        hotkeyService.onWorkflowTextProcessing = { [weak self] workflowId in
            self?.processWorkflowHotkeyText(workflowId: workflowId)
        }

        hotkeyService.onSubmitDictationPressed = { [weak self] sessionID in
            // The event handler already captured eligibility with this recording ID.
            // A URL workflow update before main-queue delivery must not revoke the press.
            guard let self, self.activeDictationSessionID == sessionID,
                  self.state == .recording else { return }
            self.hotkeyService.cancelDictation()
            self.stopDictation(submitRequested: true, capturesReleaseTail: true)
        }

        hotkeyService.onCancelPressed = { [weak self] in
            self?.handleCancelHotkey()
        }

        hotkeyService.closesFeedbackOnEscape = { [weak self] in
            self?.closesFeedbackOnEscape ?? false
        }

        hotkeyService.onCloseFeedbackPressed = { [weak self] in
            self?.dismissActionFeedback()
        }

        hotkeyService.onPushToTalkInterruption = { [weak self] in
            self?.handlePushToTalkInterruption()
        }

        workflowService.$workflows
            .dropFirst()
            .sink { [weak self] workflows in
                guard let self else { return }
                self.settingsHandler.syncWorkflowHotkeys(workflows)
            }
            .store(in: &cancellables)

        audioRecordingService.$audioLevel
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] level in
                self?.audioLevel = level
            }
            .store(in: &cancellables)

        // When the recovery coordinator's circuit breaker gives up mid-session,
        // `AudioRecordingService` publishes the terminal error here. Surface
        // it to the UI and unwind the dictation session cleanly — restore
        // ducking, resume media, stop streaming, cancel the session.
        audioRecordingService.$recoveryError
            .receive(on: DispatchQueue.main)
            .compactMap { $0 }
            .sink { [weak self] error in
                guard let self else { return }
                // Always drain the publisher so `recoveryError` never lingers
                // on `AudioRecordingService`, even when the session is no
                // longer active (stop-in-flight, already processed, etc.).
                defer { self.audioRecordingService.clearRecoveryError() }
                guard self.state == .recording, !self.isStopInFlight else { return }
                let errorMessage = error.localizedDescription
                self.abortActiveRecordingImmediately(sessionMessage: errorMessage, preserveRecoveryAudio: true)
                self.showError(errorMessage, category: "recording")
            }
            .store(in: &cancellables)

        hotkeyService.$currentMode
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in
                self?.hotkeyMode = mode
            }
            .store(in: &cancellables)

        audioDeviceService.$disconnectedDeviceName
            .compactMap { $0 }
            .sink { [weak self] _ in
                guard let self, self.state == .recording, !self.isStopInFlight else { return }
                let errorMessage = String(localized: "Microphone disconnected")
                self.abortActiveRecordingImmediately(sessionMessage: errorMessage)
                self.showNotchFeedback(
                    message: errorMessage,
                    icon: "mic.slash",
                    duration: 3.0,
                    isError: true,
                    errorCategory: "recording"
                )
            }
            .store(in: &cancellables)
    }

    private func refreshRecordingInputConfiguration() {
        let resolvedInputSelection = audioDeviceService.resolvedRecordingInputSelection()
        audioRecordingService.configureInputSelection(
            deviceID: resolvedInputSelection.deviceID,
            deviceUID: resolvedInputSelection.deviceUID,
            hasExplicitDeviceSelection: resolvedInputSelection.hasExplicitDeviceSelection,
            usesBluetoothTransport: resolvedInputSelection.usesBluetoothTransport,
            deviceName: resolvedInputSelection.deviceName
        )
        audioRecordingService.prepareRecordingInputIfEligible()
    }

    func handleCancelHotkey() {
        logger.info(
            "Cancel hotkey received: state=\(String(describing: self.state), privacy: .public), inputReady=\(self.isRecordingInputReady, privacy: .public), startPending=\(self.recordingStartTask != nil, privacy: .public)"
        )
        // Disabled mode: Escape never cancels, whatever path delivered the press.
        guard cancellationBehavior != .disabled else { return }
        guard let target = cancelWarningTargetForCurrentState() else { return }

        if cancellationBehavior != .doubleEscape {
            clearCancelWarning()
            cancelCurrentOperation()
            return
        }

        if cancelWarningTarget == target,
           let cancelWarningDeadline,
           cancelConfirmationClock.now < cancelWarningDeadline {
            clearCancelWarning()
            cancelCurrentOperation()
        } else {
            armCancelWarning(for: target)
        }
    }

    private func armCancelWarning(for target: CancelWarningTarget) {
        cancelWarningResetTask?.cancel()
        cancelWarningTarget = target
        if let cancelWarningMessage {
            accessibilityAnnouncementService.announceWarning(cancelWarningMessage)
        }
        let confirmationWindow = cancelConfirmationWindow
        cancelWarningDeadline = cancelConfirmationClock.now.advanced(by: confirmationWindow)
        cancelWarningResetTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: confirmationWindow)
            } catch {
                return
            }
            guard self?.cancelWarningTarget == target else { return }
            self?.clearCancelWarning()
        }
    }

    func refreshFeedbackEscape() {
        hotkeyService.refreshFeedbackEscape()
    }

    private func refreshCancellationAvailability() {
        refreshFeedbackEscape()
        // Disabled mode leaves Escape entirely alone: the hotkey layer must
        // not suppress it, so it passes through to the foreground app.
        hotkeyService.isCancellationAvailable =
            cancellationBehavior != .disabled && cancelWarningTargetForCurrentState() != nil
    }

    private func cancelWarningTargetForCurrentState() -> CancelWarningTarget? {
        switch state {
        case .recording:
            return .recording
        case .processing:
            return .processing
        default:
            return nil
        }
    }

    private func clearCancelWarningIfStateNoLongerMatches() {
        guard let cancelWarningTarget,
              cancelWarningTargetForCurrentState() != cancelWarningTarget else {
            return
        }
        clearCancelWarning()
    }

    private func clearCancelWarning() {
        cancelWarningResetTask?.cancel()
        cancelWarningResetTask = nil
        cancelWarningTarget = nil
        cancelWarningDeadline = nil
    }

    #if DEBUG
    func testingSetCancelConfirmationWindow(_ window: Duration) {
        cancelConfirmationWindow = window
    }

    func testingSetRejectedShortcutWarningDuration(_ duration: Duration) {
        rejectedShortcutWarningDuration = duration
    }
    #endif

    private func showRejectedShortcutWarning(_ message: String) {
        guard state == .recording || state == .processing else { return }
        rejectedShortcutWarningResetTask?.cancel()
        let warning = RejectedShortcutWarning(message: message, state: state)
        rejectedShortcutWarning = warning
        let duration = rejectedShortcutWarningDuration
        rejectedShortcutWarningResetTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: duration)
            } catch {
                return
            }
            guard let self, self.rejectedShortcutWarning?.id == warning.id else { return }
            self.clearRejectedShortcutWarning()
        }
    }

    private func clearRejectedShortcutWarningIfStateNoLongerMatches() {
        guard let rejectedShortcutWarning, rejectedShortcutWarning.state != state else { return }
        clearRejectedShortcutWarning()
    }

    private func clearRejectedShortcutWarning() {
        rejectedShortcutWarningResetTask?.cancel()
        rejectedShortcutWarningResetTask = nil
        rejectedShortcutWarning = nil
    }

    private func cancelCurrentOperation() {
        let cancelledMessage = String(localized: "Cancelled")
        clearCancelWarning()

        if state == .processing, recordingStartTask != nil, !isStopInFlight {
            abortActiveRecordingImmediately(sessionMessage: cancelledMessage)
            finishCancellation(message: cancelledMessage)
            return
        }

        switch state {
        case .recording:
            guard !isStopInFlight else { return }
            abortActiveRecordingImmediately(sessionMessage: cancelledMessage)
            finishCancellation(message: cancelledMessage)
        case .processing:
            cancelActiveDictationSessionIfNeeded(message: cancelledMessage)
            cancelLiveFieldTranscriptSession()
            let finalizationTask = stopFinalizationTask
            finalizationTask?.cancel()
            let previousCleanup = recordingCleanupTask
            recordingCleanupTask = dictationFocusTask { [self] in
                await previousCleanup?.value
                await finalizationTask?.value
            }
            stopFinalizationTask = nil
            streamingHandler.stop()
            lastStreamingParams = nil
            skippedCloudPreviewParams = nil
            cancelIncrementalWorkflowPostProcessing()
            transcriptionTask?.cancel()
            transcriptionTask = nil
            endTargetAppAccessibilityObservation()
            audioRecordingService.discardActiveRecoveryRecording()
            finishCancellation(message: cancelledMessage)
        default:
            break
        }
    }

    private func finishCancellation(message: String) {
        if cancellationBehavior == .instant {
            resetDictationState()
            // The indicator just disappears; the banner path announces itself.
            accessibilityAnnouncementService.announce(message)
        } else {
            showNotchFeedback(message: message, icon: "xmark.circle", duration: 1.5)
        }
    }

    private func startRecording(
        forcedWorkflowId: UUID? = nil,
        sessionID: UUID = UUID(),
        requestUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        WhatsNewCoordinator.shared?.suppressForCurrentLaunch()
        guard HistoryRetranscriptionActivity.recordID == nil else {
            hotkeyService.cancelDictation()
            showNotchFeedback(message: HistoryRetranscriptionError.busy.localizedDescription, icon: "hourglass", duration: 2)
            return
        }
        guard state == .idle else {
            logger.warning("startRecording rejected: state=\(String(describing: self.state), privacy: .public); resetting hotkey state")
            hotkeyService.cancelDictation()
            return
        }

        let startTimestamp = CFAbsoluteTimeGetCurrent()
        dictationRecordingGeneration += 1
        clearRecordingStartCueState()
        // The previous dictation's completion must reach subscribers before this recording's
        // `.recordingStarted`, even while its persistence still waits for the browser URL.
        emitPendingTranscriptionCompletedEvents()

        // Cancel any pending transcription from a previous recording
        if transcriptionTask != nil {
            cancelActiveDictationSessionIfNeeded()
        }
        transcriptionTask?.cancel()
        transcriptionTask = nil
        cancelIncrementalWorkflowPostProcessing()
        cancelTargetAppCorrectionLearning()
        clearActionFeedbackAction()
        insertingResetTask?.cancel()
        insertingResetTask = nil
        indicatorFeedbackLifetime.cancel()
        clearCancelWarning()
        pendingPushToTalkDiscardMessage = nil
        cancelLiveFieldTranscriptSession()
        pendingLiveFieldCapture = nil
        pinnedInsertionTarget = nil
        metadataCaptureTask?.cancel()
        metadataCaptureTask = nil
        urlResolutionTask?.cancel()
        urlResolutionTask = nil

        self.forcedWorkflowId = forcedWorkflowId
        beginDictationSession(id: sessionID)
        dictationLatencyTraces[sessionID] = DictationLatencyTrace(requestUptimeNanoseconds: requestUptimeNanoseconds)

        guard canDictate else {
            let readinessError = modelManager.transcriptionReadinessError(providerId: modelManager.selectedProviderId)
                ?? .noEngineSelected
            let errorMessage = readinessError.localizedDescription
            logger.warning("startRecording rejected: canDictate=false; resetting hotkey state")
            failDictationSession(id: sessionID, error: errorMessage)
            showError(
                errorMessage,
                category: "recording",
                settingsTab: Self.settingsTab(
                    forTranscriptionError: readinessError,
                    providerId: modelManager.selectedProviderId
                )
            )
            // Resync the hotkey toggle: HotkeyService already flipped isActive=true
            // before invoking onDictationStart. Without this, a rejected start leaves
            // the toggle stuck "active", so the next press is consumed as a phantom
            // stop and every subsequent start/stop needs an extra press.
            hotkeyService.cancelDictation()
            return
        }

        guard audioRecordingService.hasMicrophonePermission else {
            let errorMessage = String(localized: "Microphone permission required.")
            logger.warning("startRecording rejected: microphone permission missing; resetting hotkey state")
            failDictationSession(id: sessionID, error: errorMessage)
            // Home shows the permission card with "Grant Access"; this is not a transient failure.
            showError(errorMessage, category: "recording", settingsTab: .home)
            hotkeyService.cancelDictation()
            // If macOS granted access from a prompt of its own, the next dictation gets it.
            requestMicPermissionIfUndetermined()
            return
        }

        captureLiveFieldTargetAtRecordingRequestIfEligible()

        let resolvedInputSelection = audioDeviceService.resolvedRecordingInputSelection()
        dictationLatencyTraces[sessionID]?.inputTransport = audioDeviceService
            .recordingInputTransportName(for: resolvedInputSelection)
        let initialForcedWorkflow = forcedWorkflow(for: forcedWorkflowId)
        audioRecordingService.microphoneGain = microphoneGain(for: initialForcedWorkflow)
        let selectedInputUsesBluetooth = resolvedInputSelection.usesBluetoothTransport
        audioRecordingService.configureInputSelection(
            deviceID: resolvedInputSelection.deviceID,
            deviceUID: resolvedInputSelection.deviceUID,
            hasExplicitDeviceSelection: resolvedInputSelection.hasExplicitDeviceSelection,
            usesBluetoothTransport: selectedInputUsesBluetooth,
            deviceName: resolvedInputSelection.deviceName
        )
        prepareRecordingStartCue(playsSound: !selectedInputUsesBluetooth)
        let audioStartTimestamp = DispatchTime.now().uptimeNanoseconds

        // Only the physical-submit mode needs context before microphone startup.
        // Preserve audio-first startup for existing workflows.
        let needsEarlyWorkflowMatch = WorkflowAutoEnterMode.duringDictation.isAvailable
            && (initialForcedWorkflow.map { $0.output.autoEnterMode == .duringDictation }
                ?? workflowService.workflows.contains { $0.isEnabled && $0.output.autoEnterMode == .duringDictation })
        let initialActiveApp: (name: String?, bundleId: String?, url: String?) = needsEarlyWorkflowMatch
            ? (pendingLiveFieldCapture?.activeApp ?? textInsertionService.captureActiveApp())
            : (nil, nil, nil)
        if needsEarlyWorkflowMatch {
            let initialWorkflowMatch = initialForcedWorkflow.map { workflowService.forcedWorkflowMatch(for: $0) }
                ?? workflowService.matchWorkflow(bundleIdentifier: initialActiveApp.bundleId, url: nil)
            applyWorkflowMatch(initialWorkflowMatch, activeApp: initialActiveApp)
        }

        let resolveWebsiteBeforeRecording = WorkflowAutoEnterMode.duringDictation.isAvailable
            && initialForcedWorkflow == nil && (workflowService.workflows.contains { workflow in
            guard workflow.isEnabled,
                  workflow.output.autoEnterMode == .duringDictation || effectiveAutoEnterMode == .duringDictation,
                  let trigger = workflow.trigger, !trigger.websitePatterns.isEmpty else { return false }
            return trigger.appBundleIdentifiers.isEmpty
                || trigger.appBundleIdentifiers.contains(initialActiveApp.bundleId ?? "")
        } || websiteExclusionCanChangeSubmit(bundleIdentifier: initialActiveApp.bundleId))
        let previousCleanup = recordingCleanupTask
        var immediateAudioStart: Task<Void, Error>?
        if resolveWebsiteBeforeRecording {
            state = .processing
            processingPhase = localizedAppText("Checking website…", de: "Website wird geprüft …")
        } else {
            guard ensureSubmitKeySuppressionAvailable() else { return }
            beginRecordingPreparation()
            // The start task below runs once the main thread has drawn the indicator. With
            // nothing to do before the microphone, the audio starts now.
            if previousCleanup == nil, !needsEarlyWorkflowMatch, !selectedInputUsesBluetooth, !audioDuckingEnabled {
                recordingUsesBluetoothInput = false
                recordingRestoresSystemAudio = false
                immediateAudioStart = audioRecordingService.beginRecordingStart(
                    requestUptimeNanoseconds: requestUptimeNanoseconds
                )
            }
        }
        let requestToFeedbackMs = Self.elapsedMilliseconds(
            from: requestUptimeNanoseconds,
            to: DispatchTime.now().uptimeNanoseconds
        )
        logger.info(
            "Preparing recording input without blocking the main actor: requestToFeedbackMs=\(Self.formatMilliseconds(requestToFeedbackMs), privacy: .public), bluetooth=\(selectedInputUsesBluetooth, privacy: .public)"
        )
        recordingStartTask?.cancel()
        recordingStartTask = Task { @MainActor [weak self] in
            // Cancelling a dictation waits for this task before it stops the audio, so an audio
            // start that is already running has to settle first.
            let immediateAudioStartResult = await immediateAudioStart?.result
            guard let self else { return }
            defer {
                if self.activeDictationSessionID == sessionID || self.activeDictationSessionID == nil {
                    self.recordingStartTask = nil
                }
            }

            do {
                if let previousCleanup {
                    await previousCleanup.value
                    if self.recordingCleanupTask == previousCleanup {
                        self.recordingCleanupTask = nil
                    }
                }
                try Task.checkCancellation()
                guard self.activeDictationSessionID == sessionID else { return }
                self.recordingUsesBluetoothInput = selectedInputUsesBluetooth
                self.recordingRestoresSystemAudio = false
                var resolvedStartupApp: (name: String?, bundleId: String?, url: String?)? = needsEarlyWorkflowMatch
                    ? initialActiveApp : nil
                if resolveWebsiteBeforeRecording {
                    let resolvedURL: String?
                    if let bundleID = initialActiveApp.bundleId {
                        resolvedURL = await self.textInsertionService.resolveBrowserURL(bundleId: bundleID)
                    } else {
                        resolvedURL = nil
                    }
                    try Task.checkCancellation()
                    guard self.activeDictationSessionID == sessionID else { return }
                    let app = (name: initialActiveApp.name, bundleId: initialActiveApp.bundleId, url: resolvedURL)
                    resolvedStartupApp = app
                    self.applyWorkflowMatch(
                        self.workflowService.matchWorkflow(bundleIdentifier: app.bundleId, url: app.url),
                        activeApp: app
                    )
                    guard self.ensureSubmitKeySuppressionAvailable() else { return }
                    self.processingPhase = nil
                    self.beginRecordingPreparation()
                }
                // Keep the application used for early workflow assignment fixed through startup.
                if resolvedStartupApp != nil,
                   self.textInsertionService.captureActiveApp().bundleId != initialActiveApp.bundleId {
                    self.abortActiveRecordingImmediately(sessionMessage: String(localized: "Cancelled"))
                    self.finishCancellation(message: String(localized: "Cancelled"))
                    return
                }
                if selectedInputUsesBluetooth, self.mediaPauseEnabled {
                    self.recordingRestoresSystemAudio = await self.mediaPlaybackService.pauseImmediatelyIfPlaying()
                    try Task.checkCancellation()
                    guard self.activeDictationSessionID == sessionID else { return }
                }
                if self.audioDuckingEnabled {
                    self.audioDuckingService.prepareDucking()
                    self.recordingRestoresSystemAudio = true
                }
                if let immediateAudioStartResult {
                    try immediateAudioStartResult.get()
                } else {
                    try await self.audioRecordingService.startRecordingAsync(
                        requestUptimeNanoseconds: requestUptimeNanoseconds
                    )
                }
                guard !Task.isCancelled,
                      self.activeDictationSessionID == sessionID,
                      self.state == .recording else {
                    return
                }
                if let resolvedStartupApp {
                    var currentURL = resolvedStartupApp.url
                    if resolveWebsiteBeforeRecording, let bundleID = resolvedStartupApp.bundleId {
                        currentURL = await self.textInsertionService.resolveBrowserURL(bundleId: bundleID)
                    }
                    try Task.checkCancellation()
                    guard self.activeDictationSessionID == sessionID, self.state == .recording else { return }
                    guard self.textInsertionService.captureActiveApp().bundleId == resolvedStartupApp.bundleId,
                          currentURL == resolvedStartupApp.url else {
                        self.abortActiveRecordingImmediately(sessionMessage: String(localized: "Cancelled"))
                        self.finishCancellation(message: String(localized: "Cancelled"))
                        return
                    }
                }
                self.completeRecordingStart(
                    forcedWorkflowId: forcedWorkflowId,
                    sessionID: sessionID,
                    requestUptimeNanoseconds: requestUptimeNanoseconds,
                    startTimestamp: startTimestamp,
                    audioStartTimestamp: audioStartTimestamp,
                    selectedInputUsesBluetooth: selectedInputUsesBluetooth,
                    initialForcedWorkflow: initialForcedWorkflow,
                    resolvedStartupApp: resolvedStartupApp,
                    websiteResolvedBeforeRecording: resolveWebsiteBeforeRecording
                )
            } catch is CancellationError {
                if self.activeDictationSessionID == sessionID {
                    self.restoreRecordingSideEffects()
                }
                logger.info("Recording preparation cancelled")
            } catch {
                guard self.activeDictationSessionID == sessionID else { return }
                self.handleRecordingStartFailure(
                    error,
                    sessionID: sessionID,
                    resolvedInputSelection: resolvedInputSelection
                )
            }
        }
    }

    /// A workflow shortcut completed the chord whose first key started this dictation. The
    /// recording is dropped without transcription, and the workflow shortcut starts its own.
    private func dropDictationForWorkflowShortcut() {
        if pendingHotkeyDictationStart != nil {
            pendingHotkeyDictationStart = nil
            pendingHotkeyStartTask?.cancel()
            pendingHotkeyStartTask = nil
            return
        }
        let isStarting = state == .processing && recordingStartTask != nil
        guard state == .recording || isStarting, !isStopInFlight else { return }
        logger.info("Dropping the dictation for the workflow shortcut that completes its chord")
        abortActiveRecordingImmediately(sessionMessage: String(localized: "Cancelled"))
        resetDictationState()
    }

    private func handleHotkeyDictationStart(
        forcedWorkflowId: UUID? = nil,
        requestUptimeNanoseconds: UInt64
    ) {
        guard state == .processing || state == .inserting else {
            startRecording(
                forcedWorkflowId: forcedWorkflowId,
                requestUptimeNanoseconds: requestUptimeNanoseconds
            )
            return
        }

        if pendingHotkeyDictationStart == nil {
            pendingHotkeyDictationStart = PendingHotkeyDictationStart(
                forcedWorkflowId: forcedWorkflowId,
                requestUptimeNanoseconds: requestUptimeNanoseconds
            )
            logger.info(
                "Queued dictation start while state=\(String(describing: self.state), privacy: .public)"
            )
        } else {
            logger.info("Keeping existing queued dictation start")
        }

        if state == .inserting {
            if isInsertingUndeliveredTranscript || isProcessingStandaloneWorkflow {
                // The active operation starts the queued dictation after it releases the target.
            } else if actionFeedbackMessage != nil {
                indicatorFeedbackLifetime.finishImmediately()
            } else {
                scheduleInsertingReset(after: .seconds(actionDisplayDuration))
            }
        }
    }

    private func beginRecordingPreparation() {
        lastDictationError = nil
        promptPaletteHandler.hide()
        recentTranscriptionPaletteHandler.hide()
        // The editor has the keyboard focus, so the new dictation would be inserted into it.
        lastDictationCorrectionHandler.cancel()
        modelManager.cancelAutoUnloadTimer()
        state = .recording
        partialText = ""
        isStopInFlight = false
        recordingStartTime = nil
        stopRecordingTimer()
    }

    private func completeRecordingStart(
        forcedWorkflowId: UUID?,
        sessionID: UUID,
        requestUptimeNanoseconds: UInt64,
        startTimestamp: TimeInterval,
        audioStartTimestamp: UInt64,
        selectedInputUsesBluetooth: Bool,
        initialForcedWorkflow: Workflow?,
        resolvedStartupApp: (name: String?, bundleId: String?, url: String?)? = nil,
        websiteResolvedBeforeRecording: Bool = false
    ) {
        guard activeDictationSessionID == sessionID else { return }

        let audioStartCompletedTimestamp = DispatchTime.now().uptimeNanoseconds
        let audioStartMs = Self.elapsedMilliseconds(
            from: audioStartTimestamp,
            to: audioStartCompletedTimestamp
        )
        let requestToAudioStartMs = Self.elapsedMilliseconds(
            from: requestUptimeNanoseconds,
            to: audioStartCompletedTimestamp
        )
        let prerollMs = audioRecordingService.lastPrerollMilliseconds
        updateLatencyTrace(sessionID: sessionID) { $0.prerollMs = prerollMs }
        promptPaletteHandler.hide()
        recentTranscriptionPaletteHandler.hide()
        modelManager.cancelAutoUnloadTimer()
        if selectedInputUsesBluetooth {
            logger.info("Skipping recording start sound for Bluetooth input device")
        }
        if mediaPauseEnabled, !selectedInputUsesBluetooth {
            recordingRestoresSystemAudio = true
            mediaPlaybackService.pauseIfPlaying()
        }
        if audioDuckingEnabled {
            recordingRestoresSystemAudio = true
            pendingRecordingAudioDuckingLevel = max(0, min(1, Float(audioDuckingLevel)))
        } else {
            pendingRecordingAudioDuckingLevel = nil
        }
        state = .recording
        // Reset hotkey timer so hybrid threshold counts from recording readiness,
        // not from the key press or Bluetooth route preparation.
        hotkeyService.resetKeyDownTime()
        partialText = ""
        isStopInFlight = false
        recordingStartTime = Date()
        startRecordingTimer()
        startSilenceEndpointMonitorIfNeeded(sessionID: sessionID)
        speechGate.start { [weak audioRecordingService] offset in
            audioRecordingService?.getBufferDelta(since: offset) ?? ([], 0)
        }

        let contextStartTimestamp = CFAbsoluteTimeGetCurrent()
        // Match the rule after the audio engine is live. When live-field insertion
        // is enabled, reuse the target captured at the recording request so a slow
        // microphone route cannot move the transcript to a newly focused field.
        let liveFieldCapture = pendingLiveFieldCapture
        pendingLiveFieldCapture = nil
        let currentActiveApp = textInsertionService.captureActiveApp()
        let activeApp: (name: String?, bundleId: String?, url: String?)
        if let resolvedStartupApp {
            activeApp = resolvedStartupApp
        } else if let liveFieldCapture,
           textInsertionService.pinnedInsertionTargetIsFocused(
            liveFieldCapture.pinnedTarget,
            knownActiveBundleIdentifier: currentActiveApp.bundleId
           ) {
            activeApp = currentActiveApp
        } else {
            activeApp = liveFieldCapture?.activeApp ?? currentActiveApp
        }
        pinnedInsertionTarget = liveFieldCapture?.pinnedTarget
        capturedActiveApp = activeApp
        capturedSelectedText = nil
        clearScreenContextCapture()
        activeAppIcon = nil

        if let forcedWorkflow = initialForcedWorkflow {
            applyWorkflowMatch(workflowService.forcedWorkflowMatch(for: forcedWorkflow), activeApp: activeApp)
        } else if let workflowMatch = workflowService.matchWorkflow(bundleIdentifier: activeApp.bundleId, url: activeApp.url) {
            applyWorkflowMatch(workflowMatch, activeApp: activeApp)
        } else {
            clearActiveRuleState()
        }
        startScreenContextCaptureIfNeeded(bundleIdentifier: activeApp.bundleId)
        guard ensureSubmitKeySuppressionAvailable() else { return }
        beginTargetAppAccessibilityObservationIfNeeded(
            bundleIdentifier: activeApp.bundleId
        )
        applyEffectiveMicrophoneGainToAudioServices()
        if selectedInputUsesBluetooth {
            // The asynchronous Bluetooth start only returns after the current
            // engine generation has produced a confirmed ready stream.
            firstRecordingAudioBufferSeen = true
            updateLatencyTrace(sessionID: sessionID) { trace in
                if trace.firstAudioBufferUptimeNanoseconds == nil {
                    trace.firstAudioBufferUptimeNanoseconds = audioStartCompletedTimestamp
                }
            }
        }
        updateRecordingStartCuePayload(activeApp: activeApp)
        let contextMs = (CFAbsoluteTimeGetCurrent() - contextStartTimestamp) * 1000

        beginLiveFieldTranscriptSessionIfEligible(
            sessionID: sessionID,
            activeApp: activeApp,
            preCapturedTarget: liveFieldCapture?.liveFieldTarget
        )
        hiddenLiveSessionAwaitsWebsiteWorkflow = !websiteResolvedBeforeRecording
            && forcedWorkflowId == nil
            && activeApp.bundleId != nil
            && hasApplicableWebsiteWorkflow(bundleIdentifier: activeApp.bundleId)
        startLiveStreaming(
            allowLiveTranscription: indicatorTranscriptPreviewEnabled
                || liveFieldTranscriptEnabled
                || externalStreamingDisplayCount > 0
        )
        refreshIncrementalWorkflowPostProcessing(forceRestart: true)
        // Cold and warm starts are reported separately, so read readiness before the prewarm.
        let engineReadyAtStart = modelManager.isTranscriptionEngineReady(engineOverrideId: effectiveEngineOverrideId)
        let readinessEngine = effectiveEngineOverrideId ?? modelManager.selectedProviderId
        updateLatencyTrace(sessionID: sessionID) {
            $0.recordEngineReadiness(engineReadyAtStart, engine: readinessEngine)
        }
        // A pending website workflow can still switch the engine; the URL resolution
        // prewarms once the workflow is settled.
        if !hiddenLiveSessionAwaitsWebsiteWorkflow {
            prewarmDictationModel()
        }
        scheduleDeferredRecordingMetadataCapture(
            sessionID: sessionID,
            activeApp: activeApp,
            forcedWorkflowId: forcedWorkflowId,
            resolveURL: !websiteResolvedBeforeRecording
        )

        let totalStartMs = (CFAbsoluteTimeGetCurrent() - startTimestamp) * 1000
        logger.info(
            "Recording started: requestToAudioStartMs=\(Self.formatMilliseconds(requestToAudioStartMs), privacy: .public), audioStartMs=\(Self.formatMilliseconds(audioStartMs), privacy: .public), contextMs=\(String(format: "%.1f", contextMs), privacy: .public), totalStartMs=\(String(format: "%.1f", totalStartMs), privacy: .public), prerollMs=\(String(format: "%.0f", prerollMs), privacy: .public)"
        )
    }

    private func handleRecordingStartFailure(
        _ error: Error,
        sessionID: UUID,
        resolvedInputSelection: ResolvedRecordingInputSelection
    ) {
        clearRecordingStartCueState()
        clearDeferredRecordingContext()
        endTargetAppAccessibilityObservation()
        restoreRecordingSideEffects()
        let errorMessage: String
        if let recordingError = error as? AudioRecordingService.AudioRecordingError,
           case .noMicrophoneDetected = recordingError {
            errorMessage = String(localized: "No mic detected.")
        } else if let recordingError = error as? AudioRecordingService.AudioRecordingError,
                  case .selectedInputDeviceIncompatible(let issue) = recordingError {
            audioDeviceService.markRecordingInputSelectionCompatibility(
                .incompatible(issue),
                selection: resolvedInputSelection
            )
            errorMessage = recordingError.localizedDescription
        } else {
            errorMessage = error.localizedDescription
        }
        failDictationSession(id: sessionID, error: errorMessage)
        showError(errorMessage, category: "recording")
        hotkeyService.cancelDictation()
    }

    /// Reads the target window once per recording, as soon as a workflow with screen
    /// context applies. Reading at the start captures what the user was looking at.
    /// A website workflow can match only after recording stopped, while processing waits
    /// for the browser URL, so the capture may also start then.
    private func startScreenContextCaptureIfNeeded(bundleIdentifier: String?) {
        guard screenContextTask == nil,
              state == .recording || state == .processing,
              matchedWorkflow?.usesScreenContext == true else { return }
        let capture = screenContextCapture
        screenContextTask = Task {
            await capture(bundleIdentifier)
        }
    }

    private func clearScreenContextCapture() {
        screenContextTask?.cancel()
        screenContextTask = nil
    }

    private func scheduleDeferredRecordingMetadataCapture(
        sessionID: UUID,
        activeApp: (name: String?, bundleId: String?, url: String?),
        forcedWorkflowId: UUID?,
        resolveURL: Bool = true
    ) {
        let metadataStartTimestamp = CFAbsoluteTimeGetCurrent()

        metadataCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }

            let selectedText = textInsertionService.getSelectedText()
            guard !Task.isCancelled else { return }
            capturedSelectedText = selectedText
            if let selectedText {
                logger.info("Captured selected text (\(selectedText.count) chars)")
            }

            if let bundleId = activeApp.bundleId,
               let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                activeAppIcon = NSWorkspace.shared.icon(forFile: appURL.path)
            } else {
                activeAppIcon = nil
            }

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - metadataStartTimestamp) * 1000
            logger.info("Deferred recording metadata captured in \(String(format: "%.1f", elapsedMs), privacy: .public)ms")
        }

        // Resolve browser URL asynchronously after recording has already started.
        // If a more specific URL workflow matches, update the active rule on the fly.
        // A forced workflow skips URL resolution (manual shortcut overrides app matching), unless
        // Greeting Lines or Paragraphs needs the URL to leave web chats alone. Then the URL is only
        // recorded.
        let recordsURLOnly = forcedWorkflowId != nil
        guard resolveURL, let bundleId = activeApp.bundleId,
              !recordsURLOnly || GreetingLineBreaker.needsBrowserURL(bundleIdentifier: bundleId) else { return }
        urlResolutionTask = Task { [weak self] in
            guard let self else { return nil }
            logger.info("URL resolution: starting for bundleId=\(bundleId)")
            let resolvedURL = await textInsertionService.resolveBrowserURL(bundleId: bundleId)
            logger.info("URL resolution: resolvedURL=\(resolvedURL ?? "nil"), state=\(String(describing: self.state))")
            guard state == .recording || state == .processing else {
                logger.info("URL resolution: skipped - state is \(String(describing: self.state))")
                return resolvedURL
            }
            // Insertion may no longer wait for this lookup, so it can finish after a newer
            // session started. Only the session that requested it may use the result.
            guard activeDictationSessionID == sessionID else {
                logger.info("URL resolution: skipped - session changed")
                return resolvedURL
            }
            guard let currentApp = capturedActiveApp, currentApp.bundleId == bundleId else {
                logger.info("URL resolution: skipped - bundleId mismatch")
                return nil
            }

            capturedActiveApp = (name: currentApp.name, bundleId: currentApp.bundleId, url: resolvedURL)
            if recordsURLOnly { return resolvedURL }
            let hiddenLiveSessionWasDeferred = hiddenLiveSessionAwaitsWebsiteWorkflow
            hiddenLiveSessionAwaitsWebsiteWorkflow = false

            guard let resolvedURL else {
                logger.info("URL resolution: no URL resolved")
                prewarmDictationModel()
                if hiddenLiveSessionWasDeferred, refreshLiveStreamingIfParamsChanged() {
                    refreshIncrementalWorkflowPostProcessing(forceRestart: true)
                }
                return nil
            }

            let workflowMatch = workflowService.matchWorkflow(bundleIdentifier: bundleId, url: resolvedURL)
            // The Always workflow matched while the URL was unknown. A website it excludes
            // leaves no match, so the recording continues without a workflow.
            let websiteExcludesAlwaysWorkflow = workflowMatch == nil
                && activeWorkflowMatch?.kind == .globalFallback
            if workflowMatch != nil || websiteExcludesAlwaysWorkflow {
                if let workflowMatch {
                    logger.info("URL resolution: matched workflow '\(workflowMatch.workflow.name)'")
                } else {
                    logger.info("URL resolution: the website is excluded from the Always workflow")
                }
                applyWorkflowMatch(workflowMatch, activeApp: capturedActiveApp)
                startScreenContextCaptureIfNeeded(bundleIdentifier: bundleId)
                prewarmDictationModel()
                let restartedLiveStreaming = refreshLiveStreamingIfParamsChanged()
                refreshIncrementalWorkflowPostProcessing(forceRestart: restartedLiveStreaming)
                return resolvedURL
            }

            prewarmDictationModel()
            // The URL can change the resolved output format of the current workflow.
            let startedDeferredLiveSession = hiddenLiveSessionWasDeferred
                && refreshLiveStreamingIfParamsChanged()
            refreshIncrementalWorkflowPostProcessing(forceRestart: startedDeferredLiveSession)
            logger.info("URL resolution: no workflow matched for URL \(resolvedURL)")
            return resolvedURL
        }
    }

    private var effectiveLanguageSelection: LanguageSelection {
        DictationLanguageResolver.resolve(
            workflow: matchedWorkflow,
            globalLanguageSelection: settingsViewModel.languageSelection
        )
    }

    private var effectiveLanguage: String? {
        effectiveLanguageSelection.requestedLanguage
    }

    private var effectiveTask: TranscriptionTask {
        return settingsViewModel.selectedTask
    }

    private var effectiveEngineOverrideId: String? {
        DictationTranscriptionOverrideResolver.engineId(for: matchedWorkflow)
    }

    private var effectiveCloudModelOverride: String? {
        DictationTranscriptionOverrideResolver.modelId(for: matchedWorkflow)
    }

    private var effectiveMicrophoneGain: MicrophoneGainSetting {
        microphoneGain(for: matchedWorkflow)
    }

    private var effectiveRuleName: String? {
        matchedWorkflow?.name
    }

    private var effectiveOutputFormat: String? {
        matchedWorkflow?.output.format
    }

    private func resolvedEffectiveOutputFormat(
        for activeApp: (name: String?, bundleId: String?, url: String?)
    ) -> String? {
        let storedFormat = effectiveOutputFormat
        let resolvedFormat = WorkflowOutputFormatResolver.resolvedFormat(
            storedFormat: storedFormat,
            bundleIdentifier: activeApp.bundleId,
            url: activeApp.url
        )
        if storedFormat != nil {
            logger.info(
                "Workflow output format resolved: stored=\(storedFormat ?? "nil", privacy: .public), resolved=\(resolvedFormat ?? "nil", privacy: .public), bundle=\(activeApp.bundleId ?? "nil", privacy: .public), url=\(activeApp.url ?? "nil", privacy: .public)"
            )
        }
        return resolvedFormat
    }

    /// Whether anything before insertion can depend on the browser URL: website triggers can
    /// change the matched workflow (language, engine, prompt, output, auto-enter, action),
    /// automatic output formats resolve by URL, and action and post-processor plugins receive it.
    /// Waits for the website workflow, then sends the finished recording through the
    /// resolved engine's live session if that engine streams dictation. Returns nil when
    /// batch transcription should handle the recording instead.
    private func transcribeRecordingThroughDeferredLiveSession(_ samples: [Float]) async -> TranscriptionResult? {
        if let pendingURLResolution = urlResolutionTask {
            _ = await pendingURLResolution.value
        }
        guard !Task.isCancelled else { return nil }
        let previewRequested = indicatorTranscriptPreviewEnabled
            || liveFieldTranscriptEnabled
            || externalStreamingDisplayCount > 0
        let engineOverrideId = effectiveEngineOverrideId
        let providerId = modelManager.selectedProviderId
        guard !previewRequested,
              modelManager.prefersLiveSessionForDictation(
                engineOverrideId: engineOverrideId,
                selectedProviderId: providerId
              ) else {
            return nil
        }
        let dictionaryProviderId = engineOverrideId ?? providerId
        let streamPrompt = dictionaryService.getTermsForPrompt(
            providerId: dictionaryProviderId,
            modelId: effectiveCloudModelOverride
        ) ?? ""
        let dictionaryTermHints = dictionaryService.getTermHints(providerId: dictionaryProviderId)
        let languageSelection = effectiveLanguageSelection
        let task = effectiveTask
        let cloudModelOverride = effectiveCloudModelOverride
        let normalizeNumbers = effectiveNumberNormalizationOverride
        let replay: @MainActor () async throws -> TranscriptionResult? = { [streamingHandler] in
            await streamingHandler.transcribeRecordingThroughLiveSession(
                samples,
                streamPrompt: streamPrompt,
                dictionaryTermHints: dictionaryTermHints,
                engineOverrideId: engineOverrideId,
                languageSelection: languageSelection,
                task: task,
                cloudModelOverride: cloudModelOverride,
                normalizeNumbers: normalizeNumbers
            )
        }
        // A stalled provider must not hold the stop path; on expiry the replay is
        // cancelled and batch transcription takes over with its own deadline.
        let audioDuration = Double(samples.count) / AudioRecordingService.targetSampleRate
        guard let deadline = transcriptionDeadlineProvider(audioDuration), deadline > 0 else {
            return try? await replay()
        }
        do {
            return try await runWithDeadline(deadline, operationName: "Live replay", replay)
        } catch {
            logger.warning("Live replay did not finish, using batch transcription: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func prewarmDictationModel() {
        modelManager.beginDictationModelPrewarm(
            engineOverrideId: effectiveEngineOverrideId,
            cloudModelOverride: effectiveCloudModelOverride
        )
    }

    /// Whether the website can still change the workflow in this app: a website workflow can
    /// match here, or the matched Always workflow excludes websites.
    private func hasApplicableWebsiteWorkflow(bundleIdentifier: String?) -> Bool {
        let websiteWorkflowCanMatch = workflowService.workflows.contains { workflow in
            guard workflow.isEnabled,
                  let trigger = workflow.trigger,
                  !trigger.websitePatterns.isEmpty else {
                return false
            }
            return trigger.appBundleIdentifiers.isEmpty
                || trigger.appBundleIdentifiers.contains(bundleIdentifier ?? "")
        }
        return websiteWorkflowCanMatch || matchedAlwaysWorkflowExcludesWebsites(inApp: bundleIdentifier)
    }

    /// Whether the current match is an Always workflow that the website can still exclude.
    /// Exclusions never matter when an app or website workflow matched instead.
    private func matchedAlwaysWorkflowExcludesWebsites(inApp bundleIdentifier: String?) -> Bool {
        guard let match = activeWorkflowMatch, match.kind == .globalFallback else { return false }
        return match.workflow.trigger?.dependsOnWebsite(inApp: bundleIdentifier) == true
    }

    /// Whether a website that the matched Always workflow excludes changes submitting during
    /// dictation: that workflow submits, or another Always workflow that can take over does.
    private func websiteExclusionCanChangeSubmit(bundleIdentifier: String?) -> Bool {
        matchedAlwaysWorkflowExcludesWebsites(inApp: bundleIdentifier)
            && workflowService.workflows.contains { workflow in
                workflow.isEnabled
                    && workflow.trigger?.kind == .global
                    && workflow.output.autoEnterMode == .duringDictation
            }
    }

    private func browserURLRequiredBeforeInsertion(bundleIdentifier: String?) -> Bool {
        // A forced workflow skips website matching; its URL lookup serves Greeting Lines, which
        // waits for it only when it would change the text.
        (forcedWorkflowId == nil && hasApplicableWebsiteWorkflow(bundleIdentifier: bundleIdentifier))
            || WorkflowOutputFormatResolver.isAutomaticFormat(effectiveOutputFormat)
            || effectiveActionPluginId != nil
            || PluginManager.shared?.postProcessors.isEmpty == false
    }

    private var shouldTrackTargetAppCorrectionLearning: Bool {
        correctionLearningAvailability == .available
    }

    /// Learning from corrections needs a Commercial license or an active Premium account, and the
    /// setting turned on. The same gate applies to edits after insertion and to Correct Last Dictation.
    var correctionLearningAvailability: CorrectionLearningAvailability {
        guard CalendarMeetingPremiumAccess.isGranted(
            hasCommercialLicense: licenseService?.hasCommercialLicense ?? false,
            hasPremiumEntitlement: premiumAccountService?.hasPremiumEntitlement ?? false
        ) else { return .requiresLicense }
        return UserDefaults.standard.bool(forKey: UserDefaultsKeys.targetAppCorrectionLearningEnabled)
            ? .available
            : .turnedOff
    }

    /// The App Store edition does not offer learning from corrections (see
    /// `PremiumFeatureID.editionFeatures`), so Correct Last Dictation only corrects and copies there.
    private var lastDictationCorrectionLearningAvailability: CorrectionLearningAvailability {
        #if APPSTORE
        .notOffered
        #else
        correctionLearningAvailability
        #endif
    }

    private var effectiveNumberNormalizationOverride: Bool? {
        matchedWorkflow?.output.numberNormalizationMode.overrideValue
    }

    private var effectiveActionPluginId: String? {
        matchedWorkflow?.output.targetActionPluginId
    }

    private var effectiveAutoEnterMode: WorkflowAutoEnterMode {
        let mode = matchedWorkflow?.output.autoEnterMode ?? .never
        return mode.isAvailable ? mode : .never
    }

    private var requiresVisiblePostProcessingPhase: Bool {
        matchedWorkflow?.isManuallyRunnable == true
            || effectiveOutputFormat != nil
            || effectiveActionPluginId != nil
            || !PluginManager.shared.postProcessors.isEmpty
    }

    private func updateSubmitOnEnterAvailability() {
        hotkeyService.submitOnEnterSessionID = state == .recording && effectiveAutoEnterMode == .duringDictation
            ? activeDictationSessionID : nil
        submitAvailabilityMonitor?.cancel()
        submitAvailabilityMonitor = nil
        guard let sessionID = hotkeyService.submitOnEnterSessionID else { return }
        // Secure Input and event-tap loss can happen without delivering a key event.
        submitAvailabilityMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
                guard let self, self.activeDictationSessionID == sessionID,
                      self.state == .recording, self.effectiveAutoEnterMode == .duringDictation else { return }
                guard self.ensureSubmitKeySuppressionAvailable() else { return }
            }
        }
    }

    private func ensureSubmitKeySuppressionAvailable() -> Bool {
        guard effectiveAutoEnterMode == .duringDictation,
              var reason = hotkeyService.keySuppressionUnavailableReason else { return true }
        if reason.isEventTapFailure {
            // The watchdog would re-arm or replace the tap within two seconds anyway.
            hotkeyService.recoverEventTapNow()
            guard let remainingReason = hotkeyService.keySuppressionUnavailableReason else {
                logger.info("Enter submission: event tap recovered before rejecting the recording, reason=\(reason.rawValue, privacy: .public)")
                return true
            }
            reason = remainingReason
        }
        logger.warning("Enter submission unavailable, ending the recording: reason=\(reason.rawValue, privacy: .public)")
        let message = Self.submitKeySuppressionUnavailableMessage(for: reason)
        abortActiveRecordingImmediately(sessionMessage: message)
        showError(message, category: "recording", code: reason.rawValue)
        return false
    }

    static func submitKeySuppressionUnavailableMessage(for reason: HotkeyService.KeySuppressionUnavailableReason) -> String {
        switch reason {
        case .accessibilityNotGranted:
            return AccessibilityPermissionPane.text(
                legacy: localizedAppText(
                    "Enter submission is unavailable. Check Accessibility access and restart TypeWhisper, or choose another Enter option.",
                    de: "Absenden mit Enter ist nicht verfügbar. Prüfe die Bedienungshilfen und starte TypeWhisper neu oder wähle eine andere Enter-Option."
                ),
                deviceControl: localizedAppText(
                    "Enter submission is unavailable. Check the Device Control and Data Access permission and restart TypeWhisper, or choose another Enter option.",
                    de: "Absenden mit Enter ist nicht verfügbar. Prüfe die Berechtigung „Gerätesteuerung und Datenzugriff“ und starte TypeWhisper neu oder wähle eine andere Enter-Option.",
                    ja: "Enter キーで送信できません。「デバイスの制御とデータへのアクセス」の権限を確認して TypeWhisper を再起動するか、別の Enter オプションを選択してください。",
                    zh: "无法使用 Enter 发送。请检查“设备控制和数据访问”权限并重启 TypeWhisper，或选择其他 Enter 选项。"
                )
            )
        case .secureInput:
            return localizedAppText(
                "Enter submission is unavailable while Secure Input is on, for example in a password field. Leave that field or choose another Enter option.",
                de: "Absenden mit Enter ist nicht verfügbar, solange die sichere Eingabe aktiv ist, etwa in einem Passwortfeld. Verlasse das Feld oder wähle eine andere Enter-Option.",
                ja: "セキュア入力が有効な間 (パスワードフィールドなど) は Enter キーで送信できません。そのフィールドから移動するか、別の Enter オプションを選択してください。",
                zh: "“安全输入”启用期间（例如在密码栏中）无法使用 Enter 发送。请离开该输入栏，或选择其他 Enter 选项。",
                es: "El envío con Intro no está disponible mientras la entrada segura está activa, por ejemplo en un campo de contraseña. Sal de ese campo o elige otra opción de Intro.",
                ru: "Отправка по Enter недоступна, пока включён безопасный ввод, например в поле пароля. Выйдите из этого поля или выберите другое действие по Enter."
            )
        case .eventTapUnavailable, .eventTapDisabled, .listenOnlyEventTap:
            return localizedAppText(
                "Enter submission is unavailable because TypeWhisper can't intercept keys right now. Try again in a moment or choose another Enter option.",
                de: "Absenden mit Enter ist nicht verfügbar, weil TypeWhisper Tasten gerade nicht abfangen kann. Versuche es gleich noch einmal oder wähle eine andere Enter-Option.",
                ja: "TypeWhisper が現在キー入力を捕捉できないため、Enter キーで送信できません。しばらくしてからもう一度試すか、別の Enter オプションを選択してください。",
                zh: "TypeWhisper 目前无法拦截按键，因此无法使用 Enter 发送。请稍后重试，或选择其他 Enter 选项。",
                es: "El envío con Intro no está disponible porque TypeWhisper no puede interceptar teclas en este momento. Vuelve a intentarlo en un momento o elige otra opción de Intro.",
                ru: "Отправка по Enter недоступна, так как TypeWhisper сейчас не может перехватывать нажатия клавиш. Повторите попытку чуть позже или выберите другое действие по Enter."
            )
        }
    }

    /// `stoppedAfterSilence` marks the silence stop of a toggle dictation, which takes the same
    /// path as a second press of the shortcut and only announces its own reason.
    /// `capturesReleaseTail` keeps recording for a moment after a key stop, so the end of the
    /// last word still in the input is not cut off (#1896).
    private func stopDictation(
        submitRequested: Bool = false,
        stoppedAfterSilence: Bool = false,
        capturesReleaseTail: Bool = false
    ) {
        if state == .processing, recordingStartTask != nil, !isStopInFlight {
            cancelCurrentOperation()
            return
        }
        guard state == .recording, !isStopInFlight else { return }
        clearCancelWarning()
        if recordingStartTask != nil, !isRecordingInputReady {
            let cancelledMessage = String(localized: "Cancelled")
            abortActiveRecordingImmediately(sessionMessage: cancelledMessage)
            finishCancellation(message: cancelledMessage)
            return
        }
        isStopInFlight = true
        stopSilenceEndpointMonitor()
        let stopUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        updateLatencyTrace(sessionID: activeDictationSessionID) { $0.stopUptimeNanoseconds = stopUptimeNanoseconds }
        let canKeepFinalLiveInsertionQuiet = streamingHandler.hasActiveLiveTranscriptionSession
            && !requiresVisiblePostProcessingPhase
        // Stopped before the browser URL resolved: the hidden live session never started.
        // Captured here because the URL task may clear the marker before finalization runs.
        let hiddenLiveSessionWasDeferred = hiddenLiveSessionAwaitsWebsiteWorkflow && lastStreamingParams == nil
        state = .processing
        processingPhase = canKeepFinalLiveInsertionQuiet
            ? nil
            : String(localized: "Processing...")
        markActiveDictationSessionProcessingIfNeeded()
        // A push-to-talk recording interrupted by other keys is discarded without
        // transcription; its discard banner is announced instead.
        // After a key stop the microphone still records the release tail, so a spoken
        // announcement would end up in the recording. It follows once capture ends.
        if pendingPushToTalkDiscardMessage == nil, !capturesReleaseTail {
            if stoppedAfterSilence {
                accessibilityAnnouncementService.announceRecordingStoppedAfterSilence()
            } else {
                accessibilityAnnouncementService.announceRecordingStopped()
            }
        }
        stopFinalizationTask = dictationFocusTask { [weak self] in
            guard let self else { return }
            await finalizeStopDictation(
                submitRequested: submitRequested,
                hiddenLiveSessionWasDeferred: hiddenLiveSessionWasDeferred,
                capturesReleaseTail: capturesReleaseTail
            )
        }
    }

    private func finalizeStopDictation(
        submitRequested: Bool,
        hiddenLiveSessionWasDeferred: Bool,
        capturesReleaseTail: Bool
    ) async {
        var didStartTranscriptionTask = false
        defer {
            if Task.isCancelled {
                isStopInFlight = false
            }
            if !didStartTranscriptionTask {
                endTargetAppAccessibilityObservation()
                cancelIncrementalWorkflowPostProcessing()
                startQueuedDictationWithoutWaitingForFeedback()
            }
            stopFinalizationTask = nil
        }
        let sessionID = activeDictationSessionID

        clearRecordingStartCueState(resetReadiness: false)
        if let discardMessage = pendingPushToTalkDiscardMessage {
            pendingPushToTalkDiscardMessage = nil
            cancelLiveFieldTranscriptSession()
            streamingHandler.stop()
            speechGate.cancel()
            lastStreamingParams = nil
            skippedCloudPreviewParams = nil
            stopRecordingTimer()
            let discardedSamples = await audioRecordingService.stopRecording(
                policy: .immediate,
                bluetoothBehavior: bluetoothStopBehavior
            )
            restoreRecordingSideEffects()
            audioRecordingService.discardActiveRecoveryRecording()
            guard !Task.isCancelled else { return }
            if let sessionID {
                let discardedDuration = Double(discardedSamples.count) / AudioRecordingService.targetSampleRate
                updateLatencyTrace(sessionID: sessionID) { $0.recordingSeconds = discardedDuration }
                failDictationSession(id: sessionID, error: discardMessage)
            }
            showNotchFeedback(
                message: discardMessage,
                icon: "xmark.circle",
                duration: 1.8
            )
            return
        }

        let stopStart = CFAbsoluteTimeGetCurrent()
        func stopElapsedMs() -> String { String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - stopStart) * 1000) }

        let streamingParams = lastStreamingParams
        lastStreamingParams = nil
        skippedCloudPreviewParams = nil
        let previewFollowedDictationEngine = lastPreviewFollowsDictationEngine
        lastPreviewFollowsDictationEngine = true
        let streamingPreviewWasHidden = lastStreamingPreviewHidden || hiddenLiveSessionWasDeferred
        lastStreamingPreviewHidden = false
        stopRecordingTimer()
        let stopPolicy = Self.finalizingStopPolicy(capturesReleaseTail: capturesReleaseTail)
        var samples = await audioRecordingService.stopRecording(
            policy: stopPolicy,
            bluetoothBehavior: bluetoothStopBehavior
        )
        // Taken after the release tail, so a last word the preview shows during it is kept.
        let previewText = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let recordingUsedBluetoothInput = recordingUsesBluetoothInput
        restoreRecordingSideEffects()
        guard !Task.isCancelled else { return }
        if capturesReleaseTail {
            accessibilityAnnouncementService.announceRecordingStopped()
        }
        logger.info("Stop timing: stopRecording done elapsedMs=\(stopElapsedMs(), privacy: .public), previewTextLength=\(previewText.count, privacy: .public)")
        let recordingIsDigitalSilence = !samples.isEmpty && isDigitalSilence(samples)
        let rawDuration = Double(samples.count) / AudioRecordingService.targetSampleRate
        let speechCheckApplies = !recordingIsDigitalSilence && rawDuration >= DictationSpeechGate.minimumDuration
        var speechVerdict: DictationSpeechGate.Verdict?
        if hiddenLiveSessionWasDeferred, speechCheckApplies {
            // This take reaches its engine only now, so a take without speech is not sent.
            speechVerdict = await speechGate.verdict(for: samples)
            guard !Task.isCancelled else { return }
        }
        let liveSessionResultBeforePreviewFallback: TranscriptionResult?
        // A live session that lost audio, failed to finalize or stopped returning text
        // leaves a preview that may miss part of the recording, so the full recording
        // is transcribed instead.
        var liveSessionFailed = false
        if recordingIsDigitalSilence {
            // Exact zeros carry no speech: don't replay them through a deferred live
            // session or wait for an active one to finalize.
            streamingHandler.stop()
            liveSessionResultBeforePreviewFallback = nil
        } else if hiddenLiveSessionWasDeferred,
           speechVerdict != .noSpeech,
           let replayedResult = await transcribeRecordingThroughDeferredLiveSession(samples) {
            liveSessionResultBeforePreviewFallback = replayedResult
        } else if previewFollowedDictationEngine {
            let liveSessionFinish = await streamingHandler.finish(finalSamples: samples)
            liveSessionResultBeforePreviewFallback = liveSessionFinish.result
            if case .failed = liveSessionFinish {
                liveSessionFailed = true
            }
        } else {
            // The live session ran on a preview-only engine; its text is display-only
            // and the final transcription comes from the dictation engine below. Don't
            // await the preview's (possibly network-bound) finalization — cancel it.
            streamingHandler.stop()
            liveSessionResultBeforePreviewFallback = nil
        }
        guard !Task.isCancelled else { return }
        logger.info("Stop timing: streamingHandler.finish done elapsedMs=\(stopElapsedMs(), privacy: .public), resultTextLength=\(liveSessionResultBeforePreviewFallback?.text.count ?? -1, privacy: .public), liveSessionFailed=\(liveSessionFailed, privacy: .public)")
        var liveSessionResult = liveSessionResultBeforePreviewFallback.map {
            StreamingHandler.resultPreferringStablePreviewIfNeeded($0, stablePreview: previewText)
        }
        let hasPreviewText = !previewText.isEmpty

        // A failed live session's preview stopped early; the completion event carries
        // the final text instead. Preview text for digital silence is a hallucination.
        if !liveSessionFailed, !recordingIsDigitalSilence, !partialText.isEmpty {
            let elapsed = recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
            EventBus.shared.emit(.partialTranscriptionUpdate(PartialTranscriptionPayload(
                text: partialText,
                isFinal: true,
                elapsedSeconds: elapsed
            )))
        }

        let peakLevel = audioRecordingService.peakRawAudioLevel
        updateLatencyTrace(sessionID: sessionID) { $0.recordingSeconds = rawDuration }
        if previewFollowedDictationEngine,
           !streamingPreviewWasHidden,
           !liveSessionFailed,
           !hasConfirmedTranscriptionResultText(liveSessionResult),
           let previewResult = stableLivePreviewFallbackResult(
            previewText: previewText,
            streamingParams: streamingParams,
            duration: rawDuration
           ) {
            liveSessionResult = previewResult
        }
        // Text from a distinct preview engine, a hidden live session or a failed live
        // session never becomes the final result on its own, but its having recognized
        // speech still counts for the discard-quiet-clip gating — otherwise valid quiet
        // speech would be discarded before the dictation engine gets to transcribe it.
        let previewEngineConfirmedSpeech = (!previewFollowedDictationEngine || streamingPreviewWasHidden || liveSessionFailed)
            && StreamingHandler.isSubstantiveStablePreview(
                previewText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        let hasConfirmedText = hasConfirmedTranscriptionResultText(liveSessionResult)
            || previewEngineConfirmedSpeech
        if speechCheckApplies, !hasConfirmedText, speechVerdict == nil {
            speechVerdict = await speechGate.verdict(for: samples)
            guard !Task.isCancelled else { return }
        } else {
            speechGate.cancel()
        }
        let decision = classifyShortSpeech(
            rawDuration: rawDuration,
            peakLevel: peakLevel,
            hasConfirmedText: hasConfirmedText,
            isDigitalSilence: recordingIsDigitalSilence,
            speechVerdict: speechVerdict,
            transcribeShortQuietClipsAggressively: transcribeShortQuietClipsAggressively
        )
        let graceApplied = audioRecordingService.lastStopGraceCaptureApplied
        let releaseTail = audioRecordingService.lastStopReleaseTail
        let usedVoiceProcessing = audioRecordingService.lastStopUsedVoiceProcessing
        let inputTransport = sessionID.flatMap { dictationLatencyTraces[$0]?.inputTransport } ?? "unknown"

        // Notice level, unlike the other stop lines: info lines are not written to the
        // persistent log store, and this one is what a lost take is diagnosed from (#2239).
        logger.notice(
            "Stop finalized: rawDuration=\(String(format: "%.3f", rawDuration), privacy: .public)s, bufferedSamples=\(samples.count, privacy: .public), peakLevel=\(String(format: "%.4f", peakLevel), privacy: .public), inputTransport=\(inputTransport, privacy: .public), voiceProcessing=\(usedVoiceProcessing, privacy: .public), hasPreviewText=\(hasPreviewText, privacy: .public), previewTextLength=\(previewText.count, privacy: .public), hasConfirmedText=\(hasConfirmedText, privacy: .public), speechCheck=\(speechVerdict?.rawValue ?? "none", privacy: .public), elapsedMs=\(stopElapsedMs(), privacy: .public), stopPolicy=\(stopPolicy.logDescription, privacy: .public), graceApplied=\(graceApplied, privacy: .public), releaseTail=\(releaseTail.logDescription, privacy: .public), decision=\(decision.logDescription, privacy: .public)"
        )

        if decision != .transcribe {
            // The recording did stop; plugins such as Live Transcript close their panel on this event.
            EventBus.shared.emit(.recordingStopped(RecordingStoppedPayload(durationSeconds: rawDuration)))
        }

        switch decision {
        case .discardTooShort:
            cancelLiveFieldTranscriptSession()
            audioRecordingService.discardActiveRecoveryRecording()
            let errorMessage = String(localized: "Too short, hold the hotkey a bit longer")
            if let sessionID {
                failDictationSession(id: sessionID, error: errorMessage)
            }
            showNotchFeedback(
                message: errorMessage,
                icon: "waveform.badge.exclamationmark",
                duration: 1.8
            )
            return
        case .discardNoSpeech:
            cancelLiveFieldTranscriptSession()
            let errorMessage = String(localized: "No speech detected")
            if let sessionID {
                failDictationSession(id: sessionID, error: errorMessage)
            }
            guard keepsRecoveryRecordingAfterNoSpeech(
                rawDuration: rawDuration,
                isDigitalSilence: recordingIsDigitalSilence
            ) else {
                audioRecordingService.discardActiveRecoveryRecording()
                showNotchFeedback(
                    message: errorMessage,
                    icon: "mic.slash",
                    duration: 2.0
                )
                return
            }
            // Issue #2239: the check can be wrong about a take this long, so its audio
            // stays recoverable, and the error log keeps what the check read.
            let recoveryPreservation = audioRecordingService.preserveActiveRecoveryRecordingResult()
            let diagnosticCode = Self.noSpeechDiagnosticCode(
                rawDuration: rawDuration,
                peakLevel: peakLevel,
                inputTransport: inputTransport,
                usedVoiceProcessing: usedVoiceProcessing,
                speechVerdict: speechVerdict
            )
            logger.notice("No speech detected in a long take, recording kept=\(recoveryPreservation.newlyPreservedURL != nil, privacy: .public): \(diagnosticCode, privacy: .public)")
            errorLogService.addEntry(message: errorMessage, category: "recording", code: diagnosticCode)
            showRecoveryAwareFeedback(
                message: errorMessage,
                icon: "mic.slash",
                duration: 2.0,
                recoveryPreservation: recoveryPreservation
            )
            return
        case .discardDigitalSilence:
            cancelLiveFieldTranscriptSession()
            audioRecordingService.discardActiveRecoveryRecording()
            logger.warning("Recording contained only digital silence - input delivered no signal, bluetooth=\(recordingUsedBluetoothInput, privacy: .public)")
            let errorMessage = Self.digitalSilenceMessage(usedBluetoothInput: recordingUsedBluetoothInput)
            if let sessionID {
                failDictationSession(id: sessionID, error: errorMessage)
            }
            showNotchFeedback(
                message: errorMessage,
                icon: "mic.slash",
                duration: 4.0,
                isError: true,
                errorCategory: "recording"
            )
            return
        case .transcribe:
            break
        }

        samples = paddedSamplesForFinalTranscription(samples, rawDuration: rawDuration)

        let saveAudio = UserDefaults.standard.bool(forKey: UserDefaultsKeys.saveAudioWithHistory)
        let audioSamplesForHistory: [Float]? = saveAudio ? samples : nil

        let audioDuration = Double(samples.count) / AudioRecordingService.targetSampleRate
        EventBus.shared.emit(.recordingStopped(RecordingStoppedPayload(
            durationSeconds: audioDuration
        )))

        processingPhase = if liveSessionResult == nil {
            String(localized: "Transcribing...")
        } else if requiresVisiblePostProcessingPhase {
            String(localized: "Processing...")
        } else {
            nil
        }

        guard !Task.isCancelled else { return }
        let usedLiveSessionResult = liveSessionResult != nil
        let accessibilityObservationLease = targetAppAccessibilityObservationLease
        // Incremental results are only valid for a final text from the same live session.
        let incrementalPostProcessing = usedLiveSessionResult ? incrementalWorkflowPostProcessing : nil
        // Segments sent while recording used tokens even when the final text cannot reuse them.
        let incrementalLLMUsage = incrementalWorkflowPostProcessing?.usage
        if !usedLiveSessionResult {
            incrementalWorkflowPostProcessing?.cancel()
        }
        incrementalWorkflowPostProcessing = nil
        transcriptionTask = dictationFocusTask { [self] in
            var didTransferAccessibilityObservationLease = false
            defer {
                if !didTransferAccessibilityObservationLease {
                    finishTargetAppAccessibilityObservation(
                        accessibilityObservationLease
                    )
                }
                incrementalPostProcessing?.cancel()
                startQueuedDictationWithoutWaitingForFeedback()
            }
            do {
                // Only wait for browser URL resolution when something before insertion depends
                // on the URL. Otherwise history metadata picks it up after insertion.
                let pendingURLResolution = urlResolutionTask
                if let pendingURLResolution {
                    if browserURLRequiredBeforeInsertion(bundleIdentifier: capturedActiveApp?.bundleId) {
                        _ = await pendingURLResolution.value
                        logger.info("Stop timing: urlResolutionTask done elapsedMs=\(stopElapsedMs(), privacy: .public)")
                    } else {
                        logger.info("Stop timing: urlResolutionTask not needed before insertion elapsedMs=\(stopElapsedMs(), privacy: .public)")
                    }
                }

                let activeApp = capturedActiveApp ?? textInsertionService.captureActiveApp()
                let resolvedOutputFormat = self.resolvedEffectiveOutputFormat(for: activeApp)
                let languageSelection = effectiveLanguageSelection
                let language = languageSelection.requestedLanguage
                let languageCandidates = languageSelection.selectedCodes
                let task = effectiveTask
                let engineOverride = effectiveEngineOverrideId
                let cloudModelOverride = effectiveCloudModelOverride
                let primaryEngineId = engineOverride ?? modelManager.selectedProviderId
                let dictionaryProviderId = primaryEngineId

                let transcription: FinalTranscriptionOutput
                // nil for a live result: its session got the terms when it started.
                let primaryPromptChars: Int?
                if let liveSessionResult {
                    primaryPromptChars = nil
                    transcription = FinalTranscriptionOutput(
                        result: liveSessionResult,
                        modelId: modelManager.resolvedModelId(
                            engineOverrideId: engineOverride,
                            cloudModelOverride: cloudModelOverride
                        ),
                        modelDisplayName: modelManager.resolvedModelDisplayName(
                            engineOverrideId: engineOverride,
                            cloudModelOverride: cloudModelOverride
                        ),
                        usedRecoveryFallback: false
                    )
                } else {
                    let termsPrompt = dictionaryService.getTermsForPrompt(
                        providerId: dictionaryProviderId,
                        modelId: cloudModelOverride
                    )
                    primaryPromptChars = termsPrompt?.count ?? 0
                    transcription = try await transcribeFinalAudio(
                        audioSamples: samples,
                        languageSelection: languageSelection,
                        task: task,
                        primaryEngineId: primaryEngineId,
                        primaryCloudModelOverride: cloudModelOverride,
                        prompt: termsPrompt,
                        dictionaryTermHints: dictionaryService.getTermHints(providerId: dictionaryProviderId),
                        normalizeNumbers: effectiveNumberNormalizationOverride
                    )
                }
                let result = transcription.result
                let diagnostics = result.diagnosticSummary(audioDuration: audioDuration)
                updateLatencyTrace(sessionID: sessionID) { trace in
                    trace.finalTranscriptUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                    trace.recordFinalEngine(result.engineUsed)
                    trace.model = transcription.modelId
                    trace.usedLiveResult = usedLiveSessionResult
                }
                logger.info("Stop timing: final transcription ready elapsedMs=\(stopElapsedMs(), privacy: .public), usedLiveResult=\(usedLiveSessionResult, privacy: .public), engine=\(result.engineUsed, privacy: .public), model=\(transcription.modelId ?? "unknown", privacy: .public), usedRecoveryFallback=\(transcription.usedRecoveryFallback, privacy: .public), primaryPromptChars=\(primaryPromptChars.map(String.init) ?? "n/a", privacy: .public), \(diagnostics, privacy: .public)")

                // Bail out if a new recording started while we were transcribing
                guard !Task.isCancelled else { return }

                var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    handleLiveFieldTranscriptionFailure(stablePreviewText: previewText)
                    logger.info("Transcription returned empty text (duration: \(String(format: "%.2f", result.duration))s, engine: \(result.engineUsed))")
                    let recoveryPreservation = audioRecordingService
                        .preserveActiveRecoveryRecordingResult()
                    let errorMessage = String(localized: "No speech recognized")
                    if let sessionID {
                        failDictationSession(id: sessionID, error: errorMessage)
                    }
                    showRecoveryAwareFeedback(
                        message: errorMessage,
                        icon: "text.magnifyingglass",
                        duration: 2.0,
                        recoveryPreservation: recoveryPreservation
                    )
                    soundService.play(.error, enabled: soundFeedbackEnabled)
                    return
                }

                let actionPluginId = self.effectiveActionPluginId
                // An accepted physical submit survives a later browser URL workflow match.
                let autoEnterMode: WorkflowAutoEnterMode = submitRequested ? .duringDictation : self.effectiveAutoEnterMode
                let autoEnterResolution = WorkflowAutoEnterResolver.resolve(
                    text: text,
                    mode: autoEnterMode,
                    submitRequested: submitRequested
                )
                text = autoEnterResolution.text
                if autoEnterMode == .spokenCommand, autoEnterResolution.shouldPressEnter {
                    logger.info("Detected terminal spoken Enter command")
                }

                // A workflow can skip its model for short dictations, so the trace reports
                // whether the model ran rather than whether a handler exists.
                let modelPostProcessingRan = OSAllocatedUnfairLock(initialState: false)
                let llmHandler = buildLLMHandler(
                    detectedLanguage: result.detectedLanguage,
                    configuredLanguage: language,
                    resolvedOutputFormat: resolvedOutputFormat,
                    incrementalPostProcessing: incrementalPostProcessing,
                    stopTimingStart: stopStart,
                    modelPostProcessingRan: modelPostProcessingRan
                )
                // A Translation workflow writes its target language; the final corrections
                // read Han text by it.
                let llmOutputLanguage = self.matchedWorkflow?.outputLanguage

                guard !Task.isCancelled else { return }

                // Post-processing pipeline (priority-based)
                let llmStepName: String? = if llmHandler != nil {
                    if self.matchedWorkflow != nil {
                        "Workflow"
                    } else {
                        "Translation"
                    }
                } else {
                    nil
                }
                self.processingPhase = self.requiresVisiblePostProcessingPhase
                    ? String(localized: "Processing...")
                    : nil
                await metadataCaptureTask?.value
                let ppContext = PostProcessingContext(
                    appName: activeApp.name,
                    bundleIdentifier: activeApp.bundleId,
                    url: activeApp.url,
                    language: language,
                    ruleName: self.effectiveRuleName,
                    selectedText: self.capturedSelectedText
                )
                let dictationContext = DictationRuntimeContext(
                    engineId: result.engineUsed,
                    modelId: transcription.modelId,
                    configuredLanguage: language,
                    configuredLanguageCandidates: languageCandidates,
                    detectedLanguage: result.detectedLanguage
                )
                // Greeting Lines and Paragraphs can wait for a browser URL that is still being looked up.
                let browserURLLookup = activeApp.url == nil ? urlResolutionTask : nil
                // Every LLM request of this dictation, including fallbacks, retries and segments.
                let llmUsage = LLMUsageLedger()
                let ppResult = try await LLMUsageLedger.$current.withValue(llmUsage) {
                    try await postProcessingPipeline.process(
                        text: text, context: ppContext, dictationContext: dictationContext, llmHandler: llmHandler,
                        outputFormat: resolvedOutputFormat,
                        llmStepName: llmStepName,
                        normalizeNumbers: self.effectiveNumberNormalizationOverride,
                        llmFailureFallbackText: actionPluginId == nil ? text : nil,
                        // Snippet and correction usage counters are saved after insertion.
                        deferUsageCountSaves: true,
                        pendingBrowserURL: browserURLLookup.map { lookup in
                            {
                                #if DEBUG
                                self.testingBrowserURLWaitStarted?()
                                #endif
                                return await lookup.value
                            }
                        },
                        llmOutputLanguage: llmOutputLanguage
                    )
                }
                // A cancel during a step that waits (the browser URL for Greeting Lines) ends the
                // dictation here, before its text is recorded or inserted.
                guard !Task.isCancelled else {
                    saveDeferredPostProcessingUsageCounts()
                    return
                }
                llmUsage.merge(incrementalLLMUsage)
                text = ppResult.text
                let postProcessingFallback = ppResult.fallback
                if let postProcessingFallback {
                    errorLogService.addEntry(
                        message: localizedAppText(
                            "\(postProcessingFallback.failedStep) post-processing failed. Raw transcription fallback selected. \(postProcessingFallback.reason)",
                            de: "\(postProcessingFallback.failedStep)-Nachbearbeitung fehlgeschlagen. Rohtext-Fallback ausgewählt. \(postProcessingFallback.reason)",
                            es: "Falló el posprocesamiento de \(postProcessingFallback.failedStep). Se eligió el respaldo con la transcripción sin procesar. \(postProcessingFallback.reason)",
                            ru: "Не удалось обработать текст через \(postProcessingFallback.failedStep). Используется исходная расшифровка. \(postProcessingFallback.reason)"
                        ),
                        category: "prompt"
                    )
                }
                let shouldAutoEnterAfterInsertion = actionPluginId == nil
                    && WorkflowAutoEnterResolver.shouldPressEnterAfterInsertion(
                        mode: autoEnterMode,
                        resolution: autoEnterResolution,
                        insertedText: text,
                        usedRawTranscriptionFallback: postProcessingFallback != nil
                    )
                logger.info("Stop timing: post-processing done elapsedMs=\(stopElapsedMs(), privacy: .public)")
                updateLatencyTrace(sessionID: sessionID) { trace in
                    trace.postProcessingDoneUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                    trace.llmPostProcessing = modelPostProcessingRan.withLock { $0 }
                }
                // The same measurements as the "Dictation latency" log line, kept with the entry.
                let dictationTiming = sessionID
                    .flatMap { dictationLatencyTraces[$0] }
                    .map(HistoryDictationTiming.init(trace:))
                let transcriptionID = sessionID ?? UUID()
                let completionTimestamp = Date()
                recentTranscriptionStore.recordTranscription(
                    id: transcriptionID,
                    finalText: text,
                    timestamp: completionTimestamp,
                    appName: activeApp.name,
                    appBundleIdentifier: activeApp.bundleId
                )

                partialText = ""
                var insertedTextForCorrectionTracking: String?
                var undeliveredTranscript: UndeliveredTranscript?
                var copiedForManualPaste = false
                let makeUndeliveredTranscript = { (reason: UndeliveredTranscript.Reason, outputFormat: String?) in
                    UndeliveredTranscript(
                        text: text,
                        rawTranscript: result.text,
                        outputFormat: outputFormat,
                        reason: reason,
                        completion: DictationInsertionCompletion(
                            id: transcriptionID,
                            providerId: result.engineUsed,
                            modelId: transcription.modelId
                        )
                    )
                }
                var targetAppCorrectionBaseline: TextInsertionService.FocusedTextObservation?
                let modelDisplayName = transcription.modelDisplayName
                var pipelineSteps = ppResult.appliedSteps
                if postProcessingFallback != nil {
                    pipelineSteps.append(localizedAppText("Raw transcription fallback", de: "Rohtext-Fallback"))
                }
                if transcription.usedRecoveryFallback {
                    pipelineSteps.append(localizedAppText("Recovery fallback", de: "Recovery-Fallback"))
                }

                var didInsertText = false
                // Route to action plugin or insert text
                // The action's result appears in the banner; VoiceOver hears it after the
                // transcription announcement below.
                var actionResultAnnouncement: String?
                // A paste whose verification still runs when the insertion returns (#2181).
                var deferredPasteVerification: Task<TextInsertionService.PasteVerification, Never>?
                if let actionPluginId,
                   let actionPlugin = PluginManager.shared.actionPlugin(for: actionPluginId) {
                    cancelLiveFieldTranscriptSession()
                    try await executeActionPlugin(
                        actionPlugin, pluginId: actionPluginId, text: text,
                        activeApp: activeApp, language: language, originalText: result.text
                    )
                    actionResultAnnouncement = actionFeedbackMessage
                    pinnedInsertionTarget = nil
                    updateLatencyTrace(sessionID: sessionID) { trace in
                        trace.insertion = .actionPlugin
                        trace.insertionUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                    }
                } else {
                    let contextualInsertionEnabled = DictationInsertionTextFormatter.contextualInsertionEnabled()
                    let insertionContext: TextInsertionService.InsertionContext? = if contextualInsertionEnabled {
                        liveFieldTranscriptSession?.originalInsertionContext
                            ?? pinnedInsertionTarget?.originalInsertionContext
                            ?? textInsertionService.captureInsertionContext()
                    } else {
                        nil
                    }
                    let insertionText = DictationInsertionTextFormatter.textForInsertion(
                        text,
                        insertionContext: insertionContext,
                        contextualInsertionEnabled: contextualInsertionEnabled,
                        standaloneValueFinalPeriodCleanupEnabled: DictationInsertionTextFormatter
                            .standaloneValueFinalPeriodCleanupEnabled()
                    )
                    let shouldObservePostInsertionEdits = (
                        shouldTrackTargetAppCorrectionLearning
                            || improveTypeWhisperCaptureEnabled
                    ) && resolvedOutputFormat == nil
                    var shouldUseNormalInsertion = true
                    var insertionResult: TextInsertionService.InsertionResult?

                    if resolvedOutputFormat == nil,
                       liveFieldTranscriptSession != nil,
                       let pinnedInsertionTarget,
                       !textInsertionService.pinnedInsertionTargetIsFocused(pinnedInsertionTarget) {
                        shouldUseNormalInsertion = await textInsertionService
                            .focusPinnedInsertionTarget(pinnedInsertionTarget)
                        if !shouldUseNormalInsertion {
                            undeliveredTranscript = makeUndeliveredTranscript(.textFieldChanged, nil)
                            cancelLiveFieldTranscriptSession()
                        }
                    }

                    if shouldUseNormalInsertion,
                       resolvedOutputFormat == nil,
                       let liveFieldTranscriptSession {
                        switch liveFieldTranscriptSession.finalize(with: insertionText) {
                        case .applied(let finalObservation):
                            shouldUseNormalInsertion = false
                            didInsertText = true
                            updateLatencyTrace(sessionID: sessionID) { trace in
                                let now = DispatchTime.now().uptimeNanoseconds
                                trace.insertion = .liveField
                                trace.insertionUptimeNanoseconds = now
                                trace.verifiedInsertionUptimeNanoseconds = now
                            }
                            targetAppCorrectionBaseline = shouldObservePostInsertionEdits
                                ? finalObservation
                                : nil
                            insertedTextForCorrectionTracking = insertionText
                            if shouldAutoEnterAfterInsertion {
                                if liveFieldTranscriptSession.targetIsCurrentlyFocused {
                                    try? await Task.sleep(for: .milliseconds(50))
                                    if liveFieldTranscriptSession.targetIsCurrentlyFocused {
                                        textInsertionService.simulateReturn()
                                    }
                                } else {
                                    logger.info(
                                        "Skipping Auto Enter because the pinned live-field target is no longer focused"
                                    )
                                }
                            }
                        case .detached(let hadAttemptedMutation, let allowsFocusedFallback):
                            shouldUseNormalInsertion = !hadAttemptedMutation
                                && (allowsFocusedFallback || pinnedInsertionTarget != nil)
                            if !shouldUseNormalInsertion {
                                undeliveredTranscript = makeUndeliveredTranscript(.textFieldChanged, nil)
                            }
                        }
                        self.liveFieldTranscriptSession = nil
                    } else if liveFieldTranscriptSession != nil {
                        shouldUseNormalInsertion = prepareLiveFieldSessionForNormalInsertion()
                        if !shouldUseNormalInsertion {
                            undeliveredTranscript = makeUndeliveredTranscript(.textFieldChanged, resolvedOutputFormat)
                        }
                    }

                    if shouldUseNormalInsertion,
                       let pinnedInsertionTarget,
                       !textInsertionService.pinnedInsertionTargetIsFocused(pinnedInsertionTarget) {
                        shouldUseNormalInsertion = await textInsertionService
                            .focusPinnedInsertionTarget(pinnedInsertionTarget)
                        if !shouldUseNormalInsertion {
                            undeliveredTranscript = makeUndeliveredTranscript(.textFieldChanged, resolvedOutputFormat)
                        }
                    }

                    if shouldUseNormalInsertion {
                        let learningPreInsertionObservation = shouldObservePostInsertionEdits
                            ? textInsertionService.captureFocusedTextObservation()
                            : nil
                        // Correction learning recaptures the field after insertion, so it
                        // needs the paste to have landed before insertText returns. Otherwise
                        // the dictation finishes right after the paste, and the verification
                        // reports a missed field later (#2181).
                        let answersOpenRequest = answerOpenTextRequest(
                            with: insertionText,
                            outputFormat: resolvedOutputFormat,
                            sessionID: sessionID
                        )
                        insertionResult = try await answersOpenRequest ? .pasted(verification: .notAwaited) : textInsertionService.insertText(
                            insertionText,
                            preserveClipboard: preserveClipboard,
                            autoEnter: shouldAutoEnterAfterInsertion,
                            outputFormat: resolvedOutputFormat,
                            awaitPasteVerification: learningPreInsertionObservation != nil,
                            detectMissedTextField: true,
                            deferMissedTextFieldDetection: true
                        )
                        deferredPasteVerification = textInsertionService.lastDeferredPasteVerification
                        if let insertionResult {
                            let timing = (answersOpenRequest ? nil : textInsertionService.lastInsertionTiming)
                                ?? TextInsertionService.InsertionTiming(
                                    insertedUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
                                    verifiedUptimeNanoseconds: nil
                                )
                            updateLatencyTrace(sessionID: sessionID) { trace in
                                trace.recordInsertion(insertionResult, timing: timing)
                            }
                        }
                        if case .pasted(.unverified(let reason))? = insertionResult {
                            logger.info(
                                "Text insertion paste could not be verified; continuing with clipboard paste fallback. reason=\(reason.rawValue, privacy: .public), app=\(activeApp.bundleId ?? "nil", privacy: .public)"
                            )
                        }
                        copiedForManualPaste = insertionResult == .copiedToClipboard
                        if insertionResult?.missedTextField == true {
                            undeliveredTranscript = makeUndeliveredTranscript(.noTextField, resolvedOutputFormat)
                        } else {
                            targetAppCorrectionBaseline = learningPreInsertionObservation.flatMap {
                                textInsertionService.recaptureFocusedTextObservation(matching: $0)
                            }
                            insertedTextForCorrectionTracking = insertionText
                            didInsertText = true
                        }
                    }
                    self.pinnedInsertionTarget = nil
                    if !didInsertText {
                        updateLatencyTrace(sessionID: sessionID) { $0.insertion = .notInserted }
                    }

                    if didInsertText {
                        logger.info("Stop timing: text inserted elapsedMs=\(stopElapsedMs(), privacy: .public)")
                        // Action-plugin runs never insert text and are out of scope for
                        // undo/restore (issue #999). A snapshot is only recorded when the
                        // insertion is verifiable: formatted output may transform the
                        // text, and unverified or unawaited pastes may not have landed
                        // yet, so neither can back a safe snapshot. The live-field
                        // finalize path produces no insertionResult and applies the text
                        // directly, which is verifiable.
                        let recordsUndoSnapshot = actionPluginId == nil && resolvedOutputFormat == nil
                        // Text that reached the field, the live field included, takes over from
                        // earlier insertions. A run that inserted nothing leaves them alone.
                        dictationInsertionGeneration += 1
                        let insertion = CompletedDictationInsertion(
                            generation: dictationInsertionGeneration,
                            recordingGeneration: dictationRecordingGeneration,
                            completion: DictationInsertionCompletion(
                                id: transcriptionID,
                                providerId: result.engineUsed,
                                modelId: transcription.modelId
                            ),
                            rawTranscript: result.text,
                            insertedText: insertionText,
                            appName: activeApp.name,
                            bundleIdentifier: activeApp.bundleId,
                            emitsTextInserted: !copiedForManualPaste
                        )
                        if let deferredPasteVerification {
                            finishDictationInsertion(
                                insertion,
                                after: deferredPasteVerification,
                                recordsUndoSnapshot: recordsUndoSnapshot,
                                undeliveredTranscript: makeUndeliveredTranscript(.noTextField, resolvedOutputFormat)
                            )
                        } else {
                            let insertionIsVerifiable: Bool
                            if !recordsUndoSnapshot {
                                insertionIsVerifiable = false
                            } else if let insertionResult {
                                switch insertionResult {
                                case .insertedViaAccessibility, .pasted(.verified):
                                    insertionIsVerifiable = true
                                case .pasted(.unverified), .pasted(.notAwaited), .copiedToClipboard:
                                    insertionIsVerifiable = false
                                }
                            } else {
                                insertionIsVerifiable = true
                            }
                            recordDictationInsertion(insertion, recordsUndoSnapshot: insertionIsVerifiable)
                        }
                    }
                }

                finishLatencyTraceAfterInsertion(
                    sessionID: sessionID,
                    deferredPasteVerification: deferredPasteVerification
                )

                if let insertedTextForCorrectionTracking {
                    let contributionContext: CorrectionContributionContext? = improveTypeWhisperCaptureEnabled
                        ? CorrectionContributionContext(
                            language: result.detectedLanguage ?? language,
                            engineId: result.engineUsed,
                            modelId: transcription.modelId
                        )
                        : nil
                    didTransferAccessibilityObservationLease = startTargetAppCorrectionLearningIfNeeded(
                        insertedText: insertedTextForCorrectionTracking,
                        baseline: targetAppCorrectionBaseline,
                        contributionContext: contributionContext,
                        accessibilityObservationLease: accessibilityObservationLease
                    )
                }

                // Keep the finished recording recoverable. The store's serial queue orders this
                // before the next recording replaces the active file, without blocking here.
                audioRecordingService.preserveActiveRecoveryRecordingInBackground(successful: true)
                soundService.play(.transcriptionSuccess, enabled: soundFeedbackEnabled)
                let wordCount = WordCount.count(in: text)
                let detectedLang = result.detectedLanguage ?? language
                accessibilityAnnouncementService.announceTranscriptionComplete(wordCount: wordCount)
                if let actionResultAnnouncement {
                    accessibilityAnnouncementService.announce(actionResultAnnouncement)
                }
                speechFeedbackService.speakAutomaticTranscription(text: text, language: detectedLang)
                lastTranscribedText = text
                lastTranscriptionLanguage = detectedLang

                if postProcessingFallback != nil {
                    let fallbackMessage = copiedForManualPaste
                        ? localizedAppText(
                            "AI post-processing failed. Raw transcription copied to the clipboard.",
                            de: "KI-Nachbearbeitung fehlgeschlagen. Rohtext in die Zwischenablage kopiert.",
                            ja: "AI後処理に失敗しました。未処理の文字起こしをクリップボードにコピーしました。",
                            zh: "AI 后处理失败。已将原始转录复制到剪贴板。",
                            es: "Falló el posprocesamiento con IA. Se copió la transcripción sin procesar al portapapeles.",
                            ru: "Не удалось обработать текст с помощью ИИ. Исходная расшифровка скопирована в буфер обмена."
                        )
                        : localizedAppText(
                            "AI post-processing failed — raw transcription inserted",
                            de: "KI-Nachbearbeitung fehlgeschlagen, Rohtext eingefügt",
                            ja: "AI後処理に失敗しました — 未処理の文字起こしを挿入しました"
                        )
                    // Without Accessibility, the paste hint below replaces this banner.
                    if !copiedForManualPaste {
                        showNotchFeedback(
                            message: fallbackMessage,
                            icon: "exclamationmark.triangle.fill",
                            duration: 4.0
                        )
                    }
                    // The text was delivered, so this stays a warning banner (the failure is
                    // already in the Error Log above), but the menu bar keeps it with a way to
                    // the LLM fallbacks on the Workflows page.
                    lastDictationError = ErrorSummary(message: fallbackMessage, settingsTab: .workflows)
                }
                // Shown after the fallback warning so the ⌘V hint stays visible, and names
                // the post-processing failure, whose own banner is skipped above.
                if copiedForManualPaste {
                    showManualPasteFeedback(leadingMessage: postProcessingFallback == nil ? nil : localizedAppText(
                        "AI post-processing failed.",
                        de: "KI-Nachbearbeitung fehlgeschlagen.",
                        ja: "AI後処理に失敗しました。",
                        zh: "AI 后处理失败。",
                        es: "Falló el posprocesamiento con IA.",
                        ru: "Не удалось обработать текст с помощью ИИ."
                    ))
                }
                // Shown last so it is not replaced: the transcript still needs a text field.
                if let undeliveredTranscript {
                    showUndeliveredTranscriptFeedback(undeliveredTranscript)
                }

                schedulePostInsertionPersistence(
                    CompletedDictation(
                        sessionID: sessionID,
                        transcriptionID: transcriptionID,
                        timestamp: completionTimestamp,
                        rawText: result.text,
                        finalText: text,
                        appName: activeApp.name,
                        appBundleIdentifier: activeApp.bundleId,
                        appURL: activeApp.url,
                        durationSeconds: audioDuration,
                        language: language,
                        detectedLanguage: detectedLang,
                        engineUsed: result.engineUsed,
                        modelUsed: modelDisplayName,
                        ruleName: self.effectiveRuleName,
                        wordsCount: wordCount,
                        historyEnabled: UserDefaults.standard.object(forKey: UserDefaultsKeys.historyEnabled) as? Bool ?? true,
                        historyClearGeneration: historyService.clearGeneration,
                        audioSamples: audioSamplesForHistory,
                        pipelineSteps: pipelineSteps.isEmpty ? nil : pipelineSteps,
                        llmUsage: llmUsage.usage,
                        timing: dictationTiming
                    ),
                    pendingURLResolution: activeApp.url == nil ? pendingURLResolution : nil
                )

                hideIndicatorAfterInsertion = didInsertText && Self.loadIndicatorHideAfterInsertion()
                beginFinalDictationFeedback()
                if actionFeedbackMessage != nil {
                    startActionFeedbackLifetime(duration: actionDisplayDuration)
                } else {
                    scheduleInsertingReset(after: Self.successfulInsertionDuration)
                }
            } catch {
                saveDeferredPostProcessingUsageCounts()
                guard !Task.isCancelled else { return }
                handleLiveFieldTranscriptionFailure(stablePreviewText: previewText)
                let recoveryPreservation = audioRecordingService
                    .preserveActiveRecoveryRecordingResult()
                EventBus.shared.emit(.transcriptionFailed(TranscriptionFailedPayload(
                    error: error.localizedDescription,
                    appName: capturedActiveApp?.name,
                    bundleIdentifier: capturedActiveApp?.bundleId
                )))
                if let sessionID {
                    failDictationSession(id: sessionID, error: error.localizedDescription)
                }
                showError(
                    error.localizedDescription,
                    category: "transcription",
                    recoveryPreservation: recoveryPreservation,
                    settingsTab: Self.settingsTab(
                        forTranscriptionError: error,
                        providerId: effectiveEngineOverrideId ?? modelManager.selectedProviderId
                    )
                )
                clearActiveRuleState()
                capturedActiveApp = nil
                activeAppIcon = nil
            }
            self.transcriptionTask = nil
        }
        didStartTranscriptionTask = true
        stopFinalizationTask = nil
    }

    private func stableLivePreviewFallbackResult(
        previewText: String,
        streamingParams: StreamingParamsSnapshot?,
        duration: Double
    ) -> TranscriptionResult? {
        let preview = previewText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let streamingParams,
              streamingProviderSupportsLiveSession(streamingParams),
              StreamingHandler.isSubstantiveStablePreview(preview) else {
            return nil
        }

        let engineUsed = streamingParams.engineOverrideId
            ?? streamingParams.providerId
            ?? "unknown"
        logger.info("Using stable live preview as final text because live finalization returned no usable text")
        return TranscriptionNormalizationService.normalizeResult(
            text: preview,
            detectedLanguage: nil,
            configuredLanguage: streamingParams.languageSelection.requestedLanguage,
            configuredLanguageCandidates: streamingParams.languageSelection.selectedCodes,
            duration: duration,
            processingTime: 0.001,
            engineUsed: engineUsed,
            segments: [],
            task: streamingParams.task,
            normalizeNumbers: streamingParams.normalizeNumbers
        )
    }

    private func streamingProviderSupportsLiveSession(_ streamingParams: StreamingParamsSnapshot) -> Bool {
        guard let providerId = streamingParams.engineOverrideId ?? streamingParams.providerId,
              let plugin = PluginManager.shared.transcriptionEngine(for: providerId) else {
            return false
        }
        // A model without live sessions previewed in batches; its preview never becomes the transcript.
        let modelId = modelManager.effectiveModelOverride(streamingParams.cloudModelOverride)
        return plugin.liveTranscriptionPlugin(forModelId: modelId) != nil
    }

    private func transcribeFinalAudio(
        audioSamples: [Float],
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        primaryEngineId: String?,
        primaryCloudModelOverride: String?,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        normalizeNumbers: Bool?
    ) async throws -> FinalTranscriptionOutput {
        let audioDuration = Double(audioSamples.count) / AudioRecordingService.targetSampleRate
        // A model reloading after auto-unload can take longer than the deadline on a cold
        // page-in, so the recording waits for it instead of failing. With a recovery
        // fallback, the hedge can answer from the fallback engine meanwhile, so the
        // transcription starts at once and the deadline pauses during the loads.
        if recoveryFallbackConfigurationProvider(primaryEngineId, task) == nil {
            try await primaryModelLoadWaiter(primaryEngineId, primaryCloudModelOverride)
            try Task.checkCancellation()
        }
        guard let deadline = transcriptionDeadlineProvider(audioDuration), deadline > 0 else {
            return try await transcribeFinalAudioWithoutDeadline(
                audioSamples: audioSamples,
                languageSelection: languageSelection,
                task: task,
                primaryEngineId: primaryEngineId,
                primaryCloudModelOverride: primaryCloudModelOverride,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                normalizeNumbers: normalizeNumbers
            )
        }

        // Bound the whole transcription phase (primary, hedge, and the sequential
        // fallback) by a deadline that holds regardless of how the runners behave.
        // The time engines take to load a model does not count. To hold the bound,
        // the phase is an unstructured task settled through an arbiter, so when
        // the deadline fires the caller gets TranscriptionDeadlineExceeded at the
        // bound. The in-flight work is cancelled - which aborts the transport for
        // runners that honour cancellation - but it is never awaited, so a runner
        // that ignores cancellation (a stalled upload, a server that accepted the
        // audio and went silent, a plugin without prompt cancellation) cannot
        // hold the app in "Transcribing..." past the bound. Its late result is
        // dropped by the arbiter.
        let transcriptionOperation: @MainActor () async throws -> FinalTranscriptionOutput = { [self] in
            try await self.transcribeFinalAudioWithoutDeadline(
                audioSamples: audioSamples,
                languageSelection: languageSelection,
                task: task,
                primaryEngineId: primaryEngineId,
                primaryCloudModelOverride: primaryCloudModelOverride,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                normalizeNumbers: normalizeNumbers
            )
        }
        return try await runWithDeadline(deadline, operationName: "Final transcription", pausesDuringModelLoads: true, transcriptionOperation)
    }

    /// Runs `operation` as an unstructured task settled through a `DeadlineArbiter`:
    /// returns its outcome, or throws `TranscriptionDeadlineExceeded` once `deadline`
    /// passes. The work is cancelled but never awaited. With `pausesDuringModelLoads`, the
    /// deadline stands still while an engine loads its model; `ModelManagerService` bounds
    /// that wait itself.
    private func runWithDeadline<Value>(
        _ deadline: TimeInterval,
        operationName: String,
        pausesDuringModelLoads: Bool = false,
        _ operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        let arbiter = DeadlineArbiter<Value>()
        var observer: (@MainActor @Sendable (Bool) -> Void)?
        if pausesDuringModelLoads {
            observer = { @MainActor @Sendable (isPreparing: Bool) in
                arbiter.modelPreparationChanged(isPreparing)
            }
        }
        // The continuation only signals completion; the (non-Sendable) outcome
        // stays inside the main-actor arbiter and is read back here.
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                arbiter.begin(continuation)
                let work = Task { @MainActor [observer] in
                    do {
                        let value = try await TranscriptionModelPreparation.$observer.withValue(observer) {
                            try await operation()
                        }
                        arbiter.settle(.success(value))
                    } catch {
                        arbiter.settle(.failure(error))
                    }
                }
                arbiter.register(work: work, deadline: .seconds(deadline)) { [logger] in
                    logger.error("\(operationName, privacy: .public) exceeded its deadline of \(deadline, format: .fixed(precision: 1))s; abandoning in-flight requests")
                    arbiter.settle(.failure(TranscriptionDeadlineExceeded(seconds: deadline)))
                }
            }
        } onCancel: {
            Task { @MainActor in
                arbiter.settle(.failure(CancellationError()))
            }
        }
        return try arbiter.takeOutcome().get()
    }

    /// Settles a deadline-bounded operation on its first outcome: the work's own
    /// result, the deadline, or outer cancellation. Everything runs on the main
    /// actor; the first call resumes the caller and cancels both tasks, later
    /// calls are dropped, and neither task is ever awaited.
    @MainActor
    private final class DeadlineArbiter<Value> {
        private var continuation: CheckedContinuation<Void, Never>?
        private var work: Task<Void, Never>?
        private var timer: Task<Void, Never>?
        private var remainingTime: Duration = .zero
        private var timerStart: ContinuousClock.Instant?
        private var onDeadline: (() -> Void)?
        private var modelPreparations = 0
        private var settled = false
        private var outcome: Result<Value, Error>?

        func begin(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        func takeOutcome() -> Result<Value, Error> {
            outcome ?? .failure(CancellationError())
        }

        func register(work: Task<Void, Never>, deadline: Duration, onDeadline: @escaping () -> Void) {
            self.work = work
            guard !settled else { return work.cancel() }
            remainingTime = deadline
            self.onDeadline = onDeadline
            startTimer()
        }

        /// Pauses the deadline while at least one engine loads its model.
        func modelPreparationChanged(_ isPreparing: Bool) {
            guard !settled else { return }
            modelPreparations += isPreparing ? 1 : -1
            if isPreparing, modelPreparations == 1 {
                timer?.cancel()
                timer = nil
                if let timerStart { remainingTime -= ContinuousClock.now - timerStart }
                timerStart = nil
            } else if modelPreparations == 0 {
                startTimer()
            }
        }

        private func startTimer() {
            timerStart = .now
            timer = Task { @MainActor [remainingTime] in
                do {
                    try await Task.sleep(for: remainingTime)
                } catch {
                    return
                }
                // Cancelled by a pause after the sleep had already ended.
                guard !Task.isCancelled else { return }
                self.onDeadline?()
            }
        }

        func settle(_ outcome: Result<Value, Error>) {
            guard !settled else { return }
            settled = true
            self.outcome = outcome
            work?.cancel()
            timer?.cancel()
            onDeadline = nil
            let continuation = self.continuation
            self.continuation = nil
            continuation?.resume()
        }
    }

    private func transcribeFinalAudioWithoutDeadline(
        audioSamples: [Float],
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        primaryEngineId: String?,
        primaryCloudModelOverride: String?,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        normalizeNumbers: Bool?
    ) async throws -> FinalTranscriptionOutput {
        let fallbackConfiguration = recoveryFallbackConfigurationProvider(primaryEngineId, task)
        do {
            // The provider is injectable; only a threshold that converts to a
            // sleep duration safely starts a race, anything else means no hedge
            // (the sequential error-path fallback below still applies).
            if let configuration = fallbackConfiguration,
               let hedgeThreshold = recoveryHedgeThresholdProvider(),
               Self.hedgeDelayNanoseconds(forThreshold: hedgeThreshold) != nil {
                return try await hedgedTranscription(
                    audioSamples: audioSamples,
                    languageSelection: languageSelection,
                    task: task,
                    primaryEngineId: primaryEngineId,
                    primaryCloudModelOverride: primaryCloudModelOverride,
                    prompt: prompt,
                    dictionaryTermHints: dictionaryTermHints,
                    normalizeNumbers: normalizeNumbers,
                    configuration: configuration,
                    threshold: hedgeThreshold
                )
            }
            let result = try await primaryTranscriptionRunner(
                audioSamples,
                languageSelection,
                task,
                primaryEngineId,
                primaryCloudModelOverride,
                prompt,
                dictionaryTermHints,
                normalizeNumbers
            )
            return finalTranscriptionOutput(
                result: result,
                engineId: primaryEngineId,
                modelId: primaryCloudModelOverride,
                usedRecoveryFallback: false
            )
        } catch let failure as AutomaticRecoveryFallbackFailure {
            // The hedge already ran the fallback; don't retry it below.
            throw failure
        } catch {
            let primaryError = error
            guard shouldAttemptAutomaticRecoveryFallback(after: primaryError),
                  let configuration = fallbackConfiguration else {
                throw primaryError
            }

            logger.warning(
                "Primary transcription failed; retrying with recovery fallback engine \(configuration.engineId, privacy: .public): \(primaryError.localizedDescription, privacy: .public)"
            )
            let fallbackPrompt = dictionaryService.getTermsForPrompt(providerId: configuration.engineId, modelId: configuration.modelId)
            let fallbackDictionaryTermHints = dictionaryService.getTermHints(providerId: configuration.engineId)

            do {
                let fallbackResult = try await recoveryFallbackRunner(
                    audioSamples,
                    languageSelection,
                    task,
                    configuration,
                    fallbackPrompt,
                    fallbackDictionaryTermHints,
                    normalizeNumbers
                )
                logger.info(
                    "Recovery fallback transcription succeeded with engine \(configuration.engineId, privacy: .public)"
                )
                return finalTranscriptionOutput(
                    result: fallbackResult,
                    engineId: configuration.engineId,
                    modelId: configuration.modelId,
                    usedRecoveryFallback: true
                )
            } catch {
                logger.error(
                    "Recovery fallback transcription failed with engine \(configuration.engineId, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                throw AutomaticRecoveryFallbackFailure(
                    primaryError: primaryError,
                    fallbackDescription: error.localizedDescription
                )
            }
        }
    }

    private enum HedgedTranscriptionEvent {
        case primary(Result<TranscriptionResult, Error>)
        case fallback(Result<TranscriptionResult, Error>)
        case fallbackSkipped
    }

    private enum HedgedTranscriptionOutcome {
        case primaryWon(TranscriptionResult)
        case fallbackWon(TranscriptionResult)
        case primaryFailedBeforeHedge(Error)
        case bothFailed(primary: Error, fallback: Error)
    }

    /// Collects the outcome of a hedged race. Every transition happens on the
    /// main actor; the first decisive event resumes the continuation and
    /// cancels both tasks, everything that arrives afterwards is dropped.
    @MainActor
    private final class HedgedTranscriptionArbiter {
        private var continuation: CheckedContinuation<HedgedTranscriptionOutcome, Never>?
        private var primaryTask: Task<Void, Never>?
        private var fallbackTask: Task<Void, Never>?
        private var primaryError: Error?
        private var fallbackError: Error?
        private var fallbackDispatched = false
        private var settled = false

        func begin(_ continuation: CheckedContinuation<HedgedTranscriptionOutcome, Never>) {
            self.continuation = continuation
        }

        func register(primary: Task<Void, Never>, fallback: Task<Void, Never>) {
            primaryTask = primary
            fallbackTask = fallback
            if settled {
                primary.cancel()
                fallback.cancel()
            }
        }

        /// Returns false when the race is already over, so a late timer never
        /// dispatches a fallback request nobody is waiting for.
        func markFallbackDispatched() -> Bool {
            guard !settled else { return false }
            fallbackDispatched = true
            return true
        }

        func primaryFailed(_ error: Error, eligibleForFallback: Bool) {
            guard !settled else { return }
            // Before the hedge fires (or for errors the sequential fallback must
            // not retry) the caller's existing error path applies unchanged.
            guard fallbackDispatched, eligibleForFallback else {
                return settle(.primaryFailedBeforeHedge(error))
            }
            if let fallbackError {
                return settle(.bothFailed(primary: error, fallback: fallbackError))
            }
            primaryError = error
        }

        func fallbackFailed(_ error: Error) {
            guard !settled else { return }
            if let primaryError {
                return settle(.bothFailed(primary: primaryError, fallback: error))
            }
            fallbackError = error
        }

        func fallbackSkipped() {
            guard !settled, let primaryError else { return }
            settle(.primaryFailedBeforeHedge(primaryError))
        }

        func settle(_ outcome: HedgedTranscriptionOutcome) {
            guard !settled else { return }
            settled = true
            primaryTask?.cancel()
            fallbackTask?.cancel()
            let continuation = self.continuation
            self.continuation = nil
            continuation?.resume(returning: outcome)
        }
    }

    /// Longest hedge threshold the race accepts. The settings UI offers 1...15 s;
    /// anything past a minute is not a hedge any more and is treated as "no
    /// hedge" rather than being converted.
    nonisolated static let maximumHedgeThreshold: TimeInterval = 60

    /// Converts a hedge threshold to a sleep duration, or nil when the value
    /// must not be converted: non-finite, non-positive, or so large that the
    /// nanosecond product would overflow (`UInt64(1e308 * 1e9)` traps). Guarding
    /// the value alone is not enough; the product is what gets converted.
    nonisolated static func hedgeDelayNanoseconds(forThreshold threshold: TimeInterval) -> UInt64? {
        guard threshold.isFinite, threshold > 0, threshold <= maximumHedgeThreshold else { return nil }
        let nanoseconds = threshold * 1_000_000_000
        guard nanoseconds.isFinite, nanoseconds < Double(UInt64.max) else { return nil }
        return UInt64(nanoseconds)
    }

    /// Races the primary engine against the recovery fallback engine: the fallback
    /// request is dispatched only after `threshold` elapses with the primary still
    /// running, the first successful transcription wins, and the loser is cancelled.
    /// A primary failure before the hedge fires is rethrown so the caller's
    /// sequential error-path fallback applies unchanged.
    private func hedgedTranscription(
        audioSamples: [Float],
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        primaryEngineId: String?,
        primaryCloudModelOverride: String?,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint],
        normalizeNumbers: Bool?,
        configuration: DictationRecoveryFallbackConfiguration,
        threshold: TimeInterval
    ) async throws -> FinalTranscriptionOutput {
        let fallbackPrompt = dictionaryService.getTermsForPrompt(providerId: configuration.engineId, modelId: configuration.modelId)
        let fallbackDictionaryTermHints = dictionaryService.getTermHints(providerId: configuration.engineId)

        let primaryOperation: @MainActor () async throws -> TranscriptionResult = { [primaryTranscriptionRunner] in
            try await primaryTranscriptionRunner(
                audioSamples,
                languageSelection,
                task,
                primaryEngineId,
                primaryCloudModelOverride,
                prompt,
                dictionaryTermHints,
                normalizeNumbers
            )
        }
        let fallbackOperation: @MainActor () async throws -> TranscriptionResult = { [recoveryFallbackRunner] in
            try await recoveryFallbackRunner(
                audioSamples,
                languageSelection,
                task,
                configuration,
                fallbackPrompt,
                fallbackDictionaryTermHints,
                normalizeNumbers
            )
        }

        let fallbackEngineId = configuration.engineId
        // The race is settled by the first decisive event and returns at once.
        // Both requests run as unstructured tasks so a losing engine that does
        // not honour cooperative cancellation (the plugin contract does not
        // guarantee prompt cancellation) cannot delay the winner: it is
        // cancelled, its eventual result is dropped by the arbiter, and it is
        // never awaited. A structured task group would wait for it.
        let arbiter = HedgedTranscriptionArbiter()
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<HedgedTranscriptionOutcome, Never>) in
                arbiter.begin(continuation)
                let primaryTask = Task { @MainActor [weak self] in
                    do {
                        let result = try await primaryOperation()
                        arbiter.settle(.primaryWon(result))
                    } catch {
                        guard let self else { return arbiter.settle(.primaryFailedBeforeHedge(error)) }
                        arbiter.primaryFailed(
                            error,
                            eligibleForFallback: self.shouldAttemptAutomaticRecoveryFallback(after: error)
                        )
                    }
                }
                let fallbackTask = Task { @MainActor [logger] in
                    do {
                        // The caller only starts the race for a convertible threshold.
                        guard let delay = Self.hedgeDelayNanoseconds(forThreshold: threshold) else {
                            arbiter.fallbackSkipped()
                            return
                        }
                        try await Task.sleep(nanoseconds: delay)
                    } catch {
                        arbiter.fallbackSkipped()
                        return
                    }
                    guard arbiter.markFallbackDispatched() else { return }
                    logger.info(
                        "Primary transcription exceeded hedge threshold (\(threshold, format: .fixed(precision: 1))s); racing recovery fallback engine \(fallbackEngineId, privacy: .public)"
                    )
                    do {
                        let result = try await fallbackOperation()
                        arbiter.settle(.fallbackWon(result))
                    } catch {
                        arbiter.fallbackFailed(error)
                    }
                }
                arbiter.register(primary: primaryTask, fallback: fallbackTask)
            }
        } onCancel: {
            Task { @MainActor in
                arbiter.settle(.primaryFailedBeforeHedge(CancellationError()))
            }
        }

        switch outcome {
        case .primaryWon(let result):
            return finalTranscriptionOutput(
                result: result,
                engineId: primaryEngineId,
                modelId: primaryCloudModelOverride,
                usedRecoveryFallback: false
            )
        case .fallbackWon(let result):
            logger.info(
                "Hedged recovery fallback won the race with engine \(configuration.engineId, privacy: .public)"
            )
            return finalTranscriptionOutput(
                result: result,
                engineId: configuration.engineId,
                modelId: configuration.modelId,
                usedRecoveryFallback: true
            )
        case .primaryFailedBeforeHedge(let error):
            throw error
        case .bothFailed(let primary, let fallback):
            logger.error(
                "Hedged transcription failed on both engines; primary: \(primary.localizedDescription, privacy: .public), fallback: \(fallback.localizedDescription, privacy: .public)"
            )
            throw AutomaticRecoveryFallbackFailure(
                primaryError: primary,
                fallbackDescription: fallback.localizedDescription
            )
        }
    }

    private func finalTranscriptionOutput(
        result: TranscriptionResult,
        engineId: String?,
        modelId: String?,
        usedRecoveryFallback: Bool
    ) -> FinalTranscriptionOutput {
        FinalTranscriptionOutput(
            result: result,
            modelId: modelManager.resolvedModelId(
                engineOverrideId: engineId,
                cloudModelOverride: modelId
            ),
            modelDisplayName: modelManager.resolvedModelDisplayName(
                engineOverrideId: engineId,
                cloudModelOverride: modelId
            ),
            usedRecoveryFallback: usedRecoveryFallback
        )
    }

    private func shouldAttemptAutomaticRecoveryFallback(after error: Error) -> Bool {
        AutomaticRecoveryFallbackErrorPolicy.shouldAttempt(after: error)
    }

    func requestMicPermission() { settingsHandler.requestMicPermission() }

    /// For views that show that microphone access is missing: asks macOS when TypeWhisper has
    /// no answer of its own yet, so a prompt that macOS showed by itself is reflected (#2057).
    func requestMicPermissionIfUndetermined() {
        guard needsMicPermission else { return }
        settingsHandler.requestMicPermissionIfUndetermined()
    }

#if !APPSTORE
    func requestAccessibilityPermission() { settingsHandler.requestAccessibilityPermission() }
#endif
    func hotkeys(for slot: HotkeySlotType) -> [UnifiedHotkey] { settingsHandler.hotkeys(for: slot) }
    func setHotkey(_ hotkey: UnifiedHotkey, for slot: HotkeySlotType) { settingsHandler.setHotkey(hotkey, for: slot) }
    func addHotkey(_ hotkey: UnifiedHotkey, for slot: HotkeySlotType) { settingsHandler.addHotkey(hotkey, for: slot) }
    func replaceHotkey(_ existingHotkey: UnifiedHotkey, with newHotkey: UnifiedHotkey, for slot: HotkeySlotType) { settingsHandler.replaceHotkey(existingHotkey, with: newHotkey, for: slot) }
    func removeHotkey(_ hotkey: UnifiedHotkey, for slot: HotkeySlotType) { settingsHandler.removeHotkey(hotkey, for: slot) }
    func removeConflictingHotkey(_ hotkey: UnifiedHotkey, for slot: HotkeySlotType) { settingsHandler.removeConflictingHotkey(hotkey, for: slot) }
    func clearHotkey(for slot: HotkeySlotType) { settingsHandler.clearHotkey(for: slot) }
    func reloadHotkeysFromDefaults() { settingsHandler.reloadHotkeysFromDefaults() }
    func isHotkeyAssigned(_ hotkey: UnifiedHotkey, excluding: HotkeySlotType) -> HotkeySlotType? { settingsHandler.isHotkeyAssigned(hotkey, excluding: excluding) }

#if !APPSTORE
    func setMicrophoneKeySlot(_ slot: HotkeySlotType?) {
        if hotkeyService.setMicrophoneKeySlot(slot) { hotkeyLabelsVersion += 1 }
    }
#endif

    private static func loadHotkeyLabel(for slotType: HotkeySlotType) -> String {
        DictationSettingsHandler.loadHotkeyLabel(for: slotType)
    }

    /// Register profile/workflow hotkeys after app is fully initialized.
    /// Called from ServiceContainer.initialize() to avoid early monitor setup.
    func registerInitialTriggerHotkeys() { settingsHandler.registerInitialTriggerHotkeys() }

    @available(*, deprecated, renamed: "registerInitialTriggerHotkeys")
    func registerInitialProfileHotkeys() { registerInitialTriggerHotkeys() }

    private func resetDictationState() {
        errorResetTask?.cancel()
        insertingResetTask?.cancel()
        insertingResetTask = nil
        indicatorFeedbackLifetime.cancel()
        stopFinalizationTask?.cancel()
        stopFinalizationTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        recordingStartTask?.cancel()
        recordingStartTask = nil
        audioRecordingService.cancelPendingRecordingStart()
        urlResolutionTask?.cancel()
        urlResolutionTask = nil
        metadataCaptureTask?.cancel()
        metadataCaptureTask = nil
        cancelIncrementalWorkflowPostProcessing()
        lastStreamingParams = nil
        skippedCloudPreviewParams = nil
        liveFieldTranscriptSession = nil
        pendingLiveFieldCapture = nil
        pinnedInsertionTarget = nil
        isStopInFlight = false
        activeDictationSessionID = nil
        pendingPushToTalkDiscardMessage = nil
        stopSilenceEndpointMonitor()
        speechGate.cancel()
        // A reset can come while a recording runs, such as a prompt palette error that
        // arrives after a dictation started, so the display is not kept awake past it.
        releaseRecordingDisplayActivity()
        clearRecordingStartCueState()
        clearCancelWarning()
        state = .idle
        partialText = ""
        recordingStartTime = nil
        clearActiveRuleState()
        capturedActiveApp = nil
        capturedSelectedText = nil
        clearScreenContextCapture()
        activeAppIcon = nil
        processingPhase = nil
        actionFeedbackMessage = nil
        actionFeedbackIcon = nil
        actionFeedbackIsError = false
        clearActionFeedbackAction()
        actionDisplayDuration = 3.5

        guard pendingHotkeyDictationStart != nil else { return }
        pendingHotkeyStartTask?.cancel()
        pendingHotkeyStartTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            defer { self.pendingHotkeyStartTask = nil }
            guard self.state == .idle,
                  let pendingHotkeyStart = self.pendingHotkeyDictationStart else {
                self.pendingHotkeyDictationStart = nil
                return
            }
            self.pendingHotkeyDictationStart = nil
            logger.info("Starting queued dictation")
            self.startRecording(
                forcedWorkflowId: pendingHotkeyStart.forcedWorkflowId,
                requestUptimeNanoseconds: pendingHotkeyStart.requestUptimeNanoseconds
            )
        }
    }

    private func handlePushToTalkInterruption() {
        guard state == .recording, !isStopInFlight else { return }
        pendingPushToTalkDiscardMessage = String(localized: "Recording discarded because additional keys were pressed")
    }

    private func applyWorkflowMatch(
        _ match: WorkflowMatchResult?,
        activeApp: (name: String?, bundleId: String?, url: String?)?
    ) {
        activeWorkflowMatch = match
        matchedWorkflow = match?.workflow
        updateSubmitOnEnterAvailability()
        activeRuleName = match?.workflow.name
        activeRuleReasonLabel = match?.kind.label
        activeRuleExplanation = match.map { workflowExplanation(for: $0, activeApp: activeApp) }
        applyEffectiveMicrophoneGainToAudioServices()
        prewarmWorkflowLLMIfNeeded()
    }

    /// Loads the matched workflow's on-device LLM while recording, so post-processing does
    /// not wait for the model after the stop.
    private func prewarmWorkflowLLMIfNeeded() {
        guard let workflow = matchedWorkflow,
              !workflow.usesAppleTranslate,
              workflowTextProcessingService.canProcess(workflow: workflow) else {
            return
        }
        promptProcessingService.prewarmWorkflowLLMProvider(providerOverride: workflow.behavior.providerId)
    }

    private func forcedWorkflow(for id: UUID?) -> Workflow? {
        guard let id else { return nil }
        return workflowService.workflows.first { $0.id == id && $0.isEnabled }
    }

    private func microphoneGain(for workflow: Workflow?) -> MicrophoneGainSetting {
        MicrophoneGainSetting(
            mode: workflow?.behavior.microphoneGainOverride ?? microphoneGainMode,
            manualGainDB: microphoneManualGainDB
        )
    }

    /// Dictation follows the matched workflow; the microphone test in Settings shows the
    /// global setting so the slider can be tuned against the live level.
    private func applyEffectiveMicrophoneGainToAudioServices() {
        audioRecordingService.microphoneGain = effectiveMicrophoneGain
        audioDeviceService.previewMicrophoneGain = MicrophoneGainSetting(
            mode: microphoneGainMode,
            manualGainDB: microphoneManualGainDB
        )
    }

    /// Starts the live streaming handler with the currently effective workflow/global params
    /// and records a snapshot for later change detection (release review K3).
    private func startLiveStreaming(allowLiveTranscription: Bool) {
        let params = StreamingParamsSnapshot(
            engineOverrideId: effectiveEngineOverrideId,
            providerId: modelManager.selectedProviderId,
            languageSelection: effectiveLanguageSelection,
            task: effectiveTask,
            cloudModelOverride: effectiveCloudModelOverride,
            normalizeNumbers: effectiveNumberNormalizationOverride
        )
        var resolution = Self.resolvePreviewEngine(
            preferredPreviewEngineId: livePreviewEngineId,
            dictationEngineOverrideId: params.engineOverrideId,
            selectedProviderId: params.providerId,
            isEngineAvailable: { [weak self] engineId in
                guard let self, let engine = PluginManager.shared?.transcriptionEngine(for: engineId) else {
                    return false
                }
                return self.canUseEngineForPreview(engine)
            }
        )
        var previewResolvedAutomatically = false
        if allowLiveTranscription,
           resolution == .followsDictationEngine,
           livePreviewEngineId?.isEmpty ?? true,
           modelManager.livePreviewReuploadsCloudAudio(
               engineOverrideId: params.engineOverrideId,
               cloudModelOverride: params.cloudModelOverride
           ) {
            // Following this engine would upload the last 10 s of audio every 3 s (#1771).
            if let engineId = automaticLocalPreviewEngineId(languageSelection: params.languageSelection) {
                resolution = .overrideEngine(engineId)
                previewResolvedAutomatically = true
                logger.info("Live preview runs on local engine \(engineId, privacy: .public) instead of re-uploading audio to the cloud dictation engine")
            } else if !liveFieldTranscriptEnabled, externalStreamingDisplayCount == 0 {
                // Live text in the field and live transcript windows are turned on by
                // choice, so they keep the cloud preview. The indicator preview does not.
                resolution = .previewUnavailable
                previewResolvedAutomatically = true
                logger.info("No ready local engine for the live preview; preview skipped instead of re-uploading audio to the cloud dictation engine")
            }
        }
        var previewEngineOverrideId: String?
        let previewUsable: Bool
        switch resolution {
        case .followsDictationEngine:
            previewEngineOverrideId = params.engineOverrideId
            previewUsable = true
        case .overrideEngine(let engineId):
            previewEngineOverrideId = engineId
            previewUsable = true
        case .previewUnavailable:
            // The user explicitly chose a preview engine that can't run right now.
            // Fail visibly (no preview) instead of silently resuming preview
            // traffic on the (possibly metered cloud) dictation engine.
            previewEngineOverrideId = params.engineOverrideId
            previewUsable = false
            if !previewResolvedAutomatically {
                logger.warning("Selected live preview engine is unavailable; preview disabled for this recording instead of falling back to the dictation engine")
            }
        }
        var effectiveAllowLiveTranscription = allowLiveTranscription && previewUsable
        // Engines whose live session is the dictation path (e.g. Soniox realtime) keep
        // streaming when the preview is hidden. Otherwise the final transcription would
        // fall back to a much slower batch request after the user stops. An unavailable
        // preview engine stays suppressed, since the preview would still be shown.
        let streamsDictationWithoutPreview = !allowLiveTranscription
            && !hiddenLiveSessionAwaitsWebsiteWorkflow
            && (modelManager.prefersLiveSessionForDictation(
                engineOverrideId: params.engineOverrideId,
                selectedProviderId: params.providerId
            ) || detectsTurnEndsWithoutPreview(params))
        if streamsDictationWithoutPreview {
            previewEngineOverrideId = params.engineOverrideId
            effectiveAllowLiveTranscription = true
        }
        lastStreamingParams = effectiveAllowLiveTranscription ? params : nil
        skippedCloudPreviewParams = previewResolvedAutomatically && !effectiveAllowLiveTranscription ? params : nil
        let previewFollowsDictationEngine =
            (previewEngineOverrideId ?? params.providerId) == (params.engineOverrideId ?? params.providerId)
        lastPreviewFollowsDictationEngine = previewFollowsDictationEngine
        lastStreamingPreviewHidden = streamsDictationWithoutPreview
        let dictionaryProviderId = previewEngineOverrideId ?? params.providerId
        // A distinct preview engine that can't translate still previews the speech —
        // as a transcription. The final (translating) result comes from the dictation
        // engine anyway; keeping .translate here would make its sessions fail outright.
        var previewTask = params.task
        if !previewFollowsDictationEngine,
           previewTask == .translate,
           let previewProviderId = previewEngineOverrideId,
           let previewPlugin = PluginManager.shared?.transcriptionEngine(for: previewProviderId),
           !previewPlugin.supportsTranslation {
            previewTask = .transcribe
        }
        streamingHandler.start(
            streamPrompt: dictionaryService.getTermsForPrompt(
                providerId: dictionaryProviderId,
                modelId: previewFollowsDictationEngine ? params.cloudModelOverride : nil
            ) ?? "",
            dictionaryTermHints: dictionaryService.getTermHints(providerId: dictionaryProviderId),
            engineOverrideId: previewEngineOverrideId,
            selectedProviderId: params.providerId,
            languageSelection: params.languageSelection,
            task: previewTask,
            cloudModelOverride: previewFollowsDictationEngine ? params.cloudModelOverride : nil,
            normalizeNumbers: params.normalizeNumbers,
            allowLiveTranscription: effectiveAllowLiveTranscription,
            previewHidden: streamsDictationWithoutPreview,
            turnEndHandler: liveTurnEndHandler(previewFollowsDictationEngine: previewFollowsDictationEngine),
            stateCheck: { [weak self] in self?.state == .recording }
        )
    }

    /// A dictation that can stop after silence keeps the dictation engine's live session when no
    /// preview is shown, if that session reports turn ends: only the session can tell them.
    private func detectsTurnEndsWithoutPreview(_ params: StreamingParamsSnapshot) -> Bool {
        silenceEndpointMonitor.monitoredSessionID != nil
            && hotkeyService.activeDictationCanBecomeToggle
            && modelManager.reportsLiveTranscriptionTurnEnds(
                engineOverrideId: params.engineOverrideId,
                selectedProviderId: params.providerId,
                cloudModelOverride: params.cloudModelOverride
            )
    }

    /// Lets the dictation engine's live session shorten the silence stop once the speaker
    /// finished a turn (`setLiveTranscriptionTurnEndHandler:`). Only while the silence stop
    /// watches the session and only for the engine that transcribes the dictation. A hybrid
    /// press starts as push-to-talk and becomes a toggle when released quickly, after the
    /// session opened, so only a push-to-talk shortcut, which never stops on silence, goes
    /// without.
    private func liveTurnEndHandler(previewFollowsDictationEngine: Bool) -> (@Sendable () -> Void)? {
        guard previewFollowsDictationEngine,
              hotkeyService.activeDictationCanBecomeToggle,
              let sessionID = silenceEndpointMonitor.monitoredSessionID else {
            return nil
        }
        return { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleLiveTurnEnd(sessionID: sessionID)
            }
        }
    }

    private func handleLiveTurnEnd(sessionID: UUID) {
        guard sessionID == activeDictationSessionID, state == .recording, !isStopInFlight else { return }
        logger.info("Live session reported a turn end, shortening the silence stop")
        silenceEndpointMonitor.reportTurnEnd(sessionID: sessionID)
    }

    private func captureLiveFieldTargetAtRecordingRequestIfEligible() {
        pendingLiveFieldCapture = nil
        guard liveFieldTranscriptEnabled else { return }

        targetAppAccessibilityObservationLease = textInsertionService
            .beginFocusedApplicationAccessibilityObservation()
        guard let capture = textInsertionService.captureLiveFieldTargetAtRecordingRequest() else {
            endTargetAppAccessibilityObservation()
            return
        }
        pendingLiveFieldCapture = PendingLiveFieldCapture(
            activeApp: capture.activeApp,
            pinnedTarget: capture.pinnedTarget,
            liveFieldTarget: capture.liveFieldTarget
        )
    }

    private func beginLiveFieldTranscriptSessionIfEligible(
        sessionID: UUID,
        activeApp: (name: String?, bundleId: String?, url: String?),
        preCapturedTarget: TextInsertionService.LiveFieldTarget? = nil
    ) {
        liveFieldTranscriptSession = nil
        guard liveFieldTranscriptEnabled,
              effectiveActionPluginId == nil,
              resolvedEffectiveOutputFormat(for: activeApp) == nil else {
            return
        }

        let target = preCapturedTarget ?? textInsertionService.captureLiveFieldTarget(
            expectedBundleIdentifier: activeApp.bundleId
        )
        guard let target else { return }

        liveFieldTranscriptSession = LiveFieldTranscriptSession(
            sessionID: sessionID,
            target: target,
            textInsertionService: textInsertionService
        )
    }

    private func cancelLiveFieldTranscriptSession() {
        guard let liveFieldTranscriptSession else { return }
        _ = liveFieldTranscriptSession.cancel()
        self.liveFieldTranscriptSession = nil
    }

    private func prepareLiveFieldSessionForNormalInsertion() -> Bool {
        guard let liveFieldTranscriptSession else { return true }
        defer { self.liveFieldTranscriptSession = nil }

        switch liveFieldTranscriptSession.cancel() {
        case .applied:
            return true
        case .detached(let hadAttemptedMutation, let allowsFocusedFallback):
            if hadAttemptedMutation
                || (!allowsFocusedFallback && pinnedInsertionTarget == nil) {
                return false
            }
            return true
        }
    }

    private func handleLiveFieldTranscriptionFailure(stablePreviewText: String) {
        guard let liveFieldTranscriptSession else { return }
        let hasUsableVisiblePartial = liveFieldTranscriptSession.hasProvisionalText
            && StreamingHandler.isSubstantiveStablePreview(
                stablePreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        if hasUsableVisiblePartial {
            liveFieldTranscriptSession.keepProvisionalText()
            self.liveFieldTranscriptSession = nil
        } else {
            cancelLiveFieldTranscriptSession()
        }
    }

    private func recordDictationInsertion(_ insertion: CompletedDictationInsertion, recordsUndoSnapshot: Bool) {
        lastSuccessfulDictationInsertion = insertion.completion
        if insertion.emitsTextInserted {
            EventBus.shared.emit(.textInserted(TextInsertedPayload(
                text: insertion.insertedText,
                appName: insertion.appName,
                bundleIdentifier: insertion.bundleIdentifier
            )))
        }
        if recordsUndoSnapshot {
            dictationUndoService.recordSnapshot(
                rawTranscript: insertion.rawTranscript,
                insertedText: insertion.insertedText,
                transcriptionID: insertion.completion.id
            )
        }
    }

    /// Finishes a dictation whose paste was still being verified when the dictation ended
    /// (#2181): a missed field offers the transcript again, any other result counts as inserted.
    private func finishDictationInsertion(
        _ insertion: CompletedDictationInsertion,
        after verificationTask: Task<TextInsertionService.PasteVerification, Never>,
        recordsUndoSnapshot: Bool,
        undeliveredTranscript: UndeliveredTranscript
    ) {
        deferredUndeliveredTranscript = undeliveredTranscript
        deferredInsertionFinish = Task { @MainActor [weak self] in
            let verification = await verificationTask.value
            guard let self else { return }
            var undeliveredTranscript = undeliveredTranscript
            if let corrected = deferredUndeliveredTranscript,
               corrected.completion.id == undeliveredTranscript.completion.id {
                undeliveredTranscript = corrected
                deferredUndeliveredTranscript = nil
            }
            // A later insertion owns the undo snapshot, the latest completion and the indicator.
            let isLatestInsertion = insertion.generation == dictationInsertionGeneration
            if TextInsertionService.InsertionResult.pasted(verification: verification).missedTextField {
                // A dictation started in the meantime owns the indicator; the transcript stays
                // in History and on the paste-last-transcription shortcut.
                guard isLatestInsertion, insertion.recordingGeneration == dictationRecordingGeneration,
                      pendingHotkeyDictationStart == nil,
                      !isInsertingUndeliveredTranscript, !isProcessingStandaloneWorkflow,
                      state == .idle || state == .inserting else {
                    logger.info("The paste missed the text field after a new dictation started; not offering it again")
                    return
                }
                insertingResetTask?.cancel()
                insertingResetTask = nil
                showUndeliveredTranscriptFeedback(undeliveredTranscript)
                return
            }
            guard isLatestInsertion else {
                if insertion.emitsTextInserted {
                    EventBus.shared.emit(.textInserted(TextInsertedPayload(
                        text: insertion.insertedText,
                        appName: insertion.appName,
                        bundleIdentifier: insertion.bundleIdentifier
                    )))
                }
                return
            }
            recordDictationInsertion(insertion, recordsUndoSnapshot: recordsUndoSnapshot && verification == .verified)
        }
    }

    private func showUndeliveredTranscriptFeedback(_ transcript: UndeliveredTranscript) {
        var message = switch transcript.reason {
        case .noTextField:
            String(localized: "No text field detected")
        case .textFieldChanged:
            String(localized: "The text field changed")
        }
        let hotkeyLabel = pasteLastTranscriptionHotkeyLabel
        if !hotkeyLabel.isEmpty {
            message += "\n" + String.localizedStringWithFormat(String(localized: "Or press %@"), hotkeyLabel)
        }
        showNotchFeedback(
            message: message,
            icon: "text.badge.xmark",
            duration: Self.undeliveredTranscriptFeedbackDuration,
            isError: true,
            errorCategory: "insertion",
            action: .insertUndeliveredTranscript(transcript)
        )
    }

    private func insertUndeliveredTranscript(_ transcript: UndeliveredTranscript) {
        guard !isInsertingUndeliveredTranscript else { return }
        isInsertingUndeliveredTranscript = true
        // An offer expiring mid-paste would return to idle and let a new dictation start
        // before this paste lands. The result feedback starts a new lifetime.
        indicatorFeedbackLifetime.cancel()
        // A reset queued for a pending hotkey press would start that dictation mid-paste;
        // the Insert task starts it once the paste lands.
        insertingResetTask?.cancel()
        insertingResetTask = nil

        dictationInsertionGeneration += 1
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isInsertingUndeliveredTranscript = false }
            // Format for the field focused now, as a dictation into it would.
            let contextualInsertionEnabled = DictationInsertionTextFormatter.contextualInsertionEnabled()
            let insertionText = DictationInsertionTextFormatter.textForInsertion(
                transcript.text,
                insertionContext: contextualInsertionEnabled ? textInsertionService.captureInsertionContext() : nil,
                contextualInsertionEnabled: contextualInsertionEnabled,
                standaloneValueFinalPeriodCleanupEnabled: DictationInsertionTextFormatter
                    .standaloneValueFinalPeriodCleanupEnabled()
            )
            let activeApp = textInsertionService.captureActiveApp()
            let result: TextInsertionService.InsertionResult
            do {
                // No Auto Enter: the focused field may belong to another app than the dictation.
                result = try await textInsertionService.insertText(
                    insertionText,
                    preserveClipboard: preserveClipboard,
                    outputFormat: transcript.outputFormat,
                    detectMissedTextField: true
                )
            } catch {
                guard !startQueuedDictationAfterUndeliveredTranscriptInsertion(),
                      state == .idle || state == .inserting else { return }
                // Keep Insert so the user can try again.
                showNotchFeedback(
                    message: error.localizedDescription,
                    icon: "xmark.circle.fill",
                    duration: Self.undeliveredTranscriptFeedbackDuration,
                    isError: true,
                    errorCategory: "insertion",
                    action: .insertUndeliveredTranscript(transcript)
                )
                return
            }

            if !result.missedTextField {
                recordUndeliveredTranscriptInsertion(
                    transcript,
                    insertedText: insertionText,
                    result: result,
                    activeApp: activeApp
                )
            }

            // A dictation started in the meantime owns the indicator.
            guard !startQueuedDictationAfterUndeliveredTranscriptInsertion(),
                  state == .idle || state == .inserting else { return }
            if result == .copiedToClipboard {
                showManualPasteFeedback()
                return
            }
            if result.missedTextField {
                showUndeliveredTranscriptFeedback(transcript.with(reason: .noTextField))
            } else if result.hasUnverifiableUnchangedField {
                showNotchFeedback(message: String(localized: "Paste requested"), icon: "arrow.right")
            } else {
                showNotchFeedback(message: String(localized: "Text inserted"), icon: "checkmark.circle.fill")
            }
        }
    }

    /// The bookkeeping a dictation does after inserting its text.
    private func recordUndeliveredTranscriptInsertion(
        _ transcript: UndeliveredTranscript,
        insertedText: String,
        result: TextInsertionService.InsertionResult,
        activeApp: (name: String?, bundleId: String?, url: String?)
    ) {
        lastSuccessfulDictationInsertion = transcript.completion
        // Text left on the clipboard is not inserted until the user pastes it.
        if result != .copiedToClipboard {
            EventBus.shared.emit(.textInserted(TextInsertedPayload(
                text: insertedText,
                appName: activeApp.name,
                bundleIdentifier: activeApp.bundleId
            )))
        }
        // As after a dictation, Undo needs unformatted text whose insertion was verified.
        let insertionIsVerifiable = result == .insertedViaAccessibility || result == .pasted(verification: .verified)
        if transcript.outputFormat == nil, insertionIsVerifiable {
            dictationUndoService.recordSnapshot(
                rawTranscript: transcript.rawTranscript,
                insertedText: insertedText,
                transcriptionID: transcript.completion.id
            )
        }
    }

    /// Starts a dictation hotkey press that arrived while Insert was running. Returns whether
    /// one was queued.
    private func startQueuedDictationAfterUndeliveredTranscriptInsertion() -> Bool {
        guard pendingHotkeyDictationStart != nil, state == .inserting else { return false }
        resetDictationState()
        return true
    }

    /// Whether an engine is usable as the live preview engine: auth-available and
    /// either currently configured or restorable on demand (an installed local
    /// engine whose model was auto-unloaded restores at session start via
    /// `prepareEngineForTranscription` → `triggerRestoreModel`), AND actually able
    /// to produce a preview — via a native live session or the batch fallback.
    func canUseEngineForPreview(_ engine: TranscriptionEnginePlugin) -> Bool {
        guard modelManager.canPrepareForTranscription(engine) else { return false }
        return Self.engineSupportsPreview(engine)
    }

    nonisolated static func engineSupportsPreview(_ engine: TranscriptionEnginePlugin) -> Bool {
        if engine.liveTranscriptionPlugin(forModelId: nil) != nil, engine.supportsStreaming { return true }
        let allowsFallback = (engine as? any TranscriptPreviewFallbackPolicyProviding)?
            .allowsTranscriptPreviewFallback ?? true
        return allowsFallback
    }

    /// Whether a live preview that follows the dictation engine runs on a local engine instead,
    /// because the dictation engine would upload the last seconds of audio again and again.
    var livePreviewUsesLocalEngineInsteadOfDictationEngine: Bool {
        guard modelManager.livePreviewReuploadsCloudAudio() else { return false }
        // Live text in the field keeps the cloud preview when no local engine can take over.
        return (!liveFieldTranscriptEnabled && externalStreamingDisplayCount == 0)
            || automaticLocalPreviewEngineId(languageSelection: settingsViewModel.languageSelection) != nil
    }

    struct AutomaticPreviewEngineCandidate: Equatable {
        var providerId: String
        var isLocal: Bool
        /// The model is loaded, so the preview neither loads nor downloads one.
        var isLoaded: Bool
        var streamsLive: Bool
        var languages: [String]
    }

    /// The local engine that shows the live preview in place of a cloud dictation engine without
    /// a live session: loaded, streaming natively and transcribing the preview language.
    nonisolated static func automaticPreviewEngineId(
        among candidates: [AutomaticPreviewEngineCandidate],
        previewLanguage: String?
    ) -> String? {
        guard let language = previewLanguage.flatMap(baseLanguageCode) else { return nil }
        return candidates.first { candidate in
            candidate.isLocal
                && candidate.isLoaded
                && candidate.streamsLive
                && candidate.languages.contains { baseLanguageCode($0) == language }
        }?.providerId
    }

    private nonisolated static func baseLanguageCode(_ code: String) -> String? {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Locale(identifier: trimmed).language.languageCode?.identifier.lowercased()
    }

    private func automaticLocalPreviewEngineId(languageSelection: LanguageSelection) -> String? {
        // Live previews use the first selected language; without one, the first preferred
        // macOS language is the best guess.
        let previewLanguage = languageSelection.selectedCodes.first ?? modelManager.preferredLanguages().first
        let candidates = (PluginManager.shared?.transcriptionEngines ?? []).map { engine in
            AutomaticPreviewEngineCandidate(
                providerId: engine.providerId,
                isLocal: modelManager.isLocalTranscriptionEngine(engine.providerId),
                isLoaded: engine.isConfigured
                    && modelManager.canUseForTranscription(engine)
                    && !modelManager.lacksDownloadedModel(engine),
                streamsLive: engine.supportsStreaming && engine.liveTranscriptionPlugin(forModelId: nil) != nil,
                languages: Self.livePreviewLanguages(
                    of: engine,
                    sessionLanguage: modelManager.preparationLanguage(for: languageSelection, plugin: engine)
                )
            )
        }
        // A managed policy that enforces an engine replaces any other, so a preview engine
        // it would replace is no alternative to the cloud engine.
        guard let engineId = Self.automaticPreviewEngineId(among: candidates, previewLanguage: previewLanguage),
              modelManager.effectiveEngineId(engineId) == engineId else { return nil }
        return engineId
    }

    /// Apple Speech lists every locale it offers but transcribes only the loaded one. It counts
    /// only when the session keeps that locale: `sessionLanguage` is the language the session
    /// prepares (`ModelManagerService.preparationLanguage`), nil with automatic language
    /// selection, which keeps the loaded locale. Another
    /// one, such as en-GB with en-US loaded, would switch and possibly download a model.
    static func livePreviewLanguages(
        of engine: TranscriptionEnginePlugin,
        sessionLanguage: String?
    ) -> [String] {
        guard engine.providerId == AppleSpeechModelSelection.providerId else {
            return engine.supportedLanguages
        }
        guard let modelId = engine.selectedModelId,
              modelId.hasPrefix(AppleSpeechModelSelection.modelIdPrefix) else {
            return []
        }
        let loadedLocale = String(modelId.dropFirst(AppleSpeechModelSelection.modelIdPrefix.count))
        guard let sessionLanguage else { return [loadedLocale] }
        guard AppleSpeechModelSelection.preferredModelId(
                  from: engine.modelCatalog,
                  localeIdentifier: sessionLanguage,
                  languageCode: sessionLanguage,
                  preferredModelId: modelId,
                  fallbackLocaleIdentifier: Locale.current.identifier,
                  fallbackToFirst: false
              ) == modelId else {
            return []
        }
        return [loadedLocale]
    }

    enum PreviewEngineResolution: Equatable {
        /// No usable distinct preference — the preview follows the dictation
        /// engine (prior behavior), keeping any cloud model override intact.
        case followsDictationEngine
        /// A distinct, usable preview engine runs the preview session.
        case overrideEngine(String)
        /// A preview engine is explicitly selected but unusable — suppress the
        /// preview entirely rather than silently falling back to the (possibly
        /// metered cloud) dictation engine.
        case previewUnavailable
    }

    /// Resolve which engine the live transcript preview session should use.
    nonisolated static func resolvePreviewEngine(
        preferredPreviewEngineId: String?,
        dictationEngineOverrideId: String?,
        selectedProviderId: String?,
        isEngineAvailable: (String) -> Bool
    ) -> PreviewEngineResolution {
        guard let preferred = preferredPreviewEngineId, !preferred.isEmpty else {
            return .followsDictationEngine
        }
        if preferred == (dictationEngineOverrideId ?? selectedProviderId) {
            // Follow the effective dictation model, which a workflow may override
            // even when this provider's default model cannot produce previews.
            return .followsDictationEngine
        }
        guard isEngineAvailable(preferred) else {
            return .previewUnavailable
        }
        return .overrideEngine(preferred)
    }

    /// Restart live streaming if the currently effective params differ from the ones
    /// used when `streamingHandler.start(...)` was last called. Called after URL
    /// resolution refines the rule, to keep live preview consistent with the final
    /// transcription. No-op when recording already stopped, when no meaningful param
    /// changed, or when live streaming was disabled and the refined engine doesn't
    /// stream dictation through a live session.
    @discardableResult
    private func refreshLiveStreamingIfParamsChanged() -> Bool {
        guard state == .recording else { return false }
        let newParams = StreamingParamsSnapshot(
            engineOverrideId: effectiveEngineOverrideId,
            providerId: modelManager.selectedProviderId,
            languageSelection: effectiveLanguageSelection,
            task: effectiveTask,
            cloudModelOverride: effectiveCloudModelOverride,
            normalizeNumbers: effectiveNumberNormalizationOverride
        )
        let allowLive = indicatorTranscriptPreviewEnabled
            || liveFieldTranscriptEnabled
            || externalStreamingDisplayCount > 0
        guard let previous = lastStreamingParams else {
            // The preview was skipped for the cloud engine; the workflow's engine may show it.
            if let skipped = skippedCloudPreviewParams, newParams != skipped {
                logger.info("Streaming params changed after URL resolution, resolving the skipped live preview again")
                startLiveStreaming(allowLiveTranscription: allowLive)
                return lastStreamingParams != nil
            }
            // Nothing streams yet, but a workflow may have switched to an engine that
            // streams dictation even with the preview hidden, or that reports turn ends.
            guard modelManager.prefersLiveSessionForDictation(
                engineOverrideId: newParams.engineOverrideId,
                selectedProviderId: newParams.providerId
            ) || detectsTurnEndsWithoutPreview(newParams) else { return false }
            startLiveStreaming(allowLiveTranscription: allowLive)
            return lastStreamingParams != nil
        }
        guard newParams != previous else { return false }
        logger.info("Streaming params changed after URL resolution, restarting live session")
        startLiveStreaming(allowLiveTranscription: allowLive)
        return true
    }

    private func clearActiveRuleState() {
        matchedWorkflow = nil
        updateSubmitOnEnterAvailability()
        activeWorkflowMatch = nil
        forcedWorkflowId = nil
        activeRuleName = nil
        activeRuleReasonLabel = nil
        activeRuleExplanation = nil
    }

    private func workflowExplanation(
        for match: WorkflowMatchResult,
        activeApp: (name: String?, bundleId: String?, url: String?)?
    ) -> String {
        let appDescriptor = activeApp?.name ?? activeApp?.bundleId ?? String(localized: "the active app")

        let base: String
        switch match.kind {
        case .appAndWebsite:
            if let domain = match.matchedDomain {
                base = localizedAppText(
                    "This workflow applies because \(appDescriptor) was detected together with \(domain).",
                    de: "Dieser Workflow greift, weil \(appDescriptor) zusammen mit \(domain) erkannt wurde.",
                    ja: "\(appDescriptor) と \(domain) が一緒に検出されたため、このワークフローが適用されます。",
                    es: "Este flujo de trabajo se aplica porque se detectó \(appDescriptor) junto con \(domain).",
                    ru: "Сценарий применяется для приложения «\(appDescriptor)» и сайта «\(domain)»."
                )
            } else {
                base = localizedAppText(
                    "This workflow applies because the app and website were detected together.",
                    de: "Dieser Workflow greift, weil App und Website zusammen erkannt wurden.",
                    ja: "アプリとWebサイトが一緒に検出されたため、このワークフローが適用されます。"
                )
            }
        case .website:
            if let domain = match.matchedDomain {
                base = localizedAppText(
                    "This workflow applies because \(domain) was detected.",
                    de: "Dieser Workflow greift, weil \(domain) erkannt wurde.",
                    ja: "\(domain) が検出されたため、このワークフローが適用されます。",
                    es: "Este flujo de trabajo se aplica porque se detectó \(domain).",
                    ru: "Сценарий применяется для сайта «\(domain)»."
                )
            } else {
                base = localizedAppText(
                    "This workflow applies because the current website was detected.",
                    de: "Dieser Workflow greift, weil die aktuelle Website erkannt wurde.",
                    ja: "現在のWebサイトが検出されたため、このワークフローが適用されます。"
                )
            }
        case .app:
            base = localizedAppText(
                "This workflow applies because \(appDescriptor) was detected.",
                de: "Dieser Workflow greift, weil \(appDescriptor) erkannt wurde.",
                ja: "\(appDescriptor) が検出されたため、このワークフローが適用されます。",
                es: "Este flujo de trabajo se aplica porque se detectó \(appDescriptor).",
                ru: "Сценарий применяется для приложения «\(appDescriptor)»."
            )
        case .globalFallback:
            base = localizedAppText(
                "This workflow applies because no more specific workflow matched.",
                de: "Dieser Workflow greift, weil kein spezifischerer Workflow gepasst hat.",
                ja: "より具体的なワークフローに一致しなかったため、このワークフローが適用されます。"
            )
        case .manualOverride:
            base = localizedAppText(
                "This workflow was manually triggered via its keyboard shortcut.",
                de: "Dieser Workflow wurde manuell über seine Tastenkombination ausgelöst.",
                ja: "このワークフローはキーボードショートカットで手動実行されました。"
            )
        }

        guard match.wonBySortOrder else { return base }
        return base + localizedAppText(
            " Among multiple matching workflows, the one higher in the list wins here.",
            de: " Unter mehreren passenden Workflows gewinnt hier der weiter oben stehende Eintrag.",
            ja: " 複数の一致するワークフローがある場合は、一覧で上位のものが優先されます。"
        )
    }

    // MARK: - Shared Helpers

    /// Builds the workflow handler for the post-processing pipeline, or nil when no
    /// matched workflow processes the text.
    private func buildLLMHandler(
        detectedLanguage: String?,
        configuredLanguage: String?,
        resolvedOutputFormat: String?,
        incrementalPostProcessing: WorkflowIncrementalPostProcessingSession? = nil,
        stopTimingStart: CFAbsoluteTime? = nil,
        modelPostProcessingRan: OSAllocatedUnfairLock<Bool>? = nil
    ) -> ((String) async throws -> String)? {
        buildWorkflowTextProcessingHandler(
            detectedLanguage: detectedLanguage,
            configuredLanguage: configuredLanguage,
            resolvedOutputFormat: resolvedOutputFormat,
            incrementalPostProcessing: incrementalPostProcessing,
            stopTimingStart: stopTimingStart,
            modelPostProcessingRan: modelPostProcessingRan
        )
    }

    private func buildWorkflowTextProcessingHandler(
        detectedLanguage: String?,
        configuredLanguage: String?,
        resolvedOutputFormat: String?,
        incrementalPostProcessing: WorkflowIncrementalPostProcessingSession?,
        stopTimingStart: CFAbsoluteTime?,
        modelPostProcessingRan: OSAllocatedUnfairLock<Bool>?
    ) -> ((String) async throws -> String)? {
        guard let workflow = matchedWorkflow else { return nil }

        let workflowProcessor = workflowTextProcessingService
        let workflowService = workflowService
        guard workflowProcessor.canProcess(
            workflow: workflow,
            detectedLanguage: detectedLanguage,
            configuredLanguage: configuredLanguage,
            resolvedOutputFormat: resolvedOutputFormat
        ) else {
            return nil
        }

        let segmentedRequest = workflow.usesSegmentedPostProcessing
            ? workflowProcessor.segmentedPromptRequest(
                workflow: workflow,
                detectedLanguage: detectedLanguage,
                configuredLanguage: configuredLanguage,
                resolvedOutputFormat: resolvedOutputFormat
            )
            : nil
        // Segments sent while recording could not know the detected language yet.
        let incrementalRequest = segmentedRequest == nil
            ? nil
            : workflowProcessor.segmentedPromptRequest(
                workflow: workflow,
                detectedLanguage: nil,
                configuredLanguage: configuredLanguage,
                resolvedOutputFormat: resolvedOutputFormat
            )
        let segmentationPolicy = segmentedRequest.map { workflowSegmentationPolicy(for: $0) } ?? .default
        let screenContextTask = workflow.usesScreenContext ? self.screenContextTask : nil

        return { text in
            if workflowService.shouldSkipAIProcessingForShortDictation(text: text, workflow: workflow) {
                incrementalPostProcessing?.cancel()
                logger.info("Skipping workflow AI processing for short dictation")
                return text
            }
            modelPostProcessingRan?.withLock { $0 = true }

            guard let segmentedRequest else {
                incrementalPostProcessing?.cancel()
                let screenContext = await screenContextTask?.value
                return try await workflowProcessor.process(
                    workflow: workflow,
                    text: text,
                    detectedLanguage: detectedLanguage,
                    configuredLanguage: configuredLanguage,
                    resolvedOutputFormat: resolvedOutputFormat,
                    screenContext: screenContext
                )
            }

            return try await workflowProcessor.withAppleTranslateFallback(
                workflow: workflow,
                text: text,
                fallbackTranslationTarget: nil,
                detectedLanguage: detectedLanguage,
                configuredLanguage: configuredLanguage
            ) {
                let llmStart = CFAbsoluteTimeGetCurrent()
                let outcome = try await WorkflowSegmentedPostProcessor(policy: segmentationPolicy).process(
                    text: text,
                    incrementalSession: incrementalPostProcessing,
                    incrementalRequest: incrementalRequest,
                    segmentProcessor: { segment in
                        try await workflowProcessor.process(request: segmentedRequest, text: segment)
                    },
                    // Same request `process(workflow:)` builds for this workflow and text.
                    wholeTextProcessor: {
                        try await workflowProcessor.process(request: segmentedRequest, text: text)
                    }
                )
                let llmMs = String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - llmStart) * 1000)
                let elapsedMs = stopTimingStart.map { String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - $0) * 1000) } ?? "n/a"
                logger.info("Stop timing: segmented workflow LLM done elapsedMs=\(elapsedMs, privacy: .public), llmMs=\(llmMs, privacy: .public), \(outcome.report.logDescription, privacy: .public)")
                return outcome.text
            }
        }
    }

    /// Arms incremental workflow post-processing for the current recording when the
    /// matched workflow opted in and the live preview runs on the dictation engine,
    /// so its confirmed text can become the final transcript.
    private func refreshIncrementalWorkflowPostProcessing(forceRestart: Bool = false) {
        guard state == .recording, !isStopInFlight else { return }

        let configuration = incrementalWorkflowPostProcessingConfiguration()
        if !forceRestart,
           let current = incrementalWorkflowPostProcessing,
           current.request == configuration?.request,
           current.policy == configuration?.policy {
            return
        }

        // A replacement session of the same recording keeps counting the tokens
        // the replaced one already used.
        let earlierLLMUsage = incrementalWorkflowPostProcessing?.usage
        cancelIncrementalWorkflowPostProcessing()
        guard let configuration else { return }

        let workflowProcessor = workflowTextProcessingService
        let request = configuration.request
        incrementalWorkflowPostProcessing = WorkflowIncrementalPostProcessingSession(
            request: request,
            policy: configuration.policy,
            prepareInput: configuration.prepareInput,
            processor: { segment in
                try await workflowProcessor.process(request: request, text: segment)
            },
            usage: earlierLLMUsage ?? LLMUsageLedger()
        )
        logger.info("Incremental workflow post-processing armed for this recording localProvider=\(configuration.policy.isLocalProvider, privacy: .public)")
    }

    /// Segmentation tuned for the provider `request` will actually use. Uses the
    /// locality snapshotted into the request, so it matches the request identity.
    private func workflowSegmentationPolicy(for request: WorkflowLLMRequest) -> WorkflowSegmentationPolicy {
        WorkflowSegmentationPolicy.default.forLLMProvider(
            isLocal: request.providerResolution?.isLocal
                ?? promptProcessingService.workflowUsesLocalLLMProvider(providerOverride: request.providerId)
        )
    }

    private func incrementalWorkflowPostProcessingConfiguration() -> (
        request: WorkflowLLMRequest,
        policy: WorkflowSegmentationPolicy,
        prepareInput: @MainActor (String) -> String
    )? {
        guard let workflow = matchedWorkflow,
              workflow.usesSegmentedPostProcessing,
              let streamingParams = lastStreamingParams,
              lastPreviewFollowsDictationEngine,
              !postProcessingPipeline.hasPluginStepsBeforeLLMStep else {
            return nil
        }

        let activeApp = capturedActiveApp ?? (name: nil, bundleId: nil, url: nil)
        let outputFormat = WorkflowOutputFormatResolver.resolvedFormat(
            storedFormat: effectiveOutputFormat,
            bundleIdentifier: activeApp.bundleId,
            url: activeApp.url
        )
        let languageSelection = streamingParams.languageSelection
        let configuredLanguage = languageSelection.requestedLanguage
        guard let request = workflowTextProcessingService.segmentedPromptRequest(
            workflow: workflow,
            detectedLanguage: nil,
            configuredLanguage: configuredLanguage,
            resolvedOutputFormat: outputFormat
        ) else {
            return nil
        }

        // Mirror what the stop path does to the live result before the LLM step:
        // number normalization at live-session finish, then the pipeline's built-in
        // steps. A mismatch is caught by the prefix check at stop.
        let pipeline = postProcessingPipeline
        let normalizeNumbers = streamingParams.normalizeNumbers
        let normalizationLanguages = TranscriptionNormalizationService.normalizationLanguages(
            task: streamingParams.task,
            detectedLanguage: nil,
            configuredLanguage: configuredLanguage,
            configuredLanguageCandidates: languageSelection.selectedCodes
        )
        let context = PostProcessingContext(
            appName: activeApp.name,
            bundleIdentifier: activeApp.bundleId,
            url: activeApp.url,
            language: configuredLanguage
        )
        let dictationContext = DictationRuntimeContext(
            engineId: streamingParams.engineOverrideId ?? streamingParams.providerId,
            modelId: modelManager.resolvedModelId(
                engineOverrideId: streamingParams.engineOverrideId,
                cloudModelOverride: streamingParams.cloudModelOverride
            ),
            configuredLanguage: configuredLanguage,
            configuredLanguageCandidates: languageSelection.selectedCodes,
            detectedLanguage: nil
        )
        let prepareInput: @MainActor (String) -> String = { text in
            let normalized = TranscriptionNormalizationService.normalizeText(
                text,
                languages: normalizationLanguages,
                normalizeNumbers: normalizeNumbers
            )
            return pipeline.textBeforeLLMStep(
                normalized,
                context: context,
                dictationContext: dictationContext,
                outputFormat: outputFormat,
                normalizeNumbers: normalizeNumbers
            )
        }
        return (request, workflowSegmentationPolicy(for: request), prepareInput)
    }

    private func cancelIncrementalWorkflowPostProcessing() {
        incrementalWorkflowPostProcessing?.cancel()
        incrementalWorkflowPostProcessing = nil
    }

    /// Executes an action plugin and handles its result (feedback, clipboard URL, events).
    private func executeActionPlugin(
        _ plugin: any ActionPlugin,
        pluginId: String,
        text: String,
        activeApp: (name: String?, bundleId: String?, url: String?),
        language: String? = nil,
        originalText: String? = nil
    ) async throws {
        let actionContext = ActionContext(
            appName: activeApp.name,
            bundleIdentifier: activeApp.bundleId,
            url: activeApp.url,
            language: language,
            originalText: originalText ?? text
        )
        let actionResult = try await plugin.execute(input: text, context: actionContext)

        guard actionResult.success else {
            throw NSError(domain: "ActionPlugin", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: actionResult.message])
        }

        if let url = actionResult.url {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
        }
        actionFeedbackMessage = actionResult.message
        actionFeedbackIcon = actionResult.icon ?? "checkmark.circle.fill"
        actionDisplayDuration = actionResult.displayDuration ?? 3.5
        EventBus.shared.emit(.actionCompleted(ActionCompletedPayload(
            actionId: pluginId, success: true, message: actionResult.message,
            url: actionResult.url, appName: activeApp.name, bundleIdentifier: activeApp.bundleId
        )))
    }

    // MARK: - Workflow Palette

    var canCopyLastTranscription: Bool {
        recentTranscriptionStore.latestEntry(historyRecords: historyService.recentRecords) != nil
    }

    func copyLastTranscriptionToClipboard() {
        guard let entry = recentTranscriptionStore.latestEntry(historyRecords: historyService.recentRecords) else { return }
        let text = entry.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        let pasteboard = pasteboardProvider()
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// True when Correct Last Dictation has a dictation to open.
    var canCorrectLastDictation: Bool {
        lastDictationCorrectionHandler.latestTarget() != nil
    }

    /// Opens the Correct Last Dictation editor, or closes it when it is already open.
    func triggerCorrectLastDictation() {
        promptPaletteHandler.hide()
        recentTranscriptionPaletteHandler.hide()
        // A running workflow or Insert also shows the inserting state, and its paste would land
        // in the editor, which takes the keyboard focus.
        let isPasting = isProcessingStandaloneWorkflow || isInsertingUndeliveredTranscript
        lastDictationCorrectionHandler.toggle(currentState: isPasting ? .processing : state)
    }

    func pasteLastTranscription() {
        // The editor would otherwise receive the paste meant for the focused app.
        lastDictationCorrectionHandler.cancel()
        promptPaletteHandler.hide()
        recentTranscriptionPaletteHandler.hide()
        // The undelivered-transcript feedback keeps the state busy, so insert its transcript here.
        if case .insertUndeliveredTranscript(let transcript)? = actionFeedbackAction {
            insertUndeliveredTranscript(transcript)
            return
        }
        // Any other banner keeps the state busy as well, and the shortcut would do nothing until
        // the banner expires (#2293). A queued dictation would start as the banner closes and
        // drop the paste, so it stays queued until the feedback that ends the paste is gone.
        let queuedDictationStart = pendingHotkeyDictationStart
        pendingHotkeyDictationStart = nil
        dismissActionFeedback()
        pendingHotkeyDictationStart = queuedDictationStart
        recentTranscriptionPaletteHandler.insertLatest(currentState: state)
    }

    func readBackLastTranscription() {
        guard let text = lastTranscribedText else { return }
        speechFeedbackService.readBack(text: text, language: lastTranscriptionLanguage)
    }

    // MARK: - Undo Last Dictation / Restore Raw Transcript (issue #999)

    /// Deletes the text inserted by the most recent successful dictation.
    /// Safe no-op with user feedback unless the exact inserted text is still
    /// immediately before the caret in the same app and field.
    func undoLastDictation() {
        switch dictationUndoService.perform(.undo) {
        case .success:
            showNotchFeedback(
                message: localizedAppText(
                    "Last dictation undone.",
                    de: "Letztes Diktat rückgängig gemacht."
                ),
                icon: "arrow.uturn.backward",
                errorCategory: "insertion"
            )
        case .failed(let failure):
            reportDictationUndoFailure(failure)
        }
    }

    /// Replaces the most recent inserted post-processed text with its raw
    /// transcript. Unavailable when raw and inserted text are identical.
    func restoreRawTranscript() {
        switch dictationUndoService.perform(.restore) {
        case .success:
            showNotchFeedback(
                message: localizedAppText(
                    "Raw transcript restored.",
                    de: "Rohtext wiederhergestellt."
                ),
                icon: "text.badge.checkmark",
                errorCategory: "insertion"
            )
        case .failed(let failure):
            reportDictationUndoFailure(failure)
        }
    }

    private func reportDictationUndoFailure(_ failure: DictationUndoService.Failure) {
        switch state {
        case .idle, .error:
            showNotchFeedback(
                message: failure.feedbackMessage,
                icon: "exclamationmark.triangle",
                isError: true,
                errorCategory: "insertion"
            )
        case .recording, .processing, .inserting, .promptSelection, .promptProcessing:
            // A rejected shortcut must not replace an active operation with an
            // insertion-feedback timer that later cancels its recording/tasks.
            // During a recording or transcription the indicator shows it briefly
            // instead, so it is not only heard.
            errorLogService.addEntry(message: failure.feedbackMessage, category: "insertion")
            showRejectedShortcutWarning(failure.feedbackMessage)
            accessibilityAnnouncementService.announceError(failure.feedbackMessage)
            soundService.play(.error, enabled: soundFeedbackEnabled)
        }
    }

    /// Keeps recent-transcription state and the history record consistent with
    /// the text that remains in the document after a raw restore. The
    /// historical transcription record itself is never erased by an undo.
    private func reflectRawTranscriptRestore(id: UUID, rawText: String) {
        recentTranscriptionStore.updateFinalText(id: id, finalText: rawText)
        if let record = historyService.record(withID: id) {
            historyService.updateRecord(record, finalText: rawText)
        }
        updateCompletedDictationSessionText(id: id, text: rawText)
        lastTranscribedText = rawText
    }

    /// Keeps this session's copies of a dictation in step with a correction from Correct Last
    /// Dictation. The handler has updated History and the recent transcriptions already; the
    /// text in the target app stays as it was inserted.
    private func reflectCorrectedLastDictation(id: UUID, correctedText: String) {
        // Not persisted yet: the history record is written with the corrected text.
        if let index = pendingPostInsertionDictationIndex(id: id) {
            pendingPostInsertionDictations[index].finalText = correctedText
        }
        updateCompletedDictationSessionText(id: id, text: correctedText)
        // A pending Insert offer for this dictation inserts the corrected text.
        if case .insertUndeliveredTranscript(let transcript)? = actionFeedbackAction,
           transcript.completion.id == id {
            actionFeedbackAction = .insertUndeliveredTranscript(transcript.with(text: correctedText))
        }
        if let transcript = deferredUndeliveredTranscript, transcript.completion.id == id {
            deferredUndeliveredTranscript = transcript.with(text: correctedText)
        }
        // Read Back follows the corrected text, unless a newer dictation has finished since.
        if recentTranscriptionStore.sessionEntries.first?.id == id {
            lastTranscribedText = correctedText
        }
    }

    private func updateCompletedDictationSessionText(id: UUID, text: String) {
        guard let session = dictationSessions[id], session.status == .completed,
              var transcription = session.transcription else { return }
        transcription.text = text
        transcription.wordsCount = WordCount.count(in: text)
        storeDictationSession(DictationSessionSnapshot(
            id: session.id, status: session.status, transcription: transcription, error: session.error
        ))
    }

    var canRecoverLastRecording: Bool {
        audioRecordingService.latestRecoveryRecordingURL != nil
    }

    func recoverLastRecording(openSettingsWindow: Bool = true) {
        guard audioRecordingService.latestRecoveryRecordingURL != nil else { return }

        if let navigationCoordinator = SettingsNavigationCoordinator.shared {
            navigationCoordinator.navigate(to: .dictationRecovery)
        }
        if openSettingsWindow {
            ManagedAppWindowOpener.shared.open(id: "settings")
        }
    }

    func triggerWorkflowPalette() {
        lastDictationCorrectionHandler.cancel()
        recentTranscriptionPaletteHandler.hide()
        promptPaletteHandler.triggerSelection(currentState: state, soundFeedbackEnabled: soundFeedbackEnabled)
    }

    func processWorkflowHotkeyText(workflowId: UUID) {
        lastDictationCorrectionHandler.cancel()
        recentTranscriptionPaletteHandler.hide()
        promptPaletteHandler.hide()
        guard let workflow = workflowService.workflow(id: workflowId) else { return }
        promptPaletteHandler.processWorkflowDirectly(
            workflow: workflow,
            currentState: state,
            soundFeedbackEnabled: soundFeedbackEnabled
        )
    }

    func triggerRecentTranscriptionsPalette() {
        lastDictationCorrectionHandler.cancel()
        promptPaletteHandler.hide()
        recentTranscriptionPaletteHandler.triggerSelection(currentState: state)
    }

    private func startTargetAppCorrectionLearningIfNeeded(
        insertedText: String,
        baseline: TextInsertionService.FocusedTextObservation?,
        contributionContext: CorrectionContributionContext?,
        accessibilityObservationLease: TargetAppAccessibilityObservationLease?
    ) -> Bool {
        targetAppCorrectionLearningTask?.cancel()
        targetAppCorrectionLearningTask = nil

        let shouldLearn = shouldTrackTargetAppCorrectionLearning
        guard shouldLearn || contributionContext != nil else {
            return false
        }

        targetAppCorrectionLearningTask = Task {
            @MainActor [
                weak self,
                baseline,
                insertedText,
                contributionContext,
                shouldLearn,
                accessibilityObservationLease
            ] in
            defer {
                accessibilityObservationLease?.end()
                self?.clearTargetAppAccessibilityObservation(
                    ifMatching: accessibilityObservationLease
                )
            }
            guard let self else { return }
            let result = await self.targetAppCorrectionLearningService.trackInsertion(
                insertedText: insertedText,
                baseline: baseline
            )
            guard !Task.isCancelled else { return }
            self.targetAppCorrectionLearningTask = nil
            if let contributionContext,
               let correctionObservation = result.correctionObservation {
                EventBus.shared.emit(.textCorrectionCommitted(TextCorrectionCommittedPayload(
                    id: UUID(),
                    capturedAt: Date(),
                    originalText: insertedText,
                    correctedText: correctionObservation.correctedInsertedText,
                    language: contributionContext.language,
                    engineId: contributionContext.engineId,
                    modelId: contributionContext.modelId,
                    appVersion: AppConstants.appVersion,
                    appBuild: AppConstants.buildVersion,
                    platformVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                    commitSignal: correctionObservation.commitSignal?.contributionPayloadValue,
                    sourceChannel: AppConstants.isDevelopment ? .development : .production
                )))
            }
            guard shouldLearn, !result.learnedCorrections.isEmpty else { return }
            self.showLearnedCorrectionsFeedback(result.learnedCorrections)
        }
        return true
    }

    private var improveTypeWhisperCaptureEnabled: Bool {
        UserDefaults.standard.bool(forKey: UserDefaultsKeys.improveTypeWhisperCaptureEnabled)
    }

    private func cancelTargetAppCorrectionLearning() {
        targetAppCorrectionLearningTask?.cancel()
        targetAppCorrectionLearningTask = nil
        endTargetAppAccessibilityObservation()
    }

    private func beginTargetAppAccessibilityObservationIfNeeded(
        bundleIdentifier: String?
    ) {
        if targetAppAccessibilityObservationLease != nil {
            return
        }
        guard shouldTrackTargetAppCorrectionLearning
                || improveTypeWhisperCaptureEnabled
                || liveFieldTranscriptEnabled else {
            return
        }
        targetAppAccessibilityObservationLease = textInsertionService
            .beginChromiumAccessibilityObservation(bundleIdentifier: bundleIdentifier)
    }

    private func endTargetAppAccessibilityObservation() {
        let lease = targetAppAccessibilityObservationLease
        targetAppAccessibilityObservationLease = nil
        lease?.end()
    }

    private func finishTargetAppAccessibilityObservation(
        _ lease: TargetAppAccessibilityObservationLease?
    ) {
        lease?.end()
        clearTargetAppAccessibilityObservation(ifMatching: lease)
    }

    private func clearTargetAppAccessibilityObservation(
        ifMatching lease: TargetAppAccessibilityObservationLease?
    ) {
        guard let lease,
              targetAppAccessibilityObservationLease === lease else {
            return
        }
        targetAppAccessibilityObservationLease = nil
    }

    private func clearActionFeedbackAction() {
        actionFeedbackActionTitle = nil
        actionFeedbackAction = nil
    }

    private func showLearnedCorrectionsFeedback(_ learned: [LearnedDictionaryCorrection]) {
        guard !learned.isEmpty else { return }

        let message: String
        if learned.count == 1, let correction = learned.first {
            message = String.localizedStringWithFormat(
                String(localized: "Saved to Dictionary: “%@” -> “%@”"),
                correction.original,
                correction.replacement
            )
        } else {
            message = String.localizedStringWithFormat(
                String(localized: "Saved %d corrections to Dictionary"),
                learned.count
            )
        }

        showNotchFeedback(
            message: message,
            icon: "wand.and.sparkles",
            duration: 12.0,
            action: .undoLearnedCorrections(learned)
        )
    }

    func performActionFeedbackAction(openRecoverySettingsWindow: Bool = true) {
        guard let actionFeedbackAction else { return }

        // The user took the offered way out, so the menu bar stops showing the error.
        // A failing retry sets a fresh summary through its own error feedback.
        lastDictationError = nil

        switch actionFeedbackAction {
        case .undoLearnedCorrections(let learnedCorrections):
            dictionaryService.undoLearnedCorrections(learnedCorrections)
            showNotchFeedback(
                message: String(localized: "Correction learning undone"),
                icon: "arrow.uturn.backward.circle.fill",
                duration: 2.5
            )
        case .openDictationRecovery:
            recoverLastRecording(openSettingsWindow: openRecoverySettingsWindow)
        case .openSettings(let tab):
            SettingsNavigationCoordinator.shared?.navigate(to: tab)
            if openRecoverySettingsWindow {
                ManagedAppWindowOpener.shared.open(id: "settings")
            }
        case .insertUndeliveredTranscript(let transcript):
            insertUndeliveredTranscript(transcript)
        }
    }

    /// The prompt palette looks up the selected text before it shows anything, and an insertion
    /// from the recent transcriptions palette keeps running after the palette hides. A dictation
    /// can start meanwhile. Their late feedback, such as "Please select or copy some text first.",
    /// must not replace a recording or processing dictation: the state would leave the
    /// recording, and the capture and the display activity would keep running without it.
    private var acceptsPaletteFeedback: Bool {
        state != .recording && state != .processing
    }

    func showPaletteFeedback(message: String, icon: String, duration: TimeInterval, isError: Bool, category: String?) {
        guard acceptsPaletteFeedback else { return }
        showNotchFeedback(message: message, icon: icon, duration: duration, isError: isError, errorCategory: category ?? "general")
    }

    func showPaletteError(_ message: String) {
        guard acceptsPaletteFeedback else { return }
        showError(message, category: "prompt")
    }

    private func showNotchFeedback(
        message: String,
        icon: String,
        duration: TimeInterval = 2.5,
        isError: Bool = false,
        errorCategory: String = "general",
        errorCode: String? = nil,
        action: ActionFeedbackAction? = nil
    ) {
        actionFeedbackMessage = message
        actionFeedbackIcon = icon
        actionFeedbackIsError = isError
        clearActionFeedbackAction()
        actionFeedbackAction = action
        actionFeedbackActionTitle = action?.title
        actionDisplayDuration = duration
        state = .inserting

        if isError {
            errorLogService.addEntry(message: message, category: errorCategory, code: errorCode)
            // Every error banner, not only those from showError, stays visible in the menu bar.
            lastDictationError = ErrorSummary(message: message, settingsTab: action?.settingsTab)
        }
        // The banner appears next to the app the user is working in, so VoiceOver
        // users would not notice it without an announcement.
        accessibilityAnnouncementService.announceFeedback(message, isError: isError)

        startActionFeedbackLifetime(duration: duration)
    }

    func setActionFeedbackHovered(_ hovered: Bool) {
        guard state == .inserting, actionFeedbackMessage != nil else {
            indicatorFeedbackLifetime.setHovered(false)
            return
        }
        indicatorFeedbackLifetime.setHovered(hovered)
    }

    var canDismissActionFeedback: Bool {
        state == .inserting && actionFeedbackMessage != nil
            && !isInsertingUndeliveredTranscript && !isProcessingStandaloneWorkflow
    }

    /// Whether Escape closes the feedback banner instead of reaching the foreground app (#2293).
    private var closesFeedbackOnEscape: Bool {
        guard canDismissActionFeedback, cancellationBehavior != .disabled, isIndicatorOnScreen() else { return false }
        // TypeWhisper's own panels, such as the Correct Last Dictation editor, close on Escape.
        return !(NSApp.keyWindow is NSPanel)
    }

    func dismissActionFeedback() {
        guard canDismissActionFeedback else { return }
        indicatorFeedbackLifetime.finishImmediately()
    }

    private func setStandaloneWorkflowProcessing(_ isProcessing: Bool) {
        isProcessingStandaloneWorkflow = isProcessing
        guard !isProcessing, state == .inserting else { return }
        if pendingHotkeyDictationStart != nil {
            resetDictationState()
        } else if actionFeedbackMessage != nil {
            startActionFeedbackLifetime(duration: actionDisplayDuration)
        }
    }

    private func startActionFeedbackLifetime(duration: TimeInterval) {
        insertingResetTask?.cancel()
        insertingResetTask = nil
        // Workflow progress owns the target until processing, insertion and clipboard
        // restoration finish. Only its final feedback gets a dismissible lifetime.
        guard !isProcessingStandaloneWorkflow else {
            indicatorFeedbackLifetime.cancel()
            return
        }
        let shouldRemainPaused = indicatorFeedbackLifetime.isPaused
        indicatorFeedbackLifetime.start(duration: duration) { [weak self] in
            self?.resetDictationState()
        }
        if shouldRemainPaused {
            indicatorFeedbackLifetime.setHovered(true)
        }
    }

    /// Only the successful dictation path reaches this boundary, after returning
    /// from insertion/Auto Enter. Other uses of .inserting may still own focus.
    func beginFinalDictationFeedback() {
        state = .inserting
#if !APPSTORE
        showingCompletedDictationFeedbackForSiri = true
        hotkeyService.resumePendingMicrophoneSiriHoldIfReady()
#endif
    }

    /// A hotkey press queued while a dictation was processed starts once that dictation has
    /// ended with a message, such as "No speech recognized", and not when the message expires,
    /// as it does when it arrives while a message is shown. The user already speaks, and a
    /// message with a saved recording stays for 12 seconds.
    private func startQueuedDictationWithoutWaitingForFeedback() {
        guard !Task.isCancelled, pendingHotkeyDictationStart != nil, canDismissActionFeedback else { return }
        insertingResetTask?.cancel()
        insertingResetTask = Task {
            await Task.yield()
            // Releasing the shortcut meanwhile cancels the start. The message then stays until
            // it expires.
            guard !Task.isCancelled, pendingHotkeyDictationStart != nil else { return }
            resetDictationState()
        }
    }

    static let successfulInsertionDuration: Duration = .seconds(1.5)

    private func scheduleInsertingReset(after delay: Duration) {
        insertingResetTask?.cancel()
        let shouldStartQueuedDictation = pendingHotkeyDictationStart != nil
        insertingResetTask = Task {
            if shouldStartQueuedDictation {
                await Task.yield()
            } else {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            resetDictationState()
        }
    }

    func updateExternalStreamingDisplay(active: Bool) {
        externalStreamingDisplayCount += active ? 1 : -1
        // A Live Transcript window opened during the recording asks for the preview that was
        // skipped to avoid re-uploading audio to the cloud engine (#1771); start it now.
        if active, state == .recording, lastStreamingParams == nil, skippedCloudPreviewParams != nil {
            logger.info("A live transcript display opened, starting the skipped live preview")
            startLiveStreaming(allowLiveTranscription: true)
        }
    }

    private func showRecoveryAwareFeedback(
        message: String,
        icon: String,
        duration: TimeInterval,
        isError: Bool = false,
        errorCategory: String = "general",
        errorCode: String? = nil,
        recoveryPreservation: DictationRecoveryPreservationResult,
        fallbackAction: ActionFeedbackAction? = nil
    ) {
        guard recoveryPreservation.newlyPreservedURL != nil else {
            showNotchFeedback(
                message: message,
                icon: icon,
                duration: duration,
                isError: isError,
                errorCategory: errorCategory,
                errorCode: errorCode,
                action: fallbackAction
            )
            return
        }

        let recoveryMessage = String(localized: "The recording was saved to Dictation Recovery.")
        showNotchFeedback(
            message: "\(message)\n\(recoveryMessage)",
            icon: icon,
            duration: 12.0,
            isError: isError,
            errorCategory: errorCategory,
            errorCode: errorCode,
            action: .openDictationRecovery
        )
    }

    /// What the no-speech check read for a take, for the error log and the diagnostics export.
    nonisolated static func noSpeechDiagnosticCode(
        rawDuration: TimeInterval,
        peakLevel: Float,
        inputTransport: String,
        usedVoiceProcessing: Bool,
        speechVerdict: DictationSpeechGate.Verdict?
    ) -> String {
        "no-speech-detected; duration=\(String(format: "%.1f", rawDuration))s; peakLevel=\(String(format: "%.4f", peakLevel)); input=\(inputTransport); voiceProcessing=\(usedVoiceProcessing); speechCheck=\(speechVerdict?.rawValue ?? "none")"
    }

    nonisolated static func errorFeedbackDuration(message: String, baseDuration: TimeInterval) -> TimeInterval {
        max(baseDuration, min(12.0, Double(message.count) / 25.0))
    }

    func clearLastDictationError() {
        lastDictationError = nil
    }

    /// `code` is a privacy-safe reason for support diagnostics, written to the error log only.
    private func showError(
        _ message: String,
        category: String = "general",
        code: String? = nil,
        recoveryPreservation: DictationRecoveryPreservationResult? = nil,
        settingsTab: SettingsTab? = nil
    ) {
        soundService.play(.error, enabled: soundFeedbackEnabled)
        let settingsAction = settingsTab.map(ActionFeedbackAction.openSettings)
        // Setup errors need time to read and reach the button; transient errors stay brief.
        // Long messages, such as a provider's own error text, get reading time on top.
        let duration = Self.errorFeedbackDuration(
            message: message,
            baseDuration: settingsAction == nil ? 3.0 : 8.0
        )
        if let recoveryPreservation {
            showRecoveryAwareFeedback(
                message: message,
                icon: "xmark.circle.fill",
                duration: duration,
                isError: true,
                errorCategory: category,
                errorCode: code,
                recoveryPreservation: recoveryPreservation,
                fallbackAction: settingsAction
            )
        } else {
            showNotchFeedback(
                message: message,
                icon: "xmark.circle.fill",
                duration: duration,
                isError: true,
                errorCategory: category,
                errorCode: code,
                action: settingsAction
            )
        }
    }

    /// Settings page where the user can fix a transcription setup error, or nil for transient failures.
    /// With the provider known, engine setup errors open that engine's own settings page, which is
    /// what the message points to; Discover plugins stays the target when the engine is not installed.
    static func settingsTab(forTranscriptionError error: Error, providerId: String? = nil) -> SettingsTab? {
        if let failure = error as? AutomaticRecoveryFallbackFailure {
            return settingsTab(forTranscriptionError: failure.primaryError, providerId: providerId)
        }

        if let transcriptionError = error as? TranscriptionEngineError {
            switch transcriptionError {
            case .noEngineSelected, .modelNotLoaded, .modelLoadFailed(_), .languageNotOffered(_, _, _):
                return .dictation
            case .engineUnavailable(_, _), .appleSpeechModelNotLoaded:
                return engineSettingsTab(providerId: providerId)
            case .managedPolicyRefused(_, _):
                // Settings > Advanced lists what the organization manages.
                return .advanced
            case .transcriptionFailed(_), .modelDownloadFailed(_):
                return nil
            }
        }

        if let pluginError = error as? PluginTranscriptionError {
            switch pluginError {
            case .notConfigured, .invalidApiKey:
                return engineSettingsTab(providerId: providerId)
            case .noModelSelected:
                return .dictation
            case .rateLimited, .fileTooLarge, .apiError(_), .networkError(_):
                return nil
            }
        }

        return nil
    }

    private static func engineSettingsTab(providerId: String?) -> SettingsTab {
        guard let providerId,
              let plugin = PluginManager.shared?.installedTranscriptionPlugin(for: providerId) else {
            return .integrations
        }
        return .installedPlugin(pluginId: plugin.id)
    }

    private func startRecordingTimer() {
        recordingDuration = 0
        isRecordingInputSilent = false
        if recordingDisplayActivity == nil {
            recordingDisplayActivity = beginRecordingDisplayActivity()
        }
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let start = self.recordingStartTime else { return }
                let elapsed = Date().timeIntervalSince(start)
                if Self.recordingDurationChangesIndicator(from: self.recordingDuration, to: elapsed) {
                    self.recordingDuration = elapsed
                }
                self.updateRecordingInputSilence(recordingDuration: elapsed)
            }
        }
    }

    private func releaseRecordingDisplayActivity() {
        guard let recordingDisplayActivity else { return }
        endRecordingDisplayActivity(recordingDisplayActivity)
        self.recordingDisplayActivity = nil
    }

    /// The indicator shows whole seconds and only checks whether half a second has
    /// passed. Publishing the other ticks of the 10 Hz timer re-rendered every view
    /// that observes this view model without a visible change.
    nonisolated static func recordingDurationChangesIndicator(
        from published: TimeInterval,
        to elapsed: TimeInterval
    ) -> Bool {
        Int(published) != Int(elapsed) || (published < 0.5) != (elapsed < 0.5)
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        releaseRecordingDisplayActivity()
        recordingDuration = 0
        isRecordingInputSilent = false
        stopSilenceEndpointMonitor()
    }

    /// Watches a hotkey dictation for trailing silence while the setting is on. Only a
    /// toggle-mode session stops on it; a hybrid press can still become one after the start.
    private func startSilenceEndpointMonitorIfNeeded(sessionID: UUID) {
        stopSilenceEndpointMonitor()
        // Sessions started without a shortcut, such as API requests, never become toggle sessions.
        guard toggleSilenceStopEnabled, hotkeyService.currentMode != nil else { return }
        silenceEndpointMonitor.start(sessionID: sessionID, silenceDuration: toggleSilenceStopDuration)
    }

    private func stopSilenceEndpointMonitor() {
        silenceEndpointMonitor.stop()
        silenceStopCountdownSeconds = nil
    }

    /// Push-to-talk and holding the hybrid shortcut never stop on silence.
    private var appliesToggleSilenceStop: Bool {
        toggleSilenceStopEnabled && hotkeyService.currentMode == .toggle
    }

    private func handleSilenceEndpointPhase(_ phase: DictationSilenceEndpointDetector.Phase, sessionID: UUID) {
        guard sessionID == activeDictationSessionID else { return }
        var countdownSeconds: Int?
        if case .stopping(let remaining) = phase,
           state == .recording,
           !isStopInFlight,
           appliesToggleSilenceStop {
            countdownSeconds = DictationSilenceEndpointDetector.countdownSeconds(for: remaining)
        }
        if silenceStopCountdownSeconds != countdownSeconds {
            silenceStopCountdownSeconds = countdownSeconds
        }
    }

    /// Ends a toggle dictation whose trailing silence reached the configured duration, through
    /// the same stop as a second press of the shortcut: transcription, workflows, insertion,
    /// history and recovery stay the same. A report for another session, a recording that is
    /// already stopping, another mode or a setting turned off in the meantime does nothing.
    private func handleSilenceEndpoint(sessionID: UUID) {
        guard sessionID == activeDictationSessionID else { return }
        silenceStopCountdownSeconds = nil
        guard state == .recording,
              !isStopInFlight,
              isRecordingInputReady,
              appliesToggleSilenceStop else { return }
        logger.info(
            "Silence endpoint reached, stopping toggle dictation: silenceSeconds=\(String(format: "%.1f", self.toggleSilenceStopDuration), privacy: .public)"
        )
        // The shortcut no longer counts as active, so its next press starts a new dictation.
        hotkeyService.cancelDictation()
        stopDictation(stoppedAfterSilence: true)
    }

    private func updateRecordingInputSilence(recordingDuration: TimeInterval) {
        let isSilent = state == .recording
            && isRecordingInputReady
            && isRecordingInputSilentSoFar(
                recordingDuration: recordingDuration,
                peakLevel: audioRecordingService.peakRawAudioLevel
            )
        if isRecordingInputSilent != isSilent {
            isRecordingInputSilent = isSilent
            if isSilent, let silentInputWarningMessage {
                accessibilityAnnouncementService.announceWarning(silentInputWarningMessage)
            }
        }
    }
}

enum ShortSpeechDecision: Equatable {
    case discardTooShort
    case discardNoSpeech
    case discardDigitalSilence
    case transcribe

    var logDescription: String {
        switch self {
        case .discardTooShort:
            "discardTooShort"
        case .discardNoSpeech:
            "discardNoSpeech"
        case .discardDigitalSilence:
            "discardDigitalSilence"
        case .transcribe:
            "transcribe"
        }
    }
}

func hasConfirmedTranscriptionResultText(_ result: TranscriptionResult?) -> Bool {
    guard let result else { return false }
    return !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

enum DictationInsertionTextFormatter {
    static func contextualInsertionEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: UserDefaultsKeys.appFormattingEnabled)
    }

    static func standaloneValueFinalPeriodCleanupEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: UserDefaultsKeys.stripFinalPeriodFromStandaloneValuesEnabled)
    }

    static func textForInsertion(
        _ text: String,
        insertionContext: TextInsertionService.InsertionContext? = nil,
        contextualInsertionEnabled: Bool = true,
        standaloneValueFinalPeriodCleanupEnabled: Bool = true
    ) -> String {
        guard contextualInsertionEnabled, let insertionContext else {
            return text
        }

        let boundaries = insertionBoundaries(for: insertionContext)
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isHighConfidenceMidSentenceInsertion(boundaries) {
            result = lowercasingFirstWordIfSafe(result)
        }
        if shouldStripFinalPeriod(boundaries) {
            result = strippingSingleFinalPeriod(result)
        }
        if shouldStripStandaloneValueFinalPeriod(
            result,
            boundaries: boundaries,
            enabled: standaloneValueFinalPeriodCleanupEnabled
        ) {
            result = strippingSingleFinalPeriod(result)
        }

        if let previous = boundaries.previousCharacter,
           let first = result.first,
           shouldInsertSpace(between: previous, and: first) {
            result = " " + result
        }

        if let next = boundaries.nextCharacter {
            if let last = result.last,
               shouldInsertSpace(between: last, and: next) {
                result += " "
            }
        }

        return result
    }

    private struct InsertionBoundaries {
        let previousCharacter: Character?
        let nextCharacter: Character?
        let previousNonWhitespaceCharacter: Character?
        let nextNonWhitespaceCharacter: Character?
        /// A line break sits between the previous text and the cursor, so the
        /// dictation starts a new line or paragraph rather than continuing a
        /// sentence.
        let lineBreakBeforeInsertion: Bool
        /// A line break sits between the cursor and the following text, so
        /// that text belongs to another line and says nothing about whether
        /// the dictation ends mid-sentence.
        let lineBreakAfterInsertion: Bool
    }

    private static func insertionBoundaries(
        for context: TextInsertionService.InsertionContext
    ) -> InsertionBoundaries {
        guard let selectedRange = Range(context.selectedRange, in: context.value) else {
            return InsertionBoundaries(
                previousCharacter: context.previousCharacter,
                nextCharacter: context.nextCharacter,
                previousNonWhitespaceCharacter: nonWhitespaceCharacter(context.previousCharacter),
                nextNonWhitespaceCharacter: nonWhitespaceCharacter(context.nextCharacter),
                lineBreakBeforeInsertion: context.previousCharacter?.isNewline ?? false,
                lineBreakAfterInsertion: context.nextCharacter?.isNewline ?? false
            )
        }

        let previousCharacter = selectedRange.lowerBound > context.value.startIndex
            ? context.value[context.value.index(before: selectedRange.lowerBound)]
            : nil
        let nextCharacter = selectedRange.upperBound < context.value.endIndex
            ? context.value[selectedRange.upperBound]
            : nil

        let previous = previousNonWhitespaceCharacter(
            before: selectedRange.lowerBound,
            in: context.value
        )
        let next = nextNonWhitespaceCharacter(
            after: selectedRange.upperBound,
            in: context.value
        )

        return InsertionBoundaries(
            previousCharacter: previousCharacter,
            nextCharacter: nextCharacter,
            previousNonWhitespaceCharacter: previous.character,
            nextNonWhitespaceCharacter: next.character,
            lineBreakBeforeInsertion: previous.crossedLineBreak,
            lineBreakAfterInsertion: next.crossedLineBreak
        )
    }

    /// Walks back over whitespace from `index` and also reports whether a line
    /// break was skipped on the way.
    private static func previousNonWhitespaceCharacter(
        before index: String.Index,
        in value: String
    ) -> (character: Character?, crossedLineBreak: Bool) {
        var currentIndex = index
        var crossedLineBreak = false
        while currentIndex > value.startIndex {
            let previousIndex = value.index(before: currentIndex)
            let character = value[previousIndex]
            if !isWhitespace(character) {
                return (character, crossedLineBreak)
            }
            crossedLineBreak = crossedLineBreak || character.isNewline
            currentIndex = previousIndex
        }
        return (nil, crossedLineBreak)
    }

    /// Walks forward over whitespace from `index` and also reports whether a
    /// line break was skipped on the way.
    private static func nextNonWhitespaceCharacter(
        after index: String.Index,
        in value: String
    ) -> (character: Character?, crossedLineBreak: Bool) {
        var currentIndex = index
        var crossedLineBreak = false
        while currentIndex < value.endIndex {
            let character = value[currentIndex]
            if !isWhitespace(character) {
                return (character, crossedLineBreak)
            }
            crossedLineBreak = crossedLineBreak || character.isNewline
            currentIndex = value.index(after: currentIndex)
        }
        return (nil, crossedLineBreak)
    }

    private static func nonWhitespaceCharacter(_ character: Character?) -> Character? {
        guard let character, !isWhitespace(character) else { return nil }
        return character
    }

    /// A word directly before the cursor on the same line. A word on an
    /// earlier line does not count: after a line break the dictation starts a
    /// new line or paragraph, as below a greeting line.
    private static func isHighConfidenceMidSentenceInsertion(
        _ boundaries: InsertionBoundaries
    ) -> Bool {
        guard !boundaries.lineBreakBeforeInsertion,
              let previous = boundaries.previousNonWhitespaceCharacter else { return false }
        return isWordLike(previous)
    }

    private static func shouldStripFinalPeriod(_ boundaries: InsertionBoundaries) -> Bool {
        guard isHighConfidenceMidSentenceInsertion(boundaries),
              !boundaries.lineBreakAfterInsertion,
              let next = boundaries.nextNonWhitespaceCharacter else {
            return false
        }
        return isWordLike(next) || closingPunctuation.contains(next)
    }

    /// Strips a model-added final period when the whole transcript is a
    /// standalone value (email address, URL, number, version string) dropped
    /// into an empty field. Mutually exclusive with the mid-sentence rule
    /// above — that one needs surrounding text, this one needs none — so a
    /// period can only ever be stripped once.
    private static func shouldStripStandaloneValueFinalPeriod(
        _ text: String,
        boundaries: InsertionBoundaries,
        enabled: Bool
    ) -> Bool {
        guard enabled,
              boundaries.previousNonWhitespaceCharacter == nil,
              boundaries.nextNonWhitespaceCharacter == nil
        else {
            return false
        }
        return StandaloneValueFinalPeriodCleanup.shouldStripFinalPeriod(from: text)
    }

    /// Decides whether a transcript standing on its own is a value whose final
    /// period was added by the model rather than dictated, as in
    /// `name@example.com.` typed into an empty field.
    ///
    /// Conservative on purpose: only whole-text matches for email addresses,
    /// bare-domain URLs, decimal numbers, phone numbers, and version strings
    /// qualify. Abbreviations (`Dr.`, `U.S.`), prose, ambiguous numeric forms
    /// such as dates, and URLs carrying a path, query, or fragment keep
    /// their period — a dot is a legal part of those (RFC 3986 section 2.3).
    private enum StandaloneValueFinalPeriodCleanup {
        static func shouldStripFinalPeriod(from text: String) -> Bool {
            guard text.hasSuffix("."), !text.hasSuffix("..") else { return false }
            let candidate = String(text.dropLast())
            guard !candidate.isEmpty else { return false }
            if isAbbreviation(text) { return false }
            if isDateLike(candidate) { return false }
            return isEmailAddress(candidate)
                || isWebAddress(candidate)
                || isDecimalNumber(candidate)
                || isVersionString(candidate)
                || isPhoneNumber(candidate)
        }

        /// `Dr.`, `U.S.`, `e.g.`, `Dr.med.`, `Ph.D.` — never values. Each
        /// dot-separated group is either a single letter or a known
        /// abbreviation word, so `file.txt.` still counts as a value.
        private static let abbreviationExpression = try? NSRegularExpression(
            pattern: #"^(?:(?:[A-Za-z]|Dr|Mr|Mrs|Ms|No|St|Jr|Sr|Prof|Inc|Ltd|Co|etc|vs|bzw|ca|ggf|evtl|Nr|Tel|med|rer|nat|ing|dipl|phil|Ph)\.)+$"#,
            options: [.caseInsensitive]
        )

        private static let emailExpression = try? NSRegularExpression(
            pattern: #"^[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$"#
        )

        /// Bare-domain URLs only: `example.com`, `www.example.com`,
        /// `https://example.com`. A terminal dot directly after the host is
        /// the classic model-added sentence period. Once a path, query, or
        /// fragment is present the dot may belong to the resource
        /// (`https://example.com/search?q=Dr.`), so it stays untouched.
        private static let urlExpression = try? NSRegularExpression(
            pattern: #"^(?:https?://|ftp://|www\.)?(?:[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}(?::\d+)?$"#,
            options: [.caseInsensitive]
        )

        /// `3.14`, `1,5`, `1,000.50`, `1.000,50` — both English and German forms.
        private static let decimalExpression = try? NSRegularExpression(
            pattern: #"^\d{1,3}(?:[.,]\d{3})+(?:[.,]\d+)?$|^\d+[.,]\d+$"#
        )

        /// `19.04.2026`, `2026-09-27`, `27. 09. 2026` — ambiguous with
        /// versions, so untouched. Whitespace around the separators is
        /// accepted because dictation often inserts it (`27 / 09 / 2026`);
        /// without it such dates would fall through to the phone-number
        /// check and wrongly lose their period.
        private static let dateExpression = try? NSRegularExpression(
            pattern: #"^\d{1,2}\s*[./\-]\s*\d{1,2}\s*[./\-]\s*\d{2,4}$|^\d{4}\s*[./\-]\s*\d{1,2}\s*[./\-]\s*\d{1,2}$"#
        )

        private static let versionExpression = try? NSRegularExpression(
            pattern: #"^v?\d+(?:\.\d+){2,}$"#,
            options: [.caseInsensitive]
        )

        private static let phoneExpression = try? NSRegularExpression(
            pattern: #"^[+\d(][\d\s\-/.()]*$"#
        )

        private static func isAbbreviation(_ text: String) -> Bool {
            matches(abbreviationExpression, text)
        }

        private static func isEmailAddress(_ candidate: String) -> Bool {
            matches(emailExpression, candidate)
        }

        private static func isWebAddress(_ candidate: String) -> Bool {
            matches(urlExpression, candidate)
        }

        private static func isDecimalNumber(_ candidate: String) -> Bool {
            matches(decimalExpression, candidate)
        }

        private static func isDateLike(_ candidate: String) -> Bool {
            matches(dateExpression, candidate)
        }

        private static func isVersionString(_ candidate: String) -> Bool {
            matches(versionExpression, candidate)
        }

        private static func isPhoneNumber(_ candidate: String) -> Bool {
            guard matches(phoneExpression, candidate) else { return false }
            return candidate.filter(\.isWholeNumber).count >= 6
        }

        private static func matches(_ expression: NSRegularExpression?, _ text: String) -> Bool {
            guard let expression else { return false }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return expression.firstMatch(in: text, options: [], range: range) != nil
        }
    }

    private static func lowercasingFirstWordIfSafe(_ text: String) -> String {
        var result = text
        guard let wordRange = firstWordRange(in: result),
              shouldLowercaseFirstWord(String(result[wordRange])) else {
            return result
        }

        let firstIndex = wordRange.lowerBound
        let nextIndex = result.index(after: firstIndex)
        result.replaceSubrange(firstIndex..<nextIndex, with: String(result[firstIndex]).lowercased())
        return result
    }

    private static func firstWordRange(in text: String) -> Range<String.Index>? {
        var start = text.startIndex
        while start < text.endIndex, isWhitespace(text[start]) {
            start = text.index(after: start)
        }
        guard start < text.endIndex, isWordLike(text[start]) else {
            return nil
        }

        var end = text.index(after: start)
        while end < text.endIndex, isWordLike(text[end]) {
            end = text.index(after: end)
        }
        return start..<end
    }

    private static func shouldLowercaseFirstWord(_ word: String) -> Bool {
        guard word.count > 1,
              let first = word.first,
              isUppercaseLetter(first) else {
            return false
        }

        let remainder = word.dropFirst()
        guard remainder.contains(where: isLowercaseLetter) else {
            return false
        }
        return !remainder.contains(where: isUppercaseLetter)
    }

    private static func strippingSingleFinalPeriod(_ text: String) -> String {
        var result = text
        var currentIndex = result.endIndex

        while currentIndex > result.startIndex {
            let previousIndex = result.index(before: currentIndex)
            if isWhitespace(result[previousIndex]) {
                currentIndex = previousIndex
                continue
            }

            guard result[previousIndex] == "." else {
                return result
            }
            if previousIndex > result.startIndex {
                let beforePeriod = result.index(before: previousIndex)
                guard result[beforePeriod] != "." else {
                    return result
                }
            }
            result.removeSubrange(previousIndex..<currentIndex)
            return result
        }

        return result
    }

    private static func shouldInsertSpace(between left: Character, and right: Character) -> Bool {
        if isWhitespace(left) || isWhitespace(right) {
            return false
        }
        if closingPunctuation.contains(right) || openingPunctuation.contains(left) {
            return false
        }
        if isCJKCharacter(left) && isCJKCharacter(right) {
            return false
        }
        if isWordLike(left) && isWordLike(right) {
            return true
        }
        if isWordLike(right) && punctuationThatTakesFollowingSpace.contains(left) {
            return true
        }
        return false
    }

    private static let openingPunctuation: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘"]
    private static let closingPunctuation: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]", "}", "\"", "'", "”", "’"]
    private static let punctuationThatTakesFollowingSpace: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]", "}", "\"", "'", "”", "’"]
    /// Script_Extensions instead of Script, so shared kana marks such as
    /// `ー`, `ｰ`, `ﾞ` and `ﾟ` (Script=Common) count as CJK. Only the base
    /// scalar is checked: combining marks like U+0323 also carry scx=Han,
    /// and a decomposed Latin `ạ` must not turn into a CJK character.
    private static let cjkScriptCharacterRegex = try? NSRegularExpression(
        pattern: #"[\p{scx=Han}\p{scx=Hiragana}\p{scx=Katakana}\p{scx=Hangul}]"#
    )

    private static func isWordLike(_ character: Character) -> Bool {
        character.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    private static func isCJKCharacter(_ character: Character) -> Bool {
        let text = String(character)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return cjkScriptCharacterRegex?.firstMatch(in: text, options: [.anchored], range: range) != nil
    }

    private static func isWhitespace(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private static func isUppercaseLetter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
    }

    private static func isLowercaseLetter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { CharacterSet.lowercaseLetters.contains($0) }
    }
}

// Upper bound of the "short dictation" window for the aggressive quiet-clip
// policy. Issue #732: dictations of a few seconds were discarded as "no speech"
// even with aggressive transcription enabled, because the aggressive path only
// covered sub-second clips.
private let aggressiveShortDictationMaxDuration: TimeInterval = 8.0

// Peak level below which a clip counts as near-silence even in aggressive mode.
// Matches the sub-second aggressive floor: the microphone boost path can still
// make speech at this level transcribable, but anything quieter is noise.
private let aggressiveQuietClipPeakFloor: Float = 0.003

// A microphone always has some noise floor, so a recording made only of exact
// zeros means the input delivered no signal at all: a muted device, a Bluetooth
// route that never opened, or revoked microphone access. Shorter clips can be
// all zeros while a Bluetooth input warms up, so they only count as no speech.
private let digitalSilenceMinimumDuration: TimeInterval = 1.0

// Issue #2239: a take judged to hold no speech keeps its recovery recording from this
// length on. Shorter takes are mostly a hotkey pressed by accident or a dictation broken
// off at once; their recordings would only clutter Dictation Recovery, and losing a few
// seconds costs no more than saying them again.
let noSpeechRecoveryMinimumDuration: TimeInterval = 5.0

// The levels below decide only for takes without an answer from `DictationSpeechGate`.

// Issue #2239: from this length on a quiet take goes to the engine even below the
// no-speech level. Nobody holds a dictation open this long without speaking, and in that
// time a working input picks up speech, breathing or room sound well above the level. A
// level this low over a long take points to an input that delivered too little, as when
// several minutes of normal speech read below it, not to silence.
private let quietLongTakeTranscriptionMinimumDuration: TimeInterval = 30.0

// Below this the loudest slice of a take of a second or more counts as no speech.
// The level is the RMS of the loudest capture slice before any microphone gain, not a
// sample peak: 0.006 is about -44 dBFS.
private let noSpeechPeakLevel: Float = 0.006

/// Whether a take judged to hold no speech keeps its recording in Dictation Recovery.
/// Exact zeros (digital silence) never do: there is nothing in them to listen to.
func keepsRecoveryRecordingAfterNoSpeech(rawDuration: TimeInterval, isDigitalSilence: Bool) -> Bool {
    !isDigitalSilence && rawDuration >= noSpeechRecoveryMinimumDuration
}

func isDigitalSilence(_ samples: [Float]) -> Bool {
    !samples.contains { $0 != 0 }
}

/// The peak is the loudest buffer RMS so far, which stays exactly zero only for digital silence.
func isRecordingInputSilentSoFar(recordingDuration: TimeInterval, peakLevel: Float) -> Bool {
    recordingDuration >= digitalSilenceMinimumDuration && peakLevel == 0
}

/// `speechVerdict` is the sound classifier's answer for a take of a second or more. Without
/// one, because the classifier failed or did not run, the take is judged by its level.
func classifyShortSpeech(
    rawDuration: TimeInterval,
    peakLevel: Float,
    hasConfirmedText: Bool,
    isDigitalSilence: Bool = false,
    speechVerdict: DictationSpeechGate.Verdict? = nil,
    transcribeShortQuietClipsAggressively: Bool = true
) -> ShortSpeechDecision {
    guard rawDuration >= 0.04 else { return .discardTooShort }
    // Exact zeros cannot contain speech, so any text for them is a hallucination.
    if isDigitalSilence {
        return rawDuration >= digitalSilenceMinimumDuration ? .discardDigitalSilence : .discardNoSpeech
    }
    if hasConfirmedText { return .transcribe }

    if rawDuration < 1.0 {
        // Bias toward transcribing short clips. False negatives here are worse than
        // letting the recognizer return empty text for actual silence.
        if peakLevel < aggressiveQuietClipPeakFloor {
            return transcribeShortQuietClipsAggressively ? .transcribe : .discardNoSpeech
        }
        return .transcribe
    }

    // Issue #2238: a key click is loud enough for the level check, and a quiet voice is not.
    switch speechVerdict {
    case .speech: return .transcribe
    case .noSpeech: return .discardNoSpeech
    case .unavailable, nil: break
    }

    if peakLevel < noSpeechPeakLevel {
        if rawDuration >= quietLongTakeTranscriptionMinimumDuration {
            return .transcribe
        }
        // Aggressive mode extends the short-clip bias past the sub-second window:
        // a quiet peak on a short dictation is more likely quiet speech than
        // silence, and the recognizer returning empty text is a cheaper failure
        // than discarding real speech. Near-silence is still discarded, and takes
        // of 8 to 30 seconds keep the strict threshold.
        if transcribeShortQuietClipsAggressively,
           rawDuration < aggressiveShortDictationMaxDuration,
           peakLevel >= aggressiveQuietClipPeakFloor {
            return .transcribe
        }
        return .discardNoSpeech
    }
    return .transcribe
}

func paddedSamplesForFinalTranscription(_ samples: [Float], rawDuration: TimeInterval) -> [Float] {
    var paddedSamples = samples

    if rawDuration < 0.75 {
        let targetSampleCount = Int(0.75 * AudioRecordingService.targetSampleRate)
        let padCount = max(0, targetSampleCount - samples.count)
        paddedSamples.append(contentsOf: [Float](repeating: 0, count: padCount))
    } else {
        let tailPadCount = Int(0.3 * AudioRecordingService.targetSampleRate)
        paddedSamples.append(contentsOf: [Float](repeating: 0, count: tailPadCount))
    }

    return paddedSamples
}

#if DEBUG
extension DictationViewModel {
    func transcribeFinalAudioForTesting(
        audioSamples: [Float] = [],
        languageSelection: LanguageSelection = LanguageSelection(storedValue: nil, nilBehavior: .auto),
        task: TranscriptionTask = .transcribe,
        primaryEngineId: String? = nil,
        primaryCloudModelOverride: String? = nil
    ) async throws -> (text: String, usedRecoveryFallback: Bool) {
        let output = try await transcribeFinalAudio(
            audioSamples: audioSamples,
            languageSelection: languageSelection,
            task: task,
            primaryEngineId: primaryEngineId,
            primaryCloudModelOverride: primaryCloudModelOverride,
            prompt: nil,
            dictionaryTermHints: [],
            normalizeNumbers: nil
        )
        return (output.result.text, output.usedRecoveryFallback)
    }
}
#endif
