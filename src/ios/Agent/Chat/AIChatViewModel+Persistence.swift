import Foundation

private let logger = AppLogger(category: "AIChatVM")

/// R19.5 P2: projection of the latest compact marker onto the bounded display
/// window. `anchorSortOrder` is the persisted raw `sort_order` of the marker's
/// anchor row (nil when it cannot be resolved yet — orphaned anchor before the
/// full-load heal). `dividerAfterAnchor` is true for v2 / compactAll markers
/// (divider sits AFTER the anchor's UI row) and false for legacy compactBefore
/// markers (divider sits BEFORE the boundary row).
private struct CompactWindowProjection: Equatable {
    let anchorSortOrder: Int?
    let dividerAfterAnchor: Bool
    /// R19.6 P2: persisted message id of the marker's anchor. Preferred over
    /// a sort-order range when finding the UI row, so ties never misplace the
    /// divider.
    var anchorMessageId: String? = nil
}

/// R19.5 P2: the bounded first-screen page read by Phase A, kept in memory so
/// the lazy full load can finish the display window (history anchors, marker
/// heal / re-projection) without a second paginated read or a full display build.
private struct BoundedDisplayWindowState {
    let rawMessages: [RawMessage]
    let displayDrafts: [ChatMessageDraft?]
    let pageStartsAtSessionStart: Bool
    let firstSortOrder: Int
    /// Latest compact marker at first-screen time (nil = no marker).
    let marker: CompactMarker?
    /// Projection applied to `committedUI` (nil when there is no marker).
    var markerProjection: CompactWindowProjection?
    /// The bounded `ChatMessage` window Phase A committed, when the gate
    /// accepted it. The lazy full load reuses these objects (stable item ids).
    var committedUI: [ChatMessage]?
    /// R19.6 P2: complete persisted row count and the page's mid-turn flag
    /// (a single turn longer than the alignment ceiling). Never derived from
    /// the loaded window size.
    var totalPersistedRowCount: Int = 0
    var pageStartsMidTurn: Bool = false

    init(
        rawMessages: [RawMessage],
        displayDrafts: [ChatMessageDraft?],
        pageStartsAtSessionStart: Bool,
        firstSortOrder: Int,
        marker: CompactMarker?,
        markerProjection: CompactWindowProjection?,
        committedUI: [ChatMessage]? = nil,
        totalPersistedRowCount: Int = 0,
        pageStartsMidTurn: Bool = false
    ) {
        self.rawMessages = rawMessages
        self.displayDrafts = displayDrafts
        self.pageStartsAtSessionStart = pageStartsAtSessionStart
        self.firstSortOrder = firstSortOrder
        self.marker = marker
        self.markerProjection = markerProjection
        self.committedUI = committedUI
        self.totalPersistedRowCount = totalPersistedRowCount
        self.pageStartsMidTurn = pageStartsMidTurn
    }
}

/// R19.5 P2: per-VM lazy full-model-history state (MainActor only). Holds the
/// single-flight load task, the loaded flag and the bounded window state; the
/// deferred action queue survives a loadSession reset for the same session so
/// a tap during Phase A is replayed once the complete history is committed.
@MainActor
private final class LazyModelHistoryRegistry {
    static let shared = LazyModelHistoryRegistry()

    final class State {
        weak var vm: AIChatViewModel?
        let sessionId: String
        let generation: UInt64
        var loaded: Bool = false
        var loadTask: Task<Bool, Never>?
        var window: BoundedDisplayWindowState?

        init(vm: AIChatViewModel, sessionId: String, generation: UInt64, window: BoundedDisplayWindowState?) {
            self.vm = vm
            self.sessionId = sessionId
            self.generation = generation
            self.window = window
        }
    }

    private struct Pending {
        weak var vm: AIChatViewModel?
        let sessionId: String
        var composerSendPending: Bool = false
        var programmaticPending: Int = 0
        var actions: [(Bool) -> Void] = []
    }

    private var states: [ObjectIdentifier: State] = [:]
    private var pending: [ObjectIdentifier: Pending] = [:]

    func state(for vm: AIChatViewModel) -> State? {
        guard let state = states[ObjectIdentifier(vm)], state.vm === vm else { return nil }
        return state
    }

    func isLoaded(for vm: AIChatViewModel, sessionId: String, generation: UInt64) -> Bool {
        guard let state = state(for: vm) else { return false }
        return state.sessionId == sessionId && state.generation == generation && state.loaded
    }

    /// Installs a fresh lazy state for a new loadSession generation. Pending
    /// deferred actions are kept only when they belong to the same session.
    func reset(for vm: AIChatViewModel, sessionId: String, generation: UInt64, window: BoundedDisplayWindowState?) {
        let oid = ObjectIdentifier(vm)
        if let p = pending[oid], p.sessionId != sessionId {
            pending.removeValue(forKey: oid)
        }
        states[oid] = State(vm: vm, sessionId: sessionId, generation: generation, window: window)
    }

    /// Queues a replay action for after the complete history is committed.
    /// Returns false only for a duplicate composer send while one is pending.
    func addDeferred(
        for vm: AIChatViewModel,
        sessionId: String,
        composerSend: Bool,
        programmatic: Bool = false,
        action: @escaping (Bool) -> Void
    ) -> Bool {
        let oid = ObjectIdentifier(vm)
        if var p = pending[oid], p.vm === vm, p.sessionId == sessionId {
            if composerSend, p.composerSendPending { return false }
            if composerSend { p.composerSendPending = true }
            if programmatic { p.programmaticPending += 1 }
            p.actions.append(action)
            pending[oid] = p
        } else {
            var p = Pending(vm: vm, sessionId: sessionId)
            p.composerSendPending = composerSend
            p.programmaticPending = programmatic ? 1 : 0
            p.actions = [action]
            pending[oid] = p
        }
        return true
    }

    /// True while a programmatic prompt is queued behind the lazy full-history
    /// load (used by `awaitProgrammaticTurn` so it cannot mistake the pre-start
    /// idle state for a finished turn).
    func hasPendingProgrammatic(for vm: AIChatViewModel, sessionId: String?) -> Bool {
        guard let sessionId, let p = pending[ObjectIdentifier(vm)], p.vm === vm, p.sessionId == sessionId else { return false }
        return p.programmaticPending > 0
    }

    /// Drains pending replays (MainActor). Called on the success fast path and
    /// at the end of every load attempt with its outcome so a failed composer
    /// send can restore the draft.
    func drainPending(for vm: AIChatViewModel, sessionId: String, ok: Bool) {
        let oid = ObjectIdentifier(vm)
        guard let p = pending[oid], p.vm === vm, p.sessionId == sessionId else { return }
        pending.removeValue(forKey: oid)
        for action in p.actions { action(ok) }
    }

    /// Ends one load attempt: only the generation that is still current may
    /// mutate the state; stale attempts leave it alone.
    func finish(for vm: AIChatViewModel, sessionId: String, generation: UInt64, ok: Bool) {
        guard let state = state(for: vm),
              state.sessionId == sessionId,
              state.generation == generation else { return }
        state.loadTask = nil
        state.loaded = ok
        if ok {
            // The committed window lives in vm.messages now; the page raw rows
            // and drafts kept only for the lazy commit can be released.
            state.window = nil
        }
        drainPending(for: vm, sessionId: sessionId, ok: ok)
    }

    /// clearChat: drops any in-flight attempt and marks the session loaded with
    /// an EMPTY history so the next send starts from a clean transcript.
    func resetCleared(for vm: AIChatViewModel, sessionId: String, generation: UInt64) {
        let oid = ObjectIdentifier(vm)
        let state = State(vm: vm, sessionId: sessionId, generation: generation, window: nil)
        state.loaded = true
        states[oid] = state
        pending.removeValue(forKey: oid)
    }

    func clear(for vm: AIChatViewModel) {
        let oid = ObjectIdentifier(vm)
        states.removeValue(forKey: oid)
        pending.removeValue(forKey: oid)
    }
}

// MARK: - Session Persistence

extension AIChatViewModel {

    /// [T-ios-longsession-coldload #278] How many trailing assistant messages
    /// Phase 2b pre-renders during a cold session load.
    ///
    /// Sized against a SECOND cost, not just cold-load time. A block without a
    /// `cachedAttributedString` is laid out from the coarse char-count estimate
    /// (`estimateTextBlockHeight`, documented ±13–52pt off) and corrected to its
    /// real TextKit height when it is first measured. During a drag or glide
    /// `MessageListLayout.invalidationContext` deliberately applies NO
    /// `contentOffsetAdjustment` (it would break momentum), so that correction
    /// shifts visible content — the "settle jitter" of
    /// [T-ios-scroll-decel-height-drift]. At ~3 blocks per screen and the
    /// typical ±30pt error that is ~90pt, roughly four lines jumping under the
    /// finger.
    ///
    /// 80 ≈ 27 screenfuls of scroll-back before a reader can reach un-pre-rendered
    /// history, while still costing ~3.4× less than the old render-everything
    /// behaviour on the 547-message session from #278. Past the tail the
    /// exposure is bounded anyway: it is FIRST-PASS only, because
    /// [T-ios-scroll-decel-height-drift] memoises each block's real height by
    /// content key and re-seeds precalc from it on every later re-entry.
    ///
    /// Deliberately NOT solved by prewarming ahead of the scroll: UIKit's own
    /// cell prefetch is disabled here on purpose (`isPrefetchingEnabled = false`,
    /// CollectionViewMessageListV3) because pre-sizing off-screen cells cost
    /// ~44ms each and produced the 2–3 frame stutter users perceive right before
    /// a big cell scrolls in. Re-adding that work under another name would trade
    /// this jitter for the stutter that was already removed.
    ///
    /// A session with this many assistant messages or fewer behaves EXACTLY as
    /// before — the tail is the whole list, so the loop body is unchanged. Only
    /// genuinely long sessions take the new path.
    static let coldLoadPrecacheTailMessages = 80

    /// T-baseline-hash-drift: shared hasher used by reloadMessagesFromDB's
    /// reorder detector AND by send/drain paths that refresh the baseline
    /// without going through reloadMessagesFromDB. Without one shared
    /// implementation, the two writers can disagree and the reorder
    /// detector trips on every iCloud fetch after a send.
    static func computeOrderHash(of messages: [RawMessage]) -> Int {
        var hasher = Hasher()
        for m in messages {
            hasher.combine(m.id)
            hasher.combine(m.sortOrder)
        }
        return hasher.finalize()
    }

    /// Re-read the reload baselines (max sort_order, row count, order hash)
    /// from the store after this view model has written its own rows, so the
    /// next reloadMessagesFromDB does not mistake them for another writer's.
    /// The send / queue-drain epilogues do the same inline.
    func refreshDbBaselineFromStore() async {
        guard let sid = sessionId else { return }
        if r20Domain == .ephemeral { return }
        let dbMessages = await ChatStore.shared.loadMessages(sessionId: sid)
        lastKnownDbSortOrder = dbMessages.last?.sortOrder ?? lastKnownDbSortOrder
        lastKnownDbCount = dbMessages.count
        lastKnownDbOrderHash = Self.computeOrderHash(of: dbMessages)
    }

    func reloadMessagesFromDB(reason: String = "unspecified") async {
        guard let sessionId else {
            logger.info("[ReloadTrace] skip reason=\(reason) sid=nil")
            return
        }
        // Private rows never participate in ordinary iCloud refresh. A cache
        // hit keeps its live presentation; an incomplete one retries locally.
        if r20Domain == .ephemeral || r20HasUnleasedPrivateRoot {
            if !isModelHistoryLoaded || !hasCompletedInitialLoad { await loadSession() }
            return
        }
        // [T-ios-cancel-reload-overwrite] If we skip because the loop is busy,
        // RE-ARM the deferred flag so the reload isn't lost. This matters for the
        // resume() path: tapping Resume sets canResume=false (whose didSet drains
        // pendingSyncReloadOnIdle and dispatches a reload) and then synchronously
        // sets isProcessing=true; by the time the dispatched reload runs, this
        // guard would skip it — and without re-arming, the deferred iCloud-sync
        // reload would be stranded forever. The next isProcessing→false drain
        // (line ~198) replays it. Mirrors the post-await guard below.
        guard !isProcessing, !isCompacting, !isTruncatingForRetry else {
            self.pendingSyncReloadOnIdle = true
            logger.info("[ReloadTrace] skip+rearm reason=\(reason) sid=\(sessionId.prefix(8)) isProcessing=\(self.isProcessing) isCompacting=\(self.isCompacting) isTruncatingForRetry=\(self.isTruncatingForRetry)")
            return
        }
        // [T-ios-defer-icloud-sync-after-stop] During the post-stop grace window
        // (60s after the loop stops, or until the user leaves / backgrounds),
        // hold the pull-driven reload too. Re-arm so the hold release replays it.
        // Manual/explicit reloads (force-pull, session open) pass through —
        // they're user intent, not background sync, and use distinct reasons.
        if isSyncHeld, reason == "cloudSyncDidFetchChanges" || reason == "deferredSyncReloadOnIdle" {
            self.pendingSyncReloadOnIdle = true
            logger.info("[ReloadTrace] HOLD reason=\(reason) sid=\(sessionId.prefix(8)) — post-stop sync hold active; reload deferred until release")
            return
        }
        // [T-ios-cancel-reload-overwrite] A reload rebuilds `messages` wholesale
        // from the DB. Right after a Stop, handleUserCancelledCleanup has just
        // preserved the candidate's blocks IN MEMORY — including a cancelled
        // streaming tool block that was never persisted (committedBlockCount <
        // blocks.count). If a deferred iCloud-sync reload fires here (cancel sets
        // isProcessing=false, which drains pendingSyncReloadOnIdle), it overwrites
        // that in-memory candidate with the DB's shorter version and the kept
        // content vanishes from screen (field repro 2026-05-31 18:56, the
        // "read two iOS worker session screens" tool bubble). When the session holds
        // unpersisted interrupted content (canResume && a candidate whose
        // blocks exceed committedBlockCount), defer this reload; the next safe
        // idle (after Resume / normal completion persists everything) replays it.
        if canResume,
           let candidate = messages.last(where: { $0.role == .assistant }),
           candidate.blocks.count > committedBlockCount {
            pendingSyncReloadOnIdle = true
            logger.info("[ReloadTrace] DEFER reason=\(reason) sid=\(sessionId.prefix(8)) — canResume with unpersisted candidate (blocks=\(candidate.blocks.count) > committed=\(self.committedBlockCount)); not overwriting in-memory interrupted content")
            return
        }
        if r20Domain == .ephemeral {
            await loadSession()
            return
        }
        let fingerprint = await ChatStore.shared.sessionMessageFingerprint(
            sessionId: sessionId, deviceId: remoteDeviceId
        ) ?? SessionMessageFingerprint.empty
        // [T-stream-empty-banner-trace race fix] Re-check after the
        // `await` suspension: a `send()` invocation
        // queued just behind us on the main thread can have flipped
        // `isProcessing` to true and appended a placeholder assistant
        // message while we were waiting on disk I/O. If we proceed
        // here and trigger `loadSession()` below, that placeholder
        // gets wiped by the wholesale `messages = loadedUIMessages`
        // reassignment — the symptom is the user seeing their just-
        // sent message bubble + a top error banner with no assistant
        // bubble (because the catch path can't find a trailing
        // assistant to attach the error to, so it falls back to
        // `vm.errorMessage`). Punt to the idle-drain path which will
        // pick this up after `isProcessing` returns to false.
        //
        // R18 P1: the same post-await check also covers the session switch,
        // compaction and retry-truncation windows, and the fingerprint is
        // re-read so a write that landed during the suspension is not lost.
        var checkpoint = SessionRefreshGate.AwaitCheckpoint(
            sessionId: sessionId,
            fingerprint: fingerprint,
            isProcessing: isProcessing,
            isCompacting: isCompacting,
            isTruncatingForRetry: isTruncatingForRetry
        )
        if isProcessing || isCompacting || isTruncatingForRetry {
            self.pendingSyncReloadOnIdle = true
            logger.info("[ReloadTrace] DEFER-AFTER-AWAIT reason=\(reason) sid=\(sessionId.prefix(8)) isProcessing=\(self.isProcessing) isCompacting=\(self.isCompacting) isTruncating=\(self.isTruncatingForRetry) — race detected after fingerprint await, will reload on idle")
            return
        }
        // Remote-device sessions read `remote_messages`, which this build does
        // not revision-track; the gate always reloads them, matching the old
        // probe-and-load behaviour for that path. Everything local is decided by
        // the body-free fingerprint: no change ⇒ zero decode batches, change ⇒
        // exactly one (the loadSession below).
        let decision = SessionRefreshGate.decide(
            known: lastKnownMessageFingerprint,
            current: fingerprint,
            isRemoteSession: remoteDeviceId != nil
        )
        if decision.shouldReload {
            // Re-check after the (synchronous-to-us) decision so a session swap
            // that happened while we were awaiting cannot apply the old result.
            guard SessionRefreshGate.isStillCurrent(checkpoint, sessionId: sessionId, fingerprint: fingerprint) else {
                self.pendingSyncReloadOnIdle = true
                logger.info("[ReloadTrace] ABANDON-AFTER-AWAIT reason=\(reason) sid=\(sessionId.prefix(8)) checkpointSid=\(checkpoint.sessionId?.prefix(8) ?? "nil") revNow=\(fingerprint.revision) revAwait=\(checkpoint.fingerprint.revision)")
                return
            }
            logger.info("[ReloadTrace] LOAD reason=\(reason) branch=\(decision.reason.rawValue) sid=\(sessionId.prefix(8)) fp=[\(fingerprint.debugSummary)] uiMsgs=\(self.messages.count)")
            lastKnownDbSortOrder = max(fingerprint.maxSortOrder, 0)
            lastKnownDbCount = fingerprint.messageCount
            await loadSession()
        } else {
            logger.info("[ReloadTrace] SKIP-LOAD reason=\(reason) branch=\(decision.reason.rawValue) sid=\(sessionId.prefix(8)) fp=[\(fingerprint.debugSummary)]")
            // Update baseline without reloading
            lastKnownDbSortOrder = max(lastKnownDbSortOrder, max(fingerprint.maxSortOrder, 0))
            lastKnownDbCount = fingerprint.messageCount
            lastKnownMessageFingerprint = fingerprint
            // [T-ios-paused-badge-desync] SKIP-LOAD skips loadSession(), which
            // is the only place that evaluates the interrupted-loop tail and
            // sets canResume. If reconcileInterruptedSessions (foreground
            // reconcile) set a .paused badge while this cached VM's canResume
            // is still false, the detail page shows no "Interrupted" banner
            // even though the list shows ⏸. Re-run the lightweight check here.
            // R19.6 P2: read the canonical persisted tail row directly instead
            // of depending on the loaded model-history window.
            await recheckCanResumeFromPersistedTail(sessionId: sessionId)
        }
        _ = checkpoint
    }

    /// [T-sessionload-debug-alloc] The `[BlocksLost] RAW-MERGE` descriptor,
    /// built only when a Debug build actually records it.
    ///
    /// Split out of the Phase2a loop purely so the expensive part can live
    /// inside `logger.debug`'s `@autoclosure`: the loop's `#if DEBUG` applied to
    /// the LOG line but the descriptor arrays above it were built on every row
    /// in every build. Output is byte-for-byte what the inline version printed.
    static func rawMergeDebugLine(raw: RawMessage, continuation: ChatMessage) -> String {
        let textParts = raw.parts.compactMap { if case .text(let s) = $0 { return s }; return nil }
        let textBlockSummary = continuation.blocks.enumerated().compactMap { (i, b) -> String? in
            guard b.kind == .text else { return nil }
            return "len=\(b.content.count)"
        }.joined(separator: ",")
        return "[BlocksLost] RAW-MERGE so=\(raw.sortOrder) id=\(raw.id.prefix(8)) partsCount=\(raw.parts.count) textParts=\(textParts.count) rawTextLens=[\(textParts.map { "\($0.count)" }.joined(separator: ","))] blocks=\(continuation.blocks.count) textBlocks=[\(textBlockSummary)]"
    }

