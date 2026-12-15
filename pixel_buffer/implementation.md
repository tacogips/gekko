# pixel_buffer implementation

Status: **written, not verified.** Every shell command that compiles or runs code (odin, lean,
quint, python, otool) was refused or blocked in this worker session, and no `.raven/pixel-buffer-check.log`
existed from a prior run. Nothing below has been compiled or executed. Expect compile errors in
Odin, Lean and Quint on first contact. The coordinator must run the commands under "Unchecked".

## What was built (all under `pixel_buffer/`)

| File | Role |
|---|---|
| `decisions/decisions.odin` | Pure reducer shared by production, vectors and replay: `plan_layout`, `apply`, state/effect ledger, invariants. |
| `decisions/decisions_test.odin` | Layout boundaries, 16-slot scan, generation saturation vs. full, failed-init epoch burn, ledger through a reordered lifecycle, rejection precedence. |
| `api.odin`, `cv.odin`, `draw.odin`, `draw.metal`, `pool.odin` | Public API (`init`, `acquire`, `draw`, `cancel`, `poll`, `destroy`), private CoreVideo/IOSurface imports, Direct and Copy paths, pool with tickets and generations, retain-until-GPU-complete, cache flush. |
| `source_test.odin`, `pool_test.odin`, `benchmark_test.odin` | In-package native tests with fault injection; benchmark gated by `-define:PIXEL_BUFFER_BENCH=true`. |
| `consumer/` | External public-API acceptance with pixel oracles via gputest. |
| `probe/` | Production-only link probe. |
| `Decisions.lean` | Lean 4.36 proofs (ledger balance over all reachable states, layout witnesses) and a vector printer. |
| `vectors/` | Odin vector printer over the same key file as Lean. |
| `lifecycle.qnt`, `replay/` | Independent Quint reducer with 8 directed tests, and a strict ITF replay driving the production reducer. |
| `check.py` | Fail-closed foreground runner (stages: static, odin-test, deps, lean, quint, consumer, bench, mutation). |

## Deviations and limits

- Init failure at obligation 3 always maps to `Mapping`.
- Lean and Quint model two slots. Vector keys and replay cover capacity <= 2. Capacities 3..16 are covered only by Odin unit tests.
- Only one mutation control (layout span) is implemented. The remaining planned controls are not written.
- The public API cannot reach view, buffer or root-alias targets, so there are no tests for them.
- No `MEM after destroy` sample and no Objective-C validation-class (MTLDebug) check were added.
- `check.py` key generation is Python but the T-row semantics are checked only by Lean vs Odin agreement. Only L rows have an independent Python oracle.
- Required test and consumer case names in `check.py` (`CONSUMER_CASES`, ODIN test-count regexes, `--match` flags) are guesses at output formats and may need adjusting after the first real run.
- `mise.toml` is outside `pixel_buffer/`; the coordinator should add a `test:pixel_buffer` task running `python3 -B pixel_buffer/check.py`.

## Unchecked commands (coordinator must run)

```
python3 -B pixel_buffer/check.py            # runs everything below
odin test pixel_buffer/decisions -collection:gekko=. -vet -strict-style
odin test pixel_buffer -collection:gekko=. -vet -strict-style   # debug and -o:speed, MTL_DEBUG_LAYER=1
.raven/raven lean prove pixel_buffer/Decisions.lean
lean --run pixel_buffer/Decisions.lean KEYS
.raven/raven quint check pixel_buffer/lifecycle.qnt
quint test / quint run pixel_buffer/lifecycle.qnt --backend rust
odin build pixel_buffer/{vectors,replay,consumer,probe}; otool -L on each
deps.py closures for pixel_buffer, consumer, vectors, replay
odin test pixel_buffer -define:PIXEL_BUFFER_BENCH=true      # speed and counts builds
mise run test
```

Artifacts go to `.raven/pixel-buffer-<stamp>-<pid>/` (per-command logs, `manifest.json`, `KEYS`,
traces, binaries) and `.raven/pixel-buffer-check.log`.
