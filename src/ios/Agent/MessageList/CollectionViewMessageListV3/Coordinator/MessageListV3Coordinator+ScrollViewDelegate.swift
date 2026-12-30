//
//  MessageListV3Coordinator+ScrollViewDelegate.swift
//  Minis - V3 chat message list (Agent/MessageList/CollectionViewMessageListV3)
//
//  UICollectionViewDataSourcePrefetching and UIScrollViewDelegate callbacks,
//  scroll-decel instrumentation, and the post-interaction settle pass.
//
//  Seam: one `extension CollectionViewMessageListV3.Coordinator`. Members keep
//  the 8-space indent of the class body they came from, so text searches and
//  the source-pinning tests in MinisTests/Standalone still match. Stored state
//  is declared in MessageListV3Coordinator.swift (search "Stored state of
//  +ScrollViewDelegate" there, or the prelude at the top of the class).
//
//  File map and split rules: CollectionViewMessageListV3.swift (this folder).
//

import SwiftUI
import UIKit
import Combine
import UniformTypeIdentifiers

extension CollectionViewMessageListV3.Coordinator {

        // MARK: - UICollectionViewDataSourcePrefetching

        func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
            guard let vm, let layout = viewController?.messageListLayout else { return }
            // Items below come from previousSnapshotIds (snapshot-locked) — the
            // messages they're resolved against must be the SAME locked array,
            // or a concurrent loadSession() swap makes every lookup miss and
            // estimates collapse to the 44pt fallback. [T-ios-blocks-lost-render]
            let messages = snapshotMessages.isEmpty ? vm.messages : snapshotMessages
            let width = maxContentWidth
            for indexPath in indexPaths {
                let index = indexPath.item
                // Skip if we already have a measured or precalculated height.
                // estimateItemHeight calls NSAttributedString.boundingRect which invokes
                // CoreText font shaping (GSUB lookups) — for complex markdown blocks this
                // can take hundreds of ms per cell and accumulate into a watchdog crash
                // when the user scrolls back through long history. See 3a9fb98 for the
                // matching configureCell guard.
                guard layout.cachedHeight(at: index) == nil,
                      !layout.hasPrecalcHeight(at: index) else { continue }
                guard index < previousSnapshotIds.count else { continue }
                let item = previousSnapshotIds[index]
                let est = Self.estimateItemHeight(item, messages: messages, width: width)
                layout.setEstimatedHeight(est, at: index)
            }
        }

        // MARK: - UIScrollViewDelegate

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            if streamingTopScroll.isHolding {
                streamingTopScroll.userBeganDragging()
                vm?.streamingDisplayCoordinator.setScrollFollowSuppressed(false)
                scrollCorrectionGate.invalidate()
            }
            dragGeneration &+= 1
            #if DEBUG
            AppLogger(category: "ScrollDiag").info("[ScrollDiag][willBeginDragging] offset=\(String(format: "%.0f", scrollView.contentOffset.y)) contentSize=\(String(format: "%.0f", scrollView.contentSize.height)) visibleCells=\(viewController?.collectionView?.visibleCells.count ?? -1)")
            // [DecelDisplayLink] Safety: if the user grabs again mid-decel, stop
            // the previous link so it doesn't keep ticking under the new gesture.
            stopDecelDisplayLink()
            #endif
            scrollMode = .userBrowsing
            // Cancel session-load clamp immediately — user has started interacting.
            clampAfterSessionLoad = false
            // A manual drag breaks the up-button's turn-walk chain: the next tap
            // should re-anchor to wherever the user landed, not continue the old
            // sequence.
            lastJumpedUserId = nil
            viewController?.messageListLayout?.deferSelfSizing = true
            vm?.setStreamingUIUpdatesSuspended(true)
        }

        func scrollViewWillEndDragging(
            _ scrollView: UIScrollView,
            withVelocity velocity: CGPoint,
            targetContentOffset: UnsafeMutablePointer<CGPoint>
        ) {
            // [ScrollDecel] Fires the instant the finger lifts and UIKit has
            // projected where the deceleration will land. Logs the launch
            // velocity + projected target so the upcoming decel can be
            // correlated to the content region it's about to render.
            decelTargetOffset = targetContentOffset.pointee.y
            #if DEBUG
            AppLogger(category: "ScrollDecel").info("[ScrollDecel][willEndDragging] vy=\(String(format: "%.0f", velocity.y))pt/s offset=\(String(format: "%.0f", scrollView.contentOffset.y)) → target=\(String(format: "%.0f", decelTargetOffset)) projDist=\(String(format: "%.0f", decelTargetOffset - scrollView.contentOffset.y)) cs=\(String(format: "%.0f", scrollView.contentSize.height))")
            #endif
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                settleAfterInteraction(scrollView)
            }
        }

        func scrollViewWillBeginDecelerating(_ scrollView: UIScrollView) {
            // [ScrollDecel] DECELERATION START — the marker the analysis hangs
            // off. Every subsequent slow frame is logged as "+Xms into decel".
            let now = CACurrentMediaTime()
            decelStartTime = now
            decelLastFrameTime = now
            decelStartOffset = scrollView.contentOffset.y
            decelFrameCount = 0
            decelSlowFrameCount = 0
            #if DEBUG
            let visibleN = viewController?.collectionView?.visibleCells.count ?? -1
            AppLogger(category: "ScrollDecel").info("[ScrollDecel][BEGIN] offset=\(String(format: "%.0f", decelStartOffset)) target=\(String(format: "%.0f", decelTargetOffset)) decelDist=\(String(format: "%.0f", decelTargetOffset - decelStartOffset)) visibleCells=\(visibleN) deferSelfSizing=\((viewController?.messageListLayout?.deferSelfSizing ?? false) ? 1 : 0)")
            // [DecelDisplayLink] Start the real-frame-rate meter only for this
            // decel phase. Drops/summary go to the log; CADisplayLink is removed
            // in scrollViewDidEndDecelerating below.
            startDecelDisplayLink()
            #endif
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            // [ScrollDecel] DECELERATION END — summarize the phase: total
            // duration, frames, how many were slow (dropped), final offset.
            if decelStartTime > 0 {
                #if DEBUG
                let dur = (CACurrentMediaTime() - decelStartTime) * 1000
                AppLogger(category: "ScrollDecel").info("[ScrollDecel][END] dur=\(String(format: "%.0f", dur))ms frames=\(self.decelFrameCount) slowFrames=\(self.decelSlowFrameCount) offset \(String(format: "%.0f→%.0f", self.decelStartOffset, scrollView.contentOffset.y)) (target was \(String(format: "%.0f", self.decelTargetOffset)))")
                // [DecelDisplayLink] Print the REAL frame-rate summary for this
                // decel and stop the link. If actualFps≈vsync and drops=0 the
                // visual "jitter" wasn't a dropped frame at all.
                logDecelDisplayLinkSummary()
                stopDecelDisplayLink()
                #endif
                decelStartTime = 0
            }
            let generation = dragGeneration
            DispatchQueue.main.async { [weak self, weak scrollView] in
                guard let self, let scrollView, self.dragGeneration == generation,
                      self.viewController?.collectionView === scrollView,
                      !scrollView.isDragging, !scrollView.isDecelerating else { return }
                self.settleAfterInteraction(scrollView)
            }
        }

        /// [ScrollDecel] Called from scrollViewDidScroll. While decelerating,
        /// measures the gap since the previous frame; a gap above the threshold
        /// is a dropped/janky frame and gets logged with how far into the decel
        /// it happened, the current offset/scroll direction, and how many cells
        /// are on screen (heavy cells = expensive sizeThatFits). This is the
        /// "which stage of the decel started the costly render" signal.
        private func logDecelFrameIfSlow(_ scrollView: UIScrollView) {
            #if DEBUG
            guard decelStartTime > 0, scrollView.isDecelerating else { return }
            let now = CACurrentMediaTime()
            let gap = now - decelLastFrameTime
            decelLastFrameTime = now
            decelFrameCount += 1
            guard gap > decelSlowFrameThreshold else { return }
            decelSlowFrameCount += 1
            let sinceStart = (now - decelStartTime) * 1000
            let off = scrollView.contentOffset.y
            let dir = off >= decelStartOffset ? "↓" : "↑"
            let visibleN = viewController?.collectionView?.visibleCells.count ?? -1
            AppLogger(category: "ScrollDecel").warning("[ScrollDecel][SLOW-FRAME] +\(String(format: "%.0f", sinceStart))ms into decel gap=\(String(format: "%.0f", gap * 1000))ms offset=\(String(format: "%.0f", off))\(dir) remainToTarget=\(String(format: "%.0f", self.decelTargetOffset - off)) visibleCells=\(visibleN) frame#\(self.decelFrameCount)")
            #endif
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // Start one bounded, cursor-based read slightly before a fast
            // upward scroll hits the oldest loaded row. No cell prefetch or
            // extra work during normal tail-follow and programmatic scrolls.
            let approachingHistory = (scrollView.isDragging || scrollView.isDecelerating)
                && scrollView.contentOffset.y < lastDidScrollOffsetY
            let historyThreshold: CGFloat = approachingHistory ? max(24, min(320, scrollView.bounds.height * 0.4)) : 24
            if scrollView.contentOffset.y <= historyThreshold,
               let vm, displayHistoryPagePlan != nil, !vm.isLoadingSession,
               scrollMode == .userBrowsing, !streamingTopScroll.isHolding,
               scrollCorrectionGate.owner == nil, !isFlushing,
               !displayHistoryPageLoadInFlight, !displayHistoryExhausted {
                // R19.2 P2: load the page ABOVE the rendered window from SQLite.
                //
                // Why a DB read rather than extending an in-memory slice: the
                // list's job here is to reach further back in a LONG session.
                // `loadDisplayPageBefore` reads only that page (keyset LIMIT,
                // turn-aligned) so the first screen's cost does not grow with
                // history, and the rows are real persisted rows even after a
                // reload/compact replaced the in-memory objects.
                //
                // The in-memory planner stays as a safe FALLBACK (see
                // `loadEarlierDisplayPageInMemory`) for a window whose rows have
                // no resolvable DB cursor — it can only widen within the full
                // `vm.messages` array, which is never truncated.
                requestOlderDisplayPageFromDB(scrollView: scrollView, vm: vm)
            }
            // [T-scroll-sync-defer] Hold back sync refreshes while the user flings.
            if scrollView.isTracking || scrollView.isDecelerating {
                ChatScrollActivity.noteMoving()
            }
            // [T-ios-wheel-scroll-pin-fight] Leave auto-follow when the user
            // scrolls up with an INDIRECT pointer (mouse wheel, trackpad,
            // iPhone Mirroring).
            //
            // `scrollViewWillBeginDragging` is the only ordinary way out of
            // `.autoScrolling` (the other two are scroll-to-top and the
            // screenshot pass), and indirect scrolling never fires it -- it is
            // not a touch drag. So the mode stayed `.autoScrolling` no matter
            // how far the user scrolled, and the contentSize KVO re-pinned the
            // viewport on every self-sizing tick: at the bottom, where cells
            // are still measuring, that reads as the view repeatedly yanking
            // itself back down. (The `[KVO] PIN-WHILE-SCROLLING ... MODE SHOULD
            // BE userBrowsing` line exists for exactly this case.)
            //
            // Scoped to INDIRECT scrolling only, so a touch-only device cannot
            // reach this at all and its behaviour is bit-for-bit unchanged --
            // see `isIndirectScroll`. Within that scope the trigger is the
            // offset moving up, and every other condition is a veto. Each guard
            // below protects one behaviour that must survive:
            //
            //   - moved up by more than noise -> streaming (offset grows) and
            //     cell self-sizing jitter (a few pt) can never trigger it;
            //   - not animating to bottom -> the scroll-to-bottom button's
            //     animation travels upward and must not cancel itself;
            //   - not in the session-load clamp -> the first-load settle window
            //     adjusts the offset on its own and is not user intent.
            //
            // The way back in is untouched: `settleAfterInteraction` re-acquires
            // auto-scroll only within `reacquireAutoScrollThreshold` (4pt) of the
            // bottom, the tight rule [T-ios-trackpad-scroll-jitter] already
            // settled on. Touch dragging is unaffected -- it still goes through
            // `scrollViewWillBeginDragging` and gets there first.
            let offsetY = scrollView.contentOffset.y
            if scrollMode == .autoScrolling,
               !streamingTopScroll.isHolding,
               Self.isIndirectScroll(scrollView),
               !isAnimatingScrollToBottom,
               !clampAfterSessionLoad,
               offsetY < lastDidScrollOffsetY - indirectScrollExitThreshold {
                AppLogger(category: "ScrollDiag").info("[ScrollDiag][indirectScrollExit] offset \(String(format: "%.0f", lastDidScrollOffsetY))→\(String(format: "%.0f", offsetY)) panState=\(scrollView.panGestureRecognizer.state.rawValue) touches=\(scrollView.panGestureRecognizer.numberOfTouches) tracking=\(scrollView.isTracking) decel=\(scrollView.isDecelerating) — auto→browse")
                scrollMode = .userBrowsing
                streamingTopScroll.userBeganDragging()
                scrollCorrectionGate.invalidate()
                // Same follow-ups willBeginDragging performs for a touch drag.
                lastJumpedUserId = nil
                viewController?.messageListLayout?.deferSelfSizing = true
            }
            lastDidScrollOffsetY = offsetY

            // [ScrollDecel] Detect dropped frames during the deceleration phase
            // (cheap: early-returns unless decelerating + frame gap exceeded).
            logDecelFrameIfSlow(scrollView)
            #if DEBUG
            // [T-ios-scroll-metrics-ring] Per-frame offset/contentSize sample —
            // lets the pulled trace reconstruct exactly when visible content
            // shifted vs when the offset moved (jitter = the two disagreeing).
            ScrollMetricsRecorder.shared.record(
                kind: "scroll", a: scrollView.contentOffset.y,
                b: scrollView.contentSize.height,
                pos: scrollView.isDecelerating ? "decel" : (scrollView.isTracking ? "drag" : "idle"),
                offset: scrollView.contentOffset.y)
            #endif
            if let vm {
                // IMPORTANT: only write when the value actually changes.
                // `isNearBottom` is `@Published`, and every write broadcasts
                // `objectWillChange` to every SwiftUI view observing the VM —
                // triggering a full AttributeGraph invalidation+re-evaluation
                // pass on the SwiftUI update thread. On iPhone 8 this was
                // burning 100% of one CPU core every scroll frame.
                let nb = isNearBottom()
                if vm.isNearBottom != nb {
                    #if DEBUG
                    // Diagnostics: record every isNearBottom TRANSITION with the
                    // scroll position and the user-turn the viewport is in, plus
                    // the resulting up/down-button visibility (!messages.empty &&
                    // !isNearBottom). Only fires on change, so it stays off the
                    // per-frame hot path. ScrollMetricsRecorder is DEBUG-only.
                    let turn = currentViewportUserTurn()
                    ScrollMetricsRecorder.shared.record(kind: "nbChange",
                        idx: turn.index, a: nb ? 1 : 0, b: Double(turn.total),
                        pos: "buttonsVisible=\(!vm.messages.isEmpty && !nb)",
                        offset: Double(scrollView.contentOffset.y),
                        note: Self.nbDump(viewController?.collectionView))
                    #endif
                    vm.isNearBottom = nb
                }
                let atTop = isAtContentTop()
                if vm.isAtFirstTurn != atTop { vm.isAtFirstTurn = atTop }
                vm.contentOffsetYSignal.send(scrollView.contentOffset.y)
            }
            #if DEBUG
            // Detect offset jumps right after settle
            if settleJustFinished {
                let delta = scrollView.contentOffset.y - lastLoggedOffset
                if abs(delta) > 2 {
                    AppLogger(category: "Settle").debug("[Settle] POST-SETTLE JUMP offset \(String(format: "%.1f→%.1f", lastLoggedOffset, scrollView.contentOffset.y)) delta=\(String(format: "%.1f", delta)) tracking=\(scrollView.isTracking) decel=\(scrollView.isDecelerating) contentSize=\(String(format: "%.1f", scrollView.contentSize.height))")
                    settleJustFinished = false
                }
            }
            // [ScrollStall] Per-second scroll trajectory: offset, distance moved
            // since last flush, mode, tracking/decel state. Helps correlate
            // hitches with offset bursts.
            scrollSamples += 1
            let now = CACurrentMediaTime()
            if now - lastScrollFlush > 1.0 {
                let off = scrollView.contentOffset.y
                let dist = abs(off - lastScrollFlushOffset)
                AppLogger(category: "ScrollStall").debug("[SCR] last1s samples=\(scrollSamples) offset=\(String(format: "%.0f", off)) Δdist=\(String(format: "%.0f", dist)) cs=\(String(format: "%.0f", scrollView.contentSize.height)) mode=\(self.scrollMode == .autoScrolling ? "auto" : "browse") tracking=\(scrollView.isTracking ? 1 : 0) decel=\(scrollView.isDecelerating ? 1 : 0) deferred=\((self.viewController?.messageListLayout?.deferSelfSizing ?? false) ? 1 : 0)")
                scrollSamples = 0
                lastScrollFlushOffset = off
                lastScrollFlush = now
            }
            #endif
        }
        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            isAnimatingScrollToBottom = false
            // Final clamp: ensure offset doesn't exceed actual content bounds
            // after the animation completes (contentSize may have changed mid-flight).
            guard let cv = viewController?.collectionView else { return }
            let maxOff = max(0, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            if cv.contentOffset.y > maxOff {
                cv.contentOffset.y = maxOff
            }
        }

        /// R20 U6: called when the status bar is tapped. Enter browsing mode
        /// immediately, revoke the session-load clamp, cancel queued follow and
        /// pagination work, and invalidate any older follow intent. Returning
        /// true preserves native scroll-to-top; this is not a history load.
        func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
            guard let cv = viewController?.collectionView, cv === scrollView else { return false }
            // First invocation during a fresh jump takes ownership. UIKit may
            // ask again while the same jump is already animating; preserve the
            // idempotent hold for that jump, but do not ignore a newly requested
            // top jump after the previous one completed (phase returned idle).
            _ = streamingTopScroll.shouldScrollToTop()
            dragGeneration &+= 1
            scrollMode = .userBrowsing
            clampAfterSessionLoad = false
            isAnimatingScrollToBottom = false
            pendingScrollWork?.cancel()
            pendingScrollWork = nil
            pendingStreamingLayout?.cancel()
            pendingStreamingLayout = nil
            displayHistoryPageLoadGeneration = UUID()
            displayHistoryPageLoadInFlight = false
            scrollCorrectionGate.invalidate()
            vm?.streamingDisplayCoordinator.setScrollFollowSuppressed(true)
            viewController?.messageListLayout?.deferSelfSizing = true
            return true
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            guard let cv = viewController?.collectionView, cv === scrollView,
                  streamingTopScroll.isHolding else { return }
            streamingTopScroll.didScrollToTop()
            scrollMode = .userBrowsing
            // Status-bar jumps are not drags, so no settle callback clears the
            // defer flag we set when the jump began. Re-enable self-sizing on
            // completion while keeping the browse hold; no bottom pin here.
            settleAfterInteraction(scrollView)
            syncScrollFlags()
        }

        /// [T-ios-defer-retry-never-consumed] Recursively walks a cell's subview
        /// tree and applies `body` to every hosted `SelectableMarkdownTextView`.
        /// Mirrors `invalidateTableAttachmentsInSubviews` in
        /// MessageListInfrastructure — the markdown view is nested several
        /// levels inside the UIHostingConfiguration's view tree, so there is no
        /// direct handle on it from the cell.
        static func forEachMarkdownTextView(in view: UIView,
                                                    _ body: (SelectableMarkdownTextView) -> Void) {
            if let tv = view as? SelectableMarkdownTextView { body(tv) }
            for sub in view.subviews { forEachMarkdownTextView(in: sub, body) }
        }

        private func settleAfterInteraction(_ scrollView: UIScrollView) {
            // Re-acquire auto-scroll only when the user settled essentially at
            // the bottom (tight threshold), not merely "near" it. This stops
            // small trackpad scrolls on iPad from snapping back to the bottom
            // and jittering. [T-ios-trackpad-scroll-jitter]
            let atBottom = isWithinBottom(reacquireAutoScrollThreshold)
            if atBottom, !streamingTopScroll.isHolding {
                scrollMode = .autoScrolling
            }
            guard let layout = viewController?.messageListLayout,
                  let cv = viewController?.collectionView else { return }

            #if DEBUG
            let nearBottom = isNearBottom()
            let deferredCount = layout.deferredHeightCount
            AppLogger(category: "Settle").debug("[Settle] BEGIN mode=\(scrollMode == .autoScrolling ? "auto" : "browse") nearBottom=\(nearBottom) offset=\(String(format: "%.1f", cv.contentOffset.y)) contentSize=\(String(format: "%.1f", cv.contentSize.height)) deferredHeights=\(deferredCount) hasPendingSnapshot=\(hasPendingSnapshot)")
            #endif

            // Re-enable self-sizing so future layout passes use real heights.
            layout.deferSelfSizing = false

            // R20 U6: capture the stable item + viewport-relative position
            // BEFORE any deferred height correction is consumed. This anchor
            // is used once after layout; we never restore a raw numeric offset.
            let needsHeightFlush = layout.deferredHeightCount > 0
            // A pending prepend already has the pre-change anchor. Its single
            // restore will include these height changes as well.
            let ownsCorrection = scrollCorrectionGate.owner == nil && (scrollMode == .userBrowsing || streamingTopScroll.isHolding)
            let correctionEpoch = ownsCorrection ? scrollCorrectionGate.begin(.heightCommit) : nil
            defer { if let correctionEpoch { scrollCorrectionGate.finish(correctionEpoch) } }
            let r20CapturedAnchor: ScrollViewportAnchorPolicy.Anchor<MessageListItem>? = needsHeightFlush && ownsCorrection
                ? captureR20ViewportAnchor(in: cv)
                : nil

            // [T-ios-defer-retry-never-consumed] Now that the defer window is
            // genuinely closed, let every visible markdown view apply a
            // correction it had to skip while the window was open.
            //
            // `SelectableMarkdownTextView.invalidateCellSizeIfNeeded` bails out
            // when `deferSelfSizing` is true, logging "will retry" and arming a
            // 0.6s timer. That timer is not a reliable consumer: it can fire
            // while the user is still dragging (landing back in the same bail),
            // and once the stream stops mutating the text storage the
            // fingerprint early-exit swallows the re-measure entirely — the
            // correction is then lost until the session is re-entered. Field
            // repro 2026-08-09: three skips in one session, none consumed; the
            // 11:01:27 one left a ~197pt error on screen for the remaining 38s
            // of the log, which is why the user could screenshot the overlap.
            //
            // Only views that actually owe a correction do any work — the call
            // is an early `guard` on a Bool for everyone else, so this adds no
            // measurement to the normal settle path.
            for cell in cv.visibleCells {
                Self.forEachMarkdownTextView(in: cell) { $0.consumeDeferredCorrectionIfNeeded() }
            }

            // A cell can short-circuit its hosting measure during a drag even
            // without parking a shrink. Keep its invalidation, but let UIKit
            // coalesce that pass unless there are actual heights to commit.
            #if DEBUG
            // [SettleJitter] Evidence capture (H1): the flush below re-flows
            // frames from corrected heights but restores only the numeric
            // offset — if cells ABOVE the viewport changed height, the same
            // offset now shows different content. Anchor on the top visible
            // cell's screen-relative y before/after to quantify the jump the
            // user actually sees at decel end.
            let anchorIP = needsHeightFlush ? cv.indexPathsForVisibleItems.min() : nil
            let anchorPreY = anchorIP.flatMap { layout.layoutAttributesForItem(at: $0)?.frame.minY }
            #endif

            let savedOffset = cv.contentOffset.y
            isFlushing = true
            layout.applyDeferredHeights()

            layout.suppressContentOffsetAdjustment = true
            layout.invalidateLayout()
            layout.suppressContentOffsetAdjustment = false
            isFlushing = false

            if needsHeightFlush { cv.layoutIfNeeded() }
            // UIKit may resume tail-follow during layout. Recheck the live
            // mode as well as ownership before moving the viewport.
            if needsHeightFlush, scrollMode == .userBrowsing || streamingTopScroll.isHolding {
                if let correctionEpoch, scrollCorrectionGate.isCurrent(correctionEpoch),
                   scrollCorrectionGate.owner == .heightCommit {
                    applyR20ViewportCorrection(anchor: r20CapturedAnchor, in: cv)
                }
            }

            #if DEBUG
            // [SettleJitter] Post-flush: same anchor item, new frame. screenΔ
            // is the on-screen displacement of the content the user is looking
            // at (0 = no visible jitter from the settle flush).
            if let ip = anchorIP, let preY = anchorPreY {
                let postY = layout.layoutAttributesForItem(at: ip)?.frame.minY ?? preY
                let screenDelta = (postY - cv.contentOffset.y) - (preY - savedOffset)
                // [T-ios-scroll-metrics-ring]
                ScrollMetricsRecorder.shared.record(
                    kind: "settle", idx: ip.item, a: screenDelta, b: postY - preY,
                    offset: Double(cv.contentOffset.y),
                    note: String(format: "savedOff=%.0f", savedOffset))
                if abs(screenDelta) > 0.5 {
                    AppLogger(category: "SettleJitter").info("[SettleJitter][settle-shift] anchor=idx\(ip.item) screenΔ=\(String(format: "%+.1f", screenDelta)) frameY \(String(format: "%.0f", preY))→\(String(format: "%.0f", postY)) offset \(String(format: "%.0f", savedOffset))→\(String(format: "%.0f", cv.contentOffset.y))")
                }
            }

            #endif
            vm?.setStreamingUIUpdatesSuspended(false)

            if hasPendingSnapshot {
                let generation = dragGeneration
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.dragGeneration == generation else { return }
                    self.flushPendingSnapshotIfNeeded(caller: "settle")
                }
            }

            #if DEBUG
            lastLoggedOffset = cv.contentOffset.y
            settleJustFinished = true
            // Auto-clear after 500ms
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.settleJustFinished = false
            }
            AppLogger(category: "Settle").debug("[Settle] END offset=\(String(format: "%.1f", cv.contentOffset.y)) contentSize=\(String(format: "%.1f", cv.contentSize.height))")
            #endif
        }

        // MARK: - R19.2 P2: DB-backed up-scroll

        /// U6 viewport snapshot for the single post-height-correction pass.
        /// Uses stable diffable item IDs rather than numeric indices or offsets.
        func captureR20ViewportAnchor(in cv: UICollectionView) -> ScrollViewportAnchorPolicy.Anchor<MessageListItem>? {
            let positions: [ScrollViewportAnchorPolicy.ItemPosition<MessageListItem>] = cv.indexPathsForVisibleItems.compactMap { ip in
                guard let item = dataSource?.itemIdentifier(for: ip),
                      let attrs = cv.layoutAttributesForItem(at: ip) else { return nil }
                return .init(item: item, minY: attrs.frame.minY, height: attrs.frame.height)
            }
            return ScrollViewportAnchorPolicy.capture(
                items: positions,
                viewportMinY: cv.contentOffset.y,
                offsetY: cv.contentOffset.y
            )
        }

        func applyR20ViewportCorrection(anchor: ScrollViewportAnchorPolicy.Anchor<MessageListItem>?, in cv: UICollectionView) {
            guard let anchor else { return }
            // A large height change or prepend can push the whole original
            // viewport off screen. Resolve by stable ID, not new visible paths.
            let positions: [ScrollViewportAnchorPolicy.ItemPosition<MessageListItem>] = anchor.sourceOrder.compactMap { item in
                guard let ip = dataSource?.indexPath(for: item),
                      let attrs = cv.layoutAttributesForItem(at: ip) else { return nil }
                return .init(item: item, minY: attrs.frame.minY, height: attrs.frame.height)
            }
            let minOffset = -cv.adjustedContentInset.top
            let maxOffset = max(minOffset, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
            let correction = ScrollViewportAnchorPolicy.correction(
                after: positions, anchor: anchor,
                minOffsetY: minOffset, maxOffsetY: maxOffset
            )
            if ScrollViewportAnchorPolicy.shouldApply(correction, currentOffsetY: cv.contentOffset.y),
               let correction {
                cv.contentOffset.y = correction.targetOffsetY
            }
        }

        /// Fetch the page ABOVE the rendered window from SQLite and prepend it,
        /// preserving the reader's viewport anchor.
        ///
        /// Concurrency discipline:
        ///   * `displayHistoryPageLoadInFlight` collapses a fast-scroll burst to
        ///     one read;
        ///   * `displayHistoryPageLoadGeneration` is snapshotted before the await
        ///     and re-checked after it, so a session switch / reload during the
        ///     read can never apply a page belonging to the old session;
        ///   * only after BOTH checks does anything mutate the window.
        ///
        /// Falls back to the in-memory planner when the DB cannot resolve a
        /// cursor (e.g. rows still being flushed, or a window created by a path
        /// that never stamped `sourceSortOrder`). The fallback never reads or
        /// trims `vm.messages` — it only widens a slice of the complete array.
        func requestOlderDisplayPageFromDB(scrollView: UIScrollView, vm: AIChatViewModel) {
            guard !displayHistoryPageLoadInFlight else { return }
            let generation = displayHistoryPageLoadGeneration
            let requestedSession = vm.sessionId

            // Resolve the cursor of the oldest rendered row. Prefer the cursor
            // remembered from the previous page; otherwise derive it from the
            // window's first row's source sort order.
            let cursor = displayHistoryOldestCursor
            if cursor == nil {
                let first = displayHistoryOlderPages.last?.first ?? snapshotMessages.first
                if let first, let firstSort = first.sourceSortOrder, let sid = vm.sessionId {
                    let sourceMessageId = first.sourceMessageId
                    displayHistoryPageLoadInFlight = true
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let resolved = await vm.displayCursorForRenderedRow(
                            sortOrder: firstSort, sourceMessageId: sourceMessageId
                        )
                        guard self.displayHistoryPageLoadGeneration == generation else { return }
                        guard self.vm === vm, vm.sessionId == sid else {
                            self.displayHistoryPageLoadInFlight = false
                            return
                        }
                        self.displayHistoryOldestCursor = resolved
                        self.displayHistoryPageLoadInFlight = false
                        if resolved != nil {
                            self.requestOlderDisplayPageFromDB(scrollView: scrollView, vm: vm)
                        } else {
                            self.loadEarlierDisplayPageInMemory(scrollView: scrollView, vm: vm)
                        }
                    }
                    return
                }
            }

            guard let cursor else {
                loadEarlierDisplayPageInMemory(scrollView: scrollView, vm: vm)
                return
            }
            displayHistoryPageLoadInFlight = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await vm.loadOlderDisplayPageFromDB(before: cursor)
                // Identity checks BEFORE any mutation.
                guard self.displayHistoryPageLoadGeneration == generation else { return }
                guard self.vm === vm, requestedSession != nil,
                      vm.sessionId == requestedSession, !vm.isLoadingSession else {
                    self.displayHistoryPageLoadInFlight = false
                    return
                }
                self.displayHistoryPageLoadInFlight = false
                guard let loaded else {
                    // DB cannot serve above this point: either genuinely at the
                    // session start or unresolvable. Try the in-memory path once;
                    // if that yields nothing the list is exhausted.
                    self.loadEarlierDisplayPageInMemory(scrollView: scrollView, vm: vm)
                    return
                }
                guard let oldest = loaded.oldestCursor, oldest != cursor else {
                    self.loadEarlierDisplayPageInMemory(scrollView: scrollView, vm: vm)
                    return
                }
                let page = loaded.messages.filter { !$0.isInternalBridge }
                guard !page.isEmpty else {
                    self.displayHistoryOldestCursor = oldest
                    self.displayHistoryExhausted = !loaded.hasEarlier
                    return
                }
                // A fast drag can travel several screens during the SQLite read.
                // Preserve the position at insertion, not the one at request time.
                let anchor = self.viewportAnchor(scrollView: scrollView)
                let correctionEpoch = self.scrollCorrectionGate.begin(.pagination)
                self.displayHistoryOlderPages.append(page)
                self.displayHistoryOldestCursor = oldest
                self.displayHistoryExhausted = !loaded.hasEarlier
                self.applySnapshot(messages: vm.messages, caller: "displayHistoryOlderPageDB")
                self.restoreViewport(anchor: anchor, scrollView: scrollView, expectedEpoch: correctionEpoch)
            }
        }

        static func historyRowKind(_ message: ChatMessage) -> DisplayHistoryRowKind {
            if message.isCompactedHistory || message.role == .compactDivider { return .compactDivider }
            if message.role == .user { return .userTurn }
            if message.role == .systemInfo { return .systemInfo }
            return .assistant
        }

        /// In-memory fallback: widen `displayHistoryPagePlan` inside the FULL
        /// `vm.messages` array. Used only when no DB cursor can be resolved; it
        /// cannot drop history because it never truncates the array.
        func loadEarlierDisplayPageInMemory(scrollView: UIScrollView, vm: AIChatViewModel) {
            guard let current = displayHistoryPagePlan, current.hasEarlier else {
                displayHistoryExhausted = true
                return
            }
            let rows = displayHistoryRowKinds
            guard rows.count == current.totalRowCount else { return }
            // A failed read after several DB pages is not an instruction to
            // replace them with the first page again. Extend above the oldest
            // persisted ID, keeping every mounted row's original identity.
            var boundary = current.loadedStart
            var transcript: [ChatMessage] = []
            if let oldest = displayHistoryOlderPages.last?.first {
                transcript = vm.messages.filter { !$0.isInternalBridge }
                guard transcript.count == rows.count,
                      let index = transcript.firstIndex(where: { row in
                          row.id == oldest.id || (oldest.sourceMessageId != nil && row.sourceMessageId == oldest.sourceMessageId)
                      }), index < boundary else { return }
                boundary = index
            }
            let base = DisplayHistoryPagePlan(totalRowCount: rows.count, loadedStart: boundary, loadedCount: rows.count - boundary)
            let next = base.loadingEarlier(rows: rows, pageSize: displayHistoryPageSize)
            guard next.loadedStart < boundary else {
                displayHistoryExhausted = true
                return
            }
            let anchor = viewportAnchor(scrollView: scrollView)
            let correctionEpoch = scrollCorrectionGate.begin(.pagination)
            // A cursor for the former boundary must not be reused.
            displayHistoryPageLoadGeneration = UUID()
            displayHistoryOldestCursor = nil
            if displayHistoryOlderPages.isEmpty {
                displayHistoryPagePlan = next
            } else {
                displayHistoryOlderPages.append(Array(transcript[next.loadedStart..<boundary]))
            }
            applySnapshot(messages: vm.messages, caller: "displayHistoryEarlier")
            restoreViewport(anchor: anchor, scrollView: scrollView, expectedEpoch: correctionEpoch)
        }

        /// The first visible item plus its offset from the viewport top. Stable
        /// across a prepend because it names the exact diffable item.
        func viewportAnchor(scrollView: UIScrollView) -> ScrollViewportAnchorPolicy.Anchor<MessageListItem>? {
            guard let cv = viewController?.collectionView, cv === scrollView else { return nil }
            return captureR20ViewportAnchor(in: cv)
        }

        /// Put `anchor` back at the same viewport offset after rows were inserted
        /// above it. Deferred one runloop so layout has placed the new cells.
        func restoreViewport(anchor: ScrollViewportAnchorPolicy.Anchor<MessageListItem>?, scrollView: UIScrollView, expectedEpoch: UInt64) {
            let generation = displayHistoryPageLoadGeneration
            let layoutGeneration = layoutWorkGeneration
            let bindingGeneration = viewModelBindingGeneration
            let cv = viewController?.collectionView
            DispatchQueue.main.async { [weak self, weak cv] in
                guard let self, self.scrollCorrectionGate.isCurrent(expectedEpoch) else { return }
                defer { self.scrollCorrectionGate.finish(expectedEpoch) }
                guard let cv, cv === scrollView, cv === self.viewController?.collectionView,
                      self.displayHistoryPageLoadGeneration == generation,
                      self.layoutWorkGeneration == layoutGeneration,
                      self.viewModelBindingGeneration == bindingGeneration,
                      self.streamingTopScroll.canStreamingFollow,
                      self.scrollMode != .autoScrolling else { return }
                cv.layoutIfNeeded()
                guard self.scrollCorrectionGate.isCurrent(expectedEpoch) else { return }
                self.applyR20ViewportCorrection(anchor: anchor, in: cv)
            }
        }
}
