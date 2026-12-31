import Foundation
import Network
import os
import TypeWhisperPluginSDK
import XCTest
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import OpenAICompatiblePlugin

/// Live dictation and finished recordings over `/v1/realtime`.
final class OpenAICompatibleRealtimeRecordingTests: XCTestCase {
    func testRecordingIsCompleteWhenTheServerIsSlowerThanTheUpload() async throws {
        let server = try SlowRealtimeServer()
        let port = try await server.start()
        defer { server.stop() }
        let plugin = try makePlugin(baseURL: "http://127.0.0.1:\(port)")

        let result = try await transcribe(speech(seconds: 12), with: plugin)

        XCTAssertEqual(result.text, (1...12).map { "word\($0)" }.joined(separator: " "))
        XCTAssertEqual(result.detectedLanguage, "en")
    }

    func testLongRecordingIsSentInPiecesThatEndInPauses() async throws {
        let connector = PieceConnector()
        let plugin = try makePlugin(connector: connector)
        let samples = speech(seconds: 95, pausesAt: [14, 33, 47, 62, 80])

        let result = try await transcribe(samples, with: plugin)

        let pieces = await connector.pieces.sorted { $0.start < $1.start }
        let maximumOpenSessions = await connector.maximumOpenSessions
        XCTAssertEqual(pieces.map(\.isRecordingPiece), Array(repeating: true, count: 6))
        XCTAssertEqual(pieces.map(\.seconds).reduce(0, +), 95, accuracy: 0.001)
        XCTAssertTrue(pieces.allSatisfy { $0.seconds <= 20 })
        // Each session names the second its piece starts in, the pauses are 0.4 seconds long.
        XCTAssertEqual(result.text, "from 0 from 14 from 33 from 47 from 62 from 80")
        XCTAssertEqual(maximumOpenSessions, 3)
    }

    func testRecordingOfTenSecondsUsesOneSessionWithoutWaiting() async throws {
        let connector = PieceConnector()
        let plugin = try makePlugin(connector: connector)

        _ = try await transcribe(speech(seconds: 10), with: plugin)

        let pieces = await connector.pieces
        XCTAssertEqual(pieces.map(\.isRecordingPiece), [false])
    }

    func testAllPiecesUseTheSettingsOfTheStart() async throws {
        let connector = PieceConnector()
        let plugin = try makePlugin(connector: connector)
        await connector.setOnConnect { [unowned plugin] in
            plugin.setBaseURL("https://other.test")
            plugin.selectModel("gpt-realtime-whisper")
        }

        _ = try await transcribe(speech(seconds: 95, pausesAt: [14, 33, 47, 62, 80]), with: plugin)

        let hosts = await connector.hosts
        let models = await connector.models
        XCTAssertEqual(hosts, Array(repeating: "example.test", count: 6))
        XCTAssertEqual(models, Array(repeating: "gpt-live-transcribe", count: 6))
    }

