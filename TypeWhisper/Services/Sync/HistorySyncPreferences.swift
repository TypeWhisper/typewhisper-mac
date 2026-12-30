import Combine
import Foundation

@MainActor
final class HistorySyncPreferences: ObservableObject {
    private enum Keys {
        static let enabled = "premiumSync.historyEnabled"
        static let audioEnabled = "premiumSync.historyAudioEnabled"
        static let audioReceiveSince = "premiumSync.historyAudioReceiveSince"
        static let explicitDeletions = "premiumSync.historyExplicitDeletions"
        static let suppressedRecordIDs = "premiumSync.historySuppressedRecordIDs"
        static let suppressedOwnTextUpdates = "premiumSync.historySuppressedOwnTextUpdates"
        static let deviceID = "premiumSync.historyDeviceID"
    }

    private let defaults: UserDefaults
    let deviceID: String

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.enabled) }
    }
    @Published var isAudioEnabled: Bool {
        didSet {
            defaults.set(isAudioEnabled, forKey: Keys.audioEnabled)
            if isAudioEnabled {
                if !oldValue || audioReceiveSince == nil {
                    let enabledAt = Date()
                    audioReceiveSince = enabledAt
                    defaults.set(enabledAt, forKey: Keys.audioReceiveSince)
                }
            } else {
                audioReceiveSince = nil
                defaults.removeObject(forKey: Keys.audioReceiveSince)
            }
        }
    }
    @Published private(set) var audioReceiveSince: Date?
    @Published private(set) var explicitDeletions: [String: Date]
    @Published private(set) var suppressedRecordIDs: [String: Date]
    // Keep prune dates in the original journal so older versions can still read and expire it.
    private var suppressedOwnTextUpdates: [String: Date]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedDeviceID = defaults.string(forKey: Keys.deviceID)
        deviceID = storedDeviceID ?? UUID().uuidString.lowercased()
        if storedDeviceID == nil {
            defaults.set(deviceID, forKey: Keys.deviceID)
        }
        isEnabled = defaults.bool(forKey: Keys.enabled)
        let storedAudioEnabled = defaults.bool(forKey: Keys.audioEnabled)
        isAudioEnabled = storedAudioEnabled
        if storedAudioEnabled {
            if let stored = defaults.object(forKey: Keys.audioReceiveSince) as? Date {
                audioReceiveSince = stored
            } else {
                let enabledAt = Date()
                audioReceiveSince = enabledAt
                defaults.set(enabledAt, forKey: Keys.audioReceiveSince)
            }
        } else {
            audioReceiveSince = nil
        }
        explicitDeletions = Self.decode(
            [String: Date].self,
            from: defaults.data(forKey: Keys.explicitDeletions)
        ) ?? [:]
        suppressedOwnTextUpdates = Self.decode(
            [String: Date].self, from: defaults.data(forKey: Keys.suppressedOwnTextUpdates)
        ) ?? [:]
        let storedSuppressions = defaults.data(forKey: Keys.suppressedRecordIDs)
        if let timestamped = Self.decode([String: Date].self, from: storedSuppressions) {
            suppressedRecordIDs = timestamped
        } else {
            suppressedRecordIDs = Dictionary(
                uniqueKeysWithValues: (Self.decode([String].self, from: storedSuppressions) ?? [])
                    .map { ($0, Date()) }
            )
        }
        pruneExpiredJournals()
    }

    func shouldReceiveSynchronizedAudio(createdAt: Date) -> Bool {
        guard isAudioEnabled, let audioReceiveSince else { return false }
        // Allow a small cross-device clock and sync-start tolerance without backfilling old audio.
        return createdAt >= audioReceiveSince.addingTimeInterval(-5 * 60)
    }

    func recordExplicitDeletions(_ deletions: [UUID: Date]) {
        // Changing an entry of a published dictionary copies all of it, so the entries
        // go into local copies, which are published once.
        var explicitDeletions = explicitDeletions
        var suppressedRecordIDs = suppressedRecordIDs
        for (recordID, date) in deletions {
            let key = recordID.uuidString.lowercased()
            explicitDeletions[key] = date
            suppressedRecordIDs.removeValue(forKey: key)
        }
        self.explicitDeletions = explicitDeletions
        self.suppressedRecordIDs = suppressedRecordIDs
        persistJournal()
    }

    func recordRetentionPrune(_ recordID: UUID, at date: Date = Date()) {
        recordRetentionPrunes([recordID], at: date)
    }

    func recordRetentionPrunes(_ recordIDs: [UUID], ownTextUpdates: [UUID: Date] = [:], at date: Date = Date()) {
        var suppressedRecordIDs = suppressedRecordIDs
        for recordID in recordIDs {
            let key = recordID.uuidString.lowercased()
            suppressedOwnTextUpdates[key] = ownTextUpdates[recordID]
            suppressedRecordIDs[key] = date
        }
        self.suppressedRecordIDs = suppressedRecordIDs
        persistJournal()
    }

    func isSuppressed(_ recordID: UUID) -> Bool {
        suppressedRecordIDs[recordID.uuidString.lowercased()] != nil
    }

    /// True for a record that retention removed here, or that was deleted here after the change.
    /// At the precision of the sync files, whose dates have decided between the two before.
    func ignoresChange(to recordID: UUID, at date: Date) -> Bool {
        isSuppressed(recordID)
            || explicitDeletions[recordID.uuidString.lowercased()].map {
                HistoryService.isSyncedDate($0, laterThan: date)
            } == true
    }

    /// A fresh edit restores an own text, even if it was made before this Mac pruned the text.
    /// Takes all edits of a sync pass, so the journal is published and written once.
    func restoreEditedOwnTexts(_ edits: [UUID: Date]) {
        let days = defaults.integer(forKey: UserDefaultsKeys.historyRetentionDays)
        let cutoff = days > 0 ? Calendar.current.date(byAdding: .day, value: -days, to: Date()) : nil
        var suppressedRecordIDs = suppressedRecordIDs
        for (recordID, date) in edits {
            let key = recordID.uuidString.lowercased()
            guard let prunedAt = suppressedRecordIDs[key],
                  HistoryService.isSyncedDate(date, laterThan: suppressedOwnTextUpdates[key] ?? prunedAt),
                  cutoff.map({ date >= $0 }) ?? true,
                  explicitDeletions[key].map({ HistoryService.isSyncedDate($0, laterThan: date) }) != true
            else { continue }
            suppressedRecordIDs.removeValue(forKey: key)
        }
        guard suppressedRecordIDs.count != self.suppressedRecordIDs.count else { return }
        self.suppressedRecordIDs = suppressedRecordIDs
        persistJournal()
    }

    func restoreSuppressedHistory() {
        suppressedRecordIDs.removeAll()
        persistJournal()
    }

    func removeDeletion(_ recordID: UUID) {
        explicitDeletions.removeValue(forKey: recordID.uuidString.lowercased())
        persistJournal()
    }

    private func pruneExpiredJournals(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-90 * 24 * 60 * 60)
        explicitDeletions = explicitDeletions.filter { $0.value >= cutoff }
        suppressedRecordIDs = suppressedRecordIDs.filter { $0.value >= cutoff }
        persistJournal()
    }

    private func persistJournal() {
        suppressedOwnTextUpdates = suppressedOwnTextUpdates.filter { suppressedRecordIDs[$0.key] != nil }
        let encoder = JSONEncoder()
        guard let deletionsData = try? encoder.encode(explicitDeletions),
              let updatesData = try? encoder.encode(suppressedOwnTextUpdates),
              let suppressionsData = try? encoder.encode(suppressedRecordIDs) else {
            return
        }
        defaults.set(deletionsData, forKey: Keys.explicitDeletions)
        defaults.set(suppressionsData, forKey: Keys.suppressedRecordIDs)
        defaults.set(updatesData, forKey: Keys.suppressedOwnTextUpdates)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data?) -> T? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
