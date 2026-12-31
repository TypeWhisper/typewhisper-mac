import AppKit
import SwiftUI

enum PremiumSettingsDestination: String, CaseIterable, Hashable, Sendable {
    case access
    case calendarMeeting
    case correctionLearning
    case cloudSync
    case speakerWorkspace
    case pairedDevices
}

@MainActor
protocol PremiumSettingsWindowPresenting: AnyObject {
    func present(_ destination: PremiumSettingsDestination)
    func closeAll()
}

@MainActor
struct PremiumSettingsWindowDefinition {
    let title: String
    let preferredSize: CGSize
    let minimumSize: CGSize
    let accessibilityIdentifier: String
    let content: AnyView
    var onClose: (@MainActor () -> Void)? = nil
}

@MainActor
struct PremiumSettingsWindowFactories {
    typealias Factory = @MainActor () -> PremiumSettingsWindowDefinition

    let access: Factory
    let calendarMeeting: Factory
    let correctionLearning: Factory
    let cloudSync: Factory
    let speakerWorkspace: Factory
    let pairedDevices: Factory

    func makeDefinition(
        for destination: PremiumSettingsDestination
    ) -> PremiumSettingsWindowDefinition {
        switch destination {
        case .access:
            access()
        case .calendarMeeting:
            calendarMeeting()
        case .correctionLearning:
            correctionLearning()
        case .cloudSync:
            cloudSync()
        case .speakerWorkspace:
            speakerWorkspace()
        case .pairedDevices:
            pairedDevices()
        }
    }

    static var live: Self {
        Self(
            access: {
                PremiumSettingsWindowDefinition(
                    title: String(localized: "premium.window.access.title"),
                    preferredSize: CGSize(width: 560, height: 500),
                    minimumSize: CGSize(width: 500, height: 420),
                    accessibilityIdentifier: "premium.window.access",
                    content: AnyView(
                        PremiumAccessSettingsView(
                            licenseService: .shared,
                            premiumAccount: ServiceContainer.shared.premiumAccountService,
                            settingsNavigation: .shared
                        )
                    )
                )
            },
            calendarMeeting: {
                PremiumSettingsWindowDefinition(
                    title: String(localized: "premium.window.calendar.title"),
                    preferredSize: CGSize(width: 640, height: 700),
                    minimumSize: CGSize(width: 560, height: 520),
                    accessibilityIdentifier: "premium.window.calendar",
                    content: AnyView(
                        PremiumCalendarMeetingSettingsWindow(
                            licenseService: .shared,
                            premiumAccount: ServiceContainer.shared.premiumAccountService,
                            controllerFactory: {
                                ServiceContainer.shared.calendarMeetingAutomationController
                            },
                            onManageAccess: {
                                PremiumSettingsWindowManager.shared.present(.access)
                            }
                        )
                    )
                )
            },
            correctionLearning: {
                PremiumSettingsWindowDefinition(
                    title: String(localized: "premium.window.learning.title"),
                    preferredSize: CGSize(width: 580, height: 560),
                    minimumSize: CGSize(width: 520, height: 460),
                    accessibilityIdentifier: "premium.window.learning",
                    content: AnyView(
                        PremiumCorrectionLearningSettingsView(
                            licenseService: .shared,
                            premiumAccount: ServiceContainer.shared.premiumAccountService,
                            correctionLearningService: ServiceContainer.shared.targetAppCorrectionLearningService,
                            onManageAccess: {
                                PremiumSettingsWindowManager.shared.present(.access)
                            }
                        )
                    )
                )
            },
            cloudSync: {
                PremiumSettingsWindowDefinition(
                    title: String(localized: "premium.window.sync.title"),
                    preferredSize: CGSize(width: 640, height: 600),
                    minimumSize: CGSize(width: 560, height: 500),
                    accessibilityIdentifier: "premium.window.sync",
                    content: AnyView(
                        PremiumCloudSyncSettingsWindow(
                            licenseService: .shared,
                            premiumAccount: ServiceContainer.shared.premiumAccountService,
                            syncController: ServiceContainer.shared.cloudFolderSyncController,
                            onManageAccess: {
                                PremiumSettingsWindowManager.shared.present(.access)
                            }
                        )
                    )
                )
            },
            speakerWorkspace: {
                PremiumSettingsWindowDefinition(
                    title: String(localized: "premium.window.speakers.title"),
                    preferredSize: CGSize(width: 580, height: 520),
                    minimumSize: CGSize(width: 520, height: 420),
                    accessibilityIdentifier: "premium.window.speakers",
                    content: AnyView(
                        PremiumSpeakerSettingsWindow(
                            licenseService: .shared,
                            premiumAccount: ServiceContainer.shared.premiumAccountService,
                            coordinator: ServiceContainer.shared.speakerTranscriptCoordinator,
                            onManageAccess: {
                                PremiumSettingsWindowManager.shared.present(.access)
                            }
                        )
                    )
                )
            },
            pairedDevices: {
                PremiumSettingsWindowDefinition(
                    title: PairedDevicesPremiumCopy.title,
                    preferredSize: CGSize(width: 600, height: 620),
                    minimumSize: CGSize(width: 520, height: 460),
                    accessibilityIdentifier: "premium.window.pairedDevices",
                    content: AnyView(
                        PremiumPairedDevicesSettingsWindow(
                            licenseService: .shared,
                            premiumAccount: ServiceContainer.shared.premiumAccountService,
                            onManageAccess: {
                                PremiumSettingsWindowManager.shared.present(.access)
                            }
                        )
                    ),
                    // The window is kept after closing, so its view does not
                    // disappear; an open pairing must not outlive it.
                    onClose: {
                        ServiceContainer.shared.remoteLinkViewModel.endPairing()
                    }
                )
            }
        )
    }
}

