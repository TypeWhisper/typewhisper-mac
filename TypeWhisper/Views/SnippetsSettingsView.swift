import SwiftUI

struct SnippetsSettingsView: View {
    @ObservedObject private var viewModel = SnippetsViewModel.shared
    @State private var isAppImportPresented = false

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(String(localized: "Snippets")) {
                Button(String(localized: "Import from Another App...")) {
                    isAppImportPresented = true
                }
                Button {
                    viewModel.startCreating()
                } label: {
                    Label(String(localized: "Add Snippet"), systemImage: "plus")
                }
                .help(String(localized: "Add new snippet"))
                .accessibilityLabel(String(localized: "Add new snippet"))
            }
            Divider()

            if viewModel.snippets.isEmpty {
                emptyState
            } else {
                HStack {
                    Text(String(format: String(localized: "%d Snippets"), viewModel.snippets.count))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Spacer()
                }
                .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
                .padding(.vertical, 10)

                ScrollView {
                    LazyVStack(spacing: SettingsLayoutMetrics.cardSpacing) {
                        ForEach(viewModel.snippets) { snippet in
                            SnippetCardView(snippet: snippet, viewModel: viewModel)
                        }
                    }
                    .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
                    .padding(.bottom, SettingsLayoutMetrics.pagePadding)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $viewModel.isEditing) {
            SnippetEditorSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $isAppImportPresented) {
            AppVocabularyImportSheet(destination: .snippets)
        }
        .alert(String(localized: "Error"), isPresented: Binding(
            get: { viewModel.error != nil },
            set: { if !$0 { viewModel.clearError() } }
        )) {
            Button(String(localized: "OK")) { viewModel.clearError() }
        } message: {
            Text(viewModel.error ?? "")
        }
    }

    private var emptyState: some View {
        SettingsEmptyState(
            systemImage: "text.badge.plus",
            title: String(localized: "No snippets yet"),
            message: String(localized: "Create snippets to automatically expand short triggers into longer text")
        ) {
            Button(String(localized: "Add Snippet")) {
                viewModel.startCreating()
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - Snippet Card

private struct SnippetCardView: View {
    let snippet: Snippet
    @ObservedObject var viewModel: SnippetsViewModel
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            Text(snippet.trigger)
                .font(.system(.callout, design: .monospaced))
                .fontWeight(.semibold)
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 5))

            Image(systemName: "arrow.right")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Text(snippet.replacement)
                .font(.callout)
                .lineLimit(1)
                .foregroundStyle(.primary)

            if snippet.caseSensitive {
                Text("Aa")
                    .font(.caption2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12))
                    .foregroundStyle(.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .help(String(localized: "Case sensitive"))
                    .accessibilityLabel(String(localized: "Case sensitive"))
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { snippet.isEnabled },
                set: { _ in viewModel.toggleSnippet(snippet) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel(String(localized: "Enable \(snippet.trigger)"))
            .onTapGesture {}
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.cardCornerRadius, style: .continuous)
                .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.cardCornerRadius, style: .continuous)
                .strokeBorder(isHovering ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.06), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
        }
        .onTapGesture {
            viewModel.startEditing(snippet)
        }
        .keyboardActivatableCard {
            viewModel.startEditing(snippet)
        }
        // The card reads as one switch; Edit and Delete, which sighted users reach by
        // clicking or through the context menu, become named actions.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityActions {
            Button(String(localized: "Edit")) {
                viewModel.startEditing(snippet)
            }
            Button(String(localized: "Delete")) {
                viewModel.deleteSnippet(snippet)
            }
        }
        .contextMenu {
            Button(String(localized: "Edit")) {
                viewModel.startEditing(snippet)
            }
            Divider()
            Button(String(localized: "Delete"), role: .destructive) {
                viewModel.deleteSnippet(snippet)
            }
        }
    }

    /// "/thanks, expands to Thanks for …", with the arrow and the "Aa" badge spelled out.
    private var accessibilitySummary: String {
        let trigger = snippet.trigger
        let replacement = snippet.replacement
        var summary = localizedAppText(
            "\(trigger), expands to \(replacement)",
            de: "\(trigger), wird zu \(replacement)",
            ja: "\(trigger)を\(replacement)に展開",
            zh: "\(trigger)，展开为\(replacement)",
            es: "\(trigger), se expande a \(replacement)",
            ru: "\(trigger), разворачивается в \(replacement)"
        )
        if snippet.caseSensitive {
            summary += ", " + String(localized: "Case sensitive")
        }
        return summary
    }
}

