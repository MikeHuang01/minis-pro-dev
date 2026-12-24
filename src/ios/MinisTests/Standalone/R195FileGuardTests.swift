#!/usr/bin/env swift
// [R19.5] Tests for FileGuardCore.swift additions: host/tool placement,
// device-shell write/truncate text precheck, recovery-trash limits/eviction,
// legacy + damaged manifests, recorded restore root.
//
//   swiftc src/ios/Agent/FileGuard/FileGuardCore.swift \
//          src/ios/MinisTests/Standalone/R195FileGuardTests.swift -o fg195 && ./fg195
//
// Pure Foundation; no UIKit, no app state.

import Foundation

var failures = 0
var checks = 0
func check(_ label: String, _ ok: Bool) {
    checks += 1
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("fg-r195-\(UUID().uuidString)", isDirectory: true)
try! fm.createDirectory(at: base, withIntermediateDirectories: true)

// MARK: - [1] Host/tool placement (guest spelling or host spelling)

print("[1] placeForHostChange")
let cfg = FileGuardConfiguration(
    roots: [
        FileGuardRoot(id: .shared, guestPath: "/var/minis/shared",
                      hostPath: "/host/shared", isProtected: true),
        FileGuardRoot(id: .skills, guestPath: "/var/minis/skills",
                      hostPath: "/host/skills", isProtected: false),
        FileGuardRoot(id: .mount(id: "Obsidian"), guestPath: "/var/minis/mounts/Obsidian",
                      hostPath: "/host/Obsidian", isProtected: true, displayName: "Obsidian"),
    ],
    workspaceProtected: true,
    workspaceGuestPath: "/var/minis/workspace")

let byGuest = FileGuardClassifier.placeForHostChange(
    guestPath: "/var/minis/shared/notes.txt", hostPath: "", config: cfg)
check("guest spelling protected", byGuest.isProtected && byGuest.keyRoot?.id == .shared &&
      byGuest.relativePath == "notes.txt")
let byHostOnly = FileGuardClassifier.placeForHostChange(
    guestPath: "", hostPath: "/host/shared/notes.txt", config: cfg)
check("host-only spelling protected (fd recheck)", byHostOnly.isProtected &&
      byHostOnly.keyRoot?.id == .shared && byHostOnly.relativePath == "notes.txt")
let toolHit = FileGuardClassifier.placeForHostChange(
    guestPath: "/some/other/name", hostPath: "/host/Obsidian/sub/a.md", config: cfg)
check("host spelling finds external mount", toolHit.isProtected &&
      toolHit.keyRoot?.id == .mount(id: "Obsidian") && toolHit.relativePath == "sub/a.md")
let wsHit = FileGuardClassifier.placeForHostChange(
    guestPath: "/var/minis/workspace/sess/notes.md", hostPath: "", config: cfg)
check("workspace via guest spelling", wsHit.isProtected &&
      wsHit.keyRoot?.id == .workspace(sessionId: "sess") && wsHit.relativePath == "sess/notes.md")
check("unprotected skills still not protected", !FileGuardClassifier.placeForHostChange(
    guestPath: "/var/minis/skills/a.md", hostPath: "/host/skills/a.md", config: cfg).isProtected)
check("unrelated path not protected", !FileGuardClassifier.placeForHostChange(
    guestPath: "/tmp/x", hostPath: "/tmp/x", config: cfg).isProtected)
var wsOff = cfg
wsOff.workspaceProtected = false
check("workspace switch off respected", !FileGuardClassifier.placeForHostChange(
    guestPath: "/var/minis/workspace/sess/notes.md", hostPath: "", config: wsOff).isProtected)

// MARK: - [2] Device / built-in shell write precheck

print("[2] FileGuardShellPrecheck write forms")
let preConfig = FileGuardConfiguration(
    roots: [
        FileGuardRoot(id: .shared, guestPath: "/var/minis/shared", isProtected: true),
        FileGuardRoot(id: .skills, guestPath: "/var/minis/skills", isProtected: false),
        FileGuardRoot(id: .mount(id: "Obsidian"), guestPath: "/var/minis/mounts/Obsidian",
                      isProtected: true, displayName: "Obsidian"),
    ],
    workspaceProtected: false,
    workspaceGuestPath: "/var/minis/workspace")

func scan(_ cmd: String, cwd: String = "/var/minis") -> FileGuardShellScan {
    FileGuardShellPrecheck.scan(command: cmd, config: preConfig, cwd: cwd)
}

let redirect = scan("echo hi > /var/minis/shared/a.txt")
check("`>` into protected folder caught as overwrite", !redirect.isEmpty &&
      redirect.operation == .overwrite && redirect.protectedTargets == ["/var/minis/shared/a.txt"])
check("`>>` caught", scan("echo hi >> /var/minis/shared/a.txt").protectedTargets == ["/var/minis/shared/a.txt"])
check("redirect outside protected folder not caught", scan("echo hi > /tmp/out.txt").isEmpty)
check("quoted `>` is not a redirect", scan("echo \"a > /var/minis/shared/b\"").isEmpty)
check("single-quoted `>` is not a redirect", scan("echo 'a > /var/minis/shared/b'").isEmpty)
check("fd duplication skipped, real redirect caught",
      scan("echo hi 2>&1 > /var/minis/shared/c.txt").protectedTargets == ["/var/minis/shared/c.txt"])
let multiRedirect = scan("echo hi 2>/dev/null > /var/minis/shared/c.txt")
check("2>/dev/null not reported, later redirect is",
      multiRedirect.protectedTargets == ["/var/minis/shared/c.txt"])
check("redirect without spaces `>/path`", scan("echo hi >/var/minis/shared/d.txt").protectedTargets ==
      ["/var/minis/shared/d.txt"])
check("relative redirect resolves against cwd",
      scan("echo hi > notes.md", cwd: "/var/minis/shared").protectedTargets == ["/var/minis/shared/notes.md"])
check("relative cwd outside protected folder ignored",
      scan("echo hi > notes.md", cwd: "/var/minis/skills").isEmpty)
check("quoted path with space", scan("echo hi > \"/var/minis/shared/with space.txt\"").protectedTargets ==
      ["/var/minis/shared/with space.txt"])
check("redirect into unprotected skills ignored", scan("echo hi > /var/minis/skills/a.md").isEmpty)
check("variable redirect target not guessed", scan("echo hi > $OUT/a.txt").isEmpty)
check("glob redirect target not guessed", scan("echo hi > /var/minis/shared/*.txt").isEmpty)
check("heredoc redirect target caught", scan("cat <<EOF > /var/minis/shared/doc.txt").protectedTargets ==
      ["/var/minis/shared/doc.txt"])
check("redirect inside a comment ignored", scan("echo ok # > /var/minis/shared/x.txt").isEmpty)

let tr = scan("truncate -s 0 /var/minis/shared/a.txt")
check("truncate -s SIZE caught as truncate", tr.operation == .truncate &&
      tr.protectedTargets == ["/var/minis/shared/a.txt"])
check("truncate --size= caught", scan("truncate --size=10 /var/minis/shared/a.txt").protectedTargets ==
      ["/var/minis/shared/a.txt"])
check("truncate attached size caught", scan("truncate -s0 /var/minis/shared/a.txt").protectedTargets ==
      ["/var/minis/shared/a.txt"])
check("truncate on unprotected ignored", scan("truncate -s 0 /var/minis/skills/a.txt").isEmpty)
check("truncate with redirect: only file is target",
      scan("truncate -s 0 /var/minis/shared/a.txt > /tmp/log").protectedTargets == ["/var/minis/shared/a.txt"])

let dd = scan("dd if=/tmp/in of=/var/minis/shared/img.bin bs=1M")
check("dd of= caught", dd.operation == .overwrite && dd.protectedTargets == ["/var/minis/shared/img.bin"])
check("dd without protected of= ignored", scan("dd if=/tmp/in of=/tmp/out bs=1M").isEmpty)

let cp = scan("cp /tmp/src.txt /var/minis/shared/dst.txt")
check("cp destination caught as overwrite", cp.operation == .overwrite &&
      cp.protectedTargets == ["/var/minis/shared/dst.txt"])
check("cp -t DIR caught", scan("cp -t /var/minis/shared /tmp/a /tmp/b").protectedTargets ==
      ["/var/minis/shared"])
check("cp --target-directory= caught", scan("cp --target-directory=/var/minis/shared /tmp/a").protectedTargets ==
      ["/var/minis/shared"])
let cpRedirect = scan("cp a.txt b.txt > /tmp/log", cwd: "/var/minis/shared")
check("cp destination extracted despite redirect",
      cpRedirect.protectedTargets == ["/var/minis/shared/b.txt"] && cpRedirect.operation == .overwrite)
check("cp into unprotected skipped", scan("cp /tmp/a /var/minis/skills/a").isEmpty)
check("tee target caught", scan("printf hi | tee -a /var/minis/shared/log.txt").protectedTargets ==
      ["/var/minis/shared/log.txt"])

// existing rm/mv behaviour preserved
check("rm still caught as unlink", scan("rm /var/minis/shared/a.txt").operation == .unlink)
check("rm -rf still caught", !scan("rm -rf /var/minis/shared/dir").isEmpty)
check("rmdir still caught", scan("rmdir /var/minis/shared/d").operation == .rmdir)
check("mv onto protected still replace", scan("mv /tmp/x /var/minis/shared/a.txt").operation == .replace)
check("existing echo rm test still empty", scan("echo rm /var/minis/shared/a").isEmpty)
check("existing variable rm test still empty", scan("rm $TARGET/x").isEmpty)
check("existing glob rm test still empty", scan("rm /var/minis/shared/*.txt").isEmpty)

let mixed = scan("rm /var/minis/shared/a.txt && echo x > /var/minis/shared/b.txt")
check("rm + redirect: both targets, delete op kept",
      mixed.protectedTargets == ["/var/minis/shared/a.txt", "/var/minis/shared/b.txt"] &&
      mixed.operation == .unlink)
check("rm + write in different folders: both protected hits",
      scan("rm /var/minis/skills/a && echo x > /var/minis/shared/b.txt").operation == .overwrite)
check("redirect to .git internal exempt",
      scan("echo x > /var/minis/shared/.git/index").isEmpty)
check("cp into .git internal exempt", scan("cp /tmp/x /var/minis/shared/.git/config").isEmpty)
check("@device prefix: rm still caught", scan("@device rm /var/minis/shared/a.txt").operation == .unlink)
check("@device prefix: redirect caught", scan("@device echo x > /var/minis/shared/a.txt").operation == .overwrite)
check("@linux prefix: cp caught", scan("@linux cp /tmp/x /var/minis/shared/a.txt").operation == .overwrite)

// MARK: - [3] Recovery trash limits / eviction / legacy / corrupt

print("[3] Recovery trash limits and manifests")
let root = base.appendingPathComponent("protected", isDirectory: true)
try! fm.createDirectory(at: root, withIntermediateDirectories: true)
let roots = [root.path]
func writeFile(_ name: String, _ content: String) -> URL {
    let url = root.appendingPathComponent(name)
    try! content.data(using: .utf8)!.write(to: url)
    return url
}
func readFile(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

// maxItems eviction: newest kept, oldest evicted
let store2 = FileGuardTrashStore(baseURL: base.appendingPathComponent("trash-items", isDirectory: true))
let a1 = writeFile("a1.txt", "aaaaa")
let a2 = writeFile("a2.txt", "bbbbb")
let a3 = writeFile("a3.txt", "ccccc")
let limits2 = FileGuardTrashLimits(maxBytes: 1000, maxItems: 2)
let i1 = try! store2.stash(guestPath: "/var/minis/shared/a1.txt", hostPath: a1.path, operation: .unlink,
                           now: Date(timeIntervalSince1970: 10), limits: limits2)
let i2 = try! store2.stash(guestPath: "/var/minis/shared/a2.txt", hostPath: a2.path, operation: .unlink,
                           now: Date(timeIntervalSince1970: 20), limits: limits2)
let i3 = try! store2.stash(guestPath: "/var/minis/shared/a3.txt", hostPath: a3.path, operation: .unlink,
                           now: Date(timeIntervalSince1970: 30), limits: limits2)
check("maxItems keeps the newest two", store2.list().map(\.id) == [i3!.id, i2!.id])
check("oldest item evicted", !store2.list().contains(where: { $0.id == i1!.id }))
check("evicted payload folder removed", !fm.fileExists(
    atPath: store2.baseURL.appendingPathComponent("items/\(i1!.id)").path))
check("new size recorded", i3?.size == 5)
check("statistics count/bytes consistent", store2.statistics().count == 2 && store2.statistics().bytes == 10)

// maxBytes eviction: oldest evicted until total fits; a single oversized NEW item is kept
let store3 = FileGuardTrashStore(baseURL: base.appendingPathComponent("trash-bytes", isDirectory: true))
let big = writeFile("big.bin", String(repeating: "x", count: 20))
let small = writeFile("small.bin", "123")
let onlyBig = try! store3.stash(guestPath: "/var/minis/shared/big.bin", hostPath: big.path,
                                operation: .overwrite, limits: FileGuardTrashLimits(maxBytes: 10, maxItems: 10))
check("single oversized new item is kept", onlyBig != nil && store3.statistics().count == 1)
_ = try! store3.stash(guestPath: "/var/minis/shared/small.bin", hostPath: small.path,
                      operation: .unlink, limits: FileGuardTrashLimits(maxBytes: 10, maxItems: 10))
check("older oversized item evicted for the new one", store3.statistics().count == 1 &&
      store3.list().first?.guestPath == "/var/minis/shared/small.bin")

// changing limits later trims the oldest
let store4 = FileGuardTrashStore(baseURL: base.appendingPathComponent("trash-enforce", isDirectory: true))
let e1 = writeFile("e1.txt", "111")
let e2 = writeFile("e2.txt", "222")
let e3 = writeFile("e3.txt", "333")
_ = try! store4.stash(guestPath: "/var/minis/shared/e1.txt", hostPath: e1.path, operation: .unlink,
                      now: Date(timeIntervalSince1970: 1))
_ = try! store4.stash(guestPath: "/var/minis/shared/e2.txt", hostPath: e2.path, operation: .unlink,
                      now: Date(timeIntervalSince1970: 2))
_ = try! store4.stash(guestPath: "/var/minis/shared/e3.txt", hostPath: e3.path, operation: .unlink,
                      now: Date(timeIntervalSince1970: 3))
check("three items before enforcing a lower limit", store4.list().count == 3)
let evictedCount = store4.enforceLimits(FileGuardTrashLimits(maxBytes: 1000, maxItems: 1))
check("enforceLimits evicts oldest to the new cap", evictedCount == 2 && store4.list().count == 1 &&
      store4.list().first?.guestPath == "/var/minis/shared/e3.txt")

// recorded restore root + limits fallback
let store5 = FileGuardTrashStore(baseURL: base.appendingPathComponent("trash-root", isDirectory: true))
let r1 = writeFile("rooted.txt", "rooted")
let rooted = try! store5.stash(guestPath: "/var/minis/shared/rooted.txt", hostPath: r1.path,
                               operation: .unlink, allowedRoot: roots.first)
check("rootHostPath recorded", rooted?.rootHostPath == roots.first)
let r2 = writeFile("noroot.txt", "noroot")
let unrooted = try! store5.stash(guestPath: "/var/minis/shared/noroot.txt", hostPath: r2.path,
                                 operation: .unlink, allowedRoot: "relative/root")
check("unsafe allowedRoot not recorded", unrooted?.rootHostPath == nil)

// R19.4 legacy manifest (no size / rootHostPath keys) still decodes + restores
let store6 = FileGuardTrashStore(baseURL: base.appendingPathComponent("trash-legacy", isDirectory: true))
let legacyFile = writeFile("legacy.txt", "legacy")
let legacyPayloadDir = store6.baseURL.appendingPathComponent("items/LEGACY-0001", isDirectory: true)
try! fm.createDirectory(at: legacyPayloadDir, withIntermediateDirectories: true)
try! "abc".data(using: .utf8)!.write(to: legacyPayloadDir.appendingPathComponent("payload"))
let legacyJSON = "[{\"id\":\"LEGACY-0001\",\"guestPath\":\"/var/minis/shared/legacy.txt\","
    + "\"hostPath\":\"\(legacyFile.path)\",\"deletedAt\":500,\"kind\":\"file\",\"isDirectory\":false,"
    + "\"symlinkTarget\":null,\"followedSymlink\":false,\"operation\":1}]"
try! legacyJSON.data(using: .utf8)!.write(to: store6.baseURL.appendingPathComponent("manifest.json"))
check("legacy manifest decodes", store6.list().count == 1 && store6.manifestIsReadable())
check("legacy item has nil new fields", store6.list().first?.size == nil && store6.list().first?.rootHostPath == nil)
check("legacy bytes measured from disk", store6.statistics().bytes == 3)
try! fm.removeItem(at: legacyFile)
let restoredLegacy = try! store6.restore(id: "LEGACY-0001", allowedRoots: roots)
check("legacy item restores its payload", restoredLegacy.id == "LEGACY-0001" && readFile(legacyFile) == "abc")

// damaged manifest: display says unreadable, stash fails closed, empty resets
try! fm.createDirectory(at: store2.baseURL, withIntermediateDirectories: true)
try! "not json".data(using: .utf8)!.write(to: store2.baseURL.appendingPathComponent("manifest.json"))
check("damaged manifest reported unreadable", store2.manifestIsReadable() == false)
check("damaged manifest lists nothing", store2.list().isEmpty)
let dmgFile = writeFile("damaged.txt", "keep")
var stashFailedClosed = false
do {
    _ = try store2.stash(guestPath: "/var/minis/shared/damaged.txt", hostPath: dmgFile.path, operation: .unlink)
} catch {
    stashFailedClosed = true
    check("stash failure is ioFailure or notFound", (error as? FileGuardTrashError) == .ioFailure)
}
check("stash fails closed on damaged manifest", stashFailedClosed)
check("original untouched after fail-closed stash", readFile(dmgFile) == "keep")
_ = try! store2.empty()
check("empty resets damaged manifest", store2.manifestIsReadable() && store2.list().isEmpty)
let afterReset = try! store2.stash(guestPath: "/var/minis/shared/damaged.txt", hostPath: dmgFile.path,
                                   operation: .unlink)
check("stash works after reset", afterReset != nil && store2.list().count == 1)

// settings defaults
check("default size cap 512 MB", FileGuardSettings.defaultTrashMaxBytes == 512 * 1024 * 1024)
check("default item cap 200", FileGuardSettings.defaultTrashMaxItems == 200)
let fallbackLimits = FileGuardSettings.trashLimits(maxBytes: 0, maxItems: -1)
check("non-positive limits fall back to defaults", fallbackLimits == FileGuardTrashLimits.standard)

try? fm.removeItem(at: base)

print("")
if failures == 0 {
    print("PASS R195FileGuardTests (\(checks) checks)")
    exit(0)
} else {
    print("FAIL R195FileGuardTests (\(failures)/\(checks) failed)")
    exit(1)
}
