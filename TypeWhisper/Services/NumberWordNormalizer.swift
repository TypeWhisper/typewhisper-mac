import Foundation

enum NumberWordNormalizer {
    private static let supportedLanguageCodes: Set<String> = ["en", "de", "fr", "es", "nl", "pl", "zh", "ja"]

    private static let hanLexicalNumberWords: Set<String> = [
        "萬能", "万能", "萬一", "万一", "萬分", "万分",
        "百般", "百姓",
    ]
    private static let hanApproximationPrefixes: Set<Character> = [
        "幾", "几", "數", "数", "上", "成",
    ]
    private static let hanLargeUnitCharacters: Set<Character> = ["万", "萬", "亿", "億"]
    private static let hanUnitCharacters = hanLargeUnitCharacters.union(["十", "百", "千"])
    private static let hanFractionalDigitCharacters: Set<Character> = [
        "零", "〇", "一", "二", "两", "兩", "三", "四", "五", "六", "七", "八", "九",
    ]
    private static let cjkNumberCharacters = Set("零〇一二两兩三四五六七八九十百千万萬亿億点點負负".map { $0 })

    static func supports(language: String?) -> Bool {
        guard let languageCode = PunctuationLanguageNormalizer.normalize(language) else { return false }
        return supportedLanguageCodes.contains(languageCode)
    }

    static func ordinaryWords(forLanguage language: String?) -> Set<String> {
        guard let languageCode = PunctuationLanguageNormalizer.normalize(language) else { return [] }
        return NumberWordContext.ordinaryWordsByLanguage[languageCode] ?? []
    }

    /// - Parameter preservedStandaloneWords: Lowercased words that stay unchanged when they
    ///   form a number on their own. Longer expressions that contain them still convert.
    static func normalize(
        text: String,
        language: String?,
        minimumValue: Int = 0,
        preservedStandaloneWords: Set<String> = []
    ) -> String {
        guard let languageCode = PunctuationLanguageNormalizer.normalize(language),
              supportedLanguageCodes.contains(languageCode),
              !text.isEmpty else {
            return text
        }

        let tokens = tokenize(text)
        guard tokens.contains(where: \.isWord) else { return text }

        let wordParser = latinWordParser(for: languageCode)
        var state = LatinState(normalizedWords: [String?](repeating: nil, count: tokens.count))
        var result = ""
        var index = 0
        while index < tokens.count {
            if let decimal = parseDigitDecimal(startingAt: index, in: tokens, languageCode: languageCode) {
                result.append(decimal.replacement)
                index = decimal.endIndex
            } else if tokens[index].isWord, let wordParser {
                index = appendLatinWord(
                    startingAt: index,
                    in: tokens,
                    languageCode: languageCode,
                    wordParser: wordParser,
                    minimumValue: minimumValue,
                    preservedStandaloneWords: preservedStandaloneWords,
                    state: &state,
                    to: &result
                )
            } else if tokens[index].isWord,
               let parsed = parseHanNumber(startingAt: index, in: tokens, languageCode: languageCode) {
                let isPreservedWord = parsed.endIndex == index + 1
                    && preservedStandaloneWords.contains(tokens[index].text.lowercased())
                if !isPreservedWord,
                   !isSpacedFromDigits(index..<parsed.endIndex, in: tokens),
                   parsed.words.shouldNormalize(minimumValue: minimumValue) {
                    result.append(parsed.words.value)
                } else {
                    // Consume the entire expression even when keeping its original spelling.
                    result.append(contentsOf: tokens[index..<parsed.endIndex].map(\.text).joined())
                }
                index = parsed.endIndex
            } else {
                result.append(tokens[index].text)
                index += 1
            }
        }

        return result
    }

    struct ParsedWords {
        enum Kind {
            case number
            case decimal
            case digitSequence
        }

        let value: String
        let consumedWords: Int
        let kind: Kind
        let isOrdinal: Bool

        init(value: String, consumedWords: Int, kind: Kind = .number, isOrdinal: Bool = false) {
            self.value = value
            self.consumedWords = consumedWords
            self.kind = kind
            self.isOrdinal = isOrdinal
        }

        /// The number without its sign, or nil for decimals and digit sequences.
        var magnitude: Int? {
            guard kind == .number else { return nil }
            // Parsers emit ASCII digits, optionally signed and with an ordinal suffix.
            return Int(value.drop(while: { $0 == "-" }).prefix(while: { $0.isASCII && $0.isNumber }))
        }

        func shouldNormalize(minimumValue: Int) -> Bool {
            guard minimumValue > 0, kind == .number else { return true }
            // Parsers emit ASCII digits, optionally signed and with an ordinal suffix.
            guard let magnitude else { return false }
            return magnitude >= minimumValue
        }
    }

    private enum TokenKind {
        case word
        case digit
        case cjkNumber
        case other

        var isWord: Bool {
            switch self {
            case .word, .cjkNumber:
                return true
            case .digit, .other:
                return false
            }
        }

        var isDigit: Bool {
            switch self {
            case .digit:
                return true
            case .word, .cjkNumber, .other:
                return false
            }
        }
    }

    private struct Token {
        let text: String
        let kind: TokenKind

        var isWord: Bool { kind.isWord }
        var isDigit: Bool { kind.isDigit }
    }

    private struct ParsedNumber {
        let words: ParsedWords
        let endIndex: Int

        var replacement: String { words.value }
    }

    private struct WordCandidate {
        let tokenIndex: Int
        let text: String
    }

