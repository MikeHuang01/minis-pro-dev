#!/usr/bin/env swift
// R19.6 N2 / Widget / Soul executable harness.
//
// Compiles and runs the SHIPPING pure blocks:
//   - `UsageLedgerPolicy` + `UsageLedgerEntry` extracted verbatim from
//     Agent/Usage/UsageLedgerStore.swift (persisted assistant-row attribution
//     by stable message id + modelId/tokenUsage, schema-2 subtree rebuild,
//     legacy JSON migration and v1 compatibility),
//   - Shared/WidgetSnapshot.swift (redaction fail-closed, explicit file load,
//     corrupt-file scrub input, dedupe),
//   - `ShareContactDonationPolicy` extracted from
//     Agent/Session/ShareContactDonationCenter.swift (SHA-256 vectors, stable
//     hash identifiers, opaque ledger codec/migration, exact owned-id plans,
//     deletion/donation-failure rollback).
// Also pins the production wiring in UsageLedgerStore, AgentJobRegistry,
// WidgetSnapshotWriter, WidgetSnapshot, ChatsWidget and ShareContactDonationCenter.
//
// Foundation-only; no UIKit, network, Intents or billable request.
// Run: swift R196N2WidgetSoulTests.swift   (needs swift in PATH, macOS/Linux)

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
        .appendingPathComponent("r196-\(label)-\(UUID().uuidString)")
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
let writerSource = source("Agent/WidgetSnapshotWriter.swift")
let snapshotSource = source("Shared/WidgetSnapshot.swift")
let widgetViewSource = source("AgentWidget/ChatsWidget.swift")
let soulSource = source("Agent/Session/ShareContactDonationCenter.swift")

print("\n[1] N2 ledger — persisted assistant rows are the attribution source")
check("all scoped sources readable",
      !ledgerSource.isEmpty && !jobRegistrySource.isEmpty && !writerSource.isEmpty
      && !snapshotSource.isEmpty && !widgetViewSource.isEmpty && !soulSource.isEmpty)
let persistedQuery = ledgerSource.contains("func usageLedgerAssistantRows(runSessionId: String? = nil) -> [UsageLedgerPolicy.UsageLedgerAssistantRow]?")
    && ledgerSource.contains("WHERE m.role = 'assistant' AND m.token_usage IS NOT NULL")
    && ledgerSource.contains("LEFT JOIN sessions s ON m.session_id = s.id")
    && ledgerSource.contains("cacheWriteTokens: usage.cacheCreationTokens")
    && ledgerSource.contains("hasSnapshot ? rawModel : nil")
    && ledgerSource.contains("guard let db else { return nil }")
check("ChatStore query reads assistant message id/session/model_id/token_usage/parent", persistedQuery)
let schema2 = ledgerSource.contains("var attributionVersion: Int = 1")
    && ledgerSource.contains("var ownModelBuckets: [UsageLedgerModelBucket] = []")
    && ledgerSource.contains("var ownHasUsageSample: Bool? = nil")
    && ledgerSource.contains("struct UsageLedgerAssistantRow: Codable, Equatable, Sendable")
    && ledgerSource.contains("static func persistedUsage(from rows: [UsageLedgerAssistantRow],")
check("schema-2 entry + persisted row attribution types exist", schema2)
// [T-usage-per-request] The row carries the model recorded inside token_usage
// by the request that produced it, and the policy prefers it over the row-level
// messages.model_id. This is what makes one agent turn that switched models
// across tool-loop iterations split into the true per-model buckets.
let perRequestAttribution = ledgerSource.contains("var requestModelId: String? = nil")
    && ledgerSource.contains("var requestScoped: Bool? = nil")
    && ledgerSource.contains("if let scoped = normalizedModelId(row.requestModelId) { return scoped }")
    && ledgerSource.contains("requestModelId: usage.modelId")
    && ledgerSource.contains("requestScoped: usage.requestScoped")
    && ledgerSource.contains("(row.requestScoped == true ? nil : legacyFallback)")
check("per-request in-blob model id is stored, read and preferred over row snapshot", perRequestAttribution)
let perRequestWrite = source("Agent/Chat/AIChatViewModel+AgentLoop.swift").contains("Self.applyRequestUsage(streamResult.turnUsage, to: &deferredAssistantRaw)")
    && source("Agent/Chat/AIChatViewModel+AgentLoop.swift").contains("static func applyRequestUsage(_ requestUsage: TokenUsage, to raw: inout RawMessage?)")
    && source("Agent/Chat/ChatStoreModels.swift").contains("var modelId: String? = nil")
    && source("Agent/Chat/ChatStoreModels.swift").contains("var requestScoped: Bool? = nil")
check("every tool-loop iteration persists ITS OWN request usage with a request-scoped model", perRequestWrite)
let authoritativeReplace = ledgerSource.contains("let incomingAuthoritative = incoming.attributionVersion >= 2 && incoming.hasUsageSample")
    && ledgerSource.contains("let oldAuthoritative = old.attributionVersion >= 2 && old.hasUsageSample")
    && ledgerSource.contains("buckets = sanitizedBuckets(incoming.modelBuckets)")
    && ledgerSource.contains("ownBuckets = sanitizedBuckets(incoming.ownModelBuckets)")
    && ledgerSource.contains("// A legacy/fallback delta snapshot never rewrites truth")
    && ledgerSource.contains("merged.hasUsageSample = old.hasUsageSample || incoming.hasUsageSample")
check("authoritative persisted buckets replace prior split; v1 fallback cannot overwrite them", authoritativeReplace)
let recursive = ledgerSource.contains("static func rebuildSubtreeModelBuckets(_ entries: inout [UsageLedgerEntry])")
    && ledgerSource.contains("static func mergeSummedBuckets(")
    && ledgerSource.contains("private static func resolveSubtreeBuckets(")
    && ledgerSource.contains("buckets = mergeSummedBuckets(buckets, childBuckets)")
    && ledgerSource.contains("guard visiting.insert(runId).inserted else { return [] }")
check("subtree buckets rebuild recursively with cycle guard and summed siblings", recursive)
let reconcile = ledgerSource.contains("private func reconcileAllPersisted()")
    && ledgerSource.contains("private func schedulePersistedReconcile(runSessionId: String, allowEmptyUpgrade: Bool = false)")
    && ledgerSource.contains("private var reconcileSeq = 0")
    && ledgerSource.contains("if let applied = appliedReconcileSeq[runId], token < applied { return }")
    && ledgerSource.contains("if old != records[index]")
    && ledgerSource.contains("schedulePersistedReconcile(runSessionId: runId)")
    && ledgerSource.contains("if records.contains(where: { $0.runSessionId == sessionId }) {")
    && ledgerSource.contains("late assistant response may persist after the job already")
    && ledgerSource.contains("self.batchReconciling = true")
    && ledgerSource.contains("private func scheduleReconcileAllRetry()")
    && ledgerSource.contains("forName: ProtectedDataGate.didOpen")
check("persisted reconciliation is ordered, crash replay rebuilds rows, changes flush", reconcile)
let tombstones = ledgerSource.contains("private func isTombstoned(runId: String, parentSessionId: String?) -> Bool")
    && ledgerSource.contains("if removedRunIds.contains(runId) { return true }")
    && ledgerSource.contains("if removedSessionIds.contains(p) || removedRunIds.contains(p) { return true }")
    && ledgerSource.contains("if isTombstoned(runId: runId, parentSessionId: parent) { return }")
    && ledgerSource.contains("if isTombstoned(runId: runId, parentSessionId: parentSessionId) { return }")
    && ledgerSource.contains("removedRunIds.formUnion(removed)")
