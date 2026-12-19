#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify standalone non-Python bootloader, Recovery, and restore-image provenance.

This verifier validates Engine/bootloader-provenance.json fail-closed against
the checked-in non-Python bootloader artifacts (m1n1 branding overlay, Aura
Stage 1 execute-window spec and Swift implementation, macOS 13 native Recovery
layout and import boundary, and the Swift omarchy-restore-image decoder build
record) and cross-checks consistency with Engine/source-lock.json when present
(without ever mutating Engine/source-lock.json).
"""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path, PurePosixPath
import re
import sys

COMMIT = re.compile(r"^[0-9a-f]{40}$")
COMMIT_PREFIX = re.compile(r"^[0-9a-f]{7,40}$")
SHA256 = re.compile(r"^[0-9a-f]{64}$")
HEX_CHIP_ID = re.compile(r"^0x[0-9a-f]{4}$")
SWIFT_RANGE_RE = re.compile(r"0x([0-9A-Fa-f]{4})\.\.\.0x([0-9A-Fa-f]{4})")

REQUIRED_TOP_KEYS = frozenset(
    {
        "schema_version",
        "purpose",
        "m1n1",
        "aura_stage1",
        "recovery_native_layout",
        "restore_image_decoder",
    }
)


def _require_keys(obj: object, expected: set[str] | frozenset[str], label: str) -> dict:
    if not isinstance(obj, dict):
        raise ValueError(f"{label} must be a JSON object")
    if set(obj) != set(expected):
        missing = sorted(set(expected) - set(obj))
        extra = sorted(set(obj) - set(expected))
        raise ValueError(f"{label} keys mismatch (missing={missing}, extra={extra})")
    return obj


def _require_pos_int(value: object, label: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
        raise ValueError(f"{label} must be a positive integer")
    return value


def _require_safe_relpath(raw: object, label: str) -> str:
    if (
        not isinstance(raw, str)
        or not raw
        or raw.startswith("/")
        or raw.endswith("/")
        or "\\" in raw
        or "\x00" in raw
    ):
        raise ValueError(f"invalid relative path for {label}: {raw!r}")
    parts = PurePosixPath(raw).parts
    if not parts or any(part in ("", ".", "..") for part in parts):
        raise ValueError(f"unsafe path traversal for {label}: {raw!r}")
    return raw


def _require_sha256(value: object, label: str) -> str:
    if not isinstance(value, str) or SHA256.fullmatch(value) is None:
        raise ValueError(f"invalid SHA-256 digest for {label}")
    return value


def _require_commit(value: object, label: str) -> str:
    if not isinstance(value, str) or COMMIT.fullmatch(value) is None:
        raise ValueError(f"invalid 40-char git commit for {label}")
    return value


def _verify_pinned_file(
    repo_root: Path,
    record: dict,
    label: str,
    *,
    expected_path: str | None = None,
) -> bytes:
    rel = _require_safe_relpath(record.get("path"), f"{label}.path")
    if expected_path is not None and rel != expected_path:
        raise ValueError(f"unexpected path for {label}: expected {expected_path!r}, got {rel!r}")
    expected_size = _require_pos_int(record.get("size_bytes"), f"{label}.size_bytes")
    expected_sha = _require_sha256(record.get("sha256"), f"{label}.sha256")
    current = repo_root
    for part in PurePosixPath(rel).parts:
        current = current / part
        if current.is_symlink():
            raise ValueError(f"pinned {label} must not traverse a symlink: {rel}")
    path = repo_root / rel
    if not path.is_file():
        raise ValueError(f"pinned {label} must be a regular non-symlink file: {rel}")
    resolved_root = repo_root.resolve(strict=True)
    resolved_file = path.resolve(strict=True)
    if not resolved_file.is_relative_to(resolved_root):
        raise ValueError(f"pinned {label} escapes repository root: {rel}")
    data = path.read_bytes()
    if len(data) != expected_size:
        raise ValueError(
            f"{label} size mismatch for {rel}: expected {expected_size}, got {len(data)}"
        )
    actual_sha = hashlib.sha256(data).hexdigest()
    if actual_sha != expected_sha:
        raise ValueError(
            f"{label} SHA-256 mismatch for {rel}: expected {expected_sha}, got {actual_sha}"
        )
    return data


def _verify_m1n1(repo_root: Path, section: dict) -> None:
    _require_keys(
        section,
        {"upstream_repository", "upstream_commit", "artwork_submodules", "branding_overlay", "uefi_source"},
        "m1n1",
    )
    if section["upstream_repository"] != "https://github.com/AsahiLinux/m1n1.git":
        raise ValueError("unexpected m1n1 upstream repository")
    _require_commit(section["upstream_commit"], "m1n1.upstream_commit")

    artwork = _require_keys(section["artwork_submodules"], {"m1n1/artwork", "artwork"}, "m1n1.artwork_submodules")
    for key, sub in artwork.items():
        _require_keys(sub, {"repository", "commit"}, f"m1n1.artwork_submodules.{key}")
        if sub["repository"] != "https://github.com/AsahiLinux/artwork.git":
            raise ValueError(f"unexpected artwork repository for {key}")
        _require_commit(sub["commit"], f"m1n1.artwork_submodules.{key}.commit")

    overlay = section["branding_overlay"]
    if not isinstance(overlay, list) or len(overlay) != 3:
        raise ValueError("m1n1.branding_overlay must contain exactly 3 bootlogo records")
    seen_dests: set[str] = set()
    for idx, item in enumerate(overlay):
        rec = _require_keys(
            item,
            {"path", "destination", "size_bytes", "sha256"},
            f"m1n1.branding_overlay[{idx}]",
        )
        dest = _require_safe_relpath(rec["destination"], f"m1n1.branding_overlay[{idx}].destination")
        if dest in seen_dests:
            raise ValueError(f"duplicate m1n1 branding destination: {dest}")
        seen_dests.add(dest)
        _verify_pinned_file(repo_root, rec, f"m1n1.branding_overlay[{idx}]")
    if seen_dests != {
        "m1n1/data/bootlogo_48.bin",
        "m1n1/data/bootlogo_128.bin",
        "m1n1/data/bootlogo_256.bin",
    }:
        raise ValueError("m1n1.branding_overlay destinations differ from expected bootlogo set")

    uefi = _require_keys(
        section["uefi_source"],
        {"filename", "url", "size_bytes", "sha256", "contents", "firmware_copy_is_installer_managed"},
        "m1n1.uefi_source",
    )
    if not isinstance(uefi["filename"], str) or not uefi["filename"].endswith(".zip"):
        raise ValueError("invalid m1n1.uefi_source.filename")
    if not isinstance(uefi["url"], str) or not uefi["url"].startswith("https://"):
        raise ValueError("invalid m1n1.uefi_source.url")
    _require_pos_int(uefi["size_bytes"], "m1n1.uefi_source.size_bytes")
    _require_sha256(uefi["sha256"], "m1n1.uefi_source.sha256")
    if uefi["contents"] != ["esp/m1n1/boot.bin"]:
        raise ValueError("unexpected m1n1.uefi_source.contents")
    if uefi["firmware_copy_is_installer_managed"] is not True:
        raise ValueError("m1n1.uefi_source.firmware_copy_is_installer_managed must be true")


def _verify_aura_stage1(repo_root: Path, section: dict) -> None:
    _require_keys(
        section,
        {
            "upstream_reference",
            "config_magic",
            "stage1_payloads",
            "stage2_paths",
            "execute_window_spec",
            "swift_implementation",
        },
        "aura_stage1",
    )
    ref = _require_keys(
        section["upstream_reference"],
        {"repository", "commit_prefix", "license"},
        "aura_stage1.upstream_reference",
    )
    if ref["repository"] != "https://github.com/aurora-silicon/aurora-installer":
        raise ValueError("unexpected aura_stage1 upstream repository")
    if not isinstance(ref["commit_prefix"], str) or COMMIT_PREFIX.fullmatch(ref["commit_prefix"]) is None:
        raise ValueError("invalid aura_stage1 upstream commit prefix")
    if ref["license"] != "MIT":
        raise ValueError("unexpected aura_stage1 license")
    if section["config_magic"] != "AURORA-S1-CFG01":
        raise ValueError("unexpected aura_stage1 config_magic")

    payloads = _require_keys(section["stage1_payloads"], {"raw", "macho"}, "aura_stage1.stage1_payloads")
    if payloads["raw"] != "raw/aura-raw.bin" or payloads["macho"] != "macho/aura-boot.macho":
        raise ValueError("unexpected aura_stage1 stage1_payloads")

    stage2 = _require_keys(section["stage2_paths"], {"standard", "confined"}, "aura_stage1.stage2_paths")
    if stage2["standard"] != "m1n1/boot.bin" or stage2["confined"] != "m1n1/boot-ctxr.bin":
        raise ValueError("unexpected aura_stage1 stage2_paths")

    spec_rec = _require_keys(
        section["execute_window_spec"],
        {"path", "size_bytes", "sha256", "chip_id_ranges"},
        "aura_stage1.execute_window_spec",
    )
    spec_bytes = _verify_pinned_file(
        repo_root,
        spec_rec,
        "aura_stage1.execute_window_spec",
        expected_path="scripts/stage1-execute-window.json",
    )
    spec_doc = json.loads(spec_bytes.decode("utf-8"))
    if spec_doc.get("schema_version") != 1:
        raise ValueError("unexpected stage1-execute-window.json schema_version")
    if spec_doc.get("chip_id_ranges") != spec_rec["chip_id_ranges"]:
        raise ValueError("execute_window_spec chip_id_ranges disagree with scripts/stage1-execute-window.json")
    expected_pairs: list[tuple[int, int]] = []
    for idx, entry in enumerate(spec_rec["chip_id_ranges"]):
        _require_keys(entry, {"family", "first", "last"}, f"chip_id_ranges[{idx}]")
        if HEX_CHIP_ID.fullmatch(str(entry["first"])) is None or HEX_CHIP_ID.fullmatch(str(entry["last"])) is None:
            raise ValueError(f"invalid hex chip ID range at chip_id_ranges[{idx}]")
        lo, hi = int(entry["first"], 16), int(entry["last"], 16)
        if lo >= hi:
            raise ValueError(f"inverted chip ID range at chip_id_ranges[{idx}]")
        expected_pairs.append((lo, hi))

    swift_rec = _require_keys(
        section["swift_implementation"],
        {"path", "size_bytes", "sha256"},
        "aura_stage1.swift_implementation",
    )
    swift_text = _verify_pinned_file(
        repo_root,
        swift_rec,
        "aura_stage1.swift_implementation",
        expected_path="Recovery/Sources/Account/AuraStage1.swift",
    ).decode("utf-8")
    if section["config_magic"] not in swift_text:
        raise ValueError("AuraStage1.swift missing expected config_magic")
    observed_pairs = [
        (int(lo, 16), int(hi, 16))
        for lo, hi in SWIFT_RANGE_RE.findall(swift_text)
    ]
    if observed_pairs != expected_pairs:
        raise ValueError(
            f"AuraStage1.swift executeWindowChipIDs {observed_pairs} differ from execute_window_spec {expected_pairs}"
        )


def _verify_recovery_layout(repo_root: Path, section: dict) -> None:
    _require_keys(
        section,
        {
            "minimum_macos",
            "package_manifest",
            "build_script",
            "install_data_inventory",
            "native_authorization_dir",
            "forbidden_account_core_imports",
            "bundle_layout",
        },
        "recovery_native_layout",
    )
    if section["minimum_macos"] != "13.0":
        raise ValueError("recovery_native_layout.minimum_macos must stay 13.0")

    pkg_rec = _require_keys(
        section["package_manifest"], {"path", "size_bytes", "sha256"}, "recovery_native_layout.package_manifest"
    )
    pkg_text = _verify_pinned_file(
        repo_root,
        pkg_rec,
        "recovery_native_layout.package_manifest",
        expected_path="Recovery/Package.swift",
    ).decode("utf-8")
    if ".macOS(.v13)" not in pkg_text:
        raise ValueError("Recovery/Package.swift must declare .macOS(.v13) platform compatibility")

    build_rec = _require_keys(
        section["build_script"], {"path", "size_bytes", "sha256"}, "recovery_native_layout.build_script"
    )
    build_text = _verify_pinned_file(
        repo_root,
        build_rec,
        "recovery_native_layout.build_script",
        expected_path="Recovery/build-app.sh",
    ).decode("utf-8")

    inv_rec = _require_keys(
        section["install_data_inventory"],
        {"path", "size_bytes", "sha256"},
        "recovery_native_layout.install_data_inventory",
    )
    _verify_pinned_file(
        repo_root,
        inv_rec,
        "recovery_native_layout.install_data_inventory",
        expected_path="Recovery/Sources/Account/RecoveryInstallData.swift",
    )

    native_rel = _require_safe_relpath(
        section["native_authorization_dir"], "recovery_native_layout.native_authorization_dir"
    )
    native_dir = repo_root / native_rel
    if native_dir.is_symlink() or not native_dir.is_dir():
        raise ValueError(f"native authorization directory missing or symlink: {native_rel}")
    c_files = [p for p in native_dir.iterdir() if not p.is_symlink() and p.suffix == ".c"]
    if not c_files:
        raise ValueError(f"native authorization directory has no C sources: {native_rel}")

    forbidden = section["forbidden_account_core_imports"]
    if not isinstance(forbidden, list) or not forbidden or not all(isinstance(x, str) and x for x in forbidden):
        raise ValueError("invalid forbidden_account_core_imports")
    account_dir = repo_root / "Recovery/Sources/Account"
    if account_dir.is_symlink() or not account_dir.is_dir():
        raise ValueError("Recovery/Sources/Account directory missing")
    for swift_file in sorted(account_dir.glob("*.swift")):
        if swift_file.is_symlink():
            raise ValueError(f"symlink forbidden in Recovery/Sources/Account: {swift_file}")
        text = swift_file.read_text(encoding="utf-8")
        for mod in forbidden:
            if re.search(rf"^\s*import\s+{re.escape(mod)}\b", text, re.MULTILINE):
                raise ValueError(
                    f"macOS 13 RecoveryAccountCore forbids importing {mod} ({swift_file.name})"
                )

    layout = _require_keys(
        section["bundle_layout"],
        {"app_name", "required_relative_files"},
        "recovery_native_layout.bundle_layout",
    )
    if layout["app_name"] != "Omarchy Installer.app":
        raise ValueError("unexpected Recovery app_name")
    req_files = layout["required_relative_files"]
    if not isinstance(req_files, list) or not req_files:
        raise ValueError("invalid required_relative_files")
    for rel_file in req_files:
        safe = _require_safe_relpath(rel_file, "recovery_native_layout.bundle_layout.required_relative_files")
        if safe not in build_text:
            raise ValueError(f"Recovery/build-app.sh does not reference required bundle file: {safe}")


def _verify_restore_image_decoder(repo_root: Path, section: dict) -> None:
    _require_keys(
        section,
        {
            "source",
            "reference_repository",
            "reference_commit",
            "target",
            "binary",
            "range_recipe_fixture",
        },
        "restore_image_decoder",
    )
    source = _require_keys(
        section["source"],
        {"repository", "commit", "path", "build_record"},
        "restore_image_decoder.source",
    )
    if source["repository"] != "https://github.com/aurora-silicon/omarchy-mac":
        raise ValueError("unexpected restore_image_decoder.source.repository")
    _require_commit(source["commit"], "restore_image_decoder.source.commit")
    if source["path"] != "Engine/RestoreImage" or source["build_record"] != "RestoreImage/build-record.json":
        raise ValueError("unexpected restore_image_decoder.source path or build_record")

    if section["reference_repository"] != "https://github.com/erykwieliczko/macos-firmware-extract":
        raise ValueError("unexpected restore_image_decoder.reference_repository")
    _require_commit(section["reference_commit"], "restore_image_decoder.reference_commit")
    if section["target"] != "arm64-apple-macosx14.0":
        raise ValueError("unexpected restore_image_decoder.target")

    binary_rec = _require_keys(
        section["binary"], {"path", "size_bytes", "sha256"}, "restore_image_decoder.binary"
    )
    _verify_pinned_file(
        repo_root,
        binary_rec,
        "restore_image_decoder.binary",
        expected_path="Engine/RestoreImage/bin/omarchy-restore-image",
    )

    recipe_rec = _require_keys(
        section["range_recipe_fixture"],
        {"path", "size_bytes", "sha256"},
        "restore_image_decoder.range_recipe_fixture",
    )
    _verify_pinned_file(
        repo_root,
        recipe_rec,
        "restore_image_decoder.range_recipe_fixture",
        expected_path="Engine/RestoreImage/Tests/RestoreImageCoreTests/Fixtures/j700-25G83-ranges.json",
    )

    # Delegate full source+binary verification to Engine/verify-restore-image.py
    engine_root = repo_root / "Engine"
    verifier_path = engine_root / "verify-restore-image.py"
    if verifier_path.is_symlink() or not verifier_path.is_file():
        raise ValueError("Engine/verify-restore-image.py missing")
    spec = importlib.util.spec_from_file_location("verify_restore_image_mod", verifier_path)
    if spec is None or spec.loader is None:
        raise ValueError("unable to load Engine/verify-restore-image.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    build_rec = module.record(engine_root)
    module.verify(engine_root)

    if build_rec.get("reference_repository") != section["reference_repository"]:
        raise ValueError("restore_image_decoder reference_repository disagrees with build-record.json")
    if build_rec.get("reference_commit") != section["reference_commit"]:
        raise ValueError("restore_image_decoder reference_commit disagrees with build-record.json")
    if build_rec.get("target") != section["target"]:
        raise ValueError("restore_image_decoder target disagrees with build-record.json")
    if build_rec.get("binary_size") != binary_rec["size_bytes"] or build_rec.get("binary_sha256") != binary_rec["sha256"]:
        raise ValueError("restore_image_decoder binary disagrees with build-record.json")


def _verify_source_lock_consistency(provenance: dict, source_lock: dict) -> None:
    """Cross-verify non-Python bootloader metadata against Engine/source-lock.json."""
    upstream_subs = source_lock.get("upstream_installer", {}).get("submodules", [])
    m1n1_sub = next((s for s in upstream_subs if s.get("name") == "m1n1"), None)
    artwork_sub = next((s for s in upstream_subs if s.get("name") == "artwork"), None)
    if m1n1_sub is None or artwork_sub is None:
        raise ValueError("source-lock.json missing expected m1n1 or artwork submodules")
    m1n1_art = next((s for s in m1n1_sub.get("submodules", []) if s.get("name") == "artwork"), None)
    if m1n1_art is None:
        raise ValueError("source-lock.json missing nested m1n1/artwork submodule")

    m1n1 = provenance["m1n1"]
    if (
        m1n1["upstream_repository"] != m1n1_sub.get("repository")
        or m1n1["upstream_commit"] != m1n1_sub.get("commit")
    ):
        raise ValueError("m1n1 upstream provenance disagrees with Engine/source-lock.json")
    if (
        m1n1["artwork_submodules"]["m1n1/artwork"]["commit"] != m1n1_art.get("commit")
        or m1n1["artwork_submodules"]["artwork"]["commit"] != artwork_sub.get("commit")
    ):
        raise ValueError("artwork submodule provenance disagrees with Engine/source-lock.json")

    overlay_files = {
        item.get("destination"): item
        for item in source_lock.get("downstream_overlay", {}).get("files", [])
        if isinstance(item, dict)
    }
    for logo in m1n1["branding_overlay"]:
        lock_item = overlay_files.get(logo["destination"])
        if lock_item is None:
            raise ValueError(f"source-lock.json missing branding file {logo['destination']}")
        expected_lock_path = logo["path"].removeprefix("Engine/")
        if (
            lock_item.get("path") != expected_lock_path
            or lock_item.get("size_bytes") != logo["size_bytes"]
            or lock_item.get("sha256") != logo["sha256"]
        ):
            raise ValueError(
                f"m1n1 branding overlay {logo['destination']} disagrees with Engine/source-lock.json"
            )

    if m1n1["uefi_source"] != source_lock.get("full_os_payload", {}).get("uefi_source"):
        raise ValueError("m1n1.uefi_source disagrees with Engine/source-lock.json")

    if provenance["restore_image_decoder"]["source"] != source_lock.get("restore_image_source"):
        raise ValueError("restore_image_decoder.source disagrees with Engine/source-lock.json")

    recipe_rel = provenance["restore_image_decoder"]["range_recipe_fixture"]["path"].removeprefix("Engine/")
    recipe_lock = next(
        (
            item
            for item in source_lock.get("build_recipe", [])
            if isinstance(item, dict) and item.get("path") == recipe_rel
        ),
        None,
    )
    if recipe_lock is None or recipe_lock.get("sha256") != provenance["restore_image_decoder"]["range_recipe_fixture"]["sha256"]:
        raise ValueError("range_recipe_fixture digest disagrees with Engine/source-lock.json")


def verify(
    repo_root: Path,
    *,
    provenance_path: Path | None = None,
    source_lock_path: Path | None = None,
    require_source_lock: bool = True,
) -> dict:
    prov_path = provenance_path or (repo_root / "Engine/bootloader-provenance.json")
    if prov_path.is_symlink() or not prov_path.is_file():
        raise ValueError(f"bootloader provenance file missing or symlink: {prov_path}")
    provenance = json.loads(prov_path.read_text(encoding="utf-8"))
    _require_keys(provenance, REQUIRED_TOP_KEYS, "bootloader-provenance.json")
    if provenance["schema_version"] != 1:
        raise ValueError("unsupported bootloader-provenance.json schema_version")
    if not isinstance(provenance["purpose"], str) or not provenance["purpose"].strip():
        raise ValueError("bootloader-provenance.json purpose must be non-empty")

    _verify_m1n1(repo_root, provenance["m1n1"])
    _verify_aura_stage1(repo_root, provenance["aura_stage1"])
    _verify_recovery_layout(repo_root, provenance["recovery_native_layout"])
    _verify_restore_image_decoder(repo_root, provenance["restore_image_decoder"])

    lock_path = source_lock_path or (repo_root / "Engine/source-lock.json")
    if lock_path.exists() or require_source_lock:
        if lock_path.is_symlink() or not lock_path.is_file():
            raise ValueError(f"Engine/source-lock.json missing or symlink: {lock_path}")
        source_lock = json.loads(lock_path.read_text(encoding="utf-8"))
        _verify_source_lock_consistency(provenance, source_lock)

    return provenance


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parents[1],
        help="Repository root directory",
    )
    parser.add_argument(
        "--provenance",
        type=Path,
        default=None,
        help="Path to bootloader-provenance.json",
    )
    parser.add_argument(
        "--source-lock",
        type=Path,
        default=None,
        help="Path to legacy Engine/source-lock.json for cross-consistency verification",
    )
    parser.add_argument(
        "--without-source-lock",
        action="store_true",
        help="Skip cross-consistency check against Engine/source-lock.json when absent",
    )
    args = parser.parse_args(argv)
    try:
        verify(
            args.repo_root.resolve(),
            provenance_path=args.provenance,
            source_lock_path=args.source_lock,
            require_source_lock=not args.without_source_lock,
        )
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f"verify-bootloader-provenance: {error}", file=sys.stderr)
        return 1
    print("Bootloader, Recovery, and restore-image provenance verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