    private static func parseDigitDecimal(startingAt index: Int, in tokens: [Token], languageCode: String) -> ParsedNumber? {
        guard languageCode == "fr",
              index + 4 < tokens.count,
              tokens[index].isDigit,
              isWordConnector(tokens[index + 1].text),
              tokens[index + 2].isWord,
              let decimalSeparator = FrenchNumberWordParser.decimalSeparator(
                  for: FrenchNumberWordParser.normalizeWord(tokens[index + 2].text)
              ),
              isWordConnector(tokens[index + 3].text),
              tokens[index + 4].isDigit else {
            return nil
        }

        return ParsedNumber(
            words: ParsedWords(
                value: tokens[index].text + decimalSeparator + tokens[index + 4].text,
                consumedWords: 1,
                kind: .decimal
            ),
            endIndex: index + 5
        )
    }

    /// A Latin-script parser and the word normalization it expects.
    private struct LatinWordParser {
        let normalizeWord: (String) -> String
        let parse: ([String]) -> ParsedWords?

        /// The value of a single word, such as 2 for "two" and for "2".
        func value(of word: String) -> Int? { Int(word) ?? parse([word])?.magnitude }
    }

    private static func latinWordParser(for languageCode: String) -> LatinWordParser? {
        switch languageCode {
        case "en":
            LatinWordParser(
                normalizeWord: EnglishNumberWordParser.normalizeWord,
                parse: { EnglishNumberWordParser.parse(normalizedWords: $0) }
            )
        case "de":
            LatinWordParser(
                normalizeWord: GermanNumberWordParser.normalizeWord,
                parse: GermanNumberWordParser.parse(normalizedWords:)
            )
        case "fr":
            LatinWordParser(
                normalizeWord: FrenchNumberWordParser.normalizeWord,
                parse: FrenchNumberWordParser.parse(normalizedWords:)
            )
        case "es":
            LatinWordParser(
                normalizeWord: SpanishNumberWordParser.normalizeWord,
                parse: SpanishNumberWordParser.parse(normalizedWords:)
            )
        case "nl":
            LatinWordParser(
                normalizeWord: DutchNumberWordParser.normalizeWord,
                parse: DutchNumberWordParser.parse(normalizedWords:)
            )
        case "pl":
            LatinWordParser(
                normalizeWord: PolishNumberWordParser.normalizeWord,
                parse: PolishNumberWordParser.parse(normalizedWords:)
            )
        default:
            nil
        }
    }

    // MARK: - Latin-script numbers

    /// One number in a run of numbers that stand side by side, such as "twenty twenty six".
    private struct RunNumber {
        let words: ParsedWords
        let startIndex: Int
        let endIndex: Int
        /// The normalized word when the number is a single word.
        let singleWord: String?
        let lastWord: String
        /// "un" in the middle of a run: an article unless the whole run is spoken digit by digit.
        let isArticle: Bool

        var isSingleDigit: Bool {
            singleWord != nil && !words.isOrdinal && words.magnitude.map { $0 < 10 } == true
        }

        var isOne: Bool { isSingleDigit && words.magnitude == 1 }
    }

    /// How many words the number at the end of "between … and …" may have.
    private static let maximumRangeEndWords = 16

    /// What one pass over a text remembers.
    private struct LatinState {
        /// A number candidate runs from a word to the next punctuation, so every word takes part in many
        /// candidates. Each word is normalized only once.
        var normalizedWords: [String?]
        /// The token behind the last number and behind the last clock time.
        var numberEnd: Int?
        var clockTimeEnd: Int?
    }

