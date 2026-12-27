#!/usr/bin/env swift
// Regression checks for "Memories in Session": the session file-switch reset
// moved into the explanation footer, the row/status text is localized, and a
// daily row shows its date once.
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

// [1] Reset control lives in the footer, small and still actionable.
let firstSection = section(view, "Section {\n                    Toggle(AppLocalized(\"memory_session_enabled\")",
                           "// Section 1: Auto-injected memories")
check("the reset is no longer a primary row above the explanation",
      !firstSection.contains("Button(AppLocalized(\"memory_session_reset\"))"))
check("the reset now sits inside the first section's footer",
      firstSection.contains("} footer: {") && firstSection.contains("memory_session_reset"))
check("the reset link is small and secondary",
      firstSection.contains(".font(.caption)") && firstSection.contains(".buttonStyle(.plain)"))
check("the reset keeps a 44pt tappable area and an explicit button trait",
      firstSection.contains(".frame(minHeight: 44, alignment: .leading)")
      && firstSection.contains(".contentShape(Rectangle())")
      && firstSection.contains(".accessibilityAddTraits(.isButton)"))
check("the reset still performs the real reset and respects the helper guard",
      firstSection.contains("MemoryInjectionPolicy.resetSessionOverrides(sessionId: vm.memoryScopeID)")
      && firstSection.contains("vm.resetFrozenDynamicPrompt()")
      && firstSection.contains(".disabled(vm.isHelper)"))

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
