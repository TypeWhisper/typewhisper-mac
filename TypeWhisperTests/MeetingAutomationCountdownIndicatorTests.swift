import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import TypeWhisper

@MainActor
final class MeetingAutomationCountdownIndicatorTests: XCTestCase {
    func testCountdownTypographyUsesOneSharedFontSize() {
        XCTAssertEqual(CalendarMeetingCountdownTypography.fontSize, 11)
    }

    func testStartPresentationPublishesTitleStartAndDeadline() {
        let model = CalendarMeetingCountdownModel()
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let deadline = startedAt.addingTimeInterval(5)

        model.presentStart(
            title: "Planning",
            startedAt: startedAt,
            deadline: deadline,
            onCancel: {}
        )

        XCTAssertEqual(
            model.presentation,
            CalendarMeetingCountdownPresentation(
                kind: .start(title: "Planning"),
                startedAt: startedAt,
                deadline: deadline
            )
        )
    }

    func testAutoStopPresentationPublishesStartAndDeadlineWithoutMeetingData() {
        let model = CalendarMeetingCountdownModel()
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let deadline = startedAt.addingTimeInterval(15)

        model.presentAutoStop(startedAt: startedAt, deadline: deadline) {}

        XCTAssertEqual(
            model.presentation,
            CalendarMeetingCountdownPresentation(
                kind: .autoStop,
                startedAt: startedAt,
                deadline: deadline
            )
        )
    }

    func testCountdownRoundsUpAndClampsAtZero() {
        let deadline = Date(timeIntervalSince1970: 100)

        XCTAssertEqual(
            CalendarMeetingCountdown.remainingSeconds(
                deadline: deadline,
                now: Date(timeIntervalSince1970: 98.01)
            ),
            2
        )
        XCTAssertEqual(
            CalendarMeetingCountdown.remainingSeconds(deadline: deadline, now: deadline),
            0
        )
        XCTAssertEqual(
            CalendarMeetingCountdown.remainingSeconds(
                deadline: deadline,
                now: deadline.addingTimeInterval(10)
            ),
            0
        )
    }

    func testCountdownFractionIsClamped() {
        let startedAt = Date(timeIntervalSince1970: 100)
        let deadline = startedAt.addingTimeInterval(20)

        XCTAssertEqual(
            CalendarMeetingCountdown.remainingFraction(
                startedAt: startedAt,
                deadline: deadline,
                now: startedAt.addingTimeInterval(10)
            ),
            0.5,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            CalendarMeetingCountdown.remainingFraction(
                startedAt: startedAt,
                deadline: deadline,
                now: startedAt.addingTimeInterval(-10)
            ),
            1
        )
        XCTAssertEqual(
            CalendarMeetingCountdown.remainingFraction(
                startedAt: startedAt,
                deadline: deadline,
                now: deadline.addingTimeInterval(10)
            ),
            0
        )
    }

    func testCountdownCadenceUsesThirtyHertzAndReducedMotionUsesOneSecond() {
        XCTAssertEqual(
            CalendarMeetingCountdown.minimumInterval(reduceMotion: false),
            1.0 / 30.0,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            CalendarMeetingCountdown.minimumInterval(reduceMotion: true),
            1,
            accuracy: 0.000_001
        )
    }

    func testStartCancelRunsAtMostOnceAndRemovesKeyboardAction() {
        let hotkeyService = HotkeyService()
        let model = CalendarMeetingCountdownModel(hotkeyService: hotkeyService)
        var cancellationCount = 0
        model.presentStart(
            title: "Planning",
            startedAt: .now,
            deadline: .now.addingTimeInterval(5)
        ) {
            cancellationCount += 1
        }

        XCTAssertTrue(hotkeyService.hasMeetingCountdownActionForTesting())
        model.cancelStart()
        model.cancelStart()

        XCTAssertEqual(cancellationCount, 1)
        XCTAssertNil(model.presentation)
        XCTAssertFalse(hotkeyService.hasMeetingCountdownActionForTesting())
    }

