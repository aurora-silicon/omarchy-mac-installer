#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Track aurora-silicon/aura main tip in aurora-installer.

Updates the `aura` git submodule gitlink and records the measured raw Stage 1
size (`pinned_stage1_bytes`) in `macOS/test/conformance/fixtures/constraints.json`
so the installer stays on current Aura without manual version pins while
keeping the iBoot Stage 1 size check enforced.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys

HEX40 = re.compile(r"\A[0-9a-f]{40}\Z")
MARKER_PREFIX = b"##aura_ver##"
MARKER_RE = re.compile(rb"##aura_ver##([A-Za-z0-9._+-]{1,80})")
DEFAULT_REMOTE = "https://github.com/aurora-silicon/aura.git"
CONSTRAINTS_REL = Path("macOS/test/conformance/fixtures/constraints.json")


def current_submodule_commit(repo_root: Path) -> str:
    """Return the 40-char commit SHA recorded for the `aura` gitlink."""
    out = subprocess.check_output(
        ["git", "-C", str(repo_root), "ls-files", "--stage", "--", "aura"],
        text=True,
    ).strip()
    if not out:
        out = subprocess.check_output(
            ["git", "-C", str(repo_root), "ls-tree", "HEAD", "--", "aura"],
            text=True,
        ).strip()
    parts = out.split()
    if len(parts) < 3:
        raise RuntimeError(f"could not read aura gitlink from {repo_root}: {out!r}")
    sha = parts[1] if parts[0] == "160000" else parts[2]
    if not HEX40.match(sha):
        raise RuntimeError(f"unexpected aura gitlink sha: {sha!r}")
    return sha


def resolve_remote_tip(remote: str = DEFAULT_REMOTE, branch: str = "main") -> str:
    """Resolve `refs/heads/<branch>` on `remote` via `git ls-remote`."""
    ref = f"refs/heads/{branch}"
    out = subprocess.check_output(
        ["git", "ls-remote", remote, ref],
        text=True,
    ).strip()
    for line in out.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[1] == ref and HEX40.match(fields[0]):
            return fields[0]
    raise RuntimeError(f"could not resolve {ref} on {remote}: {out!r}")


def extract_aura_marker(blob: bytes) -> str:
    """Extract the `##aura_ver##...` marker embedded in a built Stage 1 binary."""
    match = MARKER_RE.search(blob)
    if not match:
        raise ValueError("stage 1 binary does not contain a ##aura_ver## marker")
    return match.group(1).decode("ascii")


def measure_stage1(path: Path) -> tuple[int, str, str]:
    """Return (byte_size, sha256_hex, aura_ver_marker) for a built Stage 1 binary."""
    data = path.read_bytes()
    if not data:
        raise ValueError(f"{path} is empty")
    return len(data), hashlib.sha256(data).hexdigest(), extract_aura_marker(data)


def min_rejected_stage1_bytes(constraints: dict) -> int | None:
    """Return the lowest known iBoot-rejected Stage 1 byte count across all boards."""
    rejected: list[int] = []
    for entry in constraints.get("stage1_iboot", {}).values():
        for size in entry.get("rejected_bytes", []):
            rejected.append(int(size))
    return min(rejected) if rejected else None


def check_constraints(repo_root: Path) -> tuple[str, int]:
    """Verify the current `aura` gitlink commit has a valid size entry in constraints.json."""
    commit = current_submodule_commit(repo_root)
    constraints_path = repo_root / CONSTRAINTS_REL
    constraints = json.loads(constraints_path.read_text())
    pinned = constraints.get("pinned_stage1_bytes", {})
    if commit not in pinned:
        raise ValueError(
            f"aura gitlink {commit} is missing from {CONSTRAINTS_REL} pinned_stage1_bytes"
        )
    record = pinned[commit]
    size_bytes = int(record.get("bytes", 0))
    evidence = str(record.get("evidence", "")).strip()
    if size_bytes <= 0:
        raise ValueError(f"invalid pinned_stage1_bytes[{commit}].bytes={size_bytes}")
    if not evidence:
        raise ValueError(f"empty pinned_stage1_bytes[{commit}].evidence")
    ceiling = min_rejected_stage1_bytes(constraints)
    if ceiling is not None and size_bytes >= ceiling:
        raise ValueError(
            f"stage 1 size {size_bytes} B for {commit} meets or exceeds iBoot rejection limit {ceiling} B"
        )
    return commit, size_bytes


