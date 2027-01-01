import AudioToolbox
import AudioUnit
@preconcurrency import AVFoundation
import Combine
import os
import XCTest
import os
@testable import TypeWhisper

private final class TestClock: @unchecked Sendable {
    var now: TimeInterval = 0
}

private final class AudioLevelUpdateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var levels: [Float] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return levels.count
    }

    var last: Float? {
        lock.lock()
        defer { lock.unlock() }
        return levels.last
    }

    func append(_ level: Float) {
        lock.lock()
        levels.append(level)
        lock.unlock()
    }
}

private func makeMonoBuffer(samples: [Float]) throws -> AVAudioPCMBuffer {
    let format = try XCTUnwrap(AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 24_000,
        channels: 1,
        interleaved: false
    ))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: AVAudioFrameCount(samples.count)
    ))
    buffer.frameLength = AVAudioFrameCount(samples.count)
    guard let channel = buffer.floatChannelData?[0] else {
        throw NSError(domain: "AudioEngineRecoverySupportTests", code: 0)
    }
    for (index, sample) in samples.enumerated() {
        channel[index] = sample
    }
    return buffer
}

final class AudioEngineRecoverySupportTests: XCTestCase {
    func testAudioLevelMeterKeepsSilenceAtZero() {
        XCTAssertEqual(AudioLevelMeter.normalizedLevel(rms: 0), 0)
        XCTAssertEqual(AudioLevelMeter.normalizedLevel(rms: -0.1), 0)
    }

    func testAudioLevelMeterMapsLowBluetoothLikeSpeechToVisibleRange() {
        let level = AudioLevelMeter.normalizedLevel(rms: 0.05)

        XCTAssertGreaterThan(level, 0.65)
        XCTAssertLessThan(level, 0.9)
    }

    @MainActor
    func testAudioLevelPublishingCoalescesRapidBufferUpdates() async throws {
        let service = AudioRecordingService()
        let recorder = AudioLevelUpdateRecorder()
        let firstUpdate = expectation(description: "first audio level update")

        let cancellable = service.$audioLevel
            .dropFirst()
            .sink { level in
                recorder.append(level)
                if recorder.count == 1 {
                    firstUpdate.fulfill()
                }
            }

        service.testingProcessConvertedSamples(Array(repeating: 0.25 as Float, count: 160))
        await fulfillment(of: [firstUpdate], timeout: 1.0)

        service.testingMarkAudioLevelPublishedNow()
        service.testingProcessConvertedSamples(Array(repeating: 0.10 as Float, count: 160))
        service.testingProcessConvertedSamples(Array(repeating: 0.20 as Float, count: 160))

        try await Task.sleep(for: .milliseconds(5))
        XCTAssertEqual(recorder.count, 1)

        try await Task.sleep(for: .milliseconds(45))
        XCTAssertEqual(recorder.count, 2)
        XCTAssertEqual(recorder.last ?? -1, AudioLevelMeter.normalizedLevel(rms: 0.20), accuracy: 0.0001)

        cancellable.cancel()
    }

    @MainActor
    func testInputOnlyDeliveryPassPublishesTheLevelOfItsLastSliceOnce() async throws {
        let service = AudioRecordingService()
        let recorder = AudioLevelUpdateRecorder()
        let firstPass = expectation(description: "level of the first pass")
        let secondPass = expectation(description: "level of the second pass")

        let cancellable = service.$audioLevel
            .dropFirst()
            .sink { level in
                recorder.append(level)
                if recorder.count == 1 { firstPass.fulfill() }
                if recorder.count == 2 { secondPass.fulfill() }
            }

        service.testingProcessInputOnlyDeliveryPass([
            Array(repeating: 0.10 as Float, count: 160),
            Array(repeating: 0.20 as Float, count: 160),
            Array(repeating: 0.25 as Float, count: 160)
        ])
        await fulfillment(of: [firstPass], timeout: 1.0)
        XCTAssertEqual(recorder.last ?? -1, AudioLevelMeter.normalizedLevel(rms: 0.25), accuracy: 0.0001)

        // A pass right after the first one publishes its own level as well.
        service.testingProcessInputOnlyDeliveryPass([Array(repeating: 0.05 as Float, count: 160)])
        await fulfillment(of: [secondPass], timeout: 1.0)
        XCTAssertEqual(recorder.last ?? -1, AudioLevelMeter.normalizedLevel(rms: 0.05), accuracy: 0.0001)

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(recorder.count, 2)

        cancellable.cancel()
    }

    func testAudioInputSignalRejectsZeroFilledBluetoothTapBuffer() throws {
        let buffer = try makeMonoBuffer(samples: [0, 0, 0, 0])

        XCTAssertFalse(AudioInputSignal.containsSignal(buffer))
    }

    func testAudioInputSignalAcceptsNonSilentBluetoothTapBuffer() throws {
        let buffer = try makeMonoBuffer(samples: [0, 0.002, 0, -0.001])

        XCTAssertTrue(AudioInputSignal.containsSignal(buffer))
    }

    func testRetryableErrorClassification_matchesKnownAudioUnitCodes() {
        let formatError = NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        let invalidElementError = NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_InvalidElement))
        let permissionError = NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioUnitErr_Unauthorized))

        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: formatError))
        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: invalidElementError))
        XCTAssertFalse(AudioEngineRecoveryPolicy.isRetryable(error: permissionError))
    }

    func testMissingDeviceErrorFromAVAudioEngineIsRetryable() {
        // The error from #1859: "com.apple.coreaudio.avfaudio error 560227702" ('!dev').
        let missingDevice = NSError(domain: AudioEngineRecoveryPolicy.avfAudioErrorDomain, code: 560227702)
        let missingDeviceStatus = NSError(domain: NSOSStatusErrorDomain, code: Int(kAudioHardwareBadDeviceError))
        let formatError = NSError(domain: AudioEngineRecoveryPolicy.avfAudioErrorDomain, code: Int(kAudioUnitErr_FormatNotSupported))
        let unauthorized = NSError(domain: AudioEngineRecoveryPolicy.avfAudioErrorDomain, code: Int(kAudioUnitErr_Unauthorized))

        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: missingDevice))
        XCTAssertTrue(AudioEngineRecoveryPolicy.isMissingDevice(error: missingDevice))
        XCTAssertTrue(AudioEngineRecoveryPolicy.isMissingDevice(error: missingDeviceStatus))
        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: formatError))
        XCTAssertFalse(AudioEngineRecoveryPolicy.isMissingDevice(error: formatError))
        XCTAssertFalse(AudioEngineRecoveryPolicy.isRetryable(error: unauthorized))
    }

    func testRetryableErrorClassification_matchesObjCExceptionAndFormatMismatchDomains() {
        let avfException = NSError(
            domain: AudioEngineRecoveryErrorDomains.avfException,
            code: 0,
            userInfo: [NSLocalizedDescriptionKey: "required condition is false"]
        )
        let transientFormatMismatch = NSError(
            domain: AudioEngineRecoveryErrorDomains.transientFormatMismatch,
            code: 0,
            userInfo: [NSLocalizedDescriptionKey: "Format mismatch before installTap"]
        )

        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: avfException))
        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: transientFormatMismatch))
    }

    func testRetryableErrorClassification_matchesKnownLogMessages() {
        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(detail: "Failed to create tap, config change pending!", osStatus: nil))
        XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(detail: "Format mismatch: input hw 24000 Hz, client format 48000 Hz", osStatus: nil))
        XCTAssertFalse(AudioEngineRecoveryPolicy.isRetryable(detail: "Microphone permission denied", osStatus: nil))
    }

    func testEngineInputRouteUsesDefaultAggregateForBluetoothSelection() {
        XCTAssertNil(AudioEngineInputRoute.preferredDeviceIDForEngine(
            selectedDeviceID: AudioDeviceID(112),
            usesBluetoothTransport: true
        ))
    }

    func testEngineInputRouteKeepsExplicitDeviceForNonBluetoothSelection() {
        XCTAssertEqual(
            AudioEngineInputRoute.preferredDeviceIDForEngine(
                selectedDeviceID: AudioDeviceID(410),
                usesBluetoothTransport: false
            ),
            AudioDeviceID(410)
        )
    }

    func testCaptureRouteUsesInputOnlyHALForExplicitNonBluetoothSelection() {
        XCTAssertEqual(
            AudioInputCaptureRoute.selectedRoute(
                selectedDeviceID: AudioDeviceID(410),
                usesBluetoothTransport: false
            ),
            .inputOnlyDevice(AudioDeviceID(410))
        )
    }

    func testCaptureRouteKeepsAVAudioEngineForDefaultAndBluetoothSelection() {
        XCTAssertEqual(
            AudioInputCaptureRoute.selectedRoute(
                selectedDeviceID: nil,
                usesBluetoothTransport: false
            ),
            .avAudioEngine(preferredDeviceID: nil)
        )
        XCTAssertEqual(
            AudioInputCaptureRoute.selectedRoute(
                selectedDeviceID: AudioDeviceID(112),
                usesBluetoothTransport: true
            ),
            .avAudioEngine(preferredDeviceID: nil)
        )
    }

    func testIdlePreparationAllowsLocalInputsAndLeavesOutRoutesThatCanWakeAnotherDevice() {
        for transport in [
            kAudioDeviceTransportTypeBuiltIn,
            kAudioDeviceTransportTypeUSB,
            kAudioDeviceTransportTypeVirtual,
        ] {
            XCTAssertTrue(IdleInputPreparationTransportPolicy.allows(transport), "\(transport)")
        }
        // An aggregate can contain AirPods, which switch to call-quality audio (#1958).
        for transport in [
            kAudioDeviceTransportTypeBluetooth,
            kAudioDeviceTransportTypeBluetoothLE,
            kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeAutoAggregate,
            kAudioDeviceTransportTypeAirPlay,
            kAudioDeviceTransportTypeContinuityCaptureWired,
            kAudioDeviceTransportTypeContinuityCaptureWireless,
            kAudioDeviceTransportTypeUnknown,
        ] {
            XCTAssertFalse(IdleInputPreparationTransportPolicy.allows(transport), "\(transport)")
        }
        XCTAssertFalse(IdleInputPreparationTransportPolicy.allows(nil))
    }

    func testDefaultInputPreparationAllowsOnlyTheAutomaticRoute() {
        for transport in [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB] {
            XCTAssertTrue(DefaultRecordingInputPreparationPolicy.isEligible(
                hasMicrophonePermission: true,
                selectedDeviceID: nil,
                hasExplicitDeviceSelection: false,
                usesBluetoothTransport: false,
                defaultInputDeviceID: AudioDeviceID(1),
                defaultInputTransport: transport
            ))
        }
    }

    func testDefaultInputPreparationRejectsExplicitAndBluetoothRoutes() {
        let defaultDeviceID = AudioDeviceID(1)

        XCTAssertFalse(DefaultRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: true,
            selectedDeviceID: defaultDeviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false,
            defaultInputDeviceID: defaultDeviceID,
            defaultInputTransport: kAudioDeviceTransportTypeBuiltIn
        ))
        XCTAssertFalse(DefaultRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: true,
            selectedDeviceID: AudioDeviceID(2),
            hasExplicitDeviceSelection: false,
            usesBluetoothTransport: true,
            defaultInputDeviceID: AudioDeviceID(2),
            defaultInputTransport: kAudioDeviceTransportTypeBluetooth
        ))
        XCTAssertFalse(DefaultRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: true,
            selectedDeviceID: nil,
            hasExplicitDeviceSelection: false,
            usesBluetoothTransport: false,
            defaultInputDeviceID: AudioDeviceID(3),
            defaultInputTransport: kAudioDeviceTransportTypeBluetooth
        ))
        XCTAssertFalse(DefaultRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: false,
            selectedDeviceID: nil,
            hasExplicitDeviceSelection: false,
            usesBluetoothTransport: false,
            defaultInputDeviceID: defaultDeviceID,
            defaultInputTransport: kAudioDeviceTransportTypeBuiltIn
        ))
    }

    func testVoiceProcessingIsRequiredOnlyForAutomaticThreeChannelBuiltInInput() {
        XCTAssertTrue(BuiltInVoiceProcessingPolicy.isRequired(
            selectedDeviceID: nil,
            engineDeviceID: nil,
            inputChannelCount: 3,
            defaultInputUsesBuiltInTransport: true
        ))
        XCTAssertFalse(BuiltInVoiceProcessingPolicy.isRequired(
            selectedDeviceID: nil,
            engineDeviceID: nil,
            inputChannelCount: 1,
            defaultInputUsesBuiltInTransport: true
        ))
        XCTAssertFalse(BuiltInVoiceProcessingPolicy.isRequired(
            selectedDeviceID: AudioDeviceID(1),
            engineDeviceID: AudioDeviceID(1),
            inputChannelCount: 3,
            defaultInputUsesBuiltInTransport: true
        ))
        XCTAssertFalse(BuiltInVoiceProcessingPolicy.isRequired(
            selectedDeviceID: nil,
            engineDeviceID: nil,
            inputChannelCount: 3,
            defaultInputUsesBuiltInTransport: false
        ))
        XCTAssertFalse(BuiltInVoiceProcessingPolicy.isRequired(
            selectedDeviceID: nil,
            engineDeviceID: nil,
            inputChannelCount: 3,
            defaultInputUsesBuiltInTransport: nil
        ))
        XCTAssertTrue(BuiltInVoiceProcessingPolicy.isRequired(
            selectedDeviceID: nil,
            engineDeviceID: nil,
            inputChannelCount: 3,
            defaultInputUsesBuiltInTransport: nil,
            unknownTransportCountsAsBuiltIn: true
        ))
    }

    func testSelectedInputPreparationRequiresAnExplicitNonBluetoothSelection() {
        func isEligible(explicit: Bool = true, bluetooth: Bool = false, transport: UInt32) -> Bool {
            SelectedRecordingInputPreparationPolicy.isEligible(
                hasMicrophonePermission: true,
                selectedDeviceID: AudioDeviceID(2),
                hasExplicitDeviceSelection: explicit,
                usesBluetoothTransport: bluetooth,
                selectedInputTransport: transport
            )
        }

        XCTAssertTrue(isEligible(transport: kAudioDeviceTransportTypeUSB))
        XCTAssertTrue(isEligible(transport: kAudioDeviceTransportTypeBuiltIn))
        XCTAssertTrue(isEligible(transport: kAudioDeviceTransportTypeVirtual))
        XCTAssertFalse(isEligible(explicit: false, transport: kAudioDeviceTransportTypeUSB))
        XCTAssertFalse(isEligible(bluetooth: true, transport: kAudioDeviceTransportTypeBluetooth))
    }

    func testBluetoothInputPreparationRequiresExplicitOptInAndBluetoothRoute() {
        let deviceID = AudioDeviceID(5)

        XCTAssertTrue(BluetoothRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: true,
            isEnabled: true,
            selectedDeviceID: deviceID,
            usesBluetoothTransport: true
        ))
        XCTAssertFalse(BluetoothRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: true,
            isEnabled: false,
            selectedDeviceID: deviceID,
            usesBluetoothTransport: true
        ))
        XCTAssertFalse(BluetoothRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: false,
            isEnabled: true,
            selectedDeviceID: deviceID,
            usesBluetoothTransport: true
        ))
        XCTAssertFalse(BluetoothRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: true,
            isEnabled: true,
            selectedDeviceID: deviceID,
            usesBluetoothTransport: false
        ))
    }

    func testMicrophonePrerollOnExplicitInputRequiresOptInAndNonBluetoothSelection() {
        func isEligible(
            permission: Bool = true,
            enabled: Bool = true,
            deviceID: AudioDeviceID? = 6,
            explicit: Bool = true,
            bluetooth: Bool = false
        ) -> Bool {
            MicrophonePrerollInputPolicy.isEligibleForExplicitInput(
                hasMicrophonePermission: permission,
                isEnabled: enabled,
                selectedDeviceID: deviceID,
                hasExplicitDeviceSelection: explicit,
                usesBluetoothTransport: bluetooth
            )
        }

        XCTAssertTrue(isEligible())
        XCTAssertFalse(isEligible(enabled: false))
        XCTAssertFalse(isEligible(permission: false))
        XCTAssertFalse(isEligible(deviceID: nil))
        XCTAssertFalse(isEligible(explicit: false))
        XCTAssertFalse(isEligible(bluetooth: true))
        XCTAssertEqual(UserDefaultsKeys.microphonePrerollEnabled, "microphonePrerollEnabled")
    }

    func testMicrophonePrerollOnSystemDefaultInputAcceptsOnlyNonBuiltInNonBluetoothTransports() {
        func isEligible(
            permission: Bool = true,
            enabled: Bool = true,
            selectedDeviceID: AudioDeviceID? = nil,
            explicit: Bool = false,
            bluetooth: Bool = false,
            defaultDeviceID: AudioDeviceID? = 9,
            transport: UInt32? = kAudioDeviceTransportTypeUSB
        ) -> Bool {
            MicrophonePrerollInputPolicy.isEligibleForSystemDefaultInput(
                hasMicrophonePermission: permission,
                isEnabled: enabled,
                selectedDeviceID: selectedDeviceID,
                hasExplicitDeviceSelection: explicit,
                usesBluetoothTransport: bluetooth,
                defaultInputDeviceID: defaultDeviceID,
                defaultInputTransport: transport
            )
        }

        XCTAssertTrue(isEligible())
        XCTAssertTrue(isEligible(transport: kAudioDeviceTransportTypeVirtual))
        XCTAssertTrue(isEligible(transport: kAudioDeviceTransportTypeAggregate))
        XCTAssertFalse(isEligible(transport: kAudioDeviceTransportTypeBuiltIn))
        XCTAssertFalse(isEligible(transport: kAudioDeviceTransportTypeBluetooth))
        XCTAssertFalse(isEligible(transport: kAudioDeviceTransportTypeBluetoothLE))
        XCTAssertFalse(isEligible(transport: nil))
        XCTAssertFalse(isEligible(defaultDeviceID: nil))
        XCTAssertFalse(isEligible(enabled: false))
        XCTAssertFalse(isEligible(permission: false))
        XCTAssertFalse(isEligible(selectedDeviceID: 6))
        XCTAssertFalse(isEligible(explicit: true))
        XCTAssertFalse(isEligible(bluetooth: true))
    }

    func testPrerollFailureCallbackIsCurrentOnlyForItsOwnGeneration() {
        XCTAssertTrue(MicrophonePrerollStreamScopePolicy.isCurrent(streamGeneration: 4, currentGeneration: 4))
        XCTAssertFalse(MicrophonePrerollStreamScopePolicy.isCurrent(streamGeneration: 4, currentGeneration: 5))
        XCTAssertFalse(MicrophonePrerollStreamScopePolicy.isCurrent(streamGeneration: 5, currentGeneration: 4))
    }

    func testArmedConfigurationChangeIsIgnoredOnlyWhenRunningWithTheTapFormat() {
        func isFormatPreserving(
            running: Bool = true,
            liveRate: Double = 48_000,
            liveChannels: UInt32 = 1
        ) -> Bool {
            MicrophonePrerollConfigurationChangePolicy.isFormatPreserving(
                engineIsRunning: running,
                tapSampleRate: 48_000,
                tapChannelCount: 1,
                liveSampleRate: liveRate,
                liveChannelCount: liveChannels
            )
        }

        XCTAssertTrue(isFormatPreserving())
        XCTAssertFalse(isFormatPreserving(running: false))
        XCTAssertFalse(isFormatPreserving(liveRate: 44_100))
        XCTAssertFalse(isFormatPreserving(liveChannels: 2))
        XCTAssertFalse(isFormatPreserving(liveRate: 0))
        XCTAssertFalse(isFormatPreserving(liveChannels: 0))
    }

    func testMicrophonePrerollRearmPolicyBacksOffAndGivesUpAfterABurst() {
        var policy = MicrophonePrerollRearmPolicy()

        XCTAssertEqual(policy.recordFailure(at: 0), .retry(after: 0.5))
        XCTAssertEqual(policy.recordFailure(at: 1), .retry(after: 2))
        XCTAssertEqual(policy.recordFailure(at: 2), .retry(after: 5))
        XCTAssertFalse(policy.hasGivenUp)
        XCTAssertEqual(policy.recordFailure(at: 3), .giveUp)
        XCTAssertTrue(policy.hasGivenUp)

        policy.reset()
        XCTAssertFalse(policy.hasGivenUp)
        XCTAssertEqual(policy.recordFailure(at: 4), .retry(after: 0.5))
    }

    func testMicrophonePrerollRearmPolicyForgetsOldFailures() {
        var policy = MicrophonePrerollRearmPolicy()
        _ = policy.recordFailure(at: 0)
        _ = policy.recordFailure(at: 1)

        XCTAssertEqual(policy.recordFailure(at: 100), .retry(after: 0.5))
    }

    func testMicrophonePrerollFreshnessIsNeverSynthesizedWhenRearming() {
        let lastRealBuffer: UInt64 = 5_000_000_000

        // Re-arming keeps the real timestamp instead of stamping the re-arm time.
        XCTAssertEqual(
            MicrophonePrerollFreshnessPolicy.lastBufferUptimeAfterArming(
                armed: true,
                retainingLastBuffer: true,
                previous: lastRealBuffer
            ),
            lastRealBuffer
        )
        // A fresh arm or a disarm starts without any buffer.
        XCTAssertEqual(
            MicrophonePrerollFreshnessPolicy.lastBufferUptimeAfterArming(
                armed: true,
                retainingLastBuffer: false,
                previous: lastRealBuffer
            ),
            0
        )
        XCTAssertEqual(
            MicrophonePrerollFreshnessPolicy.lastBufferUptimeAfterArming(
                armed: false,
                retainingLastBuffer: true,
                previous: lastRealBuffer
            ),
            0
        )
    }

    func testMicrophonePrerollStreamThatStalledDuringRecordingIsNotFreshAfterStop() {
        let stalledAt: UInt64 = 1_000_000_000
        let stopTime: UInt64 = 3_000_000_000
        // Back-to-back dictation right after a stop at the stop time: the last real buffer
        // is two seconds old, so the dead stream must not be claimed.
        XCTAssertFalse(
            MicrophonePrerollFreshnessPolicy.isFresh(
                lastBufferUptime: stalledAt,
                now: stopTime + 100_000_000,
                within: 0.25
            )
        )
    }

    func testMicrophonePrerollStreamWithRecentRealBufferIsFreshAfterStop() {
        let lastBuffer: UInt64 = 3_000_000_000
        XCTAssertTrue(
            MicrophonePrerollFreshnessPolicy.isFresh(
                lastBufferUptime: lastBuffer,
                now: lastBuffer + 200_000_000,
                within: 0.25
            )
        )
        XCTAssertFalse(
            MicrophonePrerollFreshnessPolicy.isFresh(
                lastBufferUptime: lastBuffer,
                now: lastBuffer + 300_000_000,
                within: 0.25
            )
        )
        XCTAssertFalse(MicrophonePrerollFreshnessPolicy.isFresh(lastBufferUptime: 0, now: lastBuffer, within: 0.25))
        XCTAssertFalse(
            MicrophonePrerollFreshnessPolicy.isFresh(lastBufferUptime: lastBuffer + 1, now: lastBuffer, within: 0.25)
        )
    }

    func testInputPreparationStaysBlockedWhileAStopIsDraining() {
        var tracker = RecordingStopTracker()
        XCTAssertTrue(tracker.allowsInputPreparation(isRecordingActive: false))
        XCTAssertFalse(tracker.allowsInputPreparation(isRecordingActive: true))

        // The recording is already inactive during the short-speech grace wait, but the stop
        // still owns the capture path.
        tracker.begin()
        XCTAssertTrue(tracker.isStopping)
        XCTAssertFalse(tracker.allowsInputPreparation(isRecordingActive: false))

        tracker.end()
        XCTAssertFalse(tracker.isStopping)
        XCTAssertTrue(tracker.allowsInputPreparation(isRecordingActive: false))
    }

    func testOverlappingStopsDoNotReleaseEachOther() {
        var tracker = RecordingStopTracker()
        tracker.begin()
        tracker.begin()

        tracker.end()
        XCTAssertTrue(tracker.isStopping)
        XCTAssertFalse(tracker.allowsInputPreparation(isRecordingActive: false))

        tracker.end()
        tracker.end()
        XCTAssertFalse(tracker.isStopping)
        XCTAssertTrue(tracker.allowsInputPreparation(isRecordingActive: false))
    }

    func testPreparationRejectedDuringAStopIsReportedWhenTheLastStopEnds() {
        var tracker = RecordingStopTracker()
        tracker.begin()
        tracker.begin()

        XCTAssertFalse(tracker.evaluatePreparationRequest(isRecordingActive: false))
        XCTAssertTrue(tracker.hasRejectedPreparation)

        XCTAssertFalse(tracker.end(), "an overlapping stop is still draining")
        XCTAssertTrue(tracker.end())
    }

    func testWorkingRecordingClearsGivenUpRearmPolicy() {
        var policy = MicrophonePrerollRearmPolicy()
        for attempt in 0...MicrophonePrerollRearmPolicy.maximumFailuresInWindow {
            _ = policy.recordFailure(at: TimeInterval(attempt))
        }
        XCTAssertTrue(policy.hasGivenUp)

        policy.noteWorkingRecording()

        XCTAssertFalse(policy.hasGivenUp)
        XCTAssertEqual(policy.recordFailure(at: 100), .retry(after: MicrophonePrerollRearmPolicy.retryBackoff[0]))
    }

    func testCaptureStreamRegistryHandsOutEachTokenOnce() {
        let registry = CaptureStreamRegistry()
        let stream = NSObject()
        let token = CaptureStreamToken()
        registry.register(token, for: stream)

        XCTAssertFalse(token.isRetired)
        XCTAssertTrue(registry.take(for: stream) === token)
        XCTAssertNil(registry.take(for: stream))
        XCTAssertNil(registry.take(for: NSObject()))

        token.retire()
        XCTAssertTrue(token.isRetired)
    }

    func testScreenLockProbeReadsTheSessionDictionaryAndFailsOpen() {
        let probe = MicrophonePrerollScreenLockProbe.self
        XCTAssertTrue(probe.isLocked(sessionDictionary: [probe.lockedKey: true]))
        XCTAssertTrue(probe.isLocked(sessionDictionary: [probe.lockedKey: NSNumber(value: 1)]))
        XCTAssertFalse(probe.isLocked(sessionDictionary: [probe.lockedKey: false]))
        XCTAssertFalse(probe.isLocked(sessionDictionary: [:]))
        XCTAssertFalse(probe.isLocked(sessionDictionary: nil))
        XCTAssertFalse(probe.isLocked(sessionDictionary: [probe.lockedKey: "yes"]))
    }

    func testBluetoothReleaseStopDoesNotBlockOrReplayPreparation() {
        var tracker = RecordingStopTracker()
        tracker.begin(blocksPreparation: false)

        XCTAssertFalse(tracker.isStopping)
        XCTAssertTrue(tracker.evaluatePreparationRequest(isRecordingActive: false))
        XCTAssertFalse(tracker.hasRejectedPreparation)
        XCTAssertFalse(tracker.end(blocksPreparation: false))
    }

    func testBluetoothReleaseStopOverlappingABlockingStopKeepsTheGateClosed() {
        var tracker = RecordingStopTracker()
        tracker.begin()
        tracker.begin(blocksPreparation: false)

        XCTAssertFalse(tracker.evaluatePreparationRequest(isRecordingActive: false))
        XCTAssertFalse(tracker.end(), "the release stop is still draining")
        XCTAssertTrue(tracker.end(blocksPreparation: false))
    }

    func testStopWithoutRejectedPreparationReportsNothing() {
        var tracker = RecordingStopTracker()
        tracker.begin()
        XCTAssertFalse(tracker.end())

        // A request that arrives while no stop is draining is not deferred.
        XCTAssertTrue(tracker.evaluatePreparationRequest(isRecordingActive: false))
        XCTAssertFalse(tracker.evaluatePreparationRequest(isRecordingActive: true))
        XCTAssertFalse(tracker.hasRejectedPreparation)
        tracker.begin()
        XCTAssertFalse(tracker.end())
    }

    func testPreparationPassClearsTheRejectedRequestSoItIsNotDuplicated() {
        var tracker = RecordingStopTracker()
        tracker.begin()
        _ = tracker.evaluatePreparationRequest(isRecordingActive: false)
        XCTAssertTrue(tracker.hasRejectedPreparation)

        // The stop's own follow-up preparation ran after the stop ended.
        XCTAssertTrue(tracker.end())
        tracker.consumeRejectedPreparation()
        XCTAssertFalse(tracker.hasRejectedPreparation)

        tracker.begin()
        XCTAssertFalse(tracker.end())
    }

    func testFailedRearmStoreNeverDisarmsADifferentArmedStream() {
        XCTAssertFalse(
            MicrophonePrerollRearmStoreFailurePolicy.shouldDisarmCapture(otherStreamingInputIsPrepared: true)
        )
        XCTAssertTrue(
            MicrophonePrerollRearmStoreFailurePolicy.shouldDisarmCapture(otherStreamingInputIsPrepared: false)
        )
    }

    func testArmedBuiltInEngineMatchesOnlyTheSameAutomaticDefault() {
        let armed = MicrophonePrerollRouteConsistencyPolicy.ArmedInput.engine(defaultInputDeviceID: 41)
        let policy = MicrophonePrerollRouteConsistencyPolicy.self

        XCTAssertTrue(policy.armedInputMatches(armed, route: .avAudioEngine(preferredDeviceID: nil), currentEngineDeviceID: 41))
        // The default moved to another built-in device or off the engine path entirely.
        XCTAssertFalse(policy.armedInputMatches(armed, route: .avAudioEngine(preferredDeviceID: nil), currentEngineDeviceID: 42))
        XCTAssertFalse(policy.armedInputMatches(armed, route: .avAudioEngine(preferredDeviceID: nil), currentEngineDeviceID: nil))
        XCTAssertFalse(policy.armedInputMatches(armed, route: .inputOnlyDevice(77), currentEngineDeviceID: nil))
        XCTAssertFalse(policy.armedInputMatches(armed, route: .avAudioEngine(preferredDeviceID: 41), currentEngineDeviceID: 41))
    }

    func testArmedInputOnlySessionMatchesOnlyItsOwnDevice() {
        let armed = MicrophonePrerollRouteConsistencyPolicy.ArmedInput.inputOnly(deviceID: 77)
        let policy = MicrophonePrerollRouteConsistencyPolicy.self

        XCTAssertTrue(policy.armedInputMatches(armed, route: .inputOnlyDevice(77), currentEngineDeviceID: nil))
        XCTAssertFalse(policy.armedInputMatches(armed, route: .inputOnlyDevice(78), currentEngineDeviceID: nil))
        // The default switched to the built-in microphone: cold engine route.
        XCTAssertFalse(policy.armedInputMatches(armed, route: .avAudioEngine(preferredDeviceID: nil), currentEngineDeviceID: 41))
    }

    func testRouteMismatchInvalidatesOnlyAnExistingArmedInput() {
        let policy = MicrophonePrerollRouteConsistencyPolicy.self

        XCTAssertFalse(policy.shouldInvalidate(
            armedInput: nil,
            route: .avAudioEngine(preferredDeviceID: nil),
            currentEngineDeviceID: 41
        ))
        XCTAssertFalse(policy.shouldInvalidate(
            armedInput: .inputOnly(deviceID: 77),
            route: .inputOnlyDevice(77),
            currentEngineDeviceID: nil
        ))
        XCTAssertTrue(policy.shouldInvalidate(
            armedInput: .inputOnly(deviceID: 77),
            route: .avAudioEngine(preferredDeviceID: nil),
            currentEngineDeviceID: 41
        ))
        XCTAssertTrue(policy.shouldInvalidate(
            armedInput: .engine(defaultInputDeviceID: 41),
            route: .inputOnlyDevice(77),
            currentEngineDeviceID: nil
        ))
    }

    func testMicrophonePrerollSuspensionKeepsLockAcrossWake() {
        var suspension = MicrophonePrerollSuspension()
        XCTAssertFalse(suspension.isSuspended)

        suspension.suspend(for: .screenLock)
        suspension.suspend(for: .sleep)
        XCTAssertTrue(suspension.isSuspended)

        // Waking while the screen is still locked must not lift the suspension.
        XCTAssertFalse(suspension.resume(from: .sleep))
        XCTAssertTrue(suspension.isSuspended)

        XCTAssertTrue(suspension.resume(from: .screenLock))
        XCTAssertFalse(suspension.isSuspended)
    }

    func testMicrophonePrerollSuspensionKeepsSleepAcrossUnlock() {
        var suspension = MicrophonePrerollSuspension()
        suspension.suspend(for: .sleep)
        suspension.suspend(for: .screenLock)

        XCTAssertFalse(suspension.resume(from: .screenLock))
        XCTAssertTrue(suspension.isSuspended)
        XCTAssertTrue(suspension.resume(from: .sleep))
        XCTAssertFalse(suspension.isSuspended)
    }

    func testMicrophonePrerollSuspensionResumeWithoutSuspensionIsANoOp() {
        var suspension = MicrophonePrerollSuspension()
        XCTAssertFalse(suspension.resume(from: .sleep))
        XCTAssertFalse(suspension.resume(from: .screenLock))
        XCTAssertFalse(suspension.isSuspended)
    }

    /// #2057: on macOS 27.3, coreaudiod shows the microphone prompt at launch. AVAudioApplication
    /// keeps the answer it read before that prompt, so allowing it reaches TypeWhisper only once
    /// TypeWhisper asks itself, which macOS then answers without a prompt.
    func testMicrophoneGrantFromAPromptMacOSShowedItselfReachesThePermissionWhenAsked() async {
        let permission = MicrophonePermissionTestDouble(cached: .undetermined, decided: .granted)
        let service = AudioRecordingService(
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.microphonePermissionAccess = permission.access
        XCTAssertFalse(service.hasMicrophonePermission)

        let granted = await service.requestMicrophonePermissionIfUndetermined()

        XCTAssertTrue(granted)
        XCTAssertTrue(service.hasMicrophonePermission)
        XCTAssertEqual(permission.requestCount, 1)

        // Answered now, so the next view that appears does not ask again.
        _ = await service.requestMicrophonePermissionIfUndetermined()
        XCTAssertEqual(permission.requestCount, 1)

        // A denial is not asked again: macOS applies a change in System Settings only after a relaunch.
        let denied = MicrophonePermissionTestDouble(cached: .denied, decided: .granted)
        service.microphonePermissionAccess = denied.access
        let deniedResult = await service.requestMicrophonePermissionIfUndetermined()
        XCTAssertFalse(deniedResult)
        XCTAssertEqual(denied.requestCount, 0)
    }

    func testChangingSelectedDeviceIDClearsTheStoredInputDeviceName() {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = false
        service.configureInputSelection(
            deviceID: AudioDeviceID(5),
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: true,
            deviceName: "AirPods Pro"
        )

        XCTAssertEqual(service.testingSelectedInputDeviceName(), "AirPods Pro")

        service.selectedDeviceID = AudioDeviceID(6)

        XCTAssertNil(service.testingSelectedInputDeviceName())
    }

    func testAudioInputBufferNormalizerSelectsStrongestNonInterleavedChannel() throws {
        let stereoFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 96_000,
            channels: 2,
            interleaved: false
        ))
        let stereoBuffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: stereoFormat,
            frameCapacity: 3
        ))
        stereoBuffer.frameLength = 3
        stereoBuffer.floatChannelData?[0][0] = 1
        stereoBuffer.floatChannelData?[0][1] = 0.5
        stereoBuffer.floatChannelData?[0][2] = -1
        stereoBuffer.floatChannelData?[1][0] = -1
        stereoBuffer.floatChannelData?[1][1] = 2
        stereoBuffer.floatChannelData?[1][2] = 1

        let monoBuffer = try XCTUnwrap(AudioInputBufferNormalizer.monoFloatBuffer(from: stereoBuffer))

        XCTAssertEqual(monoBuffer.format.sampleRate, 96_000)
        XCTAssertEqual(monoBuffer.format.channelCount, 1)
        let monoChannel = try XCTUnwrap(monoBuffer.floatChannelData?[0])
        XCTAssertEqual(monoChannel[0], -1, accuracy: Float(0.0001))
        XCTAssertEqual(monoChannel[1], 2, accuracy: Float(0.0001))
        XCTAssertEqual(monoChannel[2], 1, accuracy: Float(0.0001))
    }

    func testAudioInputBufferNormalizerReadsInterleavedMultiChannelBuffers() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44_100,
            channels: 2,
            interleaved: true
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: 3
        ))
        buffer.frameLength = 3
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        samples[0] = 0.01
        samples[1] = 0.50
        samples[2] = 0.01
        samples[3] = -0.60
        samples[4] = 0.01
        samples[5] = 0.70

        let monoBuffer = try XCTUnwrap(AudioInputBufferNormalizer.monoFloatBuffer(from: buffer))

        XCTAssertEqual(monoBuffer.format.sampleRate, 44_100)
        XCTAssertEqual(monoBuffer.format.channelCount, 1)
        let monoChannel = try XCTUnwrap(monoBuffer.floatChannelData?[0])
        XCTAssertEqual(monoChannel[0], 0.50, accuracy: Float(0.0001))
        XCTAssertEqual(monoChannel[1], -0.60, accuracy: Float(0.0001))
        XCTAssertEqual(monoChannel[2], 0.70, accuracy: Float(0.0001))
    }

    func testAudioInputBufferNormalizerCopiesStrongestChannelOfASliceExactly() throws {
        let frameCount = 512
        // More than two channels need an explicit layout.
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        for interleaved in [false, true] {
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                interleaved: interleaved,
                channelLayout: layout
            )
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            var expected: [Float] = []
            for frame in 0..<frameCount {
                let values: [Float] = [
                    0.01 * sin(Float(frame) * 0.3),
                    0.5 * sin(Float(frame) * 0.07) + 1e-7 * Float(frame % 3),
                    0.02 * cos(Float(frame) * 0.11),
                ]
                expected.append(values[1])
                for (channel, value) in values.enumerated() {
                    if interleaved {
                        channels[0][frame * 3 + channel] = value
                    } else {
                        channels[channel][frame] = value
                    }
                }
            }

            let monoBuffer = try XCTUnwrap(AudioInputBufferNormalizer.monoFloatBuffer(from: buffer))

            XCTAssertEqual(monoBuffer.format.channelCount, 1)
            XCTAssertFalse(monoBuffer.format.isInterleaved)
            XCTAssertEqual(Int(monoBuffer.frameLength), frameCount)
            let mono = Array(UnsafeBufferPointer(start: try XCTUnwrap(monoBuffer.floatChannelData?[0]), count: frameCount))
            XCTAssertEqual(mono.map(\.bitPattern), expected.map(\.bitPattern), "interleaved: \(interleaved)")
        }
    }

    func testAudioInputBufferNormalizerKeepsTheFirstOfEquallyStrongChannels() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        buffer.frameLength = 4
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for (frame, value) in [Float(0.25), -0.5, 0.75, -1].enumerated() {
            channels[0][frame] = value
            channels[1][frame] = -value
        }

        let monoBuffer = try XCTUnwrap(AudioInputBufferNormalizer.monoFloatBuffer(from: buffer))

        let mono = Array(UnsafeBufferPointer(start: try XCTUnwrap(monoBuffer.floatChannelData?[0]), count: 4))
        XCTAssertEqual(mono, [0.25, -0.5, 0.75, -1])
    }

    func testInputFormatStabilizerRejectsStaleDefaultFormatAfterBluetoothDeviceSwitch() {
        let staleDefaultFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        )!
        let bluetoothHardwareFormat = AudioInputHardwareFormat(sampleRate: 24_000, channelCount: 1)

        XCTAssertFalse(AudioInputFormatStabilizer.isSettled(
            staleDefaultFormat,
            expectedHardwareFormat: bluetoothHardwareFormat
        ))
    }

    func testInputFormatStabilizerWaitsUntilFormatMatchesSelectedDeviceHardware() throws {
        let staleDefaultFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        )!
        let bluetoothFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        )!
        let bluetoothHardwareFormat = AudioInputHardwareFormat(sampleRate: 24_000, channelCount: 1)
        var formats = [staleDefaultFormat, staleDefaultFormat, bluetoothFormat]
        var now: TimeInterval = 0

        let settled = try AudioInputFormatStabilizer.waitForSettledFormat(
            label: "test",
            expectedHardwareFormat: bluetoothHardwareFormat,
            timeout: 0.1,
            pollInterval: 0.01,
            now: { now },
            readFormat: { formats.removeFirst() },
            sleep: { now += $0 }
        )

        XCTAssertEqual(settled.sampleRate, 24_000)
        XCTAssertEqual(settled.channelCount, 1)
        XCTAssertEqual(formats.count, 0)
    }

    func testInputFormatStabilizerCancelsBeforeTheNextPoll() throws {
        let staleFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        var now: TimeInterval = 0
        var cancelled = false

        XCTAssertThrowsError(try AudioInputFormatStabilizer.waitForSettledFormat(
            label: "test",
            expectedHardwareFormat: AudioInputHardwareFormat(sampleRate: 16_000, channelCount: 1),
            now: { now },
            shouldCancel: { cancelled },
            readFormat: { staleFormat },
            sleep: {
                now += $0
                cancelled = true
            }
        )) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(now, AudioInputFormatStabilizer.defaultPollInterval)
    }

    func testInputFormatStabilizerThrowsRetryableMismatchWhenFormatDoesNotSettle() {

        let staleDefaultFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        )!
        let bluetoothHardwareFormat = AudioInputHardwareFormat(sampleRate: 24_000, channelCount: 1)
        var now: TimeInterval = 0

        XCTAssertThrowsError(try AudioInputFormatStabilizer.waitForSettledFormat(
            label: "test",
            expectedHardwareFormat: bluetoothHardwareFormat,
            timeout: 0.02,
            pollInterval: 0.01,
            now: { now },
            readFormat: { staleDefaultFormat },
            sleep: { now += $0 }
        )) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, AudioEngineRecoveryErrorDomains.transientFormatMismatch)
            XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: error))
        }
    }

    func testObjCExceptionCatcher_convertsNSExceptionIntoNSError() {
        XCTAssertThrowsError(try ObjCExceptionCatcher.catching {
            _ = NSArray().object(at: 1)
        }) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, AudioEngineRecoveryErrorDomains.avfException)
            XCTAssertEqual(nsError.userInfo[AudioEngineRecoveryErrorUserInfoKeys.exceptionName] as? String, NSExceptionName.rangeException.rawValue)
            XCTAssertFalse(nsError.localizedDescription.isEmpty)
        }
    }

    func testConfigurationChangeDuringStart_triggersImmediateRecoveryOnceStartSucceeds() {
        let coordinator = AudioEngineRecoveryCoordinator()

        coordinator.beginStarting()
        XCTAssertEqual(coordinator.noteConfigurationChange(), .none)
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .performImmediateRecovery)
        XCTAssertEqual(coordinator.finishRecovery(), .none)
    }

    func testConfigurationChangeDuringReadinessCanBeConsumedByEngineReplacement() {
        let coordinator = AudioEngineRecoveryCoordinator()

        coordinator.beginStarting()
        XCTAssertEqual(coordinator.noteConfigurationChange(), .none)
        XCTAssertTrue(coordinator.hasPendingConfigurationChange)

        coordinator.consumePendingConfigurationChangeForEngineReplacement()

        XCTAssertFalse(coordinator.hasPendingConfigurationChange)
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .none)
    }

    func testConfigurationChangeWithinQuiescenceWindow_preservesStartupRecoveryPath() {
        let clock = TestClock()
        let coordinator = AudioEngineRecoveryCoordinator(now: { clock.now })

        coordinator.beginStarting()
        coordinator.noteEngineStarted()
        clock.now += 0.1

        XCTAssertEqual(coordinator.noteConfigurationChange(), .none)
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .performImmediateRecovery)
    }

    func testMultipleConfigurationChanges_coalesceToLatestScheduledGeneration() {
        let coordinator = AudioEngineRecoveryCoordinator()

        coordinator.beginStarting()
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .none)

        guard case .schedule(let firstGeneration, let firstDelay) = coordinator.noteConfigurationChange() else {
            return XCTFail("Expected first configuration change to schedule recovery")
        }
        guard case .schedule(let secondGeneration, let secondDelay) = coordinator.noteConfigurationChange() else {
            return XCTFail("Expected second configuration change to reschedule recovery")
        }

        XCTAssertEqual(firstDelay, AudioEngineRecoveryPolicy.configurationDebounce)
        XCTAssertEqual(secondDelay, AudioEngineRecoveryPolicy.configurationDebounce)
        XCTAssertNotEqual(firstGeneration, secondGeneration)
        XCTAssertFalse(coordinator.beginScheduledRecovery(generation: firstGeneration))
        XCTAssertTrue(coordinator.beginScheduledRecovery(generation: secondGeneration))
        XCTAssertEqual(coordinator.finishRecovery(), .none)
    }

    func testConfigurationChangeDuringRecovery_schedulesOneFollowUpPass() {
        let coordinator = AudioEngineRecoveryCoordinator()

        coordinator.beginStarting()
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .none)

        guard case .schedule(let generation, _) = coordinator.noteConfigurationChange() else {
            return XCTFail("Expected scheduled recovery")
        }
        XCTAssertTrue(coordinator.beginScheduledRecovery(generation: generation))
        XCTAssertEqual(coordinator.noteConfigurationChange(), .none)

        guard case .schedule(let followUpGeneration, let delay) = coordinator.finishRecovery() else {
            return XCTFail("Expected follow-up recovery after a new pending change")
        }

        XCTAssertNotEqual(generation, followUpGeneration)
        XCTAssertEqual(delay, AudioEngineRecoveryPolicy.configurationDebounce)
    }

    func testSelfTriggeredConfigurationChangeWithinQuiescenceWindow_isDeferredWhileRunning() {
        let clock = TestClock()
        let coordinator = AudioEngineRecoveryCoordinator(now: { clock.now })

        coordinator.beginStarting()
        coordinator.noteEngineStarted()
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .none)

        clock.now += 0.1
        guard case .schedule(_, let delay) = coordinator.noteConfigurationChange() else {
            return XCTFail("Expected deferred recovery schedule")
        }

        XCTAssertEqual(delay, AudioEngineRecoveryPolicy.configurationChangeQuiescence - 0.1, accuracy: 0.0001)
    }

    func testSelfTriggeredConfigurationChangeWithinQuiescenceWindow_isDeferredDuringScheduledRecovery() {
        let clock = TestClock()
        let coordinator = AudioEngineRecoveryCoordinator(now: { clock.now })

        coordinator.beginStarting()
        coordinator.noteEngineStarted()
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .none)

        clock.now = 1
        guard case .schedule(let generation, _) = coordinator.noteConfigurationChange() else {
            return XCTFail("Expected scheduled recovery")
        }

        XCTAssertTrue(coordinator.beginScheduledRecovery(generation: generation))

        coordinator.noteEngineStarted()
        clock.now += 0.1
        XCTAssertEqual(coordinator.noteConfigurationChange(), .none)
        guard case .schedule(_, let delay) = coordinator.finishRecovery() else {
            return XCTFail("Expected deferred follow-up recovery")
        }
        XCTAssertEqual(delay, AudioEngineRecoveryPolicy.configurationChangeQuiescence - 0.1, accuracy: 0.0001)
    }

    func testRecoveryCoordinator_stopsAfterRestartLoopThreshold() {
        let clock = TestClock()
        let coordinator = AudioEngineRecoveryCoordinator(now: { clock.now })

        coordinator.beginStarting()
        coordinator.noteEngineStarted()
        XCTAssertEqual(coordinator.finishStartingSuccessfully(), .none)
        clock.now += AudioEngineRecoveryPolicy.configurationChangeQuiescence + 0.1

        for attempt in 0..<(AudioEngineRecoveryPolicy.configurationChangeBurstLimit - 1) {
            guard case .schedule(let generation, let delay) = coordinator.noteConfigurationChange() else {
                return XCTFail("Expected scheduled recovery for attempt \(attempt + 1)")
            }
            XCTAssertEqual(delay, AudioEngineRecoveryPolicy.configurationDebounce)
            XCTAssertTrue(coordinator.beginScheduledRecovery(generation: generation))
            XCTAssertEqual(coordinator.finishRecovery(), .none)

            clock.now += 0.2
        }

        XCTAssertEqual(coordinator.noteConfigurationChange(), .fail(.configurationChangeBurstLimitExceeded))
    }

    func testTransientFormatMismatchError_describesMismatch() throws {
        let expected = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let current = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 0, channels: 0, interleaved: false))

        let error = AudioRecordingService.makeTransientFormatMismatchError(expected: expected, current: current)

        XCTAssertEqual(error.domain, AudioEngineRecoveryErrorDomains.transientFormatMismatch)
        XCTAssertTrue(error.localizedDescription.contains("expected 48000.0 Hz/1 ch"))
        XCTAssertTrue(error.localizedDescription.contains("got 0.0 Hz/0 ch"))
    }

    /// Audio that arrives after a key stop belongs to the recording (#1896).
    func testReleaseTailKeepsRecordingAudioThatArrivesAfterTheStop() async throws {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        try service.startRecording()
        service.startRecordingOverride = nil
        service.engineTeardownOverride = { _ in }
        service.testingSetAudioEngine(RunningAudioEngine())
        let speech = Array(repeating: 0.05 as Float, count: 16_000)
        service.testingProcessConvertedSamples(speech)

        let tail = AudioRecordingService.ReleaseTail(
            maxDuration: 2,
            quietDuration: 0.15,
            minimumRecordingDuration: 0.3
        )
        let stopTask = Task {
            await service.stopRecording(policy: .finalizeShortSpeech(releaseTail: tail))
        }
        let didClaimRecordingEngine = await waitUntil(timeout: 1) {
            service.testingCurrentAudioEngine() == nil
        }
        XCTAssertTrue(didClaimRecordingEngine)
        XCTAssertTrue(service.testingIsRecordingActive, "The recording stays active during the tail")

        // The end of the last word, then the quiet that ends the tail early.
        let lastWord = Array(repeating: 0.05 as Float, count: 4_000)
        let quiet = Array(repeating: 0.001 as Float, count: 2_400)
        service.testingProcessConvertedSamples(lastWord)
        service.testingProcessConvertedSamples(quiet)
        let samples = await stopTask.value

        XCTAssertEqual(samples.count, speech.count + lastWord.count + quiet.count)
        XCTAssertFalse(service.testingIsRecordingActive)
        guard case .settled(let duration) = service.lastStopReleaseTail else {
            return XCTFail("Expected a settled tail, got \(service.lastStopReleaseTail)")
        }
        XCTAssertLessThan(duration, tail.maxDuration)
    }

    func testReleaseTailEndsAtOnceWhenTheRecordingAlreadyEndsQuiet() async throws {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        try service.startRecording()
        service.startRecordingOverride = nil
        service.engineTeardownOverride = { _ in }
        service.testingSetAudioEngine(RunningAudioEngine())
        service.testingProcessConvertedSamples(Array(repeating: 0.05 as Float, count: 16_000))
        service.testingProcessConvertedSamples(Array(repeating: 0.001 as Float, count: 4_000))

        let samples = await service.stopRecording(policy: .finalizeShortSpeech(releaseTail: .hotkeyStop))

        XCTAssertEqual(samples.count, 20_000)
        XCTAssertEqual(service.lastStopReleaseTail, .settled(duration: service.lastStopReleaseTail.duration))
        XCTAssertLessThan(service.lastStopReleaseTail.duration, 0.05)
    }

    func testReleaseTailEndsOnRoomNoiseThatAGainLiftsAboveTheSpeechFloor() async throws {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        try service.startRecording()
        service.startRecordingOverride = nil
        service.engineTeardownOverride = { _ in }
        service.testingSetAudioEngine(RunningAudioEngine())
        // +12 dB lifts room noise of 0.0015 to about 0.006, above the speech floor of 0.004.
        service.microphoneGain = .manual(gainDB: 12)
        let roomNoise = Array(repeating: 0.0015 as Float, count: 533)
        service.testingProcessConvertedSamples(roomNoise)
        service.testingProcessConvertedSamples(Array(repeating: 0.02 as Float, count: 16_000))
        for _ in 0..<8 { service.testingProcessConvertedSamples(roomNoise) }

        let samples = await service.stopRecording(policy: .finalizeShortSpeech(releaseTail: .hotkeyStop))

        XCTAssertEqual(samples.count, 533 + 16_000 + 8 * 533)
        XCTAssertGreaterThan(samples.last ?? 0, DictationSpeechActivity.speechRMSFloor, "The recording keeps the gain")
        XCTAssertEqual(service.lastStopReleaseTail, .settled(duration: service.lastStopReleaseTail.duration))
        XCTAssertLessThan(service.lastStopReleaseTail.duration, 0.05)
    }

    func testReleaseTailJudgesTheRecordingAgainWhenTheGainGoesOffDuringIt() async throws {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        try service.startRecording()
        service.startRecordingOverride = nil
        service.engineTeardownOverride = { _ in }
        service.testingSetAudioEngine(RunningAudioEngine())
        service.microphoneGain = .manual(gainDB: 12)
        service.testingProcessConvertedSamples(Array(repeating: 0.0015 as Float, count: 4_000))
        // Speech still runs when the key is released, after the gain went off.
        service.microphoneGain = .off
        service.testingProcessConvertedSamples(Array(repeating: 0.05 as Float, count: 16_000))

        let tail = AudioRecordingService.ReleaseTail(
            maxDuration: 0.2,
            quietDuration: 0.15,
            minimumRecordingDuration: 0.3
        )
        _ = await service.stopRecording(policy: .finalizeShortSpeech(releaseTail: tail))

        guard case .reachedMaxDuration = service.lastStopReleaseTail else {
            return XCTFail("The quiet before the gain change ended the tail: \(service.lastStopReleaseTail)")
        }
    }

    func testReleaseTailEndsWhenTheStopIsCancelled() async throws {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        try service.startRecording()
        service.startRecordingOverride = nil
        service.engineTeardownOverride = { _ in }
        service.testingSetAudioEngine(RunningAudioEngine())
        service.testingProcessConvertedSamples(Array(repeating: 0.05 as Float, count: 16_000))

        let tail = AudioRecordingService.ReleaseTail(
            maxDuration: 5,
            quietDuration: 0.15,
            minimumRecordingDuration: 0.3
        )
        let stopTask = Task {
            await service.stopRecording(policy: .finalizeShortSpeech(releaseTail: tail))
        }
        let didClaimRecordingEngine = await waitUntil(timeout: 1) {
            service.testingCurrentAudioEngine() == nil
        }
        XCTAssertTrue(didClaimRecordingEngine)
        stopTask.cancel()
        let samples = await stopTask.value

        XCTAssertEqual(samples.count, 16_000)
        XCTAssertFalse(service.testingIsRecordingActive)
        guard case .cancelled(let duration) = service.lastStopReleaseTail else {
            return XCTFail("Expected a cancelled tail, got \(service.lastStopReleaseTail)")
        }
        XCTAssertLessThan(duration, 1)
    }

    func testRecordingSuccessDiscardDeletesRecoveryAudio() async throws {
        let directory = makeRecoveryTestDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)
        let service = AudioRecordingService(recoveryAudioStore: store)
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in service.getCurrentBuffer() }

        try service.startRecording()
        service.testingProcessConvertedSamples([0.25, -0.25])
        _ = await service.stopRecording(policy: .immediate)
        service.discardActiveRecoveryRecording()

        XCTAssertNil(service.latestRecoveryRecordingURL)
        XCTAssertTrue(try recoveryFileNames(in: directory).isEmpty)
    }

    func testRecordingSuccessDiscardKeepsPreviousStoredRecoveryAudio() async throws {
        let directory = makeRecoveryTestDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)
        store.startNewRecording()
        store.append([0.5])
        let existingRecovery = try XCTUnwrap(store.preserveActiveRecording())

        let service = AudioRecordingService(recoveryAudioStore: store)
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in service.getCurrentBuffer() }

        try service.startRecording()
        service.testingProcessConvertedSamples([0.25, -0.25])
        _ = await service.stopRecording(policy: .immediate)
        service.discardActiveRecoveryRecording()

        XCTAssertEqual(service.recoveryRecordingURLs, [existingRecovery])
        XCTAssertEqual(service.latestRecoveryRecordingURL, existingRecovery)
        XCTAssertTrue(FileManager.default.fileExists(atPath: existingRecovery.path))
        XCTAssertEqual(try recoveryFileNames(in: directory), [existingRecovery.lastPathComponent])
    }

    @MainActor
    func testBackgroundRecoveryPublicationDoesNotRepopulateDiscardedRecordings() async throws {
        let directory = makeRecoveryTestDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)
        let service = AudioRecordingService(recoveryAudioStore: store)
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in service.getCurrentBuffer() }

        try service.startRecording()
        service.testingProcessConvertedSamples([0.25, -0.25])
        _ = await service.stopRecording(policy: .immediate)
        service.preserveActiveRecoveryRecordingInBackground(successful: true)
        // The preservation has finished and queued its publication on the main queue.
        service.waitForPendingRecoveryPreservation()
        XCTAssertEqual(service.recoveryRecordingURLs.count, 1)

        // The user deletes the recovery files before that publication runs.
        service.discardAllRecoveryRecordings()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertTrue(service.recoverableRecordingURLs.isEmpty)
        XCTAssertNil(service.recoverableRecordingURL)
        XCTAssertTrue(try recoveryFileNames(in: directory).isEmpty)
    }

    func testTranscriptionFailureCanPreserveStoppedRecoveryAudio() async throws {
        let directory = makeRecoveryTestDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        let service = AudioRecordingService(recoveryAudioStore: store)
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in service.getCurrentBuffer() }

        try service.startRecording()
        service.testingProcessConvertedSamples([0.25, -0.25, 0.5])
        _ = await service.stopRecording(policy: .immediate)
        let url = try XCTUnwrap(service.preserveActiveRecoveryRecording())

        let data = try Data(contentsOf: url)
        XCTAssertEqual(readRecoveryUInt32(data, at: 40), UInt32(3 * 2))
        XCTAssertEqual(service.latestRecoveryRecordingURL, url)
    }

    func testImmediateRetentionKeepsInMemoryAudioWithoutCreatingRecoveryFile() async throws {
        let directory = makeRecoveryTestDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .immediately)
        let service = AudioRecordingService(recoveryAudioStore: store)
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in service.getCurrentBuffer() }
        let samples: [Float] = [0.25, -0.25, 0.5]

        try service.startRecording()
        service.testingProcessConvertedSamples(samples)

        XCTAssertEqual(service.getCurrentBuffer(), samples)
        let stoppedSamples = await service.stopRecording(policy: .immediate)
        XCTAssertEqual(stoppedSamples, samples)
        XCTAssertNil(service.preserveActiveRecoveryRecording())
        XCTAssertNil(service.latestRecoveryRecordingURL)
        XCTAssertTrue(try recoveryFileNames(in: directory).isEmpty)
    }

    func testRecoveryCircuitBreakerPreservesBufferedRecoveryAudio() throws {
        let directory = makeRecoveryTestDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        let service = AudioRecordingService(recoveryAudioStore: store)
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}

        try service.startRecording()
        service.testingProcessConvertedSamples([0.25, -0.25, 0.5])
        service.testingFailActiveRecordingDueToRecovery(.engineStartFailed("test circuit breaker"))

        let url = try XCTUnwrap(service.latestRecoveryRecordingURL)
        let data = try Data(contentsOf: url)
        XCTAssertEqual(readRecoveryUInt32(data, at: 40), UInt32(3 * 2))
    }

    func testRecordingCancelDiscardDeletesRecoveryAudio() async throws {
        let directory = makeRecoveryTestDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)
        let service = AudioRecordingService(recoveryAudioStore: store)
        service.hasMicrophonePermissionOverride = true
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in service.getCurrentBuffer() }

        try service.startRecording()
        service.testingProcessConvertedSamples([0.1, 0.2])
        _ = await service.stopRecording(policy: .immediate)
        service.discardActiveRecoveryRecording()

        XCTAssertNil(service.latestRecoveryRecordingURL)
        XCTAssertTrue(try recoveryFileNames(in: directory).isEmpty)
    }

    private func makeRecoveryTestDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioEngineRecoverySupportTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func recoveryFileNames(in directory: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    private func readRecoveryUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
}

