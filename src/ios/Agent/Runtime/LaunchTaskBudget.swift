//
//  LaunchTaskBudget.swift
//  Minis - unified budget for non-critical launch / prefetch work (Agent/Runtime)
//
//  R19.2 E1. Startup had many independent "nice to have" jobs (model-list
//  refresh, catalog prefetch, sweeps, background warming). Each spawned its
//  own Task with no shared ceiling, so they could all run at once on the first
//  frame and compete with chat/restore work.
//
//  This actor is the single admission point for such work. It is deliberately
//  small and Foundation-only:
//    * a hard total ceiling (`maxConcurrent`, default 2),
//    * foreground interactive work (`beginForegroundWork` / `endForegroundWork`)
//      makes background and prefetch wait — already-running tasks are not
//      cancelled, they simply yield new admissions,
//    * prefetch has its own smaller quota (`maxPrefetch`, default 1) and is
//      paused for NEW admissions while the device is thermally serious or
//      critical (existing prefetch keeps running),
//    * eligible waiters are admitted foreground → background → prefetch, FIFO
//      within a class, so no class can starve,
//    * waiting is cancellation-aware and never holds a slot; `run` releases
//      on every exit path (success, throw, cancellation).
//
//  Correctness-critical launch work (restore reconcile, migrations, the core
//  chat path) is never cancelled or dropped by this budget. R19.5 left it
//  running inline on the main thread; R19.6 E1 routes the launch-time
//  recovery/migration phase through the budget's `.background` class so it
//  yields to active foreground chat/tool work and runs off-main, while
//  `LaunchRecoveryGate` (below) keeps it serialised with user-initiated
//  restore/export so consistency is preserved.
//

import Foundation

/// Priority classes for launch work.
enum LaunchTaskClass: Int, Sendable, Comparable {
    /// Optional warm-up that is invisible to the user (catalog prefetch, …).
    case prefetch = 0
    /// Useful background launch work that can wait for the user to be idle.
    case background = 1
    /// Work the UI is actively waiting for; never yields to background.
    case foreground = 2

    static func < (lhs: LaunchTaskClass, rhs: LaunchTaskClass) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Foundation-only thermal ladder. `serious` and `critical` pause NEW prefetch.
enum LaunchThermalLevel: Int, Sendable, Comparable {
    case nominal = 0
    case fair = 1
    case serious = 2
    case critical = 3

