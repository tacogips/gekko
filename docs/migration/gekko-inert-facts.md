# gekko-inert-facts: a refused inert sample says what it saw

Base commit: f951db7. Scratch sources, prototype and logs: the shared notes directory of this slice (`prototype/`, `evidence/`).

## Result of the investigation

**The Bukko failure did not reproduce, and its cause is not proven.** No refused sample was captured. The rule therefore stays exactly as strict as today. This slice makes the next refusal explain itself. It does not claim to stop the flake.

### Measurements (2026-12-26, 10 cores, load average 16 to 34, other checks running, at most two own jobs)

Each session sample reads policy, active, running, key window and visible windows, then calls `window.unattended_process_inert()`. So the policy is read twice per sample. Samples were taken in init, service, draw and close.

| Command | Sessions | Samples | Refused |
|---|---|---|---|
| `probe.bin 5 20` | 1 | 23,340 | 0 |
| two concurrent `probe.bin 25 40` | 2 | 262,480 | 0 |
| `probe.bin 25 40` beside a loop of `probe.bin 0.05 5` | 1 + 202 | 136,030 | 0 |
| two concurrent loops of `probe.bin 0.3 60`, 45 s | 266 | 309,480 | 0 |
| **Hidden Gekko sessions, total** | **472** | **731,330** | **0** |
| windowless `start 0.05` and `start 0.3` loops, reads from the moment Accessory is set, 40 s | 440 processes | 701,314 | 0 |

The earlier rate (3 of 191,916) would have given about 11 in the session runs. Something in that setup is missing here: the real Bukko smokes were not run, because they live in another repository. A fresh unbundled process reads 2 until its policy is set (440 of 440 processes), so an early sample is one possible source of the earlier 3. The order of that probe's setup is not known.

### What the policy value means (AppKit of macOS 26.5.2, build 25F84, disassembled)

- `-[NSApplication activationPolicy]` creates a new `NSRunningApplication` for each call and asks LaunchServices (`_LSCopyApplicationInformation`). A read took 66 to 101 µs on average, 2 ms at most. It is the only fact here that is not AppKit's own state in this process, so it is the only one another process can change between two reads.
- The mapping is `Foreground` 0, `UIElement` 1, `BackgroundOnly` 2. A failed lookup or an unknown type gives **-1**, not 2. So 2 is a positive answer, never a disguised error, and -1 must always be refused.
- Forcing the policy to 2 inside a hidden session gives `policy=2 active=false running=false key=false windows=1 visible=0`, with key, main and visible of the window false. That is Bukko's symptom. It shows the inference is consistent, not that it is the cause: a second visible AppKit window in the process would give the same symptom, and today's code cannot tell the two apart.

These are private details, used as evidence only. No code may depend on them.

### Is Prohibited as inert as Accessory?

By Apple's documentation, yes: `prohibited` "may not create windows or be activated", while `accessory` "may be activated programmatically or by clicking on one of its windows". Acceptance is still not made here, because the condition for it (captured facts) is not met.

**If refused facts are captured later** in a hidden Gekko or Bukko session and read `exists`, `policy=2`, everything else clear, the prepared change is one line in `unattended_facts_inert`: accept policy 1 or 2. The table then accepts two rows, and its `prohibited` control is replaced by two controls that accept 0 and -1. `unattended_singleton_probe` does not change. Any other captured facts need their own analysis.

## Current gap

- `window/unattended_observe.odin:64-72`: six questions joined by `&&` and reduced to one bool. A refusal cannot say which was false, and a second read to find out may see another answer.
- `window/unattended_darwin.odin:91-100`: the preflight reads the same facts with its own copy of the code.
- `window/resident_unattended.odin:178` and `:343`: a refused sample latches `Bad_Config` for the scope with "unattended resident scope failed", or returns a bare `Bad_Config`.
- `tests/unattended_window/consumer/main.odin:104` and `tests/resident_unattended/consumer/main.odin:133` print only "process not inert".
- `verify:unattended-window` exists (`mise.toml:256`) and passes at base in 28 s, but it is only in `extra` of `check-runner.toml`, not in `[tasks.test]`. (This section describes the base commit.)

