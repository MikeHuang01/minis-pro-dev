#!/usr/bin/env swift
// R16 UI source-contract checks. No XCTest dependency.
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

let tools = source("Views/Settings/ToolsSettingsView.swift")
let jit = source("Views/Settings/RuntimeJITSettingsSection.swift")
let rootfs = source("Views/Rootfs/RootfsManagementView.swift")
let bar = source("Views/Chat/AIChatView/Composer/SessionTelemetryBar.swift")

check("ToolsSettingsView has a single inline runtime switch", tools.components(separatedBy: "RuntimeJITToggle(mode: $accelMode").count == 2)
check("RootfsManagementView keeps only the independent AOJIT section", !rootfs.contains("RuntimeJIT") && rootfs.contains("AOJITSettingsSection()"))
check("Runtime JIT status row removed", !jit.contains("Text(AppLocalized(\"Status\"))") && !jit.contains("Text(statusSummary)"))
check("token total has no tok suffix", bar.contains("SessionTelemetry.compact(telemetry.totalTokens),") && !bar.contains("SessionTelemetry.compact(telemetry.totalTokens) + \" tok\""))
check("speed keeps tok/s", bar.contains("String(format: \"%.1f tok/s\", value)"))
check("VoiceOver keeps tokens", bar.contains("%@ tokens"))
check("ring diameter is 16", bar.contains("static let ringDiameter: CGFloat = 16"))
check("ring line width is 1.75", bar.contains("static let ringLineWidth: CGFloat = 1.75"))
check("compaction text size is 10", bar.contains("static let compactionTextSize: CGFloat = 10"))
check("shared icon slot remains 18", bar.contains("static let iconSize: CGFloat = 18") && bar.contains(".frame(width: TelemetryMetrics.iconSize, height: TelemetryMetrics.iconSize)"))
check("ring draws inside 18pt slot", bar.contains(".frame(width: TelemetryMetrics.ringDiameter, height: TelemetryMetrics.ringDiameter)"))
let ring = bar.range(of: "private struct ContextUsageRing").map { String(bar[$0.lowerBound...]) } ?? ""
check("no implicit animation", !ring.contains(".animation(") && !bar.contains(".animation("))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
