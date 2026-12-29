//
//  AOJITShellStats.swift
//  MinisApp
//
//  [T-aojit-shell-stats] One `[AOJIT] ... exec` line in the app log per
//  shell_execute, with AOJIT on or off (off gives the baseline):
//  whether AOT was on, how many code blocks the command compiled, how many of
//  them came from an AOT image (and how many of those through family
//  matching), per module, so AOJIT's effect on real agent work can be read
//  back from the daily log files.
//
//  The runtime keeps only global, cumulative counters (/proc/ish/jit, via
//  ISHKernel.aojitStatusReport), so this takes a snapshot before and after the
//  command and logs the difference. Two limits follow and are stated in the
//  line itself:
//    - `overlap` counts other shell_execute calls running during this one;
//      their blocks are mixed in when it is above 0. Terminal commands and
//      background daemons are not counted at all.
//    - Counters are per compiled block, not per execution: a hot loop counts
//      once. The rate is "share of newly compiled code that came from an
//      image", not a share of CPU time.
//

import Foundation

enum AOJITShellStats {
    private static let logger = AppLogger(category: "AOJIT")
    /// Legacy compatibility constant. No command text is written to logs.
    static let maxCommandChars = 100

    /// Parsed global counters of the runtime's report.
    struct Snapshot: Equatable {
        var aotOn = false
        var blocks = 0
        var installs = 0
        var moved = 0
        var modules: [String: AOJITRuntimeStatus.Coverage] = [:]

        init(report: String) {
            aotOn = report.contains("\nAOT: on")
            blocks = Self.int(after: "blocks translated or looked up: ", in: report)
            installs = Self.int(after: "AOT installs: ", in: report)
            moved = Self.int(after: "(moved: ", in: report)
            modules = AOJITRuntimeStatus(report: report).hits
        }

        private static func int(after key: String, in s: String) -> Int {
            guard let r = s.range(of: key) else { return 0 }
            return Int(s[r.upperBound...].prefix { $0.isNumber }) ?? 0
        }
    }

    /// Taken before the command starts. R20 S07/S09: `command` is deliberately
    /// NOT retained here; only its byte length is recorded, never its prefix.
    /// Full runtime reports are diagnostics, off by default on the hot path.
    struct Token {
        let before: Snapshot
        let start: Date
        let othersAtStart: Int
        let startsAtStart: Int
        let commandByteLength: Int
        let diagnosticSampled: Bool
    }

    private static let lock = NSLock()
    private static var inFlight = 0
    private static var starts = 0
    /// Full jit_describe snapshots are opt-in diagnostics. Default execution
    /// records only O(1) counters (no command text, no per-module sorting).
    private static let diagnosticsDefaultsKey = "r20.aojit.detailedDiagnostics"

    /// The report, read off the main thread: jit_describe briefly takes the
    /// same locks the JIT takes while compiling.
    private static func report() async -> String {
        await Task.detached(priority: .utility) { ISHKernel.aojitStatusReport() }.value
    }

    /// Default path: never touches jit_describe, never logs. Returns a token
    /// only for opt-in diagnostics; otherwise nil. Keep AOJITShellStats.end's
    /// old signature below for existing callers/source compatibility.
    static func begin() async -> Token? {
        guard diagnosticsEnabled() else { return nil }
        let text = await report()
        guard text.contains("images:") else { return nil }
        let (others, startsNow) = lock.withLock { () -> (Int, Int) in
            let others = inFlight
            inFlight += 1
            starts += 1
            return (others, starts)
        }
        return Token(before: Snapshot(report: text), start: Date(), othersAtStart: others,
                     startsAtStart: startsNow, commandByteLength: 0, diagnosticSampled: true)
    }

    /// R20 entry: counts only bytes/length and exit code. No command string is
    /// accepted or stored. Detailed runtime report is produced only when the
    /// diagnostics preference is explicitly enabled (or sampled).
    static func beginLightweight() -> Token {
        let sampled = diagnosticsEnabled()
        let (others, startsNow) = lock.withLock { () -> (Int, Int) in
            let others = inFlight
            inFlight += 1
            starts += 1
            return (others, starts)
        }
        return Token(before: Snapshot(report: ""), start: Date(), othersAtStart: others,
                     startsAtStart: startsNow, commandByteLength: 0, diagnosticSampled: sampled)
    }

