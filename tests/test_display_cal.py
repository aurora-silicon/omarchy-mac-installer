# SPDX-License-Identifier: MIT
"""Display calibration extraction from synthetic factorydata and staged tables."""
import os
import pathlib
import sys
import tarfile
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from asahi_firmware.display_cal import (  # noqa: E402
    ADCL_FILENAME,
    DCFG_FILENAME,
    DisplayCalError,
    DisplayCalFWCollection,
    dven_filename,
    extract_adcl,
    extract_dcfg,
    extract_dven,
    table_filename,
)
from asahi_firmware.update import update_firmware  # noqa: E402


def der(tag, body):
    tag = bytes([tag]) if isinstance(tag, int) else tag
    n = len(body)
    if n < 0x80:
        return tag + bytes([n]) + body
    size = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return tag + bytes([0x80 | len(size)]) + size + body


def im4p(kind, payload):
    return der(
        0x30,
        der(0x16, b"IM4P") + der(0x16, kind) + der(0x16, b"1.0") + der(0x04, payload),
    )


def img4(kind, payload):
    return der(0x30, der(0x16, b"IMG4") + im4p(kind, payload))


def comb(inner_img4):
    fdrd = der(0x30, der(0x16, b"fdrd") + der(0x04, inner_img4))
    secb = der(0x30, der(0x16, b"secb") + der(0x04, b"synthetic-trust"))
    return der(0x30, der(0x16, b"comb") + fdrd + secb)


ADCL_PAYLOAD = b"LCDA\x00\x00\x03\x00\x04\x00\x00\x00" + b"synthetic-adcl-body"
DCFG_PAYLOAD = der(0x30, der(0x02, b"gfCf") + der(0x04, b"synthetic-dcfg"))
DVEN_PAYLOAD = b"LCDA\x00\x00\x03\x00\x04\x00\x00\x00" + b"synthetic-dven-body"
TABLE_PAYLOAD = b"LCDA\x00\x00\x03\x00\x04\x00\x00\x00" + b"synthetic-od-table"


