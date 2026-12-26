#if APPSTORE
import SwiftUI

/// Missing Input Monitoring in the App Store edition with a button that requests it.
struct AppStorePermissionRow: View {
    enum TitleStyle {
        case short
        case explanatory
    }

    @ObservedObject var dictation: DictationViewModel
    var titleStyle: TitleStyle = .explanatory
    var labelColor: Color?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let labelColor {
                    label.foregroundStyle(labelColor)
                } else {
                    label
                }

                Spacer()

                Button(String(localized: "Grant Access")) {
                    dictation.requestInputMonitoringPermission()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            AppStorePermissionRestartHint(dictation: dictation)
        }
    }

    private var label: some View {
        Label(title, systemImage: "keyboard")
    }

    private var title: String {
        switch titleStyle {
        case .short:
            AppStoreInputAccess.listenEventSettingsName
        case .explanatory:
            localizedAppText(
                "Input Monitoring needed for your shortcuts",
                de: "Eingabeüberwachung für deine Kurzbefehle nötig"
            )
        }
    }
}
#endif
