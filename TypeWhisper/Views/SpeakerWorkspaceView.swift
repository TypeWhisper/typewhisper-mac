import AppKit
import SwiftUI
import TypeWhisperModuleKit

/// The transcript of a History record by speaker: the speakers in a row at
/// the top, then the conversation as speech bubbles, own speech on the right.
/// The record's detail view owns the model and its player.
struct SpeakerWorkspaceView: View {
    let record: TranscriptionRecord
    let audioURL: URL?
    @ObservedObject var coordinator: SpeakerTranscriptCoordinator
    @ObservedObject var model: SpeakerWorkspaceModel
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var editedParagraph: SpeakerParagraph?
    @State private var textDraft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            SpeakerStrip(
                model: model,
                coordinator: coordinator,
                hasAudio: audioURL != nil
            )
            Divider()
            transcript
        }
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(phases: .down, action: handleKey)
        .onAppear { isFocused = true }
    }

    // MARK: - Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(model.visibleRows) { row in
                        paragraphRow(row)
                            .id(row.id)
                    }
                }
                .frame(maxWidth: 820)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .modifier(FollowPlaybackOnScroll(followsPlayback: $model.followsPlayback))
            .overlay(alignment: .bottom) {
                if !model.followsPlayback, model.playback.isPlaying {
                    Button {
                        model.followsPlayback = true
                        if let id = model.activeParagraphID {
                            withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(id, anchor: .center) }
                        }
                    } label: {
                        Label(String(localized: "speakers.playback.return"), systemImage: "arrow.down.to.line")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.bottom, 10)
                }
            }
            .onChange(of: model.activeParagraphID) { _, id in
                guard model.followsPlayback, model.playback.isPlaying, let id else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
            }
            // A source of Ask History opens the recording at the cited passage.
            .onChange(of: model.revealRequest) { _, request in
                guard let request else { return }
                proxy.scrollTo(request.paragraphID, anchor: .center)
                model.didReveal(request)
            }
            // The transcript may appear only because a source asked for it.
            .onAppear {
                guard let request = model.revealRequest else { return }
                proxy.scrollTo(request.paragraphID, anchor: .center)
                model.didReveal(request)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func paragraphRow(_ row: SpeakerWorkspaceModel.Row) -> some View {
        let paragraph = row.paragraph
        let isSelected = model.selectedTurns.contains(paragraph.turnIndex)
        let isActive = model.activeParagraphID == paragraph.id
        let isOwn = model.isOwnSpeaker(paragraph.speakerID)
        let color = SpeakerBadge.color(for: paragraph.speakerID)
        return HStack(spacing: 0) {
            if isOwn { Spacer(minLength: 72) }
            VStack(alignment: isOwn ? .trailing : .leading, spacing: 3) {
                if row.startsTurn {
                    speakerName(of: paragraph, isOwn: isOwn)
                }

                Group {
                    if isActive {
                        ActiveParagraphWords(
                            highlight: model.wordHighlight,
                            words: model.words(of: paragraph),
                            isPlayable: audioURL != nil
                        ) { play(paragraph, from: $0) }
                    } else {
                        SpeakerParagraphWords(
                            words: model.words(of: paragraph),
                            activeIndex: nil,
                            isPlayable: audioURL != nil
                        ) { play(paragraph, from: $0) }
                    }
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 11)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(bubbleFill(isOwn: isOwn, color: color, isActive: isActive, isSelected: isSelected))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            Color.accentColor.opacity(isSelected ? 1 : isActive ? 0.7 : 0),
                            lineWidth: isSelected ? 2 : 1.5
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                // Clicks beside the words: the padding and the empty rest of a line.
                .onTapGesture { play(paragraph, from: nil) }
                .popover(isPresented: Binding(
                    get: { editedParagraph?.id == paragraph.id },
                    set: { if !$0 { editedParagraph = nil } }
                )) {
                    textEditor(for: paragraph)
                }
                .contextMenu { paragraphMenu(paragraph, startsTurn: row.startsTurn) }

                Text(SpeakerTranscriptPresentation.timestamp(paragraph.start))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isActive ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                    .padding(.horizontal, 10)
            }
            if !isOwn { Spacer(minLength: 72) }
        }
        .padding(.top, row.startsTurn ? 6 : 0)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(paragraphAccessibilityLabel(paragraph))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        // Clicking the words plays them and clicking the name selects the turn; the
        // context menu holds the rest. VoiceOver gets the common ones as actions.
        .accessibilityActions {
            if audioURL != nil {
                Button(String(localized: "speakers.action.playFromHere")) {
                    model.followsPlayback = true
                    model.playback.play(from: paragraph.start)
                }
            }
            Button(isSelected
                ? localizedAppText("Deselect Turn", de: "Wortmeldung abwählen", ja: "発言の選択を解除", zh: "取消选择发言")
                : localizedAppText("Select Turn", de: "Wortmeldung auswählen", ja: "発言を選択", zh: "选择发言")
            ) {
                model.select(turn: paragraph.turnIndex, extending: false, toggling: true)
            }
            if coordinator.hasPremiumAccess {
                Button(String(localized: "speakers.action.editText")) {
                    textDraft = paragraph.text
                    editedParagraph = paragraph
                }
            }
            Button(String(localized: "speakers.filter.show")) {
                model.filteredSpeaker = paragraph.speakerID
            }
        }
    }

    /// Speaker, time and text; a name that is only suggested by voice says so.
    private func paragraphAccessibilityLabel(_ paragraph: SpeakerParagraph) -> String {
        var name = model.name(of: paragraph.speakerID)
        if model.names?.isSuggestion(for: paragraph.speakerID) == true {
            name += " (" + String(localized: "speakers.voice.recognized") + ")"
        }
        return "\(name), \(SpeakerTranscriptPresentation.timestamp(paragraph.start)), \(paragraph.text)"
    }

    /// The speaker above the first bubble of a turn; a click selects the turn.
    private func speakerName(of paragraph: SpeakerParagraph, isOwn: Bool) -> some View {
        HStack(spacing: 5) {
            SpeakerBadge(speakerID: paragraph.speakerID, name: model.names?.displayName(for: paragraph.speakerID))
                .scaleEffect(15.0 / 18.0)
                .frame(width: 15, height: 15)
            Text(model.name(of: paragraph.speakerID))
                .font(.caption.weight(.semibold))
                .foregroundStyle(SpeakerBadge.color(for: paragraph.speakerID))
            if model.names?.isSuggestion(for: paragraph.speakerID) == true {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .contentShape(Rectangle())
        .onTapGesture {
            model.select(
                turn: paragraph.turnIndex,
                extending: NSEvent.modifierFlags.contains(.shift),
                toggling: NSEvent.modifierFlags.contains(.command)
            )
        }
        .help(String(localized: "speakers.select.help"))
    }

    private func bubbleFill(isOwn: Bool, color: Color, isActive: Bool, isSelected: Bool) -> Color {
        if isSelected || isActive { return Color.accentColor.opacity(0.12) }
        return isOwn ? color.opacity(0.16) : Color.primary.opacity(0.06)
    }

    /// Plays from the clicked word, or from the paragraph's start for a click
    /// beside the words.
    private func play(_ paragraph: SpeakerParagraph, from word: SpeakerWorkspaceModel.WordToken?) {
        guard !selectWithModifiers(paragraph), audioURL != nil else { return }
        if let word {
            model.play(from: word)
        } else {
            model.followsPlayback = true
            model.playback.play(from: paragraph.start)
        }
    }

    /// Command- and Shift-clicks select the turn instead of playing.
    private func selectWithModifiers(_ paragraph: SpeakerParagraph) -> Bool {
        let flags = NSEvent.modifierFlags
        guard flags.contains(.command) || flags.contains(.shift) else { return false }
        model.select(
            turn: paragraph.turnIndex,
            extending: flags.contains(.shift),
            toggling: flags.contains(.command)
        )
        return true
    }

    @ViewBuilder
    private func paragraphMenu(_ paragraph: SpeakerParagraph, startsTurn: Bool) -> some View {
        let canCorrect = coordinator.hasPremiumAccess
        let turnIndexes = model.actionTurns(for: paragraph.turnIndex)
        if audioURL != nil {
            Button(String(localized: "speakers.action.playFromHere")) {
                model.playback.play(from: paragraph.start)
            }
            Divider()
        }
        Menu(turnIndexes.count > 1
            ? String(localized: "speakers.action.assignSelection")
            : String(localized: "speakers.action.assign")) {
            ForEach(model.speakerIDs, id: \.self) { speakerID in
                Button(model.name(of: speakerID)) {
                    model.assign(turns: turnIndexes, to: speakerID, undoManager: undoManager)
                }
                .disabled(turnIndexes.count == 1 && speakerID == paragraph.speakerID)
            }
            Divider()
            Button(String(localized: "speakers.action.newSpeaker")) {
                model.assign(turns: turnIndexes, to: nil, undoManager: undoManager)
            }
        }
        .disabled(!canCorrect)
        if !startsTurn {
            Menu(String(localized: "speakers.action.split")) {
                ForEach(model.speakerIDs.filter { $0 != paragraph.speakerID }, id: \.self) { speakerID in
                    Button(model.name(of: speakerID)) {
                        model.split(at: paragraph, to: speakerID, undoManager: undoManager)
                    }
                }
                Divider()
                Button(String(localized: "speakers.action.newSpeaker")) {
                    model.split(at: paragraph, to: nil, undoManager: undoManager)
                }
            }
            .disabled(!canCorrect)
        }
        if let turn = model.turnAtPlayhead, turn.index == paragraph.turnIndex {
            Menu(String(localized: "speakers.action.splitAtPlayhead")) {
                ForEach(model.speakerIDs.filter { $0 != paragraph.speakerID }, id: \.self) { speakerID in
                    Button(model.name(of: speakerID)) {
                        model.splitAtPlayhead(to: speakerID, undoManager: undoManager)
                    }
                }
                Divider()
                Button(String(localized: "speakers.action.newSpeaker")) {
                    model.splitAtPlayhead(to: nil, undoManager: undoManager)
                }
            }
            .disabled(!canCorrect)
        }
        Button(String(localized: "speakers.action.editText")) {
            textDraft = paragraph.text
            editedParagraph = paragraph
        }
        .disabled(!canCorrect)
        Divider()
        Button(String(localized: "speakers.filter.show")) {
            model.filteredSpeaker = paragraph.speakerID
        }
        if !canCorrect {
            Divider()
            Button(String(localized: "speakers.premium.required")) {
                SettingsNavigationCoordinator.shared.navigate(to: .premium)
            }
        }
    }

    private func textEditor(for paragraph: SpeakerParagraph) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            TextEditor(text: $textDraft)
                .font(.body)
                .frame(width: 420, height: 140)
                .accessibilityLabel(String(localized: "speakers.action.editText"))
            HStack {
                Button(String(localized: "Cancel")) { editedParagraph = nil }
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    model.edit(paragraph, text: textDraft, undoManager: undoManager)
                    editedParagraph = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
    }

    // MARK: - Keyboard

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        // Key presses in a text field, such as a speaker's name, reach this
        // handler first; they belong to the text.
        guard editedParagraph == nil, !Self.isEditingText else { return .ignored }
        let playback = model.playback
        switch press.key {
        case .space:
            playback.togglePlayPause()
        case .leftArrow:
            press.modifiers.contains(.option) ? model.playTurn(offset: -1) : playback.skip(by: -5)
        case .rightArrow:
            press.modifiers.contains(.option) ? model.playTurn(offset: 1) : playback.skip(by: 5)
        case .upArrow where press.modifiers.contains(.command):
            playback.stepRate(by: 1)
        case .downArrow where press.modifiers.contains(.command):
            playback.stepRate(by: -1)
        case .escape:
            guard !model.selectedTurns.isEmpty || model.filteredSpeaker != nil else { return .ignored }
            model.selectedTurns = []
            model.filteredSpeaker = nil
        default:
            // 1–9 give the selected turns to that speaker.
            guard press.modifiers.isEmpty,
                  let number = Int(press.characters), (1...9).contains(number),
                  !model.selectedTurns.isEmpty,
                  coordinator.hasPremiumAccess,
                  model.speakerIDs.indices.contains(number - 1) else { return .ignored }
            model.assign(
                turns: model.selectedTurns.sorted(),
                to: model.speakerIDs[number - 1],
                undoManager: undoManager
            )
        }
        return .handled
    }

    private static var isEditingText: Bool {
        NSApp.keyWindow?.firstResponder is NSText
    }
}

/// Stops following playback when the user scrolls the transcript.
private struct FollowPlaybackOnScroll: ViewModifier {
    @Binding var followsPlayback: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.onScrollPhaseChange { _, phase in
                if phase == .interacting || phase == .tracking { followsPlayback = false }
            }
        } else {
            content
        }
    }
}

