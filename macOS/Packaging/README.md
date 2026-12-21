# Apple installer packaging

`build-app.sh` assembles a signed macOS application bundle without installing it,
registering its privileged helper, submitting it for notarization, or changing a
disk. The result is safe to inspect before any separately authorized deployment
step.

## Identity and hosting

`identity.conf` is the one place that sets the app name, bundle, helper and package identifiers, the Apple Developer team and its Developer ID identities, the catalog trust root and its Keychain service, and the catalog and download hosts. `build-app.sh` writes them into `Info.plist` and the helper's launch-daemon property list, the Swift build compiles them in through `AuroraInstallerIdentityPlugin`, and the package, notarization and release scripts source the same file.

Moving to another identity or host is an edit to `identity.conf` followed by `scripts/make-release-descriptor` for a matching `Release/release.json`. `test/all` fails when the descriptor drifts from the configuration or when a configured value is repeated in code, scripts or tests.

## Bundle layout

The generated `Aurora Installer.app` contains:

- the SwiftUI application in `Contents/MacOS`;
- the separately signed auxiliary decoder in `Contents/Helpers`, under its own fixed identifier;
- the root helper in `Contents/Library/LaunchServices`, named by its label, with its Info.plist (carrying the build number it reports and the app it accepts) and, for builds with a real signing identity, its launchd job linked into `__TEXT` sections;
- the helper's declaration (`SMPrivilegedExecutables`, naming the requirement its copy must meet) in the app's Info.plist, for builds with a real signing identity; signed builds never bundle `Contents/Library/LaunchDaemons`, so macOS shows no "Background Items Added" notification;
- for ad-hoc local developer builds only, a launch-daemon property list in `Contents/Library/LaunchDaemons` that `build-developer-pkg.sh` derives its unsigned test daemon from (always installing its helper copy in `/Library/PrivilegedHelperTools`, never pointing into `/Applications`);
- the immutable release descriptor and Ed25519 trust root in
  `Contents/Resources/Release`;
- the native Recovery template in `Contents/Resources/RecoveryTemplate`.

Disk inspection, planning and every installation stage are compiled into the Swift app and its helper. The application contains no interpreter, script runtime, engine archive or OS payload; it retrieves the selected metadata and OS resources through its signed schema-5 catalog. Packaging and the release preflight refuse an app bundle that contains Python code or an engine archive.

The restore-image decoder (`RestoreImage/`) is a separate Swift executable in `Contents/Helpers`. Packaging verifies its unsigned build record, signs the nested executable before the enclosing app, and pins its requirement in the helper's launchd configuration. See [native prepared inputs](../docs/native-prepared-inputs.md) for admission and retained-job retry behavior.

The release preflight requires the app, privileged helper, decoder and Recovery template to have matching Developer ID teams, secure timestamps and hardened runtime enabled.

The helper and application use reciprocal code-signing requirements. The helper
also authenticates each XPC client before accepting a request. A release
descriptor whose helper identity does not match the compiled product is rejected.

## Build

The checked-in `Release/` directory alone produces a bundle for structural checks. Its missing distribution profiles leave every release channel disabled. An ad-hoc app also needs the developer package to install its privileged helper before it can install a system or update the bootloader.

For a local developer installation, run these commands from `macOS/` with a verified [distribution checkout](../Release/README.md) and a fresh output directory.

```sh
python3 scripts/prepare-distribution-release.py \
  --profiles /path/to/aurora-distributions/site/installer/Profiles \
  --output ./release-inputs --sealed
AURORA_DEVELOPER_BUILD=1 Packaging/build-app.sh ./release-inputs ./test_build
Packaging/build-developer-pkg.sh "./test_build/Aurora Installer.app" ./test_build/Aurora-Installer-Dev.pkg
```

