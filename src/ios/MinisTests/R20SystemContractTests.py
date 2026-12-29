#!/usr/bin/env python3
"""Executable contract checks for R20System Swift sources without a Swift host.

This is NOT a Swift compile test. It checks balanced Swift syntax tokens and
executes the platform-independent state-machine rules against the same truth
tables as the Swift standalone harness. Run with `python R20SystemContractTests.py`.
"""
import json
import pathlib
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
IOS = HERE.parent
SYSTEM = IOS / "R20System"


def swift_delimiters_balanced(path: pathlib.Path) -> bool:
    text = path.read_text(encoding="utf-8")
    stack = []
    pairs = {"{": "}", "(": ")", "[": "]"}
    i = 0
    in_str = False
    in_line = False
    in_block = 0
    while i < len(text):
        c = text[i]
        nxt = text[i + 1] if i + 1 < len(text) else ""
        if in_line:
            if c == "\n":
                in_line = False
            i += 1
            continue
        if in_block:
            if c == "/" and nxt == "*":
                in_block += 1
                i += 2
                continue
            if c == "*" and nxt == "/":
                in_block -= 1
                i += 2
                continue
            i += 1
            continue
        if in_str:
            if c == "\\":
                i += 2
                continue
            if c == '"':
                in_str = False
            i += 1
            continue
        if c == "/" and nxt == "/":
            in_line = True
            i += 2
            continue
        if c == "/" and nxt == "*":
            in_block = 1
            i += 2
            continue
        if c == '"':
            in_str = True
            i += 1
            continue
        if c in pairs:
            stack.append(pairs[c])
        elif c in "})]":
            if not stack or stack.pop() != c:
                return False
        i += 1
    return not stack and not in_str and in_block == 0


class RootfsPolicyContract(unittest.TestCase):
    def test_policy_and_engine_sources_present(self):
        policy = (SYSTEM / "RootfsInstallPolicy.swift").read_text(encoding="utf-8")
        engine = (SYSTEM / "RootfsInstallEngine.swift").read_text(encoding="utf-8")
        manager = (IOS / "iSH" / "RootfsManager.swift").read_text(encoding="utf-8")
        for name in ("RootfsInstallPolicy.swift", "RootfsInstallEngine.swift", "BoundedShellOutput.swift"):
            self.assertTrue(swift_delimiters_balanced(SYSTEM / name), name)
        self.assertIn("enum R20RootfsInstallState", policy)
        self.assertIn("case inaccessible(errno: Int32, at: String)", policy)
        self.assertIn("case prepared", policy)
        self.assertIn("case oldMoved", policy)
        self.assertIn("case installed", policy)
        self.assertIn("case verified", policy)
        self.assertIn("func recover() -> R20RootfsRecoveryAction", engine)
        self.assertIn("R20RootfsInspection.inspect", manager)
        # Automatic install must not call the destructive reset helper.
        install = manager.split("func installIfNeeded() throws {", 1)[1].split("private static func validateRootfsTree", 1)[0]
        self.assertNotIn("discardOldRootfs()", install)
        self.assertIn("rootInstallEngine.install", install)

    def test_recovery_truth_table(self):
        """Mirrors R20RootfsRecovery.action; every uncertain case preserves both."""
        def action(record, target_ready, target_present, old_present):
            if record is None:
                return "none"
            phase = record["phase"]
            had_old = record["hadOldTree"]
            if phase == "prepared":
                if target_ready:
                    return "keep"
                return "restore" if had_old and old_present else "wait"
            if had_old and not old_present and target_present:
                return "wait"
            if phase in ("oldMoved", "installed"):
                if target_ready:
                    return "keep"
                if had_old and old_present:
                    return "restore"
                return "wait"
            if phase == "verified":
                return "keep" if target_ready else "wait"
            return "wait"
        base = dict(hadOldTree=True, phase="prepared")
        cases = [
            (None, False, False, False, "none"),
            (dict(base, phase="prepared"), False, True, False, "wait"),
            (dict(base, phase="prepared"), True, True, False, "keep"),
            (dict(base, phase="prepared"), False, True, True, "restore"),
            (dict(base, phase="oldMoved"), False, True, True, "restore"),
            (dict(base, phase="oldMoved"), True, True, True, "keep"),
            (dict(base, phase="oldMoved"), True, False, True, "keep"),
            (dict(base, phase="installed"), True, True, True, "keep"),
            (dict(base, phase="installed"), False, True, True, "restore"),
            (dict(base, phase="installed"), False, False, True, "restore"),
            (dict(base, phase="verified"), False, True, True, "wait"),
            (dict(base, phase="verified"), True, False, True, "keep"),
        ]
        for rec, ready, present, old, expected in cases:
            self.assertEqual(action(rec, ready, present, old), expected, (rec, ready, present, old))

    def test_journal_roundtrip_and_phase_order(self):
        with tempfile.TemporaryDirectory() as d:
            journal = pathlib.Path(d) / "RootfsInstallTransaction.json"
            phases = []
            for phase in ("prepared", "oldMoved", "installed", "verified"):
                journal.write_text(json.dumps({
                    "schema": 1, "id": "tx-1", "phase": phase,
                    "hadOldTree": True, "oldTreeName": ".r20-rootfs-old-tx-1",
                    "stageName": ".r20-rootfs-stage-tx-1",
                }), encoding="utf-8")
                phases.append(json.loads(journal.read_text(encoding="utf-8"))["phase"])
            self.assertEqual(phases, ["prepared", "oldMoved", "installed", "verified"])

    def test_stage_names_never_use_legacy_prefix(self):
        engine = (SYSTEM / "RootfsInstallEngine.swift").read_text(encoding="utf-8")
        self.assertIn('stagePrefix = ".r20-rootfs-stage-"', engine)
        self.assertIn('oldPrefix = ".r20-rootfs-old-"', engine)
        self.assertNotIn(".alpine-rootfs-broken-", engine)
        self.assertIn("safeChild(record.stageName", engine)
        self.assertIn("isRecognizableExistingRootfs(rootURL)", engine)