    func testIndicatorButtonMarksBackgroundInteractionBeforeRunningAction() throws {
        var events: [String] = []
        let model = CalendarMeetingCountdownModel(onButtonAction: {
            events.append("background")
        })
        model.presentAutoStop(
            startedAt: .now,
            deadline: .now.addingTimeInterval(15)
        ) {
            events.append("continue")
        }
        let presentation = try XCTUnwrap(model.presentation)

        model.action(for: presentation)()

        XCTAssertEqual(events, ["background", "continue"])
        XCTAssertNil(model.presentation)
    }

    func testKeyboardShortcutCancelsStartAndIsNotRegisteredForAutoStop() {
        let hotkeyService = HotkeyService()
        let model = CalendarMeetingCountdownModel(hotkeyService: hotkeyService)
        var cancellationCount = 0

        model.presentStart(
            title: "Planning",
            startedAt: .now,
            deadline: .now.addingTimeInterval(5)
        ) {
            cancellationCount += 1
        }
        hotkeyService.performMeetingCountdownActionForTesting()

        XCTAssertEqual(cancellationCount, 1)
        XCTAssertFalse(hotkeyService.hasMeetingCountdownActionForTesting())

        model.presentAutoStop(
            startedAt: .now,
            deadline: .now.addingTimeInterval(15)
        ) {}
        XCTAssertFalse(hotkeyService.hasMeetingCountdownActionForTesting())
    }

    func testTypedDismissCannotRemoveOtherCountdownKind() {
        let model = CalendarMeetingCountdownModel()
        let startedAt = Date(timeIntervalSince1970: 100)

        model.presentAutoStop(
            startedAt: startedAt,
            deadline: startedAt.addingTimeInterval(15)
        ) {}
        let autoStop = model.presentation
        model.dismissStart()
        XCTAssertEqual(model.presentation, autoStop)

        model.dismissAutoStop()
        XCTAssertNil(model.presentation)

        model.presentStart(
            title: "Planning",
            startedAt: startedAt,
            deadline: startedAt.addingTimeInterval(5)
        ) {}
        let start = model.presentation
        model.dismissAutoStop()
        XCTAssertEqual(model.presentation, start)
    }

    func testReplacedPresentationRejectsLateAction() throws {
        let model = CalendarMeetingCountdownModel()
        var firstActionCount = 0
        var secondActionCount = 0
        let firstStart = Date(timeIntervalSince1970: 100)
        model.presentStart(
            title: "First",
            startedAt: firstStart,
            deadline: firstStart.addingTimeInterval(5)
        ) {
            firstActionCount += 1
        }
        let firstPresentation = try XCTUnwrap(model.presentation)
        let delayedFirstAction = model.action(for: firstPresentation)

        let secondStart = Date(timeIntervalSince1970: 200)
        model.presentAutoStop(
            startedAt: secondStart,
            deadline: secondStart.addingTimeInterval(15)
        ) {
            secondActionCount += 1
        }
        let secondPresentation = try XCTUnwrap(model.presentation)
        let currentAction = model.action(for: secondPresentation)

        delayedFirstAction()
        XCTAssertEqual(firstActionCount, 0)
        XCTAssertEqual(secondActionCount, 0)
        XCTAssertEqual(model.presentation, secondPresentation)

        currentAction()
        XCTAssertEqual(firstActionCount, 0)
        XCTAssertEqual(secondActionCount, 1)
        XCTAssertNil(model.presentation)
    }

    func testQueuedKeyboardShortcutCannotInvokeReplacementCountdown() async throws {
        let hotkeyService = HotkeyService()
        let model = CalendarMeetingCountdownModel(hotkeyService: hotkeyService)
        var firstCancellationCount = 0
        var replacementCancellationCount = 0

        model.presentStart(
            title: "First",
            startedAt: .now,
            deadline: .now.addingTimeInterval(5)
        ) {
            firstCancellationCount += 1
        }
        let queuedAction = try XCTUnwrap(
            hotkeyService.queueMeetingCountdownActionForTesting()
        )

        model.presentStart(
            title: "Replacement",
            startedAt: .now,
            deadline: .now.addingTimeInterval(5)
        ) {
            replacementCancellationCount += 1
        }
        await queuedAction.value

        XCTAssertEqual(firstCancellationCount, 0)
        XCTAssertEqual(replacementCancellationCount, 0)

        hotkeyService.performMeetingCountdownActionForTesting()
        XCTAssertEqual(replacementCancellationCount, 1)
    }

