import AppKit
import Combine
import SwiftUI

/// What the menu bar menu says about the user's meetings at one moment.
enum UpcomingMeetingMenu: Equatable {
    /// No section: turned off, without Premium, or without a meeting today and tomorrow.
    case hidden
    case needsCalendarAccess
    case sections([Section])

    struct Section: Equatable, Identifiable {
        let id: Int
        let header: String
        let rows: [Row]
        /// The meeting that is about to start or just did. It gets its action right in the menu.
        let direct: UpcomingMeeting?
    }

    struct Row: Equatable, Identifiable {
        let meeting: UpcomingMeeting
        let title: String
        let subtitle: String
        let isRecorded: Bool

        var id: String { meeting.id }
    }

    private static let maximumTitleLength = 44

    static func make(
        isEnabled: Bool,
        authorization: CalendarMeetingCalendarAuthorization,
        meetings: [UpcomingMeeting],
        recorded: RecordedMeeting?,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> UpcomingMeetingMenu {
        guard isEnabled else { return .hidden }
        guard authorization == .fullAccess else {
            // Where a profile forbids access, asking would lead nowhere.
            return authorization.permissionAction == .unavailable ? .hidden : .needsCalendarAccess
        }
        let recordedMeeting = recorded.flatMap { recorded in
            meetings.first { $0.copyIDs.contains(recorded.id) } ?? recorded.meeting
        }
        let agenda = MeetingAgenda(meetings: meetings.filter { $0.id != recordedMeeting?.id }, now: now)
        let isDue = agenda.current.contains {
            now < $0.startDate.addingTimeInterval(MeetingAgenda.justStartedTime)
        }
        func rows(_ meetings: [UpcomingMeeting]) -> [Row] {
            meetings.map {
                Row(meeting: $0, title: title(of: $0), subtitle: subtitle(of: $0, now: now, calendar: calendar), isRecorded: false)
            }
        }

        var sections: [Section] = []
        if let recorded, let recordedMeeting {
            sections.append(Section(
                id: 0,
                header: String(localized: "calendarMeeting.menu.recorded"),
                rows: [Row(
                    meeting: recordedMeeting,
                    title: title(of: recordedMeeting),
                    subtitle: String.localizedStringWithFormat(
                        String(localized: "calendarMeeting.menu.recordingSinceFormat"),
                        time(recorded.since, calendar: calendar)
                    ),
                    isRecorded: true
                )],
                direct: nil
            ))
        }
        // While one meeting is recorded, only another one that is due needs attention.
        if !agenda.current.isEmpty, recordedMeeting == nil || isDue {
            sections.append(Section(
                id: 1,
                header: header(ofCurrent: agenda.current, now: now),
                rows: rows(agenda.current),
                direct: isDue && agenda.current.count == 1 && recorded == nil ? agenda.current.first : nil
            ))
        }
        if !agenda.next.isEmpty, recordedMeeting == nil, !isDue {
            sections.append(Section(
                id: 2,
                header: agenda.next.count == 1
                    ? String(localized: "calendarMeeting.menu.next")
                    : String(localized: "calendarMeeting.menu.nextSeveral"),
                rows: rows(agenda.next),
                direct: nil
            ))
        }
        return sections.isEmpty ? .hidden : .sections(sections)
    }

    /// When `make` returns something else without a change in the calendar.
    static func nextUpdate(
        meetings: [UpcomingMeeting],
        now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard !meetings.isEmpty else { return nil }
        let agenda = MeetingAgenda(meetings: meetings, now: now)
        let countdown = agenda.current
            .filter { $0.startDate > now }
            .map { $0.startDate.addingTimeInterval(-Double(minutes(until: $0.startDate, now: now) - 1) * 60) }
            .min()
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
        return [agenda.nextChange, countdown, midnight].compactMap { $0 }.min()
    }

    private static func header(ofCurrent meetings: [UpcomingMeeting], now: Date) -> String {
        guard let start = meetings.map(\.startDate).max(), start > now else {
            return meetings.count == 1
                ? String(localized: "calendarMeeting.menu.now")
                : String(localized: "calendarMeeting.menu.nowSeveral")
        }
        let minutes = minutes(until: start, now: now)
        if meetings.count == 1 {
            return String.localizedStringWithFormat(String(localized: "calendarMeeting.menu.startsInFormat"), minutes)
        }
        // One countdown is only right for meetings that start together.
        guard meetings.allSatisfy({ $0.startDate == start }) else {
            return String(localized: "calendarMeeting.menu.several")
        }
        return String.localizedStringWithFormat(
            String(localized: "calendarMeeting.menu.severalStartInFormat"), meetings.count, minutes
        )
    }

    private static func minutes(until date: Date, now: Date) -> Int {
        max(1, Int((date.timeIntervalSince(now) / 60).rounded(.up)))
    }

    /// Menu rows do not wrap, and an invitation can have a title of any length.
    private static func title(of meeting: UpcomingMeeting) -> String {
        let title = meeting.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !title.isEmpty else { return String(localized: "calendarMeeting.countdown.untitled") }
        guard title.count > maximumTitleLength else { return title }
        return title.prefix(maximumTitleLength).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// "Tomorrow, 9:00 – 9:30 AM · Zoom · Tentative"
    private static func subtitle(of meeting: UpcomingMeeting, now: Date, calendar: Calendar) -> String {
        let formatter = DateIntervalFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .autoupdatingCurrent
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        var time = formatter.string(from: meeting.startDate, to: meeting.endDate)
        if MeetingAgenda.daysUntil(meeting.startDate, from: now, calendar: calendar) == 1 {
            time = String.localizedStringWithFormat(String(localized: "calendarMeeting.menu.tomorrowFormat"), time)
        }
        return [
            time,
            meeting.joinLink?.service.displayName,
            meeting.participationStatus == .tentative ? String(localized: "calendarMeeting.menu.tentative") : nil,
        ]
        .compactMap { $0 }
        .joined(separator: " · ")
    }

    private static func time(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .autoupdatingCurrent
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// Follows the meetings and the clock, and publishes only when the menu reads differently.
/// Without meetings nothing runs in the background.
@MainActor
final class UpcomingMeetingMenuModel: ObservableObject {
    @Published private(set) var menu: UpcomingMeetingMenu = .hidden

    private let controller: CalendarMeetingAutomationController
    private var updateTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(controller: CalendarMeetingAutomationController) {
        self.controller = controller
        // A published value changes after it was announced, so read it on the next turn.
        controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.update() } }
            .store(in: &cancellables)
        // Access allowed in System Settings meanwhile shows up when the menu opens.
        NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.menu != .hidden else { return }
                    if self.menu == .needsCalendarAccess { self.controller.refreshPermissionsAndEvents() }
                    self.update()
                }
            }
            .store(in: &cancellables)
        update()
    }

