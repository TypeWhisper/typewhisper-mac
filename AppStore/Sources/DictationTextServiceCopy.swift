#if APPSTORE
import TypeWhisperModuleKit

enum DictationTextServiceCopy {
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
}
#endif
