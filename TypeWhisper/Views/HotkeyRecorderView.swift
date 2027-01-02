import SwiftUI

struct HotkeyRecorderView: View {
    enum Presentation {
        case row
        case iconButton(systemName: String)
        case compactChip
    }

    let label: String
    var title: String = String(localized: "Dictation shortcut")
    var subtitle: String? = nil
    var presentation: Presentation = .row
    var trailingAccessory: AnyView = AnyView(EmptyView())
    let onRecord: (UnifiedHotkey) -> Void
    let onClear: () -> Void
    /// The hotkey this editor represents, when editing an existing assignment.
    /// Used to preload the visual keyboard. Nil when recording a new shortcut.
    var hotkey: UnifiedHotkey? = nil
    /// Conflict preview for the visual keyboard. Defaults to a global-slot
    /// check through the shared hotkey service — the same source of truth the
    /// recorder validates against on save.
    var visualKeyboardExistingAssignment: ((UnifiedHotkey) -> String?)? = nil

    /// Draft editors can check the pending configuration rather than the stored one.
    var fnF5Conflict: ((UnifiedHotkey) -> Bool)? = nil
    @State private var showFnF5Conflict = false
    @State private var isRecording = false
    @State private var showVisualKeyboard = false
    @State private var visualKeyboardSession = UUID()
    @State private var pendingModifiers: NSEvent.ModifierFlags = []
    @State private var peakModifiers: NSEvent.ModifierFlags = []
    @State private var pendingModifierKeyCodes: Set<UInt16> = []
    @State private var peakModifierKeyCodes: Set<UInt16> = []
    @State private var localMonitor: Any?
    @State private var globalMonitor: Any?
    @State private var modifierReleaseTimer: DispatchWorkItem?
    private static var activeRecorder: UUID?
    @State private var id = UUID()
    // Double-tap recording state
    @State private var firstTapHotkey: UnifiedHotkey?
    @State private var firstTapDisplayName: String?
    @State private var doubleTapTimer: DispatchWorkItem?

    var body: some View {
        Group {
            switch presentation {
            case .row:
                rowBody
            case .iconButton(let systemName):
                iconButtonBody(systemName: systemName)
            case .compactChip:
                compactChipBody
            }
        }
        .sheet(isPresented: $showVisualKeyboard) {
            VisualShortcutKeyboardView(
                editingHotkey: hotkey,
                existingAssignmentDescription: visualKeyboardExistingAssignment ?? Self.globalSlotAssignmentDescription(for:),
                onSave: { newHotkey in
                    showVisualKeyboard = false
                    saveRecordedHotkey(newHotkey)
                },
                onClear: {
                    showVisualKeyboard = false
                    onClear()
                },
                onCancel: {
                    showVisualKeyboard = false
                }
            )
            .id(visualKeyboardSession)
        }
        .alert(HotkeyService.fnF5ConflictMessage, isPresented: $showFnF5Conflict) {
            Button(String(localized: "OK")) {}
        }
    }

    private func saveRecordedHotkey(_ candidate: UnifiedHotkey) {
        let blocked = fnF5Conflict?(candidate) ?? ServiceContainer.shared.hotkeyService.fnF5Conflict(
            adding: [candidate], replacing: hotkey.map { [$0] } ?? []
        )
        if blocked { showFnF5Conflict = true } else { onRecord(candidate) }
    }

    private var rowBody: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            recorderControl

