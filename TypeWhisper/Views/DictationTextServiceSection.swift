import SwiftUI
#if APPSTORE
import TypeWhisperModuleKit
#endif

#if !APPSTORE
/// Explains the shortcut of the macOS service on the Hotkeys page (`DictationTextService`).
/// The App Store edition uses the dictation shortcut instead (`DirectInsertionShortcut`).
struct DictationTextServiceSection: View {
    @Environment(\.openURL) private var openURL

    private static let keyboardSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"
    )

    var body: some View {
        Section(DictationTextServiceCopy.title) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(DictationTextServiceCopy.shortcutTitle)
                    Text(DictationTextServiceCopy.usage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                Button(DictationTextServiceCopy.openKeyboardSettings) {
                    if let url = Self.keyboardSettingsURL { openURL(url) }
                }
                .controlSize(.small)
                .accessibilityIdentifier("hotkeys.directInsertion.keyboardSettings")
            }

            Text(DictationTextServiceCopy.shortcutHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
#endif

enum DictationTextServiceCopy {
#if APPSTORE
    static var title: String {
        localizedAppText(
            "Direct Insertion",
            de: "Direkt einfügen",
            ja: "直接入力",
            zh: "直接插入",
            es: "Inserción directa",
            ru: "Прямая вставка"
        )
    }

    static var summary: String {
        localizedAppText(
            "Dictate straight into the text field, without pressing ⌘V. Your clipboard stays as it is.",
            de: "Diktiere direkt ins Textfeld, ohne ⌘V zu drücken. Deine Zwischenablage bleibt, wie sie ist.",
            ja: "⌘V を押さずに、テキストフィールドへ直接音声入力できます。クリップボードの内容は変わりません。",
            zh: "直接听写到文本框，无需按 ⌘V。剪贴板内容保持不变。",
            es: "Dicta directamente en el campo de texto, sin pulsar ⌘V. El portapapeles no cambia.",
            ru: "Диктуйте прямо в текстовое поле, не нажимая ⌘V. Буфер обмена не меняется."
        )
    }

    /// Lists the feature with the other Premium features while Premium is active.
    static var premiumCard: ModulePremiumCard {
        ModulePremiumCard(
            id: "appstore.directInsertion",
            title: title,
            summary: summary,
            systemImage: "text.insert",
            perform: { SettingsNavigationCoordinator.shared?.navigate(to: .hotkeys) }
        )
    }
#else
    static var title: String {
        localizedAppText(
            "macOS Service",
            de: "macOS-Dienst",
            ja: "macOS サービス",
            zh: "macOS 服务",
            es: "Servicio de macOS",
            ru: "Служба macOS"
        )
    }

    static var usage: String {
        localizedAppText(
            "Click into a text field and press the shortcut. Press it again to stop, or hold it while you speak. The text appears in the field, even without the \u{201C}\(AccessibilityPermissionPane.localizedName())\u{201D} permission.",
            de: "Klicke in ein Textfeld und drücke den Shortcut. Drücke ihn zum Stoppen noch einmal oder halte ihn, während du sprichst. Der Text erscheint im Feld, auch ohne die Berechtigung „\(AccessibilityPermissionPane.localizedName())“.",
            ja: "テキストフィールドをクリックしてショートカットを押します。もう一度押すと停止します。話している間押し続けることもできます。「\(AccessibilityPermissionPane.localizedName())」の権限がなくても、テキストはフィールドに入力されます。",
            zh: "点按文本框，然后按下快捷键。再按一次即可停止，也可以在说话时按住不放。即使没有“\(AccessibilityPermissionPane.localizedName())”权限，文本也会出现在文本框中。",
            es: "Haz clic en un campo de texto y pulsa el atajo. Púlsalo de nuevo para detener el dictado o mantenlo pulsado mientras hablas. El texto aparece en el campo, incluso sin el permiso “\(AccessibilityPermissionPane.localizedName())”.",
            ru: "Щёлкните текстовое поле и нажмите сочетание клавиш. Нажмите его ещё раз, чтобы остановить запись, или удерживайте, пока говорите. Текст появится в поле даже без доступа в разделе «\(AccessibilityPermissionPane.localizedName())»."
        )
    }

    static var shortcutHint: String {
        localizedAppText(
            "macOS manages this shortcut. To change it, open Keyboard Shortcuts > Services in the Keyboard settings.",
            de: "macOS verwaltet diesen Shortcut. Ändern kannst du ihn in den Tastatureinstellungen unter „Tastaturkurzbefehle“ > „Dienste“.",
            ja: "このショートカットは macOS が管理します。変更するには、キーボード設定の「キーボードショートカット」>「サービス」を開きます。",
            zh: "此快捷键由 macOS 管理。如需更改，请在键盘设置中打开“键盘快捷键”>“服务”。",
            es: "macOS gestiona este atajo. Para cambiarlo, abre Funciones rápidas de teclado > Servicios en los ajustes de Teclado.",
            ru: "Этим сочетанием управляет macOS. Чтобы изменить его, откройте «Сочетания клавиш» > «Службы» в настройках клавиатуры."
        )
    }

    /// The default in Info.plist (`NSKeyEquivalent`).
    private static let defaultShortcut = "⌃⌥⌘J"

    static var shortcutTitle: String {
        localizedAppText(
            "Dictate with \(defaultShortcut)",
            de: "Mit \(defaultShortcut) diktieren",
            ja: "\(defaultShortcut) で音声入力",
            zh: "用 \(defaultShortcut) 听写",
            es: "Dictar con \(defaultShortcut)",
            ru: "Диктовка по \(defaultShortcut)"
        )
    }

    static var openKeyboardSettings: String {
        localizedAppText(
            "Open Keyboard Settings",
            de: "Tastatureinstellungen öffnen",
            ja: "キーボード設定を開く",
            zh: "打开键盘设置",
            es: "Abrir ajustes de Teclado",
            ru: "Открыть настройки клавиатуры"
        )
    }
#endif
}
