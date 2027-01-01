import Foundation

/// The part of Auto Polish that needs no language model. It removes filler words before the model
/// sees the dictation, checks the answer, and lays out the text afterwards:
///
/// 1. `prepared(_:language:)`: filler words and stutters.
/// 2. The model, if there is one and the dictation is long enough for it.
/// 3. `finished(answer:prepared:...)`: the answer if it passes `CleanupAnswerCheck`, otherwise the
///    prepared text. Then greeting commas, greeting and sign-off lines, and paragraphs.
///
/// The layout runs last because models drop line breaks. Without a model, step 3 works on the
/// prepared text, so a dictation reads the same way whether or not the model was available.
struct PolishTextRules {
    struct Layout: Equatable, Sendable {
        /// Off in chats, terminals and code editors, where a line break sends a message or runs a
        /// command (`GreetingLineBreaker.applies(bundleIdentifier:url:terminalBundleIdentifiers:)`).
        var allowsLineBreaks = true
        var removesGreetingCommas = true
        var breaksGreetingLines = true
        var breaksParagraphs = false
    }

    struct Result: Equatable, Sendable {
        let text: String
        /// Why the model's answer was not used. Empty if it was, or if there was no answer.
        let findings: [CleanupAnswerCheck.Finding]
    }

    private let answerCheck: CleanupAnswerCheck
    private let greetingCommas: GreetingCommaRewriter
    private let greetingLines: GreetingLineBreaker
    private let terms: [String]
    private let fillerWords: [String]

    /// - Parameter terms: The enabled dictionary terms. They count as names in greetings, and the
    ///   model must not change or add them.
    init(
        answerCheck: CleanupAnswerCheck,
        terms: [String] = [],
        fillerWords: [String] = FillerWordCleaner.defaultFillerWords
    ) {
        self.answerCheck = answerCheck
        self.terms = terms
        self.fillerWords = fillerWords
        greetingCommas = GreetingCommaRewriter(names: terms)
        greetingLines = GreetingLineBreaker(names: terms)
    }

    /// The dictation without filler words and stutters, for the model.
    func prepared(_ dictation: String, language: String? = nil) -> String {
        FillerWordCleaner.collapseStutters(
            in: FillerWordCleaner.removeFillerWords(from: dictation, words: fillerWords, language: language),
            language: language
        )
    }

    /// The text to insert after a cleanup.
    ///
    /// - Parameters:
    ///   - answer: The model's answer, or nil without a model or after an error.
    ///   - prepared: The text the model was given, from `prepared(_:language:)`.
    ///   - references: Texts the model saw besides the dictation, such as examples.
    func finished(
        answer: String?,
        prepared: String,
        language: String? = nil,
        references: [String] = [],
        layout: Layout = Layout()
    ) -> Result {
        guard let answer = answer.map({ Self.withoutModelArtifacts($0, dictation: prepared) }), !answer.isEmpty else {
            return Result(text: laidOut(prepared, language: language, layout: layout), findings: [])
        }
        let findings = answerCheck.findings(
            answer: answer,
            dictation: prepared,
            terms: terms,
            references: references,
            language: language
        )
        guard findings.isEmpty else {
            return Result(text: laidOut(prepared, language: language, layout: layout), findings: findings)
        }
        // The model may set paragraphs of its own, also where a line break does harm.
        let text = layout.allowsLineBreaks || prepared.contains(where: \.isNewline)
            ? answer
            : answer.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        return Result(text: laidOut(text, language: language, layout: layout), findings: [])
    }

    private func laidOut(_ text: String, language: String?, layout: Layout) -> String {
        var text = text
        if layout.removesGreetingCommas { text = greetingCommas.rewrite(text) }
        guard layout.allowsLineBreaks else { return text }
        if layout.breaksGreetingLines { text = greetingLines.rewrite(text, language: language) }
        if layout.breaksParagraphs { text = ParagraphBreaker.rewrite(text) }
        return text
    }

    /// Gemma writes `\$6,500` as if the text were Markdown with formulas.
    static func withoutModelArtifacts(_ answer: String, dictation: String) -> String {
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        return dictation.contains("\\") ? answer : answer.replacingOccurrences(of: "\\$", with: "$")
    }
}
