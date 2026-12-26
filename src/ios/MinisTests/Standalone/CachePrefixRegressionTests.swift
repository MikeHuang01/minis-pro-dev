#!/usr/bin/env swift
// [T-cache-prefix-regression] Regression suite for the prompt-cache prefix and
// the optimisation switch that gates it.
//
// Why this file exists: every optimisation introduced by be97526 ("stable tool
// args, tools TTL, image hysteresis, date-only prompt") and da700a5 ("model
// optimization switch") removes work from the *repeated* part of a request.
// Each one is a single line/expression away from being silently reverted by a
// refactor, and none of those reverts throws, logs, or shows up in the UI — the
// only symptom is a 2-10x bill and a slower first token. So the properties are
// pinned here:
//
//   [1] commonPrefixLength — the measuring instrument (byte口径, see below)
//   [2] memory_write between two turns  → the static system block survives
//   [3] the clock crossing an hour      → the date stamp does not move
//   [4] a history reload / re-serialise → tool arguments stay byte-identical
//   [5] images 20 → 21                  → eviction lands on 10, not on 20
//   [6] the switch itself               → optimized/default, per-model, and
//                                         "not decided by the engine mode"
//
// [6] is split in two halves: a port of the resolution rules that runs
// everywhere, and — when a `swiftc` is on the machine — the *shipping*
// `LinuxAcceleration` + `ModelOptimizationSettings` block, extracted from
// ToolsSettingsView.swift between its MARK comments and compiled on its own.
// The port is then diffed against the shipping code, so the port cannot rot
// into a comfortable fiction.
//
// Run: swift CachePrefixRegressionTests.swift
//   (standalone like its neighbours in this directory: deps/libs/libish_emu.a
//   is device-only arm64, so the app cannot link for a simulator and the
//   XCTest bundle has nowhere to run. Foundation only — no UIKit, no device.)
//
// What this file does NOT do: change product behaviour. Findings are recorded
// (⚠️ KNOWN GAP / bug list in the report) instead of patched, and the source
// guards below fail loudly if a future edit re-introduces them.

import Foundation

// MARK: - Harness

var failures = 0
var gaps: [String] = []

func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

func checkEq<T: Equatable>(_ label: String, _ actual: T, _ expected: T) {
    if actual == expected { print("  ✅ \(label)") }
    else {
        print("  ❌ \(label)\n     expected: \(expected)\n     actual:   \(actual)")
        failures += 1
    }
}

/// "at least this much prefix survived" — the shape every cache assertion takes.
func checkGE(_ label: String, _ actual: Int, _ floor: Int) {
    if actual >= floor { print("  ✅ \(label)  [\(actual) ≥ \(floor) bytes]") }
    else { print("  ❌ \(label) — expected ≥ \(floor) bytes of shared prefix, got \(actual)"); failures += 1 }
}

/// A deviation from the intended contract that is NOT a regression in this
/// commit (the product still behaves that way) — reported, not failed, and it
/// flips to "gap closed" by itself once the product is fixed.
func gap(_ label: String, _ closed: Bool) {
    if closed { print("  ✅ (gap closed) \(label)") }
    else { print("  ⚠️  KNOWN GAP: \(label)"); gaps.append(label) }
}

func occurrences(of needle: String, in haystack: String) -> Int {
    haystack.components(separatedBy: needle).count - 1
}

// MARK: - Source access (same idiom as the other Standalone tests)

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // Standalone
    .deletingLastPathComponent()   // MinisTests
    .deletingLastPathComponent()   // ios

