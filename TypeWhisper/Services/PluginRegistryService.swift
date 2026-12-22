import CryptoKit
import Foundation
import Security
import TypeWhisperPluginSDK
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "PluginRegistry")

enum PluginDownloadError: LocalizedError {
    case httpStatus(Int)
    case unexpectedContentType(String?)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let statusCode):
            return "Plugin download failed with HTTP \(statusCode)"
        case .unexpectedContentType(let mimeType):
            if let mimeType, !mimeType.isEmpty {
                return "Plugin download returned \(mimeType) instead of a ZIP archive"
            }
            return "Plugin download did not return a ZIP archive"
        }
    }
}

enum IncompatiblePluginBundleRemovalError: LocalizedError {
    case bundleNoLongerRegistered
    case invalidBundleLocation

    var errorDescription: String? {
        switch self {
        case .bundleNoLongerRegistered:
            return String(localized: "This incompatible plugin bundle is no longer registered.")
        case .invalidBundleLocation:
            return String(localized: "The incompatible plugin bundle is outside the managed Plugins folder and cannot be removed.")
        }
    }
}

// MARK: - Plugin Category

enum PluginCategory: String, CaseIterable {
    case transcription
    case tts
    case llm
    case postProcessor = "post-processor"
    case fileAutomation = "file-automation"
    case action
    case memory
    case utility

    var displayName: String {
        switch self {
        case .transcription: String(localized: "Transcription Engines")
        case .tts: String(localized: "Text-to-Speech")
        case .llm: String(localized: "LLM Providers")
        case .postProcessor: String(localized: "Post-Processors")
        case .fileAutomation: String(localized: "File Automations")
        case .action: String(localized: "Actions")
        case .memory: String(localized: "Memory")
        case .utility: String(localized: "Utilities")
        }
    }

    var iconSystemName: String {
        switch self {
        case .transcription: "waveform"
        case .tts: "speaker.wave.2.fill"
        case .llm: "brain"
        case .postProcessor: "arrow.triangle.2.circlepath"
        case .fileAutomation: "folder.badge.gearshape"
        case .action: "bolt.fill"
        case .memory: "brain.head.profile"
        case .utility: "wrench"
        }
    }

    var sortOrder: Int {
        switch self {
        case .transcription: 0
        case .tts: 1
        case .llm: 2
        case .postProcessor: 3
        case .fileAutomation: 4
        case .action: 5
        case .memory: 6
        case .utility: 7
        }
    }
}

// MARK: - Registry Models

enum PluginDistributionSource: String, Codable, Equatable {
    case official
    case community
}

struct RegistryPlugin: Codable, Identifiable {
    let id: String
    let source: PluginDistributionSource
    let name: String
    let version: String
    let minHostVersion: String
    let sdkCompatibilityVersion: String?
    let minOSVersion: String?
    let supportedArchitectures: [String]?
    let author: String
    let description: String
    let category: String
    let categories: [String]
    let capabilities: [String]
    let size: Int64
    let downloadURL: String
    let iconSystemName: String?
    let requiresAPIKey: Bool?
    let hosting: PluginHosting?
    /// The raw `locality` value the catalog publishes; unknown values resolve to nil.
    let locality: String?
    let descriptions: [String: String]?
    let downloadCount: Int?
    let detailsURL: String?
    let homepageURL: String?
    let iconURL: String?
    let iconDarkURL: String?
    /// True for a plugin that only Premium can download; the account server hands out its archive.
    let requiresPremium: Bool?
    /// The SHA-256 of the release archive, lowercase hex. Checked before install when present.
    let sha256: String?

    var isPremiumOnly: Bool { requiresPremium == true }

