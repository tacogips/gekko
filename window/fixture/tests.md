# Native backing scale fixture — tests

Independent tests only; no test opens a real user window. The consumer
program is the sole real-window exercise and runs only under the
verify gate.

## Unit tests (`odin test window/fixture`)

In `fixture_test.odin`:

| Test | Coverage |
| --- | --- |
| `scalar_contract` | Lean predicates: good sample accepts; target/backing/axis/baseRev/revision/sequence/presented/coherent rejections on each site; unchanged-geometry same-revision acceptance; bounds 8192/8193; checked product against `max(u64)` scale wrap; `max(u64)` revision / `max(u32)` sequence acceptance; independent 1x sample. |
| `decode_adversarial` | f64 decoding: NaN, ±inf, -0.0, zero, negatives, fractions, 1e9 rejected for points and pixels; 8193 rejected as points but accepted as pixels (1..16384), 16385 rejected as pixels; scale 0/3/1.5/NaN rejected; coordinate signed-zero/infinity rejection with negative origins accepted; published-tuple decoding rejects fractional width and negative pixels. |
| `directed_round_trip` | Quint `roundTripTest` mirror plus `new`-after-terminal fresh owner. |
| `directed_unavailable` | Quint `unavailableTest` mirror (unavailable then verified recovery). |
| `directed_stale` | Quint `staleTest` mirror (repeated stale samples, timeout, restore exhaustion). |
| `directed_partial` | Quint `partialTest` mirror (partial setup, close effect 5). |
| `directed_conflicting_revision` | Quint `conflictingRevisionTest` mirror: 1x seen at revision 2, new sequence at revision 2 still fails, revision 3 succeeds. Independently exercises the equal-revision tuple fence. |
| `directed_same_scale` | Quint `sameScaleTest` mirror including stale-sequence retry after Ready. |
| `transition_edges` | Invalid want (0 and 3) leaves state untouched; wrong-phase ops are no-ops; cancel in Restoring is a phase rejection; fault from Seeking rolls back, from Restoring aborts. |
| `fence_refresh` | High-water refresh: equal-revision same tuple rises sequence; conflicting tuple and regression rejected unchanged; saturated `max(u32)` fence visible. |
| `rect_and_screen_selection` | Negative secondary origin placement with integral centered frame; spanning and mirrored ambiguity; oversize window; edge-touching non-intersection. |
| `gate_and_close_idempotence` | Nil fixture/window owners; safe idempotent close on a zeroed fixture; copied-fixture owner rejection; invalid-scale begin opens no lease. |
| `axis_division_oracle_sweep` | Independent division-based `axis` oracle over widths/scales/pixels including `max(u64)`; wrapped-product counterexample (`2 * max(u64)`) pinned. |
| `ready_counterexample_sweep` | ~80k-case cross product of target/backing/width/height/pixels/revision/sequence/flags against an independently re-derived oracle for `ready`/`fresh`/`restored`, with both-verdict non-vacuity counts. |
| `decode_integer_sweeps` | Every integer in [-2, 9003) for points, [-2, 17003) for f64/u64 pixels, fractions, and scales: verdict, exact return value, and zero-on-failure. |
| `decode_bitpattern_counterexamples` | One-ulp neighbours of 1/320/8192/16384/1e6, smallest subnormal, ±max finite, signed zero per component, inclusive coordinate/extent bounds, NaN bounds. |
| `rect_counterexamples` | `rect_finite` per-component -0.0/NaN/inf/bounds, `rect_equal` -0.0 pin, coincident-edge containment, floored centering (incl. negative origins), corner/edge-touch intersection, zero-size formula pin. |
| `screen_selection_counterexamples` | Nil/empty enumeration, backing-invalid and NaN-visible skips, exact fit vs one-point-wide, frame-conflict skip to next candidate, mutual-conflict rejection, unique/ambiguous/spanning containment, NaN-frame screen ignored. |
| `fence_counterexamples` | Nil fence; regression and equal-revision conflict leave full state unchanged; invalid-tuple recording rules; sequence non-rise on advance; verbatim out-of-range backing. |
| `transition_begin_precedence` | Invalid want (-1/0/3/99) beats unavailable/not-applied; unavailable beats not-applied; same-scale unavailable proceeds but same-scale setup failure rolls back; rollback fences from a non-trivial Idle state. |
| `transition_exhaustion_and_close` | Three-attempt exhaustion with last-attempt (`left == 1`) success on both legs; Held op rejections; terminal Verified/Failed exhaustion for every op except `New`; Close effects from Seeking/Held/Restoring, moved and unmoved; Held Fault/Timeout/Cancel rollback causes. |
| `transition_observe_high_water` | Rejected samples still raise fences (negative-backing sample pins `last_scale == -1`, invalid tuple, zeroed fields); same-revision conflict after a negative sighting; shown/coherent attempt consumption; per-axis pixel gating; `original` ignored outside Restoring; sequence equality boundary. |
| `name_round_trips` | All phase names distinct/non-empty; status/cause/op name-parse round-trips; exact case/whitespace-sensitive parser rejections. Complement of `replay --negative`. |
| `replay_invariant_sweep` | Deterministic LCG driving 20,000 production transitions (structured Ready/Restored prelude first): purity/determinism (re-run equality), Invalid/Phase state preservation, status-to-phase coupling, `left` ranges per phase, `last_rev >= base_rev`, fence monotonicity outside `New`, exact zero-state reset on `New`. |
| `report_mapping` | `build_report` field/validity propagation, Ready-only `captured_valid`, cleanup/verified mapping per status, full `map_status` table, `reject` nil/live behaviour. |
| `ownership_gates` | Owner through every entry point for nil fixture/window and copied fixtures; Busy for reentrant calls; Phase for inactive fixtures; direct `gate` verdicts; wrong-window rejection leaves an active lease (and a rejected close) untouched; second begin is Phase; generation exhaustion is checked Invalid with no lease/wrap. Thread verdicts branched via `main_thread()`. |
| `ownership_terminal_and_reset` | Terminal reports replayed verbatim by poll/finish/cancel/observe_draw/close; `terminalize` drops token/window/candidate and stores the final report; `reset_txn` preserves generation/self while clearing the transaction; idempotent release/stop helpers on a zeroed fixture; `install_tick` nil refusals; `screen_by_id` hit/miss/empty. |
| `allocation_failure_paths` | Counting allocator (window retained-test shape) refusing every allocation: probe proves refusal, then pure policy, fence, decode, screen, nil-owner and invalid-scale begin paths produce correct results with exactly one (probe) allocator attempt and zero successes. No arena-exhaustion assertion: `mem.Arena` falls back to its backup allocator, so an oversized arena allocation succeeds rather than refusing (the counting-allocator probe is the refusal proof). |
| `paren_predicate_trailing_clauses` | Regression for the first verify failure (dangling `&&` before `)` in `fresh`/`ready`/`rect_finite`/`rect_contains`): flips exactly the final clause of each predicate — strict sequence advance, coherence, `h` positivity/bound, bottom-edge containment — while all earlier clauses hold. |
| `axis_exhaustive_bounds` | Every point axis 1..8192 at scales 1 and 2: exact products accept (16384 accepts counted, non-vacuous), ±1 neighbours and cross-scale products reject; scale-3 spot boundary and 8193/0 rejection. |
| `decode_published_counterexamples` | Adapter tuple decoding per field: bad scale/width/height (0, negatives, fractions, 8193, −0.0, NaN, ±inf) and bad pixels (negative, 0, 16385) each reject with the zero tuple; inclusive extremes decode exactly; revision is pinned as not gated at this layer (0 and `max(u64)` pass; the caller gates zero). |
| `adapter_pure_helpers` | `obs_from_published` unpublished fallback (backing = fence `last_scale`, validity bits clear, GPU snapshot present) and `refresh_from_published` fail-closed behaviour on a zero window, including the saturated-floor short-circuit leaving state untouched. |
| `report_table_and_parse_defaults` | Exhaustive 14-status cleanup/`verified` table, Ready-only `captured_valid` over every status, and parser failure defaults (`.Idle`/`.None`/`.Init` with `ok=false`) plus zero-name parses. |
| `begin_invalid_no_effects` | Scales −1/0/3/99: `Invalid`, no lease, no generation consumed, requested scale retained in the report, token/window cleared (thread-branched). |
| `gate_precedence` | Gate ordering pins: nil window (`Owner`) beats busy/self on any thread with no mutation; busy beats copied-self in `poll` and `close`; gate verdicts beat the terminal fast path (busy terminal → `Busy`, wrong-window active terminal → `Owner`, lease/report untouched). |
| `close_active_idempotent` | Correct-window close of an active lease on a zero window: `Closed`/`Closed_Unverified`/cause `Close`, unverified, terminal with identities dropped; second and nil-window closes replay the terminal report verbatim; inactive fixture with a stored non-`None` report keeps it verbatim. |
| `allocation_failure_pure_paths_extended` | Counting failing allocator over the wider pure surface (`decode_published`, `obs_from_published`, `build_report`, `reject`, `screen_by_id`, inactive `poll`, full directed round trip): exactly one probe attempt, zero successes; with allocation re-enabled the same paths still attempt and perform zero allocations. |
| `transition_saturation_boundaries` | `max(u32)` sequence floor never wraps: stale samples exhaust seek (timeout rollback) then restore (`Restore_Failed`, undo effect) at saturation; equal-revision sample at `max(u64)` revision succeeds; `refresh_fence` advance/regression/conflict at max revision. |
| `phase_op_matrix_oracle` | 11 reachable states (both moved/unmoved variants of Seeking/Held/Restoring, unavailable outcome, Verified, moved/unmoved Failed) × 9 ops + fresh/stale state-built samples + invalid begin = 132 combos checked against an independently written validity predicate and the Quint `safe` clause (status/effect/phase coupling, `left` ranges, target/cause rules, fence monotonicity outside `New`, determinism), with all ten statuses required to occur. |
| `axis_lean_wrap_and_fresh_extremes` | Lean `axis` at scale 0 (admits exactly pixels 0, which a division oracle cannot express), wrapped-product counterexamples (`8192·2⁶¹`, `2·max(u64)`, `3·max(u64)`), scale-0 `ready`/`restored` target gating, and `fresh` at `max(u64)` revision/sequence ceilings. |
| `geometry_property_sweep` | 4,000 LCG rects: `centered_frame` size/integral-origin/floor-of-ideal properties and containment exactly when the window fits; `rect_contains` vs an explicit edge formulation; `rects_intersect` vs positive-overlap-length arithmetic over positive-size inner rects (symmetry included; zero-size intersection is pinned in `rect_counterexamples`); reflexivity/equality pins, with both-verdict counts. |
| `choose_screen_property_sweep` | 1,200 generated two-screen layouts (overlap/far/skip-first by construction): chosen screen rechecked property-by-property, first-match against an independently assembled eligibility predicate, `containing_screen` against independent container counts, both verdicts required. |
| `transition_oracle_lcg_replay` | Independent Quint oracle (`fx_qnt_*`, re-derived from `scale.qnt`/`design.md`) compared field-for-field (`Result` equality) with production `transition` on a structured prelude covering all ten statuses and six effects, a negative-backing side thread (clamped tuple recording), and a 20,000-step LCG replay with determinism re-runs. |
| `ownership_value_copy_and_aliasing` | By-value `Fixture` copy rejected as `Owner` at every entry point with both objects untouched; value-equal `Window` copy rejected by token-address identity; re-pointed copy is an independent inactive fixture (`Phase`); second active fixture bound to the other window address. |
| `allocation_failure_geometry_and_names` | Failing counting allocator over the remaining pure surface: scalar predicates at extremes, all f64 decoders, rectangle geometry, `choose_screen`/`containing_screen`, published decoding, fence refresh, `gate`/`reject`/`build_report`, and all replay name tables — correct captured verdicts with exactly one (probe) attempt and zero successes. |
| `transition_regression_replay` | Revision-regression samples the LCG cannot generate (`rev < last_rev` on both legs): attempt consumed, sequence floor still rises, recorded tuple/revision untouched; negative pixel axis recorded clamped with `tuple_valid` cleared, then a valid sample reinstalls the tuple; regressed home sample cannot verify restoration. |
| `centered_frame_fractional_and_invalid_names` | Fractional visible origins floor toward −inf (not truncation), oversize-window floor, NaN/±inf/negative/zero window sizes find no screen, NaN probe contained by none, out-of-range enum values name as `?` in all four tables, and the Quint zero state pinned field-for-field. |
| `adapter_published_ok_and_rejection_preservation` | `obs_from_published` on the production (published && decodable) path at scales 2 and 1: all publication validity bits set, sequence/screen bits clear; `reject` overrides only status/active/generation while verified/cleanup/cause/observations survive; inactive zero-report `close` synthesis keeps the stored generation and replays verbatim. |
| `allocation_failure_regression_paths` | Failing counting allocator over the four regression paths above (zero-state pin, fractional centering, invalid enum names, published-ok observation, rejection preservation, revision-regression transition): exactly one (probe) attempt, zero successes. |
| `point_pixel_boundary_regression` | Regression pin for the latest verify failures, kept separate from `decode_adversarial`: points 8191/8192 accept and 8193 rejects with zero value; pixels 8192/8193/16383/16384 accept with exact values and 16385 rejects; `axis` accepts 8192 at 1x/2x but rejects 8193 even with an exact product. |
| `zero_size_intersect_boundaries` | Companion pin for the `geometry_property_sweep` repair: zero-size rect strictly inside and zero-width/zero-height interior strips intersect by the production inequality chain; zero-size rects on any edge, coincident zero-size rects, and outside zero-size rects do not; the far-corner zero-size rect is contained but does not intersect; 1x1 overlap vs edge-touching positive rects. |
| `replay_determinism_with_regression_sample` | Begin / revision-regressed sample (seq floor rises to 9) / valid sample (seq 10 → Ready) / Finish / home sample (→ Restored) driven twice through production `transition`: field-for-field `Result` equality and input-state purity (value ownership, no aliasing) at every step, pinned statuses/phases, plus a seq-equal-to-floor sample staying `Retry`. |
| `allocation_failure_boundary_replay` | Failing counting allocator over the boundary decoders, `axis` bound, zero-size intersection, and the regressed-sample replay above: correct captured verdicts with exactly one (probe) attempt and zero successes. |
| `occlusion_visible_frame_regression` | Regression pin for the latest consumer failure (`begin(2)` Unsupported, `presented=0`): an original frame at the screen origin extending above `visibleFrame` into the menu-bar strip is not contained in `visibleFrame` but is contained by the full display frame, so `containing_screen` accepts it while a frame escaping the full frame finds none; the `choose_screen` target is contained in both frames with an integral origin; `OCCLUSION_VISIBLE`/`FULLSCREEN_MASK` bit constants pinned. The live `isVisible`-vs-occlusion half remains consumer evidence under the verify gate. |
| `diag_lifecycle_and_reset` | `begin_diag`/`sample_diag` lifecycle: `build_report` propagates both, `reject` preserves them while overriding only status/generation/active, `terminalize` stores and returns them verbatim inactive, and `reset_txn` clears both while preserving generation and self identity. |
| `native_nil_guards_and_rect_conversion` | Every literal-selector helper in `native.odin` nil-guarded to zero/nil/false (id/scalar/uint/rect helpers, `responds`, retain/release/invalidate no-ops, `presented_time`, `drawable_texture`, `texture_extent`, `attachment_texture`, `screen_number`); zero-window `snapshot_native`/`current_drawable`/`backing_size`/`set_frame` short-circuit to zero; `to_rect`/`from_rect` round-trips for negative origins, fractional sizes, and bound extremes. No ObjC object is touched. |
| `allocation_failure_diag_and_native_guards` | Failing counting allocator over the three tests above: correct captured verdicts with exactly one (probe) attempt and zero successes. |
| `replay_wire_names_exact_regression` | Regression pin for the latest verify failure (replay runner `--negative` string literals ambiguous as `quint_odin.Value`): every phase/status/cause/op name pinned to its exact Quint spelling (not just round-trip/distinct), `begin`/`pending` parse only in their own tables, `"closed"` pinned as both status and cause, effect codes 0..5, and begin-from-zero reporting wire `pending`/`seeking`. |
| `fresh_boundary_matrix_independent_oracle` | 288-combination cross-product (`base_rev`×`rev`×`changed`×`floor_seq`×`seq`, incl. `max(u64)-1`/`max(u64)`) against the Lean `fresh` clause re-derived as an independent implication oracle; `ready` must track `fresh` exactly; `seq = max(u32)+1` fresh and `seq = max(u32)` stale at the u32 ceiling; both-verdict counts required. |
| `ownership_reject_nil_and_terminal_isolation` | `reject(nil, st)` synthesises the zero report carrying only the status for all 14 `Status` values; two fixtures faked active on the same window token are independent leases — `terminalize` on one drops only its token/active/report and leaves the other's lease, token, generation and stored report untouched. |
| `directed_replay_wire_status_sequence` | Directed round-trip and stale Quint runs asserted through wire status names: `pending/ready/restoring/restored/idle` and `pending/retry/retry/restoring/retry/restore_failed`, with cause/phase wire names at the rollback and reset steps. |
| `allocation_failure_wire_fresh_and_isolation` | Failing counting allocator over the exact wire spellings, one fresh-boundary verdict per clause (changed-at-equal-revision, unchanged-at-equal-revision, u32-ceiling advance), nil-reject synthesis and terminal isolation: correct captured verdicts with exactly one (probe) attempt and zero successes. |
| `consumer_timeout_leg_budget_regression` | Regression pin for the eighth-run consumer failure (`presented=0`, first transaction `Restored cause=Timeout`): exact seek-leg budget `left` 3→2→1 over three incoherent samples into `restoring`/`timeout` rollback with a fresh restore-leg budget (`left==3`), verified `Restored` home leg, settled contrast (valid first sample → `Ready`), and two unshown samples leaving a usable last attempt (`Ready` at `left==0`). The consumer's settled-wait fix itself is consumer evidence under the verify gate. |
| `timeout_state_copy_isolation` | Value-state isolation on the timeout trace: advancing a copied `State` to timeout rollback leaves the original `Seeking` at `left==3` untouched; the original still reaches `Ready`, and re-stepping it is field-identical and pure. |
| `allocation_failure_timeout_regression` | Failing counting allocator over the timeout regression above: exact `left` 2/1 captures, timeout rollback, verified restore and settled `Ready` verdicts with exactly one (probe) attempt and zero successes. |
| `restore_leg_exhaustion_after_finish` | Restore-leg counterpart of the seek-leg timeout pin: `Finish` opens a fresh `left==3` budget (moved: `Restore_Redraw`; unmoved same-scale: `Redraw`), two invalid homes leave `left` 2 then 1, and the third aborts to `Restore_Failed`/`Failed`/`left==0` with the `Complete` cause preserved — `Undo_Release` when moved, plain `Release` when unmoved — and `New` as the only reset. |
| `restore_leg_axis_counterexamples` | Per-axis home-rejection pins on the restore leg: pixel-height-only, pixel-width-only and backing-only deviations (shown/coherent/original/revision/sequence all valid) each consume exactly one attempt / exhaust, so every `observe` axis clause is load-bearing. |
| `restore_exhaustion_copy_isolation` | Value-state isolation on the exhaustion trace: exhausting a copied `Restoring` state leaves the original at `left==3` untouched, the original still reaches `Restored`, and re-stepping it is field-identical and pure (`Result` equality). |
| `allocation_failure_restore_exhaustion` | Failing counting allocator over the moved-leg exhaustion above: exact `left` 2/1 captures and the `Restore_Failed`/`Undo_Release` verdict with exactly one (probe) attempt and zero successes. |
| `adapter_lifecycle_no_move_and_move` | Deterministic adapter lifecycle through the fake ops seam (no real window, any test thread): same-scale round trip and moved 2x round trip, ordered move/restore effects, candidate released promptly at Ready with the held witness kept by value, balanced retain/release including the screen key. |
| `adapter_retry_release_and_unmoved_restore_failure` | Wrong-pixel resolved sample burns exactly one attempt and releases its candidate (the next poll stays Pending instead of re-evaluating the stale sequence); unmoved restore-leg exhaustion ends `Restore_Failed`/unverified/`Failed`, never a fabricated verified restore. |
| `adapter_unavailable_and_partial_setup` | Unavailable recovery presentation verifies with source none and no move; partial setup (setter readback failure) refreshes fences from the bumped publication before rollback (`Setup` cause) and then verifies. |
| `adapter_begin_guards` | Manually scaled view (`autoResizeDrawable=false`, diag bit 1024) rejected at begin for same-scale and moved requests with no lease/generation/key/move and prior terminal preserved; unqueryable `autoResizeDrawable` and a mid-leg true->false flip incoherent (diag bit 64); backing-size mismatch, axis-inconsistent publication, truncated enumeration, changed-at-`max(u64)` revision, unpublished metrics, invalid-scale/generation-exhaustion and axis-validation preservation of a prior terminal report with no generation consumed and no key retained, missing/already-presented `presentedTime` capture rejection, and truncated sample enumeration incoherence. |
| `adapter_gates_deterministic` | Injected off-main `Thread` with zero effects, inactive `Phase`, copied-fixture `Owner`, `Busy`, wrong-window `Owner`, second-begin `Phase`, mismatched `install_tick`, and cancel-in-Restoring `Phase` — all executed regardless of the test runner thread. |
| `adapter_timeouts_cancel_close_and_faults` | Injected-clock seek timeout and hold expiry, cancel from Seeking/Held, held-draw invalidation, finish revalidation fault, GPU failure, superseded-candidate abandonment, vanished-screen fault, early close (Close transition to `Failed`, tick invalidated before undo, detached-window undo guard, idempotence), and latched restore-readback fault aborting unverified. |
| `restored_saved_clause_counterexamples` | Every `restored` clause load-bearing from a restoring base: saved backing (0/1/3/`max(u64)`)/width/height single flips, `frame_eq=false`, and ready-clause flips (px/py ±1, backing, presented, coherent, seq-at-floor, changed-at-equal-rev, zero `base_rev`); target-0 axis/fresh-passing gate counterexample and axis-exact target-3 gate; independent 1x base. |
| `rect_nonfinite_equality_and_containment_counterexamples` | Raw f64 formula pins with non-finite components (`rect_finite` remains the production gate): NaN rect unequal to itself, infinite rect self-equal, NaN/infinite inner and outer containment (incl. `-inf + inf` NaN right edge), NaN/infinite-width intersection, NaN `centered_frame` origin propagation. |
| `replay_interleaved_traces_and_result_copy_isolation` | Two solo production replays (round trip effects `Move_Redraw/None/Restore_Redraw/Release`; begin/regressed-sample/Ready) re-run interleaved step-for-step with exact `Result` equality and input purity at every step; mutating a copied terminal `Result` leaves the original field-identical. |
| `ownership_install_tick_rebind_and_busy` | Pre-seeded timer identity exercises `install_tick`'s idempotent rebind without a real timer: copied fixture, busy, and other-window tick binding refuse with no field changes; same-window rebind sets self/window and updates only cb/user datum, twice, with no native effects. |
| `allocation_failure_restored_rect_replay_tick` | Failing counting allocator over the restored clause flips (incl. target-0), non-finite rect verdicts, replay-to-Ready, and the `install_tick` copied/busy/mismatched/rebind gates: correct captured verdicts with exactly one (probe) attempt and zero successes. |
| `moved_draw_extent_publication_order_regression` | Regression pin for the eleventh-run adapter failures, inline in both directions instead of trusting the helper order: a moved-scale (2x) draw against the stale 320x180 texture extent is not retained and burns no seek attempt (`Pending`, `left==3`); after publishing the 2x tuple/extent before the draw, the same sequence is retained, reaches `Ready` (candidate released), and the moved round trip restores verified with balanced retains. |
| `begin_validation_preservation_matrix` | Every pre-lease `begin` failure branch (unqueryable auto-size, manually scaled `autoResizeDrawable=false` at same scale and with a required move, backing-size mismatch, axis-inconsistent publication, truncated enumeration, changed-at-`max(u64)` revision, unpublished metrics, invalid scales 3/0, generation exhaustion) preserves a seeded prior terminal `Restored` report with no generation consumed, no key retained, no lease and no frame set; a by-value copied fixture is `Owner` with both objects untouched, after which the original still begins at generation 42. |
| `cross_decoder_axis_consistency_sweep` | Cross-decoder numerical consistency: at twelve point boundaries (1..8192) the point, pixel and scale f64 decoders agree with `axis` exactly (24 accepted combinations), one-ulp-below and half-step fractions reject with zero, off-by-one pixels decode but break `axis` (16385 rejects), pixel-only values 8193/16383/16384 decode as pixels but not points, and NaN/±inf/−0.0/zero/negative/fraction inputs reject with zero in all three decoders. |
| `restore_leg_revision_regression_replay` | Restore-leg counterpart of `transition_regression_replay`: a home sample regressed to revision 1 after `Finish` (last_rev 2) consumes one restore attempt and raises the sequence floor without touching `last_rev` or the recorded tuple, the next home sample at revision 3 verifies `Restored`, input-state purity holds at every step, wire names are pinned, and the whole trace replays field-identically. |
| `allocation_failure_begin_preservation_and_cross_decode` | Failing counting allocator over the invalid-scale, axis-inconsistent, auto-size and manually-scaled `begin` failures (prior terminal report preserved, `begin_diag==210` on the axis branch, diag bit 1024 on the manual-scaling branch), the cross-decoder accept/reject pair, and replay-to-Ready: correct captured verdicts with exactly one (probe) attempt and zero successes. |
| `policy_reverse_direction_2x_to_1x_to_2x` | Reverse direction at the policy level, starting from a 2x original (unlike the 1x Quint zero state): `Begin(1)` moves/seeks, the exact 1x sample (320x180) reaches `Ready`, `Finish` opens the restore leg at revision 2 targeting 2x, and the exact 2x home sample (640x360, `original=true`) verifies `Restored`/`Release`; the scalar `ready`/`restored` predicates agree on both legs. |
| `adapter_reverse_direction_2x_to_1x_to_2x` | Reverse direction through the fake ops seam (`fw_setup_2x`): begin moves to the 1x screen (move recorded before redraw), Ready at exact 320x180 with the candidate released promptly, finish restores the 2x frame, and the 640x360 home sample verifies `Restored` with balanced retains and one key release. |
| `adapter_wrong_pixel_h_seek_and_restore` | Published pixel height one short (179 vs candidate 180) consumes exactly one attempt and releases the candidate on the seek leg and again on the restore leg; the exact-height sample then verifies `Restored`. |
| `adapter_changed_origin_and_screen` | Changed origin x on seek and y on restore are incoherent (diag bit 256) through the adapter; changed screen id with both screens still attached is incoherent on seek and restore (diag bit 128) and never a vanished-screen fault; exact origin/screen samples then verify. |
| `adapter_repeated_stale_revision_and_sequence` | Repeated stale samples across `observe_draw`+`poll`: two draws still at the entry revision on a changed moved leg retry twice (`left` 2 then 1) before a fresh-revision draw reaches `Ready`; a redrawn candidate reusing the consumed sequence retries again before the next sequence reaches `Ready`; candidates are released on every retry. |
| `axis_scale_zero_exhaustive_and_coord_extent_bounds` | Numerical gaps the division oracle cannot express: Lean `axis` at scale 0 over every n in 0..8194 (accepts exactly 1..8192 at pixels 0, never at pixels 1 or 16384); `decode_coord` over every integer in [-1000002, 1000002] plus half-step fractions inside/past the inclusive ±1000000 bound; `decode_extent` inclusive half-scale bound, zero/negative bounds, infinite bound against finite and infinite extents, largest-finite extent; positive-zero finiteness pins. |
| `centered_frame_integer_oracle_sweep` | Independent integer floor-division oracle for `centered_frame` over 16,128 small-integer combinations (negative and positive visible origins, odd/even and oversize window sizes): origin equals visible origin plus `floor((visible_size - window_size)/2)` per axis by integer arithmetic, size preserved. |
| `transition_negative_single_axis_replay` | Single-negative-axis replay gaps (earlier pins set backing and px negative together): negative px alone and negative py alone on the seek leg each consume one attempt, raise fences, record the clamped tuple with `tuple_valid` cleared, and recover to `Ready` at the same revision and next sequence; a negative-px home sample on the restore leg burns one restore attempt before the exact home sample verifies `Restored`; the seek trace replays field-identically. |
| `ownership_inactive_token_and_nil_self_gates` | Gate semantics not previously pinned: an inactive fixture's stored token is not consulted (mismatched token passes `gate`, `poll` rejects `Phase` with token and world untouched); a nil-self active fixture skips the self check but still passes/fails on token match/mismatch (`Owner`); out-of-range policy statuses (99, -1) map to adapter `None` via `map_status`. |
| `allocation_failure_axis_zero_centered_and_negative_axis` | Failing counting allocator over the new paths: scale-0 axis verdicts, coordinate/extent bounds, the negative-origin odd-difference `centered_frame` case, the negative-px retry-to-Ready replay, and inactive-token gate verdicts — correct captured results with exactly one (probe) attempt and zero successes. |

