import Foundation

// R18 P2: main-actor bookkeeping for loadSession's off-main preparation.
// Kept out of AIChatViewModel+Persistence.swift (a shared edit point) so P2's
// only wiring there is the prepare call, the commit guard and the loop that
// consumes the prepared drafts.

private let displayHistoryLogger = AppLogger(category: "AIChatVM")

/// Per-VM monotonic generation counter for display-history loads. A value
/// type cannot add stored state to the view model from an extension, so this
/// tiny main-actor registry holds only `ObjectIdentifier -> UInt64`.
@MainActor
final class DisplayHistoryLoadTracker {
    static let shared = DisplayHistoryLoadTracker()
    private var generations: [ObjectIdentifier: UInt64] = [:]

    /// Starts a new load for `vm` and returns its generation. Any in-flight
    /// preparation from an older generation is stale from this moment on.
    func begin(for vm: AIChatViewModel) -> UInt64 {
        let key = ObjectIdentifier(vm)
        let next = (generations[key] ?? 0) &+ 1
        generations[key] = next
        // R19.4 P2: a preview committed by an older load is no longer valid.
        DisplayFirstScreenPreviewTracker.shared.clear(for: vm)
        return next
    }

    func current(for vm: AIChatViewModel) -> UInt64 {
        generations[ObjectIdentifier(vm)] ?? 0
    }

    /// Invalidates in-flight preparations for `vm` (session switch, teardown).
    func invalidate(for vm: AIChatViewModel) {
        let key = ObjectIdentifier(vm)
        generations[key] = (generations[key] ?? 0) &+ 1
        DisplayFirstScreenPreviewTracker.shared.clear(for: vm)
    }

    func forget(_ vm: AIChatViewModel) {
        generations.removeValue(forKey: ObjectIdentifier(vm))
        DisplayFirstScreenPreviewTracker.shared.clear(for: vm)
    }
}

/// R19.4 P2: per-VM marker that a bounded first-screen window was committed
/// by Phase A while Phase B is still building the complete model history.
///
/// The V3 coordinator normally ignores snapshot applies while
/// `isLoadingSession` is true (binding 3 applies once loading finishes). With
/// the bounded first screen the list must be able to draw the preview BEFORE
/// Phase B finishes, so it asks `AIChatViewModel.hasCommittedDisplayPreview`.
/// That is true only while `isLoadingSession` is set, only for the exact
/// (vm, sessionId, generation) Phase A committed, and never after a newer
/// load began (`DisplayHistoryLoadTracker.begin` clears it). The entry keeps a
/// weak reference to the VM, so a recycled ObjectIdentifier can never make a
/// different VM look like it owns a preview.
@MainActor
final class DisplayFirstScreenPreviewTracker {
    static let shared = DisplayFirstScreenPreviewTracker()

    private final class Entry {
        weak var vm: AIChatViewModel?
        let sessionId: String
        let generation: UInt64
        init(vm: AIChatViewModel, sessionId: String, generation: UInt64) {
            self.vm = vm
            self.sessionId = sessionId
            self.generation = generation
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    func markCommitted(for vm: AIChatViewModel, sessionId: String, generation: UInt64) {
        entries[ObjectIdentifier(vm)] = Entry(vm: vm, sessionId: sessionId, generation: generation)
    }

    func clear(for vm: AIChatViewModel) {
        entries.removeValue(forKey: ObjectIdentifier(vm))
    }

    func isCommitted(for vm: AIChatViewModel, sessionId: String?, generation: UInt64) -> Bool {
        guard let sessionId, let entry = entries[ObjectIdentifier(vm)] else { return false }
        return entry.vm === vm && entry.sessionId == sessionId && entry.generation == generation
    }
}

extension AIChatViewModel {
    /// R19.4 P2: true from Phase A's bounded preview commit until
    /// `loadSession()` leaves `isLoadingSession` (or a newer load supersedes
    /// this one). The V3 coordinator uses this narrow window to accept the
    /// bounded first-screen snapshot while the full model history is loading.
    var hasCommittedDisplayPreview: Bool {
        guard isLoadingSession, let sid = sessionId else { return false }
        return DisplayFirstScreenPreviewTracker.shared.isCommitted(
            for: self,
            sessionId: sid,
            generation: DisplayHistoryLoadTracker.shared.current(for: self)
        )
    }

