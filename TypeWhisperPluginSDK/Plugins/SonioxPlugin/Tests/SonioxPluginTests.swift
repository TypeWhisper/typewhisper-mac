import Foundation
import Network
import os
import XCTest
import TypeWhisperPluginSDK
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import SonioxPlugin

final class SonioxPluginTests: XCTestCase {
    override func tearDown() {
        PluginHTTPClientTestHarness.reset()
        super.tearDown()
    }

    func testDefaultRealtimeModelUsesRTV6AndPersistsSelection() throws {
        let host = try PluginTestHostServices()
        let plugin = SonioxPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "stt-rt-v6")
        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["stt-rt-v6"])
        XCTAssertGreaterThan(plugin.transcriptionModels[0].languageCount, 1)
        XCTAssertEqual(plugin.transcriptionModels[0].sizeDescription, "Cloud")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "automatic")
    }

    func testRetiredRealtimeModelsMigrateToAutomaticRTV6() throws {
        for retired in ["stt-rt-v4", "stt-rt-v5"] {
            let host = try PluginTestHostServices(defaults: ["selectedModel": retired])
            let plugin = SonioxPlugin()

            plugin.activate(host: host)

            XCTAssertEqual(plugin.selectedModelId, "stt-rt-v6", retired)
            XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "automatic", retired)
        }
    }

    func testFetchedRealtimeModelsDriveAutomaticLatestSelection() throws {
        let models = [
            SonioxFetchedModel(
                id: "stt-rt-v5",
                aliasedModelId: nil,
                name: "STT RT v5",
                transcriptionMode: "real_time",
                languages: [
                    SonioxFetchedLanguage(code: "de", name: "German"),
                    SonioxFetchedLanguage(code: "uk", name: "Ukrainian"),
                ]
            ),
            SonioxFetchedModel(
                id: "stt-rt-v6",
                aliasedModelId: nil,
                name: "STT RT v6",
                transcriptionMode: "real_time",
                languages: [
                    SonioxFetchedLanguage(code: "de", name: "German"),
                    SonioxFetchedLanguage(code: "uk", name: "Ukrainian"),
                    SonioxFetchedLanguage(code: "ja", name: "Japanese"),
                ]
            ),
            SonioxFetchedModel(
                id: "stt-async-v6",
                aliasedModelId: nil,
                name: "STT Async v6",
                transcriptionMode: "async",
                languages: []
            ),
        ]
        let data = try JSONEncoder().encode(models)
        let host = try PluginTestHostServices(defaults: ["fetchedModels": data])
        let plugin = SonioxPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "stt-rt-v6")
        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["stt-rt-v5", "stt-rt-v6"])
        XCTAssertEqual(plugin.transcriptionModels.map(\.languageCount), [2, 3])
    }

    func testModelListSavedBeforeV6RefreshesInBackgroundOnActivation() async throws {
        let cached = [
            SonioxFetchedModel(id: "stt-rt-v5", aliasedModelId: nil, name: "STT RT v5", transcriptionMode: "real_time", languages: []),
            SonioxFetchedModel(id: "stt-async-v5", aliasedModelId: nil, name: "STT Async v5", transcriptionMode: "async", languages: []),
        ]
        let host = try PluginTestHostServices(
            defaults: ["fetchedModels": try JSONEncoder().encode(cached)],
            secrets: ["api-key": "soniox-key"]
        )
        let store = PluginHTTPClientSessionStore()
        let listing = #"{"models":[{"id":"stt-rt-v5","transcription_mode":"real_time","languages":[]},{"id":"stt-rt-v6","transcription_mode":"real_time","languages":[]},{"id":"stt-async-v6","transcription_mode":"async","languages":[]}]}"#
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(Data(listing.utf8), Self.httpResponse(url: "https://api.soniox.com/v1/models", statusCode: 200)),
            ])
        }
        let plugin = SonioxPlugin()

        plugin.activate(host: host)
        XCTAssertEqual(plugin.selectedModelId, "stt-rt-v5")
        await plugin.modelCatalogRefreshTask?.value

        XCTAssertEqual(plugin.selectedModelId, "stt-rt-v6")
        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.soniox.com/v1/models")
        let saved = try XCTUnwrap(host.userDefault(forKey: "fetchedModels") as? Data)
        XCTAssertEqual(try JSONDecoder().decode([SonioxFetchedModel].self, from: saved).map(\.id), ["stt-rt-v5", "stt-async-v6", "stt-rt-v6"])
    }

    func testCurrentOrMissingModelListDoesNotRefreshOnActivation() throws {
        let current = [
            SonioxFetchedModel(id: "stt-rt-v6", aliasedModelId: nil, name: nil, transcriptionMode: "real_time", languages: []),
        ]
        for defaults in [["fetchedModels": try JSONEncoder().encode(current)], [:]] as [[String: Any]] {
            let host = try PluginTestHostServices(defaults: defaults, secrets: ["api-key": "soniox-key"])
            let plugin = SonioxPlugin()

            plugin.activate(host: host)

            XCTAssertNil(plugin.modelCatalogRefreshTask)
        }
        XCTAssertFalse(SonioxPlugin.modelCatalogPredatesDefaultModel([]))
        XCTAssertTrue(SonioxPlugin.modelCatalogPredatesDefaultModel([
            SonioxFetchedModel(id: "stt-rt-preview", aliasedModelId: "stt-rt-v5", name: nil, transcriptionMode: "real_time", languages: []),
            SonioxFetchedModel(id: "stt-rt-v5", aliasedModelId: nil, name: nil, transcriptionMode: "real_time", languages: []),
        ]))
        XCTAssertTrue(SonioxPlugin.modelCatalogPredatesDefaultModel([
            SonioxFetchedModel(id: "stt-rt-v6", aliasedModelId: nil, name: nil, transcriptionMode: "real_time", languages: []),
            SonioxFetchedModel(id: "stt-async-v5", aliasedModelId: nil, name: nil, transcriptionMode: "async", languages: []),
        ]))
        XCTAssertFalse(SonioxPlugin.modelCatalogPredatesDefaultModel([
            SonioxFetchedModel(id: "stt-rt-preview", aliasedModelId: "stt-rt-v6", name: nil, transcriptionMode: "real_time", languages: []),
        ]))
        // Automatic picks stt-rt-v5 here, so the list still needs a refresh.
        XCTAssertTrue(SonioxPlugin.modelCatalogPredatesDefaultModel([
            SonioxFetchedModel(id: "stt-rt-preview", aliasedModelId: "stt-rt-v6", name: nil, transcriptionMode: "real_time", languages: []),
            SonioxFetchedModel(id: "stt-rt-v5", aliasedModelId: nil, name: nil, transcriptionMode: "real_time", languages: []),
        ]))
    }

    @MainActor
    func testModelListRefreshFinishingAfterDeactivationIsDropped() async throws {
        let cached = [
            SonioxFetchedModel(id: "stt-rt-v5", aliasedModelId: nil, name: nil, transcriptionMode: "real_time", languages: []),
        ]
        let host = try PluginTestHostServices(
            defaults: ["fetchedModels": try JSONEncoder().encode(cached)],
            secrets: ["api-key": "soniox-key"]
        )
        let listing = #"{"models":[{"id":"stt-rt-v6","transcription_mode":"real_time","languages":[]}]}"#
        PluginHTTPClientTestHarness.configure { _ in
            PluginHTTPClientSessionStore().makeSession(outcomes: [
                .success(Data(listing.utf8), Self.httpResponse(url: "https://api.soniox.com/v1/models", statusCode: 200)),
            ])
        }
        let plugin = SonioxPlugin()

        plugin.activate(host: host)
        let refresh = try XCTUnwrap(plugin.modelCatalogRefreshTask)
        plugin.deactivate()
        await refresh.value

        XCTAssertEqual(plugin.selectedModelId, "stt-rt-v5")
        let saved = try XCTUnwrap(host.userDefault(forKey: "fetchedModels") as? Data)
        XCTAssertEqual(try JSONDecoder().decode([SonioxFetchedModel].self, from: saved).map(\.id), ["stt-rt-v5"])
    }

    func testDefaultRegionUsesUSAndPersistsSelection() throws {
        let host = try PluginTestHostServices()
        let plugin = SonioxPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(host.userDefault(forKey: "selectedRegion") as? String, "us")
    }

    func testInvalidStoredRegionMigratesToUS() throws {
        let host = try PluginTestHostServices(defaults: ["selectedRegion": "moon"])
        let plugin = SonioxPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(host.userDefault(forKey: "selectedRegion") as? String, "us")
    }

    func testSelectedRegionPersistsAcrossPluginActivation() async throws {
        let host = try PluginTestHostServices()
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        plugin.selectRegion("eu")

        XCTAssertEqual(host.userDefault(forKey: "selectedRegion") as? String, "eu")

        let restartedPlugin = SonioxPlugin()
        restartedPlugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data("{}".utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files", statusCode: 200)
                ),
            ])
        }

        let isValid = await restartedPlugin.validateApiKey("soniox-key")

        XCTAssertTrue(isValid)
        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.eu.soniox.com/v1/files")
    }

    func testSonioxPluginAdvertisesTTSProtocolAndDefaultVoice() throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "soniox-key"])
        let plugin = SonioxPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedVoiceId, "Maya")
        XCTAssertTrue(plugin.availableVoices.contains { $0.id == "Adrian" })
        XCTAssertTrue(plugin.authStatus(for: .tts).isAvailable)
    }

    func testSonioxPluginAdvertisesLiveLanguageHintTranscription() {
        let plugin: Any = SonioxPlugin()

        XCTAssertTrue(plugin is any LiveTranscriptionCapablePlugin)
        XCTAssertTrue(plugin is any LiveLanguageHintTranscriptionCapablePlugin)
    }

    func testCreateTranscriptionRequestUsesAsyncV6Model() throws {
        let request = try SonioxPlugin.makeCreateTranscriptionRequest(
            fileId: "file_123",
            language: "de",
            languageHints: ["en", "de"],
            translate: true,
            apiKey: "soniox-key",
            prompt: nil
        )

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://api.soniox.com/v1/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 30)

        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(body["file_id"] as? String, "file_123")
        XCTAssertEqual(body["model"] as? String, "stt-async-v6")
        XCTAssertEqual(body["language_hints"] as? [String], ["en", "de"])

        let translation = try XCTUnwrap(body["translation"] as? [String: Any])
        XCTAssertEqual(translation["type"] as? String, "one_way")
        XCTAssertEqual(translation["target_language"] as? String, "en")
    }

    func testCreateTranscriptionRequestUsesEURegionWhenSelected() throws {
        let request = try SonioxPlugin.makeCreateTranscriptionRequest(
            fileId: "file_123",
            language: "de",
            translate: false,
            apiKey: "soniox-key",
            prompt: nil,
            regionID: "eu"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.eu.soniox.com/v1/transcriptions")
    }

    func testCreateTranscriptionRequestAcceptsDynamicAsyncModel() throws {
        let request = try SonioxPlugin.makeCreateTranscriptionRequest(
            fileId: "file_123",
            language: "de",
            translate: false,
            apiKey: "soniox-key",
            prompt: nil,
            modelID: "stt-async-v6",
            regionID: "eu"
        )

        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(body["model"] as? String, "stt-async-v6")
    }

    func testRealtimeWebSocketRequestSendsAPIKeyInAuthorizationHeader() throws {
        let url = try XCTUnwrap(URL(string: SonioxRegion.europeanUnion.sttRealtimeWebSocketURL))
        let request = SonioxPlugin.makeRealtimeWebSocketRequest(url: url, apiKey: "soniox-key")

        XCTAssertEqual(request.url, url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
        XCTAssertNil(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol"))
    }

    func testLiveSessionAuthenticatesWithHeaderInsteadOfStartMessage() async throws {
        let receivedTexts = OSAllocatedUnfairLock<[String]>(initialState: [])
        let server = try LocalWebSocketServer { text, server in
            receivedTexts.withLock { $0.append(text) }
            if text.contains("finalize") {
                server.sendText(#"{"tokens":[{"text":"ok","is_final":true}],"finished":true}"#)
            }
        }
        defer { server.stop() }
        let port = try await server.start()

        let session = try await SonioxLiveTranscriptionSession.connect(
            apiKey: "test-key",
            region: .unitedStates,
            modelId: "stt-rt-v5",
            languageSelection: PluginLanguageSelection(requestedLanguage: "en"),
            translate: false,
            prompt: nil,
            onProgress: { _ in true },
            webSocketURLOverride: URL(string: "ws://127.0.0.1:\(port)")!
        )
        let result = try await session.finish()

        XCTAssertEqual(result.text, "ok")
        XCTAssertEqual(server.handshakeHeaderValue("Authorization"), "Bearer test-key")
        let startMessage = try XCTUnwrap(receivedTexts.withLock { $0.first })
        let startPayload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(startMessage.utf8)) as? [String: Any]
        )
        XCTAssertEqual(startPayload["model"] as? String, "stt-rt-v5")
        XCTAssertNil(startPayload["api_key"])
    }

    func testRealtimeConfigUsesRealtimeV6AndLanguageHints() throws {
        let payload = SonioxPlugin.makeRealtimeConfigPayload(
            modelID: "stt-rt-v6",
            language: "de",
            languageHints: ["en", "de"],
            translate: true,
            prompt: "TypeWhisper, Soniox"
        )

        XCTAssertNil(payload["api_key"])
        XCTAssertEqual(payload["model"] as? String, "stt-rt-v6")
        XCTAssertEqual(payload["audio_format"] as? String, "s16le")
        XCTAssertEqual(payload["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(payload["num_channels"] as? Int, 1)
        XCTAssertEqual(payload["enable_endpoint_detection"] as? Bool, true)
        XCTAssertEqual(payload["enable_language_identification"] as? Bool, true)
        XCTAssertEqual(payload["language_hints"] as? [String], ["en", "de"])

        let translation = try XCTUnwrap(payload["translation"] as? [String: Any])
        XCTAssertEqual(translation["type"] as? String, "one_way")
        XCTAssertEqual(translation["target_language"] as? String, "en")

        let context = try XCTUnwrap(payload["context"] as? [String: Any])
        XCTAssertEqual(context["terms"] as? [String], ["TypeWhisper", "Soniox"])
    }

    func testRealtimeConfigFallsBackToRequestedLanguageHint() {
        let payload = SonioxPlugin.makeRealtimeConfigPayload(
            language: "de",
            translate: false,
            prompt: nil
        )

        XCTAssertEqual(payload["model"] as? String, "stt-rt-v6")
        XCTAssertEqual(payload["language_hints"] as? [String], ["de"])
        XCTAssertNil(payload["translation"])
        XCTAssertNil(payload["context"])
    }

    func testRealtimeConfigSendsCustomContextTextAlongsideDictionaryTerms() throws {
        let payload = SonioxPlugin.makeRealtimeConfigPayload(
            language: "en",
            translate: false,
            prompt: "TypeWhisper",
            contextText: "  Cardiology consultation notes.\n"
        )

        let context = try XCTUnwrap(payload["context"] as? [String: Any])
        XCTAssertEqual(context["terms"] as? [String], ["TypeWhisper"])
        XCTAssertEqual(context["text"] as? String, "Cardiology consultation notes.")
    }

    func testRealtimeConfigSendsCustomContextTextWithoutDictionaryTerms() throws {
        let payload = SonioxPlugin.makeRealtimeConfigPayload(
            language: "en",
            translate: false,
            prompt: nil,
            contextText: "Cardiology consultation notes."
        )

        let context = try XCTUnwrap(payload["context"] as? [String: Any])
        XCTAssertNil(context["terms"])
        XCTAssertEqual(context["text"] as? String, "Cardiology consultation notes.")
    }

    func testRealtimeConfigOmitsBlankCustomContextText() {
        let payload = SonioxPlugin.makeRealtimeConfigPayload(
            language: "en",
            translate: false,
            prompt: nil,
            contextText: " \n "
        )

        XCTAssertNil(payload["context"])
    }

    func testCreateTranscriptionRequestSendsCustomContextText() throws {
        let request = try SonioxPlugin.makeCreateTranscriptionRequest(
            fileId: "file_123",
            language: "en",
            translate: false,
            apiKey: "soniox-key",
            prompt: nil,
            contextText: "Cardiology consultation notes."
        )

        let body = try Self.jsonBody(from: request)
        let context = try XCTUnwrap(body["context"] as? [String: Any])
        XCTAssertEqual(context["text"] as? String, "Cardiology consultation notes.")
    }

    func testTranscriptionContextPersistsAndShrinksDictionaryTermsBudget() throws {
        let host = try PluginTestHostServices()
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.transcriptionContext, "")
        XCTAssertEqual(plugin.dictionaryTermsBudget, DictionaryTermsBudget(maxTotalChars: 10_000))

        plugin.setTranscriptionContext(String(repeating: "a", count: 7_000))
        XCTAssertEqual(plugin.dictionaryTermsBudget, DictionaryTermsBudget(maxTotalChars: 4_000))

        let restartedPlugin = SonioxPlugin()
        restartedPlugin.activate(host: host)
        XCTAssertEqual(restartedPlugin.transcriptionContext.count, 7_000)
    }

    func testRealtimeConfigAcceptsNonEnglishLanguageHints() {
        let payload = SonioxPlugin.makeRealtimeConfigPayload(
            language: nil,
            languageHints: ["uk", "ja"],
            translate: false,
            prompt: nil
        )

        XCTAssertEqual(payload["language_hints"] as? [String], ["uk", "ja"])
        XCTAssertEqual(payload["enable_language_identification"] as? Bool, true)
    }

    func testTTSRequestUsesJapanRegionAndPCMOutput() throws {
        let request = try SonioxPlugin.makeTTSRequest(
            apiKey: "soniox-key",
            text: "Hello",
            voiceId: "Adrian",
            language: "de-DE",
            modelID: "tts-rt-v2",
            regionID: "jp"
        )

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://tts-rt.jp.soniox.com/tts")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 120)

        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(body["model"] as? String, "tts-rt-v2")
        XCTAssertEqual(body["language"] as? String, "de")
        XCTAssertEqual(body["voice"] as? String, "Adrian")
        XCTAssertEqual(body["audio_format"] as? String, "pcm_s16le")
        XCTAssertEqual(body["text"] as? String, "Hello")
        XCTAssertEqual(body["sample_rate"] as? Int, 24_000)
    }

    func testSourceProgressTranscriptionUsesAsyncV6RESTPathAndEmitsFinalProgress() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "soniox-key"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"status":"completed"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123", statusCode: 200)
                ),
                .success(
                    Data(#"{"text":"Async file transcript"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123/transcript", statusCode: 200)
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123", statusCode: 204)
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 404)
                ),
            ])
        }

        let progressRecorder = StringRecorder()
        let sourceProgressRecorder = SourceProgressRecorder()

        let result = try await plugin.transcribe(
            audio: AudioData(samples: [0], wavData: Data("wav".utf8), duration: 1),
            languageSelection: PluginLanguageSelection(languageHints: ["en", "de"]),
            translate: false,
            prompt: nil,
            onProgress: { text in
                progressRecorder.append(text)
                return true
            },
            onSourceProgress: { progress in
                sourceProgressRecorder.append(progress)
                return true
            }
        )

        XCTAssertEqual(result.text, "Async file transcript")
        XCTAssertEqual(progressRecorder.values, ["Async file transcript"])
        XCTAssertEqual(sourceProgressRecorder.count, 0)

        let session = try XCTUnwrap(store.sessions.first)
        XCTAssertEqual(
            session.requestedPaths,
            [
                "/v1/files",
                "/v1/transcriptions",
                "/v1/transcriptions/transcription_123",
                "/v1/transcriptions/transcription_123/transcript",
                "/v1/transcriptions/transcription_123",
                "/v1/files/file_123",
            ]
        )

        let deleteRequests = session.requestedRequests.suffix(2)
        XCTAssertEqual(deleteRequests.map(\.httpMethod), ["DELETE", "DELETE"])
        XCTAssertTrue(deleteRequests.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == "Bearer soniox-key"
                && $0.timeoutInterval == 10
        })

        let uploadRequest = try XCTUnwrap(session.requestedRequests.first { $0.url?.path == "/v1/files" })
        let uploadBody = String(decoding: try XCTUnwrap(uploadRequest.httpBody), as: UTF8.self)
        XCTAssertTrue(uploadBody.contains(#"filename="audio.m4a""#))
        XCTAssertTrue(uploadBody.contains("Content-Type: audio/mp4"))

        let createRequest = try XCTUnwrap(session.requestedRequests.first { $0.url?.path == "/v1/transcriptions" })
        let body = try Self.jsonBody(from: createRequest)
        XCTAssertEqual(body["model"] as? String, "stt-async-v6")
        XCTAssertEqual(body["language_hints"] as? [String], ["en", "de"])
    }

    func testSourceProgressTranscriptionRetriesUploadWithWavWhenM4ARejected() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "soniox-key"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"error":{"message":"could not process file - is it a valid media file?"}}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 400)
                ),
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"status":"completed"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123", statusCode: 200)
                ),
                .success(
                    Data(#"{"text":"WAV retry transcript"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123/transcript", statusCode: 200)
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123", statusCode: 204)
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 404)
                ),
            ])
        }

        let samples = [Float](repeating: 0.1, count: 16_000)
        let audio = AudioData(samples: samples, wavData: PluginWavEncoder.encode(samples), duration: 1.0)
        let result = try await plugin.transcribe(
            audio: audio,
            languageSelection: PluginLanguageSelection(languageHints: ["en", "de"]),
            translate: false,
            prompt: "TypeWhisper",
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )

        XCTAssertEqual(result.text, "WAV retry transcript")
        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/v1/files",
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_123",
            "/v1/transcriptions/transcription_123/transcript",
            "/v1/transcriptions/transcription_123",
            "/v1/files/file_123",
        ])

        let firstUploadBody = String(decoding: try XCTUnwrap(requests[0].httpBody), as: UTF8.self)
        XCTAssertTrue(firstUploadBody.contains(#"filename="audio.m4a""#))
        XCTAssertTrue(firstUploadBody.contains("Content-Type: audio/mp4"))

        let retryUploadBody = String(decoding: try XCTUnwrap(requests[1].httpBody), as: UTF8.self)
        XCTAssertTrue(retryUploadBody.contains(#"filename="audio.wav""#))
        XCTAssertTrue(retryUploadBody.contains("Content-Type: audio/wav"))

        let createBody = try Self.jsonBody(from: requests[2])
        XCTAssertEqual(createBody["file_id"] as? String, "file_123")
        XCTAssertEqual(createBody["model"] as? String, "stt-async-v6")
        XCTAssertEqual(createBody["language_hints"] as? [String], ["en", "de"])
        let context = try XCTUnwrap(createBody["context"] as? [String: Any])
        XCTAssertEqual(context["terms"] as? [String], ["TypeWhisper"])
    }

    func testSourceProgressTranscriptionRetriesCompleteTransactionWithWavWhenM4AJobFails() async throws {
        let models = [
            SonioxFetchedModel(
                id: "stt-async-v6",
                aliasedModelId: nil,
                name: "STT Async v6",
                transcriptionMode: "async",
                languages: []
            ),
        ]
        let host = try PluginTestHostServices(
            defaults: [
                "selectedRegion": "eu",
                "fetchedModels": try JSONEncoder().encode(models),
            ],
            secrets: ["api-key": "soniox-key"]
        )
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_m4a"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_m4a"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(
                        #"{"status":"failed","error_type":"invalid_audio_file","error_message":"M4A rejected"}"#.utf8
                    ),
                    Self.httpResponse(
                        url: "https://api.eu.soniox.com/v1/transcriptions/transcription_m4a",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.eu.soniox.com/v1/transcriptions/transcription_m4a",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files/file_m4a", statusCode: 404)
                ),
                .success(
                    Data(#"{"id":"file_wav"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_wav"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"status":"completed"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.eu.soniox.com/v1/transcriptions/transcription_wav",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(#"{"text":"WAV transaction transcript"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.eu.soniox.com/v1/transcriptions/transcription_wav/transcript",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.eu.soniox.com/v1/transcriptions/transcription_wav",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files/file_wav", statusCode: 404)
                ),
            ])
        }

        let samples = [Float](repeating: 0.1, count: 16_000)
        let audio = AudioData(samples: samples, wavData: PluginWavEncoder.encode(samples), duration: 1.0)
        let result = try await plugin.transcribe(
            audio: audio,
            languageSelection: PluginLanguageSelection(
                requestedLanguage: "de",
                languageHints: ["de", "en"]
            ),
            translate: true,
            prompt: "TypeWhisper",
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )

        XCTAssertEqual(result.text, "WAV transaction transcript")
        XCTAssertEqual(result.detectedLanguage, "de")

        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_m4a",
            "/v1/transcriptions/transcription_m4a",
            "/v1/files/file_m4a",
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_wav",
            "/v1/transcriptions/transcription_wav/transcript",
            "/v1/transcriptions/transcription_wav",
            "/v1/files/file_wav",
        ])
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "api.eu.soniox.com" })

        let firstUploadBody = String(decoding: try XCTUnwrap(requests[0].httpBody), as: UTF8.self)
        XCTAssertTrue(firstUploadBody.contains(#"filename="audio.m4a""#))
        XCTAssertTrue(firstUploadBody.contains("Content-Type: audio/mp4"))

        let retryUploadBody = String(decoding: try XCTUnwrap(requests[5].httpBody), as: UTF8.self)
        XCTAssertTrue(retryUploadBody.contains(#"filename="audio.wav""#))
        XCTAssertTrue(retryUploadBody.contains("Content-Type: audio/wav"))

        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
        XCTAssertEqual(requests[6].value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")

        var firstCreateBody = try Self.jsonBody(from: requests[1])
        var retryCreateBody = try Self.jsonBody(from: requests[6])
        XCTAssertEqual(firstCreateBody.removeValue(forKey: "file_id") as? String, "file_m4a")
        XCTAssertEqual(retryCreateBody.removeValue(forKey: "file_id") as? String, "file_wav")
        XCTAssertTrue(NSDictionary(dictionary: firstCreateBody).isEqual(to: retryCreateBody))

        XCTAssertEqual(firstCreateBody["model"] as? String, "stt-async-v6")
        XCTAssertEqual(firstCreateBody["language_hints"] as? [String], ["de", "en"])
        let context = try XCTUnwrap(firstCreateBody["context"] as? [String: Any])
        XCTAssertEqual(context["terms"] as? [String], ["TypeWhisper"])
        let translation = try XCTUnwrap(firstCreateBody["translation"] as? [String: Any])
        XCTAssertEqual(translation["type"] as? String, "one_way")
        XCTAssertEqual(translation["target_language"] as? String, "en")
    }

    func testSourceProgressTranscriptionDoesNotRetryOtherAsyncJobFailures() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "soniox-key"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_m4a"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_m4a"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(
                        #"{"status":"error","error_type":"organization_monthly_budget_exhausted","error_message":"Monthly budget exhausted"}"#.utf8
                    ),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_m4a",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(#"{"message":"cleanup failed"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_m4a",
                        statusCode: 500
                    )
                ),
                .failure(URLError(.cannotConnectToHost)),
            ])
        }

        do {
            _ = try await plugin.transcribe(
                audio: AudioData(samples: [0], wavData: Data("wav".utf8), duration: 1),
                languageSelection: PluginLanguageSelection(languageHints: ["en"]),
                translate: false,
                prompt: nil,
                onProgress: { _ in true },
                onSourceProgress: { _ in true }
            )
            XCTFail("Expected the Soniox job failure")
        } catch {
            XCTAssertEqual(
                (error as? PluginTranscriptionError)?.localizedDescription,
                "API error: Monthly budget exhausted"
            )
        }

        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_m4a",
            "/v1/transcriptions/transcription_m4a",
            "/v1/files/file_m4a",
        ])
        let uploadBody = String(decoding: try XCTUnwrap(requests[0].httpBody), as: UTF8.self)
        XCTAssertTrue(uploadBody.contains(#"filename="audio.m4a""#))
    }

    func testSourceProgressTranscriptionSurfacesWavJobFailureWithoutThirdAttempt() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "soniox-key"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_m4a"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_m4a"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(
                        #"{"status":"failed","error_type":"invalid_audio_file","error_message":"M4A rejected"}"#.utf8
                    ),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_m4a",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_m4a",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_m4a", statusCode: 404)
                ),
                .success(
                    Data(#"{"id":"file_wav"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_wav"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(
                        #"{"status":"failed","error_type":"invalid_audio_file","error_message":"WAV rejected too"}"#.utf8
                    ),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_wav",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_wav",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_wav", statusCode: 404)
                ),
            ])
        }

        let samples = [Float](repeating: 0.1, count: 16_000)
        do {
            _ = try await plugin.transcribe(
                audio: AudioData(
                    samples: samples,
                    wavData: PluginWavEncoder.encode(samples),
                    duration: 1.0
                ),
                languageSelection: PluginLanguageSelection(languageHints: ["en"]),
                translate: false,
                prompt: nil,
                onProgress: { _ in true },
                onSourceProgress: { _ in true }
            )
            XCTFail("Expected the WAV job failure")
        } catch {
            XCTAssertEqual(
                (error as? PluginTranscriptionError)?.localizedDescription,
                "API error: WAV rejected too"
            )
        }

        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_m4a",
            "/v1/transcriptions/transcription_m4a",
            "/v1/files/file_m4a",
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_wav",
            "/v1/transcriptions/transcription_wav",
            "/v1/files/file_wav",
        ])
        let retryUploadBody = String(decoding: try XCTUnwrap(requests[5].httpBody), as: UTF8.self)
        XCTAssertTrue(retryUploadBody.contains(#"filename="audio.wav""#))
        XCTAssertTrue(retryUploadBody.contains("Content-Type: audio/wav"))
    }

    func testUpload429SurfacesSonioxQuotaMessage() async throws {
        let plugin = try configuredPlugin()
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"error_type":"limit_exceeded","message":"Total file count limit exceeded. Please delete some files."}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 429)
                ),
            ])
        }

        do {
            _ = try await transcribeREST(using: plugin)
            XCTFail("Expected the Soniox quota error")
        } catch {
            XCTAssertEqual(
                (error as? PluginTranscriptionError)?.localizedDescription,
                "API error: Total file count limit exceeded. Please delete some files."
            )
        }

        XCTAssertEqual(store.sessions.first?.requestedPaths, ["/v1/files"])
    }

    func testCreateTranscription429SurfacesMessageAndDeletesUploadedFile() async throws {
        let plugin = try configuredPlugin()
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"error_type":"limit_exceeded","error_message":"Total transcription count exceeded."}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 429)
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 204)
                ),
            ])
        }

        do {
            _ = try await transcribeREST(using: plugin)
            XCTFail("Expected the Soniox quota error")
        } catch {
            XCTAssertEqual(
                (error as? PluginTranscriptionError)?.localizedDescription,
                "API error: Total transcription count exceeded."
            )
        }

        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/v1/files",
            "/v1/transcriptions",
            "/v1/files/file_123",
        ])
        XCTAssertEqual(requests.last?.httpMethod, "DELETE")
    }

    func testPolling429SurfacesNestedMessageAndCleansUpBothResources() async throws {
        let plugin = try configuredPlugin()
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"error_type":"limit_exceeded","error":{"message":"Async requests per minute exceeded."}}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 429
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 404)
                ),
            ])
        }

        do {
            _ = try await transcribeREST(using: plugin)
            XCTFail("Expected the Soniox quota error")
        } catch {
            XCTAssertEqual(
                (error as? PluginTranscriptionError)?.localizedDescription,
                "API error: Async requests per minute exceeded."
            )
        }

        XCTAssertEqual(store.sessions.first?.requestedPaths, [
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_123",
            "/v1/transcriptions/transcription_123",
            "/v1/files/file_123",
        ])
    }

    func testTranscriptFetch429SurfacesMessageAndCleansUpBothResources() async throws {
        let plugin = try configuredPlugin()
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"status":"completed"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(#"{"message":"Transcript retrieval quota exceeded."}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123/transcript",
                        statusCode: 429
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 404)
                ),
            ])
        }

        do {
            _ = try await transcribeREST(using: plugin)
            XCTFail("Expected the Soniox quota error")
        } catch {
            XCTAssertEqual(
                (error as? PluginTranscriptionError)?.localizedDescription,
                "API error: Transcript retrieval quota exceeded."
            )
        }

        XCTAssertEqual(store.sessions.first?.requestedPaths.suffix(2), [
            "/v1/transcriptions/transcription_123",
            "/v1/files/file_123",
        ])
    }

    func testHTTP429UsesProviderMessageVariantsAndFallsBackWhenMissing() throws {
        let response = Self.httpResponse(url: "https://tts-rt.soniox.com/tts", statusCode: 429)
        let variants = [
            (Data(#"{"message":"Message field"}"#.utf8), "API error: Message field"),
            (
                Data(#"{"message":"Primary message","error_message":"Secondary message"}"#.utf8),
                "API error: Primary message"
            ),
            (Data(#"{"error_message":"Error message field"}"#.utf8), "API error: Error message field"),
            (Data(#"{"error":{"message":"Nested message field"}}"#.utf8), "API error: Nested message field"),
        ]

        for (data, expectedDescription) in variants {
            XCTAssertThrowsError(try SonioxPlugin.validateHTTPResponse(data: data, response: response)) { error in
                XCTAssertEqual((error as? PluginTranscriptionError)?.localizedDescription, expectedDescription)
            }
        }

        for data in [Data(), Data("not-json".utf8), Data(#"{"message":"   "}"#.utf8)] {
            XCTAssertThrowsError(try SonioxPlugin.validateHTTPResponse(data: data, response: response)) { error in
                XCTAssertEqual(
                    (error as? PluginTranscriptionError)?.localizedDescription,
                    "Rate limit or quota exceeded. Check your provider's usage limits and credit balance, or wait and try again."
                )
            }
        }
    }

    func testCleanupFailuresDoNotReplaceSuccessfulTranscript() async throws {
        let plugin = try configuredPlugin()
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"status":"completed"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(#"{"text":"Cleanup-independent transcript"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123/transcript",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 500
                    )
                ),
                .failure(URLError(.cannotConnectToHost)),
            ])
        }

        let result = try await transcribeREST(using: plugin)

        XCTAssertEqual(result.text, "Cleanup-independent transcript")
        XCTAssertEqual(store.sessions.first?.requestedPaths.suffix(2), [
            "/v1/transcriptions/transcription_123",
            "/v1/files/file_123",
        ])
    }

    func testCleanupRetriesTranscriptionDeletionAfterProcessingEnds() async throws {
        let plugin = try configuredPlugin()
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"status":"completed"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(#"{"text":"Retry cleanup transcript"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123/transcript",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 409
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 204)
                ),
                .success(
                    Data(#"{"status":"error"}"#.utf8),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 200
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 204
                    )
                ),
            ])
        }

        let result = try await transcribeREST(using: plugin)

        XCTAssertEqual(result.text, "Retry cleanup transcript")
        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        let cleanupRequests = requests.suffix(4)
        XCTAssertEqual(cleanupRequests.map(\.httpMethod), ["DELETE", "DELETE", "GET", "DELETE"])
        XCTAssertEqual(cleanupRequests.map { $0.url?.path }, [
            "/v1/transcriptions/transcription_123",
            "/v1/files/file_123",
            "/v1/transcriptions/transcription_123",
            "/v1/transcriptions/transcription_123",
        ])
    }

    func testCancellationStillCleansUpCreatedResources() async throws {
        let plugin = try configuredPlugin()
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 404)
                ),
            ])
        }

        let task = Task {
            try await plugin.transcribe(
                audio: AudioData(samples: [0], wavData: Data("wav".utf8), duration: 1),
                languageSelection: PluginLanguageSelection(languageHints: ["en"]),
                translate: false,
                prompt: nil,
                onProgress: { _ in true },
                onSourceProgress: { _ in true }
            )
        }

        for _ in 0..<200 {
            if store.sessions.first?.requestedRequests.count == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.sessions.first?.requestedRequests.count, 2)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected. Cleanup is awaited before the cancellation escapes.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "POST", "DELETE", "DELETE"])
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_123",
            "/v1/files/file_123",
        ])
    }

    func testSourceProgressTranscriptionUsesSelectedRegionalRESTPath() async throws {
        let host = try PluginTestHostServices(
            defaults: ["selectedRegion": "eu"],
            secrets: ["api-key": "soniox-key"]
        )
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files", statusCode: 201)
                ),
                .success(
                    Data(#"{"id":"transcription_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/transcriptions", statusCode: 201)
                ),
                .success(
                    Data(#"{"status":"completed"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/transcriptions/transcription_123", statusCode: 200)
                ),
                .success(
                    Data(#"{"text":"EU transcript"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/transcriptions/transcription_123/transcript", statusCode: 200)
                ),
                .success(
                    Data(),
                    Self.httpResponse(
                        url: "https://api.eu.soniox.com/v1/transcriptions/transcription_123",
                        statusCode: 204
                    )
                ),
                .success(
                    Data(),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files/file_123", statusCode: 404)
                ),
            ])
        }

        let result = try await plugin.transcribe(
            audio: AudioData(samples: [0], wavData: Data("wav".utf8), duration: 1),
            languageSelection: PluginLanguageSelection(languageHints: ["en"]),
            translate: false,
            prompt: nil,
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )

        XCTAssertEqual(result.text, "EU transcript")
        let session = try XCTUnwrap(store.sessions.first)
        XCTAssertEqual(
            session.requestedRequests.map { $0.url?.absoluteString },
            [
                "https://api.eu.soniox.com/v1/files",
                "https://api.eu.soniox.com/v1/transcriptions",
                "https://api.eu.soniox.com/v1/transcriptions/transcription_123",
                "https://api.eu.soniox.com/v1/transcriptions/transcription_123/transcript",
                "https://api.eu.soniox.com/v1/transcriptions/transcription_123",
                "https://api.eu.soniox.com/v1/files/file_123",
            ]
        )
    }

    func testValidateAPIKeyUsesSelectedRegion() async throws {
        let host = try PluginTestHostServices(defaults: ["selectedRegion": "jp"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data("{}".utf8),
                    Self.httpResponse(url: "https://api.jp.soniox.com/v1/files", statusCode: 200)
                ),
            ])
        }

        let isValid = await plugin.validateApiKey("soniox-key")

        XCTAssertTrue(isValid)
        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.jp.soniox.com/v1/files")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
    }

    func testAPIKeyValidationRequestUsesEURegion() throws {
        let request = try SonioxPlugin.makeAPIKeyValidationRequest(
            apiKey: "soniox-key",
            regionID: "eu"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.eu.soniox.com/v1/files")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
        XCTAssertEqual(request.timeoutInterval, 10)
    }

    func testModelCatalogRequestsUseSelectedRegion() throws {
        let sttRequest = try SonioxPlugin.makeSTTModelsRequest(apiKey: "soniox-key", regionID: "eu")
        let ttsRequest = try SonioxPlugin.makeTTSModelsRequest(apiKey: "soniox-key", regionID: "jp")

        XCTAssertEqual(sttRequest.url?.absoluteString, "https://api.eu.soniox.com/v1/models")
        XCTAssertEqual(ttsRequest.url?.absoluteString, "https://api.jp.soniox.com/v1/tts-models")
        XCTAssertEqual(sttRequest.value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
        XCTAssertEqual(ttsRequest.value(forHTTPHeaderField: "Authorization"), "Bearer soniox-key")
    }

    func testParseTTSModelsExposesFetchedVoices() throws {
        let data = Data(
            #"""
            {
              "models": [
                {
                  "id": "tts-rt-v2",
                  "aliased_model_id": null,
                  "name": "TTS v2",
                  "languages": [{ "code": "de", "name": "German" }],
                  "voices": [{ "id": "NewVoice", "description": "Fresh", "gender": "female" }]
                }
              ]
            }
            """#.utf8
        )
        let host = try PluginTestHostServices(defaults: [
            "fetchedTTSModels": try JSONEncoder().encode(SonioxPlugin.parseTTSModelsResponse(data)),
        ])
        let plugin = SonioxPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.ttsModels.map(\.id), ["tts-rt-v2"])
        XCTAssertEqual(plugin.availableVoices.map(\.id), ["NewVoice"])
        XCTAssertEqual(plugin.selectedVoiceId, "NewVoice")
    }

    func testValidateAPIKeyReturnsFalseForUnauthorizedResponse() async throws {
        let host = try PluginTestHostServices(defaults: ["selectedRegion": "eu"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"error_type":"unauthenticated"}"#.utf8),
                    Self.httpResponse(url: "https://api.eu.soniox.com/v1/files", statusCode: 401)
                ),
            ])
        }

        let isValid = await plugin.validateApiKey("bad-key")

        XCTAssertFalse(isValid)
        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.eu.soniox.com/v1/files")
    }

    func testSourceProgressUsesFinalOriginalTokenTiming() {
        let progress = SonioxPlugin.sourceProgress(
            fromTokens: [
                ["text": "hello", "is_final": true, "end_ms": 1500],
                ["text": "hola", "is_final": true, "end_ms": 9000, "translation_status": "translation"],
                ["text": "draft", "is_final": false, "end_ms": 8000],
            ],
            totalDuration: 10
        )

        XCTAssertEqual(progress?.processedDuration, 1.5)
        XCTAssertEqual(progress?.totalDuration, 10)
        XCTAssertEqual(progress?.fractionCompleted, 0.15)
    }

    func testSourceProgressRequiresTimedFinalOriginalTokens() {
        XCTAssertNil(SonioxPlugin.sourceProgress(
            fromTokens: [
                ["text": "translated", "is_final": true, "end_ms": 2000, "translation_status": "translation"],
                ["text": "untimed", "is_final": true],
            ],
            totalDuration: 10
        ))

        let clampedProgress = SonioxPlugin.sourceProgress(
            fromTokens: [
                ["text": "late", "is_final": true, "end_ms": "12000"],
            ],
            totalDuration: 10
        )
        XCTAssertEqual(clampedProgress?.processedDuration, 10)
        XCTAssertNil(SonioxPlugin.sourceProgress(
            fromTokens: [
                ["text": "hello", "is_final": true, "end_ms": 1000],
            ],
            totalDuration: 0
        ))
    }

    func testRealtimeCollectorPreservesTokenSubwordsAndPunctuationSpacing() async throws {
        let collector = SonioxTranscriptCollector()

        _ = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"speech","is_final":true},{"text":"-to-text","is_final":true},{"text":",","is_final":true},{"text":" ","is_final":true},{"text":"espe","is_final":true},{"text":"cially","is_final":true},{"text":" ","is_final":true}]}"#.utf8
        ), translating: false)

        _ = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"long","is_final":true},{"text":"<fin>","is_final":true}]}"#.utf8
        ), translating: false)

        let result = await collector.finalTranscriptionResult(fallbackLanguage: nil)
        XCTAssertEqual(result.text, "speech-to-text, especially long")
    }

    func testLiveSessionWaitsForFinishedAfterFinToCollectDelayedTranslation() async throws {
        let server = try LocalWebSocketServer { text, server in
            guard text.contains("finalize") else { return }
            server.sendText(#"{"tokens":[{"text":"Hallo","is_final":true,"translation_status":"original","language":"de"},{"text":"<fin>","is_final":true}]}"#)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                server.sendText(#"{"tokens":[{"text":"Hello","is_final":true,"translation_status":"translation","source_language":"de"},{"text":" world","is_final":true,"translation_status":"translation","source_language":"de"}]}"#)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                    server.sendText(#"{"tokens":[],"finished":true}"#)
                }
            }
        }
        defer { server.stop() }
        let port = try await server.start()

        let session = try await SonioxLiveTranscriptionSession.connect(
            apiKey: "test-key",
            region: .unitedStates,
            modelId: "stt-rt-v5",
            languageSelection: PluginLanguageSelection(requestedLanguage: "de"),
            translate: true,
            prompt: nil,
            onProgress: { _ in true },
            webSocketURLOverride: URL(string: "ws://127.0.0.1:\(port)")!
        )

        let result = try await session.finish()

        XCTAssertEqual(result.text, "Hello world")
        XCTAssertEqual(result.detectedLanguage, "de")
    }

    func testLiveSessionContinuesReceivingAfterEndpointToken() async throws {
        let server = try LocalWebSocketServer { text, server in
            if text.contains("\"model\"") {
                server.sendText(#"{"tokens":[{"text":"First phrase","is_final":true},{"text":"<end>","is_final":true}]}"#)
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                    server.sendText(#"{"tokens":[{"text":" after pause","is_final":true}]}"#)
                }
            } else if text.contains("finalize") {
                server.sendText(#"{"tokens":[{"text":"<fin>","is_final":true}]}"#)
            }
        }
        defer { server.stop() }
        let port = try await server.start()

        let receivedTextAfterEndpoint = expectation(description: "received the text after the endpoint token")
        receivedTextAfterEndpoint.assertForOverFulfill = false
        let session = try await SonioxLiveTranscriptionSession.connect(
            apiKey: "test-key",
            region: .unitedStates,
            modelId: "stt-rt-v5",
            languageSelection: PluginLanguageSelection(requestedLanguage: "en"),
            translate: false,
            prompt: nil,
            onProgress: { text in
                if text.contains("after pause") { receivedTextAfterEndpoint.fulfill() }
                return true
            },
            webSocketURLOverride: URL(string: "ws://127.0.0.1:\(port)")!
        )

        try await session.appendAudio(samples: Array(repeating: 0, count: 3_200))
        // `<fin>` ends the session, so it must not overtake the text on a slow machine.
        await fulfillment(of: [receivedTextAfterEndpoint], timeout: 10)
        let result = try await session.finish()

        XCTAssertEqual(result.text, "First phrase after pause")
    }

    func testRealtimeCollectorBuildsStableFinalAndInterimText() async throws {
        let collector = SonioxTranscriptCollector()

        let first = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"Hello","is_final":true,"language":"en"},{"text":" ","is_final":true},{"text":"worl","is_final":false}]}"#.utf8
        ), translating: false)
        XCTAssertEqual(first, "Hello worl")

        let second = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"world","is_final":true},{"text":"<fin>","is_final":true}]}"#.utf8
        ), translating: false)
        XCTAssertEqual(second, "Hello world")

        let result = await collector.finalTranscriptionResult(fallbackLanguage: nil)
        XCTAssertEqual(result.text, "Hello world")
        XCTAssertEqual(result.detectedLanguage, "en")
    }

    func testRealtimeCollectorFiltersEndSentinelTokens() async throws {
        let collector = SonioxTranscriptCollector()

        let text = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"Why am I not eagle.","is_final":true,"language":"en"},{"text":"<end>","is_final":true},{"text":" Я не ебу, что это такое.","is_final":true,"language":"ru"},{"text":"<end>","is_final":true},{"text":" Що це таке?","is_final":true,"language":"uk"},{"text":" <EOS> ","is_final":true}]}"#.utf8
        ), translating: false)

        XCTAssertEqual(text, "Why am I not eagle. Я не ебу, что это такое. Що це таке?")

        let result = await collector.finalTranscriptionResult(fallbackLanguage: nil)
        XCTAssertEqual(result.text, "Why am I not eagle. Я не ебу, что это такое. Що це таке?")
        XCTAssertEqual(result.detectedLanguage, "en")
    }

    func testRealtimeCollectorPrefersLastInterimPreviewOverShortUnrelatedFinalTail() async throws {
        let collector = SonioxTranscriptCollector()

        let preview = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"Это нормальный multilingual preview","is_final":false,"language":"ru"}]}"#.utf8
        ), translating: false)
        XCTAssertEqual(preview, "Это нормальный multilingual preview")

        let tail = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"ครับ","is_final":true,"language":"th"}]}"#.utf8
        ), translating: false)
        XCTAssertEqual(tail, "ครับ")

        _ = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[],"finished":true}"#.utf8
        ), translating: false)

        let result = await collector.finalTranscriptionResult(fallbackLanguage: nil)
        XCTAssertEqual(result.text, "Это нормальный multilingual preview")
        XCTAssertEqual(result.detectedLanguage, "ru")
    }

    func testRealtimeCollectorKeepsLongUnsegmentedFinalText() async throws {
        let collector = SonioxTranscriptCollector()

        _ = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"This is a much longer stable preview","is_final":false,"language":"en"}]}"#.utf8
        ), translating: false)
        _ = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"这是一个完整的中文最终结果","is_final":true,"language":"zh"}]}"#.utf8
        ), translating: false)

        let result = await collector.finalTranscriptionResult(fallbackLanguage: nil)
        XCTAssertEqual(result.text, "这是一个完整的中文最终结果")
        XCTAssertEqual(result.detectedLanguage, "zh")
    }

    func testRealtimeCollectorFiltersOriginalTokensWhenTranslating() async throws {
        let collector = SonioxTranscriptCollector()

        let text = try await collector.applyWebSocketResponse(Data(
            #"{"tokens":[{"text":"Hallo","is_final":true,"translation_status":"original","language":"de"},{"text":"Hello","is_final":true,"translation_status":"translation","source_language":"de"}]}"#.utf8
        ), translating: true)

        XCTAssertEqual(text, "Hello")
        let result = await collector.finalTranscriptionResult(fallbackLanguage: nil)
        XCTAssertEqual(result.text, "Hello")
        XCTAssertEqual(result.detectedLanguage, "de")
    }

    func testRealtimeCollectorSurfacesTopLevelSonioxErrors() async {
        let collector = SonioxTranscriptCollector()

        do {
            _ = try await collector.applyWebSocketResponse(Data(
                #"{"tokens":[],"error_code":401,"error_type":"unauthenticated","error_message":"Invalid API key"}"#.utf8
            ), translating: false)
            XCTFail("Expected Soniox error")
        } catch {
            XCTAssertEqual((error as? PluginTranscriptionError)?.localizedDescription, "API error: Invalid API key")
        }

        let storedError = await collector.error
        XCTAssertEqual(storedError, "Invalid API key")
    }

    func testLiveSessionFinishReturnsCollectedTranscriptWhenServerNeverSendsFinished() async throws {
        let server = try LocalWebSocketServer { text, server in
            guard text.contains("finalize") else { return }
            server.sendText(#"{"tokens":[{"text":"hello","is_final":true},{"text":" world","is_final":true}]}"#)
        }
        defer { server.stop() }
        let port = try await server.start()

        let session = try await SonioxLiveTranscriptionSession.connect(
            apiKey: "test-key",
            region: .unitedStates,
            modelId: "stt-rt-v5",
            languageSelection: PluginLanguageSelection(requestedLanguage: "en"),
            translate: false,
            prompt: nil,
            onProgress: { _ in true },
            webSocketURLOverride: URL(string: "ws://127.0.0.1:\(port)")!
        )

        let start = CFAbsoluteTimeGetCurrent()
        let result = try await session.finish()
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(result.text, "hello world")
        // The finish timeout is 0.8s; without a working timeout finish() hangs
        // until the server closes the socket, which this server never does.
        XCTAssertLessThan(elapsed, 3.0)
    }

    func testLiveSessionFinishReturnsPromptlyWhenServerConfirmsFinished() async throws {
        let server = try LocalWebSocketServer { text, server in
            guard text.contains("finalize") else { return }
            server.sendText(#"{"tokens":[{"text":"done","is_final":true}],"finished":true}"#)
        }
        defer { server.stop() }
        let port = try await server.start()

        let session = try await SonioxLiveTranscriptionSession.connect(
            apiKey: "test-key",
            region: .unitedStates,
            modelId: "stt-rt-v5",
            languageSelection: PluginLanguageSelection(requestedLanguage: "en"),
            translate: false,
            prompt: nil,
            onProgress: { _ in true },
            webSocketURLOverride: URL(string: "ws://127.0.0.1:\(port)")!
        )

        let result = try await session.finish()
        XCTAssertEqual(result.text, "done")
    }

    func testLiveSessionFinishEndsAtFinWithoutWaitingForFinished() async throws {
        let server = try LocalWebSocketServer { text, server in
            guard text.contains("finalize") else { return }
            server.sendText(#"{"tokens":[{"text":"hello world.","is_final":true},{"text":"<fin>","is_final":true}]}"#)
        }
        defer { server.stop() }

        let (result, elapsed) = try await finishLiveSession(on: server, translate: false)

        XCTAssertEqual(result.text, "hello world.")
        XCTAssertLessThan(elapsed, 5, "finish() ran into its timeout")
    }

    func testLiveSessionFinishEndsATranslationWithAnEmptyTextFrame() async throws {
        let server = try LocalWebSocketServer { text, server in
            if text.contains("finalize") {
                server.sendText(#"{"tokens":[{"text":"<fin>","is_final":true}]}"#)
            } else if text.isEmpty {
                server.sendText(#"{"tokens":[{"text":"Hello","is_final":true,"translation_status":"translation","source_language":"de"}],"finished":true}"#)
            }
        }
        defer { server.stop() }

        let (result, elapsed) = try await finishLiveSession(on: server, translate: true)

        XCTAssertEqual(result.text, "Hello")
        XCTAssertLessThan(elapsed, 5, "finish() ran into its timeout")
    }

    private func finishLiveSession(
        on server: LocalWebSocketServer,
        translate: Bool
    ) async throws -> (result: PluginTranscriptionResult, elapsed: TimeInterval) {
        let port = try await server.start()
        let session = try await SonioxLiveTranscriptionSession.connect(
            apiKey: "test-key",
            region: .unitedStates,
            modelId: "stt-rt-v6",
            languageSelection: PluginLanguageSelection(requestedLanguage: "de"),
            translate: translate,
            prompt: nil,
            onProgress: { _ in true },
            webSocketURLOverride: URL(string: "ws://127.0.0.1:\(port)")!,
            finishTimeout: .seconds(20)
        )
        let start = CFAbsoluteTimeGetCurrent()
        let result = try await session.finish()
        return (result, CFAbsoluteTimeGetCurrent() - start)
    }

    private func configuredPlugin() throws -> SonioxPlugin {
        let host = try PluginTestHostServices(secrets: ["api-key": "soniox-key"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)
        return plugin
    }

    private func transcribeREST(using plugin: SonioxPlugin) async throws -> PluginTranscriptionResult {
        try await plugin.transcribe(
            audio: AudioData(samples: [0], wavData: Data("wav".utf8), duration: 1),
            languageSelection: PluginLanguageSelection(languageHints: ["en"]),
            translate: false,
            prompt: nil,
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )
    }

    func testPollingBudgetGrowsWithTheRecordingUpToAnHour() {
        XCTAssertEqual(SonioxPlugin.pollAttempts(forAudioDuration: 1), 300)
        XCTAssertEqual(SonioxPlugin.pollAttempts(forAudioDuration: 20 * 60), 300)
        XCTAssertEqual(SonioxPlugin.pollAttempts(forAudioDuration: 2 * 3_600), 1_800)
        XCTAssertEqual(SonioxPlugin.pollAttempts(forAudioDuration: 4 * 3_600), 3_600)
        XCTAssertEqual(SonioxPlugin.pollAttempts(forAudioDuration: SonioxPlugin.maximumChunkDuration), 3_600)
    }

    func testLongRecordingsStayWholeBelowTheFileDurationLimit() {
        XCTAssertGreaterThanOrEqual(SonioxPlugin.maximumChunkDuration, 4 * 3_600)
        XCTAssertLessThan(SonioxPlugin.maximumChunkDuration, 300 * 60)
    }

    func testLargeUploadRunsOnADedicatedSessionWithTheLongerTimeout() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "soniox-key"])
        let plugin = SonioxPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        let resourceTimeouts = TimeIntervalRecorder()
        PluginHTTPClientTestHarness.configure { configuration in
            resourceTimeouts.append(configuration.timeoutIntervalForResource)
            guard configuration.timeoutIntervalForResource > 600 else {
                return store.makeSession(outcomes: [
                    .success(
                        Data(#"{"error":{"message":"could not process file - is it a valid media file?"}}"#.utf8),
                        Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 400)
                    ),
                    .success(
                        Data(#"{"id":"transcription_123"}"#.utf8),
                        Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions", statusCode: 201)
                    ),
                    .success(
                        Data(#"{"status":"completed"}"#.utf8),
                        Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123", statusCode: 200)
                    ),
                    .success(
                        Data(#"{"text":"Long upload transcript"}"#.utf8),
                        Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123/transcript", statusCode: 200)
                    ),
                    .success(
                        Data(),
                        Self.httpResponse(url: "https://api.soniox.com/v1/transcriptions/transcription_123", statusCode: 204)
                    ),
                    .success(
                        Data(),
                        Self.httpResponse(url: "https://api.soniox.com/v1/files/file_123", statusCode: 404)
                    ),
                ])
            }
            return store.makeSession(outcomes: [
                .success(
                    Data(#"{"id":"file_123"}"#.utf8),
                    Self.httpResponse(url: "https://api.soniox.com/v1/files", statusCode: 201)
                ),
            ])
        }

        // The WAV fallback uploads `wavData` as it is, so 20 MB of it stand in
        // for a long recording without encoding one.
        let samples = [Float](repeating: 0.1, count: 16_000)
        let audio = AudioData(samples: samples, wavData: Data(count: 20_000_000), duration: 1.0)
        let result = try await plugin.transcribe(
            audio: audio,
            languageSelection: PluginLanguageSelection(languageHints: ["en"]),
            translate: false,
            prompt: nil,
            onProgress: { _ in true },
            onSourceProgress: { _ in true }
        )

        XCTAssertEqual(result.text, "Long upload transcript")
        let sessions = store.sessions
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions.first?.requestedPaths, [
            "/v1/files",
            "/v1/transcriptions",
            "/v1/transcriptions/transcription_123",
            "/v1/transcriptions/transcription_123/transcript",
            "/v1/transcriptions/transcription_123",
            "/v1/files/file_123",
        ])
        let uploadSession = try XCTUnwrap(sessions.last)
        XCTAssertEqual(uploadSession.requestedPaths, ["/v1/files"])
        XCTAssertTrue(uploadSession.didInvalidate)
        let uploadBody = try XCTUnwrap(uploadSession.requestedRequests.first?.httpBody)
        XCTAssertEqual(resourceTimeouts.values, [600, PluginHTTPClient.resourceTimeout(forUploadOf: uploadBody.count)])
        XCTAssertGreaterThan(resourceTimeouts.values.last ?? 0, 600)
    }

    private static func jsonBody(from request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func httpResponse(url: String, statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: url)!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
    }
}

private final class StringRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var values: [String] {
        lock.withLock { storage }
    }

    func append(_ value: String) {
        lock.withLock {
            storage.append(value)
        }
    }
}

private final class TimeIntervalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [TimeInterval] = []

    var values: [TimeInterval] {
        lock.withLock { storage }
    }

    func append(_ value: TimeInterval) {
        lock.withLock {
            storage.append(value)
        }
    }
}

private final class SourceProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PluginTranscriptionSourceProgress] = []

    var count: Int {
        lock.withLock { storage.count }
    }

    func append(_ value: PluginTranscriptionSourceProgress) {
        lock.withLock {
            storage.append(value)
        }
    }
}

/// Minimal loopback WebSocket server for exercising `SonioxLiveTranscriptionSession`
/// against controlled server behavior (e.g. never sending `finished: true`).
private final class LocalWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalWebSocketServer")
    private let lock = NSLock()
    private var connection: NWConnection?
    private let onText: (String, LocalWebSocketServer) -> Void
    private let handshakeHeaders: OSAllocatedUnfairLock<[(name: String, value: String)]>

    init(onText: @escaping (String, LocalWebSocketServer) -> Void) throws {
        self.onText = onText
        let handshakeHeaders = OSAllocatedUnfairLock<[(name: String, value: String)]>(initialState: [])
        self.handshakeHeaders = handshakeHeaders
        let parameters = NWParameters.tcp
        let webSocketOptions = NWProtocolWebSocket.Options()
        webSocketOptions.autoReplyPing = true
        webSocketOptions.setClientRequestHandler(DispatchQueue(label: "LocalWebSocketServer.handshake")) { _, headers in
            handshakeHeaders.withLock { $0 = headers }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocketOptions, at: 0)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.connection = connection }
            connection.start(queue: self.queue)
            self.receiveNextMessage(on: connection)
        }

        return try await withCheckedThrowingContinuation { continuation in
            let didResume = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [listener] state in
                let result: (Result<UInt16, Error>)? = {
                    switch state {
                    case .ready:
                        return .success(listener.port?.rawValue ?? 0)
                    case .failed(let error):
                        return .failure(error)
                    default:
                        return nil
                    }
                }()
                guard let result else { return }
                let alreadyResumed = didResume.withLock { resumed in
                    defer { resumed = true }
                    return resumed
                }
                guard !alreadyResumed else { return }
                continuation.resume(with: result)
            }
            listener.start(queue: queue)
        }
    }

    func handshakeHeaderValue(_ name: String) -> String? {
        handshakeHeaders.withLock { headers in
            headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
    }

    func sendText(_ text: String) {
        guard let connection = lock.withLock({ connection }) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection.send(
            content: Data(text.utf8),
            contentContext: context,
            isComplete: true,
            completion: .contentProcessed { _ in }
        )
    }

    func stop() {
        lock.withLock { connection }?.cancel()
        listener.cancel()
    }

    private func receiveNextMessage(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil else { return }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
            // An empty text frame ends a Soniox stream; binary frames are audio.
            if (metadata as? NWProtocolWebSocket.Metadata)?.opcode == .text {
                self.onText(String(decoding: data ?? Data(), as: UTF8.self), self)
            }
            self.receiveNextMessage(on: connection)
        }
    }
}
