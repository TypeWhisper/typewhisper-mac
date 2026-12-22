import Foundation

struct PunctuationRuleSet: Codable, Hashable {
    let language: String
    let rules: [PunctuationReplacementRule]
    let verificationScenarios: [PunctuationVerificationScenario]
    /// Marks that take a space before them, as `? ! : ;` do in French. A dictated mark gets a
    /// no-break space, and a space the engine already wrote before one stays.
    var spacedMarks: String? = nil
    /// Set when a dictated mark replaces the comma or period an engine wrote next to the command,
    /// as in "demain point d'interrogation.".
    var absorbsAdjacentMarks: Bool? = nil
}

struct PunctuationReplacementRule: Codable, Hashable {
    let phrase: String
    let replacement: String
    let category: PunctuationRuleCategory
    /// Set when the replacement must attach to the next (opening) or previous (closing) word.
    /// Needed for characters such as `"` that are the same on both sides of a quote.
    var spacing: PunctuationRuleSpacing? = nil
    /// Contexts in which the phrase is an ordinary word and stays as it is.
    var exceptions: PunctuationRuleExceptions? = nil
}

/// Entries are lowercased words or word sequences with straight apostrophes.
struct PunctuationRuleExceptions: Codable, Hashable {
    /// Words directly before the phrase, such as `un` in "un point".
    var after: [String]? = nil
    /// Words directly after the phrase, such as `de` in "point de vue".
    var before: [String]? = nil
    /// Number words. Between two of them, or between digits, the phrase is a decimal separator.
    var betweenNumbers: [String]? = nil
    /// Keeps a phrase that begins the text or follows punctuation, unless it stands alone.
    var atClauseStart: Bool? = nil
}

enum PunctuationRuleSpacing: String, Codable, Hashable {
    case opening
    case closing
}

enum PunctuationRuleCategory: String, Codable, Hashable {
    case punctuation
    case brackets
    case quotes
    case structural
}

struct PunctuationVerificationScenario: Codable, Hashable {
    let spoken: String
    let expected: String
}
