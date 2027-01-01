#!/usr/bin/env swift
// R19.2 E1 launch-task budget executable harness.
//
// Compiles the SHIPPING Foundation-only `Agent/Runtime/LaunchTaskBudget.swift`
// together with an embedded main.swift and exercises:
//   - total ceiling, per-class ordering (foreground > background > prefetch,
//     FIFO inside a class) and the prefetch sub-quota,
//   - foreground interactive work makes new background/prefetch wait (yield,
//     not cancel) while foreground budget work is still admitted,
//   - thermal serious/critical pauses NEW prefetch only; fair/nominal resume,
//   - cancellation while waiting consumes no slot and throws CancellationError,
//   - release on success and on thrown errors; no deadlock under a mixed load.
// Also checks that correctness-critical launch work (migrations/restore) was
// deliberately left outside the non-critical budget in MinisApp.swift.
//
// Not a full app compile and not a device test.
// Run: swift R192LaunchBudgetTests.swift   (needs swiftc; macOS/Linux)

import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  PASS \(label)" : "  FAIL \(label)")
    if !condition { failures += 1 }
}

func source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

let budgetSource = source("Agent/Runtime/LaunchTaskBudget.swift")
let appSource = source("MinisApp.swift")
let providerStoreSource = source("Providers/ProviderConfigStore.swift")
let chatVMSource = source("Agent/Chat/AIChatViewModel.swift")
let backgroundSettingsSource = source("Views/Settings/EnhancedBackgroundSettingsView.swift")
let providerDetailSource = source("Views/Providers/ProviderInstanceDetailView.swift")
let modelsDevSource = source("Providers/ModelsDevAPI.swift")
let skillStoreSource = source("Agent/Session/SkillStore.swift")
let cacheKeepAliveSource = source("Agent/Background/CacheKeepAliveManager.swift")
let networkHubSource = source("Agent/Network/NetworkHub.swift")
let priceCatalogSource = source("Agent/Chat/PriceCatalogStore.swift")
check("LaunchTaskBudget.swift readable", !budgetSource.isEmpty)
check("MinisApp.swift readable", !appSource.isEmpty)
check("ProviderConfigStore.swift readable", !providerStoreSource.isEmpty)
check("AIChatViewModel.swift readable", !chatVMSource.isEmpty)
check("EnhancedBackgroundSettingsView.swift readable", !backgroundSettingsSource.isEmpty)
check("ProviderInstanceDetailView.swift readable", !providerDetailSource.isEmpty)
check("LaunchTaskBudget is Foundation-only (no UIKit/AppLogger dependency)",
      budgetSource.hasPrefix("//") && budgetSource.contains("import Foundation")
      && !budgetSource.contains("import UIKit") && !budgetSource.contains("AppLogger("))

print("\n[1] Correctness-critical startup work stays outside the non-critical budget")
let migrationsStaySynchronous = appSource.contains("ProviderMigration.migrateIfNeeded(store: ProviderConfigStore.shared)")
    && appSource.contains("BackupRestoreJournal.reconcileAtLaunch()")
    && appSource.contains("AgentToolSwitch.migrateLegacyIfNeeded()")
check("migrations and restore reconcile remain direct launch calls", migrationsStaySynchronous)
let autoModelRefreshBudgeted = providerStoreSource.contains("LaunchTaskBudget.shared.run(.background)")
    && providerStoreSource.contains("await refreshModelsInBackground(for: instance, caller: \"autoRefreshModels(daily)\")")
    && providerStoreSource.contains("await self?.refreshModels(for: instance, caller: caller)")
    && providerStoreSource.contains("await self?.refreshModelsInBackground(for: instance, caller: \"voiceModalityMigration(staggered)\")")
check("automatic model discovery refreshes run as budgeted background work", autoModelRefreshBudgeted)
let manualRefreshStaysDirect = providerDetailSource.contains("await store.refreshModels(for: freshInstance, caller: \"refreshModels(detail-view)\")")
    && !providerDetailSource.contains("LaunchTaskBudget")
check("manual refresh entry points bypass the background budget", manualRefreshStaysDirect)
let chatSignalsForeground = chatVMSource.contains("LaunchTaskBudget.shared.beginForegroundWork()")
    && chatVMSource.contains("LaunchTaskBudget.shared.endForegroundWork()")
check("chat/tool loops signal foreground work so background/prefetch yield", chatSignalsForeground)
let voicePrefetchBudgeted = backgroundSettingsSource.contains("LaunchTaskBudget.shared.run(.prefetch)")
    && backgroundSettingsSource.contains("Task.detached(priority: .utility)")
    && backgroundSettingsSource.contains("AVSpeechSynthesisVoice.speechVoices()")
