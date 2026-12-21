# Motion

Purpose first (HIG Motion: "Add motion purposefully… Don't add motion for the sake of adding motion"). Motion shows where you are in the flow, confirms a choice, or shows that work is moving. It never carries information alone, never delays a step, and the next input interrupts any animation.

## Tokens

| Token | Duration | Easing | Use |
|---|---|---|---|
| `fast` | 120 ms | standard | Tile hover and press feedback. |
| `standard` | 200 ms | standard | Page crossfade, selection border and check, a row appearing, the step dot filling, progress fill between updates. |
| `celebrate` | 600 ms, once | standard | The success moment. Never loops. |
| `shimmerPeriod` | 2.4 s per cycle | linear | Aurora shimmer on an active determinate progress bar only. |

One easing: `standard (0.2, 0, 0, 1)` (Material 3 standard). Durations sit in Material's short4 (200) band, within Ryan's ~200-300 ms brief.

SwiftUI: `.animation(.timingCurve(0.2, 0, 0, 1, duration: 0.2), value:)`. AppKit: `NSAnimationContext.runAnimationGroup { $0.duration = 0.2; $0.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1) }`. Both read the numbers from `AuroraDesign.Motion`.

## What animates

- Page changes: the content column crossfades (`standard`). The masthead and footer do not move. The step indicator dot fills (`standard`). AppKit: a fade `CATransition` on the content container, or the outgoing and incoming views' `animator().alphaValue`.
- Tiles and cards: hover raises the state layer to 8% (`fast`); press 10% and scale 0.98 (`fast`); selection draws the accent border and pops in the check badge (scale 0.8 to 1, `standard`). No lift or shadow on hover.
- Buttons: system behaviour only.
- Progress: the determinate bar fills smoothly between updates (`standard`). While it moves, a low-contrast `flow` shimmer runs along the filled part at `shimmerPeriod` (0.42 Hz, away from the 0.2 Hz the HIG warns about). It stops when progress stops, on failure, and when the window is not key. Indeterminate bars are the system's.
- Success: the check mark draws itself and a single soft flow glow fades behind the mark (`celebrate`), then rests.
- Sheets and alerts: system presentation only.
- No looping background, no drifting glow behind content (the mockup's 9 s drift is dropped: sustained peripheral motion).

## Reduce Motion

Read it live: SwiftUI `@Environment(\.accessibilityReduceMotion)`; AppKit `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion`, re-read on `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification`. When it turns on, stop any running shimmer, scale or glow and set the end state at once.

| Normal | Reduce Motion |
|---|---|
| Page crossfade | Crossfade (fades are allowed) |
| Tile press scale, check pop | No scale; border and check appear at once |
| Shimmer | Static `flow` gradient on the filled part |
| Success draw + glow | Static check mark |
| Easter-egg toast | Appears and disappears, no movement |

HIG Accessibility: replace x/y/z movement with fades; avoid animating scale and blur. Also respect Reduce Transparency (opaque toasts) and Increase Contrast (tile borders at rest stay 1 pt but use a higher-contrast `separator`).

## Tests

- A unit test per stage asserts the Reduce Motion path uses no scale or movement.
- A unit test flips Reduce Motion while the shimmer runs and asserts it settles (the screenshot harness renders the settled state with animations off, `AURORA_UI_SHOTS_SETTLE`, so it cannot catch this).