    static func < (lhs: LaunchThermalLevel, rhs: LaunchThermalLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Only prefetch is paused. Background work the user asked for (e.g. a
    /// model refresh they tapped) and all foreground work keep being admitted.
    var pausesNewPrefetch: Bool { self >= .serious }
}

struct LaunchTaskBudgetSnapshot: Sendable, Equatable {
    var activeForeground: Int = 0
    var activeBackground: Int = 0
    var activePrefetch: Int = 0
    /// Interactive foreground work outside this budget (chat send / tool run).
    var foregroundWork: Int = 0
    var thermalLevel: LaunchThermalLevel = .nominal
    var waiting: Int = 0

    var activeTotal: Int { activeForeground + activeBackground + activePrefetch }
}

// BEGIN LaunchTaskBudgetPolicy
/// Pure admission rules behind `LaunchTaskBudget`. The actor below applies
/// them; tests compile and exercise this block without the runtime.
struct LaunchTaskBudgetRules: Sendable {
    let maxConcurrent: Int
    let maxPrefetch: Int

    init(maxConcurrent: Int = 2, maxPrefetch: Int = 1) {
        let total = max(1, maxConcurrent)
        self.maxConcurrent = total
        self.maxPrefetch = max(1, min(maxPrefetch, total))
    }

    /// Whether a queued task of class `cls` may start now.
    ///
    /// Foreground interactive work blocks NEW background/prefetch admissions
    /// (yield, do not cancel). When no foreground work is active, background
    /// and foreground share the total ceiling; prefetch additionally obeys
    /// its own quota and thermal pause.
    func canAdmit(_ cls: LaunchTaskClass, snapshot s: LaunchTaskBudgetSnapshot) -> Bool {
        guard s.activeTotal < maxConcurrent else { return false }
        if s.foregroundWork > 0 { return cls == .foreground }
        switch cls {
        case .foreground, .background:
            return true
        case .prefetch:
            return !s.thermalLevel.pausesNewPrefetch && s.activePrefetch < maxPrefetch
        }
    }

    /// Admission order among eligible waiters: higher class first (foreground
    /// > background > prefetch), older sequence first within one class.
    func ranksBefore(_ a: (cls: LaunchTaskClass, sequence: Int),
                     _ b: (cls: LaunchTaskClass, sequence: Int)) -> Bool {
        if a.cls != b.cls { return a.cls.rawValue > b.cls.rawValue }
        return a.sequence < b.sequence
    }
}
// END LaunchTaskBudgetPolicy

/// Main-actor-free actor; both `run` and the foreground hooks are safe to call
/// from any task. No lock is held across an `await`.
actor LaunchTaskBudget {
    static let shared = LaunchTaskBudget()

    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    private struct Waiter {
        let id: UUID
        let cls: LaunchTaskClass
        let sequence: Int
        let continuation: CheckedContinuation<Bool, Never>
        let cancellation: CancellationFlag
    }

    private let rules: LaunchTaskBudgetRules
    private var activeForeground = 0
    private var activeBackground = 0
    private var activePrefetch = 0
    private var foregroundWork = 0
    private var thermalLevel: LaunchThermalLevel = .nominal
    /// A level injected by tests (or by an explicit lifecycle hook). While
    /// present, the system notification is the only thing allowed to replace
    /// it; polling ProcessInfo on admission must not overwrite it.
    private var injectedThermalLevel: LaunchThermalLevel?
    private var waiters: [Waiter] = []
    private var nextSequence = 0
    private var thermalObserver: NSObjectProtocol?

    init(rules: LaunchTaskBudgetRules = LaunchTaskBudgetRules()) {
        self.rules = rules
        self.thermalLevel = Self.systemThermalLevel()
        self.thermalObserver = Self.observeThermal { [weak self] level in
            Task { await self?.systemThermalDidChange(level) }
        }
    }

    // MARK: - Public API

    /// Run `operation` under the budget. Waits (cancellation-aware) for a slot,
    /// throws `CancellationError` when cancelled before admission, and releases
    /// the slot on success, throw or cancellation inside the operation.
    func run<T>(_ cls: LaunchTaskClass = .background, name: String = "",
                operation: @Sendable () async throws -> T) async throws -> T {
        guard await acquire(cls, name: name) else { throw CancellationError() }
        defer { release(cls) }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Interactive priority signal. Call `beginForegroundWork()` when the user
    /// starts chat/tool work and `endForegroundWork()` when it finishes.
    /// New background/prefetch admissions wait until the count returns to zero.
    func beginForegroundWork() {
        foregroundWork += 1
        refreshThermal()
    }

    func endForegroundWork() {
        foregroundWork = max(0, foregroundWork - 1)
        refreshThermal()
        pump()
    }

    /// Test / lifecycle hook. The default observer follows
    /// `ProcessInfo.thermalStateDidChangeNotification` anyway.
    func setThermalLevel(_ level: LaunchThermalLevel) {
        injectedThermalLevel = level
        thermalLevel = level
        pump()
    }

    /// Observer callback. Real system notifications clear any injected test
    /// level so production follows the device again.
    private func systemThermalDidChange(_ level: LaunchThermalLevel) {
        injectedThermalLevel = nil
        thermalLevel = level
        pump()
    }

    /// Read-only snapshot for diagnostics and tests.
    func snapshot() -> LaunchTaskBudgetSnapshot {
        var s = currentSnapshot()
        s.waiting = waiters.count
        return s
    }

    // MARK: - Acquire / release

    private func acquire(_ cls: LaunchTaskClass, name: String) async -> Bool {
        if Task.isCancelled { return false }
        refreshThermal()
        let flag = CancellationFlag()
        let waiterID = UUID()
        let admitted: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if flag.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                nextSequence += 1
                waiters.append(Waiter(id: waiterID, cls: cls, sequence: nextSequence,
                                      continuation: continuation, cancellation: flag))
                pump()
            }
        } onCancel: {
            flag.cancel()
            Task { await self.cancelWaiter(id: waiterID) }
        }
        guard admitted else { return false }
        // Cancellation can win the race with admission: return the slot the
        // same way `release` would.
        if Task.isCancelled {
            release(cls)
            return false
        }
        return true
    }

    private func release(_ cls: LaunchTaskClass) {
        switch cls {
        case .foreground: activeForeground = max(0, activeForeground - 1)
        case .background: activeBackground = max(0, activeBackground - 1)
        case .prefetch: activePrefetch = max(0, activePrefetch - 1)
        }
        pump()
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
        pump()
    }

    // MARK: - Admission

    private func currentSnapshot() -> LaunchTaskBudgetSnapshot {
        LaunchTaskBudgetSnapshot(activeForeground: activeForeground,
                                 activeBackground: activeBackground,
                                 activePrefetch: activePrefetch,
                                 foregroundWork: foregroundWork,
                                 thermalLevel: thermalLevel)
    }

    private func pump() {
        while true {
            // Drop already-cancelled waiters before any admission decision, so
            // a cancelled task is never handed a slot it will not release.
            var cancelled: [Waiter] = []
            waiters.removeAll { waiter in
                if waiter.cancellation.isCancelled {
                    cancelled.append(waiter)
                    return true
                }
                return false
            }
            for waiter in cancelled { waiter.continuation.resume(returning: false) }

            let snapshot = currentSnapshot()
            var bestIndex: Int?
            for index in waiters.indices {
                let waiter = waiters[index]
                guard rules.canAdmit(waiter.cls, snapshot: snapshot) else { continue }
                if let best = bestIndex {
                    let current = waiters[best]
                    if rules.ranksBefore((cls: waiter.cls, sequence: waiter.sequence),
                                         (cls: current.cls, sequence: current.sequence)) {
                        bestIndex = index
                    }
                } else {
                    bestIndex = index
                }
            }
            guard let index = bestIndex else { return }
            let granted = waiters.remove(at: index)
            switch granted.cls {
            case .foreground: activeForeground += 1
            case .background: activeBackground += 1
            case .prefetch: activePrefetch += 1
            }
            granted.continuation.resume(returning: true)
            // Loop: more waiters may fit under the ceiling in the same pump.
        }
    }

    // MARK: - Thermal

    private nonisolated static func systemThermalLevel() -> LaunchThermalLevel {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    private func refreshThermal() {
        if let injectedThermalLevel {
            if thermalLevel != injectedThermalLevel { thermalLevel = injectedThermalLevel }
            return
        }
        let current = Self.systemThermalLevel()
        if current != thermalLevel {
            thermalLevel = current
            pump()
        }
    }

    private nonisolated static func observeThermal(
        _ onChange: @escaping @Sendable (LaunchThermalLevel) -> Void
    ) -> NSObjectProtocol? {
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
        ) { _ in
            onChange(LaunchTaskBudget.systemThermalLevel())
        }
    }
}

/// [R19.6 E1] Serialises launch-time recovery/migration with user-initiated
/// backup/restore/export.
///
/// Why a gate on top of the budget
/// -------------------------------
/// `LaunchTaskBudget` makes background launch work yield to foreground work —
/// it can therefore be ADMITTED LATER than launch. That is fine for optional
/// warm-ups, but restore reconciliation and one-shot migrations touch the
/// same live directories / stores that a user-initiated restore or export
/// touches. If the user opens a backup immediately after launch, the two must
/// not overlap (nor must the user's restore run before reconcile finished).
///
/// Protocol:
///  1. At launch, BEFORE scheduling the maintenance task, call
///     `registerLaunchMaintenance()` synchronously (one call per task).
///  2. The maintenance task runs `runLaunchMaintenance { ... }`: the body is
///     admitted through `LaunchTaskBudget.shared.run(.background)` (so it
///     yields to active foreground chat/tool work and pauses behind nothing
///     else) and the gate opens once every registered task has finished —
///     whether it succeeded, failed or was refused admission.
///  3. User-initiated entry points `await waitForLaunchMaintenance()` before
///     taking their own activity lock. They therefore observe the
///     post-reconcile state and never run concurrently with it.
///
/// The gate only uses an `NSLock` + continuations (no lock is held across an
/// await), so `registerLaunchMaintenance()` is safe to call from synchronous
/// launch code such as `MinisApp.init`.
final class LaunchRecoveryGate: @unchecked Sendable {
    static let shared = LaunchRecoveryGate()

