import Foundation
import UIKit

// R20 streaming display bridge on AIChatViewModel.
//
// The VM remains @MainActor. These methods are internal (not private) so the
// SSE/AgentLoop integration can call them directly, while every asynchronous
// display write still passes through StreamingDisplayCoordinator's four-part
// identity check (vmInstance, runGeneration, messageId, blockId).

@MainActor
extension AIChatViewModel {
    /// Thread-safe display preference snapshot; safe to read from the stream
    /// producer without a MainActor hop on every delta.
    nonisolated var currentStreamingDisplayPreferences: StreamingDisplayPreferences {
        StreamingDisplayPreferenceHub.shared.current
    }

    /// Refresh the preference snapshot immediately (also updated automatically
    /// from UserDefaults change notifications).
    nonisolated func refreshStreamingDisplayPreferences() {
        StreamingDisplayPreferenceHub.shared.refresh()
    }

    /// Identity captured at the start of one user-visible generation. This is
    /// stable across draft -> real session promotion when the caller invokes
    /// `updateStreamingDisplaySessionHandlePreservingRun`.
    var currentDisplayRunToken: DisplayRunToken {
        streamingDisplayCoordinator.currentRunToken(viewModel: self)
    }

    /// Starts a new display run: increments runGeneration and cancels only
    /// prior pure-display tasks/queues. It never cancels Agent tasks or jobs.
    @discardableResult
    func beginStreamingDisplayRun(sessionHandle: SessionHandle? = nil) -> DisplayRunToken {
        streamingDisplayCoordinator.beginRun(sessionHandle: sessionHandle ?? r20SessionHandle)
    }

    /// Invalidates every old display token after stop, clear, delete, history
    /// reload or session switch. Display-only: no Agent/Jobs/Store mutation.
    @discardableResult
    func resetStreamingDisplayState(reason: String, sessionHandle: SessionHandle? = nil) -> DisplayRunToken {
        let token = streamingDisplayCoordinator.resetRun(reason: reason, sessionHandle: sessionHandle ?? r20SessionHandle)
        richTextWarmupCoordinator.cancel(reason: "display reset: \(reason)")
        return token
    }

    /// Keeps the same runGeneration while a draft becomes a formal session.
    func updateStreamingDisplaySessionHandlePreservingRun(_ newHandle: SessionHandle) {
        streamingDisplayCoordinator.updateSessionHandlePreservingRun(newHandle)
    }

    /// Transitional run identity for the remaining index-based legacy paths.
    /// Only valid for synchronous calls already on MainActor in the current
    /// generation. New asynchronous producers pass their captured token.
    func legacyDisplayRunTokenIfAdmitted() -> DisplayRunToken? {
        guard UIApplication.shared.applicationState == .active else { return nil }
        return streamingDisplayCoordinator.currentLegacyRunToken()
    }

    /// Four-part identity gate. The VM instance and run generation are checked
    /// first; the optional canonical session handle is checked synchronously
    /// against R20Core's generation store and the coordinator's current handle.
    func isDisplayTokenCurrent(_ token: DisplayRunToken) -> Bool {
        guard token.vmInstance == String(vmInstanceId),
              token.runGeneration == streamingDisplayCoordinator.runGeneration else { return false }
        // Draft -> formal promotion is the same user-visible run. Detect it
        // centrally, so callers that captured the token before promotion stay
        // valid without an extra producer-side handshake.
        let canonical = r20SessionHandle
        if let active = streamingDisplayCoordinator.activeSessionHandle,
           active != canonical, active.domain == canonical.domain,
           active.id.hasPrefix("draft:"), !canonical.id.hasPrefix("draft:") {
            streamingDisplayCoordinator.updateSessionHandlePreservingRun(canonical)
        }
        guard let handle = token.sessionHandle else {
            // A legacy token carries no session identity. Admit only when the
            // active run still belongs to this VM's current canonical session.
            if let active = streamingDisplayCoordinator.activeSessionHandle {
                return active == r20SessionHandle
            }
            return true
        }
        let store = SessionGenerationStore.shared
        if let active = streamingDisplayCoordinator.activeSessionHandle {
            if handle == active {
                return store.isCurrent(active)
            }
            if let promoted = streamingDisplayCoordinator.promotedFromDraftHandle,
               handle == promoted {
                // Draft -> formal session is one user-visible run. The old
                // draft handle is only accepted while the new canonical handle
                // is still current; any reset/advance of the new handle drops it.
                return store.isCurrent(active)
            }
            return false
        }
        return handle == r20SessionHandle && store.isCurrent(handle)
    }

