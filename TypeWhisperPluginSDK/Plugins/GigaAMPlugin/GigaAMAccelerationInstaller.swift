import Foundation

enum GigaAMAccelerationState: Equatable, Sendable {
    case hidden, checking, available, downloading(Double), installed, failed(String)
}

#if !APPSTORE && arch(arm64)
import Darwin
import HuggingFace
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

/// No repository listing, shared Hub cache or user credentials are needed for this public snapshot.
@available(macOS 15, *)
struct GigaAMAccelerationInstaller: Sendable {
    private static let revision = "3b72964e23eeddb149db128a3b7c90d08d307ffd"
    private static let total = GigaAMAdaptiveAssets.files.reduce(Int64.zero) { $0 + $1.bytes }

    var reserve: @Sendable (URL, URL) throws -> PluginDownloadSpaceReservation? = { directory, stage in
        try PluginDownloadDiskSpace.reserve(
            downloadBytes: total, destination: directory, trackedDirectory: stage,
            stagingDirectory: FileManager.default.temporaryDirectory, stagingBytes: total,
            modelName: "GigaAM v4 Core ML",
            // Leave room for Core ML's compiled graph as well as the SDK's usual headroom.
            headroomBytes: PluginDownloadDiskSpace.defaultHeadroomBytes + total
        )
    }

    var fetch: @Sendable (String, URL, Progress) async throws -> Void = { path, target, progress in
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let client = HubClient(session: session, host: HubClient.defaultHost, bearerToken: nil, cache: nil)
        guard let repo = Repo.ID(rawValue: "ilsvls/gigaam-v4-adaptive-coreml") else {
            throw URLError(.badURL)
        }
        _ = try await client.downloadFile(
            at: path, from: repo, to: target, revision: revision, progress: progress
        )
    }

    func install(
        in directory: URL, host: any HostServices, progress: Progress,
        commit: @Sendable (URL?, URL) throws -> Void
    ) async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        // The advisory directory lock also protects a previous interrupted staging directory
        // from being removed while another process is still writing to it.
        let lease = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard lease >= 0 else { throw POSIXError(.EACCES) }
        defer { close(lease) }
        guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EBUSY) }

        let name = GigaAMAdaptiveAssets.directoryName
        let destination = directory.appendingPathComponent(name, isDirectory: true)
        let stage = directory.appendingPathComponent(".\(name).download", isDirectory: true)
        if try Self.entryExists(at: stage) { try manager.removeItem(at: stage) }
        // A manual installation may have appeared since the settings window was opened.
        if (try? GigaAMAdaptiveAssets(root: destination).validate()) != nil {
            try commit(nil, destination)
            return
        }
        try Task.checkCancellation()
        try host.requireModelDownloadAllowed()
        let reservation = try reserve(directory, stage)
        defer { reservation?.release() }
        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: stage) }

        progress.totalUnitCount = Self.total
        let assets = GigaAMAdaptiveAssets(root: stage)
        for file in GigaAMAdaptiveAssets.files {
            try Task.checkCancellation()
            try host.requireModelDownloadAllowed()
            let child = Progress(totalUnitCount: file.bytes)
            progress.addChild(child, withPendingUnitCount: file.bytes)
            let target = stage.appendingPathComponent(file.path)
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await fetch(file.path, target, child)
            try assets.validate(file)
            child.completedUnitCount = child.totalUnitCount
        }
        try Task.checkCancellation()
        try commit(stage, destination)
    }

    /// Removal and atomic exchange operate on the entry itself, even when a symlink's target is gone.
    private static func entryExists(at url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        let error = errno
        if error == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
    }

    /// The caller serializes the final identity check and the directory swap with model changes.
    static func publish(_ stage: URL, to destination: URL) throws {
        let exists = try entryExists(at: destination)
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, destination.path, flags) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
#endif
