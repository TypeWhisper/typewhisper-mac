import Foundation
import AppKit
import Combine
import ApplicationServices

private let indicatorFeedbackClockOrigin = ContinuousClock.now

private func indicatorFeedbackContinuousTime() -> TimeInterval {
    let elapsed = indicatorFeedbackClockOrigin.duration(to: ContinuousClock.now).components
    return TimeInterval(elapsed.seconds) + (TimeInterval(elapsed.attoseconds) / 1_000_000_000_000_000_000)
}

@MainActor
final class IndicatorFeedbackLifetime: ObservableObject {
    typealias Now = @MainActor () -> TimeInterval
    typealias Sleep = @MainActor (Duration) async throws -> Void

    @Published private(set) var remainingFraction: Double = 0
    @Published private(set) var isPaused = false

    private let tickInterval: Duration
    private let now: Now
    private let sleep: Sleep
    private var tickerTask: Task<Void, Never>?
    private var totalDuration: TimeInterval = 0
    private var remainingDuration: TimeInterval = 0
    private var lastUpdateTime: TimeInterval?
    private var onExpire: (() -> Void)?

    init(
        tickInterval: Duration = .milliseconds(33),
        now: @escaping Now = indicatorFeedbackContinuousTime,
        sleep: @escaping Sleep = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.tickInterval = tickInterval
        self.now = now
        self.sleep = sleep
    }

    func start(duration: TimeInterval, onExpire: @escaping () -> Void) {
        cancel()

        totalDuration = max(0, duration)
        remainingDuration = totalDuration
        remainingFraction = totalDuration > 0 ? 1 : 0
        isPaused = false
        lastUpdateTime = now()
        self.onExpire = onExpire

        guard totalDuration > 0 else {
            expire()
            return
        }

        tickerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let tickInterval = self?.tickInterval,
                      let sleep = self?.sleep else {
                    return
                }
                do {
                    try await sleep(tickInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.updateRemainingTime()
            }
        }
    }

    func setHovered(_ hovered: Bool) {
        guard onExpire != nil, isPaused != hovered else { return }

        if hovered {
            updateRemainingTime()
            guard onExpire != nil else { return }
            isPaused = true
            lastUpdateTime = nil
        } else {
            isPaused = false
            lastUpdateTime = now()
        }
    }

    func cancel() {
        tickerTask?.cancel()
        tickerTask = nil
        totalDuration = 0
        remainingDuration = 0
        remainingFraction = 0
        isPaused = false
        lastUpdateTime = nil
        onExpire = nil
    }

    func finishImmediately() {
        guard onExpire != nil else {
            cancel()
            return
        }
        expire()
    }

    func updateRemainingTime() {
        guard onExpire != nil,
              !isPaused,
              let lastUpdateTime else {
            return
        }

        let currentTime = now()
        let elapsed = max(0, currentTime - lastUpdateTime)
        self.lastUpdateTime = currentTime
        remainingDuration = max(0, remainingDuration - elapsed)
        remainingFraction = totalDuration > 0
            ? min(max(remainingDuration / totalDuration, 0), 1)
            : 0

        if remainingDuration <= 0 {
            expire()
        }
    }

    private func expire() {
        let expiration = onExpire
        tickerTask?.cancel()
        tickerTask = nil
        totalDuration = 0
        remainingDuration = 0
        remainingFraction = 0
        isPaused = false
        lastUpdateTime = nil
        onExpire = nil
        expiration?()
    }
}

struct IndicatorPresentationState: Equatable {
    enum Source: Equatable {
        case dictation
        case recorder
        /// Synthetic recording shown while the Appearance settings page is open.
        case preview
    }

    let source: Source
    let state: DictationViewModel.State
    /// An error banner is up. It is shown even when the indicator is set to Never,
    /// since otherwise a failed dictation leaves nothing but an error sound.
    var isErrorFeedback: Bool = false

    var isActiveDuringActivity: Bool {
        switch state {
        case .recording, .processing, .inserting, .error:
            return true
        case .idle, .promptSelection, .promptProcessing:
            return false
        }
    }

    /// The panel takes the pointer while the pointer is on the indicator only when the
    /// indicator offers a control there: Stop for the Recorder, and for a dictation the
    /// Model content when one side shows it (#1351). Otherwise clicks pass through to the
    /// app underneath.
    func tracksPointer(showsModelContent: Bool) -> Bool {
        guard state == .recording else { return false }
        switch source {
        case .recorder:
            return true
        case .dictation:
            return showsModelContent
        case .preview:
            return false
        }
    }

    @MainActor
    static func resolve(
        dictation: DictationViewModel,
        recorderState: AudioRecorderViewModel.RecorderState,
        previewActive: Bool = false
    ) -> IndicatorPresentationState {
        resolve(
            dictationState: dictation.state,
            recorderState: recorderState,
            previewActive: previewActive,
            isErrorFeedback: dictation.actionFeedbackIsError && dictation.actionFeedbackMessage != nil,
            hasActionFeedback: dictation.actionFeedbackMessage != nil || dictation.indicatorWarningMessage != nil,
            hideAfterInsertion: dictation.hideIndicatorAfterInsertion
        )
    }

    static func resolve(
        dictationState: DictationViewModel.State,
        recorderState: AudioRecorderViewModel.RecorderState,
        previewActive: Bool = false,
        isErrorFeedback: Bool = false,
        hasActionFeedback: Bool = true,
        hideAfterInsertion: Bool = false
    ) -> IndicatorPresentationState {
        let hide = hideAfterInsertion && dictationState == .inserting && !hasActionFeedback && !isErrorFeedback
        let dictationState = hide ? .idle : dictationState
        switch dictationState {
        case .recording, .processing, .inserting, .error:
            return IndicatorPresentationState(
                source: .dictation,
                state: dictationState,
                isErrorFeedback: isErrorFeedback && dictationState == .inserting
            )
        case .idle, .promptSelection, .promptProcessing:
            if recorderState == .recording {
                return IndicatorPresentationState(source: .recorder, state: .recording)
            }
            if previewActive, recorderState == .idle {
                return IndicatorPresentationState(source: .preview, state: .recording)
            }
            return IndicatorPresentationState(source: .dictation, state: dictationState)
        }
    }

