import Foundation
import Accelerate
@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import AppKit
import Combine
import os

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "AudioRecordingService")

/// Transports whose input may be set up ahead of a dictation without starting capture.
///
/// Bluetooth has its own opt-in, because setting it up changes the audio route. An aggregate can
/// contain a Bluetooth device, and network and Continuity inputs belong to another device, so
/// those stay on the cold start.
enum IdleInputPreparationTransportPolicy {
    static func allows(_ transport: UInt32?) -> Bool {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn,
             kAudioDeviceTransportTypeUSB,
             kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypePCI,
             kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypeHDMI,
             kAudioDeviceTransportTypeDisplayPort:
            return true
        default:
            return false
        }
    }
}

/// Automatic input selection, which records the system default input through AVAudioEngine.
enum DefaultRecordingInputPreparationPolicy {
    static func isEligible(
        hasMicrophonePermission: Bool,
        selectedDeviceID: AudioDeviceID?,
        hasExplicitDeviceSelection: Bool,
        usesBluetoothTransport: Bool,
        defaultInputDeviceID: AudioDeviceID?,
        defaultInputTransport: UInt32?
    ) -> Bool {
        hasMicrophonePermission
            && selectedDeviceID == nil
            && !hasExplicitDeviceSelection
            && !usesBluetoothTransport
            && defaultInputDeviceID != nil
            && IdleInputPreparationTransportPolicy.allows(defaultInputTransport)
    }
}

/// While a call app such as FaceTime or Google Meet uses the built-in MacBook microphone, its
/// default route reports 3 channels and only captures cleanly with voice processing (#755).
/// macOS ducks every other app's audio, including the call, while a voice-processing input
/// exists, so such an input is only set up for an actual recording and never kept prepared.
enum BuiltInVoiceProcessingPolicy {
    static func isRequired(
        selectedDeviceID: AudioDeviceID?,
        engineDeviceID: AudioDeviceID?,
        inputChannelCount: AVAudioChannelCount,
        defaultInputUsesBuiltInTransport: Bool?,
        unknownTransportCountsAsBuiltIn: Bool = false
    ) -> Bool {
        selectedDeviceID == nil
            && engineDeviceID == nil
            && inputChannelCount == 3
            && (defaultInputUsesBuiltInTransport ?? unknownTransportCountsAsBuiltIn)
    }
}

/// An input selected in Settings or through the priority list, which records through the
/// input-only HAL session.
enum SelectedRecordingInputPreparationPolicy {
    static func isEligible(
        hasMicrophonePermission: Bool,
        selectedDeviceID: AudioDeviceID?,
        hasExplicitDeviceSelection: Bool,
        usesBluetoothTransport: Bool,
        selectedInputTransport: UInt32?
    ) -> Bool {
        hasMicrophonePermission
            && selectedDeviceID != nil
            && hasExplicitDeviceSelection
            && !usesBluetoothTransport
            && IdleInputPreparationTransportPolicy.allows(selectedInputTransport)
    }
}

/// Eligibility of an explicitly selected, non-Bluetooth input for the always-running
/// microphone pre-roll. Any transport qualifies (USB, virtual, aggregate, ...) because these
/// inputs are captured through the input-only HAL session. The system default built-in
/// microphone uses `DefaultRecordingInputPreparationPolicy` plus the same preference.
enum MicrophonePrerollInputPolicy {
    static func isEligibleForExplicitInput(
        hasMicrophonePermission: Bool,
        isEnabled: Bool,
        selectedDeviceID: AudioDeviceID?,
        hasExplicitDeviceSelection: Bool,
        usesBluetoothTransport: Bool
    ) -> Bool {
        hasMicrophonePermission
            && isEnabled
            && selectedDeviceID != nil
            && hasExplicitDeviceSelection
            && !usesBluetoothTransport
    }
}

extension MicrophonePrerollInputPolicy {
    /// Automatic input selection (no explicit device) whose system default input is a
    /// non-built-in, non-Bluetooth device such as USB, virtual, or aggregate. The built-in
    /// default keeps using the engine path and Bluetooth stays excluded.
    static func isEligibleForSystemDefaultInput(
        hasMicrophonePermission: Bool,
        isEnabled: Bool,
        selectedDeviceID: AudioDeviceID?,
        hasExplicitDeviceSelection: Bool,
        usesBluetoothTransport: Bool,
        defaultInputDeviceID: AudioDeviceID?,
        defaultInputTransport: UInt32?
    ) -> Bool {
        guard hasMicrophonePermission,
              isEnabled,
              selectedDeviceID == nil,
              !hasExplicitDeviceSelection,
              !usesBluetoothTransport,
              defaultInputDeviceID != nil,
              let defaultInputTransport else {
            return false
        }
        return !AudioDeviceService.isBuiltInTransportType(defaultInputTransport)
            && !AudioDeviceService.isBluetoothTransportType(defaultInputTransport)
    }
}

/// The AVAudioApplication calls that read and request the microphone permission.
struct MicrophonePermissionAccess: Sendable {
    var recordPermission: @Sendable () -> AVAudioApplication.recordPermission
    var requestRecordPermission: @Sendable () async -> Bool

    static let system = MicrophonePermissionAccess(
        recordPermission: { AVAudioApplication.shared.recordPermission },
        requestRecordPermission: { await AVAudioApplication.requestRecordPermission() }
    )
}

enum BluetoothRecordingInputPreparationPolicy {
    static func isEligible(
        hasMicrophonePermission: Bool,
        isEnabled: Bool,
        selectedDeviceID: AudioDeviceID?,
        usesBluetoothTransport: Bool
    ) -> Bool {
        hasMicrophonePermission
            && isEnabled
            && selectedDeviceID != nil
            && usesBluetoothTransport
    }
}

/// How dictation raises the microphone level before metering, live preview and transcription.
enum MicrophoneGainMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// The input is passed through unchanged.
    case off
    /// Whisper Mode: an automatic gain control that lifts quiet speech toward a target level.
    case automatic
    /// A fixed gain in decibels, like an input volume slider, with peak protection.
    case manual

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:
            localizedAppText("Off", de: "Aus", es: "Desactivado")
        case .automatic:
            localizedAppText(
                "Automatic (Whisper Mode)",
                de: "Automatisch (Whisper-Modus)",
                es: "Automático (modo Whisper)",
                ru: "Авто (режим шёпота)"
            )
        case .manual:
            localizedAppText("Manual", de: "Manuell", es: "Manual")
        }
    }
}

/// The effective microphone gain for one recording: a mode plus the manual gain in decibels.
struct MicrophoneGainSetting: Equatable, Sendable {
    static let manualGainRangeDB: ClosedRange<Double> = 0...20
    static let defaultManualGainDB: Double = 6

    static let off = MicrophoneGainSetting(mode: .off)
    static let automatic = MicrophoneGainSetting(mode: .automatic)

    static func manual(gainDB: Double) -> MicrophoneGainSetting {
        MicrophoneGainSetting(mode: .manual, manualGainDB: gainDB)
    }

    var mode: MicrophoneGainMode
    var manualGainDB: Double

    init(mode: MicrophoneGainMode, manualGainDB: Double = MicrophoneGainSetting.defaultManualGainDB) {
        self.mode = mode
        self.manualGainDB = Self.clampedGainDB(manualGainDB)
    }

    static func clampedGainDB(_ gainDB: Double) -> Double {
        guard gainDB.isFinite else { return defaultManualGainDB }
        return min(max(gainDB, manualGainRangeDB.lowerBound), manualGainRangeDB.upperBound)
    }

    /// The linear factor for the manual gain, e.g. about 2 for +6 dB and 4 for +12 dB.
    var manualLinearGain: Float {
        Float(pow(10, manualGainDB / 20))
    }

    static func formattedGainDB(_ gainDB: Double) -> String {
        let rounded = Int(clampedGainDB(gainDB).rounded())
        return rounded == 0 ? "0 dB" : "+\(rounded) dB"
    }
}

struct MicrophoneBoostProcessingResult {
    let samples: [Float]
    let inputRMS: Float
    let outputRMS: Float
    let gain: Float
}

final class MicrophoneBoostProcessor: @unchecked Sendable {
    static let targetRMS: Float = 0.1
    static let maximumGain: Float = 20
    static let minimumGain: Float = 1
    static let activationRMS: Float = 0.0015
    static let peakCeiling: Float = 0.96

    private static let gainAttack: Float = 0.45
    private static let gainRelease: Float = 0.06
    private static let peakDecay: Float = 0.95
    private static let limiterKnee: Float = 0.8
    private static let limiterCeiling: Float = 0.98

    private struct State {
        var gain: Float = 1
        var recentPeak: Float = 0
        /// The mode the gain state belongs to, so switching modes starts from a clean state.
        var mode: MicrophoneGainMode = .off
        /// The manual gain the state was set up for; a new slider value applies at once.
        var manualTarget: Float = 1
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    func reset() {
        stateLock.withLock { state in
            state = State()
        }
    }

    func process(_ samples: [Float], gain setting: MicrophoneGainSetting) -> MicrophoneBoostProcessingResult {
        var processedSamples = samples
        let levels = processInPlace(&processedSamples, gain: setting)
        return MicrophoneBoostProcessingResult(
            samples: processedSamples,
            inputRMS: levels.inputRMS,
            outputRMS: levels.outputRMS,
            gain: levels.gain
        )
    }

    /// Applies the gain to `samples` in place so the capture path does not copy each buffer.
    func processInPlace(
        _ samples: inout [Float],
        gain setting: MicrophoneGainSetting
    ) -> (inputRMS: Float, outputRMS: Float, gain: Float) {
        guard !samples.isEmpty else {
            return (inputRMS: 0, outputRMS: 0, gain: 1)
        }

        let inputRMS = Self.rms(samples)
        let gain: Float
        switch setting.mode {
        case .off:
            reset()
            return (inputRMS: inputRMS, outputRMS: inputRMS, gain: 1)
        case .automatic:
            gain = automaticGain(inputRMS: inputRMS, inputPeak: Self.peak(samples))
        case .manual:
            gain = manualGain(target: setting.manualLinearGain, inputPeak: Self.peak(samples))
        }

        // Automatic gain never drops below 1; a manual boost may, while its limiter
        // attenuates a buffer that is already louder than the ceiling.
        guard gain != 1 else {
            return (inputRMS: inputRMS, outputRMS: inputRMS, gain: 1)
        }

        Self.applyGain(gain, to: &samples)
        return (inputRMS: inputRMS, outputRMS: Self.rms(samples), gain: gain)
    }

    private func automaticGain(inputRMS: Float, inputPeak: Float) -> Float {
        stateLock.withLock { state -> Float in
            if state.mode != .automatic {
                state = State(mode: .automatic)
            }
            state.recentPeak = max(inputPeak, state.recentPeak * Self.peakDecay)

            // Hold the current gain through near-silence instead of normalizing each
            // quiet buffer independently. This avoids pumping the room noise between words.
            guard inputRMS >= Self.activationRMS else {
                return state.gain
            }

            var desiredGain = min(
                max(Self.targetRMS / inputRMS, Self.minimumGain),
                Self.maximumGain
            )
            if state.recentPeak > 0 {
                desiredGain = min(desiredGain, Self.peakCeiling / state.recentPeak)
            }

            let smoothing = desiredGain > state.gain ? Self.gainAttack : Self.gainRelease
            state.gain += (desiredGain - state.gain) * smoothing

            // Peak protection is immediate even when the normal gain release is gentle.
            if inputPeak > 0 {
                state.gain = min(state.gain, Self.peakCeiling / inputPeak)
            }
            state.gain = min(max(state.gain, Self.minimumGain), Self.maximumGain)
            return state.gain
        }
    }

    /// A fixed gain with a peak limiter: a loud buffer lowers the gain at once so it stays
    /// below the ceiling, and the gain then recovers gently toward the chosen value.
    private func manualGain(target: Float, inputPeak: Float) -> Float {
        let target = min(max(target, Self.minimumGain), Self.maximumGain)
        // 0 dB passes the input through unchanged, as before the gain picker. Clear the
        // limiter state so a later boost starts at its full value.
        guard target > Self.minimumGain else {
            reset()
            return Self.minimumGain
        }
        return stateLock.withLock { state -> Float in
            if state.mode != .manual || state.manualTarget != target {
                state = State(gain: target, mode: .manual, manualTarget: target)
            }

            var allowedGain = target
            if inputPeak > 0 {
                allowedGain = min(allowedGain, Self.peakCeiling / inputPeak)
            }

            if allowedGain < state.gain {
                state.gain = allowedGain
            } else {
                state.gain += (allowedGain - state.gain) * Self.gainRelease
            }
            state.gain = min(max(state.gain, 0), target)
            return state.gain
        }
    }

    /// Equivalent to `samples.map { softLimited($0 * gain) }` without a new allocation.
    private static func applyGain(_ gain: Float, to samples: inout [Float]) {
        samples.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            let count = vDSP_Length(buffer.count)
            var gain = gain
            vDSP_vsmul(baseAddress, 1, &gain, baseAddress, 1, count)

            var peak: Float = 0
            vDSP_maxmgv(baseAddress, 1, &peak, count)
            guard peak > limiterKnee else { return }
            for index in buffer.indices {
                buffer[index] = softLimited(buffer[index])
            }
        }
    }

    private static func softLimited(_ sample: Float) -> Float {
        let magnitude = abs(sample)
        guard magnitude > limiterKnee else { return sample }

        let normalizedExcess = (magnitude - limiterKnee) / (limiterCeiling - limiterKnee)
        let limitedMagnitude = limiterKnee + (limiterCeiling - limiterKnee) * tanh(normalizedExcess)
        return sample < 0 ? -limitedMagnitude : limitedMagnitude
    }

    private static func rms(_ samples: [Float]) -> Float {
        sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }

    private static func peak(_ samples: [Float]) -> Float {
        samples.reduce(Float.zero) { max($0, abs($1)) }
    }
}

/// Converts input-only HAL capture slices to mono samples at the target rate on the
/// delivery queue. The strongest channel is selected per slice, as on the former
/// render-thread path. Only the output buffer is reused; input buffers must stay untouched
/// because the converter may read them again.
final class AudioInputSliceConverter {
    private final class PendingInput: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?
    }

    /// Extra output room for the converter's varying frame count per slice.
    static let headroomFrames: AVAudioFrameCount = 16

    private let converter: AVAudioConverter
    private let targetFormat: AVAudioFormat
    private var convertedBuffer: AVAudioPCMBuffer?
    /// The mono buffer of the previous slice, released by the next one. See `convert(_:)`.
    private var previousInput: AVAudioPCMBuffer?

    init?(inputFormat: AVAudioFormat, targetSampleRate: Double) {
        guard let monoFormat = AudioInputBufferNormalizer.monoFloatFormat(for: inputFormat),
              let targetFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: targetSampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let converter = AVAudioConverter(from: monoFormat, to: targetFormat) else {
            return nil
        }
        self.converter = converter
        self.targetFormat = targetFormat
    }

    /// Returns the converted samples for one slice. `buffer` must not be modified afterwards.
    ///
    /// The slice's mono buffer stays referenced until the next slice. It is allocated per
    /// slice, and freed right after its conversion it was often the last buffer on its
    /// allocator page, so the page went back to the system on every slice, which cost more
    /// than the conversion itself.
    func convert(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        guard let monoBuffer = AudioInputBufferNormalizer.monoFloatBuffer(from: buffer),
              monoBuffer.frameLength > 0,
              let outputBuffer = reusableConvertedBuffer(frameCapacity: Self.outputCapacity(
                  for: monoBuffer,
                  targetSampleRate: targetFormat.sampleRate
              )) else {
            return nil
        }
        previousInput = monoBuffer
        return Self.convert(monoBuffer, with: converter, into: outputBuffer)
    }

    /// Room for a slice's frames at the target rate, rounded up, plus `headroomFrames`.
    ///
    /// With room for the count rounded down, every slice lost the fraction of a frame left
    /// over: 0.4 % of the audio at 48 kHz in 512-frame slices.
    static func outputCapacity(for buffer: AVAudioPCMBuffer, targetSampleRate: Double) -> AVAudioFrameCount {
        AVAudioFrameCount(
            (Double(buffer.frameLength) * targetSampleRate / buffer.format.sampleRate).rounded(.up)
        ) + headroomFrames
    }

    /// Offers `input` to `converter` once and collects all it emits for it. A full output
    /// buffer can leave converted frames behind, so it is read out and filled again until
    /// the converter asks for more input. Nil on a conversion error or without output.
    static func convert(
        _ input: AVAudioPCMBuffer,
        with converter: AVAudioConverter,
        into output: AVAudioPCMBuffer
    ) -> [Float]? {
        let pendingInput = PendingInput()
        pendingInput.buffer = input
        var samples: [Float] = []
        while true {
            output.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { [pendingInput] _, outStatus in
                guard let input = pendingInput.buffer else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                pendingInput.buffer = nil
                outStatus.pointee = .haveData
                return input
            }
            guard error == nil else { return nil }
            if output.frameLength > 0, let channelData = output.floatChannelData?[0] {
                samples.append(contentsOf: UnsafeBufferPointer(start: channelData, count: Int(output.frameLength)))
            }
            guard status == .haveData, output.frameLength == output.frameCapacity else { break }
        }
        return samples.isEmpty ? nil : samples
    }

    /// The capacity only changes with the slice size.
    private func reusableConvertedBuffer(frameCapacity: AVAudioFrameCount) -> AVAudioPCMBuffer? {
        if let convertedBuffer, convertedBuffer.frameCapacity == frameCapacity {
            return convertedBuffer
        }
        let buffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: frameCapacity)
        convertedBuffer = buffer
        return buffer
    }
}

/// Captures microphone audio via AVAudioEngine and converts to 16kHz mono Float32 samples.
final class AudioRecordingService: ObservableObject, @unchecked Sendable {
    private let recoveryNotificationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.typewhisper.audio-recovery.notifications"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    /// Audio kept recording after the user released or pressed the shortcut, so the end of
    /// the last word that is still on its way through the input is not cut off (#1896).
    struct ReleaseTail: Equatable {
        /// The tail a hotkey stop gets: at most 350 ms, ending early after 150 ms of quiet.
        static let hotkeyStop = ReleaseTail(
            maxDuration: 0.35,
            quietDuration: 0.15,
            minimumRecordingDuration: 0.3
        )

        /// The longest the tail records, counted from the stop request.
        var maxDuration: TimeInterval
        /// The tail ends as soon as this much audio at the end of the recording is quiet.
        var quietDuration: TimeInterval
        /// Shorter recordings get no tail, so a quick tap of the shortcut keeps the
        /// short-speech handling of #157 and is still discarded as too short.
        var minimumRecordingDuration: TimeInterval

        var quietSampleCount: Int {
            max(1, Int((quietDuration * AudioRecordingService.targetSampleRate).rounded()))
        }

        func appliesToRecording(bufferedDuration: TimeInterval) -> Bool {
            bufferedDuration >= minimumRecordingDuration
        }

        /// The quiet window is judged in 50 ms frames, so speech at its end is never averaged
        /// away by the quiet before it.
        static let quietFrameSampleCount = Int(AudioRecordingService.targetSampleRate) / 20

        /// How far above the quietest buffer of the recording the unboosted input still counts
        /// as speech while a microphone gain is on.
        static let noiseFloorFactor: Float = 2

        /// The floor the unboosted input is judged against while a microphone gain is on.
        /// Judged after the gain, the speech floor meant `speechRMSFloor / gain` for the input,
        /// and the boosted room noise crossed it: with +12 dB almost every tail ran its full
        /// length. The floor now sits `noiseFloorFactor` above the room noise of the recording,
        /// but never above the floor without a gain, so the tail never ends sooner than for the
        /// same input without the gain, and never below the floor after the gain, so it never
        /// ends later than before.
        static func unboostedSpeechFloor(gain: Float, noiseFloorRMS: Float?) -> Float {
            let floor = DictationSpeechActivity.speechRMSFloor
            let floorAfterGain = floor / max(gain, 1)
            guard let noiseFloorRMS else { return floorAfterGain }
            return min(floor, max(floorAfterGain, noiseFloorFactor * noiseFloorRMS))
        }

        /// True once every 50 ms frame in the last `quietDuration` of the recording stays below
        /// `speechFloor`, by default the floor the live preview and the silence stop use.
        func isSettled(
            trailingSamples: ArraySlice<Float>,
            speechFloor: Float = DictationSpeechActivity.speechRMSFloor
        ) -> Bool {
            guard trailingSamples.count >= quietSampleCount else { return false }
            let window = trailingSamples.suffix(quietSampleCount)
            var frameStart = window.startIndex
            while frameStart < window.endIndex {
                let frameEnd = min(frameStart + Self.quietFrameSampleCount, window.endIndex)
                let frame = window[frameStart..<frameEnd]
                let rms = sqrt(frame.reduce(Float(0)) { $0 + $1 * $1 } / Float(frame.count))
                if rms >= speechFloor { return false }
                frameStart = frameEnd
            }
            return true
        }
    }

    /// The input of the recording before the microphone gain, kept while a gain is on so the
    /// release tail can judge it against `ReleaseTail.unboostedSpeechFloor`.
    struct UnboostedInput {
        /// More than the quiet window of the release tail.
        static let trailingCapacity = Int(AudioRecordingService.targetSampleRate) / 4
        /// Buffers this quiet are digital silence, such as from an input that is still starting,
        /// and say nothing about the room.
        static let digitalSilenceRMS: Float = 0.00001

        private(set) var trailingSamples: [Float] = []
        /// The quietest buffer of the recording so far.
        private(set) var noiseFloorRMS: Float?
        /// The gain applied to the latest buffer.
        private(set) var gain: Float = 1

        mutating func append(_ samples: [Float], inputRMS: Float, gain: Float) {
            trailingSamples.append(contentsOf: samples)
            if trailingSamples.count > 2 * Self.trailingCapacity {
                trailingSamples.removeFirst(trailingSamples.count - Self.trailingCapacity)
            }
            if inputRMS > Self.digitalSilenceRMS {
                noiseFloorRMS = min(noiseFloorRMS ?? inputRMS, inputRMS)
            }
            self.gain = gain
        }

        /// The newest `count` samples and the floor to judge them against; nil when fewer were
        /// kept, as without a gain.
        func releaseTailInput(count: Int) -> (samples: ArraySlice<Float>, speechFloor: Float)? {
            guard trailingSamples.count >= count else { return nil }
            return (
                trailingSamples.suffix(count),
                ReleaseTail.unboostedSpeechFloor(gain: gain, noiseFloorRMS: noiseFloorRMS)
            )
        }
    }

    enum ReleaseTailOutcome: Equatable {
        /// The policy asked for no tail.
        case notRequested
        /// The recording was too short for a tail.
        case skippedShortRecording
        /// The end of the recording was quiet, so the tail ended early.
        case settled(duration: TimeInterval)
        /// The tail ran for its full length.
        case reachedMaxDuration(duration: TimeInterval)
        /// The stop was cancelled during the tail, for example with Escape.
        case cancelled(duration: TimeInterval)

        var duration: TimeInterval {
            switch self {
            case .notRequested, .skippedShortRecording:
                0
            case .settled(let duration), .reachedMaxDuration(let duration), .cancelled(let duration):
                duration
            }
        }

        var logDescription: String {
            switch self {
            case .notRequested:
                "none"
            case .skippedShortRecording:
                "skipped-short"
            case .settled(let duration):
                String(format: "settled(%.0fms)", duration * 1000)
            case .reachedMaxDuration(let duration):
                String(format: "max(%.0fms)", duration * 1000)
            case .cancelled(let duration):
                String(format: "cancelled(%.0fms)", duration * 1000)
            }
        }
    }

    enum StopPolicy {
        case immediate
        case finalizeShortSpeech(
            minBufferedDuration: TimeInterval = 0.05,
            maxExtraCapture: TimeInterval = 0.06,
            pollInterval: TimeInterval = 0.01,
            releaseTail: ReleaseTail? = nil
        )

        var logDescription: String {
            switch self {
            case .immediate:
                "immediate"
            case .finalizeShortSpeech(let minBufferedDuration, let maxExtraCapture, let pollInterval, let releaseTail):
                if let releaseTail {
                    String(
                        format: "finalizeShortSpeech(min=%.3f,max=%.3f,poll=%.3f,tail=%.3f,quiet=%.3f)",
                        minBufferedDuration,
                        maxExtraCapture,
                        pollInterval,
                        releaseTail.maxDuration,
                        releaseTail.quietDuration
                    )
                } else {
                    String(
                        format: "finalizeShortSpeech(min=%.3f,max=%.3f,poll=%.3f)",
                        minBufferedDuration,
                        maxExtraCapture,
                        pollInterval
                    )
                }
            }
        }

        func shouldApplyGracePeriod(bufferedDuration: TimeInterval) -> Bool {
            switch self {
            case .immediate:
                false
            case .finalizeShortSpeech(let minBufferedDuration, _, _, _):
                bufferedDuration < minBufferedDuration
            }
        }

        var releaseTail: ReleaseTail? {
            switch self {
            case .immediate:
                nil
            case .finalizeShortSpeech(_, _, _, let releaseTail):
                releaseTail
            }
        }
    }

    enum BluetoothStopBehavior: Equatable {
        case keepPrepared
        case release
    }

    enum AudioRecordingError: LocalizedError {
        case microphonePermissionDenied
        case noMicrophoneDetected
        case selectedInputDeviceUnavailable
        case selectedInputDeviceIncompatible(AudioInputDeviceCompatibilityIssue)
        case audioRoutingConflict
        case engineStartFailed(String)
        case noAudioData

        var errorDescription: String? {
            switch self {
            case .microphonePermissionDenied:
                "Microphone permission denied. Please grant access in System Settings."
            case .noMicrophoneDetected:
                String(localized: "No mic detected.")
            case .selectedInputDeviceUnavailable:
                SelectedInputDeviceError.unavailable.errorDescription
            case .selectedInputDeviceIncompatible(let issue):
                SelectedInputDeviceError.incompatible(issue).errorDescription
            case .audioRoutingConflict:
                localizedAppText(
                    "The selected microphone conflicts with your current audio routing. Disconnect Bluetooth or choose a different input.",
                    de: "Das ausgewählte Mikrofon kollidiert mit deiner aktuellen Audio-Route. Trenne Bluetooth oder wähle ein anderes Eingabegerät."
                )
            case .engineStartFailed(let detail):
                "Failed to start audio engine: \(detail)"
            case .noAudioData:
                "No audio data was recorded."
            }
        }
    }

