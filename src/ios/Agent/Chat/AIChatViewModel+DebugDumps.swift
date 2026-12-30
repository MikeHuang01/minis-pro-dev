import Foundation

// Caller tags can include user text. Keep only aggregate counters, even in DEBUG.
private let logger = AppLogger(category: "AIChatVM")

extension AIChatViewModel {
    func dumpHistoryPairing(_: String) {
        #if DEBUG
        guard isModelHistoryLoaded else { return }
        var uses = Set<String>()
        var results = Set<String>()
        for message in agentHistory {
            for part in message.parts {
                if case .toolUse(let id, _, _, _) = part { uses.insert(id) }
                if case .toolResult(let id, _, _, _, _, _, _, _, _) = part { results.insert(id) }
            }
        }
        let orphanUses = uses.subtracting(results).count
        let orphanResults = results.subtracting(uses).count
        logger.info("[PairDiag] orphanTU=\(orphanUses) orphanTR=\(orphanResults)")
        #endif
    }

    func dumpQueueSnapshot(_: String) {
        #if DEBUG
        logger.info("[QueueDiag] pending=\(self.promptQueue.count) messages=\(self.messages.count)")
        #endif
    }

    func dumpCandidateState(_: String) {
        #if DEBUG
        let blocks = messages.last(where: { $0.role == .assistant })?.blocks.count ?? 0
        logger.info("[StopDiag] blocks=\(blocks) committed=\(self.committedBlockCount) previous=\(self.prevCommittedBlockCount)")
        #endif
    }
}
