#!/usr/bin/env python3
"""Verify and unpack the pinned R16 AOJIT recording for R17 builds.

The ZIP is a build input captured from the verified R16 recording run
50673946693 (artifact 17385839112).  It is not a release artifact and is never
modified after verification.  Keeping the check in Python (rather than an
unchecked `unzip`) makes the ABI, image count and archive digest explicit.
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import sys
import zipfile


EXPECTED_SHA256 = "2d81ceb78185cdc42b6f831bac55c54bc22f3b958a9f2c80eff092787cfded6a"
EXPECTED_ABI = "abi=c7e70f43"
EXPECTED_JIT_CODE_VERSION = "jit_code_version=11"
EXPECTED_IMAGES = 25
ALLOWED_AUX = {"abi.txt", "catalog_fragment.json"}
AOT_NAME = re.compile(r"aot_[a-z0-9][a-z0-9_.-]*\.S\Z")


class AOTInputError(ValueError):
    pass


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def inspect_archive(archive: Path) -> dict:
    if not archive.is_file() or archive.is_symlink():
        raise AOTInputError(f"not a regular AOJIT archive: {archive}")
    actual = sha256_file(archive)
    if actual != EXPECTED_SHA256:
        raise AOTInputError(
            f"AOJIT input digest mismatch: expected {EXPECTED_SHA256}, got {actual}"
        )
    with zipfile.ZipFile(archive) as bundle:
        entries = [item for item in bundle.infolist() if not item.is_dir()]
        names = [item.filename for item in entries]
        if len(set(names)) != len(names):
            raise AOTInputError("AOJIT archive contains duplicate member names")
        for item in entries:
            name = PurePosixPath(item.filename)
            if (
                name.is_absolute()
                or ".." in name.parts
                or len(name.parts) != 1
                or "\\" in item.filename
            ):
                raise AOTInputError(f"unsafe AOJIT member name: {item.filename!r}")
            if item.is_dir() or item.filename not in ALLOWED_AUX and (
                not AOT_NAME.fullmatch(item.filename) or ".." in item.filename
            ):
                raise AOTInputError(f"unexpected AOJIT member: {item.filename!r}")
            # Recorded inputs are plain assembly files, not links.
            if (item.external_attr >> 16) & 0o170000 == 0o120000:
                raise AOTInputError(f"symlink in AOJIT input: {item.filename}")
        images = sorted(n for n in names if AOT_NAME.fullmatch(n))
        if len(images) != EXPECTED_IMAGES:
            raise AOTInputError(f"expected {EXPECTED_IMAGES} AOJIT images, got {len(images)}")
        if set(names) != set(images) | ALLOWED_AUX:
            raise AOTInputError("AOJIT archive is missing abi.txt or catalog_fragment.json")
        abi_lines = [line.strip() for line in bundle.read("abi.txt").decode("utf-8").splitlines() if line.strip()]
        if abi_lines != [EXPECTED_ABI, EXPECTED_JIT_CODE_VERSION]:
            raise AOTInputError(f"unexpected AOJIT ABI footer: {abi_lines!r}")
        try:
            catalog = json.loads(bundle.read("catalog_fragment.json").decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise AOTInputError(f"invalid AOJIT catalog fragment: {error}") from error
        if not isinstance(catalog, (dict, list)):
            raise AOTInputError("AOJIT catalog fragment has an unsupported shape")
        bad = bundle.testzip()
        if bad is not None:
            raise AOTInputError(f"AOJIT archive CRC failure at {bad}")
        return {
            "archive": archive.name,
            "sha256": actual,
            "bytes": archive.stat().st_size,
            "abi": EXPECTED_ABI,
            "jitCodeVersion": EXPECTED_JIT_CODE_VERSION,
            "imageCount": len(images),
            "auxiliaryFiles": sorted(ALLOWED_AUX),
        }


def extract(archive: Path, destination: Path) -> dict:
    info = inspect_archive(archive)
    destination.mkdir(parents=True, exist_ok=True)
    # The destination is the gitignored deps/aot work directory in CI.  Clear
    # only members owned by this input so a rerun cannot keep stale images.
    with zipfile.ZipFile(archive) as bundle:
        for item in bundle.infolist():
            if item.is_dir():
                continue
            target = destination / item.filename
            temporary = target.with_name(target.name + ".r17-tmp")
            temporary.write_bytes(bundle.read(item))
            temporary.replace(target)
    return info


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    try:
        info = extract(args.archive, args.destination)
    except (OSError, zipfile.BadZipFile, AOTInputError) as error:
        print(f"AOJIT input error: {error}", file=sys.stderr)
        return 1
    print(json.dumps(info, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
