import Foundation

/// What Auto Polish does with a dictation.
enum PolishTask: Hashable, Sendable {
    case cleanUp
    case formal
    case casual
    case shorter
    case summary
    /// The target language as an ISO code, such as `de`.
    case translate(language: String)

    /// How the answer has to be checked.
    var answerCheck: CleanupAnswerCheck.Task {
        switch self {
        case .cleanUp: .cleanUp
        case .formal, .casual, .shorter, .summary: .rewrite
        case .translate: .translate
        }
    }
}

/// The instructions for the language model from `Resources/TextRules/polish-instructions.json`.
struct PolishInstructions: Decodable, Sendable {
    struct Instructions: Decodable, Sendable {
        let cleanUp: String
        let formal: String
        let casual: String
        let shorter: String
        let summary: String
        let translate: String
    }

    let version: Int
    /// Shorter dictations go in without the model. There is nothing to clean up in `See you soon`,
    /// and small models tend to answer it.
    let minimumWords: Int
    let instructions: Instructions
    let inputBoundaryTitle: String
    let inputBoundary: [String]
    let languageNote: String

    static func load(bundle: Bundle = .main) throws -> PolishInstructions {
        try TextRulesFile.polishInstructions.load(bundle: bundle)
    }

    /// The system prompt for `task`. `language` is the dictation's language code, if known.
    func systemPrompt(for task: PolishTask, language: String?) -> String {
        let source = Workflow.languageIdentifier(language)
        var lines: [String]
        var target = source
        switch task {
        case .cleanUp: lines = [instructions.cleanUp]
        case .formal: lines = [instructions.formal]
        case .casual: lines = [instructions.casual]
        case .shorter: lines = [instructions.shorter]
        case .summary: lines = [instructions.summary]
        case .translate(let language):
            let name = Locale(identifier: "en_US").localizedString(forIdentifier: language) ?? language
            lines = [instructions.translate.replacingOccurrences(of: "{language}", with: name)]
            target = language
        }
        lines.append(inputBoundaryTitle)
        lines += inputBoundary
        if let source, let target {
            lines.append(
                languageNote
                    .replacingOccurrences(of: "{source}", with: Workflow.languageHintName(source))
                    .replacingOccurrences(of: "{target}", with: Workflow.languageHintName(target))
            )
        }
        return lines.joined(separator: "\n")
    }
}
