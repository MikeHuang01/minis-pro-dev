import Foundation

@main enum R20ProtocolBudgetTests {
    static func main() async {
        var failed = false
        func check(_ value: Bool, _ name: String) {
            print("\(value ? "PASS" : "FAIL") \(name)")
            if !value { failed = true }
        }
        let budget = AttemptBudget.begin(maxAttempts: 3)
        check(budget.reserve(.direct) == .send, "direct send consumes one")
        check(budget.reserve(.retry) == .send, "retry consumes shared allowance")
        check(budget.reserve(.emptyResponse) == .send, "empty response consumes shared allowance")
        check(budget.reserve(.routeChange) == .exhausted, "route change cannot reset budget")
        check(budget.reserve(.retry, cancelled: true) == .cancelled, "cancel never sends")
        check(!budget.canAttempt && budget.attempts == 3, "exhausted route must not start another countdown")
        await LogicalRequestBudgetContext.withRequest(maxAttempts: 2) {
            guard let outer = LogicalRequestBudgetContext.current else { check(false, "missing outer budget"); return }
            check(outer.reserve(.direct) == .send, "direct request accepted")
            await LogicalRequestBudgetContext.withRequest(maxAttempts: 100) {
                check(LogicalRequestBudgetContext.current === outer, "nested fallback cannot replace budget")
                check(outer.reserve(.retry, cancelled: true) == .cancelled && outer.attempts == 1, "cancel preserves allowance")
                check(outer.reserve(.routeChange) == .send && !outer.canAttempt, "last allowance consumed by fallback")
            }
            check(outer.reserve(.emptyResponse) == .exhausted, "empty reminder cannot bypass fallback exhaustion")
        }
        check(LogicalRequestBudgetContext.current == nil, "budget cleared after logical request")
        let next = AttemptBudget.begin(maxAttempts: 4)
        next.markToolCommitted()
        check(!next.canAttempt && next.reserve(.retry) == .committedTool && next.attempts == 0, "tool commit prevents replay")
        check(RetryDelayPolicy.delay(attempt: Int.min, retryAfter: nil) == 1, "invalid negative attempt cannot overflow")
        check(RetryDelayPolicy.delay(attempt: 3, retryAfter: nil) == 4, "exponential delay")
        check(RetryDelayPolicy.delay(attempt: 1, retryAfter: 42, cap: 30) == 30, "retry-after capped")
        let mapped = ToolWireIdentity.map(["a|b", "a-b", "x", "x", "x-2"])
        check(mapped["a|b"] != mapped["a-b"], "sanitized collision gets unique wire id")
        check(mapped["x"] != mapped["x-2"], "suffix collision remains unique")
        check(mapped.values.allSatisfy { $0.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-").contains($0) } }, "wire ids ASCII legal")
        if failed { exit(1) }
    }
}
