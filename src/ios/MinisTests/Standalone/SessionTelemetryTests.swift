#!/usr/bin/env swift
// [T-ios-composer-telemetry] The composer's dashboard strip shows the CURRENT
// session's cumulative tokens, provider-reported cache hit, context-window
// occupancy and streaming output speed — plus, since
// [T-ios-composer-telemetry-ttft], the latest turn's measured first-token
// latency.
//
// The risky parts are not the arithmetic but the honesty rules around it:
//
//   [1] a reading belongs to exactly one session (no session → no reading),
//   [2] missing usage stays missing (no context report → no "0%"; an all-zero
//       session → no strip at all, instead of a row of zeroes),
//   [3] the cache-hit definition is the provider's (cache read over billed
//       input), not an estimate,
//   [4] the strip reads session-scoped state only, is rebuilt per session and
//       is quiet while a session is still loading.
//   [5] the output speed is a measurement, not a default: 0 / negative /
//       non-finite values mean "nothing measured yet" and produce no segment.
//   [6] the first-token latency is a measurement, not a default: nil / 0 /
//       negative / non-finite values omit the segment; a real value formats as
//       "820ms" under a second and "1.2s" from one second up, and sits after
//       Output; narrow layouts keep it on the same compact, scaled row.
//   [7] first-token event classification + clock: only real output events
//       (non-empty text/thinking/tool-input/reasoning deltas, streamActivity)
//       mark the instant; metadata never does; first mark wins across retries;
//       wall-clock anomalies yield nil; a failed/cancelled call returns none.
//   [8] the view model keeps latest valid display readings per session, clears
//       on rebind, restores only the matching session, and rejects stale writes.
//
// Run: swift SessionTelemetryTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}
func occurrences(of needle: String, in haystack: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    return haystack.components(separatedBy: needle).count - 1
}

// MARK: - [1-3] The maths, mirrored from SessionTelemetry

struct Reading {
    let sessionId: String
    let input: Int
    let output: Int
    let cacheRead: Int
    let cacheWrite: Int
    let used: Int
    let window: Int
    let outputSpeed: Double?
    let firstToken: Double?
    let compactionCount: Int

    var total: Int { input + output + cacheRead + cacheWrite }
    var billableInput: Int { input + cacheRead + cacheWrite }
    var cacheHitPercent: Double? {
        guard cacheRead > 0, billableInput > 0 else { return nil }
        return Double(cacheRead) / Double(billableInput) * 100
    }
    var hasContext: Bool { used > 0 && window > 0 }
    var percent: Int? {
        guard hasContext else { return nil }
        return min(100, max(0, Int((Double(used) / Double(window) * 100).rounded())))
    }
    var isEmpty: Bool {
        total == 0 && !hasContext && outputSpeed == nil && firstToken == nil && compactionCount == 0
    }
}

func make(_ sessionId: String?, input: Int, output: Int, cacheRead: Int, cacheWrite: Int,
          used: Int, window: Int, outputSpeed: Double? = nil,
          firstToken: Double? = nil, compactionCount: Int = 0) -> Reading? {
    guard let sessionId, !sessionId.isEmpty else { return nil }
    let speed = outputSpeed.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    // [T-ios-composer-telemetry-ttft] Mirror SessionTelemetry.make's honesty
    // rule for the first-token reading: only a finite positive measurement
    // survives; everything else means "not measured".
    let ttft = firstToken.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    let reading = Reading(sessionId: sessionId,
                          input: max(0, input), output: max(0, output),
                          cacheRead: max(0, cacheRead), cacheWrite: max(0, cacheWrite),
                          used: used, window: window, outputSpeed: speed,
                          firstToken: ttft, compactionCount: max(0, compactionCount))
    return reading.isEmpty ? nil : reading
}

func compact(_ value: Int) -> String {
    if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
    if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
    return "\(value)"
}

/// [T-ios-composer-telemetry-ttft] Mirror SessionTelemetry.latency: "820ms"
/// under a second, "1.2s" from one second up, "—" for non-positive/non-finite.
func latencyLabel(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "—" }
    let milliseconds = (seconds * 1000).rounded()
    if milliseconds < 1000 { return String(format: "%.0fms", milliseconds) }
    return String(format: "%.1fs", seconds)
}

/// Mirror SessionTelemetryBar's compact icon/value segments by semantic id:
/// Tokens, optional Cache, optional Context, optional Output, optional First
/// Token — in that order. The visual bar omits these long textual labels.
func barParts(_ r: Reading) -> [String] {
    var parts = ["cylinder.split.1x2 \(compact(r.total)) tok"]
    if let hit = r.cacheHitPercent { parts.append("cache \(String(format: "%.0f%%", hit))") }
    if let pct = r.percent { parts.append("context-ring \(pct)% compacted \(r.compactionCount)") }
    if let speed = r.outputSpeed { parts.append("speedometer \(String(format: "%.1f tok/s", speed))") }
    if let ttft = r.firstToken { parts.append("timer \(latencyLabel(ttft))") }
    return parts
}

// No session, no reading — a draft chat must not borrow the previous figures.
check("no session → no strip", make(nil, input: 10, output: 20, cacheRead: 30, cacheWrite: 0, used: 100, window: 1000) == nil)
check("empty session id → no strip", make("", input: 10, output: 20, cacheRead: 30, cacheWrite: 0, used: 100, window: 1000) == nil)

// Nothing reported yet: no fabricated zeroes.
check("all-zero usage → no strip", make("s1", input: 0, output: 0, cacheRead: 0, cacheWrite: 0, used: 0, window: 0) == nil)

let mixed = make("s1", input: 1_000, output: 500, cacheRead: 3_000, cacheWrite: 500, used: 20_000, window: 200_000)
check("total counts output and cache too", mixed?.total == 5_000)
check("billed input includes cache read and write", mixed?.billableInput == 4_500)
check("cache hit = cacheRead / billed input", abs((mixed?.cacheHitPercent ?? 0) - 3000.0 / 4500.0 * 100) < 0.0001)
check("context percent = used / window", mixed?.percent == 10)
check("reading keeps its own session id", mixed?.sessionId == "s1")

