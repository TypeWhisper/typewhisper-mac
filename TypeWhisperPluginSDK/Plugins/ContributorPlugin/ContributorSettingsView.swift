import SwiftUI

struct ContributorSettingsView: View {
    @ObservedObject var plugin: ContributorPlugin
    @State private var captureEnabled = false
    @State private var showingSendConfirmation = false

    private var selectedRecord: ContributionRecord? {
        plugin.records.first { $0.id == plugin.selectedPreviewId }
    }

    private var locallySelectedCount: Int {
        plugin.records.filter {
            plugin.selectedIds.contains($0.id) && $0.status == .local
        }.count
    }

    private var hasRemoteRecords: Bool {
        plugin.records.contains(where: \.status.isRemote)
    }

    private var sentRecordCount: Int {
        plugin.records.filter(\.status.isRemote).count
    }

    var body: some View {
        VStack(spacing: 0) {
            captureSection
            Divider()
            queueHeader
            Divider()
            queueContent
            Divider()
            submissionFooter
        }
        .frame(minWidth: 760, minHeight: 520)
        .onAppear {
            captureEnabled = plugin.captureEnabled
            plugin.reloadQueue()
        }
        .onChange(of: plugin.selectedIds) { _, _ in
            plugin.sendConfirmed = false
        }
        .alert(
            String(localized: "Send selected changes?", bundle: contributorBundle),
            isPresented: $showingSendConfirmation
        ) {
            Button(String(localized: "Cancel", bundle: contributorBundle), role: .cancel) {}
            Button(String(localized: "Send", bundle: contributorBundle)) {
                plugin.sendConfirmed = true
                plugin.sendSelected()
            }
        } message: {
            Text(String(
                localized: "Both complete text versions of \(locallySelectedCount) changes will be sent for review. You can delete a submission until it is included in a validated training dataset.",
                bundle: contributorBundle
            ))
        }
    }

