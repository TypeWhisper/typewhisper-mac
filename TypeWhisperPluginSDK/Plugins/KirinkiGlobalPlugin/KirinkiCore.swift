import CryptoKit
import os
import Foundation

private final class KirinkiResources {}

func kirinkiString(_ key: String) -> String {
    Bundle(for: KirinkiResources.self).localizedString(forKey: key, value: key, table: nil)
}

enum KirinkiError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return kirinkiString(text) }
    }
}

enum KirinkiAudio {
    static let languages = ["en", "es", "fr", "de", "it", "pt", "pl", "zh", "ja", "ko", "ar", "vi"]

    static func language(_ choice: String?, preferred: [String]) throws -> String {
        func base(_ value: String) -> String {
            String(value.lowercased().prefix { $0 != "-" && $0 != "_" })
        }
        if let choice, !choice.isEmpty, choice.lowercased() != "auto" {
            let code = base(choice)
            guard languages.contains(code) else { throw KirinkiError.message("This language is not supported.") }
            return code
        }
        return preferred.lazy.map(base).first(where: languages.contains) ?? "en"
    }

    // 20 ms frames at 16 kHz. Keep even a single active frame and pad both edges.
    static func pieces(_ samples: [Float]) -> [Range<Int>] {
        let frame = 320
        let levels = stride(from: 0, to: samples.count, by: frame).map { start in
            let block = samples[start..<min(start + frame, samples.count)]
            return sqrt(block.reduce(Float.zero) { $0 + $1 * $1 } / Float(block.count))
        }
        // Reject steady background hiss. Keep short bursts regardless of duration.
        let peak = levels.max() ?? 0
        if levels.count >= 5, let floor = levels.min(), floor > peak * 0.7 {
            let crossings = zip(samples, samples.dropFirst()).count { $0.sign != $1.sign }
            if crossings > samples.count / 3 { return [] }
        }
        let threshold = max(0.0015, min(0.008, peak * 0.035))
        let active = levels.map { $0 >= threshold }
        guard let first = active.firstIndex(of: true), let last = active.lastIndex(of: true) else { return [] }
        var start = max(0, first - 23)
        let end = min(active.count, last + 24)
        var result: [Range<Int>] = []
        while start < end {
            var cut = end
            if end - start > 750 {
                // Reserve five full seconds even if the last frame is partial.
                let limit = min(start + 750, min(end, samples.count / frame) - 250)
                cut = limit
                var longest = 0
                var quiet = 0
                for i in (start + 250)..<limit {
                    quiet = active[i] ? 0 : quiet + 1
                    if quiet > 0 && quiet >= longest {
                        longest = quiet
                        cut = i + 1 - quiet / 2
                    }
                }
            }
            if active[start..<cut].contains(true) {
                result.append(start * frame..<min(cut * frame, samples.count))
            }
            start = cut
        }
        return result
    }

    // Like the SDK's chunk joining, which plugins cannot call: no space between Chinese or Japanese characters.
    static func joined(_ texts: [String]) -> String {
        func isWrittenWithoutSpaces(_ character: Character) -> Bool {
            switch character.unicodeScalars.first?.value ?? 0 {
            // CJK punctuation, kana, ideographs, and halfwidth and fullwidth forms. Korean uses spaces.
            case 0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x323AF:
                return true
            default:
                return false
            }
        }
        return texts.reduce(into: "") { result, text in
            guard let next = text.first else { return }
            if let last = result.last, !(isWrittenWithoutSpaces(last) && isWrittenWithoutSpaces(next)) { result += " " }
            result += text
        }
    }
}

enum KirinkiFiles {
    static let name = "kirinki-global-v1.kbin"
    static let archiveHash = "ac0e9efac7337aac28cd6973a9b3bb8741a36a7e578417e9153ed451063d39e9"
    static let modelHash = "d306e155b15787e1377e360eee16c978c4688ed9dd666cf6cd9229a87d32049e"
    static let source = URL(string: "https://huggingface.co/FeanorLabs/Kirinki-Global/resolve/89ee3f888432076d31830bc5373405cdd62b317a/portable/kirinki-global-v1.zip")!

    static func verify(_ file: URL, hash: String) throws {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == hash else { throw KirinkiError.message("The model failed verification. Download it again.") }
    }

    static func install(_ archive: URL, at destination: URL) throws {
        try verify(archive, hash: archiveHash)
        try Task.checkCancellation()
        let manager = FileManager.default
        let temp = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: temp) }
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", archive.path, name, "-d", temp.path]
        unzip.standardInput = FileHandle.nullDevice
        try unzip.run()
        unzip.waitUntilExit()
        if unzip.terminationStatus == 50 { throw CocoaError(.fileWriteOutOfSpace) }
        guard unzip.terminationStatus == 0 else { throw KirinkiError.message("Could not unpack Kirinki.") }
        let model = temp.appendingPathComponent(name)
        try verify(model, hash: modelHash)
        try Task.checkCancellation()
        try manager.moveItem(at: model, to: destination)
    }
}