    /// Appends the word at `index`, or the whole run of numbers that starts there, and returns the next index.
    private static func appendLatinWord(
        startingAt index: Int,
        in tokens: [Token],
        languageCode: String,
        wordParser: LatinWordParser,
        minimumValue: Int,
        preservedStandaloneWords: Set<String>,
        state: inout LatinState,
        to result: inout String
    ) -> Int {
        if languageCode == "de", let time = germanClockTime(
            startingAt: index,
            in: tokens,
            wordParser: wordParser,
            minimumValue: minimumValue,
            normalizedWords: &state.normalizedWords
        ) {
            result.append(time.text)
            state.numberEnd = time.endIndex
            return time.endIndex
        }

        if languageCode == "en", let spoken = spokenZeroPair(
            startingAt: index,
            in: tokens,
            wordParser: wordParser,
            minimumValue: minimumValue,
            preservedStandaloneWords: preservedStandaloneWords,
            state: &state
        ) {
            result.append(spoken.text)
            state.numberEnd = spoken.endIndex
            if spoken.isClockTime { state.clockTimeEnd = spoken.endIndex }
            return spoken.endIndex
        }

        var run: [RunNumber] = []
        var current = index
        while let number = runNumber(
            startingAt: current,
            in: tokens,
            languageCode: languageCode,
            wordParser: wordParser,
            preservedStandaloneWords: preservedStandaloneWords,
            normalizedWords: &state.normalizedWords
        ) {
            run.append(number)
            // An ordinal ends a run, and so does a line break: a list has one number per line.
            guard !number.words.isOrdinal,
                  number.endIndex + 1 < tokens.count,
                  tokens[number.endIndex + 1].isWord,
                  isWordConnector(tokens[number.endIndex].text),
                  !tokens[number.endIndex].text.contains(where: \.isNewline) else { break }
            current = number.endIndex + 1
        }

        let isSpelledDigits = run.count >= 3 && run.allSatisfy(\.isSingleDigit)
        if !isSpelledDigits, let article = run.firstIndex(where: \.isArticle) {
            run.removeSubrange(article...)
        }
        guard let first = run.first else {
            result.append(tokens[index].text)
            return index + 1
        }

        func surroundings(of range: Range<Int>) -> NumberWordSurroundings {
            self.surroundings(of: range, in: tokens, wordParser: wordParser, state: &state)
        }

        // "no one two days ago": the pronoun is not part of the run, unlike in "the one thirty pm train".
        if run.count > 1, first.isOne,
           !NumberWordContext.isBeforeHalfOfDay(surroundings(of: first.startIndex..<run[run.count - 1].endIndex)),
           NumberWordContext.isPronounOne(
               after: surroundings(of: first.startIndex..<first.endIndex).previous,
               language: languageCode
           ) {
            run.removeSubrange(1...)
        }
        // A decimal stands on its own: "two one point five liter bottles".
        if run.count > 1, let decimal = run.firstIndex(where: { $0.words.kind == .decimal }) {
            run.removeSubrange(max(decimal, 1)...)
        }

        let endIndex = run[run.count - 1].endIndex
        let around = surroundings(of: first.startIndex..<endIndex)
        if isBesideDigits(
            run,
            around,
            in: tokens,
            wordParser: wordParser,
            normalizedWords: &state.normalizedWords
        ) {
            result.append(contentsOf: tokens[first.startIndex..<endIndex].map(\.text).joined())
            state.numberEnd = endIndex
            return endIndex
        }

        if let pair = clockTimeOrYear(
            run,
            around,
            in: tokens,
            languageCode: languageCode,
            wordParser: wordParser,
            minimumValue: minimumValue,
            normalizedWords: &state.normalizedWords
        ) {
            result.append(pair.text)
            state.numberEnd = endIndex
            if pair.isClockTime { state.clockTimeEnd = endIndex }
            return endIndex
        }

        let convertsAll: Bool
        if run.count == 1 {
            convertsAll = first.words.shouldNormalize(minimumValue: minimumValue)
                && !keepsWords(first, around, languageCode: languageCode, wordParser: wordParser)
        } else {
            // Numbers side by side are written in one way, never as "two 30".
            convertsAll = run.contains { $0.words.shouldNormalize(minimumValue: minimumValue) }
                && isReadableRun(run, in: tokens, languageCode: languageCode)
        }

        if convertsAll {
            for number in run {
                if number.startIndex > first.startIndex { result.append(tokens[number.startIndex - 1].text) }
                result.append(number.words.value)
            }
        } else {
            result.append(contentsOf: tokens[first.startIndex..<endIndex].map(\.text).joined())
        }
        state.numberEnd = endIndex
        return endIndex
    }

    /// Whether numbers side by side still make sense as separate digits. Two of them are ambiguous: "nineteen eighty
    /// four" may be a year, "two ten minute calls" are two calls. Longer runs are codes and phone numbers.
    private static func isReadableRun(
        _ run: [RunNumber],
        in tokens: [Token],
        languageCode: String
    ) -> Bool {
        if run.count > 2 || run.contains(where: { $0.words.kind == .digitSequence }) { return true }
        if run.allSatisfy(\.isSingleDigit) { return !run.contains(where: \.isOne) }
        guard !run[1].words.isOrdinal, let first = run[0].words.magnitude, let second = run[1].words.magnitude else {
            return false
        }
        // "zehn-zwanzig Euro" is a range. In English a hyphen also joins years and times, as "nineteen-eighty".
        return ["-", "\u{2011}"].contains(tokens[run[1].startIndex - 1].text)
            && first < second
            && (languageCode != "en" || first >= 100)
    }

    /// Whether only a space separates a Han number from digits, as in "17 百万". Without it, "17百万" is one number.
    private static func isSpacedFromDigits(_ range: Range<Int>, in tokens: [Token]) -> Bool {
        func isSpace(_ text: String) -> Bool {
            text.allSatisfy { $0.isWhitespace && !$0.isNewline }
        }
        let start = range.lowerBound, end = range.upperBound
        return start > 1 && tokens[start - 2].isDigit && isSpace(tokens[start - 1].text)
            || end + 1 < tokens.count && tokens[end + 1].isDigit && isSpace(tokens[end].text)
    }