check("parent/descendant tombstones guard capture and persisted replay", tombstones)
let registryWiring = jobRegistrySource.contains("UsageLedgerStore.shared.recordRunStart(job)")
    && jobRegistrySource.contains("UsageLedgerStore.shared.recordRunFinish(job)")
    && jobRegistrySource.contains("job.modelIdentity?.merge(vm.lastEffectiveModel)")
    && ledgerSource.contains("if let child { job.modelIdentity?.merge(child.lastEffectiveModel) }")
    && ledgerSource.contains("?? child?.lastEffectiveModel?.modelId")
check("registry start/fire/finish hooks and live model merges feed the ledger", registryWiring)

print("\n[2] Widget — actor + write gate + privacy mutex, truthful timeline")
let sharedReadOnly = !snapshotSource.contains("data.write(")
    && !snapshotSource.contains("try data.write")
    && !snapshotSource.contains("scrubExistingSnapshot")
    && snapshotSource.contains("static func rawSnapshot(from url: URL) -> WidgetSnapshot?")
    && snapshotSource.contains("static func redactedSnapshot(at url: URL) -> WidgetSnapshot?")
    && snapshotSource.contains("static func load(from url: URL, hideContent: Bool = WidgetSnapshotStore.hideContent) -> WidgetSnapshot")
check("Shared snapshot store is read/redact only; no direct file writes remain", sharedReadOnly)
let coordinatorBody = slice(writerSource, from: "final class WidgetSnapshotCoordinator",
                            to: "private enum WidgetSnapshotCommitResult") ?? ""
let gateBody = slice(writerSource, from: "private final class WidgetSnapshotWriteGate",
                     to: "private actor WidgetSnapshotDiskWriter") ?? ""
let writerBody = slice(writerSource, from: "private actor WidgetSnapshotDiskWriter",
                       to: "private func widgetCategoryIcon") ?? ""
let coordinatorAllActor = !coordinatorBody.isEmpty && !gateBody.isEmpty && !writerBody.isEmpty
    && coordinatorBody.contains("await WidgetSnapshotDiskWriter.shared.publish(")
    && coordinatorBody.contains("await WidgetSnapshotDiskWriter.shared.scrub(")
    && !coordinatorBody.contains("JSONEncoder().encode")
    && !coordinatorBody.contains("data.write(")
    && !coordinatorBody.contains("createDirectory(")
    && !coordinatorBody.contains("removeItem(at:")
    && !coordinatorBody.contains("WidgetCenter.shared.reloadTimelines")
    && !coordinatorBody.contains("scrubExistingSnapshot")
    && coordinatorBody.contains("enqueuePrivacyScrubThenWrite(reason: \"app-start\")")
    && coordinatorBody.contains("self.scheduleWrite(reason: \"privacy-setting\", urgent: true)")
check("coordinator writes/scrubs only by awaiting the serial disk actor", coordinatorAllActor)
let actorOwnsIO = writerBody.contains("func publish(snapshot: WidgetSnapshot, generation: Int, to url: URL,")
    && writerBody.contains("func scrub(generation: Int, gate: WidgetSnapshotWriteGate) -> WidgetSnapshotScrubResult")
    && writerBody.contains("JSONEncoder().encode(snapshot)")
    && writerBody.contains("JSONEncoder().encode(redacted)")
    && writerBody.contains("FileManager.default.createDirectory(")
    && writerBody.contains("WidgetSnapshotStore.redactedSnapshot(at: url)")
    && writerBody.contains("gate.removeUnreadableSnapshot(at: url, generation: generation)")
    && writerBody.contains("gate.commit(data: data, snapshot: snapshot, generation: generation, to: url)")
    && writerBody.contains("gate.commitScrub(data: data, snapshot: redacted, generation: generation, to: url)")
    && writerBody.contains("WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.chatsWidgetKind)")
check("disk actor encodes, scrubs corrupt files fail-closed, commits and reloads timelines", actorOwnsIO)
let gateProtected = gateBody.contains("private let lock = NSLock()")
    && gateBody.contains("guard self.generation == generation else { return .stale }")
    && gateBody.contains("if WidgetSnapshotStore.hideContent,")
    && gateBody.contains("!snapshot.hideContent")
    && gateBody.contains("snapshot.recent.contains(where: { !$0.preview.isEmpty || !$0.previewLines.isEmpty })")
    && gateBody.contains("func commitScrub(data: Data, snapshot: WidgetSnapshot, generation: Int, to url: URL)")
    && gateBody.contains("guard WidgetSnapshotStore.hideContent else { return .stale }")
    && gateBody.contains("lastPublishedSnapshot = snapshot")
    && gateBody.contains("lastPublishedData = data")
    && gateBody.contains("cachedSnapshot.hasSamePublishedContent(as: snapshot)")
    && gateBody.contains("let existingData = try? Data(contentsOf: url)")
    && gateBody.contains("existingData == cachedData")
    && gateBody.contains("lastPublishedData = nil")
    && gateBody.contains("try FileManager.default.removeItem(at: url)")
check("gate serializes generation/privacy/write; dedupe validates exact disk bytes; fail-closed removal", gateProtected)
let viewProvider = widgetViewSource.contains("if context.isPreview")
    && widgetViewSource.contains("completion(placeholder(in: context))")
    && widgetViewSource.contains("completion(currentEntry())")
    && widgetViewSource.contains("Timeline(entries: [placeholder(in: context)], policy: .never)")
    && widgetViewSource.contains("snapshot: WidgetSnapshotStore.load()")
    && widgetViewSource.contains("Timeline(entries: [entry], policy: .after(nextRefresh))")
    && widgetViewSource.contains("Calendar.current.date(byAdding: .minute, value: 15, to: now)")
    && widgetViewSource.contains("hideContent: true")
    && !widgetViewSource.contains("JSONEncoder")
    && !widgetViewSource.contains("data.write(")
check("ChatsWidget provider uses placeholder for previews and privacy-safe loaded snapshots", viewProvider)

print("\n[3] Soul — opaque hash ledger and exact owned-identifier revocation")
let soulPolicySource = slice(soulSource, from: "// BEGIN ShareContactDonationPolicy",
                             to: "// END ShareContactDonationPolicy") ?? ""
let soulWiring = !soulPolicySource.isEmpty
    && soulSource.contains("interaction.identifier = donation.identifier")
    && soulSource.contains("let (before, plan) = Self.persistPlan(")
    && soulSource.contains("Self.delete(identifiers: plan.deleteIdentifiers, defaults: defaults)")
    && soulSource.contains("INInteraction.delete(with: owned)")
    && !soulSource.contains("deleteAll")
    && !soulSource.contains("delete(withIdentifiers:")
    && soulSource.contains("ShareContactDonationPolicy.donationFailed(")
    && soulSource.contains("ShareContactDonationPolicy.legacySignatureKey")
    && soulSource.contains("defaults.removeObject(forKey: ShareContactDonationPolicy.legacySignatureKey)")
    && soulSource.contains("defaults.removeObject(forKey: ShareContactDonationPolicy.legacyIdentifiersKey)")
    && soulPolicySource.contains("static func isOwnedIdentifier(_ identifier: String) -> Bool")
    && soulPolicySource.contains("static func migrate(records: [Record], legacySignature: String?")
    && soulPolicySource.contains("\"minis.soul.identity.v2|\" + signature")
    && soulPolicySource.contains("static let ledgerKey = \"soul.shareContactDonation.ledger.v2\"")
    && soulPolicySource.contains("guard isOwnedIdentifier(id), seen.insert(id).inserted")
    && soulPolicySource.contains("guard identifier.hasPrefix(identifierPrefix) else { return false }")
    && soulPolicySource.contains("suffix.allSatisfy { byte in")
