# Speaker tuning collection

Based on [aurora-audio-dsp](#attribution) by saku (MIT). The collection described here follows saku's `tools/macos-collector/collect-audio-tuning.sh`, and saku is the co-author of this specification and of the installer commits that implement it.

## Purpose

macOS protects and voices each Mac's internal speakers with tuning that belongs to that Mac: a per-model tuning folder and, on Macs with speaker calibration, a per-unit factory calibration record. The Linux speaker protection (speakerguardd v2) and the speaker graph read their parameters from these files, so that Linux uses the same limits macOS uses on the same machine.

The per-model tuning comes only from Apple's restore image (IPSW) of the speaker safety stack's pinned macOS release, 27.2, for every Mac whatever macOS it runs; only the per-unit values come from the Mac itself. The installer fetches the files on the user's Mac by authenticated byte ranges and stores them with the unit's calibration in the per-machine vendor firmware on the ESP, next to the Wi-Fi, Bluetooth and camera firmware. Nothing is shipped: no installer package, release asset, repository or test fixture carries Apple tuning data; the installer carries only range recipes (offsets, sizes and SHA-256 digests). Tests use synthetic files.

## Source

`macOS/Sources/AuroraFirmware/Resources/speaker-tuning/index.json` is the one record of the pin: the release (27.2) and its restore images in order, UniversalMac_27.2_26B123 and UniversalMac_27.2_26B8125, each with its URL, size and SHA-256. For each image it lists the boards its BuildManifest carries (`DeviceClass`, `j713ap`) with the `acoustic-id` the board's device tree in the same image names, and the SHA-256 of one sealed range recipe per AID. The installer uses the first image that carries the Mac's board (`target-type` plus `ap`). There are no board tables in code: `macOS/scripts/speaker_tuning_recipes.py` writes the index and the recipes from the images themselves.

- The Mac's `acoustic-id` must be the one the image names for its board. A board no pinned image carries, a different AID, a recipe that fails its pins or a download that fails leaves the tuning out, with an error in the log. There is no fallback: not the running macOS, not another build. Linux then keeps the speakers muted.
- A recipe names, from the image's System volume, every file of `System/Library/Audio/Tunings/AID<n>/` (sidecars skipped, an in-folder link as a copy of the file it names), `DeviceDSPDatabase.plist` when the image has it, `Config/AID<n>.plist`, `DRC/loudness-manager.plist` when present, the `Common/` files the entry's `Built-in Speaker` modes reference, and the AudioDSP component (`System/Library/Components/AudioDSP.component/Contents/MacOS/AudioDSP`). Each is pinned by size and SHA-256, with the AEA segments and APFS spans that hold it; about 25 to 30 MB is fetched.
- The extracted files keep the System volume layout under the installer's private working directory (`native-firmware/<recipe SHA-256>/raw`), are verified again before a retry reuses them, and are then collected exactly as below. The bundle's `macos_build` is the image's build.
- To move the pin, regenerate the index and recipes from complete local copies of the new images (`python3 -I macOS/scripts/speaker_tuning_recipes.py --help`), and update the generator's pinned index digest (`AuroraFirmwareRecipeGenerator`).

## Inputs

| Input | Source | Present on |
|---|---|---|
| `acoustic-id` | device tree `/product/audio` (one audio node; a little-endian 32-bit word) | every Mac with built-in audio |
| tuning folder | the pinned restore image's `System/Library/Audio/Tunings/AID<acoustic-id>/`, every regular file, recursively | every Mac with an `acoustic-id` |
| `speaker-thiele-small` | the same device-tree node, raw bytes | Macs with speaker calibration (MacBook Air and Pro); absent on Mac mini, iMac and Mac Studio |
| DSP database entry | the image's `Tunings/AID<acoustic-id>/DSP/DSPDatabase.plist` (macOS 27, copied unchanged when it holds only the `AID<acoustic-id>` key) or, when that file is absent, the shared `Tunings/DeviceDSPDatabase.plist` (up to macOS 26, only the `AID<acoustic-id>` key, re-encoded as an XML property list with that one key) | required |
| shared files | files outside `AID<acoustic-id>/` that the entry's `Built-in Speaker` modes reference, under the image's `Tunings/Common/` | only when referenced |
| loudness manager | the image's `Tunings/DRC/loudness-manager.plist`, unchanged | only when its `Supported_Hardware` lists `AID<acoustic-id>` |
| volume configuration | the image's `Tunings/Config/AID<acoustic-id>.plist`, unchanged | required |
| lsm2 masker lattice | the image's AudioDSP component (`System/Library/Components/AudioDSP.component/Contents/MacOS/AudioDSP`): the one table that passes the rule in [The lsm2 masker lattice](#the-lsm2-masker-lattice), 800 bytes | required |
| board | device tree root `target-type` (`J616s`, or `J616sAP`), lowercased without `AP`: `j616s`, the name the Linux device tree's first compatible carries | every Mac; optional |
| unit ID | device tree root `serial-number`, hashed (see [The unit](#the-unit)); the serial number itself is never stored | every Mac; optional |
| speaker ID (`spid`) | IORegistry service plane: `speakerID` of the one `AppleEmbeddedAudioDevice` whose `device UID` is `Speaker` | Macs whose speaker driver publishes it (the J616s does); optional |

The DSP database entry is the selection table. macOS 27 removed the shared `DeviceDSPDatabase.plist` and keeps each Mac's entry in its own folder as `AID<n>/DSP/DSPDatabase.plist`, with the same shape (one top-level key, `AID<n>`). The collector reads that file when it exists and the shared database otherwise, and writes the entry as `DeviceDSPDatabase.plist` in the bundle either way, so readers see one layout. A per-folder file that holds only the `AID<n>` key is copied byte for byte (macOS writes it as a binary property list); anything else is reduced to that key and re-encoded as XML, as for the shared database. Readers must accept both encodings. Apple's mode names are irregular (`48k - Movie- SSI` next to `48k - General - SSI`, and both `48k - Dictation` and `48k - Dictation ` with a trailing space), so readers must match keys exactly and never normalise them. The `GenericDSPDatabase.plist` (key `Generic`) is the fallback for devices without an entry and is not collected.

The `Path` values in the entry are relative to `Tunings/`. The speaker modes of every Apple silicon entry seen so far, on macOS 26 and 27, reference only their own `AID<n>/` folder. Headphone modes reference `Common/Graphs` and `Common/Strips`. The collector follows every `Path` under the `Built-in Speaker` device and collects the ones under `Common/` too, so a speaker graph that uses a shared strip still ships whole. Headphone and microphone references are not followed. A speaker reference outside `AID<n>/` and `Common/`, or one that is absolute, has `.` or `..` components, is a link or names a missing file, fails the collection.

The loudness manager (`DRC/loudness-manager.plist`) is not referenced by any graph. It lists, in `Supported_Hardware`, the AIDs whose output macOS runs through its dynamic range control, with the parameters under `Format`. It changes the speaker loudness on those Macs (the MacBook Neo, `AID44`, among them), so it is collected only when it lists this Mac's AID. A loudness manager that cannot be parsed fails the collection.

For each built-in speaker configuration (general, voice, movie and so on, per speaker vendor) it gives the graph, strip and property strip to use, and the underlying device properties that select among them. The volume configuration gives the speaker's output volume range and scalars. Both are needed to reproduce macOS's speaker graph and loudness.

The speaker ID selects among the speaker vendor variants in the DSP database entry. It is the HAL's `spid` property, which macOS reads from the IORegistry property `speakerID` of the built-in speaker device (`AppleEmbeddedAudioDevice`, `device UID` `Speaker`). The driver builds it from the speaker assembly's strap pins and publishes 65535 when the strap is not a valid ID. The native installer reads it through IOKit, read only, without opening any user client. The standalone Python collector reads the same property with `ioreg`. Exactly one `Speaker` service must carry it as an integer from 0 to 4294967295. Otherwise the ID is unknown, and an unknown ID never fails collection. The value is stored as reported, so 65535 is kept as 65535.

- The tuning folder is read from the files extracted from the pinned restore image ([Source](#source)), never from the running macOS.
- AppleDouble (`._*`) and `.DS_Store` sidecars are skipped. A link is kept only when it names a regular file inside the folder, and is stored as a copy of that file.
- A short read fails the whole collection: a directory that cannot be listed, a link to a directory, a link that does not resolve to a regular file inside the folder, a missing DSP database entry or volume configuration, or a speaker reference that cannot be collected. There is no partial bundle.
- A Mac without speaker calibration still gets its tuning folder. A Mac without an `acoustic-id` gets nothing and installs normally.
- Collection never stops an installation. A failure, an ambiguous device tree (two audio nodes with an `acoustic-id`), restore-image data that is missing or does not match its pins, or an implausible input leaves the tuning out entirely, never partly. Linux then keeps the speakers muted. Cancellation still ends the step.
- Every Mac with a protection unit is covered the same way, because the whole folder is copied. On the MacBook Neo (`AID44`), the protection parameters (lsm2) live in the speaker strip's preset, not in a separate plist, so the strip is the parameter source. On the V/I MacBooks, spp3 also has a sidecar plist. No unit-specific selection happens at collection time.
- Bounds: at most 1024 files and 64 MiB for the folder, the shared files and the selection data together, 64 MiB for the DSP database read, 1 MiB each for the volume configuration and the loudness manager, and 4 KiB for the calibration record. The largest folder seen so far is 34 files and 2.4 MB.

## The unit

The `speaker-thiele-small` record is the factory calibration of one unit, not of the model. A bundle copied from another Mac of the same model passes every other check, and its resistances would seed the Linux closed loop of the wrong speakers: about 8 K of coil temperature error per 3 % of resistance error. So the manifest names the Mac the bundle was collected on, and Linux refuses the bundle on any other.

- `board` is the device tree root's `target-type` lowercased, with a trailing `AP` dropped: `J616s` gives `j616s`. It matches the first `compatible` of the Linux device tree (`apple,j616s`).
- `unit_id` is the SHA-256, as 64 lowercase hex digits, over the 23 bytes `aurora-speaker-unit-v1` and a NUL, followed by the device tree root's `serial-number` without its trailing NUL bytes. macOS has the property in the `IODeviceTree` root, padded to 32 bytes. aura copies the same ADT property into the Linux device tree root, with one NUL, where it reads as `/proc/device-tree/serial-number`. Both sides therefore hash the same bytes. A serial number that is empty, longer than 64 bytes, or holds anything but printable non-space ASCII gives no unit ID.
- Both are read only. An unreadable identity never fails the collection: the keys are then `null` (bundles from native installers before this change omit them), and Linux runs the speakers without the per-unit calibration until the tuning is collected again.
- On Linux, speakerguardd (`aurora-speaker-tuning compile`) refuses a bundle whose `board` is not this Mac's or whose `unit_id` is not that of this Mac's `serial-number`. No blob is compiled, and the speakers stay at the kernel's floor. A bundle without `unit_id` (collected before this field) compiles without its calibration, so every channel runs open loop at its base limit. The journal says to collect it again.
- Domain separation keeps the hash from being a plain SHA-256 of a serial number. It is integrity binding, not a secret or a signature.

Test vector: the made-up serial `SYNTHETIC0A` gives `22fea1b624a25cb3e103ed668fc37e1ef5c0d445e195029caf273827923c793d`.

## The lsm2 masker lattice

The lsm2 protection unit (the MacBook Neo's) reduces a 640-point spectrum to 100 buckets and judges masking on them. The bucket edges are a table in macOS's AudioDSP component. No formula reproduces them, so the collector reads the table from the pinned restore image's component, like the rest of the tuning, and nothing ships it.

The table is found by its structure alone, with no offset, hash or symbol. For each Mach-O slice of the component (there are two on macOS 26 and three on macOS 27), the collector parses the load commands, takes the one `__TEXT,__const` section, and considers every naturally aligned address in it as the start of 100 little-endian unsigned 64-bit exclusive bucket ends. It accepts a candidate only when the ends:

- start with the 64 single-bin buckets, ends 1 to 64;
- increase strictly;
- all lie between 1 and 321 (the one-sided 640-point spectrum); and
- end at 321.

Each slice must hold exactly one accepted candidate, and all slices the same 800 bytes. No table, two tables, a malformed component, a missing component or slices that disagree fail the collection, which then leaves the whole tuning out (an error in the log). There is no fallback table. The collector is the same on every Mac, whatever its protection unit, so every bundle it writes has the lattice.

The table is stored unchanged as `lsm2-mask-lattice.bin`. The firmware rebuild and the Linux reader check it again with the same rule. Implementations: `asahi_firmware/lsm2_lattice.py` (Python; `python3 -m asahi_firmware.lsm2_lattice [component]` reports where it found the table and its SHA-256, never the values) and `NativeLSM2Lattice` (Swift).

## Short lsm2 presets

The installer no longer reads lsm2 parameters on macOS: it never hosts the owner's lsm2 AudioUnit and never writes `lsm2-param-fill.bin` or an `lsm2_param_fill` manifest record. A short lsm2 preset (one that lacks any of the 1,021 base IDs) is completed on Linux at update time by speakerguardd's speaker upgrader, from the same pinned restore image the bundle's files come from. Until then the short presets keep their mandatory mute on Linux.

The standalone Python collector (`asahi_firmware/lsm2_fill.py`, used by `asahi_firmware/audio_tuning.py` only when it runs on macOS) still has its legacy readback; the native installer does not use it. A bundle that already carries a fill from an earlier collection is still verified and carried by the firmware rebuild (`asahi_firmware.update`); the installer itself never reads it back.

## Outputs

The files go into the vendor firmware package (`vendorfw/firmware.tar`, `vendorfw/firmware.cpio` and its `manifest.txt` with SHA-256 per file), under `apple/audio-tuning/`. They also go into the raw fallback archive (`asahi/all_firmware.tar.gz`), under `audio-tuning/`:

```
apple/audio-tuning/
  manifest.json
  speaker-thiele-small.bin        (only when the Mac has one)
  AID<n>/ADM/config.plist
  AID<n>/DSP/Graphs/builtin_speaker_out.dspg
  AID<n>/DSP/Strips/builtin_speaker_out_general.austrip
  AID<n>/DSP/Strips/aid<n>-aufx-spp3-appl.plist
  AID<n>/...                       (every file of the folder, unchanged)
  DeviceDSPDatabase.plist          (this Mac's entry only)
  Config/AID<n>.plist
  Common/...                       (only files the speaker modes reference)
  DRC/loudness-manager.plist       (only when it lists AID<n>)
  lsm2-mask-lattice.bin            (the lsm2 masker lattice, 800 bytes)
```

On Linux the package is unpacked under `/lib/firmware/vendor/`, so the bundle is `/lib/firmware/vendor/apple/audio-tuning/`. The ESP copy in `vendorfw/firmware.tar` is the source of truth when that tree is absent. A firmware rebuild from the fallback archive (`asahi_firmware.update`) re-verifies every file against `manifest.json` before it repackages them; a changed file leaves the tuning out.

### `manifest.json`, schema 2

```json
{
  "schema": 2,
  "kind": "aurora-audio-tuning",
  "source_file_count": 34,
  "complete": true,
  "acoustic_id": 35,
  "aid": "AID35",
  "macos_build": "25G83",
  "speaker_thiele_small": {"path": "speaker-thiele-small.bin", "bytes": 138, "sha256": "…"},
  "device_dsp_database": "DeviceDSPDatabase.plist",
  "device_dsp_database_source": "AID35/DSP/DSPDatabase.plist",
  "config": "Config/AID35.plist",
  "shared_files": [{"path": "Common/Strips/example.austrip", "bytes": 512, "sha256": "…"}],
  "loudness_manager": null,
  "speaker_id": 3,
  "board": "j616s",
  "unit_id": "…",
  "lsm2_mask_lattice": {"path": "lsm2-mask-lattice.bin", "bytes": 800, "sha256": "…",
                        "version": 1, "format": "u64le-exclusive-ends", "entries": 100},
  "files": [{"path": "AID35/ADM/config.plist", "bytes": 1234, "sha256": "…"}],
  "based_on": "aurora-audio-dsp by saku (MIT)"
}
```

- `source_file_count` is the number of entries of the source `AID<n>` folder that were collected (regular files and links to them, sidecars excluded). It equals the number of `files` records whose path starts with `AID<n>/`.
- `complete` is `true`. Only a complete set is ever written: every entry of the folder and both selection files.
- `speaker_thiele_small` is `null` on Macs without calibration.
- `device_dsp_database` is `DeviceDSPDatabase.plist` and `config` is `Config/AID<n>.plist`. Both files are also listed in `files`.
- `device_dsp_database_source` says where the entry was read: `DeviceDSPDatabase.plist` (the shared database, up to macOS 26) or `AID<n>/DSP/DSPDatabase.plist` (macOS 27, which is then also listed in `files`). Missing or `null` means the shared database.
- `shared_files` lists, with size and SHA-256, the files under `Common/` that the speaker modes reference. It is empty on every Mac seen so far. `loudness_manager` is the record of `DRC/loudness-manager.plist` when that file lists this AID, else `null`. Both are kept out of `files` on purpose, so a schema 2 reader that does not know them still accepts the bundle (as it accepts `speaker_thiele_small`).
- These three keys are optional and do not change the schema version. A bundle written before them verifies as before. Readers that know them must refuse the bundle when `device_dsp_database_source` is any other value, when a `shared_files` path is not under `Common/`, repeats or collides with `files`, when `loudness_manager` names another path or does not list this AID, or when the speaker modes in `DeviceDSPDatabase.plist` reference a file that is not in the bundle or `shared_files` differs from their `Common/` references.
- `speaker_id` is the speaker ID (`spid`) as an integer from 0 to 4294967295, kept exactly as macOS reports it (65535 means an invalid strap). It is omitted or `null` when unknown. Readers accept it missing, `null`, or such an integer, and refuse the bundle for any other value (boolean, fraction, negative, string). It does not change the schema version.
- `lsm2_mask_lattice` is the record of the lsm2 masker lattice: path `lsm2-mask-lattice.bin`, 800 bytes, `version` 1, `format` `u64le-exclusive-ends` (100 little-endian unsigned 64-bit exclusive bucket ends), `entries` 100. It is kept out of `files`. Every bundle the collector writes has it; it is optional for readers, so bundles collected before it still verify (the firmware rebuild logs a warning, and lsm2 then gives no masking credit). Readers that know it must refuse the bundle when the record has any other path, size, version, format or entry count, and must refuse the table when it fails the rule above.
- `board` and `unit_id` name the Mac the bundle was collected on ([The unit](#the-unit)). Both are optional and do not change the schema version. They are omitted or `null` when unknown. Readers that know them must refuse the bundle when `board` is not 1 to 8 lowercase letters and digits, or `unit_id` is not 64 lowercase hex digits.
- `macos_build` is the build of the pinned restore image the folder was read from (26B123 or 26B8125), not the macOS the Mac runs. A pin change can change the tuning; re-running the firmware step collects the new set.
- Paths are relative to the manifest's directory. Readers must reject absolute paths, `.` or `..` components, and any file whose size or SHA-256 differs from the manifest.
- Readers must also refuse the bundle unless: `schema` is 2; `complete` is `true`; `aid` is `"AID"` followed by `acoustic_id`; `device_dsp_database` and `config` hold the names above and both are listed in `files`; every `files` path is under `AID<n>/` or is one of those two names, with no duplicates; `source_file_count` equals the number of `AID<n>/` records; each file is a regular file reached without links; and the file and byte bounds above hold. Schema 1 bundles cannot show completeness and are refused.

The bundle is a superset of the one saku's collector writes (`audio-tuning-AID<n>/` with `AID<n>/`, `speaker-thiele-small.bin` and `metadata.json`), and the Linux reader accepts both layouts.

## Implementations

- Native installer (Swift): `NativeAudioTuningInputs`, called from `NativeVendorFirmware` as the `vendor_audio_tuning` phase. For the same Mac it writes the same bundle as the Python collector run without its macOS lsm2 readback, byte for byte: the same files, the same reduced `DeviceDSPDatabase.plist` (encoded as Python's `plistlib` encodes XML, by `NativePythonEncoding`), and the same `manifest.json` (Python's `json.dumps(indent=2, sort_keys=True)`, with `null` for unknown values). Both test suites check this on one synthetic system volume, `tests/fixtures/audio-tuning-parity` (`tests/audio_tuning_parity.py`, `NativeAudioTuningParityTests`): the Swift test compares against the expected digests and, where `python3` is installed, against the Python collector's output file by file. Native bundles written before this change differ only in encoding (an XML database written by Foundation, `loudness_manager`, `speaker_id`, `board` and `unit_id` omitted instead of null, and no fill); readers accept both.
- The native installer reads only the files the recipe pins, each verified by size and SHA-256 after an authenticated AEA decode, from its private extraction directory (owned by the helper, not group or world writable, no links). The recipe generator resolves an in-folder link of the image to the file it names (followed through at most 8 links), as the collector admits such links.
- Standalone Python collector and firmware rebuild: `asahi_firmware/audio_tuning.py` (`AudioTuningFWCollection`), used by `asahi_firmware/update.py`.
- Linux reader and validator: `aurora-speaker-tuning` in aurora-silicon/speakerguardd (v2 branch). It loads the bundle from `/lib/firmware/vendor/apple/audio-tuning/`, from the ESP's `vendorfw/firmware.tar`, or from saku's collector bundle. It verifies the manifest, parses binary and XML property lists, and exposes the protection parameter sets and the speaker graph and strip definitions.

## Existing installs

A system installed before the installer collected speaker tuning gets it without reinstalling from speakerguardd's `aurora-speaker-upgrade`, run on the installed Linux system. It takes the tuning only from the same pinned macOS 27.2 restore images (speakerguardd `share/restore-images.json`: 26B123, then 26B8125), the per-unit values from the Mac's device tree, and rebuilds the vendor firmware on the ESP.

## Privacy

From the Mac, the installer reads only `acoustic-id` and `speaker-thiele-small` from the device tree's audio node, `target-type` and `serial-number` from its root, and the speaker's `speakerID` (`NativeMachineUnitInputs`); the tuning itself comes from the restore image. The serial number is reduced to the unit ID at once: it is never written, logged or stored, in the bundle or anywhere else. The calibration record is factory measurement data (driver resistance and calibration temperature per speaker). It stays on the user's machine, like the other factory calibration the installer already stores.

## Attribution

The approach, the device-tree properties used, the folder layout and the bundle format come from aurora-audio-dsp by saku, released under the MIT license:

```
MIT License

Copyright (c) 2026 saku

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
