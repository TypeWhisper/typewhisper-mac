import SwiftUI
import TypeWhisperPluginSDK

enum LanguageSelectionHintBehavior: Equatable {
    case unknown
    case acceptsHints
    /// The engine takes one language; a language detection plugin picks it from the selection.
    case detectsSpokenLanguage
    case firstSelectedFallback

    @MainActor
    init(engine: TranscriptionEnginePlugin?) {
        guard let engine else {
            self = .unknown
            return
        }
        if engine.acceptsLanguageHints {
            self = .acceptsHints
        } else if PluginManager.shared?.spokenLanguageIdentificationProviders.isEmpty == false {
            self = .detectsSpokenLanguage
        } else {
            self = .firstSelectedFallback
        }
    }
}

/// How "auto-detect" works for an engine that cannot detect the spoken language itself.
enum LanguageAutoDetectionBehavior: Equatable {
    case engineDetects
    /// A language detection plugin picks among the engine's languages. When it is unsure, the
    /// engine gets the user's preferred macOS language or, with `preferredLanguageFallback` false,
    /// keeps its own default.
    case detectedByPlugin(preferredLanguageFallback: Bool)
    /// No plugin picks the language; the engine gets the user's preferred macOS language or, with
    /// `preferredLanguageFallback` false, keeps its own default.
    case unavailable(preferredLanguageFallback: Bool)

    @MainActor
    init(engine: TranscriptionEnginePlugin?) {
        guard let engine = engine as? HostLanguageDetectionEnginePlugin,
              !engine.languagesForHostDetection.isEmpty else {
            self = .engineDetects
            return
        }
        let fallback = ModelManagerService.fallsBackToPreferredLanguage(engine)
        self = PluginManager.shared?.spokenLanguageIdentificationProviders.isEmpty == false
            ? .detectedByPlugin(preferredLanguageFallback: fallback)
            : .unavailable(preferredLanguageFallback: fallback)
    }
}

struct LanguageSelectionEditor: View {
    private enum SelectionMode: Hashable {
        case inheritGlobal
        case auto
        case restricted
    }

    @Binding var selection: LanguageSelection
    let availableLanguages: [(code: String, name: String)]
    var nilBehavior: LanguageSelectionNilBehavior = .auto
    var inheritTitle: String? = nil
    var autoTitle: String = localizedAppText("Auto-detect all languages", de: "Alle Sprachen automatisch erkennen")
    var restrictedTitle: String = localizedAppText("Restrict detection to selected languages", de: "Erkennung auf ausgewählte Sprachen beschränken")
    var hintBehavior: LanguageSelectionHintBehavior = .unknown
    var autoDetectionBehavior: LanguageAutoDetectionBehavior = .engineDetects

    @State private var isPickerPresented = false
    @State private var searchQuery = ""
    @State private var pendingRestrictedSelection = false
    @State private var dropTargetedCode: String?

    private var mode: SelectionMode {
        if pendingRestrictedSelection {
            return .restricted
        }

        switch selection {
        case .inheritGlobal:
            return .inheritGlobal
        case .auto:
            return .auto
        case .exact, .hints:
            return .restricted
        }
    }

    private var filteredLanguages: [(code: String, name: String)] {
        guard !searchQuery.isEmpty else { return availableLanguages }
        return availableLanguages.filter {
            localizedAppLanguageSearchTerms(for: $0.code, preferredDisplayName: $0.name)
                .contains(where: { $0.localizedCaseInsensitiveContains(searchQuery) })
        }
    }

    private var featuredLanguages: [(code: String, name: String)] {
        let rankedLanguages: [(rank: Int, language: (code: String, name: String))] = filteredLanguages.compactMap { language in
                guard let rank = featuredAppLanguageRank(for: language.code) else { return nil }
                return (rank: rank, language: language)
            }
        return rankedLanguages.sorted {
                if $0.rank != $1.rank { return $0.rank < $1.rank }
                return $0.language.name.localizedCaseInsensitiveCompare($1.language.name) == .orderedAscending
            }
            .map(\.language)
    }

    private var nonFeaturedLanguages: [(code: String, name: String)] {
        let featuredCodes = Set(featuredLanguages.map(\.code))
        return filteredLanguages.filter { !featuredCodes.contains($0.code) }
    }

    private var showsFeaturedSection: Bool {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !featuredLanguages.isEmpty
    }

