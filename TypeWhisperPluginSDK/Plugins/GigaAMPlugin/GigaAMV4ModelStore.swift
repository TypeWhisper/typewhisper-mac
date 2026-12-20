import CryptoKit
import Darwin
import Foundation
import HuggingFace
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

/// The v4 CPU fallback is pinned independently of the optional Core ML package.
struct GigaAMV4ModelStore: Sendable {
    static let repository = "TypeWhisper/gigaam-v4-onnx"
    static let revision = "9ae7c36c908bf7386913b447f6d9d6d2e856d3f8"

    struct File: Sendable {
        let name: String
        let bytes: Int64
        let sha256: String
    }

    static let files = [
        File(name: "v4_rnnt_encoder.int8.onnx", bytes: 241_509_989,
             sha256: "539acb92a0c5e996d16e30d14317171060a56ddc0005ff1feb1abbe2b32c6ae9"),
        File(name: "v4_rnnt_advance.onnx", bytes: 12_754_722,
             sha256: "2bda88eafc6272315b7d4fb452e60967777c8b2f7f641662b4a9c10c8ede1223"),
        File(name: "v4_rnnt_e2e_vocab.txt", bytes: 9_982,
             sha256: "4af4f59269ff664ea6a55838b12fa0cb5e07bd5e019202b4d38b3fbc9275e923"),
    ]

    /// Inode and change time invalidate a receipt after replacement or in-place edits,
    /// including timestamp-preserving copies. The receipt is only a local I/O optimization.
    struct FileIdentity: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    struct Inspection: Sendable {
        let identities: [String: FileIdentity]
        let verified: [String: FileIdentity]
        var complete: Bool { verified.count == GigaAMV4ModelStore.files.count }
    }

    let snapshot: URL
    private var receipt: URL { snapshot.appendingPathComponent(".gigaam-v4-verified-v1.json") }

    init(modelsDirectory: URL) {
        // Same immutable snapshot path as the previous Hub cache. Existing downloads
        // and a host's custom model-data directory need no migration or redownload.
        self.init(snapshot: modelsDirectory.appendingPathComponent("models--TypeWhisper--gigaam-v4-onnx/snapshots")
            .appendingPathComponent(Self.revision, isDirectory: true))
    }

    fileprivate init(snapshot: URL) { self.snapshot = snapshot }

    var hasSnapshotEntry: Bool {
        var info = stat()
        return lstat(snapshot.path, &info) == 0
    }

    /// Settings/selection can classify obvious damage without reading large weights.
    var identities: [String: FileIdentity] {
        var info = stat()
        guard lstat(snapshot.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return [:] }
        return Dictionary(uniqueKeysWithValues: Self.files.compactMap { file in
            identity(of: file).map { (file.name, $0) }
        })
    }

    func inspect() throws -> Inspection {
        let identities = self.identities
        let saved = identities.isEmpty ? [:] : readReceipt()
        var verified: [String: FileIdentity] = [:]
        for file in Self.files {
            try Task.checkCancellation()
            guard let identity = identities[file.name] else { continue }
            if try saved[file.name] == identity || verify(file, identity: identity) {
                verified[file.name] = identity
            }
        }
        guard identities == self.identities else { throw GigaAMV4ModelError.repairRequired }
        return Inspection(identities: identities, verified: verified)
    }

    func remember(_ verified: [String: FileIdentity]) {
        // A read-only externally stored snapshot is still usable. Never require a receipt.
        guard verified.count == Self.files.count, verified == identities, readReceipt() != verified,
              let data = try? JSONEncoder().encode(verified) else { return }
        try? data.write(to: receipt, options: .atomic)
    }

    fileprivate func identity(of file: File) -> FileIdentity? {
        var info = stat()
        // Hugging Face's old cache can link snapshot files into its own blob directory.
        // Read the target, but never mutate it during Repair.
        guard stat(snapshot.appendingPathComponent(file.name).path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_size == file.bytes else { return nil }
        return FileIdentity(info)
    }

    fileprivate func verify(_ file: File, identity expected: FileIdentity) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: snapshot.appendingPathComponent(file.name))
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size == file.bytes,
              FileIdentity(info) == expected else { return false }

        var hash = SHA256()
        var remaining = file.bytes
        while remaining > 0 {
            let count = try autoreleasepool {
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: Int(min(1_048_576, remaining))) else { return 0 }
                hash.update(data: data)
                return data.count
            }
            guard count > 0 else { return false }
            remaining -= Int64(count)
        }
        return identity(of: file) == expected
            && hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256
    }

    private func readReceipt() -> [String: FileIdentity] {
        var info = stat()
        // Check the receipt's own size before reading; it isn't a model file.
        guard lstat(receipt.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4_096,
              let data = try? Data(contentsOf: receipt),
              let decoded = try? JSONDecoder().decode([String: FileIdentity].self, from: data) else { return [:] }
        return decoded
    }
}

enum GigaAMV4ModelError: LocalizedError {
    case repairRequired, invalidDownload, rateLimited