    var resolvedLocality: PluginLocality? {
        locality.flatMap { PluginLocality(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var localizedDescription: String {
        let language = preferredAppLanguageCode()
        let baseLanguage = Locale(identifier: language).language.languageCode?.identifier ?? language
        return descriptions?[language] ?? descriptions?[baseLanguage] ?? description
    }

    var isCompatibleWithCurrentEnvironment: Bool {
        PluginCompatibility.isCompatible(
            minOSVersion: minOSVersion,
            supportedArchitectures: supportedArchitectures
        )
    }

    var resolvedHosting: PluginHosting {
        hosting ?? PluginHosting.fallback(requiresAPIKey: requiresAPIKey)
    }

    func supportsCapability(_ capability: PluginCapability) -> Bool {
        capabilities.contains(capability.rawValue)
    }

    init(
        id: String,
        source: PluginDistributionSource,
        name: String,
        version: String,
        minHostVersion: String,
        sdkCompatibilityVersion: String?,
        minOSVersion: String?,
        supportedArchitectures: [String]?,
        author: String,
        description: String,
        category: String,
        categories: [String],
        capabilities: [String] = [],
        size: Int64,
        downloadURL: String,
        iconSystemName: String?,
        requiresAPIKey: Bool?,
        hosting: PluginHosting?,
        descriptions: [String: String]?,
        downloadCount: Int?,
        detailsURL: String? = nil,
        homepageURL: String? = nil,
        iconURL: String? = nil,
        iconDarkURL: String? = nil,
        locality: String? = nil,
        requiresPremium: Bool? = nil,
        sha256: String? = nil
    ) {
        self.id = id
        self.source = source
        self.name = name
        self.version = version
        self.minHostVersion = minHostVersion
        self.sdkCompatibilityVersion = sdkCompatibilityVersion
        self.minOSVersion = minOSVersion
        self.supportedArchitectures = supportedArchitectures
        self.author = author
        self.description = description
        self.category = category
        self.categories = categories
        self.capabilities = capabilities
        self.size = size
        self.downloadURL = downloadURL
        self.iconSystemName = iconSystemName
        self.requiresAPIKey = requiresAPIKey
        self.hosting = hosting
        self.locality = locality
        self.descriptions = descriptions
        self.downloadCount = downloadCount
        self.detailsURL = detailsURL
        self.homepageURL = homepageURL
        self.iconURL = iconURL
        self.iconDarkURL = iconDarkURL
        self.requiresPremium = requiresPremium
        self.sha256 = sha256
    }
}

struct RegistryPluginRelease: Decodable, Equatable {
    let version: String
    let minHostVersion: String
    let sdkCompatibilityVersion: String?
    let minOSVersion: String?
    let supportedArchitectures: [String]?
    let capabilities: [String]?
    let size: Int64
    let downloadURL: String
    let publishedAt: String?
    let downloadCount: Int?
    /// The SHA-256 of the archive, lowercase hex.
    let sha256: String?

    /// The checksum when it is 64 hex digits, lowercased; nil otherwise.
    var normalizedSHA256: String? {
        PluginArchiveIntegrity.normalizedSHA256(sha256)
    }

    func isCompatible(
        withAppVersion appVersion: String,
        sdkCompatibilityVersion: String,
        currentOSVersion: OperatingSystemVersion,
        architecture: String
    ) -> Bool {
        PluginRegistryService.compareVersions(minHostVersion, appVersion) != .orderedDescending
            && (self.sdkCompatibilityVersion == sdkCompatibilityVersion
                || (sdkCompatibilityVersion == PluginSDKCompatibility.currentVersion
                    && self.sdkCompatibilityVersion == PluginSDKCompatibility.modelImportVersion))
            && PluginCompatibility.isCompatible(
                minOSVersion: minOSVersion,
                supportedArchitectures: supportedArchitectures,
                currentOSVersion: currentOSVersion,
                architecture: architecture
            )
    }

    func isTrusted(for source: PluginDistributionSource, requiresPremium: Bool = false) -> Bool {
        // A checksum that is not a SHA-256 could not be checked, so the release is left out.
        if sha256 != nil, normalizedSHA256 == nil { return false }
        if requiresPremium {
            // Only an official release from an HTTPS server, with a checksum to check it against.
            guard source == .official,
                  normalizedSHA256 != nil,
                  let components = URLComponents(string: downloadURL),
                  components.scheme?.lowercased() == "https",
                  components.host != nil else {
                return false
            }
            return true
        }
        return PluginRegistryService.isTrustedRegistryDownloadURL(downloadURL, source: source)
    }
}

struct RegistryPluginEntry: Decodable {
    let id: String
    let source: PluginDistributionSource
    let name: String
    let author: String
    let description: String
    let category: String
    let categories: [String]
    let capabilities: [String]
    let iconSystemName: String?
    let requiresAPIKey: Bool?
    let hosting: PluginHosting?
    let locality: String?
    let descriptions: [String: String]?
    let downloadCount: Int?
    let detailsURL: String?
    let homepageURL: String?
    let iconURL: String?
    let iconDarkURL: String?
    let requiresPremium: Bool
    let releases: [RegistryPluginRelease]

    private enum CodingKeys: String, CodingKey {
        case id
        case source
        case name
        case author
        case description
        case category
        case categories
        case capabilities
        case iconSystemName
        case requiresAPIKey
        case hosting
        case locality
        case descriptions
        case downloadCount
        case detailsURL
        case homepageURL
        case iconURL
        case iconDarkURL
        case requiresPremium
        case releases
        case version
        case minHostVersion
        case sdkCompatibilityVersion
        case minOSVersion
        case supportedArchitectures
        case size
        case downloadURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(String.self, forKey: .id)
        source = try container.decodeIfPresent(PluginDistributionSource.self, forKey: .source) ?? .official
        name = try container.decode(String.self, forKey: .name)
        author = try container.decode(String.self, forKey: .author)
        description = try container.decode(String.self, forKey: .description)
        let primaryCategory = try container.decodeIfPresent(String.self, forKey: .category)
        categories = PluginManifest.normalizedCategoryIdentifiers(
            primary: primaryCategory,
            categories: try container.decodeIfPresent([String].self, forKey: .categories)
        )
        category = categories.first ?? PluginCategory.utility.rawValue
        capabilities = PluginManifest.normalizedCapabilityIdentifiers(
            try container.decodeIfPresent([String].self, forKey: .capabilities)
        )
        iconSystemName = try container.decodeIfPresent(String.self, forKey: .iconSystemName)
        requiresAPIKey = try container.decodeIfPresent(Bool.self, forKey: .requiresAPIKey)
        hosting = try container.decodeIfPresent(PluginHosting.self, forKey: .hosting)
        locality = try? container.decodeIfPresent(String.self, forKey: .locality)
        descriptions = try container.decodeIfPresent([String: String].self, forKey: .descriptions)
        downloadCount = try container.decodeIfPresent(Int.self, forKey: .downloadCount)
        detailsURL = Self.validHTTPURLString(from: try? container.decodeIfPresent(String.self, forKey: .detailsURL))
        homepageURL = Self.validHTTPURLString(from: try? container.decodeIfPresent(String.self, forKey: .homepageURL))
        iconURL = Self.validHTTPSURLString(from: try? container.decodeIfPresent(String.self, forKey: .iconURL))
        iconDarkURL = Self.validHTTPSURLString(from: try? container.decodeIfPresent(String.self, forKey: .iconDarkURL))
        requiresPremium = (try? container.decodeIfPresent(Bool.self, forKey: .requiresPremium)) == true

        let decodedReleases = try container.decodeIfPresent([RegistryPluginRelease].self, forKey: .releases) ?? []
        releases = decodedReleases
    }

    private static func validHTTPURLString(from value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              let components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              components.host != nil else {
            return nil
        }
        return value
    }

    private static func validHTTPSURLString(from value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty,
              let components = URLComponents(string: value),
              components.scheme?.lowercased() == "https",
              components.host != nil else {
            return nil
        }
        return value
    }

    func resolvedPlugin(
        appVersion: String,
        sdkCompatibilityVersion: String,
        currentOSVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        architecture: String = RuntimeArchitecture.current
    ) -> RegistryPlugin? {
        let compatibleRelease = releases
            .filter {
                $0.isCompatible(
                    withAppVersion: appVersion,
                    sdkCompatibilityVersion: sdkCompatibilityVersion,
                    currentOSVersion: currentOSVersion,
                    architecture: architecture
                )
                && $0.isTrusted(for: source, requiresPremium: requiresPremium)
            }
            .max { first, second in
                PluginRegistryService.compareVersions(first.version, second.version) == .orderedAscending
            }

        guard let compatibleRelease else { return nil }

        return RegistryPlugin(
            id: id,
            source: source,
            name: name,
            version: compatibleRelease.version,
            minHostVersion: compatibleRelease.minHostVersion,
            sdkCompatibilityVersion: compatibleRelease.sdkCompatibilityVersion,
            minOSVersion: compatibleRelease.minOSVersion,
            supportedArchitectures: compatibleRelease.supportedArchitectures,
            author: author,
            description: description,
            category: category,
            categories: categories,
            capabilities: compatibleRelease.capabilities.map {
                PluginManifest.normalizedCapabilityIdentifiers($0)
            } ?? capabilities,
            size: compatibleRelease.size,
            downloadURL: compatibleRelease.downloadURL,
            iconSystemName: iconSystemName,
            requiresAPIKey: requiresAPIKey,
            hosting: hosting,
            descriptions: descriptions,
            downloadCount: compatibleRelease.downloadCount ?? downloadCount,
            detailsURL: detailsURL,
            homepageURL: homepageURL,
            iconURL: iconURL,
            iconDarkURL: iconDarkURL,
            locality: locality,
            requiresPremium: requiresPremium ? true : nil,
            sha256: compatibleRelease.normalizedSHA256
        )
    }
}

struct PluginRegistryResponse: Decodable {
    let schemaVersion: Int
    let plugins: [RegistryPluginEntry]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case plugins
    }

    init(schemaVersion: Int, plugins: [RegistryPluginEntry]) {
        self.schemaVersion = schemaVersion
        self.plugins = plugins
    }

    /// Decodes the registry tolerantly: a single malformed plugin entry is
    /// logged and skipped instead of aborting the entire fetch. Without this,
    /// one bad entry in a published registry feed would empty the marketplace
    /// for every installed app until a fix is deployed (release review K4).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)

        var pluginsContainer = try container.nestedUnkeyedContainer(forKey: .plugins)
        var collected: [RegistryPluginEntry] = []
        if let count = pluginsContainer.count {
            collected.reserveCapacity(count)
        }

        var index = 0
        while !pluginsContainer.isAtEnd {
            do {
                let entry = try pluginsContainer.decode(RegistryPluginEntry.self)
                collected.append(entry)
            } catch {
                // Advance past the malformed element so decoding can continue.
                // JSONDecoder advances the cursor on a thrown decode, but we
                // defend against that assumption with an explicit skip decode.
                _ = try? pluginsContainer.decode(AnyDecodableSkip.self)
                logger.error("Skipping malformed plugin entry at index \(index): \(error.localizedDescription)")
            }
            index += 1
        }

        self.plugins = collected
    }

    func resolvedPlugins(
        appVersion: String,
        sdkCompatibilityVersion: String,
        currentOSVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
        architecture: String = RuntimeArchitecture.current
    ) -> [RegistryPlugin] {
        plugins.compactMap {
            $0.resolvedPlugin(
                appVersion: appVersion,
                sdkCompatibilityVersion: sdkCompatibilityVersion,
                currentOSVersion: currentOSVersion,
                architecture: architecture
            )
        }
    }
}

/// Placeholder used to skip a malformed element in an unkeyed container.
private struct AnyDecodableSkip: Decodable {
    init(from decoder: Decoder) throws {
        _ = try? decoder.singleValueContainer()
    }
}

enum PluginInstallInfo {
    case notInstalled
    case installed(version: String)
    case updateAvailable(installed: String, available: String)
    case bundled
}

// MARK: - Plugin Registry Service

@MainActor
final class PluginRegistryService: ObservableObject {
    nonisolated(unsafe) static var shared: PluginRegistryService!

