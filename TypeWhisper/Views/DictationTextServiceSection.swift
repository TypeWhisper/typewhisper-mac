import SwiftUI
#if APPSTORE
import TypeWhisperModuleKit
#endif

/// Explains the shortcut of the macOS service on the Hotkeys page (`DictationTextService`).
/// macOS owns that shortcut, so TypeWhisper can neither read nor record it.
struct DictationTextServiceSection: View {
    @Environment(\.openURL) private var openURL
#if APPSTORE
    @ObservedObject private var store = ServiceContainer.shared.appStorePremiumService
    private var isLocked: Bool { !store.hasPremiumAccess }
#else
    private let isLocked = false
#endif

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

                if isLocked {
                    Button(String(localized: "premium.hub.unlock")) {
                        SettingsNavigationCoordinator.shared.navigate(to: .premium)
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("hotkeys.directInsertion.unlock")
                } else {
                    Button(DictationTextServiceCopy.openKeyboardSettings) {
                        if let url = Self.keyboardSettingsURL { openURL(url) }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("hotkeys.directInsertion.keyboardSettings")
                }
            }

            Text(isLocked ? DictationTextServiceCopy.lockedHint : DictationTextServiceCopy.shortcutHint)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

enum DictationTextServiceCopy {
    /// The default in Info.plist (`NSKeyEquivalent`).
    private static let defaultShortcut = "⌃⌥⌘J"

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

    static var usage: String {
        localizedAppText(
            "Click into a text field and press the shortcut. Press it again to stop, or hold it while you speak. The text appears in the field and your clipboard stays as it is.",
            de: "Klicke in ein Textfeld und drücke den Shortcut. Drücke ihn zum Stoppen noch einmal oder halte ihn, während du sprichst. Der Text erscheint im Feld, und deine Zwischenablage bleibt, wie sie ist.",
            ja: "テキストフィールドをクリックしてショートカットを押します。もう一度押すと停止します。話している間押し続けることもできます。テキストはフィールドに入力され、クリップボードの内容は変わりません。",
            zh: "点按文本框，然后按下快捷键。再按一次即可停止，也可以在说话时按住不放。文本会出现在文本框中，剪贴板内容保持不变。",
            es: "Haz clic en un campo de texto y pulsa el atajo. Púlsalo de nuevo para detener el dictado o mantenlo pulsado mientras hablas. El texto aparece en el campo y el portapapeles no cambia.",
            ru: "Щёлкните текстовое поле и нажмите сочетание клавиш. Нажмите его ещё раз, чтобы остановить запись, или удерживайте, пока говорите. Текст появится в поле, а буфер обмена не изменится."
        )
    }

    static var shortcutHint: String {
        localizedAppText(
            "macOS manages this shortcut. To change it, open Keyboard Shortcuts > Services in the Keyboard settings and pick one with ⌘. If it does nothing after an update of TypeWhisper, log out of macOS and back in.",
            de: "macOS verwaltet diesen Shortcut. Ändern kannst du ihn in den Tastatureinstellungen unter „Tastaturkurzbefehle“ > „Dienste“. Er muss ⌘ enthalten. Reagiert er nach einem Update von TypeWhisper nicht, melde dich bei macOS ab und wieder an.",
            ja: "このショートカットは macOS が管理します。変更するには、キーボード設定の「キーボードショートカット」>「サービス」で ⌘ を含むショートカットを選びます。TypeWhisper のアップデート後に反応しない場合は、macOS からログアウトして再度ログインしてください。",
            zh: "此快捷键由 macOS 管理。如需更改，请在键盘设置中打开“键盘快捷键”>“服务”，并选择包含 ⌘ 的快捷键。如果更新 TypeWhisper 后快捷键没有反应，请退出登录 macOS 后重新登录。",
            es: "macOS gestiona este atajo. Para cambiarlo, abre Funciones rápidas de teclado > Servicios en los ajustes de Teclado y elige uno con ⌘. Si no hace nada después de actualizar TypeWhisper, cierra la sesión de macOS y vuelve a iniciarla.",
            ru: "Этим сочетанием управляет macOS. Чтобы изменить его, откройте «Сочетания клавиш» > «Службы» в настройках клавиатуры и выберите сочетание с ⌘. Если после обновления TypeWhisper оно не срабатывает, выйдите из учётной записи macOS и войдите снова."
        )
    }

    static var lockedHint: String {
        localizedAppText(
            "Without Premium, the text is copied to the clipboard and you paste it with ⌘V.",
            de: "Ohne Premium wird der Text in die Zwischenablage kopiert und du fügst ihn mit ⌘V ein.",
            ja: "Premium がない場合、テキストはクリップボードにコピーされます。⌘V で貼り付けてください。",
            zh: "没有 Premium 时，文本会复制到剪贴板，由你按 ⌘V 粘贴。",
            es: "Sin Premium, el texto se copia en el portapapeles y lo pegas con ⌘V.",
            ru: "Без Premium текст копируется в буфер обмена, и вы вставляете его с помощью ⌘V."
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
    static let lockedHint = ""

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
            "macOS manages this shortcut. To change it, open Keyboard Shortcuts > Services in the Keyboard settings and pick one with ⌘.",
            de: "macOS verwaltet diesen Shortcut. Ändern kannst du ihn in den Tastatureinstellungen unter „Tastaturkurzbefehle“ > „Dienste“. Er muss ⌘ enthalten.",
            ja: "このショートカットは macOS が管理します。変更するには、キーボード設定の「キーボードショートカット」>「サービス」で ⌘ を含むショートカットを選びます。",
            zh: "此快捷键由 macOS 管理。如需更改，请在键盘设置中打开“键盘快捷键”>“服务”，并选择包含 ⌘ 的快捷键。",
            es: "macOS gestiona este atajo. Para cambiarlo, abre Funciones rápidas de teclado > Servicios en los ajustes de Teclado y elige uno con ⌘.",
            ru: "Этим сочетанием управляет macOS. Чтобы изменить его, откройте «Сочетания клавиш» > «Службы» в настройках клавиатуры и выберите сочетание с ⌘."
        )
    }
#endif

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
}
