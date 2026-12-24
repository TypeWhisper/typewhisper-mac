import Combine
import SwiftData
import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

final class HistoryServiceTests: XCTestCase {
    func testRecordCountsWordsInLanguagesWithoutSpaces() {
        let english = TranscriptionRecord(rawText: "", finalText: "thank\nyou!", durationSeconds: 1, engineUsed: "e")
        XCTAssertEqual(english.wordsCount, 2)

        // A Chinese sentence has no spaces and used to count as one word (#1752).
        let chinese = TranscriptionRecord(rawText: "", finalText: "我今天要去超市买一些水果和蔬菜", durationSeconds: 1, engineUsed: "e")
        XCTAssertGreaterThan(chinese.wordsCount, 5)
    }

    @MainActor
    func testLaunchCountsWordsOfOlderRecordsAndDoesNotRewriteRecordsWithoutWords() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let olderID = UUID()
        let noWordsID = UUID()
        let countedID = UUID()
        do {
            let (_, context) = try SwiftDataStoreFactory.create(
                for: [TranscriptionRecord.self], storeName: "history", in: directory
            )
            // Versions before the stored count left it at 0.
            let older = TranscriptionRecord(
                id: olderID, rawText: "Three words here", finalText: "Three words here", durationSeconds: 1, engineUsed: "e"
            )
            older.wordsCount = 0
            context.insert(older)
            context.insert(TranscriptionRecord(
                id: noWordsID, rawText: "...", finalText: "...", durationSeconds: 1, engineUsed: "e"
            ))
            context.insert(TranscriptionRecord(
                id: countedID, rawText: "Two words", finalText: "Two words", durationSeconds: 1, engineUsed: "e"
            ))
            try context.save()
        }

        let firstLaunch = HistoryService(appSupportDirectory: directory)
        XCTAssertEqual(firstLaunch.record(withID: olderID)?.wordsCount, 3)

        let storeSuffix = directory.lastPathComponent + "/history.store"
        let write = expectation(forNotification: ModelContext.didSave, object: nil) { notification in
            let context = notification.object as? ModelContext
            return context?.container.configurations.contains { $0.url.path.hasSuffix(storeSuffix) } ?? false
        }
        write.isInverted = true
        let secondLaunch = HistoryService(appSupportDirectory: directory)
        wait(for: [write], timeout: 0.1)

