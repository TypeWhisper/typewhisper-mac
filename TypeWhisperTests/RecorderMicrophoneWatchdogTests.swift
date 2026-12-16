import Accelerate
import AVFoundation
import XCTest
@testable import TypeWhisper

final class RecorderMicrophoneRepetitionDetectorTests: XCTestCase {
    private let sampleRate = 16_000

    /// #1863: from minute 16 the mic channel held the same short piece of audio to the end.
    func testFindsAFrozenLoopAndWhereItStarted() {
        var noise = TestNoise(seed: 0x1863)
        var samples = speechLikeAudio(seconds: 10, noise: &noise)
        let loop = Array(samples.suffix(5_920))
        for index in 0..<(20 * sampleRate) {
            // A loop that went through voice processing is not bit-exact anymore.
            samples.append(loop[index % loop.count] + noise.next() * 1e-5)
        }

        let lag = samples.withUnsafeBufferPointer {
            RecorderMicrophoneRepetitionDetector.repeatingLag(in: $0)
        }
        XCTAssertEqual(lag, loop.count)

        let repeatingCount = samples.withUnsafeBufferPointer {
            RecorderMicrophoneRepetitionDetector.repeatingSampleCount(in: $0, lag: loop.count)
        }
        XCTAssertEqual(samples.count - repeatingCount, 10 * sampleRate)
    }

    func testSpeechAndSilenceDoNotRepeat() {
        var noise = TestNoise(seed: 7)
        let speech = speechLikeAudio(seconds: 30, noise: &noise)
        let silence = [Float](repeating: 0, count: 30 * sampleRate)

        for samples in [speech, silence] {
            let lag = samples.withUnsafeBufferPointer {
                RecorderMicrophoneRepetitionDetector.repeatingLag(in: $0)
            }
            XCTAssertNil(lag)
        }
    }

    /// A muted interface that outputs a constant offset, or a quiet mains hum on a clean input,
    /// repeats at every multiple of its period, but the capture is not frozen.
    func testSteadyOffsetAndHumAreNotAFrozenCapture() {
        var noise = TestNoise(seed: 50)
        let offset = [Float](repeating: -1 / 32_768, count: 30 * sampleRate)
        let hums = [50.0, 60.0].map { frequency in
            (0..<(30 * sampleRate)).map { index in
                Float(0.001 * sin(2 * .pi * frequency * Double(index) / Double(sampleRate))) + noise.next() * 1e-5
            }
        }

        for samples in [offset] + hums {
            let lag = samples.withUnsafeBufferPointer {
                RecorderMicrophoneRepetitionDetector.repeatingLag(in: $0)
            }
            XCTAssertNil(lag)
        }
    }

    /// A ringtone that plays again through loudspeakers repeats, but the room noise between its
    /// repeats is new each time, so it never repeats long enough to count as a frozen capture.
    func testSoundRepeatedThroughLoudspeakersIsNotAFrozenCapture() {
        var noise = TestNoise(seed: 42)
        let burst = (0..<sampleRate).map { index in
            noise.next() * 0.2 * Float(sin(Double.pi * Double(index) / Double(sampleRate)))
        }
        var samples: [Float] = []
        for _ in 0..<10 {
            samples += [Float](repeating: 0, count: 2 * sampleRate)
            samples += burst
        }
        for index in samples.indices {
            samples[index] += noise.next() * 1e-3
        }

        let lag = samples.withUnsafeBufferPointer {
            RecorderMicrophoneRepetitionDetector.repeatingLag(in: $0)
        }
        XCTAssertEqual(lag, 3 * sampleRate, "the burst itself repeats closely enough")

        let repeatingCount = samples.withUnsafeBufferPointer {
            RecorderMicrophoneRepetitionDetector.repeatingSampleCount(in: $0, lag: 3 * sampleRate)
        }
        XCTAssertLessThan(
            Double(repeatingCount) / Double(sampleRate),
            RecorderMicrophoneWatchdogPolicy.repetitionDuration / 10
        )
    }

