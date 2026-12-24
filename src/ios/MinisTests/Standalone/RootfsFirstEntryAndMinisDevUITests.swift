#!/usr/bin/env swift
// Rootfs 首次进入自动安装与 MinisDev 卡片的静态契约。
// 本脚本不需要 iOS SDK；在有 Swift 的 macOS 环境手动运行：
//   swift src/ios/MinisTests/Standalone/RootfsFirstEntryAndMinisDevUITests.swift
import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    if condition { print("  ✅ \(label)") }
    else { print("  ❌ \(label)"); failures += 1 }
}

let testDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
var directory = testDirectory
var sourceURL: URL?
for _ in 0..<8 {
    let candidate = directory.appendingPathComponent("Views/Rootfs/RootfsManagementView.swift")
    if FileManager.default.fileExists(atPath: candidate.path) {
        sourceURL = candidate
        break
    }
    directory = directory.deletingLastPathComponent()
}
guard let sourceURL,
      let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
    fatalError("Could not locate RootfsManagementView.swift from \(#filePath)")
}

func between(_ start: String, _ end: String) -> String {
    guard let a = source.range(of: start),
          let b = source.range(of: end, range: a.upperBound..<source.endIndex) else { return "" }
    return String(source[a.lowerBound..<b.lowerBound])
}

print("\n[1] 首次进入 Rootfs 自动安装")
let onAppear = between(".onAppear {", ".onReceive(NotificationCenter.default.publisher")
let autoInstall = between("func automaticallyInstallRootfsOnFirstAppearance()", "func refresh(force: Bool = false)")
func appearsBefore(_ first: String, _ second: String, in text: String) -> Bool {
    guard let a = text.range(of: first), let b = text.range(of: second) else { return false }
    return a.lowerBound < b.lowerBound
}
check("onAppear 先 refresh 再执行一次性自动安装检查",
      appearsBefore("viewModel.refresh()", "viewModel.automaticallyInstallRootfsOnFirstAppearance()", in: onAppear))
check("自动安装有实例级一次性标记，避免 onAppear 重复触发",
      source.contains("didAttemptAutomaticRootfsInstallation = false")
        && autoInstall.contains("guard !didAttemptAutomaticRootfsInstallation,")
        && appearsBefore("didAttemptAutomaticRootfsInstallation = true", "beginRootfsAction(.install)", in: autoInstall)
        && source.components(separatedBy: "didAttemptAutomaticRootfsInstallation = false").count == 2)
check("自动安装只针对确实缺失的 RootFS 且不在处理中",
      autoInstall.contains("!isInstalled, !RootfsManager.shared.isInstalled,")
        && autoInstall.contains("!isProcessing, !isMinisDevOperation"))
check("已有维护操作/队列提示/维护结果时不抢占",
      autoInstall.contains("pendingMaintenanceOperation == nil")
        && autoInstall.contains("RootfsMaintenanceState.shared.pendingOperation() == nil")
        && autoInstall.contains("maintenanceQueuePrompt == nil, maintenanceRunSummary == nil"))
check("挂载内核或 reset-poison 时不自动安装，并尊重会话/备份安全门",
      autoInstall.contains("!requiresMaintenanceForRootfsActions")
        && autoInstall.contains("SessionActivityTracker.shared.busySessions.isEmpty")
        && autoInstall.contains("!BackupRunController.shared.isRunning"))
check("自动路径复用手动 beginRootfsAction(.install)，失败仍由原 install() 保留错误提示",
      autoInstall.contains("beginRootfsAction(.install)")
        && !autoInstall.contains("\n        install()")
        && !autoInstall.contains("installIfNeeded()")
        && source.contains("Button(action: { viewModel.beginRootfsAction(.install) })"))
