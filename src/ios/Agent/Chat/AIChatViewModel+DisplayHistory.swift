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
        return next
    }

    func current(for vm: AIChatViewModel) -> UInt64 {
        generations[ObjectIdentifier(vm)] ?? 0
    }

    /// Invalidates in-flight preparations for `vm` (session switch, teardown).
    func invalidate(for vm: AIChatViewModel) {
        let key = ObjectIdentifier(vm)
        generations[key] = (generations[key] ?? 0) &+ 1
    }

    func forget(_ vm: AIChatViewModel) {
        generations.removeValue(forKey: ObjectIdentifier(vm))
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
}
