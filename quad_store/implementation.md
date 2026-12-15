# quad_store implementation record

Status: sources, proofs, model, replay, external client and the gate (`check.py`) are written.
**Nothing in this checkout has been compiled or executed by the implementer**: shell access to `odin`,
`python3`, `.raven/raven`, `lean` and `quint` was refused. Per AGENTS.md the work was completed from
sources and the commands below remain for the coordinator. No benchmark, timing or pass result is claimed.

## Layout

| File | Role |
| --- | --- |
| `checks.odin` | Public `STRIDE`, `RUN_ALIGNMENT`, `MAX_RECORDS`, `Error`; private pure `contextless` helpers (`sat_double`, `clamp_limit`, `size_check`, `grow_plan`, `upload_plan`, `range_plan`, `box_ok`) that mirror `Bounds.lean` one to one. |
| `store.odin` | `Record`, `Delta`, `Store`, `prepare`, `init`, `upload`, `validate_range`, `encode`, `destroy`; guard order storage, owner, allocation, encoder, range. |
| `hooks.odin` | Test hooks behind `#config(QUAD_STORE_TEST_HOOKS, false)`: one-shot faults, limit override, comparison-only encoder identity, acquire/release/copy/query counters, event capture. Disabled build keeps only inlined empties. |
| `Bounds.lean`, `BoundsDriver.lean` | Pure proofs and the JSON-Lines oracle over the numbered manifest. |
| `lifecycle.qnt` | Quint lifecycle model (`LIMIT=8192`, 17 operations, 7 directed scenarios, random `step`, invariant `safe`). |
| `replay/` | Replays ITF traces through the public production operations (hooks on). |
| `consumer/`, `consumer_runner/` | Independent native-free client and the runner that owns Metal, submission, waits and readback (hooks off). |
| `*_test.odin` | Store behaviour, GPU parity at 1x and 2x, independent bit-exact reference, oracle correspondence. |
| `check.py` | The gate. |

## Decisions

- Capacity is tracked in bytes, `live` in records; `upload` clears `live` immediately after the storage check, so any later failure leaves zero live data and no stale draw is possible.
- Growth is `min(limit, max(4096, bytes, saturating_double(capacity)))`. Sufficient capacity is returned untouched. A failed candidate is released exactly once, the old buffer is kept, `live` stays 0.
- Wide extents above 2^53 go through a cold, unoptimized, non-inlined `prepare_wide` so f32 rounding is identical at `-o:none` and `-o:speed`.
- `Ev`, `Fault_Kind` and every hook are private or inside `when HOOKS`; public `Test_*` aliases exist only when hooks are on, so `check.py` can prove they are not visible otherwise.
- Quiescence is the caller's contract: mutation (`init`, `upload`, `destroy`) must not overlap any command that still reads the buffer. The replay models this with a pending reader and withholds mutation while busy.
- The package adds no shader and no dependency; the layout is asserted equal to `metal.Quad_Constants` at compile time and the shader text is checked by `independent_record_layout_matches_the_shader`.
- A second physical device was not exercised (`MTL.CopyAllDevices` use was unverified). Encoder-device rejection is covered through the comparison-only identity only. `check.py` records whether more than one GPU is present.

## Lifetimes

- `init(s, r)` borrows `r`; the store never retains ownership of it. The renderer must outlive the store and `destroy(s)` must run before renderer teardown.
- The buffer is owned by the store (one retained MTLBuffer, shared storage, persistently mapped). It is released by `destroy` and by growth, after which no older command may reference it (quiescence).
- `encode` borrows the encoder for the call only; it binds pipeline, buffer at `32*first`, then draws; bindings are left dirty so the caller restores its own state.
- `destroy` is idempotent and zeroes the store; re-`init` is allowed afterwards.

## Failure handling

| Error | Meaning | Caller action |
| --- | --- | --- |
| `Invalid_Store`, `Already_Initialized`, `Not_Ready`, `Wrong_Device`, `Wrong_Pipeline`, `Invalid_Encoder` | Misuse or wrong owner | Programming error or retire; no native effect occurred |
| `Invalid_Data`, `Invalid_Range` | Bad input | Rebuild; no native effect |
| `Overflow`, `Device_Limit` | Size beyond checked bounds or device limit | Report as `Overflow` / `Limit`; prefix invalid (`live == 0`) |
| `Allocation`, `Mapping` | Native failure | Report as `Metal_Failed`; old buffer kept, `live == 0` |