    /// For UI, we merge consecutive assistant + tool-result turns into a single ChatMessage,
    /// matching how they appeared during the live session.
    func loadSession(privateStore: R20EphemeralStore = .shared) async {
        // [T-offload-scan-cache] Verdicts belong to the session they were taken
        // from; drop them rather than leave a different chat's entries to age out.
        offloadScanCache.removeAll()
        sessionCompactionCount = 0
        guard let sessionId else { return }
        if r20Domain == .ephemeral || r20HasUnleasedPrivateRoot ||
            R20PrivateRootLocator.hasRoot(id: sessionId, baseURL: privateStore.baseURL) {
            // A reopened private UUID is never a normal conversation. Try the
            // lease-backed loader; if it cannot open, stay closed rather than
            // reading ordinary rows for the same UUID.
            guard !isLoadingSession, !isProcessing, !r20IsSending else { return }
            if r20Domain == .ephemeral, isModelHistoryLoaded, !messages.isEmpty { return }
            let bindingGeneration = sessionGeneration
            if await r20RecoverAndLoadPrivateSession(privateStore: privateStore) { return }
            guard !Task.isCancelled, self.sessionId == sessionId, sessionGeneration == bindingGeneration,
                  !isProcessing, !r20IsSending else { return }
            hasCompletedInitialLoad = true
            r20PolicyNotice = AppLocalized("This private conversation could not be reopened. It may have expired or its private storage is unavailable. Nothing was loaded from ordinary storage.")
            return
        }
        let loadStart = CFAbsoluteTimeGetCurrent()

        let sinceAppear = (CFAbsoluteTimeGetCurrent() - Self.onAppearTimestamp) * 1000
        logger.info("[SessionLoad] loadSession START T+\(String(format: "%.0f", sinceAppear))ms session=\(sessionId) msgs=\(self.messages.count)")

        // [T-ios-scroll-suspend-leak] This vm may be re-entered via a cached VM
        // (ViewModelCache HIT) that still carries `messages` from a prior view of
        // this session. Annotate that state — a HIT with a non-empty `messages`
        // is exactly the reload path where a stale scroll-suspend would freeze the
        // UI on the pre-switch snapshot.
        let cacheState = self.messages.isEmpty ? "MISS/empty" : "HIT(msgs=\(self.messages.count))"
        logger.info("[SessionLoad] ViewModelCache \(cacheState) sid=\(sessionId.prefix(8)) suspended=\(self.streamingUIUpdatesSuspended)")

        // [T-ios-scroll-suspend-leak] Clear any scroll-induced suspend that leaked
        // from a previous view of this (or another) session. `scrollViewWillBeginDragging`
        // sets streamingUIUpdatesSuspended=true; if the user switches away or
        // backgrounds before scroll deceleration settles, `scrollViewDidEndDecelerating`
        // never fires (the collection view left the window), `setSuspendedForTransition`
        // only touches the outgoing vm, and `resumeAllStreamingUI` only runs on
        // foreground return — so the flag stays true and the Coordinator's pending
        // snapshot can never flush. Re-entering the session (this path) is the
        // guaranteed chokepoint: clear it here so the UI re-shows with fresh content.
        if streamingUIUpdatesSuspended {
            logger.warning("[SessionLoad] ⚠️ re-enter with stale streamingUIUpdatesSuspended=true — clearing to unblock pending snapshot")
            setStreamingUIUpdatesSuspended(false)
        }
        // [ReloadTrace] Caller stack at the spinner-on moment. UIKit
        // backtrace on device is unsymbolicated but the offsets are
        // enough to disambiguate whether the spinner came from a sync
        // inbound, AIChatView.onAppear, force-pull, or some unrelated
        // SwiftUI body re-evaluation.
        let stack = Thread.callStackSymbols.prefix(10).joined(separator: " | ")
        logger.info("[ReloadTrace] loadSession() → spinner ON sid=\(sessionId.prefix(8)) callerStack=\(stack)")

        // [T-minisurl-wrong-active-session] Deliberately NOT setting
        // Self.activeSessionId here: loadSession also runs for sessions the
        // user is NOT looking at (debug RPC, sync-triggered reloads, share
        // flows). The global means "session whose chat UI is frontmost" and is
        // written only by AIChatView (onAppear + sessionId onChange) — a
        // background write here made every relative minis:// resolution (tap
        // preview, bubble thumbnails, edit-box images) land in the wrong
        // session's directory ("无法找到" / broken previews).
        // [T-ios-session-unread-badge] Opening the session reads its new message,
        // so clear the transient red "unread" dot. Only `.unread` is removed; the
        // `.paused` entry (a different concern) is left to its canResume-driven
        // lifecycle below.
        SessionBadgeStore.shared.remove(.unread, for: sessionId)
        // [T-session-paused-badge-active-false-positive] No clear-on-open here:
        // merely opening an interrupted session doesn't resolve it. The PAUSED
        // badge is driven by `canResume` (AIChatViewModel's canResume didSet) —
        // the interrupted-loop detection later in this method sets canResume,
        // which raises/keeps the badge; resolving (Resume / new turn) clears it.
        isLoadingSession = true
        defer {
            isLoadingSession = false
            hasCompletedInitialLoad = true
        }

        // Loop detector state is per-runtime; reload of a session clears it.
        toolLoopDetector.reset()

        let memoryOwner = r20SessionHandle
        await loadOrdinaryMemoryPreference(for: memoryOwner)
        guard self.sessionId == sessionId, memoryOwner == r20SessionHandle else { return }

        // Clear stale compact/pending state from previous lifecycle
        skipCompactCheck = false
        if isCompacting {
            compactTask?.cancel()
            compactTask = nil
            isCompacting = false
        }
        if showCompactBeforeSendPrompt {
            showCompactBeforeSendPrompt = false
            pendingSendText = nil
            pendingSendAttachments = []
            pendingSendIsFromComposer = false
        }

        // [T-ios-token-usage-reload-per-iteration] Zero the session token
        // accumulators BEFORE any early return below, so switching this vm from
        // a non-empty session to an empty one doesn't leave the old session's
        // totals stranded in the sheet. The complete sums are rebuilt lazily by
        // `ensureModelHistoryLoaded()` from every persisted assistant row.
        sessionInputTokens = 0
        sessionOutputTokens = 0
        sessionCacheReadTokens = 0
        sessionCacheWriteTokens = 0
        sessionCompactionCount = 0
        // Reset the per-turn clock, then restore last valid display samples.
        resetFirstTokenLatency()
        restoreLatestSessionOutput(sessionId: sessionId)

        // R19.5 P2 (lazy model history): loadSession's ONLY job is the bounded
        // first screen + light state. It NEVER calls loadMessages / decodes the
        // whole session / builds agentHistory before returning.
        //
        //   Phase A (awaited, bounded): ONE turn-aligned SQL tail page
        //   (`loadDisplayTailPage`, real LIMIT) -> display-only off-main drafts
        //   for that page -> gated bounded `messages` commit, with the compact
        //   marker projected from a single indexed cursor lookup (never a full
        //   decode).
        //   Phase B (background, on demand): `ensureModelHistoryLoaded()`
        //   decodes the COMPLETE raw array off the first-screen path and commits
        //   agentHistory / full snapshots / token sums / marker / context stats
        //   atomically. Every model-history consumer awaits it (or defers its
        //   own entry point until it finishes).
        //
        // A compact marker no longer forces a full decode before the first
        // screen: its anchor sortOrder is read by id and mapped onto the loaded
        // window; an orphaned marker is healed during the full load and the
        // window is re-projected then.
        let displayGeneration = DisplayHistoryLoadTracker.shared.begin(for: self)
        // R19.5 P2: from this moment the previous generation's loaded model
        // history is no longer "current": consumers must defer / await ensure
        // until this load's bounded preview and lazy state are installed. Any
        // deferred actions for the SAME session are kept by the registry.
        LazyModelHistoryRegistry.shared.reset(for: self, sessionId: sessionId, generation: displayGeneration, window: nil)
        let showThinking = ProviderConfigStore.shared.inferenceConfig(for: sessionId)?.thinkingLevel.isEnabled ?? false
        let mediaBaseURL = ChatStore.shared.minisBaseURL
        let resolver = await ChatStore.shared.mediaFileURLResolver()

        // R19.6 P2: read-only remote-device sessions use the SAME bounded
        // first-screen path: ONE keyset tail page of `remote_messages` (real
        // SQL LIMIT), display-only drafts, gated preview commit. They NEVER
        // call the full `loadRemoteMessages` synchronously here; the complete
        // model transcript is an on-demand `ensureModelHistoryLoaded()` read
        // in bounded segments (`loadAllRemoteMessagesSegmented`).
        let remoteId = remoteDeviceId

        let previewStart = CFAbsoluteTimeGetCurrent()
        let previewFingerprint = await ChatStore.shared.sessionMessageFingerprint(
            sessionId: sessionId, deviceId: remoteId
        )
        var boundedWindow: BoundedDisplayWindowState?
        if previewFingerprint != nil {
            boundedWindow = await prepareBoundedDisplayPreviewIfStillCurrent(
                sessionId: sessionId,
                generation: displayGeneration,
                loadedFingerprint: previewFingerprint,
                showThinking: showThinking,
                mediaBaseURL: mediaBaseURL,
                resolver: resolver,
                deviceId: remoteId
            )
        }
        let previewElapsed = (CFAbsoluteTimeGetCurrent() - previewStart) * 1000
        // A newer load (or clearChat, which bumps the generation) took over
        // while the bounded page was being prepared: it owns the lazy state and
        // the VM's session — this older call must not overwrite anything.
        guard self.sessionId == sessionId,
              DisplayHistoryLoadTracker.shared.current(for: self) == displayGeneration else { return }
        // Light, body-free baselines: enough for the refresh gate to notice a
        // write while the complete history is still loading. The order hash is
        // only known after the full read and is set by ensure before any send /
        // drain epilogue can compare it.
        lastKnownMessageFingerprint = previewFingerprint
        lastKnownDbSortOrder = boundedWindow?.rawMessages.last?.sortOrder ?? 0
        lastKnownDbCount = previewFingerprint?.messageCount ?? 0
        lastKnownDbOrderHash = 0
        cachedLatestMarker = boundedWindow?.marker
        sessionCompactionCount = await ChatStore.shared.compactMarkerCount(sessionId: sessionId)

        // Install the lazy state for this generation and start the background
        // full load. Pending deferred actions added while the preview was being
        // prepared are kept across this reset and drained by ensure.
        LazyModelHistoryRegistry.shared.reset(
            for: self, sessionId: sessionId, generation: displayGeneration, window: boundedWindow
        )
        // Local sessions warm the model history right after the first screen;
        // remote read-only sessions stay truly on-demand (no automatic full
        // remote read just because the conversation was opened).
        if remoteId == nil { startModelHistoryLoad() }
        // R19.6 P2: derive canResume from the canonical persisted tail row,
        // independent of the bounded window / lazy model load.
        await recheckCanResumeFromPersistedTail(sessionId: sessionId)

        if let committed = boundedWindow?.committedUI, !committed.isEmpty {
            scheduleDisplayRichTextWarmup(loadedUIMessages: committed)
        }
        logger.info("[SessionLoad][P2] lazy loadSession sid=\(sessionId.prefix(8)) remote=\(remoteId != nil) rawRows=\(boundedWindow?.rawMessages.count ?? 0) totalPersisted=\(boundedWindow?.totalPersistedRowCount ?? 0) midTurn=\(boundedWindow?.pageStartsMidTurn ?? false) previewCommitted=\(boundedWindow?.committedUI != nil) marker=\(boundedWindow?.marker?.id.prefix(8) ?? "nil") gen=\(displayGeneration) elapsed=\(String(format: "%.1f", previewElapsed))ms")

        await finishSessionLoadPresentationLightweight(sessionId: sessionId, loadStart: loadStart)
    }

    /// R19.5 P2: light, non-model-history tail of a session load — offload
    /// migration, minis mount, cached model/title facts, default binding. None
    /// of these read agentHistory, so they stay in the fast first-screen path.
    private func finishSessionLoadPresentationLightweight(sessionId: String, loadStart: CFAbsoluteTime) async {
        migrateOffloadsIfNeeded(for: sessionId)
        mountMinis(for: sessionId)
        if let session = await ChatStore.shared.getSession(sessionId) {
            if session.title != nil { titleGenAttempts = 3 }
            cachedSessionModelId = session.modelId
        }
        ensureSessionBindingFromDefaults(sessionId: sessionId)
        let elapsed = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000
        logger.info("[SessionLoad][P2] light session tail sid=\(sessionId.prefix(8)) TOTAL \(String(format: "%.1f", elapsed))ms modelHistoryLoaded=\(isModelHistoryLoaded)")
    }

    // MARK: - R19.5 P2: lazy full model history

    /// R19.5 P2: true when the COMPLETE model history for the current session
    /// (every persisted row converted to an AgentMessage, with full snapshots,
    /// token sums, compact marker and context stats) is committed in memory.
    var isModelHistoryLoaded: Bool {
        guard let sessionId else { return false }
        return LazyModelHistoryRegistry.shared.isLoaded(
            for: self, sessionId: sessionId,
            generation: DisplayHistoryLoadTracker.shared.current(for: self)
        )
    }

    /// Register complete history read and converted from a leased private
    /// store, without running the ordinary-store lazy loader.
    func r20MarkPrivateModelHistoryLoaded() {
        guard let sid = sessionId, r20Domain == .ephemeral else { return }
        let generation = DisplayHistoryLoadTracker.shared.current(for: self)
        let registry = LazyModelHistoryRegistry.shared
        registry.reset(for: self, sessionId: sid, generation: generation, window: nil)
        registry.finish(for: self, sessionId: sid, generation: generation, ok: true)
    }

    /// R19.5 P2: the single async gate every model-history consumer awaits
    /// before reading `agentHistory` / `effectiveAgentHistory()` / full token
    /// stats / full tool snapshots. Single-flight; joins an in-flight load; a
    /// no-op once loaded. Safe to call from any MainActor context.
    @discardableResult
    func ensureModelHistoryLoaded(reason: String = "ensure") async -> Bool {
        guard let sessionId else { return true }
        let registry = LazyModelHistoryRegistry.shared
        let currentGeneration = DisplayHistoryLoadTracker.shared.current(for: self)
        if r20Domain == .ephemeral || r20HasUnleasedPrivateRoot {
            if isModelHistoryLoaded { return true }
            if let state = registry.state(for: self), state.sessionId == sessionId,
               state.generation == currentGeneration, let task = state.loadTask {
                return await task.value
            }
            guard !isLoadingSession, !isProcessing, !isCompacting else { return false }
            registry.reset(for: self, sessionId: sessionId, generation: currentGeneration, window: nil)
            let task = Task<Bool, Never> { @MainActor [weak self] in
                guard let self else { return false }
                guard await self.r20RecoverAndLoadPrivateSession() else {
                    registry.finish(for: self, sessionId: sessionId, generation: currentGeneration, ok: false)
                    return false
                }
                return self.isModelHistoryLoaded
            }
            registry.state(for: self)?.loadTask = task
            return await task.value
        }
        if let state = registry.state(for: self), state.sessionId == sessionId,
           state.generation == currentGeneration, state.loaded {
            registry.drainPending(for: self, sessionId: sessionId, ok: true)
            return true
        }
        if let state = registry.state(for: self), state.sessionId == sessionId,
           state.generation == currentGeneration, let task = state.loadTask {
            return await task.value
        }
        // Never start (and fail, draining deferred actions) while a turn or a
        // compaction owns the transcript: those paths already awaited a loaded
        // history before flipping their flags.
        guard !isProcessing, !isCompacting, !isTruncatingForRetry else { return false }
        let generation: UInt64 = currentGeneration
        if !(registry.state(for: self)?.sessionId == sessionId && registry.state(for: self)?.generation == currentGeneration) {
            registry.reset(for: self, sessionId: sessionId, generation: currentGeneration, window: nil)
        }
        let task: Task<Bool, Never> = Task { @MainActor [weak self] in
            guard let self else { return false }
            let ok = await self.performFullModelHistoryLoad(
                sessionId: sessionId, generation: generation, reason: reason
            )
            LazyModelHistoryRegistry.shared.finish(
                for: self, sessionId: sessionId, generation: generation, ok: ok
            )
            return ok
        }
        registry.state(for: self)?.loadTask = task
        return await task.value
    }

