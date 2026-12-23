import CryptoKit
import Foundation
import HuggingFace
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

/// A CrispASR release the plugin downloads, verifies and runs.
struct CohereLocalRuntime: Sendable, Equatable {
    let version: String
    let archiveName: String
    let archiveSize: Int64
    let archiveSHA256: String
    /// Folder under `Runtime/`. Each release gets its own, so a model family that needs a newer
    /// release never runs an older one that an earlier plugin version installed.
    let directoryName: String
    /// Files the archive's `crispasr-macos` folder has to contain.
    let requiredFileNames: [String]

    var archiveURL: URL {
        URL(string: "https://github.com/CrispStrobe/CrispASR/releases/download/v\(version)/\(archiveName)")!
    }

    /// The release plugin 1.1.0 installed into `Runtime/crispasr-macos` for 03-2026.
    static let transcribe032026 = CohereLocalRuntime(
        version: "0.8.24",
        archiveName: "crispasr-macos.tar.gz",
        archiveSize: 15_656_391,
        archiveSHA256: "78397afd5aef2dbd6fa73f8d60800dd4d5725589fb4b04800efd2fb3ff88930c",
        directoryName: "crispasr-macos",
        requiredFileNames: ["crispasr", "libc2pa_c.dylib"]
    )

    #if APPSTORE
    /// Files of the release that a model needs on disk: none, the plugin links the backend.
    private static let transcribe2FileNames: [String] = []
    #else
    private static let transcribe2FileNames = ["crispasr", "libc2pa_c.dylib"]
    #endif

    /// The first CrispASR release with the cohere_v2 backend. `Vendor/CrispASRCohere` of the
    /// App Store edition is built from the same release.
    static let transcribe2 = CohereLocalRuntime(
        version: "0.8.57",
        archiveName: "crispasr-macos.tar.gz",
        archiveSize: 19_327_448,
        archiveSHA256: "f2a9e7a78eb6bf75182b59f8a25ffb8969096eb107c29d6f39f7a407c6b54e8d",
        directoryName: "crispasr-macos-0.8.57",
        requiredFileNames: transcribe2FileNames
    )
}

struct CohereLocalModelAssets: Sendable {
    static let modelRepositoryId = "cstr/cohere-transcribe-03-2026-GGUF"
    static let modelRevision = "2242638d5dfecc6f1dbe6c3a8713b97deb2e150f"

    static let vadRepositoryId = "ggml-org/whisper-vad"
    static let vadRevision = "9ffd54a1e1ee413ddf265af9913beaf518d1639b"
    static let vadFileName = "ggml-silero-v6.2.0.bin"
    static let vadSize = Int64(885_098)
    static let vadSHA256 = "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"

    /// The files 03-2026 needs besides its model: the VAD model and the runtime plugin 1.1.0 installed.
    static let sharedRequiredRelativePaths = [
        "Auxiliary/\(vadFileName)",
        "Runtime/crispasr-macos/crispasr",
        "Runtime/crispasr-macos/libc2pa_c.dylib",
    ]
    /// Holds every model family; the name dates from plugin 1.1.0, which had only 03-2026.
    static let sharedDirectoryName = "cohere-transcribe-03-2026"
    static let legacySharedDirectoryName = "cohere-transcribe-03-2026-q5_0"

    let pluginDataDirectory: URL
    let model: CohereLocalModelDefinition

