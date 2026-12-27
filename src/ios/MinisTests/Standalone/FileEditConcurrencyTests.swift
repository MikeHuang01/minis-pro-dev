#!/usr/bin/env swift
// [R19.8 file-edit-concurrency] Regression for lost local updates.
//
// Reported on device: two file_edit calls on the same file, from different
// sessions/batches, both returned success but one modification was missing.
// The read-match-write was only coordinated for iCloud paths. This test
// compiles the shipping Foundation-only Agent/Chat/FileToolIO.swift (plus a
// behavioral harness) and checks the real gate with real files and tasks:
//
//   [1] canonical paths: dot segments, directory/file symlinks, relative and
//       dangling links, link/.. resolution, symlink loops
//   [2] two same-file edits both survive; concurrent appends with an edit
//       lose neither; all actual production work uses exclusive: true
//   [3] deterministic lost-update window: one task reads and pauses before
//       writing while a real file_edit tries the same file. The edit waits,
//       then reads the newly written bytes and keeps both changes
//   [4] different files with the same basename still run concurrently
//   [5] a gate waiter that times out never runs later; the file stays
//       untouched and a fresh edit succeeds after the holder releases
//   [6] task cancellation while waiting releases promptly without writing
//   [7] timeout/cancellation of work already in flight keeps the lease until
//       the worker really exits; late waiters never start; lease is reusable
//   [8] an already-cancelled token cannot commit edit/append
//   [9] an iCloud-marked path still edits under NSFileCoordinator inside gate
//   [10] source guards for the file tools, retained protections, cloud
//        coordination and absence of test hooks / timers retaining work
//
// This is executable behavior, not a source-only contract; [10] additionally
// pins the integration between the tools and FileToolIO.
//
// Run on macOS with Swift/Xcode: swift FileEditConcurrencyTests.swift
import Darwin
import Foundation

let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    if ok {
        print("  ✅ \(label)")
    } else {
        print("  ❌ \(label)" + (detail.isEmpty ? "" : " — \(detail)"))
        failures += 1
    }
}

func run(_ exe: String, _ args: [String], timeout: TimeInterval = 60) -> (Int32, String, Bool) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)", false) }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    var timedOut = false
    if p.isRunning {
        timedOut = true
        p.terminate()
        let grace = Date().addingTimeInterval(1)
        while p.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self), timedOut)
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fileedit-concurrency-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let main = tmp.appendingPathComponent("main.swift")
try! #"""
import Foundation

let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let fm = FileManager.default
var failures = 0

func report(_ key: String, _ ok: Bool, _ detail: String = "") {
    let clean = detail.replacingOccurrences(of: "\n", with: "⏎").replacingOccurrences(of: "\t", with: " ")
    print("CASE\t\(key)\t\(ok ? "PASS" : "FAIL")\t\(clean)")
    if !ok { failures += 1 }
}
func readText(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? "<unreadable>"
}
func writeText(_ text: String, to url: URL) {
    try! Data(text.utf8).write(to: url)
}
func elapsedSince(_ start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
}
func pause(_ nanoseconds: UInt64) async {
    try? await Task.sleep(nanoseconds: nanoseconds)
}

final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func set() { lock.lock(); done = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return done }
}

func outcomeLabel(_ outcome: FileToolIO.EditOutcome) -> String {
    switch outcome {
    case let .edited(replacements, bytes, _):
        return "edited:n=\(replacements):bytes=\(bytes)"
    case let .failed(message):
        return "failed:\(message)"
    }
}
func errorLabel(_ error: Error) -> String {
    if let io = error as? FileToolIO.IOError {
        switch io {
        case let .timedOut(operation, _, mayHaveWritten, _):
            return "timedOut:may=\(mayHaveWritten):\(operation)"
        case let .fileBusy(operation, _):
            return "fileBusy:\(operation)"
        case .downloadFailed:
            return "downloadFailed"
        }
    }
    if error is CancellationError { return "cancelled" }
    return "other:\(error)"
}

/// Production composition: the same exclusive run + editFile call the VM uses.
func exclusiveEdit(_ url: URL, old: String, new: String, timeout: TimeInterval = 8) async throws -> FileToolIO.EditOutcome {
    try await FileToolIO.run("Editing \(url.lastPathComponent)", timeout: timeout, writes: true,
                             exclusive: true, url: url) { cancellation in
        try FileToolIO.editFile(url, path: url.lastPathComponent, oldString: old, newString: new,
                                replaceAll: false, cancellation: cancellation)
    }
}
func exclusiveAppend(_ url: URL, _ text: String, timeout: TimeInterval = 8) async throws {
    try await FileToolIO.run("Writing \(url.lastPathComponent)", timeout: timeout, writes: true,
                             exclusive: true, url: url) { cancellation in
        try FileToolIO.writeData(Data(text.utf8), to: url, append: true, createDirs: false,
                                 cancellation: cancellation)
    }
}

