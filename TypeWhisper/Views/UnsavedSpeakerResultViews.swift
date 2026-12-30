import SwiftUI
import TypeWhisperModuleKit

/// An orange notice with a warning sign, a bold line and a second one.
private struct UnsavedNotice<Actions: View>: View {
    let title: String
    let message: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.semibold))
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            actions
        }
        .padding(.horizontal, SettingsLayoutMetrics.cardPadding)
        .padding(.vertical, 12)
        .background(Color.orange.opacity(0.16))
    }
}

/// The card with the results that are gone when TypeWhisper quits.
struct UnsavedSpeakerResultsCard<Rows: View>: View {
    let savesNewRecords: Bool
    /// Every result that can be exported has been.
    let allExported: Bool
    let canExport: Bool
    let onExportAll: (SpeakerTranscriptExportFormat) -> Void
    @ViewBuilder let rows: Rows

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SettingsLayoutMetrics.cardCornerRadius, style: .continuous)
    }

    private var message: String {
        if allExported { return String(localized: "speakers.unsaved.notice.exported") }
        return String(localized: savesNewRecords ? "speakers.unsaved.notice.export" : "speakers.unsaved.notice.historyOff")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "speakers.unsaved.title"))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 0) {
                UnsavedNotice(title: String(localized: "speakers.unsaved.notice.title"), message: message) {
                    Menu(String(localized: "Export All")) {
                        ForEach(SpeakerTranscriptExportFormat.allCases) { format in
                            Button(format.displayName) { onExportAll(format) }
                        }
                    }
                    .fixedSize()
                    .disabled(!canExport)
                }
                Rectangle()
                    .fill(Color.orange.opacity(0.5))
                    .frame(height: 1)
                rows
            }
            .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.orange.opacity(0.5)))
        }
    }
}

/// An unsaved result, opened on the Speakers page: the same transcript, speakers and
/// player as in History, with the ways to keep it.
struct UnsavedSpeakerResultView: View {
    let record: TranscriptionRecord
    @ObservedObject private var coordinator: SpeakerTranscriptCoordinator
    let onBack: () -> Void

    @StateObject private var speakers: SpeakerWorkspaceModel
    /// The audio of a Recorder recording that was renamed or moved since.
    @State private var recorderAudioURL: URL?
    @State private var pendingDetection: PendingDetection?

    /// The number of speakers to detect; nil finds it automatically.
    private struct PendingDetection {
        let speakerCount: Int?
    }

    init(
        record: TranscriptionRecord,
        store: HistoryService,
        savedHistory: HistoryService,
        coordinator: SpeakerTranscriptCoordinator,
        nameSuggestionSources: [ModuleSpeakerNameSuggestionSource] = [],
        onBack: @escaping () -> Void
    ) {
        self.record = record
        self.coordinator = coordinator
        self.onBack = onBack
        _speakers = StateObject(wrappedValue: {
            let model = SpeakerWorkspaceModel(
                recordID: record.id,
                historyService: store,
                savedHistory: savedHistory,
                voices: coordinator.voices,
                nameSuggestionSources: nameSuggestionSources
            )
            model.onExport = { [weak coordinator] in coordinator?.markExported(recordID: record.id) }
            return model
        }())
    }

    private var title: String { UnsavedSpeakerResultsExporter.title(of: record) }

