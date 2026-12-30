#!/usr/bin/env swift
// Regression checks for "Memories in Session": the conditional reset menu lives
// in the navigation bar, status text distinguishes the master/personality/
// session gates, excluded files stay re-enableable, the row/status text is
// localized, and a daily row shows its date once.
// Run: swift SessionMemoryViewLayoutTests.swift
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "PASS \(name)" : "FAIL \(name)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func section(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start) else { return "" }
    guard let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return String(text[a.lowerBound...]) }
    return String(text[a.lowerBound..<b.lowerBound])
}

let view = source("Views/Chat/SessionMemoryView.swift")
check("SessionMemoryView.swift readable", !view.isEmpty)

// [1] No footer reset control; the original reset is reachable only from the
// navigation-bar ellipsis when this session has exclusions and is not a helper.
let firstSection = section(view, "Section {\n                    Toggle(AppLocalized(\"memory_session_enabled\")",
                           "// Section 1: Auto-injected memories")
check("the session footer contains only status, with no standalone reset button",
      firstSection.contains("} footer: {\n                    Text(sessionStatusText)\n                }")
      && !firstSection.contains("memory_session_reset")
      && !firstSection.contains("Button {"))
check("the session toggle keeps its effective getter, scoped setter and guards",
      firstSection.contains("get: { masterEnabled && vm.memoryEnabled }")
      && firstSection.contains("set: { if owner == vm.r20SessionHandle { vm.setSessionMemoryEnabled($0) } }")
      && firstSection.contains(".disabled(!masterEnabled || !vm.memoryPreferenceReady || vm.isHelper)"))

let status = section(view, "private var sessionStatusText: String {", "private var hasSessionFileOverrides: Bool {")
check("helper and loading states do not masquerade as a saved off preference",
      status.contains("if vm.isHelper {\n            return AppLocalized(\"memory_session_helper_unavailable\")")
      && status.contains("if !vm.memoryPreferenceReady {\n            if failedPreferenceOwner == vm.r20SessionHandle {")
      && status.contains("return AppLocalized(\"Loading…\")")
      && firstSection.contains("!vm.isHelper && !vm.memoryPreferenceReady && failedPreferenceOwner == owner")
      && firstSection.contains("preferenceRetry &+= 1"))
let settings = source("Views/Settings/MemoryManagementView.swift")
check("missing GLOBAL has a virtual editor row, not a forged modification date",
      settings.contains("file.missing ? R20UIStrings.text(\"未创建\"")
      && settings.contains("attributes?[.modificationDate]") && settings.contains("modifiedDate: modified.map")
      && settings.contains("try Data(content.utf8).write(to: fileURL, options: .atomic)"))
