#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Check installed firmware archives against an independently prepared inventory."""

import argparse
import hashlib
import json
import re
import tarfile
from pathlib import Path, PurePosixPath


COMPLETE_SCOPES = {
    "local": re.compile(r"com\.apple\.factorydata/.+", re.DOTALL),
    "vendor": re.compile(r"apple/isp_[^/]*\.dat"),
}


def unique_map(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate inventory key")
    return result


def check_archive(path, expected, kind, complete):
    if not isinstance(expected, dict) or not expected:
        raise ValueError("each archive needs an expected file inventory")
    scope = COMPLETE_SCOPES[kind] if complete else None
    if scope and not any(scope.fullmatch(name) for name in expected):
        raise ValueError("missing source inventory")
    if any(not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest)
           for digest in expected.values()):
        raise ValueError("expected SHA-256 digests must be lowercase hex")
    seen = set()
    verified_files = set()
    extra = differing = invalid = 0
    with tarfile.open(path, "r:*") as archive:
        for member in archive:
            name = str(PurePosixPath(member.name))
            if name not in expected:
                if scope and not member.isdir() and scope.fullmatch(name):
                    extra += 1
                continue
            if name in seen:
                invalid += 1
            elif member.isfile() and member.size > 0:
                with archive.extractfile(member) as stream:
                    if hashlib.file_digest(stream, "sha256").hexdigest() != expected[name]:
                        differing += 1
                    else:
                        verified_files.add(name)
            elif kind == "vendor" and member.islnk() and member.size == 0:
                # FirmwarePackageBuilder deduplicates identical outputs with
                # direct links to earlier files. Never follow archive links.
                target = member.linkname
                if target not in verified_files or expected[target] != expected[name]:
                    invalid += 1
            else:
                invalid += 1
            seen.add(name)
    return len(expected.keys() - seen), extra, differing, invalid


def local_archive(esp):
    """Return the ESP's all_firmware.tar.gz path: prefer aurora/, fall back to legacy asahi/."""
    aurora = esp / "aurora/all_firmware.tar.gz"
    if aurora.is_file():
        return aurora
    # LEGACY-ASAHI(2027-02-28): older installs keep all_firmware.tar.gz under asahi/.
    return esp / "asahi/all_firmware.tar.gz"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--complete-factory-isp", action="store_true",
                        help="require complete FactoryData and ISP setfile maps and reject extras")
    parser.add_argument("inventory", type=Path)
    parser.add_argument("esp", type=Path, help="read-only root of the installed ESP")
    args = parser.parse_args()
    archives = {
        "local": local_archive(args.esp),
        "vendor": args.esp / "vendorfw/firmware.tar",
    }
    try:
        inventory = json.loads(args.inventory.read_text(), object_pairs_hook=unique_map)
        if not isinstance(inventory, dict) or inventory.keys() != archives.keys():
            raise ValueError("inventory requires local and vendor file maps")
    except (OSError, ValueError):
        parser.exit(1, "Could not read a valid firmware inventory.\n")

    failed = False
    for kind, archive_path in archives.items():
        try:
            missing, extra, differing, invalid = check_archive(
                archive_path, inventory[kind], kind, args.complete_factory_isp,
            )
        except (OSError, EOFError, tarfile.TarError, ValueError):
            print(f"{kind}: invalid inventory or unreadable archive")
            failed = True
            continue
        summary = f"{kind}: {len(inventory[kind])} expected, {missing} missing"
        if args.complete_factory_isp:
            print(f"{summary}, {extra} extra, {differing} differing, {invalid} invalid")
        else:
            print(f"{summary}, {invalid + differing} invalid")
        failed |= bool(missing or extra or differing or invalid)
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