// Cache hit is a provider figure: nothing read from cache means "unknown", not 0%.
let noCache = make("s1", input: 1_000, output: 100, cacheRead: 0, cacheWrite: 0, used: 1_000, window: 100_000)
check("no cache read → no cache segment", noCache?.cacheHitPercent == nil)
check("cache write alone is not a hit", make("s1", input: 10, output: 10, cacheRead: 0, cacheWrite: 900, used: 0, window: 0)?.cacheHitPercent == nil)

// Context needs BOTH sides. A model without a known window must not print a %.
check("missing window → no context segment",
      make("s1", input: 100, output: 100, cacheRead: 0, cacheWrite: 0, used: 100, window: 0)?.percent == nil)
check("missing used figure → no context segment",
      make("s1", input: 100, output: 100, cacheRead: 0, cacheWrite: 0, used: 0, window: 100_000)?.percent == nil)
check("a token-only session still renders (context segment simply absent)",
      make("s1", input: 100, output: 100, cacheRead: 0, cacheWrite: 0, used: 0, window: 0)?.percent == nil)

// Clamping and rounding.
check("over-window is clamped to 100%",
      make("s1", input: 1, output: 1, cacheRead: 0, cacheWrite: 0, used: 250_000, window: 200_000)?.percent == 100)
check("percent rounds to nearest", make("s1", input: 1, output: 1, cacheRead: 0, cacheWrite: 0, used: 1, window: 3)?.percent == 33)
check("full window is 100%", make("s1", input: 1, output: 1, cacheRead: 0, cacheWrite: 0, used: 100, window: 100)?.percent == 100)

// Corrupt reload guard: negative counters contribute nothing.
let negative = make("s1", input: -500, output: 100, cacheRead: 0, cacheWrite: 0, used: 0, window: 0)
check("negative counters are clamped", negative?.total == 100)
let compactions = make("s1", input: 2, output: 3, cacheRead: 0, cacheWrite: 0,
                       used: 10, window: 200, compactionCount: 7)
check("session compaction count is passed through", compactions?.compactionCount == 7)
check("negative session compaction count is clamped to zero",
      make("s1", input: 2, output: 0, cacheRead: 0, cacheWrite: 0,
           used: 10, window: 200, compactionCount: -9)?.compactionCount == 0)
check("persisted compactions alone still make a reading worth showing",
      make("s1", input: 0, output: 0, cacheRead: 0, cacheWrite: 0,
           used: 0, window: 0, compactionCount: 2)?.compactionCount == 2)

// Switching sessions replaces the figures rather than adding to them.
let first = make("s1", input: 10, output: 20, cacheRead: 0, cacheWrite: 0, used: 0, window: 0)
let second = make("s2", input: 1, output: 2, cacheRead: 0, cacheWrite: 0, used: 0, window: 0)
check("each session has its own reading", first?.sessionId == "s1" && second?.sessionId == "s2" && first?.total != second?.total)

// Formatting matches the usage sheet's compaction.
check("compaction 999", compact(999) == "999")
check("compaction 1000", compact(1_000) == "1.0K")
check("compaction 12_345", compact(12_345) == "12.3K")
check("compaction 1_234_567", compact(1_234_567) == "1.2M")

// MARK: - [4] Wiring: session-scoped, rebuilt per session, quiet while loading

let model = source("Views/Chat/AIChatView/Support/SessionTelemetry.swift")
let bar = source("Views/Chat/AIChatView/Composer/SessionTelemetryBar.swift")
let inputBar = source("Views/Chat/AIChatView/AIChatView+InputBar.swift")
let outputTelemetry = source("Agent/Chat/AIChatViewModel.swift")
let pureModel = model

check("the model refuses to build without a session id",
      model.contains("guard let sessionId, !sessionId.isEmpty else { return nil }"))
check("an all-zero reading is dropped, not rendered",
      model.contains("return reading.isEmpty ? nil : reading"))
check("context requires both sides",
      model.contains("context: (usedContext > 0 && window > 0)"))
check("cache hit is cacheRead over billed input",
      model.contains("guard cacheReadTokens > 0, billableInputTokens > 0 else { return nil }")
      && model.contains("billableInputTokens: Int { inputTokens + cacheReadTokens + cacheWriteTokens }"))
check("the model holds no state and no persistence",
        !pureModel.contains("UserDefaults") && !pureModel.contains("static var cached") && !pureModel.contains("@Published"))
check("the pure reading carries a clamped optional compaction count",
      model.contains("let compactionCount: Int")
      && model.contains("compactionCount: Int = 0")
      && model.contains("compactionCount: max(0, compactionCount)"))
check("the cache-hit definition is documented as provider-reported",
      model.contains("provider's own `usage`"))

check("the strip is rendered only when a reading exists",
      inputBar.contains("if let telemetry = sessionTelemetry {"))
check("the strip is rebuilt per session instead of animating across sessions",
      inputBar.contains(".id(telemetry.sessionId)"))
check("the reading comes from the session's own counters",
      inputBar.contains("vm.sessionInputTokens")
      && inputBar.contains("vm.sessionOutputTokens")
      && inputBar.contains("vm.sessionCacheReadTokens")
      && inputBar.contains("vm.sessionCacheWriteTokens"))
check("the context figure is the published outbound usage",
      inputBar.contains("let usage = vm.contextUsage")
      && inputBar.contains("usedContext: usage?.usedTokens ?? 0")
       && inputBar.contains("window: usage?.windowTokens ?? 0"))
check("the context ring receives the VM's session compaction count",
      inputBar.contains("compactionCount: vm.sessionCompactionCount"))
check("total token segment uses database symbol without a tok suffix",
       bar.contains("symbol: \"cylinder.split.1x2\"")
        && bar.contains("SessionTelemetry.compact(telemetry.totalTokens)")
        && !bar.contains("SessionTelemetry.compact(telemetry.totalTokens) + \" tok\"")
       && source("Shared/Compat14/Compat14UI.swift").contains("\"cylinder.split.1x2\": [\"cylinder\", \"externaldrive\", \"internaldrive\"]"))
