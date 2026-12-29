import AVFoundation
import Foundation
import os
import SoundAnalysis
import TypeWhisperPluginSDK

/// Finds where a recording holds speech.
///
/// Whisper-style engines write text for stretches without speech: the quiet minute
/// before a call starts comes back as subtitle credits, names from the dictionary
/// prompt or a sentence in another language (#1553). The Recorder, File Transcription
/// and the Watch Folder send only the parts this detector reports.
protocol SpeechRegionDetecting: Sendable {
    /// The parts of 16 kHz mono `samples` that hold speech, in seconds and in order.
    /// No regions means no speech.
    func speechRegions(in samples: [Float]) async throws -> [ClosedRange<TimeInterval>]
}

/// One classifier window and how likely it holds speech.
struct SpeechActivityWindow: Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    /// The highest confidence among `SoundAnalysisSpeechRegionDetector.speechLabels`.
    let speechConfidence: Double
    /// The confidence of the label for talking alone.
    var talkingConfidence: Double = 0
    /// The highest confidence among `SoundAnalysisSpeechRegionDetector.bodySoundLabels`.
    var bodySoundConfidence: Double = 0
}

/// Turns classifier windows into speech regions.
///
/// The values favor keeping speech over removing noise. On real dictations made
/// worse with telephone bandwidth, 12 kbit/s Opus and pink noise at about 5 dB
/// below the speech, these values cut 4 of 625 speech windows, while pink noise,
/// typing and call join chimes stayed out entirely.
enum SpeechRegionPolicy {
    /// A window at or above this confidence belongs to a speech region.
    static let speechThreshold = 0.03
    /// A recording holds speech only when one window reaches this confidence.
    /// Noise, typing and chimes stayed below 0.05 in testing.
    static let evidenceThreshold = 0.06
    /// Audio kept before and after each speech window.
    static let padding: TimeInterval = 1.5
    /// Shorter stretches without speech stay in the audio.
    static let minimumRemovedStretch: TimeInterval = 3

    static func holdsSpeech(_ windows: [SpeechActivityWindow]) -> Bool {
        windows.contains { $0.speechConfidence >= evidenceThreshold }
    }

    static func regions(
        from windows: [SpeechActivityWindow],
        duration: TimeInterval
    ) -> [ClosedRange<TimeInterval>] {
        guard duration > 0, holdsSpeech(windows) else { return [] }

        var regions: [ClosedRange<TimeInterval>] = []
        for window in windows.sorted(by: { $0.start < $1.start })
        where window.speechConfidence >= speechThreshold {
            let start = max(0, window.start - padding)
            let end = min(duration, window.end + padding)
            guard start < end else { continue }
            if let last = regions.last, start - last.upperBound < minimumRemovedStretch {
                regions[regions.count - 1] = last.lowerBound...max(last.upperBound, end)
            } else {
                regions.append(start...end)
            }
        }

        if let first = regions.first, first.lowerBound < minimumRemovedStretch {
            regions[0] = 0...first.upperBound
        }
        if let last = regions.last, duration - last.upperBound < minimumRemovedStretch {
            regions[regions.count - 1] = last.lowerBound...duration
        }
        return regions
    }
}

/// Speech detection with the sound classifier built into macOS, which needs no
/// model download and runs in about 2.5 seconds for 33 minutes of audio.
struct SoundAnalysisSpeechRegionDetector: SpeechRegionDetecting {
    /// Classifier labels that count as speech. Whisper also writes sung lyrics.
    static let speechLabels: Set<String> = [
        "speech", "whispering", "shout", "yell", "children_shouting",
        "singing", "choir_singing", "rapping",
    ]
    /// The classifier's label for talking.
    static let talkingLabel = "speech"
    /// Sounds a person makes without talking, such as a cough. The
    /// classifier also gives them some confidence of speech.
    static let bodySoundLabels: Set<String> = [
        "cough", "sneeze", "sigh", "breathing", "gasp", "snoring", "nose_blowing",
        "burp", "hiccup", "chewing", "gargling", "slurp",
    ]
    static let windowDuration: TimeInterval = 1
    static let overlapFactor = 0.5
    /// Long recordings are classified in parallel parts of this length.
    static let partDuration: TimeInterval = 300

