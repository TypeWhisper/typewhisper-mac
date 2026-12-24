import AppKit

/// Inserts dictated text through the macOS service "Dictate with TypeWhisper" (`NSServices`
/// in Info.plist), without Accessibility.
///
/// macOS hands the shortcut of a service to the frontmost app. That app asks TypeWhisper for
/// text and inserts the answer itself, so TypeWhisper neither posts key events nor writes into
/// the field, and the clipboard stays as it is. Without a focused text field the app does not
/// ask, and nothing happens.
///
/// The target app ignores the keyboard until its request is answered. A request therefore only
/// stays open while the shortcut is held or while the text is transcribed:
///
/// - A short press starts a dictation and is answered with nothing. The next press stops the
///   dictation and is answered with the text.
/// - A held shortcut is answered with the text after the release.
///
/// Text that has no open request, such as after a stop with another shortcut, takes the usual
/// way. When TypeWhisper does not answer with text (`answersWithText`), the shortcut only
/// starts and stops the dictation, and all text takes the usual way.
@MainActor
final class DictationTextService {
    static let shared = DictationTextService(
        hotkeyService: ServiceContainer.shared.hotkeyService,
        recordingSessionID: { DictationViewModel.shared.recordingDictationSessionID },
        isProcessing: { DictationViewModel.shared.apiDictationSession(id: $0)?.status == .processing },
        answersWithText: {
#if APPSTORE
            // The only insertion without a manual paste in this edition, and a Premium feature.
            ServiceContainer.shared.appStorePremiumService.hasPremiumAccess
#else
            // With Accessibility the usual insertion does more: Auto Enter, undo, learning.
            !ServiceContainer.shared.textInsertionService.canInsertIntoFrontmostApplication
#endif
        }
    )

    /// Ends before `NSTimeout` in Info.plist (120 s), after which the target app drops the answer.
    private static let answerTimeout: TimeInterval = 110

    private let hotkeyService: HotkeyService
    private let recordingSessionID: () -> UUID?
    private let isProcessing: (UUID) -> Bool
    private let answersWithText: () -> Bool
    private let pressedModifiers: () -> NSEvent.ModifierFlags
    private let processEvents: @MainActor () -> Void
    private let uptime: () -> TimeInterval

    private var isAnswering = false
    /// Set while the shortcut is still held after its request was answered. Key repeat sends
    /// more requests then, which are no new presses.
    private var awaitsRelease = false
    /// The dictation whose text the open request waits for.
    private var awaitedSessionID: UUID?
    private var answerPasteboard: NSPasteboard?

    init(
        hotkeyService: HotkeyService,
        recordingSessionID: @escaping () -> UUID?,
        isProcessing: @escaping (UUID) -> Bool,
        answersWithText: @escaping () -> Bool,
        pressedModifiers: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
        processEvents: @escaping @MainActor () -> Void = DictationTextService.processNextEvent,
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.hotkeyService = hotkeyService
        self.recordingSessionID = recordingSessionID
        self.isProcessing = isProcessing
        self.answersWithText = answersWithText
        self.pressedModifiers = pressedModifiers
        self.processEvents = processEvents
        self.uptime = uptime
    }

    /// Answers one request of the frontmost app. An empty pasteboard leaves its text and
    /// selection unchanged.
    func answerRequest(on pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !isAnswering, !awaitsRelease else { return }
        let shortcut = heldModifiers()
        isAnswering = true
        defer {
            isAnswering = false
            if isHeld(shortcut) { reportRelease(of: shortcut) }
        }

        let answersWithText = answersWithText()
        let deadline = uptime() + Self.answerTimeout
        var sessionID = recordingSessionID()
        if hotkeyService.serviceShortcutPressed() {
            while answersWithText, isHeld(shortcut), uptime() < deadline {
                processEvents()
            }
            // Otherwise `reportRelease` ends the dictation.
            guard !isHeld(shortcut) else { return }
            sessionID = recordingSessionID()
            guard hotkeyService.serviceShortcutReleased() else { return }
        }
        guard answersWithText, let sessionID else { return }

        awaitedSessionID = sessionID
        answerPasteboard = pasteboard
        defer {
            awaitedSessionID = nil
            answerPasteboard = nil
        }
        while awaitedSessionID != nil, isProcessing(sessionID), uptime() < deadline {
            processEvents()
        }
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

    /// The shortcut can be changed in System Settings, so its modifiers are read when it arrives.
    /// They are empty when the service was picked from the Services menu.
    private func heldModifiers() -> NSEvent.ModifierFlags {
        pressedModifiers().intersection([.command, .option, .control, .shift])
    }

    private func isHeld(_ shortcut: NSEvent.ModifierFlags) -> Bool {
        !shortcut.isEmpty && pressedModifiers().isSuperset(of: shortcut)
    }

    /// Watches a shortcut that is held longer than its request took.
    private func reportRelease(of shortcut: NSEvent.ModifierFlags) {
        awaitsRelease = true
        Task {
            while isHeld(shortcut) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            awaitsRelease = false
            _ = hotkeyService.serviceShortcutReleased()
        }
    }

    /// macOS calls the service on the main thread and takes the answer when the call returns,
    /// so the dictation has to go on inside that call.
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

/// `NSApp.servicesProvider`, which also answers "Transcribe with TypeWhisper".
extension FinderTranscriptionService {
    @objc(dictate:userData:error:)
    func dictate(
        _ pasteboard: NSPasteboard,
        userData _: String?,
        error _: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        DictationTextService.shared.answerRequest(on: pasteboard)
    }
}