    /// The search skips lags where the anchor's eight loudest samples alone already differ by
    /// more than the limit. It must still return the lag that comparing every lag returns, here
    /// for loops in the steady range below the shortest lag, at its edge, in between and at the
    /// longest lag, bit-exact or with noise on both sides of the limit.
    func testScreenedSearchFindsTheLagOfAFullSearch() {
        var noise = TestNoise(seed: 0x1864)
        let configuration = RecorderMicrophoneRepetitionDetector.Configuration()
        let speech = speechLikeAudio(seconds: 14, noise: &noise)
        let white = (0..<(14 * sampleRate)).map { _ in noise.next() * 0.1 }
        let hum = (0..<(14 * sampleRate)).map { index in
            Float(0.001 * sin(2 * .pi * 50 * Double(index) / Double(sampleRate))) + noise.next() * 1e-5
        }
        let loopLengths = [
            300, configuration.minimumLag - 1, configuration.minimumLag, configuration.minimumLag + 1,
            5_920, 37_013, configuration.maximumLag,
        ]
        var signals = [speech, white, hum]
        for loopLength in loopLengths {
            for loopNoise: Float in [0, 1e-5, 1e-3, 3e-3] {
                signals.append(frozen(speech, loopLength: loopLength, noise: loopNoise, using: &noise))
            }
        }

        let lags = signals.map { assertSameLagAsFullSearch(in: $0, configuration: configuration) }
        XCTAssertTrue(lags.contains(nil))
        XCTAssertTrue(lags.contains(configuration.minimumLag))
        XCTAssertTrue(lags.contains(configuration.maximumLag))
    }

    /// The earlier copy differs from the probe only at the anchor's eight loudest samples, by
    /// squares that add up to the limit within a few rounding steps. The screening adds these
    /// squares in another order than vDSP_distancesq and must not skip a lag that still matches,
    /// so the search finds the first copy below the limit and the unchanged second copy above it.
    func testScreenedSearchKeepsALagThatMatchesWithinRounding() {
        var noise = TestNoise(seed: 0x1866)
        let configuration = RecorderMicrophoneRepetitionDetector.Configuration()
        let loopLength = 9_000
        let looped = frozen(speechLikeAudio(seconds: 4, noise: &noise), loopLength: loopLength, noise: 0, using: &noise)
        guard let probe = looped.withUnsafeBufferPointer({ FullSearch.probe(in: $0, configuration: configuration) }) else {
            return XCTFail("the probe is too quiet")
        }
        let loudestOffsets = (0..<FullSearch.anchorLength)
            .sorted { abs(looped[probe.anchorStart + $0]) > abs(looped[probe.anchorStart + $1]) }
            .prefix(8)

        var lags: Set<Int?> = []
        for step in -20...20 {
            var samples = looped
            // Unequal squares, so the order in which they are added changes the rounded sum.
            let squares = probe.limit * (1 + Float(step) * 5e-7)
            for (position, offset) in loudestOffsets.enumerated() {
                let difference = (squares * Float(position + 1) / 36).squareRoot()
                samples[probe.anchorStart + offset - loopLength] += position.isMultiple(of: 2) ? difference : -difference
            }
            lags.insert(assertSameLagAsFullSearch(in: samples, configuration: configuration))
        }
        XCTAssertEqual(lags, [loopLength, 2 * loopLength])
    }

    /// Loops of random length with random noise at the Recorder's 48 kHz, on speech-like audio
    /// played three times as fast.
    func testScreenedSearchFindsTheLagOfAFullSearchOnRandomLoopsAt48kHz() {
        var noise = TestNoise(seed: 0x1867)
        let configuration = RecorderMicrophoneRepetitionDetector.Configuration(sampleRate: 48_000)
        let audio = speechLikeAudio(seconds: 3 * 13, noise: &noise)

        var lags: [Int?] = []
        for _ in 0..<12 {
            let loopLength = configuration.minimumLag + Int(abs(noise.next()) * Float(configuration.maximumLag / 2))
            let loopNoise = 1e-3 * pow(10, noise.next())
            let samples = frozen(audio, loopLength: loopLength, noise: loopNoise, using: &noise)
            lags.append(assertSameLagAsFullSearch(in: samples, configuration: configuration))
        }
        XCTAssertTrue(lags.contains(nil))
        XCTAssertTrue(lags.contains { $0 != nil })
    }

    /// Noise shaped like speech: bursts and pauses that never repeat.
    private func speechLikeAudio(seconds: Int, noise: inout TestNoise) -> [Float] {
        (0..<(seconds * sampleRate)).map { index in
            let time = Double(index) / Double(sampleRate)
            let envelope = 0.15 * abs(sin(2 * .pi * 2.3 * time) * sin(2 * .pi * 0.7 * time)) + 0.000_5
            return noise.next() * Float(envelope)
        }
    }