Test discovery: `fixture_test.odin` carries the `#+test` file tag and
every test procedure carries `@(test)`, matching the sibling `window`
test packages, so `odin test window/fixture` discovers all 95 tests
and normal (non-test) builds exclude the file.

## Differential vectors (controls)

`controls.py` runs the pinned Lean and pinned odin (both resolved
by `mise which <tool>` in the checkout root and invoked by
absolute path directly, never the ambient elan shim and never a
nested `mise exec` in the staged tree) with
`--run window/fixture/proofs/Fixture.lean`
(42 unique rows, both verdicts in each of fresh/ready/restored),
feeds only the 14 input columns to `window/fixture/vectors`, and
requires exact agreement with the production `policy` procedures by
key. Three single-site mutations are applied separately to an isolated
staged copy — pixel equality (`pixels == n * scale`), saved frame
equality (`ready(s) && frame_eq &&`), strict sequence freshness
(`s.floor_seq < s.seq`) — each must compile, exit 0, and
produce exactly the pinned mismatch-key set computed from the Lean
oracle under the mutated predicate (non-empty, pairwise distinct).
Each mutant must additionally make `replay --directed` reject (build
exit 0, run exit nonzero without crashing), proving the mutated
predicates are wired into `policy.transition`/`observe` rather than
dead code beside it.
The staged policy is then restored byte-for-byte and must pass clean
again; original inputs are hashed before/after and must be unchanged.
`FIXTURE_CONTROLS_OK` prints once only after every check.

