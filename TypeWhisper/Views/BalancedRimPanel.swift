import AppKit
import Combine

/// A non-activating, click-through full-display indicator. The screen's frame
/// (not visibleFrame) includes the menu bar and Dock. Physical display cutouts
/// and system-protected surfaces remain under macOS control.
@MainActor
final class BalancedRimPanel: NSPanel {
    private let screenResolver: IndicatorScreenResolver
    private let countdownModel: CalendarMeetingCountdownModel
    private let rimView = BalancedRimRenderingView(frame: .zero)
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Timer?
    private var speech = BalancedRimSpeechGate()
    private var phase: BalancedRimPhase?
    private var lastState: DictationViewModel.State?
    private var lastSource: IndicatorPresentationState.Source?
    private var feedback: (phase: BalancedRimPhase, until: TimeInterval)?
    private var cue: (value: BalancedRimCue, at: TimeInterval)?
    private var lastTick: TimeInterval?
    private var smoothedLevel = 0.0
    private var fadeUntil: TimeInterval?
    private var cachedScreen: NSScreen?
    private var lastDisplayMode: NotchIndicatorDisplay?
    private var errorWasVisible = false

    init(screenResolver: IndicatorScreenResolver, countdownModel: CalendarMeetingCountdownModel) {
        self.screenResolver = screenResolver
        self.countdownModel = countdownModel
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        contentView = rimView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func startObserving() {
        let vm = DictationViewModel.shared
        let recorder = AudioRecorderViewModel.shared
        let preview = IndicatorPreviewSession.shared
        let signals: [AnyPublisher<Void, Never>] = [
            vm.$state.map { _ in () }.eraseToAnyPublisher(),
            vm.$indicatorStyle.map { _ in () }.eraseToAnyPublisher(),
            vm.$isRecordingInputReady.map { _ in () }.eraseToAnyPublisher(),
            vm.$notchIndicatorVisibility.map { _ in () }.eraseToAnyPublisher(),
            vm.$notchIndicatorDisplay.map { _ in () }.eraseToAnyPublisher(),
            vm.$indicatorVisibleInScreenCaptures.map { _ in () }.eraseToAnyPublisher(),
            vm.$balancedRimThickness.map { _ in () }.eraseToAnyPublisher(),
            vm.$balancedRimCornerRadius.map { _ in () }.eraseToAnyPublisher(),
            vm.$actionFeedbackIsError.map { _ in () }.eraseToAnyPublisher(),
            vm.$actionFeedbackMessage.map { _ in () }.eraseToAnyPublisher(),
            recorder.$state.map { _ in () }.eraseToAnyPublisher(),
            recorder.$isIndicatorHidden.map { _ in () }.eraseToAnyPublisher(),
            preview.$isActive.map { _ in () }.eraseToAnyPublisher(),
            countdownModel.$presentation.map { _ in () }.eraseToAnyPublisher()
        ]
        Publishers.MergeMany(signals)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updateVisibility() }
            .store(in: &subscriptions)
        vm.balancedRimCue
            .sink { [weak self] cue in self?.receiveCue(cue) }
            .store(in: &subscriptions)
    }

    private func receiveCue(_ value: BalancedRimCue) {
        guard DictationViewModel.shared.indicatorStyle == .balancedRim else { return }
        // Reset a preceding session before handling the first-buffer cue.
        if value.kind == .start { updateVisibility() }
        let now = ProcessInfo.processInfo.systemUptime
        cue = (value, now)
        switch value.kind {
        case .start: break
        case .success, .error:
            let next: BalancedRimPhase = value.kind == .success ? .inputted : .error
            feedback = (next, now + BalancedRimMotion.feedbackDwell(for: next, soundDuration: value.duration))
        }
        updateVisibility()
    }