    func testPresentingCountdownDoesNotCreateAdditionalWindow() {
        let knownWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let model = CalendarMeetingCountdownModel()

        model.presentStart(
            title: "Planning",
            startedAt: .now,
            deadline: .now.addingTimeInterval(5)
        ) {}

        XCTAssertEqual(Set(NSApp.windows.map(ObjectIdentifier.init)), knownWindows)
    }

    func testAccessibilityIdentifiersAreStable() {
        XCTAssertEqual(
            CalendarMeetingCountdownIndicatorAccessibility.startIndicator,
            "calendarMeeting.startCountdown.indicator"
        )
        XCTAssertEqual(
            CalendarMeetingCountdownIndicatorAccessibility.startCountdown,
            "calendarMeeting.startCountdown.countdown"
        )
        XCTAssertEqual(
            CalendarMeetingCountdownIndicatorAccessibility.cancelStart,
            "calendarMeeting.startCountdown.cancel"
        )
        XCTAssertEqual(
            CalendarMeetingCountdownIndicatorAccessibility.autoStopIndicator,
            "calendarMeeting.autoStopIndicator"
        )
        XCTAssertEqual(
            CalendarMeetingCountdownIndicatorAccessibility.autoStopCountdown,
            "calendarMeeting.autoStopIndicator.countdown"
        )
        XCTAssertEqual(
            CalendarMeetingCountdownIndicatorAccessibility.continueRecording,
            "calendarMeeting.autoStopIndicator.continue"
        )
    }

    func testCountdownOverridesNeverVisibilityAndFullscreenSuppressionOnlyWhilePresented() {
        XCTAssertTrue(CalendarMeetingCountdownIndicatorPolicy.shouldShow(
            normalVisibilityAllowsPresentation: false,
            countdownPresented: true
        ))
        XCTAssertFalse(CalendarMeetingCountdownIndicatorPolicy.shouldShow(
            normalVisibilityAllowsPresentation: false,
            countdownPresented: false
        ))
        XCTAssertFalse(CalendarMeetingCountdownIndicatorPolicy.shouldSuppressForFullscreen(
            normallySuppressed: true,
            countdownPresented: true
        ))
        XCTAssertTrue(CalendarMeetingCountdownIndicatorPolicy.shouldSuppressForFullscreen(
            normallySuppressed: true,
            countdownPresented: false
        ))
    }

    func testStartCountdownUsesBottomOverlayWhileAutoStopKeepsPreferredIndicator() {
        for style in IndicatorStyle.allCases {
            XCTAssertEqual(
                CalendarMeetingCountdownIndicatorPolicy.activeStyle(
                    preferredStyle: style,
                    countdownKind: .start(title: "Planning")
                ),
                .overlay
            )
            XCTAssertEqual(
                CalendarMeetingCountdownIndicatorPolicy.activeStyle(preferredStyle: style, countdownKind: .autoStop),
                style
            )
            XCTAssertEqual(
                CalendarMeetingCountdownIndicatorPolicy.activeStyle(preferredStyle: style, countdownKind: nil),
                style
            )
        }
        for position in OverlayPosition.allCases {
            XCTAssertEqual(
                CalendarMeetingCountdownIndicatorPolicy.overlayPosition(
                    preferredPosition: position,
                    countdownKind: .start(title: "Planning")
                ),
                .bottom
            )
            XCTAssertEqual(
                CalendarMeetingCountdownIndicatorPolicy.overlayPosition(
                    preferredPosition: position,
                    countdownKind: .autoStop
                ),
                position
            )
        }
    }

