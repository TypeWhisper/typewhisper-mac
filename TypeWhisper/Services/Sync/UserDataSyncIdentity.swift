import Foundation

enum UserDataSyncIdentity {
    static let regexCorrectionPrefix = "dictionary:correction:regex:"

    static func dictionaryItemID(entryType: UserDataSyncDictionaryEntryType, original: String, isRegex: Bool = false) -> String {
        if entryType == .correction, isRegex {
            // Pattern bytes are significant: \d and \D, accents, and surrounding spaces
            // must not collapse even when the expression matches case-insensitively.
            return regexCorrectionPrefix + encodedKey(original)
        }
        return "dictionary:\(entryType.rawValue):\(encodedKey(normalizedKey(original)))"
    }

    static func dictionaryItemID(entryType: DictionaryEntryType, original: String, isRegex: Bool = false) -> String {
        dictionaryItemID(entryType: UserDataSyncDictionaryEntryType(entryType), original: original, isRegex: isRegex)
    }

    static func snippetItemID(trigger: String) -> String {
        "snippet:\(encodedKey(normalizedKey(trigger)))"
    }

    static func historyItemID(recordID: UUID) -> String {
        "history:\(recordID.uuidString.lowercased())"
    }

    static func historyRecordID(from itemID: String) -> UUID? {
        guard itemID.hasPrefix("history:") else { return nil }
        return UUID(uuidString: String(itemID.dropFirst("history:".count)))
    }

    static func historyStateKey(
        itemID: String,
        component: UserDataSyncHistoryComponent
    ) -> String {
        "\(itemID)#\(component.rawValue)"
    }

    static func normalizedKey(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    private static func encodedKey(_ value: String) -> String {
        Data(value.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension UserDataSyncDictionaryEntryType {
    init(_ type: DictionaryEntryType) {
        switch type {
        case .term:
            self = .term
        case .correction:
            self = .correction
        }
    }
}

extension DictionaryEntryType {
    init(_ type: UserDataSyncDictionaryEntryType) {
        switch type {
        case .term:
            self = .term
        case .correction:
            self = .correction
        }
    }
}

/// Local items by sync item ID, built once per batch of sync mutations. Deriving an ID folds
/// and encodes the key, so finding each mutation's item by deriving the ID of every local item
/// grew with items times mutations (#2072). Callers keep the index in step with the items they
/// insert, change or delete during the batch.
struct UserDataSyncItemIndex<Item: AnyObject> {
    private var itemsByID: [String: [(order: Int, item: Item)]] = [:]
    private var nextOrder = 0
    private let itemID: (Item) -> String

    init(_ items: [Item], itemID: @escaping (Item) -> String) {
        self.itemID = itemID
        for item in items { insert(item) }
    }

    /// The first item with this ID in the order of the local list. Inserted items come last.
    func first(withID id: String, where predicate: (Item) -> Bool = { _ in true }) -> Item? {
        itemsByID[id]?.first { predicate($0.item) }?.item
    }

    mutating func insert(_ item: Item) {
        itemsByID[itemID(item), default: []].append((nextOrder, item))
        nextOrder += 1
    }

    /// Call it before the item is deleted, while its properties still give its ID.
    mutating func remove(_ item: Item) {
        let id = itemID(item)
        itemsByID[id]?.removeAll { $0.item === item }
        if itemsByID[id]?.isEmpty == true { itemsByID[id] = nil }
    }

    /// Files a changed item under its current ID and keeps its place in the order.
    mutating func reindex(_ item: Item, previousID: String) {
        let currentID = itemID(item)
        guard currentID != previousID else { return }
        guard let position = itemsByID[previousID]?.firstIndex(where: { $0.item === item }),
              let entry = itemsByID[previousID]?.remove(at: position) else {
            insert(item)
            return
        }
        if itemsByID[previousID]?.isEmpty == true { itemsByID[previousID] = nil }
        var items = itemsByID[currentID, default: []]
        items.insert(entry, at: items.firstIndex { $0.order > entry.order } ?? items.endIndex)
        itemsByID[currentID] = items
    }
}
