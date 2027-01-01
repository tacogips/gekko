# Joined Gekko verification

The joined implementation follows the [input](port-gekko-input.md),
[side and replacement](port-gekko-side.md), and [accessibility](port-gekko-ax.md)
designs. Each focused task is part of the `mise run check` suite.

| Area | Joined evidence | Open acceptance |
| --- | --- | --- |
| Pinch, mouse buttons and cursors | 11 tests and four detected mutations via `verify:gekko-input` | Physical trackpad phases, control-click and visible cursor changes |
| Side view and replacement | 11 tests and six detected mutations via `verify:gekko-side`. Unattended Metal readback checked the original content, side pane and replacement. Window identity, frame and title were preserved. | Visible exchange, live resize, overlapping views and their cursor behavior, and full-screen behavior |
| Window full screen | `verify:full-screen` exercises the window request, side-pane and replacement paths, and the real delegate selectors offscreen. `verify:formal` checks the state model and replays traces through the production state machine. | Visible AppKit animation, space switches, green button and menu, multiple displays, and Bukko and Emaki adoption |
| Accessibility and file filters | 11 tests, the presenter validation fixture and four detected mutations via `verify:gekko-ax` | VoiceOver navigation and interaction |
| Text panes in one window | 28 pane tests, the isolated class refusal, 37 IME tests, two window subview tests, 111 native trace replays and nine detected controls via [`verify:text-panes`](gekko-text-panes.md) | Editor host adoption, real click-to-focus, live input methods, candidate window placement and VoiceOver |
| IME answers and process activation | Windowless IME adapter and activation tests via [`verify:ime-answers`](gekko-ime-answers.md). The clipping proof and discard-model replay are part of `verify:formal`. | Update the two consumers, repeat the Finder sequence with Japanese input, and check real foreground behavior. |
| Existing window behavior | 362 tests selected for unattended execution, two Lean audits and 102 lifecycle replays. The replay rejected each altered observable in its negative control. | The legacy front-ordering test requires a window and is outside the unattended selection |

Replacement clears the outgoing cursor state and tracks primary, secondary
and middle buttons separately so held events cannot reach the new hooks.
Phased pinch updates and endings require a new `Began` after replacement.
Side views and replaced views remove cursor tracking from the view that
installed it. The unattended readback fixture explicitly selects the
offscreen target so it can compare pixels on systems that also supply
drawables for unordered views.

## Gekko gaps

Bukko and Emaki adoption remains open. The slice designs record API gaps
for accessibility text ranges, scrolling and assistive focus, an accessible
splitter, and side views in resident or retained sessions. They also record
duplicate Objective-C class registration in Bukko's panels and Emaki's file
window, and the drawing-window close guard.