def apply_update(
    repo_root: Path,
    target_commit: str,
    stage1_bin: Path,
    evidence_note: str,
    *,
    update_gitlink: bool = False,
) -> dict:
    """Record measured Stage 1 bytes for `target_commit` and optionally update the gitlink."""
    if not HEX40.match(target_commit):
        raise ValueError(f"target_commit must be a 40-char hex SHA, got {target_commit!r}")
    size_bytes, sha256_hex, marker = measure_stage1(stage1_bin)
    constraints_path = repo_root / CONSTRAINTS_REL
    constraints = json.loads(constraints_path.read_text())
    ceiling = min_rejected_stage1_bytes(constraints)
    if ceiling is not None and size_bytes >= ceiling:
        raise ValueError(
            f"measured stage 1 size {size_bytes} B meets or exceeds iBoot rejection limit {ceiling} B"
        )
    evidence = (
        f"aura {marker} ({target_commit[:8]}) {evidence_note.strip()}; "
        f"build/aura.bin sha256 {sha256_hex}, marker {marker}"
    )
    pinned = constraints.setdefault("pinned_stage1_bytes", {})
    pinned[target_commit] = {
        "bytes": size_bytes,
        "evidence": evidence,
    }
    constraints_path.write_text(json.dumps(constraints, indent=1) + "\n")
    if update_gitlink:
        subprocess.run(
            [
                "git",
                "-C",
                str(repo_root),
                "update-index",
                "--cacheinfo",
                f"160000,{target_commit},aura",
            ],
            check=True,
        )
    return {
        "commit": target_commit,
        "bytes": size_bytes,
        "sha256": sha256_hex,
        "marker": marker,
        "evidence": evidence,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parents[2],
        help="Path to aurora-installer repository root",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("check", help="Verify current aura gitlink has a valid Stage 1 size record")

    p_resolve = sub.add_parser("resolve-tip", help="Compare current aura gitlink to upstream tip")
    p_resolve.add_argument("--remote", default=DEFAULT_REMOTE)
    p_resolve.add_argument("--branch", default="main")

    p_apply = sub.add_parser("apply", help="Record Stage 1 size and optionally update aura gitlink")
    p_apply.add_argument("--target-commit", required=True)
    p_apply.add_argument("--stage1-bin", type=Path, required=True)
    p_apply.add_argument(
        "--evidence-note",
        default="built with RELEASE=1 CHAINLOADING=1 BUILTIN_LOGO=aurora BUILDSTD=1",
    )
    p_apply.add_argument("--update-gitlink", action="store_true")

    args = parser.parse_args(argv)
    if args.command == "check":
        commit, size_bytes = check_constraints(args.repo_root)
        print(f"OK: aura {commit[:8]} recorded at {size_bytes} B")
        return 0
    if args.command == "resolve-tip":
        current = current_submodule_commit(args.repo_root)
        tip = resolve_remote_tip(args.remote, args.branch)
        needs_update = current != tip
        print(f"current={current}")
        print(f"tip={tip}")
        print(f"needs_update={'true' if needs_update else 'false'}")
        return 0
    if args.command == "apply":
        result = apply_update(
            args.repo_root,
            args.target_commit,
            args.stage1_bin,
            args.evidence_note,
            update_gitlink=args.update_gitlink,
        )
        print(json.dumps(result, indent=2))
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
