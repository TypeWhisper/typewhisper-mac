import AVFoundation
import Foundation

enum DictationRecoveryRetentionPolicy: Int, CaseIterable, Sendable {
    case immediately = -1
    case oneDay = 1
    case sevenDays = 7
    case thirtyDays = 30
    case sixtyDays = 60
    case ninetyDays = 90
    case oneHundredEightyDays = 180
    case never = 0

    static let defaultPolicy: Self = .thirtyDays

    static func load(from defaults: UserDefaults) -> Self {
        guard let storedValue = defaults.object(forKey: UserDefaultsKeys.dictationRecoveryRetentionDays) as? NSNumber,
              let policy = Self(rawValue: storedValue.intValue)
        else {
            return defaultPolicy
        }
        return policy
    }

    var keepsRecoveryFiles: Bool {
        self != .immediately
    }

    var retentionDays: Int? {
        rawValue > 0 ? rawValue : nil
    }
}

struct DictationRecoveryPreservationResult: Equatable, Sendable {
    let latestRecoveryURL: URL?
    let newlyPreservedURL: URL?
}

enum DictationRecoveryAudioCompressorError: Error, Equatable {
    case emptyAudio
    case invalidBuffer
    case lengthMismatch
}

/// Transcodes a finished PCM16 WAV recovery recording to AAC. Recording itself stays
/// WAV because an unfinished `.m4a` is unreadable.
enum DictationRecoveryAudioCompressor {
    static let fileExtension = "m4a"
    /// An eighth of 16 kHz mono PCM16 (256 kbit/s).
    static let bitRate = 32_000

    private static let chunkFrameCount: AVAudioFrameCount = 65_536
    /// AAC rounds the frame count to its packet size.
    private static let lengthToleranceFrames: AVAudioFramePosition = 4_096

    static func compress(wavURL: URL, to destinationURL: URL) throws {
        let source = try AVAudioFile(forReading: wavURL)
        let format = source.processingFormat
        guard source.length > 0 else { throw DictationRecoveryAudioCompressorError.emptyAudio }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrameCount) else {
            throw DictationRecoveryAudioCompressorError.invalidBuffer
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderBitRateKey: bitRate,
        ]
        // The file is finalized when `output` is released.
        do {
            let output = try AVAudioFile(
                forWriting: destinationURL,
                settings: settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
            while source.framePosition < source.length {
                try source.read(into: buffer)
                guard buffer.frameLength > 0 else { break }
                try output.write(from: buffer)
            }
        }

        let written = try AVAudioFile(forReading: destinationURL)
        guard abs(written.length - source.length) <= lengthToleranceFrames else {
            throw DictationRecoveryAudioCompressorError.lengthMismatch
        }
    }
}

/// Persists the active dictation as a temporary 16 kHz mono PCM WAV so the
/// audio can be recovered after a failure or an apparently successful but incomplete result.
/// Preserved recordings are transcoded to AAC; a recording stays WAV if that fails.
///
/// Appended samples are batched in memory and written in chunks of `writeBatchSampleCount`.
/// Preservation always flushes the remainder first, so preserved files contain every
/// appended sample. The active file itself is never recoverable after a crash (it is
/// deleted on launch because its header is only finalized on preservation).
final class DictationRecoveryAudioStore: @unchecked Sendable {
    typealias Compressor = @Sendable (_ wavURL: URL, _ destinationURL: URL) throws -> Void

    /// About one second of 16 kHz audio (32 KiB of PCM16) per file write.
    static let writeBatchSampleCount = 16_384

    private enum Constants {
        static let sampleRate: UInt32 = 16_000
        static let bitsPerSample: UInt16 = 16
        static let channelCount: UInt16 = 1
        static let bytesPerSample = 2
        static let wavHeaderByteCount = 44
        static let activeFileName = "active-dictation-recovery.wav"
        static let compressingFileName = "active-dictation-recovery.partial.m4a"
        static let legacyLatestFileName = "last-dictation-recovery.wav"
        static let recoveryFilePrefix = "dictation-recovery-"
        static let recentSuccessPrefix = "recent-dictation-"
        static let maximumRecentSuccesses = 3
        static let recentSuccessLifetime: TimeInterval = 24 * 60 * 60
        static let wavFileExtension = "wav"
        static let recoveryFileExtensions = [wavFileExtension, DictationRecoveryAudioCompressor.fileExtension]
    }

