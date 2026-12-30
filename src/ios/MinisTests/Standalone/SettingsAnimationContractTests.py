#!/usr/bin/env python3
"""Focused source contracts for settings disclosure and refresh feedback.

Run with `python SettingsAnimationContractTests.py`. This complements the
standalone Swift contract when a Swift toolchain is unavailable.
"""
from pathlib import Path
import unittest

IOS = Path(__file__).resolve().parents[2]


def read(relative: str) -> str:
    return (IOS / relative).read_text(encoding="utf-8")


def between(text: str, start: str, end: str) -> str:
    try:
        a = text.index(start)
        b = text.index(end, a + len(start))
    except ValueError:
        return ""
    return text[a:b]


class SettingsAnimationContract(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.runtime = read("Views/Settings/RuntimeJITSettingsSection.swift")
        cls.tools = read("Views/Settings/ToolsSettingsView.swift")
        cls.permissions = read("Views/Settings/OffloadPermissionSettingsView.swift")
        cls.aojit = read("Views/Rootfs/AOJITSettingsView.swift")

    def test_disclosure_does_not_animate_form_height(self):
        disclosure = between(self.tools, "private struct LinuxCapabilitiesDisclosure: View {", "struct ToolsSettingsView: View {")
        self.assertIn("withTransaction(transaction) { showDeviceCapabilities = expanded }", disclosure)
        self.assertIn("Transaction(animation: nil)", disclosure)
        self.assertIn("private static let chevronAnimation: Animation = .easeOut(duration: 0.16)", disclosure)
        self.assertIn(".animation(reduceMotion ? nil : Self.chevronAnimation, value: showDeviceCapabilities)", disclosure)
        self.assertIn("if showDeviceCapabilities {", disclosure)
        self.assertNotIn("withAnimation", disclosure)
        self.assertNotIn(".transition(", disclosure)
        self.assertEqual(disclosure.count(".animation(reduceMotion ? nil : Self.chevronAnimation, value: showDeviceCapabilities)"), 1)

    def test_shared_refresh_glyph_geometry_timing_and_reduce_motion(self):
        glyph = between(self.runtime, "struct LinuxRefreshGlyph: View {", "/// One coherent sample")
        self.assertIn('Image(systemName: "arrow.clockwise")', glyph)
        self.assertIn(".frame(width: max(24, slot))", glyph)
        self.assertIn(".easeOut(duration: 0.42)", glyph)
        self.assertIn(".rotationEffect(.degrees(reduceMotion ? 0 : angle))", glyph)
        self.assertIn(".onChange(of: reduceMotion)", glyph)
        self.assertNotIn("ProgressView", glyph)
        self.assertNotIn("scaleEffect", glyph)
        self.assertNotIn("repeatForever", glyph)

    def test_all_manual_settings_refreshes_use_the_shared_glyph(self):
        meter = between(self.runtime, "struct RuntimeJITRegionUsageView: View {", "/// What one probe pass collects")
        self.assertIn("LinuxRefreshGlyph(token: refreshToken)", meter)
        self.assertIn(".disabled(isRefreshing)", meter)
        self.assertIn('.accessibilityLabel(Text(AppLocalized("Refresh JIT status")))', meter)
        self.assertIn("if userInitiated { refreshToken &+= 1 }", meter)

        probe = between(self.permissions, "struct LinuxDeviceCapabilities: View {", "private func entitlementLine")
        self.assertIn("LinuxRefreshGlyph(token: refreshToken)", probe)
        self.assertIn("guard !device.isProbing else { return }", probe)
        self.assertIn("refreshToken &+= 1", probe)
        self.assertIn(".disabled(device.isProbing)", probe)
        self.assertIn("device.probe()", probe)
        self.assertIn("refreshSupport()", probe)

        aojit_button = between(self.aojit, 'Button { model.refreshRuntime() } label: {', '.disabled(model.refreshingRuntime || model.fixing != nil)')
        self.assertIn("LinuxRefreshGlyph(token: model.runtimeRefreshToken)", aojit_button)
        self.assertIn('.accessibilityLabel(Text(AppLocalized("Refresh")))', aojit_button)
        self.assertIn('.accessibilityValue(Text(status))', aojit_button)
        self.assertIn(".disabled(model.refreshingRuntime || model.fixing != nil)", self.aojit)

        setup = between(self.tools, "struct JITSetupSheet: View {", "// MARK: - Model optimisation")
        self.assertIn("LinuxRefreshGlyph(token: checkAgainToken)", setup)
        self.assertIn('Text(LKey("Check Again"))', setup)
        self.assertIn("checkAgainToken &+= 1", setup)
        self.assertIn("attached = JITBootstrap.debuggerAttached", setup)


if __name__ == "__main__":
    unittest.main(verbosity=2)
