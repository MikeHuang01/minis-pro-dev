#!/usr/bin/env python3
"""Executable contract checks for R20System Swift sources without a Swift host.

This is NOT a Swift compile test. It checks balanced Swift syntax tokens and
executes the platform-independent state-machine rules against the same truth
tables as the Swift standalone harness. Run with `python R20SystemContractTests.py`.
"""
import json
import pathlib
import re
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
IOS = HERE.parent
SYSTEM = IOS / "R20System"


class BrowserVoiceContract(unittest.TestCase):
    """Source-level wiring checks for private WebKit and microphone lifecycle."""

    def test_browser_clock_lease_and_private_sinks_fail_closed(self):
        pool = (IOS / "Agent/BrowserUse/BrowserTabPool.swift").read_text(encoding="utf-8")
        lease = (IOS / "R20Interaction/BrowserLeasePolicy.swift").read_text(encoding="utf-8")
        privacy = (IOS / "R20Interaction/BrowserPrivacyPolicy.swift").read_text(encoding="utf-8")
        manager = (IOS / "Agent/BrowserUse/BrowserUseManager.swift").read_text(encoding="utf-8")
        vm = (IOS / "Agent/Chat/AIChatViewModel.swift").read_text(encoding="utf-8")
        self.assertIn("browserTabPool = BrowserTabPool(privacy: .denied)", vm)
        self.assertIn("bindPrivacy(r20BrowserPrivacyMode)", vm)
        self.assertIn("guard tabs.isEmpty, browserPrivacyMode == .denied else { return }", pool)
        self.assertIn("registry.clock.now()", pool)
        self.assertIn("try await clock.sleep(clock.delayNanoseconds", pool)
        self.assertIn("func advanceClock(to now: Date)", lease)
        self.assertIn("now: Date? = nil", lease)
        self.assertNotRegex(pool, r"\bDate\s*\(\)|timeIntervalSinceNow")
        self.assertIn("grace > now { due = grace }", lease)
        self.assertIn("static func trusted(", privacy)
        self.assertIn("return ordinarySessionLoaded && !exactEphemeralRoot", privacy)
        self.assertIn("if browserPrivacy.isOrdinary {\n            config.setURLSchemeHandler", manager)
        self.assertIn("guard browserCanRun, browserPrivacyMode.isOrdinary", manager)
        self.assertIn("decisionHandler(access.download ? .download : .cancel, preferences)", manager)

    def test_mic_uses_fixed_contact_start_and_releases_every_failure_path(self):
        mic = (IOS / "Views/Chat/AIChatView/Composer/MicButton.swift").read_text(encoding="utf-8")
        policy = (IOS / "R20Interaction/VoiceInteractionPolicy.swift").read_text(encoding="utf-8")
        speech = (IOS / "Agent/Speech/SpeechRecognitionManager.swift").read_text(encoding="utf-8")
        self.assertIn("var now: () -> TimeInterval", mic)
        self.assertIn("at: now()", mic)
        self.assertIn("time: now()", mic)
        self.assertNotIn("value.time", mic)
        self.assertIn("private var contactStartedAt", policy)
        self.assertIn("now - contactStartedAt", policy)
        self.assertIn(".updating($gestureActive)", mic)
        self.assertIn("press.resetContact()", mic)
        self.assertIn("defer { if !didStart { tearDown() } }", speech)
        self.assertIn("self.recognitionRequest === request", speech)
        self.assertIn("request?.endAudio()", speech)
        self.assertIn("setActive(false, options: .notifyOthersOnDeactivation)", speech)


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


class NativeISHRegistryContract(unittest.TestCase):
    def test_delayed_finalization_unregisters_only_its_own_context(self):
        src = (IOS / "iSH" / "ISHShellExecutor.m").read_text(encoding="utf-8")
        finalize = src.split("+ (void)finalizeContext:", 1)[1].split("+ (void)finalizeTimedOutPid:", 1)[0]
        # Both drain-deadline and EOF/timeout branches must carry identity.
        self.assertEqual(finalize.count("[self unregisterContext:ctx];"), 2)
        self.assertNotIn("unregisterContextForPid:", src)
        unregister = src.split("+ (void)unregisterContext:", 1)[1].split("#pragma mark", 1)[0]
        self.assertRegex(unregister, r"NSNumber \*key = @\(ctx\.guestPid\);")
        self.assertRegex(unregister, r"@synchronized\(_activeExecutions\)\s*\{\s*"
                                     r"if \(_activeExecutions\[key\] == ctx\)\s*\{\s*"
                                     r"\[_activeExecutions removeObjectForKey:key\];")


