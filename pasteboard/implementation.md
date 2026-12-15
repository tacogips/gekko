# Pasteboard implementation

See [design](design.md) for the public contract and [verification](tests.md) for the accepted run.

## Files

| File | Role |
|---|---|
| `pasteboard.odin` | The whole production package: `Error`, `read_text`, `write_text` and private helpers. |
| `pasteboard_test.odin` | Pure tests: cap, thread classifier, clear gate, each read phase, and an off-main worker thread proving both operations return `Wrong_Thread` first. Cannot reach any board. |
| `Bounds.lean` | Proofs: cap, signed conversion, offsets, clear permission, ordered write decision, read ownership balance. |
| `pasteboard.qnt` | Board-contents model, directed script and seeded relation. |
| `fixture/*.tmpl` | Staged-only sources (never compiled from the repository). |
| `consumer/` | External consumer; its `exercise` uses only the public API. |
| `native/`, `compare/`, `replay/` | Staged-only mains: AppKit cases, guard table, ITF replay. |
| `check.py` | Fail-closed gate. |

## Decisions

- **Surface**: only `Error`, `read_text`, `write_text` are public. `check.py` parses the top-level
  declarations to enforce this and exact import sets for every file.
- **Native access** uses `intrinsics.objc_send` plus the `NS.String.alloc()->initWithBytes` form
  that `ime/appkit.odin` already compiles. NSData is created with `alloc` and
  `init` / `initWithBytes:length:` through `objc_send`, which is the same owned (+1) object the
  design names for the empty case and avoids binding signatures I could not read. Every owned
  object is released by a `defer` that runs before the pool drains; borrowed boards, type lists
  and fetched data are never released.
- **Thread rule**: `pthread_main_np()` via `foreign import "system:System.framework"`; only the
  result `1` passes. The check precedes length checks, UTF-8 scanning, allocator inspection, pool
  creation and board lookup.
- **Decisions are pure classifiers** (`thread_ok`, `cap_ok`, `clear_permitted`, `meta_step`,
  `data_step`, `size_step`, `bytes_step`, `alloc_pre_step`, `alloc_post_step`, `copy_step`).
  Production control flow switches on their results at each point, so Lean models the same
  functions. The staged probe chains them in the production order; the chain order itself is
  therefore verified by Lean-vs-probe agreement plus the real native cases, not by shared code.
- **`BOARD_CLASS :: AK.Pasteboard`** keeps the AppKit import referenced after the staged
  replacement removes the only lookup call, so `-vet` unused-import checking still passes.
- **Allocator rule**: `runtime.mem_alloc_bytes` and an explicit check of the original slice
  (`aerr == nil`, `len == n`, non-nil pointer); a rejected returned block is freed once with its
  actual length. A copy that fails validation is freed once. Absence and empty never consult the
  allocator, so even `runtime.Allocator{}` succeeds for them.
- **Reuse**: `text.utf8_strict_valid` and `text.MAX_TEXT_BYTES` (inclusive) in both directions.
  `ime.ns_to_utf8` is used only by the staged native harness as an independent oracle.

## Failure contract (non-atomic)

`write_text` validates length, UTF-8, board, type and data before sending anything. A rejected
call performs zero native mutations (change count, types and data are asserted unchanged).
After that it sends `clearContents` and then `setData:forType:`. These are two messages to a
pasteboard that other processes also use: if the second returns false the old contents are
already removed and the result is `.Native`; the board may then be empty or already replaced by
someone else. There is no rollback, retry, snapshot or persistence guarantee. A read describes
what AppKit reported during the call; it is not a lease on the board. Errors cover observable
return values only, not Objective-C exceptions or process termination.

## What each check covers

- **Lean** (`Bounds.lean`, `check.py` gate): arithmetic and decision tables only. Proves acceptance
  iff length is at most 2^24, signed conversion and offset safety for accepted lengths, clear
  permission iff the six-way conjunction, no clear on any write error, and for reads
  acquired = freed + transferred, at most one transfer, transfer iff valid nonempty success, no
  allocation before the allocation step, and one local free for a rejected block. `check.py`
  evaluates the same definitions with `lean --run`, generates the expected 1,864 row keys
  independently, and requires the staged Odin table to match in both `-o:none` and `-o:speed`.
  Not covered: AppKit, UTF-8 decoding, compilation, allocator internals.
- **Native** (`native/`, 11 cases): absence (fresh, cleared, unrelated type only), present empty,
  nine Unicode values both directions (Japanese, astral, composed and decomposed, CRLF/LF,
  U+2028/2029, U+FFFD, BOM, NUL), NSString oracle both ways, mutation independence, lifetime of
  two reads after pool drain and global release, failing / nil-block / short / missing allocator
  with leak accounting, invalid bytes (isolated continuation, overlong NUL, truncation, surrogate,
  above U+10FFFF, invalid after NUL) in both directions with unchanged-board assertions, cap
  minus one, cap and plus one (plain and multibyte) in both directions, worker rejection with zero
  lookups, failed publication through the one-shot setter suppression (real clear, then `.Native`,
  loss of the sentinel, next write publishes on the same board), classifier probes, and an unbound
  fixture that must see a nil board (`.Native`, never a default board).
- **Real versus injected**: only publication failure (the setter) and the nil board are injected,
  and each is labeled in its case. Unavailable metadata, advertised nil data, nil nonempty bytes,
  nil type and failed data preparation cannot be produced on a real board; they are covered only
  by the production classifiers through probes. The fresh board's real `types` value is printed as
  a `NOTE` line.
- **Quint** (`pasteboard.qnt`): contents ids 0 absent, 1 empty, 2..5 distinct values; successful
  replacement, preflight rejection preserving contents, failed publication leaving the board absent
  (restricted to the controlled, non-interfering case), reads, allocation failure preserving
  contents, external replacement. `quint run --backend rust` produces one directed trace (20
  steps, pc-driven script) and 60 seeded random traces (40 steps, seed 12345). `check.py` checks
  counts, init, `pcur` continuity, directed coverage of every outcome, and non-triviality of the
  random set. `replay/` drives the public operations on a fresh disposable board per trace and
  compares status, presence, bytes id and an independent native observation each step. Negative
  traces (column mismatch, unknown action, empty, missing init, bad initial state, malformed JSON)
  must fail with the specific message.
- **Mutation controls**, only after every baseline gate passes: strict cap comparison must be killed
  by the exact `cap n=16777216` row mismatch; collapsing empty into absence must build, run, and
  fail `empty_and_values` at the present-empty assertion. Each stage records exactly one extra edit
  and is byte-checked.

## Isolation summary

Normal `pasteboard` and `pasteboard/consumer` are built for linkage and `otool -L` only and are
never executed. Each staged tree is verified file-by-file (reviewed set, byte identity after
restoring the three recorded edits, fixture files equal to templates, verified symlinks to the
canonical checkout) and scanned, links followed, for the general-board selector; the only
occurrence in the repository is the body that the stage replaces. Compiler source lists are mapped
through the links and rejected if they include the original package or an unexpected directory.

## Intentional deviations and notes

- `-vet-packages:main,pasteboard` is added to the replay build because the pinned `quint-odin`
  does not pass `-vet` (recorded in `.raven/backpressure-replay-checks.log`).
- The consumer's `main` is replaced in stage by exactly one span; both consumer binaries get
  `otool -L` checks, and the staged one also runs under a tracking allocator.
- `native` allows `ime` and `replay` allows `vendor/raven/quint-odin` as the only extra local
  dependencies; `paths` is accepted only together with `text/interleave_test.odin`.
