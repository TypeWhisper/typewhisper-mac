import Foundation
import XCTest
@testable import TypeWhisper

final class DictationShortSpeechTests: XCTestCase {
    private final class ReleaseProbe {
        private let onDeinit: () -> Void

        init(onDeinit: @escaping () -> Void = {}) {
            self.onDeinit = onDeinit
        }

        deinit {
            onDeinit()
        }
    }

    func testEmptyBuffer_isDiscardedAsTooShort() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0, peakLevel: 0, hasConfirmedText: false), .discardTooShort)
    }

    func testThirtyMsHighPeak_isStillTooShort() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.03, peakLevel: 0.2, hasConfirmedText: false), .discardTooShort)
    }

    func testThirtyMsPreviewText_isStillTooShort() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.03, peakLevel: 0.2, hasConfirmedText: true), .discardTooShort)
    }

    func testEightyMsSpeechAtPointZeroZeroEight_transcribesAndPadsToZeroPointSevenFive() {
        let samples = makeSamples(duration: 0.08)

        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.08, peakLevel: 0.008, hasConfirmedText: false), .transcribe)

        let paddedSamples = paddedSamplesForFinalTranscription(samples, rawDuration: 0.08)
        XCTAssertEqual(paddedSamples.count, 12_000)
        XCTAssertEqual(Double(paddedSamples.count) / AudioRecordingService.targetSampleRate, 0.75, accuracy: 0.0001)
    }

    func testOneHundredTwentyMsVeryQuietClip_transcribesByDefault() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.12, peakLevel: 0.0029, hasConfirmedText: false), .transcribe)
    }

    func testOneHundredTwentyMsVeryQuietClip_discardsWhenAggressivePolicyDisabled() {
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 0.12,
                peakLevel: 0.0029,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: false
            ),
            .discardNoSpeech
        )
    }

    func testOneHundredTwentyMsBorderlineQuietClip_nowTranscribes() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.12, peakLevel: 0.0034, hasConfirmedText: false), .transcribe)
    }

    func testOneHundredTwentyMsQuietClip_transcribesWhenAggressivePolicyEnabled() {
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 0.12,
                peakLevel: 0.0034,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: true
            ),
            .transcribe
        )
    }

    func testOneHundredTwentyMsQuietClip_withConfirmedText_transcribes() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.12, peakLevel: 0.0029, hasConfirmedText: true), .transcribe)
    }

    func testFourHundredMsVeryQuietClip_transcribesByDefaultAndPads() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.4, peakLevel: 0.0029, hasConfirmedText: false), .transcribe)
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.4, peakLevel: 0.0034, hasConfirmedText: false), .transcribe)

        let paddedSamples = paddedSamplesForFinalTranscription(makeSamples(duration: 0.4), rawDuration: 0.4)
        XCTAssertEqual(paddedSamples.count, 12_000)
        XCTAssertEqual(Double(paddedSamples.count) / AudioRecordingService.targetSampleRate, 0.75, accuracy: 0.0001)
    }

    func testFourHundredMsQuietClip_withConfirmedText_transcribes() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.4, peakLevel: 0.0029, hasConfirmedText: true), .transcribe)
    }

    func testThirtyMsQuietClip_staysTooShortEvenWhenAggressivePolicyEnabled() {
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 0.03,
                peakLevel: 0.2,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: true
            ),
            .discardTooShort
        )
    }

    func testEightHundredEightyFiveMsClip_withLowSpeechPeakStillTranscribes() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 0.885, peakLevel: 0.0069, hasConfirmedText: false), .transcribe)
    }

    func testOnePointTwoSecondsVeryQuietClip_transcribesWhenAggressivePolicyEnabled() {
        // Issue #732: with aggressive transcription enabled, a short quiet
        // dictation must be transcribed rather than discarded as "no speech".
        XCTAssertEqual(classifyShortSpeech(rawDuration: 1.2, peakLevel: 0.0059, hasConfirmedText: false), .transcribe)
    }

    func testOnePointTwoSecondsVeryQuietClip_isNoSpeechWhenAggressivePolicyDisabled() {
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 1.2,
                peakLevel: 0.0059,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: false
            ),
            .discardNoSpeech
        )
    }

    func testOnePointTwoSecondsBorderlineQuietClip_nowTranscribes() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 1.2, peakLevel: 0.0061, hasConfirmedText: false), .transcribe)
    }

    func testOnePointTwoSecondsVeryQuietClip_withConfirmedText_transcribes() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 1.2, peakLevel: 0.0059, hasConfirmedText: true), .transcribe)
    }

    // MARK: - Issue #732: aggressive mode must cover short (1-8s) quiet dictations

    func testThreeSecondQuietClip_transcribesWhenAggressivePolicyEnabled() {
        // The issue's scenario: a few seconds of quiet speech discarded as
        // "No speech detected" despite aggressive transcription being enabled.
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 3.0,
                peakLevel: 0.004,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: true
            ),
            .transcribe
        )
    }

    func testThreeSecondQuietClip_discardsWhenAggressivePolicyDisabled() {
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 3.0,
                peakLevel: 0.004,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: false
            ),
            .discardNoSpeech
        )
    }

    func testSixAndAHalfSecondQuietClip_transcribesWhenAggressivePolicyEnabled() {
        // Upper end of the duration range reported in the issue.
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 6.5,
                peakLevel: 0.005,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: true
            ),
            .transcribe
        )
    }

    func testThreeSecondNearSilentClip_stillDiscardsWhenAggressivePolicyEnabled() {
        // Genuinely silent recordings must keep reporting "No speech detected".
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 3.0,
                peakLevel: 0.002,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: true
            ),
            .discardNoSpeech
        )
    }

    func testTenSecondQuietClip_staysStrictWhenAggressivePolicyEnabled() {
        // Long recordings of near-silence are not short dictations: keep the
        // strict threshold so extended silence isn't needlessly transcribed.
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 10.0,
                peakLevel: 0.004,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: true
            ),
            .discardNoSpeech
        )
    }

    // MARK: - Issue #2239: long quiet takes are not lost

    func testLongQuietTake_transcribesRegardlessOfPolicy() {
        // The issue's takes: minutes of normal speech read below the no-speech level.
        for duration in [30.0, 97.69, 242.38, 331.79] {
            for aggressive in [true, false] {
                XCTAssertEqual(
                    classifyShortSpeech(
                        rawDuration: duration,
                        peakLevel: 0.0020,
                        hasConfirmedText: false,
                        transcribeShortQuietClipsAggressively: aggressive
                    ),
                    .transcribe,
                    "duration=\(duration), aggressive=\(aggressive)"
                )
            }
        }
    }

    func testQuietTakeJustUnderThirtySeconds_isStillNoSpeech() {
        XCTAssertEqual(
            classifyShortSpeech(rawDuration: 29.9, peakLevel: 0.0020, hasConfirmedText: false),
            .discardNoSpeech
        )
    }

    // MARK: - Issue #2238: the sound classifier decides from one second on

    func testSpeechVerdict_winsOverTheLevelFromOneSecondOn() {
        for aggressive in [true, false] {
            for duration in [1.0, 3.0, 12.0, 90.0] {
                func decision(peak: Float, _ verdict: DictationSpeechGate.Verdict) -> ShortSpeechDecision {
                    classifyShortSpeech(
                        rawDuration: duration,
                        peakLevel: peak,
                        hasConfirmedText: false,
                        speechVerdict: verdict,
                        transcribeShortQuietClipsAggressively: aggressive
                    )
                }
                // A quiet voice is transcribed and a loud key click is not.
                XCTAssertEqual(decision(peak: 0.001, .speech), .transcribe)
                XCTAssertEqual(decision(peak: 0.2, .noSpeech), .discardNoSpeech)
            }
        }
    }

    func testUnavailableSpeechVerdict_leavesTheLevelRulesInPlace() {
        for aggressive in [true, false] {
            for (duration, peak) in [(0.4, 0.002), (1.2, 0.0059), (3.0, 0.004), (3.0, 0.002), (3.0, 0.02), (10.0, 0.004), (90.0, 0.002)] {
                func decision(_ verdict: DictationSpeechGate.Verdict?) -> ShortSpeechDecision {
                    classifyShortSpeech(
                        rawDuration: duration,
                        peakLevel: Float(peak),
                        hasConfirmedText: false,
                        speechVerdict: verdict,
                        transcribeShortQuietClipsAggressively: aggressive
                    )
                }
                XCTAssertEqual(decision(.unavailable), decision(nil), "duration=\(duration), peak=\(peak)")
            }
        }
    }

    func testConfirmedLiveText_winsOverTheSpeechVerdict() {
        XCTAssertEqual(
            classifyShortSpeech(rawDuration: 3.0, peakLevel: 0.02, hasConfirmedText: true, speechVerdict: .noSpeech),
            .transcribe
        )
    }

    func testLongTakeOfZeros_isStillDigitalSilence() {
        XCTAssertEqual(
            classifyShortSpeech(rawDuration: 300, peakLevel: 0, hasConfirmedText: false, isDigitalSilence: true),
            .discardDigitalSilence
        )
    }

    func testNoSpeechTake_keepsRecoveryRecordingFromFiveSeconds() {
        XCTAssertFalse(keepsRecoveryRecordingAfterNoSpeech(rawDuration: 1.2, isDigitalSilence: false))
        XCTAssertFalse(keepsRecoveryRecordingAfterNoSpeech(rawDuration: 4.99, isDigitalSilence: false))
        XCTAssertTrue(keepsRecoveryRecordingAfterNoSpeech(rawDuration: 5.0, isDigitalSilence: false))
        XCTAssertTrue(keepsRecoveryRecordingAfterNoSpeech(rawDuration: 11.485, isDigitalSilence: false))
        XCTAssertFalse(keepsRecoveryRecordingAfterNoSpeech(rawDuration: 12.0, isDigitalSilence: true))
    }

    func testNoSpeechDiagnosticCode_namesWhatTheCheckRead() {
        XCTAssertEqual(
            DictationViewModel.noSpeechDiagnosticCode(
                rawDuration: 11.485,
                peakLevel: 0.002,
                inputTransport: "builtIn",
                usedVoiceProcessing: true,
                speechVerdict: .noSpeech
            ),
            "no-speech-detected; duration=11.5s; peakLevel=0.0020; input=builtIn; voiceProcessing=true; speechCheck=noSpeech"
        )
    }

    func testThreeSecondNormalClip_transcribesRegardlessOfPolicy() {
        XCTAssertEqual(classifyShortSpeech(rawDuration: 3.0, peakLevel: 0.02, hasConfirmedText: false), .transcribe)
        XCTAssertEqual(
            classifyShortSpeech(
                rawDuration: 3.0,
                peakLevel: 0.02,
                hasConfirmedText: false,
                transcribeShortQuietClipsAggressively: false
            ),
            .transcribe
        )
    }

    func testZeroBuffersAreDigitalSilence() {
        XCTAssertTrue(isDigitalSilence([]))
        XCTAssertTrue(isDigitalSilence([Float](repeating: 0, count: 16_000)))
        XCTAssertTrue(isDigitalSilence([0, -0.0, 0]))
        XCTAssertFalse(isDigitalSilence([0, 0.0001, 0]))
        XCTAssertFalse(isDigitalSilence([Float](repeating: 0.000_001, count: 16_000)))

        var lastSampleOnly = [Float](repeating: 0, count: 16_000)
        lastSampleOnly[15_999] = -0.00003
        XCTAssertFalse(isDigitalSilence(lastSampleOnly))
    }

    func testOneSecondOfZeros_isDigitalSilenceRegardlessOfPolicy() {
        for aggressive in [true, false] {
            XCTAssertEqual(
                classifyShortSpeech(
                    rawDuration: 1.0,
                    peakLevel: 0,
                    hasConfirmedText: false,
                    isDigitalSilence: true,
                    transcribeShortQuietClipsAggressively: aggressive
                ),
                .discardDigitalSilence
            )
        }
        XCTAssertEqual(
            classifyShortSpeech(rawDuration: 12.0, peakLevel: 0, hasConfirmedText: false, isDigitalSilence: true),
            .discardDigitalSilence
        )
    }

    func testDigitalSilence_winsOverConfirmedText() {
        XCTAssertEqual(
            classifyShortSpeech(rawDuration: 2.0, peakLevel: 0, hasConfirmedText: true, isDigitalSilence: true),
            .discardDigitalSilence
        )
    }

    func testSubSecondZeros_areNoSpeechInsteadOfTranscribed() {
        // Aggressive mode would send a quiet sub-second clip to the engine; exact zeros
        // cannot be speech, and a Bluetooth input can deliver them while warming up.
        XCTAssertEqual(
            classifyShortSpeech(rawDuration: 0.6, peakLevel: 0, hasConfirmedText: false, isDigitalSilence: true),
            .discardNoSpeech
        )
        XCTAssertEqual(
            classifyShortSpeech(rawDuration: 0.03, peakLevel: 0, hasConfirmedText: false, isDigitalSilence: true),
            .discardTooShort
        )
    }

    @MainActor
    func testDigitalSilenceMessageDependsOnBluetoothRoute() {
        XCTAssertNotEqual(
            DictationViewModel.digitalSilenceMessage(usedBluetoothInput: true),
            DictationViewModel.digitalSilenceMessage(usedBluetoothInput: false)
        )
    }

    func testConfirmedTranscriptionResultText_requiresNonEmptyResult() {
        XCTAssertFalse(hasConfirmedTranscriptionResultText(nil))
        XCTAssertFalse(hasConfirmedTranscriptionResultText(TranscriptionResult(
            text: "",
            detectedLanguage: nil,
            duration: 1.2,
            processingTime: 0.1,
            engineUsed: "whisper",
            segments: []
        )))
        XCTAssertFalse(hasConfirmedTranscriptionResultText(TranscriptionResult(
            text: "   ",
            detectedLanguage: nil,
            duration: 1.2,
            processingTime: 0.1,
            engineUsed: "whisper",
            segments: []
        )))
        XCTAssertTrue(hasConfirmedTranscriptionResultText(TranscriptionResult(
            text: "hello",
            detectedLanguage: "en",
            duration: 1.2,
            processingTime: 0.1,
            engineUsed: "whisper",
            segments: []
        )))
    }

    func testFinalizeShortSpeechPolicy_waitsOnlyWhenBufferedDurationIsBelowFiveHundredths() {
        let policy = AudioRecordingService.StopPolicy.finalizeShortSpeech()

        XCTAssertTrue(policy.shouldApplyGracePeriod(bufferedDuration: 0))
        XCTAssertTrue(policy.shouldApplyGracePeriod(bufferedDuration: 0.049))
        XCTAssertFalse(policy.shouldApplyGracePeriod(bufferedDuration: 0.05))
        XCTAssertFalse(policy.shouldApplyGracePeriod(bufferedDuration: 0.08))
        XCTAssertFalse(AudioRecordingService.StopPolicy.immediate.shouldApplyGracePeriod(bufferedDuration: 0.01))
    }

    func testReleaseTail_settlesOnlyOnQuietAudioAfterARealRecording() {
        let tail = AudioRecordingService.ReleaseTail.hotkeyStop
        let quietWindow = tail.quietSampleCount
        XCTAssertEqual(quietWindow, 2400)

        let quiet = [Float](repeating: 0.002, count: quietWindow)
        let speech = [Float](repeating: 0.05, count: quietWindow)
        XCTAssertTrue(tail.isSettled(trailingSamples: ArraySlice(speech + quiet)))
        XCTAssertFalse(tail.isSettled(trailingSamples: ArraySlice(speech)))
        // The last word still fades out in the window.
        XCTAssertFalse(tail.isSettled(trailingSamples: ArraySlice(quiet.dropLast(800) + speech.prefix(800))))
        // Quiet speech at the end is not averaged away by the quiet before it.
        let quietSpeech = [Float](repeating: 0.005, count: 800)
        XCTAssertFalse(tail.isSettled(trailingSamples: ArraySlice(quiet.dropLast(800) + quietSpeech)))
        // Too little audio to judge yet.
        XCTAssertFalse(tail.isSettled(trailingSamples: ArraySlice(quiet.dropLast())))

        // A quick tap keeps the short-speech handling of #157.
        XCTAssertFalse(tail.appliesToRecording(bufferedDuration: 0.1))
        XCTAssertTrue(tail.appliesToRecording(bufferedDuration: 0.3))
    }

    func testReleaseTail_judgesTheInputBeforeAGainAgainstTheRoomNoise() {
        typealias Tail = AudioRecordingService.ReleaseTail
        let gain12dB: Float = 3.98
        // Room noise at 0.0015 boosted by +12 dB crossed the floor of 0.004 after the gain.
        let floor = Tail.unboostedSpeechFloor(gain: gain12dB, noiseFloorRMS: 0.0015)
        XCTAssertEqual(floor, 0.003, accuracy: 0.00001)
        let tail = Tail.hotkeyStop
        let speech = [Float](repeating: 0.05, count: tail.quietSampleCount)
        let roomNoise = [Float](repeating: 0.0015, count: tail.quietSampleCount)
        XCTAssertFalse(tail.isSettled(trailingSamples: ArraySlice((speech + roomNoise).map { $0 * gain12dB })))
        XCTAssertTrue(tail.isSettled(trailingSamples: ArraySlice(speech + roomNoise), speechFloor: floor))
        // A quiet last word above the room noise still keeps the tail open.
        let quietWord = [Float](repeating: 0.0035, count: 800)
        XCTAssertFalse(tail.isSettled(trailingSamples: ArraySlice(roomNoise.dropLast(800) + quietWord), speechFloor: floor))

        // Never above the floor without a gain, in a loud room or before any room noise was seen.
        XCTAssertEqual(Tail.unboostedSpeechFloor(gain: gain12dB, noiseFloorRMS: 0.003), 0.004, accuracy: 0.00001)
        // Never below the floor after the gain, in a quiet room or before any room noise was seen.
        XCTAssertEqual(Tail.unboostedSpeechFloor(gain: gain12dB, noiseFloorRMS: 0.0001), 0.004 / gain12dB, accuracy: 0.00001)
        XCTAssertEqual(Tail.unboostedSpeechFloor(gain: gain12dB, noiseFloorRMS: nil), 0.004 / gain12dB, accuracy: 0.00001)
        // A limiter that lowers the gain below 1 keeps the floor without a gain.
        XCTAssertEqual(Tail.unboostedSpeechFloor(gain: 0.5, noiseFloorRMS: 0.0015), 0.004, accuracy: 0.00001)
    }

    func testFinalizingStopPolicy_addsTheReleaseTailOnlyForKeyStops() {
        let keyStop = DictationViewModel.finalizingStopPolicy(capturesReleaseTail: true)
        XCTAssertEqual(keyStop.releaseTail, .hotkeyStop)
        XCTAssertEqual(
            keyStop.logDescription,
            "finalizeShortSpeech(min=0.050,max=0.060,poll=0.010,tail=0.350,quiet=0.150)"
        )
        // The short-speech grace stays the same.
        XCTAssertTrue(keyStop.shouldApplyGracePeriod(bufferedDuration: 0.049))
        XCTAssertFalse(keyStop.shouldApplyGracePeriod(bufferedDuration: 0.05))

        let otherStop = DictationViewModel.finalizingStopPolicy(capturesReleaseTail: false)
        XCTAssertNil(otherStop.releaseTail)
        XCTAssertEqual(otherStop.logDescription, AudioRecordingService.StopPolicy.finalizeShortSpeech().logDescription)
        XCTAssertNil(AudioRecordingService.StopPolicy.immediate.releaseTail)
    }

    func testDelayedReleaseRetainer_keepsObjectAliveUntilDelayExpires() throws {
        let retainer = DelayedReleaseRetainer<ReleaseProbe>(label: "com.typewhisper.tests.delayed-release")
        let released = expectation(description: "release after delay")
        let releaseLock = NSLock()
        var didRelease = false
        var probe: ReleaseProbe? = ReleaseProbe {
            releaseLock.withLock {
                didRelease = true
            }
            released.fulfill()
        }

        retainer.retain(try XCTUnwrap(probe), for: 0.1)
        probe = nil

        Thread.sleep(forTimeInterval: 0.03)
        XCTAssertFalse(releaseLock.withLock { didRelease })
        wait(for: [released], timeout: 0.5)
    }

    func testProcessLifetimeRetainer_neverReleasesAndCountsEachObjectOnce() throws {
        let retainer = ProcessLifetimeRetainer<ReleaseProbe>()
        let releaseLock = NSLock()
        var didRelease = false
        var probe: ReleaseProbe? = ReleaseProbe {
            releaseLock.withLock {
                didRelease = true
            }
        }

        XCTAssertEqual(retainer.retain(try XCTUnwrap(probe)), 1)
        XCTAssertEqual(retainer.retain(try XCTUnwrap(probe)), 1)
        probe = nil

        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertFalse(releaseLock.withLock { didRelease })
        XCTAssertEqual(retainer.count, 1)
    }

    private func makeSamples(duration: TimeInterval) -> [Float] {
        let count = Int(duration * AudioRecordingService.targetSampleRate)
        return [Float](repeating: 0.1, count: count)
    }
}