check("TTS voice catalog warm-up runs as budgeted prefetch", voicePrefetchBudgeted)
let ledgerHookInstalled = appSource.contains("UsageLedgerStore.shared.installObservers()")
check("MinisApp installs the persisted usage-ledger observers at launch", ledgerHookInstalled)
// [R19.5 E1] Remaining optional launch/background work is routed through the
// shared budget, while routing-critical / health-repair paths stay direct.
let modelsDevPrewarmBudgeted = appSource.contains("LaunchTaskBudget.shared.run(.prefetch)")
    && appSource.contains("ModelsDevAPI.prewarmReleaseIndex()")
    && appSource.contains("Task.detached(priority: .utility)")
    && appSource.components(separatedBy: "LaunchTaskBudget.shared.run(.prefetch)").count - 1 >= 2
check("models.dev release-index warm-up and launch credential diagnostic are budgeted prefetch",
      modelsDevPrewarmBudgeted)
let modelsDevRefreshBudgeted = modelsDevSource.contains("LaunchTaskBudget.shared.run(.background)")
    && modelsDevSource.contains("await refreshFromNetwork()")
    && modelsDevSource.contains("isRefreshing = false")
    && modelsDevSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
check("models.dev background catalog refresh is budgeted background work and clears single-flight on refusal",
      modelsDevRefreshBudgeted)
let skillSiblingBudgeted = skillStoreSource.contains("LaunchTaskBudget.shared.run(.background)")
    && skillStoreSource.contains("await self.downloadSiblingFiles(ghInfo: ghInfo, destDir: skillDir, skill: skill)")
check("post-import skill sibling download yields as budgeted background work", skillSiblingBudgeted)
let cacheKeepAliveBudgeted = cacheKeepAliveSource.contains("LaunchTaskBudget.shared.run(.prefetch)")
    && cacheKeepAliveSource.contains("await sendWarmup(sessionId: sessionId, generation: generation)")
    && cacheKeepAliveSource.contains("guard Self.allowsWarmup, let state = sessions[sessionId], state.generation == generation,")
    && cacheKeepAliveSource.contains("state.timer === timer")
check("prompt-cache keep-alive warm-up is prefetch-budgeted", cacheKeepAliveBudgeted)
let priceCatalogAutoBudgeted = priceCatalogSource.contains("LaunchTaskBudget.shared.run(.background)")
    && priceCatalogSource.components(separatedBy: "LaunchTaskBudget.shared.run(.background)").count - 1 >= 2
    && priceCatalogSource.contains("func refreshOnAppear() async")
    && priceCatalogSource.contains("await refreshIfNeeded()")
check("automatic price-catalog refresh is budgeted background work while manual refresh stays direct",
      priceCatalogAutoBudgeted)
check("network routing / dead-entry repair stays outside the non-critical budget",
      !networkHubSource.contains("LaunchTaskBudget"))

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r192-launch-budget-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let budgetURL = temporary.appendingPathComponent("LaunchTaskBudget.swift")
let mainURL = temporary.appendingPathComponent("main.swift")
let executableURL = temporary.appendingPathComponent("r192-budget")

let harness = #"""
import Foundation

var fails = 0
func expect(_ label: String, _ condition: Bool) {
    print(condition ? "RESULT pass \(label)" : "RESULT fail \(label)")
    if !condition { fails += 1 }
}
func sleepMs(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

final class OrderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ v: String) { lock.lock(); values.append(v); lock.unlock() }
    var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return values }
}

// 0. Pure rules: total cap, foreground-work yield, thermal prefetch pause,
//    prefetch sub-quota and ordering.
do {
    let rules = LaunchTaskBudgetRules(maxConcurrent: 2, maxPrefetch: 1)
    var s = LaunchTaskBudgetSnapshot()
    expect("fresh snapshot admits background", rules.canAdmit(.background, snapshot: s))
    expect("fresh snapshot admits prefetch", rules.canAdmit(.prefetch, snapshot: s))
    s.activePrefetch = 1
    expect("prefetch quota blocks a second prefetch", !rules.canAdmit(.prefetch, snapshot: s))
    expect("prefetch quota does not block background", rules.canAdmit(.background, snapshot: s))
    s.activeBackground = 1
    expect("total ceiling blocks any third admission", !rules.canAdmit(.foreground, snapshot: s))
    s = LaunchTaskBudgetSnapshot()
    s.activePrefetch = 1
    s.activeBackground = 1
    s.foregroundWork = 1
    expect("foreground interactive work blocks NEW background", !rules.canAdmit(.background, snapshot: s))
    expect("foreground interactive work blocks NEW prefetch", !rules.canAdmit(.prefetch, snapshot: s))
    s = LaunchTaskBudgetSnapshot()
    s.foregroundWork = 1
    expect("foreground interactive work still admits foreground work", rules.canAdmit(.foreground, snapshot: s))
    s = LaunchTaskBudgetSnapshot()
    s.thermalLevel = .serious
    expect("serious thermal pauses new prefetch", !rules.canAdmit(.prefetch, snapshot: s))
    expect("serious thermal still admits background", rules.canAdmit(.background, snapshot: s))
    s.thermalLevel = .critical
    expect("critical thermal pauses new prefetch", !rules.canAdmit(.prefetch, snapshot: s))
    s.thermalLevel = .fair
    expect("fair thermal allows prefetch", rules.canAdmit(.prefetch, snapshot: s))
    s.thermalLevel = .nominal
    expect("nominal thermal allows prefetch", rules.canAdmit(.prefetch, snapshot: s))
    expect("foreground ranks before background and background before prefetch",
           rules.ranksBefore((cls: .foreground, sequence: 9), (cls: .background, sequence: 1))
           && rules.ranksBefore((cls: .background, sequence: 9), (cls: .prefetch, sequence: 1))
           && rules.ranksBefore((cls: .background, sequence: 1), (cls: .background, sequence: 2))
           && rules.ranksBefore((cls: .prefetch, sequence: 1), (cls: .prefetch, sequence: 2)))
}

