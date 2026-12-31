import Foundation

// What the plugin needs from an engine. Nothing here names the one behind it, so another can
// take its place without a change in the rest of the plugin.

/// Loads what an engine needs from installed files. Never downloads anything.
protocol SpeechEngine: Sendable {
    func loadModel(recognizer: URL, voiceActivity: URL) async throws -> any SpeechModel
    func loadLanguageDetector(model: URL, voiceActivity: URL) async throws -> any SpokenLanguageDetector
}

/// A loaded recognizer. Its memory is freed with the last reference; a running transcription or
/// live session keeps it alive.
protocol SpeechModel: AnyObject, Sendable {
    /// The language codes the model file names, such as `de` or `zh-Hans`.
    var languages: [String] { get }
    /// False once the engine stopped. The model has to be loaded again then.
    var isUsable: Bool { get }

    /// Transcribes a finished recording, 16 kHz mono. The engine prefers `terms` where the audio
    /// leaves a choice; it may write them in another case. `onProgress` gets the words so far and
    /// returns false to stop. Cancelling the task stops after the current piece.
    func transcribe(
        _ samples: [Float],
        language: String,
        terms: [String],
        onProgress: @escaping @Sendable ([RecognizedWord]) -> Bool
    ) async throws -> [RecognizedWord]

    func makeLiveSession(language: String, terms: [String]) async throws -> any LiveSpeechSession
}

/// Recognizes audio while it is recorded.
protocol LiveSpeechSession: AnyObject, Sendable {
    /// Returns all words so far, with those that can still change, or nil when nothing changed.
    func append(_ samples: [Float]) async throws -> [RecognizedWord]?
    /// Recognizes the rest and returns the final words. The session is over afterwards.
    func finish() async throws -> [RecognizedWord]
    /// Ends the session without a result. Audio that is being recognized is still completed.
    func cancel()
}

/// Hears at most the first `maximumDuration` seconds of the audio it gets.
protocol SpokenLanguageDetector: AnyObject, Sendable {
    var isUsable: Bool { get }
    /// Seconds of speech in the audio, without silence, music and noise.
    func speechDuration(in samples: [Float]) async throws -> Double
    /// The likeliest of `candidates`, or nil when there is no speech or no known candidate.
    func detect(in samples: [Float], among candidates: [String]) async throws -> DetectedLanguage?
}

struct DetectedLanguage: Sendable, Equatable {
    /// One of the candidates, as it was passed.
    let code: String
    /// Probability among the candidates, 0 to 1.
    let probability: Double

    init(code: String, probability: Double) {
        self.code = code
        self.probability = probability
    }
}

struct RecognizedWord: Sendable, Equatable {
    let text: String
    /// Seconds from the start of the audio.
    let start: Double
    let end: Double
    /// Written without a space before it, as in Chinese.
    let joinsPrevious: Bool

    init(text: String, start: Double, end: Double, joinsPrevious: Bool = false) {
        self.text = text
        self.start = start
        self.end = end
        self.joinsPrevious = joinsPrevious
    }
}

extension Sequence<RecognizedWord> {
    var transcript: String {
        reduce(into: "") { text, word in
            if !text.isEmpty, !word.joinsPrevious { text += " " }
            text += word.text
        }
    }
}

enum SpeechEngineError: LocalizedError, Equatable {
    case loadFailed(String)
    case unsupportedLanguage(String)
    case invalidOutput
    /// The engine could not be started or ended by itself. Loading again starts it anew.
    case engineStopped

    var errorDescription: String? {
        let bundle = TinyASRPlugin.localizationBundle
        switch self {
        case .loadFailed:
            return String(localized: "The language could not be loaded. Remove it in the TinyASR settings and add it again.", bundle: bundle)
        case .unsupportedLanguage(let code):
            return TinyASRPluginError.languageUnavailable(code).errorDescription
        case .invalidOutput, .engineStopped:
            return String(localized: "TinyASR stopped unexpectedly. Try again.", bundle: bundle)
        }
    }
}
