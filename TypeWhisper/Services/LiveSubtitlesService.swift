@preconcurrency import AVFoundation
import Combine
import Foundation
import NaturalLanguage
import os
import ScreenCaptureKit
import TypeWhisperPluginSDK
#if canImport(Translation)
import Translation
#endif

private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "LiveSubtitles")

// MARK: - Utterance segmentation

/// Splits a 16 kHz system audio stream into utterances at pauses.
///
/// Each utterance goes to the engine as its own short transcription, so a line is
/// final once the speaker pauses and no session grows over a long call. Speech is
/// told from quiet by an adaptive floor: the quietest frame of each second, over the
/// last ten seconds, at the 20th percentile. Inter-word gaps keep that floor low
/// during long speech, so the threshold does not climb with the voice.
struct SubtitleUtteranceSegmenter {
    struct Configuration {
        var sampleRate: Double = 16_000
        var frameDuration: TimeInterval = 0.02
        /// Voiced audio needed before an utterance starts.
        var onsetDuration: TimeInterval = 0.12
        /// Quiet that ends an utterance.
        var hangoverDuration: TimeInterval = 0.6
        /// Shorter quiet that ends a longer utterance, so a line ends at a sentence
        /// break instead of being cut at the longest utterance: (utterance length, quiet).
        var shorterHangovers: [(after: TimeInterval, quiet: TimeInterval)] = [(4, 0.3), (8, 0.2)]
        /// Longest utterance; longer speech is cut and continues in the next one.
        var maxUtteranceDuration: TimeInterval = 12
        /// Audio kept from before the onset, so the first syllable is not cut.
        var prerollDuration: TimeInterval = 0.3
        var floorWindowSeconds = 10
        var floorPercentile = 0.2
        var floorMultiplier: Float = 4
        var minimumThreshold: Float = 0.005
        var maximumThreshold: Float = 0.05

        var frameLength: Int { max(1, Int((sampleRate * frameDuration).rounded())) }
        func frames(for duration: TimeInterval) -> Int { max(1, Int((duration / frameDuration).rounded())) }
    }

    enum Event: Equatable {
        /// An utterance starts with this audio, which includes the preroll.
        case started([Float])
        /// More audio of the running utterance.
        case audio([Float])
        /// The running utterance ended; `speechDuration` is its voiced time.
        case ended(speechDuration: TimeInterval)
    }

