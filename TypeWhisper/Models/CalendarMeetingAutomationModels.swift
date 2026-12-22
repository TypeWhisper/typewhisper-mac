import CryptoKit
import Foundation

enum CalendarMeetingStartMode: String, Codable, Sendable, CaseIterable {
    case off
    case reminder
    case automatic
}

enum CalendarMeetingPremiumAccess {
    static func isGranted(
        hasCommercialLicense: Bool,
        hasPremiumEntitlement: Bool
    ) -> Bool {
        hasCommercialLicense || hasPremiumEntitlement
    }
}

enum CalendarMeetingSuppressionList {
    static let capacity = 256

    static func appending(_ digest: String, to existing: [String]) -> [String] {
        var result = existing.filter { $0 != digest }
        result.append(digest)
        if result.count > capacity {
            result.removeFirst(result.count - capacity)
        }
        return result
    }
}

enum CalendarMeetingReminderRequestLedger {
    static let capacity = 256

    static func appending(_ digest: String, to existing: [String]) -> [String] {
        var result = existing.filter { $0 != digest }
        result.append(digest)
        if result.count > capacity {
            result.removeFirst(result.count - capacity)
        }
        return result
    }
}

enum MeetingProvider: String, Codable, Sendable, CaseIterable, Identifiable {
    case zoom
    case teams
    case googleMeet
    case faceTime
    case konturTalk

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .zoom: "Zoom"
        case .teams: "Microsoft Teams"
        case .googleMeet: "Google Meet"
        case .faceTime: "FaceTime"
        case .konturTalk: "Kontur Talk"
        }
    }
}

enum CalendarMeetingEnabledProviders {
    /// Providers that shipped before the known-provider list was stored.
    static let legacyKnownProviderIDs: Set<String> = ["zoom", "teams", "googleMeet", "faceTime"]

    /// Providers added after the user last saved a selection start enabled, like they
    /// would for a user who never changed the selection.
    static func resolve(
        storedEnabledIDs: [String]?,
        storedKnownIDs: [String]?
    ) -> Set<MeetingProvider> {
        guard let storedEnabledIDs else { return Set(MeetingProvider.allCases) }
        let known = storedKnownIDs.map(Set.init) ?? legacyKnownProviderIDs
        let enabled = storedEnabledIDs.compactMap(MeetingProvider.init(rawValue:))
        let added = MeetingProvider.allCases.filter { !known.contains($0.rawValue) }
        return Set(enabled + added)
    }
}

enum CalendarMeetingParticipationStatus: String, Codable, Sendable {
    case accepted
    case tentative
    case pending
    case declined
    case delegated
    case unknown
    case noCurrentUser

    var permitsReminder: Bool { self != .declined }

    var permitsAutomaticStart: Bool {
        switch self {
        case .accepted, .tentative, .noCurrentUser:
            true
        case .pending, .declined, .delegated, .unknown:
            false
        }
    }
}

struct CalendarMeetingCanonicalLink: Codable, Hashable, Sendable, Identifiable {
    let provider: MeetingProvider
    let identity: String

    var id: String { "\(provider.rawValue):\(identity)" }
}

enum CalendarMeetingParticipantStatus: String, Codable, Sendable {
    case accepted
    case tentative
    case pending
    case declined
    case delegated
    case completed
    case inProcess
    case unknown
}

struct CalendarMeetingParticipant: Codable, Equatable, Sendable {
    let name: String?
    let emailAddress: String?
    let status: CalendarMeetingParticipantStatus
    let isCurrentUser: Bool
}

struct CalendarMeetingTranscriptMetadata: Codable, Equatable, Sendable {
    let eventIdentifier: String
    let title: String
    let startDate: Date
    let endDate: Date
    let location: String?
    let organizer: CalendarMeetingParticipant?
    let attendees: [CalendarMeetingParticipant]
}

struct RecordingTranscriptDocument: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let text: String?
    let calendarEvent: CalendarMeetingTranscriptMetadata

    init(
        schemaVersion: Int = currentSchemaVersion,
        text: String?,
        calendarEvent: CalendarMeetingTranscriptMetadata
    ) {
        self.schemaVersion = schemaVersion
        self.text = text
        self.calendarEvent = calendarEvent
    }
}

