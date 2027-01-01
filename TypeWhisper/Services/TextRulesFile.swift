import Foundation

/// The files in `Resources/TextRules`: rules and limits that the TypeWhisper apps on different
/// platforms share. This repository holds the originals. Other apps copy them unchanged, together
/// with the cases in `TypeWhisperTests/Fixtures/TextRules`, and check the checksums in their tests.
enum TextRulesFile: String, CaseIterable {
    case spokenCommands = "spoken-commands"
    case answerCheck = "answer-check"
    case polishInstructions = "polish-instructions"

    /// The version of the file format this app reads. It changes when an old app would
    /// misread a new file, not with every new rule.
    static let supportedFormat = 1

    enum LoadError: Error, Equatable {
        case missing(String)
        case unsupportedFormat(Int)
    }

    func load<Rules: Decodable>(_ type: Rules.Type = Rules.self, bundle: Bundle = .main) throws -> Rules {
        guard let url = bundle.url(forResource: rawValue, withExtension: "json") else {
            throw LoadError.missing(rawValue)
        }
        return try Self.decode(type, from: Data(contentsOf: url))
    }

    static func decode<Rules: Decodable>(_ type: Rules.Type = Rules.self, from data: Data) throws -> Rules {
        let format = try JSONDecoder().decode(Header.self, from: data).format
        guard format == supportedFormat else { throw LoadError.unsupportedFormat(format) }
        return try JSONDecoder().decode(type, from: data)
    }

    private struct Header: Decodable {
        let format: Int
    }
}
