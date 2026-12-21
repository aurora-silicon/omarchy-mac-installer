# Aurora Installer: unified two-stage flow

Draft, 2026-11-30; two design reviews folded 2026-12-01. Code refs are `aurora-installer` main `ea33623`; S1 = `macOS/Sources/AuroraAppleInstallerApp/`, UX = `macOS/Sources/AuroraInstallerUXCore/`, S2 = `macOS/Recovery/Sources/`. Rules for how screens look: [installer-ui/SKILL.md](installer-ui/SKILL.md).

## 1. Screen map today

### Stage 1 (macOS app, SwiftUI; session phases from `UX/InstallerSession.swift:7-31`, rendered in `S1/OnePage/OnePageInstallerView.swift:273-390`, actions `:394-546`)

| # | Screen / state | Title today | Where | Unified step |
|---|---|---|---|---|
| 1 | Checking this Mac | "Checking this Mac…" | `OnePageInstallerView.swift:275`, `InstallerComponents.swift:376` | 1 Choose (before the page) |
| 2 | Chooser | "Choose what to install" | `AuroraWelcomeView.swift:25` (ui/picker reworks it) | 1 Choose |
| 3 | Welcome (check result) | `PlainLanguage.checkSubheadline` | `OnePageInstallerView.swift:287` | 1 Choose (folded into chooser) |
| 4 | Unsupported / refused | failure headline | `OnePageInstallerView.swift:278`, actions `:405` | Message page on current step |
| 5 | Existing install refused | "Aurora is already on this Mac" (proposed) | `:295`, `:598` | 1 Choose, message page |
| 6 | Partitions | "Partitions on this Mac" | `:298`, `OnePage/PartitionsPanel.swift:30` | 2 Space |
| 7 | Preparing plan / download | "Verifying the release…", "Downloading Aurora…", "Planning the disk layout…" | `:308`, `DownloadPanel` `:840-871` | 2 Space (waiting) |
| 8 | Plan review / size | "Choose space for Aurora" (or "Review the reset", "Review the boot loader update") | `:311`, `DiskSplitPanel` `:884-906`, size sheet `DiskSizePrompt` `:1040` | 2 Space |
| 9 | Approve (credential sheet) | "Approve installation" | `:350`, `Screens/CredentialSheet.swift:32` | 3 Install |
| 10 | Installing | "Installing Aurora" + 5 steps | `:371`, `InstallPanel` `:1086-1094`, steps `UX/PlainLanguage.swift:204-207` | 3 Install |
| 11 | Recovery hand-off | "Finish setup in Recovery" | `:374`, `recoveryPanel` `:666`, `Screens/RecoveryHandoffView.swift:28` | 4 Finish |
| 12 | Done | "Aurora is installed" | `:377`, `donePanel` `:684` | 4 Finish (done) |
| 13 | Failed | failure headline | `:380`, `messagePanel` `:550-596` | Message page on current step |
| 14 | Confirmations: shut down, retry, start over | sheet titles | `:148-213`, `Screens/ConfirmationSheet.swift:7` | Sheet |
| 15 | Erase / Reset from Partitions | "Erase …?", reset sheet | `PartitionsPanel.swift:585`, `:649` | Maintenance |
| 16 | Erase Linux (removal) | "Erase for good?" | `AuroraRemovalSheet.swift:6`, heading `:328` | Maintenance |
| 17 | Removal needs a check | "Removal needs a check" | `AuroraAppleInstallerApp.swift:283` | Message page |
| 18 | Developer mode badge | "Developer mode / Turn off" overlay | `AuroraAppleInstallerApp.swift:294-298`, `DeveloperModeBadge.swift` (ui/header moves it into the masthead) | Developer mode |
| 19 | About | standard panel + credits blob | `AuroraAppleInstallerApp.swift:364`, `TrademarkNotice.swift` | About |
| 20 | Installer Log window | "Installer Log" | `InstallerLogWindow.swift` | Window |
| 21 | Menus | Installation, Release channel, Window, Help | `AuroraAppleInstallerApp.swift:357-479` | Menus |

### Stage 2 (Recovery app, AppKit; `Stage` enum `S2/RecoveryPrimaryAction.swift:2-3`: welcome, installing, account, complete; titles `S2/InstallerView.swift:179-193`)