// [2026-12-21 device finding] The composer gauge must move in lock-step with
// the four neighbouring icons. The old ring carried `.animation(.easeOut(...))`
// on its outer HStack, which implicitly animated *layout* moves too and made the
// ring + percent lag/ghost for ~0.25s while the neighbours jumped with the
// keyboard transition. The trim/rotation geometry stays; the implicit animation
// must be gone, with no `.animation` anywhere inside `ContextUsageRing`.
let ringSource = String(bar[bar.range(of: "private struct ContextUsageRing")!.lowerBound...])
check("context usage uses trimmed circle with top-origin rotation and NO implicit layout animation",
      bar.contains("Circle()") && bar.contains(".trim(from: 0, to: min(1, max(0, fraction)))")
      && bar.contains(".rotationEffect(.degrees(-90))")
      && !ringSource.contains(".animation("))
check("context ring displays its session compaction count in a scalable label matched to the 18pt ring",
      bar.contains("Text(\"\\(max(0, compactionCount))\")")
      && bar.contains("size: TelemetryMetrics.compactionTextSize")
      && bar.contains("weight: .semibold, design: .monospaced")
      && bar.contains(".frame(width: TelemetryMetrics.iconSize, height: TelemetryMetrics.iconSize)"))
check("all five dashboard glyphs share one 18pt icon box (ring no longer 20pt)",
      bar.contains("static let iconSize: CGFloat = 18")
      && bar.contains("static let symbolPointSize: CGFloat = 15")
      && bar.contains("static let textSize: CGFloat = 11")
       && bar.contains("static let compactionTextSize: CGFloat = 10")
       && bar.contains("static let ringDiameter: CGFloat = 16")
       && bar.contains("static let ringLineWidth: CGFloat = 1.75")
      && bar.contains(".frame(width: TelemetryMetrics.iconSize,")
      && bar.contains("height: TelemetryMetrics.iconSize)"))
check("VoiceOver includes successful session compaction count",
      bar.contains("AppLocalized(\"compacted %d times\"")
      && bar.contains("telemetry.compactionCount"))
check("the strip is quiet while a session is still loading",
      inputBar.contains("guard !vm.isLoadingSession else { return nil }"))
check("tapping the strip opens the existing usage sheet",
      inputBar.contains("onOpenDetails: { showTokenUsage = true }")
      && source("Views/Chat/AIChatView/AIChatView.swift").contains("TokenUsageSheet(vm: cached.vm)"))
check("the strip cannot fabricate a percentage of its own",
      !bar.contains("usedTokens: 0") && bar.contains("telemetry.context"))
check("the strip renders this session's measured output speed",
      inputBar.contains("outputTokensPerSecond: vm.displayOutputTokensPerSecond")
      && model.contains("let outputTokensPerSecond: Double?")
      && bar.contains("telemetry.outputTokensPerSecond"))
check("the model sanitises the speed instead of the view guessing",
      model.contains("value.isFinite && value > 0 ? value : nil")
      && model.contains("outputTokensPerSecond == nil"))
check("the speed uses the same figure and unit as the usage sheet",
      bar.contains("Self.speed(speed)") && bar.contains("\"%.1f tok/s\"")
      && source("Views/Chat/AIChatView/Sheets/TokenUsageSheet.swift")
            .contains("String(format: \"%.1f tok/s\", speed)"))
check("the dashboard is centred, not pinned to the leading edge",
       bar.contains("Spacer(minLength: 0)\n            dashboard\n            Spacer(minLength: 0)"))
check("the dashboard stays one line and scales instead of wrapping",
       bar.contains(".lineLimit(1)")
       && bar.contains(".minimumScaleFactor(0.7)")
       && bar.contains(".fixedSize(horizontal: false, vertical: true)"))
check("output speed is omitted, not faked, while nothing has streamed",
      bar.contains("if let speed = telemetry.outputTokensPerSecond {"))
check("the strip carries one VoiceOver sentence, not loose fragments",
      bar.contains(".accessibilityElement(children: .ignore)")
      && bar.contains(".accessibilityValue(Text(verbatim: spokenValue))"))
check("session counters are zeroed before a reload rebuilds them",
       source("Agent/Chat/AIChatViewModel+Persistence.swift").contains("sessionInputTokens = 0")
       && source("Agent/Chat/AIChatViewModel+Persistence.swift").contains("sessionCacheWriteTokens = 0")
       && source("Agent/Chat/AIChatViewModel+Persistence.swift").contains("sessionCompactionCount = 0"))
check("session compaction count is cleared even before loadSession's no-session exit",
       source("Agent/Chat/AIChatViewModel+Persistence.swift").range(of: "sessionCompactionCount = 0")!.lowerBound
       < source("Agent/Chat/AIChatViewModel+Persistence.swift").range(of: "guard let sessionId else { return }")!.lowerBound)
let compactionSource = source("Agent/Chat/AIChatViewModel+Compaction.swift")
let compactStore = source("Agent/Chat/ChatStore+CompactMarkers.swift")
check("loadSession restores marker count from session-scoped SQL count",
      source("Agent/Chat/AIChatViewModel+Persistence.swift").contains("compactMarkerCount(sessionId: sessionId)"))
check("successful compaction verifies the marker and session again before publishing the SQL count",
      compactionSource.contains("guard self.sessionId == sessionId else { return }\n        self.cachedLatestMarker = marker\n        let savedCount = await ChatStore.shared.compactMarkerCount(sessionId: sessionId)\n        guard self.sessionId == sessionId, cachedLatestMarker?.id == marker.id else { return }\n        self.sessionCompactionCount = savedCount"))
check("idle compaction requires explicit opt-in, preserves three real turns and guards against stale commits",
      compactionSource.contains("AutoCompactSetting.mode() == .seamless")
      && compactionSource.contains("let anchor = agentHistory.last?.dbMessageId")
      && compactionSource.contains("firstKept > start else { return }")
      && compactionSource.contains("static let compactKeepRecentUserTurns: Int = 3")
      && source("Agent/Chat/AIChatViewModel+Persistence.swift").contains("maxUserTextTurns: Self.compactKeepRecentUserTurns")
      && compactionSource.contains("buildConversationTextForSummary(Array(agentHistory[start..<endExclusive]))")
      && compactionSource.contains("acceptsIdleSummary(idle), messages.last?.id == chatMessageId")
      && compactionSource.contains("sessionId == plan.session && cachedLatestMarker?.id == plan.marker")
      && compactionSource.contains("resolveCurrentEntry()?.id == plan.entry")
      && compactionSource.contains("compactionPrimaryEntry()?.id == plan.summaryEntry")
      && compactionSource.contains("!r20WillUsePrivateStorage && compactionSource == plan.source")
      && source("Agent/Chat/AIChatViewModel.swift").contains("didSet { idleSummaryTask?.cancel() }")
      && source("Agent/Chat/AIChatViewModel+Send.swift").contains("self.scheduleIdleSummary()"))
