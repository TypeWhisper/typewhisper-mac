import Foundation
import SwiftData
import Combine
import TypeWhisperPluginSDK
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "HistoryService")

struct HistoryPage {
    let records: [TranscriptionRecord]
    let totalCount: Int
    let offset: Int

    var hasMore: Bool { offset + records.count < totalCount }
}

struct HistoryQuery: Sendable {
    enum Collection: Sendable {
        case all
        case inbox
        case withAudio
        case withSpeakers
        case failed
    }

    enum SortOrder: Sendable {
        case newest
        case oldest
        case duration
        case appName
    }

    var searchText = ""
    var appBundleIdentifier: String?
    var cutoffDate: Date?
    var collection: Collection = .all
    var originDeviceID: String?
    var includeLegacyCurrentMacRecords = false
    var source: RecordingSource?
    var sortOrder: SortOrder = .newest

    var hasSearchText: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the query is evaluated by enumerating the complete history instead of a
    /// SQLite page, because device identity and free-text search are matched in memory.
    var requiresPostFiltering: Bool {
        hasSearchText
            || originDeviceID != nil
            || appBundleIdentifier != nil
            || cutoffDate != nil
            || source != nil
    }
}

/// Evaluates the history filters that are applied during enumeration instead of in SQLite.
/// Built once per query so the search text is normalized once rather than for every record.
struct HistoryPostFilter {
    private let query: HistoryQuery
    private let searchText: String
    private let sourcesMatchingSearch: Set<RecordingSource>

    init(query: HistoryQuery) {
        let searchText = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        self.query = query
        self.searchText = searchText
        sourcesMatchingSearch = searchText.isEmpty
            ? []
            : Set(RecordingSource.allCases.filter { Self.text($0.displayName, contains: searchText) })
    }

    func matches(_ record: TranscriptionRecord) -> Bool {
        if let appBundleIdentifier = query.appBundleIdentifier,
           record.appBundleIdentifier != appBundleIdentifier {
            return false
        }
        if let cutoffDate = query.cutoffDate, record.timestamp < cutoffDate { return false }
        if let source = query.source, record.source != source { return false }
        if let originDeviceID = query.originDeviceID,
           !Self.matchesDevice(record, deviceID: originDeviceID, includeLegacyMac: query.includeLegacyCurrentMacRecords) {
            return false
        }
        return matchesSearchText(record)
    }

    func matchesSearchText(_ record: TranscriptionRecord) -> Bool {
        guard !searchText.isEmpty else { return true }
        return Self.text(record.rawText, contains: searchText)
            || Self.text(record.finalText, contains: searchText)
            || (record.renderedDocument.map { Self.text($0, contains: searchText) } ?? false)
            || (record.appName.map { Self.text($0, contains: searchText) } ?? false)
            || (record.appDomain.map { Self.text($0, contains: searchText) } ?? false)
            || sourcesMatchingSearch.contains(record.source)
            || matchesSpeakerName(record)
    }

    /// Recordings are also found by the names of their speakers. Only the
    /// names are decoded, not the transcript they belong to: a name from an
    /// earlier detection run still finds the recording.
    private func matchesSpeakerName(_ record: TranscriptionRecord) -> Bool {
        guard let data = record.speakerNamesData,
              let names = try? JSONDecoder().decode(SpeakerNameTable.self, from: data) else { return false }
        return names.entries.contains { Self.text($0.displayName, contains: searchText) }
    }

    /// Case-insensitive and diacritic-sensitive, like the former lowercased comparison,
    /// without allocating lowercased copies of every searched field.
    static func text(_ text: String, contains searchText: String) -> Bool {
        text.range(of: searchText, options: .caseInsensitive) != nil
    }

    static func matchesDevice(
        _ record: TranscriptionRecord,
        deviceID: String,
        includeLegacyMac: Bool
    ) -> Bool {
        let storedID = record.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if storedID == deviceID { return true }
        guard storedID.isEmpty else { return false }

        let normalizedPlatform = record.originPlatformRaw.lowercased()
        if includeLegacyMac, normalizedPlatform.contains("mac") { return true }
        return deviceID == "platform:\(normalizedPlatform.isEmpty ? "unknown" : normalizedPlatform)"
    }
}

struct HistoryAppFacet: Hashable, Sendable {
    let bundleID: String
    let name: String
    let count: Int
}

struct HistoryDeviceFacet: Hashable, Sendable {
    let deviceID: String
    let platform: String
    let source: RecordingSource
    let count: Int
}

struct HistoryFacets: Sendable {
    let totalCount: Int
    let inboxCount: Int
    let audioCount: Int
    let speakerCount: Int
    let failedCount: Int
    let apps: [HistoryAppFacet]
    let devices: [HistoryDeviceFacet]
}

/// A saved change to History's records, for code that keeps data derived from them,
/// such as a search index.
enum HistoryRecordChange: Equatable, Sendable {
    /// Records that were added, or whose text, title, timing, speakers or speaker
    /// names changed. Inbox, audio and detection-state changes are not reported.
    case upserted(Set<UUID>)
    case removed(Set<UUID>)
    /// Every record was removed.
    case cleared
}

/// A Recorder recording's transcript for History, without audio or speakers.
struct RecorderTranscript: Equatable, Sendable {
    /// The Recorder's `recording_id` for the audio file.
    let recordingID: UUID
    let text: String
    /// The recording's file name without its extension.
    let title: String?
    let recordedAt: Date?
    let durationSeconds: Double
    var language: String? = nil
    /// Empty when the engine is not known, as for recordings from earlier versions.
    var engineUsed = ""
    var modelUsed: String? = nil
}

@MainActor
final class HistoryService: ObservableObject {
    static let pluginSyncActionID = "com.typewhisper.history.transcription-updated"
    static let recentRecordsLimit = 20

    private struct PluginSyncPayload: Codable {
        let id: UUID
        let rawText: String
        let finalText: String
        let language: String?
        let engineUsed: String
        let modelUsed: String?
        let durationSeconds: Double
        let appName: String?
        let bundleIdentifier: String?
        let url: String?
        let pipelineSteps: [String]
    }

    /// A deliberately bounded cache for surfaces that only need recent history.
    /// Consumers requiring completeness must use `fetchPage`, `record(withID:)`,
    /// `recordCount`, or `allRecords` instead.
    @Published private(set) var recentRecords: [TranscriptionRecord] = []

    private let modelContainer: ModelContainer
    private let modelContext: ModelContext
    private let eventEmitter: @MainActor (TypeWhisperEvent) -> Void
    private let historySyncPreferences: HistorySyncPreferences?
    private let speakerNameWriter: @MainActor (ModelContext) throws -> Void
    private let versionWriter: @MainActor (ModelContext) throws -> Void

    private(set) var totalRecords: Int = 0

    /// Sends each change on the main actor, after the save. A failed save is only
    /// logged and its change is still sent, so code that reads records on a context
    /// of its own may not find the change there.
    let changes = PassthroughSubject<HistoryRecordChange, Never>()
    /// Reads records for the search index off the main actor.
    var searchRecordReader: HistorySearchRecordReader { HistorySearchRecordReader(container: modelContainer) }
    /// Preserve local enrollment evidence before a name or speaker correction.
    var onSpeakerNamesWillChange: ((TranscriptionRecord) throws -> Void)?
    /// A pending detector must finish before a version replaces the text it captured.
    var isSpeakerDetectionActive: ((UUID) -> Bool)?
    /// Called with the record once a saved transcription version became its text, before
    /// its change is sent, so a Recorder recording's files get that text first.
    var onTranscriptionVersionPromoted: (@MainActor (TranscriptionRecord) -> Void)?

    /// Incremented by `clearAll()`. Records captured before a clear but added afterwards, such
    /// as dictations persisted after insertion, pass the generation they were captured in.
    private(set) var clearGeneration = 0

    /// True for the store of results that are not saved in History. It writes nothing to
    /// disk, does not sync and tells no plugin about its records, whose audio is the file
    /// they were made from.
    let isInMemory: Bool
    /// The files the records of an in-memory store were made from.
    private var sourceAudioURLs: [UUID: URL] = [:]
    private let audioDirectory: URL
    private let backgroundAudioWrites = BackgroundAudioWrites()

