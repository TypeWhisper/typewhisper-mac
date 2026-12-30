import Foundation

enum CloudFolderSyncProvider: String, Equatable, Sendable {
    case iCloudDrive = "iCloud Drive"
    case oneDrive = "OneDrive"
    case dropbox = "Dropbox"
    case custom = "Custom Folder"

    var displayName: String {
        switch self {
        case .iCloudDrive:
            String(localized: "iCloud Drive")
        case .oneDrive:
            String(localized: "OneDrive")
        case .dropbox:
            String(localized: "Dropbox")
        case .custom:
            String(localized: "Custom Folder")
        }
    }

    static func detect(folderURL: URL) -> CloudFolderSyncProvider {
        let path = folderURL.path.lowercased()
        if path.contains("mobile documents") || path.contains("icloud drive") {
            return .iCloudDrive
        }
        if path.contains("onedrive") {
            return .oneDrive
        }
        if path.contains("dropbox") {
            return .dropbox
        }
        return .custom
    }
}

struct CloudFolderSyncState: Codable, Equatable, Sendable {
    var deviceId: String
    var knownLocalItemIDs: Set<String>
    var exportedItemVersions: [String: String]
    var appliedOperationIDs: Set<String>
    var lastSyncAt: Date?
    var historyGeneration: String
    /// Passes since the last complete one that started to write operations, each as the
    /// timestamp its file names begin with. The values above only describe complete passes;
    /// what these passes published is read from their files.
    var unfinishedPasses: [String]

    init(
        deviceId: String = UUID().uuidString,
        knownLocalItemIDs: Set<String> = [],
        exportedItemVersions: [String: String] = [:],
        appliedOperationIDs: Set<String> = [],
        lastSyncAt: Date? = nil,
        historyGeneration: String = "history-v1",
        unfinishedPasses: [String] = []
    ) {
        self.deviceId = deviceId
        self.knownLocalItemIDs = knownLocalItemIDs
        self.exportedItemVersions = exportedItemVersions
        self.appliedOperationIDs = appliedOperationIDs
        self.lastSyncAt = lastSyncAt
        self.historyGeneration = historyGeneration
        self.unfinishedPasses = unfinishedPasses
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId
        case knownLocalItemIDs
        case exportedItemVersions
        case appliedOperationIDs
        case lastSyncAt
        /// The same with its fraction of a second. Earlier versions expect whole seconds in
        /// `lastSyncAt` and would start over with a state they cannot read.
        case lastSyncTime
        case historyGeneration
        case unfinishedPasses
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId)
            ?? UUID().uuidString
        knownLocalItemIDs = try container.decodeIfPresent(
            Set<String>.self,
            forKey: .knownLocalItemIDs
        ) ?? []
        exportedItemVersions = try container.decodeIfPresent(
            [String: String].self,
            forKey: .exportedItemVersions
        ) ?? [:]
        appliedOperationIDs = try container.decodeIfPresent(
            Set<String>.self,
            forKey: .appliedOperationIDs
        ) ?? []
        let lastSyncTime = try container.decodeIfPresent(TimeInterval.self, forKey: .lastSyncTime)
        lastSyncAt = try lastSyncTime.map(Date.init(timeIntervalSinceReferenceDate:))
            ?? container.decodeIfPresent(Date.self, forKey: .lastSyncAt)
        historyGeneration = try container.decodeIfPresent(
            String.self,
            forKey: .historyGeneration
        ) ?? "history-v1"
        unfinishedPasses = try container.decodeIfPresent(
            [String].self,
            forKey: .unfinishedPasses
        ) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(knownLocalItemIDs, forKey: .knownLocalItemIDs)
        try container.encode(exportedItemVersions, forKey: .exportedItemVersions)
        try container.encode(appliedOperationIDs, forKey: .appliedOperationIDs)
        try container.encodeIfPresent(lastSyncAt, forKey: .lastSyncAt)
        try container.encodeIfPresent(lastSyncAt?.timeIntervalSinceReferenceDate, forKey: .lastSyncTime)
        try container.encode(historyGeneration, forKey: .historyGeneration)
        try container.encode(unfinishedPasses, forKey: .unfinishedPasses)
    }
}

struct CloudFolderSyncResult: Equatable, Sendable {
    let operationsRead: Int
    let operationsWritten: Int
    let mutationsApplied: Int
    let syncedAt: Date
    let diagnostics: [CloudFolderSyncDiagnostic]
    let devices: [CloudFolderSyncDeviceRecord]
    /// Package listing taken before the operations were read, so later remote changes differ from it.
    let packageFingerprint: CloudFolderSyncPackageFingerprint?
    /// Set when applied remote changes must be republished by another sync, even though the
    /// package did not change since this one.
    let requiresFollowUpSync: Bool
    /// When the first operation held back for its date can take part, even though the package
    /// did not change since this sync.
    let heldBackUntil: Date?
}

struct CloudFolderSyncDiagnostic: Equatable, Sendable {
    enum Kind: String, Sendable {
        case unreadableFile
        case malformedOperation
        case malformedDevice
        case unsupportedSchema
        case audioTransferFailed
    }
    let kind: Kind
    let fileName: String

    /// Failures that can clear up while the file keeps its size and modification date, such as
    /// restored permissions or a cloud placeholder that finished downloading.
    var isTransient: Bool {
        kind == .unreadableFile || kind == .audioTransferFailed
    }
}

struct CloudFolderSyncManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let createdBy: String
    let updatedAt: Date
}

struct CloudFolderSyncDeviceRecord: Codable, Equatable, Sendable {
    let deviceId: String
    let historyOriginDeviceID: String?
    let platform: String
    let appVersion: String
    let updatedAt: Date
    let name: String?
    /// What this device's version syncs beyond the base schema; nil from older versions.
    let capabilities: [String]?

    /// The device reads and writes the `transcript` and `speakers` history components.
    static let speakerTranscriptCapability = "history.transcript.v1"

    var syncsSpeakerTranscripts: Bool {
        capabilities?.contains(Self.speakerTranscriptCapability) == true
    }

    init(
        deviceId: String,
        historyOriginDeviceID: String? = nil,
        platform: String,
        appVersion: String,
        updatedAt: Date,
        name: String? = nil,
        capabilities: [String]? = nil
    ) {
        self.deviceId = deviceId
        self.historyOriginDeviceID = historyOriginDeviceID
        self.platform = platform
        self.appVersion = appVersion
        self.updatedAt = updatedAt
        self.name = name
        self.capabilities = capabilities
    }
}

struct CloudFolderSyncOperation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case upsert
        case delete
    }

    let schemaVersion: Int
    let operationId: String
    let deviceId: String
    let collection: UserDataSyncCollection
    var itemId: String
    let kind: Kind
    let updatedAt: Date
    let deletedAt: Date?
    var dictionary: UserDataSyncDictionaryEntry?
    let snippet: UserDataSyncSnippet?
    let historyPayloadVersion: Int?
    let historyGeneration: String?
    let historyComponent: UserDataSyncHistoryComponent?
    let historyContent: UserDataSyncHistoryContentV1?
    let historyInbox: UserDataSyncHistoryInboxV1?
    let historyAudio: UserDataSyncHistoryAudioV1?
    var historyTranscript: UserDataSyncHistoryTranscriptV1? = nil
    var historySpeakers: UserDataSyncHistorySpeakersV1? = nil

    static func upsertDictionary(
        _ entry: UserDataSyncDictionaryEntry,
        itemID: String,
        deviceId: String,
        operationId: String = UUID().uuidString
    ) -> CloudFolderSyncOperation {
        CloudFolderSyncOperation(
            schemaVersion: entry.isRegex ? 2 : 1,
            operationId: operationId,
            deviceId: deviceId,
            collection: .dictionary,
            itemId: itemID,
            kind: .upsert,
            updatedAt: entry.updatedAt,
            deletedAt: nil,
            dictionary: entry,
            snippet: nil,
            historyPayloadVersion: nil,
            historyGeneration: nil,
            historyComponent: nil,
            historyContent: nil,
            historyInbox: nil,
            historyAudio: nil
        )
    }

    static func upsertSnippet(
        _ snippet: UserDataSyncSnippet,
        itemID: String,
        deviceId: String,
        operationId: String = UUID().uuidString
    ) -> CloudFolderSyncOperation {
        CloudFolderSyncOperation(
            schemaVersion: 1,
            operationId: operationId,
            deviceId: deviceId,
            collection: .snippets,
            itemId: itemID,
            kind: .upsert,
            updatedAt: snippet.updatedAt,
            deletedAt: nil,
            dictionary: nil,
            snippet: snippet,
            historyPayloadVersion: nil,
            historyGeneration: nil,
            historyComponent: nil,
            historyContent: nil,
            historyInbox: nil,
            historyAudio: nil
        )
    }

    static func upsertHistory(
        itemID: String,
        component: UserDataSyncHistoryComponent,
        generation: String,
        deviceId: String,
        content: UserDataSyncHistoryContentV1? = nil,
        inbox: UserDataSyncHistoryInboxV1? = nil,
        audio: UserDataSyncHistoryAudioV1? = nil,
        transcript: UserDataSyncHistoryTranscriptV1? = nil,
        speakers: UserDataSyncHistorySpeakersV1? = nil,
        operationId: String = UUID().uuidString
    ) -> CloudFolderSyncOperation {
        let updatedAt = content?.updatedAt ?? inbox?.updatedAt ?? audio?.updatedAt
            ?? transcript?.updatedAt ?? speakers?.updatedAt ?? .distantPast
        return CloudFolderSyncOperation(
            schemaVersion: 1,
            operationId: operationId,
            deviceId: deviceId,
            collection: .history,
            itemId: itemID,
            kind: .upsert,
            updatedAt: updatedAt,
            deletedAt: nil,
            dictionary: nil,
            snippet: nil,
            historyPayloadVersion: 1,
            historyGeneration: generation,
            historyComponent: component,
            historyContent: content,
            historyInbox: inbox,
            historyAudio: audio,
            historyTranscript: transcript,
            historySpeakers: speakers
        )
    }

    static func delete(
        collection: UserDataSyncCollection,
        itemID: String,
        deviceId: String,
        deletedAt: Date,
        operationId: String = UUID().uuidString
    ) -> CloudFolderSyncOperation {
        CloudFolderSyncOperation(
            schemaVersion: itemID.hasPrefix(UserDataSyncIdentity.regexCorrectionPrefix) ? 2 : 1,
            operationId: operationId,
            deviceId: deviceId,
            collection: collection,
            itemId: itemID,
            kind: .delete,
            updatedAt: deletedAt,
            deletedAt: deletedAt,
            dictionary: nil,
            snippet: nil,
            historyPayloadVersion: collection == .history ? 1 : nil,
            historyGeneration: nil,
            historyComponent: nil,
            historyContent: nil,
            historyInbox: nil,
            historyAudio: nil
        )
    }

    static func deleteHistory(
        recordID: UUID,
        generation: String,
        deviceId: String,
        deletedAt: Date,
        operationId: String = UUID().uuidString
    ) -> CloudFolderSyncOperation {
        let itemID = UserDataSyncIdentity.historyItemID(recordID: recordID)
        return CloudFolderSyncOperation(
            schemaVersion: 1,
            operationId: operationId,
            deviceId: deviceId,
            collection: .history,
            itemId: itemID,
            kind: .delete,
            updatedAt: deletedAt,
            deletedAt: deletedAt,
            dictionary: nil,
            snippet: nil,
            historyPayloadVersion: 1,
            historyGeneration: generation,
            historyComponent: nil,
            historyContent: nil,
            historyInbox: nil,
            historyAudio: nil
        )
    }
}

enum CloudFolderSyncError: LocalizedError {
    case missingStore
    case notEntitled
    case incompleteMigrationHistory
    case newerPackageFormat

    var errorDescription: String? {
        switch self {
        case .missingStore:
            String(localized: "TypeWhisper user data is unavailable.")
        case .notEntitled:
            String(localized: "Cloud Folder Sync requires an active Premium entitlement.")
        case .incompleteMigrationHistory:
            String(localized: "Previously synced correction files are missing or unreadable. Wait for your cloud provider to download them, or choose a new sync folder if the old files were deleted.")
        case .newerPackageFormat:
            String(localized: "A newer version of TypeWhisper changed this sync folder. Update TypeWhisper on this Mac to keep syncing.")
        }
    }
}

enum CloudFolderSyncEngine {
    private static let packageDirectoryName = "typewhisper-sync"
    private static let manifestFileName = "manifest.json"
    private static let packageFormatVersion = 1
    private static let devicesDirectoryName = "devices"
    private static let operationsDirectoryName = "ops"
    private static let assetsDirectoryName = "assets"
    private static let tombstoneRetentionInterval: TimeInterval = 90 * 24 * 60 * 60

    /// How far ahead of this Mac's clock a date may be. Applied at once, a later operation would
    /// outrank every edit until its date. Windows and iOS use the same tolerance.
    private static let futureDateTolerance: TimeInterval = 5 * 60

    static func packageURL(for folderURL: URL) -> URL {
        folderURL.appendingPathComponent(packageDirectoryName, isDirectory: true)
    }

