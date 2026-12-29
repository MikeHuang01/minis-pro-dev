#!/usr/bin/env python3
"""Source guards and local behavioral checks for the device Packages refresh.

No simulator/device claim. The script is extracted from the shipping Swift
policy and run under dash with fake apt-config/apt-get, using synthetic
Procursus sources and unrelated third-party source fixtures in a temp dir.
WSL is optional: without it this retains the source-contract checks only.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(os.environ["MINIS_REPO_WSL"]) if os.environ.get("MINIS_REPO_WSL") else Path(__file__).resolve().parents[2]
POLICY = ROOT / "src/ios/R20System/DevicePackageRefreshPolicy.swift"
VIEW = ROOT / "src/ios/Views/ContentView/Sheets/DevicePackagesView.swift"
CATALOG = ROOT / "src/ios/Localizable.xcstrings"


def extract_script(path: Path) -> str:
    text = path.read_text(encoding="utf-8")
    match = re.search(r'static let updateScript = """\n(.*?)\n    """', text, re.S)
    assert match, "updateScript literal missing"
    script = match.group(1)
    return textwrap.dedent(script).replace('printf \'%s\\\\n\'', 'printf \'%s\\n\'')


class PolicyContractTests(unittest.TestCase):
    def test_refresh_is_wired_to_the_policy_and_not_bare_apt_update(self):
        view = VIEW.read_text(encoding="utf-8")
        body = view[view.index("enum DevicePackageAction"):view.index("// MARK: - Shell + parsing helpers")]
        self.assertIn("return DevicePackageRefreshPolicy.updateScript", body)
        self.assertNotRegex(body, r'return\s+"apt-get update"')
        self.assertIn("DevicePackageRefreshPolicy.success(exitCode:", view)
        self.assertIn("Official package lists refreshed.", view)
        self.assertIn("Refresh not confirmed. Check the log.", view)

    def test_policy_refuses_untrusted_sources_and_preserves_signature_checks(self):
        policy = POLICY.read_text(encoding="utf-8")
        script = extract_script(POLICY)
        self.assertIn('APT_CONFIG="$minis_work/apt.conf" apt-get update', script)
        self.assertIn('Acquire::AllowInsecureRepositories "false"', script)
        self.assertIn('Acquire::AllowWeakRepositories "false"', script)
        self.assertIn('APT::Get::List-Cleanup "0"', script)
        self.assertNotIn("--allow-unauthenticated", policy)
        self.assertNotIn("--allow-insecure-repositories", policy)
        self.assertNotIn("apt-key", policy)
        self.assertNotIn("rm -rf /etc", policy)
        self.assertNotIn('Dir::Etc::trusted', script)

    def test_catalog_contains_new_ui_copy(self):
        import json
        catalog = json.loads(CATALOG.read_text(encoding="utf-8"))["strings"]
        for key in ["Refreshes only the signed official Procursus package lists. Third-party sources are skipped; nothing is installed or removed.",
                    "Official package lists refreshed.", "Refresh not confirmed. Check the log."]:
            self.assertIn(key, catalog)
            self.assertEqual(catalog[key]["localizations"]["zh-Hans"]["stringUnit"]["value"] != key, True)


@unittest.skipUnless(sys.platform.startswith("linux"), "dash fixtures run in the Linux/WSL lane")
class FakeAptScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.root = self.base / "host"
        self.bin = self.base / "bin"
        self.work = self.base / "tmp"
        self.bin.mkdir()
        self.work.mkdir()
        self.log = self.base / "apt.log"
        self.script = extract_script(POLICY)

    def tearDown(self):
        self.tmp.cleanup()

    def _run_dash(self, command: str):
        return subprocess.run(["dash", "-c", command], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=30)

    def _fixture(self, *, line: str | None = None, kind: str = "rootless") -> None:
        etc = self.root / "etc/apt"
        (etc / "sources.list.d").mkdir(parents=True, exist_ok=True)
        (etc / "sources.list.d/procursus.sources").write_text(line if line is not None else (
            "Types: deb\nURIs: https://apt.procurs.us/\nSuites: 1800\nComponents: main\n" if kind == "rootless" else
            "Types: deb\nURIs: https://apt.procurs.us/\nSuites: iphoneos-arm64/1800\nComponents: main\n"), encoding="utf-8")
        (etc / "sources.list.d/sileo.sources").write_text("Types: deb\nURIs: https://if-yourepo.example/\nSuites: ./\nComponents: main\n", encoding="utf-8")
        (etc / "sources.list.d/archived.list").write_text("deb https://nahtedetihw.github.io/untrusted ./\n", encoding="utf-8")
        (etc / "trusted.gpg.d").mkdir(exist_ok=True)
        (etc / "trusted.gpg.d/memo.gpg").write_bytes(b"fixture key marker")
        (etc / "apt.conf.d").mkdir(exist_ok=True)
        (etc / "apt.conf.d/evil").write_text('APT::Update::Post-Invoke { "echo injected-hook"; };\n', encoding="utf-8")
        # Fake apt-config reads the same host configuration root as real apt's
        # relative Dir values. It prints a safe single-quoted variables assignment.
        fixture_prefix = self.root.as_posix()
        (self.base / "fake-apt-config.sh").write_text(f"""#!/bin/sh
