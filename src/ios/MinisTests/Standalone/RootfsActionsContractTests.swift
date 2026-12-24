#!/usr/bin/env swift
// Standalone static source contract for RootFS actions. Run manually on macOS:
//   swift src/ios/MinisTests/Standalone/RootfsActionsContractTests.swift
// This intentionally reads the shipping Swift sources instead of duplicating
// behavior in Python; it can run independently of the currently broken test target.
import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    if condition { print("  ✅ \(label)") }
    else { print("  ❌ \(label)"); failures += 1 }
}

let testDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
func iosSourceRoot() -> URL? {
    var directory = testDirectory
    for _ in 0..<8 {
        let candidate = directory.appendingPathComponent("Views/Rootfs/RootfsManagementView.swift")
        if FileManager.default.fileExists(atPath: candidate.path) { return directory }
        directory = directory.deletingLastPathComponent()
    }
    return nil
}
guard let ios = iosSourceRoot() else {
    fatalError("Could not locate src/ios from \(#filePath)")
}
func readSource(_ relativePath: String) -> String {
    let url = ios.appendingPathComponent(relativePath)
    guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
        fatalError("Could not read source: \(url.path)")
    }
    return contents
}
let management = readSource("Views/Rootfs/RootfsManagementView.swift")
let resetButton = readSource("Views/Rootfs/RootfsResetButton.swift")

// A small brace-aware extractor keeps the checks scoped to the real view or
// function. Braces inside quoted text and comments do not change the depth.
func nextIndex(_ index: String.Index, in text: String) -> String.Index {
    text.index(after: index)
}
func matchingBrace(in text: String, opening: String.Index) -> String.Index? {
    var index = opening
    var depth = 0
    var inString = false
    var escaped = false
    var lineComment = false
    var blockCommentDepth = 0

    while index < text.endIndex {
        let character = text[index]
        let next = nextIndex(index, in: text)
        let hasPair = next < text.endIndex
        let pair = hasPair ? String(text[index..<text.index(after: next)]) : ""

        if lineComment {
            if character == "\n" { lineComment = false }
            index = next
            continue
        }
        if blockCommentDepth > 0 {
            if pair == "/*" { blockCommentDepth += 1; index = text.index(after: next); continue }
            if pair == "*/" { blockCommentDepth -= 1; index = text.index(after: next); continue }
            index = next
            continue
        }
        if inString {
            if escaped { escaped = false }
            else if character == "\\" { escaped = true }
            else if character == "\"" { inString = false }
            index = next
            continue
        }
        if pair == "//" { lineComment = true; index = text.index(after: next); continue }
        if pair == "/*" { blockCommentDepth = 1; index = text.index(after: next); continue }
        if character == "\"" { inString = true; index = next; continue }
        if character == "{" { depth += 1 }
        if character == "}" {
            depth -= 1
            if depth == 0 { return index }
        }
        index = next
    }
    return nil
}
func block(after marker: String, in text: String) -> String {
    guard let markerRange = text.range(of: marker) else { return "" }
    let opening: String.Index?
    if marker.hasSuffix("{") {
        opening = text.index(before: markerRange.upperBound)
    } else {
        opening = text[markerRange.upperBound...].firstIndex(of: "{")
    }
    guard let opening,
          let closing = matchingBrace(in: text, opening: opening) else {
        return ""
    }
    return String(text[text.index(after: opening)..<closing])
}
func containsDirectChild(_ needle: String, in text: String) -> Bool {
    var index = text.startIndex
    var depth = 0
    var inString = false
    var escaped = false
    var lineComment = false
    var blockCommentDepth = 0

    while index < text.endIndex {
        let character = text[index]
        let next = nextIndex(index, in: text)
        let hasPair = next < text.endIndex
        let pair = hasPair ? String(text[index..<text.index(after: next)]) : ""
        if lineComment {
            if character == "\n" { lineComment = false }
            index = next
            continue
        }
        if blockCommentDepth > 0 {
            if pair == "/*" { blockCommentDepth += 1; index = text.index(after: next); continue }
            if pair == "*/" { blockCommentDepth -= 1; index = text.index(after: next); continue }
            index = next
            continue
        }
        if inString {
            if escaped { escaped = false }
            else if character == "\\" { escaped = true }
            else if character == "\"" { inString = false }
            index = next
            continue
        }
        if pair == "//" { lineComment = true; index = text.index(after: next); continue }
        if pair == "/*" { blockCommentDepth = 1; index = text.index(after: next); continue }
        if character == "\"" { inString = true; index = next; continue }
        if depth == 0 && text[index...].hasPrefix(needle) { return true }
        if character == "{" { depth += 1 }
        else if character == "}" { depth -= 1 }
        index = next
    }
    return false
}
func localizedAssignments(_ source: String, label: String) {
    let pattern = #"(?:(?:self\.)?)(?:statusMessage|resultMessage)\s*="#
    let regex = try! NSRegularExpression(pattern: pattern)
    for (lineNumber, line) in source.components(separatedBy: "\n").enumerated() {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard regex.firstMatch(in: line, range: range) != nil else { continue }
        let rhs = line.components(separatedBy: "=").dropFirst().joined(separator: "=")
            .trimmingCharacters(in: .whitespaces)
        let isEmptyInitialValue = rhs == "\"\""
        let isCleared = rhs == "nil"
        // Some status/error values are localized by their producing expression
        // before assignment (operation.localizedTitle, an AppLocalized outcome
        // message, or Foundation's localizedDescription). They must not be
        // wrapped a second time just to satisfy a line-level text check.
        let localizedSource = line.contains(".localizedTitle")
            || rhs == "\"✅ \" + message"
            || rhs == "\"❌ \" + error.localizedDescription"
        check("\(label) state/error text at line \(lineNumber + 1) is localized",
              isEmptyInitialValue || isCleared || line.contains("AppLocalized(") || line.contains("LKey(")
                || localizedSource)
    }
}

