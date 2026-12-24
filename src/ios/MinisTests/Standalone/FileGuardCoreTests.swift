#!/usr/bin/env swift
// [FEAT-minis-fileguard] Tests for Agent/FileGuard/FileGuardCore.swift, the
// pure delete-guard decision table, compiled as shipped (Foundation only).
//
//   [1] FileGuardPaths: isInside / tidy / canonical / workspaceSession
//   [2] FileGuardClassifier.place: protected vs not, nested roots, both
//       spellings, the single workspace switch, external mounts
//   [3] FileGuardExclusions: git internals, build dirs, suffixes
//   [4] FileGuardTally.note: refusal wording says "the user's decision"
//   [5] FileGuardSettings: keys and documented defaults
//   [6] FileGuardShellPrecheck: the device/builtin shell text gate — fires on
//       literal rm/rmdir/mv-onto in a protected folder, ignores variables and
//       globs it cannot resolve, and never fires on unprotected folders.
//
// Run (the CI gate does this):
//   swiftc src/ios/Agent/FileGuard/FileGuardCore.swift \
//          src/ios/MinisTests/Standalone/FileGuardCoreTests.swift -o fg && ./fg
//
// This file is the `main.swift` of that compile; it has NO top-level `import`
// of UIKit or app state, so it exercises exactly the shipped table.

import Foundation

