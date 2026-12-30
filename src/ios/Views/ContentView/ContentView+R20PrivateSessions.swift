import SwiftUI

extension ContentView {
    private func temporaryRow(id: String, created: Date, updated: Date) -> ChatSession {
        ChatSession(id: id, title: R20UIStrings.text("临时会话", "Temporary chat"),
                    category: nil, modelId: "", createdAt: created, updatedAt: updated,
                    lastMessage: R20UIStrings.text("到期自动删除 · 仅本机", "Deletes on expiry · This device only"),
                    source: "r20Ephemeral")
    }

    /// The first committed private turn is already authoritative. Do not wait
    /// for the ordinary list scan, its cooldown, or a navigation debounce.
    @MainActor
    func handleTemporarySessionCreated(_ note: Notification) {
        guard let vm = note.object as? AIChatViewModel, vm.r20Domain == .ephemeral,
              let id = vm.sessionId, vm.r20SessionHandle.id == id,
              vm.r20CanCommit(vm.r20SessionHandle), let deadline = vm.r20BurnDeadline,
              deadline > Date(), !privateDeletions.contains(id) else { return }
        if let draft = vm.draftId, Self.isNewSessionId(draft) {
            privateDraftRoutes[id] = draft
            if isWideLayout, selectedSessionId == draft {
                newSessionRealId = id
                activeDraftId = draft
            }
        }
        privateListRevision &+= 1
        let now = Date()
        let row = temporaryRow(id: id, created: now, updated: now)
        var updated = sessions.filter { $0.id != id }
        updated.insert(row, at: updated.firstIndex(where: { !$0.isPinned }) ?? updated.endIndex)
        sessions = updated
    }

    func isViewingTemporarySession(_ id: String) -> Bool {
        let route = isWideLayout ? selectedSessionId : navigationPath.last
        guard let route else { return false }
        if !isWideLayout, let currentStackSessionId, currentStackSessionId != route { return false }
        return route == id || route == privateDraftRoutes[id]
    }

    @MainActor
    func handleKeptTemporarySession(_ note: Notification) {
        guard let old = note.object as? String, let new = note.userInfo?["newID"] as? String,
              !new.isEmpty, new != old else { return }
        let watching = isViewingTemporarySession(old)
        privateListRevision &+= 1
        privateDraftRoutes.removeValue(forKey: old)
        sessions.removeAll { $0.id == old && $0.source == "r20Ephemeral" }
        if sessionToDelete?.id == old, sessionToDelete?.source == "r20Ephemeral" { sessionToDelete = nil }
        if watching { switchToSession(new) }
        refreshSessionList()
    }

    func canDeleteTemporarySession(_ id: String) -> Bool {
        guard SessionLockStore.shared.isCurrentlyUnlocked(id) else {
            MinisToast.show(R20UIStrings.text("请先解锁此会话。", "Unlock this chat first."))
            return false
        }
        return true
    }

    func temporaryDeleteSheet(_ session: ChatSession) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "flame.fill").font(.largeTitle).foregroundColor(.orange)
            Text(R20UIStrings.text("删除临时会话？", "Delete temporary chat?"))
                .font(.headline)
            Text(R20UIStrings.text("将停止正在进行的任务，并删除本机上的临时会话和附件。此操作无法撤销。",
                                   "This stops any running tasks and deletes the temporary chat and its attachments from this device. This cannot be undone."))
                .foregroundColor(.secondary).multilineTextAlignment(.center)
            Button {
                sessionToDelete = nil
                deleteSession(session)
            } label: {
                Text(AppLocalized("Delete")).font(.headline).foregroundColor(.white)
                    .frame(maxWidth: .infinity).padding().background(Color.red).cornerRadius(12)
            }
            Button(AppLocalized("Cancel")) { sessionToDelete = nil }
        }.padding(24).compatDetents([.medium])
    }

    @MainActor
    func deleteTemporarySession(_ session: ChatSession) {
        let id = session.id
        guard session.source == "r20Ephemeral", canDeleteTemporarySession(id),
              sessions.contains(where: { $0.id == id && $0.source == "r20Ephemeral" }),
              privateDeletions.insert(id).inserted else { return }
        Task { @MainActor in
            defer { privateDeletions.remove(id) }
            do {
                let store = R20EphemeralStore.shared
                guard let record = await store.activeSessionMetadata().first(where: { $0.rootID == id }),
                      let expiry = record.expiresAt, expiry > Date(),
                      sessions.contains(where: { $0.id == id && $0.source == "r20Ephemeral" }),
                      canDeleteTemporarySession(id) else { refreshSessionList(); return }
                if let vm = ViewModelCache.shared.get(for: id), vm.r20Domain == .ephemeral {
                    guard vm.sessionId == id, vm.r20SessionHandle.id == id,
                          vm.r20SessionHandle.generation == record.writeGeneration,
                          await vm.r20BurnNow() else { throw R20StorageError.sessionClosed }
                    return // r20BurnNow posts the purge event for every window.
                }
                // Reopen only a verified, still-live private root. Never use
                // ordinary session/file deletion or load transcript content.
                guard R20PrivateRootLocator.hasRoot(id: id) else { throw R20StorageError.notFound }
                let lease = try await store.ensureSession(requestedID: id, durationSeconds: record.durationSeconds)
                let live = try await store.lifecycleRecord(for: lease.handle)
                guard live.rootID == id, live.generation == record.generation, live.createdAt == record.createdAt,
                      live.writeGeneration == record.writeGeneration, lease.handle.isEphemeral,
                      lease.handle.id == id, canDeleteTemporarySession(id) else { throw R20StorageError.generationStale }
                if let vm = ViewModelCache.shared.get(for: id), vm.r20Domain == .ephemeral {
                    guard vm.r20SessionHandle == lease.handle, await vm.r20BurnNow() else { throw R20StorageError.sessionClosed }
                    return
                }
                _ = try await store.requestDeletion(lease.handle, reason: .deleted)
                NotificationCenter.default.post(name: .r20EphemeralSessionDidPurge, object: id)
            } catch {
                refreshSessionList()
                MinisToast.show(R20UIStrings.text("临时会话状态已变化，请刷新后重试。", "Temporary chat changed. Refresh and try again."))
            }
        }
    }

    /// Merge local private roots into the sidebar as content-free placeholder
    /// rows. Ordinary rows with a colliding UUID are hidden; private titles and
    /// previews never enter ChatStore. Selecting a row opens the existing
    /// lease-backed r20RecoverAndLoadPrivateSession path in the chat view.
    @MainActor
    func r20VisibleSessionsIncludingPrivate() async -> [ChatSession] {
        let ordinary = await ChatStore.shared.listSessions().filter { !$0.isChild }
        let revision = privateListRevision
        let records = await R20EphemeralStore.shared.activeSessionMetadata()
        let privateRows = revision == privateListRevision ? records.map {
            temporaryRow(id: $0.rootID, created: $0.createdAt, updated: $0.updatedAt)
        } : sessions.filter { $0.source == "r20Ephemeral" }
        let privateIDs = Set(privateRows.map(\.id))
        let merged = ordinary.filter { !privateIDs.contains($0.id) } + privateRows
        return merged.sorted { lhs, rhs in
            let lp = lhs.pinnedAt != nil
            let rp = rhs.pinnedAt != nil
            if lp != rp { return lp }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id < rhs.id
        }
    }
}
