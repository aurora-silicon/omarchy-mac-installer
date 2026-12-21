# SPDX-License-Identifier: MIT
"""Synthetic touchscreen inputs only, including the factory property."""
import hashlib
import io
import pathlib
import plistlib
import struct
import sys
import tarfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from asahi_firmware import kiwi, update
from test_bluetooth_cal import der, field, record
from test_firmware_package_publish import Workdir


MEMBER = "fud_firmware/Firmware/touch.im4p"
ALIAS = "fud_firmware/k999s/Ap,TouchASICFW.im4p"
FACTORY = "com.apple.factorydata/GpCD-local"
OUTPUT = "apple/tpkiwifw-k999s.bin"
UNIT = b"unit calibration"
MODEL = b"model calibration"
LOCAL = record(b"GpCD", [field("TEST", UNIT)])
CONFIG = {"Type": "Config", "Config": {"Interface Config": [{"bInterfaceNumber": 4}]}}
PROP = {"Type": "Property", "Tag": "TEST", "Address": 1, "MaxSize": 32, "Payload": MODEL}


def image(*records):
    xml = plistlib.dumps({"Fixture": [*records, CONFIG], "Fixture-SelfTest": []}, sort_keys=False)
    return der(0x30, der(0x16, b"IM4P") + der(0x16, b"tasf") + der(0x16, b"1") + der(4, xml))


class Conversion(unittest.TestCase):
    def test_record_constraints_select_unit_or_default(self):
        check = {"Address": 0, "Size": 1, "Value": UNIT[0]}
        for value, valid in ((UNIT, True), (b"unexpected" * 4, False), (b"wrong", False), (b"", False)):
            with self.subTest(value=value):
                output = kiwi.convert(image(dict(PROP, Validation=check)), {"TEST": value})
                self.assertIn(UNIT if valid else MODEL, output)
                self.assertNotIn(MODEL if valid else UNIT, output)

    def test_size_word_and_range(self):
        checks = [{"Address": 1, "Size": 2, "MinValue": 255, "MaxValue": 257}]
        checksum = {"PayloadSize": {"Offset": 0, "Size": 1}, "FooterSize": 1}
        prop = dict(PROP, Validation=checks, Checksum=checksum)
        self.assertTrue(kiwi.valid(prop, b"\x02\x00\x01"))
        for bad in (b"\x02\x01\x00", b"\x03\x00\x01", b"\x01\x00"):
            self.assertFalse(kiwi.valid(prop, bad))

    def test_long_aligned_bytes_false_and_placeholder(self):
        block = bytes(70000)
        binary = dict(Type="Binary", Payload=block, SkipCheck=False)
        result = kiwi.convert(image(dict(PROP, Address=0), binary), {})
        magic, version, offset, length, interface = struct.unpack_from("<4sIIII", result)
        self.assertEqual((magic, version, offset, length), (b"HIDF", 1, 32, len(result) - 32))
        self.assertEqual(result[32 + interface], 0)
        self.assertNotIn(MODEL, result)
        self.assertIn(b"SkipCheck\0\xf4", result)
        self.assertEqual((result.index(struct.pack(">BI", 0x5a, len(block)) + block) + 5) % 4, 0)
        with self.assertRaises(kiwi.IM4PError):
            kiwi.convert(image(dict(PROP, Address=0, Requirement={"Type": True})), {})

    def test_nested_references_are_resolved_before_reuse(self):
        decoded = kiwi.decode_plist(b'<array><integer ID="n">0x12</integer>'
                                    b'<array ID="a"><integer IDREF="n"/></array>'
                                    b'<array IDREF="a"/></array>')
        self.assertEqual(decoded, [18, [18], [18]])
        with self.assertRaises(kiwi.IM4PError):
            kiwi.decode_plist(b'<array ID="a"><array IDREF="a"/></array>')


class Rebuild(Workdir):
    def rebuild(self, inputs, aliases=(ALIAS,)):
        path = self.source / "all_firmware.tar.gz"
        with tarfile.open(path, "w:gz") as archive:
            for directory in ("firmware/wifi", "firmware/bluetooth"):
                entry = tarfile.TarInfo(directory)
                entry.type = tarfile.DIRTYPE
                archive.addfile(entry)
            for name, data in inputs.items():
                entry = tarfile.TarInfo(name)
                entry.size = len(data)
                archive.addfile(entry, io.BytesIO(data))
            for name in aliases:
                link = tarfile.TarInfo(name)
                link.type = tarfile.SYMTYPE
                link.linkname = "../Firmware/touch.im4p"
                archive.addfile(link)
        with patch.object(update, "KernelFWCollection") as kernel:
            kernel.return_value.files.return_value = []
            update.update_firmware(self.source, self.dest)

    def test_rebuild_uses_only_this_archives_calibration(self):
        for factory, expected, other in (({FACTORY: LOCAL}, UNIT, MODEL), ({}, MODEL, UNIT)):
            with self.subTest(local=bool(factory)):
                self.rebuild({MEMBER: image(PROP), **factory})
                with tarfile.open(self.dest / "firmware.tar") as archive:
                    data = archive.extractfile(OUTPUT).read()
                self.assertIn(expected, data)
                self.assertNotIn(other, data)
                digest = hashlib.sha256(data).hexdigest()
                self.assertIn(f"FILE {OUTPUT} SHA256 {digest}", (self.dest / "manifest.txt").read_text())
                self.assertIn(data, (self.dest / "firmware.cpio").read_bytes())

    def test_bad_inputs_leave_existing_package_intact(self):
        self.rebuild({MEMBER: image(PROP), FACTORY: LOCAL})
        previous = self.state()
        for inputs, aliases in (({}, [ALIAS]), ({MEMBER: b"bad"}, [ALIAS]),
                                ({MEMBER: image(PROP), FACTORY: b"bad"}, [ALIAS]),
                                ({MEMBER: image(PROP), FACTORY: LOCAL, FACTORY + "2": LOCAL}, [ALIAS]),
                                ({MEMBER: image(PROP)}, [ALIAS, ALIAS.replace("k999s", "j999")])):
            with self.subTest(names=list(inputs), aliases=aliases):
                with self.assertRaises(kiwi.IM4PError):
                    self.rebuild(inputs, aliases)
                self.assertEqual(self.state(), previous)

    def test_no_selected_component_does_not_process_factory_records(self):
        original = "fud_firmware/Firmware/Ap,TouchASICFW.im4p"
        self.rebuild({FACTORY: b"unused", original: image(PROP)}, aliases=())
        self.assertNotIn(b"tpkiwifw", (self.dest / "manifest.txt").read_bytes())
