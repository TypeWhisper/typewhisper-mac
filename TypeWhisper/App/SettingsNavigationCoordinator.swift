import Combine
import Foundation

enum LicenseSettingsNavigationTarget: Equatable, Sendable {
    case top
    case supporter
    case activationKey
}

struct SettingsNavigationRequest: Identifiable, Equatable {
    let id = UUID()
    let tab: SettingsTab
    let licenseTarget: LicenseSettingsNavigationTarget?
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
    private var claimedRequestID: UUID?
    @Published var recorderPart: RecorderSettingsPart = .recorder
    @Published var historyPart: HistorySettingsPart = .history
    @Published var dictionaryPart: DictionarySettingsPart = .dictionary

    /// Changes when the Speakers page has to show its unsaved results, also when the page is
    /// already open on another tab or on a single result.
    @Published private(set) var unsavedSpeakerResultsRequest: UUID?

    func showUnsavedSpeakerResults() {
        unsavedSpeakerResultsRequest = UUID()
        navigate(to: .speakers)
    }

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

    /// Claims a request for the Settings window, or returns false when the window has followed it
    /// before. Views that are built anew receive the latest request again and must not jump back
    /// to a page the user has left.
    func claim(_ request: SettingsNavigationRequest) -> Bool {
        guard claimedRequestID != request.id else { return false }
        claimedRequestID = request.id
        return true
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
