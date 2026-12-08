import Foundation

enum MovieLanguage: String, CaseIterable {
    case chinese = "zh-Hans"
    case english = "en"

    static let storageKey = "movie.language"

    static var current: Self {
        UserDefaults.standard.string(forKey: storageKey).flatMap(Self.init(rawValue:)) ?? .chinese
    }

    var locale: Locale { Locale(identifier: rawValue) }
    var dshLocale: String { self == .chinese ? "zh" : "en" }

    var name: String {
        switch self {
        case .chinese: "简体中文"
        case .english: "English"
        }
    }

    static func text(_ chinese: String, _ english: String) -> String {
        current == .chinese ? chinese : english
    }

    static func localized(_ english: String) -> String {
        guard current == .chinese else { return english }
        return chineseResources?.localizedString(forKey: english, value: english, table: nil) ?? english
    }

    private static let chineseResources = Bundle.main.url(forResource: Self.chinese.rawValue, withExtension: "lproj")
        .flatMap(Bundle.init(url:))
}
