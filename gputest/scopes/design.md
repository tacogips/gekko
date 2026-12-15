# Diagnostic targets and synchronous command borrows

This is an additive design for the current Darwin checkout. The original design, tests and review records remain in force. The implementation belongs in gputest. Keep its gpu, private metal and lifecycle dependencies, the import-free lifecycle package, and the separate replay driver using lifecycle and pinned Raven quint-odin. Keep native calls out of the importing consumer. No application types, dependencies, callbacks with application-specific results, production changes or build changes are needed.

## Public surface

```odin
// Append Memoryless to Diagnostic_Kind. Keep MSAA4 and every attachment variant.
make_diagnostic_pass(f: ^Fixture, d: ^Diagnostic_Pass, size: [2]int, kind: Diagnostic_Kind) -> Status
diagnostic_target(d: ^Diagnostic_Pass) -> ^gpu.Target
with_absent_quad_pipeline(f: ^Fixture, k: ^Command, cb: proc(user: rawptr), user: rawptr) -> Status
with_completed_command(k: ^Command, cb: proc(cmd: ^gpu.Command, user: rawptr), user: rawptr) -> Status
```

Append Unsupported to lifecycle.Status (13) and Outcome (9), retaining the Status alias and all old values. Limit this outcome to diagnostic capability refusal. Keep Storage unchanged. Each new scope returns admission and cleanup status. On success it calls exactly once, synchronously, including with nil user. The caller records invocation and validation results separately in its own context. No callback or context is stored beyond return. Keep implementation helpers and injection controls private. No new Odin heap or temporary allocation is required for these borrows.

## Diagnostic acquisition and lifetime

In fixture.odin retain the current .MSAA4 path through new_texture and add .Memoryless. Preserve .Missing's extent exception, .RGBA, .Sample_Only, .BGRA, .Resolve, .Color1, .Level, .Slice, .Depth_Plane, .Width, .Height, .Array_Length, .Depth, .Stencil and .Matching_Size, including attachment mutations. Check kind and axis_ok on both axes (1 through 16384 for textured diagnostics) before conversion, capability queries or faults. Use the existing Make_Diag dry run, including its generation exhaustion check before the supplied outcome. Do not allocate a readback buffer.

| Kind | BGRA8Unorm, render-target usage, no mip chain | Attachment zero load / store |
|---|---|---|
| .MSAA4 | private 2D multisample, 4 samples | Load / Store |
| .Memoryless | memoryless 2D, 1 sample | DontCare / DontCare |

For .MSAA4 and .Memoryless apply these steps in order.

1. Supply .Bad_Input for invalid kind or extent to the existing dry_run. Resolve identity, reservation, source phase, generation exhaustion, then argument outcome. Thus .Overflow wins over invalid size at exhaustion. No capability query or acquisition fault runs on refusal.
2. A nil device yields .Unavailable without dispatch. Otherwise use exactly `f.renderer.device->supportsTextureSampleCount(4)` for .MSAA4 and `f.renderer.device->supportsFamily(.Apple1)` for .Memoryless. These are the Boolean selectors in dev-2026-12 vendor:darwin/Metal/MTLDevice.odin and SDK MTLDevice.h. Apple1 is the Apple family baseline (1001 in Metal.odin), with memoryless storage on macOS 11+ (MTLResource.h). Only false yields .Unsupported. A private test flag can force false at this step without consuming counters. Apply refusal through Make_Diag with zero effects. Leave all other kinds on their existing paths.
3. Only on success allow the early descriptor fault, texture descriptor and texture acquisition, late pass descriptor fault or creation, retain, then attachment lookup and post-retain fault. Each failure yields .Unavailable. Test a pending fault across capability refusal and retry. Report device, kind, size, capability result or unqueried state, status and failing stage. Both statuses fail real verification without fallback or skip.

