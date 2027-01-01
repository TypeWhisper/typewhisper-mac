import AppKit
import AVFoundation
import Combine
import Foundation
import os

private let calendarMeetingAutomationLogger = Logger(
    subsystem: AppConstants.loggerSubsystem,
    category: "CalendarMeetingAutomation"
)

func requestCalendarMeetingCalendarAccess(
    using provider: any CalendarMeetingEventProviding
) async -> CalendarMeetingCalendarAccessRequestOutcome {
    do {
        let granted = try await provider.requestFullAccess()
        let authorization = await provider.authorizationStatus()
        let failure: CalendarMeetingCalendarAccessRequestFailure?
        if authorization == .fullAccess {
            failure = nil
        } else if granted || authorization == .notDetermined {
            failure = .notCompleted
        } else {
            failure = nil
        }
        return CalendarMeetingCalendarAccessRequestOutcome(
            authorization: authorization,
            failure: failure
        )
    } catch {
        let authorization = await provider.authorizationStatus()
        let error = error as NSError
        return CalendarMeetingCalendarAccessRequestOutcome(
            authorization: authorization,
            failure: .system(domain: error.domain, code: error.code)
        )
    }
}

@MainActor
final class CalendarMeetingAutomationController: ObservableObject {
    nonisolated static func shouldActivateOSServices(
        hasPremiumAccess: Bool,
        startMode: CalendarMeetingStartMode
    ) -> Bool {
        hasPremiumAccess && startMode != .off
    }

    nonisolated static func shouldResolveBrowserURL(for process: MeetingAudioProcess) -> Bool {
        (process.isRunningInput || process.isRunningOutput)
            && SupportedMeetingBrowser.supportsAutomaticURLResolution(process.bundleIdentifier)
    }

    nonisolated static func meetingLinks(in tabURLs: [URL]) -> Set<CalendarMeetingCanonicalLink> {
        Set(tabURLs.compactMap { MeetingLinkParser().parse(url: $0) })
    }

    nonisolated static func aggregatedBrowserProcesses(
        _ processes: [MeetingAudioProcess]
    ) -> [MeetingAudioProcess] {
        let canonicalProcesses = processes.compactMap { process -> MeetingAudioProcess? in
            guard let bundleIdentifier = BrowserAudioProcessAttribution
                .canonicalBrowserBundleIdentifier(for: process.bundleIdentifier) else {
                return nil
            }
            return MeetingAudioProcess(
                audioObjectID: process.audioObjectID,
                processID: process.processID,
                bundleIdentifier: bundleIdentifier,
                isRunningInput: process.isRunningInput,
                isRunningOutput: process.isRunningOutput
            )
        }
        return Dictionary(grouping: canonicalProcesses) { $0.bundleIdentifier }
            .compactMap { bundleIdentifier, groupedProcesses in
                guard SupportedMeetingBrowser.supportsAutomaticURLResolution(
                    bundleIdentifier
                ),
                let representative = groupedProcesses.min(by: {
                    if $0.processID != $1.processID {
                        return $0.processID < $1.processID
                    }
                    return $0.audioObjectID < $1.audioObjectID
                }) else {
                    return nil
                }
                return MeetingAudioProcess(
                    audioObjectID: representative.audioObjectID,
                    processID: representative.processID,
                    bundleIdentifier: bundleIdentifier,
                    isRunningInput: groupedProcesses.contains { $0.isRunningInput },
                    isRunningOutput: groupedProcesses.contains { $0.isRunningOutput }
                )
            }
            .sorted { $0.bundleIdentifier < $1.bundleIdentifier }
    }

    nonisolated static func canUseAutoStopNotifications(
        authorization: CalendarMeetingNotificationAuthorization
    ) -> Bool {
        authorization.permitsAutoStop
    }

    nonisolated static func shouldStartCalendarAccessRequest(
        hasPremiumAccess: Bool,
        startMode: CalendarMeetingStartMode,
        showsNextMeetingInMenu: Bool = false,
        isRequestInFlight: Bool
    ) -> Bool {
        hasPremiumAccess && (startMode != .off || showsNextMeetingInMenu) && !isRequestInFlight
    }

    nonisolated static func shouldRequestNotifications(
        hasPremiumAccess: Bool,
        startMode: CalendarMeetingStartMode,
        calendarAuthorization: CalendarMeetingCalendarAuthorization,
        detectAdHocMeetings: Bool = false
    ) -> Bool {
        hasPremiumAccess
            && startMode != .off
            && (calendarAuthorization == .fullAccess || detectAdHocMeetings)
    }

    nonisolated static func automationUserAction(
        for response: CalendarMeetingNotificationResponse
    ) -> CalendarMeetingAutomationUserAction? {
        switch response {
        case .armStart(let digest):
            .armOccurrence(digest)
        case .suppress(let digest):
            .suppressOccurrence(digest)
        case .continueRecording, .openRecorder:
            nil
        }
    }

    typealias EventProviderFactory = @MainActor () -> any CalendarMeetingEventProviding
    typealias AudioCollectorFactory = @MainActor () -> any MeetingAudioActivityCollecting
    typealias CameraCollectorFactory = @MainActor () -> any MeetingCameraActivityCollecting
    typealias BrowserResolverFactory = @MainActor () -> any BrowserURLResolving
    typealias NotificationServiceFactory = @MainActor () -> any CalendarMeetingNotifying

    @Published private(set) var hasPremiumAccess: Bool
    @Published private(set) var startMode: CalendarMeetingStartMode
    @Published private(set) var autoStopEnabled: Bool
    @Published private(set) var autoStopCountdown: TimeInterval
    /// Off: meetings start and stop after the same countdowns, with nothing on screen (#1079).
    @Published private(set) var showsMeetingIndicator: Bool
    /// Shows the next meeting in the menu bar menu, also while automation is off.
    @Published private(set) var showsNextMeetingInMenu: Bool
    /// Today's and tomorrow's meetings for the menu, empty unless it shows them.
    @Published private(set) var upcomingMeetings: [UpcomingMeeting] = [] {
        didSet {
            guard let recorded = recordedMeeting,
                  let meeting = upcomingMeeting(withDigest: recorded.id),
                  meeting != recorded.meeting else { return }
            recordedMeeting?.meeting = meeting
        }
    }
    /// The calendar meeting whose recording runs, however it was started.
    @Published private(set) var recordedMeeting: RecordedMeeting?
    @Published private(set) var detectAdHocMeetings: Bool
    @Published private(set) var confirmSoloEvents: Bool
    @Published private(set) var selectedCalendarIDs: Set<String>
    @Published private(set) var enabledProviders: Set<MeetingProvider>
    @Published private(set) var calendars: [CalendarMeetingCalendar] = []
    @Published private(set) var calendarAuthorization: CalendarMeetingCalendarAuthorization = .notDetermined
    @Published private(set) var notificationAuthorization: CalendarMeetingNotificationAuthorization = .notDetermined
    @Published private(set) var isAutomationActive = false
    @Published private(set) var isCalendarAccessRequestInFlight = false
    @Published private(set) var calendarAccessRequestFailure:
        CalendarMeetingCalendarAccessRequestFailure?

    var canEnableAutoStop: Bool {
        hasPremiumAccess && startMode != .off
            && (calendarAuthorization == .fullAccess || detectAdHocMeetings)
    }

    private struct ActiveCalendarRecordingContext {
        let handle: CalendarMeetingRecordingHandle
        let occurrenceDigest: String
        /// Nil for a meeting recorded from the menu that automation cannot detect.
        let identity: CalendarMeetingCanonicalLink?
        /// Set for a recording from the menu.
        var meeting: UpcomingMeeting?
    }

    private let licenseService: LicenseService
    private let premiumAccountService: PremiumAccountService
    private let recorderViewModel: AudioRecorderViewModel
    private let dictationViewModel: DictationViewModel
    private let countdownModel: CalendarMeetingCountdownModel
    private let defaults: UserDefaults
    private let eventProviderFactory: EventProviderFactory
    private let audioCollectorFactory: AudioCollectorFactory
    private let cameraCollectorFactory: CameraCollectorFactory
    private let browserResolverFactory: BrowserResolverFactory
    private let notificationServiceFactory: NotificationServiceFactory
    private let linkOpener: @MainActor (URL) -> Void
    private let premiumAccessProvider: @MainActor () -> Bool
    private let nowProvider: @MainActor () -> Date

