import AVFoundation
import XCTest
@testable import TypeWhisper

final class RecorderTranscriptionBufferTests: XCTestCase {
    func testRecentBufferReturnsTailForMicOnlySource() {
        var buffer = RecorderTranscriptionBuffer()
        buffer.appendMic((0..<8).map(Float.init))

        let recent = buffer.recentBuffer(
            maxSampleCount: 3,
            micEnabled: true,
            systemAudioEnabled: false,
            mixer: { _, _, _ in
                XCTFail("mixer should not be used for mic-only buffers")
                return []
            }
        )

        XCTAssertEqual(recent, [5, 6, 7])
    }

    func testDeltaUsesMixedSampleCountAsNextOffset() {
        var buffer = RecorderTranscriptionBuffer()
        buffer.appendMic([1, 2])
        buffer.appendSystem([10, 20, 30, 40])

        let delta = buffer.delta(
            since: 3,
            micEnabled: true,
            systemAudioEnabled: true,
            mixer: { range, micSamples, systemSamples in
                range.map { index in
                    let micSample = index < micSamples.count ? micSamples[index] : 0
                    let systemSample = index < systemSamples.count ? systemSamples[index] : 0
                    return micSample + systemSample
                }
            }
        )

        XCTAssertEqual(delta.nextOffset, 4)
        XCTAssertEqual(delta.samples, [40])
    }

    func testMixedRecentBufferUsesTailRangeOnly() {
        var buffer = RecorderTranscriptionBuffer()
        buffer.appendMic([1, 2, 3, 4])
        buffer.appendSystem([10, 20, 30, 40])

        var capturedRange: Range<Int>?
        let recent = buffer.recentBuffer(
            maxSampleCount: 2,
            micEnabled: true,
            systemAudioEnabled: true,
            mixer: { range, micSamples, systemSamples in
                capturedRange = range
                return range.map { index in
                    micSamples[index] + systemSamples[index]
                }
            }
        )

        XCTAssertEqual(capturedRange, 2..<4)
        XCTAssertEqual(recent, [33, 44])
    }

    func testMixedDeltaReturnsOnlyRequestedSlice() {
        var buffer = RecorderTranscriptionBuffer()
        buffer.appendMic([1, 2, 3, 4])
        buffer.appendSystem([10, 20])

        let delta = buffer.delta(
            since: 1,
            micEnabled: true,
            systemAudioEnabled: true,
            mixer: { range, micSamples, systemSamples in
                range.map { index in
                    let micSample = index < micSamples.count ? micSamples[index] : 0
                    let systemSample = index < systemSamples.count ? systemSamples[index] : 0
                    return micSample + systemSample
                }
            }
        )

        XCTAssertEqual(delta.nextOffset, 4)
        XCTAssertEqual(delta.samples, [22, 3, 4])
    }
}

final class RecorderTranscriptionResamplerTests: XCTestCase {
    /// A microphone in 512-frame IO buffers at 48 kHz lost 0.4 % of its samples,
    /// so its own-speech ranges drifted 14 seconds an hour from the recording.
    func testKeepsTimeAcrossBuffersThatDontDivideEvenly() throws {
        for (sampleRate, frames) in [(48_000.0, 512), (44_100.0, 512), (48_000.0, 4096)] {
            let format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ))
            let resampler = try XCTUnwrap(RecorderTranscriptionResampler(inputFormat: format, sampleRate: 16_000))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = AVAudioFrameCount(frames)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            var phase = 0.0
            var inputFrames = 0
            var outputFrames = 0
            while Double(inputFrames) < sampleRate * 60 {
                for index in 0..<frames {
                    channel[index] = Float(sin(phase)) * 0.3
                    phase += 2 * .pi * 440 / sampleRate
                }
                outputFrames += resampler.convert(buffer).count
                inputFrames += frames
            }

