# SPDX-License-Identifier: MIT
"""Write LocalPolicy files to the iSCPreboot volume from Linux.

Uses the apfuse CLI (apfs-linux-rs) directly on the UNMOUNTED iSCPreboot partition; every create, write and
mv is one APFS checkpoint. Crash-safe order per file: create <dir>/.lnx-<name>.tmp, write the bytes, read them
back and compare, then mv to the final name. It never overwrites an existing name. It removes a file only
through remove(), which refuses any name of the blessed generation, so a rollback of files staged for a run
that was not committed can never delete the policy iBoot boots. A failed put() removes what it left, including a
final whose rename took effect but was reported as failed, and raises if it cannot prove that cleanup.

Exclusive device access: every write, mkdir and remove must run between acquire_exclusive() and
release_exclusive(). acquire_exclusive() opens the block device O_RDWR|O_EXCL, which fails if the device is
mounted or already claimed and blocks any mount while held, so the guarantee spans the separate apfuse
subprocesses. Each write also re-checks /proc/mounts. `run` is injectable for tests.
"""
import fcntl
import hashlib
import os
import re
import subprocess

UUID_RE = re.compile(r"^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$")
LPNH_RE = re.compile(r"^([0-9A-F]{96})\.(img4|recovery\.img4|fuos\.im4m)$")
VOLUME = "--volume=0"  # iSCPreboot is slot 0 of the iSCPreboot container (checked by role in check_device)


class IscpError(Exception):
    pass


def _lpnh_hex(value):
    """A nonce hash as 96 upper-case hex digits. Accepts 48 bytes or a 96-hex string; anything else is refused,
    so an empty or malformed value can never weaken the blessed-generation guard."""
    if isinstance(value, (bytes, bytearray)):
        if len(value) != 48:
            raise IscpError(f"nonce hash must be 48 bytes, got {len(value)}")
        return bytes(value).hex().upper()
    if isinstance(value, str) and re.fullmatch(r"[0-9A-Fa-f]{96}", value):
        return value.upper()
    raise IscpError("nonce hash must be 48 bytes or 96 hex digits")


