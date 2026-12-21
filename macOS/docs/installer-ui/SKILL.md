---
name: installer-ui
description: Aurora Installer design rules for both stages (the macOS app in macOS/Sources and the Recovery app in macOS/Recovery). Use for ANY change to installer UI, copy, layout, colours, motion, distro tiles or definitions, Developer mode, About, error pages, sheets, or the screenshot harness, and when reviewing such a PR.
---

# Aurora Installer UI

Rules for every screen of Aurora Installer: Stage 1 (SwiftUI app, macOS 15, `macOS/Sources/AuroraAppleInstallerApp` + `AuroraInstallerUXCore`) and Stage 2 (programmatic AppKit app inside the recoveryOS stub, macOS 13, `macOS/Recovery`). They are one product. A person must not be able to tell where Stage 1 ends and Stage 2 begins, except that Stage 2 runs in Recovery.

"Stage 1" and "Stage 2" in this skill mean the two installer apps. Aura's boot stages are always written "Aura Stage 1" and "Aura Stage 2".

Where it lives: `macOS/docs/installer-ui/`, with the flow at `macOS/docs/installer-ui-flow.md`.

Reference files: [tokens](reference/tokens.md) (exact values) · [components](reference/components.md) · [copy](reference/copy.md) · [motion](reference/motion.md) · [distro modules](reference/distro-module.md) · [sources](reference/sources.md). Flow and screen map: [installer-ui-flow](../installer-ui-flow.md).

## Principles

1. Native first. Apple HIG for macOS decides layout, controls, menus, sheets and accessibility. Material 3 only supplies numbers the HIG leaves open (motion timing, state-layer opacity).
2. One thing per page. One title, at most three ideas, one primary action.
3. Calm and fast. Get Aurora onto the disk with as few decisions as possible; show risk only where data can be lost.
4. Say what happens next. Every page, including every error, ends with something the person can do.
5. Same in both stages: tokens, components, step names, words, look.
6. Grow by data. A new distribution or desktop never needs view code.
7. Delight lightly. Short, purposeful motion and two hidden jokes; nothing that slows a step.

## Decisions pending with Ryan

Each line below is a default until Ryan decides. Build to it; do not reopen it in a PR.

- Appearance: Stage 1 follows the system; it writes its effective appearance to `install-config.json`; Stage 2 applies that once to `NSApp` and never forces its own. Default until Ryan decides.
- UI name: "Aurora". Default until Ryan decides.
- Masthead: Aurora brand + channel; the distribution is named on the page, not the masthead. Default until Ryan decides.
- SteamOS and Omarchy: hidden until their images ship, visible in Developer mode. Default until Ryan decides.
- Accent: brand blue in both stages, built with `NSColor(name:dynamicProvider:)` from the shared tokens; no asset catalog; the user's accent setting does not override it. Default until Ryan decides.
- Proxy stub: Aura's existing 15 s host window, then Aura Stage 2; no recovery account; offer only what the backend supports. Default until Ryan decides.
- Eggs: "I use Arch, btw." after three more clicks on the selected Arch Linux ARM tile; canary after five clicks on the mark in About; no visible canary glyph, no help tag, no logging. Default until Ryan decides.
- Tile names: Fedora Remix, Arch Linux ARM, NixOS, Debian Testing, as Ryan ordered (Debian Testing on 2026-12-16). Every tile name is one line, with no subtitle line under it, and chips and buttons use the same name.

## Layout