    let configuration: Configuration
    private var pending: [Float] = []
    private var prerollFrames: [[Float]] = []
    private var voicedRun = 0
    private var inUtterance = false
    private var utteranceFrames = 0
    private var silentRun = 0
    private var voicedFrames = 0
    /// Frames since an utterance was cut at its longest length, while speech may still
    /// continue; nil after a pause ended an utterance.
    private var framesSinceCut: Int?
    private var secondMinimum: Float = .greatestFiniteMagnitude
    private var framesInSecond = 0
    private var secondMinima: [Float] = []
    private(set) var threshold: Float

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.threshold = configuration.minimumThreshold
    }

    var isInUtterance: Bool { inUtterance }

    mutating func process(_ samples: [Float]) -> [Event] {
        pending.append(contentsOf: samples)
        let frameLength = configuration.frameLength
        var events: [Event] = []
        var start = 0
        while pending.count - start >= frameLength {
            let frame = Array(pending[start..<(start + frameLength)])
            start += frameLength
            process(frame: frame, into: &events)
        }
        pending.removeFirst(start)
        return Self.coalesced(events)
    }

    /// Ends a running utterance, for example when listening stops.
    mutating func flush() -> [Event] {
        var events: [Event] = []
        if inUtterance {
            if !pending.isEmpty { events.append(.audio(pending)) }
            events.append(.ended(speechDuration: Double(voicedFrames) * configuration.frameDuration))
        }
        pending.removeAll()
        resetUtterance()
        framesSinceCut = nil
        return Self.coalesced(events)
    }

    private mutating func process(frame: [Float], into events: inout [Event]) {
        let rms = Self.rms(frame)
        updateFloor(with: rms)
        let voiced = rms >= threshold

        if inUtterance {
            events.append(.audio(frame))
            utteranceFrames += 1
            if voiced {
                silentRun = 0
                voicedFrames += 1
            } else {
                silentRun += 1
            }
            let speech = Double(voicedFrames) * configuration.frameDuration
            if silentRun >= configuration.frames(for: hangover) {
                events.append(.ended(speechDuration: speech))
                resetUtterance()
            } else if utteranceFrames >= configuration.frames(for: configuration.maxUtteranceDuration) {
                events.append(.ended(speechDuration: speech))
                resetUtterance()
                framesSinceCut = 0
            }
            return
        }

        prerollFrames.append(frame)
        if prerollFrames.count > configuration.frames(for: configuration.prerollDuration) {
            prerollFrames.removeFirst()
        }
        voicedRun = voiced ? voicedRun + 1 : 0
        // Speech that runs on over a cut continues in the next utterance right away, so a
        // tail shorter than the onset is not lost. After a pause the onset applies again.
        var continuesAfterCut = false
        if let cutFrames = framesSinceCut {
            if voiced {
                continuesAfterCut = true
            } else if cutFrames + 1 >= configuration.frames(for: shortestHangover) {
                framesSinceCut = nil
            } else {
                framesSinceCut = cutFrames + 1
            }
        }
        if continuesAfterCut || voicedRun >= configuration.frames(for: configuration.onsetDuration) {
            framesSinceCut = nil
            let audio = prerollFrames.flatMap { $0 }
            events.append(.started(audio))
            inUtterance = true
            utteranceFrames = prerollFrames.count
            voicedFrames = voicedRun
            silentRun = 0
            prerollFrames.removeAll()
            voicedRun = 0
        }
    }

    /// The shortest quiet that can end an utterance.
    private var shortestHangover: TimeInterval {
        configuration.shorterHangovers.map(\.quiet).reduce(configuration.hangoverDuration, min)
    }

    /// The quiet that ends the running utterance at its current length.
    private var hangover: TimeInterval {
        let length = Double(utteranceFrames) * configuration.frameDuration
        return configuration.shorterHangovers
            .filter { length >= $0.after }
            .map(\.quiet)
            .min() ?? configuration.hangoverDuration
    }

    private mutating func resetUtterance() {
        inUtterance = false
        utteranceFrames = 0
        silentRun = 0
        voicedFrames = 0
        voicedRun = 0
        prerollFrames.removeAll()
    }

    private mutating func updateFloor(with rms: Float) {
        secondMinimum = min(secondMinimum, rms)
        framesInSecond += 1
        guard framesInSecond >= configuration.frames(for: 1) else { return }
        secondMinima.append(secondMinimum)
        if secondMinima.count > configuration.floorWindowSeconds {
            secondMinima.removeFirst()
        }
        secondMinimum = .greatestFiniteMagnitude
        framesInSecond = 0
        let sorted = secondMinima.sorted()
        let index = min(sorted.count - 1, Int(Double(sorted.count - 1) * configuration.floorPercentile))
        let floor = sorted[index]
        threshold = min(configuration.maximumThreshold, max(configuration.minimumThreshold, floor * configuration.floorMultiplier))
    }

    static func rms(_ frame: [Float]) -> Float {
        guard !frame.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in frame { sum += sample * sample }
        return (sum / Float(frame.count)).squareRoot()
    }

    /// Joins neighbouring audio events, so a caller gets one chunk per call.
    private static func coalesced(_ events: [Event]) -> [Event] {
        var result: [Event] = []
        for event in events {
            if case .audio(let more) = event, let last = result.last {
                switch last {
                case .audio(let earlier):
                    result[result.count - 1] = .audio(earlier + more)
                    continue
                case .started(let earlier):
                    result[result.count - 1] = .started(earlier + more)
                    continue
                case .ended:
                    break
                }
            }
            result.append(event)
        }
        return result
    }
}

// MARK: - Lines and languages

struct LiveSubtitleLine: Identifiable, Equatable {
    let id: Int
    var original: String
    var translation: String?
    var isFinal: Bool
    var updatedAt: Date
    /// Language the line was heard in, when known.
    var sourceLanguage: String? = nil
}

enum LiveSubtitleLanguages {
    /// Stored target value that turns translation off.
    static let noTranslation = "none"

    /// The language subtitles are translated into, or nil when they are not translated.
    static func targetLanguage(storedValue: String?, systemLanguage: String?) -> String? {
        guard let storedValue, !storedValue.isEmpty else {
            return baseCode(systemLanguage)
        }
        if storedValue == noTranslation { return nil }
        return baseCode(storedValue)
    }

    /// Whether text in `source` needs translating into `target`.
    static func needsTranslation(source: String?, target: String?) -> Bool {
        guard let target = baseCode(target) else { return false }
        guard let source = baseCode(source) else { return true }
        return source != target
    }

    static func baseCode(_ code: String?) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else { return nil }
        let language = Locale.Language(identifier: code)
        if let base = language.languageCode?.identifier, !base.isEmpty {
            // Chinese keeps its script, Apple Translation tells them apart.
            if base == "zh", let script = language.script?.identifier {
                return "zh-\(script)"
            }
            return base.lowercased()
        }
        return code.lowercased()
    }

    /// The dominant language of `text`, for engines that report none.
    static func detectedLanguage(of text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage,
              let hypothesis = recognizer.languageHypotheses(withMaximum: 1)[language],
              hypothesis >= 0.6 else { return nil }
        return language.rawValue
    }

    /// Whether a final text is worth a line: engines return punctuation or filler for noise.
    static func isMeaningful(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
    }
}

