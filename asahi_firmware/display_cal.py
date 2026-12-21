# SPDX-License-Identifier: MIT
"""Display calibration from factory data and stub restore image inputs.

Collects three kinds of display calibration into `apple/display/`:

1. Per-panel `ADCL-*` and `dCfg-*` records from `com.apple.factorydata/`
   (unwrapped from their `IMG4` or `comb` envelope into `apple/display/adcl.bin`
   and `apple/display/dcfg.bin`, without carrying the panel serial in the
   output filename).
2. Per-model tables staged under `display/<board>/*.bin` (from the stub
   restore image's `System/Library/Display/<Model>/`) into
   `apple/display/<board>/<filename>`.
3. Per-model `Ap,DisplayVendorCalibration` staged under
   `display/<board>/<board>-dven.im4p` into `apple/display/<board>/dven.bin`.
"""
import logging
import os
import re
import stat

from .core import FWFile
from .img4 import IM4PError, img4p_extract

log = logging.getLogger("asahi_firmware.display_cal")

FACTORY_DIR = "/System/Volumes/Hardware/FactoryData/System/Library/Caches/com.apple.factorydata"
ADCL_FILENAME = "apple/display/adcl.bin"
DCFG_FILENAME = "apple/display/dcfg.bin"
BOARD_RE = re.compile(r"\A[a-z][a-z0-9]{0,31}\Z")
FILE_NAME_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z")
MAX_RECORD_BYTES = 32 << 20
MAX_BOARD_BYTES = 64 << 20
MAX_BOARD_FILES = 128
LCDA_MAGIC = b"LCDA"


class DisplayCalError(ValueError):
    pass


def dven_filename(board):
    return f"apple/display/{board}/dven.bin"


def table_filename(board, name):
    return f"apple/display/{board}/{name}"


def _der_element(data, at, end):
    if end - at < 2:
        raise DisplayCalError("truncated DER element")
    tag = data[at]
    pos = at + 1
    length = data[pos]
    pos += 1
    if length & 0x80:
        count = length & 0x7f
        if not 1 <= count <= 4 or pos + count > end or data[pos] == 0:
            raise DisplayCalError("invalid DER length")
        length = int.from_bytes(data[pos:pos + count], "big")
        pos += count
        if length < 0x80:
            raise DisplayCalError("noncanonical DER length")
    if length > end - pos:
        raise DisplayCalError("DER element escapes container")
    return tag, at, pos, pos + length


def _der_children(data, start, end):
    items = []
    pos = start
    while pos < end:
        if len(items) >= 1024:
            raise DisplayCalError("too many DER fields")
        item = _der_element(data, pos, end)
        items.append(item)
        pos = item[3]
    return items


def _unwrap_factory_im4p(data, expected_type):
    if not data or len(data) > MAX_RECORD_BYTES:
        raise DisplayCalError("display calibration record exceeds budget")
    tag, _, start, end = _der_element(data, 0, len(data))
    if tag != 0x30 or end != len(data):
        raise DisplayCalError("invalid outer envelope")
    parts = _der_children(data, start, end)
    if not parts:
        raise DisplayCalError("empty outer envelope")

    first_tag, _, fstart, fend = parts[0]
    if first_tag == 0x16 and data[fstart:fend] == b"IMG4":
        img4_data = data
    elif first_tag == 0x16 and data[fstart:fend] == b"comb":
        found = None
        for ptag, _, pstart, pend in parts[1:]:
            if ptag != 0x30:
                continue
            pair = _der_children(data, pstart, pend)
            if (len(pair) == 2 and pair[0][0] == 0x16
                    and data[pair[0][2]:pair[0][3]] == b"fdrd" and pair[1][0] == 0x04):
                if found is not None:
                    raise DisplayCalError("duplicate fdrd entry")
                found = data[pair[1][2]:pair[1][3]]
        if found is None:
            raise DisplayCalError("missing fdrd entry in comb record")
        img4_data = found
    else:
        raise DisplayCalError("record is neither IMG4 nor comb")

    itag, _, istart, iend = _der_element(img4_data, 0, len(img4_data))
    if itag != 0x30 or iend != len(img4_data):
        raise DisplayCalError("invalid IMG4 envelope")
    iparts = _der_children(img4_data, istart, iend)
    if (len(iparts) < 2 or iparts[0][0] != 0x16
            or img4_data[iparts[0][2]:iparts[0][3]] != b"IMG4"
            or iparts[1][0] != 0x30):
        raise DisplayCalError("payload is not an IMG4")
    im4p_bytes = img4_data[iparts[1][1]:iparts[1][3]]
    try:
        kind, payload = img4p_extract(im4p_bytes)
    except IM4PError as e:
        raise DisplayCalError(f"invalid IM4P: {e}") from e
    if kind != expected_type or not payload or len(payload) > MAX_RECORD_BYTES:
        raise DisplayCalError(f"IM4P type mismatch (got {kind!r}, want {expected_type!r})")
    return payload


def extract_adcl(data):
    """Extract and validate the LCDA payload from a factory ADCL record."""
    payload = _unwrap_factory_im4p(data, "ADCL")
    if len(payload) < 12 or payload[:4] != LCDA_MAGIC:
        raise DisplayCalError("ADCL payload lacks LCDA header")
    return payload


def extract_dcfg(data):
    """Extract and validate the DER payload from a factory dCfg record."""
    payload = _unwrap_factory_im4p(data, "dCfg")
    if not payload or payload[0] != 0x30:
        raise DisplayCalError("dCfg payload is not a DER sequence")
    return payload


