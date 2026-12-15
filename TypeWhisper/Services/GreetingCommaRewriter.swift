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
///
/// `GreetingLineBreaker` reuses its addresses.
struct GreetingCommaRewriter {
    /// Enabled dictionary terms, lowercased, with one space between their words.
    private let knownNames: Set<String>
    /// The words of dictionary terms with punctuation (`dr. med. müller`, `p!nk`, `yahoo!`).
    /// Where one of them follows the comma in full, it counts as one unit.
    private let knownNamesWithPunctuation: [[String]]
    /// The most words an address can have: four, or the longest dictionary term.
    private let maximumAddressWords: Int

    init(names: some Sequence<String>) {
        var knownNames = Set<String>()
        var knownNamesWithPunctuation: [[String]] = []
        var maximumAddressWords = Self.maximumNameWords
        for name in names {
            let words = name.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let normalized = words.joined(separator: " ")
            guard !normalized.isEmpty, knownNames.insert(normalized).inserted else { continue }
            if normalized.contains(where: { Self.addressEndPunctuation.contains($0) }) {
                knownNamesWithPunctuation.append(words)
            }
            maximumAddressWords = max(maximumAddressWords, words.count)
        }
        self.knownNames = knownNames
        self.knownNamesWithPunctuation = knownNamesWithPunctuation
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
    static let groupAddresses: Set<String> = [
        "all", "everyone", "everybody", "team", "there", "folks", "guys", "y'all", "y’all",
        "zusammen", "allerseits", "alle", "ihr lieben",
    ]

    /// Capitalized words that answer, exclaim or start a sentence rather than address
    /// someone, as in `Hallo, Danke!`, `Hi, Sorry.`, `Hi, It is me.` or `Bonjour, Merci !`
    private static let nonAddressWords: Set<String> = [
        "i", "it", "this", "that", "here", "we", "you", "they", "he", "she",
        "thanks", "thank", "sorry", "yes", "yeah", "yep", "no", "nope", "ok", "okay", "please",
        "sure", "great", "cool", "wow", "oh", "well", "so",
        "ich", "es", "das", "hier", "wir", "danke", "bitte", "ja", "nein", "genau", "gut",
        "super", "achtung", "moment", "entschuldigung", "also",
        // Spanish
        "gracias", "sí", "si", "vale", "bueno", "claro", "perfecto", "genial", "perdón", "perdon",
        "disculpa", "disculpe", "yo", "esto", "eso",
        // French
        "merci", "oui", "non", "pardon", "désolé", "désolée", "parfait", "génial", "bien", "voilà",
        "voila", "je", "moi", "c'est", "c’est",
        // Italian
        "grazie", "sì", "scusa", "scusi", "prego", "perfetto", "certo", "bene", "ecco", "allora",
        "io", "questo",
        // Days and times, as in `see you Monday` (`domingo` and `domenica` are also names)
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "today", "tonight", "tomorrow", "soon", "later",
        "montag", "dienstag", "mittwoch", "donnerstag", "freitag", "samstag", "sonnabend", "sonntag",
        "heute", "morgen", "später", "nachher",
        "lunes", "martes", "miércoles", "jueves", "viernes", "sábado",
        "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche",
        "lunedì", "martedì", "mercoledì", "giovedì", "venerdì", "sabato",
    ]

    /// Endings of contractions such as `It's`, `I'm` or `Don't`, which start a sentence.
    private static let contractionSuffixes = [
        "'s", "'re", "'ve", "'ll", "'d", "'m", "n't",
        "’s", "’re", "’ve", "’ll", "’d", "’m", "n’t",
    ]

    /// Titles whose period is part of the name (`Dr. Smith`, `Hr. Becker`, `Dr. med. Müller`,
    /// `Sra. García`, `Sig. Rossi`).
    private static let titleAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "mx", "dr", "prof", "st", "jr", "sr", "hr", "fr",
        "med", "rer", "nat", "phil", "jur", "dent", "vet", "dipl", "ing", "mag",
        // Spanish
        "sra", "srta", "sres", "sras", "srs", "dra", "lic", "dña", "excmo", "excma",
        // French
        "mme", "mlle",
        // Italian
        "sig", "sigg", "dott", "avv", "arch", "geom", "rag", "egr", "gent", "spett",
    ]