print("\n[1] Rootfs Actions always exposes reset, backup and restore")
let list = block(after: "List {", in: management)
let actionsMarker = "Section(header: Text(LKey(\"Actions\")))"
check("Actions section is a direct, unconditional List child",
      !list.isEmpty && containsDirectChild(actionsMarker, in: list))
let actions = block(after: actionsMarker, in: management)
let selector = block(after: "private var rootfsActionSelector: some View {", in: management)
check("Actions section has one clear entry point for Linux data operations",
      actions.contains("Label(AppLocalized(\"Reset or Restore Linux Data\")")
        && actions.contains("showRootfsActions = true"))
// The three explanatory choices live in the selector rather than competing
// side-by-side in the main Actions section. Keep their production call sites
// pinned here because each action has different data-loss semantics.
let resetAction = "viewModel.beginRootfsAction(.reset(keepUserData: false))"
let backupAction = "viewModel.beginRootfsAction(.reset(keepUserData: true))"
let restoreAction = "viewModel.beginRestoreRootfsAction()"
check("Reset action is defined in the selector", selector.contains(resetAction))
check("Reset & Backup action is defined in the selector", selector.contains(backupAction))
check("Restore action is defined in the selector", selector.contains(restoreAction))
check("all operation labels use AppLocalized",
      selector.contains("Label(AppLocalized(\"Reset Rootfs\")")
        && selector.contains("Label(AppLocalized(\"Reset & Backup User Data\")")
        && selector.contains("Label(AppLocalized(\"Restore User Data\")"))
check("selector explains each operation in plain language",
      selector.contains("All files in /root and installed packages will be lost")
        && selector.contains("Back up /root to app storage first")
        && selector.contains("most recent backup"))
check("Restore disabled guard keeps the data prerequisite",
      selector.contains(".disabled(viewModel.isProcessing || !viewModel.hasBackup)"))
check("no RootFS action is silently disabled by the mounted kernel",
      !selector.contains("ISHKernel.shared.isBooted")
        && !selector.contains("RootfsManager.shared.didResetWhileBooted"))
check("the mounted-kernel case is answered with a queued maintenance operation",
      actions.contains("viewModel.requiresMaintenanceForRootfsActions")
        && actions.contains("Queued for the next launch")
        && management.contains("func beginRootfsAction(_ operation: RootfsMaintenanceOperation) {"))
check("kernel restart guidance is localized",
      actions.contains("AppLocalized(\"Why is a cold restart required?\")")
        || actions.contains("AppLocalized(\"Restart Minis")
        || actions.contains("AppLocalized(\"Linux is mounted in this process"))
check("obsolete Prepare Maintenance Restart path is removed",
      !management.contains("Prepare Maintenance Restart")
        && !management.contains("showMaintenanceRestartConfirmation"))
let minisDevCard = block(after: "private var minisDevSection: some View {", in: management)
check("R19.5 MinisDev maintenance launch row lives in Actions, not duplicated in the MinisDev card",
      actions.contains("Prepare Maintenance Launch for MinisDev")
        && actions.contains("armMinisDevColdLaunch()")
        && actions.contains(".disabled(minisDevControlsDisabled)")
        && !minisDevCard.contains("Prepare Maintenance Launch for MinisDev")
        && !minisDevCard.contains("armMinisDevColdLaunch")
        && management.components(separatedBy: "armMinisDevColdLaunch()").count - 1 == 2)
