import Foundation
import os
import XCTest
import TypeWhisperPluginSDK
@_spi(Testing) import TypeWhisperPluginSDKTesting
@testable import GeminiPlugin

final class GeminiPluginTests: XCTestCase {
    private static let cachedLLMModelsKey = "fetchedLLMModels.v2"
    private static let cachedTranscriptionModelsKey = "fetchedTranscriptionModels.v2"
    private static let legacyCachedTranscriptionModelsKey = "fetchedTranscriptionModels.v1"
    private static let modelCatalogRefreshDateKey = "modelCatalogRefreshDate.v1"
    private static let selectedLLMModelKey = "selectedLLMModel"

    override func tearDown() {
        PluginHTTPClientTestHarness.reset()
        super.tearDown()
    }

    private static func cachedModelsData() throws -> Data {
        try JSONEncoder().encode([
            GeminiFetchedModel(id: "gemini-2.0-flash", displayName: "Gemini 2.0 Flash"),
            GeminiFetchedModel(id: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash"),
            GeminiFetchedModel(id: "gemini-flash-latest", displayName: "Gemini Flash Latest"),
        ])
    }

    private static func cachedTranscriptionModelsData() throws -> Data {
        try JSONEncoder().encode([
            GeminiFetchedTranscriptionModel(
                id: "gemini-3.5-transcribe",
                displayName: "Gemini 3.5 Transcribe",
                liveModelId: "gemini-3.5-transcribe-live"
            ),
        ])
    }

    private static func configuredDefaults(selectedModel: String? = nil) throws -> [String: Any] {
        var defaults: [String: Any] = [
            Self.cachedLLMModelsKey: try Self.cachedModelsData(),
            Self.cachedTranscriptionModelsKey: try Self.cachedTranscriptionModelsData(),
            Self.modelCatalogRefreshDateKey: Date(),
        ]
        if let selectedModel {
            defaults["selectedModel"] = selectedModel
        }
        return defaults
    }

    func testLiveCheckoutRejectsSessionInvalidatedBeforeHandover() async throws {
        let changes: [(String, Bool, @Sendable (GeminiPlugin, PluginTestHostServices) -> Void)] = [
            ("key", true, { plugin, _ in plugin.setApiKey("replacement-key") }),
            ("key removal", true, { plugin, _ in plugin.removeApiKey() }),
            ("model", true, { plugin, _ in plugin.selectModel("gemini-test-transcribe") }),
            ("mode", true, { plugin, _ in plugin.setTranscriptionMode(.smart) }),
            ("deactivation", true, { plugin, _ in plugin.deactivate() }),
            ("activation", true, { plugin, host in plugin.activate(host: host) }),
            ("unchanged settings", false, { plugin, _ in
                plugin.setApiKey("test-key")
                plugin.selectModel("gemini-3.5-transcribe")
                plugin.setTranscriptionMode(.verbatim)
            }),
        ]
        for (name, shouldReject, change) in changes {
            var defaults = try Self.configuredDefaults(selectedModel: "gemini-3.5-transcribe")
            defaults[Self.cachedTranscriptionModelsKey] = try JSONEncoder().encode([
                GeminiFetchedTranscriptionModel(
                    id: "gemini-3.5-transcribe", displayName: nil, liveModelId: "gemini-3.5-transcribe-live"
                ),
                GeminiFetchedTranscriptionModel(
                    id: "gemini-test-transcribe", displayName: nil, liveModelId: "gemini-test-transcribe-live"
                ),
            ])
            let host = try PluginTestHostServices(defaults: defaults, secrets: ["api-key": "test-key"])
            let socket = GeminiTestWebSocket()
            let session = try await GeminiLiveTranscriptionSession.connect(
                apiKey: "test-key", modelId: "gemini-3.5-transcribe-live", mode: .verbatim,
                languageCodes: [], customVocabulary: [], socket: socket
            )
            let beforeReturn = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
            let plugin = GeminiPlugin(liveSessionCheckout: { _, _, _ in
                // Simulate checkout winning the race with the old pool's asynchronous shutdown.
                beforeReturn.withLock { $0 }?()
                return session
            })
            plugin.activate(host: host)
            beforeReturn.withLock { $0 = { change(plugin, host) } }
            defer {
                beforeReturn.withLock { $0 = nil }
                plugin.deactivate()
            }
            do {
                let returned = try await plugin.createLiveTranscriptionSession(
                    language: "en", translate: false, prompt: nil, onProgress: { _ in true }
                )
                XCTAssertFalse(shouldReject, "Stale session returned after \(name)")
                XCTAssertTrue(returned as? GeminiLiveTranscriptionSession === session)
            } catch is CancellationError {
                XCTAssertTrue(shouldReject, "Valid session rejected for \(name)")
            }
            XCTAssertEqual(socket.isClosed, shouldReject, "Socket cleanup after \(name)")
            await session.cancel()
        }
    }

    func testPreferredModelIdReflectsSelectedLLMModel() throws {
        let host = try PluginTestHostServices()
        let plugin = GeminiPlugin()
        plugin.activate(host: host)

        XCTAssertNil(
            (plugin as? LLMModelSelectable)?.preferredModelId ?? nil,
            "preferredModelId must be nil until the user selects a model"
        )

        let target = try XCTUnwrap(plugin.supportedModels.first?.id)
        plugin.selectLLMModel(target)

        let preferred = (plugin as? LLMModelSelectable)?.preferredModelId
        XCTAssertEqual(preferred, target)
    }

    func testFreshActivationDoesNotExposeOrPersistOldestFetchedModel() throws {
        let host = try PluginTestHostServices(
            defaults: [Self.cachedLLMModelsKey: try Self.cachedModelsData()]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.supportedModels.first?.id, "gemini-2.0-flash")
        XCTAssertNil(
            (plugin as? LLMModelSelectable)?.preferredModelId ?? nil,
            "fresh activation must not expose the alphabetically-oldest fetched model as a preference"
        )
        XCTAssertNil(
            host.userDefault(forKey: Self.selectedLLMModelKey),
            "fresh activation must not persist a model the user never selected"
        )
    }

    func testInvalidStoredSelectionIsNotReplacedByOldestFetchedModel() throws {
        let host = try PluginTestHostServices(
            defaults: [
                Self.cachedLLMModelsKey: try Self.cachedModelsData(),
                Self.selectedLLMModelKey: "gemini-removed-model",
            ]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)

        XCTAssertNil(
            (plugin as? LLMModelSelectable)?.preferredModelId ?? nil,
            "a stale selection must not be normalized into a fallback preference"
        )
        XCTAssertEqual(
            host.userDefault(forKey: Self.selectedLLMModelKey) as? String,
            "gemini-removed-model",
            "the stored selection is kept so it can re-validate if the model reappears"
        )
    }

    func testDefaultModelIdPrefersCuratedAliasOverOldestFetchedModel() throws {
        let host = try PluginTestHostServices(
            defaults: [Self.cachedLLMModelsKey: try Self.cachedModelsData()]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(
            (plugin as? LLMModelSelectable)?.defaultModelId,
            "gemini-flash-latest",
            "the host-visible default must be the curated alias, not the retired alphabetically-first model"
        )
    }

    func testValidStoredSelectionSurvivesActivation() throws {
        let host = try PluginTestHostServices(
            defaults: [
                Self.cachedLLMModelsKey: try Self.cachedModelsData(),
                Self.selectedLLMModelKey: "gemini-2.5-flash",
            ]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(
            (plugin as? LLMModelSelectable)?.preferredModelId,
            "gemini-2.5-flash"
        )
    }

    func testTranscriptionCapabilitiesAndDefaultModels() throws {
        let host = try PluginTestHostServices()
        let plugin = GeminiPlugin()
        plugin.activate(host: host)

        XCTAssertEqual(plugin.providerId, "gemini")
        XCTAssertEqual(plugin.providerDisplayName, "Gemini")
        XCTAssertFalse(plugin.supportsTranslation)
        XCTAssertTrue(plugin.supportsStreaming)
        XCTAssertEqual(plugin.dictionaryTermsSupport, .supported)
        XCTAssertEqual(plugin.dictionaryTermsBudget.maxTerms, 1_000)
        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-1")
        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["gemini-transcribe-1", "gemini-3.5-transcribe"])
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "gemini-transcribe-1")
    }

    func testStoredGemini35SelectionStaysWhenTranscribe1IsTheDefault() throws {
        let host = try PluginTestHostServices(defaults: ["selectedModel": "gemini-3.5-transcribe"])
        let plugin = GeminiPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "gemini-3.5-transcribe")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "gemini-3.5-transcribe")
        XCTAssertTrue(plugin.supportsStreaming)
        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["gemini-transcribe-1", "gemini-3.5-transcribe"])

        plugin.selectModel("gemini-transcribe-1")

        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-1")
        XCTAssertTrue(plugin.supportsStreaming)
    }

    func testTranscriptionModeDefaultsToVerbatimForMissingOrInvalidSettings() throws {
        for storedValue: Any? in [nil, "unknown", 42] {
            var defaults = try Self.configuredDefaults()
            defaults["transcriptionMode"] = storedValue
            let host = try PluginTestHostServices(defaults: defaults)
            let plugin = GeminiPlugin()
            plugin.activate(host: host)
            defer { plugin.deactivate() }

            XCTAssertEqual(plugin.transcriptionMode, .verbatim)
        }
    }

    func testTranscriptionModePersistsAndRestoresBothChoices() throws {
        let host = try PluginTestHostServices(defaults: Self.configuredDefaults())
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        for mode in [GeminiTranscriptionMode.smart, .verbatim] {
            plugin.setTranscriptionMode(mode)
            XCTAssertEqual(plugin.transcriptionMode, mode)
            XCTAssertEqual(host.userDefault(forKey: "transcriptionMode") as? String, mode.rawValue)

            let restoredPlugin = GeminiPlugin()
            restoredPlugin.activate(host: host)
            XCTAssertEqual(restoredPlugin.transcriptionMode, mode)
            restoredPlugin.deactivate()
        }
    }

    func testUnsupportedFlashSelectionFallsBackAndPersistsDefault() throws {
        let host = try PluginTestHostServices()
        let plugin = GeminiPlugin()
        plugin.activate(host: host)

        plugin.selectModel("gemini-2.5-flash")

        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-1")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "gemini-transcribe-1")
    }

    func testUnsupportedFlashSelectionCannotDisableDedicatedStreaming() throws {
        let host = try PluginTestHostServices()
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        let notificationsBeforeSelection = host.capabilitiesChangedCount

        XCTAssertTrue(plugin.supportsStreaming)
        plugin.selectModel("gemini-flash-lite-latest")
        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-1")
        XCTAssertTrue(plugin.supportsStreaming)
        XCTAssertEqual(host.capabilitiesChangedCount, notificationsBeforeSelection + 1)
    }

    /// Plugin 1.1.9 cached Transcribe 1 without its Live model.
    private static func plugin119CacheData() throws -> Data {
        try JSONEncoder().encode([
            GeminiFetchedTranscriptionModel(
                id: "gemini-3.5-transcribe",
                displayName: "Gemini 3.5 Transcribe"
            ),
            GeminiFetchedTranscriptionModel(
                id: "gemini-transcribe-1",
                displayName: "Gemini Transcribe 1"
            ),
        ])
    }

    func testCacheFromPlugin119KeepsTheLiveModelsOfKnownModels() throws {
        let host = try PluginTestHostServices(defaults: [
            Self.legacyCachedTranscriptionModelsKey: try Self.plugin119CacheData(),
            "selectedModel": "gemini-transcribe-1",
        ])
        let plugin = GeminiPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-1")
        XCTAssertTrue(plugin.supportsStreaming)

        plugin.selectModel("gemini-3.5-transcribe")

        XCTAssertTrue(plugin.supportsStreaming)
    }

    func testCatalogListingAModelWithoutItsLiveModelTurnsOffStreaming() async throws {
        let usedLiveModels = OSAllocatedUnfairLock(initialState: [String]())
        let host = try PluginTestHostServices(
            defaults: [
                Self.legacyCachedTranscriptionModelsKey: try Self.plugin119CacheData(),
                "selectedModel": "gemini-transcribe-1",
            ],
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin(
            modelCatalogRecheckInterval: .seconds(3_600),
            now: { Date() },
            fetchModelCatalog: { _ in
                GeminiModelCatalog(
                    llmModels: [],
                    transcriptionModels: [
                        GeminiFetchedTranscriptionModel(id: "gemini-3.5-transcribe", displayName: nil),
                        GeminiFetchedTranscriptionModel(id: "gemini-transcribe-1", displayName: nil),
                    ]
                )
            },
            liveSessionCheckout: { _, configuration, _ in
                usedLiveModels.withLock { $0.append(configuration.modelId) }
                throw CancellationError()
            }
        )
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        XCTAssertTrue(plugin.supportsStreaming, "The 1.1.9 cache keeps the Live model until the catalog loads")

        await plugin.refreshModelCatalogIfNeeded()?.value

        XCTAssertNil(host.userDefault(forKey: Self.legacyCachedTranscriptionModelsKey))
        XCTAssertNotNil(host.userDefault(forKey: Self.cachedTranscriptionModelsKey) as? Data)
        for modelId in ["gemini-transcribe-1", "gemini-3.5-transcribe"] {
            plugin.selectModel(modelId)
            XCTAssertFalse(plugin.supportsStreaming, modelId)
            do {
                _ = try await plugin.createLiveTranscriptionSession(
                    language: "en", translate: false, prompt: nil, onProgress: { _ in true }
                )
                XCTFail("A Live session started for \(modelId)")
            } catch let error as PluginTranscriptionError {
                guard case .apiError = error else { return XCTFail("\(modelId): \(error)") }
            }
        }
        XCTAssertEqual(usedLiveModels.withLock { $0 }, [])
    }

    func testTranscriptionModelWithoutListedLiveModelDoesNotStream() throws {
        let cachedTranscriptionModels = try JSONEncoder().encode([
            GeminiFetchedTranscriptionModel(
                id: "gemini-transcribe-2",
                displayName: "Gemini Transcribe 2"
            ),
        ])
        let host = try PluginTestHostServices(defaults: [
            Self.cachedTranscriptionModelsKey: cachedTranscriptionModels,
            "selectedModel": "gemini-transcribe-2",
            Self.modelCatalogRefreshDateKey: Date(),
        ])
        let plugin = GeminiPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-2")
        XCTAssertFalse(plugin.supportsStreaming)
        // Without a live session, TypeWhisper transcribes the whole recording
        // instead of using the batch preview as the transcript.
        XCTAssertTrue(plugin is any LiveTranscriptionModelSupportProviding)
        XCTAssertNil(plugin.liveTranscriptionPlugin(forModelId: nil))
        XCTAssertNil(plugin.liveTranscriptionPlugin(forModelId: "gemini-transcribe-2"))
        XCTAssertNil(plugin.liveTranscriptionPlugin(forModelId: "retired-gemini-stt"))
        XCTAssertNotNil(plugin.liveTranscriptionPlugin(forModelId: "gemini-transcribe-1"))
        XCTAssertNotNil(plugin.liveTranscriptionPlugin(forModelId: "gemini-3.5-transcribe"))
    }

    func testInvalidStoredTranscriptionModelFallsBackAndPersistsDefault() throws {
        let host = try PluginTestHostServices(defaults: ["selectedModel": "retired-gemini-stt"])
        let plugin = GeminiPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-1")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "gemini-transcribe-1")
    }

    func testCachedFlashModelsAreRemovedAndStoredSelectionMigrates() throws {
        let cachedModels = try JSONEncoder().encode([
            GeminiFetchedTranscriptionModel(
                id: "gemini-3.5-transcribe",
                displayName: "Gemini 3.5 Transcribe",
                liveModelId: "gemini-3.5-transcribe-live"
            ),
            GeminiFetchedTranscriptionModel(
                id: "gemini-2.5-flash",
                displayName: "Gemini 2.5 Flash"
            ),
        ])
        let host = try PluginTestHostServices(defaults: [
            Self.cachedTranscriptionModelsKey: cachedModels,
            "selectedModel": "gemini-2.5-flash",
            Self.modelCatalogRefreshDateKey: Date(),
        ])
        let plugin = GeminiPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.transcriptionModels.map(\.id), ["gemini-transcribe-1", "gemini-3.5-transcribe"])
        XCTAssertEqual(plugin.selectedModelId, "gemini-transcribe-1")
        XCTAssertEqual(host.userDefault(forKey: "selectedModel") as? String, "gemini-transcribe-1")
        let cleanedCache = try XCTUnwrap(
            host.userDefault(forKey: Self.cachedTranscriptionModelsKey) as? Data
        )
        XCTAssertEqual(
            try JSONDecoder().decode([GeminiFetchedTranscriptionModel].self, from: cleanedCache)
                .map(\.id),
            ["gemini-3.5-transcribe"]
        )
    }

    func testNativeModelCatalogSeparatesChatAndTranscriptionModels() throws {
        let response = Data(
            """
            {
              "models": [
                {
                  "name": "models/gemini-2.5-pro",
                  "displayName": "Gemini 2.5 Pro",
                  "supportedGenerationMethods": ["generateContent"]
                },
                {
                  "name": "models/gemini-3.5-transcribe",
                  "displayName": "Gemini 3.5 Transcribe"
                },
                {
                  "name": "models/gemini-3.5-transcribe-live",
                  "displayName": "Gemini 3.5 Transcribe Live"
                },
                {
                  "name": "models/gemini-2.5-flash-image",
                  "displayName": "Gemini Image",
                  "supportedGenerationMethods": ["generateContent"]
                }
              ]
            }
            """.utf8
        )

        let catalog = try GeminiPlugin.decodeModelCatalog(from: response)

        XCTAssertEqual(catalog.llmModels.map(\.id), ["gemini-2.5-pro"])
        XCTAssertEqual(catalog.transcriptionModels.map(\.id), ["gemini-3.5-transcribe"])
        XCTAssertEqual(
            catalog.transcriptionModels.first?.liveModelId,
            "gemini-3.5-transcribe-live"
        )
    }

    func testModelCatalogPairsLiveModelsOfBothNamingSchemes() throws {
        let response = Data(
            """
            {
              "models": [
                { "name": "models/gemini-3.5-transcribe", "displayName": "Gemini 3.5 Transcribe" },
                { "name": "models/gemini-transcribe-1", "displayName": "Gemini Transcribe 1" },
                { "name": "models/gemini-transcribe-2", "displayName": "Gemini Transcribe 2" },
                { "name": "models/gemini-4-transcribe", "displayName": "Gemini 4 Transcribe" },
                { "name": "models/gemini-3.5-transcribe-live", "displayName": "Gemini 3.5 Transcribe Live" },
                { "name": "models/gemini-transcribe-live-1", "displayName": "Gemini Transcribe Live 1" }
              ]
            }
            """.utf8
        )

        let catalog = try GeminiPlugin.decodeModelCatalog(from: response)

        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: catalog.transcriptionModels.map { ($0.id, $0.liveModelId ?? "none") }),
            [
                "gemini-3.5-transcribe": "gemini-3.5-transcribe-live",
                "gemini-4-transcribe": "none",
                "gemini-transcribe-1": "gemini-transcribe-live-1",
                "gemini-transcribe-2": "none",
            ]
        )
    }

    private static let transcribe1Catalog = GeminiModelCatalog(
        llmModels: [GeminiFetchedModel(id: "gemini-flash-latest", displayName: "Gemini Flash Latest")],
        transcriptionModels: [
            GeminiFetchedTranscriptionModel(
                id: "gemini-3.5-transcribe",
                displayName: "Gemini 3.5 Transcribe",
                liveModelId: "gemini-3.5-transcribe-live"
            ),
            GeminiFetchedTranscriptionModel(
                id: "gemini-transcribe-1",
                displayName: "Gemini Transcribe 1",
                liveModelId: "gemini-transcribe-live-1"
            ),
        ]
    )

    private static func dayOldCatalogHost(refreshedAt date: Date) throws -> PluginTestHostServices {
        try PluginTestHostServices(
            defaults: [
                Self.cachedTranscriptionModelsKey: try Self.cachedTranscriptionModelsData(),
                Self.modelCatalogRefreshDateKey: date,
            ],
            secrets: ["api-key": "gemini-key"]
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    func testRunningPluginReloadsCatalogOnceItIsADayOld() async throws {
        let start = Date()
        let clock = OSAllocatedUnfairLock(initialState: start)
        let fetchedKeys = OSAllocatedUnfairLock(initialState: [String]())
        let host = try Self.dayOldCatalogHost(refreshedAt: start)
        let plugin = GeminiPlugin(
            modelCatalogRecheckInterval: .milliseconds(10),
            now: { clock.withLock { $0 } },
            fetchModelCatalog: { apiKey in
                let attempt = fetchedKeys.withLock { $0.append(apiKey); return $0.count }
                // The first reload fails, as when the Mac is offline.
                return attempt == 1 ? .empty : Self.transcribe1Catalog
            }
        )
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        XCTAssertTrue(plugin.runsModelCatalogRechecks)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fetchedKeys.withLock { $0 }, [], "A catalog younger than a day stays")

        let dayLater = start.addingTimeInterval(25 * 60 * 60)
        clock.withLock { $0 = dayLater }
        try await waitUntil {
            host.userDefault(forKey: Self.modelCatalogRefreshDateKey) as? Date == dayLater
        }

        XCTAssertEqual(fetchedKeys.withLock { $0 }, ["gemini-key", "gemini-key"])
        let cachedData = try XCTUnwrap(host.userDefault(forKey: Self.cachedTranscriptionModelsKey) as? Data)
        XCTAssertEqual(
            try JSONDecoder().decode([GeminiFetchedTranscriptionModel].self, from: cachedData).map(\.id),
            ["gemini-3.5-transcribe", "gemini-transcribe-1"]
        )
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fetchedKeys.withLock { $0.count }, 2, "The reloaded catalog is fresh again")
    }

    func testModelCatalogRechecksStopOnDeactivationAndKeyRemoval() async throws {
        for stop in ["deactivation", "key removal"] {
            let start = Date()
            let clock = OSAllocatedUnfairLock(initialState: start)
            let fetchedKeys = OSAllocatedUnfairLock(initialState: [String]())
            let host = try Self.dayOldCatalogHost(refreshedAt: start)
            let plugin = GeminiPlugin(
                modelCatalogRecheckInterval: .milliseconds(10),
                now: { clock.withLock { $0 } },
                fetchModelCatalog: { apiKey in
                    fetchedKeys.withLock { $0.append(apiKey) }
                    return Self.transcribe1Catalog
                }
            )
            plugin.activate(host: host)
            XCTAssertTrue(plugin.runsModelCatalogRechecks, stop)

            if stop == "deactivation" {
                plugin.deactivate()
            } else {
                plugin.removeApiKey()
            }
            XCTAssertFalse(plugin.runsModelCatalogRechecks, stop)
            clock.withLock { $0 = start.addingTimeInterval(25 * 60 * 60) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(fetchedKeys.withLock { $0 }, [], "No reload after \(stop)")

            if stop == "key removal" {
                plugin.setApiKey("new-gemini-key")
                XCTAssertTrue(plugin.runsModelCatalogRechecks)
                try await waitUntil { fetchedKeys.withLock { $0 } == ["new-gemini-key"] }
                plugin.deactivate()
            }
        }
    }

    func testStaleCatalogReloadsOnRequestAndSharesTheRunningReload() async throws {
        let start = Date()
        let clock = OSAllocatedUnfairLock(initialState: start)
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)
        let host = try Self.dayOldCatalogHost(refreshedAt: start)
        let plugin = GeminiPlugin(
            modelCatalogRecheckInterval: .seconds(3_600),
            now: { clock.withLock { $0 } },
            fetchModelCatalog: { _ in
                fetchCount.withLock { $0 += 1 }
                try? await Task.sleep(for: .milliseconds(50))
                return Self.transcribe1Catalog
            }
        )
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        XCTAssertNil(plugin.refreshModelCatalogIfNeeded(), "A catalog younger than a day stays")

        clock.withLock { $0 = start.addingTimeInterval(25 * 60 * 60) }
        let refresh = try XCTUnwrap(plugin.refreshModelCatalogIfNeeded())
        XCTAssertEqual(plugin.refreshModelCatalogIfNeeded(), refresh)
        await refresh.value

        XCTAssertEqual(fetchCount.withLock { $0 }, 1)
        XCTAssertNil(plugin.refreshModelCatalogIfNeeded(), "The reloaded catalog is fresh again")
        plugin.selectModel("gemini-transcribe-1")
        XCTAssertTrue(plugin.supportsStreaming)
    }

    func testCatalogRefreshUsesTheKeyStoredWhenItStarts() async throws {
        let start = Date()
        let clock = OSAllocatedUnfairLock(initialState: start)
        let fetchedKeys = OSAllocatedUnfairLock(initialState: [String]())
        let duringStalenessCheck = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let host = try Self.dayOldCatalogHost(refreshedAt: start)
        let plugin = GeminiPlugin(
            modelCatalogRecheckInterval: .seconds(3_600),
            now: {
                duringStalenessCheck.withLock { action in
                    defer { action = nil }
                    return action
                }?()
                return clock.withLock { $0 }
            },
            fetchModelCatalog: { key in
                fetchedKeys.withLock { $0.append(key) }
                return Self.transcribe1Catalog
            }
        )
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        // The key changes after the refresh looked at it and before it registered.
        clock.withLock { $0 = start.addingTimeInterval(25 * 60 * 60) }
        duringStalenessCheck.withLock { $0 = { plugin.setApiKey("new-key") } }
        let refresh = try XCTUnwrap(plugin.refreshModelCatalogIfNeeded())
        await refresh.value

        XCTAssertEqual(fetchedKeys.withLock { $0 }, ["new-key"])
    }

    func testCatalogRefreshDoesNotStartWhenThePluginDeactivatesMeanwhile() async throws {
        let start = Date()
        let clock = OSAllocatedUnfairLock(initialState: start)
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)
        let duringStalenessCheck = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let host = try Self.dayOldCatalogHost(refreshedAt: start)
        let plugin = GeminiPlugin(
            modelCatalogRecheckInterval: .seconds(3_600),
            now: {
                duringStalenessCheck.withLock { action in
                    defer { action = nil }
                    return action
                }?()
                return clock.withLock { $0 }
            },
            fetchModelCatalog: { _ in
                fetchCount.withLock { $0 += 1 }
                return Self.transcribe1Catalog
            }
        )
        plugin.activate(host: host)

        // The plugin deactivates after the refresh looked at the host and
        // before it registered.
        clock.withLock { $0 = start.addingTimeInterval(25 * 60 * 60) }
        duringStalenessCheck.withLock { $0 = { plugin.deactivate() } }
        let refresh = plugin.refreshModelCatalogIfNeeded()
        await refresh?.value

        XCTAssertNil(refresh)
        XCTAssertEqual(fetchCount.withLock { $0 }, 0)
    }

    func testModelCatalogFetchFollowsPagination() async throws {
        let host = try PluginTestHostServices(
            defaults: try Self.configuredDefaults(),
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(
                        """
                        {
                          "models": [{
                            "name": "models/gemini-2.5-pro",
                            "displayName": "Gemini 2.5 Pro",
                            "supportedGenerationMethods": ["generateContent"]
                          }],
                          "nextPageToken": "page-two"
                        }
                        """.utf8
                    ),
                    Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/models", statusCode: 200)
                ),
                .success(
                    Data(
                        """
                        {
                          "models": [
                            { "name": "models/gemini-3.5-transcribe", "displayName": "Gemini 3.5 Transcribe" },
                            { "name": "models/gemini-3.5-transcribe-live", "displayName": "Gemini 3.5 Transcribe Live" }
                          ]
                        }
                        """.utf8
                    ),
                    Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/models", statusCode: 200)
                ),
            ])
        }

        let catalog = await plugin.fetchModelCatalog()

        XCTAssertEqual(catalog.llmModels.map(\.id), ["gemini-2.5-pro"])
        XCTAssertEqual(catalog.transcriptionModels.map(\.id), ["gemini-3.5-transcribe"])
        let requests = try XCTUnwrap(store.sessions.first).requestedRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(requests[0].url), resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "pageSize" })?.value,
            "1000"
        )
        XCTAssertEqual(
            URLComponents(url: try XCTUnwrap(requests[1].url), resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "pageToken" })?.value,
            "page-two"
        )
    }

    func testModelCatalogFetchRejectsRepeatedPaginationToken() async throws {
        let host = try PluginTestHostServices(
            defaults: try Self.configuredDefaults(),
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        let page = Data(
            """
            {
              "models": [{
                "name": "models/gemini-2.5-pro",
                "displayName": "Gemini 2.5 Pro",
                "supportedGenerationMethods": ["generateContent"]
              }],
              "nextPageToken": "repeated-page"
            }
            """.utf8
        )
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    page,
                    Self.httpResponse(
                        url: "https://generativelanguage.googleapis.com/v1beta/models",
                        statusCode: 200
                    )
                ),
                .success(
                    page,
                    Self.httpResponse(
                        url: "https://generativelanguage.googleapis.com/v1beta/models",
                        statusCode: 200
                    )
                ),
            ])
        }

        let catalog = await plugin.fetchModelCatalog()

        XCTAssertTrue(catalog.isEmpty)
        XCTAssertEqual(try XCTUnwrap(store.sessions.first).requestedRequests.count, 2)
    }

    func testActivationAutomaticallyRefreshesAndCachesModelCatalog() async throws {
        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            store.makeSession(outcomes: [
                .success(
                    Data(
                        """
                        {
                          "models": [
                            {
                              "name": "models/gemini-2.5-pro",
                              "displayName": "Gemini 2.5 Pro",
                              "supportedGenerationMethods": ["generateContent"]
                            },
                            { "name": "models/gemini-3.5-transcribe", "displayName": "Gemini 3.5 Transcribe" },
                            { "name": "models/gemini-3.5-transcribe-live", "displayName": "Gemini 3.5 Transcribe Live" }
                          ]
                        }
                        """.utf8
                    ),
                    Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/models", statusCode: 200)
                ),
            ])
        }

        let host = try PluginTestHostServices(secrets: ["api-key": "gemini-key"])
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        for _ in 0..<40 where host.userDefault(forKey: Self.modelCatalogRefreshDateKey) == nil {
            try await Task.sleep(for: .milliseconds(25))
        }

        let llmData = try XCTUnwrap(host.userDefault(forKey: Self.cachedLLMModelsKey) as? Data)
        let transcriptionData = try XCTUnwrap(
            host.userDefault(forKey: Self.cachedTranscriptionModelsKey) as? Data
        )
        XCTAssertEqual(
            try JSONDecoder().decode([GeminiFetchedModel].self, from: llmData).map(\.id),
            ["gemini-2.5-pro"]
        )
        XCTAssertEqual(
            try JSONDecoder().decode([GeminiFetchedTranscriptionModel].self, from: transcriptionData)
                .map(\.id),
            ["gemini-3.5-transcribe"]
        )
        XCTAssertEqual(store.sessions.first?.requestedRequests.first?.url?.path, "/v1beta/models")
    }

    func testDedicatedTranscriptionRequestsUseFilesAndInteractionsAPIs() throws {
        let upload = Self.m4aUpload()
        let startRequest = try GeminiPlugin.makeFileUploadStartRequest(
            uploadFile: upload,
            apiKey: "gemini-key"
        )

        XCTAssertEqual(startRequest.url?.path, "/upload/v1beta/files")
        XCTAssertEqual(startRequest.value(forHTTPHeaderField: "x-goog-api-key"), "gemini-key")
        XCTAssertEqual(startRequest.value(forHTTPHeaderField: "X-Goog-Upload-Protocol"), "resumable")
        XCTAssertEqual(startRequest.value(forHTTPHeaderField: "X-Goog-Upload-Command"), "start")
        XCTAssertEqual(
            (try Self.jsonBody(from: startRequest)["file"] as? [String: String])?["display_name"],
            "audio.m4a"
        )

        let uploadRequest = GeminiPlugin.makeFileUploadRequest(
            uploadFile: upload,
            uploadURL: URL(string: "https://upload.example.test/session")!
        )
        XCTAssertEqual(uploadRequest.httpBody, upload.data)
        XCTAssertEqual(uploadRequest.value(forHTTPHeaderField: "X-Goog-Upload-Command"), "upload, finalize")

        let interactionRequest = try GeminiPlugin.makeDedicatedTranscriptionRequest(
            audio: .uploaded(GeminiUploadedFile(
                name: "files/audio-123",
                uri: "https://generativelanguage.googleapis.com/v1beta/files/audio-123",
                mimeType: "audio/mp4"
            )),
            apiKey: "gemini-key",
            modelId: "gemini-3.5-transcribe",
            mode: .smart,
            language: " de ",
            prompt: "TypeWhisper, Gemini",
            timeout: 900
        )

        XCTAssertEqual(interactionRequest.url?.path, "/v1beta/interactions")
        XCTAssertEqual(interactionRequest.timeoutInterval, 900)
        let body = try Self.jsonBody(from: interactionRequest)
        XCTAssertEqual(body["model"] as? String, "gemini-3.5-transcribe")
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.first?["type"] as? String, "audio")
        XCTAssertEqual(input.first?["uri"] as? String, "https://generativelanguage.googleapis.com/v1beta/files/audio-123")
        XCTAssertEqual(input.first?["mime_type"] as? String, "audio/mp4")
        let generationConfig = try XCTUnwrap(body["generation_config"] as? [String: Any])
        let transcriptionConfig = try XCTUnwrap(
            generationConfig["transcription_config"] as? [String: Any]
        )
        XCTAssertEqual(transcriptionConfig["mode"] as? String, "smart")
        XCTAssertEqual(transcriptionConfig["language_codes"] as? [String], ["de-DE"])
        XCTAssertEqual(transcriptionConfig["custom_vocabulary"] as? [String], ["TypeWhisper", "Gemini"])
    }

    func testTranscriptionLanguageCodesUseGeminiBCP47Locales() {
        let codes = GeminiPlugin.resolvedLanguageCodes(
            from: PluginLanguageSelection(
                requestedLanguage: " de ",
                languageHints: ["en_GB", "no", "de-DE", "auto"]
            )
        )

        XCTAssertEqual(codes, ["de-DE", "en-GB", "nb-NO"])
        XCTAssertNil(GeminiPlugin.resolvedTranscriptionLanguageCode("auto"))
        XCTAssertEqual(
            GeminiPlugin.resolvedTranscriptionLanguageCode("zh"),
            "cmn-Hans-CN"
        )
    }

    func testDedicatedTranscriptionResponseParsesOutputText() throws {
        let data = Data(#"{"status":"completed","output_text":" hello from transcribe \n"}"#.utf8)
        XCTAssertEqual(try GeminiPlugin.parseDedicatedTranscriptionResponse(data), "hello from transcribe")
    }

    func testDedicatedTranscribeSplitsRecordingsLongerThanHalfAnHour() async throws {
        let host = try PluginTestHostServices(
            defaults: try Self.configuredDefaults(selectedModel: "gemini-3.5-transcribe"),
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        // Each chunk is small enough to go inline.
        let outcomes: [PluginHTTPClientTestOutcome] = ["first half", "second half"].map { transcript in
            .success(
                Data(#"{"output_text":"\#(transcript)"}"#.utf8),
                Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/interactions", statusCode: 200)
            )
        }
        let session = PluginHTTPClientMockSession(outcomes: outcomes)
        PluginHTTPClientTestHarness.configure { _ in session }

        // 31 minutes, more than one chunk.
        let duration: TimeInterval = 31 * 60
        let samples = [Float](repeating: 0.3, count: Int(duration) * 16_000)
        let result = try await plugin.transcribe(
            audio: AudioData(samples: samples, wavData: Data(), duration: duration),
            language: "en-US",
            translate: false,
            prompt: nil
        )

        XCTAssertEqual(GeminiPlugin.dedicatedTranscriptionChunkDuration, 1_800)
        XCTAssertEqual(result.text, "first half second half")
        XCTAssertEqual(session.requestedPaths, ["/v1beta/interactions", "/v1beta/interactions"])
    }

    func testDedicatedTranscribeSendsADictationInlineWithoutUpload() async throws {
        let host = try PluginTestHostServices(
            defaults: try Self.configuredDefaults(selectedModel: "gemini-transcribe-1"),
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let session = PluginHTTPClientMockSession(outcomes: [
            .success(
                Data(#"{"steps":[{"type":"model_output","content":[{"type":"text","text":"inline transcript"}]}]}"#.utf8),
                Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/interactions", statusCode: 200)
            ),
        ])
        PluginHTTPClientTestHarness.configure { _ in session }

        let result = try await plugin.transcribe(
            audio: Self.audio(), language: "en", translate: false, prompt: nil
        )

        XCTAssertEqual(result.text, "inline transcript")
        XCTAssertEqual(session.requestedPaths, ["/v1beta/interactions"])
        let body = try Self.jsonBody(from: try XCTUnwrap(session.requestedRequests.first))
        XCTAssertEqual(body["model"] as? String, "gemini-transcribe-1")
        let input = try XCTUnwrap((body["input"] as? [[String: Any]])?.first)
        XCTAssertEqual(input["type"] as? String, "audio")
        XCTAssertEqual(input["mime_type"] as? String, "audio/mp4")
        XCTAssertNil(input["uri"])
        let audioData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(input["data"] as? String)))
        XCTAssertFalse(audioData.isEmpty)
        XCTAssertLessThanOrEqual(audioData.count, GeminiPlugin.maximumInlineAudioBytes)
    }

    func testCancelledTranscriptionStartsNoRequest() async throws {
        let host = try PluginTestHostServices(
            defaults: try Self.configuredDefaults(selectedModel: "gemini-transcribe-1"),
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        let session = PluginHTTPClientMockSession(outcomes: [])
        PluginHTTPClientTestHarness.configure { _ in session }

        // A live preview the dictation's stop cancelled before its request started.
        let transcription = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await plugin.transcribe(
                audio: Self.audio(), language: "en", translate: false, prompt: nil
            )
        }

        do {
            _ = try await transcription.value
            XCTFail("A cancelled transcription must not return a transcript")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(session.requestedPaths, [])
    }

    func testDedicatedTranscribeKeepsSelectedModeAcrossUploadAndDeletesFile() async throws {
        for mode in [GeminiTranscriptionMode.verbatim, .smart] {
            try await assertDedicatedTranscription(mode: mode)
        }
    }

    private func assertDedicatedTranscription(mode: GeminiTranscriptionMode) async throws {
        var defaults = try Self.configuredDefaults(selectedModel: "gemini-3.5-transcribe")
        defaults["transcriptionMode"] = mode.rawValue
        let host = try PluginTestHostServices(
            defaults: defaults,
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }
        // Audio above the inline limit goes through the Files API.
        plugin.inlineAudioByteLimit = 0

        let store = PluginHTTPClientSessionStore()
        PluginHTTPClientTestHarness.configure { _ in
            switch store.sessions.count {
            case 0:
                // Changing settings during upload must only affect the next transcription.
                plugin.setTranscriptionMode(mode == .smart ? .verbatim : .smart)
                return store.makeSession(outcomes: [
                    .success(
                        Data(),
                        Self.httpResponse(
                            url: "https://generativelanguage.googleapis.com/upload/v1beta/files",
                            statusCode: 200,
                            headers: ["x-goog-upload-url": "https://upload.example.test/session-123"]
                        )
                    ),
                    .success(
                        Data(#"{}"#.utf8),
                        Self.httpResponse(
                            url: "https://generativelanguage.googleapis.com/v1beta/files/audio-123",
                            statusCode: 200
                        )
                    ),
                ])
            case 1:
                return store.makeSession(outcomes: [
                    .success(
                        Data(
                            #"{"file":{"name":"files/audio-123","uri":"https://generativelanguage.googleapis.com/v1beta/files/audio-123","mimeType":"audio/mp4"}}"#.utf8
                        ),
                        Self.httpResponse(url: "https://upload.example.test/session-123", statusCode: 200)
                    ),
                ])
            default:
                return store.makeSession(outcomes: [
                    .success(
                        Data(#"{"output_text":"dedicated transcript"}"#.utf8),
                        Self.httpResponse(
                            url: "https://generativelanguage.googleapis.com/v1beta/interactions",
                            statusCode: 200
                        )
                    ),
                ])
            }
        }

        let result = try await plugin.transcribe(
            audio: Self.audio(),
            language: "en-US",
            translate: false,
            prompt: "TypeWhisper"
        )

        XCTAssertEqual(result.text, "dedicated transcript")
        XCTAssertEqual(result.detectedLanguage, "en-US")
        XCTAssertEqual(store.sessions.count, 3)
        // The delete runs after the transcript is returned.
        try await waitUntil { store.sessions[0].requestedRequests.count == 2 }
        XCTAssertEqual(store.sessions[0].requestedRequests.last?.httpMethod, "DELETE")
        XCTAssertEqual(
            store.sessions[0].requestedRequests.map { $0.url?.path },
            ["/upload/v1beta/files", "/v1beta/files/audio-123"]
        )
        XCTAssertEqual(store.sessions[1].requestedRequests.first?.url?.host, "upload.example.test")
        XCTAssertEqual(store.sessions[2].requestedRequests.first?.url?.path, "/v1beta/interactions")
        let request = try XCTUnwrap(store.sessions[2].requestedRequests.first)
        let body = try Self.jsonBody(from: request)
        let generationConfig = try XCTUnwrap(body["generation_config"] as? [String: Any])
        let config = try XCTUnwrap(generationConfig["transcription_config"] as? [String: Any])
        if mode == .smart {
            XCTAssertEqual(config["mode"] as? String, "smart")
        } else {
            XCTAssertEqual(config["mode"] as? [String: String], ["type": "verbatim"])
        }
        XCTAssertEqual(config["language_codes"] as? [String], ["en-US"])
        XCTAssertEqual(config["custom_vocabulary"] as? [String], ["TypeWhisper"])
        XCTAssertNil(config["timestamp_granularities"])
        XCTAssertNil(config["diarization_mode"])
    }

    func testLiveSetupUsesEachSelectedTranscriptionMode() throws {
        for (mode, expectedValue) in [(GeminiTranscriptionMode.verbatim, "VERBATIM"), (.smart, "SMART")] {
            let message = try GeminiLiveTranscriptionSession.makeSetupMessage(
                modelId: "gemini-3.5-transcribe-live",
                mode: mode,
                languageCodes: [],
                customVocabulary: []
            )
            let body = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
            )
            let setup = try XCTUnwrap(body["setup"] as? [String: Any])
            let config = try XCTUnwrap(setup["inputAudioTranscription"] as? [String: Any])
            XCTAssertEqual(config["mode"] as? String, expectedValue)
            XCTAssertNil(config["languageCodes"])
            XCTAssertNil(config["customVocabulary"])
            XCTAssertNil(config["wordTimestamp"])
            XCTAssertNil(config["diarization"])
        }
    }

    func testLiveSetupAudioEncodingAndTranscriptReconciliation() throws {
        let setupMessage = try GeminiLiveTranscriptionSession.makeSetupMessage(
            modelId: "gemini-3.5-transcribe-live",
            mode: .smart,
            languageCodes: ["de-DE", "en-US"],
            customVocabulary: ["TypeWhisper", "Gemini"]
        )
        let setupBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(setupMessage.utf8)) as? [String: Any]
        )
        let setup = try XCTUnwrap(setupBody["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-3.5-transcribe-live")
        let transcriptionConfig = try XCTUnwrap(
            setup["inputAudioTranscription"] as? [String: Any]
        )
        XCTAssertEqual(transcriptionConfig["mode"] as? String, "SMART")
        XCTAssertEqual(transcriptionConfig["languageCodes"] as? [String], ["de-DE", "en-US"])
        XCTAssertEqual(
            transcriptionConfig["customVocabulary"] as? [String],
            ["TypeWhisper", "Gemini"]
        )

        let pcm = GeminiLiveTranscriptionSession.pcm16Data(from: [-1, 0, 1][...])
        XCTAssertEqual(pcm.count, 6)
        let audioMessage = try GeminiLiveTranscriptionSession.makeRealtimeAudioMessage(pcm)
        let audioBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(audioMessage.utf8)) as? [String: Any]
        )
        let realtimeInput = try XCTUnwrap(audioBody["realtimeInput"] as? [String: Any])
        let audio = try XCTUnwrap(realtimeInput["audio"] as? [String: Any])
        XCTAssertEqual(audio["mimeType"] as? String, "audio/pcm;rate=16000")
        XCTAssertEqual(audio["data"] as? String, pcm.base64EncodedString())

        var collector = GeminiLiveTranscriptCollector(mode: .verbatim)
        XCTAssertFalse(collector.hasUncommittedInterimText)
        XCTAssertEqual(collector.apply(interimText: "Hello", finalText: nil), "Hello")
        XCTAssertTrue(collector.hasUncommittedInterimText)
        XCTAssertEqual(collector.apply(interimText: nil, finalText: "Hello"), "Hello")
        XCTAssertFalse(collector.hasUncommittedInterimText)
        XCTAssertEqual(collector.apply(interimText: "world", finalText: nil), "Hello world")
        XCTAssertEqual(collector.apply(interimText: nil, finalText: "world"), "Hello world")
        XCTAssertEqual(collector.resultText, "Hello world")
    }

    func testLiveProgressReplacesThePreview() {
        XCTAssertEqual(GeminiPlugin().liveTranscriptionProgressMode, .completeSnapshot)
    }

    func testTranscribeFailsWithoutAPIKey() async throws {
        let host = try PluginTestHostServices()
        let plugin = GeminiPlugin()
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
        let host = try PluginTestHostServices(
            defaults: try Self.configuredDefaults(),
            secrets: ["api-key": "gemini-key"]
        )
        let plugin = GeminiPlugin()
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
            XCTAssertEqual(message, "Gemini speech transcription does not support translation yet.")
        }
    }

    func testTranscriptionHTTPErrorMapping() {
        XCTAssertThrowsError(try GeminiPlugin.validateTranscriptionResponse(
            data: Data(#"{"error":{"message":"bad key"}}"#.utf8),
            response: Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/interactions", statusCode: 401)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .invalidApiKey = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(try GeminiPlugin.validateTranscriptionResponse(
            data: Data(#"{"error":{"message":"too large"}}"#.utf8),
            response: Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/interactions", statusCode: 413)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .fileTooLarge = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(try GeminiPlugin.validateTranscriptionResponse(
            data: Data(#"{"error":{"message":"slow down"}}"#.utf8),
            response: Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/interactions", statusCode: 429)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .rateLimited = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(try GeminiPlugin.validateTranscriptionResponse(
            data: Data(#"{"error":{"message":"server failed"}}"#.utf8),
            response: Self.httpResponse(url: "https://generativelanguage.googleapis.com/v1beta/interactions", statusCode: 500)
        )) { error in
            guard let pluginError = error as? PluginTranscriptionError,
                  case .apiError(let message) = pluginError else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(message, "HTTP 500: server failed")
        }
    }

    private static func audio() -> AudioData {
        let samples = [Float](repeating: 0.1, count: 16_000)
        return AudioData(samples: samples, wavData: PluginWavEncoder.encode(samples), duration: 1)
    }

    private static func m4aUpload() -> PluginAudioUploadFile {
        PluginAudioUploadFile(
            data: Data("m4a".utf8),
            filename: "audio.m4a",
            contentType: "audio/mp4",
            format: "m4a"
        )
    }

    private static func jsonBody(from request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func httpResponse(
        url: String,
        statusCode: Int,
        headers: [String: String]? = nil
    ) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: url)!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: headers
        )!
    }
}
