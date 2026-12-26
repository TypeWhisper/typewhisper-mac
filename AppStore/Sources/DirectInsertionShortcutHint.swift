#if APPSTORE
import AppKit
import SwiftUI

/// The one step that is missing until dictations go straight into the text field, below the
/// dictation shortcut. Shows nothing when there is none.
struct DirectInsertionShortcutHint: View {
    @ObservedObject private var dictation = DictationViewModel.shared
    @ObservedObject private var shortcut = DirectInsertionShortcut.shared

    var body: some View {
        let hotkeys = [HotkeySlotType.hybrid, .pushToTalk, .toggle].flatMap { dictation.hotkeys(for: $0) }

        Group {
            switch shortcut.status(for: hotkeys) {
            case .complete:
                EmptyView()
            case .textFieldsOnly:
                inputMonitoringRow
            case .needsSystemSettings(let hotkey):
                systemSettingsSteps(for: hotkey)
                    .id(hotkey)
                    .onAppear { shortcut.beginSteps(for: hotkey) }
                    .onDisappear { shortcut.endSteps(for: hotkey) }
            case .unsupported(let hotkey):
                unsupportedRow(for: hotkey)
            }
        }
        .onChange(of: hotkeys) {
            shortcut.hotkeysChanged()
        }
    }

    private var inputMonitoringRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                text(
                    localizedAppText(
                        "Works in text fields only",
                        de: "Funktioniert nur in Textfeldern",
                        ja: "テキストフィールドでのみ動作します",
                        zh: "仅在文本框中有效",
                        es: "Solo funciona en campos de texto",
                        ru: "Работает только в текстовых полях"
                    ),
                    detail: localizedAppText(
                        "With Input Monitoring, the shortcut works everywhere.",
                        de: "Mit der Eingabeüberwachung geht die Taste überall.",
                        ja: "入力監視を許可すると、どこでも使えます。",
                        zh: "允许输入监控后，快捷键在任何位置都有效。",
                        es: "Con la Monitorización de entrada, el atajo funciona en todas partes.",
                        ru: "С доступом к мониторингу ввода сочетание работает везде."
                    )
                )
                Spacer(minLength: 12)
                Button(String(localized: "Grant Access")) {
                    dictation.requestInputMonitoringPermission()
                }
                .controlSize(.small)
                .accessibilityIdentifier("hotkeys.directInsertion.inputMonitoring")
            }
            AppStorePermissionRestartHint(dictation: dictation)
        }
    }

    private func systemSettingsSteps(for hotkey: UnifiedHotkey) -> some View {
        let name = HotkeyService.displayName(for: hotkey)
        return VStack(alignment: .leading, spacing: 10) {
            Text(localizedAppText(
                "Add \(name) to macOS once",
                de: "\(name) einmal in macOS eintragen",
                ja: "\(name) を macOS に一度登録",
                zh: "在 macOS 中添加一次 \(name)",
                es: "Añade \(name) a macOS una vez",
                ru: "Один раз добавьте \(name) в macOS"
            ))
            .fontWeight(.medium)

            step(1, localizedAppText(
                "Open Keyboard Shortcuts > Services > Text",
                de: "Tastaturkurzbefehle > Dienste > Text öffnen",
                ja: "「キーボードショートカット」>「サービス」>「テキスト」を開く",
                zh: "打开“键盘快捷键”>“服务”>“文本”",
                es: "Abre Funciones rápidas de teclado > Servicios > Texto",
                ru: "Откройте «Сочетания клавиш» > «Службы» > «Текст»"
            )) {
                Button(localizedAppText("Open", de: "Öffnen", ja: "開く", zh: "打开", es: "Abrir", ru: "Открыть")) {
                    shortcut.openSystemSettings()
                }
                .accessibilityIdentifier("hotkeys.directInsertion.keyboardSettings")
            }

            step(2, localizedAppText(
                "Double-click the shortcut of \u{201C}Dictate with TypeWhisper\u{201D} and press \(name)",
                de: "Auf das Kürzel von „Dictate with TypeWhisper“ doppelklicken und \(name) drücken",
                ja: "「Dictate with TypeWhisper」のショートカットをダブルクリックして \(name) を押す",
                zh: "双击“Dictate with TypeWhisper”的快捷键，然后按 \(name)",
                es: "Haz doble clic en el atajo de “Dictate with TypeWhisper” y pulsa \(name)",
                ru: "Дважды щёлкните сочетание «Dictate with TypeWhisper» и нажмите \(name)"
            )) {
                EmptyView()
            }

            DirectInsertionCheckField(
                hotkey: hotkey,
                prompt: localizedAppText(
                    "Then press \(name) here",
                    de: "Danach \(name) hier drücken",
                    ja: "次に、ここで \(name) を押す",
                    zh: "然后在此处按 \(name)",
                    es: "Después, pulsa \(name) aquí",
                    ru: "Затем нажмите \(name) здесь"
                )
            )
            .id(hotkey)
            .frame(height: 24)

            Text(shortcut.checkFailed ? notFoundText(name) : clipboardText)
                .font(.caption)
                .foregroundStyle(shortcut.checkFailed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func unsupportedRow(for hotkey: UnifiedHotkey) -> some View {
        let name = HotkeyService.displayName(for: hotkey)
        return text(
            localizedAppText(
                "\(name) cannot insert directly",
                de: "\(name) kann nicht direkt einfügen",
                ja: "\(name) では直接入力できません",
                zh: "\(name) 无法直接插入文本",
                es: "\(name) no puede insertar directamente",
                ru: "\(name) не поддерживает прямую вставку"
            ),
            detail: localizedAppText(
                "Your text goes to the clipboard. Record a shortcut with a regular key or a function key to insert it directly.",
                de: "Dein Text liegt in der Zwischenablage. Nimm ein Kürzel mit einer normalen Taste oder einer Funktionstaste auf, um direkt einzufügen.",
                ja: "テキストはクリップボードにコピーされます。直接入力するには、通常のキーまたはファンクションキーを含むショートカットを登録してください。",
                zh: "文本会复制到剪贴板。如需直接插入，请录制包含普通按键或功能键的快捷键。",
                es: "El texto queda en el portapapeles. Para insertarlo directamente, graba un atajo con una tecla normal o de función.",
                ru: "Текст копируется в буфер обмена. Для прямой вставки запишите сочетание с обычной или функциональной клавишей."
            )
        )
    }

    private var clipboardText: String {
        localizedAppText(
            "Until then, your text goes to the clipboard.",
            de: "Bis dahin liegt der Text in der Zwischenablage.",
            ja: "それまでは、テキストはクリップボードにコピーされます。",
            zh: "在此之前，文本会复制到剪贴板。",
            es: "Hasta entonces, el texto queda en el portapapeles.",
            ru: "До этого текст копируется в буфер обмена."
        )
    }

    private func notFoundText(_ name: String) -> String {
        localizedAppText(
            "macOS does not have \(name) for TypeWhisper yet. If System Settings does not accept it, record another shortcut above. Until then, your text goes to the clipboard.",
            de: "macOS kennt \(name) für TypeWhisper noch nicht. Nehmen die Systemeinstellungen die Taste nicht an, nimm oben eine andere auf. Bis dahin liegt der Text in der Zwischenablage.",
            ja: "macOS にはまだ TypeWhisper の \(name) が登録されていません。システム設定で登録できない場合は、上で別のショートカットを記録してください。それまでは、テキストはクリップボードにコピーされます。",
            zh: "macOS 中尚未为 TypeWhisper 设置 \(name)。如果系统设置不接受该按键，请在上方录制其他快捷键。在此之前，文本会复制到剪贴板。",
            es: "macOS aún no tiene \(name) para TypeWhisper. Si Ajustes del Sistema no lo acepta, graba otro atajo arriba. Hasta entonces, el texto queda en el portapapeles.",
            ru: "В macOS ещё нет сочетания \(name) для TypeWhisper. Если Системные настройки его не принимают, запишите выше другое сочетание. До этого текст копируется в буфер обмена."
        )
    }

    private func text(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func step(_ number: Int, _ title: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "\(number).circle.fill")
                .foregroundStyle(.blue)
                .accessibilityHidden(true)
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            button()
                .controlSize(.small)
        }
    }
}

/// A text field that only finds out whether macOS has the shortcut for the service: the user
/// presses it here, and the request of this field shows that it works.
private struct DirectInsertionCheckField: NSViewRepresentable {
    let hotkey: UnifiedHotkey
    let prompt: String

    func makeNSView(context: Context) -> DirectInsertionCheckTextView {
        let view = DirectInsertionCheckTextView(frame: .zero)
        view.hotkey = hotkey
        view.isRichText = false
        view.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        view.textContainerInset = NSSize(width: 4, height: 5)
        view.wantsLayer = true
        view.layer?.cornerRadius = 5
        view.focusRingType = .exterior
        view.setAccessibilityIdentifier("hotkeys.directInsertion.check")
        return view
    }

    func updateNSView(_ view: DirectInsertionCheckTextView, context: Context) {
        view.prompt = prompt
        view.setAccessibilityLabel(prompt)
    }

    static func dismantleNSView(_ view: DirectInsertionCheckTextView, coordinator: ()) {
        view.stopChecking()
    }
}

private final class DirectInsertionCheckTextView: NSTextView {
    var hotkey: UnifiedHotkey?
    var prompt = "" {
        didSet { needsDisplay = true }
    }

    private var keyMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []

    /// AppKit would focus the field when the page opens, which turns all shortcuts off. Only a
    /// click or Tab may do that.
    override var acceptsFirstResponder: Bool {
        guard window?.firstResponder !== self else { return true }
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .keyDown: return super.acceptsFirstResponder
        default: return false
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        startChecking()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        stopChecking()
        return true
    }

    /// The field keeps its focus while its window is in the background, but the shortcuts have
    /// to work in the other apps then.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else {
            stopChecking()
            return
        }
        let center = NotificationCenter.default
        windowObservers = [
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.window?.firstResponder === self else { return }
                    self.startChecking()
                }
            },
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopChecking() }
            },
        ]
    }

    private func startChecking() {
        guard keyMonitor == nil, let hotkey, window?.isKeyWindow == true else { return }
        DirectInsertionShortcut.shared.beginCheck(of: hotkey)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if !event.isARepeat {
                DirectInsertionShortcut.shared.keyPressed(keyCode: event.keyCode, modifiers: event.modifierFlags)
            }
            return event
        }
    }

    func stopChecking() {
        guard let keyMonitor else { return }
        NSEvent.removeMonitor(keyMonitor)
        self.keyMonitor = nil
        DirectInsertionShortcut.shared.endCheck()
    }

    // The field takes no text.
    override func insertText(_ string: Any, replacementRange: NSRange) {}
    override func paste(_ sender: Any?) {}
    override func insertNewline(_ sender: Any?) {}
    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(sender) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(sender) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        prompt.draw(
            at: NSPoint(x: 9, y: 5),
            withAttributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.placeholderTextColor,
            ]
        )
    }
}
#endif