    /// R19.4 P2: mark orphaned tool_use blocks (still `.running`/`.streaming`
    /// because their tool_result row was never persisted) as `.cancelled` so
    /// the UI never shows a spinner forever. Shared by the bounded first-screen
    /// page, the DB up-scroll page builder and the full Phase 2 pass so all
    /// three produce the same row state for the same raw row.
    static func finalizeOrphanedToolBlocks(in uiMessages: [ChatMessage]) {
        for uiMsg in uiMessages {
            for block in uiMsg.blocks {
                guard let status = block.toolStatus else { continue }
                switch status {
                case .running, .streaming:
                    block.toolStatus = .cancelled
                default:
                    break
                }
            }
        }
    }
}

extension AIChatViewModel {
    /// Called by `loadSession()` once the complete raw rows are in hand.
    /// Returns nil when the prepared snapshot is stale; the caller must then
    /// return without touching `messages` / `agentHistory` / `toolSnapshots`.
    ///
    /// `loadedFingerprint` is the body-free P1 fingerprint captured before the
    /// rows were read; it is re-read here so a write that completed while the
    /// conversion was in flight cannot be overwritten by the older snapshot.
    func preparedDisplayHistoryIfStillCurrent(
        rawMessages: [RawMessage],
        showThinking: Bool,
        mediaBaseURL: URL,
        generation: UInt64,
        sessionId: String,
        loadedFingerprint: SessionMessageFingerprint?,
        reason: String
    ) async -> PreparedDisplayHistory? {
        let prepStart = CFAbsoluteTimeGetCurrent()
        let prepared = await DisplayHistoryPreparer.prepareOffMain(
            rawMessages: rawMessages, showThinking: showThinking, mediaBaseURL: mediaBaseURL
        )
        let prepElapsed = (CFAbsoluteTimeGetCurrent() - prepStart) * 1000

        // A completed write during the off-main window changes the body-free
        // fingerprint; a started send/compaction/truncation flips the flags.
        let fingerprintAfter = await ChatStore.shared.sessionMessageFingerprint(
            sessionId: sessionId, deviceId: remoteDeviceId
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
            displayHistoryLogger.info("[SessionLoad][P2] ABANDON stale preparation reason=\(reason) sid=\(sessionId.prefix(8)) gen=\(generation)/\(generationNow) sameSession=\(self.sessionId == sessionId) fpUnchanged=\(fingerprintUnchanged) processing=\(self.isProcessing) compacting=\(self.isCompacting) truncating=\(self.isTruncatingForRetry)")
            if self.sessionId == sessionId {
                if isProcessing || isCompacting || isTruncatingForRetry {
                    // A running turn owns the transcript now; reload once idle.
                    pendingSyncReloadOnIdle = true
                } else {
                    // A completed write landed while preparing: re-read once
                    // through the normal gated reload path.
                    Task { @MainActor [weak self] in
                        await self?.reloadMessagesFromDB(reason: "displayPrepStale")
                    }
                }
            }
            return nil
        }
        displayHistoryLogger.info("[SessionLoad][P2] prepared sid=\(sessionId.prefix(8)) rows=\(rawMessages.count) agent=\(prepared.agentMessages.count) displayDrafts=\(prepared.displayDrafts.count) offMainMs=\(String(format: "%.1f", prepElapsed)) gen=\(generation)")
        return prepared
    }

    /// R19.4 P2: Phase B's commit gate for the COMPLETE model history.
    ///
    /// Identical contract to `preparedDisplayHistoryIfStillCurrent` — every raw
    /// row becomes an `AgentMessage`, nothing is windowed, and the same
    /// generation / session / body-free fingerprint / idle-flag gate decides
    /// whether the snapshot may be committed — except the off-main pass builds
    /// ONLY the model side. The display drafts for the first screen were
    /// already prepared from the bounded tail page, so the full-session draft
    /// array and the full `ChatMessage` array are never materialised here.
    func preparedModelHistoryIfStillCurrent(
        rawMessages: [RawMessage],
        mediaBaseURL: URL,
        generation: UInt64,
        sessionId: String,
        loadedFingerprint: SessionMessageFingerprint?,
        reason: String
    ) async -> PreparedModelHistory? {
        let prepStart = CFAbsoluteTimeGetCurrent()
        let prepared = await DisplayHistoryPreparer.prepareModelHistoryOffMain(
            rawMessages: rawMessages, mediaBaseURL: mediaBaseURL
        )
        let prepElapsed = (CFAbsoluteTimeGetCurrent() - prepStart) * 1000

        // A completed write during the off-main window changes the body-free
        // fingerprint; a started send/compaction/truncation flips the flags.
        let fingerprintAfter = await ChatStore.shared.sessionMessageFingerprint(
            sessionId: sessionId, deviceId: remoteDeviceId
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
            displayHistoryLogger.info("[SessionLoad][P2] ABANDON stale model preparation reason=\(reason) sid=\(sessionId.prefix(8)) gen=\(generation)/\(generationNow) sameSession=\(self.sessionId == sessionId) fpUnchanged=\(fingerprintUnchanged) processing=\(self.isProcessing) compacting=\(self.isCompacting) truncating=\(self.isTruncatingForRetry)")
            if self.sessionId == sessionId {
                if isProcessing || isCompacting || isTruncatingForRetry {
                    // A running turn owns the transcript now; reload once idle.
                    pendingSyncReloadOnIdle = true
                } else {
                    // A completed write landed while preparing: re-read once
                    // through the normal gated reload path.
                    Task { @MainActor [weak self] in
                        await self?.reloadMessagesFromDB(reason: "modelPrepStale")
                    }
                }
            }
            return nil
        }
        displayHistoryLogger.info("[SessionLoad][P2] prepared model-only sid=\(sessionId.prefix(8)) rows=\(rawMessages.count) agent=\(prepared.agentMessages.count) offMainMs=\(String(format: "%.1f", prepElapsed)) gen=\(generation)")
        return prepared
    }

