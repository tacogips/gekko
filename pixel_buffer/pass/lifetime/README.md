# Scoped encoder lifetime checks

From the Gekko checkout, with the pinned Raven CLI built at `.raven/raven`,
run these commands in the checkout's isolated build environment.

```sh
mise exec -- python -B pixel_buffer/pass/lifetime/verify.py
mise exec -- python -B pixel_buffer/pass/lifetime/verify_traces.py
mise exec -- python -B pixel_buffer/pass/lifetime/verify_pool.py
mise exec -- python -B pixel_buffer/pass/lifetime/verify_dual.py
```

The first check compares the production Odin transitions with Lean on
48,300 keyed inputs per build and exercises the retained-end mutation.
The second replays borrowTest against an isolated copy of the production
serial guard. Only the stale draw at step 12 may fail with status 16 becoming
0 and phase 2 becoming 4. Both the pristine and restored copies must pass.
It uses the Quint evaluator, four directed traces and 100
traces of 50 steps for each of seeds 41 and 73. It passes requests to Odin
and checks both snapshots, return status and end consumption. The model
derives outstanding encoder ownership from creations minus ends. Replay
compares that difference with the actual production obligation bit.
Malformed and altered traces must fail between clean runs. Inspect
`.raven/scope.*/check.log` for commands, coverage and diagnostics.

These checks cover scalar admission and callback lifetime. They do not
establish native identity, pool and command interleavings, clip geometry,
pixel correctness or performance. The overall pass gate remains separate.

The pool runner separately generates the fourteen directed pool scenarios and
two seeded sets of random Rust traces, audits their coverage and replays the
requests through the public decisions package in debug and speed builds. The identity and reentry scenario checks precedence and preserves a bound command without observing it. It
checks a deliberately altered status between clean replays. Its results cover
the production decision layer, not native command or resource behavior.

The foreign-ticket directed case changes the owner on a draw request and checks
that owner rejection precedes geometry and leaves a bound sibling intact. This
is a synthetic foreign owner, not a model of two independently initialized pools.

The fourth check drives two production ledgers over a shared epoch counter.
It replays 18 cross-pool steps, 14 independent retirement steps, 15 peer initialization rollback steps and 200
random traces of 50 transitions each. The directed cases include a failed
allocation, peer teardown during pending submission, and all initialization failure points while the peer holds a bound ticket. The runner checks
the selected result, both ledgers, cumulative effects and global epoch after
every request. It alters the untouched pool in the first step, requires a
field-specific failure and replays the pristine trace again. This model
leaves shared native commands and scoped callbacks to separate tests.

Each build must link only libSystem and reproduce the operation and status
counts derived from the Quint traces. See the emitted directory under
`.raven/pass-dual.*` for both executables, all input traces and check.log.
These checks do not issue GPU commands.

The scoped two-pool replay additionally rejects child draws after the shared
host command is submitted, including clipped draws, and after completion until
the host retires the old obligations and starts a fresh command.

The peer import rollback scenario exercises all five acquisition failure
classes and both partial-wrapper outcomes while the other pool holds a bound
ticket, then retries and retires both pools. Public replay checks both ledgers
and cumulative effects at each transition.


Run `mise exec -- python -B pixel_buffer/pass/lifetime/verify.py --mutations-only`
for the additional Lean end-obligation control. It checks an unchanged copy
before and after mutating only takeEnd. The modified proof must exit 1 with
unsolved goals in exactly no_double_end and balanced. The command stores
the exact Lean diagnostics and source digests under the printed evidence path.

The mutation command also rebuilds an isolated Odin consumer for each of
three faults. It distinguishes missing parent intersection, rebasing UVs
at the clipped origin and an unbalanced command release after a skipped
draw followed by a visible retry. Each case checks the complete output and
exit status, including a fresh build after restoring the production file.
