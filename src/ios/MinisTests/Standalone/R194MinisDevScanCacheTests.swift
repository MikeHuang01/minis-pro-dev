#!/usr/bin/env swift
// R19.4: "每次点进去都要重新扫描" for the MinisDev deployment card.
//
// Two costs were paid on every RootFS page entry:
//   1. the RootHide legacy-copy verification walked jbroot parents and could
//      SHA-256 the 115 MB toolchain, with only a process-memory cache and no
//      single-flight producer;
//   2. getRootfsSize() enumerated the complete installed RootFS each time.
//
// This harness pins the persistent, fingerprinted cache contract and compiles
// the exact Foundation-only cache-policy block from shipping source to execute
// its hit/miss/corruption/invalidation state machine. Static-only checks do not
// claim a device or Xcode run.
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}
let manager = source("iSH/RootfsManager.swift")
let view = source("Views/Rootfs/RootfsManagementView.swift")

var failures = 0
var checks = 0
func check(_ label: String, _ ok: Bool) {
    checks += 1
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}
func codeOnly(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
        guard let comment = line.range(of: "//") else { return String(line) }
        return String(line[..<comment.lowerBound])
    }.joined(separator: "\n")
}

// MARK: - 1. Pure policy block is in shipping source and extracted as-is

guard let begin = manager.range(of: "// BEGIN MinisDevScanCachePolicy"),
      let end = manager.range(of: "// END MinisDevScanCachePolicy", range: begin.upperBound..<manager.endIndex) else {
    print("FAIL could not extract MinisDevScanCachePolicy")
    exit(1)
}
let pureBlock = String(manager[begin.lowerBound..<end.upperBound])
check("shipping source owns one marked Foundation-only policy block",
      pureBlock.contains("enum MinisDevScanCachePolicy")
        && !pureBlock.contains("AppLocalized(")
        && !pureBlock.contains("FileManager"))

// MARK: - 2. Persistent verification cache + cheap fingerprint contract

let fingerprint = between(manager, "private static func rootHideCacheFingerprint(", "/// Cached `state` + removal plan, verified")
check("persistent cache uses a versioned, bounded, atomic envelope in app storage",
      manager.contains("struct StoredRootHideScan: Codable, Equatable")
        && manager.contains("MinisDevCache")
        && manager.contains("RootHideScan-v\\(MinisDevScanCachePolicy.schema).json")
        && manager.contains("scanCacheByteLimit = 64 * 1024")
        && manager.contains("size > 0, size <= Int64(scanCacheByteLimit)")
        && manager.contains("options: .atomic")
        && manager.contains("MinisDevScanCachePolicy.decode(data, expectedAppVersion: cacheAppVersion)")
        && manager.contains("MinisDevScanCachePolicy.encode(stored, fingerprint: fingerprint,"))
check("fingerprint is metadata-only: lstat dev/ino/size/mtime/ctime, never file content",
      manager.contains("private static func cacheFileStamp(_ url: URL) -> String {")
        && manager.contains("guard lstat(url.path, &info) == 0 else { return \"missing\" }")
        && manager.contains("info.st_dev")
        && manager.contains("info.st_ino")
        && manager.contains("info.st_size")
        && manager.contains("info.st_mtimespec")
        && manager.contains("info.st_ctimespec")
        && fingerprint.contains("SHA256.hash(data: Data(joined.utf8))"))
check("fingerprint covers rootfs path/device, markers, toolchain, app version and executable",
      fingerprint.contains("rootfs.path=")
        && fingerprint.contains("rootfs.stamp=")
        && fingerprint.contains("data.stamp=")
        && fingerprint.contains("arch.stamp=")
        && fingerprint.contains("canonical.target=")
        && fingerprint.contains("canonical.marker=")
        && fingerprint.contains("canonical.generic=")
        && fingerprint.contains("v2/toolchain.tar.gz")
        && manager.contains("info?[\"CFBundleShortVersionString\"] as? String")
        && manager.contains("info?[\"CFBundleVersion\"] as? String")
        && fingerprint.contains("app=\\(cacheAppVersion)")
        && fingerprint.contains("bundle.stamp=")
        && fingerprint.contains("executable.stamp="))
