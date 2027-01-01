import Foundation
import UIKit
import UserNotifications

// Burn is a domain transition on the VM, not a visual mask over a persistent
// conversation. Once sent, a draft cannot change domain in place.
extension AIChatViewModel {
    var r20AllowsEphemeralWorkspaceUI: Bool { false }

    /// Read-only preview for the empty card. Applying it repeatedly never
    /// changes a loaded chat, resets a deadline or writes the raw memory bit.
    func r20ApplyBurnDraftDefaults(_ defaults: BurnDefaults) {
        guard sessionId == nil, !isProcessing, !isHelper, r20Domain == .persistent,
              messages.isEmpty, r20EphemeralStore == nil else { return }
        guard let duration = BurnPreferences.validatedDuration(defaults.durationSeconds) else { return }
        let previousEnabled = r20BurnEnabled
        if previousEnabled && !defaults.enabled {
            r22ForgetPrivateMemory(r20DraftIdentity)
            ProviderConfigStore.shared.forgetPrivateRoute(r20DraftIdentity)
        }
        r20BurnEnabled = defaults.enabled
        r20BurnDurationSeconds = duration
        r20BurnDeadline = nil
        let nextRecord = BurnSessionRecord(
            rootID: r20DraftIdentity, handle: SessionHandle(domain: .ephemeral, id: r20DraftIdentity, generation: SessionGenerationStore.shared.current(domain: .ephemeral, id: r20DraftIdentity).generation), state: .draft,
            durationSeconds: duration, lastActivityAt: Date(), idleSince: nil, expiresAt: nil,
            reminderEnabled: defaults.remindDayBefore, suppressMemory: defaults.suppressMemory,
            rawMemoryPreference: sessionMemoryEnabled, policyRevision: r20PolicyRevision
        )
        r20BurnRecord = defaults.enabled ? nextRecord : nil
        if previousEnabled != defaults.enabled { r20InvalidateFrozenPromptForPolicy() }
    }

    /// A blank conversation can toggle modes before its first durable content.
    /// A sent conversation can only start a new empty draft of the requested
    /// mode; its original records stay in their original domain.
    @discardableResult
    func r20SetBurnEnabled(_ enabled: Bool) -> Bool {
        guard sessionId == nil, !isProcessing, !isHelper, r20Domain == .persistent,
              messages.isEmpty, r20EphemeralStore == nil else { return false }
        let preferences = BurnPreferences.load()
        r20ApplyBurnDraftDefaults(BurnDefaults(
            durationSeconds: preferences.lastDurationSeconds, enabled: enabled,
            remindDayBefore: preferences.remindDayBefore, suppressMemory: preferences.suppressMemory
        ))
        return r20BurnEnabled == enabled
    }

    @discardableResult
    func r20SetBurnDuration(_ seconds: TimeInterval) -> Bool {
        guard !r22KeepingChat else { return false }
        guard let valid = BurnPreferences.validatedDuration(seconds) else { return false }
        if sessionId == nil {
            guard !isProcessing, !isHelper, messages.isEmpty else { return false }
            r20BurnDurationSeconds = valid
            r20BurnRecord?.durationSeconds = valid
            r20BurnRecord?.rawMemoryPreference = sessionMemoryEnabled
            return true
        }
        guard r20Domain == .ephemeral, r20BurnEnabled, let record = r20BurnRecord,
              record.handle == r20SessionHandle, !isProcessing, !isHelper,
              record.state == .idle, !record.isExpired(at: Date()) else { return false }
        var updated = record
        guard updated.changeDuration(seconds: valid, at: Date()), let deadline = updated.expiresAt else { return false }
        r20BurnDurationSeconds = valid
        r20BurnRecord = updated
        guard let service = r20EphemeralStore else { return false }
        let handle = updated.handle
        r20BurnRecord = updated
        r20BurnDeadline = deadline
        Task { @MainActor [weak self] in
            do {
                let stored = try await service.changeDuration(seconds: valid, for: handle)
                guard let self, self.r20BurnRecord?.handle == handle,
                      self.isProcessing == false, let authoritative = stored.expiresAt else { return }
                self.r20BurnDeadline = authoritative
                NotificationCenter.default.post(name: .r24PrivateLineChanged, object: handle.id)
                self.r20BurnRecord?.expiresAt = authoritative
                self.r20BurnRecord?.state = .idle
                self.r20BurnRecord?.idleSince = updated.idleSince
                self.r20ScheduleBurnReminder(record: self.r20BurnRecord)
                self.r20InvalidateFrozenPromptForPolicy()
            } catch {
                guard let self, self.r20BurnRecord?.handle == handle else { return }
                self.r20BurnRecord = record
                self.r20BurnDeadline = record.expiresAt
                self.r20PolicyNotice = AppLocalized("Could not save the new duration. The previous duration is still in effect.")
                if case R20StorageError.expired = error { await self.r20PurgeEphemeralIfNeeded() }
            }
        }
        return true
    }

