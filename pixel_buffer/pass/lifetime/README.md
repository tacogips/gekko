# Scoped encoder lifetime checks

From the Gekko checkout, with the pinned Raven CLI built at `.raven/raven`,
run both commands in the checkout's isolated build environment.

```sh
mise exec -- python -B pixel_buffer/pass/lifetime/verify.py
mise exec -- python -B pixel_buffer/pass/lifetime/verify_traces.py
```

The first check compares the production Odin transitions with Lean on
48,300 keyed inputs per build and exercises the retained-end mutation.
The second uses the Rust Quint evaluator, two directed traces and 100
traces of 50 steps for each of seeds 41 and 73. It passes requests to Odin
and checks both snapshots, return status and end consumption. The model
derives outstanding encoder ownership from creations minus ends. Replay
compares that difference with the actual production obligation bit.
Malformed and altered traces must fail between clean runs. Inspect
`.raven/scope.*/check.log` for commands, coverage and diagnostics.

These checks cover scalar admission and callback lifetime. They do not
establish native identity, pool and command interleavings, clip geometry,
pixel correctness or performance. The overall pass gate remains separate.