    private let directory: URL
    private let activeFileURL: URL
    private let compressingFileURL: URL
    private let fileManager: FileManager
    private let compressor: Compressor?
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "com.typewhisper.dictation-recovery-audio", qos: .utility)

    private var activeHandle: FileHandle?
    /// Samples written to the active file; pending samples are not included.
    private var activeSampleCount = 0
    private var pendingPCMSamples: [Int16] = []
    private var hasActiveRecording = false
    private var recoverySerialNumber: UInt64 = 0
    private var retentionPolicy: DictationRecoveryRetentionPolicy

    init(
        directory: URL = AppConstants.appSupportDirectory
            .appendingPathComponent("dictation-recovery", isDirectory: true),
        fileManager: FileManager = .default,
        retentionPolicy: DictationRecoveryRetentionPolicy = .defaultPolicy,
        compressor: Compressor? = DictationRecoveryAudioCompressor.compress,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        let standardizedInput = directory.standardizedFileURL
        let standardizedDirectory: URL
        if fileManager.fileExists(atPath: standardizedInput.path) {
            standardizedDirectory = standardizedInput.resolvingSymlinksInPath().standardizedFileURL
        } else {
            let resolvedParent = standardizedInput
                .deletingLastPathComponent()
                .resolvingSymlinksInPath()
                .standardizedFileURL
            standardizedDirectory = resolvedParent
                .appendingPathComponent(standardizedInput.lastPathComponent, isDirectory: true)
                .standardizedFileURL
        }
        self.directory = standardizedDirectory
        self.activeFileURL = standardizedDirectory.appendingPathComponent(Constants.activeFileName)
        self.compressingFileURL = standardizedDirectory.appendingPathComponent(Constants.compressingFileName)
        self.fileManager = fileManager
        self.compressor = compressor
        self.retentionPolicy = retentionPolicy
        self.now = now

        // An active file cannot be recovered safely because its WAV header is
        // finalized only after recording stops. Never leave crash residue on disk.
        removeItemIfExists(at: activeFileURL)
        removeItemIfExists(at: compressingFileURL)
        applyRetentionPolicy()
    }

    var recoveryURLs: [URL] {
        queue.sync {
            applyRetentionPolicy()
            return storedRecoveryURLs()
        }
    }

    var latestRecoveryURL: URL? {
        queue.sync {
            applyRetentionPolicy()
            return storedRecoveryURLs().first
        }
    }

    func startNewRecording() {
        queue.sync { openNewRecording() }
    }

    /// Starts a new recording without waiting for the disk. Audio appended afterwards still goes
    /// into the new file. The completion runs on the store's queue with the kept recordings.
    func startNewRecordingInBackground(completion: @escaping @Sendable ([URL]) -> Void) {
        queue.async { [self] in
            openNewRecording()
            completion(storedRecoveryURLs())
        }
    }

    private func openNewRecording() {
        closeActiveHandle()
        removeItemIfExists(at: activeFileURL)
        activeSampleCount = 0
        hasActiveRecording = false
        applyRetentionPolicy()

        guard retentionPolicy.keepsRecoveryFiles else { return }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        guard !itemExists(at: activeFileURL) else { return }

        fileManager.createFile(
            atPath: activeFileURL.path,
            contents: Self.wavHeader(sampleCount: 0),
            attributes: nil
        )
        activeHandle = try? FileHandle(forWritingTo: activeFileURL)
        _ = try? activeHandle?.seekToEnd()
        activeSampleCount = 0
        hasActiveRecording = activeHandle != nil
        if hasActiveRecording {
            pendingPCMSamples.reserveCapacity(Self.writeBatchSampleCount + 4_096)
        }
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }

        queue.async { [weak self, samples] in
            guard let self, self.hasActiveRecording, self.activeHandle != nil else { return }
            Self.appendPCM16(from: samples, to: &self.pendingPCMSamples)
            if self.pendingPCMSamples.count >= Self.writeBatchSampleCount {
                self.flushPendingSamples()
            }
        }
    }

    /// Writes batched samples to the active file. A write failure drops the active
    /// recording, matching the behavior of the former per-buffer writes.
    private func flushPendingSamples() {
        guard !pendingPCMSamples.isEmpty else { return }
        guard hasActiveRecording, let activeHandle else {
            pendingPCMSamples.removeAll(keepingCapacity: true)
            return
        }

        do {
            try pendingPCMSamples.withUnsafeBytes { bytes in
                try activeHandle.write(contentsOf: bytes)
            }
            activeSampleCount += pendingPCMSamples.count
            pendingPCMSamples.removeAll(keepingCapacity: true)
        } catch {
            closeActiveHandle()
            removeItemIfExists(at: activeFileURL)
            hasActiveRecording = false
            activeSampleCount = 0
        }
    }

    @discardableResult
    func preserveActiveRecording() -> URL? {
        preserveActiveRecordingResult().latestRecoveryURL
    }

    func preserveActiveRecordingResult(successful: Bool = false) -> DictationRecoveryPreservationResult {
        queue.sync {
            preserveActiveRecordingResultOnQueue(successful: successful)
        }
    }

    /// Preserves the active recording without blocking the caller. The store's serial queue
    /// runs it before any operation requested later, including the next `startNewRecording`,
    /// so the finished recording cannot be replaced before it is preserved.
    func preserveActiveRecordingResultInBackground(
        successful: Bool = false,
        completion: @escaping @Sendable (DictationRecoveryPreservationResult, [URL]) -> Void
    ) {
        queue.async { [self] in
            let result = preserveActiveRecordingResultOnQueue(successful: successful)
            completion(result, storedRecoveryURLs())
        }
    }

    /// Blocks until every operation queued before this call, such as a background
    /// preservation, has finished.
    func waitForPendingOperations() {
        queue.sync {}
    }

    private func preserveActiveRecordingResultOnQueue(successful: Bool) -> DictationRecoveryPreservationResult {
        guard retentionPolicy.keepsRecoveryFiles else {
            closeActiveHandle()
            activeSampleCount = 0
            hasActiveRecording = false
            removeItemIfExists(at: activeFileURL)
            removeStoredRecoveries()
            return DictationRecoveryPreservationResult(
                latestRecoveryURL: nil,
                newlyPreservedURL: nil
            )
        }

        flushPendingSamples()
        guard hasActiveRecording else {
            return DictationRecoveryPreservationResult(
                latestRecoveryURL: storedRecoveryURLs().first,
                newlyPreservedURL: nil
            )
        }

        closeActiveHandle()
        hasActiveRecording = false

        guard activeSampleCount > 0 else {
            activeSampleCount = 0
            removeItemIfExists(at: activeFileURL)
            return DictationRecoveryPreservationResult(
                latestRecoveryURL: storedRecoveryURLs().first,
                newlyPreservedURL: nil
            )
        }

        finalizeActiveWavHeader(sampleCount: activeSampleCount)
        let compressed = compressActiveRecording()
        let recoveryURL = makeUniqueRecoveryFileURL(
            successful: successful,
            fileExtension: compressed ? DictationRecoveryAudioCompressor.fileExtension : Constants.wavFileExtension
        )

        do {
            try fileManager.moveItem(at: compressed ? compressingFileURL : activeFileURL, to: recoveryURL)
            if compressed {
                removeItemIfExists(at: activeFileURL)
            }
            activeSampleCount = 0
            applyRetentionPolicy()
            let canonicalRecoveryURL = canonicalFileURL(recoveryURL)
            let retained = isStoredRecoveryFile(recoveryURL)
            return DictationRecoveryPreservationResult(
                latestRecoveryURL: retained ? canonicalRecoveryURL : storedRecoveryURLs().first,
                newlyPreservedURL: retained ? canonicalRecoveryURL : nil
            )
        } catch {
            activeSampleCount = 0
            removeItemIfExists(at: activeFileURL)
            removeItemIfExists(at: compressingFileURL)
            return DictationRecoveryPreservationResult(
                latestRecoveryURL: storedRecoveryURLs().first,
                newlyPreservedURL: nil
            )
        }
    }

    /// Writes an AAC copy of the finalized active WAV. Returns false, leaving the WAV
    /// as the recording to preserve, when compression is off or fails.
    private func compressActiveRecording() -> Bool {
        guard let compressor else { return false }
        removeItemIfExists(at: compressingFileURL)
        guard !itemExists(at: compressingFileURL) else { return false }

        do {
            try compressor(activeFileURL, compressingFileURL)
            return isRegularNonSymlinkFile(compressingFileURL)
        } catch {
            removeItemIfExists(at: compressingFileURL)
            return false
        }
    }

    @discardableResult
    func updateRetentionPolicy(_ policy: DictationRecoveryRetentionPolicy) -> [URL] {
        queue.sync {
            retentionPolicy = policy
            applyRetentionPolicy()
            return storedRecoveryURLs()
        }
    }

    @discardableResult
    func refreshRetention() -> [URL] {
        queue.sync {
            applyRetentionPolicy()
            return storedRecoveryURLs()
        }
    }

    func discardActiveRecording(keepingLatest: Bool = true) {
        queue.sync {
            closeActiveHandle()
            activeSampleCount = 0
            hasActiveRecording = false
            removeItemIfExists(at: activeFileURL)
            if !keepingLatest {
                removeStoredRecoveries()
            }
        }
    }

    func discardLatestRecovery() {
        queue.sync {
            guard let latestRecoveryURL = storedRecoveryURLs().first else { return }
            removeItemIfExists(at: latestRecoveryURL)
        }
    }

    func discardRecovery(at url: URL) {
        queue.sync {
            guard isStoredRecoveryFile(url) else { return }
            removeItemIfExists(at: url)
        }
    }

    func discardAllRecoveries() {
        queue.sync {
            removeStoredRecoveries()
        }
    }

    private func storedRecoveryURLs() -> [URL] {
        guard fileManager.fileExists(atPath: directory.path),
              let urls = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
              )
        else {
            return []
        }

        return urls
            .filter(isStoredRecoveryFile)
            .map { directory.appendingPathComponent($0.lastPathComponent) }
            .sorted { lhs, rhs in
                let lhsDate = contentModificationDate(for: lhs)
                let rhsDate = contentModificationDate(for: rhs)
                if lhsDate != rhsDate {
                    return lhsDate > rhsDate
                }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
    }

    private func isStoredRecoveryFile(_ url: URL) -> Bool {
        let canonicalURL = canonicalFileURL(url)
        guard canonicalURL.deletingLastPathComponent() == directory else { return false }
        guard isRegularNonSymlinkFile(url) else { return false }
        let fileName = url.lastPathComponent
        return fileName == Constants.legacyLatestFileName || isGeneratedRecoveryFileName(fileName)
    }

    private func isGeneratedRecoveryFileName(_ fileName: String) -> Bool {
        let prefix = fileName.hasPrefix(Constants.recentSuccessPrefix)
            ? Constants.recentSuccessPrefix : Constants.recoveryFilePrefix
        guard fileName.hasPrefix(prefix),
              let suffix = Constants.recoveryFileExtensions.map({ ".\($0)" }).first(where: fileName.hasSuffix)
        else {
            return false
        }

        let stemStart = fileName.index(fileName.startIndex, offsetBy: prefix.count)
        let stemEnd = fileName.index(fileName.endIndex, offsetBy: -suffix.count)
        let components = fileName[stemStart..<stemEnd].split(separator: "-", omittingEmptySubsequences: false)
        guard components.count == 4 || components.count == 5 else { return false }
        guard hasASCIIDigits(components[0], count: 8),
              hasASCIIDigits(components[1], count: 6),
              hasASCIIDigits(components[2], count: 3),
              components[3].count >= 4,
              hasASCIIDigits(components[3])
        else {
            return false
        }

        return components.count == 4 || hasASCIIDigits(components[4])
    }

    private func hasASCIIDigits(_ value: Substring, count: Int? = nil) -> Bool {
        guard !value.isEmpty, count == nil || value.count == count else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) }
    }

    private func contentModificationDate(for url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    private func canonicalFileURL(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    private func isRegularNonSymlinkFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    private func itemExists(at url: URL) -> Bool {
        if fileManager.fileExists(atPath: url.path) {
            return true
        }
        return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    static func isRecentSuccessfulRecording(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix(Constants.recentSuccessPrefix)
    }

    private func makeUniqueRecoveryFileURL(successful: Bool, fileExtension: String) -> URL {
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        recoverySerialNumber += 1
        let prefix = successful ? Constants.recentSuccessPrefix : Constants.recoveryFilePrefix
        let baseName = "\(prefix)\(Self.recoveryTimestamp(from: now()))-\(String(format: "%04llu", recoverySerialNumber))"
        var candidate = directory
            .appendingPathComponent(baseName)
            .appendingPathExtension(fileExtension)
        var collisionIndex = 2

        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory
                .appendingPathComponent("\(baseName)-\(collisionIndex)")
                .appendingPathExtension(fileExtension)
            collisionIndex += 1
        }

        return candidate
    }

    private func removeStoredRecoveries() {
        for url in storedRecoveryURLs() {
            removeItemIfExists(at: url)
        }
    }

    private func applyRetentionPolicy() {
        guard retentionPolicy.keepsRecoveryFiles else {
            closeActiveHandle()
            activeSampleCount = 0
            hasActiveRecording = false
            removeItemIfExists(at: activeFileURL)
            removeStoredRecoveries()
            return
        }

        let currentDate = now()
        // Successful provider responses are not a completeness guarantee. Keep a
        // small retry buffer independently of heuristics, never displacing failures.
        let recentSuccesses = storedRecoveryURLs().filter(Self.isRecentSuccessfulRecording)
        let recentCutoff = currentDate.addingTimeInterval(-Constants.recentSuccessLifetime)
        for (index, url) in recentSuccesses.enumerated()
            where index >= Constants.maximumRecentSuccesses || contentModificationDate(for: url) < recentCutoff {
            removeItemIfExists(at: url)
        }

        guard let retentionDays = retentionPolicy.retentionDays else { return }
        let cutoff = Calendar.current.date(byAdding: .day, value: -retentionDays, to: currentDate) ?? currentDate
        for url in storedRecoveryURLs() where contentModificationDate(for: url) < cutoff {
            removeItemIfExists(at: url)
        }
    }

    private func finalizeActiveWavHeader(sampleCount: Int) {
        guard let handle = try? FileHandle(forWritingTo: activeFileURL) else { return }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Self.wavHeader(sampleCount: sampleCount))
        } catch {
            removeItemIfExists(at: activeFileURL)
        }
    }

    /// Drops samples that were not flushed yet; call `flushPendingSamples()` first to keep them.
    private func closeActiveHandle() {
        pendingPCMSamples.removeAll(keepingCapacity: true)
        try? activeHandle?.synchronize()
        try? activeHandle?.close()
        activeHandle = nil
    }

    private func removeItemIfExists(at url: URL) {
        guard fileManager.fileExists(atPath: url.path), isRegularNonSymlinkFile(url) else { return }
        try? fileManager.removeItem(at: url)
    }

    /// Appends little-endian PCM16 values so the buffer's bytes can be written as-is.
    private static func appendPCM16(from samples: [Float], to pcmSamples: inout [Int16]) {
        for sample in samples {
            let clamped = max(-1, min(1, sample))
            let scaled = Int16(clamped * Float(Int16.max))
            pcmSamples.append(scaled.littleEndian)
        }
    }

    private static func wavHeader(sampleCount: Int) -> Data {
        let dataByteCount = UInt32(sampleCount * Constants.bytesPerSample)
        let fileByteCount = UInt32(Constants.wavHeaderByteCount - 8) + dataByteCount
        let byteRate = Constants.sampleRate * UInt32(Constants.channelCount) * UInt32(Constants.bytesPerSample)
        let blockAlign = Constants.channelCount * Constants.bitsPerSample / 8

        var data = Data()
        data.reserveCapacity(Constants.wavHeaderByteCount)
        data.appendASCII("RIFF")
        data.appendLittleEndian(fileByteCount)
        data.appendASCII("WAVE")
        data.appendASCII("fmt ")
        data.appendLittleEndian(UInt32(16))
        data.appendLittleEndian(UInt16(1))
        data.appendLittleEndian(Constants.channelCount)
        data.appendLittleEndian(Constants.sampleRate)
        data.appendLittleEndian(byteRate)
        data.appendLittleEndian(blockAlign)
        data.appendLittleEndian(Constants.bitsPerSample)
        data.appendASCII("data")
        data.appendLittleEndian(dataByteCount)
        return data
    }

    private static func recoveryTimestamp(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return formatter.string(from: date)
    }
}

private extension Data {
    mutating func appendASCII(_ string: String) {
        append(contentsOf: string.utf8)
    }

    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }
}