// MARK: - System audio

/// Captures the audio other apps play, at 16 kHz mono, without TypeWhisper's own sound.
final class LiveSubtitlesSystemAudioListener: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum ListenerError: LocalizedError {
        case permissionMissing

        var errorDescription: String? {
            String(localized: "liveSubtitles.error.permission")
        }
    }

    private let continuation: AsyncStream<[Float]>.Continuation
    private let onStop: @Sendable (Error) -> Void
    private var stream: SCStream?
    /// Only touched on the sample handler queue.
    private var transcriptionPhase = 0
    private let queue = DispatchQueue(label: "com.typewhisper.live-subtitles.system-audio", qos: .userInteractive)

    init(continuation: AsyncStream<[Float]>.Continuation, onStop: @escaping @Sendable (Error) -> Void) {
        self.continuation = continuation
        self.onStop = onStop
    }

    func start() async throws {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw ListenerError.permissionMissing
        }
        guard let display = content.displays.first else { throw ListenerError.permissionMissing }

        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.sampleRate = 48_000
        config.channelCount = 2

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
        continuation.finish()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        do {
            let result = try SystemAudioSampleProcessor.process(sampleBuffer, transcriptionPhase: transcriptionPhase)
            transcriptionPhase = result.nextTranscriptionPhase
            if !result.transcriptionSamples.isEmpty {
                continuation.yield(result.transcriptionSamples)
            }
        } catch {
            logger.error("Live subtitles could not read system audio: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        logger.error("Live subtitles system audio stopped: \(error.localizedDescription, privacy: .public)")
        continuation.finish()
        onStop(error)
    }
}

// MARK: - Translation

/// Translates subtitle lines on the device.
///
/// On macOS 26 a session per installed language pair stays open, which takes tens of
/// milliseconds per line. Otherwise, or for a pair that is not installed, lines go
/// through a `TranslationService`, which can download the pair. Subtitles run their
/// own service: the app's shared one cancels a running request when another comes
/// in, so subtitles and translation workflows would cancel each other.
@MainActor
protocol LiveSubtitlesTranslating: AnyObject {
    func canTranslateDrafts(source: String?, target: String) async -> Bool
    func translate(_ text: String, source: String?, target: String) async -> String?
    /// Why the managed settings refused the last translation, if they did.
    var translationRefusal: String? { get }
    func reset()
}

extension LiveSubtitlesTranslating {
    var translationRefusal: String? { nil }
}

@MainActor
final class LiveSubtitlesTranslator: LiveSubtitlesTranslating {
    private var ownTranslationService: AnyObject?
    private var fastSessions: [String: AnyObject] = [:]
    private var lastFastTranslation: Task<Result<String, Error>, Never>?
    /// The app's service cancels a running request when a new one comes in, so lines wait their turn.
    private var lastServiceTranslation: Task<String?, Never>?
    /// Every service request not finished yet, so a reset can cancel the running one too.
    private var serviceTasks: [UUID: Task<String?, Never>] = [:]
    /// The same for requests to the fast sessions.
    private var fastTasks: [UUID: Task<Result<String, Error>, Never>] = [:]
    /// Advances with every reset; queued requests of an earlier run then skip their turn.
    private var queueEpoch = 0
    private(set) var translationRefusal: String?

    /// - Parameter translationService: a `TranslationService` to use instead of the own one (tests).
    init(translationService: AnyObject? = nil) {
        self.ownTranslationService = translationService
    }

    #if canImport(Translation)
    /// The subtitles' own translation service, hosted on first use.
    @available(macOS 15, *)
    private var translationService: TranslationService {
        if let service = ownTranslationService as? TranslationService { return service }
        let service = TranslationService()
        TranslationService.hostService?(service)
        ownTranslationService = service
        return service
    }
    #endif

    /// Whether drafts can be translated as they grow; only the open session is fast enough.
    func canTranslateDrafts(source: String?, target: String) async -> Bool {
        guard let source else { return false }
        return await fastSession(source: source, target: target) != nil
    }

