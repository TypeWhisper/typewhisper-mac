import Foundation
import os
import TypeWhisperPluginSDK

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "typewhisper-mac", category: "StreamingHandler")

final class StreamingHandler: @unchecked Sendable {
    enum FinishOutcome {
        /// No live session ran.
        case noLiveSession
        case finished(TranscriptionResult)
        /// The live session lost audio, could not finalize or stopped returning text,
        /// so its text may be missing part of the recording; the caller transcribes
        /// the full recording.
        case failed

        var result: TranscriptionResult? {
            if case .finished(let result) = self { result } else { nil }
        }
    }

    private struct SharedState {
        var confirmedStreamingText = ""
        var liveSessionHandle: ModelManagerService.LiveTranscriptionSessionHandle?
        var normalizeNumbers: Bool?
        var configuredLanguage: String?
        var configuredLanguageCandidates: [String] = []
        var task: TranscriptionTask = .transcribe
        /// The engine reports complete snapshots, so a shorter text replaces a longer one.
        var replacesLiveSessionPreview = false
        var livePreviewAudioGate = LivePreviewAudioGate()
        var sampleCursor = 0
        var liveSessionAppendFailed = false
        /// Latest text the live session reported, the longest its preview held so far or
        /// since a spoken edit shortened it (letters and digits only), and how much
        /// speech it was sent since that grew.
        var lastLiveSessionText = ""
        var longestLiveSessionText = ""
        /// Hashes of the texts the preview held, and the longest text before each of the
        /// latest edits. After an edit the preview can go back to one of them or to a
        /// part of it, which adds nothing new.
        var heldLiveSessionTextHashes: Set<Int> = []
        var liveSessionTextsBeforeEdits: [String] = []
        var speechSentSinceLiveSessionText: TimeInterval = 0
        /// Advances on every reset, so a replaced session's late append failure is
        /// not attributed to the session that follows it.
        var sessionGeneration: UInt64 = 0
    }

    private static let liveSessionPollInterval: Duration = .milliseconds(350)
    private static let fallbackPollInterval: Duration = .seconds(3)
    private static let fallbackPreviewWindowDuration: TimeInterval = 10
    private static let livePreviewSampleRate: Double = 16_000
    private static let livePreviewSustainedSilenceDuration: TimeInterval = 1.4
    /// Speech a live session may receive without new text before a final result that
    /// adds no text counts as a session that stopped transcribing.
    private static let liveSessionStallSpeechDuration: TimeInterval = 5
    /// Letters and digits a complete snapshot loses at once when a spoken edit, such as
    /// "delete the last sentence", took text out. Dictation regains a smaller loss well
    /// within `liveSessionStallSpeechDuration`.
    private static let liveSessionEditMinimumLength = 12
    /// Keeps a long recording, whose engine often revises its text, from collecting copies.
    private static let liveSessionRememberedEditCount = 16
    private static let recordingReplayChunkSize = 4_096

    private struct LivePreviewAudioActivity {
        var duration: TimeInterval
        var containsSpeech: Bool
        var speechDuration: TimeInterval
        var trailingQuietDuration: TimeInterval
    }

    private struct LivePreviewAudioGate {
        var hasObservedSpeech = false
        var consecutiveQuietDuration: TimeInterval = 0

        mutating func update(with activity: LivePreviewAudioActivity) -> LivePreviewAudioGateSnapshot {
            if activity.containsSpeech {
                hasObservedSpeech = true
                consecutiveQuietDuration = activity.trailingQuietDuration
            } else {
                consecutiveQuietDuration += activity.duration
            }

            return snapshot
        }

        var snapshot: LivePreviewAudioGateSnapshot {
            LivePreviewAudioGateSnapshot(
                hasObservedSpeech: hasObservedSpeech,
                consecutiveQuietDuration: consecutiveQuietDuration
            )
        }
    }

    private struct LivePreviewAudioGateSnapshot {
        var hasObservedSpeech: Bool
        var consecutiveQuietDuration: TimeInterval

        var suppressesAdditivePreview: Bool {
            !hasObservedSpeech || consecutiveQuietDuration >= StreamingHandler.livePreviewSustainedSilenceDuration
        }
    }

    private var streamingTask: Task<Void, Never>?
    @MainActor private var pendingStreamingStopTask: Task<Void, Never>?
    @MainActor private var streamingStopGeneration: UInt64 = 0
    private let progressText = OSAllocatedUnfairLock(initialState: "")
    private let sharedState = OSAllocatedUnfairLock(initialState: SharedState())

    private let modelManager: ModelManagerService
    /// False for dictations, whose text has no speaker labels, so engines leave out the
    /// diarization they bill for.
    private let requestsSpeakerLabels: Bool
    /// Whether live sessions are dictations into the focused app, for which an engine may read
    /// the text field the text goes into.
    private let allowsDictationContext: Bool
    private let bufferProvider: () -> [Float]
    private let recentBufferProvider: (TimeInterval) -> [Float]
    private let bufferDeltaProvider: (Int) -> (samples: [Float], nextOffset: Int)
    private let bufferedDurationProvider: () -> Double

    var onPartialTextUpdate: ((String) -> Void)?
    var onStreamingStateChange: ((Bool) -> Void)?

