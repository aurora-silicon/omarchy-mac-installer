# SPDX-License-Identifier: MIT
"""Tests for read-only ESP and payload-archive Stage 2 / U-Boot verification."""

import contextlib
import gzip
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools/upgrade"))
import aurora_esp_check as esp_check


def make_fdt(compatibles: list[str]) -> bytes:
    """Build a minimal valid FDT blob with a root compatible property."""
    strings = b"compatible\x00"
    prop_value = b"\x00".join(c.encode("ascii") for c in compatibles) + b"\x00"

    def pad4(buf: bytes) -> bytes:
        rem = len(buf) % 4
        return buf if rem == 0 else buf + b"\x00" * (4 - rem)

    struct_block = b"".join([
        struct.pack(">I", esp_check.FDT_BEGIN_NODE),
        pad4(b"\x00"),  # root node name ""
        struct.pack(">III", esp_check.FDT_PROP, len(prop_value), 0),
        pad4(prop_value),
        struct.pack(">I", esp_check.FDT_END_NODE),
        struct.pack(">I", esp_check.FDT_END),
    ])
    header_size = 40
    mem_rsv = b"\x00" * 16
    off_rsv = header_size
    off_struct = off_rsv + len(mem_rsv)
    off_strings = off_struct + len(struct_block)
    total = off_strings + len(strings)
    header = struct.pack(
        ">10I",
        0xD00DFEED,
        total,
        off_struct,
        off_strings,
        off_rsv,
        17,
        16,
        0,
        len(strings),
        len(struct_block),
    )
    return header + mem_rsv + struct_block + strings


def make_aura(version: str = "v1.0.0b23") -> bytes:
    return b"AURASTAGE2" + b"\x00" * 32 + b"##aura_ver##" + version.encode("ascii") + b"\x00" * 64


def make_uboot(commit: str, ts: str = "20261218010203", date: str = "Dec 18 2026 - 01:02:03") -> bytes:
    banner = f"U-Boot 2026.07-aurora-src.{ts}-g{commit} ({date} +0000)\x00".encode("ascii")
    return b"UBOOTBIN" + b"\x00" * 32 + banner + b"\x00" * 64


def make_stage2(
    *,
    aura: bytes | None = None,
    boards: list[list[str]] | None = None,
    uboot: bytes | None = None,
    signed: bool = False,
) -> bytes:
    aura_bytes = aura if aura is not None else make_aura()
    dtb_list = boards if boards is not None else [["apple,j713", "apple,t8132", "apple,arm-platform"]]
    uboot_bytes = uboot if uboot is not None else make_uboot("2b7cca5bb0c8")
    dtbs = b"".join(make_fdt(c) for c in dtb_list)
    gz_uboot = gzip.compress(uboot_bytes, mtime=0)
    body = aura_bytes + dtbs + gz_uboot
    if not signed:
        return body
    offset = len(body)
    trailer = b"aura_sig" + b"\x55" * 64 + struct.pack("<Q", offset) + b"AURSIGT1"
    return body + trailer


class Stage2ParsingTests(unittest.TestCase):
    def test_parses_composed_stage2_with_and_without_sig_trailer(self):
        aura = make_aura("v1.0.0b23")
        uboot = make_uboot("2b7cca5bb0c8")
        plain = make_stage2(aura=aura, uboot=uboot, signed=False)
        signed = make_stage2(aura=aura, uboot=uboot, signed=True)

        s_plain = esp_check.inspect_stage2_bytes(plain, source="plain.bin")
        s_signed = esp_check.inspect_stage2_bytes(signed, source="signed.bin")

        self.assertFalse(s_plain.has_signature_trailer)
        self.assertTrue(s_signed.has_signature_trailer)
        self.assertEqual(s_plain.loaded_sha256, s_signed.loaded_sha256)
        self.assertNotEqual(s_plain.file_sha256, s_signed.file_sha256)
        self.assertEqual(s_signed.aura_version, "v1.0.0b23")
        self.assertEqual(s_signed.uboot_commit, "2b7cca5bb0c8")
        self.assertEqual(s_signed.uboot_source_timestamp, "20261218010203")
        self.assertEqual(s_signed.dtb_count, 1)
        self.assertIn("apple,j713", s_signed.board_compatibles)

        # Plain git U-Boot banner without -aurora-src.<timestamp>
        plain_git_uboot = b"UBOOT\x00U-Boot 2026.07-g2b7cca5bb0c8 (Dec 17 2026 - 20:32:51 +0000)\x00"
        s_git = esp_check.inspect_stage2_bytes(make_stage2(uboot=plain_git_uboot), source="ci.bin")
        self.assertEqual(s_git.uboot_commit, "2b7cca5bb0c8")
        self.assertIsNone(s_git.uboot_source_timestamp)

    def test_rejects_corrupt_or_incomplete_stage2(self):
        with self.assertRaises(esp_check.VerificationError):
            esp_check.inspect_stage2_bytes(b"", source="empty.bin")
        with self.assertRaises(esp_check.VerificationError):
            esp_check.inspect_stage2_bytes(make_aura(), source="no-dtb.bin")
        truncated = make_stage2()[:-12]
        with self.assertRaises(esp_check.VerificationError):
            esp_check.inspect_stage2_bytes(truncated, source="truncated-gz.bin")