check("Soul persists opaque ledger before donate and deletes only validated owned ids", soulWiring)
if let donateRange = soulSource.range(of: "interaction.donate {"),
   let persistRange = soulSource.range(of: "Self.persistPlan(enabled: enabled") {
    check("plan/ledger persistence source precedes donate hand-off", persistRange.lowerBound < donateRange.lowerBound)
} else {
    check("plan/ledger persistence source precedes donate hand-off", false)
}

guard let ledgerPolicySource = slice(ledgerSource, from: "struct UsageLedgerTotals", to: "// END UsageLedgerPolicy") else {
    check("could not extract shipping UsageLedgerPolicy block", false)
    exit(1)
}

print("\n[4] Shipping UsageLedgerPolicy executes persisted-request attribution")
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
           buckets: [UsageLedgerModelBucket] = [], version: Int = 1,
           own: [UsageLedgerModelBucket] = [], ownSample: Bool? = nil) -> UsageLedgerEntry {
    UsageLedgerEntry(parentSessionId: parent, runSessionId: run, jobId: job, model: model,
                     inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead,
                     cacheWriteTokens: cacheWrite, updatedAt: updated, finishedAt: finished,
                     status: status, modelIds: modelIds, hasUsageSample: hasSample,
                     modelBuckets: buckets, attributionVersion: version,
                     ownModelBuckets: own, ownHasUsageSample: ownSample)
}
func message(_ id: String, session: String = "R", model: String? = "model-a",
             snapshot: Bool = true, input: Int = 0, output: Int = 0,
             cacheRead: Int = 0, cacheWrite: Int = 0, at offset: TimeInterval = 0) -> UsageLedgerPolicy.UsageLedgerAssistantRow {
    UsageLedgerPolicy.UsageLedgerAssistantRow(messageId: id, sessionId: session, parentSessionId: "P",
                                              modelId: model, hasModelSnapshot: snapshot,
                                              inputTokens: input, outputTokens: output,
                                              cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite,
                                              createdAt: t0.addingTimeInterval(offset))
}
func modelTotals(_ usage: UsageLedgerPolicy.UsageLedgerPersistedUsage, _ model: String?) -> UsageLedgerTotals {
    UsageLedgerPolicy.sumBuckets(usage.buckets.filter {
        UsageLedgerPolicy.normalizedModelId($0.model) == UsageLedgerPolicy.normalizedModelId(model)
    })
}
func rowTotal(_ rows: [UsageLedgerEntry], _ run: String, _ model: String?) -> UsageLedgerTotals {
    rows.first(where: { $0.runSessionId == run })?.totals(forModel: model) ?? UsageLedgerTotals.zero
}
func v2Entry(_ run: String, parent: String? = "P", model: String? = "model-b",
             usage: UsageLedgerPolicy.UsageLedgerPersistedUsage, status: String = "done",
             finished: Date? = t0) -> UsageLedgerEntry {
    let total = usage.totals
    return UsageLedgerEntry(parentSessionId: parent, runSessionId: run, jobId: "job-" + run,
                            model: model, inputTokens: total.input, outputTokens: total.output,
                            cacheReadTokens: total.cacheRead, cacheWriteTokens: total.cacheWrite,
                            updatedAt: t0, finishedAt: finished, status: status,
                            modelIds: usage.modelIds, hasUsageSample: usage.hasRows,
                            modelBuckets: usage.buckets, attributionVersion: 2,
                            ownModelBuckets: usage.buckets, ownHasUsageSample: usage.hasRows)
}
func invariant(_ rows: [UsageLedgerEntry], _ label: String) {
    for row in rows {
        verify(UsageLedgerPolicy.sumBuckets(row.modelBuckets) == row.totals,
               "\(label): buckets sum to aggregate for \(row.runSessionId)")
        for bucket in row.modelBuckets {
            verify(row.totals(forModel: bucket.model) == UsageLedgerPolicy.sumBuckets(
                row.modelBuckets.filter { UsageLedgerPolicy.normalizedModelId($0.model) == UsageLedgerPolicy.normalizedModelId(bucket.model) }
            ), "\(label): totals(forModel:) equals matching buckets for \(row.runSessionId)")
        }
    }
}

// 1. Instant switch / concurrent streaming / late response / duplicate id.
do {
    let rows: [UsageLedgerPolicy.UsageLedgerAssistantRow] = [
        message("m-a1", model: "model-a", input: 100, output: 10, cacheRead: 5, at: 0),
        message("m-b1", model: "model-b", input: 50, output: 8, cacheWrite: 3, at: 1),
        message("m-a2", model: "model-a", input: 20, output: 2, at: 2),
        message("m-a-late", model: "model-a", input: 7, output: 1, at: 3),
        // Same stable request identity replayed with a different current model:
        // must count once, under its first/actual row, never under model-c.
        message("m-a1", model: "model-c", input: 999, output: 999, at: 4)
    ]
    let usage = UsageLedgerPolicy.persistedUsage(from: rows)
    verify(usage.hasRows, "persisted assistant rows are sampled")
    verify(modelTotals(usage, "model-a") == UsageLedgerTotals(input: 127, output: 13, cacheRead: 5),
           "model-a keeps its own concurrent and late rows")
    verify(modelTotals(usage, "model-b") == UsageLedgerTotals(input: 50, output: 8, cacheWrite: 3),
           "model-b gets only its own streamed row")
    verify(modelTotals(usage, "model-c").isEmpty,
           "old-model usage is not charged to a newly observed/current model")
    verify(usage.totals == UsageLedgerTotals(input: 177, output: 21, cacheRead: 5, cacheWrite: 3),
           "aggregate equals each persisted row once")
    verify(usage.modelIds == ["model-a", "model-b"], "duplicate message id cannot append a wrong model id")
    invariant([v2Entry("run-rows", usage: usage)], "persisted rows")
}

// 2. Legacy rows without model snapshot: single known model only, else unattributed.
do {
    let legacy = [
        message("l1", model: "session-current-new", snapshot: false, input: 40, output: 4, at: 0),
        message("l2", model: "session-current-new", snapshot: false, input: 10, output: 1, at: 1)
    ]
    let single = UsageLedgerPolicy.persistedUsage(from: legacy, knownModels: ["model-a"])
    verify(modelTotals(single, "model-a") == UsageLedgerTotals(input: 50, output: 5),
           "legacy unsnapshotted rows use the one known model, not the session's current model string")
    verify(modelTotals(single, "session-current-new").isEmpty,
           "session current model string never becomes an attribution bucket")
    let ambiguous = UsageLedgerPolicy.persistedUsage(from: legacy, knownModels: ["model-a", "model-b"])
    verify(ambiguous.buckets.count == 1 && ambiguous.buckets[0].model == nil
           && ambiguous.buckets[0].inputTokens == 50 && ambiguous.buckets[0].outputTokens == 5,
           "legacy unsnapshotted rows stay in the unattributed nil bucket when models switched")
    verify(ambiguous.modelIds.isEmpty, "ambiguous legacy rows do not claim a model id")
    let zero = UsageLedgerPolicy.persistedUsage(from: [
        message("z1", model: "model-a", input: -5, output: 0, at: 0),
        message("z2", model: "model-b", input: 0, output: 0, at: 1)
    ])
    verify(zero.hasRows && zero.totals.isEmpty, "sampled zero/negative rows stay measured zero, never negative")
    verify(zero.modelIds == ["model-a", "model-b"], "zero-token snapshotted rows still record observed model ids")
    let empty = UsageLedgerPolicy.persistedUsage(from: [])
    verify(!empty.hasRows && empty.buckets.isEmpty && empty.totals.isEmpty, "no rows means unsampled, not measured zero")
    let unknownBlank = UsageLedgerPolicy.persistedUsage(from: [
        message("b1", model: "   ", snapshot: true, input: 9, output: 1)
    ])
    verify(unknownBlank.buckets.first?.model == nil && unknownBlank.totals.input == 9,
           "blank model snapshot leaves the row unattributed instead of guessing")
}