Acquire into locals inside short pools. Own the new texture at +1 and retain the autoreleased pass descriptor once. Validate creation of the texture descriptor, texture, pass descriptor and required attachment before use. Configure the attachment with the actual texture. Never open an encoder with these diagnostics. Publish fields, generation and one child only after complete success via transition. Map any acquisition failure to .Unavailable. Release any retained descriptor then drop any owned texture on failure, counting each real acquisition and release once. Leave d, children and next_gen unchanged. Preserve the early descriptor fault and add private faults after texture creation and after descriptor retention to exercise both partial rollback paths. Normal release clears both resources, supports repeated cleanup and permits reacquisition with a fresh generation.

Add Diag_Target as a read-only transition over F and D alone. Represent target presence explicitly in D, set from a make input distinguishing .Missing, clear on release, and cross-check against actual texture presence. Require live bound owners, correct self addresses and creating threads, a valid parent link, matching expected child and fixture generations, d.fixture_gen == f.gen and nonzero allocated generations below next_gen. Reject invalid identity as .Owner and inactive or absent target as .Phase internally. Return nil on any failure including nil, unbound, copied, released or missing owners. No native dispatch or retain. Return the owned texture for every textured kind. It is borrowed only while D is live and unchanged. Do not cache across release or reuse. Keep diagnostic_pass recording-only, expiring on the next owner mutation, including observe entry. Never take that descriptor into or during observation.

## Scope admission and restoration

Extend lifecycle/lifecycle.odin and lifecycle.qnt together. Add fixture fields scope (None, Absent, Completed_Borrow), scope_cmd_gen (zero outside), and observing_count. Increment and decrement the count on accepted Observe_Enter and actual Observe_Exit respectively, including exits reporting .Observation. This prevents a sibling's already active observer from being stranded by new scope entry. Preserve independent ordinary observations. The designated generation is fixture-local and unique. No global owner table or shared callback slot.

Validate the supplied owner before following links, including the parent and pinned color before constructing records. Check nonnil bound self and current thread on each live object, k.fixture == f, k.color.fixture == f, actual command and color texture present, k.fixture_gen == c.fixture_gen == f.gen, k.color_gen == c.gen and c.pin_cmd_gen == k.gen. Check expected generations and allocated ranges on both entry and exit. Use independent saved entry bindings for deferred exit. A pointer to reused original storage denotes the current owner. Never use a self-comparison of a copied generation as the only check.

### Ordered guards shared by wrappers, Odin and Quint

Apply the following rules in order. Each refusal returns zero effects and leaves all records unchanged. Preserve existing public nil conventions, including .Ok for nil color or diagnostic release, .Owner for nil scope owners or nil public diagnostic_pass arguments and nil for invalid pointer-only results. Check supplied addresses and threads locally before following live links. At transition entry a missing required record or explicit identity_mismatch gives .Owner. A nil K in the internal Diag_Pass operation is a phase case below.

1. Short-circuit inactive slots before parent-generation or scope reads. After local owner checks, Release_Color and Release_Diag on inactive slots and Discard or Close on empty K return .Ok, even with stale expected generations. Other command operations on unbound or empty K, including both scope entries and exits, return .Phase. Begin is a constructor. Diag_Target on inactive D returns .Phase. For public diagnostic_pass preserve its early .Phase for unbound D or K or released D before checking bound identities. Internally Diag_Pass returns .Phase for !d.live, nil K or empty K before binding or reservation checks. Never follow a released owner's former links. The bounded model supplies F independently even for these no-ops.
2. Validate applicable expected generations and live links (.Owner on mismatch). For Diag_Pass check D and F generations, same fixture address and `k.fixture_gen == f.gen` before the reservation. For nonempty command operations routed through transition_command include the reciprocal color checks above. For constructors keep current identity and parent checks, including Begin's color binding. For bound command operations and live D reads, inactive F gives .Phase after binding checks and before scope checks, including synthetic guard probes.
3. With a reservation, Init on live F, Destroy, live releases, Make_Color, Make_Diag and Begin return .Busy even on occupied slots, inactive begin color, bad arguments or exhaustion after valid identity. Diag_Pass with live D and nonempty K returns .Busy before checking Recording. Every nonempty command operation including either scope entry returns .Busy regardless of phase, callback or readiness, except the exits and observer pair below. Without a reservation retain existing checks, including .Phase on live Init, occupied constructors or inactive begin color.
4. For either scope exit, no reservation gives .Phase. Wrong kind or different valid K generation gives .Busy. Matching Absent_Exit with nonzero observing_count or Observing K gives .Busy. Any other inadmissible source phase or inactive F gives .Phase. Only a matching eligible exit clears both scope fields. Under Absent the designated Observe_Enter and Observe_Exit use normal phase checks, so nested Observe_Enter while Observing gives .Phase even with nil callback. Sibling observation or either observer operation under Completed_Borrow gives .Busy.
5. For unreserved scope entry require live F and Recording for Absent or Completed for Completed_Borrow. Absent also requires gpu.ready, including a present pipeline. Any failed source condition gives .Phase, then outstanding observing_count gives .Busy, then nil callback gives .Bad_Input. Do not check readiness for observation or exit. Reject before fault counters, native work, observer registration, allocation or callbacks.

