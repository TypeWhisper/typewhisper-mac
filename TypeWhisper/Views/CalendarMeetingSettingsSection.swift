import SwiftUI

@MainActor
struct CalendarMeetingSettingsSection: View {
    @ObservedObject var controller: CalendarMeetingAutomationController
    @ObservedObject private var recorderViewModel: AudioRecorderViewModel

    init(
        controller: CalendarMeetingAutomationController,
        recorderViewModel: AudioRecorderViewModel = .shared
    ) {
        self.controller = controller
        self.recorderViewModel = recorderViewModel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PremiumSettingsDetailHeader(
                icon: "calendar.badge.clock",
                accent: .blue,
                title: String(localized: "calendarMeeting.settings.title"),
                description: String(localized: "calendarMeeting.settings.description"),
                status: statusText,
                statusColor: statusColor
            )

            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "calendarMeeting.settings.recordingStart"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    Picker(
                        String(localized: "calendarMeeting.settings.startMode"),
                        selection: startModeBinding
                    ) {
                        Text(String(localized: "calendarMeeting.mode.off"))
                            .tag(CalendarMeetingStartMode.off)
                        Text(String(localized: "calendarMeeting.mode.reminder"))
                            .tag(CalendarMeetingStartMode.reminder)
                        Text(String(localized: "calendarMeeting.mode.automatic"))
                            .tag(CalendarMeetingStartMode.automatic)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("calendarMeeting.startMode")

                    Text(String(localized: "calendarMeeting.settings.startModeHelp"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if controller.startMode != .off {
                        Divider()

                        Toggle(
                            String(localized: "calendarMeeting.settings.showIndicator"),
                            isOn: Binding(
                                get: { controller.showsMeetingIndicator },
                                set: { controller.setShowsMeetingIndicator($0) }
                            )
                        )
                        .toggleStyle(.switch)
                        .accessibilityIdentifier("calendarMeeting.showIndicator")

                        Text(String(localized: "calendarMeeting.settings.showIndicatorHelp"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if controller.startMode == .automatic {
                AutomaticRecordingNoticeCard(notices: controller.recordingNotices)
            }

            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "calendarMeeting.settings.menuBar"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    Toggle(
                        String(localized: "calendarMeeting.settings.showInMenu"),
                        isOn: Binding(
                            get: { controller.showsNextMeetingInMenu },
                            set: { controller.setShowsNextMeetingInMenu($0) }
                        )
                    )
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("calendarMeeting.showInMenu")

                    Text(String(localized: "calendarMeeting.settings.showInMenuHelp"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(localized: "recorder.transcription"))
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)

                    Toggle(
                        String(localized: "recorder.createTranscriptAfterRecording"),
                        isOn: $recorderViewModel.transcriptionEnabled
                    )
                    .toggleStyle(.switch)
                    .disabled(recorderViewModel.state != .idle)
                    .accessibilityIdentifier("calendarMeeting.transcriptionEnabled")

                    Text(String(localized: "calendarMeeting.settings.transcriptionHelp"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if recorderViewModel.transcriptionEnabled {
                        Divider()

                        LabeledContent(String(localized: "recorder.effectiveEngine")) {
                            Text(
                                recorderViewModel.activeEngineName
                                    ?? String(localized: "recorder.noEngineSelected")
                            )
                        }

                        LabeledContent(String(localized: "recorder.effectiveModel")) {
                            Text(
                                recorderViewModel.activeModelName
                                    ?? String(localized: "watchFolder.model.default")
                            )
                        }

                        Button(String(localized: "calendarMeeting.settings.configureTranscription")) {
                            SettingsNavigationCoordinator.shared.navigate(to: .recorder)
                            ManagedAppWindowOpener.shared.open(id: "settings")
                        }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("calendarMeeting.configureTranscription")
                    }
                }
            }

            if controller.startMode != .off {
                SettingsCard {
                    VStack(alignment: .leading, spacing: 9) {
                        Toggle(
                            String(localized: "calendarMeeting.settings.detectAdHoc"),
                            isOn: Binding(
                                get: { controller.detectAdHocMeetings },
                                set: { controller.setDetectAdHocMeetings($0) }
                            )
                        )
                        .toggleStyle(.switch)
                        .accessibilityIdentifier("calendarMeeting.detectAdHoc")
                        Text(String(localized: "calendarMeeting.settings.detectAdHocHelp"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if controller.startMode != .off || controller.showsNextMeetingInMenu {
                SettingsCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(String(localized: "calendarMeeting.settings.permissions"))
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        permissionStatus
                    }
                }

                if controller.calendarAuthorization == .fullAccess {
                    SettingsCard {
                        calendarSelection
                    }
                }
            }

            if controller.startMode != .off {
                SettingsCard {
                    providerSelection
                }

                if controller.calendarAuthorization == .fullAccess || controller.detectAdHocMeetings {
                    SettingsCard {
                        VStack(alignment: .leading, spacing: 9) {
                            Text(String(localized: "calendarMeeting.settings.stopping"))
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)

                            Toggle(
                                String(localized: "calendarMeeting.settings.autoStop"),
                                isOn: Binding(
                                    get: { controller.autoStopEnabled },
                                    set: { isEnabled in
                                        controller.setAutoStopEnabled(isEnabled)
                                    }
                                )
                            )
                            .toggleStyle(.switch)
                            .disabled(!controller.canEnableAutoStop)
                            .accessibilityIdentifier("calendarMeeting.autoStop")

                            Picker(
                                String(localized: "calendarMeeting.settings.autoStopCountdown"),
                                selection: Binding(
                                    get: { controller.autoStopCountdown },
                                    set: { controller.setAutoStopCountdown($0) }
                                )
                            ) {
                                ForEach(CalendarMeetingAutomationConfiguration.autoStopCountdownChoices, id: \.self) { seconds in
                                    Text(String.localizedStringWithFormat(
                                        String(localized: "calendarMeeting.settings.autoStopCountdown.seconds"),
                                        Int(seconds)
                                    ))
                                    .tag(seconds)
                                }
                            }
                            .disabled(!controller.autoStopEnabled || !controller.canEnableAutoStop)
                            .accessibilityIdentifier("calendarMeeting.autoStopCountdown")

                            Text(String(localized: "calendarMeeting.settings.autoStopHelp"))
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if controller.detectAdHocMeetings {
                                Text(String(localized: "calendarMeeting.settings.adHocAutoStopHelp"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            if controller.notificationAuthorization != .authorized {
                                Text(String(localized: "calendarMeeting.settings.autoStopNotificationsOptional"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            if controller.notificationAuthorization == .denied {
                                Button(String(localized: "calendarMeeting.settings.openNotificationSettings")) {
                                    controller.openNotificationSettings()
                                }
                                .accessibilityIdentifier(
                                    "calendarMeeting.autoStop.notificationSettings"
                                )
                            }
                        }
                    }
                }
            }

            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        String(localized: "calendarMeeting.settings.howItWorks"),
                        systemImage: "waveform.badge.magnifyingglass"
                    )
                    .font(.callout)

                    Label(
                        String(localized: "calendarMeeting.settings.privacy"),
                        systemImage: "hand.raised.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .alert(
            String(localized: "calendarMeeting.permission.requestFailedTitle"),
            isPresented: Binding(
                get: { controller.calendarAccessRequestFailure != nil },
                set: { isPresented in
                    if !isPresented {
                        controller.dismissCalendarAccessRequestFailure()
                    }
                }
            )
        ) {
            Button(String(localized: "OK"), role: .cancel) {
                controller.dismissCalendarAccessRequestFailure()
            }
        } message: {
            Text(String(localized: "calendarMeeting.permission.requestFailedMessage"))
        }
    }

    private var startModeBinding: Binding<CalendarMeetingStartMode> {
        Binding(
            get: { controller.startMode },
            set: { startMode in
                controller.chooseStartMode(startMode)
            }
        )
    }

    @ViewBuilder
    private var permissionStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(
                    calendarStatusText,
                    systemImage: controller.calendarAuthorization == .fullAccess
                        ? "checkmark.circle.fill"
                        : "exclamationmark.triangle.fill"
                )
                .foregroundStyle(
                    controller.calendarAuthorization == .fullAccess ? .green : .orange
                )
                Spacer()
                switch controller.calendarAuthorization.permissionAction {
                case .requestAccess:
                    if controller.isCalendarAccessRequestInFlight {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(String(localized: "calendarMeeting.settings.requestingCalendarAccess"))
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier(
                            "calendarMeeting.permission.calendarRequestProgress"
                        )
                    } else {
                        Button(String(localized: "calendarMeeting.settings.requestCalendarAccess")) {
                            controller.requestCalendarAccess()
                        }
                        .accessibilityIdentifier("calendarMeeting.permission.calendarRequest")
                    }
                case .openSystemSettings:
                    Button(String(localized: "calendarMeeting.settings.openCalendarSettings")) {
                        controller.openCalendarPrivacySettings()
                    }
                    .accessibilityIdentifier("calendarMeeting.permission.calendarSettings")
                case .unavailable, .none:
                    EmptyView()
                }
            }

            if controller.calendarAuthorization == .restricted {
                Text(String(localized: "calendarMeeting.permission.calendarRestrictedHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if controller.startMode != .off {
                Divider()

                HStack {
                    Label(notificationStatusText, systemImage: "bell")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if controller.notificationAuthorization == .denied {
                        Button(String(localized: "calendarMeeting.settings.openNotificationSettings")) {
                            controller.openNotificationSettings()
                        }
                        .accessibilityIdentifier("calendarMeeting.permission.notificationSettings")
                    }
                }

                Text(String(localized: "calendarMeeting.settings.notificationHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var calendarSelection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "calendarMeeting.settings.calendars"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            Text(String(localized: "calendarMeeting.settings.calendarsHelp"))
                .font(.caption)
                .foregroundStyle(.secondary)

            if controller.calendars.isEmpty {
                Text(String(localized: "calendarMeeting.settings.noCalendars"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(controller.calendars) { calendar in
                    Toggle(isOn: Binding(
                        get: { controller.selectedCalendarIDs.contains(calendar.id) },
                        set: { controller.setCalendar(calendar.id, enabled: $0) }
                    )) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(calendar.title)
                            Text(calendar.sourceTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("calendarMeeting.calendar.\(calendar.id)")
                }
            }

            if controller.startMode == .automatic {
                Divider()

                Toggle(
                    String(localized: "calendarMeeting.settings.confirmSoloEvents"),
                    isOn: Binding(
                        get: { controller.confirmSoloEvents },
                        set: { controller.setConfirmSoloEvents($0) }
                    )
                )
                .toggleStyle(.switch)
                .accessibilityIdentifier("calendarMeeting.confirmSoloEvents")

                Text(String(localized: "calendarMeeting.settings.confirmSoloEventsHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var providerSelection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "calendarMeeting.settings.providers"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            Text(String(localized: "calendarMeeting.settings.providersHelp"))
                .font(.caption)
                .foregroundStyle(.secondary)

            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible())],
                alignment: .leading,
                spacing: 8
            ) {
                ForEach(MeetingProvider.allCases) { provider in
                    Toggle(
                        provider.displayName,
                        isOn: Binding(
                            get: { controller.enabledProviders.contains(provider) },
                            set: { controller.setProvider(provider, enabled: $0) }
                        )
                    )
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("calendarMeeting.provider.\(provider.rawValue)")
                }
            }
        }
    }

    private var statusText: String {
        if controller.startMode == .off {
            return String(localized: "calendarMeeting.status.off")
        }
        if controller.calendarAuthorization != .fullAccess, !controller.detectAdHocMeetings {
            return String(localized: "calendarMeeting.status.permissionRequired")
        }
        return controller.startMode == .automatic
            ? String(localized: "calendarMeeting.status.automatic")
            : String(localized: "calendarMeeting.status.reminder")
    }

    private var statusColor: Color {
        if controller.startMode != .off,
           controller.calendarAuthorization != .fullAccess, !controller.detectAdHocMeetings {
            return .orange
        }
        switch controller.startMode {
        case .off:
            return .secondary
        case .reminder:
            return .blue
        case .automatic:
            return .green
        }
    }

    private var calendarStatusText: String {
        switch controller.calendarAuthorization {
        case .fullAccess:
            String(localized: "calendarMeeting.permission.calendarGranted")
        case .notDetermined:
            String(localized: "calendarMeeting.permission.calendarNotDetermined")
        case .restricted:
            String(localized: "calendarMeeting.permission.calendarRestricted")
        case .denied, .writeOnly, .unknown:
            String(localized: "calendarMeeting.permission.calendarDenied")
        }
    }

    private var notificationStatusText: String {
        switch controller.notificationAuthorization {
        case .authorized:
            String(localized: "calendarMeeting.permission.notificationsGranted")
        case .notDetermined:
            String(localized: "calendarMeeting.permission.notificationsNotDetermined")
        case .denied, .provisional, .ephemeral, .unknown:
            String(localized: "calendarMeeting.permission.notificationsDenied")
        }
    }
}
