import AVFoundation
import Combine
import Speech
import SwiftUI
import XCTest
import TypeWhisperPluginSDK
@testable import TypeWhisper

final class PluginManifestValidationTests: XCTestCase {
    func testAllPluginManifestsDecodeAndDeclareCompatibility() throws {
        let manifestURLs = try FileManager.default.contentsOfDirectory(
            at: TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins"),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        .map { $0.appendingPathComponent("manifest.json") }
        .filter { FileManager.default.fileExists(atPath: $0.path) }

        XCTAssertFalse(manifestURLs.isEmpty)

        let versionPattern = try NSRegularExpression(pattern: #"^\d+\.\d+(\.\d+)?$"#)
        let hostVersionPattern = try NSRegularExpression(pattern: #"^\d+\.\d+\.\d+$"#)

        for manifestURL in manifestURLs {
            let data = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

            XCTAssertFalse(manifest.id.isEmpty, manifestURL.lastPathComponent)
            XCTAssertFalse(manifest.name.isEmpty, manifestURL.lastPathComponent)
            XCTAssertFalse(manifest.principalClass.isEmpty, manifestURL.lastPathComponent)
            let minHostVersion = try XCTUnwrap(manifest.minHostVersion, manifestURL.lastPathComponent)
            let minHostRange = NSRange(location: 0, length: minHostVersion.utf16.count)
            XCTAssertEqual(
                hostVersionPattern.firstMatch(in: minHostVersion, range: minHostRange)?.range,
                minHostRange,
                "\(manifestURL.lastPathComponent) must declare a stable three-component host version"
            )
            XCTAssertNotEqual(
                PluginRegistryService.compareVersions(minHostVersion, "1.7.0"),
                .orderedAscending,
                "\(manifestURL.lastPathComponent) must require TypeWhisper 1.7.0 or newer"
            )
            XCTAssertTrue(
                PluginSDKCompatibility.isCompatible(manifestVersion: manifest.sdkCompatibilityVersion, isBundled: false),
                manifestURL.lastPathComponent
            )
            let importPlugins = ["com.typewhisper.canary", "com.typewhisper.qwen3", "com.typewhisper.granite", "com.typewhisper.voxtral", "com.typewhisper.parakeet", "com.typewhisper.whisperkit"]
            if importPlugins.contains(manifest.id) {
                XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.modelImportVersion)
            }

            let range = NSRange(location: 0, length: manifest.version.utf16.count)
            XCTAssertEqual(versionPattern.firstMatch(in: manifest.version, range: range)?.range, range, manifest.version)
        }
    }

    /// Managed settings that restrict cloud processing run only `local` plugins, so a wrong value
    /// either blocks a local engine or lets content leave the Mac. Classification follows
    /// TypeWhisper for Windows (typewhisper-win#661); `configurable` covers user-defined endpoints,
    /// scripts and commands.
    func testEveryPluginDeclaresItsLocality() throws {
        let expected: [String: PluginLocality] = [
            "com.typewhisper.canary": .local, "com.typewhisper.cohere-transcribe": .local,
            "com.typewhisper.filler-words": .local, "com.typewhisper.gigaam": .local, "com.typewhisper.granite": .local,
            "com.typewhisper.language-detection": .local,
            "com.typewhisper.kirinki": .local,
            "com.typewhisper.livetranscript": .local, "com.typewhisper.local-llm-llamacpp": .local,
            "com.typewhisper.local-llm-mlx": .local,
            "com.typewhisper.memory.file": .local, "com.typewhisper.parakeet": .local,
            "com.typewhisper.qwen3": .local, "com.typewhisper.sov-transcribe": .local,
            "com.typewhisper.speaker-diarization": .local,
            "com.typewhisper.speechanalyzer": .local, "com.typewhisper.tinyasr": .local, "com.typewhisper.tts.supertonic": .local,
            "com.typewhisper.tts.system": .local, "com.typewhisper.voxtral": .local,
            "com.typewhisper.web-link": .local, "com.typewhisper.whisperkit": .local,
            "com.mempalace.memory": .configurable, "com.scriptease.r2t2": .configurable,
            "com.typewhisper.authenticated-cli": .configurable, "com.typewhisper.cloudflare-asr": .configurable,
            "com.typewhisper.file-job-script": .configurable, "com.typewhisper.mcp-client": .configurable,
            "com.typewhisper.obsidian": .configurable, "com.typewhisper.openai-compatible": .configurable,
            "com.typewhisper.reson8": .configurable, "com.typewhisper.script": .configurable,
            "com.typewhisper.webhook": .configurable,
        ]
        let manifestURLs = try FileManager.default.contentsOfDirectory(
            at: TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins"),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        .map { $0.appendingPathComponent("manifest.json") }
        .filter { FileManager.default.fileExists(atPath: $0.path) }

        for manifestURL in manifestURLs {
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: manifestURL))
            XCTAssertEqual(manifest.resolvedLocality, expected[manifest.id] ?? .cloud, manifest.id)
        }
    }

    /// The link sits in the text, so a translation without it would lose it unnoticed.
    func testHuggingFaceTokenHintsLinkToTheForwardingPageInEveryLanguage() throws {
        let slugs = [
            "CanaryPlugin": "canary-asr", "CohereLocalPlugin": "cohere-local", "GigaAMPlugin": "gigaam",
            "GranitePlugin": "granite", "LlamaCppPlugin": "local-llm-llamacpp", "LocalLLMPlugin": "local-llm-mlx",
            "ParakeetPlugin": "parakeet", "Qwen3Plugin": "qwen3-asr", "SOVTranscribePlugin": "sov-transcribe",
            "SupertonicPlugin": "supertonic", "VoxtralPlugin": "voxtral", "WhisperKitPlugin": "whisperkit",
        ]
        for (plugin, slug) in slugs {
            let catalogURL = TestSupport.repoRoot
                .appendingPathComponent("TypeWhisperPluginSDK/Plugins/\(plugin)/Localizable.xcstrings")
            let catalog = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any],
                plugin
            )
            let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]], plugin)
            let link = "[huggingface.co/settings/tokens](https://app.typewhisper.com/go/api-key/\(slug))"
            let hint = try XCTUnwrap(strings.first { $0.key.contains(link) }, plugin)
            let localizations = try XCTUnwrap(hint.value["localizations"] as? [String: [String: Any]], plugin)
            XCTAssertTrue(localizations.keys.contains("de"), plugin)
            for (language, localization) in localizations {
                let value = (localization["stringUnit"] as? [String: Any])?["value"] as? String
                XCTAssertTrue(value?.contains(link) == true, "\(plugin) \(language)")
            }
        }
    }

    func testPluginsThatDownloadModelsRequireTheHostWithTheDownloadPolicy() throws {
        let downloaders = [
            "KirinkiGlobalPlugin",
            "CanaryPlugin", "CohereLocalPlugin", "GigaAMPlugin", "GranitePlugin", "LlamaCppPlugin", "LocalLLMPlugin", "ParakeetPlugin",
            "Qwen3Plugin", "SOVTranscribePlugin", "SpeechAnalyzerPlugin", "SupertonicPlugin", "TinyASRPlugin", "VoxtralPlugin", "WhisperKitPlugin",
        ]
        for directory in downloaders {
            let manifestURL = TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins/\(directory)/manifest.json")
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: manifestURL))
            let minHostVersion = try XCTUnwrap(manifest.minHostVersion, directory)
            XCTAssertNotEqual(PluginRegistryService.compareVersions(minHostVersion, "1.8.0"), .orderedAscending, directory)
        }
    }

    func testOptionalPluginManifestLinksUseAbsoluteHTTPURLs() throws {
        let manifestURLs = try FileManager.default.contentsOfDirectory(
            at: TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins"),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        .map { $0.appendingPathComponent("manifest.json") }
        .filter { FileManager.default.fileExists(atPath: $0.path) }

        XCTAssertFalse(manifestURLs.isEmpty)

        for manifestURL in manifestURLs {
            let data = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

            for urlString in [manifest.detailsURL, manifest.homepageURL].compactMap({ $0 }) {
                let components = URLComponents(string: urlString)
                let scheme = components?.scheme?.lowercased()
                XCTAssertTrue(
                    scheme == "https" || scheme == "http",
                    "\(manifestURL.lastPathComponent): \(urlString)"
                )
                XCTAssertNotNil(components?.host, "\(manifestURL.lastPathComponent): \(urlString)")
            }

            for urlString in [manifest.iconURL, manifest.iconDarkURL].compactMap({ $0 }) {
                let components = URLComponents(string: urlString)
                XCTAssertEqual(components?.scheme?.lowercased(), "https", "\(manifestURL.lastPathComponent): \(urlString)")
                XCTAssertNotNil(components?.host, "\(manifestURL.lastPathComponent): \(urlString)")
            }
        }
    }

    /// Every slug here needs a target on app.typewhisper.com, so a new plugin with a provider's key
    /// has to be added here and there.
    func testPluginsWithAProviderKeyOpenItsForwardingPage() throws {
        let expectedSlugs = [
            "com.minerale.mistralai": "mistral", "com.typewhisper.assemblyai": "assemblyai",
            "com.typewhisper.cartesia": "cartesia", "com.typewhisper.claude": "claude",
            "com.typewhisper.cohere": "cohere", "com.typewhisper.deepgram": "deepgram",
            "com.typewhisper.elevenlabs": "elevenlabs", "com.typewhisper.fireworks": "fireworks",
            "com.typewhisper.fish-audio": "fish-audio", "com.typewhisper.gemini": "gemini",
            "com.typewhisper.gladia": "gladia", "com.typewhisper.google-cloud-stt": "google-cloud-stt",
            "com.typewhisper.groq": "groq", "com.typewhisper.linear": "linear",
            "com.typewhisper.memory.openai-vector": "openai-vector-memory", "com.typewhisper.meta": "meta",
            "com.typewhisper.microsoft-ai": "microsoft-ai", "com.typewhisper.openai": "openai",
            "com.typewhisper.reson8": "reson8", "com.typewhisper.smallest-pulse": "smallest-pulse",
            "com.typewhisper.soniox": "soniox", "com.typewhisper.speechify": "speechify",
            "com.typewhisper.speechmatics": "speechmatics", "com.typewhisper.xai": "xai-grok",
            "com.typewhisper.zoom": "zoom",
        ]
        // MemPalace runs on the user's own server. SaluteSpeech links to Sber's own setup guide instead.
        let withoutPage: Set<String> = ["com.mempalace.memory", "com.typewhisper.sber-salutespeech"]
        let manifestURLs = try FileManager.default.contentsOfDirectory(
            at: TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins"),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )
        .map { $0.appendingPathComponent("manifest.json") }
        .filter { FileManager.default.fileExists(atPath: $0.path) }

        var slugs: [String: String] = [:]
        for manifestURL in manifestURLs {
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: manifestURL))
            let url = PluginAPIKeyPage.url(
                pluginId: manifest.id,
                requiresAPIKey: manifest.requiresAPIKey == true,
                registryDetailsURL: nil,
                manifestDetailsURL: manifest.detailsURL
            )
            slugs[manifest.id] = url?.absoluteString.replacingOccurrences(
                of: "https://app.typewhisper.com/go/api-key/",
                with: ""
            )
            if manifest.requiresAPIKey == true, url == nil {
                XCTAssertTrue(
                    withoutPage.contains(manifest.id) || PluginAPIKeyPage.pluginIDsWithOwnLink.contains(manifest.id),
                    manifest.id
                )
            }
        }

        XCTAssertEqual(slugs, expectedSlugs)
    }

    func testPluginsWithTheirOwnKeyLinkOpenTheForwardingPage() throws {
        let sources = [
            "com.typewhisper.cerebras": ("CerebrasPlugin", "cerebras"),
            "com.typewhisper.openrouter": ("OpenRouterPlugin", "openrouter"),
            "com.typewhisper.vercel-ai-gateway": ("VercelAIGatewayPlugin", "vercel-ai-gateway"),
        ]
        XCTAssertEqual(Set(sources.keys), PluginAPIKeyPage.pluginIDsWithOwnLink)
        for (name, slug) in sources.values {
            let source = try String(
                contentsOf: TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins/\(name)/\(name).swift"),
                encoding: .utf8
            )
            XCTAssertTrue(source.contains("\"https://app.typewhisper.com/go/api-key/\(slug)\""), name)
            XCTAssertTrue(source.contains("Link(String(localized: \"Get API Key\""), name)
        }
    }

    func testAPIKeyPageComesFromTheAddOnPage() {
        func slug(registry: String? = nil, manifest: String? = nil, requiresAPIKey: Bool = true) -> String? {
            PluginAPIKeyPage.url(
                pluginId: "com.example.provider",
                requiresAPIKey: requiresAPIKey,
                registryDetailsURL: registry,
                manifestDetailsURL: manifest
            )?.absoluteString
        }
        let page = "https://app.typewhisper.com/go/api-key/example"

        XCTAssertEqual(slug(manifest: "https://www.typewhisper.com/addons/example/"), page)
        XCTAssertEqual(slug(manifest: "https://typewhisper.com/addons/example"), page)
        XCTAssertEqual(slug(manifest: "https://www.typewhisper.com/de/addons/example/macos/"), page)
        XCTAssertEqual(slug(registry: "https://www.typewhisper.com/addons/example/"), page)
        // An older installed version may still name another page.
        XCTAssertEqual(
            slug(
                registry: "https://www.typewhisper.com/addons/example/",
                manifest: "https://www.typewhisper.com/addons/old-example/"
            ),
            page
        )
        XCTAssertEqual(
            slug(registry: "https://example.com/docs", manifest: "https://www.typewhisper.com/addons/example/"),
            page
        )

        XCTAssertNil(slug(manifest: "https://www.typewhisper.com/addons/example/", requiresAPIKey: false))
        XCTAssertNil(slug())
        XCTAssertNil(slug(manifest: "https://example.com/addons/example/"))
        XCTAssertNil(slug(manifest: "https://typewhisper.com.example.com/addons/example/"))
        XCTAssertNil(slug(manifest: "https://www.typewhisper.com/addons/"))
        XCTAssertNil(slug(manifest: "https://www.typewhisper.com/addons/..%2Fexample/"))
    }

    func testAppleSiliconOnlyPluginsDeclareArm64Compatibility() throws {
        let manifestPaths = [
            "TypeWhisperPluginSDK/Plugins/KirinkiGlobalPlugin/manifest.json",
            "TypeWhisperPluginSDK/Plugins/WhisperKitPlugin/manifest.json",
            "TypeWhisperPluginSDK/Plugins/ParakeetPlugin/manifest.json",
            "TypeWhisperPluginSDK/Plugins/GranitePlugin/manifest.json",
            "TypeWhisperPluginSDK/Plugins/LocalLLMPlugin/manifest.json",
            "TypeWhisperPluginSDK/Plugins/Qwen3Plugin/manifest.json",
            "TypeWhisperPluginSDK/Plugins/SOVTranscribePlugin/manifest.json",
            "TypeWhisperPluginSDK/Plugins/VoxtralPlugin/manifest.json",
        ]

        for relativePath in manifestPaths {
            let manifestURL = TestSupport.repoRoot.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
            XCTAssertEqual(manifest.supportedArchitectures, ["arm64"], relativePath)
        }
    }

    func testSourceFootageProgressPluginsDeclareCapability() throws {
        let manifestExpectations = [
            ("TypeWhisperPluginSDK/Plugins/WhisperKitPlugin/manifest.json", "1.9.1"),
            ("TypeWhisperPluginSDK/Plugins/ParakeetPlugin/manifest.json", "1.8.2"),
            ("TypeWhisperPluginSDK/Plugins/SonioxPlugin/manifest.json", "1.8.0"),
        ]

        for (relativePath, expectedMinHostVersion) in manifestExpectations {
            let manifestURL = TestSupport.repoRoot.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
            XCTAssertTrue(manifest.supportsCapability(.sourceFootageProgress), relativePath)
            XCTAssertEqual(manifest.minHostVersion, expectedMinHostVersion, relativePath)
        }
    }

    func testSonioxDeclaresLiveDictationCapability() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/SonioxPlugin/manifest.json"
        )
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: Data(contentsOf: manifestURL))

        XCTAssertTrue(manifest.supportsCapability(.liveDictation))
    }

    func testWhisperKitPlugin140RequiresHost191ForModelImportFromFolders() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/WhisperKitPlugin/manifest.json"
        )
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.4.0")
        XCTAssertEqual(manifest.minHostVersion, "1.9.1")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.modelImportVersion)
        XCTAssertEqual(manifest.supportedArchitectures, ["arm64"])
    }

    func testMLXStoragePluginReleasesRequireCompatibleHost() throws {
        let manifestExpectations = [
            ("TypeWhisperPluginSDK/Plugins/Qwen3Plugin/manifest.json", "1.3.1", "1.8.0"),
            ("TypeWhisperPluginSDK/Plugins/CanaryPlugin/manifest.json", "1.1.2", "1.8.1"),
            ("TypeWhisperPluginSDK/Plugins/VoxtralPlugin/manifest.json", "1.0.21", "1.8.0"),
            ("TypeWhisperPluginSDK/Plugins/GranitePlugin/manifest.json", "1.2.2", "1.8.0"),
            ("TypeWhisperPluginSDK/Plugins/LocalLLMPlugin/manifest.json", "1.1.0", "1.8.0"),
        ]

        for (relativePath, expectedVersion, expectedMinHostVersion) in manifestExpectations {
            let manifestURL = TestSupport.repoRoot.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
            XCTAssertEqual(manifest.version, expectedVersion, relativePath)
            XCTAssertEqual(manifest.minHostVersion, expectedMinHostVersion, relativePath)
        }
    }

    func testCohereLocalPlugin135RequiresHost181ForHostLanguageDetection() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/CohereLocalPlugin/manifest.json"
        )
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.3.5")
        XCTAssertEqual(manifest.minHostVersion, "1.8.1")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
        XCTAssertEqual(manifest.supportedArchitectures, ["arm64"])
    }

    func testCoherePlugin120RequiresHost181ForHostLanguageDetection() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/CoherePlugin/manifest.json"
        )
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.2.0")
        XCTAssertEqual(manifest.minHostVersion, "1.8.1")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
    }

    func testOpenAIPlugin162RequiresHost191AndDeclaresCloudHosting() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins/OpenAIPlugin/manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.6.2")
        // Earlier hosts pass prompts from other programs to the ChatGPT plan, which OpenAI does not allow.
        XCTAssertEqual(manifest.minHostVersion, "1.9.1")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
        XCTAssertEqual(manifest.hosting, .cloud)
        XCTAssertEqual(manifest.requiresAPIKey, false)
        XCTAssertEqual(manifest.resolvedHosting, .cloud)
        XCTAssertEqual(manifest.resolvedCategoryIdentifiers, ["transcription", "llm", "tts"])
    }

    func testSonioxPlugin1216RequiresCompatibleHost18() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/SonioxPlugin/manifest.json"
        )
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.2.16")
        XCTAssertEqual(manifest.minHostVersion, "1.8.0")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
    }

    func testMetaPlugin110RequiresCompatibleHost183() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/MetaPlugin/manifest.json"
        )
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.1.0")
        XCTAssertEqual(manifest.minHostVersion, "1.8.3")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
    }

    func testVercelAIGatewayPlugin106RequiresCompatibleHost18() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/VercelAIGatewayPlugin/manifest.json"
        )
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.0.6")
        XCTAssertEqual(manifest.minHostVersion, "1.8.0")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
        XCTAssertEqual(manifest.hosting, .cloud)
        XCTAssertEqual(manifest.categories, ["transcription", "llm"])
    }

    func testGroqPluginReleaseRequiresHost17() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent("TypeWhisperPluginSDK/Plugins/GroqPlugin/manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.version, "1.1.0")
        XCTAssertEqual(manifest.minHostVersion, "1.7.0")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
    }

    func testWebLinkUserInterfacePluginRequiresHost17() throws {
        let manifestURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/WebLinkPlugin/manifest.json"
        )
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

        XCTAssertEqual(manifest.minHostVersion, "1.7.0")
        XCTAssertEqual(manifest.sdkCompatibilityVersion, PluginSDKCompatibility.currentVersion)
    }

    func testQwen3UnsupportedLanguageSelectionFallsBackToAuto() {
        XCTAssertEqual(
            LanguageSelection.exact("uk").normalizedForSupportedLanguages(Qwen3Plugin.qwenSupportedLanguageCodes),
            .auto
        )
        XCTAssertEqual(
            LanguageSelection.hints(["fr", "uk"]).normalizedForSupportedLanguages(Qwen3Plugin.qwenSupportedLanguageCodes),
            .exact("fr")
        )
    }

    @MainActor
    func testNotifyPluginStateChangedIncrementsReadinessRevisionAndNotifiesObservers() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let initialRevision = manager.readinessRevision
        let notification = expectation(description: "plugin manager publishes readiness change")

        let cancellable = manager.objectWillChange.sink {
            notification.fulfill()
        }

        manager.notifyPluginStateChanged()

        XCTAssertEqual(manager.readinessRevision, initialRevision + 1)
        wait(for: [notification], timeout: 1)
        withExtendedLifetime(cancellable) {}
    }
}

@MainActor
final class PluginUserInterfaceContributionTests: XCTestCase {
    private final class MockPlugin: NSObject, TypeWhisperPlugin, PluginUserInterfaceProviding, @unchecked Sendable {
        static let pluginId = "com.typewhisper.tests.user-interface"
        static let pluginName = "User Interface Test"

