# Pasteboard tests

The accepted run completed all 62 commands using a private pasteboard.
The [review](review.md) records the 50-theorem Lean audit, 10 Odin tests
per build mode, native round trips, directed and randomized Rust Quint
replays and four targeted mutation checks. Cases include metadata fallback,
single cleanup after allocation, and multibyte input just below, at and
above the byte limit.

## Reproduce

From the repository root:

```sh
mise exec -- python3 -B pasteboard/check.py
```

- It prints `evidence: <repo>/.raven/pasteboard.<unique>/` at the start and the end.
- Logs, binaries, Lean output, ITF traces and `manifest.json` stay in that directory.
- Scratch space is `$ODIN_BUILD_ROOT/<checkout>-<hash>/run.*`. Only that run is removed.
- Exit 0 and a final `PASS` mean every gate passed. Any missing evidence exits nonzero.
- Prerequisite, if `.raven/raven` is missing: `mise run build:raven`.

None of the gates can reach the user's general pasteboard. Each executable is built from a
staged copy where the single `generalPasteboard` lookup is replaced by a bound
`pasteboardWithUniqueName` board, and the staged tree is scanned for that selector.

## Gates, in order

| Gate | What it checks | Evidence |
| --- | --- | --- |
| Tools | `odin version` contains `dev-2026-12`; `.raven/raven`, `quint` and `lean` exist | `logs/*-odin-version.log` |
| Hygiene | Imports match the reviewed set per file; the public surface is exactly `Error`, `read_text`, `write_text`; one `generalPasteboard` use, in `acquire_board`; no `sorry`/`axiom`/`admit` | `check_hygiene` |
| Static ownership audit | Each `make_*` has a paired deferred `release`; two pools; one `clearContents` after validation; no `context.` and no package state | `check_static_ownership` |
| Normal builds | `-vet` in `-o:none` and `-o:speed`: package object file and external consumer, `otool -L` system-only | `normal-*`, `otool-*` |
| Dependencies | `deps.py` for `pasteboard` and the consumer: require `text`, forbid `ime`, `window`, `bridge`, `ui` | `deps-*` |
| Negative consumer | Build an external consumer of `pb.write_text` using `-collection:gekko=.`, then change only the call to `pb.acquire_board()`. Require exit 1 and just the expected export diagnostic. Never execute these binaries. | `negative-private-consumer` |
| Lean | `.raven/raven lean prove pasteboard/Bounds.lean`, axiom audit, theorem count, then table evaluation | `lean-*` |
| Quint | Rust backend, `directed` seed 1 (20 steps) and `random` seed 12345 (60 traces × 40 steps), `--invariant safe`, ITF out | `quint-run-*` |
| Unit | `odin test -vet`, both modes, `ODIN_TEST_TRACK_MEMORY` and `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`; 8 tests | `unit-*` |
| Native | 14 cases on private boards, both modes; the measured `ROW publish` and `ROW balance` lines equal the Lean rows | `native-run-*` |
| Consumer | Public API only, on a bound private board, with a tracking allocator | `consumer-run-*` |
| Compare | Odin classifier table equals the Lean table row for row (its read counts are decided by the classifiers, not measured) | `compare-*-run` |
| Replay | Directed and random ITF replayed through production; negative traces must fail with a named diagnostic | `replay-*` |
| Mutants | Baseline must pass first, then seven mutants must each fail for the specific reason: `short-unfreed`, `invalid-unfreed` and `publish-ignored` (one measured row differs while the classifier table still agrees), `strict-cap` (cap row `n=16777216` differs from Lean), `empty-as-absent` (`present empty` assertion), `leaked-retain` and `leaked-data` (`peak RSS grew` in `ownership_churn`) | `mutant-*` |
| Source pin | The sources are byte-identical after all gates | `coverage.pinned_sources` |

## Native cases and what they pin

| Case | Invariant |
| --- | --- |
| `absent` | Fresh, cleared, only-other-type and cleared-after-write boards read as absent, with no error |
| `ownership_churn` | 1500 write/read pairs of 64 KiB: peak RSS growth under 32 MiB, board retain delta 0, tracking allocator balance 0 |
| `empty_and_values` | Present-empty is distinct from absent. Japanese, astral, combining, CRLF, BOM, replacement and embedded NUL values match both the native bytes and a natively seeded read |
| `oracle_interop` | `ime.ns_to_utf8` of `stringForType:` equals the written value, and `setString:forType:` input reads back exactly |
| `mutation_independence` | The caller's buffer is copied, so later mutation does not change the board |
| `lifetime` | Two reads survive the autorelease pool, the board's global release and a later write. One copy is mutated without affecting the other |
| `read_balance` | Success, absence, emptiness, allocator refusal, nil block, short block and invalid UTF-8 through `read_from`: measured acquisitions, local frees and transfer, exact sizes and allocator. The counting allocator releases with its saved backing length, never the caller's size. A second size checker under it covers the short block on the rejection and leftover-cleanup paths |
| `allocation` | First-allocation failure, a zero allocator, a nil block and a short block each return `.Allocation` without leaking. Absence and emptiness never call the allocator |
| `invalid_and_caps` | Six invalid sequences are rejected on write with the change count, types and other-type bytes unchanged, and on read with no leak. The cap bytes `-1/0/+1`, and multibyte boundaries, behave as designed |
| `thread_rejection` | A worker thread gets `Wrong_Thread` for every operation and makes 0 board lookups. Synthetic thread results `-1`, `0`, `2` are refused |
| `failed_publication` | After a one-shot suppressed `setData:forType:`, the old contents and the other types are gone. This is the documented non-atomic contract. The next write works |
| `classifier_probes` | Unavailable metadata, nil data, nil bytes, short block and invalid-after-copy through production classifiers (these branches cannot be produced by a real board) |
| `nil_board` | An unbound lookup answers nil: `.Native`, with no default board and no lookup for rejected input |
