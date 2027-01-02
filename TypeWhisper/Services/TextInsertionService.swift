import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "TypeWhisper", category: "TextInsertionService")

@MainActor
final class TargetAppAccessibilityObservationLease {
    private var endAction: (() -> Void)?

    init(endAction: @escaping () -> Void) {
        self.endAction = endAction
    }

    func end() {
        let action = endAction
        endAction = nil
        action?()
    }
}

@MainActor
final class ChromiumAccessibilityObservationController {
    struct RunningApplicationTarget: Equatable {
        let processIdentifier: pid_t
        let bundleIdentifier: String
        let bundleURL: URL
    }

    /// The app-level attributes that make Chromium build the accessibility tree of its web content.
    enum AccessibilitySwitch: String, CaseIterable {
        /// Builds the tree without screen reader side effects. Electron apps support it,
        /// Google Chrome 156 rejects it as unsupported.
        case manualAccessibility = "AXManualAccessibility"
        /// The switch screen readers set. Chrome honours it, reports the write as not
        /// implemented, and exposes its web content about two seconds later.
        case enhancedUserInterface = "AXEnhancedUserInterface"
    }

    typealias ResolveApplication = (String, pid_t?) -> RunningApplicationTarget?
    typealias IsElectronApplication = (URL) -> Bool
    typealias ReadAccessibilitySwitch = (pid_t, AccessibilitySwitch) -> (error: AXError, enabled: Bool?)
    typealias SetAccessibilitySwitch = (pid_t, AccessibilitySwitch, Bool) -> AXError
    typealias ValidateApplication = (RunningApplicationTarget) -> Bool
    typealias IsScreenReaderRunning = () -> Bool

    private static let chromiumBrowserBundleIdentifiers = SupportedMeetingBrowser
        .automaticURLBundleIdentifiers
        .subtracting([SupportedMeetingBrowser.safari])

    private let resolveApplication: ResolveApplication
    private let isElectronApplicationAtURL: IsElectronApplication
    private let readAccessibilitySwitch: ReadAccessibilitySwitch
    private let setAccessibilitySwitch: SetAccessibilitySwitch
    private let validateApplication: ValidateApplication
    private let isScreenReaderRunning: IsScreenReaderRunning

    init(
        resolveApplication: ResolveApplication? = nil,
        isElectronApplication: IsElectronApplication? = nil,
        readAccessibilitySwitch: ReadAccessibilitySwitch? = nil,
        setAccessibilitySwitch: SetAccessibilitySwitch? = nil,
        validateApplication: ValidateApplication? = nil,
        isScreenReaderRunning: IsScreenReaderRunning? = nil
    ) {
        self.resolveApplication = resolveApplication ?? Self.resolveRunningApplication
        self.isElectronApplicationAtURL = isElectronApplication ?? Self.containsElectronFramework
        self.readAccessibilitySwitch = readAccessibilitySwitch ?? Self.readAccessibilitySwitchValue
        self.setAccessibilitySwitch = setAccessibilitySwitch ?? Self.setAccessibilitySwitchValue
        self.validateApplication = validateApplication ?? Self.isSameRunningApplication
        self.isScreenReaderRunning = isScreenReaderRunning ?? { NSWorkspace.shared.isVoiceOverEnabled }
    }

    func beginObservation(
        bundleIdentifier: String?,
        processIdentifier: pid_t? = nil
    ) -> TargetAppAccessibilityObservationLease? {
        guard let bundleIdentifier,
              let target = resolveApplication(bundleIdentifier, processIdentifier),
              Self.chromiumBrowserBundleIdentifiers.contains(target.bundleIdentifier)
                || isElectronApplicationAtURL(target.bundleURL) else {
            return nil
        }

        // Use the first switch the app supports, and only own it when it was off.
        for accessibilitySwitch in AccessibilitySwitch.allCases {
            let currentState = readAccessibilitySwitch(target.processIdentifier, accessibilitySwitch)
            if currentState.error == .attributeUnsupported { continue }
            guard currentState.error == .success,
                  currentState.enabled == false,
                  enable(accessibilitySwitch, in: target) else {
                return nil
            }
            return TargetAppAccessibilityObservationLease {
                guard self.validateApplication(target) else { return }
                // A screen reader started meanwhile relies on the same switch.
                if accessibilitySwitch == .enhancedUserInterface, self.isScreenReaderRunning() {
                    return
                }
                _ = self.setAccessibilitySwitch(target.processIdentifier, accessibilitySwitch, false)
            }
        }
        return nil
    }

    private func enable(
        _ accessibilitySwitch: AccessibilitySwitch,
        in target: RunningApplicationTarget
    ) -> Bool {
        if setAccessibilitySwitch(target.processIdentifier, accessibilitySwitch, true) == .success {
            return true
        }
        // Chrome applies the switch but answers the write with kAXErrorNotImplemented.
        return readAccessibilitySwitch(target.processIdentifier, accessibilitySwitch).enabled == true
    }

    func isElectronApplication(bundleIdentifier: String) -> Bool {
        guard let target = resolveApplication(bundleIdentifier, nil) else { return false }
        return isElectronApplicationAtURL(target.bundleURL)
    }

    private static func resolveRunningApplication(
        bundleIdentifier: String,
        processIdentifier: pid_t?
    ) -> RunningApplicationTarget? {
        let application: NSRunningApplication?
        if let processIdentifier {
            let exactApplication = NSRunningApplication(processIdentifier: processIdentifier)
            application = exactApplication?.bundleIdentifier == bundleIdentifier
                ? exactApplication
                : nil
        } else {
            let runningApplication = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleIdentifier)
                .first
            let frontmostApplication = NSWorkspace.shared.frontmostApplication
            application = runningApplication
                ?? (frontmostApplication?.bundleIdentifier == bundleIdentifier
                    ? frontmostApplication
                    : nil)
        }
        guard let application,
              !application.isTerminated,
              let resolvedBundleIdentifier = application.bundleIdentifier,
              let bundleURL = application.bundleURL else {
            return nil
        }

        return RunningApplicationTarget(
            processIdentifier: application.processIdentifier,
            bundleIdentifier: resolvedBundleIdentifier,
            bundleURL: bundleURL
        )
    }

    private static func containsElectronFramework(bundleURL: URL) -> Bool {
        let electronFrameworkURL = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Frameworks", isDirectory: true)
            .appendingPathComponent("Electron Framework.framework", isDirectory: true)
        return FileManager.default.fileExists(atPath: electronFrameworkURL.path)
    }

    private static func readAccessibilitySwitchValue(
        processIdentifier: pid_t,
        accessibilitySwitch: AccessibilitySwitch
    ) -> (error: AXError, enabled: Bool?) {
        let application = AXUIElementCreateApplication(processIdentifier)
        var value: AnyObject?
        let error = AXUIElementCopyAttributeValue(
            application,
            accessibilitySwitch.rawValue as CFString,
            &value
        )
        return (error, (value as? NSNumber)?.boolValue)
    }

    private static func setAccessibilitySwitchValue(
        processIdentifier: pid_t,
        accessibilitySwitch: AccessibilitySwitch,
        enabled: Bool
    ) -> AXError {
        AXUIElementSetAttributeValue(
            AXUIElementCreateApplication(processIdentifier),
            accessibilitySwitch.rawValue as CFString,
            NSNumber(value: enabled)
        )
    }

    private static func isSameRunningApplication(_ target: RunningApplicationTarget) -> Bool {
        guard let application = NSRunningApplication(processIdentifier: target.processIdentifier),
              !application.isTerminated else {
            return false
        }
        return application.bundleIdentifier == target.bundleIdentifier
            && application.bundleURL == target.bundleURL
    }
}

/// Inserts transcribed text into the active application via clipboard + simulated Cmd+V.
@MainActor
final class TextInsertionService {
    private nonisolated static let liveFieldMessagingTimeout: Float = 0.05
    /// The paste verification reads the pasted-into field on this queue (#2181). Chrome and
    /// Discord can take a few hundred milliseconds to answer, and on the main actor those reads
    /// stalled the hotkey event tap.
    private nonisolated static let pasteVerificationReadQueue = DispatchQueue(
        label: "com.typewhisper.paste-verification-reads",
        qos: .userInitiated
    )
    /// Bounds each read of the verified field. Off the main actor a slow answer no longer costs
    /// responsiveness, so this only keeps an app that stopped answering from holding the
    /// verification and the clipboard restore for the system default of six seconds a read.
    private nonisolated static let pasteVerificationMessagingTimeout: Float = 0.5
    /// Reads of a terminal after its paste verification, see `waitForTerminalToShowPaste`.
    /// The restore stops waiting for them at its deadline, so a terminal that stopped answering
    /// may still hold this queue; on its own queue that cannot delay the next verification.
    private nonisolated static let terminalPasteReadQueue = DispatchQueue(
        label: "com.typewhisper.terminal-paste-reads",
        qos: .userInitiated
    )

    private let browserURLResolver: BrowserURLResolver
    private let chromiumAccessibilityObservationController: ChromiumAccessibilityObservationController
    /// Terminals get a paste instead of an accessibility write, and an unchanged field after the
    /// paste does not count as a missed text field. Settings let users add more (#1974).
    static let builtInTerminalBundleIdentifiers: [String] = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.github.wez.wezterm",
        "dev.warp.Warp",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp-Preview",
        "dev.warp.WarpPreview",
        "com.mitchellh.ghostty",
        "com.cmuxterm.app",
        // agterm shows an always-empty text area whose value and selected text are settable and
        // insert at the cursor, so an accessibility write that it applies looks ignored (#1974).
        "com.umputun.agterm"
    ]
    private static let geckoBundleIdentifiers =
        SupportedMeetingBrowser.reminderOnlyBundleIdentifiers.union([
            "org.mozilla.thunderbird"
        ])
    // Gecko editors can report successful AX writes while applying text at
    // the wrong position or more than once. Prefer one synthetic paste.
    private let accessibilityInsertionExcludedBundleIdentifiers = TextInsertionService.geckoBundleIdentifiers
    /// The nspasteboard.org transient markers keep clipboard history apps from recording the
    /// payload. Only use them when the clipboard gets restored; otherwise the text is meant to
    /// stay on the clipboard and should show up in clipboard history.
    static func generatedPasteboardMarkerTypes(preserveClipboard: Bool) -> [NSPasteboard.PasteboardType] {
        let speechTranscription = NSPasteboard.PasteboardType("com.typewhisper.SpeechTranscription")
        guard preserveClipboard else { return [speechTranscription] }
        return [
            .init("org.nspasteboard.TransientType"),
            .init("org.nspasteboard.AutoGeneratedType"),
            speechTranscription
        ]
    }

    typealias FocusedTextSnapshot = (value: String?, selectedText: String?, selectedRange: NSRange?)

    var accessibilityGrantedOverride: Bool?
    /// Whether macOS grants Accessibility under System & App Protection Override, where the user
    /// may allow only chosen apps (#2054). Off in tests, which set it themselves.
#if APPSTORE
    var usesAppProtectionOverride = false
#else
    var usesAppProtectionOverride = !AppConstants.isRunningTests && AppProtectionOverride.isActive()
#endif
    var frontmostApplicationControlOverride: (() -> FrontmostApplicationControl)?
    var pasteboardProvider: () -> NSPasteboard = { .general }
    var focusedTextElementOverride: (() -> AXUIElement?)?
    /// Whether the app behind a nil `focusedTextElementOverride` hides its focused element.
    var focusedElementHiddenOverride: (() -> Bool)?
    var accessibilityRoleOverride: ((AXUIElement) -> String?)?
    var accessibilityParentOverride: ((AXUIElement) -> AXUIElement?)?
    var accessibilityValueSettableOverride: ((AXUIElement) -> Bool)?
    var selectedTextSettableOverride: ((AXUIElement) -> Bool)?
    var focusedTextStateOverride: ((AXUIElement) -> FocusedTextSnapshot?)?
    var focusedTextPlaceholderOverride: ((AXUIElement) -> String?)?
    var generatedTextRangesOverride: ((AXUIElement) -> [NSRange])?
    var liveFieldTargetEligibilityOverride: ((AXUIElement) -> Bool)?
    var liveFieldApplicationEligibilityOverride: ((String) -> Bool)?
    var liveFieldElectronApplicationOverride: ((String) -> Bool)?
    var secureTextElementOverride: ((AXUIElement) -> Bool)?
    var liveFieldElementProcessIdentifierOverride: ((AXUIElement) -> pid_t?)?
    var liveFieldApplicationMetadataOverride: ((pid_t) -> (name: String?, bundleId: String?, url: String?)?)?
    var liveFieldApplicationValidationOverride: ((pid_t, String) -> Bool)?
    var activatePinnedTargetApplicationOverride: ((pid_t) -> Bool)?
    var focusPinnedTargetElementOverride: ((AXUIElement) -> Bool)?
    var focusedApplicationProcessIdentifierOverride: (() -> pid_t?)?
    var chromiumAccessibilityObservationOverride: ((String?, pid_t?) -> TargetAppAccessibilityObservationLease?)?
    var setMessagingTimeoutOverride: ((AXUIElement, Float) -> Void)?
    var setSelectedRangeOverride: ((AXUIElement, NSRange) -> Bool)?
    var textSelectionOverride: (() -> TextSelection?)?
    var insertTextAtOverride: ((AXUIElement, String) -> Bool)?
    var hiddenTextInputProxyOverride: ((AXUIElement) -> Bool)?
    var pasteSimulatorOverride: (() -> Void)?
    var copySimulatorOverride: (() -> Void)?
    var returnSimulatorOverride: (() -> Void)?
    var captureActiveAppOverride: (() -> (name: String?, bundleId: String?, url: String?))?
    var terminalAppBundleIdentifiersProvider: () -> [String] = {
        UserDefaults.standard.stringArray(forKey: UserDefaultsKeys.terminalAppBundleIdentifiers) ?? []
    }
    var selectedTextOverride: (() -> String?)?
    var textSelectionViaCopyOverride: (() -> String?)?
    var pasteVerificationAttempts = 10
    var pasteVerificationPollingDelay: Duration = .milliseconds(50)
    /// How long an Accessibility write that reported success may take to show in the focused
    /// field before `insertText` pastes instead, see `insertTextAtAndVerifyChange`. Apps that
    /// report success but ignore the write, such as Safari, paste this much later, so keep it
    /// short.
    var accessibilityInsertionVerificationAttempts = 6
    var accessibilityInsertionVerificationPollingDelay: Duration = .milliseconds(25)
    var defaultPasteFallbackRestoreDelay: Duration = .milliseconds(350)
    var richTextPasteFallbackRestoreDelay: Duration = .milliseconds(1500)
    /// How long a terminal keeps the payload after the paste when its text never shows the
    /// pasted text, see `waitForTerminalToShowPaste(of:using:pastedAt:)`.
    var terminalPasteFallbackRestoreDelay: Duration = .milliseconds(900)
    var verifiedRestoreGraceDelay: Duration = .milliseconds(150)
    var autoEnterDelay: Duration = .milliseconds(50)
    /// How long after posting a synthetic paste the clipboard may be replaced even though the
    /// paste was not verified yet. Bounds the wait of a following insertion and of the flush
    /// at termination, see `settlePendingPaste()`.
    var pendingPasteSettleWindow: Duration = .milliseconds(300)
    var copySelectionRetryDelay: Duration = .milliseconds(120)
    var copySelectionReadSettleDelay: Duration = .milliseconds(20)

    /// A clipboard restore that runs after `insertText` has returned. Only one restore is
    /// pending at a time; the next clipboard write takes it over before saving the clipboard.
    private struct PendingClipboardRestore {
        let id: UUID
        let pasteboard: NSPasteboard
        let savedItems: ClipboardSnapshot
        /// Change count right after the generated payload was written. The snapshot is only
        /// restored while the clipboard still holds that payload.
        let ownedChangeCount: Int
        let pastedAt: ContinuousClock.Instant
        let verification: Task<PasteVerification, Never>
        let task: Task<ClipboardRestoreOutcome, Never>
    }

    struct ClipboardRestoreOutcome: Equatable {
        /// The paste verification that selected the restore delay.
        let verification: PasteVerification
        /// False when the restore was skipped because the clipboard changed, or handed over
        /// to a later insertion.
        let restored: Bool
    }

    private var pendingClipboardRestore: PendingClipboardRestore?
    /// Processes that accepted an Accessibility insertion and left the field unchanged, keyed
    /// by process with the bundle identifier it had. Chrome and Safari do this in web text
    /// fields, and each dictation then waited for the full verification before pasting.
    private var processesIgnoringAccessibilityInsertion: [pid_t: String?] = [:]
    private(set) var lastInsertionTiming: InsertionTiming?
    /// The verification the latest `insertText` call left running with
    /// `deferMissedTextFieldDetection`. Nil when that call awaited it or checked nothing.
    private(set) var lastDeferredPasteVerification: Task<PasteVerification, Never>?

    /// The latest synthetic paste. The target may not have consumed it until it is verified or
    /// `pendingPasteSettleWindow` has passed, see `settlePendingPaste()`. A pending clipboard
    /// restore belongs to this paste and shares its `id`.
    private struct PendingPaste {
        let id: UUID
        let pastedAt: ContinuousClock.Instant
        var verified = false
#if !APPSTORE
        var deferredVerificationPending = false
        var readableVerificationFailedAt: UInt64?
#endif
    }

    private var pendingPaste: PendingPaste?

    /// Set while an insertion waits for its Accessibility write to show in the field, until it
    /// returns or posts its fallback paste. Other insertions wait for it: text they insert
    /// meanwhile would look like this write landed, and this paste like theirs did.
    private var isVerifyingAccessibilityInsertion = false

    init(
        browserURLResolver: BrowserURLResolver = BrowserURLResolver(),
        chromiumAccessibilityObservationController: ChromiumAccessibilityObservationController =
            ChromiumAccessibilityObservationController()
    ) {
        self.browserURLResolver = browserURLResolver
        self.chromiumAccessibilityObservationController = chromiumAccessibilityObservationController
    }

    enum InsertionResult: Equatable {
        case insertedViaAccessibility
        case pasted(verification: PasteVerification)
        /// The text was left on the clipboard for a manual paste because the app may not post
        /// keyboard events.
        case copiedToClipboard

        /// A readable native field stayed unchanged. Web input proxies may consume a paste
        /// without retaining its text, so their unchanged state does not prove a failure.
        var leftFocusedTextUnchanged: Bool {
            self == .pasted(verification: .unverified(.focusedTextUnchanged))
        }

        /// An unchanged web or unidentified field cannot confirm whether it consumed the paste.
        var hasUnverifiableUnchangedField: Bool {
            self == .pasted(verification: .unverified(.webContentUnchanged))
                || self == .pasted(verification: .unverified(.focusedTextAncestryUnavailable))
                || self == .pasted(verification: .unverified(.inputProxyUnchanged))
        }

        /// The paste reached no text field: none was focused, or the focused field was readable
        /// and stayed unchanged.
        var missedTextField: Bool {
            leftFocusedTextUnchanged || self == .pasted(verification: .unverified(.noFocusedTextElement))
        }
    }

    /// When the latest `insertText` call inserted its text and when it verified it, as
    /// `DispatchTime` uptimes. Dictation latency traces read it right after the call returns,
    /// so waits for verification or Auto Enter do not count as insertion time.
    struct InsertionTiming: Equatable {
        /// Accessibility insertion finished, or the synthetic paste was posted.
        let insertedUptimeNanoseconds: UInt64
        /// The insertion was verified in the focused field. Nil when `insertText` returned
        /// without verifying it.
        let verifiedUptimeNanoseconds: UInt64?
    }

    enum PasteVerification: Equatable {
        case verified
        case unverified(PasteVerificationFailure)
        /// Nothing needed the paste to land before `insertText` returned.
        case notAwaited
    }

    enum PasteVerificationFailure: String, Equatable {
        /// A text element was focused, but its text could not be read.
        case focusedTextStateUnavailable = "focused-text-state-unavailable"
        /// The field is readable, but its AX ancestry cannot establish whether it is a web input.
        case focusedTextAncestryUnavailable = "focused-text-ancestry-unavailable"
        case focusedTextUnchanged = "focused-text-unchanged"
        /// Web editors and terminal input proxies can consume a paste without retaining it here.
        case webContentUnchanged = "web-content-unchanged"
        /// A native field that takes a new value but no text at the caret, such as a terminal
        /// that forwards input to a shell and shows it only once the shell echoes it, or any field
        /// of a known terminal app.
        case inputProxyUnchanged = "input-proxy-unchanged"
        /// Accessibility could inspect the focused app, and no text element was focused.
        case noFocusedTextElement = "no-focused-text-element"
    }

    enum TextInsertionError: LocalizedError {
        case pasteFailed(String)

        var errorDescription: String? {
            switch self {
            case .pasteFailed(let detail):
                "Failed to paste text: \(detail)"
            }
        }
    }

    /// Whether TypeWhisper may control the frontmost app.
    enum FrontmostApplicationControl: Equatable {
        case allowed
        /// The app is not among the apps chosen under System & App Protection Override, or the
        /// user has not answered its Ask First alert yet.
        case notAllowed(appName: String?)
    }

    /// The app that the latest `insertText` left its text on the clipboard for, because
    /// TypeWhisper may not control it.
    private(set) static var lastUncontrollableApplicationName: String?

    /// Feedback after `insertText` returned `.copiedToClipboard`.
    static var manualPasteMessage: String {
#if APPSTORE
        AppStoreInputAccess.manualPasteMessage
#else
        if let appName = lastUncontrollableApplicationName {
            return AppProtectionOverride.notAllowedMessage(appName: appName)
        }
        return AccessibilityPermissionPane.manualPasteMessage()
#endif
    }

    /// Whether granting a permission would let TypeWhisper paste instead of copying.
    static var canEnableAutomaticPaste: Bool {
#if APPSTORE
        false
#else
        true
#endif
    }

    var isAccessibilityGranted: Bool {
#if APPSTORE
        // This edition has no code that needs the permission.
        false
#else
        accessibilityGrantedOverride ?? AXIsProcessTrusted()
#endif
    }

    /// Whether the Accessibility API of other apps may be used. The App Sandbox blocks it, and
    /// the calls would only fail or wait for their messaging timeout.
    private var canInspectOtherApplications: Bool {
#if APPSTORE
        false
#else
        isAccessibilityGranted
#endif
    }

