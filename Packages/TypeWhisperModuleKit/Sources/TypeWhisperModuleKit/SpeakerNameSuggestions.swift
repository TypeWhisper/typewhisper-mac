import Foundation

/// Name suggestions for the speakers of a History record. The app shows them
/// where the user names a speaker, apart from the names it recognizes by
/// voice, and takes a suggestion's name over when the user clicks it. Since
/// ModuleKit 2.4.
public struct ModuleSpeakerNameSuggestionSource: Identifiable, Sendable {
    public let id: String
    /// The suggestions for one speaker of a record, best first. The app asks
    /// on the main actor each time it shows the speaker, so this returns
    /// quickly, from what the module already knows.
    public let suggestions: @MainActor @Sendable (_ recordID: UUID, _ speakerID: String) -> [ModuleSpeakerNameSuggestion]

    public init(
        id: String,
        suggestions: @escaping @MainActor @Sendable (_ recordID: UUID, _ speakerID: String) -> [ModuleSpeakerNameSuggestion]
    ) {
        self.id = id
        self.suggestions = suggestions
    }
}

/// A name the user can give a speaker with one click.
public struct ModuleSpeakerNameSuggestion: Hashable, Sendable {
    /// The name the speaker gets.
    public var name: String
    /// Says where the name comes from and includes it, such as "Shown in the call: Maya".
    public var label: String
    /// A second, smaller line, nil for none.
    public var detail: String?
    /// An SF Symbol shown before the label.
    public var systemImage: String

    public init(name: String, label: String, detail: String? = nil, systemImage: String) {
        self.name = name
        self.label = label
        self.detail = detail
        self.systemImage = systemImage
    }
}
