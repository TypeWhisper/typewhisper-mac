import Foundation
import os
import TypeWhisperPluginSDK
import XCTest
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import OpenAIPlugin

/// Finished recordings with a live model, for example a dictation without live preview.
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

    // MARK: - Helpers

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
