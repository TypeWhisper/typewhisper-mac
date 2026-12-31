import Foundation
import os
import TypeWhisperPluginSDK
import XCTest
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import OpenAIPlugin

/// Live dictation and finished recordings with a live model.
final class OpenAIRealtimeRecordingTests: XCTestCase {
    func testLongRecordingIsSentInPiecesThatEndInPauses() async throws {
        let recorder = PieceRecorder()
        let plugin = try makePlugin(recorder: recorder)
        let progress = OSAllocatedUnfairLock(initialState: [String]())

        let result = try await transcribe(speech(seconds: 50, pausesAt: [14, 33]), with: plugin) { text in
            progress.withLock { $0.append(text) }
            return true
        }

        let pieces = await recorder.pieces.sorted { $0.start < $1.start }
        XCTAssertEqual(pieces.map(\.start), [0, 14, 33])
        XCTAssertEqual(pieces.map(\.seconds).reduce(0, +), 50, accuracy: 0.001)
        XCTAssertTrue(pieces.allSatisfy { $0.seconds <= 20 && $0.isRecordingPiece })
        XCTAssertEqual(result.text, "from 0 from 14 from 33")
        XCTAssertEqual(result.detectedLanguage, "en")
        XCTAssertEqual(progress.withLock { $0.last }, "from 0 from 14 from 33")
    }

    func testRecordingOfTenSecondsUsesOneSessionWithoutWaiting() async throws {
        let recorder = PieceRecorder()
        let plugin = try makePlugin(recorder: recorder)

        _ = try await transcribe(speech(seconds: 10), with: plugin) { _ in true }

        let pieces = await recorder.pieces
        XCTAssertEqual(pieces.map(\.isRecordingPiece), [false])
    }

