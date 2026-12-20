import Foundation

enum GigaAMAdaptiveProfile: Int, CaseIterable, Sendable {
    case short = 512
    case main = 1_024
    case medium = 2_048
    case long = 3_072

    var functionName: String {
        switch self {
        case .short: "short"
        case .main: "main"
        case .medium: "medium"
        case .long: "long"
        }
    }

    var maximumSamples: Int {
        GigaAMAdaptivePolicy.fftSize + rawValue * GigaAMAdaptivePolicy.hop - 1
    }
}

enum GigaAMAdaptivePolicy {
    static let sampleRate = 16_000
    static let fftSize = 320
    static let hop = 160
    static let melBins = 64
    static let encoderWidth = 768
    static let subsampling = 4
    static let encoderStep = hop * subsampling
    static let maximumSamples = GigaAMAdaptiveProfile.long.maximumSamples

    struct Configuration: Sendable {
        enum Cuts: Sendable { case balanced, quiet }

        let singlePass: GigaAMAdaptiveProfile
        let maxWindow: GigaAMAdaptiveProfile
        let contextFrames: Int
        let cuts: Cuts

        static let production = Self(singlePass: .long, maxWindow: .medium, contextFrames: 32, cuts: .balanced)
    }

    struct Window: Equatable, Sendable {
        /// Full waveform of this encoder invocation, including context at both ends.
        let input: Range<Int>
        /// Disjoint waveform coverage. Used only if the existing failure recovery needs this span.
        let ownedSamples: Range<Int>
        /// Local encoder frames to decode; a context frame never reaches the decoder twice.
        let validFrames: Range<Int>
        let encodedFrameCount: Int
    }

    enum LayoutError: Error { case invalidConfiguration, inconsistentFrameCount }
    typealias WindowRecognizer = (ArraySlice<Float>, Window, Bool) throws -> String?

    static func profile(frameCount: Int) -> GigaAMAdaptiveProfile? {
        guard frameCount > 0 else { return nil }
        return GigaAMAdaptiveProfile.allCases.first { frameCount <= $0.rawValue }
    }

    static func melFrames(sampleCount: Int) -> Int {
        1 + (max(sampleRate, sampleCount) - fftSize) / hop
    }

    static func encoderFrames(sampleCount: Int) -> Int {
        (melFrames(sampleCount: sampleCount) + subsampling - 1) / subsampling
    }

    static func plan(
        _ samples: [Float], configuration: Configuration = .production
    ) throws -> [Window] {
        let n = samples.count
        guard n > 0 else { return [] }
        let total = encoderFrames(sampleCount: n)
        if n <= configuration.singlePass.maximumSamples {
            return [Window(input: 0..<n, ownedSamples: 0..<n, validFrames: 0..<total, encodedFrameCount: total)]
        }

        let context = configuration.contextFrames
        let capacity = configuration.maxWindow.rawValue / subsampling
        // Pair phase is preserved in the middle Zapformer stack, where adjacent 40 ms frames are merged.
        guard (0...((capacity - 17) / 2)).contains(context), context.isMultiple(of: 2) else {
            throw LayoutError.invalidConfiguration
        }
        let maxCore = capacity - 2 * context
        let count = (total + maxCore - 1) / maxCore
        let minCore = max(1, maxCore / 3)
        let power = configuration.cuts == .quiet ? try prefixPower(samples, frames: total) : []

        var windows: [Window] = []
        windows.reserveCapacity(count)
        var start = 0
        for index in 1...count {
            try Task.checkCancellation()
            var end = total
            if index < count {
                let leftBound = max(start + minCore, total - (count - index) * maxCore)
                let lower = (leftBound + 1) / 2 * 2
                let upper = min(start + maxCore, total - (count - index) * minCore) / 2 * 2
                guard lower <= upper else { throw LayoutError.inconsistentFrameCount }
                let rounded = Int((Double(total) * Double(index) / Double(count)).rounded())
                let ideal = min(max((rounded + 1) / 2 * 2, lower), upper)
                end = configuration.cuts == .quiet
                    ? quietBoundary(ideal: ideal, lower: lower, upper: upper, power: power, samples: n)
                    : ideal
            }

            let visibleStart = max(0, start - context)
            let visibleEnd = min(total, end + context)
            // The uncentered FFT consumes an extra hop at the right. Align both the mel grid and
            // the 80 ms pair phase so an owned frame has a unique position in the recording.
            let inputEnd = visibleEnd == total ? n : visibleEnd * encoderStep + fftSize - hop
            let input = (visibleStart * encoderStep)..<inputEnd
            let encodedFrames = visibleEnd - visibleStart
            let ownedEnd = end == total ? n : end * encoderStep
            guard encodedFrames <= capacity, end > start,
                  encodedFrames == encoderFrames(sampleCount: input.count) else {
                throw LayoutError.inconsistentFrameCount
            }
            windows.append(Window(
                input: input,
                ownedSamples: (start * encoderStep)..<ownedEnd,
                validFrames: (start - visibleStart)..<(end - visibleStart),
                encodedFrameCount: encodedFrames
            ))
            start = end
        }
        return windows
    }

