import Foundation

/// Drops the comma that speech engines put between a greeting and the name after it:
/// `Hi, Pratik` becomes `Hi Pratik` and `Hallo, Anna, wie geht's?` becomes
/// `Hallo Anna, wie geht's?`, the way people write them in chats and emails.
///
/// Only a line that starts with a greeting (Hi, Hello, Hey, Dear, Good morning, Hallo, Moin,
/// Guten Morgen and a few more) changes. The words after the comma have to be an address and
/// end there: a line end, a comma, `.`, `!`, `?`, `…`, or a symbol or emoji after a space. An
/// address is up to four capitalized words (`Anna`, `Frau Müller`, `Dr. Smith`), an enabled
/// dictionary term such as a name imported from Contacts, or a group such as `everyone` or
/// `zusammen`. The period of a title or an initial (`Dr.`, `J.`) does not end it. So
/// `Hi, how are you`, `Hello, it's me`, `Hi, It's Marco`, `Hi, Dr. Smith is on leave` and
/// `Hallo, Kaffee ist fertig` keep their comma, and so does a greeting inside a sentence.
struct GreetingCommaRewriter {
    /// Enabled dictionary terms, lowercased.
    private let knownNames: Set<String>
    /// Dictionary terms with a period inside (`dr. med. müller`). Where one of them follows
    /// the comma in full, its periods do not end the address.
    private let knownNamesWithPeriods: [String]
    /// The most words an address can have: four, or the longest dictionary term.
    private let maximumAddressWords: Int

