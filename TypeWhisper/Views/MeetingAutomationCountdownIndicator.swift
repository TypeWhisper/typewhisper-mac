import AppKit
import Combine
import Foundation
import SwiftUI

enum CalendarMeetingCountdownKind: Equatable, Sendable {
    case start(title: String)
    case autoStop

    var isStart: Bool {
        if case .start = self { return true }
        return false
    }

    var isAutoStop: Bool { self == .autoStop }

    var headline: String {
        switch self {
        case .start(let title):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? String(localized: "calendarMeeting.countdown.untitled")
                : trimmed
        case .autoStop:
            return String(localized: "calendarMeeting.notification.autoStopTitle")
        }
    }

    func detail(remainingSeconds seconds: Int) -> String {
        switch self {
        case .start:
            return String(
                format: String(localized: "calendarMeeting.countdown.startDetail"),
                Int32(seconds)
            )
        case .autoStop:
            if seconds == 1 {
                return String(localized: "calendarMeeting.autoStopIndicator.countdown.one")
            }
            return String.localizedStringWithFormat(
                String(localized: "calendarMeeting.autoStopIndicator.countdown.other"),
                Int64(seconds)
            )
        }
    }

    var actionTitle: String {
        switch self {
        case .start:
            String(localized: "calendarMeeting.countdown.cancel")
        case .autoStop:
            String(localized: "calendarMeeting.notification.continueAction")
        }
    }
}

struct CalendarMeetingCountdownPresentation: Equatable, Sendable {
    let kind: CalendarMeetingCountdownKind
    let startedAt: Date
    let deadline: Date
}

enum CalendarMeetingCountdownTypography {
    static let fontSize: CGFloat = 11
    static let font: Font = .system(size: fontSize, weight: .medium)
    static var measurementFont: NSFont { .systemFont(ofSize: fontSize, weight: .medium) }
}

/// Metrics of the countdown row, shared by the view and the width the
/// indicator panels reserve for it.
enum CalendarMeetingCountdownRowLayout {
    static let iconFontSize: CGFloat = 15
    static let iconWidth: CGFloat = 20
    static let spacing: CGFloat = 8
    static let minimumGap: CGFloat = 4
    static let actionHorizontalPadding: CGFloat = 8
    /// Room for rounding and digit widths that differ from the measured ones.
    static let safetyMargin: CGFloat = 8

    /// Width the row needs to show the headline, the detail line and the
    /// action without truncation.
    static func requiredWidth(
        for presentation: CalendarMeetingCountdownPresentation,
        contentPadding: CGFloat
    ) -> CGFloat {
        let kind = presentation.kind
        let initialSeconds = CalendarMeetingCountdown.remainingSeconds(
            deadline: presentation.deadline,
            now: presentation.startedAt
        )
        // The detail line counts down; the singular form can be the longer one.
        let textWidth = [
            kind.headline,
            kind.detail(remainingSeconds: max(initialSeconds, 1)),
            kind.detail(remainingSeconds: 1)
        ]
        .map(measure)
        .max() ?? 0
        let actionWidth = measure(kind.actionTitle) + 2 * actionHorizontalPadding

        return 2 * contentPadding
            + iconWidth
            + spacing + textWidth
            + spacing + minimumGap
            + spacing + actionWidth
            + safetyMargin
    }

    private static func measure(_ text: String) -> CGFloat {
        ceil((text as NSString).size(
            withAttributes: [.font: CalendarMeetingCountdownTypography.measurementFont]
        ).width)
    }
}

enum CalendarMeetingCountdown {
    static let normalMinimumInterval: TimeInterval = 1.0 / 30.0
    static let reducedMotionMinimumInterval: TimeInterval = 1

    static func minimumInterval(reduceMotion: Bool) -> TimeInterval {
        reduceMotion ? reducedMotionMinimumInterval : normalMinimumInterval
    }

    static func remainingSeconds(deadline: Date, now: Date) -> Int {
        max(0, Int(ceil(deadline.timeIntervalSince(now))))
    }

    static func remainingFraction(
        startedAt: Date,
        deadline: Date,
        now: Date
    ) -> Double {
        let duration = deadline.timeIntervalSince(startedAt)
        guard duration > 0 else {
            return now < deadline ? 1 : 0
        }
        return min(max(deadline.timeIntervalSince(now) / duration, 0), 1)
    }
}

@MainActor
final class CalendarMeetingCountdownModel: ObservableObject {
    @Published private(set) var presentation: CalendarMeetingCountdownPresentation?

    private let hotkeyService: HotkeyService?
    private let onButtonAction: @MainActor () -> Void
    private var generation: UInt64 = 0
    private var activeAction: (@MainActor () -> Void)?
    private var hotkeyRegistrationID: UUID?

    init(
        hotkeyService: HotkeyService? = nil,
        onButtonAction: @escaping @MainActor () -> Void = {}
    ) {
        self.hotkeyService = hotkeyService
        self.onButtonAction = onButtonAction
    }