    static func shouldShow(
        visibility: NotchIndicatorVisibility,
        presentation: IndicatorPresentationState
    ) -> Bool {
        // The preview exists to show the indicator, so it ignores the visibility setting.
        if presentation.source == .preview {
            return true
        }
        switch visibility {
        case .always:
            return true
        case .duringActivity:
            return presentation.isActiveDuringActivity
        case .never:
            return presentation.isErrorFeedback
        }
    }
}

struct IndicatorPresentationData {
    let source: IndicatorPresentationState.Source
    let state: DictationViewModel.State
    let recordingDuration: TimeInterval
    /// Only the recording dot observes the level. The waveform reads it for every
    /// frame, and the glow of the Recorder's Stop button follows it in Core Animation.
    let levelMeter: IndicatorLevelMeter
    let partialText: String
    let activeRuleName: String?
    let activeAppIcon: NSImage?
    let isRecordingInputReady: Bool
    let isModelLoading: Bool
    /// Esc confirmation, a rejected undo or restore, or a silent microphone,
    /// shown in place of the regular status.
    let warningMessage: String?
    let processingPhase: String?
    let actionFeedbackMessage: String?
    let actionFeedbackIcon: String?
    let actionFeedbackIsError: Bool
    let actionFeedbackActionTitle: String?
    let actionFeedbackRemainingFraction: Double?
    let actionFeedbackIsPaused: Bool
    let externalStreamingDisplayCount: Int

    var isRecorder: Bool {
        source == .recorder
    }

    /// The indicator is the Recorder's only control on screen, so a running
    /// Recorder shows its Stop button in place of the recording dot.
    var showsRecorderStop: Bool {
        isRecorder && state == .recording
    }

    var isPreparingMicrophone: Bool {
        state == .recording && !isRecordingInputReady
    }

    /// A dictation recording offers the menu that picks the model for the next dictation.
    var offersModelMenu: Bool {
        source == .dictation && state == .recording
    }

    var recordingStatusLabel: String {
        if isPreparingMicrophone {
            return String(localized: "Preparing microphone")
        }
        return modelLoadingLabel ?? String(localized: "Recording")
    }

    /// Shown next to the live recording while the model loads in the background.
    var modelLoadingLabel: String? {
        isModelLoading ? Self.loadingModelText : nil
    }

    static var loadingModelText: String {
        localizedAppText("Loading model…", de: "Modell wird geladen …")
    }

    @MainActor
    static func make(
        dictation: DictationViewModel,
        recorder: AudioRecorderViewModel,
        preview: IndicatorPreviewSession = .shared
    ) -> IndicatorPresentationData {
        let presentation = IndicatorPresentationState.resolve(
            dictation: dictation,
            recorderState: recorder.indicatorState,
            previewActive: preview.isActive
        )

        switch presentation.source {
        case .preview:
            return IndicatorPresentationData(
                source: .preview,
                state: .recording,
                recordingDuration: preview.recordingDuration,
                levelMeter: preview.levelMeter,
                partialText: preview.partialText,
                activeRuleName: preview.activeRuleName,
                activeAppIcon: preview.appIcon,
                isRecordingInputReady: true,
                isModelLoading: false,
                warningMessage: nil,
                processingPhase: nil,
                actionFeedbackMessage: nil,
                actionFeedbackIcon: nil,
                actionFeedbackIsError: false,
                actionFeedbackActionTitle: nil,
                actionFeedbackRemainingFraction: nil,
                actionFeedbackIsPaused: false,
                externalStreamingDisplayCount: 0
            )
        case .dictation:
            return IndicatorPresentationData(
                source: .dictation,
                state: presentation.state,
                recordingDuration: dictation.recordingDuration,
                levelMeter: dictation.indicatorLevelMeter,
                partialText: dictation.partialText,
                activeRuleName: dictation.activeRuleName,
                activeAppIcon: dictation.activeAppIcon,
                isRecordingInputReady: dictation.isRecordingInputReady,
                isModelLoading: dictation.isModelLoading
                    && (presentation.state == .recording || presentation.state == .processing),
                warningMessage: dictation.indicatorWarningMessage,
                // The transcription waits for the load, so say that instead of "Transcribing".
                processingPhase: presentation.state == .processing
                    && dictation.isModelLoading
                    && dictation.processingPhase != nil
                    ? Self.loadingModelText
                    : dictation.processingPhase,
                actionFeedbackMessage: dictation.actionFeedbackMessage,
                actionFeedbackIcon: dictation.actionFeedbackIcon,
                actionFeedbackIsError: dictation.actionFeedbackIsError,
                actionFeedbackActionTitle: dictation.actionFeedbackActionTitle,
                actionFeedbackRemainingFraction: presentation.state == .inserting
                    && dictation.actionFeedbackMessage != nil
                    ? dictation.actionFeedbackRemainingFraction
                    : nil,
                actionFeedbackIsPaused: dictation.actionFeedbackIsPaused,
                externalStreamingDisplayCount: dictation.externalStreamingDisplayCount
            )
        case .recorder:
            return IndicatorPresentationData(
                source: .recorder,
                state: presentation.state,
                recordingDuration: recorder.duration,
                levelMeter: recorder.indicatorLevelMeter,
                partialText: recorder.partialText,
                activeRuleName: nil,
                activeAppIcon: nil,
                isRecordingInputReady: true,
                isModelLoading: false,
                warningMessage: nil,
                processingPhase: nil,
                actionFeedbackMessage: nil,
                actionFeedbackIcon: nil,
                actionFeedbackIsError: false,
                actionFeedbackActionTitle: nil,
                actionFeedbackRemainingFraction: nil,
                actionFeedbackIsPaused: false,
                externalStreamingDisplayCount: dictation.externalStreamingDisplayCount
            )
        }
    }
}