final class AudioDeviceServiceCompatibilityTests: XCTestCase {
    private var originalSelectedDeviceUID: Any?
    private var originalInputDevicePriorityList: Any?

    override func setUp() {
        super.setUp()
        originalSelectedDeviceUID = UserDefaults.standard.object(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        originalInputDevicePriorityList = UserDefaults.standard.object(forKey: UserDefaultsKeys.inputDevicePriorityList)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.inputDevicePriorityList)
    }

    override func tearDown() {
        if let originalSelectedDeviceUID {
            UserDefaults.standard.set(originalSelectedDeviceUID, forKey: UserDefaultsKeys.selectedInputDeviceUID)
        } else {
            UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        }
        if let originalInputDevicePriorityList {
            UserDefaults.standard.set(originalInputDevicePriorityList, forKey: UserDefaultsKeys.inputDevicePriorityList)
        } else {
            UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.inputDevicePriorityList)
        }
        super.tearDown()
    }

    private func savedInputDevicePriorityList() throws -> [AudioInputDevicePriorityItem] {
        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: UserDefaultsKeys.inputDevicePriorityList))
        return try JSONDecoder().decode([AudioInputDevicePriorityItem].self, from: data)
    }

    func testStartPreview_selectedIncompatibleDeviceDoesNotActivatePreview() {
        UserDefaults.standard.set("display-mic", forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let device = AudioInputDevice(
            deviceID: AudioDeviceID(42),
            name: "LG Ultrafine",
            uid: "display-mic",
            compatibility: .incompatible(.cannotSetDevice)
        )
        let service = AudioDeviceService(
            initialInputDevices: [device],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )
        service.hasMicrophonePermissionOverride = true
        service.audioDeviceIDResolverOverride = { uid in
            XCTAssertEqual(uid, "display-mic")
            return AudioDeviceID(42)
        }

        service.startPreview()

        XCTAssertFalse(service.isPreviewActive)
        XCTAssertEqual(service.previewError, .incompatible(.cannotSetDevice))
    }

    func testSelectingIncompatibleDeviceRevertsToPreviousSelection() {
        UserDefaults.standard.set("built-in", forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let devices = [
            AudioInputDevice(deviceID: AudioDeviceID(1), name: "MacBook Pro Mic", uid: "built-in"),
            AudioInputDevice(deviceID: AudioDeviceID(42), name: "LG Ultrafine", uid: "display-mic")
        ]
        let service = AudioDeviceService(
            initialInputDevices: devices,
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "built-in": return AudioDeviceID(1)
            case "display-mic": return AudioDeviceID(42)
            default: return nil
            }
        }
        service.selectionValidationOverride = { deviceID in
            XCTAssertEqual(deviceID, AudioDeviceID(42))
            throw SelectedInputDeviceError.incompatible(.cannotSetDevice)
        }

        service.selectedDeviceUID = "display-mic"

        XCTAssertEqual(service.selectedDeviceUID, "built-in")
        XCTAssertEqual(service.previewError, .incompatible(.cannotSetDevice))
        let attemptedDevice = service.inputDevices.first(where: { $0.uid == "display-mic" })
        XCTAssertEqual(attemptedDevice?.compatibility, .incompatible(.cannotSetDevice))
    }

    func testSelectingBluetoothDeviceValidatesThroughInputOnlyAggregateRoute() {
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let bluetoothDeviceID = AudioDeviceID(710)
        var events: [String] = []
        let inputActivationGuard = FakeAudioInputDeviceActivator { call in
            events.append("input:\(call.reason):\(call.deviceID)")
        }
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [bluetoothDeviceID: kAudioDeviceTransportTypeBluetooth]
        ) { deviceID in
            XCTAssertEqual(deviceID, bluetoothDeviceID)
        }
        let routeStabilizer = FakeBluetoothInputRouteStabilizer { inputDeviceID, reason in
            XCTAssertEqual(inputDeviceID, bluetoothDeviceID)
            XCTAssertEqual(reason, "selection-validation")
            events.append("stabilize:selection-validation")
            return true
        }
        let selectionEngineValidator = FakeAudioInputSelectionEngineValidator { preferredDeviceID in
            XCTAssertNil(preferredDeviceID)
            events.append("validate:aggregate")
        }
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: bluetoothDeviceID, name: "AirPods Max", uid: "airpods-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver,
            bluetoothInputRouteStabilizer: routeStabilizer,
            selectionEngineValidator: selectionEngineValidator,
            inputActivationGuard: inputActivationGuard
        )

        service.audioDeviceIDResolverOverride = { uid in
            uid == "airpods-input" ? bluetoothDeviceID : nil
        }

        service.selectedDeviceUID = "airpods-input"

        XCTAssertEqual(service.selectedDeviceUID, "airpods-input")
        XCTAssertNil(service.previewError)
        XCTAssertEqual(events, [
            "input:selection-validation:\(bluetoothDeviceID)",
            "stabilize:selection-validation",
            "validate:aggregate"
        ])
        XCTAssertEqual(inputActivationGuard.restoreCalls, ["selection-validation"])
        XCTAssertEqual(service.selectedDeviceCompatibility, .compatible)
    }

    func testSelectingUSBDeviceSkipsInputOnlyProbeAndAllowsSelection() {
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let usbDeviceID = AudioDeviceID(712)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
        )
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: usbDeviceID, name: "Elgato Wave XLR", uid: "wave-xlr")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver,
            selectionEngineValidator: AVAudioInputSelectionEngineValidator(inputCaptureFactory: inputCaptureFactory),
            inputCaptureFactory: inputCaptureFactory
        )

        service.audioDeviceIDResolverOverride = { uid in
            uid == "wave-xlr" ? usbDeviceID : nil
        }

        service.selectedDeviceUID = "wave-xlr"

        XCTAssertEqual(service.selectedDeviceUID, "wave-xlr")
        XCTAssertNil(service.previewError)
        XCTAssertTrue(inputCaptureFactory.validateCalls.isEmpty)
        XCTAssertEqual(service.selectedDeviceCompatibility, .compatible)
    }

    func testSelectingUSBDeviceAllowsSelectionWhenInputOnlyValidationFails() {
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let usbDeviceID = AudioDeviceID(713)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        inputCaptureFactory.validateError = SelectedInputDeviceError.incompatible(.engineStartFailed)
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
        )
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: usbDeviceID, name: "Babyface Pro", uid: "babyface-pro")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver,
            selectionEngineValidator: AVAudioInputSelectionEngineValidator(inputCaptureFactory: inputCaptureFactory),
            inputCaptureFactory: inputCaptureFactory
        )

        service.audioDeviceIDResolverOverride = { uid in
            uid == "babyface-pro" ? usbDeviceID : nil
        }

        service.selectedDeviceUID = "babyface-pro"

        XCTAssertEqual(service.selectedDeviceUID, "babyface-pro")
        XCTAssertNil(service.previewError)
        XCTAssertTrue(inputCaptureFactory.validateCalls.isEmpty)
        XCTAssertEqual(service.selectedDeviceCompatibility, .compatible)
    }

    func testEnumerationIncludesVirtualAndAggregateInputDevices() {
        let snapshots: [AudioDeviceService.TestingInputDeviceSnapshot] = [
            .init(
                deviceID: AudioDeviceID(1),
                name: "MacBook Pro Microphone",
                uid: "built-in",
                inputChannels: 1,
                outputChannels: 0,
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            .init(
                deviceID: AudioDeviceID(2),
                name: "BlackHole 2ch",
                uid: "blackhole-2ch",
                inputChannels: 2,
                outputChannels: 2,
                transportType: kAudioDeviceTransportTypeVirtual
            ),
            .init(
                deviceID: AudioDeviceID(3),
                name: "Podcast Aggregate Device",
                uid: "podcast-aggregate",
                inputChannels: 4,
                outputChannels: 2,
                transportType: kAudioDeviceTransportTypeAggregate
            ),
            .init(
                deviceID: AudioDeviceID(4),
                name: "CADefaultDevice",
                uid: "ca-default",
                inputChannels: 2,
                outputChannels: 0,
                transportType: kAudioDeviceTransportTypeVirtual
            )
        ]

        let devices = AudioDeviceService.testingAvailableInputDevices(from: snapshots)

        XCTAssertEqual(devices.map(\.uid), [
            "built-in",
            "blackhole-2ch",
            "podcast-aggregate"
        ])

        let diagnostics = AudioDeviceService.testingInputDeviceDiagnostics(
            from: snapshots,
            listedDevices: devices
        )
        let blackHole = diagnostics.first { $0.uid == "blackhole-2ch" }
        let aggregate = diagnostics.first { $0.uid == "podcast-aggregate" }
        let caDefault = diagnostics.first { $0.uid == "ca-default" }

        XCTAssertEqual(blackHole?.transportTypeName, "virtual")
        XCTAssertTrue(blackHole?.isVirtual == true)
        XCTAssertFalse(blackHole?.isAggregate == true)
        XCTAssertNil(blackHole?.exclusionReason)
        XCTAssertEqual(aggregate?.transportTypeName, "aggregate")
        XCTAssertTrue(aggregate?.isAggregate == true)
        XCTAssertFalse(aggregate?.isVirtual == true)
        XCTAssertNil(aggregate?.exclusionReason)
        XCTAssertFalse(caDefault?.listedByTypeWhisper == true)
        XCTAssertEqual(caDefault?.exclusionReason, "nameMatchedCADefault")
    }

    func testDisplayName_marksIncompatibleDevicesWithoutRemovingThem() {
        let device = AudioInputDevice(
            deviceID: AudioDeviceID(42),
            name: "LG Ultrafine",
            uid: "display-mic",
            compatibility: .incompatible(.engineStartFailed)
        )
        let service = AudioDeviceService(
            initialInputDevices: [device],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )

        XCTAssertEqual(service.inputDevices.count, 1)
        XCTAssertEqual(
            service.displayName(for: device),
            "LG Ultrafine (\(AudioInputDeviceCompatibilityIssue.engineStartFailed.badgeText))"
        )
    }

    func testSavedSelectedIncompatibleDeviceRemainsSelected() {
        UserDefaults.standard.set("display-mic", forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let device = AudioInputDevice(
            deviceID: AudioDeviceID(42),
            name: "LG Ultrafine",
            uid: "display-mic",
            compatibility: .incompatible(.invalidInputFormat)
        )
        let service = AudioDeviceService(
            initialInputDevices: [device],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )

        XCTAssertEqual(service.selectedDeviceUID, "display-mic")
        XCTAssertEqual(service.selectedDevice?.uid, "display-mic")
        XCTAssertNotNil(service.selectedDeviceStatusMessage)
    }

    func testMigratesSavedSelectedInputDeviceToPriorityList() throws {
        UserDefaults.standard.set("usb-input", forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let device = AudioInputDevice(
            deviceID: AudioDeviceID(42),
            name: "USB Mic",
            uid: "usb-input"
        )

        let service = AudioDeviceService(
            initialInputDevices: [device],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )

        XCTAssertEqual(service.inputDevicePriorityList, [
            AudioInputDevicePriorityItem(uid: "usb-input", name: "USB Mic")
        ])
        XCTAssertEqual(try savedInputDevicePriorityList(), service.inputDevicePriorityList)
    }

    func testMovingInputDevicePriorityUpdatesSelectedDeviceAndPersistsDeduplicatedList() throws {
        let builtIn = AudioInputDevice(deviceID: AudioDeviceID(1), name: "Built-in Mic", uid: "built-in")
        let usb = AudioInputDevice(deviceID: AudioDeviceID(2), name: "USB Mic", uid: "usb-input")
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "built-in", name: "Built-in Mic"),
                AudioInputDevicePriorityItem(uid: "usb-input", name: "USB Mic"),
                AudioInputDevicePriorityItem(uid: "built-in", name: "Built-in Mic")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let service = AudioDeviceService(
            initialInputDevices: [builtIn, usb],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )

        XCTAssertEqual(service.inputDevicePriorityList.map(\.uid), ["built-in", "usb-input"])

        service.moveInputDevicePriorityItems(from: IndexSet(integer: 1), to: 0)

        XCTAssertEqual(service.inputDevicePriorityList.map(\.uid), ["usb-input", "built-in"])
        XCTAssertEqual(service.selectedDeviceUID, "usb-input")
        XCTAssertEqual(try savedInputDevicePriorityList().map(\.uid), ["usb-input", "built-in"])
    }

    func testSelectingPrimaryInputDeviceReplacesMigratedFallbackList() throws {
        let builtIn = AudioInputDevice(deviceID: AudioDeviceID(1), name: "Built-in Mic", uid: "built-in")
        let usb = AudioInputDevice(deviceID: AudioDeviceID(2), name: "USB Mic", uid: "usb-input")
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "built-in", name: "Built-in Mic")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        UserDefaults.standard.set("built-in", forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let service = AudioDeviceService(
            initialInputDevices: [builtIn, usb],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    AudioDeviceID(1): kAudioDeviceTransportTypeBuiltIn,
                    AudioDeviceID(2): kAudioDeviceTransportTypeUSB
                ]
            ),
            inputActivationGuard: FakeAudioInputDeviceActivator()
        )

        service.selectInputDeviceAsPrimary("usb-input")

        XCTAssertEqual(service.selectedDeviceUID, "usb-input")
        XCTAssertEqual(service.inputDevicePriorityList.map(\.uid), ["usb-input"])
        XCTAssertEqual(try savedInputDevicePriorityList().map(\.uid), ["usb-input"])
    }

    func testResolvedRecordingInputSelectionSkipsDisconnectedPrimaryDevice() throws {
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "missing-primary", name: "Desk Mic"),
                AudioInputDevicePriorityItem(uid: "usb-input", name: "USB Mic")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let usbDeviceID = AudioDeviceID(42)
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
        )
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver
        )
        service.audioDeviceIDResolverOverride = { uid in
            uid == "usb-input" ? usbDeviceID : nil
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "usb-input")
        XCTAssertEqual(selection.deviceID, usbDeviceID)
        XCTAssertTrue(selection.hasExplicitDeviceSelection)
    }

    func testResolvedRecordingInputSelectionKeepsAvailablePrimaryWhenFallbackExists() throws {
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "hyperx-input", name: "HyperX QuadCast 2"),
                AudioInputDevicePriorityItem(uid: "built-in", name: "MacBook Pro Microphone")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let hyperxDeviceID = AudioDeviceID(42)
        let builtInDeviceID = AudioDeviceID(43)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: hyperxDeviceID, name: "HyperX QuadCast 2", uid: "hyperx-input"),
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Pro Microphone", uid: "built-in")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    hyperxDeviceID: kAudioDeviceTransportTypeUSB,
                    builtInDeviceID: kAudioDeviceTransportTypeBuiltIn
                ]
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "hyperx-input": return hyperxDeviceID
            case "built-in": return builtInDeviceID
            default: return nil
            }
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "hyperx-input")
        XCTAssertEqual(selection.deviceID, hyperxDeviceID)
        XCTAssertEqual(selection.deviceName, "HyperX QuadCast 2")
        XCTAssertTrue(selection.hasExplicitDeviceSelection)
    }

    func testResolvedRecordingInputSelectionFallsBackToSystemDefaultWhenPriorityListUnavailable() throws {
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "missing-primary", name: "Desk Mic")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let service = AudioDeviceService(
            initialInputDevices: [],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertNil(selection.deviceUID)
        XCTAssertNil(selection.deviceID)
        XCTAssertFalse(selection.hasExplicitDeviceSelection)
    }

    func testResolvedRecordingInputSelectionDetectsBluetoothSystemDefault() throws {
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "missing-primary", name: "Desk Mic")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let bluetoothDeviceID = AudioDeviceID(702)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: bluetoothDeviceID, name: "Sony WH-1000XM4", uid: "sony-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [bluetoothDeviceID: kAudioDeviceTransportTypeBluetooth]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: bluetoothDeviceID
            )
        )

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertNil(selection.deviceUID)
        XCTAssertEqual(selection.deviceID, bluetoothDeviceID)
        XCTAssertEqual(selection.deviceName, "Sony WH-1000XM4")
        XCTAssertFalse(selection.hasExplicitDeviceSelection)
        XCTAssertTrue(selection.usesBluetoothTransport)
    }

    func testResolvedRecordingInputSelectionKeepsBuiltInSystemDefaultOnDefaultRouteWhenLidIsOpen() {
        let builtInDeviceID = AudioDeviceID(703)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Microphone", uid: "BuiltInMicrophoneDevice")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [builtInDeviceID: kAudioDeviceTransportTypeBuiltIn]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: false),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: builtInDeviceID
            )
        )
        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection, .systemDefault)
    }

    func testResolvedRecordingInputSelectionUsesUSBWhenBuiltInSystemDefaultIsUnavailableInClamshell() {
        let builtInDeviceID = AudioDeviceID(704)
        let usbDeviceID = AudioDeviceID(705)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: usbDeviceID, name: "Studio Display Microphone", uid: "display-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    builtInDeviceID: kAudioDeviceTransportTypeBuiltIn,
                    usbDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: builtInDeviceID
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "BuiltInMicrophoneDevice": return builtInDeviceID
            case "display-input": return usbDeviceID
            default: return nil
            }
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "display-input")
        XCTAssertEqual(selection.deviceID, usbDeviceID)
        XCTAssertEqual(selection.deviceName, "Studio Display Microphone")
        XCTAssertTrue(selection.hasExplicitDeviceSelection)
        XCTAssertFalse(selection.usesBluetoothTransport)
    }

    func testCoreAudioRestartClearsNotCompatibleMarkAndPicksUpNewDeviceIDs() {
        let staleDeviceID = AudioDeviceID(403)
        let currentDeviceID = AudioDeviceID(139)
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        service.markRecordingInputSelectionCompatibility(
            .incompatible(.engineStartFailed),
            selection: service.resolvedRecordingInputSelection()
        )
        XCTAssertEqual(service.inputDevices.first?.compatibility, .incompatible(.engineStartFailed))

        var restartNotifications = 0
        let subscription = service.audioServiceRestarts.sink { restartNotifications += 1 }
        defer { subscription.cancel() }
        listedDevices = [AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]

        service.handleAudioServiceRestart()

        XCTAssertEqual(restartNotifications, 1)
        XCTAssertEqual(service.inputDevices, listedDevices)
        XCTAssertEqual(service.resolvedRecordingInputSelection().deviceID, currentDeviceID)
    }

    func testDeviceListedUnderNewIDLosesItsNotCompatibleMark() {
        let oldDeviceID = AudioDeviceID(404)
        let newDeviceID = AudioDeviceID(140)
        var listedDevices = [AudioInputDevice(deviceID: oldDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    oldDeviceID: kAudioDeviceTransportTypeUSB,
                    newDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        service.markRecordingInputSelectionCompatibility(
            .incompatible(.engineStartFailed),
            selection: service.resolvedRecordingInputSelection()
        )
        XCTAssertEqual(service.inputDevices.first?.compatibility, .incompatible(.engineStartFailed))

        // Replugged: the device list shows the microphone under a new ID, without a restart.
        listedDevices[0] = AudioInputDevice(deviceID: newDeviceID, name: "Wave XLR", uid: "wave-xlr")
        service.handleDeviceChange()

        XCTAssertEqual(service.inputDevices.first?.deviceID, newDeviceID)
        XCTAssertNotEqual(service.inputDevices.first?.compatibility, .incompatible(.engineStartFailed))
    }

    func testStartFailureUnderReplacedDeviceIDDoesNotMarkTheDevice() {
        let staleDeviceID = AudioDeviceID(406)
        let currentDeviceID = AudioDeviceID(142)
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        // The dictation start resolves the old ID, then CoreAudio restarts before it fails.
        let staleSelection = service.resolvedRecordingInputSelection()
        listedDevices = [AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        service.handleAudioServiceRestart()

        service.markRecordingInputSelectionCompatibility(.incompatible(.engineStartFailed), selection: staleSelection)
        XCTAssertNotEqual(service.inputDevices.first?.compatibility, .incompatible(.engineStartFailed))

        service.markRecordingInputSelectionCompatibility(
            .incompatible(.engineStartFailed),
            selection: service.resolvedRecordingInputSelection()
        )
        XCTAssertEqual(service.inputDevices.first?.compatibility, .incompatible(.engineStartFailed))
    }

    func testStartFailureWhileTheInputIsMissingDoesNotMarkIt() {
        let oldDeviceID = AudioDeviceID(410)
        let newDeviceID = AudioDeviceID(146)
        var listedDevices = [AudioInputDevice(deviceID: oldDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    oldDeviceID: kAudioDeviceTransportTypeUSB,
                    newDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        let selection = service.resolvedRecordingInputSelection()

        // The input disappears, the start fails, and the input comes back under a new ID.
        listedDevices = []
        service.handleDeviceChange()
        service.markRecordingInputSelectionCompatibility(.incompatible(.engineStartFailed), selection: selection)
        listedDevices = [AudioInputDevice(deviceID: newDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        service.handleDeviceChange()

        XCTAssertEqual(service.inputDevices.first?.deviceID, newDeviceID)
        XCTAssertNotEqual(service.inputDevices.first?.compatibility, .incompatible(.engineStartFailed))
    }

    @MainActor
    func testMicrophoneTestStartsAgainOnceDevicesReturnAfterCoreAudioRestart() async {
        let staleDeviceID = AudioDeviceID(405)
        let currentDeviceID = AudioDeviceID(141)
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioServiceRestartSettleDelay = .milliseconds(20)
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        var previewStarts = 0
        service.startPreviewOverride = { _ in
            guard !listedDevices.isEmpty else { throw NSError(domain: "test.coreaudio", code: -10851) }
            previewStarts += 1
        }
        service.startPreview()
        XCTAssertTrue(service.isPreviewActive)

        // Right after the restart CoreAudio lists no devices yet.
        listedDevices = []
        service.handleAudioServiceRestart()
        XCTAssertFalse(service.isPreviewActive)

        listedDevices = [AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        for _ in 0..<200 where !service.isPreviewActive {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(service.isPreviewActive)
        XCTAssertEqual(previewStarts, 2)
        XCTAssertEqual(service.resolvedRecordingInputSelection().deviceID, currentDeviceID)
    }

    @MainActor
    func testMicrophoneTestKeepsTryingWhileCoreAudioStillListsNoInputsAfterTheDelay() async {
        let staleDeviceID = AudioDeviceID(411)
        let currentDeviceID = AudioDeviceID(147)
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioServiceRestartSettleDelay = .milliseconds(20)
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        var failedStarts = 0
        var previewStarts = 0
        service.startPreviewOverride = { _ in
            guard !listedDevices.isEmpty else {
                failedStarts += 1
                // The start right after the restart and the first delayed one fail. The input
                // is listed again only for the delayed refresh after that.
                if failedStarts == 2 {
                    listedDevices = [AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
                }
                throw NSError(domain: "test.coreaudio", code: -10851)
            }
            previewStarts += 1
        }
        service.startPreview()

        listedDevices = []
        service.handleAudioServiceRestart()
        for _ in 0..<200 where !service.isPreviewActive {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(service.isPreviewActive)
        XCTAssertEqual(failedStarts, 2)
        XCTAssertEqual(previewStarts, 2)
    }

    @MainActor
    func testLatePreviewRecoveryFailureLeavesTheRestartedPreviewRunning() async {
        let staleDeviceID = AudioDeviceID(413)
        let currentDeviceID = AudioDeviceID(149)
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputCaptureFactory: inputCaptureFactory,
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioServiceRestartSettleDelay = nil
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        service.startPreview()
        XCTAssertTrue(service.isPreviewActive)

        // The old preview fails and is torn down, then the restart starts a new one before
        // the failure reaches the main queue.
        service.testingFailActivePreviewDueToRecovery(.routingConflict)
        listedDevices = [AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        service.handleAudioServiceRestart()
        XCTAssertEqual(inputCaptureFactory.startCalls.map(\.deviceID), [staleDeviceID, currentDeviceID])
        try? await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(service.isPreviewActive)
        XCTAssertNil(service.previewError)
    }

    func testMicrophoneTestMovesToThePreferredInputWhenItReturnsAfterTheFirstDelayedRefresh() {
        let staleDeviceID = AudioDeviceID(412)
        let currentDeviceID = AudioDeviceID(148)
        let fallbackDeviceID = AudioDeviceID(59)
        let fallback = AudioInputDevice(deviceID: fallbackDeviceID, name: "Desk USB", uid: "desk-usb")
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr"), fallback]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB,
                    fallbackDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: fallbackDeviceID)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        // The test runs the delayed refreshes itself.
        service.audioServiceRestartSettleDelay = nil
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        var previewInputs: [AudioDeviceID?] = []
        service.startPreviewOverride = { [weak service] _ in
            previewInputs.append(service?.resolvedRecordingInputSelection().deviceID)
        }
        service.startPreview()

        listedDevices = [fallback]
        service.handleAudioServiceRestart()
        // The first delayed refresh still finds only the fallback input, which the test keeps using.
        service.handleAudioServiceRestartSettled()
        listedDevices = [fallback, AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        service.handleAudioServiceRestartSettled()

        // nil is the system default input, the fallback while the preferred one is missing.
        XCTAssertEqual(previewInputs, [staleDeviceID, nil, currentDeviceID])
        XCTAssertTrue(service.isPreviewActive)
    }

    @MainActor
    func testMicrophoneTestMovesBackToThePreferredInputOnceItReturnsAfterCoreAudioRestart() async {
        let staleDeviceID = AudioDeviceID(407)
        let currentDeviceID = AudioDeviceID(143)
        let fallbackDeviceID = AudioDeviceID(57)
        let fallback = AudioInputDevice(deviceID: fallbackDeviceID, name: "Desk USB", uid: "desk-usb")
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr"), fallback]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB,
                    fallbackDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: fallbackDeviceID)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioServiceRestartSettleDelay = .milliseconds(20)
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        var previewInputs: [AudioDeviceID?] = []
        service.startPreviewOverride = { [weak service] _ in
            previewInputs.append(service?.resolvedRecordingInputSelection().deviceID)
        }
        service.startPreview()

        // After the restart CoreAudio lists the fallback input before the preferred one.
        listedDevices = [fallback]
        service.handleAudioServiceRestart()
        listedDevices = [fallback, AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        for _ in 0..<200 where previewInputs.count < 3 {
            try? await Task.sleep(for: .milliseconds(10))
        }

        // nil is the system default input, the fallback while the preferred one is missing.
        XCTAssertEqual(previewInputs, [staleDeviceID, nil, currentDeviceID])
        XCTAssertTrue(service.isPreviewActive)
    }

    @MainActor
    func testMicrophoneTestStoppedByDisconnectCheckAfterCoreAudioRestartStartsAgain() async {
        let staleDeviceID = AudioDeviceID(409)
        let currentDeviceID = AudioDeviceID(145)
        let fallbackDeviceID = AudioDeviceID(58)
        let fallback = AudioInputDevice(deviceID: fallbackDeviceID, name: "Desk USB", uid: "desk-usb")
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr"), fallback]
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB,
                    fallbackDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: fallbackDeviceID)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        // The test runs the delayed refresh itself, after the 1.5 s disconnect check.
        service.audioServiceRestartSettleDelay = nil
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        var previewInputs: [AudioDeviceID?] = []
        service.startPreviewOverride = { [weak service] _ in
            previewInputs.append(service?.resolvedRecordingInputSelection().deviceID)
        }
        service.startPreview()

        // The test restarts on the fallback, then the disconnect check stops it.
        listedDevices = [fallback]
        service.handleAudioServiceRestart()
        XCTAssertTrue(service.isPreviewActive)
        for _ in 0..<300 where service.isPreviewActive {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(service.isPreviewActive)

        // The preferred input returns before the delayed refresh.
        listedDevices = [fallback, AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        service.handleAudioServiceRestartSettled()

        XCTAssertTrue(service.isPreviewActive)
        XCTAssertEqual(previewInputs, [staleDeviceID, nil, currentDeviceID])
    }

    @MainActor
    func testMicrophoneTestFailureWhileCoreAudioSettlesDoesNotBlockTheRetry() async {
        let staleDeviceID = AudioDeviceID(408)
        let currentDeviceID = AudioDeviceID(144)
        var listedDevices = [AudioInputDevice(deviceID: staleDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioDeviceService(
            initialInputDevices: listedDevices,
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputCaptureFactory: inputCaptureFactory,
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: nil)
        )
        service.inputDeviceListOverride = { listedDevices }
        service.audioDeviceIDResolverOverride = { uid in listedDevices.first { $0.uid == uid }?.deviceID }
        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioServiceRestartSettleDelay = .milliseconds(20)
        service.replaceInputDevicePriorityList([AudioInputDevicePriorityItem(uid: "wave-xlr", name: "Wave XLR")])
        service.startPreview()
        XCTAssertTrue(service.isPreviewActive)

        // The device is listed under its new ID, but the first start fails while CoreAudio settles.
        listedDevices = [AudioInputDevice(deviceID: currentDeviceID, name: "Wave XLR", uid: "wave-xlr")]
        inputCaptureFactory.deviceErrors = [currentDeviceID: NSError(domain: "test.coreaudio", code: -10851)]
        service.handleAudioServiceRestart()
        XCTAssertFalse(service.isPreviewActive)
        inputCaptureFactory.deviceErrors = [:]

        for _ in 0..<200 where !service.isPreviewActive {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(service.isPreviewActive)
        XCTAssertEqual(inputCaptureFactory.startCalls.map(\.deviceID), [staleDeviceID, currentDeviceID, currentDeviceID])
        XCTAssertNotEqual(service.inputDevices.first?.compatibility, .incompatible(.engineStartFailed))
    }

    func testResolvedRecordingInputSelectionAllowsAnyNonBuiltInTransportAsClamshellFallback() {
        struct Scenario {
            let name: String
            let transport: UInt32?
            let usesBluetoothTransport: Bool
        }

        let scenarios = [
            Scenario(
                name: "Bluetooth",
                transport: kAudioDeviceTransportTypeBluetooth,
                usesBluetoothTransport: true
            ),
            Scenario(
                name: "Virtual",
                transport: kAudioDeviceTransportTypeVirtual,
                usesBluetoothTransport: false
            ),
            Scenario(
                name: "Unknown",
                transport: nil,
                usesBluetoothTransport: false
            )
        ]

        for (index, scenario) in scenarios.enumerated() {
            let builtInDeviceID = AudioDeviceID(720 + (index * 2))
            let fallbackDeviceID = AudioDeviceID(721 + (index * 2))
            var transports: [AudioDeviceID: UInt32] = [
                builtInDeviceID: kAudioDeviceTransportTypeBuiltIn
            ]
            if let transport = scenario.transport {
                transports[fallbackDeviceID] = transport
            }
            let service = AudioDeviceService(
                initialInputDevices: [
                    AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Microphone", uid: "BuiltInMicrophoneDevice"),
                    AudioInputDevice(deviceID: fallbackDeviceID, name: scenario.name, uid: "fallback-\(index)")
                ],
                monitorDeviceChanges: false,
                probeCompatibilities: false,
                transportResolver: FakeAudioDeviceTransportResolver(transports: transports),
                clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
                defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                    defaultInputDeviceID: builtInDeviceID
                )
            )
            service.audioDeviceIDResolverOverride = { uid in
                switch uid {
                case "BuiltInMicrophoneDevice": return builtInDeviceID
                case "fallback-\(index)": return fallbackDeviceID
                default: return nil
                }
            }

            let selection = service.resolvedRecordingInputSelection()

            XCTAssertEqual(selection.deviceUID, "fallback-\(index)", scenario.name)
            XCTAssertEqual(selection.deviceID, fallbackDeviceID, scenario.name)
            XCTAssertTrue(selection.hasExplicitDeviceSelection, scenario.name)
            XCTAssertEqual(
                selection.usesBluetoothTransport,
                scenario.usesBluetoothTransport,
                scenario.name
            )
        }
    }

    /// Superseded by physical-input preference: the clamshell fallback used to
    /// take whichever non-builtIn device CoreAudio listed first, which handed
    /// recording to a loopback driver while a real microphone sat behind it.
    func testResolvedRecordingInputSelectionPrefersPhysicalOverListedFirstVirtualClamshellFallback() {
        let builtInDeviceID = AudioDeviceID(730)
        let virtualDeviceID = AudioDeviceID(731)
        let usbDeviceID = AudioDeviceID(732)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: virtualDeviceID, name: "BlackHole 2ch", uid: "virtual-input"),
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Microphone", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    builtInDeviceID: kAudioDeviceTransportTypeBuiltIn,
                    virtualDeviceID: kAudioDeviceTransportTypeVirtual,
                    usbDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: builtInDeviceID
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "BuiltInMicrophoneDevice": return builtInDeviceID
            case "virtual-input": return virtualDeviceID
            case "usb-input": return usbDeviceID
            default: return nil
            }
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "usb-input")
        XCTAssertEqual(selection.deviceID, usbDeviceID)
        XCTAssertEqual(selection.deviceName, "USB Microphone")
    }

    // MARK: - Clamshell fallback ordering (#1163)

    /// With no priority list the resolver reaches the clamshell fallback branch.
    /// It must not settle on a virtual loopback driver just because CoreAudio
    /// enumerates it first; the jack microphone is the real input here.
    func testClamshellFallbackPrefersPhysicalInputOverVirtualDeviceEnumeratedFirst() {
        let virtualDeviceID = AudioDeviceID(750)
        let jackMicID = AudioDeviceID(751)
        let internalMicID = AudioDeviceID(752)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: virtualDeviceID, name: "Hue Sync Audio", uid: "virtual-input"),
                AudioInputDevice(deviceID: internalMicID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: jackMicID, name: "External Microphone", uid: "BuiltInHeadphoneInputDevice")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    virtualDeviceID: kAudioDeviceTransportTypeVirtual,
                    internalMicID: kAudioDeviceTransportTypeBuiltIn,
                    jackMicID: kAudioDeviceTransportTypeBuiltIn
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: internalMicID
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "virtual-input": return virtualDeviceID
            case "BuiltInMicrophoneDevice": return internalMicID
            case "BuiltInHeadphoneInputDevice": return jackMicID
            default: return nil
            }
        }
        service.clearInputDevicePriorityList()
        XCTAssertTrue(service.inputDevicePriorityList.isEmpty, "test must exercise the clamshell fallback branch")

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "BuiltInHeadphoneInputDevice")
        XCTAssertEqual(selection.deviceName, "External Microphone")
    }

    /// A virtual device is still better than nothing when no physical input
    /// survives the closed lid.
    func testClamshellFallbackUsesVirtualDeviceWhenNoPhysicalInputRemains() {
        let virtualDeviceID = AudioDeviceID(753)
        let internalMicID = AudioDeviceID(754)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: internalMicID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: virtualDeviceID, name: "Hue Sync Audio", uid: "virtual-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    internalMicID: kAudioDeviceTransportTypeBuiltIn,
                    virtualDeviceID: kAudioDeviceTransportTypeVirtual
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: internalMicID
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "BuiltInMicrophoneDevice": return internalMicID
            case "virtual-input": return virtualDeviceID
            default: return nil
            }
        }
        service.clearInputDevicePriorityList()

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "virtual-input")
    }

    /// A device whose transport cannot be resolved must not outrank one we can
    /// positively identify as physical, but must still beat a known virtual one.
    func testClamshellFallbackRanksUnresolvedTransportBetweenPhysicalAndVirtual() {
        let internalMicID = AudioDeviceID(755)
        let unknownDeviceID = AudioDeviceID(756)
        let virtualDeviceID = AudioDeviceID(757)
        let usbDeviceID = AudioDeviceID(758)

        func makeService(includeUSB: Bool) -> AudioDeviceService {
            var devices = [
                AudioInputDevice(deviceID: virtualDeviceID, name: "Hue Sync Audio", uid: "virtual-input"),
                AudioInputDevice(deviceID: unknownDeviceID, name: "Mystery Input", uid: "unknown-input"),
                AudioInputDevice(deviceID: internalMicID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice")
            ]
            if includeUSB {
                devices.append(AudioInputDevice(deviceID: usbDeviceID, name: "USB Microphone", uid: "usb-input"))
            }
            let service = AudioDeviceService(
                initialInputDevices: devices,
                monitorDeviceChanges: false,
                probeCompatibilities: false,
                transportResolver: FakeAudioDeviceTransportResolver(
                    // "unknown-input" is deliberately absent: its transport lookup returns nil.
                    transports: [
                        virtualDeviceID: kAudioDeviceTransportTypeVirtual,
                        internalMicID: kAudioDeviceTransportTypeBuiltIn,
                        usbDeviceID: kAudioDeviceTransportTypeUSB
                    ]
                ),
                clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
                defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                    defaultInputDeviceID: internalMicID
                )
            )
            service.audioDeviceIDResolverOverride = { uid in
                switch uid {
                case "virtual-input": return virtualDeviceID
                case "unknown-input": return unknownDeviceID
                case "BuiltInMicrophoneDevice": return internalMicID
                case "usb-input": return usbDeviceID
                default: return nil
                }
            }
            service.clearInputDevicePriorityList()
            return service
        }

        // A positively-identified physical device outranks the unresolved one,
        // even though the unresolved one is enumerated first.
        XCTAssertEqual(makeService(includeUSB: true).resolvedRecordingInputSelection().deviceUID, "usb-input")

        // With no physical device available, the unresolved one still beats the
        // known virtual driver.
        XCTAssertEqual(makeService(includeUSB: false).resolvedRecordingInputSelection().deviceUID, "unknown-input")
    }

    /// A device that resolves to `kAudioDeviceTransportTypeUnknown` says nothing
    /// about being real hardware, so it must rank as unresolved rather than
    /// physical: it loses to a positively identified microphone enumerated after
    /// it, and still beats a known virtual driver.
    func testClamshellFallbackRanksUnknownTransportAsUnresolved() {
        let internalMicID = AudioDeviceID(795)
        let unknownDeviceID = AudioDeviceID(796)
        let virtualDeviceID = AudioDeviceID(797)
        let usbDeviceID = AudioDeviceID(798)

        func makeService(includeUSB: Bool) -> AudioDeviceService {
            var devices = [
                AudioInputDevice(deviceID: virtualDeviceID, name: "Hue Sync Audio", uid: "virtual-input"),
                AudioInputDevice(deviceID: unknownDeviceID, name: "Mystery Input", uid: "unknown-input"),
                AudioInputDevice(deviceID: internalMicID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice")
            ]
            if includeUSB {
                devices.append(AudioInputDevice(deviceID: usbDeviceID, name: "USB Microphone", uid: "usb-input"))
            }
            let service = AudioDeviceService(
                initialInputDevices: devices,
                monitorDeviceChanges: false,
                probeCompatibilities: false,
                transportResolver: FakeAudioDeviceTransportResolver(
                    // Unlike the sibling test above, "unknown-input" resolves: it
                    // reports CoreAudio's unknown-transport sentinel rather than
                    // failing the lookup.
                    transports: [
                        virtualDeviceID: kAudioDeviceTransportTypeVirtual,
                        unknownDeviceID: kAudioDeviceTransportTypeUnknown,
                        internalMicID: kAudioDeviceTransportTypeBuiltIn,
                        usbDeviceID: kAudioDeviceTransportTypeUSB
                    ]
                ),
                clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
                defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                    defaultInputDeviceID: internalMicID
                )
            )
            service.audioDeviceIDResolverOverride = { uid in
                switch uid {
                case "virtual-input": return virtualDeviceID
                case "unknown-input": return unknownDeviceID
                case "BuiltInMicrophoneDevice": return internalMicID
                case "usb-input": return usbDeviceID
                default: return nil
                }
            }
            service.clearInputDevicePriorityList()
            return service
        }

        // The USB microphone is enumerated last, so it only wins if the
        // unknown-transport device ahead of it is not ranked physical.
        XCTAssertEqual(makeService(includeUSB: true).resolvedRecordingInputSelection().deviceUID, "usb-input")

        // With no positively identified microphone, the unknown-transport device
        // still outranks the virtual driver enumerated before it.
        XCTAssertEqual(makeService(includeUSB: false).resolvedRecordingInputSelection().deviceUID, "unknown-input")
    }

    /// An automatically created aggregate wraps other devices rather than being
    /// hardware itself, exactly like a user-built one, so it ranks with the
    /// aggregates and not as physical.
    func testClamshellFallbackRanksAutoAggregateWithAggregates() {
        let internalMicID = AudioDeviceID(805)
        let autoAggregateID = AudioDeviceID(806)
        let usbDeviceID = AudioDeviceID(807)

        func makeService(includeUSB: Bool) -> AudioDeviceService {
            var devices = [
                AudioInputDevice(deviceID: autoAggregateID, name: "Aggregate Device", uid: "auto-aggregate-input"),
                AudioInputDevice(deviceID: internalMicID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice")
            ]
            if includeUSB {
                devices.append(AudioInputDevice(deviceID: usbDeviceID, name: "USB Microphone", uid: "usb-input"))
            }
            let service = AudioDeviceService(
                initialInputDevices: devices,
                monitorDeviceChanges: false,
                probeCompatibilities: false,
                transportResolver: FakeAudioDeviceTransportResolver(
                    transports: [
                        autoAggregateID: kAudioDeviceTransportTypeAutoAggregate,
                        internalMicID: kAudioDeviceTransportTypeBuiltIn,
                        usbDeviceID: kAudioDeviceTransportTypeUSB
                    ]
                ),
                clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
                defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                    defaultInputDeviceID: internalMicID
                )
            )
            service.audioDeviceIDResolverOverride = { uid in
                switch uid {
                case "auto-aggregate-input": return autoAggregateID
                case "BuiltInMicrophoneDevice": return internalMicID
                case "usb-input": return usbDeviceID
                default: return nil
                }
            }
            service.clearInputDevicePriorityList()
            return service
        }

        // The auto-aggregate is enumerated first, but a real microphone wins.
        XCTAssertEqual(makeService(includeUSB: true).resolvedRecordingInputSelection().deviceUID, "usb-input")

        // Demotion is a preference, not an exclusion: with nothing better left,
        // the auto-aggregate is still selected.
        XCTAssertEqual(makeService(includeUSB: false).resolvedRecordingInputSelection().deviceUID, "auto-aggregate-input")
    }

    /// Reaches the clamshell fallback with a NON-empty priority list: the sole
    /// priority entry is the internal mic, which the candidate loop rejects, so
    /// resolution must continue into the fallback and pick a device that was
    /// never a candidate.
    func testClamshellFallbackIsReachedWhenEveryPriorityCandidateIsRejected() throws {
        let internalMicID = AudioDeviceID(759)
        let virtualDeviceID = AudioDeviceID(760)
        let usbDeviceID = AudioDeviceID(761)
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: virtualDeviceID, name: "Hue Sync Audio", uid: "virtual-input"),
                AudioInputDevice(deviceID: internalMicID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Microphone", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    virtualDeviceID: kAudioDeviceTransportTypeVirtual,
                    internalMicID: kAudioDeviceTransportTypeBuiltIn,
                    usbDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: internalMicID
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "virtual-input": return virtualDeviceID
            case "BuiltInMicrophoneDevice": return internalMicID
            case "usb-input": return usbDeviceID
            default: return nil
            }
        }
        XCTAssertEqual(service.inputDevicePriorityList.map(\.uid), ["BuiltInMicrophoneDevice"])

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "usb-input")
        XCTAssertEqual(selection.deviceName, "USB Microphone")
    }

    // MARK: - Internal microphone classification reported in diagnostics (#1163)

    func testInternalMicrophoneClassificationMatchesRoutingIdentity() {
        XCTAssertTrue(
            AudioDeviceService.isInternalMicrophone(
                deviceUID: AudioDeviceService.internalMicrophoneDeviceUID,
                transportType: kAudioDeviceTransportTypeBuiltIn
            )
        )
        // The 3.5mm jack shares the builtIn transport but is a different device.
        XCTAssertFalse(
            AudioDeviceService.isInternalMicrophone(
                deviceUID: "BuiltInHeadphoneInputDevice",
                transportType: kAudioDeviceTransportTypeBuiltIn
            )
        )
        // Transport still matters: a non-builtIn device is never the internal mic.
        XCTAssertFalse(
            AudioDeviceService.isInternalMicrophone(
                deviceUID: AudioDeviceService.internalMicrophoneDeviceUID,
                transportType: kAudioDeviceTransportTypeUSB
            )
        )
        XCTAssertFalse(
            AudioDeviceService.isInternalMicrophone(deviceUID: nil, transportType: nil)
        )
    }

    func testFourCCStringRendersDataSourceValues() {
        // 'imic' and 'emic', the values Apple reports for the internal capsule
        // and the 3.5mm jack input respectively.
        XCTAssertEqual(AudioDeviceService.fourCCString(0x696D_6963), "imic")
        XCTAssertEqual(AudioDeviceService.fourCCString(0x656D_6963), "emic")
        // Non-printable values fall back to a decimal rendering.
        XCTAssertEqual(AudioDeviceService.fourCCString(1), "1")
    }

    func testResolvedRecordingInputSelectionKeepsExternalSystemDefaultWhenLidIsClosed() {
        let virtualDeviceID = AudioDeviceID(733)
        let usbDeviceID = AudioDeviceID(734)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: virtualDeviceID, name: "BlackHole 2ch", uid: "virtual-input"),
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Microphone", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    virtualDeviceID: kAudioDeviceTransportTypeVirtual,
                    usbDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: usbDeviceID
            )
        )

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection, .systemDefault)
    }

    func testClosedLidKeepsBuiltInHeadphoneInputPriorityItemAvailable() {
        let headsetDeviceID = AudioDeviceID(735)
        let headset = AudioInputDevice(
            deviceID: headsetDeviceID,
            name: "External Microphone",
            uid: "BuiltInHeadphoneInputDevice"
        )
        let service = AudioDeviceService(
            initialInputDevices: [headset],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [headsetDeviceID: kAudioDeviceTransportTypeBuiltIn]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true)
        )
        let priorityItem = AudioInputDevicePriorityItem(
            uid: headset.uid,
            name: headset.name
        )

        XCTAssertTrue(service.isInputDevicePriorityItemAvailable(priorityItem))
    }

    func testResolvedRecordingInputSelectionKeepsAnalogHeadsetPrimaryWhenLidIsClosed() throws {
        let headsetDeviceID = AudioDeviceID(736)
        let alternateDeviceID = AudioDeviceID(737)
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(
                    uid: "BuiltInHeadphoneInputDevice",
                    name: "External Microphone"
                )
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(
                    deviceID: headsetDeviceID,
                    name: "External Microphone",
                    uid: "BuiltInHeadphoneInputDevice"
                ),
                AudioInputDevice(
                    deviceID: alternateDeviceID,
                    name: "iPhone Microphone",
                    uid: "continuity-input"
                )
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    headsetDeviceID: kAudioDeviceTransportTypeBuiltIn,
                    alternateDeviceID: kAudioDeviceTransportTypeVirtual
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: headsetDeviceID
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "BuiltInHeadphoneInputDevice": return headsetDeviceID
            case "continuity-input": return alternateDeviceID
            default: return nil
            }
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "BuiltInHeadphoneInputDevice")
        XCTAssertEqual(selection.deviceID, headsetDeviceID)
        XCTAssertEqual(selection.deviceName, "External Microphone")
        XCTAssertTrue(selection.hasExplicitDeviceSelection)
    }

    func testResolvedRecordingInputSelectionKeepsAnalogHeadsetSystemDefaultWhenLidIsClosed() {
        let headsetDeviceID = AudioDeviceID(738)
        let alternateDeviceID = AudioDeviceID(739)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(
                    deviceID: headsetDeviceID,
                    name: "External Microphone",
                    uid: "BuiltInHeadphoneInputDevice"
                ),
                AudioInputDevice(
                    deviceID: alternateDeviceID,
                    name: "iPhone Microphone",
                    uid: "continuity-input"
                )
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    headsetDeviceID: kAudioDeviceTransportTypeBuiltIn,
                    alternateDeviceID: kAudioDeviceTransportTypeVirtual
                ]
            ),
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: headsetDeviceID
            )
        )

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection, .systemDefault)
    }

    func testResolvedRecordingInputSelectionSkipsBuiltInMicWhenLidIsClosed() throws {
        let builtInDeviceID = AudioDeviceID(1)
        let usbDeviceID = AudioDeviceID(2)
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone"),
                AudioInputDevicePriorityItem(uid: "usb-input", name: "USB Mic")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let clamshellProvider = FakeClamshellStateProvider(lidClosed: true)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    builtInDeviceID: kAudioDeviceTransportTypeBuiltIn,
                    usbDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            clamshellStateProvider: clamshellProvider
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "BuiltInMicrophoneDevice": return builtInDeviceID
            case "usb-input": return usbDeviceID
            default: return nil
            }
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "usb-input")
        XCTAssertEqual(selection.deviceID, usbDeviceID)
        XCTAssertEqual(selection.deviceName, "USB Mic")
        XCTAssertTrue(selection.hasExplicitDeviceSelection)
    }

    func testResolvedRecordingInputSelectionUsesBuiltInMicWhenLidIsOpen() throws {
        let builtInDeviceID = AudioDeviceID(1)
        let usbDeviceID = AudioDeviceID(2)
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone"),
                AudioInputDevicePriorityItem(uid: "usb-input", name: "USB Mic")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let clamshellProvider = FakeClamshellStateProvider(lidClosed: false)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    builtInDeviceID: kAudioDeviceTransportTypeBuiltIn,
                    usbDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            clamshellStateProvider: clamshellProvider
        )
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "BuiltInMicrophoneDevice": return builtInDeviceID
            case "usb-input": return usbDeviceID
            default: return nil
            }
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertEqual(selection.deviceUID, "BuiltInMicrophoneDevice")
        XCTAssertEqual(selection.deviceID, builtInDeviceID)
        XCTAssertEqual(selection.deviceName, "MacBook Pro Microphone")
        XCTAssertTrue(selection.hasExplicitDeviceSelection)
    }

    func testResolvedRecordingInputSelectionKeepsSystemDefaultWhenNoNonBuiltInClamshellFallbackExists() throws {
        let builtInDeviceID = AudioDeviceID(1)
        UserDefaults.standard.set(
            try JSONEncoder().encode([
                AudioInputDevicePriorityItem(uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone")
            ]),
            forKey: UserDefaultsKeys.inputDevicePriorityList
        )
        let clamshellProvider = FakeClamshellStateProvider(lidClosed: true)
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [builtInDeviceID: kAudioDeviceTransportTypeBuiltIn]
            ),
            clamshellStateProvider: clamshellProvider,
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: builtInDeviceID
            )
        )
        service.audioDeviceIDResolverOverride = { uid in
            uid == "BuiltInMicrophoneDevice" ? builtInDeviceID : nil
        }

        let selection = service.resolvedRecordingInputSelection()

        XCTAssertNil(selection.deviceUID)
        XCTAssertNil(selection.deviceID)
        XCTAssertFalse(selection.hasExplicitDeviceSelection)
    }

    func testIOKitClamshellStateProviderReadsClamshellStateFromRootDomain() {
        let registry = FakeIOKitRegistry(property: NSNumber(value: true))
        let provider = IOKitClamshellStateProvider(registry: registry)

        XCTAssertTrue(provider.isLidClosed())
        XCTAssertEqual(registry.requestedServiceName, "IOPMrootDomain")
        XCTAssertEqual(registry.requestedPropertyName, "AppleClamshellState")
    }

    func testIOKitClamshellStateProviderFallsBackToLidOpenWhenPropertyIsMissing() {
        let registry = FakeIOKitRegistry(property: nil)
        let provider = IOKitClamshellStateProvider(registry: registry)

        XCTAssertFalse(provider.isLidClosed())
    }

    func testPreviewRecoveryEngineSwap_replacesStoredEngineInstance() {
        let service = AudioDeviceService(
            initialInputDevices: [],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )
        let originalEngine = AVAudioEngine()

        service.testingSetPreviewEngine(originalEngine, activeDeviceID: AudioDeviceID(42))
        let replacementEngine = service.testingReplacePreviewEngineForRecoveryIfNeeded(originalEngine)

        XCTAssertNotNil(replacementEngine)
        XCTAssertTrue(service.testingCurrentPreviewEngine() === replacementEngine)
        XCTAssertFalse(service.testingCurrentPreviewEngine() === originalEngine)
        XCTAssertEqual(service.testingCurrentPreviewDeviceID(), AudioDeviceID(42))
    }

    func testPreviewTapPreconditions_throwRetryableMismatchWhenFormatChangesImmediately() throws {
        let service = AudioDeviceService(
            initialInputDevices: [],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )
        let expected = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let current = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false))

        XCTAssertThrowsError(try service.testingValidatePreviewTapInstallationPreconditions(expected: expected, current: current)) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, AudioEngineRecoveryErrorDomains.transientFormatMismatch)
            XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: nsError))
        }
    }

    func testBluetoothPreviewConfigurationChangesAreSuppressedDuringRouteSettleWindow() {
        let service = AudioDeviceService(
            initialInputDevices: [],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )

        service.testingSetPreviewEngine(
            nil,
            activeDeviceID: AudioDeviceID(42),
            usesBluetoothTransport: true
        )
        service.testingBeginBluetoothPreviewConfigurationChangeIgnoreWindow(now: 10)

        XCTAssertTrue(service.testingShouldSuppressBluetoothPreviewConfigurationChange(now: 12.9))
        XCTAssertFalse(service.testingShouldSuppressBluetoothPreviewConfigurationChange(now: 13.1))
    }

    func testNonBluetoothPreviewConfigurationChangesAreNotSuppressed() {
        let service = AudioDeviceService(
            initialInputDevices: [],
            monitorDeviceChanges: false,
            probeCompatibilities: false
        )

        service.testingSetPreviewEngine(
            nil,
            activeDeviceID: AudioDeviceID(43),
            usesBluetoothTransport: false
        )
        service.testingBeginBluetoothPreviewConfigurationChangeIgnoreWindow(now: 10)

        XCTAssertFalse(service.testingShouldSuppressBluetoothPreviewConfigurationChange(now: 11))
    }

    @MainActor
    func testStartPreviewPinsBluetoothInputAsDefaultWithoutChangingOutputAndUsesAggregateEngineRouteUntilPreviewStops() {
        let bluetoothDeviceID = AudioDeviceID(710)
        let inputActivationGuard = FakeAudioInputDeviceActivator()
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [bluetoothDeviceID: kAudioDeviceTransportTypeBluetooth]
        ) { deviceID in
            XCTAssertEqual(deviceID, bluetoothDeviceID)
        }
        let routeStabilizer = FakeBluetoothInputRouteStabilizer { inputDeviceID, reason in
            XCTAssertEqual(inputDeviceID, bluetoothDeviceID)
            XCTAssertEqual(reason, "preview-start")
            return true
        }
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: bluetoothDeviceID, name: "AirPods Max", uid: "airpods-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver,
            bluetoothInputRouteStabilizer: routeStabilizer,
            inputActivationGuard: inputActivationGuard
        )

        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioDeviceIDResolverOverride = { uid in
            uid == "airpods-input" ? bluetoothDeviceID : nil
        }
        service.selectedDeviceUID = "airpods-input"
        service.startPreviewOverride = { preferredDeviceID in
            XCTAssertNil(preferredDeviceID)
        }

        service.startPreview()

        XCTAssertEqual(inputActivationGuard.activateCalls, [
            .init(deviceID: bluetoothDeviceID, reason: "preview-start")
        ])
        XCTAssertTrue(inputActivationGuard.restoreCalls.isEmpty)
        XCTAssertTrue(service.isPreviewActive)

        service.stopPreview()

        XCTAssertEqual(inputActivationGuard.restoreCalls, ["preview-stop"])
    }

    @MainActor
    func testStartPreviewActivatesBluetoothSystemDefaultAndUsesAggregateEngineRoute() {
        let bluetoothDeviceID = AudioDeviceID(712)
        let inputActivationGuard = FakeAudioInputDeviceActivator()
        let routeStabilizer = FakeBluetoothInputRouteStabilizer { inputDeviceID, reason in
            XCTAssertEqual(inputDeviceID, bluetoothDeviceID)
            XCTAssertEqual(reason, "preview-start")
            return true
        }
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: bluetoothDeviceID, name: "System Headset", uid: "system-headset")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [bluetoothDeviceID: kAudioDeviceTransportTypeBluetooth]
            ),
            bluetoothInputRouteStabilizer: routeStabilizer,
            inputActivationGuard: inputActivationGuard,
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: bluetoothDeviceID
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.startPreviewOverride = { preferredDeviceID in
            XCTAssertNil(preferredDeviceID)
        }

        service.startPreview()

        XCTAssertEqual(inputActivationGuard.activateCalls, [
            .init(deviceID: bluetoothDeviceID, reason: "preview-start")
        ])
        XCTAssertTrue(service.isPreviewActive)

        service.stopPreview()

        XCTAssertEqual(inputActivationGuard.restoreCalls, ["preview-stop"])
    }

    @MainActor
    func testStartPreviewKeepsBuiltInSystemDefaultOnDefaultRoute() {
        let builtInDeviceID = AudioDeviceID(713)
        let inputActivationGuard = FakeAudioInputDeviceActivator()
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Microphone", uid: "BuiltInMicrophoneDevice")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [builtInDeviceID: kAudioDeviceTransportTypeBuiltIn]
            ),
            inputActivationGuard: inputActivationGuard,
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: false),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: builtInDeviceID
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.startPreviewOverride = { preferredDeviceID in
            XCTAssertNil(preferredDeviceID)
        }

        service.startPreview()

        XCTAssertTrue(inputActivationGuard.activateCalls.isEmpty)
        XCTAssertTrue(service.isPreviewActive)
    }

    @MainActor
    func testStartPreviewUsesInputOnlyCaptureForBuiltInSystemDefaultClamshellFallback() {
        let builtInDeviceID = AudioDeviceID(715)
        let usbDeviceID = AudioDeviceID(716)
        let inputActivationGuard = FakeAudioInputDeviceActivator()
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: builtInDeviceID, name: "MacBook Microphone", uid: "BuiltInMicrophoneDevice"),
                AudioInputDevice(deviceID: usbDeviceID, name: "Studio Display Microphone", uid: "display-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    builtInDeviceID: kAudioDeviceTransportTypeBuiltIn,
                    usbDeviceID: kAudioDeviceTransportTypeUSB
                ]
            ),
            inputCaptureFactory: inputCaptureFactory,
            inputActivationGuard: inputActivationGuard,
            clamshellStateProvider: FakeClamshellStateProvider(lidClosed: true),
            defaultInputDeviceController: FakeAudioInputDeviceDefaultController(
                defaultInputDeviceID: builtInDeviceID
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.audioDeviceIDResolverOverride = { uid in
            switch uid {
            case "BuiltInMicrophoneDevice": builtInDeviceID
            case "display-input": usbDeviceID
            default: nil
            }
        }

        service.startPreview()

        XCTAssertTrue(inputActivationGuard.activateCalls.isEmpty)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: usbDeviceID, label: "preview", bufferSize: 1024)
        ])
        XCTAssertTrue(service.isPreviewActive)

        service.stopPreview()

        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.stopCalls, 1)
    }

    @MainActor
    func testStartPreviewUsesInputOnlyCaptureForUSBInput() {
        let usbDeviceID = AudioDeviceID(711)
        let inputActivationGuard = FakeAudioInputDeviceActivator()
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
        ) { deviceID in
            XCTAssertEqual(deviceID, usbDeviceID)
        }
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver,
            inputCaptureFactory: inputCaptureFactory,
            inputActivationGuard: inputActivationGuard
        )

        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioDeviceIDResolverOverride = { uid in
            uid == "usb-input" ? usbDeviceID : nil
        }
        service.selectedDeviceUID = "usb-input"

        service.startPreview()

        XCTAssertTrue(inputActivationGuard.activateCalls.isEmpty)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: usbDeviceID, label: "preview", bufferSize: 1024)
        ])
        XCTAssertTrue(service.isPreviewActive)

        service.stopPreview()

        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.stopCalls, 1)
    }

    @MainActor
    func testStartPreviewUsesInputOnlyCaptureForVirtualInput() {
        let virtualDeviceID = AudioDeviceID(714)
        let inputActivationGuard = FakeAudioInputDeviceActivator()
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [virtualDeviceID: kAudioDeviceTransportTypeVirtual]
        ) { deviceID in
            XCTAssertEqual(deviceID, virtualDeviceID)
        }
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: virtualDeviceID, name: "BlackHole 2ch", uid: "blackhole-2ch")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver,
            inputCaptureFactory: inputCaptureFactory,
            inputActivationGuard: inputActivationGuard
        )

        service.hasMicrophonePermissionOverride = true
        service.selectionValidationOverride = { _ in }
        service.audioDeviceIDResolverOverride = { uid in
            uid == "blackhole-2ch" ? virtualDeviceID : nil
        }
        service.selectedDeviceUID = "blackhole-2ch"

        service.startPreview()

        XCTAssertTrue(inputActivationGuard.activateCalls.isEmpty)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: virtualDeviceID, label: "preview", bufferSize: 1024)
        ])
        XCTAssertTrue(service.isPreviewActive)

        service.stopPreview()

        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.stopCalls, 1)
    }

    @MainActor
    func testDiagnosticsReportIncludesSelectedUSBDeviceAndPreviewFailure() throws {
        UserDefaults.standard.set("usb-input", forKey: UserDefaultsKeys.selectedInputDeviceUID)
        let usbDeviceID = AudioDeviceID(711)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        inputCaptureFactory.startError = SelectedInputDeviceError.incompatible(.engineStartFailed)
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
        )
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-input")
            ],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            transportResolver: transportResolver,
            inputCaptureFactory: inputCaptureFactory
        )
        service.hasMicrophonePermissionOverride = true
        service.audioDeviceIDResolverOverride = { uid in
            uid == "usb-input" ? usbDeviceID : nil
        }

        service.startPreview()
        service.hasMicrophonePermissionOverride = false
        let report = service.diagnosticsReport()
        let selectedDevice = try XCTUnwrap(report.devices.first { $0.deviceID == UInt32(usbDeviceID) })

        XCTAssertFalse(service.isPreviewActive)
        XCTAssertEqual(report.selectedInputDeviceUID, "usb-input")
        XCTAssertEqual(report.selectedInputDeviceID, UInt32(usbDeviceID))
        XCTAssertEqual(report.selectedInputDeviceName, "USB Mic")
        XCTAssertEqual(report.previewError, "incompatible:engineStartFailed")
        XCTAssertFalse(report.selectedInputUsesBluetoothTransport)
        XCTAssertTrue(selectedDevice.isSelected)
        XCTAssertTrue(selectedDevice.listedByTypeWhisper)
        XCTAssertEqual(selectedDevice.compatibility, "incompatible:engineStartFailed")
        XCTAssertNil(selectedDevice.inputOnlyCaptureFormat)
        XCTAssertEqual(selectedDevice.inputOnlyCaptureFormatError, "microphonePermissionNotGranted")
    }
}

