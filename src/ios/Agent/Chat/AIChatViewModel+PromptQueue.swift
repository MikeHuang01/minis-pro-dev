//
//  AIChatViewModel+PromptQueue.swift
//  Minis - chat view model (Agent/Chat)
//
//  AIChatViewModel, queued prompts: resuming the queue after a stop, starting
//  a drain when idle, draining after a loop ends, and injecting queued prompts
//  as a new turn (QueueInjection).
//
//  Map of the AIChatViewModel files: AIChatViewModel.swift.
//

import AVFoundation
import Combine
import CryptoKit
import Foundation
import ImageIO
import SQLite3
import SwiftUI
import UIKit
import os.log

private let logger = AppLogger(category: "AIChatVM")

// Ordinary composer only. One protected atomic file per session, outside the
// sync, backup and shell roots. Never automatically replay an unknown send.
enum ComposerOutbox {
    static let launch = UUID()
    private static let lock = NSLock()
    struct Attachment: Codable {
        let id: UUID
        let name: String
        let leaf: String
        let size: Int
        let modified: Date
        let kind: String

        private static var root: URL {
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("InputAttachments", isDirectory: true)
        }

        init?(_ attachment: InputAttachment) {
            let url = attachment.cacheURL
            guard attachment.loadState == .ready,
                  url.deletingLastPathComponent().standardizedFileURL.path == Self.root.standardizedFileURL.path,
                  let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false,
                  let bytes = info.fileSize, let date = info.contentModificationDate else { return nil }
            id = attachment.id; name = attachment.fileName; leaf = url.lastPathComponent
            size = bytes; modified = date
            switch attachment.kind {
            case .image: kind = "image"
            case .video: kind = "video"
            case .document: kind = "document"
            }
        }

        func resolve() -> InputAttachment? {
            guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("/") else { return nil }
            let input = InputAttachment(id: id, fileName: name, cacheURL: Self.root.appendingPathComponent(leaf),
                                        kind: kind == "image" ? .image : kind == "video" ? .video : .document)
            guard let check = Attachment(input), check.size == size, check.modified == modified else { return nil }
            return input
        }
    }
    struct Item: Codable, Identifiable {
        let id: UUID
        let handle: SessionHandle
        var launchID: UUID
        let text: String
        let files: [Attachment]
        var unknown: Bool
    }

    private static func url(_ id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw CocoaError(.fileReadInvalidFileName) }
        let fm = FileManager.default
        var directory = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("ComposerOutbox", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory.appendingPathComponent(id)
    }