    func updateVisibility() {
        let vm = DictationViewModel.shared
        let preview = IndicatorPreviewSession.shared
        let now = ProcessInfo.processInfo.systemUptime
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard vm.indicatorStyle == .balancedRim, countdownModel.presentation == nil else {
            resetAndHide(); return
        }
        let presentation = IndicatorPresentationState.resolve(
            dictationState: vm.state,
            recorderState: AudioRecorderViewModel.shared.indicatorState,
            previewActive: preview.isActive,
            isErrorFeedback: vm.actionFeedbackIsError && vm.actionFeedbackMessage != nil
        )
        // The recorder has a clickable Stop control; leave that to the overlay.
        guard presentation.source != .recorder else { resetAndHide(); return }
        if lastState != vm.state || lastSource != presentation.source {
            if vm.state == .recording && lastState != .recording {
                feedback = nil
                cue = nil
                phase = nil
                speech.reset()
                smoothedLevel = 0
            } else if presentation.source == .preview && lastSource != .preview {
                speech.reset()
            }
            lastState = vm.state
            lastSource = presentation.source
        }
        if let feedback, now >= feedback.until { self.feedback = nil }
        let isError: Bool
        if case .error = presentation.state { isError = true }
        else { isError = presentation.isErrorFeedback }
        if isError && !errorWasVisible && feedback?.phase != .error {
            feedback = (.error, now + BalancedRimMotion.feedbackDwell(for: .error, soundDuration: nil))
        }
        errorWasVisible = isError
        // Keep the existing error banner available even when normal indicator
        // visibility is Never, but do not light the perimeter for ordinary idle.
        let permitted = vm.notchIndicatorVisibility != .never || presentation.source == .preview
            || isError || feedback?.phase == .error
        guard permitted else { resetAndHide(); return }
        var target: BalancedRimPhase?
        var level = 0.0
        if let feedback {
            target = feedback.phase
        } else if presentation.source == .preview || (vm.state == .recording && vm.isRecordingInputReady) {
            level = Double(presentation.source == .preview ? preview.audioLevel : vm.indicatorLevelMeter.level)
            target = speech.update(level: Float(level), now: now)
        } else if vm.state == .processing {
            target = phase
        }
        guard let target else { beginFade(now: now, reduced: reduced); return }
        fadeUntil = nil
        if !isVisible || cachedScreen == nil || lastDisplayMode != vm.notchIndicatorDisplay { placeOnDisplay(force: true) }
        guard isVisible, let screen = cachedScreen else { return }
        rimView.configure(thickness: vm.balancedRimThickness, radius: vm.balancedRimCornerRadius, scale: screen.backingScaleFactor)
        phase = target
        rimView.show(target, reducedMotion: reduced)
        let dt = min(0.08, max(0.001, now - (lastTick ?? now - 0.033)))
        lastTick = now
        smoothedLevel = BalancedRimMotion.smoothedLevel(current: smoothedLevel, target: target == .speaking ? min(1, max(0, level)) : 0, dt: dt)
        let energy = cue.map { $0.value.energy(at: now - $0.at) } ?? 0
        rimView.updateLight(phase: target, level: smoothedLevel, cue: energy, reducedMotion: reduced)
        FloatingPanelSpacePolicy.applyIndicatorCapturePolicy(to: self, isVisibleInScreenCaptures: vm.indicatorVisibleInScreenCaptures)
        startTimerIfNeeded()
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateVisibility() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func beginFade(now: TimeInterval, reduced: Bool) {
        guard isVisible else { stopTimer(); return }
        if fadeUntil == nil {
            rimView.hide(reducedMotion: reduced)
            fadeUntil = now + (reduced ? 0 : BalancedRimMotion.exit)
        }
        if let fadeUntil, now >= fadeUntil {
            orderOut(nil)
            cachedScreen = nil
            self.fadeUntil = nil
            phase = nil
            cue = nil
            stopTimer()
        } else { startTimerIfNeeded() }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        lastTick = nil
    }

    private func resetAndHide() {
        rimView.hide(reducedMotion: true, immediate: true)
        if isVisible { orderOut(nil) }
        stopTimer()
        cachedScreen = nil
        feedback = nil
        cue = nil
        phase = nil
        lastState = nil
        lastSource = nil
        lastDisplayMode = nil
        errorWasVisible = false
        speech.reset()
        smoothedLevel = 0
        fadeUntil = nil
    }

    private func placeOnDisplay(force: Bool = false) {
        guard !NSScreen.screens.isEmpty else { resetAndHide(); return }
        let vm = DictationViewModel.shared
        let screen = screenResolver.resolveScreen(for: vm.notchIndicatorDisplay)
        if !force, cachedScreen == screen, frame == screen.frame { return }
        cachedScreen = screen
        lastDisplayMode = vm.notchIndicatorDisplay
        setFrame(screen.frame, display: true)
        rimView.layoutSubtreeIfNeeded()
        rimView.configure(thickness: vm.balancedRimThickness, radius: vm.balancedRimCornerRadius, scale: screen.backingScaleFactor)
        FloatingPanelSpacePolicy.orderIndicatorFront(self, displayMode: vm.notchIndicatorDisplay, windowLevel: FloatingPanelSpacePolicy.notchIndicatorWindowLevel, isVisibleInScreenCaptures: vm.indicatorVisibleInScreenCaptures)
    }

    func refreshPlacementForActiveContextChange() {
        guard isVisible else { return }
        placeOnDisplay(force: true)
    }
}
