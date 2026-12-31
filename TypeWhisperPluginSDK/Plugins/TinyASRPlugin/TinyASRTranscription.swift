import Foundation
import TypeWhisperPluginSDK

/// Loads packs when a transcription needs them and keeps them until the host unloads the engine.
actor TinyASRRuntime {
    private let engine: any SpeechEngine
    private var models: [String: Task<any SpeechModel, Error>] = [:]
    private var detector: Task<any SpokenLanguageDetector, Error>?

    init(engine: any SpeechEngine) {
        self.engine = engine
    }

    var loadedPackIds: Set<String> { Set(models.keys) }

    func model(for pack: TinyASRPack, store: TinyASRPackStore) async throws -> any SpeechModel {
        let load = models[pack.id] ?? Task { [engine] in
            try await engine.loadModel(
                recognizer: store.url(of: pack.file),
                voiceActivity: store.url(of: TinyASRCatalog.voiceActivity)
            )
        }
        models[pack.id] = load
        do {
            let model = try await load.value
            guard !model.isUsable else { return model }
            // The engine stopped after it was loaded.
            if models[pack.id] == load { models[pack.id] = nil }
            return try await self.model(for: pack, store: store)
        } catch {
            if models[pack.id] == load { models[pack.id] = nil }
            throw error
        }
    }

    func languageDetector(store: TinyASRPackStore) async throws -> any SpokenLanguageDetector {
        let load = detector ?? Task { [engine] in
            try await engine.loadLanguageDetector(
                model: store.url(of: TinyASRCatalog.languageDetector),
                voiceActivity: store.url(of: TinyASRCatalog.voiceActivity)
            )
        }
        detector = load
        do {
            let loaded = try await load.value
            guard !loaded.isUsable else { return loaded }
            if detector == load { detector = nil }
            return try await languageDetector(store: store)
        } catch {
            if detector == load { detector = nil }
            throw error
        }
    }

    /// Runs `work` once more when the engine stopped meanwhile. It loads what it needs again then.
    nonisolated func withRestart<Value: Sendable>(_ work: @Sendable () async throws -> Value) async throws -> Value {
        do {
            return try await work()
        } catch SpeechEngineError.engineStopped {
            try Task.checkCancellation()
            return try await work()
        }
    }

    /// Transcriptions that are still running keep their model until they end.
    func unload(packId: String? = nil) {
        if let packId {
            models[packId] = nil
        } else {
            models = [:]
            detector = nil
        }
    }
}

enum TinyASRResult {
    static func make(_ words: [RecognizedWord], language: TinyASRLanguage?) -> PluginTranscriptionResult {
        PluginWordTimings.report(words.map { PluginWordTiming(text: $0.text, start: $0.start, end: $0.end) })
        return PluginTranscriptionResult(
            text: words.transcript,
            detectedLanguage: language?.code,
            segments: segments(words)
        )
    }

    /// One segment per sentence.
    static func segments(_ words: [RecognizedWord]) -> [PluginTranscriptionSegment] {
        var sentences: [[RecognizedWord]] = []
        var isOpen = false
        for word in words {
            if isOpen { sentences[sentences.count - 1].append(word) } else { sentences.append([word]) }
            isOpen = !endsSentence(word)
        }
        return sentences.map {
            PluginTranscriptionSegment(text: $0.transcript, start: $0[0].start, end: $0[$0.count - 1].end)
        }
    }

    private static func endsSentence(_ word: RecognizedWord) -> Bool {
        word.text.last { !"\"”“»«’')]".contains($0) }.map { ".!?…。？！।؟".contains($0) } ?? false
    }
}

/// A live transcription. With several possible languages it first listens until the language is
/// clear, then recognizes the audio from the start.
final class TinyASRLiveTranscription: LiveTranscriptionSession, @unchecked Sendable {
    typealias OpenSession = @Sendable (TinyASRTarget) async throws -> any LiveSpeechSession

    /// Speech after which the language is taken: enough for a clear answer, or for any.
    static let clearSpeechDuration = 1.5
    static let clearProbability = 0.9
    static let sufficientSpeechDuration = 4.0
    private static let sampleRate = 16_000
    /// New audio between two looks at the language, and the audio looked at.
    private static let detectionInterval = sampleRate / 2
    private static let detectionWindow = 15 * sampleRate
    private static let longestRetry = 60 * sampleRate

    private let targets: [TinyASRTarget]
    private let detector: (any SpokenLanguageDetector)?
    private let terms: TinyASRTerms
    private let open: OpenSession
    private let onProgress: @Sendable (String) -> Bool
    /// Keeps the audio in order while a call waits for the engine.
    private let gate = PluginLocalInferenceGate()
    private let lock = NSLock()
    // Protected by `lock`.
    /// No more audio is taken.
    private var isEnded = false
    private var isCancelled = false
    /// Stays until the final words are there, so `cancel` reaches it.
    private var session: (any LiveSpeechSession)?
    // Used only while holding `gate`.
    private var target: TinyASRTarget?
    private var pending: [Float] = []
    /// The audio of a session with a detected language, until its first word.
    private var unheard: [Float]?
    private var nextDetection = TinyASRLiveTranscription.detectionInterval
    private var wantsProgress = true

    /// `detector` may be nil only with a single target.
    init(
        targets: [TinyASRTarget],
        detector: (any SpokenLanguageDetector)?,
        terms: TinyASRTerms = TinyASRTerms([]),
        open: @escaping OpenSession,
        onProgress: @escaping @Sendable (String) -> Bool
    ) async throws {
        self.targets = targets
        self.detector = detector
        self.terms = terms
        self.open = open
        self.onProgress = onProgress
        if targets.count == 1 { try await start(targets[0]) }
    }

