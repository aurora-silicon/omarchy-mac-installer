# Design tokens (exact values)

One source: the `AuroraDesign` local Swift package, plain Swift with no imports, used by both Stage 1 (`InstallerTheme`, SwiftUI) and Stage 2 (`AuroraTheme`, AppKit). It must pass `Recovery/build-app.sh`'s otool allow-list. Change a value there, never in a view. Numbers are points.

## Window and grid

All window sizes are content sizes, for the initial size, the minimum and screenshots alike. Where the window uses a full-size content view, the title bar overlaps that area, so the masthead starts below the title bar's safe area.

| Token | Value | Notes |
|---|---|---|
| `window.default` | 840 x 680 | Both stages. Stage 2 today is a fixed 780 x 660 (`Recovery/Sources/main.swift:676`). |
| `window.min` | 800 x 580 | Both stages. Stage 2 gets a resizable window with this content minimum. |
| `column.width` | 640 | Masthead, content and footer share one column (`InstallerPageLayout.swift:9`). |
| `column.margin` | 40 | Minimum side margin; the column centres when the window is wider. |
| `tile.width` | 148 | Distro tile; four per row in 640 (3 gaps of 16). |
| `tile.minHeight` | 96 | Grows for a wrapped name or a subtitle; a row takes its tallest tile's height. |
| `tile.padding` | 12 | Inside the tile. Mark 28, centred at the top, 8 to the name. |
| `desktopCard.width` | 202 | Three per row in 640 (2 gaps of 16; the 2-pt remainder goes to the gaps). |
| `footer.minHeight` | button height + 12 top + 16 bottom | Footer never scrolls. |
| `sheet.width` | 440 (alert-like) / 520 (form) | Height fits content; long text scrolls inside, max 320. |

## Spacing (4-pt base, 8-pt rhythm)

`xxs 2` label to value in one group · `xs 4` · `s 8` related controls, icon to text · `m 12` button gap, row padding · `l 16` between blocks, card padding · `xl 24` sheet padding, title to content · `xxl 32` page top and bottom. Same names in both stages (`Space` in Stage 1 today; Stage 2 uses literals such as 9, 11, 13, 15, 39, 44, which go).

## Radius and size

`radius.card 12` · `radius.control 8` · `radius.chip 4` · `radius.badge capsule` · `button.height` = the measured height of SwiftUI's `.large` button on macOS 15, recorded by the first component PR and pinned in both stages · `button.minWidth 92` · `mark.masthead 32` (never under 32: brand minimum) · `mark.about 96` · focus ring colour = `keyboardFocusIndicatorColor`.

## Type (macOS text styles; sizes are the system defaults at 100%)

| Token | Text style | Size / weight | Use |
|---|---|---|---|
| `pageTitle` | title1 | 22 semibold | One per page; header trait. |
| `mastheadTitle` | title2 | 17 semibold | "Aurora Installer" next to the mark. |
| `sheetTitle` | title3 | 15 semibold | Every sheet and alert-like page. |
| `heading` | headline | 13 bold (system weight) | Card names, step names. |
| `body` | body | 13 regular | Running text, controls. |
| `detail` | callout | 12 regular | Secondary lines, help. |
| `caption` | subheadline | 11 regular | Legal line, tile subtitles, badges. |
| `sectionLabel` | subheadline | 11 semibold | "Distribution", "Desktop", "Disk". |
| `numeral` | body monospacedDigit | 13 medium | Sizes, times. |
| `technical` | subheadline monospaced | 11 regular | Details sheets, log. |

SwiftUI: `Font.title.weight(.semibold)` etc. AppKit: `NSFont.preferredFont(forTextStyle: .title1)` plus weight via `NSFontDescriptor` (fine on macOS 13). No fixed `systemFont(ofSize:)` in either stage. Stage 2 today uses 24/17/14/12/13 (`Recovery/Sources/InstallerTheme.swift:19-24`) and 34 for the wordmark (`AuroraWordmark.swift:17`).

## Colour (semantic; light / dark)

| Token | Light | Dark | Rule |
|---|---|---|---|
| `background` | `windowBackgroundColor` | same | |
| `surface` | `controlBackgroundColor` | same | Cards, tiles. |
| `text` | `labelColor` | same | All running text, error text included. |
| `secondaryText` | `secondaryLabelColor` | same | Causes, captions. Never the remedy. |
| `separator` | `separatorColor` | same | |
| `track` | `labelColor` 8% | same | Progress and disk-bar track. |
| `accent` (fill) | `#2240AB` (as-deep) | `#4E66C5` (as-cobalt) | Both stages, always (the user's accent setting does not override it). White label: 8.79:1 / 5.21:1. |
| `accentForeground` | `#2240AB` | `#9AA8F0` | Accent text, links, selected-tile check: 8.79:1 on white, 7.33:1 on #1E1E1E. |
| `onAccent` | `#FFFFFF` | `#FFFFFF` | |
| `developer` (fill) | `#A35200` | `#FF992A` (as-orange) | Developer mode only; replaces `accent`. |
| `onDeveloper` | `#FFFFFF` | `#141626` | Label on a `developer` fill: 5.58:1 / 8.39:1. |
| `developerTint` | `developer` 10% | `developer` 14% | Badge and dev-card backgrounds. |
| `danger` | `systemRed` | same | Icons, destructive button text and tint only. Never running text (3.55:1 on white). |
| `caution` | `systemOrange` | same | Icons only, always with `exclamationmark.triangle.fill`. |
| `success` | `systemGreen` | same | Icons only. |
| `flow` | gradient below | same | The mark, the progress shimmer and the success glow. Nothing else. |

`flow` stops (from `aurora-silicon.github.io/src/styles/brand.css`): `#FF992A 0%, #F3BD91 30%, #EAD1C8 44%, #AAA6C8 64%, #6278D7 76%, #2240AB 90%, #001478 100%`.

How the brand colours are built: each adapter makes one `NSColor(name:dynamicProvider:)` per token from the hex pair, choosing dark when `appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua`. Stage 1 wraps it in `Color(nsColor:)`. No asset catalog (Recovery's build has no actool step).

Label on a coloured fill: SwiftUI sets it with `.foregroundStyle(onAccent / onDeveloper)` on the button label; AppKit sets `attributedTitle` with that colour (`bezelColor` alone draws a white label, which is wrong for `onDeveloper` in dark).

Contrast floor: text 4.5:1 up to 17 pt, 3:1 above; non-text (borders that carry state, focus, icons that carry meaning) 3:1. Check both appearances and Increase Contrast. Colour is never the only signal: errors and cautions carry an icon and words; selection carries a check mark as well as the border.

Caution and Developer are both orange-family. They stay distinct by shape: cautions are an icon beside text; Developer mode is a capsule badge with a hammer.

## Interaction state layers (Material 3 values, custom tiles and cards only)

`hover 8%` · `pressed 10%` overlay of `text` on the surface · disabled content 38%. Selected = 2-pt `accent` border + check badge. Focus = a ring on the rounded shape (components.md). Native buttons draw their own states; do not restyle them.

## Motion

See motion.md. Tokens: `motion.fast 120 ms`, `motion.standard 200 ms`, `motion.celebrate 600 ms`, `motion.shimmerPeriod 2.4 s`; easing `standard (0.2, 0, 0, 1)`; shimmer linear.
