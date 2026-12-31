import Foundation
import SwiftData
import Combine
import NaturalLanguage
import os.log
import TypeWhisperPluginSDK

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "DictionaryService")

enum DictionaryServiceMutationError: LocalizedError {
    case unavailable
    case saveFailed(Error)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Dictionary storage is unavailable"
        case .saveFailed(let error):
            return error.localizedDescription
        }
    }
}

enum DictionaryCorrectionMatchPolicy {
    case exact
    case boundary
    case substring
}

/// One aggregate budget for regex matching; literal work between matches is excluded.
struct RegexCorrectionBudget {
    private var remaining: Duration = .milliseconds(250)
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    mutating func perform(_ match: (ContinuousClock.Instant) -> String?) -> String? {
        guard remaining > .zero else { return nil }
        let started = now()
        defer { remaining -= started.duration(to: now()) }
        return match(started + remaining)
    }
}

struct LearnedDictionaryCorrection: Identifiable, Equatable, Sendable {
    let id: UUID
    let original: String
    let replacement: String
}

struct DictionaryCorrectionLearningResult: Equatable, Sendable {
    let learnedCorrections: [LearnedDictionaryCorrection]
    let duplicateCount: Int
    let failed: Bool
}

struct DictionaryTrainingCommitResult: Equatable, Sendable {
    let addedTerm: Bool
    let addedCorrections: [String]
    let duplicateCorrections: [String]
    let conflictingCorrections: [String]
}

@MainActor
final class DictionaryService: ObservableObject {
    private var modelContainer: ModelContainer?
    private var modelContext: ModelContext?
    private var hasDeferredUsageCountChanges = false
    private var regexCorrections: [UUID: NSRegularExpression] = [:]
    /// Changes with every load, so values derived from the loaded entries know when
    /// to rebuild.
    private var entriesGeneration = 0
    private var promptVocabularyCache: (generation: Int, localeIdentifier: String, limit: Int, vocabulary: [String])?
    private var termsCache = TermsCache(generation: -1, localeIdentifier: "")
    private var spokenEmailAddressRewriterCache: (generation: Int, rewriter: SpokenEmailAddressRewriter)?
    private var greetingCommaRewriterCache: (generation: Int, rewriter: GreetingCommaRewriter)?
    private var greetingLineBreakerCache: (generation: Int, breaker: GreetingLineBreaker)?
    /// Made when a correction first meets Chinese text: loading the segmentation model
    /// takes about 10 ms, a new tokenizer about 0.5 ms, and reusing one a few microseconds.
    private var chineseWordTokenizer: NLTokenizer?

    @Published private(set) var entries: [DictionaryEntry] = [] {
        didSet { entriesByIdentity = nil }
    }
    @Published private(set) var terms: [DictionaryEntry] = []
    @Published private(set) var corrections: [DictionaryEntry] = []
    /// Enabled corrections in application order: longer originals first, so a multi-word
    /// correction ("clawed code" → "Claude Code") wins over a shorter prefix correction
    /// ("clawed" → "Claude") that would otherwise consume part of the longer match.
    private(set) var correctionsForApplication: [DictionaryEntry] = []
    /// `correctionsForApplication` with the rule data read once per load. Reading the
    /// SwiftData properties for every rule on every pass, and again for every segment of a
    /// transcribed file, cost about a third of applying the corrections.
    private var preparedCorrections: [PreparedCorrection] = []
    @Published private(set) var termsCount: Int = 0
    @Published private(set) var correctionsCount: Int = 0
    @Published private(set) var enabledTermsCount: Int = 0
    @Published private(set) var enabledCorrectionsCount: Int = 0

    #if DEBUG
    private var trainingSaveOverride: (() throws -> Void)?
    var updateEntrySaveOverride: (() throws -> Void)?
    var deleteEntriesSaveOverride: (() throws -> Void)?
    var contactNamesSaveOverride: (() throws -> Void)?

    func setTrainingSaveOverrideForTesting(_ override: (() throws -> Void)?) {
        trainingSaveOverride = override
    }
    #endif

    init(appSupportDirectory: URL = AppConstants.appSupportDirectory) {
        setupModelContainer(appSupportDirectory: appSupportDirectory)
    }

    private func setupModelContainer(appSupportDirectory: URL) {
        guard let (container, context) = try? SwiftDataStoreFactory.create(
            for: [DictionaryEntry.self],
            storeName: "dictionary",
            in: appSupportDirectory
        ) else { return }

        modelContainer = container
        modelContext = context

        loadEntries()
    }

    func loadEntries() {
        guard let context = modelContext else { return }
        entriesGeneration &+= 1

        do {
            let descriptor = FetchDescriptor<DictionaryEntry>(
                sortBy: [
                    SortDescriptor(\.entryType, order: .forward),
                    SortDescriptor(\.original, order: .forward)
                ]
            )
            entries = try context.fetch(descriptor)

            var newTerms: [DictionaryEntry] = []
            var newCorrections: [DictionaryEntry] = []
            var newTermsCount = 0
            var newCorrectionsCount = 0
            var newEnabledTermsCount = 0
            var newEnabledCorrectionsCount = 0

            for entry in entries {
                if entry.type == .term {
                    newTermsCount += 1
                    if entry.isEnabled {
                        newTerms.append(entry)
                        newEnabledTermsCount += 1
                    }
                } else if entry.type == .correction {
                    newCorrectionsCount += 1
                    if entry.isEnabled {
                        newCorrections.append(entry)
                        newEnabledCorrectionsCount += 1
                    }
                }
            }

            terms = newTerms
            corrections = newCorrections
            correctionsForApplication = Self.orderedForApplication(newCorrections)
            preparedCorrections = correctionsForApplication.map(PreparedCorrection.init)
            regexCorrections = Dictionary(uniqueKeysWithValues: newCorrections.compactMap { correction in
                guard correction.isRegex,
                      let regex = try? NSRegularExpression(
                        pattern: correction.original,
                        options: correction.caseSensitive ? [] : [.caseInsensitive]
                      ) else { return nil }
                return (correction.id, regex)
            })
            termsCount = newTermsCount
            correctionsCount = newCorrectionsCount
            enabledTermsCount = newEnabledTermsCount
            enabledCorrectionsCount = newEnabledCorrectionsCount
        } catch {
            logger.error("Failed to fetch entries: \(error.localizedDescription)")
        }
    }