| Transition | Required state and effect |
|---|---|
| absent_enter | Healthy renderer, Recording K. Reserve Absent for K. Save only f.renderer.pipeline locally, install deferred restoration, set that field to nil and call cb(user). Ownership stays with F. |
| observe_enter / observe_exit under Absent | Only designated K. Apply existing setup, proxy, counts, imbalance, fault and callback rules unchanged. Setup failure leaves Recording. Exit yields Recording or Discard_Required. Keep the outer reservation. |
| absent_exit | Matching reservation and K, no active observer, Recording or Discard_Required. Restore the exact saved pipeline before clearing the reservation. Preserve the resulting command phase. |
| completed_enter | Completed K from successful wait, still pinned. Reserve Completed_Borrow and keep phase Completed. Pass the real retained k.cmd to cb(cmd,user) solely for synchronous read-only validation. |
| completed_exit | Matching reservation and Completed K. End the loan and clear reservation. Preserve staging, consumption, timings, pins and phase. |

Use transition on real records once per accepted boundary. Dry runs touch copies only. Require the matching scope kind and generation on exit, reject unmatched, premature, wrong-command or duplicate exits without effects. Use defer around invocation so early callback return, failed validation and observation setup or unwind errors all restore the owner. Always restore the saved pipeline even on internal exit failure, surface a failed exit and never report successful cleanup in that case. No pipeline release, replacement, renderer reinitialization or additional command retain. A completed borrow expires by contract on return. A raw pointer cannot be physically revoked. Prohibit escape, retention, encoding, registration, submission, waiting, direct mutation and asynchronous use. handle remains nil throughout Completed, including inside the callback. Never carry a recording handle through commit.

Enforce the reservation in the shared transition before effectful paths, including sibling commands and child construction or release. Permit read-only renderer, target, diagnostic_target and native count inspection, and only the designated observer pair under Absent and the matching private exit. Block other command loans, descriptor setup, begin, open/end, stage, commit, wait, take, discard, close, destruction, reinit and nested scopes. Pointer-only blocked access returns nil. Interval is blocked with .Busy and gpu_interval returns (0, 0, false). Keep memory as a read-only sample. After the existing renderer validation, read_upload_rgba8 (invalid renderer gives .Owner) and device_name (propagate Renderer status) explicitly check scope and return .Busy or ("", .Busy) before arguments, fault.output, allocation, Metal or copies. Preserve clear_sync's first check for nonfinite clear (.Bad_Input even with bad owner or reservation). Finite clear delegates to Begin, so bad identity gives .Owner and a valid active fixture gives .Busy. Exercise these overlapping cases in both scopes with unchanged destinations and fault counters.

Keep the stable renderer address readable for gpu.ready. Callers must quiesce independent raw borrowers and external encoders before entry and never mutate through a borrowed renderer. No lock spans callbacks, native forwards or waits. Ordinary owners are single-writer and thread-affine. Preserve observer locking and proxy retirement. Independent fixtures can run simultaneously.

## Acceptance on real Metal

Use {800, 600} for all new full-size validation paths. Require a real healthy fixture and valid matching color. Fail with the specific cause on any missing prerequisite. Check invocation separately from callback assertions and scope status. The importing gputest/consumer uses gpu.check_overlay as its independent validation oracle. The coordinator performs the following application assertions during migration without importing application policy into gputest.

