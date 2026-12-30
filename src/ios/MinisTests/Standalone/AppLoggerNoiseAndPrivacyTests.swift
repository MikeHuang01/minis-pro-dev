#!/usr/bin/env swift
// [T-r18-c1-log-noise] [T-r18-c1-detail-window] [T-r18-c1-log-privacy]
//
// Compiles the SHIPPING Shared/AppLogger.swift + Shared/LogRedaction.swift
// against tiny stubs (CrashReporter sink, Date formatting) and checks:
//   [1] default (.info) mode folds allow-listed per-row / no-change traces,
//       writes far fewer bytes, and never folds warnings or errors
//   [2] `.verbose` writes every event; verbose/debug stay lazy (autoclosure)
//   [3] the detail window is off by default and expires without a timer
//   [4] producer-side summaries never carry raw query values, paths,
//       commands or tokens
//   [5] source guards for the logging call sites owned by C1
//
// Run: swift AppLoggerNoiseAndPrivacyTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("apploggertests-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let stubs = tmp.appendingPathComponent("Stubs.swift")
try! #"""
import Foundation
enum Compat14FormatStyle { case dateTime, time, hourMinute, hourMinuteSecond }
extension Date {
    func compat14Formatted(_ style: Compat14FormatStyle) -> String { "00:00:00" }
}
final class CrashReporter {
    static let shared = CrashReporter()
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
    var byteCount: Int { lines.reduce(0) { $0 + $1.utf8.count } }
    func appendLog(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    func reset() { lock.lock(); _lines.removeAll(); lock.unlock() }
}
"""#.write(to: stubs, atomically: true, encoding: .utf8)

let main = tmp.appendingPathComponent("main.swift")
try! #"""
import Foundation
func emit(_ k: String, _ v: String) { print("\(k)\t\(v)") }
func emitInt(_ k: String, _ v: Int) { print("\(k)\t\(v)") }

let defaults = UserDefaults(suiteName: "AppLoggerR18Tests-\(UUID().uuidString)")!
AppLogger.level = .info
AppLogger.disableDetail(defaults: defaults)
emitInt("DETAIL_DEFAULT", AppLogger.isDetailEnabled(at: Date(timeIntervalSince1970: 1000), defaults: defaults) ? 1 : 0)
_ = AppLogger.enableDetail(for: 600, now: Date(timeIntervalSince1970: 1000), defaults: defaults)
emitInt("DETAIL_INSIDE", AppLogger.isDetailEnabled(at: Date(timeIntervalSince1970: 1599), defaults: defaults) ? 1 : 0)
emitInt("DETAIL_EXPIRED", AppLogger.isDetailEnabled(at: Date(timeIntervalSince1970: 1601), defaults: defaults) ? 1 : 0)
AppLogger.disableDetail(defaults: defaults)
emitInt("DETAIL_AFTER_DISABLE", AppLogger.isDetailEnabled(at: Date(timeIntervalSince1970: 1001), defaults: defaults) ? 1 : 0)

// [1] pure coalescing state machine
AppLogger.resetCoalescingForTesting()
let t0 = 100.0
emitInt("PURE_FIRST", AppLogger.coalescedInfoMessage("[Store] INSERT ok sid=aa", category: "ChatStore", now: t0, window: 10) != nil ? 1 : 0)
emitInt("PURE_SUPPRESSED", AppLogger.coalescedInfoMessage("[Store] INSERT ok sid=bb", category: "ChatStore", now: t0 + 1, window: 10) == nil ? 1 : 0)
emitInt("PURE_SUPPRESSED2", AppLogger.coalescedInfoMessage("[Store] INSERT ok sid=cc", category: "ChatStore", now: t0 + 2, window: 10) == nil ? 1 : 0)
emit("PURE_FOLDED", AppLogger.coalescedInfoMessage("[Store] INSERT ok sid=dd", category: "ChatStore", now: t0 + 11, window: 10) ?? "")
emitInt("PURE_UNRELATED", AppLogger.coalescedInfoMessage("[SessionLoad] START", category: "ChatStore", now: t0 + 11, window: 10) == "[SessionLoad] START" ? 1 : 0)
AppLogger.resetCoalescingForTesting()
emitInt("PURE_SKIP_LOAD", AppLogger.coalescedInfoMessage("[ReloadTrace] SKIP-LOAD reason=x", category: "Chat", now: t0, window: 10) != nil ? 1 : 0)
emitInt("PURE_SKIP_LOAD_2", AppLogger.coalescedInfoMessage("[ReloadTrace] SKIP-LOAD reason=x", category: "Chat", now: t0 + 1, window: 10) == nil ? 1 : 0)

// [2] real logger: default vs verbose, errors/warnings never folded
AppLogger.coalesceClock = { 1_000.0 }
AppLogger.resetCoalescingForTesting()
AppLogger.level = .info
CrashReporter.shared.reset()
let chat = AppLogger(category: "ChatStore")
for i in 0..<100 {
    chat.info("[Store] INSERT ok sid=s\(i) mid=m\(i) so=\(i) role=user")
}
emitInt("DEFAULT_INFO_LINES", CrashReporter.shared.lines.count)
emitInt("DEFAULT_INFO_BYTES", CrashReporter.shared.byteCount)
emit("DEFAULT_FIRST", CrashReporter.shared.lines.first ?? "")
CrashReporter.shared.reset()
for _ in 0..<20 { chat.error("[Store] INSERT step failed rc=1 err=disk full") }
for _ in 0..<20 { chat.warning("[ToolArgsProbe] rejected kind=emptyCommand") }
emitInt("DEFAULT_ERROR_LINES", CrashReporter.shared.lines.filter { $0.contains("INSERT step failed") }.count)
emitInt("DEFAULT_WARNING_LINES", CrashReporter.shared.lines.filter { $0.contains("ToolArgsProbe") }.count)

AppLogger.level = .verbose
CrashReporter.shared.reset()
for i in 0..<100 {
    chat.info("[Store] INSERT ok sid=s\(i) mid=m\(i) so=\(i) role=user")
}
emitInt("VERBOSE_INFO_LINES", CrashReporter.shared.lines.count)
emitInt("VERBOSE_INFO_BYTES", CrashReporter.shared.byteCount)

AppLogger.level = .info
var concatCount = 0
func concat(_ s: String) -> String { concatCount += 1; return s }
chat.verbose(concat("verbose trace"))
chat.debug(concat("debug trace"))
emitInt("LAZY_DEFAULT_CONCATS", concatCount)
AppLogger.level = .verbose
chat.verbose(concat("verbose trace"))
emitInt("LAZY_VERBOSE_CONCATS", concatCount)
AppLogger.level = .info

// [3] producer-side summaries
let url = URL(string: "minis://open?session=SECRETSESSION&path=%2Fprivate%2Fsecret.txt#frag")!
emit("URL_SUMMARY", AppLogger.urlSummary(url))
emit("PATH_SUMMARY", AppLogger.pathSummary("/var/minis/workspace/secret-token-123.png"))
emit("CMD_ASSIGN", AppLogger.commandSummary("TOKEN=SECRET curl https://x/y?key=abc"))
emit("CMD_CURL", AppLogger.commandSummary("/usr/bin/curl https://x/y?key=abc"))
emit("SAFE_DETAIL", AppLogger.safeDetail("failed https://api.example.com/v1?key=sk-secret-123456 Bearer abcdef\nnext"))
let nsError = NSError(domain: "d", code: 1)
emit("ERROR_KIND", AppLogger.errorKind(nsError))
AppLogger.resetCoalescingForTesting()
"""#.write(to: main, atomically: true, encoding: .utf8)

let bin = tmp.appendingPathComponent("applogger-tests").path
let (cs, co) = run("/usr/bin/xcrun", ["swiftc", "-o", bin,
    ios.appendingPathComponent("Shared/LogRedaction.swift").path,
    ios.appendingPathComponent("Shared/AppLogger.swift").path,
    stubs.path, main.path])
guard cs == 0 else { print("❌ compile failed:\n\(co)"); exit(1) }
let (rs, out) = run(bin, [])
guard rs == 0 else { print("❌ harness failed (\(rs)):\n\(out)"); exit(1) }
var r: [String: String] = [:]
for line in out.split(separator: "\n") {
    let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
    if parts.count == 2 { r[String(parts[0])] = String(parts[1]) }
}

print("[1] default-mode coalescing")
check("detail window off by default", r["DETAIL_DEFAULT"] == "0")
check("detail window active before expiry", r["DETAIL_INSIDE"] == "1")
check("detail window expires on its own", r["DETAIL_EXPIRED"] == "0")
check("disableDetail clears the window", r["DETAIL_AFTER_DISABLE"] == "0")
check("first event is written immediately", r["PURE_FIRST"] == "1")
check("repeats inside the window are folded", r["PURE_SUPPRESSED"] == "1" && r["PURE_SUPPRESSED2"] == "1")
check("next window line reports folded repeats",
      r["PURE_FOLDED"]?.hasPrefix("[Store] INSERT ok sid=dd") == true
      && r["PURE_FOLDED"]?.contains("[coalesced: +2 repeats in 10s]") == true)
check("unrelated info lines pass through untouched", r["PURE_UNRELATED"] == "1")
check("[ReloadTrace] SKIP-LOAD is coalesced", r["PURE_SKIP_LOAD"] == "1" && r["PURE_SKIP_LOAD_2"] == "1")
check("100 per-row INSERT ok lines become 1 line in default mode", r["DEFAULT_INFO_LINES"] == "1")
check("default-mode bytes are far below verbose bytes",
      (Int(r["DEFAULT_INFO_BYTES"] ?? "0") ?? 0) > 0
      && (Int(r["DEFAULT_INFO_BYTES"] ?? "0") ?? 0) * 5 < (Int(r["VERBOSE_INFO_BYTES"] ?? "0") ?? 0))
check("first INSERT line is preserved verbatim", r["DEFAULT_FIRST"]?.contains("[ChatStore] [Store] INSERT ok sid=s0 mid=m0 so=0 role=user") == true)
check("errors are never folded", r["DEFAULT_ERROR_LINES"] == "20")
check("warnings are never folded", r["DEFAULT_WARNING_LINES"] == "20")
check("verbose writes every event", r["VERBOSE_INFO_LINES"] == "100")
check("verbose/debug autoclosure stays lazy in default mode", r["LAZY_DEFAULT_CONCATS"] == "0")
check("verbose evaluates the message only when enabled", r["LAZY_VERBOSE_CONCATS"] == "1")

print("[2] producer-side summaries")
let urlSummary = r["URL_SUMMARY"] ?? ""
check("URL summary has scheme/host/counts and no query or fragment text",
      urlSummary.contains("scheme=minis") && urlSummary.contains("host=open")
      && urlSummary.contains("queryItems=2") && urlSummary.contains("hasQuery=true")
      && !urlSummary.contains("SECRETSESSION") && !urlSummary.contains("secret.txt") && !urlSummary.contains("frag"))
let pathSummary = r["PATH_SUMMARY"] ?? ""
check("path summary carries only chars/ext/kind",
      pathSummary.contains("ext=png") && pathSummary.contains("kind=absolute")
      && !pathSummary.contains("secret-token") && !pathSummary.contains("/var/minis"))
let cmdAssign = r["CMD_ASSIGN"] ?? ""
check("assignment-looking first token is hidden", cmdAssign.contains("exe=-") && cmdAssign.contains("args=2") && !cmdAssign.contains("SECRET"))
let cmdCurl = r["CMD_CURL"] ?? ""
check("safe executable basename and counts only", cmdCurl.contains("exe=curl") && cmdCurl.contains("args=1") && !cmdCurl.contains("key=abc"))
let safeDetail = r["SAFE_DETAIL"] ?? ""
check("safeDetail scrubs keys, auth headers and URL queries on one line",
      !safeDetail.contains("sk-secret") && !safeDetail.contains("key=") && !safeDetail.contains("Bearer abcdef")
      && !safeDetail.contains("\n"))
check("errorKind is the type name", r["ERROR_KIND"] == "NSError")

print("[3] source guards for C1 call sites")
let loggerSrc = source("Shared/AppLogger.swift")
let tools = source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
let minisApp = source("MinisApp.swift")
let delegate = source("AppDelegate.swift")
let router = source("Shared/ExternalURLOpenRouter.swift")
check("every AppLogger level is autoclosure",
      ["info", "notice", "warning", "error", "critical", "fault"].allSatisfy { loggerSrc.contains("func \($0)(_ message: @autoclosure () -> String)") })
check("debug remains #if DEBUG gated", loggerSrc.contains("#if DEBUG") && loggerSrc.contains("log(\"DEBUG\", message())"))
check("withDeferredLogging still buffers thread-locally and flushes off-thread",
      loggerSrc.contains("threadDictionary") && loggerSrc.contains("DispatchQueue.global(qos: .utility).async")
      && loggerSrc.contains("box.buffer.count < 512") && loggerSrc.contains("deferralBox"))
check("VM+ConcurrentTools no longer logs raw argsJson/command/path",
      !tools.contains("argsJson=<<<\\(argsJson)>>>") && !tools.contains("shell command allowed: \\(command.prefix(200))")
      && !tools.contains("pathArg=\\(pathArg) resolvedURL=") && !tools.contains("FAILED: \\(reason)"))
check("VM+ConcurrentTools logs kind/length/callId and gates detail on the window",
      tools.contains("kind=emptyCommand argsChars=") && tools.contains("argsKeys=[\\(keys)]")
      && tools.contains("AppLogger.isDetailEnabled()") && tools.contains("AppLogger.errorKind(error)"))
// Exact allowlist: even one appended argument, path, model-generated key,
// repair strategy or raw chunk must fail this check.
let toolPrivacyLines = tools.components(separatedBy: .newlines)
    .map { $0.trimmingCharacters(in: .whitespaces) }
    .filter { $0.contains("[ToolRepair]") || $0.contains("[ToolPreflight]") }
check("tool repair and preflight warnings retain lengths but never raw chunks",
      tools.contains("let chunkRing = tu.inputByteCounts")
      && !tools.contains("rawJoined") && !tools.contains("inputChunkRing")
      && toolPrivacyLines == [
          #""[ToolRepair] REPAIRED repairs=\(repairOutcome.repairs.count) beforeKeys=\(tu.args.count) afterKeys=\(repairOutcome.args.count) lastChunkBytes=\(tu.inputByteCounts.last ?? 0)""#,
          #""[ToolRepair] REFUSED truncated write pathBytes=\(path.utf8.count)""#,
          #""[ToolRepair] REFUSED offload-placeholder write pathBytes=\(path.utf8.count)""#,
          #""[ToolPreflight] BLOCKED keyCount=\(tu.args.count) chunkCount=\(chunkRing.count) lastChunkBytes=\(chunkRing.last ?? 0)""#
      ])
check("MinisApp onOpenURL and AppDelegate no longer log absoluteString",
      !minisApp.contains("onOpenURL: \\(url.absoluteString)") && !delegate.contains("URL: \\(url.absoluteString)"))
check("router logs URL shape + source enum, never absoluteString in a log",
      router.contains("AppLogger.urlSummary(url)") && router.contains("source=\\(source.rawValue)")
      && !router.contains("url.absoluteString)"))

print("")
print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
