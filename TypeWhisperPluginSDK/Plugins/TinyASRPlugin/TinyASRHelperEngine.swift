import Foundation
import os

/// Recognizes with dkaraush/tinyasr in the helper process, on the CPU. The first load starts the
/// process, and freeing the last model ends it. A process that crashed is replaced by the next load.
final class TinyASRHelperEngine: SpeechEngine {
    static let sampleRate = 16_000

    /// The authors measure Apple Silicon with four threads; the transcript is the same with any number.
    private static let threads: Int = {
        var cores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) == 0 else { return 4 }
        return Int(min(max(cores, 1), 4))
    }()

    private struct State {
        weak var helper: TinyASRHelper?
    }

    private let executable: URL
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(executable: URL) {
        self.executable = executable
    }

    /// The running process, for tests.
    var helper: TinyASRHelper? { state.withLock { $0.helper } }

    func loadModel(recognizer: URL, voiceActivity: URL) async throws -> any SpeechModel {
        let helper = try runningHelper()
        let (handle, languages) = try await helper.loadModel(
            recognizer: recognizer, voiceActivity: voiceActivity, threads: Self.threads
        )
        return TinyASRHelperModel(helper: helper, handle: handle, languages: languages)
    }

    func loadLanguageDetector(model: URL, voiceActivity: URL) async throws -> any SpokenLanguageDetector {
        let helper = try runningHelper()
        let handle = try await helper.loadDetector(model: model, voiceActivity: voiceActivity, threads: Self.threads)
        return TinyASRHelperDetector(helper: helper, handle: handle)
    }

    private func runningHelper() throws -> TinyASRHelper {
        try state.withLock { state in
            if let helper = state.helper, helper.isRunning { return helper }
            let helper = try TinyASRHelper(executable: executable)
            state.helper = helper
            return helper
        }
    }
}

private final class TinyASRHelperModel: SpeechModel {
    /// Audio handed over at once: a cancelled transcription stops after it at the latest.
    private static let pieceSampleCount = 30 * TinyASRHelperEngine.sampleRate

    let languages: [String]
    private let helper: TinyASRHelper
    private let handle: UInt64

    init(helper: TinyASRHelper, handle: UInt64, languages: [String]) {
        self.helper = helper
        self.handle = handle
        self.languages = languages
    }

    deinit { helper.close(handle) }

    var isUsable: Bool { helper.isRunning }

    func transcribe(
        _ samples: [Float],
        language: String,
        terms: [String],
        onProgress: @escaping @Sendable ([RecognizedWord]) -> Bool
    ) async throws -> [RecognizedWord] {
        let session = try await openSession(language: language, terms: terms, mode: .file)
        defer { helper.close(session) }
        return try await withTaskCancellationHandler {
            var words: [RecognizedWord] = []

            func add(_ reply: TinyASRHelper.Reply) throws {
                try Task.checkCancellation()
                guard let piece = reply.words else { throw SpeechEngineError.invalidOutput }
                guard !piece.isEmpty else { return }
                words += piece.map(\.recognized)
                guard onProgress(words) else { throw CancellationError() }
            }

            for start in stride(from: 0, to: samples.count, by: Self.pieceSampleCount) {
                try Task.checkCancellation()
                let piece = samples[start..<min(start + Self.pieceSampleCount, samples.count)]
                try await add(helper.push(piece, to: session))
            }
            try await add(helper.finish(session))
            return words
        } onCancel: { [helper] in
            helper.close(session)
        }
    }

    func makeLiveSession(language: String, terms: [String]) async throws -> any LiveSpeechSession {
        let handle = try await openSession(language: language, terms: terms, mode: .live)
        return TinyASRHelperLiveSession(model: self, helper: helper, handle: handle)
    }

    private func openSession(
        language: String, terms: [String], mode: TinyASRHelper.SessionMode
    ) async throws -> UInt64 {
        guard languages.contains(language) else { throw SpeechEngineError.unsupportedLanguage(language) }
        return try await helper.openSession(model: handle, language: language, terms: terms, mode: mode)
    }
}

/// Calls come one after another, as `LiveSpeechSession` is used. Only `cancel` may come in between.
private final class TinyASRHelperLiveSession: LiveSpeechSession, @unchecked Sendable {
    /// Keeps the model loaded while the session runs.
    private let model: TinyASRHelperModel
    private let helper: TinyASRHelper
    private let handle: UInt64
    private var output = TinyASRLiveOutput()

    init(model: TinyASRHelperModel, helper: TinyASRHelper, handle: UInt64) {
        self.model = model
        self.helper = helper
        self.handle = handle
    }

    deinit { helper.close(handle) }

    func append(_ samples: [Float]) async throws -> [RecognizedWord]? {
        try output.apply(try await helper.push(samples[...], to: handle).events) ? output.words : nil
    }

    func finish() async throws -> [RecognizedWord] {
        _ = try output.apply(try await helper.finish(handle).events)
        return output.committed
    }

    func cancel() { helper.close(handle) }
}

private final class TinyASRHelperDetector: SpokenLanguageDetector {
    /// The library hears only the first 30 s of speech, which a minute of recording contains.
    private static let maximumSampleCount = 60 * TinyASRHelperEngine.sampleRate
    private let helper: TinyASRHelper
    private let handle: UInt64

    init(helper: TinyASRHelper, handle: UInt64) {
        self.helper = helper
        self.handle = handle
    }

    deinit { helper.close(handle) }

    var isUsable: Bool { helper.isRunning }

    func speechDuration(in samples: [Float]) async throws -> Double {
        try await helper.speechDuration(in: samples.prefix(Self.maximumSampleCount), detector: handle)
    }

    func detect(in samples: [Float], among candidates: [String]) async throws -> DetectedLanguage? {
        guard !candidates.isEmpty,
              let detected = try await helper.detect(
                  in: samples.prefix(Self.maximumSampleCount), among: candidates, detector: handle
              ),
              let candidate = candidates.first(where: { $0.caseInsensitiveCompare(detected.language) == .orderedSame })
        else { return nil }
        return DetectedLanguage(code: candidate, probability: detected.probability)
    }
}

/// The words of a live session, rebuilt from the changes the library reports.
struct TinyASRLiveOutput {
    private(set) var committed: [RecognizedWord] = []
    private var open: [RecognizedWord] = []

    var words: [RecognizedWord] { committed + open }

    /// Returns whether the words changed.
    mutating func apply(_ events: [TinyASRHelper.Reply.Event]?) throws -> Bool {
        guard let events else { throw SpeechEngineError.invalidOutput }
        guard !events.isEmpty else { return false }
        let before = words
        for event in events {
            switch event.type {
            case "commit": committed += (event.words ?? []).map(\.recognized)
            case "replace": committed = (event.words ?? []).map(\.recognized)
            case "partial": open = ((event.open ?? []) + (event.tail ?? [])).map(\.recognized)
            default: break
            }
        }
        return words != before
    }
}