// 3. Authoritative persisted truth corrects a speculative/old-model fallback.
do {
    var rows: [UsageLedgerEntry] = []
    UsageLedgerPolicy.upsert(entry("run-1", model: "model-b", input: 130, output: 20,
                                   status: "running", updated: t0), into: &rows)
    verify(rows[0].attributionVersion == 1 && rowTotal(rows, "run-1", "model-b").input == 130,
           "legacy fallback still attributes its delta to the observed model (v1 compatibility)")

    let first = UsageLedgerPolicy.persistedUsage(from: [
        message("a1", session: "run-1", model: "model-a", input: 100, output: 15, at: 0),
        message("b1", session: "run-1", model: "model-b", input: 30, output: 5, at: 1)
    ])
    var firstEntry = v2Entry("run-1", model: "model-b", usage: first, status: "running", finished: nil)
    firstEntry.updatedAt = t0.addingTimeInterval(1)
    UsageLedgerPolicy.upsert(firstEntry, into: &rows)
    verify(rows[0].attributionVersion == 2 && rows[0].modelBuckets.count == 2,
           "schema-2 persisted write replaces the fallback bucket set")
    verify(rowTotal(rows, "run-1", "model-a") == UsageLedgerTotals(input: 100, output: 15)
           && rowTotal(rows, "run-1", "model-b") == UsageLedgerTotals(input: 30, output: 5)
           && rowTotal(rows, "run-1", "model-b").input != 130,
           "old model-a tokens are not charged to latest model-b")
    verify(rows[0].totals == UsageLedgerTotals(input: 130, output: 20),
           "corrected split preserves the measured aggregate once")

    // A late v1 observer snapshot reports a larger cumulative total on model-c.
    UsageLedgerPolicy.upsert(entry("run-1", model: "model-c", input: 500, output: 60,
                                   status: "done", updated: t0.addingTimeInterval(2),
                                   finished: t0.addingTimeInterval(2)), into: &rows)
    verify(rows[0].status == "done" && rows[0].finishedAt == t0.addingTimeInterval(2),
           "terminal outcome is accepted on first terminal write")
    verify(rowTotal(rows, "run-1", "model-c").isEmpty
           && rows[0].totals == UsageLedgerTotals(input: 130, output: 20)
           && rows[0].attributionVersion == 2,
           "late fallback snapshot cannot rewrite persisted attribution or add a model-c bucket")

    // A persisted late row arrives for the old model after the run finished.
    let second = UsageLedgerPolicy.persistedUsage(from: [
        message("a1", session: "run-1", model: "model-a", input: 100, output: 15, at: 0),
        message("b1", session: "run-1", model: "model-b", input: 30, output: 5, at: 1),
        message("a-late", session: "run-1", model: "model-a", input: 12, output: 3, at: 2)
    ])
    var lateEntry = v2Entry("run-1", model: "model-c", usage: second, status: "running", finished: nil)
    lateEntry.updatedAt = t0.addingTimeInterval(3)
    UsageLedgerPolicy.upsert(lateEntry, into: &rows)
    verify(rowTotal(rows, "run-1", "model-a") == UsageLedgerTotals(input: 112, output: 18)
           && rowTotal(rows, "run-1", "model-b") == UsageLedgerTotals(input: 30, output: 5)
           && rowTotal(rows, "run-1", "model-c").isEmpty,
           "late persisted old-model row lands in model-a, never in model-c")
    verify(rows[0].totals == UsageLedgerTotals(input: 142, output: 23)
           && rows[0].status == "done" && rows[0].finishedAt == t0.addingTimeInterval(2),
           "authoritative correction cannot downgrade terminal outcome/time or double count")
    invariant(rows, "correction")
}

// 4. Recursive grandchild / great-grandchild attribution and no double count.
do {
    var tree: [UsageLedgerEntry] = []
    let c1Own = UsageLedgerPolicy.persistedUsage(from: [
        message("c1-1", session: "c1", model: "model-a", input: 100, output: 10, at: 0)
    ])
    // c1's current model is model-b after a switch; its own token row is model-a.
    tree.append(v2Entry("c1", parent: "P", model: "model-b", usage: c1Own))
    let g1Own = UsageLedgerPolicy.persistedUsage(from: [
        message("g1-1", session: "g1", model: "model-b", input: 50, output: 5, at: 1)
    ])
    tree.append(v2Entry("g1", parent: "c1", model: "model-b", usage: g1Own))
    let g2Own = UsageLedgerPolicy.persistedUsage(from: [
        message("g2-1", session: "g2", model: "model-c", input: 25, output: 2, at: 2),
        message("g2-2", session: "g2", model: "model-b", input: 5, output: 1, at: 3)
    ])
    tree.append(v2Entry("g2", parent: "g1", model: "model-c", usage: g2Own))
    let c2Own = UsageLedgerPolicy.persistedUsage(from: [
        message("c2-1", session: "c2", model: "model-a", input: 40, output: 4, at: 4)
    ])
    tree.append(v2Entry("c2", parent: "P", model: "model-a", usage: c2Own))
    let g3Own = UsageLedgerPolicy.persistedUsage(from: [
        message("g3-1", session: "g3", model: "model-c", input: 10, output: 1, at: 5)
    ])
    tree.append(v2Entry("g3", parent: "c2", model: "model-c", usage: g3Own))

    UsageLedgerPolicy.rebuildSubtreeModelBuckets(&tree)
    verify(rowTotal(tree, "g2", "model-c") == UsageLedgerTotals(input: 25, output: 2)
           && rowTotal(tree, "g2", "model-b") == UsageLedgerTotals(input: 5, output: 1),
           "great-grandchild keeps its own per-producer buckets")
    verify(rowTotal(tree, "g1", "model-b") == UsageLedgerTotals(input: 55, output: 6)
           && rowTotal(tree, "g1", "model-c") == UsageLedgerTotals(input: 25, output: 2),
           "grandchild aggregates its own model-b row plus great-grandchild model-c")
    verify(rowTotal(tree, "c1", "model-a") == UsageLedgerTotals(input: 100, output: 10)
           && rowTotal(tree, "c1", "model-b") == UsageLedgerTotals(input: 55, output: 6)
           && rowTotal(tree, "c1", "model-c") == UsageLedgerTotals(input: 25, output: 2),
           "child subtree attributes own and descendant usage per producer, not child current model")
    verify(rowTotal(tree, "c1", "model-b").input != 180 && tree.first(where: { $0.runSessionId == "c1" })!.totals == UsageLedgerTotals(input: 180, output: 18),
           "child aggregate 180/18 is retained without charging it all to current model-b")
    verify(rowTotal(tree, "c2", "model-a") == UsageLedgerTotals(input: 40, output: 4)
           && rowTotal(tree, "c2", "model-c") == UsageLedgerTotals(input: 10, output: 1),
           "sibling child recursively includes its grandchild")
    let parentTotals = UsageLedgerPolicy.totals(forParent: "P", in: tree)
    verify(parentTotals == UsageLedgerTotals(input: 230, output: 23),
           "parent totals sum direct child subtree rows once, never grandchildren again")
    verify(UsageLedgerPolicy.totals(forParent: "P", in: tree, excludingRunSessionIds: ["c1"]) == UsageLedgerTotals(input: 50, output: 5),
           "resident child exclusion removes that child's whole subtree from ledger totals")
    let snapshot = tree
    UsageLedgerPolicy.rebuildSubtreeModelBuckets(&tree)
    verify(tree == snapshot, "subtree rebuild is idempotent (no cumulative double add)")
    verify(tree.filter { $0.runSessionId == "g2" }[0].totals == UsageLedgerTotals(input: 30, output: 3),
           "great-grandchild row itself contains only own usage")
    invariant(tree, "recursive tree")
}

