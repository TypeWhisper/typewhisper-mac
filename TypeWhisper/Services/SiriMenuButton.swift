#if !APPSTORE
import AppKit
import ApplicationServices
import Combine
import os

/// Activates the same menu extra Apple documents for invoking Siri. This is deliberately
/// best effort: the public AX API does not promise a particular Siri interface or input mode.
enum SiriMenuButton {
    private static let hosts = [
        "com.apple.systemuiserver": "/System/Library/CoreServices/SystemUIServer.app",
        "com.apple.controlcenter": "/System/Library/CoreServices/ControlCenter.app",
    ]
    private static let queue = DispatchQueue(label: "com.typewhisper.siri-menu", qos: .userInitiated)

    // AXUIElement is immutable in our code; AX calls are performed on the serial queue.
    private struct Target: @unchecked Sendable { let element: AXUIElement }

    /// This clock starts when output is safe and activation is requested, not at
    /// the beginning of a long hold that may legitimately wait for transcription.
    struct ActivationWindow: Sendable {
        let startedAt: UInt64
        let foregroundPID: pid_t
        let foregroundGeneration: UInt64

        func isCurrent(now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
            now >= startedAt && now - startedAt <= 1_000_000_000
        }

        func matchesForeground(pid: pid_t?, generation: UInt64) -> Bool {
            foregroundPID == pid && foregroundGeneration == generation
        }
    }

    @MainActor private static var foregroundGeneration: UInt64 = 0

    @MainActor
    static func foregroundApplicationChanged() {
        foregroundGeneration &+= 1
    }

    @MainActor
    static func activateIfAvailable(whileAllowed: @escaping @MainActor @Sendable () -> Bool) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let window = ActivationWindow(
            startedAt: DispatchTime.now().uptimeNanoseconds,
            foregroundPID: pid,
            foregroundGeneration: foregroundGeneration
        )
        let allowed: @MainActor @Sendable () -> Bool = {
            window.isCurrent()
                && window.matchesForeground(pid: NSWorkspace.shared.frontmostApplication?.processIdentifier, generation: foregroundGeneration)
                && whileAllowed()
        }
        queue.async {
            guard window.isCurrent(), let target = findMenuButton(within: window), window.isCurrent() else { return }
            DispatchQueue.main.async {
                guard allowed() else { return }
                let monitor = SiriPanelMonitor.shared
                monitor.confirmPresentationIfIdle(whileAllowed: allowed) { token in
                    guard let token else { return }
                    queue.async {
                        // Menu lookup and AX confirmation are asynchronous. Recheck
                        // the gesture and its exclusive presentation token just
                        // before the single AXPress.
                        guard DispatchQueue.main.sync(execute: {
                            allowed() && monitor.permitsPresentationDispatch(token)
                        }), window.isCurrent() else {
                            DispatchQueue.main.async { monitor.finishedPresentation(token, result: .failure) }
                            return
                        }
                        let result = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
                        DispatchQueue.main.async { monitor.finishedPresentation(token, result: result) }
                    }
                }
            }
        }
    }

    /// The brand name is the same in English, German, Spanish, Japanese, Russian,
    /// and Chinese. Some system versions have no AXIdentifier at all.
    static func matchesMenuItem(role: String?, title: String?, description: String?, actions: [String]) -> Bool {
        guard role == kAXMenuBarItemRole, actions.contains(kAXPressAction) else { return false }
        let names = [title, description].compactMap { $0 }.filter { !$0.isEmpty }
        return names.contains("Siri") // Exact; never match a "Siri Shortcuts" menu.
    }

    static func isSystemHost(id: String?, path: String?) -> Bool {
        guard let id, let path else { return false }
        return hosts[id] == path
    }

    /// Some menu extras are hosted by SystemUIServer but expose a remote AX owner.
    /// Only the system Siri process is a valid remote owner for this one.
    static func isSiriProcess(id: String?, path: String?) -> Bool {
        id == "com.apple.Siri" && path == "/System/Library/CoreServices/Siri.app"
    }

    private static func findMenuButton(within window: ActivationWindow) -> Target? {
        // Do not request permission on a key press, inspect unrelated applications,
        // alter the user's menu bar, or launch an app as a fallback.
        guard AXIsProcessTrusted() else { return nil }
        var found: Target?
        for id in hosts.keys {
            for host in NSRunningApplication.runningApplications(withBundleIdentifier: id) {
                guard window.isCurrent() else { return nil }
                guard isSystemHost(id: host.bundleIdentifier, path: host.bundleURL?.standardizedFileURL.path) else { continue }
                let application = AXUIElementCreateApplication(host.processIdentifier)
                AXUIElementSetMessagingTimeout(application, 0.15)
                guard let extra = attribute(application, kAXExtrasMenuBarAttribute),
                      CFGetTypeID(extra) == AXUIElementGetTypeID() else { continue }
                let menu = unsafeDowncast(extra, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(menu, 0.15)
                guard window.isCurrent() else { return nil }
                guard let children = attribute(menu, kAXChildrenAttribute) as? [AXUIElement] else { continue }
                for child in children {
                    guard window.isCurrent() else { return nil }
                    AXUIElementSetMessagingTimeout(child, 0.15)
                    guard attribute(child, kAXRoleAttribute) as? String == kAXMenuBarItemRole else { continue }
                    let title = attribute(child, kAXTitleAttribute) as? String
                    let description = attribute(child, kAXDescriptionAttribute) as? String
                    guard title == "Siri" || description == "Siri" else { continue }
                    var pid: pid_t = 0
                    guard AXUIElementGetPid(child, &pid) == .success else { continue }
                    if pid != host.processIdentifier {
                        guard let owner = NSRunningApplication(processIdentifier: pid),
                              isSiriProcess(id: owner.bundleIdentifier, path: owner.bundleURL?.standardizedFileURL.path) else { continue }
                    }
                    var actions: CFArray?
                    guard AXUIElementCopyActionNames(child, &actions) == .success,
                          matchesMenuItem(role: kAXMenuBarItemRole, title: title, description: description,
                                          actions: actions as? [String] ?? []) else { continue }
                    // If the system reports two distinct matching menu items, do not guess.
                    if let found, !CFEqual(found.element, child) { return nil }
                    found = Target(element: child)
                }
            }
        }
        return window.isCurrent() ? found : nil
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }
}

