import AppKit
import Darwin
import Foundation
import TypeWhisperPluginSDK
import TypeWhisperPluginSDKTesting
import XCTest

@testable import CohereLocalPlugin

private final class CohereDownloadRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    func reset() {
        lock.withLock { requests = [] }
    }

    func record(_ request: URLRequest) {
        lock.withLock { requests.append(request) }
    }

    var recordedRequests: [URLRequest] {
        lock.withLock { requests }
    }
}

private final class CohereDownloadProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func record(_ value: Double) {
        lock.withLock { values.append(value) }
    }

    var lastValue: Double? {
        lock.withLock { values.last }
    }
}

private final class CohereDownloadURLProtocol: URLProtocol, @unchecked Sendable {
    static let payload = Data("first-download".utf8)
    static let requestRecorder = CohereDownloadRequestRecorder()

    // swiftlint:disable static_over_final_class
    override class func canInit(with _: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }
    // swiftlint:enable static_over_final_class

    override func startLoading() {
        Self.requestRecorder.record(request)
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Length": String(Self.payload.count)]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class CohereLocalPluginTests: XCTestCase {
    private actor RequestRecorder {
        private var request: URLRequest?

        func set(_ request: URLRequest) {
            self.request = request
        }

        func get() -> URLRequest? {
            request
        }
    }

    func testPluginIdentityAndCapabilities() {
        let plugin = CohereLocalPlugin()

        XCTAssertEqual(CohereLocalPlugin.pluginId, "com.typewhisper.cohere-transcribe")
        XCTAssertEqual(plugin.providerId, "cohere-transcribe")
        XCTAssertEqual(
            plugin.providerDisplayName,
            CohereLocalPlugin.localizedString(CohereLocalPlugin.pluginName)
        )
        XCTAssertFalse(plugin.supportsStreaming)
        XCTAssertFalse(plugin.supportsTranslation)
        XCTAssertEqual(plugin.dictionaryTermsSupport, .unsupported)
    }

    func testSupportedLanguagesMatchCohereGGUFPipeline() {
        XCTAssertEqual(
            CohereLocalPlugin.supportedLanguageCodes,
            [
                "en", "fr", "de", "es", "it", "pt", "nl",
                "pl", "el", "ar", "ja", "zh", "vi", "ko",
            ]
        )
        XCTAssertEqual(CohereLocalPlugin.supportedLanguageCodes.count, 14)
    }

    func testLanguageNormalizationAcceptsRegionAndChineseAliases() {
        XCTAssertEqual(CohereLocalPlugin.normalizedLanguageCode(for: "de-DE"), "de")
        XCTAssertEqual(CohereLocalPlugin.normalizedLanguageCode(for: "pt_BR"), "pt")
        XCTAssertEqual(CohereLocalPlugin.normalizedLanguageCode(for: "zh-Hans"), "zh")
        XCTAssertEqual(CohereLocalPlugin.normalizedLanguageCode(for: "cmn_Hans_CN"), "zh")
    }

    func testLanguageNormalizationRejectsAutoRussianAndHindi() {
        XCTAssertNil(CohereLocalPlugin.normalizedLanguageCode(for: nil))
        XCTAssertNil(CohereLocalPlugin.normalizedLanguageCode(for: ""))
        XCTAssertNil(CohereLocalPlugin.normalizedLanguageCode(for: "auto"))
        XCTAssertNil(CohereLocalPlugin.normalizedLanguageCode(for: "und"))
        XCTAssertNil(CohereLocalPlugin.normalizedLanguageCode(for: "ru"))
        XCTAssertNil(CohereLocalPlugin.normalizedLanguageCode(for: "hi"))
    }

    func testDigitalSilenceGuard() {
        XCTAssertTrue(CohereLocalPlugin.isDigitalSilence([]))
        XCTAssertTrue(CohereLocalPlugin.isDigitalSilence(Array(repeating: 0, count: 16_000)))
        XCTAssertFalse(CohereLocalPlugin.isDigitalSilence([0, 0.001, 0]))
    }

    func testRuntimeSupervisorStopsChildWhenHostProcessDisappears() throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cohere-runtime-supervisor-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let childPIDFile = temporaryDirectory.appendingPathComponent("child.pid")
        let temporaryParent = Process()
        temporaryParent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        temporaryParent.arguments = ["1"]
        try temporaryParent.run()

        let process = CrispAsrServer.makeSupervisedProcess(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                "echo $$ > \"$1\"; exec /bin/sleep 60",
                "cohere-runtime-child",
                childPIDFile.path,
            ],
            currentDirectoryURL: temporaryDirectory,
            environment: ProcessInfo.processInfo.environment,
            parentProcessIdentifier: temporaryParent.processIdentifier
        )
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        try process.run()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
        }

        XCTAssertFalse(process.isRunning)
        let childPIDText = try String(contentsOf: childPIDFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = try XCTUnwrap(pid_t(childPIDText))
        XCTAssertEqual(kill(childPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testPortBindingFailureDetectionOnlyRetriesAddressConflicts() {
        XCTAssertTrue(
            CrispAsrServer.isPortBindingFailure(
                CohereLocalPluginError.runtimeExited("bind() failed: Address already in use")
            )
        )
        XCTAssertFalse(
            CrispAsrServer.isPortBindingFailure(
                CohereLocalPluginError.runtimeExited("Model file is invalid")
            )
        )
        XCTAssertFalse(
            CrispAsrServer.isPortBindingFailure(
                CohereLocalPluginError.runtimeStartupTimedOut("")
            )
        )
    }

    func testStableHostCompatibilityAvoidsPost16NetworkGuardSDKSymbol() throws {
        let pluginDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let sourceURLs = try FileManager.default.contentsOfDirectory(
            at: pluginDirectory,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }

        for sourceURL in sourceURLs {
            let source = try String(contentsOf: sourceURL, encoding: .utf8)
            XCTAssertFalse(
                source.contains("PluginHTTPClient.ensureNetworkAccessIsAllowed"),
                "\(sourceURL.lastPathComponent) must remain loadable by the declared TypeWhisper 1.6.0 host"
            )
        }
    }

    func testLocalNetworkPolicyAllowsNormalRuntime() {
        XCTAssertNoThrow(
            try CohereLocalNetworkAccessPolicy.ensureAccessIsAllowed(arguments: ["TypeWhisper"])
        )
    }

    func testLocalNetworkPolicyBlocksScreenshotAutomation() {
        XCTAssertThrowsError(
            try CohereLocalNetworkAccessPolicy.ensureAccessIsAllowed(
                arguments: ["TypeWhisper", "--store-screenshots"]
            )
        ) { error in
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    func testHubFileDownloadSucceedsOnFirstAttemptWithoutSnapshotCache() async throws {
        CohereDownloadURLProtocol.requestRecorder.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CohereDownloadURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let temporaryDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cohere-first-download-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        let destination = temporaryDirectory.appendingPathComponent("model.gguf")
        let progressRecorder = CohereDownloadProgressRecorder()

        try await CohereLocalModelAssets.downloadHubFile(
            session: session,
            host: try XCTUnwrap(URL(string: "https://cohere-download.test")),
            repositoryId: "owner/model",
            revision: "0123456789012345678901234567890123456789",
            fileName: "model.gguf",
            destination: destination,
            bearerToken: "  hf_first_download  ",
            progressScale: 0.98
        ) { progress in
            progressRecorder.record(progress)
        }

        XCTAssertEqual(try Data(contentsOf: destination), CohereDownloadURLProtocol.payload)
        let request = try XCTUnwrap(
            CohereDownloadURLProtocol.requestRecorder.recordedRequests.first
        )
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://cohere-download.test/owner/model/resolve/0123456789012345678901234567890123456789/model.gguf"
        )
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer hf_first_download"
        )
        XCTAssertEqual(
            try XCTUnwrap(progressRecorder.lastValue),
            0.98,
            accuracy: 0.000_001
        )
    }

    func testSelectingAnotherModelStopsServerThatIsStillStarting() async throws {
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": CohereLocalPlugin.fastModel.id],
            shouldRestoreLoadedModelsPassively: false
        )
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )
        for relativePath in [CohereLocalPlugin.fastModel.fileName]
            + CohereLocalModelAssets.sharedRequiredRelativePaths {
            let url = assets.rootDirectory.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("test".utf8).write(to: url)
        }

        let childPIDFile = assets.cacheDirectory.appendingPathComponent("test-child.pid")
        // Rename into place so the test never reads a created but still empty
        // PID file, even when the model switch stops the child right away.
        let runtimeScript = """
            #!/bin/sh
            echo $$ > "$CRISPASR_CACHE_DIR/test-child.pid.tmp"
            /bin/mv "$CRISPASR_CACHE_DIR/test-child.pid.tmp" "$CRISPASR_CACHE_DIR/test-child.pid"
            exec /bin/sleep 60
            """
        try Data(runtimeScript.utf8).write(to: assets.runtimeExecutableURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: assets.runtimeExecutableURL.path
        )

        let loadTask = Task {
            await plugin.loadModel(allowDownloads: false)
        }
        let startupDeadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: childPIDFile.path),
              Date() < startupDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: childPIDFile.path))

        plugin.selectModel(CohereLocalPlugin.compactModel.id)
        await loadTask.value

        XCTAssertEqual(plugin.selectedModelId, CohereLocalPlugin.compactModel.id)
        XCTAssertEqual(plugin.modelState, .notLoaded)
        let childPIDText = try String(contentsOf: childPIDFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let childPID = try XCTUnwrap(pid_t(childPIDText))
        XCTAssertEqual(kill(childPID, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    func testDownloadedModelRequiresEveryPinnedAsset() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )
        XCTAssertFalse(assets.isInstalled)

        for relativePath in [CohereLocalPlugin.fastModel.fileName]
            + CohereLocalModelAssets.sharedRequiredRelativePaths {
            let url = assets.rootDirectory.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("test".utf8).write(to: url)
        }

        XCTAssertTrue(assets.isInstalled)

        try FileManager.default.removeItem(
            at: assets.runtimeLibraryURL
        )
        XCTAssertFalse(assets.isInstalled)
    }

    func testMissingDownloadBytesCountsOnlyAssetsThatNeedDownloading() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let model = CohereLocalPlugin.fastModel
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: model
        )
        let runtimeBytes = CohereLocalRuntime.transcribe032026.archiveSize * 3

        XCTAssertEqual(
            assets.missingDownloadBytes(needsModel: true, needsVAD: true),
            model.fileSize + CohereLocalModelAssets.vadSize + runtimeBytes
        )
        XCTAssertEqual(
            assets.missingDownloadBytes(needsModel: false, needsVAD: true),
            CohereLocalModelAssets.vadSize + runtimeBytes
        )
        XCTAssertEqual(assets.largestStagedBytes(needsModel: true, needsVAD: true), model.fileSize)
        XCTAssertEqual(
            assets.largestStagedBytes(needsModel: false, needsVAD: true),
            CohereLocalRuntime.transcribe032026.archiveSize
        )
    }

    func testInterruptedRuntimeInstallFilesAreRemovedBeforeDownload() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )
        let archive = assets.runtimeRootDirectory
            .appendingPathComponent(".download-\(UUID().uuidString)-crispasr-macos.tar.gz")
        let staging = assets.runtimeRootDirectory
            .appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: archive)
        try FileManager.default.createDirectory(
            at: assets.runtimeDirectory,
            withIntermediateDirectories: true
        )
        try Data("runtime".utf8).write(to: assets.runtimeExecutableURL)

        assets.removeInterruptedRuntimeInstallFiles()

        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.runtimeExecutableURL.path))
    }

    func testLegacySharedModelDirectoryMigratesToNeutralDirectory() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )
        try FileManager.default.createDirectory(
            at: assets.legacyRootDirectory,
            withIntermediateDirectories: true
        )
        let legacyMarker = assets.legacyRootDirectory.appendingPathComponent("marker")
        try Data("legacy".utf8).write(to: legacyMarker)

        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.rootDirectory.path))
        XCTAssertFalse(assets.isInstalled)

        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: assets.rootDirectory.appendingPathComponent("marker").path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: assets.legacyRootDirectory.path)
        )
    }

    func testDownloadedModelCatalogAndDeletion() async throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )

        for relativePath in [CohereLocalPlugin.fastModel.fileName]
            + CohereLocalModelAssets.sharedRequiredRelativePaths {
            let url = assets.rootDirectory.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("test".utf8).write(to: url)
        }

        XCTAssertEqual(plugin.downloadedModels.map(\.id), [CohereLocalPlugin.fastModel.id])

        try await plugin.deleteDownloadedModel(CohereLocalPlugin.fastModel.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.rootDirectory.path))
        XCTAssertTrue(plugin.downloadedModels.isEmpty)
        XCTAssertEqual(plugin.selectedModelId, CohereLocalPlugin.defaultModel.id)
        XCTAssertEqual(
            host.userDefault(forKey: "selectedModel") as? String,
            CohereLocalPlugin.defaultModel.id
        )
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
    }

    func testCatalogOffersAllQuantizationModels() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.availableModels.map(\.id), CohereLocalPlugin.models.map(\.id))
        XCTAssertEqual(plugin.selectedModelId, CohereLocalPlugin.defaultModel.id)

        plugin.selectModel(CohereLocalPlugin.compactModel.id)

        XCTAssertEqual(plugin.selectedModelId, CohereLocalPlugin.compactModel.id)
        XCTAssertEqual(
            host.userDefault(forKey: "selectedModel") as? String,
            CohereLocalPlugin.compactModel.id
        )
    }

    func testDeletingOneVariantPreservesOtherModelAndSharedRuntime() async throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)
        let fastAssets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )
        let compactAssets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.compactModel
        )

        for relativePath in CohereLocalModelAssets.sharedRequiredRelativePaths {
            let url = fastAssets.rootDirectory.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("test".utf8).write(to: url)
        }
        try Data("fast".utf8).write(to: fastAssets.modelFileURL)
        try Data("compact".utf8).write(to: compactAssets.modelFileURL)
        XCTAssertTrue(fastAssets.isInstalled)
        XCTAssertTrue(compactAssets.isInstalled)

        try await plugin.deleteDownloadedModel(CohereLocalPlugin.compactModel.id)

        XCTAssertTrue(fastAssets.isInstalled)
        XCTAssertFalse(compactAssets.isInstalled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fastAssets.runtimeExecutableURL.path))
    }

    func testPassiveRestoreWithMissingAssetsPreservesSelectionAndState() async throws {
        let host = try PluginTestHostServices(
            defaults: ["loadedModel": CohereLocalPlugin.fastModel.id,
                       "selectedModel": CohereLocalPlugin.compactModel.id],
            shouldRestoreLoadedModelsPassively: false
        )
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        host.shouldRestoreLoadedModelsPassively = true

        await plugin.restoreLoadedModel(passively: true)

        XCTAssertEqual(plugin.modelState, .notLoaded)
        XCTAssertEqual(plugin.selectedModelId, CohereLocalPlugin.compactModel.id)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, CohereLocalPlugin.fastModel.id)
        XCTAssertEqual(host.capabilitiesChangedCount, 0)
    }

    func testDownloadRefusedByHostReportsReasonBeforeTouchingAssets() async throws {
        let reason = "Your organization does not allow model downloads."
        let host = try PluginTestHostServices(
            shouldRestoreLoadedModelsPassively: false,
            modelDownloadRefusal: reason
        )
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )

        await plugin.loadModel()

        XCTAssertEqual(plugin.modelState, .error(reason))
        XCTAssertEqual(plugin.currentSettingsActivity?.message, reason)
        XCTAssertEqual(plugin.currentSettingsActivity?.isError, true)
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        // The download creates the asset directory before its first request.
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.rootDirectory.path))
    }

    func testDownloadRefusalStillStartsInstalledModel() async throws {
        let reason = "Your organization does not allow model downloads."
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": CohereLocalPlugin.fastModel.id],
            shouldRestoreLoadedModelsPassively: false,
            modelDownloadRefusal: reason
        )
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.fastModel
        )
        for relativePath in [CohereLocalPlugin.fastModel.fileName]
            + CohereLocalModelAssets.sharedRequiredRelativePaths {
            let url = assets.rootDirectory.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("test".utf8).write(to: url)
        }
        // A runtime that exits right away shows the load got past the download step.
        try Data("#!/bin/sh\nexit 3\n".utf8).write(to: assets.runtimeExecutableURL)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: assets.runtimeExecutableURL.path
        )

        await plugin.loadModel()

        guard case .error(let message) = plugin.modelState else {
            return XCTFail("The fixture runtime must fail to start")
        }
        XCTAssertTrue(
            message.hasPrefix(CohereLocalPluginError.runtimeExited("").localizedDescription),
            message
        )
        XCTAssertTrue(assets.isInstalled)
    }

    func testPassiveRestorePolicyIsDeclaredForExternalPlugin() throws {
        let plugin = CohereLocalPlugin()
        let lifecycleAwarePlugin: any HostModelLifecyclePolicyAwarePlugin = plugin
        XCTAssertEqual(type(of: lifecycleAwarePlugin).pluginId, CohereLocalPlugin.pluginId)

        let host = try PluginTestHostServices(
            defaults: ["loadedModel": CohereLocalPlugin.fastModel.id],
            shouldRestoreLoadedModelsPassively: false
        )
        plugin.activate(host: host)

        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(plugin.modelState, .notLoaded)
    }

    func testPinnedModelRevisionAndFiles() {
        XCTAssertEqual(
            CohereLocalModelAssets.modelRevision,
            "2242638d5dfecc6f1dbe6c3a8713b97deb2e150f"
        )
        XCTAssertEqual(CohereLocalPlugin.models.map(\.id), [
            "cohere-transcribe-2-q5_k",
            "cohere-transcribe-2-q8_0",
            "cohere-transcribe-2-nano-q8_0",
            "cohere-transcribe-03-2026-q4_k",
            "cohere-transcribe-03-2026-q5_0",
            "cohere-transcribe-03-2026-q6_k",
            "cohere-transcribe-03-2026-q8_0",
        ])
        XCTAssertEqual(
            CohereLocalPlugin.compactModel.sha256,
            "2931fc0ac6d6708eef5389aadf1ebd5eec7b8e764bac385be585e910c0e7b410"
        )
        XCTAssertEqual(
            CohereLocalPlugin.fastModel.sha256,
            "a09696c5cc2ed5052bf290c4f2beb35abc69c0d6986842042d92bebb22c9184e"
        )
        XCTAssertEqual(
            CohereLocalPlugin.q6Model.sha256,
            "0ad2634e0ba34efa38a47d4fd4cf34d7a2d738d8486d83b8d5a178f823109c52"
        )
        XCTAssertEqual(
            CohereLocalPlugin.q8Model.sha256,
            "c8620cb182a7c04e311e6c24e478b94f7ecd7f1b5230bf39fffa8daf94644f51"
        )
        XCTAssertEqual(
            CohereLocalModelAssets.vadRevision,
            "9ffd54a1e1ee413ddf265af9913beaf518d1639b"
        )
        XCTAssertEqual(
            CohereLocalRuntime.transcribe032026.archiveSHA256,
            "78397afd5aef2dbd6fa73f8d60800dd4d5725589fb4b04800efd2fb3ff88930c"
        )
        XCTAssertEqual(CohereLocalRuntime.transcribe032026.version, "0.8.24")
        XCTAssertEqual(CohereLocalRuntime.transcribe032026.directoryName, "crispasr-macos")
        XCTAssertEqual(
            CohereLocalPlugin.transcribe2Model.sha256,
            "f13ebce25f139a2cff7055b185a54238bc63f47f849ca41cedc5592a9761bb41"
        )
        XCTAssertEqual(
            CohereLocalPlugin.transcribe2Q8Model.sha256,
            "4f9e7fa9b5af1f4f993d6984f2218ffa38502a8578dc821f99aecefbea561820"
        )
        XCTAssertEqual(
            CohereLocalPlugin.transcribe2NanoModel.sha256,
            "190d17c4cc5eb57cea55d4b8dae41ec1c033c6f7e8a7bd1efcd526d0cc4e9037"
        )
        for model in CohereLocalPlugin.models where model.family == .transcribe032026 {
            XCTAssertEqual(model.repositoryId, CohereLocalModelAssets.modelRepositoryId, model.id)
            XCTAssertEqual(model.revision, CohereLocalModelAssets.modelRevision, model.id)
        }
        XCTAssertEqual(CohereLocalPlugin.transcribe2NanoModel.repositoryId, CohereLocalPlugin.transcribe2NanoRepositoryId)
        XCTAssertNotEqual(CohereLocalRuntime.transcribe2.directoryName, CohereLocalRuntime.transcribe032026.directoryName)
    }

    // MARK: - Transcribe 2

    func testFamiliesPickBackendVADAndLanguageDetection() {
        let legacy = CohereLocalModelFamily.transcribe032026
        let transcribe2 = CohereLocalModelFamily.transcribe2

        XCTAssertEqual(legacy.backend, "cohere")
        XCTAssertEqual(transcribe2.backend, "cohere_v2")
        XCTAssertEqual(
            legacy.serverArguments(vadModelPath: "/vad.bin"),
            ["--vad", "--vad-model", "/vad.bin", "--strict-pipeline", "--require-vad"]
        )
        XCTAssertEqual(transcribe2.serverArguments(vadModelPath: "/vad.bin"), ["--transcript-mode", "clean"])
        XCTAssertFalse(legacy.detectsLanguage)
        XCTAssertTrue(transcribe2.detectsLanguage)
        XCTAssertFalse(legacy.returnsWordTimes)
        XCTAssertTrue(transcribe2.returnsWordTimes)
        XCTAssertEqual(legacy.runtime, .transcribe032026)
        XCTAssertEqual(transcribe2.runtime, .transcribe2)
    }

    func testRequestLanguageSendsAutoOnlyForTranscribe2() {
        XCTAssertEqual(CohereLocalPlugin.requestLanguage(for: "de-DE", family: .transcribe2), "de")
        XCTAssertEqual(CohereLocalPlugin.requestLanguage(for: nil, family: .transcribe2), "auto")
        XCTAssertEqual(CohereLocalPlugin.requestLanguage(for: "auto", family: .transcribe2), "auto")
        XCTAssertEqual(CohereLocalPlugin.requestLanguage(for: "ru", family: .transcribe2), "auto")
        XCTAssertEqual(CohereLocalPlugin.requestLanguage(for: "fr", family: .transcribe032026), "fr")
        XCTAssertNil(CohereLocalPlugin.requestLanguage(for: nil, family: .transcribe032026))
        XCTAssertNil(CohereLocalPlugin.requestLanguage(for: "auto", family: .transcribe032026))
    }

    func testHostPicksTheLanguageOnlyFor03_2026() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, CohereLocalPlugin.transcribe2Model.id)
        XCTAssertEqual(plugin.languagesForHostDetection, [])
        plugin.selectModel(CohereLocalPlugin.transcribe2NanoModel.id)
        XCTAssertEqual(plugin.languagesForHostDetection, [])
        plugin.selectModel(CohereLocalPlugin.fastModel.id)
        XCTAssertEqual(plugin.languagesForHostDetection, CohereLocalPlugin.supportedLanguageCodes)
    }

    func testSaved03_2026SelectionSurvivesTheNewDefault() throws {
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": CohereLocalPlugin.fastModel.id],
            shouldRestoreLoadedModelsPassively: false
        )
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, CohereLocalPlugin.fastModel.id)
        XCTAssertEqual(CohereLocalPlugin.defaultModel, CohereLocalPlugin.transcribe2Model)
    }

    func testTranscribe2NeedsItsOwnRuntimeAndNoVAD() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let assets = CohereLocalModelAssets(
            pluginDataDirectory: host.pluginDataDirectory,
            model: CohereLocalPlugin.transcribe2Model
        )
        XCTAssertEqual(assets.requiredRelativePaths, [
            "cohere-transcribe-2-q5_k.gguf",
            "Runtime/\(CohereLocalRuntime.transcribe2.directoryName)/crispasr",
            "Runtime/\(CohereLocalRuntime.transcribe2.directoryName)/libc2pa_c.dylib",
        ])

        // 03-2026's runtime and the VAD model alone don't make Transcribe 2 runnable.
        for relativePath in [assets.model.fileName] + CohereLocalModelAssets.sharedRequiredRelativePaths {
            let url = assets.rootDirectory.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("test".utf8).write(to: url)
        }
        XCTAssertFalse(assets.isInstalled)

        try FileManager.default.createDirectory(at: assets.runtimeDirectory, withIntermediateDirectories: true)
        try Data("runtime".utf8).write(to: assets.runtimeExecutableURL)
        XCTAssertFalse(assets.isInstalled, "The runtime needs its dylib next to the binary")

        for fileName in CohereLocalRuntime.transcribe2.requiredFileNames {
            try Data("runtime".utf8).write(to: assets.runtimeDirectory.appendingPathComponent(fileName))
        }
        XCTAssertTrue(assets.isInstalled)
        XCTAssertEqual(
            assets.missingDownloadBytes(needsModel: true, needsVAD: false),
            CohereLocalPlugin.transcribe2Model.fileSize
        )
    }

    func testDeletingTheLastTranscribe2ModelRemovesOnlyItsRuntime() async throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)
        let legacyAssets = CohereLocalModelAssets(pluginDataDirectory: host.pluginDataDirectory, model: CohereLocalPlugin.fastModel)
        let newAssets = CohereLocalModelAssets(pluginDataDirectory: host.pluginDataDirectory, model: CohereLocalPlugin.transcribe2NanoModel)
        for assets in [legacyAssets, newAssets] {
            for relativePath in assets.requiredRelativePaths {
                let url = assets.rootDirectory.appendingPathComponent(relativePath)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("test".utf8).write(to: url)
            }
        }
        XCTAssertTrue(legacyAssets.isInstalled)
        XCTAssertTrue(newAssets.isInstalled)

        try await plugin.deleteDownloadedModel(CohereLocalPlugin.transcribe2NanoModel.id)

        XCTAssertTrue(legacyAssets.isInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newAssets.runtimeDirectory.path))
        XCTAssertEqual(plugin.downloadedModels.map(\.id), [CohereLocalPlugin.fastModel.id])
    }

    func testTranscribe2TakesTermsOnceTheVocabularyModelIsDownloaded() {
        for model in [CohereLocalPlugin.transcribe2Model, CohereLocalPlugin.transcribe2NanoModel] {
            XCTAssertEqual(
                CohereLocalPlugin.dictionaryTermsSupport(for: model, vocabularyModelIsDownloaded: true),
                .supported
            )
            XCTAssertEqual(
                CohereLocalPlugin.dictionaryTermsSupport(for: model, vocabularyModelIsDownloaded: false),
                .requiresPluginSetting
            )
        }
        XCTAssertEqual(CohereLocalPlugin().dictionaryTermsBudget.maxTerms, 256)
        // 03-2026 writes no word times to rescore with.
        XCTAssertEqual(
            CohereLocalPlugin.dictionaryTermsSupport(for: CohereLocalPlugin.fastModel, vocabularyModelIsDownloaded: true),
            .unsupported
        )
        XCTAssertEqual(
            CohereLocalPlugin.dictionaryTermsSupport(for: nil, vocabularyModelIsDownloaded: true),
            .unsupported
        )

        // Each term keeps the threshold of its mode.
        XCTAssertEqual(
            CohereLocalPlugin.vocabularyTerms(
                prompt: "ignored",
                dictionaryTermHints: [
                    PluginDictionaryTermHint(text: "CrispASR", ctcMinSimilarity: 0.8),
                    PluginDictionaryTermHint(text: "Zeuthen"),
                ]
            ),
            [
                CohereVocabularyRescoring.Term(text: "CrispASR", minSimilarity: 0.8),
                CohereVocabularyRescoring.Term(text: "Zeuthen", minSimilarity: nil),
            ]
        )
        XCTAssertEqual(
            CohereLocalPlugin.vocabularyTerms(prompt: "TypeWhisper, Cohere", dictionaryTermHints: []).map(\.text),
            ["TypeWhisper", "Cohere"]
        )
    }

    func testModelLoadTakesTheVocabularyModelAlongOnceTranscriptionsHadTerms() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let nano = CohereLocalPlugin.transcribe2NanoModel
        XCTAssertFalse(CohereLocalPlugin.loadsVocabularyModel(with: nano, host: host))

        CohereLocalPlugin.rememberTermsInUse(true, host: host)
        XCTAssertTrue(CohereLocalPlugin.loadsVocabularyModel(with: nano, host: host))
        XCTAssertTrue(CohereLocalPlugin.loadsVocabularyModel(with: CohereLocalPlugin.transcribe2Model, host: host))
        // 03-2026 ignores terms.
        XCTAssertFalse(CohereLocalPlugin.loadsVocabularyModel(with: CohereLocalPlugin.fastModel, host: host))

        CohereLocalPlugin.rememberTermsInUse(false, host: host)
        XCTAssertFalse(CohereLocalPlugin.loadsVocabularyModel(with: nano, host: host))
    }

    func testTokenTimingsFollowCohereWordsOrRefuse() throws {
        let timings = try XCTUnwrap(CohereVocabularyRescoring.tokenTimings(
            text: "Ask Pratic – today.",
            words: [("Ask", 0.1, 0.3), ("Pratic", 0.3, 0.8), ("today.", 0.9, 1.2)]
        ))
        XCTAssertEqual(timings.map(\.token), ["\u{2581}Ask", "\u{2581}Pratic", "\u{2581}–", "\u{2581}today."])
        XCTAssertEqual(timings.map(\.startTime), [0.1, 0.3, 0.8, 0.9])
        XCTAssertEqual(timings.map(\.endTime), [0.3, 0.8, 0.8, 1.2])

        // Words that do not spell the text, as for Japanese without spaces, skip the rescoring.
        XCTAssertNil(CohereVocabularyRescoring.tokenTimings(
            text: "今日は晴れです。",
            words: [("今日", 0, 0.4), ("は", 0.4, 0.5), ("晴れ", 0.5, 0.9), ("です。", 0.9, 1.2)]
        ))
        XCTAssertNil(CohereVocabularyRescoring.tokenTimings(text: "Ask Pratic", words: [("Ask", 0, 0.3)]))
    }

    /// Cohere's word timings carry confidence 1, which FluidAudio's confident-word gate reads as
    /// "heard for sure", so the rescorer's settings turn the gate off.
    func testRescorerSettingsTurnOffTheConfidentWordGate() throws {
        let timings = try XCTUnwrap(CohereVocabularyRescoring.tokenTimings(
            text: "Zuthan Marina", words: [("Zuthan", 0, 0.4), ("Marina", 0.4, 0.9)]
        ))
        XCTAssertEqual(timings.map(\.confidence), [1, 1])
        XCTAssertFalse(CohereVocabularyRescoring.rescorerConfig.confidentWordBiasGate)
        XCTAssertFalse(CohereVocabularyRescoring.rescorerConfig.spotterRescueEnabled)
    }

    /// With the same CTC evidence for every token, only the term's bonus can turn "Zuthan" into
    /// "Zeuthen". The confident-word gate would take that bonus away from Cohere's words.
    func testInstalledVocabularyModelGivesTermsTheirBonus() async throws {
        guard CohereVocabularyModel.isDownloaded else {
            throw XCTSkip("Install the vocabulary model to run Core ML inference")
        }
        let model = CohereVocabularyModel()
        defer { model.unload() }
        let loaded = try await model.resources(for: [CohereVocabularyRescoring.Term(text: "Zeuthen", minSimilarity: nil)])
        let resources = try XCTUnwrap(loaded)
        let text = "Book a table at the Zuthan Marina."
        let timings = try XCTUnwrap(CohereVocabularyRescoring.tokenTimings(text: text, words: [
            ("Book", 0, 0.3), ("a", 0.3, 0.4), ("table", 0.4, 0.8), ("at", 0.8, 0.9),
            ("the", 0.9, 1.0), ("Zuthan", 1.0, 1.6), ("Marina.", 1.6, 2.2),
        ]))
        let classes = resources.spotter.blankId + 1
        let frame = [Float](repeating: -log(Float(classes)), count: classes)
        let candidate = CohereVocabularyRescoring.rescoredCandidate(
            transcript: text,
            tokenTimings: timings,
            logProbs: Array(repeating: frame, count: 30),
            frameDuration: 0.08,
            rescorer: resources.rescorer,
            vocabulary: resources.vocabulary
        )
        XCTAssertEqual(candidate, "Book a table at the Zeuthen Marina.")
    }

    func testGuardKeepsKnownWordsAndAcceptsMisspelledTerms() {
        let known: Set<String> = ["send", "the", "results", "to", "anna", "sent", "patch", "if"]
        let isKnown = { (word: String) in known.contains(word.lowercased()) }
        XCTAssertEqual(
            CohereVocabularyGuard.filter(
                original: "Send the results to Anna Zeuten.",
                rescored: "Send the results to Anna Zeuthen",
                isKnownWord: isKnown
            ),
            "Send the results to Anna Zeuthen."
        )
        XCTAssertEqual(
            CohereVocabularyGuard.filter(original: "Tasmine sent it.", rescored: "Tasmeen it.", isKnownWord: isKnown),
            "Tasmine sent it."
        )
        // Line breaks outside the change stay.
        XCTAssertEqual(
            CohereVocabularyGuard.filter(
                original: "Send the results.\n\nTo Anna Zeuten.",
                rescored: "Send the results. To Anna Zeuthen",
                isKnownWord: isKnown
            ),
            "Send the results.\n\nTo Anna Zeuthen."
        )
        // Neighbouring words replaced one by one keep their own punctuation.
        XCTAssertEqual(
            CohereVocabularyGuard.filter(original: "Zeuten! Pratic.", rescored: "Zeuthen Praatik", isKnownWord: isKnown),
            "Zeuthen! Praatik."
        )
        XCTAssertEqual(
            CohereVocabularyGuard.filter(original: "Zeuten!\n\nPratic.", rescored: "Zeuthen Praatik", isKnownWord: isKnown),
            "Zeuthen!\n\nPraatik."
        )
        // A change may add symbols to a term but not drop any.
        XCTAssertTrue(CohereVocabularyGuard.accepts(replaced: ["ABC"], replacement: ["ABC+"], isKnownWord: isKnown))
        XCTAssertFalse(CohereVocabularyGuard.accepts(replaced: ["ABC+"], replacement: ["ABC"], isKnownWord: isKnown))
        XCTAssertFalse(CohereVocabularyGuard.accepts(replaced: ["ABC++"], replacement: ["ABC+"], isKnownWord: isKnown))
    }

    private static let guardKnownWords: Set<String> = [
        "thanks", "i", "will", "send", "it", "tonight", "sent", "guten", "morgen", "wie", "geht", "es",
        "mit", "maximalen", "verbindungen", "hi", "my", "name", "is", "annalise", "kristof", "talked", "to",
        "soon", "about", "ask", "a", "friend", "rendite", "stieg", "um", "postgres", "and", "redis",
    ]

    private func guarded(_ original: String, _ rescored: String, names: Set<String> = []) -> String {
        CohereVocabularyGuard.filter(original: original, rescored: rescored, personalNames: names) {
            Self.guardKnownWords.contains($0.lowercased())
        }
    }

    /// With "Evander Media" in the dictionary, the rescoring wrote "Thanks Evander Media will":
    /// the name only lost its comma, so it may not vouch for the word after it.
    func testGuardKeepsTheWordAfterANameThatOnlyLostItsComma() {
        XCTAssertEqual(
            guarded("Thanks Evander, I will send it tonight.", "Thanks Evander Media will send it tonight"),
            "Thanks Evander, I will send it tonight."
        )
        XCTAssertEqual(
            guarded("Thanks, Nayam. I will send it tonight.", "Thanks, Niamh I will send it tonight"),
            "Thanks, Niamh. I will send it tonight."
        )
    }

    /// "Tasmeen" spells the "a" that follows the name, but so would almost any term.
    func testGuardDoesNotLetAShortWordVouchForAChange() {
        XCTAssertEqual(guarded("Ask Tasmine, a friend.", "Ask Tasmeen friend."), "Ask Tasmine, a friend.")
        XCTAssertEqual(guarded("Ask Tasmine, a friend.", "Ask Tasmeen, a friend."), "Ask Tasmeen, a friend.")
    }

    func testGuardKeepsFrequentAndLowerCaseWords() {
        XCTAssertTrue(CohereCommonWords.contains("Morgen."))
        XCTAssertEqual(
            guarded("Guten Morgen. Wie geht es?", "Guten Jürgen Wie geht es?", names: ["Morgen"]),
            "Guten Morgen. Wie geht es?"
        )
        XCTAssertEqual(guarded("mit maximalen Verbindungen", "mit Maximilian Verbindungen"), "mit maximalen Verbindungen")
    }

    /// The model often hears a rare name as another name the spell checker knows, so a rare known
    /// word stays open when it names a person in its sentence.
    func testGuardLetsARareKnownNameBecomeTheTerm() {
        XCTAssertFalse(CohereCommonWords.isEmpty)
        XCTAssertFalse(CohereCommonWords.contains("Annalise"))
        XCTAssertEqual(
            guarded("Hi, my name is Annalise.", "Hi, my name is Anneliese", names: ["Annalise"]),
            "Hi, my name is Anneliese."
        )
        XCTAssertEqual(
            guarded("Thanks, Kristof. I will", "Thanks, Krzysztof I will", names: ["Kristof"]),
            "Thanks, Krzysztof. I will"
        )
        XCTAssertEqual(guarded("Thanks, Kristof. I will", "Thanks, Krzysztof I will"), "Thanks, Kristof. I will")
    }

    /// Rare known words that name no person, such as German nouns or product names, stay.
    func testGuardKeepsRareKnownWordsThatNameNoPerson() {
        XCTAssertFalse(CohereCommonWords.contains("Rendite"))
        XCTAssertEqual(guarded("Die Rendite stieg um 3,5%.", "Die Henrike stieg um 3,5%."), "Die Rendite stieg um 3,5%.")
        XCTAssertEqual(
            guarded("Postgres and Redis.", "PostgreSQL and Redis.", names: ["Redis"]),
            "Postgres and Redis."
        )
    }

    func testPersonalNamesComeFromTheSentence() {
        XCTAssertTrue(CohereVocabularyGuard.personalNames(in: "Thanks, Kristof. I will call you.", language: "en").contains("Kristof"))
        XCTAssertEqual(CohereVocabularyGuard.personalNames(in: "Die Miete kostet 850 Euro pro Monat.", language: "de"), [])
    }

    func testGuardJoinsANameHeardInPiecesOnlyWithoutPunctuationBetween() {
        XCTAssertTrue(CohereCommonWords.contains("soon"))
        XCTAssertEqual(
            guarded("I talked to Aluwa soon about it.", "I talked to Oluwaseun about it"),
            "I talked to Oluwaseun about it."
        )
        XCTAssertEqual(
            guarded("I talked to Aluwa, soon about it.", "I talked to Oluwaseun about it"),
            "I talked to Aluwa, soon about it."
        )
        XCTAssertEqual(
            guarded("I talked to Aluwa\nsoon about it.", "I talked to Oluwaseun about it"),
            "I talked to Aluwa\nsoon about it."
        )
        // Only the punctuation around the replaced words is carried over, so the comma between
        // two unknown words would be lost.
        XCTAssertEqual(guarded("I talked to Kay, Mana about it.", "I talked to Kaimana about it"), "I talked to Kay, Mana about it.")
        XCTAssertEqual(guarded("I talked to Kay— Mana about it.", "I talked to Kaimana about it"), "I talked to Kay— Mana about it.")
        XCTAssertEqual(guarded("I talked to Kay—+ Mana about it.", "I talked to Kaimana about it"), "I talked to Kay—+ Mana about it.")
        XCTAssertEqual(guarded("I talked to Kay +—Mana about it.", "I talked to Kaimana about it"), "I talked to Kay +—Mana about it.")
        XCTAssertEqual(guarded("I talked to Kay Mana about it.", "I talked to Kaimana about it"), "I talked to Kaimana about it.")
        XCTAssertEqual(guarded("Tasmine sent it.", "Tasmeen it."), "Tasmine sent it.")
    }

    @MainActor
    func testSpellCheckUsesTheUsersLanguagesWhenTheLanguageIsAuto() throws {
        try XCTSkipUnless(NSSpellChecker.shared.availableLanguages.contains("de"))
        let auto = CohereVocabularyGuard.spellCheckLanguages(for: "auto", preferredLanguages: ["de-DE"])
        XCTAssertEqual(auto.first, "de")
        XCTAssertEqual(auto, CohereVocabularyGuard.spellCheckLanguages(for: nil, preferredLanguages: ["de-DE"]))
        XCTAssertEqual(CohereVocabularyGuard.spellCheckLanguages(for: "de", preferredLanguages: ["fr"]).first, "de")
    }

    func testJoiningMergesOnlyTermsSplitAtTheirOwnParts() {
        let terms = ["TypeWhisper", "CrispASR", "Everyday", "iPhone", "GPT4o", "MIT", "eGFR", "MaßStab", "ASP.NET", ".NET", "Brand™"]
        // The spell checker accepts words in capitals such as "EGFR".
        let known: Set<String> = ["mit", "egfr", "net", "brand"]
        let join = { (text: String) in
            CohereTermJoining.join(text, terms: terms) { known.contains($0.lowercased()) }
        }
        XCTAssertEqual(
            join("Type Whisper runs Crisp ASR's server. GPT 4o too."),
            "TypeWhisper runs CrispASR's server. GPT4o too."
        )
        XCTAssertEqual(join("I phone every day, type whisper."), "I phone every day, TypeWhisper.")
        XCTAssertEqual(join("Der Maß Stab"), "Der MaßStab")
        XCTAssertEqual(
            join("Typewhisper and Type-Whisper on Asp.net, EGFR"),
            "TypeWhisper and TypeWhisper on ASP.NET, eGFR"
        )
        // Known words keep their spelling, and terms with symbols at the edges are left out.
        XCTAssertEqual(CohereTermJoining.join("on Asp.net", terms: ["ASP.NET"]) { $0 == "Asp.net" }, "on Asp.net")
        XCTAssertEqual(join("Ich war mit Mit am MIT."), "Ich war mit Mit am MIT.")
        XCTAssertEqual(join("Use .NET and .NET. Brand™ net"), "Use .NET and .NET. Brand™ net")
        XCTAssertEqual(CohereTermJoining.join("Type Whisper", terms: []) { _ in false }, "Type Whisper")
    }

    func testCorrectionsReachTheSegments() {
        let known: Set<String> = ["send", "the", "results", "to", "anna", "then", "open", "type", "whisper", "bye"]
        let segments = [
            PluginTranscriptionSegment(text: "Send the results to Anna Zeuten.", start: 0, end: 2),
            PluginTranscriptionSegment(text: "Then open Type", start: 2, end: 3),
            PluginTranscriptionSegment(text: "Whisper.", start: 3, end: 3.5),
            PluginTranscriptionSegment(text: "Bye.", start: 3.5, end: 4),
        ]
        let words = [
            PluginWordTiming(text: "Anna", start: 1.2, end: 1.5),
            PluginWordTiming(text: "Zeuten.", start: 1.5, end: 2),
            PluginWordTiming(text: "Type", start: 2.6, end: 3),
            PluginWordTiming(text: "Whisper.", start: 3, end: 3.5),
        ]
        let corrected = CohereLocalPlugin.corrected(
            "Send the results to Anna Zeuten. Then open Type Whisper. Bye.",
            rescored: "Send the results to Anna Zeuthen Then open Type Whisper. Bye.",
            segments: segments,
            words: ["Send", "the", "results", "to"].map { PluginWordTiming(text: $0, start: 0, end: 1) }
                + words.prefix(2)
                + ["Then", "open"].map { PluginWordTiming(text: $0, start: 2, end: 2.5) }
                + words.suffix(2)
                + [PluginWordTiming(text: "Bye.", start: 3.5, end: 4)],
            terms: ["Anna Zeuthen", "TypeWhisper"]
        ) { known.contains($0.lowercased()) }

        XCTAssertEqual(corrected.text, "Send the results to Anna Zeuthen. Then open TypeWhisper. Bye.")
        XCTAssertEqual(corrected.segments.map(\.text), [
            "Send the results to Anna Zeuthen.", "Then open TypeWhisper.", "Bye.",
        ])
        XCTAssertEqual(corrected.segments.map(\.start), [0, 2, 3.5])
        XCTAssertEqual(corrected.segments.map(\.end), [2, 3.5, 4])
        // A term joined across two segments merges them; two terms joined next to each other
        // stay in their own segments.
        let across = CohereSegmentCorrections.apply(
            from: "Open Type Whisper now.",
            to: "Open TypeWhisper now.",
            in: [
                PluginTranscriptionSegment(text: "Open Type", start: 0, end: 1),
                PluginTranscriptionSegment(text: "Whisper now.", start: 1, end: 3),
            ]
        )
        XCTAssertEqual(across?.map(\.text), ["Open TypeWhisper now."])
        XCTAssertEqual(across?.map(\.end), [3])
        let adjacent = CohereSegmentCorrections.apply(
            from: "Type Whisper Crisp ASR.",
            to: "TypeWhisper CrispASR.",
            in: [
                PluginTranscriptionSegment(text: "Type Whisper", start: 0, end: 1),
                PluginTranscriptionSegment(text: "Crisp ASR.", start: 3, end: 4),
            ]
        )
        XCTAssertEqual(adjacent?.map(\.text), ["TypeWhisper", "CrispASR."])
        XCTAssertEqual(adjacent?.map(\.end), [1, 4])
        // Neighbouring words replaced one by one keep their own times.
        let respelled = CohereSegmentCorrections.apply(
            from: "Zeuten Pratic.",
            to: "Zeuthen Praatik.",
            in: [
                PluginTranscriptionSegment(text: "Zeuten", start: 0, end: 1),
                PluginTranscriptionSegment(text: "Pratic.", start: 3, end: 4),
            ]
        )
        XCTAssertEqual(respelled?.map(\.text), ["Zeuthen", "Praatik."])
        XCTAssertEqual(respelled?.map(\.start), [0, 3])
        // So does a respelled word next to a joined term.
        let mixed = CohereSegmentCorrections.apply(
            from: "Zeuten Type Whisper.",
            to: "Zeuthen TypeWhisper.",
            in: [
                PluginTranscriptionSegment(text: "Zeuten", start: 0, end: 1),
                PluginTranscriptionSegment(text: "Type Whisper.", start: 3, end: 4),
            ]
        )
        XCTAssertEqual(mixed?.map(\.text), ["Zeuthen", "TypeWhisper."])
        XCTAssertEqual(mixed?.map(\.start), [0, 3])
        // Cohere times no dash, and the words still take the change.
        let dashed = CohereLocalPlugin.corrected(
            "Ask Pratic – today.",
            rescored: "Ask Praatik – today.",
            segments: [],
            words: [
                PluginWordTiming(text: "Ask", start: 0.1, end: 0.3),
                PluginWordTiming(text: "Pratic", start: 0.3, end: 0.8),
                PluginWordTiming(text: "today.", start: 0.9, end: 1.2),
            ],
            terms: ["Praatik"]
        ) { known.contains($0.lowercased()) }
        XCTAssertEqual(dashed.text, "Ask Praatik – today.")
        XCTAssertEqual(dashed.words.map(\.text), ["Ask", "Praatik", "today."])
        XCTAssertEqual(Array(corrected.words.suffix(5)), [
            PluginWordTiming(text: "Zeuthen.", start: 1.5, end: 2),
            PluginWordTiming(text: "Then", start: 2, end: 2.5),
            PluginWordTiming(text: "open", start: 2, end: 2.5),
            PluginWordTiming(text: "TypeWhisper.", start: 2.6, end: 3.5),
            PluginWordTiming(text: "Bye.", start: 3.5, end: 4),
        ])
    }

    func testVerboseResponseTakesWordsFromSegmentsOrTopLevel() throws {
        let crispAsr = Data(#"""
            {"task":"transcribe","language":"auto","duration":3.78,"text":"Hallo Welt.","segments":[
              {"id":0,"start":0.0,"end":0.9,"text":"Hallo Welt.","words":[
                {"word":"Hallo","start":0.0,"end":0.4},{"word":" Welt.","start":0.45,"end":0.9},{"word":" ","start":0.9,"end":0.9}]}]}
            """#.utf8)
        let parsed = try XCTUnwrap(CrispAsrServer.parseVerboseResponse(crispAsr))
        XCTAssertEqual(parsed.result.text, "Hallo Welt.")
        XCTAssertEqual(parsed.result.detectedLanguage, "auto")
        XCTAssertEqual(parsed.result.segments.count, 1)
        XCTAssertEqual(parsed.words, [
            PluginWordTiming(text: "Hallo", start: 0, end: 0.4),
            PluginWordTiming(text: "Welt.", start: 0.45, end: 0.9),
        ])

        let openAI = Data(#"{"text":"Hi","words":[{"word":"Hi","start":1,"end":2}],"segments":[]}"#.utf8)
        XCTAssertEqual(try XCTUnwrap(CrispAsrServer.parseVerboseResponse(openAI)).words, [
            PluginWordTiming(text: "Hi", start: 1, end: 2),
        ])
        XCTAssertNil(CrispAsrServer.parseVerboseResponse(Data(#"{"segments":[]}"#.utf8)))
    }

    func testWordTimesFormAsksForWordsAndSegments() {
        let body = String(
            decoding: CrispAsrServer.wordTimesFormBody(boundary: "B", modelId: "m", language: "auto", wavData: Data("RIFF".utf8)),
            as: UTF8.self
        )
        for (name, value) in [
            ("model", "m"),
            ("response_format", "verbose_json"),
            ("timestamp_granularities[]", "word"),
            ("timestamp_granularities[]", "segment"),
            ("language", "auto"),
        ] {
            XCTAssertTrue(body.contains("name=\"\(name)\"\r\n\r\n\(value)\r\n"), name)
        }
        XCTAssertTrue(body.hasSuffix("RIFF\r\n--B--\r\n"))
    }

    func testLoadsStoredHuggingFaceTokenOnActivation() throws {
        let host = try PluginTestHostServices(
            secrets: [PluginHuggingFaceTokenHelper.storageKey: "hf_cohere_saved"],
            shouldRestoreLoadedModelsPassively: false
        )
        let plugin = CohereLocalPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.huggingFaceToken, "hf_cohere_saved")
    }

    func testStoresAndClearsHuggingFaceTokenSecret() throws {
        let host = try PluginTestHostServices(shouldRestoreLoadedModelsPassively: false)
        let plugin = CohereLocalPlugin()
        plugin.activate(host: host)

        plugin.setHuggingFaceToken("  hf_cohere_saved  ")
        XCTAssertEqual(plugin.huggingFaceToken, "hf_cohere_saved")
        XCTAssertEqual(
            host.loadSecret(key: PluginHuggingFaceTokenHelper.storageKey),
            "hf_cohere_saved"
        )

        plugin.clearHuggingFaceToken()
        XCTAssertNil(plugin.huggingFaceToken)
        XCTAssertEqual(
            host.loadSecret(key: PluginHuggingFaceTokenHelper.storageKey),
            ""
        )
    }

    func testValidatesHuggingFaceTokenAgainstWhoAmIEndpoint() async throws {
        let plugin = CohereLocalPlugin()
        let requestRecorder = RequestRecorder()

        let isValid = await plugin.validateHuggingFaceToken("hf_cohere_test") { request in
            await requestRecorder.set(request)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(#"{"name":"typewhisper","type":"user"}"#.utf8), response)
        }

        XCTAssertTrue(isValid)
        let recordedRequest = await requestRecorder.get()
        let request = try XCTUnwrap(recordedRequest)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer hf_cohere_test"
        )
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://huggingface.co/api/whoami-v2"
        )
        XCTAssertEqual(request.httpMethod, "GET")
    }

    func testGermanLocalizationCoversCurrentSourceAndModelMetadata() throws {
        let pluginDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: pluginDirectory.appendingPathComponent("CohereLocalPlugin.swift"),
            encoding: .utf8
        )
        let catalogData = try Data(
            contentsOf: pluginDirectory.appendingPathComponent("Localizable.xcstrings")
        )
        let catalog = try XCTUnwrap(
            JSONSerialization.jsonObject(with: catalogData) as? [String: Any]
        )
        let catalogStrings = try XCTUnwrap(catalog["strings"] as? [String: Any])

        var requiredKeys = Set(
            CohereLocalPlugin.models.flatMap(\.localizationKeys)
        )
        requiredKeys.insert(CohereLocalPlugin.pluginName)

        let patterns = [
            #"String\(localized:\s*"([^"]+)""#,
            #"Text\(\s*"([^"]+)"\s*,\s*bundle:\s*bundle"#,
            #"localizedString\(\s*"([^"]+)""#,
        ]
        for pattern in patterns {
            let expression = try NSRegularExpression(pattern: pattern)
            let range = NSRange(source.startIndex..., in: source)
            for match in expression.matches(in: source, range: range) {
                guard let captureRange = Range(match.range(at: 1), in: source) else {
                    continue
                }
                requiredKeys.insert(String(source[captureRange]))
            }
        }

        let missingKeys = requiredKeys.filter { catalogStrings[$0] == nil }.sorted()
        XCTAssertEqual(missingKeys, [], "Missing localization keys: \(missingKeys)")

        let incompleteGermanKeys = requiredKeys.filter { key in
            guard
                let entry = catalogStrings[key] as? [String: Any],
                let localizations = entry["localizations"] as? [String: Any],
                let german = localizations["de"] as? [String: Any],
                let stringUnit = german["stringUnit"] as? [String: Any],
                stringUnit["state"] as? String == "translated",
                let value = stringUnit["value"] as? String,
                !value.isEmpty
            else {
                return true
            }
            return false
        }.sorted()
        XCTAssertEqual(
            incompleteGermanKeys,
            [],
            "Missing German translations: \(incompleteGermanKeys)"
        )

        let directUserFacingLiteralPatterns = [
            #"onProgress\(\s*""#,
            #"message:\s*""#,
        ]
        for pattern in directUserFacingLiteralPatterns {
            let expression = try NSRegularExpression(pattern: pattern)
            let range = NSRange(source.startIndex..., in: source)
            XCTAssertNil(
                expression.firstMatch(in: source, range: range),
                "User-facing status strings must use the plugin localization bundle"
            )
        }
    }

}