## User journey

A client samples a hidden session. On a refusal it prints one line from the same reading:

```
process not inert at draw: exists=true policy=2 active=false running=false key=false windows=1 visible=0 classes=[]
```

Existing callers of `unattended_process_inert()` need no change.

## Invariants

- I1. One procedure asks AppKit. Each question is asked once per reading (`isVisible` once per window). Decision and text only use the returned value.
- I2. The decision accepts exactly: exists, policy 1 or 2, not active, not running, no key window, no visible window. The zero value is refused.
- I3. Choosing or reusing the singleton and entering a resident scope go through `unattended_singleton_decide`. A later change to the observation rule cannot reach them.
- I4. No retry, sleep, second reading or ignored refusal. A refused sample still latches the resident scope.
- I5. Reading creates and changes nothing. No NSApp gives `exists=false`.

One reading is not atomic with LaunchServices: it is one pass on the main thread.

## API and ownership (package `window`)

New `window/unattended_facts.odin`, without Apple imports. The prototype file is the exact content:

```odin
UNATTENDED_FACT_CLASSES :: 4
UNATTENDED_CLASS_BYTES :: 48
UNATTENDED_POLICY_ACCESSORY :: 1

Unattended_Class_Name :: struct {bytes: [UNATTENDED_CLASS_BYTES]u8, len: int}

Unattended_Process_Facts :: struct {
	exists: bool, policy: int, active, running, key_window: bool,
	windows, visible_windows: int, // visible_windows counts all, also beyond the names kept
	visible_classes: [UNATTENDED_FACT_CLASSES]Unattended_Class_Name,
}

unattended_facts_inert     :: proc(f: Unattended_Process_Facts) -> bool
unattended_singleton_probe :: proc(f: Unattended_Process_Facts) -> Singleton_Probe
unattended_facts_text      :: proc(buf: []u8, f: Unattended_Process_Facts) -> string // borrows buf, cut to fit
```

In `window/unattended_observe.odin`:

```odin
unattended_process_facts :: proc() -> Unattended_Process_Facts // main thread
@(private) unattended_facts_of :: proc(app: ^NS.Object) -> Unattended_Process_Facts
unattended_process_inert :: proc() -> bool // unattended_facts_inert(unattended_process_facts())
```

Everything is a plain value: no allocation, no thread, no retained object. Class names are copied, because a class made at run time can be disposed. Long names are cut at 48 bytes and names beyond four are only counted. The only failure is "no application" or "no window list" (zero windows). The package gains no import outside `core:` and `base:`.

## Tests

`window/unattended_facts_test.odin` (prototype file, three tests, passing):

1. `unattended_facts_truth_table`: exists (2) x policy -1, 0, 1, 2, 3 (5) x active, running, key (8) x visible 0, 1, 5 (3) = 240 rows, exactly 1 accepted.
2. `unattended_facts_singleton_stays_strict`: policies -1, 0, 2 and 3 give `Reject_Config`; running gives `Reject_Nested`; active, key and visible give `Reject_Config`; only Accessory gives `Reuse`.
3. `unattended_facts_come_from_one_reading`: an Objective-C stand-in for the application counts each question, and answers the second one differently. After reading, deciding and formatting, the counts are 1, 1, 1, 1, 1 and 6 for six windows. Also covers five visible windows with four names, a cut name, and nil. The window objects are plain NSObjects.

Mutation controls, each on its own scratch copy. Exactly the named test must fail (`visible` fails two):

| Control | Change | Failing test |
|---|---|---|
| exists, policy, active, running, key | drop that predicate | 1 |
| visible | drop that predicate | 1 and 3 |
| prohibited | also accept policy 2 | 1 |
| singleton | `==` to `>=` in `unattended_singleton_probe` | 2 |
| reread | read the policy a second time | 3 |

All nine failed as listed in the prototype, and the pristine copy passed (`prototype/mut.py`, 6 s for ten builds with two workers).

Native scenarios added to `tests/unattended_window/consumer`:

