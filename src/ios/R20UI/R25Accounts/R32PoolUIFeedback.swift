import Foundation

/// UI-only pool summaries. These rules do not authorize or send requests.
struct R32PoolUIFeedback: Equatable {
    let message: String
    let isSuccess: Bool

    static func testTarget(policy: R26Pool.Policy, manualChoice: String, lastModel: String?) -> R31TestPolicy.Target {
        .init(choice: policy == .manual ? manualChoice : "auto", lastModel: lastModel)
    }

    static func testSummary(passed: Int, failed: Int, skipped: Int) -> String {
        let p = max(0, passed), f = max(0, failed), s = max(0, skipped)
        if f == 0 && s == 0 {
            return R20UIStrings.text("测试成功：通过 " + String(p), "Tests succeeded: " + String(p) + " passed")
        }
        if p > 0 {
            return R20UIStrings.text("测试部分成功：通过 " + String(p) + "，失败 " + String(f) + "，跳过 " + String(s),
                                      "Tests partially succeeded: " + String(p) + " passed, " + String(f) + " failed, " + String(s) + " skipped")
        }
        return R20UIStrings.text("测试失败：失败 " + String(f) + "，跳过 " + String(s),
                                 "Tests failed: " + String(f) + " failed, " + String(s) + " skipped")
    }

    static func models(before: Set<String>?, after: Set<String>) -> Self {
        let total = after.count
        guard let before else {
            return Self(message: R20UIStrings.text("找到 \(total) 个模型", "Found \(total) models"), isSuccess: true)
        }
        let added = after.subtracting(before).count
        let removed = before.subtracting(after).count
        return Self(message: R20UIStrings.text("找到 \(total) 个模型（新增 \(added) 个，移除 \(removed) 个）",
                                            "Found \(total) models (\(added) added, \(removed) removed)"), isSuccess: true)
    }

    static func directory(succeeded: Int, failed: Int, skipped: Int, cancelled: Bool) -> Self {
        let ok = max(0, succeeded), bad = max(0, failed), skip = max(0, skipped)
        if cancelled {
            return Self(message: R20UIStrings.text("目录刷新已取消：成功 " + String(ok) + "，失败 " + String(bad),
                                                    "Directory refresh cancelled: " + String(ok) + " succeeded, " + String(bad) + " failed"), isSuccess: false)
        }
        if bad == 0 && skip == 0 {
            return Self(message: R20UIStrings.text("目录刷新成功：" + String(ok) + " 个账号",
                                                    "Directory refresh succeeded for " + String(ok) + " account(s)"), isSuccess: true)
        }
        if ok > 0 {
            return Self(message: R20UIStrings.text("目录部分成功：成功 " + String(ok) + "，失败 " + String(bad) + "，跳过 " + String(skip),
                                                    "Directory partially refreshed: " + String(ok) + " succeeded, " + String(bad) + " failed, " + String(skip) + " skipped"), isSuccess: false)
        }
        return Self(message: R20UIStrings.text("目录刷新失败：失败 " + String(bad) + "，跳过 " + String(skip),
                                                "Directory refresh failed: " + String(bad) + " failed, " + String(skip) + " skipped"), isSuccess: false)
    }
}