check("revert refreshes count from remaining persisted markers",
      compactionSource.contains("self.cachedLatestMarker = next\n        self.sessionCompactionCount = await ChatStore.shared.compactMarkerCount(sessionId: sessionId)"))
check("store counts compact markers by session using COUNT(*)",
      compactStore.contains("func compactMarkerCount(sessionId: String) -> Int")
      && compactStore.contains("SELECT COUNT(*) FROM compact_markers WHERE session_id = ?"))
check("clearing chat resets displayed marker count",
      source("Agent/Chat/AIChatViewModel+BackgroundTask.swift").contains("cachedLatestMarker = nil\n        sessionCompactionCount = 0"))

// [T-ios-composer-telemetry-ttft] The fifth segment is real measured state:
// wired from the view model through the pure reading into the strip and sheet,
// optional at every step, and never a fabricated zero.
let sheet = source("Views/Chat/AIChatView/Sheets/TokenUsageSheet.swift")
check("first-token reading is an optional measured field on the pure model",
      model.contains("let firstTokenLatency: TimeInterval?")
      && model.contains("let firstToken = firstTokenLatency.flatMap { value in")
      && model.contains("firstTokenLatency == nil"))
check("the strip reads the measured first-token latency from the view model",
      inputBar.contains("firstTokenLatency: vm.displayFirstTokenLatency"))
check("the strip reads latest display speed rather than aggregate average",
      inputBar.contains("outputTokensPerSecond: vm.displayOutputTokensPerSecond")
      && !inputBar.contains("outputTokensPerSecond: vm.sessionOutputTokensPerSecond"))
check("a missing first-token value omits the whole segment",
      bar.contains("if let firstToken = telemetry.firstTokenLatency {"))
check("the strip formats the latency with the shared helper",
       bar.contains("SessionTelemetry.latency(firstToken)")
       && bar.contains("AppLocalized(\"First token %@\""))
check("the fifth compact segment remains in the same row",
       bar.contains("Segment(id: \"firstToken\", symbol: \"timer\"")
       && bar.contains("value: SessionTelemetry.latency(firstToken)"))
check("VoiceOver speaks the first-token latency too",
      bar.contains("AppLocalized(\"First token %@\"")
      && bar.contains("SessionTelemetry.latency(firstToken)"))
check("the usage sheet shows the same latest-turn first-token figure",
       sheet.contains("vm.displayFirstTokenLatency")
      && sheet.contains("LKey(\"First Token\")")
      && sheet.contains("SessionTelemetry.latency($0)"))
check("reloading a session clears the old first-token reading",
      source("Agent/Chat/AIChatViewModel+Persistence.swift").contains("resetFirstTokenLatency()")
      && source("Agent/Chat/AIChatViewModel+Persistence.swift").contains("restoreLatestSessionOutput(sessionId: sessionId)"))
check("latest telemetry is isolated by session, removed on clear and deletion",
      outputTelemetry.contains("session.latestOutputTelemetry.v1.")
      && outputTelemetry.contains("UserDefaults.standard.set(record, forKey: key(sessionId))")
      && source("Agent/Chat/AIChatViewModel+BackgroundTask.swift").contains("clearLatestSessionOutput()")
      && source("Agent/Chat/ChatStore+SessionDeletion.swift").contains("LatestSessionOutputTelemetryStore.remove(sessionId: id)")
      && source("Agent/Chat/AIChatViewModel+AgentLoop.swift").contains("recordLatestSessionOutput(sessionId: measurementSession"))
check("late writes from another session are rejected",
      outputTelemetry.contains("guard self.sessionId == sessionId, !sessionId.isEmpty else { return }"))
check("invalid speed and latency are rejected instead of persisted",
      outputTelemetry.contains("$0.isFinite && $0 > 0 ? $0 : nil")
      && outputTelemetry.contains("recordLatestSessionOutput("))
check("the VM exposes dedicated latest display values",
      source("Agent/Chat/AIChatViewModel.swift").contains("displayOutputTokensPerSecond: Double")
      && source("Agent/Chat/AIChatViewModel.swift").contains("displayFirstTokenLatency: TimeInterval?"))

// MARK: - [5] Output speed: a measurement, never a default

// Nothing streamed yet: no speed segment (a printed "0.0 tok/s" would read as
// a stalled model rather than as "not measured").
check("no streaming yet → no speed segment",
      make("s1", input: 100, output: 0, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           outputSpeed: 0)?.outputSpeed == nil)
check("a zero speed never invents a strip of its own",
      make("s1", input: 0, output: 0, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           outputSpeed: 0) == nil)
check("negative speed is dropped",
      make("s1", input: 10, output: 10, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           outputSpeed: -4)?.outputSpeed == nil)
check("non-finite speed is dropped",
      make("s1", input: 10, output: 10, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           outputSpeed: Double.infinity)?.outputSpeed == nil
      && make("s1", input: 10, output: 10, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
              outputSpeed: Double.nan)?.outputSpeed == nil)
check("a real speed survives unchanged",
      abs((make("s1", input: 10, output: 800, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
                outputSpeed: 32.5)?.outputSpeed ?? 0) - 32.5) < 0.0001)

// Formatting is the sheet's ("32.5 tok/s"), so the strip and the sheet agree.
func speedLabel(_ value: Double) -> String { String(format: "%.1f tok/s", value) }
check("speed formatting: 32.5", speedLabel(32.5) == "32.5 tok/s")
check("speed formatting rounds to one decimal", speedLabel(32.46) == "32.5 tok/s")
check("speed formatting: 8", speedLabel(8) == "8.0 tok/s")

// MARK: - [6] First-token latency: measured, optional, shared format

// nil means "not measured" (new turn still waiting, failure/cancel, reload):
// the rest of the strip is unchanged and the segment simply does not exist.
let noFirstToken = make("s1", input: 100, output: 50, cacheRead: 0, cacheWrite: 0,
                        used: 0, window: 0, outputSpeed: 32.5, firstToken: nil)
