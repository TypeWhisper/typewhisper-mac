import SwiftUI
import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

final class PluginRegistryServiceTests: XCTestCase {
    private let sdkCompatibilityVersion = "v1"

    /// The service announces install outcomes itself, so they are heard after the
    /// Settings page that started the install has gone away.
    @MainActor
    func testInstallErrorsAndRestartNoticesAreAnnouncedOnceByTheService() throws {
        final class Announcements {
            var items: [(message: String, isUrgent: Bool)] = []
            var now = ContinuousClock.now
        }
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginInstallAnnouncementCache")
        defer { TestSupport.remove(cacheDirectory) }
        let announcements = Announcements()
        let announcer = AccessibilityAnnouncementService()
        announcer.isVoiceOverEnabled = { true }
        // Far apart, so the service's one-second duplicate window never applies here.
        announcer.now = {
            announcements.now = announcements.now.advanced(by: .seconds(5))
            return announcements.now
        }
        announcer.post = { message, isUrgent in announcements.items.append((message, isUrgent)) }
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        service.accessibilityAnnouncementService = announcer

        service.installStates["com.example.a"] = .downloading(0.5)
        service.installStates["com.example.a"] = .error("Failed to extract ZIP")
        service.installStates["com.example.b"] = .restartRequired
        // Unchanged states, e.g. while another install updates its progress, are not repeated.
        service.installStates["com.example.c"] = .downloading(0.1)
        // The same reason for another plugin is its own announcement, named by plugin ID when the
        // catalog has no name for it.
        service.installStates["com.example.d"] = .error("Failed to extract ZIP")

        XCTAssertEqual(announcements.items.map { $0.message }, [
            String(localized: "Error: \("com.example.a: Failed to extract ZIP")"),
            String(localized: "Choose Restart Now to finish updating \("com.example.b")."),
            String(localized: "Error: \("com.example.d: Failed to extract ZIP")"),
        ])
        XCTAssertEqual(announcements.items.map { $0.isUrgent }, [true, false, true])
    }

    func testFlatRegistryEntryWithoutReleasesDoesNotResolve() throws {
        let data = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.legacy",
                  "name": "Legacy Plugin",
                  "version": "1.0.5",
                  "minHostVersion": "1.2.0",
                  "author": "TypeWhisper",
                  "description": "Legacy flat entry",
                  "category": "utility",
                  "size": 42,
                  "downloadURL": "https://example.com/legacy.zip"
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.3",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertTrue(plugins.isEmpty)
    }

    func testMultiReleaseRegistryChoosesNewestCompatibleReleaseWithMatchingSDKCompatibilityVersion() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.multi",
                  "name": "Multi Plugin",
                  "author": "TypeWhisper",
                  "description": "Multi-release entry",
                  "category": "transcription",
                  "downloadCount": 100,
                  "detailsURL": "https://typewhisper.com/addons/multi",
                  "homepageURL": "http://example.com/multi",
                  "iconURL": "https://www.typewhisper.com/brand-logos/example/logo.svg",
                  "iconDarkURL": "https://www.typewhisper.com/brand-logos/example/logo-dark.svg",
                  "releases": [
                    {
                      "version": "1.1.0",
                      "minHostVersion": "1.3.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 20,
                      "downloadURL": "https://example.com/new.zip"
                    },
                    {
                      "version": "1.0.5",
                      "minHostVersion": "1.2.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/compatible.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.4",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.version, "1.0.5")
        XCTAssertEqual(plugins.first?.downloadURL, "https://example.com/compatible.zip")
        XCTAssertEqual(plugins.first?.downloadCount, 100)
        XCTAssertEqual(plugins.first?.detailsURL, "https://typewhisper.com/addons/multi")
        XCTAssertEqual(plugins.first?.homepageURL, "http://example.com/multi")
        XCTAssertEqual(plugins.first?.iconURL, "https://www.typewhisper.com/brand-logos/example/logo.svg")
        XCTAssertEqual(plugins.first?.iconDarkURL, "https://www.typewhisper.com/brand-logos/example/logo-dark.svg")
    }

    func testRegistryPluginIgnoresInvalidOptionalLinkMetadata() throws {
        let data = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.links",
                  "name": "Links Plugin",
                  "author": "TypeWhisper",
                  "description": "Invalid link metadata should not block the registry.",
                  "category": "utility",
                  "detailsURL": "not a url",
                  "homepageURL": 42,
                  "iconURL": "http://example.com/icon.svg",
                  "iconDarkURL": ["https://example.com/icon-dark.svg"],
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/links.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.4",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertNil(plugins.first?.detailsURL)
        XCTAssertNil(plugins.first?.homepageURL)
        XCTAssertNil(plugins.first?.iconURL)
        XCTAssertNil(plugins.first?.iconDarkURL)
    }