            // Only the converter's filter delay of a few frames is missing.
            let expected = Double(inputFrames) * 16_000 / sampleRate
            XCTAssertEqual(Double(outputFrames), expected, accuracy: 32, "\(sampleRate) Hz, \(frames)-frame buffers")
        }
    }

    /// The output buffer is filled again on every call, so the samples must match a
    /// conversion with a new output buffer per call.
    func testReusedOutputBufferGivesTheSameSamples() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let target = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        let resampler = try XCTUnwrap(RecorderTranscriptionResampler(inputFormat: format, sampleRate: 16_000))
        let reference = try XCTUnwrap(AVAudioConverter(from: format, to: target))
        var phase = 0.0
        for frames in [512, 512, 480, 4_096, 471, 1, 512, 2_048, 512] {
            let buffer = try makeToneBuffer(format: format, frames: frames, phase: &phase)
            let output = try XCTUnwrap(AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount((Double(frames) / 3).rounded(.up))
                    + RecorderTranscriptionResampler.headroomFrames
            ))
            let expected = AudioInputSliceConverter.convert(buffer, with: reference, into: output) ?? []
            XCTAssertEqual(resampler.convert(buffer), expected, "\(frames)-frame buffer")
        }
    }

    /// Each buffer stays referenced until the next call instead of being freed right
    /// after its conversion, and is released then.
    func testKeepsTheLastBufferUntilTheNextCall() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let resampler = try XCTUnwrap(RecorderTranscriptionResampler(inputFormat: format, sampleRate: 16_000))
        var phase = 0.0
        weak var first: AVAudioPCMBuffer?
        try autoreleasepool {
            let buffer = try makeToneBuffer(format: format, frames: 512, phase: &phase)
            first = buffer
            XCTAssertFalse(resampler.convert(buffer).isEmpty)
        }
        XCTAssertNotNil(first)

        try autoreleasepool {
            _ = resampler.convert(try makeToneBuffer(format: format, frames: 512, phase: &phase))
        }
        XCTAssertNil(first)
    }

    private func makeToneBuffer(format: AVAudioFormat, frames: Int, phase: inout Double) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<frames {
            channel[index] = Float(sin(phase)) * 0.3
            phase += 2 * .pi * 440 / format.sampleRate
        }
        return buffer
    }
}

final class RecorderLiveEchoTests: XCTestCase {
    private let sampleRate = 16_000.0

    /// Bursts of uneven length from `start`, like words, as a tone `delay` seconds late.
    private func speech(duration: TimeInterval, from start: TimeInterval, every gap: TimeInterval, level: Float, delay: TimeInterval = 0) -> [Float] {
        let lengths = [0.21, 0.35, 0.18, 0.42, 0.27, 0.5, 0.24, 0.31]
        var words: [ClosedRange<TimeInterval>] = []
        var time = start
        var index = 0
        while time < duration {
            let length = lengths[index % lengths.count]
            words.append(time...(time + length))
            time += length + gap * Double(1 + index % 3) / 2
            index += 1
        }
        return (0..<Int(duration * sampleRate)).map { sample in
            let time = Double(sample) / sampleRate - delay
            return (words.contains { $0.contains(time) } ? level : 0.0005) * Float(sin(Double(sample) * 0.3))
        }
    }

    /// The live mix stops ducking once the recording shows that the
    /// microphone doesn't hear the system audio, and keeps it near loudspeakers.
    func testLiveMixMeasuresWhetherTheMicrophoneHearsTheSystemAudio() {
        let remote = speech(duration: 20, from: 1, every: 0.6, level: 0.3)
        let user = speech(duration: 20, from: 1.3, every: 0.9, level: 0.05)
        let echo = speech(duration: 20, from: 1, every: 0.6, level: 0.05, delay: 0.24)

        var headset = RecorderTranscriptionBuffer()
        headset.appendMic(Array(user.prefix(Int(5 * sampleRate))))
        headset.appendSystem(Array(remote.prefix(Int(5 * sampleRate))))
        headset.measureLiveEcho(sampleRate: sampleRate)
        XCTAssertNil(headset.liveMicrophoneHearsSystemAudio, "less than the measuring interval")

        headset.appendMic(Array(user.dropFirst(Int(5 * sampleRate))))
        headset.appendSystem(Array(remote.dropFirst(Int(5 * sampleRate))))
        headset.measureLiveEcho(sampleRate: sampleRate)
        XCTAssertEqual(headset.liveMicrophoneHearsSystemAudio, false)

        var loudspeakers = RecorderTranscriptionBuffer()
        loudspeakers.appendMic(zip(user, echo).map { $0 + $1 })
        loudspeakers.appendSystem(remote)
        loudspeakers.measureLiveEcho(sampleRate: sampleRate)
        XCTAssertEqual(loudspeakers.liveMicrophoneHearsSystemAudio, true)

        loudspeakers.reset()
        XCTAssertNil(loudspeakers.liveMicrophoneHearsSystemAudio)
    }

