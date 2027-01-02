import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import os

struct UnifiedHotkey: Equatable, Hashable, Sendable, Codable {
    let keyCode: UInt16
    let modifierFlags: UInt
    let isFn: Bool
    let isDoubleTap: Bool
    /// Physical modifier key codes for side-specific modifier combos.
    /// Empty means legacy/generic matching by modifier flags only.
    let modifierKeyCodes: Set<UInt16>
    /// nil = keyboard hotkey; 0..N = mouse button number (macOS convention: 2=middle, 3=back, 4=forward)
    let mouseButton: UInt16?

    /// Sentinel keyCode for modifier-only combos (e.g. CMD+OPT).
    /// 0x00 is the "A" key, so we use 0xFFFF which is not a real keyCode.
    static let modifierComboKeyCode: UInt16 = 0xFFFF

    /// macOS sends the dictation action as a virtual key, not F5 (0x60).
    /// The Globe key can send this same action when set to start Dictation.
    static let microphoneKeyCode: UInt16 = 0xB0
    static let microphoneKey = UnifiedHotkey(keyCode: microphoneKeyCode, modifierFlags: 0, isFn: false)

#if !APPSTORE
    /// Single and double taps without modifiers own the same physical press.
    var isBareMicrophoneBinding: Bool {
        keyCode == Self.microphoneKeyCode && modifierFlags == 0 && !isFn && mouseButton == nil
    }
#endif

    /// A media-row press can carry a synthetic Fn flag. Normalize it for both
    /// the shortcut recorder and shortcuts saved before the preset existed.
    private static func normalizedFlags(_ flags: UInt, for keyCode: UInt16) -> UInt {
#if APPSTORE
        flags
#else
        keyCode == microphoneKeyCode ? flags & ~NSEvent.ModifierFlags.function.rawValue : flags
#endif
    }

    enum Kind {
        case fn
        case modifierOnly
        case modifierCombo
        case keyWithModifiers
        case bareKey
        case mouseButton
    }

    var kind: Kind {
        if mouseButton != nil { return .mouseButton }
        if isFn { return .fn }
        if modifierFlags == 0 && HotkeyService.modifierKeyCodes.contains(keyCode) { return .modifierOnly }
        if keyCode == Self.modifierComboKeyCode && modifierFlags != 0 { return .modifierCombo }
        if modifierFlags != 0 { return .keyWithModifiers }
        return .bareKey
    }

    init(
        keyCode: UInt16,
        modifierFlags: UInt,
        isFn: Bool,
        isDoubleTap: Bool = false,
        modifierKeyCodes: Set<UInt16> = []
    ) {
        self.keyCode = keyCode
        self.modifierFlags = Self.normalizedFlags(modifierFlags, for: keyCode)
        self.isFn = isFn
        self.isDoubleTap = isDoubleTap
        self.modifierKeyCodes = modifierKeyCodes
        self.mouseButton = nil
    }

    init(mouseButton: UInt16, isDoubleTap: Bool = false) {
        self.keyCode = 0
        self.modifierFlags = 0
        self.isFn = false
        self.isDoubleTap = isDoubleTap
        self.modifierKeyCodes = []
        self.mouseButton = mouseButton
    }

    // Backward-compatible decoding: old hotkeys without isDoubleTap/modifierKeyCodes/mouseButton decode correctly
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try container.decode(UInt16.self, forKey: .keyCode)
        modifierFlags = Self.normalizedFlags(try container.decode(UInt.self, forKey: .modifierFlags), for: keyCode)
        isFn = try container.decode(Bool.self, forKey: .isFn)
        isDoubleTap = try container.decodeIfPresent(Bool.self, forKey: .isDoubleTap) ?? false
        modifierKeyCodes = try container.decodeIfPresent(Set<UInt16>.self, forKey: .modifierKeyCodes) ?? []
        mouseButton = try container.decodeIfPresent(UInt16.self, forKey: .mouseButton)
    }

    // Distinct key codes, but Apple sends Fn flagsChanged *before* Fn+F5.
    // This is not a duplicate assignment: never steal the other shortcut.
    func interferesWithFnF5(_ other: UnifiedHotkey) -> Bool {
#if APPSTORE
        false
#else
        (isFn && other.keyCode == Self.microphoneKeyCode)
            || (keyCode == Self.microphoneKeyCode && other.isFn)
#endif
    }

    func conflicts(with other: UnifiedHotkey) -> Bool {
        if self == other { return true }
        guard keyCode == other.keyCode,
              modifierFlags == other.modifierFlags,
              isFn == other.isFn,
              mouseButton == other.mouseButton else {
            return false
        }

        if kind == .modifierCombo, other.kind == .modifierCombo {
            return modifierKeyCodes.isEmpty
                || other.modifierKeyCodes.isEmpty
                || modifierKeyCodes == other.modifierKeyCodes
        }

        return isDoubleTap != other.isDoubleTap
    }
}

enum HotkeySlotType: String, CaseIterable, Sendable {
    case hybrid
    case pushToTalk
    case toggle
    case promptPalette
    case recentTranscriptions
    case copyLastTranscription
    case pasteLastTranscription
    case recorderToggle
    case undoLastDictation
    case restoreRawTranscript
    case correctLastDictation
    case askHistory
    /// The shortcuts of the modules' hotkey actions. Each action keeps its own
    /// shortcuts under `HotkeyService.moduleActionDefaultsKey(for:)`; this slot
    /// arms them together.
    case moduleAction

    var defaultsKey: String {
        switch self {
        case .hybrid: return UserDefaultsKeys.hybridHotkey
        case .pushToTalk: return UserDefaultsKeys.pttHotkey
        case .toggle: return UserDefaultsKeys.toggleHotkey
        case .promptPalette: return UserDefaultsKeys.promptPaletteHotkey
        case .recentTranscriptions: return UserDefaultsKeys.recentTranscriptionsHotkey
        case .copyLastTranscription: return UserDefaultsKeys.copyLastTranscriptionHotkey
        case .pasteLastTranscription: return UserDefaultsKeys.pasteLastTranscriptionHotkey
        case .recorderToggle: return UserDefaultsKeys.recorderToggleHotkey
        case .undoLastDictation: return UserDefaultsKeys.undoLastDictationHotkey
        case .restoreRawTranscript: return UserDefaultsKeys.restoreRawTranscriptHotkey
        case .correctLastDictation: return UserDefaultsKeys.correctLastDictationHotkey
        case .askHistory: return UserDefaultsKeys.askHistoryHotkey
        case .moduleAction: return UserDefaultsKeys.moduleActionHotkey
        }
    }

    var hotkeysDefaultsKey: String {
        switch self {
        case .hybrid: return UserDefaultsKeys.hybridHotkeys
        case .pushToTalk: return UserDefaultsKeys.pttHotkeys
        case .toggle: return UserDefaultsKeys.toggleHotkeys
        case .promptPalette: return UserDefaultsKeys.promptPaletteHotkeys
        case .recentTranscriptions: return UserDefaultsKeys.recentTranscriptionsHotkeys
        case .copyLastTranscription: return UserDefaultsKeys.copyLastTranscriptionHotkeys
        case .pasteLastTranscription: return UserDefaultsKeys.pasteLastTranscriptionHotkeys
        case .recorderToggle: return UserDefaultsKeys.recorderToggleHotkeys
        case .undoLastDictation: return UserDefaultsKeys.undoLastDictationHotkeys
        case .restoreRawTranscript: return UserDefaultsKeys.restoreRawTranscriptHotkeys
        case .correctLastDictation: return UserDefaultsKeys.correctLastDictationHotkeys
        case .askHistory: return UserDefaultsKeys.askHistoryHotkeys
        case .moduleAction: return UserDefaultsKeys.moduleActionHotkeys
        }
    }
}

extension HotkeySlotType {
    /// Whether pressing this slot's hotkey starts (or stops) dictation.
    /// Undo/restore must stay false: those hotkeys are keyDown-only actions.
    var startsDictation: Bool {
        switch self {
        case .hybrid, .pushToTalk, .toggle:
            true
        case .promptPalette, .recentTranscriptions, .copyLastTranscription, .pasteLastTranscription, .recorderToggle,
             .undoLastDictation, .restoreRawTranscript, .correctLastDictation, .askHistory, .moduleAction:
            false
        }
    }
}

/// Manages global hotkeys for dictation and standalone app actions.
final class HotkeyService: ObservableObject, @unchecked Sendable {
    struct MenuShortcutDescriptor: Equatable, Sendable {
        let keyEquivalent: Character
        let modifiers: NSEvent.ModifierFlags
    }

    enum HotkeyEventSource: Sendable {
        case eventTap
        /// Already on the main queue after the filter returned. Preserve input order
        /// even if a press and its release arrived during the same main-thread stall.
        case queuedTap
        case monitor
        case carbon
    }

    private enum HotkeyDispatchPhase: Hashable {
        case down
        case up
    }

    private struct HotkeyDispatchKey: Hashable {
        enum Target: Hashable {
            case meetingCountdown(UUID)
            case slot(HotkeySlotType)
            case profile(UUID)
            case workflow(UUID)
        }

        let target: Target
        let phase: HotkeyDispatchPhase
        let hotkey: UnifiedHotkey
    }

    private struct CarbonHotkeyRegistration {
        enum Target {
            case meetingCountdown(UUID)
            case slot(HotkeySlotType)
            case profile(UUID)
            case workflow(UUID, WorkflowHotkeyBehavior, WorkflowHotkeyRecordingMode)
        }

        let id: UInt32
        let target: Target
        let hotkey: UnifiedHotkey
        var ref: EventHotKeyRef?
    }

    enum HotkeyMode: String {
        case pushToTalk
        case toggle
    }

    private enum FnTriggerMode {
        case pressThenRelease
        case releaseOnly
        /// A double-tap Fn shortcut that is held: the second press starts and its release stops.
        case secondPressThenRelease
    }

    @Published private(set) var currentMode: HotkeyMode?

    /// Whether the active dictation is or can still become a toggle dictation: a toggle
    /// shortcut, or a hybrid shortcut (profile shortcuts behave like one) that a short press
    /// turns into a toggle after it started as push-to-talk. Workflow shortcuts count by
    /// their recording mode.
    var activeDictationCanBecomeToggle: Bool {
        isActive && activeSlotType != .pushToTalk
    }
    @Published var dictationHotkeysPaused: Bool = UserDefaults.standard.bool(forKey: UserDefaultsKeys.dictationHotkeysPaused) {
        didSet {
            UserDefaults.standard.set(dictationHotkeysPaused, forKey: UserDefaultsKeys.dictationHotkeysPaused)
            refreshTapBindings()
            if dictationHotkeysPaused {
                resetPausedDictationHotkeyState()
            }
        }
    }

#if !APPSTORE
    /// Opt-in: until enabled, Toggle keeps firing immediately on key-down.
    @Published var microphoneKeyHoldForSiri = UserDefaults.standard.bool(forKey: UserDefaultsKeys.microphoneKeyHoldForSiri) {
        didSet {
            UserDefaults.standard.set(microphoneKeyHoldForSiri, forKey: UserDefaultsKeys.microphoneKeyHoldForSiri)
            if !microphoneKeyHoldForSiri { cancelMicrophoneSiriGesture() }
            let enabled = microphoneKeyHoldForSiri
            rawMicrophone.withLock { $0.enabled = enabled }
            refreshTapBindings()
            updateSiriKeyboardAccessHint()
        }
    }

    /// The event-tap creation API can succeed with disallowed event bits cleared.
    /// A valid Accessibility-authorized tap may already have the required bits,
    /// even if Input Monitoring preflight returns false.
    @Published private(set) var siriKeyboardInputNeedsAttention = false
    @Published private(set) var siriInputMonitoringGranted = true

    func updateSiriKeyboardAccessHint() {
        guard microphoneKeyHoldForSiri, microphoneKeySlot == .toggle else {
            siriKeyboardInputNeedsAttention = false
            return
        }
        let listenGranted = CGPreflightListenEventAccess()
        siriInputMonitoringGranted = listenGranted
        let actualMask = eventTapSuppressionState == .enabled ? Self.actualKeyboardTapMask() : nil
        siriKeyboardInputNeedsAttention = Self.needsSiriKeyboardAccessHint(
            actualMask: actualMask, hasTap: eventTapSuppressionState == .enabled, listenGranted: listenGranted
        )
    }

    nonisolated static func needsSiriKeyboardAccessHint(actualMask: CGEventMask?, hasTap: Bool, listenGranted: Bool) -> Bool {
        if let actualMask {
            let keyboard = (CGEventMask(1) << CGEventType.keyDown.rawValue)
                | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            return actualMask & keyboard != keyboard
        }
        return !hasTap && !listenGranted
    }

    /// Check once at event-tap setup/experiment activation, never in the hotkey
    /// callback or in a polling loop. If multiple taps match, do not claim we
    /// know our actual mask. CGGetEventTapList resets latency samples globally.
    private nonisolated static func actualKeyboardTapMask() -> CGEventMask? {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return nil }
        var items = Array(repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &items, &count) == .success else { return nil }
        let own = items.prefix(Int(count)).filter {
            $0.tappingProcess == getpid() && $0.processBeingTapped == 0
                && $0.tapPoint == .cgSessionEventTap && $0.options == .defaultTap && $0.enabled
        }
        guard own.count == 1 else { return nil }
        return own.first?.eventsOfInterest
    }

    /// The app's gesture threshold, not a published macOS Siri timing.
    static let microphoneSiriHoldNanoseconds: UInt64 = 500_000_000
    private struct MicrophoneSiriPress {
        let began: UInt64
        let allowSiri: Bool
        let beganDuringOutput: Bool
        var holdHandled = false
    }
    // Captured at the tap, before any main-queue delay. A consumed virtual microphone
    // key may not appear in CGEventSource.keyState, even while the user is holding it.
    // No character, other key or event object is retained.
    private struct RawMicrophoneEdge: Sendable {
        var enabled: Bool
        var down: UInt64?
        var lastDown: UInt64 = 0
        // No key identity or text is retained. Ordinary input can invalidate
        // an idle Siri request even after the microphone key was released.
        var lastInterruption: UInt64 = 0
        // Unlike the gesture epoch, this changes only when the login session
        // is interrupted. Already queued edges must not run in the next session.
        var sessionGeneration: UInt64 = 0
        // A separate, tiny latch survives contention on the general shortcut
        // filter. Do not pass an edge of an already intercepted gesture to macOS.
        var filterEnabled = false
        var owned = false
        var dropped = false
    }
    private let rawMicrophone = OSAllocatedUnfairLock(initialState: RawMicrophoneEdge(
        enabled: UserDefaults.standard.bool(forKey: UserDefaultsKeys.microphoneKeyHoldForSiri), down: nil))
    private var microphoneSiriPress: MicrophoneSiriPress?
    private var microphoneSiriTimer: DispatchWorkItem?
    private var microphoneSiriEpoch: UInt64 = 0
    private(set) var microphoneSiriGeneration: UInt64 = 0
    enum MicrophoneSiriReadiness { case blocked, waitingForOutput, ready }
    var microphoneSiriReadiness: () -> MicrophoneSiriReadiness = { .ready }
    private var microphoneSiriWaitingForOutput = false
    /// Decides ownership without doing Accessibility IPC on the event-tap path.
    var microphoneSiriPanelRoute: () -> SiriPanelMonitor.Route = { .typeWhisper }
    /// A snapshot-only route provider for the synchronous tap filter. No AX IPC or main hop.
    func setMicrophoneSiriTapRoute(_ provider: @escaping @Sendable () -> SiriPanelMonitor.Route) {
        tapFilter.withLock { $0.siriRouteProvider = provider }
    }
    var onBlockedMicrophoneSiriPress: (() -> Void)?
    var confirmMicrophoneSiriStart: (@escaping @Sendable (Bool) -> Void) -> Void = { $0(true) }
    private var pendingMicrophoneSiriStart: UInt64?
    private var otherMicrophonePress: SiriPanelMonitor.Route?

    private(set) var currentSiriRequestRequiresHold = false
    private(set) var currentSiriRequestStartedAt: UInt64 = 0
    var onMicrophoneKeySiriHold: (() -> Void)?
#endif

    var onDictationStart: ((UInt64) -> Void)?
    /// Delivered on the main thread for a confirmed shortcut, before its action.
    var onHotkeyAction: (() -> Void)?

    /// A Control-only hold is still ambiguous with ordinary keyboard shortcuts.
    /// Startup UI must not appear during this interval, but existing UI stays open.
    var isDictationStartPending: Bool { pendingHybridModifierHoldHotkey != nil }
    var onDictationStop: (() -> Void)?
    /// Drops the active dictation without transcribing it, right before a workflow shortcut
    /// that completes the held global shortcut's chord starts its own dictation.
    var onDictationHandOver: (() -> Void)?
    var onPromptPaletteToggle: (() -> Void)?
    var onRecentTranscriptionsToggle: (() -> Void)?
    var onCopyLastTranscription: (() -> Void)?
    var onPasteLastTranscription: (() -> Void)?
    var onRecorderToggle: (() -> Void)?
    var onUndoLastDictation: (() -> Void)?
    var onRestoreRawTranscript: (() -> Void)?
    var onCorrectLastDictation: (() -> Void)?
    var onAskHistoryToggle: (() -> Void)?
    /// Called with the identifier of a module's hotkey action.
    var onModuleHotkeyAction: ((String) -> Void)?
    var onProfileDictationStart: ((UUID, UInt64) -> Void)?
    var onWorkflowDictationStart: ((UUID, UInt64) -> Void)?
    var onWorkflowTextProcessing: ((UUID) -> Void)?
    var onCancelPressed: (() -> Void)?
    var onSubmitDictationPressed: ((UUID) -> Void)?
    // Capture the recording identity before dispatching from the event tap.
    var submitOnEnterSessionID: UUID? {
        get { tapFilter.withLock { $0.submitSession } }
        set { tapFilter.withLock { $0.submitSession = newValue } }
    }
    // Accessed by the event tap and NSEvent monitors on the main run loop.
    private var suppressedSubmitKeyCodes: Set<UInt16> = []
    private static let returnKeyCodes: Set<UInt16> = [0x24, 0x4C]

    // Mirror the view model's cancellable state without entering MainActor from the event tap.
    var isCancellationAvailable: Bool {
        get { tapFilter.withLock { $0.cancel } }
        set { tapFilter.withLock { $0.cancel = newValue } }
    }
    /// The main thread checks the visible banner for monitors and caches the result
    /// for the filter when visibility, focus or eligibility changes (#2293).
    var closesFeedbackOnEscape: () -> Bool = { false }

    func refreshFeedbackEscape() {
#if !APPSTORE
        let closes = closesFeedbackOnEscape()
        tapFilter.withLock { $0.closeFeedback = closes }
#endif
    }

    /// Separate from `onCancelPressed`: the action runs after the press was accepted, and a
    /// dictation that started in between must not be cancelled by it.
    var onCloseFeedbackPressed: (() -> Void)?
    // Set while the dictation indicator's model menu is open (#1351).
    var isIndicatorMenuOpen: Bool {
        get { tapFilter.withLock { $0.menuOpen } }
        set { tapFilter.withLock { $0.menuOpen = newValue } }
    }
    private static let indicatorMenuKeyCodes: Set<UInt16> = [0x35, 0x24, 0x4C, 0x7B, 0x7C, 0x7D, 0x7E]
    // Accessed by the event tap and NSEvent monitors on the main run loop.
    private var isEscapeKeySuppressed = false
    var onPushToTalkInterruption: (() -> Void)?
    var discardPushToTalkRecordingOnExtraKeyPress = false
    var modifierFlagsStateProvider: () -> NSEvent.ModifierFlags = {
        NSEvent.ModifierFlags(rawValue: UInt(CGEventSource.flagsState(.combinedSessionState).rawValue))
    }
    var keyStateProvider: (UInt16) -> Bool = { keyCode in
        CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
    }
    var mouseButtonStateProvider: (UInt16) -> Bool = { button in
        guard let mouseButton = CGMouseButton(rawValue: UInt32(button)) else { return false }
        return CGEventSource.buttonState(.combinedSessionState, button: mouseButton)
    }
    var workflowTextProcessingModifierPollInterval: TimeInterval = 0.05
    var workflowTextProcessingModifierReleaseTimeout: TimeInterval = 2.0
    var workflowTextProcessingPostReleaseDelay: TimeInterval = 0.15
    var hybridModifierHoldActivationDelay: TimeInterval = 0.35

    /// The clock behind the hybrid threshold; tests replace it to control elapsed time.
    var now: () -> Date = Date.init
    private var keyDownTime: Date?
    private var isActive = false {
        didSet { tapFilter.withLock { $0.active = isActive } }
    }
    private var activeSlotType: HotkeySlotType?
    private var activeGlobalHotkey: UnifiedHotkey?
    private(set) var activeProfileId: UUID?
    private(set) var activeWorkflowId: UUID? {
        didSet {
            if activeWorkflowId == nil { activeWorkflowHotkey = nil }
        }
    }
    private var activeWorkflowHotkey: UnifiedHotkey?
    private var pushToTalkInterruptionSignaled = false
    private var pendingHybridModifierHoldWorkItem: DispatchWorkItem?
    private var pendingHybridModifierHoldHotkey: UnifiedHotkey?
    private var pendingHybridModifierHoldGeneration: UInt64 = 0
    private var activeDelayedHybridModifierHold = false {
        didSet { tapFilter.withLock { $0.delayedControl = activeDelayedHybridModifierHold ? activeGlobalHotkey : nil } }
    }

    private static let toggleThreshold: TimeInterval = 1.0
    private static let doubleTapThreshold: TimeInterval = 0.4
    private static let monitorDedupWindow: TimeInterval = 0.12
    private static let escapeKeyCode: UInt16 = 0x35
    private static let meetingCountdownHotkey = UnifiedHotkey(
        keyCode: 0x2F,
        modifierFlags: NSEvent.ModifierFlags.command.rawValue,
        isFn: false
    )
    private static let capsLockKeyCode: UInt16 = 0x39
    private static let capsLockSuppressionWindow: TimeInterval = 0.25
    private static let carbonHotkeySignature: OSType = "tywh".utf16.reduce(0) { ($0 << 8) + OSType($1) }
    private nonisolated static let hotkeyEventTapPlacement: CGEventTapPlacement = .headInsertEventTap

    nonisolated static func requestTimestamp() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    // MARK: - Per-Slot State

    private struct SlotState {
        var hotkey: UnifiedHotkey?
        var fnWasDown = false
        var fnComboKeyPressed = false
        var modifierWasDown = false
        var lastDownTimestamp: TimeInterval?
        var keyWasDown = false
        var mouseButtonWasDown = false
        // Double-tap tracking
        var lastTapUpTime: TimeInterval?
        var tapCount: Int = 0 // 0=idle, 1=first tap released, 2=second tap active

        mutating func resetTransientState() {
            fnWasDown = false
            fnComboKeyPressed = false
            modifierWasDown = false
            lastDownTimestamp = nil
            keyWasDown = false
            mouseButtonWasDown = false
            lastTapUpTime = nil
            tapCount = 0
        }
    }

    private var slots: [HotkeySlotType: [SlotState]] = HotkeySlotType.allCases.reduce(into: [:]) { result, slotType in
        result[slotType] = []
    }

    // MARK: - Per-Profile Hotkey State

    private struct ProfileHotkeyState {
        let profileId: UUID
        var hotkey: UnifiedHotkey
        var fnWasDown = false
        var fnComboKeyPressed = false
        var modifierWasDown = false
        var lastDownTimestamp: TimeInterval?
        var keyWasDown = false
        var mouseButtonWasDown = false
        // Double-tap tracking
        var lastTapUpTime: TimeInterval?
        var tapCount: Int = 0

        mutating func resetTransientState() {
            fnWasDown = false
            fnComboKeyPressed = false
            modifierWasDown = false
            lastDownTimestamp = nil
            keyWasDown = false
            mouseButtonWasDown = false
            lastTapUpTime = nil
            tapCount = 0
        }
    }

    private var profileSlots: [UUID: ProfileHotkeyState] = [:]

    private struct WorkflowHotkeyState {
        let workflowId: UUID
        var hotkey: UnifiedHotkey
        var behavior: WorkflowHotkeyBehavior
        var recordingMode: WorkflowHotkeyRecordingMode
        var fnWasDown = false
        var fnComboKeyPressed = false
        var modifierWasDown = false
        var lastDownTimestamp: TimeInterval?
        var keyWasDown = false
        var mouseButtonWasDown = false
        var lastTapUpTime: TimeInterval?
        var tapCount: Int = 0

        mutating func resetTransientState() {
            fnWasDown = false
            fnComboKeyPressed = false
            modifierWasDown = false
            lastDownTimestamp = nil
            keyWasDown = false
            mouseButtonWasDown = false
            lastTapUpTime = nil
            tapCount = 0
        }
    }

    private var workflowSlots: [UUID: [WorkflowHotkeyState]] = [:]

    /// Changes whenever a module action's shortcuts change, so every row that shows them rereads them.
    @Published private(set) var moduleActionHotkeysRevision = 0
    /// The modules' hotkey actions whose shortcuts are armed, in the modules' order.
    private(set) var moduleActionIDs: [String] = []
    /// The action each armed module shortcut belongs to.
    private var moduleActionByHotkey: [UnifiedHotkey: String] = [:]

    private struct MeetingCountdownActionRegistration: Sendable {
        let id: UUID
        let action: @MainActor @Sendable () -> Void
    }

    private let meetingCountdownAction = OSAllocatedUnfairLock<MeetingCountdownActionRegistration?>(
        initialState: nil
    )

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var hasEventMonitorFallback = false
    /// The CGEventTap is created and torn down on the main thread but revived
    /// from the watchdog's background queue, so the port reference and its
    /// enable/invalidate lifecycle are guarded by one lock rather than by
    /// `@unchecked Sendable` alone.
    private nonisolated final class EventTapHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var port: CFMachPort?
        private var watchdogGeneration: UUID?
        private var reenableBackoff = EventTapReenableBackoff()
        /// Changes whenever a tap is installed or torn down, so work queued for an earlier tap
        /// can tell it is stale.
        private var tapGeneration: UInt64 = 0

        enum WatchdogAction { case none, retrySetup, recovered }

        func beginWatchdog() -> UUID {
            lock.withLock {
                let generation = UUID()
                watchdogGeneration = generation
                return generation
            }
        }

        func cancelWatchdog() {
            lock.withLock { watchdogGeneration = nil }
        }

        func isCurrentWatchdog(_ generation: UUID) -> Bool {
            lock.withLock { watchdogGeneration == generation }
        }

        var currentWatchdogGeneration: UUID? {
            lock.withLock { watchdogGeneration }
        }

        var isEnabled: Bool {
            lock.withLock { port.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }
        }

        /// Whether the tap can hold keys back, and if not, whether it exists at all.
        var suppressionState: EventTapSuppressionState {
            lock.withLock {
                guard let tap = port, CFMachPortIsValid(tap) else { return .missing }
                return CGEvent.tapIsEnabled(tap: tap) ? .enabled : .disabled
            }
        }

        var isValid: Bool {
            lock.withLock { port.map { CFMachPortIsValid($0) } ?? false }
        }

        var current: CFMachPort? {
            lock.withLock { port }
        }

        func store(_ tap: CFMachPort) {
            lock.withLock {
                port = tap
                reenableBackoff = EventTapReenableBackoff()
                tapGeneration &+= 1
            }
        }

        var generation: UInt64 {
            lock.withLock { tapGeneration }
        }

        /// Disables and invalidates the tap under the lock so the watchdog can
        /// never re-enable a port that is being torn down.
        func invalidateAndClear() {
            lock.withLock {
                guard let tap = port else { return }
                CGEvent.tapEnable(tap: tap, enable: false)
                // Disabling a tap leaves its Mach port registered with the system, so
                // each setup/teardown cycle (settings changes, recorder open/close,
                // wake) would otherwise leak a stale session-level flagsChanged filter
                // tap. Those linger in the modifier-event path and can break the
                // system's double-tap-modifier detection (e.g. Apple Dictation).
                CFMachPortInvalidate(tap)
                port = nil
                tapGeneration &+= 1
            }
        }

        /// Keep generation checks and port operations in the same critical section:
        /// a cancelled timer must never revive a replacement tap.
        func watchdogTick(generation: UUID) -> WatchdogAction {
            lock.withLock {
                guard watchdogGeneration == generation else { return .none }
                guard let tap = port, CFMachPortIsValid(tap) else { return .retrySetup }
                guard !CGEvent.tapIsEnabled(tap: tap) else { return .none }
                guard reenableBackoff.allowsReenable(at: DispatchTime.now().uptimeNanoseconds) else { return .none }
                CGEvent.tapEnable(tap: tap, enable: true)
                return .recovered
            }
        }

        func enable() {
            lock.withLock {
                guard let tap = port else { return }
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        }

        /// Re-arms a tap the system switched off unless it keeps timing out, in which
        /// case the watchdog re-enables it once the backoff ends.
        func reenableAfterSystemDisable(byTimeout: Bool, generation: UInt64? = nil) -> EventTapReenableBackoff.Outcome {
            lock.withLock {
                if let generation, generation != tapGeneration { return .backingOff(seconds: nil) }
#if APPSTORE
                // A listen-only tap never holds input back, so re-arming it is always safe.
                let outcome = EventTapReenableBackoff.Outcome.reenable
#else
                let now = DispatchTime.now().uptimeNanoseconds
                guard byTimeout else {
                    // Switching the tap off for a backoff makes macOS report a user-input disable
                    // right away. Re-arming on that report ended every backoff within milliseconds.
                    // The tap is already off, and switching it off again would trigger another report.
                    guard reenableBackoff.allowsReenable(at: now) else { return .backingOff(seconds: nil) }
                    if let tap = port { CGEvent.tapEnable(tap: tap, enable: true) }
                    return .reenable
                }
                let outcome = reenableBackoff.recordTimeout(at: now)
#endif
                if let tap = port {
                    // Also switch the tap off when backing off: a watchdog tick may already have
                    // re-enabled it after this disable.
                    CGEvent.tapEnable(tap: tap, enable: outcome == .reenable)
                }
                return outcome
            }
        }
    }

    /// Runs the hotkey tap off the main thread. An active filter tap holds every keyboard
    /// event of the login session until its callback returns, so a tap on the main run loop
    /// turned any main-thread stall into a system-wide typing and clicking freeze.
    private nonisolated final class EventTapThread: @unchecked Sendable {
        static let shared = EventTapThread()
        let runLoop: CFRunLoop

        private init() {
            final class RunLoopBox: @unchecked Sendable { var runLoop: CFRunLoop? }
            let box = RunLoopBox()
            let ready = DispatchSemaphore(value: 0)
            let thread = Thread {
                box.runLoop = CFRunLoopGetCurrent()
                // Without a source CFRunLoopRun returns at once, before any tap is added.
                var context = CFRunLoopSourceContext()
                let keepAlive = CFRunLoopSourceCreate(nil, 0, &context)
                CFRunLoopAddSource(CFRunLoopGetCurrent(), keepAlive, .commonModes)
                ready.signal()
                CFRunLoopRun()
            }
            thread.name = "\(AppConstants.loggerSubsystem).hotkey-event-tap"
            thread.qualityOfService = .userInteractive
            thread.start()
            ready.wait()
            runLoop = box.runLoop!
        }

        /// Runs `work` between two tap callbacks, or right away when already on the tap thread
        /// (the last reference to a service can be released there).
        func performAndWait(_ work: @escaping @Sendable () -> Void) {
            if CFRunLoopGetCurrent() === runLoop {
                work()
                return
            }
            let done = DispatchSemaphore(value: 0)
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                work()
                done.signal()
            }
            CFRunLoopWakeUp(runLoop)
            done.wait()
        }
    }

    /// The tap's `userInfo`. It is retained separately and released only after the tap source
    /// is gone, so a callback already running on the tap thread never touches a freed service.
    private nonisolated final class EventTapCallbackContext: @unchecked Sendable {
        weak var service: HotkeyService?
        // Set before adding the source to the run loop. Immutable during delivery.
        var generation: UInt64 = 0

        init(service: HotkeyService) {
            self.service = service
        }
    }

    /// F-keys, arrows and the other keys for which `NSEvent(cgEvent:)` always sets the Fn flag.
    /// Shortcuts are recorded from NSEvents, but tools may post these keys without it.
    private static let functionFlagKeyCodes: Set<UInt16> = [
        64, 71, 79, 80, 96, 97, 98, 99, 100, 101, 103, 105, 106, 107, 109,
        111, 113, 114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 126,
    ]

    // No AppKit conversion, preference lookup or main-queue round trip in the session filter.
    // The monitors and filter use the same gesture recognizer, with independent press state.
    private struct KeyInput: Sendable {
        let type: NSEvent.EventType
        let keyCode: UInt16
        let modifierFlags: NSEvent.ModifierFlags
        let buttonNumber: Int
        let timestamp: TimeInterval
        let isARepeat: Bool
        let marker: Int64
#if !APPSTORE
        let microphoneTimestamp: UInt64
#endif

        init(_ event: NSEvent) {
            type = event.type
            let mouse = type == .otherMouseDown || type == .otherMouseUp
            keyCode = mouse ? 0 : event.keyCode
            buttonNumber = mouse ? event.buttonNumber : 0
            modifierFlags = event.modifierFlags
            timestamp = event.timestamp
            isARepeat = type == .keyDown && event.isARepeat
            marker = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
#if !APPSTORE
            microphoneTimestamp = event.cgEvent?.timestamp ?? HotkeyService.fallbackMicrophoneTimestamp(event.timestamp)
#endif
        }

        init?(_ event: CGEvent) {
            switch event.type {
            case .keyDown: type = .keyDown
            case .keyUp: type = .keyUp
            case .flagsChanged: type = .flagsChanged
            case .otherMouseDown: type = .otherMouseDown
            case .otherMouseUp: type = .otherMouseUp
            default: return nil
            }
            keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            buttonNumber = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            var flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            if type != .flagsChanged, functionFlagKeyCodes.contains(keyCode) { flags.insert(.function) }
            modifierFlags = flags
            // Without a time, the filter and the main thread would measure different gestures.
            timestamp = TimeInterval(event.timestamp > 0 ? event.timestamp : requestTimestamp()) / 1_000_000_000
            isARepeat = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            marker = event.getIntegerValueField(.eventSourceUserData)
#if !APPSTORE
            microphoneTimestamp = event.timestamp > 0 ? event.timestamp : HotkeyService.fallbackMicrophoneTimestamp(timestamp)
#endif
        }
    }