check("R19.5 MinisDev Files and URL controls use the shorter localized keys",
      management.contains("Label(AppLocalized(\"Choose MinisDev from Files\")")
        && management.contains("TextField(AppLocalized(\"MinisDev remote link\"),")
        && !management.contains("AppLocalized(\"Choose MinisDevOfflineKit.tar.gz from Files\")")
        && !management.contains("AppLocalized(\"Authorized HTTPS URL to MinisDevOfflineKit.tar.gz\")"))

print("\n[2] Persistent backup storage is contained and a real directory")
let restorePersisted = block(after: "private func restorePersistedBackupIfAvailable()", in: management)
let persistBackup = block(after: "private static func persistBackupIfPossible(", in: management)
let realDirectory = block(after: "private static func isRealDirectory(", in: management)
check("backup restore uses Application Support/RootfsBackups",
      restorePersisted.contains(".applicationSupportDirectory") && restorePersisted.contains("RootfsBackups"))
check("candidate backup path is constrained to the expected app-owned location",
      restorePersisted.contains("container.deletingLastPathComponent().standardizedFileURL == support"))
check("persisted backup candidate must pass real-directory validation",
      restorePersisted.contains("Self.isRealDirectory(candidate)"))
check("backup creation stores under Application Support/RootfsBackups",
      persistBackup.contains(".applicationSupportDirectory") && persistBackup.contains("RootfsBackups"))
check("persisted root directory is verified before recording its path",
      persistBackup.contains("isRealDirectory(root)")
        && persistBackup.contains("UserDefaults.standard.set(root.path, forKey: backupPathDefaultsKey)"))
check("real-directory check rejects symlinks and non-directories",
      realDirectory.contains("lstat(url.path, &info) == 0")
        && realDirectory.contains("info.st_mode & mode_t(S_IFMT)")
        && realDirectory.contains("mode_t(S_IFDIR)"))

let restoreFunction = block(after: "func restoreBackup() {", in: management)
let restoreCall = restoreFunction.range(of: "restoreUserData(from: stagedRoot)")
let successMessage = restoreFunction.range(of: "User data restored successfully")
let cleanup = restoreFunction.range(of: "self.removePersistedBackup()")
check("successful restore clears its persisted backup after restoring data",
      restoreCall != nil && successMessage != nil && cleanup != nil
        && restoreCall!.lowerBound < cleanup!.lowerBound
        && successMessage!.lowerBound < cleanup!.lowerBound)

print("\n[3] Rootfs status and error messages use localization helpers")
check("installed/not-installed status is localized",
      management.contains("Text(AppLocalized(\"Status\"))")
        && management.contains("Text(AppLocalized(key: viewModel.isInstalled ? \"Installed\" : \"Not Installed\"))"))
localizedAssignments(management, label: "Rootfs Management")
localizedAssignments(resetButton, label: "RootfsResetButton")
check("quick-reset progress placeholder uses AppLocalized",
      resetButton.contains("AppLocalized(\"Processing...\")"))
for key in ["Reset All", "Reset & Backup", "Reset Rootfs"] {
    check("quick-reset label uses AppLocalized/LKey: \(key)",
          resetButton.contains("AppLocalized(\"\(key)\")") || resetButton.contains("LKey(\"\(key)\")"))
}
let rawVisibleLiteral = try! NSRegularExpression(pattern: #"\b(?:Text|Label|Button)\s*\(\s*\"[^\"]+\""#)
let quickButtonViews = ["compactButton", "normalButton", "prominentButton"]
    .map { block(after: "private var \($0): some View {", in: resetButton) }
    .joined(separator: "\n")
let quickButtonRange = NSRange(quickButtonViews.startIndex..<quickButtonViews.endIndex, in: quickButtonViews)
check("quick-reset style labels have no hard-coded Text/Label/Button literal",
      !quickButtonViews.isEmpty
        && rawVisibleLiteral.numberOfMatches(in: quickButtonViews, range: quickButtonRange) == 0)
check("quick-reset dynamic failure uses the shared localized error format",
      resetButton.contains("AppLocalized(\"Reset failed: %@\")"))

print(failures == 0 ? "\n✅ Rootfs Actions source contract passed" : "\n❌ \(failures) Rootfs Actions contract check(s) failed")
exit(failures == 0 ? 0 : 1)