    func appendAudio(samples: [Float]) async throws {
        try await gate.withLock { [self] in
            try checkActive()
            guard let session = currentSession else {
                pending += samples
                guard pending.count >= nextDetection else { return }
                nextDetection = pending.count + Self.detectionInterval
                try await detectLanguage(isFinal: false)
                return
            }
            unheard?.append(contentsOf: samples)
            report(try await session.append(samples))
        }
    }

    func finish() async throws -> PluginTranscriptionResult {
        let (words, language) = try await gate.withLock { [self] in
            try checkActive()
            if currentSession == nil { try await detectLanguage(isFinal: true) }
            lock.withLock { isEnded = true }
            defer { lock.withLock { session = nil } }
            var words = try await currentSession?.finish() ?? []
            try checkNotCancelled()
            if words.isEmpty {
                words = try await retryInTheNextLanguage()
                try checkNotCancelled()
            }
            return (words, target?.language)
        }
        return TinyASRResult.make(terms.applySpelling(to: words), language: language)
    }

    func cancel() async {
        let session = lock.withLock {
            (isEnded, isCancelled) = (true, true)
            defer { self.session = nil }
            return self.session
        }
        session?.cancel()
    }

    private var currentSession: (any LiveSpeechSession)? { lock.withLock { session } }

    private func checkActive() throws {
        guard !lock.withLock({ isEnded }) else { throw CancellationError() }
    }

    private func checkNotCancelled() throws {
        guard !lock.withLock({ isCancelled }) else { throw CancellationError() }
    }

    private func start(_ target: TinyASRTarget) async throws {
        self.target = target
        let session = try await open(target)
        let isCancelled = lock.withLock {
            if !self.isCancelled { self.session = session }
            return self.isCancelled
        }
        guard !isCancelled else {
            session.cancel()
            throw CancellationError()
        }
    }

    private func detectLanguage(isFinal: Bool) async throws {
        guard let detector, !pending.isEmpty else { return }
        // At the end, the speech may be long ago.
        let window = isFinal ? try await detector.partWithSpeech(of: pending, isActive: checkNotCancelled) : Array(pending.suffix(Self.detectionWindow))
        try checkNotCancelled()
        let speech = try await detector.speechDuration(in: window)
        guard speech > 0, isFinal || speech >= Self.clearSpeechDuration else { return }
        guard let detected = try await detector.detect(in: window, among: targets.map(\.language.engineCode)),
              isFinal || detected.probability >= Self.clearProbability || speech >= Self.sufficientSpeechDuration,
              let target = targets.first(where: { $0.language.engineCode == detected.code }) else { return }
        try await start(target)
        let audio = pending
        pending = []
        unheard = audio
        guard let session = currentSession else { throw CancellationError() }
        // In pieces, so a cancelled session does not work through a long recording.
        for start in stride(from: 0, to: audio.count, by: Self.sampleRate) {
            try checkActive()
            report(try await session.append(Array(audio[start..<min(start + Self.sampleRate, audio.count)])))
        }
    }

    /// No words in spite of speech often means that the language was wrong.
    private func retryInTheNextLanguage() async throws -> [RecognizedWord] {
        guard let detector, let first = target, let unheard else { return [] }
        let others = targets.filter { $0.language != first.language }
        guard let next = try await detector.likeliest(of: others, in: unheard, isActive: checkNotCancelled) else { return [] }
        try await start(next)
        _ = try await currentSession?.append(unheard)
        let words = try await currentSession?.finish() ?? []
        if words.isEmpty { target = first }
        return words
    }

    private func report(_ words: [RecognizedWord]?) {
        if words?.isEmpty == false || (unheard?.count ?? 0) > Self.longestRetry { unheard = nil }
        guard let words, wantsProgress, !lock.withLock({ isEnded }) else { return }
        let text = terms.applySpelling(to: words).transcript
        if !text.isEmpty, !onProgress(text) { wantsProgress = false }
    }
}

extension SpokenLanguageDetector {
    /// The library hears only the first 30 s of speech, which a minute of a recording usually contains.
    static var maximumDuration: Int { 60 }

    /// The first minute with enough speech to tell the language, or the one with the most.
    /// `isActive` throws when nobody waits for the result anymore.
    func partWithSpeech(of samples: [Float], isActive: () throws -> Void = {}) async throws -> [Float] {
        let length = Self.maximumDuration * 16_000
        guard samples.count > length else { return samples }
        var best: (part: [Float], speech: Double) = ([], -1)
        for start in stride(from: 0, to: samples.count, by: length) {
            try Task.checkCancellation()
            try isActive()
            let part = Array(samples[start..<min(start + length, samples.count)])
            let speech = try await speechDuration(in: part)
            if speech > best.speech { best = (part, speech) }
            if speech >= TinyASRLiveTranscription.sufficientSpeechDuration { break }
        }
        return best.part
    }

    /// The target whose language is the likeliest, or nil when nothing was said.
    func likeliest(of targets: [TinyASRTarget], in samples: [Float], isActive: () throws -> Void = {}) async throws -> TinyASRTarget? {
        guard !targets.isEmpty else { return nil }
        let part = try await partWithSpeech(of: samples, isActive: isActive)
        try isActive()
        guard let detected = try await detect(in: part, among: targets.map(\.language.engineCode)) else { return nil }
        return targets.first { $0.language.engineCode == detected.code }
    }
}
