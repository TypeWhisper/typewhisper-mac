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
/// `zusammen`. So `Hi, how are you`, `Hello, it's me`, `Hi, I wanted to ask` and
/// `Hallo, Kaffee ist fertig` keep their comma, and so does a greeting inside a sentence.
struct GreetingCommaRewriter {
    /// Enabled dictionary terms, lowercased.
    private let knownNames: Set<String>

    init(names: some Sequence<String>) {
        var knownNames = Set<String>()
        for name in names {
            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty {
                knownNames.insert(normalized)
            }
        }
        self.knownNames = knownNames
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

    /// An address longer than this is not a name.
    private static let maximumAddressLength = 60

    private static let addressEndPunctuation: Set<Character> = [",", ".", "!", "?", "…"]

    /// Addresses for a group, which are not capitalized.
    private static let groupAddresses: Set<String> = [
        "all", "everyone", "everybody", "team", "there", "folks", "guys", "y'all", "y’all",
        "zusammen", "allerseits", "alle", "ihr lieben",
    ]

    /// Capitalized words that answer or exclaim rather than address someone, as in
    /// `Hallo, Danke!` or `Hi, Sorry.`, and the pronoun `I`.
    private static let nonAddressWords: Set<String> = [
        "i", "i'm", "i’m", "i've", "i’ve", "i'll", "i’ll", "i'd", "i’d",
        "thanks", "thank", "sorry", "yes", "yeah", "yep", "no", "nope", "ok", "okay", "please",
        "sure", "great", "cool", "wow", "oh", "well", "so",
        "ich", "danke", "bitte", "ja", "nein", "genau", "gut", "super", "achtung", "moment",
        "entschuldigung", "also",
    ]

    /// Whether `rest`, the line after the comma, starts with an address that ends there.
    private func startsWithAddress(_ rest: Substring) -> Bool {
        var index = rest.startIndex
        var scanned = 0
        while scanned <= Self.maximumAddressLength {
            if Self.isAddressEnd(rest, at: index),
               isAddress(rest[rest.startIndex..<index].trimmingCharacters(in: .whitespaces)) {
                return true
            }
            guard index < rest.endIndex else { return false }
            let character = rest[index]
            // A period may belong to the address (`Dr. Smith`); other punctuation ends it.
            if character != ".", Self.addressEndPunctuation.contains(character) {
                return false
            }
            index = rest.index(after: index)
            scanned += 1
        }
        return false
    }

    private static func isAddressEnd(_ rest: Substring, at index: Substring.Index) -> Bool {
        guard index < rest.endIndex else { return true }
        let character = rest[index]
        if addressEndPunctuation.contains(character) { return true }
        guard character.isWhitespace else { return false }
        // After a space, more words continue the sentence (`Hi, Pratik how are you`), while
        // an emoji or a dash does not (`Hi, Pratik 👋`).
        guard let next = rest[index...].first(where: { !$0.isWhitespace }) else { return true }
        return !(next.isLetter || next.isNumber)
    }

    private func isAddress(_ candidate: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        let lowercased = candidate.lowercased()
        if Self.groupAddresses.contains(lowercased) || knownNames.contains(lowercased) {
            return true
        }
        let words = candidate.split(whereSeparator: { $0.isWhitespace })
        guard (1...4).contains(words.count), let first = words.first else { return false }
        let firstWord = first.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if Self.nonAddressWords.contains(firstWord), !knownNames.contains(firstWord) {
            return false
        }
        return words.allSatisfy { Self.isCapitalizedName($0) || knownNames.contains($0.lowercased()) }
    }

    /// `Anna`, `Anna-Lena`, `O'Brien`, `Dr.`, `Zoë`.
    private static func isCapitalizedName(_ word: Substring) -> Bool {
        guard let first = word.first, first.isUppercase else { return false }
        return word.allSatisfy { $0.isLetter || $0 == "-" || $0 == "'" || $0 == "’" || $0 == "." }
    }
}