check("fingerprint covers RootHide discovery parents, active Documents and hidden payload metadata",
      fingerprint.contains("DeviceEnvironmentInfo.shared.kinds.contains(.roothide)")
        && fingerprint.contains("active.lstat=")
        && fingerprint.contains("active.resolved=")
        && fingerprint.contains("active.identity=")
        && fingerprint.contains("for parent in rootHideJbrootParents")
        && fingerprint.contains("hidden.docs=")
        && fingerprint.contains("hidden.target=")
        && fingerprint.contains("hidden.\\(relative)=")
        && fingerprint.contains("markerName, genericMarkerName")
        && !fingerprint.contains("contentsOfDirectory")
        && !fingerprint.contains("sha256(of:"))
check("cached result is rejected on schema, app version, empty or changed fingerprint",
      manager.contains("cached.schema == expectedSchema")
        && manager.contains("cached.appVersion == expectedAppVersion")
        && manager.contains("!cached.fingerprint.isEmpty")
        && manager.contains("cached.fingerprint == currentFingerprint")
        && manager.contains("else { return .rescan }"))
check("corrupt or mismatched cached state falls back to a real scan",
      manager.contains("guard let data,")
        && manager.contains("try? JSONDecoder().decode(Envelope<Value>.self, from: data)")
        && manager.contains("if let envelope = loadStoredRootHideEnvelope(),")
        && manager.contains("restoreStoredRootHideScan(envelope.value)")
        && manager.contains("if MinisDevScanCachePolicy.verdict(cached: envelope,")
        && manager.contains("let fresh = rootHideStateAndRemovalPlan()"))
check("restored cache must still describe <RootHide Documents>/MinisDev and a consistent removal plan",
      manager.contains("rootHideDocumentsPath(fromResolvedPath: documents.path) == documents.path")
        && manager.contains("target == documents.appendingPathComponent(\"MinisDev\", isDirectory: true).standardizedFileURL")
        && manager.contains("URL(fileURLWithPath: planDirectoryPath, isDirectory: true).standardizedFileURL == target")
        && manager.contains("URL(fileURLWithPath: planDocumentsPath, isDirectory: true).standardizedFileURL == documents")
        && manager.contains("if kind == .unmanagedConflict && planDetail.isEmpty { return nil }")
        && manager.contains("case \"absent\":")
        && manager.contains("case \"installed\":")
        && manager.contains("case \"legacy\":")
        && manager.contains("case \"conflict\":"))
check("unavailable/uncertain scan outcomes are never persisted or served from cache",
      manager.contains("case .unavailable:\n            // A transient discovery failure is never persisted as a fact.\n            return nil")
        && manager.contains("if accepted, let stored, stable, !fingerprint.isEmpty {")
        && manager.contains("// Unavailable or changed-during-scan: answer honestly")
        && manager.contains("return (state: fresh.state, plan: fresh.plan)"))
check("canonical RootFS validation is still computed live, not fabricated from a cache miss",
      view.contains("let canonicalState = installed ? MinisDevEnvironmentInstaller.state() : .absent")
        && manager.contains("static func cachedMinisDevSnapshot() -> CachedMinisDevSnapshot?")
        && manager.contains("guard let envelope = loadStoredRootHideEnvelope(),")
        && manager.contains("let restored = restoreStoredRootHideScan(envelope.value) else { return nil }"))
let snapshotReader = between(manager, "static func cachedMinisDevSnapshot()", "/// Report the legacy hidden Documents copy")
check("R19.5 sync snapshot reader reads memory or the small persisted JSON, never scans, never fabricates installed on a miss",
      snapshotReader.contains("if let cached = cachedScan {")
        && snapshotReader.contains("rootHideState: cached.state")
        && snapshotReader.contains("canonicalState: cached.canonicalState")
        && snapshotReader.contains("guard let envelope = loadStoredRootHideEnvelope(),")
        && snapshotReader.contains("let canonical = restored.canonicalState")
        && snapshotReader.contains("?? (RootfsManager.shared.isInstalled ? state() : .absent)")
        && snapshotReader.contains("return CachedMinisDevSnapshot(canonicalState: canonical,")
        && !snapshotReader.contains(".installed(")
        && !snapshotReader.contains("cachedRootHideStateAndPlan()")
        && !snapshotReader.contains("rootHideStateAndRemovalPlan()")
        && !snapshotReader.contains("sha256("))

// MARK: - 3. Single-flight, generation and invalidation contract