enum RecordingTranscriptMarkdownRenderer {
    static func render(
        _ document: RecordingTranscriptDocument,
        timeZone: TimeZone = .current
    ) -> String {
        let calendarEvent = document.calendarEvent
        let dateFormatter = makeDateFormatter(timeZone: timeZone, format: "yyyy-MM-dd")
        let dateTimeFormatter = makeDateFormatter(
            timeZone: timeZone,
            format: "yyyy-MM-dd'T'HH:mm:ss"
        )
        let type = yamlQuoted("meeting-transcript")
        let location = yamlQuoted(calendarEvent.location ?? "")
        let organizer = yamlQuoted(calendarEvent.organizer.map(participantDescription) ?? "")

        var frontmatter = [
            "---",
            "type: \(type)",
            "schemaVersion: \(document.schemaVersion)",
            "title: \(yamlQuoted(calendarEvent.title))",
            "date: \(dateFormatter.string(from: calendarEvent.startDate))",
            "startDate: \(dateTimeFormatter.string(from: calendarEvent.startDate))",
            "endDate: \(dateTimeFormatter.string(from: calendarEvent.endDate))",
            "timeZone: \(yamlQuoted(timeZone.identifier))",
            "location: \(location)",
            "organizer: \(organizer)",
        ]

        if calendarEvent.attendees.isEmpty {
            frontmatter.append("attendees: []")
        } else {
            frontmatter.append("attendees:")
            frontmatter.append(contentsOf: calendarEvent.attendees.map {
                "  - \(yamlQuoted(participantDescription($0)))"
            })
        }

        frontmatter.append("eventIdentifier: \(yamlQuoted(calendarEvent.eventIdentifier))")
        frontmatter.append("---")

        let heading = calendarEvent.title
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let renderedHeading = heading.isEmpty ? "Meeting Transcript" : heading
        var markdown = frontmatter.joined(separator: "\n")
        markdown += "\n\n# \(renderedHeading)\n"

        if let text = document.text, !text.isEmpty {
            markdown += "\n\(text)"
            if !text.hasSuffix("\n") {
                markdown += "\n"
            }
        }

        return markdown
    }

    private static func makeDateFormatter(timeZone: TimeZone, format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter
    }

    private static func participantDescription(_ participant: CalendarMeetingParticipant) -> String {
        let identity: String
        switch (participant.name, participant.emailAddress) {
        case let (name?, emailAddress?):
            identity = "\(name) <\(emailAddress)>"
        case let (name?, nil):
            identity = name
        case let (nil, emailAddress?):
            identity = emailAddress
        case (nil, nil):
            identity = "Unnamed participant"
        }

        var details = [participant.status.rawValue]
        if participant.isCurrentUser {
            details.append("current-user")
        }
        return "\(identity) (\(details.joined(separator: ", ")))"
    }

    private static func yamlQuoted(_ value: String) -> String {
        var quoted = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22:
                quoted += "\\\""
            case 0x5C:
                quoted += "\\\\"
            case 0x0A:
                quoted += "\\n"
            case 0x0D:
                quoted += "\\r"
            case 0x09:
                quoted += "\\t"
            case 0x00...0x1F, 0x7F, 0x85, 0x2028, 0x2029:
                quoted += String(format: "\\u%04X", scalar.value)
            default:
                quoted.append(contentsOf: String(scalar))
            }
        }
        quoted += "\""
        return quoted
    }
}

struct CalendarMeetingOccurrence: Identifiable, Equatable, Sendable {
    // Detected sessions share the countdown/recording policy, but are not calendar
    // events and must never be exported as calendar transcript metadata.
    let isAdHoc: Bool
    let eventIdentifier: String
    let occurrenceStart: Date
    let startDate: Date
    let endDate: Date
    let title: String
    let calendarID: String
    let participationStatus: CalendarMeetingParticipationStatus
    let meetingLinks: [CalendarMeetingCanonicalLink]
    /// False for events nobody else is invited to, such as private blocks with a call link.
    let hasOtherParticipants: Bool
    let transcriptMetadata: CalendarMeetingTranscriptMetadata
    let occurrenceDigest: String

    var id: String { occurrenceDigest }