check("nil first-token latency stays nil", noFirstToken?.firstToken == nil)
check("nil first-token latency adds no segment",
       noFirstToken.map(barParts) == ["cylinder.split.1x2 150 tok", "speedometer 32.5 tok/s"])
check("all-zero with nil first-token latency still has no strip",
      make("s1", input: 0, output: 0, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           firstToken: nil) == nil)

// Zero / negative / non-finite candidates are corrupt, not instant replies.
check("zero first-token latency is dropped",
      make("s1", input: 100, output: 50, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           firstToken: 0)?.firstToken == nil)
check("negative first-token latency is dropped",
      make("s1", input: 100, output: 50, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           firstToken: -0.25)?.firstToken == nil)
check("non-finite first-token latency is dropped",
      make("s1", input: 100, output: 50, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           firstToken: Double.infinity)?.firstToken == nil
      && make("s1", input: 100, output: 50, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
              firstToken: Double.nan)?.firstToken == nil)
check("a zero/invalid first-token value never invents a strip of its own",
      make("s1", input: 0, output: 0, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
           firstToken: 0) == nil
      && make("s1", input: 8, output: 0, cacheRead: 0, cacheWrite: 0, used: 0, window: 0,
              firstToken: -1)?.firstToken == nil)

// A real measurement survives and renders after Output (order preserved for
// Tokens / Cache / Context / Output; First Token is appended).
let measured = make("s1", input: 1_000, output: 500, cacheRead: 3_000, cacheWrite: 500,
                    used: 20_000, window: 200_000, outputSpeed: 32.5, firstToken: 1.23)
check("a real first-token latency survives unchanged",
      measured?.firstToken != nil && abs((measured?.firstToken ?? 0) - 1.23) < 0.0001)
check("first-token segment comes after the existing four, in order",
        measured.map(barParts) == ["cylinder.split.1x2 5.0K tok", "cache 67%", "context-ring 10% compacted 0",
                                   "speedometer 32.5 tok/s", "timer 1.2s"])
check("existing segments are unchanged when the first-token reading is absent",
        noFirstToken.map(barParts) == ["cylinder.split.1x2 150 tok", "speedometer 32.5 tok/s"])

// A measured first-token latency is a real reading even if the provider sent
// no usage counters at all: it may form a reading on its own.
let onlyFirstToken = make("s1", input: 0, output: 0, cacheRead: 0, cacheWrite: 0,
                          used: 0, window: 0, firstToken: 0.82)
check("a measured first-token latency alone is a real reading", onlyFirstToken != nil)
check("only-first-token reading renders Tokens plus First Token only",
       onlyFirstToken.map(barParts) == ["cylinder.split.1x2 0 tok", "timer 820ms"])

// Formatting: whole milliseconds under a second, one decimal seconds from 1s.
check("latency formatting: 820ms", latencyLabel(0.82) == "820ms")
check("latency formatting rounds milliseconds", latencyLabel(0.8204) == "820ms")
check("latency formatting: 50ms", latencyLabel(0.05) == "50ms")
check("latency formatting: 999ms", latencyLabel(0.9994) == "999ms")
check("999.6ms rolls over to 1.0s instead of 1000ms", latencyLabel(0.9996) == "1.0s")
check("latency formatting: 1.0s", latencyLabel(1.0) == "1.0s")
check("latency formatting rounds to one decimal", latencyLabel(1.234) == "1.2s")
check("latency formatting: 12.0s", latencyLabel(12.0) == "12.0s")
check("non-positive/non-finite latency formats as an em dash, never 0ms",
      latencyLabel(0) == "—" && latencyLabel(-1) == "—"
      && latencyLabel(Double.infinity) == "—" && latencyLabel(Double.nan) == "—")

// MARK: - [7] First-token event classification + clock (mirrors SSE stream)

enum StreamEvent {
    case contentBlockStart(String)
    case textDelta(String)
    case thinkingDelta(String)
    case toolInputDelta(name: String, accumulated: String)
    case reasoningContent(String)
    case streamActivity
    case streamTrace(String)
    case usage
    case responseModel(String)
    case reasoningEcho
    case toolCallComplete(String)
    case done(String)
}

/// Mirrors AIChatViewModel.isFirstTokenEvent: real output only, payload must
/// be non-empty; streamActivity itself is evidence of hidden real output.
func isFirstTokenEvent(_ event: StreamEvent) -> Bool {
    switch event {
    case .textDelta(let text):
        return !text.isEmpty
    case .thinkingDelta(let text):
        return !text.isEmpty
    case .toolInputDelta(_, let accumulated):
        return !accumulated.isEmpty
    case .reasoningContent(let content):
        return !content.isEmpty
    case .streamActivity:
        return true
    case .contentBlockStart, .toolCallComplete, .streamTrace, .usage,
         .responseModel, .reasoningEcho, .done:
        return false
    }
}

check("textDelta with text counts", isFirstTokenEvent(.textDelta("Hello")))
check("textDelta whitespace is still a real token", isFirstTokenEvent(.textDelta(" ")))
check("empty textDelta does not count", !isFirstTokenEvent(.textDelta("")))
check("thinkingDelta with reasoning counts", isFirstTokenEvent(.thinkingDelta("Let me")))
check("empty thinkingDelta does not count", !isFirstTokenEvent(.thinkingDelta("")))
check("non-empty toolInputDelta counts", isFirstTokenEvent(.toolInputDelta(name: "file_read", accumulated: "{\"path\":")))
check("empty toolInputDelta does not count", !isFirstTokenEvent(.toolInputDelta(name: "file_read", accumulated: "")))
check("non-empty reasoningContent counts", isFirstTokenEvent(.reasoningContent("thought")))
check("empty reasoningContent does not count", !isFirstTokenEvent(.reasoningContent("")))
check("streamActivity counts (hidden real model output)", isFirstTokenEvent(.streamActivity))
check("contentBlockStart is metadata, not a token", !isFirstTokenEvent(.contentBlockStart("text")))
check("streamTrace is metadata, not a token", !isFirstTokenEvent(.streamTrace("req-1")))
check("usage is metadata, not a token", !isFirstTokenEvent(.usage))
check("done is metadata, not a token", !isFirstTokenEvent(.done("endTurn")))
check("responseModel is metadata, not a token", !isFirstTokenEvent(.responseModel("model-x")))
check("reasoningEcho is replay payload, not a first token", !isFirstTokenEvent(.reasoningEcho))
check("toolCallComplete is an aggregate completion, not a first token",
      !isFirstTokenEvent(.toolCallComplete("{\"path\":\"a\"}")))

