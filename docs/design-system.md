# Koala iOS design system

This document describes the visual language implemented in `ios/Interaction/DesignSystem.swift`. The code is the source of truth: if this document and the code disagree, the code wins. The palette, radii, shadows, and component shapes described here are the current defaults; changing them is a separate decision from reading about them.

## Origin and attribution

The visual style is adapted from the open-source project **Magpie**, which is distributed under the MIT License. Koala keeps the quiet single-surface layout, the light and dark palette structure, card and segmented-control styling, and one restrained accent color. Koala changes the accent from Magpie's indigo to a brand green (`#2F6B5A` in light mode) and keeps the indigo only for `relayPathIndicator`.

`RGBAColorToken`, `DesignPalette`, `DesignSystem`, `AppBrand`, and the `Koala*` design-system types are Koala's own types.

## Color palette

Every color is an `RGBAColorToken` defined twice, once for light mode and once for dark mode. `DesignSystem.Colors` exposes each token as a dynamic `Color` / `UIColor` that resolves from the current interface style. Colors marked with an alpha value are translucent and blend with whatever is behind them.

| Token | Purpose | Light | Dark |
|---|---|---|---|
| `pageBackground` | Base page and sheet background | `#F4F4F6` | `#1A1A1E` |
| `cardBackground` | Card, input field, and primary button background | `#FFFFFF` | `#232327` |
| `border` | 1 pt hairline around cards, inputs, and floating surfaces | `#E3E3E8` | `#333339` |
| `primaryText` | Headings, primary labels, selected segment text | `#1C1C21` | `#EDEDF1` |
| `secondaryText` | Neutral tag text, secondary labels | `#4B4B53` | `#B9B9C1` |
| `tertiaryText` | Captions, empty-state text, unselected segment text | `#6E6E73` | `#98989D` |
| `accent` | Brand green: primary buttons, links, accent tags, input caret | `#2F6B5A` | `#8CC7B2` |
| `accentForeground` | Text and icons drawn on top of `accent` | `#FFFFFF` | `#0E2A22` |
| `relayPathIndicator` | Indicator for traffic that goes through the relay | `#4F46E5` | `#A5B4FC` |
| `subtleFill` | Pressed-state overlay, neutral tag background, light segmented track | black at 5% | white at 7% |
| `success` | Success dots, tags, and icons | `#34C759` | `#34C759` |
| `warning` | Warning dots, tags, and icons | `#FF9500` | `#FF9F0A` |
| `danger` | Destructive buttons, error tags, danger dots | `#D70015` | `#FF453A` |
| `floatingSurface` | Translucent fill layered over `.ultraThinMaterial` for floating controls | white at 82% | RGB(40, 40, 42) at 82% |
| `toggleTint` | Tint for native `Toggle` switches | `#2F6B5A` | `#3D8A71` |
| `cardShadow` | Shadow under cards and secondary buttons | black at 4% | black at 4% |
| `floatingShadow` | Shadow under floating surfaces | black at 14% | black at 14% |

`DesignSystem.Colors.streamCanvasBlack` is always pure black. It is the surround behind the video stream and is not part of the adaptive palette.

## Typography

All text uses the system font through `DesignSystem.Typography`. The current definitions are fixed point sizes with a fixed weight; they do not use Dynamic Type text styles.

| Token | Size | Weight | Intended use |
|---|---|---|---|
| `pageTitle` | 22 pt | semibold | Page and sheet titles |
| `sectionTitle` | 13 pt | semibold | Section headers (`KoalaSectionHeader`) |
| `bodyLarge` | 15 pt | medium | Emphasized body text |
| `body` | 14 pt | regular | Standard body text and input fields |
| `bodyMedium` | 14 pt | medium | Secondary buttons |
| `bodySemibold` | 14 pt | semibold | Primary and danger buttons, body emphasis |
| `segmented` | 13 pt | medium | Segment titles |
| `caption` | 12 pt | regular | Captions and empty-state text |
| `captionMedium` | 12 pt | medium | Compact buttons |
| `tag` | 11 pt | medium | Status tags; rendered with monospaced digits |

## Radius, border, and shadow