    init(
        eventIdentifier: String,
        occurrenceStart: Date,
        startDate: Date,
        endDate: Date,
        title: String,
        calendarID: String,
        participationStatus: CalendarMeetingParticipationStatus,
        meetingLinks: [CalendarMeetingCanonicalLink],
        location: String? = nil,
        organizer: CalendarMeetingParticipant? = nil,
        attendees: [CalendarMeetingParticipant] = [],
        hasOtherParticipants: Bool = true,
        isAdHoc: Bool = false
    ) {
        self.isAdHoc = isAdHoc
        self.eventIdentifier = eventIdentifier
        self.occurrenceStart = occurrenceStart
        self.startDate = startDate
        self.endDate = endDate
        self.title = title
        self.calendarID = calendarID
        self.participationStatus = participationStatus
        self.meetingLinks = meetingLinks
        self.hasOtherParticipants = hasOtherParticipants
        transcriptMetadata = CalendarMeetingTranscriptMetadata(
            eventIdentifier: eventIdentifier,
            title: title,
            startDate: startDate,
            endDate: endDate,
            location: location,
            organizer: organizer,
            attendees: attendees
        )
        occurrenceDigest = CalendarMeetingOccurrenceDigest.make(
            eventIdentifier: eventIdentifier,
            occurrenceStart: occurrenceStart
        )
    }

    var providers: Set<MeetingProvider> {
        Set(meetingLinks.map(\.provider))
    }

    func isInsideJoinWindow(at date: Date) -> Bool {
        if isAdHoc { return true }
        let interval = DateInterval(
            start: startDate.addingTimeInterval(-10 * 60),
            end: endDate.addingTimeInterval(30 * 60)
        )
        return interval.contains(date)
    }

    /// Someone besides the current user is invited, or someone else invited the current
    /// user. An event without attendees counts as solo even when its organizer is not
    /// recognized as the current user, so misattributed private blocks stay protected.
    static func hasOtherParticipants(
        organizer: CalendarMeetingParticipant?,
        attendees: [CalendarMeetingParticipant]
    ) -> Bool {
        if attendees.contains(where: { !$0.isCurrentUser }) { return true }
        guard !attendees.isEmpty, let organizer else { return false }
        return !organizer.isCurrentUser
    }
}

enum CalendarMeetingOccurrenceDigest {
    static func make(eventIdentifier: String, occurrenceStart: Date) -> String {
        let utcMicroseconds = Int64((occurrenceStart.timeIntervalSince1970 * 1_000_000).rounded())
        let input = Data("\(eventIdentifier)\u{0}\(utcMicroseconds)".utf8)
        return SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }
}

struct CalendarMeetingCalendar: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let sourceTitle: String
}

enum CalendarMeetingCalendarAuthorization: String, Equatable, Sendable {
    case notDetermined
    case fullAccess
    case denied
    case restricted
    case writeOnly
    case unknown

    var permissionAction: CalendarMeetingCalendarPermissionAction {
        switch self {
        case .notDetermined:
            .requestAccess
        case .denied, .writeOnly, .unknown:
            .openSystemSettings
        case .restricted:
            .unavailable
        case .fullAccess:
            .none
        }
    }
}

enum CalendarMeetingCalendarPermissionAction: Equatable, Sendable {
    case requestAccess
    case openSystemSettings
    case unavailable
    case none
}

enum CalendarMeetingCalendarAccessRequestFailure: Identifiable, Equatable, Sendable {
    case notCompleted
    case system(domain: String, code: Int)

    var id: String {
        switch self {
        case .notCompleted:
            "notCompleted"
        case .system(let domain, let code):
            "system:\(domain):\(code)"
        }
    }
}

struct CalendarMeetingCalendarAccessRequestOutcome: Equatable, Sendable {
    let authorization: CalendarMeetingCalendarAuthorization
    let failure: CalendarMeetingCalendarAccessRequestFailure?
}

struct MeetingAudioProcess: Equatable, Hashable, Sendable {
    let audioObjectID: UInt32
    let processID: pid_t
    let bundleIdentifier: String
    let isRunningInput: Bool
    let isRunningOutput: Bool
}

enum MeetingActivityAvailability: String, Equatable, Sendable {
    case available
    case unsupported
    case failed
}

struct MeetingActivitySnapshot: Equatable, Sendable {
    let capturedAt: Date
    let availability: MeetingActivityAvailability
    let processes: [MeetingAudioProcess]

