// Compiled only for the Mac App Store edition (appstore-project.yml), which links
// Vendor/CrispASRCohere. The other builds run `CrispAsrServer`.
#if APPSTORE
import CrispASRCohere
import Foundation
import TypeWhisperPluginSDK
import os

/// Runs Cohere Transcribe 2 and Nano inside the app. The App Sandbox does not let the plugin
/// download and launch the CrispASR server, so this edition links the server's `cohere_v2`
/// backend. Text and word times are the same as from the server.
final class CrispAsrInProcess: @unchecked Sendable {
    private struct State {
        var isRunning = false
        var isStopped = false
    }

    /// Shared by all instances: GGML runs one request at a time, and a model loads only after
    /// the previous one has left memory.
    private static let queue = DispatchQueue(
        label: "com.typewhisper.cohere-transcribe.crispasr",
        qos: .userInitiated
    )
    private static let logger = Logger(subsystem: CohereLocalPlugin.pluginId, category: "CrispASR")

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// The instance whose model is in memory. Read and written only on `queue`.
    private nonisolated(unsafe) static var loaded: CrispAsrInProcess?
    /// Read and written only on `queue`.
    private var context: OpaquePointer?

    var isRunning: Bool {
        state.withLock { $0.isRunning }
    }

    func start(assets: CohereLocalModelAssets) async throws {
        let modelPath = assets.modelFileURL.path
        try await onQueue { [self] in
            guard !state.withLock({ $0.isStopped }) else { throw CancellationError() }
            // The plugin stops the previous model only after it lets a new load begin, so that
            // release can still be on its way to the queue.
            Self.loaded?.releaseModel()

            var parameters = cohere_v2_context_default_params()
            parameters.n_threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
            parameters.use_gpu = true
            parameters.verbosity = 0
            parameters.beam_size = 1
            parameters.word_timestamps = true
            parameters.timestamp_mode = Int32(COHERE_V2_TIMESTAMPS_BOUNDARY.rawValue)
            guard let context = cohere_v2_init_from_file(modelPath, parameters) else {
                throw CohereLocalPluginError.modelLoadFailed
            }
            self.context = context
            Self.loaded = self

            // Prepares the Metal pipelines, which would otherwise delay the first dictation.
            // Silence gives an empty transcript; no transcript means that the model cannot run.
            let silence = [Float](repeating: 0, count: CohereSpeechLead.sampleRate)
            guard Self.run(context, samples: silence[...], language: "en") != nil else {
                releaseModel()
                throw CohereLocalPluginError.modelLoadFailed
            }

            let isStopped = state.withLock { state -> Bool in
                state.isRunning = !state.isStopped
                return state.isStopped
            }
            // `stop` has queued the release of the context behind this block.
            guard !isStopped else { throw CancellationError() }
            Self.logger.info("Cohere Transcribe 2 is loaded in the app with Metal")
        }
    }

    func transcribe(audio: AudioData, language: String) async throws -> PluginTranscriptionResult {
        try await PluginAudioChunking.transcribe(audio) { chunk in
            try Task.checkCancellation()
            let drop = CohereSpeechLead.samplesToDrop(chunk.samples)
            let lead = Double(drop) / Double(CohereSpeechLead.sampleRate)
            let transcript = try await onQueue { [self] in
                guard let context else { throw CohereLocalPluginError.modelNotLoaded }
                guard let transcript = Self.run(context, samples: chunk.samples[drop...], language: language) else {
                    throw CohereLocalPluginError.transcriptionFailed
                }
                return transcript
            }
            let words = transcript.words.map {
                PluginWordTiming(text: $0.text, start: $0.start + lead, end: $0.end + lead)
            }
            PluginWordTimings.report(words)
            return PluginTranscriptionResult(
                text: transcript.text,
                detectedLanguage: language,
                segments: Self.segments(text: transcript.text, words: words, duration: chunk.duration)
            )
        }
    }

    /// Returns at once. A running request ends first, then the model leaves memory.
    func stop() {
        state.withLock {
            $0.isRunning = false
            $0.isStopped = true
        }
        Self.queue.async { [self] in
            releaseModel()
        }
    }

    /// Call only on `queue`.
    private func releaseModel() {
        if let context { cohere_v2_free(context) }
        context = nil
        if Self.loaded === self { Self.loaded = nil }
    }

    /// One segment from the first to the last word, as the server answers.
    private static func segments(
        text: String,
        words: [PluginWordTiming],
        duration: TimeInterval
    ) -> [PluginTranscriptionSegment] {
        guard !text.isEmpty else { return [] }
        return [
            PluginTranscriptionSegment(
                text: text,
                start: words.first?.start ?? 0,
                end: words.last?.end ?? duration
            ),
        ]
    }

    private static func run(
        _ context: OpaquePointer,
        samples: ArraySlice<Float>,
        language: String
    ) -> (text: String, words: [PluginWordTiming])? {
        guard samples.count <= Int(Int32.max) else { return nil }
        // Clean drops fillers such as "um"; the benchmark measured this mode.
        let result = samples.withUnsafeBufferPointer {
            cohere_v2_transcribe_ex(context, $0.baseAddress, Int32($0.count), language, "clean")
        }
        guard let result else { return nil }
        defer { cohere_v2_result_free(result) }
        guard let text = result.pointee.text else { return nil }
        if let error = result.pointee.align_error {
            logger.info("Word times are incomplete: \(String(cString: error), privacy: .public)")
        }
        let words = UnsafeBufferPointer(start: result.pointee.words, count: Int(result.pointee.n_words))
            .compactMap { word -> PluginWordTiming? in
                guard let wordText = word.text else { return nil }
                let text = String(cString: wordText).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return PluginWordTiming(text: text, start: Double(word.t0), end: Double(word.t1))
            }
        return (String(cString: text).trimmingCharacters(in: .whitespacesAndNewlines), words)
    }

    private func onQueue<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }
}
#endif
