import Foundation
import UIKit

// R20 integration for real send/load/clear paths. These helpers are on the
// MainActor, but all durable checks occur again inside the selected store.
extension AIChatViewModel {
    /// Reopen a durable private UUID using only its leased root. Raw rows go
    /// through the same off-main display/model conversion as an ordinary load,
    /// but every read, fingerprint and completion marker is private. Any
    /// failure leaves the VM closed; no ordinary-store fallback exists.
    func r20RecoverAndLoadPrivateSession(privateStore: R20EphemeralStore = .shared) async -> Bool {
        guard let sid = sessionId, !isProcessing, !r20IsSending, !isLoadingSession else { return false }
        let bindingGeneration = sessionGeneration
        isLoadingSession = true
        defer {
            isLoadingSession = false
            hasCompletedInitialLoad = true
        }
        do {
            let service = r20EphemeralStore ?? privateStore
            let lease: R20EphemeralLease
            if r20Domain == .ephemeral {
                lease = try await service.authorize(r20SessionHandle)
            } else {
                lease = try await service.reopenSession(id: sid)
                guard !Task.isCancelled, sessionId == sid, sessionGeneration == bindingGeneration else { return false }
                await r20RecoverEphemeralLease(lease, service: service)
            }
            guard lease.handle.id == sid, lease.handle.isEphemeral else { return false }
            guard r20Domain == .ephemeral, sessionId == sid,
                  r20LeasedEphemeralStore === lease.store,
                  r20CanCommit(lease.handle) else { return false }

            var rawMessages: [RawMessage] = []
            var cursor: R20MessageCursor?
            repeat {
                try Task.checkCancellation()
                let page = try await service.loadMessages(for: lease.handle,
                    page: .init(limit: 200, after: cursor, direction: .forward))
                rawMessages.append(contentsOf: page.messages)
                cursor = page.hasMore ? page.nextCursor : nil
            } while cursor != nil
            let showThinking = ProviderConfigStore.shared
                .inferenceConfig(for: sid)?.thinkingLevel.isEnabled ?? false
            let mediaBaseURL = lease.store.minisBaseURL
            let prepared = await DisplayHistoryPreparer.prepareOffMain(
                rawMessages: rawMessages, showThinking: showThinking,
                mediaBaseURL: mediaBaseURL
            )
            let fingerprint = await lease.store.sessionMessageFingerprint(
                sessionId: sid, deviceId: nil
            )
            // Preparation and the fingerprint yield. Commit only if this is
            // still the same leased private conversation and its run gate.
            guard !Task.isCancelled, !isProcessing, !r20IsSending,
                  self.sessionId == sid, sessionGeneration == bindingGeneration, r20Domain == .ephemeral,
                  r20LeasedEphemeralStore === lease.store,
                  r20CanCommit(lease.handle) else { return false }
            let resolver: (MediaRef) -> URL = { ref in
                mediaBaseURL.appendingPathComponent(ref.relativePath)
            }
            let ui = Self.buildDisplayMessages(
                rawMessages: rawMessages, displayDrafts: prepared.displayDrafts,
                resolver: resolver
            )
            Self.finalizeOrphanedToolBlocks(in: ui)
            for message in ui where message.role == .assistant {
                UserAskNotSentGrouping.annotate(message.blocks)
            }
            r20ResetVolatilePresentation()
            messages = ui
            agentHistory = prepared.agentMessages
            lastKnownDbSortOrder = rawMessages.last?.sortOrder ?? 0
            lastKnownDbCount = rawMessages.count
            lastKnownMessageFingerprint = fingerprint
            r20MarkPrivateModelHistoryLoaded()
            r20PolicyNotice = nil
            return true
        } catch {
            // A failed private read never replaces the last good transcript.
            return false
        }
    }

    /// The draft ID must be a UUID so the very same private root can be opened
    /// by R20EphemeralStore without persisting an ordinary placeholder row.
    func r20ResetDraftIdentityFromDraftID(_ id: String?) {
        if let id, let uuid = UUID(uuidString: id), id.lowercased() == uuid.uuidString.lowercased() {
            r20DraftIdentity = uuid.uuidString.lowercased()
        } else if let id, id.hasPrefix("__new__"), let uuid = UUID(uuidString: String(id.dropFirst(7))) {
            r20DraftIdentity = uuid.uuidString.lowercased()
        }
        r20InvalidateFrozenPromptForPolicy()
    }

