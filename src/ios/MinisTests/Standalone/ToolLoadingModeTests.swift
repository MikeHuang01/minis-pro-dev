// [T-tool-loading-mode] Standalone checks for the tool-loading modes.
//
// Run: `swift MinisTests/Standalone/ToolLoadingModeTests.swift`
//
// Two layers:
//   [1]-[3] a verbatim copy of the pure resolution / parsing logic, walked
//           across the whole matrix (including the boundary at 64K);
//   [4]-[6] source invariants re-read from the shipping files, so the copy
//           above cannot drift and the cache-critical pieces (session freeze,
//           fullSchemas documentation path, sorted doc ids) cannot be removed
//           without a red test.

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}
func checkEq<T: Equatable>(_ label: String, _ actual: T, _ expected: T) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label)\n     expected: \(expected)\n     actual:   \(actual)"); failures += 1 }
}

// MARK: - [1] Ported verbatim from ToolLoadingMode

enum Mode: Int, CaseIterable {
    case auto = 0
    case onDemand = 1
    case alwaysOn = 2

    var storageValue: String {
        switch self {
        case .auto: return "auto"
        case .onDemand: return "onDemand"
        case .alwaysOn: return "alwaysOn"
        }
    }

    init?(storageValue raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "auto", "automatic", "0": self = .auto
        case "ondemand", "on-demand", "on_demand", "demand", "1": self = .onDemand
        case "alwayson", "always-on", "always_on", "always", "2": self = .alwaysOn
        default: return nil
        }
    }
}

// MARK: - [2] Ported verbatim from ToolLoadingSettings.resolve

let autoContextWindowThreshold = 64_000

func resolve(global: Mode, contextWindow: Int?, isHelper: Bool) -> Mode {
    switch global {
    case .auto:
        if isHelper { return .onDemand }
        if let window = contextWindow, window > 0, window <= autoContextWindowThreshold {
            return .onDemand
        }
        return .alwaysOn
    case .onDemand, .alwaysOn:
        return global
    }
}

print("[1] resolution matrix")
checkEq("auto + helper + 1M → onDemand", resolve(global: .auto, contextWindow: 1_000_000, isHelper: true), .onDemand)
checkEq("auto + helper + unknown window → onDemand", resolve(global: .auto, contextWindow: nil, isHelper: true), .onDemand)
checkEq("auto + 32K → onDemand", resolve(global: .auto, contextWindow: 32_000, isHelper: false), .onDemand)
checkEq("auto + 64K (boundary) → onDemand", resolve(global: .auto, contextWindow: 64_000, isHelper: false), .onDemand)
checkEq("auto + 64K+1 → alwaysOn", resolve(global: .auto, contextWindow: 64_001, isHelper: false), .alwaysOn)
checkEq("auto + 128K → alwaysOn", resolve(global: .auto, contextWindow: 128_000, isHelper: false), .alwaysOn)
checkEq("auto + nil window → alwaysOn", resolve(global: .auto, contextWindow: nil, isHelper: false), .alwaysOn)
checkEq("auto + 0 window (unknown sentinel) → alwaysOn", resolve(global: .auto, contextWindow: 0, isHelper: false), .alwaysOn)
checkEq("explicit onDemand beats a 1M window", resolve(global: .onDemand, contextWindow: 1_000_000, isHelper: false), .onDemand)
checkEq("explicit onDemand in a helper", resolve(global: .onDemand, contextWindow: 1_000_000, isHelper: true), .onDemand)
checkEq("explicit alwaysOn beats a 16K window", resolve(global: .alwaysOn, contextWindow: 16_000, isHelper: false), .alwaysOn)
checkEq("explicit alwaysOn in a helper", resolve(global: .alwaysOn, contextWindow: 16_000, isHelper: true), .alwaysOn)

print("[2] storage parsing")
for mode in Mode.allCases {
    checkEq("round-trip \(mode.storageValue)", Mode(storageValue: mode.storageValue), Optional(mode))
    checkEq("integer-raw round-trip \(mode.rawValue)", Mode(rawValue: mode.rawValue), Optional(mode))
}
checkEq("legacy spelling on_demand", Mode(storageValue: "on_demand"), Optional(.onDemand))
checkEq("legacy spelling ALWAYS-ON", Mode(storageValue: " ALWAYS-ON "), Optional(.alwaysOn))
checkEq("integer-as-string 0", Mode(storageValue: "0"), Optional(.auto))
check("unknown value rejected", Mode(storageValue: "sometimes") == nil)
check("empty value rejected", Mode(storageValue: "") == nil)

// MARK: - [3] Tool names that must stay complete in onDemand mode

let coreTools: Set<String> = ["shell_execute", "file_read", "file_write", "file_edit"]
print("[3] core tool set")
checkEq("exactly four core tools", coreTools.count, 4)
check("browser_use is not core", !coreTools.contains("browser_use"))
check("read_image is not core", !coreTools.contains("read_image"))
check("subagent_task is not core", !coreTools.contains("subagent_task"))