// MARK: - Inspector

/// The speakers of the recording as a row above the transcript. A speaker
/// opens its details: name, share, solo and mute, merging, voice.
private struct SpeakerStrip: View {
    @ObservedObject var model: SpeakerWorkspaceModel
    @ObservedObject var coordinator: SpeakerTranscriptCoordinator
    let hasAudio: Bool
    @AppStorage(UserDefaultsKeys.speakerStripCollapsed) private var isCollapsed = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.82)) { isCollapsed.toggle() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    if isCollapsed {
                        HStack(spacing: -5) {
                            ForEach(model.speakerIDs, id: \.self) { speakerID in
                                SpeakerBadge(speakerID: speakerID, name: model.names?.displayName(for: speakerID))
                            }
                        }
                        Text(verbatim: "\(String(localized: "speakers.view.speakers")) · \(model.speakerIDs.count)")
                            .font(.caption)
                    }
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: isCollapsed ? "speakers.strip.show" : "speakers.strip.hide"))
            .accessibilityLabel(String(localized: isCollapsed ? "speakers.strip.show" : "speakers.strip.hide"))
            // The collapsed strip shows the speakers only as initials in colored circles.
            .accessibilityValue(isCollapsed ? model.speakerIDs.map(model.name(of:)).joined(separator: ", ") : "")

            if isCollapsed {
                Spacer(minLength: 0)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(model.speakerIDs.enumerated()), id: \.element) { index, speakerID in
                            SpeakerChip(
                                model: model,
                                speakerID: speakerID,
                                share: model.shares.first { $0.speakerID == speakerID },
                                hasAudio: hasAudio,
                                canCorrect: coordinator.hasPremiumAccess
                            )
                            // The speakers come in from the left, one after the other.
                            .transition(
                                .asymmetric(
                                    insertion: .opacity
                                        .combined(with: .offset(x: -14))
                                        .animation(reduceMotion ? nil : .easeOut(duration: 0.25).delay(Double(index) * 0.05)),
                                    removal: .opacity
                                )
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }
                .transition(.opacity)
            }

            if model.filteredSpeaker != nil {
                Button(String(localized: "speakers.filter.clear")) { model.filteredSpeaker = nil }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }
}

