import Foundation
import UIKit

private let logger = AppLogger(category: "AIChatViewModel")

// R20 streaming display coordinator.
//
// All entry points are MainActor-isolated. Every asynchronous display result is
// admitted by (VM instance, run generation, session handle) plus the original
// (messageId, blockId). Array indices are never used to identify a target.
//
// Markdown parsing remains off-main in detached workers, but the workers are
// real cancellable tasks held by the coordinator. A shared admission policy
// caps them at `maxConcurrentParses` across all sessions; visible work wins.
// Each token has at most one in-flight parse and one latest waiting snapshot.

/// One detached parse worker. The coordinator retains and cancels this task
/// directly (cancelling only an outer waiter would leave cmark running).
final class R20MarkdownParseWorker: @unchecked Sendable {
    let task: Task<MarkdownContent?, Never>

    init(text: String, priority: TaskPriority = .userInitiated) {
        task = Task.detached(priority: priority) { () -> MarkdownContent? in
            if Task.isCancelled { return nil }
            let prepared = prepareMarkdownForRender(text)
            if Task.isCancelled { return nil }
            let parsed = MarkdownContent(prepared)
            if Task.isCancelled { return nil }
            return parsed
        }
    }

    func cancel() { task.cancel() }
}

@MainActor
final class StreamingDisplayCoordinator {
    private struct ParseJob {
        let token: DisplayBlockToken
        let snapshot: DisplaySnapshot
        let priority: StreamingParsePriority
    }

    private weak var viewModel: AIChatViewModel?
    private var coalescer = TokenizedStreamingCoalescer()
    private var deferred = TokenizedDeferredStreamingQueue<MarkdownContent>()
    private var pool: StreamingParseAdmissionPolicy
    private var jobs: [UUID: ParseJob] = [:]
    private var workers: [UUID: R20MarkdownParseWorker] = [:]
    private var jobIdByToken: [DisplayBlockToken: UUID] = [:]
    private var visibilityObservers: [NSObjectProtocol] = []
    private final class WeakDrip {
        weak var value: R20SmoothTextDrip?
        init(_ value: R20SmoothTextDrip) { self.value = value }
    }
    private var smoothDrips: [ObjectIdentifier: WeakDrip] = [:]
    private(set) var isScrollFollowSuppressed = false
    /// Stable per-coordinator identity used to construct run tokens. This is
    /// needed by background producers that cannot read the VM's MainActor
    /// `vmInstanceId` synchronously.
    let displayInstanceId: String

    private(set) var runGeneration: UInt64 = 1
    private(set) var activeSessionHandle: SessionHandle?
    private(set) var promotedFromDraftHandle: SessionHandle?
    private(set) var parseStarts = 0
    private(set) var resumes = 0
    private(set) var maxConcurrentParses: Int

    init(viewModel: AIChatViewModel, maxConcurrentParses: Int = 2) {
        self.viewModel = viewModel
        self.displayInstanceId = String(viewModel.vmInstanceId)
        self.maxConcurrentParses = max(1, maxConcurrentParses)
        self.pool = StreamingParseAdmissionPolicy(maxWorkers: max(1, maxConcurrentParses))
        installVisibilityObservers()
    }