        private(set) var performedCommandIds: [String] = []

        required override init() {}

        func activate(host: HostServices) {}
        func deactivate() {}

        var appMenuCommands: [PluginCommandDescriptor] {
            [PluginCommandDescriptor(id: "open", title: "Open Player", systemImageName: "play.circle")]
        }

        var primaryMenuBarCommands: [PluginCommandDescriptor] {
            [PluginCommandDescriptor(id: "pause", title: "Pause Player")]
        }

        var settingsSidebarItems: [PluginSettingsSidebarItemDescriptor] {
            [PluginSettingsSidebarItemDescriptor(id: "player", title: "Player", systemImageName: "play.rectangle")]
        }

        func settingsSidebarView(for itemId: String) -> AnyView? {
            itemId == "player" ? AnyView(Text("Player")) : nil
        }

        func performPluginCommand(_ commandId: String) {
            performedCommandIds.append(commandId)
        }
    }

    func testManagerExposesUserInterfaceContributionsFromEnabledPluginsOnly() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginUserInterface")
        defer { TestSupport.remove(appSupportDirectory) }
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let enabledPlugin = MockPlugin()
        let disabledPlugin = MockPlugin()
        manager.loadedPlugins = [
            loadedPlugin(enabledPlugin, id: "com.typewhisper.tests.ui.enabled", enabled: true, source: appSupportDirectory),
            loadedPlugin(disabledPlugin, id: "com.typewhisper.tests.ui.disabled", enabled: false, source: appSupportDirectory),
        ]

        XCTAssertEqual(manager.userInterfaceContributions.count, 1)
        let contribution = try XCTUnwrap(manager.userInterfaceContributions.first)

        XCTAssertEqual(contribution.pluginId, "com.typewhisper.tests.ui.enabled")
        XCTAssertEqual(contribution.pluginName, "User Interface Test")
        XCTAssertEqual(contribution.appMenuCommands.map(\.id), ["open"])
        XCTAssertEqual(contribution.primaryMenuBarCommands.map(\.id), ["pause"])
        XCTAssertEqual(contribution.settingsSidebarItems.map(\.id), ["player"])
        XCTAssertNotNil(manager.settingsSidebarView(
            pluginId: "com.typewhisper.tests.ui.enabled",
            itemId: "player"
        ))
        XCTAssertNil(manager.settingsSidebarView(
            pluginId: "com.typewhisper.tests.ui.disabled",
            itemId: "player"
        ))
    }

    func testManagerRoutesCommandsOnlyToEnabledContributingPlugin() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginUserInterfaceActions")
        defer { TestSupport.remove(appSupportDirectory) }
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let plugin = MockPlugin()
        manager.loadedPlugins = [
            loadedPlugin(plugin, id: "com.typewhisper.tests.ui.actions", enabled: true, source: appSupportDirectory)
        ]

        XCTAssertTrue(manager.performPluginCommand(pluginId: "com.typewhisper.tests.ui.actions", commandId: "open"))
        XCTAssertEqual(plugin.performedCommandIds, ["open"])
        XCTAssertFalse(manager.performPluginCommand(pluginId: "missing", commandId: "open"))
    }

    private func loadedPlugin(
        _ plugin: MockPlugin,
        id: String,
        enabled: Bool,
        source: URL
    ) -> LoadedPlugin {
        LoadedPlugin(
            manifest: PluginManifest(
                id: id,
                name: MockPlugin.pluginName,
                version: "1.0.0",
                principalClass: "MockPlugin"
            ),
            instance: plugin,
            bundle: Bundle.main,
            sourceURL: source,
            isEnabled: enabled
        )
    }
}

@MainActor
final class PluginDownloadedModelManagementTests: XCTestCase {
    private final class MockDownloadedModelPlugin: NSObject, TypeWhisperPlugin, PluginDownloadedModelManaging, PluginSettingsActivityReporting, @unchecked Sendable {
        static let pluginId = "com.typewhisper.tests.downloaded-models"
        static let pluginName = "Downloaded Models Test Plugin"

        var downloadedModels: [PluginModelInfo]
        var currentSettingsActivity: PluginSettingsActivity?
        var shouldFailDeletion = false
        var shouldSuspendDeletion = false
        var deletionDidStart: (() -> Void)?
        private var deletionResume: CheckedContinuation<Void, Never>?
        private(set) var deletedModelIds: [String] = []
        private(set) var didDeactivate = false

        required override init() {
            self.downloadedModels = []
            super.init()
        }

        init(downloadedModels: [PluginModelInfo]) {
            self.downloadedModels = downloadedModels
            super.init()
        }

        func activate(host: HostServices) {}

        func deactivate() {
            didDeactivate = true
        }

        func deleteDownloadedModel(_ modelId: String) async throws {
            if shouldFailDeletion {
                throw NSError(
                    domain: "PluginDownloadedModelManagementTests",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Deletion failed"]
                )
            }

            deletionDidStart?()
            if shouldSuspendDeletion {
                await withCheckedContinuation { continuation in
                    deletionResume = continuation
                }
            }

            deletedModelIds.append(modelId)
            downloadedModels.removeAll { $0.id == modelId }
        }

        func resumeDeletion() {
            deletionResume?.resume()
            deletionResume = nil
        }
    }

    /// A local dictation engine whose model files the plugin manages.
    private final class MockLocalEnginePlugin: NSObject, TranscriptionEnginePlugin, PluginDownloadedModelManaging, @unchecked Sendable {
        static let pluginId = "com.typewhisper.tests.downloaded.local-engine"
        static let pluginName = "Local Engine Test Plugin"
        static let catalog = [
            PluginModelInfo(id: "small", displayName: "Small"),
            PluginModelInfo(id: "large", displayName: "Large"),
        ]

        var downloadedModels: [PluginModelInfo] = []
        var loadedModelId: String?
        private(set) var didDeactivate = false

        func activate(host: HostServices) {}
        func deactivate() { didDeactivate = true }

        var providerId: String { "mock-local-engine" }
        var providerDisplayName: String { "Mock Local Engine" }
        var isConfigured: Bool { loadedModelId != nil }
        var supportsTranslation: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var transcriptionModels: [PluginModelInfo] { Self.catalog }
        var selectedModelId: String? { loadedModelId }
        func selectModel(_ modelId: String) {}

        func download(_ modelId: String) {
            downloadedModels.append(PluginModelInfo(id: modelId, displayName: modelId, downloaded: true))
        }

        func deleteDownloadedModel(_ modelId: String) async throws {
            if loadedModelId == modelId { loadedModelId = nil }
            downloadedModels.removeAll { $0.id == modelId }
        }

        private(set) var restoreRequests = 0
        private(set) var transcribeCalls = 0

