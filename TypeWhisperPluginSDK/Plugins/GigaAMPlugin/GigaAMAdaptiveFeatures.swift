import Accelerate
import Foundation

enum GigaAMAdaptiveError: Error {
    case invalidAsset(String)
    case invalidTensor
    case unsupportedAudio
}

final class GigaAMAdaptiveFeatures {
    private let window: [Float]
    private let melBank: [Float]
    private let transform: vDSP_DFT_Setup

    init(window: [Float], melBank: [Float]) throws {
        guard window.count == 320, melBank.count == 64 * 161,
              let transform = vDSP_DFT_zop_CreateSetup(nil, 320, .FORWARD) else {
            throw GigaAMAdaptiveError.invalidAsset("log-mel frontend")
        }
        self.window = window
        self.melBank = melBank
        self.transform = transform
    }

    deinit { vDSP_DFT_DestroySetup(transform) }

    /// No centering. The returned matrix is mel-major, with no trailing padding.
    func compute(_ input: ArraySlice<Float>) throws -> (values: [Float], frames: Int) {
        let n = GigaAMAdaptivePolicy.fftSize
        let hop = GigaAMAdaptivePolicy.hop
        let bins = n / 2 + 1
        let melBins = GigaAMAdaptivePolicy.melBins
        let count = max(GigaAMAdaptivePolicy.sampleRate, input.count)
        guard count <= GigaAMAdaptivePolicy.maximumSamples else { throw GigaAMAdaptiveError.unsupportedAudio }
        let frames = GigaAMAdaptivePolicy.melFrames(sampleCount: count)
        var powers = [Float](repeating: 0, count: frames * bins)
        var real = [Float](repeating: 0, count: n)
        let imaginary = [Float](repeating: 0, count: n)
        var outReal = real
        var outImaginary = real
        for frame in 0..<frames {
            if frame.isMultiple(of: 64) { try Task.checkCancellation() }
            let start = frame * hop
            for i in 0..<n {
                real[i] = start + i < input.count ? input[input.startIndex + start + i] * window[i] : 0
            }
            vDSP_DFT_Execute(transform, real, imaginary, &outReal, &outImaginary)
            for bin in 0..<bins {
                powers[bin * frames + frame] = outReal[bin] * outReal[bin] + outImaginary[bin] * outImaginary[bin]
            }
        }
        var values = [Float](repeating: 0, count: melBins * frames)
        vDSP_mmul(melBank, 1, powers, 1, &values, 1, vDSP_Length(melBins), vDSP_Length(frames), vDSP_Length(bins))
        for i in values.indices { values[i] = logf(min(max(values[i], 1e-9), 1e9)) }
        return (values, frames)
    }
}