- `refusal`: in a service call the client sets policy 2, takes one reading and restores 1. Expect policy 2, all else clear, not inert, the text containing `policy=2 `, then an inert reading. Nothing is shown.
- `load`: one hidden session of five seconds, 20 readings per service call and one per draw and close. Two processes run concurrently. Every refusal prints its text and fails the check. This is also the reproduction tool.

Lean and Quint: no new model. The decision is one expression over finite values that the table covers.

## Mise task

`mise.toml`, replacing the current entry:

```toml
[tasks."verify:unattended-window"]
description = "Verify Config.unattended: no ordering, activation or focus, one reading of the process facts, real Metal frames, Lean and Quint replay, controls (ten-minute limit)"
depends = ["build:raven"]
run = "python -B tests/unattended_window/check.py"
```

Add `"verify:unattended-window"` to `[tasks.test]` `depends` after `"verify:unattended-status-item"`, and remove it from `extra` in `check-runner.toml`. Its `exclusive = ["screen"]` entry stays.

## Implementation instructions

1. Copy `prototype/unattended_facts.odin` and `prototype/unattended_facts_test.odin` to `window/`. Apply `prototype/patch.py` (argument: the checkout) to change `window/unattended_observe.odin`, and compare it with the prototype copy.
2. `window/unattended_darwin.odin`: in `ak_unattended_preflight` replace the `probe` block with `probe := unattended_singleton_probe(unattended_facts_of(app))`. Delete `app_any_visible_window`, which then has no user. Leave the `Create` branch and its read-back as they are.
3. `window/resident_unattended.odin`:
   - `Rdu` gets `refused: Unattended_Process_Facts` and `refusal: bool` (the first refused reading of the scope).
   - `rdu_verify`: return false for a changed forbidden count first. Then take one reading; if it is not inert, store it when `refusal` is false, set `refusal`, and return false.
   - `rdu_latch`: for `.Violate` with `refusal` set, pass `unattended_facts_text` of the stored facts (stack buffer of `DIAG_CAPACITY` bytes, copied by `window_fail`) instead of the fixed message.
   - Add `rdu_describe(d, r: ^Result)`: if `refusal` is set, `r.failure == .Bad_Config` and `r.diag_len == 0`, write the text into `r.diag` and set `diag_len`. Call it in `rdu_deliver_ended` after `ended_res.failure = out` and in `rdu_result` after `r.failure = out`.
   - Entry: replace the `unattended_process_inert()` test with one reading and `unattended_singleton_decide(unattended_singleton_probe(facts)) != .Reuse`. On refusal release the claim and return `Bad_Config` with the text in `diag`.
   - Do not change `rdu_decide`, the latch or any bound.
4. `window/resident_unattended_test.odin`: add `rdu_refused_facts_reach_the_result`. With the fake backend, set `refused` (`exists`, policy 2) and `refusal` from the script, and call `rdu_latch(&s.d, .Violate)`, once in Idle and once in Live. Expect `Bad_Config` and a `result_diag` containing `policy=2 ` both times. In a third run without `refusal`, the Live result keeps the fixed message. Add the name to `UNIT_TESTS` in `tests/resident_unattended/check.py`.
5. `tests/resident_unattended/check.py` hygiene: replace the needle `unattended_process_inert()` with `unattended_process_facts()` and `unattended_singleton_decide(`.
6. Consumers: `inert` in `tests/unattended_window/consumer/main.odin` and `witness` in `tests/resident_unattended/consumer/main.odin` take one reading, derive `exists` and the decision from it, and put the text in the failure message. Do not change the `WIT` line.
7. Add the scenarios `refusal` and `load` to the first consumer, its usage text and `parse_scenario`. `load` prints `LOAD samples=N refused=N` and `refusal` prints `REFUSAL <text>`. Turn `g_check_inert` off only between setting policy 2 and restoring 1.
8. `tests/unattended_window/check.py`:
   - Add the three test names to `UNIT_TESTS`, and `unattended_facts.odin` to the hygiene files.
   - Hygiene: `"activationPolicy"` occurs once in `unattended_observe.odin`.
   - Run `refusal` like the other scenarios. Run `load` as two concurrent processes with distinct log names; require exit 0, `refused=0` and at least 1,000 samples each. Take the command number under a lock.
   - Add the nine controls and one pristine run with two workers, using `MODES["checked"]`. Copy `window`, `metal`, `ime`, `text` and `paths` and link `vendor`, as `stage_replay` does. Require one anchor each, three tests run, and exactly the listed failing tests. A compile error is a failed control.
   - Update the docstring.
