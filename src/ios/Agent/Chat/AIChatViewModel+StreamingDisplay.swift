import Foundation
import UIKit

private let logger = AppLogger(category: "AIChatViewModel")

// P4 (R18): streaming display scheduling layer.
//
// The stream loop only produces snapshots into this coordinator. The UI pause
// signal (`streamingUIUpdatesSuspended`, driven by scrolling / sheet / session
// transition) is checked HERE, before a Markdown parse is started, so receiving
// events, persistence and tool execution never wait for display work. Each
// block has at most one parse in flight and one latest waiting snapshot; every
// snapshot carries a generation and late completions are discarded (or used
// only to launch the newer waiting snapshot, never applied).
//
// Markdown is always parsed from the FULL snapshot text. There is no per-line
// incremental parse: fences, tables and blockquotes can change earlier lines.

@MainActor
final class StreamingDisplayCoordinator {
    private struct BlockReference {
        let messageId: UUID
        let blockId: UUID
        var msgIdx: Int
        var blockIdx: Int
    }

    private weak var viewModel: AIChatViewModel?
    private var coalescer = StreamingSnapshotCoalescer()
    private var deferred = DeferredStreamingTextQueue<MarkdownContent>()
    private var references: [UUID: BlockReference] = [:]
    private var parseTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var parseStarts = 0
    private(set) var resumes = 0

    init(viewModel: AIChatViewModel) {
        self.viewModel = viewModel
    }

    /// Enqueue one display snapshot. Called from the stream loop / smooth drip
    /// (already on the MainActor); never blocks on parsing.
    func submit(msgIdx: Int, blockIdx: Int, messageId: UUID, blockId: UUID,
                text: String, cacheAttributedString: Bool, requestScroll: Bool) {
        guard let vm = viewModel else { return }
        references[blockId] = BlockReference(messageId: messageId, blockId: blockId,
                                             msgIdx: msgIdx, blockIdx: blockIdx)
        guard let snapshot = coalescer.submit(blockId: blockId, text: text,
                                              cacheAttributedString: cacheAttributedString,
                                              requestScroll: requestScroll) else {
            // One parse is already in flight for this block; the newest
            // snapshot is now the single waiting one.
            return
        }
        if vm.streamingUIUpdatesSuspended {
            // Pause display work (including parsing) while scrolling / sheet is
            // up. No parse starts; the latest raw snapshot waits for resume.
            coalescer.deferLaunch(blockId: blockId, snapshot: snapshot)
            return
        }
        startParse(blockId: blockId, snapshot: snapshot)
    }

    private func startParse(blockId: UUID, snapshot: StreamingSnapshotCoalescer.Snapshot) {
        guard let ref = references[blockId] else {
            coalescer.invalidate(blockId: blockId)
            return
        }
        parseStarts += 1
        let text = snapshot.text
        let generation = snapshot.generation
        parseTasks[blockId] = Task { [weak self] in
            let parsed = await Task.detached(priority: .userInitiated) { () -> MarkdownContent in
                MarkdownContent(prepareMarkdownForRender(text))
            }.value
            guard !Task.isCancelled else { return }
            await self?.finishParse(blockId: blockId, generation: generation, parsed: parsed, ref: ref)
        }
    }

    private func finishParse(blockId: UUID, generation: UInt64,
                             parsed: MarkdownContent, ref: BlockReference) {
        parseTasks[blockId] = nil
        guard let vm = viewModel else { return }
        switch coalescer.complete(blockId: blockId, generation: generation) {
        case .none:
            return
        case .stale(let next):
            // The completed parse was for an older snapshot: drop its AST.
            if vm.streamingUIUpdatesSuspended {
                coalescer.deferLaunch(blockId: blockId, snapshot: next)
            } else {
                startParse(blockId: blockId, snapshot: next)
            }
        case .apply(let snapshot):
            if vm.streamingUIUpdatesSuspended {
                enqueueDeferred(messageId: ref.messageId, blockId: ref.blockId,
                                text: snapshot.text, parsedMarkdown: parsed,
                                cacheAttributedString: snapshot.cacheAttributedString)
            } else {
                vm.setStreamingTextBlockContent(
                    msgIdx: ref.msgIdx,
                    blockIdx: ref.blockIdx,
                    text: snapshot.text,
                    parsedMarkdown: parsed,
                    cacheAttributedString: snapshot.cacheAttributedString,
                    requestScroll: snapshot.requestScroll
                )
            }
        }
    }