    var appImportSnapshot: [AppVocabularyImport.Existing] {
        entries.filter { !$0.isRegex }.map {
            AppVocabularyImport.Existing(id: $0.id, entry: AppVocabularyImport.Entry(kind: $0.type == .term ? .term : .correction, original: $0.original, replacement: $0.replacement),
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
        loadEntries()
        guard appImportSnapshot == baseline else { return false }
        guard entries.allSatisfy({ $0.kind != .snippet }) else {
            throw AppVocabularyImportError.invalidFormat
        }
        let review = AppVocabularyImport.review(.init(entries: entries), existing: baseline)
        var inserted: [DictionaryEntry] = []
        for row in review where row.outcome == .add {
            let entry = row.entry
            let item = DictionaryEntry(type: entry.kind == .term ? .term : .correction, original: entry.original, replacement: entry.replacement)
            context.insert(item)
            inserted.append(item)
        }
        do {
            #if DEBUG
            try appImportSaveOverride?()
            #endif
            try context.save()
            loadEntries()
            return true
        } catch {
            // Preserve unrelated pending changes, including deferred dictation counters.
            for item in inserted { context.delete(item) }
            context.processPendingChanges()
            loadEntries()
            throw AppVocabularyImportError.storageUnavailable
        }
    }

    static func entryIdentity(type: DictionaryEntryType, original: String, isRegex: Bool) -> String {
        if type == .correction, isRegex {
            return UserDataSyncIdentity.dictionaryItemID(entryType: type, original: original, isRegex: true)
        }
        return "\(type.rawValue):\(original.lowercased())"
    }

    /// `entries` grouped by `entryIdentity`, each group in `entries` order. The entry editor
    /// checks for a duplicate twice on every keystroke, and comparing with every entry reads
    /// four SwiftData properties per entry. Built on first use; dropped when `entries` is
    /// reassigned and by every function that changes the original or regex mode of a loaded
    /// entry in place, since a failed save keeps that change without reloading.
    private var entriesByIdentity: [String: [DictionaryEntry]]?

    /// The entries are about to change in place. A failed save keeps that
    /// change without loading the entries again, so drop everything derived
    /// from them: the identity index and the generation-keyed term and
    /// vocabulary caches.
    private func invalidateEntryDerivedCaches() {
        entriesByIdentity = nil
        entriesGeneration &+= 1
    }

    func duplicateEntry(type: DictionaryEntryType, original: String, isRegex: Bool, excluding id: UUID? = nil) -> DictionaryEntry? {
        let key = Self.entryIdentity(type: type, original: original, isRegex: isRegex)
        let index = entriesByIdentity ?? Dictionary(grouping: entries) {
            Self.entryIdentity(type: $0.type, original: $0.original, isRegex: $0.isRegex)
        }
        entriesByIdentity = index
        return index[key]?.first { $0.id != id }
    }

    @discardableResult
    func addEntry(
        type: DictionaryEntryType,
        original: String,
        replacement: String? = nil,
        caseSensitive: Bool = false,
        isRegex: Bool = false,
        ctcMinSimilarity: Float? = nil,
        source: DictionaryEntrySource = .manual
    ) -> Bool {
        guard let context = modelContext else { return false }

        // Check for duplicate
        if duplicateEntry(type: type, original: original, isRegex: isRegex) != nil {
            return false
        }

        let now = Date()
        let entry = DictionaryEntry(
            type: type,
            original: original,
            replacement: replacement,
            caseSensitive: caseSensitive,
            isRegex: isRegex,
            ctcMinSimilarity: Self.normalizedCtcMinSimilarity(type == .term ? ctcMinSimilarity : nil),
            source: source,
            createdAt: now,
            updatedAt: now
        )

        context.insert(entry)

        do {
            try context.save()
            loadEntries()
            return true
        } catch {
            logger.error("Failed to save entry: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func updateEntry(
        _ entry: DictionaryEntry,
        original: String,
        replacement: String?,
        caseSensitive: Bool,
        isRegex: Bool? = nil,
        ctcMinSimilarity: Float? = nil
    ) -> Bool {
        guard let context = modelContext else { return false }
        guard duplicateEntry(type: entry.type, original: original, isRegex: isRegex ?? entry.isRegex, excluding: entry.id) == nil else {
            return false
        }
        invalidateEntryDerivedCaches()

        let previous = (
            original: entry.original,
            replacement: entry.replacement,
            caseSensitive: entry.caseSensitive,
            isRegex: entry.isRegex,
            ctcMinSimilarity: entry.ctcMinSimilarity,
            updatedAt: entry.updatedAt,
            source: entry.source
        )
        entry.original = original
        entry.replacement = replacement
        entry.caseSensitive = caseSensitive
        entry.isRegex = entry.type == .correction && (isRegex ?? entry.isRegex)
        entry.ctcMinSimilarity = Self.normalizedCtcMinSimilarity(entry.type == .term ? ctcMinSimilarity : nil)
        entry.updatedAt = UserDataSyncDate.ofEntryChange(after: entry.effectiveUpdatedAt)
        // A name from Contacts that the user changed is theirs: removing imported
        // names or a later contacts update leaves it alone.
        if entry.source == .contacts,
           !entry.original.utf8.elementsEqual(previous.original.utf8)
            || entry.caseSensitive != previous.caseSensitive
            || entry.ctcMinSimilarity != previous.ctcMinSimilarity {
            entry.source = .manual
        }

        do {
            #if DEBUG
            try updateEntrySaveOverride?()
            #endif
            try context.save()
            loadEntries()
            return true
        } catch {
            // Restore this edit without discarding deferred usage counts or other
            // pending changes. The application order and regex cache still hold
            // the previous saved rule because they reload only after a successful save.
            entry.original = previous.original
            entry.replacement = previous.replacement
            entry.caseSensitive = previous.caseSensitive
            entry.isRegex = previous.isRegex
            entry.ctcMinSimilarity = previous.ctcMinSimilarity
            entry.updatedAt = previous.updatedAt
            entry.source = previous.source
            logger.error("Failed to update entry: \(error.localizedDescription)")
            return false
        }
    }

    func deleteEntry(_ entry: DictionaryEntry) {
        guard let context = modelContext else { return }

        context.delete(entry)

        do {
            try context.save()
            loadEntries()
        } catch {
            logger.error("Failed to delete entry: \(error.localizedDescription)")
        }
    }

    func toggleEntry(_ entry: DictionaryEntry) {
        guard let context = modelContext else { return }

        entry.isEnabled.toggle()
        entry.updatedAt = UserDataSyncDate.ofEntryChange(after: entry.effectiveUpdatedAt)

        do {
            try context.save()
            loadEntries()
        } catch {
            logger.error("Failed to toggle entry: \(error.localizedDescription)")
        }
    }

    func setEntryEnabled(_ entry: DictionaryEntry, enabled: Bool) {
        guard let context = modelContext else { return }
        guard entry.isEnabled != enabled else { return }

        let previousEnabled = entry.isEnabled
        let previousUpdatedAt = entry.updatedAt
        entry.isEnabled = enabled
        entry.updatedAt = UserDataSyncDate.ofEntryChange(after: entry.effectiveUpdatedAt)

        do {
            try context.save()
            loadEntries()
        } catch {
            entry.isEnabled = previousEnabled
            entry.updatedAt = previousUpdatedAt
            logger.error("Failed to set entry enabled state: \(error.localizedDescription)")
        }
    }

    /// Batch add multiple entries with a single save+reload
    func addEntries(_ items: [(type: DictionaryEntryType, original: String, replacement: String?, caseSensitive: Bool)]) {
        addEntries(items.map {
            (type: $0.type, original: $0.original, replacement: $0.replacement,
             caseSensitive: $0.caseSensitive, ctcMinSimilarity: nil as Float?)
        })
    }

    /// Batch add multiple entries with a single save+reload
    func addEntries(_ items: [(type: DictionaryEntryType, original: String, replacement: String?, caseSensitive: Bool, ctcMinSimilarity: Float?)]) {
        addEntries(items.map {
            (type: $0.type, original: $0.original, replacement: $0.replacement,
             caseSensitive: $0.caseSensitive, ctcMinSimilarity: $0.ctcMinSimilarity,
             source: DictionaryEntrySource.manual)
        })
    }

    /// Batch add multiple entries with a single save+reload
    func addEntries(_ items: [(type: DictionaryEntryType, original: String, replacement: String?, caseSensitive: Bool, ctcMinSimilarity: Float?, source: DictionaryEntrySource)]) {
        guard let context = modelContext, !items.isEmpty else { return }

        var existingOriginals = Set(entries.map { Self.entryIdentity(type: $0.type, original: $0.original, isRegex: $0.isRegex) })

        for item in items {
            let key = Self.entryIdentity(type: item.type, original: item.original, isRegex: false)
            guard !existingOriginals.contains(key) else { continue }
            let now = Date()

            let entry = DictionaryEntry(
                type: item.type,
                original: item.original,
                replacement: item.replacement,
                caseSensitive: item.caseSensitive,
                ctcMinSimilarity: Self.normalizedCtcMinSimilarity(item.type == .term ? item.ctcMinSimilarity : nil),
                source: item.source,
                createdAt: now,
                updatedAt: now
            )
            context.insert(entry)
            existingOriginals.insert(key)
        }

        do {
            try context.save()
            loadEntries()
        } catch {
            logger.error("Failed to batch save entries: \(error.localizedDescription)")
        }
    }

    /// Import entries preserving all fields including isEnabled state
    func importEntries(_ items: [(type: DictionaryEntryType, original: String, replacement: String?, caseSensitive: Bool, isEnabled: Bool)]) {
        importEntries(items.map {
            (type: $0.type, original: $0.original, replacement: $0.replacement,
             caseSensitive: $0.caseSensitive, isEnabled: $0.isEnabled, ctcMinSimilarity: nil as Float?)
        })
    }

    /// Import entries preserving all fields including isEnabled state
    func importEntries(_ items: [(type: DictionaryEntryType, original: String, replacement: String?, caseSensitive: Bool, isEnabled: Bool, ctcMinSimilarity: Float?)]) {
        importEntries(items.map {
            (type: $0.type, original: $0.original, replacement: $0.replacement,
             caseSensitive: $0.caseSensitive, isEnabled: $0.isEnabled,
             ctcMinSimilarity: $0.ctcMinSimilarity, source: DictionaryEntrySource.manual)
        })
    }

    /// Import entries preserving all fields including isEnabled state
    func importEntries(_ items: [(type: DictionaryEntryType, original: String, replacement: String?, caseSensitive: Bool, isEnabled: Bool, ctcMinSimilarity: Float?, source: DictionaryEntrySource)]) {
        importEntries(items.map {
            (type: $0.type, original: $0.original, replacement: $0.replacement,
             caseSensitive: $0.caseSensitive, isRegex: false, isEnabled: $0.isEnabled,
             ctcMinSimilarity: $0.ctcMinSimilarity, source: $0.source)
        })
    }

    func importEntries(_ items: [(type: DictionaryEntryType, original: String, replacement: String?, caseSensitive: Bool, isRegex: Bool, isEnabled: Bool, ctcMinSimilarity: Float?, source: DictionaryEntrySource)]) {
        guard let context = modelContext, !items.isEmpty else { return }

        var existingOriginals = Set(entries.map { Self.entryIdentity(type: $0.type, original: $0.original, isRegex: $0.isRegex) })

        for item in items {
            let key = Self.entryIdentity(type: item.type, original: item.original, isRegex: item.isRegex)
            guard !existingOriginals.contains(key) else { continue }
            let now = Date()

            let entry = DictionaryEntry(
                type: item.type,
                original: item.original,
                replacement: item.replacement,
                caseSensitive: item.caseSensitive,
                isRegex: item.isRegex,
                isEnabled: item.isEnabled,
                ctcMinSimilarity: Self.normalizedCtcMinSimilarity(item.type == .term ? item.ctcMinSimilarity : nil),
                source: item.source,
                createdAt: now,
                updatedAt: now
            )
            context.insert(entry)
            existingOriginals.insert(key)
        }

        do {
            try context.save()
            loadEntries()
        } catch {
            logger.error("Failed to import entries: \(error.localizedDescription)")
        }
    }

    /// Batch delete multiple entries
    func deleteEntries(_ entriesToDelete: [DictionaryEntry]) {
        do {
            try deleteEntries(ids: Set(entriesToDelete.map(\.id)))
        } catch {
            logger.error("Failed to batch delete entries: \(error.localizedDescription)")
        }
    }

    /// Batch delete entries by stable IDs and report persistence failures to the caller.
    func deleteEntries(ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }

        let entriesToDelete = entries.filter { ids.contains($0.id) }
        guard !entriesToDelete.isEmpty else { return }

        for entry in entriesToDelete {
            context.delete(entry)
        }

        do {
            #if DEBUG
            try deleteEntriesSaveOverride?()
            #endif
            try context.save()
            loadEntries()
        } catch {
            context.rollback()
            loadEntries()
            logger.error("Failed to batch delete entries: \(error.localizedDescription)")
            throw DictionaryServiceMutationError.saveFailed(error)
        }
    }

    /// Terms in their order, with the names from Contacts after all others.
    static func contactsLast(_ terms: [DictionaryEntry]) -> [DictionaryEntry] {
        guard terms.contains(where: { $0.source == .contacts }) else { return terms }
        return terms.filter { $0.source != .contacts } + terms.filter { $0.source == .contacts }
    }

    /// Adds names from Contacts as terms and removes earlier ones in one save. A name is
    /// skipped when a term with the same sync ID exists, so spellings the sync merges
    /// never become two entries. Only terms that still come from Contacts are removed.
    /// - Returns: The number of added terms.
    @discardableResult
    func applyContactNames(adding names: [String], removing entryIDs: Set<UUID>) throws -> Int {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }
        let removed = entries.filter {
            entryIDs.contains($0.id) && $0.type == .term && $0.source == .contacts
        }
        var termIDs = Set(entries.filter { $0.type == .term }.map(Self.syncItemID))
        for entry in removed {
            context.delete(entry)
        }
        let now = Date()
        var added = 0
        for name in names where termIDs.insert(
            UserDataSyncIdentity.dictionaryItemID(entryType: UserDataSyncDictionaryEntryType.term, original: name)
        ).inserted {
            context.insert(DictionaryEntry(type: .term, original: name, source: .contacts, createdAt: now, updatedAt: now))
            added += 1
        }
        guard added > 0 || !removed.isEmpty else { return 0 }

        do {
            #if DEBUG
            try contactNamesSaveOverride?()
            #endif
            try context.save()
            loadEntries()
            return added
        } catch {
            context.rollback()
            loadEntries()
            logger.error("Failed to save names from contacts: \(error.localizedDescription)")
            throw DictionaryServiceMutationError.saveFailed(error)
        }
    }

    /// Sets the boosting threshold of several term entries with a single save+reload.
    /// Returns false when the change could not be saved.
    @discardableResult
    func setCtcMinSimilarity(_ ctcMinSimilarity: Float?, forTermEntryIDs ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return true }
        guard let context = modelContext else { return false }

        let normalized = Self.normalizedCtcMinSimilarity(ctcMinSimilarity)
        let now = Date()
        for entry in entries where entry.type == .term && ids.contains(entry.id) {
            if entry.source == .contacts, entry.ctcMinSimilarity != normalized {
                entry.source = .manual
            }
            entry.ctcMinSimilarity = normalized
            entry.updatedAt = UserDataSyncDate.ofEntryChange(after: entry.effectiveUpdatedAt, now: now)
        }

        do {
            try context.save()
            loadEntries()
            return true
        } catch {
            context.rollback()
            loadEntries()
            logger.error("Failed to update term boosting: \(error.localizedDescription)")
            return false
        }
    }

    /// Get all enabled terms as a comma-separated string for Whisper prompt.
    /// Truncates at 600 characters to stay within the API's 224-token limit.
    func enabledTerms() -> [String] {
        refreshTermsCacheIfStale()
        if let terms = termsCache.terms { return terms }
        let terms = enabledTermHints().map(\.text)
        termsCache.terms = terms
        return terms
    }

    func enabledTermHints() -> [PluginDictionaryTermHint] {
        refreshTermsCacheIfStale()
        if let hints = termsCache.hints { return hints }
        // Budgets keep the first terms, so names from Contacts come last and a large
        // import never pushes out a term the user added or learned.
        let hints = PluginDictionaryTerms.normalizedTermHints(from: Self.contactsLast(terms).map {
            PluginDictionaryTermHint(text: $0.original, ctcMinSimilarity: $0.ctcMinSimilarity)
        })
        termsCache.hints = hints
        return hints
    }

    func setTerms(_ rawTerms: [String], replaceExisting: Bool) {
        do {
            try setAPITerms(rawTerms, replaceExisting: replaceExisting)
        } catch {
            logger.error("Failed to set terms: \(error.localizedDescription)")
        }
    }

    func setAPITerms(_ rawTerms: [String], replaceExisting: Bool) throws {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }
        invalidateEntryDerivedCaches()

        let normalized = PluginDictionaryTerms.normalizedTerms(from: rawTerms)
        let normalizedByKey = Dictionary(uniqueKeysWithValues: normalized.map {
            ($0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current), $0)
        })
        let desiredKeys = Set(normalizedByKey.keys)
        let existingTerms = entries.filter { $0.type == .term }