// MARK: - Editor Sheet

private struct SnippetEditorSheet: View {
    @ObservedObject var viewModel: SnippetsViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?

    enum Field {
        case trigger, replacement
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(viewModel.isCreatingNew ? String(localized: "New Snippet") : String(localized: "Edit Snippet"))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            VStack(alignment: .leading, spacing: 20) {
                GroupBox(String(localized: "Snippet")) {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "Trigger"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            TextField(String(localized: "e.g. addr"), text: $viewModel.editTrigger)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .focused($focusedField, equals: .trigger)
                                .accessibilityLabel(String(localized: "Trigger"))
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "Replacement"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            TextEditor(text: $viewModel.editReplacement)
                                .font(.body)
                                .frame(height: 100)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(.separator, lineWidth: 1)
                                )
                                .focused($focusedField, equals: .replacement)
                                .accessibilityLabel(String(localized: "Replacement"))
                        }

                        Toggle(String(localized: "Case sensitive"), isOn: $viewModel.editCaseSensitive)
                    }
                    .padding(.vertical, 8)
                }

                GroupBox(String(localized: "Dynamic Placeholders")) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(String(localized: "Click to insert a placeholder:"))
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 16) {
                            PlaceholderTag(
                                placeholder: "{{DATE}}",
                                title: String(localized: "Date"),
                                example: "04.02.2026"
                            ) {
                                viewModel.editReplacement += "{{DATE}}"
                            }
                            PlaceholderTag(
                                placeholder: "{{TIME}}",
                                title: String(localized: "Time"),
                                example: "19:30"
                            ) {
                                viewModel.editReplacement += "{{TIME}}"
                            }
                            PlaceholderTag(
                                placeholder: "{{CLIPBOARD}}",
                                title: String(localized: "Clipboard"),
                                example: String(localized: "Clipboard content")
                            ) {
                                viewModel.editReplacement += "{{CLIPBOARD}}"
                            }
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
            .padding()

            Divider()

            HStack {
                Button(String(localized: "Cancel")) {
                    viewModel.cancelEditing()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button(String(localized: "Save")) {
                    viewModel.saveEditing()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(viewModel.editTrigger.isEmpty || viewModel.editReplacement.isEmpty)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(minWidth: 450, idealWidth: 480, minHeight: 400)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            focusedField = .trigger
        }
    }
}

// MARK: - Placeholder Tag

private struct PlaceholderTag: View {
    let placeholder: String
    let title: String
    let example: String
    let onInsert: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            // A plain button keeps the tag's look and makes it reachable by keyboard and VoiceOver.
            Button(action: onInsert) {
                Text(placeholder)
                    .font(.system(size: 11, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.15))
                    .foregroundStyle(Color.accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help(String(localized: "Click to insert"))
            .accessibilityLabel(localizedAppText(
                "Insert \(title) placeholder",
                de: "Platzhalter „\(title)“ einfügen",
                ja: "\(title)のプレースホルダを挿入",
                zh: "插入\(title)占位符",
                es: "Insertar el marcador \(title)",
                ru: "Вставить заполнитель «\(title)»"
            ))
            .accessibilityHint(placeholder)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2)
                    .fontWeight(.medium)
                Text(String(localized: "e.g.") + " " + example)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(minWidth: 100, alignment: .leading)
    }
}
