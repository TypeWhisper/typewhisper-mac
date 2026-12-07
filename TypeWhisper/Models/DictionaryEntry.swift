import Foundation
import SwiftData

enum DictionaryEntryType: String, Codable, CaseIterable {
    case term = "term"
    case correction = "correction"

    var displayName: String {
        switch self {
        case .term: return String(localized: "Term")
        case .correction: return String(localized: "Correction")
        }
    }

    var description: String {
        switch self {
        case .term: return String(localized: "Helps Whisper recognize technical terms")
        case .correction: return String(localized: "Replaces incorrect transcriptions")
        }
    }
}

enum DictionaryEntrySource: String, Codable, CaseIterable, Sendable {
    case manual
    case autoLearned
    /// A term imported from the user's contacts. Synced as `"contacts"`; apps that predate
    /// it read the term as a manual one. Editing the term makes it manual.
    case contacts

    static func source(for rawValue: String?) -> DictionaryEntrySource {
        guard let rawValue else { return .manual }
        return DictionaryEntrySource(rawValue: rawValue) ?? .manual
    }
}

@Model
final class DictionaryEntry {
    var id: UUID
    var entryType: String
    var original: String
    var replacement: String?
    var caseSensitive: Bool
    var isRegex: Bool = false
    var isEnabled: Bool
    var ctcMinSimilarity: Float?
    var createdAt: Date
    var updatedAt: Date?
    var usageCount: Int
    var sourceRawValue: String?

    var type: DictionaryEntryType {
        get { DictionaryEntryType(rawValue: entryType) ?? .term }
        set { entryType = newValue.rawValue }
    }

    var source: DictionaryEntrySource {
        get { DictionaryEntrySource.source(for: sourceRawValue) }
        set { sourceRawValue = newValue.rawValue }
    }

    init(
        id: UUID = UUID(),
        type: DictionaryEntryType,
        original: String,
        replacement: String? = nil,
        caseSensitive: Bool = false,
        isRegex: Bool = false,
        isEnabled: Bool = true,
        ctcMinSimilarity: Float? = nil,
        source: DictionaryEntrySource = .manual,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        usageCount: Int = 0
    ) {
        self.id = id
        self.entryType = type.rawValue
        self.original = original
        self.replacement = replacement
        self.caseSensitive = caseSensitive
        self.isRegex = type == .correction && isRegex
        self.isEnabled = isEnabled
        self.ctcMinSimilarity = type == .term ? ctcMinSimilarity : nil
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.usageCount = usageCount
        self.sourceRawValue = source.rawValue
    }

    var effectiveUpdatedAt: Date {
        updatedAt ?? createdAt
    }

    var displayText: String {
        if type == .correction, let replacement = replacement {
            let displayReplacement = replacement.isEmpty ? "\"\"" : replacement
            return "\(original) → \(displayReplacement)"
        }
        return original
    }
}
