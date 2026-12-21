# SPDX-License-Identifier: MIT
# Copyright (c) 2026 The Aurora Silicon Contributors
"""Writes the sealed range recipes the native installer uses to read each
Mac's camera ANE networks (ispane.afpp) from the System volume of the restore
image of the stub it installs.

Maintenance tool only, like speaker_tuning_recipes.py and
radio_firmware_recipes.py, whose APFS/AEA recipe format it shares. A recipe
holds byte offsets, sizes and SHA-256 digests, never Apple data.

The stub restore images come from the installer's sealed inspection policy
(NativeInspectionPolicySource.swift). For each covered AEA restore image and
each board in its BuildManifest whose System volume carries
System/Library/Isp/afpp/<board>/ispane.afpp, this writes one sealed range
recipe (<build>-<board>.json) and an index (index.json).

    python3 -I macOS/scripts/isp_ane_recipes.py \\
        --output macOS/Sources/AuroraFirmware/Resources/isp-ane \\
        --identity-cache identity.json BUILD=PATH...

Or, reusing already-verified image identities from existing sealed recipes
(radio-firmware / speaker-tuning) over HTTP ranges without a local IPSW:

    python3 -I macOS/scripts/isp_ane_recipes.py \\
        --output macOS/Sources/AuroraFirmware/Resources/isp-ane \\
        --remote --identity-from macOS/Sources/AuroraFirmware/Resources
"""
import argparse
import json
import os
import pathlib
import plistlib
import re
import struct
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import radio_firmware_recipes as radio  # noqa: E402
import speaker_tuning_recipes as common  # noqa: E402

AFPP = "System/Library/Isp/afpp"
AFPP_FILE = "ispane.afpp"
BOARD = re.compile(r"\A[a-z][a-z0-9]{0,31}\Z")


class RemoteImage(common.Image):
    """Range-backed view of a pinned restore image whose whole-file, member,
    and decoded digests are already verified in existing sealed recipes."""

    def __init__(self, apfs, aea, remotezip, url, build, identity):
        self.apfs, self.url, self.build = apfs, url, build
        self.path = None
        self.fd = None
        rz = remotezip.RemoteZip(url)
        self.size = rz.f.size
        if self.size != identity["size_bytes"]:
            raise common.RecipeError(
                f"{build}: size {self.size} != pinned {identity['size_bytes']}")
        bm_member = rz.members.get("BuildManifest.plist")
        if bm_member is None:
            raise common.RecipeError(f"{build}: missing BuildManifest.plist")
        manifest = plistlib.loads(bm_member.read(64 << 20))
        if manifest.get("ProductBuildVersion") != build:
            raise common.RecipeError(
                f"{build}: BuildManifest is {manifest.get('ProductBuildVersion')}")
        self.manifest = manifest
        members = {bi["Manifest"]["OS"]["Info"]["Path"] for bi in manifest["BuildIdentities"]
                   if "OS" in bi.get("Manifest", {})}
        if len(members) != 1:
            raise common.RecipeError(f"{build}: {len(members)} root file systems")
        self.member = members.pop()
        if self.member != identity["member"]:
            raise common.RecipeError(
                f"{build}: member {self.member} != pinned {identity['member']}")
        info = rz.members.get(self.member)
        if info is None or info.method != 0:
            raise common.RecipeError(f"{self.member} is not a stored member")
        self.rng = aea.Ranges(url)
        local = self.rng.get(info.local_off, 30)
        if local[:4] != b"PK\3\4":
            raise common.RecipeError("bad ZIP local header")
        nl, xl = struct.unpack_from("<HH", local, 26)
        self.zip_header_offset = info.local_off
        self.zip_header_size = 30 + nl + xl
        self.member_offset = info.local_off + self.zip_header_size
        self.member_size = info.usize
        if (self.member_offset != identity["member_offset"]
                or self.member_size != identity["member_size"]):
            raise common.RecipeError(f"{build}: member layout differs from pinned identity")
        self._zip_header = self.rng.get(self.zip_header_offset, self.zip_header_size)
        if common.sha(self._zip_header) != identity["zip_header_sha256"]:
            raise common.RecipeError(f"{build}: zip header SHA-256 differs from pinned identity")
        raw_slice = aea.Slice(self.rng, self.member_offset, self.member_size)

        class _CachedSlice:
            def __init__(self, inner):
                self._inner = inner
                self.size = inner.size
                self._cache = {}

            def get(self, off, n):
                key = (off, n)
                hit = self._cache.get(key)
                if hit is not None:
                    return hit
                data = self._inner.get(off, n)
                if len(self._cache) >= 256:
                    self._cache.clear()
                self._cache[key] = data
                return data

        self.src = _CachedSlice(raw_slice)
        self.archive = aea.Archive(self.src, cache=256)
        if self.archive.size != identity["decoded_size_bytes"]:
            raise common.RecipeError(f"{build}: decoded size differs from pinned identity")
        prefix = self.src.get(0, self.archive.prefix_size)
        if common.sha(prefix) != identity["prefix_sha256"]:
            raise common.RecipeError(f"{build}: AEA prefix SHA-256 differs from pinned identity")
        vols = [v for v in apfs.Container(self.archive).volumes() if v.role == apfs.ROLE_SYSTEM]
        if len(vols) != 1:
            raise common.RecipeError(f"{build}: no single System volume")
        self.vol = vols[0]

    def _read_zip_header(self):
        return self._zip_header