Install the resulting local package and open Aurora Installer from Applications. For normal use, download the signed app from [the installer releases](https://github.com/aurora-silicon/aurora-installer/releases).

Provide a directory containing the production-owned `release.json` and the exact
32-byte `trust-root.ed25519.pub` named by that descriptor:

```sh
Packaging/build-app.sh /absolute/path/to/release-inputs /absolute/path/to/output
```

For a private or offline build, the same directory may also contain the signed
pair `catalog.json` and `catalog.json.sig`. The packager accepts the pair only
when both are regular, non-symlinked files within the catalog size limits and
the signature is exactly 64 bytes. The app verifies this sealed catalog with
the same bundled Ed25519 trust root; when the pair is absent, it fetches the
configured HTTPS catalog as normal.

For a single-download offline preview, place every enabled model's
metadata and complete OS payload in `offline-artifacts/` beside that sealed
catalog, using the catalog's exact filenames, sizes and SHA-256 digests. Then
build with `AURORA_OFFLINE_BUILD=1` (and `AURORA_DEVELOPER_BUILD=1` for the
developer preview). The packager verifies and embeds those files in the app.
The normal package builder includes them in the resulting single `.pkg`.
At runtime the app verifies the embedded files before staging them; a missing
or damaged embedded file fails locally instead of falling back to a download.
Firmware the installer needs from Apple can still be downloaded separately.

Build concurrency defaults to 10 workers so a 14-core Mac retains four cores for
responsiveness. Override it with `AURORA_BUILD_JOBS`; the same value is exported
as `CARGO_BUILD_JOBS` for nested Rust builds.

The default signing identity is `-`, which creates an ad-hoc development bundle
for local structural validation only. A named identity also requires its
10-character team identifier:

```sh
AURORA_APP_SIGNING_IDENTITY="Apple Development: Name (TEAMID)" \
AURORA_TEAM_ID="TEAMID" \
Packaging/build-app.sh /absolute/path/to/release-inputs /absolute/path/to/output
```

Production distribution must use a `Developer ID Application` identity, a
hardened-runtime signature and secure timestamp, followed by notarization and
stapling. After an explicitly authorized production build, notarize it with a
preconfigured keychain profile:

```sh
AURORA_NOTARY_PROFILE="aurora-notary" \
Packaging/notarize-app.sh "/absolute/path/Aurora Installer.app"
```

`Packaging/notarize-app.sh --verify-only APP` runs the same signature preflight without creating an archive or contacting the notary service. Passing it is signature evidence; notarization and stapling remain separate requirements. For named nine-profile builds, pass `--signing-team TEAMID` to `scripts/prepare-distribution-release.py` so the root and every profile descriptor use the helper requirement of that build. The signed catalogs and their trust root remain unchanged.

The app starts its own helper when the person authorizes an install, an Erase or a removal, using the password they typed, and registers no background item. With `SMJobSubmit` it has launchd copy the helper into `/Library/PrivilegedHelperTools` as root, checks the root-owned copy against the helper's signing requirement, and submits the launchd job linked into that copy. launchd holds the job in memory: nothing is written to `/Library/LaunchDaemons` or Login Items, so macOS shows no "Background Items Added" notice, and the job is gone after a restart until the next authorization starts it again. A startup job that the installer package or an earlier version left in `/Library/LaunchDaemons` is unloaded and removed when the app starts its own helper. Ad hoc builds leave the declaration out and still need the installer package. After notarization, package the download:

```sh
Packaging/make-download-zip.sh "/absolute/path/Aurora Installer.app" /absolute/path/Aurora-Installer.zip
```

It refuses an app without a stapled ticket and checks that the zip holds only the app.

After a completed installation, Erase or removal the helper uninstalls itself. A build that can start its own helper starts it again at the next authorization. A build that cannot (ad hoc builds, and anything relying on the installer package) needs the installer package run again before its next install or removal.

Notarization is deliberately separate from the assembler. The script rejects
ad-hoc and development-signed bundles, submits a temporary ZIP, staples the
accepted ticket to the app, and validates it with Gatekeeper. It requires the
owner's explicit authorization because it uses production credentials and
changes the application bundle.

The script refuses unsafe or mismatched release inputs and will not overwrite an
existing application bundle.

For opted-in development testing, assemble an explicitly marked `AURORA_DEVELOPER_BUILD=1` app with sealed catalogs, then run `Packaging/build-developer-pkg.sh APP OUTPUT.pkg`. The package is unsigned and the app is ad hoc signed. General Developer ID distribution uses the signed/notarized path above.

Ad-hoc bundles keep the embedded daemon's client requirement set to `never` and omit the self-registration declaration. The assembler signs the helper first, pins its code hash in the root and every profile release descriptor, then signs the app. The developer packager derives the final app's code hash and writes the exact client requirement into its external system LaunchDaemon. It does not modify the signed app. The private review packager applies the same exact-app binding; the production packager rejects an inherited deny-all requirement.

On macOS, `bash test/macos-developer-peer-binding.sh` exercises real signatures and expanded packages using disposable fixtures. Passing an exact app and developer package as its two arguments checks the final artifacts, including all nine helper descriptor pins. It accepts the intended app/helper and rejects unrelated programs with the same identifiers. It never installs a package or registers a helper.