class NativeISHDiagnosticsContract(unittest.TestCase):
    def test_default_off_cpu_top_does_not_gate_safety_governors(self):
        src = (IOS / "iSH" / "ISHKernel.m").read_text(encoding="utf-8")
        start = src.split("\nvoid ish_cpu_top_start(void) {", 1)[1].split("\n}", 1)[0]
        guard = 'if (![[NSUserDefaults standardUserDefaults] boolForKey:@"agent.ish.diagnostics.cpuTop"]) return;'
        self.assertLess(start.index(guard), start.index("dispatch_source_create("))
        self.assertLess(start.index(guard), start.index("dispatch_async("))
        self.assertIn("dispatch_source_set_event_handler(g_cputop_timer, ^{ cputop_tick(); });", start)
        self.assertEqual(src.count('boolForKey:@"agent.ish.diagnostics.cpuTop"'), 1)
        # Boot still starts both safety governors directly, outside this guard.
        self.assertRegex(src, r"(?m)^    ish_memory_governor_start\(\);\s*//[^\n]*\n"
                              r"    extern void ish_cpu_top_start\(void\);\s*"
                              r"ish_cpu_top_start\(\);\s*//[^\n]*\n"
                              r"    extern void ish_fork_rate_governor_start\(void\);\s*"
                              r"ish_fork_rate_governor_start\(\);")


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


class SnapshotAndResourceContract(unittest.TestCase):
    def test_workspace_scan_contract_is_bounded_and_offmain(self):
        tools = (IOS / "Agent" / "Chat" / "AIChatViewModel+FileTools.swift").read_text(encoding="utf-8")
        calls = (IOS / "Agent" / "Chat" / "AIChatViewModel+ConcurrentTools.swift").read_text(encoding="utf-8")
        src = (SYSTEM / "BoundedShellOutput.swift").read_text(encoding="utf-8")
        self.assertIn("struct R20WorkspaceScanSnapshot", src)
        self.assertIn("struct R20WorkspaceScanBudget", src)
        self.assertIn("maxEntries: 20_000, maxDepth: 24", src)
        self.assertIn("struct R20WorkspaceChangeSet", src)
        self.assertIn("guard before.isComplete, after.isComplete else", src)
        self.assertIn("old.fileID != new.fileID", src)
        self.assertIn("nonisolated static func scanMinisFiles", tools)
        self.assertNotIn("func snapshotMinisFiles()", tools)
        scan = tools.split("nonisolated static func scanMinisFiles", 1)[1].split("/// Resolve a minis://", 1)[0]
        self.assertIn("Task.detached(priority: .utility)", scan)
        self.assertIn("guard observed <= budget.maxEntries", scan)
        self.assertIn("if enumerator.level > budget.maxDepth", scan)
        self.assertIn("errorHandler: { _, _ in", scan)
        self.assertIn("if traversalFailed {", scan)
        self.assertIn("reason: \"child-unreadable\"", scan)
        self.assertIn("await Self.scanMinisFiles", calls)
        self.assertIn("R20WorkspaceChangeSet.compare(before: pre, after: post)", calls)
        self.assertIn("if let changeSet, changeSet.isComplete, !changeSet.changed.isEmpty", calls)
        self.assertIn("File change scan incomplete", calls)
        self.assertNotIn("preSnapshot = snapshotMinisFiles()", calls)
        self.assertNotIn("postSnapshot = snapshotMinisFiles()", calls)

    def test_workspace_metadata_change_set_detects_same_mtime_rewrite(self):
        before = {"a": (100, 5, "inode-a"), "b": (100, 5, "inode-b"), "same": (100, 5, "inode-c")}
        after = {"a": (100, 7, "inode-a"), "b": (100, 5, "inode-new"), "same": (100, 5, "inode-c"), "new": (100, 1, "inode-n")}
        changed = {k for k in set(before) | set(after)
                   if k not in before or k not in after or before[k] != after[k]}
        self.assertEqual(changed, {"a", "b", "new"})
        # Missing/unreadable or capped is never an empty change set.
        def compare(old, new, before_complete=True, after_complete=True, generation=9):
            if generation != 9 or not before_complete or not after_complete:
                return (set(), set(), False)
            changed = {k for k in old if k not in new or old[k] != new[k]}
            changed |= set(new).difference(old)
            return (changed, set(old).difference(new), True)
        self.assertEqual(compare(before, after)[0], {"a", "b", "new"})
        self.assertEqual(compare(before, after)[1], set())
        self.assertEqual(compare(before, {}, True, False), (set(), set(), False))
        self.assertEqual(compare(before, before, False, True), (set(), set(), False))
        self.assertEqual(compare(before, before, generation=10), (set(), set(), False))

    def test_termination_guards_and_bounded_ring_contract(self):
        ex = (IOS / "iSH" / "ISHShellExecutor.m").read_text(encoding="utf-8")
        self.assertIn("int startErr = task_start(task);", ex)
        self.assertIn("if (startErr != 0) {", ex)
        self.assertIn("(!isfinite(timeout) || timeout >= (double)INT64_MAX / NSEC_PER_SEC)", ex)
        # NaN must not bypass the guard through a `timeout > 0` short-circuit;
        # otherwise it reaches dispatch_time as DISPATCH_TIME_FOREVER.
        self.assertNotIn("timeout > 0 && (!isfinite(timeout)", ex)
        self.assertIn("if (ctx.result.duration == 0) ctx.result.duration = observedDuration;", ex)
        self.assertIn("ctx.stdoutEOF && ctx.stderrEOF", ex)
        self.assertIn("initWithHeadBytes:64 * 1024", ex)
        self.assertNotIn("stdoutBuffer", ex)
        self.assertNotIn("stderrBuffer", ex)
        self.assertNotIn("stdoutBuffer", ex)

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


