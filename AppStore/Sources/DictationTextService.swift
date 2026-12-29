#if APPSTORE
import AppKit

/// Inserts dictated text through a macOS service, without Accessibility.
///
/// macOS hands the shortcut of a service to the frontmost app. That app asks the service for
/// text and inserts the answer itself, so TypeWhisper neither posts key events nor writes into
/// the field, and the clipboard stays as it is. Without a focused text field the app does not
/// ask, and nothing happens. The service belongs to the app of the chosen key, which passes the
/// request on (`InsertionKeyRequests`).
///
/// The target app ignores the keyboard until its request is answered. A request therefore only
/// stays open while the shortcut is held or while the text is transcribed:
///
/// - A short press starts a dictation and is answered with nothing. The next press stops the
///   dictation and is answered with the text.
/// - A held shortcut is answered with the text after the release.
///
/// Text that has no open request, such as after a stop with another shortcut, goes to the
/// clipboard.
///
/// The shortcut is also a dictation shortcut (`HotkeyService.serviceHotkey`). With Input
/// Monitoring, and in TypeWhisper's own windows, `HotkeyService` sees the press too and starts
/// or stops the dictation. The request then only fetches the text of that press.
@MainActor
final class DictationTextService {
    static let shared = DictationTextService(
        hotkeyService: ServiceContainer.shared.hotkeyService,
        recordingSessionID: { DictationViewModel.shared.recordingDictationSessionID },
        isProcessing: { DictationViewModel.shared.apiDictationSession(id: $0)?.status == .processing },
        answersWithText: {
            // The only insertion without a manual paste in this edition, and a Premium feature.
            ServiceContainer.shared.appStorePremiumService.hasPremiumAccess
        }
    )

    /// Ends before `NSTimeout` in Info.plist (120 s), after which the target app drops the answer.
    private static let answerTimeout: TimeInterval = 110
    /// The target app is blocked while it waits, so slow text goes to the clipboard instead.
    /// Counts from the stop, because a held shortcut keeps its request open while the user speaks.
    private static let textTimeout: TimeInterval = 30

    private let hotkeyService: HotkeyService
    private let recordingSessionID: () -> UUID?
    private let isProcessing: (UUID) -> Bool
    private let answersWithText: () -> Bool
    private let pressedModifiers: () -> NSEvent.ModifierFlags
    private let processEvents: @MainActor () -> Void
    private let uptime: () -> TimeInterval
    private let keyRepeat: () -> (delay: TimeInterval, interval: TimeInterval)
    private let isShowingModalDialog: () -> Bool

    private var isAnswering = false
    /// Set while the shortcut is still held after its request was answered. Key repeat sends
    /// more requests then, which are no new presses.
    private var awaitsRelease = false
    /// macOS reported the key as down once, so it does report the state of keys.
    private var canReadKeyState = false
    /// The dictation whose text the open request waits for.
    private var awaitedSessionID: UUID?
    private var answerPasteboard: NSPasteboard?

    /// The latest press that `HotkeyService` reported.
    private struct ReportedPress {
        let time: TimeInterval
        /// The dictation this press stops.
        let stoppedSessionID: UUID?
        /// The dictation this press started, set at its release.
        var startedSessionID: UUID?
        var isClaimed = false
    }

    private var reportedPress: ReportedPress?
    /// A press that only the service saw.
    private var unreportedPressTime: TimeInterval?
    private var lastRequestEnd: TimeInterval?
    /// How long a request may reach TypeWhisper before or after the report of its press.
    private static let reportTolerance: TimeInterval = 0.15
    /// A busy app may take a while before it asks.
    private static let reportedPressLifetime: TimeInterval = 2

    private var lastBareRequestTime: TimeInterval?
    private var isBareKeyRepeating = false

    init(
        hotkeyService: HotkeyService,
        recordingSessionID: @escaping () -> UUID?,
        isProcessing: @escaping (UUID) -> Bool,
        answersWithText: @escaping () -> Bool,
        pressedModifiers: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
        processEvents: @escaping @MainActor () -> Void = DictationTextService.processNextEvent,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        keyRepeat: @escaping () -> (delay: TimeInterval, interval: TimeInterval) = {
            (NSEvent.keyRepeatDelay, NSEvent.keyRepeatInterval)
        },
        isShowingModalDialog: @escaping () -> Bool = { NSApp.modalWindow != nil }
    ) {
        self.hotkeyService = hotkeyService
        self.recordingSessionID = recordingSessionID
        self.isProcessing = isProcessing
        self.answersWithText = answersWithText
        self.pressedModifiers = pressedModifiers
        self.processEvents = processEvents
        self.uptime = uptime
        self.keyRepeat = keyRepeat
        self.isShowingModalDialog = isShowingModalDialog
        hotkeyService.onServiceHotkeyPress = { [weak self] in
            self?.noteReportedPress() ?? true
        }
        hotkeyService.onServiceHotkeyRelease = { [weak self] in
            // A modifier and the key may each report a release. The first one ends the dictation.
            guard let self, reportedPress?.stoppedSessionID == nil, reportedPress?.startedSessionID == nil else { return }
            reportedPress?.startedSessionID = recordingSessionID()
        }
    }

