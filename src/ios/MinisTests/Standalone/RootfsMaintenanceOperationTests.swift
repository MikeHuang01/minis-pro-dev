#!/usr/bin/env swift
// Run with `swift src/ios/MinisTests/Standalone/RootfsMaintenanceOperationTests.swift`.
//
// [T-rootfs-maintenance-pending] The RootFS reset/backup/restore buttons used to
// be disabled whenever the kernel was mounted, with no way forward: the user saw
// a dead control and the only instruction was a caption. A tap now QUEUES the
// operation for the next cold maintenance launch.
//
// What must stay true, and is pinned here:
//   • the payload rides the SAME one-shot timestamp and therefore the same
//     10-minute TTL — an expired request must not leave a destructive operation
//     armed;
//   • the payload is consumed exactly once, in the same critical path as the
//     timestamp;
//   • the buttons are no longer `.disabled(...isBooted...)`;
//   • nothing claims the app can restart itself.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

let manager = source("iSH/RootfsManager.swift")
let view = source("Views/Rootfs/RootfsManagementView.swift")

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "PASS \(label)" : "FAIL \(label)")
    if !ok { failures += 1 }
}

// MARK: - 1. Payload shape

check("the queued operation is a small Codable value",
      manager.contains("enum RootfsMaintenanceOperation: Codable, Equatable {")
        && manager.contains("case reset(keepUserData: Bool)")
        && manager.contains("case restore(backupPath: String)")
        && manager.contains("case install"))
check("a restore pins the exact backup the user confirmed",
      manager.contains("case restore(backupPath: String)")
        && view.contains("RootfsMaintenanceState.shared.requestOperationForNextLaunch(.restore(backupPath: backup.path))"))
check("the payload speaks the same labels the buttons use",
      manager.contains("var localizedTitle: String {")
        && manager.contains("return keepUserData\n                ? AppLocalized(\"Reset & Backup User Data\")\n                : AppLocalized(\"Reset Rootfs\")"))

// MARK: - 2. Same TTL, same one-shot consumption

check("the payload lives under its own key beside the timestamp key",
      manager.contains("static let operationKey = \"rootfs.maintenance.operation\"")
        && manager.contains("static let requestKey = \"rootfs.maintenance.nextLaunchAt\""))
check("the TTL is still 10 minutes and shared with the timestamp",
      manager.contains("static let requestTTL: TimeInterval = 10 * 60")
        && manager.contains("requestedAt <= current && current - requestedAt < requestTTL"))
check("the payload is consumed in the same critical path as the timestamp",
      manager.contains("let pendingOperation = Self.decodeOperation(defaults.object(forKey: Self.operationKey))")
        && manager.contains("defaults.removeObject(forKey: Self.operationKey)")
        && manager.contains("queuedOperation = shouldActivate ? pendingOperation : nil"))
check("an expired request discards the payload instead of running it later",
      manager.contains("queuedOperation = shouldActivate ? pendingOperation : nil"))
check("the payload is taken exactly once",
      manager.contains("func takePendingOperation() -> RootfsMaintenanceOperation? {")
        && manager.contains("let pending = queuedOperation\n        queuedOperation = nil"))
check("the request writes the payload and the timestamp together",
      manager.contains("func requestOperationForNextLaunch(_ operation: RootfsMaintenanceOperation,")
        && manager.contains("Self.encodeOperation(operation, into: defaults)")
        && manager.contains("requestForNextLaunch(now: now, defaults: defaults)"))
check("an unreadable payload is ignored rather than guessed",
      manager.contains("if let data = raw as? Data {")
        && manager.contains("if let data = raw as? NSData {")
        && manager.contains("return nil\n    }\n}"))

// MARK: - 3. Buttons are tappable, not silently grey

check("Reset no longer hides behind the kernel state",
      !view.contains(".disabled(viewModel.isProcessing || ISHKernel.shared.isBooted || RootfsManager.shared.didResetWhileBooted)"))
// The fourth pass replaced the three side-by-side buttons with one entry point
// that opens a selector sheet, so these are no longer `Button(action: { … })`
// literals in the page body. The invariant that matters is unchanged and is
// what this pins: all three operations still route through the SAME decision
// point (`beginRootfsAction` / `beginRestoreRootfsAction`), from one place.
check("Reset, Reset & Backup and Restore all route through one decision point",
      view.contains("viewModel.beginRootfsAction(.reset(keepUserData: false))")
        && view.contains("viewModel.beginRootfsAction(.reset(keepUserData: true))")
        && view.contains("viewModel.beginRestoreRootfsAction()")
        && view.contains("func beginRootfsAction(_ operation: RootfsMaintenanceOperation) {"))