    static func unsupported(at date: Date = Date()) -> Self {
        Self(capturedAt: date, availability: .unsupported, processes: [])
    }

    static func failed(at date: Date = Date()) -> Self {
        Self(capturedAt: date, availability: .failed, processes: [])
    }
}

struct DetectedMeetingActivity: Equatable, Sendable {
    let sourceID: String
    let link: CalendarMeetingCanonicalLink
    let isRunningInput: Bool
    let isRunningOutput: Bool

    var sessionKey: String { "\(sourceID):\(link.id)" }
}

/// Ephemeral identities for calls that have no matching selected calendar event.
/// A short mute/reconnect retains the session, including its cancellation veto.
/// Once a session's recording has ended, the call app using the microphone again
/// after at least five seconds without it is a new call: two calls in a row in one app
/// get two recordings, while a device switch or a missed snapshot keeps the session.
struct AdHocMeetingSessionTracker: Sendable {
    private static let newCallAfterMicrophonePause: TimeInterval = 5

    private struct Session: Sendable {
        let sourceID: String
        let occurrence: CalendarMeetingOccurrence
        var lastActivity: Date
        var recordingEndedAt: Date?
        /// When the call app was first seen without the microphone.
        var inputLostAt: Date?

        /// Whether microphone use at `now` belongs to a new call. A tab lookup can deliver a
        /// snapshot after the stop that was taken before it; the microphone it shows still
        /// belongs to the recorded call.
        func isFollowedByNewCall(at now: Date) -> Bool {
            guard let recordingEndedAt, now > recordingEndedAt, let inputLostAt else { return false }
            return now.timeIntervalSince(inputLostAt) >= AdHocMeetingSessionTracker.newCallAfterMicrophonePause
        }
    }

    private var sessions: [String: Session] = [:]

    var occurrences: [CalendarMeetingOccurrence] {
        sessions.values.map(\.occurrence).sorted { $0.id < $1.id }
    }

    /// The call may go on after its recording was stopped by hand, so the session stays.
    mutating func recordingDidEnd(_ digest: String, now: Date) {
        guard let key = sessions.first(where: { $0.value.occurrence.id == digest })?.key else { return }
        sessions[key]?.recordingEndedAt = now
        sessions[key]?.lastActivity = now
    }

    /// Notes what a snapshot shows without its tab lookups, because a newer snapshot can
    /// replace one that still waits for them. A source that does not run at all has
    /// released the microphone; one that only plays sound may need its tab to tell.
    mutating func observeSources(running: Set<String>, usingMicrophone: Set<String>, now: Date) {
        endPauses(of: usingMicrophone, now: now)
        for (key, session) in sessions
        where session.inputLostAt == nil && !running.contains(session.sourceID) {
            sessions[key]?.inputLostAt = now
        }
    }

    /// Ends the pause of a call whose app uses the microphone again, unless that use belongs
    /// to a new call.
    private mutating func endPauses(of sources: Set<String>, now: Date) {
        for (key, session) in sessions
        where sources.contains(session.sourceID) && !session.isFollowedByNewCall(at: now) {
            sessions[key]?.inputLostAt = nil
        }
    }

