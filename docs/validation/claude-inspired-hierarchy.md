# Quiet surfaces and connection feedback

Date: 2026-10-15.
Scope: the native card's visual hierarchy and connection feedback.

## Design

The card keeps its 340 by 300 point size, top connection switch, bottom source and output menus, and existing pages.
The scene artwork stays in place at a lower opacity, with a stable neutral surface beneath the text.
The bottom controls share one border instead of nested glass capsules.
The rate remains the main value, with a smaller source or output label and a quieter unit.
System fonts and Filo's teal accent are retained.

The reference was the third-party [Open Claude UI theme](https://github.com/Caho1/open-claude-ui/blob/main/code-examples/cds-theme.css).
Its surface hierarchy, text levels, restrained borders, and short hover transitions informed this original SwiftUI implementation.
No React components, third-party runtime dependencies, or proprietary assets were added.
The reference repository's claims about official Claude internals were not independently verified.

## Feedback

| State | Feedback |
| --- | --- |
| Ready or waiting | Neutral mark and short guidance. |
| Busy | Native progress indicator and the existing state title. |
| Active | Teal check and the existing matched, manual, profile, or exclusive wording. |
| Limited or unknown | Amber warning and a direct link to connection details. |
| Stopped | Red error mark and a direct link to connection details. |

Busy, error, disconnected, warning, waiting, and active states retain that precedence.
Waiting for music uses a neutral mark even when a previous source format is still available.
State is expressed by text and symbols as well as color.
Permission preflight keeps its existing title and disabled controls.
No connection controller, device access, or audio processing code changed.

Hover feedback takes 150 ms and rate changes take 200 ms.
Reduce Motion removes these transitions and replaces the busy spinner with a static hourglass.
Reduce Transparency uses an opaque background without artwork.
Increased Contrast removes artwork and strengthens the control outlines.

## Checks

- `swift build -Xswiftc -warnings-as-errors` passed.
- `swift test` passed all 134 existing tests.
- A separate native fixture app rendered the baseline and current views in light and dark appearances.
- The fixture matrix covers ready, no output, matched, busy, waiting, unknown source, unsupported rate, limited depth, error, and a long output name.
- The fixture matrix also covers the details, settings, and about pages.
- Native pointer input opened the More menu at the top edge of its 24 point hit area.
- Connection details, Back, and Settings navigation worked through the real view controls.
- The new error shortcut opened the existing details page.
- The busy fixture disabled the connection switch and both source and output menus.
- Settings remained disabled for the connected fixture.
- Separate captures verified opaque reduced-transparency surfaces, stronger contrast outlines, and static busy symbols under Reduce Motion in both appearances.

The fixture app compiles the real view against real FiloCore value types and an in-memory model.
It does not create the production connection controller, write preferences, launch a player, or change audio devices.
The preview was quit through its menu and its process exit was verified.

## Evidence and limits

Local images, the preserved baseline, and the fixture harness are in the ignored `work/claude-hierarchy-20261015` directory.
The `screenshots/before-after.png` image compares the matched state before and after the change.
The `screenshots/appearance-overview.png` image shows the current light and dark appearances.
These are native UI renders with simulated connection data, not evidence of a live DAC session.
Off-screen native materials and inactive switch colors may differ from an active menu-bar panel.
Accessibility branch captures use fixture-only environment injection because SwiftUI exposes those system environment values as read-only.
They verify the view branches, not propagation from macOS system preferences.
Menu-bar positioning, OS permission prompts, older macOS versions, and Intel execution were not rechecked.
The installed app and release packages were not replaced.
