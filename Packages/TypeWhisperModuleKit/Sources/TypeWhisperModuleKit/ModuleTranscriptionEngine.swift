import Combine
import SwiftUI

/// A speech-to-text engine that runs on this Mac, added through
/// `ModuleContributions.transcriptionEngines`. Since ModuleKit 2.5.
///
/// The app lists it with the transcription engines of its plugins, so
/// dictation, the Recorder, file transcription, watch folders and the local
/// API can use it. It counts as local: managed settings that keep audio on the
/// Mac allow it. Its page in the Integrations settings shows
/// `makeSettingsContent()`.
///
/// The app reads the members marked `@MainActor` on the main actor and keeps a
/// copy for code that runs elsewhere, so call the handler of
/// `observeChanges(_:)` whenever one of them changes. It runs `transcribe` and
/// the transcriptions of other local engines one at a time.
public protocol ModuleTranscriptionEngine: AnyObject, Sendable {
    /// Stable identifier. The app stores the choice of engine under it.
    ///
    /// Letters, digits, dots, hyphens and underscores, at most 128 characters.
    /// The app leaves out an engine with another identifier, or with one an
    /// earlier engine already uses, and loads no plugin with the same
    /// identifier. Identifiers are compared ignoring case.
    var id: String { get }

    /// The engine's name in pickers and settings.
    @MainActor var displayName: String { get }

    /// Whether the engine can transcribe now. While it cannot, the app uses
    /// another engine and returns to this one once it is available again.
    @MainActor var availability: ModuleTranscriptionAvailability { get }

    /// The models the user can choose from, downloaded or not.
    @MainActor var models: [ModuleTranscriptionModel] { get }

    /// The model transcriptions use, or nil when none is chosen.
    @MainActor var selectedModelID: String? { get }

    /// Makes a model of `models` the selected one and keeps that choice
    /// across launches. Unloads a loaded model that differs. Ignores an
    /// identifier the engine does not offer.
    @MainActor func selectModel(_ id: String)

    /// Calls `handler` on the main actor after a member marked `@MainActor`
    /// changed, until the returned value is cancelled or released.
    @MainActor func observeChanges(_ handler: @escaping @MainActor () -> Void) -> AnyCancellable

    /// Downloads the model when its files are missing, then loads it, and
    /// returns once it is loaded. Reports both in the model's `state`. A call
    /// for a model that is already being prepared waits for that preparation.
    /// Throws `CancellationError` when the task is cancelled.
    func prepare(modelID: String) async throws

    /// Frees the memory of the loaded model; its `state` is no longer
    /// `.loaded` when this returns. The app calls it after the time without use
    /// the user chose. A transcription that runs finishes with the model.
    @MainActor func unload()

    /// Deletes the downloaded files of a model, after unloading it.
    func deleteModel(_ id: String) async throws

    /// A dictation started recording with this engine. A loaded model can get
    /// ready for the transcription that follows.
    func prewarm()

    /// Transcribes with the loaded model `request.modelID`.
    ///
    /// Calls `progress` as the work advances. When it returns false, or the
    /// task is cancelled, stop and throw `CancellationError`.
    func transcribe(
        _ request: ModuleTranscriptionRequest,
        progress: @escaping @Sendable (ModuleTranscriptionProgress) -> Bool
    ) async throws -> ModuleTranscriptionResult

    /// The engine's settings, made each time its page shows. Nil shows none.
    @MainActor func makeSettingsContent() -> AnyView?
}

public extension ModuleTranscriptionEngine {
    func prewarm() {}

    @MainActor func makeSettingsContent() -> AnyView? { nil }
}

/// Whether a transcription engine can be used. Since ModuleKit 2.5.
public enum ModuleTranscriptionAvailability: Equatable, Sendable {
    case available
    /// The app shows `reason` where it offers the engine.
    case unavailable(reason: String)
}

/// A model of a transcription engine. Since ModuleKit 2.5.
public struct ModuleTranscriptionModel: Identifiable, Equatable, Sendable {
    /// Stable identifier, unique within the engine. The local API names the model by it.
    public var id: String
    public var displayName: String
    /// A short line next to the name, such as the download size.
    public var detail: String
    /// The languages the model transcribes, as ISO 639-1 codes such as "en".
    public var languages: [String]
    /// Whether the model recognizes the spoken language itself. Otherwise the
    /// app always passes one of `languages`, picked from the user's settings.
    public var detectsLanguage: Bool
    public var features: ModuleTranscriptionFeatures
    public var state: ModuleTranscriptionModelState

