import Foundation

/// Calendar data that must not reach a log, a crash report or a test output through its
/// description: printing it shows only the type.
protocol CalendarDataRedacting: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension CalendarDataRedacting {
    var description: String { "\(Self.self)(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// What the calendar says about one occurrence, before any rule is applied.
struct CalendarEventSnapshot: Sendable, CalendarDataRedacting {
    var eventIdentifier: String
    /// The same in every calendar that holds a copy of the invitation.
    var externalIdentifier: String?
    var title = ""
    var startDate: Date
    var endDate: Date
    var isAllDay = false
    var isCanceled = false
    /// The event does not block the user's time.
    var isFree = false
    var participationStatus: CalendarMeetingParticipationStatus = .noCurrentUser
    var hasOtherParticipants = false
    var url: URL?
    var location: String?
    var notes: String?
    var organizer: CalendarMeetingParticipant?
    var attendees: [CalendarMeetingParticipant] = []
}

/// One meeting the user can join or record.
struct UpcomingMeeting: Identifiable, Equatable, Sendable, CalendarDataRedacting {
    /// The digest Meeting Automation gives the same occurrence.
    let id: String
    /// The digests of all calendar copies this meeting stands for, its own included.
    private(set) var copyIDs: Set<String>
    let title: String
    let startDate: Date
    let endDate: Date
    let participationStatus: CalendarMeetingParticipationStatus
    /// Nil for a meeting in a room or with a service TypeWhisper does not know: it can be
    /// recorded, but not opened.
    private(set) var joinLink: MeetingJoinLink?
    /// Links a recording to the event.
    let transcriptMetadata: CalendarMeetingTranscriptMetadata

    /// The meetings among `events`, the earliest first.
    ///
    /// Same rules as Meeting Automation: all-day, canceled, declined and "free" events are
    /// left out. An event without a call link counts only when somebody else is invited,
    /// so private appointments stay out.
    static func meetings(
        in events: [CalendarEventSnapshot],
        linkParser: MeetingJoinLinkParser = MeetingJoinLinkParser()
    ) -> [UpcomingMeeting] {
        // An invitation can be in several calendars, for example a shared one where nobody
        // is recognized as the user. The answer in one of them counts for all.
        let dropped = Set(events
            .filter { $0.isCanceled || $0.participationStatus == .declined }
            .compactMap(invitationKey))

        var meetings: [UpcomingMeeting] = []
        // Where in `meetings` an invitation or call is. The call of a copy counts only when
        // the meeting shown takes its link over, or it would hide the event that has it.
        var places: [String: Int] = [:]
        events
            .filter { event in
                !event.isAllDay && !event.isCanceled && !event.isFree
                    && event.participationStatus.permitsReminder
                    && event.endDate > event.startDate
                    && invitationKey(event).map(dropped.contains) != true
            }
            .compactMap { event -> (event: CalendarEventSnapshot, meeting: UpcomingMeeting)? in
                let link = linkParser.joinLink(eventURL: event.url, location: event.location, notes: event.notes)
                guard link != nil || event.hasOtherParticipants else { return nil }
                return (event, UpcomingMeeting(event: event, joinLink: link))
            }
            .sorted { isOrderedBefore($0.meeting, $1.meeting) }
            .forEach { event, meeting in
                let call = meeting.joinLink.map {
                    "call\u{0}\($0.identity)\u{0}\(event.startDate.timeIntervalSince1970)"
                }
                let keys = [invitationKey(event).map { "invitation\u{0}\($0)" }, call].compactMap { $0 }
                let known = Set(keys.compactMap { places[$0] })
                for place in known { meetings[place].copyIDs.insert(meeting.id) }
                if let call, places[call] == nil,
                   let place = known.first, meetings[place].joinLink == nil {
                    meetings[place].joinLink = meeting.joinLink
                    places[call] = place
                }
                guard known.isEmpty else { return }
                for key in keys { places[key] = meetings.endIndex }
                meetings.append(meeting)
            }
        return meetings
    }

    private init(event: CalendarEventSnapshot, joinLink: MeetingJoinLink?) {
        id = CalendarMeetingOccurrenceDigest.make(
            eventIdentifier: event.eventIdentifier,
            occurrenceStart: event.startDate
        )
        copyIDs = [id]
        title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        startDate = event.startDate
        endDate = event.endDate
        participationStatus = event.participationStatus
        self.joinLink = joinLink
        transcriptMetadata = CalendarMeetingTranscriptMetadata(
            eventIdentifier: event.eventIdentifier,
            title: event.title,
            startDate: event.startDate,
            endDate: event.endDate,
            location: event.location,
            organizer: event.organizer,
            attendees: event.attendees
        )
    }

    /// Occurrences of a series share the identifier, so the start belongs to the key.
    private static func invitationKey(_ event: CalendarEventSnapshot) -> String? {
        guard let identifier = event.externalIdentifier, !identifier.isEmpty else { return nil }
        return "\(identifier)\u{0}\(event.startDate.timeIntervalSince1970)"
    }

    /// Of meetings that start together, the one the user most likely attends comes first.
    private static func isOrderedBefore(_ lhs: UpcomingMeeting, _ rhs: UpcomingMeeting) -> Bool {
        if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
        if lhs.attendanceRank != rhs.attendanceRank { return lhs.attendanceRank < rhs.attendanceRank }
        if (lhs.joinLink != nil) != (rhs.joinLink != nil) { return lhs.joinLink != nil }
        let titles = lhs.title.localizedStandardCompare(rhs.title)
        if titles != .orderedSame { return titles == .orderedAscending }
        return lhs.id < rhs.id
    }

    private var attendanceRank: Int {
        switch participationStatus {
        case .accepted, .noCurrentUser: 0
        case .tentative: 1
        case .pending, .delegated, .unknown, .declined: 2
        }
    }
}

/// The calendar meeting whose recording runs.
struct RecordedMeeting: Equatable, Sendable {
    let id: String
    let since: Date
    /// As last read. The calendar no longer returns a meeting that runs over its end.
    var meeting: UpcomingMeeting?
}

/// What the menu shows at one moment.
struct MeetingAgenda: Equatable, Sendable {
    /// Matches the window in which Meeting Automation accepts a call for an event.
    static let leadTime: TimeInterval = 10 * 60
    /// How long a meeting that began comes before one that is running for longer.
    static let justStartedTime: TimeInterval = 15 * 60

    /// The meetings to join now, usually one: those about to start or just started, and
    /// without any, those still running.
    let current: [UpcomingMeeting]
    /// The meetings that start next after those, several when they start together.
    let next: [UpcomingMeeting]
    /// When the agenda is different without a change in the calendar.
    let nextChange: Date?

    init(meetings: [UpcomingMeeting], now: Date) {
        let open = meetings.filter { $0.endDate > now }
        let due = open.filter {
            $0.startDate.addingTimeInterval(-Self.leadTime) <= now
                && now < $0.startDate.addingTimeInterval(Self.justStartedTime)
        }
        let later = open.filter { $0.startDate.addingTimeInterval(-Self.leadTime) > now }
        // The latest start first: a workshop all day long is the least likely one.
        current = due.isEmpty
            ? open.filter { $0.startDate <= now }.sorted { $0.startDate > $1.startDate }
            : due
        let nextStart = later.map(\.startDate).min()
        next = later.filter { $0.startDate == nextStart }
        nextChange = open
            .flatMap {
                [
                    $0.startDate.addingTimeInterval(-Self.leadTime),
                    $0.startDate,
                    $0.startDate.addingTimeInterval(Self.justStartedTime),
                    $0.endDate,
                ]
            }
            .filter { $0 > now }
            .min()
    }

    /// From now to the end of tomorrow in the user's time zone. Events that already run
    /// overlap it, so EventKit returns them too.
    static func searchInterval(from now: Date, calendar: Calendar = .current) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: 2, to: today) ?? today.addingTimeInterval(48 * 60 * 60)
        return DateInterval(start: now, end: max(now, end))
    }

    /// Calendar days until `date` in the user's time zone: 0 is today, 1 is tomorrow.
    static func daysUntil(_ date: Date, from now: Date, calendar: Calendar = .current) -> Int {
        calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: now),
            to: calendar.startOfDay(for: date)
        ).day ?? 0
    }
}

protocol UpcomingMeetingProviding: Sendable {
    /// The user's meetings that touch `interval`, the earliest first. Requires full
    /// calendar access. `calendarIDs` is nil for all calendars.
    func upcomingMeetings(in interval: DateInterval, calendarIDs: Set<String>?) async throws -> [UpcomingMeeting]
}