    /// Complete the one-shot send transition and lease the private root. This
    /// is called inside the already registered task, before any attachment or
    /// message bytes can be written. All errors retain the draft for retry.
    func r20OpenPreparedSession(pendingBubbleID: UUID) async throws -> Bool {
        guard r20IsSending, r20Domain == .ephemeral,
              let pending = r20PendingSend,
              let service = r20EphemeralStore, var record = r20BurnRecord else { return false }
        let lease = try await service.ensureSession(requestedID: record.rootID,
                                                    durationSeconds: record.durationSeconds)
        guard lease.handle == pending.handle, lease.handle.domain == .ephemeral, lease.handle.id == record.rootID,
              SessionGenerationStore.shared.isCurrent(lease.handle) else { throw R20StorageError.generationStale }
        if pending.previousRecord == nil {
            let existing = try await service.loadMessages(for: lease.handle, page: .init(limit: 1))
            // Ignore only this send's optimistic bubble, not durable history.
            guard existing.messages.isEmpty, agentHistory.isEmpty, messages.count == 1,
                  messages.first?.id == pendingBubbleID,
                  messages.first?.awaitingHistoryEntry == true else {
                throw R20StorageError.database("private draft was already materialized")
            }
        }
        guard !Task.isCancelled, r20IsSending, r20PendingSend == pending else { return false }
        r20LeasedEphemeralStore = lease.store
        r20DraftIdentity = record.rootID
        record.handle = lease.handle
        r20BurnRecord = record
        // sessionId is deliberately not assigned until durable beginTurn
        // succeeds, so an interrupted draft does not adopt an uncommitted row.
        r20BurnEnabled = true
        r20BurnDeadline = lease.expiresAt
        let begun = try await service.beginTurn(for: lease.handle)
        guard r20IsSending, r20PendingSend == pending,
              SessionGenerationStore.shared.isCurrent(lease.handle),
              r20BurnRecord?.handle == lease.handle else { throw R20StorageError.generationStale }
        record.handle = lease.handle
        record.state = .running
        record.runID = String(begun.runGeneration)
        record.lastActivityAt = begun.lastActivityAt ?? Date()
        record.expiresAt = begun.expiresAt
        r20BurnRecord = record
        r20EphemeralRunGeneration = begun.runGeneration
        ProviderConfigStore.shared.registerPrivateRoute(record.rootID)
        if sessionId == nil { sessionId = record.rootID }
        if pending.previousRecord == nil { flushPendingThinkingLevel() }
        r20BurnDeadline = begun.expiresAt ?? lease.expiresAt
        r20InvalidateFrozenPromptForPolicy()
        r20EnsureDeadlineWatcher()
        if pending.previousRecord == nil { r20MarkPrivateModelHistoryLoaded() }
        r20PolicyNotice = nil
        return true
    }

    /// Ordinary persistent creation is used for normal conversations only.
    /// Ephemeral sessions already exist before their first message and cannot
    /// accidentally create an ordinary row with the same UUID.
    func r20EnsureOrdinarySession() async -> Bool {
        if r20Domain == .ephemeral {
            return sessionId != nil && r20LeasedEphemeralStore != nil && r20CanCommit(r20SessionHandle)
        }
        guard !r20HasUnleasedPrivateRoot else { return false }
        guard sessionId == nil else { return true }
        let sid = await ensureSessionReturningId()
        return !sid.isEmpty && r20Domain == .persistent
    }

    func r20ResetVolatilePresentation() {
        resetStreamingDisplayState(reason: "sessionLifecycle", sessionHandle: r20SessionHandle)
        pendingMessageSaveFailures.removeAll()
        pendingMessagePartsUpdates.removeAll()
        pendingR20ToolBatch = nil
        promptQueue.removeAll()
        messages.removeAll()
        agentHistory.removeAll()
        toolSnapshots.removeAll()
        cachedLatestMarker = nil
        sessionCompactionCount = 0
        errorMessage = nil
        toolLoopDetector.reset()
        toolPreviewVisibility.reset()
    }

    /// Install a freshly validated private lease in a VM opened by ID. No
    /// ordinary row is read or created as fallback. The store is the actor
    /// lease whose files were protected before the first SQLite statement.
    func r20AdoptEphemeralLease(_ lease: R20EphemeralLease, record: BurnSessionRecord,
                                privateStore: R20EphemeralStore = .shared) {
        guard lease.handle.domain == .ephemeral, lease.handle.id == sessionId,
              lease.handle.generation == SessionGenerationStore.shared.current(domain: .ephemeral, id: lease.handle.id).generation else { return }
        ProviderConfigStore.shared.registerPrivateRoute(lease.handle.id)
        r20EphemeralStore = privateStore
        r20LeasedEphemeralStore = lease.store
        r20BurnRecord = record
        r20Domain = .ephemeral
        r20BurnEnabled = true
        r20BurnDurationSeconds = record.durationSeconds
        r20BurnDeadline = record.expiresAt
        r20InvalidateFrozenPromptForPolicy()
    }