#if !APPSTORE
    private static func fallbackMicrophoneTimestamp(_ seconds: TimeInterval) -> UInt64 {
        guard seconds.isFinite, seconds > 0, seconds < TimeInterval(UInt64.max) / 1_000_000_000 else { return requestTimestamp() }
        return UInt64(seconds * 1_000_000_000)
    }
#endif

    /// When the key moved, in seconds of uptime. Events without a time count from now.
    private static func eventTime(_ event: KeyInput) -> TimeInterval {
        event.timestamp > 0 ? event.timestamp : TimeInterval(requestTimestamp()) / 1_000_000_000
    }

    /// The time of a release on the hybrid threshold's clock. A release that waited for the main
    /// thread must not turn a short press into a hold.
    private func releaseTime(_ event: KeyInput) -> Date {
        let delay = TimeInterval(Self.requestTimestamp()) / 1_000_000_000 - Self.eventTime(event)
        // Some tools post events with times from another clock.
        return now().addingTimeInterval((0..<10).contains(delay) ? -delay : 0)
    }

    private struct TapBinding: Sendable {
        let hotkey: UnifiedHotkey
        let fnMode: FnTriggerMode
        let delayedControl: Bool
        var state = SlotState()
    }

    private enum TapDecision: Sendable {
        case pass, consume, cancel, closeFeedback, submit(UUID), match(suppress: Bool)
#if !APPSTORE
        case siriBlocked(SiriPanelMonitor.Route, fresh: Bool)
#endif
    }

    private struct TapFilter: Sendable {
        var bindings: [TapBinding] = []
        var keys: [UInt16: [Int]] = [:]
        var fn: [Int] = []
        var flags: [Int] = []
        var mouse: [Int] = []
        var cancel = false
        var closeFeedback = false
        var menuOpen = false
        var submitSession: UUID?
        var active = false
        var delayedControl: UnifiedHotkey?
        var escapeHeld = false
        var submitted: Set<UInt16> = []
        var capsLockUntil: TimeInterval = 0
#if !APPSTORE
        var siriGestureEnabled = false
        var siriRouteProvider: @Sendable () -> SiriPanelMonitor.Route = { .typeWhisper }
        var siriBlockedPress: SiriPanelMonitor.Route?
#endif
        var microphoneKeyConfigured = false

        private func candidates(for input: KeyInput) -> [Int] {
            switch input.type {
            // A normal letter cannot match a different key. Fn also observes other
            // keys to distinguish a tap from an Fn combination.
            case .keyDown, .keyUp: keys[input.keyCode] ?? fn
            case .flagsChanged: flags
            default: mouse
            }
        }

        mutating func decide(_ input: KeyInput) -> TapDecision {
            let repeated = input.isARepeat
            let marker = input.marker
            let code = input.keyCode
            let down = input.type == .keyDown
            let key = down || input.type == .keyUp
            let enter = key && returnKeyCodes.contains(code)
#if !APPSTORE
            if key, code == UnifiedHotkey.microphoneKeyCode {
                // The initial physical press owns every repeat and its release, even if
                // Siri closes or the setting changes in the meantime.
                if !down || repeated {
                    if let route = siriBlockedPress {
                        if !down { siriBlockedPress = nil }
                        return .siriBlocked(route, fresh: false)
                    }
                } else {
                    siriBlockedPress = nil
                    if siriGestureEnabled, !active,
                       input.modifierFlags.isDisjoint(with: [.command, .option, .shift, .control]) {
                        let route = siriRouteProvider()
                        if route != .typeWhisper {
                            siriBlockedPress = route
                            return .siriBlocked(route, fresh: true)
                        }
                    }
                }
            }
#endif
            if key && input.modifierFlags.contains(.command) && marker == TextInsertionService.simulatedClipboardShortcutEventMarker {
                return .pass
            }
            if enter && marker == TextInsertionService.simulatedReturnEventMarker { return .pass }
            if key && code == escapeKeyCode && escapeHeld {
                if !down { escapeHeld = false }
                if !down || repeated { return .consume }
                escapeHeld = false // A release was missed while the tap was disabled.
            }
            if enter && submitted.contains(code) {
                if !down || !repeated { submitted.remove(code) }
                if !down || repeated { return .consume }
            }
            if key && menuOpen && indicatorMenuKeyCodes.contains(code) { return .pass }
            if key && code == escapeKeyCode {
                guard down, !repeated else { return .pass }
                let bare = input.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
                guard cancel || (bare && closeFeedback) else { return .pass }
                escapeHeld = true
                return cancel ? .cancel : .closeFeedback
            }

            if key, !enter, !active, !input.modifierFlags.contains(.control), candidates(for: input).isEmpty {
                // The monitors still observe ordinary typing. No work to queue for this key.
                return .pass
            }
            let suppress = matchesShortcut(input)
            if enter, down, !repeated, !suppress, let submitSession {
                submitted.insert(code)
                return .submit(submitSession)
            }
            return .match(suppress: suppress)
        }

        /// Tracks the press state of every shortcut and returns whether one of them owns `input`.
        mutating func matchesShortcut(_ input: KeyInput) -> Bool {
            if input.type == .flagsChanged && input.keyCode == capsLockKeyCode {
                capsLockUntil = input.timestamp + capsLockSuppressionWindow
            }
            var suppress = false
            for index in candidates(for: input) {
                let binding = bindings[index]
                let hotkey = binding.hotkey
                // A lost key-up must never cause us to swallow the next plain letter.
                if input.type == .keyDown && !input.isARepeat && binding.state.keyWasDown {
                    bindings[index].state.keyWasDown = false
                }
                if input.timestamp < capsLockUntil && HotkeyService.suppressedByCapsLock(
                    input, hotkey: hotkey, keyWasDown: binding.state.keyWasDown
                ) {
                    bindings[index].state.resetTransientState()
                    continue
                }
                let match = HotkeyService.processKeyEvent(
                    input, hotkey: hotkey, state: &bindings[index].state, fnTriggerMode: binding.fnMode,
                    microphoneKeyConfigured: microphoneKeyConfigured
                )
                guard match.shouldSuppress else { continue }
                if !binding.delayedControl || (active && (match.keyDown || (match.keyUp && delayedControl == hotkey))) {
                    suppress = true
                }
            }
            return suppress
        }
    }

    private let tapFilter = OSAllocatedUnfairLock(initialState: TapFilter())

    /// Durations and counts only, logged after an outage. Never which keys were pressed.
    private struct TapStatistics: Sendable {
        var events = 0
        var passedUndecided = 0
        var longestCallback: UInt64 = 0
        /// From the input itself to the callback: time lost before the filter got the event.
        var longestDelivery: UInt64 = 0
    }

    private let tapStatistics = OSAllocatedUnfairLock(initialState: TapStatistics())

    /// Events that could not be dispatched while the filter was being updated. Only the tap thread uses them, to
    /// catch up on the press state before its next decision.
    private let missedTapInput = OSAllocatedUnfairLock<[KeyInput]>(initialState: [])

    private func refreshTapBindings() {
#if !APPSTORE
        finishUnboundMicrophoneHold()
        let micOwner = bareMicrophoneOwner
        var bindings: [TapBinding] = []
        for (slot, states) in slots where !dictationHotkeysPaused || !slot.startsDictation {
            for state in states {
                guard let hotkey = state.hotkey, !hotkey.isBareMicrophoneBinding || micOwner == .slot(slot) else { continue }
                bindings.append(TapBinding(
                    hotkey: hotkey,
                    fnMode: Self.fnMode(slot, hotkey),
                    delayedControl: shouldDelayHybridModifierHold(for: slot, hotkey: hotkey)
                ))
            }
        }
        for (id, states) in workflowSlots {
            for state in states where !dictationHotkeysPaused || state.behavior != .startDictation {
                guard !state.hotkey.isBareMicrophoneBinding || micOwner == .workflow(id) else { continue }
                bindings.append(TapBinding(hotkey: state.hotkey, fnMode: Self.fnMode(state), delayedControl: false))
            }
        }
        if !dictationHotkeysPaused {
            for state in profileSlots.values {
                bindings.append(TapBinding(hotkey: state.hotkey, fnMode: .pressThenRelease, delayedControl: false))
            }
        }
        let configured = bindings
        let fn = configured.indices.filter { configured[$0].hotkey.isFn }
        var keys: [UInt16: [Int]] = [:]
        for index in configured.indices {
            let hotkey = configured[index].hotkey
            if hotkey.kind == .bareKey || hotkey.kind == .keyWithModifiers {
                keys[hotkey.keyCode, default: fn].append(index)
            }
        }
        let byKey = keys
        let microphoneKeyConfigured = hasConfiguredMicrophoneKey
        let siriGestureEnabled = microphoneKeyHoldForSiri && !dictationHotkeysPaused
            && microphoneKeySlot == .toggle
        rawMicrophone.withLock { $0.filterEnabled = siriGestureEnabled }
        let flags = configured.indices.filter { configured[$0].hotkey.mouseButton == nil }
        let mouse = configured.indices.filter { configured[$0].hotkey.mouseButton != nil }
        tapFilter.withLock {
            // A shortcut that is held stays held. A removed or changed one starts blank.
            let previous = $0.bindings
            $0.bindings = configured.map { binding in
                var binding = binding
                if let held = previous.first(where: { $0.hotkey == binding.hotkey }) { binding.state = held.state }
                return binding
            }
            $0.keys = byKey
            $0.fn = fn
            $0.flags = flags
            $0.mouse = mouse
            $0.microphoneKeyConfigured = microphoneKeyConfigured
            $0.siriGestureEnabled = siriGestureEnabled
        }
#endif
    }

    private static func fnMode(_ slot: HotkeySlotType, _ hotkey: UnifiedHotkey) -> FnTriggerMode {
        slot == .toggle || (hotkey.isDoubleTap && !slot.startsDictation) ? .releaseOnly : .pressThenRelease
    }

    private static func fnMode(_ state: WorkflowHotkeyState) -> FnTriggerMode {
        guard state.behavior == .startDictation else { return .pressThenRelease }
        if state.recordingMode == .toggle { return .releaseOnly }
        return state.hotkey.isDoubleTap ? .secondPressThenRelease : .pressThenRelease
    }

    /// The system disables a tap whose callback keeps the session's input waiting. Re-arming
    /// it right away each time put the tap straight back into the input path, so after
    /// repeated timeouts the tap stays off for a while and the NSEvent monitors handle
    /// hotkeys without suppression.
    nonisolated struct EventTapReenableBackoff: Sendable {
        enum Outcome: Equatable {
            case reenable
            /// The tap stays disabled; set when this timeout started the backoff.
            case backingOff(seconds: TimeInterval?)
        }

        static let timeoutLimit = 3
        static let timeoutWindow: UInt64 = 30_000_000_000
        static let initialBackoff: UInt64 = 30_000_000_000
        static let maximumBackoff: UInt64 = 300_000_000_000

        private var recentTimeouts: [UInt64] = []
        private var backoffUntil: UInt64?
        private var lastBackoffEnd: UInt64?
        private var nextBackoff = Self.initialBackoff

        func allowsReenable(at now: UInt64) -> Bool {
            guard let backoffUntil else { return true }
            return now >= backoffUntil
        }

        mutating func recordTimeout(at now: UInt64) -> Outcome {
            if let backoffUntil {
                guard now >= backoffUntil else { return .backingOff(seconds: nil) }
                self.backoffUntil = nil
                lastBackoffEnd = backoffUntil
            }
            // A quiet period after the last backoff starts the next one from the beginning.
            if let lastBackoffEnd, now - lastBackoffEnd > Self.maximumBackoff {
                nextBackoff = Self.initialBackoff
                self.lastBackoffEnd = nil
            }
            recentTimeouts = recentTimeouts.filter { now - $0 < Self.timeoutWindow } + [now]
            guard recentTimeouts.count >= Self.timeoutLimit else { return .reenable }
            let backoff = nextBackoff
            backoffUntil = now + backoff
            nextBackoff = min(backoff * 2, Self.maximumBackoff)
            recentTimeouts.removeAll()
            return .backingOff(seconds: TimeInterval(backoff) / 1_000_000_000)
        }
    }

    private let eventTapHandle = EventTapHandle()
    private var eventTap: CFMachPort? { eventTapHandle.current }
#if DEBUG
    private(set) var monitorSetupCountForTesting = 0
    private(set) var eventTapSetupAttemptCountForTesting = 0
    var failEventTapCreationForTesting = false
#endif
    private var runLoopSource: CFRunLoopSource?
    private var eventTapCallbackContext: Unmanaged<EventTapCallbackContext>?
    /// Re-arm disabled taps independently of the main run loop. Events already
    /// missed during an outage cannot be reconstructed; recovery also reconciles
    /// physical key state once the main thread can process hotkeys again.
    private let eventTapWatchdogQueue = DispatchQueue(
        label: "\(AppConstants.loggerSubsystem).hotkey-tap-watchdog",
        qos: .userInitiated
    )
    private var eventTapWatchdogTimer: DispatchSourceTimer?
    private static let eventTapWatchdogInterval: TimeInterval = 2.0
    private var carbonHotkeyRegistrations: [UInt32: CarbonHotkeyRegistration] = [:]
    /// Carbon hotkeys that another app already holds; only the event tap can observe them.
    private var failedCarbonHotkeyIDs: Set<UInt32> = []
    private var carbonHotkeyEventHandlerRef: EventHandlerRef?
    private var recentEventTapDispatches: [HotkeyDispatchKey: Date] = [:]
    private var lastLoggedMainThreadDelay: UInt64 = 0
    /// Shortcuts whose latest press came from the filter.
    private var queuedTapPresses: Set<HotkeyDispatchKey> = []
    /// Main thread. Events that the filter queued but did not consume. The monitors see them too.
    private var queuedTapCopies: [KeyInput] = []
    /// Main thread. Actions of the queued tap event that is being matched.
    private var queuedTapActions: [@Sendable () -> Void] = []
#if APPSTORE
    /// Picks the dictation shortcut the frontmost app handles as the shortcut of a macOS
    /// service (`DirectInsertionShortcut`).
    var serviceHotkeyProvider: (([UnifiedHotkey]) -> UnifiedHotkey?)?
    /// The dictation shortcut that is not registered with Carbon, which would consume it, so
    /// that it reaches the frontmost app and through its request `DictationTextService`.
    private(set) var serviceHotkey: UnifiedHotkey?
    /// Called for each press of `serviceHotkey` that the event tap or a local monitor reports,
    /// before it starts or stops a dictation. False when the service handled this press already.
    var onServiceHotkeyPress: (() -> Bool)?
    /// Called for each reported release of `serviceHotkey`, before it may stop the dictation.
    var onServiceHotkeyRelease: (() -> Void)?
    /// Presses and releases the event tap reported that Carbon still has to report. The tap is
    /// listen-only, so Carbon sees them too, but its copy waits until the main thread is free.
    /// Starting a dictation can take longer than `monitorDedupWindow`.
    private var expectedCarbonCopies: [HotkeyDispatchKey: [Date]] = [:]
    private static let carbonCopyLifetime: TimeInterval = 10
#endif
    private var capsLockOriginSuppressionUntil: TimeInterval?

#if APPSTORE
    /// The App Store edition observes keys through a listen-only tap, which needs Input
    /// Monitoring instead of Accessibility.
    var accessibilityTrustedProvider: () -> Bool = { CGPreflightListenEventAccess() }
#else
    var accessibilityTrustedProvider: () -> Bool = { AXIsProcessTrusted() }
#endif
    var secureInputEnabledProvider: () -> Bool = { IsSecureEventInputEnabled() }

    nonisolated enum EventTapSuppressionState: Sendable {
        case enabled, disabled, missing
    }

    /// Why keys cannot be held back from other apps. The raw values are privacy-safe codes for
    /// logs and support diagnostics.
    nonisolated enum KeySuppressionUnavailableReason: String, Sendable {
        case accessibilityNotGranted = "accessibility-not-granted"
        case secureInput = "secure-input"
        /// No usable tap: creation failed, its port died or monitoring is suspended.
        case eventTapUnavailable = "event-tap-unavailable"
        /// The tap exists, but macOS switched it off or it is in a timeout backoff.
        case eventTapDisabled = "event-tap-disabled"
        /// The App Store edition only has a listen-only tap.
        case listenOnlyEventTap = "listen-only-event-tap"

        var isEventTapFailure: Bool {
            self == .eventTapUnavailable || self == .eventTapDisabled
        }
    }

    var canSuppressExternalKeyEvents: Bool {
        keySuppressionUnavailableReason == nil
    }

    /// Nil while keys can be held back. Asks for the permission only when the tap is not
    /// usable, so the recording-time check stays as cheap as before.
    var keySuppressionUnavailableReason: KeySuppressionUnavailableReason? {
#if APPSTORE
        // A listen-only tap cannot hold back events from other apps.
        return .listenOnlyEventTap
#else
        let secureInputEnabled = secureInputEnabledProvider()
        let tapState = eventTapSuppressionState
        if tapState == .enabled {
            return secureInputEnabled ? .secureInput : nil
        }
        // Without the permission no tap can exist, so a missing tap says nothing more.
        if !accessibilityTrustedProvider() { return .accessibilityNotGranted }
        if secureInputEnabled { return .secureInput }
        return tapState == .missing ? .eventTapUnavailable : .eventTapDisabled
#endif
    }

    private var eventTapSuppressionState: EventTapSuppressionState {
#if DEBUG
        if let externalKeySuppressionAvailableOverride {
            return externalKeySuppressionAvailableOverride ? .enabled : .disabled
        }
#endif
        return eventTapHandle.suppressionState
    }