        @objc func triggerRestoreModel() {
            restoreRequests += 1
        }

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            transcribeCalls += 1
            return PluginTranscriptionResult(text: "local", detectedLanguage: language)
        }
    }

    /// A bundle that exposes its engine as an additional engine and manages
    /// the downloaded models itself.
    private final class MockEngineBundlePlugin: NSObject, AdditionalTranscriptionEnginesProviding, PluginDownloadedModelManaging, @unchecked Sendable {
        static let pluginId = "com.typewhisper.tests.downloaded.engine-bundle"
        static let pluginName = "Engine Bundle Test Plugin"

        final class Engine: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
            static let pluginId = "com.typewhisper.tests.downloaded.engine-bundle.engine"
            static let pluginName = "Bundled Engine"

            func activate(host: HostServices) {}
            func deactivate() {}

            var providerId: String { "mock-bundled-engine" }
            var providerDisplayName: String { "Mock Bundled Engine" }
            var isConfigured: Bool { false }
            var supportsTranslation: Bool { false }
            var supportedLanguages: [String] { ["en"] }
            var transcriptionModels: [PluginModelInfo] { [] }
            var selectedModelId: String? { nil }
            func selectModel(_ modelId: String) {}

            func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
                PluginTranscriptionResult(text: "bundled", detectedLanguage: language)
            }
        }

        /// An engine that manages its own models, next to a bundle that has none.
        final class SelfManagedEngine: NSObject, TranscriptionEnginePlugin, PluginDownloadedModelManaging, @unchecked Sendable {
            static let pluginId = "com.typewhisper.tests.downloaded.engine-bundle.self-managed"
            static let pluginName = "Self-Managed Engine"

            var downloadedModels = [PluginModelInfo(id: "own", displayName: "Own", downloaded: true)]

            func activate(host: HostServices) {}
            func deactivate() {}
            func deleteDownloadedModel(_ modelId: String) async throws {}

            var providerId: String { "mock-self-managed-engine" }
            var providerDisplayName: String { "Mock Self-Managed Engine" }
            var isConfigured: Bool { false }
            var supportsTranslation: Bool { false }
            var supportedLanguages: [String] { ["en"] }
            var transcriptionModels: [PluginModelInfo] { [] }
            var selectedModelId: String? { nil }
            func selectModel(_ modelId: String) {}

            func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
                PluginTranscriptionResult(text: "self-managed", detectedLanguage: language)
            }
        }

        let engine = Engine()
        let selfManagedEngine = SelfManagedEngine()
        var downloadedModels = [PluginModelInfo(id: "only", displayName: "Only", downloaded: true)]
        private(set) var didDeactivate = false

        func activate(host: HostServices) {}
        func deactivate() { didDeactivate = true }

        var additionalTranscriptionEngines: [any TranscriptionEnginePlugin] { [engine, selfManagedEngine] }

        func deleteDownloadedModel(_ modelId: String) async throws {
            downloadedModels.removeAll { $0.id == modelId }
        }
    }

    private final class MockCloudEnginePlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static let pluginId = "com.typewhisper.tests.downloaded.cloud-engine"
        static let pluginName = "Cloud Engine Test Plugin"

        func activate(host: HostServices) {}
        func deactivate() {}

        var providerId: String { "mock-cloud-engine" }
        var providerDisplayName: String { "Mock Cloud Engine" }
        var isConfigured: Bool { true }
        var supportsTranslation: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        func selectModel(_ modelId: String) {}

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            PluginTranscriptionResult(text: "cloud", detectedLanguage: language)
        }
    }

    func testDeletingOneOfMultipleDownloadedModelsKeepsPluginEnabled() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let plugin = MockDownloadedModelPlugin(downloadedModels: [
            PluginModelInfo(id: "small", displayName: "Small", downloaded: true),
            PluginModelInfo(id: "large", displayName: "Large", downloaded: true),
        ])
        manager.loadedPlugins = [
            try makeLoadedPlugin(
                plugin: plugin,
                pluginId: "com.typewhisper.tests.downloaded.multiple",
                directory: appSupportDirectory
            )
        ]

        let initialRevision = manager.readinessRevision

        try await manager.deleteDownloadedModel(
            pluginId: "com.typewhisper.tests.downloaded.multiple",
            modelId: "small"
        )

        XCTAssertEqual(plugin.deletedModelIds, ["small"])
        XCTAssertEqual(plugin.downloadedModels.map(\.id), ["large"])
        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, true)
        XCTAssertFalse(plugin.didDeactivate)
        XCTAssertEqual(manager.readinessRevision, initialRevision + 1)
    }

    func testDeletingLastDownloadedModelDisablesNonTranscriptionPlugin() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }

        let pluginId = "com.typewhisper.tests.downloaded.single"
        let defaultsKey = "plugin.\(pluginId).enabled"
        let originalValue = UserDefaults.standard.object(forKey: defaultsKey)
        defer { restoreDefault(key: defaultsKey, value: originalValue) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let plugin = MockDownloadedModelPlugin(downloadedModels: [
            PluginModelInfo(id: "only", displayName: "Only", downloaded: true)
        ])
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: plugin, pluginId: pluginId, directory: appSupportDirectory)
        ]

        try await manager.deleteDownloadedModel(pluginId: pluginId, modelId: "only")

        XCTAssertEqual(plugin.deletedModelIds, ["only"])
        XCTAssertTrue(plugin.downloadedModels.isEmpty)
        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, false)
        XCTAssertTrue(plugin.didDeactivate)
        XCTAssertEqual(UserDefaults.standard.bool(forKey: defaultsKey), false)
    }

    func testDeletionFailureDoesNotDisablePluginOrDropModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }

        let pluginId = "com.typewhisper.tests.downloaded.failure"
        let defaultsKey = "plugin.\(pluginId).enabled"
        let originalValue = UserDefaults.standard.object(forKey: defaultsKey)
        defer { restoreDefault(key: defaultsKey, value: originalValue) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let plugin = MockDownloadedModelPlugin(downloadedModels: [
            PluginModelInfo(id: "only", displayName: "Only", downloaded: true)
        ])
        plugin.shouldFailDeletion = true
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: plugin, pluginId: pluginId, directory: appSupportDirectory)
        ]

        do {
            try await manager.deleteDownloadedModel(pluginId: pluginId, modelId: "only")
            XCTFail("Expected deletion to fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Deletion failed")
        }

        XCTAssertEqual(plugin.downloadedModels.map(\.id), ["only"])
        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, true)
        XCTAssertFalse(plugin.didDeactivate)
    }

    func testDeletionDuringPluginModelActivityThrowsBusyAndLeavesModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }

        let pluginId = "com.typewhisper.tests.downloaded.busy"
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let plugin = MockDownloadedModelPlugin(downloadedModels: [
            PluginModelInfo(id: "only", displayName: "Only", downloaded: true)
        ])
        plugin.currentSettingsActivity = PluginSettingsActivity(message: "Downloading model", progress: 0.5)
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: plugin, pluginId: pluginId, directory: appSupportDirectory)
        ]

        do {
            try await manager.deleteDownloadedModel(pluginId: pluginId, modelId: "only")
            XCTFail("Expected deletion to be blocked while the plugin reports activity")
        } catch PluginModelManagementError.pluginBusy(let name) {
            XCTAssertEqual(name, "Downloaded Models Test Plugin")
        } catch {
            XCTFail("Expected pluginBusy, got \(error)")
        }

        XCTAssertEqual(plugin.downloadedModels.map(\.id), ["only"])
        XCTAssertTrue(plugin.deletedModelIds.isEmpty)
        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, true)
        XCTAssertFalse(plugin.didDeactivate)
    }

    func testConcurrentDeletionForSamePluginThrowsBusy() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }

        let pluginId = "com.typewhisper.tests.downloaded.concurrent"
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let plugin = MockDownloadedModelPlugin(downloadedModels: [
            PluginModelInfo(id: "one", displayName: "One", downloaded: true),
            PluginModelInfo(id: "two", displayName: "Two", downloaded: true),
        ])
        plugin.shouldSuspendDeletion = true
        let deletionStarted = expectation(description: "first deletion started")
        plugin.deletionDidStart = {
            deletionStarted.fulfill()
        }
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: plugin, pluginId: pluginId, directory: appSupportDirectory)
        ]

        let firstDeletion = Task {
            try await manager.deleteDownloadedModel(pluginId: pluginId, modelId: "one")
        }
        await fulfillment(of: [deletionStarted], timeout: 1)

        do {
            try await manager.deleteDownloadedModel(pluginId: pluginId, modelId: "two")
            XCTFail("Expected concurrent deletion to be blocked")
        } catch PluginModelManagementError.pluginBusy(let name) {
            XCTAssertEqual(name, "Downloaded Models Test Plugin")
        } catch {
            XCTFail("Expected pluginBusy, got \(error)")
        }

        plugin.resumeDeletion()
        try await firstDeletion.value

        XCTAssertEqual(plugin.deletedModelIds, ["one"])
        XCTAssertEqual(plugin.downloadedModels.map(\.id), ["two"])
        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, true)
        XCTAssertFalse(plugin.didDeactivate)
    }

    // MARK: - Last model of a dictation engine (#1559)

    func testDeletingLastModelOfDefaultEngineKeepsPluginAndSavedEngine() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreDefaults = overrideDefaults([
            UserDefaultsKeys.selectedEngine: "mock-local-engine",
            "plugin.\(MockLocalEnginePlugin.pluginId).enabled": nil,
        ])
        defer { restoreDefaults() }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }

        let local = MockLocalEnginePlugin()
        local.download("small")
        local.loadedModelId = "small"
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = manager
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: local, pluginId: MockLocalEnginePlugin.pluginId, directory: appSupportDirectory),
            try makeLoadedPlugin(plugin: MockCloudEnginePlugin(), pluginId: MockCloudEnginePlugin.pluginId, directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, "mock-local-engine")

        let revision = manager.readinessRevision
        try await manager.deleteDownloadedModel(pluginId: MockLocalEnginePlugin.pluginId, modelId: "small")

        XCTAssertTrue(local.downloadedModels.isEmpty)
        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, true)
        XCTAssertFalse(local.didDeactivate)
        XCTAssertNil(UserDefaults.standard.object(forKey: "plugin.\(MockLocalEnginePlugin.pluginId).enabled"))
        XCTAssertEqual(manager.readinessRevision, revision + 1)
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-local-engine")

        // Without a model, dictation uses another engine for now.
        XCTAssertTrue(modelManager.lacksDownloadedModel(local))
        XCTAssertFalse(modelManager.canPrepareForTranscription(local))
        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, "mock-cloud-engine")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-local-engine")

        // A new download makes the saved engine the one in use again.
        local.download("large")
        XCTAssertFalse(modelManager.lacksDownloadedModel(local))
        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, "mock-local-engine")

        // So does a relaunch.
        let relaunched = ModelManagerService()
        relaunched.restoreProviderSelection()
        XCTAssertEqual(relaunched.selectedProviderId, "mock-local-engine")
    }

    func testEngineChosenWhileModelIsMissingStaysAfterDownload() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreDefaults = overrideDefaults([
            UserDefaultsKeys.selectedEngine: "mock-local-engine",
            "plugin.\(MockLocalEnginePlugin.pluginId).enabled": nil,
        ])
        defer { restoreDefaults() }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }

        let local = MockLocalEnginePlugin()
        local.download("small")
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = manager
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: local, pluginId: MockLocalEnginePlugin.pluginId, directory: appSupportDirectory),
            try makeLoadedPlugin(plugin: MockCloudEnginePlugin(), pluginId: MockCloudEnginePlugin.pluginId, directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()

        try await manager.deleteDownloadedModel(pluginId: MockLocalEnginePlugin.pluginId, modelId: "small")
        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, "mock-cloud-engine")

        modelManager.selectProvider("mock-cloud-engine")
        local.download("small")
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-cloud-engine")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-cloud-engine")
    }

    func testDeletingLastModelWithoutAlternativeReportsMissingModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreDefaults = overrideDefaults([
            UserDefaultsKeys.selectedEngine: "mock-local-engine",
            "plugin.\(MockLocalEnginePlugin.pluginId).enabled": nil,
        ])
        defer { restoreDefaults() }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }

        let local = MockLocalEnginePlugin()
        local.download("small")
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = manager
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: local, pluginId: MockLocalEnginePlugin.pluginId, directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()
        XCTAssertTrue(modelManager.canTranscribe)

        try await manager.deleteDownloadedModel(pluginId: MockLocalEnginePlugin.pluginId, modelId: "small")
        modelManager.restoreProviderSelection()

        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, true)
        XCTAssertEqual(modelManager.selectedProviderId, "mock-local-engine")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-local-engine")
        XCTAssertFalse(modelManager.canTranscribe)
        guard case .engineUnavailable(let engineName, let reason)? =
                modelManager.transcriptionReadinessError(providerId: "mock-local-engine") else {
            return XCTFail("Expected the engine to be reported as unavailable")
        }
        XCTAssertEqual(engineName, "Mock Local Engine")
        XCTAssertEqual(reason, String(localized: "It has no downloaded model."))
    }

    func testDefaultEngineIsNoneWhileTheRetainedSavedEngineHasNoModel() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreDefaults = overrideDefaults([
            UserDefaultsKeys.selectedEngine: "mock-local-engine",
            "plugin.\(MockLocalEnginePlugin.pluginId).enabled": nil,
        ])
        defer { restoreDefaults() }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }

        let local = MockLocalEnginePlugin()
        local.download("small")
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = manager
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: local, pluginId: MockLocalEnginePlugin.pluginId, directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        // A downloaded model that is not loaded yet keeps the engine named.
        XCTAssertFalse(local.isConfigured)
        XCTAssertEqual(modelManager.defaultEngine?.providerId, "mock-local-engine")

        try await manager.deleteDownloadedModel(pluginId: MockLocalEnginePlugin.pluginId, modelId: "small")
        modelManager.restoreProviderSelection()

        // Dictation keeps the saved engine to report the missing model, but the
        // pickers that fall back to it must not name an engine that cannot transcribe.
        XCTAssertEqual(modelManager.selectedProviderId, "mock-local-engine")
        XCTAssertNil(modelManager.defaultEngine)
        XCTAssertNil(modelManager.unavailableSavedEngine, "Dictation still uses the saved engine")

        local.download("large")
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.defaultEngine?.providerId, "mock-local-engine")
    }

    func testTranscriptionWithModellessEngineFailsBeforePreparation() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreDefaults = overrideDefaults([
            UserDefaultsKeys.selectedEngine: "mock-cloud-engine",
            "plugin.\(MockLocalEnginePlugin.pluginId).enabled": nil,
        ])
        defer { restoreDefaults() }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }

        let local = MockLocalEnginePlugin()
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = manager
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: local, pluginId: MockLocalEnginePlugin.pluginId, directory: appSupportDirectory),
            try makeLoadedPlugin(plugin: MockCloudEnginePlugin(), pluginId: MockCloudEnginePlugin.pluginId, directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()

        do {
            _ = try await modelManager.transcribe(
                audioSamples: [Float](repeating: 0, count: 16_000),
                languageSelection: .auto,
                task: .transcribe,
                engineOverrideId: "mock-local-engine"
            )
            XCTFail("Expected the missing model to stop the transcription")
        } catch {
            XCTAssertEqual(
                error.localizedDescription,
                [
                    String(localized: "\("Mock Local Engine") is not available."),
                    String(localized: "It has no downloaded model."),
                    String(localized: "Check its settings page in the sidebar or choose another engine under Settings > Dictation."),
                ].joined(separator: " ")
            )
        }

        do {
            _ = try await modelManager.createLiveTranscriptionSession(
                languageSelection: .auto,
                task: .transcribe,
                engineOverrideId: "mock-local-engine",
                onProgress: { _ in true }
            )
            XCTFail("Expected the missing model to stop the live session")
        } catch let TranscriptionEngineError.engineUnavailable(_, reason) {
            XCTAssertEqual(reason, String(localized: "It has no downloaded model."))
        }

        XCTAssertEqual(local.restoreRequests, 0)
        XCTAssertEqual(local.transcribeCalls, 0)
    }

    func testDeletingLastModelOfBundleKeepsItsAdditionalEngineNotReady() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreDefaults = overrideDefaults([
            UserDefaultsKeys.selectedEngine: "mock-bundled-engine",
            "plugin.\(MockEngineBundlePlugin.pluginId).enabled": nil,
        ])
        defer { restoreDefaults() }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }

        let bundle = MockEngineBundlePlugin()
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = manager
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: bundle, pluginId: MockEngineBundlePlugin.pluginId, directory: appSupportDirectory),
            try makeLoadedPlugin(plugin: MockCloudEnginePlugin(), pluginId: MockCloudEnginePlugin.pluginId, directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()
        XCTAssertFalse(modelManager.lacksDownloadedModel(bundle.engine))

        try await manager.deleteDownloadedModel(pluginId: MockEngineBundlePlugin.pluginId, modelId: "only")

        XCTAssertEqual(manager.loadedPlugins.first?.isEnabled, true)
        XCTAssertFalse(bundle.didDeactivate)
        XCTAssertTrue(modelManager.lacksDownloadedModel(bundle.engine))
        XCTAssertFalse(modelManager.canPrepareForTranscription(bundle.engine))
        // An engine that manages its own models is judged by those.
        XCTAssertFalse(modelManager.lacksDownloadedModel(bundle.selfManagedEngine))

        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, "mock-cloud-engine")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-bundled-engine")
    }

    func testWatchFolderKeepsItsEngineWhileTheModelIsMissing() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDownloadedModels")
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreDefaults = overrideDefaults([
            UserDefaultsKeys.watchFolderEngine: "mock-local-engine",
            UserDefaultsKeys.watchFolderModel: "small",
            "plugin.\(MockLocalEnginePlugin.pluginId).enabled": nil,
        ])
        defer { restoreDefaults() }
        let previousManager = PluginManager.shared
        defer { PluginManager.shared = previousManager }

        let local = MockLocalEnginePlugin()
        local.download("small")
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = manager
        manager.loadedPlugins = [
            try makeLoadedPlugin(plugin: local, pluginId: MockLocalEnginePlugin.pluginId, directory: appSupportDirectory),
            try makeLoadedPlugin(plugin: MockCloudEnginePlugin(), pluginId: MockCloudEnginePlugin.pluginId, directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()
        let viewModel = WatchFolderViewModel(
            watchFolderService: WatchFolderService(
                audioFileService: AudioFileService(),
                modelManagerService: modelManager
            ),
            modelManager: modelManager
        )

        try await manager.deleteDownloadedModel(pluginId: MockLocalEnginePlugin.pluginId, modelId: "small")
        viewModel.reconcileSelectionWithAvailablePlugins()

        XCTAssertEqual(viewModel.engineChoice, "mock-local-engine")
        XCTAssertEqual(viewModel.modelChoice, "small")
        XCTAssertEqual(viewModel.resolvedEngine?.providerId, "mock-local-engine")
        XCTAssertFalse(viewModel.canPrepareForTranscription(local))
    }

    /// Sets defaults for one test and returns a closure that puts the previous values back.
    private func overrideDefaults(_ values: [String: String?]) -> () -> Void {
        let originals = values.keys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        for (key, value) in values {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        return {
            for (key, value) in originals {
                self.restoreDefault(key: key, value: value)
            }
        }
    }

    private func makeLoadedPlugin(
        plugin: any TypeWhisperPlugin,
        pluginId: String,
        directory: URL
    ) throws -> LoadedPlugin {
        let bundleURL = directory.appendingPathComponent("\(pluginId).bundle", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": pluginId,
            "CFBundleName": "Downloaded Models Test Plugin",
            "CFBundlePackageType": "BNDL",
            "CFBundleVersion": "1",
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
        try infoData.write(to: contentsURL.appendingPathComponent("Info.plist"))
        let bundle = try XCTUnwrap(Bundle(url: bundleURL))
        let manifest = PluginManifest(
            id: pluginId,
            name: "Downloaded Models Test Plugin",
            version: "1.0.0",
            principalClass: "MockDownloadedModelPlugin"
        )
        return LoadedPlugin(
            manifest: manifest,
            instance: plugin,
            bundle: bundle,
            sourceURL: bundleURL,
            isEnabled: true
        )
    }

    private func restoreDefault(key: String, value: Any?) {
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

@MainActor
final class LocalLLMPluginModelPolicyTests: XCTestCase {
    private struct LocalizedOnlyError: LocalizedError, CustomStringConvertible {
        let message: String

        var errorDescription: String? { message }
        var description: String { "LocalizedOnlyError" }
    }

    private actor RequestRecorder {
        private var request: URLRequest?

        func set(_ request: URLRequest) {
            self.request = request
        }

        func get() -> URLRequest? {
            request
        }
    }

    private final class MockEventBus: EventBusProtocol {
        @discardableResult
        func subscribe(handler: @escaping @Sendable (TypeWhisperEvent) async -> Void) -> UUID { UUID() }
        func unsubscribe(id: UUID) {}
    }

    private final class MockHostServices: HostServices, HostModelLifecyclePolicyProviding, @unchecked Sendable {
        private var defaults: [String: Any]
        private var secrets: [String: String]

        let pluginDataDirectory: URL
        let eventBus: EventBusProtocol = MockEventBus()
        var activeAppBundleId: String?
        var activeAppName: String?
        var availableRuleNames: [String] = []
        var shouldRestoreLoadedModelsPassively: Bool
        private(set) var capabilitiesChangedCount = 0
        private(set) var streamingDisplayActiveValues: [Bool] = []

        init(
            pluginDataDirectory: URL,
            defaults: [String: Any] = [:],
            secrets: [String: String] = [:],
            shouldRestoreLoadedModelsPassively: Bool = true
        ) {
            self.pluginDataDirectory = pluginDataDirectory
            self.defaults = defaults
            self.secrets = secrets
            self.shouldRestoreLoadedModelsPassively = shouldRestoreLoadedModelsPassively
        }

        func storeSecret(key: String, value: String) throws { secrets[key] = value }
        func loadSecret(key: String) -> String? { secrets[key] }
        func userDefault(forKey key: String) -> Any? { defaults[key] }
        func setUserDefault(_ value: Any?, forKey key: String) { defaults[key] = value }
        func notifyCapabilitiesChanged() { capabilitiesChangedCount += 1 }
        func setStreamingDisplayActive(_ active: Bool) { streamingDisplayActiveValues.append(active) }
    }

    func testGemma4SupportedModelsRemainTheRecommendedDenseVariants() {
        XCTAssertEqual(
            LocalLLMPlugin.supportedModelDefinitions.map(\.id),
            ["gemma-4-e2b-it-4bit", "gemma-4-e4b-it-4bit", "gemma-4-e4b-it-8bit"]
        )
    }

    func testGemma4ExperimentalModelsExposeWarnings() {
        let experimentalModels = LocalLLMPlugin.availableModels.filter { !$0.isSupported }

        XCTAssertEqual(
            experimentalModels.map(\.id),
            ["gemma-4-26b-a4b-it-4bit", "qwen3.5-2b-4bit", "qwen3.5-0.8b-6bit", "lfm2.5-2.6b-4bit"]
        )
        XCTAssertTrue(experimentalModels.allSatisfy { ($0.experimentalWarning ?? "").isEmpty == false })
    }

    func testOnlyGemmaModelsStopAtGemmaTurnToken() {
        for model in LocalLLMPlugin.availableModels {
            XCTAssertEqual(
                model.extraEOSTokens,
                model.id.hasPrefix("gemma-4-") ? ["<turn|>"] : [],
                model.id
            )
        }
    }

    func testProviderKeepsStableIdAfterRename() {
        let plugin = LocalLLMPlugin()

        XCTAssertEqual(plugin.llmProviderId, "Local LLM (MLX)")
        XCTAssertEqual(plugin.providerName, "Local LLM (MLX)")
        XCTAssertEqual(plugin.llmProviderLegacyAliases, ["Gemma 4 (MLX)"])
        XCTAssertEqual(plugin.llmProviderDisplayName, "Local LLM (MLX)")
    }

    func testPromptDisablesHybridReasoning() {
        XCTAssertEqual(LocalLLMPlugin.promptChatTemplateContext["enable_thinking"] as? Bool, false)
    }

    func testPromptOutputDropsReasoning() {
        XCTAssertEqual(LocalLLMPlugin.finalPromptOutput("  Hallo Welt.  "), "Hallo Welt.")
        XCTAssertEqual(
            LocalLLMPlugin.finalPromptOutput("<think>\nThe user wants a cleanup.\n</think>\n\nHallo Welt."),
            "Hallo Welt."
        )
        XCTAssertEqual(
            LocalLLMPlugin.finalPromptOutput("The user wants a cleanup. Keep German.</think>Hallo Welt."),
            "Hallo Welt."
        )
        XCTAssertEqual(LocalLLMPlugin.finalPromptOutput("<think>Still reasoning when the budget ran out"), "")
        XCTAssertEqual(
            LocalLLMPlugin.finalPromptOutput("Use <b>bold</b> for emphasis."),
            "Use <b>bold</b> for emphasis."
        )
    }

    func testGemma4ActivationPreservesExperimentalSelectedModel() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(
            pluginDataDirectory: appSupportDirectory,
            defaults: ["selectedLLMModel": "gemma-4-26b-a4b-it-4bit"]
        )
        let plugin = LocalLLMPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedLLMModelId, "gemma-4-26b-a4b-it-4bit")
        XCTAssertEqual(host.userDefault(forKey: "selectedLLMModel") as? String, "gemma-4-26b-a4b-it-4bit")
    }

    func testGemma4ActivationKeepsExperimentalLoadedModelForManualRestore() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(
            pluginDataDirectory: appSupportDirectory,
            defaults: [
                "selectedLLMModel": "gemma-4-e2b-it-4bit",
                "loadedModel": "gemma-4-26b-a4b-it-4bit"
            ]
        )
        let plugin = LocalLLMPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "gemma-4-26b-a4b-it-4bit")
        XCTAssertEqual(plugin.modelState, .notLoaded)
    }

    func testGemma4ActivationSkipsPassiveRestoreWhenHostDisallowsIt() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(
            pluginDataDirectory: appSupportDirectory,
            defaults: [
                "selectedLLMModel": "gemma-4-e2b-it-4bit",
                "loadedModel": "retired-or-unavailable-model"
            ],
            shouldRestoreLoadedModelsPassively: false
        )
        let plugin = LocalLLMPlugin()

        plugin.activate(host: host)

        XCTAssertFalse(plugin.shouldRestoreLoadedModelsPassively)
        XCTAssertEqual(plugin.selectedLLMModelId, "gemma-4-e2b-it-4bit")
        XCTAssertEqual(host.userDefault(forKey: "selectedLLMModel") as? String, "gemma-4-e2b-it-4bit")
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "retired-or-unavailable-model")
        XCTAssertEqual(plugin.modelState, .notLoaded)
    }

    func testGemma4RestoreClearsStaleLoadedModelWhenDownloadsAreDisabled() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let modelDirectory = gemmaModelDirectory(appSupportDirectory: appSupportDirectory, model: model)
        try writePartialGemmaCache(at: modelDirectory)
        let host = MockHostServices(
            pluginDataDirectory: appSupportDirectory,
            defaults: ["loadedModel": model.id]
        )
        let plugin = LocalLLMPlugin()
        plugin.activate(host: host)

        await plugin.restoreLoadedModel(allowDownloads: false)

        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertEqual(plugin.modelState, .notLoaded)
    }

    func testGemma4CancelModelLoadResetsProgressAndState() throws {
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))

        plugin.beginModelLoad(for: model, isAlreadyDownloaded: false)
        plugin.cancelModelLoad()

        XCTAssertEqual(plugin.modelState, .notLoaded)
        XCTAssertEqual(plugin.currentDownloadProgress, 0)
        XCTAssertEqual(plugin.selectedLLMModelId, model.id)
    }

    func testGemma4DownloadActivityIsIndeterminateUntilVisibleProgress() throws {
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))

        plugin.beginModelLoad(for: model, isAlreadyDownloaded: false)

        let activity = try XCTUnwrap(plugin.currentSettingsActivity)
        XCTAssertEqual(activity.message, "Downloading model")
        XCTAssertNil(activity.progress)
        XCTAssertFalse(plugin.hasVisibleDownloadProgress)
    }

    func testGemma4DownloadActivityReportsVisibleProgress() throws {
        let plugin = LocalLLMPlugin()
        let generation = plugin.startModelLoadTimeoutForTesting(modelName: "Gemma 4 E2B")

        plugin.recordModelLoadProgressForTesting(
            completedUnitCount: 500_000,
            fraction: 0.5,
            generation: generation
        )

        let activity = try XCTUnwrap(plugin.currentSettingsActivity)
        XCTAssertEqual(activity.message, "Downloading model")
        XCTAssertEqual(activity.progress ?? 0, 0.39, accuracy: 0.001)
        XCTAssertTrue(plugin.hasVisibleDownloadProgress)
    }

    func testGemma4PartialCacheIsNotTreatedAsDownloaded() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let modelDirectory = gemmaModelDirectory(appSupportDirectory: appSupportDirectory, model: model)
        try writePartialGemmaCache(at: modelDirectory)

        plugin.activate(host: host)

        XCTAssertTrue(plugin.hasCachedModelFiles(model))
        XCTAssertFalse(plugin.isModelDownloaded(model))
        XCTAssertFalse(plugin.downloadedModels.contains { $0.id == model.id })
    }

    func testGemma4HubCacheOnlyIsNotDownloadedButCanBeRemoved() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let hubCacheDirectory = gemmaHubCacheDirectory(appSupportDirectory: appSupportDirectory, model: model)
        try writeHubGemmaCache(at: hubCacheDirectory)

        plugin.activate(host: host)

        XCTAssertTrue(plugin.hasCachedModelFiles(model))
        XCTAssertFalse(plugin.isModelDownloaded(model))
        XCTAssertFalse(plugin.downloadedModels.contains { $0.id == model.id })

        try await plugin.deleteDownloadedModel(model.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: hubCacheDirectory.path))
        XCTAssertFalse(plugin.hasCachedModelFiles(model))
    }

    func testGemma4ValidMinimalCacheIsTreatedAsDownloaded() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e4b-it-4bit"))
        let modelDirectory = gemmaModelDirectory(appSupportDirectory: appSupportDirectory, model: model)
        try writeUsableGemmaCache(at: modelDirectory)

        plugin.activate(host: host)

        XCTAssertTrue(plugin.hasCachedModelFiles(model))
        XCTAssertTrue(plugin.isModelDownloaded(model))
        XCTAssertEqual(plugin.downloadedModels.map(\.id), [model.id])
    }

    func testGemma4ByteProgressBelowVisibleThresholdPreventsFalseTimeout() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        plugin.activate(host: host)
        plugin.setModelLoadTimeoutForTesting(.milliseconds(500))
        let generation = plugin.startModelLoadTimeoutForTesting(modelName: "Gemma 4 E2B")

        for step in 1 ... 6 {
            try await Task.sleep(for: .milliseconds(100))
            plugin.recordModelLoadProgressForTesting(
                completedUnitCount: Int64(step),
                fraction: Double(step) * 0.0001,
                generation: generation
            )
        }

        XCTAssertEqual(plugin.modelState, .downloading)
        XCTAssertEqual(plugin.currentDownloadProgress, 0)
        XCTAssertFalse(plugin.hasVisibleDownloadProgress)
        XCTAssertEqual(host.capabilitiesChangedCount, 0)
        plugin.cancelModelLoad()
    }

    func testGemma4SnapshotChildProgressProducesEffectiveCompletedBytes() {
        let completedUnitCount = LocalLLMPlugin.effectiveCompletedUnitCountForTesting(
            completedUnitCount: 0,
            totalUnitCount: 3_550_000_000,
            fraction: 0.0005
        )

        XCTAssertEqual(completedUnitCount, 1_775_000)
    }

    func testGemma4NetworkTaskBytesDriveProgressWhenSnapshotParentIsStatic() throws {
        let report = try XCTUnwrap(LocalLLMPlugin.sampledDownloadProgressForTesting(
            snapshotCompletedUnitCount: 0,
            snapshotTotalUnitCount: 3_550_000_000,
            snapshotFraction: 0,
            receivedBytesByTask: [
                41: 250_000_000,
                42: 105_000_000,
            ]
        ))

        XCTAssertEqual(report.completedUnitCount, 355_000_000)
        XCTAssertEqual(report.totalUnitCount, 3_550_000_000)
        XCTAssertFalse(report.isSnapshotComplete)
    }

    func testGemma4NetworkTaskBytesCannotFinishBeforeSnapshotCompletes() throws {
        let inFlightReport = try XCTUnwrap(LocalLLMPlugin.sampledDownloadProgressForTesting(
            snapshotCompletedUnitCount: 0,
            snapshotTotalUnitCount: 1_000,
            snapshotFraction: 0,
            receivedBytesByTask: [7: 1_000]
        ))
        let completedReport = try XCTUnwrap(LocalLLMPlugin.sampledDownloadProgressForTesting(
            snapshotCompletedUnitCount: 1_000,
            snapshotTotalUnitCount: 1_000,
            snapshotFraction: 1,
            receivedBytesByTask: [7: 1_000]
        ))

        XCTAssertEqual(inFlightReport.completedUnitCount, 999)
        XCTAssertFalse(inFlightReport.isSnapshotComplete)
        XCTAssertEqual(completedReport.completedUnitCount, 1_000)
        XCTAssertTrue(completedReport.isSnapshotComplete)
    }

    func testGemma4UnchangedByteCountTriggersDownloadTimeout() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        plugin.activate(host: host)
        plugin.setModelLoadTimeoutForTesting(.milliseconds(40))

        let generation = plugin.startModelLoadTimeoutForTesting(modelName: "Gemma 4 E4B")
        plugin.recordModelLoadProgressForTesting(
            completedUnitCount: 250_000,
            fraction: 0.25,
            generation: generation
        )
        plugin.recordModelLoadProgressForTesting(
            completedUnitCount: 250_000,
            fraction: 0.25,
            generation: generation
        )
        try await waitUntil("Gemma 4 timeout error") {
            if case .error = plugin.modelState {
                return true
            }
            return false
        }

        guard case .error(let message) = plugin.modelState else {
            return XCTFail("Expected Gemma 4 load timeout to set an error state")
        }
        XCTAssertTrue(message.contains("Downloading"))
        XCTAssertTrue(message.contains("Gemma 4 E4B"))
        XCTAssertTrue(message.contains("25.00%"))
        XCTAssertTrue(message.contains("five minutes"))
        XCTAssertEqual(plugin.currentDownloadProgress, 0)
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertGreaterThanOrEqual(host.capabilitiesChangedCount, 1)
    }

    func testGemma4ReplacementLoadKeepsDownloadWatchdogActive() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        plugin.activate(host: host)
        plugin.setLoadedModelIdForTesting("gemma-4-e2b-it-4bit")
        plugin.setModelLoadTimeoutForTesting(.milliseconds(40))

        plugin.startModelLoadTimeoutForTesting(modelName: "Gemma 4 E4B")
        try await waitUntil("replacement Gemma 4 timeout error") {
            if case .error = plugin.modelState {
                return true
            }
            return false
        }

        guard case .error(let message) = plugin.modelState else {
            return XCTFail("Expected a stalled replacement load to time out")
        }
        XCTAssertTrue(message.contains("Gemma 4 E4B"))
        XCTAssertFalse(plugin.isAvailable)
    }

    func testGemma4CompletedDownloadUsesLongerPreparationTimeout() {
        let plugin = LocalLLMPlugin()
        plugin.setModelLoadTimeoutsForTesting(
            downloadInactivity: .milliseconds(40),
            preparation: .milliseconds(180)
        )
        let generation = plugin.startModelLoadTimeoutForTesting(
            modelName: "Gemma 4 E2B",
            scheduleWatchdog: false
        )
        XCTAssertEqual(plugin.currentModelLoadTimeoutForTesting(), .milliseconds(40))

        plugin.recordModelLoadProgressForTesting(
            completedUnitCount: 1_000,
            totalUnitCount: 1_000,
            fraction: 1.0,
            generation: generation
        )

        XCTAssertEqual(plugin.modelState, .loading)
        XCTAssertEqual(plugin.currentDownloadProgress, 0.9, accuracy: 0.001)
        XCTAssertEqual(plugin.currentSettingsActivity?.message, "Preparing model")
        XCTAssertEqual(plugin.currentModelLoadTimeoutForTesting(), .milliseconds(180))

        XCTAssertTrue(plugin.applyModelLoadTimeoutForTesting(
            generation: generation,
            modelName: "Gemma 4 E2B"
        ))

        guard case .error(let message) = plugin.modelState else {
            return XCTFail("Expected Gemma 4 preparation timeout to set an error state")
        }
        XCTAssertTrue(message.contains("Preparing"))
        XCTAssertTrue(message.contains("Gemma 4 E2B"))
        XCTAssertTrue(message.contains("100.00%"))
        XCTAssertTrue(message.contains("15 minutes"))
        XCTAssertTrue(message.contains("downloaded model was kept"))
        XCTAssertEqual(plugin.currentDownloadProgress, 0)
    }

    func testGemma4LateProgressFromInvalidatedLoadIsIgnored() throws {
        let plugin = LocalLLMPlugin()
        let generation = plugin.startModelLoadTimeoutForTesting(modelName: "Gemma 4 E4B")

        plugin.invalidateModelLoadForTesting()
        plugin.recordModelLoadProgressForTesting(
            completedUnitCount: 1_000,
            totalUnitCount: 1_000,
            fraction: 1.0,
            generation: generation
        )

        XCTAssertEqual(plugin.currentDownloadProgress, 0)
        XCTAssertEqual(plugin.modelState, .downloading)
    }

    func testGemma4CancelInvalidatesPendingTimeout() async throws {
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))

        plugin.setModelLoadTimeoutForTesting(.milliseconds(40))
        let generation = plugin.startModelLoadTimeoutForTesting(modelName: model.displayName)
        plugin.cancelModelLoad()
        plugin.recordModelLoadProgressForTesting(
            completedUnitCount: 1_000,
            totalUnitCount: 1_000,
            fraction: 1.0,
            generation: generation
        )
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertFalse(plugin.isCurrentModelLoadForTesting(generation))
        XCTAssertEqual(plugin.modelState, .notLoaded)
        XCTAssertEqual(plugin.currentDownloadProgress, 0)
    }

    func testGemma4UnsupportedModelTypeErrorsUseFriendlyMessage() throws {
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-26b-a4b-it-4bit"))
        let error = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Model type gemma4 not supported"])

        let message = LocalLLMPlugin.userFacingLoadErrorMessage(for: error, modelDef: model)

        XCTAssertEqual(
            message,
            "Gemma 4 26B-A4B (4-bit, MoE) is experimental in this TypeWhisper release and may still fail to load. Recommended models: Gemma 4 E2B (4-bit), Gemma 4 E4B (4-bit), Gemma 4 E4B (8-bit)."
        )
    }

    func testGemma4UnhandledCheckpointKeysAreNotOfferedAsCacheReset() throws {
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-26b-a4b-it-4bit"))
        let unsupported = LocalizedOnlyError(
            message: #"Unhandled keys ["experts", "router"] in language_model.model.layers.0 in Gemma4TextModel.DecoderLayer"#
        )
        let missingWeight = LocalizedOnlyError(message: "Key lm_head.weight not found in Gemma4TextModel")

        XCTAssertFalse(LocalLLMPlugin.isRecoverableCacheLoadError(unsupported))
        XCTAssertTrue(LocalLLMPlugin.userFacingLoadErrorMessage(for: unsupported, modelDef: model).hasPrefix(
            "Gemma 4 26B-A4B (4-bit, MoE) is experimental in this TypeWhisper release"
        ))
        XCTAssertTrue(LocalLLMPlugin.isRecoverableCacheLoadError(missingWeight))
    }

    func testGemma4TimeoutErrorsSuggestRetryAndOptionalHuggingFaceToken() throws {
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let error = URLError(.timedOut)

        let message = LocalLLMPlugin.userFacingLoadErrorMessage(for: error, modelDef: model)

        XCTAssertEqual(
            message,
            "Download timed out while fetching the model from Hugging Face. Please retry. Adding an optional HuggingFace token in this plugin can also increase download rate limits."
        )
    }

    func testGemma4MissingWeightErrorsUseCacheRecoveryMessage() throws {
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let error = NSError(
            domain: "Test",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Key embed_vision.embedding_projection.weight not found in Gemma4MultiModalEmbedder.Linear"
            ]
        )

        let message = LocalLLMPlugin.userFacingLoadErrorMessage(for: error, modelDef: model)

        XCTAssertEqual(
            message,
            "The downloaded model cache appears incomplete or incompatible. Delete the cached model and download it again."
        )
    }

    func testGemma4CheckpointShapeErrorsUseCacheRecoveryMessage() throws {
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e4b-it-4bit"))
        let error = NSError(
            domain: "Test",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Checkpoint tensor shape mismatch for language_model.layers.0.self_attn.q_proj.weight"
            ]
        )

        let message = LocalLLMPlugin.userFacingLoadErrorMessage(for: error, modelDef: model)

        XCTAssertEqual(
            message,
            "The downloaded model cache appears incomplete or incompatible. Delete the cached model and download it again."
        )
    }

    func testGemma4MismatchedParameterShapeErrorsUseCacheRecoveryMessage() throws {
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e4b-it-4bit"))
        let error = NSError(
            domain: "Test",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Mismatched parameter language_model.model.per_layer_model_projection.weight in Gemma4.Gemma4TextLanguageModel.Gemma4TextBackbone.Gemma4ScaledLinear shape. Actual [10752, 320], expected [10752, 2560]"
            ]
        )

        let message = LocalLLMPlugin.userFacingLoadErrorMessage(for: error, modelDef: model)

        XCTAssertEqual(
            message,
            "The downloaded model cache appears incomplete or incompatible. Delete the cached model and download it again."
        )
    }

    func testGemma4LocalizedOnlyMismatchedParameterShapeErrorsUseCacheRecoveryMessage() throws {
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let error = LocalizedOnlyError(
            message: "Mismatched parameter language_model.model.per_layer_model_projection.weight in Gemma4Model.Gemma4TextModel.Gemma4TextModelInner.ScaledLinear shape. Actual [8960, 192], expected [8960, 1536]"
        )

        let message = LocalLLMPlugin.userFacingLoadErrorMessage(for: error, modelDef: model)

        XCTAssertEqual(
            message,
            "The downloaded model cache appears incomplete or incompatible. Delete the cached model and download it again."
        )
    }

    func testGemma4ResetCachedModelDeletesCacheAndClearsLoadedState() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let modelDirectory = appSupportDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(model.repoId, isDirectory: true)
        let hubCacheDirectory = gemmaHubCacheDirectory(appSupportDirectory: appSupportDirectory, model: model)
        let hubLockDirectory = gemmaHubLockDirectory(appSupportDirectory: appSupportDirectory, model: model)
        try writeUsableGemmaCache(at: modelDirectory)
        try writeHubGemmaCache(at: hubCacheDirectory)
        try FileManager.default.createDirectory(at: hubLockDirectory, withIntermediateDirectories: true)

        plugin.activate(host: host)
        host.setUserDefault(model.id, forKey: "loadedModel")
        plugin.beginModelLoad(for: model, isAlreadyDownloaded: true)

        plugin.resetCachedModel(model)

        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hubCacheDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hubLockDirectory.path))
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertEqual(plugin.modelState, .notLoaded)
        XCTAssertEqual(plugin.currentDownloadProgress, 0)
        XCTAssertGreaterThanOrEqual(host.capabilitiesChangedCount, 2)
    }

    func testGemma4UnloadModelPreservesDownloadedCache() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(pluginDataDirectory: appSupportDirectory)
        let plugin = LocalLLMPlugin()
        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let modelDirectory = gemmaModelDirectory(appSupportDirectory: appSupportDirectory, model: model)
        try writeUsableGemmaCache(at: modelDirectory)

        plugin.activate(host: host)
        try await Task.sleep(nanoseconds: 10_000_000)
        host.setUserDefault(model.id, forKey: "loadedModel")
        plugin.beginModelLoad(for: model, isAlreadyDownloaded: true)

        plugin.unloadModel()

        XCTAssertTrue(FileManager.default.fileExists(atPath: modelDirectory.path))
        XCTAssertTrue(plugin.isModelDownloaded(model))
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertEqual(plugin.modelState, .notLoaded)
        XCTAssertEqual(plugin.currentDownloadProgress, 0)
    }

    func testGemma4DeleteDownloadedModelClearsSelectionAndCache() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let model = try XCTUnwrap(LocalLLMPlugin.modelDefinition(for: "gemma-4-e2b-it-4bit"))
        let host = MockHostServices(
            pluginDataDirectory: appSupportDirectory,
            defaults: ["selectedLLMModel": model.id]
        )
        let plugin = LocalLLMPlugin()
        let modelDirectory = gemmaModelDirectory(appSupportDirectory: appSupportDirectory, model: model)
        let hubCacheDirectory = gemmaHubCacheDirectory(appSupportDirectory: appSupportDirectory, model: model)
        let hubLockDirectory = gemmaHubLockDirectory(appSupportDirectory: appSupportDirectory, model: model)
        try writeUsableGemmaCache(at: modelDirectory)
        try writeHubGemmaCache(at: hubCacheDirectory)
        try FileManager.default.createDirectory(at: hubLockDirectory, withIntermediateDirectories: true)

        plugin.activate(host: host)
        try await Task.sleep(nanoseconds: 10_000_000)
        host.setUserDefault(model.id, forKey: "loadedModel")

        XCTAssertEqual(plugin.downloadedModels.map(\.id), [model.id])

        try await plugin.deleteDownloadedModel(model.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hubCacheDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hubLockDirectory.path))
        XCTAssertNil(plugin.selectedLLMModelId)
        XCTAssertNil(host.userDefault(forKey: "selectedLLMModel"))
        XCTAssertNil(host.userDefault(forKey: "loadedModel"))
        XCTAssertGreaterThanOrEqual(host.capabilitiesChangedCount, 1)
    }

    private struct WaitUntilTimeout: Error {}

    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(1),
        pollInterval: Duration = .milliseconds(5),
        condition: @escaping () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)

        while !condition() {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for \(description)")
                throw WaitUntilTimeout()
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    private func gemmaModelDirectory(appSupportDirectory: URL, model: LocalLLMModelDef) -> URL {
        appSupportDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(model.repoId, isDirectory: true)
    }

    private func gemmaHubCacheDirectory(appSupportDirectory: URL, model: LocalLLMModelDef) -> URL {
        appSupportDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("models--" + model.repoId.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    private func gemmaHubLockDirectory(appSupportDirectory: URL, model: LocalLLMModelDef) -> URL {
        appSupportDirectory
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(".locks", isDirectory: true)
            .appendingPathComponent("models--" + model.repoId.replacingOccurrences(of: "/", with: "--"), isDirectory: true)
    }

    private func writePartialGemmaCache(at modelDirectory: URL) throws {
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        try Data("partial".utf8).write(to: modelDirectory.appendingPathComponent("model.safetensors"))
    }

    private func writeUsableGemmaCache(at modelDirectory: URL) throws {
        try FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: modelDirectory.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: modelDirectory.appendingPathComponent("tokenizer.json"))
        try Data("weights".utf8).write(to: modelDirectory.appendingPathComponent("model.safetensors"))
    }

    private func writeHubGemmaCache(at cacheDirectory: URL) throws {
        let snapshotDirectory = cacheDirectory
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent("revision", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshotDirectory, withIntermediateDirectories: true)
        try Data("hub weights".utf8).write(to: snapshotDirectory.appendingPathComponent("model.safetensors"))
    }

    func testGemma4ValidatesHuggingFaceTokenAgainstWhoAmIEndpoint() async throws {
        let plugin = LocalLLMPlugin()
        let requestRecorder = RequestRecorder()

        let isValid = await plugin.validateHuggingFaceToken("hf_test_123") { request in
            await requestRecorder.set(request)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let data = Data(#"{"name":"typewhisper","type":"user"}"#.utf8)
            return (data, response)
        }

        XCTAssertTrue(isValid)
        let maybeRequest = await requestRecorder.get()
        let request = try XCTUnwrap(maybeRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://huggingface.co/api/whoami-v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer hf_test_123")
        XCTAssertEqual(request.httpMethod, "GET")
    }

    func testGemma4RejectsInvalidHuggingFaceTokenResponses() async {
        let plugin = LocalLLMPlugin()

        let isValid = await plugin.validateHuggingFaceToken("hf_invalid") { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(), response)
        }

        XCTAssertFalse(isValid)
    }

    func testGemma4UsesTemperatureControllableProviderPath() {
        let plugin: any LLMProviderPlugin = LocalLLMPlugin()

        XCTAssertTrue(plugin is any LLMTemperatureControllableProvider)
    }

    func testGemma4PromptPrefillStepSizeIsReducedForLargerModels() {
        XCTAssertEqual(LocalLLMPlugin.promptPrefillStepSize(for: "gemma-4-e2b-it-4bit"), 256)
        XCTAssertEqual(LocalLLMPlugin.promptPrefillStepSize(for: "gemma-4-e4b-it-4bit"), 128)
        XCTAssertEqual(LocalLLMPlugin.promptPrefillStepSize(for: "gemma-4-e4b-it-8bit"), 128)
        XCTAssertEqual(LocalLLMPlugin.promptPrefillStepSize(for: "gemma-4-26b-a4b-it-4bit"), 64)
        XCTAssertEqual(LocalLLMPlugin.promptPrefillStepSize(for: nil), 128)
    }

    func testQwen3ValidatesHuggingFaceTokenAgainstWhoAmIEndpoint() async throws {
        let plugin = Qwen3Plugin()
        let requestRecorder = RequestRecorder()

        let isValid = await plugin.validateHuggingFaceToken("hf_qwen3_test") { request in
            await requestRecorder.set(request)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let data = Data(#"{"name":"typewhisper","auth":{"type":"access_token"}}"#.utf8)
            return (data, response)
        }

        XCTAssertTrue(isValid)
        let maybeRequest = await requestRecorder.get()
        let request = try XCTUnwrap(maybeRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://huggingface.co/api/whoami-v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer hf_qwen3_test")
        XCTAssertEqual(request.httpMethod, "GET")
    }

    func testQwen3RejectsInvalidHuggingFaceTokenResponses() async {
        let plugin = Qwen3Plugin()

        let isValid = await plugin.validateHuggingFaceToken("hf_invalid") { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(), response)
        }

        XCTAssertFalse(isValid)
    }

    func testVoxtralValidatesHuggingFaceTokenAgainstWhoAmIEndpoint() async throws {
        let plugin = VoxtralPlugin()
        let requestRecorder = RequestRecorder()

        let isValid = await plugin.validateHuggingFaceToken("hf_voxtral_test") { request in
            await requestRecorder.set(request)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let data = Data(#"{"name":"typewhisper","type":"user"}"#.utf8)
            return (data, response)
        }

        XCTAssertTrue(isValid)
        let maybeRequest = await requestRecorder.get()
        let request = try XCTUnwrap(maybeRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://huggingface.co/api/whoami-v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer hf_voxtral_test")
        XCTAssertEqual(request.httpMethod, "GET")
    }

    func testVoxtralRejectsInvalidHuggingFaceTokenResponses() async {
        let plugin = VoxtralPlugin()

        let isValid = await plugin.validateHuggingFaceToken("hf_invalid") { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(), response)
        }

        XCTAssertFalse(isValid)
    }

    func testGraniteValidatesHuggingFaceTokenAgainstWhoAmIEndpoint() async throws {
        let plugin = GranitePlugin()
        let requestRecorder = RequestRecorder()

        let isValid = await plugin.validateHuggingFaceToken("hf_granite_test") { request in
            await requestRecorder.set(request)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let data = Data(#"{"name":"typewhisper","type":"user"}"#.utf8)
            return (data, response)
        }

        XCTAssertTrue(isValid)
        let maybeRequest = await requestRecorder.get()
        let request = try XCTUnwrap(maybeRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://huggingface.co/api/whoami-v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer hf_granite_test")
        XCTAssertEqual(request.httpMethod, "GET")
    }

    func testGraniteRejectsInvalidHuggingFaceTokenResponses() async {
        let plugin = GranitePlugin()

        let isValid = await plugin.validateHuggingFaceToken("hf_invalid") { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(), response)
        }

        XCTAssertFalse(isValid)
    }

    func testWhisperKitValidatesHuggingFaceTokenAgainstWhoAmIEndpoint() async throws {
        let plugin = WhisperKitPlugin()
        let requestRecorder = RequestRecorder()

        let isValid = await plugin.validateHuggingFaceToken("hf_whisperkit_test") { request in
            await requestRecorder.set(request)
            let response = HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let data = Data(#"{"name":"typewhisper","type":"user"}"#.utf8)
            return (data, response)
        }

        XCTAssertTrue(isValid)
        let maybeRequest = await requestRecorder.get()
        let request = try XCTUnwrap(maybeRequest)
        XCTAssertEqual(request.url?.absoluteString, "https://huggingface.co/api/whoami-v2")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer hf_whisperkit_test")
        XCTAssertEqual(request.httpMethod, "GET")
    }

    func testWhisperKitRejectsInvalidHuggingFaceTokenResponses() async {
        let plugin = WhisperKitPlugin()

        let isValid = await plugin.validateHuggingFaceToken("hf_invalid") { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (Data(), response)
        }

        XCTAssertFalse(isValid)
    }

    func testWhisperKitActivationKeepsPersistedLoadedModelForAutoRestore() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let host = MockHostServices(
            pluginDataDirectory: appSupportDirectory,
            defaults: [
                "selectedModel": "openai_whisper-tiny",
                "loadedModel": "openai_whisper-tiny",
            ]
        )
        let plugin = WhisperKitPlugin()

        plugin.activate(host: host)

        XCTAssertEqual(plugin.selectedModelId, "openai_whisper-tiny")
        XCTAssertFalse(plugin.isConfigured)
        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "openai_whisper-tiny")
    }

}

final class PluginDictionaryGuardTests: XCTestCase {
    func testWhisperKitConditioningPromptClampsPlainTermListsTo500Characters() {
        let prompt = PluginDictionaryTerms.prompt(from: makeLongTerms(count: 80, length: 18), maxLength: 10_000)
        let conditioned = WhisperKitPlugin.conditioningPrompt(from: prompt)

        XCTAssertNotNil(conditioned)
        XCTAssertTrue(conditioned?.hasPrefix("The audio may contain these names or technical terms: ") == true)
        XCTAssertLessThanOrEqual(conditioned?.count ?? .max, 500)
    }

    func testWhisperKitSanitizedStreamingTextRemovesConditioningPromptPrefix() {
        let prompt = "AssemblyAI, Deepgram, Gemini, Nova 2, Nova 3, OpenAI, Speechmatics, Whisper"
        let conditioned = WhisperKitPlugin.conditioningPrompt(from: prompt)

        XCTAssertEqual(
            WhisperKitPlugin.sanitizedStreamingText(
                "\(conditioned ?? "") hello world",
                conditioningPrompt: conditioned
            ),
            "hello world"
        )
    }

    func testDeepgramSupportedLanguagesIncludeMultilingualCodeSwitchingMode() {
        XCTAssertTrue(DeepgramPlugin().supportedLanguages.contains("multi"))
        XCTAssertTrue(DeepgramPlugin.nova2SupportedLanguages.contains("multi"))
    }

    func testDeepgramSupportedLanguagesFollowSelectedModel() {
        let plugin = DeepgramPlugin()

        plugin.selectModel("nova-3")
        let nova3 = Set(plugin.supportedLanguages)
        for code in ["ar", "kk", "en", "de", "en-GB", "zh-TW"] {
            XCTAssertTrue(nova3.contains(code), "Nova-3 should support \(code)")
        }

        plugin.selectModel("nova-2")
        let nova2 = Set(plugin.supportedLanguages)
        for code in ["en", "de", "en-GB", "de-CH", "nl-BE", "zh-TW"] {
            XCTAssertTrue(nova2.contains(code), "Nova-2 should support \(code)")
        }
        XCTAssertFalse(nova2.contains("ar"))
        XCTAssertFalse(nova2.contains("kk"))
        XCTAssertTrue(nova2.isSubset(of: nova3))
    }

    func testDeepgramModelSwitchDoesNotNotifyHost() {
        // The host switches models temporarily for per-flow overrides. Those switches must not
        // make observers re-normalize and persist their language selections.
        let host = TestHostServices()
        let plugin = DeepgramPlugin()
        plugin.activate(host: host)

        plugin.selectModel("nova-2")
        plugin.selectModel("nova-3")

        XCTAssertEqual(host.capabilityChangeCount, 0)
    }

    func testHostResolvesDeepgramLanguagesForModelOverride() {
        let plugin = DeepgramPlugin()
        plugin.selectModel("nova-2")
        let engine: any TranscriptionEnginePlugin = plugin

        XCTAssertTrue(engine.supportedLanguages(forModel: "nova-3").contains("ar"))
        XCTAssertFalse(engine.supportedLanguages(forModel: "nova-2").contains("ar"))
        XCTAssertEqual(engine.supportedLanguages(forModel: nil), DeepgramPlugin.nova2SupportedLanguages)
    }

    func testDeepgramRestoredModelSelectionDeterminesSupportedLanguages() {
        let nova2Plugin = DeepgramPlugin()
        nova2Plugin.activate(host: TestHostServices(userDefaults: ["selectedModel": "nova-2"]))
        XCTAssertEqual(nova2Plugin.supportedLanguages, DeepgramPlugin.nova2SupportedLanguages)

        let defaultPlugin = DeepgramPlugin()
        defaultPlugin.activate(host: TestHostServices())
        XCTAssertEqual(defaultPlugin.selectedModelId, "nova-3")
        XCTAssertEqual(defaultPlugin.supportedLanguages, DeepgramPlugin.nova3SupportedLanguages)
    }

    func testDeepgramExplicitNova3LanguagesSurviveNormalization() throws {
        let plugin = DeepgramPlugin()

        plugin.selectModel("nova-3")
        for code in ["ar", "kk", "en", "de"] {
            XCTAssertEqual(
                LanguageSelection.exact(code).normalizedForSupportedLanguages(plugin.supportedLanguages),
                .exact(code)
            )
        }

        plugin.selectModel("nova-2")
        XCTAssertEqual(
            LanguageSelection.exact("ar").normalizedForSupportedLanguages(plugin.supportedLanguages),
            .auto
        )
        XCTAssertEqual(
            LanguageSelection.exact("de").normalizedForSupportedLanguages(plugin.supportedLanguages),
            .exact("de")
        )

        let restURL = try DeepgramPlugin.restRequestURL(
            baseURL: "https://api.deepgram.com",
            modelId: "nova-3",
            language: "ar",
            prompt: nil
        )
        let streamingURL = try DeepgramPlugin.streamingRequestURL(
            baseURL: "https://api.deepgram.com",
            modelId: "nova-3",
            language: "kk",
            prompt: nil
        )
        func languageValues(in url: URL) -> [String] {
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .filter { $0.name == "language" }
                .compactMap(\.value)
        }
        XCTAssertEqual(languageValues(in: restURL), ["ar"])
        XCTAssertEqual(languageValues(in: streamingURL), ["kk"])

        // Without a language Deepgram assumes English; both paths detect it instead.
        for language in [nil, ""] as [String?] {
            let restURL = try DeepgramPlugin.restRequestURL(
                baseURL: "https://api.deepgram.com",
                modelId: "nova-3",
                language: language,
                prompt: nil
            )
            let streamingURL = try DeepgramPlugin.streamingRequestURL(
                baseURL: "https://api.deepgram.com",
                modelId: "nova-3",
                language: language,
                prompt: nil
            )
            XCTAssertEqual(languageValues(in: restURL), ["multi"])
            XCTAssertEqual(languageValues(in: streamingURL), ["multi"])
        }
    }

    func testDeepgramAdvertisesLiveDictationTranscription() {
        let plugin: Any = DeepgramPlugin()

        XCTAssertTrue(plugin is any LiveTranscriptionCapablePlugin)
        XCTAssertFalse(plugin is any LiveTranscriptionProgressModeProviding)
    }

    func testDeepgramSendsMultiForTwoSelectedLanguages() throws {
        let plugin = DeepgramPlugin()
        XCTAssertTrue(plugin.acceptsLanguageHints)
        XCTAssertTrue((plugin as Any) is any LiveLanguageHintTranscriptionCapablePlugin)

        func requestLanguage(_ selection: PluginLanguageSelection) throws -> [String] {
            let url = try DeepgramPlugin.restRequestURL(
                baseURL: "https://api.deepgram.com",
                modelId: "nova-3",
                language: DeepgramPlugin.requestLanguage(for: selection),
                prompt: nil
            )
            return (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .filter { $0.name == "language" }
                .compactMap(\.value)
        }

        XCTAssertEqual(try requestLanguage(PluginLanguageSelection(languageHints: ["en", "fr"])), ["multi"])
        XCTAssertEqual(try requestLanguage(PluginLanguageSelection(languageHints: ["fr"])), ["fr"])
        XCTAssertEqual(try requestLanguage(PluginLanguageSelection(requestedLanguage: "de")), ["de"])
        XCTAssertEqual(try requestLanguage(PluginLanguageSelection()), ["multi"])
    }

    func testDeepgramRemainsLoadableByDeclaredTypeWhisper16Host() throws {
        let sourceURL = TestSupport.repoRoot.appendingPathComponent(
            "TypeWhisperPluginSDK/Plugins/DeepgramPlugin/DeepgramPlugin.swift"
        )
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertFalse(source.contains("PluginHTTPClient.ensureNetworkAccessIsAllowed"))
        XCTAssertFalse(source.contains("LiveTranscriptionProgressModeProviding"))
    }

    func testDeepgramLocalNetworkPolicyAllowsNormalRuntime() {
        XCTAssertNoThrow(
            try DeepgramNetworkAccessPolicy.ensureAccessIsAllowed(arguments: ["TypeWhisper"])
        )
    }

    func testDeepgramLocalNetworkPolicyBlocksScreenshotAutomation() {
        XCTAssertThrowsError(
            try DeepgramNetworkAccessPolicy.ensureAccessIsAllowed(
                arguments: ["TypeWhisper", "--store-screenshots"]
            )
        ) { error in
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    func testDeepgramDictionaryQueryItemsLimitDictionaryTermsTo100AndPreserveOrder() {
        let prompt = PluginDictionaryTerms.prompt(from: makeLongTerms(count: 150, length: 10), maxLength: 10_000)
        let queryItems = DeepgramPlugin.dictionaryQueryItems(prompt: prompt, modelId: "nova-2")

        XCTAssertEqual(queryItems.count, 100)
        XCTAssertTrue(queryItems.allSatisfy { $0.name == "keywords" })
        XCTAssertEqual(queryItems.first?.value, "Term1-xxxx")
        XCTAssertEqual(queryItems.last?.value, "Term100-xx")
    }

    func testDeepgramNova3KeytermsStayWithinTokenBudgetAndPreserveOrder() {
        let prompt = PluginDictionaryTerms.prompt(from: makeLongTerms(count: 100, length: 10), maxLength: 10_000)
        let queryItems = DeepgramPlugin.dictionaryQueryItems(prompt: prompt, modelId: "nova-3")
        let keyterms = queryItems.compactMap(\.value)

        // Each 10-byte term counts 6 + 10 = 16 tokens, so 30 terms fill the 480-token budget.
        XCTAssertEqual(queryItems.count, 30)
        XCTAssertTrue(queryItems.allSatisfy { $0.name == "keyterm" })
        XCTAssertEqual(keyterms.first, "Term1-xxxx")
        XCTAssertEqual(keyterms.last, "Term30-xxx")
        XCTAssertLessThanOrEqual(
            keyterms.map(DeepgramPlugin.estimatedKeytermTokens).reduce(0, +),
            DeepgramPlugin.keytermTokenBudget
        )
        XCTAssertLessThan(DeepgramPlugin.keytermTokenBudget, DeepgramPlugin.keytermTokenLimit)
    }

    func testDeepgramKeytermTokenEstimateCountsUTF8BytesAndPerTermCost() {
        XCTAssertEqual(DeepgramPlugin.estimatedKeytermTokens("Deepgram"), 14)
        XCTAssertEqual(DeepgramPlugin.estimatedKeytermTokens("Zürich"), 13)
        XCTAssertEqual(DeepgramPlugin.estimatedKeytermTokens("東京"), 12)
    }

    func testDeepgramKeytermBudgetSkipsOnlyTermsThatDoNotFit() {
        // "TypeWhisper" counts 17 tokens and the long term 476, so the long term does not
        // fit, but the short terms after it still do.
        let longTerm = String(repeating: "x", count: 470)
        XCTAssertEqual(
            DeepgramPlugin.keytermsWithinTokenBudget(["TypeWhisper", longTerm, "Deepgram", "Kubernetes"]),
            ["TypeWhisper", "Deepgram", "Kubernetes"]
        )
        XCTAssertEqual(DeepgramPlugin.keytermsWithinTokenBudget([longTerm + "xxxxx"]), [])
    }

    func testDeepgramRESTRequestURLRejectsMalformedBaseURL() {
        XCTAssertThrowsError(
            try DeepgramPlugin.restRequestURL(
                baseURL: "https://api deepgram.com",
                modelId: "nova-3",
                language: nil,
                prompt: nil
            )
        ) { error in
            guard case PluginTranscriptionError.apiError(let message) = error else {
                return XCTFail("Expected apiError, got \(error)")
            }
            XCTAssertEqual(message, "Invalid base URL: https://api deepgram.com")
        }
    }

    func testDeepgramRESTRequestURLRejectsHostlessAndUnsupportedURLs() {
        for baseURL in ["not a URL", "file:///tmp/deepgram", "ftp://example.com"] {
            XCTAssertThrowsError(
                try DeepgramPlugin.restRequestURL(
                    baseURL: baseURL,
                    modelId: "nova-3",
                    language: nil,
                    prompt: nil
                ),
                baseURL
            ) { error in
                guard case PluginTranscriptionError.apiError = error else {
                    return XCTFail("Expected apiError for \(baseURL), got \(error)")
                }
            }
        }
    }

    func testDeepgramRESTRequestURLPreservesEndpointAndQueryParameters() throws {
        let prompt = PluginDictionaryTerms.prompt(from: ["TypeWhisper", "Deepgram"], maxLength: 10_000)
        let url = try DeepgramPlugin.restRequestURL(
            baseURL: "http://localhost:8080/deepgram",
            modelId: "nova-3",
            language: "de",
            prompt: prompt
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let queryItems = components.queryItems ?? []
        let firstValue = { (name: String) in
            queryItems.first(where: { $0.name == name })?.value
        }

        XCTAssertEqual(components.scheme, "http")
        XCTAssertEqual(components.host, "localhost")
        XCTAssertEqual(components.port, 8080)
        XCTAssertEqual(components.path, "/deepgram/v1/listen")
        XCTAssertEqual(firstValue("model"), "nova-3")
        XCTAssertEqual(firstValue("smart_format"), "true")
        XCTAssertEqual(firstValue("punctuate"), "true")
        XCTAssertEqual(firstValue("language"), "de")
        XCTAssertEqual(
            queryItems.filter { $0.name == "keyterm" }.compactMap(\.value),
            ["TypeWhisper", "Deepgram"]
        )
    }

    func testDeepgramStreamingRequestURLUsesMultilingualFallbackAndPreservesProxyURL() throws {
        let prompt = PluginDictionaryTerms.prompt(from: ["TypeWhisper", "Deepgram"], maxLength: 10_000)
        let url = try DeepgramPlugin.streamingRequestURL(
            baseURL: "http://localhost:8080/deepgram?gateway=true",
            modelId: "nova-3",
            language: nil,
            prompt: prompt
        )
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let queryItems = components.queryItems ?? []
        let firstValue = { (name: String) in
            queryItems.first(where: { $0.name == name })?.value
        }

        XCTAssertEqual(components.scheme, "http")
        XCTAssertEqual(components.host, "localhost")
        XCTAssertEqual(components.port, 8080)
        XCTAssertEqual(components.path, "/deepgram/v1/listen")
        XCTAssertEqual(firstValue("gateway"), "true")
        XCTAssertEqual(firstValue("model"), "nova-3")
        XCTAssertEqual(firstValue("language"), "multi")
        XCTAssertNil(firstValue("detect_language"))
        XCTAssertEqual(
            queryItems.filter { $0.name == "keyterm" }.compactMap(\.value),
            ["TypeWhisper", "Deepgram"]
        )
    }

    func testDeepgramWebSocketHostHeaderIncludesOnlyNonDefaultPorts() {
        XCTAssertEqual(
            DeepgramPlugin.webSocketHostHeader(host: "api.deepgram.com", port: 443, usesTLS: true),
            "api.deepgram.com"
        )
        XCTAssertEqual(
            DeepgramPlugin.webSocketHostHeader(host: "proxy.example", port: 8443, usesTLS: true),
            "proxy.example:8443"
        )
        XCTAssertEqual(
            DeepgramPlugin.webSocketHostHeader(host: "::1", port: 8080, usesTLS: false),
            "[::1]:8080"
        )
    }

    func testDeepgramLiveOutboundSerializesAudioBeforeFinalization() async throws {
        let audioStarted = DeepgramOutboundTestGate()
        let allowAudioToFinish = DeepgramOutboundTestGate()
        let events = DeepgramOutboundTestEvents()
        let outbound = DeepgramLiveOutboundOperationQueue(
            sendAudio: { _ in
                await events.append("audio-start")
                await audioStarted.open()
                await allowAudioToFinish.wait()
                await events.append("audio-end")
            },
            sendCloseStream: {
                await events.append("close-stream")
            },
            cancel: {}
        )

        let appendTask = Task {
            try await outbound.appendAudio(samples: [0.25, -0.25])
        }
        await audioStarted.wait()
        let finishTask = Task {
            try await outbound.finishIfNeeded()
        }

        try await Task.sleep(for: .milliseconds(25))
        let eventsWhileAudioIsPending = await events.snapshot()
        XCTAssertEqual(eventsWhileAudioIsPending, ["audio-start"])

        await allowAudioToFinish.open()
        try await appendTask.value
        let didFinish = try await finishTask.value
        XCTAssertTrue(didFinish)
        let finalEvents = await events.snapshot()
        XCTAssertEqual(finalEvents, ["audio-start", "audio-end", "close-stream"])
    }

    func testDeepgramStreamingRequestURLRejectsUnsupportedSchemes() {
        for baseURL in ["not a URL", "file:///tmp/deepgram", "ftp://example.com"] {
            XCTAssertThrowsError(
                try DeepgramPlugin.streamingRequestURL(
                    baseURL: baseURL,
                    modelId: "nova-3",
                    language: nil,
                    prompt: nil
                ),
                baseURL
            ) { error in
                guard case PluginTranscriptionError.apiError = error else {
                    return XCTFail("Expected apiError for \(baseURL), got \(error)")
                }
            }
        }
    }

    /// The results of a session without audio never end, which left the dictation processing.
    @available(macOS 26, *)
    func testSpeechAnalyzerLiveSessionWithoutAudioFinishes() async throws {
        let session = SpeechAnalyzerLiveSession(locale: Locale(identifier: "en_US"), prompt: nil) { _ in true }
        let finished = expectation(description: "finished")
        Task {
            do {
                let result = try await session.finish()
                XCTAssertEqual(result.text, "")
            } catch {
                XCTFail("finish() failed: \(error)")
            }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 5)
    }

    @available(macOS 26, *)
    func testSpeechAnalyzerInputRangesCoverAllSamplesInOrder() {
        let limit = SpeechAnalyzerPlugin.maxInputSampleCount
        XCTAssertEqual(SpeechAnalyzerPlugin.inputRanges(sampleCount: 0), [])
        XCTAssertEqual(SpeechAnalyzerPlugin.inputRanges(sampleCount: 1), [0..<1])
        XCTAssertEqual(SpeechAnalyzerPlugin.inputRanges(sampleCount: limit), [0..<limit])
        XCTAssertEqual(
            SpeechAnalyzerPlugin.inputRanges(sampleCount: 2 * limit + 1),
            [0..<limit, limit..<(2 * limit), (2 * limit)..<(2 * limit + 1)]
        )
    }

    /// SpeechAnalyzer transcribed only the end of a buffer longer than about 2.5 minutes (#2370).
    @available(macOS 26, *)
    func testSpeechAnalyzerGetsALongRecordingInShortInputsWithoutLosingSamples() async throws {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ))
        // 170 s and a short rest. The values repeat only after 30,011 samples, so a part that is
        // missing, doubled or in the wrong place shows.
        let expected = (0..<(170 * 16_000 + 123)).map { Int16($0 % 30_011) }

        var received: [Int16] = []
        var lengths: [Int] = []
        for await input in SpeechAnalyzerPlugin.analyzerInputs(
            from: expected.map { Float($0) / 32_768 },
            format: format
        ) {
            XCTAssertNil(input.bufferStartTime)
            let buffer = input.buffer
            let length = Int(buffer.frameLength)
            lengths.append(length)
            // Keeps the buffer alive while its samples are read.
            try withExtendedLifetime(buffer) {
                let channel = try XCTUnwrap(buffer.int16ChannelData)[0]
                received.append(contentsOf: UnsafeBufferPointer(start: channel, count: length))
            }
        }

        XCTAssertEqual(lengths, Array(repeating: 160_000, count: 17) + [123])
        XCTAssertTrue(received == expected)
    }

    @available(macOS 26, *)
    func testSpeechAnalyzerAnalysisContextLimitsDictionaryTermsTo100() {
        let prompt = PluginDictionaryTerms.prompt(from: makeLongTerms(count: 150, length: 10), maxLength: 10_000)
        let context = SpeechAnalyzerPlugin.analysisContext(from: prompt)
        let terms = context.contextualStrings[.general] ?? []

        XCTAssertEqual(terms.count, 100)
        XCTAssertEqual(terms.first, "Term1-xxxx")
        XCTAssertEqual(terms.last, "Term100-xx")
    }

    /// Without fastResults, Apple Speech sends its first live result only after the recording
    /// stops, so the live preview stays empty (#2204).
    @available(macOS 26, *)
    func testSpeechAnalyzerLiveSessionUsesApplesLiveAudioReportingOptions() {
        XCTAssertTrue(SpeechAnalyzerPlugin.liveSessionReportingOptions.contains(.fastResults))
        XCTAssertEqual(
            SpeechAnalyzerPlugin.liveSessionReportingOptions,
            SpeechTranscriber.Preset.progressiveTranscription.reportingOptions
        )
    }

    private func makeLongTerms(count: Int, length: Int) -> [String] {
        (1...count).map { index in
            let prefix = "Term\(index)-"
            let paddingLength = max(0, length - prefix.count)
            return prefix + String(repeating: "x", count: paddingLength)
        }
    }
}

final class ModelManagerActiveModelNameTests: XCTestCase {
    @MainActor
    func testActiveModelNameUsesCatalogDisplayNameForPersistedSelection() {
        let plugin = CatalogBackedTranscriptionPlugin(
            providerDisplayName: "Apple Speech",
            isConfigured: false,
            transcriptionModels: [],
            availableModels: [
                PluginModelInfo(id: "speechanalyzer-de_DE", displayName: "German (Germany)")
            ],
            selectedModelId: "speechanalyzer-de_DE"
        )

        XCTAssertEqual(ModelManagerService.activeModelName(for: plugin), "German (Germany)")
    }

    @MainActor
    func testActiveModelNameFallsBackToProviderNameForConfiguredModelessEngine() {
        let plugin = CatalogBackedTranscriptionPlugin(
            providerDisplayName: "Modeless Engine",
            isConfigured: true,
            transcriptionModels: [],
            availableModels: [],
            selectedModelId: nil
        )

        XCTAssertEqual(ModelManagerService.activeModelName(for: plugin), "Modeless Engine")
    }

    @MainActor
    func testActiveModelNameFallsBackToProviderNameForSelectedModelWithoutCatalog() {
        let plugin = CatalogBackedTranscriptionPlugin(
            providerDisplayName: "Apple Speech",
            isConfigured: false,
            transcriptionModels: [],
            availableModels: [],
            selectedModelId: "speechanalyzer-de_DE"
        )

        XCTAssertEqual(ModelManagerService.activeModelName(for: plugin), "Apple Speech")
    }

    @MainActor
    func testActiveModelNameIsNilForUnconfiguredEngineWithoutSelection() {
        let plugin = CatalogBackedTranscriptionPlugin(
            providerDisplayName: "Unconfigured Engine",
            isConfigured: false,
            transcriptionModels: [],
            availableModels: [],
            selectedModelId: nil
        )

        XCTAssertNil(ModelManagerService.activeModelName(for: plugin))
    }
}

@available(macOS 26, *)
final class SpeechAnalyzerSelectionPersistenceTests: XCTestCase {
    func testSelectedModelIdUsesPersistedLoadedModelWhenRuntimeModelIsUnloaded() {
        let host = TestHostServices(userDefaults: ["loadedModel": "speechanalyzer-de_DE"])

        XCTAssertEqual(
            SpeechAnalyzerPlugin.selectedModelId(loadedModelId: nil, host: host),
            "speechanalyzer-de_DE"
        )
    }

    func testSelectedModelIdPrefersRuntimeModelOverPersistedLoadedModel() {
        let host = TestHostServices(userDefaults: ["loadedModel": "speechanalyzer-de_DE"])

        XCTAssertEqual(
            SpeechAnalyzerPlugin.selectedModelId(loadedModelId: "speechanalyzer-en_US", host: host),
            "speechanalyzer-en_US"
        )
    }

    /// The Recorder's model override loads and saves its model. When the host asks for the
    /// dictation's model again, that one is saved before it loads, so a failed load can't bring
    /// the override's model back for the next dictation (#2144).
    func testRestoreRequestSavesTheRequestedModelBeforeItLoads() {
        let host = TestHostServices(
            userDefaults: ["loadedModel": "speechanalyzer-de_DE"],
            restoresLoadedModelsPassively: false
        )
        let plugin = SpeechAnalyzerPlugin()
        plugin.activate(host: host)
        defer { plugin.deactivate() }

        // A model the system doesn't offer, so the test loads no speech assets.
        plugin.triggerRestoreModel(forModel: "speechanalyzer-xx_TEST" as NSString)

        XCTAssertEqual(host.userDefault(forKey: "loadedModel") as? String, "speechanalyzer-xx_TEST")
        XCTAssertEqual(plugin.selectedModelId, "speechanalyzer-xx_TEST")
    }
}

private final class CatalogBackedTranscriptionPlugin: NSObject, TranscriptionModelCatalogProviding, @unchecked Sendable {
    static let pluginId = "test.catalog-backed-transcription-plugin"
    static let pluginName = "Catalog Backed Transcription Plugin"

    let providerId: String
    let providerDisplayName: String
    let isConfigured: Bool
    let transcriptionModels: [PluginModelInfo]
    let availableModels: [PluginModelInfo]
    let selectedModelId: String?
    let supportsTranslation = false
    let supportsStreaming = false
    let supportedLanguages: [String] = []

    required override init() {
        self.providerId = Self.pluginId
        self.providerDisplayName = Self.pluginName
        self.isConfigured = false
        self.transcriptionModels = []
        self.availableModels = []
        self.selectedModelId = nil
        super.init()
    }

    init(
        providerId: String = "catalogBacked",
        providerDisplayName: String,
        isConfigured: Bool,
        transcriptionModels: [PluginModelInfo],
        availableModels: [PluginModelInfo],
        selectedModelId: String?
    ) {
        self.providerId = providerId
        self.providerDisplayName = providerDisplayName
        self.isConfigured = isConfigured
        self.transcriptionModels = transcriptionModels
        self.availableModels = availableModels
        self.selectedModelId = selectedModelId
        super.init()
    }

    func activate(host: HostServices) {}
    func deactivate() {}
    func selectModel(_ modelId: String) {}

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?
    ) async throws -> PluginTranscriptionResult {
        throw PluginTranscriptionError.notConfigured
    }

    func transcribe(
        audio: AudioData,
        language: String?,
        translate: Bool,
        prompt: String?,
        onProgress: @Sendable @escaping (String) -> Bool
    ) async throws -> PluginTranscriptionResult {
        throw PluginTranscriptionError.notConfigured
    }
}

private final class TestHostServices: HostServices, HostModelLifecyclePolicyProviding, @unchecked Sendable {
    private var userDefaults: [String: Any]
    let shouldRestoreLoadedModelsPassively: Bool

    let pluginDataDirectory: URL
    let eventBus: EventBusProtocol = TestEventBus()
    let activeAppBundleId: String? = nil
    let activeAppName: String? = nil
    let availableRuleNames: [String] = []
    let availableWorkflows: [PluginWorkflowInfo] = []

    init(userDefaults: [String: Any] = [:], restoresLoadedModelsPassively: Bool = true) {
        self.userDefaults = userDefaults
        self.shouldRestoreLoadedModelsPassively = restoresLoadedModelsPassively
        self.pluginDataDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TypeWhisperTests-\(UUID().uuidString)", isDirectory: true)
    }

    func storeSecret(key: String, value: String) throws {}
    func loadSecret(key: String) -> String? { nil }
    func userDefault(forKey key: String) -> Any? { userDefaults[key] }

    func setUserDefault(_ value: Any?, forKey key: String) {
        userDefaults[key] = value
    }

    private(set) var capabilityChangeCount = 0

    func notifyCapabilitiesChanged() {
        capabilityChangeCount += 1
    }
    func setStreamingDisplayActive(_ active: Bool) {}
}

private final class TestEventBus: EventBusProtocol, @unchecked Sendable {
    func subscribe(handler: @escaping @Sendable (TypeWhisperEvent) async -> Void) -> UUID {
        UUID()
    }

    func unsubscribe(id: UUID) {}
}

final class WhisperKitSettingsStateTests: XCTestCase {
    func testApplyingExternalDeletionClearsStaleActiveModel() {
        let initial = WhisperKitSettingsPollState(
            modelState: .notLoaded,
            downloadProgress: 0,
            activeModelId: "openai_whisper-large-v3_turbo",
            downloadedModelIds: ["openai_whisper-large-v3_turbo"],
            isPolling: false
        )

        let updated = initial.applyingPolledPluginState(
            .notLoaded,
            downloadProgress: 0,
            selectedModelId: nil,
            downloadedModelIds: []
        )

        XCTAssertNil(updated.activeModelId)
        XCTAssertTrue(updated.downloadedModelIds.isEmpty)
    }

    func testApplyingNotLoadedStateClearsStaleLoadingAndStopsPolling() {
        let initial = WhisperKitSettingsPollState(
            modelState: .loading(phase: "loading"),
            downloadProgress: 0.9,
            activeModelId: "openai_whisper-large-v3_turbo",
            downloadedModelIds: ["openai_whisper-large-v3_turbo"],
            isPolling: true
        )

        let updated = initial.applyingPolledPluginState(
            .notLoaded,
            downloadProgress: 0,
            selectedModelId: "openai_whisper-large-v3_turbo",
            downloadedModelIds: ["openai_whisper-large-v3_turbo"]
        )

        XCTAssertEqual(updated.modelState, .notLoaded)
        XCTAssertEqual(updated.downloadProgress, 0)
        XCTAssertEqual(updated.activeModelId, "openai_whisper-large-v3_turbo")
        XCTAssertFalse(updated.isPolling)
    }

    func testBusyStateTreatsPrewarmingAsLoading() {
        let state = WhisperKitSettingsPollState(
            modelState: .loading(phase: "prewarming"),
            downloadProgress: 0.9,
            activeModelId: "openai_whisper-large-v3_turbo",
            downloadedModelIds: ["openai_whisper-large-v3_turbo"],
            isPolling: true
        )

        XCTAssertTrue(state.isBusy)
    }
}

@MainActor
final class PluginManagerLoadOrderTests: XCTestCase {
    func testSortedPluginBundleURLsPrioritizeEnabledBundlesBeforeDisabledOnes() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let pluginsDirectory = manager.pluginsDirectory
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)

        let disabledVoxtral = try makePluginBundle(
            at: pluginsDirectory,
            bundleName: "VoxtralPlugin.bundle",
            pluginId: "com.typewhisper.voxtral",
            pluginName: "Voxtral"
        )
        let enabledLocalLLM = try makePluginBundle(
            at: pluginsDirectory,
            bundleName: "LocalLLMPlugin.bundle",
            pluginId: "com.typewhisper.local-llm-mlx",
            pluginName: "Local LLM (MLX)"
        )
        let enabledParakeet = try makePluginBundle(
            at: pluginsDirectory,
            bundleName: "ParakeetPlugin.bundle",
            pluginId: "com.typewhisper.parakeet",
            pluginName: "Parakeet"
        )

        let voxtralKey = "plugin.com.typewhisper.voxtral.enabled"
        let localLLMKey = "plugin.com.typewhisper.local-llm-mlx.enabled"
        let parakeetKey = "plugin.com.typewhisper.parakeet.enabled"

        let defaults = UserDefaults.standard
        let originalVoxtral = defaults.object(forKey: voxtralKey)
        let originalLocalLLM = defaults.object(forKey: localLLMKey)
        let originalParakeet = defaults.object(forKey: parakeetKey)
        defer {
            restore(defaults, key: voxtralKey, value: originalVoxtral)
            restore(defaults, key: localLLMKey, value: originalLocalLLM)
            restore(defaults, key: parakeetKey, value: originalParakeet)
        }

        defaults.set(false, forKey: voxtralKey)
        defaults.set(true, forKey: localLLMKey)
        defaults.set(true, forKey: parakeetKey)

        let sorted = manager.sortedPluginBundleURLs(
            [disabledVoxtral, enabledParakeet, enabledLocalLLM],
            isBundledSource: false
        )

        XCTAssertEqual(
            sorted.map(\.lastPathComponent),
            ["LocalLLMPlugin.bundle", "ParakeetPlugin.bundle", "VoxtralPlugin.bundle"]
        )

        // Metadata is a per-sort snapshot, not a persistent cache of enablement.
        defaults.set(true, forKey: voxtralKey)
        defaults.set(false, forKey: localLLMKey)
        defaults.set(false, forKey: parakeetKey)
        XCTAssertEqual(
            manager.sortedPluginBundleURLs([enabledLocalLLM, disabledVoxtral, enabledParakeet], isBundledSource: false)
                .map(\.lastPathComponent),
            ["VoxtralPlugin.bundle", "LocalLLMPlugin.bundle", "ParakeetPlugin.bundle"]
        )
    }

    func testScanAndLoadPluginsRegistersDisabledBundleWithoutLoadingRuntime() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let pluginsDirectory = manager.pluginsDirectory
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)

        _ = try makePluginBundle(
            at: pluginsDirectory,
            bundleName: "DisabledLLMPlugin.bundle",
            pluginId: "com.typewhisper.disabled-llm",
            pluginName: "Disabled LLM",
            principalClass: "MissingPluginClass",
            category: "llm"
        )

        let enabledKey = "plugin.com.typewhisper.disabled-llm.enabled"
        let defaults = UserDefaults.standard
        let originalValue = defaults.object(forKey: enabledKey)
        defer { restore(defaults, key: enabledKey, value: originalValue) }
        defaults.set(false, forKey: enabledKey)

        manager.scanAndLoadPlugins()

        let plugin = try XCTUnwrap(manager.loadedPlugins.first { $0.manifest.id == "com.typewhisper.disabled-llm" })
        XCTAssertFalse(plugin.isEnabled)
        XCTAssertFalse(plugin.bundle.isLoaded)
        XCTAssertEqual(plugin.manifest.category, "llm")
    }

    private func makePluginBundle(
        at directory: URL,
        bundleName: String,
        pluginId: String,
        pluginName: String,
        sdkCompatibilityVersion: String? = PluginSDKCompatibility.currentVersion,
        principalClass: String = "NSObject",
        category: String? = nil
    ) throws -> URL {
        let bundleURL = directory.appendingPathComponent(bundleName, isDirectory: true)
        let resourcesURL = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

        let manifest = PluginManifest(
            id: pluginId,
            name: pluginName,
            version: "1.0.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion,
            principalClass: principalClass,
            category: category
        )
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: resourcesURL.appendingPathComponent("manifest.json"))
        return bundleURL
    }

    private func restore(_ defaults: UserDefaults, key: String, value: Any?) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

final class Qwen3PluginContextFormattingTests: XCTestCase {
    func testQwen3ContextFormatterIncludesBaseInstructionWithoutPrompt() throws {
        XCTAssertEqual(
            Qwen3ContextBiasFormatter.format(prompt: nil),
            Qwen3ContextBiasFormatter.baseInstruction
        )
    }

    func testQwen3ContextFormatterWrapsSingleTerm() throws {
        XCTAssertEqual(
            Qwen3ContextBiasFormatter.format(prompt: "Qwen3"),
            "\(Qwen3ContextBiasFormatter.baseInstruction)\nTechnical terms: Qwen3."
        )
    }

    func testQwen3ContextFormatterWrapsMultipleTermsAsCommaSeparatedSentence() throws {
        XCTAssertEqual(
            Qwen3ContextBiasFormatter.format(prompt: "Qwen3, MLX, LoRA"),
            "\(Qwen3ContextBiasFormatter.baseInstruction)\nTechnical terms: Qwen3, MLX, LoRA."
        )
    }

    func testQwen3ContextFormatterPreservesNormalizedAndDeduplicatedTerms() throws {
        let prompt = PluginDictionaryTerms.prompt(from: [" Kubernetes ", "MLX", "mlx", "TypeWhisper"])
        XCTAssertEqual(
            Qwen3ContextBiasFormatter.format(prompt: prompt),
            "\(Qwen3ContextBiasFormatter.baseInstruction)\nTechnical terms: Kubernetes, MLX, TypeWhisper."
        )
    }
}

final class GranitePluginPromptTests: XCTestCase {
    func testGranitePassesDictionaryTermsAsKeywordsAfterTheInstruction() {
        XCTAssertEqual(
            GranitePlugin.resolvePrompt(translate: true, language: "de", prompt: "TypeWhisper, MLX"),
            "Translate the speech to German. Keywords: TypeWhisper, MLX"
        )
        XCTAssertEqual(
            GranitePlugin.resolvePrompt(translate: false, language: "de", prompt: "TypeWhisper, MLX"),
            "can you transcribe the speech into a written format? Keywords: TypeWhisper, MLX"
        )
        XCTAssertNil(GranitePlugin.resolvePrompt(translate: true, language: "de", prompt: " "))
    }

    func testHostResolvesGraniteTranslationForModelOverride() {
        let plugin = GranitePlugin()
        plugin.selectModel("granite-speech-5.0-470m-turboctc")
        let engine: any TranscriptionEnginePlugin = plugin

        XCTAssertFalse(engine.supportsTranslation(forModel: nil))
        XCTAssertTrue(engine.supportsTranslation(forModel: "granite-speech-5.0-2b"))
        XCTAssertTrue(engine.supportsTranslation(forModel: "granite-1b-speech-8bit"))
        XCTAssertTrue(engine.supportedLanguages(forModel: "granite-speech-5.0-470m-turboctc").contains("it"))
        XCTAssertFalse(engine.supportedLanguages(forModel: "granite-speech-5.0-2b").contains("it"))
        XCTAssertEqual(engine.supportsDictionaryTerms(forModel: "granite-speech-5.0-2b"), true)
        XCTAssertEqual(engine.supportsDictionaryTerms(forModel: "granite-speech-5.0-470m-turboctc"), false)
        XCTAssertNil(engine.supportsDictionaryTerms(forModel: nil))
        XCTAssertEqual(engine.translationTargetLanguages(forModel: "granite-speech-5.0-470m-turboctc"), [])
        XCTAssertEqual(engine.translationTarget(for: "fr", forModel: "granite-speech-5.0-2b"), "fr")
        XCTAssertEqual(engine.translationTarget(for: "ko", forModel: "granite-1b-speech-8bit"), "en")
    }

    func testGranite5UsesPunctuationInstructionsAndTurboCTCTakesNoPrompt() {
        XCTAssertEqual(
            GranitePlugin.resolvePrompt(family: .granite5, translate: false, language: nil, prompt: nil),
            "transcribe the speech with proper punctuation and capitalization."
        )
        XCTAssertEqual(
            GranitePlugin.resolvePrompt(family: .granite5, translate: true, language: "en", prompt: "TypeWhisper"),
            "translate the speech to English with proper punctuation and capitalization. Keywords: TypeWhisper"
        )
        XCTAssertNil(GranitePlugin.resolvePrompt(family: .turboCTC, translate: false, language: "de", prompt: "TypeWhisper"))
    }
}

@MainActor
final class PluginArchitectureCompatibilityTests: XCTestCase {
    private final class MockTranscriptionPlugin: NSObject, TranscriptionEnginePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.compatible" }
        static var pluginName: String { "Mock Compatible" }

        func activate(host: HostServices) {}
        func deactivate() {}
        var providerId: String { "mock-compatible" }
        var providerDisplayName: String { "Mock Compatible" }
        var isConfigured: Bool { true }
        var supportsTranslation: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        func selectModel(_ modelId: String) {}
        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            PluginTranscriptionResult(text: "ok", detectedLanguage: language)
        }
    }

    private final class MockRoleGatedTranscriptionPlugin: NSObject, TranscriptionEnginePlugin, PluginAuthRoleStatusProviding, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.role-gated" }
        static var pluginName: String { "Mock Role Gated" }

        func activate(host: HostServices) {}
        func deactivate() {}
        var providerId: String { "mock-role-gated" }
        var providerDisplayName: String { "Mock Role Gated" }
        var isConfigured: Bool { true }
        var supportsTranslation: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        func selectModel(_ modelId: String) {}

        func authStatus(for role: PluginAuthRole) -> PluginAuthRoleStatus {
            role == .transcription
                ? PluginAuthRoleStatus(
                    isAvailable: false,
                    unavailableReason: "Transcription needs a separate credential.",
                    requiredCredentialLabel: "API key"
                )
                : .available
        }

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            PluginTranscriptionResult(text: "ok", detectedLanguage: language)
        }
    }

    private final class MockSwitchableTranscriptionPlugin: NSObject, TranscriptionEnginePlugin, PluginAuthRoleStatusProviding, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.switchable" }
        static var pluginName: String { "Mock Switchable" }

        var isAvailable = false

        func activate(host: HostServices) {}
        func deactivate() {}
        var providerId: String { "mock-switchable" }
        var providerDisplayName: String { "Mock Switchable" }
        var isConfigured: Bool { true }
        var supportsTranslation: Bool { false }
        var supportedLanguages: [String] { ["en"] }
        var transcriptionModels: [PluginModelInfo] { [] }
        var selectedModelId: String? { nil }
        func selectModel(_ modelId: String) {}

        func authStatus(for role: PluginAuthRole) -> PluginAuthRoleStatus {
            isAvailable
                ? .available
                : PluginAuthRoleStatus(isAvailable: false, unavailableReason: "Not ready yet.", requiredCredentialLabel: nil)
        }

        func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
            PluginTranscriptionResult(text: "ok", detectedLanguage: language)
        }
    }

    private final class MockLifecyclePolicyAwarePlugin: NSObject, TypeWhisperPlugin, HostModelLifecyclePolicyAwarePlugin, @unchecked Sendable {
        static var pluginId: String { "com.typewhisper.mock.lifecycle-aware" }
        static var pluginName: String { "Mock Lifecycle Aware" }

        func activate(host: HostServices) {}
        func deactivate() {}
    }

    override func tearDown() {
        RuntimeArchitecture.overrideCurrent = nil
        super.tearDown()
    }

    func testPluginManagerRejectsArm64OnlyManifestOnIntel() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let manifest = PluginManifest(
            id: "com.typewhisper.mock.arm64-only",
            name: "ARM64 Only",
            version: "1.0.0",
            supportedArchitectures: ["arm64"],
            principalClass: "MockPlugin"
        )

        RuntimeArchitecture.overrideCurrent = "x86_64"
        XCTAssertFalse(manager.isManifestCompatible(manifest))

        RuntimeArchitecture.overrideCurrent = "arm64"
        XCTAssertTrue(manager.isManifestCompatible(manifest))
    }

    func testExternalPluginsRequireExactSDKCompatibilityVersionWhileBundledPluginsAreExempt() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let matchingManifest = PluginManifest(
            id: "com.typewhisper.mock.sdk-match",
            name: "SDK Match",
            version: "1.0.0",
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
            principalClass: "MockPlugin"
        )
        let missingManifest = PluginManifest(
            id: "com.typewhisper.mock.sdk-missing",
            name: "SDK Missing",
            version: "1.0.0",
            principalClass: "MockPlugin"
        )
        let mismatchedManifest = PluginManifest(
            id: "com.typewhisper.mock.sdk-mismatch",
            name: "SDK Mismatch",
            version: "1.0.0",
            sdkCompatibilityVersion: "v999",
            principalClass: "MockPlugin"
        )

        XCTAssertTrue(manager.isManifestSDKCompatible(matchingManifest, isBundled: false))
        XCTAssertFalse(manager.isManifestSDKCompatible(missingManifest, isBundled: false))
        XCTAssertFalse(manager.isManifestSDKCompatible(mismatchedManifest, isBundled: false))
        XCTAssertTrue(manager.isManifestSDKCompatible(missingManifest, isBundled: true))
    }

    func testPassiveRestoreCompatibilityMaskOnlyAppliesToLegacyExternalPlugins() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        let externalURL = appSupportDirectory
            .appendingPathComponent("Plugins", isDirectory: true)
            .appendingPathComponent("External.bundle", isDirectory: true)
        let bundledURL = (Bundle.main.builtInPlugInsURL ?? URL(fileURLWithPath: "/Applications/TypeWhisper.app/Contents/PlugIns"))
            .appendingPathComponent("Bundled.bundle", isDirectory: true)

        let legacyExternalPlugin = LoadedPlugin(
            manifest: PluginManifest(
                id: "com.typewhisper.mock.legacy-external",
                name: "Legacy External",
                version: "1.0.0",
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                principalClass: "MockTranscriptionPlugin"
            ),
            instance: MockTranscriptionPlugin(),
            bundle: Bundle.main,
            sourceURL: externalURL,
            isEnabled: true
        )
        let lifecycleAwareExternalPlugin = LoadedPlugin(
            manifest: PluginManifest(
                id: "com.typewhisper.mock.lifecycle-aware",
                name: "Lifecycle Aware",
                version: "1.0.0",
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                principalClass: "MockLifecyclePolicyAwarePlugin"
            ),
            instance: MockLifecyclePolicyAwarePlugin(),
            bundle: Bundle.main,
            sourceURL: externalURL,
            isEnabled: true
        )
        let bundledPlugin = LoadedPlugin(
            manifest: PluginManifest(
                id: "com.typewhisper.mock.bundled",
                name: "Bundled",
                version: "1.0.0",
                principalClass: "MockTranscriptionPlugin"
            ),
            instance: MockTranscriptionPlugin(),
            bundle: Bundle.main,
            sourceURL: bundledURL,
            isEnabled: true
        )

        XCTAssertTrue(manager.shouldSuppressPassiveLoadedModelRestore(for: legacyExternalPlugin))
        XCTAssertFalse(manager.shouldSuppressPassiveLoadedModelRestore(for: lifecycleAwareExternalPlugin))
        XCTAssertFalse(manager.shouldSuppressPassiveLoadedModelRestore(for: bundledPlugin))
    }

    func testExternalBundleNoticeShowsBundledFallbackWhenLegacyBundleIsSkipped() throws {
        let builtInURL = (Bundle.main.builtInPlugInsURL ?? URL(fileURLWithPath: "/Applications/TypeWhisper.app/Contents/PlugIns"))
            .appendingPathComponent("Mock.bundle")
        let bundledPlugin = LoadedPlugin(
            manifest: PluginManifest(
                id: "com.typewhisper.mock.sdk-missing",
                name: "Bundled Replacement",
                version: "1.3.0",
                principalClass: "MockTranscriptionPlugin"
            ),
            instance: MockTranscriptionPlugin(),
            bundle: Bundle.main,
            sourceURL: builtInURL,
            isEnabled: true
        )

        let notice = PluginManager.externalBundleNotice(
            loadedPlugin: bundledPlugin,
            registryPlugin: nil,
            incompatibleExternalBundle: IncompatibleExternalBundle(
                pluginId: "com.typewhisper.mock.sdk-missing",
                pluginName: "Legacy External",
                version: "1.2.2",
                bundleURL: URL(fileURLWithPath: "/tmp/TypeWhisper/Plugins/Legacy.bundle"),
                reason: .sdkCompatibility(
                    expected: PluginSDKCompatibility.currentVersion,
                    actual: nil
                )
            )
        )

        XCTAssertEqual(notice, .bundledFallbackActive(version: "1.2.2"))
    }

    func testExternalBundleNoticeEscalatesToBoundaryUpgradeWhenMarketplaceReplacementExists() {
        let notice = PluginManager.externalBundleNotice(
            loadedPlugin: nil,
            registryPlugin: RegistryPlugin(
                id: "com.typewhisper.mock.sdk-missing",
                source: .official,
                name: "Marketplace Replacement",
                version: "1.3.1",
                minHostVersion: "1.6.0",
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                minOSVersion: nil,
                supportedArchitectures: nil,
                author: "TypeWhisper",
                description: "Replacement",
                category: "utility",
                categories: ["utility"],
                size: 1,
                downloadURL: "https://example.com/replacement.zip",
                iconSystemName: nil,
                requiresAPIKey: nil,
                hosting: nil,
                descriptions: nil,
                downloadCount: nil
            ),
            incompatibleExternalBundle: IncompatibleExternalBundle(
                pluginId: "com.typewhisper.mock.sdk-missing",
                pluginName: "Legacy External",
                version: "1.2.2",
                bundleURL: URL(fileURLWithPath: "/tmp/TypeWhisper/Plugins/Legacy.bundle"),
                reason: .sdkCompatibility(
                    expected: PluginSDKCompatibility.currentVersion,
                    actual: nil
                )
            )
        )

        XCTAssertEqual(
            notice,
            .boundaryUpgradeRequired(installedVersion: "1.2.2", availableVersion: "1.3.1")
        )
    }

    func testRegistryPluginRejectsArm64OnlyEntryOnIntel() {
        let plugin = RegistryPlugin(
            id: "com.typewhisper.mock.arm64-only",
            source: .official,
            name: "ARM64 Only",
            version: "1.0.0",
            minHostVersion: "1.6.0",
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
            minOSVersion: "14.0",
            supportedArchitectures: ["arm64"],
            author: "TypeWhisper",
            description: "Test plugin",
            category: "transcription",
            categories: ["transcription"],
            size: 1,
            downloadURL: "https://example.com/plugin.zip",
            iconSystemName: nil,
            requiresAPIKey: nil,
            hosting: nil,
            descriptions: nil,
            downloadCount: nil
        )

        RuntimeArchitecture.overrideCurrent = "x86_64"
        XCTAssertFalse(plugin.isCompatibleWithCurrentEnvironment)

        RuntimeArchitecture.overrideCurrent = "arm64"
        XCTAssertTrue(plugin.isCompatibleWithCurrentEnvironment)
    }

    func testModelManagerFallsBackWhenStoredProviderIsUnavailable() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let selectedEngineKey = UserDefaultsKeys.selectedEngine
        let originalSelection = UserDefaults.standard.object(forKey: selectedEngineKey)
        UserDefaults.standard.set("whisper", forKey: selectedEngineKey)
        defer {
            if let originalSelection {
                UserDefaults.standard.set(originalSelection, forKey: selectedEngineKey)
            } else {
                UserDefaults.standard.removeObject(forKey: selectedEngineKey)
            }
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.compatible",
                    name: "Mock Compatible",
                    version: "1.0.0",
                    principalClass: "MockTranscriptionPlugin"
                ),
                instance: MockTranscriptionPlugin(),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-compatible")
    }

    func testModelManagerFallsBackWhenStoredProviderCannotUseTranscriptionRole() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let selectedEngineKey = UserDefaultsKeys.selectedEngine
        let originalSelection = UserDefaults.standard.object(forKey: selectedEngineKey)
        UserDefaults.standard.set("mock-role-gated", forKey: selectedEngineKey)
        defer {
            if let originalSelection {
                UserDefaults.standard.set(originalSelection, forKey: selectedEngineKey)
            } else {
                UserDefaults.standard.removeObject(forKey: selectedEngineKey)
            }
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.role-gated",
                    name: "Mock Role Gated",
                    version: "1.0.0",
                    principalClass: "MockRoleGatedTranscriptionPlugin"
                ),
                instance: MockRoleGatedTranscriptionPlugin(),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            ),
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.compatible",
                    name: "Mock Compatible",
                    version: "1.0.0",
                    principalClass: "MockTranscriptionPlugin"
                ),
                instance: MockTranscriptionPlugin(),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-compatible")
    }

    func testTemporaryFallbackKeepsTheSavedEngineAndReturnsToIt() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        let switchable = MockSwitchableTranscriptionPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(switchable, id: "com.typewhisper.mock.switchable", directory: appSupportDirectory),
            Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible", directory: appSupportDirectory),
        ]

        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-compatible")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-switchable")

        switchable.isAvailable = true
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-switchable")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-switchable")
    }

    func testFallbackIsSavedWhenNoEngineWasChosenYet() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine(nil)
        defer { restoreSelection() }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible", directory: appSupportDirectory),
        ]

        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-compatible")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-compatible")
    }

    func testLocalEngineIsNotReplacedByACloudEngine() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        for other in [PluginLocality.cloud, .configurable, nil] {
            let switchable = MockSwitchableTranscriptionPlugin()
            PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
            PluginManager.shared.loadedPlugins = [
                Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible",
                                  directory: appSupportDirectory, locality: other),
                Self.loadedPlugin(switchable, id: "com.typewhisper.mock.switchable",
                                  directory: appSupportDirectory, locality: .local),
            ]
            let modelManager = ModelManagerService()
            modelManager.restoreProviderSelection()

            // Dictation keeps the engine and tells why it cannot be used.
            XCTAssertEqual(modelManager.selectedProviderId, "mock-switchable")
            XCTAssertFalse(modelManager.canTranscribe)
            guard case .engineUnavailable(let engineName, let reason)? =
                    modelManager.transcriptionReadinessError(providerId: modelManager.selectedProviderId) else {
                return XCTFail("Expected the engine to be reported as unavailable")
            }
            XCTAssertEqual(engineName, "Mock Switchable")
            XCTAssertEqual(reason, "Not ready yet.")

            switchable.isAvailable = true
            modelManager.restoreProviderSelection()
            XCTAssertEqual(modelManager.selectedProviderId, "mock-switchable")
            XCTAssertTrue(modelManager.canTranscribe)
        }
    }

    func testAnotherLocalEngineStandsInForALocalEngine() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(MockSwitchableTranscriptionPlugin(), id: "com.typewhisper.mock.switchable",
                              directory: appSupportDirectory, locality: .local),
            Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible",
                              directory: appSupportDirectory, locality: .local),
        ]
        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-compatible")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-switchable")
    }

    func testLocalEngineIsNotReplacedByACloudEngineWhileItsPluginIsGone() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        let switchable = MockSwitchableTranscriptionPlugin()
        switchable.isAvailable = true
        let cloud = Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible",
                                      directory: appSupportDirectory, locality: .cloud)
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(switchable, id: "com.typewhisper.mock.switchable",
                              directory: appSupportDirectory, locality: .local),
            cloud,
        ]
        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, "mock-switchable")

        // An update unloads the old bundle before the new one is registered.
        PluginManager.shared.unloadPlugin("com.typewhisper.mock.switchable", keepsSavedEngine: true)
        modelManager.restoreProviderSelection()
        XCTAssertNil(modelManager.selectedProviderId)

        // So does a launch on which the plugin does not load.
        let relaunched = ModelManagerService()
        relaunched.restoreProviderSelection()
        XCTAssertNil(relaunched.selectedProviderId)
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-switchable")
    }

    func testSavedEngineSurvivesAMomentWithoutAnyEngine() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = []

        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        XCTAssertNil(modelManager.selectedProviderId)
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-switchable")

        let switchable = MockSwitchableTranscriptionPlugin()
        switchable.isAvailable = true
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(switchable, id: "com.typewhisper.mock.switchable", directory: appSupportDirectory),
        ]
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-switchable")
    }

    func testDefaultEngineIsTheTemporaryFallbackAndTheSavedEngineIsNamedApart() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        let switchable = MockSwitchableTranscriptionPlugin()
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(switchable, id: "com.typewhisper.mock.switchable", directory: appSupportDirectory),
            Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible", directory: appSupportDirectory),
        ]

        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        // Features without an engine of their own use the fallback, as dictation does.
        XCTAssertEqual(modelManager.defaultEngine?.providerId, "mock-compatible")
        XCTAssertEqual(
            modelManager.unavailableSavedEngine,
            ModelManagerService.UnavailableSavedEngine(providerId: "mock-switchable", displayName: "Mock Switchable")
        )

        var changes = 0
        let observation = modelManager.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        switchable.isAvailable = true
        modelManager.restoreProviderSelection()

        XCTAssertGreaterThan(changes, 0, "Views naming the default engine are told that it changed")
        XCTAssertEqual(modelManager.defaultEngine?.providerId, "mock-switchable")
        XCTAssertNil(modelManager.unavailableSavedEngine)
    }

    func testSavedEngineWhosePluginIsGoneIsReportedWithoutAName() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = []

        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()

        XCTAssertNil(modelManager.defaultEngine)
        XCTAssertEqual(
            modelManager.unavailableSavedEngine,
            ModelManagerService.UnavailableSavedEngine(providerId: "mock-switchable", displayName: nil)
        )
    }

    func testFirstFallbackIsTheSavedEngineSoNothingIsNamedApart() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine(nil)
        defer { restoreSelection() }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible", directory: appSupportDirectory),
        ]

        let modelManager = ModelManagerService()
        XCTAssertNil(modelManager.unavailableSavedEngine, "Nothing is saved yet")
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.defaultEngine?.providerId, "mock-compatible")
        XCTAssertNil(modelManager.unavailableSavedEngine)
    }

    func testDefaultEngineChoiceNamesTheEngineItUses() {
        let named = DefaultEngineChoice.title(engineName: "Mock Compatible")
        let unnamed = DefaultEngineChoice.title(engineName: nil)

        XCTAssertTrue(named.contains("Mock Compatible"))
        XCTAssertNotEqual(named, unnamed)
        XCTAssertEqual(DefaultEngineChoice.title(engineName: ""), unnamed)
    }

    func testUnavailableSavedEngineNoticeNamesTheSavedAndTheFallbackEngine() {
        let notice = DefaultEngineChoice.unavailableSavedEngineNotice(
            savedEngineName: "Mock Switchable",
            fallbackEngineName: "Mock Compatible"
        )
        let withoutFallback = DefaultEngineChoice.unavailableSavedEngineNotice(
            savedEngineName: "Mock Switchable",
            fallbackEngineName: nil
        )
        let unnamed = DefaultEngineChoice.unavailableSavedEngineNotice(
            savedEngineName: nil,
            fallbackEngineName: "Mock Compatible"
        )
        let unnamedWithoutFallback = DefaultEngineChoice.unavailableSavedEngineNotice(
            savedEngineName: "",
            fallbackEngineName: nil
        )

        XCTAssertTrue(notice.contains("Mock Switchable"))
        XCTAssertTrue(notice.contains("Mock Compatible"))
        XCTAssertTrue(withoutFallback.contains("Mock Switchable"))
        XCTAssertFalse(withoutFallback.contains("Mock Compatible"))
        XCTAssertFalse(unnamed.contains("Mock Switchable"))
        XCTAssertTrue(unnamed.contains("Mock Compatible"))
        XCTAssertFalse(unnamedWithoutFallback.isEmpty)
        XCTAssertEqual(Set([notice, withoutFallback, unnamed, unnamedWithoutFallback]).count, 4)
    }

    func testUpdatingTheSelectedPluginKeepsTheSavedEngine() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }
        let restoreSelection = Self.overrideSavedEngine("mock-switchable")
        defer { restoreSelection() }

        let switchable = MockSwitchableTranscriptionPlugin()
        switchable.isAvailable = true
        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            Self.loadedPlugin(switchable, id: "com.typewhisper.mock.switchable", directory: appSupportDirectory),
            Self.loadedPlugin(MockTranscriptionPlugin(), id: "com.typewhisper.mock.compatible", directory: appSupportDirectory),
        ]
        let modelManager = ModelManagerService()
        modelManager.restoreProviderSelection()
        XCTAssertEqual(modelManager.selectedProviderId, "mock-switchable")

        // An update unloads the old bundle before the new one is registered.
        PluginManager.shared.unloadPlugin("com.typewhisper.mock.switchable", keepsSavedEngine: true)
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-compatible")
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "mock-switchable")

        let updated = MockSwitchableTranscriptionPlugin()
        updated.isAvailable = true
        PluginManager.shared.loadedPlugins.append(
            Self.loadedPlugin(updated, id: "com.typewhisper.mock.switchable", directory: appSupportDirectory)
        )
        modelManager.restoreProviderSelection()

        XCTAssertEqual(modelManager.selectedProviderId, "mock-switchable")
    }

    /// Sets the saved dictation engine and returns a closure that puts the previous value back.
    private static func overrideSavedEngine(_ providerId: String?) -> () -> Void {
        let key = UserDefaultsKeys.selectedEngine
        let original = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedLocalEngine)
        if let providerId {
            UserDefaults.standard.set(providerId, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        return {
            UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.selectedLocalEngine)
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    private static func loadedPlugin(
        _ instance: some TypeWhisperPlugin, id: String, directory: URL, locality: PluginLocality? = nil
    ) -> LoadedPlugin {
        LoadedPlugin(
            manifest: PluginManifest(
                id: id,
                name: id,
                version: "1.0.0",
                principalClass: String(describing: type(of: instance)),
                locality: locality?.rawValue
            ),
            instance: instance,
            bundle: Bundle.main,
            sourceURL: directory,
            isEnabled: true
        )
    }

    func testWatchFolderKeepsMissingSavedEngineAndUsesDefaultEngine() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        defer { TestSupport.remove(appSupportDirectory) }

        let selectedEngineKey = UserDefaultsKeys.watchFolderEngine
        let selectedModelKey = UserDefaultsKeys.watchFolderModel
        let originalEngine = UserDefaults.standard.object(forKey: selectedEngineKey)
        let originalModel = UserDefaults.standard.object(forKey: selectedModelKey)
        UserDefaults.standard.set("whisper", forKey: selectedEngineKey)
        UserDefaults.standard.set("openai_whisper-large-v3_turbo", forKey: selectedModelKey)
        defer {
            if let originalEngine {
                UserDefaults.standard.set(originalEngine, forKey: selectedEngineKey)
            } else {
                UserDefaults.standard.removeObject(forKey: selectedEngineKey)
            }
            if let originalModel {
                UserDefaults.standard.set(originalModel, forKey: selectedModelKey)
            } else {
                UserDefaults.standard.removeObject(forKey: selectedModelKey)
            }
        }

        PluginManager.shared = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: "com.typewhisper.mock.compatible",
                    name: "Mock Compatible",
                    version: "1.0.0",
                    principalClass: "MockTranscriptionPlugin"
                ),
                instance: MockTranscriptionPlugin(),
                bundle: Bundle.main,
                sourceURL: appSupportDirectory,
                isEnabled: true
            )
        ]

        let watchFolderService = WatchFolderService(
            audioFileService: AudioFileService(),
            modelManagerService: ModelManagerService()
        )
        let viewModel = WatchFolderViewModel(
            watchFolderService: watchFolderService,
            modelManager: ModelManagerService()
        )
        viewModel.reconcileSelectionWithAvailablePlugins()

        XCTAssertEqual(viewModel.selectedEngine, "whisper")
        XCTAssertEqual(viewModel.selectedModel, "openai_whisper-large-v3_turbo")
        XCTAssertNil(viewModel.engineChoice)
        XCTAssertNil(viewModel.modelChoice)
        XCTAssertNil(viewModel.transcriptionOverrides.engineId)
        XCTAssertNil(viewModel.transcriptionOverrides.modelId)
    }
}