#if !APPSTORE
    func requestAccessibilityPermission() {
        // Try the prompt first
        let options = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)

        // Also open System Settings directly (prompt alone may not work in sandbox)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        guard !isAccessibilityGranted else { return }
        PermissionGuideController.shared.begin(kind: .accessibility) { [weak self] in
            self?.isAccessibilityGranted ?? false
        }
    }
#endif

    /// Asks the frontmost app's Accessibility element whether TypeWhisper may control the app.
    /// Under System & App Protection Override with chosen apps, `AXIsProcessTrusted()` is true
    /// as soon as one app is chosen, and macOS silently drops a Cmd+V into any other app. The
    /// app's element answers `kAXErrorAPIDisabled` there. For an app set to Ask First, the query
    /// also brings up the system's alert, so the next insertion can paste (#2054).
    func frontmostApplicationControl() -> FrontmostApplicationControl {
        guard usesAppProtectionOverride else { return .allowed }
        if let frontmostApplicationControlOverride {
            return frontmostApplicationControlOverride()
        }
        guard let application = NSWorkspace.shared.frontmostApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return .allowed
        }
        let element = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var focusedElement: AnyObject?
        let error = AXUIElementCopyAttributeValue(
            element,
            kAXFocusedUIElementAttribute as CFString,
            &focusedElement
        )
        return error == .apiDisabled ? .notAllowed(appName: application.localizedName) : .allowed
    }

    /// Whether to ask the frontmost app for its focused element after the system-wide element
    /// failed. With chosen apps under System & App Protection Override, the system-wide element
    /// answers `kAXErrorCannotComplete` even while a chosen app is in front (#2058).
    nonisolated static func asksFrontmostApplication(
        afterSystemWideError error: AXError,
        usesAppProtectionOverride: Bool
    ) -> Bool {
        usesAppProtectionOverride && error == .cannotComplete
    }

    /// Reads the focused element through the system-wide element, and through the frontmost
    /// app's element where `asksFrontmostApplication` says so.
    private func copyFocusedUIElement(
        from systemWide: AXUIElement,
        messagingTimeout: Float? = nil,
        into focusedElement: inout AnyObject?
    ) -> AXError {
        let error = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedElement
        )
        guard Self.asksFrontmostApplication(
            afterSystemWideError: error,
            usesAppProtectionOverride: usesAppProtectionOverride
        ),
        let processIdentifier = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return error
        }
        let application = AXUIElementCreateApplication(processIdentifier)
        applyMessagingTimeout(messagingTimeout, to: application)
        return AXUIElementCopyAttributeValue(
            application,
            kAXFocusedUIElementAttribute as CFString,
            &focusedElement
        )
    }

    func captureActiveApp() -> (name: String?, bundleId: String?, url: String?) {
        if let captureActiveAppOverride {
            return captureActiveAppOverride()
        }
        let app = NSWorkspace.shared.frontmostApplication
        let bundleId = app?.bundleIdentifier
        return (app?.localizedName, bundleId, nil)
    }

    func beginChromiumAccessibilityObservation(
        bundleIdentifier: String?,
        processIdentifier: pid_t? = nil
    ) -> TargetAppAccessibilityObservationLease? {
        if let chromiumAccessibilityObservationOverride {
            return chromiumAccessibilityObservationOverride(bundleIdentifier, processIdentifier)
        }
        guard canInspectOtherApplications else { return nil }
        return chromiumAccessibilityObservationController.beginObservation(
            bundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier
        )
    }

    func beginFocusedApplicationAccessibilityObservation() -> TargetAppAccessibilityObservationLease? {
        let workspaceApplication = NSWorkspace.shared.frontmostApplication
        let bundleIdentifier = captureActiveAppOverride?().bundleId
            ?? workspaceApplication?.bundleIdentifier
        let processIdentifier = focusedApplicationProcessIdentifierOverride?()
            ?? (captureActiveAppOverride == nil ? workspaceApplication?.processIdentifier : nil)
        return beginChromiumAccessibilityObservation(
            bundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier
        )
    }

    func resolveBrowserURL(bundleId: String) async -> String? {
        await browserURLResolver.activeURL(for: bundleId)?.absoluteString
    }

    func resolveBrowserInfo(bundleId: String) async -> (url: String?, title: String?) {
        let info = await browserURLResolver.activeBrowserInfo(for: bundleId)
        return (info.url?.absoluteString, info.title)
    }

    /// Captures the selected text and the AXUIElement it belongs to.
    struct TextSelection: @unchecked Sendable {
        let text: String
        let element: AXUIElement
    }

    struct InsertionContext: Equatable {
        let value: String
        let selectedRange: NSRange
        let selectedText: String?
        let previousCharacter: Character?
        let nextCharacter: Character?
    }

    typealias ClipboardItemSnapshot = [NSPasteboard.PasteboardType: Data]
    typealias ClipboardSnapshot = [ClipboardItemSnapshot]

    final class DeferredClipboardRestore: @unchecked Sendable {
        fileprivate var savedItems: ClipboardSnapshot?
        /// Change count after the selection copy. The snapshot is only restored while the
        /// clipboard still holds the copied selection.
        fileprivate let ownedChangeCount: Int

        fileprivate init(savedItems: ClipboardSnapshot, ownedChangeCount: Int) {
            self.savedItems = savedItems
            self.ownedChangeCount = ownedChangeCount
        }

        fileprivate func consumeSavedItems() -> ClipboardSnapshot? {
            let items = savedItems
            savedItems = nil
            return items
        }
    }

    struct CopiedTextSelection: @unchecked Sendable {
        let text: String
        let deferredClipboardRestore: DeferredClipboardRestore
    }

    struct PasteVerificationState {
        fileprivate let focusedTextState: FocusedTextState?
        /// Accessibility showed where the focus is, and no text element was focused. False when the
        /// query failed, could not run (for example without access to other apps), or the app
        /// hid its focused element.
        fileprivate let noTextElementFocused: Bool
        /// The app is a terminal: it sends a paste to the shell, so its field shows the text only
        /// once the shell echoes it, or never if the field stays empty.
        fileprivate let forwardsPasteToShell: Bool

        /// Readable fields can confirm a paste even when an unchanged value cannot prove a miss.
        /// Keep awaiting that positive evidence so callers can safely record undo snapshots.
        var canVerifyPaste: Bool {
            focusedTextState.map(\.hasReadableText) ?? noTextElementFocused
        }
    }

    fileprivate struct FocusedTextState: Equatable {
        let element: AXUIElement
        let value: String?
        let selectedText: String?
        let selectedRange: NSRange?

        /// False when the element exposes none of its text attributes.
        var hasReadableText: Bool {
            value != nil || selectedText != nil || selectedRange != nil
        }

        /// Whether a paste that landed must change an attribute this read exposes, so that an
        /// unchanged field proves the paste missed. A paste moves the caret, replaces selected
        /// text, and adds to the value when nothing is selected. A field that exposes only its
        /// value, or only an empty selection, can look unchanged after a paste that landed: the
        /// paste may have replaced selected text with the same text, or moved an unreadable caret.
        var showsLandedPaste: Bool {
            selectedRange != nil
                || selectedText?.isEmpty == false
                || (selectedText?.isEmpty == true && value != nil)
        }

        /// Whether this read still exposes every text attribute `earlier` exposed. Only then can
        /// comparing the two show that the text stayed unchanged.
        func keepsReadableText(of earlier: FocusedTextState) -> Bool {
            (earlier.value == nil || value != nil) &&
            (earlier.selectedText == nil || selectedText != nil) &&
            (earlier.selectedRange == nil || selectedRange != nil)
        }

        static func == (lhs: FocusedTextState, rhs: FocusedTextState) -> Bool {
            lhs.element == rhs.element &&
            lhs.value == rhs.value &&
            lhs.selectedText == rhs.selectedText &&
            lhs.selectedRange == rhs.selectedRange
        }
    }

    struct FocusedTextObservation: @unchecked Sendable {
        let element: AXUIElement
        let value: String
        let selectedText: String?
        let selectedRange: NSRange?
    }

    struct LiveFieldTarget: @unchecked Sendable {
        let applicationBundleIdentifier: String
        let applicationProcessIdentifier: pid_t
        fileprivate var element: AXUIElement
        let originalInsertionContext: InsertionContext
        fileprivate var expectedValue: String
        fileprivate var expectedCaret: NSRange
        fileprivate var ownedRange: NSRange
        fileprivate var provisionalText: String
        fileprivate(set) var hasAttemptedMutation = false

        var hasProvisionalText: Bool {
            !provisionalText.isEmpty
        }
    }

    struct PinnedInsertionTarget: @unchecked Sendable {
        let applicationBundleIdentifier: String
        let applicationProcessIdentifier: pid_t
        fileprivate let element: AXUIElement
        fileprivate let window: AXUIElement?
        let originalInsertionContext: InsertionContext?
    }

    struct LiveFieldRecordingRequestCapture: @unchecked Sendable {
        let activeApp: (name: String?, bundleId: String?, url: String?)
        let pinnedTarget: PinnedInsertionTarget
        let liveFieldTarget: LiveFieldTarget?
    }

    enum LiveFieldMutationResult {
        case applied(FocusedTextObservation)
        case detached
    }

    func getSelectedText() -> String? {
        if let selectedTextOverride {
            return selectedTextOverride()
        }
        return getTextSelection()?.text
    }

    /// Returns the selected text and the AXUIElement, so the selection can be replaced later.
    func getTextSelection() -> TextSelection? {
        if let textSelectionOverride {
            return textSelectionOverride()
        }
        guard canInspectOtherApplications else { return nil }

        let element: AXUIElement
        if let focusedTextElementOverride {
            guard let overrideElement = focusedTextElementOverride() else { return nil }
            element = overrideElement
        } else {
            let systemWide = AXUIElementCreateSystemWide()
            var focusedElement: AnyObject?
            guard copyFocusedUIElement(from: systemWide, into: &focusedElement) == .success else {
                return nil
            }
            guard let focusedElement,
                  CFGetTypeID(focusedElement) == AXUIElementGetTypeID() else {
                return nil
            }
            element = focusedElement as! AXUIElement
        }

        if let selection = selectionOwnedByElement(element) {
            return selection
        }
        return findSelectionInDescendants(of: element)
    }

    /// Returns the focused text element (even without selection), for later insertion.
    func getFocusedTextElement(messagingTimeout: Float? = nil) -> AXUIElement? {
        queryFocusedTextElement(messagingTimeout: messagingTimeout).element
    }

    /// The focused text element, and whether accessibility showed where the focus is. Without
    /// that, a missing element does not mean that no text element was focused.
    private func queryFocusedTextElement(
        messagingTimeout: Float? = nil
    ) -> (element: AXUIElement?, focusIsKnown: Bool) {
        if let focusedTextElementOverride {
            guard let element = focusedTextElementOverride() else {
                return (nil, focusedElementHiddenOverride?() != true)
            }
            applyMessagingTimeout(messagingTimeout, to: element)
            return (element, true)
        }
        guard canInspectOtherApplications else { return (nil, false) }

        let systemWide = AXUIElementCreateSystemWide()
        applyMessagingTimeout(messagingTimeout, to: systemWide)
        var focusedElement: AnyObject?
        switch copyFocusedUIElement(
            from: systemWide,
            messagingTimeout: messagingTimeout,
            into: &focusedElement
        ) {
        case .success:
            break
        case .noValue:
            return (nil, focusedApplicationHasNoFocusedWindow(
                systemWide: systemWide,
                messagingTimeout: messagingTimeout
            ))
        default:
            return (nil, false)
        }

        guard let element = axElement(from: focusedElement) else { return (nil, false) }
        applyMessagingTimeout(messagingTimeout, to: element)
        if isLiveFieldTextRole(element) {
            return (element, true)
        }
        let descendantSearch = findEditableTextDescendant(of: element, messagingTimeout: messagingTimeout)
        if let descendant = descendantSearch.element {
            return (descendant, true)
        }
        let liesInEditableWebContent = axElementAttribute("AXEditableAncestor" as CFString, from: element) != nil
            || Self.focusedWebElementTakesText(
                valueSettable: isAttributeSettable(kAXValueAttribute as CFString, on: element),
                holdsTextMarkerSelection: hasAttributeValue("AXSelectedTextMarkerRange" as CFString, on: element)
            )
        return (nil, Self.focusedElementShowsKeyboardTarget(
            role: stringAttribute(kAXRoleAttribute as CFString, from: element),
            hostsWebContent: descendantSearch.foundWebArea,
            liesInEditableWebContent: liesInEditableWebContent
        ))
    }

    /// Whether a focused element without a text element shows where typing goes. Native apps
    /// focus a control inside the window, such as a list in Finder. Apps that draw their own
    /// content name the window itself: GNU Emacs, Qt apps such as OBS, and remote desktop
    /// clients such as Parsec. A paste can still land there (#1750).
    ///
    /// Apps that show a web view, such as Meta's Muse, can name the view or one of its
    /// containers while a field deep inside the web content has focus, beyond the reach of the
    /// descendant search. Web editors can also focus an element inside their editable region
    /// that has no text role. Neither shows that the paste missed a text field (#1937). A
    /// focused link or button on a web page contains no web area and lies outside editable
    /// content, so it still does.
    nonisolated static func focusedElementShowsKeyboardTarget(
        role: String?,
        hostsWebContent: Bool = false,
        liesInEditableWebContent: Bool = false
    ) -> Bool {
        role != kAXWindowRole && !hostsWebContent && !liesInEditableWebContent
    }

    /// Whether a focused web element without a text role takes typed text. Safari gives an
    /// editable region whose role is not a text role, such as a `contenteditable` composer with
    /// `role="group"`, `"application"` or `"region"`, no editable ancestor when the region itself
    /// has focus (#2031). Such an element still has a settable value and holds the caret as a
    /// text marker range. A focused slider has a settable value but no caret, and a focused
    /// button, link or dialog has neither.
    nonisolated static func focusedWebElementTakesText(
        valueSettable: Bool?,
        holdsTextMarkerSelection: Bool
    ) -> Bool {
        valueSettable == true && holdsTextMarkerSelection
    }

    /// Apps that build their accessibility tree on demand, such as Chromium browsers and Electron
    /// apps, name no focused element until it is built, even while one of their text fields has
    /// focus. They still name their focused window, so only an app without a focused window shows
    /// that nothing can take a paste.
    private func focusedApplicationHasNoFocusedWindow(
        systemWide: AXUIElement,
        messagingTimeout: Float?
    ) -> Bool {
        var focusedApplication: AnyObject?
        guard AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedApplicationAttribute as CFString,
            &focusedApplication
        ) == .success,
        let application = axElement(from: focusedApplication) else {
            return false
        }
        applyMessagingTimeout(messagingTimeout, to: application)
        var focusedWindow: AnyObject?
        return AXUIElementCopyAttributeValue(
            application,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindow
        ) == .noValue
    }

    /// Replaces the selected text on a previously captured AXUIElement.
    func replaceSelectedText(in selection: TextSelection, with text: String) -> Bool {
        insertTextAt(element: selection.element, text: text)
    }

    /// Inserts text at the cursor position of a previously captured AXUIElement.
    func insertTextAt(element: AXUIElement, text: String) -> Bool {
        if let insertTextAtOverride {
            return insertTextAtOverride(element, text)
        }
        guard !isHiddenTextInputProxy(element) else { return false }

        let result = AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            text as CFTypeRef
        )
        return result == .success
    }

    /// Inserts via Accessibility and checks whether the focused text value changed. Returns nil
    /// when the value still reads unchanged, so the caller pastes instead.
    ///
    /// The setter result does not decide this. Telegram applies the write right away but
    /// reports `kAXErrorFailure`, and other apps report success but ignore the write or only
    /// move the caret (#783). Some apps also update `AXValue` late. Pasting in these cases
    /// inserted the text twice (#1518, #1732). A write that reported success gets
    /// `accessibilityInsertionVerificationAttempts` to show up. A write that reported an error
    /// gets one check, so apps that reject it still get the paste without a delay.
    func insertTextAtAndVerifyChange(
        element: AXUIElement,
        text: String,
        bundleIdentifier: String? = nil
    ) async -> InsertionTiming? {
        guard let initialState = captureFocusedTextState(for: element) else { return nil }
        let writeSucceeded = insertTextAt(element: element, text: text)
        let insertedUptime = DispatchTime.now().uptimeNanoseconds
        func elapsedMilliseconds() -> UInt64 {
            (DispatchTime.now().uptimeNanoseconds - insertedUptime) / 1_000_000
        }
        let attempts = writeSucceeded ? max(0, accessibilityInsertionVerificationAttempts) : 0
        var currentValue: String?
        for attempt in 0...attempts {
            currentValue = captureFocusedTextState(for: element)?.value
            if let currentValue, currentValue != initialState.value {
                if !writeSucceeded {
                    logger.info("AX insertion reported an error, but the focused field shows the text")
                } else if attempt > 0 {
                    logger.info(
                        "AX insertion showed in the focused field after \(elapsedMilliseconds(), privacy: .public)ms"
                    )
                }
                return InsertionTiming(
                    insertedUptimeNanoseconds: insertedUptime,
                    verifiedUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds
                )
            }
            guard attempt < attempts, !Task.isCancelled else { break }
            try? await Task.sleep(for: accessibilityInsertionVerificationPollingDelay)
        }

        // The app accepted the write and then stopped exposing the value it exposed before, so
        // it changed or replaced the field. A paste would most likely insert the text again.
        if writeSucceeded, currentValue == nil, initialState.value != nil {
            logger.info("AX insertion accepted: the focused field became unreadable after the write")
            return InsertionTiming(insertedUptimeNanoseconds: insertedUptime, verifiedUptimeNanoseconds: nil)
        }
        logger.info(
            "AX insertion left the focused field unchanged after \(elapsedMilliseconds(), privacy: .public)ms; pasting instead: writeSucceeded=\(writeSucceeded, privacy: .public)"
        )
        // Only a full check of a readable field shows that the app ignored the write. A
        // cancelled check may have stopped before a late write showed up.
        if writeSucceeded, !Task.isCancelled,
           initialState.value != nil, currentValue == initialState.value,
           let processIdentifier = liveFieldProcessIdentifier(for: element) {
            // updateValue keeps an entry for an app without a bundle identifier.
            processesIgnoringAccessibilityInsertion.updateValue(bundleIdentifier, forKey: processIdentifier)
        }
        return nil
    }

    /// Whether this process already ignored an Accessibility insertion that reported success.
    private func processIgnoresAccessibilityInsertion(
        _ element: AXUIElement,
        bundleIdentifier: String?
    ) -> Bool {
        guard let processIdentifier = liveFieldProcessIdentifier(for: element),
              let recordedBundleIdentifier = processesIgnoringAccessibilityInsertion[processIdentifier] else {
            return false
        }
        // A new app can reuse the process identifier.
        guard recordedBundleIdentifier == bundleIdentifier else {
            processesIgnoringAccessibilityInsertion[processIdentifier] = nil
            return false
        }
        logger.info(
            "insertText skips AX insertion: the app ignored an earlier write, bundle=\(bundleIdentifier ?? "nil", privacy: .public)"
        )
        return true
    }

    /// Saves all current clipboard contents for later restoration.
    func saveClipboard(from pasteboard: NSPasteboard = .general) -> ClipboardSnapshot {
        Self.clipboardSnapshot(from: pasteboard.pasteboardItems ?? [])
    }

    /// Restores previously saved clipboard contents.
    func restoreClipboard(_ savedItems: ClipboardSnapshot, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        if !savedItems.isEmpty {
            pasteboard.writeObjects(Self.pasteboardItems(from: savedItems))
        }
    }

    func restoreClipboardIfNeeded(_ deferredRestore: DeferredClipboardRestore?) {
        guard let deferredRestore,
              let savedItems = deferredRestore.consumeSavedItems() else { return }
        let pasteboard = pasteboardProvider()
        guard pasteboard.changeCount == deferredRestore.ownedChangeCount else {
            logger.info(
                "Skipping deferred clipboard restore because the clipboard changed after the selection copy: changeCount=\(pasteboard.changeCount, privacy: .public), owned=\(deferredRestore.ownedChangeCount, privacy: .public)"
            )
            return
        }
        restoreClipboard(savedItems, to: pasteboard)
    }

    /// Restores a pending clipboard snapshot now instead of after its delay, for example
    /// before the app terminates.
    ///
    /// Restoring before the posted paste has landed would paste the restored clipboard instead
    /// of the dictation. Leaving the payload in place would lose the user's clipboard instead.
    /// So an unverified paste gets until `pendingPasteSettleWindow` after it was posted, which
    /// bounds the blocking wait, and the snapshot is restored afterwards. Termination is
    /// synchronous and the verification needs the main actor, so this sleeps instead of polling.
    func flushPendingClipboardRestore() {
        guard let pending = pendingClipboardRestore else { return }
        pendingClipboardRestore = nil
        pending.verification.cancel()
        pending.task.cancel()
        let pasteVerified = pendingPaste.map { $0.id == pending.id && $0.verified } ?? false
        if !pasteVerified {
            let remaining = ContinuousClock.now.duration(to: pending.pastedAt + pendingPasteSettleWindow)
            if remaining > .zero {
                let components = remaining.components
                Thread.sleep(
                    forTimeInterval: Double(components.seconds) + Double(components.attoseconds) / 1e18
                )
            }
        }
        restoreClipboardIfOwned(pending)
    }

