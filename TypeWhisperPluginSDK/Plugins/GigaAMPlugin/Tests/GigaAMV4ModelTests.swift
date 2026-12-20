import AVFoundation
import Foundation
import HuggingFace
import os
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest
@testable import GigaAMPlugin

final class GigaAMV4ModelTests: XCTestCase {
    private static let v4 = "gigaam-v4-rnnt"
    private static let encoder = "v4_rnnt_encoder.int8.onnx"
    private static let vocabulary = "v4_rnnt_e2e_vocab.txt"
    private static let fileNames = [encoder, "v4_rnnt_advance.onnx", vocabulary]

    func testTruncatedSnapshotIsNotAdvertisedAndPassiveRestoreNeverTransfers() async throws {
        let fixture = try Fixture(truncating: Self.encoder)
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { _, _, _ in
            XCTFail("Opening settings or passively restoring cannot start a download")
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        XCTAssertEqual(plugin.availableModels.first { $0.id == Self.v4 }?.downloaded, false)
        XCTAssertTrue(plugin.needsV4Repair(fixture.definition))

        fixture.host.shouldRestoreLoadedModelsPassively = true
        await plugin.restoreLoadedModel(allowDownloads: false, passively: true)
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertTrue(plugin.currentSettingsActivity?.isError == true)
        XCTAssertEqual(fixture.host.userDefault(forKey: "loadedModel") as? String, Self.v4)
        XCTAssertEqual(try fixture.damagedSize(Self.encoder), 65_536)
        XCTAssertFalse(fixture.hasStage)
    }

    func testRepairOnlyTransfersBadWeightsAndRestoresActualRecognition() async throws {
        let fixture = try Fixture(truncating: Self.encoder)
        let downloads = OSAllocatedUnfairLock(initialState: [String]())
        let source = fixture.source
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { name, target, _ in
            downloads.withLock { $0.append(name) }
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        // A normal dictation restore may not repair a damaged model on its own.
        plugin.triggerRestoreModel()
        await plugin.genericModelLoadTask?.value
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertTrue(downloads.withLock { $0.isEmpty })

        plugin.requestModelLoad(Self.v4, repairingV4: true)
        await plugin.explicitModelLoadTask?.value
        XCTAssertTrue(plugin.isConfigured)
        XCTAssertEqual(downloads.withLock { $0 }, [Self.encoder])
        XCTAssertEqual(plugin.availableModels.first { $0.id == Self.v4 }?.downloaded, true)
        XCTAssertFalse(plugin.needsV4Repair(fixture.definition))
        XCTAssertFalse(fixture.hasStage)
        XCTAssertEqual(try fixture.damagedSize(Self.encoder), 241_509_989)
        let audio = try Self.audioFixture()
        let recognition = try await plugin.transcribe(audio: audio, language: "ru", translate: false, prompt: nil)
        XCTAssertFalse(recognition.text.isEmpty)
    }

    func testRepairKeepsUnmanagedEntriesInExistingSnapshot() async throws {
        let fixture = try Fixture(truncating: Self.vocabulary)
        let manager = FileManager.default
        let notes = fixture.snapshot.appendingPathComponent("README.md")
        let metadata = fixture.snapshot.appendingPathComponent("notes/metadata.json")
        let external = fixture.host.pluginDataDirectory.appendingPathComponent("external-note")
        let link = fixture.snapshot.appendingPathComponent("linked-note")
        let late = fixture.snapshot.appendingPathComponent("added-during-download.txt")
        let original = Data("user notes".utf8)
        let lateContent = Data("created while downloading".utf8)
        try original.write(to: notes)
        try original.write(to: external)
        try manager.createDirectory(at: metadata.deletingLastPathComponent(), withIntermediateDirectories: false)
        try original.write(to: metadata)
        try manager.createSymbolicLink(at: link, withDestinationURL: external)

        // Older Hugging Face snapshots point at objects in a separate blob directory.
        let healthyFile = fixture.snapshot.appendingPathComponent("v4_rnnt_advance.onnx")
        let damagedFile = fixture.snapshot.appendingPathComponent(Self.vocabulary)
        let healthyBlob = fixture.host.pluginDataDirectory.appendingPathComponent("healthy-blob")
        let damagedBlob = fixture.host.pluginDataDirectory.appendingPathComponent("damaged-blob")
        try manager.moveItem(at: healthyFile, to: healthyBlob)
        try manager.moveItem(at: damagedFile, to: damagedBlob)
        try manager.createSymbolicLink(at: healthyFile, withDestinationURL: healthyBlob)
        try manager.createSymbolicLink(at: damagedFile, withDestinationURL: damagedBlob)
        let expectedDamagedBlob = try Data(contentsOf: damagedBlob)
        let originalInode = try manager.attributesOfItem(atPath: notes.path)[.systemFileNumber] as? NSNumber
        let source = fixture.source
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { name, target, _ in
            try lateContent.write(to: late)
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: true)
        await plugin.explicitModelLoadTask?.value

        XCTAssertTrue(plugin.isConfigured)
        XCTAssertEqual(try? Data(contentsOf: notes), original)
        XCTAssertEqual((try? manager.attributesOfItem(atPath: notes.path)[.systemFileNumber]) as? NSNumber, originalInode)
        XCTAssertEqual(try? Data(contentsOf: metadata), original)
        XCTAssertEqual(try? manager.destinationOfSymbolicLink(atPath: link.path), external.path)
        XCTAssertEqual(try Data(contentsOf: external), original)
        XCTAssertEqual(try? Data(contentsOf: late), lateContent)
        XCTAssertEqual(try? manager.destinationOfSymbolicLink(atPath: healthyFile.path), healthyBlob.path)
        XCTAssertEqual(try Data(contentsOf: damagedBlob), expectedDamagedBlob)
        XCTAssertEqual(try fixture.damagedSize(Self.vocabulary), 9_982)
        XCTAssertFalse(fixture.hasStage)
    }

    func testRepairDoesNotReplaceADirectoryAtAModelFilePath() async throws {
        let fixture = try Fixture(truncating: Self.vocabulary)
        let vocabulary = fixture.snapshot.appendingPathComponent(Self.vocabulary)
        let manager = FileManager.default
        try manager.removeItem(at: vocabulary)
        try manager.createDirectory(at: vocabulary, withIntermediateDirectories: false)
        let note = vocabulary.appendingPathComponent("preserve.txt")
        let contents = Data("preserve this directory".utf8)
        try contents.write(to: note)
        let source = fixture.source
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { name, target, _ in
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: true)
        await plugin.explicitModelLoadTask?.value

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.currentSettingsActivity?.message, GigaAMV4ModelError.unexpectedSnapshot.localizedDescription)
        XCTAssertEqual(try Data(contentsOf: note), contents)
        XCTAssertFalse(fixture.hasStage)
    }

    func testFreshDownloadVerifiesAndPublishesAUsableSnapshot() async throws {
        let fixture = try Fixture(installCopy: false)
        let source = fixture.source
        let downloads = OSAllocatedUnfairLock(initialState: [String]())
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { name, target, _ in
            downloads.withLock { $0.append(name) }
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.triggerRestoreModel(forModel: Self.v4 as NSString)
        await plugin.explicitModelLoadTask?.value
        XCTAssertTrue(plugin.isConfigured)
        XCTAssertEqual(Set(downloads.withLock { $0 }), Set(Self.fileNames))
        XCTAssertFalse(fixture.hasStage)
    }

    func testPolicyRefusalBeforeReservingOrTransferringKeepsTruncatedSnapshot() async throws {
        let fixture = try Fixture(truncating: Self.encoder)
        fixture.host.modelDownloadRefusal = "No managed downloads"
        let plugin = GigaAMPlugin(v4Installer: .init(reserve: { _, _, _, _ in
            XCTFail("The host should refuse before the disk check")
            return nil
        }, fetch: { _, _, _ in XCTFail("The host should refuse before any transfer") }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: true)
        await plugin.explicitModelLoadTask?.value
        XCTAssertEqual(plugin.currentSettingsActivity?.message, "No managed downloads")
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(try fixture.damagedSize(Self.encoder), 65_536)
        XCTAssertFalse(fixture.hasStage)
    }

    func testNoSpaceRefusesBeforeTransferAndKeepsTruncatedSnapshot() async throws {
        let fixture = try Fixture(truncating: Self.encoder)
        let noSpace = PluginInsufficientDiskSpaceError(modelName: "GigaAM v4", requiredBytes: 255_000_000, availableBytes: 0)
        let plugin = GigaAMPlugin(v4Installer: .init(reserve: { _, _, _, _ in throw noSpace },
                                                    fetch: { _, _, _ in XCTFail("No transfer without a disk reservation") }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: true)
        await plugin.explicitModelLoadTask?.value
        XCTAssertEqual(plugin.currentSettingsActivity?.message, noSpace.localizedDescription)
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(try fixture.damagedSize(Self.encoder), 65_536)
        XCTAssertFalse(fixture.hasStage)
    }

    func testPolicyChangeStopsBetweenFilesWithoutInstalling() async throws {
        let fixture = try Fixture(installCopy: false)
        let source = fixture.source
        let host = fixture.host
        let requests = OSAllocatedUnfairLock(initialState: [String]())
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { name, target, _ in
            requests.withLock { $0.append(name) }
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
            host.modelDownloadRefusal = "Managed downloads were turned off"
        }))
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: false)
        await plugin.explicitModelLoadTask?.value
        XCTAssertEqual(requests.withLock { $0.count }, 1)
        XCTAssertEqual(plugin.currentSettingsActivity?.message, "Managed downloads were turned off")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.snapshot.path))
        XCTAssertFalse(fixture.hasStage)
    }

    func testDeniedSettingsDownloadDoesNotUnloadCurrentModel() async throws {
        let fixture = try Fixture()
        let host = fixture.host
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.triggerRestoreModel(forModel: Self.v4 as NSString)
        await plugin.explicitModelLoadTask?.value
        XCTAssertTrue(plugin.isConfigured)

        host.modelDownloadRefusal = "Managed downloads were turned off"
        plugin.requestModelLoad("gigaam-v3-e2e-rnnt", repairingV4: false)
        await plugin.explicitModelLoadTask?.value
        XCTAssertEqual(plugin.currentSettingsActivity?.message, "Managed downloads were turned off")
        XCTAssertTrue(plugin.isConfigured)
        XCTAssertEqual(plugin.selectedModelId, Self.v4)
    }

    func testRateLimitDoesNotRetryOrReplaceSnapshot() async throws {
        let fixture = try Fixture(truncating: Self.encoder)
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://example.invalid")!, statusCode: 429,
                                                     httpVersion: nil, headerFields: ["Retry-After": "60"]))
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { _, _, _ in
            requests.withLock { $0 += 1 }
            throw HTTPClientError.responseError(response: response, detail: "Too Many Requests")
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: true)
        await plugin.explicitModelLoadTask?.value
        XCTAssertEqual(requests.withLock { $0 }, 1)
        XCTAssertEqual(plugin.currentSettingsActivity?.message, GigaAMV4ModelError.rateLimited.localizedDescription)
        XCTAssertEqual(try fixture.damagedSize(Self.encoder), 65_536)
        XCTAssertFalse(fixture.hasStage)
    }

    func testRejectedTransferDoesNotDestroyExistingSnapshot() async throws {
        let fixture = try Fixture(truncating: Self.encoder)
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { _, target, _ in
            try Data("incomplete transfer".utf8).write(to: target)
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: true)
        await plugin.explicitModelLoadTask?.value
        XCTAssertEqual(plugin.currentSettingsActivity?.message, GigaAMV4ModelError.invalidDownload.localizedDescription)
        XCTAssertTrue(plugin.needsV4Repair(fixture.definition))
        XCTAssertEqual(try fixture.damagedSize(Self.encoder), 65_536)
        XCTAssertFalse(fixture.hasStage)
    }

    func testCancelledRepairDoesNotPublishEvenIfTransferCompletesLate() async throws {
        let fixture = try Fixture(truncating: Self.vocabulary)
        let source = fixture.source
        let started = expectation(description: "Transfer starts before cancel")
        let (pause, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { name, target, _ in
            started.fulfill()
            // Some download cancellation paths return after the caller has already moved on.
            _ = await Task.detached { for await _ in pause { break } }.value
            try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: target)
        }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.requestModelLoad(Self.v4, repairingV4: true)
        let repair = try XCTUnwrap(plugin.explicitModelLoadTask)
        await fulfillment(of: [started], timeout: 10)
        plugin.cancelExplicitModelLoad()
        release.finish()
        await repair.value
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertNil(plugin.currentSettingsActivity)
        XCTAssertEqual(try fixture.damagedSize(Self.vocabulary), 128)
        XCTAssertFalse(fixture.hasStage)
    }

    func testSameSizeChangeWithRestoredMtimeInvalidatesVerificationReceipt() async throws {
        let fixture = try Fixture()
        let plugin = GigaAMPlugin(v4Installer: .init(fetch: { _, _, _ in XCTFail("Restore cannot repair automatically") }))
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.triggerRestoreModel(forModel: Self.v4 as NSString)
        await plugin.explicitModelLoadTask?.value
        XCTAssertTrue(plugin.isConfigured)
        let receipt = fixture.snapshot.appendingPathComponent(".gigaam-v4-verified-v1.json")
        let first = try FileManager.default.attributesOfItem(atPath: receipt.path)

        plugin.triggerAutoUnload()
        plugin.triggerRestoreModel()
        await plugin.genericModelLoadTask?.value
        XCTAssertTrue(plugin.isConfigured)
        let second = try FileManager.default.attributesOfItem(atPath: receipt.path)
        XCTAssertEqual(first[.systemFileNumber] as? NSNumber, second[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(first[.modificationDate] as? Date, second[.modificationDate] as? Date)
        plugin.triggerAutoUnload()

        let file = fixture.snapshot.appendingPathComponent(Self.vocabulary)
        let manager = FileManager.default
        let oldDate = try manager.attributesOfItem(atPath: file.path)[.modificationDate]
        let handle = try FileHandle(forWritingTo: file)
        try handle.seek(toOffset: 9_981)
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        try manager.setAttributes([.modificationDate: try XCTUnwrap(oldDate)], ofItemAtPath: file.path)
        XCTAssertEqual(try fixture.damagedSize(Self.vocabulary), 9_982)

        plugin.triggerRestoreModel()
        await plugin.genericModelLoadTask?.value
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertTrue(plugin.needsV4Repair(fixture.definition))
        XCTAssertEqual(plugin.currentSettingsActivity?.message, GigaAMV4ModelError.repairRequired.localizedDescription)
    }

    func testVerifiedCoreMLPackageOffersCPUSwitchBeforeColdCompilation() async throws {
        #if !APPSTORE && arch(arm64)
        guard #available(macOS 15, *), let package = ProcessInfo.processInfo.environment["GIGAAM_COREML_MODEL_DIR"] else {
            throw XCTSkip("Set GIGAAM_COREML_MODEL_DIR to the verified Core ML package on macOS 15 or newer")
        }
        let fixture = try Fixture(processingMode: "neuralEngine")
        let manager = FileManager.default
        let directory = fixture.host.pluginDataDirectory.appendingPathComponent("accelerators")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: directory.appendingPathComponent("gigaam-v4-coreml-v1"),
                                       withDestinationURL: URL(fileURLWithPath: package))
        // Pause the real warm-up after file verification and before any compiled cache I/O.
        let (ready, entered) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            GigaAMAdaptiveAssets.cachePublication.withLock {
                entered.finish()
                _ = release.wait(timeout: .now() + 30)
            }
        }
        for await _ in ready {}
        defer { release.signal() }

        let plugin = GigaAMPlugin()
        plugin.activate(host: fixture.host)
        defer { plugin.deactivate() }
        plugin.triggerRestoreModel(forModel: Self.v4 as NSString)
        await plugin.explicitModelLoadTask?.value
        XCTAssertTrue(plugin.isConfigured)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while plugin.accelerationState != .installed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(plugin.accelerationState, .installed)
        XCTAssertEqual(plugin.processingStatus, .preparing)
        plugin.processingMode = .cpu
        XCTAssertEqual(plugin.processingStatus, .cpu)
        XCTAssertEqual(plugin.accelerationState, .installed)
        let audio = try Self.audioFixture()
        let recognition = try await plugin.transcribe(audio: audio, language: "ru", translate: false, prompt: nil)
        XCTAssertFalse(recognition.text.isEmpty)
        #else
        throw XCTSkip("The opt-in backend is not part of this distribution")
        #endif
    }

    private static func audioFixture() throws -> AudioData {
        guard let path = ProcessInfo.processInfo.environment["GIGAAM_AUDIO"] else {
            throw XCTSkip("Set GIGAAM_AUDIO to a short mono 16 kHz 16-bit PCM WAV file")
        }
        let url = URL(fileURLWithPath: path)
        let audio = try AVAudioFile(forReading: url)
        XCTAssertEqual(audio.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(audio.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
        try audio.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        let samples = Array(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
        return AudioData(samples: samples, wavData: try Data(contentsOf: url), duration: Double(samples.count) / 16_000)
    }

    private struct Fixture {
        let source: URL
        let host: PluginTestHostServices
        let snapshot: URL
        let definition: GigaAMModelDef

        var hasStage: Bool {
            FileManager.default.fileExists(atPath: snapshot.deletingLastPathComponent().appendingPathComponent(".gigaam-v4-onnx.download").path)
        }

        init(installCopy: Bool = true, truncating: String? = nil, processingMode: String = "cpu") throws {
            guard let source = ProcessInfo.processInfo.environment["GIGAAM_MODEL_DIR"] else {
                throw XCTSkip("Set GIGAAM_MODEL_DIR to the pinned v4 ONNX snapshot")
            }
            self.source = URL(fileURLWithPath: source)
            let scratch = ProcessInfo.processInfo.environment["GIGAAM_TEST_DATA_DIR"].map {
                URL(fileURLWithPath: $0).appendingPathComponent("GigaAMV4ModelTests-\(UUID().uuidString)")
            }
            host = try PluginTestHostServices(defaults: ["selectedModel": v4, "loadedModel": v4, "processingMode": processingMode],
                                              pluginDataDirectory: scratch, shouldRestoreLoadedModelsPassively: false)
            definition = try XCTUnwrap(GigaAMPlugin.availableModels.first { $0.id == v4 })
            snapshot = host.pluginDataDirectory.appendingPathComponent(
                "models/models--TypeWhisper--gigaam-v4-onnx/snapshots/9ae7c36c908bf7386913b447f6d9d6d2e856d3f8")
            guard installCopy else { return }
            try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
            for name in fileNames {
                let original = self.source.appendingPathComponent(name).resolvingSymlinksInPath()
                let target = snapshot.appendingPathComponent(name)
                if name == truncating {
                    let input = try FileHandle(forReadingFrom: original)
                    defer { try? input.close() }
                    let size = name == encoder ? 65_536 : 128
                    try XCTUnwrap(input.read(upToCount: size)).write(to: target)
                } else {
                    try FileManager.default.copyItem(at: original, to: target)
                }
            }
        }

        func damagedSize(_ name: String) throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: snapshot.appendingPathComponent(name).path)[.size] as? NSNumber).intValue
        }
    }
}
