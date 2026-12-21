import Foundation
import os
import TypeWhisperPluginSDK

/// Streams a dictation to Speechify while it is recorded.
///
/// Speechify ends a dictation after five minutes, from its start and of audio,
/// so a longer recording moves on to a new dictation before then: after four
/// minutes during a pause Speechify reports, and at 4:40 at the latest. The
/// earlier dictation gets `input.close` and finishes while the recording goes on.
/// The final text joins the text of every dictation in order. Audio goes out in
/// frames of 100 ms to one second, as it arrives. One task sends it, so a new
/// dictation never misses audio while it opens.
final class SpeechifyLiveTranscriptionSession: LiveTranscriptionSession, @unchecked Sendable {
    /// Opens a dictation that reports its live text and whether the speaker is
    /// speaking through the handlers.
    typealias Opener = @Sendable (
        _ onPartial: @Sendable @escaping (String) -> Void,
        _ onSpeech: @Sendable @escaping (Bool) -> Void
    ) async throws -> SpeechifyDictation

    static let minimumFrameSampleCount = SpeechifyDictation.sampleRate / 10
    static let maximumFrameSampleCount = SpeechifyDictation.sampleRate
    /// From here on a dictation moves to the next one at a pause.
    static let pauseRotationDuration: TimeInterval = 240
    /// A dictation moves to the next one here even without a pause, 20 s before
    /// Speechify's limit, so its close and text arrive in time.
    static let forcedRotationDuration: TimeInterval = 280
    /// `dictation.done` followed `input.close` after 0.15 to 0.35 s in our tests.
    static let finishTimeout: Duration = .seconds(15)

    private static let logger = Logger(subsystem: "com.typewhisper.speechify", category: "LiveSession")

    private struct State {
        /// Live text of each dictation, replaced by its final text once it finished.
        var texts: [Int: String] = [:]
        /// The dictations in which Speechify reported a pause that still lasts.
        var pauses: Set<Int> = []
        var dictations: [SpeechifyDictation] = []
        var failure: Error?
        var isCancelled = false
    }

    private let open: Opener
    private let verbatim: Bool
    private let onProgress: @Sendable (String) -> Bool
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let audio: AsyncStream<[Float]>
    private let audioContinuation: AsyncStream<[Float]>.Continuation
    private var pipeline: Task<[SpeechifyDictationResult], Error>?

    private init(
        open: @escaping Opener,
        verbatim: Bool,
        onProgress: @Sendable @escaping (String) -> Bool
    ) {
        self.open = open
        self.verbatim = verbatim
        self.onProgress = onProgress
        (audio, audioContinuation) = AsyncStream<[Float]>.makeStream()
    }

    /// Opens the first dictation and returns once Speechify started it.
    static func start(
        verbatim: Bool,
        onProgress: @Sendable @escaping (String) -> Bool,
        open: @escaping Opener
    ) async throws -> SpeechifyLiveTranscriptionSession {
        let session = SpeechifyLiveTranscriptionSession(open: open, verbatim: verbatim, onProgress: onProgress)
        let first = try await session.openDictation(number: 0)
        session.pipeline = Task { [session] in
            try await session.run(first: first)
        }
        return session
    }

    /// The live text of all dictations so far.
    var currentText: String {
        Self.joined(state.withLock { $0.texts })
    }

    func appendAudio(samples: [Float]) async throws {
        try state.withLock { state in
            if state.isCancelled { throw CancellationError() }
            if let failure = state.failure { throw failure }
        }
        guard !samples.isEmpty else { return }
        audioContinuation.yield(samples)
    }

    func finish() async throws -> PluginTranscriptionResult {
        audioContinuation.finish()
        guard let pipeline else {
            throw PluginTranscriptionError.networkError("Speechify live session did not start")
        }
        let start = ContinuousClock.now
        let results: [SpeechifyDictationResult]
        do {
            results = try await pipeline.value
        } catch {
            abortAll()
            throw state.withLock { $0.failure } ?? error.speechifyUnwrapped
        }
        let text = Self.joined(Dictionary(uniqueKeysWithValues: results.enumerated().map {
            ($0.offset, $0.element.output(verbatim: verbatim))
        }))
        Self.logger.info("Live session finished: \(results.count) dictation(s), final text after \(start.duration(to: .now), privacy: .public)")
        return PluginTranscriptionResult(text: text, detectedLanguage: SpeechifyPlugin.languageCode)
    }