        for entry in existingTerms {
            let key = entry.original.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            if let desiredTerm = normalizedByKey[key] {
                entry.original = desiredTerm
                entry.isEnabled = true
                entry.updatedAt = UserDataSyncDate.ofEntryChange(after: entry.effectiveUpdatedAt)
            } else if replaceExisting {
                context.delete(entry)
            }
        }

        let existingKeys = Set(existingTerms.map {
            $0.original.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        })

        for term in normalized where !existingKeys.contains(term.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)) {
            let now = Date()
            context.insert(DictionaryEntry(type: .term, original: term, replacement: nil, caseSensitive: false, isEnabled: true, createdAt: now, updatedAt: now))
        }

        if replaceExisting || !desiredKeys.isEmpty {
            do {
                try context.save()
                loadEntries()
            } catch {
                logger.error("Failed to set terms: \(error.localizedDescription)")
                throw DictionaryServiceMutationError.saveFailed(error)
            }
        }
    }

    func setAPITermEntries(_ rawTerms: [(term: String, ctcMinSimilarity: Float?)], replaceExisting: Bool) throws {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }
        invalidateEntryDerivedCaches()

        let normalized = PluginDictionaryTerms.normalizedTermHints(from: rawTerms.map {
            PluginDictionaryTermHint(
                text: $0.term,
                ctcMinSimilarity: Self.normalizedCtcMinSimilarity($0.ctcMinSimilarity)
            )
        })
        let normalizedByKey = Dictionary(uniqueKeysWithValues: normalized.map {
            ($0.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current), $0)
        })
        let desiredKeys = Set(normalizedByKey.keys)
        let existingTerms = entries.filter { $0.type == .term }

        for entry in existingTerms {
            let key = entry.original.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            if let desiredTerm = normalizedByKey[key] {
                entry.original = desiredTerm.text
                entry.isEnabled = true
                entry.ctcMinSimilarity = desiredTerm.ctcMinSimilarity
                entry.updatedAt = UserDataSyncDate.ofEntryChange(after: entry.effectiveUpdatedAt)
            } else if replaceExisting {
                context.delete(entry)
            }
        }

        let existingKeys = Set(existingTerms.map {
            $0.original.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        })

        for term in normalized where !existingKeys.contains(term.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)) {
            let now = Date()
            context.insert(DictionaryEntry(
                type: .term,
                original: term.text,
                replacement: nil,
                caseSensitive: false,
                isEnabled: true,
                ctcMinSimilarity: term.ctcMinSimilarity,
                createdAt: now,
                updatedAt: now
            ))
        }

        if replaceExisting || !desiredKeys.isEmpty {
            do {
                try context.save()
                loadEntries()
            } catch {
                logger.error("Failed to set term entries: \(error.localizedDescription)")
                throw DictionaryServiceMutationError.saveFailed(error)
            }
        }
    }

    func deleteAPITerm(_ rawTerm: String) throws -> Bool {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }

        guard let normalizedTerm = PluginDictionaryTerms.normalizedTerms(from: [rawTerm]).first else {
            return false
        }

        let desiredKey = normalizedTerm.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        guard let entry = entries.first(where: {
            $0.type == .term &&
            $0.original.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) == desiredKey
        }) else {
            return false
        }

        context.delete(entry)

        do {
            try context.save()
            loadEntries()
            return true
        } catch {
            logger.error("Failed to delete term: \(error.localizedDescription)")
            throw DictionaryServiceMutationError.saveFailed(error)
        }
    }

    func removeAllTerms() {
        guard let context = modelContext else { return }

        for entry in entries where entry.type == .term {
            context.delete(entry)
        }

        do {
            try context.save()
            loadEntries()
        } catch {
            logger.error("Failed to remove all terms: \(error.localizedDescription)")
        }
    }

    /// `modelId` is a per-request model override, for engines whose models differ in
    /// dictionary terms support.
    func getTermsForPrompt(providerId: String?, modelId: String? = nil) -> String? {
        guard !enabledTerms().isEmpty else { return nil }

        guard let providerId,
              let plugin = PluginManager.shared?.transcriptionEngine(for: providerId) else {
            return termsPrompt(budget: nil)
        }

        // An enforced engine and model replace any override, and the enforced model is
        // the plugin's current one, so its own answer applies.
        let modelId = PluginManager.shared?.enforcedTranscriptionResolution == nil ? modelId : nil
        // Terms stay out of the prompt until the plugin setting enables them, so a
        // caller-supplied prompt can still reach the plugin on its own.
        if let modelSupportsTerms = plugin.supportsDictionaryTerms(forModel: modelId) {
            guard modelSupportsTerms else { return nil }
        } else {
            switch (plugin as? any DictionaryTermsCapabilityProviding)?.dictionaryTermsSupport {
            case .unsupported, .requiresPluginSetting:
                return nil
            case .supported, nil:
                break
            }
        }

        guard let budget = (plugin as? any DictionaryTermsBudgetProviding)?.dictionaryTermsBudget else {
            return termsPrompt(budget: nil)
        }

        return termsPrompt(budget: budget)
    }

    func getTermHints(providerId: String?) -> [PluginDictionaryTermHint] {
        guard !enabledTermHints().isEmpty else { return [] }

        guard let providerId,
              let plugin = PluginManager.shared?.transcriptionEngine(for: providerId),
              let budget = (plugin as? any DictionaryTermsBudgetProviding)?.dictionaryTermsBudget else {
            return clippedTermHints(budget: DictionaryTermsBudget(maxTotalChars: 600))
        }

        return clippedTermHints(budget: budget)
    }

    /// The normalized terms and hints, and the prompts and hints clipped from them per
    /// budget. Recording starts and transcriptions ask for them, and each answer trims
    /// and folds every term twice, so they are kept until the entries are loaded again
    /// or the locale changes. The plugin's capability and budget are still read on
    /// every request.
    private struct TermsCache {
        let generation: Int
        let localeIdentifier: String
        var terms: [String]?
        var hints: [PluginDictionaryTermHint]?
        /// nil: the 600-character prompt for engines without a budget.
        var prompts: [TermsBudgetKey?: String?] = [:]
        var clippedHints: [TermsBudgetKey: [PluginDictionaryTermHint]] = [:]
    }

    private struct TermsBudgetKey: Hashable {
        let maxTerms: Int?
        let maxCharsPerTerm: Int?
        let maxWordsPerTerm: Int?
        let maxTotalChars: Int?

        init(_ budget: DictionaryTermsBudget) {
            maxTerms = budget.maxTerms
            maxCharsPerTerm = budget.maxCharsPerTerm
            maxWordsPerTerm = budget.maxWordsPerTerm
            maxTotalChars = budget.maxTotalChars
        }
    }

    private func refreshTermsCacheIfStale() {
        let localeIdentifier = Locale.current.identifier
        guard termsCache.generation != entriesGeneration
            || termsCache.localeIdentifier != localeIdentifier else { return }
        termsCache = TermsCache(generation: entriesGeneration, localeIdentifier: localeIdentifier)
    }

    private func termsPrompt(budget: DictionaryTermsBudget?) -> String? {
        refreshTermsCacheIfStale()
        let key = budget.map(TermsBudgetKey.init)
        if let prompt = termsCache.prompts[key] { return prompt }
        let terms = enabledTerms()
        let prompt = if let budget {
            PluginDictionaryTerms.prompt(from: terms, budget: budget)
        } else {
            PluginDictionaryTerms.prompt(from: terms)
        }
        termsCache.prompts.updateValue(prompt, forKey: key)
        return prompt
    }

    private func clippedTermHints(budget: DictionaryTermsBudget) -> [PluginDictionaryTermHint] {
        refreshTermsCacheIfStale()
        let key = TermsBudgetKey(budget)
        if let clipped = termsCache.clippedHints[key] { return clipped }
        let clipped = PluginDictionaryTerms.clippedTermHints(from: enabledTermHints(), budget: budget)
        termsCache.clippedHints[key] = clipped
        return clipped
    }

    /// Apply all enabled corrections to the given text.
    ///
    /// With `deferUsageCountSave`, usage counters stay unsaved until `saveDeferredUsageCounts()`
    /// so the dictation pipeline does not block insertion on a SwiftData save.
    ///
    /// `language` is the text's language code, if known. With Japanese, Han text without kana
    /// keeps the strict boundary rule; otherwise it is read as Chinese (see `isBoundaryMatch`).
    func applyCorrections(to text: String, deferUsageCountSave: Bool = false, language: String? = nil) -> String {
        applyCorrections(to: [text], deferUsageCountSave: deferUsageCountSave, language: language).first ?? text
    }

    /// Applies all enabled corrections, counting a correction's usage only if its id is not
    /// already in `countedCorrectionIDs`. The post-processing pipeline shares one set across
    /// its pre- and post-LLM passes so a dictation counts each correction at most once.
    func applyCorrections(
        to text: String,
        deferUsageCountSave: Bool,
        countedCorrectionIDs: inout Set<UUID>,
        language: String? = nil
    ) -> String {
        applyCorrections(
            to: [text],
            deferUsageCountSave: deferUsageCountSave,
            countedCorrectionIDs: &countedCorrectionIDs,
            language: language
        ).first ?? text
    }

    /// Longest original first, then original UTF-8 bytes. Identical originals
    /// apply literal rules before regex rules, independent of fetch order.
    static func orderedForApplication(_ entries: [DictionaryEntry]) -> [DictionaryEntry] {
        entries.sorted { lhs, rhs in
            let lhsLength = lhs.original.trimmingCharacters(in: .whitespacesAndNewlines).count
            let rhsLength = rhs.original.trimmingCharacters(in: .whitespacesAndNewlines).count
            if lhsLength != rhsLength {
                return lhsLength > rhsLength
            }
            if !lhs.original.utf8.elementsEqual(rhs.original.utf8) {
                return lhs.original.utf8.lexicographicallyPrecedes(rhs.original.utf8)
            }
            return !lhs.isRegex && rhs.isRegex
        }
    }

    /// Spellings that LLM post-processing must preserve: enabled terms plus the target
    /// spellings of enabled corrections, de-duplicated case- and diacritic-insensitively
    /// (terms win ties) and sorted for a stable prompt.
    ///
    /// Every LLM workflow run asks for it before the request is sent. Folding and the
    /// locale-aware sort take 3–4 µs per entry, so the result is kept until the
    /// entries are loaded again or the locale changes.
    func vocabularyForPrompt(limit: Int = 400) -> [String] {
        let localeIdentifier = Locale.current.identifier
        if let cache = promptVocabularyCache,
           cache.generation == entriesGeneration,
           cache.localeIdentifier == localeIdentifier,
           cache.limit == limit {
            return cache.vocabulary
        }

        var seenKeys = Set<String>()
        func spellings(_ candidates: [String]) -> [String] {
            var result: [String] = []
            for candidate in candidates {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                guard seenKeys.insert(key).inserted else { continue }
                result.append(trimmed)
            }
            return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        let ownTerms = terms.filter { $0.source != .contacts }
        let primary = spellings(ownTerms.map(\.original) + corrections.compactMap { correction in
            correction.replacement.map {
                correction.isRegex ? Self.expandedRegexReplacement($0) : $0
            }
        })
        // Names from Contacts only fill the room the user's own spellings leave.
        var vocabulary = Array(primary.prefix(limit))
        if vocabulary.count < limit {
            let names = spellings(terms.filter { $0.source == .contacts }.map(\.original))
            vocabulary = (vocabulary + names.prefix(limit - vocabulary.count))
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        promptVocabularyCache = (entriesGeneration, localeIdentifier, limit, vocabulary)
        return vocabulary
    }

    /// Writes a dictated email address from the dictionary in its written form, such as
    /// `Anna at Example Labs dot com` -> `anna@examplelabs.com`. Enabled terms and the targets
    /// of enabled plain corrections count as known addresses.
    func rewriteSpokenEmailAddresses(in text: String) -> String {
        spokenEmailAddressRewriter().rewrite(text)
    }

    /// Like `rewriteSpokenEmailAddresses(in:)` for consecutive segments of one transcript: an
    /// address that continues into the next segment is not cut short.
    func rewriteSpokenEmailAddresses(inSegments segments: [String]) -> [String] {
        spokenEmailAddressRewriter().rewrite(segments: segments)
    }

    private func spokenEmailAddressRewriter() -> SpokenEmailAddressRewriter {
        if let cache = spokenEmailAddressRewriterCache, cache.generation == entriesGeneration {
            return cache.rewriter
        }
        let rewriter = SpokenEmailAddressRewriter(
            addresses: terms.map(\.original) + corrections.filter { !$0.isRegex }.compactMap(\.replacement)
        )
        spokenEmailAddressRewriterCache = (entriesGeneration, rewriter)
        return rewriter
    }

    /// Drops the comma between a greeting and a name at the start of a line (`Hi, Pratik` →
    /// `Hi Pratik`). Enabled terms, names from Contacts included, count as names.
    func removeGreetingCommas(in text: String) -> String {
        if let cache = greetingCommaRewriterCache, cache.generation == entriesGeneration {
            return cache.rewriter.rewrite(text)
        }
        let rewriter = GreetingCommaRewriter(names: terms.map(\.original))
        greetingCommaRewriterCache = (entriesGeneration, rewriter)
        return rewriter.rewrite(text)
    }

    /// Puts a greeting and the sign-off at the end of a dictated message on lines of their own.
    /// Enabled terms, names from Contacts included, count as names.
    func breakGreetingLines(in text: String, language: String?) -> String {
        if let cache = greetingLineBreakerCache, cache.generation == entriesGeneration {
            return cache.breaker.rewrite(text, language: language)
        }
        let breaker = GreetingLineBreaker(names: terms.map(\.original))
        greetingLineBreakerCache = (entriesGeneration, breaker)
        return breaker.rewrite(text, language: language)
    }

    /// Apply all enabled corrections to related text fields while counting each correction once.
    func applyCorrections(to texts: [String], deferUsageCountSave: Bool = false, language: String? = nil) -> [String] {
        var countedCorrectionIDs = Set<UUID>()
        return applyCorrections(
            to: texts,
            deferUsageCountSave: deferUsageCountSave,
            countedCorrectionIDs: &countedCorrectionIDs,
            language: language
        )
    }

    private func applyCorrections(
        to texts: [String],
        deferUsageCountSave: Bool,
        countedCorrectionIDs: inout Set<UUID>,
        language: String?
    ) -> [String] {
        var results = texts.map(CorrectionTarget.init)
        var needsSave = false
        var regexBudget = RegexCorrectionBudget()
        let hanScript = HanScriptReading(language: language, texts: texts)

        for correction in preparedCorrections {
            guard let replacement = correction.replacement else { continue }

            var correctionWasApplied = false
            var correctionResults = results
            var interrupted = false
            for index in results.indices {
                let before = results[index]
                guard let application = applyCorrection(
                    correction, to: before, replacement: replacement, hanScript: hanScript, regexBudget: &regexBudget
                ) else {
                    interrupted = true
                    break
                }
                // A rule that ran keeps its result even when it is canonically equal to the
                // input, for example a composed replacement of a decomposed original.
                if application.ran {
                    correctionResults[index] = CorrectionTarget(application.text)
                }
                correctionWasApplied = correctionWasApplied || application.text != before.text
            }
            // A timed-out rule must not leave the full transcript and its segments inconsistent.
            guard !interrupted else {
                logger.notice("Regex correction interrupted; skipped rule \(correction.id, privacy: .public)")
                continue
            }
            results = correctionResults

            if correctionWasApplied, countedCorrectionIDs.insert(correction.id).inserted {
                correction.entry.usageCount += 1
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

        return results.map(\.text)
    }

    /// Applies all enabled corrections without touching usage counters, for text that is
    /// prepared repeatedly while recording and will be corrected again when dictation stops.
    func previewCorrections(to text: String, includeRegex: Bool = true, language: String? = nil) -> String {
        var appliedCorrectionIDs = Set<UUID>()
        return previewCorrections(
            to: text,
            appliedCorrectionIDs: &appliedCorrectionIDs,
            includeRegex: includeRegex,
            language: language
        )
    }

    /// Like `previewCorrections(to:)`, and adds the id of every correction that changed the
    /// text to `appliedCorrectionIDs`, so a caller can count their usage later with
    /// `recordUsage(ofCorrectionIDs:deferUsageCountSave:)` once the result is actually used.
    func previewCorrections(
        to text: String,
        appliedCorrectionIDs: inout Set<UUID>,
        includeRegex: Bool = true,
        language: String? = nil
    ) -> String {
        var result = CorrectionTarget(text)
        var regexBudget = RegexCorrectionBudget()
        let hanScript = HanScriptReading(language: language, texts: [text])
        for correction in preparedCorrections {
            guard includeRegex || !correction.isRegex else { continue }
            guard let replacement = correction.replacement else { continue }
            guard let application = applyCorrection(
                correction, to: result, replacement: replacement, hanScript: hanScript, regexBudget: &regexBudget
            ) else {
                logger.notice("Regex correction interrupted; skipped rule \(correction.id, privacy: .public)")
                continue
            }
            if application.text != result.text {
                appliedCorrectionIDs.insert(correction.id)
            }
            if application.ran {
                result = CorrectionTarget(application.text)
            }
        }
        return result.text
    }

    /// Counts one use for each enabled correction whose id is in `correctionIDs`.
    func recordUsage(ofCorrectionIDs correctionIDs: Set<UUID>, deferUsageCountSave: Bool) {
        guard !correctionIDs.isEmpty else { return }
        var needsSave = false
        for correction in corrections where correctionIDs.contains(correction.id) {
            correction.usageCount += 1
            needsSave = true
        }
        guard needsSave else { return }
        if deferUsageCountSave {
            hasDeferredUsageCountChanges = true
        } else {
            saveUsageCounts()
        }
    }

    /// Saves usage counters left unsaved by `applyCorrections(to:deferUsageCountSave:)`.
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

    /// Text that corrections are applied to, with an NSString copy for the quick check
    /// whether a rule's original occurs at all. Searching a Swift string bridges it to
    /// UTF-16 for every rule, and most rules of a dictionary do not occur in a text.
    private struct CorrectionTarget {
        let text: String
        private let searchText: NSString
        /// `Locale.current`, bridged once per text: bridging it for every rule took longer
        /// than searching a dictation for the rule.
        private let currentLocale: CFLocale

        init(_ text: String) {
            self.text = text
            searchText = NSString(string: text)
            currentLocale = Locale.current as NSLocale as CFLocale
        }

        /// The same search the replacement starts with, so a miss means it would
        /// return the text unchanged. This is what `NSString.range(of:options:range:locale:)`
        /// runs; without `.literal` it compares non-literally.
        func contains(_ original: String, caseSensitive: Bool, usesCurrentLocale: Bool) -> Bool {
            var flags: CFStringCompareFlags = .compareNonliteral
            if !caseSensitive {
                flags.insert(.compareCaseInsensitive)
            }
            return CFStringFindWithOptionsAndLocale(
                searchText,
                original as CFString,
                CFRange(location: 0, length: searchText.length),
                flags,
                usesCurrentLocale ? currentLocale : nil,
                nil
            )
        }
    }

    private struct PreparedCorrection {
        let entry: DictionaryEntry
        let id: UUID
        let original: String
        let replacement: String?
        let isRegex: Bool
        let caseSensitive: Bool
        let matchPolicy: DictionaryCorrectionMatchPolicy

        init(_ entry: DictionaryEntry) {
            self.entry = entry
            id = entry.id
            original = entry.original
            replacement = entry.replacement
            isRegex = entry.isRegex
            caseSensitive = entry.caseSensitive
            matchPolicy = DictionaryService.matchPolicy(forOriginal: entry.original)
        }
    }

    /// The text after applying one rule, or nil when a regex rule ran out of time.
    /// `ran` is false when the quick check found no occurrence and the text is the
    /// unchanged input.
    private func applyCorrection(
        _ correction: PreparedCorrection,
        to target: CorrectionTarget,
        replacement: String,
        hanScript: HanScriptReading,
        regexBudget: inout RegexCorrectionBudget
    ) -> (text: String, ran: Bool)? {
        let text = target.text
        if correction.isRegex {
            guard let regex = regexCorrections[correction.id] else { return (text, false) }
            return regexBudget.perform { deadline in
                Self.replacingRegexMatches(regex, in: text, with: replacement, deadline: deadline)
            }.map { ($0, true) }
        }

        switch correction.matchPolicy {
        case .exact:
            return (textMatches(text, correction.original, caseSensitive: correction.caseSensitive) ? replacement : text, true)
        case .boundary:
            let original = correction.original
            let caseSensitive = correction.caseSensitive
            guard target.contains(original, caseSensitive: caseSensitive, usesCurrentLocale: true) else {
                return (text, false)
            }
            return (replacingBoundaryMatches(
                of: original,
                in: text,
                with: replacement,
                caseSensitive: caseSensitive,
                hanScript: hanScript
            ), true)
        case .substring:
            let options: String.CompareOptions = correction.caseSensitive ? [] : [.caseInsensitive]
            guard target.contains(
                correction.original,
                caseSensitive: correction.caseSensitive,
                usesCurrentLocale: false
            ) else { return (text, false) }
            let contexts = Self.reexpansionContexts(of: correction.original, in: replacement, options: options, locale: nil)
            guard !contexts.isEmpty else {
                if correction.caseSensitive {
                    return (text.replacingOccurrences(of: correction.original, with: replacement), true)
                }
                return (text.replacingOccurrences(
                    of: correction.original,
                    with: replacement,
                    options: .caseInsensitive
                ), true)
            }
            var result = ""
            var searchStart = text.startIndex
            while let range = text.range(of: correction.original, options: options, range: searchStart..<text.endIndex),
                  range.lowerBound < range.upperBound {
                result += text[searchStart..<range.lowerBound]
                let alreadyCorrected = Self.isWithinExistingReplacement(
                    range,
                    in: text,
                    contexts: contexts,
                    options: options,
                    locale: nil
                )
                result += alreadyCorrected ? String(text[range]) : replacement
                searchStart = range.upperBound
            }
            result += text[searchStart..<text.endIndex]
            return (result, true)
        }
    }

    /// Windows uses literal replacement text (including $1), with a small set of
    /// whitespace escapes. Keep this opt-in so existing literal corrections stay unchanged.
    private static func expandedRegexReplacement(_ replacement: String) -> String {
        var result = ""
        var characters = replacement.makeIterator()
        while let character = characters.next() {
            guard character == "\\", let escaped = characters.next() else {
                result.append(character)
                continue
            }
            switch escaped {
            case "s": result.append(" ")
            case "n": result.append("\n")
            case "r": result.append("\r")
            case "t": result.append("\t")
            case "\\": result.append("\\")
            default:
                result.append("\\")
                result.append(escaped)
            }
        }
        return result
    }

    private static func replacingRegexMatches(
        _ regex: NSRegularExpression,
        in text: String,
        with replacement: String,
        deadline: ContinuousClock.Instant
    ) -> String? {
        // The remaining portion of the shared 250 ms matching budget covers this call.
        // Progress callbacks interrupt a single pathological match as well.
        guard ContinuousClock.now < deadline else { return nil }
        let source = text as NSString
        let replacement = expandedRegexReplacement(replacement)
        var result = ""
        var endOfLastMatch = 0
        var interrupted = false
        regex.enumerateMatches(
            in: text,
            options: [.reportProgress, .reportCompletion],
            range: NSRange(location: 0, length: source.length)
        ) { match, flags, stop in
            guard ContinuousClock.now < deadline, !flags.contains(.internalError) else {
                interrupted = true
                stop.pointee = true
                return
            }
            guard let match else { return }
            result += source.substring(with: NSRange(location: endOfLastMatch, length: match.range.location - endOfLastMatch))
            result += replacement
            endOfLastMatch = NSMaxRange(match.range)
        }
        guard !interrupted else { return nil }
        result += source.substring(from: endOfLastMatch)
        return result
    }

    /// Where the original re-matches inside its own replacement: the replacement text before
    /// and after each such match. Found with the correction's own matching semantics, so a
    /// case-folded match counts too (`Strasse` matches inside `Straße.`). A match that spans
    /// the whole replacement is skipped: re-applying it reproduces the replacement, which is
    /// why case-only corrections (`rake` -> `RAKE`) need no protection. Empty when a
    /// repeated pass cannot expand the text.
    private struct ReexpansionContext {
        let prefix: String
        let suffix: String
    }

    private static func reexpansionContexts(
        of original: String,
        in replacement: String,
        options: String.CompareOptions,
        locale: Locale?
    ) -> [ReexpansionContext] {
        guard !original.isEmpty, !replacement.isEmpty else { return [] }
        let wholeReplacement = replacement.startIndex..<replacement.endIndex
        var contexts: [ReexpansionContext] = []
        var searchStart = replacement.startIndex
        while searchStart < replacement.endIndex,
              let range = replacement.range(
                  of: original,
                  options: options,
                  range: searchStart..<replacement.endIndex,
                  locale: locale
              ) {
            if range != wholeReplacement {
                contexts.append(ReexpansionContext(
                    prefix: String(replacement[..<range.lowerBound]),
                    suffix: String(replacement[range.upperBound...])
                ))
            }
            searchStart = replacement.index(after: range.lowerBound)
        }
        return contexts
    }

    /// Whether the match of the original at `range` already sits inside the replacement: for
    /// one of the places the original re-matches inside the replacement, the text before and
    /// after the match equals the replacement text before and after it. Replacing such a match
    /// again would expand text that is already corrected (`GitHub.com.com`, `Straße..`, or a
    /// run of hyphens that grows on every pass, including where two corrected runs meet). Text
    /// that already reads as the replacement is treated as corrected even when it was
    /// dictated that way.
    private static func isWithinExistingReplacement(
        _ range: Range<String.Index>,
        in text: String,
        contexts: [ReexpansionContext],
        options: String.CompareOptions,
        locale: Locale?
    ) -> Bool {
        // Anchored searches rather than Character offsets: under case folding the text can
        // spell a context with a different number of Characters (`ss` for `ß`).
        for context in contexts {
            let prefixMatches = context.prefix.isEmpty || text.range(
                of: context.prefix,
                options: options.union([.anchored, .backwards]),
                range: text.startIndex..<range.lowerBound,
                locale: locale
            ) != nil
            guard prefixMatches else { continue }
            let suffixMatches = context.suffix.isEmpty || text.range(
                of: context.suffix,
                options: options.union(.anchored),
                range: range.upperBound..<text.endIndex,
                locale: locale
            ) != nil
            if suffixMatches {
                return true
            }
        }
        return false
    }

    nonisolated private static func matchPolicy(forOriginal original: String) -> DictionaryCorrectionMatchPolicy {
        let original = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty else { return .exact }
        return original.containsWordLikeCharacter ? .boundary : .substring
    }

    private func textMatches(_ text: String, _ original: String, caseSensitive: Bool) -> Bool {
        if caseSensitive {
            return text == original
        }
        return text.compare(original, options: [.caseInsensitive], locale: .current) == .orderedSame
    }

    private func replacingBoundaryMatches(
        of original: String,
        in text: String,
        with replacement: String,
        caseSensitive: Bool,
        hanScript: HanScriptReading
    ) -> String {
        let boundaryOriginal = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !original.isEmpty, !boundaryOriginal.isEmpty else { return text }

        var result = ""
        var searchStart = text.startIndex
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        let contexts = Self.reexpansionContexts(of: original, in: replacement, options: options, locale: .current)

        while let range = text.range(of: original, options: options, range: searchStart..<text.endIndex, locale: .current) {
            guard range.lowerBound < range.upperBound else { break }
            let boundaryRange = boundaryEvaluationRange(for: range, in: text)

            if boundaryRange.lowerBound < boundaryRange.upperBound,
               !Self.isWithinExistingReplacement(range, in: text, contexts: contexts, options: options, locale: .current),
               isBoundaryMatch(boundaryRange, in: text, original: boundaryOriginal, hanScript: hanScript) {
                let resolvedReplacement = boundaryReplacement(
                    for: range,
                    in: text,
                    replacement: replacement,
                    lowerLimit: searchStart
                )
                result += text[searchStart..<resolvedReplacement.range.lowerBound]
                result += resolvedReplacement.text
                searchStart = resolvedReplacement.range.upperBound
            } else {
                result += text[searchStart..<range.upperBound]
                searchStart = range.upperBound
            }
        }

        result += text[searchStart..<text.endIndex]
        return result
    }

    private func boundaryReplacement(
        for range: Range<String.Index>,
        in text: String,
        replacement: String,
        lowerLimit: String.Index
    ) -> (range: Range<String.Index>, text: String) {
        guard replacement.isEmpty else { return (range, replacement) }

        let deletionRange = emptyBoundaryReplacementRange(for: range, in: text, lowerLimit: lowerLimit)
        return (deletionRange, separatorAfterDeleting(deletionRange, in: text))
    }

    private func emptyBoundaryReplacementRange(
        for range: Range<String.Index>,
        in text: String,
        lowerLimit: String.Index
    ) -> Range<String.Index> {
        var lowerBound = range.lowerBound
        var upperBound = range.upperBound

        if upperBound < text.endIndex, text[upperBound].isWhitespace {
            while upperBound < text.endIndex, text[upperBound].isWhitespace {
                upperBound = text.index(after: upperBound)
            }
        } else if shouldConsumeLeadingWhitespace(for: range, in: text) {
            while lowerBound > lowerLimit {
                let previous = text.index(before: lowerBound)
                guard text[previous].isWhitespace else { break }
                lowerBound = previous
            }
        }

        return lowerBound..<upperBound
    }

    private func shouldConsumeLeadingWhitespace(for range: Range<String.Index>, in text: String) -> Bool {
        guard range.lowerBound < range.upperBound else { return false }
        let lastMatchedIndex = text.index(before: range.upperBound)
        return !text[lastMatchedIndex].isWhitespace || range.upperBound == text.endIndex
    }

    private func separatorAfterDeleting(_ range: Range<String.Index>, in text: String) -> String {
        let previous = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
        let next = range.upperBound < text.endIndex ? text[range.upperBound] : nil

        if previous?.isLatinOrNumber == true && next?.isLatinOrNumber == true {
            return " "
        }

        if previous?.keepsFollowingWordSeparatedAfterDeletion == true && next?.isLatinOrNumber == true {
            return " "
        }

        return ""
    }

    private func boundaryEvaluationRange(for range: Range<String.Index>, in text: String) -> Range<String.Index> {
        var lowerBound = range.lowerBound
        var upperBound = range.upperBound

        while lowerBound < upperBound, text[lowerBound].isWhitespace {
            lowerBound = text.index(after: lowerBound)
        }

        while lowerBound < upperBound {
            let previous = text.index(before: upperBound)
            guard text[previous].isWhitespace else { break }
            upperBound = previous
        }

        return lowerBound..<upperBound
    }

    private func isBoundaryMatch(
        _ range: Range<String.Index>,
        in text: String,
        original: String,
        hanScript: HanScriptReading
    ) -> Bool {
        let previous = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
        let next = range.upperBound < text.endIndex ? text[range.upperBound] : nil

        if original.isAllKatakana {
            return previous?.isKatakana != true && next?.isKatakana != true
        }

        if original.isAllLatinOrNumber {
            return previous?.isLatinOrNumber != true && next?.isLatinOrNumber != true
        }

        // Chinese writes words without spaces or particles between them, so a Han neighbour
        // does not mean the match sits inside a longer word. Text without kana is read as
        // Chinese unless the dictation's language is Japanese; Japanese text keeps the rule
        // below, which protects kanji compounds such as `東京駅`. A single Han character stays
        // on that rule too: it occurs inside countless words.
        if original.count > 1, original.isAllHan,
           previous?.isWordLike == true || next?.isWordLike == true,
           hanScript.readsHanAsChinese {
            return isChineseWordMatch(range, in: text)
        }

        let startsAtBoundary = previous?.isWordLike != true || previous?.isJapaneseParticleBoundary == true
        let endsAtBoundary = next?.isWordLike != true ||
            next?.isJapaneseParticleBoundary == true ||
            (original.count > 1 && String(text[range.upperBound...]).startsWithJapaneseParticleBoundary)
        return startsAtBoundary && endsAtBoundary
    }

    /// How corrections read Han text without kana. Decided once for the related texts of one
    /// call, a transcript and its segments, so they all get the same spelling.
    private final class HanScriptReading {
        private let isJapanese: Bool
        private let texts: [String]
        private var textsContainKana: Bool?

        init(language: String?, texts: [String]) {
            isJapanese = PunctuationLanguageNormalizer.normalize(language) == "ja"
            self.texts = texts
        }

        /// Whether a Han original matches where Chinese word segmentation finds whole words:
        /// the language is unknown or not Japanese, and none of the texts holds kana. With
        /// Japanese, kanji compounds stay whole also without kana, so `東京` does not match in
        /// `東京駅`. The texts are searched for kana at the first match that needs it.
        var readsHanAsChinese: Bool {
            if isJapanese { return false }
            if let textsContainKana { return !textsContainKana }
            let containsKana = texts.contains(where: \.containsKana)
            textsContainKana = containsKana
            return !containsKana
        }
    }

    /// Characters of context on each side of a match that Chinese word segmentation sees.
    private static let chineseSegmentationContext = 32

    /// Whether Chinese word segmentation puts a word boundary at both ends of the match, so
    /// the match is one or more whole words. `章伟` matches in `今天找章伟确认一下需求`
    /// (`今天/找/章/伟/确认/…`) but not in `章伟明` (`章/伟明`) or `老章伟大的地方`
    /// (`老/章/伟大/…`). Only the run of word-like characters around the match is
    /// segmented, up to `chineseSegmentationContext` characters on each side.
    private func isChineseWordMatch(_ range: Range<String.Index>, in text: String) -> Bool {
        var lowerBound = range.lowerBound
        var contextCount = 0
        while lowerBound > text.startIndex, contextCount < Self.chineseSegmentationContext {
            let previous = text.index(before: lowerBound)
            guard text[previous].isWordLike else { break }
            lowerBound = previous
            contextCount += 1
        }

        var upperBound = range.upperBound
        contextCount = 0
        while upperBound < text.endIndex,
              contextCount < Self.chineseSegmentationContext,
              text[upperBound].isWordLike {
            text.formIndex(after: &upperBound)
            contextCount += 1
        }

        let run = String(text[lowerBound..<upperBound])
        let matchStart = text.utf16.distance(from: lowerBound, to: range.lowerBound)
        let matchEnd = text.utf16.distance(from: lowerBound, to: range.upperBound)

        let tokenizer = chineseWordTokenizer ?? {
            let tokenizer = NLTokenizer(unit: .word)
            // Set before the first string. Set after it, the first segmentation ignores the
            // language and splits `東京都` as `東京/都` instead of `東/京都`.
            tokenizer.setLanguage(.simplifiedChinese)
            chineseWordTokenizer = tokenizer
            return tokenizer
        }()
        tokenizer.string = run

        // A match end is a boundary unless a word extends across it.
        var isWordMatch = true
        tokenizer.enumerateTokens(in: run.startIndex..<run.endIndex) { tokenRange, _ in
            let tokenStart = run.utf16.distance(from: run.startIndex, to: tokenRange.lowerBound)
            let tokenEnd = run.utf16.distance(from: run.startIndex, to: tokenRange.upperBound)
            if (tokenStart < matchStart && matchStart < tokenEnd) || (tokenStart < matchEnd && matchEnd < tokenEnd) {
                isWordMatch = false
                return false
            }
            return tokenEnd < matchEnd
        }
        return isWordMatch
    }

    /// Add a correction learned from history edits
    func learnCorrection(original: String, replacement: String) {
        _ = learnCorrections([CorrectionSuggestion(original: original, replacement: replacement)])
    }

    /// Batch add corrections learned from user edits. Existing corrections are never overwritten.
    @discardableResult
    func learnCorrections(_ suggestions: [CorrectionSuggestion]) -> [LearnedDictionaryCorrection] {
        learnCorrectionsWithResult(suggestions).learnedCorrections
    }

    /// Typed variant used by automatic learning to distinguish duplicates from storage failures.
    func learnCorrectionsWithResult(_ suggestions: [CorrectionSuggestion]) -> DictionaryCorrectionLearningResult {
        guard !suggestions.isEmpty else {
            return DictionaryCorrectionLearningResult(learnedCorrections: [], duplicateCount: 0, failed: false)
        }
        guard let context = modelContext else {
            return DictionaryCorrectionLearningResult(learnedCorrections: [], duplicateCount: 0, failed: true)
        }

        var existingOriginals = Set(
            entries
                .filter { $0.type == .correction && !$0.isRegex }
                .map { $0.original.lowercased() }
        )
        let now = Date()
        var learned: [LearnedDictionaryCorrection] = []
        var duplicateCount = 0

        for suggestion in suggestions {
            let original = suggestion.original.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = suggestion.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            let originalKey = original.lowercased()

            guard !original.isEmpty,
                  originalKey != replacement.lowercased() else {
                continue
            }
            guard !existingOriginals.contains(originalKey) else {
                duplicateCount += 1
                continue
            }

            let entry = DictionaryEntry(
                type: .correction,
                original: original,
                replacement: replacement,
                caseSensitive: false,
                source: .autoLearned,
                createdAt: now,
                updatedAt: now
            )
            context.insert(entry)
            existingOriginals.insert(originalKey)
            learned.append(LearnedDictionaryCorrection(
                id: entry.id,
                original: original,
                replacement: replacement
            ))
        }

        guard !learned.isEmpty else {
            return DictionaryCorrectionLearningResult(
                learnedCorrections: [],
                duplicateCount: duplicateCount,
                failed: false
            )
        }

        do {
            try context.save()
            loadEntries()
            return DictionaryCorrectionLearningResult(
                learnedCorrections: learned,
                duplicateCount: duplicateCount,
                failed: false
            )
        } catch {
            context.rollback()
            logger.error("Failed to learn corrections: \(error.localizedDescription)")
            return DictionaryCorrectionLearningResult(
                learnedCorrections: [],
                duplicateCount: duplicateCount,
                failed: true
            )
        }
    }

    /// Atomically adds a reviewed training term and its flat manual corrections.
    /// Existing corrections are re-checked immediately before saving and are never overwritten.
    func applyDictionaryTraining(
        canonicalWord rawCanonicalWord: String,
        approvedCandidates rawCandidates: [String]
    ) throws -> DictionaryTrainingCommitResult {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }

        let canonicalWord = rawCanonicalWord.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !canonicalWord.isEmpty else {
            return DictionaryTrainingCommitResult(
                addedTerm: false,
                addedCorrections: [],
                duplicateCorrections: [],
                conflictingCorrections: []
            )
        }

        let canonicalKey = canonicalWord.folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: .current
        )
        let termExists = entries.contains {
            $0.type == .term &&
                $0.original.folding(
                    options: [.caseInsensitive, .diacriticInsensitive],
                    locale: .current
                ) == canonicalKey
        }
        let addedTerm = !termExists
        let now = Date()

        if addedTerm {
            context.insert(DictionaryEntry(
                type: .term,
                original: canonicalWord,
                source: .manual,
                createdAt: now,
                updatedAt: now
            ))
        }

        let existingCorrections = entries.filter { $0.type == .correction && !$0.isRegex }
        var seenCandidateKeys = Set<String>()
        var addedCorrections: [String] = []
        var duplicateCorrections: [String] = []
        var conflictingCorrections: [String] = []

        for rawCandidate in rawCandidates {
            let candidate = rawCandidate.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateKey = candidate.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: .current
            )
            guard !candidate.isEmpty,
                  candidateKey != canonicalKey,
                  seenCandidateKeys.insert(candidateKey).inserted else {
                continue
            }

            if let existing = existingCorrections.first(where: {
                $0.original.folding(
                    options: [.caseInsensitive, .diacriticInsensitive],
                    locale: .current
                ) == candidateKey
            }) {
                let existingReplacementKey = (existing.replacement ?? "").folding(
                    options: [.caseInsensitive, .diacriticInsensitive],
                    locale: .current
                )
                if existingReplacementKey == canonicalKey {
                    duplicateCorrections.append(candidate)
                } else {
                    conflictingCorrections.append(candidate)
                }
                continue
            }

            context.insert(DictionaryEntry(
                type: .correction,
                original: candidate,
                replacement: canonicalWord,
                caseSensitive: false,
                source: .manual,
                createdAt: now,
                updatedAt: now
            ))
            addedCorrections.append(candidate)
        }

        guard addedTerm || !addedCorrections.isEmpty else {
            return DictionaryTrainingCommitResult(
                addedTerm: false,
                addedCorrections: [],
                duplicateCorrections: duplicateCorrections,
                conflictingCorrections: conflictingCorrections
            )
        }

        do {
            #if DEBUG
            try trainingSaveOverride?()
            #endif
            try context.save()
            loadEntries()
            return DictionaryTrainingCommitResult(
                addedTerm: addedTerm,
                addedCorrections: addedCorrections,
                duplicateCorrections: duplicateCorrections,
                conflictingCorrections: conflictingCorrections
            )
        } catch {
            context.rollback()
            loadEntries()
            logger.error("Failed to apply dictionary training: \(error.localizedDescription)")
            throw DictionaryServiceMutationError.saveFailed(error)
        }
    }

    func undoLearnedCorrections(_ learned: [LearnedDictionaryCorrection]) {
        guard let context = modelContext, !learned.isEmpty else { return }

        let learnedByID = Dictionary(uniqueKeysWithValues: learned.map { ($0.id, $0) })
        let entriesToDelete = entries.filter { entry in
            guard entry.type == .correction,
                  let learned = learnedByID[entry.id] else {
                return false
            }

            return entry.original == learned.original &&
                (entry.replacement ?? "") == learned.replacement
        }

        guard !entriesToDelete.isEmpty else { return }

        for entry in entriesToDelete {
            context.delete(entry)
        }

        do {
            try context.save()
            loadEntries()
        } catch {
            logger.error("Failed to undo learned corrections: \(error.localizedDescription)")
        }
    }

    func upsertAPICorrection(original: String, replacement: String, caseSensitive: Bool, isRegex: Bool = false) throws {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }
        invalidateEntryDerivedCaches()

        if let entry = apiCorrection(original: original, isRegex: isRegex) {
            entry.original = original
            entry.replacement = replacement
            entry.caseSensitive = caseSensitive
            entry.isRegex = isRegex
            entry.isEnabled = true
            entry.source = .manual
            entry.updatedAt = UserDataSyncDate.ofEntryChange(after: entry.effectiveUpdatedAt)
        } else {
            let now = Date()
            let entry = DictionaryEntry(
                type: .correction,
                original: original,
                replacement: replacement,
                caseSensitive: caseSensitive,
                isRegex: isRegex,
                isEnabled: true,
                source: .manual,
                createdAt: now,
                updatedAt: now
            )
            context.insert(entry)
        }

        do {
            try context.save()
            loadEntries()
        } catch {
            logger.error("Failed to upsert correction: \(error.localizedDescription)")
            throw DictionaryServiceMutationError.saveFailed(error)
        }
    }

    func deleteAPICorrection(original: String, isRegex: Bool = false) throws -> Bool {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }

        guard let entry = apiCorrection(original: original, isRegex: isRegex) else {
            return false
        }

        context.delete(entry)

        do {
            try context.save()
            loadEntries()
            return true
        } catch {
            logger.error("Failed to delete correction: \(error.localizedDescription)")
            throw DictionaryServiceMutationError.saveFailed(error)
        }
    }

    private func apiCorrection(original: String, isRegex: Bool) -> DictionaryEntry? {
        entries.first { entry in
            guard entry.type == .correction, entry.isRegex == isRegex else { return false }
            // Preserve the API's Unicode case folding for literals; regex identity is exact.
            return isRegex ? entry.original.utf8.elementsEqual(original.utf8)
                : entry.original.caseInsensitiveCompare(original) == .orderedSame
        }
    }

    func userDataSyncEntries(
        excludingTermItemIDs: Set<String> = [],
        excludingCorrectionItemIDs: Set<String> = []
    ) -> [UserDataSyncDictionaryEntry] {
        entries.compactMap { entry in
            let itemID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.type, original: entry.original, isRegex: entry.isRegex)
            if entry.type == .term, excludingTermItemIDs.contains(itemID) {
                return nil
            }
            if entry.type == .correction, excludingCorrectionItemIDs.contains(itemID) {
                return nil
            }

            return UserDataSyncDictionaryEntry(
                entryType: UserDataSyncDictionaryEntryType(entry.type),
                original: entry.original,
                replacement: entry.type == .correction ? (entry.replacement ?? "") : nil,
                caseSensitive: entry.caseSensitive,
                isEnabled: entry.isEnabled,
                isRegex: entry.isRegex,
                source: entry.source == .manual ? nil : entry.source,
                ctcMinSimilarity: entry.type == .term
                    ? entry.ctcMinSimilarity
                    : nil,
                createdAt: entry.createdAt,
                updatedAt: entry.effectiveUpdatedAt
            )
        }
    }

    func applyUserDataSyncMutations(_ mutations: [UserDataSyncMutation]) throws {
        guard let context = modelContext else {
            throw DictionaryServiceMutationError.unavailable
        }
        guard !mutations.isEmpty else { return }
        invalidateEntryDerivedCaches()
        var index = UserDataSyncItemIndex(entries, itemID: Self.syncItemID)

        for mutation in mutations {
            switch mutation {
            case .upsertDictionary(let synced):
                upsertSyncedDictionaryEntry(synced, index: &index, context: context)
            case .restoreLegacyDictionaryRegex(let synced):
                // Restore the mode in place so local identity and usage survive the upgrade.
                guard let entry = entries.first(where: {
                    $0.type == .correction && !$0.isRegex && synced.isRegex
                        && $0.original.utf8.elementsEqual(synced.original.utf8)
                        && $0.replacement == synced.replacement && $0.effectiveUpdatedAt == synced.updatedAt
                        && $0.caseSensitive == synced.caseSensitive && $0.isEnabled == synced.isEnabled
                }) else { continue }
                if entries.contains(where: { $0.isRegex && $0.original.utf8.elementsEqual(synced.original.utf8) }) {
                    index.remove(entry)
                    context.delete(entry)
                } else {
                    let previousID = Self.syncItemID(entry)
                    entry.isRegex = true
                    index.reindex(entry, previousID: previousID)
                }
            case .deleteDictionary(let itemID):
                if let entry = index.first(withID: itemID) {
                    index.remove(entry)
                    context.delete(entry)
                }
            case .upsertSnippet,
                 .restoreSnippetTags,
                 .deleteSnippet,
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
            loadEntries()
        } catch {
            logger.error("Failed to apply dictionary sync mutations: \(error.localizedDescription)")
            throw DictionaryServiceMutationError.saveFailed(error)
        }
    }

    private static func syncItemID(_ entry: DictionaryEntry) -> String {
        UserDataSyncIdentity.dictionaryItemID(entryType: entry.type, original: entry.original, isRegex: entry.isRegex)
    }

    private func upsertSyncedDictionaryEntry(
        _ synced: UserDataSyncDictionaryEntry,
        index: inout UserDataSyncItemIndex<DictionaryEntry>,
        context: ModelContext
    ) {
        guard synced.isRegexPatternSupported else { return }
        let targetType = DictionaryEntryType(synced.entryType)
        let targetID = UserDataSyncIdentity.dictionaryItemID(entryType: synced.entryType, original: synced.original, isRegex: synced.isRegex)
        let replacement = targetType == .correction ? (synced.replacement ?? "") : nil

        if let entry = index.first(withID: targetID, where: { $0.type == targetType }) {
            let previousID = Self.syncItemID(entry)
            defer { index.reindex(entry, previousID: previousID) }
            entry.original = synced.original
            entry.replacement = replacement
            entry.caseSensitive = synced.caseSensitive
            entry.isRegex = targetType == .correction && synced.isRegex
            entry.isEnabled = synced.isEnabled
            entry.source = synced.source ?? .manual
            if targetType == .correction {
                entry.ctcMinSimilarity = nil
            } else if synced.ctcMinSimilarityFieldPresent {
                entry.ctcMinSimilarity = synced.ctcMinSimilarity
            }
            entry.updatedAt = synced.updatedAt
            return
        }

        let entry = DictionaryEntry(
            type: targetType,
            original: synced.original,
            replacement: replacement,
            caseSensitive: synced.caseSensitive,
            isRegex: synced.isRegex,
            isEnabled: synced.isEnabled,
            ctcMinSimilarity: targetType == .term
                ? synced.ctcMinSimilarity
                : nil,
            source: synced.source ?? .manual,
            createdAt: synced.createdAt,
            updatedAt: synced.updatedAt
        )
        context.insert(entry)
        index.insert(entry)
    }

    private static func normalizedCtcMinSimilarity(_ value: Float?) -> Float? {
        guard let value, value.isFinite else { return nil }
        return Swift.min(Swift.max(value, 0), 1)
    }

}