    private static func prefixPower(_ samples: [Float], frames: Int) throws -> [Double] {
        var prefix = [Double](repeating: 0, count: frames + 1)
        for frame in 0..<frames {
            if frame.isMultiple(of: 64) { try Task.checkCancellation() }
            let start = min(samples.count, frame * encoderStep)
            let end = min(samples.count, start + encoderStep)
            var power = 0.0
            for sample in samples[start..<end] {
                let value = Double(sample)
                power += value * value
            }
            prefix[frame + 1] = prefix[frame] + power
        }
        return prefix
    }

    private static func quietBoundary(
        ideal: Int, lower: Int, upper: Int, power: [Double], samples: Int
    ) -> Int {
        let total = power.count - 1
        let reference = max(1e-12, power[total] / Double(samples))
        // Score 240 ms of local energy and prefer the closer cut at equal energy; never discard speech.
        var boundary = ideal
        var best = Double.infinity
        for candidate in stride(from: max(lower, ideal - 50), through: min(upper, ideal + 50), by: 2) {
            let from = max(0, candidate - 3)
            let to = min(total, candidate + 3)
            let count = max(1, min(samples, to * encoderStep) - min(samples, from * encoderStep))
            let normalized = (power[to] - power[from]) / Double(count) / reference
            let score = log(max(1e-10, normalized)) + 0.0005 * Double(abs(candidate - ideal))
            if score < best {
                best = score
                boundary = candidate
            }
        }
        return boundary
    }

    static func ranges(in samples: [Float]) throws -> [Range<Int>] {
        try plan(samples).map(\.ownedSamples)
    }

    /// The recognizer supplies cumulative text, using one decoder state per recording.
    /// No length-based route to CPU. Only an actual encoder failure can invoke recovery.
    /// A nil result requests a full retry because the caller hasn't observed speech yet.
    static func transcribe(
        _ samples: [Float],
        configuration: Configuration = .production,
        recognize: WindowRecognizer,
        continueOnCPU: (ArraySlice<Float>) throws -> String,
        publish: ((String) throws -> Void)?,
        failed: () -> Void,
        joinRecovery: (String, String) -> String = { prefix, text in
            [prefix, text].filter { !$0.isEmpty }.joined(separator: " ")
        }
    ) throws -> String? {
        let windows = try plan(samples, configuration: configuration)
        var transcript = ""
        var hadCallback = false
        var publishedSpeech = false
        var recovering = false
        for (index, window) in windows.enumerated() {
            try Task.checkCancellation()
            let previous = transcript
            if !recovering {
                do {
                    let render = publish != nil || index == windows.count - 1
                    if let text = try recognize(samples[window.input], window, render) {
                        transcript = text
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    failed()
                    guard publishedSpeech else { return nil }
                    recovering = true
                }
            }
            if recovering {
                let suffix = try continueOnCPU(samples[window.ownedSamples])
                transcript = joinRecovery(transcript, suffix)
            }
            try Task.checkCancellation()
            if let publish, !hadCallback || previous != transcript {
                try publish(transcript)
                hadCallback = true
                publishedSpeech = publishedSpeech || !transcript.isEmpty
            }
        }
        return transcript
    }
}