    /// Answers one request of the frontmost app. An empty pasteboard leaves its text and
    /// selection unchanged.
    func answerRequest(on pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        // A dialog may hold up the main queue, so no dictation could finish inside this call.
        guard !isShowingModalDialog() else { return }
        guard !isAnswering, !awaitsRelease else { return }
        switch claimReportedPress() {
        case .press(let press):
            answer(press, on: pasteboard)
            return
        case .repeated:
            return
        case .unreported:
            break
        }
        let modifiers = heldModifiers()
        guard !(modifiers.isEmpty && isRepeatOfBareKey()) else { return }
        guard !isHandedOverTwice() else {
            // Key repeat that piled up while the target app waited comes in a row.
            lastRequestEnd = uptime()
            return
        }
        let shortcut = heldShortcut(modifiers: modifiers)
        // The timing only matters when the state of the key does not tell its release.
        if modifiers.isEmpty { lastBareRequestTime = shortcut == .modifiers([]) ? uptime() : nil }
        unreportedPressTime = uptime()
        defer { lastRequestEnd = uptime() }
        isAnswering = true
        defer {
            isAnswering = false
            if isHeld(shortcut) { reportRelease(of: shortcut) }
        }

        let answersWithText = answersWithText()
        let deadline = uptime() + Self.answerTimeout
        var sessionID = recordingSessionID()
        if hotkeyService.serviceShortcutPressed(reportsRelease: shortcut != .modifiers([])) {
            while answersWithText, isHeld(shortcut), uptime() < deadline {
                processEvents()
            }
            // Otherwise `reportRelease` ends the dictation.
            guard !isHeld(shortcut) else { return }
            sessionID = recordingSessionID()
            guard hotkeyService.serviceShortcutReleased() else { return }
        }
        guard answersWithText, let sessionID else { return }
        awaitText(of: sessionID, on: pasteboard, until: deadline)
    }

    private func awaitText(of sessionID: UUID, on pasteboard: NSPasteboard, until deadline: TimeInterval) {
        awaitedSessionID = sessionID
        answerPasteboard = pasteboard
        let deadline = min(deadline, uptime() + Self.textTimeout)
        defer {
            awaitedSessionID = nil
            answerPasteboard = nil
        }
        while awaitedSessionID != nil, isProcessing(sessionID), uptime() < deadline {
            processEvents()
        }
    }

    // MARK: - Presses that HotkeyService reports too

    private enum RequestOrigin {
        /// `HotkeyService` has handled the press of this request.
        case press(ReportedPress)
        /// Key repeat of a press that has its answer.
        case repeated
        /// The request itself is the press, also when the service was picked from the menu.
        case unreported
    }

    private func noteReportedPress() -> Bool {
        if let unreportedPressTime, uptime() - unreportedPressTime < Self.reportTolerance { return false }
        reportedPress = ReportedPress(time: uptime(), stoppedSessionID: recordingSessionID())
        return true
    }

    private func claimReportedPress() -> RequestOrigin {
        guard hotkeyService.serviceHotkey != nil else { return .unreported }
        isAnswering = true
        defer { isAnswering = false }
        let isReported = hotkeyService.reportsServiceHotkeyPresses
        let deadline = uptime() + (isReported ? Self.reportTolerance : 0)
        while true {
            if var press = reportedPress, !press.isClaimed,
               uptime() - press.time < Self.reportedPressLifetime {
                press.isClaimed = true
                reportedPress = press
                return .press(press)
            }
            if reportedPress != nil, hotkeyService.isServiceHotkeyDown { return .repeated }
            guard uptime() < deadline else { break }
            processEvents()
        }
        if isReported, let lastRequestEnd, uptime() - lastRequestEnd < 2 * Self.reportTolerance {
            return .repeated
        }
        return .unreported
    }

    private func answer(_ press: ReportedPress, on pasteboard: NSPasteboard) {
        guard answersWithText() else { return }
        isAnswering = true
        defer {
            isAnswering = false
            lastRequestEnd = uptime()
        }
        let deadline = uptime() + Self.answerTimeout
        var sessionID = press.stoppedSessionID
        if sessionID == nil {
            while hotkeyService.activeDictationAwaitsRelease, uptime() < deadline {
                sessionID = recordingSessionID() ?? sessionID
                processEvents()
            }
            // After a short press the dictation goes on, and the next press fetches its text.
            guard recordingSessionID() == nil else { return }
            // A busy app may ask only after the release.
            sessionID = sessionID ?? reportedPress?.startedSessionID
        }
        guard let sessionID else { return }
        awaitText(of: sessionID, on: pasteboard, until: deadline)
    }