@MainActor
final class PluginRegistryDestinationTests: XCTestCase {
    func testFreshInstallTargetsPluginsDirectory() {
        let pluginsDirectory = URL(fileURLWithPath: "/tmp/TypeWhisper-Dev/Plugins", isDirectory: true)

        let destination = PluginRegistryService.resolveInstallDestinationURL(
            currentURL: nil,
            builtInPluginsURL: nil,
            pluginsDirectory: pluginsDirectory,
            incomingBundleName: "ParakeetPlugin.bundle"
        )

        XCTAssertEqual(destination, pluginsDirectory.appendingPathComponent("ParakeetPlugin.bundle"))
    }

    func testExistingBundleInsidePluginsDirectoryKeepsItsPath() {
        let pluginsDirectory = URL(fileURLWithPath: "/tmp/TypeWhisper-Dev/Plugins", isDirectory: true)
        let existingURL = pluginsDirectory.appendingPathComponent("CustomParakeet.bundle")

        let destination = PluginRegistryService.resolveInstallDestinationURL(
            currentURL: existingURL,
            builtInPluginsURL: nil,
            pluginsDirectory: pluginsDirectory,
            incomingBundleName: "ParakeetPlugin.bundle"
        )

        XCTAssertEqual(destination, existingURL)
    }