class EspVerificationTests(unittest.TestCase):
    def _setup_tree(self, tmp: Path):
        esp = tmp / "esp"
        (esp / "m1n1").mkdir(parents=True)
        chosen = tmp / "chosen"
        chosen.mkdir()
        compat = tmp / "compatible"
        compat.write_bytes(b"apple,j713\x00apple,t8132\x00")
        pkg = tmp / "usr-lib-aurora-boot"
        pkg.mkdir()
        return esp, chosen, compat, pkg

    def test_catches_silent_postinst_stale_esp_uboot(self):
        """Simulates Debian postinst exiting 0 while keeping stale 1a09488a on ESP."""
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura = make_aura("v1.0.0b21.3")
            old_uboot = make_uboot("1a09488a581d", ts="20261215133403", date="Dec 15 2026 - 13:34:03")
            new_uboot = make_uboot("2b7cca5bb0c8")

            stale_img = make_stage2(aura=aura, uboot=old_uboot)
            (esp / "m1n1/boot.bin").write_bytes(stale_img)
            (esp / "m1n1/boot-ctxr.bin").write_bytes(stale_img)
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(new_uboot)
            inst_aura.write_bytes(aura)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertFalse(report["ok"])
            self.assertEqual(len(report["images"]), 2)
            self.assertTrue(any("does not match installed" in e and "boot-ctxr.bin" in e for e in report["errors"]))
            self.assertTrue(any("does not match installed" in e and "boot.bin" in e for e in report["errors"]))
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                rc = esp_check.main([
                    "esp",
                    "--esp", str(esp),
                    "--installed-uboot", str(inst_uboot),
                    "--installed-aura", str(inst_aura),
                    "--chosen-dir", str(chosen),
                    "--compatible-path", str(compat),
                ])
            self.assertEqual(rc, 1)

    def test_catches_half_updated_ctxr_esp(self):
        """Updating boot.bin while leaving boot-ctxr.bin stale must fail closed."""
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura = make_aura("v1.0.0b23")
            old_uboot = make_uboot("1a09488a581d", ts="20261215133403", date="Dec 15 2026 - 13:34:03")
            new_uboot = make_uboot("2b7cca5bb0c8")

            (esp / "m1n1/boot.bin").write_bytes(make_stage2(aura=aura, uboot=new_uboot))
            (esp / "m1n1/boot-ctxr.bin").write_bytes(make_stage2(aura=aura, uboot=old_uboot))
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(new_uboot)
            inst_aura.write_bytes(aura)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertFalse(report["ok"])
            by_rel = {img["relative_path"]: img for img in report["images"]}
            self.assertTrue(by_rel["m1n1/boot-ctxr.bin"]["is_active"])
            self.assertEqual(by_rel["m1n1/boot.bin"]["errors"], [])
            self.assertTrue(by_rel["m1n1/boot-ctxr.bin"]["errors"])

    def test_passes_when_both_esp_targets_match_installed_and_board(self):
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura = make_aura("v1.0.0b23")
            uboot = make_uboot("2b7cca5bb0c8")
            img = make_stage2(aura=aura, uboot=uboot, signed=True)
            (esp / "m1n1/boot.bin").write_bytes(img)
            (esp / "m1n1/boot-ctxr.bin").write_bytes(img)
            (esp / "m1n1/boot-ctxr.bin.next").write_bytes(img)
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(uboot)
            inst_aura.write_bytes(aura)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                expected_uboot_commit="2b7cca5b",
                forbid_uboot_commits=("1a09488a",),
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertTrue(report["ok"], report["errors"])
            self.assertEqual(len(report["images"]), 2)
            self.assertEqual(len(report["pending_trials"]), 1)

    def test_rejects_missing_board_dtb_missing_active_symlink_and_aura_mismatch(self):
        with tempfile.TemporaryDirectory() as d:
            esp, chosen, compat, pkg = self._setup_tree(Path(d))
            aura_old = make_aura("v1.0.0b21.3")
            aura_new = make_aura("v1.0.0b23")
            uboot = make_uboot("2b7cca5bb0c8")
            wrong_board_img = make_stage2(
                aura=aura_old,
                boards=[["apple,j616s", "apple,t6040", "apple,arm-platform"]],
                uboot=uboot,
            )
            (esp / "m1n1/boot.bin").write_bytes(wrong_board_img)
            (chosen / "aurora,stage2-path").write_bytes(b"m1n1/boot-ctxr.bin\x00")

            inst_uboot = pkg / "u-boot-nodtb.bin"
            inst_aura = pkg / "aura.bin"
            inst_uboot.write_bytes(uboot)
            inst_aura.write_bytes(aura_new)

            report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertFalse(report["ok"])
            joined = "\n".join(report["errors"])
            self.assertIn("active Stage 2 path from device tree is missing", joined)
            self.assertIn("missing board DTB compatible 'apple,j713'", joined)
            self.assertIn("ESP Aura Stage 2", joined)

            # Symlink refusal
            (esp / "m1n1/boot-ctxr.bin").symlink_to(esp / "m1n1/boot.bin")
            sym_report = esp_check.verify_esp(
                esp,
                installed_uboot=inst_uboot,
                installed_aura=inst_aura,
                chosen_dir=chosen,
                compatible_path=compat,
            )
            self.assertTrue(any("refusing symlink" in e for e in sym_report["errors"]))