9. Edit `mise.toml` and `check-runner.toml` as above. Run the task once through `mise run check -- verify:unattended-window`. If the runner's sandbox kills it for an undeclared read, add `reads = ["."]` with a comment naming the reader.
10. Reproduce with the shipped code: two concurrent `load` processes, repeated for about one minute. Record command, load average, samples and refusals in this file. If a refusal is captured, record its line. Only for `policy=2` with all else clear, apply the change prepared above; otherwise leave the rule.
11. Run, at most two at a time: `test:window`, `verify:unattended-window`, `verify:resident-unattended`, `verify:unattended-status-item`, `verify:safety`, `verify:packages`, `verify:check-modes`, and the shared `odin-safety/check.py --base f951db7`. Report each exit status.

## Implementation results (2026-12-26)

Implemented as designed. The observation rule is unchanged: Accessory only.

Reproduction with the shipped code: two concurrent `consumer-checked --scenario load` processes (the `-o:none -debug` build made by `verify:unattended-window`, `MTL_DEBUG_LAYER=1`), repeated for 60 s. 24 sessions, 299,782 readings, **0 refused**, no nonzero exit. Load average 3.5 to 10, lower than in the investigation, so this adds little evidence. The check itself ran two more such sessions (12,478 readings each, 0 refused). The failure still has not reproduced and its cause is not proven.

The `refusal` scenario reported `exists=true policy=2 active=false running=false key=false windows=1 visible=0 classes=[]`.

## Gekko gaps

None. No duplicated code between Emaki and Bukko was examined in this slice.

## Left open

- The scenario `load` would fail the suite on a real transient. That is intended: it prints the facts.
- `window` already fails `-vet-atomic-access` at `window/fake.odin:163`. Not part of this slice.

## Decision: Prohibited is accepted (2026-12-28)

The condition named above is met. Three refusals were captured in hidden sessions (base eaac6e6, the landing of another change; both processes of one pair in the same instant):

```
process not inert at draw: exists=true policy=2 active=false running=false key=false windows=1 visible=0 classes=[]
process not inert at draw: exists=true policy=2 active=false running=false key=false windows=1 visible=0 classes=[]
process not inert at after load return: exists=true policy=2 active=false running=false key=false windows=0 visible=0 classes=[]
```

`unattended_facts_inert` now accepts policy 1 or 2 (`UNATTENDED_POLICY_PROHIBITED`); 0, -1 and every other value stay refused, as do the other facts. The table accepts 2 of 240 rows. The `prohibited` mutation control is replaced by `regular` (also accepts 0) and `unknown` (also accepts -1). `unattended_singleton_probe` is unchanged: choosing and reusing the singleton stays Accessory only. There is still one reading per decision, with no retry. The `refusal` scenario reads the forced policy 2 as accepted and shows a refusal with a hand-made value of policy 0. Invariant I2 above now reads "policy 1 or 2".

## Fresh start (batch 8)

The earlier `clean-close` refusals had `exists=true policy=2 active=false running=false key=false windows=0 visible=0`.
A base build instrumented at the Create refusal and the final implementation both completed 600 of 600 fresh starts when interleaved at one-minute load averages 10.07–16.76. No base refusal was captured in that comparison.

A trial using one policy write returned Bad_Config in 2 of 600 starts. Both results had `exists=true policy=2 active=false running=false key=false windows=0 visible=0 classes=[]`, so the inert observation had passed and the policy write had returned false. A fresh start now attempts the write at most three times and reads the post-write facts once. A successful write plus an inert observation admits the newly created application. Existing applications still require Accessory for reuse. Resident entry shares this start procedure and its diagnostic.