    @Published private(set) var isRecording = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var rawAudioLevel: Float = 0
    /// Set when the recovery coordinator gives up (e.g. burst circuit breaker
    /// trips). The view model observes this and surfaces the error to the UI,
    /// tears down the session, and resumes any paused media / restores ducking.
    /// Reset to nil at the start of each `startRecording`.
    @Published private(set) var recoveryError: AudioRecordingError?
    @Published private(set) var recoverableRecordingURLs: [URL]
    @Published private(set) var recoverableRecordingURL: URL?
    var hasMicrophonePermissionOverride: Bool?
    /// Replaced in tests, which must never ask macOS for the microphone.
    var microphonePermissionAccess: MicrophonePermissionAccess = .system
    var inputAvailabilityOverride: ((AudioDeviceID?) -> Bool)?
    var startRecordingOverride: (() throws -> Void)?
    var stopRecordingOverride: ((StopPolicy) async -> [Float])?
#if DEBUG
    private(set) var testingLastBluetoothStopBehavior: BluetoothStopBehavior?
#endif
    var engineTeardownOverride: ((AVAudioEngine) -> Void)?
    /// Replaces binding an idle engine to its input device, so tests never touch real hardware.
    var pinnedInputDeviceBindingOverride: ((AudioDeviceID) throws -> Void)?
    /// Replaces setting up and starting an engine, so tests never touch real hardware.
    var engineStartOverride: ((AVAudioEngine) throws -> Void)?
    var startTimeouts = AudioInputStartTimeouts()
    /// Looks up the current CoreAudio ID of an input by its UID.
    var selectedInputDeviceIDResolver: (String) -> AudioDeviceID? = {
        AudioDeviceService.audioDeviceID(fromUID: $0)
    }
    /// Called on the main queue with the uptime at which the first audio buffer arrived.
    var onFirstRecordingAudioBuffer: ((UInt64) -> Void)?

    /// CoreAudio device ID to use for recording. nil = system default input.
    var selectedDeviceID: AudioDeviceID? {
        get { configLock.withLock { _selectedDeviceID } }
        set {
            let changed = configLock.withLock { () -> Bool in
                guard _selectedDeviceID != newValue else { return false }
                _selectedDeviceID = newValue
                _selectedDeviceUID = nil
                _selectedInputDeviceName = nil
                return true
            }
            if changed { invalidatePreparedRecordingInputs(reason: "selected-device-changed") }
        }
    }
    var hasExplicitDeviceSelection: Bool {
        get { configLock.withLock { _hasExplicitDeviceSelection } }
        set {
            let changed = configLock.withLock { () -> Bool in
                guard _hasExplicitDeviceSelection != newValue else { return false }
                _hasExplicitDeviceSelection = newValue
                return true
            }
            if changed { invalidatePreparedRecordingInputs(reason: "input-selection-mode-changed") }
        }
    }
    var selectedInputDeviceUsesBluetoothTransport: Bool {
        get { configLock.withLock { _selectedInputDeviceUsesBluetoothTransport } }
        set {
            let changed = configLock.withLock { () -> Bool in
                guard _selectedInputDeviceUsesBluetoothTransport != newValue else { return false }
                _selectedInputDeviceUsesBluetoothTransport = newValue
                return true
            }
            if changed { invalidatePreparedRecordingInputs(reason: "input-transport-changed") }
        }
    }
    var microphoneGain: MicrophoneGainSetting {
        get { microphoneGainLock.withLock { $0 } }
        set { microphoneGainLock.withLock { $0 = newValue } }
    }
    private var _selectedDeviceID: AudioDeviceID?
    /// UID of the explicitly selected input, used to find its current ID when the configured
    /// one stopped working, for example after a `coreaudiod` restart (#2094).
    private var _selectedDeviceUID: String?
    private var _hasExplicitDeviceSelection = false
    private var _selectedInputDeviceUsesBluetoothTransport = false
    private var _selectedInputDeviceName: String?

    private struct StartupConfigurationChangeGuard {
        let engineID: ObjectIdentifier
        let expectedSampleRate: Double
        let expectedChannelCount: AVAudioChannelCount

        init(engine: AVAudioEngine, expectedTapFormat: AVAudioFormat) {
            engineID = ObjectIdentifier(engine)
            expectedSampleRate = expectedTapFormat.sampleRate
            expectedChannelCount = expectedTapFormat.channelCount
        }

        func matches(_ liveFormat: AVAudioFormat) -> Bool {
            liveFormat.sampleRate == expectedSampleRate && liveFormat.channelCount == expectedChannelCount
        }
    }

    /// The device of an input that is set up ahead. Its key is looked up at that time, because a
    /// device that was unplugged since has no UID anymore.
    private struct PreparedInputID {
        let deviceID: AudioDeviceID
        let preparationKey: String
    }

    private struct PreparedDefaultInput {
        let engine: AVAudioEngine
        let input: PreparedInputID
        let tapFormat: AVAudioFormat
        /// True when the engine is already running and feeding the pre-roll ring buffer.
        var isStreaming = false
        var defaultInputDeviceID: AudioDeviceID { input.deviceID }
    }

    private struct PreparedInputOnlyCapture {
        let session: AudioInputCaptureSession
        let input: PreparedInputID
        /// The input format an idle session was set up with. A running one is not checked.
        var format: AVAudioFormat?
        /// True when the session is already running and feeding the pre-roll ring buffer.
        var isStreaming = false
        var deviceID: AudioDeviceID { input.deviceID }
    }

    private struct PrerollLifecycleState {
        /// Tracks sleep and screen lock; the input stays released while either is active.
        var suspension = MicrophonePrerollSuspension()
        var rearmPolicy = MicrophonePrerollRearmPolicy()
        /// Built-in input that needs voice processing and therefore cannot stay armed.
        var unsupportedBuiltInDeviceID: AudioDeviceID?

        /// Forgets earlier failures after something external changed (setting, input, power).
        mutating func resetFailures() {
            rearmPolicy.reset()
            unsupportedBuiltInDeviceID = nil
        }
    }

    private struct PreparedBluetoothInput {
        let engine: AVAudioEngine
        let deviceID: AudioDeviceID
        let tapFormat: AVAudioFormat
        let inputGeneration: UInt64
    }

    private struct ConfiguredEngineCapture {
        let tapFormat: AVAudioFormat
        let bluetoothInputGeneration: UInt64?
    }

    /// Thrown by an idle input preparation when the input would need voice processing.
    private struct VoiceProcessingNotAllowedError: Error {}

    /// Waits for the first audio of a recording whose start CoreAudio reported as done.
    private struct FirstAudioWatch {
        let id: UInt64
        let recordingID: UInt64
        /// The input that was set up ahead and started for this recording. Nil after a cold start.
        let preparedInput: PreparedInputID?
        let armedAt: DispatchTime
        let deadline: DispatchTime
    }

    /// What a Bluetooth start does with a steady stream of digital silence. A muted headset
    /// sends exact zeros, but so does a route that came up dead, and a fresh engine fixes that
    /// (#1606).
    enum BluetoothSilentStreamHandling: Equatable {
        /// Preparation keeps the stream; the recording that claims it checks it again.
        case accept
        /// Rebuild the engine once.
        case rebuild
        /// The rebuilt stream is silent too, so the microphone is most likely muted. Start
        /// after a shorter wait, since the first stream already waited.
        case acceptAfterRebuild
    }

    struct BluetoothSilentStreamError: LocalizedError {
        var errorDescription: String? { "Bluetooth input delivered only digital silence" }
    }

    /// Whether `recoveryError` is set or about to be. The property belongs to the main thread, so
    /// a recording start reads this instead.
    private let hasUnclearedRecoveryError = OSAllocatedUnfairLock(initialState: false)
    private var audioEngine: AVAudioEngine?
    private var inputCaptureSession: AudioInputCaptureSession?
    private var preparedDefaultInput: PreparedDefaultInput?
    private var preparedInputOnlyCapture: PreparedInputOnlyCapture?
    private var preparedBluetoothInput: PreparedBluetoothInput?
    private var preparedInputGeneration: UInt64 = 0
    /// Changes when a recording starts, and when a stop or a failure ends it. A restart
    /// that belongs to an earlier recording must leave the current one alone.
    private var recordingID: UInt64 = 0
    private var startupConfigurationChangeGuard: StartupConfigurationChangeGuard?
    private var configChangeObserver: NSObjectProtocol?
    private var armedConfigChangeObserver: NSObjectProtocol?
    private var activeInputOnlyDeviceID: AudioDeviceID?
    private var prerollWatchdog: DispatchSourceTimer?
    private var sampleBuffer: [Float] = []
    /// Guarded by `bufferLock`, like `sampleBuffer`.
    private var unboostedInput = UnboostedInput()
    private var _peakRawAudioLevel: Float = 0
    private let bufferLock = NSLock()
    private let microphoneGainLock = OSAllocatedUnfairLock(initialState: MicrophoneGainSetting.off)
    private let microphoneBoostProcessor = MicrophoneBoostProcessor()
    private let configLock = NSLock()
    private let stopStateLock = NSLock()
    private let engineLock = NSLock()
    private let audioLevelPublishLock = NSLock()
    private let recordingActivityLock = OSAllocatedUnfairLock(initialState: false)
    private let recordingStopTracker = OSAllocatedUnfairLock(initialState: RecordingStopTracker())
    private struct AsyncRecordingStartState {
        var nextRequestID: UInt64 = 0
        var activeRequestID: UInt64?
        var isCancelled = false
        var isCommitted = false
    }
    private let asyncRecordingStartState = OSAllocatedUnfairLock(initialState: AsyncRecordingStartState())
    private let recordingStartQueue = DispatchQueue(label: "com.typewhisper.audio-recording-start", qos: .userInitiated)
    private let processingQueue = DispatchQueue(label: "com.typewhisper.audio-processing", qos: .userInteractive)
    private let recoveryQueue = DispatchQueue(label: "com.typewhisper.audio-recovery", qos: .userInitiated)
    private let engineTeardownRetainer = DelayedReleaseRetainer<AVAudioEngine>(label: "com.typewhisper.audio-engine-teardown")
    private let recoveryCoordinator = AudioEngineRecoveryCoordinator()
    private let startSupervisor = AudioInputStartSupervisor()
    private let firstAudioWatch = OSAllocatedUnfairLock<FirstAudioWatch?>(initialState: nil)
    /// Inputs that failed after they had been set up ahead of a dictation (#2378). They start
    /// cold until TypeWhisper quits. Keyed by UID, which survives reconnecting the device.
    private let inputsWithoutPreparation = OSAllocatedUnfairLock(initialState: Set<String>())
    private let recoveryAudioStore: DictationRecoveryAudioStore
    private let outputVolumeGuard: AudioOutputVolumeGuard
    private let inputActivationGuard: AudioInputDeviceActivating
    private let bluetoothInputRouteStabilizer: BluetoothInputRouteStabilizing
    private let inputReadinessChecker: AudioInputReadinessChecking
    private let inputCaptureFactory: AudioInputCaptureFactory
    private let defaultInputController: AudioInputDeviceDefaultControlling
    private let inputTransportResolver: AudioDeviceTransportResolving
    private let bluetoothInputStartupTracker = BluetoothInputStartupTracker()
    private var _lastStopGraceCaptureApplied = false
    private var _lastStopReleaseTail: ReleaseTailOutcome = .notRequested
    private var _lastStopUsedVoiceProcessing = false
    /// Engines this service turned voice processing on for. The stop log reads this instead of
    /// `inputNode`, which creates the node on an engine without one and throws while it runs.
    private let voiceProcessingEngines = NSHashTable<AVAudioEngine>.weakObjects()
    private let voiceProcessingEnginesLock = NSLock()
    /// Newest `prerollDuration` of converted audio while the input is armed between dictations.
    private let prerollRing = MicrophonePrerollRingBuffer(
        duration: AudioRecordingService.prerollDuration,
        sampleRate: AudioRecordingService.targetSampleRate
    )
    /// While true, converted samples go only into `prerollRing`. Read and written on
    /// `processingQueue` only, so the hand-off to a recording is atomic with sample delivery.
    private var isPrerollCaptureArmed = false
    /// Lock-protected mirror of `isPrerollCaptureArmed` for callers off `processingQueue`.
    private let prerollArmedMirror = OSAllocatedUnfairLock(initialState: false)
    /// Uptime of the newest buffer the armed stream delivered; 0 until it delivered one.
    private let prerollLastBufferUptime = OSAllocatedUnfairLock(initialState: UInt64(0))
    /// Uptime at which the stream was armed; the watchdog measures a never-started stream from here.
    private let prerollArmedUptime = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let prerollLifecycle = OSAllocatedUnfairLock(initialState: PrerollLifecycleState())
    /// Tokens of the live capture streams. A stream's token is retired when it is torn down so
    /// that late callbacks of that stream are discarded (see `processConvertedSamples`).
    private let captureStreams = CaptureStreamRegistry()
    private let prerollHandoffState = OSAllocatedUnfairLock(initialState: PrerollHandoffState())
    private struct PrerollHandoffState {
        var prerollMilliseconds: Double = 0
        var readinessSignalPending = false
    }
    /// Samples at the head of `sampleBuffer` that were captured before the recording request
    /// (the handed-off pre-roll). Guarded by `bufferLock`.
    private var prerollHeadSampleCount = 0
    private var recordingRequestUptimeNanoseconds: UInt64?
    private var hasLoggedFirstConvertedSample = false
    private var lastAudioLevelPublishUptimeNanoseconds: UInt64 = 0
    private var pendingAudioLevelUpdate: (level: Float, rms: Float)?
    private var isAudioLevelPublishScheduled = false

    static let targetSampleRate: Double = 16000
    /// How much audio the opt-in microphone pre-roll holds between dictations. Not a user setting.
    static let prerollDuration: TimeInterval = 0.5
    /// An armed stream that delivered nothing for this long is treated as dead.
    private static let prerollStallThreshold: TimeInterval = 1.0
    private static let prerollWatchdogInterval: TimeInterval = 2.0
    /// An armed stream must have delivered audio this recently when a recording claims it.
    private static let prerollClaimFreshness: TimeInterval = 0.25
    private static let bluetoothInputReadinessTimeout: TimeInterval = 5.0
    static let bluetoothSilentStreamFallbackAfterRebuild: TimeInterval = 1.0
    /// The silent stream used most of the readiness deadline, so the rebuild gets its own time.
    static let bluetoothSilentStreamRebuildBudget: TimeInterval = 3.0
    /// A claimed prepared stream that sends only digital silence this long counts as stale.
    static let preparedBluetoothSilentStreamFallback: TimeInterval = 0.3
    private static let captureTapFrames: AVAudioFrameCount = 256
    private static let audioLevelPublishIntervalNanoseconds: UInt64 = 33_333_333
    // AVAudioIOUnit dispatches its property-listener blocks asynchronously, and device
    // notifications (Bluetooth route changes especially) can arrive seconds after stop().
    // Releasing a stopped engine before those drain crashes in AVAudioIOUnit::IOUnitPropertyListener,
    // so hold it for 10 s; a stopped engine with its tap removed costs nothing audible.
    private static let engineTeardownRetentionInterval: TimeInterval = 10
    private static let postRecordingInputPreparationDelay: TimeInterval = 0.25
    /// A recording that ends without audio after this long counts against its prepared input.
    private static let minimumSilenceForPreparedInputFailure: TimeInterval = 1

    init(
        outputVolumeGuard: AudioOutputVolumeGuard = AudioOutputVolumeGuard(),
        inputActivationGuard: AudioInputDeviceActivating = AudioInputDeviceActivationGuard(),
        bluetoothInputRouteStabilizer: BluetoothInputRouteStabilizing = CoreAudioBluetoothInputRouteStabilizer(),
        inputReadinessChecker: AudioInputReadinessChecking = BluetoothInputReadinessChecker(),
        inputCaptureFactory: AudioInputCaptureFactory = CoreAudioHALInputCaptureFactory(),
        defaultInputController: AudioInputDeviceDefaultControlling = CoreAudioInputDeviceDefaultController(),
        inputTransportResolver: AudioDeviceTransportResolving = CoreAudioDeviceTransportResolver(),
        recoveryAudioStore: DictationRecoveryAudioStore = DictationRecoveryAudioStore(),
        isScreenLocked: () -> Bool = { AppConstants.isRunningTests ? false : MicrophonePrerollScreenLockProbe.currentlyLocked() }
    ) {
        self.outputVolumeGuard = outputVolumeGuard
        self.inputActivationGuard = inputActivationGuard
        self.bluetoothInputRouteStabilizer = bluetoothInputRouteStabilizer
        self.inputReadinessChecker = inputReadinessChecker
        self.inputCaptureFactory = inputCaptureFactory
        self.defaultInputController = defaultInputController
        self.inputTransportResolver = inputTransportResolver
        self.recoveryAudioStore = recoveryAudioStore
        let recoveryURLs = recoveryAudioStore.recoveryURLs
        self.recoverableRecordingURLs = recoveryURLs
        self.recoverableRecordingURL = recoveryURLs.first
        recoveryNotificationQueue.underlyingQueue = recoveryQueue
        // The lock observers only report later transitions. Starting while the screen is
        // already locked must not let launch-time preparation arm the microphone.
        if isScreenLocked() {
            prerollLifecycle.withLock { $0.suspension.suspend(for: .screenLock) }
        }
    }

    var peakRawAudioLevel: Float {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _peakRawAudioLevel
    }

    private var isRecordingActive: Bool {
        recordingActivityLock.withLock { $0 }
    }

    /// False while a recording is active or a stop is still draining it (short-speech grace,
    /// finalization, re-arming). Preparing or arming an input is only safe when this is true.
    /// A request rejected while a stop drains is remembered and replayed when the last stop ends.
    private var allowsInputPreparation: Bool {
        let isActive = isRecordingActive
        return recordingStopTracker.withLock { $0.evaluatePreparationRequest(isRecordingActive: isActive) }
    }

    private func setRecordingActive(_ active: Bool) {
        recordingActivityLock.withLock { $0 = active }
        if Thread.isMainThread {
            isRecording = active
        } else {
            DispatchQueue.main.sync { [self] in
                isRecording = active
            }
        }
    }

    private func publishRecoveryError(_ error: AudioRecordingError?) {
        hasUnclearedRecoveryError.withLock { $0 = error != nil }
        if Thread.isMainThread {
            recoveryError = error
        } else {
            DispatchQueue.main.sync { [self] in
                recoveryError = error
            }
        }
    }

    var lastStopGraceCaptureApplied: Bool {
        stopStateLock.withLock { _lastStopGraceCaptureApplied }
    }

    /// How the release tail of the last stop ended, for the stop log.
    var lastStopReleaseTail: ReleaseTailOutcome {
        stopStateLock.withLock { _lastStopReleaseTail }
    }

    /// Whether the last stopped recording came through voice processing, for the stop log.
    /// Its echo cancellation and gain control shape the level the no-speech check reads.
    var lastStopUsedVoiceProcessing: Bool {
        stopStateLock.withLock { _lastStopUsedVoiceProcessing }
    }

    var hasMicrophonePermission: Bool {
        if let hasMicrophonePermissionOverride {
            return hasMicrophonePermissionOverride
        }
        return microphonePermissionAccess.recordPermission() == .granted
    }

    func requestMicrophonePermission() async -> Bool {
        let permission = microphonePermissionAccess.recordPermission()
        if permission == .granted {
            prepareRecordingInputIfEligible()
            return true
        }
        if permission == .undetermined {
            return await requestUndeterminedMicrophonePermission()
        }
        // .denied — open System Settings so user can grant manually
        DispatchQueue.main.async {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        }
        return false
    }

    /// Asks macOS for the microphone when TypeWhisper has no answer of its own yet (#2057).
    ///
    /// AVAudioApplication keeps the permission it read first, and so does AVCaptureDevice. When
    /// macOS shows the prompt on its own, as coreaudiod does at launch on macOS 27.3, allowing it
    /// does not change `recordPermission` until TypeWhisper asks itself. Once access is decided,
    /// macOS answers that request at once and without a prompt; until then it shows its prompt.
    /// A denial is left alone: macOS applies a change in System Settings only after a relaunch.
    func requestMicrophonePermissionIfUndetermined() async -> Bool {
        if let hasMicrophonePermissionOverride {
            return hasMicrophonePermissionOverride
        }
        switch microphonePermissionAccess.recordPermission() {
        case .granted:
            return true
        case .undetermined:
            return await requestUndeterminedMicrophonePermission()
        default:
            return false
        }
    }

    private func requestUndeterminedMicrophonePermission() async -> Bool {
        let granted = await microphonePermissionAccess.requestRecordPermission()
        if granted { prepareRecordingInputIfEligible() }
        return granted
    }

    /// Prepares the system default or the selected input without starting capture. If the user
    /// explicitly opts in, an active Bluetooth stream can also be kept ready and reused by the next
    /// recording.
    func prepareRecordingInputIfEligible() {
        scheduleRecordingInputPreparation(after: 0)
    }

    func configureInputSelection(
        deviceID: AudioDeviceID?,
        deviceUID: String? = nil,
        hasExplicitDeviceSelection: Bool,
        usesBluetoothTransport: Bool,
        deviceName: String? = nil
    ) {
        let changed = configLock.withLock { () -> Bool in
            let changed = _selectedDeviceID != deviceID
                || _selectedDeviceUID != deviceUID
                || _hasExplicitDeviceSelection != hasExplicitDeviceSelection
                || _selectedInputDeviceUsesBluetoothTransport != usesBluetoothTransport
                || _selectedInputDeviceName != deviceName
            _selectedDeviceID = deviceID
            _selectedDeviceUID = deviceUID
            _hasExplicitDeviceSelection = hasExplicitDeviceSelection
            _selectedInputDeviceUsesBluetoothTransport = usesBluetoothTransport
            _selectedInputDeviceName = deviceName
            return changed
        }
        if changed {
            prerollLifecycle.withLock { $0.resetFailures() }
            invalidatePreparedRecordingInputs(reason: "input-selection-changed")
        }
    }

    func handleBluetoothInstantStartPreferenceChange() {
        recordingStartQueue.async { [weak self] in
            guard let self else { return }
            self.invalidatePreparedRecordingInputs(reason: "bluetooth-instant-start-setting-changed")
            self.performRecordingInputPreparationIfEligible()
        }
    }

    /// Applies a change of the pre-roll setting: arms the input when it was turned on, and
    /// releases the running input when it was turned off.
    func handleMicrophonePrerollPreferenceChange() {
        recordingStartQueue.async { [weak self] in
            guard let self else { return }
            self.prerollLifecycle.withLock { $0.resetFailures() }
            self.invalidatePreparedRecordingInputs(reason: "microphone-preroll-setting-changed")
            self.performRecordingInputPreparationIfEligible()
        }
    }

    /// Releases the armed input before the Mac sleeps or the screen locks. Nothing else is
    /// torn down, so the setting off keeps the existing prewarm behavior untouched.
    func suspendMicrophonePreroll(reason: MicrophonePrerollSuspensionReason) {
        // Track the reason even while the setting is off so that enabling it during a lock
        // or sleep does not arm the microphone.
        prerollLifecycle.withLock { $0.suspension.suspend(for: reason) }
        guard UserDefaults.standard.bool(forKey: UserDefaultsKeys.microphonePrerollEnabled) else { return }
        recordingStartQueue.async { [weak self] in
            self?.invalidatePreparedRecordingInputs(reason: reason.rawValue)
        }
    }

    /// Screen unlock. Clears only the lock reason, so a Mac that is still asleep stays released.
    func resumeMicrophonePreroll() {
        let didResume = prerollLifecycle.withLock { state -> Bool in
            let didResume = state.suspension.resume(from: .screenLock)
            state.resetFailures()
            return didResume
        }
        guard didResume,
              UserDefaults.standard.bool(forKey: UserDefaultsKeys.microphonePrerollEnabled) else { return }
        prepareRecordingInputIfEligible()
    }

    /// Milliseconds of audio older than the recording request that the last start prepended
    /// from the pre-roll buffer. Zero when the pre-roll is off or was not armed.
    var lastPrerollMilliseconds: Double {
        prerollHandoffState.withLock { $0.prerollMilliseconds }
    }

    /// Runs the preparation that the stop gate rejected, once the last stop has finished. It
    /// uses the same delay as the stop's own follow-up and is skipped when that follow-up (or
    /// any other pass) already ran, so the preparation is not duplicated. Unlike the stop's
    /// follow-up it survives a preparation-generation change, which is how a rejected
    /// preference-change preparation was lost. Eligibility is re-checked when it runs.
    private func scheduleRecordingInputPreparationRejectedDuringStop() {
        recordingStartQueue.asyncAfter(deadline: .now() + Self.postRecordingInputPreparationDelay) { [weak self] in
            guard let self,
                  self.recordingStopTracker.withLock({ $0.hasRejectedPreparation }) else {
                return
            }
            self.performRecordingInputPreparationIfEligible()
        }
    }

