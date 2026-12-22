# Omarchy Mac Installer

A native macOS app that installs [Omarchy](https://github.com/omacom/omarchy) on an Apple silicon Mac, next to macOS. The app is named **Omarchy Installer** and uses the `org.omarchy.installer` identifiers (`macOS/Packaging/identity.conf`).

The app and its privileged helper use a built-in Swift engine for disk planning, partitioning, image writing, firmware extraction and Recovery setup. There is no Python runtime in the app and no engine download.

| Welcome | Installing | Done |
| :---: | :---: | :---: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/omarchy-welcome-dark.png"><img alt="Omarchy Installer welcome screen" src="docs/images/omarchy-welcome-light.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/omarchy-install-dark.png"><img alt="Omarchy Installer progress screen" src="docs/images/omarchy-install-light.png" width="260"></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/omarchy-done-dark.png"><img alt="Omarchy Installer finish screen" src="docs/images/omarchy-done-light.png" width="260"></picture> |

## Before you install

- **Back up macOS first.** The installer shrinks the macOS container and adds partitions.
- You need macOS 15 or later, an administrator account and its password, power, and a network connection.
- The last stage runs in macOS Recovery: shut down, hold the power button until the startup options appear, choose Omarchy and sign in with your macOS account.
- Encryption is on by default. Press Command-E to turn it off, or on again.

The signed catalog decides which Macs a channel offers. Most models carry a caution because they have not had a qualified install yet; [`supported-models.json`](macOS/scripts/supported-models.json) has the list and the reason for each.

## Install statistics

**Share anonymous install statistics** on the Ready to install page is off unless you turn it on. **Show what will be sent** shows the report first. If you share, the app sends one report when the installation finishes or fails: installer version, channel and release, distribution, desktop, encryption, how the space was made, Mac model and chip, macOS version, Linux space rounded to 10 GB, times rounded to 10 seconds, and the step that stopped if it failed. It never sends serial numbers, names, error messages or logs.

The choice applies to that installation only. It goes to Linux in `install.conf` (`stats=1` or `stats=0`), which then sends its [first-boot report](https://github.com/aurora-silicon/aurora-platform#first-boot-report), plus a short one for each setup step that fails, or sends nothing, without asking again. A Reset leaves it out, because an interrupted Reset resumes only with an identical `install.conf`; Linux asks instead.

The [collector](https://github.com/aurora-silicon/telemetry/blob/main/PRIVACY.md) adds each report to its totals and discards it. The totals are public at [aurorasilicon.org/stats](https://aurorasilicon.org/stats/).

## Build

You need an Apple silicon Mac with macOS 15 or later and Swift 6.2 or later. This builds a preview that runs a simulation: it changes no disk and registers no helper.

```sh
cd macOS
bash Packaging/build-aurora-preview.sh /absolute/output
open "/absolute/output/Omarchy Installer.app" --args --simulate
```

`AURORA_FLAVOUR` chooses the front end at compile time. Omarchy is the default here; `AURORA_FLAVOUR=aurora` builds the Aurora Installer from the same source. See [making a flavour](macOS/docs/making-a-flavour.md).

[Release builds](macOS/docs/mac-app-release.md) covers the DMG, signing and notarization. [macOS development](macOS/README.md) covers the tests and the source layout.

## Images

The app installs the Omarchy images Aurora Silicon publishes. This repository's own image and catalog pipeline is still here, switched off. [Image and catalog pipeline](docs/image-pipeline.md) says how to switch it back on, and how to point the app at Omacom's images with one setting.

## Credits

This app is built from [Aurora Installer](https://github.com/aurora-silicon/aurora-installer), which itself grew out of the Omarchy macOS installer and work from the Asahi Linux contributors. Attribution and import history are in [provenance](macOS/docs/extraction.md) and the [firmware library notes](macOS/Sources/AuroraFirmware/PROVENANCE.md).

Licensed under [MIT](LICENSE); third-party notices remain with their sources.