| Token | Value | Used by |
|---|---|---|
| `Radius.card` | 12 pt | Cards, floating surfaces, empty state |
| `Radius.control` | 8 pt | Input fields, all button styles |
| `Radius.tag` | 5 pt | Status tags |
| `Radius.segmentedTrack` | 9 pt | Outer track of `KoalaSegmentedControl` |
| `Radius.segmentedItem` | 7 pt | Selected pill inside `KoalaSegmentedControl` |
| `Border.width` | 1 pt | Card, input, floating surface, divider, button outlines |
| `Shadow.cardX` / `cardY` / `cardBlur` | 0 / 1 / 2 pt | Cards, secondary buttons, selected segment pill |
| `Shadow.floatingX` / `floatingY` / `floatingRadius` | 0 / 8 / 14 pt | Floating surfaces |

The floating shadow's radius of 14 pt in SwiftUI corresponds to the CSS shadow `0 8px 28px` from Magpie. All rounded shapes use the continuous corner style.

## Spacing

`DesignSystem.swift` does not define named spacing tokens; spacing is set inline in each modifier and component. The current values are:

- Card content padding: 14 pt by default (`koalaCard(padding:)` accepts an override).
- Input field padding: 12 pt horizontal, 10 pt vertical.
- Primary button padding: 14 pt horizontal and 10 pt vertical; compact variant 11 pt and 6 pt.
- Secondary button padding: 12 pt horizontal and 9 pt vertical; compact variant 10 pt and 6 pt.
- Danger button padding: 14 pt horizontal and 10 pt vertical; compact variant 10 pt and 6 pt.
- Status tag padding: 7 pt horizontal, 3 pt vertical; dot-to-text spacing 5 pt.
- Section header spacing between title and badge: 8 pt.
- Segmented control: 3 pt padding around the track, 3 pt between segments, 8 pt horizontal and 7 pt vertical inside each segment.
- Empty state: 16 pt horizontal, 22 pt vertical.

## Components

Surface and input modifiers are applied as view modifiers:

- `koalaCard(padding:)` — rounded card with card background, 1 pt border, and card shadow. Use it for each logical group of controls or information.
- `koalaInputField()` — text field styling with body text, accent caret, card background, control radius, and 1 pt border.
- `koalaFloatingSurface(cornerRadius:)` — translucent material-backed surface with floating shadow. Use it for controls floating over the video stream.

Button styles:

- `KoalaPrimaryButtonStyle(compact:)` — filled with `accent`, label in `accentForeground`. One primary action per screen area. Disabled state uses 45% opacity.
- `KoalaSecondaryButtonStyle(compact:)` — card background, primary text, 1 pt border, card shadow. Pressed state adds `subtleFill`. Disabled state uses 45% opacity.
- `KoalaDangerButtonStyle(compact:)` — card background, danger-colored text, border in danger at 35%. Pressed state adds danger at 8%. Use only for destructive actions.

Other components:

- `koalaToggleTint()` — a view modifier that applies `toggleTint` to a native `Toggle` while keeping the system switch semantics.
- `KoalaSectionHeader(title, badge:)` — section title with an optional neutral status tag beside it.
- `KoalaStatusTag(text, tone:, showDot:, symbol:)` — small rounded label with one of five tones: `neutral`, `success`, `warning`, `danger`, `accent`. The background is `subtleFill` for neutral and a translucent tint of the tone color for the others (12% success, 14% warning, 11% danger, 12% accent). `showDot` adds a 6 pt dot in the tone's foreground color. `symbol` (default `nil`) draws a status glyph in place of the dot, whether or not `showDot` is set, and makes the tag one accessibility element that reads the status word before the tag text (in Chinese, 错误、连接失败).
- `KoalaStatusDot(color:, size:, symbol:)` — a filled circle, 7 pt by default. With a `symbol` (default `nil`) it draws the glyph in the dot's color instead of the circle and becomes an accessibility element labelled with the status word.
- `KoalaStatusSymbol` — the shape cue for a status: `success` draws a checkmark, `warning` an exclamation mark, `danger` an ×. VoiceOver reads the String Catalog entry 成功, 警告 or 错误. Leaving `symbol` at `nil` keeps the original rendering and accessibility of both components, so existing call sites are unchanged.
- `KoalaTagTone` — the tone enum behind `KoalaStatusTag`, mapping each tone to its foreground and background colors.
- `KoalaEmptyStateView(text)` — centered caption text in `tertiaryText` on a 60% card background with a dashed border. Use it when a list or page has nothing to show.
- `KoalaDivider` — a 1 pt horizontal line in the border color.
- `KoalaSegmentedControl(options:selection:title:)` — two or more mutually exclusive options. `title` returns a `LocalizedStringResource`, so each segment title is a String Catalog key that SwiftUI looks up in the view's locale. The track is `subtleFill` in light mode and `pageBackground` in dark mode; the selected pill is `cardBackground` in light mode and `border` in dark mode. Selected text uses `primaryText`, unselected text uses `tertiaryText`. Each segment exposes the `.isSelected` accessibility trait when selected. When one of the options represents an off or disabled state, place it leftmost and the on or enabled state rightmost, matching a system switch.

