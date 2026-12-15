import SwiftUI

/// Imports the names from the user's contacts as dictionary terms and removes them again.
struct ContactsDictionaryImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var service: ContactsDictionaryImportService
    /// Observed so the count of imported names follows every change of the dictionary.
    @ObservedObject var dictionaryViewModel: DictionaryViewModel
    @State private var isRemovalConfirmationPresented = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "Import Names from Contacts"))
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)

            Text(String(localized: "TypeWhisper adds the names in your contacts to the dictionary as terms, so dictation spells them right. Names that are already in the dictionary stay as they are."))
                .fixedSize(horizontal: false, vertical: true)

            Label(
                String(localized: "Only first names, last names, nicknames and, if you choose, company names are read. Phone numbers, email addresses and other details are never read or stored."),
                systemImage: "hand.raised.fill"
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 10) {
                Toggle(String(localized: "Include company names"), isOn: $service.includesCompanies)
                    .disabled(service.isImporting)

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "Update names when TypeWhisper starts"), isOn: $service.updatesAtLaunch)
                        .disabled(service.access != .granted)
                    Text(service.access == .granted
                         ? String(localized: "Adds new contacts and removes the names of deleted contacts. Names you deleted or edited in the dictionary stay that way.")
                         : String(localized: "Available after you allow access to your contacts."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if service.access == .denied || service.access == .restricted {
                accessHint
            }

            statusView

            HStack {
                if dictionaryViewModel.importedContactNameCount > 0 {
                    Button(String(localized: "Remove Imported Names..."), role: .destructive) {
                        isRemovalConfirmationPresented = true
                    }
                    .disabled(service.isImporting)
                }
                Spacer()
                if service.lastResult == nil {
                    Button(String(localized: "Cancel")) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    Button(String(localized: "Import Names")) {
                        Task { await service.importNames() }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(service.isImporting || service.access == .denied || service.access == .restricted)
                } else {
                    Button(String(localized: "Done")) {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.top, 8)
        }
        .padding(24)
        .frame(width: 560)
        .onAppear {
            service.refreshAccess()
            service.clearResult()
        }
        // Coming back from System Settings shows the new permission.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            service.refreshAccess()
        }
        .alert(
            String.localizedStringWithFormat(
                String(localized: "contactsImport.remove.title"),
                Int64(dictionaryViewModel.importedContactNameCount)
            ),
            isPresented: $isRemovalConfirmationPresented
        ) {
            Button(String(localized: "Remove"), role: .destructive) {
                service.removeImportedNames()
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Names you edited stay in the dictionary, and your contacts do not change. With sync on, the names are also removed from your other devices. Updating names when TypeWhisper starts turns off."))
        }
    }

    private var accessHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                service.access == .restricted
                    ? String(localized: "Access to contacts is restricted on this Mac, for example by a device management profile.")
                    : String(localized: "TypeWhisper is not allowed to read your contacts. You can allow it in System Settings > Privacy & Security > Contacts."),
                systemImage: "exclamationmark.triangle.fill"
            )
            .foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)

            if service.access == .denied {
                Button(String(localized: "Open System Settings")) {
                    service.openContactsPrivacySettings()
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var statusView: some View {
        if service.isImporting {
            ProgressView(String(localized: "Reading contacts..."))
                .controlSize(.small)
        } else if let error = service.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        } else if let result = service.lastResult {
            Label(resultText(result), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
        } else if dictionaryViewModel.importedContactNameCount > 0 {
            Text(String.localizedStringWithFormat(
                String(localized: "contactsImport.status.imported"),
                Int64(dictionaryViewModel.importedContactNameCount)
            ))
            .foregroundStyle(.secondary)
        }
    }

    private func resultText(_ result: ContactsDictionaryImportResult) -> String {
        var parts = [String.localizedStringWithFormat(
            String(localized: "contactsImport.result.added"),
            Int64(result.added)
        )]
        if result.removed > 0 {
            parts.append(String.localizedStringWithFormat(
                String(localized: "contactsImport.result.removed"),
                Int64(result.removed)
            ))
        }
        if result.alreadyInDictionary > 0 {
            parts.append(String.localizedStringWithFormat(
                String(localized: "contactsImport.result.alreadyInDictionary"),
                Int64(result.alreadyInDictionary)
            ))
        }
        return parts.joined(separator: " ")
    }
}
