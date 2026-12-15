# Offscreen GPU Test Fixtures — Design Review (Round 2)

## Verdict

**APPROVE** (`approved: true`).

All five blocking findings and all three non-blocking hardening notes from the Round 1 review have been resolved cleanly in [design.md](file:///Users/taco/gits/tacogips/gekko/gputest/design.md), with no new parity, feasibility, bounds, ownership, or verification defects introduced. The design is ready for implementation.

## Scope & Reference Basis

Re-audited the revised [design.md](file:///Users/taco/gits/tacogips/gekko/gputest/design.md) against:
- **Gekko packages:** `gpu/{pass,resources,pass_test}.odin`, `metal/{renderer,pack}.odin`, `paths/{encode,painter}.odin`, `text/{interleave,painter}.odin`, `images/Decisions.lean`, `ODIN-PACKAGES.md`, `AGENTS.md`, and `.agents/skills/odin-package-design/{SKILL.md,scripts/deps.py}`.
- **Frozen references under `.raven/gputest-reference/`:**
  - `bukko/tests/canvas_view/bench_interleave/{main,observer,scenes}.odin`
  - `bukko/odin/reader_window/gpu_test.odin`
  - `bukko/tests/pdf_reader_integration/main.odin`
  - `emaki/odin/pdf_reader/{frame.odin,helpers_test.odin,metal_test.odin,metal_overlay_test.odin,fractional_test.odin,differential_test.odin,round2_test.odin}`
  - `emaki/odin/bento_view/{encode.odin,painter_test.odin,painter_life_test.odin,tests/render_consumer/{render_test,cost_test}.odin}`
- **Pinned toolchain & Raven contracts:** Odin `dev-2026-12` (`core:sys/darwin/ObjectiveC/{objc,subclass}.odin`, `vendor:darwin/Metal/MTLCommand.odin`), `vendor/raven/cli/{lean,quint}.odin`, `vendor/raven/lean-odin/audit_axioms.py`, and `vendor/raven/quint-odin/{driver,itf,json_strict,contract,replay}.odin`.

Only `gputest/design-review.md` was written in this review.

---

## Resolution of Round 1 Blocking Findings

1. **2D texture dimension cap & finite `Clear_Color` checks (`design.md:33, 46, 152`):** Resolved. Enforces `1..=16384` on both axes before readback arithmetic and `newTextureWithDescriptor` in `make_color`, `make_diagnostic_pass`, `begin`, and `stage_bgra`; validates native `NS.UInteger` dimensions against `1..=16384` before narrowing or calling `gpu.check_overlay`; rejects `NaN`/`±Inf` clear channels with `.Bad_Input` for `.Clear` in `pass`, `open`, and `clear_sync` (before command creation) while `.Load` ignores clear.
2. **`handle(&command)` phases, `pass`/`Diagnostic_Pass`/`stage_bgra`, and `gpu` boundary (`design.md:10, 23, 35-38, 65-73, 139`):** Resolved.
   - `handle(&command)` is explicitly permitted in `.Recording`, `.Encoding`, and `.Sealed` (encoding borrows restricted to `.Recording` with no active encoder; completion registration permitted in all three), matching `emaki/odin/pdf_reader`'s `ticket_submit` flow (`metal_test.odin:227`, `metal_overlay_test.odin:708-709, 826`) and post-stage registration.
   - `pass(&command, load, clear)` specifies one retained descriptor slot per command in `.Recording`, resetting attachment 0 to the pinned texture and `.Store`, setting `.Load` or `.Clear` + `clearColor`, starting from `gpu.overlay_pass`; `open` explicitly restores full viewport and scissor after `gpu.begin_clear` (matching `gpu/pass.odin:107-114`).
   - `Diagnostic_Pass` defines `make_diagnostic_pass` (`.RGBA`, `.Sample_Only`, `.BGRA`, `.Missing`), `diagnostic_pass`, and `release_diagnostic_pass`, tracked in `Fixture.children` even for `.Missing`.
   - `stage_bgra` handles `.Shared` and `.Private` identically (`Recording -> Sealed`, `staged = true`), rejects duplicate stage with `.Phase`, and `take_bgra` rejects unstaged `.Private` with `.Not_Staged` without marking `consumed`.
   - Boundary statement (`design.md:10`) accurately cites `gpu.renderer_init`/`gpu.renderer_destroy` and the true private `../metal` dependencies (`metal.Encode_Stats`, `metal.PIXEL_FORMAT`).
3. **Observer lifetime, allocator policy, `observe` contract, and forwarding (`design.md:20, 28, 29, 40, 117-126, 152`):** Resolved.
   - Scope control block retains `active_real_enc` (+1) independently of encoder proxies and never retains an encoder proxy (acyclic); single-end protocol covers normal end, proxy allocation failure, and early-return unwind even after nested autorelease-pool proxy deallocation; overlapping opens, duplicate ends, and use-after-end are rejected under lock without calling Metal.
   - Inline owner storage removes caller allocator from `init(&fixture)` and guarantees zero Odin root/temp allocations across `begin`, `handle`, `pass`, `open`, `end`, `commit`, `wait`, `discard`, and `close` (preserving `cost_test.odin` parity), while observer control blocks live on the thread-safe process-lifetime C heap with atomic refcount and atomic live-block balance.
   - Full `observe` signature, `Counts` and `Event` schemas, event buffer overflow handling, saturating arithmetic fault, and mutually exclusive exit-phase rules (including `opens == 0` read-only callback failure -> `.Recording` vs `opens > 0` callback failure -> `.Discard_Required`) are completely specified.
   - `forwardingTargetForSelector:` checks owner thread, open scope, and valid receiver under lock and returns `nil` when closed/off-thread/ended; `[super dealloc]` uses a non-variadic cast of `ObjC.objc_msgSendSuper`; Mach `task_info` enforces `#assert(size_of(Mach_Task_Basic_Info) == 48)`, `mach_task_self_ != 0`, and `count >= 12`.
4. **`gputest/lifecycle` schema, pointer-owner identity/generations, and deterministic Quint (`design.md:54-76, 153`):** Resolved.
   - Pointer-passed owners bind `self_ptr` and creating thread on first acquisition, reject value copies and cross-thread use, preserve identity and last generation across cleanup, assign from a fixture-local monotonic `next_gen` (refusing `max(u64)` with `.Overflow` before effects), and cross-check `(fixture_ptr, fixture_gen)`, `(color_ptr, color_gen)`, and reciprocal `pin_cmd_gen`.
   - Complete bounded snapshot (`F`, `C[2]`, `D`, `K[2]`), step tuple, effect counters (`open == end` balanced across fixture encoders, `discard` in `.Encoding`, and `observe_exit` unwind), guard precedence, and full transition table are specified.
   - `quint test` includes `--backend rust --seed 47 --max-samples 1`.
5. **Verification checkability & migration map (`design.md:82-101, 134-142, 149-162`):** Resolved.
   - Gate 1 enumerates all 13 existing Gekko production packages checked with `--forbid gputest`, avoids the `deps.py` subtree trap for `gputest/replay` via `--require gputest/lifecycle --forbid gpu --forbid metal` plus exact directory-set match `{gputest/replay, gputest/lifecycle, vendor/raven/quint-odin}` (verified: `vendor/raven/quint-odin` imports only `base:*` and `core:*`).
   - Readback small-limit semantics (`limit = 256` vs `limit = 511`) are explicit, and `gputest/Readback.lean` includes a total `def main : IO Unit` (matching `images/Decisions.lean`) to cross-check `Lean == Odin (-o:none & -o:speed) == independent Python`.
   - Gate 6 specifies exact CLI/file contracts and exit codes (`0`/`2`/`3`/`1`) for `replay --itf FILE`, `vectors --expect FILE`, and `consumer --expect FILE` against unmodified hash-checked baseline binaries. All oracle math for the 128-quad / 1-path / 1-sprite mixed pass (`4` vertex uploads / `4192` bytes, `1` fragment upload / `64` bytes, `4` draws / `130` instances; zero-based event indices `1` and `2` are the first `Vertex` upload and `Draw_Instanced` draw; opaque red clear BGRA `(0, 0, 255, 255)` has `pixel[0] == 0`) was verified against `metal/renderer.odin`, `paths/encode.odin`, and `text/painter.odin`.
   - Migration map includes `bukko/tests/canvas_view/bench_interleave/scenes.odin`, in-place owner initialization for `pass_begin`/rigs, and zero-allocation preservation for `cost_test.odin`.

---

## Implementation Notes (Non-Blocking)

- **Python independent readback oracle (`design.md:82, 96, 98`):** In `gputest/check.py`, make sure the independent arbitrary-precision Python check tests the safe rounded addition condition (`4 * w + 255 <= limit`) directly (rather than only `ceil(4*w/256)*256*h <= limit`), so it matches Lean and Odin's `add` rejection at small limits where `limit % 256 != 255` (e.g., `limit = 256, w = 1..64`).
- **Last-pixel offset convention (`design.md:98`):** Pin one consistent byte-offset definition (pixel start byte `(h-1)*stride + 4*(w-1)` vs last channel byte `+ 3`) across `Readback.lean`, Odin `vectors`, and Python so the TSV columns agree exactly.
- **`vectors` executable boundary (`design.md:7, 98, 159`):** Exporting the pure integer readback plan/offset helper from `gputest` (taking/returning plain integers and enums only, leaking zero native types) lets `vectors` exercise the exact production decision code without duplicating arithmetic.
- **`observe_exit` trace constraint (`design.md:70, 119`):** In `gputest/lifecycle.qnt`, constrain `imbalance => opens > 0` on `observe_exit` since an unended real encoder can exist only when at least one real render encoder was opened during the scope.
