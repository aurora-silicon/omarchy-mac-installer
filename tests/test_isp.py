# SPDX-License-Identifier: MIT
import io
import os
import struct
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from asahi_firmware.archive import extract_archive  # noqa: E402
from asahi_firmware.isp import ISPFWCollection, ISP_SETFILE_ALIGNMENT, ISP_SETFILE_MAP, isp_ane_firmware_name  # noqa: E402
from asahi_firmware.core import FWPackage  # noqa: E402


def tuning(magic):
    entry = ISP_SETFILE_MAP[magic]
    data = bytearray(entry.file_size or entry.size)
    data[:32] = struct.pack('>8L', magic, 0x21000000, 0, 0,
                            0x01000000, 0x01000000, 0, 0x03c00000)
    data[-1] = 0x55
    return bytes(data)


class CameraExtractionTests(unittest.TestCase):
    def test_h17_extraction_fallback_and_package_round_trip(self):
        # Only synthetic inputs; no device calibration or vendor bytes.
        for magic in (0x19250306, 0x22240106, 0x22260101, 0x22260201):
            with self.subTest(magic=hex(magic)), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                daemon = root / 'usr/libexec/appleh16camerad'
                daemon.parent.mkdir(parents=True)
                source = tuning(magic)
                daemon.write_bytes(source + b'\xa5' * 64)
                collection = ISPFWCollection(root)
                self.assertEqual(collection.sources['appleh16camerad'], daemon.read_bytes())
                entry = ISP_SETFILE_MAP[magic]
                name = f'apple/isp_{entry.name}.dat'
                files = dict(collection.files())
                self.assertEqual(set(files), {name})
                result = files[name].data
                self.assertEqual(result[:len(source)], source)
                self.assertEqual(len(result) % 64, 0)
                self.assertEqual(result[len(source):], bytes(len(result) - len(source)))
                package = FWPackage(tmp)
                package.add_files(collection.files())
                package.close()
                with tarfile.open(root / 'firmware.tar') as archive:
                    self.assertEqual(archive.extractfile(name).read(), result)
                # The updater reads the flattened device-local fallback inputs.
                (root / 'appleh16camerad').write_bytes(daemon.read_bytes())
                self.assertEqual(dict(ISPFWCollection(root).files())[name].data, result)

    def test_count_distinct_tuning_files_across_camera_sources(self):
        entries = list(ISP_SETFILE_MAP)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            first = root / "appleh13camerad"
            second = root / "appleh16camerad"
            first.write_bytes(tuning(entries[0]))
            for other, expected in ((entries[0], 1), (entries[1], 2)):
                with self.subTest(other=other):
                    second.write_bytes(tuning(other))
                    with self.assertLogs("asahi_firmware.isp", "WARNING") as logs:
                        files = dict(ISPFWCollection(root).files())
                    self.assertEqual(len(files), expected)
                    # Assume the driver requested the second entry. Both
                    # archives are partial, only one lacks that sensor.
                    requested = f"apple/isp_{ISP_SETFILE_MAP[entries[1]].name}.dat"
                    self.assertEqual(requested in files, other == entries[1])
                    self.assertEqual(len(logs.output), 1)
                    self.assertIn(f"{expected}/{len(entries)}", logs.output[0])
                    self.assertIn("across all models", logs.output[0])
                    self.assertIn("this Mac", logs.output[0])

    def test_camera_sources_can_complete_each_other(self):
        def source(entries):
            data = bytearray()
            for magic in entries:
                data.extend(tuning(magic))
                data.extend(bytes(-len(data) % ISP_SETFILE_ALIGNMENT))
            return data

        entries = list(ISP_SETFILE_MAP)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "appleh13camerad").write_bytes(source(entries[::2]))
            (root / "appleh16camerad").write_bytes(source(entries[1::2]))
            with self.assertNoLogs("asahi_firmware.isp", "WARNING"):
                files = dict(ISPFWCollection(root).files())
            self.assertEqual(len(files), len(entries))

    def test_missing_source_does_not_predict_camera_quality(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertLogs("asahi_firmware.isp", "WARNING") as logs:
                self.assertEqual(ISPFWCollection(Path(tmp)).files(), [])
            output = "\n".join(logs.output)
            self.assertIn("camera", output.lower())
            self.assertNotIn("will be low quality", output)

    def test_truncated_setfile_is_not_packaged(self):
        for magic in (0x19250306, 0x22240106, 0x22260101, 0x22260201):
            with self.subTest(magic=hex(magic)), tempfile.TemporaryDirectory() as tmp:
                source = Path(tmp) / 'appleh16camerad'
                source.write_bytes(tuning(magic)[:-1])
                self.assertEqual(ISPFWCollection(source).files(), [])

    def test_conflicting_sources_and_setfiles_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = tuning(0x22240106)
            (root / 'appleh13camerad').write_bytes(source)
            other = bytearray(source)
            other[-1] ^= 1
            (root / 'appleh16camerad').write_bytes(other)
            with self.assertRaisesRegex(ValueError, 'Conflicting camera sensor tuning'):
                ISPFWCollection(root)
            (root / 'appleh16camerad').unlink()
            duplicate = root / 'usr/libexec/appleh13camerad'
            duplicate.parent.mkdir(parents=True)
            duplicate.write_bytes(other)
            with self.assertRaisesRegex(ValueError, 'Conflicting camera daemon inputs'):
                ISPFWCollection(root)

    def test_isp_ane_collection_and_fallback_archive_round_trip(self):
        # Synthetic bytes only: verify per-board isp/afpp/<board>/ispane.afpp
        # is packaged as apple/ispane-<board>.afpp alongside ISP setfiles and
        # survives a full all_firmware.tar.gz -> vendorfw rebuild.
        for board in ('j614s', 'j616s', 'j614c', 'j616c'):
            with self.subTest(board=board), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                payload = f'synthetic-ispane-{board}'.encode() * 128
                afpp = root / 'isp' / 'afpp' / board / 'ispane.afpp'
                afpp.parent.mkdir(parents=True)
                afpp.write_bytes(payload)
                daemon = root / 'appleh16camerad'
                daemon.write_bytes(tuning(0x22240106))

                collection = ISPFWCollection(root)
                files = dict(collection.files())
                expected_name = isp_ane_firmware_name(board)
                self.assertEqual(expected_name, f'apple/ispane-{board}.afpp')
                self.assertIn(expected_name, files)
                self.assertIn('apple/isp_2224_01XX.dat', files)
                self.assertEqual(files[expected_name].data, payload)
                self.assertEqual(collection.ane_sources, {board: payload})

                # Round-trip through FWPackage tar.
                pkg_dir = root / 'pkg'
                pkg_dir.mkdir()
                with FWPackage(str(pkg_dir)) as pkg:
                    pkg.add_files(collection.files())
                with tarfile.open(pkg_dir / 'firmware.tar') as archive:
                    self.assertEqual(archive.extractfile(expected_name).read(), payload)

                # Round-trip through all_firmware.tar.gz via asahi_firmware.update.
                raw_archive = root / 'all_firmware.tar.gz'
                with tarfile.open(raw_archive, 'w:gz') as tar:
                    info = tarfile.TarInfo(f'isp/afpp/{board}/ispane.afpp')
                    info.size = len(payload)
                    tar.addfile(info, io.BytesIO(payload))
                rebuild_dir = root / 'rebuilt'
                rebuild_dir.mkdir()
                # collect_firmware also scans source for kernelcache; omit it by
                # verifying ISPFWCollection directly on extracted archive root.
                extracted_dir = root / 'extracted'
                extracted_dir.mkdir()
                from asahi_firmware.archive import extract_archive
                extract_archive(raw_archive, extracted_dir)
                rebuilt_files = dict(ISPFWCollection(extracted_dir).files())
                self.assertEqual(set(rebuilt_files), {expected_name})
                self.assertEqual(rebuilt_files[expected_name].data, payload)

    def test_isp_ane_skips_invalid_board_empty_and_symlink_entries(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            afpp_root = root / 'isp' / 'afpp'
            # Invalid board name (uppercase)
            bad_name = afpp_root / 'J616S' / 'ispane.afpp'
            bad_name.parent.mkdir(parents=True)
            bad_name.write_bytes(b'synthetic')
            # Empty file
            empty = afpp_root / 'j614s' / 'ispane.afpp'
            empty.parent.mkdir(parents=True)
            empty.write_bytes(b'')
            # Symlink to a file outside
            outside = root / 'outside.afpp'
            outside.write_bytes(b'outside')
            linked = afpp_root / 'j616c' / 'ispane.afpp'
            linked.parent.mkdir(parents=True)
            os.symlink(outside, linked)
            # Valid sibling must still be collected
            good = afpp_root / 'j616s' / 'ispane.afpp'
            good.parent.mkdir(parents=True)
            good.write_bytes(b'valid-ispane')

            with self.assertLogs("asahi_firmware.isp", "WARNING") as logs:
                files = dict(ISPFWCollection(root).files())
            warnings = "\n".join(logs.output)
            self.assertNotIn(tmp, warnings)
            self.assertNotIn(bad_name.parent.name, warnings)
            self.assertEqual(set(files), {'apple/ispane-j616s.afpp'})
            self.assertEqual(files['apple/ispane-j616s.afpp'].data, b'valid-ispane')

    def test_isp_ane_ignores_appledouble_and_ds_store_silently(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            afpp_root = root / 'isp' / 'afpp'
            (afpp_root / '._j616s').mkdir(parents=True)
            (afpp_root / '._j616s' / 'ispane.afpp').write_bytes(b'sidecar')
            (afpp_root / '.DS_Store').write_bytes(b'finder')
            good = afpp_root / 'j616s' / 'ispane.afpp'
            good.parent.mkdir(parents=True)
            good.write_bytes(b'valid-ispane')

            with self.assertLogs("asahi_firmware.isp", "WARNING") as logs:
                files = dict(ISPFWCollection(root).files())
            self.assertFalse(any("isp-ane:" in line for line in logs.output), logs.output)
            self.assertEqual(set(files), {'apple/ispane-j616s.afpp'})
            self.assertEqual(files['apple/ispane-j616s.afpp'].data, b'valid-ispane')


if __name__ == '__main__':
    unittest.main()