    func speechRegions(in samples: [Float]) async throws -> [ClosedRange<TimeInterval>] {
        guard !samples.isEmpty else { return [] }
        let sampleRate = AudioRecorderService.transcriptionSampleRate
        let duration = Double(samples.count) / sampleRate
        let windows = try await Self.windows(in: samples, sampleRate: sampleRate)
        // Audio shorter than one window gets no verdict, so all of it is kept.
        guard !windows.isEmpty else { return [0...duration] }
        return SpeechRegionPolicy.regions(from: windows, duration: duration)
    }

    static func windows(
        in samples: [Float],
        sampleRate: Double
    ) async throws -> [SpeechActivityWindow] {
        guard !samples.isEmpty else { return [] }
        let partLength = Int(partDuration * sampleRate)
        // Each part runs one window past its end, so no window is lost at a boundary.
        let overlapLength = Int(windowDuration * sampleRate)
        let partStarts = Array(stride(from: 0, to: samples.count, by: partLength))
        // The classifier only reports whole windows. Silence after the recording
        // completes the last one, so the end is judged on its own audio.
        let trailingSilence = trailingSilenceLength(sampleCount: samples.count, sampleRate: sampleRate)
        let isCancelled = OSAllocatedUnfairLock(initialState: false)

        let parts: [[SpeechActivityWindow]] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let results = OSAllocatedUnfairLock(
                        initialState: [Result<[SpeechActivityWindow], any Error>?](
                            repeating: nil,
                            count: partStarts.count
                        )
                    )
                    DispatchQueue.concurrentPerform(iterations: partStarts.count) { index in
                        let start = partStarts[index]
                        let end = min(samples.count, start + partLength + overlapLength)
                        let result = Result {
                            try classify(
                                samples[start..<end],
                                // A last part shorter than one window cannot hold one;
                                // the part before it also reaches the end and covers it.
                                trailingSilence: end == samples.count ? trailingSilence : 0,
                                offset: Double(start) / sampleRate,
                                sampleRate: sampleRate,
                                isCancelled: { isCancelled.withLock { $0 } }
                            )
                        }
                        results.withLock { $0[index] = result }
                    }
                    let outcome = Result {
                        try results.withLock { $0 }.map { try $0?.get() ?? [] }
                    }
                    continuation.resume(with: outcome)
                }
            }
        } onCancel: {
            isCancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()

        let duration = Double(samples.count) / sampleRate
        var windows = parts.flatMap { $0 }
            .filter { $0.start < duration }
            .map { window in
                SpeechActivityWindow(
                    start: window.start,
                    end: min(window.end, duration),
                    speechConfidence: window.speechConfidence,
                    talkingConfidence: window.talkingConfidence,
                    bodySoundConfidence: window.bodySoundConfidence
                )
            }
            .sorted { $0.start < $1.start }
        // Should the classifier still leave the end unreported, the last window covers it.
        if let last = windows.last, last.end < duration {
            windows[windows.count - 1] = SpeechActivityWindow(
                start: last.start,
                end: duration,
                speechConfidence: last.speechConfidence,
                talkingConfidence: last.talkingConfidence,
                bodySoundConfidence: last.bodySoundConfidence
            )
        }
        return windows
    }

    /// The silence that completes the last window of a recording. Audio shorter than one
    /// window gets none and stays without a window.
    static func trailingSilenceLength(sampleCount: Int, sampleRate: Double) -> Int {
        let windowLength = Int(windowDuration * sampleRate)
        let hopLength = Int(windowDuration * (1 - overlapFactor) * sampleRate)
        guard sampleCount >= windowLength else { return 0 }
        return (hopLength - (sampleCount - windowLength) % hopLength) % hopLength
    }

    private static func classify(
        _ samples: ArraySlice<Float>,
        trailingSilence: Int,
        offset: TimeInterval,
        sampleRate: Double,
        isCancelled: () -> Bool
    ) throws -> [SpeechActivityWindow] {
        let stream = try SpeechClassifierStream(offset: offset, sampleRate: sampleRate)
        let blockLength = Int(10 * sampleRate)
        var position = samples.startIndex
        while position < samples.endIndex {
            guard !isCancelled() else { throw CancellationError() }
            let end = min(samples.endIndex, position + blockLength)
            try stream.append(samples[position..<end])
            position = end
        }
        if trailingSilence > 0 {
            try stream.append([Float](repeating: 0, count: trailingSilence)[...])
        }
        try stream.complete()
        return stream.windows
    }
}

/// The macOS sound classifier, fed with consecutive audio. It reports a window as soon
/// as the audio appended so far completes it. Not safe for use from two threads at once.
final class SpeechClassifierStream {
    private let analyzer: SNAudioStreamAnalyzer
    private let format: AVAudioFormat
    private let collector: SpeechWindowCollector
    private var framePosition: AVAudioFramePosition = 0