private extension Character {
    var isKatakana: Bool {
        unicodeScalars.allSatisfy { scalar in
            (0x30A0...0x30FF).contains(Int(scalar.value)) ||
            (0x31F0...0x31FF).contains(Int(scalar.value)) ||
            (0xFF66...0xFF9D).contains(Int(scalar.value))
        }
    }

    var isLatinOrNumber: Bool {
        unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.value < 0x3000 }
    }

    /// A Han ideograph, as used in Chinese and in Japanese kanji.
    var isHan: Bool {
        unicodeScalars.allSatisfy { scalar in
            (0x3400...0x4DBF).contains(Int(scalar.value)) ||
            (0x4E00...0x9FFF).contains(Int(scalar.value)) ||
            (0xF900...0xFAFF).contains(Int(scalar.value)) ||
            (0x20000...0x323AF).contains(Int(scalar.value))
        }
    }

    var isWordLike: Bool {
        unicodeScalars.contains { scalar in
            CharacterSet.alphanumerics.contains(scalar) ||
            (0x3040...0x30FF).contains(Int(scalar.value)) ||
            (0x3400...0x9FFF).contains(Int(scalar.value)) ||
            (0xF900...0xFAFF).contains(Int(scalar.value)) ||
            (0x20000...0x323AF).contains(Int(scalar.value)) ||
            (0xFF66...0xFF9D).contains(Int(scalar.value))
        }
    }

    var keepsFollowingWordSeparatedAfterDeletion: Bool {
        switch self {
        case ",", ".", "!", "?", ";", ":":
            return true
        default:
            return false
        }
    }

    var isJapaneseParticleBoundary: Bool {
        guard unicodeScalars.count == 1, let scalar = unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3067, // で
             0x306B, // に
             0x306E, // の
             0x306F, // は
             0x3092, // を
             0x304C, // が
             0x3082, // も
             0x3068, // と
             0x3078, // へ
             0x3088: // よ
            return true
        default:
            return false
        }
    }
}