final class AudioRecordingServiceSelectedDeviceTests: XCTestCase {
    private var originalSelectedDeviceUID: Any?

    override func setUp() {
        super.setUp()
        originalSelectedDeviceUID = UserDefaults.standard.object(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedInputDeviceUID)
    }

    override func tearDown() {
        if let originalSelectedDeviceUID {
            UserDefaults.standard.set(originalSelectedDeviceUID, forKey: UserDefaultsKeys.selectedInputDeviceUID)
        } else {
            UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedInputDeviceUID)
        }
        super.tearDown()
    }

    func testStartRecording_selectedUnavailableDeviceThrowsTypedError() {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = nil

        XCTAssertThrowsError(try service.startRecording()) { error in
            guard case AudioRecordingService.AudioRecordingError.selectedInputDeviceUnavailable = error else {
                return XCTFail("Expected selectedInputDeviceUnavailable, got \(error)")
            }
        }
    }

    func testStartRecording_explicitIncompatibleDeviceDoesNotFallbackToDefault() {
        let service = AudioRecordingService()
        var didReachStartOverride = false

        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = AudioDeviceID(42)
        service.inputAvailabilityOverride = { selectedDeviceID in
            XCTAssertEqual(selectedDeviceID, AudioDeviceID(42))
            return true
        }
        service.startRecordingOverride = {
            didReachStartOverride = true
            throw AudioRecordingService.AudioRecordingError.selectedInputDeviceIncompatible(.cannotSetDevice)
        }

        XCTAssertThrowsError(try service.startRecording()) { error in
            guard case AudioRecordingService.AudioRecordingError.selectedInputDeviceIncompatible(.cannotSetDevice) = error else {
                return XCTFail("Expected selectedInputDeviceIncompatible(.cannotSetDevice), got \(error)")
            }
        }
        XCTAssertTrue(didReachStartOverride)
        XCTAssertFalse(service.isRecording)
    }

    func testStartRecording_withoutExplicitSelectionStillAllowsDefaultInput() {
        let service = AudioRecordingService()
        var didReachStartOverride = false

        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = false
        service.selectedDeviceID = nil
        service.inputAvailabilityOverride = { selectedDeviceID in
            XCTAssertNil(selectedDeviceID)
            return true
        }
        service.startRecordingOverride = {
            didReachStartOverride = true
        }

        XCTAssertNoThrow(try service.startRecording())
        XCTAssertTrue(didReachStartOverride)
        XCTAssertTrue(service.isRecording)
    }

    func testStartRecordingActivatesBluetoothInputWithoutChangingOutputAndRestoresInputOnStop() async {
        var routeEvents: [String] = []
        let inputActivationGuard = FakeAudioInputDeviceActivator { call in
            routeEvents.append("input:\(call.reason)")
        }
        let routeStabilizer = FakeBluetoothInputRouteStabilizer { inputDeviceID, reason in
            XCTAssertEqual(inputDeviceID, AudioDeviceID(42))
            XCTAssertEqual(reason, "recording-start")
            routeEvents.append("stabilize:\(reason)")
            return true
        }
        let service = AudioRecordingService(
            inputActivationGuard: inputActivationGuard,
            bluetoothInputRouteStabilizer: routeStabilizer
        )
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = AudioDeviceID(42)
        service.selectedInputDeviceUsesBluetoothTransport = true
        service.inputAvailabilityOverride = { selectedDeviceID in
            XCTAssertEqual(selectedDeviceID, AudioDeviceID(42))
            return true
        }
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in [] }

        XCTAssertNoThrow(try service.startRecording())
        _ = await service.stopRecording(policy: .immediate)

        XCTAssertEqual(routeEvents, [
            "input:recording-start",
            "stabilize:recording-start"
        ])
        XCTAssertEqual(inputActivationGuard.activateCalls, [
            .init(deviceID: AudioDeviceID(42), reason: "recording-start")
        ])
        XCTAssertEqual(inputActivationGuard.restoreCalls, ["recording-stop-override"])
    }

    func testStartRecordingActivatesBluetoothSystemDefaultWithoutExplicitSelection() async {
        var routeEvents: [String] = []
        let inputActivationGuard = FakeAudioInputDeviceActivator { call in
            routeEvents.append("input:\(call.reason)")
        }
        let routeStabilizer = FakeBluetoothInputRouteStabilizer { inputDeviceID, reason in
            XCTAssertEqual(inputDeviceID, AudioDeviceID(42))
            XCTAssertEqual(reason, "recording-start")
            routeEvents.append("stabilize:\(reason)")
            return true
        }
        let service = AudioRecordingService(
            inputActivationGuard: inputActivationGuard,
            bluetoothInputRouteStabilizer: routeStabilizer
        )
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = false
        service.selectedDeviceID = AudioDeviceID(42)
        service.selectedInputDeviceUsesBluetoothTransport = true
        service.inputAvailabilityOverride = { selectedDeviceID in
            XCTAssertEqual(selectedDeviceID, AudioDeviceID(42))
            return true
        }
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in [] }

        XCTAssertNoThrow(try service.startRecording())
        _ = await service.stopRecording(policy: .immediate)

        XCTAssertEqual(routeEvents, [
            "input:recording-start",
            "stabilize:recording-start"
        ])
        XCTAssertEqual(inputActivationGuard.activateCalls, [
            .init(deviceID: AudioDeviceID(42), reason: "recording-start")
        ])
        XCTAssertEqual(inputActivationGuard.restoreCalls, ["recording-stop-override"])
    }

    func testSelectedDeviceUsesBluetoothTransport_resolvesTransportFromSelectedUID() {
        let bluetoothDeviceID = AudioDeviceID(700)
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [bluetoothDeviceID: kAudioDeviceTransportTypeBluetoothLE]
        ) { deviceID in
            XCTAssertEqual(deviceID, bluetoothDeviceID)
        }
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: bluetoothDeviceID, name: "Jabra PRO 930", uid: "jabra-pro-930")
            ],
            monitorDeviceChanges: false,
            transportResolver: transportResolver
        )

        service.selectionValidationOverride = { _ in }
        service.audioDeviceIDResolverOverride = { uid in
            uid == "jabra-pro-930" ? bluetoothDeviceID : nil
        }

        service.selectedDeviceUID = "jabra-pro-930"

        XCTAssertTrue(service.selectedDeviceUsesBluetoothTransport)
    }

    func testSelectedDeviceUsesBluetoothTransport_returnsFalseForUSBAndDefaultInput() {
        let usbDeviceID = AudioDeviceID(701)
        let transportResolver = FakeAudioDeviceTransportResolver(
            transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
        ) { deviceID in
            XCTAssertEqual(deviceID, usbDeviceID)
        }
        let service = AudioDeviceService(
            initialInputDevices: [
                AudioInputDevice(deviceID: usbDeviceID, name: "USB Mic", uid: "usb-mic")
            ],
            monitorDeviceChanges: false,
            transportResolver: transportResolver
        )

        XCTAssertFalse(service.selectedDeviceUsesBluetoothTransport)

        service.selectionValidationOverride = { _ in }
        service.audioDeviceIDResolverOverride = { uid in
            uid == "usb-mic" ? usbDeviceID : nil
        }

        service.selectedDeviceUID = "usb-mic"

        XCTAssertFalse(service.selectedDeviceUsesBluetoothTransport)
    }

    func testBluetoothInputReadinessTimesOutWhenNoBuffersArrive() {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 0.002,
            pollInterval: 0.001,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        XCTAssertThrowsError(try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: { nil },
            isEngineRunning: nil,
            shouldCancel: { false }
        )) { error in
            guard case AudioRecordingService.AudioRecordingError.noAudioData = error else {
                return XCTFail("Expected noAudioData, got \(error)")
            }
        }
    }

    func testBluetoothInputReadinessHonorsSharedFiveSecondDeadline() {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 30,
            missingBufferRecoveryInterval: .infinity,
            pollInterval: 0.1,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        XCTAssertThrowsError(try checker.waitForInitialInput(
            label: "test",
            deadline: 5,
            readinessSnapshot: { nil },
            isEngineRunning: nil,
            shouldCancel: { false }
        )) { error in
            guard case AudioRecordingService.AudioRecordingError.noAudioData = error else {
                return XCTFail("Expected noAudioData, got \(error)")
            }
        }
        XCTAssertEqual(clock.now, 5, accuracy: 0.001)
    }

    func testBluetoothInputReadinessTreatsMissingBuffersAsRetryable() {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 5,
            missingBufferRecoveryInterval: 0.2,
            pollInterval: 0.05,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        XCTAssertThrowsError(try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: { nil },
            isEngineRunning: nil,
            shouldCancel: { false }
        )) { error in
            XCTAssertEqual(
                (error as NSError).domain,
                AudioEngineRecoveryErrorDomains.transientFormatMismatch
            )
            XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: error))
        }
        XCTAssertGreaterThanOrEqual(clock.now, 0.2)
        XCTAssertLessThan(clock.now, 1)
    }

    func testBluetoothInputReadinessThrowsRetryableErrorWhenEngineStopsBeforeReadiness() {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 0.05,
            pollInterval: 0.001,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )
        var engineRunningProbeCalls = 0

        XCTAssertThrowsError(try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: { nil },
            isEngineRunning: {
                engineRunningProbeCalls += 1
                return engineRunningProbeCalls == 1
            },
            shouldCancel: { false }
        )) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, AudioEngineRecoveryErrorDomains.transientFormatMismatch)
            XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: error))
        }
        XCTAssertGreaterThanOrEqual(engineRunningProbeCalls, 2)
    }

    /// An idle engine on the default route sits on an aggregate that follows the system default
    /// input, and that rebuild alone switches AirPods to call-quality audio (#1958).
    func testPreparedDefaultInputIsBoundToTheDeviceInsteadOfTheDefaultRoute() async {
        for transport in [kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB] {
            await assertPreparedDefaultInputIsBoundToTheDevice(transport: transport)
        }
    }

    private func assertPreparedDefaultInputIsBoundToTheDevice(transport: UInt32) async {
        let deviceID = AudioDeviceID(733)
        turnOffMicrophonePrerollForThisTest()
        let service = AudioRecordingService(
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID),
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [deviceID: transport]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.engineTeardownOverride = { _ in }
        // Binding a real device would ask for microphone access and block coreaudiod until the
        // prompt is answered, so the preparation stops right after recording the binding.
        let boundDeviceIDs = OSAllocatedUnfairLock(initialState: [AudioDeviceID]())
        service.pinnedInputDeviceBindingOverride = { deviceID in
            boundDeviceIDs.withLock { $0.append(deviceID) }
            throw CancellationError()
        }

        service.prepareRecordingInputIfEligible()
        await service.testingWaitForScheduledRecordingInputPreparation()

        XCTAssertEqual(boundDeviceIDs.withLock { $0 }, [deviceID])
    }

    /// The pre-roll keeps a USB system default running in the input-only session, which a
    /// second, engine-based preparation must not replace.
    func testStopReturnsTheRecordingBeforeTheDefaultInputEngineHasStopped() async {
        turnOffMicrophonePrerollForThisTest()
        let deviceID = AudioDeviceID(735)
        let service = AudioRecordingService(
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID),
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [deviceID: kAudioDeviceTransportTypeUSB]
            )
        )
        service.hasMicrophonePermissionOverride = true
        let engine = AVAudioEngine()
        let tornDownEngine = OSAllocatedUnfairLock<ObjectIdentifier?>(initialState: nil)
        service.engineTeardownOverride = { stopped in
            tornDownEngine.withLock { $0 = ObjectIdentifier(stopped) }
        }
        service.testingSetAudioEngine(engine)
        // Starts and preparations wait on this queue, so they stay behind the engine's stop.
        let queueGate = DispatchSemaphore(value: 0)
        service.testingBlockRecordingStartQueue(until: queueGate)

        _ = await service.stopRecording(policy: .immediate)

        XCTAssertNil(tornDownEngine.withLock { $0 })
        // Keeps the preparation after the stop from binding an input in the test host.
        service.hasMicrophonePermissionOverride = false
        queueGate.signal()
        await service.testingWaitForScheduledRecordingInputPreparation()
        XCTAssertEqual(tornDownEngine.withLock { $0 }, ObjectIdentifier(engine))
    }

    func testPrerollPreparesAUSBDefaultInputThroughTheInputOnlySession() async {
        let deviceID = AudioDeviceID(736)
        let preferenceKey = UserDefaultsKeys.microphonePrerollEnabled
        let originalPreference = UserDefaults.standard.object(forKey: preferenceKey)
        UserDefaults.standard.set(true, forKey: preferenceKey)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
        }
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioRecordingService(
            inputCaptureFactory: inputCaptureFactory,
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID),
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [deviceID: kAudioDeviceTransportTypeUSB]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.pinnedInputDeviceBindingOverride = { _ in
            XCTFail("the pre-roll does not use the engine for this input")
            throw CancellationError()
        }

        service.prepareRecordingInputIfEligible()
        await service.testingWaitForScheduledRecordingInputPreparation()

        XCTAssertEqual(inputCaptureFactory.prepareCalls.map(\.deviceID), [deviceID])
    }

    func testIneligibleBluetoothClaimPreservesPreparedBuiltInInputAcrossDictations() {
        let deviceID = AudioDeviceID(733)
        let service = AudioRecordingService(
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID),
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [deviceID: kAudioDeviceTransportTypeBuiltIn]
            )
        )
        service.hasMicrophonePermissionOverride = true

        for _ in 0..<3 {
            let engine = AVAudioEngine()
            service.testingSetPreparedDefaultInput(engine, deviceID: deviceID)

            XCTAssertFalse(service.testingClaimPreparedBluetoothInputIfEligible())
            XCTAssertTrue(service.testingClaimPreparedDefaultInputIfEligible() === engine)
            XCTAssertTrue(service.testingCurrentAudioEngine() === engine)
            service.testingSetAudioEngine(nil)
        }
    }

    func testPreparedBluetoothClaimTransfersActivationOwnershipAcrossDictations() {
        let preferenceKey = UserDefaultsKeys.airPodsInstantStartEnabled
        let originalPreference = UserDefaults.standard.object(forKey: preferenceKey)
        UserDefaults.standard.set(true, forKey: preferenceKey)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
        }
        let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: 1)
        let activation = AudioInputDeviceActivationGuard(controller: controller)
        let service = AudioRecordingService(inputActivationGuard: activation)
        service.hasMicrophonePermissionOverride = true
        service.configureInputSelection(
            deviceID: 2,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: true
        )
        XCTAssertTrue(activation.activate(deviceID: 2, reason: "preparation"))

        for _ in 0..<3 {
            XCTAssertTrue(activation.activate(deviceID: 2, reason: "recording-start"))
            XCTAssertTrue(service.testingClaimPreparedBluetoothInput(RunningAudioEngine(), deviceID: 2))
            XCTAssertEqual(controller.setCalls, [2])
            service.testingSetAudioEngine(nil)
        }

        activation.restore(reason: "preparation-invalidated")
        XCTAssertEqual(controller.setCalls, [2, 1])
        XCTAssertTrue(activation.activate(deviceID: 3, reason: "different-input"))
        activation.restore(reason: "test-finished")
    }

    func testBluetoothStopReleaseTearsDownInputInsteadOfKeepingItPrepared() async {
        let preferenceKey = UserDefaultsKeys.airPodsInstantStartEnabled
        let originalPreference = UserDefaults.standard.object(forKey: preferenceKey)
        UserDefaults.standard.set(true, forKey: preferenceKey)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
        }

        let deviceID = AudioDeviceID(2)
        let activation = FakeAudioInputDeviceActivator()
        let service = AudioRecordingService(
            inputActivationGuard: activation,
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID)
        )
        service.hasMicrophonePermissionOverride = true
        service.configureInputSelection(
            deviceID: deviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: true
        )
        let engine = AVAudioEngine()
        var tornDownEngine: AVAudioEngine?
        service.engineTeardownOverride = { tornDownEngine = $0 }
        service.testingSetAudioEngine(engine)
        let generation = service.testingBeginBluetoothInputGeneration()

        _ = await service.stopRecording(
            policy: .immediate,
            bluetoothBehavior: .release
        )

        XCTAssertTrue(tornDownEngine === engine)
        XCTAssertEqual(
            service.testingConsumeBluetoothInputSamples([0.5], inputRMS: 0.5, generation: generation),
            .ignored
        )
        XCTAssertFalse(service.testingHasPreparedBluetoothInput())
        XCTAssertEqual(activation.restoreCalls, ["recording-stop"])
    }

    func testBluetoothStopReleaseInvalidatesPreparedAndInFlightInputs() async {
        let deviceID = AudioDeviceID(2)
        let activation = FakeAudioInputDeviceActivator()
        let service = AudioRecordingService(
            inputActivationGuard: activation,
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID)
        )
        service.hasMicrophonePermissionOverride = true
        service.configureInputSelection(
            deviceID: deviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: true
        )

        let recordingEngine = AVAudioEngine()
        let preparedEngine = AVAudioEngine()
        var tornDownEngines: [AVAudioEngine] = []
        service.engineTeardownOverride = { tornDownEngines.append($0) }
        service.testingSetAudioEngine(recordingEngine)
        service.testingSetPreparedBluetoothInput(preparedEngine, deviceID: deviceID)
        let preparationGeneration = service.testingPreparedInputGeneration()

        _ = await service.stopRecording(
            policy: .immediate,
            bluetoothBehavior: .release
        )

        XCTAssertNotEqual(service.testingPreparedInputGeneration(), preparationGeneration)
        XCTAssertFalse(service.testingHasPreparedBluetoothInput())
        XCTAssertEqual(tornDownEngines.count, 2)
        XCTAssertTrue(tornDownEngines.contains { $0 === preparedEngine })
        XCTAssertTrue(tornDownEngines.contains { $0 === recordingEngine })
        XCTAssertEqual(
            activation.restoreCalls,
            ["bluetooth-instant-start-prewarm-invalidated", "recording-stop"]
        )
    }

    func testBluetoothStopReleaseInvalidatesQueuedInputPreparation() async {
        let preferenceKey = UserDefaultsKeys.airPodsInstantStartEnabled
        let originalPreference = UserDefaults.standard.object(forKey: preferenceKey)
        UserDefaults.standard.set(true, forKey: preferenceKey)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
        }

        let deviceID = AudioDeviceID(2)
        let activation = FakeAudioInputDeviceActivator()
        let queueGate = DispatchSemaphore(value: 0)
        defer { queueGate.signal() }
        let service = AudioRecordingService(
            inputActivationGuard: activation,
            bluetoothInputRouteStabilizer: FakeBluetoothInputRouteStabilizer { _, _ in false },
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID)
        )
        service.hasMicrophonePermissionOverride = true
        service.configureInputSelection(
            deviceID: deviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: true
        )
        let preparationGeneration = service.testingPreparedInputGeneration()
        service.testingBlockRecordingStartQueue(until: queueGate)
        service.prepareRecordingInputIfEligible()

        let stopTask = Task {
            await service.stopRecording(
                policy: .immediate,
                bluetoothBehavior: .release
            )
        }
        let didInvalidatePreparation = await waitUntil(timeout: 1) {
            service.testingPreparedInputGeneration() != preparationGeneration
        }
        XCTAssertTrue(didInvalidatePreparation)
        queueGate.signal()
        _ = await stopTask.value
        await service.testingWaitForScheduledRecordingInputPreparation()

        XCTAssertTrue(activation.activateCalls.isEmpty)
    }

    func testStalePrerollFailureCallbackKeepsTheReplacementStreamAndItsRetryBudget() async {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = false
        service.engineTeardownOverride = { _ in }
        let oldEngine = AVAudioEngine()
        service.testingSetPreparedDefaultInput(oldEngine, deviceID: 1, isStreaming: true)
        let oldGeneration = service.testingPreparedInputGeneration()

        // An input change invalidates the old stream, then the replacement is armed.
        service.configureInputSelection(
            deviceID: 7,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )
        service.testingSetPreparedDefaultInput(AVAudioEngine(), deviceID: 1, isStreaming: true)
        let replacementGeneration = service.testingPreparedInputGeneration()
        XCTAssertNotEqual(oldGeneration, replacementGeneration)

        // More late callbacks than the retry budget allows must still change nothing.
        for _ in 0...MicrophonePrerollRearmPolicy.maximumFailuresInWindow {
            service.testingHandlePrerollStreamFailure(
                reason: "configuration-change",
                streamGeneration: oldGeneration
            )
        }
        await service.testingWaitForScheduledRecordingInputPreparation()

        XCTAssertTrue(service.testingHasStreamingBuiltInInput())
        XCTAssertEqual(service.testingPreparedInputGeneration(), replacementGeneration)
        XCTAssertFalse(service.testingPrerollRearmHasGivenUp)
    }

    func testPrerollFailureCallbackOfTheCurrentStreamStillReleasesIt() async {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = false
        service.engineTeardownOverride = { _ in }
        service.testingSetPreparedDefaultInput(AVAudioEngine(), deviceID: 1, isStreaming: true)
        let generation = service.testingPreparedInputGeneration()

        service.testingHandlePrerollStreamFailure(reason: "configuration-change", streamGeneration: generation)
        await service.testingWaitForScheduledRecordingInputPreparation()

        XCTAssertFalse(service.testingHasStreamingBuiltInInput())
        XCTAssertNotEqual(service.testingPreparedInputGeneration(), generation)
    }

    func testTerminalRecoveryFailureSchedulesInputPreparationAgain() async {
        let usbDeviceID = AudioDeviceID(735)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioRecordingService(
            inputCaptureFactory: inputCaptureFactory,
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { $0 == usbDeviceID }
        service.configureInputSelection(
            deviceID: usbDeviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )
        var tornDownEngine: AVAudioEngine?
        service.engineTeardownOverride = { tornDownEngine = $0 }
        let recordingEngine = AVAudioEngine()
        service.testingSetAudioEngine(recordingEngine)
        XCTAssertFalse(service.testingHasPreparedInputOnlyCapture(deviceID: usbDeviceID))

        service.testingFailActiveRecordingDueToRecovery(.engineStartFailed("test"))

        XCTAssertTrue(tornDownEngine === recordingEngine)
        let didPrepareAgain = await waitUntil(timeout: 2) {
            service.testingHasPreparedInputOnlyCapture(deviceID: usbDeviceID)
        }
        XCTAssertTrue(didPrepareAgain)
    }

    func testBluetoothReleaseStopDropsThePreparationScheduledByARecoveryFailure() async {
        let preferenceKey = UserDefaultsKeys.airPodsInstantStartEnabled
        let originalPreference = UserDefaults.standard.object(forKey: preferenceKey)
        UserDefaults.standard.set(true, forKey: preferenceKey)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
        }

        let deviceID = AudioDeviceID(2)
        let activation = FakeAudioInputDeviceActivator()
        let queueGate = DispatchSemaphore(value: 0)
        defer { queueGate.signal() }
        let service = AudioRecordingService(
            inputActivationGuard: activation,
            bluetoothInputRouteStabilizer: FakeBluetoothInputRouteStabilizer { _, _ in false },
            defaultInputController: FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID)
        )
        service.hasMicrophonePermissionOverride = true
        service.configureInputSelection(
            deviceID: deviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: true
        )
        service.engineTeardownOverride = { _ in }
        service.testingSetAudioEngine(AVAudioEngine())
        let preparationGeneration = service.testingPreparedInputGeneration()
        service.testingBlockRecordingStartQueue(until: queueGate)

        service.testingFailActiveRecordingDueToRecovery(.engineStartFailed("test"))
        let stopTask = Task {
            await service.stopRecording(policy: .immediate, bluetoothBehavior: .release)
        }
        let didInvalidatePreparation = await waitUntil(timeout: 1) {
            service.testingPreparedInputGeneration() != preparationGeneration
        }
        XCTAssertTrue(didInvalidatePreparation)
        queueGate.signal()
        _ = await stopTask.value
        try? await Task.sleep(for: .milliseconds(500))
        await service.testingWaitForScheduledRecordingInputPreparation()

        XCTAssertTrue(activation.activateCalls.isEmpty)
        XCTAssertFalse(service.testingHasPreparedBluetoothInput())
    }

    func testPrerollStaysSuspendedWhenLaunchedOnALockedScreen() {
        let preferenceKey = UserDefaultsKeys.microphonePrerollEnabled
        let originalPreference = UserDefaults.standard.object(forKey: preferenceKey)
        UserDefaults.standard.set(true, forKey: preferenceKey)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
        }

        let unlocked = AudioRecordingService(isScreenLocked: { false })
        XCTAssertTrue(unlocked.testingIsMicrophonePrerollActive)

        let locked = AudioRecordingService(isScreenLocked: { true })
        XCTAssertFalse(locked.testingIsMicrophonePrerollActive)

        locked.resumeMicrophonePreroll()
        XCTAssertTrue(locked.testingIsMicrophonePrerollActive)
    }

    func testBluetoothStopReleaseWaitsForInFlightPreparationCleanup() async {
        let preferenceKey = UserDefaultsKeys.airPodsInstantStartEnabled
        let originalPreference = UserDefaults.standard.object(forKey: preferenceKey)
        UserDefaults.standard.set(true, forKey: preferenceKey)
        defer {
            if let originalPreference {
                UserDefaults.standard.set(originalPreference, forKey: preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: preferenceKey)
            }
        }

        let originalDeviceID = AudioDeviceID(1)
        let bluetoothDeviceID = AudioDeviceID(2)
        let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: originalDeviceID)
        let activation = AudioInputDeviceActivationGuard(controller: controller)
        let routeStabilizer = CancellableBluetoothInputRouteStabilizer()
        let service = AudioRecordingService(
            inputActivationGuard: activation,
            bluetoothInputRouteStabilizer: routeStabilizer,
            defaultInputController: controller
        )
        service.hasMicrophonePermissionOverride = true
        service.configureInputSelection(
            deviceID: bluetoothDeviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: true
        )
        service.engineTeardownOverride = { _ in }
        service.testingSetAudioEngine(RunningAudioEngine())
        XCTAssertTrue(activation.activate(deviceID: bluetoothDeviceID, reason: "recording-start"))

        let stopTask = Task {
            await service.stopRecording(
                policy: .finalizeShortSpeech(maxExtraCapture: 0.2),
                bluetoothBehavior: .release
            )
        }
        let didClaimRecordingEngine = await waitUntil(timeout: 1) {
            service.testingCurrentAudioEngine() == nil
        }
        XCTAssertTrue(didClaimRecordingEngine)

        service.prepareRecordingInputIfEligible()
        let didEnterPreparation = await waitUntil(timeout: 1) { routeStabilizer.hasEntered }
        XCTAssertTrue(didEnterPreparation)

        _ = await stopTask.value

        XCTAssertEqual(controller.defaultInputDeviceID(), originalDeviceID)
        XCTAssertEqual(controller.setCalls, [bluetoothDeviceID, originalDeviceID])
    }

    func testPreparedBluetoothInputWaitsForFreshSilentBuffer() throws {

        let clock = FakeReadinessClock()
        let tracker = BluetoothInputStartupTracker(now: { clock.now })
        let oldGeneration = tracker.beginGeneration()
        _ = tracker.consume(samples: [0.8], inputRMS: 0.8, generation: oldGeneration)
        tracker.disarm(generation: oldGeneration)
        let generation = try XCTUnwrap(tracker.armExistingGeneration(oldGeneration))
        let checker = BluetoothInputReadinessChecker(
            silentFallback: 0,
            requiredSignalBufferCount: 1,
            now: { clock.now },
            sleep: { delay in
                clock.now += delay
                _ = tracker.consume(samples: [0], inputRMS: 0, generation: generation)
            }
        )

        try checker.waitForInitialInput(
            label: "prepared-test",
            deadline: nil,
            readinessSnapshot: { tracker.snapshot(for: generation) },
            isEngineRunning: { true },
            shouldCancel: { false }
        )

        XCTAssertEqual(clock.now, 0.01, accuracy: 0.001)
        XCTAssertEqual(tracker.promoteCurrentGeneration()?.samples, [0])
    }

    /// A prepared stream can go dead between dictations (#1606): the claim must not take it.
    func testPreparedBluetoothInputClaimReportsDigitalSilenceAsSilentStream() throws {
        let clock = FakeReadinessClock()
        let tracker = BluetoothInputStartupTracker(now: { clock.now })
        let oldGeneration = tracker.beginGeneration()
        _ = tracker.consume(samples: [0.8], inputRMS: 0.8, generation: oldGeneration)
        tracker.disarm(generation: oldGeneration)
        let generation = try XCTUnwrap(tracker.armExistingGeneration(oldGeneration))
        let checker = BluetoothInputReadinessChecker(
            silentFallback: AudioRecordingService.preparedBluetoothSilentStreamFallback,
            requiredSignalBufferCount: 1,
            now: { clock.now },
            sleep: { delay in
                clock.now += delay
                _ = tracker.consume(samples: [0, 0], inputRMS: 0, generation: generation)
            }
        )

        let readiness = try checker.waitForInitialInput(
            label: "prepared-test",
            deadline: nil,
            readinessSnapshot: { tracker.snapshot(for: generation) },
            isEngineRunning: { true },
            shouldCancel: { false }
        )

        XCTAssertEqual(readiness, .silentStream)
        XCTAssertGreaterThanOrEqual(clock.now, AudioRecordingService.preparedBluetoothSilentStreamFallback)
        XCTAssertLessThan(clock.now, 0.5)
    }

    func testPreparedBluetoothInputClaimAcceptsSignalAfterSilentBuffer() throws {
        let clock = FakeReadinessClock()
        let tracker = BluetoothInputStartupTracker(now: { clock.now })
        let oldGeneration = tracker.beginGeneration()
        tracker.disarm(generation: oldGeneration)
        let generation = try XCTUnwrap(tracker.armExistingGeneration(oldGeneration))
        var buffers: [[Float]] = [[0, 0], [0, 0.0003]]
        let checker = BluetoothInputReadinessChecker(
            silentFallback: AudioRecordingService.preparedBluetoothSilentStreamFallback,
            requiredSignalBufferCount: 1,
            now: { clock.now },
            sleep: { delay in
                clock.now += delay
                guard !buffers.isEmpty else { return }
                let samples = buffers.removeFirst()
                _ = tracker.consume(samples: samples, inputRMS: samples.max() ?? 0, generation: generation)
            }
        )

        let readiness = try checker.waitForInitialInput(
            label: "prepared-test",
            deadline: nil,
            readinessSnapshot: { tracker.snapshot(for: generation) },
            isEngineRunning: { true },
            shouldCancel: { false }
        )

        XCTAssertEqual(readiness, .signal)
        XCTAssertEqual(clock.now, 0.02, accuracy: 0.001)
    }

    func testBluetoothInputReadinessRejectsReadyCandidateAfterRouteChange() {
        let checker = BluetoothInputReadinessChecker()

        XCTAssertThrowsError(try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: {
                AudioInputReadinessSnapshot(
                    generation: 1,
                    consecutiveBufferCount: 3,
                    buffersSinceSignal: 3,
                    continuousDuration: 0.02,
                    lastBufferTimestamp: 0
                )
            },
            isEngineRunning: { false },
            shouldCancel: { false }
        )) { error in
            XCTAssertEqual(
                (error as NSError).domain,
                AudioEngineRecoveryErrorDomains.transientFormatMismatch
            )
            XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: error))
        }
    }

    func testBluetoothInputReadinessAcceptsSignalBeginningAfterOneAndAHalfSeconds() {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 5,
            pollInterval: 0.05,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        XCTAssertNoThrow(try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: {
                guard clock.now >= 1.5 else { return nil }
                let buffersSinceSignal = min(3, 1 + Int((clock.now - 1.5) / 0.1))
                return AudioInputReadinessSnapshot(
                    generation: 1,
                    consecutiveBufferCount: buffersSinceSignal,
                    buffersSinceSignal: buffersSinceSignal,
                    continuousDuration: clock.now - 1.5,
                    lastBufferTimestamp: clock.now
                )
            },
            isEngineRunning: nil,
            shouldCancel: { false }
        ))
        XCTAssertGreaterThanOrEqual(clock.now, 1.7)
        XCTAssertLessThan(clock.now, 2)
    }

    func testBluetoothInputReadinessAcceptsImmediateStableSignal() throws {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 5,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        let readiness = try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: {
                AudioInputReadinessSnapshot(
                    generation: 1,
                    consecutiveBufferCount: 3,
                    buffersSinceSignal: 3,
                    continuousDuration: 0.02,
                    lastBufferTimestamp: clock.now
                )
            },
            isEngineRunning: nil,
            shouldCancel: { false }
        )
        XCTAssertEqual(readiness, .signal)
        XCTAssertEqual(clock.now, 0)
    }

    func testBluetoothInputReadinessUsesThreeSecondSilentStreamFallback() throws {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 5,
            silentFallback: 3,
            pollInterval: 0.1,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        let readiness = try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: {
                AudioInputReadinessSnapshot(
                    generation: 1,
                    consecutiveBufferCount: max(3, Int(clock.now / 0.1)),
                    buffersSinceSignal: 0,
                    continuousDuration: clock.now,
                    lastBufferTimestamp: clock.now
                )
            },
            isEngineRunning: nil,
            shouldCancel: { false }
        )
        XCTAssertEqual(readiness, .silentStream)
        XCTAssertGreaterThanOrEqual(clock.now, 3)
        XCTAssertLessThan(clock.now, 3.2)
    }

    func testBluetoothInputReadinessUsesSilentFallbackOfTheCall() throws {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 5,
            silentFallback: 3,
            pollInterval: 0.1,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        let readiness = try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            silentFallback: AudioRecordingService.bluetoothSilentStreamFallbackAfterRebuild,
            readinessSnapshot: {
                AudioInputReadinessSnapshot(
                    generation: 1,
                    consecutiveBufferCount: max(3, Int(clock.now / 0.1)),
                    buffersSinceSignal: 0,
                    continuousDuration: clock.now,
                    lastBufferTimestamp: clock.now
                )
            },
            isEngineRunning: nil,
            shouldCancel: { false }
        )
        XCTAssertEqual(readiness, .silentStream)
        XCTAssertGreaterThanOrEqual(clock.now, 1)
        XCTAssertLessThan(clock.now, 1.2)
    }

    func testBluetoothInputReadinessTreatsStagnatingBuffersAsRetryable() {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 5,
            maximumBufferGap: 0.25,
            pollInterval: 0.1,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        XCTAssertThrowsError(try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: {
                AudioInputReadinessSnapshot(
                    generation: 1,
                    consecutiveBufferCount: 1,
                    buffersSinceSignal: 0,
                    continuousDuration: 0,
                    lastBufferTimestamp: 0
                )
            },
            isEngineRunning: nil,
            shouldCancel: { false }
        )) { error in
            XCTAssertEqual(
                (error as NSError).domain,
                AudioEngineRecoveryErrorDomains.transientFormatMismatch
            )
        }
    }

    func testBluetoothInputReadinessCanBeCancelledBeforeReady() {
        let clock = FakeReadinessClock()
        let checker = BluetoothInputReadinessChecker(
            timeout: 5,
            pollInterval: 0.1,
            now: { clock.now },
            sleep: { clock.now += $0 }
        )

        XCTAssertThrowsError(try checker.waitForInitialInput(
            label: "test",
            deadline: nil,
            readinessSnapshot: { nil },
            isEngineRunning: nil,
            shouldCancel: { clock.now >= 0.2 }
        )) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertLessThan(clock.now, 1)
    }

    func testBluetoothRouteStabilizationCanBeCancelledBeforeTimeout() {
        let clock = FakeReadinessClock()

        XCTAssertFalse(BluetoothAudioRouteStabilizer.waitForActivatedDefaultRoute(
            inputDeviceID: AudioDeviceID(938),
            reason: "test",
            timeout: 5,
            stableDuration: 0.25,
            pollInterval: 0.1,
            now: { clock.now },
            sleep: { clock.now += $0 },
            readDefaultInput: { AudioDeviceID(1) },
            shouldCancel: { clock.now >= 0.2 }
        ))
        XCTAssertEqual(clock.now, 0.2, accuracy: 0.001)
    }

    func testBluetoothInputStartupTrackerRejectsOldGenerationsAndPromotesOnlyCurrentSamples() throws {
        let clock = FakeReadinessClock()
        let tracker = BluetoothInputStartupTracker(now: { clock.now })
        let firstGeneration = tracker.beginGeneration()

        XCTAssertEqual(
            tracker.consume(samples: [0.2, 0.1], inputRMS: 0.15, generation: firstGeneration),
            .staged
        )

        clock.now = 0.1
        let secondGeneration = tracker.beginGeneration()
        XCTAssertEqual(
            tracker.consume(samples: [0.9], inputRMS: 0.9, generation: firstGeneration),
            .ignored
        )
        XCTAssertNil(tracker.snapshot(for: firstGeneration))

        XCTAssertEqual(
            tracker.consume(samples: [0, 0.3], inputRMS: 0.2, generation: secondGeneration),
            .staged
        )
        clock.now = 0.15
        XCTAssertEqual(
            tracker.consume(samples: [0.4], inputRMS: 0.4, generation: secondGeneration),
            .staged
        )
        clock.now = 0.2
        XCTAssertEqual(
            tracker.consume(samples: [0.5], inputRMS: 0.5, generation: secondGeneration),
            .staged
        )

        let snapshot = try XCTUnwrap(tracker.snapshot(for: secondGeneration))
        XCTAssertEqual(snapshot.buffersSinceSignal, 3)
        XCTAssertEqual(snapshot.consecutiveBufferCount, 3)

        let promotion = try XCTUnwrap(tracker.promoteCurrentGeneration())
        XCTAssertEqual(promotion.generation, secondGeneration)
        XCTAssertEqual(promotion.samples, [0, 0.3, 0.4, 0.5])
        XCTAssertEqual(promotion.peakInputRMS, 0.5)
        XCTAssertEqual(
            tracker.consume(samples: [0.6], inputRMS: 0.6, generation: secondGeneration),
            .appendDirectly
        )
        XCTAssertNil(tracker.promoteCurrentGeneration())
    }

    func testBluetoothInputStartupTrackerRearmRejectsQueuedPrewarmSamples() throws {
        let tracker = BluetoothInputStartupTracker()
        let prewarmGeneration = tracker.beginGeneration()
        tracker.disarm(generation: prewarmGeneration)

        let recordingGeneration = try XCTUnwrap(tracker.armExistingGeneration(prewarmGeneration))

        XCTAssertNotEqual(recordingGeneration, prewarmGeneration)
        XCTAssertEqual(tracker.currentGenerationIfAvailable, recordingGeneration)
        XCTAssertFalse(tracker.isActiveGeneration(prewarmGeneration))
        XCTAssertTrue(tracker.isActiveGeneration(recordingGeneration))
        XCTAssertEqual(
            tracker.consume(samples: [0.9], inputRMS: 0.9, generation: prewarmGeneration),
            .ignored
        )
        XCTAssertEqual(
            tracker.consume(samples: [0.2], inputRMS: 0.2, generation: recordingGeneration),
            .staged
        )
    }

    func testAsyncRecordingStartCancellationDuringPreparationDoesNotBecomeRecording() async throws {
        let recoveryDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(recoveryDirectory) }
        let enteredStart = expectation(description: "async Bluetooth start entered")
        let releaseStart = DispatchSemaphore(value: 0)
        defer { releaseStart.signal() }
        let inputActivationGuard = FakeAudioInputDeviceActivator()
        let routeStabilizer = FakeBluetoothInputRouteStabilizer { _, _ in true }
        let service = AudioRecordingService(
            inputActivationGuard: inputActivationGuard,
            bluetoothInputRouteStabilizer: routeStabilizer,
            recoveryAudioStore: DictationRecoveryAudioStore(directory: recoveryDirectory)
        )
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = false
        service.selectedDeviceID = AudioDeviceID(938)
        service.selectedInputDeviceUsesBluetoothTransport = true
        service.startRecordingOverride = {
            enteredStart.fulfill()
            releaseStart.wait()
        }

        let startTask = Task {
            try await service.startRecordingAsync()
        }

        await fulfillment(of: [enteredStart], timeout: 1)
        service.cancelPendingRecordingStart()
        releaseStart.signal()

        do {
            try await startTask.value
            XCTFail("Expected Bluetooth preparation to be cancelled")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertFalse(service.isRecording)
        XCTAssertTrue(service.getCurrentBuffer().isEmpty)
        XCTAssertTrue(service.recoveryRecordingURLs.isEmpty)
        XCTAssertEqual(inputActivationGuard.restoreCalls, ["recording-start-override-failed"])
    }

    func testAsyncRecordingStartCancelReadyRaceLeavesAConsistentState() async throws {
        let raceQueue = DispatchQueue(
            label: "com.typewhisper.tests.audio-start-race",
            attributes: .concurrent
        )

        for iteration in 0..<12 {
            let recoveryDirectory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(recoveryDirectory) }
            let enteredStart = expectation(description: "race start entered \(iteration)")
            let releaseStart = DispatchSemaphore(value: 0)
            let service = AudioRecordingService(
                inputActivationGuard: FakeAudioInputDeviceActivator(),
                bluetoothInputRouteStabilizer: FakeBluetoothInputRouteStabilizer { _, _ in true },
                recoveryAudioStore: DictationRecoveryAudioStore(directory: recoveryDirectory)
            )
            service.hasMicrophonePermissionOverride = true
            service.hasExplicitDeviceSelection = false
            service.selectedDeviceID = AudioDeviceID(938)
            service.selectedInputDeviceUsesBluetoothTransport = true
            service.startRecordingOverride = {
                enteredStart.fulfill()
                releaseStart.wait()
            }
            service.stopRecordingOverride = { _ in [] }

            let startTask = Task {
                try await service.startRecordingAsync()
            }
            await fulfillment(of: [enteredStart], timeout: 1)

            let raceFinished = expectation(description: "cancel/ready race finished \(iteration)")
            raceFinished.expectedFulfillmentCount = 2
            raceQueue.async {
                service.cancelPendingRecordingStart()
                raceFinished.fulfill()
            }
            raceQueue.async {
                releaseStart.signal()
                raceFinished.fulfill()
            }
            await fulfillment(of: [raceFinished], timeout: 1)

            do {
                try await startTask.value
                XCTAssertTrue(service.isRecording)
                _ = await service.stopRecording(policy: .immediate)
                service.discardActiveRecoveryRecording()
            } catch is CancellationError {
                XCTAssertFalse(service.isRecording)
            } catch {
                XCTFail("Expected a committed start or CancellationError, got \(error)")
            }

            XCTAssertFalse(service.isRecording)
            XCTAssertTrue(service.recoveryRecordingURLs.isEmpty)
        }
    }

    func testBluetoothInputReadinessRunsForSystemDefaultWithoutExplicitSelection() {
        let readinessChecker = FakeAudioInputReadinessChecker()
        let service = AudioRecordingService(inputReadinessChecker: readinessChecker)
        service.hasExplicitDeviceSelection = false
        service.selectedInputDeviceUsesBluetoothTransport = true
        let generation = service.testingBeginBluetoothInputGeneration()

        XCTAssertNoThrow(try service.testingWaitForInitialInputReadinessIfNeeded(generation: generation))
        XCTAssertEqual(readinessChecker.waitCalls, [.init(label: "test")])
    }

    func testBluetoothInputReadinessProbeIsSkippedForNonBluetoothInput() {
        let readinessChecker = FakeAudioInputReadinessChecker()
        let service = AudioRecordingService(inputReadinessChecker: readinessChecker)
        service.hasExplicitDeviceSelection = true
        service.selectedInputDeviceUsesBluetoothTransport = false

        XCTAssertNoThrow(try service.testingWaitForInitialInputReadinessIfNeeded(generation: 1))
        XCTAssertTrue(readinessChecker.waitCalls.isEmpty)
    }

    /// #1606: a Bluetooth stream of exact zeros can be dead, so the start rebuilds the engine
    /// instead of recording a minute of silence.
    func testBluetoothSilentStreamRebuildsEngineInsteadOfStartingRecording() {
        let readinessChecker = FakeAudioInputReadinessChecker()
        readinessChecker.readiness = .silentStream
        let service = AudioRecordingService(inputReadinessChecker: readinessChecker)
        service.selectedInputDeviceUsesBluetoothTransport = true
        let generation = service.testingBeginBluetoothInputGeneration()

        XCTAssertThrowsError(try service.testingWaitForInitialInputReadinessIfNeeded(
            generation: generation,
            silentStreamHandling: .rebuild
        )) { error in
            XCTAssertTrue(error is AudioRecordingService.BluetoothSilentStreamError, "Got \(error)")
        }
        XCTAssertEqual(readinessChecker.waitCalls, [.init(label: "test", silentFallback: nil)])
    }

    func testBluetoothSignalStartsRecordingWithoutRebuild() {
        let readinessChecker = FakeAudioInputReadinessChecker()
        readinessChecker.readiness = .signal
        let service = AudioRecordingService(inputReadinessChecker: readinessChecker)
        service.selectedInputDeviceUsesBluetoothTransport = true
        let generation = service.testingBeginBluetoothInputGeneration()

        XCTAssertNoThrow(try service.testingWaitForInitialInputReadinessIfNeeded(
            generation: generation,
            silentStreamHandling: .rebuild
        ))
    }

    /// A muted headset stays silent after the rebuild. The recording still starts, after a
    /// shorter wait, so unmuting during the dictation works.
    func testBluetoothSilentStreamAfterRebuildStartsRecordingAfterShorterWait() {
        let readinessChecker = FakeAudioInputReadinessChecker()
        readinessChecker.readiness = .silentStream
        let service = AudioRecordingService(inputReadinessChecker: readinessChecker)
        service.selectedInputDeviceUsesBluetoothTransport = true
        let generation = service.testingBeginBluetoothInputGeneration()

        XCTAssertNoThrow(try service.testingWaitForInitialInputReadinessIfNeeded(
            generation: generation,
            silentStreamHandling: .acceptAfterRebuild
        ))
        XCTAssertEqual(readinessChecker.waitCalls, [
            .init(label: "test", silentFallback: AudioRecordingService.bluetoothSilentStreamFallbackAfterRebuild)
        ])
        XCTAssertLessThan(AudioRecordingService.bluetoothSilentStreamFallbackAfterRebuild, 3)
    }

    func testBluetoothPreparationKeepsSilentStreamForTheClaimToCheck() {
        let readinessChecker = FakeAudioInputReadinessChecker()
        readinessChecker.readiness = .silentStream
        let service = AudioRecordingService(inputReadinessChecker: readinessChecker)
        service.selectedInputDeviceUsesBluetoothTransport = true
        let generation = service.testingBeginBluetoothInputGeneration()

        XCTAssertNoThrow(try service.testingWaitForInitialInputReadinessIfNeeded(generation: generation))
        XCTAssertEqual(readinessChecker.waitCalls, [.init(label: "test", silentFallback: nil)])
    }

    /// The silent stream used most of the five-second deadline, which would leave the rebuilt
    /// stream too little time to deliver audio or prove it is silent too.
    func testSilentStreamRebuildGetsItsOwnReadinessBudget() {
        let budget = AudioRecordingService.bluetoothSilentStreamRebuildBudget

        XCTAssertEqual(
            AudioRecordingService.readinessDeadlineForSilentStreamRebuild(5, now: 4.2),
            4.2 + budget,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            AudioRecordingService.readinessDeadlineForSilentStreamRebuild(30, now: 4.2),
            30,
            accuracy: 0.0001
        )
        XCTAssertGreaterThan(
            budget,
            AudioRecordingService.bluetoothSilentStreamFallbackAfterRebuild + 1
        )
    }

    func testInputActivatorActivateIfNeededPinsBluetoothInput() {
        let inputActivationGuard = FakeAudioInputDeviceActivator()

        XCTAssertTrue(inputActivationGuard.activateIfNeeded(
            deviceID: AudioDeviceID(720),
            usesBluetoothTransport: true,
            reason: "recording-start"
        ))

        XCTAssertEqual(inputActivationGuard.activateCalls, [
            .init(deviceID: AudioDeviceID(720), reason: "recording-start")
        ])
    }

    func testInputActivatorActivateIfNeededSkipsNonBluetoothInput() {
        let inputActivationGuard = FakeAudioInputDeviceActivator()

        XCTAssertTrue(inputActivationGuard.activateIfNeeded(
            deviceID: AudioDeviceID(721),
            usesBluetoothTransport: false,
            reason: "recording-start"
        ))

        XCTAssertTrue(inputActivationGuard.activateCalls.isEmpty)
    }

    func testInputActivatorActivateIfNeededFailsWhenBluetoothDeviceIsMissing() {
        let inputActivationGuard = FakeAudioInputDeviceActivator()

        XCTAssertFalse(inputActivationGuard.activateIfNeeded(
            deviceID: nil,
            usesBluetoothTransport: true,
            reason: "recording-start"
        ))

        XCTAssertTrue(inputActivationGuard.activateCalls.isEmpty)
    }

    func testStartRecordingUsesInputOnlyCaptureForExplicitUSBInput() async throws {
        let usbDeviceID = AudioDeviceID(730)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioRecordingService(inputCaptureFactory: inputCaptureFactory)
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = usbDeviceID
        service.selectedInputDeviceUsesBluetoothTransport = false
        service.inputAvailabilityOverride = { selectedDeviceID in
            XCTAssertEqual(selectedDeviceID, usbDeviceID)
            return true
        }

        try service.startRecording()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: usbDeviceID, label: "recording", bufferSize: 256)
        ])

        let samples = await service.stopRecording(policy: .immediate)

        XCTAssertTrue(samples.isEmpty)
        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.stopCalls, 1)
    }

    func testStoppedInputOnlySessionDoesNotAppendLateSlicesButActiveOneDoes() async throws {
        let usbDeviceID = AudioDeviceID(731)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioRecordingService(inputCaptureFactory: inputCaptureFactory)
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = usbDeviceID
        service.selectedInputDeviceUsesBluetoothTransport = false
        service.inputAvailabilityOverride = { $0 == usbDeviceID }

        func makeSlice() throws -> AVAudioPCMBuffer {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inputCaptureFactory.inputFormat, frameCapacity: 960))
            buffer.frameLength = 960
            for channel in 0..<Int(inputCaptureFactory.inputFormat.channelCount) {
                let data = try XCTUnwrap(buffer.floatChannelData?[channel])
                for frame in 0..<960 { data[frame] = 0.5 }
            }
            return buffer
        }

        try service.startRecording()
        let deliver = try XCTUnwrap(inputCaptureFactory.bufferHandlers.first)
        deliver(try makeSlice())
        let didAppend = await waitUntil(timeout: 1) { !service.getCurrentBuffer().isEmpty }
        XCTAssertTrue(didAppend, "an active recording keeps receiving its samples")

        _ = await service.stopRecording(policy: .immediate)
        XCTAssertTrue(service.getCurrentBuffer().isEmpty)

        // A callback that was in flight during teardown arrives after the stop.
        deliver(try makeSlice())
        deliver(try makeSlice())
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(service.getCurrentBuffer().isEmpty, "late samples of a stopped stream must be dropped")
    }

    func testWorkingInputOnlyRecordingLiftsAGivenUpPrerollRearmPolicy() async throws {
        let usbDeviceID = AudioDeviceID(732)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioRecordingService(inputCaptureFactory: inputCaptureFactory)
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = usbDeviceID
        service.selectedInputDeviceUsesBluetoothTransport = false
        service.inputAvailabilityOverride = { $0 == usbDeviceID }

        service.testingGiveUpPrerollRearm()
        XCTAssertTrue(service.testingPrerollRearmHasGivenUp)

        // A recording that never delivered audio proves nothing.
        try service.startRecording()
        _ = await service.stopRecording(policy: .immediate)
        XCTAssertTrue(service.testingPrerollRearmHasGivenUp)

        try service.startRecording()
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inputCaptureFactory.inputFormat, frameCapacity: 960))
        buffer.frameLength = 960
        for channel in 0..<Int(inputCaptureFactory.inputFormat.channelCount) {
            let data = try XCTUnwrap(buffer.floatChannelData?[channel])
            for frame in 0..<960 { data[frame] = 0.5 }
        }
        let deliver = try XCTUnwrap(inputCaptureFactory.bufferHandlers.last)
        deliver(buffer)
        let didAppend = await waitUntil(timeout: 1) { !service.getCurrentBuffer().isEmpty }
        XCTAssertTrue(didAppend)
        _ = await service.stopRecording(policy: .immediate)

        XCTAssertFalse(service.testingPrerollRearmHasGivenUp)
    }

    func testPreparedUSBInputStartsExistingHALSessionWithoutColdCaptureSetup() async throws {
        let usbDeviceID = AudioDeviceID(733)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let prepared = expectation(description: "USB input prepared")
        inputCaptureFactory.prepareHook = { prepared.fulfill() }
        let service = AudioRecordingService(
            inputCaptureFactory: inputCaptureFactory,
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { $0 == usbDeviceID }

        service.configureInputSelection(
            deviceID: usbDeviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )
        service.prepareRecordingInputIfEligible()
        await fulfillment(of: [prepared], timeout: 1.0)
        inputCaptureFactory.prepareHook = nil
        let didStorePreparedInput = await waitUntil(timeout: 1.0) {
            service.testingHasPreparedInputOnlyCapture(deviceID: usbDeviceID)
        }
        XCTAssertTrue(didStorePreparedInput)

        let preparedSession = try XCTUnwrap(inputCaptureFactory.createdSessions.first)
        XCTAssertEqual(preparedSession.startCalls, 0)
        XCTAssertTrue(inputCaptureFactory.startCalls.isEmpty)

        try service.startRecording()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(preparedSession.startCalls, 1)
        XCTAssertTrue(inputCaptureFactory.startCalls.isEmpty)

        _ = await service.stopRecording(policy: .immediate)
        XCTAssertEqual(preparedSession.stopCalls, 1)
    }

    func testStalePreparedUSBInputFallsBackToFreshColdCapture() async throws {
        let usbDeviceID = AudioDeviceID(734)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        inputCaptureFactory.preparedSessionStartError = CoreAudioHALInputOperationError(
            operation: "test prepared USB start",
            status: -50
        )
        let prepared = expectation(description: "USB input prepared")
        inputCaptureFactory.prepareHook = { prepared.fulfill() }
        let service = AudioRecordingService(
            inputCaptureFactory: inputCaptureFactory,
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [usbDeviceID: kAudioDeviceTransportTypeUSB]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { $0 == usbDeviceID }

        service.configureInputSelection(
            deviceID: usbDeviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )
        service.prepareRecordingInputIfEligible()
        await fulfillment(of: [prepared], timeout: 1.0)
        inputCaptureFactory.prepareHook = nil
        let didStorePreparedInput = await waitUntil(timeout: 1.0) {
            service.testingHasPreparedInputOnlyCapture(deviceID: usbDeviceID)
        }
        XCTAssertTrue(didStorePreparedInput)

        try service.startRecording()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.startCalls, 1)
        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.stopCalls, 1)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: usbDeviceID, label: "recording-cold-fallback", bufferSize: 256)
        ])

        _ = await service.stopRecording(policy: .immediate)
        XCTAssertEqual(inputCaptureFactory.createdSessions.last?.stopCalls, 1)
    }

    func testPreparedInputWhoseFormatChangedFallsBackToFreshColdCapture() async throws {
        turnOffMicrophonePrerollForThisTest()
        let deviceID = AudioDeviceID(735)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioRecordingService(
            inputCaptureFactory: inputCaptureFactory,
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [deviceID: kAudioDeviceTransportTypeVirtual]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { $0 == deviceID }
        service.configureInputSelection(
            deviceID: deviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )
        service.prepareRecordingInputIfEligible()
        let didStorePreparedInput = await waitUntil(timeout: 1.0) {
            service.testingHasPreparedInputOnlyCapture(deviceID: deviceID)
        }
        XCTAssertTrue(didStorePreparedInput)

        inputCaptureFactory.changedInputFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)
        try service.startRecording()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.startCalls, 0)
        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.stopCalls, 1)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: deviceID, label: "recording-cold-fallback", bufferSize: 256)
        ])
        _ = await service.stopRecording(policy: .immediate)
    }

    /// The main thread draws the indicator while the recording starts.
    func testRecordingStartReachesTheMicrophoneWhileTheMainThreadIsBusy() async throws {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        let reachedMicrophone = DispatchSemaphore(value: 0)
        service.startRecordingOverride = { reachedMicrophone.signal() }

        let start = await MainActor.run { () -> Task<Void, Error> in
            let start = service.beginRecordingStart(requestUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
            XCTAssertEqual(reachedMicrophone.wait(timeout: .now() + 5), .success)
            return start
        }

        try await start.value
        XCTAssertTrue(service.isRecording)
    }

    func testRecordingRetriesSelectedInputUnderItsNewIDAfterCoreAudioRestart() async throws {
        // coreaudiod restarted after the selection was configured: the Wave XLR is 137 now,
        // and its old ID 401 can no longer be set on the HAL unit (#2094).
        let staleDeviceID = AudioDeviceID(401)
        let currentDeviceID = AudioDeviceID(137)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        inputCaptureFactory.deviceErrors = [
            staleDeviceID: CoreAudioHALInputOperationError(operation: "test set current device", status: -10851)
        ]
        let service = AudioRecordingService(inputCaptureFactory: inputCaptureFactory)
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { _ in true }
        service.selectedInputDeviceIDResolver = { $0 == "wave-xlr" ? currentDeviceID : nil }
        service.configureInputSelection(
            deviceID: staleDeviceID,
            deviceUID: "wave-xlr",
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )

        try service.startRecording()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(service.selectedDeviceID, currentDeviceID)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: staleDeviceID, label: "recording", bufferSize: 256),
            .init(deviceID: currentDeviceID, label: "recording-refreshed-device", bufferSize: 256)
        ])
        _ = await service.stopRecording(policy: .immediate)
    }

    func testUSBPreparationAdoptsSelectedInputsNewIDAfterCoreAudioRestart() async throws {
        let staleDeviceID = AudioDeviceID(402)
        let currentDeviceID = AudioDeviceID(138)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        inputCaptureFactory.deviceErrors = [
            staleDeviceID: CoreAudioHALInputOperationError(operation: "test set current device", status: -10851)
        ]
        let service = AudioRecordingService(
            inputCaptureFactory: inputCaptureFactory,
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [
                    staleDeviceID: kAudioDeviceTransportTypeUSB,
                    currentDeviceID: kAudioDeviceTransportTypeUSB
                ]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { _ in true }
        service.selectedInputDeviceIDResolver = { $0 == "wave-xlr" ? currentDeviceID : nil }
        service.configureInputSelection(
            deviceID: staleDeviceID,
            deviceUID: "wave-xlr",
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )

        service.prepareRecordingInputIfEligible()
        let didPrepareCurrentDevice = await waitUntil(timeout: 1.0) {
            service.testingHasPreparedInputOnlyCapture(deviceID: currentDeviceID)
        }

        XCTAssertTrue(didPrepareCurrentDevice)
        XCTAssertEqual(inputCaptureFactory.prepareCalls.map(\.deviceID), [staleDeviceID, currentDeviceID])

        try service.startRecording()
        XCTAssertTrue(service.isRecording)
        XCTAssertTrue(inputCaptureFactory.startCalls.isEmpty, "the prepared session under the new ID is used")
        _ = await service.stopRecording(policy: .immediate)
    }

    func testStartRecordingUsesInputOnlyCaptureForExplicitVirtualInput() async throws {
        let virtualDeviceID = AudioDeviceID(731)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        let service = AudioRecordingService(inputCaptureFactory: inputCaptureFactory)
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = virtualDeviceID
        service.selectedInputDeviceUsesBluetoothTransport = false
        service.inputAvailabilityOverride = { selectedDeviceID in
            XCTAssertEqual(selectedDeviceID, virtualDeviceID)
            return true
        }

        try service.startRecording()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: virtualDeviceID, label: "recording", bufferSize: 256)
        ])

        let samples = await service.stopRecording(policy: .immediate)

        XCTAssertTrue(samples.isEmpty)
        XCTAssertEqual(inputCaptureFactory.createdSessions.first?.stopCalls, 1)
    }

    func testStartRecordingVirtualInputFailureSurfacesAsIncompatibleDevice() {
        let virtualDeviceID = AudioDeviceID(732)
        let inputCaptureFactory = FakeAudioInputCaptureFactory()
        inputCaptureFactory.startError = SelectedInputDeviceError.incompatible(.engineStartFailed)
        let service = AudioRecordingService(inputCaptureFactory: inputCaptureFactory)
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = virtualDeviceID
        service.selectedInputDeviceUsesBluetoothTransport = false
        service.inputAvailabilityOverride = { selectedDeviceID in
            XCTAssertEqual(selectedDeviceID, virtualDeviceID)
            return true
        }

        XCTAssertThrowsError(try service.startRecording()) { error in
            guard case AudioRecordingService.AudioRecordingError.selectedInputDeviceIncompatible(.engineStartFailed) = error else {
                return XCTFail("Expected selectedInputDeviceIncompatible(.engineStartFailed), got \(error)")
            }
        }

        XCTAssertFalse(service.isRecording)
        XCTAssertEqual(inputCaptureFactory.startCalls, [
            .init(deviceID: virtualDeviceID, label: "recording", bufferSize: 256)
        ])
    }

    func testDefaultInputRecordingSkipsAvailabilityPreflightFastPath() throws {
        let service = AudioRecordingService()
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = false
        service.inputAvailabilityOverride = { _ in
            XCTFail("default-input fast path should rely on engine startup instead of input availability preflight")
            return true
        }
        service.startRecordingOverride = {}

        XCTAssertNoThrow(try service.startRecording())
    }

    func testRecoveryEngineSwap_replacesStoredEngineInstance() {
        let service = AudioRecordingService()
        let originalEngine = AVAudioEngine()

        service.testingSetAudioEngine(originalEngine)
        let replacementEngine = service.testingReplaceAudioEngineForRecoveryIfNeeded(originalEngine)

        XCTAssertNotNil(replacementEngine)
        XCTAssertTrue(service.testingCurrentAudioEngine() === replacementEngine)
        XCTAssertFalse(service.testingCurrentAudioEngine() === originalEngine)
    }

    func testTapPreconditions_throwRetryableMismatchWhenFormatChangesImmediately() throws {
        let service = AudioRecordingService()
        let expected = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let current = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false))

        XCTAssertThrowsError(try service.testingValidateTapInstallationPreconditions(expected: expected, current: current)) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, AudioEngineRecoveryErrorDomains.transientFormatMismatch)
            XCTAssertTrue(AudioEngineRecoveryPolicy.isRetryable(error: nsError))
        }
    }

    func testStartupConfigurationChangeGuard_ignoresOnlyFirstMatchingChangeForSameEngine() throws {
        let service = AudioRecordingService()
        let engine = AVAudioEngine()
        let matchingFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))

        service.testingArmStartupConfigurationChangeGuard(for: engine, expectedTapFormat: matchingFormat)

        XCTAssertTrue(service.testingConsumeStartupConfigurationChangeGuardIfMatching(for: engine, liveFormat: matchingFormat))
        XCTAssertFalse(service.testingConsumeStartupConfigurationChangeGuardIfMatching(for: engine, liveFormat: matchingFormat))
    }

    func testStartupConfigurationChangeGuard_doesNotIgnoreMatchingFormatOnDifferentEngine() throws {
        let service = AudioRecordingService()
        let expectedEngine = AVAudioEngine()
        let otherEngine = AVAudioEngine()
        let matchingFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))

        service.testingArmStartupConfigurationChangeGuard(for: expectedEngine, expectedTapFormat: matchingFormat)

        XCTAssertFalse(service.testingConsumeStartupConfigurationChangeGuardIfMatching(for: otherEngine, liveFormat: matchingFormat))
        XCTAssertTrue(service.testingConsumeStartupConfigurationChangeGuardIfMatching(for: expectedEngine, liveFormat: matchingFormat))
    }

    func testStartupConfigurationChangeGuard_doesNotIgnoreMatchingFormatWithoutPendingState() throws {
        let service = AudioRecordingService()
        let engine = AVAudioEngine()
        let matchingFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))

        XCTAssertFalse(service.testingConsumeStartupConfigurationChangeGuardIfMatching(for: engine, liveFormat: matchingFormat))
    }

    func testStartupConfigurationChangeGuard_mismatchDoesNotIgnoreAndConsumesSingleUseState() throws {
        let service = AudioRecordingService()
        let engine = AVAudioEngine()
        let expectedFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let mismatchedFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))

        service.testingArmStartupConfigurationChangeGuard(for: engine, expectedTapFormat: expectedFormat)

        XCTAssertFalse(service.testingConsumeStartupConfigurationChangeGuardIfMatching(for: engine, liveFormat: mismatchedFormat))
        XCTAssertFalse(service.testingConsumeStartupConfigurationChangeGuardIfMatching(for: engine, liveFormat: expectedFormat))
    }
}

