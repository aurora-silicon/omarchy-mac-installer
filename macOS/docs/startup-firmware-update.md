# Startup firmware: pinned builds and slots

The startup firmware is the stub macOS that iBoot starts for Linux. Its Preboot volume holds the firmware iBoot loads for the coprocessors (GPU, DCP, AOP, ANE, AVE, ISP, PMP, SIO, SEP), so it changes only with a new stub. Until now the installer chose a stub once, at installation, and "Update Boot Loader" replaced only Stage 1. This document covers two additions: pinned firmware entries in the sealed policy, and slots, which move an existing installation to newer startup firmware without erasing Linux.

## Pinned entries

macOS 27.2 (26B123) and 27.2.1 (26B131) report the same iBoot version, `mBoot-20457.41.3`, but their DCP and SEP firmware differ. A version string can't tell them apart, so a policy entry may carry a `pin`:

| Field | Meaning |
| --- | --- |
| `build` | `BuildNumber` of the build identity the stub is made from; the source file name must end in `_<build>_Restore.ipsw`. |
| `sourceBytes` | The image's whole size as Apple's server reports it. Checked before any member is read. |
| `manifestSHA256` | SHA-256 of the image's `BuildManifest.plist`. Checked when the stub plan reads it, with the build number of the selected identity. |

`NativeFirmwareSelection` carries the pin to `NativeStubFilePlan`, which refuses a mismatch as `pinnedSourceMismatch` before any disk change ("Apple's server returned a different macOS restore image than build 26B123. Nothing on the disk changed."). Entries without a pin behave as before.

Fresh installs on the 59 models listed for the universal 27.2 restore image use `UniversalMac_27.2_26B123_Restore.ipsw` (25,595,669,503 bytes). The host needs macOS 27.2, boot firmware `mBoot-20457.41.3` and Recovery `26.2.123.0.0,0` or newer. Older hosts get an update prompt. On an up-to-date Mac the installer identifies a shortfall in boot firmware or Recovery.

The device minimum still applies to all fresh installs. Where earlier builds remain usable, `requiredDefaultBuild` selects the pin when the release offers it. This leaves older release metadata, explicit expert overrides and the existing installation path under their own checks. For example, a release restricted to 26.6.2 can still offer J613 build 25G83.

J804 and J833ct use 26B7124. K114c, K114s, K116c and K116s use 26B8125. J700 uses 26B123 for both its default stub and its sealed camera and radio recipe. The earlier Neo upgrade to 27.2 establishes the stub boot result. The updated peripheral set still needs a fresh device test.

### Which boards

`scripts/firmware-qualification.json` separates hardware-qualified `boards` from `experimental_boards`. A qualified board records the kernel release, distributions and hardware result. An experimental board records its kernel device tree and matching restore-image identity, remains explicitly not hardware-qualified, and must have an installer caution with recovery guidance. The entry's `models` is exactly the union of these two lists; a null list is refused. Both paths retain the same source-size, manifest and build checks.

The qualification file records the individual board IDs and supporting evidence. A kernel device tree and a matching restore identity establish which image to request. They leave actual installation, boot and peripheral support to hardware validation. A report of the host OS version alone cannot establish those results.

### Checks

- `NativeStartupFirmwareTests` covers the sealed entry, selection for a listed and an unlisted board, the macOS floor, a renamed source, and the 26B131 size, manifest and build refusals.
- `AURORA_LIVE_FIRMWARE_PIN=1 swift test --filter testOptInLivePinnedImagePlansEveryLabBoard` reads Apple's image (size, directory, manifest; about 35 MB) and plans the stub for the M1 Pro, M2, M3 Pro (J516s), M4 Pro, M4 Max (J616c) and MacBook Neo identities with the pin in force. It writes nothing.

## Slots

A slot is a second startup container, made from the pinned image, beside the installation's own. Its Recovery inputs name the installation's EFI partition and the Stage 1 it already enrolled, so both containers start the same Stage 2, kernel and root file system. The old container stays bootable until the owner removes it, which gives a way back while kernel support for the new firmware settles.