1. Inspect the actual texture format, dimensions, usage, type, storage, sample count, attachment identity and both actions in native tests. Check descriptor identity only during Recording. Use diagnostic_target directly for MSAA4 and require gpu.check_overlay == .Invalid_Target. For memoryless, acquire D before observe and borrow diagnostic_target inside the rejection callback with its proxy command. Require .Unavailable from check_overlay, zero opens and ends, no submission and unchanged pins. Discard, then begin a separate recording command and borrow afresh for direct empty-Work preflight. Assert rejection even with no work. Discard every rejected command before releasing D. Require nonnil targets independently so nil cannot satisfy a negative oracle.
2. Begin while ready and verify .None on valid color before hiding the pipeline. Inside require !gpu.ready, unchanged device and queue, and successful observe invocation for designated K using valid color. Require .Unavailable from check_overlay. At integration require Metal_Failed, Prepared, unchanged pins and zero opens/ends. A failed init or pass hook cannot witness this branch. After return verify exact pipeline identity, gpu.ready and .None using a freshly acquired handle and valid color (proves NotEnqueued). Discard. Repeat with early return, observer setup failure, false callback with zero opens and instrumentation failure. Preserve Discard_Required on fault, then discard.
3. Commit and wait successfully. Assert handle nil before, during and after the completed loan. Verify real pointer identity in-package and .Already_Submitted via check_overlay using valid full-size color. At integration pass the command only to view_encode with a valid prepared token and full-size target. Require one invocation, scope .Ok, Wrong_State, unchanged Prepared token and pins. Close after return, then discard the token. Also exercise staged and already consumed completions, retry after Pending, and denial after GPU_Error and close.

For each boundary test nil and copied owners, stale child and parent generations, equal-generation foreign fixtures, wrong thread, broken pins and wrong phases. Include overlapping faults to pin precedence (wrong owner plus nil callback, reentry plus absent pipeline, absent plus nil, wrong phase plus nil, invalid extent plus capability failure). Test same and sibling reentry, premature close/take/discard, sibling observe and new child attempts. Snapshot owners, counters, fault plans and callback counts before refusals. Require zero changes and verify pending faults still fire on eligible retry. Inject verified incapability, texture failure, early and late descriptor failures and post-retain failure for both kinds. Check exact native deltas, retry, repeated release, generation exhaustion, invalid axes and boundary preflight without huge allocations. Finish with balanced native resources, zero live observer blocks, children and pins. Use synchronized worker handoffs with the owner paused and joined before mutation resumes. Exercise simultaneous independent fixtures with separate pools and contexts. Never race unsynchronized writes.

## Lifecycle and trace schema

Append these Op values in order after Close. Use the exact strings for OP_NAMES, Quint, ITF and guard rows.

| Odin Op | Code | Wire name | Records and expected generations |
|---|---|---|---|
| Diag_Target | 23 | diag_target | F,D only, ignore slot, D.gen and F.gen |
| Absent_Enter | 24 | absent_enter | F,K and pinned C, K.gen and F.gen |
| Absent_Exit | 25 | absent_exit | same command routing |
| Completed_Enter | 26 | completed_enter | same command routing |
| Completed_Exit | 27 | completed_exit | same command routing |

Use lc.Scope (enum u8, None = 0, Absent = 1, Completed_Borrow = 2) separately from the private observer Scope. Extend the exact ITF field sets with the identical names below. Encode u64 and Scope as Quint int with checked unsigned ranges and enum bounds in replay. Use Quint bool for Odin bool. All additions initialize to zero or false in initial, f0, d0 and startA.

| Odin / Quint record | Added fields |
|---|---|
| Fixture / F | scope: Scope, scope_cmd_gen: u64, observing_count: u64 |
| Diag / D | has_target: bool |
| Input / A | has_target: bool, pipeline_absent: bool, callback_nil: bool |

