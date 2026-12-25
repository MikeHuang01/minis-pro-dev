#!/usr/bin/env swift
// R19.2 E3 scheduler fairness / cancellation / wait-policy executable harness.
//
// Compiles the SHIPPING `Agent/Jobs/HeavyResourceScheduler.swift` as-is
// together with an embedded main.swift, then checks:
//   - background quota (a background backup/restore lease cannot consume the
//     slot reserved for foreground file decode),
//   - foreground preferred over an equally-aged background waiter,
//   - aging promotes an old background waiter past a fresh foreground one,
//   - cancelling a background waiter returns nil and never leaks a slot,
//   - withLease holds the lease only for the operation (other resources stay
//     usable; cancellation releases on the way out),
//   - raising the background limit is honoured and explicit priority still wins.
// Also verifies the production call sites for WebSearch / Backup / Restore
// leases by reading the owner files.
//
// Not a full app compile and not a device test.
// Run: swift R192SchedulerFairnessTests.swift   (needs swiftc; macOS/Linux)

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

let schedulerSource = source("Agent/Jobs/HeavyResourceScheduler.swift")
let webSearchSource = source("Agent/WebSearch/WebSearchService.swift")
let backupExporterSource = source("Agent/Backup/BackupExporter.swift")
let backupImporterSource = source("Agent/Backup/BackupImporter.swift")
let backupDestinationsSource = source("Agent/Backup/BackupDestinations.swift")
let openAISource = source("Providers/OpenAI/OpenAIProvider.swift")
let anthropicAgentSource = source("Providers/Anthropic/AnthropicAgentProvider.swift")
let geminiSource = source("Providers/Gemini/GeminiProvider.swift")
let openAIModelsSource = source("Providers/OpenAI/OpenAIModelsAPI.swift")
let anthropicModelsSource = source("Providers/Anthropic/AnthropicModelsAPI.swift")
let geminiModelsSource = source("Providers/Gemini/GeminiModelsAPI.swift")
let openRouterModelsSource = source("Providers/OpenRouter/OpenRouterModelsAPI.swift")
let antigravityModelsSource = source("Providers/Antigravity/AntigravityModelsAPI.swift")
let copilotModelsSource = source("Providers/Copilot/CopilotModelsAPI.swift")
let modelsDevSource = source("Providers/ModelsDevAPI.swift")
let quotaAdaptersSource = source("Providers/Quota/QuotaAdapters.swift")
let quotaStoreSource = source("Providers/Quota/QuotaStore.swift")
let mcpOAuthControllerSource = source("Agent/Session/MCPOAuthController.swift")
let mcpOAuthDiscoverySource = source("Agent/Session/MCPOAuthDiscovery.swift")
let skillStoreSource = source("Agent/Session/SkillStore.swift")
let soulStoreSource = source("Agent/Session/SoulStore.swift")
let onDemandBashSource = source("Agent/Shell/OnDemandBash.swift")
let priceCatalogSource = source("Agent/Chat/PriceCatalogStore.swift")
let codexOAuthSource = source("Providers/OpenAI/OAuth/CodexOAuthManager.swift")
let claudeOAuthSource = source("Providers/Anthropic/OAuth/ClaudeOAuthManager.swift")
let geminiOAuthSource = source("Providers/Gemini/OAuth/GeminiOAuthManager.swift")
let kimiOAuthSource = source("Providers/Kimi/OAuth/KimiOAuthManager.swift")
let copilotOAuthSource = source("Providers/Copilot/OAuth/CopilotOAuthManager.swift")
let antigravityOAuthSource = source("Providers/Antigravity/OAuth/AntigravityOAuthManager.swift")
let xaiOAuthSource = source("Providers/xAI/OAuth/XAIOAuthManager.swift")
let openRouterOAuthSource = source("Providers/OpenRouter/OAuth/OpenRouterOAuthManager.swift")
let voiceProviderSource = source("Providers/Voice/VoiceProvider.swift")
let voiceVendorsSource = source("Providers/Voice/VoiceProvider+Vendors.swift")
let backupRestoreViewSource = source("Views/Settings/BackupRestoreView.swift")
let marketplaceViewSource = source("Views/ContentView/Sheets/MarketplaceView.swift")
let mirrorSpeedTestSource = source("Views/Rootfs/MirrorSpeedTestView.swift")
let networkFactorySource = source("Agent/Network/NetworkSessionFactory.swift")
let cloudSyncSource = source("Agent/Sync/CloudSyncEngine.swift")
let iCloudTransportSource = source("Agent/Sync/V2/ICloudSharedZoneTransport.swift")
let syncMigrationSource = source("Agent/Sync/V2/MigrationEngine.swift")
let fileGuardCSource = source("../../deps/ish/fs/fake.c")