    // This handle is a durable delivery fence, not the VM's in-process lease.
    // Enqueue is synchronous: use a separate read-only connection, never the
    // actor-owned connection. Missing/locked DB, child and deleted rows fail closed.
    static func durableHandle(_ id: String) -> SessionHandle? {
        guard UUID(uuidString: id) != nil, !R20PrivateRootLocator.hasRoot(id: id) else { return nil }
        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        guard sqlite3_open_v2(ChatStore.shared.dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        let sql = "SELECT COALESCE(f.generation, 1) FROM sessions s LEFT JOIN r20_session_fences f ON f.session_id = s.id WHERE s.id = ? AND s.parent_session_id IS NULL"
        guard let value = try? R20SQLite.scalarInt64(db, sql, operation: "composer fence", bind: { stmt in
            guard r20BindText(stmt, 1, id) == SQLITE_OK else { throw R20StorageError.database("composer bind") }
        }), value > 0 else { return nil }
        return SessionHandle(domain: .persistent, id: id, generation: UInt64(value))
    }

    static func clear(_ id: String, before generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard let file = try? url(id), let data = try? Data(contentsOf: file),
              let rows = try? JSONDecoder().decode([Item].self, from: data),
              rows.allSatisfy({ $0.handle.id == id && $0.handle.generation < generation }) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    static func update(_ handle: SessionHandle, _ change: (inout [Item]) -> Bool) -> Bool {
        guard handle.domain == .persistent else { return false }
        lock.lock(); defer { lock.unlock() }
        do {
            guard durableHandle(handle.id) == handle else { return false }
            let file = try url(handle.id)
            let existed = FileManager.default.fileExists(atPath: file.path)
            var items = existed ? try JSONDecoder().decode([Item].self, from: Data(contentsOf: file)) : []
            guard items.allSatisfy({ $0.handle.id == handle.id && $0.handle.domain == .persistent && $0.handle.generation <= handle.generation }) else { return false }
            // A previous process may have died after SQL COMMIT but before file cleanup.
            items.removeAll { $0.handle.generation < handle.generation }
            guard change(&items) else { return false }
            if items.isEmpty {
                if existed { try FileManager.default.removeItem(at: file) }
            } else {
                try JSONEncoder().encode(items).write(to: file, options: [.atomic, .completeFileProtection])
            }
            return true
        } catch { return false }
    }

    static func discard(_ items: [QueuedPrompt]) -> Bool {
        guard let handle = items.compactMap(\.outboxHandle).first else { return true }
        let ids = Set(items.map(\.id))
        return update(handle) { rows in rows.removeAll { ids.contains($0.id) }; return true }
    }
}

@MainActor
final class ComposerRecoveryOrigin {
    var visibleHandle: SessionHandle?
    var previousLaunchID: UUID?
}

@MainActor
struct ComposerOutboxRecovery: View {
    @ObservedObject var vm: AIChatViewModel
    @ObservedObject private var locks = SessionLockStore.shared
    @Environment(\.scenePhase) private var phase
    @State private var visible = false
    @State private var origin = ComposerRecoveryOrigin()
    @State private var candidate: ComposerOutbox.Item?
    @State private var reviewed = Set<UUID>()

    init(vm: AIChatViewModel) { self.vm = vm }

    private var eligible: SessionHandle? {
        guard visible, phase == .active, !vm.isLoadingSession, !vm.isProcessing,
              !vm.isCompacting, !vm.isDrainingQueue, !vm.postCompactDrainPending,
              vm.promptQueue.isEmpty, vm.inputText.isEmpty, vm.attachments.isEmpty,
              vm.canOpenComposerOutbox, locks.isCurrentlyUnlocked(vm.r20SessionHandle.id) else { return nil }
        return vm.r20SessionHandle
    }

    var body: some View {
        Color.clear
        .onAppear { visible = true }
        .onDisappear { visible = false; candidate = nil; releaseStagedPrompt() }
        .onChange(of: phase) { if $0 != .active { releaseStagedPrompt() } }
        .onChange(of: locks.isCurrentlyUnlocked(vm.r20SessionHandle.id)) { if !$0 { releaseStagedPrompt() } }
        .compatTask(id: eligible) { @MainActor in
            guard let handle = eligible else { candidate = nil; return }
            do { try await Task.sleep(nanoseconds: 700_000_000) } catch { return }
            guard let session = await ChatStore.shared.getSession(handle.id), !session.isChild,
                  !session.isRemote, !Task.isCancelled, eligible == handle,
                  let fence = ComposerOutbox.durableHandle(handle.id) else { return }
            var pending: ComposerOutbox.Item?
            _ = ComposerOutbox.update(fence) { rows in
                let previous = rows.filter { $0.launchID != ComposerOutbox.launch }
                pending = previous.first { !$0.unknown } ?? previous.first { !reviewed.contains($0.id) }
                return false // peek only; claim after loading history
            }
            guard let item = pending else { return }
            if item.unknown { candidate = item; return }
            guard !vm.canResume, vm.r20IsPolicyLoaded,
                  await vm.ensureModelHistoryLoaded(reason: "composer-recovery"),
                  !Task.isCancelled, eligible == handle, !vm.canResume, vm.r20CanCommit(handle),
                  UIApplication.shared.applicationState == .active else { return }
            let files = item.files.compactMap { $0.resolve() }
            guard files.count == item.files.count, AgentCallback.parse(item.text) == nil,
                  !item.text.isEmpty || !files.isEmpty else {
                vm.r20PolicyNotice = "排队消息暂未发送，原附件或内容需要核对。"
                candidate = item
                return
            }
            // Only one window can adopt this unclaimed row. A crash before
            // drain still leaves it queued for the next launch. The ordinary
            // delivery gates transition queued -> unknown before any I/O.
            guard ComposerOutbox.update(fence, { rows in
                guard !rows.contains(where: { $0.launchID == ComposerOutbox.launch }),
                      let index = rows.firstIndex(where: { !$0.unknown }),
                      rows[index].id == item.id, rows[index].launchID == item.launchID else { return false }
                rows[index].launchID = ComposerOutbox.launch
                return true
            }) else { return }
            origin = ComposerRecoveryOrigin()
            origin.visibleHandle = handle
            origin.previousLaunchID = item.launchID
            let prompt = QueuedPrompt(id: item.id, outboxHandle: fence, recoveryOrigin: origin,
                                      text: item.text, attachments: files, deferUntilIdle: true)
            let message = ChatMessage(role: .user, content: item.text, isQueued: true)
            message.queuedPromptId = item.id
            message.inputAttachments = files
            vm.promptQueue.append(prompt)
            vm.messages.append(message)
            vm.scrollToBottomSignal.send()
            vm.startDrainIfIdle(reason: "composer-recovery")
        }
        .alert(item: $candidate) { item in
            Alert(title: Text(item.unknown ? "消息可能已经发送" : "有一条未发送的排队消息"),
                  message: Text(item.unknown ? "请先核对聊天记录。恢复只会放回草稿，不会自动发送。记录会保留到你确认丢弃。" : "附件或内容需要核对。是否恢复为草稿？"),
                  primaryButton: .default(Text("恢复为草稿")) { resolve(item, restore: true) },
                  secondaryButton: .destructive(Text("丢弃记录")) { resolve(item, restore: false) })
        }
    }

    private func releaseStagedPrompt() {
        origin.visibleHandle = nil
        guard let previous = origin.previousLaunchID,
              let prompt = vm.promptQueue.first(where: { $0.recoveryOrigin === origin }),
              let fence = prompt.outboxHandle else { return }
        // No take has consumed this bubble. Relinquish adoption, not delivery;
        // even when protected data is unavailable the file stays queued.
        _ = ComposerOutbox.update(fence) { rows in
            guard let i = rows.firstIndex(where: { $0.id == prompt.id && !$0.unknown && $0.launchID == ComposerOutbox.launch }) else { return false }
            rows[i].launchID = previous
            return true
        }
        vm.promptQueue.removeAll { $0.id == prompt.id }
        vm.messages.removeAll { $0.isQueued && $0.queuedPromptId == prompt.id }
    }

    private func resolve(_ item: ComposerOutbox.Item, restore: Bool) {
        guard let runtime = eligible, runtime.id == item.handle.id, vm.r20CanCommit(runtime),
              UIApplication.shared.applicationState == .active else { return }
        let attachments = restore ? item.files.compactMap { $0.resolve() } : []
        guard !restore || attachments.count == item.files.count else {
            vm.r20PolicyNotice = "原附件已失效，记录仍保留。请重新选择附件后核对消息。"
            return
        }
        let claimed = ComposerOutbox.update(item.handle) { rows in
            guard let index = rows.firstIndex(where: { $0.id == item.id && $0.launchID == item.launchID }) else { return false }
            if restore {
                // A draft is volatile. Keep the durable copy until explicit
                // dismissal, and never let this manual case enter auto replay.
                rows[index].unknown = true
                rows[index].launchID = ComposerOutbox.launch
            } else { rows.remove(at: index) }
            return true
        }
        guard claimed else { return }
        reviewed.insert(item.id)
        if restore { vm.inputText = item.text; vm.attachments = attachments }
    }
}

extension AIChatViewModel {
    /// Retire only the queued bubbles attached to the latest user turn, after
    /// its actual answer has committed. Error rows and orphan tails stay unknown.
    func acknowledgeComposerTurn(before index: Int) {
        guard canOpenComposerOutbox, messages.indices.contains(index), messages[index].error == nil,
              let last = messages.prefix(index).last(where: { $0.role == .user && !$0.isQueued }),
              let anchor = last.historyAnchorId, last.queuedPromptId != nil else { return }
        let ids = Set(messages.prefix(index).compactMap { $0.historyAnchorId == anchor ? $0.queuedPromptId : nil })
        guard let fence = ComposerOutbox.durableHandle(r20SessionHandle.id) else { return }
        _ = ComposerOutbox.update(fence) { rows in
            rows.removeAll { $0.launchID == ComposerOutbox.launch && $0.unknown && ids.contains($0.id) }
            return true
        }
    }

    var canOpenComposerOutbox: Bool {
        guard let id = sessionId, remoteDeviceId == nil, !isHelper, r20CanUseGenericTools, r20SessionHandle.domain == .persistent,
              r20CanCommit(r20SessionHandle), SessionLockStore.shared.isCurrentlyUnlocked(id),
              UIApplication.shared.isProtectedDataAvailable else { return false }
        return true
    }

    func commitComposerPrompt(_ prompt: inout QueuedPrompt) -> Bool {
        // Only validated cache references; pasted fragments are not durable.
        let files = prompt.attachments.compactMap { ComposerOutbox.Attachment($0) }
        guard canOpenComposerOutbox, files.count == prompt.attachments.count, prompt.pastePlan.isEmpty,
              AgentCallback.parse(prompt.text) == nil else {
            r20PolicyNotice = "此消息无法安全排队，请等当前任务结束后发送。"
            return false
        }
        guard let handle = ComposerOutbox.durableHandle(r20SessionHandle.id) else {
            r20PolicyNotice = "会话状态无法验证，未加入队列。"
            return false
        }
        let item = ComposerOutbox.Item(id: prompt.id, handle: handle, launchID: ComposerOutbox.launch,
                                       text: prompt.text, files: files, unknown: false)
        guard ComposerOutbox.update(handle, { $0.append(item); return true }) else {
            r20PolicyNotice = "未能保存排队消息，请稍后重试。"
            return false
        }
        prompt.outboxHandle = handle
        return true
    }

    func claimComposerPrompts(_ prompts: [QueuedPrompt]) -> Bool {
        let saved = prompts.filter { $0.outboxHandle != nil }
        guard !saved.isEmpty else { return true }
        guard let handle = saved.first?.outboxHandle, handle.id == r20SessionHandle.id,
              recoveredDeliveryAllowed(saved) else { return false }
        let ids = Set(saved.map(\.id))
        guard canOpenComposerOutbox, saved.allSatisfy({ $0.outboxHandle == handle }),
              ComposerOutbox.update(handle, { rows in
                  let indices = rows.indices.filter { ids.contains(rows[$0].id) && !rows[$0].unknown && rows[$0].launchID == ComposerOutbox.launch }
                  guard indices.count == ids.count,
                        indices.allSatisfy({ rows[$0].files.allSatisfy { $0.resolve() != nil } }) else { return false }
                  for index in indices { rows[index].unknown = true }
                  return true
              }) else {
            r20PolicyNotice = "排队消息暂未发送，请核对会话状态。"
            return false
        }
        return true
    }

    // A relock, session switch, clear/delete or leaving the original view
    // during history/attachment persistence invalidates the recovery attempt.
    private func recoveredDeliveryAllowed(_ prompts: [QueuedPrompt]) -> Bool {
        for prompt in prompts {
            guard let origin = prompt.recoveryOrigin else { continue }
            guard let handle = origin.visibleHandle, handle == r20SessionHandle,
                  !Task.isCancelled, UIApplication.shared.applicationState == .active,
                  canOpenComposerOutbox, r20IsPolicyLoaded, r20CanCommit(handle),
                  let fence = prompt.outboxHandle, ComposerOutbox.durableHandle(handle.id) == fence else { return false }
        }
        return true
    }

    /// Resume queue processing after the user stopped the current task.
    /// Spawns a fresh Task (not cancelled) so the drain loop can call runAgentLoop().
    func resumeQueueAfterCancel() {
        // Small delay to let the cancelled task's error handler finish cleanup.
        currentTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Wait briefly for the previous task to complete cleanup
            try? await Task.sleep(nanoseconds: 200_000_000) // 200ms
            // [T-double-stop-empty-bubble] A second Stop inside this wait
            // cancelled us. `try?` swallowed that, so we used to carry on:
            // consume the second Stop's flag against the previous turn's row
            // (cleaning it twice) and drain the queue inside a cancelled task,
            // racing the drain the second Stop spawns. That Stop's cancel()
            // owns the handover now — leave everything to it.
            guard !Task.isCancelled else {
                logger.info("📨[DRAIN] queue-resume superseded by another Stop during the settle wait — handing over")
                return
            }
            self.handleUserCancelledCleanup()
            self.userDidCancel = false
            // [T-stop-with-queue-render-desync] handleUserCancelledCleanup (run
            // here or by the cancelled task's own catch) set canResume=true —
            // correct for a plain Stop, but this drain immediately continues the
            // conversation with the queued prompt, so the "Interrupted — tap
            // Resume" banner / ⏸ badge must not stay up over a live run. Clearing
            // it also lets the didSet replay any sync reload it deferred.
            self.canResume = false
            self.isProcessing = true
            self.beginBackgroundProcessing()
            logger.info("📨[DRAIN] Resuming queue in new task — \(self.promptQueue.count) prompt(s)")
            await self.drainQueuedPrompts()

            // [T-stop-with-queue-render-desync] A second Stop during this drained
            // run cancels THIS task and may spawn yet another drain task — same
            // handover as send()'s epilogue, so don't clobber its state either.
            guard !Task.isCancelled else {
                logger.info("📨[DRAIN] queue-resume epilogue skipped (task cancelled) session=\(self.sessionId ?? "nil")")
                return
            }

            if let sid = self.sessionId {
                let dbMessages = await ChatStore.shared.loadMessages(sessionId: sid)
                self.lastKnownDbSortOrder = dbMessages.last?.sortOrder ?? self.lastKnownDbSortOrder
                self.lastKnownDbCount = dbMessages.count
                // T-baseline-hash-drift: see send DONE path for why hash
                // must be refreshed alongside count/sortOrder.
                self.lastKnownDbOrderHash = Self.computeOrderHash(of: dbMessages)
            }
            self.isProcessing = false
            self.endBackgroundProcessing()
        }
    }

    /// [T-p0-programmatic-prompt] Start a drain when NO loop is running.
    ///
    /// The seven existing drain sites are all loop epilogues (send/retry/
    /// resume/orphan-tail/retryFromMessage/resumeQueueAfterCancel/post-compact)
    /// — there is no idle-time consumer. `submitProgrammaticPrompt` checks
    /// isProcessing and enqueues in one synchronous @MainActor step, which
    /// closes the classic check-then-act window, but a prompt can still be
    /// enqueued while `isProcessing` is true AFTER the epilogue's drain already
    /// returned (the epilogues await DB reads between the drain and the flip).
    /// The isProcessing didSet calls this on the flip; callers may also call it
    /// directly. Mirrors resumeQueueAfterCancel minus the cancel bookkeeping.
    func startDrainIfIdle(reason: String) {
        guard remoteDeviceId == nil else { return }
        guard !isProcessing, !isDrainingQueue, !isCompacting, !postCompactDrainPending else {
            logger.info("📨[DRAIN] startDrainIfIdle(\(reason)) skipped — isProcessing=\(self.isProcessing) draining=\(self.isDrainingQueue) compacting=\(self.isCompacting) postCompactPending=\(self.postCompactDrainPending)")
            return
        }
        guard !promptQueue.isEmpty else { return }
        logger.info("📨[DRAIN] startDrainIfIdle(\(reason)) — \(self.promptQueue.count) prompt(s), no loop running")
        currentTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.settlePendingStop(before: "startDrainIfIdle")
            self.userDidCancel = false
            self.canResume = false
            // Silent iff nothing a user typed is in this batch.
            let batch = self.promptQueue
            self.programmaticSilentTurn = !batch.isEmpty && batch.allSatisfy { self.silentQueuedPromptIds.contains($0.id) }
            self.silentQueuedPromptIds.subtract(batch.map(\.id))
            self.isProcessing = true
            self.beginBackgroundProcessing()
            await self.drainQueuedPrompts()
            // Same stop-handover rule as every other epilogue: a Stop during
            // the drained run hands state ownership to cancel().
            guard !Task.isCancelled else {
                logger.info("📨[DRAIN] idle-drain epilogue skipped (task cancelled) session=\(self.sessionId ?? "nil")")
                return
            }
            if let sid = self.sessionId {
                let dbMessages = await ChatStore.shared.loadMessages(sessionId: sid)
                self.lastKnownDbSortOrder = dbMessages.last?.sortOrder ?? self.lastKnownDbSortOrder
                self.lastKnownDbCount = dbMessages.count
                self.lastKnownDbOrderHash = Self.computeOrderHash(of: dbMessages)
            }
            logger.info("📨[DRAIN] idle-drain DONE session=\(self.sessionId ?? "nil")")
            self.playCompletionHaptic()
            self.isProcessing = false
            self.endBackgroundProcessing()
        }
    }