    var modelsRootDirectory: URL {
        pluginDataDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    var rootDirectory: URL {
        modelsRootDirectory.appendingPathComponent(
            Self.sharedDirectoryName,
            isDirectory: true
        )
    }

    var legacyRootDirectory: URL {
        modelsRootDirectory.appendingPathComponent(
            Self.legacySharedDirectoryName,
            isDirectory: true
        )
    }

    var modelFileURL: URL {
        rootDirectory.appendingPathComponent(model.fileName)
    }

    var auxiliaryDirectory: URL {
        rootDirectory.appendingPathComponent("Auxiliary", isDirectory: true)
    }

    var vadModelURL: URL {
        auxiliaryDirectory.appendingPathComponent(Self.vadFileName)
    }

    var runtimeRootDirectory: URL {
        rootDirectory.appendingPathComponent("Runtime", isDirectory: true)
    }

    var runtime: CohereLocalRuntime {
        model.family.runtime
    }

    var runtimeDirectory: URL {
        runtimeRootDirectory.appendingPathComponent(runtime.directoryName, isDirectory: true)
    }

    var runtimeExecutableURL: URL {
        runtimeDirectory.appendingPathComponent("crispasr")
    }

    var runtimeLibraryURL: URL {
        runtimeDirectory.appendingPathComponent("libc2pa_c.dylib")
    }

    var cacheDirectory: URL {
        rootDirectory.appendingPathComponent("Cache", isDirectory: true)
    }

    /// The model file, the VAD model when the family runs VAD, and the runtime files.
    var requiredRelativePaths: [String] {
        [model.fileName]
            + (model.family.usesVAD ? ["Auxiliary/\(Self.vadFileName)"] : [])
            + runtime.requiredFileNames.map { "Runtime/\(runtime.directoryName)/\($0)" }
    }

    var isInstalled: Bool {
        migrateLegacyRootIfNeeded()
        return requiredRelativePaths.allSatisfy { relativePath in
            let url = rootDirectory.appendingPathComponent(relativePath)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? NSNumber else {
                return false
            }
            return size.int64Value > 0
        }
    }

    func download(
        bearerToken: String? = nil,
        progressHandler: @Sendable @escaping (Double) -> Void
    ) async throws {
        try CohereLocalNetworkAccessPolicy.ensureAccessIsAllowed()
        migrateLegacyRootIfNeeded()
        try FileManager.default.createDirectory(
            at: rootDirectory,
            withIntermediateDirectories: true
        )
        removeInterruptedRuntimeInstallFiles()
        // Verify before reserving: a file with the right size but a wrong
        // checksum is deleted here and has to be downloaded again.
        let needsModel = !isVerifiedFile(
            modelFileURL,
            expectedSize: model.fileSize,
            expectedSHA256: model.sha256
        )
        let needsVAD = model.family.usesVAD && !isVerifiedFile(
            vadModelURL,
            expectedSize: Self.vadSize,
            expectedSHA256: Self.vadSHA256
        )
        let spaceReservation = try PluginDownloadDiskSpace.reserve(
            downloadBytes: missingDownloadBytes(needsModel: needsModel, needsVAD: needsVAD),
            destination: rootDirectory,
            trackedDirectory: rootDirectory,
            // URLSession downloads each asset to its temporary directory first.
            stagingDirectory: FileManager.default.temporaryDirectory,
            stagingBytes: largestStagedBytes(needsModel: needsModel, needsVAD: needsVAD),
            modelName: model.displayName
        )
        defer { spaceReservation?.release() }

        let session = URLSession(configuration: .default)
        defer { session.invalidateAndCancel() }
        if needsModel {
            try await Self.downloadHubFile(
                session: session,
                repositoryId: model.repositoryId,
                revision: model.revision,
                fileName: model.fileName,
                destination: modelFileURL,
                bearerToken: bearerToken,
                progressScale: 0.98,
                progressHandler: progressHandler
            )
            try verifyOrDiscard(
                modelFileURL,
                expectedSize: model.fileSize,
                expectedSHA256: model.sha256
            )
        }
        progressHandler(0.98)

        if needsVAD {
            try FileManager.default.createDirectory(
                at: auxiliaryDirectory,
                withIntermediateDirectories: true
            )
            try await Self.downloadHubFile(
                session: session,
                repositoryId: Self.vadRepositoryId,
                revision: Self.vadRevision,
                fileName: Self.vadFileName,
                destination: vadModelURL,
                bearerToken: bearerToken,
                progressScale: 0.01,
                progressOffset: 0.98,
                progressHandler: progressHandler
            )
            try verifyOrDiscard(
                vadModelURL,
                expectedSize: Self.vadSize,
                expectedSHA256: Self.vadSHA256
            )
        }
        progressHandler(0.99)

        #if !APPSTORE
        if !isRuntimeInstalled {
            try await downloadAndInstallRuntime(using: session)
        }
        #endif
        progressHandler(1)

        guard isInstalled else {
            throw CohereLocalPluginError.incompleteModelDownload
        }
    }

    /// Bytes the download still has to write, given which checksum-verified
    /// assets are missing.
    func missingDownloadBytes(needsModel: Bool, needsVAD: Bool) -> Int64 {
        var bytes: Int64 = 0
        if needsModel { bytes += model.fileSize }
        if needsVAD { bytes += Self.vadSize }
        // The archive, its extracted staging copy, and the installed runtime
        // briefly coexist during installation.
        if !isRuntimeInstalled { bytes += runtime.archiveSize * 3 }
        return bytes
    }

    /// Largest single file URLSession stages before it is moved into place.
    func largestStagedBytes(needsModel: Bool, needsVAD: Bool) -> Int64 {
        [
            needsModel ? model.fileSize : 0,
            needsVAD ? Self.vadSize : 0,
            isRuntimeInstalled ? 0 : runtime.archiveSize,
        ].max() ?? 0
    }

    /// Removes runtime archives and staging folders that an interrupted
    /// install left behind. Normal runs delete them in `defer` blocks.
    func removeInterruptedRuntimeInstallFiles() {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: runtimeRootDirectory,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for entry in entries where entry.lastPathComponent.hasPrefix(".download-")
            || entry.lastPathComponent.hasPrefix(".staging-") {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    static func downloadHubFile(
        session: URLSession,
        host: URL = HubClient.defaultHost,
        repositoryId: String,
        revision: String,
        fileName: String,
        destination: URL,
        bearerToken: String? = nil,
        progressScale: Double = 1,
        progressOffset: Double = 0,
        progressHandler: @Sendable @escaping (Double) -> Void
    ) async throws {
        // swift-huggingface 0.9.0's snapshot API throws after a successful
        // destination-only download when caching is disabled. Cohere needs one
        // file per repository, so the single-file API avoids that false error.
        guard let repositoryId = Repo.ID(rawValue: repositoryId) else {
            throw CohereLocalPluginError.invalidRepositoryIdentifier
        }

        let client = HubClient(
            session: session,
            host: host,
            userAgent: "TypeWhisper-CohereLocal/0.1.0",
            bearerToken: PluginHuggingFaceTokenHelper.normalizedToken(bearerToken),
            cache: nil
        )
        let progress = Progress(totalUnitCount: 1)
        let samplingTask = Task {
            while !Task.isCancelled {
                let fraction = progress.fractionCompleted
                let normalizedFraction = fraction.isFinite
                    ? min(max(fraction, 0), 1)
                    : 0
                progressHandler(progressOffset + normalizedFraction * progressScale)
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
            }
        }
        do {
            _ = try await client.downloadFile(
                at: fileName,
                from: repositoryId,
                to: destination,
                revision: revision,
                progress: progress
            )
        } catch {
            samplingTask.cancel()
            await samplingTask.value
            throw error
        }
        samplingTask.cancel()
        await samplingTask.value
        progressHandler(progressOffset + progressScale)
    }

    func deleteModelFiles(allModels: [CohereLocalModelDefinition]) throws {
        migrateLegacyRootIfNeeded()
        if FileManager.default.fileExists(atPath: modelFileURL.path) {
            try FileManager.default.removeItem(at: modelFileURL)
        }

        let remainingModels = allModels.filter { candidate in
            candidate.id != model.id
                && isNonEmptyFile(rootDirectory.appendingPathComponent(candidate.fileName))
        }
        if remainingModels.isEmpty {
            if FileManager.default.fileExists(atPath: rootDirectory.path) {
                try FileManager.default.removeItem(at: rootDirectory)
            }
        } else if !remainingModels.contains(where: { $0.family.runtime == runtime }),
                  FileManager.default.fileExists(atPath: runtimeDirectory.path) {
            // The last model of its family is gone; the other family runs another release.
            try FileManager.default.removeItem(at: runtimeDirectory)
        }
    }

    private var isRuntimeInstalled: Bool {
        runtime.requiredFileNames.allSatisfy {
            isNonEmptyFile(runtimeDirectory.appendingPathComponent($0))
        }
    }

    #if !APPSTORE
    private func downloadAndInstallRuntime(using session: URLSession) async throws {
        let (temporaryArchive, response) = try await session.download(
            from: runtime.archiveURL
        )
        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw CohereLocalPluginError.runtimeDownloadFailed
        }

        try FileManager.default.createDirectory(
            at: runtimeRootDirectory,
            withIntermediateDirectories: true
        )
        let ownedArchive = runtimeRootDirectory.appendingPathComponent(
            ".download-\(UUID().uuidString)-\(runtime.archiveName)"
        )
        try FileManager.default.moveItem(at: temporaryArchive, to: ownedArchive)
        defer { try? FileManager.default.removeItem(at: ownedArchive) }

        try verify(
            ownedArchive,
            expectedSize: runtime.archiveSize,
            expectedSHA256: runtime.archiveSHA256
        )

        let stagingDirectory = runtimeRootDirectory.appendingPathComponent(
            ".staging-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: stagingDirectory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }

        try await extractRuntimeArchive(
            ownedArchive,
            to: stagingDirectory
        )

        let extractedDirectory = stagingDirectory.appendingPathComponent(
            "crispasr-macos",
            isDirectory: true
        )
        let extractedExecutable = extractedDirectory.appendingPathComponent("crispasr")
        guard runtime.requiredFileNames.allSatisfy({
            isNonEmptyFile(extractedDirectory.appendingPathComponent($0))
        }) else {
            throw CohereLocalPluginError.invalidRuntimeArchive
        }

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: extractedExecutable.path
        )
        if FileManager.default.fileExists(atPath: runtimeDirectory.path) {
            try FileManager.default.removeItem(at: runtimeDirectory)
        }
        try FileManager.default.moveItem(
            at: extractedDirectory,
            to: runtimeDirectory
        )
    }

    private func extractRuntimeArchive(_ archive: URL, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.arguments = [
                    "-xzf",
                    archive.path,
                    "-C",
                    destination.path,
                ]
                process.standardOutput = FileHandle.nullDevice
                let errorPipe = Pipe()
                process.standardError = errorPipe

                do {
                    try process.run()
                    let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        let message = String(data: errorData, encoding: .utf8)
                            ?? "Unknown tar error"
                        continuation.resume(
                            throwing: CohereLocalPluginError.runtimeExtractionFailed(message)
                        )
                        return
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    #endif

    private func verifyOrDiscard(
        _ file: URL,
        expectedSize: Int64,
        expectedSHA256: String
    ) throws {
        do {
            try verify(
                file,
                expectedSize: expectedSize,
                expectedSHA256: expectedSHA256
            )
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    private func isVerifiedFile(
        _ file: URL,
        expectedSize: Int64,
        expectedSHA256: String
    ) -> Bool {
        guard isNonEmptyFile(file) else { return false }
        do {
            try verify(
                file,
                expectedSize: expectedSize,
                expectedSHA256: expectedSHA256
            )
            return true
        } catch {
            try? FileManager.default.removeItem(at: file)
            return false
        }
    }

    private func verify(
        _ file: URL,
        expectedSize: Int64,
        expectedSHA256: String
    ) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = attributes[.size] as? NSNumber,
              size.int64Value == expectedSize else {
            throw CohereLocalPluginError.assetVerificationFailed(file.lastPathComponent)
        }
        guard try sha256(of: file) == expectedSHA256 else {
            throw CohereLocalPluginError.assetVerificationFailed(file.lastPathComponent)
        }
    }

    private func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }

        var hasher = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func isNonEmptyFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 0
    }

    private func migrateLegacyRootIfNeeded() {
        guard !FileManager.default.fileExists(atPath: rootDirectory.path),
              FileManager.default.fileExists(atPath: legacyRootDirectory.path) else {
            return
        }
        try? FileManager.default.createDirectory(
            at: modelsRootDirectory,
            withIntermediateDirectories: true
        )
        try? FileManager.default.moveItem(
            at: legacyRootDirectory,
            to: rootDirectory
        )
    }
}