#if !APPSTORE
    private var activeInsertions = 0
    var hasActiveInsertion: Bool { activeInsertions > 0 }
#endif

    var hasUnsettledPaste: Bool {
        guard let paste = pendingPaste, !paste.verified else { return false }
        return ContinuousClock.now < paste.pastedAt + pendingPasteSettleWindow
    }

    /// Waits until the latest synthetic paste was verified or `pendingPasteSettleWindow` has
    /// passed since it was posted. Until then the target may not have consumed the paste, so
    /// replacing the clipboard could make it insert other content, and inserting text directly
    /// could land before it. Every check reads the latest paste again, so a paste another
    /// caller posts during the wait is waited for too. Nothing between the return and the next
    /// clipboard write or insertion suspends, so no other paste can start in between.
    ///
    /// - Throws: `CancellationError` when the caller is cancelled while it has to wait. The
    ///   caller must then leave the clipboard and the target untouched.
    func settlePendingPaste(while stillNeeded: @MainActor () -> Bool = { true }) async throws {
        let checkInterval = min(pasteVerificationPollingDelay, .milliseconds(5))
        while hasUnsettledPaste {
            try Task.checkCancellation()
            guard stillNeeded() else { throw CancellationError() }
            try await Task.sleep(for: checkInterval)
        }
    }

#if !APPSTORE
    /// The generic settle window bounds the next clipboard operation. A focus
    /// change for Siri must also wait for a readable field's already running
    /// verification: it can still land after that short generic window.
    var hasPasteAwaitingSafeFocus: Bool {
        hasUnsettledPaste || pendingPaste?.deferredVerificationPending == true
    }

    var latestPasteID: UUID? { pendingPaste?.id }

    /// A hold that was already underway when verification failed must not
    /// take focus just because the polling deadline expired. A later fresh
    /// gesture is free to open Siri over the completed recovery/feedback.
    func readablePasteFailed(since gestureStart: UInt64) -> Bool {
        guard let failedAt = pendingPaste?.readableVerificationFailedAt else { return false }
        return failedAt >= gestureStart
    }

    private func finishReadablePasteVerification(id: UUID, state: PasteVerificationState, result: PasteVerification) {
        guard pendingPaste?.id == id else { return }
        if state.focusedTextState?.hasReadableText == true, result != .verified {
            pendingPaste?.readableVerificationFailedAt = DispatchTime.now().uptimeNanoseconds
        }
        pendingPaste?.deferredVerificationPending = false
    }

    func settlePendingPasteBeforeFocusChange(while stillNeeded: @MainActor () -> Bool) async throws {
        let checkInterval = min(pasteVerificationPollingDelay, .milliseconds(5))
        while hasPasteAwaitingSafeFocus {
            try Task.checkCancellation()
            guard stillNeeded() else { throw CancellationError() }
            try await Task.sleep(for: checkInterval)
        }
    }
