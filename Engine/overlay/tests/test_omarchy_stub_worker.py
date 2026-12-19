# SPDX-License-Identifier: MIT
"""Unit tests for the standalone stub & firmware Python worker."""

from __future__ import annotations

import ast
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SRC_DIR = Path(__file__).resolve().parents[1] / "src"
if str(SRC_DIR) not in sys.path:
    sys.path.insert(0, str(SRC_DIR))

import omarchy_als  # noqa: E402
import omarchy_apple_aea  # noqa: E402
import omarchy_isp  # noqa: E402
import omarchy_mesa  # noqa: E402
import omarchy_mt7932  # noqa: E402
import omarchy_mt7932_policy  # noqa: E402
import omarchy_stub_worker as worker  # noqa: E402
import omarchy_wifi  # noqa: E402


FORBIDDEN_CONTROL_PLANE_MODULES = frozenset(
    {
        "main",
        "omarchy_runtime",
        "omarchy_planner",
        "omarchy_execution",
        "omarchy_contract",
        "omarchy_stage1",
        "omarchy_image",
        "omarchy_recovery",
        "omarchy_asahi",
        "omarchy_repair",
        "omarchy_firmware",
        "omarchy_chip",
        "omarchy_macho",
        "osinstall",
        "m1n1",
    }
)

ALLOWED_NON_STDLIB_MODULES = frozenset(
    {
        "asahi_firmware",
        "diskutil",
        "stub",
        "system",
        "util",
        "omarchy_als",
        "omarchy_apple_aea",
        "omarchy_isp",
        "omarchy_mesa",
        "omarchy_mt7932",
        "omarchy_mt7932_policy",
        "omarchy_wifi",
    }
)

PERIPHERAL_MODULES = (
    "omarchy_als",
    "omarchy_apple_aea",
    "omarchy_isp",
    "omarchy_mesa",
    "omarchy_mt7932",
    "omarchy_mt7932_policy",
    "omarchy_wifi",
)

SOURCE_VGID = "11111111-2222-4333-8444-555555555555"
STUB_VGID = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE"
STUB_PREBOOT_VGID = "66666666-7777-4888-8999-AAAAAAAAAAAA"
PART_UUID = "99999999-AAAA-4BBB-8CCC-DDDDDDDDDDDD"


def _isp_blob(entry, fill_byte):
    aligned = (entry.size + 63) & ~63
    header = struct.pack(
        ">8I",
        entry.magic,
        1,
        0,
        0,
        0x01000000,
        0x00010000,
        0,
        0x03C00000,
    )
    payload = header + bytes([fill_byte]) * (aligned - len(header))
    rem = len(payload) % omarchy_isp.ALIGNMENT
    if rem:
        payload += b"\x00" * (omarchy_isp.ALIGNMENT - rem)
    return payload


class ReferenceCPIO:
    """Matches upstream asahi_firmware/cpio.py newc writer with hardlink nlink backpatching."""

    DIR = 0o040755
    FILE = 0o100644

    def __init__(self, filename):
        self.fd = open(filename, "wb")
        self.closed = False
        self.dirs = set()
        self.inode = 1
        self.nlink = {}
        self.nlinkoff = {}
        self.inodemap = {}

    def cpio_hdr(self, name, mode, size, target=None):
        if target is not None:
            inode = self.inodemap[target]
            self.nlink[inode] += 1
            pos = self.fd.tell()
            for off in self.nlinkoff[inode]:
                self.fd.seek(off)
                self.fd.write(b"%08x" % self.nlink[inode])
            self.fd.seek(pos)
        else:
            inode = self.inode
            self.inode += 1
            self.nlink[inode] = 1
            self.nlinkoff[inode] = []

        self.inodemap[name] = inode
        pos = self.fd.tell()
        if pos & 3:
            self.fd.write(bytes(4 - (pos & 3)))
        self.fd.write(b"070701")
        self.nlinkoff[inode].append(self.fd.tell() + 8 * 4)
        hdr = [inode, mode, 0, 0, self.nlink[inode], 0, size, 0, 0, 0, 0, len(name) + 1, 0]
        self.fd.write(b"".join(b"%08x" % value for value in hdr))
        self.fd.write(name.encode("ascii") + b"\x00")
        pos = self.fd.tell()
        if pos & 3:
            self.fd.write(bytes(4 - (pos & 3)))

    def addfile(self, ti, fd):
        path = ""
        for comp in ti.name.split("/")[:-1]:
            if not comp:
                continue
            path = os.path.join(path, comp)
            if path not in self.dirs:
                self.cpio_hdr(path, self.DIR, 0)
                self.dirs.add(path)
        if ti.type == tarfile.LNKTYPE:
            self.cpio_hdr(ti.name, self.FILE, 0, ti.linkname)
        elif ti.type == tarfile.REGTYPE:
            self.cpio_hdr(ti.name, self.FILE, ti.size)
            self.fd.write(fd.read())
        else:
            raise AssertionError(f"unsupported tar type {ti.type}")

    def close(self):
        if self.closed:
            return
        self.closed = True
        self.cpio_hdr("TRAILER!!!", self.FILE, 0)
        self.fd.close()


class ReferenceFWFile:
    def __init__(self, name, data):
        self.name = name
        self.data = data
        self.sha = hashlib.sha256(data).hexdigest()


class ReferenceFWPackage:
    """Matches upstream asahi_firmware/core.py FWPackage output contract."""

    UBOOT_FILES = {"asmedia/asm2214a-apple.bin"}

    def __init__(self, path):
        self.closed = False
        self.path = path
        self.tar_path = os.path.join(path, "firmware.tar")
        self.cpio_path = os.path.join(path, "firmware.cpio")
        self.tarfile = tarfile.open(self.tar_path, mode="w")
        self.cpiofile = ReferenceCPIO(self.cpio_path)
        self.hashes = {}
        self.manifest = []

    def add_file(self, name, data):
        ti = tarfile.TarInfo(name)
        fd = None
        if data.sha in self.hashes:
            ti.type = tarfile.LNKTYPE
            ti.linkname = self.hashes[data.sha]
            self.manifest.append(f"LINK {name} {ti.linkname}")
        else:
            ti.type = tarfile.REGTYPE
            ti.size = len(data.data)
            fd = io.BytesIO(data.data)
            self.hashes[data.sha] = name
            self.manifest.append(f"FILE {name} SHA256 {data.sha}")

        self.tarfile.addfile(ti, fd)
        if fd is not None:
            fd.seek(0)
        ti.name = os.path.join("vendorfw", ti.name)
        if ti.linkname:
            ti.linkname = os.path.join("vendorfw", ti.linkname)
        self.cpiofile.addfile(ti, fd)

        if name in self.UBOOT_FILES:
            out_path = os.path.join(self.path, "u-boot", name)
            os.makedirs(os.path.dirname(out_path), exist_ok=True)
            with open(out_path, "wb") as out:
                out.write(data.data)

    def add_files(self, items):
        for name, data in items:
            self.add_file(name, data)

    def close(self):
        if self.closed:
            return
        self.closed = True
        ti = tarfile.TarInfo("vendorfw/.vendorfw.manifest")
        ti.type = tarfile.REGTYPE
        buf = io.BytesIO("".join(line + "\n" for line in self.manifest).encode("ascii"))
        ti.size = len(buf.getvalue())
        self.cpiofile.addfile(ti, buf)
        self.tarfile.close()
        self.cpiofile.close()
        with open(os.path.join(self.path, "manifest.txt"), "w", encoding="utf-8") as fd:
            for line in self.manifest:
                fd.write(line + "\n")


