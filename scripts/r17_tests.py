#!/usr/bin/env python3
"""Executable self-tests for R17 build/report helpers (no Swift/device claim)."""

from __future__ import annotations

import json
import plistlib
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tools" / "r17"))

import r17_package_audit as audit  # noqa: E402
import r17_prepare_aot as aot  # noqa: E402
import r17_verify_release as release  # noqa: E402
import package_report  # noqa: E402


class AOJITInputTests(unittest.TestCase):
    def test_pinned_recording_metadata(self):
        info = aot.inspect_archive(ROOT / "ci-inputs" / "aojit-images.zip")
        self.assertEqual(info["imageCount"], 25)
        self.assertEqual(info["abi"], "abi=c7e70f43")
        self.assertEqual(info["jitCodeVersion"], "jit_code_version=11")
        self.assertEqual(info["sha256"], aot.EXPECTED_SHA256)

    def test_rejects_wrong_digest_before_extract(self):
        with tempfile.TemporaryDirectory() as temp:
            wrong = Path(temp) / "wrong.zip"
            with ZipFile(wrong, "w", ZIP_DEFLATED) as bundle:
                bundle.writestr("abi.txt", "abi=c7e70f43\njit_code_version=11\n")
            with self.assertRaises(aot.AOTInputError):
                aot.inspect_archive(wrong)


class SyntheticArchiveTests(unittest.TestCase):
    def _archive(self, folder: str) -> Path:
        path = Path(folder) / "synthetic.tipa"
        root = "Payload/Example.app/"
        with ZipFile(path, "w", ZIP_DEFLATED) as bundle:
            bundle.writestr(root + "Info.plist", plistlib.dumps({"CFBundleExecutable": "Example"}))
            bundle.writestr(root + "Example", b"X" * 4000)
            bundle.writestr(root + "PlugIns/Test.appex/Test", b"T" * 200)
            bundle.writestr(root + "Frameworks/A.framework/A", b"Z" * 300)
            bundle.writestr(root + "test-data-health.json", b"{}")
            bundle.writestr("extra.txt", b"abc")
        return path

    def test_package_report_totals(self):
        with tempfile.TemporaryDirectory() as temp:
            report = package_report.report(self._archive(temp))
            self.assertEqual(report["groups"]["main_including_aot"]["raw"], 4000)
            self.assertEqual(report["groups"]["extension/Test.appex"]["raw"], 200)
            self.assertEqual(report["bytes"], report["compressed_entry_bytes"] + report["zip_overhead_bytes"])
            self.assertEqual(report["test_resource_candidates"], ["Payload/Example.app/test-data-health.json"])

    def test_package_report_rejects_empty_archive(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "empty.ipa"
            with ZipFile(path, "w"):
                pass
            with self.assertRaises(ValueError):
                package_report.report(path)


class MachOTests(unittest.TestCase):
    def test_parses_aot_section_and_minimum_os(self):
        # Minimal little-endian 64-bit Mach-O with one LC_SEGMENT_64 carrying
        # one __TEXT,__ish_aot section and one LC_BUILD_VERSION.
        section = bytearray(80)
        section[0:len(b"__ish_aot")] = b"__ish_aot"
        section[16:len(b"__TEXT") + 16] = b"__TEXT"
        struct.pack_into("<Q", section, 32, 0x1000)
        struct.pack_into("<Q", section, 40, 0x123456)
        segment_size = 72 + 80
        segment = bytearray(segment_size)
        struct.pack_into("<II", segment, 0, 0x19, segment_size)
        segment[8:8 + len(b"__TEXT")] = b"__TEXT"
        struct.pack_into("<I", segment, 64, 1)
        segment[72:152] = section
        build = bytearray(24)
        # platform=iOS(2), minos=14.0(0x000e0000), sdk=26.2(0x001a0200)
        struct.pack_into("<IIIIII", build, 0, 0x32, 24, 2, 0x000e0000, 0x001a0200, 0)
        header = bytearray(32)
        struct.pack_into("<IIIIIIII", header, 0, 0xfeedfacf, 0x0100000c, 0, 6, 2, segment_size + 24, 0, 0)
        parsed = audit.parse_macho(bytes(header + segment + build))
        self.assertEqual(parsed["sections"]["__TEXT,__ish_aot"]["size"], 0x123456)
        self.assertEqual(parsed["builds"][0]["minos"], "14.0.0")
        self.assertEqual(parsed["builds"][0]["sdk"], "26.2.0")


class ReleaseApprovalTests(unittest.TestCase):
    def test_rejects_path_traversal_and_bad_hashes(self):
        with tempfile.TemporaryDirectory() as temp:
            record = {
                "schema": "minis-pro-release-approval/1", "run_id": 1,
                "source_sha": "0" * 40, "tag": "R17", "tipa_name": "A.tipa",
                "tipa_sha256": "0" * 64, "ipa_name": "A.ipa", "ipa_sha256": "1" * 64,
                "expected_version": "1.8.1", "expected_build": "9", "expected_min_ios": "14.0",
                "release_title": "Minis Pro R17", "notes_file": "release-approvals/R17.md",
                "approved_by": "owner", "approved_at": "2026-12-22T00:00:00Z",
            }
            path = Path(temp) / "R17.json"
            path.write_text(json.dumps(record), encoding="utf-8")
            with self.assertRaises(ValueError):
                release.validate_record(path, "R17", "MikeHuang01/minis-pro-dev")
            bad = dict(record, tipa_sha256="not-a-digest")
            path.write_text(json.dumps(bad), encoding="utf-8")
            with self.assertRaises(ValueError):
                release.validate_record(path, "R17", "MikeHuang01/minis-pro-dev")


if __name__ == "__main__":
    unittest.main(verbosity=2)
