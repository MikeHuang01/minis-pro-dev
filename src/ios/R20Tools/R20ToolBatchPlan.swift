import Foundation

struct R20ToolBatchPlan: Equatable, Sendable {
    let key: BatchKey
    let assistantID: String
    let resultID: String
    let toolIDs: [String]

    init?(key: BatchKey, toolIDs: [String]) {
        guard !toolIDs.isEmpty, toolIDs.allSatisfy({ !$0.isEmpty }), Set(toolIDs).count == toolIDs.count else { return nil }
        self.key = key
        self.toolIDs = toolIDs
        assistantID = UUID().uuidString
        resultID = UUID().uuidString
    }

    func accepts(assistantSession: String, assistantID: String, uses: [String],
                 resultSession: String, resultID: String, results: [String]) -> Bool {
        let expected = key.turn.handle.id
        return assistantSession == expected && resultSession == expected
            && assistantID == self.assistantID && resultID == self.resultID
            && uses == toolIDs && results == toolIDs
    }

    func ordered<T>(_ slots: [Int: T], id: (T) -> String) -> [T]? {
        guard slots.count == toolIDs.count else { return nil }
        var ordered: [T] = []
        for (slot, expected) in toolIDs.enumerated() {
            guard let entry = slots[slot], id(entry) == expected else { return nil }
            ordered.append(entry)
        }
        return ordered
    }
}