    /// Locates the exact text block by IDs. Array indices are never accepted
    /// as identity, so insertions, deletions or replacements cannot redirect a
    /// late parse into a different message or block.
    func containsDisplayTextBlock(_ token: DisplayBlockToken) -> Bool {
        guard let message = messages.first(where: { $0.id == token.messageId }),
              let block = message.blocks.first(where: { $0.id == token.blockId }),
              case .text = block.kind else { return false }
        return true
    }

    /// The exact block by IDs (MainActor only).
    func displayTextBlock(for token: DisplayBlockToken) -> AssistantBlock? {
        guard let message = messages.first(where: { $0.id == token.messageId }),
              let block = message.blocks.first(where: { $0.id == token.blockId }),
              case .text = block.kind else { return nil }
        return block
    }

    /// Current-screen work is admitted before background-session parsing.
    func displayParsePriority(for sessionHandle: SessionHandle?) -> StreamingParsePriority {
        if let sid = sessionHandle?.id {
            if ViewModelCache.shared.isOnScreen(sid) { return .visible }
            if sid.hasPrefix("draft:") && helperConfig == nil { return .visible }
        }
        if helperConfig == nil && sessionHandle == nil { return .visible }
        return .background
    }

    /// Pure display is active only while the app is foreground and this VM is
    /// on screen. Off-screen/background agents keep running; only rendering
    /// pauses and retains the newest snapshot.
    nonisolated var isStreamingDisplayActive: Bool {
        // UIApplication state and on-screen session claims are authoritative on
        // iOS. The injected test override exists only under XCTest so isolated
        // policy tests don't depend on the app host's foreground scene.
        if let override = StreamingDisplayTestHooks.activeOverride { return override }
        guard UIApplication.shared.applicationState == .active else { return false }
        if let deadline = r20BurnDeadline, Date() >= deadline { return false }
        if let sid = sessionId, !sid.isEmpty, !ViewModelCache.shared.isOnScreen(sid) {
            return false
        }
        return true
    }

    var isStreamingTopScrollHoldActive: Bool {
        streamingDisplayCoordinator.isScrollFollowSuppressed
    }

    /// Submits a full snapshot for async parse. Returns false only when the
    /// token is stale or the target block no longer exists.
    @discardableResult
    func submitStreamingTextBlockContent(runToken: DisplayRunToken, messageId: UUID, blockId: UUID,
                                         text: String, cacheAttributedString: Bool = false,
                                         requestScroll: Bool = true,
                                         priority: StreamingParsePriority? = nil) -> Bool {
        let token = DisplayBlockToken(run: runToken, messageId: messageId, blockId: blockId)
        return streamingDisplayCoordinator.submit(token: token, text: text,
                                                   cacheAttributedString: cacheAttributedString,
                                                   requestScroll: requestScroll, priority: priority)
    }

    /// Off-main parse completion / resume application. Does NOT invalidate the
    /// token because the coordinator has already promoted any waiting latest.
    @discardableResult
    func applyStreamingTextBlockContentForR20(runToken: DisplayRunToken, messageId: UUID, blockId: UUID,
                                               text: String, parsedMarkdown: MarkdownContent?,
                                               cacheAttributedString shouldCache: Bool,
                                               requestScroll: Bool = false) -> Bool {
        let token = DisplayBlockToken(run: runToken, messageId: messageId, blockId: blockId)
        guard isDisplayTokenCurrent(runToken), let block = displayTextBlock(for: token) else { return false }
        applyR20StreamingContent(block, messageId: messageId, text: text,
                                 parsedMarkdown: parsedMarkdown, shouldCache: shouldCache)
        if requestScroll,
           StreamingScrollPolicy.shouldFollow(requestScroll: true, isNearBottom: isNearBottom,
                                               scrollModeIsAuto: !streamingDisplayCoordinator.isScrollFollowSuppressed) {
            scrollToBottomSignal.send()
        }
        return true
    }

