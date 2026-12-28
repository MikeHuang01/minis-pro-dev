#!/usr/bin/env swift
// R19.4/R19.5 debt-guard executable harness (N2 usage ledger / Widget / Soul).
//
// Compiles the SHIPPING pure `UsageLedgerPolicy` block extracted verbatim from
// `Agent/Usage/UsageLedgerStore.swift`, and the SHIPPING Foundation-only
// `Shared/WidgetSnapshot.swift`, each with a small child main, then executes:
//   - placeholder rows (unknown usage flagged `hasUsageSample == false`) that a
//     real sample/terminal write upgrades without faking a measured zero,
//   - first terminal outcome/finishedAt preserved, late snapshots never
//     downgrade, per-model token buckets split by snapshot delta without
//     double-counting, legacy JSON migrated, new fields round-trip,
//   - parent-session deletion pruning children/grandchildren by fixed point,
//   - Widget snapshot round-trip/redaction keeping running/unread/unfinished.
// Static checks pin the wiring in UsageLedgerStore, WidgetSnapshotWriter,
// AgentJobRegistry, ChatsWidget and ShareContactDonationCenter plus existing
// widget l10n keys.
//
// Foundation-only, standalone; no UIKit, network, or billable request.
// Run: swift R194DebtGuardTests.swift   (needs swift in PATH, macOS/Linux)

