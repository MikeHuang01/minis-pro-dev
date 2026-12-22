#!/usr/bin/env python3
"""Audit a freshly built Minis Pro TIPA before it is offered for installation.

This is a metadata/archive/Mach-O static check.  It intentionally does not
claim that the app runs, that its signature is trusted by a device, or that the
AOJIT runtime accepts an image.  Those remain on-device checks.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import struct
import sys
import zipfile


EXPECTED_BUNDLE_ID = "com.openminis.app"
REQUIRED_SHELL_FRAMEWORKS = {"ios_system", "files", "shell", "text", "awk", "tar"}


class AuditError(ValueError):
    pass


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AuditError(message)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def _u32(data: bytes, offset: int) -> int:
    return struct.unpack_from("<I", data, offset)[0]


def _u64(data: bytes, offset: int) -> int:
    return struct.unpack_from("<Q", data, offset)[0]


def parse_macho(data: bytes) -> dict:
    """Return sections and build info for a thin/fat little-endian 64-bit Mach-O."""
    magic = struct.unpack_from(">I", data, 0)[0]
    slices: list[tuple[int, int]] = []
    if magic == 0xCAFEBABE:
        count = struct.unpack_from(">I", data, 4)[0]
        for index in range(count):
            _, _, offset, size, _ = struct.unpack_from(">IIIII", data, 8 + index * 20)
            slices.append((offset, size))
    else:
        slices.append((0, len(data)))
    sections: dict[str, dict] = {}
    builds: list[dict] = []
    for base, limit in slices:
        require(base + 32 <= len(data), "truncated Mach-O header")
        require(_u32(data, base) == 0xFEEDFACF, "main binary is not 64-bit little-endian Mach-O")
        ncmds = _u32(data, base + 16)
        offset = base + 32
        for _ in range(ncmds):
            require(offset + 8 <= base + limit, "truncated Mach-O load command")
            cmd, cmdsize = _u32(data, offset), _u32(data, offset + 4)
            require(cmdsize >= 8 and offset + cmdsize <= base + limit, "invalid Mach-O load command size")
            if cmd == 0x19:  # LC_SEGMENT_64
                nsects = _u32(data, offset + 64)
                cursor = offset + 72
                for _section in range(nsects):
                    require(cursor + 80 <= offset + cmdsize, "truncated LC_SEGMENT_64 section table")
                    sect = data[cursor:cursor + 16].split(b"\0", 1)[0].decode("ascii", "replace")
                    seg = data[cursor + 16:cursor + 32].split(b"\0", 1)[0].decode("ascii", "replace")
                    address = _u64(data, cursor + 32)
                    size = _u64(data, cursor + 40)
                    key = f"{seg},{sect}"
                    previous = sections.get(key)
                    if previous is None or size > previous["size"]:
                        sections[key] = {"segment": seg, "section": sect, "size": size, "address": address}
                    cursor += 80
            elif cmd == 0x32:  # LC_BUILD_VERSION
                platform, minos, sdk = struct.unpack_from("<III", data, offset + 8)

                def version(raw: int) -> str:
                    return f"{raw >> 16}.{(raw >> 8) & 0xff}.{raw & 0xff}"

                builds.append({"platform": platform, "minos": version(minos), "sdk": version(sdk)})
            elif cmd == 0x24 or cmd == 0x25:  # LC_VERSION_MIN_IPHONEOS / MACOS
                builds.append({"minos": struct.unpack_from("<I", data, offset + 8)[0]})
            offset += cmdsize
    return {"sections": sections, "builds": builds}


def _dir_name(name: str) -> str:
    return name.rsplit("/", 1)[0] if "/" in name else ""


def audit(archive: Path, *, expected_version: str, expected_build: str,
          expected_min_ios: str, min_aot_bytes: int) -> dict:
    require(archive.is_file(), f"TIPA not found: {archive}")
    require(archive.suffix == ".tipa", "expected a .tipa archive")
    findings: dict = {
        "name": archive.name,
        "bytes": archive.stat().st_size,
        "sha256": sha256(archive),
    }
    with zipfile.ZipFile(archive) as bundle:
        bad = bundle.testzip()
        require(bad is None, f"ZIP CRC failure at {bad}")
        entries = [item for item in bundle.infolist() if not item.is_dir()]
        names = [item.filename for item in entries]
        require(len(names) == len(set(names)), "duplicate archive member names")
        require(all(n.startswith("Payload/") for n in names), "archive contains entries outside Payload/")
        plists = [n for n in names if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
        require(len(plists) == 1, "expected exactly one main app Info.plist")
        app_root = _dir_name(plists[0]) + "/"
        info = plistlib.loads(bundle.read(plists[0]))
        executable = info.get("CFBundleExecutable")
        require(isinstance(executable, str) and executable, "main executable name missing")
        executable_path = app_root + executable
        require(executable_path in names, "main executable missing from TIPA")
        require(info.get("CFBundleIdentifier") == EXPECTED_BUNDLE_ID, "bundle identity changed")
        require(info.get("CFBundleShortVersionString") == expected_version, "marketing version mismatch")
        require(info.get("CFBundleVersion") == expected_build, "build number mismatch")
        require(info.get("CFBundleName") == "Minis Pro", "packaged CFBundleName is not Minis Pro")
        require(info.get("MinimumOSVersion") == expected_min_ios, f"main MinimumOSVersion is not {expected_min_ios}")
        bonjour = info.get("NSBonjourServices") or []
        require(isinstance(bonjour, list) and len(bonjour) >= 25, "NSBonjourServices declaration regressed")
        findings.update({
            "bundle": info.get("CFBundleIdentifier"),
            "version": info.get("CFBundleShortVersionString"),
            "build": info.get("CFBundleVersion"),
            "minimumOS": info.get("MinimumOSVersion"),
            "bundleName": info.get("CFBundleName"),
            "bonjourServiceCount": len(bonjour),
        })

        # Extensions: every packaged appex must have a parseable plist, a
        # present executable and the same version/build as the main app.
        plug_in_root = app_root + "PlugIns/"
        appex_plists = sorted(n for n in names if n.startswith(plug_in_root) and n.endswith(".appex/Info.plist"))
        require(len(appex_plists) >= 3, "expected Share/FileProvider/Widget extensions in TIPA")
        extensions = []
        for plist_path in appex_plists:
            ext_root = _dir_name(plist_path) + "/"
            ext_info = plistlib.loads(bundle.read(plist_path))
            ext_exe = ext_info.get("CFBundleExecutable")
            require(isinstance(ext_exe, str) and ext_root + ext_exe in names, f"missing extension executable: {plist_path}")
            require(ext_info.get("CFBundleVersion") == expected_build, f"extension build mismatch: {plist_path}")
            require(ext_info.get("CFBundleShortVersionString") == expected_version, f"extension version mismatch: {plist_path}")
            extensions.append({
                "path": ext_root.rstrip("/"),
                "bundle": ext_info.get("CFBundleIdentifier"),
                "version": ext_info.get("CFBundleShortVersionString"),
                "build": ext_info.get("CFBundleVersion"),
                "minimumOS": ext_info.get("MinimumOSVersion"),
            })
        findings["extensions"] = extensions

        # Device-shell frameworks and command dictionary are added after the
        # archive is copied out.  Their absence was invisible to xcodebuild.
        frameworks_prefix = app_root + "Frameworks/"
        for framework in sorted(REQUIRED_SHELL_FRAMEWORKS):
            binary = f"{frameworks_prefix}{framework}.framework/{framework}"
            require(binary in names, f"missing packaged framework binary: {framework}")
        dictionary_name = app_root + "commandDictionary.plist"
        require(dictionary_name in names, "commandDictionary.plist missing from app")
        command_dictionary = plistlib.loads(bundle.read(dictionary_name))
        require(isinstance(command_dictionary, dict) and len(command_dictionary) >= 10,
                "commandDictionary.plist is empty or malformed")
        findings["commandCount"] = len(command_dictionary)
        findings["shellFrameworks"] = sorted(REQUIRED_SHELL_FRAMEWORKS)

        rootfs = [n for n in names if n.startswith(app_root) and n.endswith("alpine-rootfs.zip")]
        require(bool(rootfs), "alpine-rootfs.zip missing from app")
        findings["rootfs"] = rootfs[0]
        findings["rootfsBytes"] = bundle.getinfo(rootfs[0]).file_size
        require(findings["rootfsBytes"] > 1_000_000, "alpine rootfs unexpectedly small")

        localized = [n for n in names if ".lproj/" in n and n.startswith(app_root)]
        require(len(localized) > 100, "localized resources missing from app")
        findings["localizedResourceCount"] = len(localized)
        findings["dsymInsideArchive"] = [n for n in names if ".dSYM/" in n or n.endswith(".dSYM")]
        require(not findings["dsymInsideArchive"], "debug symbols leaked into install package")

        executable_bytes = bundle.read(executable_path)
        macho = parse_macho(executable_bytes)
        aot = macho["sections"].get("__TEXT,__ish_aot")
        require(aot is not None, "main binary has no __TEXT,__ish_aot section")
        require(aot["size"] >= min_aot_bytes,
                f"AOJIT section is unexpectedly small: {aot['size']} < {min_aot_bytes}")
        findings["mainBinaryBytes"] = len(executable_bytes)
        findings["aotSectionBytes"] = aot["size"]
        findings["mainBuildInfo"] = macho["builds"]
        findings["sectionCount"] = len(macho["sections"])

        findings["archiveEntries"] = len(entries)
        findings["uncompressedEntryBytes"] = sum(item.file_size for item in entries)

    return findings


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tipa", type=Path)
    parser.add_argument("--expected-version", required=True)
    parser.add_argument("--expected-build", required=True)
    parser.add_argument("--expected-min-ios", default="14.0")
    parser.add_argument("--min-aot-bytes", type=int, default=100_000_000)
    parser.add_argument("--json-out", type=Path)
    args = parser.parse_args()
    try:
        result = audit(
            args.tipa,
            expected_version=args.expected_version,
            expected_build=args.expected_build,
            expected_min_ios=args.expected_min_ios,
            min_aot_bytes=args.min_aot_bytes,
        )
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        print(f"TIPA audit failed: {error}", file=sys.stderr)
        return 1
    result["context"] = {
        "repository": os.environ.get("GITHUB_REPOSITORY"),
        "sourceSha": os.environ.get("GITHUB_SHA"),
        "runId": os.environ.get("GITHUB_RUN_ID"),
        "runAttempt": os.environ.get("GITHUB_RUN_ATTEMPT"),
        "workflowRef": os.environ.get("GITHUB_WORKFLOW_REF"),
        "runnerOS": os.environ.get("RUNNER_OS"),
    }
    text = json.dumps(result, indent=2, sort_keys=True)
    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(text + "\n", encoding="utf-8")
    print(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