    private func scheduleRecordingInputPreparation(after delay: TimeInterval) {
        let scheduledGeneration = engineLock.withLock { preparedInputGeneration }
        recordingStartQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self,
                  self.engineLock.withLock({ self.preparedInputGeneration == scheduledGeneration }) else {
                return
            }
            self.performRecordingInputPreparationIfEligible()
        }
    }

    /// After a `coreaudiod` restart, prepared and armed inputs belong to the old daemon.
    /// Releases them and prepares the input again (#2094).
    func handleAudioServiceRestart() {
        recordingStartQueue.async { [weak self] in
            guard let self else { return }
            self.prerollLifecycle.withLock { $0.resetFailures() }
            self.invalidatePreparedRecordingInputs(reason: "audio-service-restarted")
            self.performRecordingInputPreparationIfEligible()
        }
    }

    /// Looks the explicitly selected input up by its UID again after `failedDeviceID` could
    /// not be opened. A `coreaudiod` restart gives every device a new ID, and with the old one
    /// the selected input failed until relaunch and was marked as not compatible (#2094).
    /// Adopts and returns the new ID, or nil when the input still has the failed one.
    private func adoptRefreshedSelectedInputDeviceID(afterFailureOf failedDeviceID: AudioDeviceID) -> AudioDeviceID? {
        let selectedUID = configLock.withLock { () -> String? in
            guard _hasExplicitDeviceSelection, _selectedDeviceID == failedDeviceID else { return nil }
            return _selectedDeviceUID
        }
        guard let selectedUID,
              let refreshedDeviceID = selectedInputDeviceIDResolver(selectedUID),
              refreshedDeviceID != failedDeviceID else {
            return nil
        }
        let adopted = configLock.withLock { () -> Bool in
            guard _selectedDeviceUID == selectedUID, _selectedDeviceID == failedDeviceID else { return false }
            _selectedDeviceID = refreshedDeviceID
            return true
        }
        guard adopted else { return nil }
        logger.warning(
            "Selected input device \(failedDeviceID, privacy: .public) could not be opened; CoreAudio now lists it as device \(refreshedDeviceID, privacy: .public), retrying with that ID"
        )
        return refreshedDeviceID
    }

    func handleSystemWake() {
        // Clears only the sleep reason: the screen may still be locked after waking, and the
        // unlock notification re-arms the microphone then.
        prerollLifecycle.withLock { state in
            state.suspension.resume(from: .sleep)
            state.resetFailures()
        }
        invalidatePreparedRecordingInputs(reason: "system-wake")
        prepareRecordingInputIfEligible()
    }

    private func performRecordingInputPreparationIfEligible() {
        guard !hasPendingRecordingStart, allowsInputPreparation else { return }
        // This pass re-checks eligibility itself, so it satisfies any request a stop rejected.
        recordingStopTracker.withLock { $0.consumeRejectedPreparation() }
        releaseStreamingInputIfNoLongerWanted()
        if bluetoothInputPreparationDeviceID() != nil {
            performBluetoothInputPreparationIfEligible()
        } else if defaultInputPreparationDeviceID() != nil {
            performDefaultInputPreparationIfEligible()
        } else if inputOnlyPreparationDeviceID() != nil {
            performInputOnlyPreparationIfEligible()
        }
    }

    /// Releases a streaming pre-roll input that no longer matches the wanted one, for example
    /// after the system default input changed. Returns true when something was released.
    @discardableResult
    private func releaseStreamingInputIfNoLongerWanted() -> Bool {
        guard allowsInputPreparation else { return false }
        let streaming = engineLock.withLock {
            (builtIn: preparedDefaultInput, inputOnly: preparedInputOnlyCapture)
        }
        let builtInIsStale = streaming.builtIn.map { input in
            input.isStreaming
                && (!isMicrophonePrerollActive
                    || defaultInputPreparationDeviceID() != input.defaultInputDeviceID)
        } ?? false
        let inputOnlyIsStale = streaming.inputOnly.map { input in
            input.isStreaming && prerollInputOnlyDeviceID() != input.deviceID
        } ?? false
        guard builtInIsStale || inputOnlyIsStale else { return false }
        invalidatePreparedRecordingInputs(reason: "preroll-input-changed")
        return true
    }

    /// A recording must never share the capture path with an armed input of another route. If
    /// the system default input changed since arming, the selected route is a cold start while
    /// the previous input stays armed, and the global armed flag would send the recording's
    /// audio into the pre-roll ring. Release the stale input and disarm before capture starts.
    private func releaseArmedPrerollInputIfRouteMismatch(route: AudioInputCaptureRoute) {
        let armedInput = engineLock.withLock { () -> MicrophonePrerollRouteConsistencyPolicy.ArmedInput? in
            if let input = preparedDefaultInput, input.isStreaming {
                return .engine(defaultInputDeviceID: input.defaultInputDeviceID)
            }
            if let input = preparedInputOnlyCapture, input.isStreaming {
                return .inputOnly(deviceID: input.deviceID)
            }
            return nil
        }
        guard MicrophonePrerollRouteConsistencyPolicy.shouldInvalidate(
            armedInput: armedInput,
            route: route,
            currentEngineDeviceID: defaultInputPreparationDeviceID()
        ) else { return }
        logger.info("Armed mic pre-roll input does not match the recording route; releasing it before capture starts")
        invalidatePreparedRecordingInputs(reason: "preroll-route-mismatch")
    }

    /// Call from a stop before the armed input is kept or re-armed. A recording that delivered
    /// audio lifts the re-arm failure state, so a pre-roll that gave up comes back after the
    /// next working cold-start recording instead of staying off until an external event.
    private func notePrerollRecoveryIfRecordingDeliveredAudio() {
        // The last buffer may still be queued; its delivery sets the flag read below.
        processingQueue.sync { }
        let deliveredAudio = bufferLock.withLock { hasLoggedFirstConvertedSample }
        guard deliveredAudio else { return }
        prerollLifecycle.withLock { $0.rearmPolicy.noteWorkingRecording() }
    }

    /// Whether the user opted into the pre-roll and nothing currently keeps it released.
    private var isMicrophonePrerollActive: Bool {
        guard UserDefaults.standard.bool(forKey: UserDefaultsKeys.microphonePrerollEnabled) else {
            return false
        }
        return prerollLifecycle.withLock { !$0.suspension.isSuspended && !$0.rearmPolicy.hasGivenUp }
    }

    /// Non-Bluetooth input that should stay running for the pre-roll through the input-only
    /// session: the explicitly selected device, or with automatic selection the system default
    /// input when it is not built-in (the built-in default uses the engine path).
    private func prerollInputOnlyDeviceID() -> AudioDeviceID? {
        let selection = configLock.withLock {
            (
                selectedDeviceID: _selectedDeviceID,
                hasExplicitDeviceSelection: _hasExplicitDeviceSelection,
                usesBluetoothTransport: _selectedInputDeviceUsesBluetoothTransport
            )
        }
        let isEnabled = isMicrophonePrerollActive
        if MicrophonePrerollInputPolicy.isEligibleForExplicitInput(
            hasMicrophonePermission: hasMicrophonePermission,
            isEnabled: isEnabled,
            selectedDeviceID: selection.selectedDeviceID,
            hasExplicitDeviceSelection: selection.hasExplicitDeviceSelection,
            usesBluetoothTransport: selection.usesBluetoothTransport
        ) {
            return selection.selectedDeviceID
        }
        guard isEnabled, selection.selectedDeviceID == nil else { return nil }
        let defaultInputDeviceID = defaultInputController.defaultInputDeviceID()
        let defaultInputTransport = defaultInputDeviceID.flatMap {
            inputTransportResolver.transportType(for: $0)
        }
        guard MicrophonePrerollInputPolicy.isEligibleForSystemDefaultInput(
            hasMicrophonePermission: hasMicrophonePermission,
            isEnabled: isEnabled,
            selectedDeviceID: selection.selectedDeviceID,
            hasExplicitDeviceSelection: selection.hasExplicitDeviceSelection,
            usesBluetoothTransport: selection.usesBluetoothTransport,
            defaultInputDeviceID: defaultInputDeviceID,
            defaultInputTransport: defaultInputTransport
        ) else {
            return nil
        }
        return defaultInputDeviceID
    }

    /// Input-only HAL device that is prepared ahead of a dictation: the selected input, or the
    /// non-Bluetooth input that the pre-roll keeps running.
    private func inputOnlyPreparationDeviceID() -> AudioDeviceID? {
        selectedInputPreparationDeviceID() ?? prerollInputOnlyDeviceID()
    }

    private func bluetoothInputPreparationDeviceID() -> AudioDeviceID? {
        let selection = configLock.withLock {
            (
                selectedDeviceID: _selectedDeviceID,
                usesBluetoothTransport: _selectedInputDeviceUsesBluetoothTransport
            )
        }
        guard BluetoothRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: hasMicrophonePermission,
            isEnabled: UserDefaults.standard.bool(forKey: UserDefaultsKeys.airPodsInstantStartEnabled),
            selectedDeviceID: selection.selectedDeviceID,
            usesBluetoothTransport: selection.usesBluetoothTransport
        ), let selectedDeviceID = selection.selectedDeviceID else {
            return nil
        }
        return selectedDeviceID
    }

    /// The system default input when automatic selection may keep an engine prepared for it.
    private func defaultInputPreparationDeviceID() -> AudioDeviceID? {
        let selection = configLock.withLock {
            (
                selectedDeviceID: _selectedDeviceID,
                hasExplicitDeviceSelection: _hasExplicitDeviceSelection,
                usesBluetoothTransport: _selectedInputDeviceUsesBluetoothTransport
            )
        }
        let defaultInputDeviceID = defaultInputController.defaultInputDeviceID()
        let defaultInputTransport = defaultInputDeviceID.flatMap {
            inputTransportResolver.transportType(for: $0)
        }
        // The pre-roll captures a system default input that is not built-in through the
        // input-only session (see `effectiveCaptureRoute`).
        if isMicrophonePrerollActive,
           defaultInputTransport.map(AudioDeviceService.isBuiltInTransportType) != true {
            return nil
        }

        guard DefaultRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: hasMicrophonePermission,
            selectedDeviceID: selection.selectedDeviceID,
            hasExplicitDeviceSelection: selection.hasExplicitDeviceSelection,
            usesBluetoothTransport: selection.usesBluetoothTransport,
            defaultInputDeviceID: defaultInputDeviceID,
            defaultInputTransport: defaultInputTransport
        ), let defaultInputDeviceID else {
            return nil
        }
        // The pre-roll limits its own retries.
        if !isMicrophonePrerollActive, isPreparationDisabled(for: defaultInputDeviceID) { return nil }
        return defaultInputDeviceID
    }

    private func isPreparationDisabled(for deviceID: AudioDeviceID) -> Bool {
        let keys = inputsWithoutPreparation.withLock { $0 }
        return !keys.isEmpty && keys.contains(preparationKey(for: deviceID))
    }

    private func disablePreparation(for input: PreparedInputID, reason: String) {
        guard inputsWithoutPreparation.withLock({ $0.insert(input.preparationKey).inserted }) else { return }
        logger.warning(
            "Input \(input.deviceID, privacy: .public) is no longer set up ahead of dictations until TypeWhisper restarts: \(reason, privacy: .public)"
        )
    }

    private func preparedInputID(for deviceID: AudioDeviceID) -> PreparedInputID {
        PreparedInputID(deviceID: deviceID, preparationKey: preparationKey(for: deviceID))
    }

    private func preparationKey(for deviceID: AudioDeviceID) -> String {
        defaultInputController.deviceUID(of: deviceID) ?? "id:\(deviceID)"
    }

    private func performDefaultInputPreparationIfEligible() {
        guard allowsInputPreparation,
              let defaultInputDeviceID = defaultInputPreparationDeviceID() else {
            return
        }

        let wantsStreaming = isMicrophonePrerollActive
            && prerollLifecycle.withLock { $0.unsupportedBuiltInDeviceID != defaultInputDeviceID }
        let alreadyPrepared = engineLock.withLock {
            preparedDefaultInput?.defaultInputDeviceID == defaultInputDeviceID
                && preparedDefaultInput?.isStreaming == wantsStreaming
        }
        guard !alreadyPrepared else { return }
        let preparationGeneration = engineLock.withLock { preparedInputGeneration }
        let input = preparedInputID(for: defaultInputDeviceID)

        let engine = AVAudioEngine()
        let preparationStart = CFAbsoluteTimeGetCurrent()
        var isStreaming = false
        do {
            // A voice-processing input ducks other apps' audio (for example a call) for as long
            // as it exists, even when it is only prepared, so it is set up at recording start.
            // The idle prewarm is bound to the input device itself. On the default route
            // it would sit on an aggregate that follows the system default input, and when
            // AirPods become the default that rebuild alone switches them to call-quality
            // audio (#1958). The opt-in pre-roll stays on the default route: its configuration
            // observer releases it when the default input changes.
            if wantsStreaming {
                // Samples must already be routed to the ring when the engine starts.
                setPrerollCaptureArmed(true)
                isStreaming = true
            }
            let configuredCapture = try superviseEngineStart(
                engine,
                timeout: startTimeouts.cold,
                shouldCancel: { [self] in hasPendingRecordingStart }
            ) { [self] isAbandoned in
                let configuredCapture = try configureEngineCapture(
                    engine,
                    label: wantsStreaming ? "built-in-preroll" : "default-input-prewarm",
                    readinessDeadline: nil,
                    allowsVoiceProcessing: false,
                    pinnedInputDeviceID: wantsStreaming ? nil : defaultInputDeviceID,
                    shouldCancel: isAbandoned
                )
                try throwIfRecordingStartCancelled(isAbandoned)
                if wantsStreaming {
                    try startEngine(engine)
                } else if engineStartOverride == nil {
                    engine.prepare()
                }
                return configuredCapture
            }

            guard allowsInputPreparation,
                  defaultInputPreparationDeviceID() == defaultInputDeviceID else {
                teardownPreparedEngine(engine)
                if isStreaming { setPrerollCaptureArmed(false) }
                return
            }

            let preparedInput = PreparedDefaultInput(
                engine: engine,
                input: input,
                tapFormat: configuredCapture.tapFormat,
                isStreaming: isStreaming
            )
            let storageResult = engineLock.withLock { () -> (stored: Bool, replaced: PreparedDefaultInput?) in
                guard preparedInputGeneration == preparationGeneration,
                      audioEngine == nil,
                      inputCaptureSession == nil else {
                    return (false, preparedInput)
                }
                let previous = preparedDefaultInput
                preparedDefaultInput = preparedInput
                return (true, previous)
            }
            if let replacedInput = storageResult.replaced {
                teardownPreparedEngine(replacedInput.engine)
                if replacedInput.isStreaming, isStreaming { prerollRing.reset() }
            }
            guard storageResult.stored else {
                if isStreaming { setPrerollCaptureArmed(false) }
                return
            }

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - preparationStart) * 1000
            if isStreaming {
                installArmedConfigurationObserver(
                    for: engine,
                    tapFormat: configuredCapture.tapFormat,
                    preparationGeneration: preparationGeneration
                )
                noteMicrophonePrerollArmed(transport: "builtIn", elapsedMs: elapsedMs)
            } else {
                logger.info(
                    "Prepared system default recording input without starting capture in \(String(format: "%.1f", elapsedMs), privacy: .public)ms"
                )
            }
        } catch is VoiceProcessingNotAllowedError {
            teardownPreparedEngine(engine)
            if wantsStreaming {
                setPrerollCaptureArmed(false)
                prerollLifecycle.withLock { $0.unsupportedBuiltInDeviceID = defaultInputDeviceID }
            }
            logger.info("Not preparing the built-in input while idle: it needs voice processing")
        } catch {
            teardownPreparedEngine(engine)
            if isStreaming { setPrerollCaptureArmed(false) }
            // Capture setup can fail before streaming starts (device format or route change),
            // so retry whenever streaming was requested.
            if wantsStreaming {
                handlePrerollArmingFailure(error)
            } else if error is AudioInputStartTimeoutError {
                disablePreparation(for: input, reason: "setting it up did not finish")
            }
            logger.warning(
                "Could not prepare system default recording input; keeping cold-start fallback: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func selectedInputPreparationDeviceID() -> AudioDeviceID? {
        let selection = configLock.withLock {
            (
                selectedDeviceID: _selectedDeviceID,
                hasExplicitDeviceSelection: _hasExplicitDeviceSelection,
                usesBluetoothTransport: _selectedInputDeviceUsesBluetoothTransport
            )
        }
        let selectedInputTransport = selection.selectedDeviceID.flatMap {
            inputTransportResolver.transportType(for: $0)
        }
        guard SelectedRecordingInputPreparationPolicy.isEligible(
            hasMicrophonePermission: hasMicrophonePermission,
            selectedDeviceID: selection.selectedDeviceID,
            hasExplicitDeviceSelection: selection.hasExplicitDeviceSelection,
            usesBluetoothTransport: selection.usesBluetoothTransport,
            selectedInputTransport: selectedInputTransport
        ), let selectedDeviceID = selection.selectedDeviceID,
              !isPreparationDisabled(for: selectedDeviceID) else {
            return nil
        }
        return selectedDeviceID
    }

    private func performInputOnlyPreparationIfEligible() {
        guard allowsInputPreparation,
              let deviceID = inputOnlyPreparationDeviceID() else {
            return
        }

        let wantsStreaming = prerollInputOnlyDeviceID() == deviceID
        let alreadyPrepared = engineLock.withLock {
            preparedInputOnlyCapture?.deviceID == deviceID && preparedInputOnlyCapture?.isStreaming == wantsStreaming
        }
        guard !alreadyPrepared else { return }
        let preparationGeneration = engineLock.withLock { preparedInputGeneration }
        let input = preparedInputID(for: deviceID)
        let preparationStart = CFAbsoluteTimeGetCurrent()
        var isStreaming = false

        do {
            if wantsStreaming {
                // Slices are delivered on processingQueue as soon as the session starts, so
                // they must already be routed to the ring.
                setPrerollCaptureArmed(true)
                isStreaming = true
            }
            let stream = CaptureStreamToken()
            let preparedInput = try superviseSessionStart(
                stream: stream,
                timeout: startTimeouts.cold,
                shouldCancel: { [self] in hasPendingRecordingStart },
                session: \PreparedInputOnlyCapture.session
            ) { [self] isAbandoned in
                var preparedInput = try prepareInputOnlyRecording(
                    input,
                    label: wantsStreaming ? "preroll-prewarm" : "selected-input-prewarm",
                    stream: stream
                )
                guard wantsStreaming else { return preparedInput }
                do {
                    try throwIfRecordingStartCancelled(isAbandoned)
                    try preparedInput.session.start()
                } catch {
                    stopCaptureSession(preparedInput.session)
                    throw error
                }
                preparedInput.isStreaming = true
                return preparedInput
            }
            guard allowsInputPreparation,
                  inputOnlyPreparationDeviceID() == deviceID else {
                stopCaptureSession(preparedInput.session)
                if isStreaming { setPrerollCaptureArmed(false) }
                return
            }

            let storageResult = engineLock.withLock { () -> (stored: Bool, replaced: PreparedInputOnlyCapture?) in
                guard preparedInputGeneration == preparationGeneration,
                      audioEngine == nil,
                      inputCaptureSession == nil else {
                    return (false, preparedInput)
                }
                let previous = preparedInputOnlyCapture
                preparedInputOnlyCapture = preparedInput
                return (true, previous)
            }
            if let replacedInput = storageResult.replaced { stopCaptureSession(replacedInput.session) }
            if storageResult.replaced?.isStreaming == true, isStreaming { prerollRing.reset() }
            guard storageResult.stored else {
                if isStreaming { setPrerollCaptureArmed(false) }
                return
            }

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - preparationStart) * 1000
            if isStreaming {
                let transport = inputTransportResolver.transportType(for: deviceID)
                noteMicrophonePrerollArmed(
                    transport: transport.map(AudioDeviceService.transportTypeName) ?? "unknown",
                    elapsedMs: elapsedMs
                )
            } else {
                logger.info(
                    "Prepared selected recording input without starting capture in \(String(format: "%.1f", elapsedMs), privacy: .public)ms"
                )
            }
        } catch {
            if isStreaming { setPrerollCaptureArmed(false) }
            if adoptRefreshedSelectedInputDeviceID(afterFailureOf: deviceID) != nil {
                scheduleRecordingInputPreparation(after: 0)
                return
            }
            // Format lookup and session preparation can fail before streaming starts, so
            // retry whenever streaming was requested.
            if wantsStreaming {
                handlePrerollArmingFailure(error)
            } else if error is AudioInputStartTimeoutError {
                disablePreparation(for: input, reason: "setting it up did not finish")
            }
            logger.warning(
                "Could not prepare selected recording input; keeping cold-start fallback: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private var hasPendingRecordingStart: Bool {
        asyncRecordingStartState.withLock { $0.activeRequestID != nil }
    }

    private func prepareBluetoothEngine(
        deviceID: AudioDeviceID,
        preparationGeneration: UInt64,
        deadline: TimeInterval
    ) throws -> PreparedBluetoothInput {
        let shouldCancel = { [self] in
            hasPendingRecordingStart
                || engineLock.withLock { preparedInputGeneration != preparationGeneration }
        }
        while true {
            try throwIfRecordingStartCancelled(shouldCancel)
            try throwIfRecordingStartExpired(deadline)
            let engine = AVAudioEngine()
            do {
                let capture = try superviseEngineStart(
                    engine,
                    timeout: startTimeouts.cold,
                    shouldCancel: shouldCancel
                ) { [self] isAbandoned in
                    let capture = try configureEngineCapture(
                        engine,
                        label: "bluetooth-preparation",
                        readinessDeadline: deadline,
                        shouldCancel: { isAbandoned() || shouldCancel() }
                    )
                    try throwIfRecordingStartCancelled(isAbandoned)
                    try startEngine(engine)
                    return capture
                }
                guard let generation = capture.bluetoothInputGeneration else {
                    throw AudioRecordingError.engineStartFailed("Missing Bluetooth input generation")
                }
                try waitForInitialInputReadinessIfNeeded(
                    label: "bluetooth-preparation",
                    generation: generation,
                    deadline: deadline,
                    isEngineRunning: { engine.isRunning },
                    shouldCancel: shouldCancel
                )
                return PreparedBluetoothInput(
                    engine: engine,
                    deviceID: deviceID,
                    tapFormat: capture.tapFormat,
                    inputGeneration: generation
                )
            } catch {
                teardownPreparedEngine(engine)
                bluetoothInputStartupTracker.reset()
                guard AudioEngineRecoveryPolicy.isRetryable(error: error) else { throw error }
                logger.info("Bluetooth preparation retry after route change")
                try waitBeforeRecordingStartRetry(
                    0.05,
                    readinessDeadline: deadline,
                    shouldCancel: shouldCancel
                )
            }
        }
    }

    private func performBluetoothInputPreparationIfEligible() {
        guard allowsInputPreparation,
              let deviceID = bluetoothInputPreparationDeviceID() else {
            return
        }

        let alreadyPrepared = engineLock.withLock {
            preparedBluetoothInput?.deviceID == deviceID
        }
        guard !alreadyPrepared else { return }
        let preparationGeneration = engineLock.withLock { preparedInputGeneration }
        let preparationStart = CFAbsoluteTimeGetCurrent()
        let readinessDeadline = CFAbsoluteTimeGetCurrent() + Self.bluetoothInputReadinessTimeout

        outputVolumeGuard.captureBaseline()
        guard inputActivationGuard.activateIfNeeded(
            deviceID: deviceID,
            usesBluetoothTransport: true,
            reason: "bluetooth-instant-start-prewarm"
        ) else {
            outputVolumeGuard.clear()
            return
        }

        do {
            try waitForBluetoothRouteStabilizationIfNeeded(
                inputDeviceID: deviceID,
                usesBluetoothTransport: true,
                reason: "bluetooth-instant-start-prewarm",
                readinessDeadline: readinessDeadline,
                shouldCancel: { [self] in
                    hasPendingRecordingStart
                        || engineLock.withLock { preparedInputGeneration != preparationGeneration }
                }
            )
            let preparedInput = try prepareBluetoothEngine(
                deviceID: deviceID,
                preparationGeneration: preparationGeneration,
                deadline: readinessDeadline
            )
            bluetoothInputStartupTracker.disarm(generation: preparedInput.inputGeneration)

            let storageResult = engineLock.withLock { () -> (stored: Bool, replaced: PreparedBluetoothInput?) in
                guard preparedInputGeneration == preparationGeneration,
                      audioEngine == nil,
                      inputCaptureSession == nil else {
                    return (false, preparedInput)
                }
                let previous = preparedBluetoothInput
                preparedBluetoothInput = preparedInput
                return (true, previous)
            }
            if let replacedInput = storageResult.replaced {
                teardownPreparedEngine(replacedInput.engine)
            }
            guard storageResult.stored else {
                bluetoothInputStartupTracker.reset()
                inputActivationGuard.restore(reason: "bluetooth-instant-start-prewarm-not-stored")
                outputVolumeGuard.clear()
                return
            }

            outputVolumeGuard.restoreIfRaised(reason: "bluetooth-instant-start-prewarm")
            outputVolumeGuard.clear()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - preparationStart) * 1000
            logger.warning(
                "Bluetooth Instant Start is ready in \(String(format: "%.1f", elapsedMs), privacy: .public)ms"
            )
        } catch {
            bluetoothInputStartupTracker.reset()
            inputActivationGuard.restore(reason: "bluetooth-instant-start-prewarm-failed")
            outputVolumeGuard.restoreIfRaised(reason: "bluetooth-instant-start-prewarm-failed")
            outputVolumeGuard.clear()
            logger.warning(
                "Bluetooth Instant Start preparation failed; keeping cold-start fallback: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func claimPreparedDefaultInputIfEligible() -> PreparedDefaultInput? {
        guard let defaultInputDeviceID = defaultInputPreparationDeviceID() else {
            invalidatePreparedRecordingInputs(reason: "recording-route-ineligible")
            return nil
        }

        var staleInput: PreparedDefaultInput?
        let claimedInput = engineLock.withLock { () -> PreparedDefaultInput? in
            guard let preparedInput = preparedDefaultInput else { return nil }
            preparedDefaultInput = nil
            guard preparedInput.defaultInputDeviceID == defaultInputDeviceID,
                  audioEngine == nil,
                  inputCaptureSession == nil else {
                staleInput = preparedInput
                return nil
            }
            audioEngine = preparedInput.engine
            startupConfigurationChangeGuard = nil
            return preparedInput
        }
        if let staleInput {
            if staleInput.isStreaming { releaseArmedPrerollStream() }
            teardownPreparedEngine(staleInput.engine)
            if staleInput.isStreaming { setPrerollCaptureArmed(false) }
        }
        if claimedInput?.isStreaming == true {
            // The recording installs its own configuration observer for this engine.
            removeArmedConfigurationObserver()
            stopPrerollWatchdog()
        }
        return claimedInput
    }

    private func claimPreparedInputOnlyCaptureIfEligible(deviceID: AudioDeviceID) -> PreparedInputOnlyCapture? {
        guard inputOnlyPreparationDeviceID() == deviceID else {
            invalidatePreparedRecordingInputs(reason: "input-only-recording-route-ineligible")
            return nil
        }

        var staleInput: PreparedInputOnlyCapture?
        let claimedInput = engineLock.withLock { () -> PreparedInputOnlyCapture? in
            guard let preparedInput = preparedInputOnlyCapture else { return nil }
            preparedInputOnlyCapture = nil
            guard preparedInput.deviceID == deviceID,
                  audioEngine == nil,
                  inputCaptureSession == nil else {
                staleInput = preparedInput
                return nil
            }
            return preparedInput
        }
        if let staleInput {
            if staleInput.isStreaming { releaseArmedPrerollStream() }
            stopCaptureSession(staleInput.session)
            if staleInput.isStreaming { setPrerollCaptureArmed(false) }
        }
        if claimedInput?.isStreaming == true {
            stopPrerollWatchdog()
        }
        return claimedInput
    }

    private func claimPreparedBluetoothInputIfEligible() -> PreparedBluetoothInput? {
        guard let deviceID = bluetoothInputPreparationDeviceID() else {
            // The default input is claimed next when Bluetooth is ineligible.
            // Preserve its prepared engine; route changes invalidate inputs separately.
            return nil
        }

        var staleInput: PreparedBluetoothInput?
        let claimedInput = engineLock.withLock { () -> PreparedBluetoothInput? in
            guard let preparedInput = preparedBluetoothInput else { return nil }
            preparedBluetoothInput = nil
            guard preparedInput.deviceID == deviceID,
                  preparedInput.engine.isRunning,
                  audioEngine == nil,
                  inputCaptureSession == nil else {
                staleInput = preparedInput
                return nil
            }
            audioEngine = preparedInput.engine
            startupConfigurationChangeGuard = nil
            return preparedInput
        }
        if let staleInput {
            teardownPreparedEngine(staleInput.engine)
            bluetoothInputStartupTracker.reset()
            inputActivationGuard.restore(reason: "bluetooth-instant-start-prewarm-stale")
        } else if claimedInput != nil {
            // Recording acquired its own activation reference. Release the preparation reference.
            inputActivationGuard.restore(reason: "bluetooth-instant-start-prewarm-claimed")
        }
        return claimedInput
    }

    private func invalidatePreparedRecordingInputs(reason: String) {
        let preparedInputs = engineLock.withLock { () -> (PreparedDefaultInput?, PreparedInputOnlyCapture?, PreparedBluetoothInput?) in
            preparedInputGeneration &+= 1
            let defaultInput = preparedDefaultInput
            let inputOnlyCapture = preparedInputOnlyCapture
            let bluetoothInput = preparedBluetoothInput
            preparedDefaultInput = nil
            preparedInputOnlyCapture = nil
            preparedBluetoothInput = nil
            return (defaultInput, inputOnlyCapture, bluetoothInput)
        }
        let releasedStreamingInput = preparedInputs.0?.isStreaming == true
            || preparedInputs.1?.isStreaming == true
        if releasedStreamingInput {
            // Stop delivering into the ring first so the released stream cannot leave stale audio behind.
            removeArmedConfigurationObserver()
            stopPrerollWatchdog()
        }
        if let defaultInput = preparedInputs.0 {
            teardownPreparedEngine(defaultInput.engine)
        }
        if let inputOnlyCapture = preparedInputs.1 { stopCaptureSession(inputOnlyCapture.session) }
        if let bluetoothInput = preparedInputs.2 {
            teardownPreparedEngine(bluetoothInput.engine)
            bluetoothInputStartupTracker.reset()
            inputActivationGuard.restore(reason: "bluetooth-instant-start-prewarm-invalidated")
        }
        if releasedStreamingInput {
            setPrerollCaptureArmed(false)
        }
        guard preparedInputs.0 != nil || preparedInputs.1 != nil || preparedInputs.2 != nil else { return }
        logger.info("Invalidated prepared recording input: \(reason, privacy: .public)")
    }

    // MARK: - Microphone pre-roll

    /// Routes converted samples to the pre-roll ring (armed) or to the recording (not armed).
    /// Runs the switch on `processingQueue` so it is ordered against sample delivery: every
    /// slice queued before this call belongs to the previous state, every later one to the new.
    ///
    /// The last-buffer timestamp stays unset until the stream delivers a buffer, so a recording
    /// that claims a stream which never produced audio falls back to the cold start. Pass
    /// `retainingLastBuffer` when re-arming a stream that just served a recording: the
    /// timestamp of its last real buffer is kept (recordings keep updating it), so freshness is
    /// never synthesized for a stream that stalled while the engine still reports running.
    private func setPrerollCaptureArmed(_ armed: Bool, retainingLastBuffer: Bool = false) {
        processingQueue.sync {
            prerollRing.reset()
            isPrerollCaptureArmed = armed
            prerollArmedMirror.withLock { $0 = armed }
            let now = DispatchTime.now().uptimeNanoseconds
            prerollArmedUptime.withLock { $0 = armed ? now : 0 }
            prerollLastBufferUptime.withLock {
                $0 = MicrophonePrerollFreshnessPolicy.lastBufferUptimeAfterArming(
                    armed: armed,
                    retainingLastBuffer: retainingLastBuffer,
                    previous: $0
                )
            }
        }
    }

    /// Makes sure a recording that did not claim the armed stream does not feed the ring.
    private func disarmPrerollCaptureIfNeeded() {
        guard prerollArmedMirror.withLock({ $0 }) else { return }
        setPrerollCaptureArmed(false)
    }

    private func noteMicrophonePrerollArmed(transport: String, elapsedMs: Double) {
        logger.info(
            "Mic pre-roll armed: transport=\(transport, privacy: .public), readyMs=\(String(format: "%.1f", elapsedMs), privacy: .public), ringMs=\(Int(Self.prerollDuration * 1000), privacy: .public)"
        )
        startPrerollWatchdogIfNeeded()
    }

    private func hasStreamingPreparedInput() -> Bool {
        engineLock.withLock {
            preparedDefaultInput?.isStreaming == true || preparedInputOnlyCapture?.isStreaming == true
        }
    }

    /// True when the armed stream delivered audio recently enough to trust it for a recording.
    private func armedStreamIsFresh(within interval: TimeInterval) -> Bool {
        MicrophonePrerollFreshnessPolicy.isFresh(
            lastBufferUptime: prerollLastBufferUptime.withLock { $0 },
            now: DispatchTime.now().uptimeNanoseconds,
            within: interval
        )
    }

    /// Watchdog variant of `armedStreamIsFresh`: a stream that has not delivered its first
    /// buffer yet counts as active until it has been armed for `interval`.
    private func armedStreamIsActive(within interval: TimeInterval) -> Bool {
        let last = max(prerollLastBufferUptime.withLock { $0 }, prerollArmedUptime.withLock { $0 })
        let now = DispatchTime.now().uptimeNanoseconds
        guard last != 0, now >= last else { return false }
        return Double(now - last) / 1_000_000_000 <= interval
    }

    private func releaseArmedPrerollStream() {
        removeArmedConfigurationObserver()
        stopPrerollWatchdog()
    }

    /// `preparationGeneration` is the generation the armed stream was prepared in. A failure
    /// reported by this observer only counts while that generation is current, so a callback
    /// of an engine that an input or preference change already replaced cannot tear down the
    /// replacement or use up its retry budget.
    private func installArmedConfigurationObserver(
        for engine: AVAudioEngine,
        tapFormat: AVAudioFormat,
        preparationGeneration: UInt64
    ) {
        removeArmedConfigurationObserver()
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: recoveryNotificationQueue
        ) { [weak self, weak engine] _ in
            if let engine {
                let liveTapFormat = Self.tapFormat(for: engine.inputNode.outputFormat(forBus: 0))
                if MicrophonePrerollConfigurationChangePolicy.isFormatPreserving(
                    engineIsRunning: engine.isRunning,
                    tapSampleRate: tapFormat.sampleRate,
                    tapChannelCount: tapFormat.channelCount,
                    liveSampleRate: liveTapFormat.sampleRate,
                    liveChannelCount: liveTapFormat.channelCount
                ) {
                    logger.info("Ignoring format-preserving configuration change on the armed pre-roll input")
                    return
                }
            }
            self?.handlePrerollStreamFailure(
                reason: "configuration-change",
                streamGeneration: preparationGeneration
            )
        }
        let isStillCurrent = engineLock.withLock { () -> Bool in
            guard MicrophonePrerollStreamScopePolicy.isCurrent(
                streamGeneration: preparationGeneration,
                currentGeneration: preparedInputGeneration
            ) else {
                return false
            }
            armedConfigChangeObserver = observer
            return true
        }
        // The stream was invalidated while the observer was being installed; nothing would
        // remove it later.
        if !isStillCurrent {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func removeArmedConfigurationObserver() {
        let observer = engineLock.withLock { () -> NSObjectProtocol? in
            let observer = armedConfigChangeObserver
            armedConfigChangeObserver = nil
            return observer
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func startPrerollWatchdogIfNeeded() {
        engineLock.withLock {
            guard prerollWatchdog == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: recordingStartQueue)
            timer.schedule(
                deadline: .now() + Self.prerollWatchdogInterval,
                repeating: Self.prerollWatchdogInterval,
                leeway: .milliseconds(500)
            )
            timer.setEventHandler { [weak self] in
                self?.checkPrerollStreamHealth()
            }
            prerollWatchdog = timer
            timer.resume()
        }
    }

    private func stopPrerollWatchdog() {
        let timer = engineLock.withLock { () -> DispatchSourceTimer? in
            let timer = prerollWatchdog
            prerollWatchdog = nil
            return timer
        }
        timer?.cancel()
    }

    /// Runs on `recordingStartQueue`. A dead armed stream delivers nothing, so the ring would
    /// silently stay empty; detect that and re-arm within the failure budget.
    private func checkPrerollStreamHealth() {
        guard allowsInputPreparation, !hasPendingRecordingStart else { return }
        guard hasStreamingPreparedInput() else {
            stopPrerollWatchdog()
            return
        }
        // Automatic selection follows the system default; a changed default is not a failure.
        if releaseStreamingInputIfNoLongerWanted() {
            performRecordingInputPreparationIfEligible()
            return
        }
        guard !armedStreamIsActive(within: Self.prerollStallThreshold) else { return }
        handlePrerollStreamFailure(reason: "stalled")
    }

    /// `streamGeneration` binds a callback to the stream that reported it. Callers that look at
    /// the current stream (the watchdog) pass nil.
    private func handlePrerollStreamFailure(reason: String, streamGeneration: UInt64? = nil) {
        recordingStartQueue.async { [weak self] in
            guard let self,
                  self.allowsInputPreparation,
                  !self.hasPendingRecordingStart,
                  self.hasStreamingPreparedInput() else {
                return
            }
            if let streamGeneration {
                let currentGeneration = self.engineLock.withLock { self.preparedInputGeneration }
                guard MicrophonePrerollStreamScopePolicy.isCurrent(
                    streamGeneration: streamGeneration,
                    currentGeneration: currentGeneration
                ) else {
                    logger.info("Ignoring \(reason, privacy: .public) of a pre-roll stream that was already replaced")
                    return
                }
            }
            self.invalidatePreparedRecordingInputs(reason: "preroll-stream-\(reason)")
            self.scheduleRearmAfterPrerollFailure(reason: reason)
        }
    }

    private func handlePrerollArmingFailure(_ error: Error) {
        scheduleRearmAfterPrerollFailure(reason: "arming-failed: \(error.localizedDescription)")
    }

    private func scheduleRearmAfterPrerollFailure(reason: String) {
        let decision = prerollLifecycle.withLock {
            $0.rearmPolicy.recordFailure(at: CFAbsoluteTimeGetCurrent())
        }
        switch decision {
        case .retry(let delay):
            logger.warning(
                "Mic pre-roll stream failed (\(reason, privacy: .public)); re-arming in \(delay, privacy: .public)s"
            )
            scheduleRecordingInputPreparation(after: delay)
        case .giveUp:
            logger.error(
                "Mic pre-roll disarmed after repeated stream failures (\(reason, privacy: .public)); using the normal prewarm until the setting, input, or power state changes"
            )
            scheduleRecordingInputPreparation(after: 0)
        }
    }

    /// Prepends the armed ring buffer to the recording that just claimed the running input.
    /// Samples delivered from here on go straight to the recording, so the stitch is gapless.
    private func handOffPrerollToRecording() {
        let requestUptime = bufferLock.withLock { recordingRequestUptimeNanoseconds }
        var handedOff = false
        var heldSampleCount = 0
        processingQueue.sync {
            guard isPrerollCaptureArmed else { return }
            isPrerollCaptureArmed = false
            prerollArmedMirror.withLock { $0 = false }
            handedOff = true
            var samples = prerollRing.drain()
            heldSampleCount = samples.count
            guard !samples.isEmpty else { return }
            let gain = microphoneGain
            let unboostedSamples: [Float]? = gain.mode == .off ? nil : samples
            let boostResult = microphoneBoostProcessor.processInPlace(&samples, gain: gain)
            bufferLock.withLock {
                sampleBuffer.append(contentsOf: samples)
                if let unboostedSamples {
                    unboostedInput.append(unboostedSamples, inputRMS: boostResult.inputRMS, gain: boostResult.gain)
                } else {
                    unboostedInput = UnboostedInput()
                }
                if boostResult.inputRMS > _peakRawAudioLevel { _peakRawAudioLevel = boostResult.inputRMS }
            }
            recoveryAudioStore.append(samples)
        }
        guard handedOff else { return }

        let requestAgeMs = Self.elapsedMilliseconds(
            from: requestUptime,
            to: DispatchTime.now().uptimeNanoseconds
        ) ?? 0
        let heldMs = Double(heldSampleCount) / Self.targetSampleRate * 1000
        // Audio older than the request: the part of the ring that was captured before the press.
        let prerollMs = max(0, heldMs - requestAgeMs)
        bufferLock.withLock {
            hasLoggedFirstConvertedSample = true
            prerollHeadSampleCount = min(
                sampleBuffer.count,
                Int((prerollMs / 1000 * Self.targetSampleRate).rounded())
            )
        }
        prerollHandoffState.withLock { state in
            state.prerollMilliseconds = prerollMs
            state.readinessSignalPending = true
        }
        logger.info(
            "Mic pre-roll handed off: prerollMs=\(Self.formatMilliseconds(prerollMs), privacy: .public), heldMs=\(Self.formatMilliseconds(heldMs), privacy: .public), requestAgeMs=\(Self.formatMilliseconds(requestAgeMs), privacy: .public), sampleCount=\(heldSampleCount, privacy: .public)"
        )
        logger.info(
            "First recording audio buffer appended: requestToFirstBufferMs=\(Self.formatMilliseconds(requestAgeMs), privacy: .public), sampleCount=\(heldSampleCount, privacy: .public), preroll=true"
        )
    }

    /// The stream was already live, so readiness is signaled once the start is committed
    /// instead of waiting for a new buffer.
    private func signalPrerollReadinessIfNeeded() {
        let isPending = prerollHandoffState.withLock { state -> Bool in
            let isPending = state.readinessSignalPending
            state.readinessSignalPending = false
            return isPending
        }
        guard isPending else { return }
        let readyUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [weak self] in
            self?.onFirstRecordingAudioBuffer?(readyUptimeNanoseconds)
        }
    }

    /// Keeps the running built-in engine armed after a recording instead of tearing it down.
    private func keepBuiltInPrerollInputArmed(_ engine: AVAudioEngine) -> Bool {
        let preparationGeneration = engineLock.withLock { preparedInputGeneration }
        guard isMicrophonePrerollActive,
              let deviceID = defaultInputPreparationDeviceID(),
              prerollLifecycle.withLock({ $0.unsupportedBuiltInDeviceID != deviceID }),
              !startSupervisor.isStarting(engine),
              engine.isRunning,
              !engine.inputNode.isVoiceProcessingEnabled else {
            return false
        }
        let format = engine.inputNode.outputFormat(forBus: 0)
        let input = preparedInputID(for: deviceID)
        // Everything delivered before this point belongs to the recording that just stopped.
        setPrerollCaptureArmed(true, retainingLastBuffer: true)
        var otherStreamingInputIsPrepared = false
        let stored = engineLock.withLock { () -> Bool in
            guard preparedInputGeneration == preparationGeneration,
                  audioEngine == nil,
                  preparedDefaultInput == nil else {
                otherStreamingInputIsPrepared = preparedDefaultInput?.isStreaming == true
                    || preparedInputOnlyCapture?.isStreaming == true
                return false
            }
            preparedDefaultInput = PreparedDefaultInput(
                engine: engine,
                input: input,
                tapFormat: Self.tapFormat(for: format),
                isStreaming: true
            )
            return true
        }
        guard stored else {
            // Never disarm a different prepared stream that is already feeding the ring.
            if MicrophonePrerollRearmStoreFailurePolicy.shouldDisarmCapture(
                otherStreamingInputIsPrepared: otherStreamingInputIsPrepared
            ) {
                setPrerollCaptureArmed(false)
            }
            return false
        }
        installArmedConfigurationObserver(
            for: engine,
            tapFormat: Self.tapFormat(for: format),
            preparationGeneration: preparationGeneration
        )
        startPrerollWatchdogIfNeeded()
        logger.info("Mic pre-roll re-armed after recording: transport=builtIn")
        return true
    }

    /// Keeps the running input-only session armed after a recording instead of stopping it.
    private func keepInputOnlyPrerollArmed(_ session: AudioInputCaptureSession) -> Bool {
        let preparationGeneration = engineLock.withLock { preparedInputGeneration }
        let sessionDeviceID = engineLock.withLock { activeInputOnlyDeviceID }
        guard let deviceID = prerollInputOnlyDeviceID(), sessionDeviceID == deviceID else {
            return false
        }
        let input = preparedInputID(for: deviceID)
        setPrerollCaptureArmed(true, retainingLastBuffer: true)
        var otherStreamingInputIsPrepared = false
        let stored = engineLock.withLock { () -> Bool in
            guard preparedInputGeneration == preparationGeneration,
                  audioEngine == nil,
                  inputCaptureSession == nil,
                  preparedInputOnlyCapture == nil else {
                otherStreamingInputIsPrepared = preparedDefaultInput?.isStreaming == true
                    || preparedInputOnlyCapture?.isStreaming == true
                return false
            }
            preparedInputOnlyCapture = PreparedInputOnlyCapture(session: session, input: input, isStreaming: true)
            activeInputOnlyDeviceID = nil
            return true
        }
        guard stored else {
            // Never disarm a different prepared stream that is already feeding the ring.
            if MicrophonePrerollRearmStoreFailurePolicy.shouldDisarmCapture(
                otherStreamingInputIsPrepared: otherStreamingInputIsPrepared
            ) {
                setPrerollCaptureArmed(false)
            }
            return false
        }
        startPrerollWatchdogIfNeeded()
        logger.info("Mic pre-roll re-armed after recording: transport=inputOnly")
        return true
    }

    private func waitForRecordingInputPreparationCleanup() async {
        await withCheckedContinuation { continuation in
            recordingStartQueue.async {
                continuation.resume()
            }
        }
    }

    /// Thread-safe snapshot of the current recording buffer for streaming transcription.
    func getCurrentBuffer() -> [Float] {
        bufferLock.lock()
        let copy = Array(sampleBuffer)
        bufferLock.unlock()
        return copy
    }

    /// Returns at most the last `maxDuration` seconds of audio for streaming.
    func getRecentBuffer(maxDuration: TimeInterval) -> [Float] {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        let maxSamples = Int(maxDuration * Self.targetSampleRate)
        if sampleBuffer.count <= maxSamples { return sampleBuffer }
        return Array(sampleBuffer.suffix(maxSamples))
    }

    /// Returns audio appended since `sampleOffset` and the updated absolute offset.
    func getBufferDelta(since sampleOffset: Int) -> (samples: [Float], nextOffset: Int) {
        bufferLock.lock()
        defer { bufferLock.unlock() }

        let clampedOffset = max(0, min(sampleOffset, sampleBuffer.count))
        let samples = Array(sampleBuffer.dropFirst(clampedOffset))
        return (samples, sampleBuffer.count)
    }

    /// Total duration of the recorded audio in seconds.
    var totalBufferDuration: TimeInterval {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return Double(sampleBuffer.count) / Self.targetSampleRate
    }

    /// Duration of audio captured since the recording was requested. Excludes the handed-off
    /// pre-roll, so the short-speech stop grace still waits for audio from after the press.
    private var postRequestBufferDuration: TimeInterval {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return Double(max(0, sampleBuffer.count - prerollHeadSampleCount)) / Self.targetSampleRate
    }

    /// Build a mono tap format from a (possibly multi-channel) input format.
    ///
    /// AVAudioConverter silently produces zero-filled output when asked to downmix
    /// non-standard multi-channel layouts (e.g. 6-channel USB interfaces like
    /// Focusrite Scarlett) to mono. By requesting a mono tap format, AVAudioEngine
    /// performs the channel downmix internally — which handles arbitrary layouts
    /// correctly — and the converter only needs to resample.
    private static func tapFormat(for inputFormat: AVAudioFormat) -> AVAudioFormat {
        if inputFormat.channelCount == 3 {
            return inputFormat
        }
        if inputFormat.channelCount > 1,
           let mono = AVAudioFormat(
               commonFormat: .pcmFormatFloat32,
               sampleRate: inputFormat.sampleRate,
               channels: 1,
               interleaved: false
           ) {
            return mono
        }
        return inputFormat
    }

    func startRecording(requestUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds) throws {
        try performStartRecording(
            requestUptimeNanoseconds: requestUptimeNanoseconds,
            shouldCancel: { false },
            commitStart: { true }
        )
    }

    func startRecordingAsync(
        requestUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) async throws {
        try await runRecordingStart(
            requestID: registerRecordingStart(),
            requestUptimeNanoseconds: requestUptimeNanoseconds
        )
    }

    /// Starts recording without waiting for the caller's actor. The request is registered before
    /// this returns, so `cancelPendingRecordingStart()` reaches it from then on.
    func beginRecordingStart(requestUptimeNanoseconds: UInt64) -> Task<Void, Error> {
        let requestID = registerRecordingStart()
        return Task.detached(priority: .userInitiated) { [self] in
            try await runRecordingStart(
                requestID: requestID,
                requestUptimeNanoseconds: requestUptimeNanoseconds
            )
        }
    }

    private func registerRecordingStart() -> UInt64 {
        asyncRecordingStartState.withLock { state -> UInt64 in
            state.nextRequestID &+= 1
            state.activeRequestID = state.nextRequestID
            state.isCancelled = false
            state.isCommitted = false
            return state.nextRequestID
        }
    }

    private func runRecordingStart(requestID: UInt64, requestUptimeNanoseconds: UInt64) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                recordingStartQueue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    defer {
                        self.asyncRecordingStartState.withLock { state in
                            if state.activeRequestID == requestID {
                                state.activeRequestID = nil
                                state.isCancelled = false
                                state.isCommitted = false
                            }
                        }
                    }

                    do {
                        try self.performStartRecording(
                            requestUptimeNanoseconds: requestUptimeNanoseconds,
                            shouldCancel: { [weak self] in
                                self?.isRecordingStartCancelled(requestID: requestID) ?? true
                            },
                            commitStart: { [weak self] in
                                self?.commitRecordingStart(requestID: requestID) ?? false
                            }
                        )
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            asyncRecordingStartState.withLock { state in
                guard state.activeRequestID == requestID, !state.isCommitted else { return }
                state.isCancelled = true
            }
        }
    }

    func cancelPendingRecordingStart() {
        asyncRecordingStartState.withLock { state in
            guard state.activeRequestID != nil, !state.isCommitted else { return }
            state.isCancelled = true
        }
    }

    private func isRecordingStartCancelled(requestID: UInt64) -> Bool {
        asyncRecordingStartState.withLock { state in
            state.activeRequestID != requestID || state.isCancelled
        }
    }

    private func commitRecordingStart(requestID: UInt64) -> Bool {
        asyncRecordingStartState.withLock { state in
            guard state.activeRequestID == requestID,
                  !state.isCancelled,
                  !state.isCommitted else {
                return false
            }
            state.isCommitted = true
            return true
        }
    }

    private func throwIfRecordingStartCancelled(_ shouldCancel: () -> Bool) throws {
        if shouldCancel() {
            throw CancellationError()
        }
    }

    static func readinessDeadlineForSilentStreamRebuild(
        _ deadline: TimeInterval?,
        now: TimeInterval
    ) -> TimeInterval {
        max(deadline ?? now, now + bluetoothSilentStreamRebuildBudget)
    }

    private func throwIfRecordingStartExpired(_ deadline: TimeInterval?) throws {
        guard let deadline, CFAbsoluteTimeGetCurrent() >= deadline else { return }
        throw AudioRecordingError.noAudioData
    }

    private func waitBeforeRecordingStartRetry(
        _ delay: TimeInterval,
        readinessDeadline: TimeInterval?,
        shouldCancel: () -> Bool
    ) throws {
        let requestedEnd = CFAbsoluteTimeGetCurrent() + delay
        let end = min(requestedEnd, readinessDeadline ?? requestedEnd)
        while CFAbsoluteTimeGetCurrent() < end {
            try throwIfRecordingStartCancelled(shouldCancel)
            let remaining = end - CFAbsoluteTimeGetCurrent()
            Thread.sleep(forTimeInterval: min(0.01, max(0, remaining)))
        }
        try throwIfRecordingStartCancelled(shouldCancel)
        try throwIfRecordingStartExpired(readinessDeadline)
    }

    private func performStartRecording(
        requestUptimeNanoseconds: UInt64,
        shouldCancel: @escaping () -> Bool,
        commitStart: @escaping () -> Bool
    ) throws {
        try throwIfRecordingStartCancelled(shouldCancel)
        guard hasMicrophonePermission else {
            throw AudioRecordingError.microphonePermissionDenied
        }
        let readinessDeadline = requiresInitialInputReadiness
            ? CFAbsoluteTimeGetCurrent() + Self.bluetoothInputReadinessTimeout
            : nil

        // Clear any terminal-recovery error from a previous session so the
        // view model doesn't see a stale failure on the first buffer update. Without one, the
        // start does not wait for the main thread, which is drawing the indicator right now.
        if hasUnclearedRecoveryError.withLock({ $0 }) {
            publishRecoveryError(nil)
        }

        try validateRecordingInputAvailability()
        try throwIfRecordingStartCancelled(shouldCancel)
        try throwIfRecordingStartExpired(readinessDeadline)
        prerollHandoffState.withLock { $0 = PrerollHandoffState() }
        let recordingID = engineLock.withLock { () -> UInt64 in
            self.recordingID &+= 1
            return self.recordingID
        }
        clearRecordingBuffer(requestUptimeNanoseconds: requestUptimeNanoseconds)
        // The store's queue opens the file before it appends the audio that arrives meanwhile.
        recoveryAudioStore.startNewRecordingInBackground { [weak self] recoveryURLs in
            DispatchQueue.main.async {
                // A discard on the main thread can be newer than this list, so read it again.
                guard let self, self.recoverableRecordingURLs != recoveryURLs else { return }
                self.publishRecoverableRecordingURLs(self.recoveryAudioStore.recoveryURLs)
            }
        }

        let routeActivationRequest = selectedRouteActivationRequest
        outputVolumeGuard.captureBaseline()

        guard inputActivationGuard.activateIfNeeded(
            deviceID: routeActivationRequest.inputDeviceID,
            usesBluetoothTransport: routeActivationRequest.usesBluetoothTransport,
            reason: "recording-start"
        ) else {
            outputVolumeGuard.restoreIfRaised(reason: "recording-start-input-activation-failed")
            outputVolumeGuard.clear()
            discardActiveRecoveryRecording(keepingLatest: true)
            throw AudioRecordingError.audioRoutingConflict
        }

        let hasRunningPreparedInput = engineLock.withLock {
            self.preparedBluetoothInput?.deviceID == routeActivationRequest.inputDeviceID
                && self.preparedBluetoothInput?.engine.isRunning == true
        }
        do {
            if !hasRunningPreparedInput {
                try waitForBluetoothRouteStabilizationIfNeeded(
                    inputDeviceID: routeActivationRequest.inputDeviceID,
                    usesBluetoothTransport: routeActivationRequest.usesBluetoothTransport,
                    reason: "recording-start",
                    readinessDeadline: readinessDeadline,
                    shouldCancel: shouldCancel
                )
            }
        } catch {
            outputVolumeGuard.restoreIfRaised(reason: "recording-start-route-stabilization-failed")
            outputVolumeGuard.clear()
            inputActivationGuard.restore(reason: "recording-start-route-stabilization-failed")
            discardActiveRecoveryRecording(keepingLatest: true)
            throw error
        }
        do {
            try throwIfRecordingStartCancelled(shouldCancel)
            try throwIfRecordingStartExpired(readinessDeadline)
        } catch {
            outputVolumeGuard.restoreIfRaised(reason: "recording-start-cancelled")
            outputVolumeGuard.clear()
            inputActivationGuard.restore(reason: "recording-start-cancelled")
            discardActiveRecoveryRecording(keepingLatest: true)
            throw error
        }

        if let startRecordingOverride {
            bufferLock.lock()
            sampleBuffer.removeAll()
            unboostedInput = UnboostedInput()
            prerollHeadSampleCount = 0
            _peakRawAudioLevel = 0
            bufferLock.unlock()
            do {
                try startRecordingOverride()
                try throwIfRecordingStartCancelled(shouldCancel)
                guard commitStart() else { throw CancellationError() }
                outputVolumeGuard.restoreIfRaised(reason: "recording-start-override")
                outputVolumeGuard.clear()
                setRecordingActive(true)
            } catch {
                outputVolumeGuard.restoreIfRaised(reason: "recording-start-override-failed")
                outputVolumeGuard.clear()
                inputActivationGuard.restore(reason: "recording-start-override-failed")
                discardActiveRecoveryRecording(keepingLatest: true)
                throw error
            }
            return
        }

        // Evaluate the route once: the system default can change at any time, and the armed
        // input must match the route this recording actually uses.
        let captureRoute = effectiveCaptureRoute
        releaseArmedPrerollInputIfRouteMismatch(route: captureRoute)

        if case .inputOnlyDevice(let inputOnlyDeviceID) = captureRoute {
            do {
                var usedPreparedInput: PreparedInputID?
                do {
                    if let preparedInput = claimPreparedInputOnlyCaptureIfEligible(deviceID: inputOnlyDeviceID) {
                        do {
                            try startPreparedInputOnlyRecording(
                                preparedInput,
                                label: "recording",
                                shouldCancel: shouldCancel
                            )
                            usedPreparedInput = preparedInput.input
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            logger.warning(
                                "recording prepared input was stale; retrying with cold-start fallback: \(error.localizedDescription, privacy: .public)"
                            )
                            disarmPrerollCaptureIfNeeded()
                            try startInputOnlyRecording(
                                deviceID: inputOnlyDeviceID,
                                label: "recording-cold-fallback",
                                shouldCancel: shouldCancel
                            )
                        }
                    } else {
                        try startInputOnlyRecording(
                            deviceID: inputOnlyDeviceID,
                            label: "recording",
                            shouldCancel: shouldCancel
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    guard let refreshedDeviceID = adoptRefreshedSelectedInputDeviceID(
                        afterFailureOf: inputOnlyDeviceID
                    ) else {
                        throw error
                    }
                    disarmPrerollCaptureIfNeeded()
                    try startInputOnlyRecording(
                        deviceID: refreshedDeviceID,
                        label: "recording-refreshed-device",
                        shouldCancel: shouldCancel
                    )
                }
                try throwIfRecordingStartCancelled(shouldCancel)
                guard commitStart() else { throw CancellationError() }
                signalPrerollReadinessIfNeeded()
                outputVolumeGuard.restoreIfRaised(reason: "recording-start")
                outputVolumeGuard.clear()
                setRecordingActive(true)
                watchForFirstAudio(recordingID: recordingID, preparedInput: usedPreparedInput)
            } catch {
                cleanupAfterFailedInputOnlyStart()
                discardActiveRecoveryRecording(keepingLatest: true)
                rearmMicrophonePrerollAfterFailedStartIfNeeded()
                throw error
            }
            return
        }

        let preparedBluetoothInput = claimPreparedBluetoothInputIfEligible()
        let preparedDefaultInput = preparedBluetoothInput == nil
            ? claimPreparedDefaultInputIfEligible()
            : nil
        let engine = preparedBluetoothInput?.engine ?? preparedDefaultInput?.engine ?? AVAudioEngine()
        if preparedBluetoothInput == nil, preparedDefaultInput == nil {
            engineLock.withLock {
                audioEngine = engine
                inputCaptureSession = nil
                startupConfigurationChangeGuard = nil
            }
        }
        recoveryCoordinator.beginStarting()
        installConfigurationObserver(for: engine)

        do {
            if hasRunningPreparedInput, preparedBluetoothInput == nil {
                try waitForBluetoothRouteStabilizationIfNeeded(
                    inputDeviceID: routeActivationRequest.inputDeviceID,
                    usesBluetoothTransport: routeActivationRequest.usesBluetoothTransport,
                    reason: "recording-cold-fallback",
                    readinessDeadline: readinessDeadline,
                    shouldCancel: shouldCancel
                )
            }
            if let preparedBluetoothInput {
                try startPreparedBluetoothEngineWithFallback(
                    preparedBluetoothInput,
                    label: "recording",
                    readinessDeadline: readinessDeadline,
                    shouldCancel: shouldCancel
                )
            } else if let preparedDefaultInput {
                try startPreparedDefaultEngineWithFallback(
                    preparedDefaultInput,
                    label: "recording",
                    readinessDeadline: readinessDeadline,
                    shouldCancel: shouldCancel
                )
            } else {
                try startEngineWithRecovery(
                    engine,
                    label: "recording",
                    readinessDeadline: readinessDeadline,
                    shouldCancel: shouldCancel
                )
            }

            if recoveryCoordinator.finishStartingSuccessfully() == .performImmediateRecovery {
                guard let currentEngine = engineLock.withLock({ audioEngine }) else {
                    throw AudioRecordingError.engineStartFailed("Recording engine disappeared during startup recovery")
                }
                if consumeStartupConfigurationChangeGuardIfNeeded(for: currentEngine) {
                    logger.info("Ignoring benign post-start audio engine configuration change after tap renegotiation")
                } else {
                    logger.warning("Audio engine configuration changed while recording was starting, restarting with fresh input format")
                    try restartEngineWithRecovery(
                        currentEngine,
                        label: "recording-startup",
                        readinessDeadline: readinessDeadline,
                        shouldCancel: shouldCancel
                    )
                }
                scheduleRecoveryIfNeeded(recoveryCoordinator.finishRecovery())
            }

            try throwIfRecordingStartCancelled(shouldCancel)
            guard commitStart() else { throw CancellationError() }
            finishBluetoothInputStartupIfNeeded()
            signalPrerollReadinessIfNeeded()
            outputVolumeGuard.restoreIfRaised(reason: "recording-start")
            outputVolumeGuard.clear()
            setRecordingActive(true)
            let usesPreparedEngine = preparedDefaultInput.map { input in
                engineLock.withLock { audioEngine === input.engine }
            } ?? false
            watchForFirstAudio(
                recordingID: recordingID,
                preparedInput: usesPreparedEngine ? preparedDefaultInput?.input : nil
            )
        } catch {
            let failedEngine = engineLock.withLock { audioEngine } ?? engine
            cleanupAfterFailedStart(failedEngine)
            discardActiveRecoveryRecording(keepingLatest: true)
            rearmMicrophonePrerollAfterFailedStartIfNeeded()
            throw error
        }
    }

    func stopRecording(
        policy: StopPolicy,
        bluetoothBehavior: BluetoothStopBehavior = .keepPrepared
    ) async -> [Float] {
#if DEBUG
        testingLastBluetoothStopBehavior = bluetoothBehavior
#endif
        if let stopRecordingOverride {
            outputVolumeGuard.captureBaseline()
            let samples = await stopRecordingOverride(policy)
            outputVolumeGuard.restoreIfRaised(reason: "recording-stop-override")
            outputVolumeGuard.clear()
            inputActivationGuard.restore(reason: "recording-stop-override")
            let rms: Float
            if samples.isEmpty {
                rms = 0
            } else {
                rms = sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
            }
            let normalizedLevel = AudioLevelMeter.normalizedLevel(rms: rms)

            bufferLock.withLock {
                _peakRawAudioLevel = rms
            }

            setLastStopGraceCaptureApplied(false)
            setLastStopReleaseTail(.notRequested)
            setLastStopUsedVoiceProcessing(false)
            setRecordingActive(false)
            resetAudioLevelPublishing()
            DispatchQueue.main.async { [weak self] in
                self?.audioLevel = normalizedLevel
                self?.rawAudioLevel = rms
            }
            return samples
        }

        // From here until the stop has finished (grace wait, re-arm, finalization) input
        // preparation stays blocked: the recording is inactive and its engine detached, but a
        // second armed stream would collide with the re-arm below.
        // A Bluetooth release stop re-arms nothing and cancels in-flight preparation itself
        // (see below), so it does not block preparation and never replays a rejected one.
        let stopBlocksPreparation = bluetoothBehavior != .release
        recordingStopTracker.withLock { $0.begin(blocksPreparation: stopBlocksPreparation) }
        defer {
            if recordingStopTracker.withLock({ $0.end(blocksPreparation: stopBlocksPreparation) }) {
                scheduleRecordingInputPreparationRejectedDuringStop()
            }
        }

        // Atomically claim the engine - only the first concurrent caller proceeds
        let capture: (engine: AVAudioEngine?, inputCaptureSession: AudioInputCaptureSession?) = engineLock.withLock {
            let capture = (engine: audioEngine, inputCaptureSession: inputCaptureSession)
            recordingID &+= 1
            audioEngine = nil
            inputCaptureSession = nil
            startupConfigurationChangeGuard = nil
            return capture
        }
        let silentPreparedInput = endFirstAudioWatch()
        setLastStopUsedVoiceProcessing(capture.engine.map(engineUsesVoiceProcessing) ?? false)
        guard capture.inputCaptureSession != nil || capture.engine != nil else {
            setRecordingActive(false)
            if bluetoothBehavior == .release {
                invalidatePreparedRecordingInputs(reason: "bluetooth-recording-release-without-engine")
                await waitForRecordingInputPreparationCleanup()
            }
            outputVolumeGuard.clear()
            return []
        }
        // The recording stays active through the short-speech grace and the release tail, so
        // the audio still arriving goes into the recording and never into the pre-roll ring.
        await captureAudioAfterStopRequest(policy: policy)
        if let silentPreparedInput, !hasReceivedFirstAudio {
            disablePreparation(for: silentPreparedInput, reason: "its recording ended without audio")
        }
        setRecordingActive(false)
        if let inputCaptureSession = capture.inputCaptureSession {
            recoveryCoordinator.transitionToIdle()
            removeConfigurationObserver()
            outputVolumeGuard.captureBaseline()
            notePrerollRecoveryIfRecordingDeliveredAudio()
            if !keepInputOnlyPrerollArmed(inputCaptureSession) {
                stopCaptureSession(inputCaptureSession)
            }
            engineLock.withLock { activeInputOnlyDeviceID = nil }
            outputVolumeGuard.restoreIfRaised(reason: "recording-stop")
            outputVolumeGuard.clear()
            inputActivationGuard.restore(reason: "recording-stop")
            processingQueue.sync { }

            let samples = drainSampleBuffer()

            resetAudioLevelPublishing()
            DispatchQueue.main.async { [weak self] in
                self?.audioLevel = 0
                self?.rawAudioLevel = 0
            }

            scheduleRecordingInputPreparation(after: Self.postRecordingInputPreparationDelay)

            return samples
        }

        guard let engine = capture.engine else { return [] }

        recoveryCoordinator.transitionToIdle()

        removeConfigurationObserver()
        outputVolumeGuard.captureBaseline()
        if bluetoothBehavior == .release {
            invalidatePreparedRecordingInputs(reason: "bluetooth-recording-release")
            await waitForRecordingInputPreparationCleanup()
        }
        notePrerollRecoveryIfRecordingDeliveredAudio()
        let keptPreparedInput = bluetoothBehavior == .keepPrepared
            && keepBluetoothInputPrepared(engine)
        let keptPrerollInput = !keptPreparedInput
            && bluetoothBehavior == .keepPrepared
            && keepBuiltInPrerollInputArmed(engine)
        if !keptPreparedInput && !keptPrerollInput {
            processingQueue.sync {
                bluetoothInputStartupTracker.reset()
            }
            if bluetoothBehavior == .keepPrepared,
               !engineUsesVoiceProcessing(engine),
               defaultInputPreparationDeviceID() != nil {
                // Stopping an engine that is bound to its input takes 20 to 30 ms, and the
                // recording is complete by now: its transcription starts meanwhile. Starts and
                // preparations use the same queue, so the next one still waits for the stop.
                retireCaptureStream(engine)
                recordingStartQueue.async { [self] in
                    teardownStoppedRecordingEngine(engine)
                }
            } else {
                teardownStoppedRecordingEngine(engine)
            }
        } else {
            restoreAudioGuardsAfterStop(releasesInputActivation: !keptPreparedInput)
        }

        // Flush pending audio processing before grabbing the buffer
        processingQueue.sync { }

        let samples = drainSampleBuffer()

        resetAudioLevelPublishing()
        DispatchQueue.main.async { [weak self] in
            self?.audioLevel = 0
            self?.rawAudioLevel = 0
        }

        if bluetoothBehavior == .keepPrepared {
            scheduleRecordingInputPreparation(after: Self.postRecordingInputPreparationDelay)
        }

        return samples
    }

    /// Keep the working stream but discard all audio between dictations.
    private func keepBluetoothInputPrepared(_ engine: AVAudioEngine) -> Bool {
        let preparationGeneration = engineLock.withLock { preparedInputGeneration }
        guard let deviceID = bluetoothInputPreparationDeviceID(),
              !startSupervisor.isStarting(engine),
              engine.isRunning,
              defaultInputController.defaultInputDeviceID() == deviceID,
              let generation = bluetoothInputStartupTracker.currentGenerationIfAvailable else {
            return false
        }
        let format = engine.inputNode.outputFormat(forBus: 0)
        processingQueue.sync {
            bluetoothInputStartupTracker.disarm(generation: generation)
        }
        return engineLock.withLock {
            guard preparedInputGeneration == preparationGeneration,
                  audioEngine == nil,
                  preparedBluetoothInput == nil else { return false }
            preparedBluetoothInput = PreparedBluetoothInput(
                engine: engine,
                deviceID: deviceID,
                tapFormat: Self.tapFormat(for: format),
                inputGeneration: generation
            )
            return true
        }
    }

    /// Re-setup the audio engine after a system configuration change (e.g. notification sound).
    /// Preserves already-buffered samples so no audio is lost.
    private func handleConfigurationChangeNotification() {
        scheduleRecoveryIfNeeded(recoveryCoordinator.noteConfigurationChange())
    }

    private func scheduleRecoveryIfNeeded(_ action: AudioEngineRecoveryAction) {
        switch action {
        case .none, .performImmediateRecovery:
            return
        case .schedule(let generation, let delay):
            recoveryQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.performScheduledRecovery(generation: generation)
            }
        case .fail(let failure):
            handleRecoveryFailure(failure)
        }
    }

    private func performScheduledRecovery(generation: UInt64) {
        guard recoveryCoordinator.beginScheduledRecovery(generation: generation) else { return }
        defer {
            scheduleRecoveryIfNeeded(recoveryCoordinator.finishRecovery())
        }

        let (engine, recordingID) = engineLock.withLock { (audioEngine, self.recordingID) }
        guard isRecordingActive, let engine else { return }

        if consumeStartupConfigurationChangeGuardIfNeeded(for: engine) {
            logger.info("Ignoring benign post-start audio engine configuration change after tap renegotiation")
            return
        }

        logger.warning("Audio engine configuration changed during recording, restarting engine")

        do {
            try restartEngineWithRecovery(
                engine,
                label: "config-change",
                shouldCancel: { [self] in !isCurrentRecording(recordingID) }
            )
            continueFirstAudioWatchAfterRestart(recordingID: recordingID)
        } catch is CancellationError {
            logger.info("Recording stopped while its audio engine was restarting")
        } catch {
            logger.error("Failed to restart audio engine after configuration change: \(error.localizedDescription)")
            // Without an engine the recording would go on without audio, and a start that is still
            // waiting for its first audio would never end.
            failRecording(recordingID, error: Self.recordingError(from: error))
        }
    }

    // MARK: - First audio

    private var hasReceivedFirstAudio: Bool {
        // The first buffer may still be queued; its delivery sets the flag.
        processingQueue.sync { }
        return bufferLock.withLock { hasLoggedFirstConvertedSample }
    }

    private func isCurrentRecording(_ id: UInt64) -> Bool {
        engineLock.withLock { recordingID == id }
    }

    private func currentCaptureInput() -> AnyObject? {
        engineLock.withLock { (audioEngine as AnyObject?) ?? (inputCaptureSession as AnyObject?) }
    }

    private static func recordingError(from error: Error) -> AudioRecordingError {
        error as? AudioRecordingError ?? .engineStartFailed(error.localizedDescription)
    }

    /// CoreAudio can report an input as started that never delivers audio, and dictation then
    /// stayed on "Preparing microphone" (#2378). If no audio arrives in time, an input that was
    /// set up ahead is replaced by a cold start, and a cold start ends with an error.
    /// Bluetooth starts wait for their audio themselves.
    private func watchForFirstAudio(
        recordingID: UInt64,
        preparedInput: PreparedInputID?,
        deadline: DispatchTime? = nil
    ) {
        guard !requiresInitialInputReadiness,
              isCurrentRecording(recordingID),
              let input = currentCaptureInput(),
              !bufferLock.withLock({ hasLoggedFirstConvertedSample }) else {
            firstAudioWatch.withLock { if $0?.recordingID == recordingID { $0 = nil } }
            return
        }
        let now = DispatchTime.now()
        let watch = FirstAudioWatch(
            id: now.uptimeNanoseconds,
            recordingID: recordingID,
            preparedInput: preparedInput,
            armedAt: now,
            deadline: deadline ?? now + (preparedInput == nil ? startTimeouts.cold : startTimeouts.prepared)
        )
        let isArmed = firstAudioWatch.withLock { current -> Bool in
            // A newer recording keeps its own watch.
            if let current, current.recordingID > recordingID { return false }
            current = watch
            return true
        }
        guard isArmed else { return }
        let inputID = ObjectIdentifier(input)
        recoveryQueue.asyncAfter(deadline: watch.deadline) { [weak self] in
            self?.checkFirstAudio(watchID: watch.id, inputID: inputID)
        }
    }

    private func checkFirstAudio(watchID: UInt64, inputID: ObjectIdentifier) {
        guard let watch = firstAudioWatch.withLock({ $0 }), watch.id == watchID,
              isRecordingActive, isCurrentRecording(watch.recordingID),
              let input = currentCaptureInput(), ObjectIdentifier(input) == inputID,
              !hasReceivedFirstAudio else { return }
        let recordingID = watch.recordingID
        guard let preparedInput = watch.preparedInput else {
            logger.error("The recording input delivered no audio; ending the recording")
            failRecording(recordingID, error: .noAudioData)
            return
        }
        disablePreparation(for: preparedInput, reason: "it started without delivering audio")
        do {
            if let engine = input as? AVAudioEngine {
                try restartEngineWithRecovery(
                    engine,
                    label: "recording-no-audio-cold-fallback",
                    shouldCancel: { [self] in !isCurrentRecording(recordingID) }
                )
            } else if let session = input as? AudioInputCaptureSession {
                try replaceInputOnlySession(
                    session,
                    deviceID: preparedInput.deviceID,
                    label: "recording-no-audio-cold-fallback"
                )
            }
            watchForFirstAudio(recordingID: recordingID, preparedInput: nil)
        } catch is CancellationError {
            logger.info("Recording stopped while its input was restarting")
        } catch {
            logger.error("Cold start after a silent prepared input failed: \(error.localizedDescription, privacy: .public)")
            failRecording(recordingID, error: Self.recordingError(from: error))
        }
    }

    /// Replaces the session of a running recording. The old one stays in place until then, so a
    /// stop that comes first is noticed.
    private func replaceInputOnlySession(
        _ session: AudioInputCaptureSession,
        deviceID: AudioDeviceID,
        label: String
    ) throws {
        stopCaptureSession(session)
        let replacement = try makeStartedInputOnlySession(
            deviceID: deviceID,
            label: label,
            shouldCancel: { [self] in currentCaptureInput() !== session }
        )
        let isInstalled = engineLock.withLock { () -> Bool in
            guard inputCaptureSession === session else { return false }
            inputCaptureSession = replacement
            return true
        }
        guard isInstalled else {
            stopCaptureSession(replacement)
            throw CancellationError()
        }
    }

    /// An engine that was replaced before the first audio still has to deliver it. Repeated
    /// configuration changes do not extend the time a cold start has.
    private func continueFirstAudioWatchAfterRestart(recordingID: UInt64) {
        guard let watch = firstAudioWatch.withLock({ $0 }), watch.recordingID == recordingID,
              !hasReceivedFirstAudio else { return }
        watchForFirstAudio(
            recordingID: recordingID,
            preparedInput: nil,
            deadline: watch.preparedInput == nil ? watch.deadline : nil
        )
    }

    /// Returns the prepared input of a recording that is stopped after a while without audio. The
    /// stop still waits for audio, so only its end shows whether the input stayed silent.
    private func endFirstAudioWatch() -> PreparedInputID? {
        let watch = firstAudioWatch.withLock { watch in
            defer { watch = nil }
            return watch
        }
        guard let watch,
              DispatchTime.now() >= watch.armedAt + Self.minimumSilenceForPreparedInputFailure else { return nil }
        return watch.preparedInput
    }

    private func handleRecoveryFailure(_ failure: AudioEngineRecoveryFailure) {
        let error: AudioRecordingError
        switch failure {
        case .configurationChangeBurstLimitExceeded:
            logger.error("Audio engine recovery circuit breaker tripped after repeated configuration changes")
            if hasExplicitDeviceSelection {
                error = .audioRoutingConflict
            } else {
                error = .engineStartFailed("Audio engine kept restarting after repeated configuration changes")
            }
        }

        failRecording(engineLock.withLock { recordingID }, error: error)
    }

    /// Ends the recording that a recovery belongs to. Starts use the same queue, so the next one
    /// waits until the input, the buffer and the recovery audio of this one are dealt with. The
    /// recovery queue must not wait here: an engine can post its configuration changes to it from
    /// a start and block until they are handled.
    private func failRecording(_ id: UInt64, error: AudioRecordingError) {
        recordingStartQueue.async { [weak self] in
            self?.failActiveRecordingDueToRecovery(error, recordingID: id)
        }
    }

    /// Does nothing when a stop already took the input, or when another recording has started.
    private func failActiveRecordingDueToRecovery(_ error: AudioRecordingError, recordingID id: UInt64) {
        let capture = engineLock.withLock { () -> (engine: AVAudioEngine?, session: AudioInputCaptureSession?)? in
            guard recordingID == id else { return nil }
            recordingID &+= 1
            let capture = (engine: audioEngine, session: inputCaptureSession)
            audioEngine = nil
            inputCaptureSession = nil
            activeInputOnlyDeviceID = nil
            startupConfigurationChangeGuard = nil
            return capture
        }
        guard let capture else { return }
        let engine = capture.engine
        firstAudioWatch.withLock { $0 = nil }
        setRecordingActive(false)
        recoveryCoordinator.transitionToIdle()
        removeConfigurationObserver()
        outputVolumeGuard.captureBaselineIfNeeded()
        if let session = capture.session { stopCaptureSession(session) }
        if let engine {
            teardownEngine(engine)
            engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)
        }
        outputVolumeGuard.restoreIfRaised(reason: "recording-recovery-failure")
        outputVolumeGuard.clear()
        inputActivationGuard.restore(reason: "recording-recovery-failure")
        processingQueue.sync { bluetoothInputStartupTracker.reset() }
        resetAudioLevelPublishing()
        let recoveryURL = preserveActiveRecoveryRecording()
        let recoveryURLs = recoveryRecordingURLs
        clearRecordingBuffer()
        // The stop that follows finds no engine and returns before it schedules its own
        // preparation, so bring the input back here. The usual rules still apply: a stop that
        // is running by then blocks it and replays it afterwards, and a Bluetooth release
        // stop invalidates the preparation generation, which drops this request.
        scheduleRecordingInputPreparation(after: Self.postRecordingInputPreparationDelay)
        hasUnclearedRecoveryError.withLock { $0 = true }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recoveryError = error
            self.audioLevel = 0
            self.rawAudioLevel = 0
            self.recoverableRecordingURLs = recoveryURLs
            self.recoverableRecordingURL = recoveryURL
        }
    }

    private func installConfigurationObserver(for engine: AVAudioEngine) {
        removeConfigurationObserver()
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: recoveryNotificationQueue
        ) { [weak self] _ in
            self?.handleConfigurationChangeNotification()
        }
    }

    private func removeConfigurationObserver() {
        if let observer = configChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configChangeObserver = nil
        }
    }

    private func startEngineWithRecovery(
        _ engine: AVAudioEngine,
        label: String,
        readinessDeadline: TimeInterval? = nil,
        shouldCancel: @escaping () -> Bool = { false }
    ) throws {
        let explicitDeviceSelected = hasExplicitDeviceSelection
        let selectedBluetoothDevice = requiresInitialInputReadiness
        var effectiveReadinessDeadline = readinessDeadline ?? (
            selectedBluetoothDevice
                ? CFAbsoluteTimeGetCurrent() + Self.bluetoothInputReadinessTimeout
                : nil
        )
        var silentStreamHandling = BluetoothSilentStreamHandling.rebuild
        var bindsCurrentDefaultInput = false
        var currentEngine = engine
        // Main-thread callers (e.g. startRecording from hotkey) get a bounded
        // backoff to keep UI responsive; the observer-based recovery queue
        // uses the full schedule. See AudioEngineRecoveryPolicy.
        let backoff = AudioEngineRecoveryPolicy.retryBackoffForCurrentThread()
        var retryCount = 0
        while true {
            do {
                try throwIfRecordingStartCancelled(shouldCancel)
                try throwIfRecordingStartExpired(effectiveReadinessDeadline)
                try configureAndStartEngine(
                    currentEngine,
                    label: label,
                    readinessDeadline: effectiveReadinessDeadline,
                    silentStreamHandling: silentStreamHandling,
                    bindsCurrentDefaultInput: bindsCurrentDefaultInput,
                    shouldCancel: shouldCancel
                )
                return
            } catch let error as SelectedInputDeviceError {
                throw mapSelectedInputDeviceError(error)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as AudioRecordingError {
                throw error
            } catch {
                let isSilentStream = error is BluetoothSilentStreamError
                guard isSilentStream || AudioEngineRecoveryPolicy.isRetryable(error: error) else {
                    if explicitDeviceSelected && !selectedBluetoothDevice {
                        throw AudioRecordingError.selectedInputDeviceIncompatible(.engineStartFailed)
                    }
                    throw AudioRecordingError.engineStartFailed(error.localizedDescription)
                }

                if isSilentStream {
                    silentStreamHandling = .acceptAfterRebuild
                    effectiveReadinessDeadline = Self.readinessDeadlineForSilentStreamRebuild(
                        effectiveReadinessDeadline,
                        now: CFAbsoluteTimeGetCurrent()
                    )
                    logger.warning("\(label, privacy: .public) Bluetooth input delivered only digital silence; rebuilding the audio engine once")
                } else if !selectedBluetoothDevice, retryCount >= backoff.count {
                    if explicitDeviceSelected {
                        throw AudioRecordingError.selectedInputDeviceIncompatible(.engineStartFailed)
                    }
                    throw AudioRecordingError.engineStartFailed(error.localizedDescription)
                }

                if AudioEngineRecoveryPolicy.isMissingDevice(error: error) {
                    bindsCurrentDefaultInput = true
                }
                try throwIfRecordingStartExpired(effectiveReadinessDeadline)
                let delay = backoff.isEmpty
                    ? 0.05
                    : backoff[min(retryCount, backoff.count - 1)]
                retryCount += 1
                logger.warning("\(label, privacy: .public) audio engine start failed with retryable error, retry \(retryCount, privacy: .public) in \(delay, privacy: .public)s: \(error.localizedDescription, privacy: .public)")
                recoveryCoordinator.consumePendingConfigurationChangeForEngineReplacement()
                if let replacementEngine = replaceAudioEngineForRecoveryIfNeeded(currentEngine) {
                    installConfigurationObserver(for: replacementEngine)
                    teardownEngine(currentEngine)
                    engineTeardownRetainer.retain(currentEngine, for: Self.engineTeardownRetentionInterval)
                    currentEngine = replacementEngine
                }
                try throwIfRecordingStartCancelled(shouldCancel)
                try waitBeforeRecordingStartRetry(
                    delay,
                    readinessDeadline: effectiveReadinessDeadline,
                    shouldCancel: shouldCancel
                )
            }
        }
    }

    private func startPreparedDefaultEngineWithFallback(
        _ preparedInput: PreparedDefaultInput,
        label: String,
        readinessDeadline: TimeInterval?,
        shouldCancel: @escaping () -> Bool
    ) throws {
        let engine = preparedInput.engine
        do {
            try throwIfRecordingStartCancelled(shouldCancel)

            if preparedInput.isStreaming {
                try validateTapInstallationPreconditions(
                    expected: preparedInput.tapFormat,
                    current: engine.inputNode.outputFormat(forBus: 0)
                )
                // The engine has been running since it was armed. Reuse it as is and
                // prepend what the ring buffer captured before the request.
                guard engine.isRunning else {
                    throw AudioRecordingError.engineStartFailed("Armed built-in audio engine stopped")
                }
                guard armedStreamIsFresh(within: Self.prerollClaimFreshness) else {
                    throw AudioRecordingError.engineStartFailed("Armed built-in audio engine stopped delivering audio")
                }
                recoveryCoordinator.noteEngineStarted()
                prerollLifecycle.withLock { $0.rearmPolicy.reset() }
                handOffPrerollToRecording()
                logger.info("\(label, privacy: .public) claimed armed built-in audio engine")
                return
            }

            let engineStartTime = CFAbsoluteTimeGetCurrent()
            try superviseEngineStart(
                engine,
                timeout: startTimeouts.prepared,
                shouldCancel: shouldCancel
            ) { [self] isAbandoned in
                if engineStartOverride == nil {
                    try validateTapInstallationPreconditions(
                        expected: preparedInput.tapFormat,
                        current: engine.inputNode.outputFormat(forBus: 0)
                    )
                }
                try throwIfRecordingStartCancelled(isAbandoned)
                try startEngine(engine)
            }
            armStartupConfigurationChangeGuard(for: engine, expectedTapFormat: preparedInput.tapFormat)
            recoveryCoordinator.noteEngineStarted()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - engineStartTime) * 1000
            logger.info(
                "\(label, privacy: .public) prepared audio engine started in \(String(format: "%.1f", elapsedMs), privacy: .public)ms"
            )
            return
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning(
                "\(label, privacy: .public) prepared audio engine was stale; retrying with cold-start fallback: \(error.localizedDescription, privacy: .public)"
            )
            if !preparedInput.isStreaming, PreparedInputFailurePolicy.disablesPreparation(after: error) {
                disablePreparation(for: preparedInput.input, reason: error.localizedDescription)
            }
        }

        if preparedInput.isStreaming {
            // The cold-start engine must not feed the ring.
            setPrerollCaptureArmed(false)
        }

        recoveryCoordinator.consumePendingConfigurationChangeForEngineReplacement()
        guard let replacementEngine = replaceAudioEngineForRecoveryIfNeeded(engine) else {
            throw AudioRecordingError.engineStartFailed("Prepared audio engine disappeared before fallback")
        }
        installConfigurationObserver(for: replacementEngine)
        teardownEngine(engine)
        engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)
        try startEngineWithRecovery(
            replacementEngine,
            label: "\(label)-cold-fallback",
            readinessDeadline: readinessDeadline,
            shouldCancel: shouldCancel
        )
    }

    private func startPreparedBluetoothEngineWithFallback(
        _ preparedInput: PreparedBluetoothInput,
        label: String,
        readinessDeadline: TimeInterval?,
        shouldCancel: @escaping () -> Bool
    ) throws {
        let engine = preparedInput.engine
        do {
            try throwIfRecordingStartCancelled(shouldCancel)
            guard engine.isRunning else {
                throw AudioRecordingError.engineStartFailed("Prepared Bluetooth audio engine stopped")
            }
            try validateTapInstallationPreconditions(
                expected: preparedInput.tapFormat,
                current: engine.inputNode.outputFormat(forBus: 0)
            )
            guard let recordingInputGeneration = bluetoothInputStartupTracker.armExistingGeneration(
                preparedInput.inputGeneration
            ) else {
                throw AudioRecordingError.engineStartFailed("Prepared Bluetooth input generation became stale")
            }

            recoveryCoordinator.noteEngineStarted()
            // This stream was validated before the click. Require a fresh buffer
            // from the new generation before reporting ready.
            let readiness = try BluetoothInputReadinessChecker(
                silentFallback: Self.preparedBluetoothSilentStreamFallback,
                requiredSignalBufferCount: 1
            ).waitForInitialInput(
                label: "\(label)-prepared-bluetooth",
                deadline: readinessDeadline,
                readinessSnapshot: { [bluetoothInputStartupTracker] in
                    bluetoothInputStartupTracker.snapshot(for: recordingInputGeneration)
                },
                isEngineRunning: { [recoveryCoordinator] in
                    engine.isRunning && !recoveryCoordinator.hasPendingConfigurationChange
                },
                shouldCancel: shouldCancel
            )
            // The stream may have gone dead between dictations (#1606). The cold start
            // rebuilds it, and still starts when the microphone is muted.
            guard readiness == .signal else {
                throw BluetoothSilentStreamError()
            }
            logger.warning("\(label, privacy: .public) claimed actively prewarmed Bluetooth audio engine")
            return
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning(
                "\(label, privacy: .public) actively prewarmed Bluetooth engine was stale; retrying cold: \(error.localizedDescription, privacy: .public)"
            )
        }

        bluetoothInputStartupTracker.reset()
        recoveryCoordinator.consumePendingConfigurationChangeForEngineReplacement()
        guard let replacementEngine = replaceAudioEngineForRecoveryIfNeeded(engine) else {
            throw AudioRecordingError.engineStartFailed("Prepared Bluetooth audio engine disappeared before fallback")
        }
        installConfigurationObserver(for: replacementEngine)
        teardownEngine(engine)
        engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)
        try waitForBluetoothRouteStabilizationIfNeeded(
            inputDeviceID: preparedInput.deviceID,
            usesBluetoothTransport: true,
            reason: "\(label)-bluetooth-cold-fallback",
            readinessDeadline: readinessDeadline,
            shouldCancel: shouldCancel
        )
        try startEngineWithRecovery(
            replacementEngine,
            label: "\(label)-bluetooth-cold-fallback",
            readinessDeadline: readinessDeadline,
            shouldCancel: shouldCancel
        )
    }

    private func restartEngineWithRecovery(
        _ engine: AVAudioEngine,
        label: String,
        readinessDeadline: TimeInterval? = nil,
        shouldCancel: @escaping () -> Bool = { false }
    ) throws {
        outputVolumeGuard.captureBaselineIfNeeded()
        guard let replacementEngine = replaceAudioEngineForRecoveryIfNeeded(engine) else { return }
        defer {
            outputVolumeGuard.restoreIfRaised(reason: "\(label)-engine-restart")
            outputVolumeGuard.clear()
        }

        installConfigurationObserver(for: replacementEngine)
        teardownEngine(engine)
        engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)

        // After a failure the start, the stop or `failRecording` cleans up, whichever owns the input.
        try startEngineWithRecovery(
            replacementEngine,
            label: label,
            readinessDeadline: readinessDeadline,
            shouldCancel: shouldCancel
        )
        if isRecordingActive {
            finishBluetoothInputStartupIfNeeded()
        }
    }

    private func configureEngineCapture(
        _ engine: AVAudioEngine,
        label: String,
        readinessDeadline: TimeInterval?,
        allowsVoiceProcessing: Bool = true,
        bindsCurrentDefaultInput: Bool = false,
        pinnedInputDeviceID: AudioDeviceID? = nil,
        shouldCancel: @escaping () -> Bool
    ) throws -> ConfiguredEngineCapture {
        try throwIfRecordingStartCancelled(shouldCancel)
        if engineStartOverride != nil {
            return ConfiguredEngineCapture(
                tapFormat: AVAudioFormat(standardFormatWithSampleRate: Self.targetSampleRate, channels: 1)!,
                bluetoothInputGeneration: nil
            )
        }
        let inputRoute = selectedEngineInputRoute
        // Set non-Bluetooth explicit inputs before reading the format so each retry sees fresh hardware state.
        // Bluetooth inputs are first activated as the system default input and then left to AVAudioEngine's
        // default aggregate route; setting the raw AirPods/Jabra input here can break mixed input/output routing.
        // The device whose hardware format the input node must settle on.
        var formatDeviceID = inputRoute.engineDeviceID
        if let deviceID = inputRoute.engineDeviceID {
            try configureExplicitInputDevice(deviceID, on: engine, label: label)
        } else if inputRoute.selectedDeviceID != nil {
            logger.info("\(label, privacy: .public) using default aggregate input route for selected Bluetooth input")
        } else if let pinnedInputDeviceID {
            if let pinnedInputDeviceBindingOverride {
                try pinnedInputDeviceBindingOverride(pinnedInputDeviceID)
            } else {
                try configureExplicitInputDevice(pinnedInputDeviceID, on: engine, label: label)
            }
            formatDeviceID = pinnedInputDeviceID
        } else if bindsCurrentDefaultInput {
            formatDeviceID = bindCurrentDefaultInput(on: engine, label: label)
        }

        let inputNode = engine.inputNode
        var inputFormat = try settledInputFormat(
            for: inputNode,
            preferredDeviceID: formatDeviceID,
            label: label,
            shouldCancel: shouldCancel
        )
        // If the transport lookup fails here, an idle preparation assumes the route needs voice
        // processing and stays out of the way rather than preparing an unprocessed 3-channel input.
        if !allowsVoiceProcessing,
           requiresVoiceProcessing(inputRoute: inputRoute, currentFormat: inputFormat, unknownTransportCountsAsBuiltIn: true) {
            throw VoiceProcessingNotAllowedError()
        }
        // An idle preparation never enables voice processing, even if a later route lookup would allow it.
        if allowsVoiceProcessing, try enableVoiceProcessingIfNeeded(
            on: inputNode,
            inputRoute: inputRoute,
            currentFormat: inputFormat,
            label: label
        ) {
            setEngineUsesVoiceProcessing(engine, true)
            // Voice processing changes the node's format away from the hardware format.
            formatDeviceID = inputRoute.engineDeviceID
            inputFormat = try settledInputFormat(
                for: inputNode,
                preferredDeviceID: formatDeviceID,
                label: "\(label)-voice-processing",
                shouldCancel: shouldCancel
            )
        }
        logger.info("\(label, privacy: .public) input format: sampleRate=\(inputFormat.sampleRate), channels=\(inputFormat.channelCount)")

        try validateRecordingInputFormat(inputFormat, preferredDeviceID: inputRoute.engineDeviceID)

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioRecordingError.engineStartFailed("Cannot create target audio format")
        }

        let currentInputFormat = try settledInputFormat(
            for: inputNode,
            preferredDeviceID: formatDeviceID,
            label: "\(label)-tap",
            shouldCancel: shouldCancel
        )
        try validateTapInstallationPreconditions(expected: inputFormat, current: currentInputFormat)

        let tapFormat = Self.tapFormat(for: currentInputFormat)
        let converterInputFormat = tapFormat.channelCount == 1
            ? tapFormat
            : (AudioInputBufferNormalizer.monoFloatFormat(for: tapFormat) ?? tapFormat)

        guard let converter = AVAudioConverter(from: converterInputFormat, to: targetFormat) else {
            throw AudioRecordingError.engineStartFailed("Cannot create audio converter")
        }

        let bluetoothInputGeneration = requiresInitialInputReadiness
            ? bluetoothInputStartupTracker.beginGeneration()
            : nil
        let streamToken = CaptureStreamToken()
        inputNode.removeTap(onBus: 0)

        do {
            _ = try ObjCExceptionCatcher.catching {
                inputNode.installTap(onBus: 0, bufferSize: Self.captureTapFrames, format: tapFormat) { [weak self] buffer, _ in
                    guard let self else { return }
                    let captureGeneration: UInt64?
                    if bluetoothInputGeneration != nil {
                        guard let generation = self.bluetoothInputStartupTracker.currentGenerationIfAvailable else {
                            return
                        }
                        captureGeneration = generation
                    } else {
                        captureGeneration = nil
                    }
                    guard let normalizedBuffer = Self.normalizedInputBuffer(buffer) else {
                        return
                    }
                    self.processAudioBuffer(
                        normalizedBuffer,
                        converter: converter,
                        targetFormat: targetFormat,
                        bluetoothInputGeneration: captureGeneration,
                        stream: streamToken
                    )
                }
            }
        } catch {
            let tapError = error as NSError? ?? NSError(
                domain: AudioEngineRecoveryErrorDomains.avfException,
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "installTap raised NSException"]
            )
            let exceptionName = tapError.userInfo[AudioEngineRecoveryErrorUserInfoKeys.exceptionName] as? String ?? "NSException"
            logger.error("\(label, privacy: .public) installTap raised \(exceptionName, privacy: .public): \(tapError.localizedDescription, privacy: .public)")
            throw tapError
        }

        captureStreams.register(streamToken, for: engine)
        return ConfiguredEngineCapture(
            tapFormat: tapFormat,
            bluetoothInputGeneration: bluetoothInputGeneration
        )
    }

    private func configureAndStartEngine(
        _ engine: AVAudioEngine,
        label: String,
        readinessDeadline: TimeInterval?,
        silentStreamHandling: BluetoothSilentStreamHandling,
        bindsCurrentDefaultInput: Bool = false,
        shouldCancel: @escaping () -> Bool
    ) throws {
        let (configuredCapture, engineStartTime) = try superviseEngineStart(
            engine,
            timeout: startTimeouts.cold,
            shouldCancel: shouldCancel
        ) { [self] isAbandoned in
            let configuredCapture = try configureEngineCapture(
                engine,
                label: label,
                readinessDeadline: readinessDeadline,
                bindsCurrentDefaultInput: bindsCurrentDefaultInput,
                shouldCancel: { isAbandoned() || shouldCancel() }
            )
            try throwIfRecordingStartCancelled(isAbandoned)
            let engineStartTime = CFAbsoluteTimeGetCurrent()
            do {
                try startEngine(engine)
            } catch {
                discardFailedEngineStart(engine)
                throw error
            }
            return (configuredCapture, engineStartTime)
        }
        do {
            armStartupConfigurationChangeGuard(for: engine, expectedTapFormat: configuredCapture.tapFormat)
            // Open the post-start quiescence window so configuration-change
            // notifications caused by our own AudioUnitSetProperty / start
            // sequence (Bluetooth A2DP↔HFP renegotiation) are deferred
            // instead of driving an infinite restart loop. See issue #332.
            recoveryCoordinator.noteEngineStarted()
            try waitForInitialInputReadinessIfNeeded(
                label: label,
                generation: configuredCapture.bluetoothInputGeneration,
                deadline: readinessDeadline,
                silentStreamHandling: silentStreamHandling,
                isEngineRunning: { [recoveryCoordinator] in
                    engine.isRunning && !recoveryCoordinator.hasPendingConfigurationChange
                },
                shouldCancel: shouldCancel
            )
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - engineStartTime) * 1000
            logger.info("\(label, privacy: .public) audio engine started in \(String(format: "%.1f", elapsedMs), privacy: .public)ms")
        } catch {
            discardFailedEngineStart(engine)
            throw error
        }
    }

    private func discardFailedEngineStart(_ engine: AVAudioEngine) {
        if engineStartOverride == nil {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        retireCaptureStream(engine)
    }

    private func startEngine(_ engine: AVAudioEngine) throws {
        if let engineStartOverride {
            try engineStartOverride(engine)
        } else {
            try engine.start()
        }
    }

    /// Runs `work`, which sets up or starts `engine`, with a time limit. `teardownEngine` leaves an
    /// engine whose `work` has not returned to it.
    private func superviseEngineStart<Value>(
        _ engine: AVAudioEngine,
        timeout: TimeInterval,
        shouldCancel: () -> Bool,
        work: @escaping (_ isAbandoned: @escaping () -> Bool) throws -> Value
    ) throws -> Value {
        try startSupervisor.run(
            engine,
            timeout: timeout,
            cancellationGrace: startTimeouts.cancellationGrace,
            shouldCancel: shouldCancel,
            work: work,
            discard: { [self] _ in teardownPreparedEngine(engine) }
        )
    }

    /// The same for an input-only session that `work` creates. `stream` stands for it meanwhile.
    private func superviseSessionStart<Value>(
        stream: CaptureStreamToken,
        timeout: TimeInterval,
        shouldCancel: () -> Bool,
        session: @escaping (Value) -> AudioInputCaptureSession,
        work: @escaping (_ isAbandoned: @escaping () -> Bool) throws -> Value
    ) throws -> Value {
        do {
            return try startSupervisor.run(
                stream,
                timeout: timeout,
                cancellationGrace: startTimeouts.cancellationGrace,
                shouldCancel: shouldCancel,
                work: work,
                discard: { [self] value in
                    if let value { stopCaptureSession(session(value)) }
                }
            )
        } catch {
            processingQueue.async { stream.retire() }
            throw error
        }
    }

    /// Automatic selection leaves the engine on the system default route. After that route
    /// reported a missing device ('!dev'), bind the engine to the default input read fresh
    /// from CoreAudio instead. Bluetooth defaults stay on the default route, where setting the
    /// raw input can break mixed input/output routing, and so do inputs whose transport is
    /// unknown. Returns the bound device; when nothing is bound, the retry still runs on the
    /// fresh engine.
    private func bindCurrentDefaultInput(on engine: AVAudioEngine, label: String) -> AudioDeviceID? {
        guard let defaultInputDeviceID = defaultInputController.defaultInputDeviceID(),
              AudioDeviceService.isInputDeviceAvailable(defaultInputDeviceID) else {
            logger.warning("\(label, privacy: .public) no available default input to bind after a missing-device error")
            return nil
        }
        guard let transport = inputTransportResolver.transportType(for: defaultInputDeviceID),
              !AudioDeviceService.isBluetoothTransportType(transport) else {
            return nil
        }
        guard setInputDevice(defaultInputDeviceID, on: engine, label: label) else { return nil }
        logger.info("\(label, privacy: .public) bound current default input \(defaultInputDeviceID, privacy: .public) after a missing-device error")
        return defaultInputDeviceID
    }

    private var requiresInitialInputReadiness: Bool {
        configLock.withLock {
            _selectedInputDeviceUsesBluetoothTransport
        }
    }

    private var selectedRouteActivationRequest: (
        inputDeviceID: AudioDeviceID?,
        usesBluetoothTransport: Bool
    ) {
        configLock.withLock {
            let usesBluetoothTransport = _selectedInputDeviceUsesBluetoothTransport
            return (
                _selectedDeviceID,
                usesBluetoothTransport
            )
        }
    }

    private var selectedEngineInputRoute: (selectedDeviceID: AudioDeviceID?, engineDeviceID: AudioDeviceID?) {
        configLock.withLock {
            let usesBluetoothTransport = _selectedInputDeviceUsesBluetoothTransport
            return (
                _selectedDeviceID,
                AudioEngineInputRoute.preferredDeviceIDForEngine(
                    selectedDeviceID: _selectedDeviceID,
                    usesBluetoothTransport: usesBluetoothTransport
                )
            )
        }
    }

    /// The selected route, except that automatic selection on a non-built-in system default
    /// input uses the input-only session while the pre-roll is on, so it can stay armed.
    private var effectiveCaptureRoute: AudioInputCaptureRoute {
        let route = selectedCaptureRoute
        guard case .avAudioEngine(let preferredDeviceID) = route,
              preferredDeviceID == nil,
              let defaultInputDeviceID = prerollInputOnlyDeviceID() else {
            return route
        }
        return .inputOnlyDevice(defaultInputDeviceID)
    }

    private var selectedCaptureRoute: AudioInputCaptureRoute {
        configLock.withLock {
            AudioInputCaptureRoute.selectedRoute(
                selectedDeviceID: _hasExplicitDeviceSelection ? _selectedDeviceID : nil,
                usesBluetoothTransport: _selectedInputDeviceUsesBluetoothTransport
            )
        }
    }

    private func waitForBluetoothRouteStabilizationIfNeeded(
        inputDeviceID: AudioDeviceID?,
        usesBluetoothTransport: Bool,
        reason: String,
        readinessDeadline: TimeInterval?,
        shouldCancel: @escaping () -> Bool
    ) throws {
        guard usesBluetoothTransport else { return }
        try throwIfRecordingStartCancelled(shouldCancel)
        try throwIfRecordingStartExpired(readinessDeadline)
        let timeout = readinessDeadline.map {
            max(0, $0 - CFAbsoluteTimeGetCurrent())
        } ?? BluetoothAudioRouteStabilizer.defaultTimeout

        guard bluetoothInputRouteStabilizer.waitForActivatedDefaultInput(
            deviceID: inputDeviceID,
            reason: reason,
            timeout: timeout,
            shouldCancel: shouldCancel
        ) else {
            try throwIfRecordingStartCancelled(shouldCancel)
            try throwIfRecordingStartExpired(readinessDeadline)
            throw AudioRecordingError.audioRoutingConflict
        }
    }

    private func waitForInitialInputReadinessIfNeeded(
        label: String,
        generation: UInt64?,
        deadline: TimeInterval? = nil,
        silentStreamHandling: BluetoothSilentStreamHandling = .accept,
        isEngineRunning: (() -> Bool)? = nil,
        shouldCancel: @escaping () -> Bool = { false }
    ) throws {
        guard requiresInitialInputReadiness, let generation else { return }

        let readiness = try inputReadinessChecker.waitForInitialInput(
            label: label,
            deadline: deadline,
            silentFallback: silentStreamHandling == .acceptAfterRebuild
                ? Self.bluetoothSilentStreamFallbackAfterRebuild
                : nil,
            readinessSnapshot: { [weak self] in
                self?.bluetoothInputStartupTracker.snapshot(for: generation)
            },
            isEngineRunning: isEngineRunning,
            shouldCancel: shouldCancel
        )
        if readiness == .silentStream, silentStreamHandling == .rebuild {
            throw BluetoothSilentStreamError()
        }
    }

    private func finishBluetoothInputStartupIfNeeded() {
        guard requiresInitialInputReadiness else { return }

        var promotion: BluetoothInputStartupTracker.Promotion?
        processingQueue.sync {
            promotion = bluetoothInputStartupTracker.promoteCurrentGeneration()
            guard let promotion else { return }
            bufferLock.withLock {
                sampleBuffer.append(contentsOf: promotion.samples)
                if promotion.peakInputRMS > _peakRawAudioLevel {
                    _peakRawAudioLevel = promotion.peakInputRMS
                }
            }
            recoveryAudioStore.append(promotion.samples)
        }
        guard let promotion else { return }

        logger.info(
            "Bluetooth recording input ready: generation=\(promotion.generation, privacy: .public), bufferedSamples=\(promotion.samples.count, privacy: .public), readinessMs=\(String(format: "%.1f", promotion.readinessDuration * 1000), privacy: .public)"
        )
        let readyUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        DispatchQueue.main.async { [weak self] in
            self?.onFirstRecordingAudioBuffer?(readyUptimeNanoseconds)
        }
    }

    /// Retires the stream's token once the teardown is done. The retirement runs on
    /// `processingQueue`, behind every slice the stream already queued, so the audio of a
    /// recording that is stopping is kept while later callbacks of the dead stream are dropped.
    private func retireCaptureStream(_ stream: AnyObject) {
        guard let token = captureStreams.take(for: stream) else { return }
        processingQueue.async { token.retire() }
    }

    private func stopCaptureSession(_ session: AudioInputCaptureSession) {
        // A session must not be disposed of while its start is still running.
        if !startSupervisor.abandon(session) { session.stop() }
        retireCaptureStream(session)
    }

    private func teardownEngine(_ engine: AVAudioEngine) {
        defer { retireCaptureStream(engine) }
        guard !startSupervisor.abandon(engine) else { return }
        if let engineTeardownOverride {
            engineTeardownOverride(engine)
            return
        }
        do {
            // An engine whose input does not respond can block its stop as well.
            try startSupervisor.run(
                engine,
                timeout: startTimeouts.teardown,
                cancellationGrace: startTimeouts.teardown,
                work: { [self] _ in stopEngine(engine) },
                // The caller's retention began when the time was up, not when the stop returned.
                discard: { [self] _ in
                    engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)
                }
            )
        } catch {
            logger.warning("An audio engine is still stopping after \(self.startTimeouts.teardown, privacy: .public)s; going on without it")
        }
    }

    private func stopEngine(_ engine: AVAudioEngine) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        // The stopped engine is retained for a while, and with voice processing still enabled
        // it keeps ducking other apps and holds the input in its voice-processing format, so the
        // next idle preparation would misread it. Release voice processing right away.
        if engine.inputNode.isVoiceProcessingEnabled {
            setEngineUsesVoiceProcessing(engine, false)
            do {
                try engine.inputNode.setVoiceProcessingEnabled(false)
            } catch {
                logger.warning("Could not disable voice processing on a stopped engine: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func teardownStoppedRecordingEngine(_ engine: AVAudioEngine) {
        teardownEngine(engine)
        // CoreAudio teardown callbacks can outlive the stopped engine.
        engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)
        restoreAudioGuardsAfterStop(releasesInputActivation: true)
    }

    private func restoreAudioGuardsAfterStop(releasesInputActivation: Bool) {
        outputVolumeGuard.restoreIfRaised(reason: "recording-stop")
        outputVolumeGuard.clear()
        if releasesInputActivation {
            inputActivationGuard.restore(reason: "recording-stop")
        }
    }

    private func teardownPreparedEngine(_ engine: AVAudioEngine) {
        teardownEngine(engine)
        engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)
    }

    @discardableResult
    private func replaceAudioEngineForRecoveryIfNeeded(_ engine: AVAudioEngine) -> AVAudioEngine? {
        let replacementEngine = AVAudioEngine()
        let didReplace = engineLock.withLock { () -> Bool in
            guard audioEngine === engine else { return false }
            audioEngine = replacementEngine
            inputCaptureSession = nil
            startupConfigurationChangeGuard = nil
            return true
        }
        return didReplace ? replacementEngine : nil
    }

    /// A failed start tears the armed stream down; bring the pre-roll back without a loop.
    private func rearmMicrophonePrerollAfterFailedStartIfNeeded() {
        guard isMicrophonePrerollActive else { return }
        scheduleRecordingInputPreparation(after: Self.postRecordingInputPreparationDelay)
    }

    private func cleanupAfterFailedStart(_ engine: AVAudioEngine) {
        disarmPrerollCaptureIfNeeded()
        setRecordingActive(false)
        bluetoothInputStartupTracker.reset()
        recoveryCoordinator.transitionToIdle()
        removeConfigurationObserver()
        engineLock.withLock {
            recordingID &+= 1
            if audioEngine === engine {
                audioEngine = nil
            }
            inputCaptureSession = nil
            if startupConfigurationChangeGuard?.engineID == ObjectIdentifier(engine) {
                startupConfigurationChangeGuard = nil
            }
        }
        teardownEngine(engine)
        engineTeardownRetainer.retain(engine, for: Self.engineTeardownRetentionInterval)
        outputVolumeGuard.restoreIfRaised(reason: "recording-start-failed")
        outputVolumeGuard.clear()
        inputActivationGuard.restore(reason: "recording-start-failed")
        resetAudioLevelPublishing()
        DispatchQueue.main.async { [weak self] in
            self?.audioLevel = 0
            self?.rawAudioLevel = 0
        }
    }

    private func validateRecordingInputAvailability() throws {
        if hasExplicitDeviceSelection {
            if let inputAvailabilityOverride {
                guard inputAvailabilityOverride(selectedDeviceID) else {
                    throw AudioRecordingError.noMicrophoneDetected
                }
                return
            }
            guard let selectedDeviceID else {
                throw AudioRecordingError.selectedInputDeviceUnavailable
            }
            guard AudioDeviceService.isInputDeviceAvailable(selectedDeviceID) else {
                if let refreshedDeviceID = adoptRefreshedSelectedInputDeviceID(afterFailureOf: selectedDeviceID),
                   AudioDeviceService.isInputDeviceAvailable(refreshedDeviceID) {
                    return
                }
                throw AudioRecordingError.selectedInputDeviceUnavailable
            }
            return
        }
    }

    private func clearRecordingBuffer(requestUptimeNanoseconds: UInt64? = nil) {
        // Drain already converted samples before resetting processing state. Prepared
        // Bluetooth capture can keep producing buffers while it is waiting to be armed.
        processingQueue.sync {
            microphoneBoostProcessor.reset()
            bluetoothInputStartupTracker.reset()
        }
        bufferLock.lock()
        sampleBuffer.removeAll()
        unboostedInput = UnboostedInput()
        prerollHeadSampleCount = 0
        _peakRawAudioLevel = 0
        recordingRequestUptimeNanoseconds = requestUptimeNanoseconds
        hasLoggedFirstConvertedSample = false
        bufferLock.unlock()
        resetAudioLevelPublishing()
    }

    private func enableVoiceProcessingIfNeeded(
        on inputNode: AVAudioInputNode,
        inputRoute: (selectedDeviceID: AudioDeviceID?, engineDeviceID: AudioDeviceID?),
        currentFormat: AVAudioFormat,
        label: String
    ) throws -> Bool {
        guard requiresVoiceProcessing(inputRoute: inputRoute, currentFormat: currentFormat) else {
            return false
        }

        do {
            try inputNode.setVoiceProcessingEnabled(true)
            inputNode.isVoiceProcessingBypassed = false
            inputNode.isVoiceProcessingAGCEnabled = true
            inputNode.isVoiceProcessingInputMuted = false
            logger.info("\(label, privacy: .public) enabled voice processing for 3-channel built-in default input")
            return true
        } catch {
            logger.warning("\(label, privacy: .public) could not enable voice processing for 3-channel built-in default input: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private func requiresVoiceProcessing(
        inputRoute: (selectedDeviceID: AudioDeviceID?, engineDeviceID: AudioDeviceID?),
        currentFormat: AVAudioFormat,
        unknownTransportCountsAsBuiltIn: Bool = false
    ) -> Bool {
        BuiltInVoiceProcessingPolicy.isRequired(
            selectedDeviceID: inputRoute.selectedDeviceID,
            engineDeviceID: inputRoute.engineDeviceID,
            inputChannelCount: currentFormat.channelCount,
            defaultInputUsesBuiltInTransport: defaultInputUsesBuiltInTransport(),
            unknownTransportCountsAsBuiltIn: unknownTransportCountsAsBuiltIn
        )
    }

    /// Returns nil when the default input or its transport type can't be read.
    private func defaultInputUsesBuiltInTransport() -> Bool? {
        guard let defaultInputDeviceID = defaultInputController.defaultInputDeviceID(),
              let transportType = inputTransportResolver.transportType(for: defaultInputDeviceID) else {
            return nil
        }
        return transportType == kAudioDeviceTransportTypeBuiltIn
    }

    private static func normalizedInputBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.format.channelCount > 1 else {
            return buffer
        }
        return AudioInputBufferNormalizer.monoFloatBuffer(from: buffer)
    }

    private func processAudioBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat,
        bluetoothInputGeneration: UInt64? = nil,
        stream: CaptureStreamToken? = nil
    ) {
        // Convert sample rate on the render thread (AVAudioConverter requires thread consistency)
        guard buffer.frameLength > 0,
              let convertedBuffer = AVAudioPCMBuffer(
                  pcmFormat: targetFormat,
                  frameCapacity: AudioInputSliceConverter.outputCapacity(
                      for: buffer,
                      targetSampleRate: Self.targetSampleRate
                  )
              ),
              // Quick copy of converted samples, then dispatch heavy work off the render thread
              let samples = AudioInputSliceConverter.convert(buffer, with: converter, into: convertedBuffer) else { return }

        processingQueue.async { [weak self] in
            var samples = samples
            self?.processConvertedSamples(
                &samples,
                bluetoothInputGeneration: bluetoothInputGeneration,
                stream: stream
            )
        }
    }

    private func startInputOnlyRecording(
        deviceID: AudioDeviceID,
        label: String,
        shouldCancel: @escaping () -> Bool
    ) throws {
        let session = try makeStartedInputOnlySession(deviceID: deviceID, label: label, shouldCancel: shouldCancel)
        recoveryCoordinator.transitionToIdle()
        removeConfigurationObserver()
        engineLock.withLock {
            audioEngine = nil
            inputCaptureSession = session
            activeInputOnlyDeviceID = deviceID
            startupConfigurationChangeGuard = nil
        }
    }

    private func makeStartedInputOnlySession(
        deviceID: AudioDeviceID,
        label: String,
        shouldCancel: @escaping () -> Bool
    ) throws -> AudioInputCaptureSession {
        do {
            let stream = CaptureStreamToken()
            return try superviseSessionStart(
                stream: stream,
                timeout: startTimeouts.cold,
                shouldCancel: shouldCancel,
                session: { $0 }
            ) { [self] _ in
                let inputFormat = try inputCaptureFactory.inputOnlyCaptureFormat(deviceID: deviceID)
                guard let sliceConverter = AudioInputSliceConverter(
                    inputFormat: inputFormat,
                    targetSampleRate: Self.targetSampleRate
                ) else {
                    throw AudioRecordingError.engineStartFailed("Cannot create input-only audio converter")
                }

                // Slices arrive on processingQueue, so conversion and downstream processing
                // stay on one serial queue and off the realtime IO thread.
                let session = try inputCaptureFactory.startInputOnlyCapture(
                    deviceID: deviceID,
                    label: label,
                    bufferSize: Self.captureTapFrames,
                    deliveryQueue: processingQueue
                ) { [weak self] buffer in
                    self?.processInputOnlySlice(buffer, converter: sliceConverter, stream: stream)
                }
                captureStreams.register(stream, for: session)
                return session
            }
        } catch let error as SelectedInputDeviceError {
            throw mapSelectedInputDeviceError(error)
        } catch let error as AudioRecordingError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AudioRecordingError.engineStartFailed(error.localizedDescription)
        }
    }

    private func prepareInputOnlyRecording(
        _ input: PreparedInputID,
        label: String,
        stream: CaptureStreamToken
    ) throws -> PreparedInputOnlyCapture {
        let deviceID = input.deviceID
        do {
            let inputFormat = try inputCaptureFactory.inputOnlyCaptureFormat(deviceID: deviceID)
            guard let sliceConverter = AudioInputSliceConverter(
                inputFormat: inputFormat,
                targetSampleRate: Self.targetSampleRate
            ) else {
                throw AudioRecordingError.engineStartFailed("Cannot create prepared input-only audio converter")
            }

            let session = try inputCaptureFactory.prepareInputOnlyCapture(
                deviceID: deviceID,
                label: label,
                bufferSize: Self.captureTapFrames,
                deliveryQueue: processingQueue
            ) { [weak self] buffer in
                self?.processInputOnlySlice(buffer, converter: sliceConverter, stream: stream)
            }
            captureStreams.register(stream, for: session)
            return PreparedInputOnlyCapture(session: session, input: input, format: inputFormat)
        } catch let error as SelectedInputDeviceError {
            throw mapSelectedInputDeviceError(error)
        } catch let error as AudioRecordingError {
            throw error
        } catch {
            throw AudioRecordingError.engineStartFailed(error.localizedDescription)
        }
    }

    private func startPreparedInputOnlyRecording(
        _ preparedInput: PreparedInputOnlyCapture,
        label: String,
        shouldCancel: @escaping () -> Bool
    ) throws {
        let session = preparedInput.session
        do {
            let startTime = CFAbsoluteTimeGetCurrent()
            if preparedInput.isStreaming {
                // The session has been running since it was armed.
                guard armedStreamIsFresh(within: Self.prerollClaimFreshness) else {
                    throw AudioRecordingError.engineStartFailed("Armed input stopped delivering audio")
                }
            } else {
                // Another app can change the sample rate or the channels of the input while it is
                // only prepared, and the session keeps the format it was set up with.
                let currentFormat = try inputCaptureFactory.inputOnlyCaptureFormat(deviceID: preparedInput.deviceID)
                guard currentFormat == preparedInput.format else {
                    throw AudioRecordingError.engineStartFailed("Input format changed since the capture was prepared")
                }
                do {
                    try startSupervisor.run(
                        session,
                        timeout: startTimeouts.prepared,
                        cancellationGrace: startTimeouts.cancellationGrace,
                        shouldCancel: shouldCancel,
                        work: { _ in try session.start() },
                        discard: { _ in session.stop() }
                    )
                } catch {
                    if PreparedInputFailurePolicy.disablesPreparation(after: error) {
                        disablePreparation(for: preparedInput.input, reason: error.localizedDescription)
                    }
                    throw error
                }
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            logger.info(
                "\(label, privacy: .public) prepared input-only capture \(preparedInput.isStreaming ? "claimed" : "started", privacy: .public) in \(String(format: "%.1f", elapsedMs), privacy: .public)ms"
            )
            recoveryCoordinator.transitionToIdle()
            removeConfigurationObserver()
            engineLock.withLock {
                audioEngine = nil
                inputCaptureSession = preparedInput.session
                activeInputOnlyDeviceID = preparedInput.deviceID
                startupConfigurationChangeGuard = nil
            }
            if preparedInput.isStreaming {
                prerollLifecycle.withLock { $0.rearmPolicy.reset() }
                handOffPrerollToRecording()
            }
        } catch let error as SelectedInputDeviceError {
            stopCaptureSession(session)
            throw mapSelectedInputDeviceError(error)
        } catch let error as AudioRecordingError {
            stopCaptureSession(session)
            throw error
        } catch is CancellationError {
            stopCaptureSession(session)
            throw CancellationError()
        } catch {
            stopCaptureSession(session)
            throw AudioRecordingError.engineStartFailed(error.localizedDescription)
        }
    }

    /// Runs on processingQueue for every slice delivered by an input-only HAL session.
    private func processInputOnlySlice(
        _ buffer: AVAudioPCMBuffer,
        converter: AudioInputSliceConverter,
        stream: CaptureStreamToken
    ) {
        guard var samples = converter.convert(buffer) else { return }
        processConvertedSamples(&samples, stream: stream, publishesLevelAfterDeliveryPass: true)
    }

    private func cleanupAfterFailedInputOnlyStart() {
        disarmPrerollCaptureIfNeeded()
        setRecordingActive(false)
        recoveryCoordinator.transitionToIdle()
        removeConfigurationObserver()
        let session: AudioInputCaptureSession? = engineLock.withLock {
            let session = inputCaptureSession
            recordingID &+= 1
            inputCaptureSession = nil
            audioEngine = nil
            startupConfigurationChangeGuard = nil
            return session
        }
        if let session { stopCaptureSession(session) }
        outputVolumeGuard.restoreIfRaised(reason: "recording-start-failed")
        outputVolumeGuard.clear()
        inputActivationGuard.restore(reason: "recording-start-failed")
        resetAudioLevelPublishing()
        DispatchQueue.main.async { [weak self] in
            self?.audioLevel = 0
            self?.rawAudioLevel = 0
        }
    }

    private func processConvertedSamples(
        _ samples: inout [Float],
        bluetoothInputGeneration: UInt64? = nil,
        stream: CaptureStreamToken? = nil,
        publishesLevelAfterDeliveryPass: Bool = false
    ) {
        // A torn-down stream can still deliver a callback that was in flight. Its samples must
        // not become recording audio while idle or land in the ring of another input.
        if stream?.isRetired == true { return }
        // An active recording always owns its audio, whatever the armed state says.
        if isPrerollCaptureArmed, !isRecordingActive {
            // Armed between dictations: the audio only fills the bounded ring. It does not
            // reach the recording, the recovery store, the level meter, or any consumer.
            prerollRing.append(samples)
            prerollLastBufferUptime.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
            return
        }
        // Keep the timestamp of the last real buffer current while recording, so a re-arm
        // after this recording reflects whether the stream was actually delivering.
        prerollLastBufferUptime.withLock { $0 = DispatchTime.now().uptimeNanoseconds }
        if let bluetoothInputGeneration,
           !bluetoothInputStartupTracker.isActiveGeneration(bluetoothInputGeneration) {
            return
        }

        let gain = microphoneGain
        // With a gain on, the release tail judges the input before it.
        let unboostedSamples: [Float]? = gain.mode == .off ? nil : samples
        let boostResult = microphoneBoostProcessor.processInPlace(&samples, gain: gain)
        let processedSamples = samples
        let rms = boostResult.outputRMS
        let normalizedLevel = AudioLevelMeter.normalizedLevel(rms: rms)
        var requestToFirstBufferMs: Double?
        var didReceiveFirstBuffer = false

        if let bluetoothInputGeneration {
            let disposition = bluetoothInputStartupTracker.consume(
                samples: processedSamples,
                inputRMS: boostResult.inputRMS,
                generation: bluetoothInputGeneration
            )
            switch disposition {
            case .ignored:
                return
            case .staged:
                logFirstConvertedBufferIfNeeded(
                    sampleCount: processedSamples.count,
                    requestToFirstBufferMs: &requestToFirstBufferMs
                )
                publishAudioLevel(normalizedLevel, rms: rms, force: requestToFirstBufferMs != nil)
                return
            case .appendDirectly:
                break
            }
        }

        bufferLock.lock()
        sampleBuffer.append(contentsOf: processedSamples)
        if let unboostedSamples {
            unboostedInput.append(unboostedSamples, inputRMS: boostResult.inputRMS, gain: boostResult.gain)
        } else {
            // The gain went off during the recording: judge the newest recorded samples again.
            unboostedInput = UnboostedInput()
        }
        if boostResult.inputRMS > _peakRawAudioLevel { _peakRawAudioLevel = boostResult.inputRMS }
        if !hasLoggedFirstConvertedSample {
            hasLoggedFirstConvertedSample = true
            didReceiveFirstBuffer = true
            requestToFirstBufferMs = Self.elapsedMilliseconds(
                from: recordingRequestUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
        }
        bufferLock.unlock()
        recoveryAudioStore.append(processedSamples)

        if let requestToFirstBufferMs {
            logger.info(
                "First recording audio buffer appended: requestToFirstBufferMs=\(Self.formatMilliseconds(requestToFirstBufferMs), privacy: .public), sampleCount=\(processedSamples.count, privacy: .public)"
            )
        }

        if publishesLevelAfterDeliveryPass {
            publishAudioLevelAfterDeliveryPass(normalizedLevel, rms: rms)
        } else {
            publishAudioLevel(normalizedLevel, rms: rms, force: didReceiveFirstBuffer)
        }
        if didReceiveFirstBuffer {
            let firstBufferUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.main.async { [weak self] in
                self?.onFirstRecordingAudioBuffer?(firstBufferUptimeNanoseconds)
            }
        }
    }

    private func logFirstConvertedBufferIfNeeded(
        sampleCount: Int,
        requestToFirstBufferMs: inout Double?
    ) {
        bufferLock.withLock {
            guard !hasLoggedFirstConvertedSample else { return }
            hasLoggedFirstConvertedSample = true
            requestToFirstBufferMs = Self.elapsedMilliseconds(
                from: recordingRequestUptimeNanoseconds,
                to: DispatchTime.now().uptimeNanoseconds
            )
        }

        if let requestToFirstBufferMs {
            logger.info(
                "First recording audio buffer received: requestToFirstBufferMs=\(Self.formatMilliseconds(requestToFirstBufferMs), privacy: .public), sampleCount=\(sampleCount, privacy: .public)"
            )
        }
    }

    private func publishAudioLevel(_ level: Float, rms: Float, force: Bool = false) {
        let now = DispatchTime.now().uptimeNanoseconds
        var shouldPublishNow = false
        var publishDelayNanoseconds: UInt64?

        audioLevelPublishLock.lock()
        let elapsed = now &- lastAudioLevelPublishUptimeNanoseconds
        if force || lastAudioLevelPublishUptimeNanoseconds == 0 || elapsed >= Self.audioLevelPublishIntervalNanoseconds {
            lastAudioLevelPublishUptimeNanoseconds = now
            pendingAudioLevelUpdate = nil
            shouldPublishNow = true
        } else {
            pendingAudioLevelUpdate = (level, rms)
            if !isAudioLevelPublishScheduled {
                isAudioLevelPublishScheduled = true
                publishDelayNanoseconds = Self.audioLevelPublishIntervalNanoseconds - elapsed
            }
        }
        audioLevelPublishLock.unlock()

        if shouldPublishNow {
            DispatchQueue.main.async { [weak self] in
                self?.audioLevel = level
                self?.rawAudioLevel = rms
            }
        }

        if let publishDelayNanoseconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(publishDelayNanoseconds))) { [weak self] in
                self?.flushPendingAudioLevelUpdate()
            }
        }
    }

    /// An input-only HAL session hands its slices to `processingQueue` in passes of several
    /// slices. The level of a pass's last slice is published right after the pass, without
    /// the timer that `publishAudioLevel` needs to catch up with throttled slices.
    private func publishAudioLevelAfterDeliveryPass(_ level: Float, rms: Float) {
        let schedulesPublish = audioLevelPublishLock.withLock {
            pendingAudioLevelUpdate = (level, rms)
            guard !isAudioLevelPublishScheduled else { return false }
            isAudioLevelPublishScheduled = true
            return true
        }
        guard schedulesPublish else { return }
        processingQueue.async { [weak self] in
            guard let self else { return }
            let update = audioLevelPublishLock.withLock { () -> (level: Float, rms: Float)? in
                let update = pendingAudioLevelUpdate
                pendingAudioLevelUpdate = nil
                isAudioLevelPublishScheduled = false
                if update != nil {
                    lastAudioLevelPublishUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
                }
                return update
            }
            guard let update else { return }
            DispatchQueue.main.async { [weak self] in
                self?.audioLevel = update.level
                self?.rawAudioLevel = update.rms
            }
        }
    }

    private func flushPendingAudioLevelUpdate() {
        let update: (level: Float, rms: Float)?

        audioLevelPublishLock.lock()
        update = pendingAudioLevelUpdate
        pendingAudioLevelUpdate = nil
        isAudioLevelPublishScheduled = false
        if update != nil {
            lastAudioLevelPublishUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        }
        audioLevelPublishLock.unlock()

        guard let update else { return }
        audioLevel = update.level
        rawAudioLevel = update.rms
    }

    private func resetAudioLevelPublishing() {
        audioLevelPublishLock.lock()
        lastAudioLevelPublishUptimeNanoseconds = 0
        pendingAudioLevelUpdate = nil
        isAudioLevelPublishScheduled = false
        audioLevelPublishLock.unlock()
    }