    init(
        modelManager: ModelManagerService,
        bufferProvider: @escaping () -> [Float],
        recentBufferProvider: @escaping (TimeInterval) -> [Float],
        bufferDeltaProvider: @escaping (Int) -> (samples: [Float], nextOffset: Int),
        bufferedDurationProvider: @escaping () -> Double,
        requestsSpeakerLabels: Bool = true,
        allowsDictationContext: Bool = false
    ) {
        self.modelManager = modelManager
        self.requestsSpeakerLabels = requestsSpeakerLabels
        self.allowsDictationContext = allowsDictationContext
        self.bufferProvider = bufferProvider
        self.recentBufferProvider = recentBufferProvider
        self.bufferDeltaProvider = bufferDeltaProvider
        self.bufferedDurationProvider = bufferedDurationProvider
    }

    @MainActor
    func start(
        streamPrompt: String,
        dictionaryTermHints: [PluginDictionaryTermHint] = [],
        engineOverrideId: String?,
        selectedProviderId: String?,
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        cloudModelOverride: String?,
        normalizeNumbers: Bool? = nil,
        allowLiveTranscription: Bool,
        previewHidden: Bool = false,
        holdsModelOverride: Bool = false,
        turnEndHandler: (@Sendable () -> Void)? = nil,
        stateCheck: @escaping @MainActor @Sendable () -> Bool
    ) {
        let pendingStopTask = stop()

        guard allowLiveTranscription else {
            logger.info("Live transcript preview skipped: disabled")
            return
        }

        let providerId = engineOverrideId ?? selectedProviderId
        guard let providerId,
              let provider = PluginManager.shared.transcriptionEngine(for: providerId) else {
            logger.info("Live transcript preview skipped: provider unavailable")
            return
        }
        let replacesLiveSessionPreview =
            (provider as? LiveTranscriptionProgressModeProviding)?.liveTranscriptionProgressMode == .completeSnapshot

        resetStreamingState()
        let sessionGeneration = sharedState.withLock { state in
            state.normalizeNumbers = normalizeNumbers
            state.configuredLanguage = languageSelection.requestedLanguage
            state.configuredLanguageCandidates = languageSelection.selectedCodes
            state.task = task
            state.replacesLiveSessionPreview = replacesLiveSessionPreview
            return state.sessionGeneration
        }
        onStreamingStateChange?(true)

        let requestsSpeakerLabels = self.requestsSpeakerLabels
        let allowsDictationContext = self.allowsDictationContext
        streamingTask = Task { [weak self] in
            await PluginSpeakerLabels.$areRequested.withValue(requestsSpeakerLabels) {
                await pendingStopTask?.value
                guard !Task.isCancelled else { return }
                guard let self else { return }

                if let handle = try? await self.modelManager.createLiveTranscriptionSession(
                    languageSelection: languageSelection,
                    task: task,
                    engineOverrideId: engineOverrideId,
                    cloudModelOverride: cloudModelOverride,
                    prompt: streamPrompt,
                    dictionaryTermHints: dictionaryTermHints,
                    turnEndHandler: turnEndHandler,
                    allowsDictationContext: allowsDictationContext,
                    onProgress: { [weak self] text in
                        guard let self else { return false }
                        // Text the preview suppresses during sustained silence is likely a
                        // hallucination, not a sign the session still transcribes.
                        if let stablePreview = self.processPreviewUpdate(
                            text,
                            audioGate: self.currentLivePreviewAudioGateSnapshot(),
                            persist: true,
                            replacesPreviousPreview: replacesLiveSessionPreview
                        ) {
                            self.recordLiveSessionText(
                                text,
                                stablePreview: stablePreview,
                                replacesPreviousPreview: replacesLiveSessionPreview,
                                sessionGeneration: sessionGeneration
                            )
                        }
                        return true
                    }
                ) {
                    logger.info("Live transcript preview using live session providerId=\(handle.providerId, privacy: .public)")
                    self.sharedState.withLock { $0.liveSessionHandle = handle }
                    await self.runLiveSessionLoop(sessionGeneration: sessionGeneration, stateCheck: stateCheck)
                    return
                }

                guard !previewHidden else {
                    logger.info("Live transcript preview fallback skipped providerId=\(providerId, privacy: .public) reason=preview-hidden")
                    await MainActor.run { [weak self] in
                        self?.clearStreamingStateUnlessCancelled()
                    }
                    return
                }

                guard self.modelManager.allowsTranscriptPreviewFallback(
                    engineOverrideId: engineOverrideId,
                    selectedProviderId: selectedProviderId,
                    cloudModelOverride: cloudModelOverride
                ) else {
                    logger.info("Live transcript preview fallback skipped providerId=\(providerId, privacy: .public) reason=policy-opt-out")
                    await MainActor.run { [weak self] in
                        self?.clearStreamingStateUnlessCancelled()
                    }
                    return
                }

                logger.info("Live transcript preview using fallback batch providerId=\(providerId, privacy: .public)")
                // A preview every few seconds would switch the engine to the override's model
                // and back each time.
                let hold = holdsModelOverride
                    ? self.modelManager.beginEngineModelHold(
                        engineOverrideId: engineOverrideId,
                        cloudModelOverride: cloudModelOverride
                    )
                    : nil
                await EngineModelHold.$current.withValue(hold) {
                    await self.runFallbackLoop(
                        streamPrompt: streamPrompt,
                        dictionaryTermHints: dictionaryTermHints,
                        engineOverrideId: engineOverrideId,
                        languageSelection: languageSelection,
                        task: task,
                        cloudModelOverride: cloudModelOverride,
                        normalizeNumbers: normalizeNumbers,
                        stateCheck: stateCheck
                    )
                }
                self.modelManager.switchBackEngineModel(of: hold)
            }
        }
    }

