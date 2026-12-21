# Writing a bootable macOS installer USB disk from Linux

**Status:** verified with a synthetic 1 GiB loop-device test (`sudo make media-test`) and a physical 32 GB USB stick written from Linux and booted on a MacBook Neo (J700AP) through Startup Options into recoveryOS and `InstallAssistant`.

## What it does

`aurora-restore media` builds a bootable macOS installer USB disk on Linux from Apple's `InstallAssistant.pkg`, using the same partition layout and volume structure that Apple's `createinstallmedia` creates on a Mac.

Started from Startup Options, the disk boots into recoveryOS and launches Apple's full macOS installer (`InstallAssistant`). It does **not** provide a firmware-only update option: installing macOS from this disk requires space on the target disk.

## What you need

- A USB disk of 32 GB or more whose contents you can lose. It is erased.
- About 18 GB of download (Apple's installer package for the version you pick; nothing else is fetched from anywhere).
- On the Linux computer that writes the disk (the Mac itself or any other): `mkfs.hfsplus` (package `hfsplus-tools` on Fedora, `hfsprogs` on Arch, Debian and Ubuntu), `mkfs.vfat` (dosfstools), a kernel with HFS+ support.

## Steps

1. Check what it would do, without a disk:

   ```sh
   aurora-restore media 27.2.1
   ```

   On the Mac itself it reads the Mac's board from the device tree. On another computer, name the Mac: `--for J700AP` (from `apple,j700` in the Mac's `/proc/device-tree/compatible`). It looks the version up in Apple's Software Update catalog, checks the installer's BuildManifest lists the Mac, and prints the size it needs.

2. Plug the USB disk in, find its name (`lsblk -o NAME,SIZE,TRAN,MODEL`), and write it:

   ```sh
   sudo aurora-restore media 27.2.1 --device /dev/sda
   ```

   It shows the disk and what is on it, and asks you to type `erase sda`. It refuses anything that is not a USB whole disk, a disk this system runs from, a disk with a mounted or in-use partition, and a disk that is too small. It then writes the partition table and the volume, downloads the installer into it (checked against the SHA-1 in Apple's package, whose own table of contents is checked too), and reads the big file back to check the disk. Plan on 20 to 60 minutes, mostly the download and the USB write.

   Already have `InstallAssistant.pkg`? `--pkg <file>` uses it instead of downloading, if its table of contents is the same as the one on Apple's server.

3. On the Mac: plug the disk in and shut down. Press and hold the power button until Startup Options appear. Select the installer disk ("Install macOS ...") and continue.

4. The Mac boots into recoveryOS and launches the macOS installer (`InstallAssistant`), where you can install macOS onto an available APFS volume or exit to Recovery utilities.

5. To boot back into Aurora afterwards, open Startup Options, select your Aurora system, hold the Option key and choose "Always Use" so it stays the default.

## What it writes

GPT with an EFI system partition (FAT32, 200 MiB) and one HFS+ volume named after the installer app, the layout `createinstallmedia` uses. On the volume: the installer app from the package's Payload with `Contents/SharedSupport/SharedSupport.dmg`, `/.IAPhysicalMedia` (app name, version, build), the update's `SystemVersion.plist` and `PlatformSupport.plist` in `/System/Library/CoreServices` and with its `BuildManifest.plist` in `/restore`, the volume icon, `.metadata_never_index`, and `/System/Library/CoreServices` blessed in the volume header. Apple's files are written to your disk only; they are not stored or redistributed by Aurora.

## Other firmware update routes

Because the installer USB disk launches a full macOS installation rather than a firmware-only update:

- If the Mac still has macOS installed, macOS Software Update raises the system firmware along with the macOS update.
- With a second computer and a USB-C cable, a DFU revive (`aurora-restore dfu-help`) updates system firmware and recoveryOS without erasing the disk.