## Quint replay

`window/fixture/replay` is the Raven runner for
`raven quint test window/fixture/scale.qnt safe 100 60 12345`. The
typed ITF driver decodes `act`, `s`, `before`, `status` and `effect`
with exact fields and ranges, drives production `policy.transition`
from `act` alone, and compares before/every Quint field of
`s`/`status`/`effect` at initialization and every step. `--directed`
transcribes the six directed Quint runs; `--negative` proves a missing
`px` field fails decoding closed and a mutated status is detected by
the comparator. A failing trace and seed are preserved by the runner's
diagnostics (`step`/`action`/`field` lines) in the verify log.

## Consumer (verify gate only)

`odin run window/fixture/consumer` at `-o:none` and `-o:speed` must
print one record per requested scale plus
`FIXTURE_CONSUMER_OK presented=N restored=1` (N≥1) with real presented
evidence: the actual scale always presented, the other scale either
presented or explicitly unavailable with verified recovery, both
transactions verified-restored, orderly close and settled GPU.

## Verification status

No executable check was run in this test step, so every
result above is pending the separate Riela verify step, whose complete
log is `.raven/window-fixture-verify.log`. An earlier completed
verify run (the ninth run) shows Lean prove, Quint check,
the `deps.py` consumer closure, `odin test window/fixture` (65
tests) and `odin test window` (224 tests) at `-o:none` and
`-o:speed`, both consumer runs (`FIXTURE_CONSUMER_OK presented=1
restored=1`, second scale correctly `Unavailable`), and the Quint
replay (`safe`, 100 traces) all at exit 0; only `controls.py` failed
(exit 1) at its first step, because its staged tree resolved the
ambient elan `lean` shim (`no default toolchain configured`) instead
of the pinned toolchain. The implement-step repair (pinned `lean`/
`odin` resolved via `mise which` in the checkout root and invoked by
absolute path, no nested `mise exec`) is recorded as the tenth retry
correction in `implementation.md`; its full-gate result is pending
the next verify run. In the seventh run the replay
runner did not compile because bare string literals in its
`--negative` record were ambiguous conversions to the
`quint_odin.Value` union (both `string` and distinct `Big_Int`
variants). The repair — explicit `string("begin")` /
`string("pending")` typed conversions in `replay/main.odin` — is
recorded in `implementation.md`, along with the earlier consumer
`begin(2)` Unsupported repair it supersedes (occlusion and
visible-frame-containment coherence conditions removed as
design-inconsistent, `activate = true` in the disposable consumer,
and `begin_diag`/`sample_diag` report fields pinned by
`report_mapping`). An earlier completed run had shown
`odin test window/fixture -vet -o:none` running 49 tests with exactly
2 failures (exit 1): `decode_adversarial` ("bad pixel axis rejected")
and `geometry_property_sweep` ("geometry predicates disagree with
independent formulations"). Both were test-only oracle defects,
repaired here: 8193 is a valid pixel axis (1..16384) so it is now
asserted accepted for pixels and rejected for points, and the
geometry sweep now generates positive inner sizes (1..500) because
the positive-overlap formulation equals `rects_intersect` only for
positive-area rects (zero-size behaviour stays pinned in
`rect_counterexamples`). The test step then added the four separate
regression/purity pins (`point_pixel_boundary_regression`,
`zero_size_intersect_boundaries`,
`replay_determinism_with_regression_sample`,
`allocation_failure_boundary_replay`, bringing the total to 53) so the
two repaired distinctions cannot regress silently. Earlier failures
(compile errors, the `deps.py` consumer-build gate, and the
`allocation_failure_paths` arena-exhaustion assertion) were likewise
repaired and covered by `paren_predicate_trailing_clauses` and the
rows above. This test step then added four more pins (bringing the
total to 57): `occlusion_visible_frame_regression` and
`diag_lifecycle_and_reset` for the consumer `begin(2)` Unsupported
failure and its new diagnostic evidence, `native_nil_guards_and_rect_conversion`
for the previously untested nil-guarded native helpers and rect
conversion, and `allocation_failure_diag_and_native_guards` repeating
those paths under total allocation failure. No test has re-run
since these repairs. This test step then added five more tests (62 total): `replay_wire_names_exact_regression` and `directed_replay_wire_status_sequence` pinning the exact Quint wire spellings behind the replay-runner's latest compile failure, `fresh_boundary_matrix_independent_oracle` for the `fresh` clause boundary matrix, `ownership_reject_nil_and_terminal_isolation` for nil-reject synthesis and same-token lease isolation, and `allocation_failure_wire_fresh_and_isolation` repeating those paths under total allocation failure. This test step then added three more tests (65 total) for the eighth-run consumer timeout: `consumer_timeout_leg_budget_regression` pinning the exact three-sample seek-leg budget behind `Restored cause=Timeout`, `timeout_state_copy_isolation` for value-state purity on that trace, and `allocation_failure_timeout_regression` repeating it under total allocation failure. This test step then added four more tests (69 total) closing the restore-leg gap left by that seek-leg pin: `restore_leg_exhaustion_after_finish` (moved `Undo_Release` vs unmoved `Release` on restore exhaustion, `Complete` cause preserved, `New`-only reset), `restore_leg_axis_counterexamples` (single-axis home rejections), `restore_exhaustion_copy_isolation` (value-copy isolation and purity on the exhaustion trace), and `allocation_failure_restore_exhaustion` repeating the moved-leg exhaustion under total allocation failure. No production code was changed in this step; the consumer settled-wait and `controls.py` pinned-toolchain repairs are implement-step evidence. This test step then added five more tests (80 total) closing the remaining clause-level gaps: `restored_saved_clause_counterexamples` and `rect_nonfinite_equality_and_containment_counterexamples` for single-clause and non-finite numerical counterexamples, `replay_interleaved_traces_and_result_copy_isolation` for interleaved replay and `Result` copy isolation, `ownership_install_tick_rebind_and_busy` for tick rebind ownership gates, and `allocation_failure_restored_rect_replay_tick` repeating those paths under total allocation failure. The most recent completed verify run on disk is the eleventh run (`.raven/window-fixture-verify.log`): Lean prove, Quint check and the `deps.py` consumer closure exit 0, then `odin test window/fixture -vet -o:none` exits 1 with 3 of 80 tests failing — the moved-scale adapter lifecycle, the unmoved-restore-failure test, and the vanished-restore-readback test — all cascading from the fake draw helper publishing the live tuple/extent only after `observe_draw`. This test step added five more tests (85 total) pinning that failure and the accompanying `begin` hardening independently of the helper: `moved_draw_extent_publication_order_regression` (stale-extent rejection burns no attempt; publication-before-draw reaches `Ready` and restores verified), `begin_validation_preservation_matrix` (all eight pre-lease failure branches plus generation exhaustion preserve a prior terminal report with no generation/key/lease consumed, copied-fixture `Owner` isolation, original still begins), `cross_decoder_axis_consistency_sweep`, `restore_leg_revision_regression_replay`, and `allocation_failure_begin_preservation_and_cross_decode`. No executable checks were run in this step and no production, policy, design, proof, or Quint code was changed, so the eleventh run predates these tests and every executable result remains pending the next verify run. Pass/fail for all checks (`deps.py`,
`odin test` at `-vet -o:none` and `-o:speed`, consumer builds/runs,
Quint replay, `controls.py`) is decided by the next verify run, not
by this document. Reproduce with the verify gate in
`.riela/workflows/window-fixture/verify.py`; its log and exit status
under `.raven/` are the evidence. This test step then added five more
tests (95 total) closing the remaining numerical, replay, ownership
and allocation gaps: `axis_scale_zero_exhaustive_and_coord_extent_bounds`
(scale-0 `axis` exhaustion the division oracle cannot express, full
`decode_coord` bound sweep, `decode_extent` infinite/zero-bound pins),
`centered_frame_integer_oracle_sweep` (16,128-case integer
floor-division oracle), `transition_negative_single_axis_replay`
(negative px/py alone on both legs with same-revision recovery),
`ownership_inactive_token_and_nil_self_gates` (inactive token ignored,
nil-self gate allowance, out-of-range `map_status`), and
`allocation_failure_axis_zero_centered_and_negative_axis` repeating
those paths under total allocation failure. No production, policy,
design, proof, or Quint code was changed in this step; no executable
checks were run, so all results remain pending the next verify run.

## Not covered here

Native coherence, presentation attribution, frame equality against a
live display, screen disappearance, and early-close undo are adapter
obligations exercised deterministically through the package-private
fake ops seam (`adapter_*` tests above, which inject the main-thread
verdict and monotonic clock so they execute on any test runner thread)
and, against a real display, by the consumer run under the verify
gate; the Lean/Quint models do not claim them. The fake-op results are
adapter evidence only and do not substitute for the consumer's live
presented evidence.