    /// This is a pure, repeatable preflight at the SEND boundary. It cannot
    /// mutate state: the UI uses it to protect a rejected draft. The actual
    /// one-shot lease is opened inside the registered send task.
    func r20PrepareForSend() -> Bool {
        guard !r22KeepingChat else { return false }
        guard remoteDeviceId == nil, !isHelper, !isProcessing, pendingR20ToolBatch == nil,
              !r20IsSending, r20PendingSend == nil else { return false }
        if let deadline = r20BurnDeadline, Date() >= deadline {
            r20PolicyNotice = AppLocalized("This conversation has expired and cannot be sent again.")
            return false
        }
        if r20Domain == .persistent {
            if r20BurnEnabled {
                guard r20DraftIdentity != "", sessionId == nil || sessionId == r20DraftIdentity,
                      messages.isEmpty, agentHistory.isEmpty,
                      BurnPreferences.validatedDuration(r20BurnDurationSeconds) != nil else { return false }
            }
            return true
        }
        guard let record = r20BurnRecord, r20EphemeralStore != nil,
              record.handle == r20SessionHandle, !record.isExpired(at: Date()),
              record.state == .draft || record.state == .idle else { return false }
        return true
    }

    /// Atomically reserve the single transition after input validation. Lease
    /// creation is performed by r20OpenPreparedSession inside the new task;
    /// if it fails, r20AbortSendPreparation restores the draft and deadline.
    func r20ReservePreparedSend(privateStore: R20EphemeralStore = .shared) -> Bool {
        guard r20PrepareForSend() else { return false }
        if r20Domain == .persistent {
            if r20BurnEnabled {
                let draftID = r20DraftIdentity
                let handle = SessionHandle(domain: .ephemeral, id: draftID,
                                           generation: SessionGenerationStore.shared.current(domain: .ephemeral, id: draftID).generation)
                let preferences = BurnPreferences.load()
                var record = BurnSessionRecord(
                    rootID: draftID, handle: handle, state: .draft, durationSeconds: r20BurnDurationSeconds,
                    lastActivityAt: Date(), idleSince: nil, expiresAt: nil,
                    reminderEnabled: preferences.remindDayBefore, suppressMemory: r20BurnRecord?.suppressMemory ?? preferences.suppressMemory,
                    rawMemoryPreference: sessionMemoryEnabled, policyRevision: r20PolicyRevision
                )
                record.readOnlyRecallOverride = r20BurnRecord?.readOnlyRecallOverride
                guard record.acceptSend(at: Date()), let deadline = record.expiresAt else { return false }
                r20PendingSend = R20PendingSend(
                    handle: handle, previousRecord: nil, previousDeadline: nil,
                    draftRecord: r20BurnRecord
                )
                r20BurnRecord = record
                r20BurnDeadline = deadline
                r20EphemeralStore = privateStore
                r20IsSending = true
                r20LeasedEphemeralStore = nil
                r20Domain = .ephemeral
            } else { r20IsSending = true }
            return true
        }
        guard let previous = r20BurnRecord, var updated = Optional(previous) else { return false }
        updated.rawMemoryPreference = sessionMemoryEnabled
        updated.handle = r20SessionHandle
        guard updated.acceptSend(at: Date()) else { return false }
        r20PendingSend = R20PendingSend(handle: updated.handle, previousRecord: previous,
                                        previousDeadline: r20BurnDeadline, draftRecord: nil)
        r20BurnRecord = updated
        r20BurnDeadline = updated.expiresAt
        r20ScheduleBurnReminder(record: nil)
        r20IsSending = true
        return true
    }

    /// Idempotent success acknowledgement after the registered task has
    /// accepted the turn. Pending rollback information is cleared only here.
    func r20FinishSendPreparation() {
        if r20Domain == .ephemeral { r22CommitPrivateMemory() }
        r20IsSending = false
        r20PendingSend = nil
    }