    enum RegistryFeed: String, Equatable {
        case communityV1 = "plugins-community-v1.json"

        var pathComponent: String { rawValue }
    }

    @Published var registry: [RegistryPlugin] = []
    @Published var fetchState: FetchState = .idle
    @Published var installStates: [String: InstallState] = [:] {
        didSet { announceInstallOutcomes(previous: oldValue) }
    }
    /// Speaks install errors and restart notices for VoiceOver. Installs keep running
    /// after the Settings page that started them goes away, so the service announces
    /// them rather than the page. Set by the service container.
    var accessibilityAnnouncementService: AccessibilityAnnouncementService?
    @Published var availableUpdatesCount: Int = 0
    @Published private(set) var bulkUpdateProgress: BulkUpdateProgress?

    private var lastFetchDate: Date?
    private var activeInstallPluginIDs: Set<String> = []
    private let registryBaseURL: URL
    private let cacheDuration: TimeInterval
    private let userDefaults: UserDefaults
    private let infoDictionary: [String: Any]?
    private let fetchData: (URLRequest) async throws -> (Data, URLResponse)
    /// Deletes the Keychain items below a prefix, except those below one of the kept prefixes.
    private let deleteCredentials: (_ prefix: String, _ keepingPrefixes: [String]) throws -> Void
    private let cacheDirectory: URL
    private static let lastUpdateCheckKey = "pluginRegistryLastUpdateCheck"
    private static let lastHostFingerprintCheckKey = "pluginRegistryLastHostFingerprintCheck"

    enum FetchState: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    enum InstallState: Equatable {
        case downloading(Double)
        case extracting
        case restartRequired
        case error(String)

        var isInProgress: Bool {
            switch self {
            case .downloading, .extracting:
                return true
            case .restartRequired, .error:
                return false
            }
        }

        var requiresRestart: Bool {
            if case .restartRequired = self {
                return true
            }
            return false
        }
    }

    struct BulkUpdateProgress: Equatable {
        let completed: Int
        let total: Int
    }

    struct BulkUpdateFailure: Equatable {
        let pluginId: String
        let pluginName: String
    }

    struct BulkUpdateResult: Equatable {
        let attemptedPluginIDs: [String]
        let failures: [BulkUpdateFailure]

        var shouldRelaunch: Bool {
            !attemptedPluginIDs.isEmpty && failures.isEmpty
        }

        static let empty = BulkUpdateResult(attemptedPluginIDs: [], failures: [])
    }

    var isBulkUpdating: Bool {
        bulkUpdateProgress != nil
    }

    var hasInstallInProgress: Bool {
        installStates.values.contains(where: \.isInProgress)
    }

    // MARK: - Version Comparison

    nonisolated static func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        let partsA = a.split(separator: ".").compactMap { Int($0) }
        let partsB = b.split(separator: ".").compactMap { Int($0) }
        let count = max(partsA.count, partsB.count)
        for i in 0..<count {
            let va = i < partsA.count ? partsA[i] : 0
            let vb = i < partsB.count ? partsB[i] : 0
            if va < vb { return .orderedAscending }
            if va > vb { return .orderedDescending }
        }
        return .orderedSame
    }