/// Detects the speakers again, automatically or for a fixed number.
struct SpeakerRedetectMenu: View {
    @ObservedObject var coordinator: SpeakerTranscriptCoordinator
    let record: TranscriptionRecord
    let onDetectAgain: (Int?) -> Void

    var body: some View {
        Menu {
            let startError = coordinator.startError(for: record)
            Section(String(localized: "speakers.count.title")) {
                Button(String(localized: "speakers.count.automatic")) { onDetectAgain(nil) }
                ForEach(coordinator.selectableSpeakerCounts, id: \.self) { count in
                    Button(count.formatted()) { onDetectAgain(count) }
                }
            }
            .disabled(startError != nil)
            if startError == .premiumRequired {
                Button(String(localized: "speakers.premium.required")) {
                    SettingsNavigationCoordinator.shared.navigate(to: .premium)
                }
            }
        } label: {
            Image(systemName: "person.2.badge.gearshape")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(coordinator.stages[record.id] != nil)
        .help(String(localized: "speakers.action.detectAgain"))
        .accessibilityLabel(String(localized: "speakers.action.detectAgain"))
    }
}

/// Copies or exports the transcript with the speakers' names.
struct SpeakerExportMenu: View {
    @ObservedObject var model: SpeakerWorkspaceModel
    let title: String?

    var body: some View {
        Menu {
            Button(String(localized: "speakers.action.copyWithNames")) { model.copyWithNames() }
            Divider()
            ForEach(SpeakerTranscriptExportFormat.allCases) { format in
                Button(format.displayName) { model.export(format, title: title) }
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "speakers.export.title"))
        .accessibilityLabel(String(localized: "speakers.export.title"))
    }
}

/// One speaker in the strip. A click opens the speaker's details.
private struct SpeakerChip: View {
    @ObservedObject var model: SpeakerWorkspaceModel
    let speakerID: String
    let share: SpeakerShare?
    let hasAudio: Bool
    let canCorrect: Bool
    @State private var showsDetails = false
    @State private var isHovered = false