    /// Whether the run belongs to digits beside it, as in "17 tausend", "3 hundred fifty" and "two 10 minute calls".
    /// Then it stays spelled out, because "17 1000" is two numbers.
    private static func isBesideDigits(
        _ run: [RunNumber],
        _ around: NumberWordSurroundings,
        in tokens: [Token],
        wordParser: LatinWordParser,
        normalizedWords: inout [String?]
    ) -> Bool {
        let start = run[0].startIndex
        let firstWord = normalizedWord(at: start, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords)
        let isScale = NumberWordContext.isScale(firstWord, value: wordParser.value(of: firstWord))
        func isGap(_ index: Int, hyphens: Bool) -> Bool {
            guard tokens.indices.contains(index) else { return false }
            let text = tokens[index].text
            // "10-zwanzig Euro" is a range, "17-tausend" is not.
            return isWordConnector(text) && !text.contains(where: \.isNewline)
                && (hyphens || !text.contains(where: { $0 == "-" || $0 == "\u{2011}" }))
        }

        // "555 one two three four" is a phone number.
        let isCode = run.count > 2 || run.contains { $0.words.kind == .digitSequence }
        if isScale, start > 0 {
            // "17Tausend", "die 17. Million" and "17.Million"
            if tokens[start - 1].isDigit { return true }
            let separator = tokens[start - 1].text
            if start > 1, tokens[start - 2].isDigit, separator.hasPrefix("."),
               separator == "." || isWordConnector(String(separator.dropFirst())),
               !separator.contains(where: \.isNewline) {
                return true
            }
        } else if isCode {
            return false
        }

        var current = start
        // "3-hundred fifty" belongs to the digits like "3-hundred".
        var hyphens = isScale
        while current > 1 {
            if tokens[current - 2].isDigit {
                if isGap(current - 1, hyphens: hyphens) { return true }
                break
            }
            guard tokens[current - 2].isWord else { break }
            let word = normalizedWord(
                at: current - 2, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords
            )
            hyphens = hyphens || NumberWordContext.isScale(word, value: nil)
            guard NumberWordContext.continuesDigits(word), isGap(current - 1, hyphens: hyphens) else { break }
            current -= 2
        }
        let end = run[run.count - 1].endIndex
        // "December twenty 2026" and "the fifth 10 minute call"
        return !isCode && around.month == nil && !run[run.count - 1].words.isOrdinal
            && isGap(end, hyphens: isScale) && tokens.indices.contains(end + 1) && tokens[end + 1].isDigit
    }

    // MARK: - Clock times and years

    /// "at one thirty" as 1:30 and "in nineteen eighty four" as 1984, where the sentence makes that clear.
    private static func clockTimeOrYear(
        _ run: [RunNumber],
        _ around: NumberWordSurroundings,
        in tokens: [Token],
        languageCode: String,
        wordParser: LatinWordParser,
        minimumValue: Int,
        normalizedWords: inout [String?]
    ) -> (text: String, isClockTime: Bool)? {
        guard languageCode == "en", run.count == 2, !run[1].words.isOrdinal,
              let first = run[0].words.magnitude, let second = run[1].words.magnitude,
              !run.contains(where: { $0.words.value.hasPrefix("-") }) else { return nil }

        if NumberWordContext.isYear(
            century: first, year: second, hasSpokenZero: false, around, valueOf: wordParser.value(of:)
        ) {
            return ("\(first)\(second)", false)
        }
        guard second >= minimumValue,
              NumberWordContext.isHourAndMinute(
                  first, second, hasSpokenZero: false, around, valueOf: wordParser.value(of:)
              ),
              isClockTime(
                  endingAt: run[1].endIndex,
                  around,
                  in: tokens,
                  languageCode: languageCode,
                  wordParser: wordParser,
                  normalizedWords: &normalizedWords
              ) else { return nil }
        return ("\(first):\(second)", true)
    }

    private static func isClockTime(
        endingAt endIndex: Int,
        _ around: NumberWordSurroundings,
        in tokens: [Token],
        languageCode: String,
        wordParser: LatinWordParser,
        normalizedWords: inout [String?]
    ) -> Bool {
        if NumberWordContext.isClockTime(around) { return true }
        // "from one thirty to three", but not "from one thirty to three hundred"
        return NumberWordContext.startsClockRange(around) && endsClockRange(
            startingAt: endIndex + 3,
            in: tokens,
            languageCode: languageCode,
            wordParser: wordParser,
            normalizedWords: &normalizedWords
        )
    }

    /// "at eleven oh five" as 11:05 and "in nineteen oh five" as 1905. Elsewhere, as in "room eleven oh five", all
    /// words stay, because "11 oh 5" is never right.
    private static func spokenZeroPair(
        startingAt index: Int,
        in tokens: [Token],
        wordParser: LatinWordParser,
        minimumValue: Int,
        preservedStandaloneWords: Set<String>,
        state: inout LatinState
    ) -> (text: String, endIndex: Int, isClockTime: Bool)? {
        // Most words are no number, and most numbers have no "oh" behind them.
        guard index + 4 < tokens.count, wordParser.value(of: normalizedWord(
                  at: index, in: tokens, wordParser: wordParser, normalizedWords: &state.normalizedWords
              )) != nil,
              let digit = digitAfterSpokenZero(
                  behind: index + 1, in: tokens, wordParser: wordParser, normalizedWords: &state.normalizedWords
              ),
              let number = runNumber(
                  startingAt: index,
                  in: tokens,
                  languageCode: "en",
                  wordParser: wordParser,
                  preservedStandaloneWords: preservedStandaloneWords,
                  normalizedWords: &state.normalizedWords
              ),
              number.endIndex == index + 1, !number.words.isOrdinal, let first = number.words.magnitude else { return nil }

        let around = surroundings(of: index..<digit.endIndex, in: tokens, wordParser: wordParser, state: &state)
        if NumberWordContext.isYear(
            century: first, year: digit.value, hasSpokenZero: true, around, valueOf: wordParser.value(of:)
        ) {
            return ("\(first)0\(digit.value)", digit.endIndex, false)
        }
        // The smallest such time is 1:01, so only "100 and above" keeps it in words.
        if minimumValue < 60,
           NumberWordContext.isHourAndMinute(
               first, digit.value, hasSpokenZero: true, around, valueOf: wordParser.value(of:)
           ),
           isClockTime(
               endingAt: digit.endIndex,
               around,
               in: tokens,
               languageCode: "en",
               wordParser: wordParser,
               normalizedWords: &state.normalizedWords
           ) {
            return ("\(first):0\(digit.value)", digit.endIndex, true)
        }
        // "twelve oh five six" is a code.
        guard around.next.flatMap(wordParser.value(of:)) == nil else { return nil }
        return (tokens[index..<digit.endIndex].map(\.text).joined(), digit.endIndex, false)
    }

