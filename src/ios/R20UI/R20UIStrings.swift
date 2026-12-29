import Foundation

enum R20UIStrings {
    static func text(_ zh: String, _ en: String) -> String {
        let bundle = AppBundle.current
        let language = (bundle == Bundle.main ? bundle.preferredLocalizations.first : bundle.bundleURL.deletingPathExtension().lastPathComponent)?.lowercased() ?? "en"
        return language.hasPrefix("zh") ? zh : en
    }

    static var burnTitle: String { text("阅后即焚", "Burn After Reading") }

    static func duration(_ seconds: TimeInterval) -> String {
        let value = Int(ceil(max(0, min(seconds.isFinite ? seconds : 0, BurnPreferences.maximumDurationSeconds))))
        if value == 0 { return text("0 分钟", "0 minutes") }
        if value.isMultiple(of: 86_400) {
            let days = value / 86_400
            return text("\(days) 天", days == 1 ? "1 day" : "\(days) days")
        }
        let minutes = Int(ceil(Double(value) / 60))
        return text("\(minutes) 分钟", minutes == 1 ? "1 minute" : "\(minutes) minutes")
    }

    static func burnDescription(_ seconds: TimeInterval) -> String {
        let length = duration(seconds)
        return text("回答结束 \(length)后删除", "Deletes \(length) after the reply ends")
    }
}