var failures = 0
var checks = 0
func check(_ label: String, _ ok: Bool) {
    checks += 1
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

// A deterministic resolver: pretend every directory exists and its real path is
// itself (with /private/tmp aliasing to /tmp to prove symlink handling).
func fakeResolve(_ p: String) -> String? {
    if p.hasPrefix("/private/") { return String(p.dropFirst("/private".count)) }
    return p
}

// MARK: - [1] Paths

print("[1] FileGuardPaths")
check("isInside equal", FileGuardPaths.isInside("/var/minis/shared", "/var/minis/shared"))
check("isInside child", FileGuardPaths.isInside("/var/minis/shared/a/b", "/var/minis/shared"))
check("isInside sibling not inside", !FileGuardPaths.isInside("/var/minis/sharedx", "/var/minis/shared"))
check("isInside prefix boundary", !FileGuardPaths.isInside("/var/minis/shar", "/var/minis/shared"))
check("tidy folds . and //", FileGuardPaths.tidy("/var//minis/./shared/") == "/var/minis/shared")
check("tidy keeps ..", FileGuardPaths.tidy("/a/../b") == "/a/../b")
check("canonical keeps last, resolves parent",
      FileGuardPaths.canonical("/var/minis/shared/x", resolve: fakeResolve) == "/var/minis/shared/x")
check("canonical resolves /private alias",
      FileGuardPaths.canonical("/private/var/minis/shared", resolve: fakeResolve) == "/var/minis/shared")
check("workspaceSession extracts sid",
      FileGuardPaths.workspaceSession("/var/minis/workspace/abc123/x.txt", sessionsBase: "/var/minis/workspace") == "abc123")
check("workspaceSession accepts host layout",
      FileGuardPaths.workspaceSession("/grp/MinisChat/minis/abc123/workspace/x.txt", sessionsBase: "/grp/MinisChat/minis") == "abc123")
check("workspaceSession rejects the base itself",
      FileGuardPaths.workspaceSession("/var/minis/workspace", sessionsBase: "/var/minis/workspace") == nil)
check("workspaceSession rejects another bucket",
      FileGuardPaths.workspaceSession("/var/minis/mounts/Obsidian/x", sessionsBase: "/var/minis/workspace") == nil)

// MARK: - [2] Classifier

print("[2] FileGuardClassifier.place")
let config = FileGuardConfiguration(
    roots: [
        FileGuardRoot(id: .shared, guestPath: "/var/minis/shared", isProtected: true),
        FileGuardRoot(id: .memory, guestPath: "/var/minis/memory", isProtected: true),
        FileGuardRoot(id: .skills, guestPath: "/var/minis/skills", isProtected: false),
        FileGuardRoot(id: .mcpServers, guestPath: "/var/minis/mcp-servers", isProtected: true),
        FileGuardRoot(id: .mount(id: "Obsidian"), guestPath: "/var/minis/mounts/Obsidian",
                      hostPath: "/Users/x/Obsidian", isProtected: true, displayName: "Obsidian"),
    ],
    workspaceProtected: false,
    workspaceGuestPath: "/var/minis/workspace")

func place(_ p: String) -> FileGuardPlacement {
    FileGuardClassifier.place(canonicalGuest: FileGuardPaths.canonical(p, resolve: fakeResolve),
                              written: p, config: config)
}

let sharedHit = place("/var/minis/shared/report.txt")
check("shared file protected", sharedHit.isProtected)
check("shared key is shared", sharedHit.keyRoot?.id == .shared)
check("shared relative path", sharedHit.relativePath == "report.txt")

check("skills not protected (off)", !place("/var/minis/skills/x.md").isProtected)
check("unrelated /var/minis/offloads not protected", !place("/var/minis/offloads/x").isProtected)
check("workspace not protected by default", !place("/var/minis/workspace/sess/a.txt").isProtected)

let mountHit = place("/var/minis/mounts/Obsidian/note.md")
check("external mount protected", mountHit.isProtected)
check("external mount key", mountHit.keyRoot?.id == .mount(id: "Obsidian"))
check("external mount relative", mountHit.relativePath == "note.md")

// A host-path spelling of the mount is caught too (both spellings tried).
let hostSpelling = FileGuardClassifier.place(canonicalGuest: nil, written: "/Users/x/Obsidian/note.md",
                                             config: config)
check("mount matched by host spelling", hostSpelling.isProtected)

// Workspace on -> protected, keyed per session.
var wsOn = config
wsOn.workspaceProtected = true
let wsHit = FileGuardClassifier.place(canonicalGuest: "/var/minis/workspace/sess1/f",
                                      written: "/var/minis/workspace/sess1/f", config: wsOn)
check("workspace protected when on", wsHit.isProtected)
check("workspace key carries session", wsHit.keyRoot?.id == .workspace(sessionId: "sess1"))

// MARK: - [3] Exclusions

print("[3] FileGuardExclusions")
check("git index is internal", FileGuardExclusions.isGitInternal(".git/index", .unlink))
check("git lock internal", FileGuardExclusions.isGitInternal(".git/refs/heads/main.lock", .unlink))
check("git replace internal", FileGuardExclusions.isGitInternal(".git/HEAD", .replace))
check("git work-tree file is NOT internal", !FileGuardExclusions.isGitInternal("src/main.swift", .unlink))
check("node_modules excluded in workspace", FileGuardExclusions.isExcluded("a/node_modules/pkg/x.js"))
check("plain file not excluded", !FileGuardExclusions.isExcluded("notes/todo.md"))
check("pyc suffix excluded", FileGuardExclusions.isExcluded("a/b.pyc"))
check("bare ~ not excluded (length guard)", !FileGuardExclusions.isExcluded("~"))

// MARK: - [4] Tally note

print("[4] FileGuardTally")
let tally = FileGuardTally()
tally.record(folder: "/var/minis/shared", refusal: .denied)
tally.record(folder: "/var/minis/shared", refusal: .denied)
let note = tally.note() ?? ""
check("note mentions REFUSED BY THE USER", note.contains("DELETION REFUSED BY THE USER"))
check("note says 2 items", note.contains("2 items were kept"))
check("note says NOT a permission error", note.contains("NOT a file-permission"))
check("note tells the model not to retry", note.contains("Do not retry"))

let emptyTally = FileGuardTally()
check("empty tally has no note", emptyTally.note() == nil)

// MARK: - [5] Settings

print("[5] FileGuardSettings")
check("shared default ON", FileGuardSettings.defaultOn(for: FileGuardSettings.sharedKey))
check("memory default ON", FileGuardSettings.defaultOn(for: FileGuardSettings.memoryKey))
check("skills default ON", FileGuardSettings.defaultOn(for: FileGuardSettings.skillsKey))
check("mcp default ON", FileGuardSettings.defaultOn(for: FileGuardSettings.mcpServersKey))
check("workspace default OFF", !FileGuardSettings.defaultOn(for: FileGuardSettings.workspaceKey))
check("mount key format", FileGuardSettings.mountKey("Obsidian") == "files.protect.mount.Obsidian")
check("category key count", FileGuardSettings.categoryKeys.count == 5)

// MARK: - [6] Shell pre-check (device / builtin route)

print("[6] FileGuardShellPrecheck")
let preConfig = FileGuardConfiguration(
    roots: [
        FileGuardRoot(id: .shared, guestPath: "/var/minis/shared", isProtected: true),
        FileGuardRoot(id: .skills, guestPath: "/var/minis/skills", isProtected: false),
        FileGuardRoot(id: .mount(id: "Obsidian"), guestPath: "/var/minis/mounts/Obsidian",
                      isProtected: true, displayName: "Obsidian"),
    ],
    workspaceProtected: false,
    workspaceGuestPath: "/var/minis/workspace")

func scan(_ cmd: String) -> FileGuardShellScan {
    FileGuardShellPrecheck.scan(command: cmd, config: preConfig)
}

check("rm in shared caught", !scan("rm /var/minis/shared/a.txt").isEmpty)
check("rm -rf in shared caught", !scan("rm -rf /var/minis/shared/dir").isEmpty)
check("rmdir caught", scan("rmdir /var/minis/shared/d").operation == .rmdir)
check("mv onto existing caught as replace", scan("mv /tmp/x /var/minis/shared/a.txt").operation == .replace)
check("rm in unprotected skills NOT caught", scan("rm /var/minis/skills/a.md").isEmpty)
check("rm outside /var/minis not caught", scan("rm /tmp/foo").isEmpty)
check("variable target not guessed", scan("rm $TARGET/x").isEmpty)
check("glob target not guessed", scan("rm /var/minis/shared/*.txt").isEmpty)
check("`;` separates commands", !scan("echo hi; rm /var/minis/shared/a").isEmpty)
check("quoted semicolon stays one word", scan("echo 'a;b'").isEmpty)
check("git internals exempt", scan("rm /var/minis/shared/.git/index").isEmpty)
check("relative path resolves against cwd", !scan("rm shared/a.txt").isEmpty)
check("echo not a delete", scan("echo rm /var/minis/shared/a").isEmpty)

// MARK: - Result

print("")
if failures == 0 {
    print("PASS FileGuardCoreTests (\(checks) checks)")
    exit(0)
} else {
    print("FAIL FileGuardCoreTests (\(failures)/\(checks) failed)")
    exit(1)
}
