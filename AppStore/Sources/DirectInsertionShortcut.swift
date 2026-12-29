#if APPSTORE
import AppKit
import Combine

/// Makes the dictation shortcut also the shortcut of a macOS service that inserts the text
/// (`DictationTextService`), so there is only one shortcut to know and no step in System
/// Settings.
///
/// For a shortcut in `InsertionKey.all`, TypeWhisper starts the app of that key. The launch
/// makes macOS read its service, which takes a few seconds. Apps
/// that were open before may still use their old list of services, so they count as ready only
/// after a restart.
///
/// Where the frontmost app knows the key, `HotkeyService` does not register it with Carbon, so
/// that app gets it and asks for the text. Everywhere else it stays a Carbon shortcut, and the
/// text goes to the clipboard.
///
/// macOS keeps a key it has read once, also after the user chose another one, and a sandboxed
/// app cannot take it back. Only chosen keys are therefore ever started.
@MainActor
final class DirectInsertionShortcut: ObservableObject {
    static let shared = DirectInsertionShortcut(
        hotkeyService: ServiceContainer.shared.hotkeyService,
        premiumAccess: ServiceContainer.shared.appStorePremiumService.$hasPremiumAccess.eraseToAnyPublisher()
    )

    /// What the shared instance does outside this process.
    struct System {
        var startApp: @MainActor (InsertionKey) -> Void
        /// Tells the apps of all other keys to quit.
        var announceKeyInUse: @MainActor (InsertionKey?) -> Void
        /// Whether macOS has the service of the key. Blocks until the key's app has answered.
        var knowsService: @MainActor (InsertionKey) -> Bool
        var frontmostAppLaunchDate: @MainActor () -> Date?
        var now: () -> Date
        var sleep: (Duration) async throws -> Void
    }

    enum Status: Equatable {
        /// Nothing to say: no Premium, no shortcut, or everything works.
        case complete
        /// macOS does not have the shortcut yet. Until then, dictations are copied.
        case preparing(UnifiedHotkey)
        /// The shortcut is none of the insertion keys.
        case unsupported(UnifiedHotkey)
    }

    static let registrationsDefaultsKey = "directInsertionKeyRegistrations"
    /// How long a key of an earlier launch counts as ready although macOS does not find it.
    static let recheckLimit: TimeInterval = 30

    /// The key the user chose another one for since the launch. macOS keeps it.
    @Published private(set) var replacedKey: InsertionKey?
    /// The last key whose app was started.
    private var startedKey: InsertionKey?
    /// When macOS had the service of a key for the first time, by key ID.
    @Published private var registrations: [String: Date]
    @Published private var hasPremium = false

    private let hotkeyService: HotkeyService
    private let defaults: UserDefaults
    private let system: System
    private(set) var keyInUse: InsertionKey?
    private var checkTask: Task<Void, Never>?
    private var frontmostAppTask: Task<Void, Never>?
    private var premiumObserver: AnyCancellable?
    private var activationObserver: AnyCancellable?