    func testTemporaryLoadedBundleIsRehomedIntoPluginsDirectory() {
        let pluginsDirectory = URL(fileURLWithPath: "/tmp/TypeWhisper-Dev/Plugins", isDirectory: true)
        let temporaryURL = URL(fileURLWithPath: "/tmp/typewhisper-install/extracted/ParakeetPlugin.bundle", isDirectory: true)

        let destination = PluginRegistryService.resolveInstallDestinationURL(
            currentURL: temporaryURL,
            builtInPluginsURL: nil,
            pluginsDirectory: pluginsDirectory,
            incomingBundleName: "ParakeetPlugin.bundle"
        )

        XCTAssertEqual(destination, pluginsDirectory.appendingPathComponent("ParakeetPlugin.bundle"))
    }

    func testBuiltInBundleIsRehomedIntoPluginsDirectory() {
        let pluginsDirectory = URL(fileURLWithPath: "/tmp/TypeWhisper-Dev/Plugins", isDirectory: true)
        let builtInPluginsURL = URL(fileURLWithPath: "/Applications/TypeWhisper.app/Contents/PlugIns", isDirectory: true)
        let builtInURL = builtInPluginsURL.appendingPathComponent("ParakeetPlugin.bundle")

        let destination = PluginRegistryService.resolveInstallDestinationURL(
            currentURL: builtInURL,
            builtInPluginsURL: builtInPluginsURL,
            pluginsDirectory: pluginsDirectory,
            incomingBundleName: "ParakeetPlugin.bundle"
        )

        XCTAssertEqual(destination, pluginsDirectory.appendingPathComponent("ParakeetPlugin.bundle"))
    }