    /// - Parameter saveState: Stores a state the next pass must start from if this one does not
    ///   complete: before anything is written under a new device ID, before the first operation
    ///   is written, before the store deletes entries that another device deleted, and when it
    ///   fails to apply changes. A pass that returns leaves its state in `state`.
    static func sync(
        folderURL: URL,
        store: (any UserDataSyncStore)?,
        state: inout CloudFolderSyncState,
        entitlements: PaidEntitlements,
        historyOriginDeviceID: String? = nil,
        now: Date = Date(),
        cache: CloudFolderSyncCache? = nil,
        saveState: (@MainActor @Sendable (CloudFolderSyncState) -> Void)? = nil,
        afterFileIO: (@Sendable () async -> Void)? = nil
    ) async throws -> CloudFolderSyncResult {
        guard entitlements.canUseCloudFolderSync else {
            throw CloudFolderSyncError.notEntitled
        }
        guard let store else {
            throw CloudFolderSyncError.missingStore
        }

        // Before anything is changed here or in the folder.
        _ = try await Task.detached(priority: .utility) {
            try manifestNeedsWriting(packageURL: packageURL(for: folderURL))
        }.value
        // A new device ID must survive this pass, or an interrupted one leaves a device behind
        // that nobody uses again.
        if state.lastSyncAt == nil { await saveState?(state) }

        let previousState = state
        // Repair modes dropped by a pre-regex Mac before it can republish them as
        // explicit literals. Only already-applied v1 operations and pre-v3 state qualify.
        let migration: (operations: [CloudFolderSyncOperation], rebuildPackage: Bool)
        if previousState.knownLocalItemIDs.contains(where: {
            $0.hasPrefix("dictionary:correction:") &&
                previousState.exportedItemVersions[$0]?.hasPrefix("dictionary-v3|") != true
        }) {
            migration = try await Task.detached(priority: .utility) {
                let operationsURL = packageURL(for: folderURL).appendingPathComponent(operationsDirectoryName)
                let read = FileManager.default.fileExists(atPath: operationsURL.path)
                    ? try readOperations(from: operationsURL, cache: cache ?? CloudFolderSyncCache())
                    : (operations: [], diagnostics: [])
                if !legacyCorrectionHistoryIsComplete(operations: read.operations, state: previousState) {
                    let hasAppliedHistory = read.operations.contains { previousState.appliedOperationIDs.contains($0.operationId) }
                    let unreadableHistory = read.diagnostics.contains { $0.kind == .unreadableFile || $0.kind == .malformedOperation }
                    guard !hasAppliedHistory && !unreadableHistory else {
                        throw CloudFolderSyncError.incompleteMigrationHistory
                    }
                    // No old operations remain in an otherwise readable package.
                    // Republish local data without guessing old regex identities.
                    return (operations: [CloudFolderSyncOperation](), rebuildPackage: true)
                }
                return (operations: read.operations.filter { $0.schemaVersion == 1 }, rebuildPackage: false)
            }.value
        } else {
            migration = (operations: [], rebuildPackage: false)
        }
        let legacyOperations = migration.operations
        let stateSnapshot = previousState
        let preparation = try await MainActor.run {
            let snapshot = store.snapshot()
            let repairs = legacyRegexRepairs(operations: legacyOperations, snapshot: snapshot, state: stateSnapshot)
            guard !repairs.isEmpty else {
                return (snapshot: snapshot, repairs: 0, syncsHistory: store.syncsHistory)
            }
            try store.apply(repairs)
            return (snapshot: store.snapshot(), repairs: repairs.count, syncsHistory: store.syncsHistory)
        }
        let initialSnapshot = preparation.snapshot
        let deviceName = Host.current().localizedName
            ?? ProcessInfo.processInfo.hostName
        // Without a caller-owned cache, a per-sync cache still decodes each file only once.
        let syncCache = cache ?? CloudFolderSyncCache()
        let fileResult = try await Task.detached(priority: .utility) {
            let packageURL = packageURL(for: folderURL)
            let operationsURL = packageURL
                .appendingPathComponent(operationsDirectoryName, isDirectory: true)
            let deviceOperationsURL = operationsURL
                .appendingPathComponent(stateSnapshot.deviceId, isDirectory: true)
            let devicesURL = packageURL
                .appendingPathComponent(devicesDirectoryName, isDirectory: true)

            try FileManager.default.createDirectory(
                at: deviceOperationsURL,
                withIntermediateDirectories: true
            )
            try FileManager.default.createDirectory(
                at: devicesURL,
                withIntermediateDirectories: true
            )
            try writePackageMetadata(
                packageURL: packageURL,
                devicesURL: devicesURL,
                deviceId: stateSnapshot.deviceId,
                historyOriginDeviceID: historyOriginDeviceID,
                deviceName: deviceName,
                now: now
            )

            let unfinishedPasses = try unfinishedPasses(
                of: stateSnapshot, in: deviceOperationsURL, cache: syncCache
            )
            var resumedState = stateSnapshot
            for pass in unfinishedPasses { markPublished(pass, in: &resumedState) }
            let assetPreparation = prepareHistoryAssets(
                in: initialSnapshot,
                packageURL: packageURL,
                generation: stateSnapshot.historyGeneration,
                exportedItemVersions: migration.rebuildPackage ? [:] : resumedState.exportedItemVersions,
                cache: syncCache
            )
            let preparedSnapshot = assetPreparation.snapshot
            let snapshotRecords = records(from: preparedSnapshot)
            // To the lines below, these items were added again after their deletion.
            markPublished(
                PublishedPass(timestamp: operationTimestamp(now), startedAt: now, operations: try deletionsOfChangedItems(
                    in: snapshotRecords, state: resumedState, operationsURL: operationsURL, cache: syncCache
                )),
                in: &resumedState
            )
            let laterDates = laterDatesForReplacements(in: snapshotRecords, state: resumedState, now: now)
            let initialRecords = records(afterApplying: laterDates, to: snapshotRecords)
            var publicationState = stateSnapshot
            if migration.rebuildPackage {
                // Only unchanged regex rules can withdraw their old folded IDs.
                // Changed rules may have replaced literals that still need deleting.
                for record in initialRecords.values {
                    guard let entry = record.dictionary, entry.entryType == .correction, entry.isRegex else { continue }
                    let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)
                    let version = publicationState.exportedItemVersions[oldID]
                    let timestamp = versionString(for: entry.updatedAt)
                    if version == timestamp || version == "dictionary-v2|\(timestamp)" {
                        publicationState.knownLocalItemIDs.remove(oldID)
                    }
                }
                publicationState.exportedItemVersions = [:]
            }
            for pass in unfinishedPasses { markPublished(pass, in: &publicationState) }
            // Versions that do not know the speaker components report them as
            // invalid files, so they are held back while such a device syncs here.
            var withheldKeys = speakerComponentsCanBeWritten(
                devices: (try? readDevices(from: devicesURL))?.devices ?? [],
                ownDeviceId: stateSnapshot.deviceId,
                now: now
            ) ? Set<String>() : Set(initialRecords.filter {
                $0.value.historyComponent == .transcript || $0.value.historyComponent == .speakers
            }.keys)
            // Sent without its recording, audio would make every other device wait for the file in
            // each sync. It goes out once a pass has put the recording there.
            // With audio sync off, audio that was not sent yet waits as well.
            let recordingsToWithhold = assetPreparation.missingRecordings.union(assetPreparation.recordingsKeptHere)
            withheldKeys.formUnion(recordingsToWithhold.map { historyComponentKey(recordID: $0, component: .audio) }.filter {
                publicationState.exportedItemVersions[$0] != initialRecords[$0]?.version
            })

            let localOperations = makeLocalOperations(
                records: initialRecords.filter { !withheldKeys.contains($0.key) },
                deletedHistoryRecords: preparedSnapshot.deletedHistoryRecords,
                state: publicationState,
                legacyRegexItemIDs: legacyRegexItemIDs(from: legacyOperations, state: stateSnapshot),
                now: now
            )
            var writingState = stateSnapshot
            if !localOperations.isEmpty {
                // Saved first: whatever this pass publishes before it ends, its files tell.
                writingState.unfinishedPasses = unfinishedPasses.map(\.timestamp) + [operationTimestamp(now)]
                await saveState?(writingState)
                try write(localOperations, to: deviceOperationsURL, now: now)
            }
            // Where this Mac stands now, before it applies anything it received.
            var publishedState = publicationState
            markPublished(
                PublishedPass(timestamp: operationTimestamp(now), startedAt: now, operations: localOperations),
                in: &publishedState
            )
            publishedState.unfinishedPasses = []
            publishedState.knownLocalItemIDs = Set(initialRecords.keys)

            var fingerprint = packageFingerprint(packageURL: packageURL)
            var readResult = try readOperations(from: operationsURL, cache: syncCache)
            // A file that could not be read might hold an operation the removal has to consider.
            if readResult.diagnostics.isEmpty, removeObsoleteOperations(
                in: deviceOperationsURL,
                deviceId: stateSnapshot.deviceId,
                operations: readResult.operations,
                unfinishedPasses: writingState.unfinishedPasses,
                now: now,
                cache: syncCache
            ) {
                fingerprint = packageFingerprint(packageURL: packageURL)
                readResult = try readOperations(from: operationsURL, cache: syncCache)
            }
            let deviceReadResult = try readDevices(from: devicesURL)
            let acceptedUntil = now.addingTimeInterval(futureDateTolerance)
            let countingEarlyIDs = deletionIDsCountingEarly(
                among: readResult.operations.filter { latestDate(of: $0) > acceptedUntil },
                otherOperations: readResult.operations.filter { latestDate(of: $0) <= acceptedUntil },
                records: initialRecords, state: resumedState, now: now
            )
            func takesPart(_ operation: CloudFolderSyncOperation) -> Bool {
                latestDate(of: operation) <= acceptedUntil || countingEarlyIDs.contains(operation.operationId)
            }
            let operations = readResult.operations.filter(takesPart)
            let heldBackOperations = readResult.operations.filter { !takesPart($0) }
            let winners = winningOperations(from: operations, localRecords: initialRecords)
            // Files round dates to milliseconds, so what this pass has just written can look newer
            // than the item here. Applied, it would bring back an item deleted in the meantime.
            let appliedOperationIDs = resumedState.appliedOperationIDs.union(localOperations.map(\.operationId))
            let mutations = makeMutations(
                from: winners,
                localRecords: initialRecords,
                localDeviceId: stateSnapshot.deviceId,
                appliedOperationIDs: appliedOperationIDs,
                now: now,
                itemIDsEditedHere: Set(heldBackOperations.filter { $0.deviceId == stateSnapshot.deviceId }.map(\.itemId))
            )
            let history = !preparation.syncsHistory ? (mutations: [], waitingOperationIDs: []) : makeHistoryMutations(
                from: winners,
                operations: operations,
                localRecords: initialRecords,
                emptyRecordIDs: initialSnapshot.emptyHistoryRecordIDs,
                withheldKeys: withheldKeys,
                localDeviceId: stateSnapshot.deviceId,
                historyGeneration: stateSnapshot.historyGeneration,
                appliedOperationIDs: appliedOperationIDs,
                now: now
            )
            let receivedMutations = laterDates + mutations + history.mutations
            return (
                deviceOperationsURL: deviceOperationsURL,
                resumedState: resumedState,
                publishedState: publishedState,
                initialRecords: initialRecords,
                recordsToChange: receivedMutations.isEmpty ? [:] : records(
                    from: initialSnapshot.limited(toHistoryRecords: Set(receivedMutations.compactMap(\.historyRecordID)))
                ),
                withheldKeys: withheldKeys,
                missingRecordings: assetPreparation.missingRecordings,
                historyDeletionDates: historyDeletionDates(
                    in: winners.values + heldBackOperations, generation: stateSnapshot.historyGeneration
                ),
                tiedDeletions: tiedDeletions(
                    among: winners, operations: operations, heldBackOperations: heldBackOperations,
                    state: resumedState, appliedOperationIDs: appliedOperationIDs
                ),
                localOperations: localOperations,
                operationsRead: readResult.operations.count,
                operations: operations,
                winners: winners,
                deletionsAhead: (winners.values + heldBackOperations.filter { $0.deviceId == stateSnapshot.deviceId })
                    .filter { $0.kind == .delete && $0.collection != .history && $0.updatedAt > now }
                    .sorted { $0.updatedAt < $1.updatedAt },
                heldBackUntil: heldBackOperations
                    .filter {
                        !resumedState.appliedOperationIDs.contains($0.operationId)
                            && (preparation.syncsHistory || $0.collection != .history)
                    }
                    .map { latestDate(of: $0).addingTimeInterval(-futureDateTolerance) }.min(),
                operationDiagnostics: readResult.diagnostics,
                deviceReadResult: deviceReadResult,
                mutations: receivedMutations,
                waitingOperationIDs: history.waitingOperationIDs,
                assetDiagnostics: assetPreparation.diagnostics,
                packageFingerprint: fingerprint
            )
        }.value
        let operations = fileResult.operations
        let resumedState = fileResult.resumedState

        await afterFileIO?()
        let application = await apply(
            fileResult.mutations, to: store, syncsHistory: preparation.syncsHistory,
            recordsBefore: fileResult.recordsToChange,
            publishedState: fileResult.publishedState, saveState: saveState
        )
        var mutations = application.mutations
        // Without applied mutations the exported state is exactly what this sync read, so the
        // snapshot is only rebuilt when remote changes were applied to the store.
        var synchronizedRecords = fileResult.initialRecords
        if let snapshot = application.snapshot {
            let storedRecords = records(from: snapshot)
            if application.error != nil {
                // The store saves the dictionary, the snippets and History one after another.
                // Entries that did arrive count as synced, or deleting one would not reach the
                // other devices and the next pass would bring it back.
                mutations = Self.mutations(mutations, presentIn: storedRecords)
            }
            // Local edits and deletions made while the files were processed are not exported
            // yet. Only items changed by the applied mutations take their state from the store,
            // so those edits stay pending for the next sync.
            let mutatedKeys = stateKeys(changedBy: mutations)
            synchronizedRecords = synchronizedRecords.filter { !mutatedKeys.contains($0.key) }
            for (key, record) in storedRecords where mutatedKeys.contains(key) {
                synchronizedRecords[key] = record
            }
            // Published local audio descriptors only exist in the prepared snapshot. Keep them
            // exported while their history item survives, or the next sync would republish them.
            for (key, record) in fileResult.initialRecords
            where record.historyComponent == .audio && synchronizedRecords[key] == nil {
                let contentKey = UserDataSyncIdentity.historyStateKey(
                    itemID: record.itemID,
                    component: .content
                )
                if synchronizedRecords[contentKey] != nil {
                    synchronizedRecords[key] = record
                }
            }
        }
        // Not before the items are gone. If the app ended in between, the next pass would take the
        // deletion for one made here and the items for ones added again after it.
        let repeatedDeletions = fileResult.tiedDeletions.filter {
            guard synchronizedRecords[$0.operation.itemId] == nil else { return false }
            return switch $0.repetition {
            case .always: true
            case .ifItemWasHere: fileResult.initialRecords[$0.operation.itemId] != nil
            case .never: false
            }
        }.map {
            CloudFolderSyncOperation.delete(
                collection: $0.operation.collection, itemID: $0.operation.itemId, deviceId: stateSnapshot.deviceId,
                deletedAt: UserDataSyncDate.rightAfter($0.operation.updatedAt)
            )
        }
        if !repeatedDeletions.isEmpty {
            try await Task.detached(priority: .utility) {
                try write(repeatedDeletions, to: fileResult.deviceOperationsURL, now: now)
            }.value
        }
        state.knownLocalItemIDs = Set(synchronizedRecords.keys)
        state.exportedItemVersions = synchronizedRecords.mapValues(\.version)
        if !application.syncsHistory {
            // Without this, everything would be sent again once History sync is back on.
            for (key, version) in resumedState.exportedItemVersions where key.hasPrefix("history:") {
                state.exportedItemVersions[key] = version
            }
        }
        // Withheld components stay pending; only what another device sent counts as exported.
        let receivedKeys = Self.receivedWithholdableKeys(from: mutations)
        for key in fileResult.withheldKeys where !receivedKeys.contains(key) {
            state.exportedItemVersions[key] = fileResult.publishedState.exportedItemVersions[key]
        }
        // What this pass sent can already be replaced or deleted by a newer change it received.
        // Such an item does not count as known just because it was sent, or the next pass would
        // take it for deleted here.
        for operation in fileResult.localOperations {
            let key = operationStateKey(operation)
            if let record = synchronizedRecords[key] {
                state.exportedItemVersions[key] = record.version
            } else if operation.kind == .delete {
                state.exportedItemVersions[key] = versionString(for: operation.updatedAt)
            }
        }
        // An item added again here has to get a later date than its deletion. This Mac knows its
        // own ones also while their date holds them back.
        for deletion in fileResult.deletionsAhead where !state.knownLocalItemIDs.contains(deletion.itemId) {
            state.exportedItemVersions[deletion.itemId] = versionString(for: deletion.updatedAt)
        }
        for deletion in repeatedDeletions {
            state.exportedItemVersions[deletion.itemId] = versionString(for: deletion.updatedAt)
        }
        // A deletion stays in the journal long after it was written. The mark that keeps it from
        // being written again goes together with the journal entry.
        for deletion in initialSnapshot.deletedHistoryRecords {
            let itemID = UserDataSyncIdentity.historyItemID(recordID: deletion.recordID)
            state.exportedItemVersions[historyDeleteStateKey(itemID: itemID)] = historyDeleteVersion(
                deletion, generation: stateSnapshot.historyGeneration
            )
        }
        let republishedItemIDs = dictionaryItemIDsRequiringRepublish(
            afterApplying: mutations,
            legacyRegexEntries: operations
                .filter { $0.schemaVersion == 1 && !resumedState.appliedOperationIDs.contains($0.operationId) }
                .compactMap(\.dictionary).filter(\.isRegex)
        )
        for itemID in republishedItemIDs {
            state.exportedItemVersions.removeValue(forKey: itemID)
        }
        // Names merged from two devices are newer than the ones read and go out again.
        let republishedSpeakerKeys = Self.speakerKeysRequiringRepublish(
            afterApplying: mutations,
            records: synchronizedRecords
        )
        for key in republishedSpeakerKeys {
            state.exportedItemVersions.removeValue(forKey: key)
        }
        let raisedHistoryKeys = Self.raisedHistoryKeys(from: mutations)
        for key in raisedHistoryKeys {
            state.exportedItemVersions.removeValue(forKey: key)
        }
        state.appliedOperationIDs = resumedState.appliedOperationIDs.union(repeatedDeletions.map(\.operationId))
        state.unfinishedPasses = []
        let writtenIDs = Set(fileResult.localOperations.map(\.operationId))
        if let error = application.error {
            // The next pass applies the changes of other devices again.
            state.appliedOperationIDs.formUnion(operations.map(\.operationId).filter(writtenIDs.contains))
            await saveState?(state)
            throw error
        }
        let undecidedOperationIDs = Set(
            fileResult.winners.values.filter { application.itemIDsChangedHere.contains($0.itemId) }.map(\.operationId)
        )
        state.appliedOperationIDs.formUnion(operations.filter { operation in
            guard operationRegexIsSupported(operation) else { return false }
            // Without History sync, its changes stay new until it is on.
            let isWaiting = fileResult.waitingOperationIDs.contains(operation.operationId)
                || undecidedOperationIDs.contains(operation.operationId)
                || (operation.collection == .history && !application.syncsHistory)
            return !isWaiting || writtenIDs.contains(operation.operationId)
        }.map(\.operationId))
        state.appliedOperationIDs.subtract(fileResult.tiedDeletions.flatMap(\.undecidedOperationIDs))
        state.lastSyncAt = now
        // Copying can take a while, and what the pass has applied must not depend on it.
        if !fileResult.missingRecordings.isEmpty { await saveState?(state) }
        let restoration = await restoreRecordings(
            of: fileResult.missingRecordings, from: store, to: packageURL(for: folderURL),
            deletionDates: fileResult.historyDeletionDates, generation: stateSnapshot.historyGeneration,
            cache: syncCache
        )

