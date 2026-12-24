#!/usr/bin/env swift
// R19.4 debt-guard executable harness (N2 usage ledger / Widget / Soul).
//
// Compiles the SHIPPING pure `UsageLedgerPolicy` block extracted verbatim from
// `Agent/Usage/UsageLedgerStore.swift`, and the SHIPPING Foundation-only
// `Shared/WidgetSnapshot.swift`, each with a small child main, then executes:
//   - placeholder rows (unknown usage flagged `hasUsageSample == false`) that a
//     real sample/terminal write upgrades without faking a measured zero,
//   - first terminal outcome/finishedAt preserved, late snapshots never
//     downgrade, cross-model `modelIds` unioned, legacy JSON still decodes,
//   - parent-session deletion pruning children/grandchildren by fixed point,
//   - Widget snapshot round-trip/redaction keeping running/unread/unfinished.
// Static checks pin the wiring in UsageLedgerStore, WidgetSnapshotWriter,
// ChatsWidget and ShareContactDonationCenter plus existing widget l10n keys.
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
let contextUsageSource = source("Agent/Chat/AIChatViewModel+ContextUsage.swift")
let writerSource = source("Agent/WidgetSnapshotWriter.swift")
let snapshotSource = source("Shared/WidgetSnapshot.swift")
let widgetViewSource = source("AgentWidget/ChatsWidget.swift")
let soulSource = source("Agent/Session/ShareContactDonationCenter.swift")
let deletionSource = source("Agent/Chat/ChatStore+SessionDeletion.swift")
let catalogSource = source("Localizable.xcstrings")