final class MicrophoneBoostProcessorTests: XCTestCase {
    func testDisabledBoostLeavesSamplesUnchanged() {
        let samples: [Float] = [0.01, -0.02, 0.03]
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let result = processor.process(samples, gain: .off)

        XCTAssertEqual(result.samples, samples)
        XCTAssertEqual(result.gain, 1)
    }

    func testQuietSpeechIsBoostedTowardTargetRMS() {
        let samples = [Float](repeating: 0.01, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        var result = processor.process(samples, gain: .automatic)
        for _ in 0..<12 {
            result = processor.process(samples, gain: .automatic)
        }

        XCTAssertEqual(result.gain, 10, accuracy: 0.01)
        XCTAssertEqual(result.outputRMS, TypeWhisper.MicrophoneBoostProcessor.targetRMS, accuracy: 0.001)
        XCTAssertTrue(result.samples.allSatisfy { abs($0 - 0.1) < 0.001 })
    }

    func testQuietSpeechReceivesUsefulBoostInFirstBuffer() {
        let samples = [Float](repeating: 0.01, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let result = processor.process(samples, gain: .automatic)

        XCTAssertGreaterThanOrEqual(result.gain, 5)
        XCTAssertGreaterThanOrEqual(result.outputRMS, 0.05)
    }

    func testGainDoesNotExceedMaximum() {
        let samples = [Float](repeating: 0.002, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        var result = processor.process(samples, gain: .automatic)
        for _ in 0..<12 {
            result = processor.process(samples, gain: .automatic)
        }

        XCTAssertEqual(result.gain, TypeWhisper.MicrophoneBoostProcessor.maximumGain, accuracy: 0.01)
        XCTAssertLessThanOrEqual(result.gain, TypeWhisper.MicrophoneBoostProcessor.maximumGain)
    }

    func testRoomNoiseDoesNotTriggerGainIncrease() {
        let samples = [Float](repeating: 0.001, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let result = processor.process(samples, gain: .automatic)

        XCTAssertEqual(result.samples, samples)
        XCTAssertEqual(result.gain, 1)
    }

    func testNearSilenceIsNotBoosted() {
        let samples = [Float](repeating: 0.00005, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let result = processor.process(samples, gain: .automatic)

        XCTAssertEqual(result.samples, samples)
        XCTAssertEqual(result.gain, 1)
    }

    func testPeakGuardAndSoftLimiterAvoidHardClipping() throws {
        let samples = [Float(0.2)] + [Float](repeating: 0.01, count: 99)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        var result = processor.process(samples, gain: .automatic)
        for _ in 0..<12 {
            result = processor.process(samples, gain: .automatic)
        }

        let unLimitedPeak = try XCTUnwrap(samples.first) * result.gain
        let outputPeak = try XCTUnwrap(result.samples.first)
        XCTAssertGreaterThan(unLimitedPeak, 0.8)
        XCTAssertLessThan(outputPeak, unLimitedPeak)
        XCTAssertTrue(result.samples.allSatisfy { $0 > -1 && $0 < 1 })
    }

    func testGainIsHeldThroughBriefLowEnergyGap() {
        let speech = [Float](repeating: 0.02, count: 100)
        let quietGap = [Float](repeating: 0.001, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        var speechResult = processor.process(speech, gain: .automatic)
        for _ in 0..<12 {
            speechResult = processor.process(speech, gain: .automatic)
        }
        let gapResult = processor.process(quietGap, gain: .automatic)

        XCTAssertGreaterThan(speechResult.gain, 1)
        XCTAssertEqual(gapResult.gain, speechResult.gain, accuracy: 0.0001)
        XCTAssertEqual(gapResult.outputRMS, quietGap[0] * speechResult.gain, accuracy: 0.0001)
    }

    func testResetClearsGainBetweenRecordings() {
        let speech = [Float](repeating: 0.02, count: 100)
        let roomNoise = [Float](repeating: 0.001, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        for _ in 0..<12 {
            _ = processor.process(speech, gain: .automatic)
        }
        processor.reset()
        let result = processor.process(roomNoise, gain: .automatic)

        XCTAssertEqual(result.samples, roomNoise)
        XCTAssertEqual(result.gain, 1)
    }

    func testInPlaceMicrophoneBoostMatchesScalarReference() {
        let processor = TypeWhisper.MicrophoneBoostProcessor()
        var limiterEngaged = false

        for bufferIndex in 0..<24 {
            // Quiet speech with one transient per buffer, so the gain climbs until the
            // boosted transient crosses the soft limiter knee.
            let samples = (0..<256).map { index -> Float in
                index == 17 ? (bufferIndex.isMultiple(of: 2) ? 0.09 : -0.09) : 0.01 * sin(Float(bufferIndex * 256 + index) * 0.07)
            }
            var processed = samples
            let levels = processor.processInPlace(&processed, gain: .automatic)

            let expected = levels.gain > 1
                ? samples.map { referenceSoftLimited($0 * levels.gain) }
                : samples
            XCTAssertEqual(processed, expected, "buffer \(bufferIndex)")
            XCTAssertEqual(levels.outputRMS, sqrt(expected.reduce(0) { $0 + $1 * $1 } / Float(expected.count)))
            limiterEngaged = limiterEngaged || expected.contains { abs($0) > 0.8 }
        }

        XCTAssertTrue(limiterEngaged)
    }

    func testManualGainAppliesFixedDecibelBoost() {
        let samples = [Float](repeating: 0.01, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let plusSix = processor.process(samples, gain: .manual(gainDB: 6))
        XCTAssertEqual(plusSix.gain, 1.995, accuracy: 0.01)

        let plusTwelve = processor.process(samples, gain: .manual(gainDB: 12))
        XCTAssertEqual(plusTwelve.gain, 3.981, accuracy: 0.01)
        XCTAssertEqual(plusTwelve.outputRMS, 0.03981, accuracy: 0.0001)
    }

    func testManualGainBoostsRoomNoiseLikeAVolumeSlider() {
        // Unlike Whisper Mode, a fixed gain does not wait for speech-level input.
        let samples = [Float](repeating: 0.001, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let result = processor.process(samples, gain: .manual(gainDB: 20))

        XCTAssertEqual(result.gain, 10, accuracy: 0.01)
    }

    func testManualGainLimiterLowersGainForLoudPeaksAndRecovers() throws {
        let processor = TypeWhisper.MicrophoneBoostProcessor()
        let loud = [Float(0.5)] + [Float](repeating: 0.05, count: 99)
        let quiet = [Float](repeating: 0.01, count: 100)

        _ = processor.process(quiet, gain: .manual(gainDB: 12))
        let loudResult = processor.process(loud, gain: .manual(gainDB: 12))
        let loudPeak = try XCTUnwrap(loudResult.samples.first)

        XCTAssertEqual(loudResult.gain, TypeWhisper.MicrophoneBoostProcessor.peakCeiling / 0.5, accuracy: 0.001)
        XCTAssertLessThan(loudPeak, 1)
        XCTAssertTrue(loudResult.samples.allSatisfy { $0 > -1 && $0 < 1 })

        var recovered = processor.process(quiet, gain: .manual(gainDB: 12))
        XCTAssertLessThan(recovered.gain, 3.981)
        for _ in 0..<120 {
            recovered = processor.process(quiet, gain: .manual(gainDB: 12))
        }
        XCTAssertEqual(recovered.gain, 3.981, accuracy: 0.01)
    }

    func testManualGainLimiterAttenuatesInputAboveCeiling() {
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let result = processor.process([1, -1], gain: .manual(gainDB: 12))

        XCTAssertEqual(result.gain, TypeWhisper.MicrophoneBoostProcessor.peakCeiling, accuracy: 0.0001)
        XCTAssertTrue(result.samples.allSatisfy { abs($0) <= 0.96 })
        XCTAssertEqual(result.samples[0], -result.samples[1])
    }

    func testZeroDecibelManualGainClearsLimiterState() {
        let processor = TypeWhisper.MicrophoneBoostProcessor()
        _ = processor.process([1, -1], gain: .manual(gainDB: 12))
        _ = processor.process([0.01], gain: .manual(gainDB: 0))

        let result = processor.process([Float](repeating: 0.01, count: 100), gain: .manual(gainDB: 12))

        XCTAssertEqual(result.gain, 3.981, accuracy: 0.01)
    }

    func testZeroDecibelManualGainLeavesSamplesUnchanged() {
        let samples: [Float] = [0.01, -1, 0.3]
        let processor = TypeWhisper.MicrophoneBoostProcessor()

        let result = processor.process(samples, gain: .manual(gainDB: 0))

        XCTAssertEqual(result.samples, samples)
        XCTAssertEqual(result.gain, 1)
    }

    func testSwitchingFromAutomaticToManualStartsAtManualGain() {
        let speech = [Float](repeating: 0.005, count: 100)
        let processor = TypeWhisper.MicrophoneBoostProcessor()
        for _ in 0..<12 {
            _ = processor.process(speech, gain: .automatic)
        }

        let result = processor.process(speech, gain: .manual(gainDB: 6))

        XCTAssertEqual(result.gain, 1.995, accuracy: 0.01)
    }

    private func referenceSoftLimited(_ sample: Float) -> Float {
        let knee: Float = 0.8
        let ceiling: Float = 0.98
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let normalizedExcess = (magnitude - knee) / (ceiling - knee)
        let limitedMagnitude = knee + (ceiling - knee) * tanh(normalizedExcess)
        return sample < 0 ? -limitedMagnitude : limitedMagnitude
    }
}

final class DictationInsertionTextFormatterTests: XCTestCase {
    func testDoesNotAddTrailingSpaceToNonEmptyText() {
        XCTAssertEqual(DictationInsertionTextFormatter.textForInsertion("Hello"), "Hello")
    }

    func testLeavesExistingTrailingSpaceUntouched() {
        XCTAssertEqual(DictationInsertionTextFormatter.textForInsertion("Hello "), "Hello ")
    }

    func testLeavesExistingTrailingNewlineUntouched() {
        XCTAssertEqual(DictationInsertionTextFormatter.textForInsertion("Hello\n"), "Hello\n")
    }

    func testLeavesEmptyTextUntouched() {
        XCTAssertEqual(DictationInsertionTextFormatter.textForInsertion(""), "")
    }

    func testDisabledContextualInsertionDoesNotAddTrailingSpace() {
        let context = TextInsertionService.InsertionContext(
            value: "coffeemachine",
            selectedRange: NSRange(location: 6, length: 0),
            selectedText: nil,
            previousCharacter: "e",
            nextCharacter: "m"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion(
                "Strong.",
                insertionContext: context,
                contextualInsertionEnabled: false
            ),
            "Strong."
        )
    }

    func testMissingContextDoesNotAddTrailingSpace() {
        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Strong."),
            "Strong."
        )
    }

    func testSmartInsertionAddsMissingLeadingAndTrailingSpacesBetweenWords() {
        let context = TextInsertionService.InsertionContext(
            value: "coffeemachine",
            selectedRange: NSRange(location: 6, length: 0),
            selectedText: nil,
            previousCharacter: "e",
            nextCharacter: "m"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("strong", insertionContext: context),
            " strong "
        )
    }

    func testSmartInsertionDoesNotAddSpacesBetweenCJKCharacters() {
        let cases: [(script: String, value: String, insertion: String)] = [
            ("Han", "你好", "世"),
            ("Kana", "あい", "カ"),
            ("Hangul", "가나", "다")
        ]

        for testCase in cases {
            let context = TextInsertionService.InsertionContext(
                value: testCase.value,
                selectedRange: NSRange(location: 1, length: 0),
                selectedText: nil,
                previousCharacter: nil,
                nextCharacter: nil
            )

            XCTAssertEqual(
                DictationInsertionTextFormatter.textForInsertion(
                    testCase.insertion,
                    insertionContext: context
                ),
                testCase.insertion,
                testCase.script
            )
        }
    }

    func testSmartInsertionDoesNotAddSpacesAroundSharedKanaMarks() {
        let cases: [(name: String, value: String, insertion: String)] = [
            ("Prolonged sound mark", "カー", "ド"),
            ("Halfwidth voiced sound mark", "ｶｷ", "ﾞ")
        ]

        for testCase in cases {
            let context = TextInsertionService.InsertionContext(
                value: testCase.value,
                selectedRange: NSRange(location: 1, length: 0),
                selectedText: nil,
                previousCharacter: nil,
                nextCharacter: nil
            )

            XCTAssertEqual(
                DictationInsertionTextFormatter.textForInsertion(
                    testCase.insertion,
                    insertionContext: context
                ),
                testCase.insertion,
                testCase.name
            )
        }
    }

    func testSmartInsertionKeepsSpaceBetweenDecomposedLatinCharacters() {
        // U+0323 carries scx=Han; a decomposed Latin letter must still count as Latin.
        let context = TextInsertionService.InsertionContext(
            value: "Ha\u{0323}",
            selectedRange: NSRange(location: 3, length: 0),
            selectedText: nil,
            previousCharacter: nil,
            nextCharacter: nil
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("o\u{0323}c", insertionContext: context),
            " o\u{0323}c"
        )
    }

    func testSmartInsertionPreservesSpacesAtMixedLatinCJKBoundaries() {
        let context = TextInsertionService.InsertionContext(
            value: "AB",
            selectedRange: NSRange(location: 1, length: 0),
            selectedText: nil,
            previousCharacter: "A",
            nextCharacter: "B"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("中", insertionContext: context),
            " 中 "
        )
    }

    func testSmartInsertionAvoidsDuplicateLeadingSpace() {
        let context = TextInsertionService.InsertionContext(
            value: "coffee machine",
            selectedRange: NSRange(location: 7, length: 0),
            selectedText: nil,
            previousCharacter: " ",
            nextCharacter: "m"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("strong", insertionContext: context),
            "strong "
        )
    }

    func testSmartInsertionDoesNotAddSpaceBeforePunctuation() {
        let context = TextInsertionService.InsertionContext(
            value: "Hello,",
            selectedRange: NSRange(location: 5, length: 0),
            selectedText: nil,
            previousCharacter: "o",
            nextCharacter: ","
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("friend", insertionContext: context),
            " friend"
        )
    }

    func testSmartInsertionStripsFinalPeriodBeforeExistingComma() {
        let context = TextInsertionService.InsertionContext(
            value: "start, I will begin",
            selectedRange: NSRange(location: 5, length: 0),
            selectedText: nil,
            previousCharacter: "t",
            nextCharacter: ","
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion(
                "Dictation in the middle of a sentence before the comma.",
                insertionContext: context
            ),
            " dictation in the middle of a sentence before the comma"
        )
    }

    func testSmartInsertionStripsFinalPeriodBeforeExistingPeriod() {
        let context = TextInsertionService.InsertionContext(
            value: "dictating.",
            selectedRange: NSRange(location: 9, length: 0),
            selectedText: nil,
            previousCharacter: "g",
            nextCharacter: "."
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("my first sentence.", insertionContext: context),
            " my first sentence"
        )
    }

    func testSmartInsertionDoesNotLowercaseAfterSentenceEndingPunctuation() {
        let context = TextInsertionService.InsertionContext(
            value: "Done.Next",
            selectedRange: NSRange(location: 5, length: 0),
            selectedText: nil,
            previousCharacter: ".",
            nextCharacter: "N"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Another item", insertionContext: context),
            " Another item "
        )
    }

    func testSmartInsertionLowercasesTitlecaseFirstWordInMidSentence() {
        let context = TextInsertionService.InsertionContext(
            value: "The presentation will bemachine",
            selectedRange: NSRange(location: 24, length: 0),
            selectedText: nil,
            previousCharacter: "e",
            nextCharacter: "m"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Presented tomorrow", insertionContext: context),
            " presented tomorrow "
        )
    }

    func testSmartInsertionLowercasesAndStripsPeriodAfterExistingWordSeparatedBySpace() {
        let context = TextInsertionService.InsertionContext(
            value: "will begin",
            selectedRange: NSRange(location: 5, length: 0),
            selectedText: nil,
            previousCharacter: " ",
            nextCharacter: "b"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Immediately.", insertionContext: context),
            "immediately "
        )
    }

    func testSmartInsertionTrimsDictatedBoundaryWhitespaceBeforePunctuation() {
        let context = TextInsertionService.InsertionContext(
            value: "dictating.",
            selectedRange: NSRange(location: 9, length: 0),
            selectedText: nil,
            previousCharacter: "g",
            nextCharacter: "."
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion(" my first sentence ", insertionContext: context),
            " my first sentence"
        )
    }

    func testSmartInsertionPreservesAllCapsFirstWord() {
        let context = TextInsertionService.InsertionContext(
            value: "we use",
            selectedRange: NSRange(location: 6, length: 0),
            selectedText: nil,
            previousCharacter: "e",
            nextCharacter: nil
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("NASA tools.", insertionContext: context),
            " NASA tools."
        )
    }

    func testSmartInsertionPreservesCamelCaseFirstWord() {
        let context = TextInsertionService.InsertionContext(
            value: "about",
            selectedRange: NSRange(location: 5, length: 0),
            selectedText: nil,
            previousCharacter: "t",
            nextCharacter: nil
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("TypeWhisper", insertionContext: context),
            " TypeWhisper"
        )
    }

    func testSmartInsertionStripsSingleFinalPeriodBeforeExistingWord() {
        let context = TextInsertionService.InsertionContext(
            value: "coffeemachine",
            selectedRange: NSRange(location: 6, length: 0),
            selectedText: nil,
            previousCharacter: "e",
            nextCharacter: "m"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Strong.", insertionContext: context),
            " strong "
        )
    }

    func testSmartInsertionPreservesQuestionPunctuation() {
        let context = TextInsertionService.InsertionContext(
            value: "coffeemachine",
            selectedRange: NSRange(location: 6, length: 0),
            selectedText: nil,
            previousCharacter: "e",
            nextCharacter: "m"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Really?", insertionContext: context),
            " really? "
        )
    }

    // MARK: - Line breaks start a new sentence

    func testSmartInsertionKeepsCapitalAndPeriodAfterGreetingAndBlankLine() {
        let context = TextInsertionService.InsertionContext(
            value: "Hi Sam\n\n",
            selectedRange: NSRange(location: 8, length: 0),
            selectedText: nil,
            previousCharacter: "\n",
            nextCharacter: nil
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion(
                "Thanks for the notes from yesterday.",
                insertionContext: context
            ),
            "Thanks for the notes from yesterday."
        )
    }

    func testSmartInsertionKeepsCapitalAndPeriodAtStartOfLineBeforeExistingText() {
        let context = TextInsertionService.InsertionContext(
            value: "Shopping list\nEggs",
            selectedRange: NSRange(location: 14, length: 0),
            selectedText: nil,
            previousCharacter: "\n",
            nextCharacter: "E"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Buy milk.", insertionContext: context),
            "Buy milk. "
        )
    }

    func testSmartInsertionStillLowercasesMidSentenceOnLaterLine() {
        let context = TextInsertionService.InsertionContext(
            value: "Hi Sam\n\nThe meeting will start",
            selectedRange: NSRange(location: 25, length: 0),
            selectedText: nil,
            previousCharacter: " ",
            nextCharacter: "s"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("Probably.", insertionContext: context),
            "probably "
        )
    }

    func testSmartInsertionKeepsFinalPeriodWhenNextWordIsOnFollowingLine() {
        let context = TextInsertionService.InsertionContext(
            value: "We will meet\nThanks again",
            selectedRange: NSRange(location: 12, length: 0),
            selectedText: nil,
            previousCharacter: "t",
            nextCharacter: "\n"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion("At noon.", insertionContext: context),
            " at noon."
        )
    }

    // MARK: - Standalone value final-period cleanup (#1333)

    private func emptyFieldInsertionContext() -> TextInsertionService.InsertionContext {
        TextInsertionService.InsertionContext(
            value: "",
            selectedRange: NSRange(location: 0, length: 0),
            selectedText: nil,
            previousCharacter: nil,
            nextCharacter: nil
        )
    }

    private func assertStandaloneCleanup(
        _ input: String,
        becomes expected: String,
        enabled: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion(
                input,
                insertionContext: emptyFieldInsertionContext(),
                standaloneValueFinalPeriodCleanupEnabled: enabled
            ),
            expected,
            file: file,
            line: line
        )
    }

    func testStandaloneCleanupStripsFinalPeriodFromEmail() {
        assertStandaloneCleanup("name@example.com.", becomes: "name@example.com")
    }

    func testStandaloneCleanupStripsFinalPeriodFromURLs() {
        assertStandaloneCleanup("https://example.com.", becomes: "https://example.com")
        assertStandaloneCleanup("www.example.com.", becomes: "www.example.com")
        assertStandaloneCleanup("example.com.", becomes: "example.com")
    }

    func testStandaloneCleanupPreservesTerminalPeriodInURLPathsAndQueries() {
        // A period is a legal part of URL paths and queries (RFC 3986
        // section 2.3), so the dot may belong to the requested resource.
        assertStandaloneCleanup("https://example.com/docs.", becomes: "https://example.com/docs.")
        assertStandaloneCleanup(
            "https://example.com/files/report.",
            becomes: "https://example.com/files/report."
        )
        assertStandaloneCleanup(
            "https://example.com/search?q=Dr.",
            becomes: "https://example.com/search?q=Dr."
        )
    }

    func testStandaloneCleanupPreservesSpacedDates() {
        // Dictation often inserts whitespace around date separators; those
        // dates must not fall through to the phone-number check.
        assertStandaloneCleanup("27. 09. 2026.", becomes: "27. 09. 2026.")
        assertStandaloneCleanup("27 / 09 / 2026.", becomes: "27 / 09 / 2026.")
        assertStandaloneCleanup("2026 - 09 - 27.", becomes: "2026 - 09 - 27.")
    }

    func testStandaloneCleanupStripsFinalPeriodFromDecimalNumbers() {
        assertStandaloneCleanup("3.14.", becomes: "3.14")
        assertStandaloneCleanup("1,5.", becomes: "1,5")
        assertStandaloneCleanup("1,000.50.", becomes: "1,000.50")
        assertStandaloneCleanup("1.000,50.", becomes: "1.000,50")
    }

    func testStandaloneCleanupStripsFinalPeriodFromPhoneNumbers() {
        assertStandaloneCleanup("+49 171 2345678.", becomes: "+49 171 2345678")
        assertStandaloneCleanup("(030) 123456.", becomes: "(030) 123456")
    }

    func testStandaloneCleanupStripsFinalPeriodFromVersionStrings() {
        assertStandaloneCleanup("1.2.3.", becomes: "1.2.3")
        assertStandaloneCleanup("v2.10.4.", becomes: "v2.10.4")
    }

    func testStandaloneCleanupPreservesAbbreviations() {
        assertStandaloneCleanup("Dr.", becomes: "Dr.")
        assertStandaloneCleanup("U.S.", becomes: "U.S.")
        assertStandaloneCleanup("e.g.", becomes: "e.g.")
        assertStandaloneCleanup("Dr.med.", becomes: "Dr.med.")
        assertStandaloneCleanup("Ph.D.", becomes: "Ph.D.")
    }

    func testStandaloneCleanupPreservesProseAndSentencesEndingInValues() {
        assertStandaloneCleanup("Hello world.", becomes: "Hello world.")
        assertStandaloneCleanup(
            "Contact me at name@example.com.",
            becomes: "Contact me at name@example.com."
        )
    }

    func testStandaloneCleanupPreservesAmbiguousNumericForms() {
        assertStandaloneCleanup("19.04.2026.", becomes: "19.04.2026.")
        assertStandaloneCleanup("2026-09-27.", becomes: "2026-09-27.")
        assertStandaloneCleanup("123.", becomes: "123.")
    }

    func testStandaloneCleanupPreservesEllipsesAndOtherPunctuation() {
        assertStandaloneCleanup("Wait...", becomes: "Wait...")
        assertStandaloneCleanup("Really?", becomes: "Really?")
    }

    func testStandaloneCleanupRespectsOptOut() {
        assertStandaloneCleanup("name@example.com.", becomes: "name@example.com.", enabled: false)
    }

    func testStandaloneCleanupDoesNotApplyAtEndOfExistingSentence() {
        let context = TextInsertionService.InsertionContext(
            value: "Email: ",
            selectedRange: NSRange(location: 7, length: 0),
            selectedText: nil,
            previousCharacter: " ",
            nextCharacter: nil
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion(
                "name@example.com.",
                insertionContext: context
            ),
            "name@example.com."
        )
    }

    func testStandaloneCleanupDoesNotDoubleStripMidSentence() {
        let context = TextInsertionService.InsertionContext(
            value: "ab",
            selectedRange: NSRange(location: 1, length: 0),
            selectedText: nil,
            previousCharacter: "a",
            nextCharacter: "b"
        )

        XCTAssertEqual(
            DictationInsertionTextFormatter.textForInsertion(
                "name@example.com.",
                insertionContext: context
            ),
            " name@example.com "
        )
    }
}