    @MainActor
    func finish(finalSamples: [Float]? = nil) async -> FinishOutcome {
        let finishStart = CFAbsoluteTimeGetCurrent()
        func elapsedMs() -> String { String(format: "%.0f", (CFAbsoluteTimeGetCurrent() - finishStart) * 1000) }

        let previewTask = streamingTask
        streamingTask = nil
        previewTask?.cancel()
        if let previewTask {
            await previewTask.value
            logger.info("Finish timing: preview task stopped elapsedMs=\(elapsedMs(), privacy: .public)")
        }

        guard let handle = claimLiveSessionHandleForFinish() else {
            clearStreamingState(notifyStreamingStopped: true)
            return .noLiveSession
        }

        // A session missing audio must not produce the final text, and its preview
        // stopped growing when the audio stopped arriving.
        if sharedState.withLock({ $0.liveSessionAppendFailed }) {
            logger.info("Live session lost audio during recording, transcribing the full recording")
            await modelManager.cancelLiveTranscriptionSession(handle)
            clearStreamingState(notifyStreamingStopped: true)
            return .failed
        }

        let (stablePreviewBeforeFinish, replacesLiveSessionPreview) = sharedState.withLock {
            ($0.confirmedStreamingText, $0.replacesLiveSessionPreview)
        }
        let (sessionGeneration, language, languageCandidates, task, normalizeNumbers) = sharedState.withLock {
            ($0.sessionGeneration, $0.configuredLanguage, $0.configuredLanguageCandidates, $0.task, $0.normalizeNumbers)
        }
        let delta = nextBufferDelta(finalSamples: finalSamples)

        do {
            if !delta.samples.isEmpty {
                try await appendToLiveSession(delta.samples, handle: handle, sessionGeneration: sessionGeneration)
                logger.info("Finish timing: tail appendAudio done elapsedMs=\(elapsedMs(), privacy: .public) tailSamples=\(delta.samples.count, privacy: .public)")
            }
            let result = try await modelManager.finishLiveTranscriptionSession(
                handle,
                bufferedDuration: bufferedDurationProvider(),
                language: language,
                languageCandidates: languageCandidates,
                task: task,
                normalizeNumbers: normalizeNumbers
            )
            logger.info("Finish timing: live session finalized elapsedMs=\(elapsedMs(), privacy: .public) resultTextLength=\(result.text.count, privacy: .public)")
            // A session that stays connected but stops transcribing finishes normally
            // with the text from before it stopped. The stabilized preview accumulates
            // providers whose text covers only a recent window.
            let (lastLiveSessionText, stablePreview, unansweredSpeechDuration) = sharedState.withLock {
                ($0.lastLiveSessionText, $0.confirmedStreamingText, $0.speechSentSinceLiveSessionText)
            }
            if Self.liveSessionStoppedReturningText(
                result,
                earlierTexts: [lastLiveSessionText, stablePreview],
                unansweredSpeechDuration: unansweredSpeechDuration,
                language: language,
                languageCandidates: languageCandidates,
                task: task,
                normalizeNumbers: normalizeNumbers
            ) {
                logger.warning("Live session returned no text for the last \(String(format: "%.1f", unansweredSpeechDuration), privacy: .public)s of speech, transcribing the full recording [resultTextLength=\(result.text.count, privacy: .public), elapsedMs=\(elapsedMs(), privacy: .public)]")
                clearStreamingState(notifyStreamingStopped: true)
                return .failed
            }
            // A spoken edit may have replaced a long snapshot with a few characters, or the
            // engine returned only the tail. Neither the preview nor the result is certain.
            if replacesLiveSessionPreview,
               Self.shouldPreferStablePreview(
                   final: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
                   preview: stablePreviewBeforeFinish.trimmingCharacters(in: .whitespacesAndNewlines)
               ) {
                logger.warning("Live session replaced a much longer preview at the end, transcribing the full recording [resultTextLength=\(result.text.count, privacy: .public), elapsedMs=\(elapsedMs(), privacy: .public)]")
                clearStreamingState(notifyStreamingStopped: true)
                return .failed
            }
            let finalResult = Self.resultPreferringStablePreviewIfNeeded(
                result,
                stablePreview: stablePreviewBeforeFinish
            )
            clearStreamingState(notifyStreamingStopped: true)

            let finalText = finalResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
            progressText.withLock { $0 = finalText }
            sharedState.withLock { $0.confirmedStreamingText = finalText }
            return .finished(finalResult)
        } catch {
            // The tail or the provider's final words may be missing from the preview.
            logger.warning("Finalizing live transcription failed, transcribing the full recording: \(error.localizedDescription, privacy: .public) [flushedTailSamples=\(String(describing: delta.samples.count), privacy: .public), elapsedMs=\(elapsedMs(), privacy: .public)]")
            await modelManager.cancelLiveTranscriptionSession(handle)
            clearStreamingState(notifyStreamingStopped: true)
            return .failed
        }
    }

