import AppKit
import Combine
import SwiftUI

enum LiveSubtitlesTextSize: String, CaseIterable {
    case small, medium, large

    var layout: (primary: CGFloat, original: CGFloat, panel: NSSize) {
        switch self {
        case .small: (18, 12, NSSize(width: 620, height: 150))
        case .medium: (22, 14, NSSize(width: 760, height: 170))
        case .large: (30, 19, NSSize(width: 1040, height: 240))
        }
    }

    var title: String {
        switch self {
        case .small: String(localized: "liveSubtitles.textSize.small")
        case .medium: String(localized: "liveSubtitles.textSize.medium")
        case .large: String(localized: "liveSubtitles.textSize.large")
        }
    }
}

/// The subtitle bar. It never takes focus and lets clicks through, so it can sit over
/// a call or a video. Under a resting pointer it turns solid and can be dragged.
final class LiveSubtitlesPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        level = FloatingPanelSpacePolicy.notchIndicatorWindowLevel
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class LiveSubtitlesPanelController {
    /// Lines older than this leave the bar, and the bar fades out once all have.
    static let lineLifetime: TimeInterval = 8
    /// Pointer rest over the bar before it can be dragged.
    static let restBeforeInteraction: TimeInterval = 0.6
    static let dimmedAlpha: CGFloat = 0.15

    private weak var service: LiveSubtitlesService?
    private let defaults: UserDefaults
    private var panel: LiveSubtitlesPanel?
    private var fadeOutWorkItem: DispatchWorkItem?
    private var interactionWorkItem: DispatchWorkItem?
    private var mouseMonitors: [Any] = []
    private var hasContent = false
    private var isPointerInside = false
    private var isInteractive = false
    /// The text ran out while the pointer held the bar; it fades once the pointer leaves.
    private var expiredWhileInteractive = false
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    private var sizeSubscription: AnyCancellable?
    private var capturePolicySubscription: AnyCancellable?

    init(service: LiveSubtitlesService, defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
    }

    private var isVisibleInScreenCaptures: Bool {
        defaults.object(forKey: UserDefaultsKeys.indicatorVisibleInScreenCaptures) as? Bool ?? true
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        sizeSubscription = service?.$textSize.removeDuplicates().sink { size in
            let frame = Self.fittedFrame(from: panel.frame, size: size.layout.panel, screens: NSScreen.screens.map(\.visibleFrame))
            if let frame { panel.setFrame(frame, display: true) }
        }
        FloatingPanelSpacePolicy.applyIndicatorCapturePolicy(to: panel, isVisibleInScreenCaptures: isVisibleInScreenCaptures)
        // The setting can change while subtitles run.
        capturePolicySubscription = NotificationCenter.default
            .publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .compactMap { [weak self] _ in self?.isVisibleInScreenCaptures }
            .removeDuplicates()
            .sink { [weak self] isVisible in
                guard let panel = self?.panel else { return }
                FloatingPanelSpacePolicy.applyIndicatorCapturePolicy(to: panel, isVisibleInScreenCaptures: isVisible)
            }
        hasContent = false
        expiredWhileInteractive = false
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        installMouseMonitors()
    }

    func hide() {
        fadeOutWorkItem?.cancel()
        interactionWorkItem?.cancel()
        sizeSubscription = nil
        capturePolicySubscription = nil
        removeMouseMonitors()
        setInteractive(false)
        panel?.orderOut(nil)
        hasContent = false
        expiredWhileInteractive = false
        isPointerInside = false
    }

    /// New or changed text: show the bar and fade it out after the last line expires.
    func contentChanged() {
        guard let panel, panel.isVisible else { return }
        hasContent = true
        expiredWhileInteractive = false
        panel.alphaValue = isPointerInside && !isInteractive ? Self.dimmedAlpha : 1
        fadeOutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isInteractive || self.dragStart != nil {
                    self.expiredWhileInteractive = true
                } else {
                    self.expire()
                }
            }
        }
        fadeOutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.lineLifetime, execute: item)
    }

    private func expire() {
        hasContent = false
        expiredWhileInteractive = false
        interactionWorkItem?.cancel()
        interactionWorkItem = nil
        setInteractive(false)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            self.panel?.animator().alphaValue = 0
        }
    }

    // MARK: Pointer

    private func installMouseMonitors() {
        guard mouseMonitors.isEmpty else { return }
        let handler: (NSEvent) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.pointerMoved() }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: handler) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { event in
            handler(event)
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    private func removeMouseMonitors() {
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
    }

    private func pointerMoved() {
        guard let panel, panel.isVisible, dragStart == nil else { return }
        let inside = hasContent && panel.frame.contains(NSEvent.mouseLocation)
        interactionWorkItem?.cancel()
        if inside {
            isPointerInside = true
            if !isInteractive {
                panel.alphaValue = Self.dimmedAlpha
                let item = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.hasContent, self.isPointerInside else { return }
                        self.setInteractive(true)
                    }
                }
                interactionWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.restBeforeInteraction, execute: item)
            }
        } else if isPointerInside {
            isPointerInside = false
            setInteractive(false)
            if expiredWhileInteractive {
                expire()
            } else {
                panel.alphaValue = hasContent ? 1 : 0
            }
        }
    }

    private func setInteractive(_ interactive: Bool) {
        isInteractive = interactive
        panel?.ignoresMouseEvents = !interactive
        if interactive { panel?.alphaValue = 1 }
    }

    // MARK: Dragging

    func dragChanged() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        if dragStart == nil { dragStart = (mouse, panel.frame.origin) }
        guard let start = dragStart else { return }
        panel.setFrameOrigin(NSPoint(x: start.origin.x + mouse.x - start.mouse.x, y: start.origin.y + mouse.y - start.mouse.y))
    }

    func dragEnded() {
        dragStart = nil
        guard let panel else { return }
        defaults.set(NSStringFromPoint(panel.frame.origin), forKey: UserDefaultsKeys.liveSubtitlesPanelOrigin)
    }

    // MARK: Layout

    private func makePanel() -> LiveSubtitlesPanel {
        let panel = LiveSubtitlesPanel(contentRect: initialFrame())
        if let service {
            let view = LiveSubtitlesOverlayView(
                service: service,
                onDragChanged: { [weak self] in self?.dragChanged() },
                onDragEnded: { [weak self] in self?.dragEnded() }
            )
            let hosting = NSHostingView(rootView: view)
            hosting.sizingOptions = []
            hosting.frame = NSRect(origin: .zero, size: panel.frame.size)
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
        }
        return panel
    }

    private func initialFrame() -> NSRect {
        let screens = NSScreen.screens.map(\.visibleFrame)
        let size = (service?.textSize ?? .medium).layout.panel
        if let stored = defaults.string(forKey: UserDefaultsKeys.liveSubtitlesPanelOrigin),
           let frame = Self.restoredFrame(from: NSPointFromString(stored), size: size, screens: screens) {
            return frame
        }
        let visible = (NSScreen.main?.visibleFrame ?? screens.first) ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.minY + 40)
        return Self.fittedFrame(origin: origin, size: size, screen: visible)
    }

    private nonisolated static var largestPanelSize: NSSize {
        LiveSubtitlesTextSize.allCases.reduce(NSSize.zero) { largest, textSize in
            let panel = textSize.layout.panel
            return NSSize(width: max(largest.width, panel.width), height: max(largest.height, panel.height))
        }
    }

    nonisolated static func restoredFrame(from origin: NSPoint, size: NSSize, screens: [NSRect]) -> NSRect? {
        if let frame = fittedFrame(from: NSRect(origin: origin, size: size), size: size, screens: screens) {
            return frame
        }
        // A partially offscreen drag saved at a larger preset can leave the origin and current size outside the display.
        let largest = largestPanelSize
        let probeSize = NSSize(width: max(size.width, largest.width), height: max(size.height, largest.height))
        guard probeSize != size else { return nil }
        return fittedFrame(from: NSRect(origin: origin, size: probeSize), size: size, screens: screens)
    }

    nonisolated static func fittedFrame(from frame: NSRect, size: NSSize, screens: [NSRect]) -> NSRect? {
        let overlaps = screens.map { ($0, $0.intersection(frame)) }.filter { !$0.1.isNull && !$0.1.isEmpty }
        guard let (screen, _) = overlaps.max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height }) else {
            return nil
        }
        return fittedFrame(origin: frame.origin, size: size, screen: screen)
    }

    private nonisolated static func fittedFrame(origin: NSPoint, size: NSSize, screen: NSRect) -> NSRect {
        let size = NSSize(width: min(size.width, screen.width), height: min(size.height, screen.height))
        let x = min(max(origin.x, screen.minX), max(screen.minX, screen.maxX - size.width))
        let y = min(max(origin.y, screen.minY), max(screen.minY, screen.maxY - size.height))
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }
}