// 5. Legacy v1 rows are not descended into again; v2 parent remains compatible.
do {
    var mixed: [UsageLedgerEntry] = []
    let rootOwn = UsageLedgerPolicy.persistedUsage(from: [
        message("r1", session: "root", model: "model-a", input: 10, output: 1)
    ])
    mixed.append(v2Entry("root", parent: nil, model: "model-a", usage: rootOwn))
    mixed.append(entry("legacy-child", parent: "root", model: "model-b", input: 80, output: 8,
                       status: "done", finished: t0,
                       buckets: [UsageLedgerModelBucket(model: "model-b", inputTokens: 80, outputTokens: 8)]))
    mixed.append(entry("legacy-grandchild", parent: "legacy-child", model: "model-b", input: 80, output: 8,
                       status: "done", finished: t0,
                       buckets: [UsageLedgerModelBucket(model: "model-b", inputTokens: 80, outputTokens: 8)]))
    UsageLedgerPolicy.rebuildSubtreeModelBuckets(&mixed)
    verify(mixed.first(where: { $0.runSessionId == "root" })!.totals == UsageLedgerTotals(input: 90, output: 9),
           "v2 parent adds a legacy child aggregate once without descending into its grandchild again")
    verify(mixed.first(where: { $0.runSessionId == "legacy-child" })!.attributionVersion == 1
           && mixed.first(where: { $0.runSessionId == "legacy-child" })!.totals.input == 80,
           "legacy v1 row stays readable and unchanged")
}

// 6. An upgraded ancestor with measured-empty own rows still aggregates children.
do {
    var rows: [UsageLedgerEntry] = []
    let childUsage = UsageLedgerPolicy.persistedUsage(from: [
        message("gc-1", session: "gc", model: "model-a", input: 33, output: 4)
    ])
    rows.append(v2Entry("gc", parent: "parent-run", model: "model-a", usage: childUsage))
    // Parent's persisted query succeeded with zero own rows: sample true for
    // descendants, ownSample false.
    let parent = entry("parent-run", parent: "P", model: "model-b", input: 0, output: 0,
                       status: "running", updated: t0, hasSample: true, buckets: [], version: 2,
                       own: [], ownSample: false)
    rows.insert(parent, at: 0)
    UsageLedgerPolicy.rebuildSubtreeModelBuckets(&rows)
    let parentRow = rows.first(where: { $0.runSessionId == "parent-run" })!
    verify(parentRow.totals == UsageLedgerTotals(input: 33, output: 4)
           && parentRow.totals(forModel: "model-a") == UsageLedgerTotals(input: 33, output: 4)
           && parentRow.totals(forModel: "model-b").isEmpty
           && parentRow.hasUsageSample,
           "zero-token own parent reports descendant usage under the child's model and is sampled")
}

// 7. Legacy JSON migration plus schema-2 round-trip.
do {
    let legacyObject: [String: Any] = [
        "parentSessionId": "P", "runSessionId": "legacy", "jobId": "j", "model": "model-old",
        "inputTokens": 12, "outputTokens": 3, "cacheReadTokens": 1, "cacheWriteTokens": 2,
        "updatedAt": 0, "status": "done", "finishedAt": 0
    ]
    if let data = try? JSONSerialization.data(withJSONObject: legacyObject),
       let decoded = try? JSONDecoder().decode(UsageLedgerEntry.self, from: data) {
        verify(decoded.attributionVersion == 1 && decoded.ownModelBuckets.isEmpty
               && decoded.hasUsageSample
               && decoded.totals(forModel: "model-old") == UsageLedgerTotals(input: 12, output: 3, cacheRead: 1, cacheWrite: 2),
               "old ledger JSON decodes to v1, migrates single-model aggregate unchanged")
    } else {
        verify(false, "legacy JSON decode failed")
    }

    let ambiguousObject: [String: Any] = [
        "parentSessionId": "P", "runSessionId": "legacy-amb", "jobId": "j", "model": "model-b",
        "modelIds": ["model-a", "model-b"], "inputTokens": 150, "outputTokens": 20,
        "updatedAt": 0, "status": "running"
    ]
    if let data = try? JSONSerialization.data(withJSONObject: ambiguousObject),
       let decoded = try? JSONDecoder().decode(UsageLedgerEntry.self, from: data) {
        verify(decoded.attributionVersion == 1 && decoded.modelBuckets.count == 1
               && decoded.modelBuckets[0].model == nil && decoded.modelBuckets[0].inputTokens == 150,
               "multi-model legacy row stays unattributed instead of guessing")
    } else {
        verify(false, "ambiguous legacy JSON decode failed")
    }

    let own = [UsageLedgerModelBucket(model: "model-a", inputTokens: 100, outputTokens: 10, cacheReadTokens: 5)]
    let full = UsageLedgerEntry(parentSessionId: "P", runSessionId: "v2", jobId: "j",
                                model: "model-b", inputTokens: 150, outputTokens: 15,
                                cacheReadTokens: 5, cacheWriteTokens: 0, updatedAt: t0,
                                finishedAt: t0, status: "done", modelIds: ["model-a", "model-b"],
                                hasUsageSample: true,
                                modelBuckets: own + [UsageLedgerModelBucket(model: "model-b", inputTokens: 50, outputTokens: 5)],
                                attributionVersion: 2, ownModelBuckets: own, ownHasUsageSample: true)
    if let data = try? JSONEncoder().encode(full),
       let back = try? JSONDecoder().decode(UsageLedgerEntry.self, from: data) {
        verify(back == full && back.attributionVersion == 2 && back.ownModelBuckets == own
               && back.ownHasUsageSample == true && back.modelBuckets == full.modelBuckets,
               "schema-2 own buckets/version/sample flag round-trip")
        verify(back.totals(forModel: "model-a").input == 100
               && back.totals(forModel: "model-b").input == 50,
               "schema-2 round-trip keeps per-model totals")
        var merged: [UsageLedgerEntry] = [full]
        UsageLedgerPolicy.upsert(back, into: &merged)
        verify(merged[0].modelBuckets == full.modelBuckets && merged[0].totals == full.totals,
               "re-upserting persisted truth is idempotent, not additive")
    } else {
        verify(false, "schema-2 round-trip failed")
    }

    let placeholder = entry("ph", model: "model-a", status: "running", hasSample: false)
    if let data = try? JSONEncoder().encode(placeholder),
       let back = try? JSONDecoder().decode(UsageLedgerEntry.self, from: data) {
        verify(!back.hasUsageSample && back.totals.isEmpty && back.modelBuckets.isEmpty,
               "unsampled placeholder still round-trips without fabricated buckets")
    } else {
        verify(false, "placeholder round-trip failed")
    }
}

// 8. Parent deletion pruning still removes deep descendants only.
do {
    var rows: [UsageLedgerEntry] = []
    for (run, parent) in [("P", nil), ("c1", "P"), ("g1", "c1"), ("g2", "g1"), ("d1", "Q")] {
        rows.append(entry(run, parent: parent, status: "done", updated: t0, finished: t0))
    }
    verify(UsageLedgerPolicy.removedSessionIds("P", in: rows) == Set(["P", "c1", "g1", "g2"]),
           "deletion tree reaches great-grandchildren")
    UsageLedgerPolicy.removeSession("P", from: &rows)
    verify(Set(rows.map(\.runSessionId)) == Set(["d1"]), "deleting parent leaves unrelated trees untouched")
}