class DisplayCalibrationTest(unittest.TestCase):
    def test_extract_adcl_from_img4_and_comb(self):
        self.assertEqual(extract_adcl(img4(b"ADCL", ADCL_PAYLOAD)), ADCL_PAYLOAD)
        self.assertEqual(extract_adcl(comb(img4(b"ADCL", ADCL_PAYLOAD))), ADCL_PAYLOAD)

    def test_extract_adcl_rejects_wrong_type_or_magic(self):
        with self.assertRaises(DisplayCalError):
            extract_adcl(img4(b"BWCl", ADCL_PAYLOAD))
        with self.assertRaises(DisplayCalError):
            extract_adcl(img4(b"ADCL", b"NOTLCDA\x00\x00\x00\x00\x00"))
        with self.assertRaises(DisplayCalError):
            extract_adcl(img4(b"ADCL", ADCL_PAYLOAD) + b"\x00")

    def test_extract_dcfg_from_img4_and_comb(self):
        self.assertEqual(extract_dcfg(img4(b"dCfg", DCFG_PAYLOAD)), DCFG_PAYLOAD)
        self.assertEqual(extract_dcfg(comb(img4(b"dCfg", DCFG_PAYLOAD))), DCFG_PAYLOAD)

    def test_extract_dcfg_rejects_non_der_or_wrong_type(self):
        with self.assertRaises(DisplayCalError):
            extract_dcfg(img4(b"ADCL", DCFG_PAYLOAD))
        with self.assertRaises(DisplayCalError):
            extract_dcfg(img4(b"dCfg", b"not-der"))

    def test_extract_dven(self):
        self.assertEqual(extract_dven(im4p(b"dven", DVEN_PAYLOAD)), DVEN_PAYLOAD)
        with self.assertRaises(DisplayCalError):
            extract_dven(im4p(b"krnl", DVEN_PAYLOAD))
        with self.assertRaises(DisplayCalError):
            extract_dven(im4p(b"dven", b"BAD!0123456789"))

    def test_collection_reads_factory_tables_and_dven(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            factory = root / "com.apple.factorydata"
            factory.mkdir()
            (factory / "ADCL-SYNTHETIC001").write_bytes(img4(b"ADCL", ADCL_PAYLOAD))
            (factory / "dCfg-SYNTHETIC001").write_bytes(img4(b"dCfg", DCFG_PAYLOAD))

            board_dir = root / "display" / "j716c"
            board_dir.mkdir(parents=True)
            (board_dir / "238-od.bin").write_bytes(TABLE_PAYLOAD)
            (board_dir / "j716c-dven.im4p").write_bytes(im4p(b"dven", DVEN_PAYLOAD))
            # Symlinks, invalid filenames, and reserved names are ignored.
            os.symlink(board_dir / "238-od.bin", board_dir / "239-od.bin")
            (board_dir / ".hidden.bin").write_bytes(TABLE_PAYLOAD)
            (board_dir / "dven.bin").write_bytes(TABLE_PAYLOAD)

            files = dict(DisplayCalFWCollection(str(root)).files())

        self.assertEqual(
            set(files),
            {
                ADCL_FILENAME,
                DCFG_FILENAME,
                table_filename("j716c", "238-od.bin"),
                dven_filename("j716c"),
            },
        )
        self.assertEqual(files[ADCL_FILENAME].data, ADCL_PAYLOAD)
        self.assertEqual(files[DCFG_FILENAME].data, DCFG_PAYLOAD)
        self.assertEqual(files[table_filename("j716c", "238-od.bin")].data, TABLE_PAYLOAD)
        self.assertEqual(files[dven_filename("j716c")].data, DVEN_PAYLOAD)

    def test_ambiguous_factory_records_are_skipped(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            factory = root / "com.apple.factorydata"
            factory.mkdir()
            (factory / "ADCL-SYNTH001").write_bytes(img4(b"ADCL", ADCL_PAYLOAD))
            (factory / "ADCL-SYNTH002").write_bytes(img4(b"ADCL", ADCL_PAYLOAD))
            files = dict(DisplayCalFWCollection(str(root)).files())
        self.assertEqual(files, {})

    def test_update_firmware_rebuilds_display_calibration_from_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            src = root / "src"
            dst = root / "dst"
            stage = root / "stage"
            src.mkdir()
            dst.mkdir()
            (stage / "firmware" / "wifi").mkdir(parents=True)
            (stage / "firmware" / "bluetooth").mkdir(parents=True)
            (stage / "fud_firmware").mkdir(parents=True)
            (stage / "com.apple.factorydata").mkdir(parents=True)
            (stage / "com.apple.factorydata" / "ADCL-SYNTH001").write_bytes(
                img4(b"ADCL", ADCL_PAYLOAD)
            )
            (stage / "com.apple.factorydata" / "dCfg-SYNTH001").write_bytes(
                img4(b"dCfg", DCFG_PAYLOAD)
            )
            (stage / "display" / "j716c").mkdir(parents=True)
            (stage / "display" / "j716c" / "238-od.bin").write_bytes(TABLE_PAYLOAD)
            (stage / "display" / "j716c" / "j716c-dven.im4p").write_bytes(
                im4p(b"dven", DVEN_PAYLOAD)
            )
            with tarfile.open(src / "all_firmware.tar.gz", "w:gz") as tf:
                for p in sorted(stage.rglob("*")):
                    tf.add(p, arcname=p.relative_to(stage).as_posix(), recursive=False)
            asmedia = b"2214A_RCFG" + b"\0" * (0x2f - 10) + (0x18000).to_bytes(4, "little") + b"A" * 0x18000
            (src / "kernelcache.release.mac").write_bytes(im4p(b"krnl", asmedia))

            update_firmware(src, dst)

            with tarfile.open(dst / "firmware.tar", "r") as tf:
                members = {
                    m.name: tf.extractfile(m).read()
                    for m in tf.getmembers()
                    if m.isfile()
                }
        self.assertEqual(members[ADCL_FILENAME], ADCL_PAYLOAD)
        self.assertEqual(members[DCFG_FILENAME], DCFG_PAYLOAD)
        self.assertEqual(members[table_filename("j716c", "238-od.bin")], TABLE_PAYLOAD)
        self.assertEqual(members[dven_filename("j716c")], DVEN_PAYLOAD)


if __name__ == "__main__":
    unittest.main()
