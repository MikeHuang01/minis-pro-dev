import Foundation

/// Service feedback is advisory. Never store or replay its raw response.
struct R25LimitHint: Equatable {
    static let detectionKey = "r25.continuity.detection"
    enum Detection: String { case manual, ask, automatic }
    let entryID: String
    let sessionID: String
    let tokens: Int?
    let turns: Int?

    static func parse(_ message: String, entryID: String, sessionID: String) -> Self? {
        let text = String(message.prefix(4096)).lowercased()
        func number(_ pattern: String, in bounds: ClosedRange<Int>) -> Int? {
            guard let expression = try? NSRegularExpression(pattern: pattern),
                  let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text),
                  let n = Int(text[range].replacingOccurrences(of: ",", with: "")), bounds.contains(n) else { return nil }
            return n
        }
        let tokens = number(#"(?:maximum context length(?: is| of)?|context window limit|最大上下文(?:长度)?(?:为)?)[ :：=]{0,6}([0-9]{4,9}|[0-9]{1,3}(?:,[0-9]{3}){1,2})[ ]*(?:tokens?\b|个令牌)"#, in: 1024...100_000_000)
        let turns = text.contains("session_turn_limit_exceeded")
            ? number(#"\b(?:max_user_turns|user_turn_limit|max_turns|turn_limit)\b[" :=]{1,8}([0-9]{1,6})\b"#, in: 2...100_000) : nil
        guard tokens != nil || turns != nil else { return nil }
        return Self(entryID: entryID, sessionID: sessionID, tokens: tokens, turns: turns)
    }

    @MainActor func accept() {
        let scope = R25ContinuityPolicy.Scope.model(entryID: entryID)
        // Manual decisions, including an explicit Off, always win.
        guard R25ContinuityPolicy.read(scope) == nil else { return }
        R25ContinuityPolicy.write(.init(tokenLimit: tokens, userRoundLimit: turns), scope: scope)
    }
}

extension AIChatViewModel {
    @MainActor func r25ConsiderLimit(_ message: String) {
        guard r20CanUseGenericTools, !isHelper, !turnWasStopped, sessionSource != "shortcut",
              let sid = sessionId, let id = r25DispatchEntryID,
              let entry = resolveCurrentEntry(), id == entry.id, lastDispatchModelId == entry.model.id else { return }
        let mode = R25LimitHint.Detection(rawValue: UserDefaults.standard.string(forKey: R25LimitHint.detectionKey) ?? "") ?? .ask
        guard mode != .manual,
              let hint = R25LimitHint.parse(message, entryID: id, sessionID: sid),
              R25ContinuityPolicy.resolve(sessionID: sid, entryID: id, providerID: entry.providerInstanceId) == nil else { return }
        if mode == .automatic { hint.accept() }
        else if r25LimitHint != hint {
            r25LimitHint = hint
            appendSystemInfo(R20UIStrings.text("服务报告了会话限制。可在 Token 用量中确认是否为此模型启用智能续接。",
                "The service reported a conversation limit. Review it in Token Usage before enabling Smart Continuity."), icon: "info.circle")
        }
    }
}
