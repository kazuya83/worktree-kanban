import Foundation

/// KanbanCore の中で出す短い文言（日本語と英語）。画面の文言は App 側の String Catalog で持つ
public enum CoreText {
    /// 日本語で出すか（端末の言語の最初が日本語なら日本語、それ以外は英語）
    public static var isJapanese: Bool {
        (Locale.preferredLanguages.first ?? "en").hasPrefix("ja")
    }

    /// BoardRules（既存の JS の i18n）に渡す言語のコード
    public static var languageCode: String { isJapanese ? "ja" : "en" }

    public static func pick(ja: String, en: String) -> String { isJapanese ? ja : en }
}
