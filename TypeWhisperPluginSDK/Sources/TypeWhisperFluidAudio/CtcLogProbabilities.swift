import CoreML
import FluidAudio
import Foundation

/// The CTC log-probabilities that vocabulary boosting spots terms in and rescores with, computed
/// without FluidAudio 0.17.5's slow conversion. Parakeet's Vocabulary Boosting and the rescoring
/// in Cohere Transcribe (Local) use it.
///
/// `CtcKeywordSpotter.spotKeywordsWithLogProbs` pads every recording to the CTC model's 15 s
/// window and then reads all 188 frames × 1,025 tokens of the output through boxed `NSNumber`
/// subscripts, and copies the audio in one `NSNumber` per sample. Only the frames that cover
/// the audio are kept afterwards, so a two-second dictation pays for the whole window. On a
/// Mac mini M5 Pro the two models take about 10 ms and the conversion about 65 ms more
/// (160 ms more in a Debug build), which the dictation waits for after the key release.
///
/// This runs the same two models on the same input, but copies the audio in bulk, reads the
/// logits through a buffer and normalizes only the frames that cover the audio. The window
/// layout, frame trimming, log-softmax, frame duration and overlap merge follow FluidAudio
/// 0.17.5, so the spotter and the rescorer get the same values as before. One difference:
/// the padding is set to zero; FluidAudio 0.17.5 assumed a zero-filled `MLMultiArray`
/// (fixed upstream in FluidAudio#1003).
///
/// FluidAudio 0.18.2 (#1039) and 0.18.5 (#1173) make its own conversion fast. Remove this type
/// when the plugins move to one of those versions.
public enum CtcLogProbabilities {
    public struct Result: Sendable, Equatable {
        /// Log-probabilities per frame, `[frames][tokens]`.
        public let logProbs: [[Float]]
        /// Seconds of audio per frame.
        public let frameDuration: Double

        public init(logProbs: [[Float]], frameDuration: Double) {
            self.logProbs = logProbs
            self.frameDuration = frameDuration
        }
    }

    /// FluidAudio's CTC window and the overlap between windows of longer audio.
    static let windowSamples = ASRConstants.maxModelSamples
    static let chunkOverlapSamples = 32_000

    private enum Feature {
        static let audio = "audio"
        static let audioLength = "audio_length"
        static let mel = "melspectrogram_features"
        static let melLength = "mel_length"
        static let encoderFlag = "input_1"
        static let rawLogits = "ctc_head_raw_output"
        static let softmaxOutput = "ctc_head_output"
    }

    /// Whether the CTC models take one window of audio, as FluidAudio's
    /// `parakeet-ctc-110m-coreml` does (a float16 input that Core ML fills from float32).
    /// Otherwise the caller keeps FluidAudio's own spotter.
    public static func supports(_ models: CtcModels) -> Bool {
        guard let audio = models.melSpectrogram.modelDescription.inputDescriptionsByName[Feature.audio]?
            .multiArrayConstraint else { return false }
        let shape = audio.shape.map(\.intValue)
        return [.float32, .float16].contains(audio.dataType)
            && shape.last == windowSamples
            && shape.dropLast().allSatisfy { $0 == 1 }
    }

    public static func compute(
        for audioSamples: [Float],
        models: CtcModels,
        blankId: Int
    ) async throws -> Result {
        guard !audioSamples.isEmpty else { return Result(logProbs: [], frameDuration: 0) }
        guard audioSamples.count > windowSamples else {
            return try await window(audioSamples[...], models: models, blankId: blankId)
        }

        var windows: [Result] = []
        for range in windowRanges(sampleCount: audioSamples.count) {
            try Task.checkCancellation()
            windows.append(try await window(audioSamples[range], models: models, blankId: blankId))
        }
        return merge(windows)
    }

    /// FluidAudio's windows for audio longer than one window: full windows that overlap by
    /// `chunkOverlapSamples`, the last one ending with the audio.
    static func windowRanges(sampleCount: Int) -> [Range<Int>] {
        let stride = windowSamples - chunkOverlapSamples
        var ranges: [Range<Int>] = []
        var start = 0
        while start < sampleCount {
            let end = min(start + windowSamples, sampleCount)
            ranges.append(start..<end)
            if end >= sampleCount { break }
            start += stride
        }
        return ranges
    }

    /// Joins the windows as FluidAudio does: the frames where two windows overlap are averaged
    /// in probability space, the rest is appended.
    static func merge(_ windows: [Result]) -> Result {
        guard let frameDuration = windows.first?.frameDuration, frameDuration > 0 else {
            return Result(logProbs: [], frameDuration: 0)
        }
        let overlapFrames = Int(
            Double(chunkOverlapSamples) / Double(ASRConstants.sampleRate) / frameDuration
        )
        var merged: [[Float]] = []
        for (index, window) in windows.enumerated() where !window.logProbs.isEmpty {
            guard index > 0 else {
                merged.append(contentsOf: window.logProbs)
                continue
            }
            let overlapCount = min(overlapFrames, merged.count, window.logProbs.count)
            let firstOverlap = merged.count - overlapCount
            for offset in 0..<overlapCount {
                merged[firstOverlap + offset] = mergeOverlapFrame(
                    existing: merged[firstOverlap + offset],
                    incoming: window.logProbs[offset]
                )
            }
            if overlapCount < window.logProbs.count {
                merged.append(contentsOf: window.logProbs[overlapCount...])
            }
        }
        return Result(logProbs: merged, frameDuration: frameDuration)
    }

