# SPDX-License-Identifier: MIT
"""tools/bootpolicy/iscp.py guards, run against an in-memory fake apfuse (no device, no hardware):
writes refused without exclusive access, no-overwrite, blessed-generation remove guard, no residue after a
failed write, stale temp refused."""
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "tools" / "bootpolicy"))
import iscp as isc  # noqa: E402

VG = "11111111-2222-3333-4444-555555555555"
BLESSED = ("A" * 96)
NEWLPNH = ("B" * 96)


def make_fake_apfuse(fail_on=None, fail_after=None):
    """In-memory apfuse: supports walk/create/write/cat/mv/rm as iscp.py calls them.
    fail_on (a verb, e.g. 'write') makes that command return nonzero once (mid-operation failure)."""
    store = {}
    state = {"fail_on": fail_on, "fail_after": fail_after}
    calls = []

    def run(args, data=None):
        cmd = args[0]
        calls.append(cmd)
        pos = [a for a in args[1:] if not a.startswith("--")]  # drop --volume=.. and dev path tail
        # the device path is the last positional; strip it
        if cmd == state["fail_on"]:
            state["fail_on"] = None
            return 1, b"", b"injected failure"
        if cmd == "walk":
            lines = "".join(f"{p}\t-\n" for p in sorted(store))
            return 0, lines.encode(), b""
        if cmd == "create":
            path = pos[1]
            if state["fail_after"] == "create-collision":
                state["fail_after"] = None
                store[path] = b"OTHER CALLER"
                return 1, b"", b"exists"
            store[path] = b""
            return 0, b"", b""
        if cmd == "write":
            path = pos[1]
            store[path] = data
            return 0, b"", b""
        if cmd == "cat":
            path = pos[0]
            return (0, store[path], b"") if path in store else (1, b"", b"no such file")
        if cmd == "mv":
            src, dst = pos[0], pos[1]
            store[dst] = store.pop(src)
            if state["fail_after"] in ("mv", "mv-other-bytes"):
                if state["fail_after"] == "mv-other-bytes":
                    store[dst] = b"OTHER"
                state["fail_after"] = None
                return 1, b"", b"rename reported failure after taking effect"
            return 0, b"", b""
        if cmd == "rm":
            path = pos[0]
            store.pop(path, None)
            return 0, b"", b""
        if cmd == "mkdir":
            return 0, b"", b""
        return 1, b"", f"unhandled {cmd}".encode()

    run.calls = calls
    return run, store


def test_no_write_without_exclusive():
    run, store = make_fake_apfuse()
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        for call in (lambda: io.put(VG, f"{NEWLPNH}.recovery.img4", b"x"),
                     lambda: io.ensure_dir(VG),
                     lambda: io.remove(VG, f"{NEWLPNH}.img4", BLESSED)):
            try:
                call()
                raise AssertionError("write ran without exclusive access")
            except isc.IscpError as e:
                assert "exclusive" in str(e), e


def test_exclusive_put_and_no_overwrite():
    run, store = make_fake_apfuse()
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        assert io._excl_fd is not None
        h = io.put(VG, f"{NEWLPNH}.img4", b"POLICY")
        assert store[f"/{VG}/LocalPolicy/{NEWLPNH}.img4"] == b"POLICY"
        assert len(h) == 12
        # atomic no-overwrite: same name again is refused
        try:
            io.put(VG, f"{NEWLPNH}.img4", b"OTHER")
            raise AssertionError("overwrote an existing policy")
        except isc.IscpError as e:
            assert "overwrite" in str(e), e
        io.release_exclusive()
        assert io._excl_fd is None


def test_remove_guard():
    run, store = make_fake_apfuse()
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        # seed a blessed file and a new-generation file
        store[f"/{VG}/LocalPolicy/{BLESSED}.img4"] = b"BLESSED"
        store[f"/{VG}/LocalPolicy/{NEWLPNH}.img4"] = b"NEW"
        # refuse to remove a blessed-generation name (bytes lpnh form too)
        try:
            io.remove(VG, f"{BLESSED}.img4", bytes.fromhex(BLESSED))
            raise AssertionError("removed a blessed-generation file")
        except isc.IscpError as e:
            assert "blessed" in str(e).lower(), e
        assert f"/{VG}/LocalPolicy/{BLESSED}.img4" in store
        # remove a non-blessed name
        io.remove(VG, f"{NEWLPNH}.img4", bytes.fromhex(BLESSED))
        assert f"/{VG}/LocalPolicy/{NEWLPNH}.img4" not in store
        io.release_exclusive()


def test_put_midwrite_cleans_temp():
    # a failure during the write leaves NO temp and NO final (interrupted-rename residue)
    run, store = make_fake_apfuse(fail_on="write")
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        try:
            io.put(VG, f"{NEWLPNH}.img4", b"POLICY")
            raise AssertionError("put should have failed on write")
        except isc.IscpError:
            pass
        leftovers = [k for k in store if k.startswith(f"/{VG}/LocalPolicy/")]
        assert leftovers == [], f"temp/final residue left after mid-write failure: {leftovers}"
        assert io.residue(VG, NEWLPNH) == [], "residue() should report a clean group"
        io.release_exclusive()