check("HeavyResourceScheduler.swift readable", !schedulerSource.isEmpty)
check("WebSearchService.swift readable", !webSearchSource.isEmpty)
check("BackupExporter.swift readable", !backupExporterSource.isEmpty)
check("BackupImporter.swift readable", !backupImporterSource.isEmpty)

print("\n[1] E3 wiring — additional heavy consumers use the shared scheduler")
let webSearchPerformWrapped = webSearchSource.contains("HeavyResourceScheduler.shared.withLease(.network) {")
    && webSearchSource.contains("private static func perform(_ request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {")
check("WebSearch HTTP exchange holds a network lease", webSearchPerformWrapped)
let exportWrapped = backupExporterSource.contains("HeavyResourceScheduler.shared.withLease(.fileDecode, background: true) {")
let importWrapped = backupImporterSource.contains("HeavyResourceScheduler.shared.withLease(.fileDecode, background: true) {")
check("Backup export and restore hold background fileDecode leases", exportWrapped && importWrapped)
let providersWrapped = openAISource.contains("HeavyResourceScheduler.shared.withLease(.network)")
    && anthropicAgentSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
    && geminiSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
check("existing provider network leases are still present", providersWrapped)
let modelAPIsWrapped = openAIModelsSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
    && openAIModelsSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 2
    && anthropicModelsSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
    && geminiModelsSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
    && openRouterModelsSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
    && antigravityModelsSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
    && copilotModelsSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
check("provider model-list discovery HTTP exchanges hold the network lease", modelAPIsWrapped)
check("models.dev refresh and quota transport HTTP exchanges hold the network lease",
      modelsDevSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && quotaAdaptersSource.contains("HeavyResourceScheduler.shared.withLease(.network)"))

print("\n[1b] R19.5 E3 — remaining network / backup / decode exchanges use leases")
check("OpenAI passthrough, image generation/edit and image download hold network leases",
      openAISource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 7
      && openAISource.contains("let session = sharedSession(tag: networkTag)")
      && openAISource.contains("try await session.compat14Data(from: url)"))
check("OAuth token/discovery exchanges for every provider hold network leases",
      codexOAuthSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && geminiOAuthSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 6
      && kimiOAuthSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 2
      && copilotOAuthSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 3
      && antigravityOAuthSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 5
      && xaiOAuthSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 2
      && openRouterOAuthSource.contains("HeavyResourceScheduler.shared.withLease(.network)"))
check("Claude OAuth refresh avoids a nested lease inside the leased Anthropic exchange and leases the quota path",
      claudeOAuthSource.contains("Deliberately NOT wrapped in a second `.network` lease")
      && !claudeOAuthSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && quotaStoreSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && quotaStoreSource.contains("ClaudeOAuthManager.shared.validAccessToken(instanceId: instanceId)"))
check("MCP OAuth, skill GitHub fetches, Soul, price catalog and shell HEAD are leased",
      mcpOAuthControllerSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && mcpOAuthDiscoverySource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 3
      && skillStoreSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network)").count - 1 >= 3
      && soulStoreSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && priceCatalogSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && onDemandBashSource.contains("HeavyResourceScheduler.shared.withLease(.network)"))
check("voice request / stream-open exchanges hold the network lease",
      voiceProviderSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && voiceVendorsSource.contains("HeavyResourceScheduler.shared.withLease(.network)"))