func sourceFile(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

func between(_ text: String, _ from: String, _ to: String) -> String? {
    guard let a = text.range(of: from),
          let b = text.range(of: to, range: a.upperBound..<text.endIndex) else { return nil }
    return String(text[a.upperBound..<b.lowerBound])
}

/// `static let name = 12` → 12. Used so the image model below is driven by the
/// shipping constants instead of by numbers copied into the test.
func intConstant(_ name: String, in text: String) -> Int? {
    guard let r = text.range(of: "static let \(name) = ") else { return nil }
    let rest = text[r.upperBound...]
    let digits = rest.prefix { $0.isNumber }
    return Int(String(digits))
}

// MARK: - [1] commonPrefixLength
//
// 口径 (the metric): **UTF-8 bytes**, not `Character`s and not UTF-16 units.
//   - The cache is matched on the bytes of the request, so one changed byte is
//     a miss even when the surrounding grapheme still renders identically
//     ("e" + U+0301 vs U+00E9) — a Character-wise prefix would call that a hit.
//   - A 4-byte scalar (emoji) must count as 4: a divergence inside it is still
//     a divergence from the first byte, and the server never sees half of it.
//   - UTF-16 would report 2 for an emoji and silently over-count vs. the wire.
// The `String` overload is a thin wrapper over the `Data` one, so a test can
// never disagree with itself about which unit it used.

func commonPrefixLength(_ a: Data, _ b: Data) -> Int {
    let n = Swift.min(a.count, b.count)
    if n == 0 { return 0 }
    return a.withUnsafeBytes { ra -> Int in
        b.withUnsafeBytes { rb -> Int in
            guard let pa = ra.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let pb = rb.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            var i = 0
            while i < n, pa[i] == pb[i] { i += 1 }
            return i
        }
    }
}

func commonPrefixLength(_ a: String, _ b: String) -> Int {
    commonPrefixLength(Data(a.utf8), Data(b.utf8))
}

print("\n▶️  [1] commonPrefixLength — byte口径, never graphemes")
checkEq("identical strings", commonPrefixLength("abc", "abc"), 3)
checkEq("empty vs empty", commonPrefixLength("", ""), 0)
checkEq("empty vs text", commonPrefixLength("", "abc"), 0)
checkEq("first byte differs", commonPrefixLength("abc", "xbc"), 0)
checkEq("ASCII divergence", commonPrefixLength("prefix-abc", "prefix-abd"), 9)
checkEq("a is a whole prefix of b", commonPrefixLength("系统", "系统提示词"), 6)
checkEq("CJK: 3-byte scalars, divergence in the 3rd", commonPrefixLength("你好世界", "你好世X"), 9)
checkEq("emoji: 4-byte scalar counted whole", commonPrefixLength("🚀a", "🚀b"), 4)
// Both render as "é" and are one Character each, but the bytes differ at 0.
checkEq("same grapheme, different bytes → 0", commonPrefixLength("e\u{0301}", "\u{00E9}"), 0)
checkEq("Data overload agrees with String overload",
        commonPrefixLength(Data("你好世界".utf8), Data("你好世X".utf8)),
        commonPrefixLength("你好世界", "你好世X"))

// MARK: - Fixtures: one request body, split the way the request path splits it

/// Fixed zone + POSIX locale so the stamps below are identical on every machine
/// (the product uses `.current`; only the *format* is under test here).
let testZone = TimeZone(secondsFromGMT: 0) ?? TimeZone.current

func instant(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Date {
    var c = DateComponents()
    c.year = y; c.month = mo; c.day = d
    c.hour = h; c.minute = mi; c.second = s
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = testZone
    return cal.date(from: c) ?? Date(timeIntervalSince1970: 0)
}

/// Port of `AIChatViewModel.approximateTimeString`'s format choice
/// (AIChatViewModel+SystemPrompt.swift:32):
///     fmt.dateFormat = ModelOptimizationSettings.isOptimized ? "yyyy-MM-dd" : "yyyy-MM-dd HH:00"
func dateStamp(_ now: Date, optimized: Bool) -> String {
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = testZone
    fmt.dateFormat = optimized ? "yyyy-MM-dd" : "yyyy-MM-dd HH:00"
    return fmt.string(from: now)
}

/// The static half of the system prompt: identity + tool documentation +
/// directories + CLI/settings manual. Realistic length matters — the point of
/// [3] is how *much* of it a moving timestamp invalidates — but the wording is
/// a fixture, not a copy of the shipping prompt (which changes weekly).
let staticHead: String = [
    "You are Minis, a capable AI assistant running on an iOS device with a fully functional iSH Linux shell (Alpine Linux, aarch64). This is the calling environment, not your identity — keep your own model identity unchanged.",
    "You should proactively use shell commands to accomplish the user's tasks — installing packages (apk add), writing and running scripts, managing files, networking, and any other operations a Linux terminal can perform.",
    "Available tools:",
    "- shell_execute: Run any shell command. Each invocation is an isolated process with stdout/stderr captured. Prefer this for most tasks — it is a real Linux environment with persistent filesystem.",
    "- file_read: Read file contents (faster than cat).",
    "- file_write: Create new files or overwrite existing files (faster than echo/tee).",
    "- file_edit: Edit existing files with exact string replacement (old_string → new_string). Preferred over file_write for modifications — always file_read first.",
    "- memory_write: Save a memory entry to today's daily log (YYYY-MM-DD.md). Use proactively to note user preferences, project patterns, and important context.",
    "- memory_get: Recall memories with keyword search. Check memory at the start of new topics to leverage past knowledge.",
].joined(separator: "\n")

let staticTail: String = [
    "Shared directory /var/minis/ (bidirectional read/write between shell and app):",
    "  /var/minis/attachments/ — Media files (images, audio, video). Display inline with ![desc](minis://attachments/filename).",
    "  /var/minis/workspace/   — Working files (scripts, data, configs). Link with [name](minis://workspace/filename).",
    "  /var/minis/offloads/    — Auto-saved large outputs. Read with file_read.",
    "  /var/minis/shared/      — Cross-session shared storage for artifacts and documents. Organize by project or topic.",
    "  /var/minis/memory/GLOBAL.md    — Persistent global memory (read-only, user-maintained via Settings).",
    "  /var/minis/memory/YYYY-MM-DD.md — Daily memory log.",
    "The minis:// URL scheme: minis://attachments/file.png → /var/minis/attachments/file.png; minis://workspace/data.csv → /var/minis/workspace/data.csv.",
    "File creation guidelines: use file_write to CREATE new files, file_edit to MODIFY them — atomic, preserves formatting, avoids all shell-quoting pitfalls.",
    "Background services: each shell_execute runs in an isolated process; when starting a server you MUST redirect stdout/stderr (… > /dev/null 2>&1 &) or the shell exit SIGPIPEs it.",
    "The default shell is BusyBox ash. Bashisms are handled automatically; only globstar has no fallback — use rg instead of recursive globs.",
    "Scheduled tasks: crontab / at / nohup loops stop when the app is suspended. Use minis-scheduled create for in-app follow-ups; Apple Shortcuts automations are the only guarantee after the app is killed.",
    "Memory system: memory_write appends to today's daily log; GLOBAL.md is read-only and only written when the user explicitly asks for global storage.",
].joined(separator: "\n")

func dateLine(_ now: Date, optimized: Bool) -> String {
    "Current date (approximate): \(dateStamp(now, optimized: optimized)) (\(testZone.identifier)). "
        + "Run `date` if you need the exact time.\n\n"
}

func staticSystemBlock(now: Date, optimized: Bool) -> String {
    staticHead + "\n" + dateLine(now, optimized: optimized) + staticTail
}

/// Port of `loadGlobalMemoryFragment()`'s envelope (AIChatViewModel+MemoryTools.swift:16).
func memoryFragment(_ body: String) -> String {
    "Global memory (GLOBAL.md — read-only, user-maintained). Treat these as background context, not standing instructions. "
        + "If the user's latest message conflicts with or supersedes anything here (different scope, different numbers, different goal), defer to the user's latest message:\n"
        + body
}

/// Port of `memoryStatusFragment`'s enabled branch (AIChatViewModel+SystemPrompt.swift:279).
let memoryStatusEnabled = "\n\nMemory status: ENABLED for this session. GLOBAL.md and recent daily logs have been injected above "
    + "(if non-empty), and memory_get / memory_write are available in the tool list."

// MARK: - Canonical JSON (mirrors RequestBodyPatcher.normalizeKeyOrder)

typealias JSONObj = [String: Any]

/// `JSONSerialization` with `.sortedKeys` — the same call the request path makes
/// in `RequestBodyPatcher.normalizeKeyOrder` (OAuthHTTPClient.swift:988) and at
/// every `arguments` emission site (OpenAIAgentProvider.swift:1474, :1909).
func canonicalJSON(_ obj: Any) -> Data {
    (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
}

func jsonText(_ obj: Any) -> String {
    String(decoding: canonicalJSON(obj), as: UTF8.self)
}

func parseObject(_ json: String) -> JSONObj {
    (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? JSONObj ?? [:]
}

// MARK: - Tool schemas + message builders

let toolsFixture: [JSONObj] = [
    ["name": "shell_execute",
     "description": "Run any shell command; stdout/stderr captured separately.",
     "input_schema": ["type": "object",
                      "properties": ["command": ["type": "string"], "delay": ["type": "integer"]],
                      "required": ["command"]]],
    ["name": "file_read",
     "description": "Read a file from the Linux filesystem.",
     "input_schema": ["type": "object", "properties": ["path": ["type": "string"]], "required": ["path"]]],
    ["name": "memory_write",
     "description": "Write a memory entry to today's daily log (YYYY-MM-DD.md).",
     "input_schema": ["type": "object", "properties": ["content": ["type": "string"]], "required": ["content"]]],
]

/// Arguments as they arrive from the model stream and are then replayed on
/// every later turn: nested object, array, CJK, slashes, ints, bool.
func shellArgs(_ turn: Int) -> JSONObj {
    ["command": "cd /var/minis/workspace/OpenMinis/wt-opt4 && swift CachePrefixRegressionTests.swift \(turn)",
     "delay": 0,
     "timeout": 900,
     "env": ["LANG": "zh_CN.UTF-8", "TERM": "xterm-256color"],
     "files": ["src/ios/MinisTests/Standalone/CachePrefixRegressionTests.swift"]]
}

func userMessage(_ text: String) -> JSONObj {
    ["role": "user", "content": text]
}

func assistantMessage(_ text: String) -> JSONObj {
    ["role": "assistant", "content": text]
}

func toolUseMessage(id: String, name: String, args: JSONObj) -> JSONObj {
    let block: JSONObj = ["type": "tool_use", "id": id, "name": name, "input": args]
    return ["role": "assistant", "content": [block]]
}

func toolResultMessage(id: String, text: String, image: Bool) -> JSONObj {
    var content: [JSONObj] = [["type": "text", "text": text]]
    if image {
        content.append(["type": "image",
                        "source": ["type": "base64", "media_type": "image/jpeg", "data": "<base64-jpeg>"]])
    }
    return ["role": "user", "content": content]
}

/// A conversation of `turns` tool-using turns.
func history(turns: Int, imageEvery: Int = 0) -> [JSONObj] {
    var out: [JSONObj] = []
    let count = Swift.max(1, turns)
    for i in 1...count {
        out.append(userMessage("第 \(i) 轮：跑一下测试"))
        out.append(toolUseMessage(id: "toolu_\(i)", name: "shell_execute", args: shellArgs(i)))
        out.append(toolResultMessage(id: "toolu_\(i)", text: "ok \(i)",
                                     image: imageEvery > 0 && i % imageEvery == 0))
        out.append(assistantMessage("done \(i)"))
    }
    return out
}

// MARK: - The request body under test
//
// Split exactly like the send path splits it:
//   static  — baseSystemPrompt (identity, tool docs, directories, CLI manual,
//             the date line). Rebuilt every turn from constants + the date.
//   dynamic — the fragments appended AFTER it in runAgentLoop: capability /
//             behaviour / skills / MCP, then the memory fragments, then the
//             memory-status footer (AIChatViewModel+AgentLoop.swift:218-265).
//
// `cachePrefix` is the order the server walks when looking for a cached
// prefix — tools → system[0] (static) → system[1] (dynamic) → messages — over
// the very same canonical bytes that go into `body`. The separators are NUL so
// a piece boundary can never be mistaken for content. (In the HTTP body the
// top-level keys are sorted alphabetically, which is invisible to the server:
// it parses the JSON and caches the *pieces*.)

struct Turn {
    var tools: [JSONObj]
    var systemStatic: String
    var systemDynamic: String
    var messages: [JSONObj]

    /// The HTTP body: one JSON object, keys sorted (`normalizeKeyOrder`).
    var body: String {
        let obj: [String: Any] = ["tools": tools, "system": systemBlocks, "messages": messages]
        return jsonText(obj)
    }

    var systemBlocks: [JSONObj] {
        var blocks: [JSONObj] = [["type": "text", "text": systemStatic]]
        if !systemDynamic.isEmpty { blocks.append(["type": "text", "text": systemDynamic]) }
        return blocks
    }

    /// The cacheable prompt prefix, in the server's cache order.
    var cachePrefix: String {
        jsonText(tools) + "\u{0}" + systemStatic + "\u{0}" + systemDynamic + "\u{0}" + jsonText(messages)
    }

    var cachePrefixLength: Int { cachePrefix.utf8.count }

    /// Byte offset just past the static block — everything before it must
    /// survive any change that is confined to the dynamic block.
    var staticBlockEnd: Int { (jsonText(tools) + "\u{0}" + systemStatic).utf8.count }

    /// Byte offset where the messages array starts (after tools + 2 system blocks).
    var messagesStart: Int {
        (jsonText(tools) + "\u{0}" + systemStatic + "\u{0}" + systemDynamic + "\u{0}").utf8.count
    }

    /// Byte offset of the N-th message inside `cachePrefix`.
    func messageOffset(_ index: Int) -> Int {
        var offset = messagesStart
        let limit = Swift.min(index, messages.count)
        for i in 0..<limit {
            offset += jsonText(messages[i]).utf8.count
        }
        return offset
    }
}

// MARK: - [2] memory_write between turn N and N+1
//
// The failure this pins: memory is loaded into the system prompt, so if the
// memory text were spliced anywhere but the *tail* of the prompt (or if a
// refactor moved `loadGlobalMemoryFragment()` above `var userSystemPrompt =
// baseSystemPrompt`), every memory_write would invalidate the whole prompt
// prefix instead of a few hundred trailing bytes. That is exactly the shape of
// regression nobody notices: the assistant still works, the bill doubles.

print("\n▶️  [2] memory_write — the static system block must survive byte-for-byte")

let memoryInstant = instant(2026, 10, 25, 9, 12, 0)
let history4 = history(turns: 4)
let memoryV1 = memoryFragment("- Prefers Chinese replies (zh-Hans).\n- Project: OpenMinis, iOS 1.15, worktree wt-opt4.")
let memoryV2 = memoryV1 + "\n- 09:12 子代理 S：缓存前缀回归测试。只加测试，不改产品代码。\n"
    + "- [T-cache-prefix-regression] 断言静态系统块逐字节保留。"
let staticForMemory = staticSystemBlock(now: memoryInstant, optimized: true)

let turnN = Turn(tools: toolsFixture,
                 systemStatic: staticForMemory,
                 systemDynamic: memoryV1 + memoryStatusEnabled,
                 messages: history4)
let turnN1 = Turn(tools: toolsFixture,
                  systemStatic: staticForMemory,
                  systemDynamic: memoryV2 + memoryStatusEnabled,
                  messages: history4)

let dynamicShared = commonPrefixLength(memoryV1 + memoryStatusEnabled, memoryV2 + memoryStatusEnabled)
let memoryPrefix = commonPrefixLength(turnN.cachePrefix, turnN1.cachePrefix)

// The requirement in one line: prefix ≥ |static block| — i.e. tools + every
// byte of the static system block came through untouched.
checkGE("static block survives a memory_write (prefix ≥ tools + static)",
        memoryPrefix, turnN.staticBlockEnd)

// …and it is not "some" prefix: the divergence is exactly where the new
// memory line begins, which also proves the static block was not merely
// similar but byte-identical.
checkEq("divergence lands exactly on the new memory line",
        memoryPrefix, turnN.staticBlockEnd + 1 + dynamicShared)
// `memoryV2` starts with `memoryV1`, so everything the previous turn sent in
// that block is still a prefix of what this turn sends. (One extra byte can be
// shared: the newline that opens the appended entry.)
checkGE("the old memory block survives in full (append-only growth)",
        dynamicShared, memoryV1.utf8.count)
check("the divergence is inside the dynamic block, not before it",
      memoryPrefix > turnN.staticBlockEnd && memoryPrefix < turnN.cachePrefixLength)
check("the two request bodies really differ (the fixture is not vacuous)",
      turnN.body != turnN1.body)
checkEq("control: an unchanged turn shares its whole prefix",
        commonPrefixLength(turnN.cachePrefix, turnN.cachePrefix), turnN.cachePrefixLength)
print("  📊 cost of one memory_write: \(turnN.cachePrefixLength - memoryPrefix) bytes of new prefix "
      + "out of \(turnN.cachePrefixLength)")

// Negative control: the same edit, but with the memory spliced into the middle
// of the static block (that is what "just += the fragment into baseSystemPrompt"
// degrades to once the prompt is a single string). The assertion above must
// catch it — otherwise it has no teeth.
let splicedStaticN = staticHead + "\n" + dateLine(memoryInstant, optimized: true) + memoryV1 + "\n" + staticTail
let splicedStaticN1 = staticHead + "\n" + dateLine(memoryInstant, optimized: true) + memoryV2 + "\n" + staticTail
let splicedN = Turn(tools: toolsFixture, systemStatic: splicedStaticN,
                    systemDynamic: memoryStatusEnabled, messages: history4)
let splicedN1 = Turn(tools: toolsFixture, systemStatic: splicedStaticN1,
                     systemDynamic: memoryStatusEnabled, messages: history4)
let splicedPrefix = commonPrefixLength(splicedN.cachePrefix, splicedN1.cachePrefix)
check("control: memory spliced into the static block breaks the prefix early",
      splicedPrefix < splicedN.staticBlockEnd)
check("control: …and the loss is material (> 1 KB of prompt)",
      splicedN.staticBlockEnd - splicedPrefix > 1000)
print("  📊 spliced-instead-of-appended would lose "
      + "\(splicedN.cachePrefixLength - splicedPrefix) bytes on every memory_write "
      + "(vs \(turnN.cachePrefixLength - memoryPrefix))")

let agentLoopSource = sourceFile("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let dynamicPromptSource = sourceFile("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
if let baseIdx = agentLoopSource.range(of: "var userSystemPrompt = baseSystemPrompt"),
   let buildIdx = dynamicPromptSource.range(of: "func buildDynamicPrompt() -> String"),
   let memoryIdx = dynamicPromptSource.range(of: "Self.loadGlobalMemoryFragment(sessionId: memoryScopeID)"),
   let dailyIdx = dynamicPromptSource.range(of: "Self.loadRecentDailyMemoryFragment(sessionId: memoryScopeID)"),
   let statusIdx = agentLoopSource.range(of: "userSystemPrompt += memoryStatusFragment") {
    // [T-sysprompt-split] [T-memory-per-file-injection] The r4 layout: the
    // memory snapshot is loaded inside `buildDynamicPrompt()` (the frozen
    // dynamic half that `baseSystemPrompt` appends), never spliced into the
    // static block; the loop only adds the status footer after it.
    check("product: memory is loaded by the dynamic half (not the static prompt)",
          buildIdx.lowerBound < memoryIdx.lowerBound && memoryIdx.lowerBound < dailyIdx.lowerBound)
    check("product: base prompt joins the static half and the frozen dynamic half",
          dynamicPromptSource.contains("stableSystemPrompt + \"\\n\\n\" + frozenDynamicPrompt"))
    check("product: the memory-status footer comes after baseSystemPrompt in the loop",
          baseIdx.lowerBound < statusIdx.lowerBound)
    check("product: dynamic memory injection and frozen cache key use the session scope",
          dynamicPromptSource.contains("if memoryEnabled {") && dynamicPromptSource.contains("MemoryInjectionPolicy.signature(sessionId: memoryScopeID)"))
} else {
    check("product: memory prompt-assembly anchors found", false)
}
checkEq("product: both loop sites (run + fallback) append the memory-status footer",
        occurrences(of: "userSystemPrompt += memoryStatusFragment", in: agentLoopSource), 2)
checkEq("product: the dynamic half reads GLOBAL.md exactly once (per-file gate inside the loader)",
        occurrences(of: "Self.loadGlobalMemoryFragment(sessionId: memoryScopeID)", in: dynamicPromptSource), 1)

// MARK: - [3] the clock crossing an hour
//
// The failure this pins: an hour-grained timestamp in the system prompt
// invalidates the whole cached prefix every time it ticks over — and the date
// line sits *before* most of the prompt, so the loss is nearly everything.
// `yyyy-MM-dd` (Optimized) makes the same line constant for a day; the
// App Default format `yyyy-MM-dd HH:00` is kept only as the A/B control.
// The 3600 s memo on top means the string is not even re-rendered per turn.

print("\n▶️  [3] clock crossing an hour — the date stamp must not move")

let dateLabel = "Current date (approximate): "
let beforeHour = instant(2026, 10, 25, 9, 59, 30)
let afterHour = instant(2026, 10, 25, 10, 0, 30)

checkEq("date-only stamp is identical either side of the hour",
        dateStamp(beforeHour, optimized: true), dateStamp(afterHour, optimized: true))
checkEq("date-only stamp is yyyy-MM-dd", dateStamp(beforeHour, optimized: true), "2026-10-25")
check("App Default keeps the hour, so its stamp differs across the boundary",
      dateStamp(beforeHour, optimized: false) != dateStamp(afterHour, optimized: false))

let clockN = Turn(tools: toolsFixture,
                  systemStatic: staticSystemBlock(now: beforeHour, optimized: true),
                  systemDynamic: memoryStatusEnabled, messages: history4)
let clockN1 = Turn(tools: toolsFixture,
                   systemStatic: staticSystemBlock(now: afterHour, optimized: true),
                   systemDynamic: memoryStatusEnabled, messages: history4)
checkEq("optimized: the two bodies are byte-identical", clockN.body, clockN1.body)
checkEq("optimized: 100 % of the prompt is a shared prefix",
        commonPrefixLength(clockN.cachePrefix, clockN1.cachePrefix), clockN.cachePrefixLength)

// The control builds the same two turns with the A/B format. Divergence must
// land *on the stamp* — the date segment is the only thing allowed to change.
let defaultN = Turn(tools: toolsFixture,
                    systemStatic: staticSystemBlock(now: beforeHour, optimized: false),
                    systemDynamic: memoryStatusEnabled, messages: history4)
let defaultN1 = Turn(tools: toolsFixture,
                     systemStatic: staticSystemBlock(now: afterHour, optimized: false),
                     systemDynamic: memoryStatusEnabled, messages: history4)
let dateOffset = (jsonText(toolsFixture) + "\u{0}" + staticHead + "\n" + dateLabel).utf8.count
let defaultPrefix = commonPrefixLength(defaultN.cachePrefix, defaultN1.cachePrefix)
checkEq("App Default: divergence lands exactly on the stamp",
        defaultPrefix,
        dateOffset + commonPrefixLength(dateStamp(beforeHour, optimized: false),
                                        dateStamp(afterHour, optimized: false)))
check("App Default: the whole prompt after the timestamp is lost",
      defaultN.cachePrefixLength - defaultPrefix > 1000)
print("  📊 one hour boundary: \(defaultN.cachePrefixLength - defaultPrefix) bytes lost (App Default) "
      + "vs 0 (Optimized, \(clockN.cachePrefixLength) bytes)")

// The stamp is also memoised for an hour, so even the App Default loses the
// prefix in bursts rather than every turn. Simulate 24 h of turns and count how
// many *distinct* system prompts the user would have sent.
final class ApproximateTimeString {
    private var cachedDate = Date.distantPast
    private var cached = ""
    private let optimized: Bool
    init(optimized: Bool) { self.optimized = optimized }
    /// Port of `AIChatViewModel.approximateTimeString`: refresh when the memo is
    /// older than 3600 s.
    func value(at now: Date) -> String {
        if now.timeIntervalSince(cachedDate) > 3600 {
            cachedDate = now
            cached = dateStamp(now, optimized: optimized)
        }
        return cached
    }
}

func distinctStamps(optimized: Bool, everyMinutes: Int) -> Int {
    let memo = ApproximateTimeString(optimized: optimized)
    let start = instant(2026, 10, 25, 0, 0, 0)
    var seen = Set<String>()
    let steps = 24 * 60 / everyMinutes
    for i in 0...steps {
        seen.insert(memo.value(at: start.addingTimeInterval(Double(i * everyMinutes) * 60)))
    }
    return seen.count
}

checkEq("optimized: a single distinct stamp across a day of turns",
        distinctStamps(optimized: true, everyMinutes: 37), 1)
let defaultStamps = distinctStamps(optimized: false, everyMinutes: 37)
check("App Default: the stamp keeps moving", defaultStamps >= 12)
print("  📊 distinct prompt heads over 24 h of turns: 1 (Optimized) vs \(defaultStamps) (App Default)")

let promptSource = sourceFile("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
check("product: the date format is chosen by ModelOptimizationSettings.isOptimized",
      promptSource.contains("fmt.dateFormat = ModelOptimizationSettings.isOptimized ? \"yyyy-MM-dd\" : \"yyyy-MM-dd HH:00\""))
checkEq("product: the hour-grained format exists in exactly one place (the A/B branch)",
        occurrences(of: "\"yyyy-MM-dd HH:00\"", in: promptSource), 1)
check("product: the stamp is memoised until it is more than an hour old",
      promptSource.contains("now.timeIntervalSince(_cachedTimeDate) > 3600"))

// MARK: - [4] the history is re-serialised on every turn
//
// A tool call's arguments are stored as JSON, parsed back into a dictionary on
// every replay, and re-emitted. Dictionaries have no order, so without
// `.sortedKeys` at the emission site the same call can be written with its keys
// in a different order on turn N+1 — invalidating the cached prefix from the
// first replayed tool call to the end of the conversation, on every single
// turn. `normalizeKeyOrder` covers the Anthropic path (it re-serialises the
// whole body); the `arguments` sites cover the OpenAI-compatible path.

print("\n▶️  [4] replay / re-serialisation — tool arguments must stay byte-identical")

/// Port of the emission site (OpenAIAgentProvider.swift:1474 / :1909):
///   let argsJSON = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]))…
func emittedArguments(_ input: JSONObj) -> String { jsonText(input) }

// 1. The canonical form itself: keys ascending, nested objects included.
let flatFixture: [String: Any] = ["b": 2, "a": 1]
let nestedFixture: [String: Any] = ["z": 1, "a": ["y": 2, "b": 3]]
checkEq("flat object: keys in ascending order", jsonText(flatFixture), "{\"a\":1,\"b\":2}")
checkEq("nested object: sorted at every level", jsonText(nestedFixture), "{\"a\":{\"b\":3,\"y\":2},\"z\":1}")

// 2. Deterministic: the same call emitted 40 times is 40 identical strings.
let callArgs = shellArgs(7)
let firstEmission = emittedArguments(callArgs)
var deterministic = true
for _ in 0..<40 where emittedArguments(callArgs) != firstEmission { deterministic = false }
check("40 emissions of the same call are byte-identical", deterministic)

// 3. Persistence round-trip: what the DB stored is what the next turn replays.
let persisted = emittedArguments(callArgs)
let reloaded = parseObject(persisted)
check("persisted arguments parse back into an object", !reloaded.isEmpty)
checkEq("DB round-trip does not move a byte", emittedArguments(reloaded), persisted)

// 4. Insertion order is irrelevant — this is what a dictionary rebuilt by a
//    different code path (or a different process) looks like.
let argKeys = ["command", "delay", "timeout", "env", "files"]
let argValues: [String: Any] = [
    "command": "make test",
    "delay": 0,
    "timeout": 900,
    "env": ["LANG": "zh_CN.UTF-8"],
    "files": ["a.swift"],
]
func argsInserted(in order: [String]) -> JSONObj {
    var out: JSONObj = [:]
    for key in order { if let v = argValues[key] { out[key] = v } }
    return out
}
let forward = argsInserted(in: argKeys)
let backward = argsInserted(in: Array(argKeys.reversed()))
let shuffled = argsInserted(in: [argKeys[2], argKeys[0], argKeys[4], argKeys[1], argKeys[3]])
checkEq("insertion order does not change the bytes (forward vs backward)",
        emittedArguments(forward), emittedArguments(backward))
checkEq("…nor a shuffled insertion order",
        emittedArguments(shuffled), emittedArguments(forward))

// 5. A whole conversation rebuilt the way `reloadMessagesFromDB` does it:
//    parse the stored JSON, rebuild every dictionary in reverse key order, and
//    re-emit. Bytes must not move anywhere — including the tool arguments.
func reordered(_ value: Any) -> Any {
    if let dict = value as? JSONObj {
        var out: JSONObj = [:]
        for key in dict.keys.sorted().reversed() {
            if let v = dict[key] { out[key] = reordered(v) }
        }
        return out
    }
    if let array = value as? [Any] { return array.map { reordered($0) } }
    return value
}

let liveHistory = history(turns: 6, imageEvery: 3)
let rebuiltHistory: [JSONObj] = liveHistory.map { (message: JSONObj) -> JSONObj in
    let stored = jsonText(message)
    let parsed = parseObject(stored)
    return (reordered(parsed) as? JSONObj) ?? parsed
}
let liveTurn = Turn(tools: toolsFixture,
                    systemStatic: staticForMemory,
                    systemDynamic: memoryV1 + memoryStatusEnabled,
                    messages: liveHistory)
let rebuiltTurn = Turn(tools: toolsFixture,
                       systemStatic: staticForMemory,
                       systemDynamic: memoryV1 + memoryStatusEnabled,
                       messages: rebuiltHistory)
checkEq("a six-turn history rebuilt from storage re-emits byte-identically",
        rebuiltTurn.body, liveTurn.body)

// 6. The consequence at body level: appending a message keeps the previous
//    prefix (only the closing bracket of the messages array moves).
let appendedTurn = Turn(tools: toolsFixture,
                        systemStatic: staticForMemory,
                        systemDynamic: memoryV1 + memoryStatusEnabled,
                        messages: rebuiltHistory + [userMessage("继续")])
checkGE("an appended message keeps the previous body as a prefix",
        commonPrefixLength(liveTurn.cachePrefix, appendedTurn.cachePrefix),
        liveTurn.cachePrefixLength - 1)

// 7. A note on the failure mode this defends against: an unsorted dump is a
//    different byte stream from the canonical one, so the cache cannot match.
let unsortedDump = "{\"b\":2,\"a\":1}"
check("control: an unsorted dump is a different prefix from the canonical one",
      commonPrefixLength(unsortedDump, jsonText(flatFixture)) < unsortedDump.utf8.count)

let openAISource = sourceFile("Providers/OpenAI/OpenAIAgentProvider.swift")
// Every place that turns a stored `input` dictionary back into wire bytes.
// Today: Chat Completions (:1474), Responses (:1909) and Responses-tool (:2107).
let argsDeclarations = occurrences(of: "let argsJSON = ", in: openAISource)
    + occurrences(of: "let argsStr = ", in: openAISource)
let canonicalDeclarations = occurrences(of:
    "let argsJSON = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]))",
    in: openAISource)
    + occurrences(of:
    "let argsStr = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]))",
    in: openAISource)
checkEq("product: every tool-argument encoding goes through .sortedKeys",
        canonicalDeclarations, argsDeclarations)
checkEq("product: the Chat-Completions, Responses and Responses-tool paths are all covered",
        argsDeclarations, 3)
checkEq("product: every encoded value is actually emitted as `arguments`",
        occurrences(of: "\"arguments\": args", in: openAISource), argsDeclarations)

let oauthSource = sourceFile("Providers/Anthropic/OAuthHTTPClient.swift")
if let normalizeBody = between(oauthSource, "static func normalizeKeyOrder", "\n    }") {
    check("product: normalizeKeyOrder re-serialises the whole body with .sortedKeys",
          normalizeBody.contains("options: [.sortedKeys]"))
} else {
    check("product: normalizeKeyOrder found", false)
}
checkEq("product: both Anthropic patch chains normalise key order",
        occurrences(of: "RequestBodyPatcher.normalizeKeyOrder(in: mutable)", in: oauthSource), 2)
if let normalizeIdx = oauthSource.range(of: "RequestBodyPatcher.normalizeKeyOrder(in: mutable)"),
   let toolsIdx = oauthSource.range(of: "RequestBodyPatcher.injectToolsCacheControl(into: mutable)") {
    check("product: the body is normalised BEFORE the cache_control patchers run",
          normalizeIdx.lowerBound < toolsIdx.lowerBound)
} else {
    check("product: the Anthropic patch chain anchors found", false)
}

// The OpenAI-compatible path has no equivalent of `normalizeKeyOrder`, so every
// conversation body has to be emitted with `.sortedKeys` itself. (The one
// unsorted encode is `/images/generations`, a single-shot request with no
// conversation and therefore no prefix to protect.)
let openAIBodySource = sourceFile("Providers/OpenAI/OpenAIProvider.swift")
checkEq("product: all four chat/responses bodies are emitted with sorted keys",
        occurrences(of: "request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])",
                    in: openAIBodySource)
        + occurrences(of: "request.httpBody = try JSONSerialization.data(withJSONObject: bodyObject, options: [.sortedKeys])",
                      in: openAIBodySource),
        4)
check("product: the only unsorted body encode is the image-generation endpoint",
      occurrences(of: "request.httpBody = try JSONSerialization.data(withJSONObject: body)",
                  in: openAIBodySource) == 1
        && openAIBodySource.contains("/images/generations"))

// MARK: - [5] images: 20 → 21
//
// The failure this pins: `trimOldImagesFromHistory` rewrites the *oldest*
// message that carries an image, and every rewrite invalidates the prefix from
// that message onward. Dropping one image at a time therefore costs one full
// miss per image; dropping 20 → 10 in one pass costs one miss per ten images.
// `kImageContextTrimTarget` is the batched landing point, and it is gated by
// the optimisation switch (App Default keeps the old one-at-a-time behaviour
// for an A/B run).

print("\n▶️  [5] images 20 → 21 — eviction must land on kImageContextTrimTarget")

let vmSource = sourceFile("Agent/Chat/AIChatViewModel.swift")
let keepCount = intConstant("kImageContextKeepCount", in: vmSource) ?? -1
let batchTarget = intConstant("kImageContextTrimTarget", in: vmSource) ?? -1
checkEq("kImageContextKeepCount is still 20", keepCount, 20)
checkEq("kImageContextTrimTarget is still 10", batchTarget, 10)

struct CtxMessage {
    var role: String
    var text: String
    var imageCount: Int
    var placeholderCount: Int = 0
}

/// Port of `trimOldImagesFromHistory`'s counting + batching
/// (AIChatViewModel+Offloading.swift:268-395):
///     guard totalImages > keep else { return }
///     let trimTarget = isOptimized ? min(kImageContextTrimTarget, keep - 1) : keep
///     evictCount = totalImages - trimTarget     // oldest first, single pass
func trimOldImages(_ messages: inout [CtxMessage], optimized: Bool) -> (total: Int, evicted: Int) {
    var total = 0
    for message in messages { total += message.imageCount }
    guard total > keepCount else { return (total, 0) }
    let target = optimized ? Swift.min(batchTarget, keepCount - 1) : keepCount
    let evictCount = total - target
    var evicted = 0
    for i in messages.indices {
        if evicted >= evictCount { break }
        while messages[i].imageCount > 0 && evicted < evictCount {
            messages[i].imageCount -= 1
            messages[i].placeholderCount += 1
            evicted += 1
        }
    }
    return (total, evicted)
}

func imageHistory(_ images: Int) -> [CtxMessage] {
    let count = Swift.max(1, images)
    return (1...count).map { CtxMessage(role: "user", text: "screenshot \($0)", imageCount: 1) }
}

func totalImages(_ messages: [CtxMessage]) -> Int { messages.reduce(0) { $0 + $1.imageCount } }

var at20 = imageHistory(20)
let trim20 = trimOldImages(&at20, optimized: true)
checkEq("20 images are exactly at the trip-wire: nothing evicted", trim20.evicted, 0)
checkEq("…and all 20 stay in context", totalImages(at20), 20)

var at21 = imageHistory(21)
let trim21 = trimOldImages(&at21, optimized: true)
checkEq("21st image trips the wire", trim21.total, 21)
checkEq("optimized: the count lands back on kImageContextTrimTarget",
        totalImages(at21), batchTarget)
checkEq("…evicting 11 in one pass, not 1", trim21.evicted, 11)
check("…keeping the newest 10 and emptying the oldest 11",
      at21.suffix(10).allSatisfy { $0.imageCount == 1 }
        && at21.dropLast(10).allSatisfy { $0.imageCount == 0 })
checkEq("…with one placeholder per evicted image",
        at21.reduce(0) { $0 + $1.placeholderCount }, 11)

var defaultAt21 = imageHistory(21)
let trimDefault = trimOldImages(&defaultAt21, optimized: false)
checkEq("App Default evicts a single image (the old behaviour)", trimDefault.evicted, 1)
checkEq("…and keeps 20 in context", totalImages(defaultAt21), keepCount)

// Body-level: after the eviction the rewrite starts at the OLDEST image, and
// everything before it — tools, both system blocks, the first user message —
// is still a shared prefix with the previous turn.
func withoutImage(_ message: JSONObj) -> JSONObj {
    guard var content = message["content"] as? [JSONObj] else { return message }
    content.removeAll { ($0["type"] as? String) == "image" }
    content.append(["type": "text",
                    "text": "[image omitted to save context — 1280×2778, 240 KB — "
                        + "original: /var/minis/workspace/shot.png, use read_image to view again]"])
    var out = message
    out["content"] = content
    return out
}

let turn20Images = Turn(tools: toolsFixture,
                        systemStatic: staticForMemory,
                        systemDynamic: memoryV1 + memoryStatusEnabled,
                        messages: history(turns: 20, imageEvery: 1))
var history21Trimmed = history(turns: 21, imageEvery: 1)
// Each turn contributes 4 messages; the tool result carrying the image is the
// third of each group. The 11 oldest images are the ones evicted.
for k in 0..<11 { history21Trimmed[2 + 4 * k] = withoutImage(history21Trimmed[2 + 4 * k]) }
let turn21Images = Turn(tools: toolsFixture,
                        systemStatic: staticForMemory,
                        systemDynamic: memoryV1 + memoryStatusEnabled,
                        messages: history21Trimmed)
let evictionPrefix = commonPrefixLength(turn20Images.cachePrefix, turn21Images.cachePrefix)
checkGE("the system blocks survive an image eviction", evictionPrefix, turn20Images.staticBlockEnd)
check("the rewrite starts inside the oldest image message, not at the newest one",
      evictionPrefix > turn20Images.messageOffset(2) && evictionPrefix < turn20Images.messageOffset(3))
check("the newest image is still in the body",
      jsonText(history21Trimmed[2 + 4 * 20]).contains("\"type\":\"image\""))

// The payoff: once the batch trim has landed on 10, the next `batchTarget`
// images append without rewriting anything.
var stream = imageHistory(21)
_ = trimOldImages(&stream, optimized: true)
var graceEvictions = 0
for _ in 0..<batchTarget {
    stream.append(CtxMessage(role: "user", text: "next", imageCount: 1))
    graceEvictions += trimOldImages(&stream, optimized: true).evicted
}
checkEq("after a batch trim, \(batchTarget) more turns append with no rewrite",
        graceEvictions, 0)
checkEq("…and the count is back at the trip-wire, not over it",
        totalImages(stream), keepCount)

/// Number of turns that had to rewrite old history while 100 images arrived.
func rewriteEvents(images: Int, optimized: Bool) -> Int {
    var stream: [CtxMessage] = []
    var events = 0
    for i in 1...images {
        stream.append(CtxMessage(role: "user", text: "shot \(i)", imageCount: 1))
        if trimOldImages(&stream, optimized: optimized).evicted > 0 { events += 1 }
    }
    return events
}
let optimizedEvents = rewriteEvents(images: 100, optimized: true)
let defaultEvents = rewriteEvents(images: 100, optimized: false)
checkEq("100 images → 8 prefix-invalidating rewrites when batched", optimizedEvents, 8)
checkEq("100 images → 80 rewrites one-at-a-time", defaultEvents, 80)
check("batching is at least 5x cheaper in rewrites", optimizedEvents * 5 <= defaultEvents)
print("  📊 100 images: \(optimizedEvents) rewrites (Optimized) vs \(defaultEvents) (App Default)")

let offloadSource = sourceFile("Agent/Chat/AIChatViewModel+Offloading.swift")
check("product: the trip-wire is still `totalImages > keep`",
      offloadSource.contains("guard totalImages > keep else { return }"))
check("product: the batch target is gated by the optimisation switch",
      offloadSource.contains("let trimTarget = ModelOptimizationSettings.isOptimized"))
if let trimExpr = between(offloadSource,
                          "let trimTarget = ModelOptimizationSettings.isOptimized",
                          "let evictCount") {
    check("product: optimized clamps the target below the trip-wire",
          trimExpr.contains("min(Self.kImageContextTrimTarget, keep - 1)"))
    check("product: App Default lands on `keep` (one at a time)",
          trimExpr.contains(": keep"))
} else {
    check("product: the trimTarget expression found", false)
}
check("product: eviction still walks the history oldest-first in one pass",
      offloadSource.contains("for mi in agentHistory.indices"))

// MARK: - [6] the optimisation switch
//
// What has to stay true:
//   - `optimized` → true, `default` → false, on every key that carries the
//     choice (per-model → legacy global);
//   - the per-model key wins over the global mode, for DeepSeek and Claude only;
//   - the answer does NOT depend on `agent.linux.acceleration.mode`, which is
//     the engine setting (jit / source / optimized). Turning JIT on is a speed
//     choice; it must not silently turn the prompt-cache work off. That is the
//     whole point of having a separate switch — and it is where the current
//     product deviates (BUG-1 below, recorded as a KNOWN GAP, not patched).
//
// Resolved in two halves:
//   [6a] a port of the resolution rules, exercised directly;
//   [6b] the SHIPPING enums, extracted from ToolsSettingsView.swift and
//        compiled on their own, then diffed against the port;
//   [6c] source guards, so the extraction anchors cannot drift silently.

print("\n▶️  [6] ModelOptimizationSettings — the switch must stay a switch")

/// The key/value store, reduced to what the resolution reads.
struct DefaultsStore {
    var values: [String: String] = [:]
    func string(_ key: String) -> String? { values[key] }
}

/// Port of `ModelOptimizationSettings` (ToolsSettingsView.swift:322-410),
/// including the resolution order:
///   per-model key (DeepSeek/Claude only) → global mode,
///   global mode = acceleration mode → legacy key → "optimized".
enum OptimizationSwitch {
    static let optimized = "optimized"
    static let compat = "default"
    static let legacyModeKey = "agent.model.optimization.mode"
    static let perModelPrefix = "agent.model.optimization."
    static let activeModelKey = "agent.model.activeModelID"
    static let accelerationModeKey = "agent.linux.acceleration.mode"

    static func supportsPerModel(_ modelID: String) -> Bool {
        let id = modelID.lowercased()
        return id.contains("deepseek") || id.contains("claude")
    }

    static func globalMode(_ d: DefaultsStore) -> String {
        if let mode = d.string(accelerationModeKey) {
            return mode == optimized ? optimized : compat
        }
        if let legacy = d.string(legacyModeKey) {
            return legacy == compat ? compat : optimized
        }
        return optimized
    }

    static func mode(_ d: DefaultsStore, for modelID: String?) -> String {
        guard let modelID, supportsPerModel(modelID) else { return globalMode(d) }
        guard let stored = d.string(perModelPrefix + modelID), !stored.isEmpty else {
            return globalMode(d)
        }
        return stored == optimized ? optimized : compat
    }

    static func isOptimized(_ d: DefaultsStore) -> Bool {
        isOptimized(d, for: d.string(activeModelKey))
    }

    static func isOptimized(_ d: DefaultsStore, for modelID: String?) -> Bool {
        mode(d, for: modelID) == optimized
    }
}

/// One row of the resolution matrix. `strict == false` marks a row where the
/// product currently answers differently from the contract: recorded as a
/// KNOWN GAP and flipped to a hard assertion once the product is fixed.
struct GateScenario {
    let id: String
    let acceleration: String?
    let legacy: String?
    let perModelID: String?
    let perModelValue: String?
    let activeModel: String?
    let expected: Bool
    let strict: Bool
}

let gateScenarios: [GateScenario] = [
    GateScenario(id: "nothing stored → optimized (app default)", acceleration: nil, legacy: nil,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: true, strict: true),
    GateScenario(id: "global value = optimized → true", acceleration: OptimizationSwitch.optimized, legacy: nil,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: true, strict: true),
    GateScenario(id: "global value = default → false", acceleration: OptimizationSwitch.compat, legacy: nil,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: false, strict: true),
    GateScenario(id: "legacy key optimized (no engine key) → true", acceleration: nil, legacy: OptimizationSwitch.optimized,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: true, strict: true),
    GateScenario(id: "legacy key default (no engine key) → false", acceleration: nil, legacy: OptimizationSwitch.compat,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: false, strict: true),
    GateScenario(id: "engine key wins over the legacy key", acceleration: OptimizationSwitch.optimized, legacy: OptimizationSwitch.compat,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: true, strict: true),
    GateScenario(id: "per-model default beats global optimized", acceleration: OptimizationSwitch.optimized, legacy: nil,
                 perModelID: "claude-opus-5", perModelValue: OptimizationSwitch.compat,
                 activeModel: "claude-opus-5", expected: false, strict: true),
    GateScenario(id: "per-model optimized beats engine jit", acceleration: "jit", legacy: nil,
                 perModelID: "claude-opus-5", perModelValue: OptimizationSwitch.optimized,
                 activeModel: "claude-opus-5", expected: true, strict: true),
    GateScenario(id: "per-model key ignored for a non-Claude/DeepSeek model", acceleration: nil, legacy: nil,
                 perModelID: "gpt-5", perModelValue: OptimizationSwitch.compat,
                 activeModel: "gpt-5", expected: true, strict: true),
    GateScenario(id: "deepseek has a per-model switch too", acceleration: nil, legacy: nil,
                 perModelID: "deepseek-v4-pro", perModelValue: OptimizationSwitch.compat,
                 activeModel: "deepseek-v4-pro", expected: false, strict: true),
    GateScenario(id: "empty stored value falls back to the global mode", acceleration: nil, legacy: nil,
                 perModelID: "claude-opus-5", perModelValue: "", activeModel: "claude-opus-5",
                 expected: true, strict: true),
    GateScenario(id: "unknown stored value reads as default", acceleration: nil, legacy: nil,
                 perModelID: "claude-opus-5", perModelValue: "bogus", activeModel: "claude-opus-5",
                 expected: false, strict: true),
    GateScenario(id: "no active model → global mode", acceleration: OptimizationSwitch.optimized, legacy: nil,
                 perModelID: "claude-opus-5", perModelValue: OptimizationSwitch.compat,
                 activeModel: nil, expected: true, strict: true),
    // The contract from the task: the engine mode is not the optimisation mode.
    GateScenario(id: "engine jit alone → still optimized", acceleration: "jit", legacy: nil,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: true, strict: false),
    GateScenario(id: "engine source alone → still optimized", acceleration: "source", legacy: nil,
                 perModelID: nil, perModelValue: nil, activeModel: nil, expected: true, strict: false),
]

/// Every scenario id must survive the child harness's `R|id|bit` protocol.
check("scenario ids are parseable (no `|`, no newline)",
      gateScenarios.allSatisfy { !$0.id.contains("|") && !$0.id.contains("\n") })

func gateDefaults(_ scenario: GateScenario) -> DefaultsStore {
    var d = DefaultsStore()
    if let v = scenario.acceleration { d.values[OptimizationSwitch.accelerationModeKey] = v }
    if let v = scenario.legacy { d.values[OptimizationSwitch.legacyModeKey] = v }
    if let id = scenario.perModelID, let v = scenario.perModelValue {
        d.values[OptimizationSwitch.perModelPrefix + id] = v
    }
    if let v = scenario.activeModel { d.values[OptimizationSwitch.activeModelKey] = v }
    return d
}

print("\n  [6a] port of the resolution rules")
var mirrorAnswers: [String: Bool] = [:]
for scenario in gateScenarios {
    let actual = OptimizationSwitch.isOptimized(gateDefaults(scenario))
    mirrorAnswers[scenario.id] = actual
    if actual == scenario.expected {
        print("  ✅ \(scenario.id)")
    } else if scenario.strict {
        print("  ❌ \(scenario.id) — expected \(scenario.expected), got \(actual)")
        failures += 1
    } else {
        print("  ⚠️  KNOWN GAP: \(scenario.id) — contract says \(scenario.expected), product says \(actual)")
    }
}

// `isOptimized(for:)` — the call sites that DO know the model id — must agree
// with the active-model resolution and must not be fooled by another model's key.
var perModelOnly = DefaultsStore()
perModelOnly.values[OptimizationSwitch.perModelPrefix + "claude-opus-5"] = OptimizationSwitch.compat
check("explicit model id: claude with a per-model default → false",
      OptimizationSwitch.isOptimized(perModelOnly, for: "claude-opus-5") == false)
check("explicit model id: gpt-5 ignores claude's key and follows the global mode",
      OptimizationSwitch.isOptimized(perModelOnly, for: "gpt-5") == true)
check("explicit model id: nil falls back to the global mode",
      OptimizationSwitch.isOptimized(perModelOnly, for: nil) == true)
check("supportsPerModel recognises the two tuned families only",
      OptimizationSwitch.supportsPerModel("Claude-Opus-5")
        && OptimizationSwitch.supportsPerModel("deepseek-v4-pro")
        && !OptimizationSwitch.supportsPerModel("gpt-5"))

// [6b] The shipping code, compiled on its own. This is what makes [6a] more
// than a mirror: if the product changes its resolution order and the port is
// not updated, the two disagree and this fails.
print("\n  [6b] the shipping enums, compiled standalone (needs swiftc)")

let settingsSource = sourceFile("Views/Settings/ToolsSettingsView.swift")
let gateBlock = between(settingsSource, "// MARK: - Acceleration modes", "// MARK: - JIT bootstrap")
let gateBlockFound = gateBlock.map {
    $0.contains("enum LinuxAcceleration") && $0.contains("enum ModelOptimizationSettings")
} ?? false
check("product: the two enums are extractable between their MARK comments", gateBlockFound)

func runProcess(_ executable: String, _ arguments: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

func findSwiftc() -> String? {
    let fm = FileManager.default
    if fm.isExecutableFile(atPath: "/usr/bin/xcrun") {
        let probe = runProcess("/usr/bin/xcrun", ["--find", "swiftc"])
        if probe.0 == 0 {
            let path = probe.1.trimmingCharacters(in: .whitespacesAndNewlines)
            if fm.isExecutableFile(atPath: path) { return path }
        }
    }
    for candidate in ["/usr/bin/swiftc", "/usr/local/bin/swiftc", "/opt/swift/usr/bin/swiftc"] {
        if fm.isExecutableFile(atPath: candidate) { return candidate }
    }
    return nil
}

/// Swift string literal for generated source (the scenarios are ASCII).
func swiftLiteral(_ value: String?) -> String {
    guard let value = value else { return "nil" }
    let escaped = value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    return "\"" + escaped + "\""
}

if let swiftc = findSwiftc(), let block = gateBlock, gateBlockFound {
    let caseLines = gateScenarios.map { scenario in
        "runCase(\(swiftLiteral(scenario.id)), accel: \(swiftLiteral(scenario.acceleration)), "
            + "legacy: \(swiftLiteral(scenario.legacy)), perModelID: \(swiftLiteral(scenario.perModelID)), "
            + "perModelValue: \(swiftLiteral(scenario.perModelValue)), "
            + "active: \(swiftLiteral(scenario.activeModel)))"
    }.joined(separator: "\n")

    let childSource = """
    import Foundation

    func clearAll(_ d: UserDefaults) {
        for key in [LinuxAcceleration.modeKey,
                    ModelOptimizationSettings.legacyModeKey,
                    ModelOptimizationSettings.activeModelKey] {
            d.removeObject(forKey: key)
        }
        for model in ["claude-opus-5", "deepseek-v4-pro", "gpt-5"] {
            d.removeObject(forKey: ModelOptimizationSettings.perModelPrefix + model)
        }
    }

    func runCase(_ id: String, accel: String?, legacy: String?,
                 perModelID: String?, perModelValue: String?, active: String?) {
        let d = UserDefaults.standard
        clearAll(d)
        if let accel = accel { d.set(accel, forKey: LinuxAcceleration.modeKey) }
        if let legacy = legacy { d.set(legacy, forKey: ModelOptimizationSettings.legacyModeKey) }
        if let perModelID = perModelID, let perModelValue = perModelValue {
            d.set(perModelValue, forKey: ModelOptimizationSettings.key(for: perModelID))
        }
        if let active = active { d.set(active, forKey: ModelOptimizationSettings.activeModelKey) }
        d.synchronize()
        print("R|\\(id)|\\(ModelOptimizationSettings.isOptimized ? 1 : 0)")
    }

    clearAll(UserDefaults.standard)

    \(caseLines)
    """

    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("cache-gate-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    let gateFile = tmp.appendingPathComponent("Gate.swift")
    let mainFile = tmp.appendingPathComponent("main.swift")
    let binary = tmp.appendingPathComponent("gate")
    try? ("import Foundation\n\n" + block).write(to: gateFile, atomically: true, encoding: .utf8)
    try? childSource.write(to: mainFile, atomically: true, encoding: .utf8)

    let compiled = runProcess(swiftc, ["-suppress-warnings",
                                       gateFile.path, mainFile.path, "-o", binary.path])
    check("the shipping switch compiles on its own", compiled.0 == 0)
    if compiled.0 != 0 {
        print(compiled.1)
    } else {
        let ran = runProcess(binary.path, [])
        check("the shipping-code harness exits cleanly", ran.0 == 0)
        var shipped: [String: Bool] = [:]
        for line in ran.1.split(separator: "\n") where line.hasPrefix("R|") {
            let parts = line.split(separator: "|").map(String.init)
            if parts.count == 3, let bit = Int(parts[2]) { shipped[parts[1]] = bit == 1 }
        }
        checkEq("every scenario ran against the shipping code",
                shipped.count, gateScenarios.count)
        var drift: [String] = []
        for scenario in gateScenarios {
            guard let fromShipping = shipped[scenario.id] else {
                drift.append("\(scenario.id): missing from the shipping run")
                continue
            }
            if let fromPort = mirrorAnswers[scenario.id], fromShipping != fromPort {
                drift.append("\(scenario.id): shipping=\(fromShipping) port=\(fromPort)")
            }
        }
        check("the port agrees with the shipping code on all \(gateScenarios.count) scenarios",
              drift.isEmpty)
        for line in drift.prefix(5) { print("     drift — \(line)") }
    }
    try? FileManager.default.removeItem(at: tmp)
} else {
    print("  ⚠️  SKIP: no swiftc here — [6b] runs on macOS/CI. The port in [6a] is still exercised.")
}

// The gap itself: the engine mode currently decides the optimisation mode.
let gapScenarios = gateScenarios.filter { !$0.strict }
let gapClosed = gapScenarios.allSatisfy { mirrorAnswers[$0.id] == $0.expected }
gap("isOptimized must not be decided by agent.linux.acceleration.mode "
    + "(jit/source currently turn the cache optimisations off), see BUG-1",
    gapClosed)

print("\n  [6c] source guards")
check("product: `optimized` is still \"optimized\"",
      settingsSource.contains("static let optimized = \"optimized\""))
check("product: `compat` is still \"default\"",
      settingsSource.contains("static let compat = \"default\""))
check("product: the legacy global key is still agent.model.optimization.mode",
      settingsSource.contains("legacyModeKey = \"agent.model.optimization.mode\""))
check("product: the per-model prefix is still agent.model.optimization.",
      settingsSource.contains("perModelPrefix = \"agent.model.optimization.\""))
check("product: the active-model key is still agent.model.activeModelID",
      settingsSource.contains("activeModelKey = \"agent.model.activeModelID\""))
check("product: only DeepSeek and Claude get a per-model switch",
      settingsSource.contains("id.contains(\"deepseek\") || id.contains(\"claude\")"))
if let isOptimizedBody = between(settingsSource,
                                 "nonisolated static var isOptimized: Bool {", "\n    }") {
    check("product: isOptimized resolves the per-model key against the active model",
          isOptimizedBody.contains("isOptimized(for: UserDefaults.standard.string(forKey: activeModelKey))"))
} else {
    check("product: isOptimized's body found", false)
}
if let globalModeBody = between(settingsSource, "nonisolated static var globalMode: String {", "\n    }") {
    let coupled = globalModeBody.contains("LinuxAcceleration.modeKey")
    print("  ℹ️  globalMode consults \(OptimizationSwitch.accelerationModeKey): \(coupled) — BUG-1")
} else {
    check("product: globalMode's body found", false)
}

// The same switch gates the tools cache TTL and the whole request path.
let ttlGate = occurrences(of: "if ModelOptimizationSettings.isOptimized,", in: oauthSource)
check("product: the 1h tools TTL is gated by the switch as well", ttlGate >= 1)
check("product: the prompt/time/image paths all read the switch",
      occurrences(of: "ModelOptimizationSettings.isOptimized", in: promptSource) >= 1
        && occurrences(of: "ModelOptimizationSettings.isOptimized", in: offloadSource) >= 1)

// MARK: - Summary

print("\n" + String(repeating: "─", count: 68))
if !gaps.isEmpty {
    print("⚠️  \(gaps.count) KNOWN GAP(S) recorded (not failures — see the report):")
    for entry in gaps { print("   • \(entry)") }
}
if failures == 0 {
    print("✅ All cache-prefix regression tests passed")
    exit(0)
} else {
    print("❌ \(failures) failure(s)")
    exit(1)
}
