import Foundation

/// Puts the greeting and the sign-off of a dictated message on lines of their own, the way
/// emails and letters lay them out. `Hi Anna, thanks for the update. Best regards, Marco`
/// becomes
///
///     Hi Anna,
///
///     Thanks for the update.
///
///     Best regards,
///     Marco
///
/// **Greeting.** A line that starts with a greeting (Hi, Hello, Dear, Good morning, Hallo,
/// Liebe, Sehr geehrte, Hola, Estimado, Bonjour, Cher, Ciao, Caro and a few more), an address,
/// then `,`, `!`, `.` or `:` and more text on the same line. A blank line goes after the
/// punctuation. The address is what `GreetingCommaRewriter` takes for one, with or without the
/// comma after the greeting, or several joined by a conjunction (`Anna and Tom`,
/// `Anna, Tom und Lisa`, `Damen und Herren`, `Sir or Madam`) or each with its own greeting
/// (`Liebe Anna, lieber Tom,`). After an English, Spanish or French greeting the text below
/// starts with a capital; German and Italian greetings keep the lowercase their letters use
/// there, and so does `Hi` in a German or Italian dictation. `Hi, how are you?`, `Hi Anna!`
/// on its own and a greeting inside a sentence stay as they are.
///
/// **Sign-off.** The dictation ends with a closing such as Best regards, Viele Grüße, Saludos,
/// Cordialement or Cordiali saluti as a sentence of its own, alone or followed by a name. It
/// goes to a line of its own after a blank line, and the name to the line below. English,
/// Spanish, French and Italian put a comma after the closing, German none (DIN 5008); a period
/// after the name goes away. Thanks, Cheers, Danke and similar closings count only with a name
/// and only in a message that starts with a greeting or where they start a line, because
/// `Great work. Thanks, Anna` usually thanks Anna, and not when the name is the greeted person
/// (`Hi Anna, … Thanks, Anna`). A group (`Thanks, everyone`) is never the name below a closing.
/// `Give Tom my best regards.` and `Best regards to your mother.` stay as they are.
///
/// Runs after spoken punctuation, so a spoken "comma" counts, and after
/// `GreetingCommaRewriter`, whose result it keeps. Chats, terminals and code editors are left
/// alone (`applies(bundleIdentifier:url:terminalBundleIdentifiers:)`).
///
/// The iPhone app's `GreetingLineBreaker` (typewhisper-ios) mirrors this rule. Keep both in sync.
struct GreetingLineBreaker {
    /// On, except in the apps that `applies(bundleIdentifier:url:terminalBundleIdentifiers:)`
    /// skips.
    static let isEnabledByDefault = true

    /// Recognizes addresses, with the group addresses only this step needs.
    private let addresses: GreetingCommaRewriter

