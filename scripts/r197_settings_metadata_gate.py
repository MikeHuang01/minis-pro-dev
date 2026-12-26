#!/usr/bin/env python3
"""R19.7 iOS 16 SwiftUI metadata-depth guard (read-only, stdlib only).

The R19.6 device crash was a main-thread stack overflow while Swift decoded the
concrete generic metadata of SettingsSheet. Source-string assertions did not
catch it: the frozen R19.6 code still had a 40-way ConditionalContent destination
and a multi-row, deeply modified TupleView in the root List.

This guard reads the built dSYM's Mach-O symbol table (no custom packages) and
checks the actual symbols emitted for SettingsSheet's body and destination.
Type erasure at small boundaries is expected to keep both well below the sizes
seen in the crashing/frozen R19.6 binaries (1096 / 929 bytes respectively).
"""
from __future__ import annotations

import argparse
import json
import struct
import sys
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
LC_SYMTAB = 0x2
LC_UUID = 0x1B
SETTINGS_PREFIX = "_$s5Minis13SettingsSheetV"
GUARDED_PREFIXES = {
    "body": SETTINGS_PREFIX + "4bodyQrvg",
    "settingsDestination": SETTINGS_PREFIX + "19settingsDestination",
}


def load_macho(path: Path):
    data = path.read_bytes()
    if len(data) < 32:
        raise ValueError("file is too small to be a Mach-O image")
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != MH_MAGIC_64:
        raise ValueError(f"expected thin little-endian 64-bit Mach-O, got {magic:#x}")
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off = 32
    uuid = None
    symtab = None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", data, off)
        if size < 8:
            raise ValueError("invalid Mach-O load command size")
        if cmd == LC_UUID:
            raw = data[off + 8:off + 24]
            uuid = f"{raw[:4].hex()}-{raw[4:6].hex()}-{raw[6:8].hex()}-{raw[8:10].hex()}-{raw[10:].hex()}"
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", data, off + 8)
        off += size
    if symtab is None:
        raise ValueError("no LC_SYMTAB in dSYM")
    return data, uuid, symtab


def symbols(path: Path):
    data, uuid, (symoff, nsyms, stroff, strsize) = load_macho(path)
    names: set[str] = set()
    for i in range(nsyms):
        strx, _type, _sect, _desc, _value = struct.unpack_from("<IBBHQ", data, symoff + i * 16)
        if strx >= strsize:
            continue
        start = stroff + strx
        end = data.find(b"\0", start, stroff + strsize)
        if end < 0:
            continue
        try:
            name = data[start:end].decode("utf-8")
        except UnicodeDecodeError:
            continue
        if name.startswith(SETTINGS_PREFIX):
            names.add(name)
    return uuid, names


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("dsym", type=Path)
    ap.add_argument("--max-bytes", type=int, default=800,
                    help="maximum mangled byte length for direct body/destination symbols")
    ap.add_argument("--expected-uuid", help="require this dSYM UUID (e.g. from the package)")
    ap.add_argument("--json-out", type=Path)
    args = ap.parse_args()

    uuid, names = symbols(args.dsym)
    if not names:
        print("FAIL: no direct SettingsSheet symbols found; wrong or stripped dSYM", file=sys.stderr)
        return 1
    if args.expected_uuid and uuid != args.expected_uuid.lower():
        print(f"FAIL: dSYM UUID {uuid} != expected {args.expected_uuid}", file=sys.stderr)
        return 1

    report = {"uuid": uuid, "maxAllowedBytes": args.max_bytes, "groups": {}}
    failed = False
    for label, prefix in GUARDED_PREFIXES.items():
        matched = sorted((n for n in names if n.startswith(prefix)), key=len, reverse=True)
        if not matched:
            print(f"FAIL: missing emitted symbol group {label} ({prefix})")
            failed = True
            continue
        group = {"count": len(matched), "maxBytes": len(matched[0]),
                 "symbols": [{"bytes": len(n), "name": n} for n in matched[:3]]}
        report["groups"][label] = group
        ok = len(matched[0]) <= args.max_bytes
        failed |= not ok
        print(f"{'PASS' if ok else 'FAIL'} {label}: count={len(matched)} max={len(matched[0])} "
              f"limit={args.max_bytes} {matched[0][:150]}")
    report["ok"] = not failed
    if args.json_out:
        args.json_out.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if failed:
        print("R19.7 metadata-depth gate FAILED: re-erase large SwiftUI view builders; do not weaken this gate blindly.")
        return 1
    print("R19.7 metadata-depth gate PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