    /// The digit of "oh five" when "oh" stands behind the separator at `index`.
    private static func digitAfterSpokenZero(
        behind index: Int,
        in tokens: [Token],
        wordParser: LatinWordParser,
        normalizedWords: inout [String?]
    ) -> (value: Int, endIndex: Int)? {
        guard index + 3 < tokens.count, tokens[index + 1].isWord, tokens[index + 3].isWord,
              isWordConnector(tokens[index].text), isWordConnector(tokens[index + 2].text),
              !tokens[index].text.contains(where: \.isNewline),
              !tokens[index + 2].text.contains(where: \.isNewline),
              NumberWordContext.isSpokenZero(normalizedWord(
                  at: index + 1, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords
              )),
              let digit = wordParser.value(of: normalizedWord(
                  at: index + 3, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords
              )), (1...9).contains(digit) else { return nil }
        return (digit, index + 4)
    }

    /// Whether an hour, or an hour and minutes, starts at `index` and nothing is counted with it.
    private static func endsClockRange(
        startingAt index: Int,
        in tokens: [Token],
        languageCode: String,
        wordParser: LatinWordParser,
        normalizedWords: inout [String?]
    ) -> Bool {
        func number(at index: Int) -> RunNumber? {
            guard tokens.indices.contains(index), tokens[index].isWord else { return nil }
            return runNumber(
                startingAt: index,
                in: tokens,
                languageCode: languageCode,
                wordParser: wordParser,
                preservedStandaloneWords: [],
                normalizedWords: &normalizedWords
            )
        }
        guard let hour = number(at: index), let value = hour.words.magnitude, (1...12).contains(value),
              !hour.words.isOrdinal else { return false }
        var end = hour.endIndex
        if let digit = digitAfterSpokenZero(
            behind: end, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords
        ) {
            end = digit.endIndex
        } else if tokens.indices.contains(end), isWordConnector(tokens[end].text), let minute = number(at: end + 1) {
            guard let value = minute.words.magnitude, (10...59).contains(value), !minute.words.isOrdinal else {
                return false
            }
            end = minute.endIndex
        }
        var state = LatinState(normalizedWords: normalizedWords)
        let around = surroundings(of: index..<end, in: tokens, wordParser: wordParser, state: &state)
        return NumberWordContext.standsAlone(around)
    }

    /// "acht Uhr dreißig" as "8:30 Uhr".
    private static func germanClockTime(
        startingAt index: Int,
        in tokens: [Token],
        wordParser: LatinWordParser,
        minimumValue: Int,
        normalizedWords: inout [String?]
    ) -> (text: String, endIndex: Int)? {
        guard index + 4 < tokens.count, tokens[index + 2].isWord, tokens[index + 4].isWord,
              isWordConnector(tokens[index + 1].text), isWordConnector(tokens[index + 3].text),
              !tokens[index + 1].text.contains(where: \.isNewline),
              !tokens[index + 3].text.contains(where: \.isNewline) else { return nil }
        func word(at index: Int) -> String {
            normalizedWord(at: index, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords)
        }
        guard word(at: index + 2) == "uhr" else { return nil }
        let hour = word(at: index) == "ein" ? 1 : wordParser.value(of: word(at: index))
        var minute = wordParser.value(of: word(at: index + 4))
        var end = index + 5
        // "acht Uhr fünf und zwanzig"
        if end + 3 < tokens.count, isWordConnector(tokens[end].text), isWordConnector(tokens[end + 2].text),
           !(tokens[end].text + tokens[end + 2].text).contains(where: \.isNewline),
           tokens[end + 1].isWord, tokens[end + 3].isWord, word(at: end + 1) == "und",
           let number = wordParser.parse((0...2).map { word(at: index + 4 + 2 * $0) }), number.consumedWords == 3 {
            minute = number.magnitude
            end += 4
        }
        guard let hour, (0...23).contains(hour), let minute, (1...59).contains(minute),
              max(hour, minute) >= minimumValue else { return nil }

        // "acht Uhr dreißig Leute", "acht Uhr zwanzig hungrige Gäste"
        if end + 1 < tokens.count, isWordConnector(tokens[end].text),
           !tokens[end].text.contains(where: \.isNewline),
           tokens[end + 1].isDigit
               || tokens[end + 1].isWord && !NumberWordContext.followsGermanClockTime(
                   word(at: end + 1), written: tokens[end + 1].text
               ) {
            return nil
        }
        let digits = minute < 10 ? "0\(minute)" : "\(minute)"
        return ("\(hour):\(digits) \(tokens[index + 2].text)", end)
    }

    private static func keepsWords(
        _ number: RunNumber,
        _ around: NumberWordSurroundings,
        languageCode: String,
        wordParser: LatinWordParser
    ) -> Bool {
        if number.words.isOrdinal {
            return NumberWordContext.keepsOrdinal(
                lastWord: number.lastWord,
                isSingleWord: number.singleWord != nil,
                around
            )
        }
        if number.isOne {
            return !NumberWordContext.countsOne(around, language: languageCode, valueOf: wordParser.value(of:))
        }
        guard let value = number.words.magnitude else {
            return NumberWordContext.keepsDecimal(number.words.value, around, language: languageCode)
        }
        return NumberWordContext.keepsCardinal(
            value,
            word: number.singleWord,
            around,
            language: languageCode,
            valueOf: wordParser.value(of:)
        )
    }