| # | Screen / state | Title today | Where | Unified step |
|---|---|---|---|---|
| R1 | Window + wordmark | "Aurora Linux" wordmark, fixed 780 x 660, forced Dark Aqua | `S2/main.swift:676,713`, `AuroraWordmark.swift:6`, `InstallerView.swift:63-104` | Frame |
| R2 | Welcome (setup) | "Finish setup" | `InstallerView.swift:182,233-268`, footer `:392-410` | 4 Finish: Check |
| R3 | Startup Security Keys sheet | "Startup security keys" | `:722-778` | 4 Finish: Check (advanced link) |
| R4 | Approve (owner password sheet) | "Enter password for …" | `:606-700` | 4 Finish: Approve |
| R5 | Installing | "Setting up Aurora Linux" | `:183-185,270-291` | 4 Finish: Install startup software |
| R6 | Recovery account | "Create a recovery account" / "Resume recovery setup" | `:186-187,293-343`, footer `:413-421` | 4 Finish: Recovery account |
| R7 | Complete | "Installation complete" / "Authorize recovery account" | `:188-191,345-371`, footer `:423-427` | 4 Finish: Restart |
| R8 | Issue / failure sheet | issue title or "Setup could not finish" | `:802-840` | Message page on current step |
| R9 | Preview notice sheet | notice title | `:168-176` | Preview only |
| R10 | Repair (Restore) | "Repair startup", Restore + Enable Debug + Enable Proxy | `:182,395-409` | Maintenance: Repair |
| R11 | Update startup software | "Update startup software" / "Updating startup software" / "Update complete" | `:181,183,190` | Maintenance: Update |
| R12 | Remove macOS | alert "Remove macOS and give Aurora the whole disk?" | `S2/MacOSRemovalFlow.swift:64-81` | Maintenance |
| R13 | Installer Log window | "Installer Log" | `S2/InstallerLogWindow.swift`, `:710` | Window |
| R14 | Menus | Aurora Installer, Edit, Utilities (Terminal, Create Recovery Account…, Remove macOS…), Window, Help ("About Aurora Recovery") | `S2/main.swift:758-830` | Menus |
| R15 | About | standard panel | `S2/main.swift:768-770` | About |

Gaps between the stages today: different window size and appearance, different header (masthead row vs a centred 60-pt wordmark), "Aurora" vs "Aurora Linux", fixed font sizes vs text styles, errors as pages (S1) vs sheets (S2), no step indicator in either, different step vocabularies (S1 "Install" list of 5; S2 four stages), S2 has proxy/debug buttons on the user-facing Repair page.

## 2. The unified steps