#if DEBUG
    var externalKeySuppressionAvailableOverride: Bool?
#endif

#if APPSTORE
    /// Whether a configured hotkey needs the listen-only event tap because Carbon cannot
    /// register it (modifier-only, Fn, double-tap and mouse-button hotkeys, or a shortcut
    /// that another app already registered).
    var requiresEventObservation: Bool {
        if !failedCarbonHotkeyIDs.isEmpty { return true }
        let hotkeys = slots.values.flatMap { $0.compactMap(\.hotkey) }
            + profileSlots.values.map(\.hotkey)
            + workflowSlots.values.flatMap { $0.map(\.hotkey) }
        return hotkeys.contains { !Self.supportsCarbonHotkey($0) }
    }
#endif

    private let logger = Logger(subsystem: AppConstants.loggerSubsystem, category: "HotkeyService")

    deinit {
        tearDownMonitor()
    }

    // Modifier keyCodes that generate flagsChanged instead of keyDown/keyUp
    nonisolated static let modifierKeyCodes: Set<UInt16> = [
        0x37, // Left Command
        0x36, // Right Command
        0x38, // Left Shift
        0x3C, // Right Shift
        0x3A, // Left Option
        0x3D, // Right Option
        0x3B, // Left Control
        0x3E, // Right Control
    ]

    // Device-dependent modifier flag bits (NX_DEVICE*KEYMASK) keyed by modifier keyCode.
    // These distinguish the left and right key of a modifier pair, which the generic
    // NSEvent.ModifierFlags cannot.
    private nonisolated static let deviceModifierBits: [UInt16: UInt] = [
        0x37: 0x0008, // Left Command
        0x36: 0x0010, // Right Command
        0x38: 0x0002, // Left Shift
        0x3C: 0x0004, // Right Shift
        0x3A: 0x0020, // Left Option
        0x3D: 0x0040, // Right Option
        0x3B: 0x0001, // Left Control
        0x3E: 0x2000, // Right Control
    ]

    private nonisolated static let deviceModifierFamilyMasks: [UInt: UInt] = {
        var masks: [UInt: UInt] = [:]
        for (keyCode, bit) in deviceModifierBits {
            guard let flag = modifierFlagForKeyCode(keyCode) else { continue }
            masks[flag.rawValue, default: 0] |= bit
        }
        return masks
    }()

    /// Whether the specific physical modifier key is down in this flagsChanged event.
    /// Synthetic events (and some input devices) omit the device-dependent bits, in
    /// which case this falls back to the generic per-family flag and returns nil for
    /// "unknown side".
    private nonisolated static func specificModifierKeyIsDown(
        flags: NSEvent.ModifierFlags,
        keyCode: UInt16,
        genericFlag: NSEvent.ModifierFlags
    ) -> Bool? {
        guard flags.contains(genericFlag) else { return false }
        guard let deviceBit = deviceModifierBits[keyCode],
              let familyMask = deviceModifierFamilyMasks[genericFlag.rawValue],
              flags.rawValue & familyMask != 0 else {
            return nil
        }
        return flags.rawValue & deviceBit != 0
    }

    func setup() {
        loadHotkeys()
        setupMonitor()
    }

    func registerMeetingCountdownAction(
        id: UUID,
        action: @escaping @MainActor @Sendable () -> Void
    ) {
        meetingCountdownAction.withLock {
            $0 = MeetingCountdownActionRegistration(id: id, action: action)
        }
        installCarbonHotkeys()
    }

    func unregisterMeetingCountdownAction(id: UUID) {
        let removed = meetingCountdownAction.withLock { registration -> Bool in
            guard registration?.id == id else { return false }
            registration = nil
            return true
        }
        if removed {
            installCarbonHotkeys()
        }
    }

    func hotkeys(for slotType: HotkeySlotType) -> [UnifiedHotkey] {
        slots[slotType]?.compactMap(\.hotkey) ?? []
    }

#if !APPSTORE
    /// If this physical shortcut disappears, its release can no longer end the
    /// held recording. Finish normally (deliver the captured audio); never stop
    /// a toggle session or a recording started by another shortcut.
    private func finishUnboundMicrophoneHold() {
        guard isActive, currentMode == .pushToTalk else { return }
        if let id = activeWorkflowId, let hotkey = activeWorkflowHotkey, hotkey.isBareMicrophoneBinding {
            if dictationHotkeysPaused || workflowSlots[id]?.contains(where: {
                $0.hotkey == hotkey && $0.behavior == .startDictation
            }) != true { stopActiveDictation() }
        } else if let slot = activeSlotType, let hotkey = activeGlobalHotkey, hotkey.isBareMicrophoneBinding {
            if dictationHotkeysPaused || slots[slot]?.contains(where: { $0.hotkey == hotkey }) != true {
                stopActiveDictation()
            }
        }
    }

    private var microphonePressOwner: HotkeyDispatchKey.Target?

    private func microphoneOwner(for event: KeyInput) -> HotkeyDispatchKey.Target? {
        guard event.keyCode == UnifiedHotkey.microphoneKeyCode else { return nil }
        if event.type == .keyDown, !event.isARepeat {
            microphonePressOwner = bareMicrophoneOwner
        }
        // A sync between the down and up must not redirect the release to a
        // newly preferred slot/workflow and leave the original PTT recording on.
        return microphonePressOwner
    }

    /// Imported or synced bindings can overlap before the settings UI resolves them.
    /// Keep the original assignments editable, but give one physical press a single
    /// owner: the displayed dictation mode, then other slots, then a stable workflow.
    private var bareMicrophoneOwner: HotkeyDispatchKey.Target? {
        if let preset = microphoneKeySlot { return .slot(preset) }
        if let slot = HotkeySlotType.allCases.first(where: { slot in
            slots[slot]?.contains(where: { $0.hotkey?.isBareMicrophoneBinding == true }) == true
        }) { return .slot(slot) }
        let ids = workflowSlots.compactMap { id, states in
            states.contains(where: { $0.hotkey.isBareMicrophoneBinding }) ? id : nil
        }
        return ids.min { $0.uuidString < $1.uuidString }.map { .workflow($0) }
    }

    // A preset for the ordinary dictation slots, not a second set of shortcuts.
    var microphoneKeySlot: HotkeySlotType? {
        HotkeySlotType.allCases.first { $0.startsDictation && hotkeys(for: $0).contains(.microphoneKey) }
    }

    enum MicrophoneKeyConflict: Equatable {
        case assigned
        case fn
    }

    var microphoneKeyConflict: MicrophoneKeyConflict? {
        let shortcuts = slots.values.flatMap { $0.compactMap(\.hotkey) }
        let workflows = workflowSlots.values.flatMap { $0.map(\.hotkey) }
        if workflows.contains(where: { $0.conflicts(with: .microphoneKey) })
            || HotkeySlotType.allCases.contains(where: { slot in
                hotkeys(for: slot).contains { $0.conflicts(with: .microphoneKey) && (!slot.startsDictation || $0 != .microphoneKey) }
            }) {
            return .assigned
        }
        // A standalone Fn press can start a recording before the F5 event arrives.
        if (shortcuts + workflows).contains(where: { $0.isFn }) { return .fn }
        return nil
    }

    @discardableResult
    func setMicrophoneKeySlot(_ target: HotkeySlotType?) -> Bool {
        let owners = HotkeySlotType.allCases.filter { $0.startsDictation && hotkeys(for: $0).contains(.microphoneKey) }
        let desiredOwners = target.map { [$0] } ?? []
        guard owners != desiredOwners, !isActive, !isDictationStartPending else { return false }
        if let target {
            guard target.startsDictation, microphoneKeyConflict == nil else { return false }
        }
        // Preserve other bindings and their held-key state. This key is tap-only:
        // neither the event mask nor the Carbon registrations need to change.
        // Imported settings can assign the microphone to several slots. Check
        // all of them before mutating any, then keep exactly the chosen owner.
        guard owners.allSatisfy({ slot in
            slots[slot]?.contains(where: { $0.hotkey == .microphoneKey && $0.keyWasDown }) != true
        }) else { return false }
        for previous in owners where previous != target {
            slots[previous]?.removeAll { $0.hotkey == .microphoneKey }
            persistHotkeys(hotkeys(for: previous), for: previous)
        }
        if let target, !owners.contains(target) {
            slots[target, default: []].append(SlotState(hotkey: .microphoneKey))
            persistHotkeys(hotkeys(for: target), for: target)
        }
        loadModuleActionHotkeys()
        refreshTapBindings()
        updateSiriKeyboardAccessHint()
        return true
    }
