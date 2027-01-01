import Foundation
import Combine
import AppKit
import AVFoundation
import os
import TypeWhisperPluginSDK

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "AudioRecorderViewModel")

/// Speech detection found no speech in the recording, so the engine was not asked.
private struct RecordingHasNoSpeech: Error {}

/// What became of one part of a Recorder transcription that runs in its own task.
@MainActor
private final class RecorderPartOutcome {
    var result: TranscriptionResult?
    var stoppedForDictation = false
}

private final class RecorderTranscriptionSourceProgressCapture: @unchecked Sendable {
    private let maximumProcessedDuration = OSAllocatedUnfairLock(initialState: TimeInterval.zero)

    func record(_ progress: PluginTranscriptionSourceProgress) -> Bool {
        guard progress.processedDuration.isFinite else { return true }
        maximumProcessedDuration.withLock { current in
            current = max(current, progress.processedDuration)
        }
        return true
    }

    var processedDuration: TimeInterval {
        maximumProcessedDuration.withLock { $0 }
    }
}

private func recorderAudioHasAudibleTail(
    samples: [Float],
    startingAt startTime: TimeInterval,
    sampleRate: Double = AudioRecorderService.transcriptionSampleRate
) -> Bool {
    let frameSampleCount = max(1, Int(sampleRate * 0.1))
    let analysisStride = 8
    let requiredActiveFrames = 10
    let speechRMSFloor = 0.004
    let analysisStartOffset = startTime > 0 ? 0.5 : 0
    let startIndex = min(
        samples.count,
        max(0, Int((startTime + analysisStartOffset) * sampleRate))
    )
    guard startIndex < samples.count else { return false }

    var activeFrames = 0
    var frameStart = startIndex
    while frameStart < samples.count {
        guard !Task.isCancelled else { return false }
        let frameEnd = min(samples.count, frameStart + frameSampleCount)
        var squaredSum = 0.0
        var analyzedSamples = 0
        var index = frameStart
        while index < frameEnd {
            let sample = Double(samples[index])
            if sample.isFinite {
                squaredSum += sample * sample
                analyzedSamples += 1
            }
            index += analysisStride
        }

        if analyzedSamples > 0 {
            let rms = sqrt(squaredSum / Double(analyzedSamples))
            if rms >= speechRMSFloor {
                activeFrames += 1
                if activeFrames >= requiredActiveFrames {
                    return true
                }
            }
        }
        frameStart = frameEnd
    }

    return false
}

// File-system scans run away from the main actor. The caller validates a generation
// afterwards, discarding reads that overlapped a transcript save or deletion.
private func readRecorderTranscriptCompletions(
    from directory: URL, since: Date?
) throws -> [RecorderTranscriptReadyPayload] {
    let files: [URL]
    do {
        files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
        return []
    }
    return try files.filter { $0.lastPathComponent.hasSuffix(".transcript-ready.json") }
        .compactMap { receiptURL -> RecorderTranscriptReadyPayload? in
            try readRecorderTranscriptCompletion(receiptURL: receiptURL) { saved in
                since.map { saved.completedAt < $0 } ?? false
            }
        }
        .sorted(by: recorderCompletionPrecedes)
}

/// The completion a receipt holds, with the paths of the files beside it now. Nil when
/// `skips` rejects it or the recording or its transcript is gone.
private func readRecorderTranscriptCompletion(
    receiptURL: URL,
    skipping skips: (RecorderTranscriptReadyPayload) -> Bool = { _ in false }
) throws -> RecorderTranscriptReadyPayload? {
    let saved = try JSONDecoder().decode(
        RecorderTranscriptReadyPayload.self, from: Data(contentsOf: receiptURL)
    )
    if skips(saved) { return nil }
    // Derive current paths from the receipt rather than retaining obsolete absolute paths
    // when a user moves the recordings folder together with its sidecars.
    let audioURL = receiptURL.deletingPathExtension().deletingPathExtension().resolvingSymlinksInPath()
    let txtURL = audioURL.deletingPathExtension().appendingPathExtension("txt")
    guard try isRegularRecorderAutomationFile(audioURL), try isRegularRecorderAutomationFile(txtURL) else { return nil }
    let markdownURL = audioURL.deletingPathExtension().appendingPathExtension("transcript.md")
    let hasMarkdown = try saved.markdownFilePath != nil && isRegularRecorderAutomationFile(markdownURL)
    return RecorderTranscriptReadyPayload(
        recordingID: saved.recordingID,
        completionID: saved.completionID,
        completedAt: saved.completedAt,
        text: saved.text,
        audioFilePath: audioURL.path,
        transcriptFilePath: txtURL.path,
        markdownFilePath: hasMarkdown ? markdownURL.path : nil,
        recordedAt: saved.recordedAt,
        durationSeconds: saved.durationSeconds,
        calendarEvent: saved.calendarEvent
    )
}

private func recorderCompletionPrecedes(_ lhs: RecorderTranscriptReadyPayload, _ rhs: RecorderTranscriptReadyPayload) -> Bool {
    if lhs.completedAt == rhs.completedAt { return lhs.completionID.uuidString < rhs.completionID.uuidString }
    return lhs.completedAt < rhs.completedAt
}

private func isRegularRecorderAutomationFile(_ url: URL) throws -> Bool {
    do {
        return try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
        return false
    }
}

/// One recording of the Recorder, from its start. Its transcript keeps the ID as
/// the recording's `recording_id`.
struct RecorderSession: Equatable, Sendable {
    let id: UUID
    /// When the first source began capturing: second 0 of the recording.
    let startedAt: Date
    /// When capturing other apps' sound began. The file places that sound from
    /// second 0 too, so its times count from here.
    var systemAudioStartedAt: Date?
    let capturesMicrophone: Bool
    let capturesSystemAudio: Bool
}

enum RecorderSessionChange: Equatable, Sendable {
    case started(RecorderSession)
    case stopped(RecorderSession, duration: TimeInterval)
}

@MainActor
final class AudioRecorderViewModel: ObservableObject {
    typealias AudioSamplesLoader = @MainActor (URL) async throws -> [Float]
    /// Reads a finalized recording's length in seconds from its header, without decoding it.
    typealias RecordingDurationReader = @Sendable (URL) async throws -> TimeInterval
    typealias RecordingsLoader = @Sendable (
        URL,
        [String: RecordingTranscriptionFailure]
    ) -> [RecordingItem]
    typealias RecorderCompletionsLoader = @Sendable (URL, Date?) throws -> [RecorderTranscriptReadyPayload]
    /// Moves a recording file to the Trash and returns where it ended up there.
    typealias RecordingFileTrasher = @MainActor (URL) throws -> URL?

    nonisolated(unsafe) static var _shared: AudioRecorderViewModel?
    static var shared: AudioRecorderViewModel {
        guard let instance = _shared else {
            fatalError("AudioRecorderViewModel not initialized")
        }
        return instance
    }

    enum RecorderState: Equatable {
        case idle, recording, finalizing
    }

    enum RecorderAPISessionStatus: String {
        case recording, finalizing, completed, failed
    }

    struct RecorderAPISessionSnapshot {
        let id: UUID
        let status: RecorderAPISessionStatus
        let text: String?
        let outputFile: String?
        let error: String?
    }

    enum RecorderAPIError: LocalizedError {
        case noSourceEnabled
        case alreadyRecording
        case finalizing
        case retranscribing
        case notRecording
        case calendarRecordingHandleMismatch

        var errorDescription: String? {
            switch self {
            case .noSourceEnabled:
                String(localized: "At least one audio source must be enabled.")
            case .alreadyRecording:
                String(localized: "Already recording")
            case .finalizing:
                String(localized: "Recorder is finalizing")
            case .retranscribing:
                String(localized: "Recorder is transcribing an existing recording")
            case .notRecording:
                String(localized: "Not recording")
            case .calendarRecordingHandleMismatch:
                String(localized: "The calendar-started recording is no longer active.")
            }
        }
    }

    private struct FinalTranscriptionRequest {
        let outputURL: URL
        var buffer: [Float]
        let languageSelection: LanguageSelection
        let task: TranscriptionTask
        /// The language to translate into, for engines with a choice of target.
        var translationTarget: String? = nil
        let providerId: String?
        let modelOverrideId: String?
        let prompt: String?
        let dictionaryTermHints: [PluginDictionaryTermHint]
        let liveSessionResult: TranscriptionResult?
        /// The live session lost audio or could not finalize, so its preview is not
        /// a usable transcript.
        let liveSessionFailed: Bool
        let calendarEvent: CalendarMeetingTranscriptMetadata?
        /// When the microphone carried the user's own speech, for speaker detection.
        var ownSpeech: [ClosedRange<TimeInterval>] = []
        /// When the system audio carried the others' speech, with `ownSpeech`.
        var othersSpeech: [ClosedRange<TimeInterval>] = []
        /// The live preview when the recording stopped.
        var livePreviewText = ""
        /// Whether a speaker record follows, decided when the request is made.
        var detectsSpeakers = false
        /// The captured audio's length in samples. A queued job holds no audio while it
        /// waits, so a live session's job is measured by this.
        var capturedSampleCount = 0
        /// The ID the recording got when it started. Its transcript keeps it unless the
        /// file already has one.
        var recordingID: UUID?
    }

    /// Where a queued job finds the recording's audio when it runs. A waiting job
    /// holds no audio unless its finalized file failed the check at stop.
    private enum FinalTranscriptionAudio {
        /// The live session's result is the transcript, and no speaker record needs audio.
        case notNeeded
        /// The finalized file was complete at stop; the job reads it when it runs.
        case finalizedFile
        /// The finalized file failed the check, so the job keeps the captured audio in
        /// case the file cannot be read.
        case capturedAudio([Float])
    }

    /// A stopped recording's final transcription. The queue runs one at a time, in
    /// the order the recordings stopped, while the Recorder records the next one.
    /// The job owns its request, so a newer recording cannot change it.
    private struct FinalTranscriptionJob {
        let id = UUID()
        let request: FinalTranscriptionRequest
        let audio: FinalTranscriptionAudio
        let apiSessionID: UUID?
        /// The preview belongs to this recording until the next one starts.
        let recordingGeneration: Int
        let recordingDuration: TimeInterval
        let livePreviewEnabled: Bool

        /// A live session's result is the transcript already; other jobs run the engine.
        func usesEngine(_ providerId: String) -> Bool {
            request.liveSessionResult == nil && request.providerId == providerId
        }
    }

    /// A stopped recording whose transcript is not saved yet.
    struct PendingTranscription: Identifiable, Equatable, Sendable {
        enum Status: Equatable, Sendable {
            case transcribing, waiting
            /// The audio is on its way from iCloud Drive.
            case downloading
        }

        let id: UUID
        /// With symbolic links resolved, to find the recording in the list.
        let url: URL
        let status: Status
        var fileName: String { url.lastPathComponent }
    }

    struct RecordingTranscriptionFailure: Codable, Equatable, Sendable {
        enum Phase: String, Codable, Equatable, Sendable {
            case preparingFinalAudio
            case finalTranscription
            case emptyResult
            case savingTranscript

            var displayName: String {
                switch self {
                case .preparingFinalAudio:
                    String(localized: "recorder.failurePhase.preparingFinalAudio")
                case .finalTranscription:
                    String(localized: "recorder.failurePhase.finalTranscription")
                case .emptyResult:
                    String(localized: "recorder.failurePhase.emptyResult")
                case .savingTranscript:
                    String(localized: "recorder.failurePhase.savingTranscript")
                }
            }
        }

        let phase: Phase
        let providerError: String
        let engineName: String?
        let modelName: String?
        let failedAt: Date
    }

    private enum FinalTranscriptionOutcome {
        case skipped
        case transcriptSaved(recordingID: UUID)
        case failed(RecordingTranscriptionFailure)

        var failure: RecordingTranscriptionFailure? {
            if case .failed(let failure) = self {
                return failure
            }
            return nil
        }
    }

    struct RecordingItem: Identifiable, Sendable {
        let id = UUID()
        let url: URL
        let date: Date
        /// When the recording began. The Recorder writes its file once the
        /// recording stops, so `date`, the file's creation, can be its end.
        let startedAt: Date
        let duration: TimeInterval
        let fileSize: Int64
        let transcript: String?
        let transcriptionFailure: RecordingTranscriptionFailure?
        let calendarEvent: CalendarMeetingTranscriptMetadata?
        /// The audio is in iCloud Drive and not on this Mac. `duration` is then
        /// the one saved with the transcript, or 0 when there is none.
        let isAudioInCloud: Bool
        var fileName: String { url.lastPathComponent }
        /// False for audio in iCloud Drive whose length nothing on this Mac records.
        var isDurationKnown: Bool { !isAudioInCloud || duration > 0 }

        init(
            url: URL,
            date: Date,
            duration: TimeInterval,
            fileSize: Int64,
            transcript: String?,
            transcriptionFailure: RecordingTranscriptionFailure?,
            calendarEvent: CalendarMeetingTranscriptMetadata? = nil,
            startedAt: Date? = nil,
            isAudioInCloud: Bool = false
        ) {
            self.url = url
            self.date = date
            self.startedAt = startedAt ?? date
            self.duration = duration
            self.fileSize = fileSize
            self.transcript = transcript
            self.transcriptionFailure = transcriptionFailure
            self.calendarEvent = calendarEvent
            self.isAudioInCloud = isAudioInCloud
        }
    }