/// Inputs that were set up ahead of a dictation but do not start, as with the microphone of a
/// Studio Display (#2378). The failures are simulated; no test opens a real input.
final class PreparedInputStartFallbackTests: XCTestCase {
    private static let deviceID = AudioDeviceID(900)

    /// Polls, because waiting on a semaphore here would count as a priority inversion.
    private final class Gate: @unchecked Sendable {
        private let isOpen = OSAllocatedUnfairLock(initialState: false)
        var isOpened: Bool { isOpen.withLock { $0 } }
        func open() { isOpen.withLock { $0 = true } }
        func wait() { while !isOpen.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.005) } }
    }

    /// Stands in for `AVAudioEngine.start()`. The engines start in the order of `outcomes`.
    private final class EngineStarts: @unchecked Sendable {
        enum Outcome {
            case success
            case failure(OSStatus)
            /// Blocks until `release()`, like a CoreAudio call that does not return.
            case hang
        }

        private let lock = NSLock()
        private var outcomes: [Outcome]
        private var _started: [ObjectIdentifier] = []
        private var _tornDown: [ObjectIdentifier] = []
        private let gate = Gate()
        var onStart: ((Int) -> Void)?

        init(_ outcomes: [Outcome]) { self.outcomes = outcomes }

        var started: [ObjectIdentifier] { lock.withLock { _started } }
        var tornDown: [ObjectIdentifier] { lock.withLock { _tornDown } }

        func start(_ engine: AVAudioEngine) throws {
            let (outcome, number) = lock.withLock { () -> (Outcome, Int) in
                _started.append(ObjectIdentifier(engine))
                return (outcomes.isEmpty ? .success : outcomes.removeFirst(), _started.count)
            }
            onStart?(number)
            switch outcome {
            case .success: return
            case .failure(let status): throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            case .hang: gate.wait()
            }
        }

        func tearDown(_ engine: AVAudioEngine) { lock.withLock { _tornDown.append(ObjectIdentifier(engine)) } }

        func release() { gate.open() }
    }

    private let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: deviceID)

    private func makeService(
        _ starts: EngineStarts,
        timeouts: AudioInputStartTimeouts = .init(prepared: 0.5, cold: 1, teardown: 0.2, cancellationGrace: 0.05)
    ) -> AudioRecordingService {
        turnOffMicrophonePrerollForThisTest()
        addTeardownBlock { starts.release() }
        let service = AudioRecordingService(
            defaultInputController: controller,
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [Self.deviceID: kAudioDeviceTransportTypeUSB]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.startTimeouts = timeouts
        service.engineStartOverride = { try starts.start($0) }
        service.engineTeardownOverride = { starts.tearDown($0) }
        return service
    }

    private func prepare(_ service: AudioRecordingService) async -> Bool {
        service.prepareRecordingInputIfEligible()
        await service.testingWaitForScheduledRecordingInputPreparation()
        return service.testingHasPreparedDefaultInput()
    }

    private func assertInputIsNotPreparedAgain(_ service: AudioRecordingService, line: UInt = #line) async {
        _ = await service.stopRecording(policy: .immediate)
        let isPrepared = await prepare(service)
        XCTAssertFalse(isPrepared, line: line)
    }

    func testWorkingPreparedInputStaysPrepared() async throws {
        let starts = EngineStarts([.success])
        let service = makeService(starts)
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)

        try await service.startRecordingAsync()
        service.testingProcessConvertedSamples([0.1, 0.2])
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(starts.started.count, 1)
        _ = await service.stopRecording(policy: .immediate)
        let isPreparedAgain = await prepare(service)
        XCTAssertTrue(isPreparedAgain)
    }

    func testPreparedInputThatFailsToStartFallsBackToAColdStart() async throws {
        let starts = EngineStarts([.failure(0x3C), .success])
        let service = makeService(starts)
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)

        try await service.startRecordingAsync()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(starts.started.count, 2)
        XCTAssertEqual(starts.tornDown, [starts.started[0]])
        await assertInputIsNotPreparedAgain(service)
    }

    func testPreparedInputWhoseStartHangsFallsBackToAColdStart() async throws {
        let starts = EngineStarts([.hang, .success])
        let service = makeService(starts)
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)

        try await service.startRecordingAsync()

        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(starts.started.count, 2)
        XCTAssertEqual(starts.tornDown, [], "the hanging start still owns its engine")
        starts.release()
        let isTornDown = await waitUntil(timeout: 5) { starts.tornDown == [starts.started[0]] }
        XCTAssertTrue(isTornDown)
        XCTAssertTrue(service.isRecording)
        await assertInputIsNotPreparedAgain(service)
    }

    func testPreparedInputWithoutAudioFallsBackToAColdStart() async throws {
        let starts = EngineStarts([.success, .success])
        let service = makeService(starts)
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)

        try await service.startRecordingAsync()
        let didRestart = await waitUntil(timeout: 5) { starts.started.count == 2 }
        XCTAssertTrue(didRestart)
        service.testingProcessConvertedSamples([0.1, 0.2])
        try await Task.sleep(for: .milliseconds(1200))

        XCTAssertTrue(service.isRecording)
        XCTAssertNil(service.recoveryError)
        XCTAssertEqual(service.getCurrentBuffer(), [0.1, 0.2])
        await assertInputIsNotPreparedAgain(service)
    }

    func testRecordingEndsWithAnErrorWhenTheColdStartDeliversNoAudioEither() async throws {
        let starts = EngineStarts([.success, .success])
        let service = makeService(starts)
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)

        try await service.startRecordingAsync()
        let didFail = await waitUntil(timeout: 5) { service.recoveryError != nil }

        XCTAssertTrue(didFail)
        guard case .noAudioData = service.recoveryError else {
            return XCTFail("Expected noAudioData, got \(String(describing: service.recoveryError))")
        }
        XCTAssertFalse(service.isRecording)
        XCTAssertEqual(starts.started.count, 2)
        XCTAssertEqual(Set(starts.tornDown), Set(starts.started))
    }

    func testStartEndsWithAnErrorWhenTheColdStartHangsTooAndTheNextOneWorks() async throws {
        let starts = EngineStarts([.hang, .hang, .success])
        let service = makeService(starts)
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)

        do {
            try await service.startRecordingAsync()
            XCTFail("Expected an error")
        } catch AudioRecordingService.AudioRecordingError.engineStartFailed {}
        XCTAssertFalse(service.isRecording)

        // The hanging calls never returned.
        try await service.startRecordingAsync()
        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(starts.started.count, 3)
        _ = await service.stopRecording(policy: .immediate)
    }

    func testCancelledStartDoesNotWaitForAHangingInput() async throws {
        let starts = EngineStarts([.hang, .success])
        let service = makeService(starts, timeouts: .init(prepared: 30, cold: 30, cancellationGrace: 0.05))
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)
        let start = service.beginRecordingStart(requestUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds)
        let isHanging = await waitUntil(timeout: 5) { starts.started.count == 1 }
        XCTAssertTrue(isHanging)

        service.cancelPendingRecordingStart()
        do {
            try await start.value
            XCTFail("Expected a cancellation")
        } catch is CancellationError {}

        try await service.startRecordingAsync()
        XCTAssertTrue(service.isRecording)
        _ = await service.stopRecording(policy: .immediate)
    }

    func testInputUnpluggedDuringAHangingStartEndsWithAnError() async throws {
        let starts = EngineStarts([
            .hang, .failure(kAudioHardwareBadDeviceError), .failure(kAudioHardwareBadDeviceError),
            .failure(kAudioHardwareBadDeviceError), .failure(kAudioHardwareBadDeviceError),
        ])
        let service = makeService(starts)
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)
        starts.onStart = { [controller] number in
            if number == 1 { _ = controller.setDefaultInputDeviceID(AudioDeviceID(0)) }
        }

        do {
            try await service.startRecordingAsync()
            XCTFail("Expected an error")
        } catch AudioRecordingService.AudioRecordingError.engineStartFailed {}
        XCTAssertFalse(service.isRecording)
    }

    func testStopDuringTheColdRestartDoesNotLeaveAnEngineRunning() async throws {
        let starts = EngineStarts([.success, .hang])
        let service = makeService(starts, timeouts: .init(prepared: 0.5, cold: 30, teardown: 0.2, cancellationGrace: 0.05))
        let isPrepared = await prepare(service)
        XCTAssertTrue(isPrepared)
        try await service.startRecordingAsync()
        let isRestarting = await waitUntil(timeout: 5) { starts.started.count == 2 }
        XCTAssertTrue(isRestarting)

        _ = await service.stopRecording(policy: .immediate)

        XCTAssertFalse(service.isRecording)
        XCTAssertNil(service.recoveryError)
        starts.release()
        let areTornDown = await waitUntil(timeout: 5) { Set(starts.tornDown) == Set(starts.started) }
        XCTAssertTrue(areTornDown)
    }

    func testStoppedRecordingWithoutAudioCountsAgainstItsPreparedInputOnlyIfNoneArrivesInTheGrace() async throws {
        for audioArrives in [true, false] {
            let service = makeService(EngineStarts([.success]), timeouts: .init(prepared: 30, cold: 30))
            let isPrepared = await prepare(service)
            XCTAssertTrue(isPrepared)
            try await service.startRecordingAsync()
            try await Task.sleep(for: .milliseconds(1100))

            async let stopped = service.stopRecording(
                policy: .finalizeShortSpeech(maxExtraCapture: audioArrives ? 10 : 0.06)
            )
            if audioArrives {
                try await Task.sleep(for: .milliseconds(200))
                service.testingProcessConvertedSamples(Array(repeating: 0.1, count: 1_600))
            }
            let samples = await stopped

            XCTAssertEqual(samples.isEmpty, !audioArrives)
            let isPreparedAgain = await prepare(service)
            XCTAssertEqual(isPreparedAgain, audioArrives)
        }
    }

    /// The UID is gone while the device is unplugged, and it is the same once it is back.
    func testInputUnpluggedWhileItFailsIsStillRecognizedAfterReconnecting() async throws {
        for hangs in [true, false] {
            controller.deviceUIDs = [Self.deviceID: "display"]
            let starts = EngineStarts([hangs ? .hang : .success, .success])
            let service = makeService(starts)
            let isPrepared = await prepare(service)
            XCTAssertTrue(isPrepared)
            controller.deviceUIDs = [:]

            try await service.startRecordingAsync()
            let didRestart = await waitUntil(timeout: 5) { starts.started.count == 2 }
            XCTAssertTrue(didRestart)
            service.testingProcessConvertedSamples([0.1])
            controller.deviceUIDs = [Self.deviceID: "display"]

            await assertInputIsNotPreparedAgain(service)
        }
    }

    private func makeServiceWithSelectedInput(
        _ factory: FakeAudioInputCaptureFactory,
        timeouts: AudioInputStartTimeouts = .init(prepared: 0.5, cold: 1, cancellationGrace: 0.05)
    ) async throws -> (service: AudioRecordingService, prepared: FakeAudioInputCaptureSession) {
        turnOffMicrophonePrerollForThisTest()
        let service = AudioRecordingService(
            inputCaptureFactory: factory,
            defaultInputController: controller,
            inputTransportResolver: FakeAudioDeviceTransportResolver(
                transports: [Self.deviceID: kAudioDeviceTransportTypeUSB]
            )
        )
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { _ in true }
        service.startTimeouts = timeouts
        service.configureInputSelection(
            deviceID: Self.deviceID,
            hasExplicitDeviceSelection: true,
            usesBluetoothTransport: false
        )
        service.prepareRecordingInputIfEligible()
        await service.testingWaitForScheduledRecordingInputPreparation()
        return (service, try XCTUnwrap(factory.createdSessions.first))
    }

    func testSelectedInputWhoseStartHangsOrStaysSilentFallsBackToAColdStart() async throws {
        for hangs in [true, false] {
            let factory = FakeAudioInputCaptureFactory()
            let (service, prepared) = try await makeServiceWithSelectedInput(factory)
            let gate = Gate()
            if hangs { prepared.startHook = { gate.wait() } }

            try await service.startRecordingAsync()
            // The cold session delivers through its own converter and stream.
            let didStartCold = await waitUntil(timeout: 5) { factory.createdSessions.count == 2 }
            XCTAssertTrue(didStartCold)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: factory.inputFormat, frameCapacity: 9_600))
            buffer.frameLength = 9_600
            for channel in 0..<Int(factory.inputFormat.channelCount) {
                buffer.floatChannelData?[channel].update(repeating: 0.25, count: 9_600)
            }
            let deliver = try XCTUnwrap(factory.bufferHandlers.last)
            let hasAudio = await waitUntil(timeout: 5) {
                deliver(buffer)
                return !service.getCurrentBuffer().isEmpty
            }
            XCTAssertTrue(hasAudio)
            XCTAssertTrue(service.isRecording)
            XCTAssertEqual(prepared.stopCalls, hangs ? 0 : 1)
            gate.open()
            let didStop = await waitUntil(timeout: 5) { prepared.stopCalls == 1 }
            XCTAssertTrue(didStop)

            _ = await service.stopRecording(policy: .immediate)
            XCTAssertEqual(factory.createdSessions.last?.stopCalls, 1)
            service.prepareRecordingInputIfEligible()
            await service.testingWaitForScheduledRecordingInputPreparation()
            XCTAssertFalse(service.testingHasPreparedInputOnlyCapture(deviceID: Self.deviceID))
        }
    }

    func testFailedColdRestartOfAStoppedRecordingLeavesTheNextOneAlone() async throws {
        let factory = FakeAudioInputCaptureFactory()
        // The long grace lets the restart fail by itself before it notices the stop.
        let (service, _) = try await makeServiceWithSelectedInput(
            factory,
            timeouts: .init(prepared: 0.5, cold: 30, cancellationGrace: 30)
        )
        let isBlocked = Gate()
        let gate = Gate()
        addTeardownBlock { gate.open() }
        factory.startCaptureHook = {
            isBlocked.open()
            gate.wait()
            throw CoreAudioHALInputOperationError(operation: "start", status: 0x3C)
        }
        try await service.startRecordingAsync()
        let isRestarting = await waitUntil(timeout: 5) { isBlocked.isOpened }
        XCTAssertTrue(isRestarting)
        _ = await service.stopRecording(policy: .immediate)
        factory.startCaptureHook = nil

        try await service.startRecordingAsync()
        service.testingProcessConvertedSamples([0.1, 0.2])
        gate.open()
        await service.testingWaitForRecovery()

        XCTAssertTrue(service.isRecording)
        XCTAssertNil(service.recoveryError)
        XCTAssertEqual(service.getCurrentBuffer(), [0.1, 0.2])
        _ = await service.stopRecording(policy: .immediate)
        XCTAssertEqual(factory.createdSessions.last?.stopCalls, 1)
    }
}

