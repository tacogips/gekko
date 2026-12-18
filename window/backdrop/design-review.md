# Composited macOS Window Backgrounds Design Review

## Verdict

**APPROVED (`approved: true`)**

Independent review of `window/backdrop/design.md`, `window/backdrop/proofs/Backdrop.lean`, `window/backdrop/appearance.qnt`, and `.raven/window-backdrop-prove.log` against real callers, `window/`, `ime/`, `scene_paint/`, `metal/`, `text/`, pinned Odin `dev-2026-12` bindings, Lean `4.36.0`, Quint `0.35.0`, `ODIN-PACKAGES.md`, `mise.toml`, and `.riela/workflows/window-backdrop/{README.md,verify.py}` finds no remaining blocking defects. All three prior blocking issues (R1–R3) and all four non-blocking notes have been cleanly resolved across the design, Lean proofs, and Quint model, and the proof gate stamp matches the reviewed inputs.

## Scope & Reference Basis

Audited `window/backdrop/design.md`, `window/backdrop/proofs/Backdrop.lean`, `window/backdrop/appearance.qnt`, `.raven/window-backdrop-contract.json`, and `$(.raven/raven home)/window-backdrop-prove.log` against:
- `.riela/workflows/window-backdrop/{README.md,verify.py}`
- `window/{types,session,appkit,backend,classes,resident,resident_driver,frame,synthetic,fake}.odin`
- `window/{window_test,backpressure_test,resident_scenario_test}.odin`, `window/demo/main.odin`, `window/replay/main.odin`
- `ime/appkit.odin`
- `scene_paint/{paint,host}.odin`, `scene_paint/consumer/main.odin`
- `metal/{renderer.odin,shaders.metal}`, `text/{painter,composite}.odin`
- `tests/resident_window/consumer/main.odin`, `tests/imports/imports_test.odin`
- `ODIN-PACKAGES.md`, `mise.toml`, `.agents/skills/odin-package-design/{SKILL.md,scripts/{darwin_imports.py,deps.py}}`
- Pinned Odin `dev-2026-12` (`vendor/darwin/{AppKit,MetalKit,QuartzCore}`, `core/sys/darwin/ObjectiveC`), Lean `4.36.0`, Quint `0.35.0`, and `vendor/raven/cli/quint.odin`

Only `window/backdrop/design-review.md` was written in this review. No tests were run, no git commands were run, and the three stamped inputs remain untouched.

## Resolution of Prior Blocking Findings

### R1. Alpha-capable `MTKView` subclass and `ime.attach` / `NSTextInputClient` protocol conformance — Resolved
- `design.md` now specifies copying the base class's direct protocols via `class_copyProtocolList`, adopting each onto the unregistered subclass pair via `class_addProtocol` before `objc_registerClassPair`, and freeing the C list on every path (including partial failure).
- In `.Text_Client` mode, it explicitly requires a known `NSTextInputClient` protocol and verifies `class_conformsToProtocol` on both base and subclass before registration, matching `ime/appkit.odin`'s exact-class `object_getClass` + `class_conformsToProtocol` check in `slot_ptr` (lines 111–126) while inheriting the `gekko_ime_session` ivar and responder methods.
- Adoption failure disposes the unregistered pair without caching and reports `.View` failure.
- Evidence requirements explicitly mandate exercising `.Text_Client` transparent, blurred, and initial fallback views (including cached alpha-class reuse), asserting exact `object_getClass` conformance, inherited ivar, identical `acceptsFirstResponder`/`keyDown:` IMPs, and full `ime.attach`/`ime.bound_session`/`ime.detach` round-trips. Because `ime` forbids `window`, a `#+test` file under `window/` importing `../ime` is acyclic and excluded from `production_deps window`.

