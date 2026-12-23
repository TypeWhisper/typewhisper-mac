import XCTest
@testable import TypeWhisper

final class AppFormatterServiceTests: XCTestCase {
    func testPremiumAccountKeychainServiceSeparatesRuntimeEnvironments() {
        XCTAssertEqual(
            AppConstants.resolvePremiumAccountKeychainService(
                isScreenshotAutomation: false,
                isRunningTests: false,
                isDevelopment: false
            ),
            "com.typewhisper.mac.premium-account"
        )
        XCTAssertEqual(
            AppConstants.resolvePremiumAccountKeychainService(
                isScreenshotAutomation: false,
                isRunningTests: false,
                isDevelopment: true
            ),
            "com.typewhisper.mac.dev.premium-account"
        )
        XCTAssertEqual(
            AppConstants.resolvePremiumAccountKeychainService(
                isScreenshotAutomation: false,
                isRunningTests: true,
                isDevelopment: true
            ),
            "com.typewhisper.mac.tests.premium-account"
        )
        XCTAssertEqual(
            AppConstants.resolvePremiumAccountKeychainService(
                isScreenshotAutomation: true,
                isRunningTests: true,
                isDevelopment: true
            ),
            "com.typewhisper.mac.screenshots.premium-account"
        )
    }

    func testBundledReleaseChannelUsesInfoDictionaryValue() {
        let channel = AppConstants.bundledReleaseChannel(
            infoDictionary: ["TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.releaseCandidate.rawValue]
        )

        XCTAssertEqual(channel, .releaseCandidate)
    }

    func testAboutPanelVersionNamesTheChannelOfPreviewBuilds() throws {
        func version(_ channel: AppConstants.ReleaseChannel) -> String {
            AppConstants.aboutPanelApplicationVersion(infoDictionary: [
                "CFBundleShortVersionString": "1.8.2",
                "TypeWhisperReleaseChannel": channel.rawValue,
            ])
        }

        // The channel names are localized; compare with them, not with English text.
        let daily = try XCTUnwrap(AppConstants.ReleaseChannel.daily.versionDisplayName)
        let releaseCandidate = try XCTUnwrap(AppConstants.ReleaseChannel.releaseCandidate.versionDisplayName)
        XCTAssertEqual(version(.stable), "1.8.2")
        XCTAssertEqual(version(.daily), "1.8.2 \(daily)")
        XCTAssertEqual(version(.releaseCandidate), "1.8.2 \(releaseCandidate)")
    }

    func testBundledPreviewReleaseUsesDailyTagAndURL() throws {
        let release = try XCTUnwrap(AppConstants.bundledPreviewRelease(
            infoDictionary: [
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.daily.rawValue,
                "TypeWhisperReleaseTag": "v1.6.0-daily.20260716",
            ]
        ))

        XCTAssertEqual(release.tag, "v1.6.0-daily.20260716")
        XCTAssertEqual(
            release.url.absoluteString,
            "https://github.com/TypeWhisper/typewhisper-mac/releases/tag/v1.6.0-daily.20260716"
        )
    }

    func testBundledPreviewReleaseUsesReleaseCandidateTagAndURL() throws {
        let release = try XCTUnwrap(AppConstants.bundledPreviewRelease(
            infoDictionary: [
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.releaseCandidate.rawValue,
                "TypeWhisperReleaseTag": "v1.6.0-rc1",
            ]
        ))

        XCTAssertEqual(release.tag, "v1.6.0-rc1")
        XCTAssertEqual(
            release.url.absoluteString,
            "https://github.com/TypeWhisper/typewhisper-mac/releases/tag/v1.6.0-rc1"
        )
    }

    func testBundledPreviewReleaseIsHiddenForStableBuild() {
        let release = AppConstants.bundledPreviewRelease(
            infoDictionary: [
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.stable.rawValue,
                "TypeWhisperReleaseTag": "v1.6.0",
            ]
        )

        XCTAssertNil(release)
    }

    func testBundledPreviewReleaseIgnoresMissingOrBlankTag() {
        XCTAssertNil(AppConstants.bundledPreviewRelease(
            infoDictionary: [
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.daily.rawValue,
            ]
        ))
        XCTAssertNil(AppConstants.bundledPreviewRelease(
            infoDictionary: [
                "TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.daily.rawValue,
                "TypeWhisperReleaseTag": " \n ",
            ]
        ))
    }

    func testSelectedUpdateChannelUsesStoredOverride() {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        defaults.set(AppConstants.ReleaseChannel.daily.rawValue, forKey: UserDefaultsKeys.updateChannel)
        defer {
            defaults.removePersistentDomain(forName: #function)
        }

        let channel = AppConstants.selectedUpdateChannel(
            defaults: defaults,
            infoDictionary: ["TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.stable.rawValue]
        )

        XCTAssertEqual(channel, .daily)
    }

    func testSelectedUpdateChannelIgnoresInvalidStoredOverride() {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        defaults.set("beta", forKey: UserDefaultsKeys.updateChannel)
        defer {
            defaults.removePersistentDomain(forName: #function)
        }

        let channel = AppConstants.selectedUpdateChannel(
            defaults: defaults,
            infoDictionary: ["TypeWhisperReleaseChannel": AppConstants.ReleaseChannel.stable.rawValue]
        )

        XCTAssertEqual(channel, .stable)
    }

    @MainActor
    func testMarkdownFormattingNormalizesBullets() {
        let service = AppFormatterService()

        let output = service.format(
            text: "bullet first item\n* second item",
            bundleId: "md.obsidian",
            outputFormat: "auto"
        )

        XCTAssertEqual(output, "- first item\n- second item")
    }

    @MainActor
    func testHTMLFormattingEscapesMarkup() {
        let service = AppFormatterService()

        let output = service.format(
            text: "hello <team>\n- launch",
            bundleId: "com.apple.mail",
            outputFormat: "auto"
        )

        XCTAssertEqual(output, "<p>hello &lt;team&gt;</p>\n<ul>\n<li>launch</li>\n</ul>")
    }

    @MainActor
    func testBrowserAutoFormattingUsesURLDomainForGoogleMail() {
        let service = AppFormatterService()

        let output = service.format(
            text: "hello <team>\n- launch",
            bundleId: "com.google.Chrome",
            url: "https://mail.google.com/mail/u/0/#inbox",
            outputFormat: "auto"
        )

        XCTAssertEqual(output, "<p>hello &lt;team&gt;</p>\n<ul>\n<li>launch</li>\n</ul>")
    }

    @MainActor
    func testRTFFormattingLeavesMarkdownTextForClipboardConversion() {
        let service = AppFormatterService()

        let output = service.format(
            text: "**Launch**\n- Budget",
            bundleId: "com.apple.mail",
            outputFormat: "rtf"
        )

        XCTAssertEqual(output, "**Launch**\n- Budget")
    }

    func testAutoFormatResolverMapsRichTextAndBrowserTargets() {
        XCTAssertEqual(
            WorkflowOutputFormatResolver.resolvedFormat(
                storedFormat: "auto",
                bundleIdentifier: "com.microsoft.Word"
            ),
            "rtf"
        )
        XCTAssertEqual(
            WorkflowOutputFormatResolver.resolvedFormat(
                storedFormat: "auto",
                bundleIdentifier: "com.google.Chrome",
                url: "https://docs.google.com/document/d/abc/edit"
            ),
            "rtf"
        )
        XCTAssertEqual(
            WorkflowOutputFormatResolver.resolvedFormat(
                storedFormat: "auto",
                bundleIdentifier: "com.google.Chrome",
                url: "https://github.com/TypeWhisper/typewhisper-mac"
            ),
            "plaintext"
        )
        for chromeChannel in ["com.google.Chrome.beta", "com.google.Chrome.dev"] {
            XCTAssertEqual(
                WorkflowOutputFormatResolver.resolvedFormat(
                    storedFormat: "auto",
                    bundleIdentifier: chromeChannel,
                    url: "https://docs.google.com/document/d/abc/edit"
                ),
                "rtf"
            )
        }
        XCTAssertNil(
            WorkflowOutputFormatResolver.resolvedFormat(
                storedFormat: nil,
                bundleIdentifier: "com.microsoft.Word"
            )
        )
    }

    @MainActor
    func testRegisterDefaultUserDefaultsIncludesAppFormattingFlag() {
        let defaults = UserDefaults(suiteName: #function)!
        defaults.removePersistentDomain(forName: #function)
        defer {
            defaults.removePersistentDomain(forName: #function)
        }

        AppDelegate.registerDefaultUserDefaults(defaults)

        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.appFormattingEnabled) as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.transcriptionNumberNormalizationEnabled) as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.greetingCommaRemovalEnabled) as? Bool, true)
        XCTAssertEqual(
            defaults.object(forKey: UserDefaultsKeys.greetingLineBreaksEnabled) as? Bool,
            GreetingLineBreaker.isEnabledByDefault
        )
        XCTAssertEqual(defaults.object(forKey: UserDefaultsKeys.automaticParagraphsEnabled) as? Bool, false)
        XCTAssertEqual(
            defaults.object(forKey: UserDefaultsKeys.dictationRecoveryRetentionDays) as? Int,
            DictationRecoveryRetentionPolicy.thirtyDays.rawValue
        )
    }
}