    /// The live mix measures again after every ten seconds of new audio,
    /// over the last minute only, and keeps its answer through a minute
    /// with nothing to measure.
    func testLiveEchoIsMeasuredEveryTenSecondsOverTheLastMinute() {
        let remote = speech(duration: 20, from: 1, every: 0.6, level: 0.3)
        let user = speech(duration: 20, from: 1.3, every: 0.9, level: 0.05)
        let echo = speech(duration: 20, from: 1, every: 0.6, level: 0.05, delay: 0.24)
        let loudspeakers = zip(user, echo).map { $0 + $1 }
        let tenSeconds = Int(10 * sampleRate)
        var buffer = RecorderTranscriptionBuffer()

        buffer.appendMic(Array(loudspeakers.prefix(tenSeconds - 1)))
        buffer.appendSystem(Array(remote.prefix(tenSeconds - 1)))
        buffer.measureLiveEcho(sampleRate: sampleRate)
        XCTAssertNil(buffer.liveMicrophoneHearsSystemAudio, "one sample short of ten seconds")

        buffer.appendMic([loudspeakers[tenSeconds - 1]])
        buffer.appendSystem([remote[tenSeconds - 1]])
        buffer.measureLiveEcho(sampleRate: sampleRate)
        XCTAssertEqual(buffer.liveMicrophoneHearsSystemAudio, true, "at ten seconds")

        buffer.appendMic(Array(loudspeakers[tenSeconds...]))
        buffer.appendSystem(Array(remote[tenSeconds...]))
        buffer.measureLiveEcho(sampleRate: sampleRate)
        for _ in 0..<9 {
            buffer.appendMic(loudspeakers)
            buffer.appendSystem(remote)
            buffer.measureLiveEcho(sampleRate: sampleRate)
        }

        // Headphones from here on: once the loudspeaker part has left the
        // last minute, the microphone doesn't hear the system audio, although
        // the whole recording is mostly loudspeaker echo.
        for _ in 0..<3 {
            buffer.appendMic(user)
            buffer.appendSystem(remote)
            buffer.measureLiveEcho(sampleRate: sampleRate)
        }
        XCTAssertEqual(buffer.liveMicrophoneHearsSystemAudio, false)

        // A minute without system audio leaves nothing to measure.
        let silentMinute = [Float](repeating: 0, count: Int(60 * sampleRate))
        buffer.appendMic(silentMinute)
        buffer.appendSystem(silentMinute)
        buffer.measureLiveEcho(sampleRate: sampleRate)
        XCTAssertEqual(buffer.liveMicrophoneHearsSystemAudio, false)

        buffer.reset()
        buffer.appendMic(loudspeakers)
        buffer.appendSystem(remote)
        buffer.measureLiveEcho(sampleRate: sampleRate)
        XCTAssertEqual(buffer.liveMicrophoneHearsSystemAudio, true)
    }
}

