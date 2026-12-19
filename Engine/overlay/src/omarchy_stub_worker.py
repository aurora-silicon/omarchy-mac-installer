# SPDX-License-Identifier: MIT
"""Standalone macOS APFS stub and firmware collection worker.

This worker isolates upstream Asahi stub construction and peripheral firmware
collection behind a narrow, versioned JSON-in / JSON-out CLI seam. It is
strictly decoupled from the legacy Python control plane (`main.py`,
`omarchy_runtime.py`, `omarchy_planner.py`, `omarchy_execution.py`,
`omarchy_contract.py`, `omarchy_stage1.py`, `omarchy_image.py`,
`omarchy_recovery.py`, and `omarchy_asahi.py`).
"""

from __future__ import annotations

import argparse
import contextlib
from dataclasses import dataclass
import hashlib
import json
import logging
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import uuid

import omarchy_als
import omarchy_apple_aea
import omarchy_isp
import omarchy_mesa
import omarchy_mt7932
import omarchy_mt7932_policy
import omarchy_wifi

SCHEMA_VERSION = 1

PARTITION_PATTERN = re.compile(r"^disk[0-9]+s[0-9]+$")
DISK_PATTERN = re.compile(r"^disk[0-9]+$")
UUID_PATTERN = re.compile(r"^[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$")
DEVICE_CLASS_PATTERN = re.compile(r"^[a-z][a-z0-9]{1,31}$")
MACHINE_OWNER_PATTERN = re.compile(r"^[A-Za-z0-9._-]{1,255}$")
IPSW_VERSION_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._ -]{0,63}$")

RESTORE_BUNDLE_PATH = "./Restore"
AEA_MAGIC = b"AEA1"
CPIO_NEWC_MAGIC = b"070701"
CPIO_TRAILER = b"TRAILER!!!"

DISKUTIL_LIST_RETRY_ATTEMPTS = 10
DISKUTIL_LIST_RETRY_DELAY_SECONDS = 0.5
MAX_REQUEST_BYTES = 1 << 20
MAX_ERROR_MESSAGE_CHARS = 512
MAX_WARNING_MESSAGE_CHARS = 256
MAX_WARNINGS = 32

# The rebuilt root key is device-private. Keep collecting it disabled until
# both the firmware writer and installed system enforce root-only 0600 storage.
COLLECT_NEO_ROOT_KEY = False

REQUIRED_VENDORFW_FILES = (
    "vendorfw/firmware.tar",
    "vendorfw/firmware.cpio",
    "vendorfw/manifest.txt",
)
OPTIONAL_ASMEDIA_FILE = "vendorfw/u-boot/asmedia/asm2214a-apple.bin"
FALLBACK_ARCHIVE_OUTPUT = "asahi/all_firmware.tar.gz"
VALID_NEO_PERIPHERALS = frozenset({"radio", "touch-id"})
NEO_REQUIRED_ISP_SENSORS = ("1921_01XX", "1922_02XX", "1925_03XX")

_IGNORED_CONSOLE_USERS = frozenset({"", "_mbsetupuser", "loginwindow", "unknown"})
_UPSTREAM_H13_ARCHIVE_ARGS = ["-C", "../../usr/sbin", "appleh13camerad"]

# macOS root compatibility symlinks that appear in standard paths such as
# /var/folders/... and /tmp/...
_ALLOWED_SYSTEM_SYMLINKS = {
    "/var": "private/var",
    "/tmp": "private/tmp",
    "/etc": "private/etc",
}

ALLOWED_REQUEST_KEYS = frozenset(
    {
        "schema_version",
        "target_partition",
        "source_os_vgid",
        "ipsw",
        "work_dir",
        "output_dir",
        "collect_firmware",
        "required_neo_peripherals",
        "device_class",
        "expected_disk",
        "expected_partition_uuid",
        "assets_dir",
        "include_installer_data",
    }
)
REQUIRED_REQUEST_KEYS = frozenset(
    {
        "schema_version",
        "target_partition",
        "source_os_vgid",
        "ipsw",
        "work_dir",
        "output_dir",
    }
)
ALLOWED_IPSW_KEYS = frozenset({"version", "url"})

_ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")
_SECRET_PATTERNS = (
    re.compile(
        r"(?i)\b(password|passwd|passphrase|secret|token|authorization)\s*([:=])\s*\S+"
    ),
    re.compile(r"(?i)(--stdinpass|--password|-p)\s+\S+"),
)


class StubWorkerError(RuntimeError):
    """Structured fail-closed worker error with bounded code and message."""

    def __init__(self, code: str, message: str):
        self.code = code
        self.safe_message = sanitize_message(message, MAX_ERROR_MESSAGE_CHARS)
        super().__init__(self.safe_message)


class InvalidRequestError(StubWorkerError):
    """Raised when CLI arguments or the JSON request fail strict validation."""

    def __init__(self, message: str, code: str = "invalid_request"):
        super().__init__(code, message)


@dataclass(frozen=True)
class IPSWSpec:
    version: str
    url: str


@dataclass(frozen=True)
class WorkerRequest:
    schema_version: int
    target_partition: str
    source_os_vgid: str
    ipsw: IPSWSpec
    work_dir: Path
    output_dir: Path
    collect_firmware: bool = True
    required_neo_peripherals: tuple[str, ...] = ()
    device_class: str | None = None
    expected_disk: str | None = None
    expected_partition_uuid: str | None = None
    assets_dir: Path | None = None
    include_installer_data: bool = True


@dataclass(frozen=True)
class UpstreamModules:
    asahi_firmware: object
    diskutil: object
    stub: object
    system: object
    util: object


def _load_upstream_modules() -> UpstreamModules:
    """Load only the narrow upstream stub/firmware runtime modules."""
    import asahi_firmware
    import diskutil
    import stub
    import system
    import util

    if not hasattr(asahi_firmware, "core"):
        import asahi_firmware.core  # noqa: F401
    if not hasattr(asahi_firmware, "isp"):
        try:
            import asahi_firmware.isp  # noqa: F401
        except ModuleNotFoundError:
            pass
    if not hasattr(asahi_firmware, "wifi"):
        try:
            import asahi_firmware.wifi  # noqa: F401
        except ModuleNotFoundError:
            pass
    if not hasattr(asahi_firmware, "multitouch"):
        try:
            import asahi_firmware.multitouch  # noqa: F401
        except ModuleNotFoundError:
            pass
    return UpstreamModules(
        asahi_firmware=asahi_firmware,
        diskutil=diskutil,
        stub=stub,
        system=system,
        util=util,
    )


def sanitize_message(message: object, limit: int = MAX_ERROR_MESSAGE_CHARS) -> str:
    """Return a single-line, redacted, length-bounded diagnostic message."""
    text = str(message)
    text = _ANSI_ESCAPE_RE.sub("", text)
    text = re.sub(r"[\x00-\x1f\x7f]+", " ", text)
    text = " ".join(text.split())
    text = _SECRET_PATTERNS[0].sub(r"\1\2[REDACTED]", text)
    text = _SECRET_PATTERNS[1].sub(r"\1 [REDACTED]", text)
    if len(text) > limit:
        text = text[: max(0, limit - 3)].rstrip() + "..."
    return text or "unknown worker error"


def _record_warning(warnings: list[dict[str, str]], code: str, message: str) -> None:
    if len(warnings) >= MAX_WARNINGS:
        return
    warnings.append(
        {
            "code": code,
            "message": sanitize_message(message, MAX_WARNING_MESSAGE_CHARS),
        }
    )


def _sha256_file(path: Path) -> tuple[int, str]:
    hasher = hashlib.sha256()
    total = 0
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise StubWorkerError("invalid_output", f"expected regular file: {path.name}")
        with os.fdopen(fd, "rb", closefd=False) as stream:
            while True:
                chunk = stream.read(1024 * 1024)
                if not chunk:
                    break
                hasher.update(chunk)
                total += len(chunk)
    finally:
        os.close(fd)
    return total, hasher.hexdigest()


