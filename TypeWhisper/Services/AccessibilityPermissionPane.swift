import Foundation

/// User-facing naming for the System Settings > Privacy & Security pane that
/// grants the Accessibility (AX) permission.
///
/// macOS 27 renamed the pane from "Accessibility" to "Device Control and Data
/// Access". The permission and the AX API are unchanged, so only texts that tell
/// the user where to enable TypeWhisper should use this helper. From macOS 27.3,
/// TypeWhisper is granted under System & App Protection Override instead.
enum AccessibilityPermissionPane {
    /// The major macOS version that introduced the "Device Control and Data Access" name.
    static let deviceControlRenameMajorVersion = 27

    static func usesDeviceControlName(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        osVersion.majorVersion >= deviceControlRenameMajorVersion
    }

    /// Picks the text that matches the pane name on the running macOS version.
    static func text(
        legacy: @autoclosure () -> String,
        deviceControl: @autoclosure () -> String,
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        usesDeviceControlName(osVersion: osVersion) ? deviceControl() : legacy()
    }

    /// The pane name as shown in System Settings > Privacy & Security.
    static func localizedName(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        if AppProtectionOverride.appliesToThisEdition(osVersion: osVersion) {
            return AppProtectionOverride.localizedName()
        }
        return text(
            legacy: String(localized: "Accessibility"),
            deviceControl: localizedAppText(
                "Device Control and Data Access",
                de: "Gerätesteuerung und Datenzugriff",
                ja: "デバイスの制御とデータへのアクセス",
                zh: "设备控制和数据访问"
            ),
            osVersion: osVersion
        )
    }

    /// Status line shown while the permission is missing. Dictation works without it and
    /// leaves the text on the clipboard instead (#1906).
    static func neededToPasteText(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        let name = localizedName(osVersion: osVersion)
        return localizedAppText(
            "\(name) needed to paste automatically",
            de: "\(name) zum automatischen Einfügen nötig",
            ja: "自動で貼り付けるには「\(name)」が必要です",
            zh: "需要“\(name)”才能自动粘贴",
            es: "Se necesita \(name) para pegar automáticamente",
            ru: "Для автоматической вставки нужен доступ в разделе «\(name)»"
        )
    }

    /// Feedback after text was copied to the clipboard because the permission is missing.
    static func manualPasteMessage(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        manualPasteMessage(permissionName: localizedName(osVersion: osVersion))
    }

    /// Feedback after text was copied to the clipboard because `permissionName` is missing.
    static func manualPasteMessage(permissionName name: String) -> String {
        localizedAppText(
            "Copied to clipboard. Press ⌘V to paste, or allow TypeWhisper under \u{201C}\(name)\u{201D} to paste automatically.",
            de: "In die Zwischenablage kopiert. Füge den Text mit ⌘V ein oder erlaube TypeWhisper unter „\(name)“, um automatisch einzufügen.",
            ja: "クリップボードにコピーしました。⌘V で貼り付けるか、「\(name)」で TypeWhisper を許可すると自動で貼り付けられます。",
            zh: "已复制到剪贴板。按 ⌘V 粘贴，或在“\(name)”中允许 TypeWhisper 以自动粘贴。",
            es: "Copiado en el portapapeles. Presiona ⌘V para pegar o permite TypeWhisper en “\(name)” para pegar automáticamente.",
            ru: "Текст скопирован. Нажмите ⌘V для вставки. Чтобы вставлять текст автоматически, разрешите доступ для TypeWhisper в разделе «\(name)»."
        )
    }
}

/// macOS 27.3 splits Device Control and Data Access into Accessibility, for assistive
/// technologies, and System & App Protection Override (#2054). TypeWhisper is not an assistive
/// technology, so it is granted in the second list, where the user either allows it to control
/// all apps or chooses the apps it may control.
///
/// With chosen apps, `AXIsProcessTrusted()` is true as soon as one app is in the list, and
/// `CGPreflightPostEventAccess()` stays false even for the chosen ones. A synthetic Cmd+V reaches
/// only the chosen apps; elsewhere macOS drops it silently. The frontmost app's Accessibility
/// element tells them apart: it answers for a chosen app and returns `kAXErrorAPIDisabled` for
/// any other. For an app set to Ask First, that same query brings up the system's alert.
enum AppProtectionOverride {
    static let introducedVersion = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)

    static func isActive(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        let introduced = introducedVersion
        return (osVersion.majorVersion, osVersion.minorVersion, osVersion.patchVersion)
            >= (introduced.majorVersion, introduced.minorVersion, introduced.patchVersion)
    }

    /// Whether this edition is granted under System & App Protection Override. The App Store
    /// edition keeps its PostEvent flow (`AppStoreInputAccess`), which needs
    /// `CGPreflightPostEventAccess()` and so the full grant, until that is measured on 27.3.
    static func appliesToThisEdition(
        osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
#if APPSTORE
        false
#else
        isActive(osVersion: osVersion)
#endif
    }

    /// The list name in System Settings > Privacy & Security.
    // TODO(#2054): The German, Japanese, Chinese and Spanish names once they show on macOS 27.3.
    static func localizedName() -> String {
        localizedAppText(
            "System & App Protection Override",
            de: "System & App Protection Override",
            es: "System & App Protection Override",
            ru: "Обход защиты системы и приложений"
        )
    }

    /// Feedback after text was copied because TypeWhisper may not control the frontmost app.
    static func notAllowedMessage(appName: String?) -> String {
        let list = localizedName()
        guard let appName, !appName.isEmpty else {
            return AccessibilityPermissionPane.manualPasteMessage(permissionName: list)
        }
        return localizedAppText(
            "Copied to clipboard. Press \u{2318}V to paste, or allow TypeWhisper to control \(appName) under \u{201C}\(list)\u{201D} to paste automatically.",
            de: "In die Zwischenablage kopiert. F\u{00FC}ge den Text mit \u{2318}V ein oder erlaube TypeWhisper unter \u{201E}\(list)\u{201C}, \(appName) zu steuern, um automatisch einzuf\u{00FC}gen.",
            ja: "クリップボードにコピーしました。\u{2318}V で貼り付けるか、「\(list)」で TypeWhisper に \(appName) の操作を許可すると自動で貼り付けられます。",
            zh: "已复制到剪贴板。按 \u{2318}V 粘贴，或在“\(list)”中允许 TypeWhisper 控制 \(appName) 以自动粘贴。",
            es: "Copiado en el portapapeles. Presiona \u{2318}V para pegar o permite que TypeWhisper controle \(appName) en \u{201C}\(list)\u{201D} para pegar autom\u{00E1}ticamente.",
            ru: "Текст скопирован. Нажмите ⌘V для вставки. Чтобы вставлять текст автоматически, разрешите TypeWhisper управлять приложением «\(appName)» в разделе «\(list)»."
        )
    }
}