        XCTAssertEqual(secondLaunch.record(withID: olderID)?.wordsCount, 3)
        XCTAssertEqual(secondLaunch.record(withID: noWordsID)?.wordsCount, 0)
        XCTAssertEqual(secondLaunch.record(withID: countedID)?.wordsCount, 2)
        withExtendedLifetime(firstLaunch) {}
    }

    @MainActor
    func testOpeningRecentRecordClearsFiltersThatHideIt() async throws {
        let fixture = try makeRecordNavigationFixture(startDate: Date().addingTimeInterval(-10 * 86_400))
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = fixture.records[1]
        viewModel.requestNavigationSelection(.smartMailbox(.failed))
        viewModel.searchQuery = "does not match"
        viewModel.requestAppFilter("com.apple.Safari")
        viewModel.requestTimeRange(.sevenDays)
        viewModel.collapsedGroups = Set(HistoryDateGroup.allCases)

        viewModel.requestOpenRecord(withID: target.id)
        await viewModel.waitForPendingWork()

        XCTAssertEqual(viewModel.navigationSelection, .smartMailbox(.all))
        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertNil(viewModel.selectedAppFilter)
        XCTAssertEqual(viewModel.selectedTimeRange, .all)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        XCTAssertEqual(viewModel.editedText, target.finalText)
        XCTAssertEqual(viewModel.recordScrollRequest?.recordID, target.id)
        let section = try XCTUnwrap(viewModel.groupedSections.first { $0.records.contains { $0.id == target.id } })
        XCTAssertFalse(viewModel.collapsedGroups.contains(section.group))
    }

    @MainActor
    func testOpeningRecentRecordOnlyClearsMailboxThatHidesIt() async throws {
        let fixture = try makeRecordNavigationFixture()
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = fixture.records[1]
        viewModel.requestNavigationSelection(.smartMailbox(.failed))
        viewModel.searchQuery = "Transcript"
        viewModel.requestAppFilter("com.apple.Notes")
        viewModel.requestTimeRange(.sevenDays)

        viewModel.requestOpenRecord(withID: target.id)
        await viewModel.waitForPendingWork()

        XCTAssertEqual(viewModel.navigationSelection, .smartMailbox(.all))
        XCTAssertEqual(viewModel.searchQuery, "Transcript")
        XCTAssertEqual(viewModel.selectedAppFilter, "com.apple.Notes")
        XCTAssertEqual(viewModel.selectedTimeRange, .sevenDays)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        viewModel.deactivate()
    }

    @MainActor
    func testOpeningRecentRecordOnlyClearsAppFilterThatHidesIt() async throws {
        let fixture = try makeRecordNavigationFixture()
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = fixture.records[1]
        let navigation = HistoryNavigationSelection.deviceSource(deviceID: "platform:macos", source: .mac)
        viewModel.requestNavigationSelection(navigation)
        viewModel.searchQuery = "Transcript"
        viewModel.requestAppFilter("com.apple.Safari")
        viewModel.requestTimeRange(.sevenDays)

        viewModel.requestOpenRecord(withID: target.id)
        await viewModel.waitForPendingWork()

        XCTAssertEqual(viewModel.navigationSelection, navigation)
        XCTAssertEqual(viewModel.searchQuery, "Transcript")
        XCTAssertNil(viewModel.selectedAppFilter)
        XCTAssertEqual(viewModel.selectedTimeRange, .sevenDays)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        viewModel.deactivate()
    }

    @MainActor
    func testOpeningRecentRecordOnlyClearsTimeRangeThatHidesIt() async throws {
        let fixture = try makeRecordNavigationFixture(startDate: Date().addingTimeInterval(-10 * 86_400))
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = fixture.records[1]
        let navigation = HistoryNavigationSelection.deviceSource(deviceID: "platform:macos", source: .mac)
        viewModel.requestNavigationSelection(navigation)
        viewModel.searchQuery = "Transcript"
        viewModel.requestAppFilter("com.apple.Notes")
        viewModel.requestTimeRange(.sevenDays)

        viewModel.requestOpenRecord(withID: target.id)
        await viewModel.waitForPendingWork()

        XCTAssertEqual(viewModel.navigationSelection, navigation)
        XCTAssertEqual(viewModel.searchQuery, "Transcript")
        XCTAssertEqual(viewModel.selectedAppFilter, "com.apple.Notes")
        XCTAssertEqual(viewModel.selectedTimeRange, .all)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        viewModel.deactivate()
    }

    @MainActor
    func testOpeningRecentRecordLeavesUnrelatedDeviceMailbox() async throws {
        let fixture = try makeRecordNavigationFixture()
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        viewModel.activate()
        viewModel.requestNavigationSelection(.deviceSource(deviceID: "another-device", source: .iPhone))

        viewModel.requestOpenRecord(withID: fixture.records[1].id)
        await viewModel.waitForPendingWork()

        XCTAssertEqual(viewModel.navigationSelection, .smartMailbox(.all))
        XCTAssertEqual(viewModel.selectedRecordIDs, [fixture.records[1].id])
    }

    @MainActor
    func testOpeningRecentRecordPreservesMatchingFiltersAndLoadsLaterPages() async throws {
        let fixture = try makeRecordNavigationFixture(recordCount: 125)
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = try XCTUnwrap(fixture.records.last)
        let navigation = HistoryNavigationSelection.deviceSource(deviceID: "platform:macos", source: .mac)
        viewModel.requestNavigationSelection(navigation)
        viewModel.searchQuery = "Transcript"
        viewModel.requestAppFilter("com.apple.Notes")
        viewModel.requestTimeRange(.sevenDays)
        viewModel.requestSortOrder(.oldest)

        // Open while the window is inactive and the matching search is still running.
        viewModel.requestOpenRecord(withID: target.id)
        await viewModel.waitForPendingWork()

        XCTAssertEqual(viewModel.navigationSelection, navigation)
        XCTAssertEqual(viewModel.searchQuery, "Transcript")
        XCTAssertEqual(viewModel.selectedAppFilter, "com.apple.Notes")
        XCTAssertEqual(viewModel.selectedTimeRange, .sevenDays)
        XCTAssertEqual(viewModel.selectedSortOrder, .oldest)
        XCTAssertEqual(viewModel.records.count, 125)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        XCTAssertEqual(viewModel.recordScrollRequest?.recordID, target.id)

        // The search debounce must not reload page one after the reveal already finished.
        try await Task.sleep(for: .milliseconds(200))
        await viewModel.waitForPendingWork()
        XCTAssertEqual(viewModel.records.count, 125)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        viewModel.deactivate()
    }

    /// Issue #1558: the Speakers page lists 30 recordings, an inactive History
    /// keeps the 20 newest records, and a mailbox can hide the record.
    @MainActor
    func testSpeakersPageOpensARecordOutsideTheLoadedHistoryPage() async throws {
        let fixture = try makeRecordNavigationFixture(recordCount: 30)
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = fixture.records[2]
        XCTAssertFalse(viewModel.records.contains { $0.id == target.id })
        viewModel.requestNavigationSelection(.smartMailbox(.failed))
        var openedWindows = 0

        SpeakerNavigation.openInHistory(target.id, in: viewModel) { openedWindows += 1 }
        await viewModel.waitForPendingWork()

        XCTAssertEqual(openedWindows, 1)
        XCTAssertEqual(viewModel.navigationSelection, .smartMailbox(.all))
        XCTAssertEqual(viewModel.selectedRecord?.id, target.id)
        XCTAssertEqual(viewModel.recordScrollRequest?.recordID, target.id)
        viewModel.deactivate()
    }

    @MainActor
    func testOpeningRecentRecordHonorsUnsavedDraftCancellationAndDiscard() async throws {
        let fixture = try makeRecordNavigationFixture()
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let original = fixture.records[0]
        let target = fixture.records[1]
        viewModel.activate()
        viewModel.searchQuery = original.finalText
        viewModel.requestAppFilter("com.apple.Notes")
        await viewModel.waitForPendingWork()
        viewModel.requestRecordSelection([original.id])
        viewModel.editedText = "Unsaved correction"

        viewModel.requestOpenRecord(withID: target.id)
        XCTAssertTrue(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(viewModel.selectedRecordIDs, [original.id])
        XCTAssertEqual(viewModel.searchQuery, original.finalText)
        XCTAssertEqual(viewModel.editedText, "Unsaved correction")
        XCTAssertNil(viewModel.recordScrollRequest)

        viewModel.cancelPendingTransition()
        XCTAssertFalse(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(viewModel.selectedRecordIDs, [original.id])
        XCTAssertEqual(viewModel.editedText, "Unsaved correction")

        viewModel.requestOpenRecord(withID: target.id)
        viewModel.discardAndContinue()
        await viewModel.waitForPendingWork()
        XCTAssertFalse(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        XCTAssertEqual(viewModel.editedText, target.finalText)
        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertEqual(viewModel.selectedAppFilter, "com.apple.Notes")
        XCTAssertEqual(original.finalText, "Transcript 0")
        viewModel.deactivate()
    }

    @MainActor
    func testOpeningSelectedRecordAgainPreservesItsDraftAndRequestsAnotherScroll() throws {
        let fixture = try makeRecordNavigationFixture()
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = fixture.records[1]
        viewModel.requestOpenRecord(withID: target.id)
        let firstScroll = try XCTUnwrap(viewModel.recordScrollRequest)
        viewModel.editedText = "Still editing"

        viewModel.requestOpenRecord(withID: target.id)

        XCTAssertFalse(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        XCTAssertEqual(viewModel.editedText, "Still editing")
        XCTAssertEqual(viewModel.recordScrollRequest?.recordID, target.id)
        XCTAssertNotEqual(viewModel.recordScrollRequest?.id, firstScroll.id)
        viewModel.deactivate()
    }

    @MainActor
    func testOpeningSelectedDirtyRecordWithHidingSearchHonorsCancelAndDiscard() async throws {
        let fixture = try makeRecordNavigationFixture()
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let target = fixture.records[1]
        viewModel.requestOpenRecord(withID: target.id)
        viewModel.editedText = "Unsaved correction"
        viewModel.searchQuery = "does not match"
        try await Task.sleep(for: .milliseconds(200))
        await viewModel.waitForPendingWork()

        viewModel.requestOpenRecord(withID: target.id)
        XCTAssertTrue(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        XCTAssertEqual(viewModel.editedText, "Unsaved correction")
        XCTAssertEqual(viewModel.searchQuery, "does not match")
        XCTAssertNil(viewModel.recordScrollRequest)

        viewModel.cancelPendingTransition()
        XCTAssertFalse(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(viewModel.editedText, "Unsaved correction")
        XCTAssertEqual(viewModel.searchQuery, "does not match")

        viewModel.requestOpenRecord(withID: target.id)
        viewModel.discardAndContinue()
        await viewModel.waitForPendingWork()
        XCTAssertFalse(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(viewModel.selectedRecordIDs, [target.id])
        XCTAssertEqual(viewModel.editedText, target.finalText)
        XCTAssertEqual(viewModel.searchQuery, "")
        XCTAssertEqual(viewModel.recordScrollRequest?.recordID, target.id)
        viewModel.deactivate()
    }

    @MainActor
    func testOpeningMissingRecordDoesNotChangeSelectionOrFilters() throws {
        let fixture = try makeRecordNavigationFixture()
        defer { TestSupport.remove(fixture.directory) }
        let viewModel = fixture.viewModel
        let original = fixture.records[0]
        viewModel.requestRecordSelection([original.id])
        viewModel.editedText = "Still editing"

        viewModel.requestOpenRecord(withID: UUID())

        XCTAssertEqual(viewModel.selectedRecordIDs, [original.id])
        XCTAssertEqual(viewModel.editedText, "Still editing")
        XCTAssertFalse(viewModel.showsUnsavedChangesPrompt)
        XCTAssertNil(viewModel.recordScrollRequest)
    }

    @MainActor
    private func makeRecordNavigationFixture(
        recordCount: Int = 2,
        startDate: Date = Date().addingTimeInterval(-3_600)
    ) throws -> (
        directory: URL, viewModel: HistoryViewModel, records: [TranscriptionRecord]
    ) {
        let directory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryRecordNavigation")
        let service = HistoryService(appSupportDirectory: directory)
        for index in 0..<recordCount {
            service.addRecord(
                timestamp: startDate.addingTimeInterval(Double(index)),
                rawText: "Transcript \(index)",
                finalText: "Transcript \(index)",
                appName: "Notes",
                appBundleIdentifier: "com.apple.Notes",
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let viewModel = HistoryViewModel(
            historyService: service,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: directory)
        )
        return (directory, viewModel, Array(service.allRecords().reversed()))
    }

    @MainActor
    func testEnumerateHistoryKeepsTheOrderAndReleasesEveryBatch() throws {
        let fixture = try makeRecordNavigationFixture(recordCount: 5)
        defer { TestSupport.remove(fixture.directory) }
        let container = try XCTUnwrap(fixture.records.first?.modelContext?.container)
        let descriptor = FetchDescriptor<TranscriptionRecord>(
            predicate: #Predicate { $0.finalText != "Transcript 1" },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        var texts: [String] = []
        weak var firstRecord: TranscriptionRecord?
        var firstRecordIsLoaded: [Bool] = []

        try container.enumerateHistory(descriptor, batchSize: 2) { record in
            if texts.isEmpty { firstRecord = record }
            texts.append(record.finalText)
            firstRecordIsLoaded.append(firstRecord != nil)
        }

        XCTAssertEqual(texts, ["Transcript 4", "Transcript 3", "Transcript 2", "Transcript 0"])
        XCTAssertEqual(firstRecordIsLoaded, [true, true, false, false])
    }

    @MainActor
    func testRecordsWithIDsReturnsTheRecordsThatExistInTheOrderAskedFor() throws {
        let directory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(directory) }
        let service = HistoryService(appSupportDirectory: directory)
        let ids = (0..<3).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            XCTAssertTrue(service.addRecord(
                id: id,
                rawText: "Transcript \(index)",
                finalText: "Transcript \(index)",
                appName: "Notes",
                appBundleIdentifier: "com.apple.Notes",
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            ))
        }

        let found = service.records(withIDs: [ids[0], ids[2], UUID()])

        XCTAssertEqual(found.map(\.id), [ids[0], ids[2]])
        XCTAssertEqual(found.last?.finalText, "Transcript 2")
        XCTAssertEqual(service.records(withIDs: [ids[1]]).map(\.id), [ids[1]])
        XCTAssertTrue(service.records(withIDs: []).isEmpty)
    }

    @MainActor
    func testAudioWrittenInBackgroundIsStoredWithRecordOrRemovedWithRejectedRecord() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let rejectedID = UUID()
        let id = UUID()

        let writtenRejectedAudioFileName = await service.writeAudioFileInBackground([0.1], forRecordID: rejectedID)
        let rejectedAudioFileName = try XCTUnwrap(writtenRejectedAudioFileName)
        let didAddEmptyRecord = service.addRecord(
            id: rejectedID,
            rawText: "\0",
            finalText: "",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test",
            audioFileName: rejectedAudioFileName
        )
        let audioFileName = await service.writeAudioFileInBackground([0.1, 0.2], forRecordID: id)
        let didAddRecord = service.addRecord(
            id: id,
            rawText: "raw",
            finalText: "final",
            appName: "Chrome",
            appBundleIdentifier: "com.google.Chrome",
            appURL: "https://example.com/page",
            durationSeconds: 1,
            language: "en",
            engineUsed: "test",
            audioFileName: audioFileName
        )

        XCTAssertFalse(didAddEmptyRecord)
        XCTAssertTrue(didAddRecord)
        XCTAssertEqual(service.totalRecords, 1)
        let record = try XCTUnwrap(service.recentRecords.first)
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.finalText, "final")
        XCTAssertEqual(record.appURL, "https://example.com/page")
        let audioURL = try XCTUnwrap(service.audioFileURL(for: record))
        XCTAssertEqual(audioURL.lastPathComponent, "\(id.uuidString).wav")
        XCTAssertEqual(try Data(contentsOf: audioURL).count, 44 + 2 * 2)
        // The rejected record's audio file was removed.
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: audioURL.deletingLastPathComponent().path),
            [audioURL.lastPathComponent]
        )
        XCTAssertNotEqual(rejectedAudioFileName, audioURL.lastPathComponent)
    }

    @MainActor
    func testRecordCapturedBeforeClearAllIsRejectedAndItsAudioRemoved() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let staleID = UUID()
        let currentID = UUID()

        let staleGeneration = service.clearGeneration
        // The history is cleared while the captured record's audio is still being written.
        let writtenStaleAudioFileName = await service.writeAudioFileInBackground([0.1], forRecordID: staleID)
        service.clearAll()
        let didAddStaleRecord = service.addRecord(
            id: staleID,
            rawText: "raw",
            finalText: "stale",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test",
            audioFileName: try XCTUnwrap(writtenStaleAudioFileName),
            capturedInClearGeneration: staleGeneration
        )
        let didAddCurrentRecord = service.addRecord(
            id: currentID,
            rawText: "raw",
            finalText: "current",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test",
            audioFileName: nil,
            capturedInClearGeneration: service.clearGeneration
        )

        XCTAssertNotEqual(service.clearGeneration, staleGeneration)
        XCTAssertFalse(didAddStaleRecord)
        XCTAssertTrue(didAddCurrentRecord)
        XCTAssertEqual(service.recentRecords.map(\.id), [currentID])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                atPath: appSupportDirectory.appendingPathComponent("audio", isDirectory: true).path
            ),
            []
        )
    }

    /// The entry keeps its dictation's times and shows them while the dictated text is in use.
    @MainActor
    func testDictationTimingIsStoredAndHiddenAfterAnotherRunIsChosen() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let id = UUID()
        let timing = HistoryDictationTiming(stopToTranscriptSeconds: 0.6, workflowSeconds: 1.1)

        service.addRecord(
            id: id, rawText: "raw", finalText: "final", appName: nil, appBundleIdentifier: nil,
            durationSeconds: 4, language: "en", engineUsed: "test", audioFileName: nil,
            dictationTiming: timing
        )

        let record = try XCTUnwrap(service.record(withID: id))
        XCTAssertEqual(record.dictationTimingForActiveText, timing)
        record.activeTranscriptionVersionID = UUID()
        XCTAssertNil(record.dictationTimingForActiveText)
        XCTAssertEqual(record.dictationTiming, timing)
    }

    /// Text another device synchronized did not come from this Mac's dictation, so its times
    /// stop showing for it. A saved original keeps them for the comparison; an echo keeps them.
    @MainActor
    func testDictationTimingIsHiddenWhenSynchronizedTextReplacesTheDictation() throws {
        for keepsSavedOriginal in [false, true] {
            let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
            defer { TestSupport.remove(appSupportDirectory) }
            let suiteName = "HistoryDictationTimingSync-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let preferences = HistorySyncPreferences(defaults: defaults)
            preferences.isEnabled = true
            let service = HistoryService(appSupportDirectory: appSupportDirectory, historySyncPreferences: preferences)
            let id = UUID()
            let timing = HistoryDictationTiming(stopToTranscriptSeconds: 0.6, workflowSeconds: 1.1)
            service.addRecord(
                id: id, rawText: "raw", finalText: "final", appName: nil, appBundleIdentifier: nil,
                durationSeconds: 4, language: "en", engineUsed: "test", audioFileName: nil,
                dictationTiming: timing
            )
            let record = try XCTUnwrap(service.record(withID: id))
            if keepsSavedOriginal {
                try service.appendTranscriptionVersion(
                    HistoryTranscriptionVersion(rawText: "other raw", finalText: "other final", engineID: "other"),
                    to: record, expected: .capture(record)
                )
            }
            // Alignment added after the dictation leaves its text, and so its times, in place.
            record.timedTextGranularityRaw = TimedTextGranularity.word.rawValue
            XCTAssertEqual(record.dictationTimingForActiveText, timing)

            let echo = try XCTUnwrap(service.userDataSyncHistoryRecords().first).content
            try service.applyUserDataSyncMutations([.upsertHistoryContent(echo)])
            XCTAssertEqual(record.dictationTimingForActiveText, timing)

            try service.applyUserDataSyncMutations([.upsertHistoryContent(UserDataSyncHistoryContentV1(
                recordID: id, createdAt: echo.createdAt, updatedAt: echo.updatedAt.addingTimeInterval(60),
                originDeviceID: echo.originDeviceID, originPlatform: echo.originPlatform, source: echo.source,
                processingState: echo.processingState, rawTranscript: "raw", finalText: "edited on iPhone",
                durationSeconds: echo.durationSeconds, detectedLanguage: echo.detectedLanguage,
                engineDisplayName: echo.engineDisplayName
            ))])

            XCTAssertEqual(record.finalText, "edited on iPhone")
            XCTAssertNil(record.dictationTimingForActiveText)
            XCTAssertEqual(record.dictationTiming, keepsSavedOriginal ? timing : nil)
        }
    }

    @MainActor
    func testDiscardedAudioFileIsNotLeftBehindByABackgroundWrite() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let audioDirectory = appSupportDirectory.appendingPathComponent("audio", isDirectory: true)
        let samples = [Float](repeating: 0.1, count: 16_000 * 30)

        // A write already running when the audio is discarded.
        let runningID = UUID()
        let runningWrite = Task { @MainActor in
            await service.writeAudioFileInBackground(samples, forRecordID: runningID)
        }
        await Task.yield()
        service.discardAudioFile(forRecordID: runningID)
        _ = await runningWrite.value

        // A write that starts after the audio was discarded.
        let laterID = UUID()
        service.discardAudioFile(forRecordID: laterID)
        let laterFileName = await service.writeAudioFileInBackground(samples, forRecordID: laterID)

        // Other records are unaffected.
        let keptID = UUID()
        let keptFileName = await service.writeAudioFileInBackground([0.1], forRecordID: keptID)

        XCTAssertNil(laterFileName)
        XCTAssertEqual(keptFileName, "\(keptID.uuidString).wav")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: audioDirectory.path),
            ["\(keptID.uuidString).wav"]
        )
    }

    @MainActor
    func testRemoteHistoryKeepsStructuredDocumentAndInboxMetadata() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryRemoteStructured"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "HistoryRemoteStructured-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = HistorySyncPreferences(defaults: defaults)
        preferences.isEnabled = true
        let service = HistoryService(
            appSupportDirectory: appSupportDirectory,
            historySyncPreferences: preferences
        )
        let recordID = UUID(uuidString: "83600000-0000-4000-8000-000000000004")!
        let createdAt = Date(timeIntervalSince1970: 1_800_000_000)
        let structured = UserDataSyncHistoryStructuredDocumentV1(
            kind: "calendarEvent",
            title: "Project review",
            body: "Discuss the next release.",
            renderedText: "Project review\n\nDiscuss the next release.",
            fields: ["calendar.timeZone": "Europe/Berlin"]
        )

        try service.applyUserDataSyncMutations([
            .upsertHistoryContent(UserDataSyncHistoryContentV1(
                recordID: recordID,
                createdAt: createdAt,
                updatedAt: createdAt.addingTimeInterval(1),
                originDeviceID: "iphone-origin",
                originPlatform: "iOS",
                source: RecordingSource.appleWatch.rawValue,
                processingState: RecordingProcessingState.ready.rawValue,
                rawTranscript: "Create a project review appointment",
                finalText: "Create a project review appointment",
                renderedDocument: structured.renderedText,
                structuredDocument: structured,
                appDisplayName: "TypeWhisper",
                durationSeconds: 5,
                detectedLanguage: "en",
                engineDisplayName: "Apple Speech"
            )),
            .upsertHistoryInbox(UserDataSyncHistoryInboxV1(
                recordID: recordID,
                updatedAt: createdAt.addingTimeInterval(2),
                state: CaptureInboxState.open.rawValue,
                kind: "calendarAction",
                completionPolicy: .afterAction,
                completedAt: nil,
                safeAction: UserDataSyncHistorySafeActionV1(
                    action: "addToCalendar"
                )
            )),
        ])

        let record = try XCTUnwrap(service.recentRecords.first)
        XCTAssertEqual(record.source, .appleWatch)
        XCTAssertEqual(record.inboxState, .open)
        XCTAssertEqual(record.inboxCompletionPolicyRaw, "afterAction")
        XCTAssertEqual(record.synchronizedStructuredDocument, structured)
        XCTAssertEqual(
            service.userDataSyncHistoryRecords().first?.content.structuredDocument,
            structured
        )
    }

    @MainActor
    func testRetentionPruneStaysLocalWhileExplicitDeletionIsJournaled() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryDeletionSemantics"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "HistoryDeletionSemantics-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = HistorySyncPreferences(defaults: defaults)
        preferences.isEnabled = true
        let service = HistoryService(
            appSupportDirectory: appSupportDirectory,
            historySyncPreferences: preferences
        )
        let retentionID = UUID()
        let explicitID = UUID()
        service.addRecord(
            id: retentionID,
            timestamp: Calendar.current.date(byAdding: .day, value: -120, to: Date())!,
            rawText: "Old local record",
            finalText: "Old local record",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        service.addRecord(
            id: explicitID,
            rawText: "Delete everywhere",
            finalText: "Delete everywhere",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )

        service.purgeOldRecords(retentionDays: 30)
        XCTAssertTrue(preferences.isSuppressed(retentionID))
        XCTAssertNil(preferences.explicitDeletions[retentionID.uuidString.lowercased()])

        service.deleteRecord(try XCTUnwrap(service.recentRecords.first { $0.id == explicitID }))
        XCTAssertNotNil(preferences.explicitDeletions[explicitID.uuidString.lowercased()])
    }

    @MainActor
    func testHistoryWorkspaceFiltersInboxSourceSearchAudioAndSort() {
        let newest = TranscriptionRecord(
            timestamp: Date(timeIntervalSinceNow: -10),
            rawText: "Raw watch note",
            finalText: "Launch checklist",
            appName: "Notes",
            appBundleIdentifier: "com.apple.Notes",
            appURL: "https://example.com/launch",
            durationSeconds: 3,
            language: "en",
            engineUsed: "test",
            audioFileName: "watch-note.wav"
        )
        newest.source = .appleWatch
        newest.inboxState = .open
        newest.inboxCompletionPolicyRaw = UserDataSyncHistoryCompletionPolicy.onOpen.rawValue

        let older = TranscriptionRecord(
            timestamp: Date(timeIntervalSinceNow: -60),
            rawText: "Mac note",
            finalText: "Archive",
            appName: "TextEdit",
            appBundleIdentifier: "com.apple.TextEdit",
            durationSeconds: 12,
            language: "en",
            engineUsed: "test"
        )
        older.source = .mac
        older.remoteAudioRelativePath = "assets/history/history-v1/remote/audio.wav"

        let inbox = HistoryViewModel.applyFilters(
            records: [older, newest],
            query: "launch",
            appFilter: "com.apple.Notes",
            timeRange: .all,
            collectionScope: .inbox,
            sourceScope: .appleWatch,
            sortOrder: .newest
        )
        let audio = HistoryViewModel.applyFilters(
            records: [older, newest],
            query: "",
            appFilter: nil,
            timeRange: .all,
            collectionScope: .withAudio,
            sourceScope: nil,
            sortOrder: .duration
        )

        XCTAssertEqual(inbox.map(\.id), [newest.id])
        XCTAssertEqual(audio.map(\.id), [older.id, newest.id])
        XCTAssertEqual(
            HistoryViewModel.computeSections([newest, older])
                .flatMap(\.records)
                .map(\.id),
            [newest.id, older.id]
        )
    }

    @MainActor
    func testSelectingInboxEntryDoesNotCompleteIt() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryInboxSelection"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        historyService.addRecord(
            rawText: "Watch note",
            finalText: "Watch note",
            appName: "TypeWhisper",
            appBundleIdentifier: nil,
            durationSeconds: 3,
            language: "en",
            engineUsed: "test"
        )
        let record = try XCTUnwrap(historyService.recentRecords.first)
        record.inboxState = .open
        record.inboxCompletionPolicyRaw = UserDataSyncHistoryCompletionPolicy.onOpen.rawValue

        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )
        viewModel.selectedRecordIDs = [record.id]

        XCTAssertTrue(record.isOpenInInbox)
        XCTAssertEqual(viewModel.inboxCount, 1)
    }

    @MainActor
    func testSelectingSmartMailboxRefreshesVisibleRecordsImmediately() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryImmediateNavigation"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        historyService.addRecord(
            rawText: "Regular note",
            finalText: "Regular note",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        historyService.addRecord(
            rawText: "Inbox note",
            finalText: "Inbox note",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        let inboxRecord = try XCTUnwrap(
            historyService.recentRecords.first { $0.finalText == "Inbox note" }
        )
        inboxRecord.inboxState = .open

        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )

        XCTAssertEqual(viewModel.filteredRecords.count, 2)
        viewModel.requestNavigationSelection(.smartMailbox(.inbox))

        XCTAssertEqual(viewModel.filteredRecords.map(\.id), [inboxRecord.id])
    }

    @MainActor
    func testDeviceSectionsNestWatchAndKeyboardUnderOriginatingIPhone() {
        let phoneDeviceID = "iphone-history-origin"
        let currentMacID = "current-mac-history-origin"
        let watch = TranscriptionRecord(
            rawText: "Watch note",
            finalText: "Watch note",
            durationSeconds: 2,
            engineUsed: "test"
        )
        watch.source = .appleWatch
        watch.originDeviceID = phoneDeviceID
        watch.originPlatformRaw = "watchOS"

        let keyboard = TranscriptionRecord(
            rawText: "Keyboard note",
            finalText: "Keyboard note",
            durationSeconds: 1,
            engineUsed: "test"
        )
        keyboard.source = .keyboard
        keyboard.originDeviceID = phoneDeviceID
        keyboard.originPlatformRaw = "iOS"

        let mac = TranscriptionRecord(
            rawText: "Mac note",
            finalText: "Mac note",
            durationSeconds: 1,
            engineUsed: "test"
        )
        mac.source = .mac
        mac.originDeviceID = currentMacID
        mac.originPlatformRaw = "macOS"

        let sections = HistoryViewModel.computeDeviceSections(
            records: [watch, keyboard, mac],
            devices: [
                CloudFolderSyncDeviceRecord(
                    deviceId: "transport-phone",
                    historyOriginDeviceID: phoneDeviceID,
                    platform: "iOS",
                    appVersion: "test",
                    updatedAt: Date(),
                    name: "Marco's iPhone"
                ),
                CloudFolderSyncDeviceRecord(
                    deviceId: "transport-mac",
                    historyOriginDeviceID: currentMacID,
                    platform: "macOS",
                    appVersion: "test",
                    updatedAt: Date(),
                    name: "Marco's Mac"
                ),
            ],
            currentDeviceID: currentMacID
        )

        XCTAssertEqual(sections.first?.id, currentMacID)
        let phone = sections.first { $0.id == phoneDeviceID }
        XCTAssertEqual(phone?.count, 2)
        XCTAssertEqual(phone?.sources.map(\.source), [.appleWatch, .keyboard])
        XCTAssertEqual(
            phone?.sources.first { $0.source == .keyboard }?.title,
            String(localized: "iOS Keyboard")
        )
    }

    @MainActor
    func testDeviceSectionsSeparateWindowsDictationAndRecorder() {
        let windowsDeviceID = "windows-origin"
        // Windows publishes these source values; they must not fall back to Other.
        let records = ["windows", "windows", "recorder"].map { source in
            let record = TranscriptionRecord(
                rawText: "Windows note",
                finalText: "Windows note",
                durationSeconds: 1,
                engineUsed: "test"
            )
            record.sourceRaw = source
            record.originDeviceID = windowsDeviceID
            record.originPlatformRaw = "Windows"
            return record
        }

        let sections = HistoryViewModel.computeDeviceSections(
            records: records,
            devices: [
                CloudFolderSyncDeviceRecord(
                    deviceId: "transport-windows",
                    historyOriginDeviceID: windowsDeviceID,
                    platform: "Windows",
                    appVersion: "test",
                    updatedAt: Date(),
                    name: "MARCO-PC"
                ),
            ],
            currentDeviceID: "current-mac"
        )

        let windows = sections.first { $0.id == windowsDeviceID }
        XCTAssertEqual(windows?.title, "MARCO-PC")
        XCTAssertEqual(windows?.sources.map(\.source), [.windows, .recorder])
        XCTAssertEqual(windows?.sources.map(\.count), [2, 1])
        XCTAssertEqual(windows?.sources.first?.title, String(localized: "Windows Dictation"))
    }

    @MainActor
    func testUnsavedDraftBlocksRecordSwitchUntilDiscarded() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryUnsavedDraft"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let firstID = UUID()
        let secondID = UUID()
        historyService.addRecord(
            id: firstID,
            rawText: "First",
            finalText: "First",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        historyService.addRecord(
            id: secondID,
            rawText: "Second",
            finalText: "Second",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )

        viewModel.requestRecordSelection([firstID])
        viewModel.editedText = "Changed but unsaved"
        viewModel.requestRecordSelection([secondID])

        XCTAssertEqual(viewModel.selectedRecordIDs, [firstID])
        XCTAssertTrue(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(historyService.recentRecords.first { $0.id == firstID }?.finalText, "First")

        viewModel.discardAndContinue()

        XCTAssertEqual(viewModel.selectedRecordIDs, [secondID])
        XCTAssertFalse(viewModel.showsUnsavedChangesPrompt)
        XCTAssertEqual(historyService.recentRecords.first { $0.id == firstID }?.finalText, "First")
    }

    @MainActor
    func testDeletingUnselectedContextRecordKeepsCurrentDraftSelection() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryContextDeletion"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let selectedID = UUID()
        let contextID = UUID()
        for (id, text) in [(selectedID, "Selected"), (contextID, "Context")] {
            historyService.addRecord(
                id: id,
                rawText: text,
                finalText: text,
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )
        viewModel.requestRecordSelection([selectedID])
        let contextRecord = try XCTUnwrap(historyService.recentRecords.first { $0.id == contextID })

        viewModel.deleteRecords([contextRecord])

        XCTAssertEqual(viewModel.selectedRecordIDs, [selectedID])
        XCTAssertEqual(historyService.recentRecords.map(\.id), [selectedID])
    }

    @MainActor
    func testUpdateRecordEmitsCompletePluginSyncPayloadWithoutChangingSDKABI() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let id = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let timestamp = Date(timeIntervalSince1970: 1_754_668_800)
        var emittedEvents: [TypeWhisperEvent] = []
        let service = HistoryService(appSupportDirectory: appSupportDirectory) { event in
            emittedEvents.append(event)
        }

        service.addRecord(
            id: id,
            timestamp: timestamp,
            rawText: "Original text",
            finalText: "Original text",
            appName: "Notes",
            appBundleIdentifier: "com.apple.Notes",
            appURL: "https://example.com",
            durationSeconds: 7.5,
            language: "en",
            engineUsed: "parakeet",
            modelUsed: "TDT",
            pipelineSteps: ["Cleanup"]
        )

        let record = try XCTUnwrap(service.recentRecords.first)
        record.renderedDocument = "Rendered document"
        record.synchronizedStructuredDocument = UserDataSyncHistoryStructuredDocumentV1(
            kind: "note",
            body: "Rendered document",
            renderedText: "Rendered document"
        )
        service.updateRecord(record, finalText: "Corrected text")

        XCTAssertNil(record.renderedDocument)
        XCTAssertNil(record.synchronizedStructuredDocument)
        XCTAssertEqual(record.displayText, "Corrected text")

        XCTAssertEqual(emittedEvents.count, 1)
        guard case .actionCompleted(let event) = try XCTUnwrap(emittedEvents.first) else {
            return XCTFail("Expected an actionCompleted plugin sync envelope")
        }
        XCTAssertEqual(event.actionId, HistoryService.pluginSyncActionID)
        XCTAssertEqual(event.timestamp, timestamp)
        XCTAssertEqual(event.appName, "Notes")
        XCTAssertEqual(event.url, "https://example.com")

        let data = try XCTUnwrap(event.message.data(using: .utf8))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["id"] as? String, id.uuidString)
        XCTAssertEqual(payload["rawText"] as? String, "Original text")
        XCTAssertEqual(payload["finalText"] as? String, "Corrected text")
        XCTAssertEqual(payload["pipelineSteps"] as? [String], ["Cleanup"])
    }

    /// A search index follows History through these changes, so each one names its records.
    @MainActor
    func testChangesNameTheRecordsThatWereAddedChangedAndRemoved() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        var changes: [HistoryRecordChange] = []
        let observation = service.changes.sink { changes.append($0) }
        defer { observation.cancel() }
        func take() -> [HistoryRecordChange] {
            defer { changes = [] }
            return changes
        }

        let dictationID = UUID()
        XCTAssertTrue(service.addRecord(
            id: dictationID, rawText: "Hello", finalText: "Hello", appName: "Notes",
            appBundleIdentifier: "com.apple.Notes", durationSeconds: 1, language: "en", engineUsed: "test"
        ))
        XCTAssertEqual(take(), [.upserted([dictationID])])

        service.updateRecord(try XCTUnwrap(service.record(withID: dictationID)), finalText: "Hello there")
        XCTAssertEqual(take(), [.upserted([dictationID])])

        let meetingID = UUID()
        XCTAssertTrue(service.addSpeakerRecord(
            id: meetingID, text: "Good morning. Fine.", title: "Meeting", source: .recorder,
            durationSeconds: 3, language: "en", engineUsed: "test", timedText: [], granularity: .segment
        ))
        XCTAssertEqual(take(), [.upserted([meetingID])])

        // The detection state alone changes nothing a search could find.
        service.setSpeakerTranscriptState(.failed, forRecordID: meetingID)
        XCTAssertEqual(take(), [])

        let transcript = SpeakerTranscript(source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: "Good morning.", start: 0, end: 2, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "Fine.", start: 2, end: 3, speakerID: "S2"),
        ])
        XCTAssertTrue(service.storeSpeakerTranscript(transcript, forRecordID: meetingID))
        XCTAssertEqual(take(), [.upserted([meetingID])])
        service.setSpeakerName("Anna", for: "S1", inRecordID: meetingID)
        XCTAssertEqual(take(), [.upserted([meetingID])])

        // Another device changes one record and deletes the other.
        try service.applyUserDataSyncMutations([
            .upsertHistoryContent(UserDataSyncHistoryContentV1(
                recordID: meetingID,
                createdAt: Date(),
                updatedAt: Date().addingTimeInterval(60),
                originDeviceID: "other-mac",
                originPlatform: "macOS",
                source: RecordingSource.recorder.rawValue,
                processingState: RecordingProcessingState.ready.rawValue,
                rawTranscript: "Good morning. Fine.",
                finalText: "Good morning. Fine, thanks.",
                durationSeconds: 3,
                detectedLanguage: "en",
                engineDisplayName: "test"
            )),
            .deleteHistory(recordID: dictationID),
        ])
        XCTAssertEqual(take(), [.upserted([meetingID]), .removed([dictationID])])

        XCTAssertTrue(service.deleteRecord(withID: meetingID))
        XCTAssertEqual(take(), [.removed([meetingID])])

        XCTAssertTrue(service.addRecord(
            rawText: "One more", finalText: "One more", appName: nil,
            appBundleIdentifier: nil, durationSeconds: 1, language: nil, engineUsed: "test"
        ))
        _ = take()
        XCTAssertTrue(service.clearAll())
        XCTAssertEqual(take(), [.cleared])
    }

    @MainActor
    func testRecorderTranscriptIsSavedOnceAndGetsTheTextOfALaterTranscription() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let recordingID = UUID()
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        func transcript(_ text: String) -> RecorderTranscript {
            RecorderTranscript(
                recordingID: recordingID,
                text: text,
                title: "Weekly sync",
                recordedAt: recordedAt,
                durationSeconds: 90,
                language: "en",
                engineUsed: "test"
            )
        }

        let id = try XCTUnwrap(service.saveRecorderTranscript(transcript("First pass.")))
        XCTAssertEqual(service.saveRecorderTranscript(transcript("Second pass.")), id)

        let record = try XCTUnwrap(service.record(forRecorderRecordingID: recordingID))
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.rawText, "Second pass.")
        XCTAssertEqual(record.finalText, "Second pass.")
        XCTAssertEqual(record.source, .recorder)
        XCTAssertEqual(record.appName, "Weekly sync")
        XCTAssertEqual(record.timestamp, recordedAt)
        XCTAssertNil(record.audioFileName)
        XCTAssertNil(record.speakerTranscriptState)

        // The import of earlier recordings adds only recordings without a record.
        let earlier = RecorderTranscript(
            recordingID: UUID(), text: "Earlier recording.", title: "Old", recordedAt: nil, durationSeconds: 5
        )
        XCTAssertEqual(service.importRecorderTranscripts([transcript("Imported text."), earlier, earlier]), 1)
        XCTAssertEqual(try service.record(forRecorderRecordingID: recordingID)?.finalText, "Second pass.")
        XCTAssertEqual(try service.record(forRecorderRecordingID: earlier.recordingID)?.engineUsed, "unknown")
    }

    /// Issue #2024: a Recorder recording saved as text only counts as audio while the
    /// Recorder's folder holds its file.
    @MainActor
    func testRecorderRecordCountsAsAudioWhileItsFileIsThere() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let recordingID = UUID()
        let id = try XCTUnwrap(service.saveRecorderTranscript(RecorderTranscript(
            recordingID: recordingID, text: "Weekly sync notes.", title: "Weekly sync",
            recordedAt: nil, durationSeconds: 90
        )))
        let withAudio = HistoryQuery(collection: .withAudio)
        func audioRecordIDs() -> [UUID] {
            service.fetchPage(query: withAudio, offset: 0, limit: 10).records.map(\.id)
        }

        XCTAssertEqual(audioRecordIDs(), [id])
        XCTAssertEqual(service.facets(currentDeviceID: nil).audioCount, 1)

        service.updateRecorderAudioAvailability(recordingIDs: [])
        XCTAssertEqual(audioRecordIDs(), [])
        XCTAssertEqual(service.facets(currentDeviceID: nil).audioCount, 0)

        service.updateRecorderAudioAvailability(recordingIDs: [recordingID])
        XCTAssertEqual(audioRecordIDs(), [id])
    }

    /// Issue #1558: editing a speaker paragraph changes `finalText` like any other text edit.
    @MainActor
    func testEditingASpeakerParagraphEmitsThePluginSyncEvent() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        var emittedEvents: [TypeWhisperEvent] = []
        let service = HistoryService(appSupportDirectory: appSupportDirectory) { event in
            emittedEvents.append(event)
        }
        let id = UUID()
        let transcript = SpeakerTranscript(source: .localDiarizer, segments: [
            SpeakerTranscriptSegment(text: "Good morning.", start: 0, end: 2, speakerID: "S1"),
            SpeakerTranscriptSegment(text: "Fine.", start: 2, end: 3, speakerID: "S2"),
        ])
        XCTAssertTrue(service.addSpeakerRecord(
            id: id,
            text: transcript.joinedText,
            title: "Meeting",
            source: .recorder,
            durationSeconds: 3,
            language: "en",
            engineUsed: "test",
            timedText: [],
            granularity: .segment,
            transcript: transcript
        ))

        // A correction that keeps the text leaves `finalText` alone.
        XCTAssertTrue(service.updateSpeakerTranscript(
            transcript.merging("S2", into: "S1"),
            names: nil,
            forRecordID: id
        ))
        XCTAssertTrue(emittedEvents.isEmpty)

        let current = try XCTUnwrap(service.record(withID: id)?.speakerTranscript)
        XCTAssertTrue(service.updateSpeakerTranscript(
            current.replacingText(ofSegmentsIn: 0..<1, with: "Good morning, everyone."),
            names: nil,
            forRecordID: id,
            updatesText: true
        ))

        XCTAssertEqual(emittedEvents.count, 1)
        guard case .actionCompleted(let event) = try XCTUnwrap(emittedEvents.first) else {
            return XCTFail("Expected an actionCompleted plugin sync envelope")
        }
        XCTAssertEqual(event.actionId, HistoryService.pluginSyncActionID)
        XCTAssertEqual(event.appName, "Meeting")
        let data = try XCTUnwrap(event.message.data(using: .utf8))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["id"] as? String, id.uuidString)
        XCTAssertEqual(payload["finalText"] as? String, "Good morning, everyone. Fine.")
        XCTAssertEqual(payload["rawText"] as? String, "Good morning. Fine.")
    }

    @MainActor
    func testAddSearchUniqueDomainsAndPurgeHistory() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        service.clearAll()
        let usageStatisticsService = UsageStatisticsService(appSupportDirectory: appSupportDirectory)

        service.addRecord(
            rawText: "Weekly planning meeting",
            finalText: "Weekly planning meeting",
            appName: "Safari",
            appBundleIdentifier: "com.apple.Safari",
            appURL: "https://www.github.com/TypeWhisper/typewhisper-mac",
            durationSeconds: 12,
            language: "en",
            engineUsed: "parakeet",
            audioSamples: Array(repeating: 0.25, count: 1600)
        )
        service.addRecord(
            rawText: "Older note",
            finalText: "Older note",
            appName: "Notes",
            appBundleIdentifier: "com.apple.Notes",
            durationSeconds: 8,
            language: "en",
            engineUsed: "parakeet"
        )

        XCTAssertEqual(service.recentRecords.count, 2)
        XCTAssertEqual(service.searchRecords(query: "planning").count, 1)
        XCTAssertEqual(service.uniqueDomains(), ["github.com"])
        XCTAssertNotNil(service.audioFileURL(for: service.recentRecords.first { $0.audioFileName != nil }!))

        let staleRecord = try XCTUnwrap(service.recentRecords.first(where: { $0.finalText == "Older note" }))
        staleRecord.timestamp = Calendar.current.date(byAdding: .day, value: -120, to: Date())!
        service.updateRecord(staleRecord, finalText: staleRecord.finalText)
        usageStatisticsService.backfillFromHistoryIfNeeded(service.recentRecords)

        service.purgeOldRecords(retentionDays: 30)

        XCTAssertEqual(service.recentRecords.count, 1)
        XCTAssertEqual(service.totalRecords, 1)
        XCTAssertEqual(service.allRecords().reduce(0) { $0 + $1.wordsCount }, 3)

        let allTimeUsage = usageStatisticsService.summary(from: nil)
        XCTAssertEqual(allTimeUsage.transcriptionCount, 2)
        XCTAssertEqual(allTimeUsage.words, 5)
        XCTAssertEqual(allTimeUsage.appCount, 2)
    }

    @MainActor
    func testRecentCacheIsBoundedWhilePagesCoverCompleteHistory() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryPagination"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        var oldestID: UUID?

        for index in 0..<125 {
            let id = UUID()
            if index == 0 { oldestID = id }
            service.addRecord(
                id: id,
                timestamp: baseDate.addingTimeInterval(Double(index)),
                rawText: "Record \(index)",
                finalText: "Record \(index)",
                appName: "Notes",
                appBundleIdentifier: "com.apple.Notes",
                durationSeconds: Double(index),
                language: "en",
                engineUsed: "test"
            )
        }

        XCTAssertEqual(service.recentRecords.count, HistoryService.recentRecordsLimit)
        XCTAssertEqual(service.recentRecords.first?.finalText, "Record 124")
        XCTAssertEqual(service.totalRecords, 125)

        let firstPage = service.fetchPage(offset: 0, limit: 100)
        let secondPage = service.fetchPage(offset: 100, limit: 100)
        let allIDs = firstPage.records.map(\.id) + secondPage.records.map(\.id)

        XCTAssertEqual(firstPage.totalCount, 125)
        XCTAssertTrue(firstPage.hasMore)
        XCTAssertEqual(firstPage.records.count, 100)
        XCTAssertEqual(secondPage.records.count, 25)
        XCTAssertFalse(secondPage.hasMore)
        XCTAssertEqual(Set(allIDs).count, 125)
        XCTAssertEqual(service.record(withID: try XCTUnwrap(oldestID))?.finalText, "Record 0")
    }

    @MainActor
    func testUserDataSyncIncludesRecordsBeyondRecentCache() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistorySyncComplete"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let suiteName = "HistorySyncComplete-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let preferences = HistorySyncPreferences(defaults: defaults)
        preferences.isEnabled = true
        let service = HistoryService(
            appSupportDirectory: appSupportDirectory,
            historySyncPreferences: preferences
        )

        for index in 0..<25 {
            service.addRecord(
                rawText: "Sync \(index)",
                finalText: "Sync \(index)",
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }

        XCTAssertEqual(service.recentRecords.count, HistoryService.recentRecordsLimit)
        XCTAssertEqual(service.userDataSyncHistoryRecords().count, 25)
    }

    @MainActor
    func testSearchAndRetentionIncludeRecordsOutsideRecentCache() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryCompleteQueries"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let now = Date()
        let targetID = UUID()

        service.addRecord(
            id: targetID,
            timestamp: Calendar.current.date(byAdding: .day, value: -120, to: now)!,
            rawText: "Needle outside recent cache",
            finalText: "Needle outside recent cache",
            appName: "Safari",
            appBundleIdentifier: "com.apple.Safari",
            durationSeconds: 2,
            language: "en",
            engineUsed: "test"
        )
        for index in 0..<30 {
            service.addRecord(
                timestamp: now.addingTimeInterval(Double(index)),
                rawText: "Recent \(index)",
                finalText: "Recent \(index)",
                appName: "Notes",
                appBundleIdentifier: "com.apple.Notes",
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }

        XCTAssertFalse(service.recentRecords.contains { $0.id == targetID })
        let searchPage = service.fetchPage(
            query: HistoryQuery(searchText: "needle"),
            offset: 0,
            limit: 100
        )
        XCTAssertEqual(searchPage.records.map(\.id), [targetID])

        service.purgeOldRecords(retentionDays: 30)

        XCTAssertNil(service.record(withID: targetID))
        XCTAssertEqual(service.recordCount(), 30)
    }

    @MainActor
    func testPagedQueryCombinesAppTimeDeviceAndSourceFilters() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryCombinedQuery"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let now = Date()

        func addRecord(
            text: String,
            timestamp: Date,
            appBundleIdentifier: String,
            deviceID: String,
            source: RecordingSource
        ) throws -> UUID {
            let id = UUID()
            service.addRecord(
                id: id,
                timestamp: timestamp,
                rawText: text,
                finalText: text,
                appName: "Test App",
                appBundleIdentifier: appBundleIdentifier,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
            let record = try XCTUnwrap(service.record(withID: id))
            record.originDeviceID = deviceID
            record.originPlatformRaw = "iOS"
            record.source = source
            service.updateRecord(record, finalText: text)
            return id
        }

        let targetID = try addRecord(
            text: "Target",
            timestamp: now,
            appBundleIdentifier: "com.apple.Notes",
            deviceID: "phone-1",
            source: .keyboard
        )
        _ = try addRecord(
            text: "Wrong source",
            timestamp: now,
            appBundleIdentifier: "com.apple.Notes",
            deviceID: "phone-1",
            source: .appleWatch
        )
        _ = try addRecord(
            text: "Wrong app",
            timestamp: now,
            appBundleIdentifier: "com.apple.TextEdit",
            deviceID: "phone-1",
            source: .keyboard
        )
        _ = try addRecord(
            text: "Too old",
            timestamp: Calendar.current.date(byAdding: .day, value: -120, to: now)!,
            appBundleIdentifier: "com.apple.Notes",
            deviceID: "phone-1",
            source: .keyboard
        )

        let page = service.fetchPage(
            query: HistoryQuery(
                appBundleIdentifier: "com.apple.Notes",
                cutoffDate: Calendar.current.date(byAdding: .day, value: -30, to: now),
                originDeviceID: "phone-1",
                source: .keyboard
            ),
            offset: 0,
            limit: 100
        )

        XCTAssertEqual(page.records.map(\.id), [targetID])
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertFalse(page.hasMore)
    }

    @MainActor
    func testHistoryViewModelLoadsAdditionalPagesAndReleasesThemWhenInactive() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(
            prefix: "HistoryViewPagination"
        )
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<125 {
            historyService.addRecord(
                timestamp: baseDate.addingTimeInterval(Double(index)),
                rawText: "Paged \(index)",
                finalText: "Paged \(index)",
                appName: "Notes",
                appBundleIdentifier: "com.apple.Notes",
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )

        XCTAssertEqual(viewModel.records.count, HistoryService.recentRecordsLimit)
        viewModel.activate()
        XCTAssertEqual(viewModel.records.count, 100)
        XCTAssertEqual(viewModel.totalMatchingRecordCount, 125)
        XCTAssertTrue(viewModel.hasMoreRecords)

        viewModel.loadMoreRecords()
        XCTAssertEqual(viewModel.records.count, 125)
        XCTAssertFalse(viewModel.hasMoreRecords)

        let queryID = viewModel.queryID
        historyService.addRecord(
            timestamp: baseDate.addingTimeInterval(126),
            rawText: "New record",
            finalText: "New record",
            appName: "Notes",
            appBundleIdentifier: "com.apple.Notes",
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        await viewModel.waitForPendingWork()
        XCTAssertEqual(viewModel.records.count, 125)
        XCTAssertEqual(viewModel.totalMatchingRecordCount, 126)
        XCTAssertTrue(viewModel.hasMoreRecords)
        XCTAssertEqual(viewModel.queryID, queryID)

        viewModel.deactivate()
        XCTAssertEqual(viewModel.records.count, HistoryService.recentRecordsLimit)
    }

    @MainActor
    func testBatchInboxUpdatesSaveAndPublishOnce() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryBatchInbox")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let ids = [UUID(), UUID(), UUID()]
        for (index, id) in ids.enumerated() {
            historyService.addRecord(
                id: id,
                rawText: "Inbox \(index)",
                finalText: "Inbox \(index)",
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let records = try ids.map { try XCTUnwrap(historyService.record(withID: $0)) }
        records[0].inboxState = .open
        records[1].inboxState = .open
        // Persist the inbox fixture before counting saves.
        historyService.updateRecord(records[2], finalText: records[2].finalText)

        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )
        let syncStore = TypeWhisperUserDataSyncStore(
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            snippetService: SnippetService(appSupportDirectory: appSupportDirectory),
            historyService: historyService
        )
        var syncNotifications = 0
        syncStore.observeLocalChanges { syncNotifications += 1 }
        var publishes = 0
        var saves = 0
        let historyStorePath = appSupportDirectory.standardizedFileURL.path
        var cancellables = Set<AnyCancellable>()
        historyService.$recentRecords
            .dropFirst()
            .sink { _ in publishes += 1 }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: ModelContext.didSave)
            .sink { notification in
                guard let context = notification.object as? ModelContext,
                      context.container.configurations.contains(where: {
                          $0.url.standardizedFileURL.path.hasPrefix(historyStorePath)
                      }) else { return }
                saves += 1
            }
            .store(in: &cancellables)

        viewModel.markComplete(records)

        XCTAssertEqual(records.map(\.inboxState), [.completed, .completed, CaptureInboxState.none])
        XCTAssertNotNil(records[0].inboxCompletedAt)
        XCTAssertEqual(records[0].inboxUpdatedAt, records[1].inboxUpdatedAt)
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(publishes, 1)
        XCTAssertEqual(syncNotifications, 1)

        viewModel.reopen(records)

        XCTAssertEqual(records.map(\.inboxState), [.open, .open, CaptureInboxState.none])
        XCTAssertNil(records[0].inboxCompletedAt)
        XCTAssertNil(records[1].inboxCompletedAt)
        XCTAssertEqual(saves, 2)
        XCTAssertEqual(publishes, 2)
        XCTAssertEqual(syncNotifications, 2)

        historyService.reopenInbox(records)

        XCTAssertEqual(saves, 2)
        XCTAssertEqual(publishes, 2)
        XCTAssertEqual(syncNotifications, 2)
    }

    @MainActor
    func testSearchStaysCaseInsensitiveAndDiacriticSensitiveInForegroundAndBackground() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistorySearchSemantics")
        defer { TestSupport.remove(appSupportDirectory) }
        let service = HistoryService(appSupportDirectory: appSupportDirectory)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

        func addRecord(
            _ rawText: String,
            finalText: String? = nil,
            appName: String? = nil,
            appURL: String? = nil,
            offset: TimeInterval
        ) -> UUID {
            let id = UUID()
            service.addRecord(
                id: id,
                timestamp: baseDate.addingTimeInterval(offset),
                rawText: rawText,
                finalText: finalText ?? rawText,
                appName: appName,
                appBundleIdentifier: nil,
                appURL: appURL,
                durationSeconds: 1,
                language: "de",
                engineUsed: "test"
            )
            return id
        }

        let meeting = addRecord("Treffen mit Herrn Müller", appName: "Mail", offset: 4)
        let cafe = addRecord("Kaffee bestellen", finalText: "Café bestellen", offset: 3)
        let website = addRecord("Draft", appName: "Safari", appURL: "https://Docs.Example.com/page", offset: 2)
        let watch = addRecord("Erinnerung", offset: 1)
        let watchRecord = try XCTUnwrap(service.record(withID: watch))
        watchRecord.source = .appleWatch
        service.updateRecord(watchRecord, finalText: watchRecord.finalText)

        let expectations: [(searchText: String, ids: [UUID])] = [
            ("MÜLLER", [meeting]),
            ("müller", [meeting]),
            ("Muller", []),
            ("CAFÉ", [cafe]),
            ("cafe", []),
            ("  herrn  ", [meeting]),
            ("MAIL", [meeting]),
            ("docs.example", [website]),
            (RecordingSource.appleWatch.displayName.uppercased(), [watch]),
            ("e", [meeting, cafe, website, watch]),
        ]

        for expectation in expectations {
            let query = HistoryQuery(searchText: expectation.searchText)
            let foreground = service.fetchPage(query: query, offset: 0, limit: 100)
            let background = await service.fetchPageInBackground(query: query, offset: 0, limit: 100)

            XCTAssertEqual(foreground.records.map(\.id), expectation.ids, expectation.searchText)
            XCTAssertEqual(background?.records.map(\.id), expectation.ids, expectation.searchText)
            XCTAssertEqual(background?.totalCount, foreground.totalCount, expectation.searchText)
        }

        let pagedQuery = HistoryQuery(searchText: "e", sortOrder: .oldest)
        let foregroundPage = service.fetchPage(query: pagedQuery, offset: 1, limit: 2)
        let backgroundPage = await service.fetchPageInBackground(query: pagedQuery, offset: 1, limit: 2)
        XCTAssertEqual(foregroundPage.records.map(\.id), [website, cafe])
        XCTAssertEqual(backgroundPage?.records.map(\.id), [website, cafe])
        XCTAssertEqual(backgroundPage?.totalCount, 4)
        XCTAssertEqual(backgroundPage?.hasMore, true)
    }

    @MainActor
    func testHistoryViewModelDropsStaleBackgroundSearchResults() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryStaleSearch")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        for text in ["Alpha note", "Beta note"] {
            historyService.addRecord(
                rawText: text,
                finalText: text,
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let loader = ControlledHistoryPageLoader(historyService: historyService)
        loader.holdsRequests = true
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            backgroundPageLoader: { await loader.load($0, offset: $1, limit: $2) }
        )
        viewModel.activate()
        XCTAssertEqual(viewModel.records.count, 2)
        XCTAssertTrue(loader.requests.isEmpty)

        let alphaRequested = loader.expectation(forRequestCount: 1, in: self)
        viewModel.searchQuery = "alpha"
        await fulfillment(of: [alphaRequested], timeout: 5)
        let betaRequested = loader.expectation(forRequestCount: 2, in: self)
        viewModel.searchQuery = "beta"
        await fulfillment(of: [betaRequested], timeout: 5)

        let betaShown = expectation(description: "newer search result shown")
        var cancellables = Set<AnyCancellable>()
        viewModel.$records
            .sink { records in
                if records.map(\.finalText) == ["Beta note"] { betaShown.fulfill() }
            }
            .store(in: &cancellables)
        loader.releaseRequest(searchText: "beta")
        await fulfillment(of: [betaShown], timeout: 5)

        loader.releaseRequest(searchText: "alpha")
        await viewModel.waitForPendingWork()

        XCTAssertEqual(viewModel.records.map(\.finalText), ["Beta note"])
        XCTAssertEqual(viewModel.totalMatchingRecordCount, 1)
    }

    @MainActor
    func testHistoryViewModelCoalescesHistoryPublishesIntoOneReload() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryCoalescedReload")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        func addNote(_ text: String) {
            historyService.addRecord(
                rawText: text,
                finalText: text,
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        addNote("First note")
        addNote("Second note")
        let loader = ControlledHistoryPageLoader(historyService: historyService)
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            historyRefreshDelay: .milliseconds(10),
            backgroundPageLoader: { await loader.load($0, offset: $1, limit: $2) }
        )
        viewModel.activate()
        let searched = loader.expectation(forRequestCount: 1, in: self)
        viewModel.searchQuery = "note"
        await fulfillment(of: [searched], timeout: 5)
        await viewModel.waitForPendingWork()
        XCTAssertEqual(viewModel.records.count, 2)

        addNote("Third note")
        addNote("Fourth note")
        addNote("Fifth note")
        XCTAssertEqual(viewModel.records.count, 2)

        await viewModel.waitForPendingWork()

        XCTAssertEqual(loader.requests.count, 2)
        XCTAssertEqual(viewModel.records.count, 5)
        XCTAssertEqual(viewModel.totalMatchingRecordCount, 5)
    }

    @MainActor
    func testHistoryViewModelRemovesDeletedRecordsBeforeCoalescedReload() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryDeletedBeforeReload")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let keptID = UUID()
        let deletedID = UUID()
        for (id, text) in [(keptID, "Kept"), (deletedID, "Deleted elsewhere")] {
            historyService.addRecord(
                id: id,
                rawText: text,
                finalText: text,
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            historyRefreshDelay: .seconds(60)
        )
        viewModel.activate()
        XCTAssertEqual(viewModel.records.count, 2)

        XCTAssertTrue(historyService.deleteRecord(withID: deletedID))

        XCTAssertEqual(viewModel.records.map(\.id), [keptID])
        XCTAssertEqual(viewModel.totalMatchingRecordCount, 1)
        viewModel.deactivate()
        await viewModel.waitForPendingWork()
    }

    @MainActor
    func testHistoryDiffCacheInvalidatesWhenRecordContentChanges() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryDiffCache")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        func addRecord(raw: String, final: String) throws -> TranscriptionRecord {
            let id = UUID()
            historyService.addRecord(
                id: id,
                rawText: raw,
                finalText: final,
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
            return try XCTUnwrap(historyService.record(withID: id))
        }
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )

        let short = try addRecord(raw: "hello world", final: "hello brave world")
        XCTAssertEqual(
            viewModel.diffPresentation(for: short),
            .segments([.unchanged("hello"), .added("brave"), .unchanged("world")])
        )
        historyService.updateRecord(short, finalText: "hello world again")
        XCTAssertEqual(
            viewModel.diffPresentation(for: short),
            .segments([.unchanged("hello"), .unchanged("world"), .added("again")])
        )

        let longText = (0..<600).map { "word\($0)" }.joined(separator: " ")
        XCTAssertGreaterThan(longText.utf8.count * 2, HistoryViewModel.inlineDiffInputLimit)
        let long = try addRecord(raw: longText, final: longText + " tail")
        XCTAssertNil(viewModel.diffPresentation(for: long))
        await viewModel.loadDiffPresentation(for: long)
        guard case .segments(let segments) = viewModel.diffPresentation(for: long) else {
            return XCTFail("Expected a cached background diff")
        }
        XCTAssertEqual(segments.last, .added("tail"))

        historyService.updateRecord(long, finalText: longText + " changed")
        XCTAssertNil(viewModel.diffPresentation(for: long))
        await viewModel.loadDiffPresentation(for: long)
        guard case .segments(let updatedSegments) = viewModel.diffPresentation(for: long) else {
            return XCTFail("Expected a recomputed background diff")
        }
        XCTAssertEqual(updatedSegments.last, .added("changed"))

        let wordCount = Int(Double(HistoryViewModel.maxDiffComparisonCells).squareRoot()) + 1
        let oversized = try addRecord(
            raw: (0..<wordCount).map { "a\($0)" }.joined(separator: " "),
            final: (0..<wordCount).map { "b\($0)" }.joined(separator: " ")
        )
        await viewModel.loadDiffPresentation(for: oversized)
        XCTAssertEqual(viewModel.diffPresentation(for: oversized), .tooLarge)
    }

    @MainActor
    func testHistoryViewModelRunsFilteredFullScansThroughBackgroundLoader() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryFilteredBackground")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<105 {
            historyService.addRecord(
                timestamp: baseDate.addingTimeInterval(Double(index)),
                rawText: "Notes \(index)",
                finalText: "Notes \(index)",
                appName: "Notes",
                appBundleIdentifier: "com.apple.Notes",
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        historyService.addRecord(
            rawText: "Mail",
            finalText: "Mail",
            appName: "Mail",
            appBundleIdentifier: "com.apple.mail",
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        let loader = ControlledHistoryPageLoader(historyService: historyService)
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            backgroundPageLoader: { await loader.load($0, offset: $1, limit: $2) }
        )
        viewModel.activate()
        XCTAssertTrue(loader.requests.isEmpty)

        viewModel.requestAppFilter("com.apple.Notes")
        await viewModel.waitForPendingWork()
        XCTAssertEqual(loader.requests.map(\.appBundleIdentifier), ["com.apple.Notes"])
        XCTAssertEqual(viewModel.records.count, 100)
        XCTAssertEqual(viewModel.totalMatchingRecordCount, 105)

        viewModel.loadMoreRecords()
        await viewModel.waitForPendingWork()
        XCTAssertEqual(loader.requests.count, 2)
        XCTAssertEqual(viewModel.records.count, 105)
        XCTAssertFalse(viewModel.hasMoreRecords)
        XCTAssertFalse(viewModel.isLoadingMore)
    }

    @MainActor
    func testHistoryViewModelDoesNotPageWhileReloadIsDeferredForUnsavedDraft() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryDeferredPaging")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let baseDate = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<125 {
            historyService.addRecord(
                timestamp: baseDate.addingTimeInterval(Double(index)),
                rawText: "Paged \(index)",
                finalText: "Paged \(index)",
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )
        viewModel.activate()
        let newestID = try XCTUnwrap(viewModel.records.first?.id)
        viewModel.requestRecordSelection([newestID])
        viewModel.editedText = "Edited but unsaved"

        // The sort change is deferred, so the list still holds the newest-first page.
        viewModel.requestSortOrder(.oldest)
        viewModel.loadMoreRecords()

        XCTAssertEqual(viewModel.records.count, 100)
        XCTAssertEqual(viewModel.records.first?.id, newestID)
        XCTAssertTrue(viewModel.hasMoreRecords)

        viewModel.discardEditing()
        await viewModel.waitForPendingWork()
        XCTAssertEqual(viewModel.records.first?.finalText, "Paged 0")
        viewModel.loadMoreRecords()
        XCTAssertEqual(viewModel.records.count, 125)
        XCTAssertFalse(viewModel.hasMoreRecords)
    }

    @MainActor
    func testBackgroundDomainScanStopsWhenCancelled() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryDomainCancel")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        historyService.addRecord(
            rawText: "Issue triage",
            finalText: "Issue triage",
            appName: "Safari",
            appBundleIdentifier: "com.apple.Safari",
            appURL: "https://github.com/TypeWhisper",
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        let domains = await historyService.uniqueDomainsInBackground()
        XCTAssertEqual(domains, ["github.com"])

        // The task is cancelled before it starts, so the cancellation reaches the detached
        // scan as soon as it is awaited, and the scan stops at its first record.
        let cancelledScan = Task { await historyService.uniqueDomainsInBackground() }
        cancelledScan.cancel()
        let cancelledDomains = await cancelledScan.value
        XCTAssertEqual(cancelledDomains, [])
    }

    @MainActor
    func testHistoryViewModelReloadsSearchDroppedForUnsavedDraftAfterDiscard() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryDeferredSearch")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let alphaID = UUID()
        for (id, text) in [(alphaID, "Alpha note"), (UUID(), "Beta note")] {
            historyService.addRecord(
                id: id,
                rawText: text,
                finalText: text,
                appName: nil,
                appBundleIdentifier: nil,
                durationSeconds: 1,
                language: "en",
                engineUsed: "test"
            )
        }
        let loader = ControlledHistoryPageLoader(historyService: historyService)
        loader.holdsRequests = true
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            backgroundPageLoader: { await loader.load($0, offset: $1, limit: $2) }
        )
        viewModel.activate()
        viewModel.requestRecordSelection([alphaID])

        let searched = loader.expectation(forRequestCount: 1, in: self)
        viewModel.searchQuery = "beta"
        await fulfillment(of: [searched], timeout: 5)
        viewModel.editedText = "Alpha note, edited"
        XCTAssertTrue(viewModel.isDirty)
        loader.releaseRequest(searchText: "beta")
        await viewModel.waitForPendingWork()
        XCTAssertEqual(viewModel.records.count, 2, "The search result is held back while the draft is dirty")

        loader.holdsRequests = false
        viewModel.discardEditing()
        await viewModel.waitForPendingWork()

        XCTAssertEqual(loader.requests.map(\.searchText), ["beta", "beta"])
        XCTAssertEqual(viewModel.records.map(\.finalText), ["Beta note"])
        XCTAssertEqual(viewModel.totalMatchingRecordCount, 1)
    }

    @MainActor
    func testHistoryDiffIgnoresSupersededAndCancelledComparisons() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "HistoryStaleDiff")
        defer { TestSupport.remove(appSupportDirectory) }
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let longText = (0..<600).map { "word\($0)" }.joined(separator: " ")
        let recordID = UUID()
        historyService.addRecord(
            id: recordID,
            rawText: longText,
            finalText: longText + " first",
            appName: nil,
            appBundleIdentifier: nil,
            durationSeconds: 1,
            language: "en",
            engineUsed: "test"
        )
        let record = try XCTUnwrap(historyService.record(withID: recordID))
        let loader = ControlledDiffPresentationLoader()
        let viewModel = HistoryViewModel(
            historyService: historyService,
            textDiffService: TextDiffService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory),
            diffPresentationLoader: { await loader.load(rawText: $0, finalText: $1) }
        )

        // The first comparison is still running when the record's text changes and a
        // second comparison starts. The older result arrives last and must not replace the newer one.
        let firstRequested = loader.expectation(forRequestCount: 1, in: self)
        let first = Task { await viewModel.loadDiffPresentation(for: record) }
        await fulfillment(of: [firstRequested], timeout: 5)
        historyService.updateRecord(record, finalText: longText + " second")
        let secondRequested = loader.expectation(forRequestCount: 2, in: self)
        let second = Task { await viewModel.loadDiffPresentation(for: record) }
        await fulfillment(of: [secondRequested], timeout: 5)

        loader.release(finalText: longText + " second")
        await second.value
        XCTAssertEqual(viewModel.diffPresentation(for: record), .segments([.added("second")]))
        loader.release(finalText: longText + " first")
        await first.value
        XCTAssertEqual(viewModel.diffPresentation(for: record), .segments([.added("second")]))

        // A comparison whose caller was cancelled is not cached, even if it still returns a result.
        historyService.updateRecord(record, finalText: longText + " third")
        let thirdRequested = loader.expectation(forRequestCount: 3, in: self)
        let third = Task { await viewModel.loadDiffPresentation(for: record) }
        await fulfillment(of: [thirdRequested], timeout: 5)
        third.cancel()
        loader.release(finalText: longText + " third")
        await third.value
        XCTAssertNil(viewModel.diffPresentation(for: record))
    }

    @MainActor
    func testBackgroundDiffForwardsCancellationToComparison() async {
        // Just below the comparison cap, so an uncancelled comparison would produce segments.
        let wordCount = 1_500
        XCTAssertLessThanOrEqual(wordCount * wordCount, HistoryViewModel.maxDiffComparisonCells)
        let rawText = (0..<wordCount).map { "a\($0)" }.joined(separator: " ")
        let finalText = (0..<wordCount).map { "b\($0)" }.joined(separator: " ")

        // The task is cancelled before it starts, so the cancellation reaches the detached
        // comparison as soon as it is awaited.
        let comparison = Task {
            await HistoryViewModel.computeDiffPresentationInBackground(rawText: rawText, finalText: finalText)
        }
        comparison.cancel()
        let result = await comparison.value
        XCTAssertNil(result)
    }
}