`validate_range` is side-effect free and must be called for every span before the first setter; `encode` repeats the same plan.

## Concrete migration map (coordinator applies it; no consumer edits here)

| Emaki site | Replacement |
| --- | --- |
| `painter.odin` init/release | One `quad_store.Store` per frame slot via `init(&s, renderer)`, unwound on later init failure; `destroy` after retirement and before renderer teardown. `MAX_INSTANCES_LIMIT :: min(quad_store.MAX_RECORDS, max(int) / (2 * quad_store.STRIDE))`. |
| `build.odin` Frame / `b_quad` | Native buffer fields become `Store`; the constants array becomes `[dynamic]quad_store.Record` filled by `prepare(gpu.pixel_box(...), pixels, rgba)`. Padding uses `quad_store.RUN_ALIGNMENT`. `frame_reset` on an initialized frame calls `upload(&s, nil)`. |
| `prepare.odin` stage_frame | One `upload` of the completed slice replaces `upload_instances`; add the returned `Delta` to the counters; publish key and spans only after success; on failure unpublish and rebuild. A cache hit skips upload. |
| `encode.odin` emit_frame | `validate_range` for every quad span before any restore or draw, then `gpu.restore_full` and `quad_store.encode` per span; increment `quad_draws` on success only. |
| Retirement | `Device_Limit`→`Limit`, `Overflow`→`Overflow`, `Not_Ready`→`Not_Ready`, others→`Metal_Failed`. |

The reference client in `consumer/consumer.odin` shows the same flow with only `gpu` and `quad_store` imports.

## Outstanding commands (not run by the implementer)

```
mise run build:raven
mise exec -- python3 -B quad_store/check.py          # runs everything below
.raven/raven lean prove quad_store/Bounds.lean
.raven/raven lean olean quad_store/Bounds.lean
.raven/raven quint check quad_store/lifecycle.qnt
quint run quad_store/lifecycle.qnt --backend rust --step <scenX> ...
.raven/raven quint simulate quad_store/lifecycle.qnt safe 32 40 42
odin build|test quad_store -vet -o:none|-o:speed -define:QUAD_STORE_TEST_HOOKS=true \
     -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true   (MTL_DEBUG_LAYER=1)
odin build quad_store/replay, quad_store/consumer, quad_store/consumer_runner
python3 -B .agents/skills/odin-package-design/scripts/deps.py quad_store ...
```

Known unverified risks: Odin compile errors (selector signatures were inferred from existing repo
usage), Lean `omega` leaves in `Bounds.lean`, Quint syntax in `lifecycle.qnt`, and the exact diagnostic
strings the mutation controls expect. On any failure read `.raven/quad_store.<id>/logs/` and
`.raven/quad_store-check.log` first, then repair the source rather than weaken a check.

## Retry 1: hygiene gate false positive

`.raven/quad_store-check.log` failed at `check_hygiene`: `consumer.odin uses a forbidden selector: /->/`.
The pattern matched Odin's proc return arrow (`) -> quad_store.Error`), not a native selector call.
The gate now matches only a selector call, `[\w\])]->\w` (no spaces), in `check.py`. `consumer.odin` has no
such call (checked with grep); only `consumer_runner/main.odin` uses selectors, which is allowed because
it owns the Metal fixtures. No production code changed and no check was loosened beyond this pattern.
The full gate has not been re-run here: this session was denied approval for `python3`/`mise`.

## Retry 2: Lean unused-variable lint

The retry log failed at `lean-prove` (`.raven/quad_store.xonsonxe/logs/033-lean-prove.log`). All earlier
gates passed (builds at `-o:none` and `-o:speed`, consumer, otool, dependency checks, the negative
controls). Only the Lean linter rejected four unused hypotheses in `Bounds.lean`: `g1`, `g2`
(`range_live_mul_safe`), `g0` (`range_sub_safe`) and `hl` (`draw_index_bounds`). They stay in context for
`omega` and are now named `_g1`, `_g2`, `_g0`, `_hl`. No statement, proof step or check changed, and
nothing referenced them by name.

Not re-run here: this session was denied approval for `.raven/raven`, `python3` and `mise`. The
coordinator must run `mise exec -- python -B quad_store/check.py` and read `.raven/quad_store-check.log`.
Gates after `lean-prove` (Lean driver, Quint, replay, tests, mutations) have never executed and may
expose further blockers.

## Retry 3: oracle validation KeyError

