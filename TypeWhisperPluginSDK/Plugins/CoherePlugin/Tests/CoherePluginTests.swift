import XCTest
import TypeWhisperPluginSDK
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import CoherePlugin

final class CoherePluginTests: XCTestCase {
    private static let languages = [
        "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl",
        "pl", "pt", "vi", "zh",
    ]

    override func tearDown() {
        PluginHTTPClientTestHarness.reset()
        super.tearDown()
    }

    // MARK: - Models

    func testCatalogListsTranscribe2FirstAndDefaultsToIt() {
        XCTAssertEqual(
            CohereModelCatalog.all.map(\.id),
            ["cohere-transcribe-2.0", "cohere-transcribe-2.0-nano", "cohere-transcribe-03-2026"]
        )
        XCTAssertEqual(CohereModelCatalog.defaultModel, CohereModelCatalog.transcribe2)
        XCTAssertEqual(CohereModelCatalog.resolve(nil), CohereModelCatalog.transcribe2)
        XCTAssertEqual(CohereModelCatalog.resolve("retired-model"), CohereModelCatalog.transcribe2)
        XCTAssertEqual(CohereModelCatalog.resolve("cohere-transcribe-03-2026"), CohereModelCatalog.transcribe032026)
    }

    func testActivationKeepsASavedModelAndMovesOthersToTranscribe2() throws {
        let cases: [(saved: String?, expected: String)] = [
            (nil, "cohere-transcribe-2.0"),
            ("cohere-transcribe-2.0-nano", "cohere-transcribe-2.0-nano"),
            ("cohere-transcribe-03-2026", "cohere-transcribe-03-2026"),
            ("retired-model", "cohere-transcribe-2.0"),
        ]
        for (saved, expected) in cases {
            let host = try PluginTestHostServices(defaults: saved.map { ["selectedModel": $0] } ?? [:])
            let plugin = CoherePlugin()
            plugin.activate(host: host)

            XCTAssertEqual(plugin.selectedModelId, expected, saved ?? "nil")
            XCTAssertEqual(plugin.transcriptionModels.map(\.id), CohereModelCatalog.all.map(\.id))
        }
    }

    func testSelectModelPersistsAndNotifiesOnlyWhenLanguageDetectionChanges() throws {
        let host = try PluginTestHostServices()
        let plugin = CoherePlugin()
        plugin.activate(host: host)

        plugin.selectModel("cohere-transcribe-2.0-nano")
        XCTAssertEqual(plugin.selectedModelId, "cohere-transcribe-2.0-nano")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "cohere-transcribe-2.0-nano")
        XCTAssertEqual(host.capabilitiesChangedCount, 0)