import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  PASS \(label)" : "  FAIL \(label)")
    if !condition { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func source(_ relative: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

func slice(_ text: String, from start: String, to end: String) -> String? {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound ..< text.endIndex) else { return nil }
    return String(text[a.lowerBound..<b.lowerBound])
}

func runSwiftHarness(_ label: String, _ body: String) {
    let temporary = FileManager.default.temporaryDirectory
        .appendingPathComponent("r194-\(label)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let mainURL = temporary.appendingPathComponent("main.swift")
    do {
        try body.write(to: mainURL, atomically: true, encoding: .utf8)
    } catch {
        check("\(label): write extracted harness (\(error))", false)
        return
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["swift", mainURL.path]
    do {
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            print("  [\(label)] swift child exited \(process.terminationStatus)")
        }
        check("\(label) shipping source compiles and executable checks pass",
              process.terminationStatus == 0)
    } catch {
        check("\(label): launch swift child harness (\(error))", false)
    }
}

let ledgerSource = source("Agent/Usage/UsageLedgerStore.swift")
let jobRegistrySource = source("Agent/Jobs/AgentJobRegistry.swift")
let contextUsageSource = source("Agent/Chat/AIChatViewModel+ContextUsage.swift")
let writerSource = source("Agent/WidgetSnapshotWriter.swift")
let snapshotSource = source("Shared/WidgetSnapshot.swift")
let widgetViewSource = source("AgentWidget/ChatsWidget.swift")
let soulSource = source("Agent/Session/ShareContactDonationCenter.swift")
let deletionSource = source("Agent/Chat/ChatStore+SessionDeletion.swift")
let catalogSource = source("Localizable.xcstrings")

print("\n[1] N2 wiring — start/placeholder hook, parent cleanup, multi-model ids")
check("scoped sources readable",
      !ledgerSource.isEmpty && !jobRegistrySource.isEmpty && !contextUsageSource.isEmpty && !writerSource.isEmpty
      && !snapshotSource.isEmpty && !widgetViewSource.isEmpty && !soulSource.isEmpty
      && !deletionSource.isEmpty && !catalogSource.isEmpty)
let observesFinish = ledgerSource.contains("forName: .agentJobDidFinish")
let observesUpdate = ledgerSource.contains("forName: .sessionDidUpdate")
let observesLoopEnd = ledgerSource.contains("forName: .sessionAgentLoopDidEnd")
let observesStarts = ledgerSource.contains("tracker.$activeSessions")
    && ledgerSource.contains("tracker.$delegatingSessions")
let seedsLiveJobs = ledgerSource.contains("private func captureLiveJobs()")
    && ledgerSource.contains("self?.captureLiveJobs()")
let readsLiveChild = ledgerSource.contains("ViewModelCache.shared.get(for: runId)")
let aggregatesChild = ledgerSource.contains("child.sessionTokenStats")
check("ledger still observes finish/update and now loop-end/run-start activity",
      observesFinish && observesUpdate && observesLoopEnd && observesStarts && seedsLiveJobs)
check("ledger reads the resident child VM and its aggregate stats",
      readsLiveChild && aggregatesChild)
check("R19.2 source contract strings retained for R192UsageLedgerTests",
      observesUpdate && readsLiveChild && aggregatesChild
      && contextUsageSource.contains("UsageLedgerStore.shared.totals(forParent: sid,"))
let placeholderHonest = ledgerSource.contains("hasUsageSample: hasSample")
    && ledgerSource.contains("var hasUsageSample: Bool = true")
    && ledgerSource.contains("input = 0, output = 0, cacheRead = 0, cacheWrite = 0")
    && ledgerSource.contains("var hasSample = false")
check("missing VM/usage writes a placeholder flagged not-sampled, never faked 0",
      placeholderHonest)
let explicitRegistryHooks = jobRegistrySource.contains("UsageLedgerStore.shared.recordRunStart(job)")
    && jobRegistrySource.contains("UsageLedgerStore.shared.recordRunFinish(job)")
    && ledgerSource.contains("func recordRunStart(_ job: AgentJob, flushNow: Bool = true)")
    && ledgerSource.contains("func recordRunFinish(_ job: AgentJob)")
    && ledgerSource.contains("if entry.isTerminal || flushNow")
check("markRunning/recordFire/finish call explicit ledger hooks; start flushes now",
      explicitRegistryHooks
      && jobRegistrySource.contains("func markRunning(_ jobId: String, sessionId: String?) {")
      && jobRegistrySource.contains("func recordFire(_ jobId: String, sessionId: String?, ok: Bool) {"))
let cleansParent = ledgerSource.contains("func removeSession(sessionId: String)")
    && ledgerSource.contains("UsageLedgerPolicy.removeSession(sessionId, from: &records)")
    && ledgerSource.contains("static func removeSession(_ sessionId: String, from entries: inout [UsageLedgerEntry])")
    && deletionSource.contains("UsageLedgerStore.shared.removeSession(sessionId: id)")
    && ledgerSource.contains("removedRunIds.formUnion(removed)")
    && ledgerSource.contains("if removedRunIds.contains(runId) { return }")
check("UsageLedgerStore exposes removeSession(sessionId:) and ChatStore's delete funnel calls it",
      cleansParent)
let perModelSchema = ledgerSource.contains("struct UsageLedgerModelBucket: Codable, Equatable, Sendable")
    && ledgerSource.contains("var modelBuckets: [UsageLedgerModelBucket] = []")
    && ledgerSource.contains("let delta = deltaTotals(targetAggregate, oldAggregate)")
    && ledgerSource.contains("UsageLedgerModelBucket(model: observedModel, totals: delta)")
    && ledgerSource.contains("buckets.compactMap(\\.model)")
check("true per-model buckets split snapshot deltas and union model ids", perModelSchema)
check("ledger keeps the first terminal outcome and only upgrades sample flag",
      ledgerSource.contains("merged.hasUsageSample = old.hasUsageSample || incoming.hasUsageSample")
      && ledgerSource.contains("if old.isTerminal { merged.status = old.status }"))

print("\n[2] Widget wiring — real states, privacy, off-main serialized disk writes")
let readsLiveStates = writerSource.contains("let activeIds = tracker.activeSessions")
    && writerSource.contains("let delegatingIds = tracker.delegatingSessions")
    && writerSource.contains("let unreadIds = badgeStore.unreadSessionIds")
    && writerSource.contains("queue.contains(.paused)")
check("writer reads real active/delegating, unread and paused state", readsLiveStates)
let writesRealFields = writerSource.contains("running: isRunning(session)")
    && writerSource.contains("unread: unreadIds.contains(session.id)")
    && writerSource.contains("WidgetUnfinished(id: session.id")
    && writerSource.contains("reason: WidgetUnfinished.reasonPaused")
    && writerSource.contains("unfinished: unfinished")
check("recent rows carry running/unread and unfinished list is populated", writesRealFields)
let privacyKept = writerSource.contains("let preview = hideContent")
    && writerSource.contains("? \"\"")
    && writerSource.contains("WidgetSnapshot(hideContent: hideContent, recent: Array(recent), unfinished: unfinished, usageToday: usageToday)")
    && writerSource.contains("WidgetUsageTotal(dayStart: Calendar.current.startOfDay(for: query.now), tokens: total)")
    && writerSource.contains("WidgetSnapshotStore.redactedSnapshot(at: url)")
    && !writerSource.contains("scrubExistingSnapshot")
    && !writerSource.contains("unfinished=0")
check("hideContent redacts preview before encoding; scrub and truthful log kept", privacyKept)
let coordinatorBody = slice(writerSource, from: "final class WidgetSnapshotCoordinator",
                            to: "private enum WidgetSnapshotCommitResult") ?? ""
let diskWriterBody = slice(writerSource, from: "private actor WidgetSnapshotDiskWriter",
                           to: "private func widgetCategoryIcon") ?? ""
let gateBody = slice(writerSource, from: "private final class WidgetSnapshotWriteGate",
                     to: "private actor WidgetSnapshotDiskWriter") ?? ""
let offMainSerial = !coordinatorBody.isEmpty && !diskWriterBody.isEmpty && !gateBody.isEmpty
    && coordinatorBody.contains("await WidgetSnapshotDiskWriter.shared.publish(")
    && coordinatorBody.contains("await WidgetSnapshotDiskWriter.shared.scrub(")
    && !coordinatorBody.contains("scrubExistingSnapshot")
    && !coordinatorBody.contains("JSONEncoder().encode")
    && !coordinatorBody.contains("data.write(")
    && !coordinatorBody.contains("WidgetCenter.shared.reloadTimelines")
    && diskWriterBody.contains("JSONEncoder().encode(snapshot)")
    && diskWriterBody.contains("WidgetSnapshotStore.redactedSnapshot(at: url)")
    && diskWriterBody.contains("gate.commitScrub(data: data")
    && diskWriterBody.contains("gate.commit(data: data")
    && diskWriterBody.contains("WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.chatsWidgetKind)")
    && gateBody.contains("data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])")
check("encode/atomic write/reload run on background actor; main only gathers/scrubs", offMainSerial)
let serializedDedupe = gateBody.contains("guard self.generation == generation else { return .stale }")
    && gateBody.contains("cachedSnapshot.hasSamePublishedContent(as: snapshot)")
    && gateBody.contains("existingData == cachedData")
    && gateBody.contains("func commitScrub(")
    && gateBody.contains("func removeUnreadableSnapshot(")
    && gateBody.contains("lastPublishedSnapshot = snapshot")
    && coordinatorBody.contains("let generation = writeGate.advance()")
    && coordinatorBody.contains("SessionBadgeStore.shared.$badgeStates")
    && coordinatorBody.contains("SessionActivityTracker.shared.$busySessions")
check("generation gate guards commit/privacy scrub and dedupes existing snapshots", serializedDedupe)
let viewShowsStates = widgetViewSource.contains("snapshot.unfinished")
    && widgetViewSource.contains("unfinishedIds.contains(chat.id)")
    && widgetViewSource.contains("visibleRunningCount")
    && widgetViewSource.contains("visibleUnreadCount")
    && widgetViewSource.contains("chat.running")
    && widgetViewSource.contains("chat.unread")
    && widgetViewSource.contains("if !chat.preview.isEmpty")
check("ChatsWidget renders running/unfinished markers and unread dots/counts",
      viewShowsStates)
let modelContract = snapshotSource.contains("struct WidgetSnapshot: Codable, Equatable, Sendable")
    && snapshotSource.contains("struct WidgetChat: Codable, Equatable, Identifiable, Sendable")
    && snapshotSource.contains("struct WidgetUnfinished: Codable, Equatable, Identifiable, Sendable")
    && snapshotSource.contains("static let reasonPaused = \"paused\"")
    && snapshotSource.contains("func hasSamePublishedContent(as other: WidgetSnapshot) -> Bool")
    && snapshotSource.contains("unfinished: unfinished")
check("snapshot value types stay Equatable/Sendable and redact previews only", modelContract)

print("\n[3] Soul — opaque hash ledger, exact owned identifiers only")
let tracksIdentifier = soulSource.contains("interaction.identifier = donation.identifier")
    && soulSource.contains("ShareContactDonationPolicy.identityHash(signature: signature)")
    && soulSource.contains("identifier(forIdentityHash hash: String)")
    && soulSource.contains("saveLedgerLocked(migrated, defaults: defaults)")
    && soulSource.contains("ShareContactDonationPolicy.legacySignatureKey")
    && soulSource.contains("ShareContactDonationPolicy.legacyIdentifiersKey")
check("each donation uses a stable hashed identifier and migrates legacy bookkeeping", tracksIdentifier)
if let setRange = soulSource.range(of: "Self.persistPlan(enabled: enabled"),
   let donateRange = soulSource.range(of: "interaction.donate {") {
    check("ledger is persisted before donate hand-off", setRange.lowerBound < donateRange.lowerBound)
} else {
    check("ledger is persisted before donate hand-off", false)
}
let usesScopedDelete = soulSource.contains("INInteraction.delete(with: owned)")
    && !soulSource.contains("INInteraction.delete(withIdentifiers:")
    && soulSource.contains("ShareContactDonationPolicy.ownedIdentifiers(identifiers)")
let applyBody = slice(soulSource, from: "private func applyPlan(",
                      to: "@MainActor\n    private func heroImage") ?? ""
check("tracked donations are deleted by exact owned identifiers only",
      usesScopedDelete
      && applyBody.contains("Self.delete(identifiers: plan.deleteIdentifiers")
      && applyBody.contains("ShareContactDonationPolicy.donationFailed("))
check("Soul never calls a blanket delete; legacy untracked install only has a revocable hash record",
      !soulSource.contains("deleteAll")
      && soulSource.contains("guard isOwnedIdentifier(id), seen.insert(id).inserted")
      && soulSource.contains("static func migrate(records: [Record], legacySignature: String?")
      && soulSource.contains("defaults.removeObject(forKey: ShareContactDonationPolicy.legacySignatureKey)")
      && !soulSource.contains("INInteraction.deleteAll"))
let soulVisualsPreserved = soulSource.contains("SoulIconImage.decode(icon)")
    && soulSource.contains("image.pngData()")
    && soulSource.contains("INImage(imageData: data)")
    && soulSource.contains("UIGraphicsImageRenderer")
    && soulSource.contains("INPerson(")
    && soulSource.contains("INSendMessageIntent(")
    && soulSource.contains("metadata.icon.prefix(48)")
check("avatar PNG/emoji rendering, person/intent and signature logic unchanged",
      soulVisualsPreserved)

print("\n[4] Dynamic widget labels reuse existing localized catalog keys")
let widgetKeys = ["Chats", "New Chat", "No conversations yet",
                  "Running", "Unfinished", "Interrupted", "New"]
if let data = catalogSource.data(using: .utf8),
   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let strings = root["strings"] as? [String: Any] {
    for key in widgetKeys {
        let entry = strings[key] as? [String: Any]
        let locs = entry?["localizations"] as? [String: Any]
        let zh = ((locs?["zh-Hans"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        // English is the source language: its `en` value may be omitted in the
        // catalog, so the localized zh-Hans value is the meaningful check.
        check("catalog key '\(key)' has zh-Hans", zh?.isEmpty == false)
    }
    check("widget view only uses literals backed by the catalog above",
          ["\"Running\"", "\"Unfinished\"", "\"Interrupted\"", "\"New\"", "\"Chats\"", "\"New Chat\"", "\"No conversations yet\""]
            .allSatisfy { widgetViewSource.contains($0) })
} else {
    check("Localizable.xcstrings parsed as JSON", false)
}

print("\n[5] Shipping UsageLedgerPolicy + entry execute")
guard let policySource = slice(ledgerSource, from: "struct UsageLedgerTotals", to: "// END UsageLedgerPolicy") else {
    check("could not extract UsageLedgerPolicy from shipping source", false)
    exit(1)
}

let usageChild = #"""
import Foundation

var checks = 0
var failed = 0
func verify(_ condition: Bool, _ label: String) {
    if condition { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}
let t0 = Date(timeIntervalSince1970: 1_000_000)
func entry(_ run: String, parent: String? = "P", job: String = "job", model: String? = "model-x",
           input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0,
           status: String = "running", updated: Date = t0, finished: Date? = nil,
           modelIds: [String] = [], hasSample: Bool = true,
           buckets: [UsageLedgerModelBucket] = []) -> UsageLedgerEntry {
    UsageLedgerEntry(parentSessionId: parent, runSessionId: run, jobId: job, model: model,
                     inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead,
                     cacheWriteTokens: cacheWrite, updatedAt: updated, finishedAt: finished,
                     status: status, modelIds: modelIds, hasUsageSample: hasSample,
                     modelBuckets: buckets)
}

// A. Placeholder at run start: unknown usage is flagged, not a measured zero.
do {
    var rows: [UsageLedgerEntry] = []
    UsageLedgerPolicy.upsert(entry("run-ph", model: "model-a", status: "running", hasSample: false), into: &rows)
    verify(rows.count == 1, "placeholder creates one row without any message snapshot")
    verify(rows[0].status == "running" && rows[0].hasUsageSample == false, "placeholder is running and marked not sampled")
    verify(rows[0].totals.isEmpty && rows[0].allModelIds == ["model-a"], "placeholder records no fabricated tokens, keeps model")
    verify(UsageLedgerPolicy.totals(forParent: "P", in: rows).isEmpty, "unknown placeholder adds nothing to parent totals")

    let runningSample = t0.addingTimeInterval(1)
    UsageLedgerPolicy.upsert(entry("run-ph", model: "model-a", input: 100, output: 20,
                                   status: "running", updated: runningSample), into: &rows)
    verify(rows[0].hasUsageSample && rows[0].inputTokens == 100 && rows[0].outputTokens == 20,
           "first real running sample upgrades placeholder counters and flag")

    let doneAt = t0.addingTimeInterval(5)
    UsageLedgerPolicy.upsert(entry("run-ph", model: "model-b", input: 180, output: 30, cacheRead: 12,
                                   status: "done", updated: doneAt, finished: doneAt), into: &rows)
    verify(rows[0].status == "done" && rows[0].finishedAt == doneAt, "terminal write completes the placeholder row")
    verify(UsageLedgerPolicy.totals(forParent: "P", in: rows).input == 180
           && UsageLedgerPolicy.totals(forParent: "P", in: rows).output == 30,
           "terminal sample is counted exactly once")

    let lateAt = t0.addingTimeInterval(6)
    UsageLedgerPolicy.upsert(entry("run-ph", model: "model-c", input: 150, output: 45,
                                   status: "running", updated: lateAt, hasSample: false), into: &rows)
    verify(rows[0].status == "done" && rows[0].finishedAt == doneAt, "late running/placeholder cannot downgrade terminal outcome or time")
    verify(rows[0].inputTokens == 180 && rows[0].outputTokens == 30,
           "unsampled placeholder cannot inject tokens into the aggregate")
    verify(rows[0].hasUsageSample, "late unsampled placeholder never clears an observed sample flag")
    verify(rows[0].totals(forModel: "model-a").input == 100
           && rows[0].totals(forModel: "model-a").output == 20
           && rows[0].totals(forModel: "model-b").input == 80
           && rows[0].totals(forModel: "model-b").output == 10
           && rows[0].totals(forModel: "model-b").cacheRead == 12,
           "snapshot deltas split per model: A keeps 100/20, B gets 80/10/12")
    verify(UsageLedgerPolicy.sumBuckets(rows[0].modelBuckets) == rows[0].totals,
           "per-model buckets always sum to the run aggregate")
    verify(UsageLedgerPolicy.totals(forParent: "P", in: rows).input == 180
           && UsageLedgerPolicy.totals(forParent: "P", in: rows).output == 30
           && UsageLedgerPolicy.totals(forParent: "P", in: rows).cacheRead == 12,
           "parent totals equal the aggregate once, never the sum of snapshots")

    let resumedAt = lateAt.addingTimeInterval(1)
    UsageLedgerPolicy.upsert(entry("run-ph", model: "model-c", input: 200, output: 45, cacheRead: 12,
                                   status: "running", updated: resumedAt), into: &rows)
    verify(rows[0].status == "done" && rows[0].finishedAt == doneAt,
           "late real snapshot still cannot downgrade terminal status/time")
    verify(rows[0].totals(forModel: "model-a").input == 100
           && rows[0].totals(forModel: "model-b").input == 80
           && rows[0].totals(forModel: "model-c") == UsageLedgerTotals(input: 20, output: 15),
           "later model-C delta adds only the new 20 input / 15 output")
    verify(rows[0].totals == UsageLedgerTotals(input: 200, output: 45, cacheRead: 12)
           && UsageLedgerPolicy.sumBuckets(rows[0].modelBuckets) == rows[0].totals,
           "cross-model aggregate is 200/45/12 with no double count")
    verify(rows[0].allModelIds == ["model-a", "model-b", "model-c"], "cross-model run keeps every observed model id once")
    verify(rows[0].model == "model-c", "existing latest-primary model field kept for older readers")
    verify(UsageLedgerPolicy.totals(forParent: "P", in: rows).input == 200
           && UsageLedgerPolicy.totals(forParent: "P", in: rows).output == 45,
           "parent totals track the final aggregate, not each model snapshot cumulatively")
}

// B. Terminal without any snapshot still leaves one row; first outcome wins.
do {
    var rows: [UsageLedgerEntry] = []
    let failAt = t0.addingTimeInterval(3)
    UsageLedgerPolicy.upsert(entry("run-never", model: "model-z", status: "running", hasSample: false), into: &rows)
    UsageLedgerPolicy.upsert(entry("run-never", model: "model-z", status: "failed", updated: failAt,
                                   finished: failAt, hasSample: false), into: &rows)
    verify(rows.count == 1 && rows[0].status == "failed" && rows[0].finishedAt == failAt,
           "terminal closes a never-sampled run with its outcome and end time")
    verify(!rows[0].hasUsageSample && rows[0].totals.isEmpty,
           "terminal row with no sample still admits usage is unknown")
    let laterAt = failAt.addingTimeInterval(10)
    UsageLedgerPolicy.upsert(entry("run-never", model: "model-z", input: 50, output: 5,
                                   status: "running", updated: laterAt), into: &rows)
    verify(rows[0].status == "failed" && rows[0].finishedAt == failAt, "late running sample after failure keeps first terminal status/time")
    verify(rows[0].inputTokens == 50 && rows[0].hasUsageSample, "late real sample may still recover observed tokens")
    UsageLedgerPolicy.upsert(entry("run-never", model: "model-z", input: 60, status: "cancelled",
                                   updated: laterAt.addingTimeInterval(1),
                                   finished: laterAt.addingTimeInterval(1)), into: &rows)
    verify(rows[0].status == "failed" && rows[0].finishedAt == failAt && rows[0].inputTokens == 60,
           "repeated terminal rewrite keeps first outcome/finishedAt and max tokens")
    verify(UsageLedgerPolicy.totals(forParent: "P", in: rows).input == 60, "rewrites never double-add")
}

// C. Parent deletion drops descendants to a fixed point, leaves other trees.
do {
    func sample() -> [UsageLedgerEntry] {
        var rows: [UsageLedgerEntry] = []
        let tree: [(String, String?)] = [("P", nil), ("c1", "P"), ("g1", "c1"), ("g2", "g1"), ("c2", "P"),
                                         ("d1", "Q"), ("nx", nil)]
        for (run, parent) in tree {
            UsageLedgerPolicy.upsert(entry(run, parent: parent, status: "done", updated: t0, finished: t0), into: &rows)
        }
        return rows
    }
    var parentRows = sample()
    verify(UsageLedgerPolicy.removedSessionIds("P", in: parentRows) == Set(["P", "c1", "g1", "g2", "c2"]),
           "deletion tree includes self, children, grandchildren and deeper runs")
    UsageLedgerPolicy.removeSession("P", from: &parentRows)
    verify(Set(parentRows.map(\.runSessionId)) == Set(["d1", "nx"]),
           "deleting parent removes itself, children, grandchildren and deeper runs only")
    var childRows = sample()
    UsageLedgerPolicy.removeSession("c1", from: &childRows)
    verify(Set(childRows.map(\.runSessionId)) == Set(["P", "c2", "d1", "nx"]),
           "deleting a child removes that child and its descendants, not siblings or parent")
    verify(sample().count == 7, "pruning does not mutate unrelated entries")
}

// D. Legacy JSON migrates per model; new buckets/fields round-trip.
do {
    let legacyObject: [String: Any] = [
        "parentSessionId": "P", "runSessionId": "legacy", "jobId": "j-legacy", "model": "m-old",
        "inputTokens": 12, "outputTokens": 3, "cacheReadTokens": 1, "cacheWriteTokens": 2,
        "updatedAt": 0, "status": "done", "finishedAt": 0
    ]
    let legacyData = try! JSONSerialization.data(withJSONObject: legacyObject)
    do {
        let decoded = try JSONDecoder().decode(UsageLedgerEntry.self, from: legacyData)
        verify(decoded.inputTokens == 12 && decoded.status == "done", "legacy ledger row decodes unchanged")
        verify(decoded.hasUsageSample && decoded.allModelIds == ["m-old"]
               && decoded.totals(forModel: "m-old") == UsageLedgerTotals(input: 12, output: 3, cacheRead: 1, cacheWrite: 2),
               "single-model legacy aggregate migrates into that model's bucket")
        verify(decoded.totals == UsageLedgerTotals(input: 12, output: 3, cacheRead: 1, cacheWrite: 2),
               "legacy migration preserves the parent totals")
    } catch {
        verify(false, "legacy decode threw \(error)")
    }

    let ambiguousObject: [String: Any] = [
        "parentSessionId": "P", "runSessionId": "legacy-amb", "jobId": "j-amb", "model": "m-b",
        "modelIds": ["m-a", "m-b"], "inputTokens": 150, "outputTokens": 20,
        "updatedAt": 0, "status": "running"
    ]
    let ambiguousData = try! JSONSerialization.data(withJSONObject: ambiguousObject)
    do {
        let decoded = try JSONDecoder().decode(UsageLedgerEntry.self, from: ambiguousData)
        verify(decoded.modelBuckets.count == 1 && decoded.modelBuckets[0].model == nil
               && decoded.modelBuckets[0].totals == UsageLedgerTotals(input: 150, output: 20),
               "multi-model legacy aggregate is kept unattributed instead of guessed")
        verify(decoded.allModelIds == ["m-a", "m-b"] && decoded.totals.input == 150,
               "ambiguous legacy row still lists its model ids and total")
        var migratedRows: [UsageLedgerEntry] = []
        UsageLedgerPolicy.upsert(decoded, into: &migratedRows)
        UsageLedgerPolicy.upsert(entry("legacy-amb", model: "m-b", input: 170, output: 25,
                                       status: "done", updated: t0.addingTimeInterval(1),
                                       finished: t0.addingTimeInterval(1)), into: &migratedRows)
        verify(migratedRows[0].totals(forModel: nil).input == 150
               && migratedRows[0].totals(forModel: "m-b") == UsageLedgerTotals(input: 20, output: 5)
               && migratedRows[0].totals == UsageLedgerTotals(input: 170, output: 25),
               "only the new delta is attributed after legacy migration; no double count")
    } catch {
        verify(false, "ambiguous legacy decode threw \(error)")
    }

    let modern = UsageLedgerEntry(
        parentSessionId: "P", runSessionId: "rt", jobId: "job", model: "m-b",
        inputTokens: 150, outputTokens: 25, cacheReadTokens: 5, cacheWriteTokens: 0,
        updatedAt: t0, finishedAt: t0, status: "done", modelIds: ["m-a", "m-b"], hasUsageSample: true,
        modelBuckets: [UsageLedgerModelBucket(model: "m-a", inputTokens: 100, outputTokens: 20),
                       UsageLedgerModelBucket(model: "m-b", inputTokens: 50, outputTokens: 5, cacheReadTokens: 5)]
    )
    do {
        let data = try JSONEncoder().encode(modern)
        let back = try JSONDecoder().decode(UsageLedgerEntry.self, from: data)
        verify(back == modern && back.modelBuckets == modern.modelBuckets
               && back.totals(forModel: "m-a") == UsageLedgerTotals(input: 100, output: 20)
               && back.totals(forModel: "m-b") == UsageLedgerTotals(input: 50, output: 5, cacheRead: 5),
               "per-model buckets and ids survive JSON round-trip")
        var explicitMerge: [UsageLedgerEntry] = [modern]
        UsageLedgerPolicy.upsert(back, into: &explicitMerge)
        verify(explicitMerge[0].totals(forModel: "m-a") == UsageLedgerTotals(input: 100, output: 20)
               && explicitMerge[0].totals(forModel: "m-b") == UsageLedgerTotals(input: 50, output: 5, cacheRead: 5),
               "re-upserting explicit buckets merges by model max without re-attribution")
    } catch {
        verify(false, "modern round-trip threw \(error)")
    }

    let placeholder = entry("ph-rt", model: "m-a", status: "running", modelIds: ["m-a"], hasSample: false)
    do {
        let data = try JSONEncoder().encode(placeholder)
        let back = try JSONDecoder().decode(UsageLedgerEntry.self, from: data)
        verify(back == placeholder && !back.hasUsageSample && back.modelBuckets.isEmpty,
               "unsampled placeholder round-trips without fabricated buckets")
    } catch {
        verify(false, "placeholder round-trip threw \(error)")
    }
}

if failed > 0 { exit(1) }
print("PASS: \(checks) usage-ledger executable checks")
"""#

runSwiftHarness("usage-policy", "import Foundation\n" + policySource + "\n" + usageChild)

print("\n[6] Shipping WidgetSnapshot decoding/redaction executes")
let widgetChild = #"""
import Foundation

var checks = 0
var failed = 0
func verify(_ condition: Bool, _ label: String) {
    if condition { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}
let sample = WidgetSnapshot(
    hideContent: false,
    recent: [
        WidgetChat(id: "s1", title: "T1", preview: "secret preview", previewLines: ["secret preview"],
                   updatedAt: 100, pinned: true, folderId: "f", icon: "bubble.left", running: true, unread: true),
        WidgetChat(id: "s2", title: "T2", preview: "", previewLines: [],
                   updatedAt: 90, pinned: false, folderId: nil, icon: "sparkles", running: false, unread: false)
    ],
    unfinished: [
        WidgetUnfinished(id: "s2", title: "T2", reason: WidgetUnfinished.reasonPaused, updatedAt: 80)
    ]
)
do {
    let data = try JSONEncoder().encode(sample)
    let decoded = try JSONDecoder().decode(WidgetSnapshot.self, from: data)
    verify(decoded == sample, "snapshot round-trip preserves running/unread/unfinished")
    let refreshed = WidgetSnapshot(generatedAt: sample.generatedAt + 1,
                                   hideContent: sample.hideContent, recent: sample.recent,
                                   unfinished: sample.unfinished)
    verify(decoded.hasSamePublishedContent(as: refreshed),
           "content equality ignores generatedAt for throttled dedupe")
    let changed = WidgetSnapshot(generatedAt: refreshed.generatedAt,
                                 hideContent: refreshed.hideContent, recent: refreshed.recent,
                                 unfinished: [])
    verify(!decoded.hasSamePublishedContent(as: changed), "unfinished count change invalidates dedupe")
    let redacted = decoded.redacted()
    verify(redacted.hideContent, "redacted snapshot is marked hidden")
    verify(redacted.recent[0].preview.isEmpty && redacted.recent[0].previewLines.isEmpty,
           "redaction removes preview text and lines")
    verify(redacted.recent[0].running && redacted.recent[0].unread, "redaction keeps running/unread flags")
    verify(redacted.recent[0].title == "T1" && redacted.unfinished == decoded.unfinished,
           "redaction keeps titles and unfinished status list")
} catch {
    verify(false, "snapshot round-trip threw \(error)")
}
let partialData = Data("{\"recent\":[{\"id\":\"a\",\"title\":\"Only title\",\"running\":true}]}".utf8)
do {
    let partial = try JSONDecoder().decode(WidgetSnapshot.self, from: partialData)
    verify(partial.hideContent, "missing privacy field still defaults to hidden")
    verify(partial.recent.count == 1 && partial.recent[0].running && !partial.recent[0].unread,
           "partial chat decodes real running flag and defaults unread false")
    verify(partial.unfinished.isEmpty, "missing unfinished list decodes empty")
} catch {
    verify(false, "partial snapshot decode threw \(error)")
}
if failed > 0 { exit(1) }
print("PASS: \(checks) widget-snapshot executable checks")
"""#

runSwiftHarness("widget-snapshot", snapshotSource + "\n" + widgetChild)

print("\n\(failures == 0 ? "R194DebtGuardTests passed" : "R194DebtGuardTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