    // MARK: - Repeated requests

    /// Without modifiers and without the state of the key, only the timing tells a held key from
    /// new presses: key repeat follows the first press after the delay set in System Settings.
    /// Browsers ask up to 0.2 s after the press.
    private func isRepeatOfBareKey() -> Bool {
        let time = uptime()
        let (delay, interval) = keyRepeat()
        let pause = interval + 0.2
        if isBareKeyRepeating {
            lastBareRequestTime = time
            return true
        }
        let sinceRequest = lastBareRequestTime.map { time - $0 } ?? .infinity
        // A request that waited for its text ends in the middle of the repeats.
        let isAfterLongRequest = lastRequestEnd.map { end in
            end - (lastBareRequestTime ?? end) > delay && time - end < pause
        } ?? false
        guard (-0.2...0.15).contains(sinceRequest - delay) || isAfterLongRequest else { return false }
        lastBareRequestTime = time
        isBareKeyRepeating = true
        Task {
            while let last = lastBareRequestTime, uptime() - last < pause {
                try? await Task.sleep(for: .milliseconds(20))
            }
            isBareKeyRepeating = false
            _ = hotkeyService.serviceShortcutReleased()
        }
        return true
    }

    /// Chromium browsers ask twice for one press, the second time about 0.1 s later.
    private func isHandedOverTwice() -> Bool {
        lastRequestEnd.map { uptime() - $0 < 2 * Self.reportTolerance } ?? false
    }

    /// Answers the open request with the text of `sessionID`. False when no request waits for
    /// this dictation.
    func deliver(_ text: String, outputFormat: String?, sessionID: UUID) -> Bool {
        guard awaitedSessionID == sessionID, let answerPasteboard else { return false }
        awaitedSessionID = nil
        if let payload = ClipboardContentFormatter.payload(for: text, outputFormat: outputFormat) {
            payload.write(to: answerPasteboard)
        } else {
            answerPasteboard.setString(text, forType: .string)
        }
        return true
    }

    /// The user can change the shortcut of a service in System Settings, so its modifiers are
    /// read when it arrives.
    /// They are empty when the service was picked from the Services menu.
    private func heldModifiers() -> NSEvent.ModifierFlags {
        pressedModifiers().intersection([.command, .option, .control, .shift])
    }

    /// What tells the release of a shortcut.
    private enum HeldShortcut: Equatable {
        /// The key of the shortcut chosen in TypeWhisper. Its modifiers may be released first.
        case key(UInt16)
        /// All there is when that key was not down as the request arrived: it was released already,
        /// its state cannot be read, or the shortcut was changed in System Settings. Without
        /// modifiers there is nothing to watch.
        case modifiers(NSEvent.ModifierFlags)
    }

    private func heldShortcut(modifiers: NSEvent.ModifierFlags) -> HeldShortcut {
        guard let hotkey = hotkeyService.serviceHotkey else { return .modifiers(modifiers) }
        if hotkeyService.isServiceHotkeyHeld {
            canReadKeyState = true
            return .key(hotkey.keyCode)
        }
        // A busy app may ask after the release, while the modifiers are still down. Other modifiers
        // belong to a shortcut chosen in System Settings, whose key is unknown.
        let isReleased = canReadKeyState && NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags).isSuperset(of: modifiers)
        return .modifiers(isReleased ? [] : modifiers)
    }

    private func isHeld(_ shortcut: HeldShortcut) -> Bool {
        switch shortcut {
        case .key(let keyCode): hotkeyService.keyStateProvider(keyCode)
        case .modifiers(let modifiers): !modifiers.isEmpty && pressedModifiers().isSuperset(of: modifiers)
        }
    }

    /// Watches a shortcut that is held longer than its request took.
    private func reportRelease(of shortcut: HeldShortcut) {
        awaitsRelease = true
        Task {
            while isHeld(shortcut) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            awaitsRelease = false
            _ = hotkeyService.serviceShortcutReleased()
        }
    }

    /// The request arrives on the main thread and its answer is taken when the call returns, so
    /// the dictation has to go on inside that call.
    private static func processNextEvent() {
        guard let event = NSApp.nextEvent(
            matching: .any,
            until: Date(timeIntervalSinceNow: 0.004),
            inMode: .default,
            dequeue: true
        ) else { return }
        NSApp.sendEvent(event)
    }
}
#endif