- Window sizes are content sizes: default 840 x 680, minimum 800 x 580, both stages (SwiftUI `.defaultSize` + root `.frame(minWidth:minHeight:)`; AppKit `setContentSize` + `contentMinSize`). Screenshots capture the content view at that size.
- Stage 1: window controls stay visible; close is disabled only while the disk is changing. Stage 2: the window has no close button (it is the whole Recovery session); Quit asks first while setup is unfinished.
- One 640-pt column, centred, 40-pt minimum margins: masthead, content and footer share its edges.
- Masthead row: mark, "Aurora Installer", channel label, Developer badge, Mac name (Stage 1) or install-config `volumeName` (Stage 2). Then the step indicator. Nothing overlays the masthead. At narrow widths only the trailing Mac or volume name truncates (middle); brand, channel and badge never do.
- Content sizes to fit. Short pages (messages, waiting, done) centre as one block with their buttons right under the text. Long pages top-align and scroll inside the column; the footer never scrolls and no blank band sits above it.
- Footer: primary action at the trailing edge, Back or Cancel to its left. Nothing destructive in the footer: destructive actions live in menus or in the row of the thing they act on, and always confirm in a sheet.
- Distro tiles: 148 wide, at least 96 high, four per row, wrap to more rows. Every tile in a row takes the tallest tile's height. Names are one line; they never truncate or wrap (layout test). Desktop cards: 202 wide, three per row.
- Spacing only from the scale: 2, 4, 8, 12, 16, 24, 32. No literals in views.

## Type

macOS text styles only, in both stages (AppKit: `NSFont.preferredFont(forTextStyle:)`): page title = title1 semibold (22), masthead = title2 semibold (17), sheet title = title3 semibold (15), heading = headline (13 bold, the system weight), body (13), detail = callout (12), caption = subheadline (11). Page, sheet and error titles get the header trait. No `systemFont(ofSize:)`.

## Colour

- Semantic system colours for text and surfaces. Brand accent light `#2240AB` / dark `#4E66C5`, accent text `#2240AB` / `#9AA8F0`; Developer mode `#A35200` / `#FF992A`. Exact table: tokens.md.
- Both stages build the accent with `NSColor(name:dynamicProvider:)` from the `AuroraDesign` hex pairs (Stage 1 wraps it in `Color(nsColor:)`). There is no asset catalog: Recovery's `build-app.sh` has no actool step.
- Red, orange and green are for icons and tints, never running text. Text meets 4.5:1, meaningful non-text 3:1, in light, dark and Increase Contrast. Colour is never the only signal.
- AppKit custom drawing resolves colours in `updateLayer()` or `viewDidChangeEffectiveAppearance()`, inside `effectiveAppearance.performAsCurrentDrawingAppearance`. Never cache a `CGColor`. No forced appearance on any view, sheet or window; only `NSApp.appearance`, set once from install-config.

## Brand

- Product in the UI: **Aurora**. App: **Aurora Installer**. Organisation: **Aurora Silicon** (About, Legal, copyright only). Stage 2's "Aurora Linux" goes.
- The mark is the Aurora Silicon master mark (`Resources/AuroraLogo.png`, warm-to-cool A with a wave crossbar). Only this mark; never a distro logo in its place; never recoloured, outlined, shadowed, rotated, stretched or rebuilt from type.
- One source file for the mark. Stage 2's copy is checked byte for byte by a test. Ship @2x renditions for 32 and 96 pt.
- Minimum 32 pt on screen; clear space a quarter of its height on every side. Lockup = mark left of the name, gap half the mark's height, name in the system sans at semibold.
- The flow gradient appears only in the mark, the active progress shimmer and the success glow. Never as a background or on buttons.
- The installer carries the Aurora brand, so tiles name the distribution plainly. The Fedora notice stays on the chooser when Fedora Remix is selected (one line); all notices live in the Legal and Trademarks window.
- Source of truth: `aurora-silicon.github.io` `BRAND-GUIDE.md` + `src/styles/brand.css`. If they change, update tokens.md in the same PR.

## Components (details: components.md)

Page frame · Masthead · Step indicator · Developer badge · Primary / secondary / destructive / link buttons · Selectable tile and card (one style for every choice) · Message page (every error and refusal) · Progress panel · Sheets (confirmation, credentials, details) · About panel and Legal window · Toast (eggs only).

