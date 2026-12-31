/// Adds up the parts of one spoken number and refuses a part that starts the next one.
///
/// Every part must fill places the number still has free: "zweihundert" takes "drei", "zwanzig" does not take
/// "sechsundzwanzig". Speakers put numbers side by side in years, times and lists, and adding those up
/// gives a number nobody said.
struct NumberWordAccumulator {
    private struct Checkpoint {
        let value: Int
        let nextIndex: Int
    }

    private enum Boundary {
        case hundred
        case scale
    }

    private var total = 0
    private var current = 0
    private var nextIndex: Int?
    /// A part below 100 was added since the last hundred or scale.
    private var hasLowPart = false
    private var lastScale: Int?
    private var largestScale: Int?
    // Where the number ends if the parts behind the last hundred or scale belong to the next number.
    private var afterHundred: Checkpoint?
    private var afterScale: Checkpoint?
    private var afterLargestScale: Checkpoint?
    private var pendingBoundary: Boundary?
    private var rolledBack: Checkpoint?

    var isStarted: Bool { nextIndex != nil }

    /// Whether the number ends in a hundred or scale, so that a unit such as "un" completes it.
    var takesUnit: Bool { !hasLowPart && (current >= 100 || total > 0) }

    /// The value and the index behind its last word, or nil when no word was accepted.
    var result: (value: Int, nextIndex: Int)? {
        if let rolledBack { return (rolledBack.value, rolledBack.nextIndex) }
        guard let nextIndex else { return nil }
        return (total + current, nextIndex)
    }

    /// Records that the words before `index` belong to this number.
    mutating func advance(to index: Int) {
        nextIndex = index
        let checkpoint = Checkpoint(value: total + current, nextIndex: index)
        switch pendingBoundary {
        case .hundred: afterHundred = checkpoint
        case .scale:
            afterScale = checkpoint
            if lastScale == largestScale { afterLargestScale = checkpoint }
        case nil: break
        }
        pendingBoundary = nil
    }

    /// Adds a part such as "drei", "zweihundert" or "zweitausendfünfzig".
    mutating func add(_ value: Int) -> Bool {
        guard !hasLowPart, current == 0 || value < 100 else { return false }
        if value >= 1_000 {
            guard current == 0, lastScale.map({ $0 > 1_000 }) ?? true else { return false }
            total += value / 1_000 * 1_000
            current = value % 1_000
            lastScale = 1_000
            largestScale = max(largestScale ?? 0, 1_000)
            pendingBoundary = current == 0 ? .scale : nil
        } else {
            current += value
            pendingBoundary = value > 0 && value % 100 == 0 ? .hundred : nil
        }
        hasLowPart = value == 0 || value % 100 != 0
        return true
    }

    /// Completes a unit with its tens, as in "drei und zwanzig".
    mutating func addTensAfterUnit(_ tens: Int) -> Bool {
        guard (1...9).contains(current) else { return false }
        current += tens
        return true
    }

    mutating func applyHundred() -> Bool {
        guard current < 100 else {
            // "zwei hundert drei hundert": the "drei" already belongs to the next number.
            if hasLowPart { rolledBack = afterHundred }
            return false
        }
        current = max(current, 1) * 100
        hasLowPart = false
        pendingBoundary = .hundred
        return true
    }

    mutating func applyScale(_ scale: Int) -> Bool {
        if scale == lastScale {
            // "zwei tausend drei tausend": everything behind the first "tausend" belongs to the next number.
            rolledBack = afterScale
            return false
        }
        if let lastScale, let largestScale, scale > lastScale {
            guard scale > largestScale else {
                // "cinco mil millones seis mil millones": everything behind the first "millones" is the next number.
                rolledBack = afterLargestScale
                return false
            }
            // "dos mil millones": the larger scale counts everything before it.
            total = (total + current) * scale
        } else {
            total += max(current, 1) * scale
        }
        lastScale = scale
        largestScale = max(largestScale ?? 0, scale)
        current = 0
        hasLowPart = false
        afterHundred = nil
        pendingBoundary = .scale
        return true
    }
}