def _validate_raw_path_string(raw: object, field_name: str, *, require_absolute: bool = True) -> str:
    if not isinstance(raw, str) or not raw:
        raise InvalidRequestError(f"{field_name} must be a non-empty path string")
    if "\x00" in raw or any(ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        raise InvalidRequestError(f"{field_name} contains invalid control characters")
    if "\\" in raw:
        raise InvalidRequestError(f"{field_name} contains unsupported path separator")
    posix = PurePosixPath(raw)
    if require_absolute and not posix.is_absolute():
        raise InvalidRequestError(f"{field_name} must be an absolute path")
    if ".." in posix.parts:
        raise InvalidRequestError(f"{field_name} must not contain path traversal")
    return raw


def _reject_symlink_ancestors(path: Path, field_name: str, *, leaf_must_exist: bool) -> None:
    """Walk every path component from root and reject non-system symlinks."""
    raw = str(path)
    if not path.is_absolute():
        path = Path(os.path.abspath(raw))
    current = Path(path.anchor)
    parts = path.parts[1:]
    for idx, part in enumerate(parts):
        if part in ("", "."):
            continue
        if part == "..":
            raise InvalidRequestError(f"{field_name} must not contain path traversal")
        current = current / part
        is_leaf = idx == len(parts) - 1
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            if is_leaf and not leaf_must_exist:
                return
            raise InvalidRequestError(f"{field_name} does not exist") from None
        except OSError as error:
            raise InvalidRequestError(f"{field_name} cannot be inspected: {error}") from error
        if stat.S_ISLNK(info.st_mode):
            if is_leaf:
                raise InvalidRequestError(f"{field_name} must not be a symbolic link")
            allowed_target = _ALLOWED_SYSTEM_SYMLINKS.get(str(current))
            try:
                actual_target = os.readlink(current)
            except OSError as error:
                raise InvalidRequestError(f"{field_name} symlink cannot be read: {error}") from error
            if allowed_target is None or actual_target != allowed_target:
                raise InvalidRequestError(f"{field_name} traverses a symbolic link")


def _validate_private_directory(raw: object, field_name: str, *, require_private_owner: bool = True) -> Path:
    path_str = _validate_raw_path_string(raw, field_name, require_absolute=True)
    path = Path(path_str)
    _reject_symlink_ancestors(path, field_name, leaf_must_exist=True)
    try:
        info = os.lstat(path)
    except OSError as error:
        raise InvalidRequestError(f"{field_name} is inaccessible: {error}") from error
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
        raise InvalidRequestError(f"{field_name} must be an existing directory")
    if require_private_owner:
        if info.st_uid != os.geteuid():
            raise InvalidRequestError(f"{field_name} must be owned by the current user")
        if info.st_mode & 0o022:
            raise InvalidRequestError(f"{field_name} must not be group- or world-writable")
    return path.resolve(strict=True)


def _validate_uuid(raw: object, field_name: str) -> str:
    if not isinstance(raw, str) or UUID_PATTERN.fullmatch(raw) is None:
        raise InvalidRequestError(f"{field_name} must be a canonical UUID")
    normalized = raw.upper()
    if uuid.UUID(normalized).int == 0:
        raise InvalidRequestError(f"{field_name} must not be the nil UUID")
    return normalized


def _validate_ipsw(raw: object) -> IPSWSpec:
    if not isinstance(raw, dict):
        raise InvalidRequestError("ipsw must be a JSON object")
    unknown = set(raw) - ALLOWED_IPSW_KEYS
    if unknown:
        raise InvalidRequestError(f"unknown ipsw keys: {', '.join(sorted(unknown))}")
    missing = ALLOWED_IPSW_KEYS - set(raw)
    if missing:
        raise InvalidRequestError(f"missing ipsw keys: {', '.join(sorted(missing))}")
    version = raw["version"]
    if (
        not isinstance(version, str)
        or not version
        or version != version.strip()
        or IPSW_VERSION_PATTERN.fullmatch(version) is None
    ):
        raise InvalidRequestError("ipsw.version is invalid")
    url = raw["url"]
    if (
        not isinstance(url, str)
        or not url
        or len(url) > 2048
        or any(ord(ch) <= 32 or ord(ch) == 127 for ch in url)
    ):
        raise InvalidRequestError("ipsw.url is invalid")
    if url.startswith("https://"):
        host = url[len("https://") :].split("/", 1)[0]
        if not host or "@" in host:
            raise InvalidRequestError("ipsw.url must contain a valid HTTPS host")
        return IPSWSpec(version=version, url=url)
    if url.startswith("/"):
        local = Path(_validate_raw_path_string(url, "ipsw.url", require_absolute=True))
        _reject_symlink_ancestors(local, "ipsw.url", leaf_must_exist=True)
        info = os.lstat(local)
        if not stat.S_ISREG(info.st_mode):
            raise InvalidRequestError("ipsw.url local path must be a regular file")
        return IPSWSpec(version=version, url=str(local.resolve(strict=True)))
    raise InvalidRequestError("ipsw.url must be an https:// URL or an absolute file path")


def parse_request(raw: object) -> WorkerRequest:
    """Strictly parse and validate a schema_version=1 worker request."""
    if not isinstance(raw, dict):
        raise InvalidRequestError("request must be a JSON object")
    unknown = set(raw) - ALLOWED_REQUEST_KEYS
    if unknown:
        raise InvalidRequestError(f"unknown request keys: {', '.join(sorted(unknown))}")
    missing = REQUIRED_REQUEST_KEYS - set(raw)
    if missing:
        raise InvalidRequestError(f"missing required request keys: {', '.join(sorted(missing))}")

    schema_version = raw["schema_version"]
    if type(schema_version) is not int or schema_version != SCHEMA_VERSION:
        raise InvalidRequestError(f"unsupported schema_version (expected {SCHEMA_VERSION})")

    target_partition = raw["target_partition"]
    if not isinstance(target_partition, str) or PARTITION_PATTERN.fullmatch(target_partition) is None:
        raise InvalidRequestError("target_partition must match disk<N>s<M>")

    source_os_vgid = _validate_uuid(raw["source_os_vgid"], "source_os_vgid")
    ipsw = _validate_ipsw(raw["ipsw"])

    work_dir = _validate_private_directory(raw["work_dir"], "work_dir", require_private_owner=True)
    output_dir = _validate_private_directory(raw["output_dir"], "output_dir", require_private_owner=True)
    if work_dir == output_dir or work_dir.is_relative_to(output_dir) or output_dir.is_relative_to(work_dir):
        raise InvalidRequestError("work_dir and output_dir must be disjoint directories")

    collect_firmware = raw.get("collect_firmware", True)
    if type(collect_firmware) is not bool:
        raise InvalidRequestError("collect_firmware must be a boolean")

    include_installer_data = raw.get("include_installer_data", True)
    if type(include_installer_data) is not bool:
        raise InvalidRequestError("include_installer_data must be a boolean")

    raw_required = raw.get("required_neo_peripherals", [])
    if not isinstance(raw_required, list):
        raise InvalidRequestError("required_neo_peripherals must be a list")
    seen_peripherals = set()
    required_neo_peripherals = []
    for item in raw_required:
        if not isinstance(item, str) or item not in VALID_NEO_PERIPHERALS:
            raise InvalidRequestError(f"unknown required_neo_peripherals entry: {item!r}")
        if item in seen_peripherals:
            raise InvalidRequestError(f"duplicate required_neo_peripherals entry: {item!r}")
        seen_peripherals.add(item)
        required_neo_peripherals.append(item)

    device_class = raw.get("device_class")
    if device_class is not None:
        if not isinstance(device_class, str) or DEVICE_CLASS_PATTERN.fullmatch(device_class) is None:
            raise InvalidRequestError("device_class is invalid")

    expected_disk = raw.get("expected_disk")
    if expected_disk is not None:
        if not isinstance(expected_disk, str) or DISK_PATTERN.fullmatch(expected_disk) is None:
            raise InvalidRequestError("expected_disk must match disk<N>")
        target_disk = target_partition.rsplit("s", 1)[0]
        if target_disk != expected_disk:
            raise InvalidRequestError("target_partition does not belong to expected_disk")

    expected_partition_uuid = raw.get("expected_partition_uuid")
    if expected_partition_uuid is not None:
        expected_partition_uuid = _validate_uuid(expected_partition_uuid, "expected_partition_uuid")

    assets_dir = raw.get("assets_dir")
    if assets_dir is not None:
        assets_dir = _validate_private_directory(assets_dir, "assets_dir", require_private_owner=False)

    return WorkerRequest(
        schema_version=schema_version,
        target_partition=target_partition,
        source_os_vgid=source_os_vgid,
        ipsw=ipsw,
        work_dir=work_dir,
        output_dir=output_dir,
        collect_firmware=collect_firmware,
        required_neo_peripherals=tuple(required_neo_peripherals),
        device_class=device_class,
        expected_disk=expected_disk,
        expected_partition_uuid=expected_partition_uuid,
        assets_dir=assets_dir,
        include_installer_data=include_installer_data,
    )


def _validate_request_file(path_arg: str) -> Path:
    raw = _validate_raw_path_string(path_arg, "--request", require_absolute=False)
    path = Path(os.path.abspath(raw))
    _reject_symlink_ancestors(path, "--request", leaf_must_exist=True)
    info = os.lstat(path)
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode):
        raise InvalidRequestError("--request must be a regular file")
    if info.st_size > MAX_REQUEST_BYTES:
        raise InvalidRequestError("--request exceeds maximum allowed size")
    return path