    private var autoHelpText: String? {
        switch autoDetectionBehavior {
        case .engineDetects:
            return nil
        case .detectedByPlugin(preferredLanguageFallback: false):
            return localizedAppText("This engine cannot detect the language itself. The Language Detection plugin picks it from the engine's languages.", de: "Diese Engine erkennt die Sprache nicht selbst. Das Plugin „Language Detection“ wählt sie aus den Sprachen der Engine.")
        case .detectedByPlugin(preferredLanguageFallback: true):
            return localizedAppText("This engine cannot detect the language itself. The Language Detection plugin picks it from the engine's languages. When the plugin is unsure, the engine uses the first of your preferred macOS languages it supports.", de: "Diese Engine erkennt die Sprache nicht selbst. Das Plugin „Language Detection“ wählt sie aus den Sprachen der Engine. Ist das Plugin unsicher, verwendet die Engine die erste deiner bevorzugten macOS-Sprachen, die sie unterstützt.")
        case .unavailable(preferredLanguageFallback: false):
            return localizedAppText("This engine cannot detect the language itself. Select its language, or enable the Language Detection plugin.", de: "Diese Engine erkennt die Sprache nicht selbst. Wähle ihre Sprache aus oder aktiviere das Plugin „Language Detection“.")
        case .unavailable(preferredLanguageFallback: true):
            return localizedAppText("This engine cannot detect the language itself. It uses the first of your preferred macOS languages it supports. Select its language, or enable the Language Detection plugin.", de: "Diese Engine erkennt die Sprache nicht selbst. Sie verwendet die erste deiner bevorzugten macOS-Sprachen, die sie unterstützt. Wähle ihre Sprache aus oder aktiviere das Plugin „Language Detection“.")
        }
    }

    private var selectedCodes: [String] {
        selection.selectedCodes
    }