    func testReplacementEligibilitySupportsBundledAndInstalledPluginsWithActionableNotice() {
        let registryPlugin = makeRegistryPlugin(id: "com.typewhisper.qwen3")
        let boundaryNotice = ExternalBundleNotice.boundaryUpgradeRequired(
            installedVersion: "1.1.0",
            availableVersion: "1.1.1"
        )

        XCTAssertTrue(
            PluginRegistryService.canReplaceIncompatibleExternalBundle(
                registryPlugin: registryPlugin,
                installInfo: .installed(version: "1.1.1"),
                installState: nil,
                externalNotice: boundaryNotice
            )
        )
        XCTAssertTrue(
            PluginRegistryService.canReplaceIncompatibleExternalBundle(
                registryPlugin: registryPlugin,
                installInfo: .bundled,
                installState: nil,
                externalNotice: boundaryNotice
            )
        )
        XCTAssertFalse(
            PluginRegistryService.canReplaceIncompatibleExternalBundle(
                registryPlugin: registryPlugin,
                installInfo: .installed(version: "1.1.1"),
                installState: nil,
                externalNotice: nil
            )
        )
        XCTAssertFalse(
            PluginRegistryService.canReplaceIncompatibleExternalBundle(
                registryPlugin: registryPlugin,
                installInfo: .installed(version: "1.1.1"),
                installState: nil,
                externalNotice: .legacyBundlePresent(version: "1.1.0")
            )
        )
        XCTAssertFalse(
            PluginRegistryService.canReplaceIncompatibleExternalBundle(
                registryPlugin: nil,
                installInfo: .installed(version: "1.1.1"),
                installState: nil,
                externalNotice: boundaryNotice
            )
        )
        XCTAssertFalse(
            PluginRegistryService.canReplaceIncompatibleExternalBundle(
                registryPlugin: registryPlugin,
                installInfo: .updateAvailable(installed: "1.1.0", available: "1.1.1"),
                installState: nil,
                externalNotice: boundaryNotice
            )
        )
        XCTAssertFalse(
            PluginRegistryService.canReplaceIncompatibleExternalBundle(
                registryPlugin: registryPlugin,
                installInfo: .installed(version: "1.1.1"),
                installState: .extracting,
                externalNotice: boundaryNotice
            )
        )
    }

