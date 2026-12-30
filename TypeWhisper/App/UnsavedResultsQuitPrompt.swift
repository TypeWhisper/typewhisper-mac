import AppKit
import Carbon

/// Asks before the user quits TypeWhisper while results on the Speakers page are neither
/// saved in History nor exported. A restart, an update, logging out and shutting down never wait
/// for an answer.
@MainActor
enum UnsavedResultsQuitPrompt {
    enum Request: Equatable {
        /// Quit in a menu, its shortcut, or the Dock.
        case user
        /// A quit that another process or TypeWhisper itself started.
        case system
    }

    /// Set while TypeWhisper restarts itself.
    static var isRelaunching = false

    static func shouldAsk(request: Request, unexportedCount: Int) -> Bool {
        request == .user && unexportedCount > 0
    }

    /// The parts of a quit Apple event that tell who asked.
    struct QuitEvent {
        /// Set by the login window when the user logs out, restarts or shuts down.
        let hasReason: Bool
        let senderBundleIdentifier: String?

        init(hasReason: Bool = false, senderBundleIdentifier: String?) {
            self.hasReason = hasReason
            self.senderBundleIdentifier = senderBundleIdentifier
        }

        /// The quit event TypeWhisper is handling right now, or nil.
        static var current: QuitEvent? {
            guard let event = NSAppleEventManager.shared().currentAppleEvent,
                  event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication else { return nil }
            let sender = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
            return QuitEvent(
                hasReason: event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil,
                senderBundleIdentifier: sender.flatMap(NSRunningApplication.init(processIdentifier:))?.bundleIdentifier
            )
        }
    }

    /// Quit in the app's own menus arrives without an Apple event. The Dock sends one, as
    /// do the updater, the login window or a script, but only the Dock's is the user's click.
    static func request(for event: QuitEvent?, isRelaunching: Bool) -> Request {
        guard !isRelaunching else { return .system }
        guard let event else { return .user }
        return !event.hasReason && event.senderBundleIdentifier == "com.apple.dock" ? .user : .system
    }

    static func unexportedCount(in coordinator: SpeakerTranscriptCoordinator) -> Int {
        coordinator.unsavedRecords.filter { !coordinator.isExported($0) }.count
    }

    /// Returns true when TypeWhisper may quit now.
    static func confirmQuit(coordinator: SpeakerTranscriptCoordinator) -> Bool {
        let count = unexportedCount(in: coordinator)
        guard shouldAsk(
            request: request(for: .current, isRelaunching: isRelaunching),
            unexportedCount: count
        ) else { return true }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String.localizedStringWithFormat(
            String(localized: "speakers.unsaved.quit.title"),
            Int64(count)
        )
        alert.informativeText = String(localized: "speakers.unsaved.quit.message")
        alert.addButton(withTitle: String(localized: "speakers.unsaved.quit.show"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        let quit = alert.addButton(withTitle: String(localized: "speakers.unsaved.quit.confirm"))
        quit.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            SettingsNavigationCoordinator.shared.showUnsavedSpeakerResults()
            ManagedAppWindowOpener.shared.open(id: "settings")
            return false
        case .alertThirdButtonReturn:
            return true
        default:
            return false
        }
    }
}
