import AppKit
import SwiftUI
import XCTest
@testable import TypeWhisper

final class AudioWaveformBarModelTests: XCTestCase {
    private let frame: TimeInterval = 1.0 / 60.0

    private func run(_ model: inout AudioWaveformBarModel, from start: TimeInterval, seconds: TimeInterval, level: Float, setup: Bool = false) -> [CGFloat] {
        var heights: [CGFloat] = []
        var now = start
        while now < start + seconds {
            heights = model.advance(to: now, level: level, setup: setup)
            now += frame
        }
        return heights
    }

    func testBarsStayFlatWithoutSignal() {
        var model = AudioWaveformBarModel(barCount: 5)

        let heights = run(&model, from: 10, seconds: 1, level: 0)

        XCTAssertEqual(heights.count, 5)
        XCTAssertTrue(heights.allSatisfy { $0 == 0 })
    }

    func testBarsRiseWithSignalAndStayInRange() {
        var model = AudioWaveformBarModel(barCount: 5)

        let heights = run(&model, from: 10, seconds: 1, level: 1)

        XCTAssertTrue(heights.allSatisfy { $0 > 0.3 && $0 <= 1 }, "\(heights)")
    }

    func testCenterBarsReachHigherThanOuterBars() {
        var model = AudioWaveformBarModel(barCount: 5)
        var sums = Array(repeating: CGFloat(0), count: 5)
        var now: TimeInterval = 10

        for _ in 0..<600 {
            let heights = model.advance(to: now, level: 1, setup: false)
            for (index, height) in heights.enumerated() { sums[index] += height }
            now += frame
        }

        XCTAssertGreaterThan(sums[2], sums[0])
        XCTAssertGreaterThan(sums[2], sums[4])
    }

    func testReleaseIsSlowerThanAttack() {
        var model = AudioWaveformBarModel(barCount: 5)
        let raised = run(&model, from: 10, seconds: 1, level: 1)

        let dropped = model.advance(to: 11, level: 0, setup: false)

        for (before, after) in zip(raised, dropped) {
            XCTAssertGreaterThan(after, before * 0.8)
            XCTAssertLessThan(after, before)
        }
    }

    func testLevelIsClamped() {
        var model = AudioWaveformBarModel(barCount: 3)

        let heights = run(&model, from: 10, seconds: 1, level: 4)

        XCTAssertTrue(heights.allSatisfy { $0 <= 1 })
    }

    func testSetupBounceMovesAcrossBars() {
        var model = AudioWaveformBarModel(barCount: 5)
        var tallest = Set<Int>()
        var now: TimeInterval = 10

        for _ in 0..<60 {
            let heights = model.advance(to: now, level: 0, setup: true)
            if let index = heights.indices.max(by: { heights[$0] < heights[$1] }) {
                tallest.insert(index)
            }
            now += frame
        }

        XCTAssertEqual(tallest, Set(0..<5))
    }
}

final class AudioWaveformLayoutTests: XCTestCase {
    func testWidthFitsCompactAndFullWaveforms() {
        XCTAssertEqual(AudioWaveformLayout.width(barCount: 5), 23)
        XCTAssertEqual(AudioWaveformLayout.width(barCount: 8), 38)
    }

    func testBarFramesSpanFromDotToFullHeightAroundTheCenter() {
        let flat = AudioWaveformLayout.barFrame(index: 0, height: 0, viewHeight: AudioWaveformLayout.maxHeight)
        let full = AudioWaveformLayout.barFrame(index: 4, height: 1, viewHeight: AudioWaveformLayout.maxHeight)

        XCTAssertEqual(flat, CGRect(x: 0, y: 6.5, width: 3, height: 3))
        XCTAssertEqual(full, CGRect(x: 20, y: 0, width: 3, height: 16))
        XCTAssertEqual(full.maxX, AudioWaveformLayout.width(barCount: 5))
    }
}

@MainActor
final class AudioWaveformBarsViewTests: XCTestCase {
    private let frame: TimeInterval = 1.0 / 60.0

    private func makeView(barCount: Int = 5) -> AudioWaveformBarsView {
        let view = AudioWaveformBarsView(barCount: barCount)
        view.frame = CGRect(
            x: 0,
            y: 0,
            width: AudioWaveformLayout.width(barCount: barCount),
            height: AudioWaveformLayout.maxHeight
        )
        return view
    }

    func testBarsFollowTheModelWithoutImplicitAnimations() {
        let view = makeView()
        view.sample = { (1, false) }
        var model = AudioWaveformBarModel(barCount: 5)
        var now: TimeInterval = 10

        for _ in 0..<30 {
            view.advance(to: now)
            let heights = model.advance(to: now, level: 1, setup: false)
            let expected = heights.indices.map {
                AudioWaveformLayout.barFrame(index: $0, height: heights[$0], viewHeight: AudioWaveformLayout.maxHeight)
            }
            XCTAssertEqual(view.barFrames, expected)
            now += frame
        }

        let animations = view.layer?.sublayers?.compactMap { $0.animationKeys() }.flatMap { $0 } ?? []
        XCTAssertTrue(animations.isEmpty, "\(animations)")
    }

    func testBarsReadTheLevelForEveryFrame() {
        let view = makeView()
        let meter = IndicatorLevelMeter()
        view.sample = { (meter.level, false) }
        var now: TimeInterval = 10

        for _ in 0..<30 {
            view.advance(to: now)
            now += frame
        }
        XCTAssertTrue(view.barFrames.allSatisfy { $0.height == AudioWaveformLayout.barWidth })

        meter.update(1)
        for _ in 0..<30 {
            view.advance(to: now)
            now += frame
        }
        XCTAssertTrue(view.barFrames.allSatisfy { $0.height > AudioWaveformLayout.barWidth }, "\(view.barFrames)")
    }

    func testSetupBounceMovesAcrossBars() {
        let view = makeView()
        view.sample = { (0, true) }
        var tallest = Set<Int>()
        var now: TimeInterval = 10

        for _ in 0..<60 {
            view.advance(to: now)
            let heights = view.barFrames.map(\.height)
            if let index = heights.indices.max(by: { heights[$0] < heights[$1] }) {
                tallest.insert(index)
            }
            now += frame
        }

        XCTAssertEqual(tallest, Set(0..<5))
    }

    func testBarsDoNotAdvanceWhileTheirWindowIsNotOnScreen() {
        let view = makeView()
        XCTAssertFalse(view.isAdvancing)

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView?.addSubview(view)
        XCTAssertFalse(view.isAdvancing)

        view.removeFromSuperview()
        XCTAssertFalse(view.isAdvancing)
    }

    func testBarsTakeTheResolvedColorAndNeverThePointer() {
        let view = makeView()
        var environment = EnvironmentValues()
        environment.colorScheme = .dark
        let color = Color.primary.resolve(in: environment).cgColor

        view.setBarColor(color)

        XCTAssertTrue(view.layer?.sublayers?.allSatisfy { $0.backgroundColor == color } == true)
        XCTAssertNil(view.hitTest(CGPoint(x: 1, y: 8)))
    }
}