/// Mirror of FirstTokenClock: turn-scoped, first mark wins, locked in the app.
final class FirstTokenClock {
    let startedAt: Double
    private var firstOutputAt: Double?
    init(startedAt: Double) { self.startedAt = startedAt }
    var hasOutput: Bool { firstOutputAt != nil }
    func markOutput(at date: Double) {
        guard firstOutputAt == nil else { return }
        firstOutputAt = date
    }
    var latency: Double? {
        guard let firstOutputAt else { return nil }
        let value = firstOutputAt - startedAt
        return value.isFinite && value > 0 ? value : nil
    }
}

/// Mirrors the per-event marking in processStreamEvents: a shared clock stops
/// looking once marked, and only a normal completion returns its latency (a
/// thrown/cancelled call returns nil and the caller does not record a sample).
func simulateStream(events: [(time: Double, event: StreamEvent)],
                    clock: FirstTokenClock?,
                    throwsAfterLast: Bool = false) -> Double? {
    var waitingForFirstOutput = clock.map { !$0.hasOutput } ?? false
    for (time, event) in events {
        if waitingForFirstOutput, isFirstTokenEvent(event) {
            clock?.markOutput(at: time)
            waitingForFirstOutput = false
        }
    }
    if throwsAfterLast { return nil }
    return clock?.latency
}

let start = 100.0

// A reply that only sends metadata never produces a reading.
let metadataOnly = FirstTokenClock(startedAt: start)
let metaResult = simulateStream(events: [
    (100.01, .streamTrace("req")),
    (100.02, .contentBlockStart("text")),
    (100.03, .usage),
    (100.04, .done("endTurn")),
], clock: metadataOnly)
check("metadata-only stream (trace/start/usage/done) → no first-token value", metaResult == nil)
check("metadata-only stream leaves the clock unmarked", !metadataOnly.hasOutput)

// contentBlockStart(.text) before the first delta is not the first token; the
// first non-empty delta is.
let textClock = FirstTokenClock(startedAt: start)
let textResult = simulateStream(events: [
    (100.02, .streamTrace("req")),
    (100.04, .contentBlockStart("text")),
    (100.12, .textDelta("你好")),
    (100.30, .textDelta(" world")),
    (100.90, .usage),
    (100.95, .done("endTurn")),
], clock: textClock)
check("first textDelta marks the first token (contentBlockStart ignored)",
      textResult != nil && abs(textResult! - 0.12) < 0.000001)
check("later text deltas do not move the first-token instant",
      textClock.latency != nil && abs(textClock.latency! - 0.12) < 0.000001)

// Empty deltas are not output; the first non-empty one is.
let emptyFirst = FirstTokenClock(startedAt: start)
let emptyResult = simulateStream(events: [
    (100.05, .textDelta("")),
    (100.06, .thinkingDelta("")),
    (100.07, .toolInputDelta(name: "x", accumulated: "")),
    (100.08, .reasoningContent("")),
    (100.42, .textDelta("x")),
], clock: emptyFirst)
check("empty payload events are skipped until a real delta arrives",
      emptyResult != nil && abs(emptyResult! - 0.42) < 0.000001)

// Thinking-first replies: the first visible reasoning delta is the first output.
let thinkClock = FirstTokenClock(startedAt: start)
let thinkResult = simulateStream(events: [
    (100.03, .contentBlockStart("text")),
    (100.10, .thinkingDelta("先分析")),
    (100.20, .textDelta("答案")),
], clock: thinkClock)
check("thinkingDelta counts as first output", thinkResult != nil && abs(thinkResult! - 0.10) < 0.000001)

// Tool-argument streaming: non-empty toolInputDelta is real output.
let toolClock = FirstTokenClock(startedAt: start)
let toolResult = simulateStream(events: [
    (100.01, .streamTrace("req")),
    (100.08, .toolInputDelta(name: "shell_execute", accumulated: "")),
    (100.21, .toolInputDelta(name: "shell_execute", accumulated: "{\"command\":")),
    (100.50, .toolCallComplete("{\"command\":\"ls\"}")),
], clock: toolClock)
check("first non-empty toolInputDelta counts as first output",
      toolResult != nil && abs(toolResult! - 0.21) < 0.000001)

// Hidden reasoning reported only through streamActivity.
let hiddenClock = FirstTokenClock(startedAt: start)
let hiddenResult = simulateStream(events: [
    (100.02, .contentBlockStart("text")),
    (100.33, .streamActivity),
    (100.80, .textDelta("final")),
], clock: hiddenClock)
check("streamActivity marks the real hidden-reasoning output",
      hiddenResult != nil && abs(hiddenResult! - 0.33) < 0.000001)

// reasoningContent (e.g. providers that only send the aggregate at the end).
let reasoningClock = FirstTokenClock(startedAt: start)
let reasoningResult = simulateStream(events: [
    (100.09, .reasoningContent("")),
    (100.60, .reasoningContent("private chain")),
], clock: reasoningClock)
check("non-empty reasoningContent counts as first output",
      reasoningResult != nil && abs(reasoningResult! - 0.60) < 0.000001)

// No output at all and normal completion → nil, hidden, no fake "0ms".
let silentClock = FirstTokenClock(startedAt: start)
check("normal completion with no real output → nil",
      simulateStream(events: [(100.01, .usage), (100.02, .done("endTurn"))], clock: silentClock) == nil)
check("empty event list → nil", simulateStream(events: [], clock: FirstTokenClock(startedAt: start)) == nil)

// Streaming output that later fails/cancels returns no result; the caller
// does not record a sample. The shared clock still remembers the real arrival
// so a successful retry of the SAME turn reports the user-perceived instant.
let sharedClock = FirstTokenClock(startedAt: start)
let failedAttempt = simulateStream(events: [
    (100.05, .contentBlockStart("text")),
    (100.35, .textDelta("partial")),
], clock: sharedClock, throwsAfterLast: true)
check("a failed attempt returns no value", failedAttempt == nil)
check("the shared clock kept the first real output's instant",
      sharedClock.hasOutput && sharedClock.latency != nil && abs(sharedClock.latency! - 0.35) < 0.000001)
