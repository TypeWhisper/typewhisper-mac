#if APPSTORE
import AppKit
import CoreGraphics

/// Keyboard and mouse access of the Mac App Store edition.
///
/// The App Sandbox has no access to the Accessibility API of other apps, Apple
/// Events or event-suppressing taps. A listen-only event tap (TCC service
/// ListenEvent) observes modifier-only, Fn, double-tap and mouse-button
/// shortcuts. System Settings lists it under Input Monitoring. Carbon hotkeys
/// do not need it.
///
/// This edition never posts keyboard events: App Review rejects a synthetic
/// Cmd+V under guideline 2.4.5. Text is copied to the clipboard for a manual paste.
enum AppStoreInputAccess {
    static let inputMonitoringSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
    )

    /// Whether the app may observe keyboard and mouse events of other apps.
    static var canListenToEvents: Bool {
        CGPreflightListenEventAccess()
    }

    static var listenEventSettingsName: String {
        localizedAppText("Input Monitoring", de: "Eingabeüberwachung", ja: "入力監視", zh: "输入监控")
    }

    /// Feedback after text was copied.
    static var manualPasteMessage: String {
        localizedAppText(
            "Copied to clipboard. Press ⌘V to paste.",
            de: "In die Zwischenablage kopiert. Füge den Text mit ⌘V ein.",
            ja: "クリップボードにコピーしました。⌘V で貼り付けてください。",
            zh: "已复制到剪贴板。按 ⌘V 粘贴。",
            es: "Copiado en el portapapeles. Presiona ⌘V para pegar.",
            ru: "Текст скопирован в буфер обмена. Нажмите ⌘V для вставки."
        )
    }

    /// Set once access was requested in this session. macOS may apply a newly
    /// granted Input Monitoring permission only after the app restarts, so the UI
    /// then offers a restart instead of waiting forever.
    nonisolated(unsafe) private(set) static var hasRequestedListenEventAccess = false

    /// Whether requested ListenEvent access is still not in effect.
    static var listenEventAccessPending: Bool {
        hasRequestedListenEventAccess && !CGPreflightListenEventAccess()
    }

    /// Asks for ListenEvent access, opening System Settings with the same guide
    /// while it is missing.
    @MainActor
    static func requestListenEventAccess() {
        hasRequestedListenEventAccess = true
        guard !CGRequestListenEventAccess() else { return }
        openSettings(inputMonitoringSettingsURL)
        PermissionGuideController.shared.begin(kind: .inputMonitoring, isGranted: nil)
        offerRestartOnReturn { listenEventAccessPending }
    }

    nonisolated(unsafe) private static var returnObserver: NSObjectProtocol?

    /// The running process cannot notice the grant: CoreGraphics caches its
    /// answer, so only a relaunched TypeWhisper gets it. When the user comes
    /// back from System Settings, ask once whether to restart.
    @MainActor
    private static func offerRestartOnReturn(isPending: @escaping @MainActor () -> Bool) {
        if let returnObserver {
            NotificationCenter.default.removeObserver(returnObserver)
        }
        returnObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if let returnObserver {
                    NotificationCenter.default.removeObserver(returnObserver)
                }
                returnObserver = nil
                guard isPending() else { return }

                let alert = NSAlert()
                alert.messageText = localizedAppText(
                    "Did you turn on TypeWhisper?",
                    de: "Hast du TypeWhisper eingeschaltet?"
                )
                alert.informativeText = localizedAppText(
                    "macOS applies the permission after TypeWhisper restarts.",
                    de: "macOS übernimmt die Berechtigung erst nach einem Neustart von TypeWhisper."
                )
                alert.addButton(withTitle: localizedAppText("Restart TypeWhisper", de: "TypeWhisper neu starten"))
                alert.addButton(withTitle: localizedAppText("Later", de: "Später"))
                if alert.runModal() == .alertFirstButtonReturn {
                    ApplicationRelauncher.relaunch()
                }
            }
        }
    }

    private static func openSettings(_ url: URL?) {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }
}
#endif