    deinit {
        if let hotkeyRegistrationID {
            hotkeyService?.unregisterMeetingCountdownAction(id: hotkeyRegistrationID)
        }
    }

    func presentStart(
        title: String,
        startedAt: Date,
        deadline: Date,
        onCancel: @escaping @MainActor () -> Void
    ) {
        present(
            kind: .start(title: title),
            startedAt: startedAt,
            deadline: deadline,
            action: onCancel,
            registersCancelHotkey: true
        )
    }

    func presentAutoStop(
        startedAt: Date,
        deadline: Date,
        onContinue: @escaping @MainActor () -> Void
    ) {
        present(
            kind: .autoStop,
            startedAt: startedAt,
            deadline: deadline,
            action: onContinue,
            registersCancelHotkey: false
        )
    }

    func cancelStart() {
        guard presentation?.kind.isStart == true else { return }
        performAction(expectedGeneration: generation)
    }

    func continueRecording() {
        guard presentation?.kind.isAutoStop == true else { return }
        performAction(expectedGeneration: generation)
    }

    func dismissStart() {
        guard presentation?.kind.isStart == true else { return }
        dismissAll()
    }

    func dismissAutoStop() {
        guard presentation?.kind.isAutoStop == true else { return }
        dismissAll()
    }

    func dismissAll() {
        generation &+= 1
        presentation = nil
        activeAction = nil
        removeKeyboardAction()
    }

    func action(
        for presentation: CalendarMeetingCountdownPresentation
    ) -> @MainActor () -> Void {
        guard self.presentation == presentation else { return {} }
        let expectedGeneration = generation
        return { [weak self] in
            self?.performAction(
                expectedGeneration: expectedGeneration,
                isButtonAction: true
            )
        }
    }

    private func present(
        kind: CalendarMeetingCountdownKind,
        startedAt: Date,
        deadline: Date,
        action: @escaping @MainActor () -> Void,
        registersCancelHotkey: Bool
    ) {
        generation &+= 1
        removeKeyboardAction()
        presentation = CalendarMeetingCountdownPresentation(
            kind: kind,
            startedAt: startedAt,
            deadline: deadline
        )
        activeAction = action

        guard registersCancelHotkey else { return }
        let expectedGeneration = generation
        let registrationID = UUID()
        hotkeyRegistrationID = registrationID
        hotkeyService?.registerMeetingCountdownAction(id: registrationID) { [weak self] in
            self?.performAction(expectedGeneration: expectedGeneration)
        }
    }

    private func performAction(
        expectedGeneration: UInt64,
        isButtonAction: Bool = false
    ) {
        guard expectedGeneration == generation,
              presentation != nil,
              let action = activeAction else {
            return
        }

        if isButtonAction {
            onButtonAction()
        }
        generation &+= 1
        presentation = nil
        activeAction = nil
        removeKeyboardAction()
        action()
    }

    private func removeKeyboardAction() {
        guard let hotkeyRegistrationID else { return }
        hotkeyService?.unregisterMeetingCountdownAction(id: hotkeyRegistrationID)
        self.hotkeyRegistrationID = nil
    }
}

enum CalendarMeetingCountdownIndicatorAccessibility {
    static let startIndicator = "calendarMeeting.startCountdown.indicator"
    static let startCountdown = "calendarMeeting.startCountdown.countdown"
    static let cancelStart = "calendarMeeting.startCountdown.cancel"
    static let autoStopIndicator = "calendarMeeting.autoStopIndicator"
    static let autoStopCountdown = "calendarMeeting.autoStopIndicator.countdown"
    static let continueRecording = "calendarMeeting.autoStopIndicator.continue"
}

enum CalendarMeetingCountdownIndicatorPolicy {
    /// The start countdown takes over from a meeting notification before any
    /// recording indicator is up, so it uses the bottom overlay. The auto-stop
    /// warning expands the indicator the recording already shows, in the style
    /// and at the position the user chose (#2102).
    static func activeStyle(
        preferredStyle: IndicatorStyle,
        countdownKind: CalendarMeetingCountdownKind?
    ) -> IndicatorStyle {
        countdownKind?.isStart == true ? .overlay : preferredStyle
    }

    static func overlayPosition(
        preferredPosition: OverlayPosition,
        countdownKind: CalendarMeetingCountdownKind?
    ) -> OverlayPosition {
        countdownKind?.isStart == true ? .bottom : preferredPosition
    }

    static func shouldShow(
        normalVisibilityAllowsPresentation: Bool,
        countdownPresented: Bool
    ) -> Bool {
        countdownPresented || normalVisibilityAllowsPresentation
    }

    static func shouldSuppressForFullscreen(
        normallySuppressed: Bool,
        countdownPresented: Bool
    ) -> Bool {
        normallySuppressed && !countdownPresented
    }
}

struct MeetingAutomationCountdownIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var model: CalendarMeetingCountdownModel
    let presentation: CalendarMeetingCountdownPresentation
    let contentPadding: CGFloat

    init(
        model: CalendarMeetingCountdownModel,
        presentation: CalendarMeetingCountdownPresentation,
        contentPadding: CGFloat
    ) {
        _model = ObservedObject(wrappedValue: model)
        self.presentation = presentation
        self.contentPadding = contentPadding
    }

    var body: some View {
        TimelineView(.animation(
            minimumInterval: CalendarMeetingCountdown.minimumInterval(
                reduceMotion: reduceMotion
            ),
            paused: false
        )) { timeline in
            countdownContent(now: timeline.date)
        }
        .frame(maxWidth: .infinity)
        .frame(height: IndicatorFeedbackPanelLayout.feedbackBodyHeight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(indicatorAccessibilityIdentifier)
        // The countdown runs next to whatever app has focus; VoiceOver users hear
        // it start together with the way to cancel or continue.
        .onAppear(perform: announcePresentation)
        .onChange(of: presentation) { _, _ in announcePresentation() }
    }

    private func announcePresentation() {
        let remainingSeconds = CalendarMeetingCountdown.remainingSeconds(
            deadline: presentation.deadline,
            now: Date()
        )
        let parts = [headline, countdownText(remainingSeconds), actionAccessibilityHint]
            .filter { !$0.isEmpty }
        ServiceContainer.shared.accessibilityAnnouncementService.announceWarning(parts.joined(separator: ". "), isUrgent: true)
    }

    private func countdownContent(now: Date) -> some View {
        let remainingSeconds = CalendarMeetingCountdown.remainingSeconds(
            deadline: presentation.deadline,
            now: now
        )
        let remainingFraction = CalendarMeetingCountdown.remainingFraction(
            startedAt: presentation.startedAt,
            deadline: presentation.deadline,
            now: now
        )

        return VStack(spacing: 0) {
            IndicatorFeedbackProgressBar(remainingFraction: remainingFraction)

            HStack(spacing: CalendarMeetingCountdownRowLayout.spacing) {
                Image(systemName: iconName)
                    .font(.system(size: CalendarMeetingCountdownRowLayout.iconFontSize, weight: .semibold))
                    .foregroundStyle(iconColor)
                    .frame(width: CalendarMeetingCountdownRowLayout.iconWidth)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(headline)
                        .font(CalendarMeetingCountdownTypography.font)
                        .foregroundStyle(Color.primary.opacity(0.94))
                        .lineLimit(1)

                    Text(countdownText(remainingSeconds))
                        .font(CalendarMeetingCountdownTypography.font)
                        .foregroundStyle(Color.primary.opacity(0.7))
                        .lineLimit(1)
                        .accessibilityIdentifier(countdownAccessibilityIdentifier)
                }

                Spacer(minLength: CalendarMeetingCountdownRowLayout.minimumGap)

                Button(actionTitle, action: model.action(for: presentation))
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .font(CalendarMeetingCountdownTypography.font)
                    .foregroundStyle(.primary)
                    .fixedSize()
                    .padding(.horizontal, CalendarMeetingCountdownRowLayout.actionHorizontalPadding)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.12), in: Capsule())
                    .accessibilityIdentifier(actionAccessibilityIdentifier)
                    .accessibilityHint(actionAccessibilityHint)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, contentPadding)
        }
    }

    private var headline: String {
        presentation.kind.headline
    }

    private func countdownText(_ seconds: Int) -> String {
        presentation.kind.detail(remainingSeconds: seconds)
    }

    private var actionTitle: String {
        presentation.kind.actionTitle
    }

    private var actionAccessibilityHint: String {
        switch presentation.kind {
        case .start:
            String(localized: "calendarMeeting.countdown.keyboardHint")
        case .autoStop:
            ""
        }
    }

    private var iconName: String {
        presentation.kind.isStart ? "record.circle" : "exclamationmark.triangle.fill"
    }

    private var iconColor: Color {
        presentation.kind.isStart ? .red : .orange
    }

    private var accessibilityLabel: String {
        headline
    }

    private var indicatorAccessibilityIdentifier: String {
        presentation.kind.isStart
            ? CalendarMeetingCountdownIndicatorAccessibility.startIndicator
            : CalendarMeetingCountdownIndicatorAccessibility.autoStopIndicator
    }

    private var countdownAccessibilityIdentifier: String {
        presentation.kind.isStart
            ? CalendarMeetingCountdownIndicatorAccessibility.startCountdown
            : CalendarMeetingCountdownIndicatorAccessibility.autoStopCountdown
    }

    private var actionAccessibilityIdentifier: String {
        presentation.kind.isStart
            ? CalendarMeetingCountdownIndicatorAccessibility.cancelStart
            : CalendarMeetingCountdownIndicatorAccessibility.continueRecording
    }
}