def extract_dven(data):
    """Decode and validate an Ap,DisplayVendorCalibration IM4P payload."""
    if not data or len(data) > MAX_RECORD_BYTES:
        raise DisplayCalError("dven image exceeds budget")
    try:
        kind, payload = img4p_extract(data)
    except IM4PError as e:
        raise DisplayCalError(f"invalid dven IM4P: {e}") from e
    if (kind != "dven" or len(payload) < 12 or len(payload) > MAX_RECORD_BYTES
            or payload[:4] != LCDA_MAGIC):
        raise DisplayCalError("dven image is not a dven LCDA payload")
    return payload


def _read_regular(path, maximum):
    st = os.lstat(path)
    if not stat.S_ISREG(st.st_mode):
        raise DisplayCalError("not a regular file")
    if st.st_size <= 0 or st.st_size > maximum:
        raise DisplayCalError(f"invalid file size {st.st_size}")
    with open(path, "rb") as fd:
        data = fd.read(maximum + 1)
    if not data or len(data) > maximum:
        raise DisplayCalError("invalid read length")
    return data


class DisplayCalFWCollection(object):
    def __init__(self, path=None):
        self.fwfiles = []
        files = {}
        if path is None:
            self._load_factory(FACTORY_DIR, files)
        else:
            self._load_factory(os.path.join(path, "com.apple.factorydata"), files)
            self._load_staged(path, files)
        self.fwfiles = sorted(files.items())

    def files(self):
        return self.fwfiles

    def _add(self, files, name, data):
        fwf = FWFile(name, data)
        if name in files and files[name] != fwf:
            raise ValueError(f"Conflicting display calibration output {name}")
        files[name] = fwf

    def _load_factory(self, factory_dir, files):
        try:
            if not stat.S_ISDIR(os.lstat(factory_dir).st_mode):
                return
            entries = sorted(os.listdir(factory_dir))
        except OSError:
            return

        for prefix, out_name, extractor in (
            ("ADCL-", ADCL_FILENAME, extract_adcl),
            ("dCfg-", DCFG_FILENAME, extract_dcfg),
        ):
            matches = []
            for name in entries:
                if not name.startswith(prefix):
                    continue
                try:
                    if stat.S_ISREG(os.lstat(os.path.join(factory_dir, name)).st_mode):
                        matches.append(name)
                except OSError:
                    continue
            if not matches:
                continue
            if len(matches) > 1:
                log.warning(
                    "Several display calibration records for %s (%d); none collected",
                    prefix, len(matches),
                )
                continue
            src = os.path.join(factory_dir, matches[0])
            try:
                raw = _read_regular(src, MAX_RECORD_BYTES)
                payload = extractor(raw)
            except (OSError, DisplayCalError) as e:
                log.warning("Unable to read display calibration %s: %s", prefix, e)
                continue
            self._add(files, out_name, payload)
            log.info("  Collected %s (%d bytes)", out_name, len(payload))

    def _load_staged(self, root, files):
        display_dir = os.path.join(root, "display")
        try:
            if not stat.S_ISDIR(os.lstat(display_dir).st_mode):
                return
        except OSError:
            return

        for board in sorted(os.listdir(display_dir)):
            if not BOARD_RE.match(board):
                log.warning("display-cal: Skipping an invalid board directory.")
                continue
            board_dir = os.path.join(display_dir, board)
            try:
                if not stat.S_ISDIR(os.lstat(board_dir).st_mode):
                    continue
            except OSError:
                continue

            total = 0
            count = 0
            board_tables = {}
            budget_exceeded = False
            dven_name = f"{board}-dven.im4p"
            for entry in sorted(os.listdir(board_dir)):
                if not FILE_NAME_RE.match(entry):
                    log.warning("display-cal: Skipping an invalid filename in %s.", board)
                    continue
                src = os.path.join(board_dir, entry)
                if entry == dven_name:
                    try:
                        raw = _read_regular(src, MAX_RECORD_BYTES)
                        payload = extract_dven(raw)
                    except (OSError, DisplayCalError) as e:
                        log.warning("display-cal: Skipping %s/%s: %s", board, entry, e)
                        continue
                    out_name = dven_filename(board)
                    self._add(files, out_name, payload)
                    log.info("  Collected %s (%d bytes)", out_name, len(payload))
                    continue
                if entry == "dven.bin" or entry.endswith(".im4p"):
                    log.warning("display-cal: Skipping reserved filename in %s.", board)
                    continue
                if count >= MAX_BOARD_FILES:
                    log.warning("display-cal: Too many files in %s; skipping tables.", board)
                    budget_exceeded = True
                    break
                try:
                    data = _read_regular(src, MAX_RECORD_BYTES)
                except (OSError, DisplayCalError) as e:
                    log.warning("display-cal: Skipping %s/%s: %s", board, entry, e)
                    continue
                if len(data) < 12 or data[:4] != LCDA_MAGIC:
                    log.warning("display-cal: Skipping non-LCDA table %s/%s.", board, entry)
                    continue
                if total + len(data) > MAX_BOARD_BYTES:
                    log.warning("display-cal: Size budget exceeded for %s; skipping tables.", board)
                    budget_exceeded = True
                    break
                total += len(data)
                count += 1
                board_tables[table_filename(board, entry)] = data
            if not budget_exceeded:
                for out_name, data in sorted(board_tables.items()):
                    self._add(files, out_name, data)
                    log.info("  Collected %s (%d bytes)", out_name, len(data))
