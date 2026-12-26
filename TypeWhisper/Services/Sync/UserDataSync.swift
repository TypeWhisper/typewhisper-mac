import Foundation

struct PaidEntitlements: Sendable, Equatable {
    let canUseCloudFolderSync: Bool

    init(canUseCloudFolderSync: Bool = false) {
        self.canUseCloudFolderSync = canUseCloudFolderSync
    }
}

enum UserDataSyncCollection: String, Codable, Sendable {
    case dictionary
    case snippets
    case history
}

enum UserDataSyncDictionaryEntryType: String, Codable, Sendable {
    case term
    case correction
}

/// The dates that decide which change of an item wins on every device.
enum UserDataSyncDate {
    /// How far ahead of this Mac's clock the date of an item here may be. Other devices hold its
    /// file back until shortly before that date.
    private static let maximumLead: TimeInterval = 24 * 60 * 60

    /// Whether an item here can only have this date because a clock was wrong. The date then does
    /// not count: any change from the folder replaces the item, and a change made here gets the
    /// current time.
    static func isTooFarAhead(_ date: Date, of now: Date = Date()) -> Bool {
        date.timeIntervalSince(now) > maximumLead
    }

    /// The date if it counts. Sent along with an edit, one too far ahead would hold that edit back.
    static func valid(_ date: Date?, now: Date = Date()) -> Date? {
        date.flatMap { isTooFarAhead($0, of: now) ? nil : $0 }
    }

    /// Which of two dates is the later one in the sync files. They keep milliseconds and round the
    /// rest, so what was changed here is dated up to half a millisecond apart from its own file.
    /// Whenever such a date meets one from a file, only this tells whether both are the same, and
    /// with the same date it is up to other rules which change wins on every device.
    static func order(_ first: Date, _ second: Date) -> ComparisonResult {
        let difference = first.timeIntervalSince(second)
        guard abs(difference) < 0.002 else { return difference < 0 ? .orderedAscending : .orderedDescending }
        // The same rounding as in the files. As text, these dates sort by time.
        let formatters = CloudFolderSyncDateFormatters.shared
        let (first, second) = (formatters.string(from: first), formatters.string(from: second))
        return first == second ? .orderedSame : first < second ? .orderedAscending : .orderedDescending
    }

    /// The date for a change or a deletion made here of something last dated `previous`. That
    /// date can be ahead, because the clock of another device is or because this Mac's clock was.
    /// The change must be newer even then, or every other device ignores it.
    static func ofChange(after previous: Date, now: Date = Date()) -> Date {
        ofChange(after: previous, milliseconds: 1, now: now)
    }

    /// The same for a dictionary entry or a snippet. The millisecond in between is for a deletion
    /// that has the date of an edit and is sent again right after it: a later change still wins.
    static func ofEntryChange(after previous: Date, now: Date = Date()) -> Date {
        ofChange(after: previous, milliseconds: 2, now: now)
    }

    private static func ofChange(after previous: Date, milliseconds: Double, now: Date) -> Date {
        guard previous.timeIntervalSince(now) >= -(milliseconds + 1) / 1_000,
              !isTooFarAhead(previous, of: now) else { return now }
        return max(now, rightAfter(previous, milliseconds: milliseconds))
    }

    /// That many milliseconds later, exactly as every device reads it back from its files.
    static func rightAfter(_ date: Date, milliseconds: Double = 1) -> Date {
        let next = date.addingTimeInterval(milliseconds / 1_000)
        return CloudFolderSyncDateFormatters.shared.date(
            from: CloudFolderSyncDateFormatters.shared.string(from: next)
        ) ?? next
    }
}

struct UserDataSyncDictionaryEntry: Codable, Equatable, Sendable {
    let entryType: UserDataSyncDictionaryEntryType
    let original: String
    let replacement: String?
    let caseSensitive: Bool
    let isEnabled: Bool
    let isRegex: Bool
    let isRegexFieldPresent: Bool
    let source: DictionaryEntrySource?
    let ctcMinSimilarity: Float?
    let ctcMinSimilarityFieldPresent: Bool
    let createdAt: Date
    var updatedAt: Date

    var isRegexPatternSupported: Bool {
        !isRegex || (try? NSRegularExpression(pattern: original, options: caseSensitive ? [] : [.caseInsensitive])) != nil
    }

