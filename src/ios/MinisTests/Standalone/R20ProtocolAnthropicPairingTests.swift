import Foundation

enum TestPart: Equatable {
    case text(String)
    case use(String)
    case result(String, String, Bool)
}
struct TestMessage: Equatable {
    let assistant: Bool
    var interrupted = false
    var parts: [TestPart]
}

func normalize(_ input: [TestMessage]) throws -> [TestMessage] {
    enum Conflict: Error { case result(String) }
    var output: [TestMessage] = []
    var i = 0
    while i < input.count {
        let message = input[i]
        guard message.assistant else { output.append(message); i += 1; continue }
        var end = i + 1
        while end < input.count && !input[end].assistant { end += 1 }
        let uses = message.parts.compactMap { part -> String? in if case .use(let id) = part { return id }; return nil }
        guard Set(uses).count == uses.count else { throw Conflict.result(uses.first ?? "") }
        var found: [String: TestPart] = [:]
        var ordinary: [TestPart] = []
        for user in i + 1..<end {
            for part in input[user].parts {
                if case .result(let id, _, _) = part {
                    if let old = found[id], old != part { throw Conflict.result(id) }
                    found[id] = part
                } else { ordinary.append(part) }
            }
        }
        var paired: [TestPart] = []
        for id in uses {
            if let result = found[id] { paired.append(result) }
            else if message.interrupted { paired.append(.result(id, "interrupted", true)) }
            else { throw Conflict.result(id) }
        }
        paired += ordinary
        output.append(message)
        if !paired.isEmpty { output.append(TestMessage(assistant: false, parts: paired)) }
        i = end
    }
    return output
}

@main enum R20ProtocolAnthropicPairingTests {
    static func main() {
        var failed = false
        func check(_ label: String, _ passed: Bool) { print("\(passed ? "PASS" : "FAIL") \(label)"); failed = failed || !passed }
        let mixed = [TestMessage(assistant: true, parts: [.use("a"), .use("b")]),
                     TestMessage(assistant: false, parts: [.text("before"), .result("b", "B", false)]),
                     TestMessage(assistant: false, parts: [.result("a", "A", false), .text("after")])]
        let original = mixed
        if let value = try? normalize(mixed) {
            check("collect split user result blocks", value.count == 2)
            check("order results by use sequence before text", value.last?.parts == [.result("a", "A", false), .result("b", "B", false), .text("before"), .text("after")])
            check("does not mutate source history", mixed == original)
            check("idempotent normalization", (try? normalize(value)) == value)
        } else { check("valid mixed run normalizes", false) }
        let interrupted = [TestMessage(assistant: true, interrupted: true, parts: [.use("x")])]
        check("confirmed interrupted call gets one synthetic error", (try? normalize(interrupted))?.last?.parts == [.result("x", "interrupted", true)])
        let uncertain = [TestMessage(assistant: true, parts: [.use("x")])]
        check("unconfirmed missing call blocks", (try? normalize(uncertain)) == nil)
        let conflict = [TestMessage(assistant: true, parts: [.use("x")]), TestMessage(assistant: false, parts: [.result("x", "done", false), .result("x", "failed", true)])]
        check("conflicting duplicate blocks", (try? normalize(conflict)) == nil)
        if failed { exit(1) }
    }
}
