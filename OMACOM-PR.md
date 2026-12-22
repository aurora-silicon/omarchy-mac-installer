# Replace the installer app with a Swift one

> Draft notes for a future pull request to `omacom/omarchy-mac-installer`. Nothing has been proposed yet. Delete this file before opening one.

This branch replaces the app and its engine in this repository with the Aurora Installer source, built with its Omarchy front end. The product is still **Omarchy Installer**, `org.omarchy.installer`, signed by the same team, and it installs only Omarchy.

The branch is up to date with `main` at `04749cfe` and carries [aurora-installer 0.2.0 Beta 3](https://github.com/aurora-silicon/aurora-installer/releases/tag/v0.2.0-beta.3) (`76027306`). This repository's history stays underneath, and `LICENSE` keeps both MIT copyright lines.

## Decide first

1. **When do you switch to your own images?** The app installs the Omarchy image that Aurora publishes from [omarchy-aurora](https://github.com/aurora-silicon/omarchy-aurora), from catalogs signed with Aurora's key. That is meant to last only until your images match ours. Then `macOS/scripts/use-image-source omacom` switches the app over. It refuses until you publish schema 5 catalogs; yours are schema 4 today. [What the app needs](docs/image-pipeline.md#switch-the-app-to-omacoms-images).
2. **When does your image pipeline run again?** It is still here, at the same paths, but switched off. To switch it back on: `gh variable set OMARCHY_IMAGE_PIPELINE --body on`. While it is off, people on 2.4.2 get no new images. If you merge this before your 2.4.2 users have moved, switch it on straight away.
3. **Which channel is the default?** Aurora has no Stable or Edge catalog for Omarchy today, only Beta and Nightly. The app opens on Beta. Release 2.4.2 opens on Stable.
4. **Which Macs?** Aurora's catalog lists 65 models and offers 64: the MacBook Neo is held back. 54 of the 65 carry a caution because they lack a qualified install. Your Stable catalog offers 35.
5. **Do you want install statistics?** New in Beta 3: a switch on the Ready to install page, off by default, sends one anonymous report to Aurora Silicon's collector. The text names Aurora Silicon. Keep it, point it at your own collector, or remove it.

## What changes

| | 2.4.2 | This branch |
| --- | --- | --- |
| Engine | Python, downloaded as an archive | Swift, compiled into the app and helper |
| Catalogs | Schema 4, Omacom key, `mac.omarchy.org` | Schema 5, Aurora key, `aurorasilicon.org` |
| Source layout | Repository root | `macOS/`; your image pipeline stays at the root |
| Channels | Stable, RC, Edge | Stable, Beta, Nightly, Edge |
| Encryption | Chosen for first boot | On by default; Command-E turns it off or on |

What the app does:

- It has one target, Omarchy, and no distribution picker.
- The welcome screen, progress trace, tips and finish screen follow the Omarchy ISO installer, with Omarchy's own translations in 40 languages.
- A split bar and presets set how much space Omarchy gets.
- The payload downloads while the disk is being prepared. Each part is checked as it arrives, and interrupted downloads resume.
- The macOS files needed for the boot volume start downloading when the app opens.
- The installer log records how long each stage took.
- A native Recovery app finishes the boot setup.
- After a restart in the middle of an installation, the app offers to start its helper again and continues from where it stopped.
- The release channel menu is on the first page and says when a channel has no build for this Mac.
- The startup disk is called "Omarchy", as in 2.4.2.

## Speed

We have not timed this against 2.4.2, so there is no speedup to claim over it.

We have timed the engine against its own earlier build, on one M4 Pro MacBook Pro installing Debian minimal, one cold run each. From launch to the point where the Mac is ready for Recovery, it went from 160.4 s to 106.5 s, 34% less. Most of that came from downloading while the disk was being prepared. The Omarchy image is much larger (about 8.4 GB to download), so expect different totals. The runs used existing free space and did not shrink macOS.

## Build it

On an Apple silicon Mac with Swift 6.2 or later:

```sh
cd macOS
bash Packaging/build-aurora-preview.sh /absolute/output
open "/absolute/output/Omarchy Installer.app" --args --simulate
```

`AURORA_FLAVOUR` picks the front end when the app is compiled. It defaults to `omarchy` here; `AURORA_FLAVOUR=aurora` builds the Aurora Installer.

For a DMG, run **Mac app release** from the Actions tab. The default inputs make an ad hoc test image with no secrets. That image opens for a look but can't install anything.

## Sign it

The workflow keeps your `v*` tag trigger, `macos-release` environment, draft pre-release and secret names:

- `DEVELOPER_ID_P12_BASE64`, `DEVELOPER_ID_P12_PASSWORD`
- `NOTARY_API_KEY_P8_BASE64`, `NOTARY_API_KEY_ID`, `NOTARY_API_ISSUER_ID`

The certificate must belong to team `T2C384FJBD`, which `identity.conf` already names. One thing is looser than your current workflow: the sign job also compiles the app, so the certificate is on the runner during the build. [Release builds](macOS/docs/mac-app-release.md) has the details.

## Tested

- [The ad hoc DMG builds](https://github.com/aurora-silicon/omarchy-mac-installer/actions/runs/51066090053) from `0371cc6b`, and the app in it opens on the Omarchy welcome screen. That was a virtual Mac on a hosted macOS 26 runner. Commits after it change only tests, CI and this file.
- [The portable checks and the source checks of your image pipeline pass](https://github.com/aurora-silicon/omarchy-mac-installer/actions/runs/51071107406). The pipeline itself has not been run from this branch.
- **Pending:** the Swift tests for this update are waiting for a macOS runner in the same run. The version before it, built on an older aurora-installer, [passed them](https://github.com/aurora-silicon/omarchy-mac-installer/actions/runs/50803385721).

## Not tested

- No install has been run with this build. The ad hoc image can't start its helper, so that needs a signed build and a spare Mac.
- Installing over, removing or resetting an Omarchy that 2.4.2 installed. Both name the startup disk "Omarchy", and unit tests cover recognizing it. Both apps use `org.omarchy.installer` and `/var/db/org.omarchy.installer`.
- Updating from 2.4.2, including replacing its privileged helper.
- Your recent fixes. The Recovery and removal fixes in 2.4.1 and 2.4.2 were not ported one by one, so check each against this code.

## Smaller questions

- **Name:** the app is "Omarchy Installer", but its window says "Omarchy Mac Installer". Which one?
- **Recovery:** the Recovery app is still called "Aurora Installer", because published images and existing installs look for that name. Renaming it needs matching images.
- **Credit:** every screen has a "Powered by Aurora" mark. Keep it?
- **Version:** 2.5.0 is a placeholder.
- **Downloads:** the Homebrew tap and omarchy.org need to point at the new DMG once there is one.
- **Upkeep:** should this repository import updates from aurora-installer, or go its own way after the merge?