    /// Called on cancellation or a failure before the first user turn commits.
    /// It rolls back the local running state, never removing a remote message.
    func r20AbortSendPreparation() {
        if let pending = r20PendingSend, r20BurnRecord?.handle == pending.handle {
            let handle = pending.handle
            let runGeneration = r20EphemeralRunGeneration
            let service = r20EphemeralStore
            r20BurnRecord = pending.previousRecord
            r20BurnDeadline = pending.previousDeadline
            if pending.previousRecord == nil {
                let ownsEmptyRoot = r20LeasedEphemeralStore != nil
                r20EphemeralStore = nil
                r20LeasedEphemeralStore = nil
                r20EphemeralRunGeneration = 0
                r20BurnEnabled = true
                r20Domain = .persistent
                if ownsEmptyRoot {
                    r22ForgetPrivateMemory(handle.id)
                    r20DraftIdentity = UUID().uuidString.lowercased()
                    ProviderConfigStore.shared.retryPrivateRoute(from: handle.id, to: r20DraftIdentity, draft: self)
                }
                if sessionId == handle.id { sessionId = nil }
                r20DeadlineWatcher?.cancel()
                r20DeadlineWatcher = nil
                if let draft = pending.draftRecord {
                    let draftHandle = SessionGenerationStore.shared.current(domain: .ephemeral, id: r20DraftIdentity)
                    var restored = BurnSessionRecord(
                        rootID: r20DraftIdentity, handle: draftHandle, state: .draft,
                        durationSeconds: draft.durationSeconds, lastActivityAt: Date(), idleSince: nil, expiresAt: nil,
                        reminderEnabled: draft.reminderEnabled, suppressMemory: draft.suppressMemory,
                        rawMemoryPreference: draft.rawMemoryPreference, policyRevision: draft.policyRevision)
                    restored.readOnlyRecallOverride = r22PrivateConsent(for: draftHandle)
                    r20BurnRecord = restored
                }
                // A root may already have been leased even though its first
                // turn never committed. Fence it and let the service delete it
                // through the normal journal; no ordinary database fallback.
                if ownsEmptyRoot, let service {
                    Task { @MainActor in
                        try? await service.requestDeletion(handle, reason: .deleted, at: Date())
                    }
                }
                r20InvalidateFrozenPromptForPolicy()
            } else if let service, runGeneration > 0 {
                // An existing private conversation that failed before its user
                // row committed returns to idle without granting a fresh TTL
                // beyond the service-authoritative deadline.
                r20EphemeralRunGeneration = 0
                Task { @MainActor [weak self] in
                    do {
                        let settled = try await service.settleTurn(for: handle, runGeneration: runGeneration, at: Date())
                        guard let self, let deadline = settled.expiresAt,
                              self.r20SessionHandle == handle else { return }
                        self.r20BurnDeadline = deadline
                        if self.r20BurnRecord?.handle == handle {
                            self.r20BurnRecord?.expiresAt = deadline
                            self.r20BurnRecord?.state = .idle
                            self.r20BurnRecord?.idleSince = Date()
                            self.r20ScheduleBurnReminder(record: self.r20BurnRecord)
                        }
                    } catch {
                        // Expiry or a failed authorization stays closed; the
                        // deadline monitor will purge an unrecoverable root.
                    }
                }
            }
        }
        r20IsSending = false
        r20PendingSend = nil
    }

    /// Reloading/opening an ephemeral root that is already running after a
    /// process restart never resumes an unknown external side effect. Its
    /// last committed activity is the conservative idle anchor.
    func r20RecoverEphemeralLease(_ lease: R20EphemeralLease, now: Date = Date(), service: R20EphemeralStore = .shared) async {
        let generation = sessionGeneration
        let originalID = sessionId
        guard lease.handle.isEphemeral, originalID == nil || originalID == lease.handle.id else { return }
        let durable: R20EphemeralRecord
        do {
            // Only the storage actor knows whether the prior process died.
            // Never settle a live sibling VM's in-flight turn from the UI.
            durable = try await service.recoverInterruptedTurn(for: lease.handle, at: now)
        } catch {
            return
        }
        guard !Task.isCancelled, sessionGeneration == generation, sessionId == originalID,
              SessionGenerationStore.shared.isCurrent(lease.handle) else { return }
        ProviderConfigStore.shared.registerPrivateRoute(lease.handle.id)
        r20DraftIdentity = lease.handle.id
        r20LeasedEphemeralStore = lease.store
        r20EphemeralStore = service
        sessionId = lease.handle.id
        r20Domain = .ephemeral
        r20BurnEnabled = true
        r20BurnDeadline = durable.expiresAt ?? lease.expiresAt
        r20EphemeralRunGeneration = 0
        let saved = BurnPreferences.load()
        var record = BurnSessionRecord(
            rootID: lease.handle.id, handle: lease.handle, state: durable.state,
            durationSeconds: durable.durationSeconds, lastActivityAt: durable.lastActivityAt ?? now,
            idleSince: durable.idleSince, expiresAt: durable.expiresAt ?? lease.expiresAt,
            reminderEnabled: saved.remindDayBefore, suppressMemory: durable.suppressMemory,
            rawMemoryPreference: durable.rawMemoryPreference, policyRevision: durable.policyRevision,
            runID: String(durable.runGeneration)
        )
        record.readOnlyRecallOverride = r22PrivateConsent(for: lease.handle)
        r20BurnRecord = record
        r20BurnDurationSeconds = record.durationSeconds
        sessionMemoryEnabled = record.rawMemoryPreference
        r20InvalidateFrozenPromptForPolicy()
        r20EnsureDeadlineWatcher()
        if now >= lease.expiresAt { _ = await r20BurnNow() }
    }

