import Combine
import SwiftUI
import TypeWhisperPluginSDK

struct TinyASRSettingsView: View {
    let plugin: TinyASRPlugin

    /// The commit the helper was built from, written by its build script.
    static let helperSource = TinyASRPlugin.localizationBundle.url(forResource: "HELPER-SOURCE", withExtension: "txt")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        .flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }

    private struct Row: Equatable, Identifiable {
        let language: TinyASRLanguage
        let status: TinyASRPlugin.LanguageStatus
        var id: String { language.code }
    }

    private let bundle = TinyASRPlugin.localizationBundle
    private let timer = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    @State private var rows: [Row] = []
    @State private var installedBytes: Int64 = 0
    @State private var isAdding = false
    @State private var showsLicense = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Which languages do you speak?", bundle: bundle).font(.headline)
                Text("TinyASR recognizes which one you speak, once for each dictation.", bundle: bundle)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 0) {
                ForEach(rows) { row in
                    languageRow(row)
                    Divider()
                }
                addRow
            }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)))

            HStack {
                footer.foregroundStyle(.secondary)
                Spacer()
                Button(String(localized: "License and Source Code", bundle: bundle)) { showsLicense = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showsLicense) { license }
            }
            .font(.caption)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: refresh)
        .onReceive(timer) { _ in refresh() }
    }

    private func languageRow(_ row: Row) -> some View {
        let name = row.language.displayName()
        return HStack(spacing: 10) {
            Text(name).fontWeight(.medium)
            Spacer()
            status(row, name: name)
            Button {
                Task {
                    await plugin.remove(row.language)
                    refresh()
                }
            } label: {
                Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help(Text(format("Remove %@", name)))
            .accessibilityLabel(Text(format("Remove %@", name)))
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
    }

    @ViewBuilder
    private func status(_ row: Row, name: String) -> some View {
        switch row.status {
        case .ready:
            Text("Ready", bundle: bundle).foregroundStyle(.secondary)
        case .download(.running(let progress)):
            VStack(alignment: .leading, spacing: 3) {
                Text(format("Downloading… %@ of %@ MB", Self.megabytes(progress.done), Self.megabytes(progress.total)))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                ProgressView(value: progress.fraction)
                    .controlSize(.small)
                    .accessibilityLabel(Text(format("Downloading %@", name)))
            }
            .frame(width: 180)
        case .download(.failed(let message)):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
            downloadButton(Text("Try Again", bundle: bundle), row.language)
        case .missing:
            downloadButton(Text("Download", bundle: bundle), row.language)
        }
    }

    private func downloadButton(_ label: Text, _ language: TinyASRLanguage) -> some View {
        Button {
            plugin.download(language)
            refresh()
        } label: {
            label
        }
        .controlSize(.small)
    }

    private var addRow: some View {
        Button { isAdding = true } label: {
            Label { Text("Add a Language", bundle: bundle).fontWeight(.medium) } icon: { Image(systemName: "plus") }
                .foregroundStyle(Color.accentColor)
                // As wide as the list, so that it opens under the label.
                .frame(width: TinyASRLanguagePicker.width, alignment: .leading)
                .popover(isPresented: $isAdding, arrowEdge: .bottom) {
                    TinyASRLanguagePicker(added: Set(rows.map(\.id))) { language in
                        isAdding = false
                        plugin.add(language)
                        refresh()
                    }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var footer: Text {
        installedBytes == 0
            ? Text("Each language is a download of 30 to 45 MB. Your voice stays on this Mac.", bundle: bundle)
            : Text(format("%@ MB on this Mac. Your voice stays here.", Self.megabytes(installedBytes)))
    }

    private var license: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TinyASR and its models are by Dmytro Karaush and contributors, licensed under the Apache License 2.0. They run in a helper program by TypeWhisper, licensed under the GNU General Public License 3.0 or later.", bundle: bundle)
                .fixedSize(horizontal: false, vertical: true)
            Link(String(localized: "Models", bundle: bundle), destination: URL(string: "https://huggingface.co/\(TinyASRCatalog.repository)")!)
            Link(String(localized: "Source code", bundle: bundle), destination: URL(string: "https://github.com/dkaraush/tinyasr")!)
            if let helperSource = Self.helperSource {
                Link(String(localized: "Source code of the helper program", bundle: bundle), destination: helperSource)
            }
        }
        .font(.callout)
        .padding(14)
        .frame(width: 320, alignment: .leading)
    }

    private func format(_ key: String.LocalizationValue, _ arguments: String...) -> String {
        String(format: String(localized: key, bundle: bundle), locale: .current, arguments: arguments)
    }

    static func megabytes(_ bytes: Int64) -> String {
        (Double(bytes) / 1_000_000).formatted(.number.precision(.fractionLength(0)))
    }

    private func refresh() {
        let current = plugin.languages.map { Row(language: $0, status: plugin.status(of: $0)) }
        if current != rows { rows = current }
        let bytes = plugin.installedBytes
        if bytes != installedBytes { installedBytes = bytes }
    }
}

/// A searchable list. The arrow keys and Return work from the search field.
struct TinyASRLanguagePicker: View {
    static let width: CGFloat = 270

    let onPick: (TinyASRLanguage) -> Void

    private let choices: [(language: TinyASRLanguage, name: String)]
    /// The user's macOS languages come first.
    private let suggested: Set<String>
    private let bundle = TinyASRPlugin.localizationBundle
    @State private var search = ""
    @State private var highlighted: String?
    @FocusState private var isSearching: Bool

    init(added: Set<String>, onPick: @escaping (TinyASRLanguage) -> Void) {
        self.onPick = onPick
        let preferred = Set(Locale.preferredLanguages.map(TinyASRCatalog.baseCode))
        let open = TinyASRCatalog.languages.filter { !added.contains($0.code) }
        suggested = Set(open.map(\.code).filter { preferred.contains(TinyASRCatalog.baseCode($0)) })
        let sorted = open.map { (language: $0, name: $0.displayName()) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        choices = sorted.filter { [suggested] in suggested.contains($0.language.code) }
            + sorted.filter { [suggested] in !suggested.contains($0.language.code) }
    }

    var body: some View {
        let matches = matches
        VStack(spacing: 6) {
            TextField(
                String.localizedStringWithFormat(String(localized: "Search %lld languages…", bundle: bundle), choices.count),
                text: $search
            )
            .textFieldStyle(.roundedBorder)
            .focused($isSearching)
            .onSubmit { matches.first { $0.language.code == current(in: matches) }.map { onPick($0.language) } }
            .onKeyPress(.downArrow) { move(1, in: matches) }
            .onKeyPress(.upArrow) { move(-1, in: matches) }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches, id: \.language.code) { choice in
                            let code = choice.language.code
                            Button { onPick(choice.language) } label: {
                                Text(choice.name)
                                    .padding(.horizontal, 8)
                                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                                    .background(
                                        code == current(in: matches) ? Color.accentColor.opacity(0.25) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { if $0 { highlighted = code } }
                            if code == matches.last(where: { suggested.contains($0.language.code) })?.language.code, code != matches.last?.language.code {
                                Divider().padding(.vertical, 4)
                            }
                        }
                    }
                }
                .onChange(of: highlighted) { _, code in proxy.scrollTo(code) }
            }
            .frame(height: 250)
            .overlay {
                if matches.isEmpty { Text("No language matches.", bundle: bundle).foregroundStyle(.secondary) }
            }
        }
        .padding(8)
        .frame(width: Self.width)
        .onAppear { isSearching = true }
    }

    private var matches: [(language: TinyASRLanguage, name: String)] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? choices : choices.filter { $0.name.localizedStandardContains(query) }
    }

    /// The highlighted language, or the first while the highlighted one is not listed.
    private func current(in matches: [(language: TinyASRLanguage, name: String)]) -> String? {
        matches.contains { $0.language.code == highlighted } ? highlighted : matches.first?.language.code
    }

    private func move(_ step: Int, in matches: [(language: TinyASRLanguage, name: String)]) -> KeyPress.Result {
        guard let index = matches.firstIndex(where: { $0.language.code == current(in: matches) }) else { return .ignored }
        highlighted = matches[min(max(index + step, 0), matches.count - 1)].language.code
        return .handled
    }
}
