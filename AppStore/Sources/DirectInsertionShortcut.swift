#if APPSTORE
import AppKit
import Combine

/// Makes the dictation shortcut also the shortcut of the macOS service that inserts the text
/// (`DictationTextService`), so there is only one shortcut to know.
///
/// macOS owns the shortcut of a service, and a sandboxed app cannot set it. Info.plist ships
/// one, which is the shortcut the setup recommends. Any other shortcut has to be entered in
/// System Settings once.
///
/// With Premium and a shortcut that macOS knows, `HotkeyService` does not register it with
/// Carbon, so the frontmost app gets it and asks for the text. Otherwise it stays a Carbon
/// shortcut, and the text goes to the clipboard.
@MainActor
final class DirectInsertionShortcut: ObservableObject {
    static let shared = DirectInsertionShortcut(
        hotkeyService: ServiceContainer.shared.hotkeyService,
        premiumAccess: ServiceContainer.shared.appStorePremiumService.$hasPremiumAccess.eraseToAnyPublisher()
    )

    enum Status: Equatable {
        /// Nothing to say: no Premium, no shortcut, or everything works.
        case complete
        /// Without Input Monitoring only a focused text field reacts to the shortcut.
        case textFieldsOnly
        /// The shortcut has to be entered in System Settings.
        case needsSystemSettings(UnifiedHotkey)
        /// macOS accepts no such shortcut for a service.
        case unsupported(UnifiedHotkey)
    }

    /// `NSKeyEquivalent` in Info.plist.
    static let bundledHotkey = SetupWizardDefaultHotkey.directInsertionHotkey
    static let systemHotkeyDefaultsKey = "directInsertionSystemHotkey"

    /// The last test failed.
    @Published private(set) var testFailed = false
    @Published private var hasPremium = false

    private let hotkeyService: HotkeyService
    private let defaults: UserDefaults
    private let canListenToEvents: () -> Bool
    private let isDelivered: (@MainActor (UnifiedHotkey) -> Bool)?
    private var premiumObserver: AnyCancellable?
    private var returnObserver: NSObjectProtocol?

    init(
        hotkeyService: HotkeyService,
        premiumAccess: AnyPublisher<Bool, Never>,
        defaults: UserDefaults = .standard,
        canListenToEvents: @escaping () -> Bool = { AppStoreInputAccess.canListenToEvents },
        isDelivered: (@MainActor (UnifiedHotkey) -> Bool)? = nil
    ) {
        self.hotkeyService = hotkeyService
        self.defaults = defaults
        self.canListenToEvents = canListenToEvents
        self.isDelivered = isDelivered
        hotkeyService.serviceHotkeyProvider = { [weak self] hotkeys in
            MainActor.assumeIsolated { self?.serviceHotkey(among: hotkeys) }
        }
        premiumObserver = premiumAccess.removeDuplicates().sink { [weak self] hasPremium in
            guard let self else { return }
            self.hasPremium = hasPremium
            hotkeyService.updateServiceHotkey()
        }
    }

    /// Call before `HotkeyService.setup()`, so no press is reported before the service listens.
    static func start() {
        _ = DictationTextService.shared
        _ = shared
    }

    // MARK: - State

    /// The shortcut macOS has for the service as far as TypeWhisper knows. Nil when the bundled
    /// one was replaced and no other was found.
    private var systemHotkey: UnifiedHotkey? {
        get {
            guard let data = defaults.data(forKey: Self.systemHotkeyDefaultsKey) else { return Self.bundledHotkey }
            return try? JSONDecoder().decode(UnifiedHotkey?.self, from: data)
        }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.systemHotkeyDefaultsKey)
        }
    }

    private func serviceHotkey(among hotkeys: [UnifiedHotkey]) -> UnifiedHotkey? {
        guard hasPremium, let systemHotkey, hotkeys.contains(systemHotkey) else { return nil }
        return systemHotkey
    }

    func status(for hotkeys: [UnifiedHotkey]) -> Status {
        guard hasPremium, let first = hotkeys.first else { return .complete }
        if serviceHotkey(among: hotkeys) != nil {
            return canListenToEvents() ? .complete : .textFieldsOnly
        }
        guard let candidate = hotkeys.first(where: HotkeyService.canBeServiceShortcut) else {
            return .unsupported(first)
        }
        return .needsSystemSettings(candidate)
    }

    // MARK: - Test

    /// Tests a shortcut that was just recorded.
    func hotkeysChanged(to hotkeys: [UnifiedHotkey]) {
        testFailed = false
        guard case .needsSystemSettings(let hotkey) = status(for: hotkeys) else { return }
        // The recorder still has to finish its own key event.
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard hotkeyService.dictationHotkeys.contains(hotkey) else { return }
            _ = test(hotkey)
        }
    }

    /// Tests on request of the user and says when the shortcut does not arrive.
    func check(_ hotkey: UnifiedHotkey) {
        testFailed = !test(hotkey)
    }

    func openSystemSettings(for hotkey: UnifiedHotkey) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
        removeReturnObserver()
        returnObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, self.hotkeyService.dictationHotkeys.contains(hotkey) else { return }
                if self.test(hotkey) { self.removeReturnObserver() }
            }
        }
    }

    private func removeReturnObserver() {
        if let returnObserver { NotificationCenter.default.removeObserver(returnObserver) }
        returnObserver = nil
    }

    /// Whether macOS knows the shortcut. Only runs after an action of the user: if the service
    /// of another app has the same shortcut, the test calls that service.
    private func test(_ hotkey: UnifiedHotkey) -> Bool {
        guard hasPremium, !hotkeyService.isDictationActive else { return false }
        let delivered = isDelivered?(hotkey) ?? sendToTextField(hotkey)
        if delivered {
            systemHotkey = hotkey
            testFailed = false
        } else if systemHotkey == hotkey {
            systemHotkey = nil
        }
        objectWillChange.send()
        hotkeyService.updateServiceHotkey()
        return delivered
    }

    /// Hands the key to a text field of TypeWhisper's own window. The event goes straight to
    /// `NSApp` and is never posted, so neither the system nor another app sees a key. AppKit
    /// then asks the service that macOS has for this key, as any other app does.
    private func sendToTextField(_ hotkey: UnifiedHotkey) -> Bool {
        guard let window = NSApp.keyWindow, let contentView = window.contentView,
              let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: hotkey.keyCode, keyDown: true) else {
            return false
        }
        var flags = CGEventFlags(rawValue: UInt64(hotkey.modifierFlags))
        if HotkeyRecorderView.functionKeyCodes.contains(hotkey.keyCode) { flags.insert(.maskSecondaryFn) }
        keyDown.flags = flags
        guard let event = NSEvent(cgEvent: keyDown) else { return false }

        let previousResponder = window.firstResponder
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        field.alphaValue = 0
        contentView.addSubview(field)
        hotkeyService.suspendMonitoring()
        defer {
            window.makeFirstResponder(previousResponder)
            field.removeFromSuperview()
            hotkeyService.resumeMonitoring()
        }
        window.makeFirstResponder(field)
        return DictationTextService.shared.isShortcutDelivered { NSApp.sendEvent(event) }
    }
}
#endif
