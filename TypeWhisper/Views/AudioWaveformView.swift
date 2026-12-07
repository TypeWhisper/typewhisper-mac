import AppKit
import SwiftUI

/// Bar heights for the audio waveform, in `0...1` per bar.
///
/// The bars follow the audio level with a center-weighted shape and a slow
/// per-bar drift so they keep moving while the level holds. Attack and release
/// smoothing keeps them from jumping between the 30 Hz level updates. During
/// microphone setup a single bar bounces from left to right instead.
struct AudioWaveformBarModel {
    let barCount: Int
    private(set) var heights: [CGFloat]
    private var lastTick: TimeInterval?

    static let attack: Double = 0.04
    static let release: Double = 0.16
    static let bounceInterval: Double = 0.06
    static let bounceHeight: CGFloat = 0.85

    init(barCount: Int) {
        self.barCount = max(1, barCount)
        heights = Array(repeating: 0, count: self.barCount)
    }

    mutating func advance(to now: TimeInterval, level: Float, setup: Bool) -> [CGFloat] {
        let elapsed = lastTick.map { min(0.1, max(0.001, now - $0)) } ?? 1.0 / 60.0
        lastTick = now
        let level = CGFloat(min(1, max(0, level)))
        let bouncingBar = Int((now / Self.bounceInterval).rounded(.down)) % barCount

        for index in 0..<barCount {
            let target: CGFloat
            if setup {
                target = index == bouncingBar ? Self.bounceHeight : 0
            } else {
                target = level * Self.shape(index, count: barCount) * Self.drift(index, at: now)
            }
            let timeConstant = target > heights[index] ? Self.attack : Self.release
            heights[index] += (target - heights[index]) * CGFloat(1 - exp(-elapsed / timeConstant))
        }
        return heights
    }

    /// Bars near the center reach higher than the outer ones.
    static func shape(_ index: Int, count: Int) -> CGFloat {
        guard count > 1 else { return 1 }
        let position = (Double(index) + 0.5) / Double(count)
        return 0.55 + 0.45 * CGFloat(sin(.pi * position))
    }

    /// Slow oscillation with a different rate per bar, in `0.6...1`.
    static func drift(_ index: Int, at now: TimeInterval) -> CGFloat {
        let rate = 2.2 + 0.65 * Double(index)
        let phase = Double(index) * 2.1
        return 0.8 + 0.2 * CGFloat(sin(now * rate + phase))
    }
}

/// Size and position of the waveform bars.
enum AudioWaveformLayout {
    static let barWidth: CGFloat = 3
    static let barSpacing: CGFloat = 2
    static let maxHeight: CGFloat = 16

    static func width(barCount: Int) -> CGFloat {
        CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barSpacing
    }

    /// Frame of a bar with a height in `0...1`, centered in a view of `viewHeight`.
    static func barFrame(index: Int, height: CGFloat, viewHeight: CGFloat) -> CGRect {
        let barHeight = barWidth + (maxHeight - barWidth) * height
        return CGRect(
            x: CGFloat(index) * (barWidth + barSpacing),
            y: (viewHeight - barHeight) / 2,
            width: barWidth,
            height: barHeight
        )
    }
}

/// Multi-bar audio waveform visualization with setup bounce animation.
///
/// The bars are hidden from accessibility. A view that shows them as the only
/// sign of the input level exposes `levelAccessibilityLabel` and
/// `levelAccessibilityValue(_:)` on its container instead.
struct AudioWaveformView: View {
    static var levelAccessibilityLabel: String {
        localizedAppText("Microphone level", de: "Mikrofonpegel", ja: "マイクレベル", zh: "麦克风电平")
    }

    static func levelAccessibilityValue(_ level: Float) -> String {
        Double(min(1, max(0, level))).formatted(.percent.precision(.fractionLength(0)))
    }

    /// The level and setup state the bars follow, read for every frame.
    typealias Sample = @MainActor () -> (level: Float, isSetup: Bool)

    private let sample: Sample
    private let compact: Bool
    private let color: Color
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    init(audioLevel: Float, isSetup: Bool, compact: Bool = false, color: Color = .primary) {
        self.init(compact: compact, color: color) { (audioLevel, isSetup) }
    }

    /// Reads the level only when the bars draw a frame, so a changing level
    /// does not update the SwiftUI views around them.
    init(compact: Bool = false, color: Color = .primary, sample: @escaping Sample) {
        self.compact = compact
        self.color = color
        self.sample = sample
    }

    private var barCount: Int { compact ? 5 : 8 }