## Accessibility requirements

These rules apply to any new screen or component that uses this system.

1. **Text contrast.** Body text and functional labels must reach a WCAG 2.x contrast ratio of at least 4.5:1 against their actual background, in both light and dark mode. The background is the color actually drawn behind the text, including translucent overlays.
2. **Status must not rely on color alone.** The components support it and the call site is responsible for it: `KoalaStatusTag` and `KoalaStatusDot` accept `symbol:` to draw a checkmark, exclamation mark or × instead of a plain dot, and every call site must pair a success, warning or danger color with visible text or such a symbol. A colored dot or tint on its own is not enough.
3. **Text must wrap under Dynamic Type.** Labels and explanatory text must use complete wrapping instead of truncation, and must remain readable at larger text sizes. Avoid single-line limits on sentences and descriptions.
4. **Optical size.** Because the current Typography tokens use fixed point sizes, they do not scale with the user's Dynamic Type setting yet. Until that changes, keep sentences short and leave room for text to grow or wrap.
5. **Segmented controls.** Give each option a distinct title and do not depend on width alone to convey which option is active; the selected trait is already exposed to assistive technology.

## Contrast audit of current colors

The ratios below use the WCAG 2.x relative-luminance formula on the colors the app resolves in light and dark mode. Translucent backgrounds (tags, neutral fill, empty state, segmented track, floating surface) are composited over `cardBackground` or `pageBackground` as noted. This section records the current state; it does not change any Swift code.

`ios/Tests/DesignSystemAccessibilityTests.swift` recomputes every combination in these tables and in the dot check under "Failures to address later". It resolves each color through `UIColor(...).resolvedColor(with: UITraitCollection(userInterfaceStyle:))`, so a change to a palette value, a tag tint or a dynamic color is measured as the app draws it. The test is a ratchet:

- A combination below its requirement (4.5:1 for text, 3:1 for status dots) that is not in the test's `knownFailures` list fails the test. The message names the combination, the mode, the actual ratio and the required ratio.
- A combination in `knownFailures` that now meets its requirement also fails, so the tables below and the list are updated in the same change. The list can only shrink.
- The test prints the full table of ratios to the test log (and attaches it as `contrast-report.md`); copy the numbers from there when the palette changes.

The empty-state and segmented-control rows mirror the private colors of `KoalaEmptyStateView` and `KoalaSegmentedControl`. If you change those components, update the corresponding lines in the test.

### Text colors on page and card backgrounds

| Foreground | Light on page | Light on card | Dark on page | Dark on card | Status |
|---|---|---|---|---|---|
| `primaryText` | 15.45 | 16.97 | 14.86 | 13.41 | Passes both modes |
| `secondaryText` | 7.87 | 8.64 | 8.90 | 8.03 | Passes both modes |
| `tertiaryText` | 4.62 | 5.07 | 6.04 | 5.45 | Passes both modes |
| `accent` | 5.67 | 6.23 | 9.03 | 8.15 | Passes both modes |
| `relayPathIndicator` | 5.72 | 6.29 | 8.70 | 7.85 | Passes both modes |
| `danger` | 4.90 | 5.38 | 5.09 | 4.60 | Passes both modes |
| `success` | 2.02 | 2.22 | 7.82 | 7.05 | **Fails in light mode** |
| `warning` | 2.00 | 2.20 | 8.44 | 7.62 | **Fails in light mode** |
| `accentForeground` on `accent` | 6.23 | — | 7.96 | — | Passes both modes |

