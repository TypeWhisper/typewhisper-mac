import XCTest
@testable import TypeWhisper

/// macOS 27 renamed System Settings > Privacy & Security > Accessibility to
/// "Device Control and Data Access". Permission hints must name the pane the
/// user actually sees on the running OS.
final class AccessibilityPermissionPaneTests: XCTestCase {
    private var originalPreferredAppLanguage: String?

    private let sonoma = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
    private let tahoe = OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)
    private let macOS27 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 1)
    private let macOS28 = OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)

    override func setUp() {
        super.setUp()
        originalPreferredAppLanguage = UserDefaults.standard.string(forKey: UserDefaultsKeys.preferredAppLanguage)
    }

    override func tearDown() {
        if let originalPreferredAppLanguage {
            UserDefaults.standard.set(originalPreferredAppLanguage, forKey: UserDefaultsKeys.preferredAppLanguage)
        } else {
            UserDefaults.standard.removeObject(forKey: UserDefaultsKeys.preferredAppLanguage)
        }
        super.tearDown()
    }

    func testDeviceControlNameStartsWithMacOS27() {
        XCTAssertFalse(AccessibilityPermissionPane.usesDeviceControlName(osVersion: sonoma))
        XCTAssertFalse(AccessibilityPermissionPane.usesDeviceControlName(osVersion: tahoe))
        XCTAssertTrue(AccessibilityPermissionPane.usesDeviceControlName(osVersion: macOS27))
        XCTAssertTrue(AccessibilityPermissionPane.usesDeviceControlName(osVersion: macOS28))
    }

    func testAppProtectionOverrideStartsWithMacOS27_3() {
        let macOS27_2 = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1)
        let macOS27_3 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        XCTAssertFalse(AppProtectionOverride.isActive(osVersion: tahoe))
        XCTAssertFalse(AppProtectionOverride.isActive(osVersion: macOS27_2))
        XCTAssertTrue(AppProtectionOverride.isActive(osVersion: macOS27_3))
        XCTAssertTrue(AppProtectionOverride.isActive(osVersion: macOS28))
    }

#if !APPSTORE
    /// macOS 27.3 grants TypeWhisper under System & App Protection Override (#2054).
    func testPaneNameOnMacOS27_3IsAppProtectionOverride() {
        UserDefaults.standard.set("en", forKey: UserDefaultsKeys.preferredAppLanguage)
        let macOS27_3 = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        XCTAssertEqual(
            AccessibilityPermissionPane.localizedName(osVersion: macOS27_3),
            "System & App Protection Override"
        )
        XCTAssertEqual(
            AppProtectionOverride.notAllowedMessage(appName: "Stickies"),
            "Copied to clipboard. Press \u{2318}V to paste, or allow TypeWhisper to control Stickies under \u{201C}System & App Protection Override\u{201D} to paste automatically."
        )
    }
#endif

    func testTextSelectsVariantForOSVersion() {
        XCTAssertEqual(
            AccessibilityPermissionPane.text(legacy: "legacy", deviceControl: "new", osVersion: tahoe),
            "legacy"
        )
        XCTAssertEqual(
            AccessibilityPermissionPane.text(legacy: "legacy", deviceControl: "new", osVersion: macOS27),
            "new"
        )
    }

    func testPaneNameOnMacOS27MatchesSystemSettingsInEachLanguage() {
        let expected = [
            "en": "Device Control and Data Access",
            "de": "Gerätesteuerung und Datenzugriff",
            "ja": "デバイスの制御とデータへのアクセス",
            "zh-Hans": "设备控制和数据访问",
            "es": "Control de dispositivos y acceso a datos",
        ]

        for (language, name) in expected {
            UserDefaults.standard.set(language, forKey: UserDefaultsKeys.preferredAppLanguage)
            XCTAssertEqual(AccessibilityPermissionPane.localizedName(osVersion: macOS27), name, language)
        }
    }

    func testManualPasteMessageNamesPaneForOSVersion() {
        UserDefaults.standard.set("en", forKey: UserDefaultsKeys.preferredAppLanguage)
        XCTAssertEqual(
            AccessibilityPermissionPane.manualPasteMessage(osVersion: macOS27),
            "Copied to clipboard. Press ⌘V to paste, or allow TypeWhisper under \u{201C}Device Control and Data Access\u{201D} to paste automatically."
        )

        UserDefaults.standard.set("de", forKey: UserDefaultsKeys.preferredAppLanguage)
        XCTAssertEqual(
            AccessibilityPermissionPane.neededToPasteText(osVersion: macOS27),
            "Gerätesteuerung und Datenzugriff zum automatischen Einfügen nötig"
        )
    }
}
