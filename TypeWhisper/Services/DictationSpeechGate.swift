import Foundation
import os

/// Decides whether a dictation holds speech before it goes to the engine (#2238).
///
/// Several engines write text for a take without speech, and a level cannot tell a quiet
/// voice from a noise. The sound classifier can, but judging a whole take takes 60 to 350
/// ms, which would delay the text of every dictation. So it listens while the dictation
/// records and stops at the first speech it hears, which is mostly before the user has
/// finished the first sentence. After the stop only the audio since the last check is left,
/// and only for a take in which nothing was heard yet.
final class DictationSpeechGate: Sendable {
    enum Verdict: String, Equatable, Sendable {
        case speech
        case noSpeech
        /// The classifier failed or took too long; the take is judged by its level instead.
        case unavailable
    }

    typealias ReadSamples = @Sendable (_ sampleOffset: Int) -> (samples: [Float], nextOffset: Int)
    typealias MakeClassifier = @Sendable () throws -> any DictationSpeechClassifying

    /// Shorter takes have no whole classifier window and always go by their level.
    static let minimumDuration: TimeInterval = SoundAnalysisSpeechRegionDetector.windowDuration
    /// Loading the classifier waits until the recording has started and a short tap is over.
    static let firstCheckDelay: DispatchTimeInterval = .milliseconds(500)
    static let checkInterval: DispatchTimeInterval = .milliseconds(250)

    private let makeClassifier: MakeClassifier
    private let timeout: TimeInterval
    private let current = OSAllocatedUnfairLock<DictationSpeechCheck?>(initialState: nil)
    private let idleClassifier = IdleSpeechClassifier()

    /// `timeout` limits the wait after the stop. It is far above what the rest of a take
    /// needs, so only a classifier that hangs runs into it.
    init(
        timeout: TimeInterval = 1,
        makeClassifier: @escaping MakeClassifier = { try SoundAnalysisDictationSpeechClassifier() }
    ) {
        self.timeout = timeout
        self.makeClassifier = makeClassifier
    }

    /// Listens to a recording that just started and drops the check of an earlier one.
    func start(readSamples: @escaping ReadSamples) {
        let check = makeCheck()
        replaceCurrent(with: check)
        check.listen(readSamples: readSamples)
    }

    func cancel() {
        replaceCurrent(with: nil)
    }

    /// The verdict on the finished recording, whose audio starts with what was heard so far.
    func verdict(for samples: [Float]) async -> Verdict {
        let check = current.withLock { current in
            defer { current = nil }
            return current
        } ?? makeCheck()
        return await check.finish(samples: samples, timeout: timeout)
    }

    private func makeCheck() -> DictationSpeechCheck {
        DictationSpeechCheck(makeClassifier: makeClassifier, idleClassifier: idleClassifier)
    }

    private func replaceCurrent(with check: DictationSpeechCheck?) {
        let previous = current.withLock { current in
            defer { current = check }
            return current
        }
        previous?.cancel()
    }
}

/// A classifier that hears a recording piece by piece.
protocol DictationSpeechClassifying: AnyObject {
    /// Returns whether speech was heard in the audio so far.
    func append(_ samples: ArraySlice<Float>) throws -> Bool
    /// Judges the end of the recording; nil when there was too little audio for a verdict.
    /// The classifier hears nothing after it.
    func finish() throws -> Bool?
    /// Forgets the audio so far and gets ready for another recording.
    func startNextRecording() throws
}

/// The classifier between two dictations. Loading it takes most of the check's CPU time, so
/// the next dictation uses it again. Only one check has it at a time.
private final class IdleSpeechClassifier: Sendable {
    private let classifier = OSAllocatedUnfairLock<(any DictationSpeechClassifying)?>(uncheckedState: nil)

    func take() -> (any DictationSpeechClassifying)? {
        classifier.withLockUnchecked { classifier in
            defer { classifier = nil }
            return classifier
        }
    }

    func keep(_ newClassifier: any DictationSpeechClassifying) {
        classifier.withLockUnchecked { $0 = newClassifier }
    }
}

final class SoundAnalysisDictationSpeechClassifier: DictationSpeechClassifying {
    private let stream: SpeechClassifierStream
    private var sampleCount = 0

    init() throws {
        stream = try SpeechClassifierStream(sampleRate: AudioRecordingService.targetSampleRate)
    }

    func append(_ samples: ArraySlice<Float>) throws -> Bool {
        try stream.append(samples)
        sampleCount += samples.count
        return SpeechRegionPolicy.holdsSpeech(stream.windows)
    }

    func finish() throws -> Bool? {
        let silence = SoundAnalysisSpeechRegionDetector.trailingSilenceLength(
            sampleCount: sampleCount,
            sampleRate: AudioRecordingService.targetSampleRate
        )
        try stream.append([Float](repeating: 0, count: silence)[...])
        try stream.complete()
        let windows = stream.windows
        return windows.isEmpty ? nil : SpeechRegionPolicy.holdsSpeech(windows)
    }

