import AVFoundation
import Foundation
import TypeWhisperPluginSDK
import XCTest
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import OpenRouterPlugin

final class OpenRouterPluginTests: XCTestCase {
    override func tearDown() {
        PluginHTTPClientTestHarness.reset()
        super.tearDown()
    }

    func testTranscriptionCapabilitiesAndFallbackModels() throws {
        let host = try PluginTestHostServices()
        let plugin = OpenRouterPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.providerId, "openrouter")
        XCTAssertEqual(plugin.providerDisplayName, "OpenRouter")
        XCTAssertFalse(plugin.supportsTranslation)
        XCTAssertFalse(plugin.supportsStreaming)
        XCTAssertEqual(plugin.dictionaryTermsSupport, .unsupported)
        XCTAssertEqual(plugin.selectedModelId, "openai/whisper-1")
        XCTAssertEqual(
            plugin.transcriptionModels.map(\.id),
            [
                "openai/whisper-1",
                "openai/gpt-4o-mini-transcribe",
                "openai/gpt-4o-transcribe",
                "openai/whisper-large-v3",
            ]
        )
    }

    func testSelectedTranscriptionModelPersistsAcrossActivation() throws {
        let host = try PluginTestHostServices()
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        plugin.selectModel("openai/gpt-4o-transcribe")
        plugin.deactivate()

        let reloaded = OpenRouterPlugin()
        reloaded.activate(host: host)

        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "openai/gpt-4o-transcribe")
        XCTAssertEqual(reloaded.selectedModelId, "openai/gpt-4o-transcribe")
    }

    func testInvalidPersistedModelSelectionsFallbackAndPersistValidDefaults() throws {
        let host = try PluginTestHostServices(defaults: [
            "selectedModel": " retired-stt-model ",
            "selectedLLMModel": "retired-llm-model",
        ])
        let plugin = OpenRouterPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "openai/whisper-1")
        XCTAssertEqual(plugin.selectedLLMModelId, "openai/gpt-4o")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "openai/whisper-1")
        XCTAssertEqual(host.userDefault(forKey: "selectedLLMModel") as? String, "openai/gpt-4o")
    }

    func testProcessSendsLocalChatRequestAndParsesText() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.setLLMTemperatureMode(.custom)
        plugin.setLLMTemperatureValue(0.7)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"choices":[{"message":{"content":" hello from chat \n"}}]}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/chat/completions", statusCode: 200)
                ),
            ])
        }

        let result = try await plugin.process(
            systemPrompt: "System prompt",
            userText: "User text",
            model: nil
        )

        XCTAssertEqual(result, "hello from chat")

        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer openrouter-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 30)

        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(body["model"] as? String, "openai/gpt-4o")
        XCTAssertEqual(body["max_tokens"] as? Int, 4096)
        XCTAssertEqual(body["temperature"] as? Double, 0.7)

        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [
            ["role": "system", "content": "System prompt"],
            ["role": "user", "content": "User text"],
        ])
    }

    func testParseChatResponseThrowsWhenReplyStoppedAtTokenLimit() {
        XCTAssertThrowsError(try OpenRouterPlugin.parseChatResponse(
            Data(#"{"choices":[{"message":{"content":"half a sen"},"finish_reason":"length"}]}"#.utf8)
        )) { error in
            guard let pluginError = error as? PluginChatError,
                  case .apiError(let message) = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("cut off"), message)
        }
    }

    func testChatHTTPErrorMapping() {
        XCTAssertThrowsError(try OpenRouterPlugin.validateChatResponse(
            data: Data(#"{"error":{"message":"bad key"}}"#.utf8),
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/chat/completions", statusCode: 401)
        )) { error in
            guard let pluginError = error as? PluginChatError,
                  case .invalidApiKey = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(try OpenRouterPlugin.validateChatResponse(
            data: Data(#"{"error":{"message":"slow down"}}"#.utf8),
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/chat/completions", statusCode: 429)
        )) { error in
            guard let pluginError = error as? PluginChatError,
                  case .rateLimited = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(try OpenRouterPlugin.validateChatResponse(
            data: Data(#"{"error":{"message":"server failed"}}"#.utf8),
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/chat/completions", statusCode: 500)
        )) { error in
            guard let pluginError = error as? PluginChatError,
                  case .apiError(let message) = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(message, "server failed")
        }
    }

    func testLLMAndTranscriptionModelFetchesUseSeparateEndpointsAndCaches() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(
                        """
                        {
                          "data": [
                            {
                              "id": "openai/whisper-1",
                              "name": "OpenAI: Whisper 1",
                              "architecture": { "modality": "audio->transcription" }
                            },
                            {
                              "id": "openai/gpt-4o",
                              "name": "OpenAI: GPT-4o",
                              "pricing": { "prompt": "0.0000025", "completion": "0.00001" },
                              "architecture": { "modality": "text->text" }
                            }
                          ]
                        }
                        """.utf8
                    ),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/models", statusCode: 200)
                ),
                .success(
                    Data(
                        """
                        {
                          "data": [
                            {
                              "id": "z-provider/z-stt",
                              "name": "Zulu STT",
                              "pricing": { "prompt": "0.40", "completion": "0" },
                              "architecture": { "modality": "audio->transcription" }
                            },
                            {
                              "id": "a-provider/a-stt",
                              "name": "Alpha STT",
                              "pricing": { "prompt": "0.20", "completion": "0" },
                              "architecture": { "modality": "audio->transcription" }
                            }
                          ]
                        }
                        """.utf8
                    ),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/models?output_modalities=transcription", statusCode: 200)
                ),
            ])
        }

        let llmModels = await plugin.fetchLLMModels()
        let transcriptionModels = await plugin.fetchTranscriptionModels()
        plugin.setFetchedLLMModels(llmModels)
        plugin.setFetchedTranscriptionModels(transcriptionModels)

        XCTAssertEqual(llmModels.map(\.id), ["openai/gpt-4o"])
        XCTAssertEqual(transcriptionModels.map(\.id), ["a-provider/a-stt", "z-provider/z-stt"])
        XCTAssertEqual(plugin.supportedModels.map(\.id), ["openai/gpt-4o"])
        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["a-provider/a-stt", "z-provider/z-stt"])

        let requests = try XCTUnwrap(store.sessions.first?.requestedRequests)
        XCTAssertEqual(requests.map { $0.url?.path }, ["/api/v1/models", "/api/v1/models"])
        XCTAssertEqual(requests.map { $0.url?.query }, [nil, "output_modalities=transcription"])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, [
            "Bearer openrouter-key",
            "Bearer openrouter-key",
        ])
        XCTAssertNotNil(host.userDefault(forKey: "fetchedModels") as? Data)
        XCTAssertNotNil(host.userDefault(forKey: "fetchedTranscriptionModels") as? Data)
    }

    func testModelFetchKeepsReasoningLevelsAndRequestsSendThePickedLevel() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        XCTAssertTrue(plugin.supportedEfforts(for: nil).isEmpty, "The built-in models list no levels")

        let store = PluginHTTPClientSessionStore()
        let reply = Data(#"{"choices":[{"message":{"content":"Done.","reasoning":"Thinking."},"finish_reason":"stop"}]}"#.utf8)
        let chatResponse = Self.httpResponse(url: "https://openrouter.ai/api/v1/chat/completions", statusCode: 200)
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(
                        """
                        {
                          "data": [
                            {
                              "id": "openai/gpt-oss-120b",
                              "name": "OpenAI: gpt-oss-120b",
                              "architecture": { "modality": "text->text" },
                              "reasoning": {
                                "supported_efforts": ["high", "medium", "low"],
                                "default_effort": "medium",
                                "mandatory": true
                              }
                            },
                            {
                              "id": "anthropic/claude-sonnet-4.6",
                              "name": "Anthropic: Claude Sonnet 4.6",
                              "architecture": { "modality": "text->text" },
                              "reasoning": {
                                "supported_efforts": ["max", "future-level", "high", "medium", "low", "none"],
                                "default_effort": "medium",
                                "mandatory": false
                              }
                            },
                            {
                              "id": "anthropic/claude-sonnet-4.5",
                              "name": "Anthropic: Claude Sonnet 4.5",
                              "architecture": { "modality": "text->text" },
                              "reasoning": { "mandatory": false }
                            },
                            {
                              "id": "openai/gpt-4o",
                              "name": "OpenAI: GPT-4o",
                              "architecture": { "modality": "text->text" }
                            }
                          ]
                        }
                        """.utf8
                    ),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/models", statusCode: 200)
                ),
                .success(reply, chatResponse),
                .success(reply, chatResponse),
                .success(reply, chatResponse),
            ])
        }

        plugin.setFetchedLLMModels(await plugin.fetchLLMModels())

        XCTAssertEqual(plugin.supportedEfforts(for: "openai/gpt-oss-120b").map(\.id), ["low", "medium", "high"])
        XCTAssertEqual(
            plugin.supportedEfforts(for: "anthropic/claude-sonnet-4.6").map(\.id),
            ["none", "low", "medium", "high", "max"],
            "Lowest first, without levels this version cannot name"
        )
        XCTAssertTrue(plugin.supportedEfforts(for: "anthropic/claude-sonnet-4.5").isEmpty)
        XCTAssertTrue(plugin.supportedEfforts(for: "openai/gpt-4o").isEmpty)
        XCTAssertEqual(plugin.defaultEffortId(for: "openai/gpt-oss-120b"), "medium")
        XCTAssertNil(plugin.requestReasoningEffort("low", forModelId: "openai/gpt-4o"))

        // A reloaded cache keeps the levels and does not fetch them again.
        let reloaded = OpenRouterPlugin()
        reloaded.activate(host: host)
        XCTAssertNil(reloaded.llmModelRefreshTask)
        XCTAssertEqual(reloaded.supportedEfforts(for: "openai/gpt-oss-120b").map(\.id), ["low", "medium", "high"])

        _ = try await plugin.process(systemPrompt: "Fix.", userText: "text", model: "openai/gpt-oss-120b")
        plugin.setReasoningEffort("low", forModelId: "openai/gpt-oss-120b")
        let result = try await plugin.process(systemPrompt: "Fix.", userText: "text", model: "openai/gpt-oss-120b")
        _ = try await plugin.process(systemPrompt: "Fix.", userText: "text", model: "openai/gpt-oss-120b", effort: "high")

        XCTAssertEqual(result, "Done.", "Reasoning text never becomes the reply")
        let chatRequests = try XCTUnwrap(store.sessions.first?.requestedRequests).dropFirst()
        let reasoning = try chatRequests.map { try Self.jsonBody(from: $0)["reasoning"] as? [String: String] }
        XCTAssertEqual(reasoning, [nil, ["effort": "low"], ["effort": "high"]])
    }

    func testModelListCachedWithoutReasoningLevelsRefreshesOnActivation() async throws {
        let cached = try JSONEncoder().encode([
            OpenRouterFetchedModel(id: "openai/gpt-oss-120b", name: "OpenAI: gpt-oss-120b", promptPrice: "0", completionPrice: "0"),
        ])
        let host = try PluginTestHostServices(
            defaults: ["fetchedModels": cached],
            secrets: ["api-key": "openrouter-key"]
        )
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(
                        """
                        {"data": [{
                          "id": "openai/gpt-oss-120b",
                          "name": "OpenAI: gpt-oss-120b",
                          "architecture": { "modality": "text->text" },
                          "reasoning": { "supported_efforts": ["high", "medium", "low"], "default_effort": "medium" }
                        }]}
                        """.utf8
                    ),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/models", statusCode: 200)
                ),
            ])
        }

        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        XCTAssertTrue(plugin.supportedEfforts(for: "openai/gpt-oss-120b").isEmpty)
        await plugin.llmModelRefreshTask?.value

        XCTAssertEqual(plugin.supportedEfforts(for: "openai/gpt-oss-120b").map(\.id), ["low", "medium", "high"])
        XCTAssertEqual(host.userDefault(forKey: "fetchedModelsIncludeReasoning") as? Bool, true)
    }

    // MARK: - Custom LLM models

    func testCustomLLMModelStaysSelectedAfterRestartAndIsOfferedFirst() throws {
        let host = try PluginTestHostServices()
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.addCustomLLMModel("  openai/gpt-oss-120b:nitro \n"), "openai/gpt-oss-120b:nitro")
        XCTAssertEqual(plugin.selectedLLMModelId, "openai/gpt-oss-120b:nitro")
        XCTAssertEqual(host.capabilitiesChangedCount, 1, "Workflows and the LLM fallback list read supportedModels again")
        plugin.deactivate()

        let reloaded = OpenRouterPlugin()
        reloaded.activate(host: host)

        XCTAssertEqual(reloaded.selectedLLMModelId, "openai/gpt-oss-120b:nitro")
        XCTAssertEqual(reloaded.preferredModelId, "openai/gpt-oss-120b:nitro")
        XCTAssertEqual(host.userDefault(forKey: "selectedLLMModel") as? String, "openai/gpt-oss-120b:nitro")
        XCTAssertEqual(reloaded.customLLMModelIds, ["openai/gpt-oss-120b:nitro"])
        XCTAssertEqual(
            reloaded.supportedModels.map(\.id),
            [
                "openai/gpt-oss-120b:nitro",
                "openai/gpt-4o",
                "anthropic/claude-sonnet-4",
                "google/gemini-2.5-flash-preview",
                "meta-llama/llama-3.3-70b-instruct",
            ]
        )
        XCTAssertEqual(reloaded.supportedModels.first?.displayName, "openai/gpt-oss-120b:nitro")
    }

    func testCustomLLMModelInputIgnoresBlanksDuplicatesAndListedModels() throws {
        let host = try PluginTestHostServices()
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        XCTAssertNil(plugin.addCustomLLMModel("   "))
        XCTAssertNil(plugin.addCustomLLMModel("openai/gpt oss"))
        XCTAssertEqual(plugin.addCustomLLMModel("anthropic/claude-sonnet-4"), "anthropic/claude-sonnet-4")
        XCTAssertEqual(plugin.selectedLLMModelId, "anthropic/claude-sonnet-4")
        XCTAssertNil(host.userDefault(forKey: "customLLMModels"), "A listed model is only selected")

        plugin.addCustomLLMModel("vendor/new-model")
        plugin.addCustomLLMModel("vendor/new-model")
        XCTAssertEqual(host.userDefault(forKey: "customLLMModels") as? [String], ["vendor/new-model"])

        // Once OpenRouter lists the model, it appears once, under its name.
        plugin.setFetchedLLMModels([
            OpenRouterFetchedModel(id: "vendor/new-model", name: "Vendor: New Model", promptPrice: "0", completionPrice: "0"),
        ])
        XCTAssertEqual(plugin.supportedModels.map(\.displayName), ["Vendor: New Model"])
        XCTAssertTrue(plugin.customLLMModelIds.isEmpty)
        XCTAssertEqual(plugin.selectedLLMModelId, "vendor/new-model")
    }

    func testRoutingVariantsUseTheBaseModelsReasoningLevels() async throws {
        XCTAssertEqual(OpenRouterPlugin.catalogModelId(for: "openai/gpt-oss-120b:nitro"), "openai/gpt-oss-120b")
        XCTAssertEqual(OpenRouterPlugin.catalogModelId(for: "openai/gpt-oss-120b:floor:EXACTO"), "openai/gpt-oss-120b")
        XCTAssertEqual(OpenRouterPlugin.catalogModelId(for: "vendor/model:free:nitro"), "vendor/model:free")
        XCTAssertEqual(OpenRouterPlugin.catalogModelId(for: "openai/gpt-oss-120b:turbo"), "openai/gpt-oss-120b:turbo")

        let host = try Self.hostWithCachedReasoningModels()
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.supportedEfforts(for: "openai/gpt-oss-120b:nitro").map(\.id), ["low", "medium", "high"])
        XCTAssertEqual(plugin.defaultEffortId(for: "openai/gpt-oss-120b:nitro"), "medium")
        XCTAssertEqual(plugin.reasoningEffortLevels(forModelId: "openai/gpt-oss-120b:floor:exacto"), ["low", "medium", "high"])
        XCTAssertEqual(
            plugin.reasoningEffortLevels(forModelId: "vendor/model:free:nitro"),
            ["low"],
            "A catalog variant such as :free keeps its own entry"
        )
        XCTAssertTrue(
            plugin.reasoningEffortLevels(forModelId: "vendor/model:batch").isEmpty,
            "A catalog variant the list lacks does not borrow its base model's levels"
        )
        XCTAssertTrue(
            plugin.reasoningEffortLevels(forModelId: "openai/gpt-oss-120b:turbo").isEmpty,
            "Only OpenRouter's routing variants map to the base model"
        )

        // The level picked for the variant is its own and goes out with the unchanged ID.
        plugin.addCustomLLMModel("openai/gpt-oss-120b:nitro")
        plugin.setReasoningEffort("low", forModelId: "openai/gpt-oss-120b:nitro")
        XCTAssertEqual(plugin.defaultEffortId(for: nil), "low")
        XCTAssertEqual(plugin.defaultEffortId(for: "openai/gpt-oss-120b"), "medium")

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"choices":[{"message":{"content":"Done."},"finish_reason":"stop"}]}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/chat/completions", statusCode: 200)
                ),
            ])
        }
        let result = try await plugin.process(systemPrompt: "Fix.", userText: "text", model: nil)

        XCTAssertEqual(result, "Done.")
        let body = try Self.jsonBody(from: try XCTUnwrap(store.sessions.first?.requestedRequests.first))
        XCTAssertEqual(body["model"] as? String, "openai/gpt-oss-120b:nitro")
        XCTAssertEqual(body["reasoning"] as? [String: String], ["effort": "low"])
    }

    func testRemovingTheSelectedCustomModelSelectsItsBaseModel() throws {
        let host = try Self.hostWithCachedReasoningModels()
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.addCustomLLMModel("vendor/unlisted-model")
        plugin.addCustomLLMModel("openai/gpt-oss-120b:nitro")
        plugin.setReasoningEffort("low", forModelId: "openai/gpt-oss-120b:nitro")

        plugin.removeCustomLLMModel("openai/gpt-oss-120b:nitro")

        XCTAssertEqual(plugin.selectedLLMModelId, "openai/gpt-oss-120b")
        XCTAssertEqual(plugin.customLLMModelIds, ["vendor/unlisted-model"])
        XCTAssertEqual(host.userDefault(forKey: "customLLMModels") as? [String], ["vendor/unlisted-model"])
        XCTAssertNil((host.userDefault(forKey: "reasoningEfforts") as? [String: String])?["openai/gpt-oss-120b:nitro"])

        // A model with no listed base falls back to the first model.
        plugin.selectLLMModel("vendor/unlisted-model")
        plugin.removeCustomLLMModel("vendor/unlisted-model")

        XCTAssertEqual(plugin.selectedLLMModelId, "openai/gpt-oss-120b")
        XCTAssertTrue(plugin.customLLMModelIds.isEmpty)
        XCTAssertFalse(plugin.supportedModels.contains { $0.id == "vendor/unlisted-model" })
    }

    /// A host whose cached LLM list already carries reasoning levels, so
    /// activation starts no background refresh.
    private static func hostWithCachedReasoningModels() throws -> PluginTestHostServices {
        let cached = try JSONEncoder().encode([
            OpenRouterFetchedModel(
                id: "openai/gpt-oss-120b", name: "OpenAI: gpt-oss-120b", promptPrice: "0", completionPrice: "0",
                reasoningEfforts: ["high", "medium", "low"], defaultReasoningEffort: "medium"
            ),
            OpenRouterFetchedModel(
                id: "vendor/model", name: "Vendor: Model", promptPrice: "0", completionPrice: "0",
                reasoningEfforts: ["low", "high"], defaultReasoningEffort: "high"
            ),
            OpenRouterFetchedModel(
                id: "vendor/model:free", name: "Vendor: Model (free)", promptPrice: "0", completionPrice: "0",
                reasoningEfforts: ["low"], defaultReasoningEffort: "low"
            ),
        ])
        return try PluginTestHostServices(
            defaults: ["fetchedModels": cached, "fetchedModelsIncludeReasoning": true],
            secrets: ["api-key": "openrouter-key"]
        )
    }

    func testTranscribeFailsWithoutAPIKey() async throws {
        let host = try PluginTestHostServices()
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        do {
            _ = try await plugin.transcribe(
                audio: Self.audio(),
                language: nil,
                translate: false,
                prompt: nil
            )
            XCTFail("Expected notConfigured")
        } catch let error as PluginTranscriptionError {
            guard case .notConfigured = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testTranscribeRejectsTranslateRequests() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        do {
            _ = try await plugin.transcribe(
                audio: Self.audio(),
                language: nil,
                translate: true,
                prompt: nil
            )
            XCTFail("Expected apiError")
        } catch let error as PluginTranscriptionError {
            guard case .apiError(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(message, "OpenRouter speech-to-text does not support translation.")
        }
    }

    func testTranscriptionRequestUsesJSONBase64AndLanguage() throws {
        let request = try OpenRouterPlugin.makeTranscriptionRequest(
            uploadFile: Self.m4aUpload(),
            apiKey: "openrouter-key",
            modelId: "openai/whisper-1",
            language: " de ",
            timeout: 120
        )

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer openrouter-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 120)

        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(body["model"] as? String, "openai/whisper-1")
        XCTAssertEqual(body["language"] as? String, "de")
        XCTAssertEqual(body["response_format"] as? String, "verbose_json")
        XCTAssertEqual(body["timestamp_granularities"] as? [String], ["segment"])

        let inputAudio = try XCTUnwrap(body["input_audio"] as? [String: Any])
        XCTAssertEqual(inputAudio["format"] as? String, "m4a")
        XCTAssertEqual(inputAudio["data"] as? String, Data("m4a".utf8).base64EncodedString())
    }

    func testTranscriptionRequestOmitsEmptyLanguageAndPrompt() throws {
        let request = try OpenRouterPlugin.makeTranscriptionRequest(
            uploadFile: Self.m4aUpload(),
            apiKey: "openrouter-key",
            modelId: "openai/whisper-1",
            language: " ",
            timeout: 120
        )

        let body = try Self.jsonBody(from: request)
        XCTAssertNil(body["language"])
        XCTAssertNil(body["prompt"])
    }

    func testTranscriptionRequestUsesPlainJSONForUnsupportedTimestampProvider() throws {
        let request = try OpenRouterPlugin.makeTranscriptionRequest(
            uploadFile: Self.m4aUpload(),
            apiKey: "openrouter-key",
            modelId: "deepgram/nova-3",
            language: nil,
            timeout: 120
        )

        let body = try Self.jsonBody(from: request)
        XCTAssertNil(body["response_format"])
        XCTAssertNil(body["timestamp_granularities"])
    }

    func testTranscriptionRequestUsesVerboseJSONForCompatibleTimestampProviders() throws {
        for modelId in [
            "openai/whisper-1",
            "groq/whisper-large-v3",
            "together/whisper-large-v3",
        ] {
            let request = try OpenRouterPlugin.makeTranscriptionRequest(
                uploadFile: Self.m4aUpload(),
                apiKey: "openrouter-key",
                modelId: modelId,
                language: nil,
                timeout: 120
            )

            let body = try Self.jsonBody(from: request)
            XCTAssertEqual(body["response_format"] as? String, "verbose_json", modelId)
            XCTAssertEqual(body["timestamp_granularities"] as? [String], ["segment"], modelId)
        }
    }

    func testElevenLabsRequestSendsCleanTranscriptOptionByDefault() throws {
        for modelId in ["elevenlabs/scribe-v2", "elevenlabs/scribe-v2-medical", "ElevenLabs/Scribe-v2"] {
            let request = try OpenRouterPlugin.makeTranscriptionRequest(
                uploadFile: Self.m4aUpload(),
                apiKey: "openrouter-key",
                modelId: modelId,
                language: nil,
                timeout: 120
            )

            let body = try Self.jsonBody(from: request)
            XCTAssertEqual(Self.elevenLabsNoVerbatim(in: body), true, modelId)
            XCTAssertNil(body["response_format"], modelId)
        }
    }

    func testElevenLabsRequestSendsVerbatimWhenCleanTranscriptIsOff() throws {
        let request = try OpenRouterPlugin.makeTranscriptionRequest(
            uploadFile: Self.m4aUpload(),
            apiKey: "openrouter-key",
            modelId: "elevenlabs/scribe-v2",
            language: "pl",
            cleanTranscript: false,
            timeout: 120
        )

        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(Self.elevenLabsNoVerbatim(in: body), false)
        XCTAssertEqual(body["language"] as? String, "pl")
    }

    func testMicrosoftModelsTurnOffAzureProfanityFilter() throws {
        for modelId in ["microsoft/mai-transcribe-2.5", "microsoft/azure-llm-speech", "Microsoft/MAI-Transcribe-2"] {
            let request = try OpenRouterPlugin.makeTranscriptionRequest(
                uploadFile: Self.m4aUpload(),
                apiKey: "openrouter-key",
                modelId: modelId,
                language: nil,
                timeout: 120
            )

            let body = try Self.jsonBody(from: request)
            let options = (body["provider"] as? [String: Any])?["options"] as? [String: Any]
            XCTAssertEqual(options?.keys.sorted(), ["azure"], modelId)
            let azure = options?["azure"] as? [String: Any]
            XCTAssertEqual(azure?["profanityFilterMode"] as? String, "None", modelId)
        }
    }

    func testOtherModelsSendNoProviderOptions() throws {
        for modelId in ["openai/whisper-1", "deepgram/nova-3", "assemblyai/universal-3-6-pro"] {
            for cleanTranscript in [true, false] {
                let request = try OpenRouterPlugin.makeTranscriptionRequest(
                    uploadFile: Self.m4aUpload(),
                    apiKey: "openrouter-key",
                    modelId: modelId,
                    language: nil,
                    cleanTranscript: cleanTranscript,
                    timeout: 120
                )

                let body = try Self.jsonBody(from: request)
                XCTAssertNil(body["provider"], modelId)
            }
        }
    }

    func testCleanTranscriptDefaultsOnAndPersistsAcrossActivation() throws {
        let host = try PluginTestHostServices()
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        XCTAssertTrue(plugin.elevenLabsCleanTranscript)
        XCTAssertNil(host.userDefault(forKey: "elevenLabsCleanTranscript"))

        plugin.setElevenLabsCleanTranscript(false)
        plugin.deactivate()

        let reloaded = OpenRouterPlugin()
        reloaded.activate(host: host)

        XCTAssertEqual(host.userDefault(forKey: "elevenLabsCleanTranscript") as? Bool, false)
        XCTAssertFalse(reloaded.elevenLabsCleanTranscript)
    }

    func testTranscribeWithElevenLabsModelSendsStoredCleanTranscriptSetting() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.setFetchedTranscriptionModels([
            OpenRouterFetchedModel(id: "elevenlabs/scribe-v2", name: "ElevenLabs: Scribe v2", promptPrice: "0", completionPrice: "0"),
        ])
        plugin.selectModel("elevenlabs/scribe-v2")
        plugin.setElevenLabsCleanTranscript(false)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"text":"um so uh hello","usage":{"seconds":1.0}}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 200)
                ),
            ])
        }

        let result = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)

        XCTAssertEqual(result.text, "um so uh hello")
        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(body["model"] as? String, "elevenlabs/scribe-v2")
        XCTAssertEqual(Self.elevenLabsNoVerbatim(in: body), false)
    }

    func testTranscribeRemovesFishAudioSpeakerTagsAndCues() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.setFetchedTranscriptionModels([
            OpenRouterFetchedModel(id: "fish-audio/transcribe-2-pro:free", name: "Fish Audio: Transcribe 2 Pro", promptPrice: "0", completionPrice: "0"),
        ])
        plugin.selectModel("fish-audio/transcribe-2-pro:free")

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"text":"<|speaker:0|>Ich tippe [typing sound] gerade ［笑］  etwas\n【Stimme aus dem Lautsprecher】 ab. <|speaker:1|>Gut."}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 200)
                ),
            ])
        }

        let result = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)

        XCTAssertEqual(result.text, "Ich tippe gerade etwas ab. Gut.")
        let otherModel = OpenRouterPlugin.removingFishAudioTags(
            from: PluginTranscriptionResult(text: "<|speaker:0|>[Music] hello"),
            modelId: "openai/whisper-1"
        )
        XCTAssertEqual(otherModel.text, "<|speaker:0|>[Music] hello")
    }

    func testTranscribeRequestsAndParsesTimedSegments() async throws {
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": "openai/whisper-1"],
            secrets: ["api-key": "openrouter-key"]
        )
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(
                        #"{"text":"hello from openrouter","language":"en","segments":[{"id":0,"start":0.0,"end":1.25,"text":"hello from"},{"id":1,"start":1.25,"end":2.5,"text":"openrouter"}],"usage":{"cost":0.01}}"#.utf8
                    ),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 200)
                ),
            ])
        }

        let result = try await plugin.transcribe(
            audio: Self.audio(),
            language: "de",
            translate: false,
            prompt: "ignored dictionary terms"
        )

        XCTAssertEqual(result.text, "hello from openrouter")
        XCTAssertEqual(result.detectedLanguage, "en")
        XCTAssertEqual(result.segments.count, 2)
        XCTAssertEqual(result.segments[0].text, "hello from")
        XCTAssertEqual(result.segments[0].start, 0.0)
        XCTAssertEqual(result.segments[0].end, 1.25)
        XCTAssertEqual(result.segments[1].text, "openrouter")
        XCTAssertEqual(result.segments[1].start, 1.25)
        XCTAssertEqual(result.segments[1].end, 2.5)

        let request = try XCTUnwrap(store.sessions.first?.requestedRequests.first)
        XCTAssertEqual(request.url?.path, "/api/v1/audio/transcriptions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let body = try Self.jsonBody(from: request)
        XCTAssertEqual(body["model"] as? String, "openai/whisper-1")
        XCTAssertEqual(body["language"] as? String, "de")
        XCTAssertNil(body["prompt"])
        XCTAssertEqual(body["response_format"] as? String, "verbose_json")
        XCTAssertEqual(body["timestamp_granularities"] as? [String], ["segment"])
        let inputAudio = try XCTUnwrap(body["input_audio"] as? [String: Any])
        XCTAssertEqual(inputAudio["format"] as? String, "m4a")
    }

    func testMAITranscribe2SendsFlacOnFirstRequest() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.selectModel("microsoft/mai-transcribe-2")

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"text":"MAI transcript"}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 200)
                ),
            ])
        }

        let audio = Self.audio()
        let result = try await plugin.transcribe(audio: audio, language: "en", translate: false, prompt: nil)

        XCTAssertEqual(result.text, "MAI transcript")
        let requests = store.sessions.flatMap(\.requestedRequests)
        XCTAssertEqual(requests.count, 1)
        let body = try Self.jsonBody(from: XCTUnwrap(requests.first))
        XCTAssertEqual(body["model"] as? String, "microsoft/mai-transcribe-2")
        XCTAssertEqual(body["language"] as? String, "en")
        let inputAudio = try XCTUnwrap(body["input_audio"] as? [String: Any])
        XCTAssertEqual(inputAudio["format"] as? String, "flac")
        let encodedAudio = try XCTUnwrap(inputAudio["data"] as? String)
        let flacData = try XCTUnwrap(Data(base64Encoded: encodedAudio))
        XCTAssertEqual(try Self.decodedFlacSamples(flacData), Self.int16Samples(audio.samples))
    }

    func testFlacUploadIsLosslessSixteenBitAndSmallerThanWav() throws {
        // Longer than one 30 s encoder chunk, with a speech-like varying signal.
        let samples = (0..<(16_000 * 35)).map { index -> Float in
            let time = Float(index) / 16_000
            return 0.4 * sinf(2 * .pi * 220 * time) * (0.5 + 0.5 * sinf(2 * .pi * 3 * time))
        }

        let upload = try OpenRouterPlugin.flacUpload(from: samples)

        XCTAssertEqual(upload.format, "flac")
        XCTAssertEqual(upload.data.prefix(4), Data("fLaC".utf8))
        XCTAssertLessThan(upload.data.count, PluginWavEncoder.encode(samples).count)
        XCTAssertEqual(try Self.decodedFlacSamples(upload.data), Self.int16Samples(samples))
    }

    func testTranscriptionRequestDoesNotEscapeSlashesInBase64Audio() throws {
        let audioBytes = Data([0xFF, 0xFF, 0xFF])
        XCTAssertEqual(audioBytes.base64EncodedString(), "////")

        let request = try OpenRouterPlugin.makeTranscriptionRequest(
            uploadFile: PluginAudioUploadFile(data: audioBytes, filename: "audio.flac", contentType: "audio/flac", format: "flac"),
            apiKey: "openrouter-key",
            modelId: "microsoft/mai-transcribe-2",
            language: nil,
            timeout: 120
        )

        let bodyText = try XCTUnwrap(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(bodyText.contains(#""data":"////""#))
        XCTAssertTrue(bodyText.contains(#""model":"microsoft/mai-transcribe-2""#))
        XCTAssertFalse(bodyText.contains(#"\/"#))
    }

    func testChunkLengthKeepsEveryRequestWithinTheUpstreamTimeout() {
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "openai/whisper-1"), 300)
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "openai/gpt-4o-transcribe"), 300)
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "microsoft/mai-transcribe-2"), 300)
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "example/new-transcription-model"), 300)
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "fish-audio/transcribe-1-pro"), 300)
    }

    func testChunkLengthStaysBelowShorterProviderLimits() {
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "google/chirp-3"), 55)
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "assemblyai/universal-3-5-pro"), 115)
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "fish-audio/transcribe-1"), 180)
        XCTAssertEqual(OpenRouterPlugin.maximumChunkDuration(modelId: "qwen/qwen3-asr-flash-2026-02-10"), 230)
    }

    func testAssemblyAISplitsRecordingsLongerThanItsSyncLimit() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.selectModel("assemblyai/universal-3-5-pro")

        let url = "https://openrouter.ai/api/v1/audio/transcriptions"
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: ["first", "second", "third"].map { text in
                .success(Data(#"{"text":"\#(text)"}"#.utf8), Self.httpResponse(url: url, statusCode: 200))
            })
        }

        // Four minutes: three chunks below AssemblyAI's 120 seconds.
        let samples = [Float](repeating: 0.3, count: 16_000 * 240)
        let audio = AudioData(samples: samples, wavData: Data(), duration: 240)
        let result = try await plugin.transcribe(audio: audio, language: nil, translate: false, prompt: nil)

        XCTAssertEqual(result.text, "first second third")
        XCTAssertEqual(store.sessions.flatMap(\.requestedRequests).count, 3)
    }

    func testTranscribeSplitsLongRecordingsIntoFiveMinuteRequests() async throws {
        // A request that outlasts the provider's 60 s or an oversized body ends in
        // a 5xx or a lost connection, not in a 413 (#1538).
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": "openai/whisper-1"],
            secrets: ["api-key": "openrouter-key"]
        )
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        let url = "https://openrouter.ai/api/v1/audio/transcriptions"
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: ["first", "second", "third"].map { text in
                .success(
                    Data(#"{"text":" \#(text) ","language":"en","segments":[{"start":0.5,"end":1.5,"text":"\#(text)"}]}"#.utf8),
                    Self.httpResponse(url: url, statusCode: 200)
                )
            })
        }

        // Eleven minutes, three chunks.
        let samples = [Float](repeating: 0.3, count: 16_000 * 660)
        let audio = AudioData(samples: samples, wavData: Data(), duration: 660)
        let result = try await plugin.transcribe(audio: audio, language: "en", translate: false, prompt: nil)

        XCTAssertEqual(result.text, "first second third")
        XCTAssertEqual(result.detectedLanguage, "en")
        XCTAssertEqual(result.segments.map(\.text), ["first", "second", "third"])
        let starts = result.segments.map(\.start)
        XCTAssertEqual(starts[0], 0.5, accuracy: 0.0001)
        XCTAssertTrue(zip(starts, starts.dropFirst()).allSatisfy { $0 + 200 < $1 }, "\(starts)")

        let requests = store.sessions.flatMap(\.requestedRequests)
        XCTAssertEqual(requests.count, 3)
        for request in requests {
            let body = try Self.jsonBody(from: request)
            XCTAssertEqual(body["model"] as? String, "openai/whisper-1")
            XCTAssertEqual(body["language"] as? String, "en")
            let inputAudio = try XCTUnwrap(body["input_audio"] as? [String: Any])
            XCTAssertEqual(inputAudio["format"] as? String, "m4a")
            let audioData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(inputAudio["data"] as? String)))
            XCTAssertLessThan(audioData.count, 25 * 1_024 * 1_024)
        }
    }

    func testMAITranscribe2SplitsLongRecordingsIntoFlacChunks() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.selectModel("microsoft/mai-transcribe-2")

        let url = "https://openrouter.ai/api/v1/audio/transcriptions"
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(Data(#"{"text":"first"}"#.utf8), Self.httpResponse(url: url, statusCode: 200)),
                .success(Data(#"{"text":"second"}"#.utf8), Self.httpResponse(url: url, statusCode: 200)),
            ])
        }

        // Six minutes: one request before, two now.
        let samples = [Float](repeating: 0.3, count: 16_000 * 360)
        let audio = AudioData(samples: samples, wavData: Data(), duration: 360)
        let result = try await plugin.transcribe(audio: audio, language: nil, translate: false, prompt: nil)

        XCTAssertEqual(result.text, "first second")
        let requests = store.sessions.flatMap(\.requestedRequests)
        XCTAssertEqual(requests.count, 2)
        let uploadedAudio = try requests.map { request -> Data in
            let body = try Self.jsonBody(from: request)
            let inputAudio = try XCTUnwrap(body["input_audio"] as? [String: Any])
            XCTAssertEqual(inputAudio["format"] as? String, "flac")
            return try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(inputAudio["data"] as? String)))
        }
        // Each chunk carries only its own samples.
        let uploadedSampleCounts = try uploadedAudio.map { try Self.decodedFlacSamples($0).count }
        XCTAssertEqual(uploadedSampleCounts.reduce(0, +), samples.count)
        XCTAssertTrue(uploadedAudio.allSatisfy { $0.count < 25 * 1_024 * 1_024 })
    }

    func testPayloadTooLargeFailsWithoutRetry() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.selectModel("microsoft/mai-transcribe-2")

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [.success(
                Data(),
                Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 413)
            )])
        }

        do {
            _ = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)
            XCTFail("Expected fileTooLarge")
        } catch PluginTranscriptionError.fileTooLarge {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(store.sessions.flatMap(\.requestedRequests).count, 1)
    }

    func testTranscribeRetriesWithWavWhenM4AIsRejected() async throws {
        let host = try PluginTestHostServices(
            defaults: ["selectedModel": "openai/whisper-1"],
            secrets: ["api-key": "openrouter-key"]
        )
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"error":{"message":"unsupported audio format"}}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 415)
                ),
                .success(
                    Data(#"{"text":"fallback transcript"}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 200)
                ),
            ])
        }

        let result = try await plugin.transcribe(
            audio: Self.audio(),
            language: "de",
            translate: false,
            prompt: nil
        )

        XCTAssertEqual(result.text, "fallback transcript")
        let requests = store.sessions[0].requestedRequests
        XCTAssertEqual(requests.count, 2)
        let firstBody = try Self.jsonBody(from: requests[0])
        let firstAudio = try XCTUnwrap(firstBody["input_audio"] as? [String: Any])
        XCTAssertEqual(firstAudio["format"] as? String, "m4a")
        let retryBody = try Self.jsonBody(from: requests[1])
        let retryAudio = try XCTUnwrap(retryBody["input_audio"] as? [String: Any])
        XCTAssertEqual(retryAudio["format"] as? String, "wav")
        XCTAssertEqual(retryBody["model"] as? String, "openai/whisper-1")
        XCTAssertEqual(retryBody["language"] as? String, "de")
    }

    func testGenericProvider400RetriesOtherModelsWithWav() async throws {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        plugin.selectModel("example/new-transcription-model")
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(#"{"error":{"message":"Provider returned 400","code":400}}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 400)
                ),
                .success(
                    Data(#"{"text":"recovered transcript"}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 200)
                ),
            ])
        }

        let result = try await plugin.transcribe(audio: Self.audio(), language: "de", translate: false, prompt: nil)
        XCTAssertEqual(result.text, "recovered transcript")
        let requests = store.sessions.flatMap(\.requestedRequests)
        XCTAssertEqual(requests.count, 2)
        for (index, request) in requests.enumerated() {
            let body = try Self.jsonBody(from: request)
            XCTAssertEqual(body["model"] as? String, "example/new-transcription-model")
            XCTAssertEqual(body["language"] as? String, "de")
            let audio = try XCTUnwrap(body["input_audio"] as? [String: Any])
            XCTAssertEqual(audio["format"] as? String, index == 0 ? "m4a" : "wav")
        }
    }

    func testGenericProvider400DoesNotRetryWavAgain() async throws {
        for model in ["example/new-transcription-model", "microsoft/mai-transcribe-2"] {
            PluginHTTPClientTestHarness.reset()
            let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
            let plugin = OpenRouterPlugin()
            plugin.activate(host: host)
            plugin.selectModel(model)
            let store = PluginHTTPClientSessionStore()
            PluginHTTPClientTestHarness.configure { _ in
                store.makeSession(outcomes: Array(repeating: .success(
                    Data(#"{"error":{"message":"Provider returned 400","code":400}}"#.utf8),
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 400)
                ), count: 3))
            }
            do {
                _ = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)
                XCTFail("Expected provider error")
            } catch {
                guard case PluginTranscriptionError.apiError(let message) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(message, "HTTP 400: Provider returned 400")
            }
            // M4A for other models and FLAC for MAI-Transcribe each get one WAV retry.
            let formats = try store.sessions.flatMap(\.requestedRequests).map { request in
                let inputAudio = try XCTUnwrap(Self.jsonBody(from: request)["input_audio"] as? [String: Any])
                return inputAudio["format"] as? String
            }
            XCTAssertEqual(formats, [model == "microsoft/mai-transcribe-2" ? "flac" : "m4a", "wav"])
        }
    }

    func testExplicitRequestErrorsDoNotTriggerWavRetry() async throws {
        for (status, message) in [(400, "Model not found"), (401, "Invalid API key"), (403, "Forbidden"), (429, "Rate limited")] {
            PluginHTTPClientTestHarness.reset()
            let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
            let plugin = OpenRouterPlugin()
            plugin.activate(host: host)
            let store = PluginHTTPClientSessionStore()
            let responseData = try JSONSerialization.data(withJSONObject: ["error": ["message": message]])
            PluginHTTPClientTestHarness.configure { _ in
                store.makeSession(outcomes: [.success(
                    responseData,
                    Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: status)
                )])
            }
            do {
                _ = try await plugin.transcribe(audio: Self.audio(), language: nil, translate: false, prompt: nil)
                XCTFail("Expected HTTP \(status)")
            } catch {
                XCTAssertTrue(error is PluginTranscriptionError)
            }
            XCTAssertEqual(store.sessions.flatMap(\.requestedRequests).count, 1, "HTTP \(status)")
        }
    }

    func testTranscriptionHTTPErrorMapping() {
        XCTAssertThrowsError(try OpenRouterPlugin.validateTranscriptionResponse(
            data: Data(#"{"error":{"message":"bad key"}}"#.utf8),
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 401)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .invalidApiKey = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(try OpenRouterPlugin.validateTranscriptionResponse(
            data: Data(#"{"error":{"message":"slow down"}}"#.utf8),
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 429)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .rateLimited = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(try OpenRouterPlugin.validateTranscriptionResponse(
            data: Data(#"{"error":{"message":"server failed"}}"#.utf8),
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 500)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .apiError(let message) = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(message, "HTTP 500: server failed")
        }
    }

    func testTranscriptionRejectsHTMLSuccessBody() {
        let data = Data("<html><head><title>Proxy failure</title></head><body>secret</body></html>".utf8)

        XCTAssertThrowsError(try OpenRouterPlugin.validateTranscriptionResponse(
            data: data,
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 200)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .apiError(let message) = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("upstream returned an HTML error page"))
            XCTAssertTrue(message.contains("Proxy failure"))
            XCTAssertFalse(message.contains("secret"))
        }
    }

    func testTranscriptionBoundsExtractedJSONErrorMessage() {
        let providerMessage = String(repeating: "x", count: 700)
        let data = Data("{\"error\":{\"message\":\"\(providerMessage)\"}}".utf8)

        XCTAssertThrowsError(try OpenRouterPlugin.validateTranscriptionResponse(
            data: data,
            response: Self.httpResponse(url: "https://openrouter.ai/api/v1/audio/transcriptions", statusCode: 500)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .apiError(let message) = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.hasSuffix("(truncated from 700 bytes)"))
            XCTAssertLessThan(message.count, 580)
        }
    }

    private static func audio() -> AudioData {
        audio(duration: 1)
    }

    private static func audio(duration: TimeInterval) -> AudioData {
        let samples = [Float](repeating: 0.1, count: Int(16_000 * duration))
        return AudioData(samples: samples, wavData: PluginWavEncoder.encode(samples), duration: duration)
    }

    private static func elevenLabsNoVerbatim(in body: [String: Any]) -> Bool? {
        let provider = body["provider"] as? [String: Any]
        let options = provider?["options"] as? [String: Any]
        let elevenLabs = options?["elevenlabs"] as? [String: Any]
        return elevenLabs?["no_verbatim"] as? Bool
    }

    private static func m4aUpload() -> PluginAudioUploadFile {
        PluginAudioUploadFile(
            data: Data("m4a".utf8),
            filename: "audio.m4a",
            contentType: "audio/mp4",
            format: "m4a"
        )
    }

    // MARK: - Usage reporting

    func testProcessReportsTheUsageWithTheModelThatAnswered() async throws {
        // A router model such as openrouter/auto answers with the model it picked.
        let (reply, reports) = try await Self.processCollectingUsage(body: #"""
        {"model":"anthropic/claude-haiku-4.5","choices":[{"message":{"content":"Routed."}}],
         "usage":{"prompt_tokens":210,"completion_tokens":12,"total_tokens":222}}
        """#)

        XCTAssertEqual(reply, "Routed.")
        XCTAssertEqual(reports, [PluginLLMUsage(inputTokens: 210, outputTokens: 12, model: "anthropic/claude-haiku-4.5")])
    }

    func testProcessWithoutUsageReportsNothing() async throws {
        let (reply, reports) = try await Self.processCollectingUsage(
            body: #"{"choices":[{"message":{"content":"No usage."}}]}"#
        )

        XCTAssertEqual(reply, "No usage.")
        XCTAssertEqual(reports, [])
    }

    func testCutOffReplyFailsButReportsItsUsage() async throws {
        let (reply, reports) = try await Self.processCollectingUsage(body: #"""
        {"model":"openai/gpt-4o","choices":[{"message":{"content":"half a sen"},"finish_reason":"length"}],
         "usage":{"prompt_tokens":30,"completion_tokens":4096}}
        """#)

        XCTAssertNil(reply, "a cut-off reply must still fail")
        XCTAssertEqual(reports, [PluginLLMUsage(inputTokens: 30, outputTokens: 4096, model: "openai/gpt-4o")])
    }

    /// Runs one chat request answered with `body` and returns the reply (nil
    /// when the request failed) and the usage reported meanwhile.
    private static func processCollectingUsage(body: String) async throws -> (reply: String?, reports: [PluginLLMUsage]) {
        let host = try PluginTestHostServices(secrets: ["api-key": "openrouter-key"])
        let plugin = OpenRouterPlugin()
        plugin.activate(host: host)
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(Data(body.utf8), httpResponse(url: "https://openrouter.ai/api/v1/chat/completions", statusCode: 200)),
            ])
        }
        let collector = PluginLLMUsageCollector()
        let reply = try? await PluginLLMUsageReporting.$collector.withValue(collector) {
            try await plugin.process(systemPrompt: "System prompt", userText: "User text", model: nil)
        }
        return (reply, collector.reports)
    }

    private static func int16Samples(_ samples: [Float]) -> [Int16] {
        samples.map { Int16(max(-1.0, min(1.0, $0)) * 32767) }
    }

    private static func decodedFlacSamples(_ data: Data) throws -> [Int16] {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("openrouter-upload-test-\(UUID().uuidString).flac")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.int16ChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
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