Buttons:
- One primary per page, accent-filled, the default button. It must look enabled whenever it is enabled (Ryan 11-30: Continue looked grey).
- A disabled primary always has a one-line reason in visible text next to it, not only in a help tag.
- Destructive actions are never the default and are confirmed in a sheet whose default is Cancel.
- Labels are verbs in Title Case (Apple's rule, copy.md). An ellipsis only when the action asks for more input before it completes.

Keys:
- Return triggers the page's enabled default button, nothing else.
- Arrow keys move within a tile group; Space selects the focused tile.
- Escape cancels a sheet. In a destructive confirmation, Return and Escape both choose Cancel.
- One keypress performs exactly one action (tested).

Focus:
- After a page change, VoiceOver focus moves to the page title; keyboard focus goes to the first control in the content, or to the primary when there is no choice.
- When a sheet closes, focus returns to the control that opened it.

States for custom tiles and cards: rest, hover (8% layer), pressed (10% + 0.98 scale), focus (a ring on the rounded shape, recipe in components.md), selected (2-pt accent border + check), disabled (38%, with a visible reason), busy (spinner in a reserved slot, title and position unchanged). Native buttons draw their own states.

SF Symbols: only symbols present in SF Symbols 4 (macOS 13). If `NSImage(systemSymbolName:)` returns nil, show the words without the icon; never crash.

## Motion (details: motion.md)

Tokens: fast 120 ms, standard 200 ms, celebrate 600 ms once, shimmer 2.4 s per cycle. One easing, standard (0.2, 0, 0, 1); the shimmer is linear.

Animate: page changes (content crossfade, masthead and footer stay put), the step dot, tile hover/press/select, the progress fill and its shimmer while work is active, one success moment. Never: looping backgrounds, motion that delays input, motion as the only signal.

Reduce Motion (read live in both stages, and applied to animations already running): no scale, static gradient instead of shimmer, static check on success, eggs appear without movement.

## Copy (details and word list: copy.md)

- Count ideas, not rendered lines: at most three ideas on a page before Details. Wrapping is fine.
- Not counted and never cut: required legal text, the target's name, and the consequence of a destructive action at the point of decision.
- What to do first, why second (secondary text). Errors say whether the disk changed: unchanged, partly changed, or unknown.
- Cut the slop: staged contrasts, repeated closers, "Note that", triads for rhythm, sales words, stacked hedges, chat leftovers, emphasis by bold or caps. Keep legal and safety text word for word.
- One term per thing (word list). Erase, Reset and Remove each have one meaning.
- Sentence case for titles, alerts, labels, body. Title Case for buttons and menu items. Typographic quotes in UI strings.
- No exclamation marks, "please", "simply", "oops" or emoji. The experimental caveat is one line.
- Strings live in `PlainLanguage.swift` (Stage 1), `RecoveryCopy.swift` (Stage 2) and `AuroraDesign.Copy` (shared: step names, brand names, common buttons). No literals in views. Tests enforce the rules (copy.md).

## Distribution modules (details: distro-module.md)

One `DistributionDescriptor` file per distribution plus one line in the registry array. Fields: id, installTitle, tileTitle, mark (monogram unless a logo licence is recorded), desktops, default desktop, capabilities, legal (short + full), legacy titles, availability (shipped / developer). Array order is tile order.

Views and backend iterate the registry and switch on capabilities, never on ids. SteamOS and Omarchy are `.developer` entries until their images ship. Adding a distro touches no file under `AuroraAppleInstallerApp/` or `Recovery/`.

## Developer mode

A separate mode, not a decoration on the normal flow.
- Turn it on or off with Installation > Developer Mode (⌘D, the shipped binding; no Option variant) or the badge's Leave button. Never saved across launches.
- Leave and the menu item are disabled while a disk operation runs.
- Look: the Developer badge (hammer + "Developer Mode" + Leave) in the masthead, and the developer colour in place of the accent on every control. Nothing else.
- Stage 2 shows the same look when install-config marks a developer stub, with a read-only badge (no Leave): its mode comes from the installed stub.
- Content: a Developer home with three tasks: Set Up a Proxy Stub (default), Install with Options (channels incl. Release Candidate and Edge, macOS stub override, then the normal flow in developer colours), Erase a Stub or Installation.
- No distro picker on the proxy path. Developer words (stub, Aura Stage 1, proxy) are allowed here and only here.
- Step indicators per task are in the flow spec, section 5.

## Easter eggs

Two, both approved by Ryan:
- "I use Arch, btw." on the Arch Linux ARM tile: click the already-selected tile three more times within 2 s. A toast shows for 2 s.
- A canary nod to the 27.2 "Aurora Canary" stub: click the mark in About five times. A toast says "Chirp. Canary build spotted."

Rules: hidden (no glyph, help tag or hint anywhere); harmless (no state, setting, network or log change); never blocks or delays input; never in errors, sheets, progress, destructive or credential flows; no sound; respects Reduce Motion (appear/disappear only) and Reduce Transparency; `accessibilityHidden` and not focusable; strings in the copy file and tested; at most one egg per screen; Stage 2's About carries the canary too.

## Stage 1 / Stage 2 parity

- One local Swift package, `macOS/AuroraDesign`, used by both stages. It must pass `macOS/Recovery/build-app.sh`'s otool allow-list (only libswiftCore, Darwin, Dispatch, ObjectiveC, _Concurrency; no SwiftUI, Combine, CryptoKit, CryptoTokenKit). Keep it to plain Swift with no imports.
- It holds spacing, sizes, radii, type-style names, colour hex pairs, motion durations and easing points, step names, brand names and shared button titles. Both `Package.swift` files depend on it by path. A PR that touches it runs `build-app.sh`.
- Stage 2 uses only ObjC-bridged AppKit API. The stub has no Swift AppKit overlay, so an overlay-only call (`NSSound.beep()`) stops the app launching. Check each new AppKit call.
- Thin adapters: Stage 1 `InstallerTheme` maps tokens to SwiftUI; Stage 2 `AuroraTheme` maps them to AppKit. Component names are free; the parity tests and side-by-side shots are the rule.
- Parity tests: a token test in each package asserts its adapter returns the shared values; a copy test asserts both stages use `AuroraDesign.Copy.steps`; a mark byte test; button heights pinned to `button.height` in both.
- Parity is judged at the real targets: Stage 1 on macOS 15, Stage 2 in the macOS 13 stub. The host preview checks layout only. A change to the mark, symbols, colours or appearance gets one launch in a real 13.5 stub Recovery before merge.
- Stays stage-local: SwiftUI-only conveniences (Stage 1), AppKit sheet presentation and the busy-slot mechanics (`RecoveryBusyAction`, Stage 2).

## Screenshot harness prerequisites

- Stage 1 harness: it must capture key windows, so the default button draws as it does for a person. Until it does, check "Continue looks enabled" by hand.
- Stage 2 `--snapshot`: remove the dark-only `precondition` in `renderPreviewIfRequested` (`Recovery/Sources/main.swift`) before asking for light shots.
- Retired by this skill (acceptance checks against the 11-30 shots): distro name in the masthead, badge below the masthead row, "Developer mode / Turn off", no mark, no step indicator, system-blue accent, message pages with the cause first, a red octagon on a refusal.

## PR checklist (installer UI)

- [ ] Read this skill and the relevant reference file; the change follows them or the PR says why not.
- [ ] Before/after screenshots of each changed screen at 840 x 680, light and dark, in every stage the screen exists in. Add 800 x 580 only for layout changes. Add Developer mode only where the screen differs there. Stage 1: `cd macOS && AURORA_UI_SHOTS_DIR=$PWD/.build/ui-shots swift test --filter UIScreenshotTests`; Stage 2: preview build `--snapshot=<png> --preview-stage=<stage>`.
- [ ] Keyboard only (Full Keyboard Access) and VoiceOver pass over the changed screens: order, labels, header traits, focus after navigation, Return/Escape.
- [ ] Reduce Motion, Increase Contrast and Reduce Transparency checked for any motion or colour change.
- [ ] Copy: every changed string against copy.md; `PlainLanguageTests` / Stage 2 copy test updated and green.
- [ ] Both stages changed together where the screen exists in both.
- [ ] `swift test` (debug and release) in `macOS/` and `macOS/Recovery` (`./test-all.sh`); `./test/all`; `build-app.sh` when `AuroraDesign` or Stage 2 changed; `xcrun swift-format lint --strict --recursive` clean.
- [ ] No distro id in view code; no new literal sizes, colours or strings in views.
- [ ] No serials, no tainted data, no AI attribution in commits or PR text (org rules).