    init(
        appSupportDirectory: URL = AppConstants.appSupportDirectory,
        historySyncPreferences: HistorySyncPreferences? = nil,
        eventEmitter: @escaping @MainActor (TypeWhisperEvent) -> Void = { event in
            EventBus.shared?.emit(event)
        },
        speakerNameWriter: @escaping @MainActor (ModelContext) throws -> Void = { try $0.save() },
        versionWriter: @escaping @MainActor (ModelContext) throws -> Void = { try $0.save() }
    ) {
        let storeDir = appSupportDirectory
        isInMemory = false
        self.eventEmitter = eventEmitter
        self.historySyncPreferences = historySyncPreferences
        self.speakerNameWriter = speakerNameWriter
        self.versionWriter = versionWriter

        let audioDir = storeDir.appendingPathComponent("audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        self.audioDirectory = audioDir

        do {
            let (container, context) = try SwiftDataStoreFactory.create(
                for: [TranscriptionRecord.self],
                storeName: "history",
                in: appSupportDirectory
            )
            modelContainer = container
            modelContext = context
        } catch {
            fatalError("Failed to initialize history store: \(error)")
        }

        migrateWordsCountIfNeeded()
        refreshRecentRecords()
    }

    private init(inMemoryStore: (container: ModelContainer, context: ModelContext)) {
        isInMemory = true
        eventEmitter = { _ in }
        historySyncPreferences = nil
        speakerNameWriter = { try $0.save() }
        versionWriter = { try $0.save() }
        // No file can be written below it.
        audioDirectory = URL(fileURLWithPath: "/dev/null", isDirectory: true)
        modelContainer = inMemoryStore.container
        modelContext = inMemoryStore.context
    }

    /// A store for results that are kept until the app quits instead of in History.
    static func inMemory() throws -> HistoryService {
        HistoryService(inMemoryStore: try SwiftDataStoreFactory.createInMemory(for: [TranscriptionRecord.self]))
    }

    @discardableResult
    func addRecord(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        rawText: String,
        finalText: String,
        appName: String?,
        appBundleIdentifier: String?,
        appURL: String? = nil,
        durationSeconds: Double,
        language: String?,
        engineUsed: String,
        modelUsed: String? = nil,
        audioSamples: [Float]? = nil,
        pipelineSteps: [String]? = nil,
        llmUsage: HistoryLLMUsage? = nil
    ) -> Bool {
        guard let texts = Self.validatedRecordTexts(
            rawText: rawText,
            finalText: finalText,
            durationSeconds: durationSeconds
        ) else {
            return false
        }

        insertRecord(
            id: id,
            timestamp: timestamp,
            rawText: texts.rawText,
            finalText: texts.finalText,
            appName: appName,
            appBundleIdentifier: appBundleIdentifier,
            appURL: appURL,
            durationSeconds: durationSeconds,
            language: language,
            engineUsed: engineUsed,
            modelUsed: modelUsed,
            audioFileName: audioSamples.flatMap { writeAudioFile($0, forRecordID: id) },
            pipelineSteps: pipelineSteps,
            llmUsage: llmUsage
        )
        return true
    }

    /// Adds a record whose audio file was already written with `writeAudioFile(_:forRecordID:)`
    /// or `writeAudioFileInBackground(_:forRecordID:)`. If the record is rejected, that audio
    /// file is removed so it is not left behind without a record. A record captured in an
    /// earlier `clearGeneration` is rejected, so a cleared history does not repopulate.
    @discardableResult
    func addRecord(
        id: UUID,
        timestamp: Date = Date(),
        rawText: String,
        finalText: String,
        appName: String?,
        appBundleIdentifier: String?,
        appURL: String? = nil,
        durationSeconds: Double,
        language: String?,
        engineUsed: String,
        modelUsed: String? = nil,
        audioFileName: String?,
        pipelineSteps: [String]? = nil,
        llmUsage: HistoryLLMUsage? = nil,
        dictationTiming: HistoryDictationTiming? = nil,
        capturedInClearGeneration: Int? = nil
    ) -> Bool {
        let wasCleared = capturedInClearGeneration.map { $0 != clearGeneration } ?? false
        if wasCleared {
            logger.info("Skipping history record: history was cleared after it was captured")
        }
        guard !wasCleared, let texts = Self.validatedRecordTexts(
            rawText: rawText,
            finalText: finalText,
            durationSeconds: durationSeconds
        ) else {
            if let audioFileName {
                try? FileManager.default.removeItem(at: audioDirectory.appendingPathComponent(audioFileName))
            }
            return false
        }

        insertRecord(
            id: id,
            timestamp: timestamp,
            rawText: texts.rawText,
            finalText: texts.finalText,
            appName: appName,
            appBundleIdentifier: appBundleIdentifier,
            appURL: appURL,
            durationSeconds: durationSeconds,
            language: language,
            engineUsed: engineUsed,
            modelUsed: modelUsed,
            audioFileName: audioFileName,
            pipelineSteps: pipelineSteps,
            llmUsage: llmUsage,
            dictationTiming: dictationTiming
        )
        return true
    }

    /// Encodes and writes a record's audio file. Returns the file name for
    /// `addRecord(id:audioFileName:)`, or nil if nothing was written.
    func writeAudioFile(_ samples: [Float], forRecordID id: UUID) -> String? {
        guard !samples.isEmpty else { return nil }
        let fileName = Self.audioFileName(for: id)
        return Self.writeAudioFile(samples, to: audioDirectory.appendingPathComponent(fileName)) ? fileName : nil
    }

    /// Like `writeAudioFile(_:forRecordID:)`, but encodes and writes off the main actor.
    func writeAudioFileInBackground(_ samples: [Float], forRecordID id: UUID) async -> String? {
        guard !samples.isEmpty else { return nil }
        let fileName = Self.audioFileName(for: id)
        let fileURL = audioDirectory.appendingPathComponent(fileName)
        let backgroundAudioWrites = backgroundAudioWrites
        let didWriteAudio = await Task.detached(priority: .utility) {
            backgroundAudioWrites.write(fileName) {
                Self.writeAudioFile(samples, to: fileURL)
            }
        }.value
        return didWriteAudio ? fileName : nil
    }

    /// Removes a record's audio file and keeps a background write still in flight for that
    /// record from writing it afterwards. Used when a record will never be added, for example
    /// when history was cleared before a termination flush persisted the dictation.
    func discardAudioFile(forRecordID id: UUID) {
        let fileName = Self.audioFileName(for: id)
        let fileURL = audioDirectory.appendingPathComponent(fileName)
        backgroundAudioWrites.discard(fileName) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private static func validatedRecordTexts(
        rawText: String,
        finalText: String,
        durationSeconds: Double
    ) -> (rawText: String, finalText: String)? {
        let sanitizedRaw = sanitize(rawText)
        let sanitizedFinal = sanitize(finalText)
        guard !sanitizedRaw.isEmpty, !sanitizedFinal.isEmpty else {
            logger.warning("Skipping history record: empty text after sanitization")
            return nil
        }
        guard durationSeconds.isFinite, durationSeconds >= 0 else {
            logger.warning("Skipping history record: invalid duration \(durationSeconds)")
            return nil
        }
        return (sanitizedRaw, sanitizedFinal)
    }

    private nonisolated static func audioFileName(for recordID: UUID) -> String {
        "\(recordID.uuidString).wav"
    }

    private nonisolated static func writeAudioFile(_ samples: [Float], to fileURL: URL) -> Bool {
        let wavData = WavEncoder.encode(samples)
        do {
            try wavData.write(to: fileURL, options: .atomic)
            logger.info("Saved audio file: \(fileURL.lastPathComponent)")
            return true
        } catch {
            logger.error("Failed to save audio file: \(error.localizedDescription)")
            return false
        }
    }

    private func insertRecord(
        id: UUID,
        timestamp: Date,
        rawText: String,
        finalText: String,
        appName: String?,
        appBundleIdentifier: String?,
        appURL: String?,
        durationSeconds: Double,
        language: String?,
        engineUsed: String,
        modelUsed: String?,
        audioFileName: String?,
        pipelineSteps: [String]?,
        llmUsage: HistoryLLMUsage?,
        dictationTiming: HistoryDictationTiming? = nil
    ) {
        let record = TranscriptionRecord(
            id: id,
            timestamp: timestamp,
            rawText: rawText,
            finalText: finalText,
            appName: appName.flatMap { let s = Self.sanitize($0); return s.isEmpty ? nil : s },
            appBundleIdentifier: appBundleIdentifier,
            appURL: appURL,
            durationSeconds: durationSeconds,
            language: language,
            engineUsed: engineUsed.isEmpty ? "unknown" : engineUsed,
            modelUsed: modelUsed,
            audioFileName: audioFileName
        )
        record.pipelineStepList = pipelineSteps ?? []
        // Set before the first save so the first synchronized content carries it.
        record.llmUsage = llmUsage
        record.dictationStopToTranscriptSeconds = dictationTiming?.stopToTranscriptSeconds
        record.dictationWorkflowSeconds = dictationTiming?.workflowSeconds
        record.originDeviceID = historySyncPreferences?.deviceID ?? ""
        record.originPlatformRaw = "macOS"
        record.source = .mac
        record.historySyncAudioEligible = historySyncPreferences?.isEnabled == true
            && historySyncPreferences?.isAudioEnabled == true
            && audioFileName != nil
        modelContext.insert(record)
        save()
        refreshRecentRecords()
        changes.send(.upserted([id]))
    }

    // MARK: - Speaker transcripts

    /// Where the audio of a recording or imported file with speaker detection is stored.
    func speakerAudioFileURL(forRecordID id: UUID) -> URL {
        audioDirectory.appendingPathComponent(Self.speakerAudioFileName(for: id))
    }

    nonisolated static func speakerAudioFileName(for recordID: UUID) -> String {
        "\(recordID.uuidString).m4a"
    }

    /// Adds a Recorder recording or an imported file whose audio was already
    /// written to `speakerAudioFileURL(forRecordID:)`. The record waits for
    /// speaker detection (`pending`) unless a finished transcript is given.
    /// - Parameter sourceAudioURL: The file the recording came from. An in-memory store
    ///   plays it instead of a copy; History ignores it.
    @discardableResult
    func addSpeakerRecord(
        id: UUID,
        timestamp: Date = Date(),
        text: String,
        title: String?,
        source: RecordingSource,
        durationSeconds: Double,
        language: String?,
        engineUsed: String,
        modelUsed: String? = nil,
        timedText: [TimedTextEntry],
        granularity: TimedTextGranularity,
        words: [TranscriptionWord] = [],
        ownSpeech: [ClosedRange<TimeInterval>] = [],
        othersSpeech: [ClosedRange<TimeInterval>] = [],
        recorderRecordingID: UUID? = nil,
        transcript: SpeakerTranscript? = nil,
        capturedInClearGeneration: Int? = nil,
        sourceAudioURL: URL? = nil
    ) -> Bool {
        let audioFileName = isInMemory ? nil : Self.speakerAudioFileName(for: id)
        // A recording captured before History was cleared stays cleared.
        let wasCleared = capturedInClearGeneration.map { $0 != clearGeneration } ?? false
        guard !wasCleared, let texts = Self.validatedRecordTexts(
            rawText: text,
            finalText: text,
            durationSeconds: durationSeconds
        ), transcript?.isValid != false else {
            if let audioFileName {
                try? FileManager.default.removeItem(at: audioDirectory.appendingPathComponent(audioFileName))
            }
            return false
        }
        if isInMemory { sourceAudioURLs[id] = sourceAudioURL }
        let record = TranscriptionRecord(
            id: id,
            timestamp: timestamp,
            rawText: texts.rawText,
            finalText: texts.finalText,
            appName: title.flatMap { let s = Self.sanitize($0); return s.isEmpty ? nil : s },
            durationSeconds: durationSeconds,
            language: language,
            engineUsed: engineUsed.isEmpty ? "unknown" : engineUsed,
            modelUsed: modelUsed,
            audioFileName: audioFileName
        )
        record.originDeviceID = historySyncPreferences?.deviceID ?? ""
        record.originPlatformRaw = "macOS"
        record.source = source
        // History audio sync carries WAV only; speaker audio follows with speaker sync.
        record.historySyncAudioEligible = false
        record.timedText = timedText
        record.timedTextGranularity = granularity
        record.speakerWords = words
        record.speakerOwnSpeech = ownSpeech
        record.speakerOthersSpeech = othersSpeech
        record.recorderRecordingID = recorderRecordingID
        record.speakerTranscript = transcript
        record.speakerTranscriptState = transcript == nil ? .pending : .ready
        if transcript != nil { record.speakerTranscriptUpdatedAt = Date() }
        modelContext.insert(record)
        save()
        refreshRecentRecords()
        changes.send(.upserted([id]))
        return true
    }

    func setSpeakerTranscriptState(_ state: SpeakerTranscriptState?, forRecordID id: UUID) {
        guard let record = record(withID: id), record.speakerTranscriptState != state else { return }
        record.speakerTranscriptState = state
        save()
        refreshRecentRecords()
    }

    func setTimedText(
        _ timedText: [TimedTextEntry],
        granularity: TimedTextGranularity,
        words: [TranscriptionWord] = [],
        wordsAreFromSecondPass: Bool = false,
        forRecordID id: UUID
    ) {
        guard let record = record(withID: id) else { return }
        record.timedText = timedText
        record.timedTextGranularity = granularity
        record.speakerWords = words
        record.speakerWordsAreFromSecondPass = wordsAreFromSecondPass ? true : nil
        save()
        changes.send(.upserted([id]))
    }

    /// Stores the result of a detection run. Names given for an earlier run
    /// no longer apply and are removed unless new ones are passed.
    @discardableResult
    func storeSpeakerTranscript(
        _ transcript: SpeakerTranscript,
        names: SpeakerNameTable? = nil,
        forRecordID id: UUID
    ) -> Bool {
        guard transcript.isValid, let record = record(withID: id) else { return false }
        let now = Date()
        let namesDate = nameChangeDate(for: record, now: now)
        // A new run replaces the names too, even when it carries none over.
        if record.speakerNamesData != nil || names != nil { record.speakerNamesUpdatedAt = namesDate }
        record.speakerTranscript = transcript
        record.speakerNames = names.flatMap {
            $0.applies(to: transcript) ? $0.stamped(against: nil, at: namesDate) : nil
        }
        record.speakerTranscriptState = .ready
        record.speakerTranscriptUpdatedAt = changeDate(after: record.speakerTranscriptUpdatedAt, in: record, now: now)
        save()
        refreshRecentRecords()
        changes.send(.upserted([id]))
        return true
    }

    /// Stores a correction of the current transcript: reassigned, merged,
    /// split, or edited turns. Speakers are numbered again by first
    /// appearance and their names move with them.
    @discardableResult
    func updateSpeakerTranscript(
        _ transcript: SpeakerTranscript,
        names: SpeakerNameTable?,
        forRecordID id: UUID,
        updatesText: Bool = false
    ) -> Bool {
        guard let record = record(withID: id),
              record.speakerTranscript?.revision == transcript.revision else { return false }
        do { try onSpeakerNamesWillChange?(record) } catch { return false }
        let (renumbered, newSpeakerIDs) = transcript.renumbered()
        guard renumbered.isValid else { return false }
        // An edit that removes all text would leave the record's text and
        // the transcript out of step.
        let text = Self.sanitize(renumbered.joinedText)
        guard !updatesText || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let movedNames = names?.renamingSpeakers(newSpeakerIDs)
        let now = Date()
        let namesDate = nameChangeDate(for: record, now: now)
        if record.speakerTranscript != renumbered {
            record.speakerTranscriptUpdatedAt = changeDate(after: record.speakerTranscriptUpdatedAt, in: record, now: now)
        }
        // Names moved to renumbered speakers are new names there; the old
        // speakers' names are recorded as removed so other devices drop them.
        let newNames = movedNames
            .map { $0.stamped(against: record.speakerNames, at: namesDate) }
            .flatMap { $0.isEmpty ? nil : $0 }
        if !(newNames?.hasSameNames(as: record.speakerNames) ?? (record.speakerNames == nil)) {
            record.speakerNamesUpdatedAt = namesDate
        }
        record.speakerTranscript = renumbered
        record.speakerNames = newNames
        if updatesText {
            record.finalText = text
            record.renderedDocument = nil
            record.synchronizedStructuredDocument = nil
            record.wordsCount = WordCount.count(in: text)
            record.contentUpdatedAt = changeDate(after: record.contentUpdatedAt, in: record, now: now)
        }
        save()
        refreshRecentRecords()
        changes.send(.upserted([id]))
        if updatesText { emitPluginSyncEvent(for: record) }
        return true
    }

    /// The newest records with speaker detection, whatever its state.
    func speakerRecords(limit: Int? = nil) -> [TranscriptionRecord] {
        var descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.speakerTranscriptStateRaw != nil },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    /// The record a Recorder recording was saved as, with or without speakers.
    /// Throws when the lookup fails, so a failed fetch is not mistaken for a
    /// recording without a record.
    func record(forRecorderRecordingID recordingID: UUID) throws -> TranscriptionRecord? {
        var descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.recorderRecordingID == recordingID },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    // MARK: - Recorder transcripts

    /// Saves a Recorder recording's transcript as a record without audio or speakers.
    /// A recording that already has such a record gets the new text; a record with
    /// speakers is left as it is. Returns the record's ID, or nil when nothing was saved.
    @discardableResult
    func saveRecorderTranscript(_ transcript: RecorderTranscript) -> UUID? {
        let existing: TranscriptionRecord?
        do {
            existing = try record(forRecorderRecordingID: transcript.recordingID)
        } catch {
            // Without the lookup a second record for the same recording could be saved.
            logger.error("Failed to look up the record of a recording: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let texts = Self.validatedRecordTexts(
            rawText: transcript.text,
            finalText: transcript.text,
            durationSeconds: transcript.durationSeconds
        ) else { return nil }
        guard let existing else {
            let record = makeRecorderRecord(transcript, text: texts.finalText)
            modelContext.insert(record)
            save()
            refreshRecentRecords()
            changes.send(.upserted([record.id]))
            return record.id
        }
        guard existing.speakerTranscriptState == nil, existing.rawText != texts.rawText else { return existing.id }
        existing.rawText = texts.rawText
        existing.finalText = texts.finalText
        existing.renderedDocument = nil
        existing.synchronizedStructuredDocument = nil
        existing.wordsCount = WordCount.count(in: texts.finalText)
        existing.language = transcript.language ?? existing.language
        if !transcript.engineUsed.isEmpty { existing.engineUsed = transcript.engineUsed }
        existing.modelUsed = transcript.modelUsed ?? existing.modelUsed
        existing.contentUpdatedAt = changeDate(after: existing.contentUpdatedAt, in: existing)
        save()
        refreshRecentRecords()
        changes.send(.upserted([existing.id]))
        emitPluginSyncEvent(for: existing)
        return existing.id
    }

    /// Adds records for recordings that were transcribed before the Recorder saved
    /// to History. Recordings that have a record keep it. Returns how many were added.
    @discardableResult
    func importRecorderTranscripts(_ transcripts: [RecorderTranscript]) -> Int {
        guard !transcripts.isEmpty else { return 0 }
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.recorderRecordingID != nil }
        )
        guard let existing = try? modelContext.fetch(descriptor) else {
            logger.error("Failed to look up the records of earlier recordings")
            return 0
        }
        var knownRecordingIDs = Set(existing.compactMap(\.recorderRecordingID))
        var addedIDs = Set<UUID>()
        for transcript in transcripts where knownRecordingIDs.insert(transcript.recordingID).inserted {
            guard let texts = Self.validatedRecordTexts(
                rawText: transcript.text,
                finalText: transcript.text,
                durationSeconds: transcript.durationSeconds
            ) else { continue }
            let record = makeRecorderRecord(transcript, text: texts.finalText)
            modelContext.insert(record)
            addedIDs.insert(record.id)
        }
        guard !addedIDs.isEmpty else { return 0 }
        save()
        refreshRecentRecords()
        changes.send(.upserted(addedIDs))
        return addedIDs.count
    }

    /// Marks which records of Recorder recordings can play the Recorder's file, for the
    /// audio icon and the With Audio filter. `recordingIDs` are the recordings whose
    /// audio the Recorder's folders hold. Records with History audio are left as they are.
    func updateRecorderAudioAvailability(recordingIDs: Set<UUID>) {
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.recorderRecordingID != nil && $0.audioFileName == nil }
        )
        guard let records = try? modelContext.fetch(descriptor) else {
            logger.error("Failed to look up the records of Recorder recordings")
            return
        }
        var changed = false
        for record in records {
            let isAvailable = record.recorderRecordingID.map(recordingIDs.contains) ?? false
            guard record.recorderAudioAvailable != isAvailable else { continue }
            record.recorderAudioAvailable = isAvailable
            changed = true
        }
        guard changed else { return }
        // Not a content change: no `changes` event, so sync and the search index skip it.
        save()
        refreshRecentRecords()
    }

    func setRecorderAudioAvailable(_ isAvailable: Bool, forRecordID id: UUID) {
        guard let record = record(withID: id), record.audioFileName == nil,
              record.recorderAudioAvailable != isAvailable else { return }
        record.recorderAudioAvailable = isAvailable
        save()
        refreshRecentRecords()
    }

    private func makeRecorderRecord(_ transcript: RecorderTranscript, text: String) -> TranscriptionRecord {
        let record = TranscriptionRecord(
            timestamp: transcript.recordedAt ?? Date(),
            rawText: text,
            finalText: text,
            appName: transcript.title.flatMap { let s = Self.sanitize($0); return s.isEmpty ? nil : s },
            durationSeconds: transcript.durationSeconds,
            language: transcript.language,
            engineUsed: transcript.engineUsed.isEmpty ? "unknown" : transcript.engineUsed,
            modelUsed: transcript.modelUsed
        )
        record.originDeviceID = historySyncPreferences?.deviceID ?? ""
        record.originPlatformRaw = "macOS"
        record.source = .recorder
        // The audio stays in the Recorder's folder.
        record.historySyncAudioEligible = false
        record.recorderRecordingID = transcript.recordingID
        record.recorderAudioAvailable = true
        return record
    }

    /// Records that have speaker names, newest first.
    func recordsWithSpeakerNames() -> [TranscriptionRecord] {
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.speakerNamesData != nil },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        return (try? modelContext.fetch(descriptor)) ?? []
    }

    /// Renames the speakers linked to a voice profile in every recording.
    func renameSpeakers(linkedTo profileID: UUID, to name: String) {
        var changedIDs = Set<UUID>()
        let now = Date()
        for record in recordsWithSpeakerNames() {
            guard let original = record.speakerNames else { continue }
            var names = original
            let date = nameChangeDate(for: record, now: now)
            for entry in names.entries where entry.profileID == profileID && entry.displayName != name {
                names.setName(name, for: entry.speakerID, profileID: profileID, isSuggestion: entry.isSuggestion == true)
                changedIDs.insert(record.id)
                // A renamed suggestion is still only a suggestion and is not synced.
                if entry.isSuggestion != true { record.speakerNamesUpdatedAt = date }
            }
            record.speakerNames = names.stamped(against: original, at: date)
        }
        guard !changedIDs.isEmpty else { return }
        save()
        refreshRecentRecords()
        changes.send(.upserted(changedIDs))
    }

    func setSpeakerName(
        _ name: String,
        for speakerID: String,
        profileID: UUID? = nil,
        isSuggestion: Bool = false,
        inRecordID id: UUID
    ) {
        do {
            try setSpeakerNamePersisted(name, for: speakerID, profileID: profileID,
                                        isSuggestion: isSuggestion, inRecordID: id)
        } catch {
            logger.error("Speaker name could not be saved: \(error.localizedDescription)")
        }
    }

    /// Restores only this edit on failure; unrelated pending History changes
    /// must not be discarded by a context-wide rollback.
    func setSpeakerNamePersisted(
        _ name: String, for speakerID: String, profileID: UUID? = nil,
        isSuggestion: Bool = false, inRecordID id: UUID
    ) throws {
        guard let record = record(withID: id), let transcript = record.speakerTranscript else { return }
        try onSpeakerNamesWillChange?(record)
        let previousData = record.speakerNamesData
        let previousDate = record.speakerNamesUpdatedAt
        var names = record.speakerNames ?? SpeakerNameTable(transcriptRevision: transcript.revision)
        let confirmedBefore = names.confirmedEntries
        names.setName(name, for: speakerID, profileID: profileID, isSuggestion: isSuggestion)
        let date = nameChangeDate(for: record)
        let stamped = names.stamped(against: record.speakerNames, at: date)
        // Suggestions from a voice profile stay on this device; only confirmed names sync.
        let confirmedAfter = stamped.confirmedEntries
        if confirmedAfter.count != confirmedBefore.count
            || !zip(confirmedAfter, confirmedBefore).allSatisfy({ $0.isSameName(as: $1) }) {
            record.speakerNamesUpdatedAt = date
        }
        record.speakerNames = stamped.isEmpty ? nil : stamped
        do {
            try speakerNameWriter(modelContext)
        } catch {
            record.speakerNamesData = previousData
            record.speakerNamesUpdatedAt = previousDate
            throw error
        }
        refreshRecentRecords()
        changes.send(.upserted([id]))
    }

    /// Removes a name a voice profile suggested and keeps that profile from
    /// being suggested for the speaker again. Like the suggestion, this stays
    /// on this device, so nothing new syncs.
    func rejectSpeakerSuggestion(for speakerID: String, inRecordID id: UUID) {
        guard let record = record(withID: id), var names = record.speakerNames,
              names.isSuggestion(for: speakerID) else { return }
        let previousData = record.speakerNamesData
        do {
            try onSpeakerNamesWillChange?(record)
            names.rejectSuggestion(for: speakerID)
            record.speakerNames = names
            try speakerNameWriter(modelContext)
        } catch {
            record.speakerNamesData = previousData
            logger.error("Speaker suggestion could not be rejected: \(error.localizedDescription)")
            return
        }
        refreshRecentRecords()
        changes.send(.upserted([id]))
    }

    /// Speaker detection does not survive a quit; such records can be retried.
    func failInterruptedSpeakerTranscripts() {
        let pending = SpeakerTranscriptState.pending.rawValue
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.speakerTranscriptStateRaw == pending }
        )
        guard let records = try? modelContext.fetch(descriptor), !records.isEmpty else { return }
        for record in records {
            record.speakerTranscriptState = .failed
        }
        save()
        refreshRecentRecords()
    }

    /// Names given to speakers in earlier recordings, most recent first.
    func speakerNameHistory() -> [String] {
        var descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.speakerNamesData != nil },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = 200
        var seen = Set<String>()
        return ((try? modelContext.fetch(descriptor)) ?? [])
            .flatMap { $0.speakerNames?.entries.map(\.displayName) ?? [] }
            .filter { seen.insert(SpeakerTranscriptPresentation.nameKey($0)).inserted }
    }

    func audioFileURL(for record: TranscriptionRecord) -> URL? {
        if isInMemory {
            return sourceAudioURLs[record.id].flatMap {
                FileManager.default.fileExists(atPath: $0.path) ? $0 : nil
            }
        }
        guard let fileName = record.audioFileName else { return nil }
        let url = audioDirectory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func updateRecord(_ record: TranscriptionRecord, finalText: String) {
        record.finalText = finalText
        record.renderedDocument = nil
        record.synchronizedStructuredDocument = nil
        record.wordsCount = WordCount.count(in: finalText)
        record.contentUpdatedAt = changeDate(after: record.contentUpdatedAt, in: record)
        save()
        refreshRecentRecords()
        changes.send(.upserted([record.id]))
        emitPluginSyncEvent(for: record)
    }

    /// Tells memory and storage plugins that mirror History about an edited text.
    private func emitPluginSyncEvent(for record: TranscriptionRecord) {
        let payload = PluginSyncPayload(
            id: record.id,
            rawText: record.rawText,
            finalText: record.finalText,
            language: record.language,
            engineUsed: record.engineUsed,
            modelUsed: record.modelUsed,
            durationSeconds: record.durationSeconds,
            appName: record.appName,
            bundleIdentifier: record.appBundleIdentifier,
            url: record.appURL,
            pipelineSteps: record.pipelineStepList
        )
        guard let data = try? JSONEncoder().encode(payload),
              let message = String(data: data, encoding: .utf8) else {
            logger.error("Failed to encode history plugin sync payload")
            return
        }
        // Keep the public plugin SDK on compatibility line v1 by using its existing
        // action-completed envelope for this private host-to-plugin notification.
        eventEmitter(.actionCompleted(ActionCompletedPayload(
            timestamp: record.timestamp,
            actionId: Self.pluginSyncActionID,
            success: true,
            message: message,
            url: record.appURL,
            appName: record.appName,
            bundleIdentifier: record.appBundleIdentifier
        )))
    }

    func deleteRecord(_ record: TranscriptionRecord) {
        let id = record.id
        recordDeletions(of: [record])
        deleteAudioFile(for: record)
        modelContext.delete(record)
        save()
        refreshRecentRecords()
        changes.send(.removed([id]))
    }

    func deleteRecords(_ records: [TranscriptionRecord]) {
        let ids = records.map(\.id)
        recordDeletions(of: records)
        for record in records {
            deleteAudioFile(for: record)
            modelContext.delete(record)
        }
        save()
        refreshRecentRecords()
        if !ids.isEmpty { changes.send(.removed(Set(ids))) }
    }

    /// Returns false when the records could not be read, so nothing was deleted.
    @discardableResult
    func clearAll() -> Bool {
        clearGeneration += 1
        do {
            let allRecords = try modelContext.fetch(FetchDescriptor<TranscriptionRecord>())
            recordDeletions(of: allRecords)
            for record in allRecords {
                deleteAudioFile(for: record)
                modelContext.delete(record)
            }
            save()
            refreshRecentRecords()
            changes.send(.cleared)
            return true
        } catch {
            logger.error("Failed to clear records: \(error.localizedDescription)")
            return false
        }
    }

    func searchRecords(query: String) -> [TranscriptionRecord] {
        fetchPage(
            query: HistoryQuery(searchText: query),
            offset: 0,
            limit: Int.max
        ).records
    }

    func fetchPage(
        query: HistoryQuery = HistoryQuery(),
        offset: Int,
        limit: Int
    ) -> HistoryPage {
        var descriptor = Self.fetchDescriptor(for: query)
        let requestedOffset = max(offset, 0)
        let requestedLimit = max(limit, 0)

        // Device identity combines persisted fields, and free-text search spans computed
        // values. Enumerate these queries in batches so only the requested page is retained.
        if query.requiresPostFiltering {
            var records: [TranscriptionRecord] = []
            do {
                let totalCount = try Self.enumerateMatches(
                    in: .mainContext(modelContext),
                    descriptor: descriptor,
                    query: query,
                    offset: requestedOffset,
                    limit: requestedLimit
                ) { records.append($0) }
                return HistoryPage(
                    records: records,
                    totalCount: totalCount,
                    offset: requestedOffset
                )
            } catch {
                logger.error("Failed to enumerate filtered history: \(error.localizedDescription)")
                return HistoryPage(records: [], totalCount: 0, offset: requestedOffset)
            }
        }

        let totalCount: Int
        do {
            totalCount = try modelContext.fetchCount(descriptor)
        } catch {
            logger.error("Failed to count history records: \(error.localizedDescription)")
            return HistoryPage(records: [], totalCount: 0, offset: max(offset, 0))
        }

        let boundedOffset = min(requestedOffset, totalCount)
        descriptor.fetchOffset = boundedOffset
        if limit != Int.max {
            descriptor.fetchLimit = requestedLimit
        }

        do {
            return HistoryPage(
                records: try modelContext.fetch(descriptor),
                totalCount: totalCount,
                offset: requestedOffset
            )
        } catch {
            logger.error("Failed to fetch history page: \(error.localizedDescription)")
            return HistoryPage(records: [], totalCount: totalCount, offset: requestedOffset)
        }
    }

    /// Runs the full-history scan of a post-filtered query, such as free-text search, on a
    /// private context off the main actor and then loads only the requested page on the main
    /// context. The scan observes saved history only. Returns `nil` when the caller was cancelled.
    func fetchPageInBackground(
        query: HistoryQuery = HistoryQuery(),
        offset: Int,
        limit: Int
    ) async -> HistoryPage? {
        guard query.requiresPostFiltering else {
            return fetchPage(query: query, offset: offset, limit: limit)
        }
        let requestedOffset = max(offset, 0)
        let requestedLimit = max(limit, 0)
        let container = modelContainer
        let scan = Task.detached(priority: .userInitiated) {
            try Self.matchingRecordIDs(
                in: container,
                query: query,
                offset: requestedOffset,
                limit: requestedLimit
            )
        }
        let result = await withTaskCancellationHandler {
            await scan.result
        } onCancel: {
            scan.cancel()
        }
        guard !Task.isCancelled else { return nil }

        switch result {
        case .success(let match):
            return HistoryPage(
                records: records(withIDs: match.ids),
                totalCount: match.totalCount,
                offset: requestedOffset
            )
        case .failure(let error):
            if error is CancellationError { return nil }
            logger.error("Failed to search history in background: \(error.localizedDescription)")
            return HistoryPage(records: [], totalCount: 0, offset: requestedOffset)
        }
    }

    func recordCountThrowing(query: HistoryQuery = HistoryQuery()) throws -> Int {
        let descriptor = Self.fetchDescriptor(for: query)
        if query.requiresPostFiltering {
            return try Self.enumerateMatches(
                in: .mainContext(modelContext),
                descriptor: descriptor,
                query: query,
                offset: 0,
                limit: 0
            ) { _ in }
        }
        return try modelContext.fetchCount(descriptor)
    }

    func recordCount(query: HistoryQuery = HistoryQuery()) -> Int {
        do {
            return try recordCountThrowing(query: query)
        } catch {
            logger.error("Failed to count history records: \(error.localizedDescription)")
            return 0
        }
    }

    func facets(currentDeviceID: String?) -> HistoryFacets {
        do {
            return try Self.computeFacets(
                in: modelContainer,
                currentDeviceID: currentDeviceID,
                checksCancellation: false
            )
        } catch {
            logger.error("Failed to build history facets: \(error.localizedDescription)")
            return Self.emptyFacets
        }
    }

    /// Builds the sidebar facets on a private context off the main actor.
    /// Returns `nil` when the caller was cancelled or the scan failed.
    func facetsInBackground(currentDeviceID: String?) async -> HistoryFacets? {
        let container = modelContainer
        let scan = Task.detached(priority: .userInitiated) {
            try Self.computeFacets(
                in: container,
                currentDeviceID: currentDeviceID,
                checksCancellation: true
            )
        }
        let result = await withTaskCancellationHandler {
            await scan.result
        } onCancel: {
            scan.cancel()
        }
        guard !Task.isCancelled else { return nil }

        switch result {
        case .success(let facets):
            return facets
        case .failure(let error):
            if !(error is CancellationError) {
                logger.error("Failed to build history facets: \(error.localizedDescription)")
            }
            return nil
        }
    }

    private static let emptyFacets = HistoryFacets(
        totalCount: 0,
        inboxCount: 0,
        audioCount: 0,
        speakerCount: 0,
        failedCount: 0,
        apps: [],
        devices: []
    )

    nonisolated private static func computeFacets(
        in modelContainer: ModelContainer,
        currentDeviceID: String?,
        checksCancellation: Bool
    ) throws -> HistoryFacets {
        struct AppAccumulator {
            var name: String
            var count: Int
        }
        struct DeviceKey: Hashable {
            let deviceID: String
            let platform: String
            let source: RecordingSource
        }

        var totalCount = 0
        var inboxCount = 0
        var audioCount = 0
        var speakerCount = 0
        var failedCount = 0
        var apps: [String: AppAccumulator] = [:]
        var devices: [DeviceKey: Int] = [:]
        var descriptor = FetchDescriptor<TranscriptionRecord>()
        descriptor.propertiesToFetch = [
            \TranscriptionRecord.appName,
            \TranscriptionRecord.appBundleIdentifier,
            \TranscriptionRecord.originDeviceID,
            \TranscriptionRecord.originPlatformRaw,
            \TranscriptionRecord.sourceRaw,
            \TranscriptionRecord.inboxStateRaw,
            \TranscriptionRecord.processingStateRaw,
            \TranscriptionRecord.audioFileName,
            \TranscriptionRecord.remoteAudioRelativePath,
            \TranscriptionRecord.recorderAudioAvailable,
            \TranscriptionRecord.speakerTranscriptStateRaw,
        ]

        try modelContainer.enumerateHistory(descriptor) { record in
            if checksCancellation, totalCount.isMultiple(of: 500) { try Task.checkCancellation() }
            totalCount += 1
            if record.isOpenInInbox { inboxCount += 1 }
            if record.audioFileName != nil || record.hasRemoteAudio || record.recorderAudioAvailable { audioCount += 1 }
            if record.speakerTranscriptStateRaw != nil { speakerCount += 1 }
            if record.processingState == .failed { failedCount += 1 }

            if let bundleID = record.appBundleIdentifier,
               let name = record.appName,
               !bundleID.isEmpty,
               !name.isEmpty {
                var value = apps[bundleID] ?? AppAccumulator(name: name, count: 0)
                value.name = name
                value.count += 1
                apps[bundleID] = value
            }

            let platform = record.originPlatformRaw
            let trimmedID = record.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedPlatform = platform.lowercased()
            let deviceID: String
            if !trimmedID.isEmpty {
                deviceID = trimmedID
            } else if normalizedPlatform.contains("mac"), let currentDeviceID {
                deviceID = currentDeviceID
            } else {
                deviceID = "platform:\(normalizedPlatform.isEmpty ? "unknown" : normalizedPlatform)"
            }
            devices[DeviceKey(deviceID: deviceID, platform: platform, source: record.source), default: 0] += 1
        }

        return HistoryFacets(
            totalCount: totalCount,
            inboxCount: inboxCount,
            audioCount: audioCount,
            speakerCount: speakerCount,
            failedCount: failedCount,
            apps: apps.map {
                HistoryAppFacet(bundleID: $0.key, name: $0.value.name, count: $0.value.count)
            },
            devices: devices.map {
                HistoryDeviceFacet(
                    deviceID: $0.key.deviceID,
                    platform: $0.key.platform,
                    source: $0.key.source,
                    count: $0.value
                )
            }
        )
    }

    func allRecordsThrowing(query: HistoryQuery = HistoryQuery()) throws -> [TranscriptionRecord] {
        let records = try modelContext.fetch(Self.fetchDescriptor(for: query))
        guard query.requiresPostFiltering else { return records }
        let filter = HistoryPostFilter(query: query)
        return records.filter { filter.matches($0) }
    }

    func allRecords(query: HistoryQuery = HistoryQuery()) -> [TranscriptionRecord] {
        do {
            return try allRecordsThrowing(query: query)
        } catch {
            logger.error("Failed to fetch complete history: \(error.localizedDescription)")
            return []
        }
    }

    /// Whether a record was made on this Mac. Records synced from another Mac also have the
    /// Mac source but carry that Mac's device ID; records without a device ID are local.
    func isFromThisMac(_ record: TranscriptionRecord) -> Bool {
        guard let deviceID = historySyncPreferences?.deviceID else {
            return record.originDeviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return HistoryPostFilter.matchesDevice(record, deviceID: deviceID, includeLegacyMac: true)
    }

    func record(withID id: UUID) -> TranscriptionRecord? {
        var descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.id == id }
        )
        descriptor.fetchLimit = 1
        do {
            return try modelContext.fetch(descriptor).first
        } catch {
            logger.error("Failed to fetch history record by ID: \(error.localizedDescription)")
            return nil
        }
    }

    /// The IDs among `ids` that have a record, found with one fetch instead of one per ID.
    /// Nil when the history can't be read.
    func existingRecordIDs(among ids: Set<UUID>) -> Set<UUID>? {
        guard !ids.isEmpty else { return [] }
        let candidates = Array(ids)
        var descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { candidates.contains($0.id) }
        )
        descriptor.propertiesToFetch = [\TranscriptionRecord.id]
        do {
            return Set(try modelContext.fetch(descriptor).map(\.id))
        } catch {
            logger.error("Failed to fetch history record IDs: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func deleteRecord(withID id: UUID) -> Bool {
        guard let record = record(withID: id) else { return false }
        deleteRecord(record)
        return true
    }

    func uniqueDomains(limit: Int = 50) -> [String] {
        do {
            return try Self.computeUniqueDomains(in: modelContainer, limit: limit, checksCancellation: false)
        } catch {
            logger.error("Failed to enumerate history domains: \(error.localizedDescription)")
            return []
        }
    }

    /// Same result as `uniqueDomains(limit:)`, computed on a private context off the main actor.
    /// Cancelling the caller stops the scan; it then returns an empty list.
    func uniqueDomainsInBackground(limit: Int = 50) async -> [String] {
        let container = modelContainer
        let scan = Task.detached(priority: .userInitiated) {
            try Self.computeUniqueDomains(in: container, limit: limit, checksCancellation: true)
        }
        let result = await withTaskCancellationHandler {
            await scan.result
        } onCancel: {
            scan.cancel()
        }
        switch result {
        case .success(let domains):
            return domains
        case .failure(let error):
            if error is CancellationError { return [] }
            logger.error("Failed to enumerate history domains: \(error.localizedDescription)")
            return []
        }
    }

    nonisolated private static func computeUniqueDomains(
        in modelContainer: ModelContainer,
        limit: Int,
        checksCancellation: Bool
    ) throws -> [String] {
        guard limit > 0 else { return [] }
        var counts: [String: Int] = [:]
        var visitedCount = 0
        var descriptor = FetchDescriptor<TranscriptionRecord>()
        descriptor.propertiesToFetch = [\TranscriptionRecord.appURL]
        try modelContainer.enumerateHistory(descriptor) { record in
            if checksCancellation, visitedCount.isMultiple(of: 500) { try Task.checkCancellation() }
            visitedCount += 1
            guard let domain = record.appDomain else { return }
            let cleaned = domain.hasPrefix("www.") ? String(domain.dropFirst(4)) : domain
            guard !cleaned.isEmpty else { return }
            counts[cleaned, default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }.prefix(limit).map(\.key)
    }

    private func isOwnText(source: String, engine: String) -> Bool {
        source == RecordingSource.textInput.rawValue && engine == "Own Text"
    }

    func purgeOldRecords(retentionDays: Int = 90) {
        let cutoff = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()) ?? Date()
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.timestamp < cutoff }
        )
        var old: [TranscriptionRecord] = []
        var ownTextUpdates: [UUID: Date] = [:]
        do {
            for record in try modelContext.fetch(descriptor) {
                if isOwnText(source: record.sourceRaw, engine: record.engineUsed) {
                    let updatedAt = synchronizedTimestamp(record.contentUpdatedAt, fallback: record.timestamp)
                    guard updatedAt < cutoff else { continue }
                    ownTextUpdates[record.id] = updatedAt
                }
                old.append(record)
            }
        } catch {
            logger.error("Failed to fetch records for retention: \(error.localizedDescription)")
            return
        }
        guard !old.isEmpty else { return }
        let ids = old.map(\.id)
        historySyncPreferences?.recordRetentionPrunes(ids, ownTextUpdates: ownTextUpdates)
        for record in old {
            deleteAudioFile(for: record)
            modelContext.delete(record)
        }
        save()
        refreshRecentRecords()
        changes.send(.removed(Set(ids)))
    }

    func completeInbox(_ record: TranscriptionRecord) {
        completeInbox([record])
    }

    /// Completes every open inbox record with a single save and a single `recentRecords`
    /// publish, so sync scheduling and widget updates run once per batch.
    func completeInbox(_ records: [TranscriptionRecord]) {
        updateInbox(records, from: .open) { record, now in
            record.inboxState = .completed
            record.inboxCompletedAt = now
        }
    }

    func reopenInbox(_ record: TranscriptionRecord) {
        reopenInbox([record])
    }

    /// Reopens every completed inbox record with a single save and a single `recentRecords` publish.
    func reopenInbox(_ records: [TranscriptionRecord]) {
        updateInbox(records, from: .completed) { record, _ in
            record.inboxState = .open
            record.inboxCompletedAt = nil
        }
    }

    private func updateInbox(
        _ records: [TranscriptionRecord],
        from state: CaptureInboxState,
        apply: (TranscriptionRecord, Date) -> Void
    ) {
        let eligible = records.filter { $0.inboxState == state }
        guard !eligible.isEmpty else { return }
        let now = Date()
        for record in eligible {
            apply(record, now)
            record.inboxUpdatedAt = changeDate(after: record.inboxUpdatedAt, in: record, now: now)
        }
        save()
        refreshRecentRecords()
    }

    var isSyncEnabled: Bool { historySyncPreferences?.isEnabled == true }

    /// - Parameter recordIDs: Only these records, `nil` for all.
    func userDataSyncHistoryRecords(withIDs recordIDs: Set<UUID>? = nil) -> [UserDataSyncHistoryRecord] {
        guard isSyncEnabled else { return [] }
        return (recordIDs.map { records(withIDs: Array($0)) } ?? allRecords()).compactMap { record in
            guard !record.awaitsSynchronizedText,
                  historySyncPreferences?.isSuppressed(record.id) != true else {
                return nil
            }
            let content = UserDataSyncHistoryContentV1(
                recordID: record.id,
                createdAt: record.timestamp,
                updatedAt: synchronizedTimestamp(record.contentUpdatedAt, fallback: record.timestamp),
                originDeviceID: record.originDeviceID.isEmpty
                    ? (historySyncPreferences?.deviceID ?? "")
                    : record.originDeviceID,
                originPlatform: record.originPlatformRaw,
                source: record.sourceRaw,
                processingState: record.processingStateRaw,
                rawTranscript: record.rawText,
                finalText: record.finalText,
                renderedDocument: record.renderedDocument,
                structuredDocument: record.synchronizedStructuredDocument,
                appDisplayName: record.appName,
                durationSeconds: record.durationSeconds,
                detectedLanguage: record.language,
                engineDisplayName: record.engineUsed,
                modelDisplayName: record.modelUsed,
                processingFailureCategory: record.processingFailureCategory,
                processingFailureMessage: record.processingFailureMessage,
                alignmentResetAt: UserDataSyncDate.valid(record.transcriptionAlignmentResetAt),
                // Also an explicitly empty usage, so a text made without an LLM
                // replaces older usage on other devices.
                llmUsage: HistoryLLMUsage.decode(record.llmUsageData)
            )
            let inbox = UserDataSyncHistoryInboxV1(
                recordID: record.id,
                updatedAt: synchronizedTimestamp(record.inboxUpdatedAt, fallback: record.timestamp),
                state: record.inboxStateRaw,
                kind: record.inboxKindRaw,
                completionPolicy: UserDataSyncHistoryCompletionPolicy(
                    rawValue: record.inboxCompletionPolicyRaw
                ) ?? .explicit,
                completedAt: record.inboxCompletedAt,
                safeAction: record.inboxSafeActionData.flatMap {
                    try? JSONDecoder().decode(
                        UserDataSyncHistorySafeActionV1.self,
                        from: $0
                    )
                }
            )
            let transcript = synchronizedSpeakerTranscript(for: record)
            let synchronizedRecord = UserDataSyncHistoryRecord(
                content: content,
                inbox: inbox,
                audio: synchronizedAudioDescriptor(for: record),
                transcript: transcript,
                speakers: transcript.flatMap { synchronizedSpeakerNames(for: record, transcript: $0) },
                localAudioFileURL: record.historySyncAudioEligible
                    ? audioFileURL(for: record)
                    : receivedAudioFileURL(for: record),
                audioEligible: record.historySyncAudioEligible,
                sendsOwnAudio: historySyncPreferences?.isAudioEnabled == true
            )
            // A record that came back after its deletion here only syncs once it was edited.
            if let deletedAt = historySyncPreferences?.explicitDeletions[record.id.uuidString.lowercased()] {
                guard content.hasText, UserDataSyncHistoryComponent.allCases.contains(where: { component in
                    component.isEdit && synchronizedRecord.updatedAt(of: component)
                        .map { Self.isSyncedDate($0, laterThan: deletedAt) } == true
                }) else { return nil }
            }
            return synchronizedRecord
        }
    }

    /// This Mac's copy of a recording another device sent, in case the sync folder lost it. One
    /// from before audio sync was turned on stays here: it can be from another sync folder.
    private func receivedAudioFileURL(for record: TranscriptionRecord) -> URL? {
        guard record.hasRemoteAudio, let createdAt = record.remoteAudioCreatedAt,
              historySyncPreferences?.shouldReceiveSynchronizedAudio(createdAt: createdAt) == true else { return nil }
        return record.audioFileName.map(audioDirectory.appendingPathComponent)
    }

    /// The speaker transcript as a sync component, once it is finished and
    /// has changed on some device.
    private func synchronizedSpeakerTranscript(for record: TranscriptionRecord) -> UserDataSyncHistoryTranscriptV1? {
        guard record.speakerTranscriptState == .ready,
              record.speakerTranscriptUpdatedAt.timeIntervalSince1970 > 0,
              let transcript = record.speakerTranscript, transcript.isValid else { return nil }
        return UserDataSyncHistoryTranscriptV1(
            recordID: record.id,
            updatedAt: record.speakerTranscriptUpdatedAt,
            transcript: transcript
        )
    }

    /// The confirmed speaker names as a sync component; an empty list
    /// removes the names on other devices.
    private func synchronizedSpeakerNames(
        for record: TranscriptionRecord,
        transcript: UserDataSyncHistoryTranscriptV1
    ) -> UserDataSyncHistorySpeakersV1? {
        guard record.speakerNamesUpdatedAt.timeIntervalSince1970 > 0 else { return nil }
        var names = record.speakerNames
        names?.replaceInvalidDates(with: record.speakerNamesUpdatedAt)
        return UserDataSyncHistorySpeakersV1(
            recordID: record.id,
            updatedAt: record.speakerNamesUpdatedAt,
            transcriptRevision: transcript.revision,
            table: names
        )
    }

    func userDataSyncEmptyHistoryRecordIDs() -> Set<UUID> {
        guard historySyncPreferences?.isEnabled == true else { return [] }
        let descriptor = FetchDescriptor<TranscriptionRecord>(predicate: #Predicate { $0.finalText == "" })
        return Set(((try? modelContext.fetch(descriptor)) ?? []).filter(\.awaitsSynchronizedText).map(\.id))
    }

    func userDataSyncHistoryDeletions() -> [UserDataSyncHistoryDeletion] {
        guard historySyncPreferences?.isEnabled == true else { return [] }
        return historySyncPreferences?.explicitDeletions.compactMap { key, date in
            UUID(uuidString: key).map {
                UserDataSyncHistoryDeletion(recordID: $0, deletedAt: date)
            }
        } ?? []
    }

    func applyUserDataSyncMutations(_ mutations: [UserDataSyncMutation]) throws {
        var deletedIDs: [UUID] = []
        var upsertedIDs = Set<UUID>()
        var ownTextEdits: [UUID: Date] = [:]
        for case .upsertHistoryContent(let content) in mutations
        where isOwnText(source: content.source, engine: content.engineDisplayName) {
            ownTextEdits[content.recordID] = max(content.updatedAt, ownTextEdits[content.recordID] ?? .distantPast)
        }
        historySyncPreferences?.restoreEditedOwnTexts(ownTextEdits)
        for mutation in mutations {
            switch mutation {
            case .upsertHistoryContent(let content):
                // The record can have been deleted while the pass was running.
                guard historySyncPreferences?.ignoresChange(
                    to: content.recordID, at: content.updatedAt
                ) != true else { continue }
                let record = remoteRecord(for: content.recordID, timestamp: content.createdAt)
                if record.awaitsSynchronizedText {
                    // Earlier versions gave an empty record the date of the part that came first,
                    // which can be newer than the text and the parts still missing.
                    record.timestamp = content.createdAt
                    record.contentUpdatedAt = content.updatedAt
                    if record.inboxState == .none { record.inboxUpdatedAt = content.createdAt }
                    if record.remoteAudioRelativePath == nil { record.audioUpdatedAt = content.createdAt }
                }
                // As in the folder, a text always wins against an empty one.
                let hasText = record.textState == .present
                guard content.hasText != hasText ? content.hasText : isSyncedDate(
                    content.updatedAt, acceptedOver: synchronizedTimestamp(
                        record.contentUpdatedAt,
                        fallback: record.timestamp
                    )
                ) else { continue }
                upsertedIDs.insert(content.recordID)
                let previousContent = HistoryTranscriptionVersion.capture(record)
                if let reset = content.alignmentResetAt,
                   Self.isSyncedDate(reset, laterThan: UserDataSyncDate.valid(record.transcriptionAlignmentResetAt)) {
                    // Microphone-channel evidence describes the unchanged audio and survives this reset.
                    record.speakerTranscriptData = nil
                    record.speakerTranscriptStateRaw = nil
                    record.speakerNamesData = nil
                    record.pendingSpeakerNamesData = nil
                    record.timedTextData = nil
                    record.timedTextGranularityRaw = nil
                    record.speakerWordsData = nil
                    record.speakerWordsAreFromSecondPass = nil
                    record.transcriptionAlignmentResetAt = reset
                    record.speakerTranscriptUpdatedAt = raised(record.speakerTranscriptUpdatedAt, to: reset)
                    record.speakerNamesUpdatedAt = raised(record.speakerNamesUpdatedAt, to: reset)
                }
                record.timestamp = content.createdAt
                record.rawText = content.rawTranscript
                record.finalText = content.finalText
                record.renderedDocument = content.renderedDocument
                record.synchronizedStructuredDocument = content.structuredDocument
                record.appName = content.appDisplayName
                record.durationSeconds = content.durationSeconds
                record.language = content.detectedLanguage
                record.engineUsed = content.engineDisplayName
                record.modelUsed = content.modelDisplayName
                record.wordsCount = WordCount.count(in: content.finalText)
                record.originDeviceID = content.originDeviceID
                record.originPlatformRaw = content.originPlatform
                record.sourceRaw = content.source
                record.processingStateRaw = content.processingState
                record.processingFailureCategory = content.processingFailureCategory
                record.processingFailureMessage = content.processingFailureMessage
                // Clients that predate LLM usage send none; keep the usage this Mac knows.
                if let usage = content.llmUsage, HistoryLLMUsage.decode(record.llmUsageData) != usage {
                    record.llmUsageData = usage.encodedData()
                }
                record.contentUpdatedAt = content.updatedAt
                if !previousContent.matchesContent(of: record) {
                    // A remote replacement has no known local version provenance.
                    // An unchanged sync echo can retain the active local source.
                    record.activeTranscriptionVersionID = nil
                    // The dictation's times only stay where a saved original keeps its text.
                    if !record.hasText(of: previousContent),
                       (try? record.savedTranscriptionVersions())?.contains(where: { $0.id == record.id }) != true {
                        record.dictationStopToTranscriptSeconds = nil
                        record.dictationWorkflowSeconds = nil
                    }
                }
            case .upsertHistoryInbox(let inbox):
                guard historySyncPreferences?.isSuppressed(inbox.recordID) != true,
                      let record = record(withID: inbox.recordID) else { continue }
                guard isSyncedDate(inbox.updatedAt, acceptedOver: synchronizedTimestamp(
                    record.inboxUpdatedAt,
                    fallback: record.timestamp
                )) else { continue }
                record.inboxStateRaw = inbox.state
                record.inboxKindRaw = inbox.kind
                record.inboxCompletionPolicyRaw = inbox.completionPolicy.rawValue
                record.inboxCompletedAt = inbox.completedAt
                record.inboxSafeActionData = inbox.safeAction.flatMap {
                    try? JSONEncoder().encode($0)
                }
                record.inboxUpdatedAt = inbox.updatedAt
            case .upsertHistoryAudio(let audio):
                guard historySyncPreferences?.isSuppressed(audio.recordID) != true,
                      audio.isValid, let record = record(withID: audio.recordID) else { continue }
                guard isSyncedDate(audio.updatedAt, acceptedOver: synchronizedTimestamp(
                    record.audioUpdatedAt,
                    fallback: record.timestamp
                )) else { continue }
                record.remoteAudioRelativePath = audio.relativeAssetPath
                record.remoteAudioMediaType = audio.mediaType
                record.remoteAudioByteCount = audio.byteCount
                record.remoteAudioSHA256 = audio.sha256
                record.remoteAudioCreatedAt = audio.createdAt
                record.remoteAudioDurationSeconds = audio.durationSeconds
                record.audioUpdatedAt = audio.updatedAt
                record.historySyncAudioEligible = false
            case .upsertHistoryTranscript(let transcript):
                guard historySyncPreferences?.isSuppressed(transcript.recordID) != true,
                      transcript.isValid, let record = record(withID: transcript.recordID) else { continue }
                guard isSyncedDate(transcript.updatedAt, acceptedOver: record.speakerTranscriptUpdatedAt) else {
                    continue
                }
                upsertedIDs.insert(transcript.recordID)
                let replacedRevision = record.speakerTranscript?.revision
                record.speakerTranscript = transcript.speakerTranscript
                record.speakerTranscriptState = .ready
                record.speakerTranscriptUpdatedAt = transcript.updatedAt
                if replacedRevision != transcript.revision {
                    applyWaitingSpeakerNames(to: record, revision: transcript.revision)
                }
            case .upsertHistorySpeakers(let speakers):
                guard historySyncPreferences?.isSuppressed(speakers.recordID) != true,
                      speakers.isValid, let record = record(withID: speakers.recordID) else { continue }
                applySynchronizedSpeakerNames(speakers, to: record)
                upsertedIDs.insert(speakers.recordID)
            case .raiseHistoryDates(let recordID, let components, let date):
                guard let record = record(withID: recordID) else { continue }
                // Only the outer dates: speaker names keep theirs, and a transcript that a newer
                // text has just discarded stays discarded.
                if components.contains(.content) { record.contentUpdatedAt = raised(record.contentUpdatedAt, to: date) }
                if components.contains(.inbox) { record.inboxUpdatedAt = raised(record.inboxUpdatedAt, to: date) }
                if components.contains(.audio) { record.audioUpdatedAt = raised(record.audioUpdatedAt, to: date) }
                guard record.speakerTranscriptData != nil else { continue }
                if components.contains(.transcript) {
                    record.speakerTranscriptUpdatedAt = raised(record.speakerTranscriptUpdatedAt, to: date)
                }
                if components.contains(.speakers) {
                    record.speakerNamesUpdatedAt = raised(record.speakerNamesUpdatedAt, to: date)
                }
            case .deleteHistory(let recordID):
                if let record = record(withID: recordID) {
                    deleteAudioFile(for: record)
                    modelContext.delete(record)
                    deletedIDs.append(recordID)
                }
            case .upsertDictionary,
                 .restoreLegacyDictionaryRegex,
                 .deleteDictionary,
                 .upsertSnippet,
                 .restoreSnippetTags,
                 .deleteSnippet:
                continue
            }
        }
        try modelContext.save()
        refreshRecentRecords()
        // A record changed and deleted in one batch is only reported as removed.
        upsertedIDs.subtract(deletedIDs)
        if !upsertedIDs.isEmpty { changes.send(.upserted(upsertedIDs)) }
        if !deletedIDs.isEmpty { changes.send(.removed(Set(deletedIDs))) }
    }

    /// Names another device gave. Names for another transcript than the
    /// current one, an outdated one or one still on its way, wait apart and
    /// leave the current names alone.
    private func applySynchronizedSpeakerNames(
        _ speakers: UserDataSyncHistorySpeakersV1,
        to record: TranscriptionRecord
    ) {
        // Read the stored table directly: the names may arrive before their transcript.
        let local = record.speakerNamesData.flatMap {
            try? JSONDecoder().decode(SpeakerNameTable.self, from: $0)
        }
        if let local, local.transcriptRevision == speakers.transcriptRevision {
            // Same transcript: merge name by name, so concurrent names for
            // different speakers on two devices both survive.
            mergeSpeakerNames(speakers.entries, cleared: speakers.cleared, at: speakers.updatedAt, into: local, of: record)
            return
        }
        let remote = speakers.nameTable(keepingSuggestionsFrom: nil)
        let current = record.speakerTranscript?.revision
        if let current, current != speakers.transcriptRevision {
            record.pendingSpeakerNames = PendingSpeakerNames.adding(
                remote, at: speakers.updatedAt, to: record.pendingSpeakerNames
            )
            return
        }
        if let local {
            // The stored names belong to another revision. Names for the
            // current transcript replace them, however recent they are;
            // before any transcript is there the newer names come first.
            guard current != nil || isSyncedDate(speakers.updatedAt, acceptedOver: record.speakerNamesUpdatedAt) else {
                record.pendingSpeakerNames = PendingSpeakerNames.adding(
                    remote, at: speakers.updatedAt, to: record.pendingSpeakerNames
                )
                return
            }
            record.pendingSpeakerNames = PendingSpeakerNames.adding(
                local, at: record.speakerNamesUpdatedAt, to: record.pendingSpeakerNames
            )
        } else {
            guard isSyncedDate(speakers.updatedAt, acceptedOver: record.speakerNamesUpdatedAt) else { return }
        }
        record.speakerNamesData = try? JSONEncoder().encode(remote)
        record.speakerNamesUpdatedAt = speakers.updatedAt
    }

    /// Names that waited for a transcript become its names when it arrives;
    /// the names they replace wait in turn, should their transcript come back.
    private func applyWaitingSpeakerNames(to record: TranscriptionRecord, revision: UUID) {
        var waiting = record.pendingSpeakerNames
        guard let index = waiting.firstIndex(where: { $0.table.transcriptRevision == revision }) else { return }
        let names = waiting.remove(at: index)
        let local = record.speakerNamesData.flatMap {
            try? JSONDecoder().decode(SpeakerNameTable.self, from: $0)
        }
        if let local, local.transcriptRevision == revision {
            mergeSpeakerNames(
                names.table.confirmedEntries,
                cleared: names.table.cleared,
                at: names.updatedAt,
                into: local,
                of: record
            )
        } else {
            if let local {
                waiting = PendingSpeakerNames.adding(local, at: record.speakerNamesUpdatedAt, to: waiting)
            }
            record.speakerNamesData = try? JSONEncoder().encode(names.table)
            record.speakerNamesUpdatedAt = names.updatedAt
        }
        record.pendingSpeakerNames = waiting
    }

    /// Merges another device's names into the stored ones for the same
    /// transcript. Holding a name the other device lacks dates the merged
    /// table newer than its names, so it is published and that device converges.
    private func mergeSpeakerNames(
        _ names: [SpeakerNameTable.Entry],
        cleared: [SpeakerNameTable.ClearedName],
        at date: Date,
        into local: SpeakerNameTable,
        of record: TranscriptionRecord
    ) {
        var merged = local
        merged.replaceInvalidDates(with: nil)
        let localDate = UserDataSyncDate.valid(record.speakerNamesUpdatedAt) ?? .distantPast
        let publishes = merged.merge(
            names: names,
            cleared: cleared,
            remoteDate: date,
            localDate: localDate
        )
        record.speakerNamesData = try? JSONEncoder().encode(merged)
        let newest = max(localDate, date)
        record.speakerNamesUpdatedAt = publishes ? max(newest, Date(), date.addingTimeInterval(0.001)) : newest
    }

    func installSynchronizedAudio(recordID: UUID, sourceURL: URL) throws {
        guard let record = record(withID: recordID) else { return }
        let fileName = "\(recordID.uuidString.lowercased()).wav"
        let destination = audioDirectory.appendingPathComponent(fileName)
        let temporary = audioDirectory.appendingPathComponent(".\(UUID().uuidString).partial")
        try FileManager.default.copyItem(at: sourceURL, to: temporary)
        defer {
            if FileManager.default.fileExists(atPath: temporary.path) {
                try? FileManager.default.removeItem(at: temporary)
            }
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        record.audioFileName = fileName
        try modelContext.save()
        refreshRecentRecords()
    }

    /// Records that received a synchronized audio descriptor, newest first. Sync uses this
    /// instead of loading the full history to find audio that still has to be installed.
    func recordsWithSynchronizedAudio() throws -> [TranscriptionRecord] {
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.remoteAudioRelativePath != nil },
            sortBy: [
                SortDescriptor(\.timestamp, order: .reverse),
                SortDescriptor(\.id, order: .forward),
            ]
        )
        do {
            return try modelContext.fetch(descriptor)
        } catch {
            logger.error("Failed to fetch synchronized audio records: \(error.localizedDescription)")
            throw error
        }
    }

    func synchronizedAudioDescriptor(
        for record: TranscriptionRecord
    ) -> UserDataSyncHistoryAudioV1? {
        guard let relativeAssetPath = record.remoteAudioRelativePath,
              let mediaType = record.remoteAudioMediaType,
              let sha256 = record.remoteAudioSHA256,
              let createdAt = record.remoteAudioCreatedAt else {
            return nil
        }
        let descriptor = UserDataSyncHistoryAudioV1(
            recordID: record.id,
            updatedAt: synchronizedTimestamp(record.audioUpdatedAt, fallback: record.timestamp),
            relativeAssetPath: relativeAssetPath,
            mediaType: mediaType,
            byteCount: record.remoteAudioByteCount,
            sha256: sha256,
            createdAt: createdAt,
            durationSeconds: record.remoteAudioDurationSeconds
        )
        return descriptor.isValid ? descriptor : nil
    }

    /// Only the text adds a record; its other parts change one that is already there.
    private func remoteRecord(for id: UUID, timestamp: Date) -> TranscriptionRecord {
        if let existing = record(withID: id) { return existing }
        let record = TranscriptionRecord(
            id: id,
            timestamp: timestamp,
            rawText: "",
            finalText: "",
            durationSeconds: 0,
            engineUsed: TranscriptionRecord.awaitedTextEngine
        )
        record.source = .other
        record.processingState = .importing
        record.historySyncAudioEligible = false
        modelContext.insert(record)
        return record
    }

    /// Sync files keep dates to the millisecond and round them, so this
    /// Mac's own change reads back up to half a millisecond later than it
    /// happened. Taken for another device's newer choice of version, it threw
    /// away the word timing and speakers of the version just chosen. At the
    /// files' precision both are the same moment.
    nonisolated static func isSyncedDate(_ synced: Date, laterThan local: Date?) -> Bool {
        guard let local else { return true }
        return UserDataSyncDate.order(synced, local) == .orderedDescending
    }

    /// Whether a part from another device replaces the one dated `local` here. With the same date
    /// in the files, the pass has already decided for that device.
    private func isSyncedDate(_ synced: Date, acceptedOver local: Date) -> Bool {
        UserDataSyncDate.order(synced, local) != .orderedAscending || UserDataSyncDate.isTooFarAhead(local)
    }

    private func raised(_ local: Date, to date: Date) -> Date {
        UserDataSyncDate.isTooFarAhead(local) ? date : max(local, date)
    }

    /// The date for a change made here to the part of `record` that was last dated `previous`.
    private func changeDate(after previous: Date, in record: TranscriptionRecord, now: Date = Date()) -> Date {
        UserDataSyncDate.ofChange(after: synchronizedTimestamp(previous, fallback: record.timestamp), now: now)
    }

    /// The date for changed speaker names. Every name and every removal also has a date of its own.
    private func nameChangeDate(for record: TranscriptionRecord, now: Date = Date()) -> Date {
        let names = record.speakerNames
        let dates = (names?.entries.compactMap(\.updatedAt) ?? []) + (names?.cleared.map(\.updatedAt) ?? [])
        return (dates + [record.speakerNamesUpdatedAt]).map { changeDate(after: $0, in: record, now: now) }.max() ?? now
    }

    /// Notes for other devices that these records were deleted, with a date after all their parts.
    private func recordDeletions(of records: [TranscriptionRecord]) {
        guard let historySyncPreferences else { return }
        let now = Date()
        historySyncPreferences.recordExplicitDeletions(Dictionary(records.map { record in
            let dates = [
                record.contentUpdatedAt, record.inboxUpdatedAt, record.audioUpdatedAt, record.speakerTranscriptUpdatedAt,
            ].map { changeDate(after: $0, in: record, now: now) }
            return (record.id, dates.reduce(nameChangeDate(for: record, now: now), max))
        }, uniquingKeysWith: max))
    }

    private func synchronizedTimestamp(_ value: Date, fallback: Date) -> Date {
        value.timeIntervalSince1970 > 0 ? value : fallback
    }

    private func refreshRecentRecords() {
        var descriptor = FetchDescriptor<TranscriptionRecord>(
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        descriptor.fetchLimit = Self.recentRecordsLimit
        do {
            let refreshedTotalRecords = try recordCountThrowing()
            let refreshedRecentRecords = try modelContext.fetch(descriptor)
            totalRecords = refreshedTotalRecords
            recentRecords = refreshedRecentRecords
        } catch {
            logger.error("Failed to refresh recent history: \(error.localizedDescription)")
        }
    }

    private func migrateWordsCountIfNeeded() {
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.wordsCount == 0 && !$0.finalText.isEmpty }
        )
        let candidates: [TranscriptionRecord]
        do {
            candidates = try modelContext.fetch(descriptor)
        } catch {
            logger.error("Failed to fetch history word-count migration candidates: \(error.localizedDescription)")
            return
        }
        var needsSave = false
        for record in candidates {
            let wordsCount = WordCount.count(in: record.finalText)
            // A text without words, such as "...", matches again on every launch. Setting
            // the same count would still mark the record changed and write it back.
            guard wordsCount != record.wordsCount else { continue }
            record.wordsCount = wordsCount
            needsSave = true
        }
        if needsSave {
            save()
        }
    }

    nonisolated private static func fetchDescriptor(for query: HistoryQuery) -> FetchDescriptor<TranscriptionRecord> {
        let openInboxState = CaptureInboxState.open.rawValue
        let failedProcessingState = RecordingProcessingState.failed.rawValue

        // Keep the common mailbox-only path inside SQLite. The remaining optional filters
        // are applied during bounded enumeration to avoid one prohibitively large predicate.
        let predicate: Predicate<TranscriptionRecord>?
        switch query.collection {
        case .all:
            predicate = nil
        case .inbox:
            predicate = #Predicate { $0.inboxStateRaw == openInboxState }
        case .withAudio:
            predicate = #Predicate {
                $0.audioFileName != nil || $0.remoteAudioRelativePath != nil || $0.recorderAudioAvailable
            }
        case .withSpeakers:
            predicate = #Predicate { $0.speakerTranscriptStateRaw != nil }
        case .failed:
            predicate = #Predicate { $0.processingStateRaw == failedProcessingState }
        }

        let sortBy: [SortDescriptor<TranscriptionRecord>]
        switch query.sortOrder {
        case .newest:
            sortBy = [
                SortDescriptor(\.timestamp, order: .reverse),
                SortDescriptor(\.id, order: .forward),
            ]
        case .oldest:
            sortBy = [
                SortDescriptor(\.timestamp, order: .forward),
                SortDescriptor(\.id, order: .forward),
            ]
        case .duration:
            sortBy = [
                SortDescriptor(\.durationSeconds, order: .reverse),
                SortDescriptor(\.timestamp, order: .reverse),
                SortDescriptor(\.id, order: .forward),
            ]
        case .appName:
            sortBy = [
                SortDescriptor(\.appName, order: .forward),
                SortDescriptor(\.timestamp, order: .reverse),
                SortDescriptor(\.id, order: .forward),
            ]
        }
        return FetchDescriptor(predicate: predicate, sortBy: sortBy)
    }

    private enum RecordSource {
        /// The main context, for callers that keep the records they collect.
        case mainContext(ModelContext)
        case privateContexts(ModelContainer)

        nonisolated func enumerate(
            _ descriptor: FetchDescriptor<TranscriptionRecord>,
            _ visit: (TranscriptionRecord) throws -> Void
        ) throws {
            switch self {
            case .mainContext(let context): try context.enumerate(descriptor, batchSize: 500, block: visit)
            case .privateContexts(let container): try container.enumerateHistory(descriptor, visit)
            }
        }
    }

    /// Enumerates a post-filtered query in batches, passing only the records inside the
    /// requested page to `collect`, and returns the total number of matches. Only background
    /// scans pass `checksCancellation`, so synchronous callers never observe a partial result.
    nonisolated private static func enumerateMatches(
        in source: RecordSource,
        descriptor: FetchDescriptor<TranscriptionRecord>,
        query: HistoryQuery,
        offset: Int,
        limit: Int,
        checksCancellation: Bool = false,
        collect: (TranscriptionRecord) -> Void
    ) throws -> Int {
        let filter = HistoryPostFilter(query: query)
        var totalCount = 0
        var collectedCount = 0
        var visitedCount = 0
        try source.enumerate(descriptor) { record in
            if checksCancellation, visitedCount.isMultiple(of: 500) { try Task.checkCancellation() }
            visitedCount += 1
            guard filter.matches(record) else { return }
            if totalCount >= offset, collectedCount < limit {
                collect(record)
                collectedCount += 1
            }
            totalCount += 1
        }
        return totalCount
    }

    nonisolated private static func matchingRecordIDs(
        in modelContainer: ModelContainer,
        query: HistoryQuery,
        offset: Int,
        limit: Int
    ) throws -> (ids: [UUID], totalCount: Int) {
        var descriptor = fetchDescriptor(for: query)
        descriptor.propertiesToFetch = [
            \TranscriptionRecord.id,
            \TranscriptionRecord.timestamp,
            \TranscriptionRecord.rawText,
            \TranscriptionRecord.finalText,
            \TranscriptionRecord.renderedDocument,
            \TranscriptionRecord.appName,
            \TranscriptionRecord.appBundleIdentifier,
            \TranscriptionRecord.appURL,
            \TranscriptionRecord.sourceRaw,
            \TranscriptionRecord.originDeviceID,
            \TranscriptionRecord.originPlatformRaw,
            \TranscriptionRecord.speakerNamesData,
        ]
        var ids: [UUID] = []
        let totalCount = try enumerateMatches(
            in: .privateContexts(modelContainer),
            descriptor: descriptor,
            query: query,
            offset: offset,
            limit: limit,
            checksCancellation: true
        ) { ids.append($0.id) }
        return (ids, totalCount)
    }

    /// The records for `ids` in their order, found with one fetch instead of one per ID:
    /// `id` has no index, so every `record(withID:)` scans the history. IDs without a
    /// record, such as records deleted since a background scan, are skipped.
    func records(withIDs ids: [UUID]) -> [TranscriptionRecord] {
        guard ids.count > 1 else {
            // One ID, as after a dictation: this fetch stops at the first match.
            return ids.first.flatMap { record(withID: $0) }.map { [$0] } ?? []
        }
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { ids.contains($0.id) }
        )
        do {
            let fetched = try modelContext.fetch(descriptor)
            let recordsByID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return ids.compactMap { recordsByID[$0] }
        } catch {
            logger.error("Failed to load history search results: \(error.localizedDescription)")
            return []
        }
    }

    private func deleteAudioFile(for record: TranscriptionRecord) {
        // The recording an unsaved result was made from belongs to the user and stays.
        sourceAudioURLs[record.id] = nil
        guard let fileName = record.audioFileName else { return }
        let fileURL = audioDirectory.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Remove null bytes and other control characters that can crash CoreData/SQLite.
    private static func sanitize(_ string: String) -> String {
        string.unicodeScalars.filter { $0 != "\0" }.map(String.init).joined()
    }

    private func save() {
        do {
            try modelContext.save()
        } catch {
            logger.error("Save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Local transcription comparisons

    func appendTranscriptionVersion(
        _ version: HistoryTranscriptionVersion, to record: TranscriptionRecord,
        expected: HistoryTranscriptionVersion
    ) throws {
        guard self.record(withID: record.id) === record, !record.isDeleted,
              HistoryTranscriptionVersion.capture(record) == expected else {
            throw HistoryRetranscriptionError.changed
        }
        var version = version
        version.rawText = Self.sanitize(version.rawText)
        version.finalText = Self.sanitize(version.finalText)
        guard !version.rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !version.finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw HistoryRetranscriptionError.emptyResult
        }
        var versions = try record.savedTranscriptionVersions()
        guard !versions.contains(where: { $0.id == version.id }), version.id != record.id else {
            throw HistoryRetranscriptionError.invalidVersion
        }
        if versions.isEmpty { versions.append(expected) }
        versions.append(version)
        let oldData = record.transcriptionVersionsData
        record.transcriptionVersionsData = try JSONEncoder().encode(versions)
        do { try versionWriter(modelContext) }
        catch {
            record.transcriptionVersionsData = oldData
            throw error
        }
        // No content timestamp, statistics, correction learning or action-plugin event.
        refreshRecentRecords()
    }

    func promoteTranscriptionVersion(_ id: UUID, in record: TranscriptionRecord) throws {
        guard self.record(withID: record.id) === record, !record.isDeleted else {
            throw HistoryRetranscriptionError.changed
        }
        guard isSpeakerDetectionActive?(record.id) != true else {
            throw HistoryRetranscriptionError.busy
        }
        var versions = try record.savedTranscriptionVersions()
        guard let version = versions.first(where: { $0.id == id }) else {
            throw HistoryRetranscriptionError.invalidVersion
        }
        let original = HistoryTranscriptionVersion.capture(record)
        let oldData = record.transcriptionVersionsData
        let oldID = record.activeTranscriptionVersionID
        let oldDates = (record.contentUpdatedAt, record.speakerTranscriptUpdatedAt, record.speakerNamesUpdatedAt)
        let oldWordsCount = record.wordsCount
        let oldAlignmentReset = record.transcriptionAlignmentResetAt
        // Preserve manual edits or a newer synchronized result before replacing the active text.
        if !versions.contains(where: { $0.matchesContent(of: record) }) {
            let source = versions.first { $0.id == oldID }
            var edited = HistoryTranscriptionVersion.capture(record, provenance: source)
            edited.id = UUID()
            edited.createdAt = record.contentUpdatedAt
            // The source run's times did not produce the edited text.
            edited.engineSeconds = nil
            edited.workflowSeconds = nil
            versions.append(edited)
        }
        try onSpeakerNamesWillChange?(record)
        record.transcriptionVersionsData = try JSONEncoder().encode(versions)
        // One date for all, or another device could keep a part of the version replaced here.
        let now = Date()
        let date = max(
            nameChangeDate(for: record, now: now),
            changeDate(after: record.contentUpdatedAt, in: record, now: now),
            changeDate(after: record.speakerTranscriptUpdatedAt, in: record, now: now),
            changeDate(after: record.transcriptionAlignmentResetAt ?? .distantPast, in: record, now: now)
        )
        version.apply(to: record)
        record.activeTranscriptionVersionID = id
        record.wordsCount = WordCount.count(in: version.finalText)
        record.contentUpdatedAt = date
        record.speakerTranscriptUpdatedAt = date
        record.speakerNamesUpdatedAt = date
        record.transcriptionAlignmentResetAt = date
        do { try versionWriter(modelContext) }
        catch {
            original.apply(to: record)
            record.transcriptionVersionsData = oldData
            record.activeTranscriptionVersionID = oldID
            record.wordsCount = oldWordsCount
            record.transcriptionAlignmentResetAt = oldAlignmentReset
            (record.contentUpdatedAt, record.speakerTranscriptUpdatedAt, record.speakerNamesUpdatedAt) = oldDates
            throw error
        }
        refreshRecentRecords()
        onTranscriptionVersionPromoted?(record)
        changes.send(.upserted([record.id]))
    }

    func discardTranscriptionVersion(_ id: UUID, in record: TranscriptionRecord) throws {
        guard self.record(withID: record.id) === record, !record.isDeleted else {
            throw HistoryRetranscriptionError.changed
        }
        var versions = try record.savedTranscriptionVersions()
        guard let version = versions.first(where: { $0.id == id }), version.canDiscard(in: record) else {
            throw HistoryRetranscriptionError.invalidVersion
        }
        versions.removeAll { $0.id == id }
        let oldData = record.transcriptionVersionsData
        let oldID = record.activeTranscriptionVersionID
        record.transcriptionVersionsData = try JSONEncoder().encode(versions)
        if oldID == id { record.activeTranscriptionVersionID = nil }
        do { try versionWriter(modelContext) }
        catch {
            record.transcriptionVersionsData = oldData
            record.activeTranscriptionVersionID = oldID
            throw error
        }
        refreshRecentRecords()
    }

    // MARK: - Demo Data (DEBUG only)

    #if DEBUG
    func seedDemoData() {
        // Clear existing data first
        clearAll()

        let calendar = Calendar.current
        let now = Date()

        struct DemoEntry {
            let dayOffset: Int     // days ago
            let hourOffset: Int    // hour of day
            let rawText: String
            let finalText: String
            let appName: String
            let bundleId: String
            let appURL: String?
            let duration: Double
            let language: String
            let engine: String
        }

        let entries: [DemoEntry] = [
            // Today
            DemoEntry(dayOffset: 0, hourOffset: 10, rawText: "Quick note about the meeting tomorrow. Need to prepare slides for the product review.", finalText: "Quick note about the meeting tomorrow. Need to prepare slides for the product review.", appName: "Notes", bundleId: "com.apple.Notes", appURL: nil, duration: 6.2, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 0, hourOffset: 11, rawText: "Fix the authentication bug in the login controller. The session token expires too early and users get logged out.", finalText: "Fix the authentication bug in the login controller. The session token expires too early and users get logged out.", appName: "Visual Studio Code", bundleId: "com.microsoft.VSCode", appURL: nil, duration: 8.5, language: "en", engine: "parakeet"),
            DemoEntry(dayOffset: 0, hourOffset: 14, rawText: "Hey team the new release is ready for testing. Please check the staging environment and report any issues.", finalText: "Hey team, the new release is ready for testing. Please check the staging environment and report any issues.", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", appURL: nil, duration: 7.8, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 0, hourOffset: 15, rawText: "The API response time improved from 250 milliseconds to 80 milliseconds after adding the Redis cache layer.", finalText: "The API response time improved from 250 milliseconds to 80 milliseconds after adding the Redis cache layer.", appName: "Notes", bundleId: "com.apple.Notes", appURL: nil, duration: 8.1, language: "en", engine: "whisper"),

            // Yesterday
            DemoEntry(dayOffset: 1, hourOffset: 9, rawText: "Dear Sarah thanks for the feedback on the proposal. I've updated the budget section as discussed.", finalText: "Dear Sarah, thanks for the feedback on the proposal. I've updated the budget section as discussed.", appName: "Mail", bundleId: "com.apple.mail", appURL: nil, duration: 7.4, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 1, hourOffset: 10, rawText: "Add error handling for the API timeout scenario. Retry up to three times with exponential backoff.", finalText: "Add error handling for the API timeout scenario. Retry up to three times with exponential backoff.", appName: "Visual Studio Code", bundleId: "com.microsoft.VSCode", appURL: nil, duration: 7.9, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 1, hourOffset: 13, rawText: "Heute Nachmittag Termin mit dem Kunden. Bitte Präsentation vorbereiten und die aktuellen Zahlen einbauen.", finalText: "Heute Nachmittag Termin mit dem Kunden. Bitte Präsentation vorbereiten und die aktuellen Zahlen einbauen.", appName: "Notes", bundleId: "com.apple.Notes", appURL: nil, duration: 7.2, language: "de", engine: "whisper"),
            DemoEntry(dayOffset: 1, hourOffset: 15, rawText: "Review the pull request from Alex. Focus on the database migration and the new API endpoints.", finalText: "Review the pull request from Alex. Focus on the database migration and the new API endpoints.", appName: "Safari", bundleId: "com.apple.Safari", appURL: "https://github.com/pulls", duration: 7.0, language: "en", engine: "parakeet"),
            DemoEntry(dayOffset: 1, hourOffset: 16, rawText: "Schedule the deployment for Friday at six PM. Make sure all tests pass before merging to main.", finalText: "Schedule the deployment for Friday at 6 PM. Make sure all tests pass before merging to main.", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", appURL: nil, duration: 7.5, language: "en", engine: "whisper"),

            // 2 days ago
            DemoEntry(dayOffset: 2, hourOffset: 9, rawText: "The quarterly report shows a fifteen percent increase in user engagement. Mobile sessions are up by twenty percent.", finalText: "The quarterly report shows a 15% increase in user engagement. Mobile sessions are up by 20%.", appName: "Pages", bundleId: "com.apple.iWork.Pages", appURL: nil, duration: 9.2, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 2, hourOffset: 11, rawText: "Update the README with the new installation instructions and system requirements for Apple Silicon.", finalText: "Update the README with the new installation instructions and system requirements for Apple Silicon.", appName: "Visual Studio Code", bundleId: "com.microsoft.VSCode", appURL: nil, duration: 7.6, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 2, hourOffset: 14, rawText: "Implement the dark mode toggle. Use the system preference as default and allow manual override in settings.", finalText: "Implement the dark mode toggle. Use the system preference as default and allow manual override in settings.", appName: "Xcode", bundleId: "com.apple.dt.Xcode", appURL: nil, duration: 8.3, language: "en", engine: "parakeet"),
            DemoEntry(dayOffset: 2, hourOffset: 16, rawText: "Hey everyone standup notes. Backend team completed the migration. Frontend is working on the redesign.", finalText: "Hey everyone, standup notes. Backend team completed the migration. Frontend is working on the redesign.", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", appURL: nil, duration: 8.0, language: "en", engine: "whisper"),

            // 3 days ago
            DemoEntry(dayOffset: 3, hourOffset: 10, rawText: "The performance tests show a thirty percent improvement after switching to the new caching strategy.", finalText: "The performance tests show a 30% improvement after switching to the new caching strategy.", appName: "Notes", bundleId: "com.apple.Notes", appURL: nil, duration: 7.1, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 3, hourOffset: 11, rawText: "Write unit tests for the payment processing module. Cover edge cases like currency conversion and rounding.", finalText: "Write unit tests for the payment processing module. Cover edge cases like currency conversion and rounding.", appName: "Visual Studio Code", bundleId: "com.microsoft.VSCode", appURL: nil, duration: 8.4, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 3, hourOffset: 14, rawText: "Lieber Herr Müller anbei finden Sie die aktualisierten Vertragsbedingungen. Bitte prüfen Sie die Änderungen.", finalText: "Lieber Herr Müller, anbei finden Sie die aktualisierten Vertragsbedingungen. Bitte prüfen Sie die Änderungen.", appName: "Mail", bundleId: "com.apple.mail", appURL: nil, duration: 8.8, language: "de", engine: "whisper"),
            DemoEntry(dayOffset: 3, hourOffset: 15, rawText: "Check the latest design mockups on Figma. The new dashboard layout needs feedback by end of day.", finalText: "Check the latest design mockups on Figma. The new dashboard layout needs feedback by end of day.", appName: "Arc", bundleId: "company.thebrowser.Browser", appURL: "https://figma.com/design", duration: 7.3, language: "en", engine: "parakeet"),

            // 4 days ago
            DemoEntry(dayOffset: 4, hourOffset: 9, rawText: "Meeting notes. Decided to postpone the launch by one week. Need more QA time for the payment flow.", finalText: "Meeting notes. Decided to postpone the launch by one week. Need more QA time for the payment flow.", appName: "Notes", bundleId: "com.apple.Notes", appURL: nil, duration: 7.8, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 4, hourOffset: 11, rawText: "Refactor the networking layer to use async await instead of completion handlers. Start with the user service.", finalText: "Refactor the networking layer to use async/await instead of completion handlers. Start with the user service.", appName: "Xcode", bundleId: "com.apple.dt.Xcode", appURL: nil, duration: 8.6, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 4, hourOffset: 13, rawText: "The new onboarding flow increased conversion by eight percent compared to the previous version.", finalText: "The new onboarding flow increased conversion by 8% compared to the previous version.", appName: "Safari", bundleId: "com.apple.Safari", appURL: "https://analytics.google.com", duration: 6.9, language: "en", engine: "parakeet"),
            DemoEntry(dayOffset: 4, hourOffset: 16, rawText: "Bitte den Entwurf für das Logo bis morgen fertigstellen. Die Farben sollten zum Branding passen.", finalText: "Bitte den Entwurf für das Logo bis morgen fertigstellen. Die Farben sollten zum Branding passen.", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", appURL: nil, duration: 7.1, language: "de", engine: "whisper"),

            // 5 days ago
            DemoEntry(dayOffset: 5, hourOffset: 9, rawText: "Good morning team. Today's priorities are bug fixes for the release candidate and documentation updates.", finalText: "Good morning team. Today's priorities are bug fixes for the release candidate and documentation updates.", appName: "Slack", bundleId: "com.tinyspeck.slackmacgap", appURL: nil, duration: 7.5, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 5, hourOffset: 11, rawText: "Add input validation for the registration form. Email format phone number and password strength.", finalText: "Add input validation for the registration form. Email format, phone number, and password strength.", appName: "Visual Studio Code", bundleId: "com.microsoft.VSCode", appURL: nil, duration: 7.2, language: "en", engine: "parakeet"),
            DemoEntry(dayOffset: 5, hourOffset: 14, rawText: "The user research report is ready. Key finding most users prefer keyboard shortcuts over menu navigation.", finalText: "The user research report is ready. Key finding: most users prefer keyboard shortcuts over menu navigation.", appName: "Notes", bundleId: "com.apple.Notes", appURL: nil, duration: 8.0, language: "en", engine: "whisper"),

            // 6 days ago
            DemoEntry(dayOffset: 6, hourOffset: 10, rawText: "Initialize the project with Swift Package Manager. Add dependencies for networking and JSON parsing.", finalText: "Initialize the project with Swift Package Manager. Add dependencies for networking and JSON parsing.", appName: "Terminal", bundleId: "com.apple.Terminal", appURL: nil, duration: 7.0, language: "en", engine: "parakeet"),
            DemoEntry(dayOffset: 6, hourOffset: 13, rawText: "Create the database schema for the user profiles. Include fields for name email preferences and avatar.", finalText: "Create the database schema for the user profiles. Include fields for name, email, preferences, and avatar.", appName: "Visual Studio Code", bundleId: "com.microsoft.VSCode", appURL: nil, duration: 8.2, language: "en", engine: "whisper"),
            DemoEntry(dayOffset: 6, hourOffset: 15, rawText: "Check the server logs for the memory leak. It seems to happen after about two hours of continuous use.", finalText: "Check the server logs for the memory leak. It seems to happen after about two hours of continuous use.", appName: "Terminal", bundleId: "com.apple.Terminal", appURL: nil, duration: 7.8, language: "en", engine: "parakeet"),
        ]

        var seededIDs = Set<UUID>()
        for entry in entries {
            let dayStart = calendar.startOfDay(for: calendar.date(byAdding: .day, value: -entry.dayOffset, to: now)!)
            let timestamp = calendar.date(byAdding: .hour, value: entry.hourOffset, to: dayStart)!

            let record = TranscriptionRecord(
                timestamp: timestamp,
                rawText: entry.rawText,
                finalText: entry.finalText,
                appName: entry.appName,
                appBundleIdentifier: entry.bundleId,
                appURL: entry.appURL,
                durationSeconds: entry.duration,
                language: entry.language,
                engineUsed: entry.engine
            )
            modelContext.insert(record)
            seededIDs.insert(record.id)
        }

        save()
        refreshRecentRecords()
        changes.send(.upserted(seededIDs))
    }
    #endif
}

/// Serializes background history audio writes with `HistoryService.discardAudioFile(forRecordID:)`,
/// so a discard either prevents a pending write or removes the file after a running write.
private final class BackgroundAudioWrites: @unchecked Sendable {
    private let lock = NSLock()
    private var discardedFileNames: Set<String> = []

    func write(_ fileName: String, _ write: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !discardedFileNames.contains(fileName) else { return false }
        return write()
    }

    func discard(_ fileName: String, _ remove: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        discardedFileNames.insert(fileName)
        remove()
    }
}

extension ModelContainer {
    /// Visits the History records `descriptor` matches, in its order, on private contexts.
    ///
    /// `ModelContext.enumerate` fetches in batches too, but its context keeps every record until
    /// the walk ends. With 20,000 entries that took 160 MB, which left the app only minutes later.
    /// Here every batch has a context of its own, so a walk needs the memory of one batch.
    ///
    /// The walk covers the records that match when it starts. A record deleted before its batch
    /// is left out. `visit` must not keep a record.
    func enumerateHistory(
        _ descriptor: FetchDescriptor<TranscriptionRecord>,
        batchSize: Int = 500,
        _ visit: (TranscriptionRecord) throws -> Void
    ) throws {
        // SwiftData sorts identifiers only without pending changes. A new context has none.
        var descriptor = descriptor
        descriptor.includePendingChanges = false
        let ids = try ModelContext(self).fetchIdentifiers(descriptor)
        for start in stride(from: 0, to: ids.count, by: batchSize) {
            try autoreleasepool {
                let batchIDs = Array(ids[start..<min(start + batchSize, ids.count)])
                var batch = descriptor
                batch.predicate = #Predicate { batchIDs.contains($0.persistentModelID) }
                try ModelContext(self).fetch(batch).forEach(visit)
            }
        }
    }
}