class PayloadZipVerificationTests(unittest.TestCase):
    def test_multipart_zip_checks_both_boot_and_ctxr_members(self):
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            good_img = make_stage2(uboot=make_uboot("2b7cca5bb0c8"))
            stale_img = make_stage2(uboot=make_uboot("1a09488a581d", ts="20261215133403", date="Dec 15 2026 - 13:34:03"))

            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as zf:
                zf.writestr("esp/m1n1/boot-j713.bin", good_img)
                zf.writestr("esp/m1n1/boot-ctxr-j713.bin", good_img)
            raw_zip = buf.getvalue()
            mid = len(raw_zip) // 2
            p0 = tmp / "payload.zip.part00"
            p1 = tmp / "payload.zip.part01"
            p0.write_bytes(raw_zip[:mid])
            p1.write_bytes(raw_zip[mid:])

            ok_report = esp_check.verify_payload_zip(
                [p0, p1],
                board="j713",
                expected_uboot_commit="2b7cca5b",
                expected_uboot_sha256=esp_check.inspect_stage2_bytes(good_img).uboot_sha256,
                forbid_uboot_commits=("1a09488a",),
            )
            self.assertTrue(ok_report["ok"], ok_report["errors"])
            self.assertEqual(len(ok_report["members"]), 2)

            wrong_sha_report = esp_check.verify_payload_zip(
                [p0, p1],
                board="j713",
                expected_uboot_sha256="0" * 64,
            )
            self.assertFalse(wrong_sha_report["ok"])
            self.assertTrue(any("expected decompressed U-Boot SHA-256" in e for e in wrong_sha_report["errors"]))

            # Stale CTXR member must fail closed even if boot-j713.bin is new.
            bad_zip = tmp / "bad.zip"
            with zipfile.ZipFile(bad_zip, "w", zipfile.ZIP_DEFLATED) as zf:
                zf.writestr("esp/m1n1/boot-j713.bin", good_img)
                zf.writestr("esp/m1n1/boot-ctxr-j713.bin", stale_img)

            bad_report = esp_check.verify_payload_zip(
                [bad_zip],
                board="j713",
                expected_uboot_commit="2b7cca5b",
                forbid_uboot_commits=("1a09488a",),
            )
            self.assertFalse(bad_report["ok"])
            self.assertTrue(any("boot-ctxr-j713.bin" in e for e in bad_report["errors"]))

            # CLI JSON mode
            buf_out = io.StringIO()
            orig_stdout = sys.stdout
            try:
                sys.stdout = buf_out
                rc = esp_check.main([
                    "zip", str(p0), str(p1),
                    "--board", "j713",
                    "--expected-uboot-commit", "2b7cca5b",
                    "--json",
                ])
            finally:
                sys.stdout = orig_stdout
            self.assertEqual(rc, 0)
            parsed = json.loads(buf_out.getvalue())
            self.assertTrue(parsed["ok"])


if __name__ == "__main__":
    unittest.main()