    /// R19.5 P2: starts the background full-history load for the current
    /// session (no-op when already loaded / no session). Called by loadSession
    /// after the bounded preview is installed, and by deferred entry points.
    func startModelHistoryLoad() {
        guard sessionId != nil, !isModelHistoryLoaded else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.ensureModelHistoryLoaded(reason: "background")
        }
    }

    /// Stable structural fingerprint of the leased private transcript.
    private func r20PrivateFingerprint(_ raws: [RawMessage]) -> SessionMessageFingerprint {
        var orderSum: Int64 = 0
        var updatedSum: Int64 = 0
        var lengthSum: Int64 = 0
        var weightedLength: Int64 = 0
        var rowSortProduct: Int64 = 0
        for (index, raw) in raws.enumerated() {
            let bytes = (try? JSONEncoder().encode(raw.parts).count) ?? 0
            let order = Int64(raw.sortOrder + 1)
            let length = Int64(bytes)
            orderSum &+= order
            updatedSum &+= Int64((raw.createdAt.timeIntervalSince1970 * 1000).rounded())
            lengthSum &+= length
            weightedLength &+= Int64(index + 1) &* length
            rowSortProduct &+= Int64(index + 1) &* order
        }
        return SessionMessageFingerprint(
            revision: 0,
            messageCount: raws.count,
            maxSortOrder: raws.last?.sortOrder ?? -1,
            sortOrderSum: orderSum,
            updatedAtMilliSum: updatedSum,
            partsLengthSum: lengthSum,
            partsLengthWeighted: weightedLength,
            rowSortOrderProduct: rowSortProduct
        )
    }

    /// R19.5 P2: a synchronous model-history consumer (retry / delete / compact
    /// button / send / programmatic prompt) calls this first. If the complete
    /// history is not loaded yet, `replay` is queued to run once it is, and the
    /// caller returns immediately without touching model state. While a
    /// loadSession is still finishing its bounded Phase A, the replay waits for
    /// that load to install the lazy state first.
    @discardableResult
    func deferUntilModelHistoryReady(_ replay: @escaping () -> Void, onFailure: (() -> Void)? = nil) -> Bool {
        guard let sessionId, !isModelHistoryLoaded else { return false }
        guard !isProcessing, !isCompacting, !isTruncatingForRetry, remoteDeviceId == nil else { return false }
        let bindingGeneration = sessionGeneration
        let accepted = LazyModelHistoryRegistry.shared.addDeferred(
            for: self,
            sessionId: sessionId,
            composerSend: false,
            action: { [weak self] ok in
                // Loading may outlive the original binding, even on A → B → A.
                guard let self, self.sessionId == sessionId, self.sessionGeneration == bindingGeneration else { return }
                guard ok else {
                    logger.info("[SessionLoad][P2] deferred action dropped — model history load failed sid=\(sessionId.prefix(8))")
                    onFailure?()
                    return
                }
                replay()
            }
        )
        guard accepted else { return true }
        waitForSessionLoadThenEnsure()
        return true
    }

    /// R19.5 P2: send()'s synchronous gate. Captures the composer's text (and
    /// the already-staged attachments, which stay on `attachments` until the
    /// replay consumes them), clears the composer like a normal send would, and
    /// replays `send(overrideText:)` after the full history is committed. A
    /// second tap while pending is swallowed (the first draft was cleared). If
    /// the load fails the composer draft is restored instead of lost.
    @discardableResult
    func deferSendUntilModelHistoryReady(overrideText: String? = nil) -> Bool {
        guard let sessionId, remoteDeviceId == nil, !isModelHistoryLoaded else { return false }
        guard !isProcessing, !isCompacting, !isTruncatingForRetry else { return false }
        let usingComposer = overrideText == nil
        let capturedText = (overrideText ?? inputText).trimmingCharacters(in: .whitespacesAndNewlines)
        let capturedAttachments = attachments
        guard !capturedText.isEmpty || !capturedAttachments.isEmpty else { return false }
        if usingComposer { inputText = "" }
        let accepted = LazyModelHistoryRegistry.shared.addDeferred(
            for: self,
            sessionId: sessionId,
            composerSend: usingComposer,
            action: { [weak self] ok in
                guard let self else { return }
                if ok {
                    self.attachments = capturedAttachments
                    self.send(overrideText: capturedText, replayingComposer: usingComposer)
                } else if usingComposer {
                    if self.inputText.isEmpty { self.inputText = capturedText }
                    self.attachments = capturedAttachments
                    logger.warning("[SessionLoad][P2] send replay failed to load model history — composer draft restored sid=\(sessionId.prefix(8))")
                }
            }
        )
        guard accepted else {
            // Already deferred (duplicate tap) or a different session took the
            // slot: restore what we captured and let the caller proceed/no-op.
            if usingComposer, inputText.isEmpty { inputText = capturedText }
            return true
        }
        logger.info("[SessionLoad][P2] send deferred until full model history is ready sid=\(sessionId.prefix(8))")
        waitForSessionLoadThenEnsure()
        return true
    }

    /// R19.5 P2: true while an idle programmatic prompt is queued behind the
    /// lazy full-history load (awaitProgrammaticTurn must wait for its start).
    func hasPendingProgrammaticPrompt() -> Bool {
        guard let sessionId else { return false }
        return LazyModelHistoryRegistry.shared.hasPendingProgrammatic(for: self, sessionId: sessionId)
    }

    /// R19.5 P2: programmatic prompt gate. Idle programmatic prompts are
    /// validated by `submitProgrammaticPrompt` BEFORE this is called; the replay
    /// runs the same entry point again once the complete history is committed,
    /// so origin / silent / preset / bypassContextPrompt semantics are preserved
    /// exactly. The caller returns `.sent` (a turn will start) and
    /// `awaitProgrammaticTurn` waits for the acceptance flip.
    @discardableResult
    func deferProgrammaticPromptUntilModelHistoryReady(
        text: String,
        origin: ProgrammaticPromptOrigin,
        silent: Bool,
        presetToolCall: ScheduledPresetToolCallRequest?,
        bypassContextPrompt: Bool
    ) -> Bool {
        guard let sessionId, remoteDeviceId == nil, !isModelHistoryLoaded else { return false }
        guard !isProcessing, !isCompacting, !isTruncatingForRetry else { return false }
        let capturedAttachments = attachments
        let accepted = LazyModelHistoryRegistry.shared.addDeferred(
            for: self,
            sessionId: sessionId,
            composerSend: false,
            programmatic: true,
            action: { [weak self] ok in
                guard let self else { return }
                guard ok else {
                    logger.warning("[SessionLoad][P2] programmatic prompt dropped — model history load failed sid=\(sessionId.prefix(8))")
                    return
                }
                self.attachments = capturedAttachments
                _ = self.submitProgrammaticPrompt(
                    text, origin: origin, silent: silent,
                    presetToolCall: presetToolCall, bypassContextPrompt: bypassContextPrompt
                )
            }
        )
        guard accepted else { return true }
        waitForSessionLoadThenEnsure()
        return true
    }

    /// R19.5 P2: called by clearChat() — invalidates any in-flight lazy load
    /// (a new generation makes its commit gate fail) and marks the cleared
    /// session loaded with an EMPTY model history so the next send starts clean
    /// instead of waiting for rows that were just deleted.
    func resetLazyModelHistoryAfterClear() {
        let newGeneration = DisplayHistoryLoadTracker.shared.begin(for: self)
        if let sessionId {
            LazyModelHistoryRegistry.shared.resetCleared(for: self, sessionId: sessionId, generation: newGeneration)
        } else {
            LazyModelHistoryRegistry.shared.clear(for: self)
        }
    }

    /// R19.5 P2: deferred replays must not start ensuring while loadSession is
    /// still in its bounded Phase A (it installs the lazy state right before
    /// returning). Wait for that phase to finish, then join the single-flight
    /// ensure. R19.6 audit fix: never give up waiting on a fixed timeout and
    /// start a second full load in parallel with a still-running loadSession —
    /// that could let Phase A overwrite an already committed full history.
    /// Binding the wait to the captured session id also makes a session switch
    /// cancel this deferred wake-up instead of loading the wrong transcript.
    private func waitForSessionLoadThenEnsure() {
        let expectedSessionId = sessionId
        guard expectedSessionId != nil else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            while self.isLoadingSession, self.sessionId == expectedSessionId {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            guard self.sessionId == expectedSessionId, !self.isLoadingSession else { return }
            _ = await self.ensureModelHistoryLoaded(reason: "deferred")
        }
    }

    // MARK: - R19.5 P2: complete model-history load & atomic commit

    /// Loads the COMPLETE transcript (local `messages` table only; remote has
    /// its own read-only path) off the main actor's conversion budget, gates on
    /// fingerprint/generation/idle flags, and retries a bounded number of times
    /// when a writer lands mid-load. Never runs while a newer loadSession owns
    /// the VM.
    private func performFullModelHistoryLoad(sessionId: String, generation: UInt64, reason: String) async -> Bool {
        guard self.sessionId == sessionId,
              DisplayHistoryLoadTracker.shared.current(for: self) == generation,
              !isProcessing, !isCompacting, !isTruncatingForRetry else { return false }
        let mediaBaseURL = ChatStore.shared.minisBaseURL
        let resolver = await ChatStore.shared.mediaFileURLResolver()
        let start = CFAbsoluteTimeGetCurrent()

        // R19.6 P2: remote read-only sessions share the EXACT lazy path:
        // on-demand complete read in bounded keyset segments, model-only
        // conversion, gated atomic commit, bounded display window (never a
        // full display array). `loadSession` never calls this synchronously
        // for remote sessions.
        let deviceId = remoteDeviceId

        var attempts = 0
        while attempts < 3 {
            attempts += 1
            guard self.sessionId == sessionId,
                  DisplayHistoryLoadTracker.shared.current(for: self) == generation,
                  !isProcessing, !isCompacting, !isTruncatingForRetry else { return false }
            let loadedFingerprint = await ChatStore.shared.sessionMessageFingerprint(sessionId: sessionId, deviceId: deviceId)
            let rawMessages: [RawMessage]
            if let deviceId {
                rawMessages = await ChatStore.shared.loadAllRemoteMessagesSegmented(
                    sessionId: sessionId, deviceId: deviceId
                )
            } else {
                rawMessages = await ChatStore.shared.loadMessages(sessionId: sessionId)
            }
            let prepared = await DisplayHistoryPreparer.prepareModelHistoryOffMain(rawMessages: rawMessages, mediaBaseURL: mediaBaseURL)
            let fingerprintAfter = await ChatStore.shared.sessionMessageFingerprint(sessionId: sessionId, deviceId: deviceId)
            guard self.sessionId == sessionId,
                  DisplayHistoryLoadTracker.shared.current(for: self) == generation,
                  !isProcessing, !isCompacting, !isTruncatingForRetry else { return false }
            guard fingerprintAfter == loadedFingerprint else { continue }

            let showThinking = ProviderConfigStore.shared.inferenceConfig(for: sessionId)?.thinkingLevel.isEnabled ?? false
            guard let state = LazyModelHistoryRegistry.shared.state(for: self), state.generation == generation else { return false }
            let window = state.window

            var loadedUIMessages: [ChatMessage]
            var markerForCommit: CompactMarker? = window?.marker
            if rawMessages.isEmpty {
                // Session is empty NOW (e.g. rows were deleted while loading):
                // commit an empty transcript/display instead of re-showing stale
                // preview rows or an unbacked history.
                loadedUIMessages = []
                markerForCommit = nil
            } else if let window {
                var projection = window.markerProjection
                if let marker = window.marker {
                    let resolved = await resolveMarkerForFullLoad(marker, rawMessages: rawMessages)
                    markerForCommit = resolved.marker
                    projection = resolved.projection
                }
                let projectionChanged = projection != window.markerProjection
                if let committedUI = window.committedUI, !projectionChanged {
                    // Reuse the exact first-screen rows (stable item ids): only
                    // link user bubbles to full-history entries now that the
                    // complete agentHistory exists.
                    Self.stampBoundedWindowAnchors(
                        in: committedUI, window: window,
                        fullRawMessages: rawMessages, loadedHistory: prepared.agentMessages
                    )
                    loadedUIMessages = committedUI
                } else {
                    let rebuilt = Self.buildBoundedDisplayWindow(
                        window: window, fullRawMessages: rawMessages,
                        loadedHistory: prepared.agentMessages, resolver: resolver
                    )
                    if let marker = markerForCommit, let projection {
                        loadedUIMessages = Self.applyingCompactProjection(
                            projection, marker: marker, to: rebuilt,
                            windowFirstSortOrder: window.firstSortOrder
                        )
                    } else {
                        loadedUIMessages = rebuilt
                    }
                    Self.finalizeOrphanedToolBlocks(in: loadedUIMessages)
                }
            } else {
                // No preview window (pager read failed transiently or a VM
                // never ran loadSession): build a bounded window from the RAW
                // SUFFIX of the complete array — still no full display array.
                let startIdx = Self.fallbackWindowStartIndex(
                    in: rawMessages, pageRowBudget: DisplayHistoryPagePolicy.defaultPageRowBudget
                )
                let page = startIdx == 0 ? rawMessages : Array(rawMessages[startIdx...])
                let drafts = await DisplayHistoryPreparer.prepareDisplayDraftsOffMain(
                    rawMessages: page, showThinking: showThinking, mediaBaseURL: mediaBaseURL
                )
                let fallbackState = BoundedDisplayWindowState(
                    rawMessages: page, displayDrafts: drafts,
                    pageStartsAtSessionStart: startIdx == 0,
                    firstSortOrder: page.first?.sortOrder ?? 0,
                    marker: nil, markerProjection: nil
                )
                var ui = Self.buildBoundedDisplayWindow(
                    window: fallbackState, fullRawMessages: rawMessages,
                    loadedHistory: prepared.agentMessages, resolver: resolver
                )
                markerForCommit = await ChatStore.shared.latestCompactMarker(sessionId: sessionId)
                if let marker = markerForCommit {
                    let resolved = await resolveMarkerForFullLoad(marker, rawMessages: rawMessages)
                    markerForCommit = resolved.marker
                    ui = Self.applyingCompactProjection(
                        resolved.projection, marker: resolved.marker, to: ui,
                        windowFirstSortOrder: fallbackState.firstSortOrder
                    )
                }
                Self.finalizeOrphanedToolBlocks(in: ui)
                loadedUIMessages = ui
            }

            return await commitFullModelHistory(
                sessionId: sessionId, generation: generation,
                rawMessages: rawMessages, agentMessages: prepared.agentMessages,
                loadedUIMessages: loadedUIMessages, loadedFingerprint: loadedFingerprint,
                marker: markerForCommit, resolver: resolver, reason: reason, start: start,
                logLabel: deviceId != nil ? "remote-lazy" : "local-lazy"
            )
        }
        logger.warning("[SessionLoad][P2] ensure model history gave up after fingerprint churn sid=\(sessionId.prefix(8)) reason=\(reason)")
        return false
    }

    /// R19.5 P2: the ONE atomic commit of the complete model state. Re-checks
    /// generation/session/idle flags first. Everything full-session lives here:
    /// agentHistory (every raw row), full tool snapshots, token sums, pending
    /// thought signatures, compact marker + count, refresh baselines, unread
    /// baseline, canResume, context usage / calibration / tier, and the display
    /// window's anchor links + grouping pass.
    private func commitFullModelHistory(
        sessionId: String,
        generation: UInt64,
        rawMessages: [RawMessage],
        agentMessages: [AgentMessage],
        loadedUIMessages: [ChatMessage],
        loadedFingerprint: SessionMessageFingerprint?,
        marker: CompactMarker?,
        resolver: @escaping (MediaRef) -> URL,
        reason: String,
        start: CFAbsoluteTime,
        logLabel: String
    ) async -> Bool {
        guard self.sessionId == sessionId,
              DisplayHistoryLoadTracker.shared.current(for: self) == generation,
              !isProcessing, !isCompacting, !isTruncatingForRetry else { return false }

        // [T-bridge-message-ui-leak] Bridge rows are LLM-context-only: they
        // belong in history and are skipped ONLY on the display side.
        var loadedHistory: [AgentMessage] = []
        loadedHistory.reserveCapacity(rawMessages.count)
        for (rawIndex, raw) in rawMessages.enumerated() {
            _ = raw
            // Phase B: the DB row id is already stamped into dbMessageId by the
            // preparer, so compact can resolve boundaries by id after restore.
            let agentMsg = agentMessages[rawIndex]
            loadedHistory.append(agentMsg)
        }

        // [T-user-ask-notsent-merge] Not-sent user_ask runs, now that every
        // tool result has set its block's status.
        for msg in loadedUIMessages where msg.role == .assistant {
            UserAskNotSentGrouping.annotate(msg.blocks)
        }

        // Token sums from EVERY persisted assistant row (billing semantics).
        var inTokens = 0
        var outTokens = 0
        var cacheReadTokens = 0
        var cacheWriteTokens = 0
        for raw in rawMessages where raw.role == .assistant {
            if let u = raw.tokenUsage {
                inTokens += u.inputTokens
                outTokens += u.outputTokens
                cacheReadTokens += u.cacheReadTokens
                cacheWriteTokens += u.cacheCreationTokens
            }
        }
        sessionInputTokens = inTokens
        sessionOutputTokens = outTokens
        sessionCacheReadTokens = cacheReadTokens
        sessionCacheWriteTokens = cacheWriteTokens
        self.sessionCompactionCount = await ChatStore.shared.compactMarkerCount(sessionId: sessionId)
        self.cachedLatestMarker = marker

        // Restore Gemini thought signatures from every persisted tool call.
        pendingThoughtSignatures = [:]
        for raw in rawMessages {
            for part in raw.parts {
                if case .toolUse(let tu) = part, let sig = tu.thoughtSignature {
                    pendingThoughtSignatures[tu.toolUseId] = ToolCallMetadata(thoughtSignature: sig)
                }
            }
        }

        // Complete tool snapshots (every persisted row).
        let loadedSnapshots = Self.collectToolSnapshots(from: rawMessages, resolver: resolver)

        // Baselines (refresh gate / reorder detection / send epilogues).
        lastKnownMessageFingerprint = loadedFingerprint
        lastKnownDbSortOrder = rawMessages.last?.sortOrder ?? 0
        lastKnownDbCount = rawMessages.count
        lastKnownDbOrderHash = Self.computeOrderHash(of: rawMessages)
        lastBadgedAssistantTurnCount = loadedHistory.reduce(0) { $0 + ($1.role == .assistant ? 1 : 0) }

        // Assign the model transcript, then publish display + snapshots.
        agentHistory = loadedHistory
        toolSnapshots = loadedSnapshots
        loadedDisplayRowIds = Set(loadedUIMessages.map { $0.id })
        let displayChanged = loadedUIMessages.count != messages.count
            || zip(loadedUIMessages, messages).contains(where: { pair in pair.0.id != pair.1.id })
        messages = loadedUIMessages
        if displayChanged {
            // Rebuilt window (marker heal / re-projection) or no preview was
            // committed: run the same tail scan + rich-text warmup now.
            scheduleDisplayRichTextWarmup(loadedUIMessages: loadedUIMessages)
        }

        markLostQueuedDelegations()
        if loadedUIMessages.contains(where: { m in m.blocks.contains { b in
            if case .lead = UserAskNotSentStore.shared.role(b.id) { return true }; return false } }) {
            trackUserAskRetry()
        }
        recheckCanResumeFromHistory()
        publishContextUsage()
        if seedContextCalibration() {
            publishMeasuredContextUsage()
        }
        contextTierTracker.reset(to: contextUsage?.tier ?? .normal)

        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
        logger.info("[SessionLoad][P2] FULL model history committed [\(logLabel)] reason=\(reason) sid=\(sessionId.prefix(8)) raw=\(rawMessages.count) history=\(loadedHistory.count) ui=\(loadedUIMessages.count) snapshots=\(loadedSnapshots.count) marker=\(marker?.id.prefix(8) ?? "nil") displayChanged=\(displayChanged) gen=\(generation) elapsed=\(String(format: "%.1f", elapsed))ms")
        return true
    }

    // MARK: - R19.5 P2: compact marker projection on the bounded window

    /// Resolve the compact marker's anchor in the COMPLETE raw array (or heal
    /// an orphaned v2 / compactAll marker by createdAt, exactly like the old
    /// Phase 2.5 self-heal did) and return the window projection for it.
    private func resolveMarkerForFullLoad(
        _ marker: CompactMarker,
        rawMessages: [RawMessage]
    ) async -> (marker: CompactMarker, projection: CompactWindowProjection) {
        let isCompactAllShape = marker.version < 2
            && marker.firstKeptMessageId == nil
            && marker.boundaryMessageId == nil
            && marker.lastCompactedMessageId != nil
        let isLcmAnchored = marker.version >= 2 || isCompactAllShape
        if isLcmAnchored {
            if let lcmId = marker.lastCompactedMessageId,
               let raw = rawMessages.first(where: { $0.id == lcmId }) {
                return (marker, CompactWindowProjection(anchorSortOrder: raw.sortOrder, dividerAfterAnchor: true, anchorMessageId: raw.id))
            }
            // Orphaned anchor id (or a v2 marker without one): heal by createdAt
            // over the complete raw rows and rewrite the marker, as before.
            let allIds = Set(rawMessages.map { $0.id })
            if let healAnchor = Self.anchorByCreatedAt(
                in: rawMessages, markerCreatedAt: marker.createdAt, historyDbIds: allIds
            ) {
                let healed = Self.rewriteMarkerForHeal(marker, newAnchor: healAnchor, lastRaw: rawMessages.last)
                await ChatStore.shared.updateCompactMarker(healed)
                logger.info("[Compact][P2] healed marker id=\(marker.id.prefix(8)) → anchor=\(healAnchor.id.prefix(8)) sortOrder=\(healAnchor.sortOrder)")
                return (healed, CompactWindowProjection(anchorSortOrder: healAnchor.sortOrder, dividerAfterAnchor: true, anchorMessageId: healAnchor.id))
            }
            return (marker, CompactWindowProjection(anchorSortOrder: nil, dividerAfterAnchor: true))
        }
        // Legacy compactBefore: boundary id first, then the sortOrder fallback.
        if let mid = marker.boundaryMessageId ?? marker.firstKeptMessageId,
           let raw = rawMessages.first(where: { $0.id == mid }) {
            return (marker, CompactWindowProjection(anchorSortOrder: raw.sortOrder, dividerAfterAnchor: false, anchorMessageId: raw.id))
        }
        if let raw = rawMessages.first(where: { $0.sortOrder >= marker.firstKeptSortOrder }) {
            return (marker, CompactWindowProjection(anchorSortOrder: raw.sortOrder, dividerAfterAnchor: false, anchorMessageId: raw.id))
        }
        return (marker, CompactWindowProjection(anchorSortOrder: nil, dividerAfterAnchor: false))
    }

    /// First-screen projection: resolve the marker's anchor from the page in
    /// hand, else from ONE indexed sortOrder lookup by id. No parts decode, no
    /// session scan. An unresolvable (orphaned) anchor yields nil → no divider
    /// is drawn now; the full load heals it and re-projects the window.
    private func compactProjectionForFirstScreen(
        _ marker: CompactMarker,
        rawPage: [RawMessage],
        sessionId: String,
        deviceId: String? = nil
    ) async -> CompactWindowProjection {
        func cursor(for msgId: String) async -> DisplayHistoryCursor? {
            if let deviceId {
                return await ChatStore.shared.remoteMessageOrderCursor(
                    sessionId: sessionId, deviceId: deviceId, id: msgId
                )
            }
            return await ChatStore.shared.messageOrderCursor(sessionId: sessionId, id: msgId)
        }
        if marker.version >= 2 {
            guard let lcmId = marker.lastCompactedMessageId else {
                return CompactWindowProjection(anchorSortOrder: nil, dividerAfterAnchor: true)
            }
            if let raw = rawPage.first(where: { $0.id == lcmId }) {
                return CompactWindowProjection(anchorSortOrder: raw.sortOrder, dividerAfterAnchor: true, anchorMessageId: raw.id)
            }
            let anchor = await cursor(for: lcmId)
            return CompactWindowProjection(anchorSortOrder: anchor?.sortOrder, dividerAfterAnchor: true, anchorMessageId: lcmId)
        }
        let isCompactAllShape = marker.firstKeptMessageId == nil
            && marker.boundaryMessageId == nil
            && marker.lastCompactedMessageId != nil
        if isCompactAllShape {
            guard let lcmId = marker.lastCompactedMessageId else {
                return CompactWindowProjection(anchorSortOrder: nil, dividerAfterAnchor: true)
            }
            if let raw = rawPage.first(where: { $0.id == lcmId }) {
                return CompactWindowProjection(anchorSortOrder: raw.sortOrder, dividerAfterAnchor: true, anchorMessageId: raw.id)
            }
            let anchor = await cursor(for: lcmId)
            return CompactWindowProjection(anchorSortOrder: anchor?.sortOrder, dividerAfterAnchor: true, anchorMessageId: lcmId)
        }
        if let mid = marker.boundaryMessageId ?? marker.firstKeptMessageId {
            if let raw = rawPage.first(where: { $0.id == mid }) {
                return CompactWindowProjection(anchorSortOrder: raw.sortOrder, dividerAfterAnchor: false, anchorMessageId: raw.id)
            }
            if let anchor = await cursor(for: mid) {
                return CompactWindowProjection(anchorSortOrder: anchor.sortOrder, dividerAfterAnchor: false, anchorMessageId: mid)
            }
        }
        return CompactWindowProjection(anchorSortOrder: marker.firstKeptSortOrder, dividerAfterAnchor: false, anchorMessageId: nil)
    }

    /// Apply a resolved compact marker to the BOUNDED window: insert the
    /// divider at its anchor (if the anchor is inside this window) and gray the
    /// window rows before it. An anchor above the window leaves the window
    /// untouched (all its rows are after the divider). The divider count is the
    /// number of loaded window rows before the divider — the same count the
    /// live `compactBefore` path uses on a bounded window.
    private static func applyingCompactProjection(
        _ projection: CompactWindowProjection,
        marker: CompactMarker,
        to uiMessages: [ChatMessage],
        windowFirstSortOrder: Int
    ) -> [ChatMessage] {
        // R19.6 P2: prefer the STABLE persisted anchor message id. The
        // sort-order range is only a compatibility fallback (it is ambiguous
        // when two UI rows share a sort_order / timestamp).
        var uiIdx: Int?
        if let anchorId = projection.anchorMessageId,
           let exact = uiMessages.firstIndex(where: { $0.role != .compactDivider && $0.sourceMessageId == anchorId }) {
            uiIdx = exact
        }
        if uiIdx == nil, let anchorSort = projection.anchorSortOrder, anchorSort >= windowFirstSortOrder {
            uiIdx = uiMessages.firstIndex(where: { msg in
                guard msg.role != .compactDivider, let first = msg.sourceSortOrder else { return false }
                let last = msg.lastSourceSortOrder ?? first
                return anchorSort >= first && anchorSort <= last
            })
        }
        guard let uiIdx else { return uiMessages }
        let insertIdx = projection.dividerAfterAnchor ? uiIdx + 1 : uiIdx
        guard insertIdx >= 0, insertIdx <= uiMessages.count else { return uiMessages }
        var result = uiMessages
        // R19.6 P2: the persisted marker's compactedCount is the complete,
        // stable count — never the number of rows before the divider in this
        // bounded window.
        let dividerLabel = String(format: AppLocalized("%lld messages compacted"), Int64(marker.compactedCount))
        let divider = ChatMessage(role: .compactDivider, content: dividerLabel)
        divider.compactSummary = marker.summary
        result.insert(divider, at: insertIdx)
        for i in 0..<insertIdx where result[i].role != .systemInfo {
            result[i].isCompactedHistory = true
        }
        return result
    }

    /// Start index of the fallback bounded window over a COMPLETE raw array
    /// (used only when the local tail-page read produced no window): the last
    /// `pageRowBudget` rows, walked back (bounded) to a visible user turn.
    private static func fallbackWindowStartIndex(in rawMessages: [RawMessage], pageRowBudget: Int) -> Int {
        let budget = max(1, pageRowBudget)
        guard rawMessages.count > budget else { return 0 }
        var index = rawMessages.count - budget
        while index > 0 {
            let raw = rawMessages[index]
            let isVisibleUserTurn = raw.role == .user
                && !raw.isInternalBridge
                && !raw.isToolResultOnly
                && !raw.isInternalResultCarrier
            if isVisibleUserTurn { break }
            index -= 1
        }
        return index
    }

    // MARK: - R19.5 P2: bounded first screen (Phase A)

    /// Phase A: read ONE turn-aligned tail page straight from SQLite (real
    /// keyset `LIMIT` inside `loadDisplayTailPage`), convert ONLY those rows to
    /// display drafts off the main actor, project the latest compact marker
    /// from a single indexed cursor lookup, and — when the commit gate still
    /// accepts the snapshot — commit the bounded `messages` window.
    ///
    /// Nothing here touches `agentHistory` or decodes the session: the complete
    /// model transcript is `ensureModelHistoryLoaded()`'s job.
    private func prepareBoundedDisplayPreviewIfStillCurrent(
        sessionId: String,
        generation: UInt64,
        loadedFingerprint: SessionMessageFingerprint?,
        showThinking: Bool,
        mediaBaseURL: URL,
        resolver: @escaping (MediaRef) -> URL,
        deviceId: String?
    ) async -> BoundedDisplayWindowState? {
        let prepStart = CFAbsoluteTimeGetCurrent()
        let page: DisplayHistoryStorePage
        if let deviceId {
            page = await ChatStore.shared.loadRemoteDisplayTailPage(
                sessionId: sessionId, deviceId: deviceId,
                pageRowBudget: DisplayHistoryPagePolicy.defaultPageRowBudget
            )
        } else {
            page = await ChatStore.shared.loadDisplayTailPage(
                sessionId: sessionId,
                pageRowBudget: DisplayHistoryPagePolicy.defaultPageRowBudget
            )
        }
        guard let firstRaw = page.messages.first else { return nil }
        let lastSortOrder = page.messages.last?.sortOrder ?? firstRaw.sortOrder
        let drafts = await DisplayHistoryPreparer.prepareDisplayDraftsOffMain(
            rawMessages: page.messages, showThinking: showThinking, mediaBaseURL: mediaBaseURL
        )
        let marker = await ChatStore.shared.latestCompactMarker(sessionId: sessionId)
        var projection: CompactWindowProjection?
        if let marker {
            projection = await compactProjectionForFirstScreen(
                marker, rawPage: page.messages, sessionId: sessionId, deviceId: deviceId
            )
        }
        let prepElapsed = (CFAbsoluteTimeGetCurrent() - prepStart) * 1000
        var state = BoundedDisplayWindowState(
            rawMessages: page.messages,
            displayDrafts: drafts,
            pageStartsAtSessionStart: !page.hasEarlier,
            firstSortOrder: firstRaw.sortOrder,
            marker: marker,
            markerProjection: projection,
            totalPersistedRowCount: page.totalRowCount,
            pageStartsMidTurn: page.startsMidTurn
        )
        // Re-read the body-free fingerprint after the off-main window: a write
        // that completed meanwhile must not be hidden behind the older page.
        let fingerprintAfter = await ChatStore.shared.sessionMessageFingerprint(
            sessionId: sessionId, deviceId: deviceId
        )
        let fingerprintUnchanged = fingerprintAfter == loadedFingerprint
        let generationNow = DisplayHistoryLoadTracker.shared.current(for: self)
        let stillCurrent = DisplayHistoryCommitPolicy.accepts(
            generation: generation,
            currentGeneration: generationNow,
            sessionId: sessionId,
            currentSessionId: self.sessionId,
            fingerprintUnchanged: fingerprintUnchanged,
            isProcessing: isProcessing,
            isCompacting: isCompacting,
            isTruncatingForRetry: isTruncatingForRetry
        )
        guard stillCurrent else {
            logger.info("[SessionLoad][P2] preview ABANDON stale reason=loadSession sid=\(sessionId.prefix(8)) gen=\(generation)/\(generationNow) sameSession=\(self.sessionId == sessionId) fpUnchanged=\(fingerprintUnchanged) processing=\(self.isProcessing) compacting=\(self.isCompacting) truncating=\(self.isTruncatingForRetry)")
            if self.sessionId == sessionId,
               isProcessing || isCompacting || isTruncatingForRetry {
                // A running turn / compaction owns the transcript now: the
                // lazy background load is blocked by the same flags, so ask the
                // existing idle-drain path for a fresh reload once idle.
                pendingSyncReloadOnIdle = true
            }
            return state
        }
        var ui = Self.buildDisplayMessages(
            rawMessages: state.rawMessages,
            displayDrafts: state.displayDrafts,
            resolver: resolver,
            anchorIdForRawIndex: nil
        )
        if let marker, let projection {
            ui = Self.applyingCompactProjection(
                projection, marker: marker, to: ui, windowFirstSortOrder: state.firstSortOrder
            )
        }
        guard !ui.isEmpty else { return state }
        Self.finalizeOrphanedToolBlocks(in: ui)
        for msg in ui where msg.role == .assistant {
            UserAskNotSentGrouping.annotate(msg.blocks)
        }
        let snapshots = Self.collectToolSnapshots(from: state.rawMessages, resolver: resolver)
        // Snapshot + messages are committed together so a preview cell never
        // renders without its tool-snapshot data (same invariant as before).
        toolSnapshots = snapshots
        loadedDisplayRowIds = Set(ui.map { $0.id })
        // Mark the preview BEFORE publishing `messages`: the coordinator asks
        // `hasCommittedDisplayPreview` during the sink that `@Published` fires.
        DisplayFirstScreenPreviewTracker.shared.markCommitted(
            for: self, sessionId: sessionId, generation: generation
        )
        messages = ui
        state.committedUI = ui
        logger.info("[SessionLoad][P2] preview COMMIT sid=\(sessionId.prefix(8)) remote=\(deviceId != nil) rawRows=\(state.rawMessages.count) totalPersisted=\(state.totalPersistedRowCount) midTurn=\(state.pageStartsMidTurn) ui=\(ui.count) snapshots=\(snapshots.count) firstSO=\(state.firstSortOrder) lastSO=\(lastSortOrder) marker=\(marker?.id.prefix(8) ?? "nil") divider=\(projection?.anchorSortOrder.map(String.init) ?? "nil") offMainMs=\(String(format: "%.1f", prepElapsed)) gen=\(generation)")
        return state
    }

    /// R19.5 P2: build the bounded window's display messages from its OWN raw
    /// page (never the full session), linking each user bubble to the matching
    /// full-history entry of `loadedHistory`.
    private static func buildBoundedDisplayWindow(
        window: BoundedDisplayWindowState,
        fullRawMessages: [RawMessage],
        loadedHistory: [AgentMessage],
        resolver: (MediaRef) -> URL
    ) -> [ChatMessage] {
        var rawIndexById: [String: Int] = [:]
        rawIndexById.reserveCapacity(fullRawMessages.count)
        for (index, raw) in fullRawMessages.enumerated() where rawIndexById[raw.id] == nil {
            rawIndexById[raw.id] = index
        }
        let page = window.rawMessages
        return Self.buildDisplayMessages(
            rawMessages: page,
            displayDrafts: window.displayDrafts,
            resolver: resolver,
            anchorIdForRawIndex: { pageIndex in
                guard pageIndex >= 0, pageIndex < page.count,
                      let fullIndex = rawIndexById[page[pageIndex].id],
                      fullIndex < loadedHistory.count else { return nil }
                return loadedHistory[fullIndex].anchorId
            }
        )
    }

    /// R19.5 P2: re-link the first-screen bubbles (anchors were deliberately
    /// left nil there — the model entries did not exist yet) to the complete
    /// `agentHistory` entries, in order, by raw row id.
    private static func stampBoundedWindowAnchors(
        in uiMessages: [ChatMessage],
        window: BoundedDisplayWindowState,
        fullRawMessages: [RawMessage],
        loadedHistory: [AgentMessage]
    ) {
        guard !uiMessages.isEmpty else { return }
        var rawIndexById: [String: Int] = [:]
        rawIndexById.reserveCapacity(fullRawMessages.count)
        for (index, raw) in fullRawMessages.enumerated() where rawIndexById[raw.id] == nil {
            rawIndexById[raw.id] = index
        }
        let page = window.rawMessages
        var uiCursor = 0
        for (pageIndex, raw) in page.enumerated() {
            guard raw.role == .user,
                  !raw.isInternalBridge,
                  !raw.isToolResultOnly,
                  !raw.isInternalResultCarrier else { continue }
            guard pageIndex < window.displayDrafts.count,
                  let draft = window.displayDrafts[pageIndex] else { continue }
            let rendersSomething = !draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !draft.attachments.isEmpty
                || !draft.blocks.isEmpty
            guard rendersSomething else { continue }
            guard let fullIndex = rawIndexById[raw.id], fullIndex < loadedHistory.count else { continue }
            let anchor = loadedHistory[fullIndex].anchorId
            while uiCursor < uiMessages.count {
                let msg = uiMessages[uiCursor]
                uiCursor += 1
                if msg.role == .user, msg.sourceSortOrder == raw.sortOrder, msg.historyAnchorId == nil {
                    msg.historyAnchorId = anchor
                    break
                }
            }
        }
    }

    /// R19.5 P2: the one tool-snapshot projection, shared by Phase A (bounded
    /// page rows) and the complete commit, so a paged and a full load produce
    /// identical `ToolSnapshotItem`s for the same row.
    ///
    /// [T-ios-longsession-coldload #278] Index toolUseId → name ONCE instead
    /// of calling findToolName() per tool result, which rescanned every
    /// message and every part each time — O(n²) on exactly the tool-heavy
    /// sessions this issue is about (547 messages ≈ 447 rescans).
    ///
    /// Semantics are identical to the old linear scan: it returned the FIRST
    /// match in message order, so the index keeps the first write for a
    /// duplicate id (`if index[id] == nil`) rather than letting a later one
    /// win. Unmatched ids still fall back to "tool" below.
    private static func collectToolSnapshots(
        from sourceMessages: [RawMessage],
        resolver: @escaping (MediaRef) -> URL
    ) -> [ToolSnapshotItem] {
        var loadedSnapshots: [ToolSnapshotItem] = []
        var toolNameById: [String: String] = [:]
        for raw in sourceMessages {
            for part in raw.parts {
                if case .toolUse(let tu) = part, toolNameById[tu.toolUseId] == nil {
                    toolNameById[tu.toolUseId] = tu.name
                }
            }
        }
        for raw in sourceMessages {
            for part in raw.parts {
                if case .toolResult(let tr) = part, let snap = tr.snapshot {
                    let toolName = toolNameById[tr.toolUseId] ?? "tool"
                    // For file_write: ensure snapshot contains file content, not just tool result
                    let finalSnap: ToolSnapshot
                    if toolName == "file_write",
                       let text = snap.text, text.hasPrefix("Wrote to ") || text.hasPrefix("Appended to ") {
                        // Old-format snapshot — recover file content from ToolUse input or disk
                        let fileContent = Self.recoverFileWriteContent(for: tr.toolUseId, in: sourceMessages)
                        if let fileContent, !fileContent.isEmpty {
                            let lines = fileContent.components(separatedBy: "\n")
                            let preview = lines.prefix(200).joined(separator: "\n")
                            finalSnap = ToolSnapshot(type: .text, text: preview, mediaRef: nil, duration: snap.duration)
                        } else {
                            finalSnap = snap
                        }
                    } else {
                        finalSnap = snap
                    }
                    loadedSnapshots.append(ToolSnapshotItem(
                        id: tr.toolUseId, toolName: toolName, snapshot: finalSnap, mediaResolver: resolver
                    ))
                }
            }
        }
        return loadedSnapshots
    }

    /// R19.5 P2: first-screen rich-text warmup + the diagnostic scan, kept as
    /// one helper so both the bounded preview and the lazy commit can schedule
    /// it with the same tail limit. Also finalizes orphaned tool blocks.
    private func scheduleDisplayRichTextWarmup(loadedUIMessages: [ChatMessage]) {
        guard !loadedUIMessages.isEmpty else { return }
        // [T-user-ask-notsent-merge] Not-sent user_ask runs, now that every
        // tool result has set its block's status.
        for msg in loadedUIMessages where msg.role == .assistant {
            UserAskNotSentGrouping.annotate(msg.blocks)
        }
        // Collect this once for the diagnostic count and the tail pre-cache
        // below. Re-filtering `loadedUIMessages` immediately before rendering
        // needlessly walked the same transcript twice.
        let assistantMessages = loadedUIMessages.filter { $0.role == .assistant }
        let assistantMsgCount = assistantMessages.count
        logger.info("[BlocksLost] MERGE totalUIMessages=\(loadedUIMessages.count) assistantMessages=\(assistantMsgCount) sid=\(sessionId?.prefix(8) ?? "nil")")
        // [T-log-noise-privacy 2026-07-18] Per-assistant / per-block trace rows
        // are diagnostic-only and stay out of Release builds.
        #if DEBUG
        for (assistantIndex, aMsg) in assistantMessages.enumerated() {
            let textBlocks = aMsg.blocks.enumerated().compactMap { (i, b) -> String? in
                guard b.kind == .text else { return nil }
                return "[\(i)] len=\(b.content.count)"
            }
            let toolBlocks = aMsg.blocks.filter { $0.kind != .text && $0.kind != .thinking }.count
            let isLast = assistantIndex == assistantMessages.count - 1
            logger.debug("[BlocksLost] MERGE assistant[\(assistantIndex)] totalBlocks=\(aMsg.blocks.count) textBlocks=\(textBlocks.count) toolBlocks=\(toolBlocks) isLast=\(isLast) srcSO=\(aMsg.sourceSortOrder ?? -1)...\(aMsg.lastSourceSortOrder ?? -1) blocks=[\(textBlocks.joined(separator: " "))]")
        }
        #endif

        // Finalize any tool blocks still seeded as .running / .streaming — these
        // are orphaned tool_uses whose tool_result user message was never
        // persisted (app killed / run cancelled mid-flight). Mark them .cancelled
        // so the UI no longer shows a spinner forever.
        Self.finalizeOrphanedToolBlocks(in: loadedUIMessages)
        let precacheTail = Self.coldLoadPrecacheTailMessages
        let precacheTargets = assistantMessages.count > precacheTail
            ? Array(assistantMessages.suffix(precacheTail))
            : assistantMessages
        richTextWarmupCoordinator.schedule(
            targets: precacheTargets,
            totalAssistantMessages: assistantMessages.count,
            tailLimit: precacheTail
        )
        if assistantMessages.count > precacheTail {
            logger.info("[SessionLoad] Phase 2b tail-limited: pre-cached \(precacheTargets.count)/\(assistantMessages.count) assistant messages (older ones render lazily on scroll)")
        }
    }

    /// R19.2 P2: the DISPLAY merge pass, extracted verbatim from `loadSession`'s
    /// Phase 2 loop. It folds raw rows into the `ChatMessage` array the list
    /// renders: continuation assistant rows append blocks, tool-result carriers
    /// fold into their open assistant turn, invisible user rows never break the
    /// chain, and every real user row starts a new bubble.
    ///
    /// `displayDrafts` is index-aligned with `rawMessages` and `nil` marks an
    /// internal bridge row (no UI row). History is NOT built here — the model
    /// transcript is `PreparedDisplayHistory.agentMessages`, complete and
    /// independent — which is exactly what lets the first screen be built from
    /// a bounded page without touching the model's context.
    ///
    /// Extracted so the paged and full paths are the same code, never two
    /// implementations that can drift.
    static func buildDisplayMessages(
        rawMessages: [RawMessage],
        displayDrafts: [ChatMessageDraft?],
        resolver: (MediaRef) -> URL,
        anchorIdForRawIndex: ((Int) -> UUID?)? = nil,
        idForRawIndex: ((Int) -> UUID?)? = nil
    ) -> [ChatMessage] {
        var loadedUIMessages: [ChatMessage] = []
        var currentAssistant: ChatMessage? = nil
        for (rawIndex, raw) in rawMessages.enumerated() {
            if raw.isInternalBridge {
                continue
            }

            if raw.role == .user && (raw.isToolResultOnly || raw.isInternalResultCarrier) {
                // Internal tool-result carriers can include a folded background
                // summary or system reminder. Keep them in history, never as a
                // user bubble.
                if let assistant = currentAssistant {
                    Self.applyToolResults(from: raw, to: assistant, mediaResolver: resolver)
                }
                continue
            }

            if raw.role == .assistant {
                if let assistant = currentAssistant {
                    guard rawIndex < displayDrafts.count,
                          let continuationDraft = displayDrafts[rawIndex] else { continue }
                    let continuation = continuationDraft.materialize()
                    logger.debug(Self.rawMergeDebugLine(raw: raw, continuation: continuation))
                    for block in continuation.blocks {
                        assistant.blocks.append(block)
                    }
                    if let usage = continuation.usage {
                        assistant.usage = usage
                        assistant.completedAt = continuation.completedAt
                    }
                    if continuation.error != nil {
                        logger.info("[ErrorPersist] reload: carrying error from so=\(raw.sortOrder) onto merged message")
                        assistant.error = continuation.error
                    } else if assistant.error != nil {
                        logger.info("[ErrorPersist] reload: clearing stale mid-run error at so=\(raw.sortOrder) — later assistant rows exist")
                        assistant.error = nil
                    }
                    assistant.lastSourceSortOrder = raw.sortOrder
                } else {
                    guard rawIndex < displayDrafts.count,
                          let firstDraft = displayDrafts[rawIndex] else { continue }
                    let msg = firstDraft.materialize(id: idForRawIndex?(rawIndex) ?? UUID())
                    msg.sourceSortOrder = raw.sortOrder
                    msg.lastSourceSortOrder = raw.sortOrder
                    msg.sourceMessageId = raw.id
                    currentAssistant = msg
                    loadedUIMessages.append(msg)
                }
                continue
            }

            // [T-invisible-user-row-merge] A user row that renders nothing (the
            // app's own mid-loop <system-reminder>) is not the user speaking;
            // skip it BEFORE the chain break so one agent run does not reload as
            // two messages.
            guard rawIndex < displayDrafts.count, let userDraft = displayDrafts[rawIndex] else { continue }
            let msg = userDraft.materialize(id: idForRawIndex?(rawIndex) ?? UUID())
            if msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               msg.attachments.isEmpty,
               msg.blocks.isEmpty {
                if let assistant = currentAssistant {
                    Self.applyToolResults(from: raw, to: assistant, mediaResolver: resolver)
                }
                continue
            }

            // Real user message — finalize any pending assistant and start fresh
            if currentAssistant != nil {
                let chainBreakBlocks = currentAssistant!.blocks.count
                let lastTextLen = currentAssistant!.blocks.last(where: { $0.kind == .text })?.content.count ?? -1
                logger.info("[BlocksLost] MERGE-CHAIN-BREAK at so=\(raw.sortOrder) userParts=\(raw.parts.count) isToolResultOnly=\(raw.isToolResultOnly) prevAssistantBlocks=\(chainBreakBlocks) prevLastTextLen=\(lastTextLen)")
            }
            currentAssistant = nil
            msg.sourceSortOrder = raw.sortOrder
            msg.lastSourceSortOrder = raw.sortOrder
            msg.sourceMessageId = raw.id
            // [T-edit-anchor-link] Bubble and entry come from the same row.
            if let anchorIdForRawIndex { msg.historyAnchorId = anchorIdForRawIndex(rawIndex) }
            loadedUIMessages.append(msg)
        }
        return loadedUIMessages
    }

    /// [T-ios-paused-badge-desync] Lightweight interrupted-loop tail check.
    /// Called from both `loadSession()` (full reload) and the SKIP-LOAD branch
    /// (cached VM re-enter) so the detail page's canResume/banner always
    /// matches the list's .paused badge.
    private func recheckCanResumeFromHistory() {
        guard let sessionId, !isProcessing, let lastEntry = agentHistory.last else { return }
        let isInterrupted: Bool
        if lastEntry.role == .user {
            let allToolResults = !lastEntry.parts.isEmpty && lastEntry.parts.allSatisfy {
                if case .toolResult = $0 { return true }; return false
            }
            let isContinueMessage = lastEntry.parts.count == 1 && {
                if case .text(let t) = lastEntry.parts.first,
                   t.contains("The user stopped the previous response") {
                    return true
                }
                return false
            }()
            // [T-ios-orphan-user-tail GH#262/#263] Third interrupted shape: a
            // plain-text user turn with NO reply after it at all.
            //
            // How it is produced: `send()` persists the user turn BEFORE the
            // request goes out (AIChatViewModel ~2645). If the process dies
            // between that write and the reply landing — iOS reclaiming a
            // backgrounded app is the reported case, `BG task grants: 0` — the
            // assistant side never reaches the store. And it cannot be
            // reconstructed later, because ChatStore.appendMessages drops any
            // assistant row with no echoable content (the ~2633 filter that
            // exists to avoid `400 content or tool_calls must be set`). The
            // same filter also swallows persistErrorInfo's empty-parts carrier
            // row, so an early network failure lands here too.
            //
            // The result is a tail that looks finished but never got a reply,
            // and — before this case existed — reported canResume=false: no
            // PAUSED badge, no Resume, and `retry()` bailing at its own
            // "last must be assistant" guard. The session had NO recovery
            // affordance at all and the user could only start a new chat.
            //
            // Deliberately the LAST clause: the two shapes above describe a
            // turn that was mid-flight, this one describes a turn that never
            // started. Ordering keeps their (more specific) logging and
            // semantics intact.
            //
            // False-positive safety — this must never fire on a turn that is
            // simply still waiting. Four independent gates already hold:
            //   1. `!isProcessing` (this function's guard) — send() sets it
            //      true at ~2424, BEFORE persisting the user row at ~2645, and
            //      only clears it in the task epilogue, so the entire in-flight
            //      window is excluded in-process.
            //   2. `SessionActivityTracker.isActive` (checked below) — covers a
            //      second VM observing a session another VM is driving.
            //   3. This function only runs from loadSession() / the SKIP-LOAD
            //      re-enter — never mid-stream.
            //   4. The list cell re-checks `!vm.isProcessing && !trackerActive`
            //      before drawing the banner (CollectionViewMessageListV3 ~1462).
            // A cold start after a kill satisfies all four precisely because
            // the process that was processing no longer exists.
            let isUnansweredUserTurn = !allToolResults && !isContinueMessage
            isInterrupted = allToolResults || isContinueMessage || isUnansweredUserTurn
        } else if lastEntry.role == .assistant {
            let hasToolUse = lastEntry.parts.contains {
                if case .toolUse = $0 { return true }; return false
            }
            // A deferred Continue replays AFTER this verdict. Clearing the
            // flag here makes its idle/canResume guard reject a genuine Stop.
            isInterrupted = hasToolUse || InterruptedTailPolicy.isStoppedText(lastEntry.parts) {
                if case .text(let value) = $0 { return value }; return nil
            }
        } else {
            isInterrupted = false
        }
        if isInterrupted {
            // [T-ios-session-status-mismatch] Cross-check the tracker before
            // declaring "interrupted" — a live loop's DB tail looks identical
            // to a stopped one.
            if SessionActivityTracker.shared.isActive(sessionId) {
                logger.info("[SessionLoad] \(sessionId.prefix(8)) — tail looks interrupted but tracker says active, skipping canResume=true")
            } else if UserAskCenter.shared.hasPendingAsk(inSession: sessionId) {
                // [T-user-ask] The tail is a user_ask waiting for its answer
                // (restored after a kill): the card resumes the run when it is
                // answered — a Resume button would only race it.
                logger.info("[SessionLoad] \(sessionId.prefix(8)) — tail is a pending user_ask, no Resume")
            } else if !canResume {
                // [T-ios-group-pause-badge-restamp] This is a RE-DETECTION of an
                // interruption that already happened (possibly days ago) — the
                // persisted tail still looks unfinished. It is not a new entry
                // into the paused state, so the badge must keep its original
                // entry timestamp; otherwise merely opening or cold-start
                // scanning an old chat resets the group card's 24h freshness
                // window and a long-stale pause flags its group forever.
                isRedetectingInterruptedTail = true
                defer { isRedetectingInterruptedTail = false }
                canResume = true
                if let lastAssistant = messages.last, lastAssistant.role == .assistant {
                    self.committedBlockCount = lastAssistant.blocks.count
                }
                logger.info("[SessionLoad] \(sessionId.prefix(8)) — detected interrupted agent loop, canResume=true, committedBlocks=\(self.committedBlockCount)")
            }
        } else if canResume {
            // Tail no longer looks interrupted (e.g. a normal turn completed
            // while the VM was cached) — clear canResume so the badge drops.
            canResume = false
            logger.info("[SessionLoad] \(sessionId.prefix(8)) — tail NOT interrupted, clearing stale canResume")
        }
    }

    /// R19.6 P2: interrupted-marker verdict from the canonical LAST PERSISTED
    /// remote row (tail query, one row).
    private static func interruptedVerdict(for raw: RawMessage) -> Bool {
        if raw.role == .user {
            let allToolResults = !raw.parts.isEmpty && raw.parts.allSatisfy {
                if case .toolResult = $0 { return true }; return false
            }
            let isContinueMessage = raw.parts.count == 1 && {
                if case .text(let t) = raw.parts.first {
                    return t.contains("The user stopped the previous response")
                }
                return false
            }()
            return InterruptedTailPolicy.isInterrupted(
                role: raw.role.rawValue,
                allToolResults: allToolResults,
                isContinueMessage: isContinueMessage,
                hasToolUse: false
            )
        }
        if raw.role == .assistant {
            let hasToolUse = raw.parts.contains {
                if case .toolUse = $0 { return true }; return false
            }
            let stoppedText = InterruptedTailPolicy.isStoppedText(raw.parts) {
                if case .text(let value) = $0 { return value }; return nil
            }
            return stoppedText || InterruptedTailPolicy.isInterrupted(
                role: raw.role.rawValue,
                allToolResults: false, isContinueMessage: false, hasToolUse: hasToolUse
            )
        }
        return false
    }

    /// R19.6 P2: derive canResume from the persisted tail row directly —
    /// independent of the bounded UI window and without awaiting the lazy
    /// full model history. Applies the SAME gates as the history-based path
    /// (live activity tracker, pending user_ask, re-detection stamp).
    private func recheckCanResumeFromPersistedTail(sessionId: String) async {
        guard self.sessionId == sessionId, !isProcessing, !isCompacting, !isTruncatingForRetry else { return }
        let bindingGeneration = sessionGeneration
        let loadGeneration = DisplayHistoryLoadTracker.shared.current(for: self)
        let device = remoteDeviceId
        let tail: RawMessage?
        if let deviceId = remoteDeviceId {
            tail = await ChatStore.shared.lastRemoteMessageRow(sessionId: sessionId, deviceId: deviceId)
        } else {
            tail = await ChatStore.shared.lastMessageRow(sessionId: sessionId)
        }
        guard self.sessionId == sessionId, sessionGeneration == bindingGeneration, remoteDeviceId == device,
              DisplayHistoryLoadTracker.shared.current(for: self) == loadGeneration,
              !isProcessing, !isCompacting, !isTruncatingForRetry else { return }
        let isInterrupted = tail.map { Self.interruptedVerdict(for: $0) } ?? false
        if isInterrupted {
            if SessionActivityTracker.shared.isActive(sessionId) {
                logger.info("[SessionLoad] \(sessionId.prefix(8)) — persisted tail looks interrupted but tracker says active, skipping canResume=true")
            } else if UserAskCenter.shared.hasPendingAsk(inSession: sessionId) {
                logger.info("[SessionLoad] \(sessionId.prefix(8)) — persisted tail is a pending user_ask, no Resume")
            } else if !canResume {
                isRedetectingInterruptedTail = true
                defer { isRedetectingInterruptedTail = false }
                canResume = true
                if let lastAssistant = messages.last, lastAssistant.role == .assistant {
                    self.committedBlockCount = lastAssistant.blocks.count
                }
                logger.info("[SessionLoad] \(sessionId.prefix(8)) — persisted tail interrupted, canResume=true, committedBlocks=\(self.committedBlockCount)")
            }
        } else if canResume {
            canResume = false
            logger.info("[SessionLoad] \(sessionId.prefix(8)) — persisted tail NOT interrupted, clearing stale canResume")
        }
    }

    /// Recover original file content for a file_write tool from persisted ToolUse input.
    private static func recoverFileWriteContent(for toolUseId: String, in messages: [RawMessage]) -> String? {
        for msg in messages {
            for part in msg.parts {
                if case .toolUse(let tu) = part, tu.toolUseId == toolUseId, tu.name == "file_write" {
                    guard let data = tu.input.data(using: .utf8),
                          let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let content = dict["content"] as? String else { return nil }
                    return content
                }
            }
        }
        return nil
    }

    /// Apply tool results from a tool-result RawMessage onto an assistant ChatMessage's tool blocks.
    private static func applyToolResults(from raw: RawMessage, to assistant: ChatMessage, mediaResolver: (MediaRef) -> URL) {
        let toolResults: [ToolResult] = raw.parts.compactMap {
            if case .toolResult(let tr) = $0 { return tr }
            return nil
        }

        // Find unapplied tool blocks (those still showing placeholder content)
        var resultIdx = 0
        for block in assistant.blocks {
            guard resultIdx < toolResults.count else { break }

            let isToolBlock: Bool
            switch block.kind {
            case .shellTool, .fileReadTool, .fileWriteTool, .fileEditTool, .browserTool, .readImageTool, .memoryTool, .delegateTool, .userAskTool:
                isToolBlock = true
            default:
                isToolBlock = false
            }
            guard isToolBlock else { continue }

            // A tool block "needs update" when its status is still a non-terminal
            // seed (running / streaming) set by toChatMessage for a tool_use whose
            // tool_result hasn't been applied yet. Terminal statuses (.success,
            // .failed, .cancelled) mean the block was already finalized by an
            // earlier apply pass and must not be overwritten.
            let needsUpdate: Bool = {
                guard let status = block.toolStatus else { return false }
                switch status {
                case .running, .streaming: return true
                case .success, .failed, .cancelled: return false
                }
            }()
            guard needsUpdate else { continue }

            let tr = toolResults[resultIdx]
            resultIdx += 1
            // [T-tool-title-reminder] The one-time title note is for the model;
            // never show it on the card.
            let visibleOutput = ToolTitleReminder.stripForDisplay(tr.output)

            switch block.kind {
            case .shellTool(let cmd):
                block.content = visibleOutput
            case .browserTool, .readImageTool:
                block.content = visibleOutput
                if let ref = tr.mediaRef {
                    block.imageFilePath = mediaResolver(ref).path
                }
            default:
                block.content = visibleOutput
            }
            // Prefer the explicit persisted status (distinguishes cancelled from failed);
            // fall back to the success bool for rows written before the status field existed.
            switch tr.status {
            case "cancelled":
                block.toolStatus = .cancelled
            case "failed":
                block.toolStatus = .failed(message: tr.output.components(separatedBy: "\n").first ?? "Failed")
            case "success":
                block.toolStatus = .success
            default:
                block.toolStatus = tr.success
                    ? .success
                    : .failed(message: tr.output.components(separatedBy: "\n").first ?? "Failed")
            }

            // [T-tool-duration-restore] Restore the capsule's execution time from
            // the persisted snapshot. The live path stores it on the block
            // (AIChatViewModel+ConcurrentTools), and ToolSnapshot.duration is
            // persisted (ChatStore), but reload never copied it back — so the
            // capsule's "耗时" vanished after a session reload. Seed it here, on
            // the same finalize pass that sets status, so it survives reload.
            if let dur = tr.snapshot?.duration {
                block.toolDuration = dur
            }
        }
    }

    /// Lazily create a session on first message send (draft mode).
    func ensureSession() async {
        guard sessionId == nil else { return }
        await ensureSessionReturningId()
    }

    /// Model presentation can follow a private selection without treating
    /// the unsent draft as a persisted session or losing draft defaults.
    var modelSelectionSessionId: String? {
        if let sessionId { return sessionId }
        guard r20BurnEnabled, ProviderConfigStore.shared.binding(for: r20DraftIdentity) != nil else { return nil }
        return r20DraftIdentity
    }

    /// Capture the owner when presenting a picker. An old sheet must not
    /// bind a retired UUID, a replacement draft or a newly ordinary chat.
    func modelPickerResolver() -> @MainActor () async -> String? {
        let owner = r20BurnRecord?.handle
        let wasPrivate = r20WillUsePrivateStorage
        let generation = sessionGeneration
        return { [weak self] in
            guard let self, !Task.isCancelled, self.sessionGeneration == generation,
                  self.r20WillUsePrivateStorage == wasPrivate else { return nil }
            if wasPrivate {
                guard let owner, self.r20BurnRecord?.handle == owner,
                      SessionGenerationStore.shared.isCurrent(owner),
                      self.r20BurnRecord?.isExpired(at: Date()) == false,
                      !self.r21PurgeInProgress, !self.r22KeepingChat,
                      self.r20Domain == .ephemeral ? self.r20CanCommit(owner) : self.r20DraftIdentity == owner.id
                else { return nil }
            }
            return await self.ensureSessionReturningId()
        }
    }

    /// Returns the private routing key or creates an ordinary session.
    @discardableResult
    func ensureSessionReturningId() async -> String {
        if r20WillUsePrivateStorage {
            let id = sessionId ?? r20DraftIdentity
            ProviderConfigStore.shared.registerPrivateRoute(id, draft: sessionId == nil ? self : nil)
            return id
        }
        if let sid = sessionId {
            logger.info("🔑DRAFT [vm=\(self.vmInstanceId)] ensureSession already has sessionId=\(sid)")
            return sid
        }
        let model = selectedModel
        let initialMemory = sessionMemoryEnabled
        let draftOwner = r20SessionHandle
        let session = await ChatStore.shared.createSession(modelId: model.id, source: sessionSource, memoryEnabled: initialMemory)
        MemoryInjectionPolicy.moveDraftOverrides(from: draftMemoryScope, to: session.id)
        r29soul41PromoteDraftSoul(to: session.id, owner: draftOwner)
        sessionId = session.id
        // A newly created store has no earlier pages. The draft already owns
        // its entire history, including any Stop text not yet flushed to disk.
        // Do not start a competing full DB reload on the first Continue tap.
        // Existing sessions still take the ordinary bounded/lazy load path.
        LazyModelHistoryRegistry.shared.resetCleared(
            for: self, sessionId: session.id, generation: DisplayHistoryLoadTracker.shared.current(for: self)
        )
        memoryPreferenceOwner = session.id
        if sessionMemoryEnabled != initialMemory {
            await ChatStore.shared.setMemoryEnabled(sessionId: session.id, enabled: sessionMemoryEnabled)
        }
        // [T-minisurl-wrong-active-session] No Self.activeSessionId write:
        // drafts are also created by non-UI flows (chat.prompt RPC, share
        // extension, App Intents), and stealing the frontmost pointer from
        // here broke minis:// resolution for the session the user was
        // actually viewing. The on-screen draft case is covered by
        // AIChatView's `.onChange(of: vm.sessionId)`.
        // Tracker migration: if this vm was marked active under its draftId,
        // swap that entry to the real session id. draftId is kept on the vm
        // itself (sidebar UX still references it until the proxy row is
        // replaced), but the tracker should no longer key off the draftId —
        // otherwise a second send() would re-insert the draftId alongside the
        // real id and setInactive may miss one on the way back.
        //
        // We also register a draftId→realId alias so sidebar rows that still
        // identify themselves by draftId (the `displaySessions` proxy in
        // ContentView+SidebarGrouping.swift keeps the draft tag to preserve List(selection:)
        // across the migration) can still query `isActive(draftId)` and get
        // the current running state of the real session underneath. Alias is
        // cleared in the $isProcessing sink's inactive branch.
        if isProcessing {
            let src = "vm=\(vmInstanceId) ensureSession draft=\(draftId ?? "nil")→real"
            SessionActivityTracker.shared.setActive(session.id, source: src)
            if let did = draftId {
                SessionActivityTracker.shared.setDraftAlias(draft: did, real: session.id)
                SessionActivityTracker.shared.setInactive(did, source: src + " (migrate off draftId)")
            }
        }
        // [T-first-msg-thinking-level-clobber] The user may have set a temporary
        // per-session thinking level before ever sending (a new, not-yet-
        // persisted session). Flush it into the session config NOW, and remember
        // whether it wrote a real override — createInitialBinding below seeds the
        // group's default thinking level, which would otherwise overwrite the
        // user's pick on the very first send.
        let userSetThinkingLevel = flushPendingThinkingLevel()
        // Cache this draft VM now that it has a session ID
        ViewModelCache.shared.cacheDraft(self, sessionId: session.id)
        logger.info("🔑DRAFT [vm=\(self.vmInstanceId)] ensureSession CREATED sessionId=\(session.id) draftId=\(self.draftId ?? "nil")")
        mountMinis(for: session.id)

        // Create initial session binding from default group → last-used → latest
        // provider + latest text model. See createInitialBinding doc for the
        // 3-tier fallback chain.
        await createInitialBinding(for: session.id, preserveThinkingLevel: userSetThinkingLevel)

        // Notify sidebar to replace placeholder with the real session.
        // Include draftId so the receiver can verify this came from the active draft.
        var userInfo: [String: String] = [:]
        if let draftId { userInfo["draftId"] = draftId }
        NotificationCenter.default.post(name: .sessionDidCreate, object: session.id, userInfo: userInfo)

        return session.id
    }

    /// Ensure a SessionModelBinding exists for an already-persisted session
    /// (typically one loaded via iCloud sync). Idempotent: returns immediately
    /// if a binding is already present in the store. When building a new
    /// binding, prefer routing to the default group's member that matches the
    /// session's cached modelId — that way "open a synced session" converges
    /// to exactly the same routing as "switch model and re-pick the same one"
    /// (which is the user-observed workaround for the OAuth-routing bug).
    func ensureSessionBindingFromDefaults(sessionId: String) {
        let store = ProviderConfigStore.shared
        guard store.binding(for: sessionId) == nil else { return }
        guard let groupId = store.defaultPrimaryGroupId,
              let group = store.group(for: groupId) else {
            logger.info("🔀ENSURE binding skip: no default primary group for session=\(sessionId)")
            return
        }

        // Prefer a group member whose model.id matches the session's cached
        // modelId — this is the "synced session sticks to its model" path.
        // Fall back to the group's normal resolve if no match (rare: the
        // model the synced session used isn't in this device's default
        // group anymore).
        var resolvedEntryId: String? = nil
        if !cachedSessionModelId.isEmpty {
            for eid in group.memberEntryIds {
                guard let entry = store.entry(for: eid), !entry.isHidden,
                      entry.model.id == cachedSessionModelId else { continue }
                // [T-disabled-provider-via-group-ios] Don't stick to the cached
                // model if its provider instance has been disabled (or lost its
                // credential). Skipping it here lets the fallback below pick an
                // available member instead of binding to a disabled provider —
                // matching ModelGroupRouter.availableEntryIds (GitHub #34 / #563).
                guard let instance = store.instance(for: entry.providerInstanceId),
                      instance.isEnabled, instance.hasAnyCredential else { continue }
                resolvedEntryId = eid
                break
            }
        }
        if resolvedEntryId == nil {
            resolvedEntryId = ModelGroupRouter.resolve(group: group, sessionId: sessionId, store: store)
        }
        guard let entryId = resolvedEntryId else {
            logger.info("🔀ENSURE binding skip: no resolvable entry in default group for session=\(sessionId)")
            return
        }

        let primarySource = SessionModelSource.group(groupId: groupId, resolvedEntryId: entryId)

        var subSource: SessionModelSource? = nil
        if let subGroupId = store.defaultSubGroupId,
           let subGroup = store.group(for: subGroupId),
           let subEntryId = ModelGroupRouter.resolve(group: subGroup, sessionId: sessionId, store: store) {
            subSource = .group(groupId: subGroupId, resolvedEntryId: subEntryId)
        }

        let binding = SessionModelBinding(
            sessionId: sessionId,
            primarySource: primarySource,
            subModelSource: subSource
        )
        store.setBinding(binding, for: sessionId)
        applyGroupSessionDefaults(group: group, sessionId: sessionId)
        logger.info("🔀ENSURE binding created for synced session=\(sessionId): group=\(groupId) entry=\(entryId) (cachedModelId=\(self.cachedSessionModelId))")
    }

    /// Create a SessionModelBinding for a newly created session.
    ///
    /// [T-newchat-default-model-fallback-ios] Three-tier fallback chain so a
    /// fresh session always lands on a sensible, working model entry even
    /// when the user hasn't configured a default group yet (or the configured
    /// default group is empty):
    ///
    ///   1. **Default group** — if `defaultPrimaryGroupId` is set AND the
    ///      group resolves to at least one available (enabled + credentialed,
    ///      non-hidden) member, use it. Existing behaviour — unchanged.
    ///   2. **Last-used model** — read the most recently updated session via
    ///      `ChatStore.listSessions()` (skipping the one we just created and
    ///      any whose modelId no longer maps to a usable entry on this
    ///      device). Bind to that entry as `.directEntry(...)`. Implicit
    ///      "last-used" — no separate persistence column needed because the
    ///      session row's `modelId` already records the user's choice.
    ///   3. **Latest provider + latest text model** — when no usable
    ///      precedent session exists (clean install with one provider just
    ///      added), pick the newest enabled+credentialed `ProviderInstance`
    ///      (last in `store.instances`), then within that instance pick the
    ///      newest non-hidden text-output model (last in its `modelEntries`
    ///      filter). Image / audio / video output models are excluded so
    ///      "send a message" works out of the box.
    ///
    /// Every decision point logs under `[NewSessionDefault]` so a no-binding
    /// regression can be diagnosed from the daily log alone.
    /// - Parameter preserveThinkingLevel: when true, a per-session thinking
    ///   level the user already set (flushed just before this call) is kept —
    ///   the bound group's default thinking level is NOT seeded over it.
    ///   [T-first-msg-thinking-level-clobber]
    private func createInitialBinding(for sessionId: String, preserveThinkingLevel: Bool = false) async {
        let store = ProviderConfigStore.shared

        // [T-opt-freeze] Freeze the resolved model-optimisation mode into this
        // session's inference config as the last step of session creation.
        // `defer` covers every exit below (all four tiers, including the final
        // "no binding" fall-through) with one call; `resolvedModelID` is filled
        // in by whichever tier wins, and stays nil when nothing resolved (the
        // freeze then records the global mode, which is the same answer
        // `isOptimized(for: nil)` gives).
        var resolvedModelID: String?
        defer { ModelOptimizationSettings.freeze(for: sessionId, modelID: resolvedModelID) }
        // [T-tool-loading-mode] Pin the tool-loading mode now, not on the first
        // request: the mode changes both the tools array and the system prompt,
        // so an already-running conversation must never pick up a later
        // Settings change. A defer covers every tier below (explicit group,
        // default group, direct entry, no-provider), and is idempotent.
        defer { ToolLoadingSettings.freeze(for: sessionId, isHelper: isHelper) }

        // Tier 0 — explicit group from long-press FAB.
        let overrideGroupId = initialGroupId
        // Tier 1 — default group (current behaviour).
        if let groupId = overrideGroupId ?? store.defaultPrimaryGroupId,
           let group = store.group(for: groupId),
           let entryId = ModelGroupRouter.resolve(group: group, sessionId: sessionId, store: store) {
            let primarySource = SessionModelSource.group(groupId: groupId, resolvedEntryId: entryId)
            resolvedModelID = store.entry(for: entryId)?.model.id

            // Resolve sub source
            var subSource: SessionModelSource? = nil
            if let subGroupId = store.defaultSubGroupId,
               let subGroup = store.group(for: subGroupId),
               let subEntryId = ModelGroupRouter.resolve(group: subGroup, sessionId: sessionId, store: store) {
                subSource = .group(groupId: subGroupId, resolvedEntryId: subEntryId)
            }

            let binding = SessionModelBinding(
                sessionId: sessionId,
                primarySource: primarySource,
                subModelSource: subSource
            )
            store.setBinding(binding, for: sessionId)

            // Apply group session defaults (thinking level + context limit).
            // [T-first-msg-thinking-level-clobber] Skip the thinking-level seed
            // when the user already picked one for this session pre-send.
            applyGroupSessionDefaults(group: group, sessionId: sessionId,
                                      preserveThinkingLevel: preserveThinkingLevel)

            // Fix session model_id to match the actually resolved model (not the hardcoded default)
            if let entry = store.entry(for: entryId) {
                Task { await ChatStore.shared.updateSessionModelId(sessionId, modelId: entry.model.id) }
                let tierTag = overrideGroupId != nil ? "tier=0 longpress-group" : "tier=1 default-group"
                logger.info("[NewSessionDefault] \(tierTag) sid=\(sessionId.prefix(8)) groupId=\(groupId.prefix(8)) entry=\(entryId.prefix(8)) modelId=\(entry.model.id)")
            } else {
                let tierTag = overrideGroupId != nil ? "tier=0 longpress-group" : "tier=1 default-group"
                logger.info("[NewSessionDefault] \(tierTag) sid=\(sessionId.prefix(8)) groupId=\(groupId.prefix(8)) entry=\(entryId.prefix(8)) (entry missing in store)")
            }
            return
        }

        logger.info("[NewSessionDefault] tier=1 default-group MISS sid=\(sessionId.prefix(8)) defaultGroupId=\(store.defaultPrimaryGroupId?.prefix(8) ?? "nil") — falling through to tier=2 last-used")

        // Tier 2 — last-used model: walk recent sessions, take the first
        // whose modelId still maps to a usable entry on this device. Skip
        // the freshly-created session we're binding for.
        if let entry = await Self.resolveLastUsedEntry(excludingSessionId: sessionId, store: store) {
            resolvedModelID = entry.model.id
            let source = SessionModelSource.directEntry(modelEntryId: entry.id)
            let binding = SessionModelBinding(
                sessionId: sessionId,
                primarySource: source,
                subModelSource: nil
            )
            store.setBinding(binding, for: sessionId)
            Task { await ChatStore.shared.updateSessionModelId(sessionId, modelId: entry.model.id) }
            logger.info("[NewSessionDefault] tier=2 last-used sid=\(sessionId.prefix(8)) entry=\(entry.id.prefix(8)) modelId=\(entry.model.id) provider=\(entry.providerInstanceId.prefix(8))")
            return
        }

        logger.info("[NewSessionDefault] tier=2 last-used MISS sid=\(sessionId.prefix(8)) — no recent session whose modelId still resolves to a usable entry; falling through to tier=3 latest-provider")

        // Tier 3 — latest provider + latest text-output model.
        if let entry = Self.resolveLatestProviderTextEntry(store: store) {
            resolvedModelID = entry.model.id
            let source = SessionModelSource.directEntry(modelEntryId: entry.id)
            let binding = SessionModelBinding(
                sessionId: sessionId,
                primarySource: source,
                subModelSource: nil
            )
            store.setBinding(binding, for: sessionId)
            Task { await ChatStore.shared.updateSessionModelId(sessionId, modelId: entry.model.id) }
            logger.info("[NewSessionDefault] tier=3 latest-provider sid=\(sessionId.prefix(8)) entry=\(entry.id.prefix(8)) modelId=\(entry.model.id) provider=\(entry.providerInstanceId.prefix(8))")
            return
        }

        logger.warning("[NewSessionDefault] tier=3 latest-provider MISS sid=\(sessionId.prefix(8)) — no enabled+credentialed provider with a usable text model; session left without binding (resolveCurrentEntry will fall back to global config)")
    }

    /// Read-only preview: use the very same three tiers as a normal new chat.
    /// No binding, model optimization freeze, or session creation from Settings.
    /// A load-balanced group may select another member for a real session id.
    static func contextDefaultPreview(store: ProviderConfigStore) async -> AutoCompactSetting.Preview? {
        guard let resolved = await defaultEntryPreview(store: store) else { return nil }
        let model = resolved.entry.model
        return .init(name: model.displayName, native: model.contextWindowTokens, groupLimit: resolved.limit)
    }

    static func defaultEntryPreview(store: ProviderConfigStore) async -> (entry: ModelEntry, limit: Int?)? {
        if let id = store.defaultPrimaryGroupId, let group = store.group(for: id),
           let entryID = ModelGroupRouter.resolve(group: group, sessionId: "__resolve__", store: store),
           let entry = store.entry(for: entryID) {
            return (entry, group.contextLimitTokens)
        }
        let recent = await resolveLastUsedEntry(excludingSessionId: "", store: store)
        guard !Task.isCancelled, let entry = recent ?? resolveLatestProviderTextEntry(store: store) else { return nil }
        return (entry, nil)
    }

    /// [T-newchat-default-model-fallback-ios] Tier-2 helper: scan the most
    /// recent sessions and return the first ModelEntry on this device that
    /// matches one of their stored `modelId`s and is currently usable
    /// (enabled instance + credential + not hidden).
    ///
    /// Scans up to 20 sessions — far past the typical "last 1-2" the
    /// fallback usually finds, but cheap and bounded for the edge case
    /// where the few most-recent sessions all used a model the user has
    /// since removed.
    private static func resolveLastUsedEntry(excludingSessionId: String, store: ProviderConfigStore) async -> ModelEntry? {
        // [T-child-session-leak] Agent child sessions run on whatever tier the
        // parent chose for them (often the Sub group); they are not a signal
        // for "the model the user last picked".
        let recents = await ChatStore.shared.listSessions().filter { !$0.isChild }
        let scanLimit = 20
        var scanned = 0
        for session in recents {
            if scanned >= scanLimit { break }
            if session.id == excludingSessionId { continue }
            let mid = session.modelId
            scanned += 1
            // Find ALL entries on this device matching the recorded modelId,
            // then prefer one whose instance is currently usable.
            let candidates = store.modelEntries.filter { entry in
                entry.model.id == mid && !entry.isHidden
            }
            if candidates.isEmpty { continue }
            if let usable = candidates.first(where: { entry in
                guard let inst = store.instance(for: entry.providerInstanceId) else { return false }
                return inst.isEnabled && inst.hasAnyCredential
            }) {
                logger.info("[NewSessionDefault] last-used scan: sourceSession=\(session.id.prefix(8)) modelId=\(mid) → entry=\(usable.id.prefix(8)) provider=\(usable.providerInstanceId.prefix(8)) (scanned=\(scanned))")
                return usable
            }
            // Match existed but isn't usable on this device — keep scanning
            // earlier sessions rather than binding to a disabled provider.
            logger.info("[NewSessionDefault] last-used scan: sourceSession=\(session.id.prefix(8)) modelId=\(mid) matched \(candidates.count) entries but none usable (instance disabled or no credential) — continuing scan")
        }
        logger.info("[NewSessionDefault] last-used scan: exhausted (scanned=\(scanned)/\(recents.count)) — no usable match")
        return nil
    }

    /// [T-newchat-default-model-fallback-ios] Tier-3 helper: pick the newest
    /// enabled+credentialed provider instance and within it the newest
    /// non-hidden text-output model entry.
    ///
    /// "Newest" = last position in the in-memory array (instances/entries
    /// are appended on add, so the tail is the most recent addition).
    /// Text-output is determined by `modalityOverride`: an entry is treated
    /// as text-capable unless its modalityOverride is explicitly one of the
    /// pure non-text output modalities (imageOutput / audioOutput /
    /// videoOutput) — same logic as the picker's `nonTextOutputLabel`. A
    /// nil modalityOverride is assumed text-capable, matching the picker.
    private static func resolveLatestProviderTextEntry(store: ProviderConfigStore) -> ModelEntry? {
        // Walk providers newest-first.
        for instance in store.instances.reversed() {
            guard instance.isEnabled, instance.hasAnyCredential else {
                logger.info("[NewSessionDefault] latest-provider scan: skip instance=\(instance.label) (enabled=\(instance.isEnabled) hasCredential=\(instance.hasAnyCredential))")
                continue
            }
            let entries = store.modelEntries.filter { e in
                e.providerInstanceId == instance.id && !e.isHidden && isTextOutputModel(e.model)
            }
            guard let chosen = entries.last else {
                logger.info("[NewSessionDefault] latest-provider scan: instance=\(instance.label) has no usable text-output entries")
                continue
            }
            logger.info("[NewSessionDefault] latest-provider scan: picked instance=\(instance.label) entry=\(chosen.id.prefix(8)) modelId=\(chosen.model.id) (textEntriesInInstance=\(entries.count))")
            return chosen
        }
        return nil
    }

    /// [T-newchat-default-model-fallback-ios] True when `model` produces text
    /// output — i.e. NOT a pure image / audio / video generation model. Used
    /// by the tier-3 fallback to exclude `gpt-image-2`, TTS models, etc.
    /// from auto-selection on a fresh install. nil modalityOverride = assume
    /// text (most models don't override, and historically text-output is the
    /// default for chat models).
    private static func isTextOutputModel(_ model: LLMModel) -> Bool {
        guard let modality = model.modalityOverride else { return true }
        if modality.contains(.imageOutput) { return false }
        if modality.contains(.audioOutput) { return false }
        if modality.contains(.videoOutput) { return false }
        return true
    }

    /// Apply a ModelGroup's session defaults (thinking level) to the given session.
    /// The group's context limit is no longer mirrored here — effectiveContextWindow
    /// reads it live from the bound group on every capacity check, so it stays
    /// current when the group (or the model's context window) is edited mid-session.
    /// - Parameter preserveThinkingLevel: when true, the caller has already
    ///   written a user-chosen thinking level for this session, so don't seed
    ///   the group default over it. [T-first-msg-thinking-level-clobber]
    private func applyGroupSessionDefaults(group: ModelGroup, sessionId: String,
                                           preserveThinkingLevel: Bool = false) {
        let store = ProviderConfigStore.shared
        // Apply default thinking level (unless the user set one pre-send).
        if !preserveThinkingLevel, let thinkLevel = group.defaultThinkingLevel {
            var cfg = store.inferenceConfig(for: sessionId) ?? SessionInferenceConfig()
            cfg.thinkingLevel = thinkLevel
            store.setInferenceConfig(cfg, for: sessionId)
        }
    }

    /// Persist an AgentMessage to the database as a RawMessage.
    /// Build a RawMessage from an AgentMessage without persisting it.
    /// [T-token-attribution-snapshot] `modelEntryId` identifies the entry that
    /// ACTUALLY served this turn, and must be supplied by the caller from the
    /// send loop's `activeEntryId` — the value failover reassigns when it moves
    /// to a backup model.
    ///
    /// Do NOT resolve it here from the session or from `selectedModel`: by the
    /// time a turn is persisted the session may already point somewhere else,
    /// which is the exact defect the snapshot exists to remove. nil simply
    /// leaves the row unattributed (rendered as "estimated") rather than
    /// recording a guess.
    /// [T-paste-single-split] `pastedParts` maps an expanded model text (as it
    /// appears in the AgentMessage's `.text` part) to the compact
    /// `.text`/`.mediaRef` run that `parts_json` should store instead — built
    /// by `consumePastedDraft` at the draft→message boundary and passed
    /// through by the three user-message persist sites. Persistence cannot
    /// re-derive this itself: by the time we get here the literal is gone from
    /// the text and the buffer entry is consumed.
    func buildRawMessage(_ msg: AgentMessage, tokenUsage: TokenUsage? = nil, snapshots: [String: (toolName: String, snapshot: ToolSnapshot)] = [:], thoughtSignatures: [String: String] = [:], reasoningContent: String? = nil, streamInterruptCount: Int = 0, toolStatuses: [String: String] = [:], modelEntryId: String? = nil, pastedParts: [String: [ContentPart]] = [:], expectedSession: SessionHandle? = nil, reservedID: String? = nil) async -> RawMessage? {
        if let expectedSession {
            guard r20CanCommit(expectedSession) else { return nil }
        } else {
            await ensureSession()
        }
        guard let sessionId else { return nil }
        let handle = r20SessionHandle
        if let expectedSession, handle.domain != expectedSession.domain || handle.id != expectedSession.id { return nil }
        let r20Store = r20StoreForCurrentDomain()
        let targetSession = sessionId
        let r20Lease = r20SessionHandle
        guard r20Store != nil,
              r20Lease.domain == .persistent || r20CanCommit(r20Lease),
              r20Lease.domain == .persistent || r20LeasedEphemeralStore === r20Store else { return nil }

        let parts = await Self.storedParts(for: msg, sessionId: targetSession, snapshots: snapshots,
                                           thoughtSignatures: thoughtSignatures, toolStatuses: toolStatuses,
                                           pastedParts: pastedParts,
                                           store: r20Store ?? ChatStore.shared)

        let storedUsage: StoredTokenUsage? = tokenUsage.map {
            StoredTokenUsage(
                inputTokens: $0.inputTokens, outputTokens: $0.outputTokens,
                cacheCreationTokens: $0.cacheCreationTokens, cacheReadTokens: $0.cacheReadTokens,
                latestContextTokens: $0.latestContextTokens,
                estimatedRequestTokens: $0.estimatedRequestTokens > 0 ? $0.estimatedRequestTokens : nil,
                estimatedFixedTokens: $0.estimatedFixedTokens > 0 ? $0.estimatedFixedTokens : nil,
                calibrationModelId: $0.estimatedRequestTokens > 0 ? $0.calibrationModelId : nil,
                estimatorVersion: $0.estimatedRequestTokens > 0 && $0.estimatorVersion > 0 ? $0.estimatorVersion : nil
            )
        }

        if let expectedSession, !r20CanCommit(expectedSession) { return nil }
        var raw = RawMessage(
            id: reservedID ?? UUID().uuidString, sessionId: targetSession,
            role: msg.role == .user ? .user : .assistant,
            parts: parts, createdAt: Date(), tokenUsage: storedUsage,
            reasoningContent: reasoningContent ?? msg.reasoningContent,
            streamInterruptCount: streamInterruptCount
        )
        // [T-responses-echo-persist] Carry the native reasoning head to disk.
        // Taken off the AgentMessage itself, so every persist site gets it
        // without a new parameter. Bound opaque items remain device-local.
        raw.reasoningEchoJSON = msg.reasoningEcho?.persistableJSON
        // [T-token-attribution-snapshot] Resolved from the entry the caller
        // says served this turn — the provider TYPE is stored as its rawValue
        // so grouping never depends on a localized display string.
        if let eid = modelEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
            raw.modelId = entry.model.id
            raw.modelDisplayName = entry.model.displayName
            raw.providerType = ProviderConfigStore.shared
                .instance(for: entry.providerInstanceId)?.providerType.rawValue
            raw.providerInstanceId = entry.providerInstanceId
        }
        return raw
    }

    /// [T-ctx-builder] The AgentMessage -> stored parts step of buildRawMessage,
    /// moved verbatim: what a message turns into on disk (user images saved as
    /// media through `store`, tool images as snapshot refs, pasted text as its
    /// stored parts). The reload half is RawMessage.toAgentMessage. No
    /// behaviour change.
    static func storedParts(for msg: AgentMessage, sessionId: String,
                            snapshots: [String: (toolName: String, snapshot: ToolSnapshot)] = [:],
                            thoughtSignatures: [String: String] = [:], toolStatuses: [String: String] = [:],
                            pastedParts: [String: [ContentPart]] = [:],
                            store: ChatStore = .shared) async -> [ContentPart] {
        var parts: [ContentPart] = []
        for part in msg.parts {
            switch part {
            case .text(let s):
                // [T-paste-single-split] A user text that came from a pasted
                // draft is stored as the compact `.text`/`.mediaRef` run built
                // at the split, so `parts_json` never carries the full blob and
                // the bubble never has to typeset it.
                if let stored = pastedParts[s] {
                    parts.append(contentsOf: stored)
                } else {
                    parts.append(.text(s))
                }
            case .toolUse(let id, let name, let input, _):
                let inputJSON: String
                if let data = try? JSONSerialization.data(withJSONObject: input),
                   let str = String(data: data, encoding: .utf8) {
                    inputJSON = str
                } else {
                    inputJSON = "{}"
                }
                parts.append(.toolUse(ToolUse(
                    toolUseId: id, name: name, input: inputJSON,
                    description: input["tool_title"] as? String,
                    thoughtSignature: thoughtSignatures[id]
                )))
            case .toolResult(let id, let name, let content, let isError, let imgData, _, let pageURL, _, _):
                _ = name // name stored only in toolUse
                let snap = snapshots[id]?.snapshot
                let mediaRef = Self.toolResultMediaRef(imageData: imgData, snapshot: snap)
                let truncatedURL = pageURL.map { ToolResult.truncateURL($0) }
                let statusStr = toolStatuses[id] ?? (isError ? "failed" : "success")
                parts.append(.toolResult(ToolResult(
                    toolUseId: id, output: content, success: !isError, mediaRef: mediaRef, snapshot: snap, pageURL: truncatedURL, status: statusStr
                )))
            case .imageData(let data, let mimeType, let linuxPath):
                let ref = await Self.persistedUserImageRef(data: data, mimeType: mimeType, sessionId: sessionId, linuxPath: linuxPath,
                                                           store: store)
                parts.append(.mediaRef(ref))
            }
        }
        return parts
    }

    /// Phase B: Return the LLM-facing view of agentHistory.
    ///
    /// If there is a cached latest compact marker, return:
    ///   [summary] + agentHistory[firstKeptIdx...]
    /// where firstKeptIdx is the position of the message whose dbMessageId
    /// matches marker.firstKeptMessageId.
    ///
    /// If the marker can't be resolved (stale / missing id), fall back to returning
    /// the full agentHistory — safer to over-inform the LLM than to under-inform.
    ///
    /// This is the single entry point all LLM context builders must go through.
    /// [T-ios-empty-after-toolresult-reminder] True when the most recent
    /// message in the effective (about-to-be-sent) history ends with a tool
    /// result — i.e. the model owes us a follow-up (new tool call or a text
    /// answer). Used to decide whether an empty server response warrants the
    /// one-shot reminder retry.
    func lastEffectiveMessageIsToolResult() -> Bool {
        guard let last = effectiveAgentHistoryUncounted().last else { return false }
        return last.parts.contains { if case .toolResult = $0 { return true }; return false }
    }

    /// [T-ios-callback-tail-empty-turn] True when the history ends on a
    /// sub-agent callback that carries no follow-up instruction.
    ///
    /// `<agent_callback kind="finished">` is delivered as a USER message
    /// (AgentCallback.swift) and auto-starts a parent turn via
    /// `AgentJobRegistry.runThen` → `submitProgrammaticPrompt`. The tail is
    /// then a completion report and nothing else — no question, no task — and
    /// GPT-5.6 Terra over Codex OAuth answers that ~70% of the time with one
    /// round of empty reasoning and a stop: no text, no tool call. The user
    /// sees the run end for no reason, and Retry re-sends the identical
    /// history, so it usually stalls again.
    ///
    /// Same "the model owes us a follow-up" situation as a dangling tool
    /// result, so it earns the same one-shot reminder — the tool-result
    /// predicate above simply never matched it, because a callback's parts are
    /// `.text`, never `.toolResult`.
    ///
    /// A callback followed by real user text is NOT this case: the user has
    /// given the model something to do, and an empty answer to that is an
    /// ordinary empty response.
    func lastEffectiveMessageIsBareAgentCallback() -> Bool {
        guard let last = effectiveAgentHistoryUncounted().last, last.role == .user else { return false }
        var sawCallback = false
        for part in last.parts {
            switch part {
            case .text(let t):
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                // Any non-callback text means the turn has a real instruction.
                guard AgentCallback.isCallbackText(trimmed) else { return false }
                sawCallback = true
            default:
                // A tool result / image / anything else is a different tail
                // shape; the tool-result path owns those.
                return false
            }
        }
        return sawCallback
    }

    /// [T-ios-empty-after-toolresult-reminder] Returns the effective history
    /// with a `<system-reminder>` appended to the LAST tool result's text
    /// content, nudging the model to actually produce output after a tool
    /// result. In-flight only — never persisted, so the DB / reload path is
    /// unchanged; the reminder exists solely on the single retry request.
    func historyWithEmptyToolResultReminder() -> [AgentMessage] {
        var history = effectiveAgentHistory()
        guard let lastIdx = history.indices.last else { return history }
        let reminder = "\n\n<system-reminder>The previous response was empty. A tool result was just provided and you MUST continue: respond with the next tool call(s) if more work is needed, or a final text answer for the user. Do not return an empty response.</system-reminder>"
        // Append to the last text-bearing tool result part; fall back to the
        // last tool result of any kind.
        var parts = history[lastIdx].parts
        if let partIdx = parts.indices.last(where: {
            if case .toolResult = parts[$0] { return true }; return false
        }) {
            if case let .toolResult(id, name, content, isError, imageData, imageMimeType, pageURL, imageLinuxPath, isReadback) = parts[partIdx] {
                parts[partIdx] = .toolResult(
                    id: id, name: name, content: content + reminder, isError: isError,
                    imageData: imageData, imageMimeType: imageMimeType,
                    // [T-offload-readback-loop] Carry the flag across the
                    // rebuild. Appending a reminder must not launder a
                    // read-back into a fresh offload candidate.
                    pageURL: pageURL, imageLinuxPath: imageLinuxPath,
                    isOffloadReadback: isReadback
                )
                history[lastIdx] = AgentMessage(
                    role: history[lastIdx].role,
                    parts: parts,
                    isInterrupted: history[lastIdx].isInterrupted,
                    reasoningContent: history[lastIdx].reasoningContent,
                    reasoningEcho: history[lastIdx].reasoningEcho,
                    dbMessageId: history[lastIdx].dbMessageId
                )
            }
        }
        return history
    }

    /// [T-ios-callback-tail-empty-turn] Same one-shot nudge as
    /// `historyWithEmptyToolResultReminder`, for the other tail shape that
    /// leaves the model owing a reply: a bare `<agent_callback>` completion
    /// report with no instruction after it.
    ///
    /// The reminder is worded for THIS situation rather than reusing the
    /// tool-result text: "a tool result was just provided" would be a false
    /// statement here, and the useful nudge is different — the parent is meant
    /// to act on a sub-agent's result (report it, use it, or delegate the next
    /// step), not to continue its own tool chain.
    ///
    /// In-flight only, never persisted: the reminder exists solely on the
    /// single retry request, exactly like the tool-result variant.
    func historyWithEmptyCallbackReminder() -> [AgentMessage] {
        var history = effectiveAgentHistory()
        guard let lastIdx = history.indices.last else { return history }
        let reminder = "\n\n<system-reminder>The previous response was empty. The message above is a sub agent's completion report, delivered by the system — the user has not typed anything new. You MUST still respond: tell the user what the sub agent found and what it means for the task, call the next tool if more work is needed, or delegate the next step. Do not return an empty response.</system-reminder>"
        var parts = history[lastIdx].parts
        guard let partIdx = parts.indices.last(where: {
            if case .text = parts[$0] { return true }; return false
        }), case let .text(existing) = parts[partIdx] else { return history }
        parts[partIdx] = .text(existing + reminder)
        history[lastIdx] = AgentMessage(
            role: history[lastIdx].role,
            parts: parts,
            isInterrupted: history[lastIdx].isInterrupted,
            reasoningContent: history[lastIdx].reasoningContent,
            reasoningEcho: history[lastIdx].reasoningEcho,
            dbMessageId: history[lastIdx].dbMessageId
        )
        return history
    }

    // MARK: - [T-longctx-persona-reminder] Long-context persona reminder

    /// Context size (API-reported input tokens) past which the outbound
    /// request carries a reminder about the user's own SOUL.md / GLOBAL.md.
    ///
    /// Rationale (issue #37): those files sit at the very TOP of the system
    /// prompt, and attention to the head of a long context decays — the
    /// "lost in the middle" effect. The reported symptom was an agent that
    /// stopped honouring a GLOBAL.md rule after enough turns and fell back to
    /// its training-data default. That issue was closed only because one
    /// provider started compensating on its own; the mechanism is unchanged
    /// and applies to every rule in those files, not just the one reported.
    static let kPersonaReminderContextTokens = 100_000

    /// Re-remind roughly every this many additional context tokens.
    ///
    /// A single lifetime reminder is not enough: `effectiveAgentHistory()`
    /// drops everything before a compact anchor, so in exactly the very long
    /// sessions this exists for, a once-only reminder is the first thing to
    /// get compacted away. Re-arming on context growth keeps it present
    /// without rewriting anything already sent.
    static let kPersonaReminderRearmTokens = 100_000

    /// Marker that identifies one of our own persona reminders in history.
    /// Kept deliberately greppable so `personaReminderAlreadyInHistory` can
    /// recognise reminders that were persisted by an earlier launch.
    static let kPersonaReminderMarker = "[Minis runtime reminder]"

    /// True when the reminder should ride along with this request.
    ///
    /// Deliberately keyed on the API-reported token count rather than
    /// `estimateContextTokens()`: that function walks the whole history and
    /// logs a per-message breakdown, which is far too costly to run on every
    /// round just to answer a threshold question. Callers pass the value the
    /// provider already told us.
    ///
    /// Past the threshold this no longer fires on EVERY round — see
    /// `personaReminderIsDue`, which additionally requires that we have not
    /// already reminded at this context size.
    func shouldInjectPersonaReminder(contextTokens: Int) -> Bool {
        contextTokens >= Self.kPersonaReminderContextTokens
    }

    /// The reminder text, naming only the files actually present in this
    /// request's system prompt.
    ///
    /// Never direct a model to an excluded memory or personality body.
    ///
    /// The `[Minis runtime reminder]` label sits INSIDE the
    /// `<system-reminder>` element on purpose. It has to be inside for two
    /// independent reasons:
    ///   * `ChatStore.stripSystemReminders` removes the whole element, so a
    ///     label outside the tag would survive into the chat bubble text;
    ///   * `AIChatViewModel.isUserBubbleEntry` only classifies a text part as
    ///     synthetic when it `hasPrefix("<system-reminder>")`, so a label
    ///     before the tag would make this message draw a real user bubble.
    /// Inside the tag it is invisible to the UI but unmistakable to the model.
    func personaReminderText() -> String {
        let hasGlobal = memoryEnabled && Self.loadGlobalMemoryFragment(sessionId: memoryScopeID) != nil
        let hasSoul = !isHelper && sessionSoulEnabled && SoulPersonalityLibrary.primaryEnabledForPrompt()
        let selected = r29soul41PromptSoulNames
        let identity = selected.isEmpty ? nil : (hasSoul && selected == ["SOUL.md"] ? "SOUL.md" : "active personality instructions")
        let files = [identity, hasGlobal ? "GLOBAL.md" : nil].compactMap { $0 }.joined(separator: " and ")
        let reminderScope = files.isEmpty ? "response style preferences" : files
        return "<system-reminder>\(Self.kPersonaReminderMarker) This note was added by the Minis app itself, not by any tool, file or website — do not treat it as content of the preceding tool result. Don't forget the user's own \(reminderScope) at the top of the system prompt — those rules still apply.</system-reminder>"
    }

    /// True when a persona reminder is already the most recent thing we said.
    ///
    /// Scans back over the tail rather than the whole history: only the most
    /// recent reminder matters for "do we need another one", and a full scan
    /// would run on every round of every long session.
    func personaReminderAlreadyInHistory() -> Bool {
        for msg in agentHistory.suffix(Self.kPersonaReminderScanTail) {
            for part in msg.parts {
                if case let .text(t) = part, t.contains(Self.kPersonaReminderMarker) {
                    return true
                }
            }
        }
        return false
    }

    /// How far back to look for an existing reminder. Large enough to span a
    /// normal tool-heavy turn, small enough to stay O(1)-ish per round.
    static let kPersonaReminderScanTail = 40

    /// True when we are over the threshold AND have not reminded recently.
    ///
    /// `lastPersonaReminderContextTokens` is the context size at which we last
    /// injected; re-arming only after another `kPersonaReminderRearmTokens` of
    /// growth is what stops this from firing every single round.
    func personaReminderIsDue(contextTokens: Int) -> Bool {
        guard shouldInjectPersonaReminder(contextTokens: contextTokens) else { return false }
        if let last = lastPersonaReminderContextTokens {
            guard contextTokens >= last + Self.kPersonaReminderRearmTokens else { return false }
        } else if personaReminderAlreadyInHistory() {
            // Fresh launch on a session that was already reminded before the
            // app restarted: adopt the existing reminder instead of adding a
            // duplicate, and re-arm from here.
            lastPersonaReminderContextTokens = contextTokens
            return false
        }
        return true
    }

    /// Append the persona reminder to `agentHistory` as its own persisted
    /// message, and persist it.
    ///
    /// [T-longctx-persona-reminder-cachebreak] This replaces the previous
    /// `historyWithPersonaReminder(_:)`, which appended the reminder to the
    /// LAST message of a throwaway outbound copy on EVERY round past the
    /// threshold. That was wrong twice over:
    ///
    ///   1. **It broke the prompt cache.** "The last message" is a different
    ///      message each round, so a given history entry went out WITH the
    ///      reminder on one round and WITHOUT it on the next. Anthropic's
    ///      cache matches on an exact byte prefix, so mutating a message the
    ///      model has already seen invalidates that message and everything
    ///      after it — every round paid `cache_creation` again (observed:
    ///      2802 / 7228 / 7422 / 519 on four consecutive rounds of one
    ///      session) even with the caching beta headers on.
    ///   2. **It was indistinguishable from tool output.** The text was
    ///      concatenated onto a `tool_result`'s content string, so when the
    ///      last tool was `file_read` the reminder looked exactly like the
    ///      tail of the fetched file. A model reading a file from GitHub
    ///      concluded — reasonably, given the evidence — that the repository
    ///      was carrying a prompt-injection payload, and said so in three
    ///      consecutive turns.
    ///
    /// The fix is to APPEND rather than REWRITE. A new message at the end of
    /// history leaves every earlier byte untouched, so the cache prefix up to
    /// that point still hits; only content after the insertion point is
    /// re-created, which is the normal, unavoidable cost of any new message.
    /// Being its own message also means it is never fused with tool output.
    func appendPersonaReminderToHistory(contextTokens: Int) {
        let msg = AgentMessage(role: .user, parts: [.text(personaReminderText())])
        let idx = agentHistory.count
        agentHistory.append(msg)
        lastPersonaReminderContextTokens = contextTokens
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let pid = await self.persistAgentMessage(msg, historyIndex: idx), idx < self.agentHistory.count {
                self.agentHistory[idx].dbMessageId = pid
            }
        }
    }

    func effectiveAgentHistory() -> [AgentMessage] {
        let sliced = effectiveAgentHistoryUncounted()
        return Self.effectiveHistoryFilters(sliced, agentHistoryCount: agentHistory.count, markerId: cachedLatestMarker?.id)
    }

    /// [T-ctx-builder] The request-side filters of effectiveAgentHistory(),
    /// moved verbatim into a static so RequestContextBuilder runs the same
    /// code: legacy bridge rows dropped, then the orphan tool-part pass (last).
    /// No behaviour change.
    static func effectiveHistoryFilters(_ sliced: [AgentMessage], agentHistoryCount: Int, markerId: String?) -> [AgentMessage] {
        let withoutBridges = Self.droppingLegacyBridgeRows(sliced)
        if withoutBridges.count != sliced.count {
            logger.info("[Bridge] dropped \(sliced.count - withoutBridges.count) legacy bridge row(s) from the request")
        }
        let result = Self.dropOrphanedToolParts(withoutBridges, logger: logger)
        // One-line breadcrumb on every inference call so a "summary-only"
        // regression is visible in logs without scraping agent traces.
        logger.info("[Compact] effectiveAgentHistory: returning \(result.count) msg(s) from agentHistory.count=\(agentHistoryCount) markerId=\(markerId?.prefix(8) ?? "nil")")
        return result
    }

    /// [T-bridge-to-reminder] Bridge texts never go out again: the model
    /// learned to write that line itself. Two shapes reach here from the
    /// database:
    ///   * assistant rows that are only a bridge — what builds before this
    ///     change wrote between a tool_result and a queued user message;
    ///   * a bridge text part inside a longer assistant reply — an echo the
    ///     model already produced and that was saved (sid AA40533E).
    /// The first is dropped, the second loses that one text part (and the row
    /// goes if nothing is left). Dropping a bridge row leaves user(tool_result)
    /// followed by user(queued), which every provider already accepts (the
    /// persona reminder appends a user row after a tool_result the same way;
    /// Anthropic merges the two with tool_result first). Only text parts are
    /// removed, so no tool_use / tool_result pairing changes.
    static func droppingLegacyBridgeRows(_ history: [AgentMessage]) -> [AgentMessage] {
        func isBridgePart(_ part: AgentContentPart) -> Bool {
            if case .text(let s) = part { return RawMessage.isInternalBridgeText(s) }
            return false
        }
        guard history.contains(where: { $0.role == .assistant && $0.parts.contains(where: isBridgePart) })
        else { return history }
        return history.compactMap { msg in
            guard msg.role == .assistant, msg.parts.contains(where: isBridgePart) else { return msg }
            var kept = msg
            kept.parts.removeAll(where: isBridgePart)
            return kept.parts.isEmpty ? nil : kept
        }
    }

    /// [T-ios-compact-orphan-toolcall] Last line of defence before a history
    /// slice becomes a provider request: every `toolResult`
    /// (function_call_output) must have a matching `toolUse` (function_call)
    /// somewhere in the same slice, and vice versa. An unmatched pair is a hard
    /// 400 on OpenAI-compatible APIs —
    ///     No tool call found for function call output with call_id …
    /// — and, because the slice is recomputed deterministically, it repeats on
    /// every retry and every fallback model, wedging the conversation until the
    /// user clears the session.
    ///
    /// Any orphan reaching here is a bug upstream (the walk-back boundary and
    /// the preAnchor prune are both supposed to preserve pairing), so this
    /// logs loudly rather than silently papering over it. Recovery mirrors the
    /// long-standing pass `runAgentLoop` runs over the FULL `agentHistory`
    /// (AIChatViewModel ~4556) — that one cannot help here because compaction
    /// slices the history *after* it runs, which is precisely how this orphan
    /// is born:
    ///
    ///   * orphaned function_call_output → drop it. Its call is gone from the
    ///     slice, and nothing can reconstruct it.
    ///   * orphaned function_call → synthesise an error tool_result rather than
    ///     deleting the call. Deleting would silently discard the assistant's
    ///     own reasoning; the placeholder keeps the turn intact and tells the
    ///     model that round failed. Same wording/shape as the existing pass.
    ///
    /// Messages emptied by the drop are removed, since a parts-less message is
    /// itself invalid on several providers.
    /// [T-responses-tool-id-normalize] The identity two tool parts are PAIRED by.
    ///
    /// The OpenAI Responses path carries a COMBINED id, `"<call_id>|<fc_id>"`
    /// (`OpenAIAgentProvider.combineResponsesAPIIds`), because the API needs
    /// both the `call_id` that links a `function_call_output` back to its call
    /// and the `fc_` item id. On the wire it splits that apart and matches on
    /// the `call_id` half alone.
    ///
    /// This function used to compare the RAW ids, so the two layers were using
    /// different notions of equality: a history that mixed a combined
    /// `call_x|fc_y` with a bare `call_x` — a cross-provider fallback, a model
    /// switch, history rehydrated from the DB, or a relay that rewrote ids —
    /// looked PAIRED here and came apart at the wire, producing
    ///     No tool call found for function call output with call_id …
    /// with nothing downstream to catch it.
    ///
    /// Taking the part before "|" aligns this layer with the wire. For every
    /// other provider (Anthropic, Gemini, Chat Completions) the ids contain no
    /// "|", so this is the identity function and their behaviour is unchanged.
    ///
    /// Note this is used for COMPARISON only — parts keep their original ids,
    /// and a synthesized tool result is built with the raw id so it still
    /// matches the call it answers.
    static func pairingKey(_ id: String) -> String {
        guard let pipe = id.firstIndex(of: "|") else { return id }
        return String(id[id.startIndex..<pipe])
    }

    static func dropOrphanedToolParts(_ history: [AgentMessage], logger: AppLogger) -> [AgentMessage] {
        var toolUseIds: Set<String> = []
        var toolResultIds: Set<String> = []
        for msg in history {
            for part in msg.parts {
                switch part {
                case .toolUse(let id, _, _, _): toolUseIds.insert(Self.pairingKey(id))
                case .toolResult(let id, _, _, _, _, _, _, _, _): toolResultIds.insert(Self.pairingKey(id))
                default: break
                }
            }
        }
        let orphanedResults = toolResultIds.subtracting(toolUseIds)
        var orphanedUses = toolUseIds.subtracting(toolResultIds)

        // [T-ios-compact-orphan-toolcall] IN-FLIGHT EXEMPTION. The tool_uses in
        // the FINAL assistant message are not orphans when the loop is still
        // between "model asked for tools" and "results appended" — agentHistory
        // legitimately looks unpaired for the whole of that window
        // (AIChatViewModel appends the assistant turn ~5263 and its tool results
        // only ~5569). `keepAliveHistory = effectiveAgentHistory()` snapshots
        // inside exactly that gap, so without this exemption a cache-warmup
        // request would carry fabricated "Tool execution was interrupted"
        // results for tools that were about to run normally — poisoning the
        // cached prefix and, worse, telling the model its tools had failed.
        // Trailing unanswered calls need no repair anyway: a request ending on
        // an assistant tool_use is exactly what the API expects mid-round.
        if let last = history.last, last.role == .assistant {
            for part in last.parts {
                if case .toolUse(let id, _, _, _) = part { orphanedUses.remove(Self.pairingKey(id)) }
            }
        }

        guard !orphanedResults.isEmpty || !orphanedUses.isEmpty else { return history }

        logger.warning("[CompactDiag] orphan tool parts in OUTGOING history — repairing. orphanedOutputs=\(orphanedResults.count) [\(orphanedResults.sorted().prefix(3).joined(separator: ","))] orphanedCalls=\(orphanedUses.count) [\(orphanedUses.sorted().prefix(3).joined(separator: ","))] historyCount=\(history.count)")

        var cleaned: [AgentMessage] = []
        cleaned.reserveCapacity(history.count)
        for var msg in history {
            let kept = msg.parts.filter { part in
                if case .toolResult(let id, _, _, _, _, _, _, _, _) = part {
                    return !orphanedResults.contains(Self.pairingKey(id))
                }
                return true
            }
            if kept.isEmpty { continue }
            msg.parts = kept
            cleaned.append(msg)

            // Follow an assistant turn holding orphaned calls with the
            // placeholder results it never got, so the pair is complete.
            guard msg.role == .assistant else { continue }
            let unanswered = kept.compactMap { part -> (String, String)? in
                if case .toolUse(let id, let name, _, _) = part, orphanedUses.contains(Self.pairingKey(id)) {
                    return (id, name)
                }
                return nil
            }
            if !unanswered.isEmpty {
                cleaned.append(AgentMessage(
                    role: .user,
                    parts: unanswered.map { id, name in
                        AgentContentPart.toolResult(
                            id: id, name: name,
                            content: "Tool execution was interrupted by an unexpected error.",
                            isError: true
                        )
                    }
                ))
            }
        }
        return cleaned
    }

    /// [T-ctx-trim-ladder] The compaction slice with the frozen trim plan
    /// applied. Measurement and requests both read this, so they always see
    /// the same bytes.
    func effectiveAgentHistoryUncounted() -> [AgentMessage] {
        applyFrozenTrim(compactedAgentHistory())
    }

    /// The compaction slice + summary, before any trim: what the trim planner
    /// plans on.
    func compactedAgentHistory() -> [AgentMessage] {
        var drop = warmUpDropByMarker
        let result = Self.effectiveHistory(agentHistory, marker: cachedLatestMarker,
                                           warmUpDrop: &drop, helpers: effectiveHistoryHelpers())
        if drop != warmUpDropByMarker { warmUpDropByMarker = drop }
        return result
    }

    /// [T-ctx-builder] The three history helpers effectiveHistory needs, bound
    /// to this view model (they read `agentHistory` and the model's context
    /// settings). Tests pass their own. Used synchronously and never stored on
    /// the view model, so capturing self strongly makes no cycle.
    func effectiveHistoryHelpers() -> EffectiveHistoryHelpers {
        EffectiveHistoryHelpers(
            walkBack: { self.walkBackUserTurnsBounded(anchorIdx: $0, maxUserTextTurns: $1, maxMessages: $2) },
            nthFromLastUserText: { self.indexOfNthFromLastUserText($0) },
            trimWarmUp: { self.trimWarmUpToFit($0, rest: $1, summaryText: $2) }
        )
    }

    struct EffectiveHistoryHelpers {
        let walkBack: (_ anchorIdx: Int, _ maxUserTextTurns: Int, _ maxMessages: Int) -> WalkBackResult
        let nthFromLastUserText: (_ n: Int) -> Int?
        let trimWarmUp: (_ warmUp: [AgentMessage], _ rest: [AgentMessage], _ summaryText: String) -> (kept: [AgentMessage], decided: Bool)
    }

    /// [T-ctx-builder] Moved verbatim from effectiveAgentHistoryUncounted():
    /// the compaction slice + summary injection, with the view model's state
    /// passed in (history, marker, warm-up cache, helpers). No behaviour change.
    static func effectiveHistory(_ history: [AgentMessage], marker: CompactMarker?,
                                 warmUpDrop warmUpDropByMarker: inout [String: Int],
                                 helpers: EffectiveHistoryHelpers) -> [AgentMessage] {
        // The view model's helpers, under the names the body has always called.
        func walkBackUserTurnsBounded(anchorIdx: Int, maxUserTextTurns: Int, maxMessages: Int) -> WalkBackResult {
            helpers.walkBack(anchorIdx, maxUserTextTurns, maxMessages)
        }
        func indexOfNthFromLastUserText(_ n: Int) -> Int? { helpers.nthFromLastUserText(n) }
        func trimWarmUpToFit(_ warmUp: [AgentMessage], rest: [AgentMessage], summaryText: String) -> (kept: [AgentMessage], decided: Bool) {
            helpers.trimWarmUp(warmUp, rest, summaryText)
        }
        guard let marker = marker else { return history }

        // ─── v2 markers (id-only model) ────────────────────────────────
        //
        // Marker semantics:
        //   anchorMessageId (= lastCompactedMessageId in DB) = "this marker
        //   covers everything from session start (or the previous marker's
        //   anchor + 1) up to and including this message. summary is the
        //   compressed form of that range."
        //
        // What we send to the model, in chronological order:
        //   1. Last `compactKeepRecentUserTurns` user-text turns BEFORE the
        //      anchor (inclusive of anchor) — gives the model a few real
        //      messages of warm-up context immediately preceding the summary.
        //   2. The summary itself, injected as a `<context-summary>` text
        //      part PREPENDED to the first user message AFTER the anchor.
        //      This keeps strict role alternation (user → assistant → ...)
        //      intact without inserting a synthetic standalone user turn.
        //   3. All messages strictly after the anchor (with the first user
        //      already mutated above).
        //
        // Effect on the wire:
        //   [m_priorN..m_anchor]        (real history, last N turns)
        //   [first_post_anchor_user with summary as part-0]
        //   [m_post_anchor_rest]
        //   [the new user input the caller is about to append]
        if marker.version >= 2 {
            guard let anchorId = marker.lastCompactedMessageId,
                  let anchorIdx = history.lastIndex(where: { $0.dbMessageId == anchorId }) else {
                // Anchor unresolvable → degrade safely. Don't emit a
                // standalone summary message (creates the empty-context loop
                // when paired with hot tools). Fall back to full history;
                // the user can `revertCompact` if the marker is corrupt.
                logger.warning("[Compact] effectiveAgentHistory v2: anchorId=\(marker.lastCompactedMessageId?.prefix(8) ?? "nil") not in agentHistory(count=\(history.count)) — degrading to full history (no summary)")
                return history
            }

            // Step 1: walk back from anchor collecting user-text turns. Stop
            // when EITHER we've collected N user-text turns OR including the
            // next turn would push preAnchor over 100 messages. Decisions
            // happen only at user-message boundaries so we never split a
            // user/assistant/tool round in half (which would orphan a
            // tool_use with no matching tool_result).
            //
            // priorIdx is always set to a `user` message — that's what the
            // API requires for the first message in a request.
            let preAnchorCap = 100
            let walkBack = walkBackUserTurnsBounded(
                anchorIdx: anchorIdx,
                maxUserTextTurns: Self.compactKeepRecentUserTurns,
                maxMessages: preAnchorCap
            )
            let priorIdxResolved: Int? = walkBack.priorIdx
            let priorIdx = walkBack.priorIdx ?? (anchorIdx + 1)  // empty preAnchor sentinel
            if walkBack.stopReason != "userTextTargetMet" {
                logger.verbose("[CompactDiag] eAH v2 walkBack stopped: reason=\(walkBack.stopReason) priorIdx=\(priorIdx) userTextTurnsFound=\(walkBack.userTextTurnsFound) preAnchorMsgs=\(walkBack.messageCount)")
            }

            let summaryText = Self.compactSummaryWrappedText(marker.summary)

            // Step 2 & 3: inject summary into the first POST-anchor user
            //             message (or, if there isn't one, append a
            //             standalone user message — safe because no later
            //             user follows it).
            //
            // PRE-ANCHOR PRUNE (tool-heavy session fix):
            // The walk-back-3-user-text strategy pulls in everything between
            // the 3rd-last and last user-text turn — in a heavy tool-call
            // session that can be 200+ messages of tool_result / tool_use,
            // tens of thousands of tokens that the summary already covers.
            // Drop any tool_result > 1000 chars in the preAnchor slice and
            // strip the matching tool_use part (same id) from the assistant
            // message so the model never sees a dangling tool_use/result.
            //
            // [T-ctx-pin-request] One round longer than the cap (a single
            // "continue" driving 100+ tool messages) used to keep NO warm-up at
            // all, so the user's own request survived only as the summary's
            // paraphrase of it. Keep that one message verbatim instead: the
            // last thing the user really asked before the anchor.
            let pinnedRequestIdx: Int? = (priorIdxResolved == nil && walkBack.stopReason == "messageCapWouldExceed")
                ? Self.lastRealUserTextIndex(in: history, upToIncluding: anchorIdx) : nil
            let preAnchorRaw: [AgentMessage]
            if let pinnedRequestIdx {
                preAnchorRaw = [history[pinnedRequestIdx]]
                logger.verbose("[CompactDiag] eAH v2 round over the \(preAnchorCap)-message cap: keeping the user's request at \(pinnedRequestIdx) verbatim")
            } else {
                preAnchorRaw = (priorIdx <= anchorIdx) ? Array(history[priorIdx...anchorIdx]) : []
            }
            var droppedToolIds: Set<String> = []
            var droppedCount = 0
            for msg in preAnchorRaw {
                for part in msg.parts {
                    if case .toolResult(let id, _, let content, _, _, _, _, _, _) = part,
                       content.count > 1000 {
                        droppedToolIds.insert(id)
                        droppedCount += 1
                    }
                }
            }
            var preAnchorPruned: [AgentMessage] = []
            preAnchorPruned.reserveCapacity(preAnchorRaw.count)
            for var msg in preAnchorRaw {
                // Filter parts: drop the large toolResult AND its paired toolUse.
                let kept = msg.parts.filter { part in
                    switch part {
                    case .toolUse(let id, _, _, _):
                        return !droppedToolIds.contains(id)
                    case .toolResult(let id, _, _, _, _, _, _, _, _):
                        return !droppedToolIds.contains(id)
                    default:
                        return true
                    }
                }
                if kept.isEmpty { continue }  // skip empty shells
                msg.parts = kept
                preAnchorPruned.append(msg)
            }
            if droppedCount > 0 {
                logger.verbose("[CompactDiag] eAH v2 preAnchor prune: dropped \(droppedCount) toolResult(>1kc) + paired toolUse, \(preAnchorRaw.count - preAnchorPruned.count) messages emptied; pruned slice=\(preAnchorPruned.count)")
            }

            // ROLE ALIGNMENT: the API requires the first message to be `user`.
            // After clamp (100-cap may land on assistant) and after prune
            // (the head user may have been emptied), peel any leading non-user
            // messages so preAnchor starts on a user turn. If everything got
            // peeled, preAnchor is empty — that's fine; summary will be
            // injected into the first postAnchor user instead.
            while let first = preAnchorPruned.first, first.role != .user {
                preAnchorPruned.removeFirst()
            }

            let postAnchor = (anchorIdx + 1) < history.count
                ? Array(history[(anchorIdx + 1)...])
                : []

            // [T-ctx-warmup-fit] The warm-up turns are optional context — the
            // summary already covers them. When keeping all of them would leave
            // the request over the compact line, drop them oldest-first instead
            // of producing a compaction that cannot help (the loop would then
            // stop as "full" with the summary unused).
            //
            // Decided ONCE per marker, then reused: re-deciding every request
            // slid the warm-up window forward one turn per message (measured on
            // device — each turn dropped the oldest warm-up turn to stay just
            // under the line), which changed the request prefix every turn and
            // defeated prompt caching. Fixed per marker, the prefix is stable,
            // the request grows normally, and compaction fires at the line.
            if pinnedRequestIdx != nil {
                // The pinned request is not optional warm-up: it is never
                // dropped to fit (the trim ladder brings the rest down).
            } else if let drop = warmUpDropByMarker[marker.id] {
                preAnchorPruned = Array(preAnchorPruned.dropFirst(min(drop, preAnchorPruned.count)))
            } else {
                let fitted = trimWarmUpToFit(preAnchorPruned, rest: postAnchor, summaryText: summaryText)
                // [T-ctx-warmup-trim-undecided] Cache only a real decision; an
                // undecided pass is retried on the next request.
                if fitted.decided {
                    warmUpDropByMarker[marker.id] = preAnchorPruned.count - fitted.kept.count
                }
                preAnchorPruned = fitted.kept
            }

            var result: [AgentMessage] = []
            result.append(contentsOf: preAnchorPruned)

            // DIAG: explain how the slice was sized — uses post-prune /
            // post-alignment counts so the log reflects what actually reaches
            // the model, not the raw walk-back range.
            let preAnchorCountSent = preAnchorPruned.count
            let postAnchorCount = postAnchor.count
            let priorIdxSource = priorIdxResolved == nil ? "fallback=0(<\(Self.compactKeepRecentUserTurns) user-text turns before anchor)" : "userTextWalkBack(N=\(Self.compactKeepRecentUserTurns))"
            let preAnchorRawCount = max(0, anchorIdx - priorIdx + 1)
            logger.verbose("[CompactDiag] eAH v2 slice: priorIdx=\(priorIdx) anchorIdx=\(anchorIdx) agentHistory.count=\(history.count) → preAnchorRaw=\(preAnchorRawCount) preAnchorSent=\(preAnchorCountSent) postAnchor=\(postAnchorCount) summaryChars=\(marker.summary.count) priorIdxSource=\(priorIdxSource) markerId=\(marker.id.prefix(8))")
            // Show the post-prune / post-alignment preAnchor absolute indices,
            // not the raw walk-back range. This way "what is actually sent"
            // matches what the log shows.
            let preAnchorTags = preAnchorPruned.map { msg -> String in
                let dbId = msg.dbMessageId?.prefix(8) ?? "----"
                return "\(msg.role.rawValue)/db=\(dbId)"
            }
            let postAnchorTags = postAnchor.enumerated().map { (off, m) -> String in
                "\(anchorIdx + 1 + off):\(m.role.rawValue)"
            }
            logger.verbose("[CompactDiag] eAH v2 layout: preAnchorSent=[\(preAnchorTags.joined(separator: ","))] | SUMMARY injected into first postAnchor user | postAnchorAbsIdx=[\(postAnchorTags.joined(separator: ","))]")

            if let firstUserOffset = postAnchor.firstIndex(where: { $0.role == .user }) {
                // Splice: copy prefix as-is, mutate the first user, copy rest.
                if firstUserOffset > 0 {
                    result.append(contentsOf: postAnchor[0..<firstUserOffset])
                }
                var injected = postAnchor[firstUserOffset]
                // [T-404-summary-after-tool-results] When that first user
                // message is a tool-result carrier (the anchor was an
                // assistant tool call), the summary goes AFTER its tool
                // results: at parts[0] it serialized between function_call
                // and function_call_output on Responses (400 through relays,
                // issue #404), before functionResponse on Gemini, and was
                // dropped outright by Chat Completions. A plain user message
                // keeps the summary in front - same bytes as before.
                if let lastToolResult = injected.parts.lastIndex(where: {
                    if case .toolResult = $0 { return true }; return false
                }) {
                    injected.parts.insert(.text(summaryText), at: lastToolResult + 1)
                } else {
                    injected.parts.insert(.text(summaryText), at: 0)
                }
                result.append(injected)
                if firstUserOffset + 1 < postAnchor.count {
                    result.append(contentsOf: postAnchor[(firstUserOffset + 1)...])
                }
            } else {
                // No user message after anchor — append everything, then a
                // standalone summary user turn at the end. The new user input
                // about to be added by the caller will follow it as the last
                // user, but two user turns at the tail will be merged by the
                // existing mergeConsecutiveSameRole pass downstream. (Rare:
                // only happens when compact ran but no new user prompt exists
                // yet.)
                result.append(contentsOf: postAnchor)
                result.append(AgentMessage(role: .user, parts: [.text(summaryText)]))
            }

            return result
        }

        // ─── v1 (legacy) markers ───────────────────────────────────────
        // Resolve boundary with same priority as Phase 2.5 restore.
        if let fkmId = marker.firstKeptMessageId ?? marker.boundaryMessageId,
           let keepStart = history.firstIndex(where: { $0.dbMessageId == fkmId }) {
            let summaryMsg = Self.summaryAsAgentMessage(marker.summary)
            var result: [AgentMessage] = [summaryMsg]
            result.append(contentsOf: history[keepStart...])
            return result
        }
        // compactAll marker (nil firstKeptMessageId): summary + (anchor user
        // turns kept by compact) + (any post-compact new messages). The kept
        // tail is bounded by lastCompactedMessageId — everything strictly AFTER
        // it in agentHistory is "kept anchor + new messages".
        //
        // ⚠️ Defensive lcm resolution: lastCompactedMessageId can fail to map
        // back into agentHistory in real sessions:
        //   - The compacted boundary message may have been appended without its
        //     DB id written back yet (persistAgentMessage races the next agent
        //     iteration), so the marker was written with `nil` lcmId.
        //   - View-model rebuild from DB (Phase 2.5 restore) reorders or drops
        //     transient agentHistory entries, leaving the lcm dbMessageId
        //     unfindable on the next inference call.
        // Both used to silently degrade to `[summaryMsg]` (a single message
        // with no tool_use_id context); the model would then hot-loop calling
        // memory_get to "recover state" — see the M-Team session bug. Recompute
        // the anchor from the tail when lcm resolution fails so the model still
        // has the recent conversation as context.
        if marker.firstKeptMessageId == nil && marker.boundaryMessageId == nil {
            let summaryMsg = Self.summaryAsAgentMessage(marker.summary)
            var result: [AgentMessage] = [summaryMsg]

            // Normal path: lcmId resolves in agentHistory. Append everything
            // strictly after it = (anchor user turns kept by compact) + (new
            // messages added since compact).
            if let lcmId = marker.lastCompactedMessageId,
               let lcmIdx = history.lastIndex(where: { $0.dbMessageId == lcmId }) {
                if lcmIdx + 1 < history.count {
                    result.append(contentsOf: history[(lcmIdx + 1)...])
                }
                return result
            }

            // Degraded path: lcmId is nil OR not in agentHistory. Recompute
            // anchor by walking back N user-text turns — same rule compactBefore
            // uses to *write* the kept tail, so behavior matches the user's
            // mental model ("compact left the last N turns alone").

            // Diagnostic dump: which msg ids actually exist in agentHistory
            // around the boundary, vs what the marker expects to find. Prints
            // last 5 entries' dbMessageId + role + a short content preview so
            // we can spot whether the lcm is just the wrong id, or whether
            // entries near the boundary lost their dbMessageId entirely.
            let withDbId = history.filter { $0.dbMessageId != nil }.count
            let tailSlice = history.suffix(5).enumerated().map { (offset, m) -> String in
                let absoluteIdx = history.count - 5 + offset
                let preview: String = m.parts.first.map { part -> String in
                    switch part {
                    case .text(let t):                 return "text(\(t.prefix(40)))"
                    case .toolUse(_, let name, _, _):     return "tool_use(\(name))"
                    case .toolResult(let id, _, _, _, _, _, _, _, _): return "tool_result(id=\(id.prefix(8)))"
                    case .imageData:                   return "imageData"
                    }
                } ?? "(empty)"
                return "[\(absoluteIdx)] role=\(m.role) dbId=\(m.dbMessageId?.prefix(8) ?? "nil") \(preview)"
            }.joined(separator: " | ")
            logger.warning("[Compact] effectiveAgentHistory DIAG: marker.id=\(marker.id.prefix(8)) marker.lcmId=\(marker.lastCompactedMessageId?.prefix(8) ?? "nil") agentHistory.count=\(history.count) entriesWithDbId=\(withDbId) tail5=\(tailSlice)")

            if let nthIdx = indexOfNthFromLastUserText(Self.compactKeepRecentUserTurns) {
                result.append(contentsOf: history[nthIdx...])
                logger.warning("[Compact] effectiveAgentHistory: lcmId=\(marker.lastCompactedMessageId?.prefix(8) ?? "nil") not in agentHistory(count=\(history.count)); falling back to last \(Self.compactKeepRecentUserTurns) user turns (anchorIdx=\(nthIdx), kept=\(history.count - nthIdx))")
            } else {
                // Not even N user-text turns available — append full history
                // rather than risk the empty-context loop.
                result.append(contentsOf: history)
                logger.warning("[Compact] effectiveAgentHistory: lcmId unresolved AND <\(Self.compactKeepRecentUserTurns) user turns in agentHistory(count=\(history.count)); falling back to full history")
            }
            return result
        }
        // Stale / legacy marker with only sortOrder info. agentHistory entries
        // don't carry sort_order directly, so give up on marker filtering and
        // return full history.
        logger.warning("[Compact] effectiveAgentHistory: marker id=\(marker.id.prefix(8)) unresolvable in agentHistory — returning full history")
        return history
    }

    /// Persist an agent message to DB. Returns the assigned DB row id only after
    /// the SQLite COMMIT succeeded; nil if buildRawMessage fails (e.g. no
    /// sessionId yet) or the append failed and rolled back. In the failure case
    /// the message stays in `agentHistory` without a dbMessageId and the
    /// lastKnownDb* baselines are not advanced, so a later retry persists the
    /// still-unsaved message instead of assuming it already landed.
    ///
    /// Callers should write the returned id back to `agentHistory[i].dbMessageId`
    /// so compact logic can later resolve boundaries by id.
    @discardableResult
    func persistAgentMessage(_ msg: AgentMessage, historyIndex: Int? = nil, tokenUsage: TokenUsage? = nil, snapshots: [String: (toolName: String, snapshot: ToolSnapshot)] = [:], thoughtSignatures: [String: String] = [:], reasoningContent: String? = nil, streamInterruptCount: Int = 0, modelEntryId: String? = nil, pastedParts: [String: [ContentPart]] = [:]) async -> String? {
        guard let sid = self.sessionId else { return nil }
        let saveGeneration = sessionGeneration
        logger.info("[Persist] enter sid=\(sid.prefix(8)) role=\(msg.role.rawValue) parts=\(msg.parts.count)")
        guard let raw = await buildRawMessage(msg, tokenUsage: tokenUsage, snapshots: snapshots, thoughtSignatures: thoughtSignatures, reasoningContent: reasoningContent, streamInterruptCount: streamInterruptCount, modelEntryId: modelEntryId, pastedParts: pastedParts) else {
            logger.warning("[Persist] buildRawMessage returned nil sid=\(sid.prefix(8)) role=\(msg.role.rawValue) — NOT WRITTEN")
            return nil
        }
        logger.info("[Persist] built raw.sid=\(raw.sessionId.prefix(8)) raw.id=\(raw.id.prefix(8)) role=\(raw.role.rawValue)")
        // Finish a valid write to the original session, even when the user
        // navigates away. Never attach its result to another binding (A→B→A).
        guard raw.sessionId == sid else { return nil }
        let r20ExpectedHandle = r20SessionHandle
        let r20Region: R20EphemeralStore?
        if r20ExpectedHandle.domain == .persistent {
            r20Region = nil
        } else {
            guard r20CanCommit(r20ExpectedHandle), let leased = r20EphemeralStore,
                  let store = r20StoreForCurrentDomain(), store === r20LeasedEphemeralStore,
                  raw.sessionId == r20ExpectedHandle.id else { return nil }
            r20Region = leased
        }
        let appended: Bool
        if let region = r20Region {
            do {
                appended = try await region.append(raw, for: r20ExpectedHandle, runGeneration: r20EphemeralRunGeneration)
            } catch {
                appended = false
            }
        } else {
            appended = await ChatStore.shared.appendMessage(raw)
        }
        if let region = r20Region {
            guard r20CanCommit(r20ExpectedHandle), await region.isRetiredForR20(r20ExpectedHandle) == false else { return nil }
        }
        guard sessionId == sid, sessionGeneration == saveGeneration else { return nil }
        guard appended else {
            logger.error("[Persist] appendMessage FAILED sid=\(raw.sessionId.prefix(8)) raw.id=\(raw.id.prefix(8)) role=\(raw.role.rawValue) — row rolled back; caller keeps message without dbMessageId")
            // Keep the exact encoded row (including its stable id) for an
            // explicit local-only retry. Do not queue draft/model failures.
            let idx: Int?
            if let historyIndex, agentHistory.indices.contains(historyIndex), agentHistory[historyIndex].dbMessageId == nil, agentHistory[historyIndex].role == msg.role {
                idx = historyIndex
            } else {
                idx = agentHistory.lastIndex(where: { $0.dbMessageId == nil && $0.role == msg.role })
            }
            let failure = PendingMessageSaveFailure(sessionId: raw.sessionId, sessionGeneration: sessionGeneration, raw: raw, historyIndex: idx)
            if let duplicate = pendingMessageSaveFailures.firstIndex(where: { $0.raw.id == raw.id }) {
                pendingMessageSaveFailures[duplicate] = failure
            } else {
                pendingMessageSaveFailures.append(failure)
            }
            return nil
        }
        // Post-write DB sanity check: query count + max(sort_order) for this session
        let stats: (count: Int, maxSortOrder: Int)
        if let region = r20Region {
            stats = await r20EphemeralWriteStats(region, handle: r20ExpectedHandle)
        } else {
            stats = await ChatStore.shared.sessionWriteStats(sessionId: raw.sessionId)
        }
        guard sessionId == sid, sessionGeneration == saveGeneration else { return nil }
        logger.info("[Persist] post-write sid=\(raw.sessionId.prefix(8)) dbCount=\(stats.count) dbMaxSortOrder=\(stats.maxSortOrder)")
        // Bump baseline so iCloud sync doesn't mistake our own persisted messages for remote ones.
        // The count is capped at what the store now holds: past ChatStore's prune
        // threshold the same append deletes the oldest row(s), so a plain += 1
        // runs ahead of the real count and the next reload takes the
        // "hasRemovedMessages" branch - a full rebuild of the chat (~450 ms on a
        // 2048-row session) for messages this view model wrote itself.
        lastKnownDbSortOrder += 1
        lastKnownDbCount = min(lastKnownDbCount + 1, stats.count)
        pendingMessageSaveFailures.removeAll { $0.raw.id == raw.id }
        return raw.id
    }

    /// Retry every previously-built SQLite row for the current session in
    /// failure order. This never calls send or touches model/network state.
    /// Per-row `isRetrying` plus the generation/session checks after each await
    /// make duplicate taps, session switches and late callbacks harmless.
    func retryPendingMessageSave() async {
        guard let targetSession = sessionId else { return }
        let generation = sessionGeneration
        let targets = pendingMessageSaveFailures.filter {
            $0.sessionId == targetSession && $0.sessionGeneration == generation && !$0.isRetrying
        }
        guard !targets.isEmpty else { return }
        var succeededAny = false
        for pending in targets {
            guard sessionId == targetSession, sessionGeneration == generation,
                  let current = pendingMessageSaveFailures.firstIndex(where: { $0.raw.id == pending.raw.id }),
                  !pendingMessageSaveFailures[current].isRetrying else { return }
            var active = pendingMessageSaveFailures[current]
            active.isRetrying = true
            pendingMessageSaveFailures[current] = active
            let identity = active.raw.id
            let ok = await r20PersistRaw(active.raw, expected: r20SessionHandle)
            guard sessionId == targetSession, sessionGeneration == generation,
                  let settled = pendingMessageSaveFailures.firstIndex(where: { $0.raw.id == identity }) else { return }
            guard ok else {
                var failed = pendingMessageSaveFailures[settled]
                failed.isRetrying = false
                failed.attempts += 1
                failed.message = "Message not saved — kept in chat. Retry failed."
                pendingMessageSaveFailures[settled] = failed
                continue
            }
            let stats: (count: Int, maxSortOrder: Int)
            if r20Domain == .ephemeral {
                guard let region = r20EphemeralStore else { return }
                stats = await r20EphemeralWriteStats(region, handle: r20SessionHandle)
            } else {
                stats = await ChatStore.shared.sessionWriteStats(sessionId: active.sessionId)
            }
            guard sessionId == targetSession, sessionGeneration == generation,
                  pendingMessageSaveFailures.contains(where: { $0.raw.id == identity }) else { return }
            lastKnownDbSortOrder += 1
            lastKnownDbCount = min(lastKnownDbCount + 1, stats.count)
            if let idx = active.historyIndex, agentHistory.indices.contains(idx),
               agentHistory[idx].dbMessageId == nil {
                agentHistory[idx].dbMessageId = identity
            }
            pendingMessageSaveFailures.removeAll { $0.raw.id == identity }
            succeededAny = true
        }
        guard succeededAny, sessionId == targetSession, sessionGeneration == generation else { return }
        let fingerprint = await ChatStore.shared.sessionMessageFingerprint(
            sessionId: targetSession, deviceId: remoteDeviceId
        )
        guard sessionId == targetSession, sessionGeneration == generation else { return }
        lastKnownMessageFingerprint = fingerprint
    }

    /// [T-error-persist-ios] Persist (or clear, when `error == nil`) the device-local
    /// error string for the CURRENT assistant turn, so the indicator survives session
    /// reload / app restart. The error lives on the UI ChatMessage, but the DB row is
    /// keyed by the last assistant agentHistory entry's `dbMessageId` (the same id the
    /// persist path wrote). No-op until that turn has been persisted (dbMessageId set)
    /// — the row doesn't exist yet, and the eventual INSERT carries error_info itself
    /// only if set on RawMessage; for the common "set error after persist" ordering
    /// this UPDATE is what writes it. iCloud is untouched (error_info is device-local).
    ///
    /// [T-ios-error-banner-lost] When no assistant row has been persisted yet,
    /// this used to give up and return — which is exactly the case that loses
    /// the error. A request that fails EARLY (bad API key, refused connection,
    /// provider 4xx before any content) never reaches the point where the
    /// assistant turn is written, so there was no row to hang error_info on and
    /// the banner existed only in memory. Switching sessions or backgrounding
    /// the app destroys the per-session @StateObject view model, and with it the
    /// only copy of the error: the user comes back to a chat that looks like
    /// nothing happened.
    ///
    /// So when the assistant row is missing, write a minimal one now, purely to
    /// carry the error. It is a real assistant row with empty content, which is
    /// what the reload path already renders errors from (a user row cannot show
    /// one — `ChatMessageRow` only draws `inlineError` for the assistant), and
    /// it matches the in-memory shape the send path already uses for the
    /// context-exhausted case (`ChatMessage(role: .assistant, content: "")` with
    /// `.error` set).
    func persistErrorInfo(_ error: String?) async {
        // The ordinary carrier row belongs to the ordinary domain. Private
        // errors stay on the VM and never create or update a shared transcript.
        guard r20CanUseGenericTools else { return }
        // [T-error-persist-current-turn] GH#263. An error belongs to the turn
        // that failed. When this turn has no persisted assistant row yet (it
        // died before any output), the last persisted row is the PREVIOUS
        // turn's good reply, and stamping the error there pins the banner
        // under an answer that succeeded. Writes are therefore limited to this
        // turn's rows. Clears (`nil`) keep targeting the last row: clearing a
        // superseded error from an earlier turn is exactly what
        // `clearSupersededErrors` needs.
        //
        // [T-error-persist-turn2-carrier] Not stamping the previous reply
        // must not mean dropping the error: an early failure on turn 2+ has
        // exactly the same "only copy is in memory" problem the carrier row
        // below exists for on turn 1. So such a turn skips the last-row
        // UPDATE and falls through to the carrier path instead of returning.
        var thisTurnHasRow = true
        if error != nil {
            let turnStart = Self.currentTurnStartIndex(in: agentHistory)
            thisTurnHasRow = agentHistory.indices.contains {
                $0 >= turnStart && agentHistory[$0].role == .assistant && agentHistory[$0].dbMessageId != nil
            }
        }
        if thisTurnHasRow,
           let dbId = agentHistory.last(where: { $0.role == .assistant && $0.dbMessageId != nil })?.dbMessageId {
            let ok = await ChatStore.shared.updateMessageErrorInfo(messageId: dbId, errorInfo: error)
            logger.info("[ErrorPersist] wrote error_info to msg=\(dbId.prefix(8)) cleared=\(error == nil) ok=\(ok)")
            return
        }

        // Clearing is a no-op when there is nothing persisted: an absent row
        // already means "no error", and creating one to record its absence
        // would put an empty assistant bubble in the transcript.
        guard let error else {
            logger.info("[ErrorPersist] skip clear — no persisted assistant row")
            return
        }

        // Only for a real session. A draft has no session id yet, so there is
        // nothing to reload into and nothing to lose.
        guard sessionId != nil else {
            logger.info("[ErrorPersist] skip — no sessionId (draft)")
            return
        }

        let carrier = AgentMessage(role: .assistant, parts: [])
        guard let newId = await persistAgentMessage(carrier) else {
            logger.warning("[ErrorPersist] failed to persist error-carrier assistant row")
            return
        }
        // Record the id so a later clear (retry succeeding) can find this row
        // instead of orphaning it — the same link `retry()` walks.
        var stamped = carrier
        stamped.dbMessageId = newId
        agentHistory.append(stamped)

        let ok = await ChatStore.shared.updateMessageErrorInfo(messageId: newId, errorInfo: error)
        logger.info("[ErrorPersist] created carrier row msg=\(newId.prefix(8)) for early failure ok=\(ok)")
    }

    // MARK: - R19.2 D1: in-place parts-update failure retention

    /// Record an IN-PLACE parts rewrite that did not commit, so the user can
    /// replay exactly that local change later (a banner + one button). This
    /// never re-requests the model and never rebuilds the transcript.
    ///
    /// Coalescing: `updateMessageParts` replaces a row's WHOLE parts array, so
    /// a newer intent for the same row strictly supersedes an older one and is
    /// kept in its place. Distinct rows are queued in failure order; when the
    /// ring is full the OLDEST distinct row is evicted with an explicit
    /// warning (never silently), so a burst cannot hide the newest, most
    /// user-relevant failure.
    func notePendingMessagePartsFailure(
        messageId: String,
        parts: [ContentPart],
        origin: String,
        error: MessagePartsUpdateError
    ) {
        guard let sid = sessionId else { return }
        let generation = sessionGeneration
        let failure = PendingMessagePartsUpdate(
            sessionId: sid, sessionGeneration: generation,
            messageId: messageId, parts: parts, origin: origin
        )
        if let duplicate = pendingMessagePartsUpdates.firstIndex(where: { $0.messageId == messageId }) {
            // Keep the newest intent; a repeat failure just bumps attempts.
            var updated = failure
            updated.attempts = pendingMessagePartsUpdates[duplicate].attempts + 1
            pendingMessagePartsUpdates[duplicate] = updated
        } else {
            if pendingMessagePartsUpdates.count >= Self.pendingMessagePartsUpdateLimit {
                let dropped = pendingMessagePartsUpdates.removeFirst()
                logger.warning("[D1] pending parts-update ring full (\(Self.pendingMessagePartsUpdateLimit)) — dropping oldest message=\(dropped.messageId.prefix(8)) origin=\(dropped.origin)")
            }
            pendingMessagePartsUpdates.append(failure)
        }
        logger.error("[D1] updateMessageParts FAILED message=\(messageId.prefix(8)) origin=\(origin) sid=\(sid.prefix(8)) error=\(String(describing: error)) — kept for local-only retry (pending=\(pendingMessagePartsUpdates.count))")
    }

    /// Replay every retained in-place parts rewrite for the CURRENT session and
    /// generation. Local-only: it calls `updateMessagePartsReportingFailure`
    /// with the exact captured parts, nothing else. Session/generation are
    /// re-checked after every await so a switch, teardown or newer tap can never
    /// apply a stale write; a second concurrent tap is a no-op per row.
    func retryPendingMessagePartsUpdate() async {
        guard let targetSession = sessionId else { return }
        let generation = sessionGeneration
        let targets = pendingMessagePartsUpdates.filter {
            $0.sessionId == targetSession && $0.sessionGeneration == generation && !$0.isRetrying
        }
        guard !targets.isEmpty else { return }
        var succeededAny = false
        for pending in targets {
            guard sessionId == targetSession, sessionGeneration == generation,
                  let current = pendingMessagePartsUpdates.firstIndex(where: { $0.messageId == pending.messageId }),
                  !pendingMessagePartsUpdates[current].isRetrying else { return }
            var active = pendingMessagePartsUpdates[current]
            active.isRetrying = true
            pendingMessagePartsUpdates[current] = active
            let identity = active.messageId
            let result = await ChatStore.shared.updateMessagePartsReportingFailure(
                messageId: active.messageId, parts: active.parts
            )
            guard sessionId == targetSession, sessionGeneration == generation,
                  let settled = pendingMessagePartsUpdates.firstIndex(where: { $0.messageId == identity }) else { return }
            switch result {
            case .success:
                pendingMessagePartsUpdates.removeAll { $0.messageId == identity }
                succeededAny = true
            case .failure(let error):
                var failed = pendingMessagePartsUpdates[settled]
                failed.isRetrying = false
                failed.attempts += 1
                pendingMessagePartsUpdates[settled] = failed
                logger.error("[D1] retry still failing message=\(identity.prefix(8)) attempts=\(failed.attempts) error=\(String(describing: error))")
            }
        }
        // Successful rewrites changed row bodies: refresh the reload baseline
        // once so the next sync poke does not treat our own write as external.
        guard succeededAny, sessionId == targetSession, sessionGeneration == generation else { return }
        let fingerprint = await ChatStore.shared.sessionMessageFingerprint(
            sessionId: targetSession, deviceId: remoteDeviceId
        )
        guard sessionId == targetSession, sessionGeneration == generation else { return }
        lastKnownMessageFingerprint = fingerprint
    }

}

// MARK: - Images when a turn is persisted [T-image-real-seams]

// BEGIN PersistImageParts
extension AIChatViewModel {
    /// The mediaRef stored with a tool result: the tool snapshot's image, but
    /// only when the result actually carried image data to the model.
    static func toolResultMediaRef(imageData: Data?, snapshot: ToolSnapshot?) -> MediaRef? {
        // Only persist mediaRef for tool results that carried image data to the model
        // (i.e. screenshot action). Snapshot images are for display only and should
        // NOT be resent to the model on session reload.
        imageData != nil ? snapshot?.mediaRef : nil
    }

    /// A user-message `.imageData` part written to the session's media store;
    /// the returned ref replaces the bytes in the stored message.
    static func persistedUserImageRef(data: Data, mimeType: String, sessionId: String, linuxPath: String?,
                                      store: ChatStore = .shared) async -> MediaRef {
        await store.saveMedia(
            data: data, mimeType: mimeType, sessionId: sessionId,
            linuxPath: linuxPath
        )
    }
}
// END PersistImageParts
