import ApplicationServices
import XCTest
import os
import TypeWhisperPluginSDK
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import SpeechifyPlugin

final class SpeechifyPluginTests: XCTestCase {
    // MARK: - Model, Settings And Requests

    func testOffersHomerInEnglishOnceAKeyIsSaved() throws {
        let plugin = SpeechifyPlugin()
        plugin.activate(host: try PluginTestHostServices())
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertTrue(plugin.transcriptionModels.isEmpty)

        plugin.activate(host: try PluginTestHostServices(secrets: ["api-key": "speechify-key"]))
        XCTAssertTrue(plugin.isConfigured)
        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["homer-1.0"])
        XCTAssertEqual(plugin.transcriptionModels.first?.displayName, "Homer 1")
        XCTAssertEqual(plugin.supportedLanguages, ["en"])
        XCTAssertTrue(plugin.supportsStreaming)
        XCTAssertFalse(plugin.supportsTranslation)
        XCTAssertEqual(plugin.dictionaryTermsSupport, .supported)
        XCTAssertEqual(plugin.liveTranscriptionProgressMode, .completeSnapshot)
        XCTAssertEqual(plugin.style, .formal)
        XCTAssertFalse(plugin.sendsCursorContext)
        // TypeWhisper then rejects a saved language other than English instead of sending none.
        XCTAssertEqual(plugin.languagesForHostDetection, ["en"])
    }

    func testRequestNamesHomerTheStyleAndTheKey() throws {
        let formal = SpeechifyPlugin.dictationRequest(apiKey: "key-1", style: .formal)
        XCTAssertEqual(formal.value(forHTTPHeaderField: "Authorization"), "Bearer key-1")
        XCTAssertEqual(Self.query(of: formal), [
            "input_format": "pcm_16000",
            "model": "homer-1.0",
            "formatting_style": "formal",
        ])
        XCTAssertEqual(Self.query(of: SpeechifyPlugin.dictationRequest(apiKey: "k", style: .veryCasual))["formatting_style"], "very_casual")
        // Word for word uses the transcript, which does not depend on the style.
        XCTAssertEqual(Self.query(of: SpeechifyPlugin.dictationRequest(apiKey: "k", style: .verbatim))["formatting_style"], "formal")
    }

    func testOtherLanguagesFailInsteadOfComingBackAsEnglish() {
        XCTAssertNoThrow(try SpeechifyPlugin.checkLanguage(nil))
        XCTAssertNoThrow(try SpeechifyPlugin.checkLanguage("auto"))
        XCTAssertNoThrow(try SpeechifyPlugin.checkLanguage("en"))
        XCTAssertNoThrow(try SpeechifyPlugin.checkLanguage("en-GB"))
        XCTAssertThrowsError(try SpeechifyPlugin.checkLanguage("de")) { error in
            XCTAssertEqual(error.localizedDescription, PluginTranscriptionError.apiError(SpeechifyPlugin.englishOnlyMessage).localizedDescription)
        }
    }

    func testDictionaryKeepsToTwoHundredTerms() {
        let prompt = (1...250).map { "Term\($0)" }.joined(separator: ", ") + ", " + String(repeating: "x", count: 101)
        let terms = SpeechifyTerms.terms(fromPrompt: prompt)
        XCTAssertEqual(terms.count, 200)
        XCTAssertEqual(terms.first, "Term1")
        XCTAssertEqual(terms.last, "Term200")

        let context = SpeechifyDictationContext(terms: (1...201).map { "T\($0)" })
        XCTAssertEqual((context.json?["dictionary"] as? [String])?.count, 200)
        XCTAssertNil(SpeechifyDictationContext().json)
    }

    // MARK: - Finished Audio

    func testRecordingsStreamInFramesAndReturnTheFormattedText() async throws {
        let socket = FakeSpeechifySocket(text: "Send it by Friday.", transcript: "um send it by friday")
        let (plugin, requests) = try makePlugin(sockets: [socket])

        let result = try await plugin.transcribe(
            audio: Self.audio(seconds: 10),
            language: "en",
            translate: false,
            prompt: "TypeWhisper, Homer"
        )

        XCTAssertEqual(result.text, "Send it by Friday.")
        XCTAssertEqual(result.detectedLanguage, "en")
        XCTAssertEqual(requests.values.count, 1)
        XCTAssertEqual(socket.sampleCount, 160_000)
        XCTAssertEqual(socket.frameSampleCounts, [64_000, 64_000, 32_000])
        XCTAssertEqual(socket.texts, [
            #"{"context":{"dictionary":["TypeWhisper","Homer"]},"type":"input.context"}"#,
            #"{"type":"input.close"}"#,
        ])
        XCTAssertTrue(socket.isClosed)
    }

    func testWordForWordAndDictionaryTrainingUseTheTranscript() async throws {
        let (verbatimPlugin, _) = try makePlugin(
            sockets: [FakeSpeechifySocket(text: "Send it by Friday.", transcript: "Um, send it by Friday.")],
            defaults: [SpeechifyPlugin.styleKey: SpeechifyStyle.verbatim.rawValue]
        )
        let verbatim = try await verbatimPlugin.transcribe(audio: Self.audio(seconds: 1), language: nil, translate: false, prompt: nil)
        XCTAssertEqual(verbatim.text, "Um, send it by Friday.")

        let (plugin, _) = try makePlugin(sockets: [FakeSpeechifySocket(text: "Homer.", transcript: "homer")])
        let training = try await PluginVerbatimTranscript.$isRequired.withValue(true) {
            try await plugin.transcribe(audio: Self.audio(seconds: 1), language: nil, translate: false, prompt: nil)
        }
        XCTAssertEqual(training.text, "homer")
    }

    func testLongRecordingsGoOutInPiecesBelowFiveMinutes() async throws {
        let first = FakeSpeechifySocket(text: "First part.")
        let second = FakeSpeechifySocket(text: "Second part.")
        let (plugin, _) = try makePlugin(sockets: [first, second])

        let result = try await plugin.transcribe(audio: Self.audio(seconds: 400), language: nil, translate: false, prompt: nil)

        XCTAssertEqual(result.text, "First part. Second part.")
        XCTAssertLessThanOrEqual(first.sampleCount, 270 * 16_000)
        XCTAssertEqual(first.sampleCount + second.sampleCount, 400 * 16_000)
    }

    func testRefusedDictationsAreTriedAgain() async throws {
        let busy = FakeSpeechifySocket(startError: ("concurrency_limit_reached", "Too many dictations"))
        let unavailable = FakeSpeechifySocket(refusal: SpeechifyUpgradeRefusal(statusCode: 503))
        let accepting = FakeSpeechifySocket(text: "Hello.")
        let (plugin, requests) = try makePlugin(sockets: [busy, unavailable, accepting])

        let result = try await plugin.transcribe(audio: Self.audio(seconds: 1), language: nil, translate: false, prompt: nil)

        XCTAssertEqual(result.text, "Hello.")
        XCTAssertEqual(requests.values.count, 3)
        XCTAssertEqual(busy.sampleCount, 0)
        XCTAssertEqual(unavailable.sampleCount, 0)
    }

    func testErrorsNameTheCause() async throws {
        let cases: [(FakeSpeechifySocket, PluginTranscriptionError)] = [
            (FakeSpeechifySocket(refusal: SpeechifyUpgradeRefusal(statusCode: 401)), .invalidApiKey),
            (FakeSpeechifySocket(refusal: SpeechifyUpgradeRefusal(statusCode: 402)), .apiError(SpeechifyErrors.noBalanceMessage)),
            (FakeSpeechifySocket(refusal: SpeechifyUpgradeRefusal(statusCode: 403)), .apiError(SpeechifyErrors.noAccessMessage)),
            (FakeSpeechifySocket(startError: ("spend_cap_exceeded", "Spend cap reached")), .apiError(SpeechifyErrors.noBalanceMessage)),
            (FakeSpeechifySocket(endsEarly: "session_limit"), .apiError("Speechify ended the dictation early (session_limit)")),
        ]
        for (socket, expected) in cases {
            let (plugin, _) = try makePlugin(sockets: [socket])
            do {
                _ = try await plugin.transcribe(audio: Self.audio(seconds: 1), language: nil, translate: false, prompt: nil)
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertTrue(error is PluginTranscriptionError, "\(error)")
                XCTAssertEqual(error.localizedDescription, expected.localizedDescription)
            }
        }
    }

    func testKeyCheckOpensADictationWithoutAudio() async throws {
        let (valid, _) = try makePlugin(sockets: [FakeSpeechifySocket()])
        let check = try await valid.validateApiKey("key")
        XCTAssertEqual(check, .valid)

        let (invalid, _) = try makePlugin(sockets: [FakeSpeechifySocket(refusal: SpeechifyUpgradeRefusal(statusCode: 401))])
        let invalidCheck = try await invalid.validateApiKey("key")
        XCTAssertEqual(invalidCheck, .invalid)

        let (refused, _) = try makePlugin(sockets: [FakeSpeechifySocket(refusal: SpeechifyUpgradeRefusal(statusCode: 403))])
        let refusedCheck = try await refused.validateApiKey("key")
        XCTAssertEqual(refusedCheck, .refused(SpeechifyErrors.noAccessMessage))
    }

    // MARK: - Live Sessions

    func testLiveSessionStreamsAudioAndReturnsTheFinalText() async throws {
        let socket = FakeSpeechifySocket(text: "Meet me at 5 PM.", partial: "meet me at")
        let (plugin, _) = try makePlugin(sockets: [socket])
        let progress = ProgressRecorder()

        let session = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { text in
            progress.append(text)
            return true
        }
        for _ in 0..<5 {
            try await session.appendAudio(samples: [Float](repeating: 0.1, count: 3_200))
        }
        let result = try await session.finish()

        XCTAssertEqual(result.text, "Meet me at 5 PM.")
        XCTAssertEqual(result.detectedLanguage, "en")
        XCTAssertEqual(socket.sampleCount, 16_000)
        XCTAssertEqual(progress.values.first, "meet me at")
        XCTAssertEqual(socket.texts.last, #"{"type":"input.close"}"#)
    }

    func testLongLiveSessionsMoveOnBeforeSpeechifysLimit() async throws {
        let first = FakeSpeechifySocket(text: "First part.")
        let second = FakeSpeechifySocket(text: "Second part.")
        let (plugin, requests) = try makePlugin(sockets: [first, second])

        let session = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        for _ in 0..<290 {
            try await session.appendAudio(samples: [Float](repeating: 0, count: 16_000))
        }
        let result = try await session.finish()

        XCTAssertEqual(result.text, "First part. Second part.")
        XCTAssertEqual(requests.values.count, 2)
        XCTAssertEqual(first.sampleCount, 280 * 16_000)
        XCTAssertEqual(second.sampleCount, 10 * 16_000)
    }

    func testDictationsMoveOnDuringAPauseAfterFourMinutes() {
        typealias Session = SpeechifyLiveTranscriptionSession
        XCTAssertFalse(Session.shouldMoveOn(sentDuration: 239, openDuration: .seconds(239), pauseReported: true))
        XCTAssertFalse(Session.shouldMoveOn(sentDuration: 250, openDuration: .seconds(250), pauseReported: false))
        XCTAssertTrue(Session.shouldMoveOn(sentDuration: 240, openDuration: .seconds(240), pauseReported: true))
        XCTAssertTrue(Session.shouldMoveOn(sentDuration: 280, openDuration: .seconds(10), pauseReported: false))
        // Speechify counts from the start of the dictation, not only the audio.
        XCTAssertTrue(Session.shouldMoveOn(sentDuration: 100, openDuration: .seconds(280), pauseReported: false))
    }

    func testFieldContextOnlyForDictationsTheHostMarks() async throws {
        let field = SpeechifyCursorContext(appName: "Mail", fieldType: "email", beforeCursor: "Hi Sam,", afterCursor: nil)
        let unmarked = FakeSpeechifySocket(text: "A.")
        let marked = FakeSpeechifySocket(text: "B.")
        let next = FakeSpeechifySocket(text: "C.")
        let (plugin, _) = try makePlugin(
            sockets: [unmarked, marked, next],
            defaults: [SpeechifyPlugin.sendsCursorContextKey: true],
            cursorContext: field
        )

        for socket in [unmarked, marked, next] {
            if socket === marked {
                plugin.setLiveTranscriptionDictationContextAllowed(NSNumber(value: true))
            }
            let session = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: "Homer") { _ in true }
            try await session.appendAudio(samples: [Float](repeating: 0, count: 1_600))
            _ = try await session.finish()
        }

        let plain = #"{"context":{"dictionary":["Homer"]},"type":"input.context"}"#
        XCTAssertEqual(unmarked.texts.first, plain)
        XCTAssertEqual(
            marked.texts.first,
            #"{"context":{"app_name":"Mail","before_cursor":"Hi Sam,","dictionary":["Homer"],"field_type":"email"},"type":"input.context"}"#
        )
        // The session that was marked took the permission.
        XCTAssertEqual(next.texts.first, plain)
    }

    func testFieldContextStaysWithTheTaskTheHostMarked() async throws {
        let field = SpeechifyCursorContext(appName: "Mail", fieldType: "email", beforeCursor: "Hi Sam,", afterCursor: nil)
        let other = FakeSpeechifySocket(text: "A.")
        let marked = FakeSpeechifySocket(text: "B.")
        let (plugin, _) = try makePlugin(
            sockets: [other, marked],
            defaults: [SpeechifyPlugin.sendsCursorContextKey: true],
            cursorContext: field
        )

        plugin.setLiveTranscriptionDictationContextAllowed(NSNumber(value: true))
        // A Recorder session that starts in another task meanwhile does not take it.
        try await Task.detached {
            let session = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
            _ = try await session.finish()
        }.value
        let session = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        _ = try await session.finish()

        XCTAssertEqual(other.texts, [#"{"type":"input.close"}"#])
        XCTAssertEqual(
            marked.texts.first,
            #"{"context":{"app_name":"Mail","before_cursor":"Hi Sam,","field_type":"email"},"type":"input.context"}"#
        )
    }

    func testFieldContextStaysOffUntilTheUserTurnsItOn() async throws {
        let socket = FakeSpeechifySocket(text: "A.")
        let (plugin, _) = try makePlugin(
            sockets: [socket],
            cursorContext: SpeechifyCursorContext(appName: "Mail", fieldType: "email", beforeCursor: "Hi", afterCursor: nil)
        )
        plugin.setLiveTranscriptionDictationContextAllowed(NSNumber(value: true))
        let session = try await plugin.createLiveTranscriptionSession(language: nil, translate: false, prompt: nil) { _ in true }
        _ = try await session.finish()

        XCTAssertEqual(socket.texts, [#"{"type":"input.close"}"#])
    }

    // MARK: - Field Reading

    func testTextAroundTheCursorKeepsWholeCharactersAndSkipsTheSelection() {
        let text = "Hello 👋 world, this is selected text and more."
        let selected = (text as NSString).range(of: "selected")
        let around = SpeechifyContextReader.surroundingText(in: text, selection: selected, limit: 200)
        XCTAssertEqual(around.before, "Hello 👋 world, this is ")
        XCTAssertEqual(around.after, " text and more.")

        // A limit that would split the emoji leaves it out.
        let cursor = NSRange(location: (text as NSString).range(of: " world").location, length: 0)
        XCTAssertEqual(SpeechifyContextReader.surroundingText(in: text, selection: cursor, limit: 1).before, nil)
        XCTAssertEqual(SpeechifyContextReader.surroundingText(in: text, selection: cursor, limit: 2).before, "👋")

        let end = NSRange(location: (text as NSString).length, length: 0)
        XCTAssertNil(SpeechifyContextReader.surroundingText(in: text, selection: end, limit: 10).after)
    }

    func testPasswordFieldsAndFieldsThatDoNotAnswerAreNotRead() {
        typealias Reader = SpeechifyContextReader
        let field = kAXTextFieldRole as String
        let area = kAXTextAreaRole as String
        XCTAssertFalse(Reader.mayReadText(subroleRead: .success, subrole: kAXSecureTextFieldSubrole as String, role: field))
        // An app that does not say whether the field is a password field gets no text read.
        XCTAssertFalse(Reader.mayReadText(subroleRead: .cannotComplete, subrole: nil, role: area))
        XCTAssertFalse(Reader.mayReadText(subroleRead: .failure, subrole: nil, role: area))
        XCTAssertFalse(Reader.mayReadText(subroleRead: .success, subrole: nil, role: area), "a subrole that is not text")
        XCTAssertTrue(Reader.mayReadText(subroleRead: .success, subrole: kAXSearchFieldSubrole as String, role: field))
        // Without a subrole only a text area is read: a home-made password field may have none.
        XCTAssertTrue(Reader.mayReadText(subroleRead: .noValue, subrole: nil, role: area))
        XCTAssertTrue(Reader.mayReadText(subroleRead: .attributeUnsupported, subrole: nil, role: area))
        XCTAssertFalse(Reader.mayReadText(subroleRead: .noValue, subrole: nil, role: field))
        XCTAssertFalse(Reader.mayReadText(subroleRead: .attributeUnsupported, subrole: nil, role: nil))
    }

    func testFieldTypesComeFromTheAppAndTheField() {
        XCTAssertEqual(SpeechifyContextReader.fieldType(bundleId: "com.apple.mail", role: nil, subrole: nil), "email")
        XCTAssertEqual(SpeechifyContextReader.fieldType(bundleId: "com.tinyspeck.slackmacgap", role: nil, subrole: nil), "chat")
        XCTAssertEqual(SpeechifyContextReader.fieldType(bundleId: "com.jetbrains.intellij", role: nil, subrole: nil), "code")
        XCTAssertEqual(SpeechifyContextReader.fieldType(bundleId: "com.apple.Safari", role: "AXTextField", subrole: "AXSearchField"), "search")
        XCTAssertNil(SpeechifyContextReader.fieldType(bundleId: "com.apple.Safari", role: "AXTextArea", subrole: nil))
    }

    // MARK: - Helpers

    private func makePlugin(
        sockets: [FakeSpeechifySocket],
        defaults: [String: Any] = [:],
        cursorContext: SpeechifyCursorContext = SpeechifyCursorContext()
    ) throws -> (SpeechifyPlugin, RequestRecorder) {
        let queue = SocketQueue(sockets)
        let requests = RequestRecorder()
        let plugin = SpeechifyPlugin(
            socketFactory: { request in
                requests.append(request)
                return queue.next()
            },
            cursorContextReader: { cursorContext },
            retryDelays: [.zero, .zero]
        )
        plugin.activate(host: try PluginTestHostServices(defaults: defaults, secrets: ["api-key": "speechify-key"]))
        return (plugin, requests)
    }

    private static func audio(seconds: Int) -> AudioData {
        // Quiet and loud stretches, so long recordings have places to cut.
        let samples = (0..<(seconds * 16_000)).map { index in
            (index / 16_000) % 10 == 9 ? Float(0) : Float(0.2)
        }
        return AudioData(samples: samples, wavData: Data(), duration: TimeInterval(seconds))
    }

    private static func query(of request: URLRequest) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }
}

/// Plays Speechify's dictation WebSocket: `dictation.started` on open (or an
/// error or refusal instead), a partial after the first audio, and
/// `dictation.done` after `input.close`.
private final class FakeSpeechifySocket: SpeechifyDictationSocket, @unchecked Sendable {
    private struct State {
        var texts: [String] = []
        var frameSampleCounts: [Int] = []
        var isClosed = false
        var sentPartial = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let text: String
    private let transcript: String
    private let partial: String?
    private let refusal: SpeechifyUpgradeRefusal?
    private let endsEarly: String?
    private let stream: AsyncThrowingStream<String, Error>
    private let continuation: AsyncThrowingStream<String, Error>.Continuation

    init(
        text: String = "",
        transcript: String? = nil,
        partial: String? = nil,
        startError: (code: String, message: String)? = nil,
        endsEarly: String? = nil,
        refusal: SpeechifyUpgradeRefusal? = nil
    ) {
        self.text = text
        self.transcript = transcript ?? text
        self.partial = partial
        self.refusal = refusal
        self.endsEarly = endsEarly
        (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        if let refusal {
            continuation.finish(throwing: refusal)
        } else if let startError {
            continuation.yield(Self.json(["type": "dictation.error", "error": ["code": startError.code, "message": startError.message]]))
            continuation.finish()
        } else {
            continuation.yield(Self.json(["type": "dictation.started", "request_id": "req_1", "model": "homer-1.0"]))
        }
    }

    var texts: [String] { state.withLock { $0.texts } }
    var frameSampleCounts: [Int] { state.withLock { $0.frameSampleCounts } }
    var sampleCount: Int { frameSampleCounts.reduce(0, +) }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    func send(text: String) async throws {
        if let refusal { throw refusal }
        state.withLock { $0.texts.append(text) }
        if text.contains("input.close") {
            continuation.yield(Self.done(reason: "closed", text: self.text, transcript: transcript))
            continuation.finish()
        }
    }

    func send(data: Data) async throws {
        if let refusal { throw refusal }
        let isFirst = state.withLock { state -> Bool in
            state.frameSampleCounts.append(data.count / 2)
            defer { state.sentPartial = true }
            return !state.sentPartial
        }
        guard isFirst else { return }
        if let endsEarly {
            continuation.yield(Self.done(reason: endsEarly, text: "", transcript: ""))
            continuation.finish()
        } else if let partial {
            continuation.yield(Self.json(["type": "dictation.partial", "text": partial, "chunks": []]))
        }
    }

    func receive() async throws -> String {
        var iterator = stream.makeAsyncIterator()
        guard let message = try await iterator.next() else { throw URLError(.cancelled) }
        return message
    }

    func close() {
        state.withLock { $0.isClosed = true }
        continuation.finish()
    }

    private static func done(reason: String, text: String, transcript: String) -> String {
        json(["type": "dictation.done", "reason": reason, "text": text, "transcript": transcript, "audio_duration_ms": 1_000, "request_id": "req_1"])
    }

    private static func json(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
}

private final class SocketQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [FakeSpeechifySocket]

    init(_ sockets: [FakeSpeechifySocket]) {
        self.sockets = sockets
    }

    func next() -> FakeSpeechifySocket {
        lock.withLock { sockets.removeFirst() }
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] { lock.withLock { storage } }

    func append(_ value: String) {
        lock.withLock { storage.append(value) }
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
