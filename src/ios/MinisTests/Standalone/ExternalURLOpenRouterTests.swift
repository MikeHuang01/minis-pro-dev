#!/usr/bin/env swift
// [T-r18-c1-url-router]
//
// Compiles the SHIPPING Shared/ExternalURLOpenRouter.swift with stub
// consumers (backup / plugin hook / attachment / deep link) and checks the
// behaviours that used to be split across MinisApp and SceneDelegate:
//   [1] warm start delivers a file to the attachment pipeline exactly once
//   [2] one event delivered by BOTH scene delegate + SwiftUI is deduped;
//       after the short window the same URL opened again still routes
//   [3] precedence: backup → reserved plugin hook → attachment → deep link
//   [4] locked: distinct URLs queue FIFO, duplicates do not, replay is
//       idempotent, and an unlock only drains when maintenance is also clear
//   [5] maintenance exit while still locked stays queued until unlock
//   [6] logs carry source enum / rid / URL shape, never the raw query
//
// Run: swift ExternalURLOpenRouterTests.swift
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

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("urlroutertests-\(UUID().uuidString)")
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
    func appendLog(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    func reset() { lock.lock(); _lines.removeAll(); lock.unlock() }
}
final class TestRecorder {
    static let shared = TestRecorder()
    var events: [String] = []
    func reset() { events.removeAll(); CrashReporter.shared.reset() }
}
final class ShareCoordinator {
    static let shared = ShareCoordinator()
    init() {}
}
@MainActor final class SessionLockStore {
    static let shared = SessionLockStore()
    var appIsLocked = false
}
final class RootfsMaintenanceState {
    static let shared = RootfsMaintenanceState()
    var isActive = false
}
@MainActor enum BackupOpenRouter {
    static func handle(_ url: URL) -> Bool {
        TestRecorder.shared.events.append("backup.attempt")
        guard url.isFileURL, url.pathExtension.lowercased() == "minisbak" else { return false }
        TestRecorder.shared.events.append("backup.handled")
        return true
    }
}
enum ExternalFileImporter {
    static func canIngest(_ url: URL) -> Bool { url.isFileURL }
    @discardableResult
    static func ingest(_ url: URL, into coordinator: ShareCoordinator) -> Bool {
        TestRecorder.shared.events.append("attachment")
        return true
    }
}
@MainActor enum DeepLinkRouter {
    static func handle(url: URL, shareCoordinator: ShareCoordinator) {
        TestRecorder.shared.events.append("deepLink")
    }
}
"""#.write(to: stubs, atomically: true, encoding: .utf8)

let main = tmp.appendingPathComponent("main.swift")
try! #"""
import Foundation
func emit(_ k: String, _ v: String) { print("\(k)\t\(v)") }

