import Foundation
import Combine

/// Only the current process remembers private choices. No plaintext contents,
/// file URLs, durable consent or ordinary per-session defaults belong here.
@MainActor
private final class R22PrivateMemorySelections {
    static let shared = R22PrivateMemorySelections()
    struct Choice {
        var consent: Bool?
        var excluded: Set<String> = []
        weak var draft: AIChatViewModel?
        var committed = false
    }
    private var entries: [SessionHandle: Choice] = [:]
    private var purge: AnyCancellable?

    private init() {
        purge = NotificationCenter.default.publisher(for: .r20EphemeralSessionDidPurge)
            .compactMap { $0.object as? String }
            .sink { id in
                Task { @MainActor in R22PrivateMemorySelections.shared.remove(id) }
            }
    }

    func remove(_ id: String) {
        entries = entries.filter { $0.key.id != id }
    }

    func read(_ handle: SessionHandle, vm: AIChatViewModel) -> Choice? {
        guard handle.isEphemeral, let choice = entries[handle],
              choice.committed || choice.draft === vm,
              SessionGenerationStore.shared.isCurrent(handle) else { return nil }
        return choice
    }

    func save(_ choice: Choice, for handle: SessionHandle, vm: AIChatViewModel) {
        guard handle.isEphemeral, SessionGenerationStore.shared.isCurrent(handle) else { return }
        entries = entries.filter { ($0.value.committed || $0.value.draft != nil) && SessionGenerationStore.shared.isCurrent($0.key) }
        var value = choice
        value.committed = vm.r20LeasedEphemeralStore != nil && vm.sessionId == handle.id
        value.draft = value.committed ? nil : vm
        entries[handle] = value
    }
}

// R20 VM bridge. Storage implementations and the visible controls remain
// separate modules; both resolve through this one policy and domain handle.
extension AIChatViewModel {
    /// A private root exists durably but this freshly constructed VM has not
    /// been given a lease. Never let its UUID fall through to ordinary storage.
    var r20HasUnleasedPrivateRoot: Bool {
        r20Domain == .persistent && R20PrivateRootLocator.hasRoot(id: sessionId)
    }

    var r20SessionHandle: SessionHandle {
        // Private draft IDs are canonical UUIDs from their creation. Only the
        // ordinary in-memory draft uses the "draft:" namespace.
        // Resolve once per handle. Don't memoize across calls: a root can be
        // created or revoked while the user is navigating.
        let domain: SessionDomain = r20HasUnleasedPrivateRoot ? .ephemeral : r20Domain
        let id: String
        if domain == .ephemeral {
            id = sessionId ?? r20BurnRecord?.rootID ?? r20DraftIdentity
        } else {
            id = sessionId ?? "draft:" + r20DraftIdentity
        }
        return SessionHandle(
            domain: domain,
            id: id,
            generation: SessionGenerationStore.shared.current(domain: domain, id: id).generation
        )
    }

    var memorySessionHandle: SessionHandle { r20SessionHandle }

    /// Hydration is not a toggle. The public setter requires a ready owner and
    /// can cancel the very first turn. Keep the device gate separate from the
    /// stored choice; missing rows/errors must not grant access or write defaults.
    func loadOrdinaryMemoryPreference(for owner: SessionHandle) async {
        guard !owner.isEphemeral, !isHelper, !r20WillUsePrivateStorage,
              sessionId == owner.id, r20CanCommit(owner) else { return }
        let revision = memoryPreferenceRevision
        await memorySaveTask?.value
        guard !Task.isCancelled, revision == memoryPreferenceRevision,
              sessionId == owner.id, !isHelper, !r20WillUsePrivateStorage,
              r20CanCommit(owner) else { return }
        guard let stored = try? await ChatStore.shared.getSessionMemoryPreferenceChecked(id: owner.id),
              !Task.isCancelled, revision == memoryPreferenceRevision,
              sessionId == owner.id, !isHelper, !r20WillUsePrivateStorage,
              r20CanCommit(owner) else { return }
        guard !memoryPreferenceReady || sessionMemoryEnabled != stored else { return }
        memoryPreferenceRevision &+= 1
        memoryPreferenceOwner = owner.id
        sessionMemoryEnabled = stored
        resetFrozenDynamicPrompt()
    }