// 9. [T-usage-per-request] ONE agent turn that switched models mid-loop.
// Each tool-loop iteration persists its own assistant row; before this change
// only the final row carried token_usage, so everything collapsed onto the last
// messages.model_id. Now each row carries the model recorded INSIDE its own
// token_usage (`requestModelId`), and the split is exact.
do {
    func requestRow(_ id: String, model: String, input: Int, output: Int,
                    cacheRead: Int = 0, cacheWrite: Int = 0,
                    inBlobModel: String? = nil) -> UsageLedgerPolicy.UsageLedgerAssistantRow {
        UsageLedgerPolicy.UsageLedgerAssistantRow(
            messageId: id, sessionId: "run-switch", parentSessionId: "P",
            modelId: model, hasModelSnapshot: true,
            inputTokens: input, outputTokens: output,
            cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite,
            createdAt: t0,
            requestModelId: inBlobModel ?? model, requestScoped: true
        )
    }
    // Iteration 1 ran on model-a (tool call), the final reply ran on model-b.
    let switched = UsageLedgerPolicy.persistedUsage(from: [
        requestRow("msg-a", model: "model-a", input: 100, output: 10, cacheRead: 5),
        requestRow("msg-b", model: "model-b", input: 50, output: 8, cacheWrite: 3)
    ])
    verify(switched.hasRows, "single turn spanning two models is sampled")
    verify(modelTotals(switched, "model-a") == UsageLedgerTotals(input: 100, output: 10, cacheRead: 5),
           "early tool-iteration request stays on the model that served it")
    verify(modelTotals(switched, "model-b") == UsageLedgerTotals(input: 50, output: 8, cacheWrite: 3),
           "final reply request lands on its own model")
    verify(switched.totals == UsageLedgerTotals(input: 150, output: 18, cacheRead: 5, cacheWrite: 3),
           "mixed-model turn totals equal each request exactly once")
    verify(switched.modelIds == ["model-a", "model-b"], "both served models are recorded")

    // Same stable request id replayed with a different current model: count once.
    let replay = UsageLedgerPolicy.persistedUsage(from: [
        requestRow("msg-a", model: "model-a", input: 100, output: 10, cacheRead: 5),
        requestRow("msg-b", model: "model-b", input: 50, output: 8, cacheWrite: 3),
        requestRow("msg-a", model: "model-c", input: 999, output: 999)
    ])
    verify(modelTotals(replay, "model-c").isEmpty
           && replay.totals == switched.totals,
           "duplicate request id is counted once and cannot claim a new model")

    // The in-blob per-request id wins over a stale row-level messages.model_id.
    let authoritative = UsageLedgerPolicy.persistedUsage(from: [
        UsageLedgerPolicy.UsageLedgerAssistantRow(
            messageId: "msg-stale", sessionId: "run-switch", parentSessionId: "P",
            modelId: "model-latest", hasModelSnapshot: true,
            inputTokens: 70, outputTokens: 7, createdAt: t0,
            requestModelId: "model-real", requestScoped: true)
    ])
    verify(modelTotals(authoritative, "model-real") == UsageLedgerTotals(input: 70, output: 7)
           && modelTotals(authoritative, "model-latest").isEmpty,
           "in-blob request model beats a later row-level model snapshot")

    // A request-scoped row with no model id is measured but unattributable:
    // never charged to the run's single known model.
    let scopeNoModel = UsageLedgerPolicy.persistedUsage(from: [
        UsageLedgerPolicy.UsageLedgerAssistantRow(
            messageId: "msg-unknown", sessionId: "run-switch", parentSessionId: "P",
            modelId: nil, hasModelSnapshot: false,
            inputTokens: 7, outputTokens: 1, createdAt: t0,
            requestModelId: nil, requestScoped: true)
    ], knownModels: ["model-only"])
    verify(scopeNoModel.buckets.count == 1 && scopeNoModel.buckets[0].model == nil
           && scopeNoModel.buckets[0].inputTokens == 7,
           "request-scoped row without a model id stays unattributed instead of guessing")

    // Legacy rows (no in-blob id, no request flag) keep the previous behaviour.
    let legacySingle = UsageLedgerPolicy.persistedUsage(from: [
        UsageLedgerPolicy.UsageLedgerAssistantRow(
            messageId: "legacy-1", sessionId: "run-switch", parentSessionId: "P",
            modelId: "current", hasModelSnapshot: false,
            inputTokens: 40, outputTokens: 4, createdAt: t0)
    ], knownModels: ["model-only"])
    verify(modelTotals(legacySingle, "model-only") == UsageLedgerTotals(input: 40, output: 4)
           && modelTotals(legacySingle, "current").isEmpty,
           "legacy row without a snapshot still uses the one known model, not the session string")

    invariant([v2Entry("run-switch", usage: switched)], "mixed-model single turn")
}

if failed > 0 { exit(1) }
print("PASS: \(checks) persisted-usage ledger checks")
"""#

runSwiftHarness("r196-usage", "import Foundation\n" + ledgerPolicySource + "\n" + usageChild)

print("\n[5] Shipping WidgetSnapshot file/redaction policy executes")
let widgetChild = #"""
import Foundation