Task { @MainActor in
    AppLogger.level = .info
    AppLogger.coalesceClock = { 0 }
    let router = ExternalURLOpenRouter.shared
    let lock = SessionLockStore.shared
    let maint = RootfsMaintenanceState.shared
    var now = 100.0
    ExternalURLOpenRouter.clock = { now }
    func events() -> String { TestRecorder.shared.events.joined(separator: ",") }

    // [1] warm start attachment
    router.resetForTesting(); TestRecorder.shared.reset()
    lock.appIsLocked = false; maint.isActive = false
    let txt = URL(fileURLWithPath: "/private/tmp/secret-file.txt")
    router.receive(txt, source: .warmScene)
    emit("WARM_EVENTS", events())
    emit("WARM_PENDING", String(router.pending.count))

    // [2] duplicate delivery of the same event, then a genuinely later open
    now += 0.2
    router.receive(txt, source: .swiftUIOnOpenURL)
    emit("DUP_EVENTS", events())
    now += 0.2
    router.receive(txt, source: .warmScene)
    emit("DUP_TWICE_EVENTS", events())
    now += 2.0
    router.receive(txt, source: .warmScene)
    emit("LATER_EVENTS", events())

    // [3] precedence
    router.resetForTesting(); TestRecorder.shared.reset()
    now += 10
    router.receive(URL(fileURLWithPath: "/private/tmp/a.MINISBAK"), source: .coldLaunch)
    emit("BACKUP_EVENTS", events())
    router.resetForTesting(); TestRecorder.shared.reset()
    now += 10
    let plug = URL(fileURLWithPath: "/private/tmp/x.plug")
    ExternalURLOpenRouter.pluginHandler = { url in
        TestRecorder.shared.events.append("plugin.attempt")
        guard url.pathExtension.lowercased() == "plug" else { return false }
        TestRecorder.shared.events.append("plugin.handled")
        return true
    }
    router.receive(plug, source: .warmScene)
    emit("PLUGIN_EVENTS", events())
    router.resetForTesting(); TestRecorder.shared.reset()
    now += 10
    ExternalURLOpenRouter.pluginHandler = { url in
        TestRecorder.shared.events.append("plugin.attempt")
        return false
    }
    router.receive(URL(fileURLWithPath: "/private/tmp/plain.txt"), source: .warmScene)
    emit("PLUGIN_FALLBACK_EVENTS", events())
    router.resetForTesting(); TestRecorder.shared.reset()
    now += 10
    router.receive(URL(string: "minis://share?token=SECRETQUERY")!, source: .swiftUIOnOpenURL)
    emit("DEEP_EVENTS", events())
    emit("DEEP_LINK_LOGGED", events())

    // [4] locked: distinct URLs FIFO, duplicate ignored, replay idempotent
    router.resetForTesting(); TestRecorder.shared.reset()
    lock.appIsLocked = true
    now += 10
    let a = URL(fileURLWithPath: "/private/tmp/a.txt")
    let b = URL(fileURLWithPath: "/private/tmp/b.txt")
    router.receive(a, source: .warmScene)
    router.receive(a, source: .swiftUIOnOpenURL)
    now += 0.1
    router.receive(b, source: .swiftUIOnOpenURL)
    emit("LOCKED_BEFORE", events())
    emit("LOCKED_PENDING", String(router.pending.count))
    router.replayIfPossible()
    emit("LOCKED_HELD", events() + "|" + String(router.pending.count))
    lock.appIsLocked = false
    router.replayIfPossible()
    emit("LOCKED_AFTER", events())
    emit("LOCKED_PENDING_AFTER", String(router.pending.count))
    router.replayIfPossible(); router.replayIfPossible()
    emit("LOCKED_REPEAT", events())
    lock.appIsLocked = false

    // [5] maintenance + lock: maintenance exit while locked stays queued
    router.resetForTesting(); TestRecorder.shared.reset()
    maint.isActive = true; lock.appIsLocked = true
    now += 10
    router.receive(URL(fileURLWithPath: "/private/tmp/m.minisbak"), source: .coldLaunch)
    router.receive(URL(fileURLWithPath: "/private/tmp/n.txt"), source: .warmScene)
    maint.isActive = false
    router.replayIfPossible()
    emit("MAINT_LOCKED_HELD", events() + "|" + String(router.pending.count))
    lock.appIsLocked = false
    router.replayIfPossible()
    emit("MAINT_LOCKED_AFTER", events())
    router.replayIfPossible()
    emit("MAINT_LOCKED_REPEAT", events())
    emit("MAINT_PENDING_AFTER", String(router.pending.count))

    // [5b] maintenance only: FIFO order and exactly once after exit
    router.resetForTesting(); TestRecorder.shared.reset()
    maint.isActive = true; lock.appIsLocked = false
    now += 10
    router.receive(URL(string: "minis://settings?x=1")!, source: .warmScene)
    router.receive(URL(fileURLWithPath: "/private/tmp/c.txt"), source: .warmScene)
    emit("MAINT_ONLY_BEFORE", events() + "|" + String(router.pending.count))
    router.replayIfPossible()
    emit("MAINT_ONLY_STILL_ACTIVE", events() + "|" + String(router.pending.count))
    maint.isActive = false
    router.replayIfPossible()
    emit("MAINT_ONLY_AFTER", events())
    router.replayIfPossible()
    emit("MAINT_ONLY_REPEAT", events())
    emit("MAINT_ONLY_PENDING_AFTER", String(router.pending.count))

    // [6] logs
    let logs = CrashReporter.shared.lines.joined(separator: "\n")
    emit("LOG_HAS_SECRET", String(logs.contains("SECRETQUERY") || logs.contains("secret-file") || logs.contains("token=")))
    emit("LOG_HAS_ROUTED", String(logs.contains("url routed by=") && logs.contains("source=warm-scene") && logs.contains("rid=")))
    emit("LOG_RECEIVED_LINE", logs.split(separator: "\n").first(where: { $0.contains("url received") }).map(String.init) ?? "")
    exit(0)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 5) { emit("TIMEOUT", "1"); exit(2) }
