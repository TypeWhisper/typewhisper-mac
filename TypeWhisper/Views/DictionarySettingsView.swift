import SwiftUI
import TypeWhisperPluginSDK

private func dictionaryReplacementDisplayText(_ replacement: String) -> String {
    replacement.isEmpty ? "\"\"" : replacement
}

/// Spoken stand-in for the arrow between wrong and correct text.
private var dictionaryReplacedWithText: String {
    localizedAppText("replaced with", de: "ersetzt durch", ja: "置き換え先", zh: "替换为")
}

/// Spoken form of a correction ("teh, replaced with the"); the strikethrough and arrow are visual only.
private func dictionaryCorrectionAccessibilityText(original: String, replacement: String) -> String {
    guard !replacement.isEmpty else {
        return localizedAppText(
            "\(original), removed",
            de: "\(original), wird entfernt",
            ja: "\(original)、削除",
            zh: "\(original)，删除",
            es: "\(original), se elimina",
            ru: "Удалено: \(original)"
        )
    }
    return localizedAppText(
        "\(original), replaced with \(replacement)",
        de: "\(original), ersetzt durch \(replacement)",
        ja: "\(original)を\(replacement)に置き換え",
        zh: "\(original)，替换为\(replacement)",
        es: "\(original), reemplazado por \(replacement)",
        ru: "«\(original)» заменено на «\(replacement)»"
    )
}

private func dictionaryBoostingAccessibilityText(label: String, value: String) -> String {
    let setting = value.isEmpty ? label : "\(label) \(value)"
    return localizedAppText(
        "Boosting: \(setting)",
        de: "Boosting: \(setting)",
        ja: "認識の優先度調整: \(setting)",
        zh: "增强：\(setting)",
        es: "Refuerzo: \(setting)",
        ru: "Приоритетные слова: \(setting)"
    )
}

/// One sentence for a dictionary entry card: type, text, and every badge as words.
private func dictionaryEntryAccessibilitySummary(_ row: DictionaryEntryRow, includesType: Bool = true) -> String {
    var parts: [String] = []
    if includesType {
        parts.append(row.type.displayName)
    }
    if row.type == .correction, let replacement = row.replacement {
        parts.append(dictionaryCorrectionAccessibilityText(original: row.original, replacement: replacement))
    } else {
        parts.append(row.original)
        parts.append(dictionaryBoostingAccessibilityText(
            label: row.termBoostingLabel,
            value: row.formattedCtcMinSimilarity
        ))
    }
    if row.isRegex {
        parts.append(String(localized: "Regular expression"))
    }
    if row.caseSensitive {
        parts.append(String(localized: "Case sensitive"))
    }
    if row.source == .autoLearned {
        parts.append(String(localized: "Auto-learned"))
    } else if row.source == .contacts {
        parts.append(String(localized: "From Contacts"))
    }
    return parts.joined(separator: ", ")
}

struct DictionarySettingsView: View {
    @ObservedObject private var viewModel = DictionaryViewModel.shared
    @ObservedObject private var termPackRegistryService: TermPackRegistryService
    @ObservedObject private var pluginManager: PluginManager
    @ObservedObject private var trainingService = ServiceContainer.shared.dictionaryTrainingService
    @ObservedObject private var settingsNavigation = SettingsNavigationCoordinator.shared
    /// What the list has selected. The list writes it during view updates, when the view model
    /// must not publish a change, so the two are matched afterwards.
    @State private var listSelection: Set<DictionaryListRowID> = []
    @State private var isTrainingPresented = false
    @State private var isAppImportPresented = false
    @State private var isContactsImportPresented = false