### R2. Appearance snapshot publication on `.Delegates` tracking failure — Resolved
- `design.md` separates content attachment (token 7 recorded immediately at `setContentView`, hierarchy/properties verified privately) from snapshot publication: `w.appearance` and `w.last_appearance` commit together as the final step of `.Delegates`, after `TrackingArea` allocation, `addTrackingArea`, `window->setDelegate`, and final validation, with no fallible work following publication.
- Every `.View` or `.Delegates` failure (including nil `TrackingArea` after token 7) leaves both live and `Result.appearance` snapshots invalid, while subsequent `.Timer`, `init`, or `front` failures retain the committed `last_appearance`.
- `window_cleanup` clears only the live `w.appearance` snapshot after `call_close` returns (before disconnecting views) and preserves `w.last_appearance` for `window_result`; `window_begin` resets both.
- `proofs/Backdrop.lean` adds `snapshot`, `published_iff`, and `trackingFailure` proving full prefix length without `.Delegates` completion yields `none`.
- `appearance.qnt` keeps `takeNext` in `phase == 1` even at `got == total(plan)` (token 7), adds `commitInstall` (`op = "commit"`, `phase = 2`, `committed = 1`), enforces `committed` invariants in `safe`, and exercises both pre-commit tracking failure and post-commit failure in `trackingFailureTest`.

### R3. Return-from-hiding trigger and `frame_deferral == .Waiting` interaction — Resolved
- `design.md` specifies registering a dedicated `windowDidChangeOcclusionState:` method on `GekkoWindowDelegate` in `window/classes.odin` using the existing `delegate_window` and `note_is_window` guards and sharing a visibility sampler (`isVisible && (occlusionState & AK.WindowOcclusionState.Visible) != 0`) with the validated `ak_health_tick`.
- The per-attempt cached visibility bit is seeded at front, reset on teardown, updated before scheduling on rising edges (coalescing repeated notifications/ticks), and marks `metrics_stale` for the next draw while ignoring falling edges for scheduling.
- Live appearance downgrade, layer replacement, and resume respect `w.frame_deferral == .Waiting`: verified native state and snapshots update immediately and `w.dirty = true` is set for scheduling only, preserving `.Waiting`, leaving `deferred_display` clear, calling neither `window_geometry_changed` nor `window_request_display`, and continuing GPU error polling—consistent with `window/session.odin` and `window/backpressure_test.odin`.

## Audit Summary by Area

