//
//  AIChatViewModel+StreamingUI.swift
//  Minis - chat view model (Agent/Chat)
//
//  AIChatViewModel, streaming UI gates: suspending / resuming streaming UI
//  updates (deferred snapshot reload), the session-switch transition gate
//  (publishUnlessTransitioning), caching a finished block's attributed string,
//  and setStreamingTextBlockContent - the single path that writes streamed
//  text into a block, deferring the write while updates are suspended.
//
//  Map of the AIChatViewModel files: AIChatViewModel.swift.
//

import AVFoundation
import Combine
import CryptoKit
import Foundation
import ImageIO
import SQLite3
import UIKit
import os.log

private let logger = AppLogger(category: "AIChatVM")

extension AIChatViewModel {
    /// Single chokepoint for clearing `streamingUIUpdatesSuspended`. Sets the
    /// flag false (idempotent) and, if it actually transitioned, fires the
    /// resume hook so deferred consumers (the Coordinator snapshot) can catch
    /// up. Callers that need the VM-side deferred-text flush still call it
    /// themselves; this only owns the flag + hook.
    private func clearStreamingUIUpdatesSuspended() {
        guard streamingUIUpdatesSuspended else { return }
        streamingUIUpdatesSuspended = false
        onStreamingUIUpdatesResumed?()
        if needsSnapshotReloadOnResume {
            needsSnapshotReloadOnResume = false
            let totalBlocks = messages.reduce(0) { $0 + $1.blocks.count }
            let lastBlocks = messages.last?.blocks.count ?? 0
            logger.info("[BlocksLost] REPLAY retrySnapshot — suspend cleared. sid=\(sessionId?.prefix(8) ?? "nil") totalBlocks=\(totalBlocks) lastMsgBlocks=\(lastBlocks) msgCount=\(messages.count)")
            retrySnapshotReloadSignal.send()
        }
    }

    /// Called from AIChatView.onAppear REUSING path. When the agent loop ended
    /// while the user was away (no CollectionView subscriber), the
    /// `retrySnapshotReloadSignal` fired into the void and
    /// `needsSnapshotReloadOnResume` may still be set. The `didBecomeActive`
    /// observer only covers background→foreground; this covers the in-app
    /// navigation case (user switches between sessions while the app stays
    /// active). Sends `retrySnapshotReloadSignal` after a short delay so the
    /// newly-mounted CollectionView's `bindViewModel` subscription is already
    /// installed when the signal arrives.
    @MainActor
    func consumeDeferredSnapshotIfNeeded() {
        // [T-blockslost-defensive] Entry state is logged even when there is
        // nothing to consume — a silent no-op here is indistinguishable from
        // "flag was consumed into the void earlier" (defect ②'s signature)
        // when triaging from device logs.
        logger.info("[BlocksLost] consumeDeferred onAppear-reuse sid=\(sessionId?.prefix(8) ?? "nil") vm=\(vmInstanceId) needsFlag=\(needsSnapshotReloadOnResume)")
        guard needsSnapshotReloadOnResume else { return }
        needsSnapshotReloadOnResume = false
        let totalBlocks = messages.reduce(0) { $0 + $1.blocks.count }
        let lastBlocks = messages.last?.blocks.count ?? 0
        logger.info("[BlocksLost] REPLAY retrySnapshot — onAppear reuse consumed deferred. sid=\(sessionId?.prefix(8) ?? "nil") totalBlocks=\(totalBlocks) lastMsgBlocks=\(lastBlocks) msgCount=\(messages.count)")
        DispatchQueue.main.async { [weak self] in
            self?.retrySnapshotReloadSignal.send()
        }
    }

    /// Public read so the manual `objectWillChange.send()` call sites can gate.
    var isTransitionSuspended: Bool { transitionSuspended }

    /// [T-ios-stream-publish-transition-gap] Publish unless this vm is the
    /// outgoing side of a navigation transition.
    ///
    /// Every manual `objectWillChange.send()` on a STREAMING path must go
    /// through this. The audit that added it found the mitigation only half
    /// wired: `setSuspendedForTransition` was being set correctly by both
    /// ContentView observers (4300d0a29 iPad, db9fc144f iPhone), and the four
    /// low-frequency publishers (retry / edit / cache-invalidate /
    /// thinking-level) consulted `transitionSuspended` — but the four
    /// HIGHEST-frequency ones, all in `+SSEStream.swift`, published
    /// unconditionally. Those are precisely the mutations the 2026-08-10 crash
    /// log shows still running during (and after) the hosting-view teardown:
    /// `[TOOL:STREAMING]` at 19:23:26.735 / 27.138 / 27.349 is the `:718` site,
    /// firing across a transition that completed at 27.213.
    ///
    /// Eliding is safe because a suspended vm is off-screen by construction:
    /// SwiftUI re-reads the whole model when the view is next displayed, the
    /// resume path (`setSuspendedForTransition(false)`) publishes explicitly,
    /// and the underlying `messages` mutation has already happened — only the
    /// notification is dropped, never data.
    func publishUnlessTransitioning() {
        guard !transitionSuspended else { return }
        objectWillChange.send()
    }