    func startNextRecording() throws {
        try stream.startNextRecording()
        sampleCount = 0
    }
}

/// The check of one recording. Its queue owns the classifier, which works synchronously and
/// would hold up a thread of the concurrency pool or the main thread.
private final class DictationSpeechCheck: @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "com.typewhisper.dictation-speech-check",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private let makeClassifier: DictationSpeechGate.MakeClassifier
    private let idleClassifier: IdleSpeechClassifier
    /// Set once the check is settled; read from any thread.
    private let settledVerdict = OSAllocatedUnfairLock<DictationSpeechGate.Verdict?>(initialState: nil)

    // Used on `queue` only.
    private var classifier: (any DictationSpeechClassifying)?
    private var heardSampleCount = 0
    private var timer: (any DispatchSourceTimer)?

    init(makeClassifier: @escaping DictationSpeechGate.MakeClassifier, idleClassifier: IdleSpeechClassifier) {
        self.makeClassifier = makeClassifier
        self.idleClassifier = idleClassifier
    }

    func listen(readSamples: @escaping DictationSpeechGate.ReadSamples) {
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + DictationSpeechGate.firstCheckDelay,
                repeating: DictationSpeechGate.checkInterval,
                leeway: .milliseconds(50)
            )
            timer.setEventHandler { [weak self] in self?.hearNewAudio(readSamples) }
            self.timer = timer
            timer.resume()
        }
    }

    func cancel() {
        queue.async { [self] in
            stopListening()
            releaseClassifier()
        }
    }

    func finish(samples: [Float], timeout: TimeInterval) async -> DictationSpeechGate.Verdict {
        if let verdict = settledVerdict.withLock({ $0 }) {
            cancel()
            return verdict
        }
        return await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<DictationSpeechGate.Verdict, Never>?>(
                initialState: continuation
            )
            let resume: @Sendable (DictationSpeechGate.Verdict) -> Void = { verdict in
                pending.withLock { pending in
                    defer { pending = nil }
                    return pending
                }?.resume(returning: verdict)
            }
            queue.async { [self] in resume(judge(samples)) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                resume(.unavailable)
            }
        }
    }

    private func hearNewAudio(_ readSamples: DictationSpeechGate.ReadSamples) {
        guard timer != nil else { return }
        let new = readSamples(heardSampleCount)
        // The stop took the recording out of the buffer; `judge` gets the rest of it.
        guard new.nextOffset >= heardSampleCount else {
            stopListening()
            return
        }
        settle { try hear(new.samples[...]) ? .speech : nil }
    }

    private func judge(_ samples: [Float]) -> DictationSpeechGate.Verdict {
        stopListening()
        defer { classifier = nil }
        if samples.count < heardSampleCount {
            // Not the recording heard so far, so its verdict would not be about this one.
            classifier = nil
            heardSampleCount = 0
        }
        settle {
            if try hear(samples[heardSampleCount...]) { return .speech }
            defer { classifier = nil }
            guard let holdsSpeech = try classifier?.finish() else { return .unavailable }
            return holdsSpeech ? .speech : .noSpeech
        }
        return settledVerdict.withLock { $0 } ?? .unavailable
    }

    private func hear(_ samples: ArraySlice<Float>) throws -> Bool {
        let classifier = try classifier ?? loadClassifier()
        self.classifier = classifier
        // A short block at a time, so a long rest ends at its first speech too.
        let blockLength = Int(10 * AudioRecordingService.targetSampleRate)
        var position = samples.startIndex
        while position < samples.endIndex {
            let end = min(samples.endIndex, position + blockLength)
            heardSampleCount += end - position
            if try classifier.append(samples[position..<end]) { return true }
            position = end
        }
        return false
    }

    private func loadClassifier() throws -> any DictationSpeechClassifying {
        if let idle = idleClassifier.take(), (try? idle.startNextRecording()) != nil { return idle }
        return try makeClassifier()
    }

    /// Leaves a classifier that can hear another recording to the next check.
    private func releaseClassifier() {
        if let classifier { idleClassifier.keep(classifier) }
        classifier = nil
    }

    /// Keeps the first verdict; after it there is nothing left to hear.
    private func settle(_ verdict: () throws -> DictationSpeechGate.Verdict?) {
        guard settledVerdict.withLock({ $0 }) == nil else { return }
        let result: DictationSpeechGate.Verdict?
        do {
            result = try verdict()
        } catch {
            Logger(subsystem: AppConstants.loggerSubsystem, category: "DictationSpeechGate").warning(
                "Speech check failed; the dictation is judged by its level: \(error.localizedDescription, privacy: .public)"
            )
            result = .unavailable
        }
        guard let result else { return }
        settledVerdict.withLock { $0 = result }
        stopListening()
        // One that failed is not used again.
        if result == .unavailable { classifier = nil }
        releaseClassifier()
    }

    private func stopListening() {
        timer?.cancel()
        timer = nil
    }
}