    init(offset: TimeInterval = 0, sampleRate: Double) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechDetectionError.unsupportedFormat
        }
        self.format = format
        analyzer = SNAudioStreamAnalyzer(format: format)
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(
            seconds: SoundAnalysisSpeechRegionDetector.windowDuration,
            preferredTimescale: CMTimeScale(sampleRate)
        )
        request.overlapFactor = SoundAnalysisSpeechRegionDetector.overlapFactor
        collector = SpeechWindowCollector(
            offset: offset,
            speechLabels: SoundAnalysisSpeechRegionDetector.speechLabels
        )
        try analyzer.add(request, withObserver: collector)
    }

    var windows: [SpeechActivityWindow] { collector.windows }

    func append(_ samples: ArraySlice<Float>) throws {
        guard !samples.isEmpty else { return }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ), let channel = buffer.floatChannelData?[0] else {
            throw SpeechDetectionError.unsupportedFormat
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            if let baseAddress = source.baseAddress {
                channel.update(from: baseAddress, count: samples.count)
            }
        }
        analyzer.analyze(buffer, atAudioFramePosition: framePosition)
        framePosition += AVAudioFramePosition(samples.count)
        if let error = collector.error { throw error }
    }

    func complete() throws {
        analyzer.completeAnalysis()
        if let error = collector.error { throw error }
    }

    /// Begins another recording with the classifier that is already loaded, unless the stream
    /// is complete. Silence fills up to where the next window begins, so the recording gets
    /// the same windows as from a new stream.
    func startNextRecording() throws {
        let hopLength = AVAudioFramePosition(
            SoundAnalysisSpeechRegionDetector.windowDuration
                * (1 - SoundAnalysisSpeechRegionDetector.overlapFactor) * format.sampleRate
        )
        let remainder = framePosition % hopLength
        if remainder > 0 {
            try append([Float](repeating: 0, count: Int(hopLength - remainder))[...])
        }
        collector.startRecording(at: Double(framePosition) / format.sampleRate)
    }
}

enum SpeechDetectionError: LocalizedError {
    case unsupportedFormat

    var errorDescription: String? {
        "The sound classifier could not read the recording."
    }
}

private final class SpeechWindowCollector: NSObject, SNResultsObserving, Sendable {
    private struct State {
        var windows: [SpeechActivityWindow] = []
        var error: (any Error)?
        /// Where the current recording begins in the audio of the stream.
        var recordingStart: TimeInterval = 0
    }

    private let offset: TimeInterval
    private let speechLabels: Set<String>
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(offset: TimeInterval, speechLabels: Set<String>) {
        self.offset = offset
        self.speechLabels = speechLabels
    }

    var windows: [SpeechActivityWindow] { state.withLock { $0.windows } }
    var error: (any Error)? { state.withLock { $0.error } }

    func startRecording(at start: TimeInterval) {
        state.withLock {
            $0.windows = []
            $0.recordingStart = start
        }
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        func confidence(_ labels: Set<String>) -> Double {
            result.classifications.filter { labels.contains($0.identifier) }.map(\.confidence).max() ?? 0
        }
        let recordingStart = state.withLock { $0.recordingStart }
        // A window that begins earlier still holds audio of the recording before.
        guard result.timeRange.start.seconds > recordingStart - 0.001 else { return }
        let window = SpeechActivityWindow(
            start: offset + result.timeRange.start.seconds - recordingStart,
            end: offset + result.timeRange.end.seconds - recordingStart,
            speechConfidence: confidence(speechLabels),
            talkingConfidence: confidence([SoundAnalysisSpeechRegionDetector.talkingLabel]),
            bodySoundConfidence: confidence(SoundAnalysisSpeechRegionDetector.bodySoundLabels)
        )
        state.withLock { $0.windows.append(window) }
    }

    func request(_ request: SNRequest, didFailWithError error: any Error) {
        state.withLock { $0.error = error }
    }
}

/// A recording with the stretches between its speech regions taken out, and the
/// way back from its times to the recording's.
struct SpeechOnlyAudio: Sendable {
    /// Silence between two kept parts, so the engine hears a pause there.
    static let pauseBetweenParts: TimeInterval = 0.5
    /// Kept parts fade in and out over this time, so a cut does not click.
    static let fadeDuration: TimeInterval = 0.01

