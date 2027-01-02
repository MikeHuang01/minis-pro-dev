import Foundation
import CoreFoundation

extension R32BuddyBadge {
    static func activeLabels(_ badges: [R32BuddyBadge]?, now: Date) -> [String] {
        guard let badges else { return [] }
        let nowMillis = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        func inAbsoluteWindow(_ badge: R32BuddyBadge) -> Bool {
            if let start = badge.startAt, nowMillis < start { return false }
            if let end = badge.endAt, nowMillis >= end { return false }
            return true
        }
        func inDailyWindow(_ badge: R32BuddyBadge) -> Bool {
            if badge.dailyUnusable { return false }
            guard let windows = badge.dailyWindows, !windows.isEmpty else { return true }
            guard let timezone = badge.timezone, let zone = TimeZone(identifier: timezone) else { return false }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let parts = calendar.dateComponents([.hour, .minute], from: now)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            return windows.contains { window in
                guard (0..<1440).contains(window.startMinute), (0...1440).contains(window.endMinute) else { return false }
                if window.startMinute == window.endMinute { return true }
                if window.endMinute > window.startMinute { return minute >= window.startMinute && minute < window.endMinute }
                return minute >= window.startMinute || minute < window.endMinute
            }
        }
        let sorted = badges.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.id < rhs.id
        }
        let selected = sorted.first { badge in
            (badge.startAt != nil || badge.endAt != nil || badge.dailyWindows != nil) && inAbsoluteWindow(badge) && inDailyWindow(badge)
        } ?? sorted.first { badge in
            !badge.activeOnly && badge.dailyWindows == nil && !badge.dailyUnusable && inAbsoluteWindow(badge)
        }
        guard let selected else { return [] }
        switch selected.category {
        case .free: return ["免费"]
        case .limitedFree: return ["限时免费"]
        case .limitedDiscount: return ["限时折扣"]
        case .proOnly: return ["Pro Only"]
        }
    }
}

enum R32BuddyCatalog {
    static func apply(data: Any, to models: [LLMModel], region: R25Region, now: Date) -> [LLMModel] {
        _ = region // This response is parsed in its own region; no cross-region lookup or cache.
        _ = now // Preserve candidates; resolve every wall-clock window when the UI asks for labels.
        guard let root = objectContainingPromotions(data) else { return models }
        let promotionRows = root["modelPromotions"] as? [[String: Any]] ?? []
        let tierRows = root["modelTiers"] as? [[String: Any]] ?? []
        let badges = promotionRows.compactMap { parse($0, sourceIsTier: false) } + tierRows.compactMap { parse($0, sourceIsTier: true) }
        guard !badges.isEmpty else { return models }
        return models.map { model in
            let matching = badges.filter { $0.modelIDs.contains(model.id) }
            guard !matching.isEmpty else { return model }
            var copy = model
            copy.workBuddyBadges = matching
            return copy
        }
    }

    private static func objectContainingPromotions(_ value: Any) -> [String: Any]? {
        guard let object = value as? [String: Any] else { return nil }
        if object["modelPromotions"] != nil || object["modelTiers"] != nil { return object }
        for key in ["data", "Data", "Response", "config"] {
            if let nested = object[key], let found = objectContainingPromotions(nested) { return found }
        }
        return nil
    }