    /// Sends a finished recording through a fresh live session and returns its final
    /// result, or nil on any failure so the caller can fall back to batch transcription.
    /// Used when the engine that streams dictation was only known after recording stopped.
    @MainActor
    func transcribeRecordingThroughLiveSession(
        _ samples: [Float],
        streamPrompt: String,
        dictionaryTermHints: [PluginDictionaryTermHint],
        engineOverrideId: String?,
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        cloudModelOverride: String?,
        normalizeNumbers: Bool?
    ) async -> TranscriptionResult? {
        guard !samples.isEmpty else { return nil }

        let handle: ModelManagerService.LiveTranscriptionSessionHandle
        do {
            guard let createdHandle = try await PluginSpeakerLabels.$areRequested.withValue(requestsSpeakerLabels, operation: {
                try await modelManager.createLiveTranscriptionSession(
                    languageSelection: languageSelection,
                    task: task,
                    engineOverrideId: engineOverrideId,
                    cloudModelOverride: cloudModelOverride,
                    prompt: streamPrompt,
                    dictionaryTermHints: dictionaryTermHints,
                    // No field context: the session opens after the stop, when another field
                    // may have focus than the one the text goes into.
                    onProgress: { _ in true }
                )
            }) else {
                return nil
            }
            handle = createdHandle
        } catch {
            logger.warning("Recording replay could not open a live session: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        do {
            // A cancelled replay (processing cancelled or its deadline passed) must not
            // keep sending audio, including when the session opened after cancellation.
            try Task.checkCancellation()
            var offset = 0
            while offset < samples.count {
                let end = min(offset + Self.recordingReplayChunkSize, samples.count)
                try await handle.session.appendAudio(samples: Array(samples[offset..<end]))
                offset = end
                try Task.checkCancellation()
            }
            let result = try await modelManager.finishLiveTranscriptionSession(
                handle,
                bufferedDuration: Double(samples.count) / Self.livePreviewSampleRate,
                language: languageSelection.requestedLanguage,
                languageCandidates: languageSelection.selectedCodes,
                task: task,
                normalizeNumbers: normalizeNumbers
            )
            logger.info("Recording replayed through live session providerId=\(handle.providerId, privacy: .public)")
            return result
        } catch {
            logger.warning("Recording replay through live session failed: \(error.localizedDescription, privacy: .public)")
            await modelManager.cancelLiveTranscriptionSession(handle)
            return nil
        }
    }

    @MainActor
    var hasActiveLiveTranscriptionSession: Bool {
        sharedState.withLock { $0.liveSessionHandle != nil }
    }

    @MainActor
    @discardableResult
    func stop() -> Task<Void, Never>? {
        let previewTask = streamingTask
        streamingTask = nil
        previewTask?.cancel()

        let claimedHandle = sharedState.withLock { state in
            let handle = state.liveSessionHandle
            state.liveSessionHandle = nil
            return handle
        }
        let previousStopTask = pendingStreamingStopTask
        let stopTask: Task<Void, Never>?

        if previewTask != nil || claimedHandle != nil {
            streamingStopGeneration &+= 1
            let generation = streamingStopGeneration
            let modelManager = self.modelManager
            stopTask = Task { @MainActor [weak self] in
                await previousStopTask?.value
                await previewTask?.value

                let handle = claimedHandle ?? self?.claimLiveSessionHandleForFinish()
                if let handle {
                    await modelManager.cancelLiveTranscriptionSession(handle)
                }

                guard let self, self.streamingStopGeneration == generation else { return }
                self.pendingStreamingStopTask = nil
            }
            pendingStreamingStopTask = stopTask
        } else {
            stopTask = previousStopTask
        }

        clearStreamingState(notifyStreamingStopped: true)
        return stopTask
    }

    private func claimLiveSessionHandleForFinish() -> ModelManagerService.LiveTranscriptionSessionHandle? {
        sharedState.withLock { state in
            let handle = state.liveSessionHandle
            state.liveSessionHandle = nil
            return handle
        }
    }

    private func runLiveSessionLoop(
        sessionGeneration: UInt64,
        stateCheck: @escaping @MainActor @Sendable () -> Bool
    ) async {
        while !Task.isCancelled {
            guard await stateCheck() else { break }
            let delta = nextBufferDelta()

            if !delta.samples.isEmpty,
               let handle = sharedState.withLock({ $0.liveSessionHandle }) {
                do {
                    try await appendToLiveSession(delta.samples, handle: handle, sessionGeneration: sessionGeneration)
                } catch {
                    logger.warning("Live transcription append failed: \(error.localizedDescription)")
                    sharedState.withLock { state in
                        guard state.sessionGeneration == sessionGeneration else { return }
                        state.liveSessionAppendFailed = true
                    }
                    break
                }
            }

            try? await Task.sleep(for: Self.liveSessionPollInterval)
        }
    }

    private func runFallbackLoop(
        streamPrompt: String,
        dictionaryTermHints: [PluginDictionaryTermHint],
        engineOverrideId: String?,
        languageSelection: LanguageSelection,
        task: TranscriptionTask,
        cloudModelOverride: String?,
        normalizeNumbers: Bool?,
        stateCheck: @escaping @MainActor @Sendable () -> Bool
    ) async {
        try? await Task.sleep(for: Self.fallbackPollInterval)

        while !Task.isCancelled {
            guard await stateCheck() else { break }
            let buffer = recentBufferProvider(Self.fallbackPreviewWindowDuration)
            let bufferDuration = Double(buffer.count) / 16000.0
            let audioActivity = Self.livePreviewAudioActivity(in: buffer)

            if bufferDuration > 0.5, Self.shouldRunFallbackPreview(for: audioActivity) {
                do {
                    let result = try await modelManager.transcribe(
                        audioSamples: buffer,
                        languageSelection: languageSelection,
                        task: task,
                        engineOverrideId: engineOverrideId,
                        cloudModelOverride: cloudModelOverride,
                        prompt: streamPrompt,
                        dictionaryTermHints: dictionaryTermHints,
                        normalizeNumbers: normalizeNumbers,
                        onProgress: { [weak self] text in
                            guard let self, !Task.isCancelled else { return false }
                            _ = self.processPreviewUpdate(text, audioGate: nil, persist: false)
                            return true
                        }
                    )
                    guard !Task.isCancelled else { return }
                    _ = processPreviewUpdate(result.text, audioGate: nil, persist: true)
                } catch {
                    guard !Task.isCancelled else { return }
                    logger.warning("Streaming preview error: \(error.localizedDescription)")
                }
            }

            try? await Task.sleep(for: Self.fallbackPollInterval)
        }
    }

    private func nextBufferDelta(finalSamples: [Float]? = nil) -> (samples: [Float], nextOffset: Int) {
        let sampleCursor = sharedState.withLock { $0.sampleCursor }
        if let finalSamples {
            let clampedOffset = max(0, min(sampleCursor, finalSamples.count))
            let samples = Array(finalSamples.dropFirst(clampedOffset))
            sharedState.withLock { $0.sampleCursor = finalSamples.count }
            return (samples, finalSamples.count)
        }

        let delta = bufferDeltaProvider(sampleCursor)
        sharedState.withLock { $0.sampleCursor = delta.nextOffset }
        return delta
    }

    private func resetStreamingState() {
        sharedState.withLock { state in
            state.confirmedStreamingText = ""
            state.liveSessionHandle = nil
            state.normalizeNumbers = nil
            state.configuredLanguage = nil
            state.configuredLanguageCandidates = []
            state.task = .transcribe
            state.replacesLiveSessionPreview = false
            state.sampleCursor = 0
            state.liveSessionAppendFailed = false
            state.lastLiveSessionText = ""
            state.longestLiveSessionText = ""
            state.heldLiveSessionTextHashes = []
            state.liveSessionTextsBeforeEdits = []
            state.speechSentSinceLiveSessionText = 0
            state.sessionGeneration &+= 1
        }
        progressText.withLock { $0 = "" }
    }

    /// Clears state when a session ends on its own. A cancelled session skips this: the
    /// stop, finish or restart that cancelled it already cleared the state, which a
    /// replacement session may own by now.
    @MainActor
    private func clearStreamingStateUnlessCancelled() {
        guard !Task.isCancelled else { return }
        clearStreamingState(notifyStreamingStopped: true)
    }

    @MainActor
    private func clearStreamingState(notifyStreamingStopped: Bool) {
        resetStreamingState()
        if notifyStreamingStopped {
            onStreamingStateChange?(false)
        }
    }

    private func recordLivePreviewAudio(_ samples: [Float]) -> LivePreviewAudioActivity {
        let activity = Self.livePreviewAudioActivity(in: samples)
        sharedState.withLock { state in
            _ = state.livePreviewAudioGate.update(with: activity)
        }
        return activity
    }

    /// Counts the speech once the append completed: text that arrived while the audio
    /// was still being sent cannot cover all of it.
    private func appendToLiveSession(
        _ samples: [Float],
        handle: ModelManagerService.LiveTranscriptionSessionHandle,
        sessionGeneration: UInt64
    ) async throws {
        let activity = recordLivePreviewAudio(samples)
        try await handle.session.appendAudio(samples: samples)
        sharedState.withLock { state in
            guard state.sessionGeneration == sessionGeneration else { return }
            state.speechSentSinceLiveSessionText += activity.speechDuration
        }
    }

    /// The session still transcribes while its preview gains letters or digits. A
    /// correction of capitalization, punctuation or earlier words gains none. After a
    /// spoken edit shortened a complete snapshot, the text grows from the shorter one.
    private func recordLiveSessionText(
        _ text: String,
        stablePreview: String,
        replacesPreviousPreview: Bool,
        sessionGeneration: UInt64
    ) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = Self.compactNormalizedTranscript(stablePreview)
        sharedState.withLock { state in
            guard state.sessionGeneration == sessionGeneration else { return }
            state.lastLiveSessionText = text
            let wasHeldBefore = !state.heldLiveSessionTextHashes.insert(preview.hashValue).inserted
            if replacesPreviousPreview,
               state.longestLiveSessionText.count - preview.count >= Self.liveSessionEditMinimumLength {
                state.liveSessionTextsBeforeEdits.append(state.longestLiveSessionText)
                if state.liveSessionTextsBeforeEdits.count > Self.liveSessionRememberedEditCount {
                    state.liveSessionTextsBeforeEdits.removeFirst()
                }
                state.longestLiveSessionText = preview
                return
            }
            guard preview.count > state.longestLiveSessionText.count else { return }
            state.longestLiveSessionText = preview
            guard !wasHeldBefore, !state.liveSessionTextsBeforeEdits.contains(where: {
                $0.utf8.count >= preview.utf8.count && $0.contains(preview)
            }) else { return }
            state.speechSentSinceLiveSessionText = 0
        }
    }