#if DEBUG
    func testingNotifyFirstRecordingAudioBuffer() {
        onFirstRecordingAudioBuffer?(DispatchTime.now().uptimeNanoseconds)
    }
#endif

    private func setLastStopGraceCaptureApplied(_ applied: Bool) {
        stopStateLock.withLock {
            _lastStopGraceCaptureApplied = applied
        }
    }

    private func setLastStopReleaseTail(_ outcome: ReleaseTailOutcome) {
        stopStateLock.withLock {
            _lastStopReleaseTail = outcome
        }
    }

    private func engineUsesVoiceProcessing(_ engine: AVAudioEngine) -> Bool {
        voiceProcessingEnginesLock.withLock { voiceProcessingEngines.contains(engine) }
    }

    private func setEngineUsesVoiceProcessing(_ engine: AVAudioEngine, _ used: Bool) {
        voiceProcessingEnginesLock.withLock {
            if used {
                voiceProcessingEngines.add(engine)
            } else {
                voiceProcessingEngines.remove(engine)
            }
        }
    }

    private func setLastStopUsedVoiceProcessing(_ used: Bool) {
        stopStateLock.withLock {
            _lastStopUsedVoiceProcessing = used
        }
    }

    /// Keeps capturing for a moment after the stop request: the short-speech grace (#157) for
    /// a recording that has barely any audio yet, then the release tail the policy asks for.
    /// Both are measured from the stop request, so the grace counts toward the tail.
    private func captureAudioAfterStopRequest(policy: StopPolicy) async {
        guard case .finalizeShortSpeech(_, let maxExtraCapture, let pollInterval, let releaseTail) = policy else {
            setLastStopGraceCaptureApplied(false)
            setLastStopReleaseTail(.notRequested)
            return
        }
        let clock = ContinuousClock()
        let start = clock.now
        func elapsed() -> TimeInterval {
            let duration = clock.now - start
            return Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }

        var graceApplied = false
        if policy.shouldApplyGracePeriod(bufferedDuration: postRequestBufferDuration) {
            graceApplied = true
            // A cancelled stop ends the wait; the capture teardown still runs after it.
            while !Task.isCancelled,
                  elapsed() < maxExtraCapture,
                  policy.shouldApplyGracePeriod(bufferedDuration: postRequestBufferDuration) {
                try? await Task.sleep(for: .seconds(pollInterval))
            }
        }
        setLastStopGraceCaptureApplied(graceApplied)

        guard let releaseTail else {
            setLastStopReleaseTail(.notRequested)
            return
        }
        guard releaseTail.appliesToRecording(bufferedDuration: postRequestBufferDuration) else {
            setLastStopReleaseTail(.skippedShortRecording)
            return
        }
        let outcome: ReleaseTailOutcome
        var speechFloor = DictationSpeechActivity.speechRMSFloor
        while true {
            if Task.isCancelled {
                outcome = .cancelled(duration: elapsed())
                break
            }
            let input = releaseTailInput(count: releaseTail.quietSampleCount)
            speechFloor = input.speechFloor
            if releaseTail.isSettled(trailingSamples: input.samples, speechFloor: speechFloor) {
                outcome = .settled(duration: elapsed())
                break
            }
            let elapsedSoFar = elapsed()
            if elapsedSoFar >= releaseTail.maxDuration {
                outcome = .reachedMaxDuration(duration: elapsedSoFar)
                break
            }
            try? await Task.sleep(for: .seconds(min(pollInterval, releaseTail.maxDuration - elapsedSoFar)))
        }
        setLastStopReleaseTail(outcome)
        logger.info(
            "Stop release tail: outcome=\(outcome.logDescription, privacy: .public), postRequestDuration=\(String(format: "%.3f", self.postRequestBufferDuration), privacy: .public)s, speechFloor=\(String(format: "%.4f", speechFloor), privacy: .public)"
        )
    }

    /// The newest `count` samples for the release-tail quiet check and the floor to judge them
    /// against: the input before the gain while a microphone gain is on, otherwise the recording.
    private func releaseTailInput(count: Int) -> (samples: ArraySlice<Float>, speechFloor: Float) {
        bufferLock.withLock {
            unboostedInput.releaseTailInput(count: count)
                ?? (ArraySlice(sampleBuffer.suffix(count)), DictationSpeechActivity.speechRMSFloor)
        }
    }

    private func drainSampleBuffer() -> [Float] {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        let samples = sampleBuffer
        sampleBuffer.removeAll()
        unboostedInput = UnboostedInput()
        prerollHeadSampleCount = 0
        return samples
    }

    private static func elapsedMilliseconds(from start: UInt64?, to end: UInt64) -> Double? {
        guard let start, end >= start else { return nil }
        return Double(end - start) / 1_000_000
    }

    private static func formatMilliseconds(_ value: Double?) -> String {
        guard let value else { return "n/a" }
        return String(format: "%.1f", value)
    }

    private func validateRecordingInputFormat(_ format: AVAudioFormat, preferredDeviceID: AudioDeviceID?) throws {
        do {
            try validateInputFormat(format, for: preferredDeviceID)
        } catch let error as SelectedInputDeviceError {
            throw mapSelectedInputDeviceError(error)
        } catch {
            throw AudioRecordingError.noMicrophoneDetected
        }
    }

    /// Clears the terminal-recovery error after a downstream observer has
    /// handled it. Called from `DictationViewModel` once the session is
    /// unwound so the @Published value doesn't linger for later bindings.
    func clearRecoveryError() {
        publishRecoveryError(nil)
    }

    var latestRecoveryRecordingURL: URL? {
        recoveryAudioStore.latestRecoveryURL
    }

    var recoveryRecordingURLs: [URL] {
        recoveryAudioStore.recoveryURLs
    }

    @MainActor
    @discardableResult
    func updateRecoveryRetentionPolicy(_ policy: DictationRecoveryRetentionPolicy) -> [URL] {
        let urls = recoveryAudioStore.updateRetentionPolicy(policy)
        publishRecoverableRecordingURLs(urls)
        return urls
    }

    @MainActor
    @discardableResult
    func refreshRecoveryRecordings() -> [URL] {
        let urls = recoveryAudioStore.refreshRetention()
        publishRecoverableRecordingURLs(urls)
        return urls
    }

    @discardableResult
    func preserveActiveRecoveryRecording() -> URL? {
        preserveActiveRecoveryRecordingResult().latestRecoveryURL
    }

    func preserveActiveRecoveryRecordingResult(successful: Bool = false) -> DictationRecoveryPreservationResult {
        let result = recoveryAudioStore.preserveActiveRecordingResult(successful: successful)
        publishRecoverableRecordingURLs(recoveryAudioStore.recoveryURLs)
        return result
    }

    /// Preserves the active recovery recording without blocking the caller. The recovery
    /// store's serial queue still runs it before a later recording start or discard.
    func preserveActiveRecoveryRecordingInBackground(successful: Bool = false) {
        recoveryAudioStore.preserveActiveRecordingResultInBackground(successful: successful) { [weak self] result, _ in
            logger.info(
                "Recovery audio preserved in background: successful=\(successful, privacy: .public), retained=\(result.newlyPreservedURL != nil, privacy: .public)"
            )
            // Re-read the store on the main thread instead of publishing this snapshot: a discard
            // that runs before this block would otherwise be undone by stale URLs.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.publishRecoverableRecordingURLs(self.recoveryAudioStore.recoveryURLs)
            }
        }
    }

    /// Blocks until queued recovery preservation has finalized its audio file, for example before
    /// the app terminates. Otherwise the next launch deletes the unfinished active file.
    func waitForPendingRecoveryPreservation() {
        recoveryAudioStore.waitForPendingOperations()
    }

    func discardActiveRecoveryRecording() {
        discardActiveRecoveryRecording(keepingLatest: true)
    }

    func discardRecoveryRecording(at url: URL) {
        recoveryAudioStore.discardRecovery(at: url)
        publishRecoverableRecordingURLs(recoveryAudioStore.recoveryURLs)
    }

    func discardAllRecoveryRecordings() {
        recoveryAudioStore.discardAllRecoveries()
        publishRecoverableRecordingURLs([])
    }

    private func discardActiveRecoveryRecording(keepingLatest: Bool) {
        recoveryAudioStore.discardActiveRecording(keepingLatest: keepingLatest)
        publishRecoverableRecordingURLs(recoveryAudioStore.recoveryURLs)
    }

    private func publishRecoverableRecordingURLs(_ urls: [URL]) {
        let latestURL = urls.first
        if Thread.isMainThread {
            recoverableRecordingURLs = urls
            recoverableRecordingURL = latestURL
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.recoverableRecordingURLs = urls
                self?.recoverableRecordingURL = latestURL
            }
        }
    }

    private func mapSelectedInputDeviceError(_ error: SelectedInputDeviceError) -> AudioRecordingError {
        switch error {
        case .unavailable:
            return .selectedInputDeviceUnavailable
        case .incompatible(let issue):
            return .selectedInputDeviceIncompatible(issue)
        case .routingConflict:
            return .audioRoutingConflict
        }
    }

    private func armStartupConfigurationChangeGuard(for engine: AVAudioEngine, expectedTapFormat: AVAudioFormat) {
        engineLock.withLock {
            startupConfigurationChangeGuard = StartupConfigurationChangeGuard(engine: engine, expectedTapFormat: expectedTapFormat)
        }
    }

    private func consumeStartupConfigurationChangeGuardIfNeeded(for engine: AVAudioEngine) -> Bool {
        let engineID = ObjectIdentifier(engine)
        let shouldInspectLiveFormat = engineLock.withLock {
            startupConfigurationChangeGuard?.engineID == engineID
        }
        guard shouldInspectLiveFormat else { return false }
        return consumeStartupConfigurationChangeGuardIfMatching(for: engine, liveFormat: engine.inputNode.outputFormat(forBus: 0))
    }

    private func consumeStartupConfigurationChangeGuardIfMatching(for engine: AVAudioEngine, liveFormat: AVAudioFormat) -> Bool {
        let engineID = ObjectIdentifier(engine)
        let guardState: StartupConfigurationChangeGuard? = engineLock.withLock {
            guard let guardState = startupConfigurationChangeGuard, guardState.engineID == engineID else {
                return nil
            }
            startupConfigurationChangeGuard = nil
            return guardState
        }
        guard let guardState else { return false }
        return guardState.matches(liveFormat)
    }

    private func validateTapInstallationPreconditions(expected: AVAudioFormat, current: AVAudioFormat) throws {
        let currentSampleRate = current.sampleRate
        let currentChannelCount = current.channelCount
        let matchesExpected = currentSampleRate == expected.sampleRate && currentChannelCount == expected.channelCount

        guard currentSampleRate > 0, currentChannelCount > 0, matchesExpected else {
            throw Self.makeTransientFormatMismatchError(expected: expected, current: current)
        }
    }

    static func makeTransientFormatMismatchError(expected: AVAudioFormat, current: AVAudioFormat) -> NSError {
        NSError(
            domain: AudioEngineRecoveryErrorDomains.transientFormatMismatch,
            code: 0,
            userInfo: [
                NSLocalizedDescriptionKey: "Format mismatch before installTap: expected \(expected.sampleRate) Hz/\(expected.channelCount) ch, got \(current.sampleRate) Hz/\(current.channelCount) ch"
            ]
        )
    }
}