    init(
        entryType: UserDataSyncDictionaryEntryType,
        original: String,
        replacement: String?,
        caseSensitive: Bool,
        isEnabled: Bool,
        isRegex: Bool = false,
        isRegexFieldPresent: Bool? = nil,
        source: DictionaryEntrySource? = nil,
        ctcMinSimilarity: Float? = nil,
        ctcMinSimilarityFieldPresent: Bool? = nil,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.entryType = entryType
        self.original = original
        self.replacement = replacement
        self.caseSensitive = caseSensitive
        self.isEnabled = isEnabled
        self.isRegex = entryType == .correction && isRegex
        self.isRegexFieldPresent = entryType == .correction && (isRegexFieldPresent ?? true)
        self.source = source
        self.ctcMinSimilarity = entryType == .term
            ? Self.normalizedCtcMinSimilarity(ctcMinSimilarity)
            : nil
        self.ctcMinSimilarityFieldPresent = entryType == .term
            ? (ctcMinSimilarityFieldPresent ?? true)
            : false
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case entryType
        case original
        case replacement
        case caseSensitive
        case isEnabled
        case isRegex
        case source
        case ctcMinSimilarity
        case createdAt
        case updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entryType = try container.decode(UserDataSyncDictionaryEntryType.self, forKey: .entryType)
        original = try container.decode(String.self, forKey: .original)
        replacement = try container.decodeIfPresent(String.self, forKey: .replacement)
        caseSensitive = try container.decode(Bool.self, forKey: .caseSensitive)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        let decodedIsRegex = try container.decodeIfPresent(Bool.self, forKey: .isRegex) ?? false
        isRegex = entryType == .correction && decodedIsRegex
        isRegexFieldPresent = entryType == .correction && container.contains(.isRegex)
        let sourceRawValue = try container.decodeIfPresent(String.self, forKey: .source)
        source = sourceRawValue.flatMap(DictionaryEntrySource.init(rawValue:))
        ctcMinSimilarityFieldPresent =
            entryType == .term && container.contains(.ctcMinSimilarity)
        ctcMinSimilarity = entryType == .term
            ? Self.normalizedCtcMinSimilarity(
                try container.decodeIfPresent(
                    Float.self,
                    forKey: .ctcMinSimilarity
                )
            )
            : nil
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entryType, forKey: .entryType)
        try container.encode(original, forKey: .original)
        try container.encodeIfPresent(replacement, forKey: .replacement)
        try container.encode(caseSensitive, forKey: .caseSensitive)
        try container.encode(isEnabled, forKey: .isEnabled)
        if isRegexFieldPresent {
            try container.encode(isRegex, forKey: .isRegex)
        }
        try container.encodeIfPresent(source?.rawValue, forKey: .source)
        if entryType == .term {
            try container.encode(ctcMinSimilarity, forKey: .ctcMinSimilarity)
        }
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
    }

    private static func normalizedCtcMinSimilarity(_ value: Float?) -> Float? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 1)
    }

    func preservingRegexMode(_ isRegex: Bool) -> Self {
        Self(
            entryType: entryType, original: original, replacement: replacement,
            caseSensitive: caseSensitive, isEnabled: isEnabled,
            isRegex: isRegex, isRegexFieldPresent: isRegexFieldPresent,
            source: source, ctcMinSimilarity: ctcMinSimilarity,
            ctcMinSimilarityFieldPresent: ctcMinSimilarityFieldPresent,
            createdAt: createdAt, updatedAt: updatedAt
        )
    }

    /// Old macOS versions retained these fields when importing a Windows regex,
    /// but dropped its mode. Edited literals must not be repaired as old copies.
    func isLegacyLiteralCopy(of regex: Self) -> Bool {
        entryType == .correction && !isRegex && regex.isRegex
            && original.utf8.elementsEqual(regex.original.utf8)
            && replacement == regex.replacement && updatedAt == regex.updatedAt
            && caseSensitive == regex.caseSensitive && isEnabled == regex.isEnabled
    }
}

struct UserDataSyncSnippet: Codable, Equatable, Sendable {
    let trigger: String
    let replacement: String
    let caseSensitive: Bool
    let isEnabled: Bool
    let tags: [String]
    let createdAt: Date
    var updatedAt: Date