    /// - Parameters:
    ///   - microphoneSources: sources that use the microphone, also those without an
    ///     entry in `activities`.
    ///   - unresolvedSources: running sources whose call could not be told: several
    ///     meeting tabs, a failed tab lookup or a matching calendar event. They say
    ///     nothing about a session's microphone.
    mutating func update(
        activities: [DetectedMeetingActivity],
        now: Date,
        activeRecordingDigest: String?,
        microphoneSources: Set<String> = [],
        unresolvedSources: Set<String> = []
    ) {
        sessions = sessions.filter {
            $0.value.occurrence.id == activeRecordingDigest
                || now.timeIntervalSince($0.value.lastActivity) < 90
        }
        let inputActivities = activities.filter(\.isRunningInput)
        let inputSources = microphoneSources.union(inputActivities.map(\.sourceID))
        // The app may use the microphone, but not provably for this call.
        endPauses(of: inputSources, now: now)
        for activity in activities where activity.isRunningInput || activity.isRunningOutput {
            let isNewCall = activity.isRunningInput
                && sessions[activity.sessionKey]?.isFollowedByNewCall(at: now) == true
            if !isNewCall, var session = sessions[activity.sessionKey] {
                session.lastActivity = now
                sessions[activity.sessionKey] = session
            } else if activity.isRunningInput {
                let title = String.localizedStringWithFormat(
                    String(localized: "calendarMeeting.detected.titleFormat"),
                    activity.link.provider.displayName
                )
                let occurrence = CalendarMeetingOccurrence(
                    eventIdentifier: "ad-hoc:\(UUID().uuidString)",
                    occurrenceStart: now,
                    startDate: now,
                    endDate: now,
                    title: title,
                    calendarID: "",
                    participationStatus: .noCurrentUser,
                    meetingLinks: [activity.link],
                    isAdHoc: true
                )
                sessions[activity.sessionKey] = Session(
                    sourceID: activity.sourceID, occurrence: occurrence, lastActivity: now
                )
            }
        }

        let inputKeys = Set(inputActivities.map(\.sessionKey))
        for (key, session) in sessions {
            if inputKeys.contains(key) {
                sessions[key]?.inputLostAt = nil
            } else if session.inputLostAt == nil, !inputSources.contains(session.sourceID),
                      !unresolvedSources.contains(session.sourceID) {
                sessions[key]?.inputLostAt = now
            }
        }
    }

    func occurrence(for activity: DetectedMeetingActivity) -> CalendarMeetingOccurrence? {
        sessions[activity.sessionKey]?.occurrence
    }
}

/// Finds the end of a native call at the process level (#1777). New Teams plays its
/// call-ended tone from a helper process for about 11 seconds after the process that
/// carried the call stopped the microphone and the speaker. Without this filter the
/// tone counts as the call, so the hang-up looks like a mute and waits through the
/// ad-hoc grace.
///
/// A call process is one that ran the microphone and the speaker together. It stays
/// tracked while it runs either of them. When it stops both within the policy's
/// hang-up window after its last microphone use, and no process of the app uses the
/// microphone, the app's call has ended: sound from any of its processes then does not
/// count as meeting audio until the app uses the microphone again. A process that
/// muted long before its audio stopped does not end the call.
struct NativeCallEndFilter: Sendable {
    /// Longer than the call-ended tone and the stop warning. Starts need the microphone
    /// or the camera, so the filter mostly matters for auto-stop; the limit keeps a
    /// listen-only call in the same app, joined right after, from staying filtered.
    static let endedCallLifetime: TimeInterval = 60

    private struct CallProcess: Sendable {
        let provider: MeetingProvider
        var lastInputAt: Date
    }

    private var callProcesses: [pid_t: CallProcess] = [:]
    private var endedCalls: [MeetingProvider: Date] = [:]

    mutating func activeProcesses(
        in processes: [MeetingAudioProcess],
        now: Date,
        provider: (String) -> MeetingProvider?
    ) -> [MeetingAudioProcess] {
        let active = processes.filter { $0.isRunningInput || $0.isRunningOutput }
        var inputProviders = Set<MeetingProvider>()
        for process in active {
            guard let appProvider = provider(process.bundleIdentifier) else { continue }
            if process.isRunningInput { inputProviders.insert(appProvider) }
            if var call = callProcesses[process.processID] {
                if process.isRunningInput { call.lastInputAt = now }
                callProcesses[process.processID] = call
            } else if process.isRunningInput && process.isRunningOutput {
                callProcesses[process.processID] = CallProcess(provider: appProvider, lastInputAt: now)
            }
        }
        let activeIDs = Set(active.map(\.processID))
        for (processID, call) in callProcesses where !activeIDs.contains(processID) {
            callProcesses[processID] = nil
            if !inputProviders.contains(call.provider),
               now.timeIntervalSince(call.lastInputAt) <= CalendarMeetingAutomationPolicy.autoStopHangUpInputWindow {
                endedCalls[call.provider] = now
            }
        }
        endedCalls = endedCalls.filter {
            !inputProviders.contains($0.key) && now.timeIntervalSince($0.value) < Self.endedCallLifetime
        }
        guard !endedCalls.isEmpty else { return active }
        return active.filter { process in
            guard let appProvider = provider(process.bundleIdentifier) else { return true }
            return endedCalls[appProvider] == nil
        }
    }
}

