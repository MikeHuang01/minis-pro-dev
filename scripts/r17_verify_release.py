#!/usr/bin/env python3
"""Validate owner approval before the separate release job spends write permission.

This program only talks to the GitHub API with the job's short-lived GH_TOKEN.
It does not modify anything.  The actual asset download/hash verification and
release creation stay visible as separate workflow steps.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import sys
import urllib.error
import urllib.request


HEX40 = re.compile(r"[0-9a-f]{40}\Z")
HEX64 = re.compile(r"[0-9a-f]{64}\Z")
SAFE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*\Z")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def validate_record(record_path: Path, confirm_tag: str, repo: str) -> dict:
    require(repo == "MikeHuang01/minis-pro-dev", "release job is scoped to the private development repository only")
    require(record_path.parts[:1] == ("release-approvals",) and ".." not in record_path.parts,
            "approval record must be committed under release-approvals/")
    require(record_path.is_file() and not record_path.is_symlink(), "approval record is not a regular file")
    record = json.loads(record_path.read_text(encoding="utf-8"))
    require(isinstance(record, dict), "approval record must be a JSON object")
    expected = {
        "schema", "run_id", "source_sha", "tag", "tipa_name", "tipa_sha256",
        "ipa_name", "ipa_sha256", "expected_version", "expected_build",
        "expected_min_ios", "release_title", "notes_file", "approved_by", "approved_at",
    }
    require(set(record) == expected, "approval record fields differ from the closed schema")
    require(record["schema"] == "minis-pro-release-approval/1", "unknown approval schema")
    require(isinstance(record["run_id"], int) and record["run_id"] > 0, "run_id must be a positive integer")
    require(isinstance(record["source_sha"], str) and HEX40.fullmatch(record["source_sha"]) is not None,
            "source_sha must be a lowercase 40-hex commit id")
    require(isinstance(record["tag"], str) and SAFE_NAME.fullmatch(record["tag"]) is not None,
            "unsafe release tag")
    require(record["tag"] == confirm_tag, "confirm_tag does not match the committed approval record")
    for name_key in ("tipa_name", "ipa_name"):
        require(isinstance(record[name_key], str) and SAFE_NAME.fullmatch(record[name_key]) is not None,
                f"invalid asset name in {name_key}")
    require(record["tipa_name"].endswith(".tipa") and record["ipa_name"].endswith(".ipa"),
            "unexpected asset extensions")
    for sha_key in ("tipa_sha256", "ipa_sha256"):
        value = record[sha_key]
        require(isinstance(value, str) and HEX64.fullmatch(value) is not None,
                f"{sha_key} must be lowercase SHA-256")
    require(isinstance(record["expected_version"], str) and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", record["expected_version"]),
            "invalid expected_version")
    require(isinstance(record["expected_build"], str) and record["expected_build"].isdigit(),
            "expected_build must be digits")
    require(isinstance(record["expected_min_ios"], str) and re.fullmatch(r"[0-9]+\.[0-9]+", record["expected_min_ios"]),
            "invalid expected_min_ios")
    require(isinstance(record["release_title"], str) and 1 <= len(record["release_title"]) <= 120
            and "\n" not in record["release_title"] and "\r" not in record["release_title"],
            "invalid release_title")
    notes = record["notes_file"]
    require(isinstance(notes, str), "notes_file must be a string")
    notes_path = Path(notes)
    require(notes_path.parts[:1] == ("release-approvals",) and ".." not in notes_path.parts
            and notes_path.suffix == ".md", "notes_file must be a markdown file under release-approvals/")
    require(notes_path.is_file() and not notes_path.is_symlink(), "notes_file is missing")
    require(isinstance(record["approved_by"], str) and record["approved_by"].strip()
            and record["approved_by"] == record["approved_by"].strip(), "approved_by is required")
    require(isinstance(record["approved_at"], str) and len(record["approved_at"]) >= 19, "approved_at is required")
    return record


def github_json(url: str, token: str) -> dict:
    request = urllib.request.Request(url, headers={
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "minis-pro-release-gate",
    })
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def verify_provenance(record: dict, repo: str, token: str) -> None:
    base = f"https://api.github.com/repos/{repo}"
    run = github_json(f"{base}/actions/runs/{record['run_id']}", token)
    require(run.get("repository", {}).get("full_name") == repo, "run belongs to another repository")
    require(run.get("head_repository", {}).get("full_name") == repo, "run head belongs to another repository")
    require(run.get("path") == ".github/workflows/r18-build.yml", "run was not produced by the trusted build workflow")
    require(run.get("event") == "workflow_dispatch", "run was not a manual build")
    require(run.get("status") == "completed" and run.get("conclusion") == "success", "run did not complete successfully")
    require(run.get("head_sha") == record["source_sha"], "run head SHA differs from approved source SHA")
    require(isinstance(run.get("head_branch"), str) and run["head_branch"].startswith("r18/"),
            "run did not come from an R18 development branch")
    artifacts = github_json(
        f"{base}/actions/runs/{record['run_id']}/artifacts?per_page=100", token
    ).get("artifacts", [])
    matching = [
        item for item in artifacts
        if item.get("name") == f"MinisPro-R18-{record['run_id']}-packages"
        and not item.get("expired", True)
    ]
    require(len(matching) == 1, "the immutable R18 packages artifact is unavailable or ambiguous")
    require(matching[0].get("digest", "").startswith("sha256:"), "artifact has no GitHub SHA-256 digest")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("approval_record", type=Path)
    parser.add_argument("confirm_tag")
    parser.add_argument("repo")
    args = parser.parse_args()
    try:
        record = validate_record(args.approval_record, args.confirm_tag, args.repo)
        if os.environ.get("MINIS_RELEASE_DRY_RUN") != "1":
            token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
            require(bool(token), "GH_TOKEN is required for provenance checks")
            verify_provenance(record, args.repo, token)
    except (OSError, ValueError, KeyError, TypeError, urllib.error.URLError) as error:
        print(f"release approval rejected: {error}", file=sys.stderr)
        return 1
    print(f"Approved {record['tag']}: run {record['run_id']}, commit {record['source_sha']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
