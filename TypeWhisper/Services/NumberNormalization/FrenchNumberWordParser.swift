import Foundation

enum FrenchNumberWordParser {
    private static let unitValues: [String: Int] = [
        "zero": 0, "un": 1, "une": 1, "deux": 2, "trois": 3, "quatre": 4,
        "cinq": 5, "six": 6, "sept": 7, "huit": 8, "neuf": 9,
    ]

    private static let teenValues: [String: Int] = [
        "dix": 10, "onze": 11, "douze": 12, "treize": 13, "quatorze": 14,
        "quinze": 15, "seize": 16,
    ]

    private static let tensValues: [String: Int] = [
        "vingt": 20, "trente": 30, "quarante": 40,
        "cinquante": 50, "soixante": 60,
    ]

    static func parse(_ words: [String]) -> NumberWordNormalizer.ParsedWords? {
        parse(normalizedWords: words.map(normalizeWord))
    }

    /// Parses words that already went through `normalizeWord`.
    static func parse(normalizedWords: [String]) -> NumberWordNormalizer.ParsedWords? {
        guard !normalizedWords.isEmpty else { return nil }
        var index = 0
        var isNegative = false

        if normalizedWords[index] == "moins" {
            isNegative = true
            index += 1
            guard index < normalizedWords.count else { return nil }
        }

        guard let integer = parseInteger(
            normalizedWords,
            startingAt: index,
            allowLeadingArticleOne: isNegative || startsWithOneDecimal(at: index, in: normalizedWords)
        ) else {
            return nil
        }
        index = integer.nextIndex
        var replacement = "\(integer.value)"
        var kind = NumberWordNormalizer.ParsedWords.Kind.number

        if index < normalizedWords.count, let decimalSeparator = decimalSeparator(for: normalizedWords[index]) {
            let decimal = parseDecimalDigits(normalizedWords, startingAt: index + 1)
            if !decimal.digits.isEmpty {
                kind = .decimal
                replacement += "\(decimalSeparator)\(decimal.digits)"
                index = decimal.nextIndex
            }
        }

        if isNegative {
            replacement = "-" + replacement
        }

        return NumberWordNormalizer.ParsedWords(value: replacement, consumedWords: index, kind: kind)
    }

    private static func parseInteger(
        _ words: [String],
        startingAt startIndex: Int,
        allowLeadingArticleOne: Bool
    ) -> (value: Int, nextIndex: Int)? {
        guard startIndex < words.count else { return nil }
        var number = NumberWordAccumulator()
        var index = startIndex

        parsing: while index < words.count {
            switch words[index] {
            case "million", "millions":
                guard number.applyScale(1_000_000) else { break parsing }
                index += 1
            case "mille":
                guard number.applyScale(1_000) else { break parsing }
                index += 1
            case "cent", "cents":
                guard number.applyHundred() else { break parsing }
                index += 1
            default:
                let allowArticleOne = (index == startIndex && allowLeadingArticleOne)
                    || number.takesUnit
                    || (index + 1 < words.count
                        && ["cent", "cents", "mille", "million", "millions"].contains(words[index + 1]))
                guard let segment = parseUnderHundred(words, startingAt: index, allowArticleOne: allowArticleOne),
                      number.add(segment.value) else { break parsing }
                index = segment.nextIndex
            }
            number.advance(to: index)
        }

        return number.result
    }

    private static func parseUnderHundred(
        _ words: [String],
        startingAt startIndex: Int,
        allowArticleOne: Bool
    ) -> (value: Int, nextIndex: Int)? {
        guard startIndex < words.count else { return nil }

        let word = words[startIndex]
        if word == "quatre",
           startIndex + 1 < words.count,
           ["vingt", "vingts"].contains(words[startIndex + 1]) {
            return appendFrenchRemainder(base: 80, words: words, startingAt: startIndex + 2)
        }

        if word == "dix",
           startIndex + 1 < words.count,
           let unit = unitValue(words[startIndex + 1], allowArticleOne: true),
           unit >= 7 {
            return (10 + unit, startIndex + 2)
        }

        if let ten = tensValues[word] {
            return appendFrenchRemainder(base: ten, words: words, startingAt: startIndex + 1)
        }

        if let teen = teenValues[word] {
            return (teen, startIndex + 1)
        }

        if let unit = unitValue(word, allowArticleOne: allowArticleOne) {
            return (unit, startIndex + 1)
        }

        return nil
    }

    private static func appendFrenchRemainder(
        base: Int,
        words: [String],
        startingAt startIndex: Int
    ) -> (value: Int, nextIndex: Int) {
        let index = startIndex

        if index < words.count, words[index] == "et" {
            let afterEt = index + 1
            if afterEt < words.count {
                if let unit = unitValue(words[afterEt], allowArticleOne: true), unit == 1 {
                    return (base + unit, afterEt + 1)
                }
                if base == 60, let teen = teenValues[words[afterEt]], teen == 11 {
                    return (base + teen, afterEt + 1)
                }
            }
            return (base, startIndex)
        }

        // "soixante-dix-sept" and "quatre-vingt-dix-sept" count on from ten.
        if base == 60 || base == 80, index < words.count {
            if words[index] == "dix",
               index + 1 < words.count,
               let unit = unitValue(words[index + 1], allowArticleOne: true),
               unit >= 7 {
                return (base + 10 + unit, index + 2)
            }

            if let teen = teenValues[words[index]] {
                return (base + teen, index + 1)
            }
        }

        if index < words.count,
           let unit = unitValue(words[index], allowArticleOne: true),
           unit > 0 {
            return (base + unit, index + 1)
        }

        return (base, startIndex)
    }

    private static func parseDecimalDigits(_ words: [String], startingAt startIndex: Int) -> (digits: String, nextIndex: Int) {
        var digits = ""
        var index = startIndex

        while index < words.count, let digit = unitValue(words[index], allowArticleOne: true) {
            digits += "\(digit)"
            index += 1
        }

        return (digits, index)
    }

    static func decimalSeparator(for word: String) -> String? {
        switch word {
        case "virgule":
            return ","
        case "point":
            return "."
        default:
            return nil
        }
    }

    private static func unitValue(_ word: String, allowArticleOne: Bool) -> Int? {
        guard let value = unitValues[word] else { return nil }
        if value == 1, !allowArticleOne {
            return nil
        }
        return value
    }

    /// "un virgule cinq" is a number, "un point final" is not.
    private static func startsWithOneDecimal(at index: Int, in words: [String]) -> Bool {
        index + 2 < words.count
            && words[index] == "un"
            && decimalSeparator(for: words[index + 1]) != nil
            && unitValue(words[index + 2], allowArticleOne: true) != nil
    }

    private static let wordLocale = Locale(identifier: "fr_FR")

    static func normalizeWord(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: wordLocale)
            .lowercased()
    }
}
