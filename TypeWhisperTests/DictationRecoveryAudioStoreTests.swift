import AVFoundation
import Foundation
import os
import XCTest
@testable import TypeWhisper

final class DictationRecoveryAudioStoreTests: XCTestCase {
    func testSuccessfulRetryBufferKeepsWholeAudioAndOnlyLastThreeWithoutEvictingFailures() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        store.startNewRecording()
        store.append([0.2])
        let failure = try XCTUnwrap(store.preserveActiveRecording())
        var successes: [URL] = []
        for _ in 0..<5 {
            store.startNewRecording()
            store.append([0.1, 0.2, 0.3])
            let result = store.preserveActiveRecordingResult(successful: true)
            let url = try XCTUnwrap(result.newlyPreservedURL)
            XCTAssertTrue(DictationRecoveryAudioStore.isRecentSuccessfulRecording(url))
            XCTAssertEqual(readUInt32(try Data(contentsOf: url), at: 40), 6)
            successes.append(url)
        }
        XCTAssertEqual(Set(store.recoveryURLs), Set([failure] + successes.suffix(3)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: successes[0].path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: successes[1].path))
    }

    func testRecordingStartedInBackgroundKeepsTheAudioAppendedRightAfterwards() throws {
        let store = DictationRecoveryAudioStore(directory: makeTemporaryDirectory(), compressor: nil)
        let reportedURLs = OSAllocatedUnfairLock(initialState: [[URL]]())
        store.startNewRecordingInBackground { urls in reportedURLs.withLock { $0.append(urls) } }
        store.append([0.1, 0.2, 0.3])

        let recovery = try XCTUnwrap(store.preserveActiveRecording())

        XCTAssertEqual(readUInt32(try Data(contentsOf: recovery), at: 40), 6)
        XCTAssertEqual(reportedURLs.withLock { $0 }, [[]])
    }

    func testSuccessfulRetryBufferExpiresAfterOneDayEvenWithNeverRetention() throws {
        let directory = makeTemporaryDirectory()
        let now = Date()
        let old = now.addingTimeInterval(-24 * 60 * 60 - 1)
        let expired = try makeRecoveryFile(in: directory, named: "recent-dictation-20260921-120000-000-0001.wav", modifiedAt: old)
        let boundary = try makeRecoveryFile(in: directory, named: "recent-dictation-20260921-120000-000-0002.wav", modifiedAt: now.addingTimeInterval(-24 * 60 * 60))
        let failure = try makeRecoveryFile(in: directory, named: "dictation-recovery-20260921-120000-000-0003.wav", modifiedAt: old)
        let store = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .never, now: { now })
        XCTAssertEqual(Set(store.recoveryURLs), Set([boundary, failure]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
    }

    func testSuccessfulRetryBufferRemainsBoundedAfterRestartAndCanBeDeleted() throws {
        let directory = makeTemporaryDirectory()
        let now = Date()
        for index in 1...5 {
            _ = try makeRecoveryFile(in: directory, named: "recent-dictation-20260921-120000-000-000\(index).wav", modifiedAt: now.addingTimeInterval(Double(index - 5)))
        }
        let store = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .never)
        XCTAssertEqual(store.recoveryURLs.count, 3)
        let selected = try XCTUnwrap(store.latestRecoveryURL)
        store.discardRecovery(at: selected)
        XCTAssertEqual(store.recoveryURLs.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
        store.discardAllRecoveries()
        XCTAssertTrue(store.recoveryURLs.isEmpty)
    }

    func testImmediatelyDisablesSuccessfulRetryBufferAndDeletesExistingSuccesses() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)
        store.startNewRecording()
        store.append([0.1])
        let saved = try XCTUnwrap(store.preserveActiveRecordingResult(successful: true).newlyPreservedURL)
        XCTAssertTrue(store.updateRetentionPolicy(.immediately).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.path))
        store.startNewRecording()
        store.append([0.1])
        XCTAssertNil(store.preserveActiveRecordingResult(successful: true).newlyPreservedURL)
        XCTAssertTrue(try fileNames(in: directory).isEmpty)
    }

    func testCancelledRecordingDoesNotReplaceSuccessfulRetryBuffer() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)
        store.startNewRecording()
        store.append([0.1])
        let saved = try XCTUnwrap(store.preserveActiveRecordingResult(successful: true).newlyPreservedURL)
        store.startNewRecording()
        store.append([0.2])
        store.discardActiveRecording()
        XCTAssertEqual(store.recoveryURLs, [saved])
        XCTAssertNil(store.preserveActiveRecordingResult(successful: true).newlyPreservedURL)
    }

    func testBackgroundPreservationRunsBeforeTheNextRecordingStarts() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        store.startNewRecording()
        store.append([0.1, 0.2, 0.3])
        let preserved = expectation(description: "background preservation finished")

        store.preserveActiveRecordingResultInBackground(successful: true) { result, urls in
            XCTAssertNotNil(result.newlyPreservedURL)
            XCTAssertEqual(urls.count, 1)
            preserved.fulfill()
        }
        // Requested afterwards, so it must not replace the finished recording first.
        store.startNewRecording()
        wait(for: [preserved], timeout: 1)

        let url = try XCTUnwrap(store.recoveryURLs.first)
        XCTAssertEqual(store.recoveryURLs.count, 1)
        XCTAssertTrue(DictationRecoveryAudioStore.isRecentSuccessfulRecording(url))
        XCTAssertEqual(readUInt32(try Data(contentsOf: url), at: 40), 6)
    }

    func testWaitForPendingOperationsFinalizesQueuedBackgroundPreservation() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        store.startNewRecording()
        store.append([0.1, 0.2, 0.3])
        let completionURLs = OSAllocatedUnfairLock<[URL]?>(initialState: nil)

        store.preserveActiveRecordingResultInBackground(successful: true) { _, urls in
            completionURLs.withLock { $0 = urls }
        }
        store.waitForPendingOperations()

        // Checked without going through the store queue, as after the app terminated.
        let urls = completionURLs.withLock { $0 }
        let preservedURL = try XCTUnwrap(urls?.first)
        XCTAssertEqual(urls?.count, 1)
        XCTAssertEqual(try fileNames(in: directory), [preservedURL.lastPathComponent])
        XCTAssertTrue(DictationRecoveryAudioStore.isRecentSuccessfulRecording(preservedURL))
        XCTAssertEqual(readUInt32(try Data(contentsOf: preservedURL), at: 40), 6)
    }

    func testPreserveWritesWavWithExpectedHeaderAndSamples() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        let samples: [Float] = [0, 0.5, -0.5]

        store.startNewRecording()
        store.append(samples)
        let url = try XCTUnwrap(store.preserveActiveRecording())

        let data = try Data(contentsOf: url)
        XCTAssertEqual(String(data: data[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: data[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: data[36..<40], encoding: .ascii), "data")
        XCTAssertEqual(readUInt32(data, at: 4), UInt32(36 + samples.count * 2))
        XCTAssertEqual(readUInt32(data, at: 40), UInt32(samples.count * 2))
        XCTAssertEqual(readInt16(data, at: 44), 0)
        XCTAssertEqual(readInt16(data, at: 46), 16_383)
        XCTAssertEqual(readInt16(data, at: 48), -16_383)
        XCTAssertEqual(store.latestRecoveryURL, url)
        XCTAssertEqual(store.recoveryURLs, [url])
    }

    func testPreserveCompressesRecordingToReadableM4A() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)
        let sampleCount = 16_000 * 30
        let samples = (0..<sampleCount).map { sin(Float($0) * 0.05) * 0.5 }

        store.startNewRecording()
        store.append(samples)
        let url = try XCTUnwrap(store.preserveActiveRecordingResult(successful: true).newlyPreservedURL)

        XCTAssertEqual(url.pathExtension, "m4a")
        XCTAssertTrue(DictationRecoveryAudioStore.isRecentSuccessfulRecording(url))
        XCTAssertEqual(try fileNames(in: directory), [url.lastPathComponent])
        XCTAssertEqual(store.recoveryURLs, [url])

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertLessThanOrEqual(abs(file.length - AVAudioFramePosition(sampleCount)), 4_096)

        let size = try XCTUnwrap(
            try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        ).intValue
        XCTAssertLessThan(size, (44 + sampleCount * 2) / 4)
    }

    func testPreserveKeepsWavWhenCompressionFails() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: { _, destinationURL in
            try Data([1, 2, 3]).write(to: destinationURL)
            throw DictationRecoveryAudioCompressorError.lengthMismatch
        })

        store.startNewRecording()
        store.append([0.25])
        let url = try XCTUnwrap(store.preserveActiveRecording())

        XCTAssertEqual(url.pathExtension, "wav")
        XCTAssertEqual(try Data(contentsOf: url), legacyRecoveryWavData(for: [0.25]))
        XCTAssertEqual(try fileNames(in: directory), [url.lastPathComponent])
    }

    func testStoredWavAndM4ARecoveriesAreBothListedAndExpired() throws {
        let directory = makeTemporaryDirectory()
        let now = Date()
        let old = now.addingTimeInterval(-8 * 24 * 60 * 60)
        let wav = try makeRecoveryFile(in: directory, named: "dictation-recovery-20260921-120000-000-0001.wav", modifiedAt: now.addingTimeInterval(-2))
        let m4a = try makeRecoveryFile(in: directory, named: "dictation-recovery-20260921-120000-000-0002.m4a", modifiedAt: now.addingTimeInterval(-1))
        let expired = try makeRecoveryFile(in: directory, named: "dictation-recovery-20260921-120000-000-0003.m4a", modifiedAt: old)
        _ = try makeRecoveryFile(in: directory, named: "active-dictation-recovery.partial.m4a", modifiedAt: now)

        let store = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .sevenDays, now: { now })

        XCTAssertEqual(store.recoveryURLs.map(\.lastPathComponent), [m4a.lastPathComponent, wav.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertEqual(Set(try fileNames(in: directory)), [m4a.lastPathComponent, wav.lastPathComponent])
    }

    func testPreserveKeepsMultipleTimestampedRecoveries() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)

        store.startNewRecording()
        store.append([0.1])
        let first = try XCTUnwrap(store.preserveActiveRecording())

        store.startNewRecording()
        store.append([0.2])
        let second = try XCTUnwrap(store.preserveActiveRecording())

        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.lastPathComponent.hasPrefix("dictation-recovery-"))
        XCTAssertTrue(second.lastPathComponent.hasPrefix("dictation-recovery-"))
        XCTAssertEqual(Set(store.recoveryURLs), Set([first, second]))
        XCTAssertEqual(store.latestRecoveryURL, second)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testPreserveDeletesEmptyRecordingWithoutDeletingExistingRecoveries() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)

        store.startNewRecording()
        store.append([0.1])
        let existingRecovery = try XCTUnwrap(store.preserveActiveRecording())

        store.startNewRecording()

        XCTAssertEqual(store.preserveActiveRecording(), existingRecovery)
        XCTAssertEqual(store.latestRecoveryURL, existingRecovery)
        XCTAssertEqual(store.recoveryURLs, [existingRecovery])
        XCTAssertTrue(try fileNames(in: directory).contains(existingRecovery.lastPathComponent))
    }

    func testPreservationResultOnlyMarksANewlyCreatedRecovery() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)

        store.startNewRecording()
        store.append([0.1])
        let firstResult = store.preserveActiveRecordingResult()
        let existingRecovery = try XCTUnwrap(firstResult.newlyPreservedURL)

        XCTAssertEqual(firstResult.latestRecoveryURL, existingRecovery)

        let noActiveRecordingResult = store.preserveActiveRecordingResult()

        XCTAssertEqual(noActiveRecordingResult.latestRecoveryURL, existingRecovery)
        XCTAssertNil(noActiveRecordingResult.newlyPreservedURL)

        store.startNewRecording()
        let emptyRecordingResult = store.preserveActiveRecordingResult()

        XCTAssertEqual(emptyRecordingResult.latestRecoveryURL, existingRecovery)
        XCTAssertNil(emptyRecordingResult.newlyPreservedURL)
    }

    func testDiscardActiveKeepsStoredRecoveriesAndDiscardRecoveryDeletesSelectedFile() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)

        store.startNewRecording()
        store.append([0.1])
        let first = try XCTUnwrap(store.preserveActiveRecording())

        store.startNewRecording()
        store.append([0.2])
        store.discardActiveRecording()

        XCTAssertEqual(store.recoveryURLs, [first])
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))

        store.startNewRecording()
        store.append([0.3])
        let second = try XCTUnwrap(store.preserveActiveRecording())
        XCTAssertEqual(Set(store.recoveryURLs), Set([first, second]))

        store.discardRecovery(at: second)

        XCTAssertEqual(store.recoveryURLs, [first])
        XCTAssertEqual(store.latestRecoveryURL, first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testDiscardAllRecoveriesDeletesStoredFiles() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory)

        store.startNewRecording()
        store.append([0.1])
        _ = try XCTUnwrap(store.preserveActiveRecording())
        store.startNewRecording()
        store.append([0.2])
        _ = try XCTUnwrap(store.preserveActiveRecording())

        store.discardAllRecoveries()

        XCTAssertNil(store.latestRecoveryURL)
        XCTAssertTrue(store.recoveryURLs.isEmpty)
        XCTAssertTrue(try fileNames(in: directory).isEmpty)
    }

    func testDiscardRecoveryIgnoresMatchingFileOutsideRecoveryDirectory() throws {
        let directory = makeTemporaryDirectory()
        let outsideDirectory = makeTemporaryDirectory()
        let outsideURL = outsideDirectory
            .appendingPathComponent("dictation-recovery-20330518-033320-000-0001")
            .appendingPathExtension("wav")
        FileManager.default.createFile(atPath: outsideURL.path, contents: Data([1, 2, 3]))

        let store = DictationRecoveryAudioStore(directory: directory)

        store.discardRecovery(at: outsideURL)

        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideURL.path))
    }

    func testRetentionPolicyDefaultsToThirtyDaysForMissingOrUnknownValues() throws {
        let suiteName = "DictationRecoveryRetentionPolicyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(DictationRecoveryRetentionPolicy.load(from: defaults), .thirtyDays)

        defaults.set(999, forKey: UserDefaultsKeys.dictationRecoveryRetentionDays)
        XCTAssertEqual(DictationRecoveryRetentionPolicy.load(from: defaults), .thirtyDays)

        for policy in DictationRecoveryRetentionPolicy.allCases {
            defaults.set(policy.rawValue, forKey: UserDefaultsKeys.dictationRecoveryRetentionDays)
            XCTAssertEqual(DictationRecoveryRetentionPolicy.load(from: defaults), policy)
        }
    }

    func testAllFiniteRetentionPoliciesRemoveOnlyExpiredRecoveries() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let policies: [DictationRecoveryRetentionPolicy] = [
            .oneDay,
            .sevenDays,
            .thirtyDays,
            .sixtyDays,
            .ninetyDays,
            .oneHundredEightyDays,
        ]

        for policy in policies {
            let retentionDays = try XCTUnwrap(policy.retentionDays)
            let directory = makeTemporaryDirectory()
            let expiredURL = try makeRecoveryFile(
                in: directory,
                named: "dictation-recovery-20330518-033320-000-0001.wav",
                modifiedAt: Calendar.current.date(byAdding: .day, value: -(retentionDays + 1), to: now)!
            )
            let retainedURL = try makeRecoveryFile(
                in: directory,
                named: "dictation-recovery-20330518-033320-000-0002.wav",
                modifiedAt: Calendar.current.date(byAdding: .day, value: -(retentionDays - 1), to: now)!
            )
            let boundaryURL = try makeRecoveryFile(
                in: directory,
                named: "dictation-recovery-20330518-033320-000-0003.wav",
                modifiedAt: Calendar.current.date(byAdding: .day, value: -retentionDays, to: now)!
            )

            let store = DictationRecoveryAudioStore(
                directory: directory,
                retentionPolicy: policy,
                now: { now }
            )

            XCTAssertFalse(FileManager.default.fileExists(atPath: expiredURL.path), "\(policy)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: retainedURL.path), "\(policy)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: boundaryURL.path), "\(policy)")
            XCTAssertEqual(store.recoveryURLs, [retainedURL, boundaryURL], "\(policy)")
        }
    }

    func testThirtyDayRetentionRemovesExpiredLegacyFileAndPreservesUnrelatedFile() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let directory = makeTemporaryDirectory()
        let oldDate = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -31, to: now))
        let recentDate = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -29, to: now))
        let expiredRecoveryURL = try makeRecoveryFile(
            in: directory,
            named: "dictation-recovery-20330518-033320-000-0001.wav",
            modifiedAt: oldDate
        )
        let legacyRecoveryURL = try makeRecoveryFile(
            in: directory,
            named: "last-dictation-recovery.wav",
            modifiedAt: oldDate
        )
        let recentRecoveryURL = try makeRecoveryFile(
            in: directory,
            named: "dictation-recovery-20330518-033320-000-0002.wav",
            modifiedAt: recentDate
        )
        let similarlyNamedURL = try makeRecoveryFile(
            in: directory,
            named: "dictation-recovery-not-a-canonical-name.wav",
            modifiedAt: oldDate
        )
        let unrelatedURL = try makeRecoveryFile(
            in: directory,
            named: "unrelated.wav",
            modifiedAt: oldDate
        )

        let store = DictationRecoveryAudioStore(
            directory: directory,
            retentionPolicy: .thirtyDays,
            now: { now }
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredRecoveryURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyRecoveryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recentRecoveryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: similarlyNamedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedURL.path))
        XCTAssertEqual(store.recoveryURLs, [recentRecoveryURL])
    }

    func testNeverRetentionPreservesOldRecovery() throws {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let directory = makeTemporaryDirectory()
        let oldDate = try XCTUnwrap(Calendar.current.date(byAdding: .day, value: -365, to: now))
        let oldRecoveryURL = try makeRecoveryFile(
            in: directory,
            named: "dictation-recovery-20330518-033320-000-0001.wav",
            modifiedAt: oldDate
        )

        let store = DictationRecoveryAudioStore(
            directory: directory,
            retentionPolicy: .never,
            now: { now }
        )

        XCTAssertEqual(store.recoveryURLs, [oldRecoveryURL])
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldRecoveryURL.path))
    }

    func testImmediatelyDeletesStoredAndActiveRecoveriesAndPreventsNewFiles() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .never)
        store.startNewRecording()
        store.append([0.1])
        _ = try XCTUnwrap(store.preserveActiveRecording())
        store.startNewRecording()
        store.append([0.2])

        XCTAssertTrue(try fileNames(in: directory).contains { $0.hasSuffix(".wav") })

        XCTAssertTrue(store.updateRetentionPolicy(.immediately).isEmpty)
        XCTAssertTrue(try fileNames(in: directory).isEmpty)

        store.startNewRecording()
        store.append([0.3])

        XCTAssertNil(store.preserveActiveRecording())
        XCTAssertTrue(store.recoveryURLs.isEmpty)
        XCTAssertTrue(try fileNames(in: directory).isEmpty)
    }

    func testInitializationRemovesStaleActiveFileWithoutDeletingUnrelatedFiles() throws {
        let directory = makeTemporaryDirectory()
        let activeURL = try makeRecoveryFile(
            in: directory,
            named: "active-dictation-recovery.wav",
            modifiedAt: Date()
        )
        let unrelatedURL = try makeRecoveryFile(
            in: directory,
            named: "notes.txt",
            modifiedAt: Date()
        )

        _ = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .never)

        XCTAssertFalse(FileManager.default.fileExists(atPath: activeURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedURL.path))
    }

    func testRetentionProtectsForeignDirectoriesAndSymlinksWithRecoveryNames() throws {
        let directory = makeTemporaryDirectory()
        let outsideDirectory = makeTemporaryDirectory()
        let outsideURL = outsideDirectory.appendingPathComponent("voice.wav")
        try Data([9, 8, 7]).write(to: outsideURL)

        let canonicalNamedDirectory = directory.appendingPathComponent(
            "dictation-recovery-20330518-033320-000-0001.wav",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: canonicalNamedDirectory, withIntermediateDirectories: false)
        let nestedURL = canonicalNamedDirectory.appendingPathComponent("keep.txt")
        try Data([1]).write(to: nestedURL)

        let canonicalNamedSymlink = directory.appendingPathComponent(
            "dictation-recovery-20330518-033320-000-0002.wav"
        )
        try FileManager.default.createSymbolicLink(at: canonicalNamedSymlink, withDestinationURL: outsideURL)
        let activeSymlink = directory.appendingPathComponent("active-dictation-recovery.wav")
        try FileManager.default.createSymbolicLink(at: activeSymlink, withDestinationURL: outsideURL)

        let store = DictationRecoveryAudioStore(directory: directory, retentionPolicy: .immediately)
        store.startNewRecording()
        store.append([0.5])

        XCTAssertNil(store.preserveActiveRecording())
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: canonicalNamedSymlink.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeSymlink.path))
        XCTAssertEqual(try Data(contentsOf: outsideURL), Data([9, 8, 7]))
    }

    @MainActor
    func testRecoverLastRecordingNavigatesToRecoveryWithoutQueueOrPicker() throws {
        let appSupportDirectory = makeTemporaryDirectory()
        let recoveryDirectory = appSupportDirectory.appendingPathComponent("dictation-recovery", isDirectory: true)
        let store = DictationRecoveryAudioStore(directory: recoveryDirectory)
        store.startNewRecording()
        store.append([0.1, -0.1])
        _ = try XCTUnwrap(store.preserveActiveRecording())

        let previousFileTranscriptionViewModel = FileTranscriptionViewModel._shared
        let previousSettingsNavigationCoordinator = SettingsNavigationCoordinator.shared
        addTeardownBlock {
            FileTranscriptionViewModel._shared = previousFileTranscriptionViewModel
            SettingsNavigationCoordinator.shared = previousSettingsNavigationCoordinator
        }

        let modelManager = ModelManagerService()
        let fileTranscriptionViewModel = FileTranscriptionViewModel(
            modelManager: modelManager,
            audioFileService: AudioFileService(),
            dictionaryService: DictionaryService(appSupportDirectory: appSupportDirectory)
        )
        FileTranscriptionViewModel._shared = fileTranscriptionViewModel
        let navigationCoordinator = SettingsNavigationCoordinator()
        SettingsNavigationCoordinator.shared = navigationCoordinator

        let dictationViewModel = makeDictationViewModel(
            appSupportDirectory: appSupportDirectory,
            modelManager: modelManager,
            audioRecordingService: AudioRecordingService(recoveryAudioStore: store)
        )

        dictationViewModel.recoverLastRecording(openSettingsWindow: false)

        XCTAssertTrue(fileTranscriptionViewModel.files.isEmpty)
        XCTAssertEqual(navigationCoordinator.request?.tab, .dictationRecovery)
        XCTAssertFalse(fileTranscriptionViewModel.showFilePickerFromMenu)
    }

    func testBatchedAppendsPreserveByteIdenticalWav() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        let chunks = makeRecoveryTestChunks(
            totalSampleCount: DictationRecoveryAudioStore.writeBatchSampleCount * 3 + 1_234
        )

        store.startNewRecording()
        for chunk in chunks {
            store.append(chunk)
        }
        let url = try XCTUnwrap(store.preserveActiveRecording())

        let samples = chunks.flatMap { $0 }
        XCTAssertEqual(try Data(contentsOf: url), legacyRecoveryWavData(for: samples))
    }

    func testAppendsAreBatchedAndRemainderIsFlushedOnPreserve() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)
        let activeURL = directory.appendingPathComponent("active-dictation-recovery.wav")
        let batch = DictationRecoveryAudioStore.writeBatchSampleCount
        let chunks = makeRecoveryTestChunks(totalSampleCount: batch + 3_000, chunkSize: 1_000)

        store.startNewRecording()
        for chunk in chunks {
            store.append(chunk)
        }
        // `recoveryURLs` runs on the store queue, so every queued append has finished.
        _ = store.recoveryURLs

        // One write for the first full batch; the rest is still pending in memory.
        let flushedSampleCount = ((batch + 999) / 1_000) * 1_000
        let activeSize = try XCTUnwrap(
            try FileManager.default.attributesOfItem(atPath: activeURL.path)[.size] as? NSNumber
        ).intValue
        XCTAssertEqual(activeSize, 44 + flushedSampleCount * 2)

        let url = try XCTUnwrap(store.preserveActiveRecording())
        XCTAssertEqual(try Data(contentsOf: url), legacyRecoveryWavData(for: chunks.flatMap { $0 }))
    }

    func testDiscardDropsPendingBatchBeforeNextRecording() throws {
        let directory = makeTemporaryDirectory()
        let store = DictationRecoveryAudioStore(directory: directory, compressor: nil)

        store.startNewRecording()
        store.append([0.9, -0.9, 0.3])
        store.discardActiveRecording()
        store.startNewRecording()
        store.append([0.25])
        let url = try XCTUnwrap(store.preserveActiveRecording())

        XCTAssertEqual(try Data(contentsOf: url), legacyRecoveryWavData(for: [0.25]))
    }

    private func makeTemporaryDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DictationRecoveryAudioStoreTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    private func fileNames(in directory: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
    }

    private func makeRecoveryFile(in directory: URL, named name: String, modifiedAt date: Date) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return url
    }

    /// Deterministic samples covering clipping, both signs, zero, and tiny values.
    private func makeRecoveryTestChunks(totalSampleCount: Int, chunkSize: Int? = nil) -> [[Float]] {
        let samples = (0..<totalSampleCount).map { index -> Float in
            switch index % 7 {
            case 0: return 0
            case 1: return 1.5
            case 2: return -1.5
            case 3: return 1e-6
            default: return sin(Float(index) * 0.013) * 0.97
            }
        }
        var chunks: [[Float]] = []
        var start = 0
        var chunkIndex = 0
        while start < samples.count {
            let size = chunkSize ?? [171, 512, 1, 3_333, 160][chunkIndex % 5]
            let end = min(start + size, samples.count)
            chunks.append(Array(samples[start..<end]))
            start = end
            chunkIndex += 1
        }
        return chunks
    }

    /// The WAV bytes the store produced before writes were batched.
    private func legacyRecoveryWavData(for samples: [Float]) -> Data {
        func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }

        let dataByteCount = UInt32(samples.count * 2)
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        appendLittleEndian(UInt32(36) + dataByteCount, to: &data)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLittleEndian(UInt32(16), to: &data)
        appendLittleEndian(UInt16(1), to: &data)
        appendLittleEndian(UInt16(1), to: &data)
        appendLittleEndian(UInt32(16_000), to: &data)
        appendLittleEndian(UInt32(32_000), to: &data)
        appendLittleEndian(UInt16(2), to: &data)
        appendLittleEndian(UInt16(16), to: &data)
        data.append(contentsOf: "data".utf8)
        appendLittleEndian(dataByteCount, to: &data)
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            appendLittleEndian(Int16(clamped * Float(Int16.max)), to: &data)
        }
        return data
    }

    private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data[offset..<(offset + 4)].reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private func readInt16(_ data: Data, at offset: Int) -> Int16 {
        let value = data[offset..<(offset + 2)].reversed().reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        return Int16(bitPattern: value)
    }

    @MainActor
    private func makeDictationViewModel(
        appSupportDirectory: URL,
        modelManager: ModelManagerService,
        audioRecordingService: AudioRecordingService
    ) -> DictationViewModel {
        // Unit tests must start from the documented defaults (preview enabled,
        // preview engine = match dictation engine); the test host app's persisted
        // preferences would otherwise leak in. `DictationViewModel` reads both keys
        // synchronously in its initializer, so restoring on exit keeps the isolation
        // while leaving a developer's real preferences untouched.
        let livePreviewEngineKey = UserDefaultsKeys.livePreviewEngineId
        let previewEnabledKey = UserDefaultsKeys.indicatorTranscriptPreviewEnabled
        let recoveryRetentionKey = UserDefaultsKeys.dictationRecoveryRetentionDays
        let originalLivePreviewEngine = UserDefaults.standard.object(forKey: livePreviewEngineKey)
        let originalPreviewEnabled = UserDefaults.standard.object(forKey: previewEnabledKey)
        let originalRecoveryRetention = UserDefaults.standard.object(forKey: recoveryRetentionKey)
        UserDefaults.standard.removeObject(forKey: livePreviewEngineKey)
        UserDefaults.standard.removeObject(forKey: previewEnabledKey)
        UserDefaults.standard.removeObject(forKey: recoveryRetentionKey)
        defer {
            if let originalLivePreviewEngine {
                UserDefaults.standard.set(originalLivePreviewEngine, forKey: livePreviewEngineKey)
            } else {
                UserDefaults.standard.removeObject(forKey: livePreviewEngineKey)
            }
            if let originalPreviewEnabled {
                UserDefaults.standard.set(originalPreviewEnabled, forKey: previewEnabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: previewEnabledKey)
            }
            if let originalRecoveryRetention {
                UserDefaults.standard.set(originalRecoveryRetention, forKey: recoveryRetentionKey)
            } else {
                UserDefaults.standard.removeObject(forKey: recoveryRetentionKey)
            }
        }
        let textInsertionService = TextInsertionService()
        let hotkeyService = HotkeyService()
        let historyService = HistoryService(appSupportDirectory: appSupportDirectory)
        let recentTranscriptionStore = RecentTranscriptionStore()
        let profileService = ProfileService(appSupportDirectory: appSupportDirectory)
        let workflowService = WorkflowService(appSupportDirectory: appSupportDirectory)
        let dictionaryService = DictionaryService(appSupportDirectory: appSupportDirectory)
        let snippetService = SnippetService(appSupportDirectory: appSupportDirectory)
        let promptActionService = PromptActionService(appSupportDirectory: appSupportDirectory)
        let promptProcessingService = PromptProcessingService()
        let punctuationProfileStore = DictationPunctuationProfileStore(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            storageKey: UUID().uuidString
        )
        let punctuationRulesLoader = PunctuationRulesLoader()

        return DictationViewModel(
            audioRecordingService: audioRecordingService,
            textInsertionService: textInsertionService,
            hotkeyService: hotkeyService,
            modelManager: modelManager,
            settingsViewModel: SettingsViewModel(modelManager: modelManager),
            historyService: historyService,
            recentTranscriptionStore: recentTranscriptionStore,
            profileService: profileService,
            workflowService: workflowService,
            translationService: nil,
            audioDuckingService: AudioDuckingService(),
            dictionaryService: dictionaryService,
            snippetService: snippetService,
            soundService: SoundService(),
            audioDeviceService: AudioDeviceService(
                initialInputDevices: [],
                monitorDeviceChanges: false,
                probeCompatibilities: false
            ),
            promptActionService: promptActionService,
            promptProcessingService: promptProcessingService,
            appFormatterService: AppFormatterService(),
            punctuationStrategyResolver: PunctuationStrategyResolver(profileStore: punctuationProfileStore),
            speechPunctuationService: SpeechPunctuationService(rulesLoader: punctuationRulesLoader),
            speechFeedbackService: SpeechFeedbackService(),
            accessibilityAnnouncementService: AccessibilityAnnouncementService(),
            errorLogService: ErrorLogService(appSupportDirectory: appSupportDirectory),
            mediaPlaybackService: MediaPlaybackService(startListening: false)
        )
    }
}