private extension String {
    var startsWithJapaneseParticleBoundary: Bool {
        [
            "から",
            "まで",
            "より",
            "には",
            "では",
            "にも",
            "でも",
            "とは",
            "との",
            "へは",
            "への",
            "だけ",
            "など",
        ].contains { hasPrefix($0) }
    }

    var containsWordLikeCharacter: Bool {
        contains { $0.isWordLike }
    }

    var isAllKatakana: Bool {
        !isEmpty && allSatisfy { character in
            character.isKatakana || character.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
        }
    }

    var isAllHan: Bool {
        !isEmpty && allSatisfy(\.isHan)
    }

    /// Whether the text holds hiragana or katakana. Scans scalars rather than Characters,
    /// which is much faster for a long transcript.
    var containsKana: Bool {
        unicodeScalars.contains(where: \.isKana)
    }

    var isAllLatinOrNumber: Bool {
        !isEmpty && allSatisfy { character in
            character.isLatinOrNumber || character.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
        }
    }
}

private extension Unicode.Scalar {
    /// Hiragana or katakana. The katakana middle dot (U+30FB) is left out: Chinese text
    /// uses it between the parts of foreign names.
    var isKana: Bool {
        switch value {
        case 0x3041...0x309F, 0x30A1...0x30FA, 0x30FC...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9D:
            return true
        default:
            return false
        }
    }
}