    init(names: some Sequence<String>) {
        var knownNames = Set<String>()
        var knownNamesWithPeriods: [String] = []
        var maximumAddressWords = Self.maximumNameWords
        for name in names {
            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty {
                if knownNames.insert(normalized).inserted, normalized.dropLast().contains(".") {
                    knownNamesWithPeriods.append(normalized)
                }
                maximumAddressWords = max(
                    maximumAddressWords,
                    normalized.split(whereSeparator: { $0.isWhitespace }).count
                )
            }
        }
        self.knownNames = knownNames
        self.knownNamesWithPeriods = knownNamesWithPeriods
        self.maximumAddressWords = maximumAddressWords
    }

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: UserDefaultsKeys.greetingCommaRemovalEnabled) != nil else {
            return true
        }
        return defaults.bool(forKey: UserDefaultsKeys.greetingCommaRemovalEnabled)
    }

    func rewrite(_ text: String) -> String {
        guard text.contains(","), let expression = Self.greetingExpression else { return text }
        let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }

        var result = ""
        var copiedUpTo = text.startIndex
        for match in matches {
            guard let commaRange = Range(match.range(at: 1), in: text) else { continue }
            let lineEnd = text[commaRange.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex
            guard startsWithAddress(text[commaRange.upperBound..<lineEnd]) else { continue }
            result += text[copiedUpTo..<commaRange.lowerBound]
            result += " "
            copiedUpTo = commaRange.upperBound
        }
        guard copiedUpTo != text.startIndex else { return text }
        result += text[copiedUpTo...]
        return result
    }

    // MARK: - Matching

    /// A greeting at the start of a line, then the comma with the spaces around it
    /// (capture group 1).
    private static let greetingExpression = try? NSRegularExpression(
        pattern: #"^[\t\x{00A0} ]*(?:good[\t ]+(?:morning|afternoon|evening)|guten[\t ]+(?:morgen|tag|abend)|hello|hallo|hiya|hi|hey|howdy|dear|morning|moin|servus)([\t\x{00A0} ]*,[\t\x{00A0} ]*)"#,
        options: [.caseInsensitive, .anchorsMatchLines]
    )

    /// Capitalized words that can form a name.
    private static let maximumNameWords = 4

    private static let addressEndPunctuation: Set<Character> = [",", ".", "!", "?", "…"]

    /// Addresses for a group, which are not capitalized.
    private static let groupAddresses: Set<String> = [
        "all", "everyone", "everybody", "team", "there", "folks", "guys", "y'all", "y’all",
        "zusammen", "allerseits", "alle", "ihr lieben",
    ]

    /// Capitalized words that answer, exclaim or start a sentence rather than address
    /// someone, as in `Hallo, Danke!`, `Hi, Sorry.` or `Hi, It is me.`
    private static let nonAddressWords: Set<String> = [
        "i", "it", "this", "that", "here", "we", "you", "they", "he", "she",
        "thanks", "thank", "sorry", "yes", "yeah", "yep", "no", "nope", "ok", "okay", "please",
        "sure", "great", "cool", "wow", "oh", "well", "so",
        "ich", "es", "das", "hier", "wir", "danke", "bitte", "ja", "nein", "genau", "gut",
        "super", "achtung", "moment", "entschuldigung", "also",
    ]

    /// Endings of contractions such as `It's`, `I'm` or `Don't`, which start a sentence.
    private static let contractionSuffixes = [
        "'s", "'re", "'ve", "'ll", "'d", "'m", "n't",
        "’s", "’re", "’ve", "’ll", "’d", "’m", "n’t",
    ]

    /// Titles whose period is part of the name (`Dr. Smith`, `Hr. Becker`, `Dr. med. Müller`).
    private static let titleAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "mx", "dr", "prof", "st", "jr", "sr", "hr", "fr",
        "med", "rer", "nat", "phil", "jur", "dent", "vet", "dipl", "ing", "mag",
    ]

    /// Whether `rest`, the line after the comma, starts with an address that ends there.
    private func startsWithAddress(_ rest: Substring) -> Bool {
        let knownNameEnd = endOfKnownNameWithPeriods(startingAt: rest)
        var index = rest.startIndex
        var completedWords = 0
        while true {
            if isAddressEnd(rest, at: index, knownNameEnd: knownNameEnd),
               isAddress(rest[rest.startIndex..<index].trimmingCharacters(in: .whitespaces)) {
                return true
            }
            guard index < rest.endIndex else { return false }
            let character = rest[index]
            // Punctuation that ends the words before it ends the search too.
            if Self.addressEndPunctuation.contains(character),
               isAddressEnd(rest, at: index, knownNameEnd: knownNameEnd) {
                return false
            }
            if character.isWhitespace, index > rest.startIndex,
               !rest[rest.index(before: index)].isWhitespace {
                completedWords += 1
                if completedWords >= maximumAddressWords {
                    return false
                }
            }
            index = rest.index(after: index)
        }
    }

    /// The end of the longest dictionary term with a period inside that `rest` starts with in
    /// full, such as `Dr. med. Müller`.
    private func endOfKnownNameWithPeriods(startingAt rest: Substring) -> Substring.Index? {
        var end: Substring.Index?
        for name in knownNamesWithPeriods {
            guard let range = rest.range(of: name, options: [.caseInsensitive, .anchored]) else {
                continue
            }
            if range.upperBound < rest.endIndex,
               rest[range.upperBound].isLetter || rest[range.upperBound].isNumber {
                continue
            }
            if end.map({ range.upperBound > $0 }) ?? true {
                end = range.upperBound
            }
        }
        return end
    }

    /// A period of a title, inside a word or inside a dictionary term that follows in full
    /// (`Dr. Smith`, `Node.js`, `Dr. med. Müller`) does not end the address.
    private func isAddressEnd(
        _ rest: Substring,
        at index: Substring.Index,
        knownNameEnd: Substring.Index?
    ) -> Bool {
        if let knownNameEnd, index < rest.endIndex, rest[index] == ".",
           rest.index(after: index) < knownNameEnd {
            return false
        }
        return Self.isAddressEnd(rest, at: index)
    }

    private static func isAddressEnd(_ rest: Substring, at index: Substring.Index) -> Bool {
        guard index < rest.endIndex else { return true }
        let character = rest[index]
        if character == "." {
            let next = rest.index(after: index)
            if next < rest.endIndex, rest[next].isLetter || rest[next].isNumber {
                return false
            }
            return !isAbbreviation(before: index, in: rest)
        }
        if addressEndPunctuation.contains(character) { return true }
        guard character.isWhitespace else { return false }
        // After a space, more words continue the sentence (`Hi, Pratik how are you`), while
        // an emoji or a dash does not (`Hi, Pratik 👋`).
        guard let next = rest[index...].first(where: { !$0.isWhitespace }) else { return true }
        return !(next.isLetter || next.isNumber)
    }

    /// Whether the period at `index` belongs to a title (`Dr.`) or an initial (`J.`).
    private static func isAbbreviation(before index: Substring.Index, in rest: Substring) -> Bool {
        let wordStart = rest[..<index].lastIndex(where: { $0.isWhitespace || $0 == "." })
            .map { rest.index(after: $0) } ?? rest.startIndex
        let word = rest[wordStart..<index]
        if word.count == 1, let letter = word.first, letter.isLetter {
            return true
        }
        return titleAbbreviations.contains(word.lowercased())
    }

    private func isAddress(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        let lowercased = candidate.lowercased()
        if Self.groupAddresses.contains(lowercased) || knownNames.contains(lowercased) {
            return true
        }
        let words = candidate.split(whereSeparator: { $0.isWhitespace })
        guard (1...Self.maximumNameWords).contains(words.count), let first = words.first else {
            return false
        }
        let firstWord = first.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if Self.nonAddressWords.contains(firstWord), !knownNames.contains(firstWord) {
            return false
        }
        return words.allSatisfy { word in
            let lowercased = word.lowercased()
            if knownNames.contains(lowercased) { return true }
            let bare = lowercased.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if word.hasSuffix("."), Self.titleAbbreviations.contains(bare) { return true }
            return Self.isCapitalizedName(word)
                && !Self.contractionSuffixes.contains(where: { bare.hasSuffix($0) })
        }
    }

    /// `Anna`, `Anna-Lena`, `O'Brien`, `Dr.`, `Zoë`.
    private static func isCapitalizedName(_ word: Substring) -> Bool {
        guard let first = word.first, first.isUppercase else { return false }
        return word.allSatisfy { $0.isLetter || $0 == "-" || $0 == "'" || $0 == "’" || $0 == "." }
    }
}