    private var policy = CalendarMeetingAutomationPolicy()
    private var currentOccurrences: [CalendarMeetingOccurrence] = []
    private var adHocMeetings = AdHocMeetingSessionTracker()
    /// Occurrences the user joined or recorded from the menu.
    private var digestsChosenInMenu = Set<String>()
    private var nativeCallEnds = NativeCallEndFilter()
    private var allOccurrences: [CalendarMeetingOccurrence] {
        currentOccurrences + adHocMeetings.occurrences
    }
    private var latestActivitySnapshot: MeetingActivitySnapshot?
    private var eventProvider: (any CalendarMeetingEventProviding)?
    private var audioCollector: (any MeetingAudioActivityCollecting)?
    private var cameraCollector: (any MeetingCameraActivityCollecting)?
    private var browserResolver: (any BrowserURLResolving)?
    private var notificationService: (any CalendarMeetingNotifying)?
    private var activeCalendarRecording: ActiveCalendarRecordingContext? {
        didSet {
            guard activeCalendarRecording?.handle != oldValue?.handle else { return }
            recordedMeeting = activeCalendarRecording.map {
                RecordedMeeting(
                    id: $0.occurrenceDigest,
                    since: nowProvider(),
                    meeting: $0.meeting ?? upcomingMeeting(withDigest: $0.occurrenceDigest)
                )
            }
        }
    }
    private var activeAutoStopWarningDigest: String?
    /// Countdowns the policy started, kept while hidden so turning the
    /// indicator back on shows them again with their deadlines (#1079).
    private var pendingStartCountdown: (occurrence: CalendarMeetingOccurrence, deadline: Date)?
    private var pendingStopCountdown: (handle: CalendarMeetingRecordingHandle, deadline: Date)?
    private var activeAutoStopWarningHandle: CalendarMeetingRecordingHandle?
    private var calendarAutoStopTrackingActive = false
    private var notificationRouterInstalled = false
    private var initialized = false
    private var refreshGeneration = 0
    private var activityGeneration = 0
    private var cameraActivityGeneration = 0
    private var recordingStartGeneration = 0
    private var refreshTask: Task<Void, Never>?
    private var horizonRefreshTask: Task<Void, Never>?
    private var eventChangesTask: Task<Void, Never>?
    private var eventChangesSessionID: UUID?
    private var collectorTask: Task<Void, Never>?
    private var collectorSessionID: UUID?
    private var collectorShouldBeRunning = false
    private var cameraCollectorTask: Task<Void, Never>?
    private var cameraCollectorSessionID: UUID?
    private var cameraCollectorShouldBeRunning = false
    private var policyTimerTask: Task<Void, Never>?
    private var recordingStartTask: Task<Void, Never>?
    private var notificationTask: Task<Void, Never>?
    private var notificationGeneration = 0
    private var calendarAccessRequestTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var environmentObserverTokens: [NSObjectProtocol] = []

    init(
        licenseService: LicenseService,
        premiumAccountService: PremiumAccountService,
        recorderViewModel: AudioRecorderViewModel,
        dictationViewModel: DictationViewModel,
        countdownModel: CalendarMeetingCountdownModel,
        defaults: UserDefaults = .standard,
        eventProviderFactory: @escaping EventProviderFactory = { EventKitCalendarMeetingProvider() },
        audioCollectorFactory: @escaping AudioCollectorFactory = { MeetingAudioActivityCollector() },
        cameraCollectorFactory: @escaping CameraCollectorFactory = {
            MeetingCameraActivityCollector()
        },
        browserResolverFactory: @escaping BrowserResolverFactory = { BrowserURLResolver() },
        notificationServiceFactory: @escaping NotificationServiceFactory = {
            CalendarMeetingNotificationService()
        },
        linkOpener: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        calendarAuthorizationProvider: () -> CalendarMeetingCalendarAuthorization = {
            EventKitCalendarMeetingProvider.currentAuthorization
        },
        premiumAccessProvider: (@MainActor () -> Bool)? = nil,
        nowProvider: @escaping @MainActor () -> Date = Date.init
    ) {
        self.licenseService = licenseService
        self.premiumAccountService = premiumAccountService
        self.recorderViewModel = recorderViewModel
        self.dictationViewModel = dictationViewModel
        self.countdownModel = countdownModel
        self.defaults = defaults
        self.eventProviderFactory = eventProviderFactory
        self.audioCollectorFactory = audioCollectorFactory
        self.cameraCollectorFactory = cameraCollectorFactory
        self.browserResolverFactory = browserResolverFactory
        self.notificationServiceFactory = notificationServiceFactory
        self.linkOpener = linkOpener
        self.nowProvider = nowProvider

        let accessProvider = premiumAccessProvider ?? {
            CalendarMeetingPremiumAccess.isGranted(
                hasCommercialLicense: licenseService.hasCommercialLicense,
                hasPremiumEntitlement: premiumAccountService.hasPremiumEntitlement
            )
        }
        self.premiumAccessProvider = accessProvider
        hasPremiumAccess = accessProvider()
        let startMode = CalendarMeetingStartMode(
            rawValue: defaults.string(forKey: UserDefaultsKeys.calendarMeetingStartMode) ?? ""
        ) ?? .off
        self.startMode = startMode
        if let stored = defaults.object(forKey: UserDefaultsKeys.calendarMeetingShowsNextInMenu) as? Bool {
            showsNextMeetingInMenu = stored
        } else {
            // Decided once: only who already let automation read the calendar gets the menu
            // section without asking for it.
            let shows = startMode != .off && calendarAuthorizationProvider() == .fullAccess
            showsNextMeetingInMenu = shows
            defaults.set(shows, forKey: UserDefaultsKeys.calendarMeetingShowsNextInMenu)
        }
        autoStopEnabled = defaults.bool(forKey: UserDefaultsKeys.calendarMeetingAutoStopEnabled)
        autoStopCountdown = CalendarMeetingAutomationConfiguration.autoStopCountdown(
            stored: defaults.double(forKey: UserDefaultsKeys.calendarMeetingAutoStopCountdownSeconds)
        )
        let showsMeetingIndicator = defaults.object(forKey: UserDefaultsKeys.calendarMeetingShowsIndicator) as? Bool ?? true
        self.showsMeetingIndicator = showsMeetingIndicator
        recorderViewModel.showsMeetingIndicator = showsMeetingIndicator
        detectAdHocMeetings = defaults.bool(forKey: UserDefaultsKeys.calendarMeetingDetectAdHoc)
        confirmSoloEvents = defaults.bool(forKey: UserDefaultsKeys.calendarMeetingConfirmSoloEvents)
        selectedCalendarIDs = Set(
            defaults.stringArray(forKey: UserDefaultsKeys.calendarMeetingSelectedCalendarIDs) ?? []
        )
        if defaults.object(forKey: UserDefaultsKeys.calendarMeetingEnabledProviderIDs) == nil {
            enabledProviders = Set(MeetingProvider.allCases)
        } else {
            enabledProviders = CalendarMeetingEnabledProviders.resolve(
                storedEnabledIDs: defaults.stringArray(
                    forKey: UserDefaultsKeys.calendarMeetingEnabledProviderIDs
                ) ?? [],
                storedKnownIDs: defaults.stringArray(
                    forKey: UserDefaultsKeys.calendarMeetingKnownProviderIDs
                )
            )
            persistEnabledProviders()
        }
        // The first refresh comes a moment later, and until then the menu would ask for
        // access the user gave long ago.
        if showsNextMeetingInMenu { calendarAuthorization = calendarAuthorizationProvider() }
    }

    private func persistEnabledProviders() {
        defaults.set(
            enabledProviders.map(\.rawValue).sorted(),
            forKey: UserDefaultsKeys.calendarMeetingEnabledProviderIDs
        )
        defaults.set(
            MeetingProvider.allCases.map(\.rawValue).sorted(),
            forKey: UserDefaultsKeys.calendarMeetingKnownProviderIDs
        )
    }

    #if DEBUG
    var testingHasActiveRecording: Bool { activeCalendarRecording != nil }

    func testingRefresh() async {
        await refreshAndWaitForCurrentGeneration()
    }

    func testingActivity(_ snapshot: MeetingActivitySnapshot) async {
        await processActivitySnapshot(snapshot)
        await recordingStartTask?.value
        await notificationTask?.value
    }

    func testingAdvanceTime() async {
        await advancePolicyTime()
        await recordingStartTask?.value
        await notificationTask?.value
    }

    func prepareScreenshotFixture(
        hasPremiumAccess: Bool,
        calendars: [CalendarMeetingCalendar]
    ) {
        self.hasPremiumAccess = hasPremiumAccess
        startMode = hasPremiumAccess ? .automatic : .off
        autoStopEnabled = hasPremiumAccess
        selectedCalendarIDs = hasPremiumAccess ? ["screenshot-team", "screenshot-personal"] : []
        enabledProviders = hasPremiumAccess ? Set(MeetingProvider.allCases) : []
        calendarAuthorization = hasPremiumAccess ? .fullAccess : .notDetermined
        showsNextMeetingInMenu = hasPremiumAccess
        if AppConstants.screenshotState != "automation-notice" { recordingNotices.confirm(.automaticRecording) }
        notificationAuthorization = hasPremiumAccess ? .authorized : .notDetermined
        self.calendars = hasPremiumAccess ? calendars : []
        isAutomationActive = hasPremiumAccess
        isCalendarAccessRequestInFlight = false
        calendarAccessRequestFailure = nil
    }
    #endif

    func initialize() {
        guard !initialized else { return }
        initialized = true

        licenseService.objectWillChange
            .merge(with: premiumAccountService.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    self?.entitlementDidChange()
                }
            }
            .store(in: &cancellables)