/// Stands in for the background search so tests control when each result arrives.
@MainActor
private final class ControlledHistoryPageLoader {
    private struct HeldRequest {
        let searchText: String
        let continuation: CheckedContinuation<Void, Never>
    }

    var holdsRequests = false
    private(set) var requests: [HistoryQuery] = []
    private let historyService: HistoryService
    private var heldRequests: [HeldRequest] = []
    private var requestExpectation: (count: Int, expectation: XCTestExpectation)?

    init(historyService: HistoryService) {
        self.historyService = historyService
    }

    func load(_ query: HistoryQuery, offset: Int, limit: Int) async -> HistoryPage? {
        requests.append(query)
        if let pending = requestExpectation, requests.count >= pending.count {
            requestExpectation = nil
            pending.expectation.fulfill()
        }
        if holdsRequests {
            await withCheckedContinuation { continuation in
                heldRequests.append(HeldRequest(searchText: query.searchText, continuation: continuation))
            }
        }
        return historyService.fetchPage(query: query, offset: offset, limit: limit)
    }

    func expectation(forRequestCount count: Int, in testCase: XCTestCase) -> XCTestExpectation {
        let expectation = testCase.expectation(description: "History page request \(count)")
        if requests.count >= count {
            expectation.fulfill()
        } else {
            requestExpectation = (count, expectation)
        }
        return expectation
    }