RunLoop.main.run()
"""#.write(to: main, atomically: true, encoding: .utf8)

let bin = tmp.appendingPathComponent("urlrouter-tests").path
let (cs, co) = run("/usr/bin/xcrun", ["swiftc", "-o", bin,
    ios.appendingPathComponent("Shared/LogRedaction.swift").path,
    ios.appendingPathComponent("Shared/AppLogger.swift").path,
    ios.appendingPathComponent("Shared/ExternalURLOpenRouter.swift").path,
    stubs.path, main.path])
guard cs == 0 else { print("❌ compile failed:\n\(co)"); exit(1) }
let (rs, out) = run(bin, [])
guard rs == 0 else { print("❌ harness failed (\(rs)):\n\(out)"); exit(1) }
var r: [String: String] = [:]
for line in out.split(separator: "\n") {
    let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
    if parts.count == 2 { r[String(parts[0])] = String(parts[1]) }
}

print("[1] warm start")
check("warm file routes to generic attachment once",
      r["WARM_EVENTS"] == "backup.attempt,attachment" && r["WARM_PENDING"] == "0")
print("[2] duplicate event vs later open")
check("scene + SwiftUI delivery of one event is processed once", r["DUP_EVENTS"] == "backup.attempt,attachment")
check("same URL again inside the window is still deduped", r["DUP_TWICE_EVENTS"] == "backup.attempt,attachment")
check("same URL after the window routes again",
      r["LATER_EVENTS"] == "backup.attempt,attachment,backup.attempt,attachment")
print("[3] precedence")
check("backup package wins and never reaches attachment", r["BACKUP_EVENTS"] == "backup.attempt,backup.handled")
check("plugin hook sits between backup and attachment",
      r["PLUGIN_EVENTS"] == "backup.attempt,plugin.attempt,plugin.handled")
check("unhandled plugin falls back to generic attachment",
      r["PLUGIN_FALLBACK_EVENTS"] == "backup.attempt,plugin.attempt,attachment")
check("non-file deep link reaches DeepLinkRouter", r["DEEP_EVENTS"] == "backup.attempt,deepLink")
print("[4] locked queue + idempotent replay")
check("locked URLs do not route immediately", r["LOCKED_BEFORE"] == "")
check("two distinct URLs queued, duplicate delivery not queued twice", r["LOCKED_PENDING"] == "2")
check("replay while still locked is a no-op", r["LOCKED_HELD"] == "|2")
check("unlock replays FIFO exactly once", r["LOCKED_AFTER"] == "backup.attempt,attachment,backup.attempt,attachment")
check("queue is empty after replay", r["LOCKED_PENDING_AFTER"] == "0")
check("repeated replay notifications do not re-route", r["LOCKED_REPEAT"] == r["LOCKED_AFTER"])
print("[5] maintenance")
check("maintenance exit while locked keeps both queued", r["MAINT_LOCKED_HELD"] == "|2")
check("unlock after maintenance replays backup before attachment in FIFO order",
      r["MAINT_LOCKED_AFTER"] == "backup.attempt,backup.handled,backup.attempt,attachment")
check("repeated replay after maintenance is idempotent", r["MAINT_LOCKED_REPEAT"] == r["MAINT_LOCKED_AFTER"] && r["MAINT_PENDING_AFTER"] == "0")
check("while maintenance is active nothing routes", r["MAINT_ONLY_BEFORE"] == "|2" && r["MAINT_ONLY_STILL_ACTIVE"] == "|2")
check("maintenance exit replays deep link then attachment once",
      r["MAINT_ONLY_AFTER"] == "backup.attempt,deepLink,backup.attempt,attachment")
check("repeated exit notification does not duplicate", r["MAINT_ONLY_REPEAT"] == r["MAINT_ONLY_AFTER"] && r["MAINT_ONLY_PENDING_AFTER"] == "0")
print("[6] safe logs")
check("logs contain no raw query, token or filename", r["LOG_HAS_SECRET"] == "false")
check("routed log carries handler, source enum and rid", r["LOG_HAS_ROUTED"] == "true")
let received = r["LOG_RECEIVED_LINE"] ?? ""
check("received log carries URL shape only",
      received.contains("source=") && received.contains("rid=") && received.contains("scheme=")
      && received.contains("queryItems=") && !received.contains("SECRET"))

print("[7] source guards")
let app = source("MinisApp.swift")
let delegate = source("AppDelegate.swift")
let routerSrc = source("Shared/ExternalURLOpenRouter.swift")
check("MinisApp has no lock-screen URL holder or duplicate maintenance guard",
      !app.contains("pendingURLWhileLocked") && app.components(separatedBy: "guard !RootfsMaintenanceState.shared.isActive else").count - 1 == 0)
check("MinisApp has a single maintenance-exit observer", app.components(separatedBy: "publisher(for: .rootfsMaintenanceExited)").count - 1 == 1)
check("MinisApp routes onOpenURL through the shared router",
      app.contains("ExternalURLOpenRouter.shared.receive(url, source: .swiftUIOnOpenURL)")
      && app.contains("ExternalURLOpenRouter.shared.replayIfPossible()"))
check("SceneDelegate cold + warm paths use the shared router",
      delegate.contains("ExternalURLOpenRouter.shared.receive(url, source: source)")
      && delegate.contains("phase == \"willConnectTo\" ? .coldLaunch : .warmScene"))
check("router keeps the reserved plugin slot between backup and attachment",
      routerSrc.contains("if BackupOpenRouter.handle(url)") && routerSrc.contains("pluginHandler, pluginHandler(url)")
      && routerSrc.contains("else if ExternalFileImporter.canIngest(url)"))
check("no plugin system was added (hook defaults to nil)", routerSrc.contains("static var pluginHandler: ((URL) -> Bool)?"))

print("")
print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
