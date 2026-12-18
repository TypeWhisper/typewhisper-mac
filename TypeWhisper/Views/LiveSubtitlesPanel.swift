import AppKit
import SwiftUI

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
    static let panelSize = NSSize(width: 760, height: 170)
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
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?

    init(service: LiveSubtitlesService, defaults: UserDefaults = .standard) {
        self.service = service
        self.defaults = defaults
    }

    func show() {
        let panel = panel ?? makePanel()
        self.panel = panel
        FloatingPanelSpacePolicy.applyIndicatorCapturePolicy(
            to: panel,
            isVisibleInScreenCaptures: defaults.object(forKey: UserDefaultsKeys.indicatorVisibleInScreenCaptures) as? Bool ?? true
        )
        hasContent = false
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        installMouseMonitors()
    }

    func hide() {
        fadeOutWorkItem?.cancel()
        interactionWorkItem?.cancel()
        removeMouseMonitors()
        setInteractive(false)
        panel?.orderOut(nil)
        hasContent = false
        isPointerInside = false
    }

    /// New or changed text: show the bar and fade it out after the last line expires.
    func contentChanged() {
        guard let panel, panel.isVisible else { return }
        hasContent = true
        panel.alphaValue = isPointerInside && !isInteractive ? Self.dimmedAlpha : 1
        fadeOutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isInteractive else { return }
                self.hasContent = false
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.3
                    self.panel?.animator().alphaValue = 0
                }
            }
        }
        fadeOutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.lineLifetime, execute: item)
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
                    MainActor.assumeIsolated { self?.setInteractive(true) }
                }
                interactionWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.restBeforeInteraction, execute: item)
            }
        } else if isPointerInside {
            isPointerInside = false
            setInteractive(false)
            panel.alphaValue = hasContent ? 1 : 0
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
        let panel = LiveSubtitlesPanel(contentRect: NSRect(origin: initialOrigin(), size: Self.panelSize))
        if let service {
            let view = LiveSubtitlesOverlayView(
                service: service,
                onDragChanged: { [weak self] in self?.dragChanged() },
                onDragEnded: { [weak self] in self?.dragEnded() }
            )
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(origin: .zero, size: Self.panelSize)
            hosting.autoresizingMask = [.width, .height]
            panel.contentView = hosting
        }
        return panel
    }

    private func initialOrigin() -> NSPoint {
        let screens = NSScreen.screens
        if let stored = defaults.string(forKey: UserDefaultsKeys.liveSubtitlesPanelOrigin) {
            let origin = NSPointFromString(stored)
            let frame = NSRect(origin: origin, size: Self.panelSize)
            if screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
                return origin
            }
        }
        let visible = (NSScreen.main ?? screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: visible.midX - Self.panelSize.width / 2, y: visible.minY + 40)
    }
}

struct LiveSubtitlesOverlayView: View {
    @ObservedObject var service: LiveSubtitlesService
    let onDragChanged: () -> Void
    let onDragEnded: () -> Void

    private var visibleLines: [LiveSubtitleLine] {
        let cutoff = Date().addingTimeInterval(-LiveSubtitlesPanelController.lineLifetime)
        var shown = service.lines.filter { $0.updatedAt >= cutoff }
        if let draft = service.draft { shown.append(draft) }
        return Array(shown.suffix(2))
    }

    var body: some View {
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
                        .fill(Color.black.opacity(0.78))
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
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white.opacity(line.isFinal ? 1 : 0.8))
                .lineLimit(2)
                .truncationMode(.head)
            if service.showsOriginal, line.translation != nil {
                Text(line.original)
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: LiveSubtitlesPanelController.panelSize.width - 36)
        .fixedSize(horizontal: false, vertical: true)
    }
}