protocol KirinkiDecoder {
    func decode(_ samples: ArraySlice<Float>, language: String) throws -> String
}

final class KirinkiTransfer: Sendable {
    private let task = OSAllocatedUnfairLock<URLSessionDownloadTask?>(initialState: nil)

    var progress: Double {
        let bytes = task.withLock { $0?.countOfBytesReceived ?? 0 }
        return min(1, Double(bytes) / 133_233_274)
    }

    static func fetch(_ transfer: KirinkiTransfer) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let request = URLSession.shared.downloadTask(with: KirinkiFiles.source) { url, response, error in
                    do {
                        if let error { throw error }
                        guard let url, (response as? HTTPURLResponse)?.statusCode == 200 else {
                            throw URLError(.badServerResponse)
                        }
                        // URLSession deletes its temporary file as soon as this callback returns.
                        let archive = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        try FileManager.default.moveItem(at: url, to: archive)
                        continuation.resume(returning: archive)
                    } catch { continuation.resume(throwing: error) }
                }
                transfer.task.withLock { $0 = request }
                if Task.isCancelled { request.cancel() }
                request.resume()
            }
        } onCancel: {
            transfer.task.withLock { $0 }?.cancel()
        }
    }
}

actor KirinkiEngine {
    nonisolated let file: URL
    private let allowDownload: @Sendable () throws -> Void
    private let readiness = OSAllocatedUnfairLock(initialState: (loaded: false, unloadRequested: false))
    nonisolated var isLoaded: Bool { readiness.withLock { $0.loaded } }
    private var handle: (any KirinkiDecoder)? {
        didSet {
            let ready = handle != nil
            readiness.withLock { $0.loaded = ready && !$0.unloadRequested }
        }
    }
    private let transfer = OSAllocatedUnfairLock<KirinkiTransfer?>(initialState: nil)
    nonisolated var progress: Double? { transfer.withLock { $0?.progress } }
    private var download: Task<Void, Error>?
    private let fetch: @Sendable (KirinkiTransfer) async throws -> URL
    private var generation = 0
    private var stopped = false

    private let open: @Sendable (URL) throws -> any KirinkiDecoder

    init(directory: URL,
         fetch: @escaping @Sendable (KirinkiTransfer) async throws -> URL = KirinkiTransfer.fetch,
         open: @escaping @Sendable (URL) throws -> any KirinkiDecoder,
         allowDownload: @escaping @Sendable () throws -> Void) {
        file = directory.appendingPathComponent(KirinkiFiles.name)
        self.fetch = fetch
        self.open = open
        self.allowDownload = allowDownload
    }

    nonisolated var installed: Bool { FileManager.default.fileExists(atPath: file.path) }

    func prepare() async throws {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        finishRequestedUnload()
        if handle != nil { return }
        let token = generation
        if !installed {
            if download == nil {
                try allowDownload()
                let current = KirinkiTransfer()
                transfer.withLock { $0 = current }
                download = Task {
                    defer {
                        if token == generation {
                            download = nil
                            transfer.withLock { $0 = nil }
                        }
                    }
                    let archive = try await fetch(current)
                    defer { try? FileManager.default.removeItem(at: archive) }
                    try Task.checkCancellation()
                    guard generation == token else { throw CancellationError() }
                    try KirinkiFiles.install(archive, at: file)
                }
            }
            try await download?.value
        }
        try Task.checkCancellation()
        guard token == generation else { throw CancellationError() }
        if handle == nil {
            handle = try open(file)
        }
    }

    func transcribe(_ samples: [Float], language: String) async throws -> String {
        let pieces = KirinkiAudio.pieces(samples)
        guard !pieces.isEmpty else { return "" }
        try await prepare()
        guard let handle else { throw CancellationError() }
        var texts: [String] = []
        for piece in pieces {
            try Task.checkCancellation()
            let text = try handle.decode(samples[piece], language: language)
            if !text.isEmpty { texts.append(text) }
        }
        try Task.checkCancellation()
        return KirinkiAudio.joined(texts)
    }

    /// Reports the model as unloaded at once, which the app checks right after asking. The memory is
    /// released by `finishRequestedUnload`, or by the next load if that comes first.
    nonisolated func requestUnload() {
        readiness.withLock { $0 = (loaded: false, unloadRequested: true) }
    }

    func finishRequestedUnload() {
        if readiness.withLock({ $0.unloadRequested }) { unload() }
    }

    func unload(stop: Bool = false) {
        stopped = stopped || stop
        generation += 1
        readiness.withLock { $0.unloadRequested = false }
        download?.cancel()
        download = nil
        transfer.withLock { $0 = nil }
        handle = nil
    }

    func remove() throws {
        unload()
        if installed { try FileManager.default.removeItem(at: file) }
    }
}