    /// Debug builds read the catalog from `debug.pluginRegistryBaseURL` when it is set, for
    /// trying catalog entries before they are published.
    static var debugRegistryBaseURL: URL? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "debug.pluginRegistryBaseURL").flatMap(URL.init(string:))
        #else
        nil
        #endif
    }

    nonisolated static func isTrustedRegistryDownloadURL(
        _ downloadURL: String,
        source: PluginDistributionSource
    ) -> Bool {
        guard source == .community else { return true }
        guard let components = URLComponents(string: downloadURL),
              components.scheme == "https",
              components.host?.lowercased() == "github.com"
        else {
            return false
        }

        return components.path.hasPrefix(
            "/TypeWhisper/typewhisper-mac/releases/download/"
        )
    }

    init(
        registryBaseURL: URL = URL(string: "https://typewhisper.github.io/typewhisper-mac")!,
        cacheDirectory: URL = AppConstants.appSupportDirectory.appendingPathComponent("MarketplaceCache", isDirectory: true),
        cacheDuration: TimeInterval = 300,
        userDefaults: UserDefaults = .standard,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        deleteCredentials: @escaping (_ prefix: String, _ keepingPrefixes: [String]) throws -> Void = {
            try KeychainService.deleteAll(withServicePrefix: $0, keepingServicePrefixes: $1)
        },
        fetchData: @escaping (URLRequest) async throws -> (Data, URLResponse) = { request in
            try await URLSession.shared.data(for: request)
        }
    ) {
        self.registryBaseURL = registryBaseURL
        self.cacheDirectory = cacheDirectory
        self.cacheDuration = cacheDuration
        self.userDefaults = userDefaults
        self.infoDictionary = infoDictionary
        self.deleteCredentials = deleteCredentials
        self.fetchData = fetchData

        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    /// Announces each install that newly ended with an error or needs a restart.
    private func announceInstallOutcomes(previous: [String: InstallState]) {
        guard let accessibilityAnnouncementService else { return }
        // Named, so two plugins failing alike are both heard and each says which one failed.
        func displayName(of pluginId: String) -> String {
            registry.first { $0.id == pluginId }?.name
                ?? PluginManager.shared?.loadedPlugins.first { $0.manifest.id == pluginId }?.manifest.name
                ?? pluginId
        }
        for (pluginId, state) in installStates.sorted(by: { $0.key < $1.key }) where previous[pluginId] != state {
            switch state {
            case .error(let message):
                accessibilityAnnouncementService.announceError("\(displayName(of: pluginId)): \(message)")
            case .restartRequired:
                // Update All restarts TypeWhisper itself once every update is in.
                guard !isBulkUpdating else { continue }
                let name = displayName(of: pluginId)
                accessibilityAnnouncementService.announce(String(localized: "Choose Restart Now to finish updating \(name)."))
            case .downloading, .extracting:
                break
            }
        }
    }

    // MARK: - Fetch Registry

    @discardableResult
    func fetchRegistry(force: Bool = false) async -> Bool {
        #if APPSTORE
        registry = AppStorePluginCatalog.registryPlugins()
        fetchState = .loaded
        updateAvailableUpdatesCount()
        return true
        #endif
        #if DEBUG
        if AppConstants.isScreenshotAutomation, !registry.isEmpty {
            fetchState = .loaded
            return true
        }
        #endif

        if !force,
           let lastFetch = lastFetchDate,
           Date().timeIntervalSince(lastFetch) < cacheDuration,
           !registry.isEmpty {
            return true
        }

        fetchState = .loading
        let feed = RegistryFeed.communityV1
        let registryURL = registryBaseURL.appendingPathComponent(feed.pathComponent)

        do {
            var request = URLRequest(url: registryURL)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, _) = try await fetchData(request)

            try applyRegistryData(data, feed: feed, markFetchDate: true)
            try cacheRegistryData(data, feed: feed)
            logger.info("Fetched \(self.registry.count) plugin(s) from registry feed \(feed.rawValue, privacy: .public)")
            return true
        } catch {
            do {
                let cachedData = try Data(contentsOf: cacheURL(for: feed))
                try applyRegistryData(cachedData, feed: feed, markFetchDate: false)
                logger.warning(
                    "Using cached plugin registry feed \(feed.rawValue, privacy: .public) after fetch failure: \(error.localizedDescription, privacy: .public)"
                )
                return false
            } catch {
                fetchState = .error(error.localizedDescription)
                logger.error("Failed to fetch registry: \(error.localizedDescription)")
                return false
            }
        }
    }

    // MARK: - Background Update Check

    /// Check for plugin updates on app launch (at most once per 24h), and force
    /// one refresh after each host app update so bundled registry gates are not
    /// hidden behind the previous build's throttle window.
    func checkForUpdatesInBackground() {
        Task {
            await refreshRegistryForHostUpdateIfNeeded()
        }
    }

    @discardableResult
    func refreshRegistryForHostUpdateIfNeeded(
        currentFingerprint: String = AppConstants.currentReleaseFingerprint,
        now: Date = Date()
    ) async -> Bool {
        let lastCheck = userDefaults.double(forKey: Self.lastUpdateCheckKey)
        let hoursSinceLastCheck = (now.timeIntervalSince1970 - lastCheck) / 3600
        let lastFingerprint = userDefaults.string(forKey: Self.lastHostFingerprintCheckKey)
        let hostChanged = lastFingerprint != currentFingerprint

        guard hostChanged || hoursSinceLastCheck >= 24 || lastCheck == 0 else {
            return false
        }

        lastFetchDate = nil
        let refreshSucceeded = await fetchRegistry(force: true)
        guard refreshSucceeded else {
            return false
        }
        userDefaults.set(now.timeIntervalSince1970, forKey: Self.lastUpdateCheckKey)
        userDefaults.set(currentFingerprint, forKey: Self.lastHostFingerprintCheckKey)
        return true
    }

    static func canReplaceIncompatibleExternalBundle(
        registryPlugin: RegistryPlugin?,
        installInfo: PluginInstallInfo,
        installState: InstallState?,
        externalNotice: ExternalBundleNotice?
    ) -> Bool {
        guard registryPlugin != nil,
              installState == nil,
              externalNotice?.requiresConfirmation == true else {
            return false
        }

        switch installInfo {
        case .installed, .bundled:
            return true
        case .notInstalled, .updateAvailable:
            return false
        }
    }

    // MARK: - Premium-only plugins

    /// How the app downloads plugins that only Premium can download.
    struct PremiumPluginDownloads {
        /// Whether this Mac may download them: with a commercial license or an
        /// account session with Premium.
        var hasAccess: @MainActor () -> Bool
        /// The request for `url` with the account session or the license; nil without
        /// either or for any other server than the account server.
        var authorizedRequest: @MainActor (URL) -> URLRequest?
    }

    /// Nil leaves Premium-only plugins uninstallable.
    var premiumPluginDownloads: PremiumPluginDownloads?

    /// Whether Premium-only plugins can be installed and updated on this Mac.
    var canDownloadPremiumPlugins: Bool {
        premiumPluginDownloads?.hasAccess() == true
    }

    func updateAvailableUpdatesCount() {
        availableUpdatesCount = availableUpdatePlugins().count
    }

    func availableUpdatePlugins() -> [RegistryPlugin] {
        guard let pluginManager = PluginManager.shared else { return [] }

        return registry
            .filter { plugin in
                guard pluginManager.externalBundleNotice(
                    for: plugin.id,
                    registryPlugin: plugin
                )?.requiresConfirmation != true else {
                    return false
                }

                if case .updateAvailable = installInfo(for: plugin.id) {
                    return Self.installRefusal(for: plugin) == nil
                        && (!plugin.isPremiumOnly || canDownloadPremiumPlugins)
                }
                return false
            }
            .sorted { lhs, rhs in
                lhs.name.localizedCompare(rhs.name) == .orderedAscending
            }
    }

    func updateAllAvailablePlugins() async -> BulkUpdateResult {
        await updateAllAvailablePlugins { [weak self] plugin in
            guard let self else { return false }
            return await self.downloadAndInstall(plugin)
        }
    }

    func updateAllAvailablePlugins(
        using install: (RegistryPlugin) async -> Bool
    ) async -> BulkUpdateResult {
        guard !isBulkUpdating, !hasInstallInProgress else { return .empty }

        let plugins = availableUpdatePlugins()
        guard !plugins.isEmpty else { return .empty }

        bulkUpdateProgress = BulkUpdateProgress(completed: 0, total: plugins.count)
        defer { bulkUpdateProgress = nil }

        var attemptedPluginIDs: [String] = []
        var failures: [BulkUpdateFailure] = []

        for (index, plugin) in plugins.enumerated() {
            attemptedPluginIDs.append(plugin.id)
            if !(await install(plugin)) {
                failures.append(BulkUpdateFailure(pluginId: plugin.id, pluginName: plugin.name))
            }
            bulkUpdateProgress = BulkUpdateProgress(completed: index + 1, total: plugins.count)
        }

        return BulkUpdateResult(
            attemptedPluginIDs: attemptedPluginIDs,
            failures: failures
        )
    }

    /// Why the managed settings refuse installing or updating this plugin, judged by its catalog
    /// entry. The loaded manifest is judged again when the plugin loads.
    static func installRefusal(
        for plugin: RegistryPlugin,
        policy: ManagedProviderPolicy? = PluginManager.shared?.providerPolicy
    ) -> String? {
        guard let policy else { return nil }
        #if !APPSTORE
        // The App Store edition installs its built-in plugins without downloading.
        if let refusal = policy.pluginDownloadRefusal {
            return refusal
        }
        #endif
        return policy.packageRefusal(pluginId: plugin.id, locality: plugin.resolvedLocality, categories: plugin.categories)
    }

    // MARK: - Install Info

    func installInfo(for pluginId: String) -> PluginInstallInfo {
        guard let loaded = PluginManager.shared.loadedPlugins.first(where: { $0.manifest.id == pluginId }) else {
            return .notInstalled
        }

        if loaded.isBundled {
            return .bundled
        }

        guard let registryPlugin = registry.first(where: { $0.id == pluginId }) else {
            return .installed(version: loaded.manifest.version)
        }

        if Self.compareVersions(registryPlugin.version, loaded.manifest.version) == .orderedDescending {
            return .updateAvailable(installed: loaded.manifest.version, available: registryPlugin.version)
        }

        return .installed(version: loaded.manifest.version)
    }

    // MARK: - Download & Install

    @discardableResult
    func downloadAndInstall(_ plugin: RegistryPlugin) async -> Bool {
        // Refused before any byte is downloaded, for Marketplace installs, updates, backups and setup.
        if let refusal = Self.installRefusal(for: plugin) {
            installStates[plugin.id] = .error(refusal)
            return false
        }
        #if APPSTORE
        return installBundledPlugin(plugin)
        #endif
        guard plugin.isCompatibleWithCurrentEnvironment else {
            installStates[plugin.id] = .error("Plugin is not compatible with this Mac")
            return false
        }

        guard let url = URL(string: plugin.downloadURL) else {
            installStates[plugin.id] = .error("Invalid download URL")
            return false
        }

        var request = URLRequest(url: url)
        if plugin.isPremiumOnly {
            guard canDownloadPremiumPlugins,
                  let authorized = premiumPluginDownloads?.authorizedRequest(url) else {
                installStates[plugin.id] = .error(PremiumPluginDownloadText.needsPremium)
                return false
            }
            request = authorized
        }

        guard activeInstallPluginIDs.insert(plugin.id).inserted else {
            logger.warning("Skipping duplicate install request for \(plugin.id)")
            return false
        }
        defer { activeInstallPluginIDs.remove(plugin.id) }

        installStates[plugin.id] = .downloading(0)

        do {
            let delegate = DownloadProgressDelegate { [weak self] progress in
                Task { @MainActor in
                    self?.installStates[plugin.id] = .downloading(progress)
                }
            }
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let (tempURL, response) = try await session.download(for: request)
            if plugin.isPremiumOnly,
               let status = (response as? HTTPURLResponse)?.statusCode,
               status == 401 || status == 403 {
                try? FileManager.default.removeItem(at: tempURL)
                installStates[plugin.id] = .error(PremiumPluginDownloadText.refused(status: status))
                return false
            }
            try Self.validateDownloadedArchiveResponse(response)
            if let expected = plugin.sha256 {
                try PluginArchiveIntegrity.verifySHA256(of: tempURL, expected: expected)
            } else if plugin.isPremiumOnly {
                throw PluginArchiveIntegrityError.checksumMissing
            }

            installStates[plugin.id] = .extracting

            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let zipPath = tempDir.appendingPathComponent("plugin.zip")
            try FileManager.default.moveItem(at: tempURL, to: zipPath)

            let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-xk", zipPath.path, extractDir.path]
            try process.run()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                installStates[plugin.id] = .error("Failed to extract ZIP")
                return false
            }

            // Find .bundle in extracted directory
            let extracted = try FileManager.default.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil)
            guard let bundleURL = extracted.first(where: { $0.pathExtension == "bundle" }) else {
                installStates[plugin.id] = .error("No .bundle found in ZIP")
                return false
            }
            // TypeWhisper's own plugins must come signed by its team; Premium-only ones are always official.
            if plugin.source == .official {
                try PluginArchiveIntegrity.verifySignature(
                    of: bundleURL,
                    teamIdentifier: PluginArchiveIntegrity.officialTeamIdentifier
                )
            }

            // Judged again: the managed settings may have changed while the archive downloaded.
            if let refusal = Self.installRefusal(for: plugin) {
                installStates[plugin.id] = .error(refusal)
                return false
            }

            let installResult = try installBundle(
                at: bundleURL,
                expectedPluginId: plugin.id,
                copyBundle: false
            )

            if installResult.requiresRestart {
                installStates[plugin.id] = .restartRequired
            } else {
                installStates.removeValue(forKey: plugin.id)
            }
            lastFetchDate = nil // invalidate cache so installInfo refreshes
            updateAvailableUpdatesCount()
            logger.info("Installed plugin \(plugin.id) v\(plugin.version)")
            return true
        } catch {
            installStates[plugin.id] = .error(error.localizedDescription)
            logger.error("Failed to install \(plugin.id): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Uninstall

    func uninstallPlugin(_ pluginId: String, deleteData: Bool = false) throws {
        guard let plugin = PluginManager.shared.loadedPlugins.first(where: { $0.manifest.id == pluginId }) else { return }
        // Disabled plugins keep their mapped code behind an unloaded placeholder.
        let codeIsLoaded = plugin.isRuntimeLoaded || plugin.bundle.isLoaded

        PluginManager.shared.unloadPlugin(pluginId)
        PluginManager.shared.clearIncompatibleExternalBundle(pluginId)
        #if APPSTORE
        _ = codeIsLoaded
        AppStorePluginCatalog.setInstalled(false, pluginId: pluginId)
        #else
        PluginManager.shared.removeUninstalledBundle(at: plugin.sourceURL, codeIsLoaded: codeIsLoaded)
        #endif

        let keychainError = clearPluginPersistence(
            pluginId,
            appSupportDirectory: AppConstants.appSupportDirectory,
            deleteData: deleteData
        )
        updateAvailableUpdatesCount()
        logger.info("Uninstalled plugin: \(pluginId)")

        if let error = keychainError {
            throw error
        }
    }

    func removeIncompatibleExternalBundle(_ bundle: IncompatibleExternalBundle) throws {
        let pluginManager = PluginManager.shared!
        guard pluginManager.incompatibleExternalBundle(for: bundle.pluginId) == bundle else {
            throw IncompatiblePluginBundleRemovalError.bundleNoLongerRegistered
        }

        let pluginsDirectory = pluginManager.pluginsDirectory.standardizedFileURL
        let bundleURL = bundle.bundleURL.standardizedFileURL
        guard bundleURL.pathExtension == "bundle",
              bundleURL.deletingLastPathComponent() == pluginsDirectory else {
            throw IncompatiblePluginBundleRemovalError.invalidBundleLocation
        }

        logger.info("Removing incompatible external plugin bundle at \(bundleURL.path, privacy: .public)")
        try FileManager.default.removeItem(at: bundleURL)
        pluginManager.clearIncompatibleExternalBundle(bundle.pluginId)

        let keychainError = clearPluginPersistence(
            bundle.pluginId,
            appSupportDirectory: pluginsDirectory.deletingLastPathComponent(),
            deleteData: true
        )
        logger.info("Removed incompatible external plugin bundle: \(bundle.pluginId)")

        if let error = keychainError {
            throw error
        }
    }

    private func clearPluginPersistence(
        _ pluginId: String,
        appSupportDirectory: URL,
        deleteData: Bool
    ) -> Error? {
        var keychainError: Error?
        if deleteData,
           let dataDir = PluginIdentifier.dataDirectory(for: pluginId, appSupportDirectory: appSupportDirectory) {
            try? FileManager.default.removeItem(at: dataDir)
            do {
                try deleteCredentials("\(pluginId).", credentialPrefixesOfPlugins(nestedBelow: pluginId))
            } catch {
                logger.error("Keychain cleanup failed for \(pluginId): \(error.localizedDescription)")
                keychainError = error
            }
        }

        userDefaults.removeObject(forKey: "plugin.\(pluginId).enabled")
        return keychainError
    }

    /// Keychain items are named `<plugin ID>.<key>`, so the items of `com.example.plugin` also start
    /// with the prefix of a plugin called `com.example`. Removing the one must keep the other's.
    private func credentialPrefixesOfPlugins(nestedBelow pluginId: String) -> [String] {
        var knownIDs = Set(registry.map(\.id))
        if let pluginManager = PluginManager.shared {
            knownIDs.formUnion(pluginManager.loadedPlugins.map(\.manifest.id))
            // Bundles that did not load, for example because they need a newer TypeWhisper.
            let bundleURLs = (try? FileManager.default.contentsOfDirectory(
                at: pluginManager.pluginsDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            knownIDs.formUnion(bundleURLs.compactMap { try? readManifest(at: $0).id })
        }
        return knownIDs.filter { $0.hasPrefix("\(pluginId).") }.map { "\($0)." }.sorted()
    }

    // MARK: - Install from File

    @discardableResult
    func installFromFile(_ url: URL) async throws -> PluginManifest {
        if let refusal = PluginManager.shared?.providerPolicy.pluginDownloadRefusal {
            throw ManagedPolicyRefusal(reason: refusal)
        }
        #if APPSTORE
        throw NSError(domain: "PluginRegistry", code: 6,
                      userInfo: [NSLocalizedDescriptionKey: "Plugins from files are not available in the Mac App Store edition"])
        #endif
        let fm = FileManager.default

        if url.pathExtension == "bundle" {
            let result = try installBundle(at: url, expectedPluginId: nil, copyBundle: true)
            updateInstallState(for: result)
            return result.manifest
        } else if url.pathExtension == "zip" {
            let tempDir = fm.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempDir) }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-xk", url.path, tempDir.path]
            try process.run()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                throw NSError(domain: "PluginRegistry", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Failed to extract ZIP"])
            }

            let extracted = try fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)
            guard let bundleURL = extracted.first(where: { $0.pathExtension == "bundle" }) else {
                throw NSError(domain: "PluginRegistry", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "No .bundle found in ZIP"])
            }

            let result = try installBundle(at: bundleURL, expectedPluginId: nil, copyBundle: false)
            updateInstallState(for: result)
            return result.manifest
        }

        throw NSError(domain: "PluginRegistry", code: 5,
                      userInfo: [NSLocalizedDescriptionKey: "Unsupported plugin package"])
    }

    private struct InstallResult {
        let manifest: PluginManifest
        let requiresRestart: Bool
    }

    private func updateInstallState(for result: InstallResult) {
        if result.requiresRestart {
            installStates[result.manifest.id] = .restartRequired
        } else {
            installStates.removeValue(forKey: result.manifest.id)
        }
    }

    private func installBundle(at bundleURL: URL, expectedPluginId: String?, copyBundle: Bool) throws -> InstallResult {
        let fm = FileManager.default
        let manifest = try readManifest(at: bundleURL)
        try PluginIdentifier.validate(manifest)
        let existingLoadedPlugin = PluginManager.shared.loadedPlugins.first { $0.manifest.id == manifest.id }
        let existingLoadedBundleURL = existingLoadedPlugin?.sourceURL
        let replacingRuntimeLoadedPlugin = existingLoadedPlugin?.isRuntimeLoaded == true
        let shouldEnableAfterRestart = existingLoadedPlugin?.isEnabled == true

        guard manifest.isCompatibleWithCurrentEnvironment else {
            let architecture = RuntimeArchitecture.current
            let reason = PluginCompatibility.incompatibilityReason(
                minOSVersion: manifest.minOSVersion,
                supportedArchitectures: manifest.supportedArchitectures,
                architecture: architecture
            ) ?? "Plugin is not compatible with this Mac"
            throw NSError(
                domain: "PluginRegistry",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "\(manifest.name) \(reason) (current architecture: \(architecture))"]
            )
        }

        if let expectedPluginId, manifest.id != expectedPluginId {
            throw NSError(
                domain: "PluginRegistry",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Downloaded bundle ID \(manifest.id) does not match expected plugin \(expectedPluginId)"]
            )
        }

        // A module's engine is part of the app; checked before anything changes, so it stays listed.
        if PluginManager.shared.isModuleEngineIdentifier(manifest.id) {
            throw NSError(
                domain: "PluginRegistry",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "\(manifest.name) uses the identifier of an engine that is part of TypeWhisper"]
            )
        }

        // The catalog entry was judged before downloading; the bundle's own manifest decides, and
        // a refused plugin must not be installed even though it would never load.
        if let refusal = PluginManager.shared?.providerPolicy.packageRefusal(for: manifest) {
            throw ManagedPolicyRefusal(reason: refusal)
        }

        let destinationURL = Self.resolveInstallDestinationURL(
            currentURL: PluginManager.shared.bundleURL(for: manifest.id),
            builtInPluginsURL: Bundle.main.builtInPlugInsURL,
            pluginsDirectory: PluginManager.shared.pluginsDirectory,
            incomingBundleName: bundleURL.lastPathComponent
        )

        let backupURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent("\(destinationURL.lastPathComponent).backup-\(UUID().uuidString)")
        let stagingURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent("\(destinationURL.lastPathComponent).staging-\(UUID().uuidString)")
        let hadExistingBundle = fm.fileExists(atPath: destinationURL.path)
        // An existing bundle is swapped in one step: its code may still be mapped and
        // read resources by path, so the destination must never be missing.
        let incomingURL = hadExistingBundle ? stagingURL : destinationURL

        do {
            // The new bundle replaces this one right away, so keep the user's engine.
            PluginManager.shared.unloadPlugin(manifest.id, keepsSavedEngine: true)

            if copyBundle {
                logger.info("Copying plugin bundle into install location: \(bundleURL.path, privacy: .public) -> \(incomingURL.path, privacy: .public)")
                try fm.copyItem(at: bundleURL, to: incomingURL)
            } else {
                logger.info("Moving plugin bundle into install location: \(bundleURL.path, privacy: .public) -> \(incomingURL.path, privacy: .public)")
                try fm.moveItem(at: bundleURL, to: incomingURL)
            }

            if hadExistingBundle {
                logger.info("Swapping in plugin bundle, keeping backup: \(destinationURL.path, privacy: .public) -> \(backupURL.path, privacy: .public)")
                _ = try fm.replaceItemAt(
                    destinationURL,
                    withItemAt: stagingURL,
                    backupItemName: backupURL.lastPathComponent,
                    options: [.usingNewMetadataOnly, .withoutDeletingBackupItem]
                )
            }

            if replacingRuntimeLoadedPlugin {
                try PluginManager.shared.registerUnloadedPlugin(
                    manifest: manifest,
                    sourceURL: destinationURL,
                    isEnabled: shouldEnableAfterRestart
                )
            } else {
                try PluginManager.shared.loadPlugin(at: destinationURL)
            }
            try removeDuplicateBundles(for: manifest.id, keeping: destinationURL)
            PluginManager.shared.clearIncompatibleExternalBundle(manifest.id)

            if hadExistingBundle, fm.fileExists(atPath: backupURL.path) {
                logger.info("Removing plugin backup after successful install: \(backupURL.path, privacy: .public)")
                try fm.removeItem(at: backupURL)
            }
        } catch {
            logger.error("Plugin install rollback for \(manifest.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            if fm.fileExists(atPath: stagingURL.path) {
                try? fm.removeItem(at: stagingURL)
            }
            if hadExistingBundle {
                if fm.fileExists(atPath: backupURL.path) {
                    logger.info("Restoring plugin backup: \(backupURL.path, privacy: .public) -> \(destinationURL.path, privacy: .public)")
                    _ = try? fm.replaceItemAt(destinationURL, withItemAt: backupURL, options: .usingNewMetadataOnly)
                }
            } else if fm.fileExists(atPath: destinationURL.path) {
                logger.info("Removing failed plugin install at \(destinationURL.path, privacy: .public)")
                try? fm.removeItem(at: destinationURL)
            }
            if let reloadURL = existingLoadedBundleURL ?? (hadExistingBundle ? destinationURL : nil) {
                logger.info("Reloading previous plugin bundle from \(reloadURL.path, privacy: .public)")
                try? PluginManager.shared.loadPlugin(at: reloadURL)
            }
            throw error
        }

        return InstallResult(manifest: manifest, requiresRestart: replacingRuntimeLoadedPlugin)
    }

    static func validateDownloadedArchiveResponse(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse,
           !(200 ..< 300).contains(http.statusCode) {
            throw PluginDownloadError.httpStatus(http.statusCode)
        }

        let mimeType = response.mimeType?.lowercased()
        if let mimeType,
           mimeType.contains("html") || mimeType.contains("text/plain") || mimeType.contains("json") {
            throw PluginDownloadError.unexpectedContentType(response.mimeType)
        }
    }

    static func resolveInstallDestinationURL(
        currentURL: URL?,
        builtInPluginsURL: URL?,
        pluginsDirectory: URL,
        incomingBundleName: String
    ) -> URL {
        let pluginsDirectory = pluginsDirectory.standardizedFileURL

        guard let existingURL = currentURL else {
            return pluginsDirectory.appendingPathComponent(incomingBundleName)
        }

        let currentURL = existingURL.standardizedFileURL
        let isBuiltIn = builtInPluginsURL.map { currentURL.path.hasPrefix($0.standardizedFileURL.path) } ?? false
        let isInsidePluginsDirectory = currentURL.path.hasPrefix(pluginsDirectory.path + "/") || currentURL == pluginsDirectory

        if !isBuiltIn && isInsidePluginsDirectory {
            return currentURL
        }

        return pluginsDirectory.appendingPathComponent(incomingBundleName)
    }

    private func readManifest(at bundleURL: URL) throws -> PluginManifest {
        let manifestURL = bundleURL.appendingPathComponent("Contents/Resources/manifest.json")
        let data = try Data(contentsOf: manifestURL)
        return try JSONDecoder().decode(PluginManifest.self, from: data)
    }

    private func removeDuplicateBundles(for pluginId: String, keeping keptURL: URL) throws {
        let fm = FileManager.default
        let keptPath = keptURL.resolvingSymlinksInPath().standardizedFileURL.path
        let bundleURLs = try fm.contentsOfDirectory(
            at: PluginManager.shared.pluginsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).filter {
            guard $0.pathExtension == "bundle" else { return false }
            let candidatePath = $0.resolvingSymlinksInPath().standardizedFileURL.path
            return candidatePath != keptPath
        }

        for url in bundleURLs {
            // Bundles awaiting removal may still be mapped; the next launch deletes them.
            let markerURL = url.appendingPathComponent(PluginManager.pendingRemovalMarkerName)
            guard !fm.fileExists(atPath: markerURL.path) else { continue }
            guard let manifest = try? readManifest(at: url), manifest.id == pluginId else { continue }
            logger.info("Removing duplicate plugin bundle at \(url.path, privacy: .public), keeping \(keptURL.path, privacy: .public)")
            try fm.removeItem(at: url)
        }
    }

    // MARK: - Formatted Size

    static func formattedSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    static func formattedDownloadCount(_ count: Int) -> String {
        if count >= 1000 {
            let k = Double(count) / 1000.0
            if k.truncatingRemainder(dividingBy: 1) == 0 {
                return "\(Int(k))K"
            }
            return String(format: "%.1fK", k)
        }
        return "\(count)"
    }

    private var resolvedAppVersion: String {
        infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0"
    }

    private func cacheURL(for feed: RegistryFeed) -> URL {
        cacheDirectory.appendingPathComponent(feed.pathComponent)
    }

    private func applyRegistryData(_ data: Data, feed: RegistryFeed, markFetchDate: Bool) throws {
        let response = try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
        registry = response.resolvedPlugins(
            appVersion: resolvedAppVersion,
            sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion
        )
        if markFetchDate {
            lastFetchDate = Date()
        }
        fetchState = .loaded
        updateAvailableUpdatesCount()
        logger.info("Resolved \(self.registry.count) compatible plugin(s) from \(feed.rawValue, privacy: .public)")
    }

    private func cacheRegistryData(_ data: Data, feed: RegistryFeed) throws {
        let targetURL = cacheURL(for: feed)
        try FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: targetURL, options: .atomic)
    }
}

