#!/usr/bin/env swift
// Read the shipping schedule editor, registry and runner. Exercise the actual
// edit method and calendar calculator in isolation; no network, UI or model.
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ relative: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
}
func section(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else {
        fatalError("Missing source anchor: \(start)")
    }
    return String(text[a.lowerBound..<b.lowerBound])
}
let manager = try read("Views/Settings/ScheduledTasksSettingsView.swift")
let home = try read("Views/ContentView/ContentView+SidebarToolbar.swift")
let registry = try read("Agent/Jobs/AgentJobRegistry.swift")
let runner = try read("Agent/Jobs/ScheduledJobRunner.swift")
func check(_ text: String, _ needle: String) {
    guard text.contains(needle) else { fatalError("Missing schedule contract: \(needle)") }
}
check(home, "if !isSelecting && homeSchedulesEnabled")
check(home, "ScheduledHomeClock()")
let toolsPage = try read("Views/Settings/ToolsSettingsView.swift")
let scheduledCard = section(toolsPage, "if scheduledEnabled {", "} footer: {")
let enabledRows = section(scheduledCard, "showScheduledTasks = true", "BurnSettingsView()")
check(enabledRows, "All Scheduled Tasks")
check(enabledRows, "ScheduleWakeSettings()")
check(scheduledCard, "BurnSettingsView()")
check(manager, ".font(.system(size: 18, weight: .regular))")
check(manager, ".frame(width: 24, height: 24)")
check(manager, "registry.enabledScheduleCount")
check(registry, "job.origin == .cli && job.trigger != .immediate && job.isEnabled")
check(manager, "!target.isChild")
check(manager, "filter { !$0.isChild }")
check(manager, "ScheduledJobRunner.arm(created, firstFireAt: first)")
check(manager, "ScheduledJobRunner.runNow(job, expectedRun: expected)")
check(manager, ".buttonStyle(.borderless)")
check(manager, "@State private var wakeSettingsPresented = false")
check(manager, "Button { wakeSettingsPresented = true } label:")
check(manager, ".sheet(isPresented: $wakeSettingsPresented)")
let wakeSheet = section(manager, ".sheet(isPresented: $wakeSettingsPresented) {", ".alert(")
let compactWakeSheet = wakeSheet.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
check(compactWakeSheet, "CompatNavigationStack { ScheduleWakeSettings()")
check(manager, "let timelinePaused = jobs.isEmpty || panel != nil || wakeSettingsPresented")
check(manager, "|| !listIsVisible || scenePhase != .active")
check(manager, "TimelineView(ScheduledListTimelineSchedule(isPaused: timelinePaused))")
check(manager, "func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date>")
check(manager, "guard !isPaused else { return AnySequence([startDate]) }")
check(wakeSheet, "Button(AppLocalized(\"Done\")) { wakeSettingsPresented = false }")
check(manager, "private func list(_ jobs: [AgentJob], at date: Date)")
precondition(!manager.contains("while !Task.isCancelled"))
precondition(!manager.contains("@State private var now = Date()"))
precondition(!manager.contains("now = Date()"))
precondition(!manager.contains("NavigationLink(destination: ScheduleWakeSettings())"))
check(manager, "registry.job(id: job.id) === job, !ScheduleEditor.busy(job)")
check(manager, "registry.remove(jobId: job.id)")
check(manager, "guard !Self.busy(job), registry.reviseSchedule(")
check(manager, "let first = expectedNext ??")
check(runner, "if let old = job.nextFireAt { cancelInsurance(job, plannedAt: old) }")
check(runner, "if job.fireInFlight && !preclaimed {")
check(runner, "while job.fireInFlight {")
check(runner, "guard mayDeliver(job) else { return }\n                arm(job, firstFireAt: firstFireAt)")
check(manager, "if !expectedEnabled, case .cron(let h, let m, let days, let start, let end) = job.trigger")
check(runner, "guard mayDeliver(job), vm.sessionId == session.id")
check(runner, "guard mayDeliver(job), vm.sessionId == sid")
check(runner, "guard mayDeliver(job), AgentToolSwitch.agents.isEnabled, child.sessionId == session.id")
check(runner, "SessionModelBinding(sessionId: session.id, primarySource: source)")
check(runner, ".group(groupId: gid, resolvedEntryId: e.id)")
check(runner, "guard !Task.isCancelled, job.isEnabled else { return }")
check(registry, "if case .cron = job.trigger { job.pausedFireDelay = nil }")