check("marketplace discovery and mirror probes use leased routed sessions",
      marketplaceViewSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && marketplaceViewSource.contains("NetworkSessionFactory.plain().compat14Data(for: request)")
      && !marketplaceViewSource.contains("URLSession.shared.compat14Data")
      && mirrorSpeedTestSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && !mirrorSpeedTestSource.contains("URLSession.shared.compat14Data"))
check("backup upload/download/mounted-folder copy hold background network / fileDecode leases",
      backupExporterSource.contains("withLease(.fileDecode, background: true)")
      && backupImporterSource.contains("withLease(.fileDecode, background: true)")
      && backupDestinationsSource.contains("withLease(.fileDecode, background: true)")
      && backupDestinationsSource.contains("withLeaseOffloading(.network, background: true)")
      && backupDestinationsSource.contains("RcloneTransfer.upload(")
      && backupRestoreViewSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && backupRestoreViewSource.contains("RcloneTransfer.download("))
check("NetworkSessionFactory documents the outer-lease obligation",
      networkFactorySource.contains("[R19.5 E3]") && networkFactorySource.contains("must be issued inside"))
print("\n[1c] R19.6 — CloudKit app-initiated network work and FileGuard alias lock contract")
check("legacy CKSyncEngine fetch/send and destructive direct database calls use background network leases",
      cloudSyncSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network, background: true)").count - 1 >= 4
      && cloudSyncSource.contains("try await engine.fetchChanges()")
      && cloudSyncSource.contains("try await engine.sendChanges()")
      && cloudSyncSource.contains("try await db.allRecordZones()")
      && cloudSyncSource.contains("try await db.deleteRecordZone(withID: zone.zoneID)"))
check("v2 CloudKit engine, periodic queries, force-pull, and zone create use per-call leases",
      iCloudTransportSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network, background: true)").count - 1 >= 8
      && iCloudTransportSource.contains("try await db.records(continuingMatchFrom: cursor")
      && iCloudTransportSource.contains("try await engine.fetchChanges()")
      && iCloudTransportSource.contains("try await engine.sendChanges()")
      && iCloudTransportSource.contains("CKSyncEngine's own later/background scheduling is system-owned"))
check("migration CloudKit query/page/zone list/delete calls use background network leases",
      syncMigrationSource.components(separatedBy: "HeavyResourceScheduler.shared.withLease(.network, background: true)").count - 1 >= 6
      && syncMigrationSource.contains("db.records(continuingMatchFrom: cur")
      && syncMigrationSource.contains("privateCloudDatabase.deleteRecordZone(withID: zoneID)"))
check("FileGuard builds aliases off-lock, generation-checks swap, and guards reverse-hook re-entry",
      fileGuardCSource.contains("fakefs_guard_rebuild_aliases(void)")
      && fileGuardCSource.contains("generation == g_guard_roots_generation")
      && fileGuardCSource.contains("g_guard_alias_rebuild_lock")
      && fileGuardCSource.contains("!g_guard_alias_rebuild_active")
      && fileGuardCSource.contains("static bool fakefs_guard_alias_add(struct fakefs_guard_alias **aliases")
      && fileGuardCSource.contains("fakefs_guard_alias_add(&aliases, &alias_count"))

print("\n[2] Shipping scheduler compiles and passes executable checks")
let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r192-scheduler-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let schedulerURL = temporary.appendingPathComponent("HeavyResourceScheduler.swift")
let mainURL = temporary.appendingPathComponent("main.swift")
let executableURL = temporary.appendingPathComponent("r192-scheduler")

let harness = #"""
import Foundation

var fails = 0
func expect(_ label: String, _ condition: Bool) {
    print(condition ? "RESULT pass \(label)" : "RESULT fail \(label)")
    if !condition { fails += 1 }
}
func sleepMs(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }

// 1. Background quota reserves a slot for foreground fileDecode.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(2, for: .fileDecode)
    let bg1 = await s.acquire(.fileDecode, background: true)
    expect("first background lease granted", bg1 != nil)
    let bg2 = Task { await s.acquire(.fileDecode, background: true) }
    await sleepMs(40)
    var snap = await s.snapshot()
    expect("second background waits while the background quota (1) is full",
           snap.active[.fileDecode] == 1 && snap.waiting[.fileDecode] == 1 && snap.backgroundActive[.fileDecode] == 1)
    let fg = Task { await s.acquire(.fileDecode) }
    await sleepMs(40)
    snap = await s.snapshot()
    let fgLease = await fg.value
    expect("foreground gets the reserved slot while background is saturated",
           fgLease != nil && snap.active[.fileDecode] == 2)
    await s.release(fgLease)
    await sleepMs(30)
    snap = await s.snapshot()
    expect("releasing the foreground slot does not hand it to queued background",
           snap.active[.fileDecode] == 1 && snap.waiting[.fileDecode] == 1)
    await s.release(bg1)
    let bg2Lease = await bg2.value
    expect("releasing the background holder grants the waiting background", bg2Lease != nil)
    await s.release(bg2Lease)
    snap = await s.snapshot()
    expect("idle again", snap.active[.fileDecode] == nil && snap.backgroundActive[.fileDecode] == nil)
}

// 2. Foreground is preferred over an equally-aged background waiter.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .network)
    let holder = await s.acquire(.network)
    let bg = Task { await s.acquire(.network, background: true) }
    await sleepMs(40)
    let fg = Task { await s.acquire(.network) }
    await sleepMs(40)
    await s.release(holder)
    await sleepMs(50)
    let snap = await s.snapshot()
    expect("foreground wins the released single slot ahead of an earlier background waiter",
           snap.active[.network] == 1 && snap.backgroundActive[.network] == nil && snap.waiting[.network] == 1)
    let first = await fg.value
    await s.release(first)
    let second = await bg.value
    await s.release(second)
    let done = await s.snapshot()
    expect("background still gets the slot afterwards", second != nil && done.active[.network] == nil)
}

// 3. Aging promotes an old background waiter past a fresh foreground one.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .network)
    let holder = await s.acquire(.network)
    let bg = Task { await s.acquire(.network, background: true) }
    await sleepMs(40)
    await sleepMs(5_200)
    let fg = Task { await s.acquire(.network) }
    await sleepMs(40)
    await s.release(holder)
    await sleepMs(50)
    let snap = await s.snapshot()
    let firstWasBackground = snap.backgroundActive[.network] == 1
    expect("aged background waiter overtakes a fresh foreground waiter", firstWasBackground)
    let bgLease = await bg.value
    await s.release(bgLease)
    let fgLease = await fg.value
    await s.release(fgLease)
    let done = await s.snapshot()
    expect("both waiters finish after promotion",
           fgLease != nil && bgLease != nil && done.active[.network] == nil)
}

// 4. Cancelling a queued background waiter consumes no slot and wakes nobody wrongly.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .fileDecode)
    let holder = await s.acquire(.fileDecode)
    let bg = Task { await s.acquire(.fileDecode, background: true) }
    await sleepMs(40)
    bg.cancel()
    let cancelled = await bg.value
    await sleepMs(40)
    var snap = await s.snapshot()
    expect("cancelled background waiter returns nil and leaves the queue",
           cancelled == nil && snap.waiting[.fileDecode] == nil && snap.active[.fileDecode] == 1)
    await s.release(holder)
    snap = await s.snapshot()
    expect("no ghost background active count", snap.active[.fileDecode] == nil && snap.backgroundActive[.fileDecode] == nil)
}

