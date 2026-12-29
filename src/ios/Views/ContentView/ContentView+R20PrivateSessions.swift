import Foundation

extension ContentView {
    /// Merge local private roots into the sidebar as content-free placeholder
    /// rows. Ordinary rows with a colliding UUID are hidden; private titles and
    /// previews never enter ChatStore. Selecting a row opens the existing
    /// lease-backed r20RecoverAndLoadPrivateSession path in the chat view.
    @MainActor
    func r20VisibleSessionsIncludingPrivate() async -> [ChatSession] {
        let ordinary = await ChatStore.shared.listSessions().filter { !$0.isChild }
        let records = await R20EphemeralStore.shared.activeSessionMetadata()
        let privateIDs = Set(records.map(\.rootID))
        let privateRows = records.map { record in
            ChatSession(
                id: record.rootID,
                title: R20UIStrings.text("临时会话", "Temporary chat"),
                category: nil,
                modelId: "",
                createdAt: record.createdAt,
                updatedAt: record.updatedAt,
                lastMessage: R20UIStrings.text("到期自动删除 · 仅本机", "Deletes on expiry · This device only"),
                source: "r20Ephemeral"
            )
        }
        let merged = ordinary.filter { !privateIDs.contains($0.id) } + privateRows
        return merged.sorted { lhs, rhs in
            let lp = lhs.pinnedAt != nil
            let rp = rhs.pinnedAt != nil
            if lp != rp { return lp }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
    }
}
