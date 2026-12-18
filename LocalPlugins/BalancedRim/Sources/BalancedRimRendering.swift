import AppKit
import CoreImage
import QuartzCore

/// Geometry is rasterized only when a setting or backing scale changes. The
/// resulting small nine-slice masks stretch along the display's straight edges;
/// their corners and Gaussian falloff retain their original size. During speech
/// and cue playback only composited colour and opacity change.
@MainActor
final class BalancedRimRenderingView: NSView {
    private let surface = CALayer()
    private let far = CALayer()
    private let near = CALayer()
    private let solid = CALayer()
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var geometry: (thickness: Double, radius: Double, scale: CGFloat)?
    private var phase: BalancedRimPhase?
    private(set) var illuminated = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        surface.opacity = 0
        surface.masksToBounds = true
        layer?.addSublayer(surface)
        for child in [far, near, solid] {
            child.opacity = 0
            surface.addSublayer(child)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = bounds
        for child in [far, near, solid] {
            child.frame = surface.bounds
            child.mask?.frame = child.bounds
        }
        CATransaction.commit()
    }

    func configure(thickness: Double, radius: Double, scale: CGFloat) {
        let thickness = BalancedRimGeometry.thickness(thickness)
        let radius = BalancedRimGeometry.radius(radius)
        guard geometry?.thickness != thickness || geometry?.radius != radius || geometry?.scale != scale else { return }
        // All three masks are built before swapping any of them, so a failed
        // allocation can never leave an unmasked full-screen colour layer.
        guard let core = maskImage(width: thickness, radius: radius, blur: BalancedRimGeometry.solidBlur, scale: scale),
              let middle = maskImage(width: thickness + 9, radius: radius, blur: 12, scale: scale),
              let outer = maskImage(width: thickness + 20, radius: radius, blur: 32, scale: scale) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.cornerRadius = radius
        for (child, image) in [(solid, core), (near, middle), (far, outer)] {
            let mask = CALayer()
            mask.frame = child.bounds
            mask.contents = image
            mask.contentsScale = scale
            mask.contentsGravity = .resize
            // Stretch only a tiny central rectangle, preserving the rounded
            // corner caps and the inward blur distance in logical points.
            mask.contentsCenter = CGRect(x: 0.49, y: 0.49, width: 0.02, height: 0.02)
            child.mask = mask
        }
        geometry = (thickness, radius, scale)
        CATransaction.commit()
    }

    private func maskImage(width: Double, radius: Double, blur: Double, scale: CGFloat) -> CGImage? {
        let side = 256.0
        let pad = ceil(blur * 4) + 4
        let pixels = Int(ceil((side + 2 * pad) * scale))
        guard let bitmap = CGContext(data: nil, width: pixels, height: pixels,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.scaleBy(x: scale, y: scale)
        bitmap.translateBy(x: pad, y: pad)
        let outer = CGRect(x: -pad, y: -pad, width: side + 2 * pad, height: side + 2 * pad)
        let inner = CGRect(x: width, y: width, width: side - 2 * width, height: side - 2 * width)
        let path = CGMutablePath()
        path.addRoundedRect(in: outer, cornerWidth: radius + pad, cornerHeight: radius + pad)
        path.addRoundedRect(in: inner, cornerWidth: max(0, radius - width), cornerHeight: max(0, radius - width))
        bitmap.setFillColor(CGColor(gray: 1, alpha: 1))
        bitmap.addPath(path)
        bitmap.fillPath(using: .evenOdd)
        guard let image = bitmap.makeImage() else { return nil }
        let blurred = CIImage(cgImage: image).applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blur * scale])
        return context.createCGImage(blurred, from: CGRect(x: pad * scale, y: pad * scale, width: side * scale, height: side * scale))
    }

    func show(_ next: BalancedRimPhase, reducedMotion: Bool) {
        guard geometry != nil else { return }
        if next != phase {
            phase = next
            let (r, g, b) = next.rgb
            let color = CGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
            for child in [far, near, solid] {
                let from = child.presentation()?.backgroundColor ?? child.backgroundColor
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                child.backgroundColor = color
                CATransaction.commit()
                if !reducedMotion, illuminated, let from {
                    let animation = CABasicAnimation(keyPath: "backgroundColor")
                    animation.fromValue = from
                    animation.toValue = color
                    animation.duration = BalancedRimMotion.crossfade
                    animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    child.add(animation, forKey: "rim-colour")
                } else { child.removeAnimation(forKey: "rim-colour") }
            }
        }
        if !illuminated {
            illuminated = true
            setOpacity(surface, 1, duration: reducedMotion ? 0 : BalancedRimMotion.entrance)
        }
    }

    func updateLight(phase: BalancedRimPhase, level: Double, cue: Double, reducedMotion: Bool) {
        let base: Double = switch phase {
        case .speaking: 0.65
        case .silent: 0.40
        case .inputted: 0.72
        case .error: 0.70
        }
        let v = reducedMotion ? 0 : level
        let e = reducedMotion ? 0 : cue
        let depth = 0.78
        let accent = depth * (e * 0.36 + v * 0.24)
        let ambient = min(0.94, 0.72 * (base * 0.62 + 0.14 + accent))
        let duration = reducedMotion ? 0 : 0.033
        setOpacity(solid, Float(min(0.98, base + 0.16 + accent * 0.23)), duration: duration)
        setOpacity(near, Float(ambient * min(0.65, 0.27 + depth * (v * 0.18 + e * 0.22)) * 2), duration: duration)
        setOpacity(far, Float(ambient * min(0.82, 0.34 + depth * (v * 0.28 + e * 0.32)) * 2), duration: duration)
    }

    func hide(reducedMotion: Bool, immediate: Bool = false) {
        illuminated = false
        setOpacity(surface, 0, duration: reducedMotion || immediate ? 0 : BalancedRimMotion.exit)
    }

    private func setOpacity(_ target: CALayer, _ opacity: Float, duration: TimeInterval) {
        guard target.opacity != opacity || duration == 0 else { return }
        let from = target.presentation()?.opacity ?? target.opacity
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        target.opacity = opacity
        CATransaction.commit()
        guard duration > 0 else { target.removeAnimation(forKey: "rim-opacity"); return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = opacity
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: duration <= 0.033 ? .linear : .easeOut)
        target.add(animation, forKey: "rim-opacity")
    }
}
