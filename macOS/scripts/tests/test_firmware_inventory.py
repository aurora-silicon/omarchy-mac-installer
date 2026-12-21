# SPDX-License-Identifier: GPL-2.0-only

import base64
import hashlib
import io
import json
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path


TOOL = Path(__file__).resolve().parents[3] / "tools/check-firmware-inventory.py"
CAMERA = "com.apple.factorydata/iCCl-synthetic-module"
TRUST = "com.apple.factorydata/trustobject-current"
SETFILE = "apple/isp_synthetic.dat"


class FirmwareInventoryTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.esp = Path(work.name)
        self.local = self.esp / "asahi/all_firmware.tar.gz"
        self.vendor = self.esp / "vendorfw/firmware.tar"
        self.inventory = self.esp / "inventory.json"
        for path in (self.local, self.vendor):
            path.parent.mkdir()
        self.record = b"synthetic unit data"
        self.firmware = b"synthetic IPSW data"
        self.inventory.write_text(json.dumps({
            "local": {name: hashlib.sha256(self.record).hexdigest() for name in (CAMERA, TRUST)},
            "vendor": {SETFILE: hashlib.sha256(self.firmware).hexdigest()},
        }))

    @staticmethod
    def write_archive(path, entries):
        with tarfile.open(path, "w:gz" if path.suffix == ".gz" else "w") as archive:
            for name, content in entries:
                info = tarfile.TarInfo(name)
                if isinstance(content, str):
                    info.type = tarfile.LNKTYPE
                    info.linkname = content
                    archive.addfile(info)
                elif content is None:
                    info.type = tarfile.SYMTYPE
                    info.linkname = TRUST
                    archive.addfile(info)
                else:
                    info.size = len(content)
                    archive.addfile(info, io.BytesIO(content))

    def run_check(self, local, vendor, *options):
        self.write_archive(self.local, local)
        self.write_archive(self.vendor, vendor)
        return self.check(*options)

    def check(self, *options):
        result = subprocess.run(
            [sys.executable, str(TOOL), *options, str(self.inventory), str(self.esp)],
            capture_output=True, text=True, check=False,
        )
        for private in (CAMERA, TRUST, SETFILE, hashlib.sha256(self.record).hexdigest()):
            self.assertNotIn(private, result.stdout + result.stderr)
        return result

    def test_repeated_map_or_digest_cannot_erase_an_expectation(self):
        maps = json.loads(self.inventory.read_text())
        vendor = json.dumps(maps["vendor"])
        trust = json.dumps({TRUST: maps["local"][TRUST]})
        wrong = "0" * 64
        for local in (
            f'"local": {json.dumps(maps["local"])}, "local": {trust}',
            f'"local": {{"{TRUST}": "{wrong}", "{TRUST}": "{maps["local"][TRUST]}"}}',
        ):
            with self.subTest(local=local):
                self.inventory.write_text('{' + local + ', "vendor": ' + vendor + '}')
                result = self.run_check([(TRUST, self.record)], [(SETFILE, self.firmware)])
                self.assertEqual(result.returncode, 1)
                self.assertIn("valid firmware inventory", result.stderr)

    def test_complete_scopes_with_and_without_camera_records(self):
        maps = json.loads(self.inventory.read_text())
        for has_camera in (True, False):
            local = [(TRUST, self.record), ("firmware/other", b"radio")]
            if has_camera:
                local.append((CAMERA, self.record))
            else:
                del maps["local"][CAMERA]
            self.inventory.write_text(json.dumps(maps))
            vendor = [(SETFILE, self.firmware), ("apple/other.bin", b"other")]
            with self.subTest(camera=has_camera):
                result = self.run_check(local, vendor, "--complete-factory-isp")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(result.stdout.count("0 extra"), 2)
                extra = "com.apple.factorydata/unknown" if has_camera else CAMERA
                local.append(("./" + extra, b"other unit"))
                vendor.append(("apple/isp_stale.dat", b"other image"))
                self.assertEqual(self.run_check(local, vendor).returncode, 0)
                result = self.check("--complete-factory-isp")
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stdout.count("1 extra"), 2)
                self.assertNotIn(extra, result.stdout + result.stderr)

    def test_unusual_extra_names_are_still_counted(self):
        result = self.run_check(
            [(CAMERA, self.record), (TRUST, self.record), ("com.apple.factorydata/stale\n", b"x")],
            [(SETFILE, self.firmware), ("apple/isp_.dat", b"x")], "--complete-factory-isp",
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout.count("1 extra"), 2)

    def test_complete_scopes_require_both_sources(self):
        original = self.inventory.read_text()
        for kind in ("local", "vendor"):
            with self.subTest(kind=kind):
                maps = json.loads(original)
                maps[kind] = {"unrelated": hashlib.sha256(self.record).hexdigest()}
                self.inventory.write_text(json.dumps(maps))
                result = self.run_check(
                    [(name, self.record) for name in maps["local"]],
                    [(name, self.firmware if name == SETFILE else self.record)
                     for name in maps["vendor"]], "--complete-factory-isp",
                )
                self.assertEqual(result.returncode, 1)

    def test_separate_missing_extra_and_differing_counts(self):
        result = self.run_check(
            [(CAMERA, b"wrong unit"), ("com.apple.factorydata/other", self.record)],
            [(SETFILE, self.firmware)], "--complete-factory-isp",
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("1 missing, 1 extra, 1 differing", result.stdout)

    def test_verified_vendor_hard_link_from_package_fixture(self):
        fixture = TOOL.parents[1] / "macOS/Tests/AuroraFirmwareTests/Fixtures/package-interop.json"
        package = json.loads(fixture.read_text())
        self.write_archive(self.local, [(TRUST, self.record)])
        self.vendor.write_bytes(base64.b64decode(package["outputs"]["firmware.tar"]))
        expected = {
            entry["name"]: hashlib.sha256(base64.b64decode(entry["base64"])).hexdigest()
            for entry in package["files"] if entry["base64"]
        }
        self.inventory.write_text(json.dumps({
            "local": {TRUST: hashlib.sha256(self.record).hexdigest()}, "vendor": expected,
        }))
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_links_cannot_replace_factory_records_or_unverified_vendor_files(self):
        local = [(CAMERA, self.record), (TRUST, self.record)]
        vendor = [(SETFILE, self.firmware)]
        result = self.run_check([local[1], (CAMERA, TRUST)], vendor)
        self.assertEqual(result.returncode, 1)
        alias = "apple/isp_alias.dat"
        maps = json.loads(self.inventory.read_text())
        maps["vendor"][alias] = maps["vendor"][SETFILE]
        self.inventory.write_text(json.dumps(maps))
        for entries in ([(alias, SETFILE), *vendor], [*vendor, (alias, "unknown")],
                        [*vendor, (alias, None)], [(SETFILE, b"wrong"), (alias, SETFILE)]):
            with self.subTest(entries=entries):
                self.assertEqual(self.run_check(local, entries).returncode, 1)
        maps["vendor"][alias] = hashlib.sha256(b"different").hexdigest()
        self.inventory.write_text(json.dumps(maps))
        self.assertEqual(self.run_check(local, [*vendor, (alias, SETFILE)]).returncode, 1)

    def test_complete_inventory(self):
        result = self.run_check(
            [("./" + CAMERA, self.record), (TRUST, self.record)], [(SETFILE, self.firmware)],
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_missing_calibration_trust_or_setfile(self):
        local = [(CAMERA, self.record), (TRUST, self.record)]
        vendor = [(SETFILE, self.firmware)]
        for actual_local, actual_vendor in ((local[:1], vendor), (local[1:], vendor), (local, [])):
            with self.subTest(local=actual_local, vendor=actual_vendor):
                result = self.run_check(actual_local, actual_vendor)
                self.assertEqual(result.returncode, 1)
                self.assertIn("1 missing", result.stdout)

    def test_wrong_bytes_empty_record_link_and_duplicate(self):
        for bad_entry in ((CAMERA, b"different unit"), (CAMERA, b""), (CAMERA, None)):
            with self.subTest(entry=bad_entry):
                result = self.run_check([(TRUST, self.record), bad_entry], [(SETFILE, self.firmware)])
                self.assertEqual(result.returncode, 1)
                self.assertIn("1 invalid", result.stdout)
        result = self.run_check(
            [(TRUST, self.record), (CAMERA, self.record), (CAMERA, self.record)],
            [(SETFILE, self.firmware)],
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("1 invalid", result.stdout)

    def test_prefers_aurora_local_archive_with_asahi_fallback(self):
        aurora_local = self.esp / "aurora/all_firmware.tar.gz"
        aurora_local.parent.mkdir()
        # Mixed ESP: aurora/ dir exists without archive -> legacy asahi/all_firmware.tar.gz succeeds.
        result = self.run_check(
            [(CAMERA, self.record), (TRUST, self.record)], [(SETFILE, self.firmware)],
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        # aurora/all_firmware.tar.gz takes precedence over a stale asahi/all_firmware.tar.gz.
        self.write_archive(self.local, [(CAMERA, b"stale"), (TRUST, b"stale")])
        self.write_archive(aurora_local, [(CAMERA, self.record), (TRUST, self.record)])
        result = subprocess.run(
            [sys.executable, str(TOOL), str(self.inventory), str(self.esp)],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        # aurora/-only ESP (no asahi/ archive) succeeds.
        self.local.unlink()
        result = subprocess.run(
            [sys.executable, str(TOOL), str(self.inventory), str(self.esp)],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