/// The input level an indicator shows. Sources publish the level here instead of
/// on their view models, so a level update at about 30 Hz re-renders the recording
/// dot instead of every view that observes the dictation state. The waveform and
/// the Stop button glow follow it outside SwiftUI.
final class IndicatorLevelMeter: ObservableObject {
    @Published private(set) var level: Float = 0

    func update(_ level: Float) {
        guard self.level != level else { return }
        self.level = level
    }
}

/// Coordinates the display of different indicator styles (Notch vs Overlay).
@MainActor
final class IndicatorCoordinator {
    private let screenResolver = IndicatorScreenResolver()
    private let notchPanel: NotchIndicatorPanel
    private let overlayPanel: OverlayIndicatorPanel
    private let minimalPanel: MinimalIndicatorPanel
    private let countdownModel: CalendarMeetingCountdownModel
    private var cancellables = Set<AnyCancellable>()
    private var globalMouseMonitor: Any?
    private var deferredRefreshTask: Task<Void, Never>?
    private var deferredRefreshGeneration = 0
    private var isObserving = false

    init(countdownModel: CalendarMeetingCountdownModel) {
        self.countdownModel = countdownModel
        notchPanel = NotchIndicatorPanel(
            screenResolver: screenResolver,
            countdownModel: countdownModel
        )
        overlayPanel = OverlayIndicatorPanel(
            screenResolver: screenResolver,
            countdownModel: countdownModel
        )
        minimalPanel = MinimalIndicatorPanel(
            screenResolver: screenResolver,
            countdownModel: countdownModel
        )
    }

    func startObserving() {
        guard !isObserving else { return }
        isObserving = true

        let vm = DictationViewModel.shared

        vm.isIndicatorOnScreen = { [weak self] in
            guard let self else { return false }
            return notchPanel.isVisible || overlayPanel.isVisible || minimalPanel.isVisible
        }

#if !APPSTORE
        // Cache banner eligibility on main. The global keyboard filter cannot ask AppKit
        // which panel is visible or which window has focus while a key is in flight.
        for panel in [notchPanel, overlayPanel, minimalPanel] as [NSPanel] {
            panel.publisher(for: \.isVisible)
                .sink { [weak vm] _ in vm?.refreshFeedbackEscape() }
                .store(in: &cancellables)
        }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.publisher(for: name)
                .sink { [weak vm] _ in vm?.refreshFeedbackEscape() }
                .store(in: &cancellables)
        }
#endif

        // When style changes, dismiss the inactive panel and show the active one
        vm.$indicatorStyle
            .receive(on: DispatchQueue.main)
            .sink { [weak self] style in
                self?.switchStyle(style, vm: vm)
            }
            .store(in: &cancellables)

        // Both panels observe state; the coordinator and panels gate which one is active
        notchPanel.startObserving()
        overlayPanel.startObserving()
        minimalPanel.startObserving()
        startObservingActiveScreenContextChanges()
    }

    private func switchStyle(_ style: IndicatorStyle, vm: DictationViewModel) {
        switch CalendarMeetingCountdownIndicatorPolicy.activeStyle(
            preferredStyle: style,
            countdownKind: countdownModel.presentation?.kind
        ) {
        // An inactive panel's updateVisibility dismisses it and takes its
        // content out of the SwiftUI graph.
        case .notch:
            overlayPanel.updateVisibility(vm: vm)
            minimalPanel.updateVisibility(vm: vm)
            notchPanel.updateVisibility(vm: vm)
        case .overlay:
            notchPanel.updateVisibility(vm: vm)
            minimalPanel.updateVisibility(vm: vm)
            overlayPanel.updateVisibility(vm: vm)
        case .minimal:
            notchPanel.updateVisibility(vm: vm)
            overlayPanel.updateVisibility(vm: vm)
            minimalPanel.updateVisibility(vm: vm)
        }
    }

    private func startObservingActiveScreenContextChanges() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        workspaceCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleActiveScreenRefreshes()
            }
            .store(in: &cancellables)

        workspaceCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleActiveScreenRefreshes()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleActiveScreenRefreshes()
            }
            .store(in: &cancellables)

        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.scheduleActiveScreenRefreshes()
                }
            }
        }
    }

    private func refreshVisibleIndicatorPanels() {
        notchPanel.refreshPlacementForActiveContextChange()
        overlayPanel.refreshPlacementForActiveContextChange()
        minimalPanel.refreshPlacementForActiveContextChange()
    }

    /// Hidden panels ignore placement refreshes, and `show()` resolves the
    /// screen again when a hidden panel appears.
    private var hasVisibleIndicatorPanel: Bool {
        notchPanel.isVisible || overlayPanel.isVisible || minimalPanel.isVisible
    }

    var hasPendingActiveScreenRefresh: Bool {
        deferredRefreshTask != nil
    }

    func scheduleActiveScreenRefreshes() {
        // Most of the time no indicator is on screen, yet every mouse click
        // and app switch lands here. Skip the refresh and its delayed retry.
        guard hasVisibleIndicatorPanel else {
            deferredRefreshTask?.cancel()
            deferredRefreshTask = nil
            return
        }
        refreshVisibleIndicatorPanels()

        deferredRefreshTask?.cancel()
        deferredRefreshGeneration += 1
        let generation = deferredRefreshGeneration
        deferredRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            self?.refreshVisibleIndicatorPanels()

            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.refreshVisibleIndicatorPanels()
            // A newer request may have replaced this task in the meantime.
            if self?.deferredRefreshGeneration == generation {
                self?.deferredRefreshTask = nil
            }
        }
    }
}

private enum SafariBundleIdentifiers {
    private static let identifiers: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
    ]

    static func contains(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return identifiers.contains(bundleIdentifier)
    }
}