Four steps, the same names in both stages, shown in the step indicator under the masthead (Ryan's mockup: Choose · Space · Install · Finish).

| Step | Name | Stage | Pages | Primary action |
|---|---|---|---|---|
| 1 | Choose | 1 | Checking this Mac (inline spinner on the chooser, not a page) → Choose what to install (distribution, desktop, one legal line) | Continue |
| 2 | Space | 1 | Where to install (partitions, only when there is a choice) → Choose space for Aurora (size, encryption, one caution max, backup checkbox). The release check and download run here in the background (prefetch strip), bound to the current distribution, desktop and channel; changing any of them sets the prefetch aside. | Install… (enabled only for a verified plan that matches the selection) |
| 3 | Install | 1 | Approve (credential sheet) → Installing Fedora Remix (bar, status line, sub-steps) | none while running |
| 4 | Finish | 1 then 2 | Stage 1: Finish in Recovery (power-button steps, what Stage 2 will ask) → Prepare and Shut Down · Stage 2: Finish setting up Aurora → Approve (sheet) → Installing startup software → Recovery account → Aurora is ready | Prepare and Shut Down / Continue / Install / Create Account / Restart |

Step 4's sub-steps are listed on Stage 1's hand-off page and again as the sub-step list on Stage 2's pages, with the same words: **Check this Mac · Approve · Install startup software · Recovery account · Restart**. Stage 2 opens on "Step 4 of 4 · Finish" with the first two sub-steps already explained by Stage 1.

Recovery account sub-step: create the account, then authorize it with the macOS owner's password. Stage 2 always opens on the first unfinished sub-step, from install-config and the engine's state: if the account exists but is not authorized, it opens on "Authorize recovery account". "Aurora is ready" shows only after the engine reports the startup software installed and the account authorized (or skipped, where the backend allows that).

Stage 1 install sub-steps (shown on the Installing page): Getting ready · Checking your Mac · Making room on the disk · Copying <distro tileTitle> · Preparing first startup (`UX/PlainLanguage.swift:204-207`, names kept).

Maintenance modes (no step indicator; the page title names the mode): Reset Aurora…, Update Startup Software…, Erase… (Stage 1); Repair, Update Startup Software, Remove macOS… (Stage 2). Same frame, same components. The masthead shows nothing extra.

Appearance hand-off: Stage 1 writes its effective appearance (`light` or `dark`) to `install-config.json`; Stage 2 sets `NSApp.appearance` from it once at launch (light when the field is missing). Default until Ryan decides.

## 3. Header and progress language

- Masthead: mark · "Aurora Installer" · channel label when not Stable ("Nightly", "Release Candidate", "Edge") · Developer badge when on · Mac name and chip (Stage 1) or install-config `volumeName` (Stage 2). The distro name is not in the masthead. Default until Ryan decides.
- Step indicator: "Choose · Space · Install · Finish"; VoiceOver "Step 2 of 4, Space".
- Page titles: sentence case, the task or the state ("Choose what to install", "Choose space for Aurora", "Installing Fedora Remix", "Finish in Recovery", "Finish setting up Aurora", "Aurora is ready").
- Waiting lines: present participle + ellipsis ("Copying Fedora Remix…"). Done sub-steps: past tense ("Made space on your disk"). Time left only once an estimate exists ("About 4 minutes left"). Sizes "3.1 GB of 5.0 GB". An indeterminate bar until the engine reports a fraction.
- The one instruction that matters during a long step sits in the footer in primary text with an icon: "Keep this Mac plugged in."

## 4. Error page pattern (both stages)

All failures, refusals and environment issues render as a Message page in the content column (Stage 2 stops using a sheet for them). The step indicator stays on the step where it happened.
- Icon: failed = `xmark.octagon.fill` (danger); unsupported or refused = `exclamationmark.triangle.fill` (caution); waiting on the person = `info.circle`.
- Title (`pageTitle`, primary colour): what is wrong, short ("The download couldn’t be verified").
- Line 1 (primary): what to do ("Check the network connection, then try again.").
- Line 2 (secondary): what happened, and the disk state, one of: "The disk wasn’t changed." / "Some changes were made to the disk." / "The installer couldn’t check the disk."
- Buttons under the text: the one useful next action as primary (Try Again only when the engine says the operation can be safely repeated); "Choose What to Install" or "Back" as secondary when it can't; a "Details" link (technical text, Copy, log location). Stage 2 repair issues keep their primary "Set Startup Disk and Shut Down".
- A wrong password is not an error page: it shows beside the field in the credential sheet.
- Never: red text, log paths in the body, a lone "Check Again" that cannot succeed, more than three ideas.

## 5. Developer mode flow (proxy stub)

### What exists today

- Developer mode toggle (⌘D or Installation > Developer Mode), session-only, with the badge (`UX/DeveloperMode.swift`, `S1/DeveloperModeBadge.swift`, `macOS/docs/developer-mode.md`): adds Release Candidate and Edge channels, developer-only distributions, and the macOS stub override menu (`NativeStubOverride.candidates` → `StubOverrideChoice` → engine `stub_override`, `ClosedEngineHandoffProcess.swift:422-455`). `--stub-version` works on the command line with or without the mode.
- Stage 2 Repair page: Enable Debug / Enable Proxy buttons toggle the `aura-debug` / `aura-proxy` tokens in NVRAM `boot-args` (`S2/InstallerView.swift:400-408`, `S2/main.swift:209-245`, `S2/RecoveryActions.swift:976-1031`); same as `aura debug|proxy on|off` in Recovery's Terminal.
- `allowCustomBootArguments` in `install-config.json` makes Stage 2 run `bputil -nca` instead of `-nc` (`S2/BootSelection.swift:63-65`), which NVRAM boot-args need. The installer sets it only when `deviceIdentifier == "apple,j700"` (`macOS/Sources/AuroraAppleInstaller/NativeInstallerDryRun.swift:207-209`): a board gate, which our no-gates rule says to replace.
- aura (`aurora-silicon/aura` `docs/boot-options.md`, `src/stage1_config.h`): the `aura-proxy` boot-arg, or an `aura-proxy` file at the ESP root, holds Aura Stage 1 for a host for 15 s, then boots Aura Stage 2. The ESP-file route needs neither NVRAM nor `-nca`.
- There is no proxy-only install path, no `--proxy` flag and no stub-only plan without Linux partitions.

### Step indicators in Developer mode

- Developer home: no indicator (it picks a task).
- Set Up a Proxy Stub: **Set Up · Space · Install · Finish**, in developer colours.
- Install with Options: the normal **Choose · Space · Install · Finish**, in developer colours.
- Erase a Stub or Installation: no indicator (a maintenance mode, like Erase…).

### Screens (Stage 1, Developer mode on)

1. Developer home: title "Developer mode". Three cards: Set Up a Proxy Stub (selected by default) · Install with Options · Erase a Stub or Installation (opens Erase…). Footer: Continue (primary). Leave stays on the badge.
2. Set up a proxy stub (form, grouped rows):
   - macOS stub: pop-up of the engine's candidates; first "Recommended (macOS 13.5)"; others with a secondary "Not qualified for this Mac" (the real `--stub-version` bypass). No canary glyph.
   - Startup Options name: text field, default "Aurora Dev".
   - Size: GB field + stepper, minimum from the engine.
   - One line on what happens: "At startup, Aura waits 15 seconds for a host on USB-C, then starts Aura Stage 2." Only behaviours the backend supports are offered; today that is this one, so there is no choice control. Default until Ryan decides.
   - No command-line caption until a real `--proxy` flag exists.
3. Space: the normal Space page, sizing only the stub (no Linux partition, no encryption, no distro).
4. Install: Approve sheet, then progress: Getting ready · Checking your Mac · Making room on the disk · Restoring the macOS stub · Preparing first startup.
5. Finish in Recovery: same hand-off page; the sub-step list has no Recovery account (a proxy stub needs none). Default until Ryan decides.
6. Stage 2 (developer look from install-config, read-only badge): Check this Mac · Approve · Install startup software · Restart. Done page: "Connect the host to this Mac’s DFU port with USB-C, then restart." (which port per Mac comes from the existing port guide data; confirm with aura owners). Stage 2's Developer menu: Aura Proxy at Startup and Aura Debug at Startup as checked items, shown only for developer stubs (replacing the Repair page buttons).

Startup security: `allowCustomBootArguments` follows the chosen mechanism, not the mode. The ESP-file proxy needs no policy change, so a default proxy stub never asks for `-nca`. Only the Stage 2 NVRAM items (Aura Proxy / Debug at Startup) need it, and only where the device supports it.

Leave Developer Mode and the Installation > Developer Mode item are disabled while a disk operation runs.

Removal: Erase… lists proxy stubs like any installation.

### What the backend still needs (installer engine and aura Stage 1 work; not designed here)

1. A stub-only plan and engine operation: stub container + ESP, no Linux partitions, no distro payload.
2. An Aura Stage 1 source for a distro-less install (an aura release asset or a "proxy kit" catalog entry) with the `aura-proxy` ESP file in place.
3. An `install-config.json` field (e.g. `developerStub`) so Stage 2 shows the developer look and skips distro-only steps; an `appearance` field (section 2); `allowCustomBootArguments` driven by the mechanism, not by board id.
4. Erase recognition for a stub with no Linux partitions.
5. Optional: a real `--proxy` CLI flag.

## 6. Decisions

Defaults in use (each until Ryan decides):
1. Appearance: Stage 1 follows the system and passes its effective appearance to Stage 2 via install-config; Stage 2 never forces its own. Default until Ryan decides.
2. Product name in the UI: "Aurora". Default until Ryan decides.
3. Masthead: Aurora brand + channel; the distro is named on the page. Default until Ryan decides.
4. SteamOS and Omarchy: hidden until their images ship, visible in Developer mode. Default until Ryan decides.
5. Accent: brand blue in both stages via `NSColor(name:dynamicProvider:)` from the shared tokens, no asset catalog. Default until Ryan decides.
6. Proxy stub: Aura's existing 15 s host window, then Aura Stage 2; no recovery account; offer only what the backend supports. Default until Ryan decides.
7. Arch egg: "I use Arch, btw." after three more clicks on the selected Arch Linux ARM tile. Default until Ryan decides.
8. Canary egg: five clicks on the mark in About; no visible canary glyph, no help tag, no logging. Default until Ryan decides.
9. Tile names: Fedora Remix, Arch Linux ARM, NixOS, Debian Testing, as Ryan ordered (one line each). Default until Ryan decides.

Still open:
1. Fedora notice: one line on the chooser plus the full text in Legal, or must the full sentence stay on the chooser?
2. Term: "startup software" everywhere in user text, replacing "boot loader" in Stage 1 menus?
3. Developer Mode shortcut: keep the shipped ⌘D (proposed; this app has nothing to duplicate), or drop the shortcut?
