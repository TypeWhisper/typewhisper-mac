import Foundation
import SwiftData
import Combine
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "SnippetService")

@MainActor
final class SnippetService: ObservableObject {
    private var modelContainer: ModelContainer?
    private var modelContext: ModelContext?

    @Published private(set) var snippets: [Snippet] = []
    private var hasDeferredUsageCountChanges = false

    var enabledSnippetsCount: Int {
        snippets.filter { $0.isEnabled }.count
    }

    init(appSupportDirectory: URL = AppConstants.appSupportDirectory) {
        setupModelContainer(appSupportDirectory: appSupportDirectory)
    }

    private func setupModelContainer(appSupportDirectory: URL) {
        guard let (container, context) = try? SwiftDataStoreFactory.create(
            for: [Snippet.self],
            storeName: "snippets",
            in: appSupportDirectory
        ) else { return }

        modelContainer = container
        modelContext = context

        loadSnippets()
    }

    func loadSnippets() {
        guard let context = modelContext else { return }

        do {
            let descriptor = FetchDescriptor<Snippet>(
                sortBy: [SortDescriptor(\.trigger, order: .forward)]
            )
            snippets = try context.fetch(descriptor)
        } catch {
            logger.error("Failed to fetch snippets: \(error.localizedDescription)")
        }
    }

    var appImportSnapshot: [AppVocabularyImport.Existing] {
        snippets.map {
            AppVocabularyImport.Existing(id: $0.id, entry: AppVocabularyImport.Entry(kind: .snippet, original: $0.trigger, replacement: $0.replacement),
                                         caseSensitive: $0.caseSensitive, isEnabled: $0.isEnabled)
        }
    }

    #if DEBUG
    var appImportSaveOverride: (() throws -> Void)?
    #endif

    /// One reviewed destination is committed in one save. A stale review never writes.
    func importReviewedEntries(
        _ entries: [AppVocabularyImport.Entry],
        baseline: [AppVocabularyImport.Existing]
    ) throws -> Bool {
        guard let context = modelContext else { throw AppVocabularyImportError.storageUnavailable }
        loadSnippets()
        guard appImportSnapshot == baseline else { return false }
        guard entries.allSatisfy({ $0.kind == .snippet }) else {
            throw AppVocabularyImportError.invalidFormat
        }
        let review = AppVocabularyImport.review(.init(entries: entries), existing: baseline)
        var inserted: [Snippet] = []
        for row in review where row.outcome == .add {
            let entry = row.entry
            let item = Snippet(trigger: entry.original, replacement: entry.replacement ?? "")
            context.insert(item)
            inserted.append(item)
        }
        do {
            #if DEBUG
            try appImportSaveOverride?()
            #endif
            try context.save()
            loadSnippets()
            return true
        } catch {
            // Preserve unrelated pending changes, including deferred dictation counters.
            for item in inserted { context.delete(item) }
            context.processPendingChanges()
            loadSnippets()
            throw AppVocabularyImportError.storageUnavailable
        }
    }

    func addSnippet(trigger: String, replacement: String, caseSensitive: Bool = false) {
        guard let context = modelContext else { return }

        // Check for duplicate trigger
        if snippets.contains(where: { $0.trigger == trigger }) {
            return
        }

        let now = Date()
        let snippet = Snippet(
            trigger: trigger,
            replacement: replacement,
            caseSensitive: caseSensitive,
            createdAt: now,
            updatedAt: now
        )

        context.insert(snippet)

        do {
            try context.save()
            loadSnippets()
        } catch {
            logger.error("Failed to save snippet: \(error.localizedDescription)")
        }
    }

    func updateSnippet(_ snippet: Snippet, trigger: String, replacement: String, caseSensitive: Bool) {
        guard let context = modelContext else { return }

        snippet.trigger = trigger
        snippet.replacement = replacement
        snippet.caseSensitive = caseSensitive
        snippet.updatedAt = UserDataSyncDate.ofEntryChange(after: snippet.effectiveUpdatedAt)

        do {
            try context.save()
            loadSnippets()
        } catch {
            logger.error("Failed to update snippet: \(error.localizedDescription)")
        }
    }

    func deleteSnippet(_ snippet: Snippet) {
        guard let context = modelContext else { return }

        context.delete(snippet)

        do {
            try context.save()
            loadSnippets()
        } catch {
            logger.error("Failed to delete snippet: \(error.localizedDescription)")
        }
    }

    func toggleSnippet(_ snippet: Snippet) {
        guard let context = modelContext else { return }

        snippet.isEnabled.toggle()
        snippet.updatedAt = UserDataSyncDate.ofEntryChange(after: snippet.effectiveUpdatedAt)

        do {
            try context.save()
            loadSnippets()
        } catch {
            logger.error("Failed to toggle snippet: \(error.localizedDescription)")
        }
    }

    /// Apply all enabled snippets without matching inside words.
    ///
    /// With `deferUsageCountSave`, usage counters stay unsaved until `saveDeferredUsageCounts()`
    /// so the dictation pipeline does not block insertion on a SwiftData save.
    func applySnippets(to text: String, deferUsageCountSave: Bool = false) -> String {
        var result = text
        var needsSave = false

        for snippet in snippets where snippet.isEnabled {
            guard !snippet.trigger.isEmpty else { continue }

            let ranges = snippetMatchRanges(for: snippet, in: result)
            if !ranges.isEmpty {
                let replacement = snippet.processedReplacement()
                for range in ranges.reversed() {
                    result.replaceSubrange(range, with: replacement)
                }

                snippet.usageCount += 1
                needsSave = true
            }
        }

        if needsSave {
            if deferUsageCountSave {
                hasDeferredUsageCountChanges = true
            } else {
                saveUsageCounts()
            }
        }

        return result
    }