struct SafariWindowSnapshot: Equatable {
    let frame: CGRect
    let isFullscreen: Bool?
}

enum IndicatorWindowFrameLookup {
    private struct OwnedWindowFrame {
        let ownerPID: pid_t
        let frame: CGRect
    }

    private static let accessibilityFrameTolerance: CGFloat = 2

    @MainActor
    static func safariWindows(intersecting screenFrame: CGRect) -> [SafariWindowSnapshot] {
        let ownedWindowFrames = windowFrameRecords(intersecting: screenFrame) { ownerPID, _ in
            guard let application = NSRunningApplication(processIdentifier: ownerPID) else {
                return false
            }
            return isSafariWindowOwner(application.bundleIdentifier)
        }

        var accessibilityWindowsByPID: [pid_t: [SafariWindowSnapshot]] = [:]
        return ownedWindowFrames.map { ownedWindowFrame in
            let accessibilitySnapshots: [SafariWindowSnapshot]
            if let cachedWindows = accessibilityWindowsByPID[ownedWindowFrame.ownerPID] {
                accessibilitySnapshots = cachedWindows
            } else {
                let windows = Self.accessibilityWindows(for: ownedWindowFrame.ownerPID)
                accessibilityWindowsByPID[ownedWindowFrame.ownerPID] = windows
                accessibilitySnapshots = windows
            }

            let isFullscreen = accessibilitySnapshots
                .filter { framesApproximatelyMatch($0.frame, ownedWindowFrame.frame) }
                .compactMap(\.isFullscreen)
                .first

            return SafariWindowSnapshot(
                frame: ownedWindowFrame.frame,
                isFullscreen: isFullscreen
            )
        }
    }

    @MainActor
    static func applicationWindowFrames(for processIdentifier: pid_t, intersecting screenFrame: CGRect) -> [CGRect] {
        windowFrames(intersecting: screenFrame) { ownerPID, _ in
            ownerPID == processIdentifier
        }
    }

    @MainActor
    private static func windowFrames(
        intersecting screenFrame: CGRect,
        matchingOwner: (pid_t, [String: Any]) -> Bool
    ) -> [CGRect] {
        windowFrameRecords(
            intersecting: screenFrame,
            matchingOwner: matchingOwner
        ).map(\.frame)
    }

    @MainActor
    private static func windowFrameRecords(
        intersecting screenFrame: CGRect,
        matchingOwner: (pid_t, [String: Any]) -> Bool
    ) -> [OwnedWindowFrame] {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let screenFrame = screenFrame.standardized
        return windowList.compactMap { windowInfo in
            guard let rawBounds = windowInfo[kCGWindowBounds as String],
                  let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? pid_t,
                  matchingOwner(ownerPID, windowInfo) else {
                return nil
            }

            let boundsDictionary = rawBounds as! CFDictionary
            guard let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  !bounds.isEmpty,
                  bounds.standardized.intersects(screenFrame) else {
                return nil
            }

            let alpha = windowInfo[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0 else { return nil }

            return OwnedWindowFrame(ownerPID: ownerPID, frame: bounds)
        }
    }

    nonisolated static func frontmostWindowFrame(for processIdentifier: pid_t) -> CGRect? {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        var fallbackFrame: CGRect?

        for windowInfo in windowList {
            guard let rawBounds = windowInfo[kCGWindowBounds as String] else {
                continue
            }

            let boundsDictionary = rawBounds as! CFDictionary

            guard let ownerPID = windowInfo[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == processIdentifier,
                  let bounds = CGRect(
                    dictionaryRepresentation: boundsDictionary
                  ),
                  !bounds.isEmpty else {
                continue
            }

            let alpha = windowInfo[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0 else { continue }

            let layer = windowInfo[kCGWindowLayer as String] as? Int ?? 0
            if layer == 0 {
                return bounds
            }

            if fallbackFrame == nil {
                fallbackFrame = bounds
            }
        }

        return fallbackFrame
    }

    nonisolated static func focusedWindowFrame() -> CGRect? {
        guard let focusedWindow = focusedWindowElement() else {
            return nil
        }
        return accessibilityWindowFrame(focusedWindow as! AXUIElement)
    }

    private nonisolated static func accessibilityWindowFrame(
        _ windowElement: AXUIElement
    ) -> CGRect? {
        var positionValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            windowElement,
            kAXPositionAttribute as CFString,
            &positionValue
        ) == .success,
              let positionValue else {
            return nil
        }
        let axPosition = positionValue as! AXValue

        var sizeValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            windowElement,
            kAXSizeAttribute as CFString,
            &sizeValue
        ) == .success,
              let sizeValue else {
            return nil
        }
        let axSize = sizeValue as! AXValue

        var position = CGPoint.zero
        var size = CGSize.zero

        guard AXValueGetValue(axPosition, .cgPoint, &position),
              AXValueGetValue(axSize, .cgSize, &size),
              size.width > 0,
              size.height > 0 else {
            return nil
        }

        return CGRect(origin: position, size: size)
    }

    nonisolated static func focusedWindowIsFullscreen() -> Bool? {
        guard let focusedWindow = focusedWindowElement() else {
            return nil
        }
        return accessibilityBoolAttribute(
            "AXFullScreen" as CFString,
            on: focusedWindow as! AXUIElement
        )
    }

    private nonisolated static func accessibilityBoolAttribute(
        _ attribute: CFString,
        on element: AXUIElement
    ) -> Bool? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            attribute,
            &value
        ) == .success,
              let value else {
            return nil
        }

        if let boolValue = value as? Bool {
            return boolValue
        }