final class CoreAudioHALInputCaptureSessionTests: XCTestCase {
    func testInputOnlyCaptureCapsMultichannelHardwareToStereoClientFormat() {
        XCTAssertEqual(CoreAudioHALInputCaptureSession.testingInputOnlyCaptureChannelCount(for: 1), 1)
        XCTAssertEqual(CoreAudioHALInputCaptureSession.testingInputOnlyCaptureChannelCount(for: 2), 2)
        XCTAssertEqual(CoreAudioHALInputCaptureSession.testingInputOnlyCaptureChannelCount(for: 14), 2)
    }

    func testPreparedSessionInitializesHALWithoutStartingCaptureUntilClaimed() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(910),
            format: format,
            bufferSize: 256,
            label: "test-hal-prepared",
            operations: operations,
            startsImmediately: false,
            onBuffer: { _ in }
        )

        XCTAssertEqual(operations.initializeCalls, 1)
        XCTAssertEqual(operations.startCalls, 0)
        XCTAssertEqual(operations.invokeStoredCallback(), noErr)
        XCTAssertTrue(operations.renderCalls.isEmpty)

        try session.start()

        XCTAssertEqual(operations.startCalls, 1)
        let disposed = expectation(description: "prepared HAL session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()
        wait(for: [disposed], timeout: 1.0)
    }

    func testSessionDeliversAtTheFirstSliceIntervalUntilTheFirstSliceArrives() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        let firstSliceDelivered = expectation(description: "first slice delivered by the timer")
        let deliveryQueue = DispatchQueue(label: "test-hal-first-slice-delivery")
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(930),
            format: format,
            bufferSize: 128,
            label: "test-hal-first-slice",
            operations: operations,
            deliveryQueue: deliveryQueue,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .milliseconds(10)
        ) { buffer in
            delivered.record(buffer)
            if delivered.slices.count == 1 { firstSliceDelivered.fulfill() }
        }

        // Passes that find no slice keep the short interval.
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 64), noErr)
        wait(for: [firstSliceDelivered], timeout: 1.0)
        // The expectation is fulfilled inside the pass. Let the pass end, so it cannot also
        // pick up the next slice.
        deliveryQueue.sync {}

        // After the first slice the next pass is a delivery interval away.
        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 64), noErr)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(delivered.slices.count, 1)

        let disposed = expectation(description: "session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()
        XCTAssertEqual(delivered.slices.count, 2)
        wait(for: [disposed], timeout: 2.0)
    }

    func testSessionConfiguresInputOnlyHALUnitAndPullsInputFromRenderCallback() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 96_000,
            channels: 2,
            interleaved: false
        ))
        var receivedBuffers: [AVAudioPCMBuffer] = []

        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(900),
            format: format,
            bufferSize: 256,
            label: "test-hal",
            operations: operations
        ) { buffer in
            receivedBuffers.append(buffer)
        }

        XCTAssertEqual(operations.enableIOCalls, [
            .init(enabled: 0, scope: kAudioUnitScope_Output, element: 0),
            .init(enabled: 1, scope: kAudioUnitScope_Input, element: 1)
        ])
        XCTAssertEqual(operations.currentDeviceCalls, [AudioDeviceID(900)])
        XCTAssertEqual(operations.streamFormatCalls.first?.mSampleRate, 96_000)
        XCTAssertEqual(operations.streamFormatCalls.first?.mChannelsPerFrame, 2)
        XCTAssertEqual(operations.initializeCalls, 1)
        XCTAssertEqual(operations.startCalls, 1)
        XCTAssertNotNil(operations.inputCallback)

        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        let callback = try XCTUnwrap(operations.inputCallback)
        let callbackStatus = try XCTUnwrap(callback.inputProc)(
            try XCTUnwrap(callback.inputProcRefCon),
            &flags,
            &timestamp,
            1,
            64,
            nil
        )

        XCTAssertEqual(callbackStatus, noErr)
        XCTAssertEqual(operations.renderCalls, [
            .init(busNumber: 1, frameCount: 64)
        ])
        session.testingDeliverPendingBuffers()
        XCTAssertEqual(receivedBuffers.count, 1)
        XCTAssertEqual(receivedBuffers.first?.format.sampleRate, 96_000)
        XCTAssertEqual(receivedBuffers.first?.format.channelCount, 2)

        let disposed = expectation(description: "HAL session finalizes after quiescence")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()
        CoreAudioHALInputCaptureSession.testingWaitForQueuedUnitStops()

        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testStopClosesCallbackGateBeforeHALStopAndDropsLateCallback() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        var receivedBufferCount = 0
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(903),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations
        ) { _ in
            receivedBufferCount += 1
        }

        var lateCallbackStatus: OSStatus?
        operations.stopHook = {
            lateCallbackStatus = operations.invokeStoredCallback()
        }
        let disposed = expectation(description: "late-callback session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        session.stop()
        CoreAudioHALInputCaptureSession.testingWaitForQueuedUnitStops()

        XCTAssertEqual(try XCTUnwrap(lateCallbackStatus), noErr)
        XCTAssertEqual(operations.invokeStoredCallback(), noErr)
        XCTAssertTrue(operations.renderCalls.isEmpty)
        XCTAssertEqual(receivedBufferCount, 0)
        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testStopDeliversCapturedSlicesWithoutWaitingForTheHALStop() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        let captured = [Float](repeating: 0.25, count: 64)
        operations.renderDataHook = { buffers, _ in
            fillRenderedChannels(buffers, with: [captured])
        }
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(917),
            format: format,
            bufferSize: 128,
            label: "test-hal-background-stop",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            delivered.record(buffer)
        }
        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 64), noErr)

        // The HAL stop blocks until the test releases it; stop() must not wait for it.
        let releaseHALStop = DispatchSemaphore(value: 0)
        let halStopFinished = OSAllocatedUnfairLock(initialState: false)
        let unitStopped = expectation(description: "HAL unit stopped")
        operations.stopHook = {
            _ = releaseHALStop.wait(timeout: .now() + 2.0)
            halStopFinished.withLock { $0 = true }
            unitStopped.fulfill()
        }
        let disposed = expectation(description: "background-stopped session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        session.stop()

        XCTAssertFalse(halStopFinished.withLock { $0 })
        XCTAssertEqual(delivered.slices, [[captured]])
        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 64), noErr)
        XCTAssertEqual(operations.renderCalls.count, 1)
        releaseHALStop.signal()
        wait(for: [unitStopped, disposed], timeout: 2.0)
        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(delivered.slices.count, 1)
    }

    func testCallbackContextSealWaitsForDrainAndRejectsFutureEntries() {
        let transitions = CoreAudioHALInputCaptureSession.testingCallbackContextSealTransitions()

        XCTAssertFalse(transitions.sealedWhileInFlight)
        XCTAssertTrue(transitions.sealedAfterDrain)
        XCTAssertFalse(transitions.enteredAfterSeal)
        XCTAssertTrue(transitions.payloadAfterSealWasNil)
    }

    func testStartFailureClosesOpenedCallbackGateBeforeHALStop() throws {
        let operations = FakeCoreAudioHALInputOperations()
        operations.startError = CoreAudioHALInputOperationError(
            operation: "test-hal start",
            status: -50
        )
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        var lateCallbackStatus: OSStatus?
        operations.stopHook = {
            lateCallbackStatus = operations.invokeStoredCallback()
        }
        let disposed = expectation(description: "start failure session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        XCTAssertThrowsError(try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(907),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )) { error in
            XCTAssertTrue(error is CoreAudioHALInputOperationError)
        }

        XCTAssertEqual(operations.startCalls, 1)
        XCTAssertEqual(try XCTUnwrap(lateCallbackStatus), noErr)
        XCTAssertEqual(operations.invokeStoredCallback(), noErr)
        XCTAssertTrue(operations.renderCalls.isEmpty)
        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testDeinitStopsAndFinalizesHALUnitWithoutExplicitStop() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let disposed = expectation(description: "deinitialized session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        var session: CoreAudioHALInputCaptureSession? = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(908),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )
        XCTAssertNotNil(session)

        session = nil

        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testStopIsIdempotentWhileHALFinalizationIsPending() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(904),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )
        let disposed = expectation(description: "idempotent session finalizes once")
        operations.disposeHook = { disposed.fulfill() }

        session.stop()
        session.stop()
        CoreAudioHALInputCaptureSession.testingWaitForQueuedUnitStops()

        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testSessionWaitsForAdmittedCallbackBeforeFinalizingHALUnit() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let renderStarted = expectation(description: "render callback started")
        let callbackFinished = expectation(description: "render callback finished")
        let disposed = expectation(description: "drained session finalizes")
        let releaseRender = DispatchSemaphore(value: 0)
        operations.renderHook = {
            renderStarted.fulfill()
            _ = releaseRender.wait(timeout: .now() + 2.0)
        }
        operations.disposeHook = { disposed.fulfill() }
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(905),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )

        DispatchQueue.global().async {
            _ = operations.invokeStoredCallback()
            callbackFinished.fulfill()
        }
        wait(for: [renderStarted], timeout: 1.0)

        session.stop()
        CoreAudioHALInputCaptureSession.testingWaitForQueuedUnitStops()
        XCTAssertEqual(operations.stopCalls, 1)

        Thread.sleep(
            forTimeInterval: CoreAudioHALInputCaptureSession.testingCallbackQuiescenceInterval + 0.05
        )
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)

        releaseRender.signal()
        wait(for: [callbackFinished, disposed], timeout: 2.0)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testStopWaitsForAdmittedCallbackAndDeliversItsSliceBeforeReturning() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        let renderStarted = expectation(description: "render callback started")
        let callbackFinished = expectation(description: "render callback finished")
        let disposed = expectation(description: "in-flight session finalizes")
        let releaseRender = DispatchSemaphore(value: 0)
        let tail = [Float](repeating: 0.5, count: 64)
        operations.renderHook = {
            renderStarted.fulfill()
            _ = releaseRender.wait(timeout: .now() + 2.0)
        }
        operations.renderDataHook = { buffers, _ in
            fillRenderedChannels(buffers, with: [tail])
        }
        operations.disposeHook = { disposed.fulfill() }
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(916),
            format: format,
            bufferSize: 128,
            label: "test-hal-in-flight",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            delivered.record(buffer)
        }
        // The callback publishes its slice only once stop() is already past the HAL stop.
        session.testingSetWillWaitForAdmittedCallbacksHook {
            releaseRender.signal()
        }

        DispatchQueue.global().async {
            _ = operations.invokeStoredCallback(frameCount: 64)
            callbackFinished.fulfill()
        }
        wait(for: [renderStarted], timeout: 1.0)

        session.stop()
        CoreAudioHALInputCaptureSession.testingWaitForQueuedUnitStops()

        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(delivered.slices, [[tail]])
        wait(for: [callbackFinished, disposed], timeout: 2.0)
        XCTAssertEqual(delivered.slices.count, 1)
    }

    func testCallbackRegistrationFailureClosesStoredCallbackBeforeHALStop() throws {
        let operations = FakeCoreAudioHALInputOperations()
        operations.inputCallbackError = CoreAudioHALInputOperationError(
            operation: "test-hal set callback",
            status: -50
        )
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        var lateCallbackStatus: OSStatus?
        operations.stopHook = {
            lateCallbackStatus = operations.invokeStoredCallback()
        }
        let disposed = expectation(description: "failed session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        XCTAssertThrowsError(try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(906),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )) { error in
            XCTAssertTrue(error is CoreAudioHALInputOperationError)
        }

        XCTAssertEqual(try XCTUnwrap(lateCallbackStatus), noErr)
        XCTAssertTrue(operations.renderCalls.isEmpty)
        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testInitializationFailureClosesStoredCallbackBeforeHALStop() throws {
        let operations = FakeCoreAudioHALInputOperations()
        operations.initializeError = CoreAudioHALInputOperationError(
            operation: "test-hal initialize",
            status: -50
        )
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        var lateCallbackStatus: OSStatus?
        operations.stopHook = {
            lateCallbackStatus = operations.invokeStoredCallback()
        }
        let disposed = expectation(description: "initialization failure session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        XCTAssertThrowsError(try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(909),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )) { error in
            XCTAssertTrue(error is CoreAudioHALInputOperationError)
        }

        XCTAssertEqual(operations.initializeCalls, 1)
        XCTAssertEqual(try XCTUnwrap(lateCallbackStatus), noErr)
        XCTAssertTrue(operations.renderCalls.isEmpty)
        XCTAssertEqual(operations.stopCalls, 1)
        XCTAssertEqual(operations.uninitializeCalls, 0)
        XCTAssertEqual(operations.disposeCalls, 0)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.uninitializeCalls, 1)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testSessionMapsCurrentDeviceFailureToSelectedInputCompatibilityError() throws {
        let operations = FakeCoreAudioHALInputOperations()
        operations.currentDeviceError = SelectedInputDeviceError.incompatible(.cannotSetDevice)
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let disposed = expectation(description: "failed current-device session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        XCTAssertThrowsError(try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(901),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )) { error in
            XCTAssertEqual(error as? SelectedInputDeviceError, .incompatible(.cannotSetDevice))
        }
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testSessionRecordsInputOnlyCaptureFailureDiagnostics() throws {
        AudioInputCaptureDiagnosticsStore.clear()
        defer { AudioInputCaptureDiagnosticsStore.clear() }

        let operations = FakeCoreAudioHALInputOperations()
        operations.currentDeviceError = CoreAudioHALInputOperationError(
            operation: "test-hal set current input device",
            status: OSStatus(-50)
        )
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let disposed = expectation(description: "diagnostic failure session finalizes")
        operations.disposeHook = { disposed.fulfill() }

        XCTAssertThrowsError(try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(902),
            format: format,
            bufferSize: 128,
            label: "test-hal",
            operations: operations,
            onBuffer: { _ in }
        )) { error in
            XCTAssertTrue(error is CoreAudioHALInputOperationError)
        }

        let failure = try XCTUnwrap(AudioInputCaptureDiagnosticsStore.lastFailure())
        XCTAssertEqual(failure.label, "test-hal")
        XCTAssertEqual(failure.deviceID, 902)
        XCTAssertEqual(failure.operation, "test-hal set current input device")
        XCTAssertEqual(failure.status, -50)
        XCTAssertEqual(failure.statusString, "-50")
        XCTAssertEqual(failure.errorDescription, "test-hal set current input device failed with status -50 (-50)")
        XCTAssertEqual(failure.formatSampleRate, 48_000)
        XCTAssertEqual(failure.formatChannelCount, 1)
        wait(for: [disposed], timeout: 1.0)
        XCTAssertEqual(operations.disposeCalls, 1)
    }

    func testStopDeliversSlicesStillInRingBeforeReturning() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        var renderedSliceCount: Float = 0
        operations.renderDataHook = { buffers, frameCount in
            renderedSliceCount += 1
            fillRenderedChannels(buffers, with: [[Float](repeating: renderedSliceCount, count: Int(frameCount))])
        }
        // Periodic delivery never fires here, so only the stop drain can deliver the slices.
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(911),
            format: format,
            bufferSize: 128,
            label: "test-hal-tail",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            delivered.record(buffer)
        }

        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 64), noErr)
        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 128), noErr)
        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 32), noErr)
        XCTAssertTrue(delivered.slices.isEmpty)

        let disposed = expectation(description: "tail-drained session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()

        XCTAssertEqual(delivered.slices.map { $0[0].count }, [64, 128, 32])
        XCTAssertEqual(delivered.slices.map { $0[0].first }, [1, 2, 3])

        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 64), noErr)
        session.testingDeliverPendingBuffers()
        XCTAssertEqual(delivered.slices.count, 3)
        wait(for: [disposed], timeout: 1.0)
    }

    func testStopDeliversMoreSlicesThanOnePeriodicPassAllows() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 96_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        var renderedSliceCount: Float = 0
        operations.renderDataHook = { buffers, frameCount in
            renderedSliceCount += 1
            fillRenderedChannels(buffers, with: [[Float](repeating: renderedSliceCount, count: Int(frameCount))])
        }
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(917),
            format: format,
            bufferSize: 32,
            label: "test-hal-backlog",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            delivered.record(buffer)
        }

        // 32-frame slices at 96 kHz: 5,000 slices fit in the two-second ring but exceed
        // the 4,096 slices one periodic delivery pass hands out.
        let sliceCount = 5_000
        for _ in 0..<sliceCount {
            XCTAssertEqual(operations.invokeStoredCallback(frameCount: 32), noErr)
        }

        let disposed = expectation(description: "backlogged session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()

        let slices = delivered.slices
        XCTAssertEqual(slices.count, sliceCount)
        XCTAssertEqual(slices.first?[0].first, 1)
        XCTAssertEqual(slices.last?[0].first, Float(sliceCount))
        XCTAssertEqual(session.testingCaptureLossTotals().droppedFrames, 0)
        wait(for: [disposed], timeout: 1.0)
    }

    func testDeliveredSlicesMatchRenderedStereoSamplesExactly() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 96_000,
            channels: 2,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        var renderedSlices: [[[Float]]] = []
        var deliveredBuffers: [AVAudioPCMBuffer] = []
        operations.renderDataHook = { buffers, frameCount in
            let channels = makeSyntheticInputSlice(
                channelCount: 2,
                frameCount: Int(frameCount),
                sliceIndex: renderedSlices.count,
                startFrame: renderedSlices.count * 1_000
            )
            fillRenderedChannels(buffers, with: channels)
            renderedSlices.append(channels)
        }
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(912),
            format: format,
            bufferSize: 256,
            label: "test-hal-stereo",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            XCTAssertEqual(buffer.format, format)
            delivered.record(buffer)
            deliveredBuffers.append(buffer)
        }

        for frameCount: UInt32 in [64, 480, 4_096, 1] {
            XCTAssertEqual(operations.invokeStoredCallback(frameCount: frameCount), noErr)
        }
        session.testingDeliverPendingBuffers()

        XCTAssertEqual(delivered.slices, renderedSlices)
        // Buffers are never reused: AVAudioConverter may still read a slice after later ones arrive.
        XCTAssertEqual(Set(deliveredBuffers.map(ObjectIdentifier.init)).count, renderedSlices.count)
        XCTAssertEqual(deliveredBuffers.map { $0.frameCapacity }, [64, 480, 4_096, 1])
        XCTAssertEqual(deliveredBuffers.map(copyChannels), renderedSlices)
        let totals = session.testingCaptureLossTotals()
        XCTAssertEqual(totals.droppedFrames, 0)
        XCTAssertEqual(totals.renderFailures, 0)

        let disposed = expectation(description: "stereo session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()
        wait(for: [disposed], timeout: 1.0)
    }

    func testOversizedCallbackIsRejectedWithoutRenderingAndCounted() throws {
        let operations = FakeCoreAudioHALInputOperations()
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(913),
            format: format,
            bufferSize: 256,
            label: "test-hal-oversized",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            delivered.record(buffer)
        }

        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 10_000), kAudioUnitErr_TooManyFramesToProcess)
        session.testingDeliverPendingBuffers()

        XCTAssertTrue(operations.renderCalls.isEmpty)
        XCTAssertTrue(delivered.slices.isEmpty)
        let totals = session.testingCaptureLossTotals()
        XCTAssertEqual(totals.droppedFrames, 10_000)
        XCTAssertEqual(totals.renderFailures, 1)

        let disposed = expectation(description: "oversized-slice session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()
        wait(for: [disposed], timeout: 1.0)
    }

    func testReportedMaximumFramesPerSliceSizesRenderBuffers() throws {
        let operations = FakeCoreAudioHALInputOperations()
        operations.reportedMaximumFramesPerSlice = 16_384
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(914),
            format: format,
            bufferSize: 256,
            label: "test-hal-large-slice",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            delivered.record(buffer)
        }

        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 10_000), noErr)
        session.testingDeliverPendingBuffers()

        XCTAssertEqual(delivered.slices.map { $0[0].count }, [10_000])
        XCTAssertEqual(session.testingCaptureLossTotals().droppedFrames, 0)

        let disposed = expectation(description: "large-slice session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()
        wait(for: [disposed], timeout: 1.0)
    }

    func testRenderFailureIsCountedAndDeliversNothing() throws {
        let operations = FakeCoreAudioHALInputOperations()
        operations.renderStatus = OSStatus(-50)
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let delivered = DeliveredInputSlices()
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: AudioDeviceID(915),
            format: format,
            bufferSize: 256,
            label: "test-hal-render-failure",
            operations: operations,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600)
        ) { buffer in
            delivered.record(buffer)
        }

        XCTAssertEqual(operations.invokeStoredCallback(frameCount: 64), OSStatus(-50))
        session.testingDeliverPendingBuffers()

        XCTAssertEqual(operations.renderCalls, [.init(busNumber: 1, frameCount: 64)])
        XCTAssertTrue(delivered.slices.isEmpty)
        let totals = session.testingCaptureLossTotals()
        XCTAssertEqual(totals.droppedFrames, 0)
        XCTAssertEqual(totals.renderFailures, 1)

        let disposed = expectation(description: "render-failure session finalizes")
        operations.disposeHook = { disposed.fulfill() }
        session.stop()
        wait(for: [disposed], timeout: 1.0)
    }
}