    init() {
        _termPackRegistryService = ObservedObject(wrappedValue: TermPackRegistryService.shared)
        _pluginManager = ObservedObject(wrappedValue: PluginManager.shared)
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(String(localized: "Dictionary"))
            Divider()

            if settingsNavigation.dictionaryPart == .learning {
                SettingsPremiumPart(
                    backTitle: String(localized: "Dictionary"),
                    onBack: { settingsNavigation.dictionaryPart = .dictionary }
                ) {
                    PremiumCorrectionLearningSettingsView(
                        licenseService: .shared,
                        premiumAccount: ServiceContainer.shared.premiumAccountService,
                        correctionLearningService: ServiceContainer.shared.targetAppCorrectionLearningService,
                        onManageAccess: { PremiumSettingsWindowManager.shared.present(.access) }
                    )
                }
            } else {
                dictionaryPart
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Coming back to the page later starts on the page itself.
        .onDisappear {
            settingsNavigation.dictionaryPart = .dictionary
            viewModel.clearTermsSettingSuggestion()
            viewModel.selectedRowIDs = []
        }
    }

    private var dictionaryPart: some View {
        VStack(spacing: 0) {
            #if !APPSTORE
            PremiumActiveFeatureOverview.link(to: .correctionLearning)
                .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
                .padding(.vertical, 12)
            #endif

            dictionaryHeader

            if viewModel.filterTab == .termPacks {
                termPacksView
            } else if viewModel.entries.isEmpty {
                emptyState
            } else {
                dictionarySearchField
                dictionaryEntriesView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .sheet(isPresented: $viewModel.isEditing) {
            DictionaryEditorSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $isAppImportPresented) {
            AppVocabularyImportSheet(destination: .dictionary)
        }
        .sheet(isPresented: $isContactsImportPresented) {
            ContactsDictionaryImportSheet(
                service: ServiceContainer.shared.contactsDictionaryImportService,
                dictionaryViewModel: viewModel
            )
        }
        .sheet(isPresented: $isTrainingPresented, onDismiss: {
            Task { await trainingService.cancel() }
        }) {
            DictionaryTrainingSheet(
                service: trainingService,
                dismiss: { isTrainingPresented = false }
            )
        }
        .onChange(of: trainingService.summary?.addedTerm) { _, addedTerm in
            if addedTerm == true {
                viewModel.suggestTermsSettingIfNeeded(afterAdding: .term)
            }
        }
        .alert(String(localized: "Error"), isPresented: Binding(
            get: { viewModel.error != nil },
            set: { if !$0 { viewModel.clearError() } }
        )) {
            Button(String(localized: "OK")) { viewModel.clearError() }
        } message: {
            Text(viewModel.error ?? "")
        }
        .alert(String(localized: "Import Complete"), isPresented: Binding(
            get: { viewModel.importMessage != nil },
            set: { if !$0 { viewModel.clearImportMessage() } }
        )) {
            Button(String(localized: "OK")) { viewModel.clearImportMessage() }
        } message: {
            Text(viewModel.importMessage ?? "")
        }
        .alert(
            resetConfirmationTitle,
            isPresented: Binding(
                get: { viewModel.pendingResetRequest != nil },
                set: { if !$0 { viewModel.cancelReset() } }
            )
        ) {
            if let request = viewModel.pendingResetRequest {
                Button(resetConfirmationButtonTitle(for: request.action), role: .destructive) {
                    viewModel.confirmReset()
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                viewModel.cancelReset()
            }
        } message: {
            if let request = viewModel.pendingResetRequest {
                Text(resetConfirmationMessage(for: request))
            }
        }
        .alert(
            deletionConfirmationTitle,
            isPresented: Binding(
                get: { viewModel.pendingDeletionRequest != nil },
                set: { if !$0 { viewModel.cancelDeletion() } }
            )
        ) {
            if viewModel.pendingDeletionRequest?.entryIDs.isEmpty == false {
                Button(String(localized: "Delete"), role: .destructive) {
                    viewModel.confirmDeletion()
                }
                Button(String(localized: "Cancel"), role: .cancel) {
                    viewModel.cancelDeletion()
                }
            } else {
                Button(String(localized: "OK"), role: .cancel) {
                    viewModel.cancelDeletion()
                }
            }
        } message: {
            if let request = viewModel.pendingDeletionRequest {
                Text(deletionConfirmationMessage(for: request))
            }
        }
        .alert(String(localized: "Could Not Import Term Pack"), isPresented: Binding(
            get: { viewModel.localTermPackImportError != nil },
            set: { if !$0 { viewModel.clearLocalTermPackImportError() } }
        )) {
            Button(String(localized: "OK")) { viewModel.clearLocalTermPackImportError() }
        } message: {
            Text(viewModel.localTermPackImportError ?? "")
        }
        .alert(
            String(localized: "Replace “\(viewModel.pendingLocalTermPackReplacement?.existingName ?? "")”?"),
            isPresented: Binding(
                get: { viewModel.pendingLocalTermPackReplacement != nil },
                set: { if !$0 { viewModel.cancelLocalTermPackReplacement() } }
            )
        ) {
            if viewModel.pendingLocalTermPackReplacement != nil {
                Button(String(localized: "Replace"), role: .destructive) {
                    viewModel.confirmLocalTermPackReplacement()
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                viewModel.cancelLocalTermPackReplacement()
            }
        } message: {
            if let replacement = viewModel.pendingLocalTermPackReplacement {
                Text(String(localized: "A local pack with the id “\(replacement.id)” is already imported. The file replaces its name, terms and corrections. If the pack is on, its dictionary entries are updated."))
            }
        }
        .alert(
            String(localized: "Remove “\(viewModel.pendingLocalTermPackRemoval?.name ?? "")”?"),
            isPresented: Binding(
                get: { viewModel.pendingLocalTermPackRemoval != nil },
                set: { if !$0 { viewModel.cancelLocalTermPackRemoval() } }
            )
        ) {
            if viewModel.pendingLocalTermPackRemoval != nil {
                Button(String(localized: "Remove"), role: .destructive) {
                    viewModel.confirmLocalTermPackRemoval()
                }
            }
            Button(String(localized: "Cancel"), role: .cancel) {
                viewModel.cancelLocalTermPackRemoval()
            }
        } message: {
            Text(String(localized: "The pack is deleted from this Mac, and the entries it added are removed from the dictionary. You can import the file again later."))
        }
    }

    private var dictionaryHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                dictionarySegmentedFilter
                Spacer(minLength: SettingsLayoutMetrics.sectionSpacing)
                dictionaryHeaderActions
            }

            HStack {
                dictionaryCompactFilter
                Spacer(minLength: SettingsLayoutMetrics.sectionSpacing)
                dictionaryHeaderActions
            }
        }
        .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
        .padding(.vertical, SettingsLayoutMetrics.sectionSpacing)
        .background(.bar)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var dictionarySegmentedFilter: some View {
        Picker(
            localizedAppText("Dictionary filter", de: "Wörterbuchfilter"),
            selection: $viewModel.filterTab
        ) {
            dictionaryFilterOptions
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
    }

    private var dictionaryCompactFilter: some View {
        Picker(
            localizedAppText("Dictionary filter", de: "Wörterbuchfilter"),
            selection: $viewModel.filterTab
        ) {
            dictionaryFilterOptions
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(minWidth: 150, alignment: .leading)
    }

    @ViewBuilder
    private var dictionaryFilterOptions: some View {
        Text(String(localized: "All")).tag(DictionaryViewModel.FilterTab.all)
        Text(String(localized: "Terms")).tag(DictionaryViewModel.FilterTab.terms)
        Text(String(localized: "Corrections")).tag(DictionaryViewModel.FilterTab.corrections)
        Text(String(localized: "Auto-learned")).tag(DictionaryViewModel.FilterTab.autoLearned)
        Text(String(localized: "Term Packs")).tag(DictionaryViewModel.FilterTab.termPacks)
    }

    @ViewBuilder
    private var dictionaryHeaderActions: some View {
        if viewModel.filterTab != .termPacks {
            Button {
                trainingService.reset()
                isTrainingPresented = true
            } label: {
                Label(
                    localizedAppText("Train Word...", de: "Wort trainieren..."),
                    systemImage: "mic.badge.plus"
                )
            }
            Button {
                viewModel.startCreating(type: .correction)
            } label: {
                Label(String(localized: "Correction"), systemImage: "plus")
            }
            .accessibilityLabel(String(localized: "Add Correction"))
            Button {
                viewModel.startCreating(type: .term)
            } label: {
                Label(String(localized: "Term"), systemImage: "plus")
            }
            .accessibilityLabel(String(localized: "Add Term"))
        }

        Menu {
            Button {
                viewModel.exportDictionary()
            } label: {
                Label(String(localized: "Export..."), systemImage: "square.and.arrow.up")
            }
            .disabled(viewModel.entries.isEmpty)

            Button {
                viewModel.importDictionary()
            } label: {
                Label(String(localized: "Import..."), systemImage: "square.and.arrow.down")
            }

            Divider()

            Button(String(localized: "Import from Another App...")) {
                isAppImportPresented = true
            }

            Button(String(localized: "Import from Contacts...")) {
                isContactsImportPresented = true
            }

            Divider()

            resetMenuButton(.clearAutoLearnedCorrections)
            resetMenuButton(.resetCustomDictionary)
            resetMenuButton(.deactivateAllTermPacks)
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .frame(width: 28)
        .accessibilityLabel(localizedAppText(
            "More Dictionary Actions",
            de: "Weitere Wörterbuch-Aktionen",
            ja: "辞書のその他の操作",
            zh: "更多词典操作"
        ))
    }

    @ViewBuilder
    private func resetMenuButton(_ action: DictionaryResetAction) -> some View {
        let request = viewModel.resetRequest(for: action)
        Button(role: .destructive) {
            viewModel.requestReset(action)
        } label: {
            Label(resetMenuTitle(for: action), systemImage: resetMenuIcon(for: action))
        }
        .disabled(!request.canPerform)
    }

    private func resetMenuTitle(for action: DictionaryResetAction) -> String {
        switch action {
        case .clearAutoLearnedCorrections:
            return localizedAppText(
                "Clear Auto-Learned Corrections...",
                de: "Automatisch gelernte Korrekturen löschen..."
            )
        case .resetCustomDictionary:
            return localizedAppText(
                "Reset Custom Dictionary...",
                de: "Eigenes Dictionary zurücksetzen..."
            )
        case .deactivateAllTermPacks:
            return localizedAppText(
                "Deactivate All Term Packs...",
                de: "Alle Begriff-Pakete deaktivieren..."
            )
        }
    }

    private func resetMenuIcon(for action: DictionaryResetAction) -> String {
        switch action {
        case .clearAutoLearnedCorrections:
            return "wand.and.stars"
        case .resetCustomDictionary:
            return "trash"
        case .deactivateAllTermPacks:
            return "shippingbox.and.arrow.backward"
        }
    }

    private var resetConfirmationTitle: String {
        guard let action = viewModel.pendingResetRequest?.action else { return "" }
        switch action {
        case .clearAutoLearnedCorrections:
            return localizedAppText(
                "Clear Auto-Learned Corrections?",
                de: "Automatisch gelernte Korrekturen löschen?"
            )
        case .resetCustomDictionary:
            return localizedAppText(
                "Reset Custom Dictionary?",
                de: "Eigenes Dictionary zurücksetzen?"
            )
        case .deactivateAllTermPacks:
            return localizedAppText(
                "Deactivate All Term Packs?",
                de: "Alle Begriff-Pakete deaktivieren?"
            )
        }
    }

    private func resetConfirmationButtonTitle(for action: DictionaryResetAction) -> String {
        switch action {
        case .clearAutoLearnedCorrections:
            return localizedAppText("Clear Corrections", de: "Korrekturen löschen")
        case .resetCustomDictionary:
            return localizedAppText("Reset Dictionary", de: "Dictionary zurücksetzen")
        case .deactivateAllTermPacks:
            return localizedAppText("Deactivate Packs", de: "Pakete deaktivieren")
        }
    }

    private func resetConfirmationMessage(for request: DictionaryResetRequest) -> String {
        switch request.action {
        case .clearAutoLearnedCorrections:
            return localizedAppText(
                "This deletes \(request.autoLearnedCorrectionCount) auto-learned corrections. Manual entries and term packs remain unchanged. This cannot be undone.",
                de: "Dadurch werden \(request.autoLearnedCorrectionCount) automatisch gelernte Korrekturen gelöscht. Manuelle Einträge und Begriff-Pakete bleiben unverändert. Dies kann nicht rückgängig gemacht werden.",
                es: "Esto elimina \(request.autoLearnedCorrectionCount) correcciones aprendidas automáticamente. Las entradas manuales y los paquetes de términos no cambian. Esta acción no se puede deshacer.",
                ru: "Автоматические исправления будут удалены безвозвратно (всего: \(request.autoLearnedCorrectionCount)). Ручные записи и наборы терминов сохранятся."
            )
        case .resetCustomDictionary:
            return localizedAppText(
                "This deletes \(request.termCount) custom terms, \(request.manualCorrectionCount) manual corrections, and \(request.autoLearnedCorrectionCount) auto-learned corrections. \(request.activePackCount) active term packs and their entries remain unchanged. This cannot be undone.",
                de: "Dadurch werden \(request.termCount) eigene Begriffe, \(request.manualCorrectionCount) manuelle Korrekturen und \(request.autoLearnedCorrectionCount) automatisch gelernte Korrekturen gelöscht. \(request.activePackCount) aktive Begriff-Pakete und deren Einträge bleiben unverändert. Dies kann nicht rückgängig gemacht werden.",
                es: "Esto elimina \(request.termCount) términos personalizados, \(request.manualCorrectionCount) correcciones manuales y \(request.autoLearnedCorrectionCount) correcciones aprendidas automáticamente. Los \(request.activePackCount) paquetes de términos activos y sus entradas no cambian. Esta acción no se puede deshacer.",
                ru: "Будут безвозвратно удалены пользовательские термины (\(request.termCount)), ручные исправления (\(request.manualCorrectionCount)) и автоматические исправления (\(request.autoLearnedCorrectionCount)). Активные наборы терминов (\(request.activePackCount)) и их записи сохранятся."
            )
        case .deactivateAllTermPacks:
            return localizedAppText(
                "This deactivates \(request.activePackCount) term packs and removes \(request.termCount) pack terms and \(request.correctionCount) pack corrections. Custom and auto-learned entries remain unchanged.",
                de: "Dadurch werden \(request.activePackCount) Begriff-Pakete deaktiviert sowie \(request.termCount) Paket-Begriffe und \(request.correctionCount) Paket-Korrekturen entfernt. Eigene und automatisch gelernte Einträge bleiben unverändert.",
                es: "Esto desactiva \(request.activePackCount) paquetes de términos y quita \(request.termCount) términos y \(request.correctionCount) correcciones de los paquetes. Las entradas personalizadas y las aprendidas automáticamente no cambian.",
                ru: "Наборы терминов (\(request.activePackCount)) будут отключены, а их термины (\(request.termCount)) и исправления (\(request.correctionCount)) удалены. Пользовательские и автоматически добавленные записи сохранятся."
            )
        }
    }

    private var deletionConfirmationTitle: String {
        guard let request = viewModel.pendingDeletionRequest else { return "" }
        guard !request.entryIDs.isEmpty else {
            return localizedAppText(
                "Entries from Term Packs Stay",
                de: "Einträge aus Begriff-Paketen bleiben",
                ja: "用語パックの項目は残ります",
                zh: "术语包中的条目会保留",
                es: "Las entradas de los paquetes de términos se conservan",
                ru: "Записи из наборов терминов останутся"
            )
        }
        guard request.entryIDs.count > 1 else { return String(localized: "Delete Entry?") }
        return String.localizedStringWithFormat(
            String(localized: "Delete %lld Entries?"),
            Int64(request.entryIDs.count)
        )
    }

    private func deletionConfirmationMessage(for request: DictionaryDeletionRequest) -> String {
        var sentences: [String] = []
        if !request.entryIDs.isEmpty {
            sentences.append(String(localized: "This cannot be undone."))
            if ServiceContainer.shared.cloudFolderSyncController.isConfigured {
                sentences.append(localizedAppText(
                    "Sync is on, so the deletion also applies to your other devices.",
                    de: "Die Synchronisierung ist an, deshalb gilt das Löschen auch für deine anderen Geräte.",
                    ja: "同期がオンのため、ほかのデバイスからも削除されます。",
                    zh: "同步已开启，因此其他设备上的条目也会被删除。",
                    es: "La sincronización está activada, así que también se eliminarán en tus otros dispositivos.",
                    ru: "Синхронизация включена, поэтому записи удалятся и на других ваших устройствах."
                ))
            }
        }
        if request.keptPackEntryCount > 0 {
            let count = request.keptPackEntryCount
            sentences.append(localizedAppText(
                "Selected entries from active term packs stay in the dictionary (\(count)). To remove them, turn off the pack.",
                de: "Ausgewählte Einträge aus aktiven Begriff-Paketen bleiben im Wörterbuch (\(count)). Um sie zu entfernen, schalte das Paket aus.",
                ja: "有効な用語パックの選択項目は辞書に残ります（\(count)件）。削除するには、パックをオフにしてください。",
                zh: "所选条目中来自已启用术语包的条目会保留在词典中（\(count) 个）。如需移除，请关闭该术语包。",
                es: "Las entradas seleccionadas de paquetes de términos activos permanecen en el diccionario (\(count)). Para quitarlas, desactiva el paquete.",
                ru: "Выбранные записи из включённых наборов терминов останутся в словаре (\(count)). Чтобы убрать их, отключите набор."
            ))
        }
        return sentences.joined(separator: " ")
    }

    private var dictionarySearchField: some View {
        NativeSearchField(
            text: $viewModel.searchQuery,
            placeholder: String(localized: "Search...")
        )
        .frame(maxWidth: .infinity)
        .frame(height: 32)
        .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
        .padding(.vertical, 8)
    }

    private var dictionaryEntriesView: some View {
        VStack(spacing: 0) {
            dictionaryEntriesList

            if !viewModel.selectedRowIDs.isEmpty {
                Divider()
                selectionBar
            }
        }
    }

    private var dictionaryEntriesList: some View {
        List(selection: $listSelection) {
            Group {
                termsSettingSuggestionBanner

                if !engineSupportRows.isEmpty {
                    DictionaryEngineSupportSection(
                        rows: engineSupportRows,
                        enableSetting: enableTermsSetting(providerId:)
                    )
                }

                if viewModel.filteredListRows.isEmpty {
                    dictionaryEntriesEmptyState
                }
            }
            .padding(.vertical, 4)
            .selectionDisabled()
            .listRowSeparator(.hidden)

            ForEach(viewModel.visibleListRows) { row in
                dictionaryListRow(row)
                    .selectionDisabled(row.selectableEntryIDs.isEmpty)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .onChange(of: listSelection) { _, selection in
            if viewModel.selectedRowIDs != selection {
                viewModel.selectedRowIDs = selection
            }
        }
        .onChange(of: viewModel.selectedRowIDs, initial: true) { _, selection in
            if listSelection != selection {
                listSelection = selection
            }
        }
        .contextMenu(forSelectionType: DictionaryListRowID.self) { rowIDs in
            dictionaryContextMenu(for: rowIDs)
        } primaryAction: { rowIDs in
            viewModel.performPrimaryAction(on: rowIDs)
        }
        .onDeleteCommand {
            viewModel.requestDeletion(of: viewModel.selectedRowIDs, alwaysConfirm: true)
        }
        // SwiftUI calls these during a view update, when the view model must not publish a change.
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard viewModel.selectedRowIDs.count == 1 else { return .ignored }
            DispatchQueue.main.async { viewModel.performPrimaryAction(on: viewModel.selectedRowIDs) }
            return .handled
        }
        .onKeyPress(.rightArrow) {
            DispatchQueue.main.async { viewModel.expandSelectedCorrectionGroup() }
            return .handled
        }
        .onKeyPress(.leftArrow) {
            DispatchQueue.main.async { viewModel.collapseSelectedCorrectionGroup() }
            return .handled
        }
    }

    @ViewBuilder
    private func dictionaryListRow(_ listRow: DictionaryVisibleListRow) -> some View {
        let isSelected = viewModel.selectedRowIDs.contains(listRow.id)
        switch listRow.content {
        case .entry(let row):
            DictionaryCardView(
                row: row,
                isSelected: isSelected,
                setEntryEnabled: { viewModel.setEntryEnabled(id: row.id, enabled: $0) },
                editEntry: { viewModel.startEditingEntry(id: row.id) },
                deleteEntry: { viewModel.deleteEntry(id: row.id) },
                addAlias: aliasAction(for: row)
            )

        case .collapsedGroup(let group), .expandedGroup(let group):
            DictionaryCorrectionGroupHeaderView(
                group: group,
                isSelected: isSelected,
                isExpanded: Binding(
                    get: { viewModel.isCorrectionGroupExpanded(group.replacement) },
                    set: { viewModel.setCorrectionGroup(group.replacement, expanded: $0) }
                ),
                addAlias: { viewModel.startCreatingCorrectionAlias(replacement: group.replacement) }
            )

        case .alias(let row, let isLast):
            DictionaryCorrectionAliasRow(
                row: row,
                isLast: isLast,
                isSelected: isSelected,
                setEntryEnabled: { viewModel.setEntryEnabled(id: row.id, enabled: $0) },
                editEntry: { viewModel.startEditingEntry(id: row.id) },
                deleteEntry: { viewModel.deleteEntry(id: row.id) }
            )
        }
    }

    private func aliasAction(for row: DictionaryEntryRow) -> (() -> Void)? {
        guard row.type == .correction, let replacement = row.replacement, !replacement.isEmpty else { return nil }
        return { viewModel.startCreatingCorrectionAlias(replacement: replacement) }
    }

    @ViewBuilder
    private func dictionaryContextMenu(for rowIDs: Set<DictionaryListRowID>) -> some View {
        if rowIDs.count == 1, let id = rowIDs.first, let row = viewModel.row(withID: id) {
            switch row.content {
            case .entry(let entry), .alias(let entry, _):
                Button(String(localized: "Edit")) {
                    viewModel.startEditingEntry(id: entry.id)
                }
                addAliasMenuButton(aliasAction(for: entry))
            case .collapsedGroup(let group), .expandedGroup(let group):
                addAliasMenuButton { viewModel.startCreatingCorrectionAlias(replacement: group.replacement) }
            }
            if !row.selectableEntryIDs.isEmpty {
                Divider()
            }
        }
        let count = viewModel.entryIDs(in: rowIDs).count
        if count > 0 {
            Button(deleteActionTitle(count: count), role: .destructive) {
                viewModel.requestDeletion(of: rowIDs)
            }
        }
    }

    @ViewBuilder
    private func addAliasMenuButton(_ action: (() -> Void)?) -> some View {
        if let action {
            Button(localizedAppText("Add Alias", de: "Variante hinzufügen"), action: action)
        }
    }

    private func deleteActionTitle(count: Int) -> String {
        guard count > 1 else { return String(localized: "Delete") }
        return localizedAppText(
            "Delete \(count) Entries...",
            de: "\(count) Einträge löschen...",
            ja: "\(count)件の項目を削除...",
            zh: "删除 \(count) 个条目...",
            es: "Eliminar \(count) entradas...",
            ru: "Удалить записи (\(count))..."
        )
    }

    private var selectionBar: some View {
        let count = viewModel.entryIDs(in: viewModel.selectedRowIDs).count
        return HStack {
            Text(String.localizedStringWithFormat(String(localized: "%lld Entries Selected"), Int64(count)))
                .font(.callout)
                .monospacedDigit()

            Spacer()

            if count == 1 {
                Button(String(localized: "Edit")) {
                    viewModel.performPrimaryAction(on: viewModel.selectedRowIDs)
                }
            }
            Button(deleteActionTitle(count: count), role: .destructive) {
                viewModel.requestDeletion(of: viewModel.selectedRowIDs)
            }
        }
        .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
    }

    private var dictionaryEntriesEmptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: viewModel.hasActiveSearch
                ? "magnifyingglass"
                : "line.3.horizontal.decrease.circle")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            if viewModel.hasActiveSearch {
                Text(localizedAppText("No search results", de: "Keine Suchergebnisse"))
                    .font(.headline)
                Text(localizedAppText(
                    "Try a different search term or filter.",
                    de: "Versuche einen anderen Suchbegriff oder Filter."
                ))
                .font(.caption)
            } else {
                Text(String(localized: "No entries for this filter"))
            }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    private var emptyState: some View {
        SettingsEmptyState(
            systemImage: "character.book.closed",
            title: String(localized: "No dictionary entries"),
            message: String(localized: "Terms help only on engines that support transcription-time biasing. Corrections always run after transcription and apply across engines.")
        ) {
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Button(String(localized: "Add Term")) {
                        viewModel.startCreating(type: .term)
                    }
                    Button(String(localized: "Add Correction")) {
                        viewModel.startCreating(type: .correction)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Divider()
                    .padding(.vertical, 8)
                    .frame(maxWidth: 200)

                Button {
                    viewModel.filterTab = .termPacks
                } label: {
                    Label(String(localized: "Browse Term Packs"), systemImage: "shippingbox")
                }
                .buttonStyle(.bordered)

                Text(String(localized: "Pre-built collections of technical terms for common domains"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    viewModel.importDictionary()
                } label: {
                    Label(String(localized: "Import Dictionary..."), systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private var termPacksView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                termsSettingSuggestionBanner

                // Built-in Packs
                ForEach(viewModel.visibleBuiltInPacks) { pack in
                    TermPackCardView(pack: pack, viewModel: viewModel)
                }

                // Community Packs
                communityPacksSection

                // Local Packs
                if viewModel.supportsLocalTermPacks {
                    localPacksSection
                }
            }
            .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
            .padding(.bottom, SettingsLayoutMetrics.pagePadding)
        }
    }

    @ViewBuilder
    private var localPacksSection: some View {
        Section {
            Text(String(localized: "Your own packs from a JSON file in the community pack format. They stay on this Mac and are not reviewed, synced or updated by TypeWhisper; import an edited file to change a pack. Community packs come from the reviewed TypeWhisper registry."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 4)

            if viewModel.visibleLocalPacks.isEmpty {
                HStack {
                    Spacer()
                    Text(String(localized: "No local packs imported yet."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 12)
            } else {
                ForEach(viewModel.visibleLocalPacks) { pack in
                    TermPackCardView(pack: pack, viewModel: viewModel)
                }
            }
        } header: {
            HStack {
                Text(String(localized: "Local Packs"))
                    .font(.callout)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)

                Spacer()

                Button {
                    viewModel.importLocalTermPackFromFile()
                } label: {
                    Label(String(localized: "Import Term Pack..."), systemImage: "square.and.arrow.down")
                }
                .controlSize(.small)
            }
            .padding(.top, 16)
            .padding(.bottom, 4)
        }
    }

    @ViewBuilder
    private var communityPacksSection: some View {
        Section {
            switch termPackRegistryService.fetchState {
            case .idle, .loading:
                HStack {
                    Spacer()
                    ProgressView()
                    Text(String(localized: "Loading community packs..."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 12)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel(String(localized: "Loading community packs..."))

            case .error(let message):
                HStack {
                    Spacer()
                    VStack(spacing: 8) {
                        Text(String(localized: "Failed to load community packs."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(2)
                        Button(String(localized: "Retry")) {
                            Task { await termPackRegistryService.fetchRegistry(force: true) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Spacer()
                }
                .padding(.vertical, 12)

            case .loaded:
                if viewModel.visibleCommunityPacks.isEmpty {
                    HStack {
                        Spacer()
                        Text(String(localized: "No community packs available yet."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.vertical, 12)
                } else {
                    ForEach(viewModel.visibleCommunityPacks) { pack in
                        TermPackCardView(pack: pack, viewModel: viewModel)
                    }
                }
            }
        } header: {
            Text(String(localized: "Community Packs"))
                .font(.callout)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
                .padding(.top, 16)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
        }
        .task {
            await termPackRegistryService.fetchRegistry()
        }
    }

    private var engineSupportRows: [DictionaryEngineSupportRow] {
        pluginManager.transcriptionEngines
            .map {
                DictionaryEngineSupportRow(
                    providerId: $0.providerId,
                    engineName: $0.providerDisplayName,
                    support: ($0 as? any DictionaryTermsCapabilityProviding)?.dictionaryTermsSupport ?? .unsupported,
                    settingSummary: ($0 as? any DictionaryTermsSettingEnabling)?.dictionaryTermsSettingSummary,
                    settingActivation: viewModel.termsSettingActivations[$0.providerId]
                )
            }
            .sorted { $0.engineName.localizedCaseInsensitiveCompare($1.engineName) == .orderedAscending }
    }

    @ViewBuilder
    private var termsSettingSuggestionBanner: some View {
        if let suggestion = viewModel.visibleTermsSettingSuggestion {
            DictionaryTermsSettingSuggestionBanner(
                suggestion: suggestion,
                enable: { viewModel.enableSuggestedTermsSetting() },
                dismiss: { viewModel.dismissTermsSettingSuggestion() }
            )
        }
    }

    private func enableTermsSetting(providerId: String) {
        guard let engine = pluginManager.transcriptionEngine(for: providerId) else { return }
        viewModel.enableTermsSetting(for: engine)
    }
}

private struct DictionaryTrainingSheet: View {
    @ObservedObject var service: DictionaryTrainingService
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            trainingHeader
            Divider()
            stageContent
            Divider()
            trainingFooter
        }
        .frame(width: 700, height: 620)
        .interactiveDismissDisabled(service.activeSampleID != nil)
    }

    private var trainingHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(
                    localizedAppText("Train a Word", de: "Wort trainieren"),
                    systemImage: "waveform.and.mic"
                )
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                Spacer()
                Text(stageLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let snapshot = service.engineSnapshot {
                let languageName = languageLabel(snapshot.languageSelection)
                HStack(spacing: 16) {
                    Label(snapshot.engineName, systemImage: "cpu")
                        .accessibilityLabel(localizedAppText(
                            "Engine: \(snapshot.engineName)",
                            de: "Engine: \(snapshot.engineName)",
                            ja: "エンジン: \(snapshot.engineName)",
                            zh: "引擎：\(snapshot.engineName)",
                            es: "Motor: \(snapshot.engineName)",
                            ru: "Движок: \(snapshot.engineName)"
                        ))
                    Label(snapshot.modelName, systemImage: "shippingbox")
                        .accessibilityLabel(localizedAppText(
                            "Model: \(snapshot.modelName)",
                            de: "Modell: \(snapshot.modelName)",
                            ja: "モデル: \(snapshot.modelName)",
                            zh: "模型：\(snapshot.modelName)",
                            es: "Modelo: \(snapshot.modelName)",
                            ru: "Модель: \(snapshot.modelName)"
                        ))
                    Label(languageName, systemImage: "globe")
                        .accessibilityLabel(localizedAppText(
                            "Language: \(languageName)",
                            de: "Sprache: \(languageName)",
                            ja: "言語: \(languageName)",
                            zh: "语言：\(languageName)",
                            es: "Idioma: \(languageName)",
                            ru: "Язык: \(languageName)"
                        ))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private var stageContent: some View {
        switch service.stage {
        case .word:
            wordStage
        case .samples:
            samplesStage
        case .review:
            reviewStage
        case .summary:
            summaryStage
        }
    }

    private var wordStage: some View {
        VStack(alignment: .leading, spacing: 18) {
            ContentUnavailableView(
                localizedAppText("Choose the target word", de: "Zielwort auswählen"),
                systemImage: "character.cursor.ibeam",
                description: Text(localizedAppText(
                    "TypeWhisper will record three editable example sentences and inspect only the raw transcription. Nothing is saved until you confirm the review.",
                    de: "TypeWhisper nimmt drei editierbare Beispielsätze auf und prüft nur die rohe Transkription. Bis du die Prüfung bestätigst, wird nichts gespeichert."
                ))
            )

            TextField(
                localizedAppText("Target word", de: "Zielwort"),
                text: $service.canonicalWord
            )
            .textFieldStyle(.roundedBorder)
            .font(.title3)

            if let error = service.errorMessage {
                errorLabel(error)
            }
            Spacer()
        }
        .padding(24)
    }

    private var samplesStage: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                ForEach(service.samples) { sample in
                    trainingSampleCard(sample)
                }
                if let error = service.errorMessage {
                    errorLabel(error)
                }
            }
            .padding(20)
        }
    }

    private func trainingSampleCard(_ sample: DictionaryTrainingSample) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(sampleTitle(sample.id))
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                sampleStateLabel(sample.state)
            }

            TextField(
                localizedAppText("Example sentence", de: "Beispielsatz"),
                text: Binding(
                    get: { sample.sentence },
                    set: { service.updateSentence(id: sample.id, sentence: $0) }
                ),
                axis: .vertical
            )
            .textFieldStyle(.roundedBorder)
            .disabled(
                sample.state == .preparing ||
                    sample.state == .recording ||
                    sample.state == .transcribing
            )

            if let transcript = sample.transcript {
                VStack(alignment: .leading, spacing: 3) {
                    Text(localizedAppText("Raw transcript", de: "Rohtranskript"))
                        .font(.caption.weight(.semibold))
                    Text(transcript)
                        .textSelection(.enabled)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            HStack {
                if sample.state == .recording {
                    Button {
                        Task { await service.stopRecordingAndTranscribe(sampleID: sample.id) }
                    } label: {
                        Label(localizedAppText("Stop", de: "Stopp"), systemImage: "stop.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        Task { await service.startRecording(sampleID: sample.id) }
                    } label: {
                        Label(
                            sample.state == .completed
                                ? localizedAppText("Record Again", de: "Erneut aufnehmen")
                                : localizedAppText("Record", de: "Aufnehmen"),
                            systemImage: "record.circle"
                        )
                    }
                    .disabled(service.activeSampleID != nil || sample.state == .transcribing)
                }

                if case .failed = sample.state {
                    Button(localizedAppText("Retry", de: "Wiederholen")) {
                        service.retrySample(id: sample.id)
                    }
                    .disabled(service.activeSampleID != nil)
                }
                Spacer()
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(.separator, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(sampleTitle(sample.id))
    }

    private func sampleTitle(_ id: UUID) -> String {
        localizedAppText("Sample", de: "Beispiel") + " \(sampleNumber(id))"
    }

    private var reviewStage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(localizedAppText(
                    "Review the unique misrecognitions. Conflicts are never overwritten.",
                    de: "Prüfe die eindeutigen Fehlerkennungen. Konflikte werden niemals überschrieben."
                ))
                .foregroundStyle(.secondary)

                if service.candidates.isEmpty {
                    ContentUnavailableView(
                        localizedAppText("No correction candidates", de: "Keine Korrekturkandidaten"),
                        systemImage: "checkmark.circle",
                        description: Text(localizedAppText(
                            "The target word can still be added as a dictionary term.",
                            de: "Du kannst das Zielwort trotzdem als Dictionary-Begriff hinzufügen."
                        ))
                    )
                } else {
                    ForEach(service.candidates) { candidate in
                        candidateRow(candidate)
                    }
                }

                if let error = service.errorMessage {
                    errorLabel(error)
                }
            }
            .padding(20)
        }
    }

    private func candidateRow(_ candidate: DictionaryTrainingCandidate) -> some View {
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(
                get: { candidate.isSelected },
                set: { service.setCandidateSelected(id: candidate.id, selected: $0) }
            ))
            .labelsHidden()
            .accessibilityLabel(localizedAppText(
                "Include \(candidate.original) as a correction",
                de: "\(candidate.original) als Korrektur einschließen",
                es: "Incluir \(candidate.original) como corrección",
                ru: "Добавить «\(candidate.original)» как исправление"
            ))
            .disabled(candidate.disposition != .available)

            TextField(
                localizedAppText("Misrecognition", de: "Fehlerkennung"),
                text: Binding(
                    get: { candidate.original },
                    set: { service.updateCandidate(id: candidate.id, original: $0) }
                )
            )
            .textFieldStyle(.roundedBorder)

            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
                .accessibilityLabel(dictionaryReplacedWithText)
            Text(service.canonicalWord)
                .fontWeight(.medium)
                .frame(minWidth: 100, alignment: .leading)
            candidateDispositionLabel(candidate.disposition)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private var summaryStage: some View {
        VStack(spacing: 18) {
            ContentUnavailableView(
                localizedAppText("Training complete", de: "Training abgeschlossen"),
                systemImage: "checkmark.circle.fill",
                description: Text(summaryDescription)
            )
            if let snapshot = service.engineSnapshot {
                Text(localizedAppText(
                    "Candidates were produced by \(snapshot.engineName) / \(snapshot.modelName). Corrections remain global.",
                    de: "Die Kandidaten wurden von \(snapshot.engineName) / \(snapshot.modelName) erzeugt. Korrekturen bleiben global.",
                    es: "Los candidatos los generó \(snapshot.engineName) / \(snapshot.modelName). Las correcciones siguen siendo globales.",
                    ru: "Предложения подготовлены с помощью \(snapshot.engineName) / \(snapshot.modelName). Исправления по-прежнему действуют во всех приложениях."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var trainingFooter: some View {
        HStack {
            if service.stage == .review {
                Button(localizedAppText("Back", de: "Zurück")) {
                    service.returnToSamples()
                }
            }

            Spacer()

            Button(service.stage == .summary
                ? localizedAppText("Done", de: "Fertig")
                : localizedAppText("Cancel", de: "Abbrechen")) {
                Task {
                    await service.cancel()
                    dismiss()
                }
            }

            switch service.stage {
            case .word:
                Button(localizedAppText("Continue", de: "Weiter")) {
                    service.beginTraining()
                }
                .buttonStyle(.borderedProminent)
            case .samples:
                Button(localizedAppText("Review", de: "Prüfen")) {
                    service.proceedToReview()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!service.canProceedToReview)
            case .review:
                Button(localizedAppText("Add to Dictionary", de: "Zum Dictionary hinzufügen")) {
                    service.confirm()
                }
                .buttonStyle(.borderedProminent)
            case .summary:
                EmptyView()
            }
        }
        .padding(16)
    }

    private var stageLabel: String {
        switch service.stage {
        case .word: localizedAppText("1 of 4 · Word", de: "1 von 4 · Wort")
        case .samples: localizedAppText("2 of 4 · Samples", de: "2 von 4 · Beispiele")
        case .review: localizedAppText("3 of 4 · Review", de: "3 von 4 · Prüfung")
        case .summary: localizedAppText("4 of 4 · Summary", de: "4 von 4 · Zusammenfassung")
        }
    }

    private var summaryDescription: String {
        guard let summary = service.summary else { return "" }
        let termText = summary.addedTerm
            ? localizedAppText("The target word was added as a term.", de: "Das Zielwort wurde als Begriff hinzugefügt.")
            : localizedAppText("The target word already existed.", de: "Das Zielwort war bereits vorhanden.")
        return termText + " " + localizedAppText(
            "Added \(summary.addedCorrections.count) corrections, skipped \(summary.duplicateCorrections.count) duplicates and \(summary.conflictingCorrections.count) conflicts.",
            de: "\(summary.addedCorrections.count) Korrekturen hinzugefügt, \(summary.duplicateCorrections.count) Duplikate und \(summary.conflictingCorrections.count) Konflikte übersprungen.",
            es: "Se agregaron \(summary.addedCorrections.count) correcciones; se omitieron \(summary.duplicateCorrections.count) duplicados y \(summary.conflictingCorrections.count) conflictos.",
            ru: "Добавлено исправлений: \(summary.addedCorrections.count). Пропущено дубликатов: \(summary.duplicateCorrections.count), конфликтов: \(summary.conflictingCorrections.count)."
        )
    }

    private func sampleNumber(_ id: UUID) -> Int {
        (service.samples.firstIndex(where: { $0.id == id }) ?? 0) + 1
    }

    private func languageLabel(_ selection: LanguageSelection) -> String {
        switch selection {
        case .auto, .inheritGlobal:
            return localizedAppText("Automatic language", de: "Automatische Sprache")
        case .exact(let code):
            return code
        case .hints(let codes):
            return codes.joined(separator: ", ")
        }
    }

    @ViewBuilder
    private func sampleStateLabel(_ state: DictionaryTrainingSampleState) -> some View {
        switch state {
        case .pending:
            Label(localizedAppText("Ready", de: "Bereit"), systemImage: "circle")
                .foregroundStyle(.secondary)
        case .preparing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(localizedAppText("Preparing", de: "Vorbereitung"))
            }
            .accessibilityElement(children: .combine)
        case .recording:
            Label(localizedAppText("Recording", de: "Aufnahme"), systemImage: "record.circle.fill")
                .foregroundStyle(.red)
        case .transcribing:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(localizedAppText("Transcribing", de: "Transkription"))
            }
            .accessibilityElement(children: .combine)
        case .completed:
            Label(localizedAppText("Complete", de: "Fertig"), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .lineLimit(2)
                .accessibilityLabel(String(localized: "Error: \(message)"))
        }
    }

    @ViewBuilder
    private func candidateDispositionLabel(_ disposition: DictionaryTrainingCandidateDisposition) -> some View {
        switch disposition {
        case .available:
            Label(localizedAppText("New", de: "Neu"), systemImage: "plus.circle")
                .foregroundStyle(.green)
        case .duplicate:
            Label(localizedAppText("Duplicate", de: "Duplikat"), systemImage: "equal.circle")
                .foregroundStyle(.secondary)
        case .conflict(let replacement):
            Label(
                localizedAppText(
                    "Conflict: \(replacement)",
                    de: "Konflikt: \(replacement)",
                    es: "Conflicto: \(replacement)",
                    ru: "Конфликт: \(replacement)"
                ),
                systemImage: "exclamationmark.triangle"
            )
            .foregroundStyle(.orange)
        case .invalid:
            Label(localizedAppText("Invalid", de: "Ungültig"), systemImage: "xmark.circle")
                .foregroundStyle(.red)
        }
    }

    private func errorLabel(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.red)
            .font(.callout)
            .accessibilityLabel(String(localized: "Error: \(message)"))
    }
}

private struct DictionaryEngineSupportRow: Identifiable {
    let providerId: String
    let engineName: String
    let support: DictionaryTermsSupport
    /// Present when the plugin can turn on its Terms setting from here.
    let settingSummary: String?
    let settingActivation: DictionaryTermsSettingActivation?

    var id: String { providerId }

    var offersSettingAction: Bool {
        settingSummary != nil && (support == .requiresPluginSetting || settingActivation != nil)
    }

    var badgeText: LocalizedStringKey {
        switch support {
        case .supported:
            return "Terms + Corrections"
        case .requiresPluginSetting:
            return "Terms requires plugin setting"
        case .unsupported:
            return "Corrections only"
        }
    }

    var tint: Color {
        switch support {
        case .supported:
            return .accentColor
        case .requiresPluginSetting:
            return .orange
        case .unsupported:
            return .secondary
        }
    }

    var detailText: LocalizedStringKey? {
        switch support {
        case .supported:
            return nil
        case .requiresPluginSetting:
            // Plugins that can enable the setting describe it next to the Enable action.
            if settingSummary != nil {
                return nil
            }
            if engineName == "Parakeet" {
                return "Terms work only when Vocabulary Boosting is enabled in the Parakeet plugin settings."
            }
            return "This engine needs an extra plugin setting before Terms are applied."
        case .unsupported:
            if engineName == "Cohere" {
                return "Cohere currently ignores Terms. Dictionary Corrections still apply after transcription."
            }
            return "This engine currently uses Dictionary Corrections only."
        }
    }
}

private struct DictionaryEngineSupportSection: View {
    let rows: [DictionaryEngineSupportRow]
    let enableSetting: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Engine Support"))
                    .font(.callout)
                    .fontWeight(.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(String(localized: "Terms depend on engine support. Corrections always run after transcription."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(row.engineName)
                                .font(.callout)
                                .fontWeight(.medium)
                            Spacer()
                            Text(row.badgeText)
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(row.tint.opacity(0.14))
                                .foregroundStyle(row.tint)
                                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        }
                        .accessibilityElement(children: .combine)

                        if let detailText = row.detailText {
                            Text(detailText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if row.offersSettingAction, let summary = row.settingSummary {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                DictionaryTermsSettingActionView(
                                    activation: row.settingActivation,
                                    enable: { enableSetting(row.providerId) }
                                )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(NSColor.controlBackgroundColor))
                    )
                }
            }
        }
    }
}

// MARK: - Terms Setting Suggestion

private struct DictionaryTermsSettingSuggestionBanner: View {
    let suggestion: DictionaryTermsSettingSuggestion
    let enable: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "text.badge.checkmark")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(localizedAppText("Improve Dictionary Terms", de: "Begriffe besser erkennen"))
                    .font(.callout)
                    .fontWeight(.semibold)
                    .accessibilityAddTraits(.isHeader)
                Text(suggestion.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if suggestion.activation != .enabling {
                    Button(localizedAppText("Not now", de: "Später"), action: dismiss)
                        .controlSize(.small)
                }
                DictionaryTermsSettingActionView(activation: suggestion.activation, enable: enable)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.cardCornerRadius, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }
}

/// Enable button, or the progress and failure state while a plugin enables its Terms setting.
private struct DictionaryTermsSettingActionView: View {
    let activation: DictionaryTermsSettingActivation?
    let enable: () -> Void

    var body: some View {
        switch activation {
        case nil:
            Button(localizedAppText("Enable", de: "Aktivieren"), action: enable)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        case .enabling:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text(localizedAppText("Setting up...", de: "Wird eingerichtet..."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        case .failed(let message):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(message)
                    .accessibilityLabel(String(localized: "Error: \(message)"))
                Button(localizedAppText("Retry", de: "Erneut versuchen"), action: enable)
                    .controlSize(.small)
            }
        }
    }
}

// MARK: - Term Pack Card

private struct TermPackCardView: View {
    let pack: TermPack
    @ObservedObject var viewModel: DictionaryViewModel
    @State private var isExpanded = false
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isActivated: Bool {
        viewModel.isPackActivated(pack)
    }

    private var showUpdate: Bool {
        isActivated && viewModel.hasUpdate(for: pack)
    }

    private var localConflict: LocalTermPackConflict? {
        viewModel.localPackConflict(for: pack)
    }

    /// Local pack files may name a symbol this macOS version does not have.
    private var iconName: String {
        NSImage(systemSymbolName: pack.icon, accessibilityDescription: nil) == nil ? "shippingbox" : pack.icon
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.title3)
                    .foregroundStyle(isActivated ? Color.accentColor : .secondary)
                    .frame(width: 28)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(pack.name)
                            .font(.callout)
                            .fontWeight(.medium)

                        if showUpdate {
                            Text(String(localized: "Update Available"))
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.15))
                                .foregroundStyle(.orange)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }

                    HStack(spacing: 4) {
                        Text(pack.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if pack.source != .builtIn, let author = pack.author {
                            Text("-")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                            Text(String(localized: "by \(author)"))
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    if let localConflict {
                        Label(
                            localConflict.error(forID: pack.id).localizedDescription,
                            systemImage: "exclamationmark.triangle.fill"
                        )
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer()

                Text(String(localized: "\(pack.entryCount) entries"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if showUpdate {
                    Button(String(localized: "Update")) {
                        viewModel.updatePack(pack)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }

                if pack.source == .local {
                    Menu {
                        localPackActions
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(String(localized: "More actions for \(pack.name)"))
                }

                Toggle("", isOn: Binding(
                    get: { isActivated },
                    set: { _ in viewModel.togglePack(pack) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                // A local pack whose ID a registry pack took can still be turned off, not on.
                .disabled(localConflict != nil && !isActivated)
                .accessibilityLabel(String(localized: "Enable \(pack.name)"))

                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Show terms for \(pack.name)"))
                .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            if isExpanded {
                Divider()
                    .padding(.horizontal, 10)

                VStack(alignment: .leading, spacing: 8) {
                    if !pack.terms.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(pack.terms, id: \.self) { term in
                                Text(term)
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.accentColor.opacity(0.1))
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            }
                        }
                    }

                    if !pack.corrections.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(pack.corrections, id: \.self) { correction in
                                HStack(spacing: 4) {
                                    Text(correction.original)
                                        .strikethrough()
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "arrow.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    Text(dictionaryReplacementDisplayText(correction.replacement))
                                }
                                .font(.caption)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.orange.opacity(0.1))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .accessibilityElement(children: .ignore)
                                .accessibilityAddTraits(.isStaticText)
                                .accessibilityLabel(dictionaryCorrectionAccessibilityText(
                                    original: correction.original,
                                    replacement: correction.replacement
                                ))
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.cardCornerRadius, style: .continuous)
                .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.cardCornerRadius, style: .continuous)
                .strokeBorder(isHovering ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.06), lineWidth: 1)
        )
        .onHover { hovering in
            isHovering = hovering
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pack.name)
    }

    @ViewBuilder
    private var localPackActions: some View {
        Button {
            viewModel.exportLocalTermPackToFile(pack)
        } label: {
            Label(String(localized: "Export..."), systemImage: "square.and.arrow.up")
        }

        Button(role: .destructive) {
            viewModel.requestLocalTermPackRemoval(pack)
        } label: {
            Label(String(localized: "Remove..."), systemImage: "trash")
        }
    }
}

// MARK: - Dictionary Card

private struct DictionaryCardView: View {
    let row: DictionaryEntryRow
    let isSelected: Bool
    let setEntryEnabled: (Bool) -> Void
    let editEntry: () -> Void
    let deleteEntry: () -> Void
    var addAlias: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            DictionaryTypeBadge(type: row.type)

            if row.type == .correction, let replacement = row.replacementDisplayText {
                Text(row.original)
                    .font(.callout)
                    .monospaced(row.isRegex)
                    .strikethrough(!row.isRegex)
                    .foregroundStyle(.secondary)

                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Text(replacement)
                    .font(.callout)
                    .fontWeight(.medium)
            } else {
                Text(row.original)
                    .font(.callout)
                    .fontWeight(.medium)

                DictionaryBoostingBadge(
                    label: row.termBoostingLabel,
                    value: row.formattedCtcMinSimilarity
                )
            }

            if row.isRegex {
                DictionaryRegexBadge()
            }

            if row.caseSensitive {
                DictionaryCaseSensitiveBadge()
            }

            if row.source == .autoLearned {
                DictionarySourceBadge()
            } else if row.source == .contacts {
                DictionaryContactsBadge()
            }

            Spacer()

            if let addAlias {
                Button {
                    addAlias()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help(localizedAppText("Add alias", de: "Variante hinzufügen"))
                .accessibilityLabel(localizedAppText("Add alias", de: "Variante hinzufügen"))
            }

            Toggle("", isOn: Binding(
                get: { row.isEnabled },
                set: { setEntryEnabled($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel(String(localized: "Enable \(row.original)"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .dictionaryCardBackground(isSelected: isSelected)
        // The row reads as one switch; editing and deleting, which sighted users reach
        // by double-clicking or through the context menu, become named actions. The combined
        // row already offers the Add Alias button as an action.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(dictionaryEntryAccessibilitySummary(row))
        .accessibilityActions {
            Button(String(localized: "Edit"), action: editEntry)
            Button(String(localized: "Delete"), action: deleteEntry)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Header of a correction group with several aliases. When expanded, the aliases follow as rows
/// of their own, so each one can be selected.
private struct DictionaryCorrectionGroupHeaderView: View {
    let group: DictionaryCorrectionGroupRow
    let isSelected: Bool
    @Binding var isExpanded: Bool
    let addAlias: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            // A DisclosureGroup would become an outline row of the list, without the card around it.
            Button {
                isExpanded.toggle()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 14, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(localizedAppText(
                "Show variants of \(group.replacementDisplayText)",
                de: "Varianten von \(group.replacementDisplayText) anzeigen",
                ja: "\(group.replacementDisplayText)の別表記を表示",
                zh: "显示\(group.replacementDisplayText)的变体",
                es: "Mostrar variantes de \(group.replacementDisplayText)",
                ru: "Показать варианты для «\(group.replacementDisplayText)»"
            ))
            .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))

            DictionaryTypeBadge(type: .correction)

            Text(group.replacementDisplayText)
                .font(.callout)
                .fontWeight(.semibold)
                .lineLimit(1)

            Text(localizedAppText(
                "\(group.aliases.count) variants",
                de: "\(group.aliases.count) Varianten",
                es: "\(group.aliases.count) variantes",
                ru: "Вариантов: \(group.aliases.count)"
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.10))
            .clipShape(Capsule())

            Spacer()

            Button {
                addAlias()
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help(localizedAppText("Add alias", de: "Variante hinzufügen"))
            .accessibilityLabel(localizedAppText(
                "Add alias for \(group.replacementDisplayText)",
                de: "Variante für \(group.replacementDisplayText) hinzufügen",
                ja: "\(group.replacementDisplayText)の別表記を追加",
                zh: "为\(group.replacementDisplayText)添加变体",
                es: "Agregar variante para \(group.replacementDisplayText)",
                ru: "Добавить вариант для «\(group.replacementDisplayText)»"
            ))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .dictionaryCardBackground(position: isExpanded ? .top : .single, isSelected: isSelected)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Correction") + ": " + group.replacementDisplayText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct DictionaryCorrectionAliasRow: View {
    let row: DictionaryEntryRow
    let isLast: Bool
    let isSelected: Bool
    let setEntryEnabled: (Bool) -> Void
    let editEntry: () -> Void
    let deleteEntry: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.turn.down.right")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(width: 18)
                .accessibilityHidden(true)

            Text(row.original)
                .font(.callout)
                .monospaced(row.isRegex)
                .strikethrough(!row.isRegex)
                .foregroundStyle(row.isEnabled ? .primary : .secondary)

            if row.isRegex {
                DictionaryRegexBadge()
            }

            if row.caseSensitive {
                DictionaryCaseSensitiveBadge()
            }

            if row.source == .autoLearned {
                DictionarySourceBadge()
            }

            Spacer()

            Toggle("", isOn: Binding(
                get: { row.isEnabled },
                set: { setEntryEnabled($0) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel(String(localized: "Enable \(row.original)"))
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .dictionaryCardBackground(position: isLast ? .bottom : .middle, isSelected: isSelected)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(dictionaryEntryAccessibilitySummary(row, includesType: false))
        .accessibilityActions {
            Button(String(localized: "Edit"), action: editEntry)
            Button(String(localized: "Delete"), action: deleteEntry)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct DictionaryTypeBadge: View {
    let type: DictionaryEntryType
    @Environment(\.backgroundProminence) private var backgroundProminence

    var body: some View {
        // On the accent-colored selection the type color would not be readable.
        let color = backgroundProminence == .increased
            ? Color.white
            : type == .correction ? Color.orange : Color.accentColor
        Text(type.displayName)
            .font(.caption)
            .fontWeight(.medium)
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

/// Where a row sits in its card: a correction group spreads one card over several list rows.
private enum DictionaryCardPosition {
    case single, top, middle, bottom
}

private extension View {
    /// The card behind a list row. A selected row leaves it out and shows the list's own highlight.
    func dictionaryCardBackground(
        position: DictionaryCardPosition = .single,
        isSelected: Bool
    ) -> some View {
        let radius = SettingsLayoutMetrics.cardCornerRadius
        let topRadius = position == .single || position == .top ? radius : 0
        let bottomRadius = position == .single || position == .bottom ? radius : 0
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: topRadius,
            bottomLeadingRadius: bottomRadius,
            bottomTrailingRadius: bottomRadius,
            topTrailingRadius: topRadius,
            style: .continuous
        )
        return background(shape.fill(isSelected ? Color.clear : Color(NSColor.controlBackgroundColor)))
            .overlay(shape.strokeBorder(Color.primary.opacity(isSelected ? 0 : 0.06), lineWidth: 1))
            .padding(.top, topRadius > 0 ? 4 : 0)
            .padding(.bottom, bottomRadius > 0 ? 4 : 0)
            .listRowInsets(EdgeInsets())
    }
}

private struct DictionaryRegexBadge: View {
    var body: some View {
        Text(".*")
            .font(.caption2.monospaced())
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Color.secondary.opacity(0.12))
            .foregroundStyle(.secondary)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .help(String(localized: "Regular expression"))
            .accessibilityLabel(String(localized: "Regular expression"))
    }
}

private struct DictionaryCaseSensitiveBadge: View {
    var body: some View {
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
}

private struct DictionarySourceBadge: View {
    var body: some View {
        Label(String(localized: "Auto-learned"), systemImage: "wand.and.sparkles")
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(Color.yellow)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.yellow.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

private struct DictionaryContactsBadge: View {
    var body: some View {
        Label(String(localized: "From Contacts"), systemImage: "person.crop.circle")
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(Color.teal)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.teal.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

private struct DictionaryBoostingBadge: View {
    let label: String
    let value: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "slider.horizontal.3")
                .font(.caption2)
            Text(value.isEmpty ? label : "\(label) \(value)")
                .font(.caption2)
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.secondary.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(dictionaryBoostingAccessibilityText(label: label, value: value))
    }
}

// MARK: - Editor Sheet

private struct DictionaryEditorSheet: View {
    @ObservedObject var viewModel: DictionaryViewModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: Field?

    enum Field {
        case original, replacement
    }

    private var title: String {
        if viewModel.lockedCorrectionReplacement != nil {
            return localizedAppText("Add Correction Alias", de: "Korrekturvariante hinzufügen")
        }
        if viewModel.isCreatingNew {
            return viewModel.editType == .term
                ? String(localized: "New Term")
                : String(localized: "New Correction")
        }
        return viewModel.editType == .term
            ? String(localized: "Edit Term")
            : String(localized: "Edit Correction")
    }

    /// The threshold Save writes, which can lie outside the slider's range.
    private var advancedThresholdText: String {
        String(format: "%.2f", viewModel.editCtcMinSimilarity ?? 0)
    }

    private var originalFieldTitle: String {
        if viewModel.editType == .term {
            return String(localized: "Term")
        }
        return viewModel.editIsRegex
            ? String(localized: "Regex pattern")
            : String(localized: "Wrong Text")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            VStack(alignment: .leading, spacing: 20) {
                Text(viewModel.editType == .term
                     ? String(localized: "Terms are sent only to engines that support transcription-time biasing")
                     : String(localized: "Corrections replace text after transcription"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                GroupBox(viewModel.editType == .term ? String(localized: "Term") : String(localized: "Correction")) {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(originalFieldTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            TextField(
                                viewModel.editType == .term
                                    ? String(localized: "e.g. Kubernetes")
                                    : viewModel.editIsRegex
                                    ? #"\s+colon\b"#
                                    : String(localized: "e.g. kubernetees"),
                                text: $viewModel.editOriginal
                            )
                            .textFieldStyle(.roundedBorder)
                            .focused($focusedField, equals: .original)
                            .accessibilityLabel(originalFieldTitle)

                            if let error = viewModel.editValidationError {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .accessibilityLabel(String(localized: "Error: \(error)"))
                            }
                        }

                        if viewModel.editType == .correction {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(String(localized: "Correct Text"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                TextField(String(localized: "e.g. Kubernetes"), text: $viewModel.editReplacement)
                                    .textFieldStyle(.roundedBorder)
                                    .focused($focusedField, equals: .replacement)
                                    .disabled(viewModel.lockedCorrectionReplacement != nil)
                                    .accessibilityLabel(String(localized: "Correct Text"))

                                if viewModel.lockedCorrectionReplacement != nil {
                                    Text(localizedAppText(
                                        "The correct text is fixed by the selected group.",
                                        de: "Die ausgewählte Gruppe gibt den korrekten Text vor."
                                    ))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }

                        if viewModel.editType == .correction {
                            Toggle(String(localized: "Regular expression"), isOn: $viewModel.editIsRegex)

                            if viewModel.editIsRegex {
                                Text(String(localized: #"Replaces every regex match. Use \n for a new line, \t for a tab, \s for a space, or \\ for a backslash. $1 stays literal."#))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }

                        Toggle(String(localized: "Case sensitive"), isOn: $viewModel.editCaseSensitive)
                    }
                    .padding(.vertical, 8)
                }

                if viewModel.editType == .term {
                    GroupBox(String(localized: "Boosting")) {
                        VStack(alignment: .leading, spacing: 12) {
                            Picker(String(localized: "Boosting"), selection: $viewModel.editTermBoostingMode) {
                                ForEach(DictionaryViewModel.TermBoostingMode.allCases) { mode in
                                    Text(mode.displayName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()

                            if viewModel.editTermBoostingMode == .advanced {
                                HStack(spacing: 10) {
                                    Text(String(localized: "Threshold"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)

                                    Slider(
                                        value: $viewModel.editAdvancedCtcMinSimilarity,
                                        in: DictionaryViewModel.minimumAdvancedCtcMinSimilarity...DictionaryViewModel.maximumAdvancedCtcMinSimilarity
                                    )
                                    .accessibilityLabel(localizedAppText(
                                        "Threshold",
                                        de: "Schwellenwert",
                                        ja: "しきい値",
                                        zh: "阈值"
                                    ))
                                    .accessibilityValue(advancedThresholdText)

                                    Text(advancedThresholdText)
                                        .font(.caption)
                                        .monospacedDigit()
                                        .frame(width: 36, alignment: .trailing)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
            .padding()

            Spacer()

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
                    if !viewModel.isEditing {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!viewModel.canSaveEditing)
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
        }
        .frame(width: 430, height: viewModel.editType == .term ? 455 : viewModel.editIsRegex ? 490 : 380)
        .onAppear {
            focusedField = .original
        }
    }
}

// MARK: - FlowLayout

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = FlowResult(in: proposal.width ?? 0, subviews: subviews, spacing: spacing)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = FlowResult(in: bounds.width, subviews: subviews, spacing: spacing)
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX + result.positions[index].x,
                                      y: bounds.minY + result.positions[index].y),
                         proposal: .unspecified)
        }
    }

    struct FlowResult {
        var size: CGSize = .zero
        var positions: [CGPoint] = []

        init(in maxWidth: CGFloat, subviews: Subviews, spacing: CGFloat) {
            var x: CGFloat = 0
            var y: CGFloat = 0
            var rowHeight: CGFloat = 0

            for subview in subviews {
                let size = subview.sizeThatFits(.unspecified)

                if x + size.width > maxWidth && x > 0 {
                    x = 0
                    y += rowHeight + spacing
                    rowHeight = 0
                }

                positions.append(CGPoint(x: x, y: y))
                rowHeight = max(rowHeight, size.height)
                x += size.width + spacing
            }

            self.size = CGSize(width: maxWidth, height: y + rowHeight)
        }
    }
}