struct MeetingCameraActivitySnapshot: Equatable, Sendable {
    let capturedAt: Date
    let availability: MeetingActivityAvailability
    let isAnyCameraRunning: Bool

    static func unsupported(at date: Date = Date()) -> Self {
        Self(
            capturedAt: date,
            availability: .unsupported,
            isAnyCameraRunning: false
        )
    }

    static func failed(at date: Date = Date()) -> Self {
        Self(
            capturedAt: date,
            availability: .failed,
            isAnyCameraRunning: false
        )
    }
}

struct CalendarMeetingRecordingHandle: Equatable, Sendable {
    let id: UUID
    let outputURL: URL
}

protocol CalendarMeetingEventProviding: Sendable {
    func authorizationStatus() async -> CalendarMeetingCalendarAuthorization
    func requestFullAccess() async throws -> Bool
    func calendars() async throws -> [CalendarMeetingCalendar]
    func occurrences(
        in interval: DateInterval,
        calendarIDs: Set<String>
    ) async throws -> [CalendarMeetingOccurrence]
    func changes() async -> AsyncStream<Void>
    /// The timed events of all calendars in `interval`, to link a recording to:
    /// also events without a call link or that were declined. Requires full access.
    func eventsForRecording(in interval: DateInterval) async throws -> [CalendarMeetingTranscriptMetadata]
}

extension CalendarMeetingEventProviding {
    func eventsForRecording(in interval: DateInterval) async throws -> [CalendarMeetingTranscriptMetadata] {
        let calendarIDs = Set(try await calendars().map(\.id))
        return try await occurrences(in: interval, calendarIDs: calendarIDs)
            .filter { !$0.isAdHoc }
            .map(\.transcriptMetadata)
    }
}

/// What a recording can be linked to, for the meeting picker of the Recorder.
enum RecordingMeetingCandidates: Equatable, Sendable {
    /// Events of the recording's day, the most likely first.
    case events([CalendarMeetingTranscriptMetadata])
    case needsPremium
    /// Calendar access is missing; `canAsk` when macOS can still ask for it.
    case needsCalendarAccess(canAsk: Bool)
    case unavailable
}

enum RecordingMeetingMatching {
    /// The days the recording touches, from the start of its first to the end of its last.
    static func searchInterval(for recording: DateInterval, calendar: Calendar = .current) -> DateInterval {
        let start = calendar.startOfDay(for: recording.start)
        let lastDay = calendar.startOfDay(for: recording.end)
        let end = calendar.date(byAdding: .day, value: 1, to: lastDay) ?? lastDay.addingTimeInterval(24 * 60 * 60)
        return DateInterval(start: start, end: end)
    }

