import Foundation

/// Compares a language model's answer with the dictation before the app inserts it. Small local
/// models sometimes change a number or an address, repeat themselves, or return a sentence from
/// the examples in their instructions instead of the dictation. The app then inserts the text
/// without the model's changes.
///
/// It finds invented, repeated and copied text. It cannot tell that `accept` became `except` or
/// that a `not` is missing.
///
/// Limits and patterns are in `Resources/TextRules/answer-check.json`, with cases in
/// `Fixtures/TextRules/answer-check-cases.json`.
struct CleanupAnswerCheck {
    /// Why an answer is not used. Safe to log, because it holds none of the text.
    enum Finding: String, Codable, CaseIterable, Sendable {
        /// The same few characters over and over.
        case loop
        /// Far longer than the dictation.
        case length
        /// Most of the dictation is missing.
        case shortened
        /// A number was replaced by another one.
        case number
        /// A web or email address that nobody dictated.
        case address
        /// A dictionary term from the dictation has another spelling.
        case term
        /// A sentence occurs more often than in the dictation.
        case `repeat`
        /// A longer passage has nothing to do with the words it replaces.
        case foreign
        /// Words from the instructions or their examples that nobody dictated.
        case copied
        /// A dictionary term that nobody dictated.
        case addedTerm
    }

    /// How much the model was allowed to change. A summary or a translation has little in common
    /// with the dictation.
    enum Task: String, CaseIterable, Sendable {
        case cleanUp
        case rewrite
        case translate
    }

    private let rules: Rules
    private let checks: [Task: [Finding]]
    private let word: NSRegularExpression
    private let address: NSRegularExpression
    private let listMarker: NSRegularExpression
    private let clock: NSRegularExpression
    private let englishThousands: NSRegularExpression
    private let otherThousands: NSRegularExpression
    private let digitGap: NSRegularExpression
    private let digits: NSRegularExpression
    private let spokenSymbols: Set<String>

    init(bundle: Bundle = .main) throws {
        try self.init(rules: TextRulesFile.answerCheck.load(bundle: bundle))
    }

    init(rules: Rules) throws {
        self.rules = rules
        checks = [.cleanUp: rules.checks.cleanUp, .rewrite: rules.checks.rewrite, .translate: rules.checks.translate]
        word = try NSRegularExpression(pattern: rules.word)
        address = try NSRegularExpression(pattern: rules.address.pattern)
        listMarker = try NSRegularExpression(pattern: rules.number.listMarker)
        clock = try NSRegularExpression(pattern: rules.number.clock)
        englishThousands = try NSRegularExpression(pattern: rules.number.thousands.en)
        otherThousands = try NSRegularExpression(pattern: rules.number.thousands.other)
        digitGap = try NSRegularExpression(pattern: rules.number.digitGap)
        digits = try NSRegularExpression(pattern: "[0-9]+")
        spokenSymbols = Set(rules.address.spokenSymbols)
    }

    /// What is wrong with `answer`, or an empty array if the app may insert it.
    ///
    /// - Parameters:
    ///   - terms: The dictionary terms the model was given.
    ///   - references: Texts the model saw besides the dictation, such as examples.
    ///   - language: The dictation's language code. It decides whether `1.250` is one number.
    func findings(
        answer: String,
        dictation: String,
        task: Task = .cleanUp,
        terms: [String] = [],
        references: [String] = [],
        language: String? = nil
    ) -> [Finding] {
        let answer = answer.precomposedStringWithCanonicalMapping
        let dictation = dictation.precomposedStringWithCanonicalMapping
        let terms = terms.map(\.precomposedStringWithCanonicalMapping)
        let answerWords = words(in: answer)
        let dictatedWords = words(in: dictation)
        return (checks[task] ?? []).filter { finding in
            switch finding {
            case .loop:
                hasLoop(answer) && !hasLoop(dictation)
            case .length:
                Double(answer.utf16.count)
                    > rules.length.factor * Double(dictation.utf16.count) + Double(rules.length.allowance)
            case .shortened:
                dictatedWords.count >= rules.shortened.minimumWords
                    && Double(answerWords.count) < rules.shortened.factor * Double(dictatedWords.count)
            case .number:
                replacesNumber(answer: answer, dictation: dictation, language: language)
            case .address:
                addsAddress(answer: answer, dictation: dictation)
            case .term:
                changesTerm(answer: answer, dictation: dictation, terms: terms)
            case .repeat:
                repeatsSentence(answer: answer, answerWords: answerWords, dictatedWords: dictatedWords)
            case .foreign:
                hasForeignPassage(answer: answerWords, dictation: dictatedWords)
            case .copied:
                copies(references, answer: answerWords, dictation: dictatedWords)
            case .addedTerm:
                addsTerm(answer: answerWords, dictation: dictatedWords, terms: terms)
            }
        }
    }