    var errorDescription: String? {
        switch self {
        case .repairRequired:
            String(localized: "GigaAM v4 files are damaged. Choose Repair in the GigaAM settings.", bundle: gigaAMPluginBundle)
        case .invalidDownload:
            String(localized: "GigaAM v4 files failed verification. Try downloading again.", bundle: gigaAMPluginBundle)
        case .rateLimited:
            String(localized: "Hugging Face is limiting downloads. Wait before retrying or save a Hugging Face token.", bundle: gigaAMPluginBundle)
        }
    }
}

/// Stages exactly one attempt. Network, space or cancellation failures leave the old snapshot intact.
struct GigaAMV4ModelInstaller: Sendable {
    var reserve: @Sendable (URL, URL, Int64, String) throws -> PluginDownloadSpaceReservation? = {
        directory, staging, largestTransfer, modelName in
        try PluginDownloadDiskSpace.reserve(
            downloadBytes: GigaAMV4ModelStore.files.reduce(0) { $0 + $1.bytes },
            destination: directory, trackedDirectory: staging,
            stagingDirectory: FileManager.default.temporaryDirectory, stagingBytes: largestTransfer,
            modelName: modelName
        )
    }

    var fetch: @Sendable (String, URL, String?) async throws -> Void = { name, target, token in
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let client = HubClient(session: session, host: HubClient.defaultHost,
                               bearerToken: PluginHuggingFaceTokenHelper.normalizedToken(token), cache: nil)
        guard let repository = Repo.ID(rawValue: GigaAMV4ModelStore.repository) else { throw URLError(.badURL) }
        _ = try await client.downloadFile(at: name, from: repository, to: target,
                                          revision: GigaAMV4ModelStore.revision)
    }

    func install(
        in store: GigaAMV4ModelStore, inspection: GigaAMV4ModelStore.Inspection,
        host: any HostServices, token: String?, modelName: String,
        commit: @Sendable (() throws -> Void) throws -> Void
    ) async throws {
        try Task.checkCancellation()
        try host.requireModelDownloadAllowed()
        let parent = store.snapshot.deletingLastPathComponent()
        let repository = parent.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let repositoryFD = open(repository.path, flags)
        guard repositoryFD >= 0 else { throw Self.fileError() }
        defer { close(repositoryFD) }
        if mkdirat(repositoryFD, "snapshots", 0o700) != 0, errno != EEXIST { throw Self.fileError() }
        let parentFD = openat(repositoryFD, "snapshots", flags)
        guard parentFD >= 0 else { throw Self.fileError() }
        defer { close(parentFD) }
        // Only one attempt can own the stage, including across plugin processes.
        guard flock(parentFD, LOCK_EX | LOCK_NB) == 0 else { throw Self.fileError() }
        let stageName = ".gigaam-v4-onnx.download"
        let stage = parent.appendingPathComponent(stageName, isDirectory: true)
        try Self.removeStage(named: stageName, parentFD: parentFD)
        let largestTransfer = GigaAMV4ModelStore.files.filter { inspection.verified[$0.name] == nil }.map(\.bytes).max() ?? 0
        let reservation = try reserve(parent, stage, largestTransfer, modelName)
        defer { reservation?.release() }
        guard mkdirat(parentFD, stageName, 0o700) == 0 else { throw Self.fileError() }
        defer { try? Self.removeStage(named: stageName, parentFD: parentFD) }

        let staged = GigaAMV4ModelStore(snapshot: stage)
        var verified: [String: GigaAMV4ModelStore.FileIdentity] = [:]
        for file in GigaAMV4ModelStore.files {
            try Task.checkCancellation()
            let target = stage.appendingPathComponent(file.name)
            if let identity = inspection.verified[file.name], store.identity(of: file) == identity {
                // Copy through any old Hub blob link. Verified data remains available until the swap.
                let source = store.snapshot.appendingPathComponent(file.name).resolvingSymlinksInPath()
                try FileManager.default.copyItem(at: source, to: target)
            } else {
                try host.requireModelDownloadAllowed()
                do {
                    try await fetch(file.name, target, token)
                } catch HTTPClientError.responseError(let response, _) where response.statusCode == 429 {
                    throw GigaAMV4ModelError.rateLimited
                }
            }
            guard let identity = staged.identity(of: file), try staged.verify(file, identity: identity) else {
                throw GigaAMV4ModelError.invalidDownload
            }
            verified[file.name] = identity
        }
        staged.remember(verified)
        try commit {
            try Task.checkCancellation()
            try host.requireModelDownloadAllowed()
            var info = stat()
            let name = store.snapshot.lastPathComponent
            let exists = fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0
            if !exists, errno != ENOENT { throw Self.fileError() }
            let operation = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
            guard renameatx_np(parentFD, stageName, parentFD, name, operation) == 0 else { throw Self.fileError() }
        }
    }

    private static func removeStage(named name: String, parentFD: Int32) throws {
        guard removefileat(parentFD, name, nil, UInt32(REMOVEFILE_RECURSIVE)) == 0 || errno == ENOENT else {
            throw fileError()
        }
    }

    private static func fileError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