        recorderViewModel.$state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recorderOrDictationStateDidChange()
            }
            .store(in: &cancellables)

        recorderViewModel.$micEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recorderOrDictationStateDidChange()
            }
            .store(in: &cancellables)

        recorderViewModel.$systemAudioEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recorderOrDictationStateDidChange()
            }
            .store(in: &cancellables)

        recorderViewModel.$retranscribingRecordingURL
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recorderOrDictationStateDidChange()
            }
            .store(in: &cancellables)

        recorderViewModel.$isHistoryRetranscribing
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recorderOrDictationStateDidChange()
            }
            .store(in: &cancellables)

        dictationViewModel.$state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recorderOrDictationStateDidChange()
            }
            .store(in: &cancellables)

        observeEnvironmentChanges()
        entitlementDidChange()
    }

    func installNotificationRouterIfNeeded() {
        guard CalendarMeetingNotificationService.shouldInstallRouter(defaults: defaults) else { return }
        ensureNotificationRouterInstalled()
    }

    var recordingNotices: MeetingRecordingNotices { recorderViewModel.recordingNotices }

    /// The start mode the user picked. Automatic recording waits for the notice, and until
    /// then the previous mode stays in effect.
    func chooseStartMode(_ mode: CalendarMeetingStartMode) {
        guard mode == .automatic, startMode != .automatic else {
            recordingNotices.withdraw(.turnOnAutomaticRecording)
            setStartMode(mode)
            return
        }
        recordingNotices.request(.turnOnAutomaticRecording) { [weak self] in
            self?.setStartMode(.automatic)
        }
        // The picker already shows the new choice. This makes it show the current mode again.
        if startMode != .automatic { objectWillChange.send() }
    }

    func setStartMode(_ mode: CalendarMeetingStartMode) {
        guard mode != startMode else { return }
        invalidatePendingRecordingStart()
        if activeCalendarRecording != nil {
            calendarAutoStopTrackingActive = false
            dismissAutoStopWarning()
        }
        if mode == .off {
            persistStartMode(.off)
            applyPolicyConfiguration(now: nowProvider())
            requestRefresh()
            return
        }
        persistStartMode(mode)
        applyPolicyConfiguration(now: nowProvider())
        requestRefresh()
    }

    func setDetectAdHocMeetings(_ enabled: Bool) {
        guard enabled != detectAdHocMeetings else { return }
        invalidatePendingRecordingStart()
        activityGeneration += 1
        detectAdHocMeetings = enabled
        defaults.set(enabled, forKey: UserDefaultsKeys.calendarMeetingDetectAdHoc)
        if !enabled { adHocMeetings = AdHocMeetingSessionTracker() }
        if activeCalendarRecording != nil {
            calendarAutoStopTrackingActive = false
            dismissAutoStopWarning()
        }
        applyPolicyConfiguration(now: nowProvider())
        requestRefresh()
    }

    func setConfirmSoloEvents(_ enabled: Bool) {
        guard enabled != confirmSoloEvents else { return }
        // An in-flight start stays valid here: the consent check after the recorder start
        // cancels it only if the event now needs confirmation, and keeps it armable.
        confirmSoloEvents = enabled
        defaults.set(enabled, forKey: UserDefaultsKeys.calendarMeetingConfirmSoloEvents)
        applyPolicyConfiguration(now: nowProvider())
    }

    func requestCalendarAccess() {
        let hasAccess = premiumAccessProvider()
        guard Self.shouldStartCalendarAccessRequest(
            hasPremiumAccess: hasAccess,
            startMode: startMode,
            showsNextMeetingInMenu: showsNextMeetingInMenu,
            isRequestInFlight: isCalendarAccessRequestInFlight
        ) else {
            if !hasAccess {
                entitlementDidChange()
            }
            return
        }

        calendarAccessRequestFailure = nil
        isCalendarAccessRequestInFlight = true
        let provider = eventProviderInstance()
        calendarAccessRequestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await requestCalendarMeetingCalendarAccess(using: provider)
            guard !Task.isCancelled else { return }

            self.calendarAccessRequestTask = nil
            self.isCalendarAccessRequestInFlight = false
            self.calendarAuthorization = outcome.authorization
            self.calendarAccessRequestFailure = outcome.failure

            if let failure = outcome.failure {
                switch failure {
                case .notCompleted:
                    calendarMeetingAutomationLogger.error(
                        "Calendar access request did not complete and authorization remains unavailable"
                    )
                case .system(let domain, let code):
                    calendarMeetingAutomationLogger.error(
                        "Calendar access request failed: \(domain, privacy: .public) code \(code)"
                    )
                }
            }

            guard Self.shouldRequestNotifications(
                hasPremiumAccess: self.premiumAccessProvider(),
                startMode: self.startMode,
                calendarAuthorization: outcome.authorization,
                detectAdHocMeetings: self.detectAdHocMeetings
            ) else {
                self.requestRefresh()
                return
            }

            if outcome.authorization == .fullAccess {
                await self.initializeCalendarSelectionIfNeeded(provider: provider)
            }
            let notificationService = self.notificationServiceInstance()
            self.ensureNotificationRouterInstalled()
            self.notificationAuthorization = await notificationService
                .configureAndRequestAuthorization()
            self.requestRefresh()
        }
    }

    func dismissCalendarAccessRequestFailure() {
        calendarAccessRequestFailure = nil
    }

    func setAutoStopEnabled(_ enabled: Bool) {
        guard !enabled || canEnableAutoStop else { return }
        guard autoStopEnabled != enabled else { return }
        autoStopEnabled = enabled
        if !enabled {
            calendarAutoStopTrackingActive = false
            dismissAutoStopWarning()
        }
        defaults.set(enabled, forKey: UserDefaultsKeys.calendarMeetingAutoStopEnabled)
        applyPolicyConfiguration(now: nowProvider())
    }

    /// A warning already on screen keeps its deadline; the next one uses the new length.
    func setAutoStopCountdown(_ seconds: TimeInterval) {
        let seconds = CalendarMeetingAutomationConfiguration.autoStopCountdown(stored: seconds)
        guard seconds != autoStopCountdown else { return }
        autoStopCountdown = seconds
        defaults.set(seconds, forKey: UserDefaultsKeys.calendarMeetingAutoStopCountdownSeconds)
        applyPolicyConfiguration(now: nowProvider())
    }

    func setShowsMeetingIndicator(_ shows: Bool) {
        guard showsMeetingIndicator != shows else { return }
        showsMeetingIndicator = shows
        recorderViewModel.showsMeetingIndicator = shows
        defaults.set(shows, forKey: UserDefaultsKeys.calendarMeetingShowsIndicator)
        // A countdown on screen goes, and comes back when shown again; its start
        // or stop happens at the deadline either way.
        if shows {
            let now = nowProvider()
            if let start = pendingStartCountdown, start.deadline > now {
                presentStartCountdown(start.occurrence, deadline: start.deadline)
            }
            if let stop = pendingStopCountdown, stop.deadline > now {
                presentAutoStopWarning(handle: stop.handle, deadline: stop.deadline)
            }
        } else {
            countdownModel.dismissStart()
            let stop = pendingStopCountdown
            dismissAutoStopWarning()
            pendingStopCountdown = stop
        }
    }

    /// Turning it on is what asks for calendar access.
    func setShowsNextMeetingInMenu(_ shows: Bool) {
        guard showsNextMeetingInMenu != shows else { return }
        showsNextMeetingInMenu = shows
        defaults.set(shows, forKey: UserDefaultsKeys.calendarMeetingShowsNextInMenu)
        guard shows, premiumAccessProvider() else {
            requestRefresh()
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await refreshAndWaitForCurrentGeneration()
            if showsNextMeetingInMenu, calendarAuthorization == .notDetermined {
                requestCalendarAccess()
            }
        }
    }

    // MARK: - Meetings from the menu

    /// Asks macOS for calendar access, or opens the place to change an earlier answer.
    func allowCalendarAccessFromMenu() {
        switch calendarAuthorization.permissionAction {
        case .requestAccess: requestCalendarAccess()
        case .openSystemSettings: openCalendarPrivacySettings()
        case .unavailable, .none: break
        }
    }

    func openLink(of meeting: UpcomingMeeting) {
        guard let link = meeting.joinLink else { return }
        linkOpener(link.url)
    }

    /// Automation leaves the meeting alone as well, in every calendar that holds it.
    func joinWithoutRecording(_ meeting: UpcomingMeeting) {
        digestsChosenInMenu.formUnion(meeting.copyIDs)
        let now = nowProvider()
        for digest in meeting.copyIDs.sorted() {
            // Stored here too, for a meeting automation does not know at the moment.
            persistSuppression(digest)
            applyPolicy(.userAction(.suppressOccurrence(digest), now: now))
        }
        // A start that is already on its way ends now, not with the next refresh.
        applyPolicyConfiguration(now: now)
        openLink(of: meeting)
    }

    func joinAndRecord(_ meeting: UpcomingMeeting) {
        guard canRecordMeeting else {
            openLink(of: meeting)
            return
        }
        recordingNotices.request(meeting.joinLink == nil ? .record : .joinAndRecord) { [weak self] in
            self?.openLink(of: meeting)
            self?.startRecording(meeting)
        }
    }

    func record(_ meeting: UpcomingMeeting) {
        guard canRecordMeeting else { return }
        recordingNotices.request(.record) { [weak self] in
            self?.startRecording(meeting)
        }
    }

    /// While automation is already starting a recording, that one goes on.
    private var canRecordMeeting: Bool {
        premiumAccessProvider() && recordingStartTask == nil && recorderViewModel.state == .idle
    }

    /// Records a meeting the user chose. Automation takes the recording over as its own,
    /// so it neither starts a second one for the same meeting nor announces it, and stops
    /// it like the ones it started.
    private func startRecording(_ meeting: UpcomingMeeting) {
        guard canRecordMeeting else { return }
        digestsChosenInMenu.formUnion(meeting.copyIDs)
        recordingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.recordingStartTask = nil }
            let handle: CalendarMeetingRecordingHandle
            do {
                handle = try await self.recorderViewModel.startCalendarMeetingRecording(
                    preferredBaseName: CalendarMeetingRecordingFilename.preferredBaseName(
                        title: meeting.title,
                        date: meeting.startDate
                    ),
                    transcriptMetadata: meeting.transcriptMetadata
                )
            } catch {
                // Stopped again while the capture was starting: nothing to report.
                if error as? AudioRecorderViewModel.RecorderAPIError != .notRecording {
                    self.recorderViewModel.showRecordingStartError(error)
                }
                self.applyPolicy(.recordingStartCancelled(
                    occurrenceDigest: meeting.id, now: self.nowProvider()
                ))
                return
            }
            let identity = self.automationLink(for: meeting)
            self.activeCalendarRecording = ActiveCalendarRecordingContext(
                handle: handle,
                occurrenceDigest: meeting.id,
                identity: identity,
                meeting: meeting
            )
            let autoStopArmed = identity != nil && self.autoStopEnabled && self.canEnableAutoStop
                && self.calendarAuthorization == .fullAccess
            self.calendarAutoStopTrackingActive = autoStopArmed
            if self.notificationService != nil {
                for digest in meeting.copyIDs { self.handle(.dismissStartNotifications(digest)) }
            }
            self.applyPolicy(.recordingStarted(
                handle: handle,
                occurrenceDigest: meeting.id,
                copies: meeting.copyIDs,
                identity: identity,
                autoStopArmed: autoStopArmed,
                now: self.nowProvider()
            ))
        }
    }

    private func upcomingMeeting(withDigest digest: String) -> UpcomingMeeting? {
        upcomingMeetings.first { $0.copyIDs.contains(digest) }
    }

    /// The link automation follows this meeting's call by, nil when it does not watch it.
    /// Only the call the menu opens counts: another link in the event is another call.
    private func automationLink(for meeting: UpcomingMeeting) -> CalendarMeetingCanonicalLink? {
        guard let opened = meeting.joinLink.flatMap({ MeetingLinkParser().parse(url: $0.url) }),
              currentOccurrences.contains(where: {
                  meeting.copyIDs.contains($0.id) && $0.meetingLinks.contains(opened)
              }) else { return nil }
        return opened
    }

    func setCalendar(_ calendarID: String, enabled: Bool) {
        invalidatePendingRecordingStart()
        if activeCalendarRecording != nil {
            calendarAutoStopTrackingActive = false
            dismissAutoStopWarning()
        }
        if enabled {
            selectedCalendarIDs.insert(calendarID)
        } else {
            selectedCalendarIDs.remove(calendarID)
        }
        defaults.set(
            selectedCalendarIDs.sorted(),
            forKey: UserDefaultsKeys.calendarMeetingSelectedCalendarIDs
        )
        defaults.set(
            true,
            forKey: UserDefaultsKeys.calendarMeetingCalendarSelectionInitialized
        )
        applyPolicyConfiguration(now: nowProvider())
        requestRefresh()
    }

    func setProvider(_ provider: MeetingProvider, enabled: Bool) {
        invalidatePendingRecordingStart()
        if activeCalendarRecording != nil {
            calendarAutoStopTrackingActive = false
            dismissAutoStopWarning()
        }
        if enabled {
            enabledProviders.insert(provider)
        } else {
            enabledProviders.remove(provider)
        }
        persistEnabledProviders()
        applyPolicyConfiguration(now: nowProvider())
        requestRefresh()
    }

    func refreshPermissionsAndEvents() {
        requestRefresh()
    }

    func openCalendarPrivacySettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
    }

    // MARK: - Meetings of recordings

    /// The calendar events a recording can be linked to: those of the days it
    /// touches, from all calendars, the most likely first.
    func meetingCandidates(forRecordingFrom start: Date, duration: TimeInterval) async -> RecordingMeetingCandidates {
        guard premiumAccessProvider() else { return .needsPremium }
        let provider = eventProviderInstance()
        let authorization = await provider.authorizationStatus()
        guard authorization == .fullAccess else {
            return .needsCalendarAccess(canAsk: authorization == .notDetermined)
        }
        let recording = DateInterval(start: start, duration: max(0, duration.isFinite ? duration : 0))
        do {
            let events = try await provider.eventsForRecording(in: RecordingMeetingMatching.searchInterval(for: recording))
            return .events(RecordingMeetingMatching.sorted(events, recording: recording))
        } catch {
            return .unavailable
        }
    }

    /// Asks macOS for calendar access for the meeting picker of a recording.
    func requestCalendarAccessForRecordings() async {
        guard premiumAccessProvider() else { return }
        let outcome = await requestCalendarMeetingCalendarAccess(using: eventProviderInstance())
        calendarAuthorization = outcome.authorization
        if outcome.authorization == .fullAccess { requestRefresh() }
    }

    func openNotificationSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.Notifications-Settings.extension")
    }

    func handleWake() {
        recorderOrDictationStateDidChange()
        requestRefresh()
    }

    func handleApplicationBecameActive() {
        recorderOrDictationStateDidChange()
        requestRefresh()
    }

    func shutdown() {
        cancellables.removeAll()
        initialized = false
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration += 1
        horizonRefreshTask?.cancel()
        horizonRefreshTask = nil
        eventChangesTask?.cancel()
        eventChangesTask = nil
        eventChangesSessionID = nil
        collectorTask?.cancel()
        collectorTask = nil
        collectorSessionID = nil
        collectorShouldBeRunning = false
        activityGeneration += 1
        cameraCollectorTask?.cancel()
        cameraCollectorTask = nil
        cameraCollectorSessionID = nil
        cameraCollectorShouldBeRunning = false
        cameraActivityGeneration += 1
        policyTimerTask?.cancel()
        policyTimerTask = nil
        recordingStartTask?.cancel()
        recordingStartTask = nil
        notificationTask?.cancel()
        notificationGeneration += 1
        notificationTask = nil
        calendarAccessRequestTask?.cancel()
        calendarAccessRequestTask = nil
        isCalendarAccessRequestInFlight = false
        calendarAccessRequestFailure = nil
        if let activeAutoStopWarningDigest, let notificationService {
            notificationService.removeAutoStopWarning(
                occurrenceDigest: activeAutoStopWarningDigest
            )
        }
        activeAutoStopWarningDigest = nil
        activeAutoStopWarningHandle = nil
        countdownModel.dismissAll()
        pendingStartCountdown = nil
        pendingStopCountdown = nil
        invalidatePendingRecordingStart()
        if let audioCollector {
            Task { await audioCollector.stopCollecting() }
        }
        self.audioCollector = nil
        if let cameraCollector {
            Task { await cameraCollector.stopCollecting() }
        }
        self.cameraCollector = nil
        eventProvider = nil
        browserResolver = nil
        latestActivitySnapshot = nil
        nativeCallEnds = NativeCallEndFilter()
        adHocMeetings = AdHocMeetingSessionTracker()
        calendarAutoStopTrackingActive = false
        currentOccurrences = []
        upcomingMeetings = []
        policy = CalendarMeetingAutomationPolicy()
        environmentObserverTokens.forEach(NotificationCenter.default.removeObserver)
        environmentObserverTokens.removeAll()
    }

    private func entitlementDidChange() {
        let access = premiumAccessProvider()
        guard access != hasPremiumAccess else {
            requestRefresh()
            return
        }
        invalidatePendingRecordingStart()
        if !access {
            calendarAutoStopTrackingActive = false
            dismissAutoStopWarning()
        }
        hasPremiumAccess = access
        applyPolicyConfiguration(now: nowProvider())
        requestRefresh()
    }

    private func persistStartMode(_ mode: CalendarMeetingStartMode) {
        startMode = mode
        defaults.set(mode.rawValue, forKey: UserDefaultsKeys.calendarMeetingStartMode)
    }

    private func requestRefresh() {
        horizonRefreshTask?.cancel()
        horizonRefreshTask = nil
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            await self?.performRefresh(generation: generation)
        }
    }

    private func performRefresh(generation: Int) async {
        let now = nowProvider()
        let access = premiumAccessProvider()
        if access != hasPremiumAccess {
            hasPremiumAccess = access
        }

        guard Self.shouldActivateOSServices(
            hasPremiumAccess: access,
            startMode: startMode
        ) else {
            let showsMenu = access && showsNextMeetingInMenu
            await deactivateLiveServices(removeReminders: true, keepsCalendar: showsMenu)
            guard generation == refreshGeneration else { return }
            currentOccurrences = []
            adHocMeetings = AdHocMeetingSessionTracker()
            isAutomationActive = false
            if showsMenu {
                await refreshCalendarForMenu(now: now, generation: generation)
                guard generation == refreshGeneration else { return }
            } else {
                calendars = []
                upcomingMeetings = []
            }
            applyPolicyConfiguration(now: now)
            return
        }

        let provider = eventProviderInstance()
        let authorization = await provider.authorizationStatus()
        guard generation == refreshGeneration else { return }
        calendarAuthorization = authorization
        if authorization == .fullAccess {
            do {
                let loadedCalendars = try await provider.calendars()
                guard generation == refreshGeneration else { return }
                calendars = loadedCalendars
                initializeCalendarSelectionIfNeeded(calendars: loadedCalendars)
                let interval = DateInterval(
                    start: now.addingTimeInterval(-24 * 60 * 60),
                    end: now.addingTimeInterval(7 * 24 * 60 * 60 + 5 * 60)
                )
                let loadedOccurrences = try await provider.occurrences(
                    in: interval,
                    calendarIDs: selectedCalendarIDs
                )
                guard generation == refreshGeneration else { return }
                currentOccurrences = loadedOccurrences
                await loadUpcomingMeetings(from: provider, now: now, generation: generation)
                guard generation == refreshGeneration else { return }
                isAutomationActive = true
                startEventChangeObservationIfNeeded(provider: provider)
            } catch {
                guard generation == refreshGeneration else { return }
                currentOccurrences = []
                upcomingMeetings = []
                isAutomationActive = detectAdHocMeetings
            }
        } else {
            currentOccurrences = []
            upcomingMeetings = []
            calendars = []
            isAutomationActive = detectAdHocMeetings
            eventChangesTask?.cancel()
            eventChangesTask = nil
            eventChangesSessionID = nil
            if !detectAdHocMeetings { invalidatePendingRecordingStart() }
        }

        if isAutomationActive {
            let notificationService = notificationServiceInstance()
            ensureNotificationRouterInstalled()
            await notificationService.refreshAuthorizationStatus()
            guard generation == refreshGeneration else { return }
            if notificationService.authorization == .notDetermined {
                notificationAuthorization = await notificationService
                    .configureAndRequestAuthorization()
            } else {
                notificationAuthorization = notificationService.authorization
            }
            guard generation == refreshGeneration else { return }
            scheduleRollingHorizonRefresh()
        }
        applyPolicyConfiguration(now: now)
    }

    /// Reads the calendar only for the menu, while automation is off.
    private func refreshCalendarForMenu(now: Date, generation: Int) async {
        let provider = eventProviderInstance()
        let authorization = await provider.authorizationStatus()
        guard generation == refreshGeneration else { return }
        calendarAuthorization = authorization
        guard authorization == .fullAccess, let loadedCalendars = try? await provider.calendars() else {
            guard generation == refreshGeneration else { return }
            calendars = []
            upcomingMeetings = []
            return
        }
        guard generation == refreshGeneration else { return }
        calendars = loadedCalendars
        initializeCalendarSelectionIfNeeded(calendars: loadedCalendars)
        await loadUpcomingMeetings(from: provider, now: now, generation: generation)
        guard generation == refreshGeneration else { return }
        startEventChangeObservationIfNeeded(provider: provider)
    }

    private func loadUpcomingMeetings(
        from provider: any CalendarMeetingEventProviding,
        now: Date,
        generation: Int
    ) async {
        var meetings: [UpcomingMeeting] = []
        if showsNextMeetingInMenu, let provider = provider as? any UpcomingMeetingProviding {
            meetings = (try? await provider.upcomingMeetings(
                in: MeetingAgenda.searchInterval(from: now),
                calendarIDs: selectedCalendarIDs
            )) ?? []
        }
        guard generation == refreshGeneration, meetings != upcomingMeetings else { return }
        upcomingMeetings = meetings
    }

    private func initializeCalendarSelectionIfNeeded(
        provider: any CalendarMeetingEventProviding
    ) async {
        guard !defaults.bool(
            forKey: UserDefaultsKeys.calendarMeetingCalendarSelectionInitialized
        ), let loadedCalendars = try? await provider.calendars() else {
            return
        }
        initializeCalendarSelectionIfNeeded(calendars: loadedCalendars)
    }

    private func initializeCalendarSelectionIfNeeded(
        calendars: [CalendarMeetingCalendar]
    ) {
        guard !defaults.bool(
            forKey: UserDefaultsKeys.calendarMeetingCalendarSelectionInitialized
        ) else {
            return
        }
        selectedCalendarIDs = Set(calendars.map(\.id))
        defaults.set(
            selectedCalendarIDs.sorted(),
            forKey: UserDefaultsKeys.calendarMeetingSelectedCalendarIDs
        )
        defaults.set(
            true,
            forKey: UserDefaultsKeys.calendarMeetingCalendarSelectionInitialized
        )
    }

    private var automationConfiguration: CalendarMeetingAutomationConfiguration {
        CalendarMeetingAutomationConfiguration(
            hasPremiumAccess: hasPremiumAccess,
            startMode: startMode,
            autoStopEnabled: autoStopEnabled && canEnableAutoStop,
            calendarAuthorization: calendarAuthorization,
            selectedCalendarIDs: selectedCalendarIDs,
            enabledProviders: enabledProviders,
            suppressedOccurrenceDigests: suppressedDigests,
            detectAdHocMeetings: detectAdHocMeetings,
            confirmSoloEvents: confirmSoloEvents,
            autoStopCountdown: autoStopCountdown
        )
    }

    private func applyPolicyConfiguration(now: Date) {
        let configuration = automationConfiguration
        if activeCalendarRecording != nil,
           (!configuration.isOperational || !configuration.autoStopEnabled) {
            calendarAutoStopTrackingActive = false
        }
        applyPolicy(.configure(configuration, occurrences: allOccurrences, now: now))
    }

    private func applyPolicy(_ event: CalendarMeetingAutomationEvent) {
        let effects = policy.reduce(event)
        for effect in effects {
            handle(effect)
        }
        scheduleNextPolicyTick()
    }

    private func handle(_ effect: CalendarMeetingAutomationEffect) {
        switch effect {
        case .replaceScheduledReminders(let reminders):
            guard notificationService != nil || isAutomationActive else { return }
            let service = notificationServiceInstance()
            let now = nowProvider()
            enqueueNotificationOperation {
                await service.replaceScheduledReminders(reminders, now: now)
            }

        case .retainDetectedNotifications(let digests):
            guard notificationService != nil || isAutomationActive else { return }
            let service = notificationServiceInstance()
            enqueueNotificationOperation {
                await service.retainDetectedNotifications(eligibleDigests: digests)
            }

        case .startActivityCollector:
            collectorShouldBeRunning = true
            startCollector()

        case .stopActivityCollector:
            collectorShouldBeRunning = false
            if activeCalendarRecording != nil {
                calendarAutoStopTrackingActive = false
            }
            Task { @MainActor [weak self] in await self?.stopCollector() }

        case .startCameraActivityCollector:
            cameraCollectorShouldBeRunning = true
            startCameraCollector()

        case .stopCameraActivityCollector:
            cameraCollectorShouldBeRunning = false
            Task { @MainActor [weak self] in await self?.stopCameraCollector() }

        case .publishDetectedMeeting(let occurrence):
            let service = notificationServiceInstance()
            let now = nowProvider()
            enqueueNotificationOperation {
                await service.publishDetectedMeeting(occurrence, now: now)
            }

        case .dismissStartNotifications(let digest):
            let service = notificationServiceInstance()
            // Run after pending publishes so a delayed add cannot restore the banner
            // after the user has accepted it and the in-app countdown takes over.
            enqueueNotificationOperation {
                await service.removeStartNotifications(occurrenceDigest: digest)
            }

        case .allowReminderRestoration(let digest):
            let service = notificationServiceInstance()
            enqueueNotificationOperation {
                service.allowReminderRestoration(occurrenceDigest: digest)
            }

        case .showStartCountdown(let occurrence, let deadline):
            pendingStartCountdown = (occurrence, deadline)
            guard showsMeetingIndicator else { break }
            presentStartCountdown(occurrence, deadline: deadline)

        case .dismissStartCountdown:
            pendingStartCountdown = nil
            countdownModel.dismissStart()

        case .dismissStopCountdown:
            dismissAutoStopWarning()

        case .startRecording(let occurrence, let identity):
            pendingStartCountdown = nil
            startRecording(occurrence: occurrence, identity: identity)

        case .persistSuppression(let digest):
            persistSuppression(digest)
            requestRefresh()

        case .showStopCountdown(let handle, let deadline):
            presentAutoStopWarning(handle: handle, deadline: deadline)

        case .stopRecording(let handle):
            do {
                try recorderViewModel.stopCalendarMeetingRecording(handle: handle)
            } catch {
                calendarAutoStopTrackingActive = false
                applyPolicy(.recordingStopped(handle, now: nowProvider()))
            }
        }
    }

    private func presentStartCountdown(_ occurrence: CalendarMeetingOccurrence, deadline: Date) {
        countdownModel.presentStart(
            title: occurrence.title,
            startedAt: nowProvider(),
            deadline: deadline
        ) { [weak self] in
            self?.applyPolicy(.userAction(
                .cancelStartCountdown(occurrence.occurrenceDigest),
                now: self?.nowProvider() ?? Date()
            ))
        }
    }

    private func presentAutoStopWarning(
        handle: CalendarMeetingRecordingHandle,
        deadline: Date
    ) {
        guard let activeCalendarRecording,
              activeCalendarRecording.handle == handle else {
            return
        }
        guard canEnableAutoStop else { return }
        pendingStopCountdown = (handle, deadline)
        // Hidden, the recording stops at the deadline without a warning.
        guard showsMeetingIndicator else { return }

        let digest = activeCalendarRecording.occurrenceDigest
        activeAutoStopWarningDigest = digest
        activeAutoStopWarningHandle = handle
        let startedAt = nowProvider()
        countdownModel.presentAutoStop(
            startedAt: startedAt,
            deadline: deadline
        ) { [weak self] in
            self?.continueRecordingAfterAutoStopWarning(
                handle: handle,
                occurrenceDigest: digest
            )
        }
        let service = notificationServiceInstance()
        ensureNotificationRouterInstalled()
        let now = startedAt
        let stopsInSeconds = max(1, Int(deadline.timeIntervalSince(startedAt).rounded()))
        enqueueNotificationOperation { [weak self] in
            let published = await service.publishAutoStopWarning(
                occurrenceDigest: digest,
                stopsInSeconds: stopsInSeconds,
                now: now
            )
            guard !Task.isCancelled else { return }
            guard let self else {
                if published {
                    service.removeAutoStopWarning(occurrenceDigest: digest)
                }
                return
            }
            self.notificationAuthorization = service.authorization
            guard self.activeAutoStopWarningDigest == digest,
                  self.activeAutoStopWarningHandle == handle else {
                if published {
                    service.removeAutoStopWarning(occurrenceDigest: digest)
                }
                return
            }
            // The indicator is the primary warning surface. A denied permission
            // or failed notification must not discard its countdown or veto action.
        }
    }

    private func dismissAutoStopWarning() {
        pendingStopCountdown = nil
        countdownModel.dismissAutoStop()
        guard let digest = activeAutoStopWarningDigest else {
            activeAutoStopWarningHandle = nil
            return
        }
        activeAutoStopWarningDigest = nil
        activeAutoStopWarningHandle = nil
        guard let notificationService else { return }
        enqueueNotificationOperation {
            notificationService.removeAutoStopWarning(occurrenceDigest: digest)
        }
    }

    private func continueRecordingAfterAutoStopWarning(
        handle: CalendarMeetingRecordingHandle,
        occurrenceDigest: String
    ) {
        guard let activeCalendarRecording,
              activeCalendarRecording.handle == handle,
              activeCalendarRecording.occurrenceDigest == occurrenceDigest,
              activeAutoStopWarningHandle == handle,
              activeAutoStopWarningDigest == occurrenceDigest else {
            return
        }
        calendarAutoStopTrackingActive = false
        applyPolicy(.userAction(
            .continueRecording(handle),
            now: nowProvider()
        ))
    }

    private func startRecording(
        occurrence: CalendarMeetingOccurrence,
        identity: CalendarMeetingCanonicalLink
    ) {
        guard recordingStartTask == nil else { return }
        recordingStartGeneration += 1
        let generation = recordingStartGeneration
        recordingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.recordingStartTask = nil }

            guard self.hasPremiumAccess,
                  self.startMode != .off,
                  (occurrence.isAdHoc ? self.detectAdHocMeetings : self.calendarAuthorization == .fullAccess),
                  self.allOccurrences.contains(where: {
                      $0.occurrenceDigest == occurrence.occurrenceDigest
                          && $0.isInsideJoinWindow(at: self.nowProvider())
                  }) else {
                self.applyPolicy(.recordingStartCancelled(
                    occurrenceDigest: occurrence.occurrenceDigest, now: self.nowProvider()
                ))
                return
            }
            guard self.policy.permitsStart(
                of: occurrence.occurrenceDigest,
                identity: identity,
                at: self.nowProvider()
            ) else {
                self.applyPolicy(.recordingStartCancelled(
                    occurrenceDigest: occurrence.occurrenceDigest, now: self.nowProvider()
                ))
                return
            }
            let readiness = self.currentRecorderReadiness()
            guard readiness == .idle else {
                self.applyPolicy(.recordingStartDeferred(
                    occurrenceDigest: occurrence.occurrenceDigest,
                    identity: identity,
                    readiness: readiness,
                    now: self.nowProvider()
                ))
                return
            }

            let preferredBaseName = CalendarMeetingRecordingFilename.preferredBaseName(
                title: occurrence.title,
                date: occurrence.startDate
            )
            do {
                let handle = try await self.recorderViewModel.startCalendarMeetingRecording(
                    preferredBaseName: preferredBaseName,
                    transcriptMetadata: occurrence.isAdHoc ? nil : occurrence.transcriptMetadata
                )
                guard generation == self.recordingStartGeneration,
                      self.hasPremiumAccess,
                      self.startMode != .off,
                      (occurrence.isAdHoc ? self.detectAdHocMeetings : self.calendarAuthorization == .fullAccess),
                      self.allOccurrences.contains(where: {
                          $0.occurrenceDigest == occurrence.occurrenceDigest
                              && $0.isInsideJoinWindow(at: self.nowProvider())
                      }) else {
                    try? self.recorderViewModel.stopCalendarMeetingRecording(handle: handle)
                    self.applyPolicy(.recordingStartCancelled(
                        occurrenceDigest: occurrence.occurrenceDigest, now: self.nowProvider()
                    ))
                    return
                }
                // A calendar refresh during the await can withdraw consent, e.g. when the
                // event became solo and was never armed. The user can still confirm it later.
                guard self.policy.permitsStart(
                    of: occurrence.occurrenceDigest,
                    identity: identity,
                    at: self.nowProvider()
                ) else {
                    try? self.recorderViewModel.stopCalendarMeetingRecording(handle: handle)
                    self.applyPolicy(.recordingStartCancelled(
                        occurrenceDigest: occurrence.occurrenceDigest, now: self.nowProvider()
                    ))
                    return
                }
                self.activeCalendarRecording = ActiveCalendarRecordingContext(
                    handle: handle,
                    occurrenceDigest: occurrence.occurrenceDigest,
                    identity: identity
                )
                let autoStopArmed = self.autoStopEnabled
                    && self.canEnableAutoStop
                    && self.hasPremiumAccess
                    && self.startMode != .off
                    && (occurrence.isAdHoc ? self.detectAdHocMeetings : self.calendarAuthorization == .fullAccess)
                self.calendarAutoStopTrackingActive = autoStopArmed
                self.applyPolicy(.recordingStarted(
                    handle: handle,
                    occurrenceDigest: occurrence.occurrenceDigest,
                    identity: identity,
                    autoStopArmed: autoStopArmed,
                    now: self.nowProvider()
                ))
            } catch {
                guard generation == self.recordingStartGeneration,
                      self.policy.permitsStart(
                          of: occurrence.occurrenceDigest,
                          identity: identity,
                          at: self.nowProvider()
                      ) else {
                    self.applyPolicy(.recordingStartCancelled(
                        occurrenceDigest: occurrence.occurrenceDigest, now: self.nowProvider()
                    ))
                    return
                }
                let readiness = self.currentRecorderReadiness()
                switch readiness {
                case .recorderBusy, .dictationBusy, .finalizing:
                    self.applyPolicy(.recordingStartDeferred(
                        occurrenceDigest: occurrence.occurrenceDigest,
                        identity: identity,
                        readiness: readiness,
                        now: self.nowProvider()
                    ))
                case .idle, .noAudioSource, .microphoneDenied:
                    self.applyPolicy(.recordingStartFailed(
                        occurrenceDigest: occurrence.occurrenceDigest,
                        failure: self.mapRecordingStartFailure(error)
                    ))
                }
            }
        }
    }

    private func mapRecordingStartFailure(_ error: Error) -> CalendarMeetingRecordingStartFailure {
        if let recorderError = error as? AudioRecorderService.RecorderError {
            switch recorderError {
            case .noSourceEnabled:
                return .noAudioSource
            case .microphonePermissionDenied:
                return .microphoneDenied
            default:
                return .captureFailed
            }
        }
        if let apiError = error as? AudioRecorderViewModel.RecorderAPIError,
           apiError == .noSourceEnabled {
            return .noAudioSource
        }
        return .captureFailed
    }

    private func recorderOrDictationStateDidChange() {
        if recordingStartTask != nil,
           (dictationViewModel.state != .idle || recorderViewModel.state == .finalizing) {
            invalidatePendingRecordingStart()
        }
        let readiness = currentRecorderReadiness()
        applyPolicy(.recorderReadiness(readiness, now: nowProvider()))

        if recorderViewModel.state != .recording,
           let activeCalendarRecording {
            self.activeCalendarRecording = nil
            calendarAutoStopTrackingActive = false
            adHocMeetings.recordingDidEnd(activeCalendarRecording.occurrenceDigest, now: nowProvider())
            applyPolicy(.recordingStopped(
                activeCalendarRecording.handle,
                now: nowProvider()
            ))
        }
    }

    private func currentRecorderReadiness() -> CalendarMeetingRecorderReadiness {
        guard dictationViewModel.state == .idle else { return .dictationBusy }
        guard recorderViewModel.retranscribingRecordingURL == nil,
              !recorderViewModel.isHistoryRetranscribing else { return .finalizing }
        switch recorderViewModel.state {
        case .recording: return .recorderBusy
        case .finalizing: return .finalizing
        case .idle: break
        }
        guard recorderViewModel.micEnabled || recorderViewModel.systemAudioEnabled else {
            return .noAudioSource
        }
        if recorderViewModel.micEnabled,
           AVAudioApplication.shared.recordPermission != .granted {
            return .microphoneDenied
        }
        return .idle
    }

    private func startCollector() {
        guard collectorTask == nil else { return }
        activityGeneration += 1
        let collector = audioCollectorInstance()
        let sessionID = UUID()
        collectorSessionID = sessionID
        collectorTask = Task { @MainActor [weak self] in
            let stream = await collector.startCollecting()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                await self.processActivitySnapshot(snapshot)
            }
            guard let self, self.collectorSessionID == sessionID else { return }
            self.collectorTask = nil
            self.collectorSessionID = nil
            self.collectorShouldBeRunning = false
            self.scheduleNextPolicyTick()
        }
    }

    private func stopCollector() async {
        activityGeneration += 1
        let generation = activityGeneration
        collectorTask?.cancel()
        collectorTask = nil
        collectorSessionID = nil
        let collectorToStop = audioCollector
        audioCollector = nil
        browserResolver = nil
        latestActivitySnapshot = nil
        nativeCallEnds = NativeCallEndFilter()
        if let collectorToStop {
            await collectorToStop.stopCollecting()
        }
        guard generation == activityGeneration else { return }
        applyPolicy(.activity([], now: nowProvider()))
        if collectorShouldBeRunning {
            startCollector()
        }
    }

    private func startCameraCollector() {
        guard cameraCollectorTask == nil else { return }
        cameraActivityGeneration += 1
        let collector = cameraCollectorInstance()
        let sessionID = UUID()
        cameraCollectorSessionID = sessionID
        cameraCollectorTask = Task { @MainActor [weak self] in
            let stream = await collector.startCollecting()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { break }
                self.processCameraActivitySnapshot(snapshot)
            }
            guard let self, self.cameraCollectorSessionID == sessionID else { return }
            self.cameraCollectorTask = nil
            self.cameraCollectorSessionID = nil
            self.cameraCollectorShouldBeRunning = false
            self.scheduleNextPolicyTick()
        }
    }

    private func stopCameraCollector() async {
        cameraActivityGeneration += 1
        let generation = cameraActivityGeneration
        cameraCollectorTask?.cancel()
        cameraCollectorTask = nil
        cameraCollectorSessionID = nil
        let collectorToStop = cameraCollector
        cameraCollector = nil
        if let collectorToStop {
            await collectorToStop.stopCollecting()
        }
        guard generation == cameraActivityGeneration else { return }
        applyPolicy(.cameraActivityUnavailable(now: nowProvider()))
        if cameraCollectorShouldBeRunning {
            startCameraCollector()
        }
    }

    private func processCameraActivitySnapshot(_ snapshot: MeetingCameraActivitySnapshot) {
        cameraActivityGeneration += 1
        guard snapshot.availability == .available else {
            applyPolicy(.cameraActivityUnavailable(now: snapshot.capturedAt))
            return
        }
        applyPolicy(.cameraActivity(
            isRunning: snapshot.isAnyCameraRunning,
            now: snapshot.capturedAt
        ))
    }

    private func processActivitySnapshot(_ snapshot: MeetingActivitySnapshot) async {
        guard collectorShouldBeRunning else { return }
        latestActivitySnapshot = snapshot
        activityGeneration += 1
        let generation = activityGeneration
        guard snapshot.availability == .available else {
            calendarAutoStopTrackingActive = false
            applyPolicy(.activityUnavailable(now: snapshot.capturedAt))
            return
        }

        var signals: [CalendarMeetingJoinSignal] = []
        var detectedActivities: [DetectedMeetingActivity] = []
        var unresolvedSources: Set<String> = []
        var activeBrowserResolutionFailed = false
        let activeProcesses = nativeCallEnds.activeProcesses(
            in: snapshot.processes,
            now: snapshot.capturedAt,
            provider: NativeMeetingAudioProcessRegistry.provider(for:)
        )
        let browserProcesses = Self.aggregatedBrowserProcesses(activeProcesses)
            .filter(Self.shouldResolveBrowserURL(for:))
        func sourceIDs(where matches: (MeetingAudioProcess) -> Bool) -> Set<String> {
            Set(
                activeProcesses.filter(matches)
                    .compactMap { nativeProvider(for: $0.bundleIdentifier) }
                    .map { "native:\($0.rawValue)" }
                    + browserProcesses.filter(matches).map { "browser:\($0.bundleIdentifier)" }
            )
        }
        let microphoneSources = sourceIDs(where: \.isRunningInput)
        adHocMeetings.observeSources(
            running: sourceIDs(where: { _ in true }),
            usingMicrophone: microphoneSources,
            now: snapshot.capturedAt
        )
        for process in activeProcesses {
            guard let provider = nativeProvider(for: process.bundleIdentifier) else { continue }
            appendNativeSignals(process: process, provider: provider, to: &signals)
            let sourceID = "native:\(provider.rawValue)"
            let matchesCalendar = hasCalendarMatch(provider: provider, link: nil, at: snapshot.capturedAt)
            if matchesCalendar { unresolvedSources.insert(sourceID) }
            // Shared FaceTime/telephony services are only trustworthy in the
            // context of a matching calendar event, not as ad-hoc call identity.
            if detectAdHocMeetings, enabledProviders.contains(provider),
               provider != .faceTime,
               !matchesCalendar {
                detectedActivities.append(DetectedMeetingActivity(
                    sourceID: sourceID,
                    link: CalendarMeetingCanonicalLink(provider: provider, identity: "native-call"),
                    isRunningInput: process.isRunningInput,
                    isRunningOutput: process.isRunningOutput
                ))
            }
        }

        for process in browserProcesses {
            let sourceID = "browser:\(process.bundleIdentifier)"
            let urls = await browserResolverInstance().meetingTabURLs(for: process.bundleIdentifier)
            guard generation == activityGeneration else { return }
            guard let urls else {
                if activeCalendarRecording != nil { activeBrowserResolutionFailed = true }
                unresolvedSources.insert(sourceID)
                continue
            }
            let links = Self.meetingLinks(in: urls)
            if links.count > 1 { unresolvedSources.insert(sourceID) }
            // CoreAudio identifies the browser, not the tab. Multiple meeting
            // identities cannot authorize a start. An existing recording can
            // retain its identity while that tab remains open in the background.
            let link: CalendarMeetingCanonicalLink
            if links.count == 1, let onlyLink = links.first {
                link = onlyLink
            } else if let active = activeCalendarRecording?.identity, links.contains(active) {
                link = active
            } else {
                continue
            }
            appendBrowserSignals(process: process, link: link, to: &signals)
            let matchesCalendar = hasCalendarMatch(provider: link.provider, link: link, at: snapshot.capturedAt)
            if matchesCalendar { unresolvedSources.insert(sourceID) }
            if detectAdHocMeetings, links.count == 1, enabledProviders.contains(link.provider),
               !matchesCalendar {
                detectedActivities.append(DetectedMeetingActivity(
                    sourceID: sourceID,
                    link: link,
                    isRunningInput: process.isRunningInput,
                    isRunningOutput: process.isRunningOutput
                ))
            }
        }
        guard generation == activityGeneration else { return }
        adHocMeetings.update(
            activities: detectedActivities,
            now: snapshot.capturedAt,
            activeRecordingDigest: activeCalendarRecording?.occurrenceDigest,
            microphoneSources: microphoneSources,
            unresolvedSources: unresolvedSources
        )
        for activity in detectedActivities {
            guard let occurrence = adHocMeetings.occurrence(for: activity) else { continue }
            appendUniqueSignal(CalendarMeetingJoinSignal(
                occurrenceDigest: occurrence.id,
                meetingIdentity: activity.link,
                quality: activity.sourceID.hasPrefix("browser:") ? .exactBrowserIdentity : .nativeProvider,
                isRunningInput: activity.isRunningInput,
                isRunningOutput: activity.isRunningOutput
            ), to: &signals)
        }
        let activeIdentitySignalPresent = activeCalendarRecording.map { active in
            signals.contains {
                $0.occurrenceDigest == active.occurrenceDigest
                    && $0.meetingIdentity == active.identity
                    && $0.countsForAutoStop
            }
        } ?? false
        if activeBrowserResolutionFailed && !activeIdentitySignalPresent {
            calendarAutoStopTrackingActive = false
            applyPolicy(.activityUnavailable(now: snapshot.capturedAt))
            return
        }
        applyPolicy(.activity(
            signals,
            detectedOccurrences: adHocMeetings.occurrences,
            now: snapshot.capturedAt
        ))
    }

    private func hasCalendarMatch(
        provider: MeetingProvider,
        link: CalendarMeetingCanonicalLink?,
        at now: Date
    ) -> Bool {
        currentOccurrences.contains { occurrence in
            selectedCalendarIDs.contains(occurrence.calendarID)
                && (occurrence.isInsideJoinWindow(at: now) || isJoinedEarly(occurrence, at: now))
                && (link.map(occurrence.meetingLinks.contains) ?? occurrence.providers.contains(provider))
        }
    }

    /// A call opened from the menu before the join window belongs to its event already,
    /// and is no call without one.
    private func isJoinedEarly(_ occurrence: CalendarMeetingOccurrence, at now: Date) -> Bool {
        digestsChosenInMenu.contains(occurrence.occurrenceDigest)
            && now < occurrence.startDate
            && occurrence.startDate.timeIntervalSince(now) <= 60 * 60
    }

    private func appendNativeSignals(
        process: MeetingAudioProcess,
        provider: MeetingProvider,
        to signals: inout [CalendarMeetingJoinSignal]
    ) {
        for occurrence in currentOccurrences {
            for link in occurrence.meetingLinks where link.provider == provider {
                appendUniqueSignal(
                    CalendarMeetingJoinSignal(
                        occurrenceDigest: occurrence.occurrenceDigest,
                        meetingIdentity: link,
                        quality: .nativeProvider,
                        isRunningInput: process.isRunningInput,
                        isRunningOutput: process.isRunningOutput
                    ),
                    to: &signals
                )
            }
        }
        if let activeCalendarRecording,
           let identity = activeCalendarRecording.identity,
           identity.provider == provider {
            appendUniqueSignal(
                CalendarMeetingJoinSignal(
                    occurrenceDigest: activeCalendarRecording.occurrenceDigest,
                    meetingIdentity: identity,
                    quality: .nativeProvider,
                    isRunningInput: process.isRunningInput,
                    isRunningOutput: process.isRunningOutput
                ),
                to: &signals
            )
        }
    }

    private func appendBrowserSignals(
        process: MeetingAudioProcess,
        link: CalendarMeetingCanonicalLink,
        to signals: inout [CalendarMeetingJoinSignal]
    ) {
        for occurrence in currentOccurrences where occurrence.meetingLinks.contains(link) {
            appendUniqueSignal(
                CalendarMeetingJoinSignal(
                    occurrenceDigest: occurrence.occurrenceDigest,
                    meetingIdentity: link,
                    quality: .exactBrowserIdentity,
                    isRunningInput: process.isRunningInput,
                    isRunningOutput: process.isRunningOutput
                ),
                to: &signals
            )
        }
        if let activeCalendarRecording,
           activeCalendarRecording.identity == link {
            appendUniqueSignal(
                CalendarMeetingJoinSignal(
                    occurrenceDigest: activeCalendarRecording.occurrenceDigest,
                    meetingIdentity: link,
                    quality: .exactBrowserIdentity,
                    isRunningInput: process.isRunningInput,
                    isRunningOutput: process.isRunningOutput
                ),
                to: &signals
            )
        }
    }

    private func appendUniqueSignal(
        _ signal: CalendarMeetingJoinSignal,
        to signals: inout [CalendarMeetingJoinSignal]
    ) {
        if !signals.contains(signal) {
            signals.append(signal)
        }
    }

    private func nativeProvider(for bundleIdentifier: String) -> MeetingProvider? {
        NativeMeetingAudioProcessRegistry.provider(for: bundleIdentifier)
    }

    private func scheduleNextPolicyTick() {
        policyTimerTask?.cancel()
        policyTimerTask = nil
        guard hasPremiumAccess,
              startMode != .off,
              (calendarAuthorization == .fullAccess || detectAdHocMeetings) else {
            return
        }

        let now = nowProvider()
        let delay: TimeInterval?
        if activeCalendarRecording != nil {
            guard calendarAutoStopTrackingActive else { return }
            delay = 1
        } else if collectorTask != nil || cameraCollectorTask != nil {
            delay = 1
        } else {
            delay = currentOccurrences
                .map { $0.startDate.addingTimeInterval(-10 * 60) }
                .filter { $0 > now }
                .map { $0.timeIntervalSince(now) }
                .min()
        }
        guard let delay else { return }
        let nanoseconds = UInt64(max(0.1, delay) * 1_000_000_000)
        policyTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self else { return }
            self.policyTimerTask = nil
            await self.advancePolicyTime()
        }
    }

    private func advancePolicyTime() async {
        // CoreAudio deduplicates unchanged process snapshots. Refresh tab
        // identity independently so switching/closing a tab is still observed.
        if let snapshot = latestActivitySnapshot {
            await processActivitySnapshot(MeetingActivitySnapshot(
                capturedAt: nowProvider(),
                availability: snapshot.availability,
                processes: snapshot.processes
            ))
        }
        guard !Task.isCancelled else { return }
        applyPolicy(.timeAdvanced(nowProvider()))
    }

    private func persistSuppression(_ digest: String) {
        let existing = defaults.stringArray(
            forKey: UserDefaultsKeys.calendarMeetingSuppressedOccurrenceDigests
        ) ?? []
        let digests = CalendarMeetingSuppressionList.appending(digest, to: existing)
        defaults.set(
            digests,
            forKey: UserDefaultsKeys.calendarMeetingSuppressedOccurrenceDigests
        )
    }

    private var suppressedDigests: Set<String> {
        Set(defaults.stringArray(
            forKey: UserDefaultsKeys.calendarMeetingSuppressedOccurrenceDigests
        ) ?? [])
    }

    private func ensureNotificationRouterInstalled() {
        guard !notificationRouterInstalled else { return }
        let service = notificationServiceInstance()
        service.installRouter { [weak self] response in
            self?.handleNotificationResponse(response)
        }
        notificationRouterInstalled = true
    }

    private func handleNotificationResponse(_ response: CalendarMeetingNotificationResponse) {
        switch response {
        case .openRecorder:
            SettingsNavigationCoordinator.shared.recorderPart = .recorder
            SettingsNavigationCoordinator.shared.navigate(to: .recorder)
            ManagedAppWindowOpener.shared.open(id: "settings")
        case .continueRecording(let digest):
            guard let activeCalendarRecording,
                  activeCalendarRecording.occurrenceDigest == digest,
                  activeAutoStopWarningDigest == digest,
                  activeAutoStopWarningHandle == activeCalendarRecording.handle else {
                return
            }
            continueRecordingAfterAutoStopWarning(
                handle: activeCalendarRecording.handle,
                occurrenceDigest: digest
            )
        case .armStart, .suppress:
            applyNotificationAction(response)
        }
    }

    private func applyNotificationAction(
        _ response: CalendarMeetingNotificationResponse,
        afterNotice: Bool = false
    ) {
        switch response {
        case .openRecorder, .continueRecording:
            break
        case .armStart(let digest), .suppress(let digest):
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshAndWaitForCurrentGeneration()
                guard let occurrence = self.allOccurrences.first(where: {
                    $0.occurrenceDigest == digest
                        && $0.isInsideJoinWindow(at: self.nowProvider())
                }) else {
                    return
                }
                guard let action = Self.automationUserAction(for: response) else {
                    return
                }
                // The user starts a recording that automation only reminds of, also in
                // automatic mode. The others are automation's and never wait.
                if case .armStart = response, !afterNotice,
                   !self.recordingNotices.isConfirmed(.recording),
                   self.automationConfiguration.startMode(for: occurrence) == .reminder {
                    self.recordingNotices.request(.record) { [weak self] in
                        self?.applyNotificationAction(response, afterNotice: true)
                    }
                    return
                }
                self.applyPolicy(.userAction(action, now: self.nowProvider()))
            }
        }
    }

    private func startEventChangeObservationIfNeeded(
        provider: any CalendarMeetingEventProviding
    ) {
        guard eventChangesTask == nil else { return }
        let sessionID = UUID()
        eventChangesSessionID = sessionID
        eventChangesTask = Task { @MainActor [weak self] in
            let stream = await provider.changes()
            for await _ in stream {
                guard !Task.isCancelled,
                      let self,
                      self.eventChangesSessionID == sessionID else { break }
                self.requestRefresh()
            }
            guard let self, self.eventChangesSessionID == sessionID else { return }
            self.eventChangesTask = nil
            self.eventChangesSessionID = nil
        }
    }

    private func refreshAndWaitForCurrentGeneration() async {
        requestRefresh()
        while true {
            let generation = refreshGeneration
            let task = refreshTask
            await task?.value
            guard generation != refreshGeneration else { return }
        }
    }

    private func observeEnvironmentChanges() {
        let names: [Notification.Name] = [
            .NSSystemTimeZoneDidChange,
            .NSSystemClockDidChange,
            // The menu looks ahead to the end of tomorrow.
            .NSCalendarDayChanged
        ]
        environmentObserverTokens = names.map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor in self?.requestRefresh() }
            }
        }
    }

    /// - Parameter keepsCalendar: Keeps reading the calendar for the menu. A new event
    ///   store with every refresh would report changes that ask for the next refresh.
    private func deactivateLiveServices(removeReminders: Bool, keepsCalendar: Bool = false) async {
        horizonRefreshTask?.cancel()
        horizonRefreshTask = nil
        if !keepsCalendar {
            eventChangesTask?.cancel()
            eventChangesTask = nil
            eventChangesSessionID = nil
            eventProvider = nil
        }
        browserResolver = nil
        collectorShouldBeRunning = false
        cameraCollectorShouldBeRunning = false
        await stopCollector()
        await stopCameraCollector()
        countdownModel.dismissAll()
        pendingStartCountdown = nil
        pendingStopCountdown = nil
        let pendingNotificationTask = notificationTask
        notificationGeneration += 1
        pendingNotificationTask?.cancel()
        await pendingNotificationTask?.value
        notificationTask = nil
        if let activeAutoStopWarningDigest, let notificationService {
            notificationService.removeAutoStopWarning(
                occurrenceDigest: activeAutoStopWarningDigest
            )
            self.activeAutoStopWarningDigest = nil
        }
        activeAutoStopWarningHandle = nil
        if removeReminders, let notificationService {
            await notificationService.removeScheduledMeetingRequests()
        }
    }

    private func eventProviderInstance() -> any CalendarMeetingEventProviding {
        if let eventProvider { return eventProvider }
        let provider = eventProviderFactory()
        eventProvider = provider
        return provider
    }

    private func audioCollectorInstance() -> any MeetingAudioActivityCollecting {
        if let audioCollector { return audioCollector }
        let collector = audioCollectorFactory()
        audioCollector = collector
        return collector
    }

    private func cameraCollectorInstance() -> any MeetingCameraActivityCollecting {
        if let cameraCollector { return cameraCollector }
        let collector = cameraCollectorFactory()
        cameraCollector = collector
        return collector
    }

    private func browserResolverInstance() -> any BrowserURLResolving {
        if let browserResolver { return browserResolver }
        let resolver = browserResolverFactory()
        browserResolver = resolver
        return resolver
    }

    private func notificationServiceInstance() -> any CalendarMeetingNotifying {
        if let notificationService { return notificationService }
        let service = notificationServiceFactory()
        notificationService = service
        return service
    }

    private func openSystemSettings(_ value: String) {
        guard let url = URL(string: value) else { return }
        NSWorkspace.shared.open(url)
    }

    private func enqueueNotificationOperation(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        let previousTask = notificationTask
        let generation = notificationGeneration
        notificationTask = Task { @MainActor [weak self] in
            await previousTask?.value
            // Reconciliation, publication, and cleanup are ordered operations, not
            // substitutes for one another. Only shutdown/deactivation invalidates them.
            guard !Task.isCancelled, self?.notificationGeneration == generation else { return }
            await operation()
        }
    }

    private func scheduleRollingHorizonRefresh() {
        horizonRefreshTask?.cancel()
        horizonRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(24 * 60 * 60))
            guard !Task.isCancelled, let self else { return }
            self.requestRefresh()
        }
    }

    private func invalidatePendingRecordingStart() {
        recordingStartGeneration += 1
    }
}
