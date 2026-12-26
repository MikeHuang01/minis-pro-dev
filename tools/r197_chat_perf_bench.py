#!/usr/bin/env python3
"""R19.7 chat hot-path: quantified before/after on the exact algorithms changed.

This mirrors the Swift harness (R197ChatPerformanceTests.swift) so the numbers can
be reproduced on a host without a Swift toolchain. It models the production code
paths, it is NOT a device measurement.
"""
import time

PASSES = 20_000
TURNS = 800


def build(turns=TURNS, tools_per_turn=5, compact_every=80):
    """[(is_assistant, is_compacted, [has_tool,...]), ...]"""
    msgs = []
    for i in range(turns):
        assistant = (i % 2 == 1)
        compacted = (i % compact_every == compact_every - 1)
        blocks = [True] * tools_per_turn + [False] if assistant else []
        msgs.append((assistant, compacted, blocks))
    return msgs


def collect(msgs, counter):
    """Exact predicate of ToolPreviewMemo.toolBlocks / the pre-fix flatMap."""
    found = []
    for is_assistant, is_compacted, blocks in msgs:
        if is_assistant and not is_compacted:
            for has_tool in blocks:
                counter[0] += 1
                if has_tool:
                    found.append(True)
    return found


def before_pass(msgs):
    """One AIChatView body pass before the fix: one full flatMap."""
    c = [0]
    collect(msgs, c)
    return c[0]


class Memo:
    def __init__(self):
        self.revision = None
        self.blocks = []

    def tool_blocks(self, msgs, revision, counter):
        if self.revision == revision:
            return self.blocks            # O(1)
        found = collect(msgs, counter)
        self.revision = revision
        self.blocks = found
        return found


def footer_old(n, trailing=0):
    """Pre-fix: messages.last(where:{role == .assistant}) on EVERY assistant row.

    Cost per call is the distance from the end to the last assistant row, so a
    transcript that ends on `trailing` non-assistant rows (queued prompts,
    systemInfo, compact divider) pays O(n * trailing). With no trailing rows it
    degrades to a constant per row -- still N redundant scans, but not quadratic.
    """
    units = 0
    roles = [i % 2 == 1 for i in range(n - trailing)] + [False] * trailing
    for i in range(n):
        if roles[i]:
            j = n - 1
            while j >= 0:
                units += 1
                if roles[j]:
                    break
                j -= 1
    return units


def footer_new(n, trailing=0):
    """One backward scan from the end until the last assistant row.

    Only this extra scan is counted. The per-row `id == lastId` comparison is
    part of the row loop both before and after, so charging all N rows here
    would compare different units.
    """
    roles = [i % 2 == 1 for i in range(n - trailing)] + [False] * trailing
    visits = 0
    for i in range(n - 1, -1, -1):
        visits += 1
        if roles[i]:
            break
    return visits


def seed_old(n):
    """Pre-fix: messages.first(where:{$0.id == msgId}) per user row."""
    units = 0
    for i in range(n):
        if i % 2 == 0:
            j = 0
            while j < n:
                units += 1
                if j == i:
                    break
                j += 1
    return units


def seed_new(n):
    return n                              # one dictionary build


def timed(fn, *a):
    t = time.perf_counter()
    r = fn(*a)
    return r, (time.perf_counter() - t) * 1000.0


msgs = build()
# The preview filter excludes compacted-history turns, so the pre-fix flatMap
# visits only the blocks of non-compacted assistant turns.
total_blocks = sum(len(b) for a, c, b in msgs if a and not c)
assert before_pass(msgs) == total_blocks, (before_pass(msgs), total_blocks)
expected = sum(1 for a, c, b in msgs if a and not c for x in b if x)

print("fixture: %d messages, %d blocks, %d tool-bearing" % (len(msgs), total_blocks, expected))
print()

# --- A. tool preview -------------------------------------------------------
memo = Memo()
c = [0]
t = time.perf_counter()
for _ in range(PASSES):
    memo.tool_blocks(msgs, 7, c)
memo_ms = (time.perf_counter() - t) * 1000.0

before_visits = total_blocks * PASSES
after_visits = c[0]
print("A. floating tool preview, %d body passes" % PASSES)
print("   block visits before : %d" % before_visits)
print("   block visits after  : %d  (one walk, then O(1))" % after_visits)
print("   reduction           : %.1fx fewer" % (before_visits / max(after_visits, 1)))
print("   wall clock after    : %.1f ms for all %d passes (%.4f ms/pass)"
      % (memo_ms, PASSES, memo_ms / PASSES))

# invalidation: a nil->non-nil edge bumps the revision, memo must pick it up
mut = list(msgs)
mut[1] = (mut[1][0], mut[1][1], mut[1][2][:-1] + [True])
c2 = [0]
after_edge = memo.tool_blocks(mut, 8, c2)
print("   edge invalidation   : %d -> %d blocks (rebuild visits=%d)"
      % (expected, len(after_edge), c2[0]))
assert len(after_edge) == expected + 1
print()

# --- A'. realistic 60fps single second -------------------------------------
per_pass_before = total_blocks
print("A'. per-body-pass cost on this fixture: %d block visits before -> ~0 after"
      % per_pass_before)
print("    at 60 body passes/s that is %d visits/s before vs ~0 after"
      % (per_pass_before * 60))
print()

print("B. footer last(where:) per message: extra scan visits only")
for n in (200, 600, 2000):
    print("   n=%d, no trailing rows: %d -> %d visits (%.1fx fewer extra scans)"
          % (n, footer_old(n), footer_new(n), footer_old(n) / footer_new(n)))
print("   with 40 trailing queued/systemInfo rows (a long project session):")
for n in (200, 600, 2000):
    o, w = footer_old(n, 40), footer_new(n, 40)
    print("   n=%d: %d -> %d visits (%.1fx fewer extra scans)" % (n, o, w, o / w))
print()

# --- C. seed scan ----------------------------------------------------------
for n in (200, 600, 2000):
    print("C. seed first(where:) per user row, n=%d: %d -> %d units (%.1fx)"
          % (n, seed_old(n), seed_new(n), seed_old(n) / seed_new(n)))