    struct Part: Equatable, Sendable {
        let originalStart: TimeInterval
        let start: TimeInterval
        let duration: TimeInterval
    }

    let samples: [Float]
    let parts: [Part]
    let originalDuration: TimeInterval

    /// `nil` when the regions keep the whole recording, which then needs no change.
    init?(
        samples original: [Float],
        sampleRate: Double,
        speechRegions: [ClosedRange<TimeInterval>]
    ) {
        let originalDuration = Double(original.count) / sampleRate
        var ranges: [Range<Int>] = []
        let sampleRanges = speechRegions.compactMap { region -> Range<Int>? in
            let start = max(0, min(original.count, Int((region.lowerBound * sampleRate).rounded())))
            let end = max(0, min(original.count, Int((region.upperBound * sampleRate).rounded())))
            return start < end ? start..<end : nil
        }
        for range in sampleRanges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = ranges.last, range.lowerBound <= last.upperBound {
                ranges[ranges.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                ranges.append(range)
            }
        }
        guard !ranges.isEmpty,
              ranges.reduce(0, { $0 + $1.count }) < original.count else {
            return nil
        }

        let pauseLength = Int(Self.pauseBetweenParts * sampleRate)
        let fadeLength = Int(Self.fadeDuration * sampleRate)
        var samples: [Float] = []
        samples.reserveCapacity(ranges.reduce(0) { $0 + $1.count + pauseLength })
        var parts: [Part] = []
        for (index, range) in ranges.enumerated() {
            if index > 0 {
                samples.append(contentsOf: repeatElement(0, count: pauseLength))
            }
            let partStart = samples.count
            samples.append(contentsOf: original[range])
            let length = range.count
            let fade = min(fadeLength, length / 2)
            if fade > 0 {
                for offset in 0..<fade {
                    let gain = Float(offset) / Float(fade)
                    if range.lowerBound > 0 {
                        samples[partStart + offset] *= gain
                    }
                    if range.upperBound < original.count {
                        samples[partStart + length - 1 - offset] *= gain
                    }
                }
            }
            parts.append(Part(
                originalStart: Double(range.lowerBound) / sampleRate,
                start: Double(partStart) / sampleRate,
                duration: Double(length) / sampleRate
            ))
        }

        self.samples = samples
        self.parts = parts
        self.originalDuration = originalDuration
    }

    /// The recording's time for a start time in `samples`. A start in a pause
    /// belongs to the speech after it.
    func originalStart(_ time: TimeInterval) -> TimeInterval {
        guard time.isFinite, let last = parts.last else { return time }
        guard let part = parts.first(where: { time < $0.start + $0.duration }) else {
            return last.originalStart + last.duration
        }
        return part.originalStart + max(0, time - part.start)
    }

    /// The recording's time for an end time in `samples`. An end in a pause
    /// belongs to the speech before it.
    func originalEnd(_ time: TimeInterval) -> TimeInterval {
        guard time.isFinite, let first = parts.first else { return time }
        guard let part = parts.last(where: { $0.start < time }) else {
            return first.originalStart
        }
        return part.originalStart + min(time - part.start, part.duration)
    }

    /// The result with segment and word times on the recording's timeline.
    func restoringOriginalTimes(of result: TranscriptionResult) -> TranscriptionResult {
        TranscriptionResult(
            text: result.text,
            detectedLanguage: result.detectedLanguage,
            duration: originalDuration,
            processingTime: result.processingTime,
            engineUsed: result.engineUsed,
            segments: result.segments.map { segment in
                let (start, end) = originalRange(segment.start, segment.end)
                return TranscriptionSegment(
                    text: segment.text,
                    start: start,
                    end: end,
                    speakerLabel: segment.speakerLabel,
                    speakerConfidence: segment.speakerConfidence
                )
            },
            words: result.words.map { word in
                let (start, end) = originalRange(word.start, word.end)
                return TranscriptionWord(text: word.text, start: start, end: end)
            }
        )
    }

    /// An engine's progress through `samples` as progress through the recording.
    func restoringOriginalTimes(
        of progress: PluginTranscriptionSourceProgress
    ) -> PluginTranscriptionSourceProgress {
        PluginTranscriptionSourceProgress(
            processedDuration: progress.processedDuration >= progress.totalDuration
                ? originalDuration
                : originalEnd(progress.processedDuration),
            totalDuration: originalDuration,
            previewText: progress.previewText
        )
    }