        return (value as? NSNumber)?.boolValue
    }

    private nonisolated static func focusedWindowElement() -> AnyObject? {
#if APPSTORE
        // The App Sandbox blocks the Accessibility API of other apps; callers fall back to
        // the window list.
        return nil
#else
        let systemWide = AXUIElementCreateSystemWide()

        var focusedApplication: AnyObject?
        let applicationError = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedApplicationAttribute as CFString,
            &focusedApplication
        )
        let applicationElement: AXUIElement
        if applicationError == .success, let focusedApplication {
            applicationElement = focusedApplication as! AXUIElement
        } else if TextInsertionService.asksFrontmostApplication(
            afterSystemWideError: applicationError,
            usesAppProtectionOverride: AppProtectionOverride.isActive()
        ),
        let processIdentifier = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            // With chosen apps under System & App Protection Override, the system-wide element
            // fails even for a chosen app, while the app's own element answers (#2058).
            applicationElement = AXUIElementCreateApplication(processIdentifier)
        } else {
            return nil
        }

        var focusedWindow: AnyObject?
        guard AXUIElementCopyAttributeValue(
            applicationElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindow
        ) == .success,
              let focusedWindow else {
            return nil
        }
        return focusedWindow
#endif
    }

    private static func accessibilityWindows(for processIdentifier: pid_t) -> [SafariWindowSnapshot] {
#if APPSTORE
        return []
#else
        let applicationElement = AXUIElementCreateApplication(processIdentifier)

        var windowsValue: AnyObject?
        guard AXUIElementCopyAttributeValue(
            applicationElement,
            kAXWindowsAttribute as CFString,
            &windowsValue
        ) == .success,
              let windows = windowsValue as? [AXUIElement] else {
            return []
        }

        return windows.compactMap { windowElement in
            guard let frame = accessibilityWindowFrame(windowElement) else {
                return nil
            }

            return SafariWindowSnapshot(
                frame: frame,
                isFullscreen: accessibilityWindowIsFullscreen(windowElement)
            )
        }
#endif
    }

    private static func accessibilityWindowIsFullscreen(_ windowElement: AXUIElement) -> Bool? {
        accessibilityBoolAttribute("AXFullScreen" as CFString, on: windowElement)
    }

    private static func framesApproximatelyMatch(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        let lhs = lhs.standardized
        let rhs = rhs.standardized
        return abs(lhs.minX - rhs.minX) <= accessibilityFrameTolerance
            && abs(lhs.minY - rhs.minY) <= accessibilityFrameTolerance
            && abs(lhs.width - rhs.width) <= accessibilityFrameTolerance
            && abs(lhs.height - rhs.height) <= accessibilityFrameTolerance
    }

    private static func isSafariWindowOwner(_ bundleIdentifier: String?) -> Bool {
        SafariBundleIdentifiers.contains(bundleIdentifier)
    }
}

/// Where an indicator panel renders relative to the display's notch safe area.
///
/// The fullscreen-suppression policy exists to avoid drawing the indicator
/// underneath a foreign fullscreen window that has expanded into the notch
/// strip on notched MacBooks (see #373, #543). Indicators that render away
/// from the notch strip (e.g. a bottom-aligned overlay) cannot collide with
/// that area, so suppression should not apply to them (see #602).
enum IndicatorPlacement {
    /// Indicator renders inside or adjacent to the notch safe-area strip.
    case notchStrip
    /// Indicator renders entirely outside the notch safe-area strip
    /// (for example, a bottom-aligned overlay).
    case nonNotchArea
}

enum IndicatorFullscreenSuppressionPolicy {
    private static let minimumHorizontalCoverage: CGFloat = 0.5
    private static let minimumVerticalCoverage: CGFloat = 0.5
    private static let minimumFullscreenDimensionCoverage: CGFloat = 0.98
    private static let safariFullscreenEdgeTolerance: CGFloat = 4
    @MainActor private static var lastSuppression: IndicatorFullscreenSuppressionDiagnostics?

    @MainActor
    static func lastSuppressionDiagnostics() -> IndicatorFullscreenSuppressionDiagnostics? {
        lastSuppression
    }

    @MainActor
    static func shouldSuppressIndicator(
        on screen: NSScreen,
        placement: IndicatorPlacement = .notchStrip,
        frontmostApplicationProvider: () -> NSRunningApplication? = {
            ActivationSourceTracker.shared.lastExternalApplication ?? NSWorkspace.shared.frontmostApplication
        },
        focusedWindowFrameProvider: () -> CGRect? = IndicatorWindowFrameLookup.focusedWindowFrame,
        focusedWindowFullscreenProvider: () -> Bool? = IndicatorWindowFrameLookup.focusedWindowIsFullscreen,
        windowFrameProvider: (pid_t) -> CGRect? = IndicatorWindowFrameLookup.frontmostWindowFrame(for:),
        safariWindowsProvider: @MainActor (CGRect) -> [SafariWindowSnapshot] = IndicatorWindowFrameLookup.safariWindows(intersecting:),
        applicationWindowFramesProvider: @MainActor (pid_t, CGRect) -> [CGRect] = IndicatorWindowFrameLookup.applicationWindowFrames(for:intersecting:),
        appBundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        let application = frontmostApplicationProvider()
        let windowFrame: CGRect?
        if let focusedWindowFrame = focusedWindowFrameProvider() {
            windowFrame = focusedWindowFrame
        } else if let application {
            windowFrame = windowFrameProvider(application.processIdentifier)
        } else {
            windowFrame = nil
        }
        let focusedWindowIsFullscreen = focusedWindowFullscreenProvider()
        let safeAreaTopInset = screen.safeAreaInsets.top
        let safariWindows = safariWindowsProvider(screen.frame)
        let applicationWindowFrames: [CGRect]
        if placement == .notchStrip,
           safeAreaTopInset > 0,
           let application,
           !isTypeWhisperBundleIdentifier(application.bundleIdentifier, appBundleIdentifier: appBundleIdentifier) {
            applicationWindowFrames = applicationWindowFramesProvider(application.processIdentifier, screen.frame)
        } else {
            applicationWindowFrames = []
        }

        let shouldSuppress = shouldSuppressIndicator(
            screenFrame: screen.frame,
            safeAreaTopInset: safeAreaTopInset,
            windowFrame: windowFrame,
            focusedWindowIsFullscreen: focusedWindowIsFullscreen,
            frontmostBundleIdentifier: application?.bundleIdentifier,
            appBundleIdentifier: appBundleIdentifier,
            placement: placement,
            safariWindows: safariWindows,
            applicationWindowFrames: applicationWindowFrames
        )

        if shouldSuppress, let application {
            recordSuppression(
                screenFrame: screen.frame,
                safeAreaTopInset: screen.safeAreaInsets.top,
                windowFrame: windowFrame,
                focusedWindowIsFullscreen: focusedWindowIsFullscreen,
                frontmostApplication: application
            )
        }

        return shouldSuppress
    }