    private func currentLivePreviewAudioGateSnapshot() -> LivePreviewAudioGateSnapshot {
        sharedState.withLock { $0.livePreviewAudioGate.snapshot }
    }

    @discardableResult
    private func processPreviewUpdate(
        _ text: String,
        audioGate: LivePreviewAudioGateSnapshot?,
        persist: Bool,
        replacesPreviousPreview: Bool = false
    ) -> String? {
        let preview = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let confirmed = progressText.withLock { $0 }
        // An empty complete snapshot clears the preview, for example after a spoken
        // "Delete everything". An empty recent window says nothing about earlier text.
        guard !preview.isEmpty || (replacesPreviousPreview && !confirmed.isEmpty) else { return nil }

        let stable = replacesPreviousPreview
            ? preview
            : Self.stabilizeText(confirmed: confirmed, new: preview)
        if Self.shouldSuppressLivePreviewUpdate(confirmed: confirmed, stable: stable, audioGate: audioGate) {
            logger.debug("Live transcript preview update suppressed during sustained silence")
            return nil
        }

        if persist {
            progressText.withLock { $0 = stable }
            sharedState.withLock { $0.confirmedStreamingText = stable }
        }

        Task { @MainActor [weak self] in
            self?.onPartialTextUpdate?(stable)
        }
        return stable
    }