// 1. Foreground interactive work makes new background/prefetch yield, then
//    finishes when it ends; foreground budget work is still admitted.
do {
    let b = LaunchTaskBudget(rules: LaunchTaskBudgetRules(maxConcurrent: 3, maxPrefetch: 1))
    await b.beginForegroundWork()
    let background = Task { try? await b.run(.background) { await sleepMs(20); return 1 } }
    let prefetch = Task { try? await b.run(.prefetch) { await sleepMs(20); return 2 } }
    for _ in 0..<200 {
        if await b.snapshot().waiting == 2 { break }
        await sleepMs(10)
    }
    var snap = await b.snapshot()
    expect("background and prefetch wait while foreground work is active",
           snap.waiting == 2 && snap.activeBackground == 0 && snap.activePrefetch == 0)
    let foreground = Task { try? await b.run(.foreground) { await sleepMs(20); return 3 } }
    let fgValue = await foreground.value
    expect("foreground budget work is admitted during foreground interactive work", fgValue == 3)
    await b.endForegroundWork()
    let bgValue = await background.value
    let pfValue = await prefetch.value
    await sleepMs(20)
    snap = await b.snapshot()
    expect("yielded background and prefetch complete after foreground work ends",
           bgValue == 1 && pfValue == 2 && snap.activeTotal == 0 && snap.waiting == 0)
}

// 2. Priority order among queued waiters: foreground, then background, then
//    prefetch, FIFO inside one class.
do {
    let b = LaunchTaskBudget(rules: LaunchTaskBudgetRules(maxConcurrent: 1, maxPrefetch: 1))
    let log = OrderLog()
    let holder = Task { try? await b.run(.background) { await sleepMs(3000); return 0 } }
    for _ in 0..<200 {
        if await b.snapshot().activeTotal == 1 { break }
        await sleepMs(10)
    }
    let pf = Task { try? await b.run(.prefetch) { log.append("prefetch"); return 0 } }
    for _ in 0..<200 {
        if await b.snapshot().waiting == 1 { break }
        await sleepMs(10)
    }
    let bg = Task { try? await b.run(.background) { log.append("background"); return 0 } }
    for _ in 0..<200 {
        if await b.snapshot().waiting == 2 { break }
        await sleepMs(10)
    }
    let fg = Task { try? await b.run(.foreground) { log.append("foreground"); return 0 } }
    // Do not assume a loaded CI runner schedules three unstructured Tasks in
    // 20 ms. Poll until all waiters are visible while the holder still owns
    // the only slot; the timeout is only a guard against a real deadlock.
    for _ in 0..<200 {
        if await b.snapshot().waiting == 3 { break }
        await sleepMs(10)
    }
    let snap = await b.snapshot()
    expect("three queued waiters under a one-slot ceiling", snap.waiting == 3 && snap.activeTotal == 1)
    _ = await holder.value
    _ = await fg.value
    _ = await bg.value
    _ = await pf.value
    expect("admission order is foreground → background → prefetch", log.snapshot == ["foreground", "background", "prefetch"])
}