def _validate_result_file(path_arg: str) -> Path:
    raw = _validate_raw_path_string(path_arg, "--result", require_absolute=False)
    path = Path(os.path.abspath(raw))
    _reject_symlink_ancestors(path, "--result", leaf_must_exist=False)
    parent = path.parent
    parent_info = os.lstat(parent)
    if stat.S_ISLNK(parent_info.st_mode) or not stat.S_ISDIR(parent_info.st_mode):
        raise InvalidRequestError("--result parent must be an existing directory")
    if parent_info.st_uid != os.geteuid() or (parent_info.st_mode & 0o022):
        raise InvalidRequestError("--result parent directory must be private to the current user")
    try:
        leaf_info = os.lstat(path)
    except FileNotFoundError:
        leaf_info = None
    if leaf_info is not None and not stat.S_ISREG(leaf_info.st_mode):
        raise InvalidRequestError("--result must not be a symlink or directory")
    return path


def _atomic_write_bytes(path: Path, data: bytes, mode: int = 0o600) -> None:
    if path.is_symlink():
        raise StubWorkerError("unsafe_path", f"refusing to write through symlink: {path.name}")
    fd, tmp_name = tempfile.mkstemp(prefix=".omarchy-worker-", dir=path.parent)
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
        dir_fd = os.open(path.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    finally:
        tmp_path.unlink(missing_ok=True)


def _atomic_copy_file(source: Path, destination: Path, mode: int = 0o644) -> None:
    if source.is_symlink():
        raise StubWorkerError("unsafe_path", f"refusing to copy symlink source: {source.name}")
    if destination.is_symlink():
        raise StubWorkerError("unsafe_path", f"refusing to write symlink destination: {destination.name}")
    src_fd = os.open(source, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    tmp_path: Path | None = None
    try:
        src_info = os.fstat(src_fd)
        if not stat.S_ISREG(src_info.st_mode):
            raise StubWorkerError("invalid_output", f"source is not a regular file: {source.name}")
        fd, tmp_name = tempfile.mkstemp(prefix=".omarchy-stage-", dir=destination.parent)
        tmp_path = Path(tmp_name)
        with os.fdopen(src_fd, "rb", closefd=False) as src_stream, os.fdopen(fd, "wb") as dst_stream:
            shutil.copyfileobj(src_stream, dst_stream, 1024 * 1024)
            dst_stream.flush()
            os.fsync(dst_stream.fileno())
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, destination)
        dir_fd = os.open(destination.parent, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    finally:
        os.close(src_fd)
        if tmp_path is not None:
            tmp_path.unlink(missing_ok=True)


def _ensure_safe_subdir(root: Path, *components: str) -> Path:
    current = root
    for comp in components:
        if comp in ("", ".", "..") or "/" in comp or "\\" in comp:
            raise StubWorkerError("unsafe_path", f"invalid staging path component: {comp!r}")
        current = current / comp
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            current.mkdir(mode=0o755)
            continue
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISDIR(info.st_mode):
            raise StubWorkerError("unsafe_path", f"staging path is not a regular directory: {comp}")
    return current


def _remove_stale_optional_file(root: Path, components: tuple[str, ...]) -> None:
    current = root
    for idx, comp in enumerate(components):
        if comp in ("", ".", "..") or "/" in comp or "\\" in comp:
            raise StubWorkerError("unsafe_path", f"invalid optional path component: {comp!r}")
        current = current / comp
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            return
        is_leaf = idx == len(components) - 1
        if stat.S_ISLNK(info.st_mode):
            raise StubWorkerError("unsafe_path", f"refusing symlink along optional path: {comp}")
        if is_leaf:
            if not stat.S_ISREG(info.st_mode):
                raise StubWorkerError("unsafe_path", f"refusing to remove non-regular stale path: {comp}")
            current.unlink()
        elif not stat.S_ISDIR(info.st_mode):
            raise StubWorkerError("unsafe_path", f"non-directory along optional path: {comp}")


def _valid_console_user(value: str) -> str | None:
    user = value.strip()
    if user in _IGNORED_CONSOLE_USERS:
        return None
    return user


def parse_console_user(output: bytes | str) -> str | None:
    """Return the active macOS console user from `scutil` State:/Users/ConsoleUser."""
    if isinstance(output, bytes):
        text = output.decode("utf-8", errors="replace")
    elif isinstance(output, str):
        text = output
    else:
        return None

    depth = 0
    on_console_user = None
    first_session_user = None
    session_user = None
    session_on_console = False

    def flush_session() -> None:
        nonlocal on_console_user, first_session_user, session_user, session_on_console
        if session_user is not None:
            if first_session_user is None:
                first_session_user = session_user
            if session_on_console and on_console_user is None:
                on_console_user = session_user
        session_user = None
        session_on_console = False

    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line == "}":
            if depth == 3:
                flush_session()
            depth = max(0, depth - 1)
            continue
        if line.endswith("<dictionary> {") or line.endswith("<array> {") or line == "{":
            depth += 1
            if depth == 3:
                session_user = None
                session_on_console = False
            continue
        if " : " not in line:
            continue
        key, value = line.split(" : ", 1)
        key = key.strip()
        value = value.strip()
        if depth <= 1 and key == "Name":
            user = _valid_console_user(value)
            if user is not None:
                return user
            continue
        if key == "kCGSSessionUserNameKey":
            user = _valid_console_user(value)
            if user is not None:
                if depth == 3:
                    session_user = user
                elif depth == 0 and first_session_user is None:
                    first_session_user = user
        elif key == "kCGSSessionOnConsoleKey" and depth == 3:
            session_on_console = value.upper() == "TRUE"

    flush_session()
    return on_console_user or first_session_user


def read_console_user(run=None) -> str | None:
    runner = subprocess.run if run is None else run
    try:
        result = runner(
            ["/usr/sbin/scutil"],
            input=b"show State:/Users/ConsoleUser\n",
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=False,
        )
    except OSError:
        return None
    if getattr(result, "returncode", 1) != 0:
        return None
    return parse_console_user(getattr(result, "stdout", b""))


def harden_system_info_login_user(system_module, *, read_user=None, environment=None):
    """Wrap upstream SystemInfo.fetch() so Fast User Switching cannot overwrite login_user."""
    system_info = getattr(system_module, "SystemInfo", None)
    original_fetch = getattr(system_info, "fetch", None)
    if (
        system_info is None
        or not callable(original_fetch)
        or getattr(system_info, "_omarchy_login_user_hardened", False)
    ):
        return system_info

    def fetch_with_console_user(self):
        result = original_fetch(self)
        console_user = (read_console_user if read_user is None else read_user)()
        if console_user is not None:
            self.login_user = console_user
        elif getattr(self, "boot_mode", None) == "macOS":
            current = getattr(self, "login_user", None)
            if not current or current in _IGNORED_CONSOLE_USERS:
                env = os.environ if environment is None else environment
                owner = env.get("OMARCHY_MACHINE_OWNER", "")
                if isinstance(owner, str) and MACHINE_OWNER_PATTERN.fullmatch(owner) is not None:
                    self.login_user = owner
        return result

    system_info.fetch = fetch_with_console_user
    system_info._omarchy_login_user_hardened = True
    return system_info


def harden_diskutil_partition_lookup(
    dutil,
    *,
    max_attempts: int = DISKUTIL_LIST_RETRY_ATTEMPTS,
    retry_delay: float = DISKUTIL_LIST_RETRY_DELAY_SECONDS,
    sleep=None,
):
    """Retry read-only partition discovery briefly if diskutil transiently omits a disk."""
    if dutil is None or getattr(dutil, "_omarchy_partition_lookup_hardened", False):
        return dutil
    original_get_partitions = getattr(dutil, "get_partitions", None)
    if not callable(original_get_partitions):
        return dutil

    def get_partitions_with_retry(dskname):
        get_list = getattr(dutil, "get_list", None)
        disk_parts = getattr(dutil, "disk_parts", None)
        if callable(get_list) and isinstance(disk_parts, dict) and dskname not in disk_parts:
            sleeper = time.sleep if sleep is None else sleep
            for attempt in range(1, max_attempts + 1):
                logging.warning(
                    "diskutil list omitted %r in AllDisksAndPartitions; retrying (%d/%d)...",
                    dskname,
                    attempt,
                    max_attempts,
                )
                sleeper(retry_delay)
                get_list()
                disk_parts = getattr(dutil, "disk_parts", None)
                if not isinstance(disk_parts, dict) or dskname in disk_parts:
                    break
        return original_get_partitions(dskname)

    dutil.get_partitions = get_partitions_with_retry
    dutil._omarchy_partition_lookup_hardened = True
    return dutil


class _WithDecryptedImage:
    """subprocess proxy for stub, attaching IMAGE's decrypted copy in its place."""

    def __init__(self, module, image, decrypted):
        self._module, self._image, self._decrypted = module, image, decrypted

    def __getattr__(self, name):
        return getattr(self._module, name)

    def run(self, command, *args, **kwargs):
        if command[:2] == ["hdiutil", "attach"]:
            command = [self._decrypted if part == self._image else part for part in command]
        return self._module.run(command, *args, **kwargs)


class _WithFallbackFirmwareArchive:
    """Rewrite camera daemon args and append extra inputs to all_firmware.tar.gz."""

    def __init__(self, module, *, include_camera_daemon: bool = False, extra_files=()):
        self._module = module
        self._include_camera_daemon = include_camera_daemon
        self._extra_files = tuple(extra_files)

    def __getattr__(self, name):
        return getattr(self._module, name)

    def run(self, command, *args, **kwargs):
        if command[:3] == ["tar", "czf", "all_firmware.tar.gz"]:
            command = list(command)
            if self._include_camera_daemon:
                at = next(
                    (
                        i
                        for i in range(len(command) - 2)
                        if command[i : i + 3] == _UPSTREAM_H13_ARCHIVE_ARGS
                    ),
                    None,
                )
                if at is not None:
                    h13 = omarchy_isp.find_daemon("recovery", "appleh13camerad")
                    if h13 is not None:
                        command[at : at + 3] = ["-C", str(h13.parent), h13.name]
                    else:
                        del command[at : at + 3]
                h16 = omarchy_isp.find_daemon("recovery", "appleh16camerad")
                if h16 is not None:
                    command += ["-C", str(h16.parent), h16.name]
            for directory, filename in self._extra_files:
                command += ["-C", directory, filename]
        return self._module.run(command, *args, **kwargs)


@contextlib.contextmanager
def _camera_firmware_collectors(stub_module, firmware_module):
    """Extend ISP extraction and archive appleh16camerad across usr/sbin and usr/libexec."""
    upstream = getattr(firmware_module, "isp", None)
    has_isp = upstream is not None and hasattr(stub_module, "ISPFWCollection")
    has_process = hasattr(stub_module, "subprocess")
    if not has_isp and not has_process:
        yield
        return
    old_isp = stub_module.ISPFWCollection if has_isp else None
    old_process = stub_module.subprocess if has_process else None
    try:
        if has_isp:
            stub_module.ISPFWCollection = omarchy_isp.collection_class(upstream)
        if has_process:
            stub_module.subprocess = _WithFallbackFirmwareArchive(
                old_process,
                include_camera_daemon=True,
            )
        yield
    except omarchy_isp.IspError as error:
        raise StubWorkerError(
            "camera_firmware_failed",
            f"Camera firmware collection failed: {error}",
        ) from error
    finally:
        if has_isp:
            stub_module.ISPFWCollection = old_isp
        if has_process:
            stub_module.subprocess = old_process


@contextlib.contextmanager
def _neo_peripheral_collectors(installer, stub_module, firmware_module):
    """Patch Neo-only ALS, required-sensor assertions, and raw ALS fallback archive."""
    if getattr(getattr(installer, "sysinfo", None), "device_class", "") != "j700ap":
        yield
        return
    try:
        raw = omarchy_als.read_lsci()
        als = omarchy_als.calibration(raw)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise StubWorkerError(
            "neo_als_failed",
            f"MacBook Neo ALS calibration collection failed: {error}",
        ) from error

    class NeoAlsCollection:
        def files(self):
            name = omarchy_als.FIRMWARE_NAME
            return [(name, firmware_module.core.FWFile(name, als))]

    upgraded_isp = omarchy_isp.collection_class(firmware_module.isp)

    class NeoIspCollection(upgraded_isp):
        def __init__(self, source_path):
            super().__init__(source_path)
            names = {name for name, _ in self.files()}
            required = {"apple/isp_" + sensor + ".dat" for sensor in NEO_REQUIRED_ISP_SENSORS}
            missing = required - names
            if missing:
                raise StubWorkerError(
                    "neo_camera_firmware_missing",
                    "MacBook Neo camera firmware is missing: " + ", ".join(sorted(missing)),
                )

    old_als = stub_module.AlsFWCollection
    old_isp = stub_module.ISPFWCollection
    old_process = stub_module.subprocess
    already_archives_camera = (
        isinstance(old_process, _WithFallbackFirmwareArchive)
        and old_process._include_camera_daemon
    )
    with tempfile.TemporaryDirectory(prefix="omarchy-neo-firmware-") as directory:
        with open(os.path.join(directory, "j700-exbright-LSCI.bin"), "wb") as output:
            output.write(raw)
        try:
            stub_module.AlsFWCollection = NeoAlsCollection
            stub_module.ISPFWCollection = NeoIspCollection
            stub_module.subprocess = _WithFallbackFirmwareArchive(
                old_process,
                include_camera_daemon=not already_archives_camera,
                extra_files=((directory, "j700-exbright-LSCI.bin"),),
            )
            yield
        except omarchy_isp.IspError as error:
            raise StubWorkerError(
                "neo_camera_firmware_failed",
                f"MacBook Neo camera firmware collection failed: {error}",
            ) from error
        finally:
            stub_module.AlsFWCollection = old_als
            stub_module.ISPFWCollection = old_isp
            stub_module.subprocess = old_process


@contextlib.contextmanager
def _installed_macos_wifi(installer, stub_module, firmware_module):
    """Collect BCM4388 rev C2 Wi-Fi from installed macOS when Recovery lacks the board."""
    upstream = getattr(firmware_module, "wifi", None)
    if upstream is None or not hasattr(stub_module, "WiFiFWCollection"):
        yield None
        return
    device = getattr(getattr(installer, "sysinfo", None), "device_class", "")
    machine = device[:-2] if device.endswith("ap") else device
    kwargs = {"read_board": lambda: None} if device == "j700ap" else {}
    with omarchy_wifi.collectors(stub_module, upstream, machine, **kwargs) as radios:
        yield radios


@contextlib.contextmanager
def _newer_trackpad_keys(firmware_module):
    """Map C1FE multitouch keys (MacBook Neo trackpad) to trackpad firmware."""
    multitouch = getattr(firmware_module, "multitouch", None)
    if multitouch is None:
        yield
        return
    original = multitouch.device_key_to_kind

    def device_key_to_kind(key):
        if key.startswith("C1FE"):
            return multitouch.DEVICE_KIND_TRACKPAD
        return original(key)

    multitouch.device_key_to_kind = device_key_to_kind
    try:
        yield
    finally:
        multitouch.device_key_to_kind = original


def _detach_recovery_ramdisk(mountpoint: str = "recovery") -> None:
    path = os.path.abspath(mountpoint)
    if not os.path.ismount(path):
        return
    for command in (
        ["hdiutil", "detach", "-quiet", path],
        ["hdiutil", "detach", "-quiet", "-force", path],
    ):
        try:
            if subprocess.run(command, check=False).returncode == 0:
                return
        except OSError:
            return
    logging.warning("could not detach the recovery ramdisk at %s", path)


def _is_encrypted(path: str) -> bool:
    with open(path, "rb") as fd:
        return fd.read(len(AEA_MAGIC)) == AEA_MAGIC


def _decrypted_copy(installer, image: str) -> str:
    copies = installer.__dict__.setdefault("_omarchy_decrypted", {})
    if image not in copies:
        destination = os.path.abspath(f"decrypted-{len(copies)}-{os.path.basename(image)}")
        try:
            omarchy_apple_aea.decrypt(image, destination)
        except (OSError, subprocess.CalledProcessError, omarchy_apple_aea.AppleInputError) as error:
            raise StubWorkerError(
                "aea_decrypt_failed",
                f"could not decrypt {os.path.basename(image)}: {error}",
            ) from error
        copies[image] = destination
    return copies[image]


def _use_decrypted_images(installer) -> None:
    """Decrypt macOS 26 AEA recovery and ExclaveOS images in place inside the stub."""
    image = "usr/standalone/firmware/arm64eBaseSystem.dmg"
    stub_image = os.path.join(installer.osi.recovery, installer.osi.vgid, image)
    if not _is_encrypted(stub_image):
        return
    host_image = _decrypted_copy(installer, stub_image)
    with open(host_image, "rb") as fd:
        fd.seek(0, os.SEEK_END)
        trailer = b""
        if fd.tell() >= 512:
            fd.seek(-512, os.SEEK_END)
            trailer = fd.read(4)
    if trailer != b"koly":
        raise StubWorkerError(
            "invalid_recovery_image",
            "the decrypted recovery image is not a disk image",
        )
    copies = [(host_image, stub_image)]
    bless2 = installer.bootcaches["bless2"]
    restore = os.path.join(
        installer.pb_vgid,
        bless2.get("RestoreBundlePath", RESTORE_BUNDLE_PATH),
    )
    for name in sorted(os.listdir(restore)):
        path = os.path.join(restore, name)
        if not os.path.isfile(path) or not _is_encrypted(path):
            continue
        copies.append((_decrypted_copy(installer, path), path))
    for source, target in copies:
        os.unlink(target)
        shutil.copyfile(source, target)
        os.unlink(source)


def _validate_neo_firmware_package(pkg) -> None:
    """Verify required Neo firmware files are present in the manifest."""
    names = {entry.split()[1] for entry in pkg.manifest if len(entry.split()) >= 2}
    required = {"apple/tpmtfw-j700.bin", omarchy_als.FIRMWARE_NAME} | {
        "apple/isp_" + sensor + ".dat" for sensor in NEO_REQUIRED_ISP_SENSORS
    }
    missing = required - names
    if missing:
        raise StubWorkerError(
            "neo_firmware_incomplete",
            "MacBook Neo firmware package is incomplete: " + ", ".join(sorted(missing)),
        )


def _neo_country_policy(derive):
    """Return (files, None) or ({}, error) for Neo Wi-Fi country policy derivation."""
    try:
        files = derive() if derive is not None else {}
        missing = sorted(name for name, _country in omarchy_mt7932_policy.POLICIES if not files.get(name))
        if missing:
            raise omarchy_mt7932.Mt7932Error("missing required files: " + ", ".join(missing))
        return files, None
    except Exception as error:
        return {}, error


def _collect_neo_radios(
    installer,
    pkg,
    firmware_module,
    collect=None,
    policy=None,
    *,
    required: bool = False,
    warnings: list[dict[str, str]] | None = None,
) -> None:
    if getattr(getattr(installer, "sysinfo", None), "device_class", "") != "j700ap":
        return
    try:
        if collect is None:
            with omarchy_apple_aea.neo_radio_root() as root:
                files = omarchy_mt7932.collect(root, policy=False)
                policy_files, policy_error = _neo_country_policy(lambda: omarchy_mt7932.country_policy(root))
        else:
            files = collect()
            policy_files, policy_error = _neo_country_policy(policy)
        required_files = (
            {
                "mediatek/mt7932/" + name
                for name in (
                    omarchy_mt7932.WIFI_PATCH,
                    omarchy_mt7932.WIFI_RAM,
                    "ppr.bin",
                    "oca2.bin",
                    "wcal.bin",
                    "config-original.bin",
                )
            }
            | {"mediatek/" + name for name in omarchy_mt7932.BT_FIRMWARE}
            | {
                "mediatek/" + omarchy_mt7932.BT_PTX,
                "mediatek/j700-mt7932-btcal.bin",
                "mediatek/j700-mt7932-bdaddr.bin",
            }
        )
        if required:
            if policy_error is not None:
                raise omarchy_mt7932.Mt7932Error(f"Wi-Fi country policy: {policy_error}")
            required_files |= {name for name, _country in omarchy_mt7932_policy.POLICIES}
        files = {**files, **policy_files}
        missing = sorted(name for name in required_files if not files.get(name))
        if missing:
            raise omarchy_mt7932.Mt7932Error("missing required files: " + ", ".join(missing))
    except (
        OSError,
        ValueError,
        subprocess.CalledProcessError,
        omarchy_mt7932.Mt7932Error,
        omarchy_apple_aea.AppleInputError,
    ) as error:
        if required:
            raise StubWorkerError(
                "neo_radio_firmware_failed",
                f"MacBook Neo radio firmware collection failed: {error}",
            ) from error
        logging.warning(
            "MacBook Neo radio firmware unavailable; Wi-Fi and Bluetooth may be unavailable: %s",
            error,
        )
        if warnings is not None:
            _record_warning(
                warnings,
                "neo_radio_optional_unavailable",
                f"MacBook Neo radio firmware unavailable: {error}",
            )
        return
    if policy_error is not None:
        logging.warning(
            "MacBook Neo Wi-Fi country policy unavailable; Wi-Fi will not start: %s",
            policy_error,
        )
        if warnings is not None:
            _record_warning(
                warnings,
                "neo_wifi_policy_optional_unavailable",
                f"MacBook Neo Wi-Fi country policy unavailable: {policy_error}",
            )
    for name, data in sorted(files.items()):
        pkg.add_file(name, firmware_module.core.FWFile(name, data))
    logging.info("MacBook Neo radio firmware: %d files", len(files))


def _iboot_system_container(dutil) -> str:
    partition = dutil.disk_parts[dutil.find_system_disk()]["Partitions"][0]
    if partition.get("Content") != "Apple_APFS_ISC":
        raise omarchy_mesa.MesaError("the system disk does not start with its iBoot System Container")
    return "/dev/r" + partition["DeviceIdentifier"]


def _collect_neo_touch_id(
    installer,
    pkg,
    firmware_module,
    collect=None,
    sensor_present=None,
    factory_root_key=None,
    *,
    required: bool = False,
    collect_root_key: bool | None = None,
    warnings: list[dict[str, str]] | None = None,
) -> None:
    if getattr(getattr(installer, "sysinfo", None), "device_class", "") != "j700ap":
        return
    collect_fn = omarchy_mesa.collect if collect is None else collect
    sensor_fn = omarchy_mesa.has_builtin_sensor if sensor_present is None else sensor_present
    root_key_fn = omarchy_mesa.factory_root_key if factory_root_key is None else factory_root_key
    try:
        if not sensor_fn():
            logging.info("MacBook Neo has no built-in Touch ID sensor; skipping calibration")
            return
        root_key = None
        if COLLECT_NEO_ROOT_KEY if collect_root_key is None else collect_root_key:
            try:
                root_key = root_key_fn()
            except (OSError, omarchy_mesa.MesaError) as error:
                logging.warning("MacBook Neo Touch ID root key unavailable: %s", error)
        device = _iboot_system_container(installer.dutil)
        files = collect_fn(device) if root_key is None else collect_fn(device, root_key_record=root_key)
        if not files.get(omarchy_mesa.FIRMWARE_NAME):
            raise omarchy_mesa.MesaError("sensor is present but calibration is missing")
    except (
        OSError,
        KeyError,
        IndexError,
        subprocess.CalledProcessError,
        omarchy_mesa.MesaError,
    ) as error:
        if required:
            raise StubWorkerError(
                "neo_touch_id_failed",
                f"MacBook Neo Touch ID collection failed: {error}",
            ) from error
        logging.warning(
            "MacBook Neo Touch ID calibration unavailable; fingerprint support is optional: %s",
            error,
        )
        if warnings is not None:
            _record_warning(
                warnings,
                "neo_touch_id_optional_unavailable",
                f"MacBook Neo Touch ID calibration unavailable: {error}",
            )
        return
    for name, data in sorted(files.items()):
        pkg.add_file(name, firmware_module.core.FWFile(name, data))
    logging.info("MacBook Neo Touch ID calibration: %d bytes", sum(map(len, files.values())))


def wrap_stub_installer(
    sysinfo,
    dutil,
    osinfo,
    *,
    upstream: UpstreamModules,
    required_neo_peripherals: tuple[str, ...] = (),
    warnings: list[dict[str, str]] | None = None,
):
    """Construct and wrap StubInstaller with Omarchy decryption and peripheral rules."""
    stub_module = upstream.stub
    firmware_module = upstream.asahi_firmware
    installer = stub_module.StubInstaller(sysinfo, dutil, osinfo)
    installer.required_neo_peripherals = list(required_neo_peripherals)

    load_identity = installer.load_identity

    def load_identity_naming_restore_bundle():
        identity = load_identity()
        installer.bootcaches["bless2"].setdefault("RestoreBundlePath", RESTORE_BUNDLE_PATH)
        return identity

    installer.load_identity = load_identity_naming_restore_bundle

    collect_firmware = installer.collect_firmware

    def _collect_firmware_once(pkg):
        image = os.path.join(
            installer.osi.recovery,
            installer.osi.vgid,
            "usr/standalone/firmware/arm64eBaseSystem.dmg",
        )
        if not _is_encrypted(image):
            return collect_firmware(pkg)
        decrypted = _decrypted_copy(installer, image)
        module = stub_module.subprocess
        try:
            stub_module.subprocess = _WithDecryptedImage(module, image, decrypted)
            return collect_firmware(pkg)
        finally:
            stub_module.subprocess = module

    def _collect_firmware(pkg):
        try:
            return _collect_firmware_once(pkg)
        except BaseException:
            _detach_recovery_ramdisk()
            raise

    def collect_firmware_wrapped(pkg):
        with (
            _newer_trackpad_keys(firmware_module),
            _camera_firmware_collectors(stub_module, firmware_module),
            _neo_peripheral_collectors(installer, stub_module, firmware_module),
            _installed_macos_wifi(installer, stub_module, firmware_module) as radios,
        ):
            result = _collect_firmware(pkg)
            if radios is not None:
                try:
                    radios.require()
                except omarchy_wifi.WiFiError as error:
                    raise StubWorkerError(
                        "wifi_firmware_failed",
                        f"Wi-Fi firmware collection failed: {error}",
                    ) from error
        required = getattr(installer, "required_neo_peripherals", ())
        _collect_neo_radios(
            installer,
            pkg,
            firmware_module,
            required="radio" in required,
            warnings=warnings,
        )
        _collect_neo_touch_id(
            installer,
            pkg,
            firmware_module,
            required="touch-id" in required,
            warnings=warnings,
        )
        if getattr(getattr(installer, "sysinfo", None), "device_class", "") == "j700ap":
            _validate_neo_firmware_package(pkg)
        return result

    installer.collect_firmware = collect_firmware_wrapped

    install_files = installer.install_files

    def install_files_with_decrypted_images(cur_os):
        result = install_files(cur_os)
        _use_decrypted_images(installer)
        return result

    installer.install_files = install_files_with_decrypted_images
    return installer


def _stage_stub_assets(assets_dir: Path | None, work_dir: Path) -> None:
    """Copy engine-root logo.icns and step2/ into isolated work_dir when present."""
    if assets_dir is None:
        return
    logo = assets_dir / "logo.icns"
    if logo.exists() and not (work_dir / "logo.icns").exists():
        if logo.is_symlink() or not logo.is_file():
            raise StubWorkerError("unsafe_assets", "logo.icns asset must be a regular file")
        _atomic_copy_file(logo, work_dir / "logo.icns", mode=0o644)
    step2 = assets_dir / "step2"
    target_step2 = work_dir / "step2"
    if step2.exists() and not target_step2.exists():
        if step2.is_symlink() or not step2.is_dir():
            raise StubWorkerError("unsafe_assets", "step2 asset must be a regular directory")
        _copy_tree_no_symlinks(step2, target_step2)


def _copy_tree_no_symlinks(source: Path, destination: Path) -> None:
    destination.mkdir(mode=0o700, exist_ok=True)
    for entry in sorted(source.iterdir()):
        info = os.lstat(entry)
        target = destination / entry.name
        if stat.S_ISLNK(info.st_mode):
            raise StubWorkerError("unsafe_assets", f"refusing symlink in assets tree: {entry.name}")
        if stat.S_ISDIR(info.st_mode):
            _copy_tree_no_symlinks(entry, target)
        elif stat.S_ISREG(info.st_mode):
            shutil.copyfile(entry, target)
            os.chmod(target, stat.S_IMODE(info.st_mode))
        else:
            raise StubWorkerError("unsafe_assets", f"non-regular entry in assets tree: {entry.name}")


def _verify_tar_archive(path: Path, *, gzipped: bool) -> None:
    mode = "r:gz" if gzipped else "r:"
    try:
        with tarfile.open(path, mode=mode) as archive:
            members = archive.getmembers()
            for member in members:
                rel = PurePosixPath(member.name)
                if rel.is_absolute() or ".." in rel.parts:
                    raise StubWorkerError(
                        "invalid_firmware_output",
                        f"unsafe archive member in {path.name}: {member.name}",
                    )
                if member.islnk() and member.linkname:
                    link_rel = PurePosixPath(member.linkname)
                    if link_rel.is_absolute() or ".." in link_rel.parts:
                        raise StubWorkerError(
                            "invalid_firmware_output",
                            f"unsafe hardlink target in {path.name}: {member.linkname}",
                        )
            if not gzipped and not members:
                raise StubWorkerError(
                    "invalid_firmware_output",
                    f"{path.name} contains no firmware entries",
                )
    except (OSError, tarfile.TarError) as error:
        raise StubWorkerError(
            "invalid_firmware_output",
            f"invalid tar archive {path.name}: {error}",
        ) from error


def _parse_cpio_entries(data: bytes) -> list[dict[str, object]]:
    """Parse and validate a SVR4 newc (`070701`) CPIO stream."""
    entries: list[dict[str, object]] = []
    offset = 0
    total = len(data)
    saw_trailer = False
    while offset < total:
        if offset & 3:
            offset += 4 - (offset & 3)
        if offset + 110 > total:
            raise StubWorkerError("invalid_firmware_output", "truncated CPIO header")
        if data[offset : offset + 6] != CPIO_NEWC_MAGIC:
            raise StubWorkerError("invalid_firmware_output", "invalid CPIO magic")
        try:
            fields = [
                int(data[offset + 6 + idx * 8 : offset + 14 + idx * 8], 16)
                for idx in range(13)
            ]
        except ValueError as error:
            raise StubWorkerError("invalid_firmware_output", "malformed CPIO header field") from error
        inode, mode, _uid, _gid, nlink, _mtime, filesize, _maj, _min, _rmaj, _rmin, namesize, _chksum = fields
        if namesize == 0:
            raise StubWorkerError("invalid_firmware_output", "CPIO entry has zero namesize")
        name_start = offset + 110
        name_end = name_start + namesize
        if name_end > total:
            raise StubWorkerError("invalid_firmware_output", "truncated CPIO entry name")
        raw_name = data[name_start:name_end]
        if not raw_name.endswith(b"\x00"):
            raise StubWorkerError("invalid_firmware_output", "unterminated CPIO entry name")
        try:
            name = raw_name[:-1].decode("ascii")
        except UnicodeDecodeError as error:
            raise StubWorkerError("invalid_firmware_output", "non-ASCII CPIO entry name") from error
        data_start = name_end + ((4 - (name_end & 3)) & 3)
        data_end = data_start + filesize
        if data_end > total:
            raise StubWorkerError("invalid_firmware_output", f"truncated CPIO data for {name}")
        if name == "TRAILER!!!":
            saw_trailer = True
            offset = data_end
            break
        rel = PurePosixPath(name)
        if rel.is_absolute() or ".." in rel.parts:
            raise StubWorkerError("invalid_firmware_output", f"unsafe CPIO entry path: {name}")
        if nlink < 1:
            raise StubWorkerError("invalid_firmware_output", f"invalid CPIO nlink for {name}")
        entries.append(
            {
                "name": name,
                "inode": inode,
                "mode": mode,
                "nlink": nlink,
                "size": filesize,
            }
        )
        offset = data_end
    if not saw_trailer or not entries:
        raise StubWorkerError("invalid_firmware_output", "CPIO archive is empty or missing TRAILER!!!")
    return entries


def _verify_cpio_archive(path: Path) -> list[dict[str, object]]:
    try:
        data = path.read_bytes()
    except OSError as error:
        raise StubWorkerError("invalid_firmware_output", f"cannot read {path.name}: {error}") from error
    return _parse_cpio_entries(data)


def _verify_manifest(path: Path) -> int:
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as error:
        raise StubWorkerError("invalid_firmware_output", f"cannot read {path.name}: {error}") from error
    lines = [line for line in text.splitlines() if line.strip()]
    if not lines:
        raise StubWorkerError("invalid_firmware_output", "vendorfw/manifest.txt is empty")
    return len(lines)


def _stage_firmware_outputs(
    installer,
    work_dir: Path,
    work_vendorfw: Path,
    output_dir: Path,
    *,
    include_installer_data: bool,
) -> dict[str, object]:
    """Validate and atomically emit the exact vendorfw/ and asahi/ output contract."""
    source_tar = work_vendorfw / "firmware.tar"
    source_cpio = work_vendorfw / "firmware.cpio"
    source_manifest = work_vendorfw / "manifest.txt"
    source_asmedia = work_vendorfw / "u-boot/asmedia/asm2214a-apple.bin"
    source_fallback = work_dir / "all_firmware.tar.gz"

    for required_path, rel_name in (
        (source_tar, "vendorfw/firmware.tar"),
        (source_cpio, "vendorfw/firmware.cpio"),
        (source_manifest, "vendorfw/manifest.txt"),
        (source_fallback, FALLBACK_ARCHIVE_OUTPUT),
    ):
        try:
            info = os.lstat(required_path)
        except FileNotFoundError:
            raise StubWorkerError("missing_firmware_output", f"missing required firmware output: {rel_name}") from None
        if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode) or info.st_size <= 0:
            raise StubWorkerError("invalid_firmware_output", f"invalid firmware output: {rel_name}")

    _verify_tar_archive(source_tar, gzipped=False)
    _verify_cpio_archive(source_cpio)
    manifest_count = _verify_manifest(source_manifest)
    _verify_tar_archive(source_fallback, gzipped=True)

    has_asmedia = False
    try:
        asmedia_info = os.lstat(source_asmedia)
        if stat.S_ISLNK(asmedia_info.st_mode) or not stat.S_ISREG(asmedia_info.st_mode) or asmedia_info.st_size <= 0:
            raise StubWorkerError("invalid_firmware_output", f"invalid optional firmware output: {OPTIONAL_ASMEDIA_FILE}")
        has_asmedia = True
    except FileNotFoundError:
        has_asmedia = False

    out_vendorfw = _ensure_safe_subdir(output_dir, "vendorfw")
    out_asahi = _ensure_safe_subdir(output_dir, "asahi")

    _atomic_copy_file(source_tar, out_vendorfw / "firmware.tar", mode=0o644)
    _atomic_copy_file(source_cpio, out_vendorfw / "firmware.cpio", mode=0o644)
    _atomic_copy_file(source_manifest, out_vendorfw / "manifest.txt", mode=0o644)

    if has_asmedia:
        out_asmedia_dir = _ensure_safe_subdir(output_dir, "vendorfw", "u-boot", "asmedia")
        _atomic_copy_file(source_asmedia, out_asmedia_dir / "asm2214a-apple.bin", mode=0o644)
    else:
        _remove_stale_optional_file(output_dir, ("vendorfw", "u-boot", "asmedia", "asm2214a-apple.bin"))

    installer_data_files: list[str] = []
    if include_installer_data and callable(getattr(installer, "collect_installer_data", None)):
        with tempfile.TemporaryDirectory(prefix="omarchy-idata-", dir=work_dir) as idata_tmp:
            idata_dir = Path(idata_tmp)
            installer.collect_installer_data(str(idata_dir))
            for entry in sorted(idata_dir.iterdir()):
                if entry.name.startswith("._"):
                    continue
                entry_info = os.lstat(entry)
                if stat.S_ISLNK(entry_info.st_mode) or not stat.S_ISREG(entry_info.st_mode):
                    raise StubWorkerError(
                        "invalid_firmware_output",
                        f"non-regular installer data entry: {entry.name}",
                    )
                _atomic_copy_file(entry, out_asahi / entry.name, mode=0o644)
                installer_data_files.append("asahi/" + entry.name)

    if FALLBACK_ARCHIVE_OUTPUT not in installer_data_files:
        _atomic_copy_file(source_fallback, out_asahi / "all_firmware.tar.gz", mode=0o644)
        installer_data_files.append(FALLBACK_ARCHIVE_OUTPUT)
    else:
        _verify_tar_archive(out_asahi / "all_firmware.tar.gz", gzipped=True)

    outputs: dict[str, dict[str, object]] = {}
    output_rels = [*REQUIRED_VENDORFW_FILES, FALLBACK_ARCHIVE_OUTPUT]
    if has_asmedia:
        output_rels.append(OPTIONAL_ASMEDIA_FILE)
    for rel in sorted(output_rels):
        size, digest = _sha256_file(output_dir / rel)
        outputs[rel] = {"bytes": size, "sha256": digest}

    return {
        "collected": True,
        "manifest_entry_count": manifest_count,
        "optional_asmedia_present": has_asmedia,
        "outputs": outputs,
        "installer_data_files": sorted(set(installer_data_files)),
    }


def _resolve_target_and_source(request: WorkerRequest, parts):
    target_matches = [
        part
        for part in parts
        if not getattr(part, "free", False) and getattr(part, "name", None) == request.target_partition
    ]
    if len(target_matches) != 1:
        raise StubWorkerError(
            "target_partition_not_found",
            f"target partition {request.target_partition} was not uniquely found",
        )
    target_part = target_matches[0]
    if getattr(target_part, "type", None) != "Apple_APFS":
        raise StubWorkerError(
            "target_partition_invalid",
            f"target partition {request.target_partition} is not Apple_APFS",
        )
    if request.expected_partition_uuid is not None:
        observed_uuid = str(getattr(target_part, "uuid", "") or "").upper()
        if observed_uuid != request.expected_partition_uuid:
            raise StubWorkerError(
                "target_partition_uuid_mismatch",
                "target partition UUID does not match expected_partition_uuid",
            )

    source_matches = []
    for part in parts:
        for os_entry in getattr(part, "os", None) or ():
            vgid = getattr(os_entry, "vgid", None)
            if isinstance(vgid, str) and vgid.upper() == request.source_os_vgid:
                source_matches.append(os_entry)
    if len(source_matches) != 1:
        raise StubWorkerError(
            "source_os_not_found",
            f"source macOS volume group {request.source_os_vgid} was not uniquely found",
        )
    return target_part, source_matches[0]


def execute_request(
    request: WorkerRequest,
    *,
    upstream: UpstreamModules | None = None,
) -> dict[str, object]:
    """Execute one validated stub-and-firmware request and return structured result."""
    modules = _load_upstream_modules() if upstream is None else upstream
    warnings: list[dict[str, str]] = []

    harden_system_info_login_user(modules.system)
    sysinfo = modules.system.SystemInfo()
    device_class = getattr(sysinfo, "device_class", "")
    if not isinstance(device_class, str) or not device_class:
        raise StubWorkerError("sysinfo_invalid", "system device_class is unavailable")
    if request.device_class is not None and device_class != request.device_class:
        raise StubWorkerError(
            "device_class_mismatch",
            f"observed device_class {device_class} does not match requested {request.device_class}",
        )

    dutil = modules.diskutil.DiskUtil()
    harden_diskutil_partition_lookup(dutil)
    dutil.get_info()

    target_disk = request.target_partition.rsplit("s", 1)[0]
    parts = dutil.get_partitions(target_disk)
    osinfo_factory = getattr(getattr(modules.stub, "osenum", None), "OSEnum", None)
    if osinfo_factory is None:
        raise StubWorkerError("runtime_unavailable", "stub.osenum.OSEnum is unavailable")
    osinfo = osinfo_factory(sysinfo, dutil, target_disk)
    osinfo.collect(parts)

    target_part, cur_os = _resolve_target_and_source(request, parts)
    installer = wrap_stub_installer(
        sysinfo,
        dutil,
        osinfo,
        upstream=modules,
        required_neo_peripherals=request.required_neo_peripherals,
        warnings=warnings,
    )

    assets_dir = request.assets_dir
    if assets_dir is None:
        stub_file = getattr(modules.stub, "__file__", None)
        if isinstance(stub_file, str) and stub_file:
            candidate = Path(stub_file).resolve().parent
            if candidate.is_dir():
                assets_dir = candidate

    previous_cwd = os.getcwd()
    try:
        os.chdir(request.work_dir)
        _stage_stub_assets(assets_dir, request.work_dir)
        installer.load_ipsw(request.ipsw)
        installer.prepare_volume(target_part)
        installer.check_volume()
        installer.install_files(cur_os)

        if request.collect_firmware:
            work_vendorfw = request.work_dir / "vendorfw"
            if work_vendorfw.is_symlink():
                raise StubWorkerError("unsafe_path", "work_dir/vendorfw must not be a symlink")
            if work_vendorfw.exists():
                shutil.rmtree(work_vendorfw)
            work_vendorfw.mkdir(mode=0o700)
            firmware_package = modules.asahi_firmware.core.FWPackage(str(work_vendorfw))
            try:
                installer.collect_firmware(firmware_package)
            finally:
                firmware_package.close()
            firmware_result = _stage_firmware_outputs(
                installer,
                request.work_dir,
                work_vendorfw,
                request.output_dir,
                include_installer_data=request.include_installer_data,
            )
        else:
            firmware_result = {
                "collected": False,
                "manifest_entry_count": 0,
                "optional_asmedia_present": False,
                "outputs": {},
                "installer_data_files": [],
            }
    finally:
        os.chdir(previous_cwd)

    osi = getattr(installer, "osi", None)
    vgid = getattr(osi, "vgid", None)
    if not isinstance(vgid, str) or UUID_PATTERN.fullmatch(vgid) is None:
        raise StubWorkerError("stub_identity_invalid", "stub volume group UUID is invalid")

    boot_obj_path = getattr(installer, "boot_obj_path", None)
    if not isinstance(boot_obj_path, str) or not boot_obj_path:
        raise StubWorkerError("stub_identity_invalid", "stub boot object path is missing")

    stub_summary = {
        "partition": request.target_partition,
        "volume_group_uuid": vgid.upper(),
        "system_volume": getattr(osi, "sys_volume", None),
        "system_mount": getattr(osi, "system", None),
        "preboot_volume_group_uuid": (
            getattr(osi, "preboot_vgid", None).upper()
            if isinstance(getattr(osi, "preboot_vgid", None), str)
            else None
        ),
        "boot_object_path": boot_obj_path,
        "iapm_path": getattr(installer, "iapm_path", None),
        "step2_sh_path": getattr(installer, "step2_sh", None),
        "icon_path": getattr(installer, "icon_path", None),
        "ipsw_version": request.ipsw.version,
    }
    return {
        "schema_version": SCHEMA_VERSION,
        "ok": True,
        "device_class": device_class,
        "stub": stub_summary,
        "firmware": firmware_result,
        "warnings": warnings,
    }


def _error_payload(code: str, message: str) -> dict[str, object]:
    return {
        "schema_version": SCHEMA_VERSION,
        "ok": False,
        "error": {
            "code": code,
            "message": sanitize_message(message, MAX_ERROR_MESSAGE_CHARS),
        },
    }


def main(argv: list[str] | None = None, *, upstream: UpstreamModules | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="omarchy_stub_worker",
        description="Standalone macOS APFS stub and firmware collection worker.",
    )
    parser.add_argument("--request", required=True, help="Path to JSON request file")
    parser.add_argument("--result", required=True, help="Path to JSON result output file")
    args = parser.parse_args(argv)

    result_path: Path | None = None
    try:
        result_path = _validate_result_file(args.result)
        request_path = _validate_request_file(args.request)
        try:
            raw = json.loads(request_path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
            raise InvalidRequestError(f"request JSON could not be parsed: {error}") from error
        request = parse_request(raw)
        payload = execute_request(request, upstream=upstream)
        _atomic_write_bytes(
            result_path,
            (json.dumps(payload, sort_keys=True, indent=2) + "\n").encode("utf-8"),
            mode=0o600,
        )
        return 0
    except InvalidRequestError as error:
        payload = _error_payload(error.code, error.safe_message)
        if result_path is not None:
            try:
                _atomic_write_bytes(
                    result_path,
                    (json.dumps(payload, sort_keys=True, indent=2) + "\n").encode("utf-8"),
                    mode=0o600,
                )
            except Exception:
                pass
        print(f"omarchy_stub_worker: {error.code}: {error.safe_message}", file=sys.stderr)
        return 2
    except StubWorkerError as error:
        payload = _error_payload(error.code, error.safe_message)
        if result_path is not None:
            try:
                _atomic_write_bytes(
                    result_path,
                    (json.dumps(payload, sort_keys=True, indent=2) + "\n").encode("utf-8"),
                    mode=0o600,
                )
            except Exception:
                pass
        print(f"omarchy_stub_worker: {error.code}: {error.safe_message}", file=sys.stderr)
        return 1
    except Exception as error:
        safe = sanitize_message(error, MAX_ERROR_MESSAGE_CHARS)
        payload = _error_payload("worker_failed", safe)
        if result_path is not None:
            try:
                _atomic_write_bytes(
                    result_path,
                    (json.dumps(payload, sort_keys=True, indent=2) + "\n").encode("utf-8"),
                    mode=0o600,
                )
            except Exception:
                pass
        print(f"omarchy_stub_worker: worker_failed: {safe}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