// 5. withLease holds only for the operation; other resources stay usable and
//    cancellation releases on exit.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(2, for: .fileDecode)
    await s.setLimit(1, for: .network)
    let started = Task {
        try? await s.withLease(.fileDecode, background: true) {
            await sleepMs(220)
            return 7
        }
    }
    await sleepMs(40)
    var snap = await s.snapshot()
    expect("background withLease occupies one fileDecode slot while operating", snap.active[.fileDecode] == 1)
    let foregroundOtherResource = await s.acquire(.network)
    expect("an in-flight fileDecode operation does not hold the network resource", foregroundOtherResource != nil)
    await s.release(foregroundOtherResource)
    let foregroundSameResource = Task { await s.acquire(.fileDecode) }
    await sleepMs(30)
    snap = await s.snapshot()
    expect("foreground can decode while the background backup lease is held",
           snap.active[.fileDecode] == 2 && snap.backgroundActive[.fileDecode] == 1)
    let fgLease = await foregroundSameResource.value
    await s.release(fgLease)
    _ = await started.value
    await sleepMs(30)
    snap = await s.snapshot()
    expect("lease released after the operation returns", snap.active[.fileDecode] == nil)

    let cancelled = Task {
        try? await s.withLease(.fileDecode) {
            await sleepMs(300)
            return 1
        }
    }
    await sleepMs(40)
    cancelled.cancel()
    _ = await cancelled.value
    await sleepMs(30)
    snap = await s.snapshot()
    expect("cancelling withLease releases the slot when its operation exits", snap.active[.fileDecode] == nil)
}

// 6. Explicit priority still wins over the foreground bonus, and raising the
//    background quota allows concurrent background leases.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(2, for: .fileDecode)
    await s.setBackgroundLimit(2, for: .fileDecode)
    let a = await s.acquire(.fileDecode, background: true)
    let b = await s.acquire(.fileDecode, background: true)
    expect("raised background quota permits two concurrent background leases", a != nil && b != nil)
    await s.release(a); await s.release(b)
    await s.setLimit(1, for: .network)
    let holder = await s.acquire(.network)
    let low = Task { await s.acquire(.network, priority: 0) }
    await sleepMs(40)
    let high = Task { await s.acquire(.network, priority: 50) }
    await sleepMs(40)
    await s.release(holder)
    let first = await high.value
    expect("higher explicit priority wins the slot", first != nil)
    await s.release(first)
    let second = await low.value
    await s.release(second)
}

// 7. No deadlock: mixed background/foreground callers all finish.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(3, for: .network)
    await s.setLimit(2, for: .fileDecode)
    let results = await withTaskGroup(of: Bool.self) { group -> [Bool] in
        for i in 0..<10 {
            group.addTask {
                let resource: HeavyResourceScheduler.Resource = i % 2 == 0 ? .network : .fileDecode
                let value: Int? = try? await s.withLease(resource, background: i % 3 == 0) {
                    await sleepMs(15)
                    return i
                }
                return value == i
            }
        }
        var out: [Bool] = []
        for await ok in group { out.append(ok) }
        return out
    }
    let snap = await s.snapshot()
    expect("all mixed callers complete under quota", results.count == 10 && results.allSatisfy { $0 })
    expect("no resource leaked after the mixed workload", snap.active.isEmpty && snap.waiting.isEmpty)
}

if fails > 0 { exit(1) }
print("PASS: \(fails == 0 ? "all executable scheduler checks" : "failed")")
"""#

do {
    try schedulerSource.write(to: schedulerURL, atomically: true, encoding: .utf8)
    try harness.write(to: mainURL, atomically: true, encoding: .utf8)
} catch {
    check("write scheduler harness: \(error)", false)
    exit(1)
}

func run(_ executable: String, _ arguments: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

// `/usr/bin/env swiftc` is not a real path on all CI images; invoke env via PATH lookup.
let compile = Process()
compile.executableURL = URL(fileURLWithPath: "/usr/bin/env")
compile.arguments = ["swiftc", schedulerURL.path, mainURL.path, "-o", executableURL.path]
let compilePipe = Pipe()
compile.standardOutput = compilePipe
compile.standardError = compilePipe
do {
    try compile.run()
    compile.waitUntilExit()
    let compileLog = String(decoding: compilePipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    check("shipping scheduler + harness compile", compile.terminationStatus == 0)
    if compile.terminationStatus != 0 { print(compileLog) }
} catch {
    check("launch swiftc: \(error)", false)
    exit(1)
}

if compile.terminationStatus == 0 {
    let (status, log) = run(executableURL.path, [])
    if status != 0 || log.contains("RESULT fail") { print(log) }
    check("shipping scheduler executable checks pass", status == 0 && !log.contains("RESULT fail"))
}

print("\n\(failures == 0 ? "R192SchedulerFairnessTests passed" : "R192SchedulerFairnessTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