    // MARK: - Loops

    private func hasLoop(_ text: String) -> Bool {
        let units = Array(text.utf16)
        let limits = rules.loop
        for length in limits.minimumLength...limits.maximumLength {
            // A piece said n times equals itself shifted by one piece for n - 1 pieces.
            let needed = length * (limits.repetitions - 1)
            guard units.count >= needed + length else { break }
            var equal = 0
            for index in length..<units.count {
                equal = units[index] == units[index - length] ? equal + 1 : 0
                if equal >= needed { return true }
            }
        }
        return false
    }

    // MARK: - Numbers

    /// Only a missing and a new number together count: spelling out `3` or writing `drei` as `3`
    /// changes one side only.
    private func replacesNumber(answer: String, dictation: String, language: String?) -> Bool {
        let answer = listMarker.removingMatches(in: answer)
        // Spoken digits such as `0 1 7 1` may come back as one number, so both readings have to differ.
        return [false, true].allSatisfy { joiningDigits in
            let dictated = numbers(in: dictation, language: language, joiningDigits: joiningDigits)
            let answered = numbers(in: answer, language: language, joiningDigits: joiningDigits)
            var missing = Self.counts(of: dictated)
            var added = Self.counts(of: answered)
            for number in answered { missing[number, default: 0] -= 1 }
            for number in dictated { added[number, default: 0] -= 1 }
            // `1530` may become `15:30`, `15` may become `15:00`, and `9` may become `09:00`.
            let text = answer as NSString
            for match in clock.matches(in: answer, range: answer.fullRange) {
                let hour = text.substring(with: match.range(at: 1))
                let minute = text.substring(with: match.range(at: 2))
                guard let hourValue = Int(hour), let minuteValue = Int(minute) else { continue }
                let spellings = [hour, String(hourValue), hourValue < 10 ? "0\(hourValue)" : hour]
                if hourValue <= 23, minuteValue <= 59,
                   let dictatedHour = spellings.first(where: { missing[$0 + minute, default: 0] > 0 }),
                   added[hour, default: 0] > 0, added[minute, default: 0] > 0 {
                    missing[dictatedHour + minute, default: 0] -= 1
                    added[hour, default: 0] -= 1
                    added[minute, default: 0] -= 1
                    continue
                }
                if minuteValue <= 59, added[hour, default: 0] > 0,
                   let dictatedHour = spellings.first(where: { $0 != hour && missing[$0, default: 0] > 0 }) {
                    missing[dictatedHour, default: 0] -= 1
                    added[hour, default: 0] -= 1
                }
                if minute == "00", added["00", default: 0] > 0, missing[hour, default: 0] <= 0 {
                    added["00", default: 0] -= 1
                }
            }
            return missing.values.contains { $0 > 0 } && added.values.contains { $0 > 0 }
        }
    }

    private func numbers(in text: String, language: String?, joiningDigits: Bool) -> [String] {
        let isEnglish = language?.lowercased().hasPrefix("en") == true
        var text = (isEnglish ? englishThousands : otherThousands).removingMatches(in: text)
        if joiningDigits { text = digitGap.removingMatches(in: text) }
        return digits.matches(in: text, range: text.fullRange).map { (text as NSString).substring(with: $0.range) }
    }