struct AudioInputReadinessSnapshot: Equatable, Sendable {
    let generation: UInt64
    let consecutiveBufferCount: Int
    let buffersSinceSignal: Int
    let continuousDuration: TimeInterval
    let lastBufferTimestamp: TimeInterval
}

final class BluetoothInputStartupTracker: @unchecked Sendable {
    enum ConsumeDisposition: Equatable {
        case ignored
        case staged
        case appendDirectly
    }

    struct Promotion {
        let generation: UInt64
        let samples: [Float]
        let peakInputRMS: Float
        let readinessDuration: TimeInterval
    }

    private struct State {
        var generation: UInt64 = 0
        var isActive = false
        var isReady = false
        var generationStartedAt: TimeInterval = 0
        var streakStartedAt: TimeInterval?
        var lastBufferTimestamp: TimeInterval?
        var consecutiveBufferCount = 0
        var buffersSinceSignal = 0
        var stagedSamples: [Float] = []
        var peakInputRMS: Float = 0
    }

    private static let maximumBufferGap: TimeInterval = 0.25
    private static let signalPeakThreshold: Float = 0.000_01
    private let now: @Sendable () -> TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(now: @escaping @Sendable () -> TimeInterval = { CFAbsoluteTimeGetCurrent() }) {
        self.now = now
    }