    private nonisolated static func shouldRunFallbackPreview(for activity: LivePreviewAudioActivity) -> Bool {
        activity.containsSpeech && activity.trailingQuietDuration < livePreviewSustainedSilenceDuration
    }

    private nonisolated static func shouldSuppressLivePreviewUpdate(
        confirmed: String,
        stable: String,
        audioGate: LivePreviewAudioGateSnapshot?
    ) -> Bool {
        guard let audioGate, audioGate.suppressesAdditivePreview else { return false }

        let confirmed = confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
        let stable = stable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stable.isEmpty else { return false }

        let confirmedWordCount = transcriptWords(in: confirmed).count
        let stableWordCount = transcriptWords(in: stable).count
        guard stableWordCount > confirmedWordCount else { return false }

        return confirmed.isEmpty || stable.hasPrefix(confirmed)
    }

    private nonisolated static func livePreviewAudioActivity(in samples: [Float]) -> LivePreviewAudioActivity {
        guard !samples.isEmpty else {
            return LivePreviewAudioActivity(duration: 0, containsSpeech: false, speechDuration: 0, trailingQuietDuration: 0)
        }

        let frameSize = DictationSpeechActivity.frameSampleCount
        let duration = Double(samples.count) / livePreviewSampleRate
        var containsSpeech = false
        var speechDuration: TimeInterval = 0
        var trailingQuietDuration: TimeInterval = 0

        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + frameSize)
            let frame = samples[offset..<end]
            let frameDuration = Double(end - offset) / livePreviewSampleRate

            if DictationSpeechActivity.frameContainsSpeech(frame) {
                containsSpeech = true
                speechDuration += frameDuration
                trailingQuietDuration = 0
            } else {
                trailingQuietDuration += frameDuration
            }

