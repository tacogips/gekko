# Retained window retirement implementation

Opt-in retained shutdown for one stopped window, integrated into the real
`window` session. Existing `run` and `run_resident` callers keep their
blocking semantics and result ABI. Immutable inputs are
`window/retirement/design.md`, `proofs/Retirement.lean` and `lifetime.qnt`;
this record describes only `window/` changes since 8fb9f78.

## Files

| File | Role |
| --- | --- |
| `window/retirement/retirement.odin` | Portable decision package (`package retirement`): `State`, `Phase`, `Event`, `Effect`, `start`, `step`, `delay`, `vector`. No window, Metal, AppKit, GPU or application imports. Semantics match the Lean `step`/`delay`/`vector` exactly (Nat debt carried as `u32`; step only compares debt and remaining). |
| `window/retained.odin` | Public driver: `run_retained`, `retirement_progress`, `Retirement`, `Retirement_Status`, `Retirement_Report`, `Retained_Hooks`, and the private owner/slot/clock machinery. |
| `window/types.odin` | Appends `Failure.Allocation`; `Window` gains a nil-default `disposition_proc`, an `is_retained` flag, and the monotonic `stop_tick` captured at the first stop. |
| `window/session.odin` | `window_stop` records the tick before quiesce; `window_frame_cycle` delivers exactly one disposition per actual draw (after commit, or after abandon plus outcome recording on every noncommit exit) while dispatch depth and `in_draw` stay active; legacy `window_cleanup` refuses retained sessions. |
| `window/backend.odin` | Private `retained_backend` (ordinary AppKit backend with `ak_retained_detach`): ordinary detach, clear the view ivar `ak_detach` leaves set, then order a still-open window out, nil-guarded. `ak_detach` itself is unchanged. |
| `window/retirement/consumer/main.odin` | Public consumer: focus-neutral native macOS retained close with a real `MTLTexture` held across Pending, plus a Fake late-completion scenario. |
| `window/retirement/replay/main.odin` | Raven replay runner for `lifetime.qnt` over the production decision package, with `--directed` and `--negative` modes. |
| `window/retirement/controls.py` | Evidence controls (see tests.md). |
| `window/retained_test.odin`, `window/retirement/retirement_test.odin` | Driver and decision tests. |

## Public surface

```odin
Retirement :: distinct u64
Retirement_Status :: enum u8 { Invalid, Pending, Done, Wrong_Thread, Busy, Stale }
Retirement_Report :: struct { status: Retirement_Status, owner: Retirement, result: Result, timed_out: bool }
Retained_Hooks :: struct {
    live: Hooks,
    disposition: proc(user: rawptr, sequence: u32, committed: bool),
    reconcile: proc(user: rawptr, renderer: ^gm.Renderer, snapshot: Gpu_Snapshot) -> bool,
    release: proc(user: rawptr, renderer: ^gm.Renderer),
}
run_retained :: proc(config: Config, hooks: Retained_Hooks, user: rawptr, budget_ns: i64) -> Retirement_Report
retirement_progress :: proc(owner: Retirement) -> Retirement_Report
```

`live.init`, `live.draw`, `live.close` and the three retained procedures are
required. `live.close` is the one-shot revocation notification at detach
time; `reconcile`/`release` are the only later host calls from the driver.
Pending carries the nonzero generation and a snapshot result; Done carries
zero and the final result; call errors (`Wrong_Thread`, `Busy`, `Stale`)
carry zero payload and leave any owner untouched.

## Driver behavior

Window tests run inline on the main thread and exercise the public entry points.
A separate worker verifies rejection before any state change.
Thread check (`NS.Thread.isMainThreadStatic`) precedes slot state, the
process run guard, and any pool. The guard is then held from entry until the
owner is freed, across the whole Pending gap, excluding ordinary and
resident runs. A monotonic nonzero generation is reserved before
acquisition (exhaustion is `Done`/`Bad_Config`, never a wrap); allocation
failure is `Done`/`Allocation`. One private slot binds before callbacks and
is published only as a Pending handle; progress checks stale before busy,
and busy is held across every callout, drain and teardown.

Startup mirrors `window_run_session` (validation, ordered acquisition, init
entry before callout, go-live, loop begin/end, shared stop gate) but branches
before `window_drain_blocking` and `window_cleanup`. Before init entry,
failures roll back only the acquired prefix (detach, close an acquired open
native window, release in reverse) with no host calls. After init entry the
full protocol always runs: tick origin from the first stop, detach at depth
zero (retained detach clears both backlinks and orders out), admission
cleared, one recorded close notification, frozen submitted total initializing
`retirement.start`.

The budget is the signed range `0..DRAIN_DEADLINE_NS`, sampled with
`time.tick_since` from the stop tick. The initial turn performs at most 5000
sleeps (each `min(1ms, budget - elapsed)` via the decision package `delay`,
never zero) plus a final sample; expiry is elapsed-at-or-past budget,
negative/regressing elapsed, or exhausted slots. Each progress turn takes
one sample with no sleep and `expired=false`. Positive debt in the initial
run takes no host actions; a progress turn reconciles once for partial work
and ignores consent there. At zero debt reconcile is called once; only its
consent feeds a releasing `step`. Release runs once with the state already
stored, then `returned` must yield Destroy before native close (once, if
still open) and slot release in Timer, Delegates, View, Block, Renderer
order. The final `Result` is copied before the owner is freed with the
caller's original allocator, after the per-turn autorelease pool drains, and
the run guard is released last. Borrowed `wake_event` is cleared after the
loop returns; no pool crosses an API return.

GPU failures latch onto the owner: each observation first takes the
`gpu_stats_snapshot` (the acquire load on `finished`), and only then polls
published errors, so a callback that released `finished` has already
released its diagnostic text and `failed` increment on that same sample,
including the discharging one. A bare `gpu.failed > 0` in that snapshot
latches `.Gpu` (published text first, generic message second) before the
sample is applied, so an already-published GPU failure wins over a
same-sample expiry. Reports are built through `ret_snapshot_result`, which
latches before snapshotting and rebuilds if the snapshot synthesized a
`.Gpu` failure the owner had not latched, so a report never carries a
transient failure; on the discharging path the latch also runs before
final cleanup marks the window Closed (after which polling is a no-op).
Expiry at positive debt latches `Drain_Timeout` only when no earlier
failure exists; late GPU errors cannot overwrite it. Impossible counts (`finished > submitted`,
`completed`/`failed` inconsistent with checked subtraction, inconsistent
final totals, a sample above the stored debt) latch `.Submission` and set a
sticky quarantine flag: the owner stays Pending and never reconciles,
releases or destroys again.

## Caller requirements

Keep `user`, its durable free-capable allocator, `config.title`, an injected
backend and all callback code pinned until Done; keep worker callback
contexts alive through their last access. Hooks must be nonblocking and
returning: the bound covers only this library's voluntary wait, never a
blocked native call, sleep overshoot, or a nonreturning hook. Missing
completion, permanent deferral or abandoned scheduling retains the owner
and the run guard indefinitely; there is no safe forced reclamation and no
unconditional OS-progress claim.

## Test-only injection

`ret_run_retained` in `window/retained.odin` is the production entry with
injectable elapsed-clock/sleeper procedures (nil selects production tick
behavior); the window tests drive it for exact-expiry, slot-exhaustion and
clock-regression cases. It is not part of the documented public surface.