class UpstreamISPBase:
    def __init__(self, source):
        self.fwfiles = []
        self.load(source)

    def files(self):
        return self.fwfiles


def _imported_top_level_modules(path: Path) -> set[str]:
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    found = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                found.add(alias.name.split(".", 1)[0])
        elif isinstance(node, ast.ImportFrom):
            if node.level == 0 and node.module:
                found.add(node.module.split(".", 1)[0])
        elif isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name) and node.func.id == "__import__":
                raise AssertionError(f"dynamic __import__ forbidden in {path.name}")
            if isinstance(node.func, ast.Attribute) and node.func.attr == "import_module":
                raise AssertionError(f"dynamic import_module forbidden in {path.name}")
    return found


class ImportIsolationTests(unittest.TestCase):
    def test_worker_has_zero_control_plane_imports_and_matches_strict_allowlist(self):
        worker_path = SRC_DIR / "omarchy_stub_worker.py"
        imported = _imported_top_level_modules(worker_path)
        self.assertEqual(imported & FORBIDDEN_CONTROL_PLANE_MODULES, set())
        stdlib = set(sys.stdlib_module_names)
        non_stdlib = imported - stdlib
        self.assertTrue(
            non_stdlib.issubset(ALLOWED_NON_STDLIB_MODULES),
            f"unexpected non-stdlib imports: {sorted(non_stdlib - ALLOWED_NON_STDLIB_MODULES)}",
        )
        # Ensure all peripheral firmware modules are wired in.
        self.assertTrue(set(PERIPHERAL_MODULES).issubset(non_stdlib))

    def test_peripheral_modules_have_zero_transitive_control_plane_imports(self):
        stdlib = set(sys.stdlib_module_names)
        for name in PERIPHERAL_MODULES:
            module_path = SRC_DIR / f"{name}.py"
            imported = _imported_top_level_modules(module_path)
            self.assertEqual(
                imported & FORBIDDEN_CONTROL_PLANE_MODULES,
                set(),
                f"{name}.py imports control-plane module(s): {imported & FORBIDDEN_CONTROL_PLANE_MODULES}",
            )
            non_stdlib = imported - stdlib
            self.assertTrue(
                non_stdlib.issubset(set(PERIPHERAL_MODULES)),
                f"{name}.py imports unexpected module(s): {non_stdlib}",
            )

    def test_fresh_interpreter_import_loads_no_control_plane_modules(self):
        code = (
            "import json, sys; import omarchy_stub_worker; "
            f"forbidden = {sorted(FORBIDDEN_CONTROL_PLANE_MODULES)!r}; "
            "print(json.dumps([m for m in forbidden if m in sys.modules]))"
        )
        env = {**os.environ, "PYTHONPATH": str(SRC_DIR)}
        result = subprocess.run(
            [sys.executable, "-c", code],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(json.loads(result.stdout), [])


class RequestValidationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.work_dir = self.root / "work"
        self.output_dir = self.root / "output"
        self.work_dir.mkdir(mode=0o700)
        self.output_dir.mkdir(mode=0o700)

    def _valid_request(self, **overrides):
        req = {
            "schema_version": 1,
            "target_partition": "disk0s4",
            "source_os_vgid": SOURCE_VGID,
            "ipsw": {
                "version": "26.6.2",
                "url": "https://updates.cdn-apple.com/UniversalMac_26.6.2_25G83_Restore.ipsw",
            },
            "work_dir": str(self.work_dir),
            "output_dir": str(self.output_dir),
        }
        req.update(overrides)
        return req

    def test_valid_request_parses_cleanly(self):
        req = worker.parse_request(
            self._valid_request(
                device_class="j715ap",
                expected_disk="disk0",
                expected_partition_uuid=PART_UUID.lower(),
                required_neo_peripherals=["radio"],
            )
        )
        self.assertEqual(req.schema_version, 1)
        self.assertEqual(req.target_partition, "disk0s4")
        self.assertEqual(req.source_os_vgid, SOURCE_VGID)
        self.assertEqual(req.expected_partition_uuid, PART_UUID)
        self.assertEqual(req.required_neo_peripherals, ("radio",))

    def test_rejects_unknown_and_missing_keys_and_bad_schema(self):
        with self.assertRaisesRegex(worker.InvalidRequestError, "unknown request keys"):
            worker.parse_request(self._valid_request(extra="nope"))

        req = self._valid_request()
        del req["source_os_vgid"]
        with self.assertRaisesRegex(worker.InvalidRequestError, "missing required"):
            worker.parse_request(req)

        for bad_schema in (0, 2, True, "1", None):
            with self.subTest(bad_schema=bad_schema):
                with self.assertRaisesRegex(worker.InvalidRequestError, "schema_version"):
                    worker.parse_request(self._valid_request(schema_version=bad_schema))

        with self.assertRaisesRegex(worker.InvalidRequestError, "unknown ipsw keys"):
            worker.parse_request(
                self._valid_request(
                    ipsw={"version": "26.6.2", "url": "https://example.com/a.ipsw", "extra": 1}
                )
            )

    def test_rejects_path_traversal_and_symlinks_and_world_writable_dirs(self):
        # Traversal
        with self.assertRaisesRegex(worker.InvalidRequestError, "path traversal"):
            worker.parse_request(self._valid_request(work_dir=str(self.work_dir) + "/../work"))
        with self.assertRaisesRegex(worker.InvalidRequestError, "absolute path"):
            worker.parse_request(self._valid_request(output_dir="relative/output"))

        # Leaf symlink
        sym_work = self.root / "sym-work"
        sym_work.symlink_to(self.work_dir)
        with self.assertRaisesRegex(worker.InvalidRequestError, "symbolic link"):
            worker.parse_request(self._valid_request(work_dir=str(sym_work)))

        # Ancestor symlink
        sym_parent = self.root / "sym-parent"
        sym_parent.symlink_to(self.root)
        with self.assertRaisesRegex(worker.InvalidRequestError, "symbolic link"):
            worker.parse_request(self._valid_request(output_dir=str(sym_parent / "output")))

        # World-writable work_dir
        writable = self.root / "world-writable"
        writable.mkdir(mode=0o700)
        os.chmod(writable, 0o777)
        with self.assertRaisesRegex(worker.InvalidRequestError, "group- or world-writable"):
            worker.parse_request(self._valid_request(work_dir=str(writable)))

        # Overlapping work_dir and output_dir
        nested_out = self.work_dir / "nested"
        nested_out.mkdir(mode=0o700)
        with self.assertRaisesRegex(worker.InvalidRequestError, "disjoint"):
            worker.parse_request(self._valid_request(output_dir=str(nested_out)))

    def test_rejects_bad_ipsw_urls_and_peripherals_and_disk_mismatch(self):
        for bad_url in ("http://example.com/a.ipsw", "file:///tmp/a.ipsw", "relative.ipsw"):
            with self.subTest(bad_url=bad_url):
                with self.assertRaises(worker.InvalidRequestError):
                    worker.parse_request(
                        self._valid_request(ipsw={"version": "26.6.2", "url": bad_url})
                    )

        with self.assertRaisesRegex(worker.InvalidRequestError, "unknown required_neo_peripherals"):
            worker.parse_request(self._valid_request(required_neo_peripherals=["unknown"]))

        with self.assertRaisesRegex(worker.InvalidRequestError, "duplicate required_neo_peripherals"):
            worker.parse_request(self._valid_request(required_neo_peripherals=["radio", "radio"]))

        with self.assertRaisesRegex(worker.InvalidRequestError, "expected_disk"):
            worker.parse_request(self._valid_request(expected_disk="disk1"))

    def test_cli_rejects_symlink_result_and_writes_sanitized_error_json(self):
        req_file = self.root / "req.json"
        res_file = self.root / "res.json"
        req_file.write_text(json.dumps(self._valid_request(unknown_key=123)), encoding="utf-8")

        rc = worker.main(["--request", str(req_file), "--result", str(res_file)])
        self.assertEqual(rc, 2)
        payload = json.loads(res_file.read_text(encoding="utf-8"))
        self.assertEqual(payload["schema_version"], 1)
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["error"]["code"], "invalid_request")
        self.assertIn("unknown request keys", payload["error"]["message"])

        # Symlink --result must be refused without overwriting target
        target = self.root / "real-target.txt"
        target.write_text("preserve", encoding="utf-8")
        sym_res = self.root / "sym-res.json"
        sym_res.symlink_to(target)
        rc = worker.main(["--request", str(req_file), "--result", str(sym_res)])
        self.assertEqual(rc, 2)
        self.assertEqual(target.read_text(encoding="utf-8"), "preserve")

    def test_module_cli_subprocess_entrypoint(self):
        req_file = self.root / "subproc-req.json"
        res_file = self.root / "subproc-res.json"
        req_file.write_text(json.dumps(self._valid_request(schema_version=99)), encoding="utf-8")
        env = {**os.environ, "PYTHONPATH": str(SRC_DIR)}
        proc = subprocess.run(
            [sys.executable, "-m", "omarchy_stub_worker", "--request", str(req_file), "--result", str(res_file)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 2)
        payload = json.loads(res_file.read_text(encoding="utf-8"))
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["error"]["code"], "invalid_request")

    def test_sanitize_message_redacts_secrets_and_bounds_length(self):
        msg = worker.sanitize_message(
            "failed\x1b[31m\nwith password=supersecret --stdinpass mypass123 token:abc "
            + ("x" * 900)
        )
        self.assertNotIn("supersecret", msg)
        self.assertNotIn("mypass123", msg)
        self.assertNotIn("abc", msg)
        self.assertNotIn("\n", msg)
        self.assertNotIn("\x1b", msg)
        self.assertLessEqual(len(msg), worker.MAX_ERROR_MESSAGE_CHARS)


class StubWorkerExecutionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.work_dir = self.root / "work"
        self.output_dir = self.root / "output"
        self.stub_system = self.root / "stub-system"
        self.stub_recovery = self.root / "stub-recovery"
        self.stub_preboot = self.root / "stub-preboot"
        for d in (
            self.work_dir,
            self.output_dir,
            self.stub_system,
            self.stub_recovery,
            self.stub_preboot,
        ):
            d.mkdir(mode=0o700)

    def _build_upstream(
        self,
        *,
        device_class: str,
        collect_fn,
        encrypted_recovery: bool = False,
        include_exclave_aea: bool = False,
        isc_present: bool = True,
        isp_setfiles=(),
        wifi_stub_cls=None,
        bt_stub_cls=None,
    ):
        test = self
        calls = []

        class FakeSystemInfo:
            def __init__(self):
                self.device_class = device_class
                self.boot_mode = "macOS"
                self.login_user = "alice"
                self.fetch()

            def fetch(self):
                calls.append(("sysinfo.fetch",))

        class FakeDiskUtil:
            def __init__(self):
                self.disk_parts = {
                    "disk0": {
                        "Partitions": [
                            {
                                "Content": "Apple_APFS_ISC" if isc_present else "EFI",
                                "DeviceIdentifier": "disk0s1",
                            }
                        ]
                    }
                }

            def get_info(self):
                calls.append(("dutil.get_info",))

            def find_system_disk(self):
                return "disk0"

            def get_partitions(self, disk):
                calls.append(("dutil.get_partitions", disk))
                return [
                    SimpleNamespace(
                        name="disk0s2",
                        free=False,
                        type="Apple_APFS",
                        uuid="00000000-0000-4000-8000-000000000002",
                        os=[],
                    ),
                    SimpleNamespace(
                        name="disk0s4",
                        free=False,
                        type="Apple_APFS",
                        uuid=PART_UUID,
                        os=[],
                    ),
                ]

        class FakeOSEnum:
            def __init__(self, sysinfo, dutil, disk):
                calls.append(("osenum.init", disk))

            def collect(self, parts):
                parts[0].os = [
                    SimpleNamespace(
                        vgid=SOURCE_VGID,
                        preboot=str(test.root / "source-preboot"),
                        recovery=str(test.root / "source-recovery"),
                    )
                ]

        class FakeStubInstaller:
            def __init__(self, sysinfo, dutil, osinfo):
                self.sysinfo = sysinfo
                self.dutil = dutil
                self.osinfo = osinfo
                self.osi = SimpleNamespace(
                    vgid=STUB_VGID,
                    preboot_vgid=STUB_PREBOOT_VGID,
                    sys_volume="disk4s1",
                    system=str(test.stub_system),
                    preboot=str(test.stub_preboot),
                    recovery=str(test.stub_recovery),
                )
                self.pb_vgid = str(test.stub_preboot / STUB_VGID)
                self.boot_obj_path = str(
                    test.stub_system / "Finish Installation.app/Contents/Resources/boot.bin"
                )
                self.step2_sh = str(
                    test.stub_system / "Finish Installation.app/Contents/Resources/step2.sh"
                )
                self.iapm_path = str(test.stub_system / ".IAPhysicalMedia")
                self.icon_path = str(test.stub_system / ".VolumeIcon.icns")
                self.bootcaches = {"bless2": {}}

            def load_ipsw(self, ipsw):
                calls.append(("stub.load_ipsw", ipsw.version, ipsw.url))

            def prepare_volume(self, part):
                calls.append(("stub.prepare_volume", part.name))

            def check_volume(self):
                calls.append(("stub.check_volume",))

            def load_identity(self):
                calls.append(("stub.load_identity",))
                self.bootcaches = {"bless2": {}}
                return {"Info": {"DeviceClass": device_class}}

            def install_files(self, cur_os):
                calls.append(("stub.install_files", cur_os.vgid))
                self.load_identity()
                dmg = (
                    test.stub_recovery
                    / STUB_VGID
                    / "usr/standalone/firmware/arm64eBaseSystem.dmg"
                )
                dmg.parent.mkdir(parents=True, exist_ok=True)
                dmg.write_bytes(b"AEA1" + b"\x00" * 60 if encrypted_recovery else b"plain-dmg")
                restore_dir = (
                    test.stub_preboot
                    / STUB_VGID
                    / self.bootcaches["bless2"]["RestoreBundlePath"]
                )
                restore_dir.mkdir(parents=True, exist_ok=True)
                if include_exclave_aea:
                    (restore_dir / "exclave.dmg.aea").write_bytes(b"AEA1" + b"\x00" * 40)

            def collect_firmware(self, pkg):
                calls.append(("stub.collect_firmware",))
                return collect_fn(self, pkg, fake_stub)

            def collect_installer_data(self, path):
                calls.append(("stub.collect_installer_data",))
                Path(path, "stub_info.json").write_text(
                    json.dumps({"vgid": STUB_VGID}), encoding="utf-8"
                )
                if Path("all_firmware.tar.gz").is_file():
                    (Path(path) / "all_firmware.tar.gz").write_bytes(
                        Path("all_firmware.tar.gz").read_bytes()
                    )

        class FakeMultitouch:
            DEVICE_KIND_TRACKPAD = "trackpad"

            @staticmethod
            def device_key_to_kind(key):
                return "trackpad" if key.startswith("C1FD") else "unknown"

        fake_stub = SimpleNamespace(
            StubInstaller=FakeStubInstaller,
            osenum=SimpleNamespace(OSEnum=FakeOSEnum),
            subprocess=subprocess,
            AlsFWCollection=object(),
            ISPFWCollection=UpstreamISPBase,
        )
        if wifi_stub_cls is not None:
            fake_stub.WiFiFWCollection = wifi_stub_cls
            fake_stub.BluetoothFWCollection = bt_stub_cls or (lambda src: SimpleNamespace(files=lambda: []))

        fake_firmware = SimpleNamespace(
            core=SimpleNamespace(FWPackage=ReferenceFWPackage, FWFile=ReferenceFWFile),
            isp=SimpleNamespace(
                ISP_SETFILES=list(isp_setfiles),
                FWFile=ReferenceFWFile,
                ISPFWCollection=UpstreamISPBase,
            ),
            multitouch=FakeMultitouch,
        )
        if wifi_stub_cls is not None:
            fake_firmware.wifi = SimpleNamespace(WiFiFWCollection=wifi_stub_cls)

        upstream = worker.UpstreamModules(
            asahi_firmware=fake_firmware,
            diskutil=SimpleNamespace(DiskUtil=FakeDiskUtil),
            stub=fake_stub,
            system=SimpleNamespace(SystemInfo=FakeSystemInfo),
            util=SimpleNamespace(),
        )
        return upstream, calls, fake_stub, fake_firmware

    def _run_cli(self, upstream, **req_overrides):
        req_path = self.root / "request.json"
        res_path = self.root / "result.json"
        req = {
            "schema_version": 1,
            "target_partition": "disk0s4",
            "source_os_vgid": SOURCE_VGID,
            "ipsw": {
                "version": "26.6.2",
                "url": "https://updates.cdn-apple.com/UniversalMac_26.6.2_25G83_Restore.ipsw",
            },
            "work_dir": str(self.work_dir),
            "output_dir": str(self.output_dir),
            **req_overrides,
        }
        req_path.write_text(json.dumps(req), encoding="utf-8")
        rc = worker.main(["--request", str(req_path), "--result", str(res_path)], upstream=upstream)
        payload = json.loads(res_path.read_text(encoding="utf-8"))
        return rc, payload

    def test_exact_output_contract_preserves_tar_hardlinks_cpio_nlinks_and_optional_asmedia(self):
        # Seed a stale optional file first and test both present and absent runs.
        def collect_with_dups_and_asmedia(stub_ins, pkg, fake_stub):
            dup_blob = b"identical-firmware-bytes-123456"
            pkg.add_file("brcm/board-a.bin", ReferenceFWFile("brcm/board-a.bin", dup_blob))
            pkg.add_file("brcm/board-b.bin", ReferenceFWFile("brcm/board-b.bin", dup_blob))
            pkg.add_file(
                "asmedia/asm2214a-apple.bin",
                ReferenceFWFile("asmedia/asm2214a-apple.bin", b"ASM2214A" * 16),
            )
            with tarfile.open("all_firmware.tar.gz", "w:gz") as fallback:
                info = tarfile.TarInfo("fud_firmware/test.im4p")
                info.size = 4
                fallback.addfile(info, io.BytesIO(b"im4p"))

        upstream, calls, _, _ = self._build_upstream(
            device_class="j715ap",
            collect_fn=collect_with_dups_and_asmedia,
        )
        rc, result = self._run_cli(upstream, device_class="j715ap")
        self.assertEqual(rc, 0)
        self.assertTrue(result["ok"])
        self.assertEqual(result["stub"]["volume_group_uuid"], STUB_VGID)
        self.assertEqual(result["stub"]["partition"], "disk0s4")
        self.assertTrue(result["firmware"]["optional_asmedia_present"])
        self.assertIn("vendorfw/u-boot/asmedia/asm2214a-apple.bin", result["firmware"]["outputs"])
        self.assertIn("asahi/all_firmware.tar.gz", result["firmware"]["outputs"])
        self.assertIn("asahi/stub_info.json", result["firmware"]["installer_data_files"])

        # Verify firmware.tar preserves LNKTYPE hardlink for duplicate bytes
        tar_path = self.output_dir / "vendorfw/firmware.tar"
        with tarfile.open(tar_path, "r:") as tf:
            members = {m.name: m for m in tf.getmembers()}
        self.assertTrue(members["brcm/board-a.bin"].isfile())
        self.assertTrue(members["brcm/board-b.bin"].islnk())
        self.assertEqual(members["brcm/board-b.bin"].linkname, "brcm/board-a.bin")

        # Verify firmware.cpio preserves nlink == 2 on both original and linked inodes
        cpio_entries = {
            e["name"]: e
            for e in worker._verify_cpio_archive(self.output_dir / "vendorfw/firmware.cpio")
        }
        entry_a = cpio_entries["vendorfw/brcm/board-a.bin"]
        entry_b = cpio_entries["vendorfw/brcm/board-b.bin"]
        self.assertEqual(entry_a["inode"], entry_b["inode"])
        self.assertEqual(entry_a["nlink"], 2)
        self.assertEqual(entry_b["nlink"], 2)
        self.assertEqual(entry_b["size"], 0)

        # Verify manifest & digests match output files
        manifest = (self.output_dir / "vendorfw/manifest.txt").read_text(encoding="utf-8")
        self.assertIn("FILE brcm/board-a.bin SHA256 ", manifest)
        self.assertIn("LINK brcm/board-b.bin brcm/board-a.bin", manifest)
        for rel, meta in result["firmware"]["outputs"].items():
            raw = (self.output_dir / rel).read_bytes()
            self.assertEqual(meta["bytes"], len(raw))
            self.assertEqual(meta["sha256"], hashlib.sha256(raw).hexdigest())

        # Second run WITHOUT optional asmedia must remove stale file from output_dir
        def collect_without_asmedia(stub_ins, pkg, fake_stub):
            pkg.add_file("brcm/only.bin", ReferenceFWFile("brcm/only.bin", b"only-data"))
            with tarfile.open("all_firmware.tar.gz", "w:gz") as fallback:
                info = tarfile.TarInfo("fud_firmware/only.im4p")
                info.size = 4
                fallback.addfile(info, io.BytesIO(b"only"))

        upstream2, _, _, _ = self._build_upstream(
            device_class="j715ap",
            collect_fn=collect_without_asmedia,
        )
        rc2, result2 = self._run_cli(upstream2, device_class="j715ap")
        self.assertEqual(rc2, 0)
        self.assertFalse(result2["firmware"]["optional_asmedia_present"])
        self.assertNotIn("vendorfw/u-boot/asmedia/asm2214a-apple.bin", result2["firmware"]["outputs"])
        self.assertFalse((self.output_dir / "vendorfw/u-boot/asmedia/asm2214a-apple.bin").exists())

    def test_encrypted_macos26_images_decrypted_in_place_and_hdiutil_rewritten(self):
        udif = b"plain-udif" + b"\x00" * 600 + b"koly" + b"\x00" * 508
        decrypt_calls = []
        attach_commands = []

        def fake_decrypt(source, destination):
            name = os.path.basename(source)
            decrypt_calls.append(name)
            Path(destination).write_bytes(udif if name == "arm64eBaseSystem.dmg" else b"exclave-plain")

        def collect_encrypted(stub_ins, pkg, fake_stub):
            dmg = os.path.join(
                stub_ins.osi.recovery,
                stub_ins.osi.vgid,
                "usr/standalone/firmware/arm64eBaseSystem.dmg",
            )
            fake_stub.subprocess.run(["hdiutil", "attach", "-quiet", "-readonly", "-mountpoint", "recovery", dmg])
            pkg.add_file("brcm/fw.bin", ReferenceFWFile("brcm/fw.bin", b"fw"))
            with tarfile.open("all_firmware.tar.gz", "w:gz") as fallback:
                info = tarfile.TarInfo("fud_firmware/x")
                info.size = 1
                fallback.addfile(info, io.BytesIO(b"x"))

        upstream, _, fake_stub, _ = self._build_upstream(
            device_class="j715ap",
            collect_fn=collect_encrypted,
            encrypted_recovery=True,
            include_exclave_aea=True,
        )
        fake_stub.subprocess = SimpleNamespace(
            run=lambda cmd, **kw: attach_commands.append(cmd) or subprocess.CompletedProcess(cmd, 0)
        )

        # In install_files, arm64eBaseSystem.dmg is decrypted in place; during collect_firmware
        # it is already plain. Also test collect_firmware directly when encrypted!
        with patch.object(omarchy_apple_aea, "decrypt", side_effect=fake_decrypt):
            rc, result = self._run_cli(upstream)
        self.assertEqual(rc, 0)
        self.assertTrue(result["ok"])
        self.assertEqual(decrypt_calls, ["arm64eBaseSystem.dmg", "exclave.dmg.aea"])
        dmg_path = (
            self.stub_recovery / STUB_VGID / "usr/standalone/firmware/arm64eBaseSystem.dmg"
        )
        self.assertEqual(dmg_path.read_bytes(), udif)
        exclave_path = self.stub_preboot / STUB_VGID / "Restore/exclave.dmg.aea"
        self.assertEqual(exclave_path.read_bytes(), b"exclave-plain")
        # No leftover decrypted temp copies in work_dir
        self.assertEqual(list(self.work_dir.glob("decrypted-*")), [])

    def test_j715_generalized_camera_isp_and_libexec_tar_rewrite_without_neo_als(self):
        legacy = omarchy_isp.SetFile(0x248, 0x18200103, "1820_01XX", 0x442C)
        extracted = []

        def collect_j715(stub_ins, pkg, fake_stub):
            # Build libexec-only Recovery layout inside work_dir (no recovery/usr/sbin)
            Path("fud_firmware").mkdir(exist_ok=True)
            Path("fud_firmware/fud.bin").write_bytes(b"fud")
            Path("recovery/usr/share/firmware").mkdir(parents=True, exist_ok=True)
            Path("recovery/usr/share/firmware/wifi.bin").write_bytes(b"wifi")
            Path("recovery/usr/libexec").mkdir(parents=True, exist_ok=True)
            Path("recovery/usr/libexec/appleh16camerad").write_bytes(
                _isp_blob(omarchy_isp.IMX958_2224, 0x24)
                + _isp_blob(omarchy_isp.IMX958_2226, 0x26)
            )
            isp_files = fake_stub.ISPFWCollection("recovery/usr/sbin/").files()
            extracted.extend(isp_files)
            pkg.add_files(isp_files)
            fake_stub.subprocess.run(
                [
                    "tar",
                    "czf",
                    "all_firmware.tar.gz",
                    "fud_firmware",
                    "-C",
                    "recovery/usr/share",
                    "firmware",
                    "-C",
                    "../../usr/sbin",
                    "appleh13camerad",
                ],
                check=True,
            )

        upstream, _, _, _ = self._build_upstream(
            device_class="j715ap",
            collect_fn=collect_j715,
            isp_setfiles=[legacy],
        )
        with patch.object(
            omarchy_als,
            "read_lsci",
            side_effect=AssertionError("non-Neo board must never read Neo LSCI"),
        ):
            rc, result = self._run_cli(upstream, device_class="j715ap")

        self.assertEqual(rc, 0)
        self.assertTrue(result["ok"])
        self.assertEqual(
            {name for name, _ in extracted},
            {"apple/isp_2224_01XX.dat", "apple/isp_2226_02XX.dat"},
        )
        with tarfile.open(self.output_dir / "asahi/all_firmware.tar.gz", "r:gz") as archive:
            names = archive.getnames()
        self.assertEqual(names.count("appleh16camerad"), 1)
        self.assertEqual(names.count("appleh13camerad"), 0)

    def test_neo_optional_vs_required_radio_and_touch_id_and_required_core_peripherals(self):
        s1921 = omarchy_isp.SetFile(0x558, 0x19210106, "1921_01XX", 0xAD40)
        s1922 = omarchy_isp.SetFile(0x558, 0x19220201, "1922_02XX", 0xAD40)

        def collect_neo(stub_ins, pkg, fake_stub):
            # Verify C1FE trackpad key patch is active
            self.assertEqual(
                upstream.asahi_firmware.multitouch.device_key_to_kind("C1FE0,0"),
                "trackpad",
            )
            Path("fud_firmware").mkdir(exist_ok=True)
            Path("fud_firmware/fud.bin").write_bytes(b"fud")
            Path("recovery/usr/libexec").mkdir(parents=True, exist_ok=True)
            Path("recovery/usr/libexec/appleh16camerad").write_bytes(
                _isp_blob(s1921, 1)
                + _isp_blob(s1922, 2)
                + _isp_blob(omarchy_isp.IMX558_1925, 3)
            )
            pkg.add_files(fake_stub.ISPFWCollection("recovery/usr/sbin/").files())
            pkg.add_files(fake_stub.AlsFWCollection().files())
            pkg.add_file("apple/tpmtfw-j700.bin", ReferenceFWFile("apple/tpmtfw-j700.bin", b"tp"))
            fake_stub.subprocess.run(
                ["tar", "czf", "all_firmware.tar.gz", "fud_firmware"],
                check=True,
            )

        upstream, _, _, _ = self._build_upstream(
            device_class="j700ap",
            collect_fn=collect_neo,
            isp_setfiles=[s1921, s1922],
        )

        # Case 1: Optional radio + optional touch-id fail -> succeeds with warnings, never collects root key
        with (
            patch.object(omarchy_als, "read_lsci", return_value=b"raw-lsci"),
            patch.object(omarchy_als, "calibration", return_value=b"cal-80b"),
            patch.object(
                omarchy_apple_aea,
                "neo_radio_root",
                side_effect=omarchy_apple_aea.AppleInputError("offline"),
            ),
            patch.object(omarchy_mesa, "has_builtin_sensor", return_value=True),
            patch.object(omarchy_mesa, "collect", side_effect=omarchy_mesa.MesaError("no cal")),
            patch.object(
                omarchy_mesa,
                "factory_root_key",
                side_effect=AssertionError("must never collect device-private root key"),
            ),
        ):
            rc, result = self._run_cli(upstream, device_class="j700ap", required_neo_peripherals=[])
        self.assertEqual(rc, 0)
        self.assertTrue(result["ok"])
        warning_codes = {w["code"] for w in result["warnings"]}
        self.assertIn("neo_radio_optional_unavailable", warning_codes)
        self.assertIn("neo_touch_id_optional_unavailable", warning_codes)
        with tarfile.open(self.output_dir / "asahi/all_firmware.tar.gz", "r:gz") as archive:
            names = archive.getnames()
        self.assertEqual(names.count("appleh16camerad"), 1)
        self.assertEqual(names.count("j700-exbright-LSCI.bin"), 1)

        # Case 2: Required radio fails closed
        with (
            patch.object(omarchy_als, "read_lsci", return_value=b"raw-lsci"),
            patch.object(omarchy_als, "calibration", return_value=b"cal-80b"),
            patch.object(
                omarchy_apple_aea,
                "neo_radio_root",
                side_effect=omarchy_apple_aea.AppleInputError("offline"),
            ),
        ):
            rc, result = self._run_cli(
                upstream, device_class="j700ap", required_neo_peripherals=["radio"]
            )
        self.assertEqual(rc, 1)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "neo_radio_firmware_failed")

        # Case 3: Required touch-id fails closed when sensor is present, but skips cleanly when absent
        with (
            patch.object(omarchy_als, "read_lsci", return_value=b"raw-lsci"),
            patch.object(omarchy_als, "calibration", return_value=b"cal-80b"),
            patch.object(
                omarchy_apple_aea,
                "neo_radio_root",
                side_effect=omarchy_apple_aea.AppleInputError("offline"),
            ),
            patch.object(omarchy_mesa, "has_builtin_sensor", return_value=True),
            patch.object(omarchy_mesa, "collect", side_effect=omarchy_mesa.MesaError("missing")),
        ):
            rc, result = self._run_cli(
                upstream, device_class="j700ap", required_neo_peripherals=["touch-id"]
            )
        self.assertEqual(rc, 1)
        self.assertEqual(result["error"]["code"], "neo_touch_id_failed")

        with (
            patch.object(omarchy_als, "read_lsci", return_value=b"raw-lsci"),
            patch.object(omarchy_als, "calibration", return_value=b"cal-80b"),
            patch.object(
                omarchy_apple_aea,
                "neo_radio_root",
                side_effect=omarchy_apple_aea.AppleInputError("offline"),
            ),
            patch.object(omarchy_mesa, "has_builtin_sensor", return_value=False),
        ):
            rc, result = self._run_cli(
                upstream, device_class="j700ap", required_neo_peripherals=["touch-id"]
            )
        self.assertEqual(rc, 0)
        self.assertTrue(result["ok"])

        # Case 4: Optional radio with valid base files but failing country policy keeps BT + base Wi-Fi
        base_radio_files = {
            "mediatek/mt7932/" + name: b"wifi"
            for name in (
                omarchy_mt7932.WIFI_PATCH,
                omarchy_mt7932.WIFI_RAM,
                "ppr.bin",
                "oca2.bin",
                "wcal.bin",
                "config-original.bin",
            )
        } | {"mediatek/" + name: b"bt" for name in omarchy_mt7932.BT_FIRMWARE} | {
            "mediatek/" + omarchy_mt7932.BT_PTX: b"ptx",
            "mediatek/j700-mt7932-btcal.bin": b"btcal",
            "mediatek/j700-mt7932-bdaddr.bin": b"bdaddr",
        }
        with (
            patch.object(omarchy_als, "read_lsci", return_value=b"raw-lsci"),
            patch.object(omarchy_als, "calibration", return_value=b"cal-80b"),
            patch.object(omarchy_apple_aea, "neo_radio_root") as mock_root,
            patch.object(omarchy_mt7932, "collect", return_value=base_radio_files),
            patch.object(
                omarchy_mt7932,
                "country_policy",
                side_effect=omarchy_mt7932.Mt7932Error("policy err"),
            ),
            patch.object(omarchy_mesa, "has_builtin_sensor", return_value=False),
        ):
            mock_root.return_value.__enter__.return_value = str(self.root)
            rc, result = self._run_cli(upstream, device_class="j700ap", required_neo_peripherals=[])
        self.assertEqual(rc, 0)
        self.assertTrue(
            any(w["code"] == "neo_wifi_policy_optional_unavailable" for w in result["warnings"])
        )
        manifest = (self.output_dir / "vendorfw/manifest.txt").read_text(encoding="utf-8")
        self.assertIn("mediatek/j700-mt7932-btcal.bin", manifest)

        # Case 5: Missing Neo trackpad fails closed even when radio/touch-id are optional
        def collect_neo_no_trackpad(stub_ins, pkg, fake_stub):
            Path("fud_firmware").mkdir(exist_ok=True)
            Path("fud_firmware/fud.bin").write_bytes(b"fud")
            Path("recovery/usr/libexec").mkdir(parents=True, exist_ok=True)
            Path("recovery/usr/libexec/appleh16camerad").write_bytes(
                _isp_blob(s1921, 1)
                + _isp_blob(s1922, 2)
                + _isp_blob(omarchy_isp.IMX558_1925, 3)
            )
            pkg.add_files(fake_stub.ISPFWCollection("recovery/usr/sbin/").files())
            pkg.add_files(fake_stub.AlsFWCollection().files())
            fake_stub.subprocess.run(["tar", "czf", "all_firmware.tar.gz", "fud_firmware"], check=True)

        upstream_no_tp, _, _, _ = self._build_upstream(
            device_class="j700ap",
            collect_fn=collect_neo_no_trackpad,
            isp_setfiles=[s1921, s1922],
        )
        with (
            patch.object(omarchy_als, "read_lsci", return_value=b"raw-lsci"),
            patch.object(omarchy_als, "calibration", return_value=b"cal-80b"),
            patch.object(
                omarchy_apple_aea,
                "neo_radio_root",
                side_effect=omarchy_apple_aea.AppleInputError("offline"),
            ),
            patch.object(omarchy_mesa, "has_builtin_sensor", return_value=False),
        ):
            rc, result = self._run_cli(upstream_no_tp, device_class="j700ap")
        self.assertEqual(rc, 1)
        self.assertEqual(result["error"]["code"], "neo_firmware_incomplete")
        self.assertIn("apple/tpmtfw-j700.bin", result["error"]["message"])

    def test_non_neo_wifi_failure_fails_closed(self):
        class FakeWiFi:
            EXTMAP = {}

            def __init__(self, source_path):
                self._files = []

            def files(self):
                return self._files

        def collect_wifi_fail(stub_ins, pkg, fake_stub):
            fake_stub.WiFiFWCollection("recovery/usr/share/firmware/wifi/")
            pkg.add_file("brcm/x.bin", ReferenceFWFile("brcm/x.bin", b"x"))
            with tarfile.open("all_firmware.tar.gz", "w:gz") as fallback:
                info = tarfile.TarInfo("fud_firmware/x")
                info.size = 1
                fallback.addfile(info, io.BytesIO(b"x"))

        upstream, _, _, _ = self._build_upstream(
            device_class="j715ap",
            collect_fn=collect_wifi_fail,
            wifi_stub_cls=FakeWiFi,
        )
        with patch.object(
            omarchy_wifi,
            "collectors",
        ) as mock_collectors:
            radios = SimpleNamespace(
                require=lambda: (_ for _ in ()).throw(omarchy_wifi.WiFiError("missing C2 board"))
            )
            mock_collectors.return_value.__enter__.return_value = radios
            rc, result = self._run_cli(upstream, device_class="j715ap")
        self.assertEqual(rc, 1)
        self.assertEqual(result["error"]["code"], "wifi_firmware_failed")
        self.assertIn("missing C2 board", result["error"]["message"])

    def test_collect_firmware_rewrites_hdiutil_for_encrypted_recovery_and_detaches_on_failure(self):
        runs = []

        def run(command, **kwargs):
            runs.append(command)
            return subprocess.CompletedProcess(command, 0)

        class MinimalStub:
            def __init__(self, sysinfo, dutil, osinfo):
                self.sysinfo = sysinfo
                self.dutil = dutil
                self.osinfo = osinfo
                self.osi = SimpleNamespace(recovery=str(recovery_dir), vgid=STUB_VGID)
                self.bootcaches = {"bless2": {}}

            def load_identity(self):
                return {}

            def install_files(self, cur_os):
                pass

            def collect_firmware(self, pkg):
                fake_stub.subprocess.run(
                    ["hdiutil", "attach", "-quiet", "-readonly", "-mountpoint", "recovery", str(dmg)],
                    check=True,
                )
                if should_fail:
                    raise OSError(1, "boom")
                fake_stub.subprocess.run(["hdiutil", "detach", "-quiet", "recovery"])

        recovery_dir = self.root / "rec-direct"
        dmg = recovery_dir / STUB_VGID / "usr/standalone/firmware/arm64eBaseSystem.dmg"
        dmg.parent.mkdir(parents=True)
        dmg.write_bytes(b"AEA1" + b"\x00" * 60)

        fake_stub = SimpleNamespace(
            StubInstaller=MinimalStub,
            subprocess=SimpleNamespace(run=run),
        )
        upstream = worker.UpstreamModules(
            asahi_firmware=SimpleNamespace(core=SimpleNamespace(FWFile=ReferenceFWFile)),
            diskutil=SimpleNamespace(),
            stub=fake_stub,
            system=SimpleNamespace(),
            util=SimpleNamespace(),
        )
        should_fail = False
        old_cwd = os.getcwd()
        os.chdir(self.work_dir)
        try:
            inst = worker.wrap_stub_installer(
                SimpleNamespace(device_class="j715ap"),
                SimpleNamespace(),
                SimpleNamespace(),
                upstream=upstream,
            )
            with patch.object(
                omarchy_apple_aea,
                "decrypt",
                side_effect=lambda src, dst: Path(dst).write_bytes(b"plain-dmg"),
            ):
                inst.collect_firmware(SimpleNamespace(manifest=[]))
            self.assertEqual(runs[0][:6], ["hdiutil", "attach", "-quiet", "-readonly", "-mountpoint", "recovery"])
            self.assertNotEqual(runs[0][6], str(dmg))
            self.assertTrue(Path(runs[0][6]).name.startswith("decrypted-0-"))

            # On failure, attached ramdisk at work_dir/recovery must be detached cleanly
            should_fail = True
            detaches = []
            mountpoint = os.path.abspath("recovery")
            with (
                patch.object(os.path, "ismount", side_effect=lambda p: p == mountpoint),
                patch.object(
                    worker.subprocess,
                    "run",
                    side_effect=lambda cmd, **kw: detaches.append(cmd) or subprocess.CompletedProcess(cmd, 0),
                ),
            ):
                with self.assertRaisesRegex(OSError, "boom"):
                    inst.collect_firmware(SimpleNamespace(manifest=[]))
            self.assertEqual(detaches, [["hdiutil", "detach", "-quiet", mountpoint]])
        finally:
            os.chdir(old_cwd)

    def test_device_class_mismatch_missing_outputs_and_output_symlink_fail_closed(self):
        def collect_missing_fallback(stub_ins, pkg, fake_stub):
            pkg.add_file("brcm/a.bin", ReferenceFWFile("brcm/a.bin", b"data"))

        upstream, _, _, _ = self._build_upstream(
            device_class="j715ap",
            collect_fn=collect_missing_fallback,
        )
        # Device class mismatch
        rc, result = self._run_cli(upstream, device_class="j700ap")
        self.assertEqual(rc, 1)
        self.assertEqual(result["error"]["code"], "device_class_mismatch")

        # Missing all_firmware.tar.gz
        rc, result = self._run_cli(upstream, device_class="j715ap")
        self.assertEqual(rc, 1)
        self.assertEqual(result["error"]["code"], "missing_firmware_output")

        # Symlink inside output_dir/vendorfw fails closed
        def collect_ok(stub_ins, pkg, fake_stub):
            pkg.add_file("brcm/a.bin", ReferenceFWFile("brcm/a.bin", b"data"))
            with tarfile.open("all_firmware.tar.gz", "w:gz") as fallback:
                info = tarfile.TarInfo("fud_firmware/a")
                info.size = 1
                fallback.addfile(info, io.BytesIO(b"a"))

        upstream_ok, _, _, _ = self._build_upstream(device_class="j715ap", collect_fn=collect_ok)
        (self.output_dir / "vendorfw").symlink_to(self.root)
        rc, result = self._run_cli(upstream_ok, device_class="j715ap")
        self.assertEqual(rc, 1)
        self.assertEqual(result["error"]["code"], "unsafe_path")

    def test_neo_missing_required_isp_sensor_fails_closed(self):
        s1921 = omarchy_isp.SetFile(0x558, 0x19210106, "1921_01XX", 0xAD40)

        def collect_missing_sensor(stub_ins, pkg, fake_stub):
            Path("recovery/usr/libexec").mkdir(parents=True, exist_ok=True)
            Path("recovery/usr/libexec/appleh16camerad").write_bytes(_isp_blob(s1921, 1))
            fake_stub.ISPFWCollection("recovery/usr/sbin/")

        upstream, _, _, _ = self._build_upstream(
            device_class="j700ap",
            collect_fn=collect_missing_sensor,
            isp_setfiles=[s1921],
        )
        with (
            patch.object(omarchy_als, "read_lsci", return_value=b"raw-lsci"),
            patch.object(omarchy_als, "calibration", return_value=b"cal-80b"),
        ):
            rc, result = self._run_cli(upstream, device_class="j700ap")
        self.assertEqual(rc, 1)
        self.assertEqual(result["error"]["code"], "neo_camera_firmware_missing")
        self.assertIn("apple/isp_1925_03XX.dat", result["error"]["message"])

    def test_fus_console_user_parsing_prefers_active_top_level_name(self):
        scutil_out = b"""<dictionary> {
  Name : alice
  SessionInfo : <array> {
    0 : <dictionary> {
      kCGSSessionOnConsoleKey : TRUE
      kCGSSessionUserNameKey : alice
    }
    1 : <dictionary> {
      kCGSSessionOnConsoleKey : FALSE
      kCGSSessionUserNameKey : bob
    }
  }
}
"""
        self.assertEqual(worker.parse_console_user(scutil_out), "alice")


if __name__ == "__main__":
    unittest.main()