    /// Drain any queued prompts after an agent loop finishes.
    /// Called from send(), retry(), resume(), and retryFromMessage() before setting isProcessing=false.
    /// Uses a while loop + final yield to catch prompts queued during the last streaming response.
    /// Reentrancy-guarded entry point. Only ONE drain may be active at a time:
    /// a Stop with queued prompts spawns a fresh resume Task whose drain races
    /// the superseded original Task's post-loop drain, and without this guard
    /// both would run the queued turn and double-fire the next request (every
    /// tool call + reply twice). The guard is set/cleared only on @MainActor so
    /// check-and-set is atomic and held across the inner `await runAgentLoop()`.
    /// [T-ios-concurrent-stop-double-request]
    /// `internal` (not `private`) so `compactAndSend` in the +Compaction
    /// extension file can drain through this same path after a compact.
    func drainQueuedPrompts() async {
        guard !self.isDrainingQueue else {
            logger.info("📨[DRAIN] Already draining in another task — skipping duplicate drain")
            // [T-queue-drain-handover] Remember the request. The task holding
            // the guard may be a stopped turn that is only unwinding (a drained
            // turn cancelled before its first token keeps waiting on HTTP); it
            // will not drain again, and the rescue on isProcessing → false was
            // blocked by the same guard — so the queued prompt sat until the
            // user's next send.
            self.drainRequestedWhileBusy = true
            return
        }
        self.isDrainingQueue = true
        defer {
            self.isDrainingQueue = false
            // [T-queue-drain-handover] Hand the skipped request on now that the
            // guard is free. startDrainIfIdle is a no-op while a loop still
            // runs (that loop's own epilogue / isProcessing rescue drains).
            if self.drainRequestedWhileBusy {
                self.drainRequestedWhileBusy = false
                if !self.promptQueue.isEmpty {
                    self.startDrainIfIdle(reason: "drain-handover")
                }
            }
        }
        await drainQueuedPromptsInner()
    }