def isp_ane_boards(image):
    """{DeviceClass: board} for every OS board in BuildManifest whose System
    volume carries System/Library/Isp/afpp/<board>/ispane.afpp."""
    top = image.lookup(AFPP)
    if top is None or top[1] != 4:
        return {}
    afpp_dirs = image.vol.children(top[0])
    classes = sorted({bi["Info"]["DeviceClass"] for bi in image.manifest["BuildIdentities"]
                      if "OS" in bi.get("Manifest", {})})
    out = {}
    for device in classes:
        if not device.endswith("ap"):
            continue
        board = device[:-2]
        if not BOARD.match(board):
            continue
        entry = afpp_dirs.get(board)
        if entry is None or entry[1] != 4:
            continue
        hit = image.lookup(f"{AFPP}/{board}/{AFPP_FILE}")
        if hit is None or hit[1] != 8:
            continue
        out[device] = board
    return out


def board_recipe(image, board, identity):
    source = f"{AFPP}/{board}/{AFPP_FILE}"
    hit = image.lookup(source)
    if hit is None or hit[1] != 8:
        raise common.RecipeError(f"{image.build}: missing {source}")
    record, _ = image.file_record(source, source, hit[0])
    files = [record]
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
        raise common.RecipeError(f"{board}: {total} range bytes")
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


def load_pinned_identities(resources_dir):
    """Extract verified whole-IPSW, member, and decoded identities from existing
    sealed recipe directories (radio-firmware, speaker-tuning) keyed by build."""
    out = {}
    base = pathlib.Path(resources_dir)
    for sub in ("radio-firmware", "speaker-tuning"):
        folder = base / sub
        if not folder.is_dir():
            continue
        for p in sorted(folder.glob("*.json")):
            if p.name == "index.json":
                continue
            build = p.name.split("-", 1)[0]
            if build in out:
                continue
            doc = json.loads(p.read_bytes())
            out[build] = {
                "url": doc["source"]["url"],
                "size_bytes": doc["source"]["size_bytes"],
                "sha256": doc["source"]["sha256"],
                "member": doc["system_image"]["member"],
                "member_size": doc["system_image"]["size_bytes"],
                "member_sha256": doc["system_image"]["sha256"],
                "decoded_size_bytes": doc["system_image"]["decoded"]["size_bytes"],
                "decoded_sha256": doc["system_image"]["decoded"]["sha256"],
                "member_offset": doc["member_offset"],
                "zip_header_sha256": doc["zip_header"]["sha256"],
                "prefix_sha256": doc["prefix"]["sha256"],
            }
    return out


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
    pinned = load_pinned_identities(args.identity_from) if args.identity_from else {}
    local = dict(spec.split("=", 1) for spec in args.images)

    out = pathlib.Path(args.output)
    out.mkdir(parents=True, exist_ok=True)
    index = {"schema": 1, "kind": "aurora-isp-ane-restore-images", "images": []}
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
            image = RemoteImage(apfs_ro, aea_ro, remotezip, url, build, identity)
        else:
            print(f"{build}: no local copy or verified identity, skipped", file=sys.stderr)
            continue
        boards = isp_ane_boards(image)
        if not boards:
            print(f"{build}: no {AFPP} files, skipped", file=sys.stderr)
            continue
        recipes = {}
        for board in sorted(set(boards.values())):
            doc = common.encode(board_recipe(image, board, identity))
            name = f"{build}-{board}.json"
            (out / name).write_bytes(doc)
            recipes[board] = common.sha(doc)
            print(f"{name}: {len(doc)} bytes", file=sys.stderr)
        index["images"].append({"build": build, "url": url, "size_bytes": image.size,
                                "sha256": identity["sha256"], "boards": boards,
                                "recipes": recipes})
    (out / "index.json").write_bytes(common.encode(index, pretty=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