/// macOS hosts the Siri overlay in Notification Center. Its process, window layer
/// and AXSystemDialog role are shared with ordinary notifications. Match only
/// the system host's Siri group, without reading titles, values or speech.
@MainActor
final class SiriPanelMonitor: ObservableObject {
    static let shared = SiriPanelMonitor()
    private init(observeSnapshot: @escaping @Sendable (pid_t) -> Snapshot = { SiriPanelMonitor.observe(pid: $0) }) {
        self.observeSnapshot = observeSnapshot
    }
    private let observeSnapshot: @Sendable (pid_t) -> Snapshot
#if DEBUG
    private var testSubscriptionComplete: Bool?
    convenience init(testingSnapshot: Snapshot, subscriptionComplete: Bool,
                     observe: @escaping @Sendable (pid_t) -> Snapshot) {
        self.init(observeSnapshot: observe)
        testSubscriptionComplete = subscriptionComplete
        enabled = true
        pid = 0
        state.withLock { $0.update(testingSnapshot, scanStartedAt: DispatchTime.now().uptimeNanoseconds) }
        lastSnapshot = testingSnapshot
    }
#endif
    private var subscriptionIsComplete: Bool {
#if DEBUG
        if let testSubscriptionComplete { return testSubscriptionComplete }
#endif
        return registration?.complete == true
    }
    enum Route: Sendable { case typeWhisper, visible, consume }
    enum Snapshot: Sendable { case hidden, visible, unavailable }
    enum RefreshCause { case systemInterfaceChanged, verifySnapshot }

    // This watchdog bounds only an unconfirmed AXPress, not the length of a Siri
    // session. Even after it expires, an actual new idle snapshot is required.
    nonisolated static let presentationWatchdog: UInt64 = 2_000_000_000
    struct State {
        private var last: Route = .consume
        private(set) var pending: UInt64?
        var route: Route { pending == nil ? last : .consume }

        mutating func beginPresentation(at now: UInt64) -> Bool {
            guard route == .typeWhisper else { return false }
            pending = now
            return true
        }

        /// A token reserves the presentation, but a subsequent AX notification
        /// or read failure can invalidate the last trusted hidden observation.
        func permitsPresentationDispatch(_ token: UInt64) -> Bool {
            pending == token && last == .typeWhisper
        }

        mutating func failedPresentation(at token: UInt64) {
            guard pending == token else { return }
            pending = nil
            last = .consume
        }