    /// Whether `rest`, the line after the comma, starts with an address that ends there.
    private func startsWithAddress(_ rest: Substring) -> Bool {
        // Inside a dictionary term that follows in full (`Dr. med. Müller`, `p!nk`, `Yahoo!`),
        // neither its punctuation nor the words before it end the address.
        let knownNameEnd = endOfKnownNameWithPunctuation(startingAt: rest)
        var index = rest.startIndex
        var completedWords = 0
        while true {
            let insideKnownName = knownNameEnd.map { index < $0 } ?? false
            if !insideKnownName, Self.isAddressEnd(rest, at: index),
               isAddress(rest[rest.startIndex..<index].trimmingCharacters(in: .whitespaces)) {
                return true
            }
            guard index < rest.endIndex else { return false }
            let character = rest[index]
            // Punctuation that ends the words before it ends the search too.
            if !insideKnownName, Self.addressEndPunctuation.contains(character),
               Self.isAddressEnd(rest, at: index) {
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

    /// The end of the longest dictionary term with punctuation that `rest` starts with in full,
    /// such as `Dr. med. Müller`, `p!nk` or `Yahoo!`.
    func endOfKnownNameWithPunctuation(startingAt rest: Substring) -> Substring.Index? {
        var longestEnd: Substring.Index?
        for words in knownNamesWithPunctuation {
            guard let end = Self.end(of: words, startingAt: rest) else { continue }
            if end < rest.endIndex, rest[end].isLetter || rest[end].isNumber {
                continue
            }
            if longestEnd.map({ end > $0 }) ?? true {
                longestEnd = end
            }
        }
        return longestEnd
    }

    /// Where `words` end if `rest` starts with them, in any case and with any spaces between.
    private static func end(of words: [String], startingAt rest: Substring) -> Substring.Index? {
        var index = rest.startIndex
        for (offset, word) in words.enumerated() {
            if offset > 0 {
                let spaces = rest[index...].prefix(while: \.isWhitespace)
                guard !spaces.isEmpty else { return nil }
                index = spaces.endIndex
            }
            guard let range = rest[index...].range(of: word, options: [.caseInsensitive, .anchored]) else {
                return nil
            }
            index = range.upperBound
        }
        return index
    }

    /// A period of a title or inside a word (`Dr. Smith`, `Node.js`) does not end the address.
    static func isAddressEnd(_ rest: Substring, at index: Substring.Index) -> Bool {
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

    /// Whether the period at `index` belongs to a title (`Dr.`) or an initial (`J.`, the `P.` of
    /// `J.-P.`).
    private static func isAbbreviation(before index: Substring.Index, in rest: Substring) -> Bool {
        let wordStart = rest[..<index].lastIndex(where: { $0.isWhitespace || $0 == "." || $0 == "-" })
            .map { rest.index(after: $0) } ?? rest.startIndex
        let word = rest[wordStart..<index]
        if word.count == 1, let letter = word.first, letter.isLetter {
            return true
        }
        return titleAbbreviations.contains(word.lowercased())
    }

    /// Whether `candidate` is an address on its own: a group, a dictionary term or up to four
    /// capitalized words that do not start a sentence.
    func isAddress(_ candidate: String) -> Bool {
        let words = candidate.split(whereSeparator: { $0.isWhitespace })
        let lowercased = words.joined(separator: " ").lowercased()
        guard !lowercased.isEmpty else { return false }
        if Self.groupAddresses.contains(lowercased) || knownNames.contains(lowercased) {
            return true
        }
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