        return CloudFolderSyncResult(
            operationsRead: fileResult.operationsRead,
            operationsWritten: fileResult.localOperations.count + repeatedDeletions.count,
            mutationsApplied: mutations.count + preparation.repairs,
            syncedAt: now,
            diagnostics: fileResult.operationDiagnostics
                + fileResult.deviceReadResult.diagnostics
                + fileResult.assetDiagnostics
                + restoration.diagnostics,
            devices: fileResult.deviceReadResult.devices,
            packageFingerprint: fileResult.packageFingerprint,
            requiresFollowUpSync: !republishedItemIDs.isEmpty || !republishedSpeakerKeys.isEmpty
                || !raisedHistoryKeys.isEmpty || !application.itemIDsChangedHere.isEmpty
                || !restoration.keys.isDisjoint(with: fileResult.withheldKeys),
            heldBackUntil: fileResult.heldBackUntil
        )
    }

    /// What a pass has changed in the store.
    private struct Application: Sendable {
        let mutations: [UserDataSyncMutation]
        let syncsHistory: Bool
        /// Items edited, added or deleted here while the files were processed. They keep that
        /// change. The next pass sends it, and the newer one wins as for any two changes that
        /// meet in the folder.
        let itemIDsChangedHere: Set<String>
        /// The data right after the mutations, without what is changed here later. `nil` if there
        /// were none.
        let snapshot: UserDataSyncSnapshot?
        let error: (any Error)?
    }

    /// - Parameters:
    ///   - recordsBefore: The records to change, as they were when the pass read them.
    ///   - publishedState: The state without the mutations.
    @MainActor
    private static func apply(
        _ mutations: [UserDataSyncMutation],
        to store: any UserDataSyncStore,
        syncsHistory: Bool,
        recordsBefore: [String: CloudFolderSyncRecord],
        publishedState: CloudFolderSyncState,
        saveState: (@MainActor @Sendable (CloudFolderSyncState) -> Void)?
    ) -> Application {
        // It can be switched off while the files are processed.
        let syncsHistory = syncsHistory && store.syncsHistory
        var mutations = mutations.filter { syncsHistory || $0.historyRecordID == nil }
        var itemIDsChangedHere = Set<String>()
        if !mutations.isEmpty {
            let currentRecords = records(from: store.snapshot(
                ofHistoryRecords: Set(recordsBefore.values.compactMap(\.historyContent?.recordID))
            ))
            let keysChangedHere = stateKeys(changedBy: mutations).filter {
                currentRecords[$0]?.version != recordsBefore[$0]?.version
            }
            itemIDsChangedHere = Set(keysChangedHere.compactMap { (currentRecords[$0] ?? recordsBefore[$0])?.itemID })
            mutations.removeAll { mutation in
                if case .raiseHistoryDates(let recordID, _, _) = mutation {
                    // It counts on the newer parts that now wait.
                    return itemIDsChangedHere.contains(UserDataSyncIdentity.historyItemID(recordID: recordID))
                }
                return !stateKeys(changedBy: [mutation]).isDisjoint(with: keysChangedHere)
            }
        }
        var applyError: (any Error)?
        if !mutations.isEmpty {
            let deletedItemIDs = mutations.compactMap { mutation -> String? in
                switch mutation {
                case .deleteDictionary(let itemID), .deleteSnippet(let itemID): itemID
                default: nil
                }
            }
            if !deletedItemIDs.isEmpty {
                // The app can end before this pass saves its state. Still known, these entries
                // would then count as deleted here, and the next pass would delete them on every
                // device, even if they have been added again. The deletions themselves stay new,
                // so the next pass applies them if the store has not saved them.
                var state = publishedState
                state.knownLocalItemIDs.subtract(deletedItemIDs)
                saveState?(state)
            }
            do { try store.apply(mutations) } catch { applyError = error }
        }
        return Application(
            mutations: mutations, syncsHistory: syncsHistory, itemIDsChangedHere: itemIDsChangedHere,
            snapshot: mutations.isEmpty ? nil : store.snapshot(), error: applyError
        )
    }

    private static func legacyRegexRepairs(
        operations: [CloudFolderSyncOperation],
        snapshot: UserDataSyncSnapshot,
        state: CloudFolderSyncState
    ) -> [UserDataSyncMutation] {
        legacySynchronizedCorrections(from: operations, state: state).values.compactMap { operation in
            guard state.appliedOperationIDs.contains(operation.operationId),
                  let regex = operation.dictionary, regex.isRegex else { return nil }
            let oldID = UserDataSyncIdentity.dictionaryItemID(entryType: regex.entryType, original: regex.original)
            guard state.knownLocalItemIDs.contains(oldID),
                  state.exportedItemVersions[oldID]?.hasPrefix("dictionary-v3|") != true,
                  snapshot.dictionaryEntries.contains(where: { $0.isLegacyLiteralCopy(of: regex) }) else { return nil }
            return .restoreLegacyDictionaryRegex(regex)
        }
    }

    /// A device that has not synced for this long no longer holds speaker components back.
    static let speakerCapabilityDeviceLifetime: TimeInterval = 30 * 24 * 60 * 60

    /// True when every other device that synced recently understands the
    /// `transcript` and `speakers` components.
    static func speakerComponentsCanBeWritten(
        devices: [CloudFolderSyncDeviceRecord],
        ownDeviceId: String,
        now: Date
    ) -> Bool {
        devices
            .filter { $0.deviceId != ownDeviceId }
            .filter { now.timeIntervalSince($0.updatedAt) < speakerCapabilityDeviceLifetime }
            .allSatisfy(\.syncsSpeakerTranscripts)
    }

    static func records(from snapshot: UserDataSyncSnapshot) -> [String: CloudFolderSyncRecord] {
        var records: [String: CloudFolderSyncRecord] = [:]
        for entry in snapshot.dictionaryEntries {
            let itemID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: entry.isRegex)
            merge(
                CloudFolderSyncRecord(
                    collection: .dictionary,
                    itemID: itemID,
                    updatedAt: entry.updatedAt,
                    version: dictionaryVersionString(for: entry),
                    dictionary: entry,
                    snippet: nil,
                    historyComponent: nil,
                    historyContent: nil,
                    historyInbox: nil,
                    historyAudio: nil
                ),
                into: &records
            )
        }
        for snippet in snapshot.snippets {
            let itemID = UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
            merge(
                CloudFolderSyncRecord(
                    collection: .snippets,
                    itemID: itemID,
                    updatedAt: snippet.updatedAt,
                    version: versionString(for: snippet.updatedAt),
                    dictionary: nil,
                    snippet: snippet,
                    historyComponent: nil,
                    historyContent: nil,
                    historyInbox: nil,
                    historyAudio: nil
                ),
                into: &records
            )
        }
        for history in snapshot.historyRecords {
            let itemID = UserDataSyncIdentity.historyItemID(
                recordID: history.content.recordID
            )
            let contentKey = UserDataSyncIdentity.historyStateKey(
                itemID: itemID,
                component: .content
            )
            records[contentKey] = CloudFolderSyncRecord(
                collection: .history,
                itemID: itemID,
                updatedAt: history.content.updatedAt,
                version: versionString(for: history.content.updatedAt),
                dictionary: nil,
                snippet: nil,
                historyComponent: .content,
                historyContent: history.content,
                historyInbox: nil,
                historyAudio: nil
            )
            let inboxKey = UserDataSyncIdentity.historyStateKey(
                itemID: itemID,
                component: .inbox
            )
            records[inboxKey] = CloudFolderSyncRecord(
                collection: .history,
                itemID: itemID,
                updatedAt: history.inbox.updatedAt,
                version: versionString(for: history.inbox.updatedAt),
                dictionary: nil,
                snippet: nil,
                historyComponent: .inbox,
                historyContent: nil,
                historyInbox: history.inbox,
                historyAudio: nil
            )
            if let audio = history.audio, audio.isValid {
                let audioKey = UserDataSyncIdentity.historyStateKey(
                    itemID: itemID,
                    component: .audio
                )
                records[audioKey] = CloudFolderSyncRecord(
                    collection: .history,
                    itemID: itemID,
                    updatedAt: audio.updatedAt,
                    version: versionString(for: audio.updatedAt),
                    dictionary: nil,
                    snippet: nil,
                    historyComponent: .audio,
                    historyContent: nil,
                    historyInbox: nil,
                    historyAudio: audio
                )
            }
            if let transcript = history.transcript, transcript.isValid {
                let transcriptKey = UserDataSyncIdentity.historyStateKey(
                    itemID: itemID,
                    component: .transcript
                )
                records[transcriptKey] = CloudFolderSyncRecord(
                    collection: .history,
                    itemID: itemID,
                    updatedAt: transcript.updatedAt,
                    version: versionString(for: transcript.updatedAt),
                    dictionary: nil,
                    snippet: nil,
                    historyComponent: .transcript,
                    historyContent: nil,
                    historyInbox: nil,
                    historyAudio: nil,
                    historyTranscript: transcript
                )
            }
            if let speakers = history.speakers, speakers.isValid {
                let speakersKey = UserDataSyncIdentity.historyStateKey(
                    itemID: itemID,
                    component: .speakers
                )
                records[speakersKey] = CloudFolderSyncRecord(
                    collection: .history,
                    itemID: itemID,
                    updatedAt: speakers.updatedAt,
                    version: versionString(for: speakers.updatedAt),
                    dictionary: nil,
                    snippet: nil,
                    historyComponent: .speakers,
                    historyContent: nil,
                    historyInbox: nil,
                    historyAudio: nil,
                    historySpeakers: speakers
                )
            }
        }
        return records
    }

    private static func records(
        afterApplying mutations: [UserDataSyncMutation],
        to initialRecords: [String: CloudFolderSyncRecord]
    ) -> [String: CloudFolderSyncRecord] {
        var records = initialRecords
        for mutation in mutations {
            switch mutation {
            case .restoreLegacyDictionaryRegex(let entry):
                records.removeValue(forKey: UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original))
                let migrated = Self.records(from: UserDataSyncSnapshot(dictionaryEntries: [entry]))
                records.merge(migrated) { existing, _ in existing }
            case .upsertDictionary(let entry):
                let itemID = UserDataSyncIdentity.dictionaryItemID(
                    entryType: entry.entryType,
                    original: entry.original,
                    isRegex: entry.isRegex
                )
                records[itemID] = Self.records(
                    from: UserDataSyncSnapshot(dictionaryEntries: [entry])
                )[itemID]
            case .deleteDictionary(let itemID), .deleteSnippet(let itemID):
                records.removeValue(forKey: itemID)
            case .upsertSnippet(let snippet):
                let itemID = UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
                records[itemID] = Self.records(
                    from: UserDataSyncSnapshot(snippets: [snippet])
                )[itemID]
            case .restoreSnippetTags(let snippet):
                let itemID = UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
                guard records[itemID]?.snippet?.isTaglessCopy(of: snippet) == true else { break }
                records[itemID] = Self.records(
                    from: UserDataSyncSnapshot(snippets: [snippet])
                )[itemID]
            case .upsertHistoryContent,
                 .upsertHistoryInbox,
                 .upsertHistoryAudio,
                 .upsertHistoryTranscript,
                 .upsertHistorySpeakers,
                 .raiseHistoryDates,
                 .deleteHistory:
                break
            }
        }
        return records
    }

    private static func merge(
        _ candidate: CloudFolderSyncRecord,
        into records: inout [String: CloudFolderSyncRecord]
    ) {
        guard let existing = records[candidate.itemID] else {
            records[candidate.itemID] = candidate
            return
        }

        // Legacy local data can contain duplicates that collapse to one natural sync ID.
        // Keep the newest deterministic record instead of depending on array order.
        if prefers(candidate, over: existing) {
            records[candidate.itemID] = candidate
        }
    }

    private static func prefers(_ candidate: CloudFolderSyncRecord, over existing: CloudFolderSyncRecord) -> Bool {
        if candidate.updatedAt != existing.updatedAt {
            return candidate.updatedAt > existing.updatedAt
        }
        return recordTieBreaker(candidate) > recordTieBreaker(existing)
    }

    private static func recordTieBreaker(_ record: CloudFolderSyncRecord) -> String {
        if let dictionary = record.dictionary {
            let ctcValue = dictionary.ctcMinSimilarity.map {
                String($0)
            } ?? "null"
            return [
                record.collection.rawValue,
                dictionary.entryType.rawValue,
                dictionary.original,
                dictionary.replacement ?? "",
                String(dictionary.caseSensitive),
                String(dictionary.isEnabled),
                String(dictionary.isRegexFieldPresent),
                String(dictionary.isRegex),
                String(dictionary.ctcMinSimilarityFieldPresent),
                ctcValue,
                versionString(for: dictionary.createdAt)
            ].joined(separator: "|")
        }

        if let snippet = record.snippet {
            return [
                record.collection.rawValue,
                snippet.trigger,
                snippet.replacement,
                String(snippet.caseSensitive),
                String(snippet.isEnabled),
                snippet.tags.joined(separator: ","),
                versionString(for: snippet.createdAt)
            ].joined(separator: "|")
        }

        return record.itemID
    }

    /// The items that IDs from schema 1 deletes stand for.
    private struct LegacyItemIDs {
        private var canonicalIDs = Set<String>()
        private var localCanonicalIDs = Set<String>()
        private var canonicalIDsByAlias: [String: Set<String>] = [:]

        init(operations: [CloudFolderSyncOperation], localRecords: [String: CloudFolderSyncRecord] = [:]) {
            for record in localRecords.values {
                remember(dictionary: record.dictionary, snippet: record.snippet)
            }
            localCanonicalIDs = canonicalIDs
            for operation in operations
            where operation.schemaVersion == 1 && operation.kind == .upsert && operationIsValid(operation) {
                remember(
                    dictionary: operation.dictionary,
                    snippet: operation.snippet,
                    transmittedID: operation.itemId
                )
            }
        }

        private mutating func remember(
            dictionary: UserDataSyncDictionaryEntry?,
            snippet: UserDataSyncSnippet?,
            transmittedID: String? = nil
        ) {
            let canonicalID: String
            if let dictionary {
                // Always the folded v1 namespace, never an exact regex ID.
                canonicalID = UserDataSyncIdentity.dictionaryItemID(
                    entryType: dictionary.entryType, original: dictionary.original
                )
            } else if let snippet {
                canonicalID = UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
            } else {
                return
            }
            canonicalIDs.insert(canonicalID)
            for alias in Self.aliases(dictionary: dictionary, snippet: snippet, transmittedID: transmittedID)
            where alias != canonicalID {
                canonicalIDsByAlias[alias, default: []].insert(canonicalID)
            }
        }

        func isAlias(_ itemID: String) -> Bool {
            canonicalIDsByAlias[itemID] != nil
        }

        /// Whether a schema 1 deletion of this ID can mean one of the local items.
        func canMeanALocalItem(_ itemID: String) -> Bool {
            let candidates = canonicalIDsByAlias[itemID, default: []].union([itemID, resolve(itemID)])
            return !candidates.isDisjoint(with: localCanonicalIDs)
        }

        /// The older IDs that `resolve` learns from this upsert.
        static func aliases(of operation: CloudFolderSyncOperation) -> Set<String> {
            guard operation.schemaVersion == 1, operation.kind == .upsert else { return [] }
            return aliases(
                dictionary: operation.dictionary, snippet: operation.snippet, transmittedID: operation.itemId
            )
        }

        private static func aliases(
            dictionary: UserDataSyncDictionaryEntry?,
            snippet: UserDataSyncSnippet?,
            transmittedID: String?
        ) -> Set<String> {
            var aliases = Set([transmittedID].compactMap(\.self))
            if let dictionary {
                aliases.formUnion(UserDataSyncIdentity.legacyDictionaryItemIDs(
                    entryType: dictionary.entryType, original: dictionary.original
                ))
            } else if let snippet {
                aliases.formUnion(UserDataSyncIdentity.legacySnippetItemIDs(trigger: snippet.trigger))
            }
            return aliases
        }

        func resolve(_ itemID: String) -> String {
            // An older client's ID for one entry can be the current ID of another, or stand for
            // several entries. A delete must not reach an entry it may not mean.
            if canonicalIDs.contains(itemID) { return itemID }
            if let candidates = canonicalIDsByAlias[itemID], candidates.count == 1, let canonicalID = candidates.first {
                return canonicalID
            }
            // A v1 Base64URL suffix cannot contain a colon. In schema 1 this tag is
            // part of a raw literal, never an exact-pattern v2 identity.
            guard itemID.hasPrefix(UserDataSyncIdentity.regexCorrectionPrefix) else { return itemID }
            return UserDataSyncIdentity.dictionaryItemID(
                entryType: UserDataSyncDictionaryEntryType.correction,
                original: String(itemID.dropFirst("dictionary:correction:".count))
            )
        }
    }

    private static func legacyWinningOperations(from operations: [CloudFolderSyncOperation]) -> [String: CloudFolderSyncOperation] {
        // Resolve the old namespace before migrating regex upserts. Otherwise an old
        // tombstone or a renamed pattern would resurrect superseded v1 regex records.
        let legacyItemIDs = LegacyItemIDs(operations: operations)
        return operations.filter { $0.schemaVersion == 1 && operationIsValid($0) }
            .reduce(into: [String: CloudFolderSyncOperation]()) { result, operation in
                let key = operation.dictionary.map {
                    UserDataSyncIdentity.dictionaryItemID(entryType: $0.entryType, original: $0.original)
                } ?? legacyItemIDs.resolve(operation.itemId)
                if let existing = result[key], !prefers(operation, over: existing) { return }
                result[key] = operation
            }
    }

    private static func legacySynchronizedCorrections(
        from operations: [CloudFolderSyncOperation], state: CloudFolderSyncState
    ) -> [String: CloudFolderSyncOperation] {
        // Match the actual exported local version. An already-applied tombstone or
        // older upsert can have a later timestamp when device clocks disagree.
        let matching = operations.filter { operation in
            guard operation.schemaVersion == 1, operation.kind == .upsert,
                  state.appliedOperationIDs.contains(operation.operationId),
                  let entry = operation.dictionary, entry.entryType == .correction else { return false }
            let itemID = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)
            guard state.knownLocalItemIDs.contains(itemID), let version = state.exportedItemVersions[itemID] else { return false }
            let timestamp = versionString(for: entry.updatedAt)
            return version == timestamp || version == "dictionary-v2|\(timestamp)"
        }
        return legacyWinningOperations(from: matching)
    }

    private static func legacyCorrectionHistoryIsComplete(
        operations: [CloudFolderSyncOperation], state: CloudFolderSyncState
    ) -> Bool {
        let known = legacySynchronizedCorrections(from: operations, state: state)
        return state.knownLocalItemIDs.allSatisfy { itemID in
            guard itemID.hasPrefix("dictionary:correction:"), !itemID.hasPrefix("dictionary:correction:regex:"),
                  let version = state.exportedItemVersions[itemID], !version.hasPrefix("dictionary-v3|") else { return true }
            // These upserts are never removed, even when unrelated applied tombstones are.
            // Match the last exported version: an older readable operation is not enough.
            guard let operation = known[itemID], operation.kind == .upsert,
                  let entry = operation.dictionary, entry.entryType == .correction else { return false }
            let timestamp = versionString(for: entry.updatedAt)
            return version == timestamp || version == "dictionary-v2|\(timestamp)"
        }
    }

    /// Recover the identity this device last synced, before any local deletion or mode
    /// change. Unseen remote edits must not change which exact pattern that deletion targets.
    private static func legacyRegexItemIDs(
        from operations: [CloudFolderSyncOperation], state: CloudFolderSyncState
    ) -> [String: String] {
        let known = legacySynchronizedCorrections(from: operations, state: state)
        return known.filter {
            state.knownLocalItemIDs.contains($0.key) && state.exportedItemVersions[$0.key]?.hasPrefix("dictionary-v3|") != true
        }.compactMapValues { operation in
            guard operation.kind == .upsert, let entry = operation.dictionary,
                  entry.entryType == .correction, entry.isRegex else { return nil }
            return UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: true)
        }
    }

    static func winningOperations(
        from operations: [CloudFolderSyncOperation],
        localRecords: [String: CloudFolderSyncRecord] = [:]
    ) -> [String: CloudFolderSyncOperation] {
        // Keep migration history readable, but reject unsupported new patterns
        // before they can suppress a valid older correction.
        let operations = withoutDeletionsOfMovedItems(operations.filter(operationRegexIsSupported))
        let legacyWinners = legacyWinningOperations(from: operations)
        let legacyItemIDs = LegacyItemIDs(operations: operations, localRecords: localRecords)
        let legacyRegexCreationDates = legacyRegexCreationDates(in: operations)
        return operations.reduce(into: [:]) { result, operation in
            guard operationSchemaIsSupported(operation) else { return }
            guard operationIsValid(operation) else { return }
            // Earlier versions sent recordings that were still waiting for their text.
            guard operation.historyContent?.textState != .awaited else { return }
            if operation.schemaVersion == 1, operation.kind == .upsert,
               let entry = operation.dictionary, entry.entryType == .correction {
                let oldKey = UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)
                guard legacyWinners[oldKey]?.operationId == operation.operationId else { return }
            }
            var operation = operation
            if operation.schemaVersion == 1, operation.collection != .history, operation.kind == .delete,
               operation.itemId.hasPrefix(UserDataSyncIdentity.regexCorrectionPrefix) || localRecords[operation.itemId] == nil {
                operation.itemId = legacyItemIDs.resolve(operation.itemId)
            }
            if operation.kind == .upsert, let entry = operation.dictionary {
                var effectiveEntry = entry
                // An old peer may omit the mode of a regex entry it previously received.
                // Only change a regex that is here, and never steal an existing literal entry.
                if isChangeOfLegacyRegex(entry, creationDates: legacyRegexCreationDates),
                   localRecords[UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original)] == nil,
                   localRecords[UserDataSyncIdentity.dictionaryItemID(
                       entryType: entry.entryType, original: entry.original, isRegex: true
                   )] != nil {
                    effectiveEntry = entry.preservingRegexMode(true)
                    operation.dictionary = effectiveEntry
                }
                guard effectiveEntry.isRegexPatternSupported else { return }
                operation.itemId = UserDataSyncIdentity.dictionaryItemID(
                    entryType: effectiveEntry.entryType,
                    original: effectiveEntry.original,
                    isRegex: effectiveEntry.isRegex
                )
            }
            if operation.kind == .upsert, operation.collection == .snippets, let snippet = operation.snippet {
                operation.itemId = UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
            }
            // A legacy tombstone suppresses legacy upserts above, but cannot delete a
            // migrated v2 rule: its folded ID cannot distinguish \d from \D.
            let key = operationStateKey(operation)
            if let existing = result[key] {
                if prefers(operation, over: existing) {
                    result[key] = operation
                }
            } else {
                result[key] = operation
            }
        }
    }

    /// A device whose version gave an item a new ID can have sent the deletion of the old one with
    /// the date of the item itself. The item has only moved then.
    private static func withoutDeletionsOfMovedItems(
        _ operations: [CloudFolderSyncOperation]
    ) -> [CloudFolderSyncOperation] {
        struct Change: Hashable {
            let deviceId: String
            let updatedAt: Date
        }
        func change(_ operation: CloudFolderSyncOperation) -> Change {
            Change(deviceId: operation.deviceId, updatedAt: operation.updatedAt)
        }
        let deletions = operations.filter {
            $0.kind == .delete && $0.collection != .history && $0.schemaVersion == 1
        }
        guard !deletions.isEmpty else { return operations }
        let changes = Set(deletions.map(change))
        var olderItemIDs: [Change: Set<String>] = [:]
        for operation in operations where operation.kind == .upsert && operation.collection != .history {
            guard changes.contains(change(operation)) else { continue }
            olderItemIDs[change(operation), default: []].formUnion(
                LegacyItemIDs.aliases(of: operation).subtracting(itemIDs(of: operation) + [operation.itemId])
            )
        }
        guard !olderItemIDs.isEmpty else { return operations }
        let movedIDs = Set(deletions.filter { olderItemIDs[change($0)]?.contains($0.itemId) == true }.map(\.operationId))
        return operations.filter { !movedIDs.contains($0.operationId) }
    }

    /// The IDs whose deletion means this dictionary entry or snippet, or the ID of a deletion.
    private static func itemIDs(of operation: CloudFolderSyncOperation) -> Set<String> {
        if operation.kind == .upsert, let snippet = operation.snippet {
            return [UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)]
        }
        guard operation.kind == .upsert, let entry = operation.dictionary else { return [operation.itemId] }
        var itemIDs = Set<String>()
        if operation.schemaVersion == 1 {
            itemIDs.insert(UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original))
        }
        if entry.isRegex || (entry.entryType == .correction && !entry.isRegexFieldPresent) {
            itemIDs.insert(UserDataSyncIdentity.dictionaryItemID(
                entryType: entry.entryType, original: entry.original, isRegex: true
            ))
        }
        return itemIDs
    }

    /// A deletion that wins only because it counts more than an edit with the same date. Versions
    /// before that rule can keep the edit. Sent once more, one millisecond later, the deletion
    /// wins there as well.
    private struct TiedDeletion {
        /// Whether this Mac sends the deletion once more if the item is not here any more.
        enum Repetition { case always, ifItemWasHere, never }

        let operation: CloudFolderSyncOperation
        let repetition: Repetition
        /// The edits it wins against, if it came under an older ID. It can turn out to be from a
        /// device where the item only got a new ID, and these edits count again then.
        let undecidedOperationIDs: [String]
    }

    /// A Mac that never had the item sends nothing: where such a deletion was applied before that
    /// rule, the item can still be on the other devices, and it stays there. Neither does a Mac
    /// before the end of its first pass, which can have the item from before it was set up again.
    private static func tiedDeletions(
        among winners: [String: CloudFolderSyncOperation],
        operations: [CloudFolderSyncOperation],
        heldBackOperations: [CloudFolderSyncOperation],
        state: CloudFolderSyncState,
        appliedOperationIDs: Set<String>
    ) -> [TiedDeletion] {
        let deletions = winners.values.filter { $0.kind == .delete && $0.collection != .history }
        let dates = Set(deletions.map(\.updatedAt))
        var edits: [String: [CloudFolderSyncOperation]] = [:]
        var sentItemIDs: [String: String] = [:]
        for operation in operations where operation.collection != .history && dates.contains(operation.updatedAt) {
            if operation.kind == .delete {
                sentItemIDs[operation.operationId] = operation.itemId
            } else if operationIsValid(operation), operationRegexIsSupported(operation), operationSchemaIsSupported(operation) {
                for itemID in itemIDs(of: operation) { edits[itemID, default: []].append(operation) }
            }
        }
        guard !edits.isEmpty else { return [] }
        let heldBackItemIDs = Set(heldBackOperations.flatMap(itemIDs(of:)))
        return deletions.compactMap { deletion in
            guard let tiedEdits = edits[deletion.itemId]?.filter({ $0.updatedAt == deletion.updatedAt }),
                  !tiedEdits.isEmpty else { return nil }
            // With another date, it would delete an item that only moved.
            guard sentItemIDs[deletion.operationId] == deletion.itemId else {
                return TiedDeletion(
                    operation: deletion, repetition: .never, undecidedOperationIDs: tiedEdits.map(\.operationId)
                )
            }
            let repetition: TiedDeletion.Repetition
            if state.lastSyncAt == nil || heldBackItemIDs.contains(deletion.itemId) {
                repetition = .never
            } else if deletion.deviceId == state.deviceId {
                repetition = .always
            } else if appliedOperationIDs.contains(deletion.operationId) {
                repetition = tiedEdits.contains { !appliedOperationIDs.contains($0.operationId) } ? .always : .ifItemWasHere
            } else {
                // The app can have ended after an earlier pass had deleted the item here.
                repetition = state.exportedItemVersions[deletion.itemId] != nil ? .always : .ifItemWasHere
            }
            return TiedDeletion(operation: deletion, repetition: repetition, undecidedOperationIDs: [])
        }.sorted { $0.operation.itemId < $1.operation.itemId }
    }

    private static func operationRegexIsSupported(_ operation: CloudFolderSyncOperation) -> Bool {
        operation.kind != .upsert || operation.dictionary?.isRegexPatternSupported != false
    }

    private static func operationSchemaIsSupported(_ operation: CloudFolderSyncOperation) -> Bool {
        if operation.schemaVersion == 1 { return true }
        guard operation.schemaVersion == 2,
              operation.collection == .dictionary,
              operation.itemId.hasPrefix(UserDataSyncIdentity.regexCorrectionPrefix) else { return false }
        if operation.kind == .delete { return true }
        guard let entry = operation.dictionary, entry.entryType == .correction, entry.isRegex else { return false }
        return operation.itemId == UserDataSyncIdentity.dictionaryItemID(
            entryType: entry.entryType, original: entry.original, isRegex: true
        )
    }

    /// The creation dates of the regex corrections in schema 1, by regex ID. Only Windows before
    /// 1.2.0 sent them that way.
    private static func legacyRegexCreationDates(in operations: [CloudFolderSyncOperation]) -> [String: [Date]] {
        operations.reduce(into: [:]) { dates, operation in
            guard operation.schemaVersion == 1, operation.kind == .upsert,
                  let entry = operation.dictionary, entry.isRegex else { return }
            let regexID = UserDataSyncIdentity.dictionaryItemID(
                entryType: entry.entryType, original: entry.original, isRegex: true
            )
            dates[regexID, default: []].append(entry.createdAt)
        }
    }

    /// Macs before 1.8.0 and iPhones stored such a regex as a plain correction. A change made there
    /// has no mode, but still the creation date. Any other correction without a mode is a plain one
    /// and must leave the regex with the same text alone.
    private static func isChangeOfLegacyRegex(
        _ entry: UserDataSyncDictionaryEntry, creationDates: [String: [Date]]
    ) -> Bool {
        guard entry.entryType == .correction, !entry.isRegexFieldPresent, !creationDates.isEmpty else { return false }
        let regexID = UserDataSyncIdentity.dictionaryItemID(
            entryType: entry.entryType, original: entry.original, isRegex: true
        )
        // Devices can round the date. Windows accepts the same second of difference.
        return creationDates[regexID]?.contains {
            (abs($0.timeIntervalSince(entry.createdAt)) * 1000).rounded() <= 1000
        } == true
    }

    private static func makeLocalOperations(
        records: [String: CloudFolderSyncRecord],
        deletedHistoryRecords: [UserDataSyncHistoryDeletion],
        state: CloudFolderSyncState,
        legacyRegexItemIDs: [String: String],
        now: Date
    ) -> [CloudFolderSyncOperation] {
        var operations: [CloudFolderSyncOperation] = []

        for record in records.values.sorted(by: { $0.itemID < $1.itemID }) {
            guard state.exportedItemVersions[record.stateKey] != record.version else { continue }
            if let dictionary = record.dictionary {
                operations.append(.upsertDictionary(dictionary, itemID: record.itemID, deviceId: state.deviceId))
            } else if let snippet = record.snippet {
                operations.append(.upsertSnippet(snippet, itemID: record.itemID, deviceId: state.deviceId))
            } else if let component = record.historyComponent {
                operations.append(.upsertHistory(
                    itemID: record.itemID,
                    component: component,
                    generation: state.historyGeneration,
                    deviceId: state.deviceId,
                    content: record.historyContent,
                    inbox: record.historyInbox,
                    audio: record.historyAudio,
                    transcript: record.historyTranscript,
                    speakers: record.historySpeakers
                ))
            }
        }

        // A rule removed before its first upgraded sync has no v2 key in local state.
        // Delete that exact identity too, including a switch back to a literal at the old ID.
        for (_, regexID) in legacyRegexItemIDs.sorted(by: { $0.key < $1.key })
        where records[regexID] == nil && !state.knownLocalItemIDs.contains(regexID)
            && state.exportedItemVersions[regexID] == nil {
            operations.append(.delete(collection: .dictionary, itemID: regexID, deviceId: state.deviceId, deletedAt: now))
        }

        let deletedItemIDs = state.knownLocalItemIDs
            .subtracting(records.keys)
            .filter { !$0.hasPrefix("history:") }
        for itemID in deletedItemIDs.sorted() {
            // Only a known regex that still exists under its exact ID is a migration.
            // A literal-to-regex edit must still delete the old literal on other devices.
            if let regexID = legacyRegexItemIDs[itemID], records[regexID] != nil { continue }
            let collection: UserDataSyncCollection = itemID.hasPrefix("snippet:") ? .snippets : .dictionary
            let deletedAt = state.exportedItemVersions[itemID].flatMap(date(ofVersion:)).map {
                UserDataSyncDate.ofEntryChange(after: $0, now: now)
            }
            operations.append(.delete(
                collection: collection, itemID: itemID, deviceId: state.deviceId, deletedAt: deletedAt ?? now
            ))
        }

        for deletion in deletedHistoryRecords.sorted(by: { $0.recordID.uuidString < $1.recordID.uuidString }) {
            let itemID = UserDataSyncIdentity.historyItemID(recordID: deletion.recordID)
            let version = historyDeleteVersion(deletion, generation: state.historyGeneration)
            guard state.exportedItemVersions[historyDeleteStateKey(itemID: itemID)] != version else { continue }
            operations.append(.deleteHistory(
                recordID: deletion.recordID,
                generation: state.historyGeneration,
                deviceId: state.deviceId,
                deletedAt: deletion.deletedAt
            ))
        }

        return operations
    }

    /// Whether this Mac has carried out a deletion, as far as its saved state tells. That the item
    /// is missing does not tell it. Its own deletions always are.
    private static func isCarriedOut(_ operation: CloudFolderSyncOperation, state: CloudFolderSyncState) -> Bool {
        operation.kind == .delete
            && (operation.deviceId == state.deviceId || state.appliedOperationIDs.contains(operation.operationId))
    }

    /// Deletions that count here although their date still holds them back, because this Mac has
    /// carried them out: its clock was ahead, or version 1.9.0 did not hold them back. Otherwise an
    /// older edit from another device would bring the item back, and only here. An item that was
    /// added again has a later date than its deletion and does not need this.
    private static func deletionIDsCountingEarly(
        among heldBackOperations: [CloudFolderSyncOperation],
        otherOperations: [CloudFolderSyncOperation],
        records: [String: CloudFolderSyncRecord],
        state: CloudFolderSyncState,
        now: Date
    ) -> Set<String> {
        let deletions = heldBackOperations.filter {
            isCarriedOut($0, state: state) && !UserDataSyncDate.isTooFarAhead($0.updatedAt, of: now)
        }
        guard !deletions.isEmpty else { return [] }
        // An old ID can stand for an item here under a spelling only another device has sent. The
        // comparison of all changes resolves it the same way.
        let legacyItemIDs = LegacyItemIDs(
            operations: otherOperations.filter(operationRegexIsSupported), localRecords: records
        )
        return Set(deletions.filter { deletion in
            if deletion.collection == .history {
                return records[UserDataSyncIdentity.historyStateKey(itemID: deletion.itemId, component: .content)] == nil
            }
            return deletion.schemaVersion == 1
                ? !legacyItemIDs.canMeanALocalItem(deletion.itemId) : records[deletion.itemId] == nil
        }.map(\.operationId))
    }

    /// The deletions this Mac has already carried out for dictionary entries and snippets that were
    /// edited or added here since the last sync. Versions up to 1.9.0 did not keep the date of a
    /// deletion, so an entry added again can be older than that and only be on this Mac.
    private static func deletionsOfChangedItems(
        in records: [String: CloudFolderSyncRecord],
        state: CloudFolderSyncState,
        operationsURL: URL,
        cache: CloudFolderSyncCache
    ) throws -> [CloudFolderSyncOperation] {
        let changedRecords = records.filter { itemID, record in
            guard record.collection != .history else { return false }
            guard let version = state.exportedItemVersions[itemID] else {
                return !state.knownLocalItemIDs.contains(itemID)
            }
            guard version != record.version, let syncedDate = date(ofVersion: version) else { return false }
            return HistoryService.isSyncedDate(record.updatedAt, laterThan: syncedDate)
        }
        guard !changedRecords.isEmpty else { return [] }
        let operations = try readOperations(from: operationsURL, cache: cache).operations
        return winningOperations(from: operations, localRecords: records).values.filter {
            changedRecords[$0.itemId] != nil && isCarriedOut($0, state: state)
        }
    }

    /// Whether an item that was deleted in this sync location was added again here. One that is
    /// older than the last sync came from the other location, which has a state of its own.
    private static func wasAddedAgain(
        _ record: CloudFolderSyncRecord, afterDeletionAt deletedAt: Date, state: CloudFolderSyncState, now: Date
    ) -> Bool {
        guard let lastSyncAt = state.lastSyncAt else { return true }
        // A date ahead comes from a wrong clock. The dates do not tell then.
        return record.updatedAt >= lastSyncAt || max(lastSyncAt, deletedAt) > now
    }

    /// Dictionary entries and snippets that are older than what this Mac last synced under their
    /// ID: deleted and added again here, while the date of the deleted one or of the deletion is
    /// still ahead. They get a later date, like any other change of that item.
    private static func laterDatesForReplacements(
        in records: [String: CloudFolderSyncRecord],
        state: CloudFolderSyncState,
        now: Date
    ) -> [UserDataSyncMutation] {
        records.values.compactMap { record in
            guard record.collection != .history,
                  let version = state.exportedItemVersions[record.itemID], version != record.version,
                  let syncedDate = date(ofVersion: version),
                  // An ID that is not known here stands for a deletion.
                  state.knownLocalItemIDs.contains(record.itemID)
                    ? HistoryService.isSyncedDate(syncedDate, laterThan: record.updatedAt)
                    : wasAddedAgain(record, afterDeletionAt: syncedDate, state: state, now: now) else { return nil }
            let date = UserDataSyncDate.ofEntryChange(after: syncedDate, now: record.updatedAt)
            guard date > record.updatedAt else { return nil }
            if var entry = record.dictionary {
                entry.updatedAt = date
                return .upsertDictionary(entry)
            }
            guard var snippet = record.snippet else { return nil }
            snippet.updatedAt = date
            return .upsertSnippet(snippet)
        }
    }

    private static func makeMutations(
        from winners: [String: CloudFolderSyncOperation],
        localRecords: [String: CloudFolderSyncRecord],
        localDeviceId: String,
        appliedOperationIDs: Set<String>,
        now: Date,
        itemIDsEditedHere: Set<String>
    ) -> [UserDataSyncMutation] {
        var mutations: [UserDataSyncMutation] = []

        for operation in winners.values
            .filter({ $0.collection != .history })
            .sorted(by: { $0.itemId < $1.itemId }) {
            let local = localRecords[operation.itemId]
            // This Mac once took over dates far ahead and then ignored every edit from other
            // devices, but counted those edits as applied. The winner replaces such an item. An
            // item edited here while this Mac's clock was wrong keeps its edit until another
            // device sends a new one.
            let replacesFutureDate = local.map { UserDataSyncDate.isTooFarAhead($0.updatedAt, of: now) } == true
                && !itemIDsEditedHere.contains(operation.itemId)
            guard replacesFutureDate || !appliedOperationIDs.contains(operation.operationId) else {
                // Macs before tag support applied this snippet without its tags.
                // Restore them so the next edit here does not clear them elsewhere.
                if operation.kind == .upsert, let snippet = operation.snippet,
                   local?.snippet?.isTaglessCopy(of: snippet) == true {
                    mutations.append(.restoreSnippetTags(snippet))
                }
                continue
            }
            guard shouldApply(operation, over: local, localDeviceId: localDeviceId, now: now) else { continue }

            switch (operation.kind, operation.collection) {
            case (.delete, .dictionary):
                mutations.append(.deleteDictionary(itemID: operation.itemId))
            case (.delete, .snippets):
                mutations.append(.deleteSnippet(itemID: operation.itemId))
            case (.upsert, .dictionary):
                if let dictionary = operation.dictionary {
                    mutations.append(.upsertDictionary(dictionary))
                }
            case (.upsert, .snippets):
                if let snippet = operation.snippet {
                    mutations.append(.upsertSnippet(snippet))
                }
            case (_, .history):
                break
            }
        }

        return mutations
    }

    /// The History changes to apply, and the operations that have to wait. The folder delivers
    /// files in any order: only the text adds a record here, its other parts wait for that.
    ///
    /// A deletion and an edit made after it can meet in the folder. The record then stays or comes
    /// back, and its other parts get a date right after the deletion, or they would lose against
    /// it on every device that applied it. The next pass sends them.
    private static func makeHistoryMutations(
        from winners: [String: CloudFolderSyncOperation],
        operations: [CloudFolderSyncOperation],
        localRecords: [String: CloudFolderSyncRecord],
        emptyRecordIDs: Set<UUID>,
        withheldKeys: Set<String>,
        localDeviceId: String,
        historyGeneration: String,
        appliedOperationIDs: Set<String>,
        now: Date
    ) -> (mutations: [UserDataSyncMutation], waitingOperationIDs: Set<String>) {
        typealias Component = UserDataSyncHistoryComponent
        var mutations: [UserDataSyncMutation] = []
        var waitingOperationIDs = Set<String>()
        func isNew(_ operation: CloudFolderSyncOperation) -> Bool {
            !appliedOperationIDs.contains(operation.operationId)
        }
        func stateKey(_ itemID: String, _ component: Component) -> String {
            UserDataSyncIdentity.historyStateKey(itemID: itemID, component: component)
        }
        let emptyTextDates = emptyTextDates(in: operations, generation: historyGeneration)
        let itemIDs = Set(winners.values.filter {
            // A record edited here after its deletion needs no new file to be brought up to date,
            // and neither does one that lost its text to an empty one.
            $0.collection == .history && $0.historyGeneration == historyGeneration
                && (isNew($0) || ($0.kind == .delete && localRecords[stateKey($0.itemId, .content)] != nil)
                    || $0.bringsText(to: localRecords[stateKey($0.itemId, .content)]))
        }.map(\.itemId)).union(emptyRecordIDs.map(UserDataSyncIdentity.historyItemID))
            .union(emptyTextDates.keys.filter {
                localRecords[stateKey($0, .content)]?.historyContent?.hasText == true
            })

        for itemID in itemIDs.sorted() {
            guard let recordID = UserDataSyncIdentity.historyRecordID(from: itemID) else { continue }
            var parts: [Component: CloudFolderSyncOperation] = [:]
            var localParts: [Component: CloudFolderSyncRecord] = [:]
            for component in Component.allCases {
                let key = stateKey(itemID, component)
                parts[component] = winners[key].flatMap { $0.historyGeneration == historyGeneration ? $0 : nil }
                localParts[component] = localRecords[key]
            }
            // Also one that was applied before: it still outdates an older change that arrives
            // later, but it does not delete anything here a second time.
            let deletion = winners[historyDeleteStateKey(itemID: itemID)].flatMap {
                $0.historyGeneration == historyGeneration ? $0 : nil
            }
            func outlivesDeletion(_ operation: CloudFolderSyncOperation) -> Bool {
                guard let deletion else { return true }
                return operation.historyContent?.hasText != false && !prefers(deletion, over: operation)
            }
            func replacesLocalPart(_ component: Component, _ operation: CloudFolderSyncOperation) -> Bool {
                let local = localParts[component]
                if let local, UserDataSyncDate.order(local.updatedAt, operation.updatedAt) == .orderedSame,
                   local.hasSameHistory(as: operation) {
                    return false
                }
                if let hasText = operation.historyContent?.hasText,
                   let content = local?.historyContent, content.hasText != hasText { return hasText }
                return shouldApply(
                    operation, over: local, localDeviceId: localDeviceId, now: now,
                    isSent: !withheldKeys.contains(stateKey(itemID, component))
                )
            }

            /// Versions that only compare dates take over a newer content without a text. Every
            /// device that has the text gives it a later date, once it has the newest one from the
            /// folder and that has outlived the deletion with its own date.
            func raiseTextOverEmptyOne(received: CloudFolderSyncOperation?) {
                guard let emptyTextDate = emptyTextDates[itemID],
                      let content = received?.historyContent ?? localParts[.content]?.historyContent, content.hasText,
                      UserDataSyncDate.isTooFarAhead(content.updatedAt, of: now)
                          || !HistoryService.isSyncedDate(content.updatedAt, laterThan: emptyTextDate) else { return }
                mutations.append(.raiseHistoryDates(
                    recordID: recordID, components: [.content], to: UserDataSyncDate.rightAfter(emptyTextDate)
                ))
            }

            if localParts.isEmpty {
                let isEmptyRecord = emptyRecordIDs.contains(recordID)
                if let content = parts[.content], isNew(content) || isEmptyRecord, outlivesDeletion(content) {
                    // Also the parts applied before the record was removed here.
                    mutations += Component.allCases.compactMap { parts[$0] }.filter(outlivesDeletion)
                        .compactMap(historyMutation)
                    raiseTextOverEmptyOne(received: content)
                } else {
                    waitingOperationIDs.formUnion(
                        parts.values.filter { $0.historyComponent != .content }.map(\.operationId)
                    )
                    if isEmptyRecord, deletion.map(isNew) == true { mutations.append(.deleteHistory(recordID: recordID)) }
                }
                continue
            }

            var incoming = parts.filter {
                (isNew($0.value) || $0.value.bringsText(to: localParts[$0.key]))
                    && outlivesDeletion($0.value) && replacesLocalPart($0.key, $0.value)
            }
            guard let deletion else {
                mutations += Component.allCases.compactMap { incoming[$0].flatMap(historyMutation) }
                raiseTextOverEmptyOne(received: incoming[.content])
                continue
            }
            func isAfterDeletion(_ date: Date) -> Bool {
                !UserDataSyncDate.isTooFarAhead(date, of: now)
                    && HistoryService.isSyncedDate(date, laterThan: deletion.updatedAt)
            }
            let hasText = [parts[.content]?.historyContent, localParts[.content]?.historyContent]
                .contains { $0?.hasText == true }
            // With the same date, the device that sent the edit counts, as it does in the folder.
            let survives = hasText && (localParts.contains { component, local in
                guard component.isEdit else { return false }
                // Only the text counts if there is one, not the empty one here.
                if let sent = parts[component], sent.bringsText(to: local) { return outlivesDeletion(sent) }
                if let sent = parts[component], sent.updatedAt == deletion.updatedAt,
                   UserDataSyncDate.order(local.updatedAt, deletion.updatedAt) == .orderedSame {
                    return outlivesDeletion(sent)
                }
                return !shouldApply(
                    deletion, over: local, localDeviceId: localDeviceId, now: now, isSent: false
                )
            } || incoming.contains(where: \.key.isEdit))
            if isNew(deletion), !survives {
                mutations.append(.deleteHistory(recordID: recordID))
                waitingOperationIDs.formUnion(
                    parts.values.filter { $0.historyComponent != .content }.map(\.operationId)
                )
                continue
            }

            var outdatedComponents = Set<Component>()
            if survives {
                func exists(_ component: Component, _ inbox: UserDataSyncHistoryInboxV1?) -> Bool {
                    // Without a state there is nothing to send, and it could win against a real one.
                    component != .inbox || inbox?.state != CaptureInboxState.none.rawValue
                }
                // Newer parts from the folder come first, also those older than the deletion.
                // Otherwise an outdated part here would get the later date.
                for (component, operation) in parts
                where incoming[component] == nil && operation.deviceId != localDeviceId {
                    let isNewerThanOutdatedPart = localParts[component].map {
                        exists(component, $0.historyInbox) && !isAfterDeletion($0.updatedAt)
                            && HistoryService.isSyncedDate(operation.updatedAt, laterThan: $0.updatedAt)
                    } == true
                    if isNew(operation) || isNewerThanOutdatedPart || operation.bringsText(to: localParts[component]),
                       replacesLocalPart(component, operation) {
                        incoming[component] = operation
                    }
                }
                func date(_ component: Component) -> Date? {
                    incoming[component]?.updatedAt ?? localParts[component]?.updatedAt
                }
                outdatedComponents = Set(Component.allCases.filter { component in
                    exists(component, incoming[component]?.historyInbox ?? localParts[component]?.historyInbox)
                        && date(component).map { !isAfterDeletion($0) } == true
                })
                // Another device discarded this transcript. A later date would bring it back there.
                if let transcriptDate = date(.transcript),
                   let reset = operations.filter({ $0.itemId == itemID }).compactMap(\.historyContent?.alignmentResetAt).max(),
                   HistoryService.isSyncedDate(reset, laterThan: transcriptDate) {
                    outdatedComponents.subtract([.transcript, .speakers])
                }
            }
            mutations += Component.allCases.compactMap { incoming[$0].flatMap(historyMutation) }
            if !outdatedComponents.isEmpty {
                mutations.append(.raiseHistoryDates(
                    recordID: recordID, components: outdatedComponents, to: UserDataSyncDate.rightAfter(deletion.updatedAt)
                ))
            }
            if survives { raiseTextOverEmptyOne(received: incoming[.content]) }
        }
        return (mutations, waitingOperationIDs)
    }

    /// The newest dates of contents without a text, by item ID.
    private static func emptyTextDates(
        in operations: [CloudFolderSyncOperation], generation: String
    ) -> [String: Date] {
        operations.reduce(into: [:]) { dates, operation in
            guard operation.historyContent?.hasText == false,
                  operation.historyGeneration == generation, operationIsValid(operation) else { return }
            dates[operation.itemId] = max(dates[operation.itemId] ?? .distantPast, operation.updatedAt)
        }
    }

    private static func historyMutation(for operation: CloudFolderSyncOperation) -> UserDataSyncMutation? {
        switch operation.historyComponent {
        case .content: operation.historyContent.map { .upsertHistoryContent($0) }
        case .inbox: operation.historyInbox.map { .upsertHistoryInbox($0) }
        case .audio: operation.historyAudio.map { .upsertHistoryAudio($0) }
        case .transcript: operation.historyTranscript.map { .upsertHistoryTranscript($0) }
        case .speakers: operation.historySpeakers.map { .upsertHistorySpeakers($0) }
        case nil: nil
        }
    }

    private static func prepareHistoryAssets(
        in snapshot: UserDataSyncSnapshot,
        packageURL: URL,
        generation: String,
        exportedItemVersions: [String: String],
        cache: CloudFolderSyncCache
    ) -> (
        snapshot: UserDataSyncSnapshot, missingRecordings: Set<UUID>, recordingsKeptHere: Set<UUID>,
        diagnostics: [CloudFolderSyncDiagnostic]
    ) {
        var diagnostics: [CloudFolderSyncDiagnostic] = []
        var digestPaths = Set<String>()
        var missingRecordings = Set<UUID>()
        var recordingsKeptHere = Set<UUID>()
        let historyRecords = snapshot.historyRecords.map { record in
            guard let sourceURL = record.localAudioFileURL else { return record }
            digestPaths.insert(sourceURL.path)
            let recordID = record.content.recordID
            guard record.audioEligible else {
                if let audio = record.audio, !HistorySyncAssetStore.hasAsset(for: audio, packageURL: packageURL) {
                    missingRecordings.insert(recordID)
                }
                return record
            }
            do {
                let audio = try ownAudio(of: record, at: sourceURL, generation: generation, cache: cache)
                // Other devices know a record whose text was sent, and can have deleted it.
                let wasSent = exportedItemVersions[historyComponentKey(recordID: recordID, component: .content)] != nil
                if !record.sendsOwnAudio {
                    recordingsKeptHere.insert(recordID)
                } else if wasSent, !HistorySyncAssetStore.hasAsset(for: audio, packageURL: packageURL) {
                    missingRecordings.insert(recordID)
                } else {
                    try HistorySyncAssetStore.publish(audio, from: sourceURL, packageURL: packageURL, digestCache: cache)
                    digestPaths.insert(packageURL.appendingPathComponent(audio.relativeAssetPath).path)
                }
                return UserDataSyncHistoryRecord(
                    content: record.content,
                    inbox: record.inbox,
                    audio: audio,
                    transcript: record.transcript,
                    speakers: record.speakers,
                    localAudioFileURL: record.localAudioFileURL,
                    audioEligible: record.audioEligible,
                    sendsOwnAudio: record.sendsOwnAudio
                )
            } catch {
                if record.sendsOwnAudio {
                    diagnostics.append(.init(
                        kind: .audioTransferFailed,
                        fileName: sourceURL.lastPathComponent
                    ))
                }
                return UserDataSyncHistoryRecord(
                    content: record.content,
                    inbox: record.inbox,
                    audio: nil,
                    transcript: record.transcript,
                    speakers: record.speakers,
                    localAudioFileURL: record.localAudioFileURL,
                    audioEligible: record.audioEligible,
                    sendsOwnAudio: record.sendsOwnAudio
                )
            }
        }
        cache.retainDigests(atPaths: digestPaths)
        return (
            UserDataSyncSnapshot(
                dictionaryEntries: snapshot.dictionaryEntries,
                snippets: snapshot.snippets,
                historyRecords: historyRecords,
                deletedHistoryRecords: snapshot.deletedHistoryRecords
            ),
            missingRecordings,
            recordingsKeptHere,
            diagnostics
        )
    }

    private static func ownAudio(
        of record: UserDataSyncHistoryRecord, at sourceURL: URL, generation: String, cache: CloudFolderSyncCache
    ) throws -> UserDataSyncHistoryAudioV1 {
        try HistorySyncAssetStore.descriptor(
            of: sourceURL,
            generation: generation,
            recordID: record.content.recordID,
            updatedAt: record.audio?.updatedAt ?? record.content.updatedAt,
            durationSeconds: record.content.durationSeconds,
            digestCache: cache
        )
    }

    /// The newest deletions of records, by item ID.
    private static func historyDeletionDates(
        in operations: [CloudFolderSyncOperation], generation: String
    ) -> [String: Date] {
        operations.reduce(into: [:]) { dates, operation in
            guard operation.kind == .delete, operation.historyGeneration == generation,
                  operationIsValid(operation) else { return }
            dates[operation.itemId] = max(dates[operation.itemId] ?? .distantPast, operation.updatedAt)
        }
    }

    /// Puts recordings the folder does not have there from the copies on this Mac. This has to
    /// wait until the pass has applied what it received: nobody removes the recording of a deleted
    /// record from the folder.
    /// - Parameter deletionDates: Also of deletions whose date holds them back.
    /// - Returns: The state keys of the audio whose recording is there now, and own recordings
    ///   that could not be copied.
    private static func restoreRecordings(
        of recordIDs: Set<UUID>,
        from store: any UserDataSyncStore,
        to packageURL: URL,
        deletionDates: [String: Date],
        generation: String,
        cache: CloudFolderSyncCache
    ) async -> (keys: Set<String>, diagnostics: [CloudFolderSyncDiagnostic]) {
        guard !recordIDs.isEmpty else { return ([], []) }
        let records = await MainActor.run { store.snapshot(ofHistoryRecords: recordIDs).historyRecords }
        return await Task.detached(priority: .utility) {
            var keys = Set<String>()
            var diagnostics: [CloudFolderSyncDiagnostic] = []
            for record in records where record.sendsOwnAudio || !record.audioEligible {
                guard let sourceURL = record.localAudioFileURL else { continue }
                let recordID = record.content.recordID
                // Earlier versions could bring a deleted record back on one Mac only.
                if let deletedAt = deletionDates[UserDataSyncIdentity.historyItemID(recordID: recordID)],
                   !HistoryService.isSyncedDate(
                       record.audio?.updatedAt ?? record.content.updatedAt, laterThan: deletedAt
                   ) { continue }
                do {
                    let audio = record.audioEligible
                        ? try ownAudio(of: record, at: sourceURL, generation: generation, cache: cache)
                        : record.audio
                    if let audio, try HistorySyncAssetStore.restoreIfMissing(
                        audio, from: sourceURL, packageURL: packageURL, digestCache: cache
                    ) {
                        keys.insert(historyComponentKey(recordID: recordID, component: .audio))
                    }
                } catch where record.audioEligible {
                    diagnostics.append(.init(kind: .audioTransferFailed, fileName: sourceURL.lastPathComponent))
                } catch {}
            }
            return (keys, diagnostics)
        }.value
    }

    private static func operationIsValid(_ operation: CloudFolderSyncOperation) -> Bool {
        switch operation.collection {
        case .dictionary:
            return operation.kind == .delete || operation.dictionary != nil
        case .snippets:
            return operation.kind == .delete || operation.snippet != nil
        case .history:
            guard operation.historyPayloadVersion == 1,
                  operation.historyGeneration != nil,
                  UserDataSyncIdentity.historyRecordID(from: operation.itemId) != nil else {
                return false
            }
            let recordID = UserDataSyncIdentity.historyRecordID(from: operation.itemId)
            // Exactly the component's own payload may be set.
            let payloadCount = [
                operation.historyContent != nil,
                operation.historyInbox != nil,
                operation.historyAudio != nil,
                operation.historyTranscript != nil,
                operation.historySpeakers != nil,
            ].filter { $0 }.count
            if operation.kind == .delete {
                return operation.historyComponent == nil && payloadCount == 0
            }
            guard payloadCount == 1 else { return false }
            switch operation.historyComponent {
            case .content:
                return operation.historyContent?.recordID == recordID
            case .inbox:
                return operation.historyInbox?.recordID == recordID
            case .audio:
                return operation.historyAudio?.recordID == recordID
                    && operation.historyAudio?.isValid == true
            case .transcript:
                return operation.historyTranscript?.recordID == recordID
                    && operation.historyTranscript?.isValid == true
            case .speakers:
                return operation.historySpeakers?.recordID == recordID
                    && operation.historySpeakers?.isValid == true
            case nil:
                return false
            }
        }
    }

    private static func operationStateKey(_ operation: CloudFolderSyncOperation) -> String {
        guard operation.collection == .history else { return operation.itemId }
        guard let component = operation.historyComponent else {
            return historyDeleteStateKey(itemID: operation.itemId)
        }
        return UserDataSyncIdentity.historyStateKey(itemID: operation.itemId, component: component)
    }

    private static func historyDeleteStateKey(itemID: String) -> String {
        "\(itemID)#delete"
    }

    private static func historyDeleteVersion(_ deletion: UserDataSyncHistoryDeletion, generation: String) -> String {
        "\(generation)|\(versionString(for: deletion.deletedAt))"
    }

    /// The latest of the dates that decide which change wins: the operation's own and those its
    /// payload brings into the local data.
    private static func latestDate(of operation: CloudFolderSyncOperation) -> Date {
        var dates: [Date?] = [
            operation.updatedAt,
            operation.deletedAt,
            operation.dictionary?.updatedAt,
            operation.snippet?.updatedAt,
            operation.historyContent?.updatedAt,
            operation.historyContent?.alignmentResetAt,
            operation.historyInbox?.updatedAt,
            operation.historyAudio?.updatedAt,
            operation.historyTranscript?.updatedAt,
            operation.historySpeakers?.updatedAt,
        ]
        if let speakers = operation.historySpeakers {
            dates += speakers.names.map(\.updatedAt)
            dates += speakers.cleared.map(\.updatedAt)
        }
        return dates.compactMap(\.self).max() ?? operation.updatedAt
    }

    /// - Parameter isSent: Whether the folder has what is here. With the same date, the winner in
    ///   the folder is then outranked at most by the device the local item came from, never by
    ///   this one.
    private static func shouldApply(
        _ operation: CloudFolderSyncOperation,
        over local: CloudFolderSyncRecord?,
        localDeviceId: String,
        now: Date,
        isSent: Bool = true
    ) -> Bool {
        guard let local else { return operation.kind == .upsert }
        // Such a date was taken over before dates were checked, or comes from a wrong clock. It
        // must not outrank current changes. An earlier one does, although the folder may still
        // hold back the change that belongs to it.
        if UserDataSyncDate.isTooFarAhead(local.updatedAt, of: now) {
            return true
        }
        let order = UserDataSyncDate.order(operation.updatedAt, local.updatedAt)
        guard order == .orderedSame else { return order == .orderedDescending }
        guard operation.collection == .history else {
            return operation.kind == .delete || operation.deviceId != localDeviceId
        }
        return operation.deviceId > localDeviceId || (isSent && operation.deviceId != localDeviceId)
    }

    private static func prefers(_ candidate: CloudFolderSyncOperation, over existing: CloudFolderSyncOperation) -> Bool {
        // However new it is, a content without a text never replaces one with a text.
        if let hasText = candidate.historyContent?.hasText,
           let content = existing.historyContent, content.hasText != hasText { return hasText }
        if candidate.updatedAt != existing.updatedAt {
            return candidate.updatedAt > existing.updatedAt
        }
        // History has rules of its own for an edit that meets a deletion.
        if candidate.collection != .history, candidate.kind != existing.kind {
            return candidate.kind == .delete
        }
        if let presencePreference = dictionaryFieldPresencePreference(
            candidate: candidate.dictionary,
            existing: existing.dictionary
        ) {
            return presencePreference
        }
        if candidate.deviceId != existing.deviceId {
            return candidate.deviceId > existing.deviceId
        }
        return candidate.operationId > existing.operationId
    }

    private static func writePackageMetadata(
        packageURL: URL,
        devicesURL: URL,
        deviceId: String,
        historyOriginDeviceID: String?,
        deviceName: String,
        now: Date
    ) throws {
        if try manifestNeedsWriting(packageURL: packageURL) {
            let manifest = CloudFolderSyncManifest(
                schemaVersion: packageFormatVersion,
                createdBy: "TypeWhisper",
                updatedAt: now
            )
            try writeJSON(manifest, to: packageURL.appendingPathComponent(manifestFileName))
        }

        let device = CloudFolderSyncDeviceRecord(
            deviceId: deviceId,
            historyOriginDeviceID: historyOriginDeviceID,
            platform: "macOS",
            appVersion: AppConstants.currentReleaseFingerprint,
            updatedAt: now,
            name: deviceName,
            capabilities: [CloudFolderSyncDeviceRecord.speakerTranscriptCapability]
        )
        try writeJSON(device, to: devicesURL.appendingPathComponent("\(deviceId).json"))
    }

    /// True when the manifest is missing, broken or older than this version's format. A newer
    /// format throws, and so does a manifest that exists but cannot be read, because it might
    /// be a newer one.
    private static func manifestNeedsWriting(packageURL: URL) throws -> Bool {
        struct Format: Decodable {
            let schemaVersion: Double
        }
        let data: Data
        do {
            data = try Data(contentsOf: packageURL.appendingPathComponent(manifestFileName))
        } catch CocoaError.fileReadNoSuchFile {
            return true
        }
        guard let format = try? decoder.decode(Format.self, from: data) else { return true }
        guard format.schemaVersion <= Double(packageFormatVersion) else {
            throw CloudFolderSyncError.newerPackageFormat
        }
        return format.schemaVersion < Double(packageFormatVersion)
    }

    /// Reads the device catalog of a package without syncing; nil when it cannot be listed.
    static func devices(folderURL: URL) -> [CloudFolderSyncDeviceRecord]? {
        let devicesURL = packageURL(for: folderURL)
            .appendingPathComponent(devicesDirectoryName, isDirectory: true)
        return try? readDevices(from: devicesURL).devices
    }

    static func readDevices(
        from devicesURL: URL
    ) throws -> (devices: [CloudFolderSyncDeviceRecord], diagnostics: [CloudFolderSyncDiagnostic]) {
        let files = try FileManager.default.contentsOfDirectory(
            at: devicesURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        var devicesByIdentity: [String: CloudFolderSyncDeviceRecord] = [:]
        var diagnostics: [CloudFolderSyncDiagnostic] = []

        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file) else {
                diagnostics.append(.init(kind: .unreadableFile, fileName: file.lastPathComponent))
                continue
            }
            guard let device = try? decoder.decode(CloudFolderSyncDeviceRecord.self, from: data),
                  !device.deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !device.platform.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                diagnostics.append(.init(kind: .malformedDevice, fileName: file.lastPathComponent))
                continue
            }
            let identity = device.historyOriginDeviceID.flatMap { value in
                let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            } ?? "transport:\(device.deviceId)"
            if let existing = devicesByIdentity[identity], existing.updatedAt >= device.updatedAt {
                continue
            }
            devicesByIdentity[identity] = device
        }

        let devices = devicesByIdentity.values.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return ($0.name ?? $0.platform).localizedStandardCompare(
                $1.name ?? $1.platform
            ) == .orderedAscending
        }
        return (devices, diagnostics)
    }

    /// The operations one pass has written.
    private struct PublishedPass {
        let timestamp: String
        let startedAt: Date
        let operations: [CloudFolderSyncOperation]
    }

    /// The passes that did not complete but did write operations. A pass can end between two
    /// files, so only the files tell what it published. One that exists but cannot be read stops
    /// the sync, because the deletion of its item would be missed; a damaged one is written again.
    private static func unfinishedPasses(
        of state: CloudFolderSyncState,
        in deviceOperationsURL: URL,
        cache: CloudFolderSyncCache
    ) throws -> [PublishedPass] {
        guard !state.unfinishedPasses.isEmpty else { return [] }
        let files = try FileManager.default.contentsOfDirectory(
            at: deviceOperationsURL,
            includingPropertiesForKeys: Array(CloudFolderSyncFileStamp.resourceKeys),
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "json" }
        return try state.unfinishedPasses.compactMap { timestamp in
            guard let milliseconds = Double(timestamp) else { return nil }
            let operations = try files.filter { passTimestamp(of: $0) == timestamp }
                .compactMap { file -> CloudFolderSyncOperation? in
                    switch operationFileContents(at: file, cache: cache) {
                    case .operation(let operation):
                        return operation
                    case .unreadable:
                        throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: file.path])
                    case .malformed, .unsupportedSchema, .fromNewerClient:
                        return nil
                    }
                }
            guard !operations.isEmpty else { return nil }
            return PublishedPass(
                timestamp: timestamp,
                startedAt: Date(timeIntervalSince1970: milliseconds / 1000),
                operations: operations
            )
        }
    }

    /// Brings a state to where it would be had the pass completed, for the items it published.
    private static func markPublished(_ pass: PublishedPass, in state: inout CloudFolderSyncState) {
        let acceptedUntil = pass.startedAt.addingTimeInterval(futureDateTolerance)
        for operation in pass.operations {
            let key = operationStateKey(operation)
            let version = versionString(for: operation.updatedAt)
            switch (operation.kind, operation.collection) {
            case (.upsert, _):
                state.knownLocalItemIDs.insert(key)
                state.exportedItemVersions[key] = operation.dictionary.map(dictionaryVersionString) ?? version
            case (.delete, .history):
                state.exportedItemVersions[key] = "\(operation.historyGeneration ?? "")|\(version)"
            case (.delete, _):
                state.knownLocalItemIDs.remove(key)
                state.exportedItemVersions[key] = version
            }
            if latestDate(of: operation) <= acceptedUntil {
                state.appliedOperationIDs.insert(operation.operationId)
            }
        }
    }

    /// The dictionary and snippet mutations a store shows after it failed to apply all of them.
    private static func mutations(
        _ mutations: [UserDataSyncMutation],
        presentIn storedRecords: [String: CloudFolderSyncRecord]
    ) -> [UserDataSyncMutation] {
        mutations.filter { mutation in
            switch mutation {
            case .upsertDictionary, .upsertSnippet:
                records(afterApplying: [mutation], to: [:]).allSatisfy {
                    storedRecords[$0.key]?.version == $0.value.version
                }
            case .deleteDictionary(let itemID), .deleteSnippet(let itemID):
                storedRecords[itemID] == nil
            default:
                false
            }
        }
    }

    private static func passTimestamp(of file: URL) -> String {
        String(file.lastPathComponent.prefix { $0 != "-" })
    }

    private static func write(_ operations: [CloudFolderSyncOperation], to directory: URL, now: Date) throws {
        for operation in operations {
            let fileName = "\(operationTimestamp(now))-\(operation.operationId).json"
            try writeJSON(operation, to: directory.appendingPathComponent(fileName))
        }
    }

    static func readOperations(
        from operationsURL: URL,
        cache: CloudFolderSyncCache? = nil
    ) throws -> (operations: [CloudFolderSyncOperation], diagnostics: [CloudFolderSyncDiagnostic]) {
        let deviceDirectories = try FileManager.default.contentsOfDirectory(
            at: operationsURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var operations: [CloudFolderSyncOperation] = []
        var diagnostics: [CloudFolderSyncDiagnostic] = []
        var listedPaths = Set<String>()
        for deviceDirectory in deviceDirectories {
            guard (try? deviceDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                continue
            }
            let files: [URL]
            do {
                files = try FileManager.default.contentsOfDirectory(
                    at: deviceDirectory,
                    includingPropertiesForKeys: Array(CloudFolderSyncFileStamp.resourceKeys),
                    options: [.skipsHiddenFiles]
                )
            } catch {
                diagnostics.append(.init(kind: .unreadableFile, fileName: deviceDirectory.lastPathComponent))
                continue
            }

            for file in files where file.pathExtension == "json" {
                listedPaths.insert(file.path)
                switch operationFileContents(at: file, cache: cache) {
                case .operation(let operation) where operationSchemaIsSupported(operation):
                    operations.append(operation)
                case .operation, .unsupportedSchema:
                    diagnostics.append(.init(kind: .unsupportedSchema, fileName: file.lastPathComponent))
                case .malformed:
                    diagnostics.append(.init(kind: .malformedOperation, fileName: file.lastPathComponent))
                case .unreadable:
                    diagnostics.append(.init(kind: .unreadableFile, fileName: file.lastPathComponent))
                case .fromNewerClient:
                    // Speaker transcripts or a new collection, for example; not a fault.
                    break
                }
            }
        }
        cache?.retainOperations(atPaths: listedPaths)
        return (operations, diagnostics)
    }

    private enum OperationFileContents {
        case operation(CloudFolderSyncOperation)
        case unsupportedSchema
        case malformed
        case unreadable
        /// Complete, but about a collection or history component this version does not know.
        case fromNewerClient
    }

    /// Decodes an operation file once and reuses the result while the file is unchanged.
    /// Operation files are write-once, so an unchanged size and modification date means
    /// unchanged contents.
    private static func operationFileContents(
        at file: URL,
        cache: CloudFolderSyncCache?
    ) -> OperationFileContents {
        let stamp = (try? file.resourceValues(forKeys: CloudFolderSyncFileStamp.resourceKeys))
            .flatMap { CloudFolderSyncFileStamp($0) }
        if let operation = cache?.operation(atPath: file.path, stamp: stamp) {
            return .operation(operation)
        }
        guard let data = try? Data(contentsOf: file) else {
            return .unreadable
        }
        if let operation = try? decoder.decode(CloudFolderSyncOperation.self, from: data) {
            guard operation.schemaVersion >= 1,
                  [operation.operationId, operation.deviceId, operation.itemId].allSatisfy({
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  }) else { return .malformed }
            cache?.storeOperation(operation, atPath: file.path, stamp: stamp, byteCount: data.count)
            return .operation(operation)
        }
        // Ignored future formats still need complete common metadata. Otherwise a
        // partially downloaded file could be mistaken for a replaced sync package.
        guard let envelope = try? decoder.decode(CloudFolderSyncSchemaEnvelope.self, from: data),
              envelope.isReadable else {
            return .malformed
        }
        if envelope.schemaVersion > 2 { return .unsupportedSchema }
        if case .string(let name) = envelope.collection {
            guard let collection = UserDataSyncCollection(rawValue: name) else {
                return .fromNewerClient
            }
            if envelope.schemaVersion == 1, collection == .history,
               let component = envelope.historyComponent,
               UserDataSyncHistoryComponent(rawValue: component) == nil {
                return .fromNewerClient
            }
        }
        return .malformed
    }

    /// Lists the sync package without reading file contents. Device files are rewritten by
    /// every sync, so only their names take part in the comparison.
    static func packageFingerprint(folderURL: URL) -> CloudFolderSyncPackageFingerprint? {
        packageFingerprint(packageURL: packageURL(for: folderURL))
    }

    private static func packageFingerprint(packageURL: URL) -> CloudFolderSyncPackageFingerprint? {
        let fileManager = FileManager.default
        let operationsURL = packageURL.appendingPathComponent(operationsDirectoryName, isDirectory: true)
        guard fileManager.fileExists(atPath: operationsURL.path) else { return nil }

        let resourceKeys = CloudFolderSyncFileStamp.resourceKeys.union([.isRegularFileKey])
        var files: [String: CloudFolderSyncFileStamp?] = [:]
        for directoryURL in [
            operationsURL,
            packageURL.appendingPathComponent(assetsDirectoryName, isDirectory: true),
        ] {
            guard let enumerator = fileManager.enumerator(
                at: directoryURL,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for case let file as URL in enumerator {
                guard let values = try? file.resourceValues(forKeys: resourceKeys),
                      values.isRegularFile == true else {
                    continue
                }
                files.updateValue(CloudFolderSyncFileStamp(values), forKey: file.path)
            }
        }

        let devicesURL = packageURL.appendingPathComponent(devicesDirectoryName, isDirectory: true)
        let deviceFileNames = (try? fileManager.contentsOfDirectory(
            at: devicesURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.filter { $0.pathExtension == "json" }.map(\.lastPathComponent) ?? []
        return CloudFolderSyncPackageFingerprint(
            files: files,
            deviceFileNames: Set(deviceFileNames)
        )
    }

    /// Removes this device's operation files that no device needs anymore. Files of a pass that
    /// has not completed stay, because they tell what it published. Returns whether files were
    /// removed.
    private static func removeObsoleteOperations(
        in deviceOperationsURL: URL,
        deviceId: String,
        operations: [CloudFolderSyncOperation],
        unfinishedPasses: [String],
        now: Date,
        cache: CloudFolderSyncCache
    ) -> Bool {
        let obsoleteIDs = obsoleteOperationIDs(of: deviceId, in: operations, now: now)
        guard !obsoleteIDs.isEmpty,
              let files = try? FileManager.default.contentsOfDirectory(
                  at: deviceOperationsURL,
                  includingPropertiesForKeys: Array(CloudFolderSyncFileStamp.resourceKeys),
                  options: [.skipsHiddenFiles]
              ) else {
            return false
        }

        var removedFiles = false
        for file in files where file.pathExtension == "json" {
            guard !unfinishedPasses.contains(passTimestamp(of: file)),
                  case .operation(let operation) = operationFileContents(at: file, cache: cache),
                  operation.deviceId == deviceId,
                  obsoleteIDs.contains(operation.operationId),
                  (try? FileManager.default.removeItem(at: file)) != nil else {
                continue
            }
            removedFiles = true
        }
        return removedFiles
    }

    /// Operations of a device that are older than the retention interval and superseded. What
    /// still wins stays, deletes too: a device that was away for longer than the interval would
    /// otherwise bring the item back.
    private static func obsoleteOperationIDs(
        of deviceId: String,
        in operations: [CloudFolderSyncOperation],
        now: Date
    ) -> Set<String> {
        let expired = operations.filter {
            $0.deviceId == deviceId && operationIsValid($0) && operationRegexIsSupported($0)
                && now.timeIntervalSince(latestDate(of: $0)) > tombstoneRetentionInterval
        }
        guard !expired.isEmpty else { return [] }

        // What a device without local items would apply now. Operations still held back for their
        // date do not supersede anything yet.
        let acceptedUntil = now.addingTimeInterval(futureDateTolerance)
        let winners = winningOperations(from: operations.filter { latestDate(of: $0) <= acceptedUntil })
        let legacyItemIDs = LegacyItemIDs(operations: operations)

        func itemKey(_ operation: CloudFolderSyncOperation) -> String {
            if operation.collection == .history {
                return "\(operation.itemId)#\(operation.historyGeneration ?? "")"
            }
            if operation.kind == .upsert, let entry = operation.dictionary {
                return UserDataSyncIdentity.dictionaryItemID(
                    entryType: entry.entryType, original: entry.original, isRegex: entry.isRegex
                )
            }
            if operation.kind == .upsert, let snippet = operation.snippet {
                return UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger)
            }
            return operation.schemaVersion == 1 ? legacyItemIDs.resolve(operation.itemId) : operation.itemId
        }

        let olderDeleteIDs = Set(operations.filter {
            $0.schemaVersion == 1 && $0.kind == .delete && legacyItemIDs.isAlias($0.itemId)
        }.map(\.itemId))

        func isSuperseded(_ operation: CloudFolderSyncOperation) -> Bool {
            guard operation.collection == .history else {
                return winners[itemKey(operation)].map { $0.operationId != operation.operationId } == true
            }
            let rivals = [winners[operationStateKey(operation)], winners[historyDeleteStateKey(itemID: operation.itemId)]]
            return rivals.compactMap(\.self).contains {
                $0.historyGeneration == operation.historyGeneration && prefers($0, over: operation)
            }
        }

        return Set(expired.filter { operation in
            if operation.kind == .upsert {
                // Macs from before regex support look these up when they upgrade, and a literal
                // can hide an older regex with the same folded pattern.
                guard !isLegacyCorrection(operation) else { return false }
                // The upserts in the folder decide which item a delete under an older ID means.
                guard !olderDeleteIDs.contains(itemKey(operation)),
                      olderDeleteIDs.isDisjoint(with: LegacyItemIDs.aliases(of: operation)) else { return false }
            }
            return isSuperseded(operation)
        }.map(\.operationId))
    }

    private static func isLegacyCorrection(_ operation: CloudFolderSyncOperation) -> Bool {
        operation.schemaVersion == 1 && operation.kind == .upsert && operation.dictionary?.entryType == .correction
    }

    private static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try encoder.encode(value)
        try data.write(to: url, options: [.atomic])
    }

    private static func operationTimestamp(_ date: Date) -> String {
        String(Int(date.timeIntervalSince1970 * 1000))
    }

    private static func versionString(for date: Date) -> String {
        iso8601String(from: date)
    }

    /// The date in a version of a dictionary entry, a snippet or their deletion.
    private static func date(ofVersion version: String) -> Date? {
        version.split(separator: "|").last.flatMap { iso8601Date(from: String($0)) }
    }

    private static func dictionaryVersionString(
        for entry: UserDataSyncDictionaryEntry
    ) -> String {
        "dictionary-v3|\(versionString(for: entry.updatedAt))"
    }

    private static func dictionaryFieldPresencePreference(
        candidate: UserDataSyncDictionaryEntry?,
        existing: UserDataSyncDictionaryEntry?
    ) -> Bool? {
        if candidate?.entryType == .correction,
           existing?.entryType == .correction,
           candidate?.isRegexFieldPresent != existing?.isRegexFieldPresent {
            return candidate?.isRegexFieldPresent == true
        }
        guard candidate?.entryType == .term,
              existing?.entryType == .term,
              candidate?.ctcMinSimilarityFieldPresent
                != existing?.ctcMinSimilarityFieldPresent else {
            return nil
        }
        return candidate?.ctcMinSimilarityFieldPresent == true
    }

    /// State keys whose records an applied mutation can change. A history mutation can add
    /// default components or remove the whole item, so it covers every component.
    private static func stateKeys(changedBy mutations: [UserDataSyncMutation]) -> Set<String> {
        var keys = Set<String>()
        for mutation in mutations {
            let historyRecordID: UUID
            switch mutation {
            case .restoreLegacyDictionaryRegex(let entry):
                keys.insert(UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original))
                keys.insert(UserDataSyncIdentity.dictionaryItemID(entryType: entry.entryType, original: entry.original, isRegex: true))
                continue
            case .upsertDictionary(let entry):
                keys.insert(UserDataSyncIdentity.dictionaryItemID(
                    entryType: entry.entryType,
                    original: entry.original,
                    isRegex: entry.isRegex
                ))
                continue
            case .deleteDictionary(let itemID), .deleteSnippet(let itemID):
                keys.insert(itemID)
                continue
            case .upsertSnippet(let snippet):
                keys.insert(UserDataSyncIdentity.snippetItemID(trigger: snippet.trigger))
                continue
            case .restoreSnippetTags:
                // Restored tags keep the exported version. A local edit or deletion that
                // made the store skip the restoration stays pending for the next sync.
                continue
            case .upsertHistoryContent(let content):
                historyRecordID = content.recordID
            case .upsertHistoryInbox(let inbox):
                historyRecordID = inbox.recordID
            case .upsertHistoryAudio(let audio):
                historyRecordID = audio.recordID
            case .upsertHistoryTranscript(let transcript):
                historyRecordID = transcript.recordID
            case .upsertHistorySpeakers(let speakers):
                historyRecordID = speakers.recordID
            case .raiseHistoryDates:
                // Still has to be sent, see `raisedHistoryKeys(from:)`.
                continue
            case .deleteHistory(let recordID):
                historyRecordID = recordID
            }
            let itemID = UserDataSyncIdentity.historyItemID(recordID: historyRecordID)
            for component in UserDataSyncHistoryComponent.allCases {
                keys.insert(UserDataSyncIdentity.historyStateKey(itemID: itemID, component: component))
            }
        }
        return keys
    }

    /// The parts of revived records that got a new date here and go out again.
    private static func raisedHistoryKeys(from mutations: [UserDataSyncMutation]) -> Set<String> {
        Set(mutations.flatMap { mutation -> [String] in
            guard case .raiseHistoryDates(let recordID, let components, _) = mutation else { return [] }
            let itemID = UserDataSyncIdentity.historyItemID(recordID: recordID)
            return components.map { UserDataSyncIdentity.historyStateKey(itemID: itemID, component: $0) }
        })
    }

    /// The components that can be withheld and that another device actually sent, unlike
    /// `stateKeys(changedBy:)`, which lists every component of a changed record.
    private static func receivedWithholdableKeys(from mutations: [UserDataSyncMutation]) -> Set<String> {
        var keys = Set<String>()
        for mutation in mutations {
            switch mutation {
            case .upsertHistoryAudio(let audio):
                keys.insert(historyComponentKey(recordID: audio.recordID, component: .audio))
            case .upsertHistoryTranscript(let transcript):
                keys.insert(historyComponentKey(recordID: transcript.recordID, component: .transcript))
            case .upsertHistorySpeakers(let speakers):
                keys.insert(historyComponentKey(recordID: speakers.recordID, component: .speakers))
            case .deleteHistory(let recordID):
                for component in [UserDataSyncHistoryComponent.audio, .transcript, .speakers] {
                    keys.insert(historyComponentKey(recordID: recordID, component: component))
                }
            default:
                continue
            }
        }
        return keys
    }

    /// Speaker names whose merge kept names this device had and the other
    /// did not: the stored names are newer than the ones applied.
    private static func speakerKeysRequiringRepublish(
        afterApplying mutations: [UserDataSyncMutation],
        records: [String: CloudFolderSyncRecord]
    ) -> Set<String> {
        Set(mutations.compactMap { mutation in
            guard case .upsertHistorySpeakers(let speakers) = mutation else { return nil }
            let key = historyComponentKey(recordID: speakers.recordID, component: .speakers)
            guard let record = records[key], record.version != versionString(for: speakers.updatedAt) else {
                return nil
            }
            return key
        })
    }

    private static func historyComponentKey(recordID: UUID, component: UserDataSyncHistoryComponent) -> String {
        UserDataSyncIdentity.historyStateKey(
            itemID: UserDataSyncIdentity.historyItemID(recordID: recordID),
            component: component
        )
    }

    private static func dictionaryItemIDsRequiringRepublish(
        afterApplying mutations: [UserDataSyncMutation],
        legacyRegexEntries: [UserDataSyncDictionaryEntry]
    ) -> Set<String> {
        Set(mutations.compactMap { mutation in
            guard case .upsertDictionary(let entry) = mutation else { return nil }
            let missingField = entry.entryType == .term
                ? !entry.ctcMinSimilarityFieldPresent
                : !entry.isRegexFieldPresent
            let migratedRegex = entry.isRegex && legacyRegexEntries.contains {
                $0.original.utf8.elementsEqual(entry.original.utf8)
            }
            guard missingField || migratedRegex else { return nil }
            return UserDataSyncIdentity.dictionaryItemID(
                entryType: entry.entryType,
                original: entry.original,
                isRegex: entry.isRegex
            )
        })
    }

    private static func iso8601String(from date: Date) -> String {
        CloudFolderSyncDateFormatters.shared.string(from: date)
    }

    private static func iso8601Date(from string: String) -> Date? {
        CloudFolderSyncDateFormatters.shared.date(from: string)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(iso8601String(from: date))
        }
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = iso8601Date(from: value) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date: \(value)"
            )
        }
        return decoder
    }()

}

