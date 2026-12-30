import CryptoKit
import Foundation
@_spi(FirstPartyPlugins) import TypeWhisperPluginSDK

struct TinyASRDownloadProgress: Sendable, Equatable {
    var done: Int64
    let total: Int64
    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
}

/// The installed files. A file is in place only after its checksum matched.
struct TinyASRPackStore: Sendable {
    typealias Fetch = @Sendable (_ file: TinyASRFile, _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> URL

    let directory: URL
    var fetch: Fetch = Self.fetchFromHub

    init(pluginDataDirectory: URL) {
        // A folder per revision, so files of another one are never mixed.
        directory = pluginDataDirectory
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(String(TinyASRCatalog.revision.prefix(12)), isDirectory: true)
    }

    func url(of file: TinyASRFile) -> URL {
        directory.appendingPathComponent(file.name)
    }

    func isInstalled(_ file: TinyASRFile) -> Bool {
        FileManager.default.fileExists(atPath: url(of: file).path)
    }

    func installedPacks() -> [TinyASRPack] {
        guard isInstalled(TinyASRCatalog.voiceActivity), isInstalled(TinyASRCatalog.languageDetector) else { return [] }
        return TinyASRCatalog.packs.filter { isInstalled($0.file) }
    }

    /// The files a pack still needs, the two shared ones included.
    func missingFiles(for pack: TinyASRPack) -> [TinyASRFile] {
        [TinyASRCatalog.voiceActivity, TinyASRCatalog.languageDetector, pack.file].filter { !isInstalled($0) }
    }

    /// What the installed files take.
    var installedBytes: Int64 {
        let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        return (files ?? []).reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }

    func install(_ pack: TinyASRPack, onProgress: @escaping @Sendable (TinyASRDownloadProgress) -> Void) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let missing = missingFiles(for: pack)
        let total = missing.reduce(0) { $0 + $1.size }
        let largest = missing.map(\.size).max() ?? 0
        let reservation = try PluginDownloadDiskSpace.reserve(
            // The unpacked files are up to a fifth larger than the compressed ones.
            downloadBytes: total + total / 5,
            destination: directory,
            trackedDirectory: directory,
            stagingDirectory: FileManager.default.temporaryDirectory,
            stagingBytes: largest,
            modelName: "TinyASR"
        )
        defer { reservation?.release() }

        var done: Int64 = 0
        for file in missing {
            let before = done
            let archive = try await fetch(file) { fraction in
                onProgress(TinyASRDownloadProgress(done: before + Int64(fraction * Double(file.size)), total: total))
            }
            defer { try? FileManager.default.removeItem(at: archive) }
            try Task.checkCancellation()
            let data = try Data(contentsOf: archive, options: .mappedIfSafe)
            guard Int64(data.count) == file.size,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
                throw TinyASRPluginError.verificationFailed(file.name)
            }
            let content = try Self.unzipped(data)
            try Task.checkCancellation()
            try content.write(to: url(of: file), options: .atomic)
            done += file.size
        }
    }

    /// The shared files go with the last pack, unless a download counts on them.
    func remove(_ pack: TinyASRPack, whileDownloading: Bool = false) throws {
        let isLast = !whileDownloading && installedPacks().allSatisfy { $0.id == pack.id }
        for file in [pack.file] + (isLast ? [TinyASRCatalog.voiceActivity, TinyASRCatalog.languageDetector] : [])
            where isInstalled(file) {
            try FileManager.default.removeItem(at: url(of: file))
        }
    }

    /// The content of a gzip file (RFC 1952) with one member, whose checksum was verified before.
    static func unzipped(_ data: Data) throws -> Data {
        let bytes = [UInt8](data.prefix(1_024))
        guard bytes.count >= 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8, bytes[3] & ~UInt8(0x08) == 0 else {
            throw TinyASRPluginError.invalidArchive
        }
        var start = 10
        if bytes[3] & 0x08 != 0 {
            guard let end = bytes[start...].firstIndex(of: 0) else { throw TinyASRPluginError.invalidArchive }
            start = end + 1
        }
        guard data.count >= start + 8 else { throw TinyASRPluginError.invalidArchive }
        let size = data.suffix(4).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        let body = data.subdata(in: data.startIndex + start..<data.endIndex - 8) as NSData
        guard let content = try? body.decompressed(using: .zlib) as Data, content.count == size else {
            throw TinyASRPluginError.invalidArchive
        }
        return content
    }

    private static let fetchFromHub: Fetch = { file, onProgress in
        guard !ProcessInfo.processInfo.arguments.contains("--store-screenshots") else {
            throw URLError(.notConnectedToInternet)
        }
        let delegate = DownloadProgressDelegate(expectedSize: file.size, onProgress: onProgress)
        let (location, response) = try await URLSession.shared.download(from: file.url, delegate: delegate)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: location)
            throw TinyASRPluginError.downloadFailed
        }
        return location
    }
}

/// `URLSession.download(from:delegate:)` reports no bytes to its delegate, so the task's own
/// progress is observed.
private final class DownloadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let expectedSize: Int64
    private let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(expectedSize: Int64, onProgress: @escaping @Sendable (Double) -> Void) {
        self.expectedSize = expectedSize
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.observe(\.countOfBytesReceived) { [expectedSize, onProgress] task, _ in
            onProgress(min(Double(task.countOfBytesReceived) / Double(expectedSize), 1))
        }
    }
}