    /// The mean of two frames in probability space (log-mean-exp), as in FluidAudio.
    static func mergeOverlapFrame(existing: [Float], incoming: [Float]) -> [Float] {
        let count = min(existing.count, incoming.count)
        guard count > 0 else { return existing }
        let log2: Float = 0.69314718
        var averaged = [Float](repeating: 0, count: count)
        for index in 0..<count {
            let a = existing[index]
            let b = incoming[index]
            let m = max(a, b)
            averaged[index] = m == -Float.infinity ? -Float.infinity : m + logf(expf(a - m) + expf(b - m)) - log2
        }
        return averaged
    }

    /// The number of frames FluidAudio keeps for `sampleCount` samples of audio in a window
    /// with `totalFrames` frames: the frames that cover the audio, at least one.
    static func framesCovering(sampleCount: Int, totalFrames: Int) -> Int {
        guard sampleCount < windowSamples else { return totalFrames }
        let samplesPerFrame = Double(windowSamples) / Double(totalFrames)
        let frames = Int(ceil(Double(sampleCount) / samplesPerFrame))
        return max(1, min(frames, totalFrames))
    }

    private static func window(
        _ samples: ArraySlice<Float>,
        models: CtcModels,
        blankId: Int
    ) async throws -> Result {
        let sampleCount = min(samples.count, windowSamples)
        let options = AsrModels.optimizedPredictionOptions()

        let audioShape = models.melSpectrogram.modelDescription.inputDescriptionsByName[Feature.audio]?
            .multiArrayConstraint?.shape ?? [NSNumber(value: windowSamples)]
        let audio = try MLMultiArray(shape: audioShape, dataType: .float32)
        audio.withUnsafeMutableBytes { bytes, _ in
            let destination = bytes.bindMemory(to: Float.self)
            // A new MLMultiArray is not zero-filled. Without this, the padding after short audio
            // can turn the mel into NaN, and every frame then comes out blank (FluidAudio #1003).
            destination.update(repeating: 0)
            samples.prefix(sampleCount).withUnsafeBufferPointer { source in
                guard let base = source.baseAddress, let target = destination.baseAddress else { return }
                target.update(from: base, count: source.count)
            }
        }
        let melOutput = try await models.melSpectrogram.compatPrediction(
            from: MLDictionaryFeatureProvider(dictionary: [
                Feature.audio: MLFeatureValue(multiArray: audio),
                Feature.audioLength: MLFeatureValue(multiArray: try int32Scalar(sampleCount)),
            ]),
            options: options
        )
        guard let mel = melOutput.featureValue(for: Feature.mel)?.multiArrayValue else {
            throw ASRError.processingFailed("Missing \(Feature.mel) from the CTC MelSpectrogram model")
        }
        var melLength = melOutput.featureValue(for: Feature.melLength)?.multiArrayValue?[0].intValue
            ?? mel.shape.last?.intValue
        if mel.shape.count == 4 {
            melLength = mel.shape[2].intValue
        }
        guard let melLength, melLength > 0 else {
            throw ASRError.processingFailed("Invalid mel length for the CTC encoder")
        }

        var encoderInput: [String: MLFeatureValue] = [
            Feature.mel: MLFeatureValue(multiArray: mel),
            Feature.melLength: MLFeatureValue(multiArray: try int32Scalar(melLength)),
        ]
        if let flag = try? MLMultiArray(shape: [1, 1, 1, 1], dataType: .float16) {
            flag[0] = 1
            encoderInput[Feature.encoderFlag] = MLFeatureValue(multiArray: flag)
        }
        let encoderOutput = try await models.encoder.compatPrediction(
            from: MLDictionaryFeatureProvider(dictionary: encoderInput),
            options: options
        )
        // Raw logits; the softmax output would be normalized twice.
        guard let logits = encoderOutput.featureValue(for: Feature.rawLogits)?.multiArrayValue
            ?? encoderOutput.featureValue(for: Feature.softmaxOutput)?.multiArrayValue else {
            throw ASRError.processingFailed("Missing CTC head output from the CTC encoder")
        }
        return try logProbabilities(fromLogits: logits, sampleCount: sampleCount, blankId: blankId)
    }

    /// Log-softmax over the frames that cover `sampleCount` samples. The logits are
    /// `[1, frames, tokens]` or `[1, tokens, 1, frames]`.
    static func logProbabilities(fromLogits logits: MLMultiArray, sampleCount: Int, blankId: Int) throws -> Result {
        let rank = logits.shape.count
        guard rank == 3 || rank == 4 else {
            throw ASRError.processingFailed("Unexpected CTC output shape \(logits.shape)")
        }
        let shaped = MLShapedArray<Float>(converting: logits)
        let frameAxis = rank == 3 ? 1 : 3
        let tokenAxis = rank == 3 ? 2 : 1
        let totalFrames = shaped.shape[frameAxis]
        let tokenCount = shaped.shape[tokenAxis]
        guard totalFrames > 0, tokenCount > 0 else { return Result(logProbs: [], frameDuration: 0) }

        let frames = framesCovering(sampleCount: sampleCount, totalFrames: totalFrames)
        let rawLogits = shaped.withUnsafeShapedBufferPointer { buffer, _, strides in
            let frameStride = strides[frameAxis]
            let tokenStride = strides[tokenAxis]
            return (0..<frames).map { frame in
                (0..<tokenCount).map { token in buffer[frame * frameStride + token * tokenStride] }
            }
        }
        let logProbs = CtcKeywordSpotter.applyLogSoftmax(rawLogits: rawLogits, blankId: blankId)
        let frameDuration = Double(sampleCount) / Double(frames) / Double(ASRConstants.sampleRate)
        return Result(logProbs: logProbs, frameDuration: frameDuration)
    }

    private static func int32Scalar(_ value: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1], dataType: .int32)
        array[0] = NSNumber(value: value)
        return array
    }
}