    private static func counts(of values: [String]) -> [String: Int] {
        values.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    // MARK: - Addresses

    private func addsAddress(answer: String, dictation: String) -> Bool {
        let matches = address.matches(in: answer, range: answer.fullRange)
        guard !matches.isEmpty else { return false }
        let dictated = spelledOut(dictation)
        return matches.contains { match in
            var found = (answer as NSString).substring(with: match.range)
            while let last = found.last, rules.address.trailingPunctuation.contains(last) { found.removeLast() }
            let letters = spelledOut(found)
            return letters.count >= rules.address.minimumLength
                && Self.bestSimilarity(of: letters, within: dictated) < rules.address.minimumSimilarity
        }
    }

    /// The letters and digits without the words for signs, so that `anna punkt beispiel at mail
    /// punkt de` and `anna.beispiel@mail.de` are equal.
    private func spelledOut(_ text: String) -> [Unicode.Scalar] {
        text.lowercased()
            .unicodeScalars
            .split { !($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_") }
            .filter { !spokenSymbols.contains(String(String.UnicodeScalarView($0))) }
            .flatMap { $0.filter { $0 != "_" } }
    }

    // MARK: - Dictionary terms

    private func changesTerm(answer: String, dictation: String, terms: [String]) -> Bool {
        // Another case, such as `MERIDIAN`, is a matter of taste.
        let lowercasedAnswer = answer.lowercased()
        let lowercasedDictation = dictation.lowercased()
        let missing = terms.filter { term in
            term.utf16.count >= rules.term.minimumLength
                && Self.contains(term.lowercased(), in: lowercasedDictation)
                && !Self.contains(term.lowercased(), in: lowercasedAnswer)
        }
        guard !missing.isEmpty else { return false }
        let tokens = answer.unicodeScalars
            .split { !(Self.isWordScalar($0) || "&'-".unicodeScalars.contains($0)) }
            .map(String.init)
        return missing.contains { term in
            let lowercased = term.lowercased()
            let joined = Self.withoutGaps(lowercased)
            let scalars = Array(lowercased.unicodeScalars)
            let termWords = term.split(whereSeparator: \.isWhitespace).count
            for length in max(1, termWords - 1)...(termWords + 1) where length <= tokens.count {
                for start in 0...(tokens.count - length) {
                    let candidate = tokens[start..<(start + length)].joined(separator: " ").lowercased()
                    if Self.withoutGaps(candidate) == joined
                        || Self.similarity(Array(candidate.unicodeScalars), scalars) >= rules.term.similarity {
                        return true
                    }
                }
            }
            return false
        }
    }

    private func addsTerm(answer: [String], dictation: [String], terms: [String]) -> Bool {
        let dictated = Self.letters(of: dictation)
        return terms.contains { term in
            let termWords = words(in: term)
            let letters = Self.letters(of: termWords)
            guard letters.count >= rules.addedTerm.minimumLength,
                  Self.occurrences(of: termWords, in: answer) > Self.occurrences(of: termWords, in: dictation) else {
                return false
            }
            return Self.bestSimilarity(of: letters, within: dictated) < rules.addedTerm.minimumSimilarity
        }
    }

    /// Whether `text` holds `term` in this spelling, not as a part of a longer word.
    private static func contains(_ term: String, in text: String) -> Bool {
        var searched = text.startIndex..<text.endIndex
        while let range = text.range(of: term, options: .literal, range: searched) {
            let before = text.unicodeScalars[..<range.lowerBound].last
            let after = text.unicodeScalars[range.upperBound...].first
            if !(before.map(isWordScalar) ?? false), !(after.map(isWordScalar) ?? false) { return true }
            guard range.lowerBound < text.endIndex else { break }
            searched = text.unicodeScalars.index(after: range.lowerBound)..<text.endIndex
        }
        return false
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_"
    }

    private static func withoutGaps(_ text: String) -> String {
        text.filter { !$0.isWhitespace && $0 != "-" }
    }

    // MARK: - Sentences and passages

    private func repeatsSentence(answer: String, answerWords: [String], dictatedWords: [String]) -> Bool {
        sentences(in: answer).contains { sentence in
            Self.occurrences(of: sentence, in: answerWords)
                > max(1, Self.occurrences(of: sentence, in: dictatedWords))
        }
    }

    private func sentences(in text: String) -> [[String]] {
        var sentences: [[String]] = []
        var current = ""
        var previous: Character?
        for character in text {
            if character.isNewline || (character.isWhitespace && previous.map({ ".!?".contains($0) }) == true) {
                sentences.append(words(in: current))
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        sentences.append(words(in: current))
        return sentences.filter { $0.count >= rules.minimumSentenceWords }
    }

    /// Aligns both texts word by word and compares each changed passage with what it replaces. A
    /// corrected passage still sounds like the dictation, an invented one does not.
    private func hasForeignPassage(answer: [String], dictation: [String]) -> Bool {
        // Texts too long to compare count as changed, so the app keeps the dictation.
        guard let changes = Self.changes(from: dictation, to: answer) else { return true }
        return changes.contains { change in
            change.new.count >= rules.foreign.minimumWords
                && Self.similarity(Self.letters(of: change.old), Self.letters(of: change.new))
                    < rules.foreign.minimumSimilarity
        }
    }

    private func copies(_ references: [String], answer: [String], dictation: [String]) -> Bool {
        let length = rules.copied.words
        guard !references.isEmpty, answer.count >= length else { return false }
        var known = Set<[String]>()
        for reference in references {
            let referenceWords = words(in: reference)
            guard referenceWords.count >= length else { continue }
            for start in 0...(referenceWords.count - length) {
                known.insert(Array(referenceWords[start..<(start + length)]))
            }
        }
        let dictated = Self.letters(of: dictation)
        return (0...(answer.count - length)).contains { start in
            let passage = Array(answer[start..<(start + length)])
            return known.contains(passage)
                && Self.occurrences(of: passage, in: dictation) == 0
                && Self.bestSimilarity(of: Self.letters(of: passage), within: dictated)
                    < rules.copied.minimumSimilarity
        }
    }

    // MARK: - Comparing

    private func words(in text: String) -> [String] {
        let text = text.lowercased()
        return word.matches(in: text, range: text.fullRange).map {
            (text as NSString).substring(with: $0.range).replacingOccurrences(of: "’", with: "'")
        }
    }

    private static func letters(of words: some Sequence<String>) -> [Unicode.Scalar] {
        words.flatMap { Array($0.unicodeScalars) }
    }

    private static func occurrences(of words: [String], in text: [String]) -> Int {
        guard !words.isEmpty, text.count >= words.count else { return 0 }
        return (0...(text.count - words.count)).count { text[$0..<($0 + words.count)].elementsEqual(words) }
    }

    /// From 0 (nothing in common) to 1 (equal): twice the longest common subsequence, divided by
    /// both lengths.
    private static func similarity(_ first: some Collection<Unicode.Scalar>, _ second: some Collection<Unicode.Scalar>) -> Double {
        guard !first.isEmpty || !second.isEmpty else { return 1 }
        var row = [Int](repeating: 0, count: second.count + 1)
        for one in first {
            var diagonal = 0
            for (column, other) in second.enumerated() {
                let above = row[column + 1]
                row[column + 1] = one == other ? diagonal + 1 : max(above, row[column])
                diagonal = above
            }
        }
        return 2 * Double(row[second.count]) / Double(first.count + second.count)
    }

    /// The best similarity of `part` with any passage of about its length.
    private static func bestSimilarity(of part: [Unicode.Scalar], within text: [Unicode.Scalar]) -> Double {
        guard !part.isEmpty else { return 1 }
        var best = 0.0
        for start in 0..<max(1, text.count - part.count + 4) {
            for length in [part.count, part.count - 2, part.count + 2] where length > 0 {
                let passage = text[min(start, text.count)..<min(start + length, text.count)]
                best = max(best, similarity(part, passage))
                if best == 1 { return 1 }
            }
        }
        return best
    }

    /// Two texts of 20,000 words. The alignment needs one bit for each pair of words, so 50 MB.
    private static let maximumWordPairs = 400_000_000

    /// The passages that differ between two texts, from their longest common word sequence, or nil
    /// if the texts are too long to compare.
    private static func changes(from old: [String], to new: [String]) -> [(old: [String], new: [String])]? {
        // Most of a cleaned text is unchanged, so skip the start both have in common.
        var common = 0
        while common < min(old.count, new.count), old[common] == new[common] { common += 1 }
        let old = Array(old[common...])
        let new = Array(new[common...])
        let (pairs, overflow) = old.count.multipliedReportingOverflow(by: new.count)
        guard !overflow, pairs <= maximumWordPairs else { return nil }

        var numbers: [String: Int32] = [:]
        func number(_ word: String) -> Int32 {
            if let known = numbers[word] { return known }
            let next = Int32(numbers.count)
            numbers[word] = next
            return next
        }
        let oldNumbers = old.map(number)
        let newNumbers = new.map(number)

        // A set bit means that dropping the old word leaves at least as much in common as dropping
        // the new one. The lengths themselves are only needed for the row below.
        var dropsOld = [UInt64](repeating: 0, count: pairs / 64 + 1)
        var lengths = [Int32](repeating: 0, count: new.count + 1)
        for row in old.indices.reversed() {
            var diagonal: Int32 = 0
            for column in new.indices.reversed() {
                let below = lengths[column]
                let right = lengths[column + 1]
                if below >= right {
                    let pair = row * new.count + column
                    dropsOld[pair / 64] |= 1 << UInt64(pair % 64)
                }
                lengths[column] = oldNumbers[row] == newNumbers[column] ? diagonal + 1 : max(below, right)
                diagonal = below
            }
        }

        var changes: [(old: [String], new: [String])] = []
        var removed: [String] = []
        var added: [String] = []
        var row = 0
        var column = 0
        func finishChange() {
            guard !removed.isEmpty || !added.isEmpty else { return }
            changes.append((removed, added))
            removed = []
            added = []
        }
        while row < old.count || column < new.count {
            let pair = row * new.count + column
            if row < old.count, column < new.count, oldNumbers[row] == newNumbers[column] {
                finishChange()
                row += 1
                column += 1
            } else if column >= new.count
                || (row < old.count && dropsOld[pair / 64] & (1 << UInt64(pair % 64)) != 0) {
                removed.append(old[row])
                row += 1
            } else {
                added.append(new[column])
                column += 1
            }
        }
        finishChange()
        return changes
    }
}

extension CleanupAnswerCheck {
    /// The contents of `answer-check.json`.
    struct Rules: Decodable, Sendable {
        struct Checks: Decodable, Sendable {
            let cleanUp: [Finding]
            let rewrite: [Finding]
            let translate: [Finding]
        }

        struct Length: Decodable, Sendable {
            let factor: Double
            /// In UTF-16 units.
            let allowance: Int
        }

        struct Shortened: Decodable, Sendable {
            let minimumWords: Int
            let factor: Double
        }

        struct Loop: Decodable, Sendable {
            let minimumLength: Int
            let maximumLength: Int
            let repetitions: Int
        }

        struct Foreign: Decodable, Sendable {
            let minimumWords: Int
            let minimumSimilarity: Double
        }

        struct Copied: Decodable, Sendable {
            let words: Int
            let minimumSimilarity: Double
        }

        struct AddedTerm: Decodable, Sendable {
            let minimumLength: Int
            let minimumSimilarity: Double
        }

        struct Term: Decodable, Sendable {
            let minimumLength: Int
            let similarity: Double
        }

        struct Address: Decodable, Sendable {
            let minimumLength: Int
            let minimumSimilarity: Double
            let pattern: String
            let trailingPunctuation: String
            let spokenSymbols: [String]
        }

        struct Number: Decodable, Sendable {
            struct Thousands: Decodable, Sendable {
                let en: String
                let other: String
            }

            let listMarker: String
            let clock: String
            let thousands: Thousands
            let digitGap: String
        }

        let version: Int
        let checks: Checks
        let word: String
        let length: Length
        let shortened: Shortened
        let loop: Loop
        let minimumSentenceWords: Int
        let foreign: Foreign
        let copied: Copied
        let addedTerm: AddedTerm
        let term: Term
        let address: Address
        let number: Number
    }
}

private extension String {
    var fullRange: NSRange {
        NSRange(location: 0, length: (self as NSString).length)
    }
}

private extension NSRegularExpression {
    func removingMatches(in text: String) -> String {
        stringByReplacingMatches(in: text, range: text.fullRange, withTemplate: "")
    }
}