A slot is also the only way to move M1, M2 and M3 installations: their stub containers are 2.5 GB, a 26.0 or later stub needs 6 GB (`stubBytes`), and the EFI partition follows the container, so it can't grow in place.

### Plan (`NativeStartupFirmwareSlot`)

`decide(installation:slots:target:space:)` is the pure part, tested without disks:

- The target must be pinned. The current build comes from `asahi/stub_info.json` on the EFI partition (`manifest_info.build_number`, `system_version.ProductVersion`), which every installer since the native stub stage writes. Without it the installation is refused rather than guessed at.
- Same build: nothing to do. Older target: refused. A slot with the target build already: reported, nothing created. A slot with another build: refused until it is removed.
- Placement: the free extent right after the installation, then the smallest free extent that fits, then a macOS resize of exactly the slot's size. Extents are used from their 1 MiB-aligned start.
- Steps, in order: shrink macOS (if needed), create the container, restore the stub from the pinned image, stage Recovery inputs naming the installation's EFI partition, write the slot's vendor firmware, then the owner's enrollment in the slot's Recovery.

### Vendor firmware

The vendor firmware on the EFI partition (`vendorfw/`, `asahi/all_firmware.tar.gz`) is built from the stub's files plus this Mac's own calibration. A slot doesn't replace it. Its set goes to `aurora/firmware/<build>/` on the same partition, and `aurora/firmware/slots.json` maps the firmware version the device tree reports (`chosen/asahi,os-fw-version`, for example `27.2.0`) to that build. An initramfs that knows the index loads the matching set; one that doesn't keeps loading the top-level set, as today. When the old container is removed, the slot's set becomes the top-level set.

### What the owner does

The same as after a fresh install: shut down, hold the power button until the startup options appear, choose the slot's volume ("Aurora Fedora Remix 27.2"), and let its Recovery enroll Stage 1 with the owner's password (`bputil` and `kmutil configure-boot`, as the installation's own Recovery does). The Mac then starts the slot. To go back, choose the old volume in the startup options, or run `aurora-bless` from Linux.

### Not built yet

The planner, the pin and the selection rules are in place; the executor isn't wired. Before a slot can be made from the app:

1. A helper operation `startupFirmwareSlot` that reuses the fresh-install APFS, stub-file and staging-space stages against a container-only plan, with its own journal and transcript like `NativeStage1UpdateCoordinator`.
2. Recovery inputs for the slot copied from the installation's (`install-config.json` with the slot's system, group and Preboot UUIDs and the same `espUUID`; the enrolled `AuraPayloads`).
3. Slot vendor firmware: run the vendor stage against the slot's stub into `aurora/firmware/<build>/` and update `slots.json`.
4. Recognition and removal: a slot is an Aurora stub container whose Recovery names a recognized installation's EFI partition. Erase Linux and Reset must remove it with the installation; removing the old container alone must keep the EFI partition (the erase rule already keeps an EFI partition a kept startup container names) and promote the slot's vendor firmware.
5. Distribution initramfs: load `aurora/firmware/<build>/` when `slots.json` names the booted firmware version.
6. App: an "Update startup firmware" action beside "Update Boot Loader", shown only when the selection for this Mac is a pinned build newer than the installation's.

## From Linux: upgrades and Asahi converts

This section describes the proposed Linux slot workflow for existing installations and Asahi conversions. The partition step and end-to-end validation are still pending. **Keep the current installation unchanged if the layout or boot object has not been qualified.** Meeting the system firmware minimum alone does not qualify a migration.

An [in-place upgrade](../../tools/upgrade/README.md) has separate requirements. It preserves the existing boot object and checks its alignment for a 27.2 target. Neither the installer app name nor the presence of aura on the EFI partition establishes that the existing stub can be upgraded in place.

### 1. System firmware first

A stub can't be newer than the Mac's system firmware. `aurora-stub sysfw status` reads it; below 27.2, `aurora-stub sysfw plan --route <route>` prints the steps:

| Route | For | What the owner does |
| --- | --- | --- |
| `macos-update` | a Mac that still has macOS | Start macOS from the startup options, install macOS 27 in Software Update. The update leaves macOS as the startup disk; put back the old one afterwards (Option, "Always Use"). |
| `installer-usb` | a Mac with no macOS left | Start "Install macOS" from a USB disk built on any Linux machine, and take the firmware-only update it offers. Not yet proven on hardware. |
| `recovery-install` | fallback | Apple's installer from Recovery onto a throwaway volume. |
| `dfu-update` | lab Macs | A non-erase DFU update from a second Linux machine. |

Picking a 27.2 stub on older system firmware doesn't offer the update: on a T8140 Mac with 26.6.2 system firmware it stalled at the Apple logo twice, so `stub-finish` is refused.

### 2. Room for the slot

The slot is an 8 GB APFS partition. In the usual Asahi and Aurora layout the root partition is the last one before the RecoveryOSContainer, so the space comes from the root: btrfs shrinks while mounted, the root partition ends earlier, the new partition fills the gap up to the RecoveryOSContainer, and btrfs grows back to fill its partition. macOS, the old stub, the EFI partition and /boot don't move. These layouts are refused before anything is written:

- an ext4 root (it can't shrink while mounted),
- several Linux installs and no `chosen/asahi,efi-system-partition` to say which one is running,
- a chosen EFI partition that belongs to a different install than the mounted root,
- a root that isn't followed by the RecoveryOSContainer,
- a root too full to give up 8 GB,
- an Aurora stub container that already exists (assess in-place eligibility separately).

This has been rehearsed on a 4096-byte-sector loop disk with the Asahi layout: the untouched partitions were byte-identical afterwards and the root's data unchanged. The rehearsal script uses `sfdisk`; the shipped tool will use `aurora-whole-disk`'s partition table code instead, which keeps Apple's GPT attribute bits.

### 3. The stub, then one Recovery visit

The commands shown below print plans without committing changes. They omit installation-specific inputs. In particular, `aurora-stub create` does not automatically fetch the boot object from the old stub. When given an explicit `--object`, it [prepares the supplied object](https://github.com/aurora-silicon/apfs/blob/e457ef99f4016848b70f93626348f30e71e21b89/crates/aurora-stub/src/create.rs#L226-L281). Only the [raw format gets padded to 16 KiB pages](https://github.com/aurora-silicon/apfs/blob/e457ef99f4016848b70f93626348f30e71e21b89/crates/aurora-stub/src/m1n1.rs#L70-L106). An existing unaligned object or a mismatch between the object format and the installation script needs review before proceeding.

1. `aurora-stub create --device <new partition> --ipsw <27.2 restore image URL> --isc <iSCPreboot partition> --data encrypted` plans a 27.2 stub with System, Preboot, Recovery and an encrypted Data volume. The plan depends on the supplied owner source, boot object and installation files. Stub creation has been tested on an M2 MacBook Air (J413), an M1 Pro MacBook Pro (J316s) and a T8140 Mac.
2. `aurora-stub policy --device <new partition> --isc <iSCPreboot partition>` plans the slot's paired-recovery policy (`--phase plan`, the default); with `--phase commit --commit` it writes it through the Secure Enclave. The commit can't be undone from Linux.
3. One Recovery visit for the owner's password: `bputil` and `kmutil configure-boot`, as after a fresh install. Startup Options' "Options" opens the default volume's Recovery. On a J616s, picking a Linux-made slot that wasn't the default opened the default group's Recovery, which reported the slot as Not Paired. So the slot becomes the temporary default for this visit only, with the old stub kept bootable, and the previous default is put back right after the enrolment, whether it succeeded or failed.
4. Start Linux once through the slot as a one-shot (the default is still the old stub, so a failed start falls back to it). Only after that boot works does the owner make the slot the default. The old stub, Asahi or Aurora, stays as the way back until the owner removes it.

For an Asahi convert, Stage 2 and the root stay where they are: the slot's Stage 1 finds the EFI partition by its UUID.

### Not built yet (Linux side)

The partition step as a shipped command (above), the temporary-default step of the Recovery visit, and an end-to-end hardware row for each case: 13.5 to 27.2, 14.8 to 27.2, a Mac below the firmware floor (the T8140 Mac, via `macos-update`), and an Asahi convert.
