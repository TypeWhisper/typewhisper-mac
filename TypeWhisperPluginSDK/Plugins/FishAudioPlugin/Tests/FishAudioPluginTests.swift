import XCTest
import os
import TypeWhisperPluginSDK
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import FishAudioPlugin

final class FishAudioPluginTests: XCTestCase {
    override func tearDown() {
        PluginHTTPClientTestHarness.reset()
        super.tearDown()
    }

    // MARK: - Model, Languages And Terms

    func testOffersTranscribe2ProOnceAKeyIsSaved() throws {
        let plugin = FishAudioPlugin()
        plugin.activate(host: try PluginTestHostServices())
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertTrue(plugin.transcriptionModels.isEmpty)

        plugin.activate(host: try PluginTestHostServices(secrets: ["api-key": "fish-key"]))
        XCTAssertTrue(plugin.isConfigured)
        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["transcribe-2-pro"])
        XCTAssertEqual(plugin.transcriptionModels.first?.displayName, "Transcribe 2 Pro")
        XCTAssertEqual(plugin.selectedModelId, "transcribe-2-pro")
        XCTAssertEqual(plugin.supportedLanguages.count, 29)
        XCTAssertEqual(plugin.dictionaryTermsSupport, .supported)
    }

    func testLanguageSelectionsBecomeFishAudioCodes() {
        XCTAssertEqual(FishAudioLanguages.codes(for: .init(requestedLanguage: "de")), ["de"])
        XCTAssertEqual(FishAudioLanguages.codes(for: .init(requestedLanguage: "pt-BR")), ["pt"])
        XCTAssertEqual(FishAudioLanguages.codes(for: .init(requestedLanguage: "zh_Hans")), ["zh"])
        XCTAssertEqual(FishAudioLanguages.codes(for: .init(languageHints: ["de", "en-US", "de-AT", "nb"])), ["de", "en"])
        // A language Fish Audio does not list is detected instead.
        XCTAssertEqual(FishAudioLanguages.codes(for: .init(requestedLanguage: "nb")), [])
        XCTAssertEqual(FishAudioLanguages.codes(for: .init()), [])
    }

    func testDictionaryTermsKeepToFishAudiosLimits() {
        let prompt = [
            "TypeWhisper", "typewhisper", "ＴｙｐｅＷｈｉｓｐｅｒ", "Saoirse Ronan",
            "a<b", "x[1]", "path\\to", "{json}", "style: formal", "Glossary: terms",
            String(repeating: "x", count: 51), "one two three four five six seven eight nine",
            "Kubernetes Operator Pattern",
        ].joined(separator: ", ")

        let terms = FishAudioKeyterms.terms(fromPrompt: prompt)

        XCTAssertEqual(terms, ["TypeWhisper", "Saoirse Ronan", "Kubernetes Operator Pattern"])
        XCTAssertEqual(FishAudioKeyterms.terms(fromPrompt: nil), [])

        let many = (0..<200).map { "T\($0)" }.joined(separator: ",")
        XCTAssertEqual(FishAudioKeyterms.terms(fromPrompt: many).count, 128)

        let long = (0..<60).map { "Term number \($0) with words" }.joined(separator: ",")
        let clipped = FishAudioKeyterms.terms(fromPrompt: long)
        XCTAssertLessThanOrEqual(clipped.joined(separator: ", ").count, 1_000)

        let stream = FishAudioKeyterms.streamTerms(from: ["Short", String(repeating: "y", count: 33)] + (0..<120).map { "T\($0)" })
        XCTAssertEqual(stream.count, 100)
        XCTAssertEqual(stream.first, "Short")
        XCTAssertFalse(stream.contains(String(repeating: "y", count: 33)))
    }

    // MARK: - Transcribe 2 Pro

    func testRecordingsGoToTranscribe2ProWithLanguageAndTerms() async throws {
        let plugin = try Self.plugin()
        let store = Self.store(answers: [
            (200, #"{"text":" Saoirse Ronan nutzt TypeWhisper. ","duration":1.0,"language":"German","language_code":"de","segments":[]}"#),
        ])

        let result = try await plugin.transcribe(
            audio: Self.audio(),
            language: "de",
            translate: false,
            prompt: "Saoirse Ronan, TypeWhisper"
        )

        XCTAssertEqual(result.text, "Saoirse Ronan nutzt TypeWhisper.")
        XCTAssertEqual(result.detectedLanguage, "de")
        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.fish.audio/v1/asr")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fish-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "model"), "transcribe-2-pro")

        let fields = try Self.multipartFields(request)
        XCTAssertEqual(fields.map(\.name), ["audio", "language", "diarize", "tag_audio_events", "keyterms", "keyterms"])
        let audio = try XCTUnwrap(fields.first)
        XCTAssertTrue(["audio.m4a", "audio.wav"].contains(audio.filename ?? ""))
        XCTAssertFalse(audio.data.isEmpty)
        XCTAssertEqual(fields.dropFirst().map(\.text), ["de", "false", "false", "Saoirse Ronan", "TypeWhisper"])
    }

    func testWithoutOneLanguageTranscribe2ProDetectsIt() async throws {
        let plugin = try Self.plugin()
        let store = Self.store(answers: [
            (200, #"{"text":"Bonjour.","language_code":"fr"}"#),
            (200, #"{"text":"Hello."}"#),
        ])

        let detected = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)
        let hinted = try await plugin.transcribe(
            audio: Self.audio(),
            languageSelection: .init(languageHints: ["de", "en"]),
            translate: false,
            prompt: nil
        )

        XCTAssertEqual(detected.text, "Bonjour.")
        XCTAssertEqual(detected.detectedLanguage, "fr")
        XCTAssertEqual(hinted.text, "Hello.")
        XCTAssertNil(hinted.detectedLanguage)
        for request in store.sessions[0].requestedRequests {
            XCTAssertEqual(try Self.multipartFields(request).map(\.name), ["audio", "diarize", "tag_audio_events"])
        }
    }

    func testRefusedTermsAreDroppedInsteadOfTheText() async throws {
        let plugin = try Self.plugin()
        let store = Self.store(answers: [
            (400, #"{"status":400,"code":"invalid_parameter","message":"keyterms[0] is invalid","request_id":"r1"}"#),
            (200, #"{"text":"Hallo Welt.","language_code":"de"}"#),
        ])

        let result = try await plugin.transcribe(audio: Self.audio(), language: "de", translate: false, prompt: "TypeWhisper")

        XCTAssertEqual(result.text, "Hallo Welt.")
        let requests = store.sessions[0].requestedRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(try Self.multipartFields(requests[0]).filter { $0.name == "keyterms" }.count, 1)
        XCTAssertEqual(try Self.multipartFields(requests[1]).filter { $0.name == "keyterms" }.count, 0)
    }

    func testConcurrencyLimitsAndServerErrorsAreRetried() async throws {
        let plugin = try Self.plugin()
        let store = Self.store(answers: [
            (429, #"{"status":429,"message":"Too many concurrent requests"}"#),
            (503, #"{"status":503,"code":"upstream_unavailable","message":"Try again"}"#),
            (200, #"{"text":"Third time.","language_code":"en"}"#),
        ])

        let result = try await plugin.transcribe(audio: Self.audio(), language: "en", translate: false, prompt: nil)

        XCTAssertEqual(result.text, "Third time.")
        XCTAssertEqual(store.sessions[0].requestedRequests.count, 3)
    }

    func testAnUploadThatLostItsConnectionIsNotSentAgain() async throws {
        let plugin = try Self.plugin()
        let configurations = ConfigurationRecorder()
        let store = Self.store(
            outcomes: [
                .failure(URLError(.networkConnectionLost)),
                .success(Data(#"{"text":"Billed twice.","language_code":"en"}"#.utf8),
                         HTTPURLResponse(url: FishAudioAPIClient.batchURL, statusCode: 200, httpVersion: nil, headerFields: nil)!),
            ],
            configurations: configurations
        )

        do {
            _ = try await plugin.transcribe(audio: Self.audio(), language: "en", translate: false, prompt: nil)
            XCTFail("expected the lost connection")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }

        // Fish Audio may have transcribed and billed the first upload already.
        XCTAssertEqual(store.sessions[0].requestedRequests.count, 1)
        // A session of its own, which the SDK does not send an upload on twice.
        XCTAssertGreaterThan(try XCTUnwrap(configurations.values.first).timeoutIntervalForResource, 600)
    }

    func testErrorsNameTheCause() async throws {
        let plugin = try Self.plugin()
        _ = Self.store(answers: [
            (401, #"{"status":401,"message":"Invalid Token"}"#),
            (402, #"{"status":402,"message":"Insufficient balance"}"#),
            (400, #"{"status":400,"code":"audio_too_long","message":"Audio is longer than 60 minutes"}"#),
            (429, #"{"status":429,"message":"Too many concurrent requests"}"#),
        ])

        do {
            _ = try await plugin.transcribe(audio: Self.audio(), language: "en", translate: false, prompt: nil)
            XCTFail("expected an invalid key")
        } catch PluginTranscriptionError.invalidApiKey {}

        do {
            _ = try await plugin.transcribe(audio: Self.audio(), language: "en", translate: false, prompt: nil)
            XCTFail("expected missing credit")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, FishAudioAPIClient.noCreditMessage)
        }

        do {
            _ = try await plugin.transcribe(audio: Self.audio(), language: "en", translate: false, prompt: nil)
            XCTFail("expected an API error")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, "Audio is longer than 60 minutes")
        }

        // The last answer repeats, so the retries also get 429.
        do {
            _ = try await plugin.transcribe(audio: Self.audio(), language: "en", translate: false, prompt: nil)
            XCTFail("expected the concurrency limit")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, FishAudioAPIClient.concurrencyLimitMessage)
        }
    }

    func testKeyCheckReadsTheAPICredit() async throws {
        let plugin = FishAudioPlugin()
        let store = Self.store(answers: [
            (200, #"{"credit":"0.90","available_credit":"0.90","has_credit":true}"#),
            (401, #"{"status":401,"message":"Invalid Token"}"#),
        ])

        let valid = try await plugin.validateApiKey("good")
        let invalid = try await plugin.validateApiKey("bad")

        XCTAssertTrue(valid)
        XCTAssertFalse(invalid)
        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.fish.audio/wallet/self/api-credit")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer good")
    }

    // MARK: - Transcribe Stream 2

    func testModesDecideAboutLiveSessionsAndPreviews() throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "fish-key"])
        let plugin = FishAudioPlugin()
        plugin.activate(host: host)

        XCTAssertTrue(plugin.supportsLiveTranscriptionSession(forModelId: nil))
        XCTAssertTrue(plugin.supportsStreaming)
        XCTAssertTrue(plugin.allowsTranscriptPreviewFallback)
        XCTAssertEqual(plugin.liveTranscriptionProgressMode, .completeSnapshot)

        plugin.setTranscriptionMode(.batch)
        XCTAssertFalse(plugin.supportsLiveTranscriptionSession(forModelId: nil))
        XCTAssertFalse(plugin.supportsStreaming)
        XCTAssertFalse(plugin.allowsTranscriptPreviewFallback)
        XCTAssertEqual(host.userDefault(forKey: FishAudioPlugin.transcriptionModeKey) as? String, "batch")

        let restored = FishAudioPlugin()
        restored.activate(host: host)
        XCTAssertEqual(restored.transcriptionMode, .batch)
    }

    func testLiveSessionStreamsAudioAndJoinsTheCommittedTurns() async throws {
        let socket = FakeFishAudioSocket(
            answers: ["audio_done": [
                ["type": "committed", "turn_index": 1, "text": " Zweiter Satz. ", "language_code": "de",
                 "reason": "audio_done", "degraded": false, "user_turn": true],
                ["type": "session_done", "stats": ["audio_ms": 500, "turns": 2]],
            ]],
            audioAnswers: [
                ["type": "draft", "turn_index": 0, "text": "Erster", "settled_text": ""],
                ["type": "committed", "turn_index": 0, "text": "Erster Satz.", "language_code": "de",
                 "reason": "max_turn_duration", "degraded": false, "user_turn": true],
                ["type": "draft", "turn_index": 1, "text": "Zweiter", "settled_text": ""],
            ]
        )
        let requests = RequestRecorder()
        let plugin = try Self.plugin(sockets: [socket], requests: requests)
        let progress = LiveProgressRecorder()
        let previewShown = expectation(description: "the preview shows the first committed turn")

        let session = try await plugin.createLiveTranscriptionSession(
            language: "de",
            translate: false,
            prompt: "TypeWhisper, Saoirse Ronan",
            onProgress: { text in
                progress.append(text)
                if text == "Erster Satz." { previewShown.fulfill() }
                return true
            }
        )
        try await session.appendAudio(samples: [Float](repeating: 0.1, count: 4_000))
        await fulfillment(of: [previewShown], timeout: 5)
        let result = try await session.finish()

        XCTAssertEqual(result.text, "Erster Satz. Zweiter Satz.")
        XCTAssertEqual(result.detectedLanguage, "de")
        XCTAssertEqual(progress.values, ["Erster", "Erster Satz.", "Erster Satz. Zweiter", "Erster Satz. Zweiter Satz."])

        let request = try XCTUnwrap(requests.values.first)
        XCTAssertEqual(request.url?.absoluteString, "wss://api.fish.audio/v1/asr/realtime")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fish-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "model"), "transcribe-stream-2")

        let sent = socket.sentMessages
        XCTAssertEqual(sent.map { $0["type"]?.stringValue }, ["config", "audio", "audio", "audio", "audio_done"])
        let config = try XCTUnwrap(sent.first)
        XCTAssertEqual(config["audio"], ["format": "pcm_s16le", "sample_rate": 16_000, "channels": 1])
        XCTAssertEqual(config["turn_detection"], ["mode": "manual"])
        XCTAssertEqual(config["results"], ["drafts": true, "diarize": false, "tag_audio_events": false])
        XCTAssertEqual(config["language_hints"], ["de"])
        XCTAssertEqual(config["context"], ["terms": ["TypeWhisper", "Saoirse Ronan"]])
        let audioBytes = sent.compactMap { message -> Int? in
            guard case .binary(let data) = message["data"] else { return nil }
            return data.count
        }
        XCTAssertEqual(audioBytes, [3_200, 3_200, 1_600])
        XCTAssertTrue(socket.isClosed)
    }

    func testLiveSessionWithoutALanguageDetectsItOrUsesTheHints() async throws {
        let detecting = FakeFishAudioSocket(answers: ["audio_done": Self.finishedTurn("Bonjour.", language: "fr")])
        let hinted = FakeFishAudioSocket(answers: ["audio_done": Self.finishedTurn("Hello.", language: nil)])
        let plugin = try Self.plugin(sockets: [detecting, hinted])

        let first = try await plugin.createLiveTranscriptionSession(
            language: nil, translate: false, prompt: nil, onProgress: { _ in true }
        )
        try await first.appendAudio(samples: [Float](repeating: 0.1, count: 1_600))
        let detected = try await first.finish()

        let second = try await plugin.createLiveTranscriptionSession(
            languageSelection: .init(languageHints: ["en", "de"]), translate: false, prompt: nil, onProgress: { _ in true }
        )
        try await second.appendAudio(samples: [Float](repeating: 0.1, count: 1_600))
        let hintedResult = try await second.finish()

        XCTAssertEqual(detected.text, "Bonjour.")
        XCTAssertEqual(detected.detectedLanguage, "fr")
        XCTAssertNil(detecting.sentMessages.first?["language_hints"])
        XCTAssertNil(detecting.sentMessages.first?["context"])
        XCTAssertEqual(hintedResult.text, "Hello.")
        XCTAssertNil(hintedResult.detectedLanguage)
        XCTAssertEqual(hinted.sentMessages.first?["language_hints"], ["en", "de"])
    }

    func testRefusedLiveSettingsRetryWithoutTerms() async throws {
        let refusing = FakeFishAudioSocket(
            answers: ["config": [["type": "error", "error_type": "invalid_config", "code": 400,
                                  "message": "context.terms[0] is invalid", "recoverable": false]]],
            startsSession: false
        )
        let accepting = FakeFishAudioSocket(answers: ["audio_done": Self.finishedTurn("Hallo.", language: "de")])
        let plugin = try Self.plugin(sockets: [refusing, accepting])

        let session = try await plugin.createLiveTranscriptionSession(
            language: "de", translate: false, prompt: "TypeWhisper", onProgress: { _ in true }
        )
        try await session.appendAudio(samples: [Float](repeating: 0.1, count: 1_600))
        let result = try await session.finish()

        XCTAssertEqual(result.text, "Hallo.")
        XCTAssertNotNil(refusing.sentMessages.first?["context"])
        XCTAssertTrue(refusing.isClosed)
        XCTAssertNil(accepting.sentMessages.first?["context"])
    }

    func testRefusedLiveSessionsSayWhy() async throws {
        let plugin = try Self.plugin(sockets: [
            FakeFishAudioSocket(refusal: FishAudioUpgradeRefusal(statusCode: 402, errorCode: "insufficient_balance")),
            FakeFishAudioSocket(refusal: FishAudioUpgradeRefusal(statusCode: 401, errorCode: nil)),
            FakeFishAudioSocket(refusal: FishAudioUpgradeRefusal(statusCode: 429, errorCode: nil)),
            // Only a refusal at capacity carries a request ID.
            FakeFishAudioSocket(refusal: FishAudioUpgradeRefusal(statusCode: 429, errorCode: nil, requestId: "req_1")),
        ])

        do {
            _ = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
            XCTFail("expected missing credit")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, FishAudioAPIClient.noCreditMessage)
        }
        do {
            _ = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
            XCTFail("expected an invalid key")
        } catch PluginTranscriptionError.invalidApiKey {}
        do {
            _ = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
            XCTFail("expected the concurrency limit")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, FishAudioAPIClient.concurrencyLimitMessage)
        }
        do {
            _ = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
            XCTFail("expected a busy service")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, FishAudioAPIClient.serviceBusyMessage)
        }
    }

    func testAnUnreadableLiveMessageEndsTheSession() async throws {
        // 0xC1 is not a MessagePack type; the frame may have held a committed turn.
        // `session_done` already waits behind it.
        let (audioDoneGate, gateOpener) = AsyncStream<Void>.makeStream()
        let socket = FakeFishAudioSocket(
            answers: ["audio_done": Self.finishedTurn("Draft only.", language: "en")],
            framesBeforeAudioDoneAnswer: [Data([0xC1])],
            audioDoneGate: audioDoneGate
        )
        let plugin = try Self.plugin(sockets: [socket])

        let session = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
        let liveSession = try XCTUnwrap(session as? FishAudioLiveTranscriptionSession)
        try await liveSession.appendAudio(samples: [Float](repeating: 0.1, count: 1_600))
        async let result = liveSession.finish()
        // `finish` checks the outcome only after the session has read all it is going to read.
        await liveSession.receiveTask?.value
        gateOpener.finish()
        do {
            _ = try await result
            XCTFail("expected the session to fail")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, "Fish Audio sent a live message TypeWhisper could not read")
        }
        XCTAssertTrue(socket.isClosed)
    }

    func testRecoverableErrorsKeepTheSessionAndOthersEndIt() async throws {
        let recovering = FakeFishAudioSocket(
            answers: ["audio_done": Self.finishedTurn("Still here.", language: "en")],
            audioAnswers: [["type": "error", "error_type": "invalid_request", "code": 400,
                            "message": "Unknown message", "recoverable": true]]
        )
        let failing = FakeFishAudioSocket(
            answers: [:],
            audioAnswers: [["type": "error", "error_type": "internal", "code": 500,
                            "message": "Internal error", "recoverable": false]]
        )
        let plugin = try Self.plugin(sockets: [recovering, failing])

        let first = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
        try await first.appendAudio(samples: [Float](repeating: 0.1, count: 1_600))
        let result = try await first.finish()
        XCTAssertEqual(result.text, "Still here.")

        let second = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
        try await second.appendAudio(samples: [Float](repeating: 0.1, count: 1_600))
        do {
            _ = try await second.finish()
            XCTFail("expected the session to fail")
        } catch PluginTranscriptionError.apiError(let message) {
            XCTAssertEqual(message, "Internal error")
        }
        XCTAssertTrue(failing.isClosed)
    }

    func testLiveSessionFailsWhenTheConnectionEndsBeforeSessionDone() async throws {
        let socket = FakeFishAudioSocket(answers: [:], closesOnAudioDone: true)
        let plugin = try Self.plugin(sockets: [socket])

        let session = try await plugin.createLiveTranscriptionSession(language: "en", translate: false, prompt: nil, onProgress: { _ in true })
        try await session.appendAudio(samples: [Float](repeating: 0.1, count: 1_600))
        do {
            _ = try await session.finish()
            XCTFail("expected the session to fail")
        } catch PluginTranscriptionError.networkError {}
    }

    func testTurnsJoinWithoutSpacesBetweenChineseOrJapaneseText() {
        XCTAssertEqual(FishAudioLiveTranscriptionSession.joinedText(["今日は晴れです。", "明日は雨です。"]), "今日は晴れです。明日は雨です。")
        XCTAssertEqual(FishAudioLiveTranscriptionSession.joinedText(["First.", "", "Second."]), "First. Second.")
    }

    // MARK: - Helpers

    private static func plugin(
        sockets: [FakeFishAudioSocket] = [],
        requests: RequestRecorder = RequestRecorder()
    ) throws -> FishAudioPlugin {
        let queue = SocketQueue(sockets)
        let plugin = FishAudioPlugin(
            liveSocketFactory: { request in
                requests.append(request)
                return queue.next()
            },
            batchRetryDelays: [.zero, .zero]
        )
        plugin.activate(host: try PluginTestHostServices(secrets: ["api-key": "fish-key"]))
        return plugin
    }

    private static func finishedTurn(_ text: String, language: String?) -> [MessagePackValue] {
        var committed: [String: MessagePackValue] = [
            "type": "committed", "turn_index": 0, "text": .string(text),
            "reason": "audio_done", "degraded": false, "user_turn": true,
        ]
        if let language { committed["language_code"] = .string(language) }
        return [.map(committed), ["type": "session_done", "stats": ["turns": 1]]]
    }

    private static func audio() -> AudioData {
        let samples = [Float](repeating: 0.1, count: 16_000)
        return AudioData(samples: samples, wavData: PluginWavEncoder.encode(samples), duration: 1.0)
    }

    private static func store(answers: [(Int, String)]) -> PluginHTTPClientSessionStore {
        store(outcomes: answers.map { status, body in
            .success(
                Data(body.utf8),
                HTTPURLResponse(
                    url: FishAudioAPIClient.batchURL,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!
            )
        })
    }

    /// One mock session answers every request in turn, also when an upload
    /// runs on a session of its own. `configurations` records the session
    /// configuration of each request.
    private static func store(
        outcomes: [PluginHTTPClientTestOutcome],
        configurations: ConfigurationRecorder? = nil
    ) -> PluginHTTPClientSessionStore {
        let store = PluginHTTPClientSessionStore()
        let session = store.makeSession(outcomes: outcomes)
        PluginHTTPClientTestHarness.configure { configuration in
            configurations?.append(configuration)
            return session
        }
        return store
    }

    struct MultipartField {
        let name: String
        let filename: String?
        let data: Data
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    /// The parts of a multipart/form-data body, in order.
    private static func multipartFields(_ request: URLRequest) throws -> [MultipartField] {
        let contentType = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try XCTUnwrap(contentType.components(separatedBy: "boundary=").last)
        let body = try XCTUnwrap(request.httpBody)
        let delimiter = Data("--\(boundary)".utf8)
        let headerEnd = Data("\r\n\r\n".utf8)

        var fields: [MultipartField] = []
        var searchStart = body.startIndex
        while let start = body.range(of: delimiter, in: searchStart..<body.endIndex) {
            guard let next = body.range(of: delimiter, in: start.upperBound..<body.endIndex) else { break }
            let part = body[start.upperBound..<next.lowerBound]
            if let split = part.range(of: headerEnd) {
                let headers = String(decoding: part[part.startIndex..<split.lowerBound], as: UTF8.self)
                let name = headers.components(separatedBy: "name=\"").dropFirst().first?.components(separatedBy: "\"").first ?? ""
                let filename = headers.components(separatedBy: "filename=\"").dropFirst().first?.components(separatedBy: "\"").first
                // Each part ends with CRLF before the next delimiter.
                let content = part[split.upperBound..<part.endIndex].dropLast(2)
                fields.append(MultipartField(name: name, filename: filename, data: Data(content)))
            }
            searchStart = next.lowerBound
        }
        return fields
    }
}

/// Plays Fish Audio's realtime API: answers `config` with `session_started`
/// (unless told otherwise), each sent message type with scripted messages, and
/// each audio message with the next scripted message. Messages of one answer
/// arrive together and stay readable after `close`.
private final class FakeFishAudioSocket: FishAudioLiveSocket, @unchecked Sendable {
    private struct State {
        var sent: [MessagePackValue] = []
        var answers: [String: [MessagePackValue]]
        var audioAnswers: [Data]
        var arrived: [Data] = []
        var isClosed = false
    }

    private let state: OSAllocatedUnfairLock<State>
    private let refusal: FishAudioUpgradeRefusal?
    private let closesOnAudioDone: Bool
    private let framesBeforeAudioDoneAnswer: [Data]
    private let audioDoneGate: AsyncStream<Void>?
    private let stream: AsyncThrowingStream<[Data], Error>
    private let continuation: AsyncThrowingStream<[Data], Error>.Continuation

    init(
        answers: [String: [MessagePackValue]] = [:],
        audioAnswers: [MessagePackValue] = [],
        startsSession: Bool = true,
        closesOnAudioDone: Bool = false,
        framesBeforeAudioDoneAnswer: [Data] = [],
        audioDoneGate: AsyncStream<Void>? = nil,
        refusal: FishAudioUpgradeRefusal? = nil
    ) {
        var answers = answers
        if startsSession, answers["config"] == nil {
            answers["config"] = [["type": "session_started", "session_id": "s_1", "config": ["model": "transcribe-stream-2"]]]
        }
        let audioReplies = audioAnswers.map { try! MessagePack.encode($0) }
        state = OSAllocatedUnfairLock(initialState: State(answers: answers, audioAnswers: audioReplies))
        self.refusal = refusal
        self.closesOnAudioDone = closesOnAudioDone
        self.framesBeforeAudioDoneAnswer = framesBeforeAudioDoneAnswer
        self.audioDoneGate = audioDoneGate
        (stream, continuation) = AsyncThrowingStream<[Data], Error>.makeStream()
        if let refusal {
            continuation.finish(throwing: refusal)
        }
    }

    var sentMessages: [MessagePackValue] { state.withLock { $0.sent } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    func send(_ data: Data) async throws {
        if let refusal { throw refusal }
        let message = try MessagePack.decode(data)
        let type = message["type"]?.stringValue ?? ""
        let replies = try state.withLock { state -> [Data] in
            state.sent.append(message)
            if type == "audio" {
                return state.audioAnswers.isEmpty ? [] : [state.audioAnswers.removeFirst()]
            }
            let replies = state.answers[type] ?? []
            state.answers[type] = nil
            let frames = type == "audio_done" ? framesBeforeAudioDoneAnswer : []
            return try frames + replies.map { try MessagePack.encode($0) }
        }
        if !replies.isEmpty {
            continuation.yield(replies)
        }
        if type == "audio_done", closesOnAudioDone {
            continuation.finish(throwing: URLError(.networkConnectionLost))
        }
        if type == "audio_done", let audioDoneGate {
            for await _ in audioDoneGate {}
        }
    }

    func receive() async throws -> Data {
        if let message = state.withLock({ $0.arrived.isEmpty ? nil : $0.arrived.removeFirst() }) {
            return message
        }
        var iterator = stream.makeAsyncIterator()
        guard let messages = try await iterator.next() else { throw URLError(.cancelled) }
        state.withLock { $0.arrived = Array(messages.dropFirst()) }
        return messages[0]
    }

    func close() {
        state.withLock { $0.isClosed = true }
        continuation.finish()
    }
}

private final class SocketQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [FakeFishAudioSocket]

    init(_ sockets: [FakeFishAudioSocket]) {
        self.sockets = sockets
    }

    func next() -> FakeFishAudioSocket {
        lock.withLock { sockets.removeFirst() }
    }
}

private final class LiveProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }

    func append(_ value: String) {
        lock.withLock { storage.append(value) }
    }
}

private final class ConfigurationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLSessionConfiguration] = []

    var values: [URLSessionConfiguration] { lock.withLock { storage } }

    func append(_ configuration: URLSessionConfiguration) {
        lock.withLock { storage.append(configuration) }
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URLRequest] = []

    var values: [URLRequest] { lock.withLock { storage } }

    func append(_ request: URLRequest) {
        lock.withLock { storage.append(request) }
    }
}