`.raven/quad_store-check.log` (evidence `.raven/quad_store.u8gczt39`) failed with `KeyError: 'err'`
after `lean-prove`, `lean-olean` and `lean-driver` all exited 0 (logs 033-035), so Lean, the audit and
the driver are fine. The fault was in `validate_oracle` (`check.py`): it checked `row["err"]` against
`ERR_SETS[kind]` for every kind with a set, including `chain`, whose rows carry `steps` and no `err`
(each step's code is already validated against `ERR_SETS["chain"]`). The check now runs only for kinds
whose `BODY` has an `err` field. No oracle check was removed, and no production, proof or model file changed.

Not re-run here: this session was again denied `mise`/`python`. Gates after `lean-driver` (oracle
comparison with production actuals, Quint, replay, tests, mutation controls) have not run yet. The
coordinator must run `mise exec -- python -B quad_store/check.py`, then read
`.raven/quad_store-check.log` and the newest `.raven/quad_store.<id>/logs/` before anything else.

## Retry 4: Quint reserved names

`.raven/quad_store-check.log` (evidence `.raven/quad_store.bk4sxf61`) failed at `quint-check`
(`logs/036-quint-check.log`, exit 1, `QNT101`). Everything before it (builds, consumer, otool,
dependency and negative controls, Lean prove, olean, driver) passed. `lifecycle.qnt` redefined the
Quint built-ins `fail` and `enabled`. They are renamed `failed` and `opEnabled` at every definition and
use (pure helpers; no semantics, columns, scripts or invariants changed). Neither name occurs in
`check.py`, the Odin replay or any test, so nothing else needed to follow.

I re-read the whole model for other parse/type problems (all variables assigned in `init`, every
`fire` leaves `pc` to its caller, record spreads are St/Out-typed) and found none, but this is by reading.
Not re-run here: this session was denied `.raven/raven`. Gates after `quint-check` (directed `quint run`,
random simulate, replay, tests, mutation controls) have never executed and may expose further blockers.
The coordinator must run `mise exec -- python -B quad_store/check.py` and read
`.raven/quad_store-check.log` and the newest `.raven/quad_store.<id>/logs/`.

## Retry 5: replay compile errors

`.raven/quad_store-check.log` (evidence `.raven/quad_store.6gmrbqed`) failed at `replay-build-none`
(`logs/046-replay-build-none.log`, exit 1). Quint typecheck and everything before it passed. Two
compile errors in `replay/main.odin`, both fixed in place:

* `e.v[0] != int(MTL.PrimitiveType.TriangleStrip)` compared `i64` with `int`; now `i64(...)`.
* The `q.Model` `actions` map literal is a dynamic literal; the file now declares
  `#+feature dynamic-literals` (it allocates once from the tracking allocator in `main`, which the
  replay harness already accounts for).

No production, proof, model or check.py change. Not re-run here: `odin` was denied in this session, so
the replay build and every later gate (replay traces, tests, mutation controls) are unverified. The
coordinator must run `mise exec -- python -B quad_store/check.py` and read
`.raven/quad_store-check.log` and the newest `.raven/quad_store.<id>/logs/`; more replay compile errors
(the build stops at the first failing file set) are possible.

## Retry 6: replay control crashed in Metal validation

`.raven/quad_store-check.log` (evidence `.raven/quad_store.widucj0d`) got past every gate through the
replay traces, the tests at both optimisation levels and 19 controls. It failed at control
`replay-missing-bind`: removing the real `setRenderPipelineState` makes the draw abort inside
`MTLDebugRenderCommandEncoder` ("renderPipelineState must be set", exit -6) before the replay can
print `FAILED trace`. The mutant was a correct fault but the gate requires a diagnostic, not a crash.

Fix (check.py only; production, proofs and model unchanged): the control is now
`replay-missing-bind-event`, which removes only `trace(.Bind_Pipeline, ...)`. The real bind stays, so
Metal is valid, and the replay must report the missing observed effect (`field eff`). The real
missing bind remains covered by the Metal debug layer. The baseline still has to pass first.

Not re-run: the harness denied `mise`/`python` in this session, so the fix is unverified by execution.
Coordinator: `mise exec -- python -B quad_store/check.py > .raven/quad_store-check.log 2>&1`, then read the
log and the newest `.raven/quad_store.<id>/logs/`. Controls after `replay-missing-bind-event`
(`replay-encoder-device` and the end-of-gate checks) have not executed yet.