        mutating func beginRefresh(_ cause: RefreshCause) {
            // A timer is not a change to Siri. Keep the last confirmed state
            // usable while an idle fallback scan or launch watchdog runs.
            if cause == .systemInterfaceChanged, last == .typeWhisper { last = .consume }
        }

        /// A superseded hidden sample cannot authorize a recording. A positive
        /// observation still vetoes *this* tap, even if a newer scan already
        /// indicates Siri was dismissed.
        mutating func completeScan(_ observed: Snapshot, scanStartedAt now: UInt64, current: Bool) -> Bool? {
            guard current || observed == .visible else { return nil }
            update(observed, scanStartedAt: now)
            return observed == .hidden && route == .typeWhisper
        }

        mutating func update(_ observed: Snapshot, scanStartedAt now: UInt64) {
            switch observed {
            case .visible:
                pending = nil
                last = .visible
            case .unavailable:
                // Never send a physical microphone gesture to Apple Dictation
                // while this experimental shortcut owns it. A fresh, trusted
                // hidden snapshot is required before TypeWhisper can start.
                last = .consume
            case .hidden:
                if let pending, now >= pending, now - pending >= SiriPanelMonitor.presentationWatchdog {
                    self.pending = nil
                }
                last = .typeWhisper
            }
        }
    }

    private nonisolated static let hostID = "com.apple.notificationcenterui"
    private static let hostPath = "/System/Library/CoreServices/NotificationCenter.app"
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.typewhisper.siri-panel", qos: .userInitiated)
    private var workspaceSubscriptions: [NSObjectProtocol] = []

    /// AX registration and snapshots run on the worker queue. Adding or removing
    /// the final run-loop source on main involves no call to the remote AX server.
    private struct Registration: @unchecked Sendable {
        let observer: AXObserver
        let complete: Bool
    }
    private var registration: Registration?
    private var pid: pid_t?
    private var epoch: UInt64 = 0
    private var revision: UInt64 = 0
    private var scanning = false
    private var enabled = false
    private var retry: DispatchWorkItem?
    private var failures = 0
    private var pendingTap: (deadline: UInt64, finish: @Sendable (Bool) -> Void)?
    @Published private(set) var lastSnapshot: Snapshot?
    private var lastRequestedRefresh: UInt64 = 0

    /// A blocked gesture may request a new observation, but never retroactively
    /// starts a dictation. Avoid invalidating an in-flight sample or flooding AX.
    func requestRefreshForBlockedPress() {
        guard enabled, !scanning, routeForPress() != .typeWhisper else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now - lastRequestedRefresh >= 500_000_000 else { return }
        lastRequestedRefresh = now
        if pid == nil { attach() } else { refresh() }
    }

    /// A cached hidden snapshot decides ownership of the press, not whether an
    /// action may start. Even a complete AX subscription can miss an external
    /// Siri presentation. Verify on demand instead of polling an idle host or
    /// performing AX IPC on the hotkey event thread.
    func confirmHiddenForTap(_ finish: @escaping @Sendable (Bool) -> Void) {
        finishPendingTap(confirmed: false)
        guard enabled, routeForPress() == .typeWhisper else { finish(false); return }
        // Never start late after an unresponsive AX host or main-thread stall.
        let deadline = DispatchTime.now().uptimeNanoseconds + 500_000_000
        pendingTap = (deadline, finish)
        DispatchQueue.main.asyncAfter(deadline: .init(uptimeNanoseconds: deadline)) { [weak self] in
            guard let self, self.pendingTap?.deadline == deadline else { return }
            self.finishPendingTap(confirmed: false)
        }
        // Invalidate any scan begun before this request. A superseded positive
        // sample is still enough to veto the press.
        refresh()
    }

    /// The same fresh-window check protects a held-key Siri request. If the
    /// gesture, audio capture, or settings change while waiting, do not acquire
    /// a presentation token or send an accessibility action.
    func confirmPresentationIfIdle(
        whileAllowed: @escaping @MainActor @Sendable () -> Bool,
        finish: @escaping @MainActor @Sendable (UInt64?) -> Void
    ) {
        guard whileAllowed() else { finish(nil); return }
        confirmHiddenForTap { [weak self] confirmed in
            MainActor.assumeIsolated {
                guard confirmed, let self, whileAllowed() else { finish(nil); return }
                finish(self.beginPresentationIfIdle())
            }
        }
    }