    func beginGeneration() -> UInt64 {
        let timestamp = now()
        return state.withLock { state in
            state.generation &+= 1
            state.isActive = true
            state.isReady = false
            state.generationStartedAt = timestamp
            state.streakStartedAt = nil
            state.lastBufferTimestamp = nil
            state.consecutiveBufferCount = 0
            state.buffersSinceSignal = 0
            state.stagedSamples.removeAll(keepingCapacity: true)
            state.peakInputRMS = 0
            return state.generation
        }
    }

    func disarm(generation: UInt64) {
        state.withLock { state in
            guard state.generation == generation else { return }
            state.isActive = false
            state.isReady = false
            state.streakStartedAt = nil
            state.lastBufferTimestamp = nil
            state.consecutiveBufferCount = 0
            state.buffersSinceSignal = 0
            state.stagedSamples.removeAll(keepingCapacity: false)
            state.peakInputRMS = 0
        }
    }

    var currentGenerationIfAvailable: UInt64? {
        state.withLockIfAvailable { $0.generation }
    }

    func isActiveGeneration(_ generation: UInt64) -> Bool {
        state.withLock { $0.isActive && $0.generation == generation }
    }

    func armExistingGeneration(_ generation: UInt64) -> UInt64? {
        let timestamp = now()
        return state.withLock { state in
            guard state.generation == generation else { return nil }
            state.generation &+= 1
            state.isActive = true
            state.isReady = false
            state.generationStartedAt = timestamp
            state.streakStartedAt = nil
            state.lastBufferTimestamp = nil
            state.consecutiveBufferCount = 0
            state.buffersSinceSignal = 0
            state.stagedSamples.removeAll(keepingCapacity: true)
            state.peakInputRMS = 0
            return state.generation
        }
    }

