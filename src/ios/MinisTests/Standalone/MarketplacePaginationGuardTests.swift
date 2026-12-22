#!/usr/bin/env swift
// [T-marketplace-pagination-guard] The device log for the ninth pass showed
// `MCPStore` init taking memory from 69 MB to ~2.3 GB with the main thread
// hung until the process was killed at ~59 s, right after the Marketplace
// sheet was opened. The suspicion was `MarketplaceView`'s paging: the MCP tab
// had a `loadMoreRow` whose `onAppear` called `mcpModel.loadMore()`, so a List
// that rebuilds/prefetches rows could chain page after page with no visible
// bound. This cannot be proven to be the whole cause (the logs carry no
// per-row timing), so what is pinned here is the SHAPE of the fix, not a claim
// about the crash:
//
//   1. the "Load More" row no longer pages from `onAppear` — paging happens
//      only when the user presses the button;
//   2. the button still exists and still calls `loadMore()` (the page is
//      reachable manually);
//   3. the MCP and Skills rows build their detail views lazily with the
//      trailing-closure `NavigationLink { … } label: { … }`, not the eager
//      `NavigationLink(destination:)` overload that constructs every detail
//      view while the List evaluates its rows.
//
// Every needle below is chosen so it cannot also match the file's explanatory
// comments (e.g. the dotted `.onAppear` never matches the Chinese comment that
// says "不在 onAppear 自动翻页"), so the source is read raw and the checks
// describe executable code, not prose.
//
// Structural source contract only — it needs no simulator and no build.
//
// Run: swift MarketplacePaginationGuardTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
/// Slice from `start` up to (not including) the next `end`, or to EOF if `end`
/// is absent.
func section(_ text: String, from start: String, to end: String) -> String {
    guard let s = text.range(of: start) else { return "" }
    if let e = text.range(of: end, range: s.upperBound..<text.endIndex) {
        return String(text[s.lowerBound..<e.lowerBound])
    }
    return String(text[s.lowerBound...])
}

var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}

let marketplace = source("Views/ContentView/Sheets/MarketplaceView.swift")
check("the Marketplace source loads", !marketplace.isEmpty)

// MARK: 1. Load More row is manual only

let loadMoreRow = section(marketplace, from: "private var loadMoreRow: some View {", to: "// MARK: Skills tab")
check("the loadMoreRow body was found", !loadMoreRow.isEmpty)
// Dotted `.onAppear` — the bare word appears in a nearby comment, this form
// does not, so a hit would be real executable code.
check("Load More row no longer auto-pages from .onAppear",
      !loadMoreRow.contains(".onAppear"))
check("Load More row no longer contains the removed auto-load call shape",
      !loadMoreRow.contains("if mcpModel.errorText == nil { mcpModel.loadMore() }"))
check("Load More row still offers a manual Load More button",
      loadMoreRow.contains("Button(AppLocalized(\"Load More\"))")
      && loadMoreRow.contains("mcpModel.loadMore()"))

// The pager itself must stay single-flight and cursor-bounded, so even a
// duplicated button tap cannot stack requests.
let loadMoreFn = section(marketplace, from: "func loadMore() {", to: "private func start(debounce: Double) {")
check("loadMore is guarded by nextCursor and the in-flight flags",
      loadMoreFn.contains("guard let cursor = nextCursor, !isLoading, !isLoadingMore else { return }"))

// MARK: 2. Rows build detail views lazily (trailing closure)

check("no eager NavigationLink(destination:) survives in the Marketplace",
      !marketplace.contains("NavigationLink(destination:"))
let mcpList = section(marketplace, from: "private var mcpList: some View {", to: "private var loadMoreRow: some View {")
let skillsList = section(marketplace, from: "private var skillsList: some View {", to: "// MARK: - Shared rows")
check("the MCP list was found", !mcpList.isEmpty)
check("the Skills list was found", !skillsList.isEmpty)
check("MCP rows use the lazy trailing-closure NavigationLink",
      mcpList.contains("NavigationLink {")
      && mcpList.contains("MarketplaceMCPDetailView(server: server)")
      && !mcpList.contains("NavigationLink(destination:"))
check("Skills rows use the lazy trailing-closure NavigationLink",
      skillsList.contains("NavigationLink {")
      && skillsList.contains("MarketplaceSkillDetailView(item: item)")
      && !skillsList.contains("NavigationLink(destination:"))

// MARK: 3. First page still loads (exactly once), now per FIRST-SELECTED tab
//
// [T-marketplace-first-tab-lazy] R18.1 changed appearance to load only the
// selected tab's store + model instead of priming BOTH synchronously. Opening
// the sheet used to pay MCP *and* Skills (SQLite + skill-file scan) before the
// first tab could paint, which is the same main-thread cost shape as the
// pagination crash above. The guarantee that must survive is narrower but real:
// whichever tab the user first sees still gets its store primed and its first
// page fetched, exactly once — not "both stores, always".

let topOnAppear = section(marketplace, from: ".onAppear {", to: ".onChange(of: tab)")
check("appearance defers to the per-tab loader",
      topOnAppear.contains("loadTabIfNeeded(tab)"))
check("appearance no longer primes both stores synchronously",
      !topOnAppear.contains("stores.loadMCP()")
      && !topOnAppear.contains("stores.loadSkills()"))

let tabLoader = section(marketplace, from: "private func loadTabIfNeeded(", to: "// MARK: MCP tab")
check("the per-tab loader was found", !tabLoader.isEmpty)
check("the loader visits each tab at most once",
      tabLoader.contains("visitedTabs.insert(") && tabLoader.contains(".inserted"))
check("the MCP branch primes its store and fetches its first page",
      tabLoader.contains("stores.loadMCP()")
      && tabLoader.contains("stores.mcp?.load()")
      && tabLoader.contains("mcpModel.loadIfNeeded()"))
check("the Skills branch primes its store and fetches its first page",
      tabLoader.contains("stores.loadSkills()")
      && tabLoader.contains("stores.skills?.reload()")
      && tabLoader.contains("skillsModel.loadIfNeeded()"))
check("switching tabs routes through the same loader",
      section(marketplace, from: ".onChange(of: tab) {", to: "private func loadTabIfNeeded(")
          .contains("loadTabIfNeeded(newTab)"))

// The default tab and its reload affordance are user-facing and must not move.
check("the sheet still opens on the MCP tab",
      marketplace.contains("@State private var tab: Tab = .mcp"))
check("the toolbar reload still targets the selected tab",
      marketplace.contains("if tab == .mcp { mcpModel.reload() } else { skillsModel.load() }"))
check("loadIfNeeded stays guarded so a redraw does not re-fetch",
      marketplace.contains("if !hasLoaded && !isLoading { start(debounce: 0) }"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