#endif

    private func markPasteVerified(id: UUID) {
        guard pendingPaste?.id == id else { return }
        pendingPaste?.verified = true
    }

    /// Waits for the clipboard restore scheduled by the latest synthetic paste and returns
    /// the paste verification that selected its delay.
    @discardableResult
    func waitForPendingClipboardRestore() async -> PasteVerification? {
        guard let task = pendingClipboardRestore?.task else { return nil }
        return await task.value.verification
    }

    /// The verification and restore of the pending clipboard restore, taken together so a
    /// caller can time both without picking up the restore of a later insertion.
    func pendingClipboardRestoreTasks() -> (
        verification: Task<PasteVerification, Never>,
        restore: Task<ClipboardRestoreOutcome, Never>
    )? {
        pendingClipboardRestore.map { ($0.verification, $0.task) }
    }

    /// Waits for the paste verification of the pending clipboard restore, not for the restore.
    @discardableResult
    func waitForPendingPasteVerification() async -> PasteVerification? {
        guard let verification = pendingClipboardRestore?.verification else { return nil }
        return await verification.value
    }

        var hasPendingClipboardRestore: Bool {
        pendingClipboardRestore != nil
    }

    /// Resolves a restore still waiting from an earlier insertion before the clipboard is
    /// written again. While the clipboard still holds that insertion's payload, the earlier
    /// snapshot is handed over so the user's original clipboard is what finally gets restored.
    private func takeOverPendingClipboardRestore(on pasteboard: NSPasteboard) -> ClipboardSnapshot? {
        guard let pending = pendingClipboardRestore else { return nil }
        pendingClipboardRestore = nil
        pending.verification.cancel()
        pending.task.cancel()
        guard pending.pasteboard.name == pasteboard.name else {
            restoreClipboardIfOwned(pending)
            return nil
        }
        guard pasteboard.changeCount == pending.ownedChangeCount else {
            logger.info(
                "Dropping pending clipboard restore because the clipboard changed after insertion: changeCount=\(pasteboard.changeCount, privacy: .public), owned=\(pending.ownedChangeCount, privacy: .public)"
            )
            return nil
        }
        return pending.savedItems
    }

    /// Consumes a deferred selection-copy snapshot for a new insertion, but only while the
    /// clipboard still holds the copied selection.
    private func takeOverDeferredClipboardRestore(
        _ deferredRestore: DeferredClipboardRestore?,
        on pasteboard: NSPasteboard
    ) -> ClipboardSnapshot? {
        guard let deferredRestore,
              let savedItems = deferredRestore.consumeSavedItems() else { return nil }
        guard pasteboard.changeCount == deferredRestore.ownedChangeCount else {
            logger.info(
                "Ignoring deferred clipboard snapshot because the clipboard changed after the selection copy: changeCount=\(pasteboard.changeCount, privacy: .public), owned=\(deferredRestore.ownedChangeCount, privacy: .public)"
            )
            return nil
        }
        return savedItems
    }

    private func schedulePendingClipboardRestore(
        _ savedItems: ClipboardSnapshot,
        to pasteboard: NSPasteboard,
        ownedChangeCount: Int,
        pasteID id: UUID,
        pastedAt: ContinuousClock.Instant,
        verificationTask: Task<PasteVerification, Never>?,
        verificationState: PasteVerificationState,
        isTerminalApp: Bool,
        requiresPasteboardInsertion: Bool,
        pastedText: String,
        bundleId: String?
    ) {
        let verification = Task { @MainActor [weak self] () -> PasteVerification in
            guard let self else { return .notAwaited }
            let verification: PasteVerification
            if let verificationTask {
                verification = await verificationTask.value
            } else {
                verification = await waitForPasteVerification(using: verificationState)
                logPasteVerification(verification, bundleId: bundleId)
#if !APPSTORE
                finishReadablePasteVerification(id: id, state: verificationState, result: verification)
#endif
            }
            if verification == .verified {
                markPasteVerified(id: id)
            }
            return verification
        }
        let task = Task { @MainActor [weak self] () -> ClipboardRestoreOutcome in
            guard let self else { return ClipboardRestoreOutcome(verification: .notAwaited, restored: false) }
            let verification = await verification.value
            // A terminal that shows the pasted text has read the pasteboard, so the clipboard
            // can come back right away instead of after the fixed terminal delay (#2182).
            if isTerminalApp,
               await waitForTerminalToShowPaste(of: pastedText, using: verificationState, pastedAt: pastedAt) {
                logger.info(
                    "insertText terminal shows the pasted text: bundle=\(bundleId ?? "nil", privacy: .public), afterPasteMs=\(Self.milliseconds(pastedAt.duration(to: .now)), privacy: .public)"
                )
                let restored = finishPendingClipboardRestore(id: id)
                return ClipboardRestoreOutcome(verification: verification, restored: restored)
            }
            let restoreDelay = clipboardRestoreDelay(
                after: verification,
                isTerminalApp: isTerminalApp,
                requiresPasteboardInsertion: requiresPasteboardInsertion,
                pastedAt: pastedAt
            )
            if verification != .verified {
                logger.warning(
                    "insertText delaying clipboard restore after unverified paste: bundle=\(bundleId ?? "nil", privacy: .public), delay=\(String(describing: restoreDelay), privacy: .public)"
                )
            }
            try? await Task.sleep(for: restoreDelay)
            let restored = finishPendingClipboardRestore(id: id)
            return ClipboardRestoreOutcome(verification: verification, restored: restored)
        }
        pendingClipboardRestore = PendingClipboardRestore(
            id: id,
            pasteboard: pasteboard,
            savedItems: savedItems,
            ownedChangeCount: ownedChangeCount,
            pastedAt: pastedAt,
            verification: verification,
            task: task
        )
    }

    private func finishPendingClipboardRestore(id: UUID) -> Bool {
        // A later clipboard write or a flush already resolved this restore.
        guard let pending = pendingClipboardRestore, pending.id == id else { return false }
        pendingClipboardRestore = nil
        return restoreClipboardIfOwned(pending)
    }

    @discardableResult
    private func restoreClipboardIfOwned(_ pending: PendingClipboardRestore) -> Bool {
        guard pending.pasteboard.changeCount == pending.ownedChangeCount else {
            logger.info(
                "insertText skipped clipboard restore because the clipboard changed after insertion: changeCount=\(pending.pasteboard.changeCount, privacy: .public), owned=\(pending.ownedChangeCount, privacy: .public)"
            )
            return false
        }
        restoreClipboard(pending.savedItems, to: pending.pasteboard)
        logger.info(
            "insertText restored clipboard: changeCountAfterRestore=\(pending.pasteboard.changeCount, privacy: .public)"
        )
        return true
    }

    /// Polls the focused field of a terminal until it shows the pasted text more often than
    /// before the paste, or until `terminalPasteFallbackRestoreDelay` after the paste.
    ///
    /// A terminal shows pasted text only after it read the pasteboard and the shell or program
    /// echoed it, so that text proves the read that a changed caret or redraw cannot (#677).
    /// Reads of the pasteboard itself prove nothing: a lazy data provider learns only of the
    /// first reader, and clipboard sync tools read every new clipboard within milliseconds,
    /// transient markers or not. `NSPasteboard.changeCount` does not change on reads.
    ///
    /// - Returns: False when the terminal exposes no readable text, the text stays hidden (an
    ///   echo-less prompt, a program that shows a placeholder for pasted text) or the wait was
    ///   cancelled. The caller then waits out the rest of the fixed delay. Returns at the
    ///   deadline even while a read of an unresponsive terminal is still running.
    private func waitForTerminalToShowPaste(
        of text: String,
        using state: PasteVerificationState,
        pastedAt: ContinuousClock.Instant
    ) async -> Bool {
        // Text too short to prove anything is not worth reading the terminal for.
        guard text.lazy.filter({ !$0.isWhitespace }).count >= Self.terminalPasteMatchLength,
              let initialState = state.focusedTextState,
              let initialValue = initialState.value else { return false }
        let deadline = pastedAt + terminalPasteFallbackRestoreDelay
        let race = TerminalPasteRace()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.continuation = continuation
                race.poll = Task { @MainActor [weak self] in
                    let shown = await self?.pollTerminalUntilItShowsPaste(
                        of: text,
                        element: initialState.element,
                        initialValue: initialValue,
                        deadline: deadline
                    ) ?? false
                    race.finish(shown)
                }
                race.deadline = Task { @MainActor in
                    try? await Task.sleep(until: deadline, clock: .continuous)
                    race.finish(false)
                }
            }
        } onCancel: {
            Task { @MainActor in race.finish(false) }
        }
    }

    /// Settles `waitForTerminalToShowPaste` once, by the poll or by the deadline.
    @MainActor
    private final class TerminalPasteRace {
        var continuation: CheckedContinuation<Bool, Never>?
        var poll: Task<Void, Never>?
        var deadline: Task<Void, Never>?

        func finish(_ shown: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            poll?.cancel()
            deadline?.cancel()
            continuation.resume(returning: shown)
        }
    }

    private func pollTerminalUntilItShowsPaste(
        of text: String,
        element: AXUIElement,
        initialValue: String,
        deadline: ContinuousClock.Instant
    ) async -> Bool {
        // No read starts after the deadline; the restore runs then anyway.
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let currentValue = await readFocusedTextState(for: element, on: Self.terminalPasteReadQueue)?.value,
               // A scrollback of several megabytes takes tens of milliseconds to compare.
               await Task.detached(priority: .userInitiated, operation: {
                   Self.terminalTextShowsPaste(of: text, before: initialValue, after: currentValue)
               }).value {
                return true
            }
            try? await Task.sleep(for: pasteVerificationPollingDelay)
        }
        return false
    }

    /// Length of the start and end of the pasted text that are looked for. A terminal or a
    /// program inside it may wrap long text with borders or indentation, which only breaks a
    /// match that spans the wrap. Shorter text keeps the fixed delay: with whitespace ignored,
    /// it can turn up in unrelated output, such as "git" in "digital".
    nonisolated static let terminalPasteMatchLength = 12
    /// How far before the first difference between the texts before and after the paste the
    /// comparison starts, in UTF-8 bytes. Covers a match that begins in the shared text and
    /// runs through padding or line breaks.
    nonisolated static let terminalPasteComparisonMargin = 4096

    /// Whether a terminal's text `after` the paste shows both the start and the end of `text`
    /// more often than `before`. Whitespace is ignored because terminals wrap lines, pad them and turn
    /// tabs into spaces.
    nonisolated static func terminalTextShowsPaste(of text: String, before: String, after: String) -> Bool {
        let pasted = text.filter { !$0.isWhitespace }
        guard pasted.count >= terminalPasteMatchLength else { return false }
        let start = String(pasted.prefix(terminalPasteMatchLength))
        let end = String(pasted.suffix(terminalPasteMatchLength))
        // The text both share up to the first difference holds the same matches, so only the
        // rest is compared. A terminal that appends output keeps that rest short.
        let (beforeRest, afterRest) = textsFromFirstDifference(before, after)
        let before = beforeRest.filter { !$0.isWhitespace }
        let after = afterRest.filter { !$0.isWhitespace }
        // Both the start and the end must be new, so unrelated output that happens to repeat
        // one of them is not enough, and the start must come first. A wrap or border may sit
        // between them.
        guard [start, end].allSatisfy({ fragment in
            occurrences(of: fragment, in: after) > occurrences(of: fragment, in: before)
        }),
            let firstStart = after.range(of: start, options: .literal),
            let lastEnd = after.range(of: end, options: [.literal, .backwards]) else { return false }
        return firstStart.lowerBound <= lastEnd.lowerBound
    }

    /// Both texts from `terminalPasteComparisonMargin` bytes before their first difference.
    /// Both start at the same byte, so a scalar the cut splits decodes the same in both.
    private nonisolated static func textsFromFirstDifference(
        _ before: String,
        _ after: String
    ) -> (String, String) {
        var before = before
        var after = after
        // Text from Accessibility is bridged and slow to walk byte by byte.
        before.makeContiguousUTF8()
        after.makeContiguousUTF8()
        let beforeBytes = before.utf8
        let afterBytes = after.utf8
        var sharedLength = 0
        var beforeIndex = beforeBytes.startIndex
        var afterIndex = afterBytes.startIndex
        while beforeIndex != beforeBytes.endIndex, afterIndex != afterBytes.endIndex,
              beforeBytes[beforeIndex] == afterBytes[afterIndex] {
            sharedLength += 1
            beforeBytes.formIndex(after: &beforeIndex)
            afterBytes.formIndex(after: &afterIndex)
        }
        let start = max(0, sharedLength - terminalPasteComparisonMargin)
        guard start > 0 else { return (before, after) }
        return (
            String(decoding: beforeBytes.dropFirst(start), as: UTF8.self),
            String(decoding: afterBytes.dropFirst(start), as: UTF8.self)
        )
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let components = duration.components
        return Int(components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000)
    }

    private nonisolated static func occurrences(of fragment: String, in text: String) -> Int {
        var count = 0
        var searchRange = text.startIndex..<text.endIndex
        while let match = text.range(of: fragment, options: .literal, range: searchRange) {
            count += 1
            searchRange = match.upperBound..<text.endIndex
        }
        return count
    }

    /// How long to wait, counted from `now`, before the saved clipboard is restored.
    ///
    /// A terminal whose text never showed the paste keeps the payload until
    /// `terminalPasteFallbackRestoreDelay` after the paste was posted, so the time the
    /// verification took is not waited twice (#2108). A changed caret or redraw proves neither
    /// that it read `NSPasteboard` (#677) nor that the paste missed (#1974), so the hold counts
    /// from the paste whatever the verification found, as it already did when no state could
    /// be read and the verification returned at once.
    /// Other apps wait after the verification: the grace after a verified paste must not
    /// shrink to a restore right after the field changed (#677), and the fallbacks after an
    /// unverified paste are all the time a slow target gets.
    func clipboardRestoreDelay(
        after verification: PasteVerification,
        isTerminalApp: Bool,
        requiresPasteboardInsertion: Bool,
        pastedAt: ContinuousClock.Instant,
        now: ContinuousClock.Instant = .now
    ) -> Duration {
        if isTerminalApp {
            return max(.zero, now.duration(to: pastedAt + terminalPasteFallbackRestoreDelay))
        }
        if verification == .verified {
            return verifiedRestoreGraceDelay
        }
        if requiresPasteboardInsertion {
            return richTextPasteFallbackRestoreDelay
        }
        return defaultPasteFallbackRestoreDelay
    }

    private func isTerminalBundleIdentifier(_ bundleId: String) -> Bool {
        Self.builtInTerminalBundleIdentifiers.contains(bundleId)
            || terminalAppBundleIdentifiersProvider().contains(bundleId)
    }

    /// `isTerminalApp` is for terminals, which take a paste even though accessibility shows no
    /// text element or a field that the paste leaves unchanged.
    func capturePasteVerificationState(isTerminalApp: Bool = false) -> PasteVerificationState {
        let query = queryFocusedTextElement()
        return PasteVerificationState(
            focusedTextState: query.element.flatMap { captureFocusedTextState(for: $0) },
            // A found element whose state could not be captured is not proof of a missing field.
            noTextElementFocused: query.focusIsKnown && query.element == nil && !isTerminalApp,
            forwardsPasteToShell: isTerminalApp
        )
    }

    func captureInsertionContext() -> InsertionContext? {
        guard let state = captureFocusedTextState(),
              let text = insertionText(of: state),
              Range(text.selectedRange, in: text.value) != nil else {
            return nil
        }
        return insertionContext(
            value: text.value,
            selectedText: state.selectedText,
            selectedRange: text.selectedRange
        )
    }

    func captureLiveFieldTarget(expectedBundleIdentifier: String?) -> LiveFieldTarget? {
        guard canInspectOtherApplications else {
            logger.debug("Live field target rejected: Accessibility is not granted")
            return nil
        }
        guard let expectedBundleIdentifier else {
            logger.debug("Live field target rejected: target app has no bundle identifier")
            return nil
        }
        guard captureActiveApp().bundleId == expectedBundleIdentifier else {
            logger.debug("Live field target rejected: active app changed before capture")
            return nil
        }
        guard applicationSupportsVerifiedLiveFieldUpdates(expectedBundleIdentifier) else {
            logger.debug("Live field target rejected: app requires normal final insertion")
            return nil
        }
        guard let state = captureFocusedTextState(
            messagingTimeout: Self.liveFieldMessagingTimeout
        ) else {
            logger.debug("Live field target rejected: no readable focused text element")
            return nil
        }
        return makeLiveFieldTarget(
            from: state,
            applicationBundleIdentifier: expectedBundleIdentifier
        )
    }

    /// Pins the focused AX element without running the slower active-app context
    /// lookup. The full app and URL context is still captured after audio starts.
    func captureLiveFieldTargetAtRecordingRequest() -> LiveFieldRecordingRequestCapture? {
        guard canInspectOtherApplications else {
            logger.debug("Live field target rejected: Accessibility is not granted")
            return nil
        }
        guard let state = captureFocusedTextState(
            messagingTimeout: Self.liveFieldMessagingTimeout
        ) else {
            logger.debug("Live field target rejected: no readable focused text element")
            return nil
        }
        guard let processIdentifier = liveFieldProcessIdentifier(for: state.element),
              let activeApp = liveFieldApplicationMetadata(for: processIdentifier),
              let bundleIdentifier = activeApp.bundleId else {
            logger.debug("Live field target rejected: focused element has no running application")
            return nil
        }
        guard !isSecureTextElement(state.element) else {
            logger.debug("Pinned insertion target rejected: focused element is secure")
            return nil
        }

        let pinnedTarget = PinnedInsertionTarget(
            applicationBundleIdentifier: bundleIdentifier,
            applicationProcessIdentifier: processIdentifier,
            element: state.element,
            window: axElementAttribute(kAXWindowAttribute as CFString, from: state.element),
            originalInsertionContext: pinnedInsertionContext(from: state)
        )
        let liveFieldTarget = applicationSupportsVerifiedLiveFieldUpdates(bundleIdentifier)
            ? makeLiveFieldTarget(
                from: state,
                applicationBundleIdentifier: bundleIdentifier,
                processIdentifier: processIdentifier
            )
            : nil
        logger.info(
            "Pinned insertion target captured: bundle=\(bundleIdentifier, privacy: .public), liveUpdates=\(liveFieldTarget != nil, privacy: .public)"
        )
        return LiveFieldRecordingRequestCapture(
            activeApp: activeApp,
            pinnedTarget: pinnedTarget,
            liveFieldTarget: liveFieldTarget
        )
    }

    private func pinnedInsertionContext(from state: FocusedTextState) -> InsertionContext? {
        guard let text = insertionText(of: state),
              text.selectedRange.length == 0,
              state.selectedText?.isEmpty != false,
              Range(text.selectedRange, in: text.value) != nil else {
            return nil
        }
        return insertionContext(
            value: text.value,
            selectedText: state.selectedText,
            selectedRange: text.selectedRange
        )
    }

    /// The field text and selection that surround an insertion, without text the app generated
    /// for display only.
    private func insertionText(of state: FocusedTextState) -> (value: String, selectedRange: NSRange)? {
        guard let value = state.value, let selectedRange = state.selectedRange else { return nil }
        let generatedRanges = generatedTextRanges(
            in: state.element,
            valueLength: (value as NSString).length
        )
        guard !generatedRanges.isEmpty else { return (value, selectedRange) }
        return Self.removingGeneratedText(
            from: value,
            selectedRange: selectedRange,
            generatedRanges: generatedRanges
        )
    }

    /// Gecko includes CSS generated content in a field's value and caret offsets. Rich web
    /// editors such as Tiptap draw their placeholder that way, so an empty Firefox composer reads
    /// as "Ask anything" with the caret after it. Gecko marks those runs as auto-generated.
    private func generatedTextRanges(in element: AXUIElement, valueLength: Int) -> [NSRange] {
        if let generatedTextRangesOverride {
            return generatedTextRangesOverride(element)
        }
        guard valueLength > 0, isGeckoElement(element) else { return [] }

        var range = CFRange(location: 0, length: valueLength)
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return [] }
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXAttributedStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &value
        ) == .success,
            let attributedString = value as? NSAttributedString,
            attributedString.length == valueLength else {
            return []
        }

        return Self.generatedTextRanges(in: attributedString)
    }

    static func generatedTextRanges(in attributedString: NSAttributedString) -> [NSRange] {
        var generatedRanges: [NSRange] = []
        attributedString.enumerateAttribute(
            NSAttributedString.Key("auto-generated"),
            in: NSRange(location: 0, length: attributedString.length)
        ) { attribute, range, _ in
            // Gecko reports the flag as the string "true".
            let isGenerated = switch attribute {
            case let flag as String: flag == "true"
            case let flag as NSNumber: flag.boolValue
            default: false
            }
            if isGenerated {
                generatedRanges.append(range)
            }
        }
        return generatedRanges
    }

    private func isGeckoElement(_ element: AXUIElement) -> Bool {
        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(element, &processIdentifier) == .success,
              let bundleIdentifier = NSRunningApplication(
                processIdentifier: processIdentifier
              )?.bundleIdentifier else {
            return false
        }
        return Self.geckoBundleIdentifiers.contains(bundleIdentifier)
    }

    /// Removes `generatedRanges` from `value` and moves the selection onto the remaining text.
    /// A selection boundary inside generated text moves to where that text was.
    static func removingGeneratedText(
        from value: String,
        selectedRange: NSRange,
        generatedRanges: [NSRange]
    ) -> (value: String, selectedRange: NSRange)? {
        let text = value as NSString
        let fullRange = NSRange(location: 0, length: text.length)
        guard NSMaxRange(selectedRange) <= text.length else { return nil }

        var generated: [NSRange] = []
        for range in generatedRanges
            .map({ NSIntersectionRange($0, fullRange) })
            .filter({ $0.length > 0 })
            .sorted(by: { $0.location < $1.location }) {
            if let last = generated.last, range.location <= NSMaxRange(last) {
                generated[generated.count - 1] = NSUnionRange(last, range)
            } else {
                generated.append(range)
            }
        }

        func contentOffset(_ offset: Int) -> Int {
            offset - generated.reduce(0) { removed, range in
                removed + min(max(offset - range.location, 0), range.length)
            }
        }

        let content = NSMutableString()
        var location = 0
        for range in generated {
            content.append(text.substring(with: NSRange(location: location, length: range.location - location)))
            location = NSMaxRange(range)
        }
        content.append(text.substring(from: location))

        let start = contentOffset(selectedRange.location)
        let end = contentOffset(NSMaxRange(selectedRange))
        return (content as String, NSRange(location: start, length: end - start))
    }

    private func makeLiveFieldTarget(
        from state: FocusedTextState,
        applicationBundleIdentifier: String,
        processIdentifier knownProcessIdentifier: pid_t? = nil
    ) -> LiveFieldTarget? {
        guard !isSecureTextElement(state.element) else {
            logger.debug("Live field target rejected: focused element is secure")
            return nil
        }
        guard let value = state.value else {
            logger.debug("Live field target rejected: focused element has no readable value")
            return nil
        }
        guard let selectedRange = state.selectedRange else {
            logger.debug("Live field target rejected: focused element has no selected-text range")
            return nil
        }
        guard selectedRange.length == 0,
              state.selectedText?.isEmpty != false else {
            logger.debug("Live field target rejected: selection is not empty")
            return nil
        }
        guard Range(selectedRange, in: value) != nil else {
            logger.debug("Live field target rejected: selection is outside the readable value")
            return nil
        }
        guard isEligibleLiveFieldTarget(state.element) else {
            logger.debug("Live field target rejected: focused element is not eligible")
            return nil
        }
        guard let processIdentifier = knownProcessIdentifier
            ?? liveFieldProcessIdentifier(for: state.element) else {
            logger.debug("Live field target rejected: focused element has no owning process")
            return nil
        }

        let insertionContext = insertionContext(
            value: value,
            selectedText: state.selectedText,
            selectedRange: selectedRange
        )
        return LiveFieldTarget(
            applicationBundleIdentifier: applicationBundleIdentifier,
            applicationProcessIdentifier: processIdentifier,
            element: state.element,
            originalInsertionContext: insertionContext,
            expectedValue: value,
            expectedCaret: selectedRange,
            ownedRange: selectedRange,
            provisionalText: ""
        )
    }

    func replaceLiveFieldText(
        _ text: String,
        in target: inout LiveFieldTarget,
        knownTargetIsFocused: Bool? = nil
    ) -> LiveFieldMutationResult {
        guard let currentState = verifiedLiveFieldState(for: &target) else {
            return .detached
        }

        if text == target.provisionalText {
            return .applied(observation(from: currentState))
        }

        let targetWasFocused = knownTargetIsFocused ?? liveFieldTargetIsFocused(target)

        let expectedValue = (target.expectedValue as NSString).replacingCharacters(
            in: target.ownedRange,
            with: text
        )
        let replacementLength = (text as NSString).length
        let expectedCaret = NSRange(
            location: target.ownedRange.location + replacementLength,
            length: 0
        )
        let expectedOwnedRange = NSRange(
            location: target.ownedRange.location,
            length: replacementLength
        )

        guard setSelectedRange(target.ownedRange, on: target.element) else {
            return .detached
        }
        // The field decides whether the write arrived, not the setter result. Telegram applies
        // the write but reports `kAXErrorFailure`; treating that as ignored left the partial in
        // the field and inserted the final transcript a second time (#1818, same cause as #1732).
        let writeSucceeded = insertTextAt(element: target.element, text: text)

        // Only a write the app accepted may move the session to a recreated element. After an
        // error, the original element has to show the text.
        if writeSucceeded,
           targetWasFocused,
           !liveFieldTarget(
                target.element,
                hasValue: expectedValue,
                caret: expectedCaret
           ) {
            rebindLiveFieldTargetIfNeeded(
                &target,
                expectedValue: expectedValue,
                expectedCaret: expectedCaret
            )
        }

        if var resultingState = captureFocusedTextState(
            for: target.element,
            messagingTimeout: Self.liveFieldMessagingTimeout
        ),
           resultingState.value == expectedValue,
           resultingState.selectedRange != expectedCaret {
            _ = setSelectedRange(expectedCaret, on: target.element)
            resultingState = captureFocusedTextState(
                for: target.element,
                messagingTimeout: Self.liveFieldMessagingTimeout
            ) ?? resultingState
        }

        let bundleIdentifier = target.applicationBundleIdentifier
        guard liveFieldApplicationIsValid(for: target),
              let resultingState = captureFocusedTextState(
                for: target.element,
                messagingTimeout: Self.liveFieldMessagingTimeout
              ),
              resultingState.value == expectedValue,
              resultingState.selectedRange == expectedCaret,
              resultingState.selectedText?.isEmpty != false,
              resultingState.element == target.element else {
            _ = setSelectedRange(target.expectedCaret, on: target.element)
            if let unchangedState = captureFocusedTextState(
                for: target.element,
                messagingTimeout: Self.liveFieldMessagingTimeout
            ),
               unchangedState.element == target.element,
               unchangedState.value == target.expectedValue,
               unchangedState.selectedRange == target.expectedCaret,
               unchangedState.selectedText?.isEmpty != false {
                // An earlier partial in the field rules out a second insertion of the transcript.
                let outcome = target.hasAttemptedMutation
                    ? "an earlier partial is in the field, so the final transcript goes to Recent Transcriptions"
                    : "the final transcript uses normal insertion"
                logger.info(
                    "Live field stopped: bundle=\(bundleIdentifier, privacy: .public) left the field unchanged after the Accessibility write (writeReported=\(writeSucceeded, privacy: .public)); \(outcome, privacy: .public)"
                )
                return .detached
            }

            // The resulting state is not provably unchanged. Text may be
            // present, so paste is unsafe.
            logger.info(
                "Live field stopped: bundle=\(bundleIdentifier, privacy: .public) shows an unexpected field state after the Accessibility write; the final transcript goes to Recent Transcriptions instead of being inserted again"
            )
            target.hasAttemptedMutation = true
            return .detached
        }

        if !writeSucceeded {
            logger.info("Live-field AX write reported an error, but the field shows the text")
        }
        target.hasAttemptedMutation = true
        target.element = resultingState.element
        target.expectedValue = expectedValue
        target.expectedCaret = expectedCaret
        target.ownedRange = expectedOwnedRange
        target.provisionalText = text
        return .applied(observation(from: resultingState))
    }

    func captureFocusedTextObservation() -> FocusedTextObservation? {
        guard let state = captureFocusedTextState(),
              let value = state.value else {
            return nil
        }

        return FocusedTextObservation(
            element: state.element,
            value: value,
            selectedText: state.selectedText,
            selectedRange: state.selectedRange
        )
    }

    func recaptureFocusedTextObservation(
        matching observation: FocusedTextObservation
    ) -> FocusedTextObservation? {
        guard let state = captureFocusedTextState(),
              state.element == observation.element,
              let value = state.value else {
            return nil
        }

        return FocusedTextObservation(
            element: state.element,
            value: value,
            selectedText: state.selectedText,
            selectedRange: state.selectedRange
        )
    }

    enum FocusedTextElementMatch: Equatable {
        case same
        case different
        case unavailable
    }

    func focusedTextElementMatch(_ observation: FocusedTextObservation) -> FocusedTextElementMatch {
        guard let focusedElement = getFocusedTextElement() else { return .unavailable }
        return focusedElement == observation.element ? .same : .different
    }

    func canRestoreClipboard(afterPasteUsing state: PasteVerificationState) async -> Bool {
        guard let initialState = state.focusedTextState,
              let currentState = await readFocusedTextState(for: initialState.element) else {
            return false
        }
        return Self.focusedTextDidChange(from: initialState, to: currentState)
    }

    /// Inserts text into the focused application.
    ///
    /// A synthetic paste only waits for paste verification when the caller needs the paste to
    /// land before this returns (`autoEnter`, `awaitPasteVerification`), or when
    /// `detectMissedTextField` asks for it and the field is readable or known to be absent (see
    /// `InsertionResult.missedTextField`). With `deferMissedTextFieldDetection`, a readable field
    /// does not hold up the return: the paste returns `.notAwaited` and the verification goes on
    /// in `lastDeferredPasteVerification` (#2181). A missing field is still reported at once,
    /// since that needs no polling. With `preserveClipboard`, the clipboard restore runs
    /// afterwards and only while the clipboard still holds the generated payload.
    func insertText(
        _ text: String,
        preserveClipboard: Bool = false,
        autoEnter: Bool = false,
        outputFormat: String? = nil,
        deferredClipboardRestore: DeferredClipboardRestore? = nil,
        awaitPasteVerification: Bool = false,
        detectMissedTextField: Bool = false,
        deferMissedTextFieldDetection: Bool = false
    ) async throws -> InsertionResult {
#if !APPSTORE
        activeInsertions += 1
        defer { activeInsertions -= 1 }
#endif
        lastInsertionTiming = nil
        lastDeferredPasteVerification = nil
        Self.lastUncontrollableApplicationName = nil
        // Covers direct AX insertion too, so it cannot land before an earlier queued paste.
        try await settlePendingPaste()
        while isVerifyingAccessibilityInsertion {
            try await Task.sleep(for: .milliseconds(5))
            try await settlePendingPaste()
        }
        // Accessibility is optional (#1906): without it, the user pastes the text manually.
        guard isAccessibilityGranted else {
            // A cancelled insertion must not replace the clipboard or take over its restore.
            try Task.checkCancellation()
            return copyTextForManualPaste(
                text,
                outputFormat: outputFormat,
                deferredClipboardRestore: deferredClipboardRestore
            )
        }
        // macOS 27.3 drops a Cmd+V into an app TypeWhisper may not control, and refuses the
        // Accessibility write there too, so the text stays on the clipboard instead (#2054).
        if case .notAllowed(let appName) = frontmostApplicationControl() {
            try Task.checkCancellation()
            logger.info("insertText copied text for manual paste: TypeWhisper may not control the frontmost app")
            Self.lastUncontrollableApplicationName = appName
            return copyTextForManualPaste(
                text,
                outputFormat: outputFormat,
                deferredClipboardRestore: deferredClipboardRestore
            )
        }

        let formattedClipboardPayload = ClipboardContentFormatter.payload(for: text, outputFormat: outputFormat)
        let requiresPasteboardInsertion = ClipboardContentFormatter.requiresPasteboardInsertion(
            outputFormat: outputFormat
        )
        let activeApp = captureActiveApp()
        let appName = activeApp.name
        let bundleId = activeApp.bundleId
        let isTerminalApp = bundleId.map { isTerminalBundleIdentifier($0) } ?? false
        let requiresSyntheticPaste = bundleId.map {
            accessibilityInsertionExcludedBundleIdentifiers.contains($0)
        } ?? false
        let prefersSyntheticPaste = isTerminalApp || requiresSyntheticPaste

        logger.info(
            "insertText requested: app=\(appName ?? "nil", privacy: .public), bundle=\(bundleId ?? "nil", privacy: .public), preserveClipboard=\(preserveClipboard, privacy: .public), outputFormat=\(outputFormat ?? "plain", privacy: .public), prefersSyntheticPaste=\(prefersSyntheticPaste, privacy: .public)"
        )

        var holdsAccessibilityVerification = false
        defer {
            if holdsAccessibilityVerification { isVerifyingAccessibilityInsertion = false }
        }
        if preserveClipboard, !requiresPasteboardInsertion, !prefersSyntheticPaste,
           let focusedElement = getFocusedTextElement(),
           !isHiddenTextInputProxy(focusedElement),
           !processIgnoresAccessibilityInsertion(focusedElement, bundleIdentifier: bundleId) {
            isVerifyingAccessibilityInsertion = true
            holdsAccessibilityVerification = true
            if let accessibilityInsertionTiming = await insertTextAtAndVerifyChange(
                element: focusedElement,
                text: text,
                bundleIdentifier: bundleId
            ) {
                if autoEnter {
                    try? await Task.sleep(for: autoEnterDelay)
                    // A cancelled insertion keeps the text that landed but must not submit it.
                    if !Task.isCancelled { simulateReturn() }
                }
                logger.info(
                    "insertText completed via AX insertion: bundle=\(bundleId ?? "nil", privacy: .public), verified=\(accessibilityInsertionTiming.verifiedUptimeNanoseconds != nil, privacy: .public)"
                )
                restoreClipboardIfNeeded(deferredClipboardRestore)
                lastInsertionTiming = accessibilityInsertionTiming
                return .insertedViaAccessibility
            }
        }

        // A cancelled insertion must not paste text its AX write may have inserted already.
        try Task.checkCancellation()

        let pasteboard = pasteboardProvider()
        // Resolve an earlier restore before touching the clipboard so this insertion never
        // saves a previous dictation's payload as the user's original clipboard.
        let pendingOriginalItems = takeOverPendingClipboardRestore(on: pasteboard)
        let savedItems: ClipboardSnapshot = preserveClipboard
            ? (takeOverDeferredClipboardRestore(deferredClipboardRestore, on: pasteboard)
                ?? pendingOriginalItems
                ?? saveClipboard(from: pasteboard))
            : []
        let pasteVerificationState = autoEnter || awaitPasteVerification || preserveClipboard
            || detectMissedTextField
            ? capturePasteVerificationState(isTerminalApp: isTerminalApp)
            : nil
        // Only polling a readable field takes time; a missing field is known before the paste.
        let defersVerification = detectMissedTextField && deferMissedTextFieldDetection
            && !autoEnter && !awaitPasteVerification
            && pasteVerificationState?.focusedTextState?.hasReadableText == true
        let verifiesBeforeReturning = autoEnter || awaitPasteVerification
            || (detectMissedTextField && pasteVerificationState?.canVerifyPaste == true && !defersVerification)
        let initialChangeCount = pasteboard.changeCount

        // Set transcribed text on clipboard and simulate Cmd+V.
        // Text stays on clipboard as fallback if no text field is focused.
        pasteboard.clearContents()
        let generatedPayload = formattedClipboardPayload ?? ClipboardContentPayload(plainText: text)
        generatedPayload.write(
            to: pasteboard,
            markerTypes: Self.generatedPasteboardMarkerTypes(preserveClipboard: preserveClipboard)
        )
        let ownedChangeCount = pasteboard.changeCount
        // macOS 27.3 may grant posting keys separately from Accessibility (#2054). A paste
        // posted without it is dropped silently, so the log records the preflight answer.
        let postEventAccess = CGPreflightPostEventAccess()
        logger.info(
            "insertText using synthetic paste: bundle=\(bundleId ?? "nil", privacy: .public), preserveClipboard=\(preserveClipboard, privacy: .public), changeCountBefore=\(initialChangeCount, privacy: .public), changeCountAfterWrite=\(ownedChangeCount, privacy: .public), postEventAccess=\(postEventAccess, privacy: .public)"
        )
        simulatePaste()
        let pastedUptime = DispatchTime.now().uptimeNanoseconds
        let pasteID = UUID()
        let pastedAt = ContinuousClock.now
        pendingPaste = PendingPaste(id: pasteID, pastedAt: pastedAt)
#if !APPSTORE
        // Clipboard restoration can own the only readable-field verification.
        // Keep Siri's focus gate active even when the caller returned immediately.
        pendingPaste?.deferredVerificationPending = defersVerification
            || (preserveClipboard && !verifiesBeforeReturning
                && pasteVerificationState?.focusedTextState?.hasReadableText == true)
#endif
        if holdsAccessibilityVerification {
            // Insertions waiting for this one settle the paste before they continue.
            isVerifyingAccessibilityInsertion = false
            holdsAccessibilityVerification = false
        }

        // One verification serves both this call and the clipboard restore.
        var verificationTask: Task<PasteVerification, Never>?
        if verifiesBeforeReturning || defersVerification, let pasteVerificationState {
            verificationTask = Task { @MainActor [weak self] () -> PasteVerification in
                guard let self else { return .unverified(.focusedTextStateUnavailable) }
                let verification = await waitForPasteVerification(using: pasteVerificationState)
                logPasteVerification(verification, bundleId: bundleId)
                if verification == .verified {
                    markPasteVerified(id: pasteID)
                }
#if !APPSTORE
                finishReadablePasteVerification(id: pasteID, state: pasteVerificationState, result: verification)
#endif
                return verification
            }
        }

        // Register the restore before waiting for verification. An insertion or selection copy
        // that runs meanwhile then takes over the user's original clipboard instead of saving
        // this insertion's payload as the clipboard to restore.
        if preserveClipboard, let pasteVerificationState {
            schedulePendingClipboardRestore(
                savedItems,
                to: pasteboard,
                ownedChangeCount: ownedChangeCount,
                pasteID: pasteID,
                pastedAt: pastedAt,
                verificationTask: verificationTask,
                verificationState: pasteVerificationState,
                isTerminalApp: isTerminalApp,
                requiresPasteboardInsertion: requiresPasteboardInsertion,
                // Rich text output strips Markdown from the plain text the terminal pastes.
                pastedText: generatedPayload.plainText,
                bundleId: bundleId
            )
        }

        // Cancelling the caller does not cancel the verification: the pending restore still
        // waits for the paste to land (bounded by the polling attempts) before restoring.
        let verification: PasteVerification
        var verifiedUptime: UInt64?
        if defersVerification {
            lastDeferredPasteVerification = verificationTask
            verification = .notAwaited
        } else if let verificationTask {
            verification = await verificationTask.value
            if verification == .verified {
                verifiedUptime = DispatchTime.now().uptimeNanoseconds
            }
        } else {
            verification = .notAwaited
        }

        if autoEnter {
            // A native field that provably stayed unchanged still holds its earlier content, so
            // Return would submit that instead of the dictation (#1860). Every other result keeps
            // Return: the paste may still have landed there.
            if verification == .unverified(.focusedTextUnchanged),
               pasteVerificationState?.focusedTextState?.showsLandedPaste == true {
                logger.info("insertText skipped Auto Enter: the paste missed the focused field")
            } else {
                try? await Task.sleep(for: autoEnterDelay)
                simulateReturn()
            }
        }

        lastInsertionTiming = InsertionTiming(
            insertedUptimeNanoseconds: pastedUptime,
            verifiedUptimeNanoseconds: verifiedUptime
        )
        return .pasted(verification: verification)
    }

    /// Leaves the text on the clipboard for a manual paste. The user's clipboard is not restored:
    /// the text has to stay there until it is pasted.
    private func copyTextForManualPaste(
        _ text: String,
        outputFormat: String?,
        deferredClipboardRestore: DeferredClipboardRestore?
    ) -> InsertionResult {
        let pasteboard = pasteboardProvider()
        // Cancel restores that would overwrite the text with an older clipboard.
        _ = takeOverPendingClipboardRestore(on: pasteboard)
        _ = takeOverDeferredClipboardRestore(deferredClipboardRestore, on: pasteboard)
        pasteboard.clearContents()
        let payload = ClipboardContentFormatter.payload(for: text, outputFormat: outputFormat)
            ?? ClipboardContentPayload(plainText: text)
        payload.write(to: pasteboard)
        logger.info("insertText copied text for manual paste")
        lastInsertionTiming = InsertionTiming(
            insertedUptimeNanoseconds: DispatchTime.now().uptimeNanoseconds,
            verifiedUptimeNanoseconds: nil
        )
        return .copiedToClipboard
    }

    private func waitForPasteVerification(using state: PasteVerificationState) async -> PasteVerification {
        guard state.focusedTextState != nil else {
            return .unverified(state.noTextElementFocused ? .noFocusedTextElement : .focusedTextStateUnavailable)
        }

        let attempts = max(0, pasteVerificationAttempts)
        for attempt in 0...attempts {
            if await canRestoreClipboard(afterPasteUsing: state) {
                return .verified
            }
            guard attempt < attempts, !Task.isCancelled else { break }
            try? await Task.sleep(for: pasteVerificationPollingDelay)
        }

        guard let initialState = state.focusedTextState else {
            return .unverified(.focusedTextStateUnavailable)
        }
        // Classify a field that may prove a missed paste before the final sample: the reads wait
        // on the read queue, and a paste that lands meanwhile must still count as verified.
        // Web input proxies can consume the paste without exposing a text or selection change.
        let fieldKind = initialState.hasReadableText && !state.forwardsPasteToShell
            ? await pastedFieldKind(of: initialState.element)
            : nil
        guard let currentState = await readFocusedTextState(for: initialState.element) else {
            return .unverified(.focusedTextStateUnavailable)
        }
        if Self.focusedTextDidChange(from: initialState, to: currentState) {
            return .verified
        }
        // Only a field readable before and after the paste proves that the paste missed it.
        guard initialState.hasReadableText, currentState.keepsReadableText(of: initialState) else {
            return .unverified(.focusedTextStateUnavailable)
        }
        // A terminal field that stayed unchanged does not show that the paste missed (#1974).
        guard let fieldKind else {
            return .unverified(.inputProxyUnchanged)
        }
        switch fieldKind.ancestry {
        case .web:
            return .unverified(.webContentUnchanged)
        case .unknown:
            return .unverified(.focusedTextAncestryUnavailable)
        case .native:
            if fieldKind.isInputProxy {
                return .unverified(.inputProxyUnchanged)
            }
            // The paste missed a native field, so the next insertion into this app tries
            // Accessibility again instead of relying on the paste.
            if let processIdentifier = liveFieldProcessIdentifier(for: initialState.element) {
                processesIgnoringAccessibilityInsertion[processIdentifier] = nil
            }
            return .unverified(.focusedTextUnchanged)
        }
    }

    private func logPasteVerification(_ verification: PasteVerification, bundleId: String?) {
        switch verification {
        case .verified:
            logger.info("insertText paste verified: bundle=\(bundleId ?? "nil", privacy: .public)")
        case .unverified(let reason):
            logger.info(
                "insertText paste unverified: bundle=\(bundleId ?? "nil", privacy: .public), reason=\(reason.rawValue, privacy: .public)"
            )
        case .notAwaited:
            break
        }
    }

    func focusedElementPosition() -> CGPoint? {
        guard canInspectOtherApplications else { return nil }
        let systemWide = AXUIElementCreateSystemWide()

        var focusedElement: AnyObject?
        let result = copyFocusedUIElement(from: systemWide, into: &focusedElement)
        guard result == .success, let element = focusedElement else {
            return nil
        }

        let axElement = element as! AXUIElement

        // Try to get the caret position from selected text range
        if let rect = caretRect(from: axElement) {
            return CGPoint(x: rect.origin.x + rect.width, y: rect.origin.y + rect.height)
        }

        // Fallback: get position of focused element
        return elementPosition(from: axElement)
    }

    private func caretRect(from element: AXUIElement) -> CGRect? {
        var selectedRangeValue: AnyObject?
        let rangeResult = AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &selectedRangeValue
        )
        guard rangeResult == .success, let rangeValue = selectedRangeValue else { return nil }

        var bounds: CFTypeRef?
        let boundsResult = AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, rangeValue, &bounds
        )
        guard boundsResult == .success, let boundsValue = bounds else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsValue as! AXValue, .cgRect, &rect) else { return nil }
        return rect
    }

    private func elementPosition(from element: AXUIElement) -> CGPoint? {
        var positionValue: AnyObject?
        let posResult = AXUIElementCopyAttributeValue(
            element, kAXPositionAttribute as CFString, &positionValue
        )
        guard posResult == .success, let posValue = positionValue else { return nil }

        var point = CGPoint.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    nonisolated static let simulatedReturnEventMarker: Int64 = 0x545752455455524E
    /// Marks the synthetic Cmd+V and Cmd+C so the hotkey handling lets them pass.
    nonisolated static let simulatedClipboardShortcutEventMarker: Int64 = 0x5457434C49504244

    func simulateReturn() {
        if let returnSimulatorOverride {
            returnSimulatorOverride()
            return
        }
#if !APPSTORE
        let returnKeyCode: CGKeyCode = 0x24
        let eventSource = CGEventSource(stateID: .combinedSessionState)
        let tapLocation: CGEventTapLocation = .cghidEventTap
        let keyDown = CGEvent(keyboardEventSource: eventSource, virtualKey: returnKeyCode, keyDown: true)
        keyDown?.setIntegerValueField(.eventSourceUserData, value: Self.simulatedReturnEventMarker)
        keyDown?.flags = []
        keyDown?.post(tap: tapLocation)

        let keyUp = CGEvent(keyboardEventSource: eventSource, virtualKey: returnKeyCode, keyDown: false)
        keyUp?.setIntegerValueField(.eventSourceUserData, value: Self.simulatedReturnEventMarker)
        keyUp?.flags = []
        keyUp?.post(tap: tapLocation)
#endif
    }

    /// Command as a real left Command key reports it: the device-independent flag plus the
    /// left-Command device bit (`NX_DEVICELCMDKEYMASK`). Flutter tracks modifiers by the device
    /// bits. Without it, Flutter sees a plain V, and the Edit menu pastes into its hidden input
    /// view instead of the visible field (#1809).
    nonisolated static let clipboardShortcutFlags = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)

    private func simulatePaste() {
        if let pasteSimulatorOverride {
            pasteSimulatorOverride()
            return
        }
#if !APPSTORE
        let vKeyCode = virtualKeyCode(for: "v") ?? 0x09 // Fallback to QWERTY
        // Use nil source + .cgSessionEventTap for App Sandbox compatibility
        let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: true)
        keyDown?.setIntegerValueField(.eventSourceUserData, value: Self.simulatedClipboardShortcutEventMarker)
        keyDown?.flags = Self.clipboardShortcutFlags
        keyDown?.post(tap: .cgSessionEventTap)

        let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: vKeyCode, keyDown: false)
        keyUp?.setIntegerValueField(.eventSourceUserData, value: Self.simulatedClipboardShortcutEventMarker)
        keyUp?.flags = Self.clipboardShortcutFlags
        keyUp?.post(tap: .cgSessionEventTap)