    func consume(
        samples: [Float],
        inputRMS: Float,
        generation: UInt64
    ) -> ConsumeDisposition {
        let timestamp = now()
        let containsSignal = samples.contains { abs($0) > Self.signalPeakThreshold }

        return state.withLock { state in
            guard state.isActive, state.generation == generation else {
                return .ignored
            }
            guard !state.isReady else {
                return .appendDirectly
            }

            if let lastBufferTimestamp = state.lastBufferTimestamp,
               timestamp - lastBufferTimestamp <= Self.maximumBufferGap {
                state.consecutiveBufferCount += 1
                if state.buffersSinceSignal > 0 {
                    state.buffersSinceSignal += 1
                }
            } else {
                state.streakStartedAt = timestamp
                state.consecutiveBufferCount = 1
                state.buffersSinceSignal = 0
            }

            if containsSignal, state.buffersSinceSignal == 0 {
                state.buffersSinceSignal = 1
            }
            state.lastBufferTimestamp = timestamp
            state.stagedSamples.append(contentsOf: samples)
            if inputRMS > state.peakInputRMS {
                state.peakInputRMS = inputRMS
            }
            return .staged
        }
    }

    func snapshot(for generation: UInt64) -> AudioInputReadinessSnapshot? {
        state.withLock { state in
            guard state.isActive,
                  !state.isReady,
                  state.generation == generation,
                  let streakStartedAt = state.streakStartedAt,
                  let lastBufferTimestamp = state.lastBufferTimestamp else {
                return nil
            }
            return AudioInputReadinessSnapshot(
                generation: generation,
                consecutiveBufferCount: state.consecutiveBufferCount,
                buffersSinceSignal: state.buffersSinceSignal,
                continuousDuration: max(0, lastBufferTimestamp - streakStartedAt),
                lastBufferTimestamp: lastBufferTimestamp
            )
        }
    }

