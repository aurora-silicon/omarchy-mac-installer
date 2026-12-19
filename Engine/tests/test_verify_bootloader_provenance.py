#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Unit tests for Engine/bootloader-provenance.json and Engine/verify-bootloader-provenance.py."""

from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ENGINE_ROOT = Path(__file__).resolve().parents[1]
REPO_ROOT = ENGINE_ROOT.parent
VERIFIER_PATH = ENGINE_ROOT / "verify-bootloader-provenance.py"

SPEC = importlib.util.spec_from_file_location("verify_bootloader_provenance", VERIFIER_PATH)
assert SPEC is not None and SPEC.loader is not None
VERIFIER = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(VERIFIER)


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class BootloaderProvenanceTests(unittest.TestCase):
    def _clone_minimal_repo(self, dst: Path) -> tuple[dict, dict]:
        """Copy only the files referenced by bootloader-provenance.json into a temp repo."""
        provenance = json.loads((ENGINE_ROOT / "bootloader-provenance.json").read_text(encoding="utf-8"))
        source_lock = json.loads((ENGINE_ROOT / "source-lock.json").read_text(encoding="utf-8"))

        rel_files = [
            "Engine/bootloader-provenance.json",
            "Engine/source-lock.json",
            "Engine/verify-restore-image.py",
            "Engine/RestoreImage/build-record.json",
            "Engine/RestoreImage/Package.swift",
            "Engine/RestoreImage/build.sh",
            "Engine/RestoreImage/bin/omarchy-restore-image",
            "Engine/RestoreImage/Tests/RestoreImageCoreTests/Fixtures/j700-25G83-ranges.json",
            "Engine/overlay/m1n1/data/bootlogo_48.bin",
            "Engine/overlay/m1n1/data/bootlogo_128.bin",
            "Engine/overlay/m1n1/data/bootlogo_256.bin",
            "scripts/stage1-execute-window.json",
            "Recovery/Package.swift",
            "Recovery/build-app.sh",
        ]
        for rel in rel_files:
            src = REPO_ROOT / rel
            target = dst / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(src, target)

        shutil.copytree(REPO_ROOT / "Engine/RestoreImage/Sources", dst / "Engine/RestoreImage/Sources")
        shutil.copytree(REPO_ROOT / "Recovery/Sources/Account", dst / "Recovery/Sources/Account")
        shutil.copytree(REPO_ROOT / "Recovery/Native", dst / "Recovery/Native")
        return provenance, source_lock

    def test_production_repository_passes_full_verification_and_cli(self):
        verified = VERIFIER.verify(REPO_ROOT)
        self.assertEqual(verified["schema_version"], 1)

        proc = subprocess.run(
            [sys.executable, str(VERIFIER_PATH)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("Bootloader, Recovery, and restore-image provenance verified", proc.stdout)

    def test_standalone_verification_succeeds_without_source_lock_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._clone_minimal_repo(root)
            (root / "Engine/source-lock.json").unlink()
            with self.assertRaisesRegex(ValueError, "source-lock.json"):
                VERIFIER.verify(root, require_source_lock=True)
            VERIFIER.verify(root, require_source_lock=False)

    def test_unknown_key_or_bad_schema_version_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            provenance, _ = self._clone_minimal_repo(root)

            bad_schema = copy.deepcopy(provenance)
            bad_schema["schema_version"] = 2
            (root / "Engine/bootloader-provenance.json").write_text(json.dumps(bad_schema))
            with self.assertRaisesRegex(ValueError, "schema_version"):
                VERIFIER.verify(root)

            extra_key = copy.deepcopy(provenance)
            extra_key["unexpected"] = True
            (root / "Engine/bootloader-provenance.json").write_text(json.dumps(extra_key))
            with self.assertRaisesRegex(ValueError, "keys mismatch"):
                VERIFIER.verify(root)

    def test_bootlogo_tamper_and_symlink_substitution_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._clone_minimal_repo(root)
            logo = root / "Engine/overlay/m1n1/data/bootlogo_48.bin"
            original = logo.read_bytes()

            logo.write_bytes(original[:-1] + bytes([original[-1] ^ 0xFF]))
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                VERIFIER.verify(root)

            logo.unlink()
            decoy = root / "decoy.bin"
            decoy.write_bytes(original)
            logo.symlink_to(decoy)
            with self.assertRaisesRegex(ValueError, "symlink"):
                VERIFIER.verify(root)

    def test_source_lock_cross_consistency_drift_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _, lock = self._clone_minimal_repo(root)

            drifted = copy.deepcopy(lock)
            drifted["upstream_installer"]["submodules"][0]["commit"] = "0" * 40
            (root / "Engine/source-lock.json").write_text(json.dumps(drifted))
            with self.assertRaisesRegex(ValueError, "m1n1 upstream provenance disagrees"):
                VERIFIER.verify(root)

            drifted_restore = copy.deepcopy(lock)
            drifted_restore["restore_image_source"]["commit"] = "f" * 40
            (root / "Engine/source-lock.json").write_text(json.dumps(drifted_restore))
            with self.assertRaisesRegex(ValueError, "restore_image_decoder.source disagrees"):
                VERIFIER.verify(root)

            drifted_uefi = copy.deepcopy(lock)
            drifted_uefi["full_os_payload"]["uefi_source"]["sha256"] = "a" * 64
            (root / "Engine/source-lock.json").write_text(json.dumps(drifted_uefi))
            with self.assertRaisesRegex(ValueError, "uefi_source disagrees"):
                VERIFIER.verify(root)

    def test_execute_window_drift_between_json_and_aura_stage1_swift_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            provenance, _ = self._clone_minimal_repo(root)
            aura_path = root / "Recovery/Sources/Account/AuraStage1.swift"
            tampered_swift = aura_path.read_text(encoding="utf-8").replace("0x8130...0x8FFF", "0x8132...0x8FFF")
            aura_bytes = tampered_swift.encode("utf-8")
            aura_path.write_bytes(aura_bytes)
            provenance["aura_stage1"]["swift_implementation"]["size_bytes"] = len(aura_bytes)
            provenance["aura_stage1"]["swift_implementation"]["sha256"] = _sha256(aura_bytes)
            (root / "Engine/bootloader-provenance.json").write_text(json.dumps(provenance))

            with self.assertRaisesRegex(ValueError, "executeWindowChipIDs"):
                VERIFIER.verify(root)

    def test_recovery_macos13_import_and_platform_guards_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            provenance, _ = self._clone_minimal_repo(root)

            # Forbidden CryptoKit import inside Recovery/Sources/Account
            bad_account = root / "Recovery/Sources/Account/ExtraCheck.swift"
            bad_account.write_text("import CryptoKit\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "forbids importing CryptoKit"):
                VERIFIER.verify(root)
            bad_account.unlink()

            # Raising Recovery/Package.swift target above macOS 13 fails closed
            pkg = root / "Recovery/Package.swift"
            mutated = pkg.read_text(encoding="utf-8").replace(".macOS(.v13)", ".macOS(.v15)").encode("utf-8")
            pkg.write_bytes(mutated)
            provenance["recovery_native_layout"]["package_manifest"]["size_bytes"] = len(mutated)
            provenance["recovery_native_layout"]["package_manifest"]["sha256"] = _sha256(mutated)
            (root / "Engine/bootloader-provenance.json").write_text(json.dumps(provenance))
            with self.assertRaisesRegex(ValueError, r"\.macOS\(\.v13\)"):
                VERIFIER.verify(root)

    def test_restore_image_binary_tamper_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._clone_minimal_repo(root)
            binary = root / "Engine/RestoreImage/bin/omarchy-restore-image"
            raw = binary.read_bytes()
            binary.write_bytes(raw[:-1] + bytes([raw[-1] ^ 0x01]))
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                VERIFIER.verify(root)

    def test_path_traversal_and_decoy_path_substitution_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            provenance, _ = self._clone_minimal_repo(root)
            provenance["aura_stage1"]["swift_implementation"]["path"] = "../outside.swift"
            (root / "Engine/bootloader-provenance.json").write_text(json.dumps(provenance))
            with self.assertRaisesRegex(ValueError, "unsafe path traversal"):
                VERIFIER.verify(root)

            decoy = root / "decoy-package.swift"
            decoy.write_bytes((root / "Recovery/Package.swift").read_bytes())
            provenance2 = json.loads((ENGINE_ROOT / "bootloader-provenance.json").read_text(encoding="utf-8"))
            provenance2["recovery_native_layout"]["package_manifest"]["path"] = "decoy-package.swift"
            (root / "Engine/bootloader-provenance.json").write_text(json.dumps(provenance2))
            with self.assertRaisesRegex(ValueError, "unexpected path"):
                VERIFIER.verify(root)


if __name__ == "__main__":
    unittest.main()