    func translate(_ text: String, source: String?, target: String) async -> String? {
        #if canImport(Translation)
        let epoch = queueEpoch
        if let source, #available(macOS 26, *),
           let session = await fastSession(source: source, target: target) as? TranslationSession {
            switch await translateInOrder(text, with: session, epoch: epoch) {
            case .success(let response):
                guard queueEpoch == epoch else { return nil }
                translationRefusal = nil
                return response
            case .failure(let error):
                guard queueEpoch == epoch else { return nil }
                logger.info("Live subtitles fast translation failed, using the app service: \(error.localizedDescription, privacy: .public)")
                fastSessions[Self.pairKey(source, target)] = nil
            }
        }
        // Subtitles stopped while this line waited for the fast session.
        guard queueEpoch == epoch else { return nil }
        if #available(macOS 15, *) {
            let service = translationService
            let previous = lastServiceTranslation
            let task = Task<String?, Never> { [weak self] in
                _ = await previous?.value
                guard !Task.isCancelled, let self, self.queueEpoch == epoch else { return nil }
                // Strict, so a stop that cancels the request ends it instead of retrying via English.
                do {
                    let translated = try await service.translate(
                        text: text,
                        to: Locale.Language(identifier: target),
                        source: source.map { Locale.Language(identifier: $0) },
                        strict: true
                    )
                    guard self.queueEpoch == epoch else { return nil }
                    self.translationRefusal = nil
                    return translated == text ? nil : translated
                } catch {
                    guard self.queueEpoch == epoch else { return nil }
                    self.translationRefusal = (error as? ManagedPolicyRefusal)?.reason
                    return nil
                }
            }
            let taskId = UUID()
            lastServiceTranslation = task
            serviceTasks[taskId] = task
            defer { serviceTasks[taskId] = nil }
            return await task.value
        }
        #endif
        return nil
    }

    /// Drops open sessions and queued requests of a run that ended.
    func reset() {
        fastSessions.removeAll()
        queueEpoch += 1
        translationRefusal = nil
        lastFastTranslation = nil
        serviceTasks.values.forEach { $0.cancel() }
        serviceTasks.removeAll()
        fastTasks.values.forEach { $0.cancel() }
        fastTasks.removeAll()
        lastServiceTranslation = nil
        #if canImport(Translation)
        // A request can wait for download approval; end it and its host's foreground state now.
        if #available(macOS 15, *), let service = ownTranslationService as? TranslationService {
            service.cancelAll(reason: "live subtitles stopped")
        }
        #endif
    }

    private func fastSession(source: String, target: String) async -> AnyObject? {
        #if canImport(Translation)
        guard #available(macOS 26, *) else { return nil }
        let key = Self.pairKey(source, target)
        if let session = fastSessions[key] { return session }
        let sourceLanguage = Locale.Language(identifier: source)
        let targetLanguage = Locale.Language(identifier: target)
        let status = await LanguageAvailability().status(from: sourceLanguage, to: targetLanguage)
        guard status == .installed else { return nil }
        let session = TranslationSession(installedSource: sourceLanguage, target: targetLanguage)
        fastSessions[key] = session
        return session
        #else
        return nil
        #endif
    }

    #if canImport(Translation)
    /// Runs fast translations one after another. A session is not `Sendable`, and nothing
    /// says it takes overlapping requests, so a draft and a final line never share it at once.
    @available(macOS 26, *)
    private func translateInOrder(_ text: String, with session: TranslationSession, epoch: Int) async -> Result<String, Error> {
        let previous = lastFastTranslation
        nonisolated(unsafe) let session = session
        let task = Task<Result<String, Error>, Never> { [weak self] in
            _ = await previous?.value
            guard let self, self.queueEpoch == epoch else { return .failure(CancellationError()) }
            do {
                return .success(try await session.translate(text).targetText)
            } catch {
                return .failure(error)
            }
        }
        let taskId = UUID()
        lastFastTranslation = task
        fastTasks[taskId] = task
        defer { fastTasks[taskId] = nil }
        return await task.value
    }
    #endif

    private static func pairKey(_ source: String, _ target: String) -> String { "\(source)>\(target)" }
}

// MARK: - Service

/// Shows what other apps play, such as the other side of a call, as live subtitles in
/// the user's language. Nothing it hears is saved.
@MainActor
final class LiveSubtitlesService: ObservableObject {
    enum State: Equatable {
        case idle
        case starting
        case listening
        case failed(String)
    }

    enum Trigger: Equatable {
        case manual
        case recorder
    }

    nonisolated(unsafe) static var _shared: LiveSubtitlesService?
    static var shared: LiveSubtitlesService? { _shared }

    /// Finished lines kept for the panel.
    static let keptLineCount = 20

    @Published private(set) var state: State = .idle
    @Published private(set) var lines: [LiveSubtitleLine] = []
    @Published private(set) var draft: LiveSubtitleLine?
    /// Why the last line could not be transcribed. Subtitles keep running; the next line clears it.
    @Published private(set) var lineFailure: String?
    /// Why the managed settings refuse to translate the lines, if they do.
    @Published private(set) var translationRefusal: String?

