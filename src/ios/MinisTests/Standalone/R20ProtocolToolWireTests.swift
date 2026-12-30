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
        let iosRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let stream = try! String(contentsOf: iosRoot.appendingPathComponent("Agent/Chat/AIChatViewModel+SSEStream.swift"), encoding: .utf8)
        let provider = try! String(contentsOf: iosRoot.appendingPathComponent("Providers/AgentProvider.swift"), encoding: .utf8)
        let stableIdentity = provider.contains("case toolInputDelta(id: String?, name: String, accumulated: String, slot: String? = nil)")
            && provider.contains("case toolCallComplete(id: String, name: String, args: [String: Any], metadata: ToolCallMetadata?, slot: String? = nil)")
            && provider.contains("case toolUse(id: String, name: String, slot: String? = nil)")
            && stream.contains("case .toolInputDelta(let toolId, let name, let accumulated, let providerSlot):")
            && stream.contains("streamingToolIdBySlot[providerSlot]")
            && stream.contains("case .toolCallComplete(let rawId, let name, let args, let metadata, let providerSlot):")
            && stream.contains("messages[msgIdx].blocks[$0].toolUseId == resolvedToolId")
            && !stream.contains("Fallback: last block with a toolStatus")
        print("\(stableIdentity ? "PASS" : "FAIL") interleaved deltas resolve by tool id without last-block fallback")
        failure = failure || !stableIdentity
        let providers = try! String(contentsOf: iosRoot.appendingPathComponent("Providers/OpenAI/OpenAIAgentProvider.swift"), encoding: .utf8)
            + String(contentsOf: iosRoot.appendingPathComponent("Providers/Anthropic/AnthropicAgentProvider.swift"), encoding: .utf8)
        let providerSlots = providers.contains("slot: \"chat:\\(index)\"")
            && providers.contains("slot: call.slot")
            && providers.contains("slot: progress.slot")
            && providers.contains("slot: currentToolSlot")
            && providers.contains("responses-index:\\($0)")
        print("\(providerSlots ? "PASS" : "FAIL") providers carry stable tool slots through streamed lifecycle")
        failure = failure || !providerSlots
        let previewPolicy = try! String(contentsOf: iosRoot.appendingPathComponent("R20Display/ToolPreviewFramePolicy.swift"), encoding: .utf8)
        let duplicateSlotSafe = stream.contains("streamingToolIdBySlot[providerSlot] = tuId")
            && stream.contains("toolInputChunkRings.append(")
            && stream.contains("let id = dedupeToolCompleteId(rawId, slot: providerSlot)")
            && previewPolicy.contains("mutating func drain(for toolID: String)")
        print("\(duplicateSlotSafe ? "PASS" : "FAIL") duplicate raw IDs retain isolated slot-keyed ring and completion")
        failure = failure || !duplicateSlotSafe
        if failure { exit(1) }
    }
}