@MainActor
final class PremiumSettingsWindowManager: PremiumSettingsWindowPresenting {
    typealias WindowFactory = @MainActor (NSRect, NSWindow.StyleMask) -> NSWindow

    static let shared = PremiumSettingsWindowManager(factories: .live)

    private let factories: PremiumSettingsWindowFactories
    private let windowFactory: WindowFactory
    private let activationHandler: @MainActor () -> Void
    private var windows: [PremiumSettingsDestination: NSWindow] = [:]
    private var delegates: [PremiumSettingsDestination: PremiumSettingsWindowDelegate] = [:]

    init(
        factories: PremiumSettingsWindowFactories,
        windowFactory: @escaping WindowFactory = { contentRect, styleMask in
            NSWindow(
                contentRect: contentRect,
                styleMask: styleMask,
                backing: .buffered,
                defer: false
            )
        },
        activationHandler: @escaping @MainActor () -> Void = {
            NSApp.activate(ignoringOtherApps: true)
        }
    ) {
        self.factories = factories
        self.windowFactory = windowFactory
        self.activationHandler = activationHandler
    }

    func present(_ destination: PremiumSettingsDestination) {
        if let window = windows[destination] {
            window.makeKeyAndOrderFront(nil)
            activationHandler()
            return
        }

        let definition = factories.makeDefinition(for: destination)
        let contentRect = NSRect(origin: .zero, size: definition.preferredSize)
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let window = windowFactory(contentRect, styleMask)
        let hostingView = NSHostingView(
            rootView: PremiumSettingsWindowContent(
                accessibilityIdentifier: definition.accessibilityIdentifier,
                content: definition.content
            )
        )
        hostingView.sizingOptions = []

        window.title = definition.title
        window.identifier = NSUserInterfaceItemIdentifier(definition.accessibilityIdentifier)
        window.contentMinSize = definition.minimumSize
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentView = hostingView

        let autosaveName = "premium-settings.\(destination.rawValue)"
        if !window.setFrameUsingName(autosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(autosaveName)

        let delegate = PremiumSettingsWindowDelegate(destination: destination) { [weak self] destination in
            definition.onClose?()
            self?.windows[destination] = nil
            self?.delegates[destination] = nil
        }
        delegates[destination] = delegate
        windows[destination] = window
        window.delegate = delegate
        window.makeKeyAndOrderFront(nil)
        activationHandler()
    }

    func closeAll() {
        let openWindows = Array(windows.values)
        for window in openWindows {
            window.close()
        }
        windows.removeAll()
        delegates.removeAll()
    }

    func managedWindow(
        for destination: PremiumSettingsDestination
    ) -> NSWindow? {
        windows[destination]
    }
}

private struct PremiumSettingsWindowContent: View {
    let accessibilityIdentifier: String
    let content: AnyView

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            content
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

@MainActor
private final class PremiumSettingsWindowDelegate: NSObject, NSWindowDelegate {
    private let destination: PremiumSettingsDestination
    private let onClose: @MainActor (PremiumSettingsDestination) -> Void

    init(
        destination: PremiumSettingsDestination,
        onClose: @escaping @MainActor (PremiumSettingsDestination) -> Void
    ) {
        self.destination = destination
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        onClose(destination)
    }
}

@MainActor
struct PremiumCalendarMeetingSettingsWindow: View {
    @ObservedObject private var license: LicenseService
    @ObservedObject private var premiumAccount: PremiumAccountService
    private let controllerFactory: @MainActor () -> CalendarMeetingAutomationController
    private let onManageAccess: () -> Void

    init(
        licenseService: LicenseService,
        premiumAccount: PremiumAccountService,
        controllerFactory: @escaping @MainActor () -> CalendarMeetingAutomationController,
        onManageAccess: @escaping () -> Void
    ) {
        self.license = licenseService
        self.premiumAccount = premiumAccount
        self.controllerFactory = controllerFactory
        self.onManageAccess = onManageAccess
    }

    var body: some View {
        if CalendarMeetingPremiumAccess.isGranted(
            hasCommercialLicense: license.hasCommercialLicense,
            hasPremiumEntitlement: premiumAccount.hasPremiumEntitlement
        ) {
            CalendarMeetingSettingsSection(controller: controllerFactory())
        } else {
            PremiumLockedDetailView(
                message: lockedMessage,
                onManageAccess: onManageAccess
            )
        }
    }

