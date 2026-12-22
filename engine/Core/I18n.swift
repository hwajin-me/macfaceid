import Foundation

final class I18n {
    static let shared = I18n()
    private let strings: [String: String]
    init(path: URL = Config.i18nPath, language: String? = nil) {
        let lang =
            language ?? ProcessInfo.processInfo.environment["FACEID_LANG"] ?? Locale.preferredLanguages.first
            ?? "en"
        let table =
            (try? Data(contentsOf: path)).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: [String: String]]
            } ?? [:]
        let parts = lang.split(separator: "-")
        strings =
            [lang, parts.dropLast().joined(separator: "-"), String(parts.first ?? "en"), "en"].compactMap {
                table[$0]
            }.first ?? [:]
    }
    func t(_ key: String, fallback: String = "") -> String {
        (strings[key]?.isEmpty == false ? strings[key]! : fallback)
    }
}