printf \"minis_apt_dir='%s'\\nminis_etc_dir='etc/apt'\\nminis_root_dir=''\\n\" '{fixture_prefix}/'
exit 0
""", encoding="utf-8")
        # Fake apt captures the exact list/config/host source/key fingerprints
        # and invokes nothing. It also ensures no host source path is handed in.
        (self.base / "fake-apt-get.sh").write_text(f"""#!/bin/sh
set -eu
printf '%s\\n' \"$APT_CONFIG\" > '{fixture_prefix}/apt-config-path'
printf '%s\\n' \"$@\" > '{fixture_prefix}/apt-args'
cat \"$APT_CONFIG\" > '{fixture_prefix}/apt-config-copied'
cat \"$(dirname \"$APT_CONFIG\")/minis-procursus.sources\" > '{fixture_prefix}/apt-source-copied'
case \"$1\" in update) ;; *) exit 97 ;; esac
test -f '{fixture_prefix}/etc/apt/sources.list.d/sileo.sources'
cat '{fixture_prefix}/apt.out' 2>/dev/null || printf '%s\\n' 'Get:999 https://apt.procurs.us/ ./ InRelease' 'Fetched 123 B in 1s' 'Reading package lists...'
exit $(cat '{fixture_prefix}/apt-exit' 2>/dev/null || echo 0)
""", encoding="utf-8")
        for name in ["apt-config", "apt-get"]:
            (self.bin / name).write_text((self.base / ("fake-" + name + ".sh")).read_text(encoding="utf-8"), encoding="utf-8")
            (self.bin / name).chmod(0o755)

    def _run(self, *, exit_code: int = 0, apt_out: str | None = None):
        (self.root / "apt-exit").write_text(str(exit_code), encoding="utf-8")
        if apt_out is not None:
            (self.root / "apt.out").write_text(apt_out, encoding="utf-8")
        command = (f"PATH='{self.bin}:/usr/bin:/bin'; TMPDIR='{self.work}'; export PATH TMPDIR; " + self.script)
        return self._run_dash(command)

    def test_rootless_only_official_selected_and_originals_preserved(self):
        self._fixture()
        etc = self.root / "etc/apt"
        before = {p.name: p.read_bytes() for p in etc.rglob("*") if p.is_file()}
        result = self._run()
        self.assertEqual(result.returncode, 0, result.stdout.decode("utf-8", "replace"))
        config_path = (self.root / "apt-config-path").read_text().strip()
        self.assertNotIn(str(self.root / "etc/apt/sileo.sources"), (self.root / "apt-config-copied").read_text())
        self.assertIn("APT::Get::List-Cleanup \"0\"", (self.root / "apt-config-copied").read_text())
        # Fake apt only reads, the source fixture list and keyring must be byte-identical.
        after = {p.name: p.read_bytes() for p in etc.rglob("*") if p.is_file()}
        self.assertEqual(before, after)
        self.assertTrue(config_path.startswith(self.work.as_posix() + "/minis-apt."), config_path)
        # trap cleanup removes only its private work dir.
        self.assertEqual(list(self.work.iterdir()), [])

    def test_unsigned_third_party_source_never_invoked_and_missing_bootstrap_fails(self):
        self._fixture(line="Types: deb\nURIs: https://if-yourepo.example/\nSuites: ./\nComponents: main\n")
        result = self._run()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.root / "apt-config-path").exists())
        self.assertIn(b"no supported official Procursus source", result.stdout)

    def test_failure_exit_still_cleans_temp_work_and_propagates_nonzero(self):
        self._fixture(kind="rootful")
        result = self._run(exit_code=100, apt_out="E: repository apt.procurs.us is not signed\n")
        self.assertEqual(result.returncode, 100)
        self.assertEqual(list(self.work.iterdir()), [])
        self.assertIn("Suites: iphoneos-arm64/1800", (self.root / "apt-source-copied").read_text())

    def test_tls_failure_fixture_propagates_nonzero(self):
        self._fixture()
        result = self._run(exit_code=100, apt_out="Err:1 https://apt.procurs.us/ InRelease\nE: Failed to fetch https://apt.procurs.us/dists/1800/InRelease\nE: Some index files failed to download.\n")
        self.assertEqual(result.returncode, 100)
        self.assertIn(b"Failed to fetch", result.stdout)


class StatusClassifierTests(unittest.TestCase):
    """Mirror the Foundation-only Swift predicate from the shipping policy text.

    These cases do not replace a Swift/device test. They make the truthfulness
    contract executable in this environment, where no Swift toolchain exists.
    """
    def _is_diagnostic(self, line: str) -> bool:
        lower = line.lower()
        return (line.startswith(("W:", "E:", "N:", "WARNING", "Notice:", "Err:", "Minis:"))
                or "failed to fetch" in lower or "some index files failed" in lower
                or "is not signed" in lower or "no_pubkey" in lower)

    def _success(self, code: int, timed_out: bool, out: str) -> bool:
        if code != 0 or timed_out:
            return False
        lines = [line.strip() for line in out.split("\n")]
        if any(self._is_diagnostic(line) for line in lines):
            return False
        return (any((line.startswith("Get:") or line.startswith("Hit:"))
                    and "https://apt.procurs.us/" in line for line in lines)
                and any(line.startswith("Reading package lists") for line in lines))

    def test_only_clean_official_refresh_is_success(self):
        self.assertTrue(self._success(0, False, "Hit:1 https://apt.procurs.us/ ./ InRelease\nReading package lists..."))
        self.assertTrue(self._success(0, False, "Get:1 https://apt.procurs.us/ ./ InRelease\nReading package lists..."))
        self.assertFalse(self._success(0, False, "Reading package lists..."))
        self.assertFalse(self._success(0, False, "W: An error occurred during the signature verification.\nReading package lists..."))
        self.assertFalse(self._success(0, False, "E: repository is not signed\nReading package lists..."))
        self.assertFalse(self._success(0, False, "Reading package lists...\nE: Failed to fetch https://apt.procurs.us/"))
        self.assertFalse(self._success(100, False, "Reading package lists..."))
        self.assertFalse(self._success(0, True, "Reading package lists..."))


if __name__ == "__main__":
    if os.name == "nt" and "--delegate-wsl" not in sys.argv:
        # The WSL lane needs POSIX paths and runs the same test file under its
        # standard-library Python; no network, root, or repository data leaves
        # the temp directory.
        inner_path = subprocess.check_output(["wsl.exe", "-d", "Ubuntu", "--", "wslpath", "-a", str(Path(__file__).resolve())], text=True).strip()
        inner_root = subprocess.check_output(["wsl.exe", "-d", "Ubuntu", "--", "wslpath", "-a", str(ROOT)], text=True).strip()
        cmd = ["wsl.exe", "-d", "Ubuntu", "--", "env", f"MINIS_REPO_WSL={inner_root}", "python3", "-u", inner_path, "--delegate-wsl"]
        raise SystemExit(subprocess.call(cmd))
    if "--delegate-wsl" in sys.argv:
        sys.argv.remove("--delegate-wsl")
        # unittest would otherwise treat it as an unknown option even though
        # the Linux child still needs to run the actual fixtures.
        os.environ["MINIS_WSL_CHILD"] = "1"
    unittest.main(verbosity=2)
