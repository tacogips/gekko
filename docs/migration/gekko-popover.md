# Status item popover

Slice `gekko-popover`, base `66a3780`. It joins `2a3ee61` (owner's commits `869de33`, `c0bd18b`, `2a3ee61` on `a9fcbf4`) into the main line. Look and behaviour are the owner's. What changes is where state lives and how failure and release work.

## 1. Gap

| Fact | Evidence |
|---|---|
| The main line has no popover, `keep_open` or primary action. | `status_item/state/state.odin:42-61`; `odin check` of the gauge's `odin/tray_host` against this tree names exactly `keep_open`, `popover`, `primary_action_id` as unknown fields |
| The merge conflicts in `native.odin` and `status_item.odin` only; `state.odin` merges by itself. | `git merge-tree --write-tree HEAD 2a3ee61` |
| The branch builds the popover after the commit. A failure there silently turns it off while `update` returns `Ok`. | `2a3ee61:status_item/status_item.odin`, `popover_rebuild` after `st.commit` |
| Missing labels, images, separators, fonts and colours are skipped or passed on as nil. | `2a3ee61:status_item/popover.odin`, `popover_rebuild` |
| The open flag and keep-open bits live in native globals, outside the guards, the model and the replay. | `g_popovers`, `Graph.keep_open` there |
| Going from popover back to menu leaves the button's event mask changed. | `install_graph` there never restores `sendActionOn:` |
| After the menu closes, `setMenu:nil` is sent even if an update in between installed a plain menu. Target and item are not held during that nested loop. | `imp_toggle_popover` there |
| A foreign class named `GekkoPopoverPanel` is accepted. The main line refuses name collisions. | `ensure_popover_panel_class` there; `native.odin` `build_class` |
| Main has a second host (`attach_unattended`, no status item) that the branch does not know. | `status_item.odin:54`, `native.odin` `Host` |

## 2. Journey

1. The host attaches with `popover = true`, one row `keep_open`, and `primary_action_id`.
2. Left click: the primary action is queued and an open popover closes. Right or Control click opens or closes the popover. Without a primary action every click does this.
3. Refresh (`keep_open`) is queued and the popover stays open. `update` changes the rows in place, top edge fixed under the item.
4. Any other row closes the popover and is queued. Escape or loss of key status closes it. `detach`, or an update without a popover, closes and frees it.
5. `popover = false` with a primary action: left click acts, right click shows the normal menu.
6. Neither field set: today's menu, with the same native calls as today.

## 3. Invariants

- P1. Open implies a live slot whose current revision has a popover. Only a click opens it.
- P2. An accepted or overflowing press leaves it open exactly when its row has `keep_open`. Stale, foreign, disabled and busy presses change nothing. A press on a closed popover is `Stale`.
- P3. A successful update keeps the open state if the new revision has a popover, otherwise closes it. A rejected or failed update changes nothing, including views, panel and frame.
- P4. Everything fallible is built before `st.commit`. Any nil (view, font, colour, appearance, string) gives `Native_Failure` and full rollback.
- P5. Every owned object has one release. Row buttons lose action and target first. The panel loses its delegate, then is ordered out, then released.
- P6. Only a `Registered` host activates the app, orders a panel in or pops a menu. A `Detached` host keeps the full state and views and shows nothing.
- P7. There is no event monitor and no `addObserver:`. The panel is its own delegate; `setDelegate:nil` ends the only registration.
- P8. An unknown `primary_action_id` means none, as on the branch. A disabled primary row closes an open popover and queues nothing, as on the branch. A popover with zero rows is no popover.

## 4. Packages and API

Everything stays in `status_item` (AppKit) and `status_item/state` (pure). No new package or import edge; not `overlay`, which is a separate canvas panel. Public fields use the owner's names, so the gauge compiles unchanged:

```odin
Row  :: struct { /* as today */ keep_open: bool }
Spec :: struct { /* as today */ popover: bool, primary_action_id: u64 }   // 0: none
```

`status_item/state/popover.odin` (new, no imports):

```odin
Click :: enum { Busy, Ignored, Opened, Closed, Menu, Primary }
click   :: proc(r: ^Registry, t: Token, receiver_ok, secondary: bool) -> (Click, Send_Outcome) // outcome only with Primary
press   :: proc(r: ^Registry, t: Token, receiver_ok: bool, row: int) -> (out: Send_Outcome, closed: bool)
dismiss :: proc(r: ^Registry, slot: u32) -> Result                     // Busy, Empty (not open), Ok
secondary_click :: proc(event_type, modifiers: u64) -> bool            // type 3 or 4, or modifier bit 18
Look :: enum { Separator, Command, Value, Header, Detail }
look_of :: proc(f: Flat) -> Look
look_height :: proc(l: Look) -> f64                                    // 12, 28, 21, 21, 18
panel_height :: proc(p: ^Plan) -> f64                                  // rows + 20, at least 40
Rect :: struct { x, y, w, h: f64 }
place :: proc(button, visible: Rect, h: f64) -> (x, y: f64)            // empty `visible`: no clamp
```

- The first three take and leave the `.Action` guard themselves. Both paths into the queue use `send_entered`.
- In `state.odin`: `Flat.keep_open`, `Route.keep_open`, `Plan.popover`, `Plan.primary`, `Slot.popover`, `Slot.open`, `Slot.primary` (an id, so zero means none). `validate_spec` fills the plan, `commit` copies it, `detach` clears it.
- `look_of` is the branch's rule: enabled is `Command`; title prefix `Reset:` or `Refreshing` is `Detail`; no image and no prefix `Daily ` or `Weekly ` is `Header`; the rest is `Value`.
- `place`: x = button x, y = button y - h - 4. Then clamp to `visible` with margin 6: right, left, bottom, in this order. Width 284.

## 5. Ownership and failure

| `Graph` field | Owner | End |
|---|---|---|
| `panel` (+1), `effect` (borrowed: its content view) | the slot; moves to the staged graph after commit, like the host | popover withdrawn, detach, or failed attach |
| `content` (+1 `NSView` with all rows), `buttons[i]` (+1, parallel to `rows`) | one revision | `graph_release_parts` of the retired revision |
| `clicks`, `mask`, `masked`, `labelled` | the host's button; the last three move with the host | `mask` is restored when a plain menu returns |

- New `Kind` values at the end: `Panel`, `Effect`, `Content`, `Pop_Button`. Each acquisition has one `fault()` seam. Non-popover specs reach no new seam, so their seam counts do not change.
- The NSMenu and its rows are still built for every revision: the right click needs them without a popover, and a popover row reuses the image of its menu row instead of a second copy.
- `orderOut:` can call `windowDidResignKey:` at once. State is already closed then, or the guard is held, so `dismiss` returns `Empty` or `Busy` and nothing happens twice.
- Displays: the clamp uses the visible frame of the screen of the button's own window, also with negative origins. If that window is missing the popover does not open and the state goes back to closed.
- Accessibility: the panel's label is the title, otherwise the tooltip. The status button gets the same label in click mode. A probe showed that `setAccessibilityLabel:nil` does not bring back the default, so once labelled the button is labelled on every later install. Row buttons and labels carry their text. Separators and images are not elements.

## 6. Model

`lifecycle.qnt` gains spec kinds 11-14, operations `click`, `press`, `dismiss`, columns `pop`, `opn`, `pri`, `kee`, `was`, result codes 20-22, P1-P3 in `safe`, and a directed run `popover` of 36 steps. The finished text is `notes/gekko-popover/lifecycle.qnt`; copy it. Results during design:

- It type checks. The directed run gives the sequence of Section 7. 1000 random runs of 60 steps (two seeds) found no violation.
- Two broken variants (open kept after the popover is withdrawn; a row that never closes) both violate `safe`.
- Exhaustive checking with `raven quint verify` gave no verdict in 100 seconds: sixteen slots of lists. As for the base model, the evidence is simulation and replay, not a proof. Do not add it to `verify` in `raven.json`.

No Lean: validation, serials and the queue rule do not change, and `place` is a clamp that a table covers.

## 7. Acceptance tests

Expectations are written by hand from the branch's constants, never computed with production procedures.

- T1 replay, `(op, result)` of `popover`: attach 0, press 11, click 20, press 16, capture 0, update 0, press 11, press 14, press 12, hold 0, click 10, dismiss 6, release 0, update 2, press 16, dismiss 5, click 20, dismiss 0, click 20, click 21, update 0, click 20, click 16, click 20, update 0, click 22, click 16, update 0, click 20, click 14, click 20, detach 0, click 11, attach 0, press 11, detach 0.
- T2 `state/popover_test.odin`: `look_rules` (each prefix, image, enabled), `click_table`, `press_full_queue_closes` (32 queued: `Full`, overflow set, closed; `keep_open` stays open), `primary_rules` (unknown id, disabled row, zero rows), `secondary_click_rules`, and `place_on_displays` with h = 200 unless stated:

| Button x, y | Visible frame | Result |
|---|---|---|
| 1300, 876 | 0, 70, 1440, 805 | 1150, 672 |
| -1279, 876 | -1280, 100, 1280, 775 | -1274, 672 |
| 600, -24 | 0, -1080, 1920, 1055 | 600, -228 |
| 1300, 876, h = 1200 | 0, 70, 1440, 805 | 1150, 76 |
| 1300, 876 | empty | 1300, 672 |

- T3 `popover_views`: section 1 is "AI usage", "Daily 42%" with a 3x2 pair, "Reset: 3h" (all disabled); section 2 is "Refresh" (`keep_open`), "Quit". Height 148. Frames: header 14,118,258,19; image 14,105.5,3,2; value 23,97,249,19; detail 14,79,258,16; separator 12,72,260,1; Refresh 12,40,260,24; Quit 12,12,260,24. Also level 101, style 128, behaviour 257, material 13, corner 11, border 1, fonts 12.5/12.5/11.5/11, the sRGB colours and the labels of Section 5.
- T4 `popover_lifecycle`: real `sendAction:to:` on the button and `performClick:` on rows. Open, keep-open, update while open (same panel, new content, new height), close, `cancelOperation:`, a real `windowDidResignKey:` call, detach while open. A test-held old row button has nil target and action and its click queues nothing. Popover to menu restores the earlier mask and menu.
- T5 `popover_faults`: every seam of attach and of each update popover-to-popover, menu-to-popover and popover-to-menu fails once; state, identities, frame and balances are unchanged, and deallocation witnesses match.
- T6 `popover_plain_unchanged`: after attach without the new fields, button target and action are nil, mask is 4, the menu is installed, and no `Panel`, `Effect`, `Content` or `Pop_Button` was acquired.
- T3-T6 use `attach_unattended`. After each step every window in `NSApp.windows` has `isVisible` false, and activation is unchanged.
- T7: `odin check` of the gauge's `odin/tray_host` (read only, `-collection:gekko=$PWD -custom-attribute:raven_checked,raven_wrap -no-entry-point`) passes. This is a compile check, not a test.

Fault controls, each after a passing unmodified copy: **K1** in `press`, ignore `keep_open`: replay fails at step 4, field `opn`. **K2** in `commit`, clear `open` on every update: fails at step 6, field `opn`. **K3** do not disconnect retired row buttons: `popover_lifecycle` fails on the nil target.

## 8. Task `verify:packages`

Keep the task and its place in `[tasks.test]`. Replace its one `status_item` line by these two; change nothing else:

```sh
production_deps status_item --require status_item/state --forbid gpu --forbid metal --forbid window --forbid ui --forbid overlay --forbid popup --forbid native_menu --forbid bridge --forbid text --forbid scene_paint
production_deps status_item/state --forbid gpu --forbid metal --forbid window --forbid ui --forbid overlay --forbid popup --forbid native_menu --forbid bridge --forbid text --forbid scene_paint
```

## 9. Instructions

1. Workers do not commit: port into the working tree, starting from `git show 2a3ee61:status_item/popover.odin`. Hand over that the operator records the join with `git merge --no-commit -s ours 2a3ee61` and commits this tree, so that `2a3ee61` is a parent. If that is refused, the message names `2a3ee61`.
2. Copy the model. Extend `replay/main.odin`: kinds 11-14, `MAX_KIND`, three actions, five columns (`was` from `snap`), result codes. Update the two positional `st.Route` literals in `oracle/main.odin`.
3. Write `state/popover.odin` and the `state.odin` changes of Section 4, then T2. `commit`: `open = open && popover` on update, false on attach.
4. `native.odin`: fields, kinds, selectors `togglePopover:` and `popoverAction:` in `build_class`. `install_graph` with `clicks`: menu nil, target, action, `sendActionOn:(1<<2)|(1<<4)`, saving the old mask once. Without `clicks`: only if `masked`, clear target and action and restore the mask; then `setMenu:` as today. Both host removers clear target and action if `masked`. Keep the text of the anchors that `check.py` names.
5. `popover.odin`, `#+private`: panel class (refuse an existing name, verify like `build_class`); panel and content builders called from `build_graph`; `popover_install` after commit (add new content, set frame, position only if open and `Registered`); `popover_retire`; `popover_show`, `popover_hide`, `menu_show`; the callbacks. Keep every constant of the branch. Callbacks check the thread, set the context, find the slot by identity and never read the sender's tag.
6. `popover_show`: return true at once unless `Registered`; on false the caller calls `st.dismiss`. `menu_show`: `Registered` only; retain item, menu and target across `performClick:`; afterwards send `setMenu:nil` only if the slot still has the same item and target.
7. `status_item.odin`: move `panel`, `effect`, `mask`, `masked`, `labelled` with the host. Keep the order commit, install, store, release retired parts. Leave `old.panel` on the retired graph when the popover is withdrawn, so that it is closed there.
8. `test_perform_action_native`: in click mode expect the owner's menu to be nil. `det_snapshot_ok`: the same, plus the new identities; add the new kinds to the witness lists of the fault helpers.
9. `status_item/check.py`: imports of the new files (drop the selector literal `"window"` before `FORBIDDEN_FACADE` for `popover.odin`), `click`, `press`, `dismiss` in `DECISION_PROCS`, tests of `state/popover_test.odin` counted and required, `("popover", 40, 18)` with the T1 sequence, pairs `click:10,11,14,16,20,21,22`, `press:11,12,14,16`, `dismiss:0,5,6`, random kinds 7-14, `popover.odin` in the staged native copy, K1 and K2 with anchors, and `len(jobs)` instead of 8.
10. `tests/unattended_status_item/check.py`: T3-T6 as scenarios in `status_item/popover_test.odin` with markers; `popover.odin` in the staged copy; K3. New hygiene: in `popover.odin`, `makeKeyAndOrderFront` and `activateIgnoringOtherApps` only in `popover_show`, `performClick` only in `menu_show`, each after a `.Registered` test. The stub of `test_unattended_status_item` in `tests/driver_controls/test_drivers.py` takes its marker names from the scenario tables of this check, so a new scenario needs no second list.
11. Section 8 in `mise.toml`. Add the popover to `status_item/design.md` and `tests.md`.
12. Run the type check after every edit and the safety check at the end. Then the four gate tasks, and both status item tasks once with `ODIN_CHECK_CONTROLS=1`. Report what did not run.

## 10. Implementation status and open items

- The tray host compiles with its existing field names, and the offscreen tests and lifecycle replay pass. The owner will check on-screen parity with the gauge. Whether a click on the icon reaches a key panel before it closes is also only visible there.
- The prefixes in `look_of` are words of one app in a general library. They stay because the look must not change. A `Row.style` field could replace them once the gauge sets it.
- As on the branch, a popover shows no check marks and no images on enabled rows, and does not scroll: if it is taller than the screen, its top is cut off.
- VoiceOver's press gives the primary action; the popover then needs the secondary click.
- As with NSMenu today, a host must not call `update` from a timer while a mouse button is held on a row.
- The gauge's wish for `popover_is_open` awaits the owner's decision there. Its pin is not changed here.
- Gekko gaps: none. Emaki and Bukko were not searched for duplicates.