    private static func runNumber(
        startingAt index: Int,
        in tokens: [Token],
        languageCode: String,
        wordParser: LatinWordParser,
        preservedStandaloneWords: Set<String>,
        normalizedWords: inout [String?]
    ) -> RunNumber? {
        let candidates = wordCandidates(startingAt: index, in: tokens)
        guard !candidates.isEmpty else { return nil }
        var words = candidates.map {
            normalizedWord(at: $0.tokenIndex, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords)
        }
        var line = wordsOnLine(words, candidates, in: tokens)
        if line.count < words.count {
            // The next line can only end a range: "between one hundred and fifty dollars\nand two hundred dollars".
            let next = line.count
            words = words[next] == "and"
                ? line + wordsOnLine(Array(words[next...]), Array(candidates[next...]), in: tokens)
                : line
        }

        /// The value of the number, in words or digits, right behind a word, and what it counts.
        func numberBehind(_ position: Int) -> (value: Int, noun: String?)? {
            let next = candidates[position].tokenIndex + 2
            guard next < tokens.count else { return nil }
            func noun(behind index: Int) -> String? {
                guard index + 2 < tokens.count, tokens[index + 2].isWord, isWordConnector(tokens[index + 1].text),
                      !tokens[index + 1].text.contains(where: \.isNewline) else { return nil }
                return normalizedWord(
                    at: index + 2, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords
                )
            }
            if tokens[next].isDigit { return Int(tokens[next].text).map { ($0, noun(behind: next)) } }
            guard let parsed = wordParser.parse(Array(words.dropFirst(position + 1).prefix(maximumRangeEndWords))),
                  let value = parsed.magnitude else { return nil }
            return (value, noun(behind: candidates[position + parsed.consumedWords].tokenIndex))
        }

        /// Whether the "and" of "between … and …" is still to come behind `number`, as in "between one hundred and
        /// fifty dollars per night and two hundred dollars". `first` is the part of `number` before its own "and".
        func endsRange(behind number: ParsedWords, startingWith first: ParsedWords) -> Bool {
            if number.consumedWords < words.count, words[number.consumedWords] == "and" { return true }
            guard let firstValue = first.magnitude, let numberValue = number.magnitude else { return false }
            // "fifty" cannot end a range that starts with "one hundred", so any number behind a later "and" does. "One
            // thousand" can, and "between one hundred and one thousand people came and two left" has no other end.
            // A smaller number ends the range if it counts the same: "between one hundred and fifty thousand dollars and
            // twenty thousand dollars".
            let canEndRange = numberBehind(first.consumedWords).map { $0.value > firstValue } == true
            let noun = number.consumedWords < words.count ? words[number.consumedWords] : nil
            return words.indices.dropFirst(number.consumedWords).contains { index in
                guard words[index] == "and", let last = numberBehind(index) else { return false }
                return !canEndRange || last.value > numberValue || noun != nil && last.noun == noun
            }
        }

        var parsed = wordParser.parse(line)
        if let number = parsed, number.isOrdinal, number.consumedWords > 1 {
            // "twenty first-class seats": "first" belongs to the word behind the hyphen.
            let lastIndex = candidates[number.consumedWords - 1].tokenIndex
            if lastIndex + 2 < tokens.count, tokens[lastIndex + 1].text == "-", tokens[lastIndex + 2].isWord,
               tokens[lastIndex - 1].text != "-" {
                line.removeSubrange((number.consumedWords - 1)...)
                parsed = wordParser.parse(line)
            }
        } else if let number = parsed, languageCode == "en", index > 1,
                  isWordConnector(tokens[index - 1].text),
                  normalizedWord(
                      at: index - 2, in: tokens, wordParser: wordParser, normalizedWords: &normalizedWords
                  ) == "between",
                  let first = EnglishNumberWordParser.parse(normalizedWords: line, joinsAnd: false),
                  first.consumedWords < number.consumedWords,
                  !endsRange(behind: number, startingWith: first) {
            // "between one hundred and one thousand": the "and" separates two numbers.
            parsed = first
        }

        if let parsed, parsed.consumedWords > 0, parsed.consumedWords <= words.count {
            let isSingleWord = parsed.consumedWords == 1
            if isSingleWord, preservedStandaloneWords.contains(tokens[index].text.lowercased()) { return nil }
            return RunNumber(
                words: parsed,
                startIndex: index,
                endIndex: candidates[parsed.consumedWords - 1].tokenIndex + 1,
                singleWord: isSingleWord ? words[0] : nil,
                lastWord: words[parsed.consumedWords - 1],
                isArticle: false
            )
        }

        let isArticle = NumberWordContext.isArticleOne(words[0], language: languageCode)
        guard isArticle || NumberWordContext.isOne(words[0], language: languageCode) else { return nil }
        return RunNumber(
            words: ParsedWords(value: "1", consumedWords: 1),
            startIndex: index,
            endIndex: index + 1,
            singleWord: words[0],
            lastWord: words[0],
            isArticle: isArticle
        )
    }

    private static func normalizedWord(
        at index: Int,
        in tokens: [Token],
        wordParser: LatinWordParser,
        normalizedWords: inout [String?]
    ) -> String {
        if let cached = normalizedWords[index] { return cached }
        let word = wordParser.normalizeWord(tokens[index].text)
        normalizedWords[index] = word
        return word
    }