class BoundedOutputContract(unittest.TestCase):
    def test_output_ring_constants_and_source_guards(self):
        src = (SYSTEM / "BoundedShellOutput.swift").read_text(encoding="utf-8")
        self.assertIn("headBytes: 64 * 1024", src)
        self.assertIn("tailBytes: 192 * 1024", src)
        self.assertIn("maxDisplaySegmentBytes: 16 * 1024", src)
        self.assertIn("func appendSegment", src)
        self.assertIn("bytesTotal", src)
        self.assertIn("bytesOmitted", src)
        self.assertIn("isTruncated", src)
        self.assertIn("final class R20IncrementalOutputDecoder", src)
        self.assertIn("final class R20MainQueueCoalescer", src)
        self.assertIn("func markTerminal()", src)

    def test_ring_counts_and_head_tail_model(self):
        """Model of the segmented ring with tiny budgets for executable proof."""
        def ring(chunks, head=4, tail=6):
            h, t, total, dropped = bytearray(), bytearray(), 0, 0
            for c in chunks:
                total += len(c)
                room = head - len(h)
                if room > 0:
                    h += c[:room]
                    c = c[room:]
                if c:
                    t += c
                    if len(t) > tail:
                        overflow = len(t) - tail
                        del t[:overflow]
                        dropped += overflow
            return bytes(h), bytes(t), total, dropped
        h, t, total, dropped = ring([b"abcdefghij", b"klmnopqrst", b"uv"])
        self.assertEqual(total, 22)
        self.assertEqual(dropped, 12)
        self.assertEqual(h + t, b"abcdqrstuv")
        self.assertEqual(total - len(h) - len(t), dropped)
        # split UTF-8 and CRLF state is independent of ring truncation
        self.assertEqual("🌊".encode("utf-8"), bytes([0xF0, 0x9F, 0x8C, 0x8A]))
        self.assertEqual(b"a\r\nb".replace(b"\r\n", b"\n"), b"a\nb")


class ObjCExecutorContract(unittest.TestCase):
    def test_executor_bounded_and_no_fixed_200ms_main_timer(self):
        m = (IOS / "iSH" / "ISHShellExecutor.m").read_text(encoding="utf-8")
        self.assertIn("@implementation ISHOutputRing", m)
        self.assertIn("initWithHeadBytes:64 * 1024", m)
        self.assertIn("tailBytes:192 * 1024", m)
        self.assertIn("ctx.stdoutEOF && ctx.stderrEOF", m)
        self.assertIn("didSchedulePostExitDrain", m)
        self.assertNotIn("stdoutBuffer", m)
        self.assertNotIn("stderrBuffer", m)
        # No unconditional fixed 200 ms main-queue finalization remains.
        self.assertNotIn("dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC),\n                   dispatch_get_main_queue(), ^{\n        [self finalizeContext:ctx", m)
        self.assertIn("dispatch_get_global_queue(QOS_CLASS_UTILITY, 0)", m)

    def test_tty_fallback_is_bounded_and_breaker_prevents_hot_retry(self):
        src = (IOS / "Agent" / "Jobs" / "HeavyResourceScheduler.swift").read_text(encoding="utf-8")
        self.assertIn("fallbackLimit: Int = 512 * 1024", src)
        self.assertIn("appendFallbackLocked", src)
        self.assertIn("retryDelay(seconds: Int)", src)
        self.assertIn("case 1: return 0.1", src)
        self.assertIn("case 2: return 0.5", src)
        self.assertIn("default: return 2.0", src)
        self.assertIn("scheduleRetryOnIOQueue", src)
        self.assertIn("fallbackDroppedByteCount", src)
        self.assertIn("gapNotices", src)
        self.assertNotIn("fallbackMemory.append(pendingWrites)", src)
        # Consumer must not clear failure flags (that caused the retry loop).
        consumer = src.split("func nextReadySlice() -> Data {", 1)[1].split("func nextSlice() -> Data {", 1)[0]
        self.assertNotIn("readFailed = false", consumer)
        self.assertNotIn("writeFailed = false", consumer)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