    private var restrictedHelpText: String? {
        guard selectedCodes.count > 1 else { return nil }

        switch hintBehavior {
        case .acceptsHints:
            return localizedAppText("This engine uses the ordered list as language hints.", de: "Diese Engine verwendet die sortierte Liste als Sprachhinweise.")
        case .detectsSpokenLanguage:
            return localizedAppText("This engine takes one language. The Language Detection plugin picks the one you speak from this list. When the plugin is unsure or hears no speech, the engine uses #1.", de: "Diese Engine nimmt nur eine Sprache. Das Plugin „Language Detection“ wählt daraus die Sprache, die du sprichst. Ist das Plugin unsicher oder hört es keine Sprache, verwendet die Engine Nr. 1.")
        case .firstSelectedFallback:
            return localizedAppText("This engine does not support multiple language hints. It will use #1 as the spoken language. The Language Detection plugin can pick the one you speak instead.", de: "Diese Engine unterstützt nicht mehrere Sprachhinweise. Sie verwendet Nr. 1 als gesprochene Sprache. Das Plugin „Language Detection“ kann stattdessen die Sprache wählen, die du sprichst.")
        case .unknown:
            return localizedAppText("Engines that support language hints use this ordered list. Other engines use #1 as the spoken language.", de: "Engines mit Sprachhinweisen verwenden diese sortierte Liste. Andere Engines verwenden Nr. 1 als gesprochene Sprache.")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let inheritTitle {
                modeButton(
                    title: inheritTitle,
                    subtitle: localizedAppText("Use the global spoken language setting for this context.", de: "Verwende die globale Einstellung für die gesprochene Sprache in diesem Kontext."),
                    mode: .inheritGlobal
                )
            }

            modeButton(
                title: autoTitle,
                subtitle: localizedAppText("Let the engine detect the spoken language without restrictions.", de: "Lass die Engine die gesprochene Sprache ohne Einschränkungen erkennen."),
                mode: .auto
            )

            if mode == .auto, let autoHelpText {
                Text(autoHelpText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            modeButton(
                title: restrictedTitle,
                subtitle: localizedAppText("Improve detection by limiting it to one or more expected languages.", de: "Verbessere die Erkennung, indem du sie auf eine oder mehrere erwartete Sprachen beschränkst."),
                mode: .restricted
            )

            if mode == .restricted {
                HStack(spacing: 8) {
                    Button {
                        isPickerPresented = true
                    } label: {
                        Label(
                            selectedCodes.isEmpty
                                ? localizedAppText("Select languages", de: "Sprachen auswählen")
                                : "\(localizedAppText("Selected:", de: "Ausgewählt:")) \(selectedCodes.count)",
                            systemImage: "plus.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                }

                if selectedCodes.isEmpty {
                    Text(localizedAppText("No languages selected yet.", de: "Noch keine Sprachen ausgewählt."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    selectedLanguageChips

                    if let restrictedHelpText {
                        Text(restrictedHelpText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .popover(isPresented: $isPickerPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                TextField(localizedAppText("Search languages", de: "Sprachen suchen"), text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(localizedAppText("Search languages", de: "Sprachen suchen", ja: "言語を検索", zh: "搜索语言"))

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if showsFeaturedSection {
                            ForEach(featuredLanguages, id: \.code) { language in
                                languageRow(language)
                            }

                            if !nonFeaturedLanguages.isEmpty {
                                Divider()
                                    .padding(.vertical, 4)
                            }
                        }

                        ForEach(showsFeaturedSection ? nonFeaturedLanguages : filteredLanguages, id: \.code) { language in
                            languageRow(language)
                        }
                    }
                }
                .frame(width: 320, height: 240)
            }
            .padding(10)
        }
    }

    private func modeButton(title: String, subtitle: String, mode targetMode: SelectionMode) -> some View {
        Button {
            setMode(targetMode)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: mode == targetMode ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(mode == targetMode ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .buttonStyle(.plain)
        // The filled radio circle is the only visual cue for the chosen mode.
        .accessibilityAddTraits(mode == targetMode ? .isSelected : [])
    }

    private var selectedLanguageChips: some View {
        FlowLayout(spacing: 4) {
            ForEach(Array(selectedCodes.enumerated()), id: \.element) { index, code in
                LanguageChip(
                    priority: index + 1,
                    code: code,
                    title: localizedAppLanguageName(for: code),
                    isDropTargeted: dropTargetedCode == code,
                    canMoveEarlier: index > 0,
                    canMoveLater: index < selectedCodes.count - 1,
                    moveEarlierAction: { moveCode(code, by: -1) },
                    moveLaterAction: { moveCode(code, by: 1) },
                    removeAction: { removeCode(code) },
                    dropAction: { droppedCode in moveDroppedCode(droppedCode, onto: code) },
                    dropTargetAction: { isTargeted in
                        dropTargetedCode = isTargeted ? code : (dropTargetedCode == code ? nil : dropTargetedCode)
                    }
                )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localizedAppText(
            "Selected languages",
            de: "Ausgewählte Sprachen",
            ja: "選択した言語",
            zh: "已选语言"
        ))
    }

    private func setMode(_ newMode: SelectionMode) {
        switch newMode {
        case .inheritGlobal:
            pendingRestrictedSelection = false
            selection = .inheritGlobal
        case .auto:
            pendingRestrictedSelection = false
            selection = .auto
        case .restricted:
            if selectedCodes.isEmpty {
                pendingRestrictedSelection = true
                isPickerPresented = true
            } else {
                pendingRestrictedSelection = false
                applySelection(for: selectedCodes)
            }
        }
    }

    private func toggleCode(_ code: String) {
        var codes = selectedCodes
        if let index = codes.firstIndex(of: code) {
            codes.remove(at: index)
        } else {
            codes.append(code)
        }
        applySelection(for: codes)
    }

    private func removeCode(_ code: String) {
        applySelection(for: selectedCodes.filter { $0 != code })
    }

    private func moveCode(_ code: String, by offset: Int) {
        selection = selection.withSelectedCodeMoved(code, by: offset, nilBehavior: nilBehavior)
    }

    private func moveDroppedCode(_ code: String, onto targetCode: String) -> Bool {
        let moved = selection.withSelectedCodeMoved(code, droppedOn: targetCode, nilBehavior: nilBehavior)
        guard moved != selection else { return false }
        selection = moved
        return true
    }

    private func applySelection(for codes: [String]) {
        guard !codes.isEmpty else {
            pendingRestrictedSelection = true
            selection = nilBehavior == .inheritGlobal ? .inheritGlobal : .auto
            return
        }
        pendingRestrictedSelection = false
        selection = selection.withSelectedCodes(codes, nilBehavior: nilBehavior)
    }

    private func languageRow(_ language: (code: String, name: String)) -> some View {
        let isSelected = selectedCodes.contains(language.code)

        return Button {
            toggleCode(language.code)
        } label: {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                LanguageCodeBadge(code: language.code)
                Text(language.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The badge repeats the name, and the check circle is the only cue for the selection.
        .accessibilityLabel(language.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct LanguageChip: View {
    let priority: Int
    let code: String
    let title: String
    let isDropTargeted: Bool
    let canMoveEarlier: Bool
    let canMoveLater: Bool
    let moveEarlierAction: () -> Void
    let moveLaterAction: () -> Void
    let removeAction: () -> Void
    let dropAction: (String) -> Bool
    let dropTargetAction: (Bool) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("\(priority)")
                .font(.caption2.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .background {
                    Circle()
                        .fill(Color.primary.opacity(0.06))
                }
                .accessibilityHidden(true)
            LanguageCodeBadge(code: code)
                .accessibilityHidden(true)
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .accessibilityLabel(localizedAppText(
                    "\(title), position \(priority)",
                    de: "\(title), Position \(priority)",
                    ja: "\(title)、\(priority)番目",
                    zh: "\(title)，第 \(priority) 位",
                    es: "\(title), posición \(priority)",
                    ru: "\(title), позиция \(priority)"
                ))
                .accessibilityActions {
                    if canMoveEarlier {
                        Button(String(localized: "Move Up"), action: moveEarlierAction)
                    }
                    if canMoveLater {
                        Button(String(localized: "Move Down"), action: moveLaterAction)
                    }
                    Button(String(localized: "Remove"), action: removeAction)
                }
            Button(action: moveEarlierAction) {
                Image(systemName: "chevron.left")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!canMoveEarlier)
            .help(localizedAppText("Move earlier", de: "Nach vorne verschieben", ja: "前に移動", zh: "前移"))
            .accessibilityLabel(localizedAppText(
                "Move \(title) earlier",
                de: "\(title) nach vorne verschieben",
                ja: "\(title)を前に移動",
                zh: "将 \(title) 前移",
                es: "Mover \(title) antes",
                ru: "Переместить «\(title)» выше"
            ))

            Button(action: moveLaterAction) {
                Image(systemName: "chevron.right")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(!canMoveLater)
            .help(localizedAppText("Move later", de: "Nach hinten verschieben", ja: "後ろに移動", zh: "后移"))
            .accessibilityLabel(localizedAppText(
                "Move \(title) later",
                de: "\(title) nach hinten verschieben",
                ja: "\(title)を後ろに移動",
                zh: "将 \(title) 后移",
                es: "Mover \(title) después",
                ru: "Переместить «\(title)» ниже"
            ))

            Button(action: removeAction) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Remove"))
            .accessibilityLabel(String(localized: "Remove \(title)"))
        }
        .padding(.leading, 7)
        .padding(.trailing, 9)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isDropTargeted ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.08), lineWidth: 1)
        }
        .draggable(code)
        .dropDestination(for: String.self) { droppedCodes, _ in
            guard let droppedCode = droppedCodes.first else { return false }
            return dropAction(droppedCode)
        } isTargeted: { targeted in
            dropTargetAction(targeted)
        }
    }
}

struct LanguageCodeBadge: View {
    let code: String

    private var descriptor: LocalizedAppLanguageBadgeDescriptor {
        localizedAppLanguageBadgeDescriptor(for: code)
    }

    var body: some View {
        Text(descriptor.text)
            .font(.system(.caption2, design: .monospaced).weight(.bold))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 7)
        .frame(minWidth: 34, maxWidth: 72, minHeight: 18)
        .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(descriptor.accessibilityLabel)
    }
}

/// The Transcribe or Translate picker. For an engine that translates into more than English,
/// Translate names the chosen target and a second picker chooses it.
struct TranscriptionTaskPicker: View {
    @Binding var task: TranscriptionTask
    @Binding var translationTarget: String
    /// The model's translation targets; empty when it translates to English only.
    let translationTargets: [String]
    /// A fixed width for each picker, for a row of controls.
    var pickerWidth: CGFloat? = nil

    private var resolvedTarget: String? {
        TranscriptionTranslationTarget.resolve(translationTarget, among: translationTargets)
    }

    var body: some View {
        Picker(String(localized: "Task"), selection: $task) {
            ForEach(TranscriptionTask.allCases) { task in
                Text(task.displayName(translationTarget: resolvedTarget)).tag(task)
            }
        }
        .frame(width: pickerWidth)

        if task == .translate, let resolvedTarget {
            Picker(String(localized: "Target language"), selection: Binding(
                get: { resolvedTarget },
                set: { translationTarget = $0 }
            )) {
                ForEach(
                    localizedAppLanguageOptions(for: translationTargets)
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending },
                    id: \.code
                ) { option in
                    Text(option.name).tag(option.code)
                }
            }
            .frame(width: pickerWidth)
        }
    }
}