#endif

    /// Re-reads every slot after the hotkey defaults were written elsewhere,
    /// e.g. by a settings import, so the new bindings work without a relaunch.
    func reloadHotkeysFromDefaults() {
        cancelPendingHybridModifierHold()
        loadHotkeys()
        setupMonitor()
    }

    private var hasConfiguredMicrophoneKey: Bool {
#if APPSTORE
        false
#else
        slots.values.contains { $0.contains { $0.hotkey?.keyCode == UnifiedHotkey.microphoneKeyCode } }
            || workflowSlots.values.contains { $0.contains { $0.hotkey.keyCode == UnifiedHotkey.microphoneKeyCode } }
#endif
    }

    // Assess the proposed final configuration, not the old key being replaced.
    func fnF5Conflict(
        adding proposed: [UnifiedHotkey], replacing old: [UnifiedHotkey] = [],
        excludingWorkflowId: UUID? = nil
    ) -> Bool {
#if APPSTORE
        return false
#else
        guard proposed.contains(where: { $0.isFn || $0.keyCode == UnifiedHotkey.microphoneKeyCode }) else { return false }
        var remaining = slots.values.flatMap { $0.compactMap(\.hotkey) }
            + workflowSlots.filter { $0.key != excludingWorkflowId }.values.flatMap { $0.map(\.hotkey) }
        for key in old {
            if let index = remaining.firstIndex(of: key) { remaining.remove(at: index) }
        }
        remaining += proposed
        return proposed.contains { key in remaining.contains(where: key.interferesWithFnF5) }
#endif
    }

    static var fnF5ConflictMessage: String {
        String(localized: "Choose either the microphone key or standalone Fn so Fn + F5 stays available.")
    }

    func updateHotkey(_ hotkey: UnifiedHotkey, for slotType: HotkeySlotType) {
        setHotkeys([hotkey], for: slotType)
    }

    func appendHotkey(_ hotkey: UnifiedHotkey, for slotType: HotkeySlotType) {
        var existing = hotkeys(for: slotType)
        guard !existing.contains(where: { $0.conflicts(with: hotkey) }) else { return }
        existing.append(hotkey)
        setHotkeys(existing, for: slotType)
    }

    func replaceHotkey(_ existingHotkey: UnifiedHotkey, with newHotkey: UnifiedHotkey, for slotType: HotkeySlotType) {
        var existing = hotkeys(for: slotType)
        guard let index = existing.firstIndex(of: existingHotkey) else {
            appendHotkey(newHotkey, for: slotType)
            return
        }

        existing[index] = newHotkey
        let updated = existing.enumerated().compactMap { offset, hotkey -> UnifiedHotkey? in
            if offset == index { return hotkey }
            return hotkey.conflicts(with: newHotkey) ? nil : hotkey
        }
        setHotkeys(updated, for: slotType)
    }

    func removeHotkey(_ hotkey: UnifiedHotkey, for slotType: HotkeySlotType) {
        let updated = hotkeys(for: slotType).filter { $0 != hotkey }
        setHotkeys(updated, for: slotType)
    }

    func removeConflictingHotkey(_ hotkey: UnifiedHotkey, for slotType: HotkeySlotType) {
        let updated = hotkeys(for: slotType).filter { !$0.conflicts(with: hotkey) }
        setHotkeys(updated, for: slotType)
    }

    func clearHotkey(for slotType: HotkeySlotType) {
        setHotkeys([], for: slotType)
    }

    /// Returns which slot already has this hotkey assigned, excluding a given slot.
    /// Also detects conflicts between single-tap and double-tap variants of the same key.
    func isHotkeyAssigned(_ hotkey: UnifiedHotkey, excluding: HotkeySlotType) -> HotkeySlotType? {
        for slotType in HotkeySlotType.allCases where slotType != excluding {
            if hotkeys(for: slotType).contains(where: { $0.conflicts(with: hotkey) }) {
                return slotType
            }
        }
        return nil
    }

    /// Resets keyDownTime to now, so hybrid toggle/PTT threshold counts from
    /// when recording actually started (not from key press). Call after slow device init.
    func resetKeyDownTime() {
        keyDownTime = now()
    }

    func cancelDictation() {
#if !APPSTORE
        cancelMicrophoneSiriGesture()
#endif
        cancelPendingHybridModifierHold()
        isActive = false
        activeSlotType = nil
        activeGlobalHotkey = nil
        activeProfileId = nil
        activeWorkflowId = nil
        currentMode = nil
        keyDownTime = nil
        pushToTalkInterruptionSignaled = false
        activeDelayedHybridModifierHold = false
    }

    private func resetPausedDictationHotkeyState() {
#if !APPSTORE
        cancelMicrophoneSiriGesture()
#endif
        cancelPendingHybridModifierHold()

        for slotType in HotkeySlotType.allCases where slotType.startsDictation {
            guard var states = slots[slotType] else { continue }
            for index in states.indices {
                states[index].resetTransientState()
            }
            slots[slotType] = states
        }

        for profileId in Array(profileSlots.keys) {
            profileSlots[profileId]?.resetTransientState()
        }

        for workflowId in Array(workflowSlots.keys) {
            guard var states = workflowSlots[workflowId] else { continue }
            for index in states.indices where states[index].behavior == .startDictation {
                states[index].resetTransientState()
            }
            workflowSlots[workflowId] = states
        }
    }

    // MARK: - Profile Hotkeys

    func registerProfileHotkeys(_: [(id: UUID, hotkey: UnifiedHotkey)]) {
        profileSlots.removeAll()
        setupMonitor()
    }

    /// Registers shortcuts with the Hybrid recording mode.
    @_disfavoredOverload
    func registerWorkflowHotkeys(_ entries: [(id: UUID, hotkey: UnifiedHotkey, behavior: WorkflowHotkeyBehavior)]) {
        registerWorkflowHotkeys(entries.map { (id: $0.id, hotkey: $0.hotkey, behavior: $0.behavior, recordingMode: .hybrid) })
    }

    func registerWorkflowHotkeys(
        _ entries: [(id: UUID, hotkey: UnifiedHotkey, behavior: WorkflowHotkeyBehavior, recordingMode: WorkflowHotkeyRecordingMode)]
    ) {
        let previous = workflowSlots
        workflowSlots.removeAll()
        for entry in entries {
#if APPSTORE
            guard entry.hotkey.keyCode != UnifiedHotkey.microphoneKeyCode else { continue }
#else
            if entry.hotkey.isBareMicrophoneBinding,
               workflowSlots[entry.id]?.contains(where: { $0.hotkey.isBareMicrophoneBinding }) == true { continue }
#endif
            // A sync registers the same shortcuts again. One that is held keeps its press state,
            // because its release may already be waiting in the main queue.
            var state = previous[entry.id]?.first { $0.hotkey == entry.hotkey } ?? WorkflowHotkeyState(
                workflowId: entry.id,
                hotkey: entry.hotkey,
                behavior: entry.behavior,
                recordingMode: entry.recordingMode
            )
            state.behavior = entry.behavior
            state.recordingMode = entry.recordingMode
            workflowSlots[entry.id, default: []].append(state)
        }
#if !APPSTORE
        finishUnboundMicrophoneHold()
#endif
        loadModuleActionHotkeys()
        setupMonitor()
    }

    func isHotkeyAssignedToProfile(_: UnifiedHotkey, excludingProfileId _: UUID?) -> UUID? {
        return nil
    }

    func isHotkeyAssignedToWorkflow(_ hotkey: UnifiedHotkey, excludingWorkflowId: UUID?) -> UUID? {
        for (id, states) in workflowSlots where id != excludingWorkflowId {
            for state in states {
                if state.hotkey.conflicts(with: hotkey) {
                    return id
                }
            }
        }
        return nil
    }

    func isHotkeyAssignedToGlobalSlot(_ hotkey: UnifiedHotkey) -> HotkeySlotType? {
        for slotType in HotkeySlotType.allCases {
            if hotkeys(for: slotType).contains(where: { $0.conflicts(with: hotkey) }) {
                return slotType
            }
        }
        return nil
    }

    /// Re-reading defaults or editing another shortcut in the same slot must
    /// preserve the release of an unchanged held binding. A different key or
    /// a different slot starts a new state, never inherits the old gesture.
    private func states(for hotkeys: [UnifiedHotkey], in slot: HotkeySlotType) -> [SlotState] {
        let previous = slots[slot] ?? []
        return hotkeys.map { hotkey in
            previous.first { $0.hotkey == hotkey } ?? SlotState(hotkey: hotkey)
        }
    }

    private func loadHotkeys() {
        let defaults = UserDefaults.standard
        for slotType in HotkeySlotType.allCases {
            if slotType == .moduleAction {
                loadModuleActionHotkeys()
                continue
            }
            if let data = defaults.data(forKey: slotType.hotkeysDefaultsKey),
               let hotkeys = try? JSONDecoder().decode([UnifiedHotkey].self, from: data) {
                let uniqueHotkeys = Self.uniqueHotkeys(hotkeys)
                slots[slotType] = states(for: Self.armableHotkeys(uniqueHotkeys), in: slotType)
                persistHotkeys(uniqueHotkeys, for: slotType)
                continue
            }

            if let data = defaults.data(forKey: slotType.defaultsKey),
               let hotkey = try? JSONDecoder().decode(UnifiedHotkey.self, from: data) {
                slots[slotType] = states(for: Self.armableHotkeys([hotkey]), in: slotType)
                persistHotkeys([hotkey], for: slotType)
                continue
            }

            slots[slotType] = []
        }
        refreshTapBindings()
    }

    private func setHotkeys(_ hotkeys: [UnifiedHotkey], for slotType: HotkeySlotType) {
        let old = self.hotkeys(for: slotType)
        let added = hotkeys.filter { !old.contains($0) }
        let removed = old.filter { !hotkeys.contains($0) }
        guard !fnF5Conflict(adding: added, replacing: removed) else { return }
        cancelPendingHybridModifierHold()

        let uniqueHotkeys = Self.armableHotkeys(Self.uniqueHotkeys(hotkeys))
        if slotType == .moduleAction {
            // Another slot took some of the armed shortcuts. Each action loses only
            // those, also keeping shortcuts that another slot holds for now.
            let removed = self.hotkeys(for: .moduleAction).filter { !uniqueHotkeys.contains($0) }
            for id in moduleActionIDs {
                let kept = self.hotkeys(forModuleAction: id).filter { !removed.contains($0) }
                persistModuleActionHotkeys(kept, for: id)
            }
            loadModuleActionHotkeys()
            setupMonitor()
            return
        }
        slots[slotType] = states(for: uniqueHotkeys, in: slotType)
        persistEditedGlobalHotkeys(uniqueHotkeys, for: slotType)
#if !APPSTORE
        finishUnboundMicrophoneHold()
#endif
        // A module shortcut this slot held, or now holds, changes whether it is armed.
        loadModuleActionHotkeys()
        setupMonitor()
    }

    /// Settings edits replace the visible shortcuts, not imported bindings
    /// that this edition cannot display or arm. Loading/importing preferences
    /// still treats the supplied configuration as authoritative.
    private func persistEditedGlobalHotkeys(_ hotkeys: [UnifiedHotkey], for slotType: HotkeySlotType) {
#if APPSTORE
        let defaults = UserDefaults.standard
        let stored: [UnifiedHotkey]
        if let data = defaults.data(forKey: slotType.hotkeysDefaultsKey),
           let saved = try? JSONDecoder().decode([UnifiedHotkey].self, from: data) {
            stored = saved
        } else if let data = defaults.data(forKey: slotType.defaultsKey),
                  let saved = try? JSONDecoder().decode(UnifiedHotkey.self, from: data) {
            stored = [saved]
        } else {
            stored = []
        }
        let unsupported = stored.filter { $0.keyCode == UnifiedHotkey.microphoneKeyCode }
        if !unsupported.isEmpty && Self.armableHotkeys(stored) == hotkeys { return }
        let hotkeys = hotkeys + unsupported
#endif
        persistHotkeys(hotkeys, for: slotType)
    }

    private func persistHotkeys(_ hotkeys: [UnifiedHotkey], for slotType: HotkeySlotType) {
        let defaults = UserDefaults.standard
        guard !hotkeys.isEmpty else {
            defaults.removeObject(forKey: slotType.hotkeysDefaultsKey)
            defaults.removeObject(forKey: slotType.defaultsKey)
            return
        }

        if let data = try? JSONEncoder().encode(hotkeys) {
            defaults.set(data, forKey: slotType.hotkeysDefaultsKey)
        }
        if let first = hotkeys.first,
           let data = try? JSONEncoder().encode(first) {
            defaults.set(data, forKey: slotType.defaultsKey)
        }
    }

    private nonisolated static func armableHotkeys(_ hotkeys: [UnifiedHotkey]) -> [UnifiedHotkey] {
#if APPSTORE
        hotkeys.filter { $0.keyCode != UnifiedHotkey.microphoneKeyCode }
#else
        hotkeys
#endif
    }

    private nonisolated static func uniqueHotkeys(_ hotkeys: [UnifiedHotkey]) -> [UnifiedHotkey] {
        hotkeys.reduce(into: []) { uniqueHotkeys, hotkey in
            guard !uniqueHotkeys.contains(where: { $0.conflicts(with: hotkey) }) else { return }
            uniqueHotkeys.append(hotkey)
        }
    }

    // MARK: - Event Monitor

    private func setupMonitor() {
#if DEBUG
        monitorSetupCountForTesting += 1
#endif
#if !APPSTORE
        // Only a deliberate rebuild of a working suppressing tap can carry
        // ownership of an already intercepted microphone press forward.
        let preserveMicrophonePress = canSuppressExternalKeyEvents
#endif
        tearDownMonitor()
        let includeMouse = needsMouseEventMonitoring
#if !APPSTORE
        let suppressingMouse = needsSuppressingMouseEventTap
#endif
        let accessibilityTrusted = accessibilityTrustedProvider()
        installCarbonHotkeys()

        guard accessibilityTrusted else {
            logger.info("Accessibility permission not granted, installing local hotkey monitor only")
            installLocalEventMonitor(includeMouse: includeMouse)
            // Trust is commonly still false for a moment at launch; the watchdog
            // upgrades monitoring once it reports true so the session tap gets created
            // without waiting for an explicit permission request.
            startEventTapWatchdog()
            return
        }

#if APPSTORE
        // Global NSEvent key monitors need Accessibility, which the sandbox cannot get. The
        // listen-only tap observes other apps; the local monitor covers TypeWhisper's windows.
        if setupEventTap(includeMouse: includeMouse) {
            logger.info("Using listen-only CGEventTap for hotkey monitoring")
        } else {
            logger.info("CGEventTap unavailable, installing local hotkey monitor only")
        }
        installLocalEventMonitor(includeMouse: includeMouse)
        startEventTapWatchdog()
#else
        // Try CGEventTap first - it can suppress hotkey events from reaching other apps
        if setupEventTap(includeMouse: suppressingMouse, preserveMicrophonePress: preserveMicrophonePress) {
            logger.info("Using head-inserted CGEventTap for hotkey monitoring with NSEvent compatibility fallback")
            installEventMonitors(includeMouse: includeMouse)
            startEventTapWatchdog()
            return
        }

        // Fallback: NSEvent monitors (no event suppression). The watchdog keeps
        // retrying tap creation so suppression recovers without an app restart.
        logger.info("CGEventTap unavailable, falling back to NSEvent monitors (hotkey events will pass through)")
        installEventMonitors(includeMouse: includeMouse)
        startEventTapWatchdog()
#endif
    }

    private var needsMouseEventMonitoring: Bool {
        slots.values.contains { states in
            states.contains { $0.hotkey?.mouseButton != nil }
        } || workflowSlots.values.contains { states in
            states.contains { $0.hotkey.mouseButton != nil }
        }
    }

    private var needsSuppressingMouseEventTap: Bool {
        slots.values.contains { states in
            states.contains { state in
                guard let button = state.hotkey?.mouseButton else { return false }
                return Self.shouldSuppressMouseButtonHotkey(button)
            }
        } || workflowSlots.values.contains { states in
            states.contains { state in
                guard let button = state.hotkey.mouseButton else { return false }
                return Self.shouldSuppressMouseButtonHotkey(button)
            }
        }
    }

    private func installLocalEventMonitor(includeMouse: Bool) {
        let mask = eventMonitorMask(includeMouse: includeMouse)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalMonitorEvent(event)
        }
    }

    private func installEventMonitors(includeMouse: Bool) {
        installGlobalEventMonitor(includeMouse: includeMouse)
        installLocalEventMonitor(includeMouse: includeMouse)
    }

    private func installGlobalEventMonitor(includeMouse: Bool) {
        hasEventMonitorFallback = true
        let mask = eventMonitorMask(includeMouse: includeMouse)
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleGlobalMonitorEvent(event)
        }
    }

    private func handleGlobalMonitorEvent(_ event: NSEvent) {
        // Global monitors observe events after delivery and cannot consume Return.
        let input = KeyInput(event)
        guard !isQueuedTapCopy(input) else { return }
        _ = handleEvent(input, source: .monitor, canSuppressSubmit: false)
    }

    private func isQueuedTapCopy(_ input: KeyInput) -> Bool {
        guard let index = queuedTapCopies.firstIndex(where: {
            $0.timestamp == input.timestamp && $0.type == input.type
                && $0.keyCode == input.keyCode && $0.buttonNumber == input.buttonNumber
        }) else { return false }
        queuedTapCopies.remove(at: index)
        return true
    }

    private func handleLocalMonitorEvent(_ event: NSEvent) -> NSEvent? {
        let input = KeyInput(event)
        if isQueuedTapCopy(input) {
            // This monitor took over a Return press while the tap was off. The filter does not
            // know that press, so its repeats and its release are still held back here.
            guard suppressedSubmitKeyCodes.contains(input.keyCode) else { return event }
            let repeated = input.type == .keyDown && input.isARepeat
            if !repeated { suppressedSubmitKeyCodes.remove(input.keyCode) }
            return repeated || input.type == .keyUp ? nil : event
        }
        let shouldSuppress = handleEvent(input, source: .monitor)
        if shouldSuppress,
           event.type == .keyDown || event.type == .keyUp,
           (event.keyCode == Self.escapeKeyCode || Self.returnKeyCodes.contains(event.keyCode)) {
            return nil
        }
        return event
    }

    private func eventMonitorMask(includeMouse: Bool) -> NSEvent.EventTypeMask {
        var mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        if includeMouse {
            mask.insert(.otherMouseDown)
            mask.insert(.otherMouseUp)
        }
        return mask
    }

    private func tearDownMonitor() {
#if !APPSTORE
        cancelMicrophoneSiriGesture()
#endif
        cancelPendingHybridModifierHold()
        isEscapeKeySuppressed = false
        suppressedSubmitKeyCodes.removeAll()
        tapFilter.withLock {
            $0.escapeHeld = false
            $0.submitted.removeAll()
            $0.capsLockUntil = 0
#if !APPSTORE
            $0.siriBlockedPress = nil
#endif
        }
        tearDownCarbonHotkeys()
        stopEventTapWatchdog()
        hasEventMonitorFallback = false

        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        tearDownEventTap()
        recentEventTapDispatches.removeAll()
        queuedTapPresses.removeAll()
#if APPSTORE
        expectedCarbonCopies.removeAll()
#endif
        capsLockOriginSuppressionUntil = nil
    }

    private func tearDownEventTap() {
        if let source = runLoopSource {
            // Remove the source on the tap thread itself, so no callback still runs against
            // this service once teardown returns. The callback never waits for main.
            nonisolated(unsafe) let source = source
            EventTapThread.shared.performAndWait {
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
                // Invalidate the source so it is fully unregistered, not just removed
                // from the tap thread's run loop.
                CFRunLoopSourceInvalidate(source)
            }
            runLoopSource = nil
        }
        eventTapHandle.invalidateAndClear()
        eventTapCallbackContext?.release()
        eventTapCallbackContext = nil
    }

    func suspendMonitoring() {
        tearDownMonitor()
    }

    func resumeMonitoring() {
        setupMonitor()
    }

    // MARK: - Module Hotkey Actions

    static func moduleActionDefaultsKey(for id: String) -> String {
        UserDefaultsKeys.moduleActionHotkeysPrefix + id
    }

    /// Arms the stored shortcuts of the modules' hotkey actions. Call before `setup()`.
    func registerModuleHotkeyActions(_ ids: [String]) {
        moduleActionIDs = ids
        loadModuleActionHotkeys()
    }

    /// The shortcuts assigned to a module's hotkey action.
    func hotkeys(forModuleAction id: String) -> [UnifiedHotkey] {
        Self.armableHotkeys(Self.uniqueHotkeys(storedModuleActionHotkeys(for: id)))
    }

    private func storedModuleActionHotkeys(for id: String) -> [UnifiedHotkey] {
        guard let data = UserDefaults.standard.data(forKey: Self.moduleActionDefaultsKey(for: id)),
              let hotkeys = try? JSONDecoder().decode([UnifiedHotkey].self, from: data) else {
            return []
        }
        return hotkeys
    }

    /// A stored module binding may not be armed because another slot owns the same key.
    /// Both the recorder and the setter must remove only bindings this module actually owns.
    func fnF5Conflict(setting hotkeys: [UnifiedHotkey], forModuleAction id: String) -> Bool {
        let old = self.hotkeys(forModuleAction: id)
        let added = hotkeys.filter { !old.contains($0) }
        let removed = old.filter { !hotkeys.contains($0) && moduleActionByHotkey[$0] == id }
        return fnF5Conflict(adding: added, replacing: removed)
    }

    /// Assigns shortcuts to a module's hotkey action. Another action loses the ones it had.
    func setHotkeys(_ hotkeys: [UnifiedHotkey], forModuleAction id: String) {
        guard !fnF5Conflict(setting: hotkeys, forModuleAction: id) else { return }
        cancelPendingHybridModifierHold()
        let hotkeys = Self.armableHotkeys(Self.uniqueHotkeys(hotkeys))
        for other in moduleActionIDs where other != id {
            let kept = self.hotkeys(forModuleAction: other).filter { existing in
                !hotkeys.contains { $0.conflicts(with: existing) }
            }
            persistModuleActionHotkeys(kept, for: other)
        }
        persistModuleActionHotkeys(hotkeys, for: id)
        loadModuleActionHotkeys()
        setupMonitor()
    }

    /// The module action a shortcut, or one that conflicts with it, is assigned to.
    func moduleAction(assignedTo hotkey: UnifiedHotkey) -> String? {
        moduleActionByHotkey.first { $0.key.conflicts(with: hotkey) }?.value
    }

    private func persistModuleActionHotkeys(_ hotkeys: [UnifiedHotkey], for id: String) {
#if APPSTORE
        // Both editors only see armable shortcuts. Keep any imported direct-only
        // microphone bindings on disk, including when another action takes a
        // supported shortcut or the visible shortcuts are cleared.
        let stored = storedModuleActionHotkeys(for: id)
        let unsupported = stored.filter { $0.keyCode == UnifiedHotkey.microphoneKeyCode }
        if !unsupported.isEmpty && Self.armableHotkeys(stored) == hotkeys { return }
        let hotkeys = hotkeys + unsupported
#endif
        let key = Self.moduleActionDefaultsKey(for: id)
        if hotkeys.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(hotkeys) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// Fills the module slot with the shortcuts of the registered actions. A
    /// shortcut that an earlier action has too stays with that one, and one that
    /// another slot took while the action was missing stays with the slot.
    private func loadModuleActionHotkeys() {
        var byHotkey: [UnifiedHotkey: String] = [:]
        var hotkeys: [UnifiedHotkey] = []
        // A workflow keeps its shortcuts too, as when a module shortcut is recorded.
        let slotHotkeys = HotkeySlotType.allCases.filter { $0 != .moduleAction }.flatMap { self.hotkeys(for: $0) }
            + workflowSlots.values.flatMap { $0.map(\.hotkey) }
        for id in moduleActionIDs {
            for hotkey in self.hotkeys(forModuleAction: id)
            where !(hotkeys + slotHotkeys).contains(where: { $0.conflicts(with: hotkey) }) {
                hotkeys.append(hotkey)
                byHotkey[hotkey] = id
            }
        }
        moduleActionByHotkey = byHotkey
        slots[.moduleAction] = hotkeys.map { SlotState(hotkey: $0) }
        moduleActionHotkeysRevision &+= 1
    }

    // MARK: - Carbon Hotkeys (works through Secure Input)

    private func installCarbonHotkeys() {
        tearDownCarbonHotkeys()
#if APPSTORE
        serviceHotkey = serviceHotkeyProvider?(dictationHotkeys)
#endif

        var nextId: UInt32 = 1
        if let registration = meetingCountdownAction.withLock({ $0 }) {
            registerCarbonHotkeyIfSupported(
                id: nextId,
                target: .meetingCountdown(registration.id),
                hotkey: Self.meetingCountdownHotkey
            )
            nextId &+= 1
        }
        for slotType in HotkeySlotType.allCases {
            for state in slots[slotType] ?? [] {
                guard let hotkey = state.hotkey else { continue }
#if APPSTORE
                if slotType.startsDictation, hotkey == serviceHotkey { continue }
#endif
                registerCarbonHotkeyIfSupported(
                    id: nextId,
                    target: .slot(slotType),
                    hotkey: hotkey
                )
                nextId &+= 1
            }
        }

        for (profileId, state) in profileSlots {
            registerCarbonHotkeyIfSupported(
                id: nextId,
                target: .profile(profileId),
                hotkey: state.hotkey
            )
            nextId &+= 1
        }

        for states in workflowSlots.values {
            for state in states {
                registerCarbonHotkeyIfSupported(
                    id: nextId,
                    target: .workflow(state.workflowId, state.behavior, state.recordingMode),
                    hotkey: state.hotkey
                )
                nextId &+= 1
            }
        }

        installCarbonEventHandlersIfNeeded()
    }

    private func registerCarbonHotkeyIfSupported(
        id: UInt32,
        target: CarbonHotkeyRegistration.Target,
        hotkey: UnifiedHotkey
    ) {
        guard Self.supportsCarbonHotkey(hotkey) else { return }

        let hotkeyId = EventHotKeyID(signature: Self.carbonHotkeySignature, id: id)
        let options = UInt32(kEventHotKeyNoOptions)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(hotkey.keyCode),
            Self.carbonModifierFlags(for: hotkey),
            hotkeyId,
            GetEventDispatcherTarget(),
            options,
            &ref
        )

        guard status == noErr, ref != nil else {
            logger.warning(
                "RegisterEventHotKey failed: id=\(id, privacy: .public), status=\(status, privacy: .public), hotkey=\(Self.displayName(for: hotkey), privacy: .public)"
            )
            failedCarbonHotkeyIDs.insert(id)
            return
        }

        carbonHotkeyRegistrations[id] = CarbonHotkeyRegistration(
            id: id,
            target: target,
            hotkey: hotkey,
            ref: ref
        )
    }

    private func installCarbonEventHandlersIfNeeded() {
        guard !carbonHotkeyRegistrations.isEmpty, carbonHotkeyEventHandlerRef == nil else { return }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        var eventTypes = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: OSType(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: OSType(kEventHotKeyReleased)
            ),
        ]
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            Self.carbonHotkeyEventHandler,
            eventTypes.count,
            &eventTypes,
            selfPtr,
            &carbonHotkeyEventHandlerRef
        )
        if status != noErr {
            logger.warning("InstallEventHandler failed for Carbon hotkey events: status=\(status, privacy: .public)")
            tearDownCarbonHotkeys()
        }
    }

    private static let carbonHotkeyEventHandler: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return noErr }
        var hotkeyId = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotkeyId
        )
        guard status == noErr, hotkeyId.signature == carbonHotkeySignature else {
            return noErr
        }

        let phase: HotkeyDispatchPhase
        switch GetEventKind(event) {
        case UInt32(kEventHotKeyPressed):
            phase = .down
        case UInt32(kEventHotKeyReleased):
            phase = .up
        default:
            return noErr
        }

        let service = Unmanaged<HotkeyService>.fromOpaque(userData).takeUnretainedValue()
        DispatchQueue.main.async {
            service.handleCarbonHotkey(id: hotkeyId.id, phase: phase)
        }
        return noErr
    }

    private func handleCarbonHotkey(id: UInt32, phase: HotkeyDispatchPhase) {
        guard let registration = carbonHotkeyRegistrations[id] else { return }
        handleCarbonHotkey(registration: registration, phase: phase)
    }

    private func handleCarbonHotkey(
        registration: CarbonHotkeyRegistration,
        phase: HotkeyDispatchPhase
    ) {
#if APPSTORE
        // Defensive check for an unsupported registration from older/imported state.
        guard registration.hotkey.keyCode != UnifiedHotkey.microphoneKeyCode else { return }
#endif
        switch registration.target {
        case let .meetingCountdown(registrationID):
            guard phase == .down,
                  meetingCountdownAction.withLock({ $0?.id }) == registrationID,
                  shouldDispatch(
                      target: .meetingCountdown(registrationID),
                      phase: phase,
                      hotkey: registration.hotkey,
                      source: .carbon
                  ) else {
                return
            }
            enqueueMeetingCountdownAction(registrationID: registrationID)

        case let .slot(slotType):
            guard !(dictationHotkeysPaused && slotType.startsDictation) else { return }
            dispatchCarbonGlobalMatch(
                slotType: slotType,
                hotkey: registration.hotkey,
                phase: phase
            )

        case let .profile(profileId):
            guard !dictationHotkeysPaused else { return }
            dispatchCarbonProfileMatch(
                profileId: profileId,
                hotkey: registration.hotkey,
                phase: phase
            )

        case let .workflow(workflowId, behavior, recordingMode):
            guard !(dictationHotkeysPaused && behavior == .startDictation) else { return }
            dispatchCarbonWorkflowMatch(
                workflowId: workflowId,
                hotkey: registration.hotkey,
                behavior: behavior,
                recordingMode: recordingMode,
                phase: phase
            )
        }
    }

    @discardableResult
    private func enqueueMeetingCountdownAction(
        registrationID: UUID
    ) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            guard let countdownAction = self?.meetingCountdownAction.withLock({ $0 }),
                  countdownAction.id == registrationID else {
                return
            }
            countdownAction.action()
        }
    }

    private func dispatchCarbonGlobalMatch(
        slotType: HotkeySlotType,
        hotkey: UnifiedHotkey,
        phase: HotkeyDispatchPhase
    ) {
        guard shouldDispatch(target: .slot(slotType), phase: phase, hotkey: hotkey, source: .carbon) else {
            return
        }

        switch phase {
        case .down:
            handleKeyDown(slotType: slotType, hotkey: hotkey)
        case .up:
            handleKeyUp(slotType: slotType, hotkey: hotkey)
        }
    }

    private func dispatchCarbonProfileMatch(
        profileId: UUID,
        hotkey: UnifiedHotkey,
        phase: HotkeyDispatchPhase
    ) {
        guard shouldDispatch(target: .profile(profileId), phase: phase, hotkey: hotkey, source: .carbon) else {
            return
        }

        switch phase {
        case .down:
            handleProfileKeyDown(profileId: profileId)
        case .up:
            handleProfileKeyUp(profileId: profileId)
        }
    }

    private func dispatchCarbonWorkflowMatch(
        workflowId: UUID,
        hotkey: UnifiedHotkey,
        behavior: WorkflowHotkeyBehavior,
        recordingMode: WorkflowHotkeyRecordingMode,
        phase: HotkeyDispatchPhase
    ) {
        if behavior == .processSelectedText,
           hotkey.kind == .keyWithModifiers,
           phase == .up,
           keyStateProvider(hotkey.keyCode) {
            dispatchCarbonWorkflowKeyUpWhenPhysicalKeyReleases(
                workflowId: workflowId,
                hotkey: hotkey,
                behavior: behavior
            )
            return
        }

        guard shouldDispatch(target: .workflow(workflowId), phase: phase, hotkey: hotkey, source: .carbon) else {
            return
        }

        switch phase {
        case .down:
            if behavior == .processSelectedText, hotkey.kind == .keyWithModifiers {
                setWorkflowKeyWasDown(workflowId: workflowId, hotkey: hotkey, keyWasDown: true)
            }
            handleWorkflowKeyDown(
                workflowId: workflowId,
                hotkey: hotkey,
                behavior: behavior,
                recordingMode: recordingMode
            )
        case .up:
            handleWorkflowKeyUp(workflowId: workflowId, hotkey: hotkey, behavior: behavior)
        }
    }

    private func setWorkflowKeyWasDown(workflowId: UUID, hotkey: UnifiedHotkey, keyWasDown: Bool) {
        guard var states = workflowSlots[workflowId],
              let index = states.firstIndex(where: { $0.hotkey == hotkey }) else {
            return
        }
        states[index].keyWasDown = keyWasDown
        workflowSlots[workflowId] = states
    }

    private func dispatchCarbonWorkflowKeyUpWhenPhysicalKeyReleases(
        workflowId: UUID,
        hotkey: UnifiedHotkey,
        behavior: WorkflowHotkeyBehavior
    ) {
        guard activeWorkflowId == workflowId else { return }
        guard keyStateProvider(hotkey.keyCode) else {
            guard shouldDispatch(target: .workflow(workflowId), phase: .up, hotkey: hotkey, source: .carbon) else {
                return
            }
            handleWorkflowKeyUp(workflowId: workflowId, behavior: behavior)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + workflowTextProcessingModifierPollInterval) { [weak self] in
            self?.dispatchCarbonWorkflowKeyUpWhenPhysicalKeyReleases(
                workflowId: workflowId,
                hotkey: hotkey,
                behavior: behavior
            )
        }
    }

    private func tearDownCarbonHotkeys() {
        for registration in carbonHotkeyRegistrations.values {
            if let ref = registration.ref {
                UnregisterEventHotKey(ref)
            }
        }
        carbonHotkeyRegistrations.removeAll()
        failedCarbonHotkeyIDs.removeAll()

        if let handler = carbonHotkeyEventHandlerRef {
            RemoveEventHandler(handler)
            carbonHotkeyEventHandlerRef = nil
        }
    }

    // MARK: - CGEventTap (suppresses hotkey events)

    /// Creates a CGEventTap to intercept and suppress hotkey events before they reach other apps.
    /// Requires Accessibility permission. Returns true if the tap was successfully created.
    private func setupEventTap(includeMouse: Bool, preserveMicrophonePress: Bool = false) -> Bool {
#if DEBUG
        eventTapSetupAttemptCountForTesting += 1
#endif
        refreshTapBindings()
        // No tap saw a release while monitoring restarted, so compare with the keys still held.
        defer {
            resyncTapFilterAfterRecovery(preserveMicrophonePress: preserveMicrophonePress)
#if !APPSTORE
            updateSiriKeyboardAccessHint()
#endif
        }
#if DEBUG
        if failEventTapCreationForTesting { return false }
#endif
        let context = Unmanaged.passRetained(EventTapCallbackContext(service: self))

        // @convention(c) callback - must not capture context. Uses userInfo to access HotkeyService.
        // Only the filter touches this synchronous input path. Actions run on the main queue.
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let context = Unmanaged<EventTapCallbackContext>.fromOpaque(userInfo).takeUnretainedValue()
            guard let service = context.service else { return Unmanaged.passUnretained(event) }
            let generation = context.generation
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
#if !APPSTORE
                service.rawMicrophone.withLock { $0.down = nil; $0.owned = false; $0.dropped = false }
#endif
                service.eventTapWatchdogQueue.async {
                    service.reenableEventTapAfterSystemDisable(byTimeout: type == .tapDisabledByTimeout, generation: generation)
                }
                return Unmanaged.passUnretained(event)
            }

            let startedAt = HotkeyService.requestTimestamp()
            let shouldSuppress = service.decideEventTapEvent(event, generation: generation)
            service.recordTapCallback(eventTimestamp: event.timestamp, startedAt: startedAt)
            return shouldSuppress ? nil : Unmanaged.passUnretained(event)
        }

#if APPSTORE
        // Active taps are not available in the App Sandbox. A listen-only tap ignores the
        // callback's result, so matched hotkeys, Escape and Return also reach the target app.
        let tapOptions: CGEventTapOptions = .listenOnly
#else
        let tapOptions: CGEventTapOptions = .defaultTap