    // MARK: Deferred updates (UI paused)

    /// Stores the newest raw text (no parse has run). The final cache flag is
    /// OR-merged by the ordered queue.
    func enqueueDeferred(messageId: UUID, blockId: UUID, text: String,
                         parsedMarkdown: MarkdownContent?, cacheAttributedString: Bool) {
        deferred.enqueue(StreamingTextSnapshot(
            messageId: messageId,
            blockId: blockId,
            text: text,
            payload: parsedMarkdown,
            cacheAttributedString: cacheAttributedString
        ))
    }

    /// Drains deferred updates in first-insertion order. Message and block ids
    /// are indexed ONCE instead of scanning `messages` per pending update.
    func flushDeferred(on vm: AIChatViewModel) {
        let pending = deferred.drain()
        if !pending.isEmpty {
            var messageIndexByID: [UUID: Int] = [:]
            messageIndexByID.reserveCapacity(vm.messages.count)
            var blockLocationByID: [UUID: (messageIndex: Int, blockIndex: Int)] = [:]
            for (messageIndex, message) in vm.messages.enumerated() {
                messageIndexByID[message.id] = messageIndex
                for (blockIndex, block) in message.blocks.enumerated() {
                    blockLocationByID[block.id] = (messageIndex, blockIndex)
                }
            }
            for update in pending {
                guard let messageIndex = messageIndexByID[update.messageId],
                      let location = blockLocationByID[update.blockId],
                      location.messageIndex == messageIndex,
                      messageIndex < vm.messages.count,
                      location.blockIndex < vm.messages[messageIndex].blocks.count else { continue }
                let message = vm.messages[messageIndex]
                let block = message.blocks[location.blockIndex]
                vm.applyStreamingTextBlockContent(
                    block,
                    messageId: message.id,
                    text: update.text,
                    parsedMarkdown: update.payload,
                    cacheAttributedString: update.cacheAttributedString
                )
            }
            if vm.isNearBottom {
                vm.scrollToBottomSignal.send()
            }
        }
        resumePendingParses()
    }

    /// Resume parses that were deferred while the UI was paused. Late results
    /// from before the pause are still generation-checked by `coalescer`.
    func resumePendingParses() {
        guard let vm = viewModel,
              !vm.streamingUIUpdatesSuspended,
              !vm.transitionSuspended else { return }
        var didResume = false
        for blockId in coalescer.blockIds {
            if let next = coalescer.resume(blockId: blockId) {
                didResume = true
                startParse(blockId: blockId, snapshot: next)
            }
        }
        if didResume {
            resumes += 1
            logger.info("[StreamDisplay] resume pending parses blocks=\(coalescer.inFlightCount) deferred=\(deferred.count)")
        }
    }

    /// Drops any in-flight/queued display snapshot for a block. Called before a
    /// direct authoritative write (final flush, tool boundary, stop) so a late
    /// parse can never overwrite the final text with an older prefix.
    func invalidate(blockId: UUID) {
        coalescer.invalidate(blockId: blockId)
        parseTasks.removeValue(forKey: blockId)?.cancel()
        references.removeValue(forKey: blockId)
        if !deferred.isEmpty {
            let kept = deferred.drain().filter { $0.blockId != blockId }
            for item in kept { deferred.enqueue(item) }
        }
    }

    func cancelAll() {
        coalescer.removeAll()
        for (_, task) in parseTasks { task.cancel() }
        parseTasks.removeAll(keepingCapacity: false)
        references.removeAll(keepingCapacity: false)
        deferred.removeAll()
    }
}