#endif
    }

    private func simulateCopy() {
        if let copySimulatorOverride {
            copySimulatorOverride()
            return
        }
#if !APPSTORE
        let cKeyCode = virtualKeyCode(for: "c") ?? 0x08 // Fallback to QWERTY
        let keyDown = CGEvent(keyboardEventSource: nil, virtualKey: cKeyCode, keyDown: true)
        keyDown?.setIntegerValueField(.eventSourceUserData, value: Self.simulatedClipboardShortcutEventMarker)
        keyDown?.flags = Self.clipboardShortcutFlags
        keyDown?.post(tap: .cgSessionEventTap)

        let keyUp = CGEvent(keyboardEventSource: nil, virtualKey: cKeyCode, keyDown: false)
        keyUp?.setIntegerValueField(.eventSourceUserData, value: Self.simulatedClipboardShortcutEventMarker)
        keyUp?.flags = Self.clipboardShortcutFlags
        keyUp?.post(tap: .cgSessionEventTap)
#endif
    }

    /// Resolves the virtual key code for a character in the current keyboard layout.
    /// Uses Carbon HIToolbox APIs to scan all key codes and match against the layout.
    private func virtualKeyCode(for character: String) -> CGKeyCode? {
        let source = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        guard let layoutDataRef = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = unsafeBitCast(layoutDataRef, to: CFData.self)
        let keyLayoutPtr = unsafeBitCast(CFDataGetBytePtr(layoutData), to: UnsafePointer<UCKeyboardLayout>.self)

        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0

        for keyCode: UInt16 in 0...127 {
            deadKeyState = 0
            let status = UCKeyTranslate(
                keyLayoutPtr,
                keyCode,
                UInt16(kUCKeyActionDown),
                0, // no modifiers
                UInt32(LMGetKbdType()),
                UInt32(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
            if status == noErr && length > 0 {
                let s = String(utf16CodeUnits: chars, count: length)
                if s == character {
                    return CGKeyCode(keyCode)
                }
            }
        }
        return nil
    }

    /// Attempts to get selected text by simulating Cmd+C. Saves and restores the clipboard.
    func getTextSelectionViaCopy() async -> String? {
        guard let copiedSelection = await getTextSelectionViaCopy(deferClipboardRestore: false) else {
            return nil
        }
        return copiedSelection.text
    }

    /// Attempts Cmd+C while carrying the original clipboard snapshot into the later insertion step.
    func getTextSelectionViaCopyPreservingClipboardForInsertion() async -> CopiedTextSelection? {
        await getTextSelectionViaCopy(deferClipboardRestore: true)
    }

    private func getTextSelectionViaCopy(deferClipboardRestore: Bool) async -> CopiedTextSelection? {
        // The copy replaces the clipboard, which an earlier queued paste may still read.
        do {
            try await settlePendingPaste()
        } catch {
            return nil
        }
        if let textSelectionViaCopyOverride {
            let pasteboard = pasteboardProvider()
            let savedItems = takeOverPendingClipboardRestore(on: pasteboard)
                ?? saveClipboard(from: pasteboard)
            guard let text = textSelectionViaCopyOverride(), !text.isEmpty else {
                restoreClipboard(savedItems, to: pasteboard)
                return nil
            }
            let deferredRestore = DeferredClipboardRestore(
                savedItems: savedItems,
                ownedChangeCount: pasteboard.changeCount
            )
            if !deferClipboardRestore {
                restoreClipboardIfNeeded(deferredRestore)
            }
            return CopiedTextSelection(text: text, deferredClipboardRestore: deferredRestore)
        }
        // Without Accessibility, or in an app TypeWhisper may not control (#2054), the copy never
        // arrives, and an unrelated clipboard change could pass for the selection; do not wait.
        guard isAccessibilityGranted, frontmostApplicationControl() == .allowed else { return nil }

        let pasteboard = pasteboardProvider()

        // Save current clipboard contents (all types). A restore still pending from an earlier
        // insertion holds the user's original clipboard, so continue from that snapshot.
        let savedItems = takeOverPendingClipboardRestore(on: pasteboard)
            ?? saveClipboard(from: pasteboard)

        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            let initialChangeCount = pasteboard.changeCount
            simulateCopy()

            guard await waitForPasteboardChange(on: pasteboard, after: initialChangeCount) else {
                if attempt < maxAttempts {
                    try? await Task.sleep(for: copySelectionRetryDelay)
                    continue
                }
                restoreClipboard(savedItems, to: pasteboard)
                return nil
            }

            try? await Task.sleep(for: copySelectionReadSettleDelay)

            // Read copied text
            let copiedText = pasteboard.string(forType: .string)

            guard let text = copiedText, !text.isEmpty else {
                restoreClipboard(savedItems, to: pasteboard)
                if attempt < maxAttempts {
                    try? await Task.sleep(for: copySelectionRetryDelay)
                    continue
                }
                return nil
            }

            let deferredRestore = DeferredClipboardRestore(
                savedItems: savedItems,
                ownedChangeCount: pasteboard.changeCount
            )
            if !deferClipboardRestore {
                restoreClipboardIfNeeded(deferredRestore)
            }

            return CopiedTextSelection(text: text, deferredClipboardRestore: deferredRestore)
        }
        restoreClipboard(savedItems, to: pasteboard)
        return nil
    }

    private func waitForPasteboardChange(on pasteboard: NSPasteboard, after changeCount: Int) async -> Bool {
        let attempts = 100
        for attempt in 0...attempts {
            if pasteboard.changeCount != changeCount {
                return true
            }
            guard attempt < attempts else { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Public wrapper for simulatePaste(), for use by PromptPaletteHandler.
    func pasteFromClipboard() {
        simulatePaste()
    }

    static func clipboardSnapshot(from items: [NSPasteboardItem]) -> ClipboardSnapshot {
        items.map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                if let data = item.data(forType: type) { return (type, data) }
                // A confidential marker counts without data too, and must survive the restore.
                return ConfidentialClipboard.markerTypes.contains(type) ? (type, Data()) : nil
            })
        }
    }

    static func pasteboardItems(from snapshot: ClipboardSnapshot) -> [NSPasteboardItem] {
        snapshot.map { itemSnapshot in
            let item = NSPasteboardItem()
            for (type, data) in itemSnapshot {
                item.setData(data, forType: type)
            }
            return item
        }
    }

    private static func focusedTextDidChange(
        from initialState: FocusedTextState,
        to currentState: FocusedTextState
    ) -> Bool {
        focusedTextDidChange(
            from: (initialState.value, initialState.selectedText, initialState.selectedRange),
            to: (currentState.value, currentState.selectedText, currentState.selectedRange)
        )
    }

    static func focusedTextDidChange(
        from initialState: (value: String?, selectedText: String?, selectedRange: NSRange?),
        to currentState: (value: String?, selectedText: String?, selectedRange: NSRange?)
    ) -> Bool {
        // An attribute that became unreadable is no evidence of a paste: the read may have failed.
        func changed<T: Equatable>(_ initial: T?, _ current: T?) -> Bool {
            current != nil && current != initial
        }
        return changed(initialState.value, currentState.value) ||
            changed(initialState.selectedText, currentState.selectedText) ||
            changed(initialState.selectedRange, currentState.selectedRange)
    }

    private func selectionOwnedByElement(_ element: AXUIElement) -> TextSelection? {
        var selectedText: AnyObject?
        let selectedTextResult = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextAttribute as CFString,
            &selectedText
        )
        if selectedTextResult == .success,
           let text = selectedText as? String,
           !text.isEmpty {
            return TextSelection(text: text, element: element)
        }

        guard let text = selectedTextFromFocusedState(for: element) else {
            return nil
        }
        return TextSelection(text: text, element: element)
    }

    private func findSelectionInDescendants(of root: AXUIElement) -> TextSelection? {
        findSelectionInDescendants(of: root, maxDepth: 6, maxNodes: 80)
    }

    /// The first editable text element below `root`, and whether the search passed a web area,
    /// whose focused field can lie beyond the search limits.
    private func findEditableTextDescendant(
        of root: AXUIElement,
        messagingTimeout: Float? = nil
    ) -> (element: AXUIElement?, foundWebArea: Bool) {
        var queue: [(element: AXUIElement, depth: Int)] = childElements(of: root).map { ($0, 1) }
        var visited = 0
        var foundWebArea = false

        while !queue.isEmpty && visited < 80 {
            let current = queue.removeFirst()
            visited += 1
            applyMessagingTimeout(messagingTimeout, to: current.element)

            let role = stringAttribute(kAXRoleAttribute as CFString, from: current.element)
            if role == "AXWebArea" {
                foundWebArea = true
            }
            if let role, Self.liveFieldTextRoles.contains(role),
               selectedRangeAttribute(from: current.element) != nil {
                return (current.element, foundWebArea)
            }

            if current.depth < 6 {
                queue.append(contentsOf: childElements(of: current.element).map {
                    ($0, current.depth + 1)
                })
            }
        }

        return (nil, foundWebArea)
    }

    private func findSelectionInDescendants(
        of root: AXUIElement,
        maxDepth: Int,
        maxNodes: Int
    ) -> TextSelection? {
        var queue: [(element: AXUIElement, depth: Int)] = childElements(of: root).map { ($0, 1) }
        var visited = 0

        while !queue.isEmpty && visited < maxNodes {
            let current = queue.removeFirst()
            visited += 1

            if let selection = selectionOwnedByElement(current.element) {
                return selection
            }

            if current.depth < maxDepth {
                queue.append(contentsOf: childElements(of: current.element).map { ($0, current.depth + 1) })
            }
        }

        return nil
    }

    private func childElements(of element: AXUIElement) -> [AXUIElement] {
        var children: [AXUIElement] = []
        for attribute in [
            kAXChildrenAttribute as CFString,
            kAXContentsAttribute as CFString,
            "AXVisibleChildren" as CFString
        ] {
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
                continue
            }

            if let child = axElement(from: value) {
                children.append(child)
            } else if let childArray = value as? [AXUIElement] {
                children.append(contentsOf: childArray)
            } else if let objectArray = value as? [AnyObject] {
                children.append(contentsOf: objectArray.compactMap { axElement(from: $0) })
            }
        }
        return children
    }

    private nonisolated func axElement(from value: AnyObject?) -> AXUIElement? {
        guard let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private nonisolated func axElementAttribute(
        _ attribute: CFString,
        from element: AXUIElement
    ) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return axElement(from: value)
    }

    private func selectedTextFromFocusedState(for element: AXUIElement) -> String? {
        if let selectedRangesText = selectedTextFromSelectedTextRangesAttribute(for: element) {
            return selectedRangesText
        }

        var selectedRangeValue: AnyObject?
        let selectedRangeResult = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &selectedRangeValue
        )
        if selectedRangeResult == .success,
           let selectedRangeValue,
           let selectedRangeText = selectedText(from: selectedRangeValue, for: element) {
            return selectedRangeText
        }

        guard let state = captureFocusedTextState(for: element),
              let selectedRange = state.selectedRange else {
            return nil
        }

        return selectedText(from: selectedRange, value: state.value)
    }

    private func selectedTextFromSelectedTextRangesAttribute(for element: AXUIElement) -> String? {
        var selectedRangesValue: AnyObject?
        let selectedRangesResult = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangesAttribute as CFString,
            &selectedRangesValue
        )
        let selectedRanges = selectedRangesValue as? [AnyObject]
        guard selectedRangesResult == .success,
              let selectedRanges,
              !selectedRanges.isEmpty else {
            return nil
        }

        let fragments = selectedRanges.compactMap { selectedText(from: $0, for: element) }
        guard !fragments.isEmpty else { return nil }
        return fragments.joined(separator: "\n")
    }

    private func selectedText(from rangeValue: AnyObject, for element: AXUIElement) -> String? {
        if let parameterizedText = stringForRange(rangeValue, from: element) {
            return parameterizedText
        }

        guard let range = nsRange(from: rangeValue),
              let value = stringAttribute(kAXValueAttribute as CFString, from: element) else {
            return nil
        }

        return selectedText(from: range, value: value)
    }

    private func stringForRange(_ rangeValue: AnyObject, from element: AXUIElement) -> String? {
        var textValue: AnyObject?
        let stringForRangeResult = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &textValue
        )
        let text = textValue as? String
        guard stringForRangeResult == .success,
              let text,
              !text.isEmpty else {
            return nil
        }

        return text
    }

    private func selectedText(from range: NSRange, value: String?) -> String? {
        guard let value,
              range.length > 0,
              let stringRange = Range(range, in: value) else {
            return nil
        }

        let text = String(value[stringRange])
        return text.isEmpty ? nil : text
    }

    private struct AccessibilityElementReference: @unchecked Sendable {
        let element: AXUIElement
    }

    private struct FocusedTextReading: Sendable {
        let value: String?
        let placeholder: String?
        let selectedText: String?
        let selectedRange: NSRange?
    }

    /// Runs `read` on `pasteVerificationReadQueue`, off the main actor.
    private func readOffMainActor<Value: Sendable>(
        _ element: AXUIElement,
        on queue: DispatchQueue = TextInsertionService.pasteVerificationReadQueue,
        _ read: @escaping @Sendable (TextInsertionService, AXUIElement) -> Value
    ) async -> Value {
        let reference = AccessibilityElementReference(element: element)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: read(self, reference.element))
            }
        }
    }

    /// `captureFocusedTextState(for:)` for the paste verification, read off the main actor
    /// (#2181). Test overrides answer on the main actor as before.
    private func readFocusedTextState(
        for element: AXUIElement,
        on queue: DispatchQueue = TextInsertionService.pasteVerificationReadQueue
    ) async -> FocusedTextState? {
        if focusedTextStateOverride != nil || setMessagingTimeoutOverride != nil {
            return captureFocusedTextState(for: element)
        }
        let reading = await readOffMainActor(element, on: queue) { service, element in
            _ = AXUIElementSetMessagingTimeout(element, Self.pasteVerificationMessagingTimeout)
            return FocusedTextReading(
                value: service.stringAttribute(kAXValueAttribute as CFString, from: element),
                placeholder: service.stringAttribute(kAXPlaceholderValueAttribute as CFString, from: element),
                selectedText: service.stringAttribute(kAXSelectedTextAttribute as CFString, from: element),
                selectedRange: service.selectedRangeAttribute(from: element)
            )
        }
        return FocusedTextState(
            element: element,
            value: normalizedTextValue(
                reading.value,
                placeholder: reading.placeholder,
                selectedRange: reading.selectedRange
            ),
            selectedText: reading.selectedText,
            selectedRange: reading.selectedRange
        )
    }

    private func captureFocusedTextState(messagingTimeout: Float? = nil) -> FocusedTextState? {
        guard let element = getFocusedTextElement(messagingTimeout: messagingTimeout) else { return nil }
        return captureFocusedTextState(for: element, messagingTimeout: messagingTimeout)
    }

    private func captureFocusedTextState(
        for element: AXUIElement,
        messagingTimeout: Float? = nil
    ) -> FocusedTextState? {
        applyMessagingTimeout(messagingTimeout, to: element)
        if let focusedTextStateOverride {
            guard let snapshot = focusedTextStateOverride(element) else { return nil }
            return FocusedTextState(
                element: element,
                value: normalizedTextValue(
                    snapshot.value,
                    placeholder: focusedTextPlaceholderOverride?(element),
                    selectedRange: snapshot.selectedRange
                ),
                selectedText: snapshot.selectedText,
                selectedRange: snapshot.selectedRange
            )
        }

        let selectedRange = selectedRangeAttribute(from: element)
        return FocusedTextState(
            element: element,
            value: normalizedTextValue(
                stringAttribute(kAXValueAttribute as CFString, from: element),
                placeholder: stringAttribute(kAXPlaceholderValueAttribute as CFString, from: element),
                selectedRange: selectedRange
            ),
            selectedText: stringAttribute(kAXSelectedTextAttribute as CFString, from: element),
            selectedRange: selectedRange
        )
    }

    private func normalizedTextValue(
        _ value: String?,
        placeholder: String?,
        selectedRange: NSRange?
    ) -> String? {
        guard let value,
              let placeholder,
              !placeholder.isEmpty,
              value == placeholder,
              selectedRange == NSRange(location: 0, length: 0) else {
            return value
        }

        // Chromium/Electron content-editable fields can expose their visible
        // placeholder through AXValue. It disappears on the first real write,
        // so treating it as document content would make verification detach.
        return ""
    }

    private func insertionContext(
        value: String,
        selectedText: String?,
        selectedRange: NSRange
    ) -> InsertionContext {
        let stringRange = Range(selectedRange, in: value)
        let previousCharacter = stringRange.flatMap { range in
            range.lowerBound > value.startIndex
                ? value[value.index(before: range.lowerBound)]
                : nil
        }
        let nextCharacter = stringRange.flatMap { range in
            range.upperBound < value.endIndex ? value[range.upperBound] : nil
        }

        return InsertionContext(
            value: value,
            selectedRange: selectedRange,
            selectedText: selectedText,
            previousCharacter: previousCharacter,
            nextCharacter: nextCharacter
        )
    }

    private func verifiedLiveFieldState(for target: inout LiveFieldTarget) -> FocusedTextState? {
        guard liveFieldApplicationIsValid(for: target) else {
            return nil
        }
        guard let state = captureFocusedTextState(
                for: target.element,
                messagingTimeout: Self.liveFieldMessagingTimeout
              ),
              state.value == target.expectedValue,
              state.selectedRange == target.expectedCaret,
              state.selectedText?.isEmpty != false else {
            return nil
        }
        return FocusedTextState(
            element: target.element,
            value: target.expectedValue,
            selectedText: nil,
            selectedRange: target.expectedCaret
        )
    }

    private func liveFieldTarget(
        _ element: AXUIElement,
        hasValue expectedValue: String,
        caret expectedCaret: NSRange
    ) -> Bool {
        guard let state = captureFocusedTextState(
            for: element,
            messagingTimeout: Self.liveFieldMessagingTimeout
        ) else {
            return false
        }
        return state.value == expectedValue
            && state.selectedRange == expectedCaret
            && state.selectedText?.isEmpty != false
    }

    private func rebindLiveFieldTargetIfNeeded(
        _ target: inout LiveFieldTarget,
        expectedValue: String,
        expectedCaret: NSRange
    ) {
        guard captureActiveApp().bundleId == target.applicationBundleIdentifier,
              let focusedElement = getFocusedTextElement(
                messagingTimeout: Self.liveFieldMessagingTimeout
              ),
              focusedElement != target.element,
              liveFieldProcessIdentifier(for: focusedElement)
                == target.applicationProcessIdentifier,
              isEligibleLiveFieldTarget(focusedElement),
              !isSecureTextElement(focusedElement),
              let focusedState = captureFocusedTextState(
                for: focusedElement,
                messagingTimeout: Self.liveFieldMessagingTimeout
              ),
              focusedState.value == expectedValue,
              focusedState.selectedRange == expectedCaret,
              focusedState.selectedText?.isEmpty != false else {
            return
        }
        target.element = focusedElement
    }

    func liveFieldTargetIsFocused(_ target: LiveFieldTarget) -> Bool {
        liveFieldTargetIsFocused(
            target,
            knownActiveBundleIdentifier: captureActiveApp().bundleId
        )
    }

    func liveFieldTargetIsFocused(
        _ target: LiveFieldTarget,
        knownActiveBundleIdentifier: String?
    ) -> Bool {
        guard liveFieldApplicationIsValid(for: target),
              knownActiveBundleIdentifier == target.applicationBundleIdentifier,
              let focusedElement = getFocusedTextElement(
                messagingTimeout: Self.liveFieldMessagingTimeout
              ),
              focusedElement == target.element else {
            return false
        }
        return true
    }

    func pinnedInsertionTargetIsFocused(_ target: PinnedInsertionTarget) -> Bool {
        pinnedInsertionTargetIsFocused(
            target,
            knownActiveBundleIdentifier: captureActiveApp().bundleId
        )
    }

    func pinnedInsertionTargetIsFocused(
        _ target: PinnedInsertionTarget,
        knownActiveBundleIdentifier: String?
    ) -> Bool {
        guard liveFieldApplicationIsValid(
            processIdentifier: target.applicationProcessIdentifier,
            bundleIdentifier: target.applicationBundleIdentifier
        ),
        knownActiveBundleIdentifier == target.applicationBundleIdentifier,
        let focusedElement = getFocusedTextElement(
            messagingTimeout: Self.liveFieldMessagingTimeout
        ) else {
            return false
        }
        return focusedElement == target.element
    }

    func focusPinnedInsertionTarget(_ target: PinnedInsertionTarget) async -> Bool {
        if pinnedInsertionTargetIsFocused(target) {
            return true
        }
        guard liveFieldApplicationIsValid(
            processIdentifier: target.applicationProcessIdentifier,
            bundleIdentifier: target.applicationBundleIdentifier
        ),
        activatePinnedTargetApplication(target.applicationProcessIdentifier) else {
            logger.info("Pinned insertion target activation failed")
            return false
        }

        for attempt in 0..<5 {
            if let window = target.window {
                _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                _ = AXUIElementSetAttributeValue(
                    window,
                    kAXMainAttribute as CFString,
                    kCFBooleanTrue
                )
            }
            _ = focusPinnedTargetElement(target.element)

            if pinnedInsertionTargetIsFocused(target) {
                logger.info("Pinned insertion target restored on attempt \(attempt + 1, privacy: .public)")
                return true
            }
            try? await Task.sleep(for: .milliseconds(40))
        }

        logger.info("Pinned insertion target could not be restored safely")
        return false
    }

    private func activatePinnedTargetApplication(_ processIdentifier: pid_t) -> Bool {
        if let activatePinnedTargetApplicationOverride {
            return activatePinnedTargetApplicationOverride(processIdentifier)
        }
        guard let application = NSRunningApplication(processIdentifier: processIdentifier),
              !application.isTerminated else {
            return false
        }
        if let sourceApplication = NSWorkspace.shared.frontmostApplication,
           sourceApplication.processIdentifier != processIdentifier,
           application.activate(from: sourceApplication) {
            return true
        }
        return application.activate()
    }

    private func focusPinnedTargetElement(_ element: AXUIElement) -> Bool {
        if let focusPinnedTargetElementOverride {
            return focusPinnedTargetElementOverride(element)
        }
        return AXUIElementSetAttributeValue(
            element,
            kAXFocusedAttribute as CFString,
            kCFBooleanTrue
        ) == .success
    }

    private func liveFieldProcessIdentifier(for element: AXUIElement) -> pid_t? {
        if let liveFieldElementProcessIdentifierOverride {
            return liveFieldElementProcessIdentifierOverride(element)
        }

        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(element, &processIdentifier) == .success,
              processIdentifier > 0 else {
            return nil
        }
        return processIdentifier
    }

    private func liveFieldApplicationMetadata(
        for processIdentifier: pid_t
    ) -> (name: String?, bundleId: String?, url: String?)? {
        if let liveFieldApplicationMetadataOverride {
            return liveFieldApplicationMetadataOverride(processIdentifier)
        }

        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == processIdentifier,
              let application = NSRunningApplication(processIdentifier: processIdentifier),
              !application.isTerminated else {
            return nil
        }
        return (
            name: application.localizedName,
            bundleId: application.bundleIdentifier,
            url: nil
        )
    }

    private func liveFieldApplicationIsValid(for target: LiveFieldTarget) -> Bool {
        liveFieldApplicationIsValid(
            processIdentifier: target.applicationProcessIdentifier,
            bundleIdentifier: target.applicationBundleIdentifier
        )
    }

    private func liveFieldApplicationIsValid(
        processIdentifier: pid_t,
        bundleIdentifier: String
    ) -> Bool {
        if let liveFieldApplicationValidationOverride {
            return liveFieldApplicationValidationOverride(
                processIdentifier,
                bundleIdentifier
            )
        }

        guard let application = NSRunningApplication(
            processIdentifier: processIdentifier
        ),
        !application.isTerminated else {
            return false
        }
        return application.bundleIdentifier == bundleIdentifier
    }

    private func applyMessagingTimeout(_ timeout: Float?, to element: AXUIElement) {
        guard let timeout, timeout > 0 else { return }
        if let setMessagingTimeoutOverride {
            setMessagingTimeoutOverride(element, timeout)
        } else {
            _ = AXUIElementSetMessagingTimeout(element, timeout)
        }
    }

    /// Whether the live field may write partial text into this app.
    ///
    /// Chromium browsers stay eligible, but Chrome's web text fields never show live text.
    /// Chrome 156 exposes them about two seconds after the observation lease starts, later
    /// than the target is pinned. Even with the field exposed, Chrome accepts `AXSelectedText`
    /// writes and ignores them; only `AXValue` writes land, and they replace the whole field.
    /// A dictation there ends with the normal paste. Measured for #1856 and #1858 and decided
    /// against: a live field built on `AXValue` would rewrite the whole field for every partial
    /// and lose undo and the caret.
    ///
    /// Measured again on macOS 27: Chrome 158 (textarea and contenteditable) and Safari
    /// (textarea) report success for `AXSelectedText` writes and leave the field unchanged.
    /// Chrome also lists `AXReplaceRangeWithText`, which answers `kAXErrorNoValue` and
    /// changes nothing. Microsoft Word is reported to behave the same.
    /// The first partial then finds the field provably unchanged, the live field stops, and
    /// the dictation ends with the normal insertion. The setting's help text names these apps.
    private func applicationSupportsVerifiedLiveFieldUpdates(
        _ bundleIdentifier: String
    ) -> Bool {
        if let liveFieldApplicationEligibilityOverride {
            return liveFieldApplicationEligibilityOverride(bundleIdentifier)
        }

        // A terminal can send a partial write to the shell while its field stays unchanged, and
        // the final paste would then add the text again (#1974).
        return !accessibilityInsertionExcludedBundleIdentifiers.contains(bundleIdentifier)
            && !isTerminalBundleIdentifier(bundleIdentifier)
            && !isElectronApplication(bundleIdentifier)
    }

    private func isElectronApplication(_ bundleIdentifier: String) -> Bool {
        if let liveFieldElectronApplicationOverride {
            return liveFieldElectronApplicationOverride(bundleIdentifier)
        }

        return chromiumAccessibilityObservationController.isElectronApplication(
            bundleIdentifier: bundleIdentifier
        )
    }

    private func observation(from state: FocusedTextState) -> FocusedTextObservation {
        FocusedTextObservation(
            element: state.element,
            value: state.value ?? "",
            selectedText: state.selectedText,
            selectedRange: state.selectedRange
        )
    }

    private func isEligibleLiveFieldTarget(_ element: AXUIElement) -> Bool {
        if let liveFieldTargetEligibilityOverride {
            return liveFieldTargetEligibilityOverride(element)
        }

        guard isLiveFieldTextRole(element), !isHiddenTextInputProxy(element) else { return false }

        var selectedTextSettable = DarwinBoolean(false)
        var selectedRangeSettable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(
            element,
            kAXSelectedTextAttribute as CFString,
            &selectedTextSettable
        ) == .success,
        AXUIElementIsAttributeSettable(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &selectedRangeSettable
        ) == .success else {
            return false
        }
        return selectedTextSettable.boolValue && selectedRangeSettable.boolValue
    }

    private func isLiveFieldTextRole(_ element: AXUIElement) -> Bool {
        var roleValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXRoleAttribute as CFString,
            &roleValue
        ) == .success,
        let role = roleValue as? String else {
            return false
        }
        return Self.liveFieldTextRoles.contains(role)
    }

    private static let liveFieldTextRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea"
    ]

    private enum TextFieldAncestry {
        case web
        case native
        case unknown
    }

    /// The Accessibility answers that `textFieldAncestry` and `isTextInputProxy` read. Test
    /// overrides replace single answers, see `fieldReadsWithOverrides`.
    private struct FieldReads {
        let role: (AXUIElement) -> String?
        let parent: (AXUIElement) -> AXUIElement?
        let valueSettable: (AXUIElement) -> Bool?
        let selectedTextSettable: (AXUIElement) -> Bool?
        let limitMessagingTimeout: (AXUIElement) -> Void
    }

    private nonisolated var fieldReadsFromAccessibility: FieldReads {
        FieldReads(
            role: { self.stringAttribute(kAXRoleAttribute as CFString, from: $0) },
            parent: { self.axElementAttribute(kAXParentAttribute as CFString, from: $0) },
            valueSettable: { self.isAttributeSettable(kAXValueAttribute as CFString, on: $0) },
            selectedTextSettable: { self.isAttributeSettable(kAXSelectedTextAttribute as CFString, on: $0) },
            limitMessagingTimeout: { _ = AXUIElementSetMessagingTimeout($0, Self.liveFieldMessagingTimeout) }
        )
    }

    /// Each override replaces its answer only, the others still come from Accessibility.
    private var fieldReadsWithOverrides: FieldReads {
        let accessibility = fieldReadsFromAccessibility
        return FieldReads(
            role: { [self] element in
                accessibilityRoleOverride.map { $0(element) } ?? accessibility.role(element)
            },
            parent: { [self] element in
                accessibilityParentOverride.map { $0(element) } ?? accessibility.parent(element)
            },
            valueSettable: { [self] element in
                accessibilityValueSettableOverride.map { $0(element) } ?? accessibility.valueSettable(element)
            },
            selectedTextSettable: { [self] element in
                selectedTextSettableOverride.map { $0(element) } ?? accessibility.selectedTextSettable(element)
            },
            limitMessagingTimeout: { [self] element in
                applyMessagingTimeout(Self.liveFieldMessagingTimeout, to: element)
            }
        )
    }

    private var hasFieldReadOverrides: Bool {
        accessibilityRoleOverride != nil || accessibilityParentOverride != nil
            || accessibilityValueSettableOverride != nil || selectedTextSettableOverride != nil
            || setMessagingTimeoutOverride != nil
    }

    /// The ancestry of a field the paste left unchanged, and for a native field whether it
    /// forwards input. Reads it off the main actor (#2181), see `pasteVerificationReadQueue`.
    private func pastedFieldKind(of element: AXUIElement) async -> (ancestry: TextFieldAncestry, isInputProxy: Bool) {
        if hasFieldReadOverrides {
            return Self.pastedFieldKind(of: element, using: fieldReadsWithOverrides)
        }
        return await readOffMainActor(element) { service, element in
            Self.pastedFieldKind(of: element, using: service.fieldReadsFromAccessibility)
        }
    }

    private nonisolated static func pastedFieldKind(
        of element: AXUIElement,
        using reads: FieldReads
    ) -> (ancestry: TextFieldAncestry, isInputProxy: Bool) {
        let ancestry = textFieldAncestry(of: element, using: reads)
        return (ancestry, ancestry == .native && isTextInputProxy(element, using: reads))
    }

    /// Web terminals can consume a paste without exposing a text change. A failed or incomplete
    /// walk cannot rule out such an input. A focused web area alone does not establish one,
    /// unless the web area is an editable document itself.
    private nonisolated static func textFieldAncestry(
        of element: AXUIElement,
        using reads: FieldReads
    ) -> TextFieldAncestry {
        if isEditableWebDocument(element, using: reads) { return .web }
        var ancestor = reads.parent(element)
        var visited: Set<AXUIElement> = [element]
        for _ in 0..<16 {
            guard let current = ancestor else { return .unknown }
            guard visited.insert(current).inserted else { return .unknown }
            // These are separate parent references; do not shorten the captured field's timeout.
            reads.limitMessagingTimeout(current)
            guard let role = reads.role(current) else { return .unknown }
            if role == "AXWebArea" { return .web }
            if role == "AXWindow" || role == "AXApplication" { return .native }
            ancestor = reads.parent(current)
        }
        return .unknown
    }

    /// A focused web area whose whole document is editable, such as the message body in Mail.
    /// Its value stays empty while pasted text lands in its children. A web page without a
    /// focused field exposes the same empty value, but WebKit only makes it settable for an
    /// editable document.
    private nonisolated static func isEditableWebDocument(_ element: AXUIElement, using reads: FieldReads) -> Bool {
        guard reads.role(element) == "AXWebArea" else { return false }
        return reads.valueSettable(element) == true
    }

    /// Whether a native field forwards input instead of editing its own text. kitty exposes its
    /// terminal as a text area whose value can be set but that accepts no text at the caret; the
    /// text appears there only after the shell echoes it, which can take longer than the paste
    /// verification waits (#1793). Editable fields accept text at the caret, and read-only
    /// fields accept neither, so they still report a missed paste.
    private nonisolated static func isTextInputProxy(_ element: AXUIElement, using reads: FieldReads) -> Bool {
        reads.valueSettable(element) == true && reads.selectedTextSettable(element) == false
    }

    /// Nil when accessibility cannot tell, so an unknown answer never counts as either.
    private nonisolated func isAttributeSettable(_ attribute: CFString, on element: AXUIElement) -> Bool? {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute, &settable) == .success else {
            return nil
        }
        return settable.boolValue
    }

    private func hasAttributeValue(_ attribute: CFString, on element: AXUIElement) -> Bool {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, attribute, &value) == .success && value != nil
    }

    /// A focused text element without any area is an input proxy, not the field the user sees.
    /// Flutter routes typing through a zero-width `NSTextView` that mirrors its text model.
    /// Accessibility writes change only that view, yet its `AXValue` then reads the new text, so
    /// the insertion looks verified while the visible field stays empty (#1809). Only typed keys,
    /// and so a paste, reach the app's own text model.
    func isHiddenTextInputProxy(_ element: AXUIElement) -> Bool {
        if let hiddenTextInputProxyOverride {
            return hiddenTextInputProxyOverride(element)
        }

        var sizeValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSizeAttribute as CFString,
            &sizeValue
        ) == .success,
        let sizeValue,
        CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return false
        }
        var size = CGSize.zero
        guard AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return false }
        let isProxy = size.width <= 0 || size.height <= 0
        if isProxy {
            logger.info("Focused text element has no area; skipping AX insertion for a paste")
        }
        return isProxy
    }

    private func isSecureTextElement(_ element: AXUIElement) -> Bool {
        if let secureTextElementOverride {
            return secureTextElementOverride(element)
        }

        var subroleValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSubroleAttribute as CFString,
            &subroleValue
        ) == .success else {
            return false
        }
        return (subroleValue as? String) == "AXSecureTextField"
    }

    enum RangeReplacementResult: Equatable {
        /// No text write was attempted, or read-back confirmed the original value.
        case notApplied
        /// A write was attempted, but its resulting value could not be verified.
        case unverified
        /// Read-back matches the complete expected value.
        case verified
    }

    /// Selects and replaces one exact range. AX setters can succeed without changing
    /// text, and a successful write can be followed by a failed read. Keep those
    /// outcomes separate so undo/restore cannot retry an uncertain mutation.
    /// Revalidate the caller's value and caret instead of adopting a newer baseline.
    /// Separate Accessibility calls still cannot form an atomic transaction.
    func replaceRange(
        _ range: NSRange,
        with text: String,
        expectedState: FocusedTextObservation
    ) -> RangeReplacementResult {
        let element = expectedState.element
        // Reject before moving the selection: the write below would be refused anyway.
        guard !isHiddenTextInputProxy(element) else { return .notApplied }
        let beforeNSString = expectedState.value as NSString
        guard let expectedSelection = expectedState.selectedRange,
              let current = captureFocusedTextState(for: element),
              current.selectedRange == expectedSelection,
              beforeNSString.isEqual(to: current.value) else { return .notApplied }
        guard range.location >= 0, range.length >= 0,
              range.location <= beforeNSString.length,
              range.length <= beforeNSString.length - range.location else { return .notApplied }
        guard setSelectedRange(range, on: element),
              let selected = captureFocusedTextState(for: element),
              selected.selectedRange == range,
              beforeNSString.isEqual(to: selected.value) else {
            restoreSelection(of: expectedState, ifStillSelected: range)
            return .notApplied
        }

        // Inspect the result even if AX reports failure: the setter result alone
        // cannot establish whether the target application changed its document.
        _ = insertTextAt(element: element, text: text)
        guard let after = captureFocusedTextState(for: element)?.value else { return .unverified }
        let expectedAfter = beforeNSString.replacingCharacters(in: range, with: text) as NSString
        if expectedAfter.isEqual(to: after) { return .verified }
        guard beforeNSString.isEqual(to: after) else { return .unverified }
        restoreSelection(of: expectedState, ifStillSelected: range)
        return .notApplied
    }

    /// Puts the caret back after a write the app ignored. With the text still selected, the next
    /// key press would replace it. A selection the user made meanwhile stays.
    private func restoreSelection(of state: FocusedTextObservation, ifStillSelected range: NSRange) {
        guard let caret = state.selectedRange, caret != range,
              let current = captureFocusedTextState(for: state.element),
              current.selectedRange == range,
              (state.value as NSString).isEqual(to: current.value) else { return }
        _ = setSelectedRange(caret, on: state.element)
    }

    private func setSelectedRange(_ range: NSRange, on element: AXUIElement) -> Bool {
        if let setSelectedRangeOverride {
            return setSelectedRangeOverride(element, range)
        }

        var cfRange = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &cfRange) else { return false }
        return AXUIElementSetAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            rangeValue
        ) == .success
    }

    private nonisolated func stringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        if let string = value as? String {
            return string
        }
        return (value as? NSAttributedString)?.string
    }

    private nonisolated func selectedRangeAttribute(from element: AXUIElement) -> NSRange? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let rangeValue = value else {
            return nil
        }

        return nsRange(from: rangeValue)
    }

    private nonisolated func nsRange(from rangeValue: AnyObject) -> NSRange? {
        var range = CFRange()
        guard CFGetTypeID(rangeValue) == AXValueGetTypeID(),
              AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

}