final class SystemAudioSampleProcessorTests: XCTestCase {
    func testProcessesStereoInterleavedFloat32Buffers() throws {
        var samples: [Float] = [
            0.2, 0.4,
            -0.2, 0.2,
            0, 0,
            0.6, -0.6,
            0.3, 0.3,
            -0.3, 0.1,
        ]
        let asbd = makeAudioDescription(
            sampleRate: 48_000,
            channels: 2,
            bitsPerChannel: 32,
            flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            bytesPerFrame: 8
        )

        let result = try samples.withUnsafeMutableBytes { bytes in
            try withAudioBufferList([
                .init(channels: 2, byteSize: UInt32(bytes.count), data: bytes.baseAddress)
            ]) { bufferList in
                try SystemAudioSampleProcessor.process(
                    audioBufferList: bufferList,
                    asbd: asbd,
                    transcriptionSampleRate: 16_000
                )
            }
        }

        XCTAssertEqual(result.frameCount, 6)
        XCTAssertEqual(result.pcmBuffer.format.channelCount, 2)
        XCTAssertEqual(result.pcmBuffer.frameLength, 6)
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![0], count: 6)), [0.2, -0.2, 0, 0.6, 0.3, -0.3])
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![1], count: 6)), [0.4, 0.2, 0, -0.6, 0.3, 0.1])
        XCTAssertEqual(result.rms, rms(samples), accuracy: 0.0001)
        XCTAssertEqual(result.level, min(1, rms(samples) * 5), accuracy: 0.0001)
        XCTAssertFloats(result.transcriptionSamples, [0.3, 0])
    }

    func testProcessesStereoNonInterleavedFloat32Buffers() throws {
        var left: [Float] = [0.1, -0.2, 0.4, 0.8]
        var right: [Float] = [0.3, 0.2, -0.4, 0]
        let asbd = makeAudioDescription(
            sampleRate: 16_000,
            channels: 2,
            bitsPerChannel: 32,
            flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            bytesPerFrame: 4
        )

        let result = try left.withUnsafeMutableBytes { leftBytes in
            try right.withUnsafeMutableBytes { rightBytes in
                try withAudioBufferList([
                    .init(channels: 1, byteSize: UInt32(leftBytes.count), data: leftBytes.baseAddress),
                    .init(channels: 1, byteSize: UInt32(rightBytes.count), data: rightBytes.baseAddress),
                ]) { bufferList in
                    try SystemAudioSampleProcessor.process(
                        audioBufferList: bufferList,
                        asbd: asbd,
                        transcriptionSampleRate: 16_000
                    )
                }
            }
        }

        XCTAssertEqual(result.frameCount, 4)
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![0], count: 4)), left)
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![1], count: 4)), right)
        XCTAssertFloats(result.transcriptionSamples, [0.2, 0, 0, 0.4])
    }

    func testProcessesStereoInterleavedInt16Buffers() throws {
        var samples: [Int16] = [
            16_384, -16_384,
            32_767, 0,
            -32_767, 32_767,
            0, 0,
        ]
        let asbd = makeAudioDescription(
            sampleRate: 16_000,
            channels: 2,
            bitsPerChannel: 16,
            flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            bytesPerFrame: 4
        )
        let expectedLeft = [Float(16_384) / Float(Int16.max), 1, -1, 0]
        let expectedRight = [Float(-16_384) / Float(Int16.max), 0, 1, 0]

        let result = try samples.withUnsafeMutableBytes { bytes in
            try withAudioBufferList([
                .init(channels: 2, byteSize: UInt32(bytes.count), data: bytes.baseAddress)
            ]) { bufferList in
                try SystemAudioSampleProcessor.process(
                    audioBufferList: bufferList,
                    asbd: asbd,
                    transcriptionSampleRate: 16_000
                )
            }
        }

        XCTAssertEqual(result.frameCount, 4)
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![0], count: 4)), expectedLeft)
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![1], count: 4)), expectedRight)
        XCTAssertFloats(result.transcriptionSamples, [
            (expectedLeft[0] + expectedRight[0]) * 0.5,
            0.5,
            0,
            0,
        ])
    }

    func testProcessesStereoNonInterleavedInt16Buffers() throws {
        var left: [Int16] = [16_384, -16_384, 0, 32_767]
        var right: [Int16] = [0, 16_384, -32_767, -16_384]
        let asbd = makeAudioDescription(
            sampleRate: 16_000,
            channels: 2,
            bitsPerChannel: 16,
            flags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            bytesPerFrame: 2
        )
        let expectedLeft = left.map { Float($0) / Float(Int16.max) }
        let expectedRight = right.map { Float($0) / Float(Int16.max) }

        let result = try left.withUnsafeMutableBytes { leftBytes in
            try right.withUnsafeMutableBytes { rightBytes in
                try withAudioBufferList([
                    .init(channels: 1, byteSize: UInt32(leftBytes.count), data: leftBytes.baseAddress),
                    .init(channels: 1, byteSize: UInt32(rightBytes.count), data: rightBytes.baseAddress),
                ]) { bufferList in
                    try SystemAudioSampleProcessor.process(
                        audioBufferList: bufferList,
                        asbd: asbd,
                        transcriptionSampleRate: 16_000
                    )
                }
            }
        }

        XCTAssertEqual(result.frameCount, 4)
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![0], count: 4)), expectedLeft)
        XCTAssertFloats(Array(UnsafeBufferPointer(start: result.pcmBuffer.floatChannelData![1], count: 4)), expectedRight)
        XCTAssertFloats(result.transcriptionSamples, [
            (expectedLeft[0] + expectedRight[0]) * 0.5,
            0,
            -0.5,
            (expectedLeft[3] + expectedRight[3]) * 0.5,
        ])
    }

    /// Each buffer's decimation started at its first frame, so buffers whose
    /// length isn't a multiple of the factor added samples and the system
    /// audio ran ahead of the microphone.
    func testDecimationContinuesAcrossBuffers() throws {
        let asbd = makeAudioDescription(
            sampleRate: 48_000,
            channels: 1,
            bitsPerChannel: 32,
            flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            bytesPerFrame: 4
        )
        let stream = (0..<10).map(Float.init)
        var phase = 0
        var transcription: [Float] = []
        for range in [0..<4, 4..<5, 5..<10] {
            var samples = Array(stream[range])
            let result = try samples.withUnsafeMutableBytes { bytes in
                try withAudioBufferList([
                    .init(channels: 1, byteSize: UInt32(bytes.count), data: bytes.baseAddress)
                ]) { bufferList in
                    try SystemAudioSampleProcessor.process(
                        audioBufferList: bufferList,
                        asbd: asbd,
                        transcriptionSampleRate: 16_000,
                        transcriptionPhase: phase
                    )
                }
            }
            transcription += result.transcriptionSamples
            phase = result.nextTranscriptionPhase
        }

        XCTAssertFloats(transcription, [0, 3, 6, 9])
    }

    func testSystemAudioDiagnosticsWarnsWhenNoUsableAudioArrivesAfterGracePeriod() {
        var diagnostics = SystemAudioCaptureDiagnostics()
        let startedAt = Date(timeIntervalSince1970: 10)
        diagnostics.beginSession(startedAt: startedAt)

        XCTAssertNil(diagnostics.noAudioWarningIfNeeded(now: startedAt.addingTimeInterval(1), gracePeriod: 2))
        XCTAssertEqual(
            diagnostics.noAudioWarningIfNeeded(now: startedAt.addingTimeInterval(3), gracePeriod: 2),
            AudioRecorderService.noSystemAudioDetectedWarning
        )

        diagnostics.recordProcessedBuffer(frameCount: 256, rms: 0.000001, nonSilentThreshold: 0.0001)
        XCTAssertEqual(
            diagnostics.noAudioWarningIfNeeded(now: startedAt.addingTimeInterval(4), gracePeriod: 2),
            AudioRecorderService.noSystemAudioDetectedWarning
        )

        diagnostics.recordProcessedBuffer(frameCount: 256, rms: 0.01, nonSilentThreshold: 0.0001)
        XCTAssertNil(diagnostics.noAudioWarningIfNeeded(now: startedAt.addingTimeInterval(5), gracePeriod: 2))
    }
}