Make_Diag copies has_target only on success (false for .Missing, true for every textured kind). Release_Diag clears it. Absent_Enter receives pipeline_absent = !gpu.ready(&f.renderer) for source eligibility, including any missing readiness component. Both new entries receive callback_nil. These inputs are false when unused. Keep cbok for Observe_Exit and existing observer setup outcomes. Set scope_cmd_gen to k.gen on admission and zero on matching exit. Extend mkGood, directed constructors and random choices to cover each relevant Boolean value. Keep egen, epgen, imm and the existing slot and color conventions. Reject missing, extra or mistyped fields even on start.

Map Outcome.Unsupported (9) to Status.Unsupported (13) only at Make_Diag's outcome step. Include 9 only in make_diag's outSet, preserving prior choices. For any other op carrying 9, reject the malformed combination with .Bad_Input and zero effects immediately after the common F and identity_mismatch checks, before operation dispatch, including for Wait and operations otherwise ignoring outcome. Mirror in Quint trans and test directly in lifecycle. No wrapper emits this combination.

## Lean guard rows

After the unchanged ROW output, Readback.lean main emits one UTF-8 LF-terminated line per guard case. The following header illustrates column order only. Emit the literal GUARD prefix on every row, with single tabs, no header, canonical unsigned decimal integers and 0/1 bits.

```text
GUARD	op	phase	scope	probe	status	after_scope	after_scope_cmd_gen	after_phase	after_pin	after_consumed
```

Generate the ordered Cartesian product of the five new wire names above followed by close, observe_enter, observe_exit, then phase 0..8, scope 0..2 and probe 0..12 (2,808 distinct keys). check.py independently generates and checks the exact key sequence and widths, saves only GUARD lines to guards.tsv and records its hash and row count. Keep ROW parsing and keys.tsv unchanged.

Each key builds fresh transition records. Use live F gen 1, next_gen 6, live shared C gen 2, live textured D gen 3, K gen 4 in the given phase, fixture generations 1, color index 0, color generation 2 and pin 4. Empty K retains gen 4 but clears its bindings, index to -1 and pin to zero. Set consumed only in Completed, staged false, children to the live child count, observing_count to 1 only in Observing, designation 0 for None and 4 otherwise. Use current expected generations, Success, callback_ok true, zero opens and other inputs zero. Pass only F,D for diag_target. These synthetic guard combinations include unreachable states and test local decisions separately from reachable ITF invariants.

Probe 0 uses defaults. Each other probe changes only the following input or record.

| Probe | Change |
|---|---|
| 1 | identity_ok false maps to identity_mismatch = true, hence .Owner even on empty K |
| 2, 3 | add 3 to expected_gen or expected_parent_gen respectively. Empty command cleanup or phase handling still wins |
| 4 | clear C.pin_cmd_gen |
| 5 | set scope_cmd_gen to 5 when reserved (other command) |
| 6 | increment observing_count for a sibling |
| 7, 8 | set callback_nil or pipeline_absent respectively |
| 9 | clear D.has_target |
| 10 | clear D.live and D.has_target |
| 11 | set acted-on child fixture_gen to 5 |
| 12 | clear F.live |

Lean computes status and post-state from the proved guard and update functions. In both optimization modes run `replay --guards FILE` before positional trace parsing. Decode the key independently, invoke lc.transition once, compare all six expected outputs and check untouched fields and effects (successful nonempty Close clears K via release_command, releases and unpins once, successful observer steps adjust count, all other effects zero). Reject malformed, duplicate or incomplete input. Exit 0 for agreement, 2 for mismatch with key and differing field, 3 for decode rejection and 1 for execution or I/O failure. Preserve --itf, positional replay and the existing deps.py closures. Only replay needs lifecycle for these rows. Vectors continues importing gputest.

## Proof and verification correspondence