    init(
        trigger: String,
        replacement: String,
        caseSensitive: Bool,
        isEnabled: Bool,
        tags: [String] = [],
        createdAt: Date,
        updatedAt: Date
    ) {
        self.trigger = trigger
        self.replacement = replacement
        self.caseSensitive = caseSensitive
        self.isEnabled = isEnabled
        self.tags = tags
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case trigger, replacement, caseSensitive, isEnabled, tags, createdAt, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        trigger = try container.decode(String.self, forKey: .trigger)
        replacement = try container.decode(String.self, forKey: .replacement)
        caseSensitive = try container.decode(Bool.self, forKey: .caseSensitive)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    /// Macs before tag support stored received snippets without their tags.
    /// An edited snippet is not such a copy and keeps its own (empty) tags.
    func isTaglessCopy(of synced: Self) -> Bool {
        tags.isEmpty && !synced.tags.isEmpty
            && trigger == synced.trigger && replacement == synced.replacement
            && caseSensitive == synced.caseSensitive && isEnabled == synced.isEnabled
            && updatedAt == synced.updatedAt
    }
}

struct UserDataSyncSnapshot: Codable, Equatable, Sendable {
    let dictionaryEntries: [UserDataSyncDictionaryEntry]
    let snippets: [UserDataSyncSnippet]
    let historyRecords: [UserDataSyncHistoryRecord]
    let deletedHistoryRecords: [UserDataSyncHistoryDeletion]
    /// Records of earlier versions that still lack their text. They are not in `historyRecords`.
    let emptyHistoryRecordIDs: Set<UUID>

    init(
        dictionaryEntries: [UserDataSyncDictionaryEntry] = [],
        snippets: [UserDataSyncSnippet] = [],
        historyRecords: [UserDataSyncHistoryRecord] = [],
        deletedHistoryRecords: [UserDataSyncHistoryDeletion] = [],
        emptyHistoryRecordIDs: Set<UUID> = []
    ) {
        self.dictionaryEntries = dictionaryEntries
        self.snippets = snippets
        self.historyRecords = historyRecords
        self.deletedHistoryRecords = deletedHistoryRecords
        self.emptyHistoryRecordIDs = emptyHistoryRecordIDs
    }

    func limited(toHistoryRecords recordIDs: Set<UUID>) -> UserDataSyncSnapshot {
        UserDataSyncSnapshot(
            dictionaryEntries: dictionaryEntries, snippets: snippets,
            historyRecords: historyRecords.filter { recordIDs.contains($0.content.recordID) }
        )
    }
}

enum UserDataSyncMutation: Equatable, Sendable {
    case upsertDictionary(UserDataSyncDictionaryEntry)
    case restoreLegacyDictionaryRegex(UserDataSyncDictionaryEntry)
    case deleteDictionary(itemID: String)
    case upsertSnippet(UserDataSyncSnippet)
    case restoreSnippetTags(UserDataSyncSnippet)
    case deleteSnippet(itemID: String)
    case upsertHistoryContent(UserDataSyncHistoryContentV1)
    case upsertHistoryInbox(UserDataSyncHistoryInboxV1)
    case upsertHistoryAudio(UserDataSyncHistoryAudioV1)
    case upsertHistoryTranscript(UserDataSyncHistoryTranscriptV1)
    case upsertHistorySpeakers(UserDataSyncHistorySpeakersV1)
    /// Gives parts of a record a later date without changing them.
    case raiseHistoryDates(recordID: UUID, components: Set<UserDataSyncHistoryComponent>, to: Date)
    case deleteHistory(recordID: UUID)

    /// The History record it changes.
    var historyRecordID: UUID? {
        switch self {
        case .upsertHistoryContent(let content): content.recordID
        case .upsertHistoryInbox(let inbox): inbox.recordID
        case .upsertHistoryAudio(let audio): audio.recordID
        case .upsertHistoryTranscript(let transcript): transcript.recordID
        case .upsertHistorySpeakers(let speakers): speakers.recordID
        case .raiseHistoryDates(let recordID, _, _), .deleteHistory(let recordID): recordID
        case .upsertDictionary, .restoreLegacyDictionaryRegex, .deleteDictionary,
             .upsertSnippet, .restoreSnippetTags, .deleteSnippet: nil
        }
    }
}

@MainActor
protocol UserDataSyncStore: AnyObject, Sendable {
    /// Whether History takes part. While it does not, its changes wait in the sync folder.
    var syncsHistory: Bool { get }
    func snapshot() -> UserDataSyncSnapshot
    /// The dictionary, the snippets and only these History records, without reading all of them.
    func snapshot(ofHistoryRecords recordIDs: Set<UUID>) -> UserDataSyncSnapshot
    func apply(_ mutations: [UserDataSyncMutation]) throws
    @discardableResult
    func observeLocalChanges(_ handler: @escaping @MainActor @Sendable () -> Void) -> UUID
    func removeLocalChangeObserver(_ id: UUID)
}
