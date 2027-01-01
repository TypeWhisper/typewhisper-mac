import Foundation

enum EnglishNumberWordParser {
    private static let unitValues: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]

    private static let teenValues: [String: Int] = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]

    private static let tensValues: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static let scaleValues: [String: Int] = [
        "thousand": 1_000,
        "million": 1_000_000,
    ]

    // Spoken zeros inside a digit sequence ("four oh two" -> the "oh" is 0).
    // Only read as 0 when flanked by real digits; never starts or ends a run,
    // so a bare interjection "oh" is left alone.
    private static let sequenceZeroWords: Set<String> = ["oh", "o"]

    // Minimum length, in digit positions, before a run of bare single digits is
    // read as one sequence ("one nine eight four" -> 1984) instead of spaced
    // individual digits. Kept high so dictated counting like "one two three"
    // stays split — the false-positive risk lives in the short runs.
    private static let minDigitSequenceLength = 4

    // Unit ordinals 1–9. Used only as the tail of a compound such as
    // "twenty" + "eighth" -> 28th, where the numeric context is unambiguous.
    private static let ordinalUnitValues: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
    ]

    // Ordinals safe to convert on their own. Bare "first" / "second" / "third"
    // are deliberately excluded — in dictation they are too often non-numeric
    // ("first, let's...", "wait a second"). They still convert inside a
    // compound ("twenty first" -> 21st), just not standalone.
    private static let standaloneOrdinalValues: [String: Int] = [
        "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
        "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19,
        "twentieth": 20, "thirtieth": 30, "fortieth": 40, "fiftieth": 50,
        "sixtieth": 60, "seventieth": 70, "eightieth": 80, "ninetieth": 90,
        "hundredth": 100, "thousandth": 1_000,
    ]

    private static let ordinalScales = ["hundredth": 100, "thousandth": 1_000, "millionth": 1_000_000]

    static func parse(_ words: [String]) -> NumberWordNormalizer.ParsedWords? {
        parse(normalizedWords: words.map(normalizeWord))
    }

    /// Parses words that already went through `normalizeWord`.
    /// - Parameter joinsAnd: Whether "and" may link the parts of one number, as in "one hundred and five".
    static func parse(normalizedWords: [String], joinsAnd: Bool = true) -> NumberWordNormalizer.ParsedWords? {
        guard !normalizedWords.isEmpty else { return nil }

        // A long run of bare single digits is a sequence ("one nine eight four"
        // -> 1984), not a cardinal. Checked first because the cardinal path
        // would otherwise emit the same digits spaced apart.
        if let sequence = parseDigitSequence(normalizedWords) {
            return sequence
        }

        var index = 0
        var isNegative = false

        if ["minus", "negative"].contains(normalizedWords[index]) {
            isNegative = true
            index += 1
            guard index < normalizedWords.count else { return nil }
        }

        if let integer = parseInteger(normalizedWords, startingAt: index, joinsAnd: joinsAnd) {
            index = integer.nextIndex

            // "two hundredth" is 200th, but "one hundredth" may also be a fraction.
            if index < normalizedWords.count, let scale = ordinalScales[normalizedWords[index]],
               (2...(scale == 100 ? 19 : 999)).contains(integer.value) {
                index += 1
                return makeResult(integer.value * scale, ordinal: true, isNegative: isNegative, consumedWords: index)
            }

            if index < normalizedWords.count,
               let tail = ordinalTail(normalizedWords[index], after: integer.value) {
                index += 1
                return makeResult(integer.value + tail, ordinal: true, isNegative: isNegative, consumedWords: index)
            }

            var replacement = "\(integer.value)"
            var kind = NumberWordNormalizer.ParsedWords.Kind.number

            if index < normalizedWords.count, normalizedWords[index] == "point" {
                let decimal = parseDecimalDigits(normalizedWords, startingAt: index + 1)
                if !decimal.digits.isEmpty {
                    kind = .decimal
                    replacement += ".\(decimal.digits)"
                    index = decimal.nextIndex
                }
            }

            if isNegative {
                replacement = "-" + replacement
            }

            return NumberWordNormalizer.ParsedWords(value: replacement, consumedWords: index, kind: kind)
        }

        // Standalone ordinal word ("eighth", "twelfth", "twentieth", ...),
        // excluding the ambiguous bare "first" / "second" / "third".
        if let ordinal = standaloneOrdinalValues[normalizedWords[index]] {
            index += 1
            return makeResult(ordinal, ordinal: true, isNegative: isNegative, consumedWords: index)
        }

        return nil
    }

    // Reads a leading run of bare single-digit words as one joined sequence,
    // e.g. ["one","nine","eight","four"] -> "1984". An "oh"/"o" inside the run
    // counts as 0. The run must start and end on a real digit, and reach
    // `minDigitSequenceLength` positions, or this returns nil and the caller
    // falls back to the cardinal reading.
    private static func parseDigitSequence(_ words: [String]) -> NumberWordNormalizer.ParsedWords? {
        // Must start on a real digit so a leading "oh" is never swallowed as 0.
        guard let first = words.first, unitValues[first] != nil else { return nil }

        var index = 0
        var lastRealDigitIndex = -1
        while index < words.count {
            let word = words[index]
            if unitValues[word] != nil {
                lastRealDigitIndex = index
            } else if !sequenceZeroWords.contains(word) {
                break
            }
            index += 1
        }

        // End on a real digit: a trailing "oh"/"o" is not consumed.
        let positions = lastRealDigitIndex + 1
        guard positions >= minDigitSequenceLength else { return nil }

        var sequence = ""
        for position in 0..<positions {
            // Within the run, anything that is not a unit digit is a flanked
            // "oh"/"o", which reads as 0.
            sequence += "\(unitValues[words[position]] ?? 0)"
        }

        return NumberWordNormalizer.ParsedWords(value: sequence, consumedWords: positions, kind: .digitSequence)
    }

    private static func makeResult(_ value: Int, ordinal: Bool, isNegative: Bool, consumedWords: Int) -> NumberWordNormalizer.ParsedWords {
        var replacement = "\(value)"
        if ordinal {
            replacement += ordinalSuffix(value)
        }
        if isNegative {
            replacement = "-" + replacement
        }
        return NumberWordNormalizer.ParsedWords(value: replacement, consumedWords: consumedWords, isOrdinal: ordinal)
    }

    /// The ordinal that completes a cardinal: "twenty" + "eighth" -> 28th, "one hundred" + "twentieth" -> 120th.
    /// Ten takes no unit, so "ten second" is not an ordinal.
    private static func ordinalTail(_ word: String, after value: Int) -> Int? {
        guard value > 0, value % 10 == 0, value % 100 != 10 else { return nil }
        if let unit = ordinalUnitValues[word] { return unit }
        guard value % 100 == 0, let ordinal = standaloneOrdinalValues[word], ordinal < 100 else { return nil }
        return ordinal
    }

    private static func ordinalSuffix(_ value: Int) -> String {
        let magnitude = abs(value)
        if (11...13).contains(magnitude % 100) { return "th" }
        switch magnitude % 10 {
        case 1: return "st"
        case 2: return "nd"
        case 3: return "rd"
        default: return "th"
        }
    }

    private static func parseInteger(
        _ words: [String],
        startingAt startIndex: Int,
        joinsAnd: Bool
    ) -> (value: Int, nextIndex: Int)? {
        guard let first = parseGroup(words, startingAt: startIndex, joinsAnd: joinsAnd) else { return nil }
        var total = 0
        var current = first.value
        var index = first.nextIndex
        var lastScale: Int?
        var largestScale = 0
        var afterLargestScale = (value: 0, nextIndex: 0)

        while index < words.count, let scale = scaleValues[words[index]] {
            if let lastScale, scale > lastScale {
                // In "five thousand million six thousand million" a second number starts behind the first "million".
                guard scale > largestScale else { return afterLargestScale }
                // "two thousand million": the larger scale counts everything before it.
                total = (total + current) * scale
            } else {
                total += current * scale
            }
            lastScale = scale
            current = 0
            index += 1
            if scale > largestScale {
                largestScale = scale
                afterLargestScale = (total, index)
            }

            let groupIndex = joinsAnd ? indexAfterAnd(words, at: index) : index
            if let group = parseGroup(words, startingAt: groupIndex, joinsAnd: joinsAnd) {
                // In "two thousand three thousand" a second number starts here.
                if group.nextIndex < words.count, scaleValues[words[group.nextIndex]] == scale { break }
                current = group.value
                index = group.nextIndex
            } else {
                index = groupIndex
            }
        }

        return (total + current, index)
    }

    private static func parseGroup(
        _ words: [String],
        startingAt startIndex: Int,
        joinsAnd: Bool
    ) -> (value: Int, nextIndex: Int)? {
        guard startIndex < words.count else { return nil }
        var index = startIndex
        var value = 0
        var consumed = false

        if isHundredCount(words, at: index), let base = smallNumberValue(words[index]) {
            value = base * 100
            index += 2
            consumed = true
            if joinsAnd, !isHundredCount(words, at: index + 1) { index = indexAfterAnd(words, at: index) }
            // In "two hundred three hundred" a second number starts here.
            if isHundredCount(words, at: index) { return (value, index) }
        }

        if index < words.count, let tens = tensValues[words[index]] {
            value += tens
            index += 1
            consumed = true

            if index < words.count, let unit = unitValues[words[index]], unit > 0 {
                value += unit
                index += 1
            }
        } else if index < words.count, let small = smallNumberValue(words[index]) {
            value += small
            index += 1
            consumed = true
        }

        return consumed ? (value, index) : nil
    }

    /// Steps over an "and" only when it leads to the rest of the same number, so that
    /// "one hundred and counting" keeps its "and".
    private static func indexAfterAnd(_ words: [String], at index: Int) -> Int {
        let next = index + 1
        guard next < words.count, words[index] == "and" else { return index }
        let word = words[next]
        let continuesNumber = smallNumberValue(word) != nil || tensValues[word] != nil
            || ordinalUnitValues[word] != nil || standaloneOrdinalValues[word].map { $0 < 100 } == true
        return continuesNumber ? next : index
    }

    private static func isHundredCount(_ words: [String], at index: Int) -> Bool {
        index + 1 < words.count && words[index + 1] == "hundred" && smallNumberValue(words[index]) != nil
    }

    private static func parseDecimalDigits(_ words: [String], startingAt startIndex: Int) -> (digits: String, nextIndex: Int) {
        var digits = ""
        var index = startIndex

        while index < words.count, let digit = unitValues[words[index]], digit >= 0, digit <= 9 {
            digits += "\(digit)"
            index += 1
        }

        return (digits, index)
    }

    private static func smallNumberValue(_ word: String) -> Int? {
        unitValues[word] ?? teenValues[word]
    }

    private static let wordLocale = Locale(identifier: "en_US")

    static func normalizeWord(_ word: String) -> String {
        // ASCII has no diacritics, so folding it only lowercases.
        if word.utf8.allSatisfy({ $0 < 0x80 }) {
            return word.lowercased()
        }
        return word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: wordLocale)
            .lowercased()
    }
}