    func permitsPresentationDispatch(_ token: UInt64) -> Bool {
        state.withLock { $0.permitsPresentationDispatch(token) }
    }

    private func finishPendingTap(confirmed: Bool) {
        guard let tap = pendingTap else { return }
        pendingTap = nil
        tap.finish(confirmed && DispatchTime.now().uptimeNanoseconds <= tap.deadline)
    }

    nonisolated func routeForPress() -> Route { state.withLock { $0.route } }

    /// The event tap cannot wait even for a snapshot currently being updated.
    nonisolated func routeForTap() -> Route { state.withLockIfAvailable { $0.route } ?? .consume }

    private func beginPresentationIfIdle() -> UInt64? {
        let now = DispatchTime.now().uptimeNanoseconds
        guard state.withLock({ $0.beginPresentation(at: now) }) else { return nil }
        DispatchQueue.main.asyncAfter(deadline: .init(uptimeNanoseconds: now + Self.presentationWatchdog)) { [weak self] in
            guard let self, self.state.withLock({ $0.pending == now }) else { return }
            self.refresh()
        }
        return now
    }

    func finishedPresentation(_ token: UInt64, result: AXError) {
        // A timeout can mean the system already pressed the item; never retry the
        // action. Other errors definitively failed and can trigger a fresh snapshot.
        guard result != .success, result != .cannotComplete,
              state.withLock({ $0.pending == token }) else { return }
        state.withLock { $0.failedPresentation(at: token) }
        refresh()
    }