print("\n[1] N2 wiring — start/placeholder hook, parent cleanup, multi-model ids")
check("scoped sources readable",
      !ledgerSource.isEmpty && !contextUsageSource.isEmpty && !writerSource.isEmpty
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
let cleansParent = ledgerSource.contains("func removeSession(sessionId: String)")
    && ledgerSource.contains("UsageLedgerPolicy.removeSession(sessionId, from: &records)")
    && ledgerSource.contains("static func removeSession(_ sessionId: String, from entries: inout [UsageLedgerEntry])")
    && deletionSource.contains("UsageLedgerStore.shared.removeSession(sessionId: id)")
check("UsageLedgerStore exposes removeSession(sessionId:) and ChatStore's delete funnel calls it",
      cleansParent)
let recordsModels = ledgerSource.contains("var modelIds: [String] = []")
    && ledgerSource.contains("normalizedModelIds(old.allModelIds + incoming.allModelIds)")
    && ledgerSource.contains("modelIds: model.map { [$0] } ?? []")
check("run model ids are recorded and unioned across snapshots", recordsModels)
check("ledger keeps the first terminal outcome and only upgrades sample flag",
      ledgerSource.contains("merged.hasUsageSample = old.hasUsageSample || incoming.hasUsageSample")
      && ledgerSource.contains("if old.isTerminal { merged.status = old.status }"))

print("\n[2] Widget wiring — real running/unread/unfinished fields, privacy, coalescing")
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
    && writerSource.contains("WidgetSnapshot(hideContent: hideContent, recent: Array(recent), unfinished: unfinished)")
    && writerSource.contains("WidgetSnapshotStore.scrubExistingSnapshot()")
    && !writerSource.contains("unfinished=0")
check("hideContent redacts preview before encoding; scrub and truthful log kept", privacyKept)
let coalesced = writerSource.contains("if lastPublishedSnapshot == snapshot, FileManager.default.fileExists(atPath: url.path)")
    && writerSource.contains("lastPublishedSnapshot = snapshot")
    && writerSource.contains("SessionBadgeStore.shared.$badgeStates")
    && writerSource.contains("SessionActivityTracker.shared.$busySessions")
check("state sinks feed throttled scheduler and identical snapshots skip write/reload", coalesced)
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
    && snapshotSource.contains("unfinished: unfinished")
check("snapshot value types stay Equatable/Sendable and redact previews only", modelContract)

print("\n[3] Soul — delete only recorded donation identifiers")
let tracksIdentifier = soulSource.contains("interaction.identifier = Self.interactionIdentifierPrefix + UUID().uuidString")
    && soulSource.contains("let tracked = previousIdentifiers + [newIdentifier]")
    && soulSource.contains("defaults.set(tracked, forKey: Self.identifiersKey)")
    && soulSource.contains("defaults.stringArray(forKey: identifiersKey)")
check("each donation assigns and persists its own interaction identifier", tracksIdentifier)
if let setRange = soulSource.range(of: "defaults.set(tracked, forKey: Self.identifiersKey)"),
   let donateRange = soulSource.range(of: "interaction.donate {") {
    check("identifier is recorded before donate hand-off", setRange.lowerBound < donateRange.lowerBound)
} else {
    check("identifier is recorded before donate hand-off", false)
}
let usesScopedDelete = soulSource.contains("INInteraction.delete(with: identifiers)")
    && !soulSource.contains("INInteraction.delete(withIdentifiers:")
let deleteAllCount = soulSource.components(separatedBy: "INInteraction.deleteAll").count - 1
let revokeBody = slice(soulSource, from: "private static func revokeOwnDonations",
                       to: "@MainActor\n    private func heroImage") ?? ""
let ensureBody = slice(soulSource, from: "private func performDonationIfEnabled",
                       to: "private static let signatureKey") ?? ""
check("tracked donations are deleted by exact identifiers, not deleteAll",
      usesScopedDelete && ensureBody.contains("Self.delete(identifiers: previousIdentifiers")
      && !ensureBody.contains("INInteraction.deleteAll"))
check("deleteAll survives only as the once-per-install legacy untracked fallback",
      deleteAllCount == 1 && revokeBody.contains("if !tracked.isEmpty")
      && revokeBody.contains("INInteraction.deleteAll(completion: nil)"))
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
           modelIds: [String] = [], hasSample: Bool = true) -> UsageLedgerEntry {
    UsageLedgerEntry(parentSessionId: parent, runSessionId: run, jobId: job, model: model,
                     inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead,
                     cacheWriteTokens: cacheWrite, updatedAt: updated, finishedAt: finished,
                     status: status, modelIds: modelIds, hasUsageSample: hasSample)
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
    verify(rows[0].inputTokens == 180 && rows[0].outputTokens == 45, "late non-terminal snapshot may only raise buckets")
    verify(rows[0].hasUsageSample, "late unsampled placeholder never clears an observed sample flag")
    verify(rows[0].allModelIds == ["model-a", "model-b", "model-c"], "cross-model run keeps every observed model id once")
    verify(rows[0].model == "model-c", "existing latest-primary model field kept for older readers")
    verify(UsageLedgerPolicy.totals(forParent: "P", in: rows).input == 180, "cross-model snapshots do not double-add")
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
    UsageLedgerPolicy.removeSession("P", from: &parentRows)
    verify(Set(parentRows.map(\.runSessionId)) == Set(["d1", "nx"]),
           "deleting parent removes itself, children, grandchildren and deeper runs only")
    var childRows = sample()
    UsageLedgerPolicy.removeSession("c1", from: &childRows)
    verify(Set(childRows.map(\.runSessionId)) == Set(["P", "c2", "d1", "nx"]),
           "deleting a child removes that child and its descendants, not siblings or parent")
    verify(sample().count == 7, "pruning does not mutate unrelated entries")
}

// D. Legacy JSON without new keys decodes; new fields round-trip.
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
        verify(decoded.hasUsageSample && decoded.modelIds.isEmpty && decoded.allModelIds == ["m-old"],
               "legacy row counts as sampled and derives model ids from primary model")
    } catch {
        verify(false, "legacy decode threw \(error)")
    }
    let modern = entry("rt", model: "m-a", input: 7, status: "done", updated: t0, finished: t0,
                       modelIds: ["m-a", "m-b"], hasSample: false)
    do {
        let data = try JSONEncoder().encode(modern)
        let back = try JSONDecoder().decode(UsageLedgerEntry.self, from: data)
        verify(back == modern && back.modelIds == ["m-a", "m-b"] && !back.hasUsageSample,
               "new modelIds/hasUsageSample fields survive JSON round-trip")
    } catch {
        verify(false, "modern round-trip threw \(error)")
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