let privateSheet = section(view, "private var privateMemorySettings:", "private var ordinaryMemorySettings:")
let privacy = source("Agent/Chat/AIChatViewModel+R20Privacy.swift")
let memoryTools = source("Agent/Chat/AIChatViewModel+MemoryTools.swift")
let prompts = source("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
check("private files use the same read-only exclusion set for cards, requests and memory search",
      privateSheet.contains("vm.r20MemoryPolicy.mode == .recallOnly") && privateSheet.contains("vm.r22SetPrivateFile(")
      && privateSheet.contains("vm.memoryScopeExclusions") && privateSheet.contains("MemoryInjectionPolicy.maxInjectedDailyLogs")
      && !privateSheet.contains("MemoryInjectionPolicy.setInjectionEnabled(") && !privateSheet.contains("MemoryContentView(")
      && privacy.contains("global.union(R22PrivateMemorySelections.shared.read(handle, vm: self)?.excluded ?? [])")
      && prompts.contains("exclusions: memoryScopeExclusions") && memoryTools.contains("exclusions: memoryScopeExclusions"))
check("file label occupies two stable lines with aligned switch slots and an adaptive fallback",
      settings.contains("ViewThatFits(in: .horizontal)") && settings.contains("Text(verbatim: file.fileSize).layoutPriority(1)")
      && settings.contains(".labelsHidden().fixedSize().hidden()") && settings.contains(".allowsHitTesting(false).accessibilityHidden(true)")
      && settings.contains("if file.name != MemoryInjectionPolicy.soulFileName"))
check("the master switch masks the toggle but still reports its saved preference",
      status.contains("if !masterEnabled {\n            return AppLocalized(\"memory_global_off\")"))
check("session-only off state has its own status",
      status.contains("if !vm.sessionMemoryEnabled {\n            return AppLocalized(\"memory_session_off\")"))
check("active session retains the scoped explanation",
      status.contains("return AppLocalized(\"memory_session_scope\")"))

let overrides = section(view, "private var hasSessionFileOverrides: Bool {", "private var canResetSessionFiles: Bool {")
check("session exclusion lookup belongs to the shared policy",
      overrides.contains("MemoryInjectionPolicy.hasSessionOverrides(sessionId: vm.memoryScopeID)")
      && !overrides.contains("UserDefaults"))
let policy = source("Agent/Chat/AIChatViewModel+MemoryTools.swift")
check("the policy alone owns the key suffix",
      policy.contains("disabledFilesDefaultsKey + \".session.\" + id")
      && policy.contains("static func resetSessionOverrides(sessionId: String, defaults: UserDefaults = .standard)"))
let canReset = section(view, "private var canResetSessionFiles: Bool {", "private func resetSessionFiles() {")
check("reset is offered only for real session exclusions on a non-helper session",
      canReset.contains("!vm.isHelper && vm.memoryPreferenceReady && hasSessionFileOverrides"))

let toolbar = section(view, ".toolbar {", "// MARK: - Status and reset")
check("only a conditional ellipsis menu in the navigation bar hosts the reset",
      toolbar.contains("if canResetSessionFiles {")
      && toolbar.contains("Menu {")
      && toolbar.contains("Label(AppLocalized(\"memory_session_reset\"),")
      && toolbar.contains("systemImage: CompatSymbol.resolve(\"arrow.uturn.backward\"))")
      && toolbar.contains("Image(systemName: CompatSymbol.resolve(\"ellipsis.circle\"))")
      && toolbar.contains(".accessibilityLabel(Text(AppLocalized(\"More\")))"))
check("the native menu item is labeled and Done remains a separate accessible button",
      toolbar.contains("resetSessionFiles()")
      && toolbar.contains("Button(AppLocalized(\"Done\")) { presentationMode.wrappedValue.dismiss() }")
      && !toolbar.contains(".accessibilityAddTraits(.isButton)"))

let resetAction = section(view, "private func resetSessionFiles() {", "// MARK: - Row")
check("reset rechecks eligibility then invokes the real policy reset and prompt refresh",
      resetAction.contains("guard canResetSessionFiles else { return }")
      && resetAction.contains("MemoryInjectionPolicy.resetSessionOverrides(sessionId: vm.memoryScopeID)")
      && resetAction.contains("vm.resetFrozenDynamicPrompt()"))
check("view reset neither edits device choices nor touches stored files or defaults directly",
      !resetAction.contains("setInjectionEnabled")
      && !resetAction.contains("removeObject")
      && !resetAction.contains("UserDefaults")
      && !resetAction.contains("FileManager"))

// [1b] Master/personality/session gates and the per-file bindings stay coherent.
let allows = section(view, "private func deviceAllows(_ item: AutoItem) -> Bool {", "private func injectionBinding(for item: AutoItem) -> Binding<Bool> {")
check("a session exclusion never disables the switch that restores it",
      allows.contains("case .global, .daily: return masterEnabled && vm.memoryEnabled && MemoryInjectionPolicy.isInjectionEnabled(item.fileName)")
      && !allows.contains("isInjectionEnabled(item.fileName, sessionId:"))
check("helper guard and global personality gate still control SOUL.md",
      allows.contains("guard !vm.isHelper else { return false }")
      && allows.contains("case .soul: return SoulPersonalityLibrary.primaryEnabledForPrompt()"))
let binding = section(view, "private func injectionBinding(for item: AutoItem) -> Binding<Bool> {", "nonisolated private static func loadRows(")
check("file switch writes remain scoped to the captured session and refresh the prompt",
      binding.contains("guard vm.memoryScopeID == scopeID, deviceAllows(item) else { return }")
      && binding.contains("MemoryInjectionPolicy.setInjectionEnabled(on, fileName: item.fileName, sessionId: scopeID)")
      && binding.contains("vm.resetFrozenDynamicPrompt()"))
let soul = section(view, "// SOUL.md — listed first", "// GLOBAL.md")
check("SOUL displayed state includes the helper and global personality gates",
      soul.contains("let soulEnabled = request.soul") && view.contains("soul: !vm.isHelper && vm.sessionSoulEnabled && SoulPersonalityLibrary.primaryEnabledForPrompt()"))
let memoryRows = section(view, "// GLOBAL.md", "// [T-memory-per-file-injection] Every daily log")
check("memory files still yield to master or session off without erasing choices",
      view.contains("memory: masterEnabled && vm.memoryEnabled") && memoryRows.contains("guard request.memory, !Task.isCancelled else { return items }")
      && memoryRows.contains("MemoryInjectionPolicy.isInjectionEnabled(MemoryInjectionPolicy.globalFileName, sessionId: request.scope)"))
check("daily candidates remain scoped to this session",
      view.contains("MemoryInjectionPolicy.dailyLogCandidates(sessionId: request.scope)"))

check("stale or cancelled scans cannot replace the current session",
      view.contains("Task.detached(priority: .utility) { Self.loadRows(request) }")
      && view.contains("guard !Task.isCancelled, request == fileRequest else { return }")
      && view.contains("snapshot?.request.scope == request.scope") && view.contains("snapshot?.request.memory == request.memory") && view.contains("id: block.id,"))
// [1c] The footer explains each rule once; persona-off wording lives only in
// memory_session_soul_footer, not again in a longer daily-limit sentence.
let filesFooter = section(view, "Text(AppLocalized(\"Loaded into system prompt at the start of each agent turn.\"))", "// Section 2: Tool-recalled memories")
check("file footer explains scope, device limits, persona independence and daily cap once each",
      filesFooter.contains("Text(AppLocalized(\"Loaded into system prompt at the start of each agent turn.\"))")
      && filesFooter.contains("Text(AppLocalized(\"memory_session_files_footer\"))")
      && filesFooter.contains("Text(AppLocalized(\"memory_session_soul_footer\"))")
      && filesFooter.contains("Text(AppLocalized(\"memory_session_daily_limit\"))")
      && view.components(separatedBy: "memory_session_soul_footer").count == 2)
check("the duplicated persona-off explanation is gone",
      !view.contains("Only the 3 most recent enabled daily logs are injected. Turning off SOUL.md stops its personality text; the assistant's name and response style still apply.")
      && !view.contains("Turning off SOUL.md stops its personality text")
      && !filesFooter.contains("memory_session_reset"))

// [2] Previously-untranslated row/status text now goes through AppLocalized.
check("empty state is localized",
      view.contains("let emptyDetail = AppLocalized(\"Empty\")")
      && !view.contains("detail: \"Empty\""))
check("full-line status is a localized plural format",
      view.contains("String(format: AppLocalized(\"%lld lines (full)\"), Int64(lineCount))")
      && !view.contains("\"\\(lineCount) lines (full)\""))
check("injected-preview status is localized",
      view.contains("String(format: AppLocalized(\"%lld/%lld lines injected\"),")
      && !view.contains("\"\\(candidate.previewLineCount)/\\(candidate.lineCount) lines injected\""))
check("search status is localized, including the file count",
      view.contains("String(format: AppLocalized(\"Search: %@\"), kw)")
      && view.contains("String(format: AppLocalized(\"%lld files\"), Int64(matchCount))")
      && !view.contains("\"Search: \\(kw)\""))
check("detail section headers are localized",
      view.contains("SectionHeader(title: AppLocalized(\"Written Content\"))")
      && view.contains("SectionHeader(title: AppLocalized(\"Tool Result\"))"))

// [3] A daily row must not print the same date twice ("2026-12-26 — 2026-12-26.md").
let daily = section(view, "for candidate in MemoryInjectionPolicy.dailyLogCandidates", "return items")
check("an unlabelled daily row falls back to the filename alone",
      daily.contains("default: label = \"\"")
      && daily.contains("let rowName = label.isEmpty")
      && daily.contains("? candidate.fileName")
      && daily.contains(": \"\\(label) — \\(candidate.fileName)\""))
check("Today/Yesterday still get their localized prefix",
      daily.contains("case 0: label = AppLocalized(\"Today\")")
      && daily.contains("case 1: label = AppLocalized(\"Yesterday\")"))
check("no raw date interpolation remains in the row title",
      !daily.contains("default: label = candidate.dateStr"))

// [4] The shared body helper still dims and lays out rows.
check("rows keep the dimmed/optional detail behaviour",
      view.contains(".opacity(dimmed ? 0.5 : 1)")
      && view.contains("if !detail.isEmpty {"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