let retryAttempt = simulateStream(events: [
    (100.02, .streamTrace("retry")),
    (101.90, .textDelta("answer")),
], clock: sharedClock)
check("a successful retry reports the original first-token instant, not its own",
      retryAttempt != nil && abs(retryAttempt! - 0.35) < 0.000001)

// A fallback that succeeds after a failed/empty attempt uses the same turn
// start as well (the start is never re-based per attempt).
let fallbackClock = FirstTokenClock(startedAt: start)
_ = simulateStream(events: [(100.02, .usage), (100.03, .done("endTurn"))], clock: fallbackClock)
let fallbackResult = simulateStream(events: [(102.10, .textDelta("from backup"))], clock: fallbackClock)
check("fallback attempt still measures from the turn's first request start",
      fallbackResult != nil && abs(fallbackResult! - 2.10) < 0.000001)

// A new user turn gets a new clock: the previous turn's value is not reused.
let nextTurnClock = FirstTokenClock(startedAt: 200.0)
check("a new turn starts with no first-token value", nextTurnClock.latency == nil)
nextTurnClock.markOutput(at: 200.25)
check("a new turn measures only its own output",
      nextTurnClock.latency != nil && abs(nextTurnClock.latency! - 0.25) < 0.000001)

// Wall-clock anomalies never become displayable values.
let rollback = FirstTokenClock(startedAt: 50.0)
rollback.markOutput(at: 49.5)
check("an output stamped before the request start is not shown", rollback.latency == nil)
rollback.markOutput(at: 50.5)
check("a later valid stamp cannot replace the recorded invalid first arrival", rollback.latency == nil)
let sameInstant = FirstTokenClock(startedAt: 50.0)
sameInstant.markOutput(at: 50.0)
check("zero latency is rejected instead of showing 0ms", sameInstant.latency == nil)
let firstWins = FirstTokenClock(startedAt: 10.0)
firstWins.markOutput(at: 11.25)
firstWins.markOutput(at: 99.0)
check("first mark wins; later marks are ignored",
      firstWins.hasOutput && firstWins.latency != nil && abs(firstWins.latency! - 1.25) < 0.000001)

// MARK: - [8] View model latest-turn state + AgentLoop first-result gate (mirrors)

struct FirstTokenState {
    var value: Double?
    mutating func reset() { if value != nil { value = nil } }
    mutating func record(_ latency: Double) {
        guard value == nil else { return }
        guard latency.isFinite && latency > 0 else { return }
        value = latency
    }
}

var state = FirstTokenState()
check("initial state has no reading", state.value == nil)
state.record(0.0)
state.record(-0.5)
state.record(Double.nan)
state.record(Double.infinity)
check("zero / negative / non-finite candidates are discarded", state.value == nil)
state.record(1.2)
check("a real first-token latency is recorded", state.value != nil && abs(state.value! - 1.2) < 0.000001)
state.record(9.9)
check("later tool iterations cannot overwrite the turn's first-token value",
      state.value != nil && abs(state.value! - 1.2) < 0.000001)
state.reset()
check("a new turn / reload clears the old reading", state.value == nil)
state.record(0.82)
check("the new turn can record its own measurement", state.value != nil && abs(state.value! - 0.82) < 0.000001)

/// Mirror AgentLoop's per-turn gate: only the first returned model iteration
/// may record; later tool iterations can neither overwrite nor backfill.
struct TurnFirstTokenGate {
    var awaitingFirstResult = true
    var state = FirstTokenState()

    mutating func iterationReturned(firstTokenLatency: Double?) {
        guard awaitingFirstResult else { return }
        awaitingFirstResult = false
        if let firstTokenLatency { state.record(firstTokenLatency) }
    }

    mutating func newTurn() {
        awaitingFirstResult = true
        state.reset()
    }
}

var gated = TurnFirstTokenGate()
gated.iterationReturned(firstTokenLatency: 0.5)
check("the turn's first returned iteration records its measured latency",
      gated.state.value != nil && abs(gated.state.value! - 0.5) < 0.000001)
gated.iterationReturned(firstTokenLatency: 9.0)
check("a later tool iteration's latency cannot overwrite the first one",
      gated.state.value != nil && abs(gated.state.value! - 0.5) < 0.000001)

// A tool-only first iteration with no countable output event (e.g. only an
// aggregate completion event) leaves the turn without a reading; the next
// iteration's text, which arrives after the tool ran, must NOT be labelled
// "time to first token" (that would include tool execution time).
var toolOnly = TurnFirstTokenGate()
toolOnly.iterationReturned(firstTokenLatency: nil)
toolOnly.iterationReturned(firstTokenLatency: 10.0)
check("a later tool iteration cannot backfill a missing first-token reading",
      toolOnly.state.value == nil)

toolOnly.newTurn()
toolOnly.iterationReturned(firstTokenLatency: 0.8)
check("a queued/new turn reopens the gate and measures from its own first request",
      toolOnly.state.value != nil && abs(toolOnly.state.value! - 0.8) < 0.000001)

// MARK: - [9] Instrumentation wiring (source-pinned; no Swift toolchain here)

let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let fallback = source("Agent/Chat/AIChatViewModel+Fallback.swift")
let vm = source("Agent/Chat/AIChatViewModel.swift")
let persistence = source("Agent/Chat/AIChatViewModel+Persistence.swift")

check("source: StreamResult carries a Sendable-friendly TimeInterval field",
      sse.contains("var firstTokenLatency: TimeInterval? = nil"))
check("source: FirstTokenClock is a locked Sendable observer",
      sse.contains("final class FirstTokenClock: @unchecked Sendable")
      && sse.contains("private let lock = NSLock()")
      && sse.contains("func markOutput(at date: Date = Date())")
      && sse.contains("return value.isFinite && value > 0 ? value : nil"))
check("source: processStreamEvents accepts the turn clock",
      sse.contains("firstTokenClock: FirstTokenClock? = nil")
      && sse.contains("var waitingForFirstOutput = firstTokenClock.map { !$0.hasOutput } ?? false"))