    @MainActor
    private func r20PurgeEphemeralIfNeeded() async {
        _ = await r20BurnNow()
    }

    /// Only reached after a separate, explicit opt-in to ordinary storage.
    /// The private root remains authoritative until the ordinary commit succeeds.
    func r22KeepChat(_ owner: SessionHandle) async {
        guard !r22KeepingChat, !r21PurgeInProgress, owner.isEphemeral,
              owner == r20SessionHandle, let lease = r20LeasedEphemeralStore,
              let service = r20EphemeralStore, r20CanCommit(owner),
              r20BurnRecord?.state == .idle, !isProcessing, !isCompacting,
              !r20IsSending, !isLoadingSession, pendingR20ToolBatch == nil,
              pendingMessageSaveFailures.isEmpty, pendingMessagePartsUpdates.isEmpty,
              attachments.isEmpty, pastedTexts.isEmpty,
              inputText.isEmpty, promptQueue.isEmpty else {
            MinisToast.show(R20UIStrings.text("请先处理草稿，等当前任务和保存完成后再关闭阅后即焚。", "Finish this turn and clear any draft or unsaved messages first."))
            return
        }
        r22KeepingChat = true
        defer {
            r22KeepingChat = false
            if r20BurnDeadline != nil { r20EnsureDeadlineWatcher() }
        }
        do {
            let modelID = currentContextModelId() ?? cachedSessionModelId
            let id = try await service.withStore(for: owner) { store, _ in
                guard store === lease else { throw CancellationError() }
                let snapshot = try await store.r22KeepSnapshot(for: owner)
                guard await MainActor.run(body: {
                    self.r20CanCommit(owner) && !self.isProcessing && self.r22KeepingChat &&
                    self.inputText.isEmpty && self.attachments.isEmpty && self.pastedTexts.isEmpty
                }), !Task.isCancelled else { throw CancellationError() }
                return try await ChatStore.shared.r22Keep(snapshot: snapshot, modelID: modelID, memoryEnabled: false)
            }
            // Do not emit a burn dismissal for a conversion. The list switches
            // only if this same chat is still the current destination.
            r20DeadlineWatcher?.cancel()
            r20ScheduleBurnReminder(record: nil)
            r22ForgetPrivateMemory(owner.id)
            ProviderConfigStore.shared.forgetPrivateRoute(owner.id)
            r20BurnRecord?.state = .closing
            r20BurnDeadline = nil
            _ = SessionGenerationStore.shared.advance(domain: .ephemeral, id: owner.id)
            r20LeasedEphemeralStore = nil
            messages.removeAll()
            agentHistory.removeAll()
            toolSnapshots.removeAll()
            NotificationCenter.default.post(name: .r22DidKeepChat, object: owner.id, userInfo: ["newID": id])
            ViewModelCache.shared.remove(sessionId: owner.id)
            do {
                _ = try await service.requestDeletion(owner, reason: .deleted)
                MinisToast.show(R20UIStrings.text("已保留为普通会话", "Saved as a regular chat"))
            } catch {
                MinisToast.show(R20UIStrings.text("普通会话已保存，旧临时副本仍待清理。", "Chat saved. Cleanup of the temporary copy is pending."))
            }
            NotificationCenter.default.post(name: .sessionDidCreate, object: id)
        } catch {
            MinisToast.show(R20UIStrings.text("未能完整保留，未关闭阅后即焚。请检查剩余时间和存储空间。", "Could not save the full chat. Burn is still on. Check time and storage."))
        }
    }