    var r20IsPolicyLoaded: Bool {
        if r20Domain == .ephemeral { return r20EphemeralStore != nil && r20BurnRecord?.handle == r20SessionHandle }
        if r20HasUnleasedPrivateRoot { return false }
        return memoryPreferenceReady
    }

    static func readOnlyMemoryKey(_ id: String) -> String { "r29.memory.readOnly." + id }
    var ordinaryMemoryReadOnly: Bool {
        guard !isHelper, !r20WillUsePrivateStorage, let id = sessionId else { return false }
        return UserDefaults.standard.bool(forKey: Self.readOnlyMemoryKey(id))
    }
    func setOrdinaryMemoryReadOnly(_ enabled: Bool, owner: SessionHandle) {
        guard !isProcessing, !r20IsSending, !isHelper, memoryPreferenceReady,
              !r20WillUsePrivateStorage, let sid = sessionId, r20CanCommit(owner),
              memoryEnabled, ordinaryMemoryReadOnly != enabled else { return }
        UserDefaults.standard.set(enabled, forKey: Self.readOnlyMemoryKey(sid))
        r20PolicyDidChange()
    }

    var r20MemoryPolicy: MemoryPolicySnapshot {
        let now = Date()
        let expired = (r20BurnDeadline.map { now >= $0 } ?? false) || r20BurnRecord?.isExpired(at: now) == true
        let isPrivate = r20WillUsePrivateStorage
        let consent = isPrivate ? r20BurnRecord.flatMap { r22PrivateConsent(for: $0.handle) } : nil
        return MemoryPolicySnapshot.resolve(
            policyLoaded: r20IsPolicyLoaded,
            expired: expired,
            isHelper: isHelper,
            globalMemoryEnabled: (UserDefaults.standard.object(forKey: "memory.global.enabled") as? Bool) ?? true,
            rawSessionMemory: consent ?? sessionMemoryEnabled,
            isEphemeral: isPrivate,
            isBurnEnabled: r20BurnEnabled,
            // A stale R20 preference must never grant recall after a process
            // restart, when the selected-file exclusions no longer exist.
            suppressMemoryForBurn: isPrivate && consent == nil,
            policyRevision: r20PolicyRevision,
            readOnly: !isPrivate && ordinaryMemoryReadOnly
        )
    }

    var memoryPolicySnapshot: MemoryPolicySnapshot { r20MemoryPolicy }

    func r22PrivateConsent(for handle: SessionHandle) -> Bool? {
        R22PrivateMemorySelections.shared.read(handle, vm: self)?.consent
    }

    func r22ForgetPrivateMemory(_ id: String) {
        R22PrivateMemorySelections.shared.remove(id)
    }

    func r22CommitPrivateMemory() {
        guard r20Domain == .ephemeral, let handle = r20BurnRecord?.handle,
              handle == r20SessionHandle, let choice = R22PrivateMemorySelections.shared.read(handle, vm: self) else { return }
        R22PrivateMemorySelections.shared.save(choice, for: handle, vm: self)
    }

    // An exclusion is a session preference, independent of file existence.
    static func r23SetPrivateSelection(_ name: String, enabled: Bool, consent: Bool?,
                                       excluded: inout Set<String>) {
        guard consent == true else { return }
        if enabled { excluded.remove(name) } else { excluded.insert(name) }
    }