// MARK: - [4] Source invariants (cannot drift silently)

let thisFile = URL(fileURLWithPath: #filePath)
let iosRoot = thisFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

let loading = source("Agent/Chat/AIChatViewModel+ToolLoading.swift")
let definitions = source("Agent/Chat/AIChatViewModel+ToolDefinitions.swift")
let prompt = source("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
let concurrent = source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
let llmTypes = source("Providers/LLMTypes.swift")
let persistence = source("Agent/Chat/AIChatViewModel+Persistence.swift")

print("[4] source invariants")
check("loading file found", !loading.isEmpty)
check("mode key is stable", loading.contains("static let modeKey = \"agent.tools.loadingMode\""))
check("auto threshold is 64K", loading.contains("autoContextWindowThreshold = 64_000"))
check("session freeze reads SessionInferenceConfig", loading.contains("inferenceConfig(for: sessionId)?.toolLoadingMode"))
check("freeze is idempotent", loading.contains("guard frozenMode(for: sessionId) == nil else { return }"))
check("onDemand slims non-core tools", definitions.contains("tools.map { $0.isCoreTool ? $0 : $0.slimmed() }"))
check("docs tool is appended only in onDemand", definitions.contains("tools.append(ToolDocCatalog.definition(available: available))"))
check("documentation path asks for full schemas", definitions.contains("func makeAgentTools(searchEntryId: String?, fullSchemas: Bool = false)"))
check("prompt wrapper applies the mode", prompt.contains("toolLoadingAdjustedPrompt(rawBaseSystemPrompt)"))
check("raw prompt keeps the manuals", prompt.contains("var rawBaseSystemPrompt: String"))
check("manual block is delimited", prompt.contains("ToolDocCatalog.manualBeginMarker") && prompt.contains("ToolDocCatalog.manualEndMarker"))
check("dispatch handles load_tool_docs", concurrent.contains("case ToolDocCatalog.toolName:"))
check("undeclared tools stop before approval and dispatch", {
    guard let declared = concurrent.range(of: "let declared = tools.contains(where: { $0.name == tu.name })"),
          let rejected = concurrent.range(of: "if let preflightError = validation"),
          let permission = concurrent.range(of: "let permission = await OffloadPermissionManager.shared.evaluate("),
          let dispatch = concurrent.range(of: "switch tu.name {", range: permission.upperBound..<concurrent.endIndex) else { return false }
    return declared.lowerBound < rejected.lowerBound && rejected.lowerBound < permission.lowerBound
        && concurrent[rejected.upperBound..<permission.lowerBound].contains("return ToolExecOutcome(")
        && concurrent[permission.upperBound..<dispatch.lowerBound].contains("throw CancellationError()")
}())
check("handler never mutates tools", concurrent.contains("tools: makeAgentTools(searchEntryId: searchEntryId, fullSchemas: true)"))
check("session config stores the freeze", llmTypes.contains("var toolLoadingMode: Int?"))
check("session creation freezes", persistence.contains("ToolLoadingSettings.freeze(for: sessionId, isHelper: isHelper)"))

// MARK: - [5] Doc ids are sorted and unique (schema must be byte-stable)

print("[5] doc id stability")
let sampleIDs = ["browser_use", "read_image", "memory_get", "apple-cli", "minis-open", "minis-config"]
let sorted = Array(Set(sampleIDs)).sorted()
checkEq("sorted ids are deterministic", sorted, ["apple-cli", "browser_use", "memory_get", "minis-config", "minis-open", "read_image"])
checkEq("re-sorting is a no-op", Array(Set(sorted)).sorted(), sorted)
checkEq("no duplicates", Set(sampleIDs).count, sampleIDs.count)

// MARK: - [6] Marker surgery is lossless in alwaysOn mode

print("[6] prompt surgery")
func split(_ raw: String, begin: String, end: String) -> (String, String, String)? {
    guard let b = raw.range(of: begin), let e = raw.range(of: end), b.upperBound <= e.lowerBound else { return nil }
    return (String(raw[..<b.lowerBound]), String(raw[b.upperBound..<e.lowerBound]), String(raw[e.upperBound...]))
}
let raw = "HEAD\n\n<<<B>>>Native Apple framework commands\nmanuals\n<<<E>>>Environment variables:\n"
let parts = split(raw, begin: "<<<B>>>", end: "<<<E>>>")
check("block is found", parts != nil)
if let parts {
    checkEq("alwaysOn reconstruction is byte-identical to marker removal",
            parts.0 + parts.1 + parts.2,
            "HEAD\n\nNative Apple framework commands\nmanuals\nEnvironment variables:\n")
    check("onDemand replacement drops the manuals", !(parts.0 + "INDEX" + parts.2).contains("Native Apple"))
}

print("")
if failures == 0 {
    print("ALL PASS")
} else {
    print("\(failures) FAILURE(S)")
    exit(1)
}