    private func snippetMatchRanges(for snippet: Snippet, in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        let options: String.CompareOptions = snippet.caseSensitive ? [] : [.caseInsensitive]

        // Foundation string search preserves canonical equivalence without
        // changing the Unicode representation of surrounding text.
        while searchStart < text.endIndex,
              let range = text.range(of: snippet.trigger, options: options, range: searchStart..<text.endIndex) {
            guard !range.isEmpty else { break }
            // Only whole-grapheme matches may be used for Character subscripting.
            guard String.Index(range.lowerBound, within: text) != nil,
                  String.Index(range.upperBound, within: text) != nil else {
                searchStart = range.upperBound
                continue
            }
            let previous = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let next = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            if !isSnippetWordCharacter(previous), !isSnippetWordCharacter(next) {
                ranges.append(range)
                searchStart = range.upperBound
            } else {
                // A rejected occurrence can overlap a later valid symbol trigger.
                searchStart = text.index(after: range.lowerBound)
            }
        }
        return ranges
    }

    private func isSnippetWordCharacter(_ character: Character?) -> Bool {
        guard let character, let base = character.unicodeScalars.first else { return false }
        // Keycap emoji contain a digit but separate words like other emoji.
        if character.unicodeScalars.contains("\u{20E3}") { return false }
        if character.isLetter || character.isNumber { return true }

        // Inspect the grapheme's base so emoji variation selectors and combining
        // marks do not turn a preceding symbol into a word character.
        switch base.properties.generalCategory {
        case .connectorPunctuation, .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return base == "\u{200C}" || base == "\u{200D}"
        }
    }

    /// Saves usage counters left unsaved by `applySnippets(to:deferUsageCountSave:)`.
    func saveDeferredUsageCounts() {
        guard hasDeferredUsageCountChanges else { return }
        saveUsageCounts()
    }

    private func saveUsageCounts() {
        hasDeferredUsageCountChanges = false
        do {
            try modelContext?.save()
        } catch {
            logger.error("Failed to update usage count: \(error.localizedDescription)")
        }
    }

    func userDataSyncSnippets() -> [UserDataSyncSnippet] {
        snippets.map(userDataSyncSnippet)
    }

    private func userDataSyncSnippet(_ snippet: Snippet) -> UserDataSyncSnippet {
        UserDataSyncSnippet(
            trigger: snippet.trigger,
            replacement: snippet.replacement,
            caseSensitive: snippet.caseSensitive,
            isEnabled: snippet.isEnabled,
            tags: snippet.tags,
            createdAt: snippet.createdAt,
            updatedAt: snippet.effectiveUpdatedAt
        )
    }

    func applyUserDataSyncMutations(_ mutations: [UserDataSyncMutation]) throws {
        guard let context = modelContext else { return }
        guard !mutations.isEmpty else { return }
        var index = UserDataSyncItemIndex(snippets, itemID: Self.syncItemID)

        for mutation in mutations {
            switch mutation {
            case .upsertSnippet(let synced):
                upsertSyncedSnippet(synced, index: &index, context: context)
            case .restoreSnippetTags(let synced):
                // Only an unchanged copy takes the tags. A local edit since then wins.
                if let snippet = snippets.first(where: { userDataSyncSnippet($0).isTaglessCopy(of: synced) }) {
                    snippet.tags = synced.tags
                }
            case .deleteSnippet(let itemID):
                if let snippet = index.first(withID: itemID) {
                    index.remove(snippet)
                    context.delete(snippet)
                }
            case .upsertDictionary,
                 .restoreLegacyDictionaryRegex,
                 .deleteDictionary,
                 .upsertHistoryContent,
                 .upsertHistoryInbox,
                 .upsertHistoryAudio,
                 .upsertHistoryTranscript,
                 .upsertHistorySpeakers,
                 .raiseHistoryDates,
                 .deleteHistory:
                continue
            }
        }

        do {
            try context.save()
            loadSnippets()
        } catch {
            logger.error("Failed to apply snippet sync mutations: \(error.localizedDescription)")
            throw error
        }
    }

    private static func syncItemID(_ snippet: Snippet) -> String {
        UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
    }

    private func upsertSyncedSnippet(
        _ synced: UserDataSyncSnippet,
        index: inout UserDataSyncItemIndex<Snippet>,
        context: ModelContext
    ) {
        let targetID = UserDataSyncIdentity.snippetItemID(trigger: synced.trigger)
        if let snippet = index.first(withID: targetID) {
            // A trigger that differs only in case or accents keeps the ID.
            snippet.trigger = synced.trigger
            snippet.replacement = synced.replacement
            snippet.caseSensitive = synced.caseSensitive
            snippet.isEnabled = synced.isEnabled
            snippet.updatedAt = synced.updatedAt
            snippet.tags = synced.tags
            return
        }

        let snippet = Snippet(
            trigger: synced.trigger,
            replacement: synced.replacement,
            caseSensitive: synced.caseSensitive,
            isEnabled: synced.isEnabled,
            createdAt: synced.createdAt,
            updatedAt: synced.updatedAt,
            tags: synced.tags
        )
        context.insert(snippet)
        index.insert(snippet)
    }
}