    /// Text that lies entirely in a pause keeps a zero length.
    private func originalRange(
        _ start: TimeInterval,
        _ end: TimeInterval
    ) -> (start: TimeInterval, end: TimeInterval) {
        let originalStart = originalStart(start)
        let originalEnd = originalEnd(end)
        guard originalStart.isFinite, originalEnd.isFinite else {
            return (originalStart, originalEnd)
        }
        return (originalStart, max(originalStart, originalEnd))
    }
}

/// What a recording sends to its engine after speech detection.
enum SpeechSelection: Sendable {
    /// It is speech throughout, or detection failed.
    case wholeRecording
    case speechOnly(SpeechOnlyAudio)
    case noSpeech

    var speechOnlyAudio: SpeechOnlyAudio? {
        if case .speechOnly(let audio) = self { audio } else { nil }
    }
}

extension TranscriptionResult {
    /// The result for a file without speech, as an engine returns it that hears nothing.
    static func withoutSpeech(samples: [Float], engineUsed: String) -> TranscriptionResult {
        TranscriptionResult(
            text: "",
            detectedLanguage: nil,
            duration: Double(samples.count) / AudioRecorderService.transcriptionSampleRate,
            processingTime: 0,
            engineUsed: engineUsed,
            segments: []
        )
    }
}

extension SpeechRegionDetecting {
    /// Picks the speech of 16 kHz mono `samples`. Only a cancellation throws: when
    /// detection fails, the whole recording is transcribed.
    func selectSpeech(in samples: [Float], logger: Logger) async throws -> SpeechSelection {
        let regions: [ClosedRange<TimeInterval>]
        do {
            regions = try await speechRegions(in: samples)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning(
                "Speech detection failed; transcribing the whole recording: \(error.localizedDescription, privacy: .public)"
            )
            return .wholeRecording
        }
        try Task.checkCancellation()
        guard !regions.isEmpty else {
            logger.info("Speech detection found no speech")
            return .noSpeech
        }

        // Copying a long recording would hold up the main actor.
        let speechOnlyAudio = await Task.detached(priority: .userInitiated) {
            SpeechOnlyAudio(
                samples: samples,
                sampleRate: AudioRecorderService.transcriptionSampleRate,
                speechRegions: regions
            )
        }.value
        try Task.checkCancellation()
        guard let speechOnlyAudio else { return .wholeRecording }
        logger.info(
            "Transcribing speech only [parts=\(speechOnlyAudio.parts.count, privacy: .public), speechDuration=\(Double(speechOnlyAudio.samples.count) / AudioRecorderService.transcriptionSampleRate, privacy: .public), audioDuration=\(speechOnlyAudio.originalDuration, privacy: .public)]"
        )
        return .speechOnly(speechOnlyAudio)
    }

    /// Transcribes a recording that already has its text again, for the times of its words.
    /// An engine writes text into long pauses, which would move those times, so it gets
    /// only the speech. The text says that there is speech, so when none is detected, the
    /// engine gets the whole recording.
    @MainActor
    func transcribingSpeechOnly(
        of samples: [Float],
        logger: Logger,
        transcribe: @MainActor ([Float]) async throws -> TranscriptionResult
    ) async throws -> TranscriptionResult {
        let speechOnlyAudio = try await selectSpeech(in: samples, logger: logger).speechOnlyAudio
        let result = try await transcribe(speechOnlyAudio?.samples ?? samples)
        return speechOnlyAudio?.restoringOriginalTimes(of: result) ?? result
    }
}

/// A long recording cut into parts for a local engine. Such an engine runs one
/// transcription at a time, so a whole meeting would keep a dictation waiting for
/// minutes; between two parts the dictation goes first (#2144). Each cut lies in the
/// quietest moment near the end of its part, and the parts' results become one again.
enum RecorderTranscriptionParts {
    /// The longest part before its end moves back to a quiet moment.
    static let partDuration: TimeInterval = 120
    /// The cut lies within this time before a part's longest end.
    static let cutSearchDuration: TimeInterval = 30
    /// The stretch whose quiet decides a cut, longer than the gaps inside a word.
    static let quietStretchDuration: TimeInterval = 0.4
    /// The step between the stretches compared.
    static let quietStretchStep: TimeInterval = 0.05