    /// The actual drain loop. Unguarded so its own tail-recursion for late
    /// arrivals (below) doesn't trip the reentrancy guard — that guard only
    /// gates cross-Task duplicate entry, which all goes through the wrapper.
    private func drainQueuedPromptsInner() async {
        while !self.userDidCancel && !self.promptQueue.isEmpty {
            // If the Task itself is cancelled (e.g. user tapped stop), don't
            // consume queue items — resumeQueueAfterCancel() handles them
            // in a fresh Task.
            guard !Task.isCancelled else {
                logger.info("📨[DRAIN] Task cancelled — leaving \(self.promptQueue.count) prompt(s) in queue")
                break
            }
            // [T-scheduled-preempt] One take per turn: each scheduled job's fire
            // is its own turn (older piled-up fires of that job coalesced into
            // it); everything else still drains together as before.
            guard let take = self.planQueueTake(at: .turnEnd) else { break }
            guard claimComposerPrompts(promptQueue.filter { take.deliver.contains($0.id) }) else { return }
            let queued = self.removeQueueTake(take)
            guard !queued.isEmpty else { continue }
            let drainReminder = self.scheduledReminder(for: take, delivered: queued, at: .turnEnd)
            // [T-loop-reminder-scheduled-exempt] A scheduled fire's poll is an
            // expected repeat: don't let it count toward a loop warning.
            if take.scheduledJobId != nil { self.toolLoopDetector.exemptNextCallForScheduledFire() }
            logger.info("📨[DRAIN] Draining \(queued.count) queued prompt(s) (scheduled=\(take.scheduledJobId?.prefix(8) ?? "-") coalesced=\(take.coalesced.count))")
            // [T-mute-reset-on-drain] A queued prompt is a new turn. Stopping a
            // sub agent mutes the PARENT'S current turn (results delivered from
            // now on must not restart it); that mute used to be reset only by
            // send/retry/resume, so a prompt drained after the muted turn ended
            // broke out after its first tool round and was never answered.
            self.delegationResultsMuted = false

            let queuedIds = Set(queued.map(\.id))
            for msg in self.messages where msg.isQueued {
                if let pid = msg.queuedPromptId, queuedIds.contains(pid) {
                    // Queue drain: isQueued true -> false. The withdraw button
                    // disappears here, so the bubble's wrap width widens by
                    // ~28pt and any measurement taken while queued is
                    // superseded from this point on.
                    msg.isQueued = false
                    // [T-queued-bubble-height-after-drain] …and the row must be
                    // told: the flip re-renders it in place, so nothing else
                    // re-measures it and the queued (taller) frame is kept.
                    // Same targeted invalidate + reconfigure as an attachment
                    // mount; harmless when the row is not in the list.
                    NotificationCenter.default.post(name: .minisUserAttachmentsMounted, object: msg.id)
                }
            }
            self.scrollToBottomSignal.send()

            let sid = self.sessionId ?? "unknown"
            let uploadsDir = Self.minisUploadsDir(for: sid)
            let isoFmt = ISO8601DateFormatter()
            isoFmt.formatOptions = [.withInternetDateTime]
            let nowStr = isoFmt.string(from: Date())
            try? FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)

            var combinedParts: [AgentContentPart] = []
            var drainPastedParts: [String: [ContentPart]] = [:]
            for prompt in queued {
                if !prompt.attachments.isEmpty {
                    let (attParts, attMetas) = self.processAttachments(prompt.attachments, uploadsDir: uploadsDir, nowStr: nowStr)
                    combinedParts.append(contentsOf: attParts)
                    Self.cleanupAttachmentFiles(prompt.attachments)
                    if let chatMsg = self.messages.first(where: { $0.queuedPromptId == prompt.id }) {
                        chatMsg.attachments = attMetas
                        chatMsg.inputAttachments = []
                        // [T-ios-user-attach-mount-invalidate #182-followup] The
                        // mount above is an in-place +70pt/row content change on
                        // a cell whose item identity does not move; without this
                        // the tile-less height measured moments earlier stays
                        // cached and the bubble truncates (see the Name's doc).
                        NotificationCenter.default.post(name: .minisUserAttachmentsMounted, object: chatMsg.id)
                    }
                }
                if !prompt.text.isEmpty {
                    // [T-paste-single-split] Queued drafts consume their pasted
                    // literals at the same boundary send() does; files land on
                    // the ids planned at enqueue so the born-with cards stay
                    // valid ([T-paste-live-bubble-card]).
                    if let consumed = await self.consumePastedDraft(prompt.text, sessionId: sid,
                                                                   plannedFileIds: prompt.pastePlan) {
                        combinedParts.append(.text(consumed.modelText))
                        drainPastedParts[consumed.modelText] = consumed.storedParts
                        if let chatMsg = self.messages.first(where: { $0.queuedPromptId == prompt.id }) {
                            let extra = consumed.liveCardMetas.filter { meta in
                                !chatMsg.attachments.contains(where: { $0.path == meta.path })
                            }
                            if !extra.isEmpty {
                                chatMsg.attachments.append(contentsOf: extra)
                                NotificationCenter.default.post(name: .minisUserAttachmentsMounted,
                                                                object: chatMsg.id)
                            }
                        }
                    } else {
                        combinedParts.append(.text(prompt.text))
                    }
                }
            }

            guard recoveredDeliveryAllowed(queued) else { return }
            if let drainReminder { combinedParts.append(.text(drainReminder)) }
            let queueAgentMsg = AgentMessage(role: .user, parts: combinedParts)
            let qIdx = self.agentHistory.count
            self.agentHistory.append(queueAgentMsg)
            // [T-edit-anchor-link] Every drained bubble links to the one entry.
            for msg in self.messages where msg.queuedPromptId.map(queuedIds.contains) == true {
                msg.historyAnchorId = queueAgentMsg.anchorId
            }
            if let pid = await self.persistAgentMessage(queueAgentMsg, historyIndex: qIdx, pastedParts: drainPastedParts), qIdx < self.agentHistory.count {
                self.agentHistory[qIdx].dbMessageId = pid
            } else if queued.contains(where: { $0.recoveryOrigin != nil }) {
                return
            }

            guard recoveredDeliveryAllowed(queued) else { return }
            do {
                try await self.runAgentLoop()
            } catch is CancellationError {
                logger.info("Agent loop (queued-drain) cancelled")
                self.finishStoppedTurn()
                // Don't consume remaining queue items — resumeQueueAfterCancel()
                // will pick them up in a fresh Task.
                break
            } catch {
                let rawDesc = String(describing: error)
                logger.error("Agent loop (queued-drain) error: \(rawDesc)")
                if self.turnWasStopped {   // [T-stop-queued-cancel-error]
                    self.finishStoppedTurn()
                } else {
                    let displayDesc = Self.friendlyErrorMessage((error as? LocalizedError)?.errorDescription ?? rawDesc)
                    // [T-stream-empty-banner-trace] Diagnostic: log the
                    // messages-tail state when an agent-loop error
                    // surfaces so we can tell whether the placeholder
                    // assistant message survived the failure (bubble
                    // path) or got pruned beforehand (banner path).
                    // Catalyst users have reported the loading
                    // indicator flashing once and the error red banner
                    // appearing at the top of the chat with no
                    // placeholder bubble — that's the "else" branch
                    // below and it shouldn't happen if runAgentLoop's
                    // line 5124 placeholder is still in `messages`.
                    let lastRoleStr = self.messages.last.map { "\($0.role)" } ?? "nil"
                    let lastBlocks = self.messages.last?.blocks.count ?? -1
                    let lastErr = self.messages.last?.error ?? "nil"
                    let tail3 = self.messages.suffix(3).map { "\($0.role)(\($0.blocks.count)blk err=\($0.error ?? "nil"))" }.joined(separator: " > ")
                    AppLogger(category: "StreamError").error("[StreamError] catch displayDesc=\"\(displayDesc.prefix(120))\" msgCount=\(self.messages.count) lastRole=\(lastRoleStr) lastBlocks=\(lastBlocks) lastErr=\(lastErr) tail=\(tail3)")
                    // [T-ios-retry-tool-blocks-invisible / T-stream-empty-banner-trace]
                    // Resolve the streaming assistant by the last ASSISTANT row,
                    // not messages.last. A queued .user message (enqueuePrompt
                    // appends one mid-tool) sits AFTER the candidate, so
                    // messages.last would be that user row — the error then fell
                    // through to the top red banner (vm.errorMessage) instead of
                    // attaching to the assistant bubble. Same root cause as the
                    // Stop-loses-content fix.
                    if let last = self.messages.last(where: { $0.role == .assistant }) {
                        last.error = displayDesc
                        Task { await self.persistErrorInfo(displayDesc) }  // [T-error-persist-ios]
                        AppLogger(category: "StreamError").error("[StreamError] → bubble path (set last.error)")
                    } else {
                        self.reportTurnFailure(displayDesc)   // [T-ios-error-banner-lost]
                        AppLogger(category: "StreamError").error("[StreamError] → banner path (carrier row + vm.errorMessage set)")
                    }
                }
                break
            }
        }

