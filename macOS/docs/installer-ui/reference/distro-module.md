# Distribution modules

Goal (Ryan 11-30): adding a distribution is data, or one small file. No view code changes per distribution.

## Today

`AuroraDistribution` is an enum (`macOS/Sources/AuroraAppleInstaller/InstallationSelection.swift`) with a `switch` per property: 15 `case .fedora/...` sites in that file and 5 in `AuroraWelcomeView.swift` on ui/picker. Omarchy hides behind `#if AURORA_ENABLE_OMARCHY`. The SteamOS branch (`origin/feat/steamos-aurora-20261123`, not merged) adds a sixth case, `#if AURORA_ENABLE_STEAMOS`, a `.gamemode` desktop, `supportsEncryption`, and id checks in removal recognition and payload preflight (34 files). Each new distro touches every switch.

## The contract

One `DistributionDescriptor` value per distribution, in its own file `Distributions/<id>.swift` (a static literal; JSON in the bundle is the later option once the catalog can carry it). A Swift file does not register itself: `DistributionRegistry.all` is an explicit array literal in `Distributions/DistributionRegistry.swift`, one line per distribution, and its order is the tile order. Views, the masthead, Legal, the screenshot harness, the planner, payload preflight and removal recognition iterate the registry; nothing else names a distribution.

| Field | Type | Rule |
|---|---|---|
| `id` | String | Stable forever (`fedora`, `arch`, `nixos`, `debian`, `omarchy`, `steamos`). Used in profile ids (`<id>-<desktop>`), catalogs and known-install matching. |
| `installTitle` | String | Full installation name: "Aurora Fedora Remix". Plan page, Legal, logs, VoiceOver value, volume name. |
| `tileTitle` | String | Exact project-approved short name: "Fedora Remix", "Arch Linux ARM", "NixOS", "Debian Testing". One line that fits the tile in `label` (layout test); no subtitle line. Also the tile's VoiceOver label. |
| `mark` | `.monogram(String)` or `.asset(name, licence)` | Default monogram. A logo only with a licence record in `Resources/BrandSources/manifest.json` (owner permission or licence URL); `Packaging/DistributionIcons/provenance.json` today says no project marks are used. |
| `desktops` | [DesktopDescriptor] | Ordered. Each: `id`, `title`, `blurb` (≤ 24 chars), `preview` asset + credit line, `catalogProfile`. One desktop = shown as a single row, not a lone card. |
| `defaultDesktop` | desktop id | |
| `capabilities` | set | `encryption`, `abSystemPartitions` (SteamOS), `desktopChoice`. Backend code switches on capabilities, never on `id`. |
| `legal` | `short` + `full` | `short` = one caption line on the chooser when this distro is selected (Fedora's line stays visible, Ryan 11-30); `full` = paragraph for the Legal window. |
| `legacyTitles` | [String] | Names older installers used, for recognition. |
| `availability` | `.shipped`, `.developer` | `.developer` shows only in Developer mode. Replaces the `#if AURORA_ENABLE_*` flags. SteamOS and Omarchy stay `.developer` until their images ship. |

Validation (unit test over the registry): unique ids; every desktop of a `.shipped` entry has a signed catalog profile; `tileTitle` fits; legal `full` non-empty; licence present for any asset mark.

Selection and prefetch: the release check, download and plan are bound to the selected (distribution, desktop, channel). Changing any of them cancels or sets aside the prefetch for the old choice. Install is enabled only for a verified plan that matches the current selection.

## How to add a distro

1. Copy `Distributions/_template.swift` to `Distributions/<id>.swift`; fill the fields. Use the name the project's trademark policy allows; ask Ryan when unsure.
2. Add one line to the registry array, where the tile should appear.
3. Add its preview images under `Resources/` with a `BrandSources/manifest.json` entry (source, licence, sha256, transformation).
4. Add its catalog profiles to the release descriptor (`macOS/scripts/prepare-distribution-release.py`), and its payload with `assemble-distribution-payload.py`.
5. Start at `availability: .developer`; switch to `.shipped` when an image exists and a hardware row passed.
6. Run `swift test` (registry validation, chooser layout tests at 800 x 580 and 840 x 680) and the screenshot harness; attach the chooser shots to the PR.

No file under `AuroraAppleInstallerApp/` or `Recovery/` changes.

## Fixture proof: SteamOS and Omarchy

The test builds descriptors directly (`Tests/.../Fixtures/DistributionFixtures.swift`; no fixture case in the shipped enum) and registers the four shipped entries plus SteamOS and Omarchy. It asserts:
- six tiles at one width, rows of four and two, names unclipped, the single-desktop row layout;
- Legal lists both notices;
- plan creation, payload preflight and removal recognition all accept the fixtures through the registry, with no id checks;
- a release build's shipped list still has four.

SteamOS's legal line is a placeholder until Valve's wording is checked.