    func testAutoStopCountdownLeavesRoomForTheWholeWarningInEveryStyle() {
        let presentation = CalendarMeetingCountdownPresentation(
            kind: .autoStop,
            startedAt: Date(timeIntervalSince1970: 0),
            deadline: Date(timeIntervalSince1970: 15)
        )
        let font = NSFont.systemFont(ofSize: CalendarMeetingCountdownTypography.fontSize, weight: .medium)
        func width(_ text: String) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        let textWidth = [
            presentation.kind.headline,
            presentation.kind.detail(remainingSeconds: 15),
            presentation.kind.detail(remainingSeconds: 1)
        ].map(width).max() ?? 0
        let actionWidth = width(presentation.kind.actionTitle)
            + 2 * CalendarMeetingCountdownRowLayout.actionHorizontalPadding

        for style in IndicatorStyle.allCases {
            let surfaceWidth = IndicatorFeedbackPanelLayout.countdownWidth(for: style, presentation: presentation)
            let rowChrome = 2 * IndicatorFeedbackPanelLayout.contentPadding(for: style)
                + CalendarMeetingCountdownRowLayout.iconWidth
                + 3 * CalendarMeetingCountdownRowLayout.spacing
                + CalendarMeetingCountdownRowLayout.minimumGap
                + actionWidth
            XCTAssertGreaterThanOrEqual(surfaceWidth - rowChrome, textWidth, "\(style)")
            XCTAssertEqual(
                IndicatorFeedbackPanelLayout.panelSize(
                    for: style,
                    isFeedbackInteractive: true,
                    countdown: presentation
                ).width,
                surfaceWidth,
                "\(style)"
            )
        }
    }

    func testLongEventTitleWidensStartCountdownOnlyUpToTheHostingWidth() {
        let presentation = CalendarMeetingCountdownPresentation(
            kind: .start(title: String(repeating: "Quarterly planning ", count: 20)),
            startedAt: Date(timeIntervalSince1970: 0),
            deadline: Date(timeIntervalSince1970: 5)
        )

        XCTAssertEqual(
            IndicatorFeedbackPanelLayout.countdownWidth(for: .overlay, presentation: presentation),
            IndicatorFeedbackPanelLayout.hostingSize(for: .overlay).width
        )
    }

    func testOverlayStartUsesStandaloneHeightWhileAutoStopKeepsRecorderStatusHeight() {
        let startSize = IndicatorFeedbackPanelLayout.panelSize(
            for: .overlay,
            isFeedbackInteractive: true,
            countdown: CalendarMeetingCountdownPresentation(
                kind: .start(title: "Planning"),
                startedAt: .now,
                deadline: .now.addingTimeInterval(5)
            )
        )
        let autoStopSize = IndicatorFeedbackPanelLayout.panelSize(
            for: .overlay,
            isFeedbackInteractive: true,
            countdown: CalendarMeetingCountdownPresentation(
                kind: .autoStop,
                startedAt: .now,
                deadline: .now.addingTimeInterval(15)
            )
        )

        XCTAssertEqual(startSize.height, IndicatorFeedbackPanelLayout.feedbackBodyHeight)
        XCTAssertEqual(
            autoStopSize.height,
            IndicatorFeedbackPanelLayout.overlayStatusHeight
                + IndicatorFeedbackPanelLayout.feedbackBodyHeight
        )
    }

    func testPanelsRemainNonactivatingAndAcceptFirstMouse() throws {
        guard let screen = NSScreen.screens.first else {
            throw XCTSkip("Indicator panel tests require an available screen")
        }
        let model = CalendarMeetingCountdownModel()
        let resolver = IndicatorScreenResolver(
            focusedElementPositionProvider: { nil },
            focusedWindowFrameProvider: { nil },
            frontmostApplicationProvider: { nil },
            mouseLocationProvider: { CGPoint(x: screen.frame.midX, y: screen.frame.midY) },
            screensProvider: { [screen] },
            mainScreenProvider: { screen },
            windowFrameProvider: { _ in nil }
        )
        let notch = NotchIndicatorPanel(
            screenResolver: resolver,
            displayModeProvider: { .activeScreen },
            countdownModel: model,
            content: { _ in Color.black }
        )
        let overlay = OverlayIndicatorPanel(
            screenResolver: resolver,
            displayModeProvider: { .activeScreen },
            overlayPositionProvider: { .top },
            countdownModel: model,
            content: { Color.black }
        )
        let minimal = MinimalIndicatorPanel(
            screenResolver: resolver,
            displayModeProvider: { .activeScreen },
            overlayPositionProvider: { .top },
            countdownModel: model,
            content: { Color.black }
        )
        let panels: [NSPanel] = [notch, overlay, minimal]

        for panel in panels {
            XCTAssertFalse(panel.canBecomeKey)
            XCTAssertFalse(panel.canBecomeMain)
            let content = try XCTUnwrap(panel.contentView)
            content.layoutSubtreeIfNeeded()
            let point = content.convert(
                CGPoint(x: content.bounds.midX, y: content.bounds.midY),
                to: content.superview
            )
            let hitView = try XCTUnwrap(content.hitTest(point))
            XCTAssertTrue(hitView.acceptsFirstMouse(for: nil))
        }
    }