private struct CloudFolderSyncSchemaEnvelope: Decodable {
    let schemaVersion: Int
    let operationId: String
    let deviceId: String
    let itemId: String
    let collection: EnumValue
    let kind: EnumValue
    let updatedAt: Date
    let historyComponent: String?

    var isReadable: Bool {
        schemaVersion >= 1 &&
            [operationId, deviceId, itemId].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } &&
            (schemaVersion > 2 || kind.isKnownOperationKind)
    }

    // Match Windows' string and integer enum encodings without interpreting
    // future collection names, operation kinds, or payloads.
    enum EnumValue: Decodable, Equatable {
        case string(String)
        case integer(Int32)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DecodingError.dataCorruptedError(in: container, debugDescription: "Empty sync enum value")
                }
                self = .string(value)
            } else {
                self = .integer(try container.decode(Int32.self))
            }
        }

        var isKnownOperationKind: Bool {
            switch self {
            case .string(let value): CloudFolderSyncOperation.Kind(rawValue: value) != nil
            case .integer(let value): value == 0 || value == 1
            }
        }
    }
}

/// Shared ISO 8601 formatters for sync payloads. Creating a formatter per date dominated
/// snapshot conversion; ISO8601DateFormatter wraps a CFDateFormatter, which is not
/// thread-safe, so the shared instances are only used under the lock.
final class CloudFolderSyncDateFormatters: @unchecked Sendable {
    static let shared = CloudFolderSyncDateFormatters()