    static func shouldSuppressIndicator(
        screenFrame: CGRect,
        safeAreaTopInset: CGFloat,
        windowFrame: CGRect?,
        focusedWindowIsFullscreen: Bool? = nil,
        frontmostBundleIdentifier: String?,
        appBundleIdentifier: String?,
        placement: IndicatorPlacement = .notchStrip,
        safariWindows: [SafariWindowSnapshot] = [],
        applicationWindowFrames: [CGRect] = []
    ) -> Bool {
        guard safeAreaTopInset > 0, !screenFrame.isEmpty else {
            return false
        }

        let screenFrame = screenFrame.standardized

        if safariWindows.contains(where: {
            isFullscreenLikeOrContentWindowBelowNotch(
                screenFrame: screenFrame,
                safeAreaTopInset: safeAreaTopInset,
                windowFrame: $0.frame.standardized
            )
                && $0.isFullscreen != false
        }) {
            return true
        }

        let frontmostIsTypeWhisper = isTypeWhisperBundleIdentifier(
            frontmostBundleIdentifier,
            appBundleIdentifier: appBundleIdentifier
        )

        let candidateWindowFrame = windowFrame?.standardized
        let focusedWindowIsKnownMainSurface = candidateWindowFrame.map {
            isFullscreenLikeOrContentWindowBelowNotch(
                screenFrame: screenFrame,
                safeAreaTopInset: safeAreaTopInset,
                windowFrame: $0
            )
        } ?? false
        let focusedWindowExplicitlyNotFullscreen = focusedWindowIsFullscreen == false && focusedWindowIsKnownMainSurface

        if placement == .notchStrip,
           !frontmostIsTypeWhisper,
           !focusedWindowExplicitlyNotFullscreen,
           applicationWindowFrames.contains(where: {
                isFullscreenLikeOrContentWindowBelowNotch(
                    screenFrame: screenFrame,
                    safeAreaTopInset: safeAreaTopInset,
                    windowFrame: $0.standardized
                )
           }) {
            return true
        }

        guard let candidateWindowFrame,
              !candidateWindowFrame.isEmpty,
              !frontmostIsTypeWhisper else {
            return false
        }

        guard placement == .notchStrip || isSafariBundleIdentifier(frontmostBundleIdentifier) else {
            return false
        }

        let windowFrame = candidateWindowFrame

        // Safari's hidden fullscreen toolbar can be triggered by auxiliary panels
        // even when the indicator renders away from the notch strip.
        if isSafariBundleIdentifier(frontmostBundleIdentifier),
           isFullscreenLikeOrContentWindowBelowNotch(
                screenFrame: screenFrame,
                safeAreaTopInset: safeAreaTopInset,
                windowFrame: windowFrame
           ) {
            return focusedWindowIsFullscreen != false
        }

        guard placement == .notchStrip else {
            return false
        }

        if let focusedWindowIsFullscreen {
            guard focusedWindowIsFullscreen else { return false }
            // Tahoe fullscreen windows can report a content frame below the notch
            // strip while auxiliary panels still affect the top menu-bar strip.
            return true
        } else if isFullscreenContentWindowBelowNotch(
            screenFrame: screenFrame,
            safeAreaTopInset: safeAreaTopInset,
            windowFrame: windowFrame
        ) {
            return true
        } else if !isFullscreenLikeWindow(screenFrame: screenFrame, windowFrame: windowFrame) {
            return false
        }

        return windowSubstantiallyOverlapsNotchStrip(
            screenFrame: screenFrame,
            safeAreaTopInset: safeAreaTopInset,
            windowFrame: windowFrame
        )
    }

    private static func isFullscreenLikeWindow(screenFrame: CGRect, windowFrame: CGRect) -> Bool {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return false }

        let widthCoverage = min(windowFrame.width / screenFrame.width, 1)
        let heightCoverage = min(windowFrame.height / screenFrame.height, 1)