    var body: some View {
        let isFiltered = model.filteredSpeaker == speakerID
        Button {
            showsDetails = true
        } label: {
            HStack(spacing: 6) {
                SpeakerBadge(speakerID: speakerID, name: model.names?.displayName(for: speakerID))
                Text(model.name(of: speakerID))
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let share {
                    Text(share.fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if model.soloedSpeakers.contains(speakerID) {
                    Image(systemName: "headphones").font(.caption2).foregroundStyle(Color.accentColor)
                }
                if model.mutedSpeakers.contains(speakerID) {
                    Image(systemName: "speaker.slash.fill").font(.caption2).foregroundStyle(.secondary)
                }
                if model.voiceState(of: speakerID) == .suggestion {
                    Image(systemName: "waveform.badge.magnifyingglass").font(.caption2).foregroundStyle(.orange)
                }
                if !model.nameSuggestions(for: speakerID).isEmpty {
                    Image(systemName: "person.text.rectangle").font(.caption2).foregroundStyle(Color.accentColor)
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 9)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(
                    isFiltered ? Color.accentColor.opacity(0.2) : Color.primary.opacity(isHovered || showsDetails ? 0.12 : 0.06)
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(model.isAudible(speakerID) ? 1 : 0.55)
        .accessibilityLabel(model.name(of: speakerID))
        .accessibilityValue(accessibilityState(isFiltered: isFiltered))
        .accessibilityAddTraits(isFiltered ? .isSelected : [])
        .onHover { isHovered = $0 }
        .onAppear {
            // Screenshots of the user's own speaker open its details.
            guard AppConstants.isScreenshotAutomation,
                  ProcessInfo.processInfo.arguments.contains("--screenshot-own-speaker-details"),
                  model.isMicrophoneSpeaker(speakerID) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { showsDetails = true }
        }
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            SpeakerInspectorRow(
                model: model,
                speakerID: speakerID,
                share: share,
                hasAudio: hasAudio,
                canCorrect: canCorrect
            )
            .frame(width: 270)
            .padding(8)
        }
    }

    /// The share and the headphone, muted and magnifier icons as words.
    private func accessibilityState(isFiltered: Bool) -> String {
        var parts: [String] = []
        if let share {
            parts.append(share.fraction.formatted(.percent.precision(.fractionLength(0))))
        }
        if model.soloedSpeakers.contains(speakerID) {
            parts.append(localizedAppText(
                "Only this speaker plays",
                de: "Nur dieser Sprecher wird abgespielt",
                ja: "この話者のみ再生",
                zh: "仅播放此说话人"
            ))
        }
        if model.mutedSpeakers.contains(speakerID) {
            parts.append(localizedAppText(
                "Skipped in playback",
                de: "Wird bei der Wiedergabe übersprungen",
                ja: "再生時にスキップ",
                zh: "播放时跳过"
            ))
        }
        if model.voiceState(of: speakerID) == .suggestion {
            parts.append(String(localized: "speakers.voice.recognized"))
        }
        if !model.nameSuggestions(for: speakerID).isEmpty {
            parts.append(localizedAppText(
                "Name suggested",
                de: "Name vorgeschlagen",
                ja: "名前の候補あり",
                zh: "有建议的名称",
                es: "Nombre sugerido",
                ru: "Предложенное имя"
            ))
        }
        if isFiltered {
            parts.append(localizedAppText(
                "Only this speaker is shown",
                de: "Nur dieser Sprecher wird angezeigt",
                ja: "この話者のみ表示中",
                zh: "仅显示此说话人"
            ))
        }
        return parts.joined(separator: ", ")
    }
}

private struct SpeakerInspectorRow: View {
    @ObservedObject var model: SpeakerWorkspaceModel
    let speakerID: String
    let share: SpeakerShare?
    let hasAudio: Bool
    let canCorrect: Bool
    @Environment(\.undoManager) private var undoManager
    @State private var nameDraft = ""
    @State private var confirmsEnrollment = false
    @FocusState private var isNameFocused: Bool

    var body: some View {
        let isFiltered = model.filteredSpeaker == speakerID
        let voiceState = model.voiceState(of: speakerID)
        let isSoloed = model.soloedSpeakers.contains(speakerID)
        let isMuted = model.mutedSpeakers.contains(speakerID)
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                SpeakerBadge(speakerID: speakerID, name: model.names?.displayName(for: speakerID))
                TextField(SpeakerTranscriptPresentation.defaultName(for: speakerID), text: $nameDraft)
                    .textFieldStyle(.roundedBorder)
                    .focused($isNameFocused)
                    .onSubmit { commitName() }
                    .onChange(of: isNameFocused) { _, focused in
                        if !focused { commitName() }
                    }
                    .disabled(!canCorrect)
                    .accessibilityLabel(String(localized: "speakers.rename.help"))
                nameMenu
                if voiceState == .linked {
                    Image(systemName: "person.wave.2")
                        .foregroundStyle(.secondary)
                        .help(String(localized: "speakers.voice.linked"))
                        .accessibilityLabel(String(localized: "speakers.voice.linked"))
                } else if voiceState == .outdated {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .help(String(localized: "speakers.voice.outdated"))
                        .accessibilityLabel(String(localized: "speakers.voice.outdated"))
                }
                if let share {
                    Text(share.fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if isNameFocused, canCorrect {
                typedNameCandidates
            }

            if model.isMicrophoneSpeaker(speakerID) {
                Text(String(localized: "speakers.rename.ownNameHelp"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if voiceState == .suggestion {
                VStack(alignment: .leading, spacing: 4) {
                    Label(String(localized: "speakers.voice.recognized"), systemImage: "waveform.badge.magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Button(String(localized: "speakers.voice.confirm")) { model.confirmVoice(of: speakerID) }
                        Button(String(localized: "speakers.voice.reject")) { model.rejectVoice(of: speakerID) }
                    }
                    .controlSize(.small)
                }
            }

            let suggestions = model.nameSuggestions(for: speakerID)
            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(suggestions, id: \.self) { suggestion in
                        nameSuggestion(suggestion)
                    }
                }
            }

            HStack(spacing: 8) {
                if let share {
                    Text(SpeakerTranscriptPresentation.timestamp(share.seconds))
                        .accessibilityLabel(String(localized: "speakers.speakingTime")
                            + ": " + SpeakerTranscriptPresentation.timestamp(share.seconds))
                }
                Spacer(minLength: 4)
                if hasAudio {
                    Group {
                        iconButton("play.circle", help: "speakers.excerpt.play") {
                            model.playExcerpt(of: speakerID)
                        }
                        toggleButton("headphones", isOn: isSoloed, help: "speakers.playback.solo") {
                            model.toggleSolo(speakerID)
                        }
                        toggleButton("speaker.slash.fill", isOn: isMuted, help: "speakers.playback.mute") {
                            model.toggleMute(speakerID)
                        }
                    }
                }
                Menu {
                    Button(String(localized: isFiltered ? "speakers.filter.clear" : "speakers.filter.show")) {
                        model.filteredSpeaker = isFiltered ? nil : speakerID
                    }
                    Menu(String(localized: "speakers.action.merge")) {
                        ForEach(model.speakerIDs.filter { $0 != speakerID }, id: \.self) { other in
                            Button(model.name(of: other)) {
                                model.merge(speakerID, into: other, undoManager: undoManager)
                            }
                        }
                    }
                    .disabled(!canCorrect || model.speakerIDs.count < 2)
                    if voiceState == .canEnroll {
                        Divider()
                        Button(String(localized: "speakers.voice.enroll")) { confirmsEnrollment = true }
                    } else if voiceState == .linked || voiceState == .outdated {
                        Divider()
                        Button(String(localized: "speakers.voice.relearn")) { model.relearnVoice(of: speakerID) }
                            .disabled(!canCorrect)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel(localizedAppText(
                    "More Actions for \(model.name(of: speakerID))",
                    de: "Weitere Aktionen für \(model.name(of: speakerID))",
                    ja: "\(model.name(of: speakerID))のその他の操作",
                    zh: "\(model.name(of: speakerID))的更多操作",
                    es: "Más acciones para \(model.name(of: speakerID))",
                    ru: "Другие действия для «\(model.name(of: speakerID))»"
                ))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.leading, 25)

            if let share {
                GeometryReader { geometry in
                    Capsule()
                        .fill(SpeakerBadge.color(for: speakerID))
                        .frame(width: max(3, geometry.size.width * share.fraction))
                }
                .frame(height: 3)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isFiltered ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .opacity(model.isAudible(speakerID) ? 1 : 0.55)
        .confirmationDialog(
            String.localizedStringWithFormat(String(localized: "speakers.voice.enroll.title"), model.name(of: speakerID)),
            isPresented: $confirmsEnrollment
        ) {
            Button(String(localized: "speakers.voice.enroll.action")) { model.enrollVoice(of: speakerID) }
        } message: {
            Text(String(localized: "speakers.voice.enroll.message"))
        }
        .onAppear { nameDraft = model.names?.displayName(for: speakerID) ?? "" }
        .onChange(of: model.names) { _, names in
            if !isNameFocused { nameDraft = names?.displayName(for: speakerID) ?? "" }
        }
    }

    private func commitName() {
        model.rename(speakerID, to: nameDraft, undoManager: undoManager)
        nameDraft = model.names?.displayName(for: speakerID) ?? ""
    }

    private func choose(_ name: String) {
        nameDraft = name
        commitName()
    }

    /// The meeting's attendees, people with a voice profile and recent names from
    /// earlier recordings, to pick the speaker's name from.
    @ViewBuilder
    private var nameMenu: some View {
        let candidates = model.nameCandidates(for: speakerID)
        if !candidates.isEmpty {
            let help = localizedAppText(
                "Choose a Name",
                de: "Namen auswählen",
                ja: "名前を選択",
                zh: "选择名称",
                es: "Elegir un nombre",
                ru: "Выбрать имя"
            )
            Menu {
                nameSection(
                    localizedAppText(
                        "Meeting Attendees",
                        de: "Teilnehmer des Meetings",
                        ja: "会議の参加者",
                        zh: "会议参与者",
                        es: "Asistentes a la reunión",
                        ru: "Участники встречи"
                    ),
                    candidates.filter { $0.source == .meeting }
                )
                nameSection(String(localized: "speakers.page.tab.people"), candidates.filter { $0.source == .person })
                nameSection(
                    localizedAppText(
                        "Earlier Recordings",
                        de: "Frühere Aufnahmen",
                        ja: "以前の録音",
                        zh: "以前的录音",
                        es: "Grabaciones anteriores",
                        ru: "Предыдущие записи"
                    ),
                    Array(candidates.filter { $0.source == .earlierRecording }.prefix(10))
                )
            } label: {
                Image(systemName: "person.crop.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!canCorrect)
            .help(help)
            .accessibilityLabel(help)
        }
    }

    @ViewBuilder
    private func nameSection(_ title: String, _ candidates: [SpeakerNameCandidate]) -> some View {
        if !candidates.isEmpty {
            Section(title) {
                ForEach(candidates) { candidate in
                    Button(candidate.name) { choose(candidate.name) }
                }
            }
        }
    }

    /// Names that contain what is typed, to finish it with a click.
    @ViewBuilder
    private var typedNameCandidates: some View {
        let typed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidates = typed.isEmpty ? [] : Array(model.nameCandidates(for: speakerID, matching: typed).prefix(4))
        if !candidates.isEmpty {
            let help = localizedAppText(
                "Give the speaker this name",
                de: "Dem Sprecher diesen Namen geben",
                ja: "この名前を話者に付ける",
                zh: "为说话人使用此名称",
                es: "Dar este nombre al hablante",
                ru: "Присвоить это имя говорящему"
            )
            VStack(alignment: .leading, spacing: 3) {
                ForEach(candidates) { candidate in
                    Button {
                        choose(candidate.name)
                    } label: {
                        Label(candidate.name, systemImage: candidate.source.systemImage)
                            .font(.caption)
                    }
                    .buttonStyle(.link)
                    .help(help)
                    .accessibilityHint(help)
                }
            }
            .padding(.leading, 25)
        }
    }

    /// A module's name for the speaker; a click gives the speaker that name.
    private func nameSuggestion(_ suggestion: ModuleSpeakerNameSuggestion) -> some View {
        let help = localizedAppText(
            "Give the speaker this name",
            de: "Dem Sprecher diesen Namen geben",
            ja: "この名前を話者に付ける",
            zh: "为说话人使用此名称",
            es: "Dar este nombre al hablante",
            ru: "Присвоить это имя говорящему"
        )
        return VStack(alignment: .leading, spacing: 1) {
            Button {
                nameDraft = suggestion.name
                commitName()
            } label: {
                Label(suggestion.label, systemImage: suggestion.systemImage)
                    .font(.caption)
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.link)
            .disabled(!canCorrect)
            .help(help)
            .accessibilityHint(help)
            if let detail = suggestion.detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
            }
        }
    }

    private func iconButton(_ systemImage: String, help: String.LocalizationValue, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: systemImage) }
            .buttonStyle(.borderless)
            .help(String(localized: help))
            .accessibilityLabel(String(localized: help))
    }

    private func toggleButton(_ systemImage: String, isOn: Bool, help: String.LocalizationValue, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption2.weight(.bold))
                .frame(width: 20, height: 18)
                .foregroundStyle(isOn ? Color.white : .secondary)
                .background(RoundedRectangle(cornerRadius: 4).fill(isOn ? Color.accentColor : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(String(localized: help))
        .accessibilityLabel(String(localized: help))
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

// MARK: - Words

/// The paragraph being spoken: the only one that redraws for each new word.
private struct ActiveParagraphWords: View {
    @ObservedObject var highlight: SpeakerWordHighlight
    let words: [SpeakerWorkspaceModel.WordToken]
    let isPlayable: Bool
    let onTap: (SpeakerWorkspaceModel.WordToken?) -> Void

    var body: some View {
        SpeakerParagraphWords(words: words, activeIndex: highlight.index, isPlayable: isPlayable, onTap: onTap)
    }
}

/// A paragraph as words that can be played from, with the spoken word marked.
/// One AppKit view draws the whole paragraph: a long recording has many
/// thousand words, and a SwiftUI view for each makes scrolling stutter.
private struct SpeakerParagraphWords: NSViewRepresentable {
    let words: [SpeakerWorkspaceModel.WordToken]
    /// The word being spoken; nil in every paragraph but the active one.
    let activeIndex: Int?
    let isPlayable: Bool
    /// Gets the clicked word, or nil for a click beside the words.
    let onTap: (SpeakerWorkspaceModel.WordToken?) -> Void

    func makeNSView(context: Context) -> SpeakerParagraphTextView {
        SpeakerParagraphTextView()
    }

    func updateNSView(_ view: SpeakerParagraphTextView, context: Context) {
        view.onTap = { index in onTap(index.map { words[$0] }) }
        view.update(words: words, activeIndex: activeIndex, isPlayable: isPlayable)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: SpeakerParagraphTextView, context: Context) -> CGSize? {
        view.size(forWidth: proposal.width ?? .greatestFiniteMagnitude)
    }
}

private final class SpeakerParagraphTextView: NSView {
    var onTap: ((Int?) -> Void)?

    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let container = NSTextContainer(size: .zero)
    private var words: [SpeakerWorkspaceModel.WordToken] = []
    /// Each word's characters, with the space after it.
    private var wordRanges: [NSRange] = []
    private var activeIndex: Int?
    private var hoveredIndex: Int? {
        didSet { if hoveredIndex != oldValue { needsDisplay = true } }
    }
    private var isPlayable = false

    private static let font = NSFont.preferredFont(forTextStyle: .body)
    /// Room around a marked word, as the space between words.
    private static let markInset = CGSize(width: 1.6, height: 1)

    override init(frame: NSRect) {
        super.init(frame: frame)
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    func update(words: [SpeakerWorkspaceModel.WordToken], activeIndex: Int?, isPlayable: Bool) {
        self.isPlayable = isPlayable
        if !isPlayable { hoveredIndex = nil }
        if words != self.words {
            self.words = words
            setText()
        } else if activeIndex == self.activeIndex {
            return
        }
        self.activeIndex = activeIndex
        applyColors()
        needsDisplay = true
    }

    func size(forWidth width: CGFloat) -> CGSize {
        let width = width.isFinite ? width : 100_000
        if container.size.width != width {
            container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        // As wide as the longest line, so a short paragraph makes a small bubble.
        return CGSize(width: min(width, ceil(used.width)), height: ceil(used.height))
    }

    private func setText() {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        var text = ""
        var ranges: [NSRange] = []
        for word in words {
            let start = (text as NSString).length
            text += word.text
            if word.isFollowedBySpace { text += " " }
            ranges.append(NSRange(location: start, length: (text as NSString).length - start))
        }
        wordRanges = ranges
        storage.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: Self.font,
            .paragraphStyle: style,
        ]))
    }

    private func applyColors() {
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: whole)
        if let activeIndex, wordRanges.indices.contains(activeIndex) {
            let current = wordRanges[activeIndex]
            let upcoming = current.upperBound
            if upcoming < storage.length {
                storage.addAttribute(
                    .foregroundColor,
                    value: NSColor.secondaryLabelColor,
                    range: NSRange(location: upcoming, length: storage.length - upcoming)
                )
            }
            storage.addAttribute(.foregroundColor, value: NSColor.white, range: current)
        }
        storage.endEditing()
    }

    override func layout() {
        super.layout()
        _ = size(forWidth: bounds.width)
    }

    override func draw(_ dirtyRect: NSRect) {
        if let activeIndex {
            fillMark(of: activeIndex, with: .controlAccentColor)
        }
        if let hoveredIndex, hoveredIndex != activeIndex {
            fillMark(of: hoveredIndex, with: NSColor.labelColor.withAlphaComponent(0.12))
        }
        let glyphs = layoutManager.glyphRange(for: container)
        layoutManager.drawGlyphs(forGlyphRange: glyphs, at: .zero)
    }

    private func fillMark(of index: Int, with color: NSColor) {
        guard wordRanges.indices.contains(index) else { return }
        var range = wordRanges[index]
        if words[index].isFollowedBySpace { range.length -= 1 }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        color.setFill()
        // A word broken over two lines gets a mark on each.
        layoutManager.enumerateEnclosingRects(
            forGlyphRange: glyphs,
            withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
            in: container
        ) { rect, _ in
            var mark = rect.insetBy(dx: -Self.markInset.width, dy: -Self.markInset.height)
            mark.size.height = min(mark.height, Self.font.boundingRectForFont.height + 2 * Self.markInset.height)
            NSBezierPath(roundedRect: mark, xRadius: 4, yRadius: 4).fill()
        }
    }

    /// The word under `point`, or nil beside the words.
    private func wordIndex(at point: NSPoint) -> Int? {
        guard storage.length > 0 else { return nil }
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            .insetBy(dx: -Self.markInset.width, dy: -Self.markInset.height)
        guard glyphRect.contains(point) else { return nil }
        let character = layoutManager.characterIndexForGlyph(at: glyph)
        return wordRanges.firstIndex { NSLocationInRange(character, $0) }
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        hoveredIndex = isPlayable ? wordIndex(at: convert(event.locationInWindow, from: nil)) : nil
    }

    override func mouseExited(with event: NSEvent) {
        hoveredIndex = nil
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        onTap?(wordIndex(at: point))
    }

    /// The paragraph's context menu comes from SwiftUI; the hosting view
    /// builds it for the clicked location.
    override func menu(for event: NSEvent) -> NSMenu? {
        var ancestor = superview
        while let view = ancestor {
            if let menu = view.menu(for: event), !menu.items.isEmpty { return menu }
            ancestor = view.superview
        }
        return nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

// MARK: - Player

/// The player at the bottom of a History record: who is speaking, the
/// transport with a scrubber in the speakers' colours, and speed and volume.
/// Without detected speakers it plays the recording as a whole.
struct SpeakerPlayerBar: View {
    @ObservedObject var model: SpeakerWorkspaceModel
    @ObservedObject var playback: SpeakerPlaybackController
    let title: String
    /// Offers to show the audio file in the Finder.
    var audioURL: URL?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            layout(showsNowPlaying: true, showsVolume: true)
            layout(showsNowPlaying: true, showsVolume: false)
            layout(showsNowPlaying: false, showsVolume: false)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
        .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    private func layout(showsNowPlaying: Bool, showsVolume: Bool) -> some View {
        HStack(spacing: 16) {
            if showsNowPlaying {
                nowPlaying
                    .frame(width: 180, alignment: .leading)
            }
            transport
                .frame(minWidth: 300, idealWidth: 300, maxWidth: .infinity)
            options(showsVolume: showsVolume, compact: false)
                .fixedSize()
        }
    }

    // MARK: Now playing

    private var nowPlaying: some View {
        let speakerID = model.activeTurnIndex.flatMap { index in
            model.turns.first { $0.index == index }?.speakerID
        }
        return HStack(spacing: 10) {
            Group {
                if let speakerID {
                    SpeakerBadge(speakerID: speakerID, name: model.names?.displayName(for: speakerID))
                        .scaleEffect(30.0 / 18.0)
                } else {
                    Image(systemName: "waveform")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1) {
                Text(speakerID.map(model.name(of:)) ?? title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                if speakerID != nil {
                    Text(title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: speakerID)
        .accessibilityElement(children: .combine)
    }

    // MARK: Transport

    private var transport: some View {
        VStack(spacing: 5) {
            HStack(spacing: 20) {
                if hasTurns {
                    button("backward.end.fill", help: "speakers.playback.previousTurn") { model.playTurn(offset: -1) }
                }
                button("gobackward.5", help: "speakers.playback.back") { playback.skip(by: -5) }
                Button {
                    playback.togglePlayPause()
                } label: {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.primary))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(playback.isPlaying ? String(localized: "Pause") : String(localized: "Play"))
                button("goforward.5", help: "speakers.playback.forward") { playback.skip(by: 5) }
                if hasTurns {
                    button("forward.end.fill", help: "speakers.playback.nextTurn") { model.playTurn(offset: 1) }
                }
            }

            SpeakerTimeline(model: model, playback: playback, clock: playback.clock)
        }
    }

    // MARK: Options

    private var hasTurns: Bool { !model.turns.isEmpty }

    private func options(showsVolume: Bool, compact: Bool) -> some View {
        HStack(spacing: 10) {
            if hasTurns {
                skipSilenceButton(compact: compact)
            }
            rateMenu
            if showsVolume {
                volume
            }
            if let audioURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([audioURL])
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Show in Finder"))
                .accessibilityLabel(String(localized: "Show in Finder"))
            }
        }
    }

    private func skipSilenceButton(compact: Bool) -> some View {
        Button {
            model.skipsSilence.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "forward.frame.fill")
                if !compact {
                    Text(String(localized: "speakers.playback.skipSilence"))
                        .lineLimit(1)
                }
            }
            .font(.caption)
            .foregroundStyle(model.skipsSilence ? Color.white : Color.secondary)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(
                Capsule().fill(model.skipsSilence ? Color.accentColor : Color.primary.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
        .help(String(localized: "speakers.playback.skipSilence"))
        .accessibilityLabel(String(localized: "speakers.playback.skipSilence"))
        .accessibilityAddTraits(model.skipsSilence ? .isSelected : [])
    }

    private var rateMenu: some View {
        Menu {
            ForEach(SpeakerPlaybackController.rates, id: \.self) { rate in
                Button {
                    playback.setRate(rate)
                } label: {
                    if rate == playback.rate {
                        Label(Self.rateTitle(rate), systemImage: "checkmark")
                    } else {
                        Text(Self.rateTitle(rate))
                    }
                }
            }
        } label: {
            Text(Self.rateTitle(playback.rate))
                .font(.caption.monospacedDigit().weight(.medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(String(localized: "speakers.playback.speed"))
        .accessibilityLabel(String(localized: "speakers.playback.speed"))
        .accessibilityValue(Self.rateTitle(playback.rate))
    }

    private var volume: some View {
        HStack(spacing: 4) {
            Image(systemName: playback.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Slider(value: $playback.volume, in: 0...1)
                .controlSize(.mini)
                .frame(width: 64)
                .accessibilityLabel(String(localized: "speakers.playback.volume"))
        }
    }

    private static func rateTitle(_ rate: Float) -> String {
        rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private func button(_ systemImage: String, help: String.LocalizationValue, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .help(String(localized: help))
        .accessibilityLabel(String(localized: help))
    }
}

/// Elapsed time, scrubber and remaining time: the part of the player that
/// follows the playback position.
private struct SpeakerTimeline: View {
    @ObservedObject var model: SpeakerWorkspaceModel
    @ObservedObject var playback: SpeakerPlaybackController
    @ObservedObject var clock: SpeakerPlaybackClock

    var body: some View {
        let elapsed = SpeakerTranscriptPresentation.timestamp(clock.time)
        let remaining = SpeakerTranscriptPresentation.timestamp(max(0, playback.duration - clock.time))
        HStack(spacing: 8) {
            Text(elapsed)
                .frame(width: 46, alignment: .trailing)
                .accessibilityLabel(localizedAppText(
                    "\(elapsed) elapsed",
                    de: "\(elapsed) abgespielt",
                    ja: "経過 \(elapsed)",
                    zh: "已播放 \(elapsed)",
                    es: "\(elapsed) transcurrido",
                    ru: "Прошло: \(elapsed)"
                ))
            SpeakerScrubber(model: model, playback: playback, time: clock.time)
            Text("-" + remaining)
                .frame(width: 50, alignment: .leading)
                .accessibilityLabel(localizedAppText(
                    "\(remaining) remaining",
                    de: "Noch \(remaining)",
                    ja: "残り \(remaining)",
                    zh: "剩余 \(remaining)",
                    es: "\(remaining) restante",
                    ru: "Осталось: \(remaining)"
                ))
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

/// The playback position over the whole recording. Each turn has its
/// speaker's colour; what has played is filled in.
private struct SpeakerScrubber: View {
    @ObservedObject var model: SpeakerWorkspaceModel
    @ObservedObject var playback: SpeakerPlaybackController
    let time: TimeInterval

    @State private var hoverX: CGFloat?
    @State private var isDragging = false

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let duration = max(playback.duration, model.turns.last?.end ?? 0, 0.001)
            let progress = min(max(time / duration, 0), 1)
            let isExpanded = hoverX != nil || isDragging

            ZStack(alignment: .leading) {
                Canvas { context, size in
                    context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.primary.opacity(0.1)))
                    let played = size.width * progress
                    if model.turns.isEmpty {
                        context.fill(
                            Path(CGRect(x: 0, y: 0, width: played, height: size.height)),
                            with: .color(.primary.opacity(0.55))
                        )
                    }
                    for turn in model.turns {
                        let x = size.width * turn.start / duration
                        let turnWidth = max(1, size.width * (turn.end - turn.start) / duration)
                        let color = SpeakerBadge.color(for: turn.speakerID)
                        let isAudible = model.isAudible(turn.speakerID)
                        context.fill(
                            Path(CGRect(x: x, y: 0, width: turnWidth, height: size.height)),
                            with: .color(color.opacity(isAudible ? 0.32 : 0.1))
                        )
                        if x < played {
                            context.fill(
                                Path(CGRect(x: x, y: 0, width: min(turnWidth, played - x), height: size.height)),
                                with: .color(color.opacity(isAudible ? 1 : 0.3))
                            )
                        }
                    }
                }
                .frame(height: isExpanded ? 9 : 5)
                .clipShape(Capsule())

                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.35), radius: 1.5, y: 0.5)
                    .frame(width: 12, height: 12)
                    .offset(x: width * progress - 6)
                    .opacity(isExpanded ? 1 : 0)
            }
            .frame(width: width, alignment: .leading)
            .frame(maxHeight: .infinity)
            // Above the bar, centred on the pointer, without taking part in the layout.
            .overlay(alignment: .topLeading) {
                if let hoverX {
                    Text(hint(at: duration * min(max(hoverX / width, 0), 1)))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.thickMaterial))
                        .fixedSize()
                        .position(x: hoverX, y: -9)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hoverX = point.x
                case .ended: hoverX = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDragging = true
                        hoverX = min(max(value.location.x, 0), width)
                        model.followsPlayback = true
                        playback.seek(to: duration * min(max(value.location.x / width, 0), 1))
                    }
                    .onEnded { _ in isDragging = false }
            )
            .animation(.easeOut(duration: 0.12), value: isExpanded)
        }
        .frame(height: 16)
        .accessibilityElement()
        .accessibilityLabel(String(localized: "speakers.timeline.title"))
        // The turns are colored by speaker; the value names who speaks at the position.
        .accessibilityValue(accessibilityPosition)
        .accessibilityAdjustableAction { direction in
            playback.skip(by: direction == .increment ? 5 : -5)
        }
    }

    private var accessibilityPosition: String {
        let stamp = SpeakerTranscriptPresentation.timestamp(time)
        let total = SpeakerTranscriptPresentation.timestamp(max(playback.duration, model.turns.last?.end ?? 0))
        let position = localizedAppText(
            "\(stamp) of \(total)",
            de: "\(stamp) von \(total)",
            ja: "\(total)中 \(stamp)",
            zh: "\(stamp)/\(total)",
            es: "\(stamp) de \(total)",
            ru: "\(stamp) из \(total)"
        )
        guard let turn = SpeakerTranscriptPresentation.spokenTurn(in: model.turns, at: time) else { return position }
        return position + ", " + model.name(of: turn.speakerID)
    }

    /// The time under the pointer and who speaks there.
    private func hint(at time: TimeInterval) -> String {
        let stamp = SpeakerTranscriptPresentation.timestamp(time)
        guard let turn = SpeakerTranscriptPresentation.spokenTurn(in: model.turns, at: time) else { return stamp }
        return stamp + " · " + model.name(of: turn.speakerID)
    }
}

private extension SpeakerNameCandidate.Source {
    var systemImage: String {
        switch self {
        case .meeting: "calendar"
        case .person: "person.wave.2"
        case .earlierRecording: "clock.arrow.circlepath"
        }
    }
}