    func promoteCurrentGeneration() -> Promotion? {
        let timestamp = now()
        return state.withLock { state in
            guard state.isActive, !state.isReady else { return nil }
            state.isReady = true
            let promotion = Promotion(
                generation: state.generation,
                samples: state.stagedSamples,
                peakInputRMS: state.peakInputRMS,
                readinessDuration: max(0, timestamp - state.generationStartedAt)
            )
            state.stagedSamples.removeAll(keepingCapacity: false)
            return promotion
        }
    }

    func reset() {
        state.withLock { state in
            state.isActive = false
            state.isReady = false
            state.streakStartedAt = nil
            state.lastBufferTimestamp = nil
            state.consecutiveBufferCount = 0
            state.buffersSinceSignal = 0
            state.stagedSamples.removeAll(keepingCapacity: false)
            state.peakInputRMS = 0
        }
    }
}

/// What a Bluetooth input delivered when it became ready.
enum AudioInputReadiness: Equatable {
    case signal
    /// Steady buffers of digital silence: a muted microphone, or a route that came up dead.
    case silentStream
}

protocol AudioInputReadinessChecking: AnyObject {
    /// `silentFallback` overrides how long a steady silent stream has to run before it counts as ready.
    func waitForInitialInput(
        label: String,
        deadline: TimeInterval?,
        silentFallback: TimeInterval?,
        readinessSnapshot: () -> AudioInputReadinessSnapshot?,
        isEngineRunning: (() -> Bool)?,
        shouldCancel: () -> Bool
    ) throws -> AudioInputReadiness
}

final class BluetoothInputReadinessChecker: AudioInputReadinessChecking {
    private let timeout: TimeInterval
    private let silentFallback: TimeInterval
    private let missingBufferRecoveryInterval: TimeInterval
    private let maximumBufferGap: TimeInterval
    private let requiredSignalBufferCount: Int
    private let pollInterval: TimeInterval
    private let now: () -> TimeInterval
    private let sleep: (TimeInterval) -> Void

    init(
        timeout: TimeInterval = 5.0,
        silentFallback: TimeInterval = 3.0,
        missingBufferRecoveryInterval: TimeInterval = 3.0,
        maximumBufferGap: TimeInterval = 0.25,
        requiredSignalBufferCount: Int = 3,
        pollInterval: TimeInterval = 0.01,
        now: @escaping () -> TimeInterval = { CFAbsoluteTimeGetCurrent() },
        sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) {
        self.timeout = timeout
        self.silentFallback = silentFallback
        self.missingBufferRecoveryInterval = missingBufferRecoveryInterval
        self.maximumBufferGap = maximumBufferGap
        self.requiredSignalBufferCount = requiredSignalBufferCount
        self.pollInterval = pollInterval
        self.now = now
        self.sleep = sleep
    }

    @discardableResult
    func waitForInitialInput(
        label: String,
        deadline: TimeInterval?,
        silentFallback: TimeInterval? = nil,
        readinessSnapshot: () -> AudioInputReadinessSnapshot?,
        isEngineRunning: (() -> Bool)?,
        shouldCancel: () -> Bool
    ) throws -> AudioInputReadiness {
        let silentFallback = silentFallback ?? self.silentFallback
        let startedAt = now()
        let localDeadline = startedAt + timeout
        let effectiveDeadline = min(localDeadline, deadline ?? localDeadline)
        while now() < effectiveDeadline {
            if shouldCancel() {
                throw CancellationError()
            }
            if let isEngineRunning, !isEngineRunning() {
                throw makeStartupRouteChangeError(
                    label: label,
                    detail: "Bluetooth input route changed before readiness"
                )
            }
            if let snapshot = readinessSnapshot() {
                if snapshot.buffersSinceSignal >= requiredSignalBufferCount {
                    logger.info(
                        "\(label, privacy: .public) Bluetooth input delivered stable non-silent audio in generation \(snapshot.generation, privacy: .public)"
                    )
                    return .signal
                }
                if snapshot.consecutiveBufferCount >= requiredSignalBufferCount,
                   snapshot.continuousDuration >= silentFallback {
                    logger.info(
                        "\(label, privacy: .public) Bluetooth input delivered a stable silent stream for \(silentFallback, privacy: .public)s in generation \(snapshot.generation, privacy: .public)"
                    )
                    return .silentStream
                }
                if now() - snapshot.lastBufferTimestamp > maximumBufferGap {
                    throw makeStartupRouteChangeError(
                        label: label,
                        detail: "Bluetooth input stalled before readiness"
                    )
                }
            } else if now() - startedAt >= missingBufferRecoveryInterval {
                throw makeStartupRouteChangeError(
                    label: label,
                    detail: "Bluetooth input did not deliver buffers before readiness"
                )
            }
            sleep(min(pollInterval, max(0, effectiveDeadline - now())))
        }

        if shouldCancel() {
            throw CancellationError()
        }
        if let isEngineRunning, !isEngineRunning() {
            throw makeStartupRouteChangeError(
                label: label,
                detail: "Bluetooth input route changed before readiness"
            )
        }

        logger.error("\(label, privacy: .public) Bluetooth input did not deliver audio within \(self.timeout, privacy: .public)s after engine start")
        throw AudioRecordingService.AudioRecordingError.noAudioData
    }

    private func makeStartupRouteChangeError(label: String, detail: String) -> NSError {
        NSError(
            domain: AudioEngineRecoveryErrorDomains.transientFormatMismatch,
            code: 0,
            userInfo: [
                NSLocalizedDescriptionKey: "\(label) \(detail)"
            ]
        )
    }
}

#if DEBUG
extension AudioRecordingService {
    func testingBlockRecordingStartQueue(until semaphore: DispatchSemaphore) {
        recordingStartQueue.async {
            semaphore.wait()
        }
    }

    func testingWaitForScheduledRecordingInputPreparation() async {
        await withCheckedContinuation { continuation in
            recordingStartQueue.asyncAfter(deadline: .now() + 0.01) {
                continuation.resume()
            }
        }
    }

    /// Waits until the recovery that is running and the failure it reports are done.
    func testingWaitForRecovery() async {
        await withCheckedContinuation { continuation in
            recoveryQueue.async { [recordingStartQueue] in
                recordingStartQueue.async { continuation.resume() }
            }
        }
    }

    func testingSetPreparedDefaultInput(
        _ engine: AVAudioEngine,
        deviceID: AudioDeviceID,
        isStreaming: Bool = false
    ) {
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.targetSampleRate, channels: 1)!
        engineLock.withLock {
            preparedDefaultInput = PreparedDefaultInput(
                engine: engine,
                input: PreparedInputID(deviceID: deviceID, preparationKey: "id:\(deviceID)"),
                tapFormat: format,
                isStreaming: isStreaming
            )
        }
    }

    func testingHasPreparedDefaultInput() -> Bool {
        engineLock.withLock { preparedDefaultInput != nil }
    }

    func testingHandlePrerollStreamFailure(reason: String, streamGeneration: UInt64?) {
        handlePrerollStreamFailure(reason: reason, streamGeneration: streamGeneration)
    }

    func testingHasStreamingBuiltInInput() -> Bool {
        engineLock.withLock { preparedDefaultInput?.isStreaming == true }
    }

    func testingInstallArmedConfigurationObserver(for engine: AVAudioEngine, preparationGeneration: UInt64) {
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.targetSampleRate, channels: 1)!
        installArmedConfigurationObserver(for: engine, tapFormat: format, preparationGeneration: preparationGeneration)
    }

    func testingClaimPreparedBluetoothInputIfEligible() -> Bool {
        claimPreparedBluetoothInputIfEligible() != nil
    }

    func testingClaimPreparedDefaultInputIfEligible() -> AVAudioEngine? {
        claimPreparedDefaultInputIfEligible()?.engine
    }

    @discardableResult
    func testingReplaceAudioEngineForRecoveryIfNeeded(_ engine: AVAudioEngine) -> AVAudioEngine? {
        replaceAudioEngineForRecoveryIfNeeded(engine)
    }

    func testingSetAudioEngine(_ engine: AVAudioEngine?) {
        engineLock.withLock {
            audioEngine = engine
            inputCaptureSession = nil
        }
    }

    func testingCurrentAudioEngine() -> AVAudioEngine? {
        engineLock.withLock { audioEngine }
    }

    var testingIsRecordingActive: Bool { isRecordingActive }

    var testingIsMicrophonePrerollActive: Bool { isMicrophonePrerollActive }

    func testingGiveUpPrerollRearm() {
        prerollLifecycle.withLock { state in
            for attempt in 0...MicrophonePrerollRearmPolicy.maximumFailuresInWindow {
                _ = state.rearmPolicy.recordFailure(at: TimeInterval(attempt))
            }
        }
    }

    var testingPrerollRearmHasGivenUp: Bool {
        prerollLifecycle.withLock { $0.rearmPolicy.hasGivenUp }
    }

    func testingHasPreparedBluetoothInput() -> Bool {
        engineLock.withLock { preparedBluetoothInput != nil }
    }

    func testingPreparedInputGeneration() -> UInt64 {
        engineLock.withLock { preparedInputGeneration }
    }

    func testingSetPreparedBluetoothInput(_ engine: AVAudioEngine, deviceID: AudioDeviceID) {
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.targetSampleRate, channels: 1)!
        engineLock.withLock {
            preparedBluetoothInput = PreparedBluetoothInput(
                engine: engine,
                deviceID: deviceID,
                tapFormat: format,
                inputGeneration: 1
            )
        }
    }

    func testingClaimPreparedBluetoothInput(_ engine: AVAudioEngine, deviceID: AudioDeviceID) -> Bool {
        let format = AVAudioFormat(standardFormatWithSampleRate: Self.targetSampleRate, channels: 1)!
        engineLock.withLock {
            preparedBluetoothInput = PreparedBluetoothInput(
                engine: engine,
                deviceID: deviceID,
                tapFormat: format,
                inputGeneration: 1
            )
        }
        return claimPreparedBluetoothInputIfEligible() != nil
    }

    func testingHasPreparedInputOnlyCapture(deviceID: AudioDeviceID) -> Bool {
        engineLock.withLock { preparedInputOnlyCapture?.deviceID == deviceID }
    }

    func testingSelectedInputDeviceName() -> String? {
        configLock.withLock { _selectedInputDeviceName }
    }

    func testingSelectedInputRoute() -> (deviceID: AudioDeviceID?, usesBluetoothTransport: Bool) {
        configLock.withLock { (_selectedDeviceID, _selectedInputDeviceUsesBluetoothTransport) }
    }

    func testingValidateTapInstallationPreconditions(expected: AVAudioFormat, current: AVAudioFormat) throws {
        try validateTapInstallationPreconditions(expected: expected, current: current)
    }

    func testingArmStartupConfigurationChangeGuard(for engine: AVAudioEngine, expectedTapFormat: AVAudioFormat) {
        armStartupConfigurationChangeGuard(for: engine, expectedTapFormat: expectedTapFormat)
    }

    func testingConsumeStartupConfigurationChangeGuardIfMatching(for engine: AVAudioEngine, liveFormat: AVAudioFormat) -> Bool {
        consumeStartupConfigurationChangeGuardIfMatching(for: engine, liveFormat: liveFormat)
    }

    func testingWaitForInitialInputReadinessIfNeeded(
        generation: UInt64,
        silentStreamHandling: BluetoothSilentStreamHandling = .accept,
        isEngineRunning: (() -> Bool)? = nil,
        shouldCancel: @escaping () -> Bool = { false }
    ) throws {
        try waitForInitialInputReadinessIfNeeded(
            label: "test",
            generation: generation,
            silentStreamHandling: silentStreamHandling,
            isEngineRunning: isEngineRunning,
            shouldCancel: shouldCancel
        )
    }

    func testingBeginBluetoothInputGeneration() -> UInt64 {
        bluetoothInputStartupTracker.beginGeneration()
    }

    @discardableResult
    func testingConsumeBluetoothInputSamples(
        _ samples: [Float],
        inputRMS: Float,
        generation: UInt64
    ) -> BluetoothInputStartupTracker.ConsumeDisposition {
        bluetoothInputStartupTracker.consume(
            samples: samples,
            inputRMS: inputRMS,
            generation: generation
        )
    }

    func testingProcessConvertedSamples(_ samples: [Float]) {
        var samples = samples
        processConvertedSamples(&samples)
    }

    /// Processes `slices` as one delivery pass of an input-only session.
    func testingProcessInputOnlyDeliveryPass(_ slices: [[Float]]) {
        processingQueue.sync {
            for slice in slices {
                var samples = slice
                processConvertedSamples(&samples, publishesLevelAfterDeliveryPass: true)
            }
        }
    }

    func testingMarkAudioLevelPublishedNow() {
        audioLevelPublishLock.lock()
        lastAudioLevelPublishUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        pendingAudioLevelUpdate = nil
        isAudioLevelPublishScheduled = false
        audioLevelPublishLock.unlock()
    }

    func testingFailActiveRecordingDueToRecovery(_ error: AudioRecordingError) {
        failActiveRecordingDueToRecovery(error, recordingID: engineLock.withLock { recordingID })
    }
}
#endif