    func testFailedPieceFailsTheRecording() async throws {
        let connector = PieceConnector(failsAt: 33)
        let plugin = try makePlugin(connector: connector)

        do {
            _ = try await transcribe(speech(seconds: 50, pausesAt: [14, 33]), with: plugin)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                PluginTranscriptionError.networkError("Connection lost").localizedDescription
            )
        }
    }

    func testPiecesJoinWithoutSpacesInChineseAndJapanese() {
        XCTAssertEqual(OpenAICompatibleRealtimeRecording.joinedText(["你好。", "", " 世界 "]), "你好。世界")
        XCTAssertEqual(OpenAICompatibleRealtimeRecording.joinedText(["Hello.", "World"]), "Hello. World")
        XCTAssertEqual(OpenAICompatibleRealtimeRecording.joinedText(["안녕", "하세요"]), "안녕 하세요")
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
        let collector = PluginOpenAIRealtimeTranscriptCollector()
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
                try await OpenAICompatibleRealtimeRecording.transcribe(
                    self.speech(seconds: 30), chunkSampleCount: 16_000, onProgress: { _ in true }
                ) { isRecordingPiece, _ in
                    let collector = PluginOpenAIRealtimeTranscriptCollector()
                    let piece = openedPieces.withLock { $0 += 1; return $0 }
                    if piece <= silentPieces {
                        await collector.willCommit()
                        try await collector.applyEvent(Data(
                            #"{"type":"conversation.item.input_audio_transcription.completed","transcript":""}"#.utf8
                        ))
                    }
                    return PluginOpenAIRealtimeTranscriptionSession(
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
        defer { server.stop() }
        let plugin = try makePlugin(baseURL: "http://127.0.0.1:\(port)")
        if let recordingSeconds {
            return try await transcribe(speech(seconds: recordingSeconds), with: plugin).text
        }
        let session = try await plugin.createLiveTranscriptionSession(
            language: "en", translate: false, prompt: nil, onProgress: { _ in true }
        )
        try await session.appendAudio(samples: Array(repeating: 0.1, count: 16_000))
        // The answers to the audio arrive before the dictation stops.
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        defer { XCTAssertLessThan(ContinuousClock.now - start, .seconds(5)) }
        return try await session.finish().text
    }

    private func makePlugin(
        baseURL: String = "https://example.test",
        connector: PieceConnector? = nil
    ) throws -> OpenAICompatiblePlugin {
        let plugin = OpenAICompatiblePlugin()
        plugin.activate(host: try PluginTestHostServices(
            defaults: ["baseURL": baseURL, "selectedModel": "gpt-live-transcribe"]
        ))
        if let connector {
            plugin.realtimeSessionConnector = connector
        }
        return plugin
    }

    private func transcribe(
        _ samples: [Float],
        with plugin: OpenAICompatiblePlugin
    ) async throws -> PluginTranscriptionResult {
        try await plugin.transcribe(
            audio: AudioData(samples: samples, wavData: Data(), duration: Double(samples.count) / 16_000),
            language: "en",
            translate: false,
            prompt: nil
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

private actor PieceConnector: OpenAICompatibleRealtimeSessionConnecting {
    struct Piece: Sendable {
        let start: Int
        let seconds: Double
        let isRecordingPiece: Bool
    }

    private let failsAt: Int?
    private var openSessions = 0
    private(set) var maximumOpenSessions = 0
    private(set) var pieces: [Piece] = []
    private(set) var hosts: [String?] = []
    private(set) var models: [String] = []
    private var onConnect: @Sendable () -> Void = {}

    init(failsAt: Int? = nil) {
        self.failsAt = failsAt
    }

    func setOnConnect(_ onConnect: @Sendable @escaping () -> Void) {
        self.onConnect = onConnect
    }

    func connect(
        request: URLRequest,
        configuration: PluginOpenAIRealtimeTranscriptionConfiguration,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> any LiveTranscriptionSession {
        openSessions += 1
        maximumOpenSessions = max(maximumOpenSessions, openSessions)
        hosts.append(request.url?.host)
        models.append(configuration.modelID)
        onConnect()
        return PieceSession(connector: self, isRecordingPiece: configuration.isRecordingPiece)
    }

    func finish(_ samples: [Float], isRecordingPiece: Bool) throws -> PluginTranscriptionResult {
        openSessions -= 1
        let first = samples.first { $0 > 0 } ?? 0.5
        let start = Int(((first - 0.5) * 1_000).rounded())
        if start == failsAt {
            throw PluginTranscriptionError.networkError("Connection lost")
        }
        pieces.append(Piece(
            start: start,
            seconds: Double(samples.count) / 16_000,
            isRecordingPiece: isRecordingPiece
        ))
        return PluginTranscriptionResult(text: "from \(start)", detectedLanguage: "en")
    }
}

private actor PieceSession: LiveTranscriptionSession {
    private let connector: PieceConnector
    private let isRecordingPiece: Bool
    private var samples: [Float] = []

    init(connector: PieceConnector, isRecordingPiece: Bool) {
        self.connector = connector
        self.isRecordingPiece = isRecordingPiece
    }

    func appendAudio(samples: [Float]) async throws {
        self.samples += samples
    }

    func finish() async throws -> PluginTranscriptionResult {
        // Later pieces finish first, so the order of the text does not depend on the order of the answers.
        try await Task.sleep(for: .milliseconds(50))
        return try await connector.finish(samples, isRecordingPiece: isRecordingPiece)
    }

    func cancel() async {}
}

/// Writes one word for every audio message, 0.1 seconds each, and like OpenAI reports the words
/// it has at the commit as the complete transcript.
private final class SlowRealtimeServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "SlowRealtimeServer")
    // Used on `queue` only.
    private var connection: NWConnection?
    private var audioCount = 0
    private var words: [String] = []

    init() throws {
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connection = connection
            connection.start(queue: self.queue)
            self.receive(on: connection)
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async { self.connection?.cancel() }
        listener.cancel()
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            if let data, let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                self.answer(event["type"] as? String ?? "")
            }
            self.receive(on: connection)
        }
    }

    private func answer(_ type: String) {
        let transcription = "conversation.item.input_audio_transcription"
        switch type {
        case "session.update":
            send(["type": "session.updated"])
        case "input_audio_buffer.append":
            audioCount += 1
            let word = "word\(audioCount)"
            queue.asyncAfter(deadline: .now() + .milliseconds(100 * audioCount)) {
                self.words.append(word)
                self.send(["type": "\(transcription).delta", "item_id": "item", "delta": "\(word) "])
            }
        case "input_audio_buffer.commit":
            send([
                "type": "\(transcription).completed",
                "item_id": "item",
                "transcript": words.joined(separator: " "),
            ])
        default:
            break
        }
    }

    private func send(_ event: [String: String]) {
        guard let data = try? JSONEncoder().encode(event) else { return }
        connection?.send(
            content: data,
            contentContext: NWConnection.ContentContext(
                identifier: "text",
                metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
            ),
            completion: .contentProcessed { _ in }
        )
    }
}