final class CoreAudioHALInputRingTests: XCTestCase {
    func testRingKeepsSliceBoundariesAndSamplesAcrossWraparound() throws {
        let ring = try XCTUnwrap(CoreAudioHALInputTestingRing(
            channelCount: 2,
            maximumFramesPerSlice: 8,
            minimumCapacitySamples: 0
        ))
        // Four maximum packets of 1 + 8 * 2 slots round up to 128 slots.
        XCTAssertEqual(ring.capacitySamples, 128)

        var nextValue: Float = 0
        for iteration in 0..<500 {
            var written: [[[Float]]] = []
            for frameCount in [1 + iteration % 8, 1 + (iteration * 3) % 8] {
                let slice = makeSequentialRingSlice(channelCount: 2, frameCount: frameCount, nextValue: &nextValue)
                XCTAssertTrue(ring.write(slice))
                written.append(slice)
            }
            for slice in written {
                XCTAssertEqual(ring.read(), slice)
            }
            XCTAssertNil(ring.read())
        }
        XCTAssertEqual(ring.takeDroppedFrames(), 0)
    }

    func testRingRejectsWholeSliceWhenFullAndCountsDroppedFrames() throws {
        let ring = try XCTUnwrap(CoreAudioHALInputTestingRing(
            channelCount: 1,
            maximumFramesPerSlice: 8,
            minimumCapacitySamples: 0
        ))
        XCTAssertEqual(ring.capacitySamples, 64)

        var nextValue: Float = 0
        var accepted: [[[Float]]] = []
        // Seven 8-frame packets use 63 of 64 slots.
        for _ in 0..<7 {
            let slice = makeSequentialRingSlice(channelCount: 1, frameCount: 8, nextValue: &nextValue)
            XCTAssertTrue(ring.write(slice))
            accepted.append(slice)
        }
        XCTAssertFalse(ring.write(makeSequentialRingSlice(channelCount: 1, frameCount: 8, nextValue: &nextValue)))
        XCTAssertFalse(ring.write(makeSequentialRingSlice(channelCount: 1, frameCount: 1, nextValue: &nextValue)))
        XCTAssertEqual(ring.takeDroppedFrames(), 9)
        XCTAssertEqual(ring.takeDroppedFrames(), 0)

        XCTAssertEqual(ring.read(), accepted.removeFirst())
        let afterRead = makeSequentialRingSlice(channelCount: 1, frameCount: 8, nextValue: &nextValue)
        XCTAssertTrue(ring.write(afterRead))
        accepted.append(afterRead)
        for slice in accepted {
            XCTAssertEqual(ring.read(), slice)
        }
        XCTAssertNil(ring.read())
    }

    func testRingRejectsOversizedSlicesAndSkipsSlicesTooLargeForReader() throws {
        let ring = try XCTUnwrap(CoreAudioHALInputTestingRing(
            channelCount: 2,
            maximumFramesPerSlice: 4,
            minimumCapacitySamples: 0
        ))

        XCTAssertFalse(ring.write([[Float](repeating: 1, count: 5), [Float](repeating: 2, count: 5)]))
        XCTAssertEqual(ring.takeDroppedFrames(), 5)

        let large: [[Float]] = [[1, 2, 3, 4], [5, 6, 7, 8]]
        let small: [[Float]] = [[9, 10], [11, 12]]
        XCTAssertTrue(ring.write(large))
        XCTAssertTrue(ring.write(small))
        XCTAssertEqual(ring.read(frameCapacity: 2), small)
        XCTAssertEqual(ring.takeDroppedFrames(), 4)
        XCTAssertNil(ring.read())
    }

    func testConcurrentProducerAndConsumerKeepOrderAndAccountForEveryFrame() throws {
        let ring = try XCTUnwrap(CoreAudioHALInputTestingRing(
            channelCount: 2,
            maximumFramesPerSlice: 64,
            minimumCapacitySamples: 1_024
        ))
        let sliceCount = 20_000
        let frameCount: @Sendable (Int) -> Int = { 1 + ($0 * 7) % 64 }
        let state = RingConcurrencyState()
        let group = DispatchGroup()

        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            var acceptedSlices = 0
            for index in 0..<sliceCount {
                let frames = frameCount(index)
                let value = Float(index)
                if ring.write([
                    [Float](repeating: value, count: frames),
                    [Float](repeating: -value, count: frames)
                ]) {
                    acceptedSlices += 1
                }
            }
            state.finishProducer(acceptedSlices: acceptedSlices)
        }

        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            var receivedSlices = 0
            var receivedFrames = 0
            var lastIndex = -1
            var isConsistent = true
            while true {
                let producerFinished = state.isProducerFinished
                guard let slice = ring.read() else {
                    if producerFinished { break }
                    continue
                }
                let index = Int(slice[0][0])
                isConsistent = isConsistent
                    && index > lastIndex
                    && slice[0].count == frameCount(index)
                    && slice[0].allSatisfy { $0 == Float(index) }
                    && slice[1].allSatisfy { $0 == -Float(index) }
                lastIndex = index
                receivedSlices += 1
                receivedFrames += slice[0].count
            }
            state.finishConsumer(receivedSlices: receivedSlices, receivedFrames: receivedFrames, isConsistent: isConsistent)
        }

        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        let totalFrames = (0..<sliceCount).reduce(0) { $0 + frameCount($1) }
        let result = state.result
        XCTAssertTrue(result.isConsistent)
        XCTAssertEqual(result.receivedSlices, result.acceptedSlices)
        XCTAssertEqual(UInt64(result.receivedFrames) + ring.takeDroppedFrames(), UInt64(totalFrames))
    }
}