// The harness blocks its main thread until completion. Do not inherit its actor.
let finished = DispatchSemaphore(value: 0)
Task.detached {
    // [1] canonical gate keys
    do {
        let dir = work.appendingPathComponent("canonical", isDirectory: true)
        let sub = dir.appendingPathComponent("sub", isDirectory: true)
        try! fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("target.txt")
        writeText("count = 0\n", to: target)
        let linkToSub = dir.appendingPathComponent("linkToSub")
        try! fm.createSymbolicLink(atPath: linkToSub.path, withDestinationPath: sub.path)
        let relTarget = dir.appendingPathComponent("relTarget")
        try! fm.createSymbolicLink(atPath: relTarget.path, withDestinationPath: "target.txt")
        let relDir = dir.appendingPathComponent("relDir")
        try! fm.createSymbolicLink(atPath: relDir.path, withDestinationPath: "sub")
        let expected = FileToolIO.canonicalAccessPath(forPath: target.path)
        let spellings = [
            dir.path + "/./target.txt",
            dir.path + "//sub/../target.txt",
            linkToSub.path + "/../target.txt",
            relDir.path + "/../target.txt",
            relTarget.path,
        ]
        let keys = spellings.map { FileToolIO.canonicalAccessPath(forPath: $0) }
        report("CANONICAL_ALIASES", keys.allSatisfy { $0 == expected },
               "expected=\(expected) aliases=\(keys)")

        let future = dir.appendingPathComponent("future.txt")
        let dangling = dir.appendingPathComponent("dangling")
        try! fm.createSymbolicLink(atPath: dangling.path, withDestinationPath: future.path)
        let danglingKey = FileToolIO.canonicalAccessPath(forPath: dangling.path)
        let futureKey = FileToolIO.canonicalAccessPath(forPath: future.path)
        report("CANONICAL_DANGLING", danglingKey == futureKey && !fm.fileExists(atPath: future.path),
               "dangling=\(danglingKey) future=\(futureKey)")

        let loopA = dir.appendingPathComponent("loopA")
        let loopB = dir.appendingPathComponent("loopB")
        try! fm.createSymbolicLink(atPath: loopA.path, withDestinationPath: loopB.path)
        try! fm.createSymbolicLink(atPath: loopB.path, withDestinationPath: loopA.path)
        let a1 = FileToolIO.canonicalAccessPath(forPath: loopA.path)
        let a2 = FileToolIO.canonicalAccessPath(forPath: loopA.path)
        let b1 = FileToolIO.canonicalAccessPath(forPath: loopB.path)
        report("CANONICAL_LOOP", !a1.isEmpty && a1 == a2 && !b1.isEmpty && b1 == FileToolIO.canonicalAccessPath(forPath: loopB.path),
               "a=\(a1) b=\(b1)")
    }

    // [2] actual concurrent edits and appends through production operations
    do {
        var editedOK = true
        var finalOK = true
        var detail = ""
        for round in 0..<12 {
            let url = work.appendingPathComponent("concurrent-edits-\(round).txt")
            writeText("alpha = 1\nbeta = 1\n", to: url)
            let a = Task { try await exclusiveEdit(url, old: "alpha = 1", new: "alpha = 2") }
            let b = Task { try await exclusiveEdit(url, old: "beta = 1", new: "beta = 2") }
            let ra = await a.result
            let rb = await b.result
            guard case let .success(ea) = ra, case let .success(eb) = rb else {
                editedOK = false; finalOK = false; detail = "round \(round): a=\(ra) b=\(rb)"; break
            }
            let la = outcomeLabel(ea)
            let lb = outcomeLabel(eb)
            if !la.hasPrefix("edited:n=1") || !lb.hasPrefix("edited:n=1") {
                editedOK = false; detail = "round \(round): a=\(la) b=\(lb)"
            }
            let text = readText(url)
            if text != "alpha = 2\nbeta = 2\n" {
                finalOK = false; detail = "round \(round): \(text)"
            }
            if !editedOK || !finalOK { break }
        }
        report("SAME_FILE_EDITS", editedOK && finalOK, detail.isEmpty ? "12 rounds, both edits retained" : detail)
    }
    do {
        var allOK = true
        var detail = ""
        for round in 0..<8 {
            let url = work.appendingPathComponent("mixed-\(round).txt")
            writeText("header\nvalue = old\n", to: url)
            let edit = Task { try await exclusiveEdit(url, old: "value = old", new: "value = new") }
            let appends = (0..<4).map { index in
                Task { try await exclusiveAppend(url, "tail-\(index)\n") }
            }
            let er = await edit.result
            var editOK = false
            if case let .success(outcome) = er, outcomeLabel(outcome).hasPrefix("edited:n=1") { editOK = true }
            var appendOK = true
            for task in appends {
                let taskResult = await task.result
                switch taskResult {
                case .success: break
                case .failure: appendOK = false
                }
            }
            let text = readText(url)
            let lines = text.split(separator: "\n").map(String.init)
            let expected: Set<String> = ["header", "value = new", "tail-0", "tail-1", "tail-2", "tail-3"]
            if !editOK || !appendOK || lines.count != 6 || Set(lines) != expected {
                allOK = false; detail = "round \(round): editOK=\(editOK) appendOK=\(appendOK) text=\(text)"; break
            }
        }
        report("EDIT_AND_APPENDS", allOK, detail.isEmpty ? "8 rounds, edit and four appends all retained" : detail)
    }

    // [3] deterministic read → pause → write window against a real file_edit
    do {
        let url = work.appendingPathComponent("handoff.txt")
        writeText("left = old\nright = old\n", to: url)
        let readDone = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let secondLaunched = DispatchSemaphore(value: 0)
        let secondEnteredWork = DispatchSemaphore(value: 0)
        let first = Task { () -> String in
            do {
                return try await FileToolIO.run("RMW left", timeout: 8, writes: true, exclusive: true, url: url) { cancellation -> String in
                    var text = String(decoding: try FileToolIO.readData(url, cancellation: cancellation), as: UTF8.self)
                    readDone.signal()
                    _ = release.wait(timeout: .now() + 6)
                    text = text.replacingOccurrences(of: "left = old", with: "left = new")
                    try FileToolIO.writeData(Data(text.utf8), to: url, append: false, createDirs: false, cancellation: cancellation)
                    return "first-done"
                }
            } catch { return "first-error:\(errorLabel(error))" }
        }
        if readDone.wait(timeout: .now() + 2) != .success {
            release.signal()
            report("HANDOFF_WAITS_FOR_RMW", false, "first worker did not start")
            report("HANDOFF_BOTH_SURVIVE", false, "first worker did not start")
            _ = await first.value
        } else {
            let second = Task { () -> String in
                secondLaunched.signal()
                do {
                    return try await FileToolIO.run("Edit right", timeout: 8, writes: true,
                                                    exclusive: true, url: url) { cancellation -> String in
                        secondEnteredWork.signal()
                        return outcomeLabel(try FileToolIO.editFile(url, path: url.lastPathComponent,
                                                                   oldString: "right = old", newString: "right = new",
                                                                   replaceAll: false, cancellation: cancellation))
                    }
                }
                catch { return "error:\(errorLabel(error))" }
            }
            let launched = secondLaunched.wait(timeout: .now() + 3) == .success
            // With no same-file gate the second worker enters immediately and
            // edits the first worker's not-yet-written snapshot. With the gate
            // it cannot enter its work closure while the first one is held.
            let enteredEarly = launched && secondEnteredWork.wait(timeout: .now() + 0.35) == .success
            release.signal()
            let f = await first.value
            let s = await second.value
            let enteredAfterRelease = !enteredEarly && secondEnteredWork.wait(timeout: .now() + 3) == .success
            let text = readText(url)
            report("HANDOFF_WAITS_FOR_RMW", launched && !enteredEarly && enteredAfterRelease,
                   "launched=\(launched) enteredEarly=\(enteredEarly) enteredAfterRelease=\(enteredAfterRelease)")
            report("HANDOFF_BOTH_SURVIVE", f == "first-done" && s.hasPrefix("edited:n=1")
                   && text == "left = new\nright = new\n", "first=\(f) second=\(s) final=\(text)")
        }
    }

    // [4] same basename in different directories must not share a gate
    do {
        let one = work.appendingPathComponent("parallel-one", isDirectory: true)
        let two = work.appendingPathComponent("parallel-two", isDirectory: true)
        try! fm.createDirectory(at: one, withIntermediateDirectories: true)
        try! fm.createDirectory(at: two, withIntermediateDirectories: true)
        let a = one.appendingPathComponent("same.txt")
        let b = two.appendingPathComponent("same.txt")
        writeText("value = a0\n", to: a)
        writeText("value = b0\n", to: b)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holderFinished = CompletionFlag()
        let holder = Task { () -> String in
            defer { holderFinished.set() }
            do {
                return try await FileToolIO.run("Hold A", timeout: 8, exclusive: true, url: a) { _ -> String in
                    held.signal()
                    _ = release.wait(timeout: .now() + 6)
                    return "held-done"
                }
            } catch { return "held-error:\(errorLabel(error))" }
        }
        if held.wait(timeout: .now() + 2) != .success {
            release.signal()
            _ = await holder.value
            report("OTHER_FILE_PARALLEL", false, "holder did not start")
            report("OTHER_FILE_CONTENT", false, "holder did not start")
        } else {
            let start = DispatchTime.now().uptimeNanoseconds
            let other = Task { () -> String in
                do { return outcomeLabel(try await exclusiveEdit(b, old: "b0", new: "b1", timeout: 2.5)) }
                catch { return "error:\(errorLabel(error))" }
            }
            let result = await other.value
            let seconds = elapsedSince(start)
            let stillHeld = !holderFinished.isSet
            release.signal()
            let h = await holder.value
            report("OTHER_FILE_PARALLEL", result.hasPrefix("edited:n=1") && stillHeld && h == "held-done",
                   "result=\(result) secs=\(String(format: "%.3f", seconds)) stillHeld=\(stillHeld) holder=\(h)")
            report("OTHER_FILE_CONTENT", readText(a) == "value = a0\n" && readText(b) == "value = b1\n",
                   "a=\(readText(a)) b=\(readText(b))")
        }
    }

    // [5] canonical alias of a held file shares the same gate
    do {
        let dir = work.appendingPathComponent("canonical", isDirectory: true)
        let target = dir.appendingPathComponent("target.txt")
        let alias = dir.appendingPathComponent("relTarget")
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Task { () -> String in
            do {
                return try await FileToolIO.run("Hold canonical", timeout: 8, exclusive: true, url: target) { _ -> String in
                    held.signal()
                    _ = release.wait(timeout: .now() + 6)
                    return "released"
                }
            } catch { return "error:\(errorLabel(error))" }
        }
        if held.wait(timeout: .now() + 2) != .success {
            release.signal(); _ = await holder.value
            report("ALIAS_SAME_GATE", false, "holder did not start")
        } else {
            var label = "none"
            do {
                let outcome = try await exclusiveEdit(alias, old: "count = 0", new: "count = 1", timeout: 0.45)
                label = "ran:\(outcomeLabel(outcome))"
            } catch { label = errorLabel(error) }
            let heldText = readText(target)
            release.signal()
            let h = await holder.value
            var next = "none"
            do { next = outcomeLabel(try await exclusiveEdit(alias, old: "count = 0", new: "count = 1", timeout: 2)) }
            catch { next = "error:\(errorLabel(error))" }
            let final = readText(target)
            report("ALIAS_SAME_GATE", label.hasPrefix("fileBusy:") && heldText == "count = 0\n" && h == "released"
                   && next.hasPrefix("edited:n=1") && final == "count = 1\n",
                   "aliasWhileHeld=\(label) heldText=\(heldText) next=\(next) final=\(final)")
        }
    }

    // [6] waiter timeout: no dispatch, no write later, no leaked lease
    do {
        let url = work.appendingPathComponent("timeout-waiter.txt")
        writeText("value = original\n", to: url)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Task { () -> String in
            do {
                return try await FileToolIO.run("Hold target", timeout: 8, exclusive: true, url: url) { _ -> String in
                    held.signal()
                    _ = release.wait(timeout: .now() + 6)
                    return "released"
                }
            } catch { return "error:\(errorLabel(error))" }
        }
        if held.wait(timeout: .now() + 2) != .success {
            release.signal(); _ = await holder.value
            report("WAITER_TIMEOUT", false, "holder did not start")
            report("WAITER_TIMEOUT_NOT_STARTED", false, "holder did not start")
            report("WAITER_TIMEOUT_RECOVERS", false, "holder did not start")
        } else {
            let start = DispatchTime.now().uptimeNanoseconds
            var label = "none"
            var seconds = 0.0
            do {
                let outcome = try await exclusiveEdit(url, old: "original", new: "changed-by-timeout", timeout: 0.45)
                label = "edited:\(outcomeLabel(outcome))"
            } catch {
                label = errorLabel(error)
                seconds = elapsedSince(start)
            }
            await pause(180_000_000)
            let whileHeld = readText(url)
            release.signal()
            let h = await holder.value
            let afterRelease = readText(url)
            var next = "none"
            do { next = outcomeLabel(try await exclusiveEdit(url, old: "original", new: "after-release", timeout: 2)) }
            catch { next = "error:\(errorLabel(error))" }
            let final = readText(url)
            report("WAITER_TIMEOUT", label.hasPrefix("fileBusy:") && seconds >= 0.30 && seconds < 2.0,
                   "label=\(label) secs=\(String(format: "%.3f", seconds))")
            report("WAITER_TIMEOUT_NOT_STARTED", whileHeld == "value = original\n", "whileHeld=\(whileHeld)")
            report("WAITER_TIMEOUT_RECOVERS", h == "released" && afterRelease == "value = original\n"
                   && next.hasPrefix("edited:n=1") && final == "value = after-release\n",
                   "holder=\(h) afterRelease=\(afterRelease) next=\(next) final=\(final)")
        }
    }

    // [7] task cancellation while waiting on the gate
    do {
        let url = work.appendingPathComponent("cancel-waiter.txt")
        writeText("state = original\n", to: url)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Task { () -> String in
            do {
                return try await FileToolIO.run("Hold target", timeout: 8, exclusive: true, url: url) { _ -> String in
                    held.signal()
                    _ = release.wait(timeout: .now() + 6)
                    return "released"
                }
            } catch { return "error:\(errorLabel(error))" }
        }
        if held.wait(timeout: .now() + 2) != .success {
            release.signal(); _ = await holder.value
            report("WAITER_CANCEL", false, "holder did not start")
            report("WAITER_CANCEL_NO_WRITE", false, "holder did not start")
        } else {
            let done = CompletionFlag()
            let waiterLaunched = DispatchSemaphore(value: 0)
            let waiter = Task { () -> String in
                defer { done.set() }
                waiterLaunched.signal()
                do { return outcomeLabel(try await exclusiveEdit(url, old: "original", new: "cancelled-write", timeout: 5)) }
                catch is CancellationError { return "cancelled" }
                catch { return "error:\(errorLabel(error))" }
            }
            _ = waiterLaunched.wait(timeout: .now() + 2)
            await pause(180_000_000)
            let blocked = !done.isSet
            let start = DispatchTime.now().uptimeNanoseconds
            waiter.cancel()
            let result = await waiter.value
            let seconds = elapsedSince(start)
            await pause(160_000_000)
            let whileHeld = readText(url)
            release.signal()
            _ = await holder.value
            let afterRelease = readText(url)
            let append = Task { () -> String in
                do { try await exclusiveAppend(url, "after-cancel\n", timeout: 2); return "ok" }
                catch { return "error:\(errorLabel(error))" }
            }
            let appendResult = await append.value
            let final = readText(url)
            report("WAITER_CANCEL", blocked && result == "cancelled" && seconds < 1.5,
                   "blocked=\(blocked) result=\(result) secs=\(String(format: "%.3f", seconds))")
            report("WAITER_CANCEL_NO_WRITE", whileHeld == "state = original\n" && afterRelease == "state = original\n"
                   && appendResult == "ok" && final == "state = original\nafter-cancel\n",
                   "whileHeld=\(whileHeld) afterRelease=\(afterRelease) append=\(appendResult) final=\(final)")
        }
    }

    // [8] already-cancelled token cannot commit an edit or an append
    do {
        let editURL = work.appendingPathComponent("pre-cancel-edit.txt")
        writeText("flag = 0\n", to: editURL)
        let token = FileToolIO.Cancellation()
        token.cancel()
        var editThrew = false
        do {
            _ = try FileToolIO.editFile(editURL, path: "pre-cancel-edit.txt", oldString: "flag = 0", newString: "flag = 1",
                                        replaceAll: false, cancellation: token)
        } catch is CancellationError { editThrew = true } catch {}
        report("PRE_CANCELLED_EDIT", editThrew && readText(editURL) == "flag = 0\n", "threw=\(editThrew) text=\(readText(editURL))")

        let appendURL = work.appendingPathComponent("pre-cancel-write.txt")
        writeText("line0\n", to: appendURL)
        let writeToken = FileToolIO.Cancellation()
        writeToken.cancel()
        var writeThrew = false
        do {
            try FileToolIO.writeData(Data("line1\n".utf8), to: appendURL, append: true, createDirs: false, cancellation: writeToken)
        } catch is CancellationError { writeThrew = true } catch {}
        report("PRE_CANCELLED_APPEND", writeThrew && readText(appendURL) == "line0\n", "threw=\(writeThrew) text=\(readText(appendURL))")
    }

    // [9] an in-flight timeout returns to the caller, but keeps the file until
    // the worker really exits. This worker deliberately ignores cancellation
    // (like a kernel read/write already in progress) and writes on release.
    do {
        let url = work.appendingPathComponent("inflight-timeout.txt")
        writeText("x = original\n", to: url)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Task { () -> String in
            do {
                _ = try await FileToolIO.run("In-flight I/O", timeout: 0.60, writes: true, exclusive: true, url: url) { _ -> String in
                    started.signal()
                    _ = release.wait(timeout: .now() + 6)
                    try Data("x = eventually\n".utf8).write(to: url)
                    return "worker-finished"
                }
                return "unexpected-return"
            } catch let error as FileToolIO.IOError { return errorLabel(error) }
            catch { return errorLabel(error) }
        }
        if started.wait(timeout: .now() + 2) != .success {
            release.signal()
            report("INFLIGHT_TIMEOUT_REPORTS", false, "worker did not start")
            report("INFLIGHT_LEASE_HELD", false, "worker did not start")
            report("INFLIGHT_LATE_WAITER_NEVER_STARTS", false, "worker did not start")
        } else {
            let first = await holder.value
            let second = Task { () -> String in
                do { try await exclusiveAppend(url, "LATE-SECOND\n", timeout: 0.45); return "appended" }
                catch { return errorLabel(error) }
            }
            let secondResult = await second.value
            let during = readText(url)
            report("INFLIGHT_TIMEOUT_REPORTS", first.hasPrefix("timedOut:may=true:"), first)
            report("INFLIGHT_LEASE_HELD", secondResult.hasPrefix("fileBusy:") && during == "x = original\n",
                   "second=\(secondResult) during=\(during)")
            release.signal()
            for _ in 0..<80 {
                if readText(url) == "x = eventually\n" { break }
                await pause(25_000_000)
            }
            var third = "none"
            do { try await exclusiveAppend(url, "after-worker\n", timeout: 2); third = "ok" }
            catch { third = errorLabel(error) }
            let final = readText(url)
            report("INFLIGHT_LATE_WAITER_NEVER_STARTS", third == "ok" && final == "x = eventually\nafter-worker\n"
                   && !final.contains("LATE-SECOND"), "third=\(third) final=\(final)")
        }
    }

    // [10] task cancellation during active work: caller returns CancellationError
    // promptly; the worker still owns the lease until it exits.
    do {
        let url = work.appendingPathComponent("inflight-cancel.txt")
        writeText("data = original\n", to: url)
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let holder = Task { () -> String in
            do {
                _ = try await FileToolIO.run("In-flight cancel", timeout: 8, writes: true, exclusive: true, url: url) { _ -> String in
                    started.signal()
                    _ = release.wait(timeout: .now() + 6)
                    try Data("data = worker\n".utf8).write(to: url)
                    return "worker-finished"
                }
                return "unexpected-return"
            } catch is CancellationError { return "cancelled" }
            catch { return "error:\(errorLabel(error))" }
        }
        if started.wait(timeout: .now() + 2) != .success {
            release.signal()
            report("INFLIGHT_CANCEL_PROMPT", false, "worker did not start")
            report("INFLIGHT_CANCEL_LEASE_HELD", false, "worker did not start")
            report("INFLIGHT_CANCEL_LATE_WAITER_NEVER_STARTS", false, "worker did not start")
        } else {
            let start = DispatchTime.now().uptimeNanoseconds
            holder.cancel()
            let first = await holder.value
            let seconds = elapsedSince(start)
            let second = Task { () -> String in
                do { try await exclusiveAppend(url, "CANCELLED-SECOND\n", timeout: 0.45); return "appended" }
                catch { return errorLabel(error) }
            }
            let secondResult = await second.value
            let during = readText(url)
            report("INFLIGHT_CANCEL_PROMPT", first == "cancelled" && seconds < 1.5,
                   "first=\(first) secs=\(String(format: "%.3f", seconds))")
            report("INFLIGHT_CANCEL_LEASE_HELD", secondResult.hasPrefix("fileBusy:") && during == "data = original\n",
                   "second=\(secondResult) during=\(during)")
            release.signal()
            for _ in 0..<80 {
                if readText(url) == "data = worker\n" { break }
                await pause(25_000_000)
            }
            var third = "none"
            do { try await exclusiveAppend(url, "after-cancel-worker\n", timeout: 2); third = "ok" }
            catch { third = errorLabel(error) }
            let final = readText(url)
            report("INFLIGHT_CANCEL_LATE_WAITER_NEVER_STARTS", third == "ok" && final == "data = worker\nafter-cancel-worker\n"
                   && !final.contains("CANCELLED-SECOND"), "third=\(third) final=\(final)")
        }
    }

    // [11] iCloud-marked target still takes the NSFileCoordinator path inside
    // the new exclusive gate.
    do {
        let cloudDir = work.appendingPathComponent("Library/Mobile Documents/iCloud~test/Documents", isDirectory: true)
        do {
            try fm.createDirectory(at: cloudDir, withIntermediateDirectories: true)
            let cloudFile = cloudDir.appendingPathComponent("Mobile.conf")
            writeText("[General]\nloglevel = notify\n", to: cloudFile)
            let outcome = try await exclusiveEdit(cloudFile, old: "loglevel = notify", new: "loglevel = verbose", timeout: 3)
            report("CLOUD_EXCLUSIVE_EDIT", outcomeLabel(outcome).hasPrefix("edited:n=1") && readText(cloudFile).contains("loglevel = verbose"),
                   outcomeLabel(outcome))
        } catch { report("CLOUD_EXCLUSIVE_EDIT", false, "\(error)") }
    }

    let busy = FileToolIO.IOError.fileBusy(operation: "Editing /x", seconds: 1).description
    report("BUSY_MESSAGE", busy.contains("did not start") && busy.contains("nothing was changed"), busy)
    finished.signal()
}
finished.wait()
exit(failures == 0 ? 0 : 1)
"""#.write(to: main, atomically: true, encoding: .utf8)

let bin = tmp.appendingPathComponent("t").path
let ioPath = ios.appendingPathComponent("Agent/Chat/FileToolIO.swift").path
let (compileStatus, compileOutput, compileTimedOut) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", "-o", bin, ioPath, main.path])
guard compileStatus == 0, !compileTimedOut else {
    print("❌ compile failed (status \(compileStatus), timedOut \(compileTimedOut)):\n\(compileOutput)")
    exit(1)
}

let work = tmp.appendingPathComponent("work", isDirectory: true)
try! FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
let (runStatus, output, runTimedOut) = run(bin, [work.path], timeout: 45)

var cases: [String: (passed: Bool, detail: String)] = [:]
for line in output.split(separator: "\n") {
    let parts = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false)
    if parts.count == 4, String(parts[0]) == "CASE" {
        cases[String(parts[1])] = (String(parts[2]) == "PASS", String(parts[3]))
    }
}

if runTimedOut { print("❌ harness timed out\n\(output)") }
func expect(_ key: String) {
    if let c = cases[key] {
        check("\(key) — \(c.detail)", c.passed)
    } else {
        check("\(key) — harness produced no result", false)
    }
}

print("▶️  1. canonical paths")
for key in ["CANONICAL_ALIASES", "CANONICAL_DANGLING", "CANONICAL_LOOP"] { expect(key) }

print("▶️  2. concurrent same-file operations retain every successful edit/append")
for key in ["SAME_FILE_EDITS", "EDIT_AND_APPENDS", "HANDOFF_WAITS_FOR_RMW", "HANDOFF_BOTH_SURVIVE"] { expect(key) }

print("▶️  3. different files and canonical aliases")
for key in ["OTHER_FILE_PARALLEL", "OTHER_FILE_CONTENT", "ALIAS_SAME_GATE"] { expect(key) }

print("▶️  4. timeout/cancellation while waiting never dispatches the waiter")
for key in ["WAITER_TIMEOUT", "WAITER_TIMEOUT_NOT_STARTED", "WAITER_TIMEOUT_RECOVERS", "WAITER_CANCEL", "WAITER_CANCEL_NO_WRITE"] { expect(key) }

print("▶️  5. cancellation token and in-flight timeout/cancel retain the worker lease")
for key in ["PRE_CANCELLED_EDIT", "PRE_CANCELLED_APPEND",
            "INFLIGHT_TIMEOUT_REPORTS", "INFLIGHT_LEASE_HELD", "INFLIGHT_LATE_WAITER_NEVER_STARTS",
            "INFLIGHT_CANCEL_PROMPT", "INFLIGHT_CANCEL_LEASE_HELD", "INFLIGHT_CANCEL_LATE_WAITER_NEVER_STARTS"] { expect(key) }

print("▶️  6. cloud coordination and busy error message")
for key in ["CLOUD_EXCLUSIVE_EDIT", "BUSY_MESSAGE"] { expect(key) }

if runStatus != 0 { print("❌ harness exited \(runStatus):\n\(output)") }

print("▶️  7. integration and retained-protection source guards")
let io = (try? String(contentsOf: ios.appendingPathComponent("Agent/Chat/FileToolIO.swift"), encoding: .utf8)) ?? ""
let tools = (try? String(contentsOf: ios.appendingPathComponent("Agent/Chat/AIChatViewModel+FileTools.swift"), encoding: .utf8)) ?? ""

check("only one run watchdog timer exists", io.components(separatedBy: "DispatchSource.makeTimerSource").count - 1 == 1)
check("no detached asyncAfter timeout closures remain", !io.contains("asyncAfter"))
check("watchdog holds itself weakly and clears/cancels on every exit",
      io.contains("source.setEventHandler { [weak self] in self?.abort(.timedOut) }")
        && io.contains("func finish()") && io.contains("source?.cancel()"))
check("worker owns lease release (not the timed-out caller)",
      io.contains("defer { if let lease { gate.release(lease) } }"))
check("waiters are removed by identity and leases by owner token",
      io.contains("list.removeAll { $0 === waiter }") && io.contains("guard active[lease.key] == lease.owner else"))
check("production has no concurrency test hooks",
      !io.contains("exclusiveAccessStateForTesting") && !io.contains("beforeWrite") && !io.contains("setCancelHandler"))
check("cloud read/write/edit coordination is retained",
      io.contains("coordinator.coordinate(readingItemAt: url, options: [], writingItemAt: url, options: .forMerging")
        && io.contains("coordinator.coordinate(writingItemAt: url, options: .forMerging, error: &coordError)")
        && io.components(separatedBy: "try requestDownload(url)\n").count - 1 == 3)

let writeMarker = "func executeFileWrite(from json:"
let editMarker = "func executeFileEdit(from json:"
let policyMarker = "// MARK: - [T-device-shell] Device filesystem policy"
if let writeStart = tools.range(of: writeMarker)?.lowerBound,
   let editStart = tools.range(of: editMarker)?.lowerBound, editStart > writeStart,
   let policyStart = tools.range(of: policyMarker)?.lowerBound, policyStart > editStart {
    let writeCode = String(tools[writeStart..<editStart])
    let editCode = String(tools[editStart..<policyStart])
    check("file_read, file_write, file_edit and preflight all enter the exclusive gate",
          tools.components(separatedBy: "exclusive: true, url: hostURL)").count - 1 == 4
            && tools.contains("FileToolIO.run(\"Reading \\(path)\", exclusive: true, url: hostURL)")
            && tools.contains("FileToolIO.run(\"Checking \\(path)\", exclusive: true, url: hostURL)"))
    check("write backup/checkpoint run in the same exclusive worker as the write",
          writeCode.contains("FileToolIO.run(\"Writing \\(path)\", writes: true, exclusive: true, url: hostURL)")
            && writeCode.contains("TurnCheckpointStore.capture(hostURL, sessionId: checkpointSid)")
            && writeCode.contains("SystemWriteBackup.backupBeforeWrite(hostURL, tool: \"file_write\")")
            && !tools.contains("FileToolIO.run(\"Backing up"))
    if let capture = writeCode.range(of: "TurnCheckpointStore.capture")?.lowerBound,
       let backup = writeCode.range(of: "SystemWriteBackup.backupBeforeWrite")?.lowerBound,
       let write = writeCode.range(of: "FileToolIO.writeData(contentData")?.lowerBound {
        check("write order: checkpoint → backup → write", capture < backup && backup < write)
    } else { check("write order: checkpoint → backup → write", false) }
    check("edit backup/checkpoint run in the same exclusive worker as the edit",
          editCode.contains("FileToolIO.run(\"Editing \\(path)\", writes: true, exclusive: true, url: hostURL)")
            && editCode.contains("TurnCheckpointStore.capture(hostURL, sessionId: editCheckpointSid)")
            && editCode.contains("SystemWriteBackup.backupBeforeWrite(hostURL, tool: \"file_edit\")"))
    if let capture = editCode.range(of: "TurnCheckpointStore.capture")?.lowerBound,
       let backup = editCode.range(of: "SystemWriteBackup.backupBeforeWrite")?.lowerBound,
       let edit = editCode.range(of: "FileToolIO.editFile(hostURL")?.lowerBound {
        check("edit order: checkpoint → backup → actual re-read/edit", capture < backup && backup < edit)
    } else { check("edit order: checkpoint → backup → actual re-read/edit", false) }
    check("existing write/edit gates remain before the exclusive I/O",
          writeCode.contains("offloadPlaceholderRefusal") && writeCode.contains("DeviceFilePolicy.writeDenialMessage")
            && writeCode.contains("isLinuxPathUnderReadOnlyMount") && writeCode.contains("isUnderReadOnlyMount")
            && writeCode.contains("guardHostToolWrite") && writeCode.contains("WorkspaceHooks.postEditNote")
            && writeCode.contains("ensureFakefsMetadata")
            && editCode.contains("offloadPlaceholderRefusal") && editCode.contains("DeviceFilePolicy.writeDenialMessage")
            && editCode.contains("isLinuxPathUnderReadOnlyMount") && editCode.contains("isUnderReadOnlyMount")
            && editCode.contains("guardHostToolWrite") && editCode.contains("preflightEdit")
            && editCode.contains("WorkspaceHooks.postEditNote") && editCode.contains("ensureFakefsMetadata"))
    if let preflight = editCode.range(of: "FileToolIO.preflightEdit")?.lowerBound,
       let guardWrite = editCode.range(of: "guardHostToolWrite")?.lowerBound,
       let backup = editCode.range(of: "SystemWriteBackup.backupBeforeWrite")?.lowerBound {
        check("edit protections ordered: match preflight → confirmation/recovery → backup → edit",
              preflight < guardWrite && guardWrite < backup)
    } else { check("edit protections ordered: match preflight → confirmation/recovery → backup → edit", false) }
} else {
    check("file tool executor sections found", false)
}

print("")
print(failures == 0 && runStatus == 0 && !runTimedOut && !compileTimedOut
      ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S), harness exit \(runStatus)\n\(output)")
exit(failures == 0 && runStatus == 0 && !runTimedOut && !compileTimedOut ? 0 : 1)