check("source: first-token marking happens on arrival before the event switch",
      sse.contains("if waitingForFirstOutput, Self.isFirstTokenEvent(event) {\n                firstTokenClock?.markOutput(at: Date())\n                waitingForFirstOutput = false\n            }"))
check("source: classification counts textDelta / thinkingDelta only when non-empty",
      sse.contains("case .textDelta(let text):\n            return !text.isEmpty")
      && sse.contains("case .thinkingDelta(let text):\n            return !text.isEmpty"))
check("source: classification counts toolInputDelta / reasoningContent only when non-empty",
      sse.contains("case .toolInputDelta(_, let accumulated):\n            return !accumulated.isEmpty")
      && sse.contains("case .reasoningContent(let content):\n            return !content.isEmpty"))
check("source: classification counts streamActivity (hidden real output)",
      sse.contains("case .streamActivity:\n            // [T-sse-idle-timeout] 只在服务端确实送来真实模型输出（被隐藏的\n            // 推理）而未产生其他事件时发出；keepalive / 注释 / 空块不会发。\n            return true"))
check("source: metadata / aggregate events are explicitly excluded from first token",
      sse.contains("case .contentBlockStart, .toolCallComplete, .streamTrace, .usage,\n             .responseModel, .reasoningEcho, .done:\n            return false"))
check("source: only a normally returned stream carries the latency",
      sse.contains("result.firstTokenLatency = firstTokenClock?.latency\n        return result"))
check("source: cancellation check stays before marking (cancelled events don't count)",
      sse.contains("try Task.checkCancellation()\n            // [T-ios-composer-telemetry-ttft] 真实输出事件一到就按墙钟打点"))

check("source: a run starts by clearing the previous turn's reading",
      loop.contains("resetFirstTokenLatency()\n        // [T-retry-log-sheet] A fresh run starts an empty retry log"))
check("source: the turn clock is stored across tool iterations",
      loop.contains("var firstTokenClock: FirstTokenClock?"))
check("source: the clock is created only when the turn has no clock yet",
      loop.contains("let activeFirstTokenClock: FirstTokenClock\n            if let existingClock = firstTokenClock {\n                activeFirstTokenClock = existingClock\n            } else {\n                let newClock = FirstTokenClock(startedAt: iterationStreamStart)\n                firstTokenClock = newClock\n                activeFirstTokenClock = newClock\n            }"))
check("source: every model-stream call in the loop carries the same turn clock",
      occurrences(of: "firstTokenClock: activeFirstTokenClock", in: loop) == 5)
check("source: only the first returned model iteration may record a value",
      loop.contains("var awaitingTurnFirstToken = true")
      && loop.contains("if awaitingTurnFirstToken {\n                awaitingTurnFirstToken = false\n                if let firstTokenLatency = streamResult.firstTokenLatency {\n                    recordFirstTokenLatency(firstTokenLatency)\n                }\n            }"))
check("source: later tool iterations can neither reset nor backfill the reading",
      occurrences(of: "awaitingTurnFirstToken = false", in: loop) == 1
      && occurrences(of: "awaitingTurnFirstToken = true", in: loop) == 3)
check("source: turn start plus both queued-new-turn injection sites reset the reading",
      occurrences(of: "resetFirstTokenLatency()", in: loop) == 3
      && occurrences(of: "firstTokenClock = nil\n                    awaitingTurnFirstToken = true\n                    resetFirstTokenLatency()", in: loop) == 2)
check("source: group fallback attempts reuse the same turn clock",
      fallback.contains("firstTokenClock: FirstTokenClock,")
      && fallback.contains("firstTokenClock: firstTokenClock"))

check("source: view model exposes a published optional first-token latency",
      vm.contains("@Published private(set) var sessionFirstTokenLatency: TimeInterval?"))
check("source: view model reset clears a previous reading",
      vm.contains("func resetFirstTokenLatency() {\n        if sessionFirstTokenLatency != nil {\n            sessionFirstTokenLatency = nil\n        }\n    }"))
check("source: view model record ignores later tool iterations and invalid values",
      vm.contains("func recordFirstTokenLatency(_ latency: TimeInterval) {\n        guard sessionFirstTokenLatency == nil else { return }\n        guard latency.isFinite, latency > 0 else { return }\n        sessionFirstTokenLatency = latency\n    }"))
// Check the complete rebind branch, including the memory-owner invalidation
// preceding telemetry cleanup. Draft promotion (nil -> id) must skip it.
let expectedRebind = """
if let oldValue, oldValue != sessionId {
    UserAskRetryStore.shared.releaseDraftFor(vm: self)
    memoryPreferenceOwner = nil
    memoryPreferenceRevision &+= 1
    if sessionId == nil { sessionMemoryEnabled = true }
    sessionGeneration &+= 1
    resetFirstTokenLatency()
    sessionStreamDuration = 0
    sessionStreamOutputTokens = 0
    sessionCompactionCount = 0
    pendingMessageSaveFailures.removeAll()
}
if oldValue != sessionId { restoreLatestSessionOutput(sessionId: sessionId) }
toolPreviewVisibility.bind(sessionId: sessionId, previous: oldValue)
"""
let sessionObserver = vm.components(separatedBy: "var sessionId: String? {\n        didSet {").dropFirst().first?
    .components(separatedBy: "\n        }\n    }").first ?? ""
let rebindLines = sessionObserver.components(separatedBy: .newlines)
    .map { $0.trimmingCharacters(in: .whitespaces) }
let expectedLines = expectedRebind.components(separatedBy: .newlines)
    .map { $0.trimmingCharacters(in: .whitespaces) }
check("source: rebinding the VM to a different session drops the old reading",
      rebindLines.suffix(expectedLines.count).elementsEqual(expectedLines)
      && occurrences(of: "resetFirstTokenLatency()", in: sessionObserver) == 1)
check("source: VM publishes session-isolated compaction count",
      vm.contains("@Published var sessionCompactionCount: Int = 0"))
check("source: loading/restoring a session clears the reading with the counters",
       persistence.contains("sessionCacheWriteTokens = 0\n        sessionCompactionCount = 0")
       && persistence.contains("resetFirstTokenLatency()"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
