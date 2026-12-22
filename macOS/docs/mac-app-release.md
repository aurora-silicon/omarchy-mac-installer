# Mac app release

`.github/workflows/mac-app-release.yml` builds Omarchy Installer on a hosted ARM Mac and puts it in a DMG.

| Trigger | Signing | Result |
| --- | --- | --- |
| Dispatch, default inputs | ad hoc | `omarchy-installer-adhoc-test-dmg` artifact, kept 14 days; nothing is published |
| Dispatch with `signing=developer-id`, on `main` or a `v*` tag | Developer ID, notarized | Dry run: the DMG stays in the sign job and only its checksum is recorded |
| Push of a `v<version>` tag whose commit is on `main` | Developer ID, notarized | Draft GitHub pre-release with the DMG, its checksum and a provenance attestation |

`macOS/Packaging/release/plan` decides which of these a run is and refuses other combinations.

## Ad hoc builds

An ad hoc DMG is for looking at the app. Its file name ends in `-adhoc-test`. Gatekeeper refuses it, and the app can't start its privileged helper, so it can't install anything.

## Signing

The sign job runs in the `macos-release` environment, which should require a reviewer. It needs these secrets:

- `DEVELOPER_ID_P12_BASE64` and `DEVELOPER_ID_P12_PASSWORD`: the Developer ID Application certificate and its key.
- `NOTARY_API_KEY_P8_BASE64`, `NOTARY_API_KEY_ID` and `NOTARY_API_ISSUER_ID`: an App Store Connect API key for notarization.

The certificate must belong to the team in `macOS/Packaging/identity.conf`; the build stops if it doesn't. To sign with another team, change `identity.conf` and run `macOS/scripts/make-release-descriptor`.

The certificate goes into a temporary keychain that is deleted when the job ends. The sign job also compiles the app, so the certificate is present on the machine during the build.

## Catalogs in the app

`macOS/scripts/use-image-source` chooses whose images the app installs ([image source](../../docs/image-pipeline.md#switch-the-app-to-omacoms-images)). Today that is Aurora's.

`macOS/Release/profiles-revision` pins an [aurora-distributions](https://github.com/aurora-silicon/aurora-distributions) commit. The build takes the `omarchy-hyprland` profile from it and checks the catalog signatures against `macOS/Release/trust-root.ed25519.pub`. The app fetches the current signed catalog at install time, and the pinned commit sets the oldest catalog it accepts.

## Build locally

Run from `macOS/` on an Apple silicon Mac with OpenSSL 3 on `PATH`:

```sh
bash Packaging/release/build-dmg \
  --profiles /path/to/aurora-distributions/site/installer/Profiles \
  --version 2.5.0 --build-number "$(date -u +%y%m%d%H%M)" --output /absolute/new/directory
```

Without a signing identity in the environment this makes the ad hoc DMG.
