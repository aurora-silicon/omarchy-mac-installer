# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Writes the sealed range recipes the native installer uses to read each
Mac's per-model display calibration tables (System/Library/Display/<model>/)
from the System volume of the restore image of the stub it installs.

Maintenance tool only, like speaker_tuning_recipes.py, radio_firmware_recipes.py,
and isp_ane_recipes.py, whose APFS/AEA recipe format it shares. A recipe holds
byte offsets, sizes and SHA-256 digests, never Apple data.

The stub restore images come from the installer's sealed inspection policy
(NativeInspectionPolicySource.swift). For each covered AEA restore image and
each OS board in its BuildManifest whose System volume carries
System/Library/Display/<Model>/ (following an in-directory symlink such as
J716c -> J716s), this writes one sealed range recipe per canonical target
directory (<build>-<target>.json) and an index (index.json).

    python3 -I macOS/scripts/display_calibration_recipes.py \\
        --output macOS/Sources/AuroraFirmware/Resources/display-calibration \\
        --identity-cache identity.json BUILD=PATH...

Or, reusing already-verified image identities from existing sealed recipes
(radio-firmware / speaker-tuning) over HTTP ranges without a local IPSW:

    python3 -I macOS/scripts/display_calibration_recipes.py \\
        --output macOS/Sources/AuroraFirmware/Resources/display-calibration \\
        --remote --identity-from macOS/Sources/AuroraFirmware/Resources