| Area | Status | Findings |
| --- | --- | --- |
| Public API & caller compatibility | Pass | `Surface`, `Backdrop_Request`, `Backdrop_Fallback`, `Appearance`, `current_appearance(w: ^Window) -> Appearance`, and trailing `appearance` fields on `window.Config` and `window.Result` have zero symbol collisions in `window/` and preserve all callers across `window/`, `scene_paint/`, `window/demo/`, `window/replay/`, and `tests/resident_window/` (zero positional `Config`/`Result` literals or `size_of` assertions found). Rejecting unknown `Surface` enum values in `config_valid` covers both `run` and `run_resident`. |
| Package boundary & portability | Pass | `window/backdrop` is portable and allocation-free with no imports of `window`, `ui`, `scene_paint`, `metal`, `Foundation`, `AppKit`, `Metal`, or `QuartzCore`. Re-exporting aliases from `window` keeps the dependency graph acyclic (`window` -> `window/backdrop`). `design.md` correctly accounts for `deps.py` parent-directory matching when auditing `window/backdrop` and `darwin_imports.py .` with `#+build darwin` on `window/backdrop/consumer/main.odin`. |
| Darwin bindings & AppKit/MetalKit/QuartzCore wiring | Pass | All referenced bindings exist in pinned Odin `dev-2026-12`: `AK.WindowOcclusionState.Visible = 2` (`enum cffi.ulong`), `AK.VisualEffectView` (`NSViews.odin`), `AK.VisualEffectMaterial.WindowBackground = 12`, `AK.VisualEffectBlendingMode.BehindWindow = 0`, `AK.VisualEffectState.Active = 1`, `AK.Workspace.accessibilityDisplayShouldReduceTransparency`, `AK.Window.{isOpaque,setOpaque:,backgroundColor,setBackgroundColor:,titlebarAppearsTransparent,setTitlebarAppearsTransparent:,isVisible,occlusionState,setContentView:,alphaValue}`, `AK.Color.{clearColor,windowBackgroundColor,colorWithAlphaComponent:}`, `AK.View.{hitTest:,convertPoint:toView:,superview,wantsLayer,setWantsLayer:,layer,setAutoresizingMask:,addSubview:,removeFromSuperview}`, `CA.Layer.{isOpaque,setOpaque:,backgroundColor,setBackgroundColor:}`, and `ObjC.{class_copyProtocolList,class_addProtocol,class_conformsToProtocol,objc_getProtocol,objc_disposeClassPair}`. `window/synthetic.odin` operates via `ns.view->bounds()`, `convertPoint_toView`, and `ns.window->setContentSize`, remaining valid under the wrapper `root` view. |
| Ownership, partial unwind & teardown | Pass | Plans `[1,2,7]`, `[1,2,3,6,7]`, and `[1,2,3,4,5,6,7]` detach hierarchy edges before balancing explicit `+1` releases. Handling `window_cleanup` setting `w.native_closed = true` before `ak_close_native` avoids double-close across normal close, failed `.View`, failed `.Delegates`, and native close. Token 7 is detached only when actually acquired. Live downgrade preserves the original ownership plan and latches until the next open. |
| Arithmetic & compositing contract | Pass | Matches `scene_paint/paint.odin` line 420 (straight clear widened to `f64` and premultiplied once), `metal/renderer.odin` (`SourceAlpha`/`One`/`OneMinusSourceAlpha`), `metal/shaders.metal`, and `text/{painter,composite}.odin` (`One`/`One`/`OneMinusSourceAlpha`). Integer rational formulas and half-up UNorm8 rounding oracle (`byte`) align across `design.md` and `Backdrop.lean`. |
| Lean 4.36.0 (`proofs/Backdrop.lean`) | Pass | Implicit `Init` only, zero `sorry`, zero extra axioms. Prove log confirms: `axiom audit ok: window/backdrop/proofs/Backdrop.lean (152 declarations, 54 theorems, only propext/Classical.choice/Quot.sound)` (exit 0). Every definition and theorem named in `design.md` (`resolve`, `chrome`, `accessible`, `effect_iff`, `fallback`, `refresh`, `sticky`, `refreshSafe`, `setup`, `snapshot`, `published_iff`, `trackingFailure`, `acquire`, `unwind`, `acquired`, `popped`, `balanced`, `onceOnly`, `releaseEffect`, `repeatClose`, `reuse`, `clearBound`, `full`, `overBound`, `channelBound`, `foreground`, `byteBound`) is present and non-vacuous. |
| Quint 0.35.0 (`appearance.qnt`) | Pass | Typechecks cleanly in prove log (exit 0). All 24 input encodings (`surface + 3*reduced + 6*supported + 12*title`), `safe` invariant clauses, deterministic replay columns, and all five directed runs (`effectFailureTest`, `attachmentFailureTest`, `deniedTest`, `trackingFailureTest`, `nativeTest`) were hand-verified step-by-step with no invariant or expectation contradictions. |
| Contract stamp & verification alignment | Pass | `.raven/window-backdrop-contract.json` SHA-256 hashes match `design.md`, `proofs/Backdrop.lean`, and `appearance.qnt`. Required consumer stdout (`BACKDROP_CONSUMER_OK opaque=1 transparent=1 blurred=1 resumed=1 hit=1`), controls stdout (`BACKDROP_CONTROLS_OK`), and replay parameters (`safe`, `100`, `60`, `12345`) match `.riela/workflows/window-backdrop/verify.py`. |

## Non-Blocking Implementation Reminders

1. **`AK.WindowOcclusionState` bit test:** In pinned Odin `dev-2026-12` (`vendor/darwin/AppKit/AppKit.odin`), `WindowOcclusionState` is an `enum cffi.ulong` (`Visible = 2`), not a `bit_set`; test the bit with `(cffi.ulong(win->occlusionState()) & cffi.ulong(AK.WindowOcclusionState.Visible)) != 0`.
2. **`window/backdrop` test tags:** Ensure every `window/backdrop/*_test.odin` file carries `#+test` so `verify.py`'s `deps.py window/backdrop/consumer --forbid-tests-under window` and `mise run verify:packages` exclude test files from production source closures.
3. **Live failure inside `ak_frame_begin` / `ak_front`:** Record `window_fail(w, .View, diag)` before `orderOut(nil)` (under a per-attempt reentrancy guard) and return `.Fail` / `false` so first-failure-wins preserves `.View` and prevents reentrant delegate notifications from mutating state.
4. **Consumer environment limitation:** As specified in `design.md`, never modify macOS user accessibility settings; if Reduce Transparency is enabled on the host running `consumer/main.odin`, report the limitation explicitly and fail the blur witness rather than falsely claiming `blurred=1`.
