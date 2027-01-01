import Foundation

/// Finds a request someone says before the text itself: `Make it shorter. We left at eleven ...`.
/// It works on a fixed list of openings, without a language model, so nothing leaves the Mac.
///
/// A request in a sentence of its own runs (`.run`). With only a comma after it, or when the text
/// after it could just as well explain the sentence (`Make it formal. That is what she wants.`),
/// the app may offer it but must insert everything as spoken (`.ask`). Everything else is text.
///
/// The openings and patterns are in `Resources/TextRules/spoken-commands.json`, with cases in
/// `Fixtures/TextRules/spoken-commands-cases.json`. The parser has to see the transcript before
/// any other rule changes it, because the punctuation after the request decides.
struct SpokenCommandParser {
    struct Match: Equatable, Sendable {
        let action: PolishTask
        /// The request as spoken, without the punctuation after it.
        let command: String
        /// The text after the request.
        let text: String
    }

    enum Decision: Equatable, Sendable {
        case run(Match)
        case ask(Match)
        case text
    }

    private let rules: Rules
    private let commands: [(action: String, expression: NSRegularExpression)]
    private let rejectedCommand: NSRegularExpression
    private let leadingFiller: NSRegularExpression
    private let politeWords: NSRegularExpression
    private let boundary: NSRegularExpression
    private let word: NSRegularExpression
    private let questionCommand: NSRegularExpression
    private let continuation: NSRegularExpression
    private let message: NSRegularExpression
    private let news: NSRegularExpression
    private let aboutLanguage: NSRegularExpression
    private let greetingAfterBareLanguage: NSRegularExpression

    init(bundle: Bundle = .main) throws {
        try self.init(rules: TextRulesFile.spokenCommands.load(bundle: bundle))
    }

    init(rules: Rules) throws {
        self.rules = rules
        commands = try rules.commands.map { command in
            (command.action, try NSRegularExpression(pattern: "^(?:\(command.pattern))$"))
        }
        rejectedCommand = try NSRegularExpression(pattern: rules.rejectedCommand)
        leadingFiller = try NSRegularExpression(pattern: rules.leadingFiller)
        politeWords = try NSRegularExpression(pattern: rules.politeWords)
        boundary = try NSRegularExpression(pattern: rules.boundary)
        word = try NSRegularExpression(pattern: rules.word)
        questionCommand = try NSRegularExpression(pattern: rules.questionCommand)
        continuation = try NSRegularExpression(pattern: rules.continuation)
        message = try NSRegularExpression(pattern: rules.message)
        news = try NSRegularExpression(pattern: rules.news)
        aboutLanguage = try NSRegularExpression(pattern: rules.aboutLanguage)
        greetingAfterBareLanguage = try NSRegularExpression(pattern: rules.greetingAfterBareLanguage)
    }

    func parse(_ transcript: String) -> Decision {
        let source = transcript as NSString
        guard let (action, boundary) = opening(of: source) else { return .text }

        let text = source.substring(from: NSMaxRange(boundary)).drop(while: \.isWhitespace)
        let analyzed = Self.normalized(String((String(text) as NSString).prefix(rules.limits.analyzedLength)))
        let wordCount = word.numberOfMatches(in: analyzed, range: Self.fullRange(of: analyzed))
        let mark = source.substring(with: boundary)
        guard wordCount >= rules.limits.minimumWords,
              Self.endsSentence(mark) || !matches(continuation, analyzed) else {
            return .text
        }

        let command = source.substring(to: boundary.location).trimmingCharacters(in: .whitespacesAndNewlines)
        let match = Match(action: action, command: command, text: String(text))
        guard Self.runMarks.contains(mark),
              isDictation(analyzed, wordCount: wordCount, after: action),
              rules.languages[Self.normalized(command)] == nil || matches(greetingAfterBareLanguage, analyzed) else {
            return .ask(match)
        }
        return .run(match)
    }

    // MARK: - Finding the request

    /// A request is only cut from the dictation where a sentence clearly ends.
    private static let runMarks: Set<String> = [".", ":", "\n"]

    /// `!` and `?` end a sentence too, but a request with one of them is only offered.
    private static func endsSentence(_ mark: String) -> Bool {
        runMarks.contains(mark) || mark == "!" || mark == "?"
    }