    init(names: some Sequence<String>) {
        addresses = GreetingCommaRewriter(names: Array(names) + Self.extraGroupAddresses)
    }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: UserDefaultsKeys.greetingLineBreaksEnabled) as? Bool ?? isEnabledByDefault
    }

    /// Chats, terminals and code editors keep a message on one line: there a blank line splits a
    /// chat message in two or runs a command.
    @MainActor
    static func applies(
        bundleIdentifier: String?,
        url: String?,
        terminalBundleIdentifiers: [String]
    ) -> Bool {
        if WorkflowOutputFormatResolver.isChatApp(bundleIdentifier: bundleIdentifier, url: url) {
            return false
        }
        guard let bundleIdentifier else { return true }
        if TextInsertionService.builtInTerminalBundleIdentifiers.contains(bundleIdentifier)
            || terminalBundleIdentifiers.contains(bundleIdentifier) {
            return false
        }
        return WorkflowOutputFormatResolver.resolvedAutomaticFormat(bundleIdentifier: bundleIdentifier) != "code"
    }

    enum Parts: Sendable {
        /// For words shown while speaking: a closing they end with may turn out to start a
        /// sentence such as `Best regards to your mother`, and the keyboard keeps earlier
        /// words as shown.
        case greeting
        case greetingAndSignOff
    }

    /// `language` is the dictation's language code, if known. After a greeting such as `Hi` it
    /// decides whether the text below starts with a capital.
    func rewrite(_ text: String, language: String? = nil, parts: Parts = .greetingAndSignOff) -> String {
        let greeting = breakingAfterGreetings(in: text, language: language)
        guard parts == .greetingAndSignOff else { return greeting.text }
        return breakingBeforeSignOff(in: greeting.text, greetedNames: greeting.greetedNames)
    }

    // MARK: - Greeting

    private func breakingAfterGreetings(
        in text: String,
        language: String?
    ) -> (text: String, greetedNames: Set<String>?) {
        let firstLineStart = text.firstIndex(where: { !$0.isWhitespace }) ?? text.endIndex
        // The words of the addresses when the message starts with a greeting.
        var greetedNames: Set<String>?
        var result = ""
        var copiedUpTo = text.startIndex
        for greeting in greetings(in: text) {
            let line = text[greeting.addressStart...].prefix(while: { !$0.isNewline })
            guard let end = addressEnd(after: greeting, in: line) else { continue }
            if greeting.lineStart == text[..<firstLineStart].lastIndex(where: \.isNewline)
                .map({ text.index(after: $0) }) ?? text.startIndex {
                greetedNames = Self.nameWords(of: line[..<end])
            }
            // A blank line after the punctuation, when the message goes on in the same line.
            guard end < line.endIndex else { continue }
            let afterPunctuation = line.index(after: end)
            let spacesEnd = line[afterPunctuation...].firstIndex(where: { !$0.isWhitespace }) ?? line.endIndex
            guard afterPunctuation < spacesEnd, spacesEnd < line.endIndex else { continue }
            result += text[copiedUpTo..<afterPunctuation]
            result += "\n\n"
            var next = String(line[spacesEnd...])
            if Self.capitalizesAfterGreeting(language: language, greeting: greeting.word) {
                next = Self.capitalizingFirstWord(of: next)
            }
            result += next
            copiedUpTo = line.endIndex
        }
        guard copiedUpTo != text.startIndex else { return (text, greetedNames) }
        result += text[copiedUpTo...]
        return (result, greetedNames)
    }

    private struct Greeting {
        /// Where the line starts.
        let lineStart: String.Index
        /// Where the address starts, after the greeting and a comma after it.
        let addressStart: String.Index
        /// The greeting, lowercased.
        let word: String
        /// A salutation such as `To whom it may concern` needs no address.
        let isComplete: Bool
    }

    /// The lines that start with a greeting. A line that starts with a closing
    /// (`Liebe Grüße, Anna`) is a sign-off instead.
    private func greetings(in text: String) -> [Greeting] {
        let fullRange = NSRange(text.startIndex..., in: text)
        var found: [Greeting] = []
        for (expression, isComplete) in [(Self.greetingExpression, false), (Self.completeSalutationExpression, true)] {
            guard let expression else { continue }
            for match in expression.matches(in: text, range: fullRange) {
                guard let whole = Range(match.range, in: text),
                      let word = Range(match.range(at: 1), in: text) else { continue }
                let lineStart = text[..<whole.lowerBound].lastIndex(where: \.isNewline)
                    .map { text.index(after: $0) } ?? text.startIndex
                if startsWithClosing(text[word.lowerBound...]) { continue }
                found.append(Greeting(
                    lineStart: lineStart,
                    addressStart: isComplete ? word.upperBound : whole.upperBound,
                    word: text[word].lowercased(),
                    isComplete: isComplete
                ))
            }
        }
        return found.sorted { $0.addressStart < $1.addressStart }
    }

    /// Where the address after a greeting ends: at the `,`, `!`, `.` or `:` after it, or at the
    /// end of `line` when nothing follows. Only a comma continues a list of addresses, and a
    /// longer list wins only when a conjunction joins its last address (`Anna, Tom and Lisa`)
    /// or a greeting starts it (`Anna, lieber Tom`), so
    /// `Hi Anna, John Smith, our new hire, starts Monday` breaks after `Anna,`.
    private func addressEnd(after greeting: Greeting, in line: Substring) -> Substring.Index? {
        if greeting.isComplete {
            guard let first = line.first, Self.greetingPunctuation.contains(first) else { return nil }
            return line.startIndex
        }
        let knownNameEnd = addresses.endOfKnownNameWithPunctuation(startingAt: line)
        var found: Substring.Index?
        var index = line.startIndex
        var words = 0
        while true {
            let atLineEnd = index == line.endIndex
            let insideKnownName = knownNameEnd.map { index < $0 } ?? false
            if !insideKnownName,
               atLineEnd || (Self.greetingPunctuation.contains(line[index])
                   && (line[index] == ":" || GreetingCommaRewriter.isAddressEnd(line, at: index))) {
                guard let list = addressList(line[line.startIndex..<index]) else { return found }
                if found == nil || list.endsWithConjunction || list.endsWithGreeting {
                    found = index
                }
                if atLineEnd || line[index] != "," { return found }
            }
            guard !atLineEnd else { return found }
            if line[index].isWhitespace, index > line.startIndex,
               !line[line.index(before: index)].isWhitespace {
                words += 1
                if words > Self.maximumListWords { return found }
            }
            index = line.index(after: index)
        }
    }

    /// The addresses in `candidate`, split at commas and conjunctions, if every part is one. A
    /// part after a comma may start with a greeting of its own (`Anna, lieber Tom`).
    private func addressList(
        _ candidate: Substring
    ) -> (count: Int, endsWithConjunction: Bool, endsWithGreeting: Bool)? {
        var parts: [String] = []
        var endsWithConjunction = false
        var endsWithGreeting = false
        var current: [Substring] = []
        func closePart() -> Bool {
            guard !current.isEmpty else { return true }
            let part = current.joined(separator: " ")
            current = []
            guard addresses.isAddress(part) else { return false }
            parts.append(part)
            return true
        }
        for (offset, piece) in candidate.split(separator: ",", omittingEmptySubsequences: false).enumerated() {
            guard closePart() else { return nil }
            endsWithConjunction = false
            var piece = piece
            // `Anna, liebe Grüße, Tom` has a closing after the comma, no greeting.
            endsWithGreeting = offset > 0 && !startsWithClosing(piece.drop(while: \.isWhitespace))
                && Self.dropGreeting(from: &piece)
            for word in piece.split(whereSeparator: \.isWhitespace) {
                if Self.conjunctions.contains(String(word)) {
                    guard !parts.isEmpty || !current.isEmpty, closePart() else { return nil }
                    endsWithConjunction = true
                } else {
                    current.append(word)
                }
            }
        }
        guard closePart(), !parts.isEmpty, current.isEmpty else { return nil }
        // A trailing conjunction has no address after it.
        if endsWithConjunction, candidate.split(whereSeparator: \.isWhitespace).last
            .map({ Self.conjunctions.contains(String($0)) }) == true {
            return nil
        }
        return (parts.count, endsWithConjunction, endsWithGreeting)
    }

    /// Drops the greeting that `piece` starts with (`lieber Tom` → `Tom`), if any.
    private static func dropGreeting(from piece: inout Substring) -> Bool {
        let text = String(piece)
        guard let expression = greetingExpression,
              let match = expression.firstMatch(in: text, options: [.anchored], range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text),
              range.upperBound < text.endIndex
        else { return false }
        piece = piece[piece.index(piece.startIndex, offsetBy: text.distance(from: text.startIndex, to: range.upperBound))...]
        return true
    }

    // MARK: - Sign-off

    private func breakingBeforeSignOff(in text: String, greetedNames: Set<String>?) -> String {
        guard let expression = Self.closingExpression else { return text }
        let bodyEnd = text.lastIndex(where: { !$0.isWhitespace }).map { text.index(after: $0) } ?? text.startIndex
        let body = String(text[..<bodyEnd])
        let matches = expression.matches(in: body, range: NSRange(body.startIndex..., in: body))
        // The closing is the last sentence. A name can hold a closing word too
        // (`Best regards, Grace Love`), so earlier matches on the last line count as well.
        for match in matches.reversed() {
            guard let range = Range(match.range, in: body) else { continue }
            if body[range.upperBound...].contains(where: \.isNewline) { break }
            if let signedOff = signingOff(body, closing: range, greetedNames: greetedNames) {
                return signedOff + text[bodyEnd...]
            }
        }
        return text
    }

    /// `body` with the closing at `range` and the name after it on lines of their own, or nil
    /// when that is no sign-off.
    private func signingOff(
        _ body: String,
        closing range: Range<String.Index>,
        greetedNames: Set<String>?
    ) -> String? {
        let closing = String(body[range])
        let kind = Self.closingKind(of: closing)

        // What follows: punctuation, then an optional name, up to the end.
        var tail = body[range.upperBound...].drop(while: Self.isSpace)
        if let first = tail.first, Self.closingPunctuation.contains(first) {
            tail = tail.dropFirst()
        }
        var name = String(tail).trimmingCharacters(in: .whitespaces)
        if name.hasSuffix("."), let lastWord = name.dropLast().split(whereSeparator: \.isWhitespace).last,
           lastWord.count > 1 {
            name.removeLast()
        }
        if !name.isEmpty, !addresses.isAddress(name) || Self.isGroup(name) { return nil }

        // A sentence of its own: at a line start or after a sentence end.
        let before = body[..<range.lowerBound]
        let beforeTrimmed = before[..<(before.lastIndex(where: { !Self.isSpace($0) })
            .map { before.index(after: $0) } ?? before.startIndex)]
        let startsLine = beforeTrimmed.isEmpty || beforeTrimmed.last?.isNewline == true
        guard startsLine || Self.endsSentence(beforeTrimmed) else { return nil }

        switch kind.strength {
        case .strong:
            // A closing alone has nothing to move.
            if name.isEmpty, beforeTrimmed.isEmpty { return nil }
        case .thanks:
            let isFirstLine = !beforeTrimmed.contains(where: \.isNewline)
            guard !name.isEmpty, greetedNames != nil || (startsLine && !isFirstLine) else { return nil }
            // `Hi Anna, … Thanks, Anna` thanks the person the message greets.
            if let greetedNames, Self.nameWords(of: Substring(name)).isSubset(of: greetedNames) {
                return nil
            }
        }

        var result = String(beforeTrimmed)
        if !beforeTrimmed.isEmpty, !startsLine {
            result += "\n\n"
        }
        result += Self.capitalizingFirstLetter(of: closing)
        if kind.takesComma { result += "," }
        if !name.isEmpty {
            result += "\n" + name
        }
        return result
    }

    /// The lowercased words of a name or a list of addresses, without conjunctions.
    private static func nameWords(of names: Substring) -> Set<String> {
        Set(names.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !conjunctions.contains($0) })
    }

    /// Whether `name` addresses a group (`everyone`, `zusammen`, `a todos`).
    private static func isGroup(_ name: String) -> Bool {
        let normalized = name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return GreetingCommaRewriter.groupAddresses.contains(normalized)
            || extraGroupAddresses.contains(normalized)
    }

    private static func isSpace(_ character: Character) -> Bool {
        character == " " || character == "\t" || character == "\u{00A0}"
    }

    private static func endsSentence(_ text: Substring) -> Bool {
        var characters = text.reversed().makeIterator()
        guard var last = characters.next() else { return false }
        // `"Done."` or `(see below.)`
        while closingQuotes.contains(last), let previous = characters.next() {
            last = previous
        }
        if sentenceEnds.contains(last) { return true }
        // `See you then 🙂`
        return last.unicodeScalars.contains { $0.properties.isEmojiPresentation }
    }

    // MARK: - Words

    /// Greetings that a name follows, lowercased, as regular expression parts.
    private static let greetingPatterns = [
        // English
        "good[\\t ]+(?:morning|afternoon|evening)", "hello", "hiya", "hi", "hey", "howdy", "dear",
        "morning", "greetings",
        // German
        "guten[\\t ]+(?:morgen|tag|abend)", "hallo", "moin", "servus", "liebe", "lieber", "liebes",
        "sehr[\\t ]+geehrte", "sehr[\\t ]+geehrter",
        // Spanish
        "buen(?:os|as)[\\t ]+(?:días|dias|tardes|noches)", "hola", "estimad[oa]s?", "querid[oa]s?",
        // French
        "bonjour", "bonsoir", "salut", "coucou", "cher", "chère", "chers", "chères",
        // Italian
        "buongiorno", "buonasera", "ciao", "salve", "car[oaie]", "gentil[ei]", "gentilissim[oaie]",
        "egregi[oa]",
    ]

    /// Salutations that need no address.
    private static let completeSalutationPatterns = [
        "to[\\t ]+whom[\\t ]+it[\\t ]+may[\\t ]+concern", "madame,[\\t ]*monsieur",
        "mesdames,[\\t ]*messieurs", "a[\\t ]+quien[\\t ]+corresponda",
    ]

    /// Greetings after which German and Italian letters go on in lowercase.
    private static let lowercaseGreetingPrefixes = [
        "guten", "hallo", "moin", "servus", "liebe", "sehr", "buongiorno", "buonasera", "ciao",
        "salve", "car", "gentil", "egregi",
    ]

    private static let greetingExpression = try? NSRegularExpression(
        pattern: #"^[\t\x{00A0} ]*("# + greetingPatterns.joined(separator: "|")
            + #")(?=[\t\x{00A0} ,])[\t\x{00A0} ]*(?:,[\t\x{00A0} ]*)?"#,
        options: [.caseInsensitive, .anchorsMatchLines]
    )

    private static let completeSalutationExpression = try? NSRegularExpression(
        pattern: #"^[\t\x{00A0} ]*("# + completeSalutationPatterns.joined(separator: "|") + ")",
        options: [.caseInsensitive, .anchorsMatchLines]
    )

    /// Group addresses in Spanish, French and Italian, and other addresses that
    /// `GreetingCommaRewriter` does not know.
    private static let extraGroupAddresses = [
        "a todos", "todos", "a todas", "todas", "chicos", "chicas", "equipo", "señores",
        "à tous", "tous", "à toutes", "tout le monde", "l'équipe", "l’équipe",
        "a tutti", "tutti", "ragazzi", "signori", "sir/madam",
    ]

    /// Words that join addresses (`Anna and Tom`, `Damen und Herren`, `Sir or Madam`).
    private static let conjunctions: Set<String> = [
        "and", "&", "or", "und", "oder", "y", "o", "et", "ou", "e",
    ]

    private static let greetingPunctuation: Set<Character> = [",", "!", ".", ":"]
    private static let closingPunctuation: Set<Character> = [",", ".", ":", "-", "–", "—"]
    private static let sentenceEnds: Set<Character> = [".", "!", "?", "…"]
    private static let closingQuotes: Set<Character> = ["\"", "'", "”", "’", "»", ")"]

    /// The most words a list of addresses after a greeting can have.
    private static let maximumListWords = 16

    private enum ClosingStrength {
        /// Only ever closes a message: Best regards, Viele Grüße.
        case strong
        /// Also thanks or addresses someone: Thanks, Cheers, Danke.
        case thanks
    }

    private struct ClosingKind {
        let strength: ClosingStrength
        /// German writes no comma after a closing.
        let takesComma: Bool
    }

    /// Closings as regular expression parts, lowercased.
    private static let closings: [(pattern: String, strength: ClosingStrength, takesComma: Bool)] = {
        let grüße = "gr(?:ü|ue)(?:ß|ss)en?"
        let gruß = "gru(?:ß|ss)"
        let english: [(String, ClosingStrength)] = [
            ("best regards", .strong), ("kind regards", .strong), ("kindest regards", .strong),
            ("warm regards", .strong), ("warmest regards", .strong), ("many regards", .strong),
            ("with best regards", .strong), ("with kind regards", .strong), ("regards", .strong),
            ("best wishes", .strong), ("warm wishes", .strong), ("yours sincerely", .strong),
            ("sincerely yours", .strong), ("sincerely", .strong), ("yours truly", .strong),
            ("yours faithfully", .strong), ("respectfully", .strong),
            ("thanks", .thanks), ("thank you", .thanks), ("many thanks", .thanks),
            ("thanks again", .thanks), ("thanks so much", .thanks), ("thank you so much", .thanks),
            ("thanks in advance", .thanks), ("cheers", .thanks), ("best", .thanks),
            ("all the best", .thanks), ("take care", .thanks), ("talk soon", .thanks),
            ("speak soon", .thanks), ("see you", .thanks), ("love", .thanks),
        ]
        let german: [(String, ClosingStrength)] = [
            ("viele \(grüße)", .strong), ("liebe \(grüße)", .strong), ("beste \(grüße)", .strong),
            ("herzliche \(grüße)", .strong), ("freundliche \(grüße)", .strong),
            ("schöne \(grüße)", .strong), ("sonnige \(grüße)", .strong),
            ("viele liebe \(grüße)", .strong), ("ganz liebe \(grüße)", .strong),
            ("mit freundlichen \(grüße)", .strong), ("mit besten \(grüße)", .strong),
            ("mit herzlichen \(grüße)", .strong), ("mit lieben \(grüße)", .strong),
            ("mit vielen \(grüße)", .strong), ("lieben \(gruß)", .strong),
            ("viele \(gruß)e", .strong), ("\(grüße)", .strong), ("\(gruß)", .strong),
            ("herzlichst", .strong),
            ("danke", .thanks), ("vielen dank", .thanks), ("danke dir", .thanks),
            ("danke euch", .thanks), ("danke schön", .thanks), ("dankeschön", .thanks),
            ("bis bald", .thanks), ("bis dann", .thanks), ("tschüss", .thanks),
        ]
        let others: [(String, ClosingStrength)] = [
            // Spanish
            ("saludos", .strong), ("un saludo", .strong), ("saludos cordiales", .strong),
            ("un cordial saludo", .strong), ("muchos saludos", .strong), ("atentamente", .strong),
            ("un abrazo", .strong), ("un fuerte abrazo", .strong),
            ("gracias", .thanks), ("muchas gracias", .thanks), ("hasta pronto", .thanks),
            ("besos", .thanks),
            // French
            ("cordialement", .strong), ("bien cordialement", .strong), ("bien à vous", .strong),
            ("sincères salutations", .strong), ("meilleures salutations", .strong),
            ("salutations", .strong), ("amitiés", .strong), ("amicalement", .strong),
            ("bien amicalement", .strong),
            ("merci", .thanks), ("merci beaucoup", .thanks), ("à bientôt", .thanks),
            ("bises", .thanks), ("bisous", .thanks),
            // Italian
            ("cordiali saluti", .strong), ("distinti saluti", .strong), ("saluti", .strong),
            ("un saluto", .strong), ("un caro saluto", .strong), ("tanti saluti", .strong),
            ("saluti cordiali", .strong), ("cordialmente", .strong), ("un abbraccio", .strong),
            ("grazie", .thanks), ("grazie mille", .thanks), ("a presto", .thanks),
            ("ciao", .thanks), ("baci", .thanks),
        ]
        func spaced(_ phrase: String) -> String {
            phrase.replacingOccurrences(of: " ", with: "[\\t\\x{00A0} ]+")
        }
        return english.map { (spaced($0.0), $0.1, true) }
            + german.map { (spaced($0.0), $0.1, false) }
            + others.map { (spaced($0.0), $0.1, true) }
    }()

    /// Longer closings first, so `Viele liebe Grüße` wins over `Viele`.
    private static let closingExpression = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])(?:"#
            + closings.map(\.pattern).sorted { $0.count > $1.count }.joined(separator: "|")
            + #")(?![\p{L}\p{N}])"#,
        options: [.caseInsensitive]
    )

    /// One expression per closing, to look up what was matched.
    private static let closingMatchers: [(NSRegularExpression, ClosingKind)] = closings.compactMap { closing in
        guard let expression = try? NSRegularExpression(
            pattern: "^(?:\(closing.pattern))$",
            options: [.caseInsensitive]
        ) else { return nil }
        return (expression, ClosingKind(strength: closing.strength, takesComma: closing.takesComma))
    }

    private static func closingKind(of closing: String) -> ClosingKind {
        let range = NSRange(closing.startIndex..., in: closing)
        for (expression, kind) in closingMatchers where expression.firstMatch(in: closing, range: range) != nil {
            return kind
        }
        return ClosingKind(strength: .strong, takesComma: true)
    }

    private func startsWithClosing(_ line: Substring) -> Bool {
        guard let expression = Self.closingExpression else { return false }
        let text = String(line.prefix(while: { !$0.isNewline }))
        guard let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return false
        }
        return match.range.location == 0 && Self.closingKind(of: (text as NSString).substring(with: match.range))
            .strength == .strong
    }

    /// A German or Italian greeting keeps the lowercase, whatever the dictation language. After
    /// a greeting such as `Hi`, which German uses too, the language decides.
    private static func capitalizesAfterGreeting(language: String?, greeting: String) -> Bool {
        if lowercaseGreetingPrefixes.contains(where: { greeting.hasPrefix($0) }) {
            return false
        }
        guard let language = language?.lowercased() else { return true }
        return !(language.hasPrefix("de") || language.hasPrefix("it"))
    }

    /// `thanks for …` → `Thanks for …`, `¿qué tal?` → `¿Qué tal?`. A word with a capital
    /// inside (`iPhone`) stays.
    private static func capitalizingFirstWord(of text: String) -> String {
        guard let letterIndex = text.firstIndex(where: { !"¿¡\"“„«'‘(".contains($0) }),
              text[letterIndex].isLowercase else { return text }
        let word = text[letterIndex...].prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" })
        guard !word.contains(where: \.isUppercase) else { return text }
        return text[..<letterIndex] + text[letterIndex].uppercased() + text[text.index(after: letterIndex)...]
    }

    private static func capitalizingFirstLetter(of text: String) -> String {
        guard let first = text.first, first.isLowercase else { return text }
        return first.uppercased() + text.dropFirst()
    }
}