            offset = end
        }

        return LivePreviewAudioActivity(
            duration: duration,
            containsSpeech: containsSpeech,
            speechDuration: speechDuration,
            trailingQuietDuration: trailingQuietDuration
        )
    }

    /// Keeps confirmed text stable and only appends new content.
    nonisolated static func stabilizeText(confirmed: String, new: String) -> String {
        let confirmed = confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !confirmed.isEmpty else { return new }
        guard !new.isEmpty else { return confirmed }

        if new == confirmed { return confirmed }
        if new.hasPrefix(confirmed) { return new }
        if confirmed.hasPrefix(new) || confirmed.contains(new) { return confirmed }

        if looksLikeProviderCorrection(confirmed: confirmed, new: new) {
            return new
        }

        if let overlapLength = suffixPrefixOverlapLength(confirmed: confirmed, new: new) {
            let newTail = String(new.unicodeScalars.dropFirst(overlapLength))
            return appendPreviewText(confirmed, newTail)
        }

        if let fuzzyOverlapTail = fuzzyWordOverlapTail(confirmed: confirmed, new: new) {
            return appendPreviewText(confirmed, fuzzyOverlapTail)
        }

        if let repeatedPrefixTail = repeatedEarlierPrefixTail(confirmed: confirmed, new: new) {
            return appendPreviewText(confirmed, repeatedPrefixTail)
        }

        return appendPreviewText(confirmed, new)
    }

    nonisolated static func resultPreferringStablePreviewIfNeeded(
        _ result: TranscriptionResult,
        stablePreview: String
    ) -> TranscriptionResult {
        let preview = stablePreview.trimmingCharacters(in: .whitespacesAndNewlines)
        let final = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard shouldPreferStablePreview(final: final, preview: preview) else {
            return result
        }

        logger.info("Using stable live preview because final live transcript looked like a short unrelated tail")
        return TranscriptionResult(
            text: preview,
            detectedLanguage: nil,
            duration: result.duration,
            processingTime: result.processingTime,
            engineUsed: result.engineUsed,
            segments: result.segments
        )
    }

    /// The session got speech after its text last changed, and its final result adds
    /// no letters or digits to any of the earlier texts. Counting characters instead of
    /// words keeps scripts without spaces between words, such as Chinese or Thai,
    /// comparable.
    private nonisolated static func liveSessionStoppedReturningText(
        _ result: TranscriptionResult,
        earlierTexts: [String],
        unansweredSpeechDuration: TimeInterval,
        language: String?,
        languageCandidates: [String],
        task: TranscriptionTask,
        normalizeNumbers: Bool?
    ) -> Bool {
        guard unansweredSpeechDuration >= liveSessionStallSpeechDuration else { return false }
        // The final result is normalized, for example numbers written as digits, so the
        // earlier texts are normalized the same way before they are compared.
        let languages = TranscriptionNormalizationService.normalizationLanguages(
            task: task,
            detectedLanguage: result.detectedLanguage,
            configuredLanguage: language,
            configuredLanguageCandidates: languageCandidates
        )
        let earlierLength = earlierTexts.map { text in
            compactNormalizedTranscript(
                TranscriptionNormalizationService.normalizeText(
                    text,
                    languages: languages,
                    normalizeNumbers: normalizeNumbers
                )
            ).count
        }.max() ?? 0
        return compactNormalizedTranscript(result.text).count <= earlierLength
    }

    private nonisolated static func shouldPreferStablePreview(final: String, preview: String) -> Bool {
        guard !final.isEmpty, !preview.isEmpty, final != preview else { return false }
        guard !preview.contains(final), !final.contains(preview) else { return false }

        let finalLength = transcriptContentLength(final)
        let previewLength = transcriptContentLength(preview)
        let previewWordCount = transcriptWords(in: preview).count

        guard previewLength >= 12 || previewWordCount >= 2 else { return false }

        let finalLooksTiny = finalLength <= 8
        let previewIsMuchLonger = previewLength >= max(12, finalLength * 4)
        return finalLooksTiny && previewIsMuchLonger
    }

    nonisolated static func isSubstantiveStablePreview(_ preview: String) -> Bool {
        transcriptContentLength(preview) >= 12 || transcriptWords(in: preview).count >= 2
    }

    private nonisolated static func looksLikeProviderCorrection(confirmed: String, new: String) -> Bool {
        let compactConfirmed = compactNormalizedTranscript(confirmed)
        let compactNew = compactNormalizedTranscript(new)
        if compactConfirmed == compactNew {
            return true
        }
        if compactConfirmed.count >= 8, compactNew.hasPrefix(compactConfirmed) {
            return true
        }

        let confirmedScalars = Array(confirmed.unicodeScalars)
        let newScalars = Array(new.unicodeScalars)
        let shortestCount = min(confirmedScalars.count, newScalars.count)
        guard shortestCount > 0 else { return false }

        var commonPrefixCount = 0
        for index in 0..<shortestCount {
            guard confirmedScalars[index] == newScalars[index] else { break }
            commonPrefixCount += 1
        }

        let minimumCommonPrefix = max(8, shortestCount / 2)
        let lengthRatio = Double(max(confirmedScalars.count, newScalars.count)) / Double(shortestCount)
        if commonPrefixCount >= minimumCommonPrefix && lengthRatio <= 1.6 {
            return true
        }

        return looksLikeProviderCorrectionByWords(confirmed: confirmed, new: new)
    }

    private nonisolated static func looksLikeProviderCorrectionByWords(confirmed: String, new: String) -> Bool {
        let confirmedWords = transcriptWords(in: confirmed)
        let newWords = transcriptWords(in: new)
        guard confirmedWords.count >= 4, newWords.count >= 4 else { return false }

        let matchedCount = approximateWordMatchCount(newWords, in: confirmedWords)
        let newCoverage = Double(matchedCount) / Double(newWords.count)
        let confirmedCoverage = Double(matchedCount) / Double(confirmedWords.count)
        let wordCountRatio = Double(max(confirmedWords.count, newWords.count)) / Double(min(confirmedWords.count, newWords.count))

        return newCoverage >= 0.72 && confirmedCoverage >= 0.60 && wordCountRatio <= 1.5
    }

    private nonisolated static func approximateWordMatchCount(
        _ lhs: [(normalized: String, endIndex: String.Index)],
        in rhs: [(normalized: String, endIndex: String.Index)]
    ) -> Int {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }

        var previous = Array(repeating: 0, count: rhs.count + 1)
        for lhsWord in lhs {
            var current = Array(repeating: 0, count: rhs.count + 1)
            for rhsIndex in rhs.indices {
                let currentIndex = rhsIndex + 1
                if transcriptWordsMatch(lhsWord.normalized, rhs[rhsIndex].normalized) {
                    current[currentIndex] = previous[currentIndex - 1] + 1
                } else {
                    current[currentIndex] = max(previous[currentIndex], current[currentIndex - 1])
                }
            }
            previous = current
        }

        return previous[rhs.count]
    }

    private nonisolated static func suffixPrefixOverlapLength(confirmed: String, new: String) -> Int? {
        let confirmedScalars = Array(confirmed.unicodeScalars)
        let newScalars = Array(new.unicodeScalars)
        let maxOverlap = min(confirmedScalars.count, newScalars.count)
        guard maxOverlap > 0 else { return nil }

        let minimumOverlap = min(maxOverlap, max(8, min(20, maxOverlap / 4)))
        guard minimumOverlap <= maxOverlap else { return nil }

        for overlapLength in stride(from: maxOverlap, through: minimumOverlap, by: -1) {
            let suffix = Array(confirmedScalars.suffix(overlapLength))
            let prefix = Array(newScalars.prefix(overlapLength))
            if suffix == prefix {
                return overlapLength
            }
        }

        return nil
    }

    private nonisolated static func fuzzyWordOverlapTail(confirmed: String, new: String) -> String? {
        let confirmedWords = transcriptWords(in: confirmed)
        let newWords = transcriptWords(in: new)
        let maxPrefixCount = min(confirmedWords.count, newWords.count, 8)
        guard maxPrefixCount >= 2 else { return nil }

        for prefixCount in stride(from: maxPrefixCount, through: 2, by: -1) {
            let newPrefix = Array(newWords.prefix(prefixCount))
            let maxConfirmedWindowCount = min(confirmedWords.count, prefixCount + 2)

            for confirmedWindowCount in stride(from: maxConfirmedWindowCount, through: prefixCount, by: -1) {
                let confirmedSuffix = Array(confirmedWords.suffix(confirmedWindowCount))
                guard newPrefixWords(newPrefix, matchAsSubsequenceOf: confirmedSuffix) else {
                    continue
                }

                let tailStart = newPrefix.last?.endIndex ?? new.startIndex
                let tail = String(new[tailStart...])
                return tail.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return nil
    }

    private nonisolated static func repeatedEarlierPrefixTail(confirmed: String, new: String) -> String? {
        let confirmedWords = transcriptWords(in: confirmed)
        let newWords = transcriptWords(in: new)
        guard confirmedWords.count >= 6, newWords.count >= 6 else { return nil }

        let firstSentenceCount = firstSentenceWordCount(in: new, words: newWords)
        let maxPrefixCount = min(firstSentenceCount ?? (newWords.count - 1), 14)
        guard maxPrefixCount >= 6 else { return nil }

        for prefixCount in stride(from: maxPrefixCount, through: 6, by: -1) {
            let newPrefix = Array(newWords.prefix(prefixCount))
            let maxConfirmedWindowCount = min(confirmedWords.count, prefixCount + 4)

            for confirmedWindowCount in stride(from: maxConfirmedWindowCount, through: prefixCount, by: -1) {
                guard confirmedWords.count >= confirmedWindowCount else { continue }

                for startIndex in 0...(confirmedWords.count - confirmedWindowCount) {
                    let endIndex = startIndex + confirmedWindowCount
                    let confirmedWindow = Array(confirmedWords[startIndex..<endIndex])
                    guard newPrefixWords(newPrefix, matchAsSubsequenceOf: confirmedWindow) else {
                        continue
                    }

                    let tailStart = newPrefix.last?.endIndex ?? new.startIndex
                    return String(new[tailStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        return nil
    }

    private nonisolated static func firstSentenceWordCount(
        in text: String,
        words: [(normalized: String, endIndex: String.Index)]
    ) -> Int? {
        guard let sentenceEnd = text.firstIndex(where: { ".!?".contains($0) }) else {
            return nil
        }

        let count = words.prefix { $0.endIndex <= sentenceEnd }.count
        return count > 0 ? count : nil
    }

    private nonisolated static func newPrefixWords(
        _ newPrefix: [(normalized: String, endIndex: String.Index)],
        matchAsSubsequenceOf confirmedSuffix: [(normalized: String, endIndex: String.Index)]
    ) -> Bool {
        var searchIndex = confirmedSuffix.startIndex
        var matchedCount = 0
        var skippedNewWords = 0
        var lastMatchedNewWordIndex: Int?
        let allowedSkippedNewWords = min(2, max(0, newPrefix.count / 3))

        for (newWordIndex, word) in newPrefix.enumerated() {
            guard searchIndex < confirmedSuffix.endIndex,
                  let matchIndex = confirmedSuffix[searchIndex...].firstIndex(where: {
                      transcriptWordsMatch($0.normalized, word.normalized)
                  }) else {
                skippedNewWords += 1
                guard skippedNewWords <= allowedSkippedNewWords else { return false }
                continue
            }
            matchedCount += 1
            lastMatchedNewWordIndex = newWordIndex
            searchIndex = confirmedSuffix.index(after: matchIndex)
        }

        return matchedCount >= max(2, newPrefix.count - allowedSkippedNewWords)
            && lastMatchedNewWordIndex == newPrefix.count - 1
    }

    private nonisolated static func transcriptWordsMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }

        let lhsCount = lhs.count
        let rhsCount = rhs.count
        let shorterCount = min(lhsCount, rhsCount)
        let longerCount = max(lhsCount, rhsCount)
        guard shorterCount >= 4, longerCount - shorterCount <= 2 else { return false }

        return lhs.hasPrefix(rhs) || rhs.hasPrefix(lhs)
    }

    private nonisolated static func transcriptContentLength(_ text: String) -> Int {
        text.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar)
        }.count
    }

    private nonisolated static func compactNormalizedTranscript(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private nonisolated static func transcriptWords(in text: String) -> [(normalized: String, endIndex: String.Index)] {
        var words: [(normalized: String, endIndex: String.Index)] = []
        var wordStart: String.Index?

        var index = text.startIndex
        while index < text.endIndex {
            let scalar = text[index].unicodeScalars.first
            let isWordCharacter = scalar.map {
                CharacterSet.alphanumerics.contains($0) || $0 == "'"
            } ?? false

            if isWordCharacter {
                if wordStart == nil { wordStart = index }
            } else if let start = wordStart {
                appendTranscriptWord(from: start, to: index, in: text, to: &words)
                wordStart = nil
            }

            index = text.index(after: index)
        }

        if let start = wordStart {
            appendTranscriptWord(from: start, to: text.endIndex, in: text, to: &words)
        }

        return words
    }

    private nonisolated static func appendTranscriptWord(
        from start: String.Index,
        to end: String.Index,
        in text: String,
        to words: inout [(normalized: String, endIndex: String.Index)]
    ) {
        let normalized = String(text[start..<end])
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        guard !normalized.isEmpty else { return }
        words.append((normalized, end))
    }

    private nonisolated static func appendPreviewText(_ confirmed: String, _ newTail: String) -> String {
        var tail = newTail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tail.isEmpty else { return confirmed }

        if let firstScalar = tail.unicodeScalars.first,
           let lastScalar = confirmed.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.last,
           CharacterSet.punctuationCharacters.contains(firstScalar),
           firstScalar == lastScalar {
            tail.removeFirst()
            tail = tail.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tail.isEmpty else { return confirmed }
        }

        if let firstScalar = tail.unicodeScalars.first,
           CharacterSet.punctuationCharacters.contains(firstScalar) {
            return confirmed + tail
        }

        return confirmed + " " + tail
    }
}
