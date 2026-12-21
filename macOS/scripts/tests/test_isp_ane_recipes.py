# SPDX-License-Identifier: MIT
"""The compiled-in camera ANE (ispane.afpp) recipe list is consistent: the
generator pins the index, the index pins every recipe, every image is a stub
restore image of the sealed inspection policy, and every recipe validates
against Recipe.swift's exact schema and bounds and selects only
System/Library/Isp/afpp/<board>/ispane.afpp. Offsets and digests only; no network."""
import hashlib
import json
import pathlib
import re
import sys
import unittest

MACOS = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(MACOS / "scripts"))
import radio_firmware_recipes  # noqa: E402

RESOURCES = MACOS / "Sources" / "AuroraFirmware" / "Resources" / "isp-ane"
GENERATOR = MACOS / "Sources" / "AuroraFirmwareRecipeGenerator" / "main.swift"
AFPP = "System/Library/Isp/afpp/"
SEGMENT_BYTES = 1_048_576
CLUSTER_WIDTH = 256
CLUSTER_HEADER_BYTES = CLUSTER_WIDTH * 72 + 32
MAX_FILE_BYTES = 64 * 1024 * 1024
HEX64 = re.compile(r"\A[0-9a-f]{64}\Z")


def sha(data):
    return hashlib.sha256(data).hexdigest()


class ISPANERecipePinTest(unittest.TestCase):
    def setUp(self):
        self.raw = (RESOURCES / "index.json").read_bytes()
        self.index = json.loads(self.raw)

    def test_generator_pins_the_index(self):
        found = re.search(r'let ispANEIndexDigest = "([0-9a-f]{64})"', GENERATOR.read_text())
        self.assertIsNotNone(found)
        self.assertEqual(found.group(1), sha(self.raw))

    def test_every_image_is_an_admitted_stub_and_every_recipe_validates(self):
        policy = dict(radio_firmware_recipes.policy_images())
        names = {p.name for p in RESOURCES.glob("*.json")} - {"index.json"}
        expected = set()
        self.assertEqual(self.index["schema"], 1)
        self.assertEqual(self.index["kind"], "aurora-isp-ane-restore-images")
        seen_builds = set()
        for image in self.index["images"]:
            self.assertIn(image["url"], policy)
            self.assertNotIn(image["build"], seen_builds)
            seen_builds.add(image["build"])
            self.assertTrue(HEX64.match(image["sha256"]))
            self.assertGreater(image["size_bytes"], 0)
            for device, board in image["boards"].items():
                self.assertTrue(device.endswith("ap"), device)
                self.assertEqual(device[:-2], board)
            self.assertEqual(set(image["boards"].values()), set(image["recipes"]))
            if image["build"] in ("25G83", "26B123"):
                for board in ("j614s", "j616s", "j614c", "j616c"):
                    self.assertEqual(image["boards"].get(f"{board}ap"), board)
                self.assertNotIn("j473ap", image["boards"])
                self.assertNotIn("j274ap", image["boards"])
            for board, digest in image["recipes"].items():
                name = f"{image['build']}-{board}.json"
                expected.add(name)
                raw = (RESOURCES / name).read_bytes()
                self.assertEqual(sha(raw), digest)
                recipe = json.loads(raw)
                # Mirror Recipe.swift strictRecipe + validate() checks.
                self.assertEqual(
                    set(recipe.keys()),
                    {"schema", "source", "system_image", "member_offset",
                     "zip_header", "prefix", "headers", "segments", "files"},
                )
                self.assertEqual(recipe["schema"], 1)
                self.assertEqual(recipe["source"]["url"], image["url"])
                self.assertEqual(recipe["source"]["size_bytes"], image["size_bytes"])
                self.assertEqual(recipe["source"]["sha256"], image["sha256"])
                system = recipe["system_image"]
                decoded = system["decoded"]
                self.assertTrue(HEX64.match(system["sha256"]))
                self.assertTrue(HEX64.match(decoded["sha256"]))
                self.assertEqual(
                    recipe["zip_header"]["offset"] + recipe["zip_header"]["size"],
                    recipe["member_offset"],
                )
                self.assertEqual(recipe["prefix"]["offset"], 0)
                self.assertGreaterEqual(recipe["prefix"]["size"], 156)

                clusters = {h["cluster"] for h in recipe["headers"]}
                self.assertEqual(len(clusters), len(recipe["headers"]))
                encrypted = sum(h["size"] for h in recipe["headers"])
                for h in recipe["headers"]:
                    self.assertEqual(h["size"], CLUSTER_HEADER_BYTES)
                    self.assertTrue(HEX64.match(h["sha256"]))
                    self.assertTrue(HEX64.match(h["expected_mac"]))

                seg_ids = {int(k) for k in recipe["segments"]}
                for k, seg in recipe["segments"].items():
                    sid = int(k)
                    self.assertEqual(str(sid), k)
                    self.assertIn(sid // CLUSTER_WIDTH, clusters)
                    self.assertGreater(seg["size"], 0)
                    self.assertLessEqual(seg["size"], SEGMENT_BYTES)
                    self.assertTrue(HEX64.match(seg["sha256"]))
                    encrypted += seg["size"]
                self.assertLessEqual(encrypted, MAX_FILE_BYTES)

                self.assertEqual(len(recipe["files"]), 1)
                f = recipe["files"][0]
                want_path = f"{AFPP}{board}/ispane.afpp"
                self.assertEqual(f["name"], want_path)
                self.assertEqual(f["source"], want_path)
                self.assertEqual(f["transform"], "identity")
                self.assertGreater(f["size"], 0)
                self.assertLessEqual(f["size"], MAX_FILE_BYTES)
                self.assertTrue(HEX64.match(f["raw_sha256"]))
                self.assertTrue(HEX64.match(f["sha256"]))
                needed_segs = set()
                needed_clusters = set()
                for st in f["storage"]:
                    self.assertTrue(HEX64.match(st["sha256"]))
                    span_sum = 0
                    for sp in st["spans"]:
                        self.assertGreater(sp["size"], 0)
                        span_sum += sp["size"]
                        for sid in range(
                            sp["offset"] // SEGMENT_BYTES,
                            (sp["offset"] + sp["size"] - 1) // SEGMENT_BYTES + 1,
                        ):
                            needed_segs.add(sid)
                            needed_clusters.add(sid // CLUSTER_WIDTH)
                    self.assertEqual(span_sum, st["size"])
                self.assertEqual(needed_segs, seg_ids)
                self.assertEqual(needed_clusters, clusters)
        self.assertEqual(names, expected)


if __name__ == "__main__":
    unittest.main()