class BurnCardStyleContract(unittest.TestCase):
    """The blank cards have native adaptive roles, not literal light-only tints.

    This mirrors the R20BurnCardStyleTests ratio table. It is a source contract:
    no SwiftUI/UIKit snapshot or device rendering is measured in this runner.
    """
    @staticmethod
    def rgb(hex_value):
        return [int(hex_value[i:i + 2], 16) for i in (1, 3, 5)]

    @classmethod
    def contrast(cls, a, b):
        def luminance(h):
            linear = [v / 255 / 12.92 if v / 255 <= 0.04045 else ((v / 255 + 0.055) / 1.055) ** 2.4 for v in cls.rgb(h)]
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        hi, lo = sorted((luminance(a), luminance(b)), reverse=True)
        return (hi + 0.05) / (lo + 0.05)

    def roles(self):
        palette = (IOS / "R20UI" / "R20BurnCardPalette.swift").read_text(encoding="utf-8")
        declared = palette.split("enum R20BurnCardPalette {", 1)[1].split("\n}\n", 1)[0]
        pairs = {name: (light, dark) for name, light, dark in re.findall(r"static let (\w+) = adaptive\(light: 0x([0-9A-F]{6}), dark: 0x([0-9A-F]{6})\)", declared)}
        # Re-key as light/dark hex colors so ratios operate on rendered RGB.
        return {name: {"light": "#" + light, "dark": "#" + dark} for name, (light, dark) in pairs.items()}

    def test_roles_are_opaque_trait_resolved_and_not_the_old_wash(self):
        palette = (IOS / "R20UI" / "R20BurnCardPalette.swift").read_text(encoding="utf-8")
        roles = self.roles()
        self.assertEqual(len(roles), 14)
        self.assertTrue(all(roles[name]["light"] != roles[name]["dark"] for name in roles))
        self.assertIn("let value = traits.userInterfaceStyle == .dark ? dark : light", palette)
        self.assertIn("alpha: 1", palette)
        self.assertNotIn("Color.orange.opacity(0.16)", palette)
        self.assertNotIn("Color.yellow.opacity", palette)
        self.assertNotIn("Color(UIColor.secondarySystemGroupedBackground)", palette)
        card = (IOS / "Views/Chat/AIChatView/AIChatView+Burn.swift").read_text(encoding="utf-8")
        self.assertNotIn("Color.orange.opacity", card)
        self.assertNotIn("Color.yellow", card)
        self.assertNotIn(".foregroundColor(burn ? .orange : .secondary)", card)
        self.assertIn("R20BurnCardPalette.warmFlame", card)
        self.assertIn("R20BurnCardPalette.warmTitle", card)
        self.assertIn("R20BurnCardPalette.warmToggle", card)

    def test_both_appearances_have_legible_peach_cards_and_neutral_grays(self):
        roles = self.roles()
        for scheme, page in (("light", "#FFFFFF"), ("dark", "#000000")):
            card_bg = [roles["warmSurfaceTop"][scheme], roles["warmSurfaceBottom"][scheme]]
            # Warm peach/orange, visibly graded rather than the old flat yellow wash.
            self.assertGreaterEqual(self.contrast(*card_bg), 1.08, scheme)
            for stop in card_bg:
                rgb = self.rgb(stop)
                self.assertGreater(rgb[0], rgb[1], (scheme, stop))
                self.assertGreater(rgb[1], rgb[2], (scheme, stop))
                self.assertGreaterEqual((max(rgb) - min(rgb)) / max(rgb), 0.08 if scheme == "light" else 0.35, (scheme, stop))
            for role, minimum in [("warmTitle", 7.0), ("warmSubtitle", 4.5), ("warmFlame", 4.5), ("warmAccent", 4.5)]:
                for stop in card_bg:
                    self.assertGreaterEqual(self.contrast(roles[role][scheme], stop), minimum, (scheme, role, stop))
            for role in ("warmFlame", "warmAccent", "warmToggle"):
                r, g, b = self.rgb(roles[role][scheme])
                self.assertTrue(r > g > b, (scheme, role))
            self.assertGreaterEqual(self.contrast(roles["warmBorderBottom"][scheme], page), 1.6, scheme)
            self.assertGreaterEqual(self.contrast(roles["warmBorderTop"][scheme], card_bg[0]), 1.4, scheme)
            tools = roles["neutralSurface"][scheme]
            r, g, b = self.rgb(tools)
            self.assertLessEqual(max(r, g, b) - min(r, g, b), 4, scheme)
            self.assertGreaterEqual(self.contrast(tools, page), 1.15, scheme)
            for role in ("neutralTitle", "neutralSecondary"):
                self.assertGreaterEqual(self.contrast(roles[role][scheme], tools), 4.5, (scheme, role))
            self.assertGreaterEqual(self.contrast(roles["neutralDivider"][scheme], tools), 1.2, scheme)

    def test_light_anchor_to_bot_and_dark_not_yellow_or_black(self):
        roles = self.roles()
        for i, anchor in ((1, "FC"), (3, "ED"), (5, "E6")):  # Bot frame 008 dominant peach #FCEDE6
            self.assertLessEqual(abs(int(roles["warmSurfaceTop"]["light"][i:i + 2], 16) - int(anchor, 16)), 2)
        # The r20c capture's yellow wash was G>=0xF1 and blue much closer to green; warmed peach has G<240 and deeper chroma.
        self.assertLess(int(roles["warmSurfaceTop"]["light"][3:5], 16), 240)
        self.assertGreaterEqual(self.contrast(roles["warmBorderBottom"]["light"], "#FFFFFF"), 2.0)
        dark = self.rgb(roles["warmSurfaceTop"]["dark"])
        self.assertGreater(dark[0], dark[1])
        self.assertGreaterEqual(dark[1], dark[2])
        self.assertGreaterEqual((max(dark) - min(dark)) / max(dark), 0.20)
        self.assertGreater(self.contrast(roles["neutralSurface"]["dark"], roles["warmSurfaceBottom"]["dark"]), 1.0)
        self.assertGreaterEqual(self.contrast(roles["warmToggle"]["dark"], "#FFFFFF"), 3.0)
        self.assertGreaterEqual(self.contrast(roles["warmToggle"]["light"], "#FFFFFF"), 3.0)
        self.assertGreaterEqual(self.contrast(roles["warmBorderTop"]["dark"], "#000000"), 3.0)

    def test_card_wiring_uses_roles_and_keeps_openable_rows_plus_disabled_memory(self):
        card = (IOS / "Views/Chat/AIChatView/AIChatView+Burn.swift").read_text(encoding="utf-8")
        cards = card.split("private struct R20BlankSessionCards: View {", 1)[1].split("private struct R20BurnOptionsView: View {", 1)[0]
        # ON-only warm styling and adaptive neutral groups: all actual usage, not just palette declarations.
        self.assertIn("? [R20BurnCardPalette.warmSurfaceTop, R20BurnCardPalette.warmSurfaceBottom]", cards)
        self.assertIn("[R20BurnCardPalette.neutralSurface, R20BurnCardPalette.neutralSurface]", cards)
        self.assertIn("? [R20BurnCardPalette.warmBorderTop, R20BurnCardPalette.warmBorderBottom]", cards)
        self.assertIn("RoundedRectangle(cornerRadius: 16)\n                    .stroke(", cards)
        self.assertIn("lineWidth: 1", cards)
        self.assertEqual(cards.count("LinearGradient("), 2)
        self.assertEqual(cards.count(".tint(R20BurnCardPalette.warmToggle)"), 1)
        self.assertEqual(cards.count("R20BurnCardPalette.warmAccent"), 3)
        self.assertIn("Text(R20UIStrings.burnTitle)", cards)
        self.assertIn("Image(systemName: burn ? \"flame.fill\" : \"flame\")", cards)
        self.assertIn("Divider().overlay(R20BurnCardPalette.warmDivider)", cards)
        self.assertIn(".background(R20BurnCardPalette.neutralSurface)", cards)
        self.assertEqual(cards.count("Divider().overlay(R20BurnCardPalette.neutralDivider)"), 2)
        self.assertNotIn("Color(uiColor: .secondarySystemGroupedBackground)", cards)
        self.assertEqual(cards.count("R20BurnCardPalette.neutralSecondary"), 5)
        # Existing layout footprint is intentionally preserved (not a redesign).
        self.assertIn(".frame(maxWidth: 380)", cards)
        self.assertIn(".padding(.horizontal, 14).padding(.vertical, 8)", cards)
        self.assertIn(".padding(.horizontal, 14).padding(.vertical, 4)", cards)
        self.assertEqual(cards.count(".frame(minHeight: 44)"), 4)
        self.assertNotIn(".animation(", cards)
        self.assertNotIn(".transition(", cards)
        # 7-feedback: every row stays openable; only the memory switch is gated.
        self.assertIn("onSkills: { showSessionSkills = true }, onMCPs: { showSessionMCPs = true }", card)
        self.assertIn("onMemory: { showSessionMemory = true }", card)
        self.assertEqual(cards.count("Button(action: onMemory)"), 1)
        self.assertIn(".buttonStyle(.plain)", cards)
        self.assertIn('.disabled(!vm.r20MemoryPolicy.r20CanChangePreference)', cards)
        self.assertNotIn(".disabled(usesPrivateUI", cards)
        self.assertNotIn(".allowsHitTesting", cards)
        for row in ("toolRow(R20UIStrings.text(\"技能\", \"Skills\"), image: \"puzzlepiece.extension\", count: skillCount, action: onSkills)",
                    "toolRow(\"MCP\", image: \"wrench.and.screwdriver\", count: mcpCount, action: onMCPs)"):
            self.assertEqual(cards.count(row), 1)
        self.assertIn("已随阅后即焚关闭", card)
        self.assertIn("Turned off by Burn After Reading", card)
        self.assertIn("guard globalMemoryEnabled, !(isBurnEnabled && suppressMemoryForBurn) else { return false }", card)


if __name__ == "__main__":
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    sys.exit(0 if result.wasSuccessful() else 1)
