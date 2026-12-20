import Foundation
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest
@testable import GigaAMPlugin

#if !APPSTORE && arch(arm64)
@available(macOS 15, *)
final class GigaAMAccelerationTests: XCTestCase {
    private let v4 = "gigaam-v4-rnnt"

    private func localHost() throws -> PluginTestHostServices {
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": v4], shouldRestoreLoadedModelsPassively: false
        )
        let def = try XCTUnwrap(GigaAMPlugin.availableModels.first { $0.id == v4 })
        let snapshot = host.pluginDataDirectory
            .appendingPathComponent("models/models--TypeWhisper--gigaam-v4-onnx/snapshots")
            .appendingPathComponent(try XCTUnwrap(def.revision))
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        // A sparse file exercises the settings' lightweight existence/size gate.
        // Tests that load ONNX or verify contents use the actual pinned weights.
        for file in GigaAMV4ModelStore.files {
            let url = snapshot.appendingPathComponent(file.name)
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(file.bytes))
            try handle.close()
        }
        return host
    }

    func testRemoveV4CleansOnlyItsFilesEvenWhenAnotherModelIsSelected() async throws {
        let host = try localHost()
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        let manager = FileManager.default
        let owned = [GigaAMAdaptiveAssets.directoryName, "compiled-v1", ".gigaam-v4-coreml-v1.download"]
        let unrelated = directory.appendingPathComponent("compiled-v2")
        try manager.createDirectory(at: unrelated, withIntermediateDirectories: true)
        for name in owned {
            let folder = directory.appendingPathComponent(name)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("data"))
            try manager.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: unrelated)
        }
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        plugin.triggerAutoUnload()
        plugin.selectModel("gigaam-v3-e2e-rnnt")
        try await plugin.deleteDownloadedModel("gigaam-multilingual-v2-rnnt")
        XCTAssertTrue(owned.allSatisfy { manager.fileExists(atPath: directory.appendingPathComponent($0).path) })
        try await plugin.deleteDownloadedModel(v4)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: directory.path), ["compiled-v2"])
        XCTAssertEqual(plugin.selectedModelId, "gigaam-v3-e2e-rnnt")
        XCTAssertFalse(plugin.downloadedModels.contains { $0.id == v4 })
        try await plugin.deleteDownloadedModel(v4)
    }

    func testRemoveV4DoesNotFollowLinksToExternalModelsOrCaches() async throws {
        for linkedParent in [true, false] {
            let host = try localHost()
            let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
            let outside = host.pluginDataDirectory.appendingPathComponent("outside")
            let manager = FileManager.default
            let names = [GigaAMAdaptiveAssets.directoryName, "compiled-v1"]
            for name in names {
                let folder = outside.appendingPathComponent(name)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data([1]).write(to: folder.appendingPathComponent("data"))
            }
            if linkedParent {
                try manager.createSymbolicLink(at: directory, withDestinationURL: outside)
            } else {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                for name in names {
                    try manager.createSymbolicLink(at: directory.appendingPathComponent(name),
                                                   withDestinationURL: outside.appendingPathComponent(name))
                }
            }
            let plugin = GigaAMPlugin()
            plugin.activate(host: host)
            defer { plugin.deactivate() }
            try await plugin.deleteDownloadedModel(v4)
            for name in names {
                XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("\(name)/data")), Data([1]))
            }
            if !linkedParent {
                XCTAssertTrue(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)
            }
        }
    }

    func testRemoveV4WhileDownloadingDoesNotReinstallOrLeaveStagingBehind() async throws {
        let host = try localHost()
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        let cache = directory.appendingPathComponent("compiled-v1")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let started = expectation(description: "Fetch holds the staging lease")
        let (paused, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let installer = GigaAMAccelerationInstaller(fetch: { _, _, _ in
            started.fulfill()
            await Task.detached { for await _ in paused { break } }.value
            throw URLError(.cancelled)
        })
        let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await fulfillment(of: [started], timeout: 5)
        try await plugin.deleteDownloadedModel(v4)
        resume.finish()
        await task.value
        XCTAssertEqual(plugin.accelerationState, .hidden)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testOfferRequiresSelectedInstalledV4AndChecksPolicyBeforeNetworking() async throws {
        let plugin = GigaAMPlugin()
        let empty = try PluginTestHostServices(defaults: ["selectedModel": v4])
        plugin.activate(host: empty)
        XCTAssertEqual(plugin.accelerationState, .hidden)
        plugin.deactivate()

        let host = try localHost()
        host.modelDownloadRefusal = "Blocked by the host"
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        XCTAssertEqual(plugin.accelerationState, .available)
        XCTAssertFalse(plugin.isConfigured, "An on-demand model should not be loaded by opening settings")
        let installer = GigaAMAccelerationInstaller(fetch: { _, _, _ in XCTFail("No network") })
        let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await task.value
        XCTAssertEqual(plugin.accelerationState, .failed("Blocked by the host"))
        for model in ["gigaam-v3-e2e-rnnt", "gigaam-multilingual-v2-rnnt"] {
            plugin.selectModel(model)
            XCTAssertEqual(plugin.accelerationState, .hidden)
            XCTAssertNil(plugin.downloadAcceleration(using: installer))
        }
    }

    func testCorruptDownloadPreservesPreviousFilesAndCleansStaging() async throws {
        let host = try localHost()
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        let destination = directory.appendingPathComponent(GigaAMAdaptiveAssets.directoryName)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let previous = destination.appendingPathComponent("runtime.json")
        try Data("previous".utf8).write(to: previous)
        let installer = GigaAMAccelerationInstaller(fetch: { _, url, _ in
            try Data("bad".utf8).write(to: url)
        })
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await task.value
        guard case .failed = plugin.accelerationState else { return XCTFail("Unverified payload accepted") }
        XCTAssertEqual(try Data(contentsOf: previous), Data("previous".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [destination.lastPathComponent])
    }

    @MainActor
    func testDuplicateRequestsCancelAndLateModelSwitchCannotPublish() async throws {
        let plugin = GigaAMPlugin()
        let host = try localHost()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        for switchModel in [false, true] {
            let started = expectation(description: "Fetch holds the staging lease")
            let (paused, resume) = AsyncStream<Void>.makeStream()
            let installer = GigaAMAccelerationInstaller(fetch: { _, _, _ in
                started.fulfill()
                // Simulate a transfer whose cleanup cannot be interrupted by cancellation.
                await Task.detached { for await _ in paused { break } }.value
                throw URLError(.cancelled)
            })
            let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
            await fulfillment(of: [started], timeout: 5)
            XCTAssertNil(plugin.downloadAcceleration(using: installer))
            if switchModel {
                plugin.selectModel("gigaam-v3-e2e-rnnt")
                resume.finish()
                await task.value
                XCTAssertEqual(plugin.accelerationState, .hidden)
            } else {
                plugin.cancelAccelerationDownload()
                XCTAssertEqual(plugin.accelerationState, .available)
                let refusal = PluginInsufficientDiskSpaceError(
                    modelName: "GigaAM v4", requiredBytes: 484_045_932, availableBytes: 0
                )
                let retry = plugin.downloadAcceleration(using: GigaAMAccelerationInstaller(
                    reserve: { _, _ in throw refusal }, fetch: { _, _, _ in XCTFail("No network") }
                ))
                resume.finish()
                await task.value
                await retry?.value
                XCTAssertEqual(plugin.accelerationState, .failed(refusal.localizedDescription))
            }
        }
    }

    func testSpaceRefusalCanBeRetriedWithoutTouchingTheNetwork() async throws {
        let host = try localHost()
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let refusal = PluginInsufficientDiskSpaceError(
            modelName: "GigaAM v4", requiredBytes: 484_045_932, availableBytes: 0
        )
        let installer = GigaAMAccelerationInstaller(
            reserve: { _, _ in throw refusal }, fetch: { _, _, _ in XCTFail("No network") }
        )
        for _ in 0..<2 {
            let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
            await task.value
            XCTAssertEqual(plugin.accelerationState, .failed(refusal.localizedDescription))
        }
    }

    func testPublishSwapsDanglingManualInstallLinkWithStagedDirectory() throws {
        let host = try localHost()
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        let destination = directory.appendingPathComponent(GigaAMAdaptiveAssets.directoryName, isDirectory: true)
        let stage = directory.appendingPathComponent("stage", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        let payload = Data("verified".utf8)
        try payload.write(to: stage.appendingPathComponent("runtime.json"))
        try manager.createSymbolicLink(atPath: destination.path, withDestinationPath: "missing")

        try GigaAMAccelerationInstaller.publish(stage, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("runtime.json")), payload)
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: stage.path), "missing")
        XCTAssertFalse(manager.fileExists(atPath: directory.appendingPathComponent("missing").path))
    }

    func testInterruptedDownloadRemovesDanglingStagingLinkBeforeRetry() async throws {
        let host = try localHost()
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        let stage = directory.appendingPathComponent(".\(GigaAMAdaptiveAssets.directoryName).download")
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try manager.createSymbolicLink(atPath: stage.path, withDestinationPath: "missing")
        host.modelDownloadRefusal = "Offline"
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let installer = GigaAMAccelerationInstaller(fetch: { _, _, _ in XCTFail("No network") })
        let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await task.value
        XCTAssertEqual(plugin.accelerationState, .failed("Offline"))
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testOnlyInterruptedStagingIsRemoved() async throws {
        let host = try localHost()
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        let stage = directory.appendingPathComponent(".\(GigaAMAdaptiveAssets.directoryName).download")
        let manager = FileManager.default
        try manager.createDirectory(at: stage, withIntermediateDirectories: true)
        let lease = open(directory.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(lease, 0)
        defer { close(lease) }
        XCTAssertEqual(flock(lease, LOCK_NB | LOCK_EX), 0)
        let installer = GigaAMAccelerationInstaller(fetch: { _, _, _ in XCTFail("No network") })
        host.modelDownloadRefusal = "Offline"
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let busy = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await busy.value
        XCTAssertTrue(manager.fileExists(atPath: stage.path))
        XCTAssertEqual(flock(lease, LOCK_UN), 0)
        let retry = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await retry.value
        XCTAssertEqual(plugin.accelerationState, .failed("Offline"))
        XCTAssertFalse(manager.fileExists(atPath: stage.path))
    }

    func testVerifiedManualInstallIsReusedWithoutDownloading() async throws {
        guard let source = ProcessInfo.processInfo.environment["GIGAAM_COREML_MODEL_DIR"] else {
            throw XCTSkip("Set GIGAAM_COREML_MODEL_DIR to the verified model package")
        }
        let host = try localHost()
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent(GigaAMAdaptiveAssets.directoryName),
            withDestinationURL: URL(fileURLWithPath: source)
        )
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.processingMode = .cpu
        let installer = GigaAMAccelerationInstaller(
            reserve: { _, _ in XCTFail("No reservation"); return nil }, fetch: { _, _, _ in XCTFail("No network") }
        )
        let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await task.value
        XCTAssertEqual(plugin.accelerationState, .installed)
        XCTAssertEqual(plugin.processingMode, .cpu)
        XCTAssertFalse(plugin.isConfigured)
    }

    @MainActor
    func testRepairOfManualInstallAndLiveRemoval() async throws {
        guard let source = ProcessInfo.processInfo.environment["GIGAAM_COREML_MODEL_DIR"] else {
            throw XCTSkip("Set GIGAAM_COREML_MODEL_DIR to the verified model package")
        }
        let host = try localHost()
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators")
        let manual = directory.appendingPathComponent(GigaAMAdaptiveAssets.directoryName)
        let manifest = manual.appendingPathComponent("runtime.json")
        let manager = FileManager.default
        try manager.createDirectory(at: manual, withIntermediateDirectories: true)
        try Data("incomplete".utf8).write(to: manifest)
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.processingMode = .cpu
        let installer = GigaAMAccelerationInstaller(fetch: { path, target, _ in
            try FileManager.default.copyItem(at: URL(fileURLWithPath: source).appendingPathComponent(path), to: target)
        })
        let task = try XCTUnwrap(plugin.downloadAcceleration(using: installer))
        await task.value
        XCTAssertEqual(plugin.accelerationState, .installed)
        XCTAssertTrue(manager.fileExists(atPath: manual.appendingPathComponent("LICENSE").path))
        XCTAssertEqual(plugin.processingMode, .cpu)
        // Same size, different bytes. The cached UI verdict must not hide repair forever.
        let original = try Data(contentsOf: manifest)
        try Data(repeating: 0, count: original.count).write(to: manifest, options: .atomic)
        XCTAssertEqual(plugin.accelerationState, .checking)
        await plugin.waitForAccelerationCheck()
        XCTAssertEqual(plugin.accelerationState, .available)
        try original.write(to: manifest, options: .atomic)
        XCTAssertEqual(plugin.accelerationState, .checking)
        await plugin.waitForAccelerationCheck()
        XCTAssertEqual(plugin.accelerationState, .installed)
        try manager.removeItem(at: manual)
        XCTAssertEqual(plugin.accelerationState, .available)
    }

    func testPinnedPackageHasOnlyRequiredFilesAndLicense() {
        let files = GigaAMAdaptiveAssets.files
        XCTAssertEqual(files.count, 8)
        XCTAssertEqual(files.reduce(0) { $0 + $1.bytes }, 484_045_932)
        XCTAssertTrue(files.allSatisfy { $0.sha256.count == 64 })
        XCTAssertEqual(Set(files.map(\.path)), [
            "LICENSE", "e2e.f32", "runtime.json", "mel.f32", "window.f32",
            GigaAMAdaptiveAssets.encoder + "/Manifest.json",
            GigaAMAdaptiveAssets.encoder + "/Data/com.apple.CoreML/model.mlmodel",
            GigaAMAdaptiveAssets.encoder + "/Data/com.apple.CoreML/weights/weight.bin",
        ])
    }
}
#endif