        // Yield once to let any last-moment enqueuePrompt() calls execute
        await Task.yield()
        if !Task.isCancelled && !self.userDidCancel && !self.promptQueue.isEmpty {
            logger.info("📨[DRAIN] Late arrivals after yield: \(self.promptQueue.count)")
            // Recurse on the INNER worker (we already hold the reentrancy guard)
            // so late-arrival handling isn't skipped by our own guard.
            await drainQueuedPromptsInner()
        }
    }

    /// [T-ios-queued-message-continues-prev-turn] Drain any prompts the user
    /// queued mid-run and append them as ONE standalone user turn, then start a
    /// fresh assistant message so the next loop iteration produces a dedicated
    /// response. Called ONLY from the agent loop's finish branch (after the
    /// current turn's tool loop has fully converged to a no-tool-use assistant
    /// reply), so the queued prompt never gets folded into a mid-loop tool_result
    /// (which made the model treat it as in-loop context for the previous turn).
    ///
    /// Returns true if a prompt was injected (caller should `continue` the loop
    /// instead of breaking). `msgIdx` / `committedBlockCount` are advanced to the
    /// new assistant message. The caller must have already persisted the just-
    /// finished assistant reply before calling this.
    /// [T-scheduled-preempt] What `injectQueuedPromptsAsNewTurn` delivered.
    enum QueueInjection: Equatable {
        case none
        /// The user's follow-up(s) (or anything else that is not a scheduled fire).
        case prompts
        /// One scheduled job's fire (plus any coalesced older fires).
        case scheduledFire
    }

    func injectQueuedPromptsAsNewTurn(
        msgIdx: inout Int,
        committedBlockCount: inout Int,
        turnUsage: TokenUsage,
        at point: QueueDeliveryPoint
    ) async -> QueueInjection {
        // [T-scheduled-preempt] One delivery = one take (QueueDeliveryPlanner):
        // a scheduled fire is its own turn, never merged with other prompts.
        guard let take = planQueueTake(at: point) else { return .none }
        guard !promptQueue.contains(where: { $0.recoveryOrigin != nil && take.deliver.contains($0.id) }) else { return .none }
        guard claimComposerPrompts(promptQueue.filter { take.deliver.contains($0.id) }) else { return .none }
        let queued = removeQueueTake(take)
        guard !queued.isEmpty else { return .none }
        let reminder = scheduledReminder(for: take, delivered: queued, at: point)
        // Mark corresponding chat messages as no longer queued (remove dashed border + X)
        let queuedIds = Set(queued.map(\.id))
        for msg in messages where msg.isQueued {
            if let pid = msg.queuedPromptId, queuedIds.contains(pid) {
                msg.isQueued = false
                // [T-queued-bubble-height-after-drain] Re-measure the row at
                // its sent width (see the idle drain above).
                NotificationCenter.default.post(name: .minisUserAttachmentsMounted, object: msg.id)
            }
        }

        // Build combined parts from all queued prompts (text + attachments)
        let qSid = sessionId ?? "unknown"
        let qUploadsDir = Self.minisUploadsDir(for: qSid)
        let qIsoFormatter = ISO8601DateFormatter()
        qIsoFormatter.formatOptions = [.withInternetDateTime]
        let qNowStr = qIsoFormatter.string(from: Date())
        try? FileManager.default.createDirectory(at: qUploadsDir, withIntermediateDirectories: true)

        var qCombinedParts: [AgentContentPart] = []
        var qPastedParts: [String: [ContentPart]] = [:]
        for prompt in queued {
            if !prompt.attachments.isEmpty {
                let (attParts, attMetas) = processAttachments(prompt.attachments, uploadsDir: qUploadsDir, nowStr: qNowStr)
                qCombinedParts.append(contentsOf: attParts)
                Self.cleanupAttachmentFiles(prompt.attachments)
                // Update the corresponding ChatMessage so attachment thumbnails appear in the UI
                if let chatMsg = messages.first(where: { $0.queuedPromptId == prompt.id }) {
                    chatMsg.attachments = attMetas
                    chatMsg.inputAttachments = []
                    // [T-ios-user-attach-mount-invalidate] See the sibling drain site.
                    NotificationCenter.default.post(name: .minisUserAttachmentsMounted, object: chatMsg.id)
                }
            }
            if !prompt.text.isEmpty {
                // [T-paste-single-split] Same boundary consumption as send();
                // files land on the enqueue-planned ids ([T-paste-live-bubble-card]).
                if let consumed = await consumePastedDraft(prompt.text, sessionId: qSid,
                                                           plannedFileIds: prompt.pastePlan) {
                    qCombinedParts.append(.text(consumed.modelText))
                    qPastedParts[consumed.modelText] = consumed.storedParts
                    if let chatMsg = messages.first(where: { $0.queuedPromptId == prompt.id }) {
                        let extra = consumed.liveCardMetas.filter { meta in
                            !chatMsg.attachments.contains(where: { $0.path == meta.path })
                        }
                        if !extra.isEmpty {
                            chatMsg.attachments.append(contentsOf: extra)
                            NotificationCenter.default.post(name: .minisUserAttachmentsMounted,
                                                            object: chatMsg.id)
                        }
                    }
                } else {
                    qCombinedParts.append(.text(prompt.text))
                }
            }
        }

        // Guard: if every queued prompt was empty (no text, no attachments) the
        // combined parts are empty — an empty user message is a 400. Skip.
        guard !qCombinedParts.isEmpty else {
            logger.warning("injectQueuedPromptsAsNewTurn: \(queued.count) queued prompt(s) produced no content, skipping")
            return .none
        }
        // [T-scheduled-preempt] The reminder rides AFTER the envelope as its own
        // text part: the preset matcher keys off the envelope part, and the chat
        // strips <system-reminder> from user rows, so the card is unchanged.
        if let reminder { qCombinedParts.append(.text(reminder)) }

        // [T-ios-queued-message-interrupt-on-toolclose] Interrupting mid-tool-
        // loop (right after a tool call closed) leaves the agentHistory tail at
        // user(tool_result). The queued message used to be preceded by an
        // assistant "bridge" row so the two user turns would not be merged
        // (#579). [T-bridge-to-reminder] That row taught the model to write the
        // bridge sentence itself at the end of a turn, where it rendered and
        // was persisted as one more example. Now the note rides at the end of
        // the queued message as a <system-reminder> the model reads but does
        // not imitate, and the chat strips from user rows. The tool_result row
        // is untouched; Anthropic merges the two user rows (tool_result first),
        // OpenAI-style APIs send tool → user. A scheduled fire already carries
        // its own reminder (`scheduledReminder`, which says to resume).
        // Only for this interrupt: at a turn end the tail is an assistant reply.
        if agentHistory.last?.role == .user, take.scheduledJobId == nil {
            qCombinedParts.append(.text(RawMessage.queuedInterruptReminderText))
        }

        let queueMsg = AgentMessage(role: .user, parts: qCombinedParts)
        let queueIdx = agentHistory.count
        agentHistory.append(queueMsg)
        // [T-edit-anchor-link] Every injected bubble links to the one entry.
        for msg in messages where msg.queuedPromptId.map(queuedIds.contains) == true {
            msg.historyAnchorId = queueMsg.anchorId
        }
        if let pid = await persistAgentMessage(queueMsg, historyIndex: queueIdx, snapshots: [:], pastedParts: qPastedParts), queueIdx < agentHistory.count {
            agentHistory[queueIdx].dbMessageId = pid
        }
        // Cache markdown on the completed assistant message before starting a new one
        if msgIdx < messages.count {
            for i in messages[msgIdx].blocks.indices {
                if case .text = messages[msgIdx].blocks[i].kind, !messages[msgIdx].blocks[i].content.isEmpty {
                    messages[msgIdx].blocks[i].cachedMarkdown = MarkdownContent(prepareMarkdownForRender(messages[msgIdx].blocks[i].content))
                    cacheAttributedString(for: messages[msgIdx].blocks[i])
                }
            }
            // Clear "thinking" indicator + store usage on the just-finished assistant message
            messages[msgIdx].isAwaitingModelResponse = false
            messages[msgIdx].usage = turnUsage
            publishContextUsage()
            // [T-usage-capsule-time] Stamped with the usage, not before: this
            // is the moment the turn is declared finished, and the capsule
            // that shows the usage shows this clock beside it.
            messages[msgIdx].completedAt = Date()
        }
        // [T-mute-reset-on-drain] The queued prompt injected here starts a new
        // turn inside this loop: a sub-agent stop's mute was for the turn that
        // just ended, not for the user's queued message.
        delegationResultsMuted = false
        // Start a new assistant message so the next response appears below the queued user message
        messages.append(ChatMessage(role: .assistant, content: "", blocks: []))
        msgIdx = messages.count - 1
        committedBlockCount = 0
        self.committedBlockCount = 0
        self.prevCommittedBlockCount = 0   // [T-double-stop-empty-bubble] fresh bubble
        scrollToBottomSignal.send()
        logger.info("Injected \(queued.count) queued prompt(s) as new turn after tool loop, new msgIdx=\(msgIdx) point=\(point) scheduled=\(take.scheduledJobId?.prefix(8) ?? "-")")
        // [T-loop-reminder-scheduled-exempt] Same as the idle drain.
        if take.scheduledJobId != nil { toolLoopDetector.exemptNextCallForScheduledFire() }
        return take.scheduledJobId != nil ? .scheduledFire : .prompts
    }
}
