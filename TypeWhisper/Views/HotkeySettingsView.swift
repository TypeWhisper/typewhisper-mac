import Combine
import CoreGraphics
import SwiftUI
import TypeWhisperModuleKit

struct HotkeySettingsView: View {
    @ObservedObject private var dictation = DictationViewModel.shared
    @State private var secureInputDiagnostics = SecureInputDiagnosticsProvider.snapshot()
    private let secureInputRefresh = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            SettingsPageHeader(String(localized: "Hotkeys"))
            Divider()

            Form {
                if secureInputDiagnostics.isActive {
                    Section {
                    Label {
                        Text(String(localized: "Secure Input is active in \(secureInputDiagnostics.userFacingOwner). Standard key+modifier shortcuts should keep working. Fallback-only shortcut types may not work until that app leaves password or sensitive input."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    }
                }

                #if APPSTORE
                Section(localizedAppText("Dictation", de: "Diktat", ja: "音声入力", zh: "听写", es: "Dictado", ru: "Диктовка")) {
                    MultiHotkeySlotRecorder(
                        slot: .hybrid,
                        title: SetupWizardDefaultHotkey.dictateTitle,
                        subtitle: SetupWizardDefaultHotkey.dictateDescription
                    )

                    // Shortcuts from an earlier version keep working and can be changed or removed.
                    if !dictation.hotkeys(for: .pushToTalk).isEmpty {
                        MultiHotkeySlotRecorder(
                            slot: .pushToTalk,
                            title: String(localized: "Push-to-Talk"),
                            subtitle: String(localized: "Hold to record, release to stop.")
                        )
                    }

                    if !dictation.hotkeys(for: .toggle).isEmpty {
                        MultiHotkeySlotRecorder(
                            slot: .toggle,
                            title: String(localized: "Toggle"),
                            subtitle: String(localized: "Press to start, press again to stop.")
                        )
                    }

                    DirectInsertionShortcutHint()
                }
                #else
                Section(String(localized: "Hotkeys")) {
                MultiHotkeySlotRecorder(
                    slot: .hybrid,
                    title: String(localized: "Hybrid"),
                    subtitle: String(localized: "Short press to toggle, hold to push-to-talk.")
                )

                MultiHotkeySlotRecorder(
                    slot: .pushToTalk,
                    title: String(localized: "Push-to-Talk"),
                    subtitle: String(localized: "Hold to record, release to stop.")
                )

                MultiHotkeySlotRecorder(
                    slot: .toggle,
                    title: String(localized: "Toggle"),
                    subtitle: String(localized: "Press to start, press again to stop.")
                )

                #if !APPSTORE
                MicrophoneKeyPicker()
                #endif
            }

                #endif

                Section(localizedAppText("Workflow Palette", de: "Workflow-Palette")) {
                MultiHotkeySlotRecorder(
                    slot: .promptPalette,
                    title: localizedAppText("Palette shortcut", de: "Palette-Shortcut"),
                    subtitle: nil
                )

                Text(localizedAppText(
                    "Select or copy text in any app, press the shortcut, and choose a manual workflow to process the text.",
                    de: "Markiere oder kopiere Text in einer App, drücke den Shortcut und wähle einen manuellen Workflow für die Verarbeitung."
                ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

                Section(String(localized: "settings.tab.recorder")) {
                MultiHotkeySlotRecorder(
                    slot: .recorderToggle,
                    title: String(localized: "recorder.shortcut.title"),
                    subtitle: String(localized: "recorder.shortcut.description")
                )
            }

                Section(String(localized: "Recent Transcriptions")) {
                MultiHotkeySlotRecorder(
                    slot: .recentTranscriptions,
                    title: String(localized: "Recent transcription shortcut"),
                    subtitle: String(localized: "Open your latest transcriptions and insert one into the focused app.")
                )

                MultiHotkeySlotRecorder(
                    slot: .copyLastTranscription,
                    title: String(localized: "Copy last transcription shortcut"),
                    subtitle: String(localized: "Copy your latest transcription to the clipboard.")
                )

                MultiHotkeySlotRecorder(
                    slot: .pasteLastTranscription,
                    title: String(localized: "Paste last transcription shortcut"),
                    subtitle: String(localized: "Insert your latest transcription into the focused app.")
                )

                MultiHotkeySlotRecorder(
                    slot: .correctLastDictation,
                    title: String(localized: "Correct last dictation shortcut"),
                    subtitle: String(localized: "correctLastDictation.shortcut.description")
                )
                }

                Section(String(localized: "askHistory.title")) {
                MultiHotkeySlotRecorder(
                    slot: .askHistory,
                    title: String(localized: "askHistory.shortcut.title"),
                    subtitle: String(localized: "askHistory.shortcut.description")
                )
                }

                ForEach(moduleActionGroups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.actions) { action in
                            ModuleHotkeyActionRecorder(action: action)
                        }
                    }
                }

                #if !APPSTORE
                Section(localizedAppText("Dictation Undo", de: "Diktat rückgängig")) {
                MultiHotkeySlotRecorder(
                    slot: .undoLastDictation,
                    title: localizedAppText("Undo last dictation shortcut", de: "Shortcut „Letztes Diktat rückgängig“"),
                    subtitle: localizedAppText(
                        "Delete the text inserted by the most recent dictation.",
                        de: "Löscht den Text des zuletzt eingefügten Diktats."
                    )
                )

                MultiHotkeySlotRecorder(
                    slot: .restoreRawTranscript,
                    title: localizedAppText("Restore raw transcript shortcut", de: "Shortcut „Rohtext wiederherstellen“"),
                    subtitle: localizedAppText(
                        "Replace the last inserted dictation with its raw transcript.",
                        de: "Ersetzt das zuletzt eingefügte Diktat durch sein Roh-Transkript."
                    )
                )
                }
                #endif
            }
            .formStyle(.grouped)
            .padding(.horizontal, SettingsLayoutMetrics.pagePadding)
            .padding(.bottom, SettingsLayoutMetrics.pagePadding)
        }
        .frame(minWidth: 500, minHeight: 300)
        .onReceive(secureInputRefresh) { _ in
            secureInputDiagnostics = SecureInputDiagnosticsProvider.snapshot()
        }
    }

    /// The modules' hotkey actions by their group, in the order they come.
    private var moduleActionGroups: [(title: String, actions: [ModuleHotkeyAction])] {
        var groups: [(title: String, actions: [ModuleHotkeyAction])] = []
        for action in ServiceContainer.shared.moduleRegistry.contributions.hotkeyActions {
            let title = action.group ?? ""
            if let index = groups.firstIndex(where: { $0.title == title }) {
                groups[index].actions.append(action)
            } else {
                groups.append((title, [action]))
            }
        }
        return groups
    }
}

#if !APPSTORE
/// Only the direct edition can suppress the system's dictation action.
struct MicrophoneKeyPicker: View {
    @ObservedObject private var dictation = DictationViewModel.shared
    @ObservedObject private var hotkeys = ServiceContainer.shared.hotkeyService
    @ObservedObject private var siriPanel = SiriPanelMonitor.shared
    /// During setup the mode cards already choose how recording works.
    var setupMode: HotkeySlotType? = nil

    var body: some View {
        let selection = hotkeys.microphoneKeySlot
        let conflict = hotkeys.microphoneKeyConflict
        let needsPermission = dictation.needsAccessibilityPermission
        let canAssign = !needsPermission && conflict == nil

        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionSpacing) {
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if let setupMode {
                        Toggle(String(localized: "Use the microphone key"), isOn: Binding(
                            get: { hotkeys.microphoneKeySlot != nil },
                            set: { dictation.setMicrophoneKeySlot($0 ? setupMode : nil) }
                        ))
                        .onChange(of: setupMode) { previous, next in
                            if hotkeys.microphoneKeySlot == previous {
                                dictation.setMicrophoneKeySlot(next)
                            }
                        }
                    } else {
                        Picker(String(localized: "Microphone key"), selection: Binding(
                            get: { hotkeys.microphoneKeySlot },
                            set: { dictation.setMicrophoneKeySlot($0) }
                        )) {
                            Text(String(localized: "Off")).tag(nil as HotkeySlotType?)
                            Group {
                                Text(String(localized: "Hybrid")).tag(HotkeySlotType.hybrid as HotkeySlotType?)
                                Text(String(localized: "Push-to-Talk")).tag(HotkeySlotType.pushToTalk as HotkeySlotType?)
                                Text(String(localized: "Toggle")).tag(HotkeySlotType.toggle as HotkeySlotType?)
                            }
                            .disabled(!canAssign)
                        }
                        .pickerStyle(.menu)
                    }
                }
                .disabled(hotkeys.currentMode != nil || (selection == nil && !canAssign))

                if needsPermission {
                    Text(String(localized: "The microphone key requires Accessibility access."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Grant Access")) { dictation.requestAccessibilityPermission() }
                        .buttonStyle(.link)
                } else {
                    Text(hint(for: conflict))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if selection == .toggle && !needsPermission {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "Hold for Siri (experimental)"), isOn: $hotkeys.microphoneKeyHoldForSiri)
                        .disabled(hotkeys.currentMode != nil || conflict != nil)
                    if hotkeys.microphoneKeyHoldForSiri {
                        Text(String(localized: "Tap and release to start or stop TypeWhisper. Hold for half a second when idle to open Siri. Dismiss Siri using its normal controls or click outside before dictating again. If TypeWhisper cannot confirm Siri has closed, the microphone key is ignored. Siri must be on and its icon visible in the menu bar."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if hotkeys.siriKeyboardInputNeedsAttention {
                            Text(String(localized: "If the microphone key does not respond, allow Input Monitoring for TypeWhisper in System Settings and restart TypeWhisper."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if !hotkeys.siriInputMonitoringGranted {
                                Button(String(localized: "Input Monitoring")) {
                                    if !CGRequestListenEventAccess(),
                                       let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
                                        NSWorkspace.shared.open(url)
                                    }
                                    hotkeys.updateSiriKeyboardAccessHint()
                                }
                                .buttonStyle(.link)
                            }
                        }
                        if siriPanel.lastSnapshot == .unavailable {
                            Label(String(localized: "Siri status is unavailable. Check Accessibility access or turn off Hold for Siri to use the microphone key for TypeWhisper only."), systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hint(for conflict: HotkeyService.MicrophoneKeyConflict?) -> String {
        switch conflict {
        case .assigned:
            String(localized: "The microphone key is assigned to another shortcut. Remove that assignment first.")
        case .fn:
            String(localized: "Remove the standalone Fn shortcut first so Fn + F5 stays available.")
        case nil:
            String(localized: "On supported keyboards, the microphone key starts TypeWhisper instead of Apple Dictation. With the default layout, Fn + this key still sends F5. Globe may also trigger this shortcut if set to Dictation.")
        }
    }
}
#endif

/// The shortcuts of one module's hotkey action, recorded like those of a slot.
private struct ModuleHotkeyActionRecorder: View {
    @ObservedObject private var dictation = DictationViewModel.shared
    /// Publishes every change of a module action's shortcuts, also those another row or slot made.
    @ObservedObject private var hotkeyService = ServiceContainer.shared.hotkeyService
    let action: ModuleHotkeyAction

    var body: some View {
        let _ = hotkeyService.moduleActionHotkeysRevision
        let hotkeys = hotkeyService.hotkeys(forModuleAction: action.id)

        Group {
            if hotkeys.isEmpty {
                HotkeyRecorderView(
                    label: "",
                    title: action.title,
                    subtitle: action.subtitle,
                    onRecord: { hotkey in record(hotkey) },
                    onClear: { save([]) },
                    fnF5Conflict: { candidate in replacementHasFnF5Conflict(candidate) }
                )
            } else {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(action.title)
                        if let subtitle = action.subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 12)

                    HStack(spacing: 8) {
                        ForEach(hotkeys, id: \.self) { hotkey in
                            HotkeyRecorderView(
                                label: HotkeyService.displayName(for: hotkey),
                                presentation: .compactChip,
                                onRecord: { newHotkey in record(newHotkey, replacing: hotkey) },
                                onClear: { save(hotkeyService.hotkeys(forModuleAction: action.id).filter { $0 != hotkey }) },
                                hotkey: hotkey,
                                fnF5Conflict: { candidate in replacementHasFnF5Conflict(candidate, replacing: hotkey) }
                            )
                        }

                        HotkeyRecorderView(
                            label: "",
                            title: localizedAppText("Add Shortcut", de: "Shortcut hinzufügen"),
                            presentation: .iconButton(systemName: "plus.circle"),
                            onRecord: { hotkey in record(hotkey) },
                            onClear: {},
                            fnF5Conflict: { candidate in replacementHasFnF5Conflict(candidate) }
                        )
                    }
                }
            }
        }
    }

    private func replacementHasFnF5Conflict(_ hotkey: UnifiedHotkey, replacing existingHotkey: UnifiedHotkey? = nil) -> Bool {
        guard let hotkeys = proposedHotkeys(recording: hotkey, replacing: existingHotkey) else { return false }
        return hotkeyService.fnF5Conflict(setting: hotkeys, forModuleAction: action.id)
    }

    private func proposedHotkeys(recording hotkey: UnifiedHotkey, replacing existingHotkey: UnifiedHotkey?) -> [UnifiedHotkey]? {
        // A workflow keeps its shortcut, as in the workflow editor.
        guard hotkeyService.isHotkeyAssignedToWorkflow(hotkey, excludingWorkflowId: nil) == nil else { return nil }
        var hotkeys = hotkeyService.hotkeys(forModuleAction: action.id)
        if let existingHotkey, let index = hotkeys.firstIndex(of: existingHotkey) {
            hotkeys[index] = hotkey
            hotkeys = hotkeys.enumerated().filter { $0.offset == index || !$0.element.conflicts(with: hotkey) }.map(\.element)
        } else {
            guard !hotkeys.contains(where: { $0.conflicts(with: hotkey) }) else { return nil }
            hotkeys.append(hotkey)
        }
        return hotkeys
    }

    private func record(_ hotkey: UnifiedHotkey, replacing existingHotkey: UnifiedHotkey? = nil) {
        guard let hotkeys = proposedHotkeys(recording: hotkey, replacing: existingHotkey),
              !hotkeyService.fnF5Conflict(setting: hotkeys, forModuleAction: action.id) else { return }
        // A slot that has the shortcut gives it up; another module action does so in `save`.
        if let conflict = dictation.isHotkeyAssigned(hotkey, excluding: .moduleAction) {
            dictation.removeConflictingHotkey(hotkey, for: conflict)
        }
        save(hotkeys)
    }

    private func save(_ hotkeys: [UnifiedHotkey]) {
        hotkeyService.setHotkeys(hotkeys, forModuleAction: action.id)
    }
}

private struct MultiHotkeySlotRecorder: View {
    @ObservedObject private var dictation = DictationViewModel.shared

    let slot: HotkeySlotType
    let title: String
    let subtitle: String?

    var body: some View {
        let hotkeys = dictation.hotkeys(for: slot)

        Group {
            if hotkeys.isEmpty {
                HotkeyRecorderView(
                    label: "",
                    title: title,
                    subtitle: subtitle,
                    onRecord: { hotkey in record(hotkey) },
                    onClear: { dictation.clearHotkey(for: slot) }
                )
            } else {
                assignedHotkeysRow(hotkeys)
            }
        }
    }

    private func assignedHotkeysRow(_ hotkeys: [UnifiedHotkey]) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                ForEach(hotkeys, id: \.self) { hotkey in
                    HotkeyRecorderView(
                        label: HotkeyService.displayName(for: hotkey),
                        presentation: .compactChip,
                        onRecord: { newHotkey in record(newHotkey, replacing: hotkey) },
                        onClear: { dictation.removeHotkey(hotkey, for: slot) },
                        hotkey: hotkey
                    )
                }

                addShortcutButton
            }
        }
    }

    private var addShortcutButton: some View {
        HotkeyRecorderView(
            label: "",
            title: localizedAppText("Add Shortcut", de: "Shortcut hinzufügen"),
            presentation: .iconButton(systemName: "plus.circle"),
            onRecord: { hotkey in record(hotkey) },
            onClear: {}
        )
    }

    private func record(_ hotkey: UnifiedHotkey, replacing existingHotkey: UnifiedHotkey? = nil) {
        if let existingHotkey, existingHotkey.conflicts(with: hotkey) {
            dictation.replaceHotkey(existingHotkey, with: hotkey, for: slot)
            return
        }

        let currentHotkeys = dictation.hotkeys(for: slot)
        if currentHotkeys.contains(where: { candidate in
            if let existingHotkey, candidate == existingHotkey {
                return false
            }
            return candidate.conflicts(with: hotkey)
        }) {
            return
        }

        if let conflict = dictation.isHotkeyAssigned(hotkey, excluding: slot) {
            dictation.removeConflictingHotkey(hotkey, for: conflict)
        }

        if let existingHotkey {
            dictation.replaceHotkey(existingHotkey, with: hotkey, for: slot)
        } else {
            dictation.addHotkey(hotkey, for: slot)
        }
    }
}