`success` and `warning` are too light to be read as text on white or near-white in light mode. Today they appear as text in `KoalaStatusTag` and as dot fills. As dot fills they are non-text graphics, which only need 3:1 for meaningful graphical objects, and even that is not met (for example `success` is 2.22:1 on the light card).

### Status tags (tone foreground on tone tinted background)

| Tag tone | Light over card | Light over page | Dark over card | Dark over page | Status |
|---|---|---|---|---|---|
| Neutral (`secondaryText` on `subtleFill`) | 7.74 | 7.05 | 6.51 | 7.33 | Passes both modes |
| Accent | 5.25 | 4.81 | 6.35 | 7.12 | Passes both modes |
| Danger | 4.41 | 4.03 | 4.09 | 4.54 | **Fails in both modes** (dark passes over page only) |
| Success | 2.01 | 1.85 | 5.71 | 6.38 | **Fails in light mode** |
| Warning | 1.96 | 1.81 | 5.83 | 6.52 | **Fails in light mode** |

### Other component surfaces

| Combination | Light | Dark | Status |
|---|---|---|---|
| Empty state: `tertiaryText` on 60% card over page | 4.89 | 5.69 | Passes both modes |
| Segmented control, unselected `tertiaryText` on track over card | 4.54 | 6.04 | Passes both modes |
| Segmented control, unselected `tertiaryText` on track over page | 4.14 | 6.04 | **Fails in light mode** |
| Segmented control, selected `primaryText` on pill | 16.97 | 10.75 | Passes both modes |
| Floating surface over page: `primaryText` | 16.69 | 13.02 | Passes both modes |
| Floating surface over page: `secondaryText` | 8.50 | 7.80 | Passes both modes |
| Floating surface over page: `tertiaryText` | 4.99 | 5.29 | Passes both modes |

The floating-surface ratios assume the page background is the only content behind the `.ultraThinMaterial` and the 82% fill. Over video or imagery the actual contrast depends on the frame underneath; verify with a solid dark and a solid bright test frame when using text directly on a floating surface over the stream.

### Failures to address later

The following combinations do not meet their requirement and are listed here for follow-up work. They are the `knownFailures` entries of `DesignSystemAccessibilityTests`; changing the colors changes how the app looks every day, so it is a separate decision.

- `success` and `warning` as text (`KoalaStatusTag` success and warning tones) in light mode: about 1.8:1 to 2.2:1.
- `danger` tag text in light mode over card and over page (4.41 and 4.03) and in dark mode over card (4.09).
- Unselected segment text in `KoalaSegmentedControl` in light mode when the control sits directly on the page background (4.14). Inside a card, where all current call sites place it, it reaches 4.54.
- `success` and `warning` dots in light mode are below 3:1 against page and card backgrounds.

Separately, `KoalaStatusDot` and `KoalaStatusTag` distinguish states by color unless a `symbol` is passed. Every current call site places text next to the dot or inside the tag; new uses must do the same or pass a `symbol`, as described in the accessibility requirements.

## UI preview snapshots

`ios/Tests/UIPreviewSnapshotTests.swift` renders the status tags, status dots, buttons, cards with empty states, and segmented controls with `ImageRenderer`, in light and dark mode and in zh-Hans and en (20 PNGs). It only produces images and does not compare them with a reference. The images are attached to the test result; to also write them to a folder, run the test with `TEST_RUNNER_KOALA_PREVIEW_DIR=<folder>` set for `xcodebuild`.

Only pure SwiftUI views are rendered. `ImageRenderer` draws a placeholder for views backed by UIKit (navigation containers, text fields, switches, `UIViewRepresentable`), and materials such as `.ultraThinMaterial` can look different on a device, so the full screens are not part of the previews. Some simulator runtimes cannot load the system Chinese font and draw Chinese as boxes; the test then attaches `preview-warning.txt`.

`.github/workflows/ui-preview.yml` runs this test for pull requests that change `ios/Interaction/**` or carry the `ui-preview` label, exports the attachments with `xcrun xcresulttool export attachments`, and uploads them as an artifact. In a private repository it runs only when started by hand.
