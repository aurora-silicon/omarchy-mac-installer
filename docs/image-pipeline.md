# Image and catalog pipeline (switched off)

The app installs the Omarchy images and catalogs that Aurora Silicon publishes. This repository's own pipeline builds the same kind of image, tests it, uploads it and signs its catalog. It is still here, but nothing in it starts by itself or by hand while it is switched off.

## Switch the pipeline back on

```sh
gh variable set OMARCHY_IMAGE_PIPELINE --body on --repo omacom/omarchy-mac-installer
```

`gh variable delete OMARCHY_IMAGE_PIPELINE` switches it off again. Every workflow that can start a run checks that variable. The image source checks run on every pull request either way.

While it is off, no new image or catalog is published from here. People who still use Omarchy Installer 2.4.2 keep the catalogs already on `mac.omarchy.org`, but get no newer ones.

The pipeline publishes schema 4 catalogs, for 2.4.2. Switching it on doesn't change what this app installs.

## Switch the app to Omacom's images

```sh
macOS/scripts/use-image-source omacom
```

The choice is `INSTALLER_IMAGE_SOURCE` in `macOS/Packaging/identity.conf`. The command changes it together with the trust root, catalog addresses and pinned profile, which it reads from `macOS/Release/sources/`. Commit the result and build. `use-image-source aurora` goes back.

It refuses until Omacom publishes catalogs this app can read:

- Schema 5 catalogs that select the built-in `native-v1` engine, for an image with an `alarm-btrfs-v1` layout. [Release inputs](../macOS/Release/README.md) has the contract.
- One signed catalog per channel at `<public base>/<stream path>/Profiles/omarchy-hyprland/channels/<stable|rc|testing|edge-alpha>/catalog.signed.json`. A channel with nothing to offer gets a signed empty catalog.
- The same profile committed to a repository under `site/installer/Profiles/omarchy-hyprland/`, for the build to verify and pin.

Then set the commit, and the address if it differs, in `macOS/Release/sources/omacom/source.conf`. The address there now (`mac.omarchy.org/v2`) is a placeholder.

## What is where

| Part | Path |
| --- | --- |
| Workflows | `.github/workflows/mac-*.yml` except `mac-app-release.yml`, `edge-dispatch.yml`, `release-dispatch.yml`, `recovery-app.yml`, `recovery-image.yml` |
| Pins | `.github/mac-release-pipeline.json`, `Engine/source-lock.json` |
| Image builder | `image-builder/` |
| Engine that its catalogs name | `Engine/` |
| Recovery app inside its images | `Recovery/`, built with the root `Package.swift` |
| Catalog, upload and mirror tools | `scripts/` |
| Its identity and trust root | `Packaging/identity.conf`, `Release/` |

The app itself is in `macOS/` and shares none of these files. The 2.4.2 app's source is in the Git history before this change.

[Mac release pipeline](mac-release-pipeline.md) describes how the workflows fit together. It and the other pipeline documents still describe the pipeline as it runs when switched on.