    func releaseRequest(searchText: String) {
        guard let index = heldRequests.firstIndex(where: { $0.searchText == searchText }) else {
            return XCTFail("No held history request for \(searchText)")
        }
        heldRequests.remove(at: index).continuation.resume()
    }
}

/// Stands in for the background diff so tests control when each comparison finishes.
/// Each result names the last word of the compared final text.
@MainActor
private final class ControlledDiffPresentationLoader {
    private struct HeldRequest {
        let finalText: String
        let continuation: CheckedContinuation<Void, Never>
    }

    private(set) var requestCount = 0
    private var heldRequests: [HeldRequest] = []
    private var requestExpectation: (count: Int, expectation: XCTestExpectation)?

    func load(rawText: String, finalText: String) async -> HistoryDiffPresentation? {
        requestCount += 1
        if let pending = requestExpectation, requestCount >= pending.count {
            requestExpectation = nil
            pending.expectation.fulfill()
        }
        await withCheckedContinuation { continuation in
            heldRequests.append(HeldRequest(finalText: finalText, continuation: continuation))
        }
        let lastWord = finalText.split(separator: " ").last.map(String.init) ?? ""
        return .segments([.added(lastWord)])
    }

    func expectation(forRequestCount count: Int, in testCase: XCTestCase) -> XCTestExpectation {
        let expectation = testCase.expectation(description: "Diff request \(count)")
        if requestCount >= count {
            expectation.fulfill()
        } else {
            requestExpectation = (count, expectation)
        }
        return expectation
    }

    func release(finalText: String) {
        guard let index = heldRequests.firstIndex(where: { $0.finalText == finalText }) else {
            return XCTFail("No held diff request for \(finalText)")
        }
        heldRequests.remove(at: index).continuation.resume()
    }
}

/// The words VoiceOver reads for a History row follow the app language, also in their units.
final class HistoryAccessibilityTextTests: XCTestCase {
    func testDurationAndRelativeTimeUseTheAppLanguage() {
        let key = UserDefaultsKeys.preferredAppLanguage
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        UserDefaults.standard.set("de", forKey: key)

        XCTAssertEqual(HistoryAccessibilityText.locale.identifier, "de")
        let duration = HistoryAccessibilityText.duration(65)
        XCTAssertTrue(duration.hasPrefix("Dauer "), duration)
        XCTAssertTrue(duration.contains("Minute"), duration)
        XCTAssertTrue(duration.contains("Sekunden"), duration)
        let relative = HistoryAccessibilityText.relativeTime(Date().addingTimeInterval(-2 * 3_600))
        XCTAssertTrue(relative.contains("Stunden"), relative)
    }
}