    func testStartCountdownUsesBottomWhileAutoStopStaysAtPreferredPositionWithoutTakingFocus() async throws {
        guard let screen = NSScreen.screens.first else {
            throw XCTSkip("Indicator panel tests require an available screen")
        }
        let model = CalendarMeetingCountdownModel()
        let resolver = IndicatorScreenResolver(
            focusedElementPositionProvider: { nil },
            focusedWindowFrameProvider: { nil },
            frontmostApplicationProvider: { nil },
            mouseLocationProvider: { CGPoint(x: screen.frame.midX, y: screen.frame.midY) },
            screensProvider: { [screen] },
            mainScreenProvider: { screen },
            windowFrameProvider: { _ in nil }
        )
        let panel = OverlayIndicatorPanel(
            screenResolver: resolver,
            displayModeProvider: { .activeScreen },
            overlayPositionProvider: { .top },
            countdownModel: model,
            content: { MeetingCountdownTestContent(model: model) }
        )
        defer { panel.dismiss() }
        let originalKeyWindow = NSApp.keyWindow
        let originalMainWindow = NSApp.mainWindow
        let originalFrontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let container = try XCTUnwrap(panel.contentView as? IndicatorHostingContainerView)

        model.presentStart(title: "Planning", startedAt: .now, deadline: .now.addingTimeInterval(5)) {}
        panel.show()

        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.frame.midX, screen.visibleFrame.midX, accuracy: 0.5)
        XCTAssertEqual(panel.frame.minY, screen.visibleFrame.minY + 20, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, IndicatorFeedbackPanelLayout.feedbackBodyHeight)
        XCTAssertEqual(container.verticalAnchor, .bottom)
        XCTAssertFalse(panel.ignoresMouseEvents)
        XCTAssertTrue(NSApp.keyWindow === originalKeyWindow)
        XCTAssertTrue(NSApp.mainWindow === originalMainWindow)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, originalFrontmostPID)

        try await Task.sleep(for: .milliseconds(200))
        container.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(container.bitmapImageRepForCachingDisplay(in: container.bounds))
        container.cacheDisplay(in: container.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = "Meeting start countdown"
        attachment.lifetime = .keepAlways
        add(attachment)

        // The auto-stop warning expands the recording's indicator where the
        // user placed it instead of moving it to the bottom (#2102).
        model.presentAutoStop(startedAt: .now, deadline: .now.addingTimeInterval(15)) {}
        panel.show()
        XCTAssertEqual(panel.frame.maxY, screen.visibleFrame.maxY - 20, accuracy: 0.5)
        XCTAssertEqual(container.verticalAnchor, .top)
        XCTAssertEqual(panel.frame.height,
            IndicatorFeedbackPanelLayout.feedbackBodyHeight + IndicatorFeedbackPanelLayout.overlayStatusHeight)
        XCTAssertFalse(panel.ignoresMouseEvents)

        model.dismissAutoStop()
        panel.show()
        XCTAssertEqual(panel.frame.maxY, screen.visibleFrame.maxY - 20, accuracy: 0.5)
        XCTAssertEqual(container.verticalAnchor, .top)
        XCTAssertTrue(panel.ignoresMouseEvents)
    }
}

private struct MeetingCountdownTestContent: View {
    @ObservedObject var model: CalendarMeetingCountdownModel

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if let presentation = model.presentation {
                OverlayIndicatorSurface {
                    MeetingAutomationCountdownIndicator(
                        model: model,
                        presentation: presentation,
                        contentPadding: 20
                    )
                }
                .frame(width: IndicatorFeedbackPanelLayout.feedbackWidth)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