    func cancel() async {
        let wasCancelled = state.withLock { state in
            defer { state.isCancelled = true }
            return state.isCancelled
        }
        guard !wasCancelled else { return }
        audioContinuation.finish()
        pipeline?.cancel()
        abortAll()
        Self.logger.info("Live session cancelled")
    }

    // MARK: Pipeline

    private func run(first: SpeechifyDictation) async throws -> [SpeechifyDictationResult] {
        var current = first
        var number = 0
        var openedAt = ContinuousClock.now
        var finishing: [Task<SpeechifyDictationResult, Error>] = []
        var buffer: [Float] = []

        do {
            for await samples in audio {
                buffer.append(contentsOf: samples)
                while buffer.count >= Self.minimumFrameSampleCount {
                    if await shouldMoveOn(from: current, number: number, openedAt: openedAt) {
                        finishing.append(finishTask(current, number: number))
                        number += 1
                        current = try await openDictation(number: number)
                        openedAt = ContinuousClock.now
                    }
                    let count = min(buffer.count, Self.maximumFrameSampleCount)
                    try await current.send(samples: Array(buffer.prefix(count)))
                    buffer.removeFirst(count)
                }
            }
            if state.withLock({ $0.isCancelled }) { throw CancellationError() }
            if !buffer.isEmpty {
                try await current.send(samples: buffer)
            }
            finishing.append(finishTask(current, number: number))

            var results: [SpeechifyDictationResult] = []
            for task in finishing {
                results.append(try await task.value)
            }
            return results
        } catch {
            finishing.forEach { $0.cancel() }
            state.withLock { state in
                if state.failure == nil { state.failure = error.speechifyUnwrapped }
            }
            abortAll()
            throw error
        }
    }

    /// Whether the audio from here on goes to a new dictation.
    private func shouldMoveOn(from dictation: SpeechifyDictation, number: Int, openedAt: ContinuousClock.Instant) async -> Bool {
        Self.shouldMoveOn(
            sentDuration: await dictation.sentDuration,
            openDuration: openedAt.duration(to: .now),
            pauseReported: state.withLock { $0.pauses.contains(number) }
        )
    }

    static func shouldMoveOn(sentDuration: TimeInterval, openDuration: Duration, pauseReported: Bool) -> Bool {
        let elapsed = max(sentDuration, Double(openDuration.components.seconds))
        if elapsed >= forcedRotationDuration { return true }
        return elapsed >= pauseRotationDuration && pauseReported
    }

    /// Finishes a dictation; its final text then replaces its live text, also in
    /// the preview while the recording goes on.
    private func finishTask(_ dictation: SpeechifyDictation, number: Int) -> Task<SpeechifyDictationResult, Error> {
        let verbatim = self.verbatim
        return Task { [weak self] in
            let result = try await dictation.finish(timeout: Self.finishTimeout)
            self?.state.withLock { $0.texts[number] = result.output(verbatim: verbatim) }
            return result
        }
    }

    private func openDictation(number: Int) async throws -> SpeechifyDictation {
        let dictation = try await open(
            { [weak self] text in self?.received(text, from: number) },
            { [weak self] isSpeaking in self?.received(isSpeaking: isSpeaking, in: number) }
        )
        let isCancelled = state.withLock { state in
            state.dictations.append(dictation)
            state.pauses.remove(number)
            return state.isCancelled
        }
        if isCancelled {
            dictation.abort()
            throw CancellationError()
        }
        if number > 0 {
            Self.logger.info("Moved on to dictation \(number + 1)")
        }
        return dictation
    }

    private func received(_ text: String, from number: Int) {
        let (snapshot, isCancelled) = state.withLock { state in
            state.texts[number] = text
            return (state.texts, state.isCancelled)
        }
        let joined = Self.joined(snapshot)
        guard !joined.isEmpty, !isCancelled else { return }
        _ = onProgress(joined)
    }

    private func received(isSpeaking: Bool, in number: Int) {
        state.withLock { state in
            if isSpeaking {
                state.pauses.remove(number)
            } else {
                state.pauses.insert(number)
            }
        }
    }

    private func abortAll() {
        let dictations = state.withLock { $0.dictations }
        dictations.forEach { $0.abort() }
    }

    static func joined(_ texts: [Int: String]) -> String {
        texts.keys.sorted()
            .compactMap { texts[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
