import Combine
import Foundation

enum LicenseSettingsNavigationTarget: Equatable, Sendable {
    case top
    case supporter
    case activationKey
}

/// Existing, user-visible controls that a plugin can link to. A link only navigates.
enum HostSettingTarget: String, Hashable, Sendable {
    case modelAutoUnload, indicatorPreview, liveField

    var tab: SettingsTab {
        switch self {
        case .modelAutoUnload, .liveField: .advanced
        case .indicatorPreview: .appearance
        }
    }
}

struct SettingsNavigationRequest: Identifiable, Equatable {
    let id = UUID()
    let tab: SettingsTab
    let licenseTarget: LicenseSettingsNavigationTarget?
    var settingTarget: HostSettingTarget? = nil
}

/// The parts of the Settings pages that host a Premium feature next to
/// their own content.
enum RecorderSettingsPart: Hashable, CaseIterable, Sendable {
    case recorder, meetings
}

enum HistorySettingsPart: Hashable, CaseIterable, Sendable {
    case history, sync
}

enum DictionarySettingsPart: Hashable, CaseIterable, Sendable {
    case dictionary, learning
}

@MainActor
final class SettingsNavigationCoordinator: ObservableObject {
    nonisolated(unsafe) static var shared: SettingsNavigationCoordinator!

    @Published private(set) var request: SettingsNavigationRequest?
    @Published var recorderPart: RecorderSettingsPart = .recorder
    @Published var historyPart: HistorySettingsPart = .history
    @Published var dictionaryPart: DictionarySettingsPart = .dictionary

    /// Opens the Settings page where a Premium feature lives.
    func navigate(to destination: PremiumSettingsDestination) {
        switch destination {
        case .access:
            navigate(to: .premium)
        case .calendarMeeting:
            recorderPart = .meetings
            navigate(to: .recorder)
        case .correctionLearning:
            dictionaryPart = .learning
            navigate(to: .dictionary)
        case .cloudSync:
            historyPart = .sync
            navigate(to: .history)
        case .speakerWorkspace:
            navigate(to: .speakers)
        case .pairedDevices:
            // Paired devices have no other Settings page, so their Premium
            // window is where the settings live.
            PremiumSettingsWindowManager.shared.present(.pairedDevices)
        }
    }

    func navigate(to tab: SettingsTab, licenseTarget: LicenseSettingsNavigationTarget? = nil) {
        request = SettingsNavigationRequest(tab: tab, licenseTarget: licenseTarget)
    }

    func navigate(to target: HostSettingTarget) {
        request = SettingsNavigationRequest(tab: target.tab, licenseTarget: nil, settingTarget: target)
    }

    func finishSettingNavigation(_ id: UUID) {
        if request?.id == id, request?.settingTarget != nil { request = nil }
    }

    func navigateToLicense(target: LicenseSettingsNavigationTarget) {
        #if APPSTORE
        // Premium is bought on the Premium page; there is no license page.
        navigate(to: .premium)
        #else
        navigate(to: .license, licenseTarget: target)
        #endif
    }
}