        plugin.selectModel("cohere-transcribe-03-2026")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "cohere-transcribe-03-2026")
        XCTAssertEqual(host.capabilitiesChangedCount, 1)

        plugin.selectModel("retired-model")
        XCTAssertEqual(plugin.selectedModelId, "cohere-transcribe-2.0")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "cohere-transcribe-2.0")
        XCTAssertEqual(host.capabilitiesChangedCount, 2)
    }

    func testOnly03_2026LetsTheHostPickTheLanguage() throws {
        let host = try PluginTestHostServices()
        let plugin = CoherePlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.languagesForHostDetection, [])
        plugin.selectModel("cohere-transcribe-2.0-nano")
        XCTAssertEqual(plugin.languagesForHostDetection, [])
        plugin.selectModel("cohere-transcribe-03-2026")
        XCTAssertEqual(plugin.languagesForHostDetection, Self.languages)
        XCTAssertEqual(plugin.supportedLanguages, Self.languages)
    }

    func testRequestLanguageSendsAutoOnlyToModelsThatDetectTheLanguage() {
        let transcribe2 = CohereModelCatalog.transcribe2
        let legacy = CohereModelCatalog.transcribe032026

        XCTAssertEqual(CoherePlugin.requestLanguage(for: "de-DE", model: transcribe2), "de")
        XCTAssertEqual(CoherePlugin.requestLanguage(for: "cmn-Hans-CN", model: transcribe2), "zh")
        XCTAssertEqual(CoherePlugin.requestLanguage(for: nil, model: transcribe2), "auto")
        XCTAssertEqual(CoherePlugin.requestLanguage(for: "auto", model: CohereModelCatalog.transcribe2Nano), "auto")
        XCTAssertEqual(CoherePlugin.requestLanguage(for: "ru", model: transcribe2), "auto")

        XCTAssertEqual(CoherePlugin.requestLanguage(for: "fr", model: legacy), "fr")
        XCTAssertNil(CoherePlugin.requestLanguage(for: nil, model: legacy))
        XCTAssertNil(CoherePlugin.requestLanguage(for: "auto", model: legacy))
        XCTAssertNil(CoherePlugin.requestLanguage(for: "ru", model: legacy))
    }

    // MARK: - Requests

    func testTranscribe2WithoutLanguageSendsAutoAndReportsNoLanguage() async throws {
        let (plugin, store) = try Self.makePlugin(response: #"{"text":"Hallo Welt"}"#)

        let result = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)

        XCTAssertEqual(result.text, "Hallo Welt")
        XCTAssertNil(result.detectedLanguage)
        let body = try Self.requestBody(store)
        XCTAssertTrue(body.contains(Self.field("model", "cohere-transcribe-2.0")))
        XCTAssertTrue(body.contains(Self.field("language", "auto")))
        XCTAssertTrue(body.contains(Self.field("transcript_mode", "clean")))
        XCTAssertFalse(body.contains("response_format"))
    }

    func testWordTimestampsAreRequestedAndReportedWhenTheHostCollectsThem() async throws {
        let (plugin, store) = try Self.makePlugin(response: """
            {"duration":"1.0","language":"de","text":"Hallo Welt","segments":[],
             "words":[{"word":"Hallo","start":0,"end":0.4},{"word":"Welt","start":0.45,"end":0.9}]}
            """)
        let collector = PluginWordTimingCollector()

        let result = try await PluginWordTimings.$collector.withValue(collector) {
            try await plugin.transcribe(audio: Self.audio(), language: "de", translate: false, prompt: nil)
        }

        XCTAssertEqual(result.text, "Hallo Welt")
        XCTAssertEqual(result.detectedLanguage, "de")
        XCTAssertEqual(collector.words, [
            PluginWordTiming(text: "Hallo", start: 0, end: 0.4),
            PluginWordTiming(text: "Welt", start: 0.45, end: 0.9),
        ])
        let body = try Self.requestBody(store)
        XCTAssertTrue(body.contains(Self.field("language", "de")))
        XCTAssertTrue(body.contains(Self.field("transcript_mode", "clean")))
        XCTAssertTrue(body.contains(Self.field("response_format", "verbose_json")))
        XCTAssertTrue(body.contains(Self.field("timestamp_granularities[]", "word")))
    }

    func test03_2026NeverAsksForWordTimestamps() async throws {
        let (plugin, store) = try Self.makePlugin(
            response: #"{"text":"Bonjour"}"#,
            selectedModel: "cohere-transcribe-03-2026"
        )

        let result = try await PluginWordTimings.$collector.withValue(PluginWordTimingCollector()) {
            try await plugin.transcribe(audio: Self.audio(), language: "fr", translate: false, prompt: nil)
        }

        XCTAssertEqual(result.text, "Bonjour")
        let body = try Self.requestBody(store)
        XCTAssertTrue(body.contains(Self.field("model", "cohere-transcribe-03-2026")))
        XCTAssertFalse(body.contains("transcript_mode"))
        XCTAssertFalse(body.contains("response_format"))
        XCTAssertFalse(body.contains("timestamp_granularities"))
    }

    func test03_2026WithoutLanguageFailsBeforeSendingAnything() async throws {
        let (plugin, store) = try Self.makePlugin(
            response: #"{"text":"Hello"}"#,
            selectedModel: "cohere-transcribe-03-2026"
        )

        do {
            _ = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)
            XCTFail("Expected explicitLanguageRequired")
        } catch CoherePluginError.explicitLanguageRequired(let languages) {
            XCTAssertEqual(languages, Self.languages)
        }
        XCTAssertTrue(store.sessions.flatMap(\.requestedRequests).isEmpty)
    }

    func testParseResponseSkipsIncompleteWords() throws {
        let data = Data(#"{"text":"a b","words":[{"word":"a","start":1,"end":2},{"word":"b","start":2.5}]}"#.utf8)
        let parsed = try XCTUnwrap(CoherePlugin.parseResponse(data))

        XCTAssertEqual(parsed.text, "a b")
        XCTAssertEqual(parsed.words, [PluginWordTiming(text: "a", start: 1, end: 2)])
        XCTAssertNil(CoherePlugin.parseResponse(Data(#"{"words":[]}"#.utf8)))
    }

    // MARK: - Helpers

    private static func makePlugin(
        response: String,
        selectedModel: String? = nil
    ) throws -> (CoherePlugin, PluginHTTPClientSessionStore) {
        var defaults: [String: Any] = [:]
        if let selectedModel {
            defaults["selectedModel"] = selectedModel
        }
        let host = try PluginTestHostServices(defaults: defaults, secrets: ["api-key": "cohere-key"])
        let plugin = CoherePlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        let url = "https://api.cohere.com/v2/audio/transcriptions"
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(response.utf8),
                    HTTPURLResponse(url: URL(string: url)!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                ),
            ])
        }
        return (plugin, store)
    }

    private static func audio() -> AudioData {
        let samples = [Float](repeating: 0.1, count: 16_000)
        return AudioData(samples: samples, wavData: PluginWavEncoder.encode(samples), duration: 1.0)
    }

    private static func requestBody(_ store: PluginHTTPClientSessionStore) throws -> String {
        let requests = store.sessions.flatMap(\.requestedRequests)
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.cohere.com/v2/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer cohere-key")
        return String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
    }

    private static func field(_ name: String, _ value: String) -> String {
        "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
    }
}
