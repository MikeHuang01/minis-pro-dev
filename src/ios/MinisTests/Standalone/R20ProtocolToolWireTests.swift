import Foundation

@main enum R20ProtocolToolWireTests {
    static func main() {
        let ids = ToolWireIdentity.map(["a|b", "a-b", "x", "x", "x-2"])
        let legal = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let checks: [(String, Bool)] = [
            ("collision-free sanitized ids", ids["a|b"] != ids["a-b"]),
            ("duplicate native id stable", ids["x"] == ToolWireIdentity.map(["x"])["x"]),
            ("suffix collision is resolved", Set(ids.values).count == ids.count),
            ("wire alphabet is ASCII", ids.values.allSatisfy { $0.unicodeScalars.allSatisfy(legal.contains) })
        ]
        var failure = false
        for (label, passed) in checks { print("\(passed ? "PASS" : "FAIL") \(label)"); failure = failure || !passed }
        if failure { exit(1) }
    }
}