    deinit {
        for worker in workers.values { worker.cancel() }
        for observer in visibilityObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func installVisibilityObservers() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.didEnterBackgroundNotification,
            UIApplication.willEnterForegroundNotification,
            UIApplication.didBecomeActiveNotification
        ]
        for name in names {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.externalVisibilityChanged()
                }
            }
            visibilityObservers.append(observer)
        }
    }

    // MARK: Run identity

    func currentRunToken(viewModel vm: AIChatViewModel) -> DisplayRunToken {
        DisplayRunToken(
            vmInstance: displayInstanceId,
            runGeneration: runGeneration,
            sessionHandle: activeSessionHandle ?? vm.r20SessionHandle
        )
    }

    /// Transitional identity for pre-R20 index-based entry points. It can only
    /// ever refer to the current generation (old generation numbers fail); it
    /// carries no session handle and is rejected once the VM is bound to a
    /// different canonical session. New async producers must use explicit
    /// DisplayRunToken values.
    func currentLegacyRunToken() -> DisplayRunToken {
        DisplayRunToken(vmInstance: displayInstanceId, runGeneration: runGeneration, sessionHandle: nil)
    }

    @discardableResult
    func beginRun(sessionHandle: SessionHandle) -> DisplayRunToken {
        runGeneration &+= 1
        if runGeneration == 0 { runGeneration = 1 }
        activeSessionHandle = sessionHandle
        promotedFromDraftHandle = nil
        isScrollFollowSuppressed = false
        cancelWorkOnly()
        if let vm = viewModel {
            return DisplayRunToken(vmInstance: String(vm.vmInstanceId),
                                   runGeneration: runGeneration, sessionHandle: sessionHandle)
        }
        return DisplayRunToken(vmInstance: displayInstanceId, runGeneration: runGeneration, sessionHandle: sessionHandle)
    }

    @discardableResult
    func resetRun(reason: String, sessionHandle: SessionHandle?) -> DisplayRunToken {
        runGeneration &+= 1
        if runGeneration == 0 { runGeneration = 1 }
        activeSessionHandle = sessionHandle
        promotedFromDraftHandle = nil
        isScrollFollowSuppressed = false
        cancelWorkOnly()
        if let vm = viewModel {
            logger.info("[StreamDisplay] reset run=\(runGeneration) reason=\(reason) sid=\(sessionHandle?.id.prefix(8) ?? "nil") vm=\(vm.vmInstanceId)")
            return DisplayRunToken(vmInstance: String(vm.vmInstanceId),
                                   runGeneration: runGeneration, sessionHandle: sessionHandle)
        }
        return DisplayRunToken(vmInstance: displayInstanceId, runGeneration: runGeneration, sessionHandle: sessionHandle)
    }

    /// Draft -> formal session promotion keeps the same run generation. The
    /// old draft handle is remembered only for this promotion so a token
    /// captured before `ensureSession()` can finish in the same run. Any later
    /// reset/advance invalidates it through the synchronous generation store.
    func updateSessionHandlePreservingRun(_ newHandle: SessionHandle) {
        if let old = activeSessionHandle, old != newHandle,
           old.domain == newHandle.domain, old.id.hasPrefix("draft:") {
            promotedFromDraftHandle = old
        }
        activeSessionHandle = newHandle
    }

    // MARK: Pause / visibility

    private var isPaused: Bool {
        guard let vm = viewModel else { return true }
        return vm.streamingUIUpdatesSuspended || vm.transitionSuspended || !vm.isStreamingDisplayActive
    }

    private func externalVisibilityChanged() {
        guard let vm = viewModel else { return }
        if isPaused {
            pauseForSuspension()
        } else {
            // Offscreen/background work only affected pure display; the agent
            // continued and the latest snapshot is still queued here.
            vm.flushDeferredStreamingTextUpdateIfNeeded()
            resumePendingParses()
        }
    }

    /// Cancels active/waiting parse workers while keeping each token's latest
    /// raw snapshot in the waiting slot. No UI write or agent cancellation.
    func pauseForSuspension() {
        guard viewModel != nil else { return }
        for entry in smoothDrips.values { entry.value?.suspend() }
        for token in Array(jobIdByToken.keys) {
            if let snapshot = coalescer.inFlight(for: token) {
                coalescer.deferLaunch(token, snapshot: snapshot)
            }
            cancelJob(for: token)
        }
        // Tokens that were waiting in the pool but somehow lack an in-flight
        // snapshot are left alone; resume() will only promote valid latest.
        drainPool()
    }

    // MARK: Submission

    @discardableResult
    func submit(token: DisplayBlockToken, text: String,
                cacheAttributedString: Bool, requestScroll: Bool,
                priority: StreamingParsePriority? = nil) -> Bool {
        guard let vm = viewModel,
              vm.isDisplayTokenCurrent(token.run),
              vm.containsDisplayTextBlock(token) else { return false }
        guard let snapshot = coalescer.submit(token, text: text,
                                               cacheAttributedString: cacheAttributedString,
                                               requestScroll: requestScroll) else {
            return true
        }
        if isPaused {
            coalescer.deferLaunch(token, snapshot: snapshot)
            return true
        }
        enqueueJob(token: token, snapshot: snapshot,
                   priority: priority ?? vm.displayParsePriority(for: token.run.sessionHandle))
        return true
    }

    /// Legacy index-based entry point. The message/block IDs still identify
    /// the target; indices are ignored. New callers pass a run token.
    @discardableResult
    func submit(msgIdx: Int, blockIdx: Int, messageId: UUID, blockId: UUID,
                text: String, cacheAttributedString: Bool, requestScroll: Bool) -> Bool {
        guard let vm = viewModel else { return false }
        let run = currentLegacyRunToken()
        let token = DisplayBlockToken(run: run, messageId: messageId, blockId: blockId)
        // Legacy index-based callers predate explicit run tokens. They are
        // admitted only while their IDs still match this VM and its current
        // run; unlike token callers they may not bypass a changed session.
        return submit(token: token, text: text, cacheAttributedString: cacheAttributedString, requestScroll: requestScroll)
    }

    // MARK: Parse admission / real workers

    private func enqueueJob(token: DisplayBlockToken, snapshot: DisplaySnapshot,
                            priority: StreamingParsePriority) {
        guard !isPaused else {
            coalescer.deferLaunch(token, snapshot: snapshot)
            return
        }
        // A token can only own one worker at a time; replace only if stale.
        if let existing = jobIdByToken[token], let job = jobs[existing],
           job.snapshot.generation == snapshot.generation {
            return
        }
        if let existing = jobIdByToken[token] { cancelJob(for: existing) }
        let id = UUID()
        jobs[id] = ParseJob(token: token, snapshot: snapshot, priority: priority)
        jobIdByToken[token] = id
        _ = pool.enqueue(id: id, priority: priority)
        drainPool()
    }

    private func drainPool() {
        guard !isPaused else { return }
        while pool.hasCapacity, let id = pool.admitNext(), let job = jobs[id] {
            parseStarts += 1
            let worker = R20MarkdownParseWorker(text: job.snapshot.text)
            workers[id] = worker
            let generation = job.snapshot.generation
            let token = job.token
            Task { @MainActor [weak self] in
                let parsed = await worker.task.value
                self?.finishParse(jobId: id, token: token, generation: generation, parsed: parsed)
            }
        }
    }

    private func cancelJob(for token: DisplayBlockToken) {
        guard let id = jobIdByToken.removeValue(forKey: token) else { return }
        cancelJob(for: id)
    }

    private func cancelJob(for id: UUID) {
        guard let job = jobs[id] else { return }
        if jobIdByToken[job.token] == id { jobIdByToken.removeValue(forKey: job.token) }
        if let worker = workers[id] {
            // The detached cmark worker is really cancelled, but its slot is
            // not released until its task actually returns: a synchronous
            // parser may not observe cancellation until it unwinds. Counting
            // that retiring worker preserves the global concurrency budget.
            worker.cancel()
            return
        }
        // Never admitted: remove it from the waiting queue immediately.
        _ = pool.cancel(id)
        jobs.removeValue(forKey: id)
    }

    private func finishParse(jobId: UUID, token: DisplayBlockToken,
                             generation: UInt64, parsed: MarkdownContent?) {
        // Every admitted worker releases exactly its own slot when its real
        // task returns. A replaced/cancelled (retired) worker has already been
        // removed from jobIdByToken and cannot touch a newer token's state.
        guard let job = jobs[jobId] else { return }
        jobs.removeValue(forKey: jobId)
        workers.removeValue(forKey: jobId)
        pool.finish(jobId)
        guard job.token == token, job.snapshot.generation == generation,
              jobIdByToken[token] == jobId else {
            drainPool()
            return
        }
        jobIdByToken.removeValue(forKey: token)

        guard let vm = viewModel else {
            drainPool()
            return
        }
        guard vm.isDisplayTokenCurrent(token.run), vm.containsDisplayTextBlock(token) else {
            coalescer.invalidate(token)
            drainPool()
            return
        }
        guard let parsed else {
            // Worker was cancelled without a replacement job. Put the raw
            // snapshot back as latest; never apply nil AST. Do not immediately
            // re-admit it here (a genuinely cancelled worker must stay idle
            // until a new snapshot or pause resume arrives).
            if let snapshot = coalescer.inFlight(for: token) {
                coalescer.deferLaunch(token, snapshot: snapshot)
            }
            drainPool()
            return
        }
        switch coalescer.complete(token, generation: generation) {
        case .none:
            break
        case .stale(let next):
            // Drop the older AST; launch only the single newest waiting one.
            if isPaused {
                coalescer.deferLaunch(token, snapshot: next)
            } else {
                enqueueJob(token: token, snapshot: next,
                           priority: vm.displayParsePriority(for: token.run.sessionHandle))
            }
        case .apply(let snapshot):
            if isPaused {
                // Keep the latest raw snapshot without retaining the AST.
                coalescer.deferLaunch(token, snapshot: snapshot)
            } else if vm.isDisplayTokenCurrent(token.run) {
                let applied = vm.applyStreamingTextBlockContentForR20(
                    runToken: token.run,
                    messageId: token.messageId,
                    blockId: token.blockId,
                    text: snapshot.text,
                    parsedMarkdown: parsed,
                    cacheAttributedString: snapshot.cacheAttributedString,
                    requestScroll: snapshot.requestScroll
                )
                _ = applied
            }
        }
        drainPool()
    }

    // MARK: Deferred updates (paused display)

    func enqueueDeferred(token: DisplayBlockToken, text: String,
                         parsedMarkdown: MarkdownContent?, cacheAttributedString: Bool,
                         requestScroll: Bool = false) {
        deferred.enqueue(TokenizedStreamingTextSnapshot(
            token: token,
            text: text,
            payload: parsedMarkdown,
            cacheAttributedString: cacheAttributedString,
            requestScroll: requestScroll
        ))
    }

    /// Legacy signature; maps to the current run token for that message/block.
    func enqueueDeferred(messageId: UUID, blockId: UUID, text: String,
                         parsedMarkdown: MarkdownContent?, cacheAttributedString: Bool) {
        guard let vm = viewModel else { return }
        let token = DisplayBlockToken(run: currentLegacyRunToken(), messageId: messageId, blockId: blockId)
        enqueueDeferred(token: token, text: text, parsedMarkdown: parsedMarkdown,
                        cacheAttributedString: cacheAttributedString, requestScroll: false)
    }

    /// Drains raw deferred snapshots in first-insertion order. Each token is
    /// revalidated and its message/block located by ID, so index shifts are
    /// harmless. Authoritative full text is applied immediately when paused
    /// work resumes; AST/cache preparation remains asynchronous.
    func flushDeferred(on vm: AIChatViewModel) {
        let pending = deferred.drain()
        guard !pending.isEmpty else { return }
        var didApply = false
        var shouldScroll = false
        for update in pending {
            let token = update.token
            guard vm.isDisplayTokenCurrent(token.run), vm.containsDisplayTextBlock(token) else { continue }
            if let payload = update.payload {
                if vm.applyStreamingTextBlockContentForR20(
                    runToken: token.run,
                    messageId: token.messageId,
                    blockId: token.blockId,
                    text: update.text,
                    parsedMarkdown: payload,
                    cacheAttributedString: update.cacheAttributedString,
                    requestScroll: false
                ) {
                    didApply = true
                    if update.requestScroll { shouldScroll = true }
                }
            } else {
                // Apply the full raw text now (persistence/title generation
                // must see it), without blocking MainActor on cmark. Then let
                // the worker fill AST and final attributed cache.
                let applied = vm.applyStreamingTextBlockContentForR20(
                    runToken: token.run,
                    messageId: token.messageId,
                    blockId: token.blockId,
                    text: update.text,
                    parsedMarkdown: nil,
                    cacheAttributedString: false,
                    requestScroll: false
                )
                if applied {
                    didApply = true
                    if update.requestScroll { shouldScroll = true }
                    if !update.text.isEmpty {
                        _ = submit(token: token, text: update.text,
                                   cacheAttributedString: update.cacheAttributedString,
                                   requestScroll: false, priority: .visible)
                    }
                }
            }
        }
        if didApply, shouldScroll,
           StreamingScrollPolicy.shouldFollow(requestScroll: true,
                                               isNearBottom: vm.isNearBottom,
                                               scrollModeIsAuto: !vm.isStreamingTopScrollHoldActive) {
            vm.scrollToBottomSignal.send()
        }
    }

    /// Resumes raw deferred updates and parses that were waiting for pause to
    /// lift. Late results from before the pause are still generation-checked.
    func resumePendingParses() {
        guard let vm = viewModel, !isPaused else { return }
        for entry in smoothDrips.values { entry.value?.resume() }
        flushDeferred(on: vm)
        guard !isPaused else { return }
        var didResume = false
        for token in coalescer.allTokens {
            guard vm.isDisplayTokenCurrent(token.run), vm.containsDisplayTextBlock(token) else {
                coalescer.invalidate(token)
                cancelJob(for: token)
                continue
            }
            if let next = coalescer.resume(token) {
                didResume = true
                enqueueJob(token: token, snapshot: next,
                           priority: vm.displayParsePriority(for: token.run.sessionHandle))
            }
        }
        if didResume {
            resumes += 1
            logger.info("[StreamDisplay] resume pending parses blocks=\(coalescer.inFlightCount) deferred=\(deferred.count)")
        }
        drainPool()
    }

    // MARK: Invalidation

    /// Drops only this exact run/message/block's in-flight and queued work.
    /// A late task from another generation cannot clear the new block's job.
    func invalidate(token: DisplayBlockToken) {
        coalescer.invalidate(token)
        cancelJob(for: token)
        deferred.remove { $0 == token }
    }

    /// Legacy block-id-only invalidation. Restricted to the current run so an
    /// old generation cannot touch a new handle; new callers use token form.
    func invalidate(blockId: UUID) {
        // UUID block identity is unique within the current run regardless of
        // whether the job was submitted with an explicit run token or the
        // transitional legacy token. Old runs differ in runGeneration and stay
        // untouched.
        for token in coalescer.allTokens where token.blockId == blockId && token.run.runGeneration == runGeneration {
            invalidate(token: token)
        }
        deferred.remove { $0.blockId == blockId && $0.run.runGeneration == runGeneration }
        for token in Array(jobIdByToken.keys) where token.blockId == blockId && token.run.runGeneration == runGeneration {
            cancelJob(for: token)
        }
    }

    /// Cancels all display work and invalidates every prior token. Does not
    /// touch agent tasks, jobs, persistence, or protocol streams.
    func cancelAll() {
        runGeneration &+= 1
        if runGeneration == 0 { runGeneration = 1 }
        cancelWorkOnly()
    }

    private func cancelWorkOnly() {
        for entry in smoothDrips.values { entry.value?.cancel() }
        smoothDrips.removeAll(keepingCapacity: false)
        for id in Array(jobs.keys) { cancelJob(for: id) }
        jobIdByToken.removeAll(keepingCapacity: false)
        coalescer.removeAll()
        deferred.removeAll()
        // Retired active workers still own their slots until they unwind, so
        // there is no admissible work right now. New-run work waits in the
        // same bounded queue behind them.
    }

    // MARK: Diagnostics / tests

    var inFlightCount: Int { coalescer.inFlightCount }
    var waitingSnapshotCount: Int { coalescer.waitingCount }
    var activeWorkerCount: Int { pool.activeCount }
    var queuedWorkerCount: Int { pool.waitingCount }
    var deferredCount: Int { deferred.count }

    // MARK: Smooth drip ownership

    /// Tracks a paced reveal task without retaining it or its VM. Pausing the
    /// coordinator suspends the reveal target, so the task waits on its async
    /// event stream instead of waking every 45 ms while hidden.
    func registerSmoothDrip(_ drip: R20SmoothTextDrip) {
        smoothDrips[ObjectIdentifier(drip)] = WeakDrip(drip)
        if isPaused { drip.suspend() }
    }

    func unregisterSmoothDrip(_ drip: R20SmoothTextDrip) {
        smoothDrips.removeValue(forKey: ObjectIdentifier(drip))
    }

    /// U6: a status-bar jump to the top is browsing. While it is being
    /// resolved, display fallback must not request a competing bottom scroll.
    func setScrollFollowSuppressed(_ suppressed: Bool) {
        isScrollFollowSuppressed = suppressed
    }
}