    func testRepairInstallKeepsManagedBundlePathAndPluginDataDirectory() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRepairDestination")
        defer { TestSupport.remove(appSupportDirectory) }

        let pluginsDirectory = appSupportDirectory.appendingPathComponent("Plugins", isDirectory: true)
        let pluginDataDirectory = appSupportDirectory
            .appendingPathComponent("PluginData", isDirectory: true)
            .appendingPathComponent("com.typewhisper.qwen3", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pluginDataDirectory, withIntermediateDirectories: true)
        let sentinelURL = pluginDataDirectory.appendingPathComponent("model-cache-sentinel")
        try Data("keep model cache".utf8).write(to: sentinelURL)

        let existingURL = pluginsDirectory.appendingPathComponent("Qwen3Plugin.bundle", isDirectory: true)
        let destination = PluginRegistryService.resolveInstallDestinationURL(
            currentURL: existingURL,
            builtInPluginsURL: nil,
            pluginsDirectory: pluginsDirectory,
            incomingBundleName: "Qwen3Plugin.bundle"
        )

        XCTAssertEqual(destination, existingURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path))
    }

    private func makeRegistryPlugin(id: String) -> RegistryPlugin {
        RegistryPlugin(
            id: id,
            source: .official,
            name: "Qwen3 ASR",
            version: "1.1.1",
            minHostVersion: "1.6.0",
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
            minOSVersion: "14.0",
            supportedArchitectures: ["arm64"],
            author: "TypeWhisper",
            description: "Local model plugin",
            category: "transcription",
            categories: ["transcription"],
            size: 1,
            downloadURL: "https://example.com/Qwen3Plugin.zip",
            iconSystemName: "cpu",
            requiresAPIKey: false,
            hosting: .local,
            descriptions: nil,
            downloadCount: nil
        )
    }
}