    /// Events that overlap the recording come first, the one that covers the most of
    /// it in relation to both lengths before the others, so of two meetings back to
    /// back the one the recording mostly falls into wins, and a long block that only
    /// contains it comes later. Then the others, the closest in time first. Each event
    /// appears once.
    static func sorted(
        _ events: [CalendarMeetingTranscriptMetadata],
        recording: DateInterval
    ) -> [CalendarMeetingTranscriptMetadata] {
        var seen = Set<String>()
        let unique = events.filter { seen.insert("\($0.eventIdentifier)\u{0}\($0.startDate.timeIntervalSince1970)").inserted }
        func overlap(_ event: CalendarMeetingTranscriptMetadata) -> Double {
            let shared = min(event.endDate, recording.end).timeIntervalSince(max(event.startDate, recording.start))
            let union = max(event.endDate, recording.end).timeIntervalSince(min(event.startDate, recording.start))
            return shared > 0 && union > 0 ? shared / union : 0
        }
        func gap(_ event: CalendarMeetingTranscriptMetadata) -> TimeInterval {
            max(0, event.startDate.timeIntervalSince(recording.end), recording.start.timeIntervalSince(event.endDate))
        }
        return unique.sorted { lhs, rhs in
            let (lhsOverlap, rhsOverlap) = (overlap(lhs), overlap(rhs))
            if lhsOverlap != rhsOverlap { return lhsOverlap > rhsOverlap }
            let (lhsGap, rhsGap) = (gap(lhs), gap(rhs))
            if lhsGap != rhsGap { return lhsGap < rhsGap }
            if lhs.startDate != rhs.startDate { return lhs.startDate < rhs.startDate }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// Whether the event overlaps the recording at all.
    static func overlaps(_ event: CalendarMeetingTranscriptMetadata, recording: DateInterval) -> Bool {
        event.startDate < recording.end && event.endDate > recording.start
    }
}

extension CalendarMeetingTranscriptMetadata {
    /// The same occurrence of the same event; a recurring event has one per day.
    func isSameEvent(as other: CalendarMeetingTranscriptMetadata) -> Bool {
        eventIdentifier == other.eventIdentifier
            && abs(startDate.timeIntervalSince(other.startDate)) < 1
    }

    private static let manualIdentifierPrefix = "manual:"

    /// A meeting entered by hand for a recording that is in no calendar, with the
    /// recording's start and end as its time. Nil without a title. Entered again,
    /// it keeps `identifier`, so it stays the same meeting.
    static func manual(
        title: String,
        attendees: [CalendarMeetingParticipant],
        recording: DateInterval,
        identifier: String? = nil
    ) -> CalendarMeetingTranscriptMetadata? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        return CalendarMeetingTranscriptMetadata(
            eventIdentifier: identifier ?? "\(manualIdentifierPrefix)\(UUID().uuidString)",
            title: title,
            startDate: recording.start,
            endDate: recording.end,
            location: nil,
            organizer: nil,
            attendees: attendees
        )
    }

    /// Entered by hand rather than taken from a calendar.
    var isManual: Bool { eventIdentifier.hasPrefix(Self.manualIdentifierPrefix) }
}

/// The attendees of a meeting entered by hand, typed as names or email addresses
/// separated by commas, semicolons or new lines: `Anna Berg, ben@example.com,
/// Carla Diaz <carla@example.com>`.
enum ManualMeetingAttendees {
    static func parse(_ text: String) -> [CalendarMeetingParticipant] {
        var seen = Set<String>()
        return text
            .split(whereSeparator: { $0.isNewline || ",;".contains($0) })
            .compactMap { entry -> CalendarMeetingParticipant? in
                let entry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !entry.isEmpty else { return nil }
                var name: String? = entry
                var email: String?
                if let open = entry.lastIndex(of: "<"), entry.hasSuffix(">") {
                    let address = entry[entry.index(after: open)..<entry.index(before: entry.endIndex)]
                        .trimmingCharacters(in: .whitespaces)
                    name = String(entry[..<open]).trimmingCharacters(in: .whitespaces)
                    email = address.isEmpty ? nil : address
                } else if entry.contains("@"), !entry.contains(where: \.isWhitespace) {
                    (name, email) = (nil, entry)
                }
                if name?.isEmpty == true { name = nil }
                guard name != nil || email != nil,
                      seen.insert((email ?? name ?? "").lowercased()).inserted else { return nil }
                return CalendarMeetingParticipant(name: name, emailAddress: email, status: .unknown, isCurrentUser: false)
            }
    }

    /// The attendees as `parse` reads them, to edit them again.
    static func text(of attendees: [CalendarMeetingParticipant]) -> String {
        attendees.compactMap { attendee in
            switch (attendee.name, attendee.emailAddress) {
            case let (name?, email?): "\(name) <\(email)>"
            case let (name?, nil): name
            case let (nil, email?): email
            case (nil, nil): nil
            }
        }
        .joined(separator: ", ")
    }
}

protocol MeetingAudioActivityCollecting: Sendable {
    func startCollecting() async -> AsyncStream<MeetingActivitySnapshot>
    func stopCollecting() async
}

protocol MeetingCameraActivityCollecting: Sendable {
    func startCollecting() async -> AsyncStream<MeetingCameraActivitySnapshot>
    func stopCollecting() async
}

protocol BrowserURLResolving: Sendable {
    func activeURL(for bundleIdentifier: String) async -> URL?
    /// All open tab URLs. nil means unavailable; [] means a successful empty read.
    func meetingTabURLs(for bundleIdentifier: String) async -> [URL]?
}

enum SupportedMeetingBrowser {
    static let safari = "com.apple.Safari"
    static let arc = "company.thebrowser.Browser"
    static let chrome = "com.google.Chrome"
    static let chromeBeta = "com.google.Chrome.beta"
    static let chromeDev = "com.google.Chrome.dev"
    static let chromeCanary = "com.google.Chrome.canary"
    static let brave = "com.brave.Browser"
    static let edge = "com.microsoft.edgemac"
    static let opera = "com.operasoftware.Opera"
    static let vivaldi = "com.vivaldi.Vivaldi"
    static let chromium = "org.chromium.Chromium"
    static let wavebox = "com.bookry.wavebox"
    static let firefox = "org.mozilla.firefox"
    static let firefoxDeveloperEdition = "org.mozilla.firefoxdeveloperedition"
    static let firefoxNightly = "org.mozilla.nightly"
    static let zen = "app.zen-browser.zen"

