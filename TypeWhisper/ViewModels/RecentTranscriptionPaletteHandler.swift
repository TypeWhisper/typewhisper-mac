import Foundation

@MainActor
final class RecentTranscriptionPaletteHandler {
    private let paletteController: any SelectionPaletteControlling
    private let textInsertionService: TextInsertionService
    private let historyService: HistoryService
    private let recentTranscriptionStore: RecentTranscriptionStore
    private let relativeDateFormatter = RelativeDateTimeFormatter()
    private var isInsertionInProgress = false
#if !APPSTORE
    var ownsKeyboardFocus: Bool { paletteController.isVisible || isInsertionInProgress }
#endif

    var onShowNotchFeedback: ((String, String, TimeInterval, Bool, String?) -> Void)?
    var getPreserveClipboard: (() -> Bool)?

    init(
        textInsertionService: TextInsertionService,
        historyService: HistoryService,
        recentTranscriptionStore: RecentTranscriptionStore,
        paletteController: any SelectionPaletteControlling = SelectionPaletteController()
    ) {
        self.textInsertionService = textInsertionService
        self.historyService = historyService
        self.recentTranscriptionStore = recentTranscriptionStore
        self.paletteController = paletteController
        relativeDateFormatter.unitsStyle = .short
    }

    func hide() {
        paletteController.hide()
    }

    func insertLatest(currentState: DictationViewModel.State) {
        guard currentState == .idle else { return }
        guard let entry = recentTranscriptionStore.latestEntry(historyRecords: historyService.recentRecords) else {
            showNoRecentTranscriptionsFeedback()
            return
        }

        startInsertion(entry)
    }

    func triggerSelection(currentState: DictationViewModel.State) {
        if paletteController.isVisible {
            paletteController.hide()
            return
        }

        guard currentState == .idle else { return }

        let entries = recentTranscriptionStore.mergedEntries(historyRecords: historyService.recentRecords)
        guard !entries.isEmpty else {
            showNoRecentTranscriptionsFeedback()
            return
        }

        let entriesByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let items = entries.map { entry in
            SelectionPaletteItem(
                id: entry.id,
                title: entry.finalText,
                subtitle: subtitle(for: entry),
                iconSystemName: nil,
                searchTokens: [entry.appName, entry.appBundleIdentifier].compactMap { $0 }
            )
        }

        paletteController.show(
            configuration: SelectionPaletteConfiguration(
                panelWidth: 520,
                panelHeight: 360,
                titleLineLimit: 2,
                emptyStateTitle: String(localized: "No recent transcriptions")
            ),
            items: items,
            onSelect: { [weak self] item in
                guard let self, let entry = entriesByID[item.id] else { return }
                self.startInsertion(entry)
            }
        )
    }

    private func startInsertion(_ entry: RecentTranscriptionStore.Entry) {
        guard !isInsertionInProgress else { return }
        isInsertionInProgress = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { isInsertionInProgress = false }
            await insert(entry)
        }
    }

    private func insert(_ entry: RecentTranscriptionStore.Entry) async {
        do {
            let result = try await textInsertionService.insertText(
                entry.finalText,
                preserveClipboard: getPreserveClipboard?() ?? false,
                autoEnter: false,
                awaitPasteVerification: true
            )
            if result == .copiedToClipboard {
                onShowNotchFeedback?(TextInsertionService.manualPasteMessage, "doc.on.clipboard.fill", 4, false, nil)
                return
            }
            if result.leftFocusedTextUnchanged {
                onShowNotchFeedback?(
                    String(localized: "Text may not have been inserted"),
                    "exclamationmark.circle.fill",
                    2.5,
                    false,
                    nil
                )
            } else if result.hasUnverifiableUnchangedField {
                onShowNotchFeedback?(String(localized: "Paste requested"), "arrow.right", 2.5, false, nil)
            } else {
                onShowNotchFeedback?(String(localized: "Text inserted"), "checkmark.circle.fill", 2.5, false, nil)
            }
        } catch {
            onShowNotchFeedback?(error.localizedDescription, "xmark.circle.fill", 2.5, true, "recentTranscriptions")
        }
    }

    private func showNoRecentTranscriptionsFeedback() {
        onShowNotchFeedback?(
            String(localized: "No recent transcriptions"),
            "clock.arrow.circlepath",
            2.5,
            false,
            nil
        )
    }

    private func subtitle(for entry: RecentTranscriptionStore.Entry) -> String {
        let relativeTimestamp = relativeDateFormatter.localizedString(for: entry.timestamp, relativeTo: Date())
        let appName = entry.appName?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let appName, !appName.isEmpty {
            return "\(appName) • \(relativeTimestamp)"
        }
        return relativeTimestamp
    }
}