    /// Revoke access and all writers first, then close SQLite and reclaim only
    /// the validated ephemeral root. A failed removal stays fenced and pending.
    @discardableResult
    func r20BurnNow() async -> Bool {
        guard !r22KeepingChat, !r21PurgeInProgress, r20Domain == .ephemeral, let store = r20EphemeralStore else { return false }
        // The first attempt revokes the write epoch even if physical removal
        // fails. A retry must use the original handle, never the new epoch.
        let current = r20SessionHandle
        let handle: SessionHandle
        if let record = r20BurnRecord, record.state == .closing {
            handle = record.handle
        } else {
            // Clear may have advanced the live epoch since the last turn.
            handle = current
        }
        guard handle.isEphemeral, handle.id == current.id else { return false }
        r21PurgeInProgress = true
        r22ForgetPrivateMemory(handle.id)
        ProviderConfigStore.shared.forgetPrivateRoute(handle.id)
        defer { r21PurgeInProgress = false }
        let animate = UIApplication.shared.applicationState == .active && !UIAccessibility.isReduceMotionEnabled
        let started = ProcessInfo.processInfo.systemUptime
        r20DeadlineWatcher?.cancel()
        r20DeadlineWatcher = nil
        if r20BurnRecord?.rootID == handle.id {
            r20BurnRecord?.handle = handle
            r20BurnRecord?.state = .closing
        }
        r20BurnDeadline = nil
        r20PolicyNotice = AppLocalized("This conversation is being deleted from this device.")
        if handle == current {
            SessionGenerationStore.shared.advance(domain: .ephemeral, id: handle.id)
        }
        NotificationCenter.default.post(name: .r24PrivateLineChanged, object: handle.id)
        resetStreamingDisplayState(reason: "burn", sessionHandle: handle)
        idleSummaryTask?.cancel()
        compactTask?.cancel()
        memorySaveTask?.cancel()
        currentTask?.cancel()
        currentTask = nil
        isProcessing = false
        endBackgroundProcessing()
        pendingR20ToolBatch = nil
        r20PendingSend = nil
        r20IsSending = false
        promptQueue.removeAll()
        messages.removeAll()
        agentHistory.removeAll()
        toolSnapshots.removeAll()
        r20LeasedEphemeralStore = nil
        r20EphemeralRunGeneration = 0
        r20InvalidateFrozenPromptForPolicy()
        r20ScheduleBurnReminder(record: nil)
        AgentJobRegistry.shared.cancelAll(parent: handle.id, reason: "expired")
        AgentJobRegistry.shared.cancelAll(session: handle.id, reason: "expired")
        do {
            _ = try await store.requestDeletion(handle, reason: .deleted)
            // The data is fenced and purged first. Never animate a cached transcript.
            let remaining = R22BurnCover.duration + 0.06 - (ProcessInfo.processInfo.systemUptime - started)
            if animate && remaining > 0 {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { c.resume() }
                }
            }
            // Other windows must learn of success even if this VM switched
            // while waiting for storage or the burn cover. Never reset a new draft.
            defer { NotificationCenter.default.post(name: .r20EphemeralSessionDidPurge, object: handle.id) }
            guard r20Domain == .ephemeral, r20EphemeralStore === store,
                  r20SessionHandle.id == handle.id else { return true }
            r20BurnEnabled = false
            r20BurnRecord = nil
            r20BurnDeadline = nil
            r20EphemeralStore = nil
            r20Domain = .persistent
            if self.sessionId == handle.id { self.sessionId = nil }
            self.r20ResetVolatilePresentation()
            r20DraftIdentity = UUID().uuidString.lowercased()
            r20InvalidateFrozenPromptForPolicy()
            return true
        } catch {
            r20PolicyNotice = AppLocalized("Could not delete all local files yet. Access stays closed and cleanup will retry.")
            return false
        }
    }

    /// One cancellable wait per changed deadline; no periodic polling or retained VM.
    func r20EnsureDeadlineWatcher() {
        r20DeadlineWatcher?.cancel()
        r20DeadlineWatcher = nil
        guard r20Domain == .ephemeral, let deadline = r20BurnDeadline else { return }
        let handle = r20SessionHandle
        r20DeadlineWatcher = Task { @MainActor [weak self] in
            let delay = max(0, min(31536000, deadline.timeIntervalSinceNow))
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            catch { return }
            guard !Task.isCancelled, let self, self.r20SessionHandle == handle,
                  self.r20BurnDeadline == deadline else { return }
            self.r20DeadlineWatcher = nil
            if Date() < deadline {
                self.r20EnsureDeadlineWatcher()
            } else {
                _ = await self.r20BurnNow()
            }
        }
    }

    /// One anonymous local notification per private root. Never
    /// uses the notification as a deletion executor and never writes a title,
    /// model name or message body into its content.
    func r20ScheduleBurnReminder(record: BurnSessionRecord?) {
        let center = UNUserNotificationCenter.current()
        let identifier = "r21.burn." + (record?.rootID ?? r20BurnRecord?.rootID ?? r20DraftIdentity)
        let removing = [identifier, "r20.burn.deadline"]
        center.removePendingNotificationRequests(withIdentifiers: removing)
        center.removeDeliveredNotifications(withIdentifiers: removing)
        guard let record, record.reminderEnabled, let expires = record.expiresAt,
              let fire = BurnDeadlinePolicy.reminderDate(expiresAt: expires, now: Date()) else { return }
        let seconds = fire.timeIntervalSinceNow
        guard seconds > 1 else { return }
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, _ in
            guard allowed else { return }
            Task { @MainActor in
                guard let self, self.r20BurnRecord?.handle == record.handle,
                      self.r20BurnDeadline == expires, self.r20BurnRecord?.state == .idle,
                      fire.timeIntervalSinceNow > 1 else { return }
                let content = UNMutableNotificationContent()
                content.title = AppLocalized("A private conversation is about to expire")
                content.body = AppLocalized("Open Minis to review it before it is deleted from this device.")
                content.userInfo = ["r20ExpiresAt": expires.timeIntervalSince1970]
                let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, fire.timeIntervalSinceNow), repeats: false)
                center.add(UNNotificationRequest(identifier: identifier,
                                                content: content, trigger: trigger))
            }
        }
    }

    /// Update only the lifecycle-owned expiry for a running session. Reading,
    /// typing, scrolling and model progress never call this method.
    func r20SettleEphemeralAfterTurn(at now: Date = Date()) async {
        guard r20Domain == .ephemeral, let record = r20BurnRecord,
              record.handle == r20SessionHandle, r20EphemeralRunGeneration > 0,
              let store = r20EphemeralStore else { return }
        let handle = record.handle
        do {
            let settled = try await store.settleTurn(for: handle, runGeneration: r20EphemeralRunGeneration, at: now)
            guard self.r20SessionHandle == handle, let deadline = settled.expiresAt else { return }
            guard self.r20BurnRecord?.handle == handle else { return }
            self.r20BurnDeadline = deadline
            NotificationCenter.default.post(name: .r24PrivateLineChanged, object: handle.id)
            self.r20BurnRecord?.expiresAt = deadline
            self.r20BurnRecord?.state = .idle
            self.r20BurnRecord?.idleSince = now
            self.r20EphemeralRunGeneration = 0
            r20ScheduleBurnReminder(record: self.r20BurnRecord)
        } catch {
            await r20PurgeEphemeralIfNeeded()
        }
    }
}