private struct TestAudioBuffer {
    let channels: UInt32
    let byteSize: UInt32
    let data: UnsafeMutableRawPointer?
}

private func withAudioBufferList<T>(
    _ buffers: [TestAudioBuffer],
    _ body: (UnsafeMutableAudioBufferListPointer) throws -> T
) rethrows -> T {
    let byteCount = MemoryLayout<AudioBufferList>.size
        + max(0, buffers.count - 1) * MemoryLayout<AudioBuffer>.size
    let rawPointer = UnsafeMutableRawPointer.allocate(
        byteCount: byteCount,
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { rawPointer.deallocate() }
    rawPointer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)

    let audioBufferList = rawPointer.bindMemory(to: AudioBufferList.self, capacity: 1)
    audioBufferList.pointee.mNumberBuffers = UInt32(buffers.count)
    let mutableList = UnsafeMutableAudioBufferListPointer(audioBufferList)
    for index in buffers.indices {
        mutableList[index] = AudioBuffer(
            mNumberChannels: buffers[index].channels,
            mDataByteSize: buffers[index].byteSize,
            mData: buffers[index].data
        )
    }

    return try body(mutableList)
}

private func makeAudioDescription(
    sampleRate: Double,
    channels: UInt32,
    bitsPerChannel: UInt32,
    flags: AudioFormatFlags,
    bytesPerFrame: UInt32
) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: flags,
        mBytesPerPacket: bytesPerFrame,
        mFramesPerPacket: 1,
        mBytesPerFrame: bytesPerFrame,
        mChannelsPerFrame: channels,
        mBitsPerChannel: bitsPerChannel,
        mReserved: 0
    )
}

private func rms<T: BinaryFloatingPoint>(_ values: [T]) -> Float {
    let sum = values.reduce(Float(0)) { partial, value in
        let sample = Float(value)
        return partial + sample * sample
    }
    return sqrt(sum / Float(values.count))
}

private func XCTAssertFloats(
    _ actual: [Float],
    _ expected: [Float],
    accuracy: Float = 0.0001,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(actual.count, expected.count, file: file, line: line)
    for (actual, expected) in zip(actual, expected) {
        XCTAssertEqual(actual, expected, accuracy: accuracy, file: file, line: line)
    }
}