    static let automaticURLBundleIdentifiers: Set<String> = [
        safari, arc, chrome, chromeBeta, chromeDev, chromeCanary, brave, edge, opera, vivaldi,
        chromium, wavebox
    ]

    static let reminderOnlyBundleIdentifiers: Set<String> = [
        firefox, firefoxDeveloperEdition, firefoxNightly, zen
    ]

    static func supportsAutomaticURLResolution(_ bundleIdentifier: String) -> Bool {
        automaticURLBundleIdentifiers.contains(bundleIdentifier)
    }

    static func isKnownBrowser(_ bundleIdentifier: String) -> Bool {
        supportsAutomaticURLResolution(bundleIdentifier)
            || reminderOnlyBundleIdentifiers.contains(bundleIdentifier)
    }
}

enum BrowserAudioProcessAttribution {
    // Current Safari/WebKit versions attribute browser meeting audio to the
    // GPU XPC process rather than to Safari itself. This attribution only
    // selects Safari for URL resolution; the controller still requires the
    // browser's tab URLs to match the canonical meeting identity.
    static let safariWebKitGPUProcess = "com.apple.WebKit.GPU"

    private static let supportedHelperSuffixes = [
        ".helper",
        ".helper.renderer"
    ]

    static func canonicalBrowserBundleIdentifier(
        for audioProcessBundleIdentifier: String
    ) -> String? {
        if audioProcessBundleIdentifier == safariWebKitGPUProcess {
            return SupportedMeetingBrowser.safari
        }

        if SupportedMeetingBrowser.supportsAutomaticURLResolution(
            audioProcessBundleIdentifier
        ) {
            return audioProcessBundleIdentifier
        }

        return SupportedMeetingBrowser.automaticURLBundleIdentifiers
            .subtracting([SupportedMeetingBrowser.safari])
            .sorted { $0.count > $1.count }
            .first { browserBundleIdentifier in
                supportedHelperSuffixes.contains { suffix in
                    audioProcessBundleIdentifier == browserBundleIdentifier + suffix
                }
            }
    }

    /// Chrome Beta, Dev and Canary ship the same `com.google.Chrome.helper`
    /// identifiers as stable Chrome, so a browser helper belongs to the app
    /// bundle it runs from. A helper inside an unsupported app is rejected; the
    /// helper identifier alone decides only when the host app is unknown.
    static func canonicalBrowserBundleIdentifier(
        for audioProcessBundleIdentifier: String,
        hostAppBundleIdentifier: @autoclosure () -> String?
    ) -> String? {
        guard let browserBundleIdentifier = canonicalBrowserBundleIdentifier(
            for: audioProcessBundleIdentifier
        ) else {
            return nil
        }
        guard browserBundleIdentifier != audioProcessBundleIdentifier,
              browserBundleIdentifier != SupportedMeetingBrowser.safari,
              let hostAppBundleIdentifier = hostAppBundleIdentifier() else {
            return browserBundleIdentifier
        }
        return SupportedMeetingBrowser.supportsAutomaticURLResolution(hostAppBundleIdentifier)
            ? hostAppBundleIdentifier
            : nil
    }
}

extension RecordingTranscriptDocument {
    /// `<recording>.transcript.json` beside a recording, or nil when it has none.
    /// Reads a file, so call it off the main actor.
    static func load(besideAudio audioURL: URL) -> RecordingTranscriptDocument? {
        let url = audioURL.deletingPathExtension().appendingPathExtension("transcript.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RecordingTranscriptDocument.self, from: data)
    }
}