    func testTopLevelReleaseMetadataDoesNotAffectMultiReleaseMatching() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.future",
                  "name": "Future Plugin",
                  "author": "TypeWhisper",
                  "description": "New releases are gated by host version.",
                  "category": "transcription",
                  "version": "9.9.9",
                  "minHostVersion": "1.0.0",
                  "sdkCompatibilityVersion": "v1",
                  "size": 1,
                  "downloadURL": "https://example.com/stale-top-level.zip",
                  "releases": [
                    {
                      "version": "1.2.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 20,
                      "downloadURL": "https://example.com/requires-1.4.zip"
                    },
                    {
                      "version": "1.1.6",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/compatible-1.3.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let pre14Plugins = response.resolvedPlugins(
            appVersion: "1.3.3",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )
        let plugins14 = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(pre14Plugins.first?.version, "1.1.6")
        XCTAssertEqual(pre14Plugins.first?.downloadURL, "https://example.com/compatible-1.3.zip")
        XCTAssertEqual(plugins14.first?.version, "1.2.0")
        XCTAssertEqual(plugins14.first?.downloadURL, "https://example.com/requires-1.4.zip")
    }

    func testNew17PluginReleasePreservesCompatibleUpdateFor16Host() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [{
                "id": "com.typewhisper.example",
                "name": "Example",
                "author": "TypeWhisper",
                "description": "Host-gated plugin updates.",
                "category": "transcription",
                "releases": [
                  {
                    "version": "2.0.0",
                    "minHostVersion": "1.7.0",
                    "sdkCompatibilityVersion": "v1",
                    "size": 20,
                    "downloadURL": "https://example.com/requires-1.7.zip"
                  },
                  {
                    "version": "1.9.0",
                    "minHostVersion": "1.6.0",
                    "sdkCompatibilityVersion": "v1",
                    "size": 10,
                    "downloadURL": "https://example.com/compatible-1.6.zip"
                  }
                ]
              }]
            }
            """.utf8
        )
        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let legacy = response.resolvedPlugins(appVersion: "1.6.0", sdkCompatibilityVersion: "v1")
        let current = response.resolvedPlugins(appVersion: "1.7.0", sdkCompatibilityVersion: "v1")

        XCTAssertEqual(legacy.count, 1)
        XCTAssertEqual(legacy.first?.version, "1.9.0")
        XCTAssertEqual(legacy.first?.downloadURL, "https://example.com/compatible-1.6.zip")
        XCTAssertEqual(current.count, 1)
        XCTAssertEqual(current.first?.version, "2.0.0")
        XCTAssertEqual(current.first?.downloadURL, "https://example.com/requires-1.7.zip")
    }

    func testRegistryEntryDecodesMultipleCategoryIdentifiers() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.multi-capability",
                  "name": "Multi Capability Plugin",
                  "author": "TypeWhisper",
                  "description": "Transcribes and provides LLM processing.",
                  "category": "transcription",
                  "categories": ["transcription", "llm", "memory"],
                  "capabilities": ["source-footage-progress", "source-footage-progress", "  future-capability  ", ""],
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/plugin.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.category, "transcription")
        XCTAssertEqual(plugins.first?.categories, ["transcription", "llm", "memory"])
        XCTAssertEqual(plugins.first?.capabilities, ["source-footage-progress", "future-capability"])
        XCTAssertEqual(plugins.first?.supportsCapability(.sourceFootageProgress), true)
    }

    func testReleaseScopedCapabilitiesDoNotMarkLegacyCompatibleReleaseAsSourceProgressCapable() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.whisperkit",
                  "name": "WhisperKit",
                  "author": "TypeWhisper",
                  "description": "Local speech-to-text powered by WhisperKit.",
                  "category": "transcription",
                  "capabilities": ["source-footage-progress"],
                  "releases": [
                    {
                      "version": "1.0.24",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "capabilities": [],
                      "size": 10,
                      "downloadURL": "https://example.com/whisperkit-1.0.24.zip"
                    },
                    {
                      "version": "1.0.25",
                      "minHostVersion": "1.5.0",
                      "sdkCompatibilityVersion": "v1",
                      "capabilities": ["source-footage-progress"],
                      "size": 12,
                      "downloadURL": "https://example.com/whisperkit-1.0.25.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let pre15Plugin = try XCTUnwrap(response.resolvedPlugins(
            appVersion: "1.4.9",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        ).first)
        let plugin15 = try XCTUnwrap(response.resolvedPlugins(
            appVersion: "1.5.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        ).first)

        XCTAssertEqual(pre15Plugin.version, "1.0.24")
        XCTAssertFalse(pre15Plugin.supportsCapability(.sourceFootageProgress))
        XCTAssertEqual(plugin15.version, "1.0.25")
        XCTAssertTrue(plugin15.supportsCapability(.sourceFootageProgress))
    }

    func testRegistrySelectsImportCapabilityReleaseForUpdatedHost() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.multi",
                  "name": "Multi Plugin",
                  "author": "TypeWhisper",
                  "description": "Multi-release entry",
                  "category": "transcription",
                  "releases": [
                    {
                      "version": "1.0.6",
                      "minHostVersion": "1.7.0",
                      "sdkCompatibilityVersion": "v1-model-import",
                      "size": 12,
                      "downloadURL": "https://example.com/model-import.zip"
                    },
                    {
                      "version": "1.0.5",
                      "minHostVersion": "1.7.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/legacy-v1.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.7.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.version, "1.0.6")
        XCTAssertEqual(plugins.first?.downloadURL, "https://example.com/model-import.zip")
    }

    func testMultiReleaseRegistryRejectsReleaseWithMismatchedSDKCompatibilityVersionAtSameHostVersion() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.multi",
                  "name": "Multi Plugin",
                  "author": "TypeWhisper",
                  "description": "Multi-release entry",
                  "category": "transcription",
                  "releases": [
                    {
                      "version": "1.0.6",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v2",
                      "size": 12,
                      "downloadURL": "https://example.com/mismatched.zip"
                    },
                    {
                      "version": "1.0.5",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/matching.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.2",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.version, "1.0.5")
        XCTAssertEqual(plugins.first?.downloadURL, "https://example.com/matching.zip")
    }

    func testMultiReleaseRegistryFiltersIncompatibleReleasesByArchitectureAndOS() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.arch",
                  "name": "Architecture Plugin",
                  "author": "TypeWhisper",
                  "description": "Architecture-sensitive entry",
                  "category": "transcription",
                  "releases": [
                    {
                      "version": "1.2.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "minOSVersion": "15.0",
                      "supportedArchitectures": ["arm64"],
                      "size": 20,
                      "downloadURL": "https://example.com/arm64-new.zip"
                    },
                    {
                      "version": "1.1.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "minOSVersion": "14.0",
                      "supportedArchitectures": ["x86_64"],
                      "size": 10,
                      "downloadURL": "https://example.com/intel-compatible.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let osVersion = OperatingSystemVersion(majorVersion: 14, minorVersion: 6, patchVersion: 0)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.4",
            sdkCompatibilityVersion: sdkCompatibilityVersion,
            currentOSVersion: osVersion,
            architecture: "x86_64"
        )

        XCTAssertEqual(plugins.count, 1)
        XCTAssertEqual(plugins.first?.version, "1.1.0")
        XCTAssertEqual(plugins.first?.downloadURL, "https://example.com/intel-compatible.zip")
    }

    func testRegistryEntryWithCloudHostingOverridesAPIKeyRequirementForClassification() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.openai",
                  "name": "OpenAI / ChatGPT",
                  "author": "TypeWhisper",
                  "description": "Cloud transcription plus OpenAI/ChatGPT prompts.",
                  "category": "transcription",
                  "hosting": "cloud",
                  "requiresAPIKey": false,
                  "releases": [
                    {
                      "version": "1.1.5",
                      "minHostVersion": "1.2.2",
                      "sdkCompatibilityVersion": "v1",
                      "size": 20,
                      "downloadURL": "https://example.com/openai.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugin = try XCTUnwrap(response.resolvedPlugins(
            appVersion: "1.3.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        ).first)

        XCTAssertEqual(plugin.hosting, .cloud)
        XCTAssertEqual(plugin.requiresAPIKey, false)
        XCTAssertEqual(plugin.resolvedHosting, .cloud)
    }

    func testRegistryEntryWithoutHostingFallsBackToAPIKeyRequirementForClassification() throws {
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": "com.typewhisper.remote",
                  "name": "Remote Plugin",
                  "author": "TypeWhisper",
                  "description": "Remote entry",
                  "category": "transcription",
                  "requiresAPIKey": true,
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/remote.zip"
                    }
                  ]
                },
                {
                  "id": "com.typewhisper.local",
                  "name": "Local Plugin",
                  "author": "TypeWhisper",
                  "description": "Local entry",
                  "category": "transcription",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.0.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/local.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.3.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        let remote = try XCTUnwrap(plugins.first { $0.id == "com.typewhisper.remote" })
        let local = try XCTUnwrap(plugins.first { $0.id == "com.typewhisper.local" })
        XCTAssertNil(remote.hosting)
        XCTAssertEqual(remote.resolvedHosting, .cloud)
        XCTAssertNil(local.hosting)
        XCTAssertEqual(local.resolvedHosting, .local)
    }

    func testDiscoverHostingFilterAllKeepsLocalAndCloudPlugins() {
        let filter = DiscoverPluginFilter(hosting: .all)

        XCTAssertEqual(
            filter.apply(to: Self.discoverFilterPlugins).map(\.id),
            ["whisper", "deepgram", "community-llm", "community-tts", "memory"]
        )
    }

    func testDiscoverHostingFilterLocalKeepsOnlyLocalPlugins() {
        let filter = DiscoverPluginFilter(hosting: .local)

        XCTAssertEqual(
            filter.apply(to: Self.discoverFilterPlugins).map(\.id),
            ["whisper", "community-llm", "memory"]
        )
    }

    func testDiscoverHostingFilterCloudKeepsOnlyCloudPlugins() {
        let filter = DiscoverPluginFilter(hosting: .cloud)

        XCTAssertEqual(
            filter.apply(to: Self.discoverFilterPlugins).map(\.id),
            ["deepgram", "community-tts"]
        )
    }

    func testDiscoverHostingFilterCombinesWithCapabilityFilter() {
        let plugins = Self.discoverFilterPlugins

        XCTAssertEqual(
            DiscoverPluginFilter(hosting: .all, capabilities: [.transcription]).apply(to: plugins).map(\.id),
            ["whisper", "deepgram"]
        )
        XCTAssertEqual(
            DiscoverPluginFilter(hosting: .local, capabilities: [.transcription]).apply(to: plugins).map(\.id),
            ["whisper"]
        )
        XCTAssertEqual(
            DiscoverPluginFilter(hosting: .cloud, capabilities: [.transcription, .tts]).apply(to: plugins).map(\.id),
            ["deepgram", "community-tts"]
        )
        XCTAssertTrue(DiscoverPluginFilter(hosting: .cloud, capabilities: [.memory]).apply(to: plugins).isEmpty)
    }

    func testDiscoverHostingFilterCombinesWithCommunityToggle() {
        let plugins = Self.discoverFilterPlugins

        XCTAssertEqual(
            DiscoverPluginFilter(includeCommunityPlugins: false, hosting: .all).apply(to: plugins).map(\.id),
            ["whisper", "deepgram", "memory"]
        )
        XCTAssertEqual(
            DiscoverPluginFilter(includeCommunityPlugins: false, hosting: .local).apply(to: plugins).map(\.id),
            ["whisper", "memory"]
        )
        XCTAssertEqual(
            DiscoverPluginFilter(includeCommunityPlugins: false, hosting: .cloud).apply(to: plugins).map(\.id),
            ["deepgram"]
        )
        XCTAssertEqual(
            DiscoverPluginFilter(includeCommunityPlugins: false, hosting: .local, capabilities: [.llm])
                .apply(to: plugins)
                .map(\.id),
            []
        )
    }

    func testDiscoverScopeIgnoresCapabilityFilterForCapabilityOptions() {
        let filter = DiscoverPluginFilter(hosting: .local, capabilities: [.transcription])

        XCTAssertEqual(
            filter.scoped(Self.discoverFilterPlugins).map(\.id),
            ["whisper", "community-llm", "memory"]
        )
    }

    @MainActor
    func testAvailableUpdatePluginsIncludesMarketplaceUpdatesInNameOrder() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdateSelection")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdateSelectionCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let bundledPluginsURL = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let bundledPlugin = Self.makeLoadedPlugin(
            id: "com.typewhisper.bundled",
            name: "Bundled Plugin",
            version: "1.0.0",
            sourceURL: bundledPluginsURL.appendingPathComponent("BundledPlugin.bundle")
        )
        let alphaPlugin = Self.makeLoadedPlugin(
            id: "com.typewhisper.alpha",
            name: "Alpha Community",
            version: "1.0.0"
        )
        let zuluPlugin = Self.makeLoadedPlugin(
            id: "com.typewhisper.zulu",
            name: "Zulu Official",
            version: "1.0.0"
        )
        let currentPlugin = Self.makeLoadedPlugin(
            id: "com.typewhisper.current",
            name: "Current Plugin",
            version: "1.1.0"
        )
        pluginManager.loadedPlugins = [zuluPlugin, bundledPlugin, currentPlugin, alphaPlugin]

        let incompatibleBundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("BundledPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incompatibleBundleURL,
            pluginId: bundledPlugin.id,
            pluginName: bundledPlugin.manifest.name,
            version: bundledPlugin.manifest.version,
            sdkCompatibilityVersion: nil
        )
        try pluginManager.loadPlugin(at: incompatibleBundleURL)

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        service.registry = [
            Self.makeRegistryPlugin(id: zuluPlugin.id, name: zuluPlugin.manifest.name, version: "1.1.0"),
            Self.makeRegistryPlugin(id: alphaPlugin.id, source: .community, name: alphaPlugin.manifest.name, version: "1.2.0"),
            Self.makeRegistryPlugin(id: bundledPlugin.id, name: bundledPlugin.manifest.name, version: "1.2.0"),
            Self.makeRegistryPlugin(id: currentPlugin.id, name: currentPlugin.manifest.name, version: "1.1.0"),
            Self.makeRegistryPlugin(id: "com.typewhisper.uninstalled", name: "Uninstalled Plugin", version: "1.0.0"),
        ]

        let bundledNotice = pluginManager.externalBundleNotice(
            for: bundledPlugin.id,
            registryPlugin: service.registry.first { $0.id == bundledPlugin.id }
        )
        service.updateAvailableUpdatesCount()

        XCTAssertEqual(
            service.availableUpdatePlugins().map(\.id),
            [alphaPlugin.id, zuluPlugin.id]
        )
        XCTAssertEqual(service.availableUpdatesCount, 2)
        XCTAssertEqual(bundledNotice?.requiresConfirmation, true)
    }

    @MainActor
    func testUninstallingPluginWithAvailableUpdateRefreshesCount() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginUpdateUninstall")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginUpdateUninstallCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let pluginId = "com.typewhisper.update-uninstall"
        let bundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("UpdateUninstallPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: bundleURL,
            pluginId: pluginId,
            pluginName: "Update Uninstall Plugin",
            version: "1.0.0"
        )
        let bundle = try XCTUnwrap(Bundle(url: bundleURL))
        let loadedPlugin = LoadedPlugin(
            manifest: PluginManifest(
                id: pluginId,
                name: "Update Uninstall Plugin",
                version: "1.0.0",
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                principalClass: "RuntimeUpdatePlugin"
            ),
            instance: MockRuntimeUpdatePlugin(),
            bundle: bundle,
            sourceURL: bundleURL,
            isEnabled: false
        )
        pluginManager.loadedPlugins = [loadedPlugin]

        PluginSettingsWindowManager.shared.present(loadedPlugin)
        XCTAssertNotNil(PluginSettingsWindowManager.shared.managedWindow(for: pluginId))
        defer { PluginSettingsWindowManager.shared.closeWindow(for: pluginId) }

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            deleteCredentials: { _, _ in },
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        service.registry = [
            Self.makeRegistryPlugin(
                id: pluginId,
                name: "Update Uninstall Plugin",
                version: "1.1.0"
            ),
        ]
        service.updateAvailableUpdatesCount()
        XCTAssertEqual(service.availableUpdatesCount, 1)

        try service.uninstallPlugin(pluginId, deleteData: true)

        XCTAssertEqual(service.availableUpdatesCount, 0)
        XCTAssertTrue(service.availableUpdatePlugins().isEmpty)
        XCTAssertTrue(pluginManager.loadedPlugins.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: bundleURL.appendingPathComponent(PluginManager.pendingRemovalMarkerName).path
        ))
        XCTAssertNil(PluginSettingsWindowManager.shared.managedWindow(for: pluginId))

        var installerWasCalled = false
        let result = await service.updateAllAvailablePlugins { _ in
            installerWasCalled = true
            return true
        }
        XCTAssertEqual(result, .empty)
        XCTAssertFalse(installerWasCalled)
    }

    @MainActor
    func testUninstallingLoadedPluginKeepsBundleUntilNextLaunch() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDeferredUninstall")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginDeferredUninstallCache")
        let pluginId = "com.typewhisper.deferred-uninstall"
        let enabledKey = "plugin.\(pluginId).enabled"
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
            UserDefaults.standard.removeObject(forKey: enabledKey)
        }
        // A scan that wrongly picked the bundle up would register it without mapping code.
        UserDefaults.standard.set(false, forKey: enabledKey)

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let bundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("DeferredUninstallPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: bundleURL,
            pluginId: pluginId,
            pluginName: "Deferred Uninstall Plugin",
            version: "1.0.0"
        )
        pluginManager.loadedPlugins = [
            Self.makeLoadedPlugin(
                id: pluginId,
                name: "Deferred Uninstall Plugin",
                version: "1.0.0",
                sourceURL: bundleURL
            ),
        ]

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            deleteCredentials: { _, _ in },
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        try service.uninstallPlugin(pluginId)

        // Plugin work that outlives deactivate() may still read the bundle's resources.
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleURL.path))
        XCTAssertTrue(pluginManager.loadedPlugins.isEmpty)

        pluginManager.scanAndLoadPlugins()
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundleURL.path))
        XCTAssertFalse(pluginManager.loadedPlugins.contains { $0.manifest.id == pluginId })

        let relaunchedPluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        relaunchedPluginManager.scanAndLoadPlugins()
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundleURL.path))
        XCTAssertFalse(relaunchedPluginManager.loadedPlugins.contains { $0.manifest.id == pluginId })
    }

    @MainActor
    func testUninstallingPluginWhoseCodeNeverLoadedRemovesBundleImmediately() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginUnloadedUninstall")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginUnloadedUninstallCache")
        let pluginId = "com.typewhisper.unloaded-uninstall"
        let enabledKey = "plugin.\(pluginId).enabled"
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
            UserDefaults.standard.removeObject(forKey: enabledKey)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let bundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("UnloadedUninstallPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: bundleURL,
            pluginId: pluginId,
            pluginName: "Unloaded Uninstall Plugin",
            version: "1.0.0"
        )
        try pluginManager.registerUnloadedPlugin(
            manifest: PluginManifest(
                id: pluginId,
                name: "Unloaded Uninstall Plugin",
                version: "1.0.0",
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                principalClass: "RuntimeUpdatePlugin"
            ),
            sourceURL: bundleURL,
            isEnabled: false
        )
        let bundle = try XCTUnwrap(pluginManager.loadedPlugins.first?.bundle)

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            deleteCredentials: { _, _ in },
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        try service.uninstallPlugin(pluginId)

        XCTAssertFalse(FileManager.default.fileExists(atPath: bundleURL.path))
        XCTAssertTrue(pluginManager.loadedPlugins.isEmpty)
        // The bundle stays in Bundle.allBundles, which MLX walks on its first use.
        XCTAssertNotNil(bundle.resourceURL)
    }

    @MainActor
    func testBulkUpdateContinuesAfterFailureAndReportsProgress() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdate")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdateCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let plugins = [
            Self.makeLoadedPlugin(id: "com.typewhisper.charlie", name: "Charlie", version: "1.0.0"),
            Self.makeLoadedPlugin(id: "com.typewhisper.alpha", name: "Alpha", version: "1.0.0"),
            Self.makeLoadedPlugin(id: "com.typewhisper.bravo", name: "Bravo", version: "1.0.0"),
        ]
        pluginManager.loadedPlugins = plugins

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        service.registry = plugins.map {
            Self.makeRegistryPlugin(id: $0.id, name: $0.manifest.name, version: "1.1.0")
        }

        var attemptedPluginIDs: [String] = []
        var observedProgress: [PluginRegistryService.BulkUpdateProgress] = []
        let result = await service.updateAllAvailablePlugins { plugin in
            attemptedPluginIDs.append(plugin.id)
            if let progress = service.bulkUpdateProgress {
                observedProgress.append(progress)
            }
            return plugin.id != "com.typewhisper.bravo"
        }

        XCTAssertEqual(
            attemptedPluginIDs,
            ["com.typewhisper.alpha", "com.typewhisper.bravo", "com.typewhisper.charlie"]
        )
        XCTAssertEqual(result.attemptedPluginIDs, attemptedPluginIDs)
        XCTAssertEqual(
            result.failures,
            [.init(pluginId: "com.typewhisper.bravo", pluginName: "Bravo")]
        )
        XCTAssertEqual(
            observedProgress,
            [
                .init(completed: 0, total: 3),
                .init(completed: 1, total: 3),
                .init(completed: 2, total: 3),
            ]
        )
        XCTAssertFalse(result.shouldRelaunch)
        XCTAssertNil(service.bulkUpdateProgress)
    }

    /// Update All restarts TypeWhisper itself, so its installs do not ask for Restart Now.
    @MainActor
    func testBulkUpdateDoesNotAnnounceRestartNotices() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdateAnnouncements")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdateAnnouncementsCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let plugin = Self.makeLoadedPlugin(id: "com.typewhisper.alpha", name: "Alpha", version: "1.0.0")
        pluginManager.loadedPlugins = [plugin]

        final class Announcements {
            var messages: [String] = []
        }
        let announcements = Announcements()
        let announcer = AccessibilityAnnouncementService()
        announcer.isVoiceOverEnabled = { true }
        announcer.post = { message, _ in announcements.messages.append(message) }
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        service.accessibilityAnnouncementService = announcer
        service.registry = [Self.makeRegistryPlugin(id: plugin.id, name: "Alpha", version: "1.1.0")]

        let result = await service.updateAllAvailablePlugins { registryPlugin in
            service.installStates[registryPlugin.id] = .restartRequired
            return true
        }

        XCTAssertTrue(result.shouldRelaunch)
        XCTAssertEqual(service.installStates[plugin.id], .restartRequired)
        XCTAssertEqual(announcements.messages, [])
    }

    @MainActor
    func testBulkUpdateRelaunchDecisionRequiresSuccessfulAttempt() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdateRelaunch")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBulkUpdateRelaunchCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let loadedPlugin = Self.makeLoadedPlugin(
            id: "com.typewhisper.success",
            name: "Successful Plugin",
            version: "1.0.0"
        )
        pluginManager.loadedPlugins = [loadedPlugin]

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        service.registry = [
            Self.makeRegistryPlugin(id: loadedPlugin.id, name: loadedPlugin.manifest.name, version: "1.1.0"),
        ]

        let successfulResult = await service.updateAllAvailablePlugins { _ in true }
        service.installStates[loadedPlugin.id] = .downloading(0.5)
        var busyInstallerWasCalled = false
        let busyResult = await service.updateAllAvailablePlugins { _ in
            busyInstallerWasCalled = true
            return true
        }
        service.installStates.removeValue(forKey: loadedPlugin.id)
        service.registry = []
        let emptyResult = await service.updateAllAvailablePlugins { _ in true }

        XCTAssertTrue(successfulResult.shouldRelaunch)
        XCTAssertEqual(successfulResult.attemptedPluginIDs, [loadedPlugin.id])
        XCTAssertFalse(busyResult.shouldRelaunch)
        XCTAssertTrue(busyResult.attemptedPluginIDs.isEmpty)
        XCTAssertFalse(busyInstallerWasCalled)
        XCTAssertFalse(emptyResult.shouldRelaunch)
        XCTAssertTrue(emptyResult.attemptedPluginIDs.isEmpty)
    }

    @MainActor
    func testDownloadAndInstallReportsFailureForIncompatiblePlugin() async throws {
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in
                throw URLError(.badServerResponse)
            }
        )
        let plugin = RegistryPlugin(
            id: "com.typewhisper.incompatible",
            source: .official,
            name: "Incompatible Plugin",
            version: "1.0.0",
            minHostVersion: "1.0.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion,
            minOSVersion: "99.0",
            supportedArchitectures: nil,
            author: "TypeWhisper",
            description: "Requires a future macOS version.",
            category: "utility",
            categories: ["utility"],
            size: 10,
            downloadURL: "https://example.com/plugin.zip",
            iconSystemName: nil,
            requiresAPIKey: nil,
            hosting: nil,
            descriptions: nil,
            downloadCount: nil
        )

        let installed = await service.downloadAndInstall(plugin)

        XCTAssertFalse(installed)
        XCTAssertEqual(
            service.installStates[plugin.id],
            .error("Plugin is not compatible with this Mac")
        )
    }

    @MainActor
    func testInstallingOverRuntimeLoadedPluginRequiresRestartInsteadOfHotReloading() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRuntimeUpdate")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRuntimeUpdateIncoming")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRuntimeUpdateCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(incomingDirectory)
            TestSupport.remove(cacheDirectory)
            UserDefaults.standard.removeObject(forKey: "plugin.com.typewhisper.runtime-update.enabled")
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let pluginId = "com.typewhisper.runtime-update"
        let existingURL = pluginManager.pluginsDirectory
            .appendingPathComponent("RuntimeUpdatePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: existingURL,
            pluginId: pluginId,
            pluginName: "Runtime Update Plugin",
            version: "1.0.0"
        )

        let existingBundle = try XCTUnwrap(Bundle(url: existingURL))
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: pluginId,
                    name: "Runtime Update Plugin",
                    version: "1.0.0",
                    principalClass: "RuntimeUpdatePlugin"
                ),
                instance: MockRuntimeUpdatePlugin(),
                bundle: existingBundle,
                sourceURL: existingURL,
                isEnabled: true
            ),
        ]

        let incomingURL = incomingDirectory
            .appendingPathComponent("RuntimeUpdatePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incomingURL,
            pluginId: pluginId,
            pluginName: "Runtime Update Plugin",
            version: "1.0.1"
        )

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        let manifest = try await service.installFromFile(incomingURL)

        XCTAssertEqual(manifest.version, "1.0.1")
        XCTAssertEqual(service.installStates[pluginId], .restartRequired)

        let registeredPlugin = try XCTUnwrap(pluginManager.loadedPlugins.first { $0.manifest.id == pluginId })
        XCTAssertEqual(registeredPlugin.manifest.version, "1.0.1")
        XCTAssertEqual(registeredPlugin.sourceURL, existingURL)
        XCTAssertTrue(registeredPlugin.isEnabled)
        XCTAssertFalse(registeredPlugin.isRuntimeLoaded)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: pluginManager.pluginsDirectory.path),
            ["RuntimeUpdatePlugin.bundle"]
        )
    }

    @MainActor
    func testInstallingABundleWithAModuleEngineIdentifierKeepsTheEngine() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginModuleCollision")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginModuleCollisionIncoming")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginModuleCollisionCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(incomingDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let pluginId = "com.typewhisper.runtime-update"
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(id: pluginId, name: "Module Engine", version: "1.0.0", principalClass: "ModuleEngine"),
                instance: MockRuntimeUpdatePlugin(),
                bundle: .main,
                sourceURL: Bundle.main.bundleURL,
                isEnabled: true,
                origin: .module
            ),
        ]

        let incomingURL = incomingDirectory
            .appendingPathComponent("RuntimeUpdatePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incomingURL,
            pluginId: pluginId,
            pluginName: "Runtime Update Plugin",
            version: "1.0.1"
        )

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        do {
            _ = try await service.installFromFile(incomingURL)
            XCTFail("Expected the install to be refused")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "PluginRegistry")
            XCTAssertEqual(error.code, 7)
        }

        let registered = try XCTUnwrap(pluginManager.loadedPlugins.first { $0.manifest.id == pluginId })
        XCTAssertEqual(registered.origin, .module)
        XCTAssertTrue(registered.isEnabled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: pluginManager.pluginsDirectory.path), [])
    }

    @MainActor
    func testFailedUpdateRestoresExistingBundleInPlace() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginFailedUpdate")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginFailedUpdateIncoming")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginFailedUpdateCache")
        let pluginId = "com.typewhisper.failed-update"
        let enabledKey = "plugin.\(pluginId).enabled"
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(incomingDirectory)
            TestSupport.remove(cacheDirectory)
            UserDefaults.standard.removeObject(forKey: enabledKey)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let existingURL = pluginManager.pluginsDirectory
            .appendingPathComponent("FailedUpdatePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: existingURL,
            pluginId: pluginId,
            pluginName: "Failed Update Plugin",
            version: "1.0.0"
        )
        try pluginManager.registerUnloadedPlugin(
            manifest: PluginManifest(
                id: pluginId,
                name: "Failed Update Plugin",
                version: "1.0.0",
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                principalClass: "RuntimeUpdatePlugin"
            ),
            sourceURL: existingURL,
            isEnabled: false
        )

        // Loading the new bundle fails after it has been swapped into place.
        let incomingURL = incomingDirectory
            .appendingPathComponent("FailedUpdatePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incomingURL,
            pluginId: pluginId,
            pluginName: "Failed Update Plugin",
            version: "1.0.1",
            minHostVersion: "999.0"
        )

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        do {
            _ = try await service.installFromFile(incomingURL)
            XCTFail("Expected install to fail")
        } catch {}

        let manifestData = try Data(contentsOf: existingURL.appendingPathComponent("Contents/Resources/manifest.json"))
        XCTAssertEqual(try JSONDecoder().decode(PluginManifest.self, from: manifestData).version, "1.0.0")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: pluginManager.pluginsDirectory.path),
            ["FailedUpdatePlugin.bundle"]
        )
        let registeredPlugin = try XCTUnwrap(pluginManager.loadedPlugins.first { $0.manifest.id == pluginId })
        XCTAssertEqual(registeredPlugin.manifest.version, "1.0.0")
    }

    @MainActor
    func testReplacingBundledFallbackRemovesStaleBundleAndKeepsPluginData() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBoundaryReplacement")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBoundaryReplacementIncoming")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginBoundaryReplacementCache")
        let pluginId = "com.typewhisper.boundary-replacement"
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(incomingDirectory)
            TestSupport.remove(cacheDirectory)
            UserDefaults.standard.removeObject(forKey: "plugin.\(pluginId).enabled")
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let staleBundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("LegacyBoundaryPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: staleBundleURL,
            pluginId: pluginId,
            pluginName: "Boundary Plugin",
            version: "1.0.0",
            sdkCompatibilityVersion: nil
        )
        try pluginManager.loadPlugin(at: staleBundleURL)

        let additionalStaleBundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("OlderBoundaryPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: additionalStaleBundleURL,
            pluginId: pluginId,
            pluginName: "Boundary Plugin",
            version: "0.9.0",
            sdkCompatibilityVersion: nil
        )
        try pluginManager.loadPlugin(at: additionalStaleBundleURL)
        XCTAssertEqual(
            pluginManager.incompatibleExternalBundle(for: pluginId)?.bundleURL,
            additionalStaleBundleURL
        )

        let builtInURL = (Bundle.main.builtInPlugInsURL
            ?? URL(fileURLWithPath: "/Applications/TypeWhisper.app/Contents/PlugIns", isDirectory: true))
            .appendingPathComponent("BoundaryPlugin.bundle", isDirectory: true)
        pluginManager.loadedPlugins = [
            LoadedPlugin(
                manifest: PluginManifest(
                    id: pluginId,
                    name: "Boundary Plugin",
                    version: "1.0.1",
                    sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                    principalClass: "RuntimeUpdatePlugin"
                ),
                instance: MockRuntimeUpdatePlugin(),
                bundle: Bundle.main,
                sourceURL: builtInURL,
                isEnabled: true
            ),
        ]

        let pluginDataDirectory = appSupportDirectory
            .appendingPathComponent("PluginData", isDirectory: true)
            .appendingPathComponent(pluginId, isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDataDirectory, withIntermediateDirectories: true)
        let sentinelURL = pluginDataDirectory.appendingPathComponent("settings-sentinel")
        try Data("keep plugin data".utf8).write(to: sentinelURL)
        let credentialService = "\(pluginId).api-key"
        var credentials = [credentialService: "keep credential"]

        let incomingBundleURL = incomingDirectory
            .appendingPathComponent("BoundaryPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incomingBundleURL,
            pluginId: pluginId,
            pluginName: "Boundary Plugin",
            version: "1.0.2",
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion
        )
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            deleteCredentials: { prefix, _ in
                for service in credentials.keys.filter({ $0.hasPrefix(prefix) }) {
                    credentials.removeValue(forKey: service)
                }
            },
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        let manifest = try await service.installFromFile(incomingBundleURL)

        let installedBundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("BoundaryPlugin.bundle", isDirectory: true)
        XCTAssertEqual(manifest.version, "1.0.2")
        XCTAssertEqual(service.installStates[pluginId], .restartRequired)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedBundleURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleBundleURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: additionalStaleBundleURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelURL.path))
        XCTAssertEqual(credentials[credentialService], "keep credential")
        XCTAssertNil(pluginManager.incompatibleExternalBundle(for: pluginId))

        let registeredPlugin = try XCTUnwrap(pluginManager.loadedPlugins.first { $0.id == pluginId })
        XCTAssertEqual(
            URL(fileURLWithPath: registeredPlugin.sourceURL.path).standardizedFileURL,
            URL(fileURLWithPath: installedBundleURL.path).standardizedFileURL
        )
        XCTAssertFalse(registeredPlugin.isRuntimeLoaded)
    }

    @MainActor
    func testRemovingIncompatibleBundleDeletesDataAndKeepsBundledFallbackLoaded() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginIncompatibleRemoval")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginIncompatibleRemovalCache")
        let pluginId = "com.typewhisper.incompatible-removal"
        let enabledKey = "plugin.\(pluginId).enabled"
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
            UserDefaults.standard.removeObject(forKey: enabledKey)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let incompatibleBundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("IncompatiblePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incompatibleBundleURL,
            pluginId: pluginId,
            pluginName: "Incompatible Plugin",
            version: "1.0.0",
            sdkCompatibilityVersion: nil
        )
        try pluginManager.loadPlugin(at: incompatibleBundleURL)
        let incompatibleBundle = try XCTUnwrap(pluginManager.incompatibleExternalBundle(for: pluginId))

        let fallback = LoadedPlugin(
            manifest: PluginManifest(
                id: pluginId,
                name: "Incompatible Plugin",
                version: "1.0.1",
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                principalClass: "RuntimeUpdatePlugin"
            ),
            instance: MockRuntimeUpdatePlugin(),
            bundle: Bundle.main,
            sourceURL: (Bundle.main.builtInPlugInsURL
                ?? URL(fileURLWithPath: "/Applications/TypeWhisper.app/Contents/PlugIns", isDirectory: true))
                .appendingPathComponent("IncompatiblePlugin.bundle", isDirectory: true),
            isEnabled: true
        )
        pluginManager.loadedPlugins = [fallback]

        let pluginDataDirectory = appSupportDirectory
            .appendingPathComponent("PluginData", isDirectory: true)
            .appendingPathComponent(pluginId, isDirectory: true)
        try FileManager.default.createDirectory(at: pluginDataDirectory, withIntermediateDirectories: true)
        try Data("delete plugin data".utf8)
            .write(to: pluginDataDirectory.appendingPathComponent("data-sentinel"))
        UserDefaults.standard.set(true, forKey: enabledKey)
        let credentialService = "\(pluginId).api-key"
        let unrelatedCredentialService = "com.typewhisper.other-plugin.api-key"
        var credentials = [
            credentialService: "delete credential",
            unrelatedCredentialService: "keep unrelated credential",
        ]

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            deleteCredentials: { prefix, _ in
                for service in credentials.keys.filter({ $0.hasPrefix(prefix) }) {
                    credentials.removeValue(forKey: service)
                }
            },
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        try service.removeIncompatibleExternalBundle(incompatibleBundle)

        XCTAssertFalse(FileManager.default.fileExists(atPath: incompatibleBundleURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pluginDataDirectory.path))
        XCTAssertNil(UserDefaults.standard.object(forKey: enabledKey))
        XCTAssertNil(credentials[credentialService])
        XCTAssertEqual(credentials[unrelatedCredentialService], "keep unrelated credential")
        XCTAssertNil(pluginManager.incompatibleExternalBundle(for: pluginId))
        XCTAssertEqual(pluginManager.loadedPlugins.count, 1)
        XCTAssertEqual(pluginManager.loadedPlugins.first?.sourceURL, fallback.sourceURL)
        XCTAssertTrue(pluginManager.loadedPlugins.first?.isRuntimeLoaded == true)
    }

    func testPluginIdentifierAcceptsOnlyReverseDomainNames() {
        for id in ["com.typewhisper.openai", "com.example.my-plugin_2", "io.Example"] {
            XCTAssertTrue(PluginIdentifier.isValid(id), id)
        }
        for id in [
            "", ".", "..", "com", "../..", "../../../Documents", "com.example/../..", "com..example",
            ".com.example", "com.example.", "com.example plugin", "com.exämple", "com.example\n", "com.example\0",
        ] {
            XCTAssertFalse(PluginIdentifier.isValid(id), id.debugDescription)
            XCTAssertNil(PluginIdentifier.dataDirectory(for: id, appSupportDirectory: URL(fileURLWithPath: "/tmp")))
        }
    }

    @MainActor
    func testPluginWithPathAsIdentifierIsNeitherRegisteredNorInstalled() async throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginInvalidIdentifier")
        let incomingDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginInvalidIdentifierIncoming")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginInvalidIdentifierCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(incomingDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        // Without an SDK version the bundle would be listed as incompatible, with a Remove button.
        let droppedBundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("DroppedPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: droppedBundleURL,
            pluginId: "..",
            pluginName: "Dropped Plugin",
            version: "1.0.0",
            sdkCompatibilityVersion: nil
        )
        XCTAssertThrowsError(try pluginManager.loadPlugin(at: droppedBundleURL))
        XCTAssertTrue(pluginManager.incompatibleExternalBundles.isEmpty)
        XCTAssertTrue(pluginManager.loadedPlugins.isEmpty)

        let incomingBundleURL = incomingDirectory.appendingPathComponent("IncomingPlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incomingBundleURL,
            pluginId: "../../Documents",
            pluginName: "Incoming Plugin",
            version: "1.0.0"
        )
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        do {
            _ = try await service.installFromFile(incomingBundleURL)
            XCTFail("Expected the install to be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("invalid plugin identifier"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: pluginManager.pluginsDirectory.appendingPathComponent("IncomingPlugin.bundle").path
        ))
    }

    @MainActor
    func testRemovingPluginKeepsCredentialsOfPluginsNestedBelowItsIdentifier() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginNestedIdentifier")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginNestedIdentifierCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        for (id, name) in [("com.example", "Parent"), ("com.example.nested", "Nested")] {
            let bundleURL = pluginManager.pluginsDirectory.appendingPathComponent("\(name).bundle", isDirectory: true)
            try Self.makePluginBundle(
                at: bundleURL,
                pluginId: id,
                pluginName: name,
                version: "1.0.0",
                sdkCompatibilityVersion: nil
            )
            try pluginManager.loadPlugin(at: bundleURL)
        }

        var deletions: [(prefix: String, kept: [String])] = []
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            deleteCredentials: { deletions.append(($0, $1)) },
            fetchData: { _ in throw URLError(.badServerResponse) }
        )
        try service.removeIncompatibleExternalBundle(
            XCTUnwrap(pluginManager.incompatibleExternalBundle(for: "com.example"))
        )

        XCTAssertEqual(deletions.map(\.prefix), ["com.example."])
        XCTAssertEqual(deletions.map(\.kept), [["com.example.nested."]])
    }

    func testCommandLineToolInstallTreatsQuotesInTheAppPathAsText() throws {
        let directory = try TestSupport.makeTemporaryDirectory(prefix: "CommandLineToolInstall")
        defer { TestSupport.remove(directory) }

        for appFolder in ["Apps", "Bob's Apps", "Say \"hi\" \\ $(touch injected) `x` Ä", "x'; touch injected; echo '"] {
            let target = directory.appendingPathComponent("\(appFolder)/TypeWhisper.app/Contents/MacOS/typewhisper-cli").path
            let link = directory.appendingPathComponent("bin/typewhisper").path
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = CommandLineToolInstallScript.arguments(
                target: target,
                link: link,
                asAdministrator: false
            )
            process.currentDirectoryURL = directory
            try process.run()
            process.waitUntilExit()

            XCTAssertEqual(process.terminationStatus, 0, appFolder)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), target)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["bin"], appFolder)
        }
    }

    @MainActor
    func testRemovingIncompatibleBundleRejectsLocationsOutsideManagedPluginsFolder() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginIncompatiblePathGuard")
        let externalDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginIncompatiblePathGuardExternal")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginIncompatiblePathGuardCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(externalDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let externalBundleURL = externalDirectory
            .appendingPathComponent("ExternalIncompatiblePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: externalBundleURL,
            pluginId: "com.typewhisper.external-incompatible",
            pluginName: "External Incompatible Plugin",
            version: "1.0.0",
            sdkCompatibilityVersion: nil
        )
        try pluginManager.loadPlugin(at: externalBundleURL)
        let incompatibleBundle = try XCTUnwrap(
            pluginManager.incompatibleExternalBundle(for: "com.typewhisper.external-incompatible")
        )

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        XCTAssertThrowsError(try service.removeIncompatibleExternalBundle(incompatibleBundle)) { error in
            guard case IncompatiblePluginBundleRemovalError.invalidBundleLocation = error else {
                return XCTFail("Expected invalid bundle location error, got \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalBundleURL.path))
        XCTAssertEqual(pluginManager.incompatibleExternalBundle(for: incompatibleBundle.pluginId), incompatibleBundle)
    }

    @MainActor
    func testRemovingIncompatibleBundleKeepsDiagnosticWhenBundleDeletionFails() throws {
        let appSupportDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginIncompatibleDeletionFailure")
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginIncompatibleDeletionFailureCache")
        defer {
            TestSupport.remove(appSupportDirectory)
            TestSupport.remove(cacheDirectory)
        }

        let previousPluginManager = PluginManager.shared
        let pluginManager = PluginManager(appSupportDirectory: appSupportDirectory)
        PluginManager.shared = pluginManager
        defer { PluginManager.shared = previousPluginManager }

        let incompatibleBundleURL = pluginManager.pluginsDirectory
            .appendingPathComponent("DeletionFailurePlugin.bundle", isDirectory: true)
        try Self.makePluginBundle(
            at: incompatibleBundleURL,
            pluginId: "com.typewhisper.deletion-failure",
            pluginName: "Deletion Failure Plugin",
            version: "1.0.0",
            sdkCompatibilityVersion: nil
        )
        try pluginManager.loadPlugin(at: incompatibleBundleURL)
        let incompatibleBundle = try XCTUnwrap(
            pluginManager.incompatibleExternalBundle(for: "com.typewhisper.deletion-failure")
        )
        try FileManager.default.removeItem(at: incompatibleBundleURL)

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            fetchData: { _ in throw URLError(.badServerResponse) }
        )

        XCTAssertThrowsError(try service.removeIncompatibleExternalBundle(incompatibleBundle))
        XCTAssertEqual(pluginManager.incompatibleExternalBundle(for: incompatibleBundle.pluginId), incompatibleBundle)
    }

    func testMalformedPluginEntryIsSkippedInsteadOfFailingEntireRegistry() throws {
        // A single bad entry (wrong type on a required field) must not empty
        // the marketplace: the decoder reports the error and keeps the rest.
        let data = Data(
            """
            {
              "schemaVersion": 2,
              "plugins": [
                {
                  "id": 42,
                  "name": "Malformed plugin id",
                  "author": "Test",
                  "description": "Bad entry",
                  "category": "utility",
                  "releases": []
                },
                {
                  "id": "com.typewhisper.ok",
                  "name": "Good Plugin",
                  "author": "TypeWhisper",
                  "description": "Entry without releases",
                  "category": "utility",
                  "size": 10
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.2.3",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(response.plugins.count, 1)
        XCTAssertTrue(plugins.isEmpty)
    }

    func testRegistryPluginSourceDefaultsToOfficialAndDecodesCommunity() throws {
        let data = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.official",
                  "name": "Official Plugin",
                  "author": "TypeWhisper",
                  "description": "Official entry",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/official.zip"
                    }
                  ]
                },
                {
                  "id": "com.community.volcengine",
                  "source": "community",
                  "name": "Community Plugin",
                  "author": "Community Author",
                  "description": "Community entry",
                  "category": "llm",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 12,
                      "downloadURL": "https://github.com/TypeWhisper/typewhisper-mac/releases/download/plugin-community-v1.0.0/CommunityPlugin.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertEqual(plugins.map(\.source), [.official, .community])
    }