            if !isRecording {
                visualKeyboardButton
                trailingAccessory
            }
        }
    }

    @ViewBuilder
    private func iconButtonBody(systemName: String) -> some View {
        if isRecording {
            Button {
                cancelRecording()
            } label: {
                Text(recordingLabel)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Recording shortcut - press a key or Escape to cancel"))
        } else {
            HStack(spacing: 4) {
                Button {
                    startRecording()
                } label: {
                    Image(systemName: systemName)
                        .imageScale(.medium)
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help(title)
                .accessibilityLabel(title)
                visualKeyboardButton
            }
        }
    }

    @ViewBuilder
    private var compactChipBody: some View {
        if isRecording {
            Button {
                cancelRecording()
            } label: {
                Text(recordingLabel)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Recording shortcut - press a key or Escape to cancel"))
        } else if !label.isEmpty {
            recordedShortcutControl
        }
    }

    @ViewBuilder
    private var recorderControl: some View {
        if isRecording {
            Button {
                cancelRecording()
            } label: {
                Text(recordingLabel)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Recording shortcut - press a key or Escape to cancel"))
        } else if label.isEmpty {
            Button {
                startRecording()
            } label: {
                Text(String(localized: "Record Shortcut"))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(String(localized: "Record shortcut for \(title)"))
        } else {
            recordedShortcutControl
        }
    }

    private var recordedShortcutControl: some View {
        HStack(spacing: 4) {
            Button {
                startRecording()
            } label: {
                Text(label)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Current shortcut: \(label). Click to change."))
            visualKeyboardButton
            Button {
                onClear()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Clear shortcut"))
            .accessibilityLabel(localizedAppText(
                "Clear shortcut for \(title)",
                de: "Tastenkürzel für „\(title)“ entfernen",
                ja: "「\(title)」のショートカットキーを削除",
                zh: "清除“\(title)”的快捷键",
                es: "Borrar el atajo de \(title)",
                ru: "Удалить сочетание клавиш для «\(title)»"
            ))
        }
        .fixedSize()
    }

    /// Opens the visual keyboard map. Complements the event-driven recorder:
    /// saving calls the same `onRecord`, so validation is identical.
    private var visualKeyboardButton: some View {
        Button {
            visualKeyboardSession = UUID()
            showVisualKeyboard = true
        } label: {
            Image(systemName: "keyboard")
                .imageScale(.medium)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(String(localized: "Edit with visual keyboard"))
        .accessibilityLabel(localizedAppText(
            "Edit shortcut for \(title) with visual keyboard",
            de: "Tastenkürzel für „\(title)“ mit visueller Tastatur bearbeiten",
            ja: "「\(title)」のショートカットキーをビジュアルキーボードで編集",
            zh: "使用可视化键盘编辑“\(title)”的快捷键",
            es: "Editar el atajo de \(title) con el teclado visual",
            ru: "Изменить сочетание для «\(title)» на экранной клавиатуре"
        ))
    }

    /// Default conflict preview for the visual keyboard: the global slots, via the
    /// same hotkey service the recorder validates against on save.
    static func globalSlotAssignmentDescription(for candidate: UnifiedHotkey) -> String? {
        guard let slot = ServiceContainer.shared.hotkeyService.isHotkeyAssignedToGlobalSlot(candidate) else {
            return nil
        }
        return assignmentDescription(for: slot, hotkey: candidate)
    }

    /// Localized name of a conflicting global slot, without an English sentence wrapper.
    /// For the slot of the modules' actions, the title of the action that has `hotkey`.
    static func assignmentDescription(for slot: HotkeySlotType, hotkey: UnifiedHotkey? = nil) -> String {
        if slot == .moduleAction,
           let hotkey,
           let id = ServiceContainer.shared.hotkeyService.moduleAction(assignedTo: hotkey),
           let action = ServiceContainer.shared.moduleRegistry.hotkeyAction(withID: id) {
            return action.title
        }
        return globalSlotDisplayName(slot)
    }

    private static func globalSlotDisplayName(_ slot: HotkeySlotType) -> String {
        switch slot {
        case .hybrid:
            #if APPSTORE
            return SetupWizardDefaultHotkey.dictateTitle
            #else
            return String(localized: "Hybrid")
            #endif
        case .pushToTalk: return String(localized: "Push-to-Talk")
        case .toggle: return String(localized: "Toggle")
        case .promptPalette: return String(localized: "Palette shortcut")
        case .recentTranscriptions: return String(localized: "Recent transcription shortcut")
        case .copyLastTranscription: return String(localized: "Copy last transcription shortcut")
        case .pasteLastTranscription: return String(localized: "Paste last transcription shortcut")
        case .recorderToggle: return String(localized: "recorder.shortcut.title")
        case .undoLastDictation: return localizedAppText("Undo Last Dictation", de: "Letztes Diktat rückgängig")
        case .restoreRawTranscript: return localizedAppText("Restore Raw Transcript", de: "Rohtext wiederherstellen")
        case .correctLastDictation: return String(localized: "Correct Last Dictation")
        case .askHistory: return String(localized: "askHistory.title")
        case .moduleAction: return String(localized: "Hotkeys")
        }
    }

    private var recordingLabel: String {
        if let displayName = firstTapDisplayName {
            return "\(displayName) - \(String(localized: "tap again for double-tap…"))"
        }

        return pendingModifierString.isEmpty
            ? String(localized: "Press a key or mouse button…")
            : pendingModifierString
    }

    private var pendingModifierString: String {
        if !pendingModifierKeyCodes.isEmpty {
            return HotkeyService.displayName(
                forModifierKeyCodes: pendingModifierKeyCodes,
                modifierFlags: pendingModifiers
            )
        }

        var parts: [String] = []
        if pendingModifiers.contains(.function) { parts.append("Fn") }
        if pendingModifiers.contains(.control) { parts.append("⌃") }
        if pendingModifiers.contains(.option) { parts.append("⌥") }
        if pendingModifiers.contains(.shift) { parts.append("⇧") }
        if pendingModifiers.contains(.command) { parts.append("⌘") }
        return parts.joined()
    }

#if APPSTORE
    /// Key codes of F1 to F20.
    static let functionKeyCodes: Set<UInt16> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
    ]
#endif

    private func startRecording() {
        if let activeId = Self.activeRecorder, activeId != id {
            return
        }
        Self.activeRecorder = id
        isRecording = true
        pendingModifiers = []
        peakModifiers = []
        pendingModifierKeyCodes = []
        peakModifierKeyCodes = []
        ServiceContainer.shared.hotkeyService.suspendMonitoring()

        // Local monitor - can swallow events (return nil)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged, .otherMouseDown]) { event in
            let handled = handleRecorderEvent(event)
            return handled ? nil : event
        }

        // Global monitor - captures events intercepted by macOS (e.g. Ctrl+Space for input switching)
        // Global key monitors need Accessibility, which the App Store edition cannot get.
#if !APPSTORE
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .flagsChanged, .otherMouseDown]) { event in
            handleRecorderEvent(event)
        }
#endif
    }

    /// Shared event processing for both local and global monitors.
    /// Returns true if the event was handled (consumed).
    @discardableResult
    private func handleRecorderEvent(_ event: NSEvent) -> Bool {
        guard isRecording else { return false }

        if event.type == .flagsChanged {
            let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
            let current = event.modifierFlags.intersection(relevantMask)
            let currentModifierKeyCodes = modifierKeyCodes(for: event, currentModifiers: current)

            // Track peak modifier set (most modifiers held simultaneously)
            if current.isSuperset(of: peakModifiers) {
                peakModifiers = current
                peakModifierKeyCodes.formUnion(currentModifierKeyCodes)
            }

            if current.isEmpty, !pendingModifiers.isEmpty {
                let modifierList: [NSEvent.ModifierFlags] = [.command, .option, .control, .shift, .function]
                let peakCount = modifierList.filter { peakModifiers.contains($0) }.count

                // Build the candidate single-tap hotkey for this release
                let candidateHotkey: UnifiedHotkey?
                if peakCount > 1 {
                    candidateHotkey = UnifiedHotkey(
                        keyCode: UnifiedHotkey.modifierComboKeyCode,
                        modifierFlags: peakModifiers.rawValue,
                        isFn: false,
                        modifierKeyCodes: modifierKeyCodesForRecordedCombo()
                    )
                } else if peakModifiers.contains(.function) {
                    candidateHotkey = UnifiedHotkey(keyCode: 0, modifierFlags: 0, isFn: true)
                } else if HotkeyService.modifierKeyCodes.contains(event.keyCode) {
                    candidateHotkey = UnifiedHotkey(keyCode: event.keyCode, modifierFlags: 0, isFn: false)
                } else {
                    candidateHotkey = nil
                }

                if let candidate = candidateHotkey {
                    // Check if this is a second tap of the same key (double-tap detection)
                    if let firstTap = firstTapHotkey, firstTap == candidate {
                        // Second tap - finish as double-tap
                        doubleTapTimer?.cancel()
                        doubleTapTimer = nil
                        let doubleTapHotkey = UnifiedHotkey(
                            keyCode: candidate.keyCode,
                            modifierFlags: candidate.modifierFlags,
                            isFn: candidate.isFn,
                            isDoubleTap: true,
                            modifierKeyCodes: candidate.modifierKeyCodes
                        )
                        let work = DispatchWorkItem { [self] in
                            finishRecording(doubleTapHotkey)
                        }
                        modifierReleaseTimer = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
                    } else {
                        // First tap - wait for possible second tap
                        doubleTapTimer?.cancel()
                        firstTapHotkey = candidate
                        firstTapDisplayName = HotkeyService.displayName(for: candidate)
                        let singleTapHotkey = candidate
                        let work = DispatchWorkItem { [self] in
                            // Timer expired - finish as single-tap
                            firstTapHotkey = nil
                            firstTapDisplayName = nil
                            finishRecording(singleTapHotkey)
                        }
                        doubleTapTimer = work
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
                    }
                    pendingModifiers = []
                    peakModifiers = []
                    pendingModifierKeyCodes = []
                    peakModifierKeyCodes = []
                    return true
                }
            }

            pendingModifiers = current
            pendingModifierKeyCodes = currentModifierKeyCodes
            return true
        }

        if event.type == .otherMouseDown {
            modifierReleaseTimer?.cancel()
            modifierReleaseTimer = nil

            let buttonNumber = UInt16(event.buttonNumber)
            let candidate = UnifiedHotkey(mouseButton: buttonNumber)

            // Double-tap detection for mouse buttons
            if let firstTap = firstTapHotkey, firstTap == candidate {
                doubleTapTimer?.cancel()
                doubleTapTimer = nil
                let doubleTapHotkey = UnifiedHotkey(mouseButton: buttonNumber, isDoubleTap: true)
                let work = DispatchWorkItem { [self] in
                    finishRecording(doubleTapHotkey)
                }
                modifierReleaseTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
            } else {
                doubleTapTimer?.cancel()
                firstTapHotkey = candidate
                firstTapDisplayName = HotkeyService.displayName(for: candidate)
                let singleTapHotkey = candidate
                let work = DispatchWorkItem { [self] in
                    firstTapHotkey = nil
                    firstTapDisplayName = nil
                    finishRecording(singleTapHotkey)
                }
                doubleTapTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            }
            return true
        }

        if event.type == .keyDown {
            modifierReleaseTimer?.cancel()
            modifierReleaseTimer = nil

            if event.keyCode == 0x35, pendingModifiers.isEmpty {
                cancelRecording()
                return true
            }

            let relevantMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
#if APPSTORE
            // The sandbox cannot suppress Apple Dictation with a listen-only tap.
            if event.keyCode == UnifiedHotkey.microphoneKeyCode {
                cancelRecording()
                return false
            }
            // macOS sets the Fn flag on every F-key event. The App Store edition
            // registers these keys as Carbon hotkeys, which ignore it, so record
            // F13 as "F13" rather than "Fn F13".
            let recordedMask = HotkeyRecorderView.functionKeyCodes.contains(event.keyCode)
                ? relevantMask.subtracting(.function)
                : relevantMask
            let modifiers = event.modifierFlags.intersection(recordedMask).rawValue
#else
            let modifiers = event.modifierFlags.intersection(relevantMask).rawValue
#endif

            finishRecording(UnifiedHotkey(keyCode: event.keyCode, modifierFlags: modifiers, isFn: false))
            return true
        }

        return false
    }

    private func finishRecording(_ hotkey: UnifiedHotkey) {
        modifierReleaseTimer?.cancel()
        modifierReleaseTimer = nil
        doubleTapTimer?.cancel()
        doubleTapTimer = nil
        firstTapHotkey = nil
        firstTapDisplayName = nil
        if Self.activeRecorder == id {
            Self.activeRecorder = nil
        }
        isRecording = false
        pendingModifiers = []
        peakModifiers = []
        pendingModifierKeyCodes = []
        peakModifierKeyCodes = []
        removeMonitors()
        ServiceContainer.shared.hotkeyService.resumeMonitoring()
        saveRecordedHotkey(hotkey)
    }

    private func cancelRecording() {
        modifierReleaseTimer?.cancel()
        modifierReleaseTimer = nil
        doubleTapTimer?.cancel()
        doubleTapTimer = nil
        firstTapHotkey = nil
        firstTapDisplayName = nil
        if Self.activeRecorder == id {
            Self.activeRecorder = nil
        }
        isRecording = false
        pendingModifiers = []
        peakModifiers = []
        pendingModifierKeyCodes = []
        peakModifierKeyCodes = []
        removeMonitors()
        ServiceContainer.shared.hotkeyService.resumeMonitoring()
    }

    private func removeMonitors() {
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
    }

    private func modifierKeyCodes(
        for event: NSEvent,
        currentModifiers: NSEvent.ModifierFlags
    ) -> Set<UInt16> {
        let deviceKeyCodes = HotkeyService.modifierKeyCodes(from: event.modifierFlags)
        if !deviceKeyCodes.isEmpty || currentModifiers.isEmpty {
            return deviceKeyCodes
        }

        var updated = pendingModifierKeyCodes
        if HotkeyService.modifierKeyCodes.contains(event.keyCode),
           let flag = HotkeyService.modifierFlagForKeyCode(event.keyCode) {
            if currentModifiers.contains(flag) {
                updated.insert(event.keyCode)
            } else {
                updated.remove(event.keyCode)
            }
        }

        return updated.filter { keyCode in
            guard let flag = HotkeyService.modifierFlagForKeyCode(keyCode) else { return false }
            return currentModifiers.contains(flag)
        }
    }

    private func modifierKeyCodesForRecordedCombo() -> Set<UInt16> {
        let sideAwareFlags: [NSEvent.ModifierFlags] = [.command, .option, .control, .shift]
        let expectedKeyCodeCount = sideAwareFlags.filter { peakModifiers.contains($0) }.count
        guard expectedKeyCodeCount > 0,
              peakModifierKeyCodes.count == expectedKeyCodeCount else {
            return []
        }

        let recordedFlagRawValues = Set(peakModifierKeyCodes.compactMap {
            HotkeyService.modifierFlagForKeyCode($0)?.rawValue
        })
        guard recordedFlagRawValues.count == expectedKeyCodeCount,
              recordedFlagRawValues.allSatisfy({
                  peakModifiers.contains(NSEvent.ModifierFlags(rawValue: $0))
              }) else {
            return []
        }
        return peakModifierKeyCodes
    }
}
