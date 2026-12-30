import Foundation

/// A provider can report success while returning its reasoning or answering a dictated
/// request. A rejected result takes the same fallback path as a failed workflow step.
struct WorkflowOutputCheck: Equatable, Sendable {
    enum Failure: LocalizedError, Equatable {
        case acknowledgement, tooLong, missingAnswer

        var errorDescription: String? {
            switch self {
            case .acknowledgement:
                "The model answered the dictation instead of transforming it."
            case .tooLong:
                "The model returned much more text than the workflow expected."
            case .missingAnswer:
                "The model returned reasoning without a final answer."
            }
        }
    }

    private let template: WorkflowTemplate
    private let preservesLanguage: Bool
    private let html: Bool

    @MainActor
    init(workflow: Workflow, resolvedOutputFormat: String?) {
        template = workflow.template
        preservesLanguage = workflow.languageHintStyle == .outputLanguage
        html = WorkflowOutputFormatResolver.normalized(resolvedOutputFormat ?? workflow.output.format) == "html"
    }

    func checked(_ output: String, input: String) throws -> String {
        let answer = try Self.removingReasoning(from: output, input: input)
        switch template {
        case .cleanedText, .translation, .custom, .dictation:
            break
        case .emailReply, .meetingNotes, .checklist, .json, .summary:
            // These write a new text, so neither its length nor a short reply says anything.
            return answer
        }
        let source = content(input)
        let result = content(answer)
        // The provider chain already confirms intentionally empty answers.
        guard !source.isEmpty, !result.isEmpty else { return answer }

        // Inline commands may ask for an arbitrary expansion. Translations, custom
        // instructions and fine-tuned cleanups can change the language and length.
        if template != .dictation {
            let maximum = preservesLanguage ? source.count * 3 + 100 : source.count * 5 + 300
            // "Explain this term" or "Write a post about this" may turn a few words into pages,
            // so a custom workflow's answer also has to talk about its own prompt.
            guard result.count <= maximum || (template == .custom && !Self.thinksAloud(result, input: source)) else {
                throw Failure.tooLong
            }
        }
        // A custom instruction may explicitly ask for a short reply.
        if template != .custom, source.count >= 40, result.count <= 40 {
            let reply = Self.words(result)
            if Self.acknowledgements.contains(reply.joined(separator: " ")),
               !Self.repeats(reply, in: source),
               !(template == .dictation && Self.hasShortInlineTarget(source)) {
                throw Failure.acknowledgement
            }
        }
        return answer
    }

    private static let acknowledgements: Set<String> = [
        "understood", "ok", "okay", "got it", "sure", "sure thing", "noted",
        "will do", "certainly", "of course", "i understand", "acknowledged"
    ]

    /// Whether an answer discusses the prompt it was given and how to go about it, as models do
    /// that think aloud without `<think>` tags. Words the dictation used itself do not count.
    private static func thinksAloud(_ answer: String, input: String) -> Bool {
        let answer = answer.lowercased()
        let input = input.lowercased()
        func mentions(_ phrases: [String]) -> Bool {
            phrases.contains { answer.contains($0) && !input.contains($0) }
        }
        return mentions([
            "protected vocabulary", "glossary", "dictated text", "the dictation", "source text",
            "workflow instruction", "system prompt", "the prompt", "the user wants", "the user said", "the user asked"
        ]) && mentions([
            "let me ", "let's ", "wait, ", "i should ", "i need to ", "i'll ", "we need to ", "we should ", "final answer"
        ])
    }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    /// The same phrase repeated by the speech engine can legitimately collapse to one.
    private static func repeats(_ reply: [Substring], in source: String) -> Bool {
        let input = words(source)
        return !input.isEmpty && input.count.isMultiple(of: reply.count)
            && input.enumerated().allSatisfy { $0.element == reply[$0.offset % reply.count] }
    }

    /// An inline instruction may be much longer than the message it asks to translate.
    /// Only exempt a short, delimited target, not a long request addressed to a person.
    private static func hasShortInlineTarget(_ source: String) -> Bool {
        guard let separator = source.firstIndex(where: { ":：\n\"“«".contains($0) }) else { return false }
        let instruction = source[..<separator].lowercased()
        let target = source[source.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return !target.isEmpty && target.count <= 24 && words(target).count <= 3
            && ["translate", "write", "rewrite", "übersetz", "schreib", "tradui", "traduce", "переведи", "翻译", "訳し"]
                .contains(where: instruction.contains)
    }

    /// Remove only leading model blocks. A dictation about the literal tag keeps it.
    private static func removingReasoning(from output: String, input: String) throws -> String {
        var rest = output.drop(while: \.isWhitespace)
        guard rest.hasPrefix("<think>"), !input.contains("<think>") else { return output }
        while rest.hasPrefix("<think>") {
            guard let end = rest.range(of: "</think>") else { throw Failure.missingAnswer }
            rest = rest[end.upperBound...].drop(while: \.isWhitespace)
        }
        guard !rest.isEmpty, !rest.contains("</think>") else { throw Failure.missingAnswer }
        return String(rest)
    }

    /// Count text, not markup or entity spelling. Never load an HTML document or
    /// replace the formatted answer with this comparison string.
    private func content(_ text: String) -> String {
        guard html else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return text
            .replacingOccurrences(of: #"</?[A-Za-z][^>]*>"#, with: " ", options: .regularExpression)
            .replacing(#/&#([xX][0-9A-Fa-f]+|[0-9]+);/#) { match in
                let digits = match.1
                let hex = digits.first == "x" || digits.first == "X"
                guard let value = UInt32(digits.dropFirst(hex ? 1 : 0), radix: hex ? 16 : 10),
                      let scalar = Unicode.Scalar(value) else { return String(match.0) }
                return String(scalar)
            }
            .replacingOccurrences(of: #"&[A-Za-z][A-Za-z0-9]+;"#, with: " ", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