    private let lock = NSLock()
    private let fractionalFormatter: ISO8601DateFormatter
    private let wholeSecondFormatter: ISO8601DateFormatter

    private init() {
        fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        wholeSecondFormatter = ISO8601DateFormatter()
        wholeSecondFormatter.formatOptions = [.withInternetDateTime]
    }

    func string(from date: Date) -> String {
        lock.withLock { fractionalFormatter.string(from: date) }
    }

    func date(from string: String) -> Date? {
        lock.withLock {
            fractionalFormatter.date(from: string) ?? wholeSecondFormatter.date(from: string)
        }
    }
}

/// Size and modification date of a file, used to reuse work for files that did not change.
struct CloudFolderSyncFileStamp: Equatable, Sendable {
    static let resourceKeys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]

    let byteCount: Int
    let modificationDate: Date

    init?(_ values: URLResourceValues) {
        guard let byteCount = values.fileSize,
              let modificationDate = values.contentModificationDate else {
            return nil
        }
        self.byteCount = byteCount
        self.modificationDate = modificationDate
    }

    /// Reads fresh metadata instead of values cached on a long-lived URL.
    init?(fileAt url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let byteCount = (attributes[.size] as? NSNumber)?.intValue,
              let modificationDate = attributes[.modificationDate] as? Date else {
            return nil
        }
        self.byteCount = byteCount
        self.modificationDate = modificationDate
    }
}