    /// Builds the final NSAttributedString for a completed text block and stores it
    /// on the block. Must be called on the MainActor. No-op if content is empty.
    @MainActor
    func cacheAttributedString(for block: AssistantBlock) {
        guard !block.content.isEmpty else { return }
        // [T-limits-per-parent] A sub agent run nobody is looking at does not
        // pre-render: the attributed string exists only to put pixels on a
        // screen, and the view builds it lazily when the transcript is opened
        // (the same reason `releaseRenderState` may drop it). Up to 18 children
        // can run at once now, each pre-rendering every text block at every
        // tool boundary and turn end. The markdown parse is kept.
        if helperConfig != nil, let sid = sessionId, !ViewModelCache.shared.isOnScreen(sid) { return }
        // [T-ios-markdown-rerender-burst] Persist the parsed MarkdownContent back
        // onto the block, not just the rendered attributed string. Previously
        // this parsed `MarkdownContent(prepared)` to render the attributed
        // string but threw the parse away, leaving `block.cachedMarkdown` nil
        // for messages loaded from DB (loadSession calls this for every text
        // block). The SelectableMarkdownView render path then re-ran cmark on
        // EVERY updateUIView — and for table-containing messages (which
        // [TablePathFix] forces through fresh render, bypassing
        // cachedAttributedString) that re-parse fired 6–12× per scroll-decel
        // second, dropping 5–8 frames. Caching the parse makes the render path
        // hit `cachedContent` (skip re-parse) AND keys its content-hash off the
        // stable `blocks.hashValue` so the per-coordinator hash-skip can land.
        // No extra work: we were already computing this MarkdownContent here.
        let content = block.cachedMarkdown ?? MarkdownContent(prepareMarkdownForRender(block.content))
        block.cachedMarkdown = content
        block.cachedAttributedString = autoreleasepool {
            renderMarkdownBlocks(content.blocks)
        }
    }

    @MainActor
    func setStreamingUIUpdatesSuspended(_ suspended: Bool, caller: String = #function, file: String = #fileID) {
        guard streamingUIUpdatesSuspended != suspended else { return }
        // [T-ios-scroll-suspend-leak] Full lifecycle trace of every true↔false
        // transition. When UI/DB inconsistency is reported, this lets us see
        // whether a SUSPEND ever got a matching RESUME (the leak = a SUSPEND with
        // no RESUME before the session was switched away).
        //
        // [T-scroll-suspend-caller-cost] The caller comes from #function /
        // #fileID, not Thread.callStackSymbols: symbolicating the stack (twice)
        // cost 22-26 ms (Debug build, iPhone 17 Pro) at every drag start and
        // 7-26 ms at every settle, on the main thread; it was not DEBUG-gated,
        // so Release paid for it too.
        let caller = "\(caller) (\((file as NSString).lastPathComponent))"
        logger.info("[SuspendState] \(suspended ? "SUSPEND" : "RESUME") sid=\(sessionId?.prefix(8).description ?? "nil") caller=\(caller)")
        if suspended {
            streamingUIUpdatesSuspended = true
            streamingDisplayCoordinator.pauseForSuspension()
        } else {
            // [T-ios-ui-blocks-lost-suspend-resume] Flush VM-side deferred text
            // FIRST so `messages` holds the freshest content, then clear the
            // flag + fire the resume hook so the Coordinator rebuilds any
            // snapshot it deferred during the suspend window.
            flushDeferredStreamingTextUpdateIfNeeded()
            clearStreamingUIUpdatesSuspended()
            streamingDisplayCoordinator.resumePendingParses()
            // [T-ios-tool-status-desync] Republish so tool-status views
            // (FloatingToolBar, ToolStatusBar) pick up any toolBlocks /
            // tool_use mutations that landed while suspended. Without this,
            // @Published only fires on assignment — in-place mutations to
            // `messages` during the suspend window are invisible to
            // subscribers. Mirrors setSuspendedForTransition(false).
            objectWillChange.send()
        }
    }

