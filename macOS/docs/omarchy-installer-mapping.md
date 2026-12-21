# Upstream Omarchy Installer -> macOS / Apple Silicon Mapping

This document maps upstream Omarchy (`omacom/omarchy @885482ad`, `omacom/omarchy-iso @7483a22d`, both MIT) into the unified native SwiftUI installer (`AuroraAppleInstallerApp`), shared by the main **Aurora Installer** (default build: Omarchy featured first alongside Fedora Remix, Arch Linux ARM, NixOS, and Debian) and its **Omarchy Mac Installer** flavour (`AURORA_FLAVOUR=omarchy`, Omarchy-only).

## Step Mapping

| Upstream Omarchy (`omarchy-iso`) | macOS / 1TR Unified Screen | Flavour Behaviour |
| --- | --- | --- |
| Greeter (`omarchy-iso-install`: wordmark + `greeter.tagline` + `greeter.hint`, Return = start) | `AuroraWelcomeView` (`OmarchyWelcome` for single-target; hero + chooser for multi-target) | **Omarchy flavour**: Omarchy-only welcome (`alternates = []`), pixel wordmark + `greeter.tagline` + Osaka Jade terminal card + `greeter.hint`. No distribution picker anywhere (Welcome, Developer mode, menus, saved state). **Aurora flavour**: Omarchy hero card + Other distributions. |
| Disk & space selection (`disk.intro` / `mode.intro`) | `SpaceSplitCard` (`OnePageInstallerView`) | Live draggable APFS split bar + Light/Balanced/Half presets + `disk.intro` voice on Omarchy. Escape = Back, Return = Continue. |
| Summary table (`summary.field`, `summary.value`, `summary.prompt`, `common.change`, `install.yes`) | `ReadyToInstallView` | Compact Field/Value table fitting cleanly at 800×580, 840×680, and larger. **Omarchy flavour**: encryption hidden behind `⌘E` (default ON, toast on toggle, mirroring upstream `Ctrl+C`). **Aurora flavour**: same table + fixed `Customise your install` encryption switch (default OFF). |
| Install dashboard (`progress-icon.sh` + `omarchy-install-dashboard`: 15×15 maze trace, monotonic per-mille easing, percentage, `progress.tip.*`) | `OmarchyInstallingView` / `InstallPanel` | **Omarchy flavour**: exact SwiftUI `Canvas` port of `progress-icon.sh` (`ICON_MASK`, 16 trace segments, `(target - display + 3) / 4` easing, <=5-frame finish, theme indigo -> mint-jade) + percentage + dim status (`Setting up the Aurora boot layer`) + 8 s rotating `Tip: ...`. **Aurora flavour**: compact progress mark, bar, percentage, elapsed time, and 2-column step list. |
| Reboot / Stage 2 handoff (macOS-specific) | `RecoveryHandoffView` + Stage 2 Recovery (`AuroraRecoveryApp`) | Apple silicon requires one macOS shutdown + power-button hold into 1TR to enrol Stage 1 (no equivalent on x86 ISO). Power-button art + overlaid Shut Down dialog. |
| Finish (`omarchy-install-dashboard` `render_finish`: `ttfx laseretch` + `finish.title` + `finish.reboot`) | `InstallerDoneView` | **Omarchy flavour**: `OmarchyLaserEtch` wordmark reveal + `finish.title` (`Installed Omarchy`) + `finish.reboot` (`Reboot Now`) + `Powered by Aurora`. **Aurora flavour**: Aurora + target marks + `Restart`. |

## Reused Upstream i18n Keys (`Resources/OmarchyI18n/*.json`, 40 languages)
- Greeter: `greeter.tagline`, `greeter.hint`
- Navigation & Review: `common.back`, `common.change`, `summary.field`, `summary.value`, `summary.prompt`, `install.yes`, `disk.intro`
- Installing tips: `progress.tipLine`, and all 21 arm64-relevant `progress.tip.*` keys (`progress.tip.windows` omitted on Apple silicon, matching upstream's `uname -m == x86_64` check)
- Finish: `finish.title`, `finish.titleWithTime`, `finish.reboot`

## Apple Silicon / macOS Differences
1. **No disk-wipe partitioning**: macOS APFS container resize + dedicated macOS stub + ESP + Linux root, leaving macOS intact in Startup Options.
2. **Owner password + 1TR handoff**: macOS admin authentication starts the helper; one restart holding the power button opens Stage 2 in One True Recovery (1TR) to enrol Aura Stage 1.
3. **Encryption shortcut**: `⌘E` replaces terminal raw-mode `Ctrl+C` (macOS reserves `Ctrl+C`), with an accessible toast announcing `"Encryption on"` / `"Encryption off"`.
4. **Licences**: MIT notices for both `omacom/omarchy` (`progress-icon.sh`, `logo.txt`) and `omacom/omarchy-iso` (`omarchy-install-dashboard`, i18n catalogs) are included in `TrademarkNotice` / Legal and Trademarks.
