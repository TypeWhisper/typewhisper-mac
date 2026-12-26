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

    /// macOS did not have the shortcut when the user last pressed it in the check field.
    @Published private(set) var checkFailed = false
    @Published private var hasPremium = false

    private let hotkeyService: HotkeyService
    private let defaults: UserDefaults
    private let canListenToEvents: () -> Bool
    private var enteredHotkey: UnifiedHotkey?
    private var frontmostAppObserver: NSObjectProtocol?
    private let isKeyDown: (UInt16) -> Bool
    private let setMonitoring: @MainActor (HotkeyService, Bool) -> Void
    /// The shortcut the focused check field waits for.
    private var checkedHotkey: UnifiedHotkey?
    private var isPressed = false
    private var isConfirmed = false
    private var premiumObserver: AnyCancellable?

    init(
        hotkeyService: HotkeyService,
        premiumAccess: AnyPublisher<Bool, Never>,
        defaults: UserDefaults = .standard,
        canListenToEvents: @escaping () -> Bool = { AppStoreInputAccess.canListenToEvents },
        isKeyDown: @escaping (UInt16) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) },
        setMonitoring: @escaping @MainActor (HotkeyService, Bool) -> Void = { service, isOn in
            if isOn { service.resumeMonitoring() } else { service.suspendMonitoring() }
        }
    ) {
        self.hotkeyService = hotkeyService
        self.defaults = defaults
        self.canListenToEvents = canListenToEvents
        self.isKeyDown = isKeyDown
        self.setMonitoring = setMonitoring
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
        DictationTextService.shared.takesCheckRequest = { shared.takesCheckRequest() }
    }

    // MARK: - State

    /// The shortcut macOS has for the service as far as TypeWhisper knows.
    private var systemHotkey: UnifiedHotkey {
        get {
            defaults.data(forKey: Self.systemHotkeyDefaultsKey)
                .flatMap { try? JSONDecoder().decode(UnifiedHotkey.self, from: $0) } ?? Self.bundledHotkey
        }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.systemHotkeyDefaultsKey)
        }
    }

    private func serviceHotkey(among hotkeys: [UnifiedHotkey]) -> UnifiedHotkey? {
        guard hasPremium, hotkeys.contains(systemHotkey) else { return nil }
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

    // MARK: - System Settings

    /// While the steps are visible, TypeWhisper gives `hotkey` up whenever System Settings is in
    /// front. Otherwise it would take the key before the user can enter it there. In all other
    /// apps the shortcut keeps working, also when the user never finishes the steps.
    func beginSteps(for hotkey: UnifiedHotkey) {
        endSteps()
        enteredHotkey = hotkey
        frontmostAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            MainActor.assumeIsolated { self?.appActivated(bundleID, enteringHotkey: hotkey) }
        }
    }

    func endSteps(for hotkey: UnifiedHotkey? = nil) {
        // SwiftUI may remove the steps of the old shortcut after it added those of the new one.
        guard hotkey == nil || hotkey == enteredHotkey else { return }
        enteredHotkey = nil
        if let frontmostAppObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(frontmostAppObserver)
        }
        frontmostAppObserver = nil
        hotkeyService.releasedHotkey = nil
    }

    func appActivated(_ bundleID: String?, enteringHotkey hotkey: UnifiedHotkey) {
        hotkeyService.releasedHotkey = bundleID == "com.apple.systempreferences" ? hotkey : nil
    }

    // MARK: - Check

    func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    /// The user focused the check field. TypeWhisper leaves its shortcuts alone meanwhile, so
    /// a press reaches the field as it reaches the text field of any other app.
    func beginCheck(of hotkey: UnifiedHotkey) {
        guard checkedHotkey == nil, hasPremium, !hotkeyService.isDictationActive else { return }
        checkedHotkey = hotkey
        isPressed = false
        isConfirmed = false
        setMonitoring(hotkeyService, false)
    }

    func endCheck() {
        guard checkedHotkey != nil else { return }
        checkedHotkey = nil
        setMonitoring(hotkeyService, true)
    }

    /// Call before AppKit handles the press.
    func keyPressed(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        let relevant: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard let checkedHotkey, !isPressed, !isConfirmed, checkedHotkey.keyCode == keyCode,
              NSEvent.ModifierFlags(rawValue: checkedHotkey.modifierFlags).intersection(relevant)
                == modifiers.intersection(relevant) else { return }
        isPressed = true
        checkFailed = false
        // AppKit asks the service while it handles the press.
        DispatchQueue.main.async { [weak self] in
            guard let self, isPressed else { return }
            isPressed = false
            if !isConfirmed { checkFailed = true }
        }
    }

    /// For `DictationTextService`. A request without a press of the expected shortcut comes from
    /// another shortcut or the Services menu and proves nothing.
    func takesCheckRequest() -> Bool {
        guard let checkedHotkey else { return false }
        if isPressed, !isConfirmed {
            isConfirmed = true
            Task { await confirm(checkedHotkey) }
        }
        return true
    }

    /// Waits for the release first: with the shortcuts back on, key repeat would start a dictation.
    private func confirm(_ hotkey: UnifiedHotkey) async {
        while isKeyDown(hotkey.keyCode), checkedHotkey == hotkey {
            try? await Task.sleep(for: .milliseconds(30))
        }
        systemHotkey = hotkey
        checkFailed = false
        objectWillChange.send()
        endCheck()
        hotkeyService.updateServiceHotkey()
    }

    func hotkeysChanged() {
        checkFailed = false
    }
}
#endif