    var body: some View {
        AudioWaveformBars(
            barCount: barCount,
            color: color,
            colorScheme: colorScheme,
            colorSchemeContrast: colorSchemeContrast,
            sample: sample
        )
        .frame(width: AudioWaveformLayout.width(barCount: barCount), height: AudioWaveformLayout.maxHeight)
        .accessibilityHidden(true)
    }
}

/// Puts the bars into layers that advance on their own display link. A
/// TimelineView redrew them through the SwiftUI host, which then updated the
/// whole indicator 60 times per second.
private struct AudioWaveformBars: NSViewRepresentable {
    let barCount: Int
    let color: Color
    /// Not read directly: a change updates the view, which resolves the color again.
    let colorScheme: ColorScheme
    let colorSchemeContrast: ColorSchemeContrast
    let sample: AudioWaveformView.Sample

    func makeNSView(context: Context) -> AudioWaveformBarsView {
        AudioWaveformBarsView(barCount: barCount)
    }

    func updateNSView(_ view: AudioWaveformBarsView, context: Context) {
        view.sample = sample
        view.setBarColor(color.resolve(in: context.environment).cgColor)
    }
}

/// Draws the bars as layers and advances them on the display link of its
/// window while that window is on screen and not covered, and the view is not hidden.
final class AudioWaveformBarsView: NSView {
    var sample: AudioWaveformView.Sample = { (0, false) }

    private var model: AudioWaveformBarModel
    private let barLayers: [CALayer]
    private var displayLink: CADisplayLink?

    var isAdvancing: Bool { displayLink != nil }

    init(barCount: Int) {
        model = AudioWaveformBarModel(barCount: barCount)
        barLayers = (0..<model.barCount).map { _ in
            let barLayer = CALayer()
            barLayer.cornerRadius = AudioWaveformLayout.barWidth / 2
            // Path(roundedRect:cornerRadius:) draws continuous corners.
            barLayer.cornerCurve = .continuous
            return barLayer
        }
        super.init(frame: .zero)
        wantsLayer = true
        barLayers.forEach { layer?.addSublayer($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var barFrames: [CGRect] { barLayers.map(\.frame) }

    // The bars never take the pointer, like the canvas they replace.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutBars()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if let window {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Ordering the window in or out changes its occlusion state.
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowOcclusionDidChange(_:)),
                name: NSWindow.didChangeOcclusionStateNotification,
                object: window
            )
        }
        updateDisplayLink()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateDisplayLink()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateDisplayLink()
    }

    @objc private func windowOcclusionDidChange(_ notification: Notification) {
        updateDisplayLink()
    }

    func setBarColor(_ color: CGColor) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        barLayers.forEach { $0.backgroundColor = color }
        CATransaction.commit()
    }

    /// Advances the bars to `now`, in seconds since the reference date like the
    /// timeline that drove them before.
    func advance(to now: TimeInterval) {
        let sample = sample()
        _ = model.advance(to: now, level: sample.level, setup: sample.isSetup)
        layoutBars()
    }

    private func layoutBars() {
        // Without implicit animations, so every frame shows the model as it is.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, barLayer) in barLayers.enumerated() {
            barLayer.frame = AudioWaveformLayout.barFrame(
                index: index,
                height: model.heights[index],
                viewHeight: bounds.height
            )
        }
        CATransaction.commit()
    }

    private func updateDisplayLink() {
        // A window covered by another one stays visible, so its occlusion state decides.
        let isVisible = window?.isVisible == true
            && window?.occlusionState.contains(.visible) == true
            && !isHiddenOrHasHiddenAncestor
        guard isVisible != isAdvancing else { return }
        if isVisible {
            let link = displayLink(
                target: AudioWaveformDisplayLinkTarget(view: self),
                selector: #selector(AudioWaveformDisplayLinkTarget.step(_:))
            )
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            link.add(to: .main, forMode: .common)
            displayLink = link
            advance(to: Date().timeIntervalSinceReferenceDate)
        } else {
            displayLink?.invalidate()
            displayLink = nil
        }
    }
}

/// A display link keeps a strong reference to its target, so the bars view is
/// held weakly here.
@MainActor
private final class AudioWaveformDisplayLinkTarget: NSObject {
    private weak var view: AudioWaveformBarsView?

    init(view: AudioWaveformBarsView) {
        self.view = view
    }

    @objc func step(_ link: CADisplayLink) {
        guard let view else {
            link.invalidate()
            return
        }
        // The time the frame appears on screen, on the reference-date clock.
        view.advance(to: Date().timeIntervalSinceReferenceDate + link.targetTimestamp - CACurrentMediaTime())
    }
}
