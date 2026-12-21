# SPDX-License-Identifier: MIT
"""Prepare the ordinary slim Stage 1 for a Mach-O Recovery launcher.

The caller supplies independent release pins and the installed ESP target.
This module never reads the network or a device. The upgrade helper still
checks the installed configuration, version and launcher before staging.
"""

from dataclasses import dataclass
from hashlib import sha256
from io import BytesIO
import json
import struct
import zipfile
import zlib

from . import fill_stage1_config as configuration
from . import macho_boot_object as boot

LIMIT = 64 << 20
MARKER = b"chosen.aurora,aura-stage1-version="


@dataclass(frozen=True)
class Member:
    size: int
    digest: str


@dataclass(frozen=True)
class Release:
    version: str
    commit: str
    archive_digest: str
    raw: Member
    macho: Member


def _read(archive, name, limit, pin=None):
    entry = archive.getinfo(name)
    if entry.file_size > limit or (pin and entry.file_size != pin.size):
        raise ValueError(f"Unexpected size for {name}")
    data = archive.read(entry)
    if len(data) != entry.file_size or (pin and sha256(data).hexdigest() != pin.digest):
        raise ValueError(f"Unverified {name}")
    return data


def _fields(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("Repeated field in BUILD-INFO.json")
    return result


def prepare(archive_bytes, release, esp_uuid, stage2_path):
    """Return configured Mach-O bytes. Never repurpose a configured object."""
    if len(archive_bytes) > LIMIT or sha256(archive_bytes).hexdigest() != release.archive_digest:
        raise ValueError("Unverified Stage 1 archive")
    try:
        with zipfile.ZipFile(BytesIO(archive_bytes)) as archive:
            names = archive.namelist()
            if len(names) != len(set(names)):
                raise ValueError("Repeated archive member")
            info = json.loads(_read(archive, "BUILD-INFO.json", 65536), object_pairs_hook=_fields)
            if (not isinstance(info, dict) or info.get("project") != "aurora-silicon/aura"
                    or info.get("variant") != "stage1" or info.get("commit") != release.commit
                    or info.get("version") != release.version):
                raise ValueError("Stage 1 build does not match the selected release")
            raw = _read(archive, "aura.bin", LIMIT, release.raw)
            macho = _read(archive, "aura-boot.macho", LIMIT, release.macho)
    except (KeyError, zipfile.BadZipFile, RuntimeError, zlib.error) as exc:
        raise ValueError("Cannot read Stage 1 release") from exc

    if not raw or len(raw) % boot.PAGE or boot.wrap(raw) != macho:
        raise ValueError("Expected the matching ordinary Aura Mach-O wrapper")
    version = MARKER + release.version.encode("ascii") + b"\0"
    if not release.version or raw.count(MARKER) != 1 or version not in raw:
        raise ValueError("Stage 1 version does not match the selected release")
    if raw.count(configuration.MAGIC) != 1 or b"AURORA-S1-KEY01\0" in raw:
        raise ValueError("Expected one ordinary Stage 1 configuration block")
    start = raw.index(configuration.MAGIC)
    end = start + configuration.BLOCK_SIZE
    if end > len(raw) - len(b"STACKBOT"):
        raise ValueError("Truncated Stage 1 configuration")
    _, window = struct.unpack_from("<II", raw, start + len(configuration.MAGIC))
    if any(raw[start + len(configuration.MAGIC) + 8:end]):
        raise ValueError("Stage 1 configuration is already populated or damaged")

    # Aura derives both UUIDs and the prelink identifier from the raw bytes.
    configured = configuration.fill(raw, esp_uuid, stage2_path, window)
    return boot.wrap(configured)