        return widthCoverage >= minimumFullscreenDimensionCoverage
            && heightCoverage >= minimumFullscreenDimensionCoverage
    }

    private static func isFullscreenLikeOrContentWindowBelowNotch(
        screenFrame: CGRect,
        safeAreaTopInset: CGFloat,
        windowFrame: CGRect
    ) -> Bool {
        if isFullscreenLikeWindow(screenFrame: screenFrame, windowFrame: windowFrame) {
            return true
        }

        return isFullscreenContentWindowBelowNotch(
            screenFrame: screenFrame,
            safeAreaTopInset: safeAreaTopInset,
            windowFrame: windowFrame
        )
    }

    private static func isFullscreenContentWindowBelowNotch(
        screenFrame: CGRect,
        safeAreaTopInset: CGFloat,
        windowFrame: CGRect
    ) -> Bool {
        let contentHeight = screenFrame.height - safeAreaTopInset
        guard contentHeight > 0 else { return false }

        let widthCoverage = min(windowFrame.width / screenFrame.width, 1)
        let contentHeightCoverage = min(windowFrame.height / contentHeight, 1)
        // CGWindowList uses top-left-origin bounds, so maxY is the visual bottom edge.
        let fillsToScreenBottom = abs(windowFrame.maxY - screenFrame.maxY) <= safariFullscreenEdgeTolerance
        let visualTopStartsBelowNotch = abs(windowFrame.minY - (screenFrame.minY + safeAreaTopInset)) <= safariFullscreenEdgeTolerance

        return widthCoverage >= minimumFullscreenDimensionCoverage
            && contentHeightCoverage >= minimumFullscreenDimensionCoverage
            && fillsToScreenBottom
            && visualTopStartsBelowNotch
    }

    private static func windowSubstantiallyOverlapsNotchStrip(
        screenFrame: CGRect,
        safeAreaTopInset: CGFloat,
        windowFrame: CGRect
    ) -> Bool {
        let notchStripHeight = min(safeAreaTopInset, screenFrame.height)
        let notchStrip = CGRect(
            x: screenFrame.minX,
            y: screenFrame.maxY - notchStripHeight,
            width: screenFrame.width,
            height: notchStripHeight
        )

        let intersection = windowFrame.intersection(notchStrip)
        guard !intersection.isNull, !intersection.isEmpty else {
            return false
        }

        let horizontalCoverage = intersection.width / notchStrip.width
        let verticalCoverage = intersection.height / notchStrip.height

        return horizontalCoverage >= minimumHorizontalCoverage
            && verticalCoverage >= minimumVerticalCoverage
    }

    private static func isTypeWhisperBundleIdentifier(
        _ bundleIdentifier: String?,
        appBundleIdentifier: String?
    ) -> Bool {
        guard let bundleIdentifier else { return false }
        if let appBundleIdentifier, bundleIdentifier == appBundleIdentifier {
            return true
        }

        return bundleIdentifier == "com.typewhisper.mac"
            || bundleIdentifier == "com.typewhisper.mac.dev"
    }

    private static func isSafariBundleIdentifier(_ bundleIdentifier: String?) -> Bool {
        SafariBundleIdentifiers.contains(bundleIdentifier)
    }

    @MainActor
    private static func recordSuppression(
        screenFrame: CGRect,
        safeAreaTopInset: CGFloat,
        windowFrame: CGRect?,
        focusedWindowIsFullscreen: Bool?,
        frontmostApplication: NSRunningApplication
    ) {
        guard let windowFrame else { return }

        let screenFrame = screenFrame.standardized
        let standardizedWindowFrame = windowFrame.standardized
        let notchStripHeight = min(safeAreaTopInset, screenFrame.height)
        let notchStrip = CGRect(
            x: screenFrame.minX,
            y: screenFrame.maxY - notchStripHeight,
            width: screenFrame.width,
            height: notchStripHeight
        )
        let intersection = standardizedWindowFrame.intersection(notchStrip)
        let horizontalCoverage = intersection.isNull || intersection.isEmpty ? 0 : intersection.width / notchStrip.width
        let verticalCoverage = intersection.isNull || intersection.isEmpty ? 0 : intersection.height / notchStrip.height

        lastSuppression = IndicatorFullscreenSuppressionDiagnostics(
            timestamp: Date(),
            frontmostBundleIdentifier: frontmostApplication.bundleIdentifier,
            frontmostLocalizedName: frontmostApplication.localizedName,
            frontmostProcessIdentifier: frontmostApplication.processIdentifier,
            screenFrame: .init(screenFrame),
            safeAreaTopInset: Double(safeAreaTopInset),
            windowFrame: .init(standardizedWindowFrame),
            focusedWindowIsFullscreen: focusedWindowIsFullscreen,
            horizontalCoverage: Double(horizontalCoverage),
            verticalCoverage: Double(verticalCoverage)
        )
    }
}

struct IndicatorFullscreenSuppressionDiagnostics: Encodable, Equatable, Sendable {
    let timestamp: Date
    let frontmostBundleIdentifier: String?
    let frontmostLocalizedName: String?
    let frontmostProcessIdentifier: pid_t
    let screenFrame: IndicatorRectDiagnostics
    let safeAreaTopInset: Double
    let windowFrame: IndicatorRectDiagnostics
    let focusedWindowIsFullscreen: Bool?
    let horizontalCoverage: Double
    let verticalCoverage: Double
}

struct IndicatorRectDiagnostics: Encodable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(_ rect: CGRect) {
        x = Double(rect.origin.x)
        y = Double(rect.origin.y)
        width = Double(rect.size.width)
        height = Double(rect.size.height)
    }
}

struct IndicatorScreenGeometry: Equatable {
    enum CoordinateSpace {
        case quartz
        case appKit
    }

    let identifier: CGDirectDisplayID
    let appKitFrame: CGRect
    let quartzDisplayBounds: CGRect?

    init(
        identifier: CGDirectDisplayID,
        appKitFrame: CGRect,
        quartzDisplayBounds: CGRect?
    ) {
        self.identifier = identifier
        self.appKitFrame = appKitFrame
        self.quartzDisplayBounds = quartzDisplayBounds
    }

    init?(screen: NSScreen) {
        guard let screenNumber = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? NSNumber else {
            return nil
        }

        let displayID = CGDirectDisplayID(screenNumber.uint32Value)
        let quartzDisplayBounds = CGDisplayBounds(displayID)
        self.init(
            identifier: displayID,
            appKitFrame: screen.frame,
            quartzDisplayBounds: quartzDisplayBounds.isNull || quartzDisplayBounds.isEmpty
                ? nil
                : quartzDisplayBounds.standardized
        )
    }

    static func displayIdentifier(
        containing point: CGPoint,
        among displays: [IndicatorScreenGeometry],
        in coordinateSpace: CoordinateSpace
    ) -> CGDirectDisplayID? {
        displays.first { display in
            guard let frame = display.frame(in: coordinateSpace) else { return false }
            return frame.contains(point)
        }?.identifier
    }