let edit = section(registry, "    func reviseSchedule(", "    func job(label:")
let cron = section(runner, "    nonisolated static func nextCronDate(", "    /// \"30m\"")
let types = section(registry, "enum AgentJobOrigin:", "/// One registered job")
let harness = "import Foundation\n" + types + #"""
final class AgentJob {
    let id = "edit"
    var label: String? = "old", title = "old", prompt: String? = "before"
    var trigger = AgentJobTrigger.once(after: 60), target = AgentJobTarget.new
    var origin = AgentJobOrigin.cli, state = AgentJobState.pending
    var isEnabled = true, fireInFlight = false
    var remaining: Int?, pausedFireDelay: TimeInterval?, nextFireAt: Date?, presetToolCall: String?
}
enum AgentToolSwitch { static var scheduled = AgentToolSwitchValue() }
struct AgentToolSwitchValue { var isEnabled = true }
struct RootfsMaintenanceState { static var shared = RootfsMaintenanceState(); var isActive = false }
enum ScheduledTaskDetailStore { static func isProcessingNow(_ job: AgentJob) -> Bool { false } }
struct Publisher { func send() {} }
enum ScheduledJobRunner {
    static var armed = 0, queued = false
    static let maxDurationSeconds: Double = 315360000
    static func isQueuedNow(_ job: AgentJob) -> Bool { queued }
    static func runsDone(_ job: AgentJob) -> Int { 2 }
    static func arm(_ job: AgentJob, firstFireAt: Date) { armed += 1; job.nextFireAt = firstFireAt }
"""# + "\n" + cron + "\n}\n" + #"""
final class Registry {
    var jobs: [String: AgentJob] = [:]
    let objectWillChange = Publisher()
"""# + "\n" + edit + "\n}\n" + #"""
let r = Registry(), job = AgentJob()
r.jobs[job.id] = job
let first = Date().addingTimeInterval(600)
func edit(_ expected: Int = 2, _ total: Int = 5) -> Bool {
    r.reviseSchedule(job, expectedRun: expected, expectedEnabled: job.isEnabled, expectedNext: job.nextFireAt,
                     title: "updated", prompt: "after", trigger: .loop(interval: 120, count: total), first: first, adjustSchedule: true)
}
precondition(!edit(1) && !edit(2, 2))
job.fireInFlight = true; precondition(!edit()); job.fireInFlight = false
ScheduledJobRunner.queued = true; precondition(!edit()); ScheduledJobRunner.queued = false
AgentToolSwitch.scheduled.isEnabled = false; precondition(!edit()); AgentToolSwitch.scheduled.isEnabled = true
job.state = .running; precondition(!edit()); job.state = .pending
r.jobs[job.id] = AgentJob(); precondition(!edit()); r.jobs[job.id] = job
precondition(job.title == "old" && job.prompt == "before" && ScheduledJobRunner.armed == 0)
job.isEnabled = false; precondition(edit())
precondition(job.remaining == 3 && job.pausedFireDelay != nil && !job.isEnabled && ScheduledJobRunner.armed == 0)
job.isEnabled = true; precondition(edit())
precondition(r.jobs[job.id] === job && job.title == "updated" && job.prompt == "after" && job.nextFireAt == first && ScheduledJobRunner.armed == 1)
let cal = Calendar.current
let monday = cal.nextDate(after: Date(), matching: DateComponents(hour: 8, minute: 0, second: 0, weekday: 2), matchingPolicy: .nextTime)!
let tuesday = cal.date(byAdding: .day, value: 1, to: monday)!
let due = ScheduledJobRunner.nextCronDate(hour: 8, minute: 0, days: [2], start: nil, end: nil, from: tuesday)
precondition(due == cal.date(byAdding: .day, value: 7, to: monday))
precondition(ScheduledJobRunner.nextCronDate(hour: 8, minute: 0, days: [2], start: nil, end: tuesday, from: tuesday) == nil)
print("PASS schedule editing, stale and busy guards, counters, calendar bounds")
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("schedule-\(UUID().uuidString).swift")
try harness.write(to: tmp, atomically: true, encoding: .utf8)
defer { try? FileManager.default.removeItem(at: tmp) }
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["swift", tmp.path]
try process.run()
process.waitUntilExit()
exit(process.terminationStatus)