    var body: some View {
        let audioURL = coordinator.store(forRecordID: record.id).audioFileURL(for: record) ?? recorderAudioURL
        VStack(spacing: 0) {
            header
            Divider()

            HistorySpeakerDetectionRow(
                record: record,
                hasAudio: audioURL != nil,
                coordinator: coordinator,
                onStart: {}
            )

            if record.speakerTranscriptData != nil {
                SpeakerWorkspaceView(record: record, audioURL: audioURL, coordinator: coordinator, model: speakers)
            } else {
                ScrollView {
                    Text(record.finalText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(SettingsLayoutMetrics.pagePadding)
                }
            }

            if audioURL != nil {
                SpeakerPlayerBar(model: speakers, playback: speakers.playback, title: title, audioURL: audioURL)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if let audioURL { speakers.playback.load(url: audioURL) }
        }
        .onChange(of: audioURL) { _, url in
            if let url { speakers.playback.load(url: url) } else { speakers.playback.unload() }
        }
        .onDisappear { speakers.playback.unload() }
        .task {
            // Attendees of the recording's meeting are offered as names, as in History.
            speakers.meeting = await HistoryViewModel.shared.recorderRecording(for: record)?.calendarEvent
            recorderAudioURL = await HistoryViewModel.shared.recorderAudioURL(for: record)
        }
        .onChange(of: record.speakerTranscriptData) { speakers.reload() }
        .onChange(of: record.speakerNamesData) { speakers.reload() }
        .onChange(of: record.speakerWordsData) { speakers.reload() }
        .onChange(of: coordinator.stages[record.id] != nil) { wasDetecting, isDetecting in
            guard wasDetecting, !isDetecting, let outcome = coordinator.outcomes[record.id] else { return }
            ServiceContainer.shared.accessibilityAnnouncementService.announce(
                HistoryRecordDetailView.speakerDetectionAnnouncement(for: outcome),
                isUrgent: outcome == .failed
            )
        }
        .confirmationDialog(
            String(localized: "speakers.redetect.title"),
            isPresented: Binding(get: { pendingDetection != nil }, set: { if !$0 { pendingDetection = nil } }),
            presenting: pendingDetection
        ) { detection in
            Button(String(localized: "speakers.action.detectAgain"), role: .destructive) {
                speakers.playback.pause()
                coordinator.start(recordID: record.id, speakerCount: detection.speakerCount)
            }
        } message: { _ in
            Text(String(localized: "speakers.redetect.message"))
        }
    }

    private var details: String {
        var parts = [record.source.displayName, SpeakerTranscriptPresentation.timestamp(record.durationSeconds)]
        if !speakers.speakerIDs.isEmpty {
            parts.append(String.localizedStringWithFormat(
                String(localized: "speakers.unsaved.speakerCount"),
                Int64(speakers.speakerIDs.count)
            ))
        }
        return parts.joined(separator: " · ")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onBack) {
                Label(String(localized: "speakers.page.title"), systemImage: "chevron.left")
                    .font(.callout.weight(.medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityHeading(.h1)
                    Text(details)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 12)
                actions
            }

            UnsavedNotice(
                title: String(localized: "speakers.unsaved.result.title"),
                message: String(localized: "speakers.unsaved.result.message")
            ) { EmptyView() }
            .clipShape(RoundedRectangle(cornerRadius: SettingsLayoutMetrics.compactCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: SettingsLayoutMetrics.compactCornerRadius, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.5))
            )
        }
        .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var actions: some View {
        if record.speakerTranscriptData != nil {
            SpeakerRedetectMenu(coordinator: coordinator, record: record) {
                pendingDetection = PendingDetection(speakerCount: $0)
            }
            Button {
                speakers.copyWithNames()
            } label: {
                Label(String(localized: "speakers.action.copyWithNames"), systemImage: "doc.on.doc")
            }
            .fixedSize()
            Menu {
                ForEach(SpeakerTranscriptExportFormat.allCases) { format in
                    Button(format.displayName) { speakers.export(format, title: title) }
                }
            } label: {
                Label(String(localized: "speakers.export.title"), systemImage: "square.and.arrow.up")
            }
            .menuStyle(.button)
            .buttonStyle(.borderedProminent)
            .fixedSize()
        } else {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.finalText, forType: .string)
                coordinator.markExported(recordID: record.id)
            } label: {
                Label(String(localized: "Copy"), systemImage: "doc.on.doc")
            }
        }
    }
}
