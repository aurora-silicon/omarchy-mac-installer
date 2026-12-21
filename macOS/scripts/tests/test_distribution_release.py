import base64
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "prepare-distribution-release.py"
spec = importlib.util.spec_from_file_location("distribution_release", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


def delivery_model(profile, run="41"):
    """A model of the published development delivery lineage."""
    repository = {"fedora": "fedora-aurora", "arch": "alarm-aurora", "nixos": "nixos-aurora",
                  "omarchy": "omarchy-aurora", "debian": "debian-aurora", "ubuntu": "ubuntu-aurora"}[profile.split("-")[0]]
    name = f"{profile}-build-{run}.zip"
    return {"status": "enabled", "installationProfile": profile, "evidenceRevision": f"image-build-{run}",
            "payloadArtifact": {"sourceURL": f"https://github.com/aurora-silicon/{repository}/releases/download/"
                                             f"payload-{profile}-{run}/{name}",
                                "fileName": name, "sizeBytes": 1}}


class DistributionReleaseTests(unittest.TestCase):
    def setUp(self):
        mode = patch.dict(os.environ, {"AURORA_FLAVOUR": "aurora", "AURORA_ENABLE_OMARCHY": "0"})
        mode.start()
        self.addCleanup(mode.stop)
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        (self.root / "Packaging").mkdir()
        (self.root / "Packaging/identity.conf").write_text(
            'INSTALLER_PUBLIC_BASE="https://delivery.invalid"\nINSTALLER_STREAM_PATH="native"\n'
            'INSTALLER_HELPER_IDENTIFIER="invalid.example.installer.helper"\n')
        self.profiles = self.root / "profiles"
        self.key = self.root / "private.pem"
        subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(self.key)], check=True)
        der = subprocess.check_output(["openssl", "pkey", "-in", str(self.key), "-pubout", "-outform", "DER"])
        self.public = der[-32:]
        release = self.root / "Release"
        release.mkdir()
        (release / "trust-root.ed25519.pub").write_bytes(self.public)
        import hashlib
        fingerprint = "sha256:" + hashlib.sha256(self.public).hexdigest()
        for profile in module.PROFILES + (module.OMARCHY_PROFILE,) + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            directory.mkdir(parents=True)
            descriptor = {"schema_version": 3, "default_channel": "testing", "trust_root_fingerprint": fingerprint,
                          "helper_mach_service_name": "invalid.example.installer.helper",
                          "helper_code_signing_requirement": 'identifier "invalid.example.installer.helper"',
                          "channels": {channel: {"catalog_url": "https://delivery.invalid/native/Profiles/"
                                                 + profile + "/channels/" + ("edge-alpha" if channel == "edge" else channel) + "/catalog.signed.json"}
                                       for channel in ("stable", "rc", "testing", "edge")}}
            (directory / "release.json").write_text(json.dumps(descriptor))
            (directory / "trust-root.ed25519.pub").write_bytes(self.public)
            catalog = {"channel": "testing", "schemaVersion": 5, "sequence": 1,
                       "models": [delivery_model(profile)]}
            (directory / "catalog.json").write_text(json.dumps(catalog))
            self.sign(directory)
        (release / "release.json").write_text(json.dumps(descriptor))

    def sign(self, directory):
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", str(self.key), "-rawin", "-in",
                        str(directory / "catalog.json"), "-out", str(directory / "catalog.json.sig")], check=True)

    def test_complete_authenticated_set(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))
        self.assertEqual((output / "catalog.json").read_bytes(),
                         (self.profiles / "fedora-gnome/catalog.json").read_bytes())

    def test_complete_native_only_set(self):
        for profile in module.PROFILES + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            catalog = json.loads((directory / "catalog.json").read_text())
            catalog["installer"] = {"minimumVersion": "0.1.0", "latestVersion": "0.1.0"}
            (directory / "catalog.json").write_text(json.dumps(catalog))
            self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))
        self.assertEqual(json.loads((output / "catalog.json").read_text())["schemaVersion"], 5)

    def declare(self, channel):
        for profile in module.PROFILES + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            catalog = json.loads((directory / "catalog.json").read_text())
            catalog["channel"] = channel
            (directory / "catalog.json").write_text(json.dumps(catalog))
            self.sign(directory)

    def test_a_delivery_declaring_testing_is_the_bundled_default(self):
        self.declare("testing")
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual(json.loads((output / "catalog.json").read_text())["channel"], "testing")

    def create_stable_catalogs(self, tag="v0.1.0-alpha.23"):
        # Every delivered profile, Debian included, needs its Stable catalog.
        for profile in module.PROFILES + module.DEBIAN_PROFILES:
            directory = self.profiles / profile
            stable = directory / "channels/stable"
            stable.mkdir(parents=True, exist_ok=True)
            catalog = json.loads((directory / "catalog.json").read_bytes())
            catalog.update(channel="stable", sequence=2)
            catalog["installer"] = {
                "downloadURL": "https://github.com/aurora-silicon/aurora-installer/releases/tag/" + tag
            }
            raw = json.dumps(catalog).encode()
            (stable / "catalog.json").write_bytes(raw)
            self.sign(stable)
            signature = (stable / "catalog.json.sig").read_bytes()
            (stable / "catalog.signed.json").write_text(json.dumps({
                "schema_version": 1, "catalog": base64.b64encode(raw).decode(),
                "signature": base64.b64encode(signature).decode()
            }))
        return tag

    def test_seals_all_profiles_from_the_selected_stable_baseline(self):
        tag = self.create_stable_catalogs()
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
        for profile in module.PROFILES:
            bundled = output / "Profiles" / profile
            source = self.profiles / profile / "channels/stable"
            descriptor = json.loads((bundled / "release.json").read_bytes())
            self.assertEqual(descriptor["default_channel"], "stable")
            self.assertTrue(descriptor["channels"]["testing"]["catalog_url"].endswith(
                "/channels/testing/catalog.signed.json"))
            for name in ("catalog.json", "catalog.json.sig"):
                self.assertEqual((bundled / name).read_bytes(), (source / name).read_bytes())
        self.assertEqual(json.loads((output / "release.json").read_bytes())["default_channel"], "stable")
        self.assertEqual((output / "catalog.json").read_bytes(),
                         (output / "Profiles/fedora-gnome/catalog.json").read_bytes())

    def test_a_stable_default_floors_stable_at_its_seal_and_testing_at_the_delivery(self):
        tag = self.create_stable_catalogs()
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
        for profile in module.PROFILES:
            floor = json.loads((output / "Profiles" / profile / "catalog-floor.json").read_text())
            # Stable is the sealed default (sequence 2); Testing is fetched and
            # floored at the delivery's verified base catalog (sequence 1).
            self.assertEqual(floor["minimum_sequence"], {"stable": 2, "testing": 1})

    def test_refuses_a_stable_envelope_with_different_detached_bytes(self):
        tag = self.create_stable_catalogs()
        directory = self.profiles / "fedora-gnome/channels/stable"
        path = directory / "catalog.signed.json"
        envelope = json.loads(path.read_bytes())
        envelope["catalog"] = base64.b64encode(b"{}").decode()
        path.write_text(json.dumps(envelope))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "Stable envelope differs from its detached catalog"):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
        self.assertFalse(output.exists())

    def test_refuses_stable_catalogs_for_a_different_release(self):
        self.create_stable_catalogs()
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "Stable catalog names a different installer release"):
            module.prepare(self.profiles, output, sealed=True, stable_release_tag="v0.1.0-alpha.22")
        self.assertFalse(output.exists())

    def test_stable_default_accepts_final_rc_beta_and_alpha_release_tags(self):
        for tag in ("v0.1.0", "v0.1.0-rc.1", "v0.2.0-beta.1", "v0.1.0-alpha.28"):
            with self.subTest(tag=tag):
                self.create_stable_catalogs(tag=tag)
                output = self.root / f"output-{tag}"
                with patch.object(module, "ROOT", self.root):
                    module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
                catalog = json.loads((output / "Profiles/fedora-gnome/catalog.json").read_text())
                self.assertEqual(
                    catalog["installer"]["downloadURL"],
                    "https://github.com/aurora-silicon/aurora-installer/releases/tag/" + tag,
                )

    def test_stable_default_refuses_invalid_release_tags(self):
        for tag in ("v0.1.0-alpha.0", "v0.1.0-beta.0", "v0.1.0-rc.0", "v0.1.0-preview.1", "0.1.0", "v0.1.0-", "v0.1"):
            with self.subTest(tag=tag):
                output = self.root / f"output-invalid-{tag}"
                with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                        ValueError, "invalid Stable installer release tag"):
                    module.prepare(self.profiles, output, sealed=True, stable_release_tag=tag)
                self.assertFalse(output.exists())

    def test_a_delivery_signed_for_another_channel_emits_no_release(self):
        for channel in ("stable", "rc", "edge", "", 5):
            with self.subTest(channel=channel):
                self.declare(channel)
                output = self.root / f"output-{channel}"
                with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())

    def rewrite(self, profile, edit):
        directory = self.profiles / profile
        catalog = json.loads((directory / "catalog.json").read_text())
        edit(catalog)
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)

    def set_default(self, channel):
        for path in [self.root / "Release/release.json"] + [self.profiles / p / "release.json"
                                                            for p in module.PROFILES + module.DEBIAN_PROFILES]:
            descriptor = json.loads(path.read_text())
            descriptor["default_channel"] = channel
            path.write_text(json.dumps(descriptor))

    def test_an_undeclared_bundled_default_is_refused(self):
        # Every channel's bundled default catalog must declare that channel,
        # including Testing deliveries matching the former development lineage.
        self.rewrite("fedora-kde", lambda catalog: catalog.pop("channel", None))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "the bundled default catalog must declare testing: fedora-kde"):
            module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())

    def test_the_bundled_default_must_be_the_default_channel(self):
        self.set_default("stable")
        output = self.root / "output"
        self.rewrite("fedora-gnome", lambda catalog: catalog.pop("channel", None))
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "must declare stable"):
            module.prepare(self.profiles, output, sealed=True)
        self.declare("testing")
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(
                ValueError, "must declare stable"):
            module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())
        self.declare("stable")
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual(json.loads((output / "catalog.json").read_text())["channel"], "stable")

    def test_default_accepts_present_profiles_and_opt_in_requires_omarchy(self):
        import shutil
        shutil.rmtree(self.profiles / module.OMARCHY_PROFILE)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            with patch.dict(os.environ, {"AURORA_ENABLE_OMARCHY": "1"}):
                with self.assertRaisesRegex(ValueError, "missing omarchy-hyprland"):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))

    def test_opt_in_adds_the_signed_omarchy_profile(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), patch.dict(os.environ, {"AURORA_ENABLE_OMARCHY": "1"}):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES) | {module.OMARCHY_PROFILE})
        for name in ("catalog.json", "catalog.json.sig"):
            self.assertEqual((output / "Profiles" / module.OMARCHY_PROFILE / name).read_bytes(),
                             (self.profiles / module.OMARCHY_PROFILE / name).read_bytes())

    def test_the_omarchy_flavour_is_the_default_and_carries_only_omarchy(self):
        # The delivery names another app's helper; this app names its own.
        path = self.profiles / module.OMARCHY_PROFILE / "release.json"
        descriptor = json.loads(path.read_text())
        descriptor["helper_mach_service_name"] = "invalid.example.foreign.helper"
        descriptor["helper_code_signing_requirement"] = 'identifier "invalid.example.foreign.helper"'
        path.write_text(json.dumps(descriptor))
        # Nothing but Omarchy's own profile is read.
        shutil.rmtree(self.profiles / "fedora-gnome")
        helper = "invalid.example.installer.helper"
        for team, requirement in (
                (None, f'identifier "{helper}"'),
                ("TESTTEAM01", f'anchor apple generic and identifier "{helper}" '
                               'and certificate leaf[subject.OU] = "TESTTEAM01"')):
            with self.subTest(team=team):
                output = self.root / f"output-{team}"
                with patch.object(module, "ROOT", self.root), patch.dict(os.environ):
                    del os.environ["AURORA_FLAVOUR"], os.environ["AURORA_ENABLE_OMARCHY"]
                    module.prepare(self.profiles, output, sealed=True, signing_team=team)
                self.assertEqual([entry.name for entry in (output / "Profiles").iterdir()],
                                 [module.OMARCHY_PROFILE])
                self.assertEqual((output / "catalog.json").read_bytes(),
                                 (self.profiles / module.OMARCHY_PROFILE / "catalog.json").read_bytes())
                for name in ("release.json", f"Profiles/{module.OMARCHY_PROFILE}/release.json"):
                    written = json.loads((output / name).read_text())
                    self.assertEqual(written["helper_mach_service_name"], helper)
                    self.assertEqual(written["helper_code_signing_requirement"], requirement)

    def test_the_omarchy_flavour_cannot_leave_omarchy_out(self):
        output = self.root / "output"
        for environment in ({"AURORA_FLAVOUR": "omarchy", "AURORA_ENABLE_OMARCHY": "0"},
                            {"AURORA_FLAVOUR": "other"}):
            with self.subTest(environment), patch.object(module, "ROOT", self.root), \
                    patch.dict(os.environ, environment), self.assertRaises(ValueError):
                module.prepare(self.profiles, output, sealed=True)
            self.assertFalse(output.exists())

    def test_debian_profiles_are_included_when_present_and_require_all_three(self):
        import shutil
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES))
        for profile in module.DEBIAN_PROFILES:
            for name in ("catalog.json", "catalog.json.sig"):
                self.assertEqual((output / "Profiles" / profile / name).read_bytes(),
                                 (self.profiles / profile / name).read_bytes())
        shutil.rmtree(output)
        shutil.rmtree(self.profiles / "debian-gnome")
        with patch.object(module, "ROOT", self.root):
            with self.assertRaisesRegex(ValueError, "missing debian-gnome"):
                module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())
        for profile in ("debian-kde", "debian-minimal"):
            shutil.rmtree(self.profiles / profile)
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()}, set(module.PROFILES))

    def test_ubuntu_profiles_are_included_when_present_and_require_both(self):
        import hashlib, shutil
        fingerprint = "sha256:" + hashlib.sha256(self.public).hexdigest()
        for profile in module.UBUNTU_PROFILES:
            directory = self.profiles / profile
            directory.mkdir(parents=True)
            descriptor = {"schema_version": 3, "default_channel": "testing", "trust_root_fingerprint": fingerprint,
                          "helper_mach_service_name": "invalid.example.installer.helper",
                          "helper_code_signing_requirement": 'identifier "invalid.example.installer.helper"',
                          "channels": {channel: {"catalog_url": "https://delivery.invalid/native/Profiles/"
                                                 + profile + "/channels/" + ("edge-alpha" if channel == "edge" else channel) + "/catalog.signed.json"}
                                       for channel in ("stable", "rc", "testing", "edge")}}
            (directory / "release.json").write_text(json.dumps(descriptor))
            (directory / "trust-root.ed25519.pub").write_bytes(self.public)
            (directory / "catalog.json").write_text(json.dumps({
                "schemaVersion": 5, "channel": "testing", "sequence": 1, "models": [delivery_model(profile)]}))
            self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        self.assertEqual({entry.name for entry in (output / "Profiles").iterdir()},
                         set(module.PROFILES) | set(module.DEBIAN_PROFILES) | set(module.UBUNTU_PROFILES))
        self.assertEqual(module.UBUNTU_PROFILES, ("ubuntu-gnome", "ubuntu-minimal"))
        shutil.rmtree(output)
        shutil.rmtree(self.profiles / "ubuntu-minimal")
        with patch.object(module, "ROOT", self.root):
            with self.assertRaisesRegex(ValueError, "missing ubuntu-minimal"):
                module.prepare(self.profiles, output, sealed=True)
        self.assertFalse(output.exists())

    def test_engine_pinning_catalogs_emit_no_release(self):
        directory = self.profiles / "fedora-kde"
        catalog = json.loads((directory / "catalog.json").read_text())
        catalog["schemaVersion"] = 4
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(ValueError, "native-only schema 5"):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())
        catalog["schemaVersion"] = 5
        catalog["models"][0]["engineArtifact"] = {"fileName": "engine.tar.gz"}
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)
        with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(ValueError, "execution archive"):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_tampered_catalog_emits_no_partial_release(self):
        directory = self.profiles / "nixos-minimal"
        with (directory / "catalog.json").open("a") as stream:
            stream.write(" ")
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(subprocess.CalledProcessError):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_valid_signature_cannot_substitute_another_profile(self):
        directory = self.profiles / "arch-kde"
        catalog = json.loads((directory / "catalog.json").read_text())
        catalog["models"][0]["installationProfile"] = "fedora-kde"
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_descriptor_must_use_the_configured_host(self):
        directory = self.profiles / "fedora-kde"
        descriptor = json.loads((directory / "release.json").read_text())
        descriptor["channels"]["edge"]["catalog_url"] = "https://foreign.invalid/catalog.signed.json"
        (directory / "release.json").write_text(json.dumps(descriptor))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output)
        self.assertFalse(output.exists())

    def test_named_build_binds_root_and_all_profiles_without_changing_signed_catalogs(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True, signing_team="TESTTEAM01")
        expected = ('anchor apple generic and identifier "invalid.example.installer.helper" '
                    'and certificate leaf[subject.OU] = "TESTTEAM01"')
        descriptors = [output / "release.json"] + [output / "Profiles" / p / "release.json" for p in module.PROFILES]
        for descriptor in descriptors:
            self.assertEqual(json.loads(descriptor.read_text())["helper_code_signing_requirement"], expected)
        for profile in module.PROFILES:
            for name in ("catalog.json", "catalog.json.sig", "trust-root.ed25519.pub"):
                self.assertEqual((output / "Profiles" / profile / name).read_bytes(),
                                 (self.profiles / profile / name).read_bytes())

    def test_invalid_team_and_changed_helper_emit_no_partial_named_release(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output, signing_team='bad"team')
        self.assertFalse(output.exists())
        path = self.profiles / "arch-minimal/release.json"
        descriptor = json.loads(path.read_text())
        descriptor["helper_mach_service_name"] = "invalid.example.foreign.helper"
        path.write_text(json.dumps(descriptor))
        with patch.object(module, "ROOT", self.root), self.assertRaises(ValueError):
            module.prepare(self.profiles, output, signing_team="TESTTEAM01")
        self.assertFalse(output.exists())

    def resequence(self, profile, sequence):
        directory = self.profiles / profile
        catalog = json.loads((directory / "catalog.json").read_text())
        catalog["sequence"] = sequence
        (directory / "catalog.json").write_text(json.dumps(catalog))
        self.sign(directory)

    def test_each_profile_records_its_verified_catalog_sequence_as_the_testing_floor(self):
        for index, profile in enumerate(module.PROFILES):
            self.resequence(profile, 1700000000 + index)
        for sealed in (True, False):
            with self.subTest(sealed=sealed):
                output = self.root / f"output-{sealed}"
                with patch.object(module, "ROOT", self.root):
                    module.prepare(self.profiles, output, sealed=sealed)
                manifest = json.loads((output / "profile-manifest.json").read_text())
                for index, profile in enumerate(module.PROFILES):
                    path = output / "Profiles" / profile / "catalog-floor.json"
                    self.assertTrue(path.is_file() and not path.is_symlink())
                    self.assertEqual(path.stat().st_mode & 0o022, 0)
                    self.assertEqual(json.loads(path.read_text()), {
                        "schema_version": 1, "minimum_sequence": {"testing": 1700000000 + index}})
                    self.assertEqual(manifest["profiles"][profile]["sequence"], 1700000000 + index)
                # The floor is per profile; the root descriptor has no catalog of its own.
                self.assertFalse((output / "catalog-floor.json").exists())

    def test_the_floor_is_the_only_addition_to_the_emitted_release(self):
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        delivered = ("catalog.json", "catalog.json.sig", "release.json", "trust-root.ed25519.pub")
        self.assertEqual({entry.name for entry in output.iterdir()},
                         {"Profiles", "catalog.json", "catalog.json.sig", "release.json",
                          "trust-root.ed25519.pub", "profile-manifest.json"})
        for profile in module.PROFILES:
            self.assertEqual({entry.name for entry in (output / "Profiles" / profile).iterdir()},
                             set(delivered) | {"catalog-floor.json"})
            for name in ("catalog.json", "catalog.json.sig", "trust-root.ed25519.pub"):
                self.assertEqual((output / "Profiles" / profile / name).read_bytes(),
                                 (self.profiles / profile / name).read_bytes())
            # The bundled descriptor stays schema 3 with its exact key set.
            self.assertEqual(json.loads((output / "Profiles" / profile / "release.json").read_text()),
                             json.loads((self.profiles / profile / "release.json").read_text()))
        unsealed = self.root / "unsealed"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, unsealed)
        for profile in module.PROFILES:
            self.assertEqual({entry.name for entry in (unsealed / "Profiles" / profile).iterdir()},
                             {"release.json", "trust-root.ed25519.pub", "catalog-floor.json"})

    def test_a_catalog_without_a_usable_sequence_emits_no_release(self):
        for sequence in (0, -1, 1 << 64, True, 1.5, "7", None):
            with self.subTest(sequence=sequence):
                self.resequence("arch-gnome", sequence)
                output = self.root / "output"
                with patch.object(module, "ROOT", self.root), self.assertRaisesRegex(ValueError, "sequence"):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())


    def envelope(self, profile, directory_name, catalog, key=None, signature=None):
        """Writes Profiles/<profile>/channels/<directory_name>/catalog.signed.json."""
        import base64
        directory = self.profiles / profile / "channels" / directory_name
        directory.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(catalog).encode()
        (directory / "payload.json").write_bytes(payload)
        subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", str(key or self.key), "-rawin", "-in",
                        str(directory / "payload.json"), "-out", str(directory / "payload.sig")], check=True)
        if signature is None:
            signature = (directory / "payload.sig").read_bytes()
        for name in ("payload.json", "payload.sig"):
            (directory / name).unlink()
        (directory / "catalog.signed.json").write_text(json.dumps({
            "schema_version": 1, "catalog": base64.b64encode(payload).decode(),
            "signature": base64.b64encode(signature).decode()}))
        return directory / "catalog.signed.json"

    @staticmethod
    def channel_catalog(sequence, channel=None, profile=None):
        catalog = {"schemaVersion": 5, "sequence": sequence,
                   "models": [] if profile is None else [{"status": "enabled", "installationProfile": profile}]}
        if channel is not None:
            catalog["channel"] = channel
        return catalog

    def publish_all_channels(self):
        """The delivery layout at aurora-distributions main: every profile has
        stable, rc, edge-alpha, testing and the legacy edge alias."""
        expected = {}
        for index, profile in enumerate(module.PROFILES + (module.OMARCHY_PROFILE,)):
            self.envelope(profile, "stable", self.channel_catalog(1600000000 + index, "stable"))
            self.envelope(profile, "rc", self.channel_catalog(1610000000 + index, "rc"))
            self.envelope(profile, "edge-alpha", self.channel_catalog(1620000000 + index, "edge", profile))
            # Neither is read for a floor: Testing's comes from catalog.json,
            # and channels/edge is the legacy Testing alias no build fetches.
            self.envelope(profile, "testing", self.channel_catalog(1630000000 + index))
            self.envelope(profile, "edge", self.channel_catalog(1640000000 + index))
            expected[profile] = {"testing": 1, "stable": 1600000000 + index,
                                 "rc": 1610000000 + index, "edge": 1620000000 + index}
        return expected

    def test_every_fetched_channel_gets_the_floor_of_its_verified_signed_catalog(self):
        expected = self.publish_all_channels()
        for sealed in (True, False):
            with self.subTest(sealed=sealed):
                output = self.root / f"output-{sealed}"
                with patch.object(module, "ROOT", self.root):
                    module.prepare(self.profiles, output, sealed=sealed)
                for profile in module.PROFILES:
                    directory = output / "Profiles" / profile
                    self.assertEqual(json.loads((directory / "catalog-floor.json").read_text()), {
                        "schema_version": 1, "minimum_sequence": expected[profile]})
                    # Only the floor is emitted; the channel envelopes stay
                    # on the delivery and are fetched at runtime.
                    self.assertFalse((directory / "channels").exists())
                    self.assertEqual(
                        {entry.name for entry in directory.iterdir()},
                        ({"catalog.json", "catalog.json.sig"} if sealed else set())
                        | {"release.json", "trust-root.ed25519.pub", "catalog-floor.json"})
                # The sealed default is unchanged: Testing's floor is the
                # sealed catalog's own sequence.
                if sealed:
                    self.assertEqual(json.loads((output / "catalog.json").read_text())["sequence"],
                                     expected["fedora-kde"]["testing"])

    def test_a_channel_without_a_signed_catalog_in_the_delivery_gets_no_floor(self):
        self.envelope("arch-kde", "rc", self.channel_catalog(1700000005, "rc"))
        self.envelope("arch-kde", "edge-alpha", self.channel_catalog(1700000006))
        output = self.root / "output"
        with patch.object(module, "ROOT", self.root):
            module.prepare(self.profiles, output, sealed=True)
        floor = lambda profile: json.loads(
            (output / "Profiles" / profile / "catalog-floor.json").read_text())["minimum_sequence"]
        # An empty Edge catalog that declares no channel is what the app
        # accepts for Edge, so it is floored too.
        self.assertEqual(floor("arch-kde"), {"testing": 1, "rc": 1700000005, "edge": 1700000006})
        self.assertEqual(floor("fedora-kde"), {"testing": 1})

    def test_an_unverified_channel_catalog_emits_no_release(self):
        import base64
        import shutil
        other = self.root / "other.pem"
        subprocess.run(["openssl", "genpkey", "-algorithm", "ED25519", "-out", str(other)], check=True)

        def foreign_key():
            self.envelope("nixos-kde", "stable", self.channel_catalog(9, "stable"), key=other)

        def tampered():
            path = self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"))
            envelope = json.loads(path.read_text())
            envelope["catalog"] = base64.b64encode(json.dumps(self.channel_catalog(99, "rc")).encode()).decode()
            path.write_text(json.dumps(envelope))

        def short_signature():
            self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"), signature=b"x" * 63)

        def another_channel():
            # A validly signed Testing catalog can't stand in for Stable.
            self.envelope("nixos-kde", "stable", self.channel_catalog(9, "testing"))

        def stable_as_edge():
            self.envelope("nixos-kde", "edge-alpha", self.channel_catalog(9, "stable"))

        def another_profile():
            self.envelope("nixos-kde", "edge-alpha", self.channel_catalog(9, "edge", "fedora-kde"))

        def unusable_sequence():
            self.envelope("nixos-kde", "rc", self.channel_catalog(1 << 64, "rc"))

        def old_schema():
            catalog = self.channel_catalog(9, "rc")
            catalog["schemaVersion"] = 4
            self.envelope("nixos-kde", "rc", catalog)

        def extra_key():
            path = self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"))
            envelope = json.loads(path.read_text())
            envelope["note"] = "x"
            path.write_text(json.dumps(envelope))

        def not_base64():
            path = self.envelope("nixos-kde", "rc", self.channel_catalog(9, "rc"))
            envelope = json.loads(path.read_text())
            envelope["catalog"] = "not base64!"
            path.write_text(json.dumps(envelope))

        def symlinked():
            path = self.envelope("nixos-kde", "testing", self.channel_catalog(9, "rc"))
            (self.profiles / "nixos-kde/channels/rc").mkdir(parents=True)
            (self.profiles / "nixos-kde/channels/rc/catalog.signed.json").symlink_to(path)

        def directory_in_place():
            (self.profiles / "nixos-kde/channels/rc/catalog.signed.json").mkdir(parents=True)

        cases = [(foreign_key, subprocess.CalledProcessError), (tampered, subprocess.CalledProcessError),
                 (short_signature, ValueError), (another_channel, ValueError), (stable_as_edge, ValueError),
                 (another_profile, ValueError), (unusable_sequence, ValueError), (old_schema, ValueError),
                 (extra_key, ValueError), (not_base64, ValueError), (symlinked, ValueError),
                 (directory_in_place, ValueError)]
        for arrange, error in cases:
            with self.subTest(arrange.__name__):
                shutil.rmtree(self.profiles / "nixos-kde/channels", ignore_errors=True)
                arrange()
                output = self.root / "output"
                with patch.object(module, "ROOT", self.root), self.assertRaises(error):
                    module.prepare(self.profiles, output, sealed=True)
                self.assertFalse(output.exists())


if __name__ == "__main__":
    unittest.main()