    /// The last request the dictation opens with and the punctuation mark after it.
    private func opening(of source: NSString) -> (action: PolishTask, boundary: NSRange)? {
        var found: (action: PolishTask, boundary: NSRange)?
        let searched = NSRange(location: 0, length: min(rules.limits.searchLength, source.length))
        for match in boundary.matches(in: source as String, range: searched) {
            let mark = source.substring(with: match.range)
            let prefix = Self.normalized(source.substring(to: match.range.location))
            let action = action(for: prefix)
            if let action, mark != "?" || matches(questionCommand, prefix) {
                found = (action, match.range)
            }
            // `Um. Make it shorter.` starts with a filler that got a sentence of its own.
            if Self.endsSentence(mark), !(mark == "." && isFiller(prefix + ". ")) {
                break
            }
            if action == nil, let found {
                let start = NSMaxRange(found.boundary)
                let between = source.substring(with: NSRange(location: start, length: match.range.location - start))
                if !rules.politeOnly.contains(Self.normalized(between)) { break }
            }
        }
        return found
    }

    private func action(for prefix: String) -> PolishTask? {
        let command = politeWords.removingMatches(in: leadingFiller.removingMatches(in: prefix))
        guard !matches(rejectedCommand, command) else { return nil }
        for (name, expression) in commands {
            guard let match = expression.firstMatch(in: command, range: Self.fullRange(of: command)) else { continue }
            switch name {
            case "formal": return .formal
            case "casual": return .casual
            case "shorter": return .shorter
            case "summary": return .summary
            case "translate":
                guard let range = Range(match.range(withName: "lang"), in: command),
                      let language = rules.languages[String(command[range])] else { return nil }
                return .translate(language: language)
            default: return nil
            }
        }
        return nil
    }

    private func isFiller(_ text: String) -> Bool {
        let range = Self.fullRange(of: text)
        return leadingFiller.firstMatch(in: text, range: range)?.range == range
    }

    // MARK: - Request or part of the dictation

    /// Whether the text after a request reads like the dictation it is about, not like the
    /// reason for it.
    private func isDictation(_ text: String, wordCount: Int, after action: PolishTask) -> Bool {
        switch action {
        case .shorter, .summary:
            // Only a longer text has something to shorten.
            let isLong = wordCount >= rules.limits.minimumWordsToShorten
                || (wordCount >= rules.limits.minimumWordsToShortenMessage && matches(message, text))
            return isLong && !matches(continuation, text)
        case .translate:
            // `The version for our guests is in English` talks about the translation.
            guard !matches(aboutLanguage, text) else { return false }
            return matches(news, text) || matches(message, text)
        case .formal, .casual, .cleanUp:
            return matches(message, text)
        }
    }

    // MARK: - Text

    private func matches(_ expression: NSRegularExpression, _ text: String) -> Bool {
        expression.firstMatch(in: text, range: Self.fullRange(of: text)) != nil
    }

    private static func fullRange(of text: String) -> NSRange {
        NSRange(location: 0, length: (text as NSString).length)
    }

    private static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }
}

extension SpokenCommandParser {
    /// The contents of `spoken-commands.json`.
    struct Rules: Decodable, Sendable {
        struct Command: Decodable, Sendable {
            let action: String
            let pattern: String
        }

        /// Lengths in UTF-16 units, which every platform counts the same way.
        struct Limits: Decodable, Sendable {
            let searchLength: Int
            let analyzedLength: Int
            let minimumWords: Int
            let minimumWordsToShorten: Int
            let minimumWordsToShortenMessage: Int
        }

        let version: Int
        let limits: Limits
        let languages: [String: String]
        let commands: [Command]
        let rejectedCommand: String
        let leadingFiller: String
        let politeWords: String
        let politeOnly: [String]
        let boundary: String
        let word: String
        let questionCommand: String
        let continuation: String
        let message: String
        let news: String
        let aboutLanguage: String
        let greetingAfterBareLanguage: String
    }
}

private extension NSRegularExpression {
    func removingMatches(in text: String) -> String {
        stringByReplacingMatches(
            in: text,
            range: NSRange(location: 0, length: (text as NSString).length),
            withTemplate: ""
        )
    }
}

private extension NSString {
    func prefix(_ length: Int) -> String {
        guard self.length > length else { return self as String }
        return substring(to: rangeOfComposedCharacterSequence(at: length).location)
    }
}