let producer = between(manager, "private static func cachedRootHideStateAndPlanOnProducerQueue()", "/// Drop the cached scan.")
check("R19.5 persisted snapshot also carries the canonical RootFS deployment; R19.4 envelopes stay readable",
      manager.contains("static let schema = 1")
        && manager.contains("let canonicalKind: String?")
        && manager.contains("let canonicalDigest: String?")
        && manager.contains("let canonicalState: State")
        && manager.contains("private static func restoredCanonicalState(_ stored: StoredRootHideScan) -> State?")
        && manager.contains("guard stored.canonicalKind == nil || canonicalState != nil else { return nil }")
        && producer.contains("let canonical = RootfsManager.shared.isInstalled ? state() : .absent")
        && producer.contains("storedRootHideScan(state: fresh.state, plan: fresh.plan, canonical: canonical)")
        && producer.contains("canonicalState: canonical")
        && producer.contains("canonicalState: restored.canonicalState\n                                                            ?? (RootfsManager.shared.isInstalled ? state() : .absent)"))
check("concurrent triggers serialize behind one scan cache producer",
      manager.contains("private static let scanCacheQueue = DispatchQueue(label: \"com.openminis.minisdev.scan-cache\"")
        && manager.contains("return scanCacheQueue.sync {")
        && producer.contains("let fingerprint = rootHideCacheFingerprint(documentsPath: candidate.documentsPath)")
        && producer.contains("if sameCandidate, verdict == .reusable {")
        && producer.contains("guard let ticket = scanCacheFlight.begin() else {")
        && producer.contains("let accepted = scanCacheFlight.finish(ticket)")
        && producer.contains("if accepted {\n                        cachedScan = CachedRootHideScan(")
        && producer.contains("// Invalidated while scanning: discard and produce the new state."))
check("a scan overlapping mutation is not persisted (before/after fingerprint check)",
      producer.contains("let fingerprintBefore = rootHideCacheFingerprint(documentsPath: nil)")
        && producer.contains("let fingerprintAfter = rootHideCacheFingerprint(documentsPath: nil)")
        && producer.contains("let stable = fingerprintBefore == fingerprintAfter")
        && producer.contains("accepted, let stored, stable, !fingerprint.isEmpty"))
check("invalidation advances generation, detaches stale producers and deletes the persistent cache",
      manager.contains("scanCacheFlight.invalidate()")
        && manager.contains("cachedScan = nil")
        && manager.contains("try? FileManager.default.removeItem(at: url)")
        && manager.contains("RootfsManager.shared.invalidateRootfsSizeCache()")
        && manager.contains("guard force else { return }")
        && manager.contains("scanCacheFlight.finish(ticket)"))
check("all real mutation paths explicitly invalidate the scan/size caches",
      manager.contains("private func discardOldRootfs() throws {\n        defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }")
        && manager.contains("static func install(from sourceURL: URL,")
        && manager.contains("defer { invalidateRootHideDocumentsScan() }")
        && manager.contains("static func remove() throws {\n        defer { invalidateAgentCapabilitySnapshot() }\n        defer { invalidateRootHideDocumentsScan() }")
        && manager.contains("static func installGenericEnvironment(")
        && manager.contains("func reset(keepUserData: Bool = false) throws -> URL? {\n        lifecycleLock.lock(); defer { lifecycleLock.unlock() }\n        defer { MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot() }\n        defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }")
        && manager.contains("func restoreUserData(from backupURL: URL) throws {\n        lifecycleLock.lock(); defer { lifecycleLock.unlock() }\n        defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }")
        && view.contains("if forceRefresh { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }"))
let r20Install = between(manager, "func installIfNeeded() throws {", "/// Validate a staged or live RootFS")
check("installIfNeeded validates the bundled archive, invalidates every post-bundle return through defer, and commits through the journaled R20 engine",
      r20Install.contains("guard let zipURL = Bundle.main.url(forResource: \"alpine-rootfs\"")
        && r20Install.contains("defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }")
        && r20Install.contains("result = try rootInstallEngine.install(hooks: R20RootfsInstallHooks(")
        && r20Install.contains("if case .alreadyInstalled = result {")
        && r20Install.contains("if case .replacedPreservingOld(let oldURL) = result {")
        && r20Install.contains("invalidateRootfsSizeCache()")
        && r20Install.contains("MinisDevEnvironmentInstaller.recoverInterruptedOperations()")
        && r20Install.range(of: "guard let zipURL")!.lowerBound < r20Install.range(of: "defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }")!.lowerBound
        && r20Install.range(of: "defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }")!.lowerBound < r20Install.range(of: "result = try rootInstallEngine.install")!.lowerBound
        && r20Install.range(of: "result = try rootInstallEngine.install")!.lowerBound < r20Install.range(of: "if case .alreadyInstalled = result {")!.lowerBound)