    /// Ordinary clear is one fenced operation. All callbacks are invalidated
    /// before cancellation; the SQLite intent is committed before UI publishes
    /// an empty transcript. Preferences (memory/model/burn) remain untouched.
    func r20BeginClearConversation() async -> Bool {
        guard !r22KeepingChat, !isProcessing, !isCompacting, pendingR20ToolBatch == nil else {
            r20PolicyNotice = AppLocalized("Wait for the current operation to finish before clearing.")
            return false
        }
        let handle = r20SessionHandle
        guard r20CanCommit(handle) else { return false }
        let next = SessionGenerationStore.shared.advance(domain: handle.domain, id: handle.id)
        let fenced = SessionHandle(domain: handle.domain, id: handle.id, generation: next.generation)
        resetStreamingDisplayState(reason: "clear", sessionHandle: handle)
        idleSummaryTask?.cancel()
        compactTask?.cancel()
        memorySaveTask?.cancel()
        currentTask?.cancel()
        promptQueue.removeAll()
        pendingMessageSaveFailures.removeAll()
        pendingMessagePartsUpdates.removeAll()
        pendingR20ToolBatch = nil
        r20PendingSend = nil
        if handle.domain == .ephemeral {
            guard let service = r20EphemeralStore else { return false }
            do {
                let committed = try await service.withStore(for: fenced) { store, _ in
                    await store.r20ClearMessagesChecked(sessionId: handle.id, handle: fenced)
                }
                guard committed, r20SessionHandle.id == handle.id, r20SessionHandle.domain == handle.domain else { return false }
                NotificationCenter.default.post(name: .r24PrivateLineChanged, object: handle.id)
                r20ResetVolatilePresentation()
                r20InvalidateFrozenPromptForPolicy()
                return true
            } catch {
                r20PolicyNotice = AppLocalized("Could not clear this conversation. No messages were removed.")
                return false
            }
        }
        let committed = await ChatStore.shared.r20ClearMessagesChecked(sessionId: handle.id, handle: fenced)
        guard committed, r20SessionHandle.id == handle.id, r20SessionHandle.domain == handle.domain else {
            r20PolicyNotice = AppLocalized("Could not clear this conversation. No messages were removed.")
            return false
        }
        r20ResetVolatilePresentation()
        r20InvalidateFrozenPromptForPolicy()
        return true
    }

    /// Delete is not stop: all callers, scheduled descendants and the write
    /// generation are invalidated before the root leaves the visible world.
    func r20DeleteSessionNow() async -> Bool {
        guard !isHelper, !isProcessing, !isCompacting, pendingR20ToolBatch == nil else {
            r20PolicyNotice = AppLocalized("Wait for the current operation to finish before deleting.")
            return false
        }
        if r20Domain == .ephemeral { return await r20BurnNow() }
        guard let id = sessionId else { return false }
        let handle = r20SessionHandle
        guard handle.domain == .persistent, r20CanCommit(handle) else { return false }
        let next = SessionGenerationStore.shared.advance(domain: .persistent, id: id)
        let fenced = SessionHandle(domain: .persistent, id: id, generation: next.generation)
        resetStreamingDisplayState(reason: "delete", sessionHandle: handle)
        idleSummaryTask?.cancel()
        compactTask?.cancel()
        memorySaveTask?.cancel()
        currentTask?.cancel()
        AgentJobRegistry.shared.cancelAll(parent: id, reason: "sessionDeleted")
        AgentJobRegistry.shared.cancelAll(session: id, reason: "sessionDeleted")
        AgentJobRegistry.shared.cancelScheduled(createdBy: id, reason: "sessionDeleted", silent: true)
        if let sid = fsSessionId ?? sessionId {
            _ = ISHExecutionCoordinator.stopAllNonisolated(sessionId: sid, ownerId: sessionId)
        }
        BrowserUseOffloadBridge.releasePool(forSession: id)
        let deleted = await ChatStore.shared.r20DeleteSessionChecked(id, handle: fenced)
        guard deleted else {
            r20PolicyNotice = AppLocalized("Could not delete this conversation. Its messages were not removed.")
            return false
        }
        r20ResetVolatilePresentation()
        MemoryInjectionPolicy.resetSessionOverrides(sessionId: id)
        r20InvalidateFrozenPromptForPolicy()
        NotificationCenter.default.post(name: .r20SessionDidDelete, object: id)
        return true
    }
}

extension Notification.Name {
    static let r20SessionDidDelete = Notification.Name("com.openminis.r20.sessionDeleted")
}
