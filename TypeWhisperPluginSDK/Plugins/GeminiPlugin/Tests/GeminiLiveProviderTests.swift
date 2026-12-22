import AVFoundation
import Foundation
import os
import XCTest
@testable import GeminiPlugin

/// Opt-in provider smoke using synthetic 16 kHz mono WAV fixtures. Credentials
/// come from the test process environment and are never printed by this test.
final class GeminiLiveProviderTests: XCTestCase {
    func testLiveProviderColdAndWarmDictations() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TYPEWHISPER_GEMINI_LIVE_TEST"] == "1",
              let apiKey = environment["TYPEWHISPER_GEMINI_LIVE_API_KEY"], !apiKey.isEmpty,
              let firstPath = environment["TYPEWHISPER_GEMINI_LIVE_FIRST_WAV"],
              let secondPath = environment["TYPEWHISPER_GEMINI_LIVE_SECOND_WAV"] else {
            throw XCTSkip("Opt-in Gemini provider test requires an API key and two synthetic WAV fixtures.")
        }
        // Fixture sentences: "Blue umbrellas keep the rain away."
        // and "Seven orange bicycles are waiting outside."
        let fixtures = try [firstPath, secondPath].map(Self.samples)
        let trailingSilenceSeconds = Double(environment["TYPEWHISPER_GEMINI_LIVE_SILENCE_SECONDS"] ?? "1") ?? 1
        let liveModelId = environment["TYPEWHISPER_GEMINI_LIVE_MODEL"] ?? "gemini-transcribe-live-1"
        guard (0...5).contains(trailingSilenceSeconds) else {
            throw XCTSkip("Synthetic trailing silence must be between zero and five seconds.")
        }
        for mode in [GeminiTranscriptionMode.verbatim, .smart] {
            let sockets = OSAllocatedUnfairLock(initialState: [GeminiRecordingWebSocket]())
            let pool = GeminiLiveSessionPool { configuration in
                let socket = try GeminiRecordingWebSocket(apiKey: configuration.apiKey)
                sockets.withLock { $0.append(socket) }
                return try await GeminiLiveTranscriptionSession.connect(
                    apiKey: configuration.apiKey, modelId: configuration.modelId, mode: configuration.mode,
                    languageCodes: configuration.languageCodes, customVocabulary: configuration.customVocabulary,
                    socket: socket
                )
            }
            let configuration = GeminiLiveConfiguration(
                apiKey: apiKey, modelId: liveModelId, mode: mode,
                languageCodes: ["en-US"], customVocabulary: ["TypeWhisper"]
            )
            do {
                for index in fixtures.indices {
                    let connectStart = ContinuousClock.now
                    let session = try await pool.checkout(configuration: configuration, onProgress: { _ in true })
                    let connectDuration = connectStart.duration(to: .now)
                    let socket = sockets.withLock { $0[index] }
                    // Send at microphone cadence, including trailing silence to
                    // exercise provider completion before hotkey release.
                    let samples = fixtures[index] + [Float](repeating: 0, count: Int(16_000 * trailingSilenceSeconds))
                    for offset in stride(from: 0, to: samples.count, by: 1_600) {
                        try await session.appendAudio(samples: Array(samples[offset..<min(offset + 1_600, samples.count)]))
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    let eventsBeforeRelease = socket.events
                    let finishStart = ContinuousClock.now
                    let result = try await session.finish()
                    let finishDuration = finishStart.duration(to: .now)
                    print("[Gemini live] model=\(liveModelId) mode=\(mode.rawValue) dictation=\(index + 1) connect=\(connectDuration) finish=\(finishDuration) beforeRelease=\(eventsBeforeRelease) events=\(socket.events) text=\(result.text)")
                    XCTAssertLessThan(finishDuration, .milliseconds(3_300))
                    if eventsBeforeRelease.contains("generationComplete") || eventsBeforeRelease.contains("turnComplete") {
                        // Transcribe Live 1 completes within a second of the last word, before the
                        // release, so the session waits the 0.8 s speech resume grace instead of
                        // the 3 s timeout.
                        XCTAssertLessThan(finishDuration, .milliseconds(1_000), "Digital silence after completion must not trigger the timeout")
                    }
                    XCTAssertTrue(result.text.lowercased().contains(index == 0 ? "umbrella" : "bicycle"))
                    XCTAssertFalse(result.text.lowercased().contains(index == 0 ? "bicycle" : "umbrella"))
                    if index == 0 {
                        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                        while !sockets.withLock({ $0.count > 1 && $0[1].setupComplete }), ContinuousClock.now < deadline {
                            try await Task.sleep(for: .milliseconds(25))
                        }
                        XCTAssertTrue(sockets.withLock { $0.count == 2 && $0[1].setupComplete })
                    } else {
                        XCTAssertLessThan(connectDuration, .milliseconds(100), "The second dictation must use the ready connection")
                    }
                }
                await pool.shutdown()
            } catch {
                await pool.shutdown()
                throw error
            }
        }
    }