// 3. Thermal serious pauses NEW prefetch only; fair resumes it.
do {
    let b = LaunchTaskBudget(rules: LaunchTaskBudgetRules(maxConcurrent: 2, maxPrefetch: 1))
    await b.setThermalLevel(.serious)
    let prefetch = Task { try? await b.run(.prefetch) { 5 } }
    for _ in 0..<200 {
        if await b.snapshot().waiting == 1 { break }
        await sleepMs(10)
    }
    var snap = await b.snapshot()
    expect("serious thermal keeps new prefetch waiting", snap.waiting == 1 && snap.activePrefetch == 0)
    let background = Task { try? await b.run(.background) { 6 } }
    let bgValue = await background.value
    expect("serious thermal still admits background", bgValue == 6)
    await b.setThermalLevel(.fair)
    let pfValue = await prefetch.value
    await sleepMs(20)
    snap = await b.snapshot()
    expect("cooling to fair resumes prefetch", pfValue == 5 && snap.activeTotal == 0)
}

// 4. Cancellation while waiting returns no slot and run throws CancellationError.
do {
    let b = LaunchTaskBudget(rules: LaunchTaskBudgetRules(maxConcurrent: 1, maxPrefetch: 1))
    let holder = Task { try? await b.run(.foreground) { await sleepMs(3000); return 0 } }
    for _ in 0..<200 {
        if await b.snapshot().activeTotal == 1 { break }
        await sleepMs(10)
    }
    let cancelled = Task { () -> String in
        do {
            _ = try await b.run(.background) { 1 }
            return "ran"
        } catch is CancellationError {
            return "cancelled"
        } catch {
            return "other"
        }
    }
    for _ in 0..<200 {
        if await b.snapshot().waiting == 1 { break }
        await sleepMs(10)
    }
    cancelled.cancel()
    let outcome = await cancelled.value
    await sleepMs(60)
    var snap = await b.snapshot()
    expect("cancelled waiter returns CancellationError with no slot consumed",
           outcome == "cancelled" && snap.waiting == 0 && snap.activeTotal == 1)
    _ = await holder.value
    await sleepMs(20)
    snap = await b.snapshot()
    expect("slot is free after the holder exits", snap.activeTotal == 0)
}

// 5. Throwing operation releases its slot; mixed workload does not deadlock.
do {
    struct Boom: Error {}
    let b = LaunchTaskBudget(rules: LaunchTaskBudgetRules(maxConcurrent: 2, maxPrefetch: 1))
    do {
        _ = try await b.run(.background) { () async throws -> Int in throw Boom() }
        expect("throwing operation rethrows", false)
    } catch is Boom {
        expect("throwing operation rethrows", true)
    } catch {
        expect("throwing operation rethrows", false)
    }
    await sleepMs(20)
    var snap = await b.snapshot()
    expect("throwing operation released its slot", snap.activeTotal == 0)
    let classes: [LaunchTaskClass] = [.prefetch, .background, .foreground, .prefetch, .background, .foreground]
    let results = await withTaskGroup(of: Int?.self) { group -> [Int?] in
        for (i, cls) in classes.enumerated() {
            group.addTask {
                try? await b.run(cls) { await sleepMs(15); return i }
            }
        }
        var out: [Int?] = []
        for await value in group { out.append(value) }
        return out
    }
    await sleepMs(20)
    snap = await b.snapshot()
    expect("all mixed caller classes complete", results.count == classes.count && results.allSatisfy { $0 != nil })
    expect("no slot leaked after mixed workload", snap.activeTotal == 0 && snap.waiting == 0)
}

if fails > 0 { exit(1) }
print("PASS: all executable launch-budget checks")
"""#

do {
    try budgetSource.write(to: budgetURL, atomically: true, encoding: .utf8)
    try harness.write(to: mainURL, atomically: true, encoding: .utf8)
} catch {
    check("write launch-budget harness: \(error)", false)
    exit(1)
}

let compile = Process()
compile.executableURL = URL(fileURLWithPath: "/usr/bin/env")
compile.arguments = ["swiftc", budgetURL.path, mainURL.path, "-o", executableURL.path]
let compilePipe = Pipe()
compile.standardOutput = compilePipe
compile.standardError = compilePipe
do {
    try compile.run()
    compile.waitUntilExit()
    let log = String(decoding: compilePipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    check("shipping LaunchTaskBudget + harness compile", compile.terminationStatus == 0)
    if compile.terminationStatus != 0 { print(log) }
} catch {
    check("launch swiftc: \(error)", false)
    exit(1)
}

if compile.terminationStatus == 0 {
    let run = Process()
    run.executableURL = executableURL
    let pipe = Pipe()
    run.standardOutput = pipe
    run.standardError = pipe
    do {
        try run.run()
        run.waitUntilExit()
        let log = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if run.terminationStatus != 0 || log.contains("RESULT fail") { print(log) }
        check("shipping LaunchTaskBudget executable checks pass",
              run.terminationStatus == 0 && !log.contains("RESULT fail"))
    } catch {
        check("run launch-budget executable: \(error)", false)
    }
}

print("\n\(failures == 0 ? "R192LaunchBudgetTests passed" : "R192LaunchBudgetTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