    private static func surroundings(
        of range: Range<Int>,
        in tokens: [Token],
        wordParser: LatinWordParser,
        state: inout LatinState
    ) -> NumberWordSurroundings {
        func word(at index: Int) -> String? {
            guard tokens.indices.contains(index), tokens[index].isWord || tokens[index].isDigit else { return nil }
            return normalizedWord(at: index, in: tokens, wordParser: wordParser, normalizedWords: &state.normalizedWords)
        }
        func separator(at index: Int) -> String? {
            tokens.indices.contains(index) ? tokens[index].text : nil
        }
        func isComma(_ text: String?) -> Bool {
            text.map { $0.trimmingCharacters(in: .whitespaces) == "," } == true
        }

        /// The month in "June nineteen eighty four" and "June twenty-first, nineteen eighty four".
        func month(before index: Int) -> String? {
            var current = index - 2
            guard let gap = separator(at: index - 1), isWordConnector(gap) || isComma(gap) else { return nil }
            for _ in 0..<3 {
                guard let candidate = word(at: current) else { return nil }
                if NumberWordContext.isMonth(candidate, written: tokens[current].text) {
                    return isComma(gap) && current == index - 2 ? nil : candidate
                }
                guard NumberWordContext.isDayOfMonth(candidate),
                      let separator = separator(at: current - 1), isWordConnector(separator) else { return nil }
                current -= 2
            }
            return nil
        }

        var around = NumberWordSurroundings()
        let before = separator(at: range.lowerBound - 1)
        if let before, isWordConnector(before) {
            around.previous = word(at: range.lowerBound - 2)
            if around.previous != nil, let separator = separator(at: range.lowerBound - 3), isWordConnector(separator) {
                around.beforePrevious = word(at: range.lowerBound - 4)
            }
        } else if isComma(before) {
            around.previousAcrossComma = word(at: range.lowerBound - 2)
        }
        around.beforePreviousIsNumber = state.numberEnd == range.lowerBound - 3
        around.beforePreviousIsClockTime = state.clockTimeEnd == range.lowerBound - 3
        around.month = month(before: range.lowerBound)
        // "from nine to five thirty", but not "prices from two to two fifty"
        if ["to", "until", "till"].contains(around.previous), word(at: range.lowerBound - 6) == "from",
           let hour = around.beforePrevious.flatMap(wordParser.value(of:)), (1...12).contains(hour) {
            around.endsRangeFromHour = word(at: range.lowerBound - 8).map(NumberWordContext.precedesAmount) != true
        }

        let after = separator(at: range.upperBound)
        if let after, isWordConnector(after) {
            around.next = word(at: range.upperBound + 1)
            // "p.m."
            if let letter = around.next, ["a", "p"].contains(letter),
               separator(at: range.upperBound + 2) == ".", word(at: range.upperBound + 3) == "m" {
                around.next = letter + "m"
            }
            if around.next != nil, let separator = separator(at: range.upperBound + 2), isWordConnector(separator) {
                around.afterNext = word(at: range.upperBound + 3)
            }
        } else if isComma(after) {
            around.nextAcrossComma = word(at: range.upperBound + 1)
        }

        let text = tokens[range.lowerBound].text
        around.isCapitalizedInsideSentence = range.count == 1 && around.previous != nil
            && text.first?.isUppercase == true && !text.dropFirst().contains(where: \.isUppercase)
        return around
    }

    // MARK: - Han numbers

    private static func parseHanNumber(
        startingAt index: Int,
        in tokens: [Token],
        languageCode: String
    ) -> ParsedNumber? {
        let words = wordCandidates(startingAt: index, in: tokens)
        guard !words.isEmpty else { return nil }

        let wordTexts = wordsOnLine(words.map(\.text), words, in: tokens)
        if isHanLexicalNumberWord(startingAt: index, text: wordTexts[0], in: tokens) {
            return nil
        }
        if index > 1,
           tokens[index - 1].kind == .other,
           tokens[index - 1].text == ".",
           tokens[index - 2].kind == .digit,
           shouldPreserveHanRunAfterPeriod(wordTexts[0]) {
            return nil
        }

        let parsed = languageCode == "zh"
            ? ChineseNumberWordParser.parse(wordTexts)
            : JapaneseNumberWordParser.parse(wordTexts)
        guard let parsed, parsed.consumedWords > 0, parsed.consumedWords <= words.count else {
            return nil
        }

        let finalTokenIndex = words[parsed.consumedWords - 1].tokenIndex
        return ParsedNumber(words: parsed, endIndex: finalTokenIndex + 1)
    }

    private static func wordCandidates(startingAt index: Int, in tokens: [Token]) -> [WordCandidate] {
        var words: [WordCandidate] = []
        var current = index

        while current < tokens.count, tokens[current].isWord {
            words.append(WordCandidate(tokenIndex: current, text: tokens[current].text))

            let separatorIndex = current + 1
            let nextWordIndex = current + 2
            guard separatorIndex < tokens.count,
                  nextWordIndex < tokens.count,
                  tokens[nextWordIndex].isWord,
                  isWordConnector(tokens[separatorIndex].text) else {
                break
            }

            current = nextWordIndex
        }

        return words
    }

