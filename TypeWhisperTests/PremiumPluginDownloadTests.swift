import Foundation
import TypeWhisperPluginSDK
import XCTest
@testable import TypeWhisper

final class PremiumPluginDownloadTests: XCTestCase {
    private let checksum = String(repeating: "AB", count: 32)

    private func resolve(_ entry: String) throws -> RegistryPlugin? {
        let data = Data("{\"schemaVersion\": 1, \"plugins\": [\(entry)]}".utf8)
        return try JSONDecoder().decode(PluginRegistryResponse.self, from: data)
            .resolvedPlugins(appVersion: "9.0.0", sdkCompatibilityVersion: PluginSDKCompatibility.currentVersion)
            .first
    }

    private func entry(source: String = "official", requiresPremium: Bool, sha256: String?, url: String) -> String {
        """
        {
          "id": "com.example.speech",
          "source": "\(source)",
          "name": "Acme Speech",
          "author": "Acme",
          "description": "Speech to text",
          "category": "transcription",
          "requiresPremium": \(requiresPremium),
          "releases": [{
            "version": "1.0.0",
            "minHostVersion": "1.0.0",
            "sdkCompatibilityVersion": "\(PluginSDKCompatibility.currentVersion)",
            "size": 42,
            "downloadURL": "\(url)"\(sha256.map { ", \"sha256\": \"\($0)\"" } ?? "")
          }]
        }
        """
    }

    func testAPremiumOnlyReleaseResolvesWithItsChecksum() throws {
        let plugin = try XCTUnwrap(resolve(entry(
            requiresPremium: true,
            sha256: checksum,
            url: "https://accounts.example.com/v1/plugins/speech.zip"
        )))

        XCTAssertTrue(plugin.isPremiumOnly)
        XCTAssertEqual(plugin.sha256, checksum.lowercased())
    }

    func testAPremiumOnlyReleaseNeedsAChecksumAnOfficialSourceAndHTTPS() throws {
        XCTAssertNil(try resolve(entry(requiresPremium: true, sha256: nil, url: "https://accounts.example.com/a.zip")))
        XCTAssertNil(try resolve(entry(requiresPremium: true, sha256: "1234", url: "https://accounts.example.com/a.zip")))
        XCTAssertNil(try resolve(entry(requiresPremium: true, sha256: checksum, url: "http://accounts.example.com/a.zip")))
        XCTAssertNil(try resolve(entry(
            source: "community",
            requiresPremium: true,
            sha256: checksum,
            url: "https://github.com/TypeWhisper/typewhisper-mac/releases/download/a/a.zip"
        )))
    }

    func testAnOrdinaryReleaseKeepsItsChecksumAndStaysFree() throws {
        let plugin = try XCTUnwrap(resolve(entry(requiresPremium: false, sha256: checksum, url: "https://example.com/a.zip")))
        XCTAssertFalse(plugin.isPremiumOnly)
        XCTAssertEqual(plugin.sha256, checksum.lowercased())

        let unchecked = try XCTUnwrap(resolve(entry(requiresPremium: false, sha256: nil, url: "https://example.com/a.zip")))
        XCTAssertNil(unchecked.sha256)

        // A checksum that is there but no SHA-256 is not dropped, which would skip the check.
        XCTAssertNil(try resolve(entry(requiresPremium: false, sha256: "1234", url: "https://example.com/a.zip")))
    }

    func testTheArchiveMustMatchItsChecksum() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("plugin".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let expected = "5e689e2b01672bf33996e75d5e372ff60c536ce1599a1458e867cd8f4bef5160"

        XCTAssertEqual(try PluginArchiveIntegrity.sha256(of: file), expected)
        XCTAssertNoThrow(try PluginArchiveIntegrity.verifySHA256(of: file, expected: expected.uppercased()))
        XCTAssertThrowsError(try PluginArchiveIntegrity.verifySHA256(of: file, expected: checksum)) {
            XCTAssertEqual($0 as? PluginArchiveIntegrityError, .checksumMismatch)
        }
        XCTAssertThrowsError(try PluginArchiveIntegrity.verifySHA256(of: file, expected: "")) {
            XCTAssertEqual($0 as? PluginArchiveIntegrityError, .checksumMissing)
        }
    }