#endif
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: Self.hotkeyEventTapPlacement,
            options: tapOptions,
            eventsOfInterest: Self.suppressingEventTapMask(includeMouse: includeMouse),
            callback: callback,
            userInfo: context.toOpaque()
        ) else {
            context.release()
            return false
        }

        eventTapHandle.store(tap)
        context.takeUnretainedValue().generation = eventTapHandle.generation
        eventTapCallbackContext = context
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        runLoopSource = source
        let tapRunLoop = EventTapThread.shared.runLoop
        CFRunLoopAddSource(tapRunLoop, source, .commonModes)
        CFRunLoopWakeUp(tapRunLoop)
        eventTapHandle.enable()
        return true
    }

    private func startEventTapWatchdog(interval: TimeInterval = HotkeyService.eventTapWatchdogInterval) {
        stopEventTapWatchdog()
        let generation = eventTapHandle.beginWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: eventTapWatchdogQueue)
        timer.schedule(
            deadline: .now() + interval,
            repeating: interval
        )
        timer.setEventHandler { [weak self] in
            self?.eventTapWatchdogTick(generation: generation)
        }
        timer.resume()
        eventTapWatchdogTimer = timer
    }

    /// One watchdog pass. Runs on the watchdog queue; only the lock-guarded tap
    /// handle is touched off-main, everything else hops to the main actor.
    private nonisolated func eventTapWatchdogTick(generation: UUID) {
        let action = eventTapHandle.watchdogTick(generation: generation)
        guard action != .none else { return }
        if action == .recovered {
            // macOS reports a timeout with the next input event, and not at all once the tap is
            // back on, so this line is the only trace of an outage the watchdog ends first.
            logger.warning("CGEventTap was found disabled, re-enabling")
            logTapStatistics()
            resyncTapFilterAfterRecovery()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.eventTapHandle.isCurrentWatchdog(generation) else { return }
            switch action {
            case .none:
                break
            case .recovered:
                self.resyncHotkeyStateAfterEventTapRecovery()
                self.recoverReleasedActiveHotkeyAfterEventTapDisable()
            case .retrySetup:
                guard self.replaceUnusableEventTap() else { return }
                self.resyncHotkeyStateAfterEventTapRecovery()
                self.recoverReleasedActiveHotkeyAfterEventTapDisable()
            }
        }
    }

    /// Creates a new tap when the current one is missing or its port died. Returns false when
    /// there is nothing to replace or no permission to create one.
    private func replaceUnusableEventTap() -> Bool {
        guard !eventTapHandle.isValid, accessibilityTrustedProvider() else { return false }
        // Preserve Carbon registrations, local monitoring, pending holds,
        // deduplication, and press latches even during a permission upgrade.
        tearDownEventTap()
#if APPSTORE
        _ = setupEventTap(includeMouse: needsMouseEventMonitoring)
#else
        _ = setupEventTap(includeMouse: needsSuppressingMouseEventTap)
        if !hasEventMonitorFallback {
            installGlobalEventMonitor(includeMouse: needsMouseEventMonitoring)
        }
#endif
        return true
    }

    /// Runs the next watchdog pass now, so a recording that needs the tap does not wait up to
    /// two seconds for it. Keeps a timeout backoff in place and does nothing while monitoring
    /// is suspended. Hotkey state is reconciled on the next main-queue turn, as the watchdog
    /// does, so a missed release never stops a dictation from inside its own start.
    func recoverEventTapNow() {
        guard let generation = eventTapHandle.currentWatchdogGeneration else { return }
        switch eventTapHandle.watchdogTick(generation: generation) {
        case .none:
            return
        case .recovered:
            logger.warning("CGEventTap was found disabled on demand, re-enabling")
            resyncTapFilterAfterRecovery()
        case .retrySetup:
            guard replaceUnusableEventTap() else { return }
            logger.warning("CGEventTap was missing on demand, replaced: enabled=\(self.eventTapHandle.isEnabled, privacy: .public)")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.eventTapHandle.isCurrentWatchdog(generation) else { return }
            self.resyncHotkeyStateAfterEventTapRecovery()
            self.recoverReleasedActiveHotkeyAfterEventTapDisable()
        }
    }

    private func stopEventTapWatchdog() {
        eventTapHandle.cancelWatchdog()
        eventTapWatchdogTimer?.cancel()
        eventTapWatchdogTimer = nil
    }

    private nonisolated static func suppressingEventTapMask(includeMouse: Bool) -> CGEventMask {
        var mask: CGEventMask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)

        if includeMouse {
            mask |= (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
            mask |= (CGEventMask(1) << CGEventType.otherMouseUp.rawValue)
        }

        return mask
    }

    private nonisolated static func shouldSuppressMouseButtonHotkey(_ button: UInt16) -> Bool {
        button != 2
    }

    private nonisolated func recordTapCallback(eventTimestamp: UInt64, startedAt: UInt64) {
        let duration = Self.requestTimestamp() - startedAt
        // Zero, future or very old times come from other clocks.
        let delivery = eventTimestamp > 0 && eventTimestamp < startedAt ? startedAt - eventTimestamp : 0
        tapStatistics.withLockIfAvailable {
            $0.events += 1
            $0.longestCallback = max($0.longestCallback, duration)
            if delivery < 10_000_000_000 { $0.longestDelivery = max($0.longestDelivery, delivery) }
        }
    }

    /// Tells a slow filter from input that was already late when it reached the filter.
    private nonisolated func logTapStatistics() {
        let statistics = tapStatistics.withLock { current in
            defer { current = TapStatistics() }
            return current
        }
        let callback = String(format: "%.1f", Double(statistics.longestCallback) / 1_000_000)
        let delivery = String(format: "%.1f", Double(statistics.longestDelivery) / 1_000_000)
        logger.warning(
            "CGEventTap since the last outage: events=\(statistics.events, privacy: .public), longestCallbackMs=\(callback, privacy: .public), longestDeliveryMs=\(delivery, privacy: .public), passedUndecided=\(statistics.passedUndecided, privacy: .public)"
        )
    }

    /// Watchdog queue. Port operations and logging never run inside the filter callback.
    @discardableResult
    private nonisolated func reenableEventTapAfterSystemDisable(
        byTimeout: Bool,
        generation: UInt64
    ) -> EventTapReenableBackoff.Outcome {
        let reason = byTimeout ? "timeout" : "user input"
        let outcome = eventTapHandle.reenableAfterSystemDisable(byTimeout: byTimeout, generation: generation)
        resyncTapFilterAfterRecovery()
        switch outcome {
        case .reenable:
            logger.warning("CGEventTap was disabled by system (\(reason, privacy: .public)), re-enabling")
            logTapStatistics()
        case .backingOff(let seconds):
            // Later timeouts within the backoff follow no new outage.
            guard let seconds else { return outcome }
            logger.error(
                "CGEventTap timed out \(EventTapReenableBackoff.timeoutLimit) times within \(Int(EventTapReenableBackoff.timeoutWindow / 1_000_000_000))s; leaving it disabled for \(Int(seconds))s, hotkeys keep working without suppression"
            )
            logTapStatistics()
        }
        // Releases missed during the outage would otherwise leave a hotkey latched, also while
        // the NSEvent monitors take over during a backoff.
        guard let generation = eventTapHandle.currentWatchdogGeneration else { return outcome }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.eventTapHandle.isCurrentWatchdog(generation) else { return }
            self.resyncHotkeyStateAfterEventTapRecovery()
            self.recoverReleasedActiveHotkeyAfterEventTapDisable()
        }
        return outcome
    }

    private func staleFlagCleared(hotkey: UnifiedHotkey, state: inout SlotState) -> Bool {
        switch hotkey.kind {
        case .fn:
            guard state.fnWasDown, !isHotkeyPhysicallyHeld(hotkey) else { return false }
            state.fnWasDown = false
            state.fnComboKeyPressed = false
        case .modifierOnly, .modifierCombo:
            guard state.modifierWasDown, !isHotkeyPhysicallyHeld(hotkey) else { return false }
            state.modifierWasDown = false
        case .keyWithModifiers, .bareKey:
            guard state.keyWasDown, !isHotkeyPhysicallyHeld(hotkey) else { return false }
            state.keyWasDown = false
        case .mouseButton:
            guard state.mouseButtonWasDown, !isHotkeyPhysicallyHeld(hotkey) else { return false }
            state.mouseButtonWasDown = false
        }
        return true
    }

    /// The filter's own press state after an outage. A release it missed would make it consume
    /// every later modifier change of a shortcut such as Option-Space. Runs without the main
    /// thread, which may still be busy.
    private func resyncTapFilterAfterRecovery(preserveMicrophonePress: Bool = false) {
#if !APPSTORE
        // The window server is asked without the lock, which the tap must never wait for.
        let released = tapFilter.withLock { $0.bindings }.filter { binding in
            // A suppressed virtual microphone key need not appear in the system
            // bitmap. During an intentional rebuild, keep the owned press until
            // its release or the next fresh non-repeat down. Actual tap outages
            // still reconcile all bindings through the normal recovery path.
            if preserveMicrophonePress, binding.hotkey.isBareMicrophoneBinding, binding.state.keyWasDown {
                return false
            }
            var state = binding.state
            return staleFlagCleared(hotkey: binding.hotkey, state: &state)
        }
        guard !released.isEmpty else { return }
        tapFilter.withLock {
            for index in $0.bindings.indices {
                let binding = $0.bindings[index]
                // A press that arrived since then has its own timestamp and stays held.
                guard released.contains(where: {
                    $0.hotkey == binding.hotkey && $0.state.lastDownTimestamp == binding.state.lastDownTimestamp
                }) else { continue }
                $0.bindings[index].state.resetTransientState()
            }
        }
#endif
    }

    /// Clears "key is down" tracking that no longer matches the physical keyboard.
    /// While the event tap is disabled, release events are lost; a stale
    /// `modifierWasDown`/`fnWasDown` flag then makes the next press classify as a
    /// key repeat and the hotkey is silently swallowed. This is what previously
    /// left toggle-mode dictations stuck in recording after a missed stop press.
    private func resyncHotkeyStateAfterEventTapRecovery() {
#if !APPSTORE
        cancelMicrophoneSiriGesture()
#endif
        var resyncedCount = 0

        for slotType in HotkeySlotType.allCases {
            guard var states = slots[slotType] else { continue }
            for index in states.indices {
                guard let hotkey = states[index].hotkey else { continue }
                if staleFlagCleared(hotkey: hotkey, state: &states[index]) {
                    resyncedCount += 1
                }
            }
            slots[slotType] = states
        }

        for profileId in Array(profileSlots.keys) {
            guard var pState = profileSlots[profileId] else { continue }
            var state = SlotState(
                hotkey: pState.hotkey,
                fnWasDown: pState.fnWasDown,
                fnComboKeyPressed: pState.fnComboKeyPressed,
                modifierWasDown: pState.modifierWasDown,
                lastDownTimestamp: pState.lastDownTimestamp,
                keyWasDown: pState.keyWasDown,
                mouseButtonWasDown: pState.mouseButtonWasDown
            )
            if staleFlagCleared(hotkey: pState.hotkey, state: &state) {
                pState.fnWasDown = state.fnWasDown
                pState.fnComboKeyPressed = state.fnComboKeyPressed
                pState.lastDownTimestamp = state.lastDownTimestamp
                pState.modifierWasDown = state.modifierWasDown
                pState.keyWasDown = state.keyWasDown
                pState.mouseButtonWasDown = state.mouseButtonWasDown
                profileSlots[profileId] = pState
                resyncedCount += 1
            }
        }

        for workflowId in Array(workflowSlots.keys) {
            guard var states = workflowSlots[workflowId] else { continue }
            var changed = false
            for index in states.indices {
                var state = SlotState(
                    hotkey: states[index].hotkey,
                    fnWasDown: states[index].fnWasDown,
                    fnComboKeyPressed: states[index].fnComboKeyPressed,
                    modifierWasDown: states[index].modifierWasDown,
                    lastDownTimestamp: states[index].lastDownTimestamp,
                    keyWasDown: states[index].keyWasDown,
                    mouseButtonWasDown: states[index].mouseButtonWasDown
                )
                if staleFlagCleared(hotkey: states[index].hotkey, state: &state) {
                    states[index].fnWasDown = state.fnWasDown
                    states[index].fnComboKeyPressed = state.fnComboKeyPressed
                    states[index].lastDownTimestamp = state.lastDownTimestamp
                    states[index].modifierWasDown = state.modifierWasDown
                    states[index].keyWasDown = state.keyWasDown
                    states[index].mouseButtonWasDown = state.mouseButtonWasDown
                    changed = true
                    resyncedCount += 1
                }
            }
            if changed {
                workflowSlots[workflowId] = states
            }
        }

        if resyncedCount > 0 {
            logger.warning("Resynced \(resyncedCount) stale hotkey key-state flag(s) after event tap recovery")
        }
    }

    /// A filter callback holds the session's input. Never wait for another thread,
    /// even when the main thread is replacing the shortcuts or tearing down the tap.
    private nonisolated func decideEventTapEvent(_ event: CGEvent, generation: UInt64) -> Bool {
        guard let input = KeyInput(event) else { return false }
#if !APPSTORE
        let microphoneSessionGeneration = observeMicrophoneTapEdge(input)
        // A lock miss may have intentionally swallowed the initial edge. The
        // rest of that physical gesture must never become native Dictation.
        if consumeDroppedSiriMicrophoneContinuation(input) {
            missedTapInput.withLock { $0.append(input) }
            return true
        }
#endif
#if APPSTORE
        DispatchQueue.main.async { [self] in
            guard eventTapHandle.generation == generation else { return }
            _ = handleEvent(input, source: .eventTap, canSuppressSubmit: false)
        }
        return false
#else
        let missed = missedTapInput.withLock { $0 }
        guard let decision = tapFilter.withLockIfAvailable({ filter in
            // A microphone press that was not dispatched must not be adopted
            // by the recognizer when the filter catches up.
            missed.forEach {
                if $0.keyCode == UnifiedHotkey.microphoneKeyCode && $0.type == .keyDown {
                    if !$0.isARepeat {
                        // This physical press was not dispatched. It cannot inherit
                        // the Siri route of a previous press whose release was missed.
                        filter.siriBlockedPress = nil
                        for index in filter.bindings.indices
                        where filter.bindings[index].hotkey.keyCode == UnifiedHotkey.microphoneKeyCode {
                            filter.bindings[index].state.resetTransientState()
                        }
                    }
                    return
                }
                if $0.keyCode == UnifiedHotkey.microphoneKeyCode && $0.type == .keyUp {
                    filter.siriBlockedPress = nil
                }
                _ = filter.matchesShortcut($0)
            }
            return filter.decide(input)
        }) else {
            missedTapInput.withLock { $0.append(input) }
            if consumeMissedSiriMicrophoneEdge(input) {
                DispatchQueue.main.async { [self] in
                    guard microphoneSessionGeneration == rawMicrophone.withLock({ $0.sessionGeneration }) else { return }
                    cancelDroppedMicrophoneSiriGesture()
                }
                return true
            }
            tapStatistics.withLockIfAvailable { $0.passedUndecided += 1 }
            return false
        }
        if !missed.isEmpty { missedTapInput.withLock { $0.removeAll() } }
        if consumeUnmatchedOwnedSiriMicrophoneContinuation(input, decision: decision) {
            DispatchQueue.main.async { [self] in
                guard microphoneSessionGeneration == rawMicrophone.withLock({ $0.sessionGeneration }) else { return }
                cancelDroppedMicrophoneSiriGesture()
            }
            return true
        }
        rememberSiriMicrophoneOwnership(input, decision: decision)

        switch decision {
        case .pass: return false
        case .consume: return true
        case .cancel, .closeFeedback, .submit, .match, .siriBlocked: break
        }
        let queuedAt = Self.requestTimestamp()
        DispatchQueue.main.async { [self] in
            logMainThreadDelay(since: queuedAt)
            // The filter already consumed this event, so it still counts if a settings change or
            // a sync restarted monitoring meanwhile, even if no new tap could be created. It is
            // dropped only while monitoring is suspended, e.g. for the shortcut recorder.
            guard eventTapHandle.generation == generation
                || eventTapHandle.currentWatchdogGeneration != nil else { return }
            if let microphoneSessionGeneration,
               microphoneSessionGeneration != rawMicrophone.withLock({ $0.sessionGeneration }) {
                return
            }
            switch decision {
            case .siriBlocked(let route, let fresh):
                // The physical press is already consumed. Cancel stale TypeWhisper
                // intent without erasing a later physical press's timestamp.
                if fresh {
                    cancelMicrophoneSiriGesture(clearRaw: false)
                    otherMicrophonePress = route
                    onBlockedMicrophoneSiriPress?()
                }

            case .match(let suppress):
                // Do not start a microphone gesture whose down event reached macOS.
                if !suppress, input.keyCode == UnifiedHotkey.microphoneKeyCode,
                   input.type == .keyDown { return }
                if !suppress {
                    queuedTapCopies.removeAll { input.timestamp - $0.timestamp > 10 }
                    queuedTapCopies.append(input)
                }
                // Submission was decided against the session at the time of the press.
                _ = handleEvent(input, source: .queuedTap, canSuppressSubmit: false)
                // Actions may change the shortcuts, so they run once the press state is stored.
                let actions = queuedTapActions
                queuedTapActions.removeAll()
                actions.forEach { $0() }
            case .cancel:
                interruptMicrophoneSiriGesture(with: input)
                cancelPendingHybridModifierHold()
                onCancelPressed?()
            case .closeFeedback:
                interruptMicrophoneSiriGesture(with: input)
                cancelPendingHybridModifierHold()
                onCloseFeedbackPressed?()
            case .submit(let session):
                interruptMicrophoneSiriGesture(with: input)
                onSubmitDictationPressed?(session)
            case .pass, .consume:
                break
            }
        }
        if case .match(let suppress) = decision { return suppress }
        if case .siriBlocked = decision { return true }
        return true
#endif
    }

    /// One line per stall: a shortcut came late because the main thread was busy.
    private func logMainThreadDelay(since queuedAt: UInt64) {
        let now = Self.requestTimestamp()
        guard now - queuedAt > 500_000_000, queuedAt > lastLoggedMainThreadDelay else { return }
        lastLoggedMainThreadDelay = now
        logger.warning("Hotkey event waited \((now - queuedAt) / 1_000_000, privacy: .public)ms for the main thread")
    }

    /// Escape, Return and the arrow keys navigate the indicator's open model menu, so they
    /// reach the menu instead of cancelling, submitting or interrupting the dictation.
    /// The release of a press that started before the menu opened still ends as it began.
    private func passesToIndicatorMenu(_ event: KeyInput) -> Bool {
        guard isIndicatorMenuOpen,
              event.type == .keyDown || event.type == .keyUp,
              Self.indicatorMenuKeyCodes.contains(event.keyCode) else {
            return false
        }
        guard event.type == .keyUp else { return true }
        if event.keyCode == Self.escapeKeyCode {
            return !isEscapeKeySuppressed
        }
        return !suppressedSubmitKeyCodes.contains(event.keyCode)
    }

    // MARK: - NSEvent Fallback

    @discardableResult
    private func handleEvent(_ event: KeyInput, source: HotkeyEventSource, canSuppressSubmit: Bool = true) -> Bool {
#if !APPSTORE
        if source == .queuedTap, event.type == .keyDown, !event.isARepeat,
           event.keyCode == UnifiedHotkey.microphoneKeyCode {
            otherMicrophonePress = nil
            // The filter accepts a fresh non-repeat down even if the previous up
            // was lost. Drop the main queue's old slot and hold timer as well;
            // otherwise this release is measured from the previous down.
            if let index = slots[.toggle]?.firstIndex(where: { $0.hotkey == .microphoneKey && $0.keyWasDown }) {
                if microphoneKeyHoldForSiri { cancelMicrophoneSiriGesture(clearRaw: false) }
                slots[.toggle]?[index].resetTransientState()
            }
        } else if source != .queuedTap, let consumed = routeOpenSiriMicrophoneEvent(event, source: source) { return consumed }
#endif
#if !APPSTORE
        // Only a suppressing tap can start a microphone press. The queued tap
        // has already made its synchronous suppression decision.
        if event.type == .keyDown, event.keyCode == UnifiedHotkey.microphoneKeyCode {
            guard source == .queuedTap
                || (source == .eventTap && canSuppressExternalKeyEvents) else { return false }
        }
#endif
        // TypeWhisper's own Cmd+V / Cmd+C is posted while the triggering shortcut can still be
        // held. It must reach the target app and must not count as that shortcut's repeat or release.
        if event.type == .keyDown || event.type == .keyUp, event.modifierFlags.contains(.command),
           event.marker
            == TextInsertionService.simulatedClipboardShortcutEventMarker {
            return false
        }
        // Auto Enter belongs to delivering the preceding transcription, not a held-key chord.
        if event.type == .keyDown || event.type == .keyUp, Self.returnKeyCodes.contains(event.keyCode),
           event.marker == TextInsertionService.simulatedReturnEventMarker { return false }
#if !APPSTORE
        interruptMicrophoneSiriGesture(with: event)
#endif
        if passesToIndicatorMenu(event) {
            return false
        }
        if event.type == .keyDown || event.type == .keyUp, Self.returnKeyCodes.contains(event.keyCode) {
            if canSuppressSubmit, event.type == .keyUp, suppressedSubmitKeyCodes.remove(event.keyCode) != nil {
                return true
            }
            if canSuppressSubmit, event.type == .keyDown {
                if suppressedSubmitKeyCodes.contains(event.keyCode) { return true }
                if let sessionID = submitOnEnterSessionID, !event.isARepeat, !matchesConfiguredHotkey(event) {
                    suppressedSubmitKeyCodes.insert(event.keyCode)
                    // Consume before the extra-key interruption check for push-to-talk.
                    performHotkeyAction(source: source) { [weak self] in
                        self?.onSubmitDictationPressed?(sessionID)
                    }
                    return true
                }
            }
        }

        // Own the entire Escape press, including repeats and key-up after cancellation.
        if event.type == .keyUp && event.keyCode == Self.escapeKeyCode && isEscapeKeySuppressed {
            isEscapeKeySuppressed = false
            return true
        }
        if event.type == .keyUp, event.keyCode == Self.escapeKeyCode, !isCancellationAvailable {
            // Disabled mode: the release of a passed-through Escape press must
            // pass through as well. Otherwise it falls into slot matching and a
            // bare-Escape toggle/workflow slot swallows it instead of the app
            // receiving it.
            return false
        }
        if event.type == .keyDown && event.keyCode == Self.escapeKeyCode {
            cancelPendingHybridModifierHold()
            if isEscapeKeySuppressed { return true }
            // A shortcut with Escape, such as Option-Escape, never means the banner.
            let isBareEscape = event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
            let closesFeedback = !isCancellationAvailable && isBareEscape && closesFeedbackOnEscape()
            if !isCancellationAvailable, !closesFeedback {
                // Nothing to cancel or close, or Disabled mode: Escape is not ours.
                // Pass it straight through to the foreground app before the
                // push-to-talk interruption check and slot matching, so it can
                // neither discard a recording nor fire a hotkey slot.
                return false
            }
            guard !event.isARepeat else { return false }

            isEscapeKeySuppressed = true
            // The press latch deduplicates fallback delivery without dropping a quick second press.
            performHotkeyAction(source: source) { [weak self] in
                if closesFeedback {
                    self?.onCloseFeedbackPressed?()
                } else {
                    self?.onCancelPressed?()
                }
            }
            return true
        }

        cancelPendingHybridModifierHoldIfInterrupted(by: event)
        signalPushToTalkInterruptionIfNeeded(for: event)
        updateCapsLockOriginTracker(for: event)
        var shouldSuppress = false

        let microphoneKeyConfigured = hasConfiguredMicrophoneKey

#if !APPSTORE
        let micOwner = microphoneOwner(for: event)
#endif

        // Global slots
        for slotType in HotkeySlotType.allCases {
            guard var states = slots[slotType] else { continue }
            for index in states.indices {
                var state = states[index]
                guard let hotkey = state.hotkey else { continue }
#if !APPSTORE
                if let micOwner, hotkey.isBareMicrophoneBinding, micOwner != .slot(slotType) { continue }
#endif
                if dictationHotkeysPaused, slotType.startsDictation {
                    state.resetTransientState()
                    states[index] = state
                    continue
                }
                // A double-tap Fn shortcut of an action fires on its second tap, not on the first press.
                let fnTriggerMode = Self.fnMode(slotType, hotkey)
                if shouldSuppressForCapsLockOrigin(event, hotkey: hotkey, keyWasDown: state.keyWasDown) {
                    state.resetTransientState()
                    states[index] = state
                    continue
                }
                let (keyDown, keyUp, isMatch) = Self.processKeyEvent(
                    event,
                    hotkey: hotkey,
                    state: &state,
                    fnTriggerMode: fnTriggerMode,
                    microphoneKeyConfigured: microphoneKeyConfigured
                )
                states[index] = state
                if shouldSuppressGlobalMatch(
                    slotType: slotType,
                    hotkey: hotkey,
                    keyDown: keyDown,
                    keyUp: keyUp,
                    isMatch: isMatch
                ) {
                    shouldSuppress = true
                }
                dispatchGlobalMatch(
                    slotType: slotType,
                    hotkey: hotkey,
                    event: event,
                    keyDown: keyDown,
                    keyUp: keyUp,
                    source: source
                )
            }
            slots[slotType] = states
        }

        // Profile slots
        for profileId in Array(profileSlots.keys) {
            guard var pState = profileSlots[profileId] else { continue }
            if dictationHotkeysPaused {
                pState.resetTransientState()
                profileSlots[profileId] = pState
                continue
            }
            if shouldSuppressForCapsLockOrigin(event, hotkey: pState.hotkey, keyWasDown: pState.keyWasDown) {
                pState.resetTransientState()
                profileSlots[profileId] = pState
                continue
            }
            var state = SlotState(hotkey: pState.hotkey, fnWasDown: pState.fnWasDown,
                                  fnComboKeyPressed: pState.fnComboKeyPressed,
                                  modifierWasDown: pState.modifierWasDown,
                                  lastDownTimestamp: pState.lastDownTimestamp, keyWasDown: pState.keyWasDown,
                                  mouseButtonWasDown: pState.mouseButtonWasDown,
                                  lastTapUpTime: pState.lastTapUpTime, tapCount: pState.tapCount)
            let (keyDown, keyUp, isMatch) = Self.processKeyEvent(
                event,
                hotkey: pState.hotkey,
                state: &state,
                fnTriggerMode: .pressThenRelease,
                microphoneKeyConfigured: microphoneKeyConfigured
            )
            pState.fnWasDown = state.fnWasDown
            pState.fnComboKeyPressed = state.fnComboKeyPressed
            pState.lastDownTimestamp = state.lastDownTimestamp
            pState.modifierWasDown = state.modifierWasDown
            pState.keyWasDown = state.keyWasDown
            pState.mouseButtonWasDown = state.mouseButtonWasDown
            pState.lastTapUpTime = state.lastTapUpTime
            pState.tapCount = state.tapCount
            profileSlots[profileId] = pState
            if isMatch { shouldSuppress = true }
            dispatchProfileMatch(
                profileId: profileId,
                hotkey: pState.hotkey,
                event: event,
                keyDown: keyDown,
                keyUp: keyUp,
                source: source
            )
        }

        // Workflow slots
        for workflowId in Array(workflowSlots.keys) {
            guard var states = workflowSlots[workflowId] else { continue }
            for index in states.indices {
                var wState = states[index]
#if !APPSTORE
                if let micOwner, wState.hotkey.isBareMicrophoneBinding, micOwner != .workflow(workflowId) { continue }
#endif
                if dictationHotkeysPaused, wState.behavior == .startDictation {
                    wState.resetTransientState()
                    states[index] = wState
                    continue
                }
                if shouldSuppressForCapsLockOrigin(event, hotkey: wState.hotkey, keyWasDown: wState.keyWasDown) {
                    wState.resetTransientState()
                    states[index] = wState
                    continue
                }
                var state = SlotState(
                    hotkey: wState.hotkey,
                    fnWasDown: wState.fnWasDown,
                    fnComboKeyPressed: wState.fnComboKeyPressed,
                    modifierWasDown: wState.modifierWasDown,
                    lastDownTimestamp: wState.lastDownTimestamp,
                    keyWasDown: wState.keyWasDown,
                    mouseButtonWasDown: wState.mouseButtonWasDown,
                    lastTapUpTime: wState.lastTapUpTime,
                    tapCount: wState.tapCount
                )
                // Like the global Toggle slot, a toggle Fn shortcut fires on release so Fn
                // combinations with other keys don't start a dictation. A held double-tap Fn
                // shortcut starts on its second press and stops when that press is released.
                let fnTriggerMode = Self.fnMode(wState)
                let releasesFnAfterOtherKey = wState.hotkey.kind == .fn
                    && !wState.hotkey.isDoubleTap
                    && wState.fnWasDown
                    && wState.fnComboKeyPressed
                    && event.type == .flagsChanged
                    && !event.modifierFlags.contains(.function)
                let (keyDown, eventKeyUp, isMatch) = Self.processKeyEvent(
                    event,
                    hotkey: wState.hotkey,
                    state: &state,
                    fnTriggerMode: fnTriggerMode,
                    microphoneKeyConfigured: microphoneKeyConfigured
                )
                wState.fnWasDown = state.fnWasDown
                wState.fnComboKeyPressed = state.fnComboKeyPressed
                wState.lastDownTimestamp = state.lastDownTimestamp
                wState.modifierWasDown = state.modifierWasDown
                wState.keyWasDown = state.keyWasDown
                wState.mouseButtonWasDown = state.mouseButtonWasDown
                wState.lastTapUpTime = state.lastTapUpTime
                wState.tapCount = state.tapCount
                states[index] = wState
                // A Fn release after another key is otherwise ignored, but a held recording
                // that this Fn press started still ends when Fn is released.
                let keyUp = eventKeyUp || (releasesFnAfterOtherKey
                    && isActive
                    && currentMode == .pushToTalk
                    && activeWorkflowId == workflowId
                    && activeWorkflowHotkey == wState.hotkey)
                if isMatch { shouldSuppress = true }
                dispatchWorkflowMatch(
                    workflowId: workflowId,
                    hotkey: wState.hotkey,
                    behavior: wState.behavior,
                    recordingMode: wState.recordingMode,
                    event: event,
                    keyDown: keyDown,
                    keyUp: keyUp,
                    source: source
                )
            }
            workflowSlots[workflowId] = states
        }

        return shouldSuppress
    }

    private func shouldSuppressGlobalMatch(
        slotType: HotkeySlotType,
        hotkey: UnifiedHotkey,
        keyDown: Bool,
        keyUp: Bool,
        isMatch: Bool
    ) -> Bool {
        guard isMatch else { return false }
        guard shouldDelayHybridModifierHold(for: slotType, hotkey: hotkey) else { return true }

        if keyDown { return isActive }
        if keyUp {
            return isActive
                && activeSlotType == .hybrid
                && activeGlobalHotkey == hotkey
                && activeDelayedHybridModifierHold
        }
        return false
    }

    private func shouldDelayHybridModifierHold(for slotType: HotkeySlotType, hotkey: UnifiedHotkey) -> Bool {
        guard slotType == .hybrid, hotkey.kind == .modifierOnly, !hotkey.isDoubleTap else {
            return false
        }
        return Self.modifierFlagForKeyCode(hotkey.keyCode) == .control
    }

    private func scheduleDelayedHybridModifierHoldStart(for hotkey: UnifiedHotkey, requestTimestamp: UInt64) {
        cancelPendingHybridModifierHold()

        pendingHybridModifierHoldGeneration &+= 1
        let generation = pendingHybridModifierHoldGeneration
        pendingHybridModifierHoldHotkey = hotkey

        let workItem = DispatchWorkItem { [weak self] in
            self?.activatePendingHybridModifierHold(generation: generation, requestTimestamp: requestTimestamp)
        }
        pendingHybridModifierHoldWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + hybridModifierHoldActivationDelay,
            execute: workItem
        )
    }

    private func activatePendingHybridModifierHold(generation: UInt64, requestTimestamp: UInt64) {
        guard generation == pendingHybridModifierHoldGeneration,
              let hotkey = pendingHybridModifierHoldHotkey else {
            return
        }
        guard !dictationHotkeysPaused,
              !isActive,
              isModifierOnlyHotkeyStillPressed(hotkey) else {
            cancelPendingHybridModifierHold()
            return
        }

        pendingHybridModifierHoldWorkItem = nil
        pendingHybridModifierHoldHotkey = nil

        activeSlotType = .hybrid
        activeGlobalHotkey = hotkey
        activeProfileId = nil
        activeWorkflowId = nil
        keyDownTime = now()
        isActive = true
        pushToTalkInterruptionSignaled = false
        activeDelayedHybridModifierHold = true
        currentMode = .pushToTalk
        let now = Self.requestTimestamp()
        let pressToActivationMs = Double(now >= requestTimestamp ? now - requestTimestamp : 0) / 1_000_000
        logger.info(
            "Hybrid modifier hold confirmed: pressToActivationMs=\(String(format: "%.1f", pressToActivationMs), privacy: .public)"
        )
        onHotkeyAction?()
        onDictationStart?(requestTimestamp)
    }

    private func cancelPendingHybridModifierHoldIfInterrupted(by event: KeyInput) {
        guard let hotkey = pendingHybridModifierHoldHotkey else { return }

        switch event.type {
        case .flagsChanged:
            if event.keyCode != hotkey.keyCode {
                cancelPendingHybridModifierHold()
            }
        case .keyDown, .otherMouseDown:
            cancelPendingHybridModifierHold()
        default:
            break
        }
    }

    private func cancelPendingHybridModifierHold() {
        pendingHybridModifierHoldWorkItem?.cancel()
        pendingHybridModifierHoldWorkItem = nil
        pendingHybridModifierHoldHotkey = nil
        pendingHybridModifierHoldGeneration &+= 1
    }

    private func isModifierOnlyHotkeyStillPressed(_ hotkey: UnifiedHotkey) -> Bool {
        guard hotkey.kind == .modifierOnly,
              let flag = Self.modifierFlagForKeyCode(hotkey.keyCode) else {
            return false
        }
        return modifierFlagsStateProvider().contains(flag)
    }

    private func updateCapsLockOriginTracker(for event: KeyInput) {
        guard event.type == .flagsChanged, event.keyCode == Self.capsLockKeyCode else { return }
        capsLockOriginSuppressionUntil = Self.eventTime(event) + Self.capsLockSuppressionWindow
    }

    private func shouldSuppressForCapsLockOrigin(
        _ event: KeyInput,
        hotkey: UnifiedHotkey,
        keyWasDown: Bool
    ) -> Bool {
        guard let until = capsLockOriginSuppressionUntil, Self.eventTime(event) < until else {
            capsLockOriginSuppressionUntil = nil
            return false
        }

        return Self.suppressedByCapsLock(event, hotkey: hotkey, keyWasDown: keyWasDown)
    }

    private static func suppressedByCapsLock(_ event: KeyInput, hotkey: UnifiedHotkey, keyWasDown: Bool) -> Bool {
        switch hotkey.kind {
        case .modifierCombo:
            return event.type == .flagsChanged
        case .keyWithModifiers:
            if event.type == .keyDown || event.type == .keyUp {
                return event.keyCode == hotkey.keyCode
            }
            if event.type == .flagsChanged {
                return keyWasDown || event.keyCode == Self.capsLockKeyCode
            }
            return false
        case .fn, .modifierOnly, .bareKey, .mouseButton:
            return false
        }
    }

    private func dispatchGlobalMatch(
        slotType: HotkeySlotType,
        hotkey: UnifiedHotkey,
        event: KeyInput,
        keyDown: Bool,
        keyUp: Bool,
        source: HotkeyEventSource
    ) {
#if !APPSTORE
        if microphoneKeyHoldForSiri, slotType == .toggle, hotkey == .microphoneKey {
            if keyDown || keyUp {
                handleMicrophoneSiriEvent(event, isDown: keyDown, source: source)
            }
            return
        }
#endif
        if keyDown, shouldDispatch(
            target: .slot(slotType),
            phase: .down,
            hotkey: hotkey,
            source: source
        ) {
            if source == .monitor {
                logFallbackMatchIfNeeded(hotkey: hotkey, source: source)
            }
            // Capture the press time before the event-tap main-queue hop so start latency includes it.
            let requestTimestamp = Self.requestTimestamp()
            performHotkeyAction(source: source) { [weak self] in
                guard let self else { return }
#if !APPSTORE
                if hotkey.keyCode == UnifiedHotkey.microphoneKeyCode {
                    guard !(slotType.startsDictation && self.dictationHotkeysPaused),
                          self.hotkeys(for: slotType).contains(hotkey) else { return }
                }
#endif
                self.handleKeyDown(slotType: slotType, hotkey: hotkey, requestTimestamp: requestTimestamp)
            }
        } else if keyUp, shouldDispatch(
            target: .slot(slotType),
            phase: .up,
            hotkey: hotkey,
            source: source
        ) {
            let releasedAt = releaseTime(event)
            performHotkeyAction(source: source, releasedHotkey: hotkey) { [weak self] in
                self?.handleKeyUp(slotType: slotType, hotkey: hotkey, releasedAt: releasedAt)
            }
        }
    }