    func setEnabled(_ next: Bool) {
        guard next != enabled else { return }
        enabled = next
        let center = NSWorkspace.shared.notificationCenter
        workspaceSubscriptions.forEach(center.removeObserver)
        workspaceSubscriptions.removeAll()
        if next {
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
                workspaceSubscriptions.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          app.bundleIdentifier == Self.hostID else { return }
                    MainActor.assumeIsolated { self?.attach() }
                })
            }
        }
        attach()
    }

    private func attach() {
        finishPendingTap(confirmed: false)
        epoch &+= 1
        revision &+= 1
        retry?.cancel()
        retry = nil
        failures = 0
        if let registration {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(registration.observer), .commonModes)
        }
        registration = nil
        pid = nil
        state.withLock { $0 = State() }
        lastSnapshot = nil
        guard enabled else { return }
        guard let host = NSRunningApplication.runningApplications(withBundleIdentifier: Self.hostID).first(where: {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == Self.hostPath
        }) else {
            // Workspace launch notifications reattach if the system host returns.
            state.withLock { $0.update(.unavailable, scanStartedAt: DispatchTime.now().uptimeNanoseconds) }
            lastSnapshot = .unavailable
            return
        }
        let hostPID = host.processIdentifier
        pid = hostPID
        subscribe(pid: hostPID)
        refresh()
    }

    private func subscribe(pid: pid_t) {
        let token = epoch
        queue.async { [weak self] in
            guard let self else { return }
            let candidate = Self.register(pid: pid)
            DispatchQueue.main.async {
                guard self.epoch == token, let candidate else { return }
                if let previous = self.registration {
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(previous.observer), .commonModes)
                }
                self.registration = candidate
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(candidate.observer), .commonModes)
                self.refresh() // includes changes that happened during subscription
            }
        }
    }

    nonisolated static func subscriptionCompleteness(_ results: [AXError]) -> Bool? {
        guard results.contains(.success) else { return nil }
        return results.allSatisfy { $0 == .success }
    }

    private nonisolated static func register(pid: pid_t) -> Registration? {
        guard AXIsProcessTrusted() else { return nil }
        var result: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, _ in
            // This source is installed exclusively on the main run loop.
            MainActor.assumeIsolated { SiriPanelMonitor.shared.refresh(.systemInterfaceChanged) }
        }, &result) == .success, let result else { return nil }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        let names = [kAXWindowCreatedNotification, kAXLayoutChangedNotification, kAXUIElementDestroyedNotification]
        let added = names.map { AXObserverAddNotification(result, root, $0 as CFString, nil) }
        // Keep supported notifications. A missing notification must not prevent
        // an independent snapshot on this OS or after a permission change.
        return subscriptionCompleteness(added).map { Registration(observer: result, complete: $0) }
    }

    private func refresh(_ cause: RefreshCause = .verifySnapshot) {
        guard let pid else { return }
        revision &+= 1
        state.withLock { $0.beginRefresh(cause) }
        guard !scanning else { return }
        scanning = true
        let requested = revision
        let token = epoch
        queue.async { [weak self] in
            let began = DispatchTime.now().uptimeNanoseconds
            guard let observe = self?.observeSnapshot else { return }
            let observed = observe(pid)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scanning = false
                guard self.epoch == token else { self.refresh(); return }
                let current = self.revision == requested
                let decision = self.state.withLock { $0.completeScan(observed, scanStartedAt: began, current: current) }
                if let decision { self.finishPendingTap(confirmed: decision) }
                guard current else { self.refresh(); return }
                if self.lastSnapshot != observed { self.lastSnapshot = observed }
                self.scheduleRecovery(after: observed, pid: pid)
            }
        }
    }

    /// Hidden, fully subscribed state is event-driven. While Siri is visible,
    /// also poll for dismissal: supported notifications do not guarantee that
    /// every overlay transition will emit one on the root element.
    /// Permission/IPC failures back off to 8 s.
    private func scheduleRecovery(after snapshot: Snapshot, pid: pid_t) {
        guard let delay = Self.recoveryDelay(snapshot: snapshot, complete: subscriptionIsComplete,
                                             failures: failures) else {
            retry?.cancel()
            retry = nil
            failures = 0
            return
        }
        if snapshot == .unavailable { failures = min(failures + 1, 4) } else { failures = 0 }
        guard retry == nil else { return }
        let token = epoch
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == token else { return }
            self.retry = nil
            if self.registration == nil { self.subscribe(pid: pid) }
            self.refresh()
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    nonisolated static func recoveryDelay(snapshot: Snapshot, complete: Bool, failures: Int) -> Double? {
        if snapshot == .unavailable { return min(8, 0.5 * Double(1 << min(max(failures, 0), 4))) }
        if snapshot == .visible { return 0.5 }
        return complete ? nil : 0.5
    }

    private nonisolated static func observe(pid: pid_t) -> Snapshot {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.15)
        var windows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &windows) == .success,
              let windows = windows as? [AXUIElement] else { return .unavailable }
        var uncertain = false
        for window in windows {
            guard string(window, kAXSubroleAttribute, uncertain: &uncertain) == kAXSystemDialogSubrole else { continue }
            let snapshot = scanContainers(
                window,
                children: { element -> [AXUIElement]? in
                    var result: CFTypeRef?
                    switch AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &result) {
                    case .success: return result as? [AXUIElement]
                    case .noValue, .attributeUnsupported: return []
                    default: return nil
                    }
                },
                role: { string($0, kAXRoleAttribute, uncertain: &uncertain) },
                identifier: { string($0, kAXIdentifierAttribute, uncertain: &uncertain) }
            )
            if snapshot == .visible { return .visible }
            if snapshot == .unavailable { uncertain = true }
        }
        return uncertain ? .unavailable : .hidden
    }

    /// On macOS 27 the Siri group is four levels down. Explore containers only:
    /// text and notification lists are not part of this signal. Both depth and
    /// node budgets bound the amount of IPC per system dialog.
    nonisolated static func scanContainers<Node>(
        _ window: Node,
        children: (Node) -> [Node]?,
        role: (Node) -> String?,
        identifier: (Node) -> String?
    ) -> Snapshot {
        var frontier = [window]
        var remaining = 48
        var uncertain = false
        for _ in 0..<7 {
            guard !frontier.isEmpty else { break }
            var next: [Node] = []
            for container in frontier {
                guard let nodes = children(container) else { uncertain = true; continue }
                for child in nodes {
                    guard remaining > 0 else { uncertain = true; break }
                    remaining -= 1
                    let childRole = role(child)
                    guard childRole == kAXGroupRole || childRole == kAXScrollAreaRole else { continue }
                    if isSiriGroup(role: childRole, identifier: identifier(child)) { return .visible }
                    next.append(child)
                }
            }
            frontier = next
        }
        return uncertain || !frontier.isEmpty ? .unavailable : .hidden
    }

    nonisolated static func isSiriGroup(role: String?, identifier: String?) -> Bool {
        role == kAXGroupRole && identifier == "SiriWindow"
    }

    private nonisolated static func string(_ element: AXUIElement, _ attribute: String, uncertain: inout Bool) -> String? {
        var result: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &result) {
        case .success: return result as? String
        case .noValue, .attributeUnsupported: return nil
        default: uncertain = true; return nil
        }
    }
}

#endif