struct LiveSubtitlesOverlayView: View {
    @ObservedObject var service: LiveSubtitlesService
    let onDragChanged: () -> Void
    let onDragEnded: () -> Void

    private func visibleLines(at now: Date) -> [LiveSubtitleLine] {
        let cutoff = now.addingTimeInterval(-LiveSubtitlesPanelController.lineLifetime)
        var shown = service.lines.filter { $0.updatedAt >= cutoff }
        if let draft = service.draft { shown.append(draft) }
        return Array(shown.suffix(2))
    }

    /// When each line on screen expires, so the bar drops it on time.
    private var expiryDates: [Date] {
        let now = Date()
        return service.lines
            .map { $0.updatedAt.addingTimeInterval(LiveSubtitlesPanelController.lineLifetime) }
            .filter { $0 > now }
            .sorted()
    }

    var body: some View {
        TimelineView(.explicit(expiryDates)) { _ in
            content(lines: visibleLines(at: Date()))
        }
    }

    @ViewBuilder
    private func content(lines visibleLines: [LiveSubtitleLine]) -> some View {
        VStack {
            Spacer(minLength: 0)
            if !visibleLines.isEmpty {
                VStack(alignment: .center, spacing: 6) {
                    ForEach(visibleLines) { line in
                        lineView(line)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.black.opacity(service.highContrast ? 1 : 0.78))
                )
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .global)
                        .onChanged { _ in onDragChanged() }
                        .onEnded { _ in onDragEnded() }
                )
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private func lineView(_ line: LiveSubtitleLine) -> some View {
        let primary = line.translation ?? line.original
        VStack(spacing: 2) {
            // A long line keeps its newest words in view.
            Text(primary)
                .font(.system(size: service.textSize.layout.primary, weight: .semibold))
                .foregroundStyle(.white.opacity(line.isFinal ? 1 : 0.8))
                .lineLimit(2)
                .truncationMode(.head)
            if service.showsOriginal, line.translation != nil {
                Text(line.original)
                    .font(.system(size: service.textSize.layout.original))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }
}