struct CloudFolderSyncPackageFingerprint: Equatable, Sendable {
    let files: [String: CloudFolderSyncFileStamp?]
    let deviceFileNames: Set<String>
}

/// Caches owned by the sync controller so repeated syncs skip unchanged files. Entries are
/// keyed by path and only reused while the file keeps the stamp it had when it was read.
final class CloudFolderSyncCache: @unchecked Sendable {
    private struct CachedOperation {
        let stamp: CloudFolderSyncFileStamp
        let operation: CloudFolderSyncOperation
    }

    private struct CachedDigest {
        let stamp: CloudFolderSyncFileStamp
        let sha256: String
        let byteCount: Int64
    }

    private let lock = NSLock()
    private var operations: [String: CachedOperation] = [:]
    private var digests: [String: CachedDigest] = [:]

    func operation(atPath path: String, stamp: CloudFolderSyncFileStamp?) -> CloudFolderSyncOperation? {
        guard let stamp else { return nil }
        return lock.withLock {
            guard let cached = operations[path], cached.stamp == stamp else { return nil }
            return cached.operation
        }
    }

    func storeOperation(
        _ operation: CloudFolderSyncOperation,
        atPath path: String,
        stamp: CloudFolderSyncFileStamp?,
        byteCount: Int
    ) {
        guard let stamp, stamp.byteCount == byteCount else { return }
        lock.withLock {
            operations[path] = CachedOperation(stamp: stamp, operation: operation)
        }
    }