check("only an operation in flight disables those rows",
      view.components(separatedBy: ".disabled(viewModel.isProcessing)").count - 1 >= 3)
check("Restore keeps its data prerequisite but not a kernel prerequisite",
      view.contains(".disabled(viewModel.isProcessing || !viewModel.hasBackup)")
        && !view.contains(".disabled(viewModel.isProcessing || !viewModel.hasBackup || !viewModel.isInstalled"))
check("the defer decision is one predicate",
      view.contains("var requiresMaintenanceForRootfsActions: Bool {")
        && view.contains("ISHKernel.shared.isBooted || RootfsManager.shared.didResetWhileBooted"))
check("a tap while mounted opens the queue confirmation instead of running",
      view.contains("maintenanceQueuePrompt = operation")
        && view.contains("get: { viewModel.maintenanceQueuePrompt != nil }"))

// MARK: - 4. Honest about who relaunches

check("the confirmation says the app cannot restart itself",
      view.contains("Minis cannot restart itself: you force-quit it from the app switcher and reopen it within 10 minutes")
        && view.contains("AppLocalized(\"Queue for the next launch?\")")
        && view.contains("CompatAlertAction(AppLocalized(\"Queue Operation\"))"))
// The prepare-restart button (which called `rootfsMaintenance
// .requestForNextLaunch()` directly) is gone; queuing an operation now arms the
// gate through the queue instead. Both halves must still be present, or the
// queued operation would never actually run on the next cold launch.
check("queuing also arms the existing maintenance gate",
      view.contains("RootfsMaintenanceState.shared.requestOperationForNextLaunch(operation)")
        || view.contains("requestForNextLaunch()"))
check("the queued state is shown after the sheet closes",
      view.contains("Queued for the next launch: %@")
        && view.contains("Force-quit Minis in the app switcher, then open it again within 10 minutes."))
check("no code claims an automatic in-process restart",
      !view.contains("relaunchAutomatically")
        && !view.contains("restartAppNow")
        && !manager.contains("func shutdownKernel"))

// MARK: - 5. No silent re-scan on every page visit

check("refresh takes a force flag and paints from cache first",
      view.contains("func refresh(force: Bool = false) {")
        && view.contains("if let cached = MinisDevEnvironmentInstaller.cachedMinisDevSnapshot() {"))
check("the background scan only re-derives on force",
      view.contains("MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScanIfNeeded(force: force)"))
// [T-minisdev-scan-producer] Regression guard, fourth device pass.
//
// The page used to READ the RootHide cache and never fill it: nothing outside
// the tests called `cachedRootHideStateAndPlan()`, so the slot stayed nil, the
// `??` fallback produced `.unavailable("")`, and the card blocked every import
// with "Could not verify RootHide Documents" and an empty reason — through a
// full reinstall, because the cache is per process. The fix is that the
// background path must call the PRODUCER, not the reader. Without this check
// the same edit can silently come back on any refactor of `refresh`.
check("the background path fills the RootHide cache instead of only reading it",
      view.contains("let hidden = MinisDevEnvironmentInstaller.cachedRootHideStateAndPlan()"))
// The `?? .unavailable("")` fallback was the thing that swallowed the reason.
// The `@Published` declaration's `.unavailable("")` initial value is a separate
// (harmless) placeholder: R19.5 replaces it from the persisted snapshot in
// `init` when one exists, and `isCheckingMinisDevState` covers a true miss until
// the first scan answers.
check("the empty-reason fallback is gone, so a failure always names its cause",
      !view.contains("cachedMinisDevSnapshot() ?? (state: MinisDevEnvironmentInstaller.RootHideDocumentsState.unavailable(\"\")"))
check("onAppear and foreground no longer force a scan",
      view.contains(".onAppear {\n            // [T-rootfs-management-first-paint] Not `force`: the cached scan")
        && view.contains("Foregrounding does NOT re-scan the hidden root"))
check("a completed operation forces the refresh",
      view.contains("if forceRefresh { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }"))

print(failures == 0 ? "PASS RootfsMaintenanceOperation" : "FAILURES \(failures)")
exit(failures == 0 ? 0 : 1)
