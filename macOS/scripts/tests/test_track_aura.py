"""Tests for macOS/scripts/track_aura.py."""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS_DIR))

import track_aura  # noqa: E402


class TrackAuraTests(unittest.TestCase):
    def _make_repo(self, tmp: Path, commit: str, pinned: dict) -> Path:
        repo = tmp / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.invalid"], check=True)
        constraints = repo / track_aura.CONSTRAINTS_REL
        constraints.parent.mkdir(parents=True, exist_ok=True)
        constraints.write_text(
            json.dumps(
                {
                    "schema": 1,
                    "stage1_iboot": {
                        "j316sap": {
                            "booted_bytes": [1050000, 1703936],
                            "rejected_bytes": [4063232, 4390912],
                        }
                    },
                    "pinned_stage1_bytes": pinned,
                },
                indent=1,
            )
            + "\n"
        )
        subprocess.run(
            ["git", "-C", str(repo), "update-index", "--add", "--cacheinfo", f"160000,{commit},aura"],
            check=True,
        )
        subprocess.run(["git", "-C", str(repo), "add", str(track_aura.CONSTRAINTS_REL)], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
        return repo

    def test_extract_marker_and_measure_stage1(self):
        with tempfile.TemporaryDirectory() as td:
            blob = b"\x00" * 128 + b"##aura_ver##1.0.0b18-gd8eb8ad4\x00" + b"\xff" * 64
            stage1 = Path(td) / "aura.bin"
            stage1.write_bytes(blob)
            size_bytes, digest, marker = track_aura.measure_stage1(stage1)
            self.assertEqual(size_bytes, len(blob))
            self.assertEqual(len(digest), 64)
            self.assertEqual(marker, "1.0.0b18-gd8eb8ad4")

    def test_extract_marker_rejects_missing_marker(self):
        with self.assertRaises(ValueError):
            track_aura.extract_aura_marker(b"no marker here")

    def test_apply_updates_constraints_and_gitlink_and_passes_check(self):
        old_sha = "3" * 40
        new_sha = "d" * 40
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo = self._make_repo(
                root,
                old_sha,
                {old_sha: {"bytes": 1638400, "evidence": "old build"}},
            )
            stage1 = root / "aura.bin"
            stage1.write_bytes(b"A" * 1638300 + b"##aura_ver##1.0.0b18-gdddddddd\x00" + b"B" * 69)
            result = track_aura.apply_update(
                repo,
                new_sha,
                stage1,
                "built 2026-12-01 with RELEASE=1 CHAINLOADING=1",
                update_gitlink=True,
            )
            self.assertEqual(result["commit"], new_sha)
            self.assertEqual(result["bytes"], stage1.stat().st_size)
            self.assertEqual(result["marker"], "1.0.0b18-gdddddddd")
            checked_commit, checked_bytes = track_aura.check_constraints(repo)
            self.assertEqual(checked_commit, new_sha)
            self.assertEqual(checked_bytes, stage1.stat().st_size)
            # Historical entry is preserved
            doc = json.loads((repo / track_aura.CONSTRAINTS_REL).read_text())
            self.assertIn(old_sha, doc["pinned_stage1_bytes"])
            self.assertIn(new_sha, doc["pinned_stage1_bytes"])

    def test_oversized_stage1_is_refused(self):
        old_sha = "1" * 40
        new_sha = "2" * 40
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            repo = self._make_repo(
                root,
                old_sha,
                {old_sha: {"bytes": 1638400, "evidence": "old build"}},
            )
            stage1 = root / "aura-too-big.bin"
            stage1.write_bytes(b"##aura_ver##1.0.0b18-g22222222\x00" + b"\x00" * 4063232)
            with self.assertRaisesRegex(ValueError, "iBoot rejection limit"):
                track_aura.apply_update(repo, new_sha, stage1, "test")

    def test_current_repo_passes_check(self):
        repo_root = Path(__file__).resolve().parents[3]
        commit, size_bytes = track_aura.check_constraints(repo_root)
        self.assertRegex(commit, track_aura.HEX40)
        self.assertGreater(size_bytes, 0)


if __name__ == "__main__":
    unittest.main()
