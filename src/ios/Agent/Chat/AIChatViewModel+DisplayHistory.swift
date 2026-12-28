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
        guard let sid = sessionId else { return nil }
        // R19.6 P2: remote read-only sessions page `remote_messages` with the
        // SAME canonical keyset instead of refusing to up-scroll.
        let page: DisplayHistoryStorePage
        if let deviceId = remoteDeviceId {
            page = await ChatStore.shared.loadRemoteDisplayPageBefore(
                sessionId: sid, deviceId: deviceId, cursor: cursor, pageRowBudget: pageRowBudget
            )
        } else {
            page = await ChatStore.shared.loadDisplayPageBefore(
                sessionId: sid, cursor: cursor, pageRowBudget: pageRowBudget
            )
        }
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
        return (ui, page.hasEarlier, page.boundaryCursor ?? page.descriptors.first?.cursor)
    }

    /// Resolve the DB cursor of the row that produced the OLDEST currently
    /// displayed message, by matching its `sourceSortOrder`. Returns nil when it
    /// cannot be resolved, in which case the caller keeps the in-memory plan.
    func oldestDisplayCursorForCurrentWindow() async -> DisplayHistoryCursor? {
        guard let sid = sessionId, let firstSortOrder = messages.first?.sourceSortOrder else { return nil }
        // R19.6 P2: resolve by the oldest row's STABLE persisted id first —
        // ties on sort_order/timestamp never select a different row.
        if let deviceId = remoteDeviceId,
           let firstId = messages.first?.sourceMessageId {
            return await ChatStore.shared.remoteMessageOrderCursor(
                sessionId: sid, deviceId: deviceId, id: firstId
            )
        }
        return await ChatStore.shared.displayCursor(
            sessionId: sid, sortOrder: firstSortOrder, id: messages.first?.sourceMessageId
        )
    }

    /// Resolve a rendered row's cursor by its own persisted identity. A plain
    /// sort_order lookup is ambiguous for older transcripts containing ties;
    /// using the id also keeps local and read-only remote rows in their own DB.
    func displayCursorForRenderedRow(sortOrder: Int, sourceMessageId: String?) async -> DisplayHistoryCursor? {
        guard let sid = sessionId else { return nil }
        if let deviceId = remoteDeviceId {
            guard let sourceMessageId, !sourceMessageId.isEmpty else { return nil }
            return await ChatStore.shared.remoteMessageOrderCursor(
                sessionId: sid, deviceId: deviceId, id: sourceMessageId
            )
        }
        return await ChatStore.shared.displayCursor(
            sessionId: sid, sortOrder: sortOrder, id: sourceMessageId
        )
    }

    /// R19.6 P2: the COMPLETE persisted transcript as display objects for
    /// in-chat search. Reads all rows in bounded keyset segments, converts
    /// display-only off main, then reuses the exact live `ChatMessage`
    /// objects for rows already in the bounded window (so highlight keys match
    /// what is on screen). Rows outside the window get deterministic ids from
    /// their persisted row id, so match identity is stable across refreshes.
    func completePersistedSearchMessages() async -> [ChatMessage] {
        guard let sid = sessionId else { return messages }
        let raw: [RawMessage]
        if let deviceId = remoteDeviceId {
            raw = await ChatStore.shared.loadAllRemoteMessagesSegmented(sessionId: sid, deviceId: deviceId)
        } else {
            raw = await ChatStore.shared.loadAllMessagesSegmented(sessionId: sid)
        }
        guard !raw.isEmpty else { return messages }
        let showThinking = ProviderConfigStore.shared.inferenceConfig(for: sid)?.thinkingLevel.isEnabled ?? false
        let drafts = await DisplayHistoryPreparer.prepareDisplayDraftsOffMain(
            rawMessages: raw, showThinking: showThinking, mediaBaseURL: ChatStore.shared.minisBaseURL
        )
        let resolver: (MediaRef) -> URL = { ref in
            ChatStore.shared.minisBaseURL.appendingPathComponent(ref.relativePath)
        }
        var liveIdByRawId: [String: UUID] = [:]
        var liveByMessageId: [UUID: ChatMessage] = [:]
        for msg in messages {
            liveByMessageId[msg.id] = msg
            if let rawId = msg.sourceMessageId { liveIdByRawId[rawId] = msg.id }
        }
        let built = Self.buildDisplayMessages(
            rawMessages: raw,
            displayDrafts: drafts,
            resolver: resolver,
            anchorIdForRawIndex: nil,
            idForRawIndex: { idx in
                guard idx >= 0, idx < raw.count else { return nil }
                let rawId = raw[idx].id
                if let live = liveIdByRawId[rawId] { return live }
                return Self.stableSearchMessageId(forRawId: rawId)
            }
        )
        var result = built.map { liveByMessageId[$0.id] ?? $0 }
        // Include live-only tail rows that are not persisted yet (e.g. the
        // assistant text still streaming when title generation runs), without
        // duplicating a just-persisted live copy of a row already built.
        let rawIds = Set(raw.map(\.id))
        for msg in messages {
            if let sourceId = msg.sourceMessageId, rawIds.contains(sourceId) { continue }
            if let sourceId = msg.sourceMessageId, result.contains(where: { $0.sourceMessageId == sourceId }) { continue }
            if msg.role == .compactDivider || msg.role == .systemInfo { continue }
            // R19.6 audit fix: dedupe ONLY by stable identity. Content/role
            // equality used to collapse a live-only message that merely had
            // the same text as an earlier persisted message — legitimate
            // duplicate sends (e.g. the user sending "继续" twice) vanished
            // from search/title context. A persisted row that corresponds to
            // this live row is already matched by id/sourceMessageId above.
            let duplicate = result.contains { existing in existing.id == msg.id }
            if !duplicate { result.append(msg) }
        }
        return result
    }

    /// Deterministic UUID for a persisted row outside the loaded window:
    /// UUID-shaped DB ids are reused verbatim; anything else gets a stable
    /// FNV-1a-derived UUID (never a random UUID that breaks match relocation).
    nonisolated static func stableSearchMessageId(forRawId rawId: String) -> UUID {
        if let uuid = UUID(uuidString: rawId) { return uuid }
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for byte in rawId.utf8 {
            h1 = (h1 ^ UInt64(byte)) &* 0x100000001b3
            h2 = (h2 ^ UInt64(byte &+ 0x5a)) &* 0x100000001b3
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: h1 >> UInt64(56 - i * 8))
            bytes[8 + i] = UInt8(truncatingIfNeeded: h2 >> UInt64(56 - i * 8))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                           bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
