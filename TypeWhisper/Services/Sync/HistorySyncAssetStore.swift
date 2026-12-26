import CryptoKit
import Foundation

enum HistorySyncAssetStoreError: LocalizedError, Equatable {
    case invalidDescriptor
    case missingAsset
    case integrityMismatch

    var errorDescription: String? {
        switch self {
        case .invalidDescriptor:
            String(localized: "The synchronized audio reference is invalid.")
        case .missingAsset:
            String(localized: "The synchronized audio is not available yet.")
        case .integrityMismatch:
            String(localized: "The synchronized audio could not be verified.")
        }
    }
}

enum HistorySyncAssetStore {
    static func publish(
        sourceURL: URL,
        packageURL: URL,
        generation: String,
        recordID: UUID,
        updatedAt: Date,
        durationSeconds: Double?,
        digestCache: CloudFolderSyncCache? = nil
    ) throws -> UserDataSyncHistoryAudioV1 {
        let audio = try descriptor(
            of: sourceURL, generation: generation, recordID: recordID, updatedAt: updatedAt,
            durationSeconds: durationSeconds, digestCache: digestCache
        )
        try publish(audio, from: sourceURL, packageURL: packageURL, digestCache: digestCache)
        return audio
    }

    static func publish(
        _ audio: UserDataSyncHistoryAudioV1,
        from sourceURL: URL,
        packageURL: URL,
        digestCache: CloudFolderSyncCache?
    ) throws {
        let destination = packageURL.appendingPathComponent(audio.relativeAssetPath)
        try copyIfMissing(from: sourceURL, to: destination, in: packageURL)
        guard try sha256AndSize(of: destination, cache: digestCache) == (audio.sha256, audio.byteCount) else {
            throw HistorySyncAssetStoreError.integrityMismatch
        }
    }

    /// How a recording made on this Mac is described, whether its file is in the folder or not.
    static func descriptor(
        of sourceURL: URL,
        generation: String,
        recordID: UUID,
        updatedAt: Date,
        durationSeconds: Double?,
        digestCache: CloudFolderSyncCache?
    ) throws -> UserDataSyncHistoryAudioV1 {
        let digest = try sha256AndSize(of: sourceURL, cache: digestCache)
        return UserDataSyncHistoryAudioV1(
            recordID: recordID,
            updatedAt: updatedAt,
            relativeAssetPath: [
                "assets",
                "history",
                generation,
                recordID.uuidString.lowercased(),
                "\(digest.sha256).wav",
            ].joined(separator: "/"),
            mediaType: "audio/wav",
            byteCount: digest.byteCount,
            sha256: digest.sha256,
            createdAt: updatedAt,
            durationSeconds: durationSeconds
        )
    }

    /// Whether the folder has the recording. The file is not opened, so one that iCloud has not
    /// downloaded yet counts too.
    static func hasAsset(for audio: UserDataSyncHistoryAudioV1, packageURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: packageURL.appendingPathComponent(audio.relativeAssetPath).path)
    }

    /// Puts a recording back into the folder, from the copy on this Mac.
    /// - Returns: Whether the folder has it now.
    static func restoreIfMissing(
        _ audio: UserDataSyncHistoryAudioV1,
        from sourceURL: URL,
        packageURL: URL,
        digestCache: CloudFolderSyncCache
    ) throws -> Bool {
        guard audio.isValid else { return false }
        guard !hasAsset(for: audio, packageURL: packageURL) else { return true }
        guard try sha256AndSize(of: sourceURL, cache: digestCache) == (audio.sha256, audio.byteCount) else {
            return false
        }
        try copyIfMissing(
            from: sourceURL, to: packageURL.appendingPathComponent(audio.relativeAssetPath), in: packageURL
        )
        return true
    }

    private static func copyIfMissing(from sourceURL: URL, to destination: URL, in packageURL: URL) throws {
        guard staysInside(packageURL, destination) else { throw HistorySyncAssetStoreError.invalidDescriptor }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard !FileManager.default.fileExists(atPath: destination.path) else { return }
        let temporary = destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial")
        try FileManager.default.copyItem(at: sourceURL, to: temporary)
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if !FileManager.default.fileExists(atPath: destination.path) {
                throw error
            }
        }
    }

    /// Whether no link in the package leads out of it on the way to a file. Only the folders that
    /// exist are resolved: a missing path can keep a prefix that an existing one loses.
    private static func staysInside(_ packageURL: URL, _ url: URL) -> Bool {
        var folder = url.deletingLastPathComponent()
        while folder.path.count > packageURL.path.count, !FileManager.default.fileExists(atPath: folder.path) {
            folder.deleteLastPathComponent()
        }
        let packagePath = packageURL.resolvingSymlinksInPath().standardizedFileURL.path
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        return path == packagePath || path.hasPrefix(packagePath + "/")
    }

    static func verifiedAssetURL(
        packageURL: URL,
        descriptor: UserDataSyncHistoryAudioV1
    ) async throws -> URL {
        guard descriptor.isValid else {
            throw HistorySyncAssetStoreError.invalidDescriptor
        }
        let resolvedPackageURL = packageURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let url = packageURL
            .appendingPathComponent(descriptor.relativeAssetPath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let packagePath = resolvedPackageURL.path.hasSuffix("/")
            ? resolvedPackageURL.path
            : resolvedPackageURL.path + "/"
        guard url.path.hasPrefix(packagePath) else {
            throw HistorySyncAssetStoreError.invalidDescriptor
        }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)

        for attempt in 0..<40 {
            if FileManager.default.fileExists(atPath: url.path),
               let digest = try? sha256AndSize(of: url),
               digest.byteCount == descriptor.byteCount,
               digest.sha256 == descriptor.sha256 {
                return url
            }
            if attempt == 39 {
                if FileManager.default.fileExists(atPath: url.path) {
                    throw HistorySyncAssetStoreError.integrityMismatch
                }
                throw HistorySyncAssetStoreError.missingAsset
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw HistorySyncAssetStoreError.missingAsset
    }

    /// Reuses the digest of an unchanged file so repeated syncs do not rehash every recording.
    private static func sha256AndSize(
        of url: URL,
        cache: CloudFolderSyncCache?
    ) throws -> (sha256: String, byteCount: Int64) {
        guard let cache else { return try sha256AndSize(of: url) }
        return try cache.digest(of: url, compute: sha256AndSize(of:))
    }

    static func sha256AndSize(of url: URL) throws -> (sha256: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var byteCount: Int64 = 0

        while true {
            let data = try handle.read(upToCount: 1_048_576) ?? Data()
            guard !data.isEmpty else { break }
            hasher.update(data: data)
            byteCount += Int64(data.count)
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (digest, byteCount)
    }
}