    /// Gemini closes a session 60 s after setup without client input, and pings
    /// do not count. A dictation within the 45-second standby uses the ready
    /// connection. After a longer pause it must not land on a connection Gemini
    /// closed: the ready connection closes itself first, and the next dictation
    /// connects anew. Both finish live.
    func testDictationAfterAPauseStaysLive() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TYPEWHISPER_GEMINI_LIVE_TEST"] == "1",
              let apiKey = environment["TYPEWHISPER_GEMINI_LIVE_API_KEY"], !apiKey.isEmpty,
              let firstPath = environment["TYPEWHISPER_GEMINI_LIVE_FIRST_WAV"],
              let secondPath = environment["TYPEWHISPER_GEMINI_LIVE_SECOND_WAV"],
              let pauseSeconds = environment["TYPEWHISPER_GEMINI_LIVE_PAUSE_SECONDS"].flatMap(Double.init) else {
            throw XCTSkip("Opt-in Gemini pause test requires an API key, two WAV fixtures and a pause in seconds.")
        }
        // The pool tests cover the limit itself with a controlled clock.
        guard !(43.0..<47.0).contains(pauseSeconds) else {
            throw XCTSkip("Choose a pause at least 2 seconds away from the 45-second standby limit.")
        }
        let fixtures = try [firstPath, secondPath].map(Self.samples)
        let liveModelId = environment["TYPEWHISPER_GEMINI_LIVE_MODEL"] ?? "gemini-transcribe-live-1"
        let sockets = OSAllocatedUnfairLock(initialState: [GeminiRecordingWebSocket]())
        let pool = GeminiLiveSessionPool { configuration in
            let socket = try GeminiRecordingWebSocket(apiKey: configuration.apiKey)
            sockets.withLock { $0.append(socket) }
            return try await GeminiLiveTranscriptionSession.connect(
                apiKey: configuration.apiKey, modelId: configuration.modelId, mode: configuration.mode,
                languageCodes: configuration.languageCodes, customVocabulary: configuration.customVocabulary,
                socket: socket
            )
        }
        let configuration = GeminiLiveConfiguration(
            apiKey: apiKey, modelId: liveModelId, mode: .verbatim,
            languageCodes: ["en-US"], customVocabulary: ["TypeWhisper"]
        )
        let standbyExpires = pauseSeconds >= 45
        do {
            for index in fixtures.indices {
                if index == 1 {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
                    while !sockets.withLock({ $0.count > 1 && $0[1].setupComplete }), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    guard sockets.withLock({ $0.count == 2 && $0[1].setupComplete }) else {
                        XCTFail("The next connection was not ready within 10 seconds")
                        break
                    }
                    // The pause counts from the ready connection, whose lifetime starts now.
                    try await Task.sleep(for: .seconds(pauseSeconds))
                    let standby = sockets.withLock { $0[1] }
                    XCTAssertNil(standby.closedByServer, "Gemini must not close the standby first")
                    if standbyExpires {
                        XCTAssertNotNil(standby.closedByClientAfter, "The standby closes itself")
                    } else {
                        XCTAssertNil(standby.closedByClientAfter, "The standby is still ready")
                    }
                }
                let connectStart = ContinuousClock.now
                let session = try await pool.checkout(configuration: configuration, onProgress: { _ in true })
                let connectDuration = connectStart.duration(to: .now)
                // Counted before finish(), which already opens the connection after this one.
                let socketsAfterCheckout = sockets.withLock { $0.count }
                let samples = fixtures[index] + [Float](repeating: 0, count: 16_000)
                for offset in stride(from: 0, to: samples.count, by: 1_600) {
                    try await session.appendAudio(samples: Array(samples[offset..<min(offset + 1_600, samples.count)]))
                    try await Task.sleep(for: .milliseconds(100))
                }
                let finishStart = ContinuousClock.now
                let result = try await session.finish()
                let finishDuration = finishStart.duration(to: .now)
                let standbyState = sockets.withLock { $0.count > 1 ? $0[1].closeDescription : "none" }
                print("[Gemini live pause] model=\(liveModelId) pause=\(pauseSeconds)s dictation=\(index + 1) connect=\(connectDuration) finish=\(finishDuration) sockets=\(sockets.withLock { $0.count }) standby=\(standbyState) text=\(result.text)")
                XCTAssertLessThan(finishDuration, .milliseconds(3_300))
                XCTAssertTrue(result.text.lowercased().contains(index == 0 ? "umbrella" : "bicycle"))
                if index == 1 {
                    XCTAssertEqual(socketsAfterCheckout == 2, !standbyExpires, "Ready connection used only within its lifetime")
                }
            }
            await pool.shutdown()
        } catch {
            await pool.shutdown()
            throw error
        }
    }

    /// Smart sends the whole transcript with every final and may change earlier
    /// sentences in it, so a correction after a pause must not leave the first
    /// version in the text. The fixture says "Please book a table for um three",
    /// "no, four people." and "The dinner is on Friday evening." with pauses of 2 to
    /// 4 seconds between them, long enough for Gemini to end each turn.
    func testSmartCorrectionAfterAPauseReplacesTheEarlierText() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TYPEWHISPER_GEMINI_LIVE_TEST"] == "1",
              let apiKey = environment["TYPEWHISPER_GEMINI_LIVE_API_KEY"], !apiKey.isEmpty,
              let path = environment["TYPEWHISPER_GEMINI_LIVE_CORRECTION_WAV"] else {
            throw XCTSkip("Opt-in Gemini correction test requires an API key and a WAV fixture.")
        }
        let samples = try Self.samples(path: path)
        let liveModelId = environment["TYPEWHISPER_GEMINI_LIVE_MODEL"] ?? "gemini-transcribe-live-1"
        for languageCodes in [[], ["en-US"]] {
            let session = try await GeminiLiveTranscriptionSession.connect(
                apiKey: apiKey, modelId: liveModelId, mode: .smart,
                languageCodes: languageCodes, customVocabulary: ["TypeWhisper"]
            )
            for offset in stride(from: 0, to: samples.count, by: 1_600) {
                try await session.appendAudio(samples: Array(samples[offset..<min(offset + 1_600, samples.count)]))
                try await Task.sleep(for: .milliseconds(100))
            }
            let result = try await session.finish()
            print("[Gemini live correction] model=\(liveModelId) languageCodes=\(languageCodes) text=\(result.text)")
            let text = result.text.lowercased()
            XCTAssertEqual(text.components(separatedBy: "book a table").count - 1, 1, result.text)
            XCTAssertFalse(text.contains("three") || text.contains("3"), result.text)
            XCTAssertTrue(text.contains("four") || text.contains("4"), result.text)
            XCTAssertTrue(text.contains("friday"), result.text)
        }
    }

    private static func samples(path: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try XCTUnwrap(buffer.floatChannelData)
        return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
    }
}