    @Published var state: RecorderState = .idle {
        didSet {
            if state != .recording { isMeetingRecording = false }
        }
    }
    let recordingNotices: MeetingRecordingNotices
    /// The recording being made, for modules; nil while the Recorder records nothing.
    private(set) var currentSession: RecorderSession?
    /// Each recording when it starts and when it stops.
    let sessionChanges = PassthroughSubject<RecorderSessionChange, Never>()
    /// IDs of finished recordings whose ID file could not be written, by audio
    /// path. Kept in the preferences, so a transcript made later, also after a
    /// relaunch, still gives the recording that ID.
    private var unsavedRecordingIDs: [String: UUID] {
        get {
            (defaults.dictionary(forKey: UserDefaultsKeys.recorderUnsavedRecordingIDs) as? [String: String] ?? [:])
                .compactMapValues(UUID.init(uuidString:))
        }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: UserDefaultsKeys.recorderUnsavedRecordingIDs)
            } else {
                defaults.set(newValue.mapValues(\.uuidString), forKey: UserDefaultsKeys.recorderUnsavedRecordingIDs)
            }
        }
    }
    /// True while Meeting Automation records; set before the state changes so a
    /// hidden meeting recording never flashes the indicator.
    private var isMeetingRecording = false {
        didSet { updateIndicatorHidden() }
    }
    /// Whether the indicator shows meeting recordings; Meeting Automation sets it (#1079).
    var showsMeetingIndicator = true {
        didSet { updateIndicatorHidden() }
    }
    /// True while a meeting is recorded without anything on screen.
    @Published private(set) var isIndicatorHidden = false
    /// The Recorder state the indicator shows: idle while the recording is hidden.
    var indicatorState: RecorderState { isIndicatorHidden ? .idle : state }
    /// The duration the Recorder and the indicator show. It is published only when its
    /// whole seconds change or half a second has passed; `exactDuration` follows every
    /// 10 Hz tick of the recorder for events and the stopped recording.
    @Published var duration: TimeInterval = 0
    private var exactDuration: TimeInterval = 0
    /// Microphone and system level. The view model does not publish them: the Recorder's
    /// level meters observe `inputLevels` and the indicator `indicatorLevelMeter`, so about
    /// 60 level updates per second do not re-render every view of the Recorder.
    let inputLevels = RecorderInputLevels()
    var micLevel: Float {
        get { inputLevels.mic }
        set {
            inputLevels.update(mic: newValue, system: inputLevels.system)
            indicatorLevelMeter.update(max(inputLevels.mic, inputLevels.system))
        }
    }
    var systemLevel: Float {
        get { inputLevels.system }
        set {
            inputLevels.update(mic: inputLevels.mic, system: newValue)
            indicatorLevelMeter.update(max(inputLevels.mic, inputLevels.system))
        }
    }
    /// The larger of both levels, for the indicator.
    let indicatorLevelMeter = IndicatorLevelMeter()
    @Published var micEnabled: Bool {
        didSet { defaults.set(micEnabled, forKey: UserDefaultsKeys.recorderMicEnabled) }
    }
    @Published var systemAudioEnabled: Bool {
        didSet { defaults.set(systemAudioEnabled, forKey: UserDefaultsKeys.recorderSystemAudioEnabled) }
    }
    @Published var outputFormat: AudioRecorderService.OutputFormat {
        didSet { defaults.set(outputFormat.rawValue, forKey: UserDefaultsKeys.recorderOutputFormat) }
    }
    @Published var micDuckingMode: AudioRecorderService.MicDuckingMode {
        didSet {
            defaults.set(micDuckingMode.rawValue, forKey: UserDefaultsKeys.recorderMicDuckingMode)
            recorderService.micDuckingMode = micDuckingMode
        }
    }
    /// Saves each transcribed recording to History and detects its speakers (Premium).
    @Published var detectSpeakers: Bool {
        didSet { defaults.set(detectSpeakers, forKey: UserDefaultsKeys.recorderDetectSpeakers) }
    }
    var speakerRecordIntake: SpeakerRecordIntake?
    /// Saves the transcript of a recording that gets no speaker record to History.
    var recorderTranscriptIntake: (@MainActor (RecorderTranscript) -> Void)?
    /// Adds History records for recordings transcribed before the Recorder saved to History.
    var recorderTranscriptImport: (@MainActor ([RecorderTranscript]) -> Void)?
    private var isImportingEarlierTranscripts = false
    /// Adds the speakers History holds for a recording to its completion; with
    /// `true`, after a detection run for it has finished.
    var addingRecorderSpeakers: (@MainActor (RecorderTranscriptReadyPayload, Bool) async -> RecorderTranscriptReadyPayload)?

    @Published var trackMode: AudioRecorderService.TrackMode {
        didSet {
            defaults.set(trackMode.rawValue, forKey: UserDefaultsKeys.recorderTrackMode)
            recorderService.trackMode = trackMode
        }
    }
    @Published var transcriptionEnabled: Bool {
        didSet { defaults.set(transcriptionEnabled, forKey: UserDefaultsKeys.recorderTranscriptionEnabled) }
    }
    @Published var livePreviewEnabled: Bool {
        didSet { defaults.set(livePreviewEnabled, forKey: UserDefaultsKeys.recorderLivePreviewEnabled) }
    }
    @Published var selectedEngine: String? {
        didSet {
            defaults.set(selectedEngine, forKey: UserDefaultsKeys.recorderTranscriptionEngine)
            guard isInitialized, oldValue != selectedEngine else { return }
            selectedModel = nil
            normalizeLanguageSelectionForResolvedEngine()
        }
    }
    @Published var selectedModel: String? {
        didSet {
            defaults.set(selectedModel, forKey: UserDefaultsKeys.recorderTranscriptionModel)
            guard isInitialized, oldValue != selectedModel else { return }
            normalizeLanguageSelectionForResolvedEngine()
        }
    }
    @Published var languageSelection: LanguageSelection = .auto {
        didSet {
            defaults.set(
                languageSelection.storedValue(nilBehavior: .auto),
                forKey: UserDefaultsKeys.recorderTranscriptionLanguage
            )
        }
    }
    @Published var selectedTask: TranscriptionTask = .transcribe
    /// The language to translate into, for engines with a choice of target.
    @Published var translationTarget: String = "en" {
        didSet { defaults.set(translationTarget, forKey: UserDefaultsKeys.recorderTranslationTarget) }
    }
    @Published var recordings: [RecordingItem] = []
    @Published var errorMessage: String?
    @Published var systemAudioWarningMessage: String?
    /// Says where the microphone track stopped updating and whether it was restarted.
    @Published var microphoneWarningMessage: String?
    @Published var partialText: String = ""
    /// The live preview runs, or a stopped recording's transcript is not saved yet.
    @Published var isTranscribing: Bool = false
    @Published private(set) var retranscribingRecordingURL: URL?
    /// Recordings to transcribe whose audio iCloud Drive kept only in the cloud, by
    /// path: the audio downloads, or waits until the Recorder is free. They hold
    /// neither the Recorder nor an engine, as a download can take minutes or hang.
    @Published private(set) var cloudTranscriptions: [String: PendingTranscription.Status] = [:]
    private var cloudTranscriptionTasks: [String: Task<Void, Never>] = [:]
    /// Stopped recordings waiting for their transcripts, in the order they run.
    @Published private(set) var pendingTranscriptions: [PendingTranscription] = []
    /// The recording's live preview waits for a queued transcript on its engine.
    @Published private(set) var isLivePreviewWaiting = false

    var activeEngineName: String? { resolvedEngine?.providerDisplayName }
    var activeModelName: String? {
        modelManager.resolvedModelDisplayName(
            engineOverrideId: availableSelectedEngine,
            cloudModelOverride: effectiveModelId
        )
    }
    var isModelReady: Bool {
        guard let engine = resolvedEngine else { return false }
        guard modelManager.canUseForTranscription(engine) else { return false }
        return engine.isConfigured
    }
    var supportsTranslation: Bool { resolvedEngine?.supportsTranslation(forModel: effectiveModelId) ?? false }
    var translationTargets: [String] { resolvedEngine?.translationTargetLanguages(forModel: effectiveModelId) ?? [] }
    /// The Recorder's own engine while its plugin is loaded. A plugin that is
    /// gone for now, as during an update, keeps the choice saved; recordings
    /// use the default engine until it is back.
    var availableSelectedEngine: String? {
        guard let selectedEngine,
              PluginManager.shared?.transcriptionEngine(for: selectedEngine) != nil else { return nil }
        return selectedEngine
    }
    /// The model choice, unless it belongs to an engine that is gone for now.
    var availableSelectedModel: String? {
        isSelectedEngineMissing ? nil : selectedModel
    }
    private var isSelectedEngineMissing: Bool {
        selectedEngine != nil && availableSelectedEngine == nil
    }
    /// The engine picker's selection; it shows the default engine while the
    /// chosen one is gone.
    var engineChoice: String? {
        get { availableSelectedEngine }
        set { selectedEngine = newValue }
    }
    var modelChoice: String? {
        get { availableSelectedModel }
        set {
            // The picker shows the default engine in place of a missing one,
            // so a model chosen there is for the default engine.
            if isSelectedEngineMissing { selectedEngine = nil }
            selectedModel = newValue
        }
    }

    /// The engine and model a recording started with. The Recorder's own engine
    /// can come back during a recording that started on the default engine,
    /// whose live preview already ran; the final pass stays on that engine.
    private struct RecordingEngine {
        let providerId: String?
        let modelId: String?
    }
    private var recordingEngine: RecordingEngine?
    private var currentRecordingEngine: RecordingEngine {
        RecordingEngine(providerId: effectiveProviderId, modelId: availableSelectedModel)
    }
    private func isLoaded(_ engine: RecordingEngine) -> Bool {
        engine.providerId.flatMap { PluginManager.shared?.transcriptionEngine(for: $0) } != nil
    }
    /// An update during the recording can drop the model it started with.
    private static func validated(_ engine: RecordingEngine) -> RecordingEngine {
        guard let modelId = engine.modelId, let providerId = engine.providerId,
              let plugin = PluginManager.shared?.transcriptionEngine(for: providerId) else { return engine }
        let modelIds = Set((plugin.modelCatalog + plugin.transcriptionModels).map(\.id))
        guard !modelIds.isEmpty, !modelIds.contains(modelId) else { return engine }
        return RecordingEngine(providerId: providerId, modelId: nil)
    }

    var effectiveProviderId: String? {
        // An enforced pair replaces the chosen engine, as it does when the recording is transcribed.
        modelManager.effectiveEngineId(availableSelectedEngine)
    }
    var effectiveModelId: String? {
        modelManager.resolvedModelId(
            engineOverrideId: availableSelectedEngine,
            cloudModelOverride: availableSelectedModel
        )
    }
    var resolvedEngine: TranscriptionEnginePlugin? {
        guard let providerId = effectiveProviderId else { return nil }
        guard let pluginManager = PluginManager.shared else { return nil }
        return pluginManager.transcriptionEngine(for: providerId)
    }
    var selectedEngineSupportedLanguages: [String] {
        resolvedEngine?.supportedLanguages(forModel: availableSelectedModel).sorted() ?? []
    }
    var selectedLanguage: String? { languageSelection.requestedLanguage }
    @Published private(set) var isHistoryRetranscribing = false
    var canToggleRecording: Bool {
        !isHistoryRetranscribing && retranscribingRecordingURL == nil && Self.canToggleRecording(
            state: state,
            micEnabled: micEnabled,
            systemAudioEnabled: systemAudioEnabled
        )
    }

    private let recorderService: AudioRecorderService
    private let audioDeviceService: AudioDeviceService
    private let modelManager: ModelManagerService
    private let dictionaryService: DictionaryService
    private let audioSamplesLoader: AudioSamplesLoader
    private let fileDownloader: UbiquitousFileDownloader
    private let recordingDurationReader: RecordingDurationReader
    private let speechRegionDetector: any SpeechRegionDetecting
    private let recordingsLoader: RecordingsLoader
    private let recorderCompletionsLoader: RecorderCompletionsLoader
    private let recordingFileTrasher: RecordingFileTrasher
    private let defaults: UserDefaults
    private let streamingHandler: StreamingHandler
    private let livePreviewStartObserver: (() -> Void)?
    private let accessibilityAnnouncementService: AccessibilityAnnouncementService?
    private let microphoneIncidentNotifier: RecorderMicrophoneIncidentNotifying
    /// The incident of this recording that was notified last, and whether it had been restarted
    /// or the recording had ended by then.
    private var notifiedMicrophoneIncident: (number: Int, settled: Bool)?
    private var cancellables = Set<AnyCancellable>()
    private var currentOutputURL: URL?
    private var activeCalendarMeetingHandle: CalendarMeetingRecordingHandle?
    private var activeCalendarMeetingTranscriptMetadata: CalendarMeetingTranscriptMetadata?
    private var activeRecorderAPISessionID: UUID?
    private var recorderAPISessions: [UUID: RecorderAPISessionSnapshot] = [:]
    private var finalTranscriptionJobs: [FinalTranscriptionJob] = []
    private var finalTranscriptionTask: Task<Void, Never>?
    /// Advances with every recording, so a transcript finished later leaves the
    /// preview of a newer recording alone.
    private var recordingGeneration = 0
    /// The recording whose live preview waits for a queued transcription on its engine.
    private var deferredLivePreviewGeneration: Int? {
        didSet {
            let waiting = deferredLivePreviewGeneration != nil
            if isLivePreviewWaiting != waiting {
                isLivePreviewWaiting = waiting
            }
        }
    }
    private var isLivePreviewStreaming = false {
        didSet { publishTranscriptionActivity() }
    }
    private var transientTranscriptionFailures: [String: RecordingTranscriptionFailure] = [:]
    private var recordingsLoadTask: Task<Void, Never>?
    private var recordingsLoadGeneration = 0
    private var hasRequestedInitialRecordingsLoad = false
    private var isInitialized = false

    init(
        recorderService: AudioRecorderService,
        modelManager: ModelManagerService,
        dictionaryService: DictionaryService,
        audioFileService: AudioFileService = AudioFileService(),
        audioDeviceService: AudioDeviceService = AudioDeviceService(initialInputDevices: [], monitorDeviceChanges: false),
        defaults: UserDefaults = .standard,
        audioSamplesLoader: AudioSamplesLoader? = nil,
        fileDownloader: UbiquitousFileDownloader = .live,
        recordingDurationReader: RecordingDurationReader? = nil,
        speechRegionDetector: (any SpeechRegionDetecting)? = nil,
        recordingsLoader: RecordingsLoader? = nil,
        recorderCompletionsLoader: RecorderCompletionsLoader? = nil,
        recordingFileTrasher: RecordingFileTrasher? = nil,
        livePreviewStartObserver: (() -> Void)? = nil,
        accessibilityAnnouncementService: AccessibilityAnnouncementService? = nil,
        microphoneIncidentNotifier: RecorderMicrophoneIncidentNotifying? = nil
    ) {
        self.recorderService = recorderService
        recordingNotices = MeetingRecordingNotices(defaults: defaults)
        self.microphoneIncidentNotifier = microphoneIncidentNotifier ?? RecorderMicrophoneIncidentNotifier()
        self.audioDeviceService = audioDeviceService
        self.modelManager = modelManager
        self.dictionaryService = dictionaryService
        self.audioSamplesLoader = audioSamplesLoader ?? { [audioFileService] url in
            try await audioFileService.loadAudioSamples(from: url)
        }
        self.fileDownloader = fileDownloader
        self.recordingDurationReader = recordingDurationReader ?? { url in
            try await AudioRecorderViewModel.readRecordingDuration(url)
        }
        self.speechRegionDetector = speechRegionDetector ?? SoundAnalysisSpeechRegionDetector()
        self.recordingsLoader = recordingsLoader ?? { directory, transientFailures in
            Self.readRecordings(from: directory, transientFailures: transientFailures, downloader: fileDownloader)
        }
        self.recorderCompletionsLoader = recorderCompletionsLoader ?? readRecorderTranscriptCompletions
        self.recordingFileTrasher = recordingFileTrasher ?? { url in
            var trashedURL: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &trashedURL)
            return trashedURL as URL?
        }
        self.defaults = defaults
        self.livePreviewStartObserver = livePreviewStartObserver
        self.accessibilityAnnouncementService = accessibilityAnnouncementService
        self.streamingHandler = StreamingHandler(
            modelManager: modelManager,
            bufferProvider: { [weak recorderService] in
                recorderService?.getCurrentBuffer() ?? []
            },
            recentBufferProvider: { [weak recorderService] maxDuration in
                recorderService?.getRecentBuffer(maxDuration: maxDuration) ?? []
            },
            bufferDeltaProvider: { [weak recorderService] offset in
                recorderService?.getBufferDelta(since: offset) ?? ([], offset)
            },
            bufferedDurationProvider: { [weak recorderService] in
                recorderService?.totalBufferDuration ?? 0
            }
        )

        // Load saved preferences with defaults
        if defaults.object(forKey: UserDefaultsKeys.recorderMicEnabled) == nil {
            self.micEnabled = true
        } else {
            self.micEnabled = defaults.bool(forKey: UserDefaultsKeys.recorderMicEnabled)
        }
        self.systemAudioEnabled = defaults.bool(forKey: UserDefaultsKeys.recorderSystemAudioEnabled)
        self.detectSpeakers = defaults.bool(forKey: UserDefaultsKeys.recorderDetectSpeakers)

        if let formatString = defaults.string(forKey: UserDefaultsKeys.recorderOutputFormat),
           let format = AudioRecorderService.OutputFormat(rawValue: formatString) {
            self.outputFormat = format
        } else {
            self.outputFormat = .wav
        }

        if let modeString = defaults.string(forKey: UserDefaultsKeys.recorderMicDuckingMode),
           let mode = AudioRecorderService.MicDuckingMode(rawValue: modeString) {
            self.micDuckingMode = mode
        } else {
            self.micDuckingMode = .aggressive
        }

        if let modeString = defaults.string(forKey: UserDefaultsKeys.recorderTrackMode),
           let mode = AudioRecorderService.TrackMode(rawValue: modeString) {
            self.trackMode = mode
        } else {
            self.trackMode = .mixed
        }

        if defaults.object(forKey: UserDefaultsKeys.recorderTranscriptionEnabled) == nil {
            self.transcriptionEnabled = true
        } else {
            self.transcriptionEnabled = defaults.bool(forKey: UserDefaultsKeys.recorderTranscriptionEnabled)
        }
        if defaults.object(forKey: UserDefaultsKeys.recorderLivePreviewEnabled) == nil {
            self.livePreviewEnabled = false
        } else {
            self.livePreviewEnabled = defaults.bool(forKey: UserDefaultsKeys.recorderLivePreviewEnabled)
        }
        self.selectedEngine = defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionEngine)
        self.selectedModel = defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionModel)
        self.languageSelection = LanguageSelection(
            storedValue: defaults.string(forKey: UserDefaultsKeys.recorderTranscriptionLanguage),
            nilBehavior: .auto
        )
        self.translationTarget = defaults.string(forKey: UserDefaultsKeys.recorderTranslationTarget) ?? "en"

        recorderService.micDuckingMode = micDuckingMode
        recorderService.trackMode = trackMode

        setupBindings()
        if !defaults.bool(forKey: UserDefaultsKeys.devPrivacyQuietMode) {
            loadRecordingsIfNeeded()
        }

        streamingHandler.onPartialTextUpdate = { [weak self] text in
            guard let self else { return }
            // An update delivered after its preview stopped belongs to a stopped
            // recording; the next one can already be running.
            guard self.isLivePreviewStreaming else { return }
            self.partialText = text
            EventBus.shared.emit(.partialTranscriptionUpdate(PartialTranscriptionPayload(
                text: text,
                elapsedSeconds: self.exactDuration
            )))
        }
        streamingHandler.onStreamingStateChange = { [weak self] streaming in
            self?.isLivePreviewStreaming = streaming
        }

        isInitialized = true
        reconcileSelectionWithAvailablePlugins()
    }

    /// The Recorder shows whole seconds and the indicator's waveform checks whether half
    /// a second has passed, so other duration ticks change nothing on screen.
    nonisolated static func durationChangesDisplay(from shown: TimeInterval, to exact: TimeInterval) -> Bool {
        Int(shown) != Int(exact) || (shown < 0.5) != (exact < 0.5)
    }

    private func setupBindings() {
        HistoryRetranscriptionActivity.recordIDPublisher
            .map { $0 != nil }
            .removeDuplicates()
            .sink { [weak self] in self?.isHistoryRetranscribing = $0 }
            .store(in: &cancellables)

        recorderService.$duration
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                guard let self else { return }
                self.exactDuration = value
                if Self.durationChangesDisplay(from: self.duration, to: value) {
                    self.duration = value
                }
            }
            .store(in: &cancellables)

        recorderService.$micLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.micLevel = value }
            .store(in: &cancellables)

        recorderService.$systemLevel
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.systemLevel = value }
            .store(in: &cancellables)

        recorderService.$systemAudioWarningMessage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in self?.systemAudioWarningMessage = value }
            .store(in: &cancellables)

        recorderService.$microphoneIncident
            .receive(on: DispatchQueue.main)
            .sink { [weak self] incident in self?.showMicrophoneIncident(incident) }
            .store(in: &cancellables)

        // Recorder errors and warnings appear on the Recorder page, which VoiceOver
        // users rarely have in front of them while a recording runs. Duplicates are
        // removed before nil is dropped, so a message that was cleared in between
        // (a new recording resets it) is announced again.
        $errorMessage
            .removeDuplicates()
            .compactMap { $0 }
            .sink { [weak self] message in
                self?.accessibilityAnnouncementService?.announceError(message)
            }
            .store(in: &cancellables)

        $systemAudioWarningMessage
            .removeDuplicates()
            .compactMap { $0 }
            .sink { [weak self] message in
                self?.accessibilityAnnouncementService?.announceWarning(message, isUrgent: true)
            }
            .store(in: &cancellables)

        $microphoneWarningMessage
            .removeDuplicates()
            .compactMap { $0 }
            .sink { [weak self] message in
                self?.accessibilityAnnouncementService?.announceWarning(message, isUrgent: true)
            }
            .store(in: &cancellables)

        modelManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    self?.reconcileSelectionWithAvailablePlugins()
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
    }

    /// Shows where the microphone track stopped updating. The notification comes once the
    /// restart worked or failed, and again when a failed restart works later or the recording
    /// ends first.
    func showMicrophoneIncident(_ incident: RecorderMicrophoneIncident?) {
        // A new recording clears the warning itself.
        guard let incident else { return }
        microphoneWarningMessage = incident.warningMessage

        let settled = incident.resumedAt != nil || incident.recordingEnded
        guard settled || incident.failedRestarts > 0 else { return }
        if let notified = notifiedMicrophoneIncident,
           notified.number == incident.number,
           notified.settled || !settled {
            return
        }
        notifiedMicrophoneIncident = (incident.number, settled)
        microphoneIncidentNotifier.notify(incident)
    }

    func observePluginManager() {
        guard let pluginManager = PluginManager.shared else { return }
        pluginManager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.reconcileSelectionWithAvailablePlugins()
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        pluginManager.uninstalledTranscriptionEngines
            .sink { [weak self] providerIds in self?.forgetUninstalledEngines(providerIds) }
            .store(in: &cancellables)
    }

    /// An uninstalled engine's choice goes; one that is only gone for now stays.
    private func forgetUninstalledEngines(_ providerIds: Set<String>) {
        guard let selectedEngine, providerIds.contains(selectedEngine) else { return }
        self.selectedEngine = nil
        selectedModel = nil
    }

    func canUseForTranscription(_ engine: TranscriptionEnginePlugin) -> Bool {
        modelManager.canUseForTranscription(engine)
    }

    func reconcileSelectionWithAvailablePlugins() {
        guard PluginManager.shared != nil else { return }
        clearUnavailableSelectedModelForResolvedEngine()
        normalizeLanguageSelectionForResolvedEngine()
    }

    private func clearUnavailableSelectedModelForResolvedEngine() {
        guard let selectedModel, !isSelectedEngineMissing else { return }
        guard let engine = resolvedEngine else {
            self.selectedModel = nil
            return
        }

        let modelIds = Set((engine.modelCatalog + engine.transcriptionModels).map(\.id))
        // An engine that lists no models yet says nothing about this one.
        if !modelIds.isEmpty, !modelIds.contains(selectedModel) {
            self.selectedModel = nil
        }
    }

    private func normalizeLanguageSelectionForResolvedEngine() {
        // The language stays for the chosen engine while it is gone.
        guard !isSelectedEngineMissing, let engine = resolvedEngine else { return }
        let normalized = languageSelection.normalizedForSupportedLanguages(
            engine.supportedLanguages(forModel: selectedModel)
        )
        if normalized != languageSelection {
            languageSelection = normalized
        }
    }

    nonisolated static func canToggleRecording(
        state: RecorderState,
        micEnabled: Bool,
        systemAudioEnabled: Bool
    ) -> Bool {
        switch state {
        case .idle:
            micEnabled || systemAudioEnabled
        case .recording:
            true
        case .finalizing:
            false
        }
    }

    func toggleRecording() {
        guard canToggleRecording else { return }

        switch state {
        case .idle:
            // System audio is what other people say in a call.
            guard systemAudioEnabled else {
                startRecording()
                return
            }
            recordingNotices.request(.record) { [weak self] in
                guard let self, self.state == .idle, self.canToggleRecording else { return }
                self.startRecording()
            }
        case .recording:
            stopRecording()
        case .finalizing:
            break
        }
    }

    func startRecording() {
        WhatsNewCoordinator.shared?.suppressForCurrentLaunch()
        Task {
            do {
                _ = try await beginRecording(
                    micEnabled: micEnabled,
                    systemAudioEnabled: systemAudioEnabled,
                    apiSessionID: nil,
                    preferredBaseName: nil,
                    transcriptMetadata: nil
                )
            } catch {
                showRecordingStartError(error)
            }
        }
    }

    func showRecordingStartError(_ error: Error) {
        errorMessage = error.localizedDescription
    }

    func stopRecording() {
        stopRecording(apiSessionID: activeRecorderAPISessionID)
    }

    @discardableResult
    private func beginRecording(
        micEnabled requestedMicEnabled: Bool,
        systemAudioEnabled requestedSystemAudioEnabled: Bool,
        apiSessionID: UUID?,
        preferredBaseName: String?,
        transcriptMetadata: CalendarMeetingTranscriptMetadata?
    ) async throws -> URL {
        WhatsNewCoordinator.shared?.suppressForCurrentLaunch()
        guard retranscribingRecordingURL == nil, HistoryRetranscriptionActivity.recordID == nil else {
            throw RecorderAPIError.retranscribing
        }

        switch state {
        case .idle:
            break
        case .recording:
            throw RecorderAPIError.alreadyRecording
        case .finalizing:
            throw RecorderAPIError.finalizing
        }

        guard requestedMicEnabled || requestedSystemAudioEnabled else {
            throw RecorderAPIError.noSourceEnabled
        }

        errorMessage = nil
        systemAudioWarningMessage = nil
        microphoneWarningMessage = nil
        notifiedMicrophoneIncident = nil
        partialText = ""
        // The preview is this recording's now, also while an earlier transcript is pending.
        recordingGeneration += 1
        let generation = recordingGeneration
        activeCalendarMeetingTranscriptMetadata = transcriptMetadata
        reconcileSelectionWithAvailablePlugins()
        recordingEngine = currentRecordingEngine
        state = .recording
        let microphoneSelection = requestedMicEnabled
            ? audioDeviceService.resolvedRecordingInputSelection()
            : .systemDefault

        let url: URL
        do {
            url = try await recorderService.startRecording(
                micEnabled: requestedMicEnabled,
                systemAudioEnabled: requestedSystemAudioEnabled,
                format: outputFormat,
                microphoneSelection: microphoneSelection,
                preferredBaseName: preferredBaseName
            )
        } catch {
            if let selectionError = error as? SelectedInputDeviceError,
               case .incompatible(let issue) = selectionError {
                audioDeviceService.markRecordingInputSelectionCompatibility(
                    .incompatible(issue),
                    selection: microphoneSelection
                )
            }
            state = .idle
            currentOutputURL = nil
            recordingEngine = nil
            activeCalendarMeetingTranscriptMetadata = nil
            if let apiSessionID {
                activeRecorderAPISessionID = nil
                recorderAPISessions.removeValue(forKey: apiSessionID)
            }
            throw error
        }
        currentOutputURL = url
        // A stop while the capture was starting has ended this recording already.
        if state == .recording, recordingGeneration == generation {
            let session = RecorderSession(
                id: UUID(),
                startedAt: [recorderService.microphoneStartDate, recorderService.systemAudioStartDate]
                    .compactMap { $0 }.min() ?? Date(),
                systemAudioStartedAt: recorderService.systemAudioStartDate,
                capturesMicrophone: requestedMicEnabled,
                capturesSystemAudio: requestedSystemAudioEnabled
            )
            currentSession = session
            sessionChanges.send(.started(session))
        }
        accessibilityAnnouncementService?.announce(localizedAppText(
            "Recorder started",
            de: "Recorder gestartet",
            ja: "レコーダーを開始しました",
            zh: "录音器已开始"
        ))

        if let apiSessionID {
            activeRecorderAPISessionID = apiSessionID
            storeRecorderAPISession(RecorderAPISessionSnapshot(
                id: apiSessionID,
                status: .recording,
                text: nil,
                outputFile: url.path,
                error: nil
            ))
        }

        EventBus.shared.emit(.recordingStarted(RecordingStartedPayload()))

        if transcriptionEnabled && livePreviewEnabled {
            startStreamingTranscription()
        } else {
            isLivePreviewStreaming = false
        }

        return url
    }

    private func stopRecording(apiSessionID: UUID?) {
        activeCalendarMeetingHandle = nil
        // The stopped recording's transcript reports to its API session from here
        // on; a recording started next is not part of that session.
        activeRecorderAPISessionID = nil
        deferredLivePreviewGeneration = nil
        let calendarEvent = activeCalendarMeetingTranscriptMetadata
        activeCalendarMeetingTranscriptMetadata = nil
        let recordingDuration = exactDuration
        let session = currentSession
        currentSession = nil
        if let session {
            // The duration timer starts once every source runs; the session starts with the first.
            let sessionDuration = max(recordingDuration, Date().timeIntervalSince(session.startedAt))
            sessionChanges.send(.stopped(session, duration: sessionDuration))
        }
        let shouldTranscribe = transcriptionEnabled
        let livePreviewEnabled = livePreviewEnabled
        let startedEngine = recordingEngine
        recordingEngine = nil
        let recordingGeneration = recordingGeneration

        // Flip out of `.recording` immediately so the recording timer/widget disappears
        // the instant Stop is pressed, instead of staying up while audio finalization
        // runs (which can take a while for long recordings).
        state = .finalizing
        accessibilityAnnouncementService?.announce(shouldTranscribe
            ? localizedAppText(
                "Recorder stopped, transcribing",
                de: "Recorder gestoppt, wird transkribiert",
                ja: "レコーダーを停止しました。文字起こし中",
                zh: "录音器已停止，正在转录"
            )
            : localizedAppText(
                "Recorder stopped",
                de: "Recorder gestoppt",
                ja: "レコーダーを停止しました",
                zh: "录音器已停止"
            ))

        Task {
            let stoppedRecording = await recorderService.stopCapture(
                includeTranscriptionSamples: shouldTranscribe
            )
            // The live session and the audio file finish before the next recording can
            // start: it would reuse the live preview, and its file name must not collide.
            async let liveSessionFinishTask = streamingHandler.finish(
                finalSamples: stoppedRecording.transcriptionSamples
            )
            async let finalizedURLTask = recorderService.finalizeRecording(stoppedRecording)
            let (liveSessionFinish, url) = await (liveSessionFinishTask, finalizedURLTask)
            if let url, let session {
                keepRecordingID(session.id, startedAt: session.startedAt, for: url)
                dateRecording(url, startedAt: session.startedAt)
            }
            let liveResultFromStart = liveSessionFinish.result
            let liveSessionFailed = if case .failed = liveSessionFinish { true } else { false }
            // A complete file stands in for the captured audio, so a job waiting in
            // the queue holds none. Only the file's header is read here.
            let finalizedFileIsComplete = if shouldTranscribe, let url {
                await checkFinalizedRecording(
                    url,
                    capturedSampleCount: stoppedRecording.transcriptionSamples.count
                )
            } else {
                false
            }

            if let url, let calendarEvent {
                do {
                    try saveTranscriptDocument(
                        text: nil,
                        calendarEvent: calendarEvent,
                        for: url
                    )
                } catch {
                    logger.error(
                        "Failed to save calendar transcript metadata: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }

            var finalTranscriptionJob: FinalTranscriptionJob?
            if shouldTranscribe, let url {
                reconcileSelectionWithAvailablePlugins()
                let startedEngineIsLoaded = startedEngine.map(isLoaded) ?? false
                let engine = startedEngineIsLoaded ? Self.validated(startedEngine!) : currentRecordingEngine
                // A live result or preview from an engine or model that is gone by
                // now does not belong to this request; the full recording is transcribed.
                // So it is after the microphone froze: the live session transcribed the
                // repeats, which the recording silenced afterwards.
                let keepsLiveSession = (startedEngine == nil
                    || (startedEngineIsLoaded && engine.modelId == startedEngine?.modelId))
                    && stoppedRecording.micSilencedFrameRanges.isEmpty
                let liveSessionResult = keepsLiveSession ? liveResultFromStart : nil
                if !keepsLiveSession { partialText = "" }
                let providerId = engine.providerId
                let dictionaryPrompt = dictionaryService.getTermsForPrompt(providerId: providerId, modelId: engine.modelId)
                let dictionaryTermHints = dictionaryService.getTermHints(providerId: providerId)
                let detectsSpeakers = wantsSpeakerRecord(calendarEvent: calendarEvent)
                // The engine and a speaker record need the audio; a live session's
                // result alone does not.
                let audio: FinalTranscriptionAudio = if liveSessionResult != nil && !detectsSpeakers {
                    .notNeeded
                } else if finalizedFileIsComplete {
                    .finalizedFile
                } else {
                    .capturedAudio(stoppedRecording.transcriptionSamples)
                }
                finalTranscriptionJob = FinalTranscriptionJob(
                    request: FinalTranscriptionRequest(
                        outputURL: url,
                        // Filled in when the job runs, from `audio`.
                        buffer: [],
                        languageSelection: languageSelection,
                        task: selectedTask,
                        translationTarget: translationTarget,
                        providerId: providerId,
                        modelOverrideId: engine.modelId,
                        prompt: dictionaryPrompt,
                        dictionaryTermHints: dictionaryTermHints,
                        liveSessionResult: liveSessionResult,
                        liveSessionFailed: liveSessionFailed || !keepsLiveSession,
                        calendarEvent: calendarEvent,
                        ownSpeech: stoppedRecording.ownSpeech,
                        othersSpeech: stoppedRecording.othersSpeech,
                        livePreviewText: partialText,
                        detectsSpeakers: detectsSpeakers,
                        capturedSampleCount: stoppedRecording.transcriptionSamples.count,
                        recordingID: session?.id
                    ),
                    audio: audio,
                    apiSessionID: apiSessionID,
                    recordingGeneration: recordingGeneration,
                    recordingDuration: recordingDuration,
                    livePreviewEnabled: livePreviewEnabled
                )
                if let apiSessionID {
                    markRecorderAPISessionFinalizing(id: apiSessionID, outputURL: url)
                }
            }

            // Announced before the Recorder is free, so a recording started next
            // follows this one's stop.
            EventBus.shared.emit(.recordingStopped(RecordingStoppedPayload(durationSeconds: recordingDuration)))
            if let finalTranscriptionJob {
                // The transcript is made in the background; the next recording can start now.
                enqueueFinalTranscription(finalTranscriptionJob)
            }
            state = .idle
            isLivePreviewStreaming = false
            if url != nil {
                // A queued recording is listed right away, with its place in the queue.
                loadRecordings()
            }
            guard finalTranscriptionJob == nil else { return }

            // Without a transcript to wait for, the preview is final now. A failed live
            // session's preview stopped early, so it is not.
            // After a frozen microphone the preview holds the repeats, which the recording silenced.
            if livePreviewEnabled && !liveSessionFailed && stoppedRecording.micSilencedFrameRanges.isEmpty
                && !partialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let language = selectedTask == .translate ? translationTarget : selectedLanguage
                partialText = correctedPreview(partialText, language: language)
                EventBus.shared.emit(.partialTranscriptionUpdate(PartialTranscriptionPayload(
                    text: partialText, isFinal: true, elapsedSeconds: recordingDuration
                )))
            }

            if let apiSessionID {
                if let url {
                    completeRecorderAPISession(id: apiSessionID, outputURL: url, text: partialText)
                } else {
                    failRecorderAPISession(id: apiSessionID, error: "Failed to finalize recording")
                }
            }
        }
    }

    /// Whether the finalized file holds the whole recording, from its header alone.
    private func checkFinalizedRecording(_ url: URL, capturedSampleCount: Int) async -> Bool {
        let capturedDuration = Double(capturedSampleCount) / AudioRecorderService.transcriptionSampleRate
        do {
            let fileDuration = try await recordingDurationReader(url)
            guard Self.finalizedFileIsComplete(fileDuration: fileDuration, capturedDuration: capturedDuration) else {
                logger.warning(
                    "Finalized recording is shorter than the captured audio (\(fileDuration, privacy: .public)s of \(capturedDuration, privacy: .public)s); keeping the capture buffer"
                )
                return false
            }
            return true
        } catch {
            logger.warning(
                "Could not check the finalized recording; keeping the capture buffer: \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    /// A complete file has audio and is at most a second, or 2 % of a long
    /// recording, shorter than the captured audio.
    nonisolated static func finalizedFileIsComplete(
        fileDuration: TimeInterval,
        capturedDuration: TimeInterval
    ) -> Bool {
        guard fileDuration.isFinite, fileDuration > 0 else { return false }
        return capturedDuration - fileDuration <= max(1, capturedDuration * 0.02)
    }

    /// The file's length from its header; the audio is not decoded.
    nonisolated static func readRecordingDuration(_ url: URL) async throws -> TimeInterval {
        try await Task.detached(priority: .utility) {
            let file = try AVAudioFile(forReading: url)
            let sampleRate = file.processingFormat.sampleRate
            guard sampleRate > 0 else { throw AudioFileService.AudioFileError.unsupportedFormat }
            return Double(file.length) / sampleRate
        }.value
    }

    /// Reads a finalized file that was complete at stop. Without captured audio to
    /// fall back on, a file that cannot be read or holds no audio is an error.
    private func loadCompleteFinalizedRecording(_ outputURL: URL) async throws -> [Float] {
        let samples = try await audioSamplesLoader(outputURL)
        guard !samples.isEmpty else {
            throw AudioFileService.AudioFileError.conversionFailed("The recording contains no audio")
        }
        return samples
    }

    private func finalizedRecordingSamples(
        from outputURL: URL,
        fallback captureSamples: [Float]
    ) async -> [Float] {
        do {
            let samples = try await audioSamplesLoader(outputURL)
            guard !samples.isEmpty else {
                logger.warning(
                    "Finalized recording contained no transcription samples; using capture buffer"
                )
                return captureSamples
            }
            return samples
        } catch {
            logger.warning(
                "Could not load finalized recording for transcription; using capture buffer: \(error.localizedDescription, privacy: .public)"
            )
            return captureSamples
        }
    }

    // MARK: - HTTP API

    var apiRecorderIsRecording: Bool {
        state == .recording
    }

    func apiStartRecording(micEnabled micOverride: Bool?, systemAudioEnabled systemAudioOverride: Bool?) async throws -> UUID {
        let resolvedMicEnabled = micOverride ?? micEnabled
        let resolvedSystemAudioEnabled = systemAudioOverride ?? systemAudioEnabled
        let sessionID = UUID()
        _ = try await beginRecording(
            micEnabled: resolvedMicEnabled,
            systemAudioEnabled: resolvedSystemAudioEnabled,
            apiSessionID: sessionID,
            preferredBaseName: nil,
            transcriptMetadata: nil
        )
        return sessionID
    }

    func apiStopRecording() throws -> UUID {
        guard state == .recording else {
            throw RecorderAPIError.notRecording
        }
        guard let sessionID = activeRecorderAPISessionID else {
            throw RecorderAPIError.notRecording
        }
        if let currentOutputURL {
            markRecorderAPISessionFinalizing(id: sessionID, outputURL: currentOutputURL)
        }
        state = .finalizing
        stopRecording(apiSessionID: sessionID)
        return sessionID
    }

    func apiRecorderSession(id: UUID) -> RecorderAPISessionSnapshot? {
        recorderAPISessions[id]
    }

    private var recorderTranscriptGeneration = 0

    /// Reads durable completion receipts, including manual and calendar recordings.
    func apiRecorderRecordings(since: Date? = nil) async throws -> [RecorderTranscriptReadyPayload] {
        let recorderService = recorderService
        let loader = recorderCompletionsLoader
        for _ in 0..<3 {
            let generation = recorderTranscriptGeneration
            let result = await Task.detached(priority: .utility) {
                // Earlier Recorder folders keep their recordings, so their completions are included.
                Result {
                    try recorderService.recordingsDirectories
                        .flatMap { try loader($0, since) }
                        .sorted(by: recorderCompletionPrecedes)
                }
            }.value
            try Task.checkCancellation()
            guard generation == recorderTranscriptGeneration else { continue }
            let completions = try result.get()
            guard let addingRecorderSpeakers else { return completions }
            var withSpeakers: [RecorderTranscriptReadyPayload] = []
            for completion in completions {
                withSpeakers.append(await addingRecorderSpeakers(completion, false))
            }
            return withSpeakers
        }
        throw CocoaError(.fileReadUnknown)
    }

    // MARK: - Calendar Meeting Automation

    private func updateIndicatorHidden() {
        let hidden = isMeetingRecording && !showsMeetingIndicator
        if hidden != isIndicatorHidden { isIndicatorHidden = hidden }
    }

    func startCalendarMeetingRecording(
        preferredBaseName: String,
        transcriptMetadata: CalendarMeetingTranscriptMetadata? = nil
    ) async throws -> CalendarMeetingRecordingHandle {
        // A recording already running is not the meeting's.
        if state == .idle { isMeetingRecording = true }
        let outputURL: URL
        do {
            outputURL = try await beginRecording(
                micEnabled: micEnabled,
                systemAudioEnabled: systemAudioEnabled,
                apiSessionID: nil,
                preferredBaseName: preferredBaseName,
                transcriptMetadata: transcriptMetadata
            )
        } catch {
            if state != .recording { isMeetingRecording = false }
            throw error
        }
        guard state == .recording else {
            activeCalendarMeetingHandle = nil
            throw RecorderAPIError.notRecording
        }
        let handle = CalendarMeetingRecordingHandle(id: UUID(), outputURL: outputURL)
        activeCalendarMeetingHandle = handle
        return handle
    }

    func stopCalendarMeetingRecording(
        handle: CalendarMeetingRecordingHandle
    ) throws {
        guard state == .recording else {
            activeCalendarMeetingHandle = nil
            throw RecorderAPIError.notRecording
        }
        guard activeCalendarMeetingHandle == handle else {
            throw RecorderAPIError.calendarRecordingHandleMismatch
        }
        stopRecording(apiSessionID: nil)
    }

    private func storeRecorderAPISession(_ session: RecorderAPISessionSnapshot) {
        recorderAPISessions[session.id] = session
    }

    private func markRecorderAPISessionFinalizing(id: UUID, outputURL: URL) {
        storeRecorderAPISession(RecorderAPISessionSnapshot(
            id: id,
            status: .finalizing,
            text: nil,
            outputFile: outputURL.path,
            error: nil
        ))
    }

    private func completeRecorderAPISession(id: UUID, outputURL: URL, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        storeRecorderAPISession(RecorderAPISessionSnapshot(
            id: id,
            status: .completed,
            text: text.isEmpty ? nil : text,
            outputFile: outputURL.path,
            error: nil
        ))
        if activeRecorderAPISessionID == id {
            activeRecorderAPISessionID = nil
        }
    }

    private func failRecorderAPISession(id: UUID, outputURL: URL? = nil, error: String) {
        let outputFile = outputURL?.path ?? recorderAPISessions[id]?.outputFile
        storeRecorderAPISession(RecorderAPISessionSnapshot(
            id: id,
            status: .failed,
            text: nil,
            outputFile: outputFile,
            error: error
        ))
        if activeRecorderAPISessionID == id {
            activeRecorderAPISessionID = nil
        }
    }

    func deleteRecording(_ item: RecordingItem) {
        // A recording keeps its files until its transcript is done.
        guard transcriptionStatus(for: item) == nil else { return }
        defer { recorderTranscriptGeneration &+= 1 }

        let sidecarURLs = [
            transcriptURL(for: item.url),
            transcriptMarkdownURL(for: item.url),
            transcriptDocumentURL(for: item.url),
            transcriptReadyURL(for: item.url),
            recordingIdentityURL(for: item.url),
            transcriptionFailureURL(for: item.url),
            TranscriptTimestampsFile.url(besideAudio: item.url)
        ]

        // The files go to the Trash, so a recording deleted by mistake can be restored.
        var trashedFiles: [(original: URL, trashed: URL)] = []
        do {
            for url in sidecarURLs + [item.url] {
                if let trashedURL = try trashRecordingFileIfPresent(at: url) {
                    trashedFiles.append((url, trashedURL))
                }
            }
            transientTranscriptionFailures.removeValue(
                forKey: transcriptionFailureKey(for: item.url)
            )
            let path = item.url.resolvingSymlinksInPath().path
            if unsavedRecordingIDs[path] != nil { unsavedRecordingIDs[path] = nil }
            recordings.removeAll { $0.id == item.id }
        } catch {
            // Keep the recording complete: move the files trashed so far back.
            for file in trashedFiles.reversed() {
                do {
                    try FileManager.default.moveItem(at: file.trashed, to: file.original)
                } catch {
                    logger.error(
                        "Failed to restore a recording file from the Trash after deletion failed: \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            errorMessage = error.localizedDescription
        }
    }

    private func trashRecordingFileIfPresent(at url: URL) throws -> URL? {
        do {
            return try recordingFileTrasher(url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return nil
        }
    }

    func revealInFinder(_ item: RecordingItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    /// The Recorder's settings when a saved recording was sent. They can change while its audio
    /// downloads, and the recording must not go to another engine then.
    private struct RetranscriptionSettings {
        let engine: RecordingEngine
        /// With no model chosen for the Recorder, the engine's own model at that time.
        let resolvedModelId: String?
        let languageSelection: LanguageSelection
        let task: TranscriptionTask
        let translationTarget: String?
    }

    func transcribeRecording(_ item: RecordingItem) {
        guard canTranscribeRecording(item) else { return }
        errorMessage = nil
        reconcileSelectionWithAvailablePlugins()
        let settings = RetranscriptionSettings(
            engine: currentRecordingEngine,
            resolvedModelId: effectiveModelId,
            languageSelection: languageSelection,
            task: selectedTask,
            translationTarget: translationTarget
        )
        if fileDownloader.isLocal(item.url) {
            startRetranscription(of: item.url, with: settings)
        } else {
            downloadAndTranscribe(item.url, with: settings)
        }
    }

    /// Downloads the audio from iCloud Drive and transcribes it once the Recorder is
    /// free. The Recorder can start a recording meanwhile.
    private func downloadAndTranscribe(_ url: URL, with settings: RetranscriptionSettings) {
        let path = url.resolvingSymlinksInPath().path
        let downloader = fileDownloader
        cloudTranscriptions[path] = .downloading
        cloudTranscriptionTasks[path] = Task { [weak self] in
            do {
                while true {
                    // Before a status is set, which would put a cancelled one back on the list.
                    try Task.checkCancellation()
                    // iCloud Drive can remove the audio again during a long recording.
                    if !downloader.isLocal(url) {
                        self?.setCloudTranscriptionStatus(.downloading, for: path)
                        try await downloader.ensureLocal(url)
                        try Task.checkCancellation()
                        // The list can read the audio's length now.
                        self?.loadRecordings()
                    }
                    guard let self else { return }
                    if self.isFreeToRetranscribe { break }
                    self.setCloudTranscriptionStatus(.waiting, for: path)
                    try await downloader.sleep(.seconds(1))
                }
            } catch {
                // A cancelled one is out of the list already, or was started again.
                guard !Task.isCancelled, let self else { return }
                self.endCloudTranscription(path)
                self.recordRetranscriptionFailure(phase: .preparingFinalAudio, error: error, for: url)
                self.loadRecordings()
                return
            }
            guard let self else { return }
            self.endCloudTranscription(path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                self.loadRecordings()
                return
            }
            self.startRetranscription(of: url, with: settings)
        }
    }

    private func setCloudTranscriptionStatus(_ status: PendingTranscription.Status, for path: String) {
        guard cloudTranscriptions[path] != status else { return }
        cloudTranscriptions[path] = status
    }

    private func endCloudTranscription(_ path: String) {
        cloudTranscriptions[path] = nil
        cloudTranscriptionTasks[path] = nil
    }

    /// Whether the recording waits for its audio from iCloud Drive, or for the Recorder after that.
    func isCloudTranscription(_ item: RecordingItem) -> Bool {
        guard !cloudTranscriptions.isEmpty else { return false }
        return cloudTranscriptions[item.url.resolvingSymlinksInPath().path] != nil
    }

    /// Gives up the transcript. iCloud Drive may still finish the download by itself;
    /// the list then shows the recording as local.
    func cancelCloudTranscription(of item: RecordingItem) {
        let path = item.url.resolvingSymlinksInPath().path
        guard let status = cloudTranscriptions[path] else { return }
        cloudTranscriptionTasks[path]?.cancel()
        endCloudTranscription(path)
        guard status == .downloading else { return }
        Task { [weak self, fileDownloader, url = item.url] in
            guard (try? await fileDownloader.waitUntilLocal(url)) != nil else { return }
            self?.loadRecordings()
        }
    }

    private func startRetranscription(of url: URL, with settings: RetranscriptionSettings) {
        // The meeting saved beside the recording: the row may be from before it changed.
        let calendarEvent = loadTranscriptDocument(for: url.resolvingSymlinksInPath())?.calendarEvent
        retranscribingRecordingURL = url

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.retranscribingRecordingURL = nil
                self.resumeDeferredSpeakerFileRefreshes()
                self.loadRecordings()
            }

            let samples: [Float]
            do {
                samples = try await self.audioSamplesLoader(url)
            } catch {
                self.recordRetranscriptionFailure(
                    phase: .preparingFinalAudio,
                    error: error,
                    for: url
                )
                return
            }

            // An engine that is gone by now fails; the default engine could be a cloud one.
            var engine = Self.validated(settings.engine)
            let providerId = engine.providerId
            // Only a model that changed since then has to be named.
            if engine.modelId == nil, let modelId = settings.resolvedModelId,
               modelId != self.modelManager.resolvedModelId(engineOverrideId: providerId) {
                engine = Self.validated(RecordingEngine(providerId: providerId, modelId: modelId))
            }
            let request = FinalTranscriptionRequest(
                outputURL: url,
                buffer: samples,
                languageSelection: settings.languageSelection,
                task: settings.task,
                translationTarget: settings.translationTarget,
                providerId: providerId,
                modelOverrideId: engine.modelId,
                prompt: self.dictionaryService.getTermsForPrompt(providerId: providerId, modelId: engine.modelId),
                dictionaryTermHints: self.dictionaryService.getTermHints(providerId: providerId),
                liveSessionResult: nil,
                liveSessionFailed: false,
                calendarEvent: calendarEvent,
                detectsSpeakers: self.wantsSpeakerRecord(calendarEvent: calendarEvent),
                recordingID: self.unsavedRecordingIDs[url.resolvingSymlinksInPath().path]
            )

            _ = await self.runRetranscription(request)
        }
    }

    func isRetranscribing(_ item: RecordingItem) -> Bool {
        retranscribingRecordingURL?.standardizedFileURL == item.url.standardizedFileURL
    }

    /// Whether the recording's transcript is being made or waits for its turn.
    func transcriptionStatus(for item: RecordingItem) -> PendingTranscription.Status? {
        if isRetranscribing(item) { return .transcribing }
        guard !pendingTranscriptions.isEmpty || !cloudTranscriptions.isEmpty else { return nil }
        let path = item.url.resolvingSymlinksInPath().path
        return cloudTranscriptions[path] ?? pendingTranscriptions.first { $0.url.path == path }?.status
    }

    func canTranscribeRecording(_ item: RecordingItem) -> Bool {
        guard isFreeToRetranscribe, !isCloudTranscription(item) else { return false }
        guard FileManager.default.fileExists(atPath: item.url.path) else { return false }
        guard let engine = resolvedEngine else { return false }
        return modelManager.canPrepareForTranscription(engine)
    }

    /// Queued transcripts run first, on the same engines.
    private var isFreeToRetranscribe: Bool {
        !isHistoryRetranscribing && state == .idle && retranscribingRecordingURL == nil
            && finalTranscriptionJobs.isEmpty
    }

    func openRecordingsFolder() {
        let dir = recorderService.recordingsDirectory
        if FileManager.default.fileExists(atPath: dir.path) {
            NSWorkspace.shared.open(dir)
        }
    }

    func copyTranscript(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func loadRecordingsIfNeeded() {
        guard !hasRequestedInitialRecordingsLoad else { return }
        hasRequestedInitialRecordingsLoad = true
        loadRecordings()
    }

    func loadRecordings() {
        guard hasRequestedInitialRecordingsLoad else { return }
        let recorderService = recorderService
        let transientFailures = transientTranscriptionFailures
        let loader = recordingsLoader
        recordingsLoadGeneration += 1
        let generation = recordingsLoadGeneration

        recordingsLoadTask?.cancel()
        let worker = Task.detached(priority: .userInitiated) {
            // Recordings stay in the folder they were saved to, also after the folder changed.
            recorderService.recordingsDirectories
                .flatMap { loader($0, transientFailures) }
                .sorted { $0.startedAt > $1.startedAt }
        }
        recordingsLoadTask = Task { [weak self] in
            let items = await worker.value
            guard !Task.isCancelled, let self, generation == self.recordingsLoadGeneration else { return }
            self.recordings = items
            self.importEarlierTranscriptsIfNeeded(items)
        }
    }

    nonisolated static func readRecordings(
        from directory: URL,
        transientFailures: [String: RecordingTranscriptionFailure],
        downloader: UbiquitousFileDownloader = .live
    ) -> [RecordingItem] {
        guard FileManager.default.fileExists(atPath: directory.path),
              let files = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.creationDateKey, .fileSizeKey, .contentModificationDateKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        let audioExtensions: Set<String> = ["wav", "m4a", "mp3", "aac", "caf"]
        return files
            .filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            .compactMap { recordingItem(at: $0, transientFailures: transientFailures, downloader: downloader) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    /// The start the Recorder saved with the ID. Without it, the start the last receipt
    /// passed on, unless the file tells an earlier one: a receipt from an earlier
    /// version holds the file's creation, which can be the stop.
    nonisolated private static func recordingStart(saved: Date?, receipt: Date?, estimated: Date?) -> Date? {
        saved ?? [receipt, estimated].compactMap { $0 }.min()
    }

    /// When a recording began. The Recorder writes its file once the recording stops,
    /// so the file's creation can be its end; the last write, at the stop, less the
    /// length is the start.
    nonisolated private static func recordingStart(created: Date, modified: Date?, duration: TimeInterval) -> Date {
        guard let modified, duration.isFinite, duration > 0 else { return created }
        return min(created, modified.addingTimeInterval(-duration))
    }

    /// The recording at `url` as the Recorder lists it, with its start, length,
    /// transcript and meeting, or nil when the file is gone. Reads files, so call it
    /// off the main actor. Downloads no audio from iCloud Drive.
    nonisolated static func recordingItem(
        at url: URL,
        transientFailures: [String: RecordingTranscriptionFailure] = [:],
        downloader: UbiquitousFileDownloader = .live
    ) -> RecordingItem? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let created = attrs[.creationDate] as? Date
        let date = created ?? Date.distantPast
        let size = (attrs[.size] as? Int64) ?? 0
        // Audio that iCloud Drive keeps only in the cloud is not read, which
        // would fail or download it; the transcript's receipt has its length.
        let isAudioInCloud = !downloader.isLocal(url)
        let duration = isAudioInCloud
            ? savedTranscriptDuration(for: url, downloader: downloader) ?? 0
            : audioDuration(for: url)
        // The start is not worth a download either; the file's dates stand in for it.
        let identityURL = url.appendingPathExtension("recording-id.json")
        let savedStart = downloader.isLocal(identityURL)
            ? (try? Data(contentsOf: identityURL))
                .flatMap { try? JSONDecoder().decode(RecordingIdentity.self, from: $0) }?
                .startedAt
            : nil
        let receiptURL = url.appendingPathExtension("transcript-ready.json")
        let startedAt = recordingStart(
            saved: savedStart,
            receipt: downloader.isLocal(receiptURL) ? receiptRecordedAt(receiptURL) : nil,
            estimated: created.map {
                recordingStart(created: $0, modified: attrs[.modificationDate] as? Date, duration: duration)
            }
        ) ?? date
        let transcriptURL = url.deletingPathExtension().appendingPathExtension("txt")
        let transcriptDocument = RecordingTranscriptDocument.load(besideAudio: url)
        let transcript = (try? String(contentsOf: transcriptURL, encoding: .utf8))
            ?? transcriptDocument?.text
        let failureURL = url.appendingPathExtension("transcription-failure.json")
        let persistedFailure = (try? Data(contentsOf: failureURL))
            .flatMap { try? JSONDecoder().decode(RecordingTranscriptionFailure.self, from: $0) }
        let failureKey = url.resolvingSymlinksInPath().path
        return RecordingItem(
            url: url,
            date: date,
            duration: duration,
            fileSize: size,
            transcript: transcript,
            transcriptionFailure: persistedFailure ?? transientFailures[failureKey],
            calendarEvent: transcriptDocument?.calendarEvent,
            startedAt: startedAt,
            isAudioInCloud: isAudioInCloud
        )
    }

    /// The length saved in the recording's `.transcript-ready.json`, if any. A
    /// receipt that is itself only in iCloud Drive is not read, which would download it. A
    /// length the list could not show as whole seconds in an `Int` counts as unknown.
    nonisolated private static func savedTranscriptDuration(
        for audioURL: URL,
        downloader: UbiquitousFileDownloader
    ) -> TimeInterval? {
        let receiptURL = audioURL.appendingPathExtension("transcript-ready.json")
        guard downloader.isLocal(receiptURL),
              let data = try? Data(contentsOf: receiptURL),
              let receipt = try? JSONDecoder().decode(RecorderTranscriptReadyPayload.self, from: data),
              let duration = receipt.durationSeconds,
              duration.isFinite, duration > 0, duration.rounded() < Double(Int.max) else {
            return nil
        }
        return duration
    }

    nonisolated private static func audioDuration(for url: URL) -> TimeInterval {
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return 0 }
        return player.duration.isFinite ? player.duration : 0
    }

    func formattedDuration(_ duration: TimeInterval) -> String {
        let hours = Int(duration) / 3600
        let minutes = (Int(duration) % 3600) / 60
        let seconds = Int(duration) % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    func formattedFileSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    func transcriptionFailureSummary(for item: RecordingItem) -> String? {
        guard let failure = item.transcriptionFailure else { return nil }
        let size = formattedFileSize(item.fileSize)
        let phase = failure.phase.displayName
        let error = failure.providerError
        guard item.isDurationKnown else {
            return localizedAppText(
                "Transcription failed for \(size) during \(phase): \(error)",
                de: "Transkription fehlgeschlagen für \(size) während \(phase): \(error)",
                ja: "文字起こしに失敗しました（サイズ \(size)、\(phase)中）: \(error)",
                zh: "使用 \(size) 时在 \(phase) 阶段转录失败：\(error)",
                es: "Error de transcripción de \(size) durante \(phase): \(error)",
                ru: "Не удалось распознать \(size) на этапе \(phase): \(error)"
            )
        }
        return String(
            format: String(localized: "recorder.transcriptionFailureSummary"),
            formattedDuration(item.duration),
            size,
            phase,
            error
        )
    }

    // MARK: - Streaming Transcription

    private func startStreamingTranscription() {
        guard let pluginManager = PluginManager.shared else {
            logger.info("Plugin manager unavailable, skipping live transcription")
            return
        }
        reconcileSelectionWithAvailablePlugins()
        let engine = recordingEngine ?? currentRecordingEngine
        guard let providerId = engine.providerId,
              let plugin = pluginManager.transcriptionEngine(for: providerId) else {
            logger.info("No transcription engine available, skipping live transcription")
            return
        }
        // An engine runs one Recorder transcription at a time: a queued transcript
        // goes first, then the preview starts and catches up with the recording.
        guard !finalTranscriptionJobs.contains(where: { $0.usesEngine(providerId) }) else {
            logger.info("Live preview waits for a queued transcription on providerId=\(providerId, privacy: .public)")
            deferredLivePreviewGeneration = recordingGeneration
            return
        }

        livePreviewStartObserver?()
        let task = (selectedTask == .translate && !plugin.supportsTranslation(forModel: engine.modelId)) ? .transcribe : selectedTask
        // The preview's task inherits the target.
        TranscriptionTranslationTarget.$requested.withValue(translationTarget) {
            streamingHandler.start(
                streamPrompt: dictionaryService.getTermsForPrompt(providerId: providerId, modelId: engine.modelId) ?? "",
                dictionaryTermHints: dictionaryService.getTermHints(providerId: providerId),
                engineOverrideId: providerId,
                selectedProviderId: modelManager.selectedProviderId,
                languageSelection: languageSelection,
                task: task,
                cloudModelOverride: engine.modelId,
                allowLiveTranscription: true,
                // Yields to a dictation on the engine; a dictation's own preview must not.
                holdsModelOverride: true,
                stateCheck: { [weak self] in self?.state == .recording }
            )
        }
    }

    private func startDeferredLivePreviewIfPossible() {
        guard let generation = deferredLivePreviewGeneration else { return }
        // Waits again if another queued transcript needs the engine.
        deferredLivePreviewGeneration = nil
        guard generation == recordingGeneration, state == .recording else { return }
        startStreamingTranscription()
    }

    // MARK: - Final Transcription Queue

    private func enqueueFinalTranscription(_ job: FinalTranscriptionJob) {
        finalTranscriptionJobs.append(job)
        runNextFinalTranscription()
    }

    /// Transcribes the stopped recordings one at a time, in the order they stopped.
    private func runNextFinalTranscription() {
        defer { publishTranscriptionActivity() }
        guard finalTranscriptionTask == nil, let job = finalTranscriptionJobs.first else { return }
        finalTranscriptionTask = Task { [weak self] in
            guard let self else { return }
            var request = job.request
            switch job.audio {
            case .notNeeded:
                break
            case .finalizedFile:
                do {
                    request.buffer = try await self.loadCompleteFinalizedRecording(request.outputURL)
                } catch {
                    // A job given up when the app quit is marked as interrupted already.
                    guard !Task.isCancelled else {
                        self.finishFinalTranscription(job, outcome: .skipped, previewText: request.livePreviewText)
                        return
                    }
                    guard request.liveSessionResult != nil else {
                        self.failFinalTranscriptionAudio(job, request: request, error: error)
                        return
                    }
                    // The live session's result is still the transcript; only the
                    // speaker record needed the file.
                    logger.warning(
                        "Could not read the finalized recording for its speaker record: \(error.localizedDescription, privacy: .public)"
                    )
                    request.detectsSpeakers = false
                }
            case .capturedAudio(let capturedSamples):
                // The finished file comes first; the captured audio is the fallback.
                request.buffer = if request.liveSessionResult == nil {
                    await self.finalizedRecordingSamples(from: request.outputURL, fallback: capturedSamples)
                } else {
                    capturedSamples
                }
            }
            let result = await self.runFinalTranscription(request)
            self.finishFinalTranscription(job, outcome: result.outcome, previewText: result.previewText)
        }
    }

    /// The recording keeps its audio and is listed as not transcribed, so it can be
    /// transcribed again once its file can be read.
    private func failFinalTranscriptionAudio(
        _ job: FinalTranscriptionJob,
        request: FinalTranscriptionRequest,
        error: Error
    ) {
        logger.error("Could not read the finalized recording for transcription: \(error.localizedDescription, privacy: .public)")
        let failure = makeTranscriptionFailure(
            phase: .preparingFinalAudio,
            providerError: error.localizedDescription,
            request: request
        )
        let recordedFailure = saveTranscriptionFailure(failure, for: request.outputURL)
        errorMessage = recorderTranscriptionFailureAPISummary(recordedFailure)
        finishFinalTranscription(job, outcome: .failed(recordedFailure), previewText: request.livePreviewText)
    }

    private func finishFinalTranscription(
        _ job: FinalTranscriptionJob,
        outcome: FinalTranscriptionOutcome,
        previewText: String
    ) {
        // A job given up when the app quit has nothing left to report.
        guard finalTranscriptionJobs.first?.id == job.id else { return }
        finalTranscriptionJobs.removeFirst()
        finalTranscriptionTask = nil

        if case .transcriptSaved = outcome {
            accessibilityAnnouncementService?.announce(localizedAppText(
                "Recorder transcript saved",
                de: "Recorder-Transkript gespeichert",
                ja: "レコーダーの文字起こしを保存しました",
                zh: "录音器转录已保存"
            ))
        }

        // The preview and LiveTranscriptPlugin's panel belong to the newest recording.
        if job.recordingGeneration == recordingGeneration {
            partialText = previewText
            // A failed live session's preview stopped early, so it is only final once a
            // saved transcript replaced it.
            let previewIsFinal = if case .transcriptSaved = outcome {
                // A deletion rule can clear an earlier preview. Send the empty final update too.
                !previewText.isEmpty || !job.request.livePreviewText.isEmpty
            } else {
                !job.request.liveSessionFailed && !previewText.isEmpty
            }
            if job.livePreviewEnabled && previewIsFinal {
                EventBus.shared.emit(.partialTranscriptionUpdate(PartialTranscriptionPayload(
                    text: previewText, isFinal: true, elapsedSeconds: job.recordingDuration
                )))
            }
        }

        loadRecordings()

        if let apiSessionID = job.apiSessionID {
            if let failure = outcome.failure {
                failRecorderAPISession(
                    id: apiSessionID,
                    outputURL: job.request.outputURL,
                    error: recorderTranscriptionFailureAPISummary(failure)
                )
            } else {
                completeRecorderAPISession(id: apiSessionID, outputURL: job.request.outputURL, text: previewText)
            }
        }

        runNextFinalTranscription()
        startDeferredLivePreviewIfPossible()
    }

    /// Called when the app quits. A recording whose transcript is not saved yet keeps
    /// its audio and is listed as not transcribed, with the reason, so it can be
    /// transcribed after the next launch. A crash leaves it without a transcript too.
    func markPendingTranscriptionsInterrupted() {
        let jobs = finalTranscriptionJobs
        guard !jobs.isEmpty else { return }
        finalTranscriptionJobs.removeAll()
        finalTranscriptionTask?.cancel()
        finalTranscriptionTask = nil
        // A job can be past its transcript, adding the speaker record.
        for job in jobs where !FileManager.default.fileExists(atPath: transcriptURL(for: job.request.outputURL).path) {
            let failure = makeTranscriptionFailure(
                phase: .finalTranscription,
                providerError: String(localized: "recorder.transcriptionInterruptedError"),
                request: job.request
            )
            saveTranscriptionFailure(failure, for: job.request.outputURL)
        }
        publishTranscriptionActivity()
    }

    private func publishTranscriptionActivity() {
        let pending = finalTranscriptionJobs.enumerated().map { index, job in
            PendingTranscription(
                id: job.id,
                url: job.request.outputURL.resolvingSymlinksInPath(),
                status: index == 0 && finalTranscriptionTask != nil ? .transcribing : .waiting
            )
        }
        if pendingTranscriptions != pending {
            pendingTranscriptions = pending
            resumeDeferredSpeakerFileRefreshes()
        }
        let transcribing = isLivePreviewStreaming || !finalTranscriptionJobs.isEmpty
        if isTranscribing != transcribing {
            isTranscribing = transcribing
        }
    }

    /// `previewText` is what the recording's preview shows afterwards: the saved
    /// transcript, or the preview from when the recording stopped.
    private func runFinalTranscription(
        _ request: FinalTranscriptionRequest
    ) async -> (outcome: FinalTranscriptionOutcome, previewText: String) {
        // A failed live session's preview stopped at the failure, so it never stands in
        // for the transcript.
        let preview = request.livePreviewText
        let previewCanBeTranscript = !request.liveSessionFailed
            && !preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // A live session's job holds audio only for a speaker record, so the captured
        // length decides for it.
        let sampleCount = request.liveSessionResult == nil ? request.buffer.count : request.capturedSampleCount
        guard sampleCount > 8000 else { // At least 0.5s of audio
            // Use streaming result as final if buffer too short
            if previewCanBeTranscript {
                return saveCorrectedPreview(preview, request: request)
            } else if let liveSessionResult = request.liveSessionResult {
                let text = liveSessionResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    return saveCorrectedPreview(text, request: request)
                }
            }
            return (.skipped, preview)
        }

        // Fall back to transcribe if engine doesn't support translation
        let effectiveTask = resolvedTask(for: request)

        do {
            let raw = if let liveSessionResult = request.liveSessionResult {
                liveSessionResult
            } else {
                try await transcribeFinalRecording(request, task: effectiveTask)
            }
            // Only missing engine output permits a preview fallback. A correction can
            // intentionally delete the entire transcript or add a prefix to empty text.
            if !raw.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let result = correctedTranscript(raw, request: request, task: effectiveTask)
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                // The transcript is saved first; adding the speaker record can take seconds.
                // A live session's word times count from the stream, not from the file.
                let (outcome, payload) = savingTranscript(
                    text,
                    for: request.outputURL,
                    request: request,
                    result: request.liveSessionResult == nil ? result : nil
                )
                let speakerRecordID = await addSpeakerRecordIfWanted(
                    result, request: request, recordingID: payload?.recordingID
                )
                if speakerRecordID == nil {
                    addHistoryRecord(for: payload, result: result, request: request)
                }
                announce(payload, waitingForSpeakers: speakerRecordID != nil)
                return (outcome, text)
            } else if previewCanBeTranscript {
                return saveCorrectedPreview(preview, request: request)
            } else {
                let failure = makeTranscriptionFailure(
                    phase: .emptyResult,
                    providerError: String(localized: "recorder.emptyFinalTranscriptionError"),
                    request: request
                )
                let recordedFailure = saveTranscriptionFailure(failure, for: request.outputURL)
                errorMessage = recorderTranscriptionFailureAPISummary(recordedFailure)
                return (.failed(recordedFailure), preview)
            }
        } catch is CancellationError {
            return (.skipped, preview)
        } catch is RecordingHasNoSpeech {
            // A preview of a recording without speech is text the engine made up.
            return (recordNoSpeech(for: request), "")
        } catch {
            logger.error("Final transcription failed: \(error.localizedDescription)")
            // A WhisperKit error can mean that entire audio chunks are missing.
            // Its live preview must not turn that failure into a completed recording.
            if request.providerId != "whisper", previewCanBeTranscript {
                return saveCorrectedPreview(preview, request: request)
            }
            let failure = makeTranscriptionFailure(
                phase: .finalTranscription,
                providerError: error.localizedDescription,
                request: request
            )
            let recordedFailure = saveTranscriptionFailure(failure, for: request.outputURL)
            errorMessage = recorderTranscriptionFailureAPISummary(recordedFailure)
            return (.failed(recordedFailure), preview)
        }
    }

    private func runRetranscription(_ request: FinalTranscriptionRequest) async -> FinalTranscriptionOutcome {
        let effectiveTask = resolvedTask(for: request)

        do {
            let raw = try await transcribeFinalRecording(request, task: effectiveTask)
            let result = raw.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? raw
                : correctedTranscript(raw, request: request, task: effectiveTask)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Also when a correction deleted all of it: an earlier transcript is worth more.
            guard !text.isEmpty else {
                let failure = makeTranscriptionFailure(
                    phase: .emptyResult,
                    providerError: String(localized: "recorder.emptyFinalTranscriptionError"),
                    request: request
                )
                let recordedFailure = saveTranscriptionFailure(failure, for: request.outputURL)
                errorMessage = recorderTranscriptionFailureAPISummary(recordedFailure)
                return .failed(recordedFailure)
            }

            let (outcome, payload) = savingTranscript(text, for: request.outputURL, request: request, result: result)
            // A recording that already has its speaker record keeps it; the
            // intake tells them apart by the recording ID.
            if let payload {
                let speakerRecordID = await addSpeakerRecordIfWanted(
                    result, request: request, recordingID: payload.recordingID
                )
                if speakerRecordID == nil {
                    addHistoryRecord(for: payload, result: result, request: request)
                }
                announce(payload, waitingForSpeakers: speakerRecordID != nil)
            }
            return outcome
        } catch is CancellationError {
            return .skipped
        } catch is RecordingHasNoSpeech {
            return recordNoSpeech(for: request)
        } catch {
            recordRetranscriptionFailure(
                phase: .finalTranscription,
                error: error,
                for: request.outputURL,
                request: request
            )
            let failure = loadTranscriptionFailure(for: request.outputURL)
                ?? transientTranscriptionFailures[transcriptionFailureKey(for: request.outputURL)]
            if let failure {
                return .failed(failure)
            }
            return .skipped
        }
    }

    /// Calendar-meeting recordings detect speakers unless that was turned off;
    /// other recordings follow the Recorder's switch. The intake checks Premium.
    private func wantsSpeakerRecord(calendarEvent: CalendarMeetingTranscriptMetadata?) -> Bool {
        calendarEvent != nil
            ? defaults.object(forKey: UserDefaultsKeys.calendarMeetingDetectSpeakers) as? Bool ?? true
            : detectSpeakers
    }

    /// Returns the History record's ID, or nil when no speaker record was wanted or saved.
    private func addSpeakerRecordIfWanted(
        _ result: TranscriptionResult,
        request: FinalTranscriptionRequest,
        recordingID: UUID?
    ) async -> UUID? {
        // A timing pass on empty text could bring back words a deletion rule removed.
        guard request.detectsSpeakers, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let speakerRecordIntake else { return nil }
        return await speakerRecordIntake(SpeakerRecordingInput(
            result: result,
            samples: request.buffer,
            title: request.outputURL.deletingPathExtension().lastPathComponent,
            source: .recorder,
            modelUsed: request.modelOverrideId,
            ownSpeech: request.ownSpeech,
            othersSpeech: request.othersSpeech,
            recorderRecordingID: recordingID
        ))
    }

    /// Saves the transcript of a recording without a speaker record to History,
    /// unless History is turned off.
    private func addHistoryRecord(
        for payload: RecorderTranscriptReadyPayload?,
        result: TranscriptionResult?,
        request: FinalTranscriptionRequest
    ) {
        guard let payload, let recorderTranscriptIntake, savesHistory else { return }
        recorderTranscriptIntake(RecorderTranscript(
            recordingID: payload.recordingID,
            text: payload.text,
            title: URL(fileURLWithPath: payload.audioFilePath).deletingPathExtension().lastPathComponent,
            recordedAt: payload.recordedAt,
            durationSeconds: payload.durationSeconds ?? result?.duration ?? 0,
            language: result?.detectedLanguage,
            engineUsed: result?.engineUsed ?? "",
            modelUsed: request.modelOverrideId
        ))
    }

    private var savesHistory: Bool {
        defaults.object(forKey: UserDefaultsKeys.historyEnabled) as? Bool ?? true
    }

    /// Recordings transcribed before the Recorder saved to History get their record
    /// once, with the first list of recordings that is not empty. A user who turned
    /// History off gets none.
    private func importEarlierTranscriptsIfNeeded(_ items: [RecordingItem]) {
        guard let recorderTranscriptImport, !isImportingEarlierTranscripts,
              !defaults.bool(forKey: UserDefaultsKeys.recorderHistoryImportCompleted) else { return }
        guard savesHistory else {
            defaults.set(true, forKey: UserDefaultsKeys.recorderHistoryImportCompleted)
            return
        }
        // An empty list can also be a folder that is not reachable right now.
        guard !items.isEmpty else { return }
        isImportingEarlierTranscripts = true
        Task { [weak self] in
            let transcripts = await Task.detached(priority: .utility) {
                AudioRecorderViewModel.earlierTranscripts(of: items)
            }.value
            guard let self else { return }
            recorderTranscriptImport(transcripts)
            self.defaults.set(true, forKey: UserDefaultsKeys.recorderHistoryImportCompleted)
            self.isImportingEarlierTranscripts = false
        }
    }

    nonisolated private static func earlierTranscripts(of items: [RecordingItem]) -> [RecorderTranscript] {
        items.compactMap { item in
            guard let text = item.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            let audioURL = item.url.resolvingSymlinksInPath()
            guard let recordingID = importedRecordingID(for: audioURL) else { return nil }
            return RecorderTranscript(
                recordingID: recordingID,
                text: text,
                title: audioURL.deletingPathExtension().lastPathComponent,
                recordedAt: item.date == .distantPast ? nil : item.startedAt,
                durationSeconds: item.duration
            )
        }
    }

    /// The recording's stable ID. A recording from before the ID files existed gets
    /// one, so a later transcription finds its History record. Returns nil when the
    /// ID is unreadable or cannot be stored.
    nonisolated private static func importedRecordingID(for audioURL: URL) -> UUID? {
        let identityURL = audioURL.appendingPathExtension("recording-id.json")
        var foundExistingIdentity = false
        for url in [identityURL, audioURL.appendingPathExtension("transcript-ready.json")] {
            guard let data = try? Data(contentsOf: url) else { continue }
            foundExistingIdentity = true
            if let identity = try? JSONDecoder().decode(RecordingIdentity.self, from: data) {
                return identity.recordingID
            }
        }
        guard !foundExistingIdentity else { return nil }
        let identity = RecordingIdentity(recordingID: UUID())
        do {
            // A transcription that finished meanwhile wrote the ID; its file is kept.
            try JSONEncoder().encode(identity).write(to: identityURL, options: .withoutOverwriting)
            return identity.recordingID
        } catch {
            return (try? Data(contentsOf: identityURL))
                .flatMap { try? JSONDecoder().decode(RecordingIdentity.self, from: $0) }?
                .recordingID
        }
    }

    /// The audio file of the recording with this ID, found through the ID files beside
    /// the recordings. The recording named `title` is read first. Returns nil when no
    /// folder holds the recording any more; with `allowsMissingAudio`, a recording whose
    /// audio is gone but whose files are still there counts too. Reads files, so call it
    /// off the main actor.
    nonisolated static func audioURL(
        ofRecordingID recordingID: UUID,
        title: String? = nil,
        in directories: [URL],
        allowsMissingAudio: Bool = false
    ) -> URL? {
        var withoutAudio: URL?
        for directory in directories {
            let audioURLs = identifiedAudioURLs(in: directory)
            let isTitled = { (url: URL) in title == url.deletingPathExtension().lastPathComponent }
            for audioURL in audioURLs.filter(isTitled) + audioURLs.filter({ !isTitled($0) })
            where self.recordingID(ofAudio: audioURL) == recordingID {
                if let existingURL = existingAudioURL(audioURL) { return existingURL }
                if withoutAudio == nil { withoutAudio = audioURL }
            }
        }
        return allowsMissingAudio ? withoutAudio : nil
    }

    /// The IDs of the recordings whose audio file the folders hold. Reads files, so call
    /// it off the main actor.
    nonisolated static func recordingIDsWithAudio(in directories: [URL]) -> Set<UUID> {
        var recordingIDs = Set<UUID>()
        for audioURL in directories.flatMap(identifiedAudioURLs) where existingAudioURL(audioURL) != nil {
            if let recordingID = recordingID(ofAudio: audioURL) { recordingIDs.insert(recordingID) }
        }
        return recordingIDs
    }

    /// The recordings in `directory` that have an ID file or a receipt beside them.
    nonisolated private static func identifiedAudioURLs(in directory: URL) -> [URL] {
        let suffixes = [".recording-id.json", ".transcript-ready.json"]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        var audioNames = Set<String>()
        return files.compactMap { file in
            let name = file.lastPathComponent
            guard let suffix = suffixes.first(where: name.hasSuffix) else { return nil }
            let audioName = String(name.dropLast(suffix.count))
            guard audioNames.insert(audioName).inserted else { return nil }
            return directory.appendingPathComponent(audioName)
        }
    }

    /// Like `recordingIdentity(for:)`: the ID file decides, and the receipt stands in
    /// when the ID file is missing or damaged.
    nonisolated private static func recordingID(ofAudio audioURL: URL) -> UUID? {
        for url in [audioURL.appendingPathExtension("recording-id.json"),
                    audioURL.appendingPathExtension("transcript-ready.json")] {
            if let data = try? Data(contentsOf: url),
               let identity = try? JSONDecoder().decode(RecordingIdentity.self, from: data) {
                return identity.recordingID
            }
        }
        return nil
    }

    nonisolated private static func existingAudioURL(_ audioURL: URL) -> URL? {
        let resolvedURL = audioURL.resolvingSymlinksInPath()
        return (try? isRegularRecorderAutomationFile(resolvedURL)) == true ? resolvedURL : nil
    }

    /// The engine gets only the parts of the recording that hold speech; the
    /// result's times are on the recording's timeline again.
    private func transcribeFinalRecording(
        _ request: FinalTranscriptionRequest,
        task: TranscriptionTask
    ) async throws -> TranscriptionResult {
        let selection = try await speechRegionDetector.selectSpeech(in: request.buffer, logger: logger)
        if case .noSpeech = selection { throw RecordingHasNoSpeech() }
        let speechOnlyAudio = selection.speechOnlyAudio
        let result = try await transcribeFinalRecordingInParts(
            request,
            samples: speechOnlyAudio?.samples ?? request.buffer,
            task: task
        )
        return speechOnlyAudio?.restoringOriginalTimes(of: result) ?? result
    }

    /// A local engine runs one transcription at a time, so a whole meeting would keep a
    /// dictation on that engine waiting until the dictation timed out (#2144). Such an
    /// engine gets the recording in parts, and a dictation on it goes first between two.
    /// Other engines get the whole recording at once.
    private func transcribeFinalRecordingInParts(
        _ request: FinalTranscriptionRequest,
        samples: [Float],
        task: TranscriptionTask
    ) async throws -> TranscriptionResult {
        guard let providerId = modelManager.effectiveEngineId(request.providerId),
              modelManager.isLocalTranscriptionEngine(providerId) else {
            return try await transcribeFinalRecording(request, samples: samples, task: task)
        }

        let sampleRate = AudioRecorderService.transcriptionSampleRate
        let ranges = await Task.detached(priority: .userInitiated) {
            RecorderTranscriptionParts.ranges(in: samples, sampleRate: sampleRate)
        }.value
        try Task.checkCancellation()
        if ranges.count > 1 {
            logger.info(
                "Transcribing in parts [parts=\(ranges.count, privacy: .public), providerId=\(providerId, privacy: .public)]"
            )
        }

        // The Recorder's own model stays selected for all parts instead of being switched to and
        // back for each one.
        let hold = modelManager.beginEngineModelHold(
            engineOverrideId: request.providerId,
            cloudModelOverride: request.modelOverrideId
        )
        defer { modelManager.switchBackEngineModel(of: hold) }
        var parts: [(start: TimeInterval, result: TranscriptionResult)] = []
        for range in ranges {
            let partSamples = ranges.count == 1 ? samples : Array(samples[range])
            while true {
                if modelManager.dictationUsesEngine(providerId) {
                    logger.info("Recorder transcription waits for a dictation on providerId=\(providerId, privacy: .public)")
                    // The dictation's model loads while the dictation records.
                    modelManager.switchBackEngineModel(of: hold)
                    try await modelManager.waitWhileDictationUsesEngine(providerId)
                }
                if let result = try await transcribeRecorderPart(request, samples: partSamples, task: task, hold: hold) {
                    parts.append((Double(range.lowerBound) / sampleRate, result))
                    break
                }
                logger.info(
                    "Recorder part stopped for a dictation on providerId=\(providerId, privacy: .public); it runs again after the dictation"
                )
            }
        }
        // The ranges are never empty; a single part is the whole recording's result.
        guard parts.count > 1, let result = RecorderTranscriptionParts.joined(parts) else {
            return parts[0].result
        }
        return result
    }

    /// Transcribes one part of the recording. A dictation that starts on the engine while the
    /// part runs on the Recorder's own model stops the part, so the dictation's model loads while
    /// the dictation records instead of after the part; nil asks for the part again.
    private func transcribeRecorderPart(
        _ request: FinalTranscriptionRequest,
        samples: [Float],
        task: TranscriptionTask,
        hold: EngineModelHold?
    ) async throws -> TranscriptionResult? {
        guard let hold else {
            return try await transcribeFinalRecording(request, samples: samples, task: task)
        }
        let outcome = RecorderPartOutcome()
        let part = Task { @MainActor in
            outcome.result = try await EngineModelHold.$current.withValue(hold) {
                try await self.transcribeFinalRecording(request, samples: samples, task: task)
            }
        }
        let watcher = Task { @MainActor [modelManager] in
            try await modelManager.waitUntilDictationNeedsEngine(of: hold)
            outcome.stoppedForDictation = true
            part.cancel()
        }
        defer { watcher.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await part.value
            } onCancel: {
                part.cancel()
            }
        } catch {
            // A part stopped for a dictation runs again; one stopped with the Recorder ends it.
            guard outcome.stoppedForDictation, !Task.isCancelled else { throw error }
            return nil
        }
        return outcome.result
    }

    private func recordNoSpeech(for request: FinalTranscriptionRequest) -> FinalTranscriptionOutcome {
        let failure = makeTranscriptionFailure(
            phase: .emptyResult,
            providerError: String(localized: "recorder.noSpeechDetectedError"),
            request: request
        )
        let recordedFailure = saveTranscriptionFailure(failure, for: request.outputURL)
        errorMessage = recorderTranscriptionFailureAPISummary(recordedFailure)
        return .failed(recordedFailure)
    }

    private func transcribeFinalRecording(
        _ request: FinalTranscriptionRequest,
        samples: [Float],
        task: TranscriptionTask
    ) async throws -> TranscriptionResult {
        let initialPass = try await transcribeFinalRecordingPass(
            request,
            samples: samples,
            task: task,
            prompt: request.prompt,
            dictionaryTermHints: request.dictionaryTermHints
        )
        try Task.checkCancellation()

        guard try await shouldRetryWhisperKitWithoutConditioning(
            request: request,
            samples: samples,
            pass: initialPass
        ) else {
            return initialPass.result
        }

        logger.warning(
            "WhisperKit final transcription stopped with audible audio remaining; retrying without dictionary conditioning [processedDuration=\(initialPass.processedDuration, privacy: .public), audioDuration=\(initialPass.result.duration, privacy: .public)]"
        )

        // This retry was needed because the first result left audible audio out.
        // If it fails, persist the failure instead of declaring that first result complete.
        try Task.checkCancellation()
        let retryPass = try await transcribeFinalRecordingPass(
            request,
            samples: samples,
            task: task,
            prompt: nil,
            dictionaryTermHints: []
        )
        return preferredFinalTranscriptionResult(initial: initialPass, retry: retryPass)
    }

    private struct FinalTranscriptionPass {
        let result: TranscriptionResult
        let processedDuration: TimeInterval
    }

    private func transcribeFinalRecordingPass(
        _ request: FinalTranscriptionRequest,
        samples: [Float],
        task: TranscriptionTask,
        prompt: String?,
        dictionaryTermHints: [PluginDictionaryTermHint]
    ) async throws -> FinalTranscriptionPass {
        let progressCapture = RecorderTranscriptionSourceProgressCapture()
        let result = try await TranscriptionTranslationTarget.$requested.withValue(request.translationTarget) {
            try await modelManager.transcribe(
                audioSamples: samples,
                languageSelection: request.languageSelection,
                task: task,
                engineOverrideId: request.providerId,
                cloudModelOverride: request.modelOverrideId,
                prompt: prompt,
                dictionaryTermHints: dictionaryTermHints,
                onProgress: { _ in true },
                onSourceProgress: progressCapture.record
            )
        }
        let summary = result.diagnosticSummary(
            audioDuration: Double(samples.count) / AudioRecorderService.transcriptionSampleRate
        )
        logger.info(
            "Recorder transcription result [engine=\(request.providerId ?? "default", privacy: .public), task=\(task.rawValue, privacy: .public), promptChars=\(prompt?.count ?? 0, privacy: .public), \(summary, privacy: .public)]"
        )
        let segmentDuration = result.segments
            .map(\.end)
            .filter(\.isFinite)
            .max() ?? 0
        return FinalTranscriptionPass(
            result: result,
            processedDuration: max(progressCapture.processedDuration, segmentDuration)
        )
    }

    private func shouldRetryWhisperKitWithoutConditioning(
        request: FinalTranscriptionRequest,
        samples: [Float],
        pass: FinalTranscriptionPass
    ) async throws -> Bool {
        guard request.providerId == "whisper",
              let prompt = request.prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            return false
        }

        let text = pass.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let audioDuration = Double(samples.count) / AudioRecorderService.transcriptionSampleRate
        let analysisStartTime: TimeInterval
        if text.isEmpty {
            analysisStartTime = 0
        } else {
            guard audioDuration >= 60,
                  pass.processedDuration > 0,
                  audioDuration - pass.processedDuration >= 30 else {
                return false
            }
            analysisStartTime = pass.processedDuration
        }

        let analysisTask = Task.detached(priority: .utility) {
            recorderAudioHasAudibleTail(
                samples: samples,
                startingAt: analysisStartTime
            )
        }
        let hasAudibleAudio = await withTaskCancellationHandler {
            await analysisTask.value
        } onCancel: {
            analysisTask.cancel()
        }
        try Task.checkCancellation()
        return hasAudibleAudio
    }

    private func preferredFinalTranscriptionResult(
        initial: FinalTranscriptionPass,
        retry: FinalTranscriptionPass
    ) -> TranscriptionResult {
        let initialText = initial.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let retryText = retry.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !retryText.isEmpty else { return initial.result }
        guard !initialText.isEmpty else { return retry.result }

        if retry.processedDuration > initial.processedDuration + 5 {
            return retry.result
        }
        if retryText.count > Int(Double(initialText.count) * 1.2) {
            return retry.result
        }
        return initial.result
    }

    private func resolvedTask(for request: FinalTranscriptionRequest) -> TranscriptionTask {
        guard request.task == .translate,
              let providerId = request.providerId,
              let plugin = PluginManager.shared?.transcriptionEngine(for: providerId),
              !plugin.supportsTranslation(forModel: request.modelOverrideId) else {
            return request.task
        }
        return .transcribe
    }

    private func recordRetranscriptionFailure(
        phase: RecordingTranscriptionFailure.Phase,
        error: Error,
        for audioURL: URL,
        request: FinalTranscriptionRequest? = nil
    ) {
        let request = request ?? FinalTranscriptionRequest(
            outputURL: audioURL,
            buffer: [],
            languageSelection: languageSelection,
            task: selectedTask,
            providerId: effectiveProviderId,
            modelOverrideId: availableSelectedModel,
            prompt: nil,
            dictionaryTermHints: [],
            liveSessionResult: nil,
            liveSessionFailed: false,
            calendarEvent: nil
        )
        let failure = makeTranscriptionFailure(
            phase: phase,
            providerError: error.localizedDescription,
            request: request
        )
        let recordedFailure = saveTranscriptionFailure(failure, for: audioURL)
        errorMessage = recorderTranscriptionFailureAPISummary(recordedFailure)
    }

    // MARK: - Transcript Sidecar

    private func transcriptURL(for audioURL: URL) -> URL {
        audioURL.deletingPathExtension().appendingPathExtension("txt")
    }

    /// `timestamps` is the content of `<recording>.timestamps.json`; without it an
    /// older file is removed, as it belongs to an earlier transcript. A recording
    /// without an ID yet gets `recordingID`, or a new one.
    private func saveTranscript(
        _ text: String,
        for audioURL: URL,
        calendarEvent: CalendarMeetingTranscriptMetadata?,
        timestamps: Data? = nil,
        recordingID: UUID? = nil
    ) throws -> RecorderTranscriptReadyPayload {
        defer { recorderTranscriptGeneration &+= 1 }
        let audioURL = audioURL.resolvingSymlinksInPath()
        let txtURL = transcriptURL(for: audioURL)
        guard try isRegularRecorderAutomationFile(audioURL) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: audioURL.path])
        }
        let receiptURL = transcriptReadyURL(for: audioURL)
        var identity = try recordingIdentity(for: audioURL, newID: recordingID)
        // The header holds the length; the samples are not read.
        let duration = (try? AVAudioFile(forReading: audioURL)).map {
            Double($0.length) / $0.fileFormat.sampleRate
        } ?? 0
        let receiptStart = Self.receiptRecordedAt(receiptURL)
        let recordedAt = Self.recordingStart(
            ofAudio: audioURL, saved: identity.startedAt, receipt: receiptStart, duration: duration
        )
        // A start the receipt kept goes back into the ID file, so it outlasts a damaged receipt.
        if identity.startedAt == nil, let receiptStart, recordedAt == receiptStart {
            identity.startedAtSeconds = receiptStart.timeIntervalSince1970
        }
        let payload = RecorderTranscriptReadyPayload(
            recordingID: identity.recordingID,
            text: text,
            audioFilePath: audioURL.path,
            transcriptFilePath: txtURL.path,
            markdownFilePath: calendarEvent == nil ? nil : transcriptMarkdownURL(for: audioURL).path,
            recordedAt: recordedAt,
            durationSeconds: duration.isFinite && duration > 0 ? duration : nil,
            calendarEvent: calendarEvent?.recorderCalendarEvent
        )
        try writeCompletion(
            payload,
            startedAt: identity.startedAt,
            calendarEvent: calendarEvent,
            timestamps: timestamps,
            besideAudio: audioURL
        )
        return payload
    }

    /// When a recording began, for a transcript saved beside it: the start saved with
    /// its ID, else the earlier of the receipt's and the one its file tells.
    private static func recordingStart(
        ofAudio audioURL: URL,
        saved: Date?,
        receipt: Date?,
        duration: TimeInterval
    ) -> Date? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: audioURL.path)
        let estimated = (attributes?[.creationDate] as? Date).map {
            recordingStart(created: $0, modified: attributes?[.modificationDate] as? Date, duration: duration)
        }
        return recordingStart(saved: saved, receipt: receipt, estimated: estimated)
    }

    /// Writes the files of a completion beside the recording, all or none: `.txt`,
    /// the meeting's document and Markdown, the word timestamps, the ID with the
    /// start `startedAt` and the receipt. Without `timestamps` an older file is removed.
    private func writeCompletion(
        _ payload: RecorderTranscriptReadyPayload,
        startedAt: Date?,
        calendarEvent: CalendarMeetingTranscriptMetadata?,
        timestamps: Data?,
        besideAudio audioURL: URL
    ) throws {
        var writes = [RecordingFileWrite(url: transcriptURL(for: audioURL), data: Data(payload.text.utf8))]
        if let calendarEvent {
            writes += try transcriptDocumentWrites(
                text: payload.text,
                calendarEvent: calendarEvent,
                for: audioURL
            )
        }
        let timestampsURL = TranscriptTimestampsFile.url(besideAudio: audioURL)
        if let timestamps {
            writes.append(RecordingFileWrite(url: timestampsURL, data: timestamps))
        }
        let identity = RecordingIdentity(recordingID: payload.recordingID, startedAt: startedAt)
        writes.append(RecordingFileWrite(url: recordingIdentityURL(for: audioURL), data: try JSONEncoder().encode(identity)))
        writes.append(RecordingFileWrite(url: transcriptReadyURL(for: audioURL), data: try JSONEncoder().encode(payload)))
        // Older word timestamps go with the same writes, so they never stay beside a new text.
        try writeRecordingFilesTransactionally(writes, removing: timestamps == nil ? [timestampsURL] : [])
        clearTranscriptionFailure(for: audioURL)
    }

    private func transcriptReadyURL(for audioURL: URL) -> URL {
        audioURL.appendingPathExtension("transcript-ready.json")
    }

    /// `recorded_at` of the receipt, also when other fields of it are damaged.
    nonisolated private static func receiptRecordedAt(_ receiptURL: URL) -> Date? {
        struct Receipt: Decodable {
            let recordedAt: Double?

            private enum CodingKeys: String, CodingKey {
                case recordedAt = "recorded_at"
            }
        }
        guard let data = try? Data(contentsOf: receiptURL),
              let seconds = (try? JSONDecoder().decode(Receipt.self, from: data))?.recordedAt else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private struct RecordingIdentity: Codable {
        let recordingID: UUID
        /// When the recording's session began, in seconds since 1970; nil for a recording
        /// from an earlier version or one that was not recorded by the Recorder.
        var startedAtSeconds: Double?

        var startedAt: Date? { startedAtSeconds.map(Date.init(timeIntervalSince1970:)) }

        init(recordingID: UUID, startedAt: Date? = nil) {
            self.recordingID = recordingID
            startedAtSeconds = startedAt?.timeIntervalSince1970
        }

        private enum CodingKeys: String, CodingKey {
            case recordingID = "recording_id"
            case startedAtSeconds = "started_at"
        }
    }

    private func recordingIdentityURL(for audioURL: URL) -> URL {
        audioURL.appendingPathExtension("recording-id.json")
    }

    /// Writes the ID the recording got at its start beside the finished file, so a
    /// transcript made later, also after a failed or skipped first one, keeps it, and
    /// with it when the recording began: the file is written after the stop, so its
    /// dates do not tell. An ID already there stays.
    private func keepRecordingID(_ id: UUID, startedAt: Date, for audioURL: URL) {
        let audioURL = audioURL.resolvingSymlinksInPath()
        let identityURL = recordingIdentityURL(for: audioURL)
        guard !FileManager.default.fileExists(atPath: identityURL.path) else { return }
        // Written whole beside it first, then linked into place: the ID file is complete
        // or absent, never partly written, and one that appeared meanwhile stays.
        let draftURL = identityURL.deletingLastPathComponent()
            .appendingPathComponent(".\(identityURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: draftURL) }
        do {
            try JSONEncoder().encode(RecordingIdentity(recordingID: id, startedAt: startedAt))
                .write(to: draftURL, options: .atomic)
            try FileManager.default.linkItem(at: draftURL, to: identityURL)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            return
        } catch {
            unsavedRecordingIDs[audioURL.path] = id
            logger.error("Failed to save the recording ID: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Gives the finished file the recording's start as its creation date, so the
    /// Recorder list and Finder show when it was recorded: a recording of microphone
    /// and system audio is written to its file only after the stop.
    private func dateRecording(_ audioURL: URL, startedAt: Date) {
        do {
            try FileManager.default.setAttributes(
                [.creationDate: startedAt],
                ofItemAtPath: audioURL.resolvingSymlinksInPath().path
            )
        } catch {
            logger.warning("Failed to date the recording by its start: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func recordingIdentity(for audioURL: URL, newID: UUID? = nil) throws -> RecordingIdentity {
        var foundExistingIdentity = false
        // Either copy can recover the stable ID after the other is damaged. Reading only
        // the identity also permits repairing receipts with invalid completion fields.
        for url in [recordingIdentityURL(for: audioURL), transcriptReadyURL(for: audioURL)] {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            }
            foundExistingIdentity = true
            if let identity = try? JSONDecoder().decode(RecordingIdentity.self, from: data) {
                return identity
            }
        }
        // Losing both copies must not silently split one recording into a new identity.
        guard !foundExistingIdentity else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: audioURL.path])
        }
        return RecordingIdentity(recordingID: newID ?? UUID())
    }

    private func transcriptDocumentURL(for audioURL: URL) -> URL {
        audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
    }

    private func transcriptMarkdownURL(for audioURL: URL) -> URL {
        audioURL.deletingPathExtension().appendingPathExtension("transcript.md")
    }

    private func saveTranscriptDocument(
        text: String?,
        calendarEvent: CalendarMeetingTranscriptMetadata,
        for audioURL: URL
    ) throws {
        try writeRecordingFilesTransactionally(
            try transcriptDocumentWrites(
                text: text,
                calendarEvent: calendarEvent,
                for: audioURL
            )
        )
    }

    private struct RecordingFileWrite {
        let url: URL
        let data: Data
    }

    private struct RecordingFileCommit {
        let write: RecordingFileWrite
        let stagedURL: URL
        let backupURL: URL?
        var installedNewFile: Bool
    }

    private func transcriptDocumentWrites(
        text: String?,
        calendarEvent: CalendarMeetingTranscriptMetadata,
        for audioURL: URL
    ) throws -> [RecordingFileWrite] {
        let document = RecordingTranscriptDocument(
            text: text,
            calendarEvent: calendarEvent
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        let markdown = RecordingTranscriptMarkdownRenderer.render(document)
        return [
            RecordingFileWrite(url: transcriptDocumentURL(for: audioURL), data: data),
            RecordingFileWrite(url: transcriptMarkdownURL(for: audioURL), data: Data(markdown.utf8))
        ]
    }

    /// Writes all files or none. `removals` go with them: a file that cannot be
    /// removed leaves every file as it was.
    private func writeRecordingFilesTransactionally(_ writes: [RecordingFileWrite], removing removals: [URL] = []) throws {
        let fileManager = FileManager.default
        var stagedWrites: [(write: RecordingFileWrite, stagedURL: URL)] = []
        var commits: [RecordingFileCommit] = []
        var removed: [(url: URL, backupURL: URL)] = []

        do {
            for write in writes {
                let stagedURL = temporarySiblingURL(for: write.url, suffix: "staged")
                try write.data.write(to: stagedURL, options: .atomic)
                stagedWrites.append((write, stagedURL))
            }

            for url in removals where fileManager.fileExists(atPath: url.path) {
                let backupURL = temporarySiblingURL(for: url, suffix: "backup")
                try fileManager.moveItem(at: url, to: backupURL)
                removed.append((url, backupURL))
            }

            for stagedWrite in stagedWrites {
                let backupURL: URL?
                if fileManager.fileExists(atPath: stagedWrite.write.url.path) {
                    let url = temporarySiblingURL(for: stagedWrite.write.url, suffix: "backup")
                    try fileManager.moveItem(at: stagedWrite.write.url, to: url)
                    backupURL = url
                } else {
                    backupURL = nil
                }

                commits.append(RecordingFileCommit(
                    write: stagedWrite.write,
                    stagedURL: stagedWrite.stagedURL,
                    backupURL: backupURL,
                    installedNewFile: false
                ))
                try fileManager.moveItem(at: stagedWrite.stagedURL, to: stagedWrite.write.url)
                commits[commits.count - 1].installedNewFile = true
            }
        } catch {
            for commit in commits.reversed() {
                if commit.installedNewFile,
                   fileManager.fileExists(atPath: commit.write.url.path) {
                    try? fileManager.removeItem(at: commit.write.url)
                }
                if let backupURL = commit.backupURL,
                   fileManager.fileExists(atPath: backupURL.path) {
                    try? fileManager.moveItem(at: backupURL, to: commit.write.url)
                }
            }
            for removal in removed.reversed() {
                try? fileManager.moveItem(at: removal.backupURL, to: removal.url)
            }
            for stagedWrite in stagedWrites where fileManager.fileExists(atPath: stagedWrite.stagedURL.path) {
                try? fileManager.removeItem(at: stagedWrite.stagedURL)
            }
            throw error
        }

        for backupURL in commits.compactMap(\.backupURL) + removed.map(\.backupURL)
        where fileManager.fileExists(atPath: backupURL.path) {
            do {
                try fileManager.removeItem(at: backupURL)
            } catch {
                logger.error(
                    "Failed to remove transcript backup: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func temporarySiblingURL(for url: URL, suffix: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(
            ".\(url.lastPathComponent).\(UUID().uuidString).\(suffix)"
        )
    }

    private func loadTranscript(for audioURL: URL) -> String? {
        let txtURL = transcriptURL(for: audioURL)
        return try? String(contentsOf: txtURL, encoding: .utf8)
    }

    private func correctedTranscript(
        _ result: TranscriptionResult, request: FinalTranscriptionRequest, task: TranscriptionTask
    ) -> TranscriptionResult {
        let language = task == .translate
            ? request.translationTarget
            : result.detectedLanguage ?? request.languageSelection.requestedLanguage
        return result.applyingCorrections(using: dictionaryService, language: language)
    }

    private func correctedPreview(_ text: String, language: String?) -> String {
        dictionaryService.applyCorrections(
            to: dictionaryService.rewriteSpokenEmailAddresses(in: text), language: language
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func saveCorrectedPreview(
        _ preview: String, request: FinalTranscriptionRequest
    ) -> (outcome: FinalTranscriptionOutcome, previewText: String) {
        let language = resolvedTask(for: request) == .translate
            ? request.translationTarget
            : request.liveSessionResult?.detectedLanguage ?? request.languageSelection.requestedLanguage
        let text = correctedPreview(preview, language: language)
        let (outcome, payload) = savingTranscript(text, for: request.outputURL, request: request)
        addHistoryRecord(for: payload, result: nil, request: request)
        announce(payload, waitingForSpeakers: false)
        return (outcome, text)
    }

    /// Emits a saved completion. With a speaker record it waits for the record's
    /// speakers, without holding up the next recording's transcription, and writes
    /// them into the transcript files first.
    private func announce(_ payload: RecorderTranscriptReadyPayload?, waitingForSpeakers: Bool) {
        guard let payload else { return }
        guard waitingForSpeakers, let addingRecorderSpeakers else {
            EventBus.shared.emit(.recorderTranscriptReady(payload))
            return
        }
        recordingsAwaitingSpeakers[payload.recordingID, default: 0] += 1
        Task { @MainActor in
            let withSpeakers = await addingRecorderSpeakers(payload, true)
            recordingsAwaitingSpeakers[payload.recordingID, default: 1] -= 1
            if recordingsAwaitingSpeakers[payload.recordingID] == 0 {
                recordingsAwaitingSpeakers[payload.recordingID] = nil
            }
            defer { resumeDeferredSpeakerFileRefreshes() }
            // A newer transcript saved meanwhile has files of its own.
            guard let saved = savedCompletion(forAudio: URL(fileURLWithPath: withSpeakers.audioFilePath)),
                  saved.completionID == withSpeakers.completionID else {
                EventBus.shared.emit(.recorderTranscriptReady(withSpeakers))
                return
            }
            // The meeting may have been changed meanwhile; the receipt has the current one.
            let announced = withSpeakers.withMeeting(of: saved)
            if writeSpeakerTranscriptFiles(announced) == .written {
                loadRecordings()
            }
            EventBus.shared.emit(.recorderTranscriptReady(announced))
        }
    }

    // MARK: - Speakers in the transcript files

    /// Recordings whose completion waits for speaker detection, with how many wait;
    /// `announce` writes their speakers into the files before the completion goes out.
    private var recordingsAwaitingSpeakers: [UUID: Int] = [:]
    /// A transcript History made again of a Recorder recording, to become the
    /// recording's completion.
    private struct HistoryTranscript {
        /// The engine's text, as the Recorder saves it.
        let text: String
        /// The content of `<recording>.timestamps.json`, nil without word timestamps.
        let timestamps: Data?
        /// A completion the Recorder saved after this is newer and stays.
        let requestedAt: Date
    }

    /// A recording whose files get their speakers again, with its file name, whether
    /// the change is announced also when no file changed, and a transcript from
    /// History that becomes its completion first.
    private struct SpeakerFileRefresh {
        let recordingID: UUID
        let title: String?
        var announces: Bool
        var historyTranscript: HistoryTranscript?

        mutating func merge(_ other: SpeakerFileRefresh) {
            announces = announces || other.announces
            // The version chosen last in History stays, also when an earlier one
            // comes back from waiting.
            if let incoming = other.historyTranscript,
               incoming.requestedAt >= (historyTranscript?.requestedAt ?? .distantPast) {
                historyTranscript = incoming
            }
        }
    }

    /// When the version behind a completion was last chosen in History this session, by
    /// completion ID: for completions written from History and for completions whose
    /// text was chosen there again. Such a completion is written after its version was
    /// chosen, so a version chosen later is newer than it, also when it was written first.
    private var historyCompletionRequestTimes: [UUID: Date] = [:]

    private var speakerFileRefreshes: [SpeakerFileRefresh] = []
    private var speakerFileRefreshTask: Task<Void, Never>?
    /// Refreshes that came while their recording was being transcribed or waited
    /// for its speakers. They run once that is over, also after a transcription
    /// that failed and wrote no files.
    private var deferredSpeakerFileRefreshes: [SpeakerFileRefresh] = []

    /// Writes the transcript files beside a recording again with the text and the
    /// speakers History holds for it, after its text was edited or its speakers were
    /// detected again, named, merged or confirmed, and sends `recorderTranscriptUpdated`
    /// when a file changed. `title` is the recording's file name without its
    /// extension, which finds it sooner.
    func refreshSpeakerTranscriptFiles(ofRecordingID recordingID: UUID, title: String?) {
        queueSpeakerFileRefresh(SpeakerFileRefresh(recordingID: recordingID, title: title, announces: false))
    }

    /// Makes the text of a Recorder recording's History record, after a version made
    /// again in History became its text, the recording's completion, as a new
    /// transcription in the Recorder would: the receipt, `.txt`, the meeting's files
    /// and the word timestamps are written again and `recorderTranscriptReady` goes
    /// out, with the speakers History holds for that text. Other records are ignored.
    func useHistoryTranscript(of record: TranscriptionRecord) {
        guard record.source == .recorder, let recordingID = record.recorderRecordingID else { return }
        let text = record.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        queueSpeakerFileRefresh(SpeakerFileRefresh(
            recordingID: recordingID,
            title: record.appName,
            announces: false,
            historyTranscript: HistoryTranscript(
                text: text,
                timestamps: Self.wordTimestamps(of: record, text: text),
                requestedAt: Date()
            )
        ))
    }

    /// The word timestamps History holds for the record's text, in the shape of
    /// `<recording>.timestamps.json`; nil without word times.
    private static func wordTimestamps(of record: TranscriptionRecord, text: String) -> Data? {
        let words = record.speakerWords
        guard !words.isEmpty else { return nil }
        let version = (try? record.savedTranscriptionVersions())?.first { $0.id == record.activeTranscriptionVersionID }
        let segments = record.timedTextGranularity == .segment
            ? record.timedText.map { TranscriptionSegment(text: $0.text, start: $0.start, end: $0.end) }
            : []
        let result = TranscriptionResult(
            text: record.rawText,
            detectedLanguage: record.language,
            duration: record.durationSeconds,
            processingTime: version?.engineSeconds ?? 0,
            engineUsed: record.engineUsed,
            segments: segments,
            words: words
        )
        do {
            return try TranscriptTimestampsFile.data(text: text, result: result, model: version?.modelID ?? record.modelUsed)
        } catch {
            logger.error("Failed to encode word timestamps: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// An `announces` refresh sends `recorderTranscriptUpdated` also when no file
    /// changed, for a change the files do not show, such as a meeting that is set in
    /// the receipt.
    private func queueSpeakerFileRefresh(_ refresh: SpeakerFileRefresh) {
        if let index = speakerFileRefreshes.firstIndex(where: { $0.recordingID == refresh.recordingID }) {
            speakerFileRefreshes[index].merge(refresh)
        } else {
            speakerFileRefreshes.append(refresh)
        }
        guard speakerFileRefreshTask == nil else { return }
        speakerFileRefreshTask = Task { [weak self] in
            while let self, !self.speakerFileRefreshes.isEmpty {
                await self.refreshSpeakerFiles(self.speakerFileRefreshes.removeFirst())
            }
            self?.speakerFileRefreshTask = nil
        }
    }

    // MARK: - Meeting of a recording

    /// Whether the recording's meeting can change now: not while it is recorded or
    /// its transcript is being made, which writes the meeting's files itself.
    func canChangeMeeting(of item: RecordingItem) -> Bool {
        let path = item.url.resolvingSymlinksInPath().path
        let isRecorded = state != .idle && currentOutputURL?.resolvingSymlinksInPath().path == path
        return !isRecorded && !isTranscribing(audioURL: item.url)
    }

    /// Links the recording to a calendar event, or removes the link with nil, as if
    /// it had been recorded for that event: `<recording>.transcript.json` and
    /// `<recording>.transcript.md` hold the event, and the receipt names it in
    /// `calendar_event`. A transcribed recording sends `recorderTranscriptUpdated`, with
    /// its speakers written into the new Markdown first. The audio file keeps its name.
    @discardableResult
    func setMeeting(_ meeting: CalendarMeetingTranscriptMetadata?, for item: RecordingItem) -> Bool {
        guard canChangeMeeting(of: item) else { return false }
        let audioURL = item.url.resolvingSymlinksInPath()
        let saved = savedCompletion(forAudio: audioURL)
        defer { recorderTranscriptGeneration &+= 1 }
        do {
            var writes: [RecordingFileWrite] = []
            if let meeting {
                // A recording from before completion receipts only has its `.txt`.
                writes += try transcriptDocumentWrites(
                    text: saved?.text ?? loadTranscriptDocument(for: audioURL)?.text ?? loadTranscript(for: audioURL),
                    calendarEvent: meeting,
                    for: audioURL
                )
            }
            if let saved {
                let receipt = RecorderTranscriptReadyPayload(
                    recordingID: saved.recordingID,
                    completionID: saved.completionID,
                    completedAt: saved.completedAt,
                    text: saved.text,
                    audioFilePath: saved.audioFilePath,
                    transcriptFilePath: saved.transcriptFilePath,
                    markdownFilePath: meeting == nil ? nil : transcriptMarkdownURL(for: audioURL).path,
                    recordedAt: saved.recordedAt,
                    durationSeconds: saved.durationSeconds,
                    calendarEvent: meeting?.recorderCalendarEvent,
                    speakerState: saved.speakerState,
                    speakers: saved.speakers,
                    speakerSegments: saved.speakerSegments
                )
                writes.append(RecordingFileWrite(url: transcriptReadyURL(for: audioURL), data: try JSONEncoder().encode(receipt)))
            }
            // Without a meeting its files go, together with the new receipt.
            let removals = meeting == nil ? [transcriptDocumentURL(for: audioURL), transcriptMarkdownURL(for: audioURL)] : []
            try writeRecordingFilesTransactionally(writes, removing: removals)
        } catch {
            logger.error("Failed to change the meeting of a recording: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
            loadRecordings()
            return false
        }
        loadRecordings()
        if let saved {
            queueSpeakerFileRefresh(SpeakerFileRefresh(
                recordingID: saved.recordingID,
                title: audioURL.deletingPathExtension().lastPathComponent,
                announces: true
            ))
        }
        return true
    }

    #if DEBUG
    /// Runs once a refresh found the recording's audio and before it writes, for tests.
    var audioLookupFinishedForTesting: (@MainActor () async -> Void)?

    /// Waits until the files of every changed recording are written again, for tests.
    func waitForSpeakerTranscriptFiles() async {
        while let task = speakerFileRefreshTask { await task.value }
    }
    #endif

    private func refreshSpeakerFiles(_ refresh: SpeakerFileRefresh) async {
        let recordingID = refresh.recordingID
        let title = refresh.title
        let announces = refresh.announces
        // A transcript that is being made, or a completion that waits for its
        // speakers, writes the files and announces itself. If it fails, the
        // refresh runs afterwards.
        func isBusy(_ audioURL: URL?) -> Bool {
            guard recordingsAwaitingSpeakers[recordingID] != nil || audioURL.map({ isTranscribing(audioURL: $0) }) == true else {
                return false
            }
            if let index = deferredSpeakerFileRefreshes.firstIndex(where: { $0.recordingID == recordingID }) {
                deferredSpeakerFileRefreshes[index].merge(refresh)
            } else {
                deferredSpeakerFileRefreshes.append(refresh)
            }
            return true
        }
        guard !isBusy(nil) else { return }
        let directories = recorderService.recordingsDirectories
        // A transcript from History also reaches the files of a recording whose audio is gone.
        let allowsMissingAudio = refresh.historyTranscript != nil
        let audioURL = await Task.detached(priority: .utility) {
            AudioRecorderViewModel.audioURL(
                ofRecordingID: recordingID, title: title, in: directories, allowsMissingAudio: allowsMissingAudio
            )
        }.value
        guard let audioURL, !isBusy(audioURL) else { return }
        #if DEBUG
        await audioLookupFinishedForTesting?()
        #endif
        if let historyTranscript = refresh.historyTranscript,
           await saveHistoryTranscript(historyTranscript, ofRecordingID: recordingID, besideAudio: audioURL) {
            return
        }
        guard let saved = savedCompletion(forAudio: audioURL), saved.recordingID == recordingID else { return }
        let payload = await addingRecorderSpeakers?(saved, false) ?? saved
        guard !isBusy(audioURL),
              let current = savedCompletion(forAudio: audioURL), current.completionID == saved.completionID,
              current.calendarEvent == saved.calendarEvent else { return }
        let written = writeSpeakerTranscriptFiles(payload)
        if written == .written { loadRecordings() }
        // A file that could not be written shows its error. A changed meeting is saved
        // all the same and goes out: receivers take the speakers from the event.
        guard written == .written || announces else { return }
        // Each change is a delivery of its own, so a receiver can keep the newest.
        EventBus.shared.emit(.recorderTranscriptUpdated(RecorderTranscriptReadyPayload(
            recordingID: payload.recordingID,
            text: payload.text,
            audioFilePath: payload.audioFilePath,
            transcriptFilePath: payload.transcriptFilePath,
            markdownFilePath: payload.markdownFilePath,
            recordedAt: payload.recordedAt,
            durationSeconds: payload.durationSeconds,
            calendarEvent: payload.calendarEvent,
            speakerState: payload.speakerState,
            speakers: payload.speakers,
            speakerSegments: payload.speakerSegments
        )))
    }

    private func resumeDeferredSpeakerFileRefreshes() {
        guard !deferredSpeakerFileRefreshes.isEmpty else { return }
        let deferred = deferredSpeakerFileRefreshes
        deferredSpeakerFileRefreshes.removeAll()
        for refresh in deferred {
            queueSpeakerFileRefresh(refresh)
        }
    }

    /// Writes `transcript` as the recording's completion and announces it like
    /// `announce`, with the speakers History holds for it. Returns false, leaving the
    /// files as they are, when the receipt already has the text, the Recorder saved
    /// a newer transcript meanwhile, or the files beside the recording are gone.
    private func saveHistoryTranscript(
        _ transcript: HistoryTranscript,
        ofRecordingID recordingID: UUID,
        besideAudio audioURL: URL
    ) async -> Bool {
        guard let saved = savedReceipt(besideAudio: audioURL), saved.recordingID == recordingID,
              (historyCompletionRequestTimes[saved.completionID] ?? saved.completedAt) <= transcript.requestedAt
        else { return false }
        // The version chosen last is already the completion. A version chosen before
        // it that comes back from waiting must not replace it.
        guard saved.text != transcript.text else {
            historyCompletionRequestTimes[saved.completionID] = transcript.requestedAt
            return false
        }
        // The meeting saved beside the recording stays, as for a new transcription in the Recorder,
        // and so does the start saved with its ID.
        let calendarEvent = loadTranscriptDocument(for: audioURL)?.calendarEvent
        let savedStart = (try? recordingIdentity(for: audioURL))?.startedAt
        // The audio's own length, as the Recorder list takes it, else the receipt's.
        // Reading audio that is only in iCloud Drive would block until it is downloaded.
        let isAudioLocal = fileDownloader.isLocal(audioURL)
        let audioDuration = isAudioLocal ? Self.audioDuration(for: audioURL) : 0
        let recordedAt = Self.recordingStart(
            ofAudio: audioURL,
            saved: savedStart,
            receipt: saved.recordedAt,
            duration: audioDuration > 0 ? audioDuration : saved.durationSeconds ?? 0
        )
        // A start the receipt kept goes back into the ID file, as in saveTranscript, unless
        // audio in iCloud Drive could still tell an earlier one by a length nothing else has.
        let isLengthPending = !isAudioLocal && (saved.durationSeconds ?? 0) <= 0
        let startedAt = savedStart ?? (recordedAt == saved.recordedAt && !isLengthPending ? recordedAt : nil)
        let payload = RecorderTranscriptReadyPayload(
            recordingID: recordingID,
            text: transcript.text,
            audioFilePath: audioURL.path,
            transcriptFilePath: transcriptURL(for: audioURL).path,
            markdownFilePath: calendarEvent == nil ? nil : transcriptMarkdownURL(for: audioURL).path,
            recordedAt: recordedAt,
            durationSeconds: saved.durationSeconds,
            calendarEvent: calendarEvent?.recorderCalendarEvent
        )
        do {
            defer { recorderTranscriptGeneration &+= 1 }
            try writeCompletion(
                payload,
                startedAt: startedAt,
                calendarEvent: calendarEvent,
                timestamps: transcript.timestamps,
                besideAudio: audioURL
            )
        } catch {
            logger.error("Failed to save a transcript made again in History: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
            return true
        }
        historyCompletionRequestTimes[payload.completionID] = transcript.requestedAt
        loadRecordings()
        let withSpeakers = await addingRecorderSpeakers?(payload, false) ?? payload
        // A newer transcript saved meanwhile has files of its own.
        guard let current = savedReceipt(besideAudio: audioURL), current.completionID == payload.completionID else {
            EventBus.shared.emit(.recorderTranscriptReady(withSpeakers))
            return true
        }
        // The meeting may have been changed meanwhile; the receipt has the current one.
        let announced = withSpeakers.withMeeting(of: current)
        if writeSpeakerTranscriptFiles(announced) == .written { loadRecordings() }
        EventBus.shared.emit(.recorderTranscriptReady(announced))
        return true
    }

    /// The receipt beside the recording as saved, also when its audio is gone.
    private func savedReceipt(besideAudio audioURL: URL) -> RecorderTranscriptReadyPayload? {
        guard let data = try? Data(contentsOf: transcriptReadyURL(for: audioURL)) else { return nil }
        return try? JSONDecoder().decode(RecorderTranscriptReadyPayload.self, from: data)
    }

    private func isTranscribing(audioURL: URL) -> Bool {
        let path = audioURL.resolvingSymlinksInPath().path
        return retranscribingRecordingURL?.resolvingSymlinksInPath().path == path
            || pendingTranscriptions.contains { $0.url.path == path }
    }

    /// The completion saved beside the recording, or nil when it has none.
    private func savedCompletion(forAudio audioURL: URL) -> RecorderTranscriptReadyPayload? {
        try? readRecorderTranscriptCompletion(receiptURL: transcriptReadyURL(for: audioURL.resolvingSymlinksInPath()))
    }

    private enum SpeakerFileWrite {
        case unchanged, written, failed
    }

    /// Writes `<recording>.txt` and, for a calendar recording, `<recording>.transcript.md`
    /// with the speakers of `payload`, a paragraph per turn, or without speakers with
    /// its text, which History's edits replace. Speakers that are being detected keep
    /// the files as they are. The receipt and `<recording>.transcript.json` keep the
    /// engine's text. A failed write leaves the files as they were and shows its error.
    private func writeSpeakerTranscriptFiles(_ payload: RecorderTranscriptReadyPayload) -> SpeakerFileWrite {
        let speakerText = RecorderSpeakerTranscriptText(payload)
        guard speakerText != nil || payload.speakerState != SpeakerTranscriptState.pending.rawValue else {
            return .unchanged
        }
        let audioURL = URL(fileURLWithPath: payload.audioFilePath)
        let plainText = speakerText?.plainText ?? payload.text
        var writes = [RecordingFileWrite(url: transcriptURL(for: audioURL), data: Data(plainText.utf8))]
        if let document = loadTranscriptDocument(for: audioURL) {
            let markdown = RecordingTranscriptMarkdownRenderer.render(RecordingTranscriptDocument(
                schemaVersion: document.schemaVersion,
                text: speakerText?.markdown ?? payload.text,
                calendarEvent: document.calendarEvent
            ))
            writes.append(RecordingFileWrite(url: transcriptMarkdownURL(for: audioURL), data: Data(markdown.utf8)))
        }
        let changed = writes.filter { (try? Data(contentsOf: $0.url)) != $0.data }
        guard !changed.isEmpty else { return .unchanged }
        defer { recorderTranscriptGeneration &+= 1 }
        do {
            try writeRecordingFilesTransactionally(changed)
            return .written
        } catch {
            logger.error("Failed to write the speakers into the transcript files: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
            return .failed
        }
    }

    private func loadTranscriptDocument(for audioURL: URL) -> RecordingTranscriptDocument? {
        guard let data = try? Data(contentsOf: transcriptDocumentURL(for: audioURL)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RecordingTranscriptDocument.self, from: data)
    }

    /// Saves the transcript without emitting its completion, which is returned.
    /// `result` adds its word timestamps next to the recording.
    private func savingTranscript(
        _ text: String,
        for audioURL: URL,
        request: FinalTranscriptionRequest,
        result: TranscriptionResult? = nil
    ) -> (FinalTranscriptionOutcome, RecorderTranscriptReadyPayload?) {
        // The word timestamps are extra: the transcript is saved without them when
        // they cannot be written.
        var timestamps: Data?
        if let result {
            do {
                timestamps = try TranscriptTimestampsFile.data(
                    text: text,
                    result: result,
                    model: modelManager.resolvedModelId(
                        engineOverrideId: request.providerId,
                        cloudModelOverride: request.modelOverrideId
                    )
                )
            } catch {
                logger.error("Failed to encode word timestamps: \(error.localizedDescription, privacy: .public)")
            }
        }
        do {
            let payload = try saveTranscript(
                text,
                for: audioURL,
                calendarEvent: request.calendarEvent,
                timestamps: timestamps,
                recordingID: request.recordingID
            )
            let path = audioURL.resolvingSymlinksInPath().path
            if unsavedRecordingIDs[path] != nil { unsavedRecordingIDs[path] = nil }
            return (.transcriptSaved(recordingID: payload.recordingID), payload)
        } catch {
            logger.error("Failed to save transcript: \(error.localizedDescription)")
            let failure = makeTranscriptionFailure(
                phase: .savingTranscript,
                providerError: error.localizedDescription,
                request: request
            )
            let recordedFailure = saveTranscriptionFailure(failure, for: audioURL)
            errorMessage = recorderTranscriptionFailureAPISummary(recordedFailure)
            return (.failed(recordedFailure), nil)
        }
    }

    private func transcriptionFailureURL(for audioURL: URL) -> URL {
        audioURL.appendingPathExtension("transcription-failure.json")
    }

    private func transcriptionFailureKey(for audioURL: URL) -> String {
        audioURL.resolvingSymlinksInPath().path
    }

    private func makeTranscriptionFailure(
        phase: RecordingTranscriptionFailure.Phase,
        providerError: String,
        request: FinalTranscriptionRequest
    ) -> RecordingTranscriptionFailure {
        RecordingTranscriptionFailure(
            phase: phase,
            providerError: providerError,
            engineName: request.providerId.flatMap { providerId in
                PluginManager.shared?.transcriptionEngine(for: providerId)?.providerDisplayName
            },
            modelName: modelManager.resolvedModelDisplayName(
                engineOverrideId: request.providerId,
                cloudModelOverride: request.modelOverrideId
            ),
            failedAt: Date()
        )
    }

    @discardableResult
    private func saveTranscriptionFailure(
        _ failure: RecordingTranscriptionFailure,
        for audioURL: URL
    ) -> RecordingTranscriptionFailure {
        let url = transcriptionFailureURL(for: audioURL)
        let key = transcriptionFailureKey(for: audioURL)
        do {
            let data = try JSONEncoder().encode(failure)
            try data.write(to: url, options: .atomic)
            transientTranscriptionFailures.removeValue(forKey: key)
            return failure
        } catch {
            logger.error("Failed to save recorder transcription failure: \(error.localizedDescription)")
            let surfacedFailure = RecordingTranscriptionFailure(
                phase: failure.phase,
                providerError: String(
                    format: String(localized: "recorder.failureMetadataSaveError"),
                    failure.providerError,
                    error.localizedDescription
                ),
                engineName: failure.engineName,
                modelName: failure.modelName,
                failedAt: failure.failedAt
            )
            transientTranscriptionFailures[key] = surfacedFailure
            return surfacedFailure
        }
    }

    private func loadTranscriptionFailure(for audioURL: URL) -> RecordingTranscriptionFailure? {
        let url = transcriptionFailureURL(for: audioURL)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RecordingTranscriptionFailure.self, from: data)
    }

    private func clearTranscriptionFailure(for audioURL: URL) {
        transientTranscriptionFailures.removeValue(forKey: transcriptionFailureKey(for: audioURL))
        try? FileManager.default.removeItem(at: transcriptionFailureURL(for: audioURL))
    }

    private func recorderTranscriptionFailureAPISummary(_ failure: RecordingTranscriptionFailure) -> String {
        String(
            format: String(localized: "recorder.transcriptionFailureAPISummary"),
            failure.phase.displayName,
            failure.providerError
        )
    }
}

#if DEBUG
extension AudioRecorderViewModel {
    /// The audio samples each queued transcription holds while it waits, for tests.
    var queuedFinalTranscriptionSampleCounts: [Int] {
        finalTranscriptionJobs.map { job in
            let capturedSampleCount = if case .capturedAudio(let samples) = job.audio { samples.count } else { 0 }
            return job.request.buffer.count + capturedSampleCount
        }
    }

    /// Screenshot fixture: a meeting is recorded while the two meetings before it
    /// wait for their transcripts.
    func prepareScreenshotQueueFixture() {
        guard AppConstants.isScreenshotAutomation else { return }
        let directory = recorderService.recordingsDirectory
        let now = AppConstants.screenshotFixtureReferenceDate
        func recording(_ name: String, minutesAgo: Double, duration: TimeInterval, transcript: String? = nil) -> RecordingItem {
            RecordingItem(
                url: directory.appendingPathComponent(name),
                date: now.addingTimeInterval(-minutesAgo * 60),
                duration: duration,
                fileSize: Int64(duration * 32_000),
                transcript: transcript,
                transcriptionFailure: nil
            )
        }
        let designReview = recording("Design Review.wav", minutesAgo: 13, duration: 1_846)
        let customerCall = recording("Customer Call.wav", minutesAgo: 62, duration: 2_874)
        let standup = recording(
            "Team Standup.wav", minutesAgo: 150, duration: 912,
            transcript: "Quick round: the release branch is ready, QA starts tomorrow."
        )

        // The fixture list replaces the folder's contents.
        recordingsLoadTask?.cancel()
        recordingsLoadGeneration += 1
        hasRequestedInitialRecordingsLoad = true
        recordings = [designReview, customerCall, standup]
        pendingTranscriptions = [
            PendingTranscription(id: UUID(), url: customerCall.url.resolvingSymlinksInPath(), status: .transcribing),
            PendingTranscription(id: UUID(), url: designReview.url.resolvingSymlinksInPath(), status: .waiting)
        ]
        isTranscribing = true
        systemAudioEnabled = true
        // After the recorder service's first values, which would reset these.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            state = .recording
            duration = 754
            micLevel = 0.3
            systemLevel = 0.45
            deferredLivePreviewGeneration = recordingGeneration
        }
    }
}
#endif

private extension RecorderTranscriptReadyPayload {
    /// This completion with the meeting `receipt` names, and the Markdown that comes with it.
    func withMeeting(of receipt: RecorderTranscriptReadyPayload) -> RecorderTranscriptReadyPayload {
        guard receipt.calendarEvent != calendarEvent || receipt.markdownFilePath != markdownFilePath else { return self }
        return RecorderTranscriptReadyPayload(
            recordingID: recordingID,
            completionID: completionID,
            completedAt: completedAt,
            text: text,
            audioFilePath: audioFilePath,
            transcriptFilePath: transcriptFilePath,
            markdownFilePath: receipt.markdownFilePath,
            recordedAt: recordedAt,
            durationSeconds: durationSeconds,
            calendarEvent: receipt.calendarEvent,
            speakerState: speakerState,
            speakers: speakers,
            speakerSegments: speakerSegments
        )
    }
}

private extension CalendarMeetingTranscriptMetadata {
    var recorderCalendarEvent: RecorderCalendarEvent {
        func participant(_ participant: CalendarMeetingParticipant) -> RecorderCalendarParticipant {
            RecorderCalendarParticipant(
                name: participant.name,
                email: participant.emailAddress,
                status: participant.status.rawValue,
                isCurrentUser: participant.isCurrentUser
            )
        }
        return RecorderCalendarEvent(
            title: title,
            start: startDate,
            end: endDate,
            location: location,
            organizer: organizer.map(participant),
            attendees: attendees.map(participant)
        )
    }
}

/// The Recorder's input levels, observed by its level meters.
final class RecorderInputLevels: ObservableObject {
    @Published private(set) var mic: Float = 0
    @Published private(set) var system: Float = 0

    func update(mic: Float, system: Float) {
        if self.mic != mic { self.mic = mic }
        if self.system != system { self.system = system }
    }
}