    private let lock = NSLock()
    private var pendingMaintenance = 0
    private var launchPhaseClosed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init() {}

    /// Register one launch-maintenance task before scheduling it. Must be
    /// called synchronously at launch so a user operation that starts right
    /// afterwards still waits for the registered task(s).
    func registerLaunchMaintenance() {
        lock.lock()
        pendingMaintenance += 1
        launchPhaseClosed = false
        lock.unlock()
    }

    /// Run one registered launch-maintenance task under the shared budget's
    /// `.background` class and open the gate when the last registered task
    /// exits. The gate opens on failure/cancellation too: a failed reconcile
    /// must never block a user restore forever (it already preserved its
    /// rollback snapshots and logged the failure).
    func runLaunchMaintenance<T>(
        name: String = "",
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        do {
            let value = try await LaunchTaskBudget.shared.run(.background, name: name, operation: operation)
            completeLaunchMaintenance()
            return value
        } catch {
            completeLaunchMaintenance()
            throw error
        }
    }

    /// Awaited by user-initiated backup/restore/export before they start.
    /// Returns immediately when no launch maintenance is registered/running
    /// (e.g. a later in-process call, or tests that never register any).
    func waitForLaunchMaintenance() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if launchPhaseClosed || pendingMaintenance == 0 {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    /// Read-only diagnostic for tests/diagnostics.
    var isLaunchMaintenanceComplete: Bool {
        lock.lock(); defer { lock.unlock() }
        return launchPhaseClosed || pendingMaintenance == 0
    }

    private func completeLaunchMaintenance() {
        lock.lock()
        pendingMaintenance = max(0, pendingMaintenance - 1)
        var pending: [CheckedContinuation<Void, Never>] = []
        if pendingMaintenance == 0 {
            launchPhaseClosed = true
            pending = waiters
            waiters.removeAll()
        }
        lock.unlock()
        // Resume outside the lock: the awaiting task may immediately call back
        // into the gate / scheduler.
        for continuation in pending { continuation.resume() }
    }
}