// MARK: - Download Progress Delegate

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    /// The account session and the license go only to the server they were meant for, not to where it redirects.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(PluginArchiveIntegrity.redirectRequest(request, from: task.originalRequest))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        onProgress(progress)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // Handled by the async download(from:) API
    }
}

// MARK: - Premium-only plugin downloads

enum PremiumPluginDownloadText {
    static var needsPremium: String {
        localizedAppText(
            "This plugin needs Premium. Sign in to your Premium account to install it.",
            de: "Dieses Plugin braucht Premium. Melde dich mit deinem Premium-Konto an, um es zu installieren.",
            ja: "このプラグインにはPremiumが必要です。インストールするにはPremiumアカウントにサインインしてください。",
            zh: "此插件需要 Premium。请登录你的 Premium 账户后再安装。",
            es: "Este plugin necesita Premium. Inicia sesión con tu cuenta Premium para instalarlo.",
            ru: "Для этого плагина требуется Premium. Войдите в учётную запись Premium, чтобы установить его."
        )
    }

    static func refused(status: Int) -> String {
        status == 401
            ? localizedAppText(
                "Your Premium account session has ended. Sign in again to install this plugin.",
                de: "Die Sitzung deines Premium-Kontos ist abgelaufen. Melde dich erneut an, um dieses Plugin zu installieren.",
                ja: "Premiumアカウントのセッションが終了しました。このプラグインをインストールするには、もう一度サインインしてください。",
                zh: "你的 Premium 账户会话已结束。请重新登录后安装此插件。",
                es: "La sesión de tu cuenta Premium ha terminado. Vuelve a iniciar sesión para instalar este plugin.",
                ru: "Сеанс учётной записи Premium завершён. Войдите снова, чтобы установить этот плагин."
            )
            : needsPremium
    }
}