private final class GeminiRecordingWebSocket: GeminiLiveWebSocket, @unchecked Sendable {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let recorded = OSAllocatedUnfairLock(initialState: [String]())
    private let openedAt = ContinuousClock.now
    private let closing = OSAllocatedUnfairLock(initialState: (client: Duration?.none, server: String?.none))
    var events: [String] { recorded.withLock { $0 } }
    var setupComplete: Bool { events.contains("setupComplete") }
    var closedByClientAfter: Duration? { closing.withLock { $0.client } }
    var closedByServer: String? { closing.withLock { $0.server } }
    var closeDescription: String {
        closing.withLock { state in
            "client=\(state.client.map { "\($0)" } ?? "open") server=\(state.server ?? "none")"
        }
    }

    init(apiKey: String) throws {
        var url = try XCTUnwrap(URLComponents(string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"))
        url.queryItems = [URLQueryItem(name: "key", value: apiKey)]
        session = URLSession(configuration: .ephemeral)
        socket = session.webSocketTask(with: try XCTUnwrap(url.url))
    }

    func resume() { socket.resume() }
    func send(_ message: URLSessionWebSocketTask.Message) async throws { try await socket.send(message) }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        let message: URLSessionWebSocketTask.Message
        do {
            message = try await socket.receive()
        } catch {
            let code = socket.closeCode
            let reason = socket.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            closing.withLock { state in
                if state.client == nil, code != .invalid { state.server = "\(code.rawValue) \(reason)" }
            }
            throw error
        }
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return message
        }
        if let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let content = object["serverContent"] as? [String: Any]
            let events = object.keys.filter { $0 != "serverContent" }.sorted() + (content?.keys.sorted() ?? [])
            recorded.withLock { $0.append(contentsOf: events) }
        }
        return message
    }
    func close(code: URLSessionWebSocketTask.CloseCode) {
        let openedAt = openedAt
        closing.withLock { state in
            if state.client == nil { state.client = openedAt.duration(to: .now) }
        }
        socket.cancel(with: code, reason: nil)
        session.invalidateAndCancel()
    }
}
