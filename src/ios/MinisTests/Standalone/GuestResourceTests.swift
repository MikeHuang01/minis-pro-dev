#!/usr/bin/env swift
// [T-ish-guest-task-breakdown] Guest resource counts must separate active
// processes, unreaped zombies, and other occupied pid slots without changing
// gp's historical meaning or taking another lock.
//
//   [1] Compile the marked counting helper from the shipping ISHKernel.m into
//       a C harness. Drive an in-memory pid table through empty, live leader,
//       non-leader thread, zombie leader, exiting leader, cleared group, and
//       pid-range boundaries. Check every bucket and the legacy total.
//   [2] Source guards for the legacy/new ObjC methods and ResourceSampler's
//       single breakdown call. These guards do not claim to run the full iOS
//       kernel or validate device memory/power measurements.
//
// Run: swift GuestResourceTests.swift   (needs clang)
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}
func between(_ text: String, _ start: String, _ end: String) -> String? {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return nil }
    return String(text[a.lowerBound..<b.upperBound])
}
func method(_ text: String, _ signature: String) -> String? {
    guard let start = text.range(of: signature)?.lowerBound else { return nil }
    var depth = 0
    var opened = false
    for index in text[start...].indices {
        let ch = text[index]
        if ch == "{" {
            depth += 1
            opened = true
        } else if ch == "}" {
            depth -= 1
            if opened && depth == 0 { return String(text[start...index]) }
        }
    }
    return nil
}
func run(_ executable: String, _ arguments: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

let kernel = source("iSH/ISHKernel.m")
let header = source("iSH/ISHKernel.h")
let sampler = source("Diagnostics/ResourceSampler.swift")
check("shipping sources are readable", !kernel.isEmpty && !header.isEmpty && !sampler.isEmpty)

guard let countBlock = between(kernel, "// BEGIN ish-guest-task-counts\n",
                               "// END ish-guest-task-counts") else {
    print("❌ ish-guest-task-counts block not found")
    exit(1)
}

print("1. Compile and exercise the shipping bucket helper")
let program = #"""
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#define MAX_PID 8

struct tgroup;
struct task {
    bool zombie;
    bool exiting;
    struct tgroup *group;
};
struct tgroup { struct task *leader; };
struct pid { struct task *task; };
static struct pid table[MAX_PID + 1];
static const struct pid *pid_get(int id) {
    return id >= 0 && id <= MAX_PID ? &table[id] : NULL;
}

\#(countBlock)

static int failed;
static void expect(const char *label, int got, int want) {
    if (got == want) {
        printf("  ok %s=%d\n", label, got);
    } else {
        printf("  FAIL %s got=%d want=%d\n", label, got, want);
        failed++;
    }
}
static void expect_counts(const char *name, const struct ish_guest_task_counts *c,
                          int active, int zombies, int others, int gp) {
    printf("%s\n", name);
    expect("active", c->active, active);
    expect("zombies", c->zombies, zombies);
    expect("others", c->others, others);
    expect("legacy total", c->active + c->zombies + c->others, gp);
}
static void attach(struct task *task, struct tgroup *group) {
    task->group = group;
    group->leader = task;
}

int main(void) {
    struct ish_guest_task_counts c;
    memset(table, 0, sizeof(table));
    ish_count_guest_tasks(&c);
    expect_counts("empty table", &c, 0, 0, 0, 0);

    struct tgroup g1 = {0}, g2 = {0}, g3 = {0}, g4 = {0}, g5 = {0}, g6 = {0};
    struct task t1 = {0}, t2 = {0}, t3 = {0}, t4 = {0};
    struct task t5 = {0}, t6 = {0}, t7 = {0}, t8 = {0}, t9 = {0};

    // PID 1 is the live host-side leader; another group has a live leader and
    // a CLONE_THREAD slot. Neither is a zombie.
    attach(&t1, &g1);
    attach(&t2, &g2);
    attach(&t3, &g2); // t2 stays the leader.
    table[1].task = &t1;
    table[2].task = &t2;
    table[3].task = &t3;
    ish_count_guest_tasks(&c);
    expect_counts("live leaders + one guest thread", &c, 2, 0, 1, 3);

    // exit_tgroup marks the group leader; the parent has not waited yet.
    attach(&t4, &g3);
    t4.exiting = true;
    t4.zombie = true;
    table[4].task = &t4;
    ish_count_guest_tasks(&c);
    expect_counts("unreaped zombie leader", &c, 2, 1, 1, 4);

    // A leader that has entered do_exit but is not a zombie yet, plus a
    // defensive group==NULL slot, stay visible in others instead of active.
    attach(&t5, &g4);
    t5.exiting = true;
    table[5].task = &t5;
    t6.group = NULL;
    table[6].task = &t6;
    ish_count_guest_tasks(&c);
    expect_counts("mid-exit and cleared-group slots", &c, 2, 1, 3, 6);

    // The loop is [1, MAX_PID). An occupied last valid slot is included;
    // out-of-range guard slots are not scanned.
    attach(&t7, &g5);
    table[MAX_PID - 1].task = &t7;
    attach(&t8, &g6);
    table[MAX_PID].task = &t8;
    attach(&t9, &g6);
    table[0].task = &t9;
    ish_count_guest_tasks(&c);
    expect_counts("pid boundaries and unchanged total", &c, 3, 1, 3, 7);

    // Empty slots between occupied ones are skipped, not counted as others.
    table[2].task = NULL;
    table[3].task = NULL;
    ish_count_guest_tasks(&c);
    expect_counts("cleared slots", &c, 2, 1, 2, 5);

    printf("HARNESS failures=%d\n", failed);
    return failed == 0 ? 0 : 1;
}
"""#

let temp = FileManager.default.temporaryDirectory
    .appendingPathComponent("guest-resource-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temp) }
let cSource = temp.appendingPathComponent("guest_task_counts.c")
let binary = temp.appendingPathComponent("guest_task_counts")
try program.write(to: cSource, atomically: true, encoding: .utf8)
let compiled = run("/usr/bin/xcrun", ["clang", "-std=gnu11", "-O1", "-Wall", "-Wextra",
                                      "-Werror", cSource.path, "-o", binary.path])
check("shipping helper compiles cleanly", compiled.0 == 0)
if compiled.0 != 0 { print(compiled.1) }
if compiled.0 == 0 {
    let executed = run(binary.path, [])
    print(executed.1, terminator: "")
    check("bucket, legacy-total and boundary cases pass",
          executed.0 == 0 && executed.1.contains("HARNESS failures=0"))
}

print("2. Legacy API, new breakdown, and sampler wiring")
let legacy = method(kernel, "- (void)getGuestProcessCount:(int *)processCount anonBytes:(int64_t *)anonBytes {")
let breakdown = method(kernel, "- (void)getGuestProcessBreakdown:(int *)activeProcesses")
check("legacy method remains and uses the shared buckets",
      legacy?.contains("struct ish_guest_task_counts counts;") == true &&
      legacy?.contains("ish_count_guest_tasks(&counts);") == true &&
      legacy?.contains("*processCount = counts.active + counts.zombies + counts.others;") == true)
check("legacy method still returns the occupied-slot count, not just active",
      legacy?.contains("*processCount = counts.active;") == false &&
      legacy?.contains("counts.zombies") == true && legacy?.contains("counts.others") == true)
check("legacy method keeps trylock and unlocks exactly once",
      legacy?.components(separatedBy: "trylock(&pids_lock)").count == 2 &&
      legacy?.components(separatedBy: "unlock(&pids_lock);").count == 2)
check("new breakdown uses the same helper once under the same non-blocking lock",
      breakdown?.components(separatedBy: "trylock(&pids_lock)").count == 2 &&
      breakdown?.components(separatedBy: "unlock(&pids_lock);").count == 2 &&
      breakdown?.components(separatedBy: "ish_count_guest_tasks(&counts);").count == 2 &&
      breakdown?.contains("if (activeProcesses) *activeProcesses = counts.active;") == true &&
      breakdown?.contains("if (zombieProcesses) *zombieProcesses = counts.zombies;") == true &&
      breakdown?.contains("if (otherTasks) *otherTasks = counts.others;") == true)
check("new breakdown preserves anon accounting and busy/not-booted sentinels",
      breakdown?.contains("if (anonBytes) *anonBytes = (int64_t)atomic_load(&anon_page_count) << PAGE_BITS;") == true &&
      breakdown?.contains("if (activeProcesses) *activeProcesses = -1;") == true &&
      breakdown?.contains("if (zombieProcesses) *zombieProcesses = -1;") == true &&
      breakdown?.contains("if (otherTasks) *otherTasks = -1;") == true &&
      breakdown?.contains("if (!_isBooted)") == true &&
      breakdown?.contains("if (activeProcesses) *activeProcesses = 0;") == true &&
      breakdown?.contains("if (zombieProcesses) *zombieProcesses = 0;") == true &&
      breakdown?.contains("if (otherTasks) *otherTasks = 0;") == true)
check("header declares the read-only breakdown alongside the legacy API",
      header.contains("- (void)getGuestProcessCount:(int *)processCount anonBytes:(int64_t *)anonBytes;") &&
      header.contains("- (void)getGuestProcessBreakdown:(int *)activeProcesses") &&
      header.contains("zombies:(int *)zombieProcesses") &&
      header.contains("others:(int *)otherTasks") &&
      header.contains("anonBytes:(int64_t *)anonBytes;"))
check("helper only reads tasks; it cannot reap, destroy, or take a lock",
      !countBlock.contains("task_destroy") && !countBlock.contains("reap") &&
      !countBlock.contains("wait") && !countBlock.contains("lock(") &&
      !countBlock.contains("pthread_") && !countBlock.contains("dispatch_"))
check("sampler calls only the breakdown once when booted",
      sampler.components(separatedBy: "kernel.getGuestProcessBreakdown(").count == 2 &&
      !sampler.contains("kernel.getGuestProcessCount(") &&
      sampler.contains("if kernel.isBooted {") &&
      sampler.contains("others: &guestOtherTasks, anonBytes: &guestAnon)"))
check("sampler keeps gp equal to the sum of all three buckets",
      sampler.contains("if guestActive >= 0 && guestZombies >= 0 && guestOtherTasks >= 0 {") &&
      sampler.contains("guestProcs = guestActive + guestZombies + guestOtherTasks") &&
      sampler.contains("+ \"gp=\\(guestProcs) ga=\\(guestActive) gz=\\(guestZombies) go=\\(guestOtherTasks) \"") &&
      sampler.contains("+ \"gmem=\\(guestAnon >> 20)MB why=\\(reason)\""))
check("sampler interval and utility queue are unchanged",
      sampler.contains("qos: .utility") && sampler.contains("static let interval: TimeInterval = 15"))
check("busy or unbooted sampling still reports -1 for unavailable breakdown",
      sampler.contains("var guestActive: Int32 = -1") &&
      sampler.contains("var guestZombies: Int32 = -1") &&
      sampler.contains("var guestOtherTasks: Int32 = -1") &&
      sampler.contains("var guestProcs: Int32 = -1"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