var checks = 0
var failed = 0
func verify(_ condition: Bool, _ label: String) {
    if condition { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}
let sample = WidgetSnapshot(
    generatedAt: 123_456,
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
let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("r196-widget-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }
do {
    let data = try JSONEncoder().encode(sample)
    let decoded = try JSONDecoder().decode(WidgetSnapshot.self, from: data)
    verify(decoded == sample, "snapshot round-trip keeps generatedAt, states and unfinished")
    verify(decoded.usageToday == nil, "legacy snapshots have no invented usage")
    let now = Date()
    let total = WidgetUsageTotal(dayStart: Calendar.current.startOfDay(for: now), tokens: 173)
    let withTotal = WidgetSnapshot(hideContent: sample.hideContent, recent: sample.recent,
                                   unfinished: sample.unfinished, usageToday: total)
    let roundTripped = try JSONDecoder().decode(WidgetSnapshot.self, from: JSONEncoder().encode(withTotal))
    verify(!decoded.hasSamePublishedContent(as: withTotal), "new usage invalidates snapshot dedupe")
    verify(roundTripped.redacted().usageToday?.currentTotal(at: now) == 173,
           "redaction retains only anonymous usage totals alongside redacted chats")
    let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now)!
    verify(roundTripped.usageToday?.currentTotal(at: tomorrow) == nil, "do not carry yesterday's usage over midnight")

    let refreshed = WidgetSnapshot(generatedAt: sample.generatedAt + 1, hideContent: sample.hideContent,
                                   recent: sample.recent, unfinished: sample.unfinished)
    verify(decoded.hasSamePublishedContent(as: refreshed),
           "content equality ignores generatedAt for throttled dedupe")
    let changedChat = WidgetSnapshot(generatedAt: refreshed.generatedAt, hideContent: refreshed.hideContent,
                                     recent: [sample.recent[0], WidgetChat(id: "s2", title: "T2", preview: "", previewLines: [],
                                                                          updatedAt: 90, pinned: false, folderId: nil,
                                                                          icon: "sparkles", running: true, unread: false)],
                                     unfinished: sample.unfinished)
    verify(!decoded.hasSamePublishedContent(as: changedChat), "running-state change invalidates dedupe")
    let changedUnfinished = WidgetSnapshot(generatedAt: refreshed.generatedAt, hideContent: refreshed.hideContent,
                                           recent: refreshed.recent, unfinished: [])
    verify(!decoded.hasSamePublishedContent(as: changedUnfinished), "unfinished change invalidates dedupe")
    let changedPrivacy = WidgetSnapshot(generatedAt: refreshed.generatedAt, hideContent: true,
                                        recent: refreshed.recent, unfinished: refreshed.unfinished)
    verify(!decoded.hasSamePublishedContent(as: changedPrivacy), "privacy flag change invalidates dedupe")

    let redacted = decoded.redacted()
    verify(redacted.hideContent && redacted.hideContent != decoded.hideContent,
           "redacted snapshot is marked hidden")
    verify(redacted.recent.allSatisfy { $0.preview.isEmpty && $0.previewLines.isEmpty },
           "redaction clears every preview and preview line")
    verify(redacted.recent[0].running && redacted.recent[0].unread && redacted.recent[0].title == "T1"
           && redacted.unfinished == decoded.unfinished && redacted.generatedAt == decoded.generatedAt,
           "redaction keeps titles, states, unfinished and timestamp")
    verify(redacted.redacted() == redacted, "redaction is idempotent")
    verify(!redacted.hasSamePublishedContent(as: decoded), "redacted and unredacted contents are not deduped together")

    let url = tempDir.appendingPathComponent("snapshot.json")
    try data.write(to: url)
    let loadedOff = WidgetSnapshotStore.load(from: url, hideContent: false)
    verify(loadedOff == sample, "explicit load with privacy off returns the raw snapshot")
    let loadedOn = WidgetSnapshotStore.load(from: url, hideContent: true)
    verify(loadedOn.hideContent && loadedOn.recent[0].preview.isEmpty
           && loadedOn.recent[0].running && loadedOn.recent[0].unread
           && loadedOn.unfinished == sample.unfinished,
           "explicit load with privacy on redacts previews in memory only")
    verify((try? Data(contentsOf: url)) == data,
           "reading with privacy on does not mutate the file on disk")
    verify(WidgetSnapshotStore.rawSnapshot(from: url) == sample,
           "raw snapshot decode is available for the disk-actor scrub")
    let scrubInput = WidgetSnapshotStore.redactedSnapshot(at: url)
    verify(scrubInput == redacted, "redactedSnapshot produces the exact redacted value")
    verify((try? Data(contentsOf: url)) == data, "redactedSnapshot is read-only")

    if let scrubInput {
        let scrubbedData = try JSONEncoder().encode(scrubInput)
        verify(scrubbedData.count > 0, "redacted snapshot encodes")
        try scrubbedData.write(to: url, options: .atomic)
        let rawAfter = WidgetSnapshotStore.rawSnapshot(from: url)
        verify(rawAfter == scrubInput && rawAfter?.hideContent == true
               && rawAfter!.recent.allSatisfy { $0.preview.isEmpty && $0.previewLines.isEmpty },
               "file scrubbed by the actor path contains no preview text")
        let loadedAfterOff = WidgetSnapshotStore.load(from: url, hideContent: false)
        verify(loadedAfterOff == scrubInput, "privacy-off load after scrub still has no previews")
    }

    let corrupt = tempDir.appendingPathComponent("corrupt.json")
    try Data("{not-json".utf8).write(to: corrupt)
    verify(WidgetSnapshotStore.redactedSnapshot(at: corrupt) == nil,
           "corrupt file yields nil so the actor removes it fail-closed")
    verify(WidgetSnapshotStore.load(from: corrupt, hideContent: false).recent.isEmpty,
           "corrupt file loads as empty snapshot")
    let missing = tempDir.appendingPathComponent("missing.json")
    verify(WidgetSnapshotStore.redactedSnapshot(at: missing) == nil, "missing file yields nil")
    let missingLoad = WidgetSnapshotStore.load(from: missing, hideContent: false)
    verify(missingLoad.hideContent && missingLoad.recent.isEmpty && missingLoad.unfinished.isEmpty,
           "missing file loads fail-closed as hidden empty snapshot")
} catch {
    verify(false, "widget file harness threw \(error)")
}

let partial = Data("{\"recent\":[{\"id\":\"a\",\"title\":\"Only title\",\"running\":true}]}".utf8)
if let partialSnapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: partial) {
    verify(partialSnapshot.hideContent, "missing privacy field defaults to hidden")
    verify(partialSnapshot.recent.count == 1 && partialSnapshot.recent[0].running
           && !partialSnapshot.recent[0].unread,
           "partial chat decodes running flag and defaults unread false")
    verify(partialSnapshot.unfinished.isEmpty, "missing unfinished list decodes empty")
} else {
    verify(false, "partial snapshot decode failed")
}

if failed > 0 { exit(1) }
print("PASS: \(checks) widget snapshot checks")
"""#

runSwiftHarness("r196-widget", "import Foundation\n" + snapshotSource + "\n" + widgetChild)

print("\n[6] Shipping ShareContactDonationPolicy executes hash/migration/revocation")
guard !soulPolicySource.isEmpty else {
    check("could not extract ShareContactDonationPolicy block", false)
    exit(1)
}
let soulChild = #"""
import Foundation

var checks = 0
var failed = 0
func verify(_ condition: Bool, _ label: String) {
    if condition { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}

// SHA-256 known vectors prove the pure implementation is real, not a stub.
verify(ShareContactDonationPolicy.sha256Hex("")
       == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", "SHA-256 empty vector")
verify(ShareContactDonationPolicy.sha256Hex("abc")
       == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 abc vector")
verify(ShareContactDonationPolicy.sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
       == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1", "SHA-256 multi-block vector")

let sigA = "SecretSoulName|🧠"
let hashA = ShareContactDonationPolicy.identityHash(signature: sigA)
let hashB = ShareContactDonationPolicy.identityHash(signature: "OtherSoul|🌙")
verify(hashA.count == 64 && hashA == hashA.lowercased()
       && hashA == ShareContactDonationPolicy.sha256Hex("minis.soul.identity.v2|" + sigA),
       "identity hash is deterministic domain-separated SHA-256")
verify(hashA == ShareContactDonationPolicy.identityHash(signature: sigA) && hashA != hashB,
       "same identity is stable across calls; different identity differs")
verify(!hashA.contains("SecretSoulName") && !hashA.contains("🧠"), "hash does not reveal the raw identity")
let idA = ShareContactDonationPolicy.identifier(forIdentityHash: hashA)
let idB = ShareContactDonationPolicy.identifier(forIdentityHash: hashB)
verify(idA.hasPrefix("minis.soul.share-contact.") && idA.hasSuffix(hashA) && idA != idB,
       "stable identifiers are namespaced per identity")
let legacyUUID = "minis.soul.share-contact." + UUID().uuidString
verify(ShareContactDonationPolicy.isOwnedIdentifier(idA), "hashed id is owned")
verify(ShareContactDonationPolicy.isOwnedIdentifier(legacyUUID), "legacy UUID id is owned")
verify(!ShareContactDonationPolicy.isOwnedIdentifier("other.contact.uuid"), "foreign contact id is rejected")
verify(!ShareContactDonationPolicy.isOwnedIdentifier("minis.soul.share-contact.xyz"), "malformed suffix is rejected")
verify(!ShareContactDonationPolicy.isOwnedIdentifier("minis.soul.share-contact." + String(repeating: "g", count: 64)),
       "non-hex suffix is rejected")
verify(!ShareContactDonationPolicy.isOwnedIdentifier("minis.soul.share-contact."), "empty suffix rejected")

// Legacy migration: plaintext signature only -> opaque revocable hash record.
let migratedLegacy = ShareContactDonationPolicy.migrate(records: [], legacySignature: sigA, legacyIdentifiers: [])
verify(migratedLegacy.count == 1 && migratedLegacy[0].identifier == idA
       && migratedLegacy[0].identityHash == hashA && migratedLegacy[0].isLegacy,
       "legacy untracked signature migrates to a stable hashed legacy record")
if let encoded = ShareContactDonationPolicy.encodeLedger(migratedLegacy),
   let json = String(data: encoded, encoding: .utf8) {
    verify(!json.contains("SecretSoulName") && !json.contains("🧠"),
           "serialized v2 ledger contains no plaintext name/icon")
} else {
    verify(false, "migrated ledger encodes")
}
verify(ShareContactDonationPolicy.migrate(records: migratedLegacy, legacySignature: sigA, legacyIdentifiers: []) == migratedLegacy,
       "legacy migration is idempotent")

// Old tracked UUIDs + foreign junk: keep owned ids, drop foreign without deleting it.
let migratedIds = ShareContactDonationPolicy.migrate(
    records: [], legacySignature: sigA,
    legacyIdentifiers: [legacyUUID, "other.contact.uuid", "minis.soul.share-contact.bad", idA, legacyUUID]
)
verify(migratedIds.count == 2 && migratedIds.contains(where: { $0.identifier == legacyUUID && !$0.isLegacy && $0.identityHash == nil })
       && migratedIds.contains(where: { $0.identifier == idA && $0.isLegacy && $0.identityHash == hashA }),
       "legacy id array migrates owned UUIDs/hashes once and drops foreign/malformed ids")

// Disabled legacy migration: exact owned identifiers only, no blanket delete.
let disabledLegacy = ShareContactDonationPolicy.plan(enabled: false, identityHash: hashA, records: migratedLegacy)
verify(disabledLegacy.deleteIdentifiers == [idA] && disabledLegacy.donation == nil,
       "disabling legacy migration deletes exactly the hashed owned identifier")
verify(disabledLegacy.records == migratedLegacy, "failed/pending deletion keeps the record for retry")
let clearedLegacy = ShareContactDonationPolicy.completeDeletion(records: disabledLegacy.records,
                                                               identifiers: disabledLegacy.deleteIdentifiers)
verify(clearedLegacy.isEmpty, "successful deletion clears the migrated record")

// Enabled: legacy record upgrades to active and donates the stable id.
let enabledLegacy = ShareContactDonationPolicy.plan(enabled: true, identityHash: hashA, records: migratedLegacy)
verify(enabledLegacy.records.count == 1 && !enabledLegacy.records[0].isLegacy
       && enabledLegacy.records[0].identityHash == hashA,
       "enabling upgrades the legacy record to active before hand-off")
verify(enabledLegacy.deleteIdentifiers.isEmpty, "upgrade never deletes the identifier it is about to donate under")
verify(enabledLegacy.donation == ShareContactDonationPolicy.Donation(identifier: idA, identityHash: hashA, isNew: true),
       "enabling legacy record donates the stable hashed identifier")

// Same identity already active: no repeat donation, no deletion.
let repeatPlan = ShareContactDonationPolicy.plan(enabled: true, identityHash: hashA, records: enabledLegacy.records)
verify(repeatPlan.donation == nil && repeatPlan.deleteIdentifiers.isEmpty && repeatPlan.records == enabledLegacy.records,
       "same active identity does not redonate or delete anything")

// Identity switch: donate new stable id, delete old exactly, keep both pending success.
let switchPlan = ShareContactDonationPolicy.plan(enabled: true, identityHash: hashB, records: enabledLegacy.records)
verify(switchPlan.donation == ShareContactDonationPolicy.Donation(identifier: idB, identityHash: hashB, isNew: true),
       "identity change donates the new stable identifier")
verify(switchPlan.deleteIdentifiers == [idA], "identity change deletes only the old stable identifier")
verify(Set(switchPlan.records.map(\.identifier)) == Set([idA, idB]) && switchPlan.records.contains(where: { $0.identifier == idB && !$0.isLegacy }),
       "new active record is persisted before hand-off while old awaits deletion")
let switched = ShareContactDonationPolicy.completeDeletion(records: switchPlan.records, identifiers: switchPlan.deleteIdentifiers)
verify(switched.count == 1 && switched[0].identifier == idB && !switched[0].isLegacy,
       "successful old deletion leaves only the new active record")
verify(ShareContactDonationPolicy.completeDeletion(records: switched, identifiers: ["other.contact.uuid", "minis.soul.share-contact.evil"]) == switched,
       "deletion completion ignores foreign/malformed identifiers")

// Disable active: exact id, retry keeps record on error.
let disableActive = ShareContactDonationPolicy.plan(enabled: false, identityHash: hashB, records: switched)
verify(disableActive.deleteIdentifiers == [idB] && disableActive.donation == nil
       && ShareContactDonationPolicy.completeDeletion(records: disableActive.records, identifiers: disableActive.deleteIdentifiers).isEmpty,
       "disabling deletes only the tracked active hashed identifier")

// Fresh donation hand-off failure removes only the newly recorded id.
let freshPlan = ShareContactDonationPolicy.plan(enabled: true, identityHash: hashA, records: [])
verify(freshPlan.donation?.isNew == true && freshPlan.records.map(\.identifier) == [idA],
       "fresh donation records its hashed id before donate")
let freshFailed = ShareContactDonationPolicy.donationFailed(records: freshPlan.records, identifier: idA, previous: [])
verify(freshFailed.isEmpty, "fresh donation failure forgets the new record for retry")

// Upgrade hand-off failure restores the prior legacy record without resurrecting deleted old ids.
let oldOther = ShareContactDonationPolicy.Record(identifier: legacyUUID, identityHash: nil, isLegacy: false)
let beforeFailure = [migratedLegacy[0], oldOther]
let upgradePlan = ShareContactDonationPolicy.plan(enabled: true, identityHash: hashA, records: beforeFailure)
verify(Set(upgradePlan.deleteIdentifiers) == Set([legacyUUID]), "upgrade schedules deletion of the old active id only")
// Simulate the other-id deletion completing before this donation fails.
let afterOtherDeleted = ShareContactDonationPolicy.completeDeletion(records: upgradePlan.records, identifiers: [legacyUUID])
let upgradeFailed = ShareContactDonationPolicy.donationFailed(records: afterOtherDeleted, identifier: idA, previous: beforeFailure)
verify(upgradeFailed == [migratedLegacy[0]], "failed upgrade restores the legacy record and never resurrects a deleted id")

// Invalid identity hash: no donation, no deletion on a guess.
let invalidPlan = ShareContactDonationPolicy.plan(enabled: true, identityHash: "not-a-hash", records: enabledLegacy.records)
verify(invalidPlan.donation == nil && invalidPlan.deleteIdentifiers.isEmpty && invalidPlan.records == enabledLegacy.records,
       "invalid identity hash never donates or deletes")
let invalidDisabled = ShareContactDonationPolicy.plan(enabled: false, identityHash: "", records: enabledLegacy.records)
verify(invalidDisabled.donation == nil && invalidDisabled.deleteIdentifiers.isEmpty,
       "invalid identity hash also blocks deletion guesses")

// Ledger codec is safe against corrupt data and filters foreign records.
let codecBack = ShareContactDonationPolicy.decodeLedger(ShareContactDonationPolicy.encodeLedger(switched))
verify(codecBack == switched, "opaque ledger round-trips")
let foreign = ShareContactDonationPolicy.Record(identifier: "other.contact.uuid", identityHash: hashA, isLegacy: false)
let encodedForeign = ShareContactDonationPolicy.decodeLedger(ShareContactDonationPolicy.encodeLedger([foreign] + switched))
verify(!encodedForeign.contains(where: { $0.identifier == "other.contact.uuid" }) && encodedForeign == switched,
       "foreign identifiers never survive ledger encode/decode")
verify(ShareContactDonationPolicy.decodeLedger(Data("{broken".utf8)).isEmpty, "corrupt ledger decodes empty without deleting")
verify(ShareContactDonationPolicy.decodeLedger(nil).isEmpty, "missing ledger decodes empty")

if failed > 0 { exit(1) }
print("PASS: \(checks) share-contact donation policy checks")
"""#

runSwiftHarness("r196-soul", "import Foundation\n" + soulPolicySource + "\n" + soulChild)

print("\n\(failures == 0 ? "R196N2WidgetSoulTests passed" : "R196N2WidgetSoulTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
