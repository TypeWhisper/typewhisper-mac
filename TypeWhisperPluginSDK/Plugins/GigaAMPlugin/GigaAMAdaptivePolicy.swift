import Foundation

enum GigaAMAdaptiveProfile: Int, CaseIterable, Sendable {
    case short = 512
    case main = 1_024

    var functionName: String {
        switch self {
        case .short: "short"
        case .main: "main"
        }
    }
}

enum GigaAMAdaptivePolicy {
    static let sampleRate = 16_000
    static let fftSize = 320
    static let hop = 160
    static let melBins = 64
    static let encoderWidth = 768
    // The host's 10 s preview fits the main profile. Frame 1,025 starts at hop 1,024
    // and only counts once the entire uncentered FFT window fits.
    static let maximumSamples = fftSize + GigaAMAdaptiveProfile.main.rawValue * hop - 1
    private static let cutWindow = 156_800 // 9.8 s; keep the tuned cuts for long recordings.

    static func profile(frameCount: Int) -> GigaAMAdaptiveProfile? {
        guard frameCount > 0 else { return nil }
        return GigaAMAdaptiveProfile.allCases.first { frameCount <= $0.rawValue }
    }

    /// Keep all samples. For long dictations, compare 100 ms of energy around
    /// candidates in the second half of each window, on the 10 ms feature grid.
    static func ranges(in samples: [Float]) throws -> [Range<Int>] {
        guard !samples.isEmpty else { return [] }
        if samples.count <= maximumSamples { return [0..<samples.count] }
        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > cutWindow {
            try Task.checkCancellation()
            let latest = start + cutWindow
            let earliest = start + cutWindow / 2
            var boundary = earliest
            var quietest = Float.infinity
            candidates: for candidate in stride(from: earliest, through: latest, by: hop) {
                let left = candidate - 800
                let right = min(candidate + 800, samples.count)
                let length = Float(right - left)
                var power: Float = 0
                // Squared energy cannot decrease. Keep the original accumulation order
                // and first minimum, but stop as soon as a candidate cannot win.
                for block in stride(from: left, to: right, by: hop) {
                    for sample in samples[block..<min(block + hop, right)] { power += sample * sample }
                    if power / length >= quietest { continue candidates }
                }
                power /= length
                if power < quietest {
                    quietest = power
                    boundary = candidate
                    if power == 0 { break }
                }
            }
            ranges.append(start..<boundary)
            start = boundary
        }
        if start < samples.count { ranges.append(start..<samples.count) }
        return ranges
    }

    /// Before progress is visible the caller can retry the entire recording on ONNX.
    /// Afterwards keep the prefix and run the failed and remaining ranges on ONNX.
    static func transcribe(
        _ samples: [Float],
        progressIsObservable: Bool = true,
        recognize: (ArraySlice<Float>) throws -> String,
        continueOnCPU: (ArraySlice<Float>) throws -> String,
        publish: (String) throws -> Void,
        failed: () -> Void
    ) throws -> Bool {
        var published = false
        var usingCPU = false
        let chunks = try ranges(in: samples)
        for chunk in chunks {
            try Task.checkCancellation()
            let text: String
            if usingCPU {
                text = try continueOnCPU(samples[chunk])
            } else {
                do {
                    text = try recognize(samples[chunk])
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    failed()
                    guard published else { return false }
                    usingCPU = true
                    text = try continueOnCPU(samples[chunk])
                }
            }
            try Task.checkCancellation()
            // Progress is cumulative. Silence must not re-emit the previous transcript.
            if text.isEmpty && published { continue }
            try publish(text)
            published = published || (progressIsObservable && !text.isEmpty)
        }
        return true
    }
}