* Extend Op, OP_NAMES, outcome_status, Input, Records routing, apply and invariant together with Quint actions, initial values, random generation, safe and directed runs. Keep two colors, two commands and one diagnostic. Assert observing_count equals the number Observing, target presence implies D live, None iff designation zero, and active scope implies live F with exactly one matching nonempty reciprocally pinned K in the allowed phases above. Under Absent only that K may observe. Under Completed_Borrow none may observe. Preserve all old child, staging, consumption, pin and cumulative effect equations. Scope boundaries and target reads have zero logical effects. Rejections preserve the entire snapshot. Observer unwind still accounts for actual opens and ends.
* In Readback.lean add a pure guard over identity, live bindings, phase, pin, reservation, callback and availability. Prove successful completed admission implies Completed with reciprocal pin, active reservation excludes close and nested entry, and matching exit clears designation without altering pin or consumption. Prove diagnostic success implies a live textured child with matching parent independently of K. Include positive witnesses. Run through existing Raven Lean proof gate, preserve the 15-column readback oracle and add a separate finite guard table checked against actual lifecycle.transition for each phase, scope and failing predicate. Lean covers predicates and abstract updates. Native tests establish actual capability, thread identity, pointer restoration and cleanup.
* Extend replay/main.odin strict field lists, action decoding (Outcome through 9), snapshot decoding and comparison for every added field. Drive lc.apply only from act. Compare status, effects, totals and all records at every step. Require directed traces for target availability and failures, absent entry/observation/exit including discard-required unwind, completed entry/exit, both refusal matrices and balanced cleanup with reuse. Include stale, wrong-slot, nested, nil, unsupported and unavailable actions. Assert actual action/status/state sequences in check.py so empty witnesses cannot pass. Add matching direct Odin transition tests including malformed bindings and max-u64 cases outside bounded generation.
* Append the witnesses to DIRECTED_TESTS and add diagnostic_targets, absent_quad_pipeline and completed_command to REQUIRED_CASES and the consumer registry. Require every named case and new native test, retain imports, dependency and linkage checks, privacy probes, timing isolation, all prior cases, Lean vectors, Rust Quint directed/random runs, Raven simulation, replay and both optimization modes with existing debug-layer coverage. Record coverage, trace paths, source and binary hashes, argv, environment, exit status and complete logs in the run manifest. Treat skips, incomplete logs and missing witnesses as failures.
* Run clean originals before negative controls, including moving malformed/mismatch replay probes out of baseline replay into the control stage. Preserve existing controls and add independently compiled mutations falsely reporting completed close success, falsely reporting sibling observe success and misclassifying Unsupported. Require the specific replay step and differing field with exit 2. Mutate a new snapshot field and separately remove it to check mismatch versus decode exit 3. Check original hashes and rerun clean inputs. Compilation errors, crashes and timeouts never count as successful controls.

Add a trace basename field to each CONTROLS tuple and unpack it in source_control. Use None for vectors. For replay require exactly one matching directed basename in traces[0] and run the clean and mutated binaries on that same file. Retain privateUnstagedTest.itf.json for not-staged-removed. Add these directed tests to DIRECTED_TESTS and require the first divergence at the unique indicated action within each trace. Derive the step index from the clean trace and verify the Raven diagnostic against it.

| Source mutation | Trace basename | Required status mismatch (expected → actual) |
|---|---|---|
| Return .Ok without effects at completed Close refusal | completedCloseTest.itf.json | close on designated Completed, 3 → 0 |
| Return .Ok without effects at sibling Observe_Enter refusal under Absent | absentSiblingTest.itf.json | observe_enter on second Recording command with successful setup, 3 → 0 |
| Map diagnostic incapability to acquisition failure | diagnosticUnsupportedTest.itf.json | eligible make_diag with outcome 9, 13 → 7 |

For the first two controls replace the targeted .Busy return with a false success at the guard itself. Letting the forbidden operation mutate records would trip replay's structural invariant before status comparison. Keep that invariant enabled and separately test actual mutation exclusion by comparing every field and native counter.

Use f.scope_cmd_gen on an active snapshot for the two independent ITF edits. Change the in-range value for a field mismatch and delete the field for decode rejection. Also corrupt a guard expected status and truncate a guard row separately to establish checker exits 2 and 3. Retain clean hashes, complete logs and final exit codes for each run.

The external command node runs `mise exec -- python -B gputest/check.py` in the foreground using the local .raven/raven and pinned sources. Keep evidence under a fresh .raven run, follow AGENTS.md for private temporary storage, and retain terminal status and complete log path. The coordinator owns application integration and full-suite results. This design records acceptance criteria only. No implementation or passing verification is claimed.