    func retainOperations(atPaths paths: Set<String>) {
        lock.withLock {
            operations = operations.filter { paths.contains($0.key) }
        }
    }

    func digest(
        of url: URL,
        compute: (URL) throws -> (sha256: String, byteCount: Int64)
    ) rethrows -> (sha256: String, byteCount: Int64) {
        let path = url.path
        let stamp = CloudFolderSyncFileStamp(fileAt: url)
        if let stamp,
           let cached = lock.withLock({ digests[path] }),
           cached.stamp == stamp {
            return (cached.sha256, cached.byteCount)
        }
        let digest = try compute(url)
        // Only remember digests of files that did not change while they were hashed.
        if let stamp,
           Int64(stamp.byteCount) == digest.byteCount,
           CloudFolderSyncFileStamp(fileAt: url) == stamp {
            lock.withLock {
                digests[path] = CachedDigest(stamp: stamp, sha256: digest.sha256, byteCount: digest.byteCount)
            }
        }
        return digest
    }

    func retainDigests(atPaths paths: Set<String>) {
        lock.withLock {
            digests = digests.filter { paths.contains($0.key) }
        }
    }
}

private extension CloudFolderSyncOperation {
    /// Whether it has the text that a record here lacks.
    func bringsText(to local: CloudFolderSyncRecord?) -> Bool {
        historyContent?.hasText == true && local?.historyContent?.hasText == false
    }
}