    /// The parts as consecutive sample ranges that cover all of `samples`. A rest of
    /// up to one search length stays in the last part rather than making a short one.
    static func ranges(in samples: [Float], sampleRate: Double) -> [Range<Int>] {
        let partLength = Int(partDuration * sampleRate)
        let searchLength = Int(cutSearchDuration * sampleRate)
        let step = max(1, Int(quietStretchStep * sampleRate))
        let stepsPerStretch = max(1, Int((quietStretchDuration / quietStretchStep).rounded()))
        guard partLength > searchLength, searchLength >= step * stepsPerStretch else {
            return [0..<samples.count]
        }

        var ranges: [Range<Int>] = []
        var start = 0
        samples.withUnsafeBufferPointer { samples in
            while samples.count - start > partLength + searchLength {
                let searchStart = start + partLength - searchLength
                let cut = quietestStretchCenter(
                    in: samples,
                    from: searchStart,
                    stepCount: searchLength / step,
                    step: step,
                    stepsPerStretch: stepsPerStretch
                )
                ranges.append(start..<cut)
                start = cut
            }
        }
        ranges.append(start..<samples.count)
        return ranges
    }

    /// The middle of the quietest stretch; of equally quiet ones, the latest, so a
    /// part stays close to its longest length.
    private static func quietestStretchCenter(
        in samples: UnsafeBufferPointer<Float>,
        from searchStart: Int,
        stepCount: Int,
        step: Int,
        stepsPerStretch: Int
    ) -> Int {
        var stepEnergies = [Double](repeating: 0, count: stepCount)
        for index in 0..<stepCount {
            let stepStart = searchStart + index * step
            var energy = 0.0
            for sample in samples[stepStart..<(stepStart + step)] {
                energy += Double(sample * sample)
            }
            stepEnergies[index] = energy
        }

        var stretchEnergy = stepEnergies[0..<stepsPerStretch].reduce(0, +)
        var quietestEnergy = stretchEnergy
        var quietestIndex = 0
        for index in stride(from: 1, through: stepCount - stepsPerStretch, by: 1) {
            stretchEnergy += stepEnergies[index + stepsPerStretch - 1] - stepEnergies[index - 1]
            if stretchEnergy <= quietestEnergy {
                quietestEnergy = stretchEnergy
                quietestIndex = index
            }
        }
        return searchStart + quietestIndex * step + stepsPerStretch * step / 2
    }

    /// The parts' results as one result, with times on the timeline of the audio that
    /// was cut. `parts` holds each part's start in that audio, in order.
    static func joined(_ parts: [(start: TimeInterval, result: TranscriptionResult)]) -> TranscriptionResult? {
        guard let first = parts.first, let last = parts.last else { return nil }
        var text = ""
        for part in parts {
            let partText = part.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !partText.isEmpty else { continue }
            if let end = text.last, let next = partText.first {
                text += writesWithoutSpaces(end) && writesWithoutSpaces(next) ? "" : " "
            }
            text += partText
        }

        // A language detected per part: the one heard longest describes the recording.
        var languageDurations: [String: TimeInterval] = [:]
        var languageOrder: [String] = []
        for part in parts {
            guard let language = part.result.detectedLanguage else { continue }
            if languageDurations[language] == nil { languageOrder.append(language) }
            languageDurations[language, default: 0] += part.result.duration
        }
        let detectedLanguage = languageOrder.max { languageDurations[$0, default: 0] < languageDurations[$1, default: 0] }

        return TranscriptionResult(
            text: text,
            detectedLanguage: detectedLanguage,
            duration: last.start + last.result.duration,
            processingTime: parts.reduce(0) { $0 + $1.result.processingTime },
            engineUsed: first.result.engineUsed,
            segments: parts.flatMap { part in
                part.result.segments.map { segment in
                    TranscriptionSegment(
                        text: segment.text,
                        start: segment.start + part.start,
                        end: segment.end + part.start,
                        speakerLabel: segment.speakerLabel,
                        speakerConfidence: segment.speakerConfidence
                    )
                }
            },
            words: parts.flatMap { part in
                part.result.words.map { word in
                    TranscriptionWord(text: word.text, start: word.start + part.start, end: word.end + part.start)
                }
            }
        )
    }

    /// Chinese and Japanese text runs on without spaces, also from one part into the next.
    private static let unspacedScript = try? NSRegularExpression(
        pattern: #"[\p{scx=Han}\p{scx=Hiragana}\p{scx=Katakana}]"#
    )

    private static func writesWithoutSpaces(_ character: Character) -> Bool {
        let text = String(character)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return unspacedScript?.firstMatch(in: text, options: [.anchored], range: range) != nil
    }
}
