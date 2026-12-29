#if APPSTORE
import SwiftUI

/// What to know about direct insertion with the current dictation shortcut, below it. Shows
/// nothing when it works.
struct DirectInsertionShortcutHint: View {
    @ObservedObject private var dictation = DictationViewModel.shared
    @ObservedObject private var shortcut = DirectInsertionShortcut.shared

    private static let slots: [HotkeySlotType] = [.hybrid, .pushToTalk, .toggle]

    var body: some View {
        let hotkeys = Self.slots.flatMap { dictation.hotkeys(for: $0) }
        switch shortcut.status(for: hotkeys) {
        case .complete:
            EmptyView()
        case .preparing(let hotkey):
            preparingRow(for: hotkey)
        case .unsupported(let hotkey):
            unsupportedRow(for: hotkey)
        }
        if let replacedKey = shortcut.replacedKey(for: hotkeys) {
            replacedRow(for: replacedKey)
        }
    }

    private func preparingRow(for hotkey: UnifiedHotkey) -> some View {
        let name = HotkeyService.displayName(for: hotkey)
        return row(localizedAppText(
            "Getting \(name) ready…",
            de: "\(name) wird vorbereitet …",
            ja: "\(name) を準備しています…",
            zh: "正在准备 \(name)…",
            es: "Preparando \(name)…",
            ru: "Подготовка \(name)…"
        )) {
            ProgressView().controlSize(.small)
        }
        .accessibilityIdentifier("hotkeys.directInsertion.preparing")
    }

    private func unsupportedRow(for hotkey: UnifiedHotkey) -> some View {
        let name = HotkeyService.displayName(for: hotkey)
        return HStack(spacing: 12) {
            row(
                localizedAppText(
                    "\(name) copies your text",
                    de: "\(name) kopiert deinen Text",
                    ja: "\(name) はテキストをコピーします",
                    zh: "\(name) 会复制文本",
                    es: "\(name) copia tu texto",
                    ru: "\(name) копирует текст"
                ),
                detail: localizedAppText(
                    "This key can\u{2019}t insert it directly.",
                    de: "Diese Taste kann ihn nicht direkt einfügen.",
                    ja: "このキーでは直接入力できません。",
                    zh: "此按键无法直接插入文本。",
                    es: "Esta tecla no puede insertarlo directamente.",
                    ru: "Эта клавиша не может вставить его напрямую."
                )
            ) {
                symbol("doc.on.clipboard")
            }
            Spacer(minLength: 0)
            InsertionKeyPicker { key in
                choose(key, insteadOf: hotkey)
            }
        }
    }

    private func replacedRow(for key: InsertionKey) -> some View {
        let name = HotkeyService.displayName(for: key.hotkey)
        return row(
            localizedAppText(
                "\(name) no longer dictates",
                de: "\(name) diktiert nicht mehr",
                ja: "\(name) では音声入力できなくなりました",
                zh: "\(name) 不再用于听写",
                es: "\(name) ya no dicta",
                ru: "\(name) больше не запускает диктовку"
            ),
            detail: localizedAppText(
                "macOS keeps it reserved in text fields.",
                de: "macOS hält die Taste in Textfeldern weiter belegt.",
                ja: "テキストフィールドでは macOS がこのキーを予約したままにします。",
                zh: "macOS 在文本框中仍会占用此键。",
                es: "macOS la mantiene reservada en los campos de texto.",
                ru: "macOS по-прежнему занимает её в текстовых полях."
            )
        ) {
            symbol("info.circle")
        }
        .accessibilityIdentifier("hotkeys.directInsertion.replaced")
    }

    private func choose(_ key: InsertionKey, insteadOf hotkey: UnifiedHotkey) {
        guard let slot = Self.slots.first(where: { dictation.hotkeys(for: $0).contains(hotkey) }) else { return }
        if let conflict = dictation.isHotkeyAssigned(key.hotkey, excluding: slot) {
            dictation.removeConflictingHotkey(key.hotkey, for: conflict)
        }
        dictation.replaceHotkey(hotkey, with: key.hotkey, for: slot)
    }

    private func row(_ title: String, detail: String? = nil, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 10) {
            icon()
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .foregroundStyle(.secondary)
    }
}

/// The keys that can insert text directly.
private struct InsertionKeyPicker: View {
    let onChoose: (InsertionKey) -> Void

    @State private var isOpen = false

    private static let columns: [[InsertionKey]] = {
        let offered = InsertionKey.all.filter(\.offered)
        let functionKeys = offered.filter { $0.hotkey.kind == .bareKey }
        let half = (functionKeys.count + 1) / 2
        return [
            Array(functionKeys.prefix(half)),
            Array(functionKeys.dropFirst(half)),
            offered.filter { $0.hotkey.kind != .bareKey },
        ]
    }()

    var body: some View {
        Button {
            isOpen = true
        } label: {
            HStack(spacing: 6) {
                Text(localizedAppText(
                    "Choose Key",
                    de: "Taste wählen",
                    ja: "キーを選択",
                    zh: "选择按键",
                    es: "Elegir tecla",
                    ru: "Выбрать клавишу"
                ))
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .fixedSize()
        .accessibilityIdentifier("hotkeys.directInsertion.chooseKey")
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            HStack(alignment: .top, spacing: 4) {
                ForEach(Self.columns, id: \.first?.id) { column in
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(column) { key in
                            InsertionKeyButton(title: HotkeyService.displayName(for: key.hotkey)) {
                                isOpen = false
                                onChoose(key)
                            }
                        }
                    }
                }
            }
            .padding(6)
        }
    }
}

private struct InsertionKeyButton: View {
    let title: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 9)
                .frame(minWidth: 52, minHeight: 22, alignment: .leading)
                .foregroundStyle(isHovered ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(isHovered ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
#endif