final class PluginDiagnosticsSupportTests: XCTestCase {
    func testPluginSourceClassifiesBundledManagedAndExternalPaths() async throws {
        let root = try TestSupport.makeTemporaryDirectory(prefix: "PluginDiagnostics")
        defer { TestSupport.remove(root) }

        let builtInPluginsURL = root.appendingPathComponent("TypeWhisper.app/Contents/PlugIns", isDirectory: true)
        let pluginsDirectory = root.appendingPathComponent("Application Support/TypeWhisper/Plugins", isDirectory: true)
        let externalDirectory = root.appendingPathComponent("External", isDirectory: true)

        let bundledURL = try makeMockBundle(in: builtInPluginsURL, name: "BundledPlugin")
        let managedURL = try makeMockBundle(in: pluginsDirectory, name: "ManagedPlugin")
        let externalURL = try makeMockBundle(in: externalDirectory, name: "ExternalPlugin")

        let bundled = await PluginDiagnosticsSupport.sourceInfo(
            bundle: try XCTUnwrap(Bundle(url: bundledURL)),
            sourceURL: bundledURL,
            builtInPluginsURL: builtInPluginsURL,
            pluginsDirectory: pluginsDirectory,
            homeDirectory: root
        )
        let managed = await PluginDiagnosticsSupport.sourceInfo(
            bundle: try XCTUnwrap(Bundle(url: managedURL)),
            sourceURL: managedURL,
            builtInPluginsURL: builtInPluginsURL,
            pluginsDirectory: pluginsDirectory,
            homeDirectory: root
        )
        let external = await PluginDiagnosticsSupport.sourceInfo(
            bundle: try XCTUnwrap(Bundle(url: externalURL)),
            sourceURL: externalURL,
            builtInPluginsURL: builtInPluginsURL,
            pluginsDirectory: pluginsDirectory,
            homeDirectory: root
        )

        XCTAssertEqual(bundled.sourceKind, .bundled)
        XCTAssertEqual(managed.sourceKind, .managedExternal)
        XCTAssertEqual(external.sourceKind, .externalOther)
        XCTAssertTrue(managed.pathHint.hasPrefix("~/"))
        XCTAssertFalse(managed.pathHint.contains(root.path))
    }

    func testPluginSourcePathHintCanonicalizesSymlinkedBundles() async throws {
        let root = try TestSupport.makeTemporaryDirectory(prefix: "PluginDiagnosticsSymlink")
        defer { TestSupport.remove(root) }

        let realHome = root.appendingPathComponent("real-home", isDirectory: true)
        let symlinkHome = root.appendingPathComponent("symlink-home", isDirectory: true)
        try FileManager.default.createDirectory(at: realHome, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkHome, withDestinationURL: realHome)

        let pluginsDirectory = realHome.appendingPathComponent("Application Support/TypeWhisper/Plugins", isDirectory: true)
        let bundleURL = try makeMockBundle(in: pluginsDirectory, name: "SymlinkPlugin")
        let symlinkedBundleURL = symlinkHome
            .appendingPathComponent("Application Support/TypeWhisper/Plugins", isDirectory: true)
            .appendingPathComponent(bundleURL.lastPathComponent, isDirectory: true)

        let source = await PluginDiagnosticsSupport.sourceInfo(
            bundle: try XCTUnwrap(Bundle(url: symlinkedBundleURL)),
            sourceURL: symlinkedBundleURL,
            builtInPluginsURL: nil,
            pluginsDirectory: pluginsDirectory,
            homeDirectory: realHome
        )

        XCTAssertEqual(source.sourceKind, .managedExternal)
        XCTAssertTrue(source.pathHint.hasPrefix("~/"))
        XCTAssertFalse(source.pathHint.contains(symlinkHome.path))
    }

    func testPluginSourceReportsExecutableSizeAndHash() async throws {
        let root = try TestSupport.makeTemporaryDirectory(prefix: "PluginDiagnosticsHash")
        defer { TestSupport.remove(root) }

        let pluginsDirectory = root.appendingPathComponent("Plugins", isDirectory: true)
        let bundleURL = try makeMockBundle(
            in: pluginsDirectory,
            name: "HashPlugin",
            executableData: Data("hash me".utf8)
        )

        let source = await PluginDiagnosticsSupport.sourceInfo(
            bundle: try XCTUnwrap(Bundle(url: bundleURL)),
            sourceURL: bundleURL,
            builtInPluginsURL: nil,
            pluginsDirectory: pluginsDirectory,
            homeDirectory: root
        )

        XCTAssertEqual(source.executableSizeBytes, 7)
        XCTAssertEqual(source.executableSHA256?.count, 64)
        XCTAssertEqual(source.bundleIdentifier, "com.typewhisper.tests.HashPlugin")
        XCTAssertEqual(source.bundleShortVersion, "1.0.0")
        XCTAssertEqual(source.bundleVersion, "1")
    }

    private func makeMockBundle(
        in parentDirectory: URL,
        name: String,
        executableData: Data = Data("mock executable".utf8)
    ) throws -> URL {
        let bundleURL = parentDirectory.appendingPathComponent("\(name).bundle", isDirectory: true)
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let infoPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>CFBundleExecutable</key>
            <string>\(name)</string>
            <key>CFBundleIdentifier</key>
            <string>com.typewhisper.tests.\(name)</string>
            <key>CFBundleName</key>
            <string>\(name)</string>
            <key>CFBundlePackageType</key>
            <string>BNDL</string>
            <key>CFBundleShortVersionString</key>
            <string>1.0.0</string>
            <key>CFBundleVersion</key>
            <string>1</string>
        </dict>
        </plist>
        """
        try Data(infoPlist.utf8).write(to: contentsURL.appendingPathComponent("Info.plist"))
        try executableData.write(to: macOSURL.appendingPathComponent(name))
        return bundleURL
    }
}

final class OpenAIPluginTokenParameterTests: XCTestCase {
    func testLegacyOpenAIModelsKeepMaxTokens() {
        XCTAssertEqual(OpenAIPlugin.outputTokenParameter(for: "gpt-4o"), "max_tokens")
    }

    func testGPT5ModelsUseMaxCompletionTokens() {
        XCTAssertEqual(OpenAIPlugin.outputTokenParameter(for: "gpt-5.4"), "max_completion_tokens")
    }

    func testO4ModelsUseMaxCompletionTokens() {
        XCTAssertEqual(OpenAIPlugin.outputTokenParameter(for: "o4-mini"), "max_completion_tokens")
    }

    func testGPT5ChatCompletionsOmitTemperatureWhenReasoningIsEnabled() {
        XCTAssertNil(OpenAIPlugin.chatCompletionTemperature(for: "gpt-5.4", reasoningEffort: "medium"))
    }

    func testLegacyChatCompletionsKeepTemperature() {
        XCTAssertEqual(OpenAIPlugin.chatCompletionTemperature(for: "gpt-4o", reasoningEffort: nil), 0.3)
    }
}

private actor DeepgramOutboundTestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pendingWaiters = waiters
        waiters.removeAll()
        for waiter in pendingWaiters {
            waiter.resume()
        }
    }
}

private actor DeepgramOutboundTestEvents {
    private var events: [String] = []

    func append(_ event: String) {
        events.append(event)
    }

    func snapshot() -> [String] {
        events
    }
}

// MARK: - Launch scan: registry change publication

/// Records what the launch-scan fakes observed. The fakes are created through
/// `TypeWhisperPlugin.init()`, so they report through static state.
@MainActor
private enum LaunchScanJournal {
    static var activations: [String] = []
    static var registryAtActivation: [String: [String]] = [:]
    static var passiveRestoreRequests: [String] = []
    static var registrySnapshot: @MainActor () -> [String] = { [] }

    static func reset() {
        activations = []
        registryAtActivation = [:]
        passiveRestoreRequests = []
        registrySnapshot = { [] }
    }

    static func recordActivation(_ id: String) {
        activations.append(id)
        registryAtActivation[id] = registrySnapshot()
    }
}

/// A local-model engine reduced to the launch behaviour under test: it requests a
/// passive restore from activation exactly like the shipped local-model plugins.
private class LaunchScanEngine: TranscriptionEnginePlugin, PassiveModelRestoreProviding, @unchecked Sendable {
    class var pluginId: String { "test.launch-scan.engine" }
    class var pluginName: String { "Launch Scan Engine" }
    class var engineId: String { "launch-scan-engine" }

    private var host: (any HostServices)?

    required init() {}

    func activate(host: any HostServices) {
        self.host = host
        let id = providerId
        MainActor.assumeIsolated { LaunchScanJournal.recordActivation(id) }
        if host.shouldRestoreLoadedModelsPassively {
            requestPassiveModelRestore()
        }
    }

    func deactivate() { host = nil }

    func requestPassiveModelRestore() {
        guard host?.shouldRestoreLoadedModelsPassively == true else { return }
        let id = providerId
        MainActor.assumeIsolated { LaunchScanJournal.passiveRestoreRequests.append(id) }
    }

    var providerId: String { type(of: self).engineId }
    var providerDisplayName: String { providerId }
    var isConfigured: Bool { false }
    var transcriptionModels: [PluginModelInfo] { [] }
    var selectedModelId: String? { nil }
    func selectModel(_ modelId: String) {}
    var supportsTranslation: Bool { false }

    func transcribe(audio: AudioData, language: String?, translate: Bool, prompt: String?) async throws -> PluginTranscriptionResult {
        PluginTranscriptionResult(text: "")
    }
}

private final class LaunchScanAlphaEngine: LaunchScanEngine, @unchecked Sendable {
    override class var pluginId: String { "test.launch-scan.alpha" }
    override class var engineId: String { "launch-scan-alpha" }
}

private final class LaunchScanBetaEngine: LaunchScanEngine, @unchecked Sendable {
    override class var pluginId: String { "test.launch-scan.beta" }
    override class var engineId: String { "launch-scan-beta" }
}

private final class LaunchScanUtilityPlugin: TypeWhisperPlugin, @unchecked Sendable {
    static let pluginId = "test.launch-scan.utility"
    static let pluginName = "Launch Scan Utility"

    init() {}

    func activate(host: any HostServices) {
        MainActor.assumeIsolated { LaunchScanJournal.recordActivation("utility") }
    }

    func deactivate() {}
}

@MainActor
final class PluginManagerLaunchScanTests: XCTestCase {
    private enum FakeLoadError: Error {
        case unknownPrincipalClass(String)
    }

    private static let pluginIds = [
        "test.launch-scan.alpha",
        "test.launch-scan.beta",
        "test.launch-scan.utility",
        "test.launch-scan.disabled",
        "test.launch-scan.legacy",
    ]

    private var appSupportDirectory: URL!
    private var savedDefaults: [String: Any?] = [:]
    private var savedAppSupportOverride: URL?
    private var savedManager: PluginManager?
    private var savedBus: EventBus?
    private var cancellables = Set<AnyCancellable>()

    override func setUp() async throws {
        try await super.setUp()
        appSupportDirectory = try TestSupport.makeTemporaryDirectory()
        savedAppSupportOverride = AppConstants.testAppSupportDirectoryOverride
        // Activation creates plugin data directories; keep them out of real app data.
        AppConstants.testAppSupportDirectoryOverride = appSupportDirectory
        savedManager = PluginManager.shared
        savedBus = EventBus.shared
        EventBus.shared = EventBus()

        let keys = [UserDefaultsKeys.selectedEngine, UserDefaultsKeys.modelAutoUnloadSeconds]
            + Self.pluginIds.map { "plugin.\($0).enabled" }
        for key in keys {
            savedDefaults[key] = UserDefaults.standard.object(forKey: key)
        }
        LaunchScanJournal.reset()
    }

    override func tearDown() async throws {
        cancellables.removeAll()
        LaunchScanJournal.reset()
        for (key, value) in savedDefaults {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        PluginManager.shared = savedManager
        EventBus.shared = savedBus
        AppConstants.testAppSupportDirectoryOverride = savedAppSupportOverride
        TestSupport.remove(appSupportDirectory)
        try await super.tearDown()
    }

    func testLaunchScanPublishesOneRegistryChangeAfterTheRegistryIsComplete() throws {
        let manager = try makeManagerWithLaunchBundles(selectedEngine: nil)
        var registryAtEachNotification: [[String]] = []
        manager.objectWillChange
            .sink { [unowned manager] _ in
                registryAtEachNotification.append(Self.scanIds(in: manager))
            }
            .store(in: &cancellables)
        let revisionBeforeScan = manager.registryRevision

        manager.scanAndLoadPlugins()

        // One registry mutation per bundle used to publish separately, each queueing a
        // reconcile pass in every observing service. The scan now publishes once,
        // after every bundle is registered.
        XCTAssertEqual(registryAtEachNotification.count, 1)
        XCTAssertEqual(manager.registryRevision, revisionBeforeScan + 1)
        XCTAssertEqual(registryAtEachNotification.first, [
            "test.launch-scan.alpha",
            "test.launch-scan.beta",
            "test.launch-scan.utility",
            "test.launch-scan.disabled",
        ])
        XCTAssertNotNil(manager.incompatibleExternalBundle(for: "test.launch-scan.legacy"))
    }

    func testLaunchScanKeepsLoadOrderAndUpdatesRegistryInPlaceDuringActivation() throws {
        let manager = try makeManagerWithLaunchBundles(selectedEngine: nil)
        LaunchScanJournal.registrySnapshot = { [unowned manager] in Self.scanIds(in: manager) }

        manager.scanAndLoadPlugins()

        XCTAssertEqual(LaunchScanJournal.activations, ["launch-scan-alpha", "launch-scan-beta", "utility"])
        // Coalescing defers only the notification. Each plugin is already registered
        // when it activates, exactly as before.
        XCTAssertEqual(LaunchScanJournal.registryAtActivation["launch-scan-alpha"], ["test.launch-scan.alpha"])
        XCTAssertEqual(
            LaunchScanJournal.registryAtActivation["launch-scan-beta"],
            ["test.launch-scan.alpha", "test.launch-scan.beta"]
        )
        XCTAssertEqual(
            LaunchScanJournal.registryAtActivation["utility"],
            ["test.launch-scan.alpha", "test.launch-scan.beta", "test.launch-scan.utility"]
        )

        let disabled = try XCTUnwrap(manager.loadedPlugins.first { $0.id == "test.launch-scan.disabled" })
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertFalse(disabled.isRuntimeLoaded)
        XCTAssertEqual(
            manager.transcriptionEngines.map(\.providerId).filter { $0.hasPrefix("launch-scan-") },
            ["launch-scan-alpha", "launch-scan-beta"]
        )
    }

    func testCoalescedLaunchScanOnlyRestoresTheSelectedEngineAndKeepsTheSelection() async throws {
        let manager = try makeManagerWithLaunchBundles(selectedEngine: "launch-scan-beta")
        PluginManager.shared = manager
        let modelManager = ModelManagerService()
        modelManager.observePluginManager()

        // Shaped like the production observers: one main-queue pass per notification.
        var observerPasses = 0
        manager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { _ in observerPasses += 1 }
            .store(in: &cancellables)

        manager.scanAndLoadPlugins()
        modelManager.restoreProviderSelection()
        await drainMainQueue()
        await drainMainQueue()

        XCTAssertEqual(observerPasses, 1)
        XCTAssertEqual(modelManager.selectedProviderId, "launch-scan-beta")
        // Activation and the post-scan reconciliation may each ask the selected
        // engine for a passive restore (plugins coalesce these); the coalesced
        // notification must not add another. The unselected engine never restores,
        // so no model is loaded or downloaded on its behalf.
        XCTAssertEqual(LaunchScanJournal.passiveRestoreRequests, ["launch-scan-beta", "launch-scan-beta"])
        XCTAssertEqual(UserDefaults.standard.string(forKey: UserDefaultsKeys.selectedEngine), "launch-scan-beta")
    }

    func testRegistryChangesOutsideABatchStillPublishImmediately() throws {
        let manager = PluginManager(appSupportDirectory: appSupportDirectory)
        var notifications = 0
        manager.objectWillChange
            .sink { _ in notifications += 1 }
            .store(in: &cancellables)

        manager.loadedPlugins = []
        XCTAssertEqual(notifications, 1)

        manager.coalescingRegistryChangeNotifications {
            manager.loadedPlugins = []
            manager.coalescingRegistryChangeNotifications {
                manager.loadedPlugins = []
            }
            XCTAssertEqual(notifications, 1, "nested batches publish only when the outermost ends")
        }
        XCTAssertEqual(notifications, 2)

        XCTAssertThrowsError(try manager.coalescingRegistryChangeNotifications {
            manager.loadedPlugins = []
            throw FakeLoadError.unknownPrincipalClass("thrown")
        })
        XCTAssertEqual(notifications, 3, "a throwing batch still publishes its changes")

        manager.coalescingRegistryChangeNotifications {}
        XCTAssertEqual(notifications, 3, "a batch without changes publishes nothing")

        manager.loadedPlugins = []
        XCTAssertEqual(notifications, 4, "publication resumes after a batch")
    }

    // MARK: - Helpers

    private static func scanIds(in manager: PluginManager) -> [String] {
        manager.loadedPlugins.map(\.id).filter { $0.hasPrefix("test.launch-scan.") }
    }

    private func makeManagerWithLaunchBundles(selectedEngine: String?) throws -> PluginManager {
        let defaults = UserDefaults.standard
        defaults.set(selectedEngine, forKey: UserDefaultsKeys.selectedEngine)
        // "Never" is the only auto-unload policy under which passive restore runs.
        defaults.set(0, forKey: UserDefaultsKeys.modelAutoUnloadSeconds)

        let classes: [String: TypeWhisperPlugin.Type] = [
            "LaunchScanAlphaEngine": LaunchScanAlphaEngine.self,
            "LaunchScanBetaEngine": LaunchScanBetaEngine.self,
            "LaunchScanUtilityPlugin": LaunchScanUtilityPlugin.self,
        ]
        let manager = PluginManager(
            appSupportDirectory: appSupportDirectory,
            runtimeLoader: PluginRuntimeLoader { _, manifest in
                guard let pluginClass = classes[manifest.principalClass] else {
                    // Keeps built-in bundles of the test host out of the scan.
                    throw FakeLoadError.unknownPrincipalClass(manifest.principalClass)
                }
                return pluginClass
            }
        )

        let bundles: [(bundle: String, id: String, principalClass: String, enabled: Bool, sdk: String?)] = [
            ("UtilityPlugin.bundle", "test.launch-scan.utility", "LaunchScanUtilityPlugin", true, PluginSDKCompatibility.currentVersion),
            ("DisabledPlugin.bundle", "test.launch-scan.disabled", "MissingPluginClass", false, PluginSDKCompatibility.currentVersion),
            ("BetaEngine.bundle", "test.launch-scan.beta", "LaunchScanBetaEngine", true, PluginSDKCompatibility.currentVersion),
            ("LegacyPlugin.bundle", "test.launch-scan.legacy", "LaunchScanAlphaEngine", true, nil),
            ("AlphaEngine.bundle", "test.launch-scan.alpha", "LaunchScanAlphaEngine", true, PluginSDKCompatibility.currentVersion),
        ]
        for entry in bundles {
            let resourcesURL = manager.pluginsDirectory
                .appendingPathComponent(entry.bundle, isDirectory: true)
                .appendingPathComponent("Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
            let manifest = PluginManifest(
                id: entry.id,
                name: entry.id,
                version: "1.0.0",
                sdkCompatibilityVersion: entry.sdk,
                principalClass: entry.principalClass
            )
            try JSONEncoder().encode(manifest).write(to: resourcesURL.appendingPathComponent("manifest.json"))
            defaults.set(entry.enabled, forKey: "plugin.\(entry.id).enabled")
        }
        return manager
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