@MainActor
final class LiveFieldTranscriptSession {
    enum State: Equatable {
        case active
        case detached
        case finalized
        case cancelled
    }

    enum CompletionResult {
        case applied(TextInsertionService.FocusedTextObservation)
        case detached(hadAttemptedMutation: Bool, allowsFocusedFallback: Bool)
    }

    let sessionID: UUID
    private(set) var state: State = .active
    private(set) var target: TextInsertionService.LiveFieldTarget

    private let textInsertionService: TextInsertionService
    private let updateInterval: Duration
    private var pendingText: String?
    private var updateTask: Task<Void, Never>?

    init(
        sessionID: UUID,
        target: TextInsertionService.LiveFieldTarget,
        textInsertionService: TextInsertionService,
        updateInterval: Duration = .milliseconds(120)
    ) {
        self.sessionID = sessionID
        self.target = target
        self.textInsertionService = textInsertionService
        self.updateInterval = updateInterval
    }

    deinit {
        updateTask?.cancel()
    }

    var originalInsertionContext: TextInsertionService.InsertionContext {
        target.originalInsertionContext
    }

    var hasAttemptedMutation: Bool {
        target.hasAttemptedMutation
    }

    var hasProvisionalText: Bool {
        target.hasProvisionalText
    }

    var targetIsCurrentlyFocused: Bool {
        textInsertionService.liveFieldTargetIsFocused(target)
    }

