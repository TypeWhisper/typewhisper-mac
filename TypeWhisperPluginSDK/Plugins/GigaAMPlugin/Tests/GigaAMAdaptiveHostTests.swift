import AVFoundation
import Foundation
import os
import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest
@testable import GigaAMPlugin

final class GigaAMAdaptiveHostTests: XCTestCase {
    func testProcessingPreferenceIsPluginScopedAndDoesNotLoadAnUnselectedModel() async throws {
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": "gigaam-v4-rnnt", "processingMode": "unknown"],
            shouldRestoreLoadedModelsPassively: false,
            modelDownloadRefusal: "No network during test"
        )
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        #if !APPSTORE && arch(arm64)
        if #available(macOS 15, *) {
            XCTAssertEqual(plugin.processingStatus, .unloaded)
            plugin.processingMode = .cpu
            plugin.deactivate()
            plugin.activate(host: host)
            XCTAssertEqual(plugin.processingStatus, .cpu)
            plugin.processingMode = .neuralEngine
            XCTAssertEqual(host.userDefault(forKey: "processingMode") as? String, "neuralEngine")
            XCTAssertEqual(plugin.processingStatus, .unloaded)
            for model in ["gigaam-v3-e2e-rnnt", "gigaam-multilingual-v2-rnnt"] {
                plugin.selectModel(model)
                plugin.triggerPrewarmModel()
                XCTAssertEqual(plugin.processingStatus, .otherModel)
                XCTAssertNil(plugin.processingStatus.mode)
            }
            plugin.selectModel("gigaam-v4-rnnt")
            XCTAssertEqual(plugin.processingStatus, .unloaded)
        } else {
            XCTAssertEqual(plugin.processingStatus, .unsupported)
        }
        #else
        XCTAssertEqual(plugin.processingStatus, .unsupported)
        #endif
        XCTAssertFalse(plugin.isConfigured)
        let ready = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(ready)
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
    }

    @MainActor
    func testRealV4PluginUsesOptionalBackendAndRespectsUnload() async throws {
        #if !APPSTORE && arch(arm64)
        guard #available(macOS 15, *) else { throw XCTSkip("Multifunction Core ML needs macOS 15") }
        let env = ProcessInfo.processInfo.environment
        guard let cpu = env["GIGAAM_MODEL_DIR"],
              let accelerated = env["GIGAAM_COREML_MODEL_DIR"],
              let audioPath = env["GIGAAM_AUDIO"] else {
            throw XCTSkip("Set GIGAAM_MODEL_DIR, GIGAAM_COREML_MODEL_DIR and GIGAAM_AUDIO")
        }
        let modelID = "gigaam-v4-rnnt"
        let host = try PluginTestHostServices(defaults: ["selectedModel": modelID, "processingMode": "cpu"], shouldRestoreLoadedModelsPassively: false,
                                             modelDownloadRefusal: "No network during test")
        let manager = FileManager.default
        let definition = try XCTUnwrap(GigaAMPlugin.availableModels.first { $0.id == modelID })
        let modelContainer = host.pluginDataDirectory
            .appendingPathComponent("models/models--TypeWhisper--gigaam-v4-onnx/snapshots")
        let snapshot = modelContainer.appendingPathComponent(try XCTUnwrap(definition.revision))
        try manager.createDirectory(at: snapshot, withIntermediateDirectories: true)
        for file in try manager.contentsOfDirectory(atPath: cpu) where file.hasSuffix(".onnx") || file.hasSuffix(".txt") {
            // Explicit deletion below must only ever operate on the test host's copy.
            try manager.copyItem(at: URL(fileURLWithPath: cpu).appendingPathComponent(file).resolvingSymlinksInPath(),
                                 to: snapshot.appendingPathComponent(file))
        }
        let audioURL = URL(fileURLWithPath: audioPath)
        let file = try AVAudioFile(forReading: audioURL)
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData)
        let clip = AudioData(samples: Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength))),
                             wavData: try Data(contentsOf: audioURL), duration: Double(buffer.frameLength) / 16_000)
        let plugin = GigaAMPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        plugin.triggerRestoreModel(forModel: modelID as NSString)
        await plugin.explicitModelLoadTask?.value
        XCTAssertTrue(plugin.isConfigured)
        let cpuReady = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(cpuReady)
        let cpuText = try await plugin.transcribe(audio: clip, language: "ru", translate: false, prompt: nil)
        XCTAssertFalse(cpuText.text.isEmpty)
        let cpuMedian = try await Self.sampleMedian(for: clip, plugin: plugin)

        plugin.processingMode = .neuralEngine
        XCTAssertEqual(plugin.processingStatus, .missingAssets)
        let directory = host.pluginDataDirectory.appendingPathComponent("accelerators", isDirectory: true)
        let package = directory.appendingPathComponent(GigaAMAdaptiveAssets.directoryName)
        try manager.createDirectory(at: package, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: package.appendingPathComponent("runtime.json"))
        plugin.triggerPrewarmModel()
        let invalidPrepared = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(invalidPrepared)
        XCTAssertEqual(plugin.processingStatus, .fallback)
        XCTAssertEqual(plugin.accelerationState, .available, "Invalid files must offer repair, not a mode picker")
        let fallback = try await plugin.transcribe(audio: clip, language: "ru", translate: false, prompt: nil)
        XCTAssertEqual(fallback.text, cpuText.text)
        plugin.processingMode = .cpu
        try manager.removeItem(at: package)
        try manager.createSymbolicLink(at: package, withDestinationURL: URL(fileURLWithPath: accelerated))
        plugin.triggerPrewarmModel()
        let cpuOverridePrepared = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(cpuOverridePrepared, "CPU must skip preparation even with the accelerator installed")
        XCTAssertEqual(plugin.processingStatus, .cpu)
        plugin.processingMode = .neuralEngine
        plugin.processingMode = .cpu // Invalidate any result of that in-flight preparation.
        XCTAssertTrue(plugin.isConfigured)
        XCTAssertEqual(plugin.processingStatus, .cpu)
        plugin.processingMode = .neuralEngine
        let prepared = await plugin.waitForAdaptivePreparation()
        XCTAssertTrue(prepared)
        XCTAssertEqual(plugin.processingStatus, .ready)
        plugin.processingMode = .neuralEngine
        XCTAssertEqual(plugin.processingStatus, .ready, "Repeated selection must not discard a warmed model")
        XCTAssertEqual(plugin.accelerationState, .installed)
        let acceleratedText = try await plugin.transcribe(audio: clip, language: "ru", translate: false, prompt: nil)
        XCTAssertFalse(acceleratedText.text.isEmpty)
        XCTAssertEqual(acceleratedText.detectedLanguage, cpuText.detectedLanguage)
        let acceleratedMedian = try await Self.sampleMedian(for: clip, plugin: plugin)
        let stillAccelerated = await plugin.waitForAdaptivePreparation()
        XCTAssertTrue(stillAccelerated, "Inference must not silently fall back to ONNX during the model test")
        print("GigaAM plugin median CPU: \(cpuMedian); Adaptive Core ML: \(acceleratedMedian)")

        // Arbitrary speech is not a shared reference transcript for two different encoders.
        // Supply a known command and its text to check exact output on both backends.
        if let reference = env["GIGAAM_HOST_EXPECTED_TEXT"] {
            XCTAssertEqual(cpuText.text, reference, "ONNX transcript for the controlled command")
            XCTAssertEqual(acceleratedText.text, reference, "Core ML transcript for the controlled command")
        }
        try await Self.checkSwitchDuringRecognition(clip, plugin: plugin)
        XCTAssertEqual(plugin.accelerationState, .installed, "Switching to CPU should reuse the verified package")
        plugin.triggerPrewarmModel()
        let preparedOnCPU = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(preparedOnCPU)
        // A valid package with an unusable compiled cache needs a mode retry, not a download.
        let blockedCache = directory.appendingPathComponent("compiled-v1")
        let savedCache = directory.appendingPathComponent("saved-cache")
        try manager.moveItem(at: blockedCache, to: savedCache)
        try Data().write(to: blockedCache)
        plugin.processingMode = .neuralEngine
        let blocked = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(blocked)
        XCTAssertEqual(plugin.processingStatus, .fallback)
        _ = plugin.accelerationState
        await plugin.waitForAccelerationCheck()
        XCTAssertEqual(plugin.accelerationState, .installed)
        XCTAssertEqual(plugin.processingStatus, .fallback)
        plugin.processingMode = .cpu
        try manager.removeItem(at: blockedCache)
        try manager.moveItem(at: savedCache, to: blockedCache)
        plugin.processingMode = .neuralEngine
        plugin.triggerAutoUnload()
        let afterUnload = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertFalse(afterUnload)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, modelID)

        // A selected engine with the host's Never policy can restore from local files.
        host.shouldRestoreLoadedModelsPassively = true
        await plugin.restoreLoadedModel(allowDownloads: false, passively: true)
        XCTAssertTrue(plugin.isConfigured)
        let warmedAgain = await plugin.waitForAdaptivePreparation()
        XCTAssertTrue(warmedAgain)
        XCTAssertEqual(plugin.processingStatus, .ready)
        let afterRestore = try await plugin.transcribe(audio: clip, language: "ru", translate: false, prompt: nil)
        XCTAssertEqual(afterRestore.text, acceleratedText.text, "Restoring the same backend must preserve its transcript")
        XCTAssertEqual(plugin.processingStatus, .ready, "Restored inference must stay on Core ML")
        plugin.triggerAutoUnload()
        XCTAssertFalse(plugin.isConfigured)
        let reset = await plugin.waitForAdaptivePreparation()
        XCTAssertFalse(reset)
        XCTAssertEqual(plugin.selectedModelId, modelID)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, modelID)
        XCTAssertTrue(plugin.downloadedModels.contains { $0.id == modelID })

        // Dictation starts a generic restore, not a model-specific download.
        plugin.processingMode = .cpu
        plugin.triggerRestoreModel()
        await plugin.genericModelLoadTask?.value
        let restored = try await plugin.transcribe(audio: clip, language: "ru", translate: false, prompt: nil)
        XCTAssertEqual(restored.text, cpuText.text)
        plugin.processingMode = .neuralEngine
        let finalWarm = await plugin.waitForAdaptivePreparation()
        XCTAssertTrue(finalWarm)
        XCTAssertEqual(plugin.accelerationState, .installed)
        try manager.removeItem(at: package) // Remove the test symlink, not the source.
        XCTAssertEqual(plugin.accelerationState, .available)
        XCTAssertEqual(plugin.processingStatus, .missingAssets)
        try manager.createSymbolicLink(at: package, withDestinationURL: URL(fileURLWithPath: accelerated))
        try await plugin.deleteDownloadedModel(modelID)
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertFalse(plugin.downloadedModels.contains { $0.id == modelID })
        XCTAssertFalse(manager.fileExists(atPath: snapshot.path))
        XCTAssertFalse(manager.fileExists(atPath: package.path))
        XCTAssertFalse(manager.fileExists(atPath: blockedCache.path))
        XCTAssertTrue(manager.fileExists(atPath: accelerated), "A manual installation outside the plugin must survive")
        XCTAssertEqual(plugin.accelerationState, .hidden)
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertNil(host.userDefault(forKey: "selectedModel"))
        #else
        throw XCTSkip("The opt-in backend is not part of this distribution")
        #endif
    }

    /// A mode change while a real multi-window request is running must not switch that request.
    private static func checkSwitchDuringRecognition(_ clip: AudioData, plugin: GigaAMPlugin) async throws {
        guard !clip.samples.isEmpty else { return XCTFail("Expected a non-empty test clip") }
        func repeated(_ seconds: Int) -> AudioData {
            let samples = (0..<(seconds * GigaAMRuntime.sampleRate)).map { clip.samples[$0 % clip.samples.count] }
            return AudioData(samples: samples, wavData: Data(), duration: Double(seconds))
        }
        let progress = OSAllocatedUnfairLock(initialState: 0)
        for seconds in [10, 17, 26] {
            _ = try await plugin.transcribe(audio: repeated(seconds), language: "ru", translate: false, prompt: nil) { _ in
                progress.withLock { $0 += 1 }
                return true
            }
            XCTAssertEqual(progress.withLock { $0 }, 1, "The sample fits one Core ML encoder call")
            progress.withLock { $0 = 0 }
            XCTAssertEqual(plugin.processingStatus, .ready, "Must not use the ONNX fallback")
        }

        let audio = repeated(52)
        let expected = try await plugin.transcribe(audio: audio, language: "ru", translate: false, prompt: nil)
        XCTAssertFalse(expected.text.isEmpty)
        XCTAssertEqual(plugin.processingStatus, .ready)
        let actual = try await plugin.transcribe(audio: audio, language: "ru", translate: false, prompt: nil) { _ in
            progress.withLock { $0 += 1 }
            plugin.processingMode = .cpu
            return true
        }
        XCTAssertEqual(actual.text, expected.text, "The in-flight Core ML decoder state must survive the mode change")
        XCTAssertGreaterThan(progress.withLock { $0 }, 1)
        XCTAssertEqual(plugin.processingStatus, .cpu)
        XCTAssertTrue(plugin.isConfigured)

        progress.withLock { $0 = 0 }
        let cpu = try await plugin.transcribe(audio: repeated(10), language: "ru", translate: false, prompt: nil) { _ in
            progress.withLock { $0 += 1 }
            return true
        }
        XCTAssertFalse(cpu.text.isEmpty)
        XCTAssertEqual(progress.withLock { $0 }, 1)
    }

    private static func sampleMedian(for audio: AudioData, plugin: GigaAMPlugin) async throws -> Duration {
        var durations: [Duration] = []
        for _ in 0..<7 {
            let start = ContinuousClock.now
            _ = try await plugin.transcribe(audio: audio, language: "ru", translate: false, prompt: nil)
            durations.append(ContinuousClock.now - start)
        }
        return durations.sorted()[durations.count / 2]
    }
}