extension TranscriptionResult {
    /// Writes dictated dictionary addresses and applies the corrections, in the order the
    /// dictation pipeline uses. `language` is the transcript's language code, if known.
    @MainActor
    func applyingCorrections(using dictionaryService: DictionaryService, language: String?) -> TranscriptionResult {
        let segmentTexts = dictionaryService.rewriteSpokenEmailAddresses(inSegments: segments.map(\.text))
        let correctedTexts = dictionaryService.applyCorrections(
            to: [dictionaryService.rewriteSpokenEmailAddresses(in: text)] + segmentTexts,
            language: language
        )
        let correctedSegments = zip(segments, correctedTexts.dropFirst()).map { segment, correctedText in
            TranscriptionSegment(
                text: correctedText,
                start: segment.start,
                end: segment.end,
                speakerLabel: segment.speakerLabel,
                speakerConfidence: segment.speakerConfidence
            )
        }

        return TranscriptionResult(
            text: correctedTexts.first ?? text,
            detectedLanguage: detectedLanguage,
            duration: duration,
            processingTime: processingTime,
            engineUsed: engineUsed,
            segments: joiningSegmentsSplitInsideCorrections(
                correctedSegments,
                uncorrected: segmentTexts,
                correctedText: correctedTexts.first ?? text,
                using: dictionaryService,
                language: language
            ),
            words: words
        )
    }

