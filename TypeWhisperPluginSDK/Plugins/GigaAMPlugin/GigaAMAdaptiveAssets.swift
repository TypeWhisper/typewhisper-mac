import CryptoKit
import Foundation

/// A manually installed, independent conversion pinned to an audited revision.
struct GigaAMAdaptiveAssets {
    static let directoryName = "gigaam-v4-coreml-v1"
    static let encoder = "encoder-shared/stage-00.mlpackage"
    private static let checksums = [
        "e2e.f32": "11106fa8d3d6e23ea4db4500bee7f0178e6cfa4b9cab01287f963e98c559d507",
        "mel.f32": "03f0c05dba900b44f54d816789838e498908cd4ee492ef231f8459c61a5158ac",
        "runtime.json": "384cb087312d47e554dd0aebc7d2d77441b70b57c17a95c9ba6d594bc5d3dd43",
        "window.f32": "42e25fcba0bf1e83f24f71368f6ccedef245e6faeac6ec2b9ebabb6cf6e66705",
        encoder + "/Manifest.json": "911723e0339def1e7d2271539d755fd93b8b0f764d9998d685573df8a51952ce",
        encoder + "/Data/com.apple.CoreML/model.mlmodel": "115457c2316ed9856e5e440ba964291b1bcaac397fa7485447e4e589d3d141ca",
        encoder + "/Data/com.apple.CoreML/weights/weight.bin": "9bbf989d3910cfede5d650cd44275648ce63f9558d2f219a2f470328ae96e8ca",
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

    func validate() throws {
        for (path, expected) in Self.checksums.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            let url = root.appendingPathComponent(path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw GigaAMAdaptiveError.invalidAsset(path)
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
            guard actual == expected else { throw GigaAMAdaptiveError.invalidAsset(path) }
        }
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