#if !APPSTORE
    /// Consume both edges while Siri is visible or unconfirmed. Never replay a
    /// microphone key or send Escape to a different foreground application.
    private func routeOpenSiriMicrophoneEvent(_ event: KeyInput, source: HotkeyEventSource) -> Bool? {
        guard event.type == .keyDown || event.type == .keyUp,
              event.keyCode == UnifiedHotkey.microphoneKeyCode else { return nil }

        if event.type == .keyUp || event.isARepeat {
            guard otherMicrophonePress != nil else { return nil }
            // The compatibility monitor can receive the same release afterwards.
            // Keep the ownership decision until the next fresh press.
            return true
        }
        guard source == .eventTap else { return nil }
        otherMicrophonePress = nil // a new down also recovers a lost release
        guard !isActive, canHandleMicrophoneSiriGesture,
              event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty else { return nil }
        let route = microphoneSiriPanelRoute()
        guard route != .typeWhisper else { return nil }
        cancelMicrophoneSiriGesture() // invalidate any asynchronous activation from an older press
        otherMicrophonePress = route
        onBlockedMicrophoneSiriPress?()
        return true
    }

    @discardableResult
    private nonisolated func observeMicrophoneTapEdge(_ event: KeyInput) -> UInt64? {
        guard event.type == .keyDown || event.type == .keyUp,
              event.keyCode == UnifiedHotkey.microphoneKeyCode else {
            rememberMicrophoneSiriInterruption(event)
            return nil
        }
        return rawMicrophone.withLock { edge in
            if edge.enabled, event.type == .keyUp || !event.isARepeat {
                edge.down = event.type == .keyUp ? nil : event.microphoneTimestamp
                if event.type == .keyDown { edge.lastDown = event.microphoneTimestamp }
            }
            return edge.sessionGeneration
        }
    }

    private nonisolated func consumeDroppedSiriMicrophoneContinuation(_ input: KeyInput) -> Bool {
        guard input.keyCode == UnifiedHotkey.microphoneKeyCode,
              input.type == .keyDown || input.type == .keyUp else { return false }
        return rawMicrophone.withLock { edge in
            if input.type == .keyDown && !input.isARepeat {
                edge.owned = false
                edge.dropped = false
                return false
            }
            guard edge.owned && edge.dropped else { return false }
            if input.type == .keyUp { edge.owned = false; edge.dropped = false }
            return true
        }
    }

    private nonisolated func consumeMissedSiriMicrophoneEdge(_ input: KeyInput) -> Bool {
        guard input.keyCode == UnifiedHotkey.microphoneKeyCode,
              input.type == .keyDown || input.type == .keyUp else { return false }
        return rawMicrophone.withLock { edge in
            if input.type == .keyDown && !input.isARepeat {
                guard edge.filterEnabled,
                      input.modifierFlags.isDisjoint(with: [.command, .option, .shift, .control]) else { return false }
                edge.owned = true
                edge.dropped = true
                edge.down = nil
                return true
            }
            guard edge.owned else { return false }
            edge.down = nil
            edge.dropped = input.type != .keyUp
            edge.owned = input.type != .keyUp
            return true
        }
    }

    private nonisolated func consumeUnmatchedOwnedSiriMicrophoneContinuation(_ input: KeyInput, decision: TapDecision) -> Bool {
        switch decision {
        case .pass, .match(suppress: false): break
        default: return false
        }
        guard input.keyCode == UnifiedHotkey.microphoneKeyCode,
              input.type == .keyUp || (input.type == .keyDown && input.isARepeat) else { return false }
        return consumeMissedSiriMicrophoneEdge(input)
    }

    private nonisolated func rememberSiriMicrophoneOwnership(_ input: KeyInput, decision: TapDecision) {
        guard input.keyCode == UnifiedHotkey.microphoneKeyCode,
              input.type == .keyDown || input.type == .keyUp else { return }
        rawMicrophone.withLock { edge in
            if input.type == .keyDown && !input.isARepeat {
                guard edge.filterEnabled else { return }
                switch decision {
                case .siriBlocked, .match(suppress: true): edge.owned = true
                default: break
                }
            } else if input.type == .keyUp {
                edge.owned = false
                edge.dropped = false
            }
        }
    }

    // Runs on main after the filter has already decided ownership and returned.
    private func handleMicrophoneSiriEvent(_ event: KeyInput, isDown: Bool, source: HotkeyEventSource) {
        guard source == .queuedTap || (source == .eventTap && canSuppressExternalKeyEvents) else {
            cancelMicrophoneSiriGesture()
            return
        }
        let now = Self.requestTimestamp()
        let stamp = event.microphoneTimestamp
        // Never reinterpret an old queued hold as a fresh tap when main was busy.
        // The tap has already consumed both edges; discard invalid or stale intent.
        guard stamp > 0, stamp <= now, now - stamp <= 10_000_000_000 else {
            cancelMicrophoneSiriGesture(clearRaw: false)
            return
        }
        if isDown {
            guard microphoneSiriPress == nil else { return }
            microphoneSiriGeneration &+= 1
            pendingMicrophoneSiriStart = nil
            let readiness = microphoneSiriReadiness()
            microphoneSiriPress = .init(began: stamp, allowSiri: !isActive && readiness != .blocked,
                                        beganDuringOutput: readiness == .waitingForOutput)
            let epoch = microphoneSiriEpoch
            let timer = DispatchWorkItem { [weak self] in
                guard let self, self.microphoneSiriEpoch == epoch,
                      self.microphoneSiriPress?.began == stamp,
                      self.rawMicrophone.withLock({ $0.down }) == stamp else { return }
                self.handleMicrophoneSiriHold()
            }
            microphoneSiriTimer = timer
            DispatchQueue.main.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: stamp + Self.microphoneSiriHoldNanoseconds), execute: timer)
            return
        }

        guard let press = microphoneSiriPress else { return }
        microphoneSiriTimer?.cancel()
        microphoneSiriTimer = nil
        microphoneSiriWaitingForOutput = false
        microphoneSiriPress = nil
        guard !press.holdHandled, stamp >= press.began else { return }
        let long = stamp - press.began >= Self.microphoneSiriHoldNanoseconds
        let wasRecording = isActive
        let generation = microphoneSiriGeneration
        let epoch = microphoneSiriEpoch
        performHotkeyAction(source: source, releasedHotkey: .microphoneKey) { [weak self] in
            guard let self, self.microphoneSiriEpoch == epoch, self.canHandleMicrophoneSiriGesture else { return }
            if long {
                // A long release may complete an otherwise idle gesture delayed by
                // the main queue, but never resurrect a request waiting on output.
                if press.allowSiri, !press.beganDuringOutput, !self.isActive, self.microphoneSiriReadiness() == .ready {
                    self.issueMicrophoneSiri(requiresHold: false, startedAt: press.began)
                }
            } else if wasRecording {
                // Stop the existing recording without waiting on AX, but don't
                // apply the delayed toggle to a different gesture or session.
                guard self.isActive, self.microphoneSiriGeneration == generation else { return }
                self.handleKeyDown(slotType: .toggle, hotkey: .microphoneKey, requestTimestamp: stamp)
            } else if !self.isActive, self.microphoneSiriGeneration == generation, self.microphoneSiriPanelRoute() == .typeWhisper {
                self.pendingMicrophoneSiriStart = generation
                self.confirmMicrophoneSiriStart { [weak self] hidden in
                    guard let self, self.pendingMicrophoneSiriStart == generation else { return }
                    self.pendingMicrophoneSiriStart = nil
                    guard hidden, self.microphoneSiriGeneration == generation, self.canHandleMicrophoneSiriGesture,
                          !self.isActive, self.microphoneSiriPanelRoute() == .typeWhisper else { return }
                    self.handleKeyDown(slotType: .toggle, hotkey: .microphoneKey, requestTimestamp: stamp)
                }
            }
        }
    }

    private var canHandleMicrophoneSiriGesture: Bool {
        microphoneKeyHoldForSiri && !dictationHotkeysPaused
            && microphoneKeySlot == .toggle && canSuppressExternalKeyEvents
    }

    /// Rechecked on the main queue immediately before the menu button is activated.
    var canInvokeMicrophoneSiri: Bool { canHandleMicrophoneSiriGesture && !isActive }

    /// A hold is consumed even if Siri is unavailable. It never turns into a short
    /// toggle on release or takes the microphone away from a recording in progress.
    private func handleMicrophoneSiriHold() {
        guard let press = microphoneSiriPress, !press.holdHandled else { return }
        microphoneSiriPress?.holdHandled = true
        guard canInvokeMicrophoneSiri, press.allowSiri else { return }
        switch microphoneSiriReadiness() {
        case .blocked: break
        case .waitingForOutput: microphoneSiriWaitingForOutput = true
        case .ready: issueMicrophoneSiri(requiresHold: press.beganDuringOutput, startedAt: press.began)
        }
    }

    /// The dictation pipeline calls this at the output boundary, not when its
    /// visual feedback expires. No timer retries and a released key never re-arms.
    func resumePendingMicrophoneSiriHoldIfReady() {
        guard microphoneSiriWaitingForOutput else { return }
        guard canInvokeMicrophoneSiri, microphoneSiriKeyIsStillHeld else {
            microphoneSiriWaitingForOutput = false
            return
        }
        let readiness = microphoneSiriReadiness()
        guard readiness != .waitingForOutput else { return }
        microphoneSiriWaitingForOutput = false
        if readiness == .ready, let press = microphoneSiriPress {
            issueMicrophoneSiri(requiresHold: true, startedAt: press.began)
        }
    }

    var microphoneSiriKeyIsStillHeld: Bool {
        guard let press = microphoneSiriPress, press.holdHandled else { return false }
        return rawMicrophone.withLock { $0.down == press.began }
    }

    private func issueMicrophoneSiri(requiresHold: Bool, startedAt: UInt64) {
        guard microphoneSiriInputUninterrupted(since: startedAt),
              !requiresHold || microphoneSiriKeyIsStillHeld else { return }
        currentSiriRequestRequiresHold = requiresHold
        currentSiriRequestStartedAt = startedAt
        onMicrophoneKeySiriHold?()
    }

    /// Reconcile both main-actor gesture state and the matching SlotState after
    /// a consumed edge could not be dispatched by the synchronous filter.
    private func cancelDroppedMicrophoneSiriGesture() {
        cancelMicrophoneSiriGesture(clearRaw: false)
        otherMicrophonePress = nil
        if let index = slots[.toggle]?.firstIndex(where: { $0.hotkey == .microphoneKey }) {
            slots[.toggle]?[index].resetTransientState()
        }
    }

    /// Sleep and screen lock can lose the key-up without disabling the event tap.
    func invalidateMicrophoneSiriGestureForSessionChange() {
        guard microphoneKeyHoldForSiri else { return }
        rawMicrophone.withLock {
            $0.sessionGeneration &+= 1
            $0.down = nil
        }
        cancelMicrophoneSiriGesture(clearRaw: false)
        if let index = slots[.toggle]?.firstIndex(where: { $0.hotkey == .microphoneKey }) {
            slots[.toggle]?[index].resetTransientState()
        }
    }

    /// A later dictation must not inherit an intention held for a previous one.
    func abandonMicrophoneSiriOutputHold() {
        if pendingMicrophoneSiriStart != nil || microphoneSiriWaitingForOutput || microphoneSiriPress?.beganDuringOutput == true {
            cancelMicrophoneSiriGesture()
        }
    }

    private nonisolated static func isMicrophoneSiriInterruption(_ event: KeyInput) -> Bool {
        // Our own output must not invalidate a hold that is waiting for it.
        if event.type == .keyDown, event.modifierFlags.contains(.command),
           event.marker == TextInsertionService.simulatedClipboardShortcutEventMarker { return false }
        if event.type == .keyDown, returnKeyCodes.contains(event.keyCode),
           event.marker == TextInsertionService.simulatedReturnEventMarker { return false }
        return event.type == .keyDown && event.keyCode != UnifiedHotkey.microphoneKeyCode
            || event.type == .flagsChanged && !event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty
    }

    /// The tap sees even the ordinary key presses it does not queue to main.
    /// Save just the monotonic timestamp; a monitor copy of an earlier event
    /// cannot revive or invalidate a later physical microphone gesture.
    private nonisolated func rememberMicrophoneSiriInterruption(_ event: KeyInput) {
        guard Self.isMicrophoneSiriInterruption(event) else { return }
        let now = Self.requestTimestamp()
        let timestamp = event.microphoneTimestamp
        let stamp = timestamp > 0 && timestamp <= now ? timestamp : now
        rawMicrophone.withLock { edge in
            if edge.enabled { edge.lastInterruption = max(edge.lastInterruption, stamp) }
        }
    }

    func microphoneSiriInputUninterrupted(since startedAt: UInt64) -> Bool {
        rawMicrophone.withLock { $0.lastInterruption < startedAt && $0.lastDown <= startedAt }
    }

    /// A consumed interruption (Escape or Return) does not pass through handleEvent.
    /// The physical edge belongs to the tap: main may still be draining input from
    /// an older gesture when the tap has already seen a newer microphone down.
    private func interruptMicrophoneSiriGesture(with event: KeyInput) {
        guard Self.isMicrophoneSiriInterruption(event) else { return }
        rememberMicrophoneSiriInterruption(event)
        if microphoneSiriPress != nil || pendingMicrophoneSiriStart != nil {
            cancelMicrophoneSiriGesture(clearRaw: false)
        }
    }

    private func cancelMicrophoneSiriGesture(clearRaw: Bool = true) {
        pendingMicrophoneSiriStart = nil
        microphoneSiriWaitingForOutput = false
        if clearRaw { rawMicrophone.withLock { $0.down = nil } }
        microphoneSiriGeneration &+= 1
        microphoneSiriEpoch &+= 1
        microphoneSiriPress = nil
        microphoneSiriTimer?.cancel()
        microphoneSiriTimer = nil
    }
#endif

    private func dispatchProfileMatch(
        profileId: UUID,
        hotkey: UnifiedHotkey,
        event: KeyInput,
        keyDown: Bool,
        keyUp: Bool,
        source: HotkeyEventSource
    ) {
        if keyDown, shouldDispatch(
            target: .profile(profileId),
            phase: .down,
            hotkey: hotkey,
            source: source
        ) {
            if source == .monitor {
                logFallbackMatchIfNeeded(hotkey: hotkey, source: source)
            }
            performHotkeyAction(source: source) { [weak self] in
                self?.handleProfileKeyDown(profileId: profileId)
            }
        } else if keyUp, shouldDispatch(
            target: .profile(profileId),
            phase: .up,
            hotkey: hotkey,
            source: source
        ) {
            let releasedAt = releaseTime(event)
            performHotkeyAction(source: source, releasedHotkey: hotkey) { [weak self] in
                self?.handleProfileKeyUp(profileId: profileId, releasedAt: releasedAt)
            }
        }
    }

    private func dispatchWorkflowMatch(
        workflowId: UUID,
        hotkey: UnifiedHotkey,
        behavior: WorkflowHotkeyBehavior,
        recordingMode: WorkflowHotkeyRecordingMode,
        event: KeyInput,
        keyDown: Bool,
        keyUp: Bool,
        source: HotkeyEventSource
    ) {
        let isTextProcessingModifierRelease = behavior != .startDictation
            && keyUp
            && event.type == .flagsChanged
            && hotkey.kind == .keyWithModifiers
        if keyDown, shouldDispatch(
            target: .workflow(workflowId),
            phase: .down,
            hotkey: hotkey,
            source: source
        ) {
            if source == .monitor {
                logFallbackMatchIfNeeded(hotkey: hotkey, source: source)
            }
            performHotkeyAction(source: source) { [weak self] in
                self?.handleWorkflowKeyDown(
                    workflowId: workflowId,
                    hotkey: hotkey,
                    behavior: behavior,
                    recordingMode: recordingMode
                )
            }
        } else if keyUp, !isTextProcessingModifierRelease, shouldDispatch(
            target: .workflow(workflowId),
            phase: .up,
            hotkey: hotkey,
            source: source
        ) {
            let releasedAt = releaseTime(event)
            performHotkeyAction(source: source, releasedHotkey: hotkey) { [weak self] in
                self?.handleWorkflowKeyUp(workflowId: workflowId, hotkey: hotkey, behavior: behavior, releasedAt: releasedAt)
            }
        }
    }

    private func performHotkeyAction(
        source: HotkeyEventSource,
        releasedHotkey: UnifiedHotkey? = nil,
        _ action: @escaping @Sendable () -> Void
    ) {
        // Fallback releases must follow any queued tap start. A queued tap
        // itself keeps its ordering by running actions after storing press state.
        switch source {
        case .eventTap:
            DispatchQueue.main.async(execute: action)
        case .queuedTap:
            queuedTapActions.append(action)
#if !APPSTORE
        case .monitor where releasedHotkey?.keyCode == UnifiedHotkey.microphoneKeyCode:
            DispatchQueue.main.async(execute: action)
#endif
        case .monitor, .carbon:
            action()
        }
    }

    private func matchesConfiguredHotkey(_ event: KeyInput) -> Bool {
        func matches(_ hotkey: UnifiedHotkey, keyWasDown: Bool) -> Bool {
            Self.detectKeyEvent(event, hotkey: hotkey, fnWasDown: false,
                           modifierWasDown: false, keyWasDown: keyWasDown) != .none
        }
        for slotType in HotkeySlotType.allCases {
            if dictationHotkeysPaused && slotType.startsDictation { continue }
            for state in slots[slotType] ?? [] {
                if let hotkey = state.hotkey, matches(hotkey, keyWasDown: state.keyWasDown) { return true }
            }
        }
        if !dictationHotkeysPaused,
           profileSlots.values.contains(where: { matches($0.hotkey, keyWasDown: $0.keyWasDown) }) {
            return true
        }
        return workflowSlots.values.contains { states in
            states.contains {
                !(dictationHotkeysPaused && $0.behavior == .startDictation)
                    && matches($0.hotkey, keyWasDown: $0.keyWasDown)
            }
        }
    }

    private func signalPushToTalkInterruptionIfNeeded(for event: KeyInput) {
        guard discardPushToTalkRecordingOnExtraKeyPress,
              !pushToTalkInterruptionSignaled,
              isActive,
              activeSlotType == .pushToTalk,
              activeProfileId == nil,
              event.type == .keyDown,
              let hotkey = activeWorkflowId == nil ? activeGlobalHotkey : activeWorkflowHotkey,
              isExtraKeyDuringActivePushToTalk(event, hotkey: hotkey) else {
            return
        }

        pushToTalkInterruptionSignaled = true
        onPushToTalkInterruption?()
    }

    private func isExtraKeyDuringActivePushToTalk(_ event: KeyInput, hotkey: UnifiedHotkey) -> Bool {
        switch hotkey.kind {
        case .modifierCombo, .modifierOnly, .fn:
            return true
        case .keyWithModifiers, .bareKey:
            return event.keyCode != hotkey.keyCode
        case .mouseButton:
            return false
        }
    }

    private func shouldDispatch(
        target: HotkeyDispatchKey.Target,
        phase: HotkeyDispatchPhase,
        hotkey: UnifiedHotkey,
        source: HotkeyEventSource
    ) -> Bool {
#if !APPSTORE
        // No Carbon or monitor presses to deduplicate. The press latch handles
        // repeats and releases; a second distinct press may be a quick stop.
        if hotkey.keyCode == UnifiedHotkey.microphoneKeyCode { return true }
#endif

        let now = Date()
        recentEventTapDispatches = recentEventTapDispatches.filter {
            now.timeIntervalSince($0.value) < Self.monitorDedupWindow
        }

        let dispatchKey = HotkeyDispatchKey(target: target, phase: phase, hotkey: hotkey)
#if APPSTORE
        if source == .carbon, isExpectedCarbonCopy(dispatchKey, now: now) {
            return false
        }
#endif
        // The filter hands over each press once. After a stall, several real presses arrive
        // within the window, which only recognizes copies from another source.
        let isNextQueuedPress = source == .queuedTap && phase == .down && queuedTapPresses.contains(dispatchKey)
        if !isNextQueuedPress, let recentDispatch = recentEventTapDispatches[dispatchKey],
           now.timeIntervalSince(recentDispatch) < Self.monitorDedupWindow {
            return false
        }

        recentEventTapDispatches[dispatchKey] = now
        if phase == .down {
            if source == .queuedTap {
                queuedTapPresses.insert(dispatchKey)
                // The release of this press is a new one as well.
                recentEventTapDispatches[HotkeyDispatchKey(target: target, phase: .up, hotkey: hotkey)] = nil
            } else {
                queuedTapPresses.remove(dispatchKey)
            }
        }
#if APPSTORE
        if source == .eventTap {
            expectedCarbonCopies[dispatchKey] = pendingCarbonCopies(of: dispatchKey, now: now) + [now]
        }
#endif
        return true
    }

#if APPSTORE
    private func pendingCarbonCopies(of dispatchKey: HotkeyDispatchKey, now: Date) -> [Date] {
        (expectedCarbonCopies[dispatchKey] ?? []).filter {
            now.timeIntervalSince($0) < Self.carbonCopyLifetime
        }
    }

    /// Whether Carbon reports a press or release that the event tap already handled.
    private func isExpectedCarbonCopy(_ dispatchKey: HotkeyDispatchKey, now: Date) -> Bool {
        let copies = pendingCarbonCopies(of: dispatchKey, now: now)
        expectedCarbonCopies[dispatchKey] = Array(copies.dropFirst())
        if dispatchKey.phase == .down {
            // Carbon reports in order, so a release from before this press can no longer follow.
            // Some are left over: the event tap reports two releases when the modifier is
            // released before the key, Carbon only one.
            let pressedAt = copies.first ?? now
            let release = HotkeyDispatchKey(target: dispatchKey.target, phase: .up, hotkey: dispatchKey.hotkey)
            expectedCarbonCopies[release]?.removeAll { $0 < pressedAt }
        }
        return !copies.isEmpty
    }