    func testRecordingWithoutSpeechEndsWithAnError() async throws {
        let plugin = try makePlugin(recorder: PieceRecorder(hearsSpeech: false))

        do {
            _ = try await transcribe(speech(seconds: 30), with: plugin) { _ in true }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                PluginTranscriptionError.apiError("Realtime API returned no transcript").localizedDescription
            )
        }
    }

    func testCollectorReportsATurnWithoutSpeechAndTheTimeSinceTheLastText() async throws {
        let collector = OpenAIRealtimeTranscriptCollector()
        let start = ContinuousClock.now
        let quietAtFirst = await collector.quietTime(since: start - .seconds(5))
        XCTAssertGreaterThanOrEqual(quietAtFirst, .seconds(5))

        try await collector.applyEvent(Data(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":""}"#.utf8
        ))
        let heardNothing = await collector.heardNothing
        let quietAfterText = await collector.quietTime(since: start - .seconds(5))
        XCTAssertTrue(heardNothing)
        XCTAssertLessThan(quietAfterText, .seconds(5))

        try await collector.applyEvent(Data(
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_2","transcript":"Hello"}"#.utf8
        ))
        let heardNothingAfterText = await collector.heardNothing
        XCTAssertFalse(heardNothingAfterText)
    }

    // MARK: - Live dictation

    func testLiveDictationWithoutSpeechEndsWithTheEmptyAnswerToTheCommit() async throws {
        for item in ["item", nil] {
            let result = try await dictate(onCommit: [
                Event("committed", item: item),
                Event("completed", item: item, ["transcript": " "]),
            ])
            XCTAssertEqual(result, "")
        }
        // The server noticed a noise before the commit.
        let result = try await dictate(
            onAudio: [Event("speech_started", item: "item")],
            onCommit: [Event("committed", item: "item"), Event("completed", item: "item", ["transcript": ""])]
        )
        XCTAssertEqual(result, "")
    }

    func testEmptyTurnDoesNotEndALiveDictationWhileWordsAreMissing() async throws {
        let empty = ["transcript": ""]
        let words = Event("completed", item: "speech", ["transcript": "Hello"], after: .milliseconds(400))
        let sessions: [(name: String, onAudio: [Event], onCommit: [Event])] = [
            ("pause ends before the commit", [Event("completed", item: "pause", empty)], [words]),
            ("pause ends after the commit", [Event("committed", item: "pause")], [
                Event("completed", item: "pause", empty), words,
            ]),
            ("speech stopped before the commit", [Event("speech_stopped", item: "pause")], [
                Event("completed", item: "pause", empty), words,
            ]),
            ("commit has two items", [], [
                Event("committed", item: "pause"), Event("committed", item: "speech"),
                Event("completed", item: "pause", empty), words,
            ]),
            ("words have begun", [Event("delta", item: "speech", ["delta": "Hel"])], [
                Event("completed", item: "pause", empty), words,
            ]),
            ("transcript is missing", [], [Event("completed", item: "speech"), words]),
        ]
        for session in sessions {
            let result = try await dictate(onAudio: session.onAudio, onCommit: session.onCommit)
            XCTAssertEqual(result, "Hello", session.name)
        }
    }

    func testOpenItemsAndARejectedCommitDoNotHoldBackFinishedWords() async throws {
        let words = Event("completed", item: "speech", ["transcript": "Hello"])
        let sessions: [(name: String, onAudio: [Event], onCommit: [Event])] = [
            ("noise never completes", [words, Event("speech_started", item: "noise")], []),
            ("nothing left to commit", [words], [Event("error", ["message": "input_audio_buffer_commit_empty"])]),
            ("commit is not answered", [words], []),
            ("noise starts before the commit", [Event("speech_started", item: "noise")], [words]),
            ("committed without an item", [], [Event("committed"), words]),
        ]
        for session in sessions {
            let result = try await dictate(onAudio: session.onAudio, onCommit: session.onCommit)
            XCTAssertEqual(result, "Hello", session.name)
        }
    }

    func testWordsTheServerWithdrewAreNotSilence() async throws {
        let collector = OpenAIRealtimeTranscriptCollector()
        await collector.willCommit()
        for event in [
            #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item","delta":"interim words"}"#,
            #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item","transcript":""}"#,
        ] {
            try await collector.applyEvent(Data(event.utf8))
        }
        let confirmedSilence = await collector.confirmedSilence
        let text = await collector.currentText()
        XCTAssertFalse(confirmedSilence)
        XCTAssertEqual(text, "interim words")
    }

    func testErrorAfterTheCommitIsNotSilence() async throws {
        do {
            _ = try await dictate(onCommit: [
                Event("error", ["message": "Failure"]), Event("completed", item: "item", ["transcript": ""]),
            ])
            XCTFail("Expected an error")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, "Failure")
        }
    }

    func testRecordingPieceIsSilentOnlyWithAnExplicitEmptyTranscript() async throws {
        let silence = try await dictate(
            onCommit: [Event("completed", item: "item", ["transcript": ""])], recordingSeconds: 12
        )
        XCTAssertEqual(silence, "")
        do {
            _ = try await dictate(onCommit: [Event("completed", item: "item")], recordingSeconds: 12)
            XCTFail("Expected an error")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, "Realtime API returned no transcript")
        }
    }

    func testRecordingIsSilentOnlyIfEveryPieceIs() async throws {
        for silentPieces in [1, 2] {
            let openedPieces = OSAllocatedUnfairLock(initialState: 0)
            let transcribe = {
                try await OpenAIRealtimeRecording.transcribe(
                    self.speech(seconds: 30), chunkSampleCount: 16_000, onProgress: { _ in true }
                ) { isRecordingPiece, _ in
                    let collector = OpenAIRealtimeTranscriptCollector()
                    let piece = openedPieces.withLock { $0 += 1; return $0 }
                    if piece <= silentPieces {
                        await collector.willCommit()
                        try await collector.applyEvent(Data(
                            #"{"type":"conversation.item.input_audio_transcription.completed","transcript":""}"#.utf8
                        ))
                    }
                    return OpenAIRealtimeTranscriptionSession(
                        webSocketTask: nil, receiveTask: nil, collector: collector,
                        language: "en", isRecordingPiece: isRecordingPiece, onProgress: { _ in true }
                    )
                }
            }
            if silentPieces == 2 {
                let result = try await transcribe()
                XCTAssertEqual(result.text, "")
            } else {
                do {
                    _ = try await transcribe()
                    XCTFail("Expected an error")
                } catch PluginTranscriptionError.apiError(let message) {
                    XCTAssertEqual(message, "Realtime API returned no transcript")
                }
            }
            XCTAssertEqual(openedPieces.withLock { $0 }, 2)
        }
    }

    // MARK: - Helpers

    private typealias Event = PluginTestRealtimeServer.Event

    /// Speaks for a second, or transcribes a finished recording, and stops. Every answer comes well within five seconds.
    private func dictate(
        onAudio: [Event] = [],
        onCommit: [Event],
        recordingSeconds: Int? = nil
    ) async throws -> String {
        let server = try PluginTestRealtimeServer(onAudio: onAudio, onCommit: onCommit)
        let port = try await server.start()
        let url = try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)"))
        defer { server.stop() }
        if let recordingSeconds {
            return try await OpenAIRealtimeRecording.transcribe(
                speech(seconds: recordingSeconds), chunkSampleCount: 16_000, onProgress: { _ in true }
            ) { isRecordingPiece, _ in
                Self.connect(to: url, isRecordingPiece: isRecordingPiece)
            }.text
        }
        let session = Self.connect(to: url, isRecordingPiece: false)
        try await session.appendAudio(samples: Array(repeating: 0.1, count: 16_000))
        // The answers to the audio arrive before the dictation stops.
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        defer { XCTAssertLessThan(ContinuousClock.now - start, .seconds(5)) }
        return try await session.finish().text
    }

    /// `OpenAIRealtimeTranscriptionSession.connect` only reaches api.openai.com.
    private static func connect(to url: URL, isRecordingPiece: Bool) -> OpenAIRealtimeTranscriptionSession {
        let socket = URLSession.shared.webSocketTask(with: url)
        let collector = OpenAIRealtimeTranscriptCollector()
        socket.resume()
        let receiveTask = Task {
            do {
                while !Task.isCancelled {
                    guard case .string(let text) = try await socket.receive() else { continue }
                    try await collector.applyEvent(Data(text.utf8))
                }
            } catch is CancellationError {
                return
            } catch {
                await collector.recordConnectionFailure(error.localizedDescription)
            }
        }
        return OpenAIRealtimeTranscriptionSession(
            webSocketTask: socket, receiveTask: receiveTask, collector: collector,
            language: "en", isRecordingPiece: isRecordingPiece, onProgress: { _ in true }
        )
    }

    private func makePlugin(recorder: PieceRecorder) throws -> OpenAIPlugin {
        let plugin = makeOpenAIPlugin()
        plugin.activate(host: try PluginTestHostServices(
            defaults: ["selectedModel": "gpt-live-transcribe"],
            secrets: ["api-key": "test-key"]
        ))
        plugin.realtimeSessionConnector = { _, configuration, onProgress in
            PieceSession(
                recorder: recorder,
                isRecordingPiece: configuration.isRecordingPiece,
                onProgress: onProgress
            )
        }
        return plugin
    }

    private func transcribe(
        _ samples: [Float],
        with plugin: OpenAIPlugin,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        try await plugin.transcribe(
            audio: AudioData(samples: samples, wavData: Data(), duration: Double(samples.count) / 16_000),
            language: "en",
            translate: false,
            prompt: nil,
            onProgress: onProgress
        )
    }

    /// Every sample holds the second it belongs to. A pause of 0.4 seconds lies around each of `pausesAt`.
    private func speech(seconds: Int, pausesAt pauses: [Int] = []) -> [Float] {
        (0..<(seconds * 16_000)).map { index in
            let isPause = pauses.contains { abs(index - $0 * 16_000) < 3_200 }
            return isPause ? 0 : 0.5 + Float(index / 16_000) / 1_000
        }
    }
}

