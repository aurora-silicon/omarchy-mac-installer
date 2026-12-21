# SPDX-License-Identifier: MIT
"""Synthetic ESP writer and read-only verifier for esp-job-reset.sh."""
import ctypes
import hashlib
import json
import os
from pathlib import Path
import runpy
import stat
import sys
from types import SimpleNamespace
from unittest.mock import patch


def publish(directory, digest):
    # Exercise the installed entry point. Only owner and APFS inputs are synthetic.
    command = runpy.run_path("/usr/bin/aurora-upgrade")
    owner = command["aurora_owner"]
    group = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
    account = owner.OwnerAccount("example", "11111111-1111-4111-8111-111111111111")
    result = SimpleNamespace(volume_group=group, owners=(account,))
    upgrade = object.__new__(command["Upgrade"])
    upgrade.discover_owners = lambda: result
    upgrade.requested_owner = account.username
    upgrade.esp_dir = directory
    upgrade.name = "Aurora"
    upgrade.stub = "/fixture/stub"
    upgrade.apfuse = "/fixture/apfuse"

    def inspect(argv):
        assert argv[0] == upgrade.apfuse and argv[-1] == upgrade.stub
        outputs = {
            "info": (f"volume slot 1: Aurora\n  group uuid {group}\n"
                     "  uuid BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB\n"
                     "  role system(0x0001)\n  encrypted false\n  sealed false\n"),
            "walk": ("/Finish Installation.app/Contents/Resources/boot.bin"
                     f"\tf\t0644\t0\t80\t1\t3\t0\t0\t0\t8\t{digest}\n"),
        }
        return 0, outputs[argv[1]].encode(), b""

    with patch.object(owner, "_default_run", side_effect=inspect):
        path = upgrade.stage_owner_job(stage1_object="boot.bin", stage1_sha256=digest)
    assert path == directory / "stage1-job.json"
    assert owner.read_stage1_job(path)["stage1_sha256"] == digest


def inventory(root):
    files = [(str(p.relative_to(root)), hashlib.sha256(p.read_bytes()).hexdigest())
             for p in sorted(root.rglob("*")) if p.is_file()]
    print("INVENTORY", files, flush=True)


def interrupt(root, directory, digest, cut):
    # Both flush operations use the directory fd. Count them in execution
    # order so an order regression still resets after the first one.
    fsync = os.fsync
    replace = os.replace
    syncfs = ctypes.CDLL(None, use_errno=True).syncfs
    flushes = iter(("first", "second"))

    def checkpoint(step):
        if cut != step:
            return
        if cut in ("first", "second"):
            job = json.loads((directory / "stage1-job.json").read_bytes())
            assert job["stage1_sha256"] == digest
            inventory(root)
        else:
            print("INVENTORY pending", flush=True)
        os._exit(0)  # PID 1 drains the console and resets the guest.

    def checked_replace(*args, **kwargs):
        replace(*args, **kwargs)
        checkpoint("rename")

    def file_or_directory(fd):
        fsync(fd)
        checkpoint(next(flushes) if stat.S_ISDIR(os.fstat(fd).st_mode) else "file")

    def filesystem(fd):
        result = syncfs(fd)
        if result == 0:
            checkpoint(next(flushes))
        return result

    with (
        patch.object(os, "fsync", file_or_directory),
        patch.object(os, "replace", checked_replace),
        patch.object(ctypes, "CDLL", return_value=SimpleNamespace(syncfs=filesystem)),
    ):
        publish(directory, digest)
    raise AssertionError(f"missed reset after {cut}")


def main(mode):
    root = Path("/mnt")
    if not __debug__ or not root.is_mount() or os.getppid() != 1:
        raise RuntimeError("run only through the QEMU test")
    previous = root / "aurora"
    reserved = previous / ("b" * 32)
    destinations = {"replace": previous, "create": previous / ("a" * 32), "reserved": reserved}
    control = root / "control"
    if mode == "seed":
        publish(previous, hashlib.sha256(b"old").hexdigest())
        reserved.mkdir()
        control.write_bytes(b"preserve")
    assert control.read_bytes() == b"preserve"
    if mode not in ("seed", "cold"):
        style, cut = mode.split("-")
        directory = destinations[style]
        digest = hashlib.sha256(b"new").hexdigest()
        if cut != "return":
            interrupt(root, directory, digest, cut)
        publish(directory, digest)
    inventory(root)


if __name__ == "__main__":
    main(sys.argv[1])
