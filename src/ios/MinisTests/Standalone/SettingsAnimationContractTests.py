#!/usr/bin/env python3
"""Focused source contracts for settings disclosure and refresh feedback.

Run with `python SettingsAnimationContractTests.py`. This complements the
standalone Swift contract when a Swift toolchain is unavailable.

r20e feedback reverted the r20c/r20d custom feedback animation: the JIT and
device-capability screens keep the original R19.8 implementation. Device
Capabilities expands without a Form-height animation, uses a static
chevron/arrow accessory, and every manual refresh uses the original
fixed-slot LinuxRowAccessory (symbol while idle, small ProgressView while
busy). There is no rotating glyph, haptic, or token-driven animation.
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

    def test_disclosure_uses_an_unanimated_transaction_and_original_accessory(self):
        disclosure = between(self.tools, "private struct LinuxCapabilitiesDisclosure: View {", "struct ToolsSettingsView: View {")
        self.assertIn("Transaction(animation: nil)", disclosure)
        self.assertIn("transaction.disablesAnimations = true", disclosure)
        self.assertIn("withTransaction(transaction) { showDeviceCapabilities = expanded }", disclosure)
        self.assertIn('LinuxRowAccessory(symbol: showDeviceCapabilities ? "chevron.down" : "chevron.forward")', disclosure)
        self.assertIn("DisclosureGroup(isExpanded: expansion)", disclosure)
        self.assertIn("if showDeviceCapabilities {", disclosure)
        for removed in ("chevronAnimation", ".animation(", ".rotationEffect", "setExpanded("):
            self.assertNotIn(removed, disclosure)

    def test_shared_accessory_is_the_original_static_or_progress_glyph(self):
        accessory = between(self.runtime, "struct LinuxRowAccessory: View {", "struct LinuxActionStyle: ButtonStyle {")
        self.assertIn("if busy {", accessory)
        self.assertIn("ProgressView().controlSize(.small)", accessory)
        self.assertIn("Image(systemName: symbol).font(.body).foregroundStyle(.tint)", accessory)
        self.assertIn(".frame(width: max(24, slot))", accessory)
        self.assertNotIn("LinuxRefreshGlyph", self.runtime)
        self.assertNotIn(".animation(", accessory)
        self.assertNotIn(".opacity(", accessory)

    def test_all_manual_settings_refreshes_use_the_original_accessory(self):
        meter = between(self.runtime, "struct RuntimeJITRegionUsageView: View {", "/// What one probe pass collects")
        self.assertIn('LinuxRowAccessory(symbol: "arrow.clockwise", busy: isRefreshing)', meter)
        self.assertIn(".disabled(isRefreshing)", meter)
        self.assertIn('.accessibilityLabel(Text(AppLocalized("Refresh JIT status")))', meter)
        self.assertNotIn("refreshToken", meter)
        self.assertNotIn("LinuxRefreshGlyph", meter)

        probe = between(self.permissions, "struct LinuxDeviceCapabilities: View {", "private func entitlementLine")
        self.assertIn('LinuxRowAccessory(symbol: "arrow.clockwise", busy: true)', probe)
        self.assertIn('LinuxRowAccessory(symbol: "arrow.clockwise", busy: device.isProbing)', probe)
        self.assertIn('Text(device.isProbing ? AppLocalized("Checking…") : AppLocalized("Probe Again"))', probe)
        self.assertIn(".disabled(device.isProbing)", probe)
        self.assertIn("device.probe()", probe)
        self.assertIn("refreshSupport()", probe)
        self.assertNotIn("refreshToken", probe)
        self.assertNotIn("LinuxRefreshGlyph", probe)

        aojit_button = between(self.aojit, "Button { model.refreshRuntime() } label: {", ".disabled(model.refreshingRuntime || model.fixing != nil)")
        self.assertIn('LinuxRowAccessory(symbol: "arrow.clockwise", busy: model.refreshingRuntime)', aojit_button)
        self.assertIn('.accessibilityLabel(Text(AppLocalized("Refresh")))', aojit_button)
        self.assertIn('.accessibilityValue(Text(status))', aojit_button)
        self.assertIn(".disabled(model.refreshingRuntime || model.fixing != nil)", self.aojit)
        self.assertNotIn("runtimeRefreshToken", self.aojit)
        self.assertNotIn("LinuxRefreshGlyph", self.aojit)

        setup = between(self.tools, "struct JITSetupSheet: View {", "// MARK: - Model optimisation")
        self.assertIn('Label(LKey("Check Again"), systemImage: CompatSymbol.resolve("arrow.clockwise"))', setup)
        self.assertIn(".buttonStyle(SettingsRowButtonStyle())", setup)
        self.assertIn("attached = JITBootstrap.debuggerAttached", setup)
        self.assertNotIn("checkAgainToken", setup)
        self.assertNotIn("LinuxRefreshGlyph", setup)


if __name__ == "__main__":
    unittest.main(verbosity=2)