    public init(
        id: String,
        displayName: String,
        detail: String = "",
        languages: [String],
        detectsLanguage: Bool,
        features: ModuleTranscriptionFeatures = [],
        state: ModuleTranscriptionModelState
    ) {
        self.id = id
        self.displayName = displayName
        self.detail = detail
        self.languages = languages
        self.detectsLanguage = detectsLanguage
        self.features = features
        self.state = state
    }
}

/// What a transcription model does beyond plain text. Since ModuleKit 2.5.
public struct ModuleTranscriptionFeatures: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Returns when each word was spoken (`ModuleTranscriptionResult.words`).
    public static let wordTimestamps = ModuleTranscriptionFeatures(rawValue: 1 << 0)
    /// Favors the terms of the user's dictionary (`ModuleTranscriptionRequest.vocabulary`).
    public static let vocabulary = ModuleTranscriptionFeatures(rawValue: 1 << 1)
}

/// Where a model's files and memory are. Since ModuleKit 2.5.
public enum ModuleTranscriptionModelState: Equatable, Sendable {
    case notDownloaded
    /// `fraction` from 0 to 1, or nil while it is not known.
    case downloading(fraction: Double?)
    case downloaded
    case loading
    case loaded
}

/// One transcription. Since ModuleKit 2.5.
public struct ModuleTranscriptionRequest: Sendable {
    /// The sample rate of `samples`.
    public static let sampleRate = 16_000

    /// The model to transcribe with, one of the engine's loaded models.
    public var modelID: String
    /// Mono audio at `sampleRate`, from -1 to 1.
    public var samples: [Float]
    /// One of the model's `languages`, or nil to let the model detect the language.
    public var language: String?
    /// Terms from the user's dictionary to favor. Empty unless the model has
    /// the `.vocabulary` feature.
    public var vocabulary: [String]
    /// Whether the app uses `ModuleTranscriptionResult.words`. False unless the
    /// model has the `.wordTimestamps` feature.
    public var wantsWordTimestamps: Bool

    public init(
        modelID: String,
        samples: [Float],
        language: String? = nil,
        vocabulary: [String] = [],
        wantsWordTimestamps: Bool = false
    ) {
        self.modelID = modelID
        self.samples = samples
        self.language = language
        self.vocabulary = vocabulary
        self.wantsWordTimestamps = wantsWordTimestamps
    }

    /// The length of `samples` in seconds.
    public var duration: Double {
        Double(samples.count) / Double(Self.sampleRate)
    }
}

/// How far a transcription got. Since ModuleKit 2.5.
public struct ModuleTranscriptionProgress: Equatable, Sendable {
    /// The seconds of audio transcribed so far.
    public var processedSeconds: Double
    /// The seconds of audio in the request.
    public var totalSeconds: Double
    /// The text so far, which the app may show as a preview. Nil when there is none yet.
    public var previewText: String?

    public init(processedSeconds: Double, totalSeconds: Double, previewText: String? = nil) {
        self.processedSeconds = processedSeconds
        self.totalSeconds = totalSeconds
        self.previewText = previewText
    }
}

/// What a transcription returns. Since ModuleKit 2.5.
public struct ModuleTranscriptionResult: Sendable {
    public var text: String
    /// The language the model heard, as an ISO 639-1 code, or nil.
    public var detectedLanguage: String?
    /// Parts of `text` with their time in the audio, in seconds. May be empty.
    public var segments: [ModuleTimedText]
    /// The words with their time in the audio, in seconds. Empty unless the
    /// request asked for them.
    public var words: [ModuleTimedText]

    public init(
        text: String,
        detectedLanguage: String? = nil,
        segments: [ModuleTimedText] = [],
        words: [ModuleTimedText] = []
    ) {
        self.text = text
        self.detectedLanguage = detectedLanguage
        self.segments = segments
        self.words = words
    }
}

/// Text with its start and end in the audio, in seconds. Since ModuleKit 2.5.
public struct ModuleTimedText: Equatable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}