// MARK: - Archive integrity

enum PluginArchiveIntegrityError: LocalizedError, Equatable {
    case checksumMissing
    case checksumMismatch
    case signatureInvalid

    var errorDescription: String? {
        switch self {
        case .checksumMissing:
            "The plugin download has no checksum to verify it against."
        case .checksumMismatch:
            "The downloaded plugin does not match its checksum."
        case .signatureInvalid:
            "The downloaded plugin is not signed by TypeWhisper."
        }
    }
}

enum PluginArchiveIntegrity {
    /// The team that signs TypeWhisper's own plugins.
    static let officialTeamIdentifier = "2D8ALY3LCL"

    /// `value` as 64 lowercase hex digits, or nil when it is not a SHA-256.
    static func normalizedSHA256(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              value.count == 64,
              value.allSatisfy(\.isHexDigit) else {
            return nil
        }
        return value
    }

    static func sha256(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func verifySHA256(of fileURL: URL, expected: String) throws {
        guard let expected = normalizedSHA256(expected) else {
            throw PluginArchiveIntegrityError.checksumMissing
        }
        guard try sha256(of: fileURL) == expected else {
            throw PluginArchiveIntegrityError.checksumMismatch
        }
    }

    /// Throws unless `bundleURL` carries a valid Apple-issued signature of `teamIdentifier`.
    static func verifySignature(of bundleURL: URL, teamIdentifier: String) throws {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            throw PluginArchiveIntegrityError.signatureInvalid
        }
        var requirement: SecRequirement?
        let requirementText = "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw PluginArchiveIntegrityError.signatureInvalid
        }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures)
            | UInt32(kSecCSCheckNestedCode)
            | UInt32(kSecCSStrictValidate))
        guard SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess else {
            throw PluginArchiveIntegrityError.signatureInvalid
        }
    }

    /// The headers that prove Premium access: the account session and the commercial license.
    static let credentialHeaders = [
        "Authorization",
        "X-TypeWhisper-License-Key",
        "X-TypeWhisper-License-Activation",
    ]

    /// The redirected request, without the credential headers once it leaves the original server.
    static func redirectRequest(_ request: URLRequest, from original: URLRequest?) -> URLRequest {
        let originalURL = original?.url
        let sameServer = request.url?.scheme?.lowercased() == originalURL?.scheme?.lowercased()
            && request.url?.host?.lowercased() == originalURL?.host?.lowercased()
            && request.url?.port == originalURL?.port
        guard !sameServer else { return request }
        var stripped = request
        for header in credentialHeaders {
            stripped.setValue(nil, forHTTPHeaderField: header)
        }
        return stripped
    }
}