final class AudioInputSliceConverterTests: XCTestCase {
    func testSliceConverterMatchesPerSliceReferenceConversion() throws {
        let formats: [(sampleRate: Double, channels: AVAudioChannelCount)] = [
            (16_000, 1),
            (44_100, 1),
            (48_000, 2),
            (96_000, 2),
            (48_000, 4)
        ]
        let frameCounts = [512, 480, 471, 4_096, 1, 2, 128, 441, 512, 512]

        for (sampleRate, channels) in formats {
            // Matches the HAL capture format; more than two channels need an explicit layout.
            let format: AVAudioFormat
            if channels <= 2 {
                format = try XCTUnwrap(AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: sampleRate,
                    channels: channels,
                    interleaved: false
                ))
            } else {
                let layout = try XCTUnwrap(AVAudioChannelLayout(
                    layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)
                ))
                format = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: sampleRate,
                    interleaved: false,
                    channelLayout: layout
                )
            }
            let converter = try XCTUnwrap(AudioInputSliceConverter(inputFormat: format, targetSampleRate: 16_000))
            let reference = try PerSliceReferenceConversion(inputFormat: format)
            var startFrame = 0
            var convertedFrameCount = 0

            for (sliceIndex, frameCount) in frameCounts.enumerated() {
                let slice = makeSyntheticInputSlice(
                    channelCount: Int(channels),
                    frameCount: frameCount,
                    sliceIndex: sliceIndex,
                    startFrame: startFrame
                )
                startFrame += frameCount
                // One buffer per slice, as delivered by the HAL session.
                let deliveredBuffer = try XCTUnwrap(AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(frameCount)
                ))
                try fill(deliveredBuffer, with: slice)

                let converted = converter.convert(deliveredBuffer) ?? []
                XCTAssertEqual(
                    converted,
                    reference.convert(slice),
                    "sampleRate=\(sampleRate) channels=\(channels) slice=\(sliceIndex)"
                )
                convertedFrameCount += converted.count
            }
            XCTAssertGreaterThan(convertedFrameCount, 0, "sampleRate=\(sampleRate) channels=\(channels)")
        }
    }

    /// With room for each slice's frames rounded down, 512-frame slices at 48 kHz lost
    /// 0.4 % of the audio.
    func testSliceConverterKeepsEveryFrameOverAMinute() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let converter = try XCTUnwrap(AudioInputSliceConverter(inputFormat: format, targetSampleRate: 16_000))
        let sliceFrames = 512
        let sliceCount = 48_000 * 60 / sliceFrames
        var convertedFrameCount = 0
        for sliceIndex in 0..<sliceCount {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sliceFrames)))
            try fill(buffer, with: makeSyntheticInputSlice(
                channelCount: 2,
                frameCount: sliceFrames,
                sliceIndex: sliceIndex,
                startFrame: sliceIndex * sliceFrames
            ))
            convertedFrameCount += converter.convert(buffer)?.count ?? 0
        }

        // Only the converter's filter delay of a few frames is missing.
        XCTAssertEqual(Double(convertedFrameCount), Double(sliceCount * sliceFrames) / 3, accuracy: 32)
    }

    /// A slice's mono buffer stays referenced until the next slice instead of being freed
    /// right after its conversion, and is released then. A mono slice is its own mono buffer.
    func testSliceConverterKeepsTheLastSliceUntilTheNextOne() throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let converter = try XCTUnwrap(AudioInputSliceConverter(inputFormat: format, targetSampleRate: 16_000))
        func makeSlice(_ sliceIndex: Int) throws -> AVAudioPCMBuffer {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            try fill(buffer, with: makeSyntheticInputSlice(
                channelCount: 1,
                frameCount: 512,
                sliceIndex: sliceIndex,
                startFrame: sliceIndex * 512
            ))
            return buffer
        }

        weak var first: AVAudioPCMBuffer?
        try autoreleasepool {
            let slice = try makeSlice(0)
            first = slice
            XCTAssertNotNil(converter.convert(slice))
        }
        XCTAssertNotNil(first)

        try autoreleasepool {
            _ = converter.convert(try makeSlice(1))
        }
        XCTAssertNil(first)
    }
}

final class AudioRecordingServiceInputOnlyCaptureTests: XCTestCase {
    func testInputOnlyRecordingDrainsRingTailOnStopWithUnchangedAudio() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        ))
        let factory = HALBackedAudioInputCaptureFactory(format: format)
        let recoveryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecordingServiceInputOnlyCaptureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: recoveryDirectory)
        }
        let service = AudioRecordingService(
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            inputCaptureFactory: factory,
            recoveryAudioStore: DictationRecoveryAudioStore(directory: recoveryDirectory)
        )
        service.hasMicrophonePermissionOverride = true
        service.hasExplicitDeviceSelection = true
        service.selectedDeviceID = AudioDeviceID(940)
        service.selectedInputDeviceUsesBluetoothTransport = false
        service.inputAvailabilityOverride = { _ in true }

        try service.startRecording()
        XCTAssertTrue(service.isRecording)
        XCTAssertEqual(factory.sessionCount, 1)

        var renderedSlices: [[[Float]]] = []
        var startFrame = 0
        factory.operations.renderDataHook = { buffers, frameCount in
            let slice = makeSyntheticInputSlice(
                channelCount: 2,
                frameCount: Int(frameCount),
                sliceIndex: renderedSlices.count,
                startFrame: startFrame
            )
            startFrame += Int(frameCount)
            fillRenderedChannels(buffers, with: slice)
            renderedSlices.append(slice)
        }
        for frameCount: UInt32 in [480, 480, 512, 471, 480, 4_096] {
            XCTAssertEqual(factory.operations.invokeStoredCallback(frameCount: frameCount), noErr)
        }
        // Periodic delivery is disabled, so every slice is still in the ring at stop.
        XCTAssertEqual(service.totalBufferDuration, 0)

        let samples = await service.stopRecording(policy: .immediate)

        let reference = try PerSliceReferenceConversion(inputFormat: format)
        let expected = renderedSlices.flatMap { reference.convert($0) }
        XCTAssertFalse(expected.isEmpty)
        XCTAssertEqual(samples, expected)

        let recoveryURL = try XCTUnwrap(service.preserveActiveRecoveryRecording())
        // The preserved recording is AAC, which rounds the frame count to its packet size.
        let recoveryFile = try AVAudioFile(forReading: recoveryURL)
        XCTAssertLessThanOrEqual(abs(recoveryFile.length - AVAudioFramePosition(expected.count)), 4_096)
    }
}

final class AudioRecorderServiceInputOnlyCaptureTests: XCTestCase {
    func testStopCaptureDrainsHALRingIntoMicFileBeforeClosingIt() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let factory = HALBackedAudioInputCaptureFactory(format: format)
        let recordingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderServiceInputOnlyCaptureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: recordingsDirectory)
        }
        let service = AudioRecorderService(
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            inputCaptureFactory: factory
        )
        service.recordingsDirectoryOverride = recordingsDirectory
        service.hasMicrophonePermissionOverride = true

        _ = try await service.startRecording(
            micEnabled: true,
            systemAudioEnabled: false,
            format: .wav,
            microphoneSelection: ResolvedRecordingInputSelection(
                deviceUID: "usb-mic",
                deviceID: AudioDeviceID(950),
                deviceName: "USB Mic",
                usesBluetoothTransport: false
            )
        )
        XCTAssertEqual(factory.sessionCount, 1)

        factory.operations.renderDataHook = { buffers, frameCount in
            fillRenderedChannels(buffers, with: [[Float](repeating: 0.25, count: Int(frameCount))])
        }
        let frameCounts: [UInt32] = [480, 512, 471, 4_096]
        for frameCount in frameCounts {
            XCTAssertEqual(factory.operations.invokeStoredCallback(frameCount: frameCount), noErr)
        }

        // Periodic delivery is disabled, so only the stop drain can write these slices.
        let stopped = await service.stopCapture()
        let micURL = try XCTUnwrap(stopped.micTempURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
        }

        let micFile = try AVAudioFile(forReading: micURL)
        XCTAssertEqual(micFile.length, AVAudioFramePosition(frameCounts.reduce(0) { $0 + Int($1) }))
    }

    func testInputOnlyMicrophonePublishesTheLevelOfEachDeliveryPassOnce() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let factory = HALBackedAudioInputCaptureFactory(format: format)
        let recordingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderServiceInputOnlyCaptureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: recordingsDirectory)
        }
        let service = AudioRecorderService(
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            inputCaptureFactory: factory
        )
        service.recordingsDirectoryOverride = recordingsDirectory
        service.hasMicrophonePermissionOverride = true

        _ = try await service.startRecording(
            micEnabled: true,
            systemAudioEnabled: false,
            format: .wav,
            microphoneSelection: ResolvedRecordingInputSelection(
                deviceUID: "usb-mic",
                deviceID: AudioDeviceID(950),
                deviceName: "USB Mic",
                usesBluetoothTransport: false
            )
        )
        let levels = AudioLevelUpdateRecorder()
        let firstPass = expectation(description: "level of the first pass")
        let secondPass = expectation(description: "level of the second pass")
        let cancellable = service.$micLevel
            .filter { $0 > 0 }
            .sink { level in
                levels.append(level)
                if levels.count == 1 { firstPass.fulfill() }
                if levels.count == 2 { secondPass.fulfill() }
            }
        let amplitude = OSAllocatedUnfairLock<Float>(initialState: 0)
        factory.operations.renderDataHook = { buffers, frameCount in
            let value = amplitude.withLock { $0 }
            fillRenderedChannels(buffers, with: [[Float](repeating: value, count: Int(frameCount))])
        }

        for value: Float in [0.02, 0.04, 0.06] {
            amplitude.withLock { $0 = value }
            XCTAssertEqual(factory.operations.invokeStoredCallback(frameCount: 480), noErr)
        }
        factory.deliverPendingBuffers()
        await fulfillment(of: [firstPass], timeout: 1.0)
        XCTAssertEqual(levels.last ?? -1, 0.3, accuracy: 0.0001)

        amplitude.withLock { $0 = 0.08 }
        XCTAssertEqual(factory.operations.invokeStoredCallback(frameCount: 480), noErr)
        factory.deliverPendingBuffers()
        await fulfillment(of: [secondPass], timeout: 1.0)
        XCTAssertEqual(levels.last ?? -1, 0.4, accuracy: 0.0001)

        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(levels.count, 2)
        cancellable.cancel()

        let stopped = await service.stopCapture()
        if let micURL = stopped.micTempURL {
            try? FileManager.default.removeItem(at: micURL)
        }
    }

    /// A pass's publication that main runs only while the next pass is under way carries the
    /// last value of its own pass, and the running pass publishes once, after it ends.
    func testLevelPublishedLateOnMainCarriesTheValueOfItsOwnPass() {
        let throttle = LevelPublishThrottle()
        let deliveryQueue = DispatchQueue(label: "LevelPublishThrottleTests.delivery")
        let published = OSAllocatedUnfairLock<[Float]>(initialState: [])
        let deliver: @Sendable (Float) -> Void = { level in
            published.withLock { $0.append(level) }
        }

        // This test runs on the main thread, so pass A's publication waits on main.
        deliveryQueue.sync {
            throttle.publishAfterPass(0.1, on: deliveryQueue, deliver: deliver)
            throttle.publishAfterPass(0.2, on: deliveryQueue, deliver: deliver)
        }
        deliveryQueue.sync {}

        // Main runs pass A's publication between the two slices of pass B.
        let midPass = DispatchSemaphore(value: 0)
        let finishPass = DispatchSemaphore(value: 0)
        deliveryQueue.async {
            throttle.publishAfterPass(0.3, on: deliveryQueue, deliver: deliver)
            midPass.signal()
            finishPass.wait()
            throttle.publishAfterPass(0.4, on: deliveryQueue, deliver: deliver)
        }
        midPass.wait()
        drainMainQueue()
        XCTAssertEqual(published.withLock { $0 }, [0.2])

        finishPass.signal()
        deliveryQueue.sync {}
        drainMainQueue()
        XCTAssertEqual(published.withLock { $0 }, [0.2, 0.4])
    }

    private func drainMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1.0)
    }

    /// #1863: a microphone that stops delivering is restarted, and the time it delivered nothing
    /// stays in the mic track as silence, so the track keeps in step with the recording. The
    /// restart finds the input under its new ID, as after a `coreaudiod` restart (#2094). Audio
    /// the stalled capture hands over only when it stops was captured earlier, so the silence
    /// runs from its end, not from when it arrived.
    func testStalledMicrophoneIsRestartedAndItsGapIsSilent() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let factory = HALBackedAudioInputCaptureFactory(format: format)
        let recordingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderServiceInputOnlyCaptureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: recordingsDirectory)
        }
        let service = AudioRecorderService(
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            inputCaptureFactory: factory
        )
        service.recordingsDirectoryOverride = recordingsDirectory
        service.hasMicrophonePermissionOverride = true
        service.runsMicrophoneWatchdogTimer = false
        let uptime = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        service.microphoneWatchdogUptime = { uptime.withLock { $0 } }

        _ = try await service.startRecording(
            micEnabled: true,
            systemAudioEnabled: false,
            format: .wav,
            microphoneSelection: ResolvedRecordingInputSelection(
                deviceUID: "usb-mic",
                deviceID: AudioDeviceID(950),
                deviceName: "USB Mic",
                usesBluetoothTransport: false
            )
        )
        factory.operations.renderDataHook = { buffers, frameCount in
            fillRenderedChannels(buffers, with: [[Float](repeating: 0.25, count: Int(frameCount))])
        }
        for _ in 0..<4 {
            XCTAssertEqual(factory.operations.invokeStoredCallback(frameCount: 480), noErr)
        }

        // Periodic delivery is disabled, so the capture looks as if it never delivered.
        uptime.withLock { $0 += 7_000_000_000 }
        service.microphoneDeviceIDResolver = { $0 == "usb-mic" ? AudioDeviceID(951) : nil }
        service.testingCheckMicrophoneHealth()
        XCTAssertEqual(factory.sessionCount, 2)
        XCTAssertEqual(factory.deviceIDs, [950, 951])

        // The restarted capture's audio arrives two seconds after the restart, 9 s into the
        // recording. The first capture's 1,920 frames reached the file only at the restart, but
        // were captured at the start.
        uptime.withLock { $0 += 2_000_000_000 }
        for _ in 0..<4 {
            XCTAssertEqual(factory.operations.invokeStoredCallback(frameCount: 480), noErr)
        }
        let stopped = await service.stopCapture()
        let micURL = try XCTUnwrap(stopped.micTempURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
        }

        let gapFrames = 9 * 48_000 - 1_920 - 480
        let micFile = try AVAudioFile(forReading: micURL)
        XCTAssertEqual(micFile.length, AVAudioFramePosition(1_920 + gapFrames + 1_920))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: micFile.processingFormat,
            frameCapacity: AVAudioFrameCount(micFile.length)
        ))
        try micFile.read(into: buffer)
        guard buffer.frameLength == AVAudioFrameCount(1_920 + gapFrames + 1_920) else {
            XCTFail("The mic file has \(buffer.frameLength) frames")
            return
        }
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(samples[1_919], 0.25, accuracy: 0.001)
        XCTAssertEqual(samples[1_920], 0)
        XCTAssertEqual(samples[1_920 + gapFrames - 1], 0)
        XCTAssertEqual(samples[1_920 + gapFrames], 0.25, accuracy: 0.001)

        let incident = await MainActor.run { service.microphoneIncident }
        XCTAssertEqual(incident?.cause, .noAudio)
        XCTAssertEqual(incident?.stoppedAt, 0)
        XCTAssertEqual(incident?.resumedAt ?? 0, Double(1_920 + gapFrames) / 48_000, accuracy: 0.001)
    }

    /// #1863: a capture that froze into a looping buffer is restarted, and the repeated audio is
    /// silent in the mic track and in the audio the transcript is made from. The loops are
    /// 0.37 s, 2.73 s (a power of two at 48 kHz, which every third sample would stretch to
    /// 8.2 s) and 9 s (the reporter's loop was at most about 10 s).
    func testFrozenMicrophoneLoopIsRestartedAndItsRepeatsAreSilent() async throws {
        for loopFrames in [17_760, 131_072, 432_001] {
            try await assertFrozenLoopIsRestartedAndSilenced(loopFrames: loopFrames)
        }
    }

    /// A restarted capture that never delivers audio is replaced on the retry schedule, not
    /// every time its first buffer is late. When the recording stops before the microphone
    /// records again, the mic track stays silent up to the stop and the warning says so.
    func testMicrophoneThatNeverRecordsAgainIsRetriedOnScheduleAndSilentToTheStop() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let factory = HALBackedAudioInputCaptureFactory(format: format)
        let recordingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderServiceInputOnlyCaptureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: recordingsDirectory)
        }
        let service = AudioRecorderService(
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            inputCaptureFactory: factory
        )
        service.recordingsDirectoryOverride = recordingsDirectory
        service.hasMicrophonePermissionOverride = true
        service.runsMicrophoneWatchdogTimer = false
        service.microphoneDeviceIDResolver = { $0 == "usb-mic" ? AudioDeviceID(950) : nil }
        let uptime = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        service.microphoneWatchdogUptime = { uptime.withLock { $0 } }
        func check(after seconds: UInt64) {
            uptime.withLock { $0 += seconds * 1_000_000_000 }
            service.testingCheckMicrophoneHealth()
        }

        _ = try await service.startRecording(
            micEnabled: true,
            systemAudioEnabled: false,
            format: .wav,
            microphoneSelection: ResolvedRecordingInputSelection(
                deviceUID: "usb-mic",
                deviceID: AudioDeviceID(950),
                deviceName: "USB Mic",
                usesBluetoothTransport: false
            )
        )
        check(after: 7)
        XCTAssertEqual(factory.sessionCount, 2)

        // The replacement stays silent past its first-buffer timeout; the next one waits 2 s.
        check(after: 7)
        XCTAssertEqual(factory.sessionCount, 2)
        check(after: 1)
        XCTAssertEqual(factory.sessionCount, 2)
        check(after: 1)
        XCTAssertEqual(factory.sessionCount, 3)

        let stopped = await service.stopCapture()
        let micURL = try XCTUnwrap(stopped.micTempURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
        }
        // From the start of the recording 16 s earlier.
        let micFile = try AVAudioFile(forReading: micURL)
        XCTAssertEqual(micFile.length, AVAudioFramePosition(16 * 48_000))

        let incident = await MainActor.run { service.microphoneIncident }
        XCTAssertEqual(incident?.cause, .noAudio)
        XCTAssertEqual(incident?.failedRestarts, 1)
        XCTAssertNil(incident?.resumedAt)
        XCTAssertEqual(incident?.recordingEnded, true)
    }

    /// A microphone that stops delivering shortly before the recording stops, before the
    /// watchdog noticed, stays silent up to the stop too. One that stopped only a moment
    /// before the stop keeps the length of its audio.
    func testMicrophoneThatStallsJustBeforeTheStopIsSilentToTheStop() async throws {
        for (secondsWithoutAudio, expectedFrames) in [(2.0, 4_800), (3.5, 172_800)] {
            let format = try XCTUnwrap(AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 1,
                interleaved: false
            ))
            let factory = DirectAudioInputCaptureFactory(format: format)
            let (service, uptime) = try await startManuallyWatchedRecording(factory: factory)
            uptime.withLock { $0 += 100_000_000 }
            factory.deliver([Float](repeating: 0.25, count: 4_800))
            uptime.withLock { $0 += UInt64(secondsWithoutAudio * 1_000_000_000) }

            let stopped = await service.stopCapture()
            let micURL = try XCTUnwrap(stopped.micTempURL)
            addTeardownBlock {
                try? FileManager.default.removeItem(at: micURL)
            }
            let micFile = try AVAudioFile(forReading: micURL)
            XCTAssertEqual(micFile.length, AVAudioFramePosition(expectedFrames), "\(secondsWithoutAudio) s without audio")
        }
    }

    /// When the silence for a restart's gap or the restarted capture's first audio can't be
    /// written, that audio waits for the rest of the gap instead of landing early in the mic track.
    func testRestartedAudioWaitsUntilItsGapIsFilled() async throws {
        for failsSilence in [true, false] {
            try await assertRestartedAudioWaitsForItsGap(afterFailedWriteOfSilence: failsSilence)
        }
    }

    private func assertRestartedAudioWaitsForItsGap(afterFailedWriteOfSilence failsSilence: Bool) async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let factory = DirectAudioInputCaptureFactory(format: format)
        let (service, uptime) = try await startManuallyWatchedRecording(factory: factory)
        let writes = service.microphoneFileWriter
        // Fails once: the second second of silence, or the first audio.
        let failure = OSAllocatedUnfairLock(initialState: (silenceChunks: 0, failed: false))
        service.microphoneFileWriter = { buffer, file in
            let isSilence = buffer.floatChannelData?[0][0] == 0
            let fails = failure.withLock { state -> Bool in
                if isSilence { state.silenceChunks += 1 }
                guard !state.failed, isSilence == failsSilence, !isSilence || state.silenceChunks == 2 else {
                    return false
                }
                state.failed = true
                return true
            }
            if fails { throw CocoaError(.fileWriteOutOfSpace) }
            try writes(buffer, file)
        }
        func deliver() {
            // Each 100 ms buffer arrives when its audio ends.
            uptime.withLock { $0 += 100_000_000 }
            factory.deliver([Float](repeating: 0.25, count: 4_800))
        }

        // The microphone never delivers; the watchdog restarts it 7 s in.
        uptime.withLock { $0 += 7_000_000_000 }
        service.testingCheckMicrophoneHealth()
        XCTAssertEqual(factory.sessionCount, 2)

        // The restarted capture delivers from 8.9 s on. Its first buffer can't be placed, so the
        // next one fills the gap up to 9 s.
        uptime.withLock { $0 += 1_900_000_000 }
        deliver()
        deliver()
        let stopped = await service.stopCapture(includeTranscriptionSamples: true)
        let micURL = try XCTUnwrap(stopped.micTempURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
        }
        XCTAssertTrue(failure.withLock { $0.failed })

        let gapFrames = 432_000
        let micFile = try AVAudioFile(forReading: micURL)
        XCTAssertEqual(micFile.length, AVAudioFramePosition(gapFrames + 4_800))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: micFile.processingFormat,
            frameCapacity: AVAudioFrameCount(micFile.length)
        ))
        try micFile.read(into: buffer)
        guard buffer.frameLength == AVAudioFrameCount(gapFrames + 4_800) else {
            XCTFail("The mic file has \(buffer.frameLength) frames")
            return
        }
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(samples[48_000], 0)
        XCTAssertEqual(samples[gapFrames - 1], 0)
        XCTAssertEqual(samples[gapFrames], 0.25, accuracy: 0.001)

        // The transcription audio is silent for the same 9 s.
        let transcription = stopped.transcriptionSamples
        guard transcription.count > 144_000 else {
            XCTFail("The transcription audio has \(transcription.count) samples")
            return
        }
        XCTAssertTrue(transcription[..<144_000].allSatisfy { $0 == 0 })
        XCTAssertNotEqual(transcription[144_000...].max() ?? 0, 0)

        let incident = await MainActor.run { service.microphoneIncident }
        XCTAssertEqual(incident?.resumedAt ?? 0, 9, accuracy: 0.001)
    }

    /// A restarted capture at another rate than the mic file whose first buffer the converter
    /// holds back entirely records again only with audio that reaches the file.
    func testRestartedAudioAtAnotherRateWaitsForConvertedAudio() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let factory = DirectAudioInputCaptureFactory(format: format)
        let (service, uptime) = try await startManuallyWatchedRecording(factory: factory)
        factory.format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44_100,
            channels: 1,
            interleaved: false
        ))
        uptime.withLock { $0 += 7_000_000_000 }
        service.testingCheckMicrophoneHealth()
        XCTAssertEqual(factory.sessionCount, 2)

        // 8 frames give no output at 48 kHz yet. The audio after them starts 9 s in.
        uptime.withLock { $0 += 2_000_000_000 }
        factory.deliver([Float](repeating: 0.25, count: 8))
        uptime.withLock { $0 += 100_000_000 }
        factory.deliver([Float](repeating: 0.25, count: 4_410))
        let stopped = await service.stopCapture()
        let micURL = try XCTUnwrap(stopped.micTempURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
        }

        let micFile = try AVAudioFile(forReading: micURL)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: micFile.processingFormat,
            frameCapacity: AVAudioFrameCount(micFile.length)
        ))
        try micFile.read(into: buffer)
        guard buffer.frameLength > 432_000 else {
            XCTFail("The mic file has \(buffer.frameLength) frames")
            return
        }
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(samples[431_999], 0)
        XCTAssertNotEqual((432_000..<Int(buffer.frameLength)).map { samples[$0] }.max() ?? 0, 0)

        let incident = await MainActor.run { service.microphoneIncident }
        XCTAssertEqual(incident?.resumedAt ?? 0, 9, accuracy: 0.000_001)
    }

    /// An input that is not listed anymore isn't restarted under its old ID, which can belong
    /// to another input after a `coreaudiod` restart. The attempt fails and is tried again.
    func testRestartWaitsUntilTheSelectedInputIsListedAgain() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 1,
            interleaved: false
        ))
        let factory = DirectAudioInputCaptureFactory(format: format)
        let (service, uptime) = try await startManuallyWatchedRecording(factory: factory)
        service.microphoneDeviceIDResolver = { _ in nil }
        uptime.withLock { $0 += 7_000_000_000 }
        service.testingCheckMicrophoneHealth()
        XCTAssertEqual(factory.sessionCount, 1)
        let incident = await MainActor.run { service.microphoneIncident }
        XCTAssertEqual(incident?.failedRestarts, 1)

        service.microphoneDeviceIDResolver = { $0 == "usb-mic" ? AudioDeviceID(951) : nil }
        uptime.withLock { $0 += 2_000_000_000 }
        service.testingCheckMicrophoneHealth()
        XCTAssertEqual(factory.sessionCount, 2)

        let stopped = await service.stopCapture()
        if let micURL = stopped.micTempURL {
            addTeardownBlock {
                try? FileManager.default.removeItem(at: micURL)
            }
        }
    }

    /// A Recorder that records `factory`'s input. Its watchdog checks only when the test asks,
    /// on a clock the test moves.
    private func startManuallyWatchedRecording(
        factory: AudioInputCaptureFactory
    ) async throws -> (AudioRecorderService, OSAllocatedUnfairLock<UInt64>) {
        let recordingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderServiceInputOnlyCaptureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: recordingsDirectory)
        }
        let service = AudioRecorderService(
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            inputCaptureFactory: factory
        )
        service.recordingsDirectoryOverride = recordingsDirectory
        service.hasMicrophonePermissionOverride = true
        service.runsMicrophoneWatchdogTimer = false
        service.microphoneDeviceIDResolver = { $0 == "usb-mic" ? AudioDeviceID(950) : nil }
        let uptime = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        service.microphoneWatchdogUptime = { uptime.withLock { $0 } }
        _ = try await service.startRecording(
            micEnabled: true,
            systemAudioEnabled: false,
            format: .wav,
            microphoneSelection: ResolvedRecordingInputSelection(
                deviceUID: "usb-mic",
                deviceID: AudioDeviceID(950),
                deviceName: "USB Mic",
                usesBluetoothTransport: false
            )
        )
        return (service, uptime)
    }

    /// A selected Bluetooth microphone records only as the default input. A restart moves the
    /// default back to it when macOS moved it elsewhere, or fails and is tried again later,
    /// instead of recording another microphone. Stop restores the default from before that
    /// change, unless the user picked another one since.
    func testRestartRoutesTheSelectedBluetoothInputBackOrFails() throws {
        func headset(_ deviceID: AudioDeviceID) -> ResolvedRecordingInputSelection {
            ResolvedRecordingInputSelection(
                deviceUID: "headset",
                deviceID: deviceID,
                deviceName: "Headset",
                usesBluetoothTransport: true
            )
        }
        /// A recording of the headset that started while `defaultInput` was the default, after
        /// which macOS moved the default to input 77.
        func recording(from defaultInput: AudioDeviceID) -> (FakeAudioInputDeviceDefaultController, AudioInputDeviceActivationGuard) {
            let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: defaultInput)
            let activation = AudioInputDeviceActivationGuard(controller: controller)
            XCTAssertTrue(activation.activate(deviceID: 61, reason: "recorder-mic-start"))
            controller.defaultInputDevice = 77
            return (controller, activation)
        }
        var awaitedRoutes: [AudioDeviceID?] = []
        let settles = FakeBluetoothInputRouteStabilizer { deviceID, _ in
            awaitedRoutes.append(deviceID)
            return true
        }
        let neverSettles = FakeBluetoothInputRouteStabilizer { _, _ in false }

        let movedAway = recording(from: 40)
        try AudioRecorderService.routeSelectedBluetoothInput(
            headset(61), activationGuard: movedAway.1, routeStabilizer: settles
        )
        XCTAssertEqual(movedAway.0.setCalls, [61, 61])
        XCTAssertEqual(awaitedRoutes, [61])
        movedAway.1.restore(reason: "recorder-mic-stop")
        XCTAssertEqual(movedAway.0.defaultInputDeviceID(), 40)

        // The headset was the default already and is back under a new ID; its route never
        // settles, so the restart fails after moving the default.
        let renumbered = recording(from: 61)
        XCTAssertThrowsError(try AudioRecorderService.routeSelectedBluetoothInput(
            headset(62), activationGuard: renumbered.1, routeStabilizer: neverSettles
        ))
        XCTAssertEqual(renumbered.0.setCalls, [62])
        renumbered.1.restore(reason: "recorder-mic-stop")
        XCTAssertEqual(renumbered.0.defaultInputDeviceID(), 77)

        let userPicksAnother = recording(from: 40)
        try AudioRecorderService.routeSelectedBluetoothInput(
            headset(61), activationGuard: userPicksAnother.1, routeStabilizer: settles
        )
        userPicksAnother.0.defaultInputDevice = 88
        userPicksAnother.1.restore(reason: "recorder-mic-stop")
        XCTAssertEqual(userPicksAnother.0.defaultInputDeviceID(), 88)

        let unavailable = recording(from: 40)
        unavailable.0.setSucceeds = false
        XCTAssertThrowsError(try AudioRecorderService.routeSelectedBluetoothInput(
            headset(61), activationGuard: unavailable.1, routeStabilizer: settles
        ))

        // The system default input and wired inputs need no route.
        let wired = ResolvedRecordingInputSelection(
            deviceUID: "usb-mic",
            deviceID: AudioDeviceID(950),
            deviceName: "USB Mic",
            usesBluetoothTransport: false
        )
        for selection in [ResolvedRecordingInputSelection.systemDefault, wired] {
            let activator = FakeAudioInputDeviceActivator()
            try AudioRecorderService.routeSelectedBluetoothInput(
                selection, activationGuard: activator, routeStabilizer: neverSettles
            )
            XCTAssertEqual(activator.activateCalls, [])
        }
    }

    /// A restart can retire the frozen capture while one of its buffers is between the mic file
    /// and the transcription audio. That buffer is silent in both, so they stay aligned.
    func testFrozenMicrophoneRestartedDuringABufferKeepsTheTranscriptionAligned() async throws {
        try await assertFrozenLoopIsRestartedAndSilenced(loopFrames: 17_760, restartsDuringLastBuffer: true)
    }

    private func assertFrozenLoopIsRestartedAndSilenced(
        loopFrames: Int,
        restartsDuringLastBuffer: Bool = false
    ) async throws {
        let sampleRate = 48_000
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ))
        let factory = DirectAudioInputCaptureFactory(format: format)
        let recordingsDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioRecorderServiceInputOnlyCaptureTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: recordingsDirectory)
        }
        let service = AudioRecorderService(
            inputActivationGuard: FakeAudioInputDeviceActivator(),
            inputCaptureFactory: factory
        )
        service.recordingsDirectoryOverride = recordingsDirectory
        service.hasMicrophonePermissionOverride = true
        service.runsMicrophoneWatchdogTimer = false
        service.microphoneDeviceIDResolver = { $0 == "usb-mic" ? AudioDeviceID(950) : nil }
        let uptime = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000_000)
        service.microphoneWatchdogUptime = { uptime.withLock { $0 } }
        func deliver(_ samples: [Float]) {
            // Each 100 ms buffer arrives when its audio ends, as from a real input.
            for start in stride(from: 0, to: samples.count, by: sampleRate / 10) {
                let chunk = Array(samples[start..<min(start + sampleRate / 10, samples.count)])
                uptime.withLock { $0 += UInt64(chunk.count) * 1_000_000_000 / UInt64(sampleRate) }
                factory.deliver(chunk)
            }
        }

        _ = try await service.startRecording(
            micEnabled: true,
            systemAudioEnabled: false,
            format: .wav,
            microphoneSelection: ResolvedRecordingInputSelection(
                deviceUID: "usb-mic",
                deviceID: AudioDeviceID(950),
                deviceName: "USB Mic",
                usesBluetoothTransport: false
            )
        )
        var noise = SpeechLikeNoise(seed: 0x1863, sampleRate: Double(sampleRate))
        let speech = (0..<(10 * sampleRate)).map { _ in noise.next() }
        deliver(speech)
        let loop = Array(speech.suffix(loopFrames))
        let repeats = (0..<(20 * sampleRate)).map { loop[$0 % loop.count] }
        if restartsDuringLastBuffer {
            deliver(Array(repeats.dropLast(sampleRate / 10)))
            let restarted = OSAllocatedUnfairLock(initialState: false)
            service.microphoneFileWriteHook = { [service] in
                guard restarted.withLock({ done in defer { done = true }; return !done }) else { return }
                service.testingCheckMicrophoneHealth()
            }
            deliver(Array(repeats.suffix(sampleRate / 10)))
        } else {
            deliver(repeats)
            service.testingCheckMicrophoneHealth()
        }
        XCTAssertEqual(factory.sessionCount, 2, "loop of \(loopFrames) frames")

        // The restarted capture delivers new audio after half a second.
        uptime.withLock { $0 += 500_000_000 }
        deliver((0..<sampleRate).map { _ in noise.next() })
        let stopped = await service.stopCapture(includeTranscriptionSamples: true)
        let micURL = try XCTUnwrap(stopped.micTempURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: micURL)
        }

        // The temp file still holds the repeats; the finished recording silences these frames.
        XCTAssertEqual(
            stopped.micSilencedFrameRanges,
            [AVAudioFramePosition(10 * sampleRate)..<AVAudioFramePosition(30 * sampleRate)],
            "loop of \(loopFrames) frames"
        )
        let micFile = try AVAudioFile(forReading: micURL)
        XCTAssertEqual(micFile.length, AVAudioFramePosition(30 * sampleRate + sampleRate / 2 + sampleRate))

        // At 16 kHz the repeats start at 160 000. They stay silent up to the restart, and so does
        // the half second before the restarted capture's audio (the converter holds back a few
        // samples at the end of the frozen stretch).
        let transcription = stopped.transcriptionSamples
        guard transcription.count > 30 * 16_000 else {
            XCTFail("The transcription audio has \(transcription.count) samples")
            return
        }
        XCTAssertEqual(Double(transcription.count), 31.5 * 16_000, accuracy: 800, "loop of \(loopFrames) frames")
        XCTAssertGreaterThan(transcription[150_000..<160_000].map(abs).max() ?? 0, 0.001)
        let firstSoundAfterRepeats = try XCTUnwrap(transcription[160_000...].firstIndex { $0 != 0 })
        XCTAssertGreaterThan(firstSoundAfterRepeats, 30 * 16_000 + 8_000 - 1_000)
        XCTAssertGreaterThan(transcription[firstSoundAfterRepeats...].map(abs).max() ?? 0, 0.001)

        let incident = await MainActor.run { service.microphoneIncident }
        XCTAssertEqual(incident?.cause, .repeatedAudio)
        XCTAssertEqual(incident?.stoppedAt ?? 0, 10, accuracy: 0.01)
        XCTAssertEqual(incident?.resumedAt ?? 0, 30.5, accuracy: 0.01)
    }
}

/// Speech-like noise: bursts and pauses that never repeat.
private struct SpeechLikeNoise {
    private var state: UInt64
    private var index = 0
    private let sampleRate: Double

    init(seed: UInt64, sampleRate: Double) {
        self.state = seed
        self.sampleRate = sampleRate
    }

    mutating func next() -> Float {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        let white = Float(state >> 40) / Float(1 << 23) - 1
        let time = Double(index) / sampleRate
        index += 1
        let envelope = 0.15 * abs(sin(2 * .pi * 2.3 * time) * sin(2 * .pi * 0.7 * time)) + 0.000_5
        return white * Float(envelope)
    }
}

/// Hands the test's buffers straight to the newest input-only capture.
private final class DirectAudioInputCaptureFactory: AudioInputCaptureFactory, @unchecked Sendable {
    private final class Session: AudioInputCaptureSession {
        func start() throws {}
        func stop() {}
    }

    /// The format of the captures that start from now on.
    var format: AVAudioFormat
    private let lock = NSLock()
    private var deliveries: [(AVAudioPCMBuffer) -> Void] = []

    var sessionCount: Int { lock.withLock { deliveries.count } }

    init(format: AVAudioFormat) {
        self.format = format
    }

    func inputOnlyCaptureFormat(deviceID: AudioDeviceID) throws -> AVAudioFormat {
        format
    }

    func validateInputOnlyDevice(deviceID: AudioDeviceID, label: String) throws {}

    func prepareInputOnlyCapture(
        deviceID: AudioDeviceID,
        label: String,
        bufferSize: AVAudioFrameCount,
        deliveryQueue: DispatchQueue?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> AudioInputCaptureSession {
        lock.withLock { deliveries.append(onBuffer) }
        return Session()
    }

    func startInputOnlyCapture(
        deviceID: AudioDeviceID,
        label: String,
        bufferSize: AVAudioFrameCount,
        deliveryQueue: DispatchQueue?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> AudioInputCaptureSession {
        try prepareInputOnlyCapture(
            deviceID: deviceID,
            label: label,
            bufferSize: bufferSize,
            deliveryQueue: deliveryQueue,
            onBuffer: onBuffer
        )
    }

    func deliver(_ samples: [Float]) {
        guard let onBuffer = lock.withLock({ deliveries.last }),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            channel[index] = sample
        }
        onBuffer(buffer)
    }
}

final class AudioOutputVolumeGuardTests: XCTestCase {
    func testInputActivationGuardRestoresPreviousDefaultInput() {
        let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: AudioDeviceID(1))
        let guardService = AudioInputDeviceActivationGuard(controller: controller)

        XCTAssertTrue(guardService.activate(deviceID: AudioDeviceID(2), reason: "test"))
        guardService.restore(reason: "test")

        XCTAssertEqual(controller.setCalls, [AudioDeviceID(2), AudioDeviceID(1)])
        XCTAssertEqual(controller.defaultInputDeviceID(), AudioDeviceID(1))
    }

    func testInputActivationGuardReferenceCountsSharedActivation() {
        let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: AudioDeviceID(1))
        let guardService = AudioInputDeviceActivationGuard(controller: controller)

        XCTAssertTrue(guardService.activate(deviceID: AudioDeviceID(2), reason: "preview-start"))
        XCTAssertTrue(guardService.activate(deviceID: AudioDeviceID(2), reason: "recording-start"))
        guardService.restore(reason: "preview-stop")

        XCTAssertEqual(controller.setCalls, [AudioDeviceID(2)])
        XCTAssertEqual(controller.defaultInputDeviceID(), AudioDeviceID(2))

        guardService.restore(reason: "recording-stop")

