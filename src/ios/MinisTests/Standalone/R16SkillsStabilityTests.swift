#!/usr/bin/env swift
// [R16-skills-stability] Settings > Skills return-path stability contracts.
//
// R15 moved skill detail to a lazy sheet and snapshotted disk values, but the
// return path still ran a synchronous list reload during the sheet dismissal
// and rebuilt @Published skills with removeAll + append. R16 removes that
// pattern, moves SKILL.md / directory walks off the main actor, publishes once,
// coalesces refreshes and drops superseded generations.
//
// Evidence boundary: the R15 follow-up log set had no .ips and no crash-*.log,
// and no recorded >=2 s main-thread hang for the reported freeze. These checks
// pin the code-level fix, not a proven on-device crash stack.
//
// Run: swift R16SkillsStabilityTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}
/// Drops whole-line comments so absence checks do not trip over historical
/// explanations that quote the old calls.
func codeLines(_ text: String) -> String {
    text.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let store = readIOS("Agent/Session/SkillStore.swift")
let views = readIOS("Views/Skills/SkillsManagementView.swift")
check("SkillStore.swift and SkillsManagementView.swift were found", !store.isEmpty && !views.isEmpty)

// MARK: - 1. Pure model of the coalescing + generation gate
//
// Mirrors SkillStore.scheduleListRefresh/runListRefreshLoop:
//   start -> one worker, fresh generation
//   request while running -> bump generation, mark a rerun, no second worker
//   deliver -> publish only when the generation is current; then either finish
//              or rerun under the generation the merged request already bumped.

struct RefreshGate {
    private(set) var generation = 0
    private(set) var inFlight = false
    private(set) var refreshAgain = false
    private(set) var publishes = 0
    private(set) var applied: [[String]] = []
    enum Outcome: Equatable { case done(published: Bool), rerun(Int) }

    mutating func start() -> Int {
        precondition(!inFlight)
        inFlight = true
        refreshAgain = false
        generation += 1
        return generation
    }
    mutating func requestWhileRunning() {
        precondition(inFlight)
        refreshAgain = true
        generation += 1
    }
    mutating func deliver(gen: Int, result: [String]) -> Outcome {
        var published = false
        if gen == generation, applied.last != result {
            applied.append(result)
            publishes += 1
            published = true
        }
        guard refreshAgain else {
            inFlight = false
            return .done(published: published)
        }
        refreshAgain = false
        return .rerun(generation)
    }
}

print("\n[1] Refresh coalescing + generation token")
var gate = RefreshGate()
let gen1 = gate.start()
check("fresh refresh starts generation 1", gen1 == 1 && gate.inFlight)
gate.requestWhileRunning()
gate.requestWhileRunning()
check("requests during a refresh only bump the generation", gate.generation == 3 && gate.publishes == 0)
check("the superseded snapshot is dropped and asks for a rerun",
      gate.deliver(gen: gen1, result: ["a"]) == .rerun(3) && gate.publishes == 0)
check("the rerun publishes the current snapshot once",
      gate.deliver(gen: 3, result: ["a"]) == .done(published: true) && gate.publishes == 1)
check("the gate is idle after the rerun", !gate.inFlight)

var unchanged = RefreshGate()
let u1 = unchanged.start()
_ = unchanged.deliver(gen: u1, result: ["a"])
let u2 = unchanged.start()
check("an unchanged snapshot does not publish again",
      unchanged.deliver(gen: u2, result: ["a"]) == .done(published: false)
      && unchanged.publishes == 1 && unchanged.applied == [["a"]])

print("\n[2] Shipped SkillStore implements the gate")
check("generation and in-flight flags exist",
      store.contains("private var listGeneration: Int = 0")
      && store.contains("private var listRefreshInFlight = false")
      && store.contains("private var listRefreshAgain = false"))
let schedule = between(store, "private func scheduleListRefresh(reason: String) {",
                       "private func runListRefreshLoop(")
check("an in-flight request merges and bumps the generation",
      schedule.contains("if listRefreshInFlight {")
      && schedule.contains("listRefreshAgain = true")
      && schedule.contains("listGeneration &+= 1")
      && schedule.contains("CrashBreadcrumbs.record(\"skills.list.merge\""))
let loop = between(store, "private func runListRefreshLoop(", "/// Read through a short-lived")
check("the DB rows are read before background preparation",
      loop.contains("let dbPath = dbPath")
      && loop.contains("Task.detached(priority: .userInitiated) {")
      && loop.contains("guard let rows = SkillStore.readSkillRowSnapshots(dbPath: dbPath) else { return nil }")
      && loop.contains("SkillSnapshotWorker.prepare(rows: rows, skillsDir: skillsDir, rootfsSkillsDir: rootfs)"))
let detached = between(loop, "Task.detached(priority: .userInitiated) {", "}.value")
check("the detached closure captures values only, never the store", !detached.isEmpty && !detached.contains("self."))
check("only the current generation may publish",
      loop.contains("if generation == listGeneration {")
      && loop.contains("applyPreparation(preparation)"))
check("the loop clears in-flight on finish and reruns under the bumped generation",
      loop.contains("guard listRefreshAgain else {")
      && loop.contains("listRefreshInFlight = false")
      && loop.contains("generation = listGeneration"))
let apply = between(store, "private func applyPreparation(_ preparation: SkillPreparation) -> Bool {",
                    "/// Pure predicate so the mass-prune guard can be tested")
check("the list is published with one conditional assignment",
      apply.contains("let changed = next != skills")
      && apply.contains("skills = next")
      && !apply.contains("skills.append("))
check("the removeAll-then-append refresh is gone", !store.contains("skills.removeAll()"))
let load = between(store, "private func loadSkills() {", "// MARK: - Rootfs Sync")
check("the synchronous launch/rescan path shares the same rebuild", load.contains("applyPreparation(preparation)"))

print("\n[3] Background worker and thread-safety boundary")
let worker = between(store, "enum SkillSnapshotWorker {", "@MainActor\nfinal class SkillStore")
check("the worker is value-in/value-out and has no SQLite access",
      !worker.isEmpty && worker.contains("static func prepare(rows: [SkillRowSnapshot]")
      && worker.contains("SkillStore.readSkillContent(in: entry)")
      && !worker.contains("sqlite3_"))
check("the worker carries raw SKILL.md text back to the MainActor for parsing",
      store.contains("struct SkillRowRead: Sendable") && store.contains("let content: String?")
      && worker.contains("SkillRowRead(row: row, content: content, contentSource: .library)"))
check("crossing values are declared Sendable",
      store.contains("struct Skill: Identifiable, Equatable, Sendable")
      && store.contains("struct SkillPreparation: Sendable")
      && store.contains("struct SkillDiskDetail: Equatable, Sendable"))
check("SKILL.md reads and the orphan scan happen inside the background worker",
      worker.contains("static func prepare(") && worker.contains("contentsOfDirectory(")
      && worker.contains("read(row: row, skillsDir: skillsDir, rootfsSkillsDir: rootfsSkillsDir)"))
check("the detail walk is bounded and reports truncation",
      worker.contains("static let maxDetailFiles = 500")
      && worker.contains("static let maxDetailDepth = 8")
      && worker.contains("truncated = true"))

print("\n[4] List lifecycle and detail snapshot")
let list = between(views, "struct SkillsManagementView: View {", "private func forceSyncAllSkills()")
let listCode = codeLines(list)
check("the list refreshes once per appearance via the async path",
      list.contains("@State private var didRunInitialRefresh = false")
      && list.contains("guard !didRunInitialRefresh else { return }")
      && list.contains("store.reload(reason: \"list.appear\")"))
check("the view never calls the removed synchronous reload", !listCode.contains("store.reload()"))
check("detail is pushed via the outer Settings stack, not a nested sheet",
      !list.contains("selectedSkillForDetail")
      && list.contains("var onOpenSkill: ((String) -> Void)? = nil")
      && list.contains("if let onOpenSkill { onOpenSkill(skill.id) }"))
check("returning to the list cannot trigger a modal-dismiss reload",
      list.contains("guard !didRunInitialRefresh else { return }")
      && !between(list, "ForEach(filteredSkills) { skill in", ".onDelete { offsets in").contains("store.reload"))
check("the skills browser still refreshes asynchronously on dismissal",
      list.contains("store.reload(reason: \"browser.dismiss\")"))
check("row tap breadcrumbs use only a hash of the skill id",
      listCode.contains("CrashBreadcrumbs.record(\"skills.row.tap\",")
      && listCode.contains("detail: \"id=\\(CrashBreadcrumbs.hash8(skill.id))\"")
      && !listCode.contains("skills.row.tap\\(skill.name)"))

let detail = between(views, "struct SkillDetailView: View {", "// MARK: - Skill File Detail View")
let body = between(detail, "    var body: some View {", "    private func usageFrequencyLabel(")
check("detail holds one snapshot value instead of four independent fields",
      detail.contains("@State private var snapshot: SkillDetailSnapshot = .empty")
      && detail.contains("@State private var snapshotGeneration = 0")
      && !detail.contains("@State private var latestFileModDate: Date?"))
check("the detail body reads only the snapshot for disk and usage values",
      !body.isEmpty
      && body.contains("snapshot.disk.latestModDate")
      && body.contains("snapshot.usageFrequency")
      && body.contains("snapshot.bodyPreview")
      && body.contains("ForEach(snapshot.disk.files, id: \\.self)")
      && !body.contains("store.listSkillFiles(")
      && !body.contains("store.usageFrequency(")
      && !body.contains("FileManager.default.enumerator("))
let reload = between(detail, "private func reloadDetailSnapshot() {", "/// First 5 non-empty lines of the skill body")
check("the disk half is read on a background task",
      reload.contains("Task.detached(priority: .userInitiated)")
      && reload.contains("SkillSnapshotWorker.readDiskDetail(libraryDir: directories.library,"))
check("a superseded detail snapshot is dropped by generation",
      reload.contains("guard generation == snapshotGeneration else {")
      && reload.contains("CrashBreadcrumbs.record(\"skills.detail.snapshot.stale\","))
check("the detail snapshot lands as one conditional assignment",
      reload.contains("if next != snapshot { snapshot = next }")
      && reload.components(separatedBy: "snapshot = ").count - 1 == 2)
check("detail appear/hide and snapshot phases are breadcrumbed",
      detail.contains("CrashBreadcrumbs.record(\"skills.detail.appear\",")
      && detail.contains("CrashBreadcrumbs.record(\"skills.detail.hide\",")
      && detail.contains("CrashBreadcrumbs.record(\"skills.detail.snapshot.start\",")
      && detail.contains("CrashBreadcrumbs.record(\"skills.detail.snapshot.end\",")
      && detail.contains(".onDisappear {"))
check("the old synchronous directory helpers are gone",
      !detail.contains("private static func latestFileModificationDate("))

print("\n[5] R15 interactions preserved")
let row = between(list, "ForEach(filteredSkills) { skill in", ".onDelete { offsets in")
let rowCode = codeLines(row)
check("row detail is still a Button selecting the outer navigation route",
      row.contains("Button {")
      && row.contains("if let onOpenSkill { onOpenSkill(skill.id) }")
      && row.contains("} label: {")
      && !rowCode.contains("NavigationLink"))
check("the enable Toggle stays a sibling and writes through the store",
      row.contains("Toggle(AppLocalized(\"\"), isOn: Binding(")
      && row.contains("set: { store.setEnabled(skill.id, enabled: $0) }"))
check("file rows route by path; the detail refreshes when popping back after editing",
      body.contains("onOpenFile(relativePath)")
      && body.contains(".onAppear {\n            refreshUpdatedAgo()")
      && body.contains("reloadDetailSnapshot()\n        }\n        .onDisappear")
      && !body.contains("readSkillFile("))
check("the pushed detail uses native Back instead of a duplicate Done button",
      !detail.contains("onDone") && !detail.contains(".navigationBarBackButtonHidden")
      && detail.contains("pendingDelete = skill")
      && detail.contains("presenting: pendingDelete")
      && detail.contains("try store.deleteSkill(target)\n                    presentationMode.wrappedValue.dismiss()\n                } catch {")
      && detail.contains("updateError = error.localizedDescription"))

let swipe = between(list, ".onDelete { offsets in", ".compatAlert(AppLocalized(\"Delete Skill\")")
check("a swipe captures the displayed skill and only confirmation deletes it",
      list.contains("let filteredSkills = self.filteredSkills")
      && swipe.contains("filteredSkills.indices.contains(index)")
      && swipe.contains("pendingDelete = filteredSkills[index]") && !swipe.contains("deleteSkill(")
      && list.contains("presenting: pendingDelete") && list.contains("try store.deleteSkill(target)"))
let deletion = between(store, "func deleteSkill(_ target: Skill) throws", "func applyRemoteDeletion(")
let beforeCommit = between(deletion, "let skillId = target.id", "sqlite3_exec(db, \"COMMIT\"")
let afterCommit = between(deletion, "listGeneration &+= 1", "operation: \"delete\"")
check("stale or failed skill deletion cannot publish or enqueue a tombstone",
      beforeCommit.contains("skills.first(where: { $0.id == skillId }) == target")
      && beforeCommit.contains("guard dbDeleteSkill(id: skillId)")
      && beforeCommit.contains("try fm.moveItem(at: directory, to: held)")
      && !beforeCommit.contains("removeItem(at:")
      && deletion.contains("try fm.moveItem(at: item.held, to: item.original)")
      && !beforeCommit.contains("skills.removeAll") && !beforeCommit.contains("markDirty(")
      && deletion.contains("sqlite3_exec(db, \"ROLLBACK\", nil, nil, nil)\n            for item in staged.reversed()")
      && afterCommit.contains("skills.removeAll") && afterCommit.contains("markDirty("))
let memory = readIOS("Views/Settings/MemoryManagementView.swift")
let memorySwipe = between(memory, ".onDelete { offsets in", ".alert(")
check("memory swipe preserves global protection and checks the confirmed file again",
      memorySwipe.contains("let file = displayedFiles[index]") && memorySwipe.contains("guard file.canDelete")
      && memorySwipe.contains("pendingDelete = file") && !memorySwipe.contains("deleteFile(")
      && memory.contains("presenting: pendingDelete") && memory.contains("!isGlobal && revision != nil")
      && memory.contains("name.caseInsensitiveCompare(\"GLOBAL.md\") != .orderedSame")
      && memory.contains("$0.name == name && $0.canDelete && $0.revision == revision")
      && memory.contains("guard MemoryFileItem.Revision(info) == revision else { return false }"))

print("\n[6] Circuit breaker predicate")
func tripped(_ storageReady: Bool, _ total: Int, _ missing: Int) -> Bool {
    if !storageReady { return true }
    return total >= 3 && missing >= 3 && (Double(missing) / Double(total) >= 0.40)
}
check("the production predicate keeps the >=3 and 40 percent thresholds",
      store.contains("return totalCustom >= 3")
      && store.contains("&& missingCustom >= 3")
      && store.contains(">= 0.40"))
check("storage unready always trips", tripped(false, 0, 0))
check("healthy library does not trip", !tripped(true, 10, 0))
check("all missing custom skills trip", tripped(true, 4, 4))
check("two missing of four does not trip the >=3 floor", !tripped(true, 4, 2))
check("three missing of four trips", tripped(true, 4, 3))

print("\n[7] R15 contract file updated in step")
let r15 = readIOS("MinisTests/Standalone/R15SkillsFreezeTests.swift")
check("R15SkillsFreezeTests pins the single-snapshot detail state",
      r15.contains("@State private var snapshot: SkillDetailSnapshot = .empty"))
check("R15SkillsFreezeTests no longer pins the removed four fields",
      !r15.contains("@State private var latestFileModDate: Date?"))
check("R15SkillsFreezeTests expects the async browser refresh",
      r15.contains("store.reload(reason: \\\"browser.dismiss\\\")"))

print("")
if failures > 0 {
    print("R16SkillsStabilityTests FAILED (\(failures))")
    exit(1)
}
print("R16SkillsStabilityTests passed")