#endif

    private func logFallbackMatchIfNeeded(hotkey: UnifiedHotkey, source: HotkeyEventSource) {
        guard source == .monitor, eventTap != nil, hotkey.mouseButton == nil else { return }
        logger.info("Matched hotkey via NSEvent compatibility fallback: \(Self.displayName(for: hotkey), privacy: .public)")
    }

    /// Return and Escape presses that TypeWhisper consumed stay latched until their release.
    private func releaseStaleSuppressionLatches() {
        suppressedSubmitKeyCodes = suppressedSubmitKeyCodes.filter { keyStateProvider($0) }
        if isEscapeKeySuppressed, !keyStateProvider(Self.escapeKeyCode) {
            isEscapeKeySuppressed = false
        }
    }

    private func recoverReleasedActiveHotkeyAfterEventTapDisable() {
        releaseStaleSuppressionLatches()
        guard isActive, currentMode == .pushToTalk else { return }
        if let workflowId = activeWorkflowId {
            guard let hotkey = activeWorkflowHotkey, !isHotkeyPhysicallyHeld(hotkey) else { return }
            // A lost release has no timestamp. For a hybrid shortcut before the
            // threshold, retain toggle behavior; after it, stop conservatively rather
            // than risk a runaway recording based on an unknowable physical release time.
            handleWorkflowKeyUp(workflowId: workflowId, behavior: .startDictation)
            return
        }
        guard activeProfileId == nil,
              activeWorkflowId == nil,
              let slotType = activeSlotType,
              let hotkey = activeGlobalHotkey,
              !isHotkeyPhysicallyHeld(hotkey) else {
            return
        }

        logger.warning(
            "Recovering active dictation after CGEventTap disable; hotkey is no longer pressed: \(Self.displayName(for: hotkey), privacy: .public)"
        )
        handleKeyUp(slotType: slotType)
    }

    private func isHotkeyPhysicallyHeld(_ hotkey: UnifiedHotkey) -> Bool {
        switch hotkey.kind {
        case .fn:
            return modifierFlagsStateProvider().contains(.function)
        case .modifierOnly:
            guard let flag = Self.modifierFlagForKeyCode(hotkey.keyCode) else { return false }
            let flags = modifierFlagsStateProvider()
            // The device-dependent bit tells the left key from the right one;
            // the generic family flag is only a fallback when the state snapshot
            // carries no device bits at all.
            return Self.specificModifierKeyIsDown(flags: flags, keyCode: hotkey.keyCode, genericFlag: flag)
                ?? flags.contains(flag)
        case .modifierCombo:
            return Self.isAnyRequiredModifierHeld(hotkey, flags: modifierFlagsStateProvider())
        case .keyWithModifiers, .bareKey:
            return keyStateProvider(hotkey.keyCode)
        case .mouseButton:
            guard let button = hotkey.mouseButton else { return false }
            return mouseButtonStateProvider(button)
        }
    }

    /// Once a modifier combination starts, it stays held until its final required
    /// modifier is released. Recovery and normal event handling share this rule.
    private nonisolated static func isAnyRequiredModifierHeld(
        _ hotkey: UnifiedHotkey,
        flags: NSEvent.ModifierFlags
    ) -> Bool {
        var remainingFlags = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
        for keyCode in hotkey.modifierKeyCodes {
            guard let flag = modifierFlagForKeyCode(keyCode) else { continue }
            if specificModifierKeyIsDown(flags: flags, keyCode: keyCode, genericFlag: flag)
                ?? flags.contains(flag) {
                return true
            }
            remainingFlags.remove(flag)
        }
        // Includes Fn, which has no left/right device bit, and generic combos.
        return !flags.intersection(remainingFlags).isEmpty
    }

    private nonisolated static func supportsCarbonHotkey(_ hotkey: UnifiedHotkey) -> Bool {
        guard hotkey.keyCode != UnifiedHotkey.microphoneKeyCode else { return false }
#if APPSTORE
        // Carbon consumes the key, which a listen-only tap cannot, and needs no permission.
        if hotkey.kind == .bareKey, !hotkey.isDoubleTap, hotkey.mouseButton == nil {
            return true
        }
#endif
        return hotkey.kind == .keyWithModifiers
            && !hotkey.isDoubleTap
            && hotkey.mouseButton == nil
            && carbonModifierFlags(for: hotkey) != 0
    }

    private nonisolated static func carbonModifierFlags(for hotkey: UnifiedHotkey) -> UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
        var carbonFlags: UInt32 = 0
        if flags.contains(.command) { carbonFlags |= UInt32(cmdKey) }
        if flags.contains(.option) { carbonFlags |= UInt32(optionKey) }
        if flags.contains(.control) { carbonFlags |= UInt32(controlKey) }
        if flags.contains(.shift) { carbonFlags |= UInt32(shiftKey) }
        if flags.contains(.function) { carbonFlags |= UInt32(kEventKeyModifierFnMask) }
        return carbonFlags
    }

#if DEBUG
    func setHotkeyForTesting(_ hotkey: UnifiedHotkey, for slotType: HotkeySlotType) {
        cancelPendingHybridModifierHold()
        slots[slotType] = [SlotState(hotkey: hotkey)]
        refreshTapBindings()
    }

    func setHotkeysForTesting(_ hotkeys: [UnifiedHotkey], for slotType: HotkeySlotType) {
        cancelPendingHybridModifierHold()
        slots[slotType] = Self.uniqueHotkeys(hotkeys).map { SlotState(hotkey: $0) }
        refreshTapBindings()
    }

    func loadHotkeysForTesting() {
        loadHotkeys()
    }

#if !APPSTORE
    func observePendingMicrophoneEventForTesting(_ event: NSEvent) {
        observeMicrophoneTapEdge(KeyInput(event))
    }
#endif

    @discardableResult
    func processEventForTesting(_ event: NSEvent, source: HotkeyEventSource) -> Bool {
#if !APPSTORE
        if source == .eventTap { observePendingMicrophoneEventForTesting(event) }
#endif
        return handleEvent(KeyInput(event), source: source)
    }

    func processGlobalEventForTesting(_ event: NSEvent) {
        handleGlobalMonitorEvent(event)
    }

    var isEventTapEnabledForTesting: Bool { eventTapHandle.isEnabled }

    /// Runs the callback without installing a tap or posting a global event.
    nonisolated func decideEventTapEventForTesting(_ event: CGEvent) -> Bool {
        decideEventTapEvent(event, generation: eventTapHandle.generation)
    }

    nonisolated func withTapFilterLockedForTesting(_ work: @Sendable () -> Void) {
        tapFilter.withLock { _ in work() }
    }

    /// Handles a disable report from macOS, as the tap callback does on the watchdog queue.
    nonisolated func reportEventTapDisableForTesting(byTimeout: Bool) -> EventTapReenableBackoff.Outcome {
        reenableEventTapAfterSystemDisable(byTimeout: byTimeout, generation: eventTapHandle.generation)
    }

    func installWatchdogTapForTesting(_ tap: CFMachPort) {
        tearDownMonitor()
        eventTapHandle.store(tap)
        startEventTapWatchdog(interval: 0.02)
    }

    var isEventTapWatchdogActiveForTesting: Bool {
        eventTapWatchdogTimer != nil
    }

    func runEventTapWatchdogTickForTesting() {
        guard let generation = eventTapHandle.currentWatchdogGeneration else { return }
        eventTapWatchdogTick(generation: generation)
    }

    func capturedWatchdogTickForTesting() -> @Sendable () -> Void {
        let generation = eventTapHandle.currentWatchdogGeneration
        return { [weak self] in
            guard let generation else { return }
            self?.eventTapWatchdogTick(generation: generation)
        }
    }

    func processLocalEventForTesting(_ event: NSEvent) -> NSEvent? {
        handleLocalMonitorEvent(event)
    }

    func recoverReleasedActiveHotkeyAfterEventTapDisableForTesting() {
        recoverReleasedActiveHotkeyAfterEventTapDisable()
    }

    func resyncHotkeyStateAfterEventTapRecoveryForTesting() {
        resyncHotkeyStateAfterEventTapRecovery()
    }

    func needsMouseEventMonitoringForTesting() -> Bool {
        needsMouseEventMonitoring
    }

    func needsSuppressingMouseEventTapForTesting() -> Bool {
        needsSuppressingMouseEventTap
    }

    static func suppressingEventTapMaskForTesting(includeMouse: Bool = false) -> CGEventMask {
        suppressingEventTapMask(includeMouse: includeMouse)
    }

    static func eventTapPlacementForTesting() -> CGEventTapPlacement {
        hotkeyEventTapPlacement
    }

    static func supportsCarbonHotkeyForTesting(_ hotkey: UnifiedHotkey) -> Bool {
        supportsCarbonHotkey(hotkey)
    }

    static func carbonModifierFlagsForTesting(_ hotkey: UnifiedHotkey) -> UInt32 {
        carbonModifierFlags(for: hotkey)
    }

    @MainActor
    func performMeetingCountdownActionForTesting() {
        meetingCountdownAction.withLock { $0 }?.action()
    }

    func hasMeetingCountdownActionForTesting() -> Bool {
        meetingCountdownAction.withLock { $0 != nil }
    }

    func queueMeetingCountdownActionForTesting() -> Task<Void, Never>? {
        guard let registrationID = meetingCountdownAction.withLock({ $0?.id }) else {
            return nil
        }
        return enqueueMeetingCountdownAction(registrationID: registrationID)
    }

    func processCarbonHotkeyForTesting(
        slotType: HotkeySlotType,
        hotkey: UnifiedHotkey,
        isPressed: Bool
    ) {
        let registration = CarbonHotkeyRegistration(
            id: 1,
            target: .slot(slotType),
            hotkey: hotkey,
            ref: nil
        )
        handleCarbonHotkey(registration: registration, phase: isPressed ? .down : .up)
    }

    func processCarbonWorkflowHotkeyForTesting(
        workflowId: UUID,
        hotkey: UnifiedHotkey,
        behavior: WorkflowHotkeyBehavior,
        recordingMode: WorkflowHotkeyRecordingMode = .hybrid,
        isPressed: Bool
    ) {
        let registration = CarbonHotkeyRegistration(
            id: 1,
            target: .workflow(workflowId, behavior, recordingMode),
            hotkey: hotkey,
            ref: nil
        )
        handleCarbonHotkey(registration: registration, phase: isPressed ? .down : .up)
    }
#endif

    private enum KeyEventResult {
        case none
        case down
        case up
        case repeatDown
        case modifierRelease // Modifiers no longer match, but key is still physically down
    }

    private static func processKeyEvent(
        _ event: KeyInput,
        hotkey: UnifiedHotkey,
        state: inout SlotState,
        fnTriggerMode: FnTriggerMode,
        microphoneKeyConfigured: Bool
    ) -> (keyDown: Bool, keyUp: Bool, shouldSuppress: Bool) {
#if APPSTORE
        // A synced or imported direct-edition binding cannot become active in
        // the listen-only edition, even if it reaches this matcher.
        guard hotkey.keyCode != UnifiedHotkey.microphoneKeyCode else { return (false, false, false) }
#else
        // Old/imported preferences can contain both bindings. Preserve them on disk,
        // but do not start a new Fn action before seeing whether F5 follows.
        // An already-held Fn still gets its release.
        if microphoneKeyConfigured, hotkey.isFn, !state.fnWasDown, event.type == .flagsChanged,
           event.modifierFlags.contains(.function) {
            return (false, false, false)
        }
#endif
        // A busy main queue may deliver two distant presses in the same turn.
        // Measure the gesture at the keyboard, just as the filter does.
        let gestureTime = eventTime(event)
        // A compatibility-monitor copy can arrive after recovery cleared the
        // held state and after the dispatch dedup window expired. The original
        // event timestamp still identifies the press across every binding kind.
        if event.timestamp > 0, state.lastDownTimestamp == event.timestamp {
            let isPressCopy: Bool
            switch hotkey.kind {
            case .mouseButton:
                isPressCopy = event.type == .otherMouseDown && event.buttonNumber == Int(hotkey.mouseButton ?? 0)
            case .keyWithModifiers, .bareKey:
                isPressCopy = event.type == .keyDown && event.keyCode == hotkey.keyCode
            case .fn:
                isPressCopy = event.type == .flagsChanged && event.modifierFlags.contains(.function)
            case .modifierOnly:
                isPressCopy = event.type == .flagsChanged && event.keyCode == hotkey.keyCode
            case .modifierCombo:
                isPressCopy = event.type == .flagsChanged
            }
            if isPressCopy {
                let suppress = hotkey.mouseButton.map(Self.shouldSuppressMouseButtonHotkey) ?? true
                return (false, false, suppress)
            }
        }

        // Mouse button hotkeys - self-contained path (no modifier interplay)
        if hotkey.kind == .mouseButton {
            guard event.type == .otherMouseDown || event.type == .otherMouseUp else {
                return (false, false, false)
            }
            guard let button = hotkey.mouseButton, event.buttonNumber == Int(button) else {
                return (false, false, false)
            }
            let shouldSuppress = Self.shouldSuppressMouseButtonHotkey(button)

            let isDown = event.type == .otherMouseDown
            let wasDown = state.mouseButtonWasDown

            if isDown && !wasDown {
                state.mouseButtonWasDown = true
                state.lastDownTimestamp = event.timestamp
                guard hotkey.isDoubleTap else { return (true, false, shouldSuppress) }
                if state.tapCount == 1,
                   let lastUp = state.lastTapUpTime,
                   (0..<Self.doubleTapThreshold).contains(gestureTime - lastUp) {
                    state.tapCount = 2
                    state.lastTapUpTime = nil
                    return (true, false, shouldSuppress)
                } else {
                    state.tapCount = 0
                    state.lastTapUpTime = nil
                    return (false, false, shouldSuppress)
                }
            } else if !isDown && wasDown {
                state.mouseButtonWasDown = false
                guard hotkey.isDoubleTap else { return (false, true, shouldSuppress) }
                if state.tapCount == 2 {
                    state.tapCount = 0
                    return (false, true, shouldSuppress)
                } else {
                    state.tapCount = 1
                    state.lastTapUpTime = gestureTime
                    return (false, false, shouldSuppress)
                }
            }
            return (false, false, shouldSuppress)
        }

        // Fn hotkeys can run in three modes:
        // - releaseOnly: keep current toggle behavior (start on release)
        // - pressThenRelease: Hybrid/PTT/profiles should start on press and stop on release
        // - secondPressThenRelease: a held double tap starts on the second press, stops on its release
        if hotkey.kind == .fn {
            switch fnTriggerMode {
            case .secondPressThenRelease:
                if state.fnWasDown && event.type == .keyDown {
                    state.fnComboKeyPressed = true
                    return (false, false, false)
                }
                guard event.type == .flagsChanged else { return (false, false, false) }
                let fnDown = event.modifierFlags.contains(.function)
                if fnDown, !state.fnWasDown {
                    state.fnWasDown = true
                    state.lastDownTimestamp = event.timestamp
                    state.fnComboKeyPressed = false
                    if state.tapCount == 1,
                       let lastUp = state.lastTapUpTime,
                       (0..<Self.doubleTapThreshold).contains(gestureTime - lastUp) {
                        state.tapCount = 2
                        state.lastTapUpTime = nil
                        return (true, false, true)
                    }
                    state.tapCount = 0
                    state.lastTapUpTime = nil
                    return (false, false, true)
                }
                guard !fnDown, state.fnWasDown else { return (false, false, false) }
                state.fnWasDown = false
                let wasComboed = state.fnComboKeyPressed
                state.fnComboKeyPressed = false
                // The second tap's release ends the hold, even after another key was pressed with Fn.
                if state.tapCount == 2 {
                    state.tapCount = 0
                    return (false, true, true)
                }
                if wasComboed {
                    state.tapCount = 0
                    return (false, false, false)
                }
                state.tapCount = 1
                state.lastTapUpTime = gestureTime
                return (false, false, true)

            case .pressThenRelease:
                if state.fnWasDown && event.type == .keyDown {
                    state.fnComboKeyPressed = true
                    return (false, false, false)
                }

                guard event.type == .flagsChanged else {
                    return (false, false, false)
                }

                let fnDown = event.modifierFlags.contains(.function)
                if fnDown, !state.fnWasDown {
                    state.fnWasDown = true
                    state.lastDownTimestamp = event.timestamp
                    state.fnComboKeyPressed = false
                    return (true, false, true)
                }
                guard !fnDown, state.fnWasDown else {
                    return (false, false, false)
                }
                state.fnWasDown = false
                let wasComboed = state.fnComboKeyPressed
                state.fnComboKeyPressed = false
                if wasComboed { return (false, false, false) }
                if hotkey.isDoubleTap {
                    return (false, false, true)
                }
                return (false, true, true)

            case .releaseOnly:
                if state.fnWasDown && event.type == .keyDown {
                    state.fnComboKeyPressed = true
                    return (false, false, false)
                }
                guard event.type == .flagsChanged else { return (false, false, false) }
                let fnDown = event.modifierFlags.contains(.function)
                if fnDown, !state.fnWasDown {
                    state.fnWasDown = true
                    state.lastDownTimestamp = event.timestamp
                    state.fnComboKeyPressed = false
                    return (false, false, false)
                }
                guard !fnDown, state.fnWasDown else { return (false, false, false) }
                state.fnWasDown = false
                let wasComboed = state.fnComboKeyPressed
                state.fnComboKeyPressed = false
                if wasComboed { return (false, false, false) }
                guard hotkey.isDoubleTap else { return (true, false, true) }
                if state.tapCount == 1,
                   let lastUp = state.lastTapUpTime,
                   (0..<Self.doubleTapThreshold).contains(gestureTime - lastUp) {
                    state.tapCount = 0
                    state.lastTapUpTime = nil
                    return (true, false, true)
                }
                state.tapCount = 1
                state.lastTapUpTime = gestureTime
                return (false, false, true)
            }
        }

        let result = detectKeyEvent(
            event, hotkey: hotkey,
            fnWasDown: state.fnWasDown,
            modifierWasDown: state.modifierWasDown,
            keyWasDown: state.keyWasDown
        )

        if result == .down {
            state.lastDownTimestamp = event.timestamp
        }

        let value: Bool?
        switch result {
        case .down, .repeatDown, .modifierRelease: value = true
        case .up: value = false
        case .none: value = nil
        }

        if let value {
            switch hotkey.kind {
            case .fn: state.fnWasDown = value
            case .modifierOnly, .modifierCombo: state.modifierWasDown = value
            case .keyWithModifiers, .bareKey: state.keyWasDown = value
            case .mouseButton: state.mouseButtonWasDown = value
            }
        }

        let rawKeyDown = result == .down
        let rawKeyUp = result == .up || result == .modifierRelease
        let isMatch = result != .none

        // For non-double-tap hotkeys, pass through directly
        guard hotkey.isDoubleTap else {
            return (rawKeyDown, rawKeyUp, isMatch)
        }

        // Double-tap state machine: layer on top of single-tap detection
        if rawKeyDown {
            if state.tapCount == 1,
               let lastUp = state.lastTapUpTime,
               (0..<Self.doubleTapThreshold).contains(gestureTime - lastUp) {
                // Second tap within threshold - fire
                state.tapCount = 2
                state.lastTapUpTime = nil
                return (true, false, true)
            } else {
                // First tap (or threshold expired) - don't fire yet
                state.tapCount = 0
                state.lastTapUpTime = nil
                return (false, false, true)
            }
        }

        if result == .repeatDown {
            // Suppress repeats if we are in the middle of a double-tap or it's already active
            return (false, false, true)
        }

        if rawKeyUp {
            if state.tapCount == 2 {
                // Release after second tap - real keyUp
                state.tapCount = 0
                return (false, true, true)
            } else {
                // Release after first tap - start waiting for second
                state.tapCount = 1
                state.lastTapUpTime = gestureTime
                return (false, false, true)
            }
        }

        return (false, false, false)
    }

    /// Generic key event detection: returns a KeyEventResult for a given hotkey configuration.
    private static func detectKeyEvent(
        _ event: KeyInput,
        hotkey: UnifiedHotkey,
        fnWasDown: Bool,
        modifierWasDown: Bool,
        keyWasDown: Bool
    ) -> KeyEventResult {
#if APPSTORE
        guard hotkey.keyCode != UnifiedHotkey.microphoneKeyCode else { return .none }
#else
        if hotkey.keyCode == UnifiedHotkey.microphoneKeyCode {
            guard event.type == .keyDown || event.type == .keyUp,
                  event.keyCode == hotkey.keyCode else { return .none }
            if event.type == .keyUp { return keyWasDown ? .up : .none }
            if keyWasDown { return .repeatDown }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard !event.isARepeat, modifiers.rawValue == hotkey.modifierFlags else { return .none }
            return .down
        }

#endif
        switch hotkey.kind {
        case .fn:
            guard event.type == .flagsChanged else { return .none }
            let fnDown = event.modifierFlags.contains(.function)
            if fnDown, !fnWasDown { return .down }
            if !fnDown, fnWasDown { return .up }
            if fnDown, fnWasDown { return .repeatDown }

        case .modifierOnly:
            guard event.type == .flagsChanged, event.keyCode == hotkey.keyCode else { return .none }
            let flag = Self.modifierFlagForKeyCode(hotkey.keyCode)
            guard let flag else { return .none }
            // Prefer the device-dependent bit for this specific key: the generic family
            // flag stays set while the sibling key (e.g. left Option for a right-Option
            // hotkey) is held, which previously misread this key's release as a repeat.
            let specificIsDown = Self.specificModifierKeyIsDown(flags: event.modifierFlags, keyCode: hotkey.keyCode, genericFlag: flag)
            let isDown = specificIsDown ?? event.modifierFlags.contains(flag)
            if isDown, !modifierWasDown { return .down }
            if !isDown, modifierWasDown { return .up }
            if isDown, modifierWasDown {
                // A flagsChanged event for this keyCode only fires when this key
                // transitions. Seeing it "down" while our state already says down
                // means the release was lost (e.g. the event tap was disabled by
                // a main-thread stall mid-gesture). When the device bit confirms
                // the key is really down, treat it as a fresh press so the hotkey
                // is not silently swallowed.
                return specificIsDown == true ? .down : .repeatDown
            }

        case .modifierCombo:
            guard event.type == .flagsChanged else { return .none }
            let requiredFlags = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
            let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
            let current = event.modifierFlags.intersection(relevantMask)
            let activeModifierKeyCodes = Self.modifierKeyCodes(from: event.modifierFlags)
            let physicalModifiersMatch = hotkey.modifierKeyCodes.isEmpty
                || activeModifierKeyCodes == hotkey.modifierKeyCodes
            let allDown = current == requiredFlags && physicalModifiersMatch
            let anyRequiredStillDown = Self.isAnyRequiredModifierHeld(hotkey, flags: event.modifierFlags)
            if allDown, !modifierWasDown { return .down }
            if allDown, modifierWasDown { return .repeatDown }
            if modifierWasDown {
                return anyRequiredStillDown ? .repeatDown : .up
            }

        case .keyWithModifiers:
            let requiredFlags = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
            let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
            let currentRelevant = event.modifierFlags.intersection(relevantMask)

            if event.type == .keyDown, event.keyCode == hotkey.keyCode {
                if currentRelevant == requiredFlags {
                    return keyWasDown ? .repeatDown : .down
                } else if keyWasDown {
                    return .repeatDown // Modifiers released but key held -> still ours
                }
            } else if event.type == .keyUp, event.keyCode == hotkey.keyCode {
                if keyWasDown { return .up }
            } else if event.type == .flagsChanged, keyWasDown {
                if !currentRelevant.contains(requiredFlags) {
                    return .modifierRelease
                }
            }

        case .bareKey:
            guard event.keyCode == hotkey.keyCode else { return .none }
            // A release ends a press that was already accepted, even if a modifier is held now.
            if event.type == .keyUp, keyWasDown { return .up }
            let ignoredModifiers: NSEvent.ModifierFlags = [.command, .option, .control]
            if !event.modifierFlags.intersection(ignoredModifiers).isEmpty { return .none }

            if event.type == .keyDown {
                return keyWasDown ? .repeatDown : .down
            }
            if event.type == .keyUp {
                return .up
            }

        case .mouseButton:
            return .none // Handled directly in processKeyEvent
        }
        return .none
    }

    // MARK: - Key Down / Up (Global Slots)

    private func handleKeyDown(
        slotType: HotkeySlotType,
        hotkey: UnifiedHotkey,
        requestTimestamp: UInt64 = HotkeyService.requestTimestamp()
    ) {
#if APPSTORE
        if slotType.startsDictation, hotkey == serviceHotkey, onServiceHotkeyPress?() == false { return }
#endif
        // A bare Control press may belong to an unrelated shortcut. Report the
        // delayed action only after its hold is confirmed, before recording starts.
        if isActive || !shouldDelayHybridModifierHold(for: slotType, hotkey: hotkey) {
            onHotkeyAction?()
        }
        if slotType == .promptPalette {
            onPromptPaletteToggle?()
            return
        }
        if slotType == .recentTranscriptions {
            onRecentTranscriptionsToggle?()
            return
        }
        if slotType == .copyLastTranscription {
            onCopyLastTranscription?()
            return
        }
        if slotType == .pasteLastTranscription {
            onPasteLastTranscription?()
            return
        }
        if slotType == .undoLastDictation {
            onUndoLastDictation?()
            return
        }
        if slotType == .restoreRawTranscript {
            onRestoreRawTranscript?()
            return
        }
        if slotType == .correctLastDictation {
            onCorrectLastDictation?()
            return
        }
        if slotType == .askHistory {
            onAskHistoryToggle?()
            return
        }
        if slotType == .moduleAction {
            if let id = moduleActionByHotkey[hotkey] {
                onModuleHotkeyAction?(id)
            }
            return
        }
        if slotType == .recorderToggle {
            onRecorderToggle?()
            return
        }

        if !isActive, shouldDelayHybridModifierHold(for: slotType, hotkey: hotkey) {
            // Report the physical press time so start latency logs include the hold delay.
            scheduleDelayedHybridModifierHoldStart(for: hotkey, requestTimestamp: requestTimestamp)
            return
        }

        if isActive {
            // Any hotkey stops active recording
            isActive = false
            activeSlotType = nil
            activeGlobalHotkey = nil
            activeProfileId = nil
            activeWorkflowId = nil
            currentMode = nil
            keyDownTime = nil
            pushToTalkInterruptionSignaled = false
            activeDelayedHybridModifierHold = false
            onDictationStop?()
        } else {
            activeSlotType = slotType
            activeGlobalHotkey = hotkey
            activeProfileId = nil
            activeWorkflowId = nil
            keyDownTime = now()
            isActive = true
            pushToTalkInterruptionSignaled = false
            activeDelayedHybridModifierHold = false
            currentMode = slotType == .toggle ? .toggle : .pushToTalk
            onDictationStart?(requestTimestamp)
        }
    }

    private func handleKeyUp(slotType: HotkeySlotType, hotkey: UnifiedHotkey? = nil, releasedAt: Date? = nil) {
#if APPSTORE
        if slotType.startsDictation, let hotkey, hotkey == serviceHotkey { onServiceHotkeyRelease?() }
#endif
        if slotType == .hybrid, pendingHybridModifierHoldWorkItem != nil {
            cancelPendingHybridModifierHold()
            return
        }

        guard isActive, slotType == activeSlotType, activeProfileId == nil, activeWorkflowId == nil else { return }
        // A slot can hold several shortcuts; only the one that started the recording ends it.
        if let hotkey, let activeGlobalHotkey, hotkey != activeGlobalHotkey { return }

        switch slotType {
        case .hybrid:
            guard let downTime = keyDownTime else { return }
            if (releasedAt ?? now()).timeIntervalSince(downTime) < Self.toggleThreshold {
                currentMode = .toggle
                activeDelayedHybridModifierHold = false
            } else {
                isActive = false
                activeSlotType = nil
                activeGlobalHotkey = nil
                currentMode = nil
                keyDownTime = nil
                pushToTalkInterruptionSignaled = false
                activeDelayedHybridModifierHold = false
                onDictationStop?()
            }
        case .pushToTalk:
            isActive = false
            activeSlotType = nil
            activeGlobalHotkey = nil
            currentMode = nil
            keyDownTime = nil
            pushToTalkInterruptionSignaled = false
            activeDelayedHybridModifierHold = false
            onDictationStop?()
        case .toggle:
            break
        case .promptPalette:
            break // handled on keyDown only
        case .recentTranscriptions:
            break // handled on keyDown only
        case .copyLastTranscription:
            break // handled on keyDown only
        case .pasteLastTranscription:
            break // handled on keyDown only
        case .undoLastDictation:
            break // handled on keyDown only
        case .restoreRawTranscript:
            break // handled on keyDown only
        case .correctLastDictation:
            break // handled on keyDown only
        case .askHistory:
            break // handled on keyDown only
        case .moduleAction:
            break // handled on keyDown only
        case .recorderToggle:
            break // handled on keyDown only
        }
    }

    // MARK: - Key Down / Up (Profile Slots)

    private func handleProfileKeyDown(profileId: UUID) {
        onHotkeyAction?()
        if isActive {
            // Any hotkey stops active recording
            isActive = false
            activeSlotType = nil
            activeGlobalHotkey = nil
            activeProfileId = nil
            activeWorkflowId = nil
            currentMode = nil
            keyDownTime = nil
            pushToTalkInterruptionSignaled = false
            activeDelayedHybridModifierHold = false
            onDictationStop?()
        } else {
            let requestTimestamp = Self.requestTimestamp()
            activeProfileId = profileId
            activeWorkflowId = nil
            activeSlotType = nil
            activeGlobalHotkey = nil
            keyDownTime = now()
            isActive = true
            pushToTalkInterruptionSignaled = false
            activeDelayedHybridModifierHold = false
            currentMode = .pushToTalk // hybrid behavior
            onProfileDictationStart?(profileId, requestTimestamp)
        }
    }

    private func handleProfileKeyUp(profileId: UUID, releasedAt: Date? = nil) {
        guard isActive, activeProfileId == profileId else { return }

        // Hybrid behavior: short press = toggle, long press = PTT
        guard let downTime = keyDownTime else { return }
        if (releasedAt ?? now()).timeIntervalSince(downTime) < Self.toggleThreshold {
            currentMode = .toggle
        } else {
            isActive = false
            activeSlotType = nil
            activeGlobalHotkey = nil
            activeProfileId = nil
            activeWorkflowId = nil
            currentMode = nil
            keyDownTime = nil
            pushToTalkInterruptionSignaled = false
            activeDelayedHybridModifierHold = false
            onDictationStop?()
        }
    }

    // MARK: - Key Down / Up (Workflow Slots)

    private func handleWorkflowKeyDown(
        workflowId: UUID,
        hotkey: UnifiedHotkey,
        behavior: WorkflowHotkeyBehavior,
        recordingMode: WorkflowHotkeyRecordingMode = .hybrid
    ) {
        onHotkeyAction?()
        guard behavior == .startDictation else {
            guard !isActive else {
                stopActiveDictation()
                return
            }
            activeWorkflowId = workflowId
            return
        }

        if isActive {
            guard activeGlobalHoldStartsChord(of: hotkey) else {
                // Any hotkey stops active recording
                stopActiveDictation()
                return
            }
            // The global shortcut was the first part of this workflow shortcut, so its
            // recording gives way to the workflow's.
            onDictationHandOver?()
            cancelDictation()
        }

        let requestTimestamp = Self.requestTimestamp()
        activeProfileId = nil
        activeWorkflowId = workflowId
        activeWorkflowHotkey = hotkey
        // The workflow's mode decides what the release does, as for the global slot.
        activeSlotType = recordingMode.slotType
        activeGlobalHotkey = nil
        keyDownTime = now()
        isActive = true
        pushToTalkInterruptionSignaled = false
        activeDelayedHybridModifierHold = false
        currentMode = recordingMode == .toggle ? .toggle : .pushToTalk
        onWorkflowDictationStart?(workflowId, requestTimestamp)
    }

    private func handleWorkflowKeyUp(
        workflowId: UUID,
        hotkey: UnifiedHotkey? = nil,
        behavior: WorkflowHotkeyBehavior,
        releasedAt: Date? = nil
    ) {
        guard behavior == .startDictation else {
            guard activeWorkflowId == workflowId else { return }
            activeWorkflowId = nil
            dispatchWorkflowTextProcessingWhenInputSettles(workflowId: workflowId)
            return
        }
        // Only the shortcut that started the recording ends it; a workflow can have several.
        guard isActive, activeWorkflowId == workflowId else { return }
        if let hotkey, hotkey != activeWorkflowHotkey { return }

        switch activeSlotType {
        case .toggle:
            break
        case .pushToTalk:
            stopActiveDictation()
        default:
            // Hybrid: a short press keeps recording as a toggle, a long press is push-to-talk.
            guard let downTime = keyDownTime else { return }
            if (releasedAt ?? now()).timeIntervalSince(downTime) < Self.toggleThreshold {
                currentMode = .toggle
            } else {
                stopActiveDictation()
            }
        }
    }

    /// Whether the active global dictation comes from a held modifier shortcut (Fn, a
    /// modifier key or a modifier combination) whose keys are part of `hotkey`, pressed just
    /// before it. A global push-to-talk recording would be discarded by the extra key anyway;
    /// a hybrid hold only counts before its threshold, so a longer dictation is never dropped.
    private func activeGlobalHoldStartsChord(of hotkey: UnifiedHotkey) -> Bool {
        guard isActive,
              activeWorkflowId == nil,
              activeProfileId == nil,
              currentMode == .pushToTalk,
              let globalHotkey = activeGlobalHotkey,
              !globalHotkey.isDoubleTap,
              !hotkey.isDoubleTap,
              hotkey.mouseButton == nil,
              !hotkey.isFn else {
            return false
        }
        if activeSlotType != .pushToTalk {
            guard let keyDownTime, now().timeIntervalSince(keyDownTime) < Self.toggleThreshold else { return false }
        }

        let flags = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
        switch globalHotkey.kind {
        case .fn:
            return flags.contains(.function)
        case .modifierOnly:
            guard let flag = Self.modifierFlagForKeyCode(globalHotkey.keyCode), flags.contains(flag) else { return false }
            return hotkey.modifierKeyCodes.isEmpty || hotkey.modifierKeyCodes.contains(globalHotkey.keyCode)
        case .modifierCombo:
            let globalFlags = NSEvent.ModifierFlags(rawValue: globalHotkey.modifierFlags)
            guard flags.isSuperset(of: globalFlags), hotkey.kind != .modifierCombo || flags != globalFlags else {
                return false
            }
            return globalHotkey.modifierKeyCodes.isEmpty
                || hotkey.modifierKeyCodes.isEmpty
                || hotkey.modifierKeyCodes.isSuperset(of: globalHotkey.modifierKeyCodes)
        case .keyWithModifiers, .bareKey, .mouseButton:
            return false
        }
    }

    private func stopActiveDictation() {
        isActive = false
        activeSlotType = nil
        activeGlobalHotkey = nil
        activeProfileId = nil
        activeWorkflowId = nil
        currentMode = nil
        keyDownTime = nil
        pushToTalkInterruptionSignaled = false
        activeDelayedHybridModifierHold = false
        onDictationStop?()
    }