    /// The words up to the first line break. A number does not go on behind it, as in "five hundred\nfifty lines".
    private static func wordsOnLine(_ words: [String], _ candidates: [WordCandidate], in tokens: [Token]) -> [String] {
        let lineEnd = candidates.dropLast().firstIndex {
            let separator = tokens[$0.tokenIndex + 1].text
            // Nearly all are a space, and this runs for every word of the text.
            return separator != " " && separator.contains(where: \.isNewline)
        }
        return lineEnd.map { Array(words[...$0]) } ?? words
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var currentKind: TokenKind?

        for character in text {
            let kind = tokenKind(for: character)
            if currentKind == kind {
                current.append(character)
            } else {
                if !current.isEmpty, let currentKind {
                    tokens.append(Token(text: current, kind: currentKind))
                }
                current = String(character)
                currentKind = kind
            }
        }

        if !current.isEmpty, let currentKind {
            tokens.append(Token(text: current, kind: currentKind))
        }

        return mergingAdjacentNumericRuns(tokens)
    }

    private static func mergingAdjacentNumericRuns(_ tokens: [Token]) -> [Token] {
        var result: [Token] = []
        var index = 0

        while index < tokens.count {
            guard tokens[index].kind == .digit || tokens[index].kind == .cjkNumber else {
                result.append(tokens[index])
                index += 1
                continue
            }

            var endIndex = index
            var text = ""
            var containsCJKNumber = false
            var stoppedAtLexicalWord = false
            while endIndex < tokens.count,
                  (tokens[endIndex].kind == .digit || tokens[endIndex].kind == .cjkNumber) {
                if tokens[endIndex].kind == .digit,
                   !text.isEmpty,
                   let lexical = hanLexicalNumberWords.first(where: { text.hasSuffix($0) }) {
                    // A digit run must not merge into a lexical word: in
                    // 万一5个人都来了 the 万一 is "in case", not a number.
                    // Mixed numbers such as 1万5 keep merging because 万
                    // alone is never lexical. Merging resumes after the
                    // protected word so later numerals still combine.
                    if text.count > lexical.count {
                        let numberPart = String(text.dropLast(lexical.count))
                        result.append(Token(text: numberPart, kind: .cjkNumber))
                    }
                    result.append(Token(text: lexical, kind: .cjkNumber))
                    index = endIndex
                    stoppedAtLexicalWord = true
                    break
                }
                text += tokens[endIndex].text
                containsCJKNumber = containsCJKNumber || tokens[endIndex].kind == .cjkNumber
                endIndex += 1
            }

            if stoppedAtLexicalWord {
                // The loop above stopped at a protected lexical word and
                // already emitted it; continue merging at the digit run.
                continue
            }

            if containsCJKNumber {
                result.append(Token(text: text, kind: .cjkNumber))
            } else {
                result.append(contentsOf: tokens[index..<endIndex])
            }
            index = endIndex
        }

        return result
    }

    private static func isHanLexicalNumberWord(
        startingAt index: Int,
        text: String,
        in tokens: [Token]
    ) -> Bool {
        if hanLexicalNumberWords.contains(text) {
            return true
        }

        if index > 0,
           tokens[index - 1].kind == .word,
           let left = tokens[index - 1].text.last {
            // Approximations attach the prefix directly to bare units
            // (幾千, 數百, 成千上萬). Count-label suffixes such as 总数, 人数
            // and 訂單數 end in the same character, so only treat the prefix
            // as approximating when the number itself contains no digit, e.g.
            // keep 數百 intact but still normalize 总数一百 to 总数100.
            // 上 and 成 only approximate with 百, 千 and 万 (上百, 上千,
            // 上万, 成千上万); before 十 they end ordinary words such as
            // 完成十项 and 楼上十个, which still normalize.
            if hanApproximationPrefixes.contains(left),
               isBareHanUnitRun(text),
               !(text.first == "十" && (left == "上" || left == "成")) {
                return true
            }
            if hanLexicalNumberWords.contains(String(left) + text) {
                return true
            }
        }

        if index + 1 < tokens.count,
           tokens[index + 1].kind == .word,
           let right = tokens[index + 1].text.first,
           hanLexicalNumberWords.contains(text + String(right)) {
            return true
        }

        return false
    }

    private static func shouldPreserveHanRunAfterPeriod(_ text: String) -> Bool {
        guard let first = text.first else { return false }
        // Don't rewrite fractional scaling (1.5万) or create a second
        // decimal point in compact text such as 1.二點五.
        if first.isASCII && first.isNumber { return true }
        if text.contains("点") || text.contains("點") { return true }
        guard hanFractionalDigitCharacters.contains(first) else { return false }

        // Preserve possible fractional scaling (五万), but not Han
        // cardinals with internal place values (二十, 一萬二千).
        return text.drop(while: { hanFractionalDigitCharacters.contains($0) || ($0.isASCII && $0.isNumber) })
            .allSatisfy { hanLargeUnitCharacters.contains($0) }
    }

    private static func isBareHanUnitRun(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { hanUnitCharacters.contains($0) }
    }

    private static func tokenKind(for character: Character) -> TokenKind {
        // Same answer as the set lookups below, without hashing the character.
        if let ascii = character.asciiValue {
            switch ascii {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                return .digit
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"):
                return .word
            default:
                return .other
            }
        }

        if cjkNumberCharacters.contains(character) {
            return .cjkNumber
        }

        if isDigitCharacter(character) {
            return .digit
        }

        if isWordCharacter(character) {
            return .word
        }

        return .other
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) }
    }

    private static func isDigitCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
    }

    private static func isWordConnector(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { scalar in
            CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "-" || scalar == "\u{2011}"
        }
    }
}