    deinit { updateTask?.cancel() }

    private func update() {
        let now = Date()
        let isEnabled = controller.hasPremiumAccess && controller.showsNextMeetingInMenu
        let menu = UpcomingMeetingMenu.make(
            isEnabled: isEnabled,
            authorization: controller.calendarAuthorization,
            meetings: controller.upcomingMeetings,
            recorded: controller.recordedMeeting,
            now: now
        )
        if menu != self.menu { self.menu = menu }

        updateTask?.cancel()
        updateTask = nil
        guard isEnabled,
              let next = UpcomingMeetingMenu.nextUpdate(meetings: controller.upcomingMeetings, now: now) else { return }
        updateTask = Task { [weak self] in
            // The clock goes on while the Mac sleeps, so a wake-up is noticed too.
            try? await Task.sleep(for: .seconds(next.timeIntervalSince(now) + 0.2), clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }
}

struct UpcomingMeetingMenuSection: View {
    let menu: UpcomingMeetingMenu
    let isRecorderIdle: Bool
    let controller: CalendarMeetingAutomationController

    var body: some View {
        switch menu {
        case .hidden:
            EmptyView()
        case .needsCalendarAccess:
            Section(String(localized: "calendarMeeting.menu.next")) {
                Button {
                    MenuBarActionDispatcher.performAfterMenuDismissal {
                        controller.allowCalendarAccessFromMenu()
                    }
                } label: {
                    Label(
                        String(localized: "calendarMeeting.menu.allowAccess"),
                        systemImage: "calendar.badge.exclamationmark"
                    )
                }
            }
            Divider()
        case .sections(let sections):
            ForEach(sections) { section in
                Section(section.header) {
                    ForEach(section.rows, content: row)
                    if let meeting = section.direct {
                        recordButton(for: meeting)
                    }
                }
            }
            Divider()
        }
    }

    private func row(_ row: UpcomingMeetingMenu.Row) -> some View {
        Menu {
            if !row.isRecorded { recordButton(for: row.meeting) }
            if row.meeting.joinLink != nil {
                Button {
                    if row.isRecorded {
                        controller.openLink(of: row.meeting)
                    } else {
                        controller.joinWithoutRecording(row.meeting)
                    }
                } label: {
                    Label(
                        row.isRecorded
                            ? String(localized: "calendarMeeting.menu.openLink")
                            : String(localized: "calendarMeeting.menu.joinOnly"),
                        systemImage: "video"
                    )
                }
                if !row.isRecorded {
                    Button {
                        controller.record(row.meeting)
                    } label: {
                        Label(String(localized: "calendarMeeting.menu.recordOnly"), systemImage: "waveform")
                    }
                    .disabled(!isRecorderIdle)
                }
            }
        } label: {
            // Two texts become the title and the subtitle of the menu item.
            Image(systemName: "calendar")
            Text(verbatim: row.title)
            Text(verbatim: row.subtitle)
        }
        // A meeting in a room that is being recorded has nothing to choose.
        .disabled(row.isRecorded && row.meeting.joinLink == nil)
    }

    private func recordButton(for meeting: UpcomingMeeting) -> some View {
        Button {
            controller.joinAndRecord(meeting)
        } label: {
            Label(
                meeting.joinLink == nil
                    ? String(localized: "calendarMeeting.menu.record")
                    : String(localized: "calendarMeeting.menu.joinAndRecord"),
                systemImage: "record.circle"
            )
        }
        .disabled(!isRecorderIdle)
    }
}