    /// MainActor write shared by token paths. When `parsedMarkdown` is nil the
    /// raw text is still applied immediately, while stale AST/attributed caches
    /// are cleared rather than rebuilt synchronously on MainActor. The parse
    /// worker fills them later for the exact same token/text.
    private func applyR20StreamingContent(_ block: AssistantBlock, messageId: UUID, text: String,
                                          parsedMarkdown: MarkdownContent?,
                                          shouldCache shouldCacheAttributedString: Bool) {
        recordR20StreamingApply(finalFlush: shouldCacheAttributedString)
        let wasEmpty = block.content.isEmpty
        let changed = block.content != text
        if text.isEmpty {
            block.content = ""
            block.cachedMarkdown = nil
            block.cachedAttributedString = nil
            return
        }
        block.content = text
        if let parsedMarkdown {
            if changed { block.cachedAttributedString = nil }
            block.cachedMarkdown = parsedMarkdown
        } else if changed || block.cachedMarkdown == nil {
            // Never keep an AST for an older prefix. A missing AST is rebuilt
            // by the existing view/async worker, not synchronously here.
            block.cachedMarkdown = nil
            block.cachedAttributedString = nil
        }
        if shouldCacheAttributedString {
            if block.cachedMarkdown != nil {
                // Also covers a final flush whose full text was already shown
                // by a drip/batch: it still owns the final attributed cache.
                cacheAttributedString(for: block)
            }
            // If AST is not ready yet, cacheAttributedString is applied when
            // the token's parse worker finishes (finishParse passes final flag).
        }
        if wasEmpty && !text.isEmpty {
            blockContentFilledSignal.send((messageId: messageId, blockId: block.id))
        }
    }

    /// Token-checked immediate write. Use for non-terminal boundaries and any
    /// direct update that is not the authoritative final flush.
    @discardableResult
    func setStreamingTextBlockContent(runToken: DisplayRunToken, messageId: UUID, blockId: UUID,
                                      text: String, parsedMarkdown: MarkdownContent?,
                                      cacheAttributedString shouldCacheAttributedString: Bool,
                                      requestScroll: Bool) -> Bool {
        let token = DisplayBlockToken(run: runToken, messageId: messageId, blockId: blockId)
        guard isDisplayTokenCurrent(runToken), let block = displayTextBlock(for: token) else { return false }
        // Authoritative direct write supersedes older scheduled parse for this
        // exact token only; a late old token cannot clear a new block's job.
        streamingDisplayCoordinator.invalidate(token: token)
        if streamingUIUpdatesSuspended || transitionSuspended {
            streamingDisplayCoordinator.enqueueDeferred(
                token: token,
                text: text,
                parsedMarkdown: parsedMarkdown,
                cacheAttributedString: shouldCacheAttributedString,
                requestScroll: requestScroll
            )
            return true
        }
        applyR20StreamingContent(block, messageId: messageId, text: text,
                                 parsedMarkdown: parsedMarkdown,
                                 shouldCache: shouldCacheAttributedString)
        if StreamingScrollPolicy.shouldFollow(
            requestScroll: requestScroll,
            isNearBottom: isNearBottom,
            scrollModeIsAuto: !streamingDisplayCoordinator.isScrollFollowSuppressed
        ) {
            scrollToBottomSignal.send()
        }
        if shouldCacheAttributedString && block.cachedMarkdown == nil && parsedMarkdown == nil {
            // AST was cleared above; let the single-flight worker rebuild it
            // and populate the final attributed cache without blocking main.
            _ = streamingDisplayCoordinator.submit(
                token: token, text: text, cacheAttributedString: true,
                requestScroll: requestScroll,
                priority: displayParsePriority(for: runToken.sessionHandle)
            )
        }
        return true
    }

