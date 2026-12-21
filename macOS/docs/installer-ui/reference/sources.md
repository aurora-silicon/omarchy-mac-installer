# Sources

Fetched 2026-11-30 from developer.apple.com/design/human-interface-guidelines.

## Apple Human Interface Guidelines

- Onboarding: https://developer.apple.com/design/human-interface-guidelines/onboarding ("fast, fun, and optional"; keep licensing out of onboarding).
- Layout: https://developer.apple.com/design/human-interface-guidelines/layout.
- Typography (built-in text styles, macOS sizes; headline is 13 bold): https://developer.apple.com/design/human-interface-guidelines/typography.
- Color and Dark Mode (semantic colours, app accent colour): https://developer.apple.com/design/human-interface-guidelines/color, …/dark-mode.
- Buttons (default button responds to Return; no primary role for destructive actions; ellipsis rule; prefer a visible bezel): https://developer.apple.com/design/human-interface-guidelines/buttons.
- Alerts (sentence-case titles; caution symbol sparingly; avoid OK): https://developer.apple.com/design/human-interface-guidelines/alerts.
- Sheets (one at a time, brief, resizable when content is long): https://developer.apple.com/design/human-interface-guidelines/sheets.
- Windows (keep window controls): https://developer.apple.com/design/human-interface-guidelines/windows.
- The menu bar (About item, Help menu, title-style menu titles, custom shortcuts only when needed): https://developer.apple.com/design/human-interface-guidelines/the-menu-bar.
- Progress indicators (determinate when possible; avoid vague "loading"): https://developer.apple.com/design/human-interface-guidelines/progress-indicators.
- Loading (show something at once; say how long): https://developer.apple.com/design/human-interface-guidelines/loading.
- Motion (purposeful, brief, optional, cancellable; avoid motion on frequent interactions; avoid ~0.2 Hz oscillation): https://developer.apple.com/design/human-interface-guidelines/motion.
- Accessibility (contrast table 4.5:1 to 17 pt; Reduce Motion: replace movement with fades, avoid scale/blur; keyboard alone; more than colour): https://developer.apple.com/design/human-interface-guidelines/accessibility.
- Writing (consistent terms list; action-oriented; clear error messages; next steps on blank screens): https://developer.apple.com/design/human-interface-guidelines/writing.
- Toggles: https://developer.apple.com/design/human-interface-guidelines/toggles.
- Keyboard shortcuts (standard shortcuts we must not reuse, e.g. ⌥⌘D shows/hides the Dock): https://developer.apple.com/design/human-interface-guidelines/keyboards
- Apple Style Guide, title-style capitalization (articles, coordinating conjunctions and prepositions of four or fewer letters stay lowercase): https://support.apple.com/guide/applestyleguide/

## Material Design 3

- Motion tokens (durations short1 50 ms to extra-long4 1000 ms; easing standard (0.2, 0, 0, 1), standard accelerate (0.3, 0, 1, 1), standard decelerate (0, 0, 0, 1), emphasized decelerate (0.05, 0.7, 0.1, 1), emphasized accelerate (0.3, 0, 0.8, 0.15)): material-components/material-web `tokens/versions/latest/sass/_md-sys-motion.scss` at 763a973, https://github.com/material-components/material-web/blob/main/tokens/versions/latest/sass/_md-sys-motion.scss
- State layers (hover 0.08, pressed 0.10, disabled 0.38): same repo, `_md-sys-state.scss`. We use only these three.
- Overview pages these implement: https://m3.material.io/styles/motion/easing-and-duration/tokens-specs, https://m3.material.io/foundations/interaction/states/overview

## OS installer patterns

- Fedora Anaconda Web UI: a linear wizard with a "Review and install" step before any change, then "Installation progress"; steps appear only when relevant. https://anaconda-installer.readthedocs.io/en/latest/anaconda-webui/docs/installation-steps.html and https://fedoraproject.org/wiki/Changes/AnacondaWebUIforFedoraWorkstation
- elementary OS installer: get the OS onto the disk "as quickly and simply as possible"; branding present without "being overbearing"; highlight risk only where data can be lost; push encryption by default; account setup moved out of the installer. https://blog.elementary.io/meet-the-upcoming-installer/ and https://github.com/elementary/installer/wiki
- Ubuntu's Flutter installer: one installer and look across the family, matched to the desktop theme (Yaru); critics noted Material-styled widgets clashing with the host desktop (a reason we stay native AppKit/SwiftUI and borrow only Material's timing and state numbers). https://discourse.ubuntu.com/t/refreshing-the-ubuntu-desktop-installer and https://github.com/canonical/ubuntu-desktop-provision

## Copy

- blader/humanizer (MIT) at a32f244, untrusted, read as data; not vendored here. Its patterns come from Wikipedia's "Signs of AI writing": https://github.com/blader/humanizer, https://en.wikipedia.org/wiki/Wikipedia:Signs_of_AI_writing
- HIG Writing (above).

## Aurora sources

- Brand: `aurora-silicon/aurora-silicon.github.io` `BRAND-GUIDE.md` (last changed 6e30014, 2026-10-20) and `src/styles/brand.css`: master mark, flow colours, grounds, clear space, minimum size 32 px, lockup (mark left of wordmark, gap half the mark height, weight 600 system sans).
- Recovery link check: `macOS/Recovery/build-app.sh` (otool allow-list) and `macOS/Recovery/README.md` (no Swift AppKit overlay in the 13.5 stub).
- Installer brand assets: `macOS/Resources/AuroraLogo.png` (the master mark), `macOS/Resources/BrandSources/manifest.json`, `macOS/Packaging/DistributionIcons/provenance.json`.
- Aura proxy behaviour: `aurora-silicon/aura` `docs/boot-options.md`, `src/stage1_config.h`.
- The project owner's design review and mockups (2026-11-30 to 2026-12-01), summarised in `installer-ui-flow.md`.