    static func endLightweight(_ token: Token, commandByteLength: Int, exitCode: Int) async {
        let overlap = lock.withLock { () -> Int in
            inFlight = max(0, inFlight - 1)
            return token.othersAtStart + (starts - token.startsAtStart)
        }
        guard token.diagnosticSampled else { return }
        // Opt-in diagnostic path: detailed counters are built in a detached
        // task, never on the caller's hot path.
        let start = token.start
        let before = token.before
        let line = await Task.detached(priority: .utility) { () -> String in
            let after = Snapshot(report: ISHKernel.aojitStatusReport())
            return format(before: before, after: after,
                          seconds: Date().timeIntervalSince(start), exitCode: exitCode,
                          overlap: overlap, commandByteLength: max(0, commandByteLength))
        }.value
        logger.info(line)
    }

    /// Compatibility overload for old callers: drops the command text and
    /// records only its UTF-8 length. Never logs a command prefix.
    static func end(_ token: Token?, command: String, exitCode: Int) async {
        guard let token else { return }
        await endLightweight(token, commandByteLength: command.utf8.count, exitCode: exitCode)
    }

    private static func diagnosticsEnabled() -> Bool {
        // Explicit opt-in only. Also allow a bounded diagnostic sample when
        // the user turned on AOJIT diagnostics; default false = zero reports.
        if UserDefaults.standard.bool(forKey: diagnosticsDefaultsKey) { return true }
        return false
    }

    static func formatLightweight(duration: Double, exitCode: Int, overlap: Int,
                                  commandByteLength: Int) -> String {
        "exec mode=lightweight dur=\(String(format: "%.2f", duration))s exit=\(exitCode) "
            + "overlap=\(overlap) cmdBytes=\(max(0, commandByteLength))"
    }

    /// The detailed diagnostic line. Pure, so the format is tested directly.
    /// Never contains command text; only its byte length. Per-module rows are
    /// built only by explicit diagnostics.
    static func format(before: Snapshot, after: Snapshot, seconds: Double, exitCode: Int,
                       overlap: Int, commandByteLength: Int) -> String {
        let blocks = max(0, after.blocks - before.blocks)
        let installs = max(0, after.installs - before.installs)
        let moved = max(0, after.moved - before.moved)
        var perModule: [(name: String, blocks: Int, hits: Int)] = []
        for (path, now) in after.modules {
            let was = before.modules[path] ?? AOJITRuntimeStatus.Coverage()
            let b = now.blocks - was.blocks, h = now.hits - was.hits
            guard b > 0 else { continue }
            perModule.append(((path as NSString).lastPathComponent, b, max(0, h)))
        }
        perModule.sort { $0.blocks != $1.blocks ? $0.blocks > $1.blocks : $0.name < $1.name }
        let inModules = perModule.reduce(0) { $0 + $1.blocks }
        let modules = perModule.map { "\($0.name) \($0.hits)/\($0.blocks) (\(percent($0.hits, of: $0.blocks)))" }
            .joined(separator: " ")
        // The logger's category already prefixes "[AOJIT]".
        return "exec aot=\(after.aotOn ? "on" : "off") dur=\(String(format: "%.2f", seconds))s exit=\(exitCode) "
            + "overlap=\(overlap) blocks=+\(blocks) aot=+\(installs) (\(percent(installs, of: blocks))) moved=+\(moved)"
            + " | \(modules.isEmpty ? "-" : modules) other=+\(max(0, blocks - inModules))"
            + " | cmdBytes=\(max(0, commandByteLength))"
    }

    /// Legacy pure formatting entry retained for old source callers. It never
    /// includes the command text, only its UTF-8 byte length.
    static func format(before: Snapshot, after: Snapshot, seconds: Double, exitCode: Int,
                       overlap: Int, command: String) -> String {
        format(before: before, after: after, seconds: seconds, exitCode: exitCode,
               overlap: overlap, commandByteLength: command.utf8.count)
    }

    /// Same rounding as the AOJIT screen: never a false 100% or 0%.
    static func percent(_ part: Int, of whole: Int) -> String {
        guard whole > 0 else { return "-" }
        var p = Int((Double(part) / Double(whole) * 100).rounded())
        if part < whole { p = min(p, 99) }
        if part > 0 { p = max(p, 1) }
        return "\(p)%"
    }
}