    static func displayIdentifier(
        intersecting frame: CGRect,
        among displays: [IndicatorScreenGeometry],
        in coordinateSpace: CoordinateSpace
    ) -> CGDirectDisplayID? {
        let bestDisplay = displays
            .compactMap { display -> (display: IndicatorScreenGeometry, area: CGFloat)? in
                guard let displayFrame = display.frame(in: coordinateSpace) else { return nil }
                let intersection = frame.intersection(displayFrame)
                let area = intersection.isNull ? 0 : intersection.width * intersection.height
                return (display, area)
            }
            .max(by: { $0.area < $1.area })

        if let bestDisplay, bestDisplay.area > 0 {
            return bestDisplay.display.identifier
        }

        let center = CGPoint(x: frame.midX, y: frame.midY)
        return displayIdentifier(containing: center, among: displays, in: coordinateSpace)
    }

    private func frame(in coordinateSpace: CoordinateSpace) -> CGRect? {
        switch coordinateSpace {
        case .quartz:
            quartzDisplayBounds
        case .appKit:
            appKitFrame
        }
    }
}

@MainActor
final class IndicatorScreenResolver {
    typealias FocusedElementPositionProvider = () -> CGPoint?
    typealias FocusedWindowFrameProvider = () -> CGRect?
    typealias FrontmostApplicationProvider = () -> NSRunningApplication?
    typealias MouseLocationProvider = () -> CGPoint
    typealias ScreensProvider = () -> [NSScreen]
    typealias MainScreenProvider = () -> NSScreen?
    typealias WindowFrameProvider = (pid_t) -> CGRect?

    private let focusedElementPositionProvider: FocusedElementPositionProvider
    private let focusedWindowFrameProvider: FocusedWindowFrameProvider
    private let frontmostApplicationProvider: FrontmostApplicationProvider
    private let mouseLocationProvider: MouseLocationProvider
    private let screensProvider: ScreensProvider
    private let mainScreenProvider: MainScreenProvider
    private let windowFrameProvider: WindowFrameProvider

    private struct ScreenDescriptor {
        let screen: NSScreen
        let geometry: IndicatorScreenGeometry
    }

    init(
        focusedElementPositionProvider: @escaping FocusedElementPositionProvider = {
            ServiceContainer.shared.textInsertionService.focusedElementPosition()
        },
        focusedWindowFrameProvider: @escaping FocusedWindowFrameProvider = IndicatorWindowFrameLookup.focusedWindowFrame,
        frontmostApplicationProvider: @escaping FrontmostApplicationProvider = {
            ActivationSourceTracker.shared.lastExternalApplication ?? NSWorkspace.shared.frontmostApplication
        },
        mouseLocationProvider: @escaping MouseLocationProvider = { NSEvent.mouseLocation },
        screensProvider: @escaping ScreensProvider = { NSScreen.screens },
        mainScreenProvider: @escaping MainScreenProvider = { NSScreen.main },
        windowFrameProvider: @escaping WindowFrameProvider = IndicatorWindowFrameLookup.frontmostWindowFrame(for:)
    ) {
        self.focusedElementPositionProvider = focusedElementPositionProvider
        self.focusedWindowFrameProvider = focusedWindowFrameProvider
        self.frontmostApplicationProvider = frontmostApplicationProvider
        self.mouseLocationProvider = mouseLocationProvider
        self.screensProvider = screensProvider
        self.mainScreenProvider = mainScreenProvider
        self.windowFrameProvider = windowFrameProvider
    }

    func resolveScreen(for displayMode: NotchIndicatorDisplay) -> NSScreen {
        let screens = screensProvider()
        precondition(!screens.isEmpty, "Expected at least one screen")

        switch displayMode {
        case .activeScreen:
            let displayDescriptors = screens.compactMap { screen -> ScreenDescriptor? in
                guard let geometry = IndicatorScreenGeometry(screen: screen) else { return nil }
                return ScreenDescriptor(screen: screen, geometry: geometry)
            }

            if let screen = screen(
                containingQuartzPoint: focusedElementPositionProvider(),
                displayDescriptors: displayDescriptors
            ) {
                return screen
            }

            if let focusedWindowFrame = focusedWindowFrameProvider(),
               let screen = screen(
                   intersectingQuartzFrame: focusedWindowFrame,
                   displayDescriptors: displayDescriptors
               ) {
                return screen
            }

            if let application = frontmostApplicationProvider(),
               let windowFrame = windowFrameProvider(application.processIdentifier),
               let screen = screen(
                   intersectingQuartzFrame: windowFrame,
                   displayDescriptors: displayDescriptors
               ) {
                return screen
            }

            if let screen = screen(containingAppKitPoint: mouseLocationProvider(), screens: screens) {
                return screen
            }

            return mainScreenProvider() ?? screens[0]
        case .primaryScreen:
            return mainScreenProvider() ?? screens[0]
        case .builtInScreen:
            return screens.first { $0.safeAreaInsets.top > 0 } ?? mainScreenProvider() ?? screens[0]
        }
    }

    private func screen(
        containingQuartzPoint point: CGPoint?,
        displayDescriptors: [ScreenDescriptor]
    ) -> NSScreen? {
        guard let point else { return nil }
        guard let displayIdentifier = IndicatorScreenGeometry.displayIdentifier(
            containing: point,
            among: displayDescriptors.map(\.geometry),
            in: .quartz
        ) else {
            return nil
        }

        return displayDescriptors.first { $0.geometry.identifier == displayIdentifier }?.screen
    }

    private func screen(
        intersectingQuartzFrame frame: CGRect,
        displayDescriptors: [ScreenDescriptor]
    ) -> NSScreen? {
        guard let displayIdentifier = IndicatorScreenGeometry.displayIdentifier(
            intersecting: frame,
            among: displayDescriptors.map(\.geometry),
            in: .quartz
        ) else {
            return nil
        }

        return displayDescriptors.first { $0.geometry.identifier == displayIdentifier }?.screen
    }

    private func screen(containingAppKitPoint point: CGPoint, screens: [NSScreen]) -> NSScreen? {
        screens.first { $0.frame.contains(point) }
    }

}