    func receivePartial(_ text: String) {
        guard state == .active,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        pendingText = text
        schedulePendingUpdateIfNeeded()
    }

    func finalize(with text: String) -> CompletionResult {
        cancelPendingUpdate()
        guard state == .active else {
            return detachedCompletionResult()
        }

        switch textInsertionService.replaceLiveFieldText(text, in: &target) {
        case .applied(let observation):
            state = .finalized
            return .applied(observation)
        case .detached:
            state = .detached
            return detachedCompletionResult()
        }
    }

    func cancel() -> CompletionResult {
        cancelPendingUpdate()
        guard state == .active else {
            return detachedCompletionResult()
        }

        switch textInsertionService.replaceLiveFieldText("", in: &target) {
        case .applied(let observation):
            state = .cancelled
            return .applied(observation)
        case .detached:
            state = .detached
            return detachedCompletionResult()
        }
    }

    func keepProvisionalText() {
        cancelPendingUpdate()
        guard state == .active else { return }
        state = .finalized
    }

    private func schedulePendingUpdateIfNeeded() {
        guard updateTask == nil else { return }
        updateTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: updateInterval)
            guard !Task.isCancelled else { return }
            applyPendingUpdate()
        }
    }

    private func applyPendingUpdate() {
        updateTask = nil
        guard state == .active, let pendingText else { return }
        self.pendingText = nil
        let targetIsFocused = targetIsCurrentlyFocused
        guard targetIsFocused else {
            logger.debug("Pausing live-field partial updates while the pinned target is not focused")
            return
        }

        switch textInsertionService.replaceLiveFieldText(
            pendingText,
            in: &target,
            knownTargetIsFocused: targetIsFocused
        ) {
        case .applied:
            if self.pendingText != nil {
                schedulePendingUpdateIfNeeded()
            }
        case .detached:
            state = .detached
            self.pendingText = nil
        }
    }

    private func cancelPendingUpdate() {
        updateTask?.cancel()
        updateTask = nil
        pendingText = nil
    }

    private func detachedCompletionResult() -> CompletionResult {
        .detached(
            hadAttemptedMutation: target.hasAttemptedMutation,
            allowsFocusedFallback: textInsertionService.liveFieldTargetIsFocused(target)
        )
    }
}