extension R20SweepReport {
    /// Only completed removals dismiss a conversation. A denied deadline may
    /// still have a pending journal, so revoke its route but do not signal success.
    @MainActor func applyPrivateCleanup() {
        for id in Set(deniedExpired + finalized) {
            ProviderConfigStore.shared.forgetPrivateRoute(id)
        }
        for id in Set(finalized) {
            let identifier = "r21.burn." + id
            let center = UNUserNotificationCenter.current()
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
            NotificationCenter.default.post(name: .r20EphemeralSessionDidPurge, object: id)
        }
    }
}

extension Notification.Name {
    static let r24PrivateLineChanged = Notification.Name("com.openminis.privateLineChanged")
    static let r22TemporarySessionCreated = Notification.Name("com.openminis.r22.temporaryCreated")
    static let r22DidKeepChat = Notification.Name("com.openminis.r22.didKeepChat")
    static let r20EphemeralSessionDidPurge = Notification.Name("com.openminis.r20.ephemeralPurged")
}

struct R20PendingSend: Equatable, Sendable {
    let handle: SessionHandle
    let previousRecord: BurnSessionRecord?
    let previousDeadline: Date?
    let draftRecord: BurnSessionRecord?
    let attemptID = UUID()
}

struct R20ResumeSnapshot: Equatable, Sendable {
    let handle: SessionHandle
    let record: BurnSessionRecord?
    let deadline: Date?
}