    @Published var startsWithRecorder: Bool {
        didSet { defaults.set(startsWithRecorder, forKey: UserDefaultsKeys.liveSubtitlesStartWithRecorder) }
    }
    /// Language code, `LiveSubtitleLanguages.noTranslation`, or nil for the system language.
    @Published var targetLanguageSetting: String? {
        didSet {
            defaults.set(targetLanguageSetting, forKey: UserDefaultsKeys.liveSubtitlesTargetLanguage)
            if targetLanguageSetting != oldValue { targetLanguageChanged() }
        }
    }
    /// Language code the others speak, or nil to let the engine detect it.
    @Published var spokenLanguage: String? {
        didSet { defaults.set(spokenLanguage, forKey: UserDefaultsKeys.liveSubtitlesSpokenLanguage) }
    }
    /// Engine id, or nil for the default engine.
    @Published var engineChoice: String? {
        didSet { defaults.set(engineChoice, forKey: UserDefaultsKeys.liveSubtitlesEngine) }
    }
    @Published var textSize: LiveSubtitlesTextSize {
        didSet { defaults.set(textSize.rawValue, forKey: UserDefaultsKeys.liveSubtitlesTextSize) }
    }
    @Published var highContrast: Bool {
        didSet { defaults.set(highContrast, forKey: UserDefaultsKeys.liveSubtitlesHighContrast) }
    }
    @Published var showsOriginal: Bool {
        didSet { defaults.set(showsOriginal, forKey: UserDefaultsKeys.liveSubtitlesShowOriginal) }
    }

    private(set) var trigger: Trigger?

    private let modelManager: ModelManagerService
    private let translator: any LiveSubtitlesTranslating
    private let defaults: UserDefaults
    private let systemLanguage: () -> String?
    private var listener: LiveSubtitlesSystemAudioListener?
    private var pipelineTask: Task<Void, Never>?
    /// The utterance that receives audio now.
    private var utterance: UtteranceWorker?
    /// Every utterance still transcribing, so a stop or failure can cancel all of them.
    private var workers: [Int: UtteranceWorker] = [:]
    /// Only the newest utterance may fill the draft.
    private var draftOwnerId: Int?
    private var nextLineId = 0
    /// Advances with every start and stop, so late work of an old run changes nothing.
    private var generation = 0
    private var recorderSubscription: AnyCancellable?
    private var lastDraftTranslation = Date.distantPast
    /// Shortest time between two draft translations.
    var draftTranslationInterval: TimeInterval = 1
    /// The run whose draft translation is running, if any. At most one per run.
    private var draftTranslationInFlight: Int?
    /// The draft text the shown draft translation was made from.
    private var draftTranslationSource: String?
    private lazy var panelController = LiveSubtitlesPanelController(service: self)

    /// Lets engine callbacks, which may run on any thread, reach the service without keeping it.
    private final class WeakServiceReference: @unchecked Sendable {
        weak var service: LiveSubtitlesService?

        init(_ service: LiveSubtitlesService) {
            self.service = service
        }
    }

    private final class UtteranceWorker {
        let lineId: Int
        let continuation: AsyncStream<[Float]>.Continuation
        var task: Task<Void, Never>?

        init(lineId: Int, continuation: AsyncStream<[Float]>.Continuation) {
            self.lineId = lineId
            self.continuation = continuation
        }
    }

    init(
        modelManager: ModelManagerService,
        translator: (any LiveSubtitlesTranslating)? = nil,
        defaults: UserDefaults = .standard,
        systemLanguage: @escaping () -> String? = { Locale.preferredLanguages.first }
    ) {
        self.modelManager = modelManager
        self.translator = translator ?? LiveSubtitlesTranslator()
        self.defaults = defaults
        self.systemLanguage = systemLanguage
        self.startsWithRecorder = defaults.bool(forKey: UserDefaultsKeys.liveSubtitlesStartWithRecorder)
        self.targetLanguageSetting = defaults.string(forKey: UserDefaultsKeys.liveSubtitlesTargetLanguage)
        self.spokenLanguage = defaults.string(forKey: UserDefaultsKeys.liveSubtitlesSpokenLanguage)
        self.engineChoice = defaults.string(forKey: UserDefaultsKeys.liveSubtitlesEngine)
        self.textSize = defaults.string(forKey: UserDefaultsKeys.liveSubtitlesTextSize)
            .flatMap(LiveSubtitlesTextSize.init(rawValue:)) ?? .medium
        self.highContrast = defaults.bool(forKey: UserDefaultsKeys.liveSubtitlesHighContrast)
        self.showsOriginal = defaults.object(forKey: UserDefaultsKeys.liveSubtitlesShowOriginal) as? Bool ?? true
    }