    /// `audio` that freezes after one second like RecorderMicrophoneDebugFault `repeat`: the next
    /// `loopLength` samples play over and over, each sample with new noise of amplitude `noise`.
    private func frozen(_ audio: [Float], loopLength: Int, noise: Float, using generator: inout TestNoise) -> [Float] {
        let loop = Array(audio[sampleRate..<(sampleRate + loopLength)])
        var samples = audio
        for index in (sampleRate + loopLength)..<samples.count {
            samples[index] = loop[(index - sampleRate) % loopLength] + noise * generator.next()
        }
        return samples
    }

    @discardableResult
    private func assertSameLagAsFullSearch(
        in samples: [Float],
        configuration: RecorderMicrophoneRepetitionDetector.Configuration,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Int? {
        let lag = samples.withUnsafeBufferPointer {
            RecorderMicrophoneRepetitionDetector.repeatingLag(in: $0, configuration: configuration)
        }
        let fullSearchLag = samples.withUnsafeBufferPointer {
            FullSearch.lag(in: $0, configuration: configuration)
        }
        XCTAssertEqual(lag, fullSearchLag, file: file, line: line)
        return lag
    }
}

final class RecorderMicrophoneSilencedFinalizationTests: XCTestCase {
    /// The finished recording keeps silence where the microphone repeated frozen audio; the
    /// system audio track is untouched.
    func testSeparateTracksSilenceTheRepeatedMicrophoneFrames() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecorderMicrophoneSilencedFinalizationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let micURL = directory.appendingPathComponent("mic.wav")
        let systemURL = directory.appendingPathComponent("system.wav")
        let outputURL = directory.appendingPathComponent("Recording.wav")
        try writeConstantWAV(to: micURL, value: 0.5, channels: 1, frameCount: 48_000)
        try writeConstantWAV(to: systemURL, value: 0.25, channels: 2, frameCount: 48_000)

        let service = AudioRecorderService()
        let finishedURL = await service.finalizeRecording(AudioRecorderService.StoppedRecording(
            finalOutputURL: outputURL,
            micTempURL: micURL,
            systemTempURL: systemURL,
            outputFormat: .wav,
            trackMode: .separate,
            micDuckingMode: .off,
            transcriptionSamples: [],
            usesFinalizationOverride: false,
            micSilencedFrameRanges: [12_000..<36_000]
        ))
        XCTAssertEqual(finishedURL, outputURL)

        let file = try AVAudioFile(forReading: outputURL)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ))
        try file.read(into: buffer)
        guard buffer.frameLength == 48_000, buffer.format.channelCount == 2 else {
            XCTFail("The recording has \(buffer.frameLength) frames in \(buffer.format.channelCount) channels")
            return
        }
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in [0, 11_999, 36_000, 47_999] {
            XCTAssertEqual(channels[0][frame], 0.5, accuracy: 0.001, "mic frame \(frame)")
        }
        for frame in [12_000, 24_000, 35_999] {
            XCTAssertEqual(channels[0][frame], 0, "mic frame \(frame)")
        }
        for frame in [0, 24_000, 47_999] {
            XCTAssertEqual(channels[1][frame], 0.25, accuracy: 0.001, "system frame \(frame)")
        }
    }

    /// A recording mixed after the stop still carries its start as its creation date, which
    /// `{{DATE}}` and `{{TIME}}` of exports and the Recorder list read.
    func testFinishedRecordingIsDatedByItsStart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecorderStartDateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let micURL = directory.appendingPathComponent("mic.wav")
        let systemURL = directory.appendingPathComponent("system.wav")
        let outputURL = directory.appendingPathComponent("Recording.m4a")
        try writeConstantWAV(to: micURL, value: 0.5, channels: 1, frameCount: 48_000)
        try writeConstantWAV(to: systemURL, value: 0.25, channels: 2, frameCount: 48_000)
        let startedAt = Date(timeIntervalSince1970: 1_797_418_800)

        let finishedURL = await AudioRecorderService().finalizeRecording(AudioRecorderService.StoppedRecording(
            finalOutputURL: outputURL,
            micTempURL: micURL,
            systemTempURL: systemURL,
            outputFormat: .m4a,
            trackMode: .mixed,
            micDuckingMode: .off,
            transcriptionSamples: [],
            usesFinalizationOverride: false,
            startedAt: startedAt
        ))

        XCTAssertEqual(finishedURL, outputURL)
        let created = try FileManager.default.attributesOfItem(atPath: outputURL.path)[.creationDate] as? Date
        XCTAssertEqual(try XCTUnwrap(created).timeIntervalSince1970, startedAt.timeIntervalSince1970, accuracy: 1)
    }

    private func writeConstantWAV(to url: URL, value: Float, channels: AVAudioChannelCount, frameCount: Int) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(frameCount)
        ))
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(channels) {
            channelData[channel].update(repeating: value, count: frameCount)
        }
        try file.write(from: buffer)
    }
}

