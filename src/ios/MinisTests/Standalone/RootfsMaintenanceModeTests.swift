#!/usr/bin/env swift
// [T-rootfs-maintenance-mode] A one-shot request lets the user cold-relaunch
// into a process where no iSH kernel has been mounted yet. The kernel has no
// supported in-process shutdown, so these tests pin both the gate and the fact
// that every RootFS destructive guard remains in the production manager.
//
// Run: swift src/ios/MinisTests/Standalone/RootfsMaintenanceModeTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repoRoot = ios.deletingLastPathComponent().deletingLastPathComponent()
func read(_ path: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
func repoSource(_ path: String) -> String {
    (try? String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
let manager = read("iSH/RootfsManager.swift")
let app = read("MinisApp.swift")
let content = read("Views/ContentView/ContentView.swift")
let navigation = read("Views/ContentView/ContentView+Navigation.swift")
let chatBoot = read("Agent/Chat/AIChatViewModel+Misc.swift")
let terminal = read("Views/Rootfs/ISHTerminalView.swift")
let rootfsView = read("Views/Rootfs/RootfsManagementView.swift")
let lifecycle = read("Agent/Chat/ChatLifecycleSupport.swift")
let backupRun = read("Agent/Backup/BackupRunController.swift")
let bootThread = read("iSH/KernelBootThread.swift")
let scheduler = read("Agent/Jobs/ScheduledJobRunner.swift")
let jobRegistry = read("Agent/Jobs/AgentJobRegistry.swift")
let pendingShare = read("Views/ContentView/ContentView+PendingShare.swift")
let appDelegate = read("AppDelegate.swift")
let urlRouter = read("Shared/ExternalURLOpenRouter.swift")
let anthropicAdapter = repoSource("deps/spm/SwiftAnthropic/Sources/Anthropic/Private/Networking/URLSessionHTTPClientAdapter.swift")
let localizationData = (try? Data(contentsOf: ios.appendingPathComponent("Localizable.xcstrings"))) ?? Data()
let localization = (try? JSONSerialization.jsonObject(with: localizationData)) as? [String: Any] ?? [:]
let localizedStrings = localization["strings"] as? [String: Any] ?? [:]

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "PASS \(label)" : "FAIL \(label)")
    if !ok { failures += 1 }
}

check("the maintenance request is a one-shot timestamp with a bounded TTL",
      manager.contains("rootfs.maintenance.nextLaunchAt")
        && manager.contains("requestTTL: TimeInterval = 10 * 60")
        && manager.contains("defaults.removeObject(forKey: Self.requestKey)")
        && manager.contains("requestedAt <= current && current - requestedAt < requestTTL")
        && manager.contains("launchRequestConsumed"))
check("active maintenance state is process-local and lock-protected",
      manager.contains("final class RootfsMaintenanceState: @unchecked Sendable")
        && manager.contains("private let lock = NSLock()")
        && manager.contains("func exit()")
        && manager.contains("setActive(false)"))
check("startup consumes the request before the first scene is built",
      app.contains("RootfsMaintenanceState.shared.consumeRequestAtLaunch()")
        && app.range(of: "RootfsMaintenanceState.shared.consumeRequestAtLaunch()")!.lowerBound
            < app.range(of: "var body: some Scene")!.lowerBound)
check("maintenance landing screen bypasses automatic session boot",
      content.contains("if rootfsMaintenance.isActive {\n                    rootfsMaintenanceHome")
        && content.contains("@ObservedObject private var rootfsMaintenance = RootfsMaintenanceGate.shared")
        && content.contains("activeToolSheet = .rootfsManagement"))
check("normal auto/last/new session startup is skipped during maintenance",
      content.contains("guard !rootfsMaintenance.isActive else {\n                shareLog.info(\"[RootFS Maintenance] skipping launch-session selection\")")
        && content.contains("switch launchScreen"))
check("row, New Chat, deep-link, and intent navigation are blocked",
      navigation.components(separatedBy: "RootfsMaintenanceGate.shared.isActive").count - 1 >= 3
        && content.contains("guard !rootfsMaintenance.isActive else")
        && content.contains("NotificationNavigationStore.shared.takePending()"))
let chatBootWork = chatBoot.components(separatedBy: "KernelBootThread.perform(work: {").last ?? ""
check("chat boot rejects maintenance from the gate while holding lifecycle lock",
       chatBoot.components(separatedBy: "RootfsMaintenanceState.shared.isActive").count - 1 >= 2
        && chatBootWork.contains("RootfsManager.shared.withLifecycleLock {")
        && chatBootWork.contains("guard !RootfsMaintenanceState.shared.isActive else")
        && chatBootWork.contains("return .retryable(\"maintenance\")"))
let terminalBootWork = terminal.components(separatedBy: "KernelBootThread.perform(work: {").last ?? ""
check("terminal boot rejects maintenance before kernel use and inside the lock",
       terminal.components(separatedBy: "RootfsMaintenanceState.shared.isActive").count - 1 >= 2
        && terminalBootWork.contains("RootfsManager.shared.withLifecycleLock {")
        && terminalBootWork.contains("guard !RootfsMaintenanceState.shared.isActive else")
        && terminalBootWork.contains("return .retryable(\"maintenance\")"))
check("AOJIT maintenance race is retryable rather than a cached permanent boot failure",
       bootThread.contains("case retryable(String)")
         && bootThread.contains("if case .retryable = result")
         && bootThread.contains("workInFlight = false")
         && bootThread.contains("pendingWork = work")
         && read("iSH/KernelAutoBoot.swift").contains("return .retryable(\"maintenance\")"))
check("retryable chat boot returns to the cold-start state",
       chatBoot.contains("case .retryable:") && chatBoot.contains("kernelStatus = .notBooted"))
check("the in-process unboot safety barrier is unchanged",
      [manager, chatBoot, terminal].joined().contains("guard !ISHKernel.shared.isBooted, !didResetWhileBooted")
        && !manager.contains("func shutdownKernel")
        && !manager.contains("_isBooted = NO"))
// The fourth pass removed the "prepare maintenance restart" button (the user
// could not tell what it did). Its guards are what actually protect the data,
// so they moved to the one place that arms the queue rather than disappearing
// with the button: queuing now refuses while a session, a backup or another
// RootFS operation is still running.
check("maintenance entry refuses active sessions, backups, and RootFS work",
      rootfsView.contains("SessionActivityTracker.shared.busySessions.isEmpty")
        && rootfsView.contains("!BackupRunController.shared.isRunning")
        && rootfsView.contains("!isProcessing")
        && lifecycle.contains("@Published private(set) var busySessions")
        && backupRun.contains("var isRunning: Bool")
        && bootThread.contains("static var isRunning: Bool"))
check("the maintenance page keeps RootFS operations and offers a safe exit",
      rootfsView.contains("if rootfsMaintenance.isActive")
        && rootfsView.contains("rootfsMaintenance.exit()")
        // Queuing an operation is the maintenance entry point that remains; it
        // must still arm the gate the page above reads.
        && rootfsView.contains("RootfsMaintenanceState.shared.requestForNextLaunch()"))
check("no crash-loop flag or launchScreen preference is modified by maintenance",
      !manager.contains("crashLoop_triggered")
        && !content.contains("launchScreen = 3")
        && !app.contains("RootfsMaintenanceGate.shared.*CrashReporter"))
check("scheduled timers and their fire paths remain dormant during maintenance",
      scheduler.contains("guard !RootfsMaintenanceState.shared.isActive else")
        && scheduler.contains("leaving schedule dormant until next launch")
        && scheduler.contains("refusing scheduled fire")
        && jobRegistry.contains("rearmEnabledJobsAfterMaintenance()"))
check("pending share and external URL intents are preserved until maintenance exits",
      pendingShare.contains("guard !RootfsMaintenanceGate.shared.isActive else")
        && pendingShare.contains("pending share kept untouched")
        && manager.contains("deferExternalURL(_ url: URL)")
        && manager.contains("takeDeferredExternalURLs()")
        // [T-r18-c1-url-router] Cold/warm scene URLs now enter the shared
        // router, which holds them in one FIFO while maintenance is active.
        && appDelegate.contains("ExternalURLOpenRouter.shared.receive(url, source: source)")
        && urlRouter.contains("RootfsMaintenanceState.shared.isActive"))
check("deferred URLs replay only after explicit maintenance exit",
      app.contains("publisher(for: .rootfsMaintenanceExited)")
        && app.contains("ExternalURLOpenRouter.shared.replayIfPossible()")
        && urlRouter.contains("func replayIfPossible()")
        && content.contains("shareCoordinator.checkForPendingShare()")
        && content.contains("rearmEnabledJobsAfterMaintenance()"))
check("Anthropic stream open is also cancellation-aware",
      anthropicAdapter.contains("func waitForResponse() async throws -> HTTPURLResponse {")
        && anthropicAdapter.contains("} onCancel: {")
        && anthropicAdapter.contains("session?.invalidateAndCancel()"))
let maintenanceKeys = [
    "RootFS Documents is not a real directory; installation stopped without changing it.",
    "RootFS is not installed. Install it first.",
    "RootFS Maintenance Mode",
    "Linux is not running. Reset, backup, restore, or install RootFS now. After Reset & Backup, install RootFS before restoring the saved /root data.",
    "Exit Maintenance Mode",
    "Prepare Maintenance Restart",
    "Prepare maintenance restart?",
    "Maintenance restart is ready. Force-quit Minis, then reopen it within 10 minutes.",
    "RootFS maintenance mode is active. Exit it before opening a chat."
]
func translated(_ key: String, _ locale: String) -> Bool {
    let row = localizedStrings[key] as? [String: Any]
    let locs = row?["localizations"] as? [String: Any]
    let entry = locs?[locale] as? [String: Any]
    let unit = entry?["stringUnit"] as? [String: Any]
    return unit?["state"] as? String == "translated" && unit?["value"] as? String != nil
}
check("all RootFS maintenance strings are translated into English and both Chinese locales",
      maintenanceKeys.allSatisfy { translated($0, "en") && translated($0, "zh-Hans") && translated($0, "zh-Hant") })

exit(failures == 0 ? 0 : 1)
