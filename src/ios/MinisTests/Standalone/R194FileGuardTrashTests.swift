#!/usr/bin/env swift
// [R19.4] Tests for the FileGuard Recovery Trash and the new in-place-write
// operation codes in Agent/FileGuard/FileGuardCore.swift (pure Foundation).
//
//   swiftc src/ios/Agent/FileGuard/FileGuardCore.swift \
//          src/ios/MinisTests/Standalone/R194FileGuardTrashTests.swift -o fgtrash && ./fgtrash
//
// Covers: enum raw values matching fake.h FAKEFS_GUARD_*; git-internal
// exclusions for write ops; copy-before-delete stash for unlink / overwrite /
// replace / rmdir; symlink handling (link saved as link, write-through-link
// saves the target); restore recreating nested parents; refusal of existing
// destinations, "..", unsafe ids and destinations outside allowed roots
// (including via symlinked parents); corrupt-manifest fail-closed; empty().

import Foundation

var failures = 0
var checks = 0
func check(_ label: String, _ ok: Bool) {
    checks += 1
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

func expectThrows(_ label: String, _ expected: FileGuardTrashError, _ body: () throws -> Void) {
    do {
        try body()
        check(label, false)
    } catch let error as FileGuardTrashError {
        if error == expected {
            check(label, true)
        } else {
            check("\(label) (got \(error))", false)
        }
    } catch {
        check("\(label) (unexpected error)", false)
    }
}

let fm = FileManager.default
let base = fm.temporaryDirectory.appendingPathComponent("fg-r194-\(UUID().uuidString)", isDirectory: true)
let root = base.appendingPathComponent("protected", isDirectory: true)
let trashDir = base.appendingPathComponent("trash", isDirectory: true)
try! fm.createDirectory(at: root.appendingPathComponent("nested/sub", isDirectory: true),
                        withIntermediateDirectories: true)
try! fm.createDirectory(at: base.appendingPathComponent("outside", isDirectory: true),
                        withIntermediateDirectories: true)
let store = FileGuardTrashStore(baseURL: trashDir)
let roots = [root.path]

func write(_ text: String, _ url: URL) {
    try! text.data(using: .utf8)!.write(to: url)
}
func read(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}
func realPath(_ url: URL) -> String {
    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(url.path, &buf) != nil else { return "" }
    return String(cString: buf)
}

// MARK: - [1] Operation codes and exclusions

print("[1] FileGuardOperation / exclusions")
check("overwrite raw value matches FAKEFS_GUARD_WRITE", FileGuardOperation.overwrite.rawValue == 4)
check("truncate raw value matches FAKEFS_GUARD_TRUNCATE", FileGuardOperation.truncate.rawValue == 5)
check("delete ops unchanged", FileGuardOperation.unlink.rawValue == 1 &&
      FileGuardOperation.rmdir.rawValue == 2 && FileGuardOperation.replace.rawValue == 3)
check("overwrite is a write, not a delete", FileGuardOperation.overwrite.isWrite && !FileGuardOperation.overwrite.isDelete)
check("truncate is a write", FileGuardOperation.truncate.isWrite)
check("replace is neither write nor delete", !FileGuardOperation.replace.isWrite && !FileGuardOperation.replace.isDelete)
check("git index writes exempt", FileGuardExclusions.isGitInternal(".git/index", .overwrite))
check("git config truncate exempt", FileGuardExclusions.isGitInternal(".git/config", .truncate))
check("work tree write NOT exempt", !FileGuardExclusions.isGitInternal("src/main.swift", .overwrite))
check("plain file write NOT exempt", !FileGuardExclusions.isGitInternal("notes.md", .truncate))
check("trash setting key", FileGuardSettings.trashEnabledKey == "files.trash.enabled")
check("category keys still five", FileGuardSettings.categoryKeys.count == 5)

// MARK: - [2] Path hygiene

print("[2] Path hygiene")
check("safe absolute", FileGuardTrashStore.isSafeAbsolute("/a/b/c.txt"))
check("reject relative", !FileGuardTrashStore.isSafeAbsolute("a/b.txt"))
check("reject dotdot", !FileGuardTrashStore.isSafeAbsolute("/a/../b"))
check("reject NUL", !FileGuardTrashStore.isSafeAbsolute("/a/\0b"))
check("safe uuid id", FileGuardTrashStore.isSafeItemID("0F8E2E5A-1111-2222-3333-444455556666"))
check("reject slash id", !FileGuardTrashStore.isSafeItemID("../x"))
check("reject empty id", !FileGuardTrashStore.isSafeItemID(""))
check("canonicalAllowingMissing appends missing tail",
      FileGuardPaths.canonicalAllowingMissing(root.appendingPathComponent("nested/sub/x.txt").path)
        == realPath(root) + "/nested/sub/x.txt")
check("canonicalAllowingMissing rejects dotdot",
      FileGuardPaths.canonicalAllowingMissing(root.path + "/../x") == nil)

// MARK: - [3] Copy, then syscall deletes, then restore

print("[3] unlink stash / restore")
let notes = root.appendingPathComponent("notes.txt")
write("v1", notes)
let item1 = try! store.stash(guestPath: "/var/minis/shared/notes.txt", hostPath: notes.path,
                             operation: .unlink, now: Date(timeIntervalSince1970: 1000))
check("stash returns an item", item1 != nil)
check("kind is file", item1?.kind == FileGuardTrashKind.file.rawValue)
check("original still exists after stash (copy, not move)", fm.fileExists(atPath: notes.path))
check("original content untouched by stash", read(notes) == "v1")
check("manifest lists one item", store.list().count == 1)
check("guest path recorded", item1?.guestPath == "/var/minis/shared/notes.txt")
try! fm.removeItem(at: notes)                       // the guest unlink now runs
let restored1 = try! store.restore(id: item1!.id, allowedRoots: roots)
check("restored content is the pre-delete version", read(notes) == "v1")
check("restore returns the item", restored1.id == item1?.id)
check("list empty after restore", store.list().isEmpty)
check("payload dir removed after restore",
      !fm.fileExists(atPath: trashDir.appendingPathComponent("items/\(item1!.id)").path))
check("statistics zero", store.statistics().count == 0 && store.statistics().bytes == 0)

// MARK: - [4] Overwrite keeps the old contents

print("[4] overwrite stash")
let userFile = root.appendingPathComponent("user.md")
write("old contents", userFile)
let item2 = try! store.stash(guestPath: "/var/minis/shared/user.md", hostPath: userFile.path,
                             operation: .overwrite)
check("overwrite stash item", item2?.operation == FileGuardOperation.overwrite.rawValue)
write("new contents", userFile)                     // the allowed open(O_TRUNC) + write now runs
check("file now has new contents", read(userFile) == "new contents")
try! fm.removeItem(at: userFile)                    // simulate undoing / removing the new version
_ = try! store.restore(id: item2!.id, allowedRoots: roots)
check("restore brings back old contents", read(userFile) == "old contents")

// MARK: - [5] Restore never overwrites an existing destination

print("[5] restore refuses existing destination")
let keep = root.appendingPathComponent("keep.txt")
write("keep", keep)
let item3 = try! store.stash(guestPath: "/var/minis/shared/keep.txt", hostPath: keep.path,
                             operation: .unlink)
expectThrows("existing destination refused", .destinationExists) {
    _ = try store.restore(id: item3!.id, allowedRoots: roots)
}
check("original still intact", read(keep) == "keep")
check("item still listed after refused restore", store.list().contains(where: { $0.id == item3?.id }))
try! fm.removeItem(at: keep)
_ = try! store.restore(id: item3!.id, allowedRoots: roots)
check("restore succeeds once the destination is gone", read(keep) == "keep")

// MARK: - [6] Symlinks: saved as links; writes through links save the target

print("[6] symlinks")
let outsideTarget = base.appendingPathComponent("outside/target.txt")
write("target data", outsideTarget)
let link = root.appendingPathComponent("link")
try! fm.createSymbolicLink(atPath: link.path, withDestinationPath: outsideTarget.path)
let linkItem = try! store.stash(guestPath: "/var/minis/shared/link", hostPath: link.path,
                                operation: .unlink)
check("symlink kind", linkItem?.kind == FileGuardTrashKind.symlink.rawValue)
check("symlink target recorded", linkItem?.symlinkTarget == outsideTarget.path)
check("symlink not followed for unlink", linkItem?.followedSymlink == false)
try! fm.removeItem(at: link)
_ = try! store.restore(id: linkItem!.id, allowedRoots: roots)
var linkBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
let linkLen = readlink(link.path, &linkBuf, linkBuf.count - 1)
check("restore recreated the symlink", linkLen > 0 && String(cString: linkBuf) == outsideTarget.path)
check("target file untouched", read(outsideTarget) == "target data")

let dataFile = root.appendingPathComponent("data.txt")
write("safe bytes", dataFile)
let writeThrough = root.appendingPathComponent("write-through")
try! fm.createSymbolicLink(atPath: writeThrough.path, withDestinationPath: dataFile.path)
let writeItem = try! store.stash(guestPath: "/var/minis/shared/write-through",
                                 hostPath: writeThrough.path, operation: .overwrite)
check("write through symlink saves resolved target", writeItem?.hostPath == realPath(dataFile))
check("write through symlink flagged", writeItem?.followedSymlink == true)
check("write through symlink saves target bytes", writeItem?.kind == FileGuardTrashKind.file.rawValue)
write("clobbered", dataFile)
try! fm.removeItem(at: dataFile)
_ = try! store.restore(id: writeItem!.id, allowedRoots: roots)
check("restore of write-through puts old target bytes back", read(dataFile) == "safe bytes")
check("write-through link itself still there", fm.fileExists(atPath: writeThrough.path))

// MARK: - [7] Directories

print("[7] directories")
let emptyDir = root.appendingPathComponent("empty-dir")
try! fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
let dirItem = try! store.stash(guestPath: "/var/minis/shared/empty-dir", hostPath: emptyDir.path,
                               operation: .rmdir)
check("empty dir recorded as directory", dirItem?.kind == FileGuardTrashKind.directory.rawValue &&
      dirItem?.isDirectory == true)
try! fm.removeItem(at: emptyDir)
_ = try! store.restore(id: dirItem!.id, allowedRoots: roots)
var isDir: ObjCBool = false
check("restore recreates directory", fm.fileExists(atPath: emptyDir.path, isDirectory: &isDir) && isDir.boolValue)

let nonEmpty = root.appendingPathComponent("full-dir")
try! fm.createDirectory(at: nonEmpty, withIntermediateDirectories: true)
write("child", nonEmpty.appendingPathComponent("a.txt"))
let nonEmptyItem = try? store.stash(guestPath: "/var/minis/shared/full-dir", hostPath: nonEmpty.path,
                                    operation: .rmdir)
check("non-empty dir not recorded as ghost (rmdir will fail)", nonEmptyItem == nil)
let wrongUnlink = try? store.stash(guestPath: "/var/minis/shared/full-dir", hostPath: nonEmpty.path,
                                   operation: .unlink)
check("unlink on a directory not recorded (EISDIR)", wrongUnlink == nil)
let wrongRmdir = try? store.stash(guestPath: "/var/minis/shared/user.md", hostPath: userFile.path,
                                  operation: .rmdir)
check("rmdir on a regular file not recorded (ENOTDIR)", wrongRmdir == nil)
check("nothing ghosted by refused shapes", store.statistics().count == 0)

// MARK: - [8] Nested restore recreates removed parents

print("[8] nested restore")
let deep = root.appendingPathComponent("nested/sub/deep.txt")
write("deep data", deep)
let deepItem = try! store.stash(guestPath: "/var/minis/shared/nested/sub/deep.txt",
                                hostPath: deep.path, operation: .unlink)
try! fm.removeItem(at: root.appendingPathComponent("nested"))
_ = try! store.restore(id: deepItem!.id, allowedRoots: roots)
check("nested file restored", read(deep) == "deep data")

// MARK: - [9] Refusals: outside roots, dotdot, symlinked parent escape, bad id

print("[9] path traversal refusals")
func plantManifest(_ items: [FileGuardTrashItem]) {
    try! fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
    let data = try! JSONEncoder().encode(items)
    try! data.write(to: trashDir.appendingPathComponent("manifest.json"), options: .atomic)
}
let outsideEvil = base.appendingPathComponent("outside/evil.txt")
plantManifest([FileGuardTrashItem(id: "AAAA-BBBB", guestPath: "/var/minis/shared/x",
                                  hostPath: outsideEvil.path, deletedAt: 1, kind: "file",
                                  isDirectory: false, symlinkTarget: nil, followedSymlink: false,
                                  operation: 1)])
expectThrows("destination outside allowed roots refused", .destinationOutsideProtectedFolder) {
    _ = try store.restore(id: "AAAA-BBBB", allowedRoots: roots)
}
check("nothing created outside roots", !fm.fileExists(atPath: outsideEvil.path))

plantManifest([FileGuardTrashItem(id: "AAAA-CCCC", guestPath: "/var/minis/shared/x",
                                  hostPath: root.path + "/../outside/evil2.txt", deletedAt: 1, kind: "file",
                                  isDirectory: false, symlinkTarget: nil, followedSymlink: false,
                                  operation: 1)])
expectThrows("dotdot destination refused", .invalidPath) {
    _ = try store.restore(id: "AAAA-CCCC", allowedRoots: roots)
}

let trap = root.appendingPathComponent("trap")
try! fm.createSymbolicLink(atPath: trap.path, withDestinationPath: base.appendingPathComponent("outside").path)
plantManifest([FileGuardTrashItem(id: "AAAA-DDDD", guestPath: "/var/minis/shared/trap/evil3.txt",
                                  hostPath: trap.path + "/evil3.txt", deletedAt: 1, kind: "file",
                                  isDirectory: false, symlinkTarget: nil, followedSymlink: false,
                                  operation: 1)])
expectThrows("symlinked parent escaping root refused", .destinationOutsideProtectedFolder) {
    _ = try store.restore(id: "AAAA-DDDD", allowedRoots: roots)
}
check("nothing created through trapped parent",
      !fm.fileExists(atPath: base.appendingPathComponent("outside/evil3.txt").path))

expectThrows("unsafe id refused", .invalidPath) {
    _ = try store.restore(id: "../AAAA", allowedRoots: roots)
}
expectThrows("unknown id not found", .notFound) {
    _ = try store.restore(id: "AAAA-NONE", allowedRoots: roots)
}
try! fm.removeItem(at: trashDir.appendingPathComponent("manifest.json"))

// MARK: - [10] Corrupt manifest fails closed; empty()

print("[10] corrupt manifest / empty")
let corruptFile = root.appendingPathComponent("corrupt.txt")
write("precious", corruptFile)
try! fm.createDirectory(at: trashDir, withIntermediateDirectories: true)
try! "not json".data(using: .utf8)!.write(to: trashDir.appendingPathComponent("manifest.json"))
expectThrows("corrupt manifest makes stash fail (fail closed)", .ioFailure) {
    _ = try store.stash(guestPath: "/var/minis/shared/corrupt.txt", hostPath: corruptFile.path, operation: .unlink)
}
check("original kept", read(corruptFile) == "precious")
check("corrupt manifest shows no items (display only)", store.list().isEmpty)
try! fm.removeItem(at: trashDir.appendingPathComponent("manifest.json"))

let e1 = root.appendingPathComponent("e1.txt")
let e2 = root.appendingPathComponent("e2.txt")
write("11111", e1)
write("2222222222", e2)
_ = try! store.stash(guestPath: "/var/minis/shared/e1.txt", hostPath: e1.path, operation: .unlink)
_ = try! store.stash(guestPath: "/var/minis/shared/e2.txt", hostPath: e2.path, operation: .unlink)
let stats = store.statistics()
check("two items counted", stats.count == 2)
check("payload bytes counted", stats.bytes == 15)
let removed = try! store.empty()
check("empty removes both", removed == 2)
check("list empty after empty()", store.list().isEmpty)
let leftovers = (try? fm.contentsOfDirectory(atPath: trashDir.appendingPathComponent("items").path)) ?? []
check("items directory cleared", leftovers.isEmpty)
check("originals untouched by empty()", read(e1) == "11111" && read(e2) == "2222222222")

// MARK: - [11] FileGuardRefusal wording

print("[11] refusal wording")
let line = FileGuardRefusal.trashFailed.line(folder: "/var/minis/shared", kept: 1)
check("trash failure note names recovery copy", line.contains("NO RECOVERY COPY"))
check("trash failure note says original untouched", line.contains("kept the original untouched"))

try? fm.removeItem(at: base)

// MARK: - Result

print("")
if failures == 0 {
    print("PASS R194FileGuardTrashTests (\(checks) checks)")
    exit(0)
} else {
    print("FAIL R194FileGuardTrashTests (\(failures)/\(checks) failed)")
    exit(1)
}