private actor PieceRecorder {
    struct Piece: Sendable {
        let start: Int
        let seconds: Double
        let isRecordingPiece: Bool
    }

    let hearsSpeech: Bool
    private(set) var pieces: [Piece] = []

    init(hearsSpeech: Bool = true) {
        self.hearsSpeech = hearsSpeech
    }

    func finish(_ samples: [Float], isRecordingPiece: Bool) -> String {
        let first = samples.first { $0 > 0 } ?? 0.5
        let start = Int(((first - 0.5) * 1_000).rounded())
        pieces.append(Piece(
            start: start,
            seconds: Double(samples.count) / 16_000,
            isRecordingPiece: isRecordingPiece
        ))
        return hearsSpeech ? "from \(start)" : ""
    }
}

private actor PieceSession: LiveTranscriptionSession {
    private let recorder: PieceRecorder
    private let isRecordingPiece: Bool
    private let onProgress: @Sendable (String) -> Bool
    private var samples: [Float] = []

    init(recorder: PieceRecorder, isRecordingPiece: Bool, onProgress: @Sendable @escaping (String) -> Bool) {
        self.recorder = recorder
        self.isRecordingPiece = isRecordingPiece
        self.onProgress = onProgress
    }

    func appendAudio(samples: [Float]) async throws {
        self.samples += samples
    }

    func finish() async throws -> PluginTranscriptionResult {
        let text = await recorder.finish(samples, isRecordingPiece: isRecordingPiece)
        _ = onProgress(text)
        return PluginTranscriptionResult(text: text, detectedLanguage: "en")
    }

    func cancel() async {}
}