/// RecorderMicrophoneRepetitionDetector.repeatingLag as #1864 added it, before lags were
/// screened: every lag from the shortest on, compared at the anchor and then over the whole probe.
private enum FullSearch {
    static let anchorLength = 32

    struct Probe {
        let anchorStart: Int
        let limit: Float
    }

    /// The anchor's position in `samples` and the matching limit, or nil where the search gives
    /// up before comparing.
    static func probe(
        in samples: UnsafeBufferPointer<Float>,
        configuration: RecorderMicrophoneRepetitionDetector.Configuration
    ) -> Probe? {
        let probeLength = configuration.probeLength
        guard probeLength >= anchorLength,
              configuration.minimumLag > 0,
              let base = samples.baseAddress,
              samples.count >= probeLength + configuration.minimumLag else { return nil }
        let probeStart = samples.count - probeLength
        let probe = base + probeStart
        var mean: Float = 0
        vDSP_meanv(probe, 1, &mean, vDSP_Length(probeLength))
        var meanSquare: Float = 0
        vDSP_measqv(probe, 1, &meanSquare, vDSP_Length(probeLength))
        let varyingMeanSquare = meanSquare - mean * mean
        guard varyingMeanSquare >= configuration.minimumProbeMeanSquare else { return nil }

        var loudestOffset = 0
        if probeLength > anchorLength {
            var energy: Float = 0
            for index in 0..<anchorLength {
                energy += probe[index] * probe[index]
            }
            var loudestEnergy = energy
            for offset in 1...(probeLength - anchorLength) {
                let leaving = probe[offset - 1]
                let entering = probe[offset + anchorLength - 1]
                energy += entering * entering - leaving * leaving
                if energy > loudestEnergy {
                    loudestEnergy = energy
                    loudestOffset = offset
                }
            }
        }
        return Probe(
            anchorStart: probeStart + loudestOffset,
            limit: varyingMeanSquare * Float(probeLength) * configuration.relativeResidual
        )
    }

    static func lag(
        in samples: UnsafeBufferPointer<Float>,
        configuration: RecorderMicrophoneRepetitionDetector.Configuration
    ) -> Int? {
        guard let probe = probe(in: samples, configuration: configuration),
              let base = samples.baseAddress else { return nil }
        let probeLength = configuration.probeLength
        let probeStart = samples.count - probeLength
        let maximumLag = min(configuration.maximumLag, probeStart)
        guard maximumLag >= configuration.minimumLag else { return nil }

        func matches(_ lag: Int) -> Bool {
            let anchor = base + probe.anchorStart
            var anchorResidual: Float = 0
            vDSP_distancesq(anchor, 1, anchor - lag, 1, &anchorResidual, vDSP_Length(anchorLength))
            guard anchorResidual <= probe.limit else { return false }
            var total: Float = 0
            var offset = 0
            while offset < probeLength {
                let length = min(512, probeLength - offset)
                var chunk: Float = 0
                let start = base + probeStart + offset
                vDSP_distancesq(start, 1, start - lag, 1, &chunk, vDSP_Length(length))
                total += chunk
                if total > probe.limit { return false }
                offset += length
            }
            return total <= probe.limit
        }

        let steadyLags = max(1, configuration.steadySignalStartLag)..<configuration.minimumLag
        guard !steadyLags.contains(where: matches) else { return nil }
        return (configuration.minimumLag...maximumLag).first(where: matches)
    }
}

/// Repeatable white noise in -1...1 (xorshift).
private struct TestNoise {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> Float {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Float(state >> 40) / Float(1 << 23) - 1
    }
}