    func testCommunityPluginWithExternalDownloadURLDoesNotResolve() throws {
        let data = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.community.external",
                  "source": "community",
                  "name": "External Community Plugin",
                  "author": "Community Author",
                  "description": "Community entry with an external ZIP.",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 12,
                      "downloadURL": "https://github.com/contributor/plugin/releases/download/v1.0.0/Plugin.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertTrue(plugins.isEmpty)
    }

    func testCommunityPluginSourceMetadataWithoutReleasesDoesNotResolve() throws {
        let data = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.community.source-only",
                  "source": "community",
                  "name": "Source Only Community Plugin",
                  "author": "Community Author",
                  "description": "Reviewed source without a published artifact.",
                  "category": "utility"
                }
              ]
            }
            """.utf8
        )

        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        let plugins = response.resolvedPlugins(
            appVersion: "1.4.0",
            sdkCompatibilityVersion: sdkCompatibilityVersion
        )

        XCTAssertTrue(plugins.isEmpty)
    }

    @MainActor
    func testFetchRegistryUsesReleaseChannelSpecificFeedAndWritesLastKnownGoodCache() async throws {
        let suiteName = "PluginRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            TestSupport.remove(cacheDirectory)
        }

        let payload = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.cached",
                  "name": "Cached Plugin",
                  "author": "TypeWhisper",
                  "description": "Cacheable entry",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.3.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/cached.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )

        var requestedURL: URL?
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            cacheDuration: 0,
            userDefaults: defaults,
            infoDictionary: [
                "CFBundleShortVersionString": "1.6.0",
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.releaseCandidate.rawValue,
            ],
            fetchData: { request in
                requestedURL = request.url
                let response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (payload, response)
            }
        )

        await service.fetchRegistry(force: true)

        XCTAssertEqual(requestedURL?.absoluteString, "https://example.com/plugins-community-v1.json")
        XCTAssertEqual(service.fetchState, .loaded)
        XCTAssertEqual(service.registry.map(\.id), ["com.typewhisper.cached"])

        let cachedData = try Data(contentsOf: cacheDirectory.appendingPathComponent("plugins-community-v1.json"))
        let cachedResponse = try JSONDecoder().decode(PluginRegistryResponse.self, from: cachedData)
        XCTAssertEqual(cachedResponse.plugins.map(\.id), ["com.typewhisper.cached"])
    }

    @MainActor
    func testFetchRegistryFallsBackToLastKnownGoodCacheWhenRemoteFetchFails() async throws {
        let suiteName = "PluginRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryCache")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            TestSupport.remove(cacheDirectory)
        }

        let payload = Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "com.typewhisper.cached",
                  "name": "Cached Plugin",
                  "author": "TypeWhisper",
                  "description": "Cacheable entry",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.3.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/cached.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )
        try payload.write(to: cacheDirectory.appendingPathComponent("plugins-community-v1.json"))

        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            cacheDuration: 0,
            userDefaults: defaults,
            infoDictionary: [
                "CFBundleShortVersionString": "1.6.0",
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.daily.rawValue,
            ],
            fetchData: { _ in
                throw URLError(.notConnectedToInternet)
            }
        )

        await service.fetchRegistry(force: true)

        XCTAssertEqual(service.fetchState, .loaded)
        XCTAssertEqual(service.registry.map(\.id), ["com.typewhisper.cached"])
    }

    @MainActor
    func testHostFingerprintChangeForcesRegistryRefreshInsideThrottleWindow() async throws {
        let suiteName = "PluginRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryFingerprint")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            TestSupport.remove(cacheDirectory)
        }

        var requestCount = 0
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            cacheDuration: 0,
            userDefaults: defaults,
            infoDictionary: [
                "CFBundleShortVersionString": "1.4.0",
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.stable.rawValue,
            ],
            fetchData: { request in
                requestCount += 1
                let response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (Self.registryPayload(pluginId: "com.typewhisper.fingerprint"), response)
            }
        )
        let now = Date(timeIntervalSince1970: 2_000)

        let initialFetch = await service.refreshRegistryForHostUpdateIfNeeded(currentFingerprint: "1.4.0+803@stable", now: now)
        let throttledFetch = await service.refreshRegistryForHostUpdateIfNeeded(
            currentFingerprint: "1.4.0+803@stable",
            now: now.addingTimeInterval(60)
        )
        let fingerprintFetch = await service.refreshRegistryForHostUpdateIfNeeded(
            currentFingerprint: "1.4.1+804@stable",
            now: now.addingTimeInterval(120)
        )

        XCTAssertTrue(initialFetch)
        XCTAssertFalse(throttledFetch)
        XCTAssertTrue(fingerprintFetch)
        XCTAssertEqual(requestCount, 2)
    }

    @MainActor
    func testUnchangedHostFingerprintPreservesBackgroundUpdateThrottle() async throws {
        let suiteName = "PluginRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryFingerprintThrottle")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            TestSupport.remove(cacheDirectory)
        }

        var requestCount = 0
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            cacheDuration: 0,
            userDefaults: defaults,
            infoDictionary: [
                "CFBundleShortVersionString": "1.4.0",
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.stable.rawValue,
            ],
            fetchData: { request in
                requestCount += 1
                let response = HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (Self.registryPayload(pluginId: "com.typewhisper.throttle"), response)
            }
        )
        let now = Date(timeIntervalSince1970: 3_000)

        let initialFetch = await service.refreshRegistryForHostUpdateIfNeeded(currentFingerprint: "1.4.0+803@stable", now: now)
        let throttledFetch = await service.refreshRegistryForHostUpdateIfNeeded(
            currentFingerprint: "1.4.0+803@stable",
            now: now.addingTimeInterval(23 * 3600)
        )
        let expiredFetch = await service.refreshRegistryForHostUpdateIfNeeded(
            currentFingerprint: "1.4.0+803@stable",
            now: now.addingTimeInterval(25 * 3600)
        )

        XCTAssertTrue(initialFetch)
        XCTAssertFalse(throttledFetch)
        XCTAssertTrue(expiredFetch)
        XCTAssertEqual(requestCount, 2)
    }

    @MainActor
    func testHostFingerprintRefreshDoesNotAdvanceThrottleWhenOnlyCacheFallbackLoads() async throws {
        let suiteName = "PluginRegistryServiceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = try TestSupport.makeTemporaryDirectory(prefix: "PluginRegistryFingerprintCacheFallback")
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            TestSupport.remove(cacheDirectory)
        }

        try Self.registryPayload(pluginId: "com.typewhisper.cached-fallback")
            .write(to: cacheDirectory.appendingPathComponent("plugins-community-v1.json"))

        var requestCount = 0
        let service = PluginRegistryService(
            registryBaseURL: URL(string: "https://example.com")!,
            cacheDirectory: cacheDirectory,
            cacheDuration: 0,
            userDefaults: defaults,
            infoDictionary: [
                "CFBundleShortVersionString": "1.4.0",
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.stable.rawValue,
            ],
            fetchData: { _ in
                requestCount += 1
                throw URLError(.notConnectedToInternet)
            }
        )
        let now = Date(timeIntervalSince1970: 4_000)

        let fallbackFetch = await service.refreshRegistryForHostUpdateIfNeeded(
            currentFingerprint: "1.4.0+803@stable",
            now: now
        )
        let retryFetch = await service.refreshRegistryForHostUpdateIfNeeded(
            currentFingerprint: "1.4.0+803@stable",
            now: now.addingTimeInterval(60)
        )

        XCTAssertFalse(fallbackFetch)
        XCTAssertFalse(retryFetch)
        XCTAssertEqual(requestCount, 2)
        XCTAssertEqual(service.fetchState, .loaded)
        XCTAssertEqual(service.registry.map(\.id), ["com.typewhisper.cached-fallback"])
    }

    private static func registryPayload(pluginId: String) -> Data {
        Data(
            """
            {
              "schemaVersion": 1,
              "plugins": [
                {
                  "id": "\(pluginId)",
                  "name": "Cached Plugin",
                  "author": "TypeWhisper",
                  "description": "Cacheable entry",
                  "category": "utility",
                  "releases": [
                    {
                      "version": "1.0.0",
                      "minHostVersion": "1.4.0",
                      "sdkCompatibilityVersion": "v1",
                      "size": 10,
                      "downloadURL": "https://example.com/cached.zip"
                    }
                  ]
                }
              ]
            }
            """.utf8
        )
    }

    private static func makeRegistryPlugin(
        id: String,
        source: PluginDistributionSource = .official,
        name: String,
        version: String
    ) -> RegistryPlugin {
        RegistryPlugin(
            id: id,
            source: source,
            name: name,
            version: version,
            minHostVersion: "1.0.0",
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
            minOSVersion: nil,
            supportedArchitectures: nil,
            author: "TypeWhisper",
            description: "Test plugin",
            category: "utility",
            categories: ["utility"],
            size: 10,
            downloadURL: "https://example.com/\(id).zip",
            iconSystemName: nil,
            requiresAPIKey: nil,
            hosting: nil,
            descriptions: nil,
            downloadCount: nil
        )
    }

    /// Two official and two community plugins with explicit and fallback hosting, plus a local memory plugin.
    private static var discoverFilterPlugins: [RegistryPlugin] {
        [
            makeDiscoverFilterPlugin(id: "whisper", categories: ["transcription"], hosting: .local),
            makeDiscoverFilterPlugin(id: "deepgram", categories: ["transcription"], hosting: .cloud),
            makeDiscoverFilterPlugin(id: "community-llm", source: .community, categories: ["llm"]),
            makeDiscoverFilterPlugin(id: "community-tts", source: .community, categories: ["tts"], requiresAPIKey: true),
            makeDiscoverFilterPlugin(id: "memory", categories: ["memory", "utility"], hosting: .local),
        ]
    }

    private static func makeDiscoverFilterPlugin(
        id: String,
        source: PluginDistributionSource = .official,
        categories: [String],
        requiresAPIKey: Bool? = nil,
        hosting: PluginHosting? = nil
    ) -> RegistryPlugin {
        RegistryPlugin(
            id: id,
            source: source,
            name: id,
            version: "1.0.0",
            minHostVersion: "1.0.0",
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
            minOSVersion: nil,
            supportedArchitectures: nil,
            author: "TypeWhisper",
            description: "Test plugin",
            category: categories[0],
            categories: categories,
            size: 10,
            downloadURL: "https://example.com/\(id).zip",
            iconSystemName: nil,
            requiresAPIKey: requiresAPIKey,
            hosting: hosting,
            descriptions: nil,
            downloadCount: nil
        )
    }

    private static func makeLoadedPlugin(
        id: String,
        name: String,
        version: String,
        sourceURL: URL? = nil,
        isEnabled: Bool = true
    ) -> LoadedPlugin {
        LoadedPlugin(
            manifest: PluginManifest(
                id: id,
                name: name,
                version: version,
                sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion,
                principalClass: "RuntimeUpdatePlugin"
            ),
            instance: MockRuntimeUpdatePlugin(),
            bundle: Bundle.main,
            sourceURL: sourceURL ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("\(id).bundle", isDirectory: true),
            isEnabled: isEnabled
        )
    }

    private static func makePluginBundle(
        at bundleURL: URL,
        pluginId: String,
        pluginName: String,
        version: String,
        sdkCompatibilityVersion: String? = PluginSDKCompatibility.currentVersion,
        minHostVersion: String? = nil
    ) throws {
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourcesURL, withIntermediateDirectories: true)

        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": pluginId,
            "CFBundleName": pluginName,
            "CFBundlePackageType": "BNDL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": "1",
        ]
        let infoData = try PropertyListSerialization.data(
            fromPropertyList: infoPlist,
            format: .xml,
            options: 0
        )
        try infoData.write(to: contentsURL.appendingPathComponent("Info.plist"))

        let manifest = PluginManifest(
            id: pluginId,
            name: pluginName,
            version: version,
            minHostVersion: minHostVersion,
            sdkCompatibilityVersion: sdkCompatibilityVersion,
            principalClass: "RuntimeUpdatePlugin"
        )
        try JSONEncoder()
            .encode(manifest)
            .write(to: resourcesURL.appendingPathComponent("manifest.json"))
    }

    private final class MockRuntimeUpdatePlugin: NSObject, TypeWhisperPlugin, @unchecked Sendable {
        static let pluginId = "com.typewhisper.runtime-update"
        static let pluginName = "Runtime Update Plugin"

        required override init() {
            super.init()
        }

        func activate(host: any HostServices) {}
        func deactivate() {}

        @MainActor
        var settingsView: AnyView? {
            AnyView(
                Picker("Model", selection: .constant("muse-voice-transcribe-1.0")) {
                    Text("Muse Voice Transcribe").tag("muse-voice-transcribe-1.0")
                }
            )
        }
    }
}
