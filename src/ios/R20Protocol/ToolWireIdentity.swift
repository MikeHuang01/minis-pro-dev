import Foundation

/// Produces legal, unique ASCII ids for a single provider request while keeping
/// each original id paired across tool-use and tool-result blocks.
enum ToolWireIdentity {
    static func map(_ originals: [String]) -> [String: String] {
        var result: [String: String] = [:]
        var used: Set<String> = []
        for original in originals where result[original] == nil {
            let base = sanitize(original)
            var candidate = base
            var suffix = 2
            while used.contains(candidate) {
                candidate = "\(base)-\(suffix)"
                suffix += 1
            }
            used.insert(candidate)
            result[original] = candidate
        }
        return result
    }

    static func sanitize(_ original: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let value = original.unicodeScalars.map { scalar in
            let character = Character(String(scalar))
            return allowed.contains(character) ? String(character) : "-"
        }.joined()
        return value.isEmpty ? "tool" : value
    }
}
