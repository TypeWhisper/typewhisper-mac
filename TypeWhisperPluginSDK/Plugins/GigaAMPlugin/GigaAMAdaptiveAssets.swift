import CryptoKit
import Foundation

/// Independent conversion pinned to the audited files used by the v4 runtime.
struct GigaAMAdaptiveAssets: Sendable {
    static let directoryName = "gigaam-v4-coreml-v1"
    static let cacheDirectoryName = "compiled-v1"
    static let cachePublication = NSLock()
    static let encoder = "encoder-shared/stage-00.mlpackage"

    struct File: Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
    }

    static let files = [
        File(path: "LICENSE", bytes: 1_061,
             sha256: "d02ed0afc408cb4ed5eb34b233096ad8c3db8b6751cd9385276a6725dbf92925"),
        File(path: "e2e.f32", bytes: 7_310_340,
             sha256: "11106fa8d3d6e23ea4db4500bee7f0178e6cfa4b9cab01287f963e98c559d507"),
        File(path: "mel.f32", bytes: 41_216,
             sha256: "03f0c05dba900b44f54d816789838e498908cd4ee492ef231f8459c61a5158ac"),
        File(path: "runtime.json", bytes: 19_685,
             sha256: "384cb087312d47e554dd0aebc7d2d77441b70b57c17a95c9ba6d594bc5d3dd43"),
        File(path: "window.f32", bytes: 1_280,
             sha256: "42e25fcba0bf1e83f24f71368f6ccedef245e6faeac6ec2b9ebabb6cf6e66705"),
        File(path: encoder + "/Manifest.json", bytes: 617,
             sha256: "911723e0339def1e7d2271539d755fd93b8b0f764d9998d685573df8a51952ce"),
        File(path: encoder + "/Data/com.apple.CoreML/model.mlmodel", bytes: 2_000_309,
             sha256: "115457c2316ed9856e5e440ba964291b1bcaac397fa7485447e4e589d3d141ca"),
        File(path: encoder + "/Data/com.apple.CoreML/weights/weight.bin", bytes: 474_671_424,
             sha256: "9bbf989d3910cfede5d650cd44275648ce63f9558d2f219a2f470328ae96e8ca"),
    ]

    private struct Metadata: Decodable {
        struct Head: Decodable {
            let shapes: [[Int]]
            let pieces: [String]
            let unknownText: String
        }
        let formatVersion: Int
        let backend: String
        let encoderWidth: Int
        let languageDimension: Int
        let heads: [String: Head]
    }

    let root: URL

    /// Settings compare inexpensive file identities. Only a new set of files needs
    /// another background hash check. This never bypasses validation before inference.
    struct Identity: Equatable, Sendable {
        let inode: ino_t
        let changed: Int
        let nanoseconds: Int
    }

    var identity: [Identity]? {
        var result: [Identity] = []
        for file in Self.files where file.path != "LICENSE" {
            var info = stat()
            guard stat(root.appendingPathComponent(file.path).path, &info) == 0,
                  info.st_size == file.bytes else { return nil }
            result.append(Identity(
                inode: info.st_ino, changed: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec
            ))
        }
        return result
    }

    func validate() throws {
        // A pre-existing manual install may store its license separately.
        for file in Self.files where file.path != "LICENSE" { try validate(file) }
    }

    func validate(_ file: File) throws {
        try Task.checkCancellation()
        let url = root.appendingPathComponent(file.path)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, values.fileSize == Int(file.bytes) else {
            throw GigaAMAdaptiveError.invalidAsset(file.path)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        // FileHandle can keep autoreleased buffers alive for the entire preparation task.
        // Drain each chunk before reading the next one, including for large encoder weights.
        while true {
            let hasChunk = try autoreleasepool {
                guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { return false }
                try Task.checkCancellation()
                hash.update(data: data)
                return true
            }
            if !hasChunk { break }
        }
        let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == file.sha256 else { throw GigaAMAdaptiveError.invalidAsset(file.path) }
    }

    func features() throws -> GigaAMAdaptiveFeatures {
        try GigaAMAdaptiveFeatures(window: floats("window.f32"), melBank: floats("mel.f32"))
    }

    func decoder() throws -> GigaAMAdaptiveDecoder {
        let data = try Data(contentsOf: root.appendingPathComponent("runtime.json"))
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        guard metadata.formatVersion == 1, metadata.backend == "coreml",
              metadata.encoderWidth == GigaAMAdaptivePolicy.encoderWidth, metadata.languageDimension == 0,
              let head = metadata.heads["e2e"], head.shapes == GigaAMAdaptiveDecoder.shapes else {
            throw GigaAMAdaptiveError.invalidAsset("runtime.json")
        }
        return try GigaAMAdaptiveDecoder(weights: floats("e2e.f32"), pieces: head.pieces, unknownText: head.unknownText)
    }

    private func floats(_ name: String) throws -> [Float] {
        let bytes = try Data(contentsOf: root.appendingPathComponent(name))
        guard bytes.count.isMultiple(of: 4) else { throw GigaAMAdaptiveError.invalidAsset(name) }
        return bytes.withUnsafeBytes { buffer in
            stride(from: 0, to: buffer.count, by: 4).map {
                Float(bitPattern: UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
            }
        }
    }
}