    var isActive: Bool {
        switch state {
        case .starting, .listening: true
        case .idle, .failed: false
        }
    }

    var targetLanguage: String? {
        LiveSubtitleLanguages.targetLanguage(storedValue: targetLanguageSetting, systemLanguage: systemLanguage())
    }

    /// Starts and stops subtitles with the Recorder when the user turned that on.
    func observeRecorder(_ recorderState: AnyPublisher<AudioRecorderViewModel.RecorderState, Never>) {
        recorderSubscription = recorderState
            .removeDuplicates()
            .sink { [weak self] state in
                guard let self else { return }
                switch state {
                case .recording:
                    if startsWithRecorder, !isActive {
                        start(trigger: .recorder)
                    }
                case .idle, .finalizing:
                    if trigger == .recorder {
                        stop()
                    }
                }
            }
    }

    func toggle() {
        if isActive {
            stop()
        } else {
            start(trigger: .manual)
        }
    }

    func start(trigger: Trigger) {
        guard !isActive else {
            // A manual start takes over a Recorder-started run, so stopping the Recorder keeps it.
            if trigger == .manual { self.trigger = .manual }
            return
        }
        generation += 1
        let generation = generation
        self.trigger = trigger
        state = .starting
        lines.removeAll()
        draft = nil
        lineFailure = nil
        translationRefusal = nil
        panelController.show()

        let (stream, continuation) = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingNewest(400))
        let listener = LiveSubtitlesSystemAudioListener(continuation: continuation) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.fail(with: error.localizedDescription)
            }
        }
        self.listener = listener

        pipelineTask = Task { [weak self] in
            do {
                try await listener.start()
            } catch {
                guard let self, self.generation == generation else { return }
                self.fail(with: error.localizedDescription)
                return
            }
            guard let self, self.generation == generation else {
                await listener.stop()
                return
            }
            self.state = .listening
            logger.info("Live subtitles started")
            await self.consume(stream, generation: generation)
        }
    }

    func stop() {
        guard isActive || listener != nil else {
            if case .failed = state { state = .idle }
            panelController.hide()
            return
        }
        generation += 1
        trigger = nil
        state = .idle
        let listener = listener
        self.listener = nil
        pipelineTask?.cancel()
        pipelineTask = nil
        cancelUtterances()
        lineFailure = nil
        translationRefusal = nil
        panelController.hide()
        Task { await listener?.stop() }
        logger.info("Live subtitles stopped")
    }

    private func fail(with message: String) {
        let listener = listener
        self.listener = nil
        generation += 1
        trigger = nil
        pipelineTask?.cancel()
        pipelineTask = nil
        cancelUtterances()
        lineFailure = nil
        translationRefusal = nil
        state = .failed(message)
        panelController.hide()
        Task { await listener?.stop() }
        logger.error("Live subtitles failed: \(message, privacy: .public)")
    }

    private func cancelUtterances() {
        for worker in workers.values {
            worker.continuation.finish()
            worker.task?.cancel()
        }
        workers.removeAll()
        utterance = nil
        draftOwnerId = nil
        draft = nil
        draftTranslationSource = nil
        draftTranslationInFlight = nil
        draftTranslationScheduled = nil
        translator.reset()
    }

    private func consume(_ stream: AsyncStream<[Float]>, generation: Int) async {
        var segmenter = SubtitleUtteranceSegmenter()
        var receivedAudio = false
        for await samples in stream {
            guard self.generation == generation, !Task.isCancelled else { return }
            if !receivedAudio {
                receivedAudio = true
                logger.info("Live subtitles receive system audio")
            }
            for event in segmenter.process(samples) {
                handle(event, generation: generation)
            }
        }
        guard self.generation == generation else { return }
        for event in segmenter.flush() {
            handle(event, generation: generation)
        }
    }

    private func handle(_ event: SubtitleUtteranceSegmenter.Event, generation: Int) {
        switch event {
        case .started(let samples):
            logger.debug("Live subtitles heard speech")
            utterance?.continuation.finish()
            beginUtterance(with: samples, generation: generation)
        case .audio(let samples):
            utterance?.continuation.yield(samples)
        case .ended:
            utterance?.continuation.finish()
            utterance = nil
        }
    }

    private func beginUtterance(with samples: [Float], generation: Int) {
        nextLineId += 1
        let lineId = nextLineId
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        continuation.yield(samples)
        let worker = UtteranceWorker(lineId: lineId, continuation: continuation)
        utterance = worker
        workers[lineId] = worker
        draftOwnerId = lineId
        let engineId = engineChoice
        let languageSelection: LanguageSelection = spokenLanguage.map { .exact($0) } ?? .auto
        let language = spokenLanguage
        let owner = WeakServiceReference(self)
        worker.task = Task { [weak self, modelManager] in
            // Subtitles never show speakers, so engines skip speaker labels and their cost.
            await PluginSpeakerLabels.$areRequested.withValue(false) {
                var audio: [Float] = []
                var handle: ModelManagerService.LiveTranscriptionSessionHandle?
                var appendFailed = false
                if modelManager.supportsLiveTranscriptionSession(engineOverrideId: engineId) {
                    do {
                        handle = try await modelManager.createLiveTranscriptionSession(
                            languageSelection: languageSelection,
                            task: .transcribe,
                            engineOverrideId: engineId,
                            onProgress: { text in
                                Task { @MainActor in
                                    owner.service?.updateDraft(lineId: lineId, text: text, generation: generation)
                                }
                                return true
                            }
                        )
                    } catch {
                        logger.error("Live subtitles could not open a live session: \(error.localizedDescription, privacy: .public)")
                    }
                }
                logger.debug("Live subtitles line \(lineId) uses a live session: \(handle != nil)")
                for await chunk in stream {
                    if Task.isCancelled { break }
                    audio.append(contentsOf: chunk)
                    guard let handle, !appendFailed else { continue }
                    do {
                        try await handle.session.appendAudio(samples: chunk)
                    } catch {
                        appendFailed = true
                    }
                }
                guard !Task.isCancelled else {
                    if let handle { await modelManager.cancelLiveTranscriptionSession(handle) }
                    return
                }
                let duration = Double(audio.count) / AudioRecorderService.transcriptionSampleRate
                var result: TranscriptionResult?
                if let handle {
                    if appendFailed {
                        await modelManager.cancelLiveTranscriptionSession(handle)
                    } else {
                        result = try? await modelManager.finishLiveTranscriptionSession(
                            handle,
                            bufferedDuration: duration,
                            language: language
                        )
                    }
                }
                var failure: String?
                if result == nil || result?.text.isEmpty == true, !audio.isEmpty, !Task.isCancelled {
                    do {
                        result = try await modelManager.transcribe(
                            audioSamples: audio,
                            languageSelection: languageSelection,
                            task: .transcribe,
                            engineOverrideId: engineId
                        )
                    } catch {
                        failure = error.localizedDescription
                        logger.error("Live subtitles could not transcribe a line: \(error.localizedDescription, privacy: .public)")
                    }
                }
                guard !Task.isCancelled else { return }
                self?.finishLine(lineId: lineId, result: result, failure: failure, generation: generation)
            }
        }
    }

    private func updateDraft(lineId: Int, text: String, generation: Int) {
        guard self.generation == generation, draftOwnerId == lineId else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if draft?.id == lineId {
            draft?.original = trimmed
            draft?.updatedAt = Date()
        } else {
            draft = LiveSubtitleLine(id: lineId, original: trimmed, translation: nil, isFinal: false, updatedAt: Date())
            draftTranslationSource = nil
        }
        panelController.contentChanged()
        translateDraftIfDue(lineId: lineId, generation: generation)
    }

    /// Translates the growing line at most once a second, one request at a time, and only
    /// where an open session makes it cheap.
    ///
    /// A translation stays on screen while the draft grows, since clearing it would switch
    /// the bar between two languages several times a second. When a translation comes back
    /// for older text, another one follows, so the draft does not keep an outdated translation.
    private func translateDraftIfDue(lineId: Int, generation: Int) {
        guard draftTranslationInFlight != generation,
              let target = targetLanguage,
              let draft, draft.id == lineId,
              draft.original != draftTranslationSource else { return }
        let wait = draftTranslationInterval - Date().timeIntervalSince(lastDraftTranslation)
        guard wait <= 0 else {
            scheduleDraftTranslation(after: wait, generation: generation)
            return
        }
        let text = draft.original
        let source = draftSource(of: text)
        guard LiveSubtitleLanguages.needsTranslation(source: source, target: target) else { return }
        draftTranslationInFlight = generation
        lastDraftTranslation = Date()
        Task { [weak self] in
            guard let self else { return }
            defer {
                if self.draftTranslationInFlight == generation { self.draftTranslationInFlight = nil }
            }
            // A stop between here and the request must not start translation or download UI.
            guard self.generation == generation else { return }
            let canTranslate = await self.translator.canTranslateDrafts(source: source, target: target)
            guard self.generation == generation else { return }
            guard canTranslate else {
                // The target, the draft or its detected language changed during the check:
                // try the current one.
                if let current = self.draft,
                   current.id != lineId || self.targetLanguage != target
                    || (current.original != text && self.draftSource(of: current.original) != source) {
                    self.scheduleDraftTranslation(after: 0, generation: generation)
                }
                return
            }
            let translated = await self.translator.translate(text, source: source, target: target)
            guard self.generation == generation, let current = self.draft else { return }
            // A newer utterance took over the draft while this request ran: translate it now.
            guard current.id == lineId else {
                self.scheduleDraftTranslation(after: 0, generation: generation)
                return
            }
            // The target changed while this request ran: drop it and translate the draft again.
            let targetChanged = self.targetLanguage != target
            if !targetChanged, let translated {
                self.draft?.translation = translated
                self.draftTranslationSource = text
                self.panelController.contentChanged()
            }
            if targetChanged || (translated != nil && current.original != text) {
                self.scheduleDraftTranslation(
                    after: targetChanged ? 0 : self.draftTranslationInterval,
                    generation: generation
                )
            }
        }
    }

    /// The run whose draft translation timer is waiting, if any. At most one per run.
    private var draftTranslationScheduled: Int?

    /// The language a draft is in: the chosen spoken language, else the detected one.
    private func draftSource(of text: String) -> String? {
        spokenLanguage.flatMap(LiveSubtitleLanguages.baseCode)
            ?? LiveSubtitleLanguages.detectedLanguage(of: text).flatMap(LiveSubtitleLanguages.baseCode)
    }

    /// Translates whatever draft is current when the timer fires, so a newer utterance
    /// that arrived meanwhile is not skipped.
    private func scheduleDraftTranslation(after delay: TimeInterval, generation: Int) {
        guard draftTranslationScheduled != generation else { return }
        draftTranslationScheduled = generation
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            if self.draftTranslationScheduled == generation { self.draftTranslationScheduled = nil }
            guard self.generation == generation, let draft = self.draft else { return }
            self.translateDraftIfDue(lineId: draft.id, generation: generation)
        }
    }

    /// Test seam: a progress update from the engine for the newest line.
    func receiveDraft(lineId: Int, text: String) {
        draftOwnerId = lineId
        updateDraft(lineId: lineId, text: text, generation: generation)
    }

    private func finishLine(lineId: Int, result: TranscriptionResult?, failure: String?, generation: Int) {
        guard self.generation == generation else { return }
        workers[lineId] = nil
        if draftOwnerId == lineId { draftOwnerId = nil }
        if draft?.id == lineId {
            draft = nil
            draftTranslationSource = nil
        }
        if let failure {
            lineFailure = failure
        } else if result != nil {
            lineFailure = nil
        }
        guard let result else {
            panelController.contentChanged()
            return
        }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        logger.debug("Live subtitles line \(lineId) finished with \(text.count) characters")
        guard LiveSubtitleLanguages.isMeaningful(text) else {
            panelController.contentChanged()
            return
        }
        let source = (result.detectedLanguage ?? spokenLanguage).flatMap(LiveSubtitleLanguages.baseCode)
            ?? LiveSubtitleLanguages.detectedLanguage(of: text).flatMap(LiveSubtitleLanguages.baseCode)
        let line = LiveSubtitleLine(
            id: lineId, original: text, translation: nil, isFinal: true, updatedAt: Date(), sourceLanguage: source
        )
        let index = lines.firstIndex { $0.id > lineId } ?? lines.endIndex
        lines.insert(line, at: index)
        if lines.count > Self.keptLineCount {
            lines.removeFirst(lines.count - Self.keptLineCount)
        }
        panelController.contentChanged()
        translateLine(line, generation: generation)
    }

    private func translateLine(_ line: LiveSubtitleLine, generation: Int) {
        guard let target = targetLanguage,
              LiveSubtitleLanguages.needsTranslation(source: line.sourceLanguage, target: target) else { return }
        Task { [weak self] in
            guard let self, self.generation == generation else { return }
            let translated = await self.translator.translate(line.original, source: line.sourceLanguage, target: target)
            guard self.generation == generation, self.targetLanguage == target else { return }
            self.translationRefusal = self.translator.translationRefusal
            guard let translated,
                  let lineIndex = self.lines.firstIndex(where: { $0.id == line.id }) else { return }
            self.lines[lineIndex].translation = translated
            self.lines[lineIndex].updatedAt = Date()
            self.panelController.contentChanged()
        }
    }

    /// Translations into the old language are dropped; the lines on screen are translated again.
    private func targetLanguageChanged() {
        guard isActive || draft != nil else { return }
        for index in lines.indices {
            lines[index].translation = nil
        }
        draft?.translation = nil
        draftTranslationSource = nil
        translationRefusal = nil
        let cutoff = Date().addingTimeInterval(-LiveSubtitlesPanelController.lineLifetime)
        for line in lines where line.updatedAt >= cutoff {
            translateLine(line, generation: generation)
        }
        if let draft {
            translateDraftIfDue(lineId: draft.id, generation: generation)
        }
    }
}