/// Recovery errors are announced per recording, so a second recording that fails with
/// the same message as another one is still heard.
@MainActor
final class DictationRecoveryErrorAnnouncementTests: XCTestCase {
    func testNewErrorsAreComparedPerRecording() {
        let failed = "No speech recognized"

        XCTAssertEqual(DictationRecoveryView.newRecoveryErrors(previous: [:], current: ["a": failed]), [failed])
        XCTAssertEqual(
            DictationRecoveryView.newRecoveryErrors(previous: ["a": failed], current: ["a": failed, "b": failed]),
            [failed],
            "The second recording's identical error is new"
        )
        XCTAssertTrue(
            DictationRecoveryView.newRecoveryErrors(previous: ["a": failed], current: ["a": failed]).isEmpty,
            "An error that stays is not repeated"
        )
        XCTAssertEqual(
            DictationRecoveryView.newRecoveryErrors(previous: ["a": failed], current: ["a": "Engine unavailable"]),
            ["Engine unavailable"]
        )

        // Two recordings failing together with the same message are one announcement
        // that names how many failed, so the duplicate filter cannot drop the second.
        let together = DictationRecoveryView.newRecoveryErrors(
            previous: [:],
            current: ["a": failed, "b": failed, "c": "Engine unavailable"]
        )
        XCTAssertEqual(together.count, 2)
        XCTAssertTrue(together[0].hasPrefix(failed), together[0])
        XCTAssertTrue(together[0].contains("2"), together[0])
        XCTAssertEqual(together[1], "Engine unavailable")
    }
}