    private static func parse(_ row: [String: Any], sourceIsTier: Bool) -> R32BuddyBadge? {
        if let enabled = boolValue(row["enabled"]), !enabled { return nil }
        guard let rawIDs = row["modelIds"] as? [String], !rawIDs.isEmpty, rawIDs.count <= 64, rawIDs.allSatisfy(validText),
              let sourceBadge = row["badge"] as? [String: Any] else { return nil }
        let labelKeys = ["label", "labelEn", "shortLabel", "shortLabelEn"]
        guard let label = labelKeys.compactMap({ sourceBadge[$0] as? String }).first(where: validText) else { return nil }
        let rawID = row["id"] as? String
        let id = rawID.flatMap { validText($0) ? $0 : nil } ?? ((sourceIsTier ? "tier:" : "promotion:") + rawIDs.joined(separator: ","))
        let priority = boundedInteger(row["priority"], range: -100_000...100_000) ?? 0
        let schedule = row["schedule"] as? [String: Any] ?? [:]
        if schedule["validFrom"] != nil && epochMillis(schedule["validFrom"]) == nil { return nil }
        if schedule["validUntil"] != nil && epochMillis(schedule["validUntil"]) == nil { return nil }
        let startAt = epochMillis(schedule["validFrom"])
        let endAt = epochMillis(schedule["validUntil"])
        if let startAt, let endAt, startAt >= endAt { return nil }
        let dailyValue = schedule["daily"]
        let rawDaily = dailyValue as? [[String: Any]]
        if dailyValue != nil && rawDaily == nil { return nil }
        let timezone = schedule["timezone"] as? String
        if let timezone, TimeZone(identifier: timezone) == nil { return nil }
        let windows = rawDaily?.compactMap { item -> R32BuddyBadge.DailyWindow? in
            guard let start = clock(item["start"]), let end = clock(item["end"], allowMidnight: true) else { return nil }
            return R32BuddyBadge.DailyWindow(startMinute: start, endMinute: end)
        }
        let dailyUnusable = boolValue(schedule["dailyUnusable"]) == true || (rawDaily?.isEmpty == false && windows?.count != rawDaily?.count)
        let discount = row["discount"] as? [String: Any]
        let multiplier = discount.flatMap { amount($0["discountedCredits"]) ?? finiteNonnegative($0["factor"]) }
        let normalized = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSchedule = startAt != nil || endAt != nil || rawDaily != nil
        let category: R32BuddyBadge.Category
        if ["pro only", "pro-only", "仅限 pro", "仅限pro", "pro 专属"].contains(normalized) { category = .proOnly }
        else if ["free", "免费"].contains(normalized) { category = hasSchedule ? .limitedFree : .free }
        else if ["free now", "限时免费", "夜间免费", "独家限免"].contains(normalized) { category = .limitedFree }
        else if ["discount", "limited discount", "限时折扣", "夜间折扣"].contains(normalized), hasSchedule { category = .limitedDiscount }
        else if multiplier == 0, hasSchedule { category = .limitedFree }
        else if multiplier != nil, hasSchedule, !sourceIsTier { category = .limitedDiscount }
        else { return nil }
        if category == .limitedFree || category == .limitedDiscount {
            guard !dailyUnusable else { return nil }
        }
        var uniqueIDs: [String] = []
        var seen = Set<String>()
        for modelID in rawIDs where seen.insert(modelID).inserted { uniqueIDs.append(modelID) }
        return R32BuddyBadge(id: id, label: label, category: category, modelIDs: uniqueIDs, startAt: startAt, endAt: endAt,
                             timezone: timezone, dailyWindows: windows, dailyUnusable: dailyUnusable,
                             activeOnly: sourceBadge["display"] as? String == "activeOnly", priority: priority)
    }

    private static func validText(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value == value.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    private static func boolValue(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
    private static func boundedInteger(_ raw: Any?, range: ClosedRange<Int>) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
              number.doubleValue.rounded(.towardZero) == number.doubleValue, number.doubleValue >= Double(range.lowerBound),
              number.doubleValue <= Double(range.upperBound) else { return nil }
        return number.intValue
    }
    private static func finiteNonnegative(_ raw: Any?) -> Double? {
        guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite, value.doubleValue >= 0 else { return nil }
        return value.doubleValue
    }
    private static func amount(_ raw: Any?) -> Double? {
        guard let text = raw as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = trimmed.lowercased().hasSuffix("x") ? String(trimmed.dropLast()) : trimmed
        guard let value = Double(digits), value.isFinite, value >= 0 else { return nil }
        return value
    }
    private static func epochMillis(_ raw: Any?) -> Int64? {
        guard let text = raw as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text) else { return nil }
        let milliseconds = date.timeIntervalSince1970 * 1000
        guard milliseconds.isFinite, abs(milliseconds) <= 8_640_000_000_000_000.0 else { return nil }
        return Int64(milliseconds.rounded(.down))
    }
    private static func clock(_ raw: Any?, allowMidnight: Bool = false) -> Int? {
        guard let value = raw as? String else { return nil }
        if allowMidnight && value == "24:00" { return 1440 }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]), (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return hour * 60 + minute
    }
}