    // MARK: - R19.2 P2: DB-backed display pages

    /// Read ONE older display page straight from SQLite (a real keyset `LIMIT`,
    /// turn-aligned by the store) and return it as ready-to-insert
    /// `ChatMessage`s for the list window.
    ///
    /// This is the DB half of "scroll up loads an earlier page". It reads only
    /// the page it needs — never the whole session — and it runs the SAME
    /// `buildDisplayMessages` merge pass loadSession uses, so a page built here
    /// is equivalent to the same rows built by a full load.
    ///
    /// It NEVER touches `agentHistory`: the model transcript is loaded in full
    /// by `loadSession`; paging is a display-only concern, so a caller that
    /// prepends these messages to the render window cannot make the model lose
    /// context.
    func loadOlderDisplayPageFromDB(
        before cursor: DisplayHistoryCursor,
        pageRowBudget: Int = DisplayHistoryPagePolicy.defaultPageRowBudget
    ) async -> (messages: [ChatMessage], hasEarlier: Bool, oldestCursor: DisplayHistoryCursor?)? {
        guard let sid = sessionId, remoteDeviceId == nil else { return nil }
        let page = await ChatStore.shared.loadDisplayPageBefore(
            sessionId: sid, cursor: cursor, pageRowBudget: pageRowBudget
        )
        guard !page.messages.isEmpty else { return nil }
        let showThinking = ProviderConfigStore.shared.inferenceConfig(for: sid)?.thinkingLevel.isEnabled ?? false
        let prepared = await DisplayHistoryPreparer.prepareOffMain(
            rawMessages: page.messages, showThinking: showThinking, mediaBaseURL: ChatStore.shared.minisBaseURL
        )
        let resolver: (MediaRef) -> URL = { ref in
            ChatStore.shared.minisBaseURL.appendingPathComponent(ref.relativePath)
        }
        let anchors = prepared.agentMessages.map { $0.anchorId }
        let ui = Self.buildDisplayMessages(
            rawMessages: page.messages,
            displayDrafts: prepared.displayDrafts,
            resolver: resolver,
            anchorIdForRawIndex: { idx in idx >= 0 && idx < anchors.count ? anchors[idx] : nil }
        )
        // R19.4 P2: the up-scroll page builder applies the same display-only
        // post passes as the bounded first screen, so a row loaded by paging
        // looks identical to the same row loaded by `loadSession` (orphaned
        // tool blocks finalized, not-sent user_ask runs grouped).
        Self.finalizeOrphanedToolBlocks(in: ui)
        for msg in ui where msg.role == .assistant {
            UserAskNotSentGrouping.annotate(msg.blocks)
        }
        return (ui, page.hasEarlier, page.descriptors.first?.cursor)
    }

    /// Resolve the DB cursor of the row that produced the OLDEST currently
    /// displayed message, by matching its `sourceSortOrder`. Returns nil when it
    /// cannot be resolved, in which case the caller keeps the in-memory plan.
    func oldestDisplayCursorForCurrentWindow() async -> DisplayHistoryCursor? {
        guard let sid = sessionId, let firstSortOrder = messages.first?.sourceSortOrder else { return nil }
        return await ChatStore.shared.displayCursor(sessionId: sid, sortOrder: firstSortOrder)
    }
}