    /// Terminal/tool-boundary authoritative full-text commit. The complete
    /// original text is written to the block immediately (never truncated or
    /// dropped while scrolling/backgrounded). Only the expensive attributed
    /// cache/parse is deferred until resume when UI is suspended. A final cache
    /// request is unioned in the ordered deferred queue and survives earlier or
    /// later non-final updates.
    @discardableResult
    func commitStreamingDisplayFinal(runToken: DisplayRunToken, messageId: UUID, blockId: UUID,
                                     text: String, parsedMarkdown: MarkdownContent?,
                                     cacheAttributedString shouldCacheAttributedString: Bool = true,
                                     requestScroll: Bool = false) -> Bool {
        let token = DisplayBlockToken(run: runToken, messageId: messageId, blockId: blockId)
        guard isDisplayTokenCurrent(runToken), let block = displayTextBlock(for: token) else { return false }
        streamingDisplayCoordinator.invalidate(token: token)
        let paused = streamingUIUpdatesSuspended || transitionSuspended
        if paused {
            // Raw authoritative content is cheap and must be visible to
            // persistence/title generation immediately. Cache/parse is deferred.
            applyR20StreamingContent(block, messageId: messageId, text: text,
                                     parsedMarkdown: parsedMarkdown, shouldCache: false)
            streamingDisplayCoordinator.enqueueDeferred(
                token: token, text: text, parsedMarkdown: parsedMarkdown,
                cacheAttributedString: shouldCacheAttributedString,
                requestScroll: requestScroll
            )
            return true
        }
        if let parsedMarkdown {
            applyR20StreamingContent(block, messageId: messageId, text: text,
                                     parsedMarkdown: parsedMarkdown,
                                     shouldCache: shouldCacheAttributedString)
            if StreamingScrollPolicy.shouldFollow(
                requestScroll: requestScroll, isNearBottom: isNearBottom,
                scrollModeIsAuto: !streamingDisplayCoordinator.isScrollFollowSuppressed
            ) {
                scrollToBottomSignal.send()
            }
        } else {
            // Full raw text now; single-flight off-main parse fills AST/cache.
            applyR20StreamingContent(block, messageId: messageId, text: text,
                                     parsedMarkdown: nil, shouldCache: false)
            _ = streamingDisplayCoordinator.submit(
                token: token, text: text,
                cacheAttributedString: shouldCacheAttributedString,
                requestScroll: requestScroll,
                priority: displayParsePriority(for: runToken.sessionHandle)
            )
        }
        return true
    }

    // MARK: Smooth reveal

    /// Starts the R20 paced reveal. The task sleeps for the tick interval only
    /// while there is backlog; when caught up it awaits new input/finish/cancel
    /// on `drip.updates` (no 45 ms idle wakeups). Off-screen/background pauses
    /// reveal while preserving target/cursor. Caller must call `finish()` on
    /// stream end; terminal `commitStreamingDisplayFinal` remains authoritative.
    func startR20SmoothTextDrip(_ drip: R20SmoothTextDrip, token: DisplayBlockToken,
                                requestScroll: Bool = true) -> Task<Void, Never> {
        streamingDisplayCoordinator.registerSmoothDrip(drip)
        return Task { @MainActor [weak self, weak drip] in
            guard let self, let drip else { return }
            var iterator = drip.updates.makeAsyncIterator()
            defer { self.streamingDisplayCoordinator.unregisterSmoothDrip(drip) }
            while !Task.isCancelled {
        let state = drip.read()
                if state.cancelled { return }
                let backlog = state.target.count - state.shownCharacters
                if state.finished && backlog <= 0 { return }
                if state.suspended || backlog <= 0 {
                    // AsyncStream wakes on yield from update/finish/cancel and
                    // also returns nil when this Task is cancelled. No polling.
                    _ = await iterator.next()
                    if Task.isCancelled { return }
                    continue
                }
                guard let snapshot = drip.advanceForTick() else { continue }
                let after = drip.read()
                if after.cancelled { return }
                if !after.suspended {
                    guard self.isDisplayTokenCurrent(token.run),
                          self.containsDisplayTextBlock(token) else { return }
                    _ = self.streamingDisplayCoordinator.submit(
                        token: token, text: snapshot,
                        cacheAttributedString: false,
                        requestScroll: requestScroll,
                        priority: self.displayParsePriority(for: token.run.sessionHandle)
                    )
                }
                if after.shownCharacters < after.target.count {
                    let ms = max(1, Int(StreamingDisplayPreferenceHub.shared.current.smoothTickMillis))
                    try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
                }
            }
        }
    }
}