struct CloudFolderSyncRecord: Equatable, Sendable {
    let collection: UserDataSyncCollection
    let itemID: String
    let updatedAt: Date
    let version: String
    let dictionary: UserDataSyncDictionaryEntry?
    let snippet: UserDataSyncSnippet?
    let historyComponent: UserDataSyncHistoryComponent?
    let historyContent: UserDataSyncHistoryContentV1?
    let historyInbox: UserDataSyncHistoryInboxV1?
    let historyAudio: UserDataSyncHistoryAudioV1?
    var historyTranscript: UserDataSyncHistoryTranscriptV1? = nil
    var historySpeakers: UserDataSyncHistorySpeakersV1? = nil

    var stateKey: String {
        guard let historyComponent else { return itemID }
        return UserDataSyncIdentity.historyStateKey(
            itemID: itemID,
            component: historyComponent
        )
    }

    /// Whether a History operation holds what this record already has.
    func hasSameHistory(as operation: CloudFolderSyncOperation) -> Bool {
        historyComponent == operation.historyComponent
            && historyContent == operation.historyContent
            && historyInbox == operation.historyInbox
            // The rest describes the same file, and its origin dates it like the text.
            && historyAudio?.relativeAssetPath == operation.historyAudio?.relativeAssetPath
            && historyTranscript == operation.historyTranscript
            && historySpeakers == operation.historySpeakers
    }
}