    init(
        hotkeyService: HotkeyService,
        premiumAccess: AnyPublisher<Bool, Never>,
        defaults: UserDefaults = .standard,
        system: System = .live
    ) {
        self.hotkeyService = hotkeyService
        self.defaults = defaults
        self.system = system
        registrations = defaults.dictionary(forKey: Self.registrationsDefaultsKey) as? [String: Date] ?? [:]
        // HotkeyService asks whenever the shortcuts change.
        hotkeyService.serviceHotkeyProvider = { [weak self] hotkeys in
            MainActor.assumeIsolated {
                self?.useKey(among: hotkeys)
                return self?.serviceHotkey(among: hotkeys)
            }
        }
        premiumObserver = premiumAccess.removeDuplicates().sink { [weak self] hasPremium in
            guard let self else { return }
            self.hasPremium = hasPremium
            useKey(among: hotkeyService.dictationHotkeys)
            hotkeyService.updateServiceHotkey()
        }
        activationObserver = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.frontmostAppChanged() }
            }
    }

    deinit {
        checkTask?.cancel()
        frontmostAppTask?.cancel()
    }

    /// Call before `HotkeyService.setup()`, so no press is reported before the service listens.
    static func start() {
        guard !AppConstants.isRunningTests else { return }
        InsertionKeyRequests.receive(appGroup: System.appGroup) { keyID, pasteboard in
            // The app of an earlier key: macOS starts it, because it keeps that key.
            guard keyID == shared.keyInUse?.id else {
                System.live.announceKeyInUse(shared.keyInUse)
                return
            }
            DictationTextService.shared.answerRequest(on: pasteboard)
        }
        observePresses()
    }

    static func observePresses() {
        _ = shared
        // Listens for presses that HotkeyService reports. Without it, the request of the first
        // press would count as a second press and stop the dictation.
        _ = DictationTextService.shared
    }

    // MARK: - State

    private func isReady(_ key: InsertionKey) -> Bool { registrations[key.id] != nil }

    private func serviceHotkey(among hotkeys: [UnifiedHotkey]) -> UnifiedHotkey? {
        guard hasPremium, let keyInUse, let registration = registrations[keyInUse.id],
              // An app that was open before may still use its old list of services.
              let launchDate = system.frontmostAppLaunchDate(), launchDate > registration
        else { return nil }
        return hotkeys.first { InsertionKey.matching($0) == keyInUse }
    }

    func status(for hotkeys: [UnifiedHotkey]) -> Status {
        guard hasPremium, let first = hotkeys.first else { return .complete }
        guard let hotkey = hotkeys.first(where: { InsertionKey.matching($0) != nil }),
              let key = InsertionKey.matching(hotkey) else { return .unsupported(first) }
        return isReady(key) ? .complete : .preparing(hotkey)
    }

    /// The replaced key, unless one of `hotkeys` still records with it.
    func replacedKey(for hotkeys: [UnifiedHotkey]) -> InsertionKey? {
        hotkeys.contains { InsertionKey.matching($0) == replacedKey } ? nil : replacedKey
    }

    /// Whether text goes to the clipboard only because the frontmost app was open before macOS
    /// had the key.
    var frontmostAppNeedsRestart: Bool {
        guard hasPremium, let keyInUse, let registration = registrations[keyInUse.id],
              let launchDate = system.frontmostAppLaunchDate() else { return false }
        return launchDate <= registration
    }

    /// Second line of the message that the text was copied, when a restart of the frontmost app
    /// is all that is missing.
    static var restartMessage: String? {
        guard shared.frontmostAppNeedsRestart,
              let app = NSWorkspace.shared.frontmostApplication, app != .current,
              let name = app.localizedName else { return nil }
        return localizedAppText(
            "Restart \(name) once to insert directly.",
            de: "Starte \(name) einmal neu, um direkt einzufügen.",
            ja: "直接入力するには、\(name) を一度再起動してください。",
            zh: "重新启动一次 \(name) 即可直接插入。",
            es: "Reinicia \(name) una vez para insertar directamente.",
            ru: "Перезапустите \(name) один раз, чтобы вставлять напрямую."
        )
    }

    private func setRegistration(_ date: Date?, for key: InsertionKey) {
        registrations[key.id] = date
        defaults.set(registrations, forKey: Self.registrationsDefaultsKey)
        hotkeyService.updateServiceHotkey()
    }

    // MARK: - Key in use

    private func useKey(among hotkeys: [UnifiedHotkey]) {
        let key = hasPremium ? hotkeys.lazy.compactMap(InsertionKey.matching).first : nil
        guard key != keyInUse else { return }
        keyInUse = key
        checkTask?.cancel()
        system.announceKeyInUse(key)
        let hasPremium = hasPremium
        // SwiftUI may be updating when the shortcuts change.
        checkTask = Task { [weak self] in
            // Another key may have been chosen before this runs.
            guard let self, !Task.isCancelled else { return }
            if hasPremium, let startedKey { replacedKey = startedKey }
            if replacedKey == key { replacedKey = nil }
            guard let key else { return }
            startedKey = key
            system.startApp(key)
            await check(key)
        }
    }

    /// Asks macOS until it has the service. A key from an earlier launch counts as ready
    /// meanwhile, unless macOS does not find it within `recheckLimit`.
    private func check(_ key: InsertionKey) async {
        let start = system.now()
        while !Task.isCancelled {
            let elapsed = system.now().timeIntervalSince(start)
            do {
                try await system.sleep(elapsed < 60 ? .milliseconds(500) : .seconds(5))
            } catch { return }
            // The check blocks the main thread for a moment.
            guard !hotkeyService.isDictationActive else { continue }
            guard system.knowsService(key) else {
                if elapsed >= Self.recheckLimit, isReady(key) { setRegistration(nil, for: key) }
                continue
            }
            if !isReady(key) { setRegistration(system.now(), for: key) }
            return
        }
    }

    private func frontmostAppChanged() {
        frontmostAppTask?.cancel()
        frontmostAppTask = Task { [weak self] in
            // Carbon would not report the release of a shortcut that is held now.
            while let self, hotkeyService.activeDictationAwaitsRelease {
                do { try await system.sleep(.milliseconds(50)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.hotkeyService.updateServiceHotkey()
        }
    }
}

extension DirectInsertionShortcut.System {
    static let appGroup = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String ?? ""

    @MainActor static let live = DirectInsertionShortcut.System(
        startApp: { key in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: key.appURL, configuration: configuration)
        },
        announceKeyInUse: { key in
            DistributedNotificationCenter.default().postNotificationName(
                InsertionKeyMessage.keyInUseNotification(appGroup: appGroup),
                object: key?.id ?? "",
                userInfo: nil,
                deliverImmediately: true
            )
        },
        knowsService: { key in
            let pasteboard = NSPasteboard.withUniqueName()
            defer { pasteboard.releaseGlobally() }
            pasteboard.setData(Data([1]), forType: InsertionKeyMessage.checkType)
            return NSPerformService(key.serviceName, pasteboard) && pasteboard.string(forType: .string) == key.id
        },
        frontmostAppLaunchDate: { NSWorkspace.shared.frontmostApplication.flatMap { launchDate(of: $0.processIdentifier) } },
        now: { Date() },
        sleep: { try await Task.sleep(for: $0) }
    )

    /// `NSRunningApplication.launchDate` is nil for login items and other apps that macOS
    /// started without LaunchServices.
    private static func launchDate(of processID: pid_t) -> Date? {
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processID]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }
}
#endif
