import Combine
import SwiftUI
import TypeWhisperPluginSDK

struct TinyASRSettingsView: View {
    let plugin: TinyASRPlugin

    /// The commit the helper was built from, written by its build script.
    static let helperSource = TinyASRPlugin.localizationBundle.url(forResource: "HELPER-SOURCE", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private let bundle = TinyASRPlugin.localizationBundle
    private let timer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    @State private var installedIds: Set<String> = []
    @State private var downloads: [String: TinyASRPlugin.Download] = [:]
    @State private var search = ""
    @State private var packToRemove: TinyASRPack?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Small models that transcribe on the processor while you speak. Audio stays on this Mac. Download a pack for each language you speak. With several languages, TinyASR recognizes which one it hears.", bundle: bundle)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Language Packs", bundle: bundle).font(.headline)
                        Spacer()
                        TextField(String(localized: "Search languages", bundle: bundle), text: $search)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 180)
                    }
                    ForEach(packs) { pack in
                        Divider()
                        row(pack)
                    }
                    if packs.isEmpty {
                        Text("No language pack matches.", bundle: bundle).foregroundStyle(.secondary)
                    }
                }
                .padding(4)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("TinyASR and its models are by Dmytro Karaush and contributors, licensed under the GNU General Public License 3.0 or later. The recognition runs in a helper program under the same license.", bundle: bundle)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 14) {
                    Link(String(localized: "Models", bundle: bundle), destination: URL(string: "https://huggingface.co/\(TinyASRCatalog.repository)")!)
                    Link(String(localized: "Source code", bundle: bundle), destination: URL(string: "https://github.com/dkaraush/tinyasr")!)
                    if let helperSource = Self.helperSource {
                        Link(String(localized: "Source code of the helper program", bundle: bundle), destination: helperSource)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: refresh)
        .onReceive(timer) { _ in refresh() }
        .alert(
            String(localized: "Remove language pack?", bundle: bundle),
            isPresented: Binding(get: { packToRemove != nil }, set: { if !$0 { packToRemove = nil } }),
            presenting: packToRemove
        ) { pack in
            Button(String(localized: "Cancel", bundle: bundle), role: .cancel) {}
            Button(String(localized: "Remove", bundle: bundle), role: .destructive) {
                Task {
                    try? await plugin.deleteDownloadedModel(pack.id)
                    refresh()
                }
            }
        } message: { pack in
            Text(String.localizedStringWithFormat(String(localized: "This removes %@ from this Mac.", bundle: bundle), pack.displayName()))
        }
    }

    private func row(_ pack: TinyASRPack) -> some View {
        let name = pack.displayName()
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).fixedSize(horizontal: false, vertical: true)
                if case .failed(let message) = downloads[pack.id] {
                    Text(message).font(.caption).foregroundStyle(.red)
                } else {
                    Text(TinyASRPlugin.sizeDescription(pack)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if case .running(let progress) = downloads[pack.id] {
                ProgressView(value: progress)
                    .frame(width: 80)
                    .accessibilityLabel(Text(String.localizedStringWithFormat(String(localized: "Downloading %@", bundle: bundle), name)))
                Button(String(localized: "Cancel", bundle: bundle)) {
                    plugin.cancelDownload(pack)
                    refresh()
                }
            } else if installedIds.contains(pack.id) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityLabel(Text("Installed", bundle: bundle))
                Button(String(localized: "Remove", bundle: bundle)) { packToRemove = pack }
                    .accessibilityLabel(Text(String.localizedStringWithFormat(String(localized: "Remove %@", bundle: bundle), name)))
            } else {
                Button(String(localized: "Download", bundle: bundle)) {
                    plugin.download(pack)
                    refresh()
                }
                .accessibilityLabel(Text(String.localizedStringWithFormat(String(localized: "Download %@", bundle: bundle), name)))
            }
        }
        .controlSize(.small)
    }

    /// Installed packs first, then the ones with the user's macOS languages.
    private var packs: [TinyASRPack] {
        let preferred = Set(Locale.preferredLanguages.map(TinyASRCatalog.baseCode))
        func rank(_ pack: TinyASRPack) -> Int {
            if installedIds.contains(pack.id) { return 0 }
            return pack.languages.contains { preferred.contains($0.code) } ? 1 : 2
        }
        let query = search.trimmingCharacters(in: .whitespaces)
        let matches = TinyASRCatalog.packs.filter { query.isEmpty || $0.displayName().localizedCaseInsensitiveContains(query) }
        return (0...2).flatMap { group in matches.filter { rank($0) == group } }
    }

    private func refresh() {
        let installed = Set(plugin.installedPacks.map(\.id))
        if installed != installedIds { installedIds = installed }
        let current = plugin.downloads
        if current != downloads { downloads = current }
    }
}