"""
import argparse
import json
import os
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import isp_ane_recipes as isp_ane  # noqa: E402
import radio_firmware_recipes as radio  # noqa: E402
import speaker_tuning_recipes as common  # noqa: E402

DISPLAY = "System/Library/Display"
BOARD = re.compile(r"\A[a-z][a-z0-9]{0,31}\Z")
FILE_NAME = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z")


def _resolve_in_display(image, path):
    """Resolve `path` under System/Library/Display/ (at most 8 links deep),
    returning (resolved_path, ino, kind)."""
    cur = path
    for _ in range(8):
        hit = image.lookup(cur)
        if hit is None:
            raise common.RecipeError(f"{cur}: dangling link")
        ino, kind = hit
        if kind != 10:
            return cur, ino, kind
        dest = image.vol.readlink(ino)
        parts = cur.rsplit("/", 1)[0].split("/") if not dest.startswith("/") else []
        for piece in dest.split("/"):
            if piece == "..":
                if not parts:
                    raise common.RecipeError(f"{path}: link escapes root")
                parts.pop()
            elif piece not in ("", "."):
                parts.append(piece)
        cur = "/".join(parts)
        if not cur.startswith(DISPLAY + "/"):
            raise common.RecipeError(f"{path}: link leaves {DISPLAY}")
    raise common.RecipeError(f"{path}: link chain too long")


def display_boards(image):
    """Return (boards, canonical_dirs) for every OS board in BuildManifest
    whose System volume carries System/Library/Display/<Model>/.

    `boards` maps DeviceClass (`j716cap`) to lowercase canonical target
    directory (`j716s`). `canonical_dirs` maps lowercase canonical target
    (`j716s`) to the exact on-disk directory name (`J716s`).
    """
    top = image.lookup(DISPLAY)
    if top is None or top[1] != 4:
        return {}, {}
    entries = image.vol.children(top[0])
    by_lower = {}
    for name, info in sorted(entries.items()):
        lower = name.lower()
        if lower in by_lower:
            raise common.RecipeError(f"{image.build}: case collision in {DISPLAY}: {name}")
        by_lower[lower] = (name, info)

    classes = sorted({bi["Info"]["DeviceClass"] for bi in image.manifest["BuildIdentities"]
                      if "OS" in bi.get("Manifest", {})})
    boards = {}
    canonical_dirs = {}
    for device in classes:
        if not device.endswith("ap"):
            continue
        board = device[:-2]
        if not BOARD.match(board):
            continue
        found = by_lower.get(board)
        if found is None:
            continue
        actual_name, _ = found
        resolved_path, dir_ino, kind = _resolve_in_display(image, f"{DISPLAY}/{actual_name}")
        if kind != 4:
            continue
        rel = resolved_path[len(DISPLAY) + 1:]
        if "/" in rel:
            raise common.RecipeError(f"{image.build}: nested target {resolved_path}")
        canonical_key = rel.lower()
        if not BOARD.match(canonical_key):
            raise common.RecipeError(f"{image.build}: invalid canonical dir {rel}")
        # Require at least one admissible regular calibration file.
        files = _dir_file_entries(image, resolved_path, dir_ino)
        if not files:
            continue
        if canonical_key in canonical_dirs and canonical_dirs[canonical_key] != rel:
            raise common.RecipeError(f"{image.build}: conflicting case for {canonical_key}")
        boards[device] = canonical_key
        canonical_dirs[canonical_key] = rel
    return boards, canonical_dirs


def _dir_file_entries(image, dir_path, dir_ino):
    """Return sorted [(source_path, resolved_ino)] for regular files in `dir_path`."""
    out = []
    for name, (child_ino, kind) in sorted(image.vol.children(dir_ino).items()):
        if name.startswith("._"):
            continue
        if not FILE_NAME.match(name):
            raise common.RecipeError(f"{image.build}: unsafe filename {dir_path}/{name}")
        if name == "dven.bin" or name.endswith(".im4p"):
            raise common.RecipeError(f"{image.build}: reserved display filename {dir_path}/{name}")
        full = f"{dir_path}/{name}"
        if kind == 10:
            _, child_ino, kind = _resolve_in_display(image, full)
        if kind == 8:
            out.append((full, child_ino))
        elif kind == 4:
            raise common.RecipeError(f"{image.build}: unexpected subdirectory {full}")
    if len(out) > common.MAX_FILES:
        raise common.RecipeError(f"{dir_path}: {len(out)} files")
    return out


def target_recipe(image, dir_name, identity):
    dir_path = f"{DISPLAY}/{dir_name}"
    hit = image.lookup(dir_path)
    if hit is None or hit[1] != 4:
        raise common.RecipeError(f"{image.build}: missing {dir_path}")
    entries = _dir_file_entries(image, dir_path, hit[0])
    if not entries:
        raise common.RecipeError(f"{image.build}: empty {dir_path}")

    files = []
    for source, ino in entries:
        record, _ = image.file_record(source, source, ino)
        if record["size"] <= 0:
            raise common.RecipeError(f"{image.build}: empty file {source}")
        files.append(record)

    segments = set()
    for f in files:
        for s in f["storage"]:
            for span in s["spans"]:
                segments.update(range(span["offset"] // common.SEGMENT,
                                      (span["offset"] + span["size"] - 1) // common.SEGMENT + 1))
    clusters = sorted({s // common.CLUSTER_WIDTH for s in segments})
    a = image.archive
    a._cluster(clusters[-1])
    headers = []
    for c in clusters:
        off = a.clusters[c][0]
        data = image.src.get(off, common.CLUSTER_HEADER)
        if c == 0:
            prefix = image.src.get(0, a.prefix_size)
            mac = prefix[a.prefix_size - 32:]
        else:
            prev = image.src.get(a.clusters[c - 1][0], common.CLUSTER_HEADER)
            mac = prev[common.CLUSTER_WIDTH * 40:common.CLUSTER_WIDTH * 40 + 32]
        headers.append({"offset": off, "size": common.CLUSTER_HEADER, "sha256": common.sha(data),
                        "cluster": c, "expected_mac": mac.hex()})
    seg = {}
    total = sum(h["size"] for h in headers)
    for s in sorted(segments):
        pos, size = a.clusters[s // common.CLUSTER_WIDTH][1][s % common.CLUSTER_WIDTH][:2]
        seg[str(s)] = {"offset": pos, "size": size, "sha256": common.sha(image.src.get(pos, size))}
        total += size
    if total > common.MAX_RANGE_BYTES:
        raise common.RecipeError(f"{dir_name}: {total} range bytes")
    if hasattr(image, "_read_zip_header"):
        zip_header = image._read_zip_header()
    else:
        zip_header = os.pread(image.fd, image.zip_header_size, image.zip_header_offset)
    prefix = image.src.get(0, a.prefix_size)
    return {
        "schema": 1,
        "source": {"url": image.url, "size_bytes": image.size, "sha256": identity["sha256"]},
        "system_image": {"member": image.member, "size_bytes": image.member_size,
                         "sha256": identity["member_sha256"],
                         "decoded": {"size_bytes": a.size,
                                     "sha256": identity["decoded_sha256"]}},
        "member_offset": image.member_offset,
        "zip_header": {"offset": image.zip_header_offset, "size": image.zip_header_size,
                       "sha256": common.sha(zip_header)},
        "prefix": {"offset": 0, "size": a.prefix_size, "sha256": common.sha(prefix)},
        "headers": headers,
        "segments": seg,
        "files": files,
    }


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--output", required=True)
    ap.add_argument("--identity-cache")
    ap.add_argument("--identity-from", help="Resources directory holding existing verified recipes")
    ap.add_argument("--remote", action="store_true",
                    help="Read pinned IPSWs via HTTP ranges using verified identities")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("images", nargs="*", help="BUILD=LOCAL-PATH (for local mode)")
    args = ap.parse_args(argv)

    sys.path.insert(0, str(common.REPO))
    from asahi_firmware import aea_ro, apfs_ro, remotezip
    common._AEA = aea_ro

    cache = {}
    if args.identity_cache and os.path.exists(args.identity_cache):
        with open(args.identity_cache) as f:
            cache = json.load(f)
    pinned = isp_ane.load_pinned_identities(args.identity_from) if args.identity_from else {}
    local = dict(spec.split("=", 1) for spec in args.images)

    out = pathlib.Path(args.output)
    out.mkdir(parents=True, exist_ok=True)
    index = {"schema": 1, "kind": "aurora-display-calibration-restore-images", "images": []}
    seen_builds = set()
    for url, _models in radio.policy_images():
        build = re.search(r"_([0-9A-Z]+)_Restore\.ipsw\Z", url).group(1)
        if build in seen_builds:
            continue
        seen_builds.add(build)
        if build in local:
            image = common.Image(apfs_ro, aea_ro, local[build], url, build)
            if not image.member.endswith(".aea"):
                continue
            identity = image.identity(cache, args.jobs)
            if args.identity_cache:
                with open(args.identity_cache, "w") as f:
                    json.dump(cache, f, indent=1, sort_keys=True)
        elif args.remote and build in pinned:
            if pinned[build]["url"] != url:
                raise common.RecipeError(f"{build}: pinned URL differs from policy")
            identity = pinned[build]
            image = isp_ane.RemoteImage(apfs_ro, aea_ro, remotezip, url, build, identity)
        else:
            print(f"{build}: no local copy or verified identity, skipped", file=sys.stderr)
            continue
        boards, canonical_dirs = display_boards(image)
        if not boards:
            print(f"{build}: no {DISPLAY} files, skipped", file=sys.stderr)
            continue
        recipes = {}
        for target in sorted(canonical_dirs):
            doc = common.encode(target_recipe(image, canonical_dirs[target], identity))
            name = f"{build}-{target}.json"
            (out / name).write_bytes(doc)
            recipes[target] = common.sha(doc)
            print(f"{name}: {len(doc)} bytes", file=sys.stderr)
        index["images"].append({"build": build, "url": url, "size_bytes": image.size,
                                "sha256": identity["sha256"], "boards": boards,
                                "recipes": recipes})
    (out / "index.json").write_bytes(common.encode(index, pretty=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