    private var lockedMessage: String {
        #if APPSTORE
        localizedAppText(
            "Meeting Automation requires TypeWhisper Premium.",
            de: "Meeting-Automation benötigt TypeWhisper Premium."
        )
        #else
        String(localized: "premium.window.calendar.locked")
        #endif
    }
}

@MainActor
private struct PremiumPairedDevicesSettingsWindow: View {
    @ObservedObject private var license: LicenseService
    @ObservedObject private var premiumAccount: PremiumAccountService
    private let onManageAccess: () -> Void

    init(
        licenseService: LicenseService,
        premiumAccount: PremiumAccountService,
        onManageAccess: @escaping () -> Void
    ) {
        self.license = licenseService
        self.premiumAccount = premiumAccount
        self.onManageAccess = onManageAccess
    }

    var body: some View {
        if CalendarMeetingPremiumAccess.isGranted(
            hasCommercialLicense: license.hasCommercialLicense,
            hasPremiumEntitlement: premiumAccount.hasPremiumEntitlement
        ) {
            RemoteLinkSettingsView()
        } else {
            PremiumLockedDetailView(
                message: localizedAppText(
                    "Using this Mac from your iPhone or iPad is part of TypeWhisper Premium.",
                    de: "Diesen Mac vom iPhone oder iPad aus zu nutzen, ist Teil von TypeWhisper Premium.",
                    ja: "iPhone や iPad からこの Mac を使う機能は TypeWhisper Premium に含まれます。",
                    zh: "从 iPhone 或 iPad 使用这台 Mac 是 TypeWhisper Premium 的功能。"
                ),
                onManageAccess: onManageAccess
            )
        }
    }
}

private struct PremiumSpeakerSettingsWindow: View {
    @ObservedObject private var license: LicenseService
    @ObservedObject private var premiumAccount: PremiumAccountService
    private let coordinator: SpeakerTranscriptCoordinator
    private let onManageAccess: () -> Void

    init(
        licenseService: LicenseService,
        premiumAccount: PremiumAccountService,
        coordinator: SpeakerTranscriptCoordinator,
        onManageAccess: @escaping () -> Void
    ) {
        self.license = licenseService
        self.premiumAccount = premiumAccount
        self.coordinator = coordinator
        self.onManageAccess = onManageAccess
    }

    var body: some View {
        if SpeakerWorkspacePremiumAccess.isGranted(
            hasCommercialLicense: license.hasCommercialLicense,
            hasPremiumEntitlement: premiumAccount.hasPremiumEntitlement
        ) {
            SpeakerDetectionSettingsSection(coordinator: coordinator)
        } else {
            PremiumLockedDetailView(
                message: String(localized: "premium.window.speakers.locked"),
                onManageAccess: onManageAccess
            )
        }
    }
}

@MainActor
struct PremiumCloudSyncSettingsWindow: View {
    @ObservedObject private var license: LicenseService
    @ObservedObject private var premiumAccount: PremiumAccountService
    @ObservedObject private var syncController: CloudFolderSyncController
    private let onManageAccess: () -> Void

    init(
        licenseService: LicenseService,
        premiumAccount: PremiumAccountService,
        syncController: CloudFolderSyncController,
        onManageAccess: @escaping () -> Void
    ) {
        self.license = licenseService
        self.premiumAccount = premiumAccount
        self.syncController = syncController
        self.onManageAccess = onManageAccess
    }

    var body: some View {
        if isAvailable {
            CloudFolderSyncSettingsView(controller: syncController)
        } else {
            PremiumLockedDetailView(
                message: lockedMessage,
                onManageAccess: onManageAccess
            )
        }
    }

    private var isAvailable: Bool {
        #if APPSTORE
        syncController.canUseSync
        #else
        premiumAccount.isSignedIn && premiumAccount.hasPremiumEntitlement && syncController.canUseSync
        #endif
    }

    private var lockedMessage: String {
        #if APPSTORE
        if license.hasCommercialLicense, !premiumAccount.isSignedIn {
            return localizedAppText(
                "Sign in with Apple to sync your dictionary and snippets across your devices.",
                de: "Melde dich mit Apple an, um Wörterbuch und Snippets auf deinen Geräten zu synchronisieren."
            )
        }
        return localizedAppText(
            "Cloud sync requires TypeWhisper Premium and sign-in with Apple.",
            de: "Cloud-Sync benötigt TypeWhisper Premium und eine Anmeldung mit Apple."
        )
        #else
        if license.hasCommercialLicense,
           premiumAccount.isSignedIn,
           !premiumAccount.hasPremiumEntitlement {
            return String(localized: "premium.window.sync.linkRequired")
        }
        return String(localized: "premium.window.sync.locked")
        #endif
    }
}

/// A Premium feature's settings inside the Settings page where the feature
/// is used, with the way back to that page.
struct SettingsPremiumPart<Content: View>: View {
    let backTitle: String
    let onBack: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Button(action: onBack) {
                    Label(backTitle, systemImage: "chevron.left")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .keyboardShortcut(.cancelAction)

                content
            }
            .padding(SettingsLayoutMetrics.pagePadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