let install = between("    func install() {", "    var requiresMaintenanceForRootfsActions: Bool {")
let progress = between("            if viewModel.isProcessing {", "            Section(header: Text(LKey(\"Info\")))")
check("自动安装沿用原处理中状态、进度和失败结果，不静默吞错",
      install.contains("isProcessing = true")
        && install.contains("statusMessage = AppLocalized(\"Installing rootfs...\")")
        && install.contains("AppLocalized(\"Installation failed: %@\")")
        && progress.contains("ProgressView()")
        && progress.contains("Text(viewModel.statusMessage)")
        && progress.contains("viewModel.lastOperationSuccess ? .green : .red"))

print("\n[2] MinisDev 操作直接展示")
let minisDev = between("private var minisDevSection: some View {", "private var minisDevStatusRow")
let minisDevFooter = between("                footer: VStack(alignment: .leading, spacing: 5) {", "                }, content: {")
let minisDevBody = between("                }, content: {", "    private var minisDevStatusRow")
check("移除 Advanced DisclosureGroup 和旧状态",
      !source.contains("showMinisDevDetails")
        && !minisDev.contains("DisclosureGroup")
        && !minisDev.contains("AppLocalized(\"Advanced\")"))
check("R19.5 维护启动按钮移到 Actions，文件/链接使用新本地化 key",
      !minisDev.contains("Prepare Maintenance Launch for MinisDev")
        && !minisDev.contains("armMinisDevColdLaunch")
        && source.contains("Label(AppLocalized(\"Choose MinisDev from Files\")")
        && source.contains("TextField(AppLocalized(\"MinisDev remote link\"),")
        && !source.contains("AppLocalized(\"Choose MinisDevOfflineKit.tar.gz from Files\")")
        && !source.contains("AppLocalized(\"Authorized HTTPS URL to MinisDevOfflineKit.tar.gz\")"))
check("URL、下载、RootFS 移除和 RootHide 移除都在卡片主体",
      minisDevBody.contains("minisDevURLField")
        && minisDevBody.contains("viewModel.downloadMinisDevFromURL()")
        && minisDevBody.contains("Remove MinisDev Environment")
        && minisDevBody.contains("Remove RootHide Documents Copy"))
check("长说明仍位于 Section footer 且为 caption2",
      minisDevFooter.contains("minisDevDetails")
        && !minisDevBody.contains("minisDevDetails")
        && minisDevFooter.contains(".font(.caption2)"))
check("移除按钮继续要求已管理副本或已验证移除方案，并使用原确认流程",
      minisDevBody.contains("if viewModel.minisDevIsManaged {")
        && minisDevBody.contains("beginMinisDevRemoval()")
        && minisDevBody.contains("if viewModel.minisDevRootHideRemovalPlan != nil {")
        && minisDevBody.contains("viewModel.showRootHideRemovalConfirmation = true")
        && minisDevBody.contains(".disabled(minisDevControlsDisabled)")
        && minisDevBody.contains(".disabled(viewModel.isProcessing || viewModel.isMinisDevOperation)"))
let minisDevDetails = between("private var minisDevDetails: some View {", "private var minisDevControlsDisabled")
check("重复阻断提示留给 minisDevNotice，详情保留归档/SDK 与主机工具说明",
      !minisDevDetails.contains("Could not verify RootHide Documents; deployment is disabled")
        && !minisDevDetails.contains("new deployment is blocked to avoid a duplicate")
        && minisDevDetails.contains("do not upload it publicly")
        && minisDevDetails.contains("minisDevMissingHostTools"))

print("\n[3] URL 输入框样式")
let urlField = between("private var minisDevURLField: some View {", "private var minisDevProgressRow")
check("URL 输入框使用浅色系统背景并保持清晰字色",
      urlField.contains("UIColor.secondarySystemBackground")
        && urlField.contains(".foregroundColor(.primary)"))
check("不再使用导致深色 slab 的 tertiarySystemFill",
      !urlField.contains("tertiarySystemFill"))

print(failures == 0
      ? "\n✅ Rootfs first-entry / MinisDev UI contract passed"
      : "\n❌ \(failures) Rootfs first-entry / MinisDev UI contract check(s) failed")
exit(failures == 0 ? 0 : 1)