// MARK: - 4. No full tree walk on a warm page entry; honest checking state

let refresh = between(view, "func refresh(force: Bool = false) {", "/// Local import accepts the outer environment ZIP")
let refreshMain = between(refresh, "func refresh(force: Bool = false) {", "DispatchQueue.global(qos: .utility).async {")
let refreshBackground = between(refresh, "DispatchQueue.global(qos: .utility).async {", "DispatchQueue.main.async {")
let refreshMainCode = codeOnly(refreshMain)
check("warm/cold first paint on main only reads the cached snapshot and cheap installed flag",
      refreshMainCode.contains("let cached = MinisDevEnvironmentInstaller.cachedMinisDevSnapshot()")
        && refreshMainCode.contains("let installedNow = RootfsManager.shared.isInstalled")
        && refreshMainCode.contains("applyCachedMinisDevSnapshot(cached, installed: installedNow)")
        && !refreshMainCode.contains("cachedRootHideStateAndPlan")
        && !refreshMainCode.contains("rootHideStateAndRemovalPlan")
        && !refreshMainCode.contains("getRootfsSize")
        && !refreshMainCode.contains("computeRootfsSize")
        && !refreshMainCode.contains("contentsOfDirectory")
        && !refreshMainCode.contains("sha256("))
check("background producer and size reuse stay off the main thread",
      refreshBackground.contains("MinisDevEnvironmentInstaller.cachedRootHideStateAndPlan()")
        && refreshBackground.contains("RootfsManager.shared.getRootfsSize()")
        && refreshMain.contains("isCheckingMinisDevState = true"))
check("cache miss paints checking/unknown instead of deployed",
      view.contains("if isCheckingMinisDevState {\n            return AppLocalized(\"Checking RootHide Documents for an existing build environment…\")\n        }")
        && view.contains("var minisDevIsManaged: Bool {\n        switch minisDevState {\n        case .installed, .invalidManaged: return true\n        default: return false\n        }\n    }")
        && view.contains("if isCheckingMinisDevState { return AppLocalized(\"Checking RootHide Documents for an existing build environment…\") }"))
check("R19.5 init adopts the cached snapshot and only a true miss sets Checking",
      view.contains("init() {\n        let installedNow = RootfsManager.shared.isInstalled\n        isInstalled = installedNow\n        if let cached = MinisDevEnvironmentInstaller.cachedMinisDevSnapshot() {\n            applyCachedMinisDevSnapshot(cached, installed: installedNow)\n        } else {\n            isCheckingMinisDevState = true\n        }\n    }")
        && view.contains("private func applyCachedMinisDevSnapshot(_ snapshot: MinisDevEnvironmentInstaller.CachedMinisDevSnapshot,")
        && view.contains("let canonical: MinisDevEnvironmentInstaller.State = installed ? snapshot.canonicalState : .absent")
        && view.contains("hasBothMinisDevCopies = RootfsManagementViewModel.hasBothMinisDevCopies(canonical: canonical,")
        && view.contains("isCheckingMinisDevState = false"))
check("R19.5 background revalidation still replaces the cached paint when the verified answer differs",
      refreshBackground.contains("MinisDevEnvironmentInstaller.cachedRootHideStateAndPlan()")
        && refreshBackground.contains("let canonicalState = installed ? MinisDevEnvironmentInstaller.state() : .absent")
        && refresh.contains("self.minisDevState = canonicalState")
        && refresh.contains("self.minisDevRootHideState = hidden.state")
        && refresh.contains("self.isCheckingMinisDevState = false"))

// MARK: - 5. RootFS directory total is not re-walked per entry