    func testAnUnsignedBundleIsRefused() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Speech.bundle", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bundle.appendingPathComponent("Contents/MacOS"),
            withIntermediateDirectories: true
        )
        try Data("not code".utf8).write(to: bundle.appendingPathComponent("Contents/MacOS/Speech"))
        defer { try? FileManager.default.removeItem(at: bundle.deletingLastPathComponent()) }

        XCTAssertThrowsError(try PluginArchiveIntegrity.verifySignature(
            of: bundle,
            teamIdentifier: PluginArchiveIntegrity.officialTeamIdentifier
        )) {
            XCTAssertEqual($0 as? PluginArchiveIntegrityError, .signatureInvalid)
        }
    }

    func testTheCredentialsStayWithTheServerTheyWereSentTo() throws {
        let credentials = [
            "Authorization": "Bearer secret",
            "X-TypeWhisper-License-Key": "LICENSE-KEY",
            "X-TypeWhisper-License-Activation": "activation-1",
        ]
        for (header, value) in credentials {
            var original = URLRequest(url: try XCTUnwrap(URL(string: "https://accounts.example.com/v1/plugins/a.zip")))
            original.setValue(value, forHTTPHeaderField: header)

            var sameServer = original
            sameServer.url = URL(string: "https://accounts.example.com/v1/files/a.zip")
            XCTAssertEqual(
                PluginArchiveIntegrity.redirectRequest(sameServer, from: original).value(forHTTPHeaderField: header),
                value
            )

            for other in ["https://storage.example.net/a.zip?signature=1", "http://accounts.example.com/a.zip"] {
                var otherServer = original
                otherServer.url = URL(string: other)
                XCTAssertNil(
                    PluginArchiveIntegrity.redirectRequest(otherServer, from: original).value(forHTTPHeaderField: header),
                    "\(header) followed a redirect to \(other)"
                )
            }
        }
    }

    @MainActor
    func testTheAccountSessionIsSentOnlyToTheAccountServer() throws {
        let suiteName = "PremiumPluginDownload-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let account = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://accounts.example.com"),
            keychainService: suiteName,
            isSignedInOverride: true,
            automaticallyRefresh: false,
            startupTokenReader: { _ in "token" }
        )

        let request = try XCTUnwrap(account.authorizedDownloadRequest(
            for: XCTUnwrap(URL(string: "https://accounts.example.com/v1/plugins/a.zip"))
        ))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-TypeWhisper-Platform"), "macos")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-TypeWhisper-Entitlement-Version"), "2")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-TypeWhisper-Device-ID"))
        XCTAssertNil(account.authorizedDownloadRequest(for: try XCTUnwrap(URL(string: "https://example.com/a.zip"))))
        XCTAssertNil(account.authorizedDownloadRequest(for: try XCTUnwrap(URL(string: "http://accounts.example.com/a.zip"))))

        let signedOut = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://accounts.example.com"),
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false,
            startupTokenReader: { _ in "token" }
        )
        XCTAssertNil(signedOut.authorizedDownloadRequest(
            for: try XCTUnwrap(URL(string: "https://accounts.example.com/v1/plugins/a.zip"))
        ))
    }

    @MainActor
    func testTheLicenseIsSentOnlyToTheAccountServer() throws {
        let suiteName = "PremiumPluginDownload-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let account = PremiumAccountService(
            defaults: defaults,
            baseURL: URL(string: "https://accounts.example.com"),
            keychainService: suiteName,
            isSignedInOverride: false,
            automaticallyRefresh: false,
            startupTokenReader: { _ in nil }
        )
        let proof = CommercialLicenseLinkProof(key: "LICENSE-KEY", activationId: "activation-1")

        let request = try XCTUnwrap(account.licenseDownloadRequest(
            for: XCTUnwrap(URL(string: "https://accounts.example.com/v1/plugins/a.zip")),
            proof: proof
        ))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-TypeWhisper-License-Key"), "LICENSE-KEY")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-TypeWhisper-License-Activation"), "activation-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-TypeWhisper-Platform"), "macos")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        for other in ["https://example.com/a.zip", "http://accounts.example.com/a.zip"] {
            XCTAssertNil(account.licenseDownloadRequest(for: try XCTUnwrap(URL(string: other)), proof: proof))
        }
    }

    @MainActor
    func testAPremiumOnlyPluginIsNotDownloadedWithoutAccess() async throws {
        let service = PluginRegistryService(
            cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        var requestedURLs: [URL] = []
        service.premiumPluginDownloads = PluginRegistryService.PremiumPluginDownloads(
            hasAccess: { false },
            authorizedRequest: { url in
                requestedURLs.append(url)
                return URLRequest(url: url)
            }
        )
        let plugin = try XCTUnwrap(resolve(entry(
            requiresPremium: true,
            sha256: checksum,
            url: "https://accounts.example.com/v1/plugins/speech.zip"
        )))

        let installed = await service.downloadAndInstall(plugin)

        XCTAssertFalse(installed)
        XCTAssertTrue(requestedURLs.isEmpty)
        XCTAssertEqual(service.installStates[plugin.id], .error(PremiumPluginDownloadText.needsPremium))
        XCTAssertFalse(service.canDownloadPremiumPlugins)
    }

    @MainActor
    func testPluginsReadThePremiumAccessTheAppStored() {
        let store = PremiumAccessSnapshotStore()
        let host = HostServicesImpl(
            pluginId: "com.example.speech.\(UUID().uuidString)",
            premiumAccessStore: store,
            eventBus: EventBus(),
            ruleNamesProvider: { [] }
        )
        let services: any HostServices = host
        XCTAssertFalse(services.hasPremiumAccess)
        XCTAssertNil(services.signedPremiumAccountEntitlement)

        XCTAssertTrue(store.update(.init(hasPremiumAccess: true, hasCommercialLicense: false, signedAccountEntitlement: "claims.signature")))
        XCTAssertFalse(store.update(.init(hasPremiumAccess: true, hasCommercialLicense: false, signedAccountEntitlement: "claims.signature")))

        XCTAssertTrue(services.hasPremiumAccess)
        XCTAssertFalse(services.hasCommercialLicense)
        XCTAssertEqual(services.signedPremiumAccountEntitlement, "claims.signature")
        try? FileManager.default.removeItem(at: host.pluginDataDirectory)
    }
}
