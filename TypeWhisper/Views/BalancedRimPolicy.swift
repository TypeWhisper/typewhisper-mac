import Foundation

/// All dimensions are logical macOS points, matching CSS pixels at 100% zoom.
enum BalancedRimGeometry {
    static let defaultThickness: Double = 9
    static let defaultRadius: Double = 18
    static let solidBlur: Double = 0.7
    static let thicknessRange: ClosedRange<Double> = 1...18
    static let radiusRange: ClosedRange<Double> = 0...40

    static func thickness(_ value: Double) -> Double {
        value.isFinite ? min(max(value, thicknessRange.lowerBound), thicknessRange.upperBound) : defaultThickness
    }

    static func radius(_ value: Double) -> Double {
        value.isFinite ? min(max(value, radiusRange.lowerBound), radiusRange.upperBound) : defaultRadius
    }
}

enum BalancedRimPhase: CaseIterable, Equatable, Sendable {
    case speaking, silent, inputted, error

    /// The approved pastel palette mixed 65% toward its more vivid variant.
    var rgb: (Double, Double, Double) {
        switch self {
        case .speaking: (122, 183, 255)
        case .silent: (249, 211, 103)
        case .inputted: (117, 223, 153)
        case .error: (249, 136, 143)
        }
    }
}

/// Hysteresis and asymmetric debounce avoid flashes between syllables.
struct BalancedRimSpeechGate {
    private(set) var state: BalancedRimPhase = .silent
    private var candidateSince: TimeInterval?

    mutating func reset() {
        state = .silent
        candidateSince = nil
    }

    mutating func update(level: Float, now: TimeInterval) -> BalancedRimPhase {
        let target: BalancedRimPhase = state == .speaking
            ? (level < 0.055 ? .silent : .speaking)
            : (level >= 0.10 ? .speaking : .silent)
        guard target != state else {
            candidateSince = nil
            return state
        }
        let since = candidateSince ?? now
        candidateSince = since
        let debounce = target == .speaking ? 0.08 : 0.35
        if now - since >= debounce {
            state = target
            candidateSince = nil
        }
        return state
    }
}

struct BalancedRimCue: Sendable {
    enum Kind: Equatable, Sendable { case start, success, error }
    let kind: Kind
    /// Duration of the actual configured sound, or nil if disabled/unavailable.
    let duration: TimeInterval?
    var envelope: [Double] = []
    var volume: Double = 1

    func energy(at elapsed: TimeInterval) -> Double {
        guard elapsed >= 0 else { return 0 }
        if !envelope.isEmpty, let duration, elapsed < duration {
            let index = Int(elapsed / 0.02)
            return index < envelope.count ? envelope[index] * volume : 0
        }
        return BalancedRimMotion.cueEnergy(elapsed: elapsed, duration: duration ?? 0.24) * (duration == nil ? 0.6 : volume)
    }
}

enum BalancedRimMotion {
    static let entrance: TimeInterval = 0.14
    static let crossfade: TimeInterval = 0.19
    static let exit: TimeInterval = 0.23

    static func feedbackDwell(for phase: BalancedRimPhase, soundDuration: TimeInterval?) -> TimeInterval {
        max(phase == .error ? 1.8 : 1.6, soundDuration ?? 0)
    }

    /// Event-synchronous accent with a decaying tail scaled to the cue length.
    /// No audio is replayed or delayed by the visual indicator.
    static func cueEnergy(elapsed: TimeInterval, duration: TimeInterval) -> Double {
        guard duration > 0, elapsed >= 0, elapsed < duration else { return 0 }
        let remaining = 1 - elapsed / duration
        return remaining * remaining * remaining
    }

    static func smoothedLevel(current: Double, target: Double, dt: TimeInterval) -> Double {
        let timeConstant = target > current ? 0.04 : 0.16
        return current + (target - current) * (1 - exp(-max(0, dt) / timeConstant))
    }
}