#if APPSTORE
    // MARK: - Shortcut of the macOS Service

    /// macOS hands this shortcut to the frontmost app, so `DictationTextService` reports it
    /// here. It records in the mode of its slot. Any dictation shortcut stops its dictation, and
    /// it stops theirs. Returns whether it started a dictation.
    ///
    /// `reportsRelease`: false when the release cannot be seen. Push-to-Talk would end at once
    /// then, so it records until the next press.
    func serviceShortcutPressed(reportsRelease: Bool = true) -> Bool {
        onHotkeyAction?()
        if isActive {
            stopActiveDictation()
            return false
        }
        guard !dictationHotkeysPaused else { return false }
        cancelPendingHybridModifierHold()
        let slotType = serviceSlotType == .pushToTalk && !reportsRelease ? .hybrid : serviceSlotType
        activeSlotType = slotType
        keyDownTime = now()
        isActive = true
        currentMode = slotType == .toggle ? .toggle : .pushToTalk
        onDictationStart?(Self.requestTimestamp())
        // A rejected start has reset this already.
        return isActive
    }

    private var serviceSlotType: HotkeySlotType {
        guard let serviceHotkey else { return .hybrid }
        return [HotkeySlotType.hybrid, .pushToTalk, .toggle].first { hotkeys(for: $0).contains(serviceHotkey) } ?? .hybrid
    }

    /// Shortcuts that start a dictation, in the order the settings show them.
    var dictationHotkeys: [UnifiedHotkey] {
        [HotkeySlotType.hybrid, .pushToTalk, .toggle].flatMap { hotkeys(for: $0) }
    }

    /// Asks `serviceHotkeyProvider` again. Does nothing while monitoring is suspended, which
    /// asks when it resumes.
    func updateServiceHotkey() {
        guard localMonitor != nil, serviceHotkeyProvider?(dictationHotkeys) != serviceHotkey else { return }
        installCarbonHotkeys()
    }

    /// Whether a press of `serviceHotkey` is reported here as well as through a service request.
    @MainActor var reportsServiceHotkeyPresses: Bool {
        serviceHotkey != nil && (eventTapHandle.isEnabled || (localMonitor != nil && NSApp.isActive))
    }

    /// Whether `serviceHotkey` is down, as far as its presses are reported here.
    var isServiceHotkeyDown: Bool {
        guard let serviceHotkey else { return false }
        return slots.contains { slotType, states in
            slotType.startsDictation && states.contains { $0.hotkey == serviceHotkey && $0.keyWasDown }
        }
    }

    /// Whether `serviceHotkey` is held now, also when nothing reports its presses.
    var isServiceHotkeyHeld: Bool {
        guard let serviceHotkey else { return false }
        let modifiers = NSEvent.ModifierFlags(rawValue: serviceHotkey.modifierFlags)
            .intersection([.command, .option, .control, .shift])
        return keyStateProvider(serviceHotkey.keyCode) && modifierFlagsStateProvider().isSuperset(of: modifiers)
    }

    var isDictationActive: Bool { isActive }

    /// Whether the release of the shortcut decides if the dictation goes on.
    var activeDictationAwaitsRelease: Bool {
        isActive && currentMode == .pushToTalk
    }

#if DEBUG
    /// Asks `serviceHotkeyProvider` without installing any monitor.
    func updateServiceHotkeyForTesting() {
        serviceHotkey = serviceHotkeyProvider?(dictationHotkeys)
    }
#endif

    /// Returns whether the release stopped the dictation. A short press keeps it running.
    func serviceShortcutReleased() -> Bool {
        guard isActive, let activeSlotType, activeSlotType.startsDictation, activeGlobalHotkey == nil else { return false }
        handleKeyUp(slotType: activeSlotType)
        return !isActive
    }
#endif

    private func dispatchWorkflowTextProcessingWhenInputSettles(
        workflowId: UUID,
        deadline: Date? = nil,
        postReleaseDelayApplied: Bool = false
    ) {
        let deadline = deadline ?? Date().addingTimeInterval(workflowTextProcessingModifierReleaseTimeout)
        guard workflowTextProcessingModifiersReleased() || Date() >= deadline else {
            DispatchQueue.main.asyncAfter(deadline: .now() + workflowTextProcessingModifierPollInterval) { [weak self] in
                self?.dispatchWorkflowTextProcessingWhenInputSettles(
                    workflowId: workflowId,
                    deadline: deadline,
                    postReleaseDelayApplied: false
                )
            }
            return
        }

        if !postReleaseDelayApplied, Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + workflowTextProcessingPostReleaseDelay) { [weak self] in
                self?.dispatchWorkflowTextProcessingWhenInputSettles(
                    workflowId: workflowId,
                    deadline: deadline,
                    postReleaseDelayApplied: true
                )
            }
            return
        }

        onWorkflowTextProcessing?(workflowId)
    }

    private func workflowTextProcessingModifiersReleased() -> Bool {
        let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
        let currentFlags = modifierFlagsStateProvider().intersection(relevantMask)
        return currentFlags.isEmpty
    }

    // MARK: - Display Name

    nonisolated static func menuShortcutDescriptor(for hotkey: UnifiedHotkey) -> MenuShortcutDescriptor? {
        guard !hotkey.isDoubleTap,
              hotkey.keyCode != UnifiedHotkey.microphoneKeyCode,
              hotkey.mouseButton == nil,
              !hotkey.isFn,
              hotkey.kind == .keyWithModifiers || hotkey.kind == .bareKey,
              let keyEquivalent = menuKeyEquivalent(for: hotkey.keyCode) else {
            return nil
        }

        let relevantModifiers = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
            .intersection([.command, .option, .control, .shift, .function])

        return MenuShortcutDescriptor(
            keyEquivalent: keyEquivalent,
            modifiers: relevantModifiers
        )
    }

    nonisolated static func displayName(for hotkey: UnifiedHotkey) -> String {
        if let button = hotkey.mouseButton {
            let baseName = mouseButtonName(for: button)
            return hotkey.isDoubleTap ? "\(baseName) x2" : baseName
        }
        if hotkey.isFn { return hotkey.isDoubleTap ? "Fn x2" : "Fn" }

        if hotkey.kind == .modifierCombo, !hotkey.modifierKeyCodes.isEmpty {
            let baseName = displayName(
                forModifierKeyCodes: hotkey.modifierKeyCodes,
                modifierFlags: NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
            )
            return hotkey.isDoubleTap ? "\(baseName) x2" : baseName
        }

        var parts: [String] = []

        let flags = NSEvent.ModifierFlags(rawValue: hotkey.modifierFlags)
        if flags.contains(.function) { parts.append("Fn") }
        if flags.contains(.control) { parts.append("⌃") }
        if flags.contains(.option) { parts.append("⌥") }
        if flags.contains(.shift) { parts.append("⇧") }
        if flags.contains(.command) { parts.append("⌘") }

        if hotkey.kind != .modifierCombo {
            parts.append(keyName(for: hotkey.keyCode))
        }

        let baseName = parts.joined()
        return hotkey.isDoubleTap ? "\(baseName) x2" : baseName
    }

    /// Keycap legends keep single glyphs such as German ß instead of expanding to SS.
    nonisolated static func keycapName(for keyCode: UInt16, layoutData: CFData?, keyboardType: UInt32) -> String {
        switch keyCode {
        case 0x66: return "英数"
        case 0x68: return "かな"
        default: break
        }
        if let layoutData, let character = characterForKeyCode(keyCode, layoutData: layoutData, keyboardType: keyboardType) {
            let uppercased = character.uppercased()
            return character.count == 1 && uppercased.count > 1 ? character : uppercased
        }
        if keyCode == 0x5D { return "¥" }
        if keyCode == 0x5E { return "_" }
        return keyName(for: keyCode)
    }

    nonisolated static func keyName(for keyCode: UInt16) -> String {
        if keyCode == UnifiedHotkey.microphoneKeyCode { return String(localized: "Microphone key") }
        // Special keys that don't produce meaningful characters via UCKeyTranslate
        let specialKeys: [UInt16: String] = [
            0x24: "⏎", 0x30: "⇥", 0x31: "␣", 0x33: "⌫", 0x35: "⎋",
            0x7A: "F1", 0x78: "F2", 0x63: "F3", 0x76: "F4",
            0x60: "F5", 0x61: "F6", 0x62: "F7", 0x64: "F8",
            0x65: "F9", 0x6D: "F10", 0x67: "F11", 0x6F: "F12",
            0x69: "F13", 0x6B: "F14", 0x71: "F15",
            0x7E: "↑", 0x7D: "↓", 0x7B: "←", 0x7C: "→",
            0x66: "英数", 0x68: "かな",
        ]
        if let name = specialKeys[keyCode] { return name }
#if APPSTORE
        // Offered as insertion keys.
        if let name = [0x6A: "F16", 0x40: "F17", 0x4F: "F18", 0x50: "F19"][keyCode] { return name }
#endif

        let modifierNames: [UInt16: String] = [
            0x37: String(localized: "Left Command"), 0x36: String(localized: "Right Command"),
            0x38: String(localized: "Left Shift"), 0x3C: String(localized: "Right Shift"),
            0x3A: String(localized: "Left Option"), 0x3D: String(localized: "Right Option"),
            0x3B: String(localized: "Left Control"), 0x3E: String(localized: "Right Control"),
        ]
        if let name = modifierNames[keyCode] { return name }

        // Use the current keyboard layout to resolve the character for this keyCode
        if let character = characterForKeyCode(keyCode) {
            return character.uppercased()
        }

        // QWERTY fallback for when layout resolution fails
        let qwertyFallback: [UInt16: String] = [
            0x00: "A", 0x01: "S", 0x02: "D", 0x03: "F", 0x04: "H",
            0x05: "G", 0x06: "Z", 0x07: "X", 0x08: "C", 0x09: "V",
            0x0A: "§", 0x0B: "B", 0x0C: "Q", 0x0D: "W", 0x0E: "E",
            0x0F: "R", 0x10: "Y", 0x11: "T", 0x12: "1", 0x13: "2",
            0x14: "3", 0x15: "4", 0x16: "6", 0x17: "5", 0x18: "=",
            0x19: "9", 0x1A: "7", 0x1B: "-", 0x1C: "8", 0x1D: "0",
            0x1E: "]", 0x1F: "O", 0x20: "U", 0x21: "[", 0x22: "I",
            0x23: "P", 0x25: "L", 0x26: "J", 0x27: "'",
            0x28: "K", 0x29: ";", 0x2A: "\\", 0x2B: ",", 0x2C: "/",
            0x2D: "N", 0x2E: "M", 0x2F: ".", 0x32: "`",
        ]
        if let name = qwertyFallback[keyCode] { return name }

        return "Key \(keyCode)"
    }

    private nonisolated static func menuKeyEquivalent(for keyCode: UInt16) -> Character? {
        let specialKeys: [UInt16: UInt32] = [
            0x24: 0x000D,
            0x30: 0x0009,
            0x31: 0x0020,
            0x33: 0x0008,
            0x35: 0x001B,
            0x60: UInt32(NSF5FunctionKey),
            0x61: UInt32(NSF6FunctionKey),
            0x62: UInt32(NSF7FunctionKey),
            0x63: UInt32(NSF3FunctionKey),
            0x64: UInt32(NSF8FunctionKey),
            0x65: UInt32(NSF9FunctionKey),
            0x67: UInt32(NSF11FunctionKey),
            0x69: UInt32(NSF13FunctionKey),
            0x6B: UInt32(NSF14FunctionKey),
            0x6D: UInt32(NSF10FunctionKey),
            0x6F: UInt32(NSF12FunctionKey),
            0x71: UInt32(NSF15FunctionKey),
            0x76: UInt32(NSF4FunctionKey),
            0x78: UInt32(NSF2FunctionKey),
            0x7A: UInt32(NSF1FunctionKey),
            0x7B: UInt32(NSLeftArrowFunctionKey),
            0x7C: UInt32(NSRightArrowFunctionKey),
            0x7D: UInt32(NSDownArrowFunctionKey),
            0x7E: UInt32(NSUpArrowFunctionKey),
        ]
        if let scalarValue = specialKeys[keyCode], let scalar = UnicodeScalar(scalarValue) {
            return Character(scalar)
        }

        guard let character = characterForKeyCode(keyCode),
              character.count == 1,
              let scalar = character.unicodeScalars.first else {
            return nil
        }

        if CharacterSet.letters.contains(scalar) {
            return Character(character.lowercased())
        }

        return Character(String(scalar))
    }

    /// Resolves the character for a keyCode using the current keyboard input source.
    private nonisolated static func characterForKeyCode(_ keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutDataRef = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = unsafeBitCast(layoutDataRef, to: CFData.self)
        return characterForKeyCode(keyCode, layoutData: layoutData, keyboardType: UInt32(LMGetKbdType()))
    }

    private nonisolated static func characterForKeyCode(_ keyCode: UInt16, layoutData: CFData, keyboardType: UInt32) -> String? {
        let keyLayoutPtr = unsafeBitCast(CFDataGetBytePtr(layoutData), to: UnsafePointer<UCKeyboardLayout>.self)

        var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0

        let status = UCKeyTranslate(
            keyLayoutPtr,
            keyCode,
            UInt16(kUCKeyActionDown),
            0, // no modifiers
            keyboardType,
            UInt32(kUCKeyTranslateNoDeadKeysMask),
            &deadKeyState,
            chars.count,
            &length,
            &chars
        )

        guard status == noErr, length > 0 else { return nil }
        let result = String(utf16CodeUnits: chars, count: length)
        // Filter out control characters (e.g. from non-printable keys)
        if result.unicodeScalars.allSatisfy({ CharacterSet.controlCharacters.contains($0) }) {
            return nil
        }
        return result
    }

    nonisolated static func mouseButtonName(for button: UInt16) -> String {
        switch button {
        case 2: return String(localized: "Middle Click")
        case 3: return String(localized: "Mouse Button 4")
        case 4: return String(localized: "Mouse Button 5")
        default: return String(localized: "Mouse Button \(button + 1)")
        }
    }

    // MARK: - Helpers

    nonisolated static func displayName(forModifierKeyCodes keyCodes: Set<UInt16>) -> String {
        keyCodes
            .sorted(by: modifierKeyCodeComesBefore)
            .map(keyName(for:))
            .joined(separator: " + ")
    }

    nonisolated static func displayName(
        forModifierKeyCodes keyCodes: Set<UInt16>,
        modifierFlags: NSEvent.ModifierFlags
    ) -> String {
        var parts: [String] = []
        if modifierFlags.contains(.function) { parts.append("Fn") }
        parts.append(contentsOf: keyCodes.sorted(by: modifierKeyCodeComesBefore).map(keyName(for:)))
        return parts.joined(separator: " + ")
    }

    nonisolated static func modifierKeyCodes(from flags: NSEvent.ModifierFlags) -> Set<UInt16> {
        let rawValue = flags.rawValue
        return Set(deviceModifierBits.compactMap { keyCode, mask in
            rawValue & mask == mask ? keyCode : nil
        })
    }

    nonisolated static func modifierFlagForKeyCode(_ keyCode: UInt16) -> NSEvent.ModifierFlags? {
        switch keyCode {
        case 0x37, 0x36: return .command
        case 0x38, 0x3C: return .shift
        case 0x3A, 0x3D: return .option
        case 0x3B, 0x3E: return .control
        default: return nil
        }
    }

    private nonisolated static func modifierKeyCodeComesBefore(_ lhs: UInt16, _ rhs: UInt16) -> Bool {
        modifierKeyCodeSortIndex(lhs) < modifierKeyCodeSortIndex(rhs)
    }

    private nonisolated static func modifierKeyCodeSortIndex(_ keyCode: UInt16) -> Int {
        switch keyCode {
        case 0x37: return 0 // Left Command
        case 0x36: return 1 // Right Command
        case 0x3A: return 2 // Left Option
        case 0x3D: return 3 // Right Option
        case 0x3B: return 4 // Left Control
        case 0x3E: return 5 // Right Control
        case 0x38: return 6 // Left Shift
        case 0x3C: return 7 // Right Shift
        default: return Int(keyCode) + 100
        }
    }
}