        XCTAssertEqual(controller.setCalls, [AudioDeviceID(2), AudioDeviceID(1)])
        XCTAssertEqual(controller.defaultInputDeviceID(), AudioDeviceID(1))
    }

    /// A restart of `coreaudiod` gives every device a new ID (#2094). The restore finds the
    /// previous input by its UID, and leaves the default alone when that input is gone.
    func testInputActivationGuardRestoresThePreviousInputUnderItsNewID() {
        for previousInputStays in [true, false] {
            let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: 40)
            controller.deviceUIDs = [40: "built-in", 61: "headset"]
            let guardService = AudioInputDeviceActivationGuard(controller: controller)
            XCTAssertTrue(guardService.activate(deviceID: 61, reason: "recorder-mic-start"))

            controller.deviceUIDs = previousInputStays ? [140: "built-in", 161: "headset"] : [161: "headset"]
            controller.defaultInputDevice = previousInputStays ? 140 : nil
            XCTAssertTrue(guardService.reactivate(deviceID: 161, reason: "recorder-mic-restart"))
            guardService.restore(reason: "recorder-mic-stop")

            XCTAssertEqual(controller.setCalls, previousInputStays ? [61, 161, 140] : [61, 161])
            XCTAssertEqual(controller.defaultInputDeviceID(), previousInputStays ? 140 : 161)
        }
    }

    func testInputActivationGuardDoesNotRestoreAfterExternalInputChange() {
        let controller = FakeAudioInputDeviceDefaultController(defaultInputDeviceID: AudioDeviceID(1))
        let guardService = AudioInputDeviceActivationGuard(controller: controller)

        XCTAssertTrue(guardService.activate(deviceID: AudioDeviceID(2), reason: "recording-start"))
        controller.defaultInputDevice = AudioDeviceID(3)
        guardService.restore(reason: "recording-stop")

        XCTAssertEqual(controller.setCalls, [AudioDeviceID(2)])
        XCTAssertEqual(controller.defaultInputDeviceID(), AudioDeviceID(3))
    }

    func testRestoreIfRaisedRestoresCurrentOutputToCapturedUserVolume() {
        let controller = FakeAudioOutputVolumeController(
            defaultDeviceID: AudioDeviceID(1),
            snapshots: [
                AudioDeviceID(1): AudioOutputVolumeSnapshot(
                    deviceID: AudioDeviceID(1),
                    deviceUID: "airpods-output",
                    deviceName: "AirPods Pro",
                    volume: 0.10
                )
            ]
        )
        let guardService = AudioOutputVolumeGuard(volumeController: controller, allowsVolumeRestoration: true)

        guardService.captureBaseline()
        controller.updateVolume(0.42, for: AudioDeviceID(1))
        guardService.restoreIfRaised(reason: "test")

        XCTAssertEqual(controller.setCalls, [
            .init(deviceID: AudioDeviceID(1), volume: 0.10)
        ])
    }

    func testRestoreIfRaisedDoesNotIncreaseLowerCurrentVolume() {
        let controller = FakeAudioOutputVolumeController(
            defaultDeviceID: AudioDeviceID(1),
            snapshots: [
                AudioDeviceID(1): AudioOutputVolumeSnapshot(
                    deviceID: AudioDeviceID(1),
                    deviceUID: "speakers",
                    deviceName: "Speakers",
                    volume: 0.50
                )
            ]
        )
        let guardService = AudioOutputVolumeGuard(volumeController: controller, allowsVolumeRestoration: true)

        guardService.captureBaseline()
        controller.updateVolume(0.20, for: AudioDeviceID(1))
        guardService.restoreIfRaised(reason: "test")

        XCTAssertTrue(controller.setCalls.isEmpty)
    }

    func testRestoreIfRaisedTargetsCurrentDefaultOutputAfterDeviceSwitch() {
        let controller = FakeAudioOutputVolumeController(
            defaultDeviceID: AudioDeviceID(1),
            snapshots: [
                AudioDeviceID(1): AudioOutputVolumeSnapshot(
                    deviceID: AudioDeviceID(1),
                    deviceUID: "airpods-output",
                    deviceName: "AirPods Pro",
                    volume: 0.12
                ),
                AudioDeviceID(2): AudioOutputVolumeSnapshot(
                    deviceID: AudioDeviceID(2),
                    deviceUID: "built-in-output",
                    deviceName: "MacBook Pro Speakers",
                    volume: 0.46
                )
            ]
        )
        let guardService = AudioOutputVolumeGuard(volumeController: controller, allowsVolumeRestoration: true)

        guardService.captureBaseline()
        controller.defaultDeviceID = AudioDeviceID(2)
        guardService.restoreIfRaised(reason: "test")

        XCTAssertEqual(controller.setCalls, [
            .init(deviceID: AudioDeviceID(2), volume: 0.12)
        ])
    }

    func testClearPreventsLaterVolumeWrites() {
        let controller = FakeAudioOutputVolumeController(
            defaultDeviceID: AudioDeviceID(1),
            snapshots: [
                AudioDeviceID(1): AudioOutputVolumeSnapshot(
                    deviceID: AudioDeviceID(1),
                    deviceUID: "airpods-output",
                    deviceName: "AirPods Pro",
                    volume: 0.10
                )
            ]
        )
        let guardService = AudioOutputVolumeGuard(volumeController: controller, allowsVolumeRestoration: true)

        guardService.captureBaseline()
        guardService.clear()
        controller.updateVolume(0.40, for: AudioDeviceID(1))
        guardService.restoreIfRaised(reason: "test")

        XCTAssertTrue(controller.setCalls.isEmpty)
    }

    func testDefaultGuardDoesNotWriteOutputVolume() {
        let controller = FakeAudioOutputVolumeController.airPods(volume: 0.10)
        let guardService = AudioOutputVolumeGuard(volumeController: controller)

        guardService.captureBaseline()
        controller.updateVolume(0.40, for: AudioDeviceID(1))
        guardService.restoreIfRaised(reason: "test")

        XCTAssertTrue(controller.setCalls.isEmpty)
    }
}

final class AudioOutputVolumeIntegrationTests: XCTestCase {
    func testStartRecordingDoesNotWriteOutputVolumeDuringAudioStart() {
        let controller = FakeAudioOutputVolumeController.airPods(volume: 0.10)
        let guardService = AudioOutputVolumeGuard(volumeController: controller)
        let service = AudioRecordingService(outputVolumeGuard: guardService)
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { _ in true }
        service.startRecordingOverride = {
            controller.updateVolume(0.40, for: AudioDeviceID(1))
        }

        XCTAssertNoThrow(try service.startRecording())

        XCTAssertTrue(controller.setCalls.isEmpty)
    }

    func testStopRecordingDoesNotWriteOutputVolume() async {
        let controller = FakeAudioOutputVolumeController.airPods(volume: 0.10)
        let guardService = AudioOutputVolumeGuard(volumeController: controller)
        let service = AudioRecordingService(outputVolumeGuard: guardService)
        service.hasMicrophonePermissionOverride = true
        service.inputAvailabilityOverride = { _ in true }
        service.startRecordingOverride = {}
        service.stopRecordingOverride = { _ in
            controller.updateVolume(0.70, for: AudioDeviceID(1))
            return []
        }

        XCTAssertNoThrow(try service.startRecording())
        controller.updateVolume(0.45, for: AudioDeviceID(1))
        _ = await service.stopRecording(policy: .immediate)

        XCTAssertTrue(controller.setCalls.isEmpty)
    }

    @MainActor
    func testStartPreviewDoesNotWriteOutputVolume() {
        let controller = FakeAudioOutputVolumeController.airPods(volume: 0.10)
        let guardService = AudioOutputVolumeGuard(volumeController: controller)
        let service = AudioDeviceService(
            initialInputDevices: [],
            monitorDeviceChanges: false,
            probeCompatibilities: false,
            outputVolumeGuard: guardService
        )
        service.hasMicrophonePermissionOverride = true
        service.startPreviewOverride = { _ in
            controller.updateVolume(0.40, for: AudioDeviceID(1))
        }

        service.startPreview()

        XCTAssertTrue(controller.setCalls.isEmpty)
    }

    @MainActor
    func testAudioDuckingUsesCurrentOutputVolumeAsBaseline() {
        let controller = FakeAudioOutputVolumeController.airPods(volume: 0.10)
        let service = AudioDuckingService(volumeController: controller)

        service.duckAudio(to: 0.20)
        service.restoreAudio()

        XCTAssertEqual(controller.setCalls.count, 2)
        XCTAssertEqual(controller.setCalls[0].deviceID, AudioDeviceID(1))
        XCTAssertEqual(controller.setCalls[0].volume, 0.02, accuracy: 0.0001)
        XCTAssertEqual(controller.setCalls[1], .init(deviceID: AudioDeviceID(1), volume: 0.10))
    }

    @MainActor
    func testAudioDuckingPreservesPreparedVolumeWhenStartupChangesOutputVolume() {
        let controller = FakeAudioOutputVolumeController.airPods(volume: 0.75)
        let service = AudioDuckingService(volumeController: controller)

        service.prepareDucking()
        XCTAssertTrue(controller.setCalls.isEmpty)
        controller.updateVolume(0, for: AudioDeviceID(1))
        service.prepareDucking()
        service.duckAudio(to: 0.20)
        service.restoreAudio()

        XCTAssertEqual(controller.setCalls.count, 2)
        XCTAssertEqual(controller.setCalls[0].volume, 0.15, accuracy: 0.0001)
        XCTAssertEqual(controller.setCalls[1].volume, 0.75)

        controller.updateVolume(0.50, for: AudioDeviceID(1))
        service.prepareDucking()
        controller.updateVolume(0, for: AudioDeviceID(1))
        service.restoreAudio()
        XCTAssertEqual(controller.setCalls.last?.volume, 0.50)
    }

    @MainActor
    func testAudioDuckingRestoresPreparedVolumeIfDuckingWriteFails() {
        let controller = FakeAudioOutputVolumeController.airPods(volume: 0.75)
        let service = AudioDuckingService(volumeController: controller)

        service.prepareDucking()
        controller.updateVolume(0, for: AudioDeviceID(1))
        controller.volumeWritesSucceed = false
        service.duckAudio(to: 0.20)
        controller.volumeWritesSucceed = true
        service.restoreAudio()

        XCTAssertEqual(controller.setCalls.last?.volume, 0.75)
        XCTAssertEqual(controller.defaultOutputSnapshot()?.volume, 0.75)
    }

    @MainActor
    func testAudioDuckingKeepsSavedVolumePairedWithItsOutputDevice() {
        for switchBeforeDucking in [true, false] {
            let controller = FakeAudioOutputVolumeController(
                defaultDeviceID: AudioDeviceID(1),
                snapshots: [
                    AudioDeviceID(1): AudioOutputVolumeSnapshot(
                        deviceID: AudioDeviceID(1),
                        deviceUID: "original-output",
                        deviceName: "Original output",
                        volume: 0.75
                    ),
                    AudioDeviceID(2): AudioOutputVolumeSnapshot(
                        deviceID: AudioDeviceID(2),
                        deviceUID: "new-output",
                        deviceName: "New output",
                        volume: 0.40
                    ),
                ]
            )
            let service = AudioDuckingService(volumeController: controller)
            let scenario = switchBeforeDucking ? "switch before ducking" : "switch after ducking"

            service.prepareDucking()
            controller.updateVolume(0, for: AudioDeviceID(1))
            if switchBeforeDucking { controller.defaultDeviceID = AudioDeviceID(2) }
            service.duckAudio(to: 0.20)
            XCTAssertEqual(controller.setCalls.count, switchBeforeDucking ? 0 : 1, scenario)
            controller.defaultDeviceID = AudioDeviceID(2)
            service.restoreAudio()

            XCTAssertEqual(controller.setCalls.last, .init(deviceID: AudioDeviceID(1), volume: 0.75), scenario)
            XCTAssertTrue(controller.setCalls.allSatisfy { $0.deviceID == AudioDeviceID(1) }, scenario)
            XCTAssertEqual(controller.defaultOutputSnapshot()?.volume, 0.40, scenario)
            controller.defaultDeviceID = AudioDeviceID(1)
            XCTAssertEqual(controller.defaultOutputSnapshot()?.volume, 0.75, scenario)
        }
    }
}

private final class FakeAudioDeviceTransportResolver: AudioDeviceTransportResolving {
    private let transports: [AudioDeviceID: UInt32]
    private let onResolve: ((AudioDeviceID) -> Void)?

    init(
        transports: [AudioDeviceID: UInt32],
        onResolve: ((AudioDeviceID) -> Void)? = nil
    ) {
        self.transports = transports
        self.onResolve = onResolve
    }

    func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        onResolve?(deviceID)
        return transports[deviceID]
    }
}

private final class FakeBluetoothInputRouteStabilizer: BluetoothInputRouteStabilizing {
    private let handler: (AudioDeviceID?, String) -> Bool

    init(handler: @escaping (AudioDeviceID?, String) -> Bool) {
        self.handler = handler
    }

    func waitForActivatedDefaultInput(deviceID: AudioDeviceID?, reason: String) -> Bool {
        handler(deviceID, reason)
    }
}

private final class CancellableBluetoothInputRouteStabilizer: BluetoothInputRouteStabilizing, @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false

    var hasEntered: Bool {
        lock.withLock { entered }
    }

    func waitForActivatedDefaultInput(deviceID: AudioDeviceID?, reason: String) -> Bool {
        false
    }

    func waitForActivatedDefaultInput(
        deviceID: AudioDeviceID?,
        reason: String,
        timeout: TimeInterval,
        shouldCancel: () -> Bool
    ) -> Bool {
        lock.withLock { entered = true }
        let deadline = Date().addingTimeInterval(timeout)
        while !shouldCancel(), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        return false
    }
}

private final class FakeAudioInputSelectionEngineValidator: AudioInputSelectionEngineValidating {
    private let handler: (AudioDeviceID?) throws -> Void

    init(handler: @escaping (AudioDeviceID?) throws -> Void) {
        self.handler = handler
    }

    func validate(preferredDeviceID: AudioDeviceID?) throws {
        try handler(preferredDeviceID)
    }
}

private func waitUntil(
    timeout: TimeInterval,
    pollInterval: Duration = .milliseconds(5),
    condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { return false }
        try? await Task.sleep(for: pollInterval)
    }
    return true
}

private final class FakeAudioInputCaptureSession: AudioInputCaptureSession, @unchecked Sendable {
    private let startError: Error?
    private let lock = NSLock()
    private var _startCalls = 0
    private var _stopCalls = 0

    var startCalls: Int { lock.withLock { _startCalls } }
    var stopCalls: Int { lock.withLock { _stopCalls } }

    init(startError: Error? = nil) {
        self.startError = startError
    }

    /// Runs in `start()`, which can block here like a CoreAudio call.
    var startHook: (() -> Void)?

    func start() throws {
        lock.withLock { _startCalls += 1 }
        startHook?()
        if let startError { throw startError }
    }

    func stop() {
        lock.withLock { _stopCalls += 1 }
    }
}

private final class FakeAudioInputCaptureFactory: AudioInputCaptureFactory, @unchecked Sendable {
    struct ValidateCall: Equatable {
        let deviceID: AudioDeviceID
        let label: String
    }

    struct StartCall: Equatable {
        let deviceID: AudioDeviceID
        let label: String
        let bufferSize: AVAudioFrameCount
    }

    private let format: AVAudioFormat
    private let lock = NSLock()
    private var _inputFormatError: Error?
    private var _validateError: Error?
    private var _startError: Error?
    private var _preparedSessionStartError: Error?
    private var _deviceErrors: [AudioDeviceID: Error] = [:]
    private var _changedInputFormat: AVAudioFormat?
    private var _prepareHook: (() -> Void)?
    private var _startCaptureHook: (() throws -> Void)?
    private var _inputFormatCalls: [AudioDeviceID] = []
    private var _validateCalls: [ValidateCall] = []
    private var _prepareCalls: [StartCall] = []
    private var _startCalls: [StartCall] = []
    private var _createdSessions: [FakeAudioInputCaptureSession] = []
    private var _bufferHandlers: [(AVAudioPCMBuffer) -> Void] = []

    /// Delivery callbacks of every created session, in creation order.
    var bufferHandlers: [(AVAudioPCMBuffer) -> Void] { lock.withLock { _bufferHandlers } }
    var inputFormat: AVAudioFormat { format }

    var inputFormatError: Error? {
        get { lock.withLock { _inputFormatError } }
        set { lock.withLock { _inputFormatError = newValue } }
    }
    var validateError: Error? {
        get { lock.withLock { _validateError } }
        set { lock.withLock { _validateError = newValue } }
    }
    var startError: Error? {
        get { lock.withLock { _startError } }
        set { lock.withLock { _startError = newValue } }
    }
    var preparedSessionStartError: Error? {
        get { lock.withLock { _preparedSessionStartError } }
        set { lock.withLock { _preparedSessionStartError = newValue } }
    }
    /// Errors thrown when preparing or starting capture for these devices only.
    var deviceErrors: [AudioDeviceID: Error] {
        get { lock.withLock { _deviceErrors } }
        set { lock.withLock { _deviceErrors = newValue } }
    }
    /// Reported instead of `format` once set, like after another app changed the sample rate.
    var changedInputFormat: AVAudioFormat? {
        get { lock.withLock { _changedInputFormat } }
        set { lock.withLock { _changedInputFormat = newValue } }
    }
    var prepareHook: (() -> Void)? {
        get { lock.withLock { _prepareHook } }
        set { lock.withLock { _prepareHook = newValue } }
    }
    /// Runs in `startInputOnlyCapture`, which can block or fail here like a CoreAudio call.
    var startCaptureHook: (() throws -> Void)? {
        get { lock.withLock { _startCaptureHook } }
        set { lock.withLock { _startCaptureHook = newValue } }
    }
    var inputFormatCalls: [AudioDeviceID] { lock.withLock { _inputFormatCalls } }
    var validateCalls: [ValidateCall] { lock.withLock { _validateCalls } }
    var prepareCalls: [StartCall] { lock.withLock { _prepareCalls } }
    var startCalls: [StartCall] { lock.withLock { _startCalls } }
    var createdSessions: [FakeAudioInputCaptureSession] { lock.withLock { _createdSessions } }

    init(format: AVAudioFormat? = nil) {
        self.format = format ?? AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 96_000,
            channels: 2,
            interleaved: false
        )!
    }

    func inputOnlyCaptureFormat(deviceID: AudioDeviceID) throws -> AVAudioFormat {
        let error = lock.withLock { () -> Error? in
            _inputFormatCalls.append(deviceID)
            return _inputFormatError
        }
        if let error { throw error }
        return changedInputFormat ?? format
    }

    func validateInputOnlyDevice(deviceID: AudioDeviceID, label: String) throws {
        let error = lock.withLock { () -> Error? in
            _validateCalls.append(.init(deviceID: deviceID, label: label))
            return _validateError
        }
        if let error { throw error }
    }

    func prepareInputOnlyCapture(
        deviceID: AudioDeviceID,
        label: String,
        bufferSize: AVAudioFrameCount,
        deliveryQueue: DispatchQueue?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> AudioInputCaptureSession {
        let configuration = lock.withLock { () -> (Error?, Error?, (() -> Void)?) in
            _prepareCalls.append(.init(deviceID: deviceID, label: label, bufferSize: bufferSize))
            return (_deviceErrors[deviceID] ?? _startError, _preparedSessionStartError, _prepareHook)
        }
        if let error = configuration.0 { throw error }
        let session = FakeAudioInputCaptureSession(startError: configuration.1)
        lock.withLock {
            _createdSessions.append(session)
            _bufferHandlers.append(onBuffer)
        }
        configuration.2?()
        return session
    }

    func startInputOnlyCapture(
        deviceID: AudioDeviceID,
        label: String,
        bufferSize: AVAudioFrameCount,
        deliveryQueue: DispatchQueue?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> AudioInputCaptureSession {
        let error = lock.withLock { () -> Error? in
            _startCalls.append(.init(deviceID: deviceID, label: label, bufferSize: bufferSize))
            return _deviceErrors[deviceID] ?? _startError
        }
        if let error { throw error }
        try startCaptureHook?()
        let session = FakeAudioInputCaptureSession()
        lock.withLock {
            _createdSessions.append(session)
            _bufferHandlers.append(onBuffer)
        }
        return session
    }
}

private final class FakeCoreAudioHALInputOperations: CoreAudioHALInputOperating, @unchecked Sendable {
    struct EnableIOCall: Equatable {
        let enabled: UInt32
        let scope: AudioUnitScope
        let element: AudioUnitElement
    }

    struct RenderCall: Equatable {
        let busNumber: UInt32
        let frameCount: UInt32
    }

    let audioUnit: AudioUnit = AudioUnit(bitPattern: 0x1)!
    var currentDeviceError: Error?
    var inputCallbackError: Error?
    var initializeError: Error?
    var startError: Error?
    var renderStatus: OSStatus = noErr
    var stopHook: (() -> Void)?
    var disposeHook: (() -> Void)?
    var renderHook: (() -> Void)?
    /// Fills the rendered channels, mimicking `AudioUnitRender` writing input samples.
    var renderDataHook: ((UnsafeMutableAudioBufferListPointer, UInt32) -> Void)?
    var reportedMaximumFramesPerSlice: UInt32?
    private(set) var enableIOCalls: [EnableIOCall] = []
    private(set) var currentDeviceCalls: [AudioDeviceID] = []
    private(set) var streamFormatCalls: [AudioStreamBasicDescription] = []
    private(set) var inputCallback: AURenderCallbackStruct?
    private(set) var initializeCalls = 0
    private(set) var startCalls = 0
    private(set) var stopCalls = 0
    private(set) var uninitializeCalls = 0
    private(set) var disposeCalls = 0
    private(set) var renderCalls: [RenderCall] = []

    func makeInputUnit() throws -> AudioUnit {
        audioUnit
    }

    func setEnableIO(
        _ enabled: UInt32,
        scope: AudioUnitScope,
        element: AudioUnitElement,
        audioUnit: AudioUnit,
        label: String
    ) throws {
        enableIOCalls.append(.init(enabled: enabled, scope: scope, element: element))
    }

    func setCurrentDevice(_ deviceID: AudioDeviceID, audioUnit: AudioUnit, label: String) throws {
        if let currentDeviceError { throw currentDeviceError }
        currentDeviceCalls.append(deviceID)
    }

    func setStreamFormat(_ streamDescription: inout AudioStreamBasicDescription, audioUnit: AudioUnit, label: String) throws {
        streamFormatCalls.append(streamDescription)
    }

    func setInputCallback(_ callback: inout AURenderCallbackStruct, audioUnit: AudioUnit, label: String) throws {
        inputCallback = callback
        if let inputCallbackError { throw inputCallbackError }
    }

    func initialize(_ audioUnit: AudioUnit, label: String) throws {
        initializeCalls += 1
        if let initializeError { throw initializeError }
    }

    func start(_ audioUnit: AudioUnit, label: String) throws {
        startCalls += 1
        if let startError { throw startError }
    }

    func stop(_ audioUnit: AudioUnit) {
        stopCalls += 1
        stopHook?()
    }

    func uninitialize(_ audioUnit: AudioUnit) {
        uninitializeCalls += 1
    }

    func dispose(_ audioUnit: AudioUnit) {
        disposeCalls += 1
        disposeHook?()
    }

    func render(
        audioUnit: AudioUnit,
        actionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        busNumber: UInt32,
        frameCount: UInt32,
        data: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        renderHook?()
        renderCalls.append(.init(busNumber: busNumber, frameCount: frameCount))
        if renderStatus == noErr {
            renderDataHook?(UnsafeMutableAudioBufferListPointer(data), frameCount)
        }
        return renderStatus
    }

    func maximumFramesPerSlice(_ audioUnit: AudioUnit) -> UInt32? {
        reportedMaximumFramesPerSlice
    }

    @discardableResult
    func invokeStoredCallback(frameCount: UInt32 = 64) -> OSStatus? {
        guard let callback = inputCallback,
              let inputProc = callback.inputProc,
              let inputProcRefCon = callback.inputProcRefCon else {
            return nil
        }
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        return inputProc(inputProcRefCon, &flags, &timestamp, 1, frameCount, nil)
    }
}

private final class RunningAudioEngine: AVAudioEngine, @unchecked Sendable {
    override var isRunning: Bool { true }
}

private final class FakeReadinessClock: @unchecked Sendable {
    var now: TimeInterval = 0
}

private final class FakeAudioInputReadinessChecker: AudioInputReadinessChecking {
    struct WaitCall: Equatable {
        let label: String
        var silentFallback: TimeInterval?
    }

    var readiness = AudioInputReadiness.signal
    private(set) var waitCalls: [WaitCall] = []

    func waitForInitialInput(
        label: String,
        deadline: TimeInterval?,
        silentFallback: TimeInterval?,
        readinessSnapshot: () -> AudioInputReadinessSnapshot?,
        isEngineRunning: (() -> Bool)?,
        shouldCancel: () -> Bool
    ) throws -> AudioInputReadiness {
        waitCalls.append(.init(label: label, silentFallback: silentFallback))
        return readiness
    }
}

private final class FakeAudioInputDeviceActivator: AudioInputDeviceActivating {
    struct ActivateCall: Equatable {
        let deviceID: AudioDeviceID
        let reason: String
    }

    var shouldActivate = true
    private let onActivate: ((ActivateCall) -> Void)?
    private(set) var activateCalls: [ActivateCall] = []
    private(set) var restoreCalls: [String] = []

    init(onActivate: ((ActivateCall) -> Void)? = nil) {
        self.onActivate = onActivate
    }

    func activate(deviceID: AudioDeviceID, reason: String) -> Bool {
        let call = ActivateCall(deviceID: deviceID, reason: reason)
        activateCalls.append(call)
        onActivate?(call)
        return shouldActivate
    }

    func reactivate(deviceID: AudioDeviceID, reason: String) -> Bool {
        activate(deviceID: deviceID, reason: reason)
    }

    func restore(reason: String) {
        restoreCalls.append(reason)
    }
}

/// Stands in for AVAudioApplication: `cached` is what `recordPermission` reports until a request,
/// `decided` is the answer macOS already has.
private final class MicrophonePermissionTestDouble: @unchecked Sendable {
    private let lock = NSLock()
    private var cached: AVAudioApplication.recordPermission
    private let decided: AVAudioApplication.recordPermission
    private var requests = 0

    init(cached: AVAudioApplication.recordPermission, decided: AVAudioApplication.recordPermission) {
        self.cached = cached
        self.decided = decided
    }

    var requestCount: Int {
        lock.withLock { requests }
    }

    var access: MicrophonePermissionAccess {
        MicrophonePermissionAccess(
            recordPermission: { [self] in lock.withLock { cached } },
            requestRecordPermission: { [self] in
                lock.withLock {
                    requests += 1
                    cached = decided
                    return decided == .granted
                }
            }
        )
    }
}

private final class FakeAudioInputDeviceDefaultController: AudioInputDeviceDefaultControlling {
    var defaultInputDevice: AudioDeviceID?
    var setSucceeds = true
    /// The UIDs of the devices that are listed; empty when the test does not need them.
    var deviceUIDs: [AudioDeviceID: String] = [:]
    private(set) var setCalls: [AudioDeviceID] = []

    init(defaultInputDeviceID: AudioDeviceID?) {
        defaultInputDevice = defaultInputDeviceID
    }

    func defaultInputDeviceID() -> AudioDeviceID? {
        defaultInputDevice
    }

    func setDefaultInputDeviceID(_ deviceID: AudioDeviceID) -> Bool {
        setCalls.append(deviceID)
        guard setSucceeds else { return false }
        defaultInputDevice = deviceID
        return true
    }

    func deviceUID(of deviceID: AudioDeviceID) -> String? {
        deviceUIDs[deviceID]
    }

    func deviceID(ofUID uid: String) -> AudioDeviceID? {
        deviceUIDs.first { $0.value == uid }?.key
    }
}

private final class FakeAudioOutputVolumeController: AudioOutputVolumeControlling {
    struct SetCall: Equatable {
        let deviceID: AudioDeviceID
        let volume: Float
    }

    var defaultDeviceID: AudioDeviceID?
    private var snapshots: [AudioDeviceID: AudioOutputVolumeSnapshot]
    private(set) var setCalls: [SetCall] = []
    var volumeWritesSucceed = true

    init(defaultDeviceID: AudioDeviceID?, snapshots: [AudioDeviceID: AudioOutputVolumeSnapshot]) {
        self.defaultDeviceID = defaultDeviceID
        self.snapshots = snapshots
    }

    static func airPods(volume: Float) -> FakeAudioOutputVolumeController {
        FakeAudioOutputVolumeController(
            defaultDeviceID: AudioDeviceID(1),
            snapshots: [
                AudioDeviceID(1): AudioOutputVolumeSnapshot(
                    deviceID: AudioDeviceID(1),
                    deviceUID: "airpods-output",
                    deviceName: "AirPods Pro",
                    volume: volume
                )
            ]
        )
    }

    func defaultOutputSnapshot() -> AudioOutputVolumeSnapshot? {
        guard let defaultDeviceID else { return nil }
        return snapshots[defaultDeviceID]
    }

    func setVolume(_ volume: Float, for deviceID: AudioDeviceID) -> Bool {
        setCalls.append(.init(deviceID: deviceID, volume: volume))
        guard volumeWritesSucceed else { return false }
        updateVolume(volume, for: deviceID)
        return true
    }

    func updateVolume(_ volume: Float, for deviceID: AudioDeviceID) {
        guard let snapshot = snapshots[deviceID] else { return }
        snapshots[deviceID] = AudioOutputVolumeSnapshot(
            deviceID: snapshot.deviceID,
            deviceUID: snapshot.deviceUID,
            deviceName: snapshot.deviceName,
            volume: volume
        )
    }
}

private final class FakeClamshellStateProvider: ClamshellStateProviding, @unchecked Sendable {
    private let lidClosed: Bool

    init(lidClosed: Bool) {
        self.lidClosed = lidClosed
    }

    func isLidClosed() -> Bool {
        lidClosed
    }
}

private final class FakeIOKitRegistry: IOKitRegistryQuerying, @unchecked Sendable {
    let returnedProperty: Any?
    private(set) var requestedServiceName: String?
    private(set) var requestedPropertyName: String?

    init(property: Any?) {
        returnedProperty = property
    }

    func property(forServiceNamed serviceName: String, named propertyName: String) -> Any? {
        requestedServiceName = serviceName
        requestedPropertyName = propertyName
        return returnedProperty
    }
}

private func copyChannels(of buffer: AVAudioPCMBuffer) -> [[Float]] {
    guard let channels = buffer.floatChannelData else { return [] }
    let frameCount = Int(buffer.frameLength)
    return (0..<Int(buffer.format.channelCount)).map { channel in
        Array(UnsafeBufferPointer(start: channels[channel], count: frameCount))
    }
}

private final class DeliveredInputSlices: @unchecked Sendable {
    private let lock = NSLock()
    private var _slices: [[[Float]]] = []

    var slices: [[[Float]]] { lock.withLock { _slices } }

    func record(_ buffer: AVAudioPCMBuffer) {
        let slice = copyChannels(of: buffer)
        lock.withLock { _slices.append(slice) }
    }
}

private final class RingConcurrencyState: @unchecked Sendable {
    struct Result {
        var acceptedSlices = 0
        var receivedSlices = 0
        var receivedFrames = 0
        var isConsistent = false
    }

    private let lock = NSLock()
    private var producerFinished = false
    private var _result = Result()

    var isProducerFinished: Bool { lock.withLock { producerFinished } }
    var result: Result { lock.withLock { _result } }

    func finishProducer(acceptedSlices: Int) {
        lock.withLock {
            _result.acceptedSlices = acceptedSlices
            producerFinished = true
        }
    }

    func finishConsumer(receivedSlices: Int, receivedFrames: Int, isConsistent: Bool) {
        lock.withLock {
            _result.receivedSlices = receivedSlices
            _result.receivedFrames = receivedFrames
            _result.isConsistent = isConsistent
        }
    }
}

/// Builds real `CoreAudioHALInputCaptureSession`s on fake HAL operations with periodic
/// delivery disabled, so tests control exactly when slices leave the ring.
private final class HALBackedAudioInputCaptureFactory: AudioInputCaptureFactory, @unchecked Sendable {
    let format: AVAudioFormat
    let operations = FakeCoreAudioHALInputOperations()
    private let lock = NSLock()
    private var sessions: [CoreAudioHALInputCaptureSession] = []
    private var sessionDeviceIDs: [AudioDeviceID] = []

    var sessionCount: Int { lock.withLock { sessions.count } }
    var deviceIDs: [AudioDeviceID] { lock.withLock { sessionDeviceIDs } }

    /// One delivery pass of the newest session, as its timer would run it.
    func deliverPendingBuffers() {
        lock.withLock { sessions.last }?.testingDeliverPendingBuffers()
    }

    init(format: AVAudioFormat) {
        self.format = format
    }

    func inputOnlyCaptureFormat(deviceID: AudioDeviceID) throws -> AVAudioFormat {
        format
    }

    func validateInputOnlyDevice(deviceID: AudioDeviceID, label: String) throws {}

    func prepareInputOnlyCapture(
        deviceID: AudioDeviceID,
        label: String,
        bufferSize: AVAudioFrameCount,
        deliveryQueue: DispatchQueue?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> AudioInputCaptureSession {
        try makeSession(
            deviceID: deviceID,
            label: label,
            bufferSize: bufferSize,
            startsImmediately: false,
            deliveryQueue: deliveryQueue,
            onBuffer: onBuffer
        )
    }

    func startInputOnlyCapture(
        deviceID: AudioDeviceID,
        label: String,
        bufferSize: AVAudioFrameCount,
        deliveryQueue: DispatchQueue?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> AudioInputCaptureSession {
        try makeSession(
            deviceID: deviceID,
            label: label,
            bufferSize: bufferSize,
            startsImmediately: true,
            deliveryQueue: deliveryQueue,
            onBuffer: onBuffer
        )
    }

    private func makeSession(
        deviceID: AudioDeviceID,
        label: String,
        bufferSize: AVAudioFrameCount,
        startsImmediately: Bool,
        deliveryQueue: DispatchQueue?,
        onBuffer: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> CoreAudioHALInputCaptureSession {
        let session = try CoreAudioHALInputCaptureSession(
            deviceID: deviceID,
            format: format,
            bufferSize: bufferSize,
            label: label,
            operations: operations,
            startsImmediately: startsImmediately,
            deliveryQueue: deliveryQueue,
            deliveryInterval: .seconds(3_600),
            firstSliceDeliveryInterval: .seconds(3_600),
            onBuffer: onBuffer
        )
        lock.withLock {
            sessions.append(session)
            sessionDeviceIDs.append(deviceID)
        }
        return session
    }
}

/// Converts like the former IO-thread path, with fresh buffers and the strongest channel
/// per slice, and keeps every frame: the output has room for `frames * 16 kHz / inputRate`
/// rounded up and is read out until the converter needs more input.
private final class PerSliceReferenceConversion {
    private final class ConsumedFlag: @unchecked Sendable {
        var value = false
    }

    private let inputFormat: AVAudioFormat
    private let monoFormat: AVAudioFormat
    private let targetFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init(inputFormat: AVAudioFormat) throws {
        self.inputFormat = inputFormat
        monoFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
            channels: 1,
            interleaved: false
        ))
        targetFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ))
        converter = try XCTUnwrap(AVAudioConverter(from: monoFormat, to: targetFormat))
    }

    static func strongestChannel(of channels: [[Float]]) -> [Float] {
        var bestChannel = 0
        var bestEnergy: Float = -1
        for (index, channel) in channels.enumerated() {
            var energy: Float = 0
            for value in channel {
                energy += value * value
            }
            if energy > bestEnergy {
                bestEnergy = energy
                bestChannel = index
            }
        }
        return channels[bestChannel]
    }

    func convert(_ channels: [[Float]]) -> [Float] {
        let mono = Self.strongestChannel(of: channels)
        guard !mono.isEmpty,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: channels.count == 1 ? inputFormat : monoFormat,
                  frameCapacity: AVAudioFrameCount(mono.count)
              ),
              let destination = buffer.floatChannelData?[0] else {
            return []
        }
        buffer.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { source in
            destination.update(from: source.baseAddress!, count: mono.count)
        }

        let frameCount = AVAudioFrameCount((Double(buffer.frameLength) * 16_000 / buffer.format.sampleRate).rounded(.up)) + 16
        guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCount) else {
            return []
        }

        let consumed = ConsumedFlag()
        var samples: [Float] = []
        while true {
            var error: NSError?
            convertedBuffer.frameLength = 0
            let status = converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
                if consumed.value {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed.value = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard error == nil else { return [] }
            if let channelData = convertedBuffer.floatChannelData?[0] {
                samples += UnsafeBufferPointer(start: channelData, count: Int(convertedBuffer.frameLength))
            }
            guard status == .haveData, convertedBuffer.frameLength == frameCount else { return samples }
        }
    }
}

/// Deterministic multichannel audio whose loudest channel rotates from slice to slice.
private func makeSyntheticInputSlice(
    channelCount: Int,
    frameCount: Int,
    sliceIndex: Int,
    startFrame: Int
) -> [[Float]] {
    (0..<channelCount).map { channel in
        let amplitude: Float = (sliceIndex + channel) % channelCount == 0 ? 0.6 : 0.15
        let step = 0.031 * Float(channel + 1)
        return (0..<frameCount).map { frame in
            amplitude * sin(Float(startFrame + frame) * step)
        }
    }
}

private func makeSequentialRingSlice(channelCount: Int, frameCount: Int, nextValue: inout Float) -> [[Float]] {
    (0..<channelCount).map { _ in
        (0..<frameCount).map { _ in
            nextValue += 1
            return nextValue
        }
    }
}

private func fillRenderedChannels(_ buffers: UnsafeMutableAudioBufferListPointer, with channels: [[Float]]) {
    for (index, channel) in channels.enumerated() where index < buffers.count {
        guard let data = buffers[index].mData?.assumingMemoryBound(to: Float.self) else { continue }
        channel.withUnsafeBufferPointer { source in
            data.update(from: source.baseAddress!, count: channel.count)
        }
    }
}

private func fill(_ buffer: AVAudioPCMBuffer, with channels: [[Float]]) throws {
    let frameCount = channels.first?.count ?? 0
    let channelData = try XCTUnwrap(buffer.floatChannelData)
    buffer.frameLength = AVAudioFrameCount(frameCount)
    if buffer.format.isInterleaved {
        let channelCount = channels.count
        for frame in 0..<frameCount {
            for channel in 0..<channelCount {
                channelData[0][frame * channelCount + channel] = channels[channel][frame]
            }
        }
    } else {
        for (index, channel) in channels.enumerated() {
            for frame in 0..<frameCount {
                channelData[index][frame] = channel[frame]
            }
        }
    }
}

private extension XCTestCase {
    func turnOffMicrophonePrerollForThisTest() {
        let key = UserDefaultsKeys.microphonePrerollEnabled
        let original = UserDefaults.standard.object(forKey: key) as? Bool
        UserDefaults.standard.set(false, forKey: key)
        addTeardownBlock {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }
}