    private var captureSection: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "lock.shield")
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Collect corrections", bundle: contributorBundle))
                .font(.headline)

                Text(String(
                    localized: "Only manually changed before/after text is kept locally. Audio, target app, URL, and unchanged dictations are excluded.",
                    bundle: contributorBundle
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Link(destination: ContributorPlugin.contributionPolicyURL) {
                    Label(
                        String(localized: "Contribution and privacy policy", bundle: contributorBundle),
                        systemImage: "arrow.up.right.square"
                    )
                }
                .font(.caption)
            }

            Spacer(minLength: 16)

            Toggle("", isOn: $captureEnabled)
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel(String(localized: "Collect corrections", bundle: contributorBundle))
                .onChange(of: captureEnabled) { _, enabled in
                    plugin.updateCaptureEnabled(enabled)
                }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var queueHeader: some View {
        HStack(spacing: 8) {
            Text(String(localized: "Changes", bundle: contributorBundle))
                .font(.headline)

            Text("\(plugin.records.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            if sentRecordCount > 0 {
                Label(
                    String(localized: "\(sentRecordCount) sent", bundle: contributorBundle),
                    systemImage: "paperplane.fill"
                )
                .font(.caption)
                .foregroundStyle(.blue)
            }

            if locallySelectedCount > 0 {
                Text(String(localized: "\(locallySelectedCount) selected", bundle: contributorBundle))
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if hasRemoteRecords {
                Button {
                    plugin.refreshStatuses()
                } label: {
                    Label(
                        String(localized: "Refresh status", bundle: contributorBundle),
                        systemImage: "arrow.clockwise"
                    )
                }
                .labelStyle(.iconOnly)
                .help(String(localized: "Refresh review status", bundle: contributorBundle))
                .disabled(plugin.isWorking)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var queueContent: some View {
        if plugin.records.isEmpty {
            ContentUnavailableView(
                String(localized: "No corrections", bundle: contributorBundle),
                systemImage: "checkmark.bubble"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HSplitView {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(plugin.records) { record in
                            ContributionRow(
                                record: record,
                                isSelected: plugin.selectedIds.contains(record.id),
                                isPreviewed: plugin.selectedPreviewId == record.id,
                                onToggle: { plugin.toggleSelection(record.id) },
                                onPreview: { plugin.selectedPreviewId = record.id },
                                onDelete: { plugin.delete(record) }
                            )
                            Divider()
                        }
                    }
                }
                .frame(minWidth: 280, idealWidth: 340, maxWidth: .infinity, maxHeight: .infinity)

                if let selectedRecord {
                    ContributionPreview(record: selectedRecord)
                        .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        String(localized: "Select a change", bundle: contributorBundle),
                        systemImage: "text.magnifyingglass"
                    )
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var submissionFooter: some View {
        HStack(spacing: 12) {
            if plugin.isWorking {
                ProgressView()
                    .controlSize(.small)
            }

            if let message = plugin.activityMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(plugin.activityIsError ? Color.red : Color.secondary)
                    .lineLimit(2)
            }

            Spacer()

            Button {
                showingSendConfirmation = true
            } label: {
                Label(
                    String(localized: "Send \(locallySelectedCount)", bundle: contributorBundle),
                    systemImage: "paperplane"
                )
            }
            .buttonStyle(.borderedProminent)
            .disabled(locallySelectedCount == 0 || plugin.isWorking)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

private struct ContributionRow: View {
    let record: ContributionRecord
    let isSelected: Bool
    let isPreviewed: Bool
    let onToggle: () -> Void
    let onPreview: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if record.status == .local {
                Button(action: onToggle) {
                    Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                }
                .buttonStyle(.plain)
                .help(String(localized: "Select for sending", bundle: contributorBundle))
                .frame(width: 18, height: 18)
                .accessibilityLabel(String(localized: "Select for sending", bundle: contributorBundle))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            } else {
                // The status is also written out next to the text.
                Image(systemName: contributionStatusSymbol(record.status))
                    .foregroundStyle(contributionStatusColor(record.status))
                    .frame(width: 18, height: 18)
                    .help(contributionStatusTitle(record.status))
                    .accessibilityHidden(true)
            }

            Button(action: onPreview) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(record.correctedText)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 6) {
                        Label(
                            contributionStatusTitle(record.status),
                            systemImage: contributionStatusSymbol(record.status)
                        )
                        .foregroundStyle(contributionStatusColor(record.status))
                        if let language = record.language {
                            Text(language)
                        }
                        Text(record.capturedAt, style: .date)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)

            Button(action: onDelete) {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .help(String(localized: "Delete correction", bundle: contributorBundle))
            .accessibilityLabel(String(localized: "Delete correction", bundle: contributorBundle))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isPreviewed ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(perform: onPreview)
    }
}

private struct ContributionPreview: View {
    let record: ContributionRecord

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(String(localized: "Preview", bundle: contributorBundle))
                    .font(.headline)
                Spacer()
                Label(
                    contributionStatusTitle(record.status),
                    systemImage: contributionStatusSymbol(record.status)
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(contributionStatusColor(record.status))
                Text(record.capturedAt, style: .date)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    previewSection(
                        title: String(localized: "Before", bundle: contributorBundle),
                        text: record.originalText,
                        color: .red
                    )

                    Divider()

                    previewSection(
                        title: String(localized: "After", bundle: contributorBundle),
                        text: record.correctedText,
                        color: .green
                    )

                    Divider()

                    HStack(spacing: 12) {
                        Label(record.engineId, systemImage: "waveform")
                        if let language = record.language {
                            Label(language, systemImage: "character.bubble")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .textSelection(.enabled)
        }
    }

    private func previewSection(title: String, text: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
            Text(text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private func contributionStatusTitle(_ status: ContributionLocalStatus) -> String {
    switch status {
    case .local:
        String(localized: "Ready to send", bundle: contributorBundle)
    case .pending:
        String(localized: "Sent · Pending review", bundle: contributorBundle)
    case .accepted:
        String(localized: "Accepted", bundle: contributorBundle)
    case .rejected:
        String(localized: "Rejected", bundle: contributorBundle)
    case .quarantined:
        String(localized: "Sent · Manual review", bundle: contributorBundle)
    }
}

private func contributionStatusSymbol(_ status: ContributionLocalStatus) -> String {
    switch status {
    case .local:
        "tray"
    case .pending:
        "paperplane.circle.fill"
    case .accepted:
        "checkmark.seal.fill"
    case .rejected:
        "xmark.octagon.fill"
    case .quarantined:
        "exclamationmark.triangle.fill"
    }
}

private func contributionStatusColor(_ status: ContributionLocalStatus) -> Color {
    switch status {
    case .local:
        .secondary
    case .pending:
        .blue
    case .accepted:
        .green
    case .rejected:
        .red
    case .quarantined:
        .orange
    }
}