    /// Gate UI invalidation while this vm is on the outgoing side of a
    /// session-switch. ContentView calls `setSuspendedForTransition(true)` on
    /// the previously-selected vm immediately before `selectedSessionId`
    /// flips, then schedules a `setSuspendedForTransition(false)` after a
    /// short delay so the next time the user comes back to this session the
    /// streaming UI catches up.
    /// See `transitionSuspended` doc-comment for the full crash motivation.
    @MainActor
    func setSuspendedForTransition(_ suspended: Bool) {
        guard transitionSuspended != suspended else { return }
        transitionSuspended = suspended
        // While transition-suspended, also keep the streaming text path in
        // defer mode. On resume, fall back to whatever explicit value the
        // scroll-suppression callers had requested (we conservatively clear,
        // since the most common case during a transition is no scroll).
        if suspended {
            streamingUIUpdatesSuspended = true
            streamingDisplayCoordinator.pauseForSuspension()
        } else {
            flushDeferredStreamingTextUpdateIfNeeded()
            // [T-ios-ui-blocks-lost-suspend-resume] Clear via the chokepoint so
            // the Coordinator's resume hook fires too (rebuilds any deferred
            // snapshot), in addition to the republish below.
            clearStreamingUIUpdatesSuspended()
            streamingDisplayCoordinator.resumePendingParses()
            // Republish so the new (or returning) message-list binding picks
            // up the current `messages` snapshot — Published only fires on
            // assignment, so any mutations that occurred during suspend are
            // now reflected in `messages` but no subscriber has been notified.
            objectWillChange.send()
        }
    }

    @MainActor
    func setStreamingTextBlockContent(
        msgIdx: Int,
        blockIdx: Int,
        text: String,
        parsedMarkdown: MarkdownContent?,
        cacheAttributedString shouldCacheAttributedString: Bool,
        requestScroll: Bool
    ) {
        // Compatibility for pre-R20 callers that still pass indices. R20 token
        // callers use the explicit overload in StreamingDisplayViewModel.swift;
        // this path resolves by immutable IDs and is admitted only for the
        // current run's legacy nil-session identity.
        guard msgIdx >= 0, msgIdx < messages.count,
              blockIdx >= 0, blockIdx < messages[msgIdx].blocks.count else { return }
        let message = messages[msgIdx]
        let block = message.blocks[blockIdx]
        guard case .text = block.kind else { return }
        guard let run = legacyDisplayRunTokenIfAdmitted() else { return }
        let token = DisplayBlockToken(run: run, messageId: message.id, blockId: block.id)
        streamingDisplayCoordinator.invalidate(token: token)

        if streamingUIUpdatesSuspended {
            // [DIAG-SUSPEND] UI updates are suspended (e.g. tool detail sheet is presented).
            // If this is the FINAL flush (cacheAttributedString=true), the content will be
            // deferred until the sheet is dismissed. If the sheet never dismisses properly,
            // the cell stays empty.
            // Ordered-key queue: O(1) replace by (messageId, blockId), order
            // preserved, final-cache flags OR-merged.
            streamingDisplayCoordinator.enqueueDeferred(
                token: token,
                text: text,
                parsedMarkdown: parsedMarkdown,
                cacheAttributedString: shouldCacheAttributedString,
                requestScroll: requestScroll
            )
            return
        }

        applyStreamingTextBlockContentForR20(
            runToken: run,
            messageId: message.id,
            blockId: block.id,
            text: text,
            parsedMarkdown: parsedMarkdown,
            cacheAttributedString: shouldCacheAttributedString,
            requestScroll: requestScroll
        )
    }

    @MainActor
    func applyStreamingTextBlockContent(
        _ block: AssistantBlock,
        messageId: UUID,
        text: String,
        parsedMarkdown: MarkdownContent?,
        cacheAttributedString shouldCacheAttributedString: Bool
    ) {
        // Compatibility entry point: still requires the current run and an
        // exact ID match, so callers cannot bypass U1 by using this overload.
        guard let run = legacyDisplayRunTokenIfAdmitted() else { return }
        let token = DisplayBlockToken(run: run, messageId: messageId, blockId: block.id)
        guard displayTextBlock(for: token) === block else { return }
        _ = applyStreamingTextBlockContentForR20(
            runToken: run, messageId: messageId, blockId: block.id,
            text: text, parsedMarkdown: parsedMarkdown,
            cacheAttributedString: shouldCacheAttributedString, requestScroll: false
        )
    }

    /// Shared R20 display-hotpath marks. Kept in this original file so the
    /// streaming diagnostics contract remains visible to source-pinning tests.
    @MainActor
    func recordR20StreamingApply(finalFlush: Bool) {
        HangDetector.mark("stream apply")
        StreamingHangLogger.shared.recordStreamingFlush(finalFlush: finalFlush)
    }

    @MainActor
    func flushDeferredStreamingTextUpdateIfNeeded() {
        // R20: only the coordinator's token-aware queue is authoritative.
        // Legacy deferredStreamingTextUpdates (array indices) is intentionally
        // not drained: it cannot prove which run/message/block produced it.
        streamingDisplayCoordinator.flushDeferred(on: self)
    }
}