def test_put_refuses_stale_temp():
    # atomic no-overwrite also guards against a pre-existing temp
    run, store = make_fake_apfuse()
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        store[f"/{VG}/LocalPolicy/.lnx-{NEWLPNH[:8]}-img4.tmp"] = b"STALE"
        try:
            io.put(VG, f"{NEWLPNH}.img4", b"X")
            raise AssertionError("put should refuse with a stale temp present")
        except isc.IscpError as e:
            assert "stale temp" in str(e), e
        io.release_exclusive()



def test_put_ambiguous_rename_removes_final():
    # the rename takes effect but the command reports failure: the final must not be left behind
    run, store = make_fake_apfuse(fail_after="mv")
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        try:
            io.put(VG, f"{NEWLPNH}.img4", b"POLICY")
            raise AssertionError("put should have failed on the rename")
        except isc.IscpError:
            pass
        leftovers = [k for k in store if k.startswith(f"/{VG}/LocalPolicy/")]
        assert leftovers == [], f"final/temp left after an ambiguous rename: {leftovers}"
        io.release_exclusive()


def test_residue_listing_failure_is_not_clean():
    run, store = make_fake_apfuse(fail_on="walk")
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        try:
            io.residue(VG, NEWLPNH)
            raise AssertionError("residue() reported clean although the listing failed")
        except isc.IscpError:
            pass


def test_remove_refuses_malformed_blessed():
    run, store = make_fake_apfuse()
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        store[f"/{VG}/LocalPolicy/{BLESSED}.img4"] = b"BLESSED"
        for bad in ("", b"", "A" * 95, "Z" * 96, b"\x00" * 47, None):
            try:
                io.remove(VG, f"{BLESSED}.img4", bad)
                raise AssertionError(f"remove ran with blessed value {bad!r}")
            except isc.IscpError:
                pass
        assert f"/{VG}/LocalPolicy/{BLESSED}.img4" in store
        io.release_exclusive()


def test_failed_put_preserves_unrelated_final():
    # create fails, no rename is attempted, and a final appears meanwhile (another writer): it must survive
    run, store = make_fake_apfuse(fail_on="create")
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        real_names = io.names

        def names_then_foreign(vgid):
            out = real_names(vgid)
            if "create" in run.calls:
                store[f"/{VG}/LocalPolicy/{NEWLPNH}.img4"] = b"FOREIGN"
            return out | ({f"{NEWLPNH}.img4"} if "create" in run.calls else set())

        io.names = names_then_foreign
        try:
            io.put(VG, f"{NEWLPNH}.img4", b"POLICY")
            raise AssertionError("put should have failed on create")
        except isc.IscpError:
            pass
        assert "mv" not in run.calls and "rm" not in run.calls, run.calls
        assert store.get(f"/{VG}/LocalPolicy/{NEWLPNH}.img4") == b"FOREIGN"
        io.release_exclusive()


def test_ambiguous_rename_without_ownership_is_unknown():
    # the rename was attempted but the final does not hold our bytes: keep it and report UNKNOWN
    run, store = make_fake_apfuse(fail_after="mv-other-bytes")
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        try:
            io.put(VG, f"{NEWLPNH}.img4", b"POLICY")
            raise AssertionError("put should have failed on the rename")
        except isc.IscpError as e:
            assert "UNKNOWN" in str(e), e
        assert store.get(f"/{VG}/LocalPolicy/{NEWLPNH}.img4") == b"OTHER"
        io.release_exclusive()


def test_create_collision_preserves_foreign_temp():
    # another caller's temp appears and our create reports a collision: that temp must survive
    run, store = make_fake_apfuse(fail_after="create-collision")
    with tempfile.NamedTemporaryFile() as dev:
        io = isc.Iscp(dev.name, "/bin/true", run=run, log=lambda *a: None)
        io.acquire_exclusive()
        try:
            io.put(VG, f"{NEWLPNH}.img4", b"POLICY")
            raise AssertionError("put should have failed on create")
        except isc.IscpError as e:
            assert "UNKNOWN" in str(e), e
        assert "rm" not in run.calls, run.calls
        assert store.get(f"/{VG}/LocalPolicy/.lnx-{NEWLPNH[:8]}-img4.tmp") == b"OTHER CALLER"
        io.release_exclusive()

class IscpGuards(unittest.TestCase):
    def test_no_write_without_exclusive(self):
        test_no_write_without_exclusive()

    def test_exclusive_put_and_no_overwrite(self):
        test_exclusive_put_and_no_overwrite()

    def test_remove_guard(self):
        test_remove_guard()

    def test_put_midwrite_cleans_temp(self):
        test_put_midwrite_cleans_temp()

    def test_put_refuses_stale_temp(self):
        test_put_refuses_stale_temp()

    def test_put_ambiguous_rename_removes_final(self):
        test_put_ambiguous_rename_removes_final()

    def test_residue_listing_failure_is_not_clean(self):
        test_residue_listing_failure_is_not_clean()

    def test_remove_refuses_malformed_blessed(self):
        test_remove_refuses_malformed_blessed()

    def test_failed_put_preserves_unrelated_final(self):
        test_failed_put_preserves_unrelated_final()

    def test_ambiguous_rename_without_ownership_is_unknown(self):
        test_ambiguous_rename_without_ownership_is_unknown()

    def test_create_collision_preserves_foreign_temp(self):
        test_create_collision_preserves_foreign_temp()


if __name__ == "__main__":
    unittest.main()