let sizeReader = between(manager, "func getRootfsSize() throws -> Int64 {", "private func unzipFile(")
check("getRootfsSize reuses memory and persisted totals within a short TTL",
      sizeReader.contains("rootfsSizeCacheQueue.sync")
        && sizeReader.contains("now.timeIntervalSince(cached.at) < rootfsSizeCacheTTL")
        && sizeReader.contains("rootfsSizeCachePathKey")
        && sizeReader.contains("storedBytes.int64Value")
        && sizeReader.contains("rootfsSizeCacheGeneration == generation")
        && sizeReader.contains("try computeRootfsSize()")
        && manager.contains("rootfsSizeCacheTTL: TimeInterval = 300")
        && manager.contains("defaults.set(path, forKey: Self.rootfsSizeCachePathKey)"))
check("size cache invalidation clears memory + persisted values and rejects in-flight stale totals",
      manager.contains("func invalidateRootfsSizeCache() {")
        && manager.contains("rootfsSizeCacheGeneration &+= 1")
        && manager.contains("defaults.removeObject(forKey: Self.rootfsSizeCacheBytesKey)")
        && manager.contains("defaults.removeObject(forKey: Self.rootfsSizeCacheAtKey)")
        && manager.contains("defaults.removeObject(forKey: Self.rootfsSizeCachePathKey)")
        && manager.contains("if generation == rootfsSizeCacheGeneration {\n                    rootfsSizeCache = (bytes, completedAt)"))
check("the full-tree enumerator remains in one private cold-path helper only",
      manager.components(separatedBy: "FileManager.default.enumerator(at: rootfsPath").count - 1 == 1
        && manager.contains("private func computeRootfsSize() throws -> Int64 {"))

// MARK: - 6. Execute the extracted shipping policy block

let childSource = ##"""
var checks = 0
var failures = 0
func verify(_ label: String, _ ok: Bool) {
    checks += 1
    if !ok { failures += 1; print("FAIL \(label)") }
}
struct Sample: Codable, Equatable {
    let state: String
    let count: Int
}
let sample = Sample(state: "installed", count: 1)
let fp = "fingerprint-a"
let app = "1.2.0|194"

// App version token is normalized and changes with either field.
verify("app version combines short version and build",
       MinisDevScanCachePolicy.appVersion(short: " 1.2.0 ", build: "194") == app)
verify("app version differs when build differs",
       MinisDevScanCachePolicy.appVersion(short: "1.2.0", build: "195") != app)
verify("app version differs when short version differs",
       MinisDevScanCachePolicy.appVersion(short: "1.3.0", build: "194") != app)

// Fresh miss is never installed/reused.
let noEnvelope: MinisDevScanCachePolicy.Envelope<Sample>? = nil
verify("cold miss asks for a real scan",
       MinisDevScanCachePolicy.verdict(cached: noEnvelope, currentFingerprint: fp,
                                       expectedAppVersion: app) == .rescan)

// Round-trip carries the verified value and reuses it only on complete match.
let encoded = MinisDevScanCachePolicy.encode(sample, fingerprint: fp, appVersion: app)
verify("encode produces bounded-style JSON envelope", encoded != nil)
let decoded: MinisDevScanCachePolicy.Envelope<Sample>? =
    MinisDevScanCachePolicy.decode(encoded, expectedAppVersion: app)
verify("valid envelope decodes with unchanged value",
       decoded?.schema == MinisDevScanCachePolicy.schema
       && decoded?.appVersion == app
       && decoded?.fingerprint == fp
       && decoded?.value == sample)
verify("matching schema/app/fingerprint reuses verified result",
       MinisDevScanCachePolicy.verdict(cached: decoded, currentFingerprint: fp,
                                       expectedAppVersion: app) == .reusable)
verify("changed rootfs/file fingerprint rescans",
       MinisDevScanCachePolicy.verdict(cached: decoded, currentFingerprint: "fingerprint-b",
                                       expectedAppVersion: app) == .rescan)
verify("app upgrade rescans even with old matching fingerprint",
       MinisDevScanCachePolicy.verdict(cached: decoded, currentFingerprint: fp,
                                       expectedAppVersion: "1.3.0|194") == .rescan)
let oldSchema: MinisDevScanCachePolicy.Envelope<Sample>? =
    MinisDevScanCachePolicy.decode(encoded, expectedAppVersion: app,
                                   expectedSchema: MinisDevScanCachePolicy.schema + 1)
verify("old/new schema mismatch rejects the document", oldSchema == nil)
verify("empty current fingerprint never reuses",
       MinisDevScanCachePolicy.verdict(cached: decoded, currentFingerprint: "",
                                       expectedAppVersion: app) == .rescan)