    func r22SetPrivateFile(_ name: String, enabled: Bool, owner: SessionHandle) {
        guard owner == r20SessionHandle, r20WillUsePrivateStorage, r20BurnEnabled,
              !isProcessing, !r20IsSending, !isHelper, r20MemoryPolicy.mode == .recallOnly,
              let record = r20BurnRecord, !record.isExpired(at: Date()),
              record.state == .draft || record.state == .idle,
              name == MemoryInjectionPolicy.globalFileName || name.range(of: #"^\d{4}-\d{2}-\d{2}\.md$"#, options: .regularExpression) != nil,
              MemoryInjectionPolicy.isInjectionEnabled(name) else { return }
        let selections = R22PrivateMemorySelections.shared
        guard var choice = selections.read(record.handle, vm: self) else { return }
        Self.r23SetPrivateSelection(name, enabled: enabled, consent: choice.consent, excluded: &choice.excluded)
        selections.save(choice, for: record.handle, vm: self)
        r20PolicyDidChange()
    }

    func r21SetPrivateRecall(_ enabled: Bool, owner: SessionHandle) {
        guard owner == r20SessionHandle, r20WillUsePrivateStorage, r20BurnEnabled,
              !isProcessing, !r20IsSending, !isHelper, r20IsPolicyLoaded,
              var record = r20BurnRecord, !record.isExpired(at: Date()),
              record.state == .draft || record.state == .idle,
              r20MemoryPolicy.globalMemoryEnabled,
              enabled != r20MemoryPolicy.recallEnabled else { return }
        record.readOnlyRecallOverride = enabled
        let selections = R22PrivateMemorySelections.shared
        var choice = selections.read(record.handle, vm: self) ?? .init()
        choice.consent = enabled
        selections.save(choice, for: record.handle, vm: self)
        r20BurnRecord = record
        r20PolicyDidChange()
    }

    /// Device exclusions are shared with ordinary recall. Session exclusions
    /// are never looked up in ordinary UserDefaults for a private session.
    var r20MemoryExclusions: Set<String> {
        let global = Set(UserDefaults.standard.stringArray(
            forKey: MemoryInjectionPolicy.disabledFilesDefaultsKey) ?? [])
        if r20WillUsePrivateStorage, let handle = r20BurnRecord?.handle {
            return global.union(R22PrivateMemorySelections.shared.read(handle, vm: self)?.excluded ?? [])
        }
        guard r20Domain == .persistent, let scope = r20MemoryScopeForOverrides else { return global }
        return global.union(MemoryInjectionPolicy.disabledFileNames(sessionId: scope))
    }

    var memoryScopeExclusions: Set<String> { r20MemoryExclusions }

    var r20MemoryScopeForOverrides: String? {
        if isHelper { return helperConfig?.parentSessionId }
        guard !r20WillUsePrivateStorage else { return nil }
        return sessionId
    }

    /// Policy changes invalidate already-frozen prompts, pending tools and
    /// estimates. Delivered model output is not retroactively recalled.
    func r20PolicyDidChange() {
        r20PolicyRevision &+= 1
        resetFrozenDynamicPrompt()
        if isProcessing {
            resetStreamingDisplayState(reason: "privacyPolicyChanged", sessionHandle: r20SessionHandle)
            currentTask?.cancel()
        }
        // Display cancellation does not cancel the authorized background job.
        r20RefreshPresentation()
    }

    func r20RefreshPresentation() {
        objectWillChange.send()
    }

    func r20PolicyAllows(_ kind: R20MemoryAccessKind) -> Bool {
        let policy = r20MemoryPolicy
        switch kind {
        case .recall: return policy.recallEnabled
        case .longTermWrite: return policy.longTermWriteEnabled
        case .persistentEdit: return policy.allowsPersistentMemoryEditing
        }
    }

    /// Generic file/shell routes can reach ordinary memory files. Private
    /// sessions only receive these tools when there is no possibility of a
    /// persistent memory write; shared-workspace backends fail closed.
    var r20AllowsPersistentMemoryEditingTools: Bool {
        r20MemoryPolicy.allowsPersistentMemoryEditing && !r20WillUsePrivateStorage && !isHelper
    }

    /// True from the moment a blank draft has Burn enabled, before its first
    /// lease exists, and for every already-private session. Shared background
    /// writers use this same predicate so no pre-send side effect can outlive
    /// the private turn.
    var r20WillUsePrivateStorage: Bool {
        r20Domain == .ephemeral || r20HasUnleasedPrivateRoot
            || (!isHelper && sessionId == nil && r20BurnEnabled)
    }

    /// Generic shell/file tools, shared browser and external services cannot
    /// yet be proven to stay inside a private root. Withhold them for now;
    /// ordinary sessions keep their full tools and memory_get remains the
    /// one explicitly policy-checked, bounded read for ephemeral recall.
    var r20CanUseGenericTools: Bool { !r20WillUsePrivateStorage }

    /// Check again immediately before every committed mutation. A captured
    /// handle is compared to the registry and to the VM binding, not inferred
    /// from whichever chat is currently visible.
    func r20CanCommit(_ handle: SessionHandle) -> Bool {
        let now = r20SessionHandle
        guard handle.domain == now.domain, handle.id == now.id,
              handle.generation == now.generation,
              SessionGenerationStore.shared.isCurrent(handle),
              (r20Domain == .ephemeral
                ? (r20EphemeralStore != nil && r20LeasedEphemeralStore != nil)
                : (r20Domain == .persistent && !now.isEphemeral && r20EphemeralStore == nil && r20LeasedEphemeralStore == nil)),
              !(r20BurnDeadline.map { Date() >= $0 } ?? false) else { return false }
        return true
    }

    /// Policy invalidation for a previously frozen policy or user preference.
    /// For an in-progress turn, keep the existing cancellable request route but
    /// make the next attempt use fresh definitions and injections.
    func r20InvalidateFrozenPromptForPolicy() {
        r20PolicyRevision &+= 1
        resetFrozenDynamicPrompt()
        r20RefreshPresentation()
    }

    /// A real, already-leased store. There is deliberately no fallback to the
    /// ordinary ChatStore when a private lease has expired or was never opened.
    func r20StoreForCurrentDomain() -> ChatStore? {
        if r20Domain == .persistent { return ChatStore.shared }
        guard let leased = r20LeasedEphemeralStore, let service = r20EphemeralStore else { return nil }
        _ = service
        return leased
    }

    /// Fails closed when an ephemeral root has not been leased, has expired or
    /// belongs to a different local generation. Never substitutes a normal
    /// store or diagnoses the private record's contents.
    func r20PersistRaw(_ raw: RawMessage, expected handle: SessionHandle? = nil) async -> Bool {
        let captured = r20SessionHandle
        let expected = handle ?? captured
        guard expected == captured, r20CanCommit(captured),
              raw.sessionId == captured.id else { return false }
        if captured.domain == .persistent {
            return await ChatStore.shared.appendMessage(raw)
        }
        guard let store = r20EphemeralStore, let leased = r20LeasedEphemeralStore,
              leased === r20StoreForCurrentDomain() else { return false }
        do {
            guard r20EphemeralRunGeneration > 0 else { return false }
            return try await store.append(raw, for: captured, runGeneration: r20EphemeralRunGeneration, at: Date())
        } catch {
            return false
        }
    }

    func r20EphemeralWriteStats(_ region: R20EphemeralStore, handle: SessionHandle) async -> (count: Int, maxSortOrder: Int) {
        guard r20CanCommit(handle), let store = r20StoreForCurrentDomain() else { return (0, 0) }
        return await store.r20WriteStats(for: handle) ?? (0, 0)
    }

    /// Commit a planned tool pair in the SAME store that owns the handle.
    /// Private writes are serialized under R20EphemeralStore.withStore and use
    /// the same atomic pair transaction as ordinary sessions.
    func commitR20ToolBatch(_ plan: R20ToolBatchPlan,
                            assistant: RawMessage, results: RawMessage) async -> Bool {
        let handle = plan.key.turn.handle
        guard r20CanCommit(handle), r20SessionHandle == handle,
              plan.accepts(
                assistantSession: assistant.sessionId, assistantID: assistant.id,
                uses: assistant.parts.compactMap { if case .toolUse(let item) = $0 { return item.toolUseId }; return nil },
                resultSession: results.sessionId, resultID: results.id,
                results: results.parts.compactMap { if case .toolResult(let item) = $0 { return item.toolUseId }; return nil }
              ) else { return false }
        if handle.domain == .persistent {
            return await ChatStore.shared.r20CommitToolBatch(
                plan: plan, assistant: assistant, results: results
            ) == .committed
        }
        guard let lease = r20EphemeralStore else { return false }
        do {
            return try await lease.withStore(for: handle) { store, _ in
                let stillOwned = await MainActor.run {
                    self.r20CanCommit(handle) && self.r20SessionHandle == handle
                }
                guard stillOwned else { return false }
                return await store.r20CommitToolBatch(plan: plan, assistant: assistant, results: results) == .committed
            } && r20CanCommit(handle)
        } catch {
            return false
        }
    }
}

enum R20MemoryAccessKind: Sendable {
    case recall
    case longTermWrite
    case persistentEdit
}