class Iscp:
    def __init__(self, dev, apfuse, run=None, log=print):
        self.dev, self.apfuse, self.log = dev, apfuse, log
        self.run = run or self._run
        self._excl_fd = None

    def _run(self, args, data=None):
        p = subprocess.run([self.apfuse] + args, input=data, capture_output=True, timeout=120)
        return p.returncode, p.stdout, p.stderr

    def _check_not_mounted(self):
        real = os.path.realpath(self.dev)
        for line in open("/proc/mounts"):
            if os.path.realpath(line.split()[0]) == real:
                raise IscpError(f"{self.dev} is mounted")

    def acquire_exclusive(self):
        """Claim the block device for the write interval. O_EXCL fails (EBUSY) if it is mounted or already
        claimed, and prevents any mount while held. Must bracket every write/mkdir/remove."""
        if self._excl_fd is not None:
            raise IscpError("exclusive access already held")
        self._check_not_mounted()
        try:
            fd = os.open(self.dev, os.O_RDWR | os.O_EXCL | getattr(os, "O_CLOEXEC", 0))
        except OSError as e:
            raise IscpError(f"cannot claim {self.dev} exclusively (mounted or in use): {e}")
        self._excl_fd = fd
        self.log(f"iscp: EXCLUSIVE device access acquired on {self.dev} (O_RDWR|O_EXCL; not mounted, mount blocked)")

    def release_exclusive(self):
        if self._excl_fd is not None:
            os.close(self._excl_fd)
            self._excl_fd = None
            self.log("iscp: exclusive device access released")

    def _require_excl(self):
        if self._excl_fd is None:
            raise IscpError("write attempted without exclusive access (call acquire_exclusive() first)")
        self._check_not_mounted()  # re-assert before every raw write

    def _ok(self, args, data=None):
        rc, out, err = self.run(args, data)
        if rc != 0:
            raise IscpError(f"apfuse {args[0]} rc {rc}: {err.decode(errors='replace').strip()[:200]}")
        return out

    def check_device(self):
        """Refuse a mounted device; require volume slot 0 to be the iSCPreboot preboot-role volume."""
        real = os.path.realpath(self.dev)
        for line in open("/proc/mounts"):
            if os.path.realpath(line.split()[0]) == real:
                raise IscpError(f"{self.dev} is mounted")
        info = self._ok(["info", self.dev]).decode()
        m = re.search(r"volume slot 0: (\S+)\n(?:.*\n)*?\s+role\s+(\S+)", info)
        if not m or m.group(1) != "iSCPreboot" or not m.group(2).startswith("preboot"):
            raise IscpError("volume slot 0 is not the iSCPreboot preboot volume")

    def listing(self):
        """{VGID: {lpnh_hex: {suffix: path}}} for every <VGID>/LocalPolicy/<lpnh>.<suffix>."""
        out = self._ok(["walk", VOLUME, "--no-xattrs", "--no-content", self.dev]).decode()
        groups = {}
        for line in out.splitlines():
            path = line.split("\t", 1)[0]
            parts = path.strip("/").split("/")
            if len(parts) == 3 and parts[1] == "LocalPolicy" and UUID_RE.match(parts[0]):
                m = LPNH_RE.match(parts[2])
                if m:
                    groups.setdefault(parts[0], {}).setdefault(m.group(1), {})[m.group(2)] = path
        return groups

    def names(self, vgid):
        out = self._ok(["walk", VOLUME, "--no-xattrs", "--no-content", self.dev]).decode()
        pre = f"/{vgid}/LocalPolicy/"
        return {l.split("\t", 1)[0][len(pre):] for l in out.splitlines() if l.startswith(pre)}

    def cat(self, path):
        return self._ok(["cat", path, VOLUME, self.dev])

    def has_dir(self, vgid):
        out = self._ok(["walk", VOLUME, "--no-xattrs", "--no-content", self.dev]).decode()
        return any(l.split("\t", 1)[0] == f"/{vgid}/LocalPolicy" for l in out.splitlines())

    def ensure_dir(self, vgid):
        self._require_excl()
        if not UUID_RE.match(vgid):
            raise IscpError("bad VGID")
        out = self._ok(["walk", VOLUME, "--no-xattrs", "--no-content", self.dev]).decode()
        paths = {l.split("\t", 1)[0] for l in out.splitlines()}
        for p, mode in ((f"/{vgid}", "0755"), (f"/{vgid}/LocalPolicy", "0755")):
            if p not in paths:
                self._ok(["mkdir", mode, p, VOLUME, self.dev])
                self.log(f"iscp: mkdir {p.split('/')[-1] if 'LocalPolicy' in p else '<VGID>'}")

    def put(self, vgid, name, data):
        """Write one file crash-safely and publish it by rename. Returns the first 12 hex digits of its sha256.
        Refuses if the final name already exists. On any error the temp, and the final if the rename took effect
        (even when the rename command itself reported a failure) when it provably holds our bytes, are removed and the error is re-raised. If
        that cleanup cannot be verified, IscpError says the state is UNKNOWN or INCOMPLETE instead."""
        self._require_excl()
        if not UUID_RE.match(vgid) or not LPNH_RE.match(name):
            raise IscpError("bad VGID or policy file name")
        existing = self.names(vgid)
        if name in existing:
            raise IscpError(f"refusing to overwrite existing {name[:8]}..{name[96:]}")
        d = f"/{vgid}/LocalPolicy"
        tmp_name = f".lnx-{name[:8]}-{name[97:]}.tmp"
        tmp = f"{d}/{tmp_name}"
        if tmp_name in existing:
            raise IscpError("stale temp file present; inspect by hand")
        created = renamed = False  # ownership evidence for cleanup: our create succeeded / our rename was attempted
        try:
            self._ok(["create", "0644", tmp, VOLUME, self.dev])
            created = True
            self._ok(["write", "0", tmp, VOLUME, self.dev], data)
            back = self.cat(tmp)
            if back != data:
                raise IscpError(f"read-back mismatch on temp ({len(back)} != {len(data)} B)")
            renamed = True
            self._ok(["mv", tmp, f"{d}/{name}", VOLUME, self.dev])
            final = self.cat(f"{d}/{name}")
            if final != data:
                raise IscpError("read-back mismatch after rename")
        except Exception as err:
            self._undo_put(vgid, d, name, tmp, data, created, renamed, err)
            raise
        h = hashlib.sha256(data).hexdigest()[:12]
        self.log(f"iscp: wrote {name[:8]}..{name[96:]} {len(data)} B sha {h}")
        return h

    def _undo_put(self, vgid, d, name, tmp, data, created, renamed, err):
        """Remove what a failed put() left, and nothing else. Each path is deleted only with ownership evidence:
        the temp only if our create succeeded; the final only if our rename was attempted, the temp is gone (it
        moved) and the final holds exactly our bytes. Anything else is preserved. If a path is present whose
        ownership cannot be shown, or the group cannot be listed, or a removal does not take, IscpError (chained
        to err) says the state is UNKNOWN or INCOMPLETE, so the caller never mistakes an unchecked state for a
        clean one."""
        tmp_name = tmp.rsplit("/", 1)[1]
        try:
            present = self.names(vgid)
        except Exception as e:
            raise IscpError(f"put failed ({err!r}) and the group cannot be listed: state UNKNOWN") from e
        problems, mine = [], []
        if tmp_name in present:
            if created:
                mine.append(tmp_name)
            else:
                problems.append(f"{tmp_name} present but our create did not succeed: preserved, state UNKNOWN")
        if renamed and name in present and tmp_name not in present:
            try:
                owned = self.cat(f"{d}/{name}") == data
            except Exception as e:
                raise IscpError(f"put failed ({err!r}); {name[:12]} present, its content unreadable: state UNKNOWN") from e
            if owned:
                mine.append(name)
            else:
                problems.append(f"{name[:12]} present with other content after the rename: preserved, state UNKNOWN")
        for leftover_name in mine:
            try:
                self._ok(["rm", f"{d}/{leftover_name}", VOLUME, self.dev])
                if leftover_name in self.names(vgid):
                    problems.append(f"{leftover_name[:12]} still present after rm")
            except Exception as e:
                problems.append(f"{leftover_name[:12]}: {e!r}")
        if problems:
            raise IscpError(f"put failed ({err!r}) and cleanup is INCOMPLETE: {'; '.join(problems)}") from err

    def remove(self, vgid, name, blessed_lpnh):
        """Remove ONE policy file. Refuses any name of the blessed generation (blessed_lpnh), so a rollback
        can never delete what iBoot boots. Used only to undo inert new-generation files on a non-committed run.
        blessed_lpnh is the 96-hex (or 48-byte) lpnh of the current blessed generation."""
        self._require_excl()
        if not UUID_RE.match(vgid) or not LPNH_RE.match(name):
            raise IscpError("bad VGID or policy file name")
        bl = _lpnh_hex(blessed_lpnh)
        if name.upper().startswith(bl + "."):
            raise IscpError(f"REFUSING to remove a blessed-generation file {name[:8]}..")
        path = f"/{vgid}/LocalPolicy/{name}"
        if name not in self.names(vgid):
            self.log(f"iscp: remove {name[:8]}..{name[96:]} skipped (not present)")
            return
        self._ok(["rm", path, VOLUME, self.dev])
        if name in self.names(vgid):
            raise IscpError(f"remove of {path} did not take")
        self.log(f"iscp: removed {name[:8]}..{name[96:]} (rollback)")

    def residue(self, vgid, proposed_lpnh):
        """List any files for the PROPOSED generation (its policies or our temps) still present in a group.
        Used after a rollback to prove the disk is clean; a non-empty result means the rollback is INCOMPLETE."""
        p = _lpnh_hex(proposed_lpnh)
        present = self.names(vgid)  # a listing failure propagates: an unverified rollback is never "clean"
        return sorted(n for n in present if n.upper().startswith(p + ".") or n.startswith(".lnx-"))

    def verify(self):
        rc, out, err = self.run(["verify", self.dev])
        text = (out + err).decode(errors="replace")
        bad = [l for l in text.splitlines() if re.search(r"error|fail|mismatch|differ", l, re.I)
               and not re.search(r" 0 hash mismatches", l)]
        return rc == 0 and not bad, bad[:5]