let emptyFpEnvelope = MinisDevScanCachePolicy.Envelope<Sample>(schema: MinisDevScanCachePolicy.schema,
                                                               appVersion: app, fingerprint: "",
                                                               value: sample)
verify("envelope without fingerprint is never reusable",
       MinisDevScanCachePolicy.verdict(cached: emptyFpEnvelope, currentFingerprint: fp,
                                       expectedAppVersion: app) == .rescan)

// Corrupted/truncated/wrong-shape/oversized input safely falls back to scan.
let corrupt: MinisDevScanCachePolicy.Envelope<Sample>? =
    MinisDevScanCachePolicy.decode(Data("{not-json".utf8), expectedAppVersion: app)
verify("malformed JSON is a miss, not an installed claim", corrupt == nil)
if let encoded {
    let truncated: MinisDevScanCachePolicy.Envelope<Sample>? =
        MinisDevScanCachePolicy.decode(encoded.prefix(encoded.count / 2), expectedAppVersion: app)
    verify("truncated cache document is rejected", truncated == nil)
    let oldApp: MinisDevScanCachePolicy.Envelope<Sample>? =
        MinisDevScanCachePolicy.decode(encoded, expectedAppVersion: "0.9|1")
    verify("document written by another app version is rejected", oldApp == nil)
    let tampered = Data(String(decoding: encoded, as: UTF8.self)
        .replacingOccurrences(of: "\"count\":1", with: "\"count\":\"oops\"")
        .utf8)
    let badValue: MinisDevScanCachePolicy.Envelope<Sample>? =
        MinisDevScanCachePolicy.decode(tampered, expectedAppVersion: app)
    verify("document with corrupted value shape is rejected", badValue == nil)
}
let emptyData: MinisDevScanCachePolicy.Envelope<Sample>? =
    MinisDevScanCachePolicy.decode(Data(), expectedAppVersion: app)
verify("empty cache document is rejected", emptyData == nil)
let nilData: MinisDevScanCachePolicy.Envelope<Sample>? =
    MinisDevScanCachePolicy.decode(nil, expectedAppVersion: app)
verify("missing cache document is rejected", nilData == nil)

// Flight state: one active producer, clean finish, invalidation detaches stale work.
var flight = MinisDevScanCachePolicy.Flight()
let id1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
let id2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
let first = flight.begin(id: id1)
verify("first producer gets generation 0 ticket", first?.generation == 0 && first?.id == id1)
verify("concurrent producer is refused while a scan is in flight", flight.begin(id: id2) == nil)
verify("finishing the current ticket is accepted", first.map { flight.finish($0) } == true)
verify("a finished ticket cannot finish/publish twice", first.map { flight.finish($0) } == false)
verify("after finish the next producer can run alone", flight.active == nil)

let second = flight.begin(id: id2)
verify("next producer reuses generation when nothing invalidated", second?.generation == 0)
flight.invalidate()
verify("invalidation advances generation and detaches the active ticket",
       flight.generation == 1 && flight.active == nil)
verify("a pre-invalidation scan result can never publish", second.map { flight.finish($0) } == false)
let third = flight.begin(id: id2)
verify("fresh producer after invalidation gets new generation", third?.generation == 1)
flight.invalidate()
let fourth = flight.begin(id: id1)
verify("second invalidation keeps generation monotonic", fourth?.generation == 2)
verify("new-generation ticket publishes normally", fourth.map { flight.finish($0) } == true)
verify("invalidation never reuses an id/generation ticket",
       first != fourth && second != third)

if failures > 0 { exit(1) }
print("PASS \(checks) policy checks")
"""##

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r194-minisdev-scan-cache-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let mainURL = temporary.appendingPathComponent("main.swift")
do {
    try ("import Foundation\n" + pureBlock + "\n" + childSource).write(to: mainURL, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["swift", mainURL.path]
    try process.run()
    process.waitUntilExit()
    check("extracted shipping policy compiles and passes all executable checks",
          process.terminationStatus == 0)
} catch {
    check("run extracted-policy harness: \(error)", false)
}

print(failures == 0
      ? "\nR194MinisDevScanCacheTests passed (\(checks) checks incl. extracted Swift policy run)"
      : "\nR194MinisDevScanCacheTests FAILED (\(failures) of \(checks))")
exit(failures == 0 ? 0 : 1)