    /// Joins neighbouring segments when a correction matched across their boundary, such as
    /// `Fennel` | `Bay`. The transcript by speaker is built from the segments, so it would
    /// otherwise bring back the text that the correction replaced. Other segments keep their times.
    @MainActor
    private func joiningSegmentsSplitInsideCorrections(
        _ corrected: [TranscriptionSegment],
        uncorrected: [String],
        correctedText: String,
        using dictionaryService: DictionaryService,
        language: String?
    ) -> [TranscriptionSegment] {
        func letters(_ string: String) -> String { String(string.filter { !$0.isWhitespace }) }
        let transcript = letters(correctedText)
        guard letters(corrected.map(\.text).joined()) != transcript else { return corrected }

        let trimmed = uncorrected.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        // Chinese and Japanese segments follow each other without a space.
        let separator = trimmed.joined() == text.trimmingCharacters(in: .whitespacesAndNewlines) ? "" : " "
        var joined: [TranscriptionSegment] = []
        var lastUncorrected = ""
        for (segment, next) in zip(corrected, trimmed) {
            if let last = joined.last, last.speakerLabel == segment.speakerLabel {
                let both = lastUncorrected + separator + next
                let correctedBoth = dictionaryService.previewCorrections(to: both, language: language)
                // A rule for the end of a text matches in every segment. Only what the whole
                // transcript also holds is a correction across the boundary.
                if letters(correctedBoth) != letters(last.text + segment.text),
                   transcript.contains(letters(correctedBoth)) {
                    joined[joined.count - 1] = TranscriptionSegment(
                        text: correctedBoth,
                        start: last.start,
                        end: segment.end,
                        speakerLabel: last.speakerLabel,
                        speakerConfidence: last.speakerConfidence
                    )
                    lastUncorrected = both
                    continue
                }
            }
            joined.append(segment)
            lastUncorrected = next
        }
        return joined
    }
}
