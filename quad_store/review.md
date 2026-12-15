# Review: `quad_store` Extraction, Proofs, Model Replay, and Verification

## Verdict

**Approved.**

The `quad_store` package implementation, Lean arithmetic proofs and executable oracle correspondence, Quint lifecycle model and Rust-backend ITF replay, independent external consumer and runner, real-Metal 1x/2x readback and command-count suites, and fail-closed verification gate (`quad_store/check.py`) satisfy all invariants and requirements in `quad_store/design.md`, `quad_store/design-review.md`, `AGENTS.md`, and `odin-package-design`. All evidence in `.raven/quad_store-check.log` and `.raven/quad_store.5t6r77wl/` is current (all `quad_store/` source files predate the run start timestamp) and every one of the 126 recorded commands reached terminal exit with complete logs.

---

## Verification Evidence Audited

- **Top-level gate log:** `.raven/quad_store-check.log` (`mise exec -- python -B quad_store/check.py`, `PASS`, `exit 0`).
- **Evidence directory & manifest:** `.raven/quad_store.5t6r77wl/manifest.json` (`overall_exit: 0`, `error: null`, `126` commands, `16` pinned sources unchanged across controls).
- **Toolchain & host:**
  - Odin `dev-2026-12-nightly:709b1cf` (`logs/001-odin-version.log`, exit 0)
  - Quint `0.35.0` (`logs/002-quint-version.log`, exit 0)
  - Lean `4.36.0` (`logs/003-lean-version.log`, exit 0)
  - Hardware: Apple M4, 1 physical GPU, Metal 4 (`logs/004-device-info.log`, exit 0). Single-device limitation is recorded explicitly; encoder-device rejection is verified deterministically via the comparison-only identity hook.
- **Scope & workspace hygiene:** `git diff --stat` is empty; no consumers or other Gekko packages were edited, no new shaders or dependencies were introduced, and scratch directories are isolated via `scripts/odin_paths.py` and cleaned on exit.

---

## Detailed Audit Against Design and Baseline

### 1. API, Implementation, and Parity (`checks.odin`, `store.odin`, `hooks.odin`)

- **Public surface & ABI:** `STRIDE :: 32`, `RUN_ALIGNMENT :: 8`, `MAX_RECORDS :: min(int(max(u32)), max(int) / STRIDE)`, `Error` ordinals `0..12`, `Delta` (`u64` fields), `Record` (`#align(16)`, 32 bytes, compile-time `#assert` parity with `metal.Quad_Constants` and shader layout checked against `metal/shaders.metal`), `Store`, and all six public procedures (`init`, `prepare`, `upload`, `validate_range`, `encode`, `destroy`) match `quad_store/design.md` exactly.
- **Geometry & record preparation:** `prepare` enforces exact integer containment (`box_ok`), `gpu.color_valid`, and positive alpha, preserves straight RGBA bit-for-bit including `-0.0` in RGB, and routes extents `> 2^53` through the `@(private = "file", cold, optimization_mode = "none") #force_no_inline` `prepare_wide` routine (matching `metal/pack.odin` to prevent arm64 `scvtf.2d + fcvtn` double rounding). Bit-exact parity against an unoptimized integer-only round-to-nearest-even reference passes in both `-o:none` and `-o:speed`.
- **Guard ordering & failure handling:**
  - `init`: `Invalid_Store` -> `Already_Initialized` (beats invalid renderer) -> non-zero fields (`Invalid_Store`) -> `gpu.ready` (`Not_Ready`) -> `r.pipeline->device() != r.device` (`Wrong_Device`), leaving storage untouched on failure and allocating no buffer.
  - `upload`: `storage_check` -> immediate `s.live = 0` -> `owner_check` -> `alloc_check` -> `upload_plan` -> empty returns `({}, .None)` with retained capacity after querying `L` -> `raw_data(records) == nil` (`Invalid_Data`) before allocation/copy -> single `mem.copy` on reuse or growth -> atomic publication of `buffer, mapped, capacity = want, live = n` -> single release of replaced buffer. Failed candidate allocations (`Nil_Buffer`, `Cand_Foreign`, `Cand_Mode`, `Cand_Short`, `Cand_Nil_Contents`) release the candidate once, keep the prior buffer/capacity for retry, leave `live == 0`, and return zero `Delta`.
  - `validate_range` and `encode`: shared `guards` -> (`Invalid_Encoder` -> `Wrong_Device` for `encode`) -> `range_check`/`range_plan` before any setter. When `live == 0`, every range deterministically returns `Invalid_Range` with zero native calls. Accepted `encode` issues exactly `setRenderPipelineState`, `setVertexBuffer(s.buffer, NS.UInteger(offset), 0)`, and `drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(count))`, preserving application viewport and scissor and leaving bindings dirty.
  - `destroy`: nil-safe, idempotent, releases only an initialized store's owned buffer once without touching the renderer, zeroes all fields, and permits re-`init`.
- **Autorelease pools & warm paths:** Scoped autorelease pools wrap `init` pipeline query, growth acquisition/release, and `destroy` release; warm upload reuse, `validate_range`, and `encode` perform zero heap allocations (`warm_paths_do_not_allocate`) and create no autoreleased temporaries.
- **Test hook gating:** `#config(QUAD_STORE_TEST_HOOKS, false)` keeps all hook probes, counters, and `Test_*` exports out of production and consumer builds, verified by 13 negative external compile checks (`logs/020..032`, all failing with expected symbol errors).

### 2. Package Boundaries & External Consumer (`consumer/`, `consumer_runner/`)

- **Native-free client:** `quad_store/consumer/consumer.odin` imports only `../../gpu` and `..`; no `metal`, `vendor:darwin/Metal`, `Foundation`, selectors, shader constants, or private/internal fields appear anywhere in the client.
- **Dependency closure & linkage:**
  - `deps.py` on `quad_store` (`logs/016`, exit 0) and `quad_store/consumer` (`logs/017`, exit 0) report exact closures `{gpu, metal, quad_store}` and `{gpu, metal, quad_store, quad_store/consumer}`, forbidding `window`, `ui`, `bridge`, `paths`, `text`, `shapes`, and `vendor`.
  - Reverse-edge checks (`logs/018-reverse-gpu.log`, `logs/019-reverse-metal.log`) confirm neither `gpu` nor `metal` reaches `quad_store`.
  - Normal build closures distinguish compiler-listed sibling dependency `*_test.odin` files (`gpu/pass_test.odin`, `metal/*_test.odin`) while proving `quad_store/*_test.odin` (`#+test`) never enter non-test builds.
  - `otool -L` on `runner-{none,speed}` and `replay-{none,speed}` (`logs/009, 014, 047, 060`) links only Apple system libraries/frameworks (`libobjc`, `CoreFoundation`, `CoreGraphics`, `Foundation`, `Metal`, `libSystem`), with no `AppKit` or `CoreText`.
- **External readback execution (hooks off):** `runner-none` (`logs/010`) and `runner-speed` (`logs/015`) both pass 1x and 2x BGRA8Unorm byte-exact parity against `gpu.emit_quads` across growth, reuse, cached re-encode, and invisible frames with `creations=2 uploads=3 bytes=13440`, `outstanding=0`, `code=0`, and clean Metal validation (only the benign `Metal API Validation Enabled` banner).

### 3. Lean Proofs & Executable Correspondence (`Bounds.lean`, `BoundsDriver.lean`, `oracle_test.odin`)

- **Proof audit:** `.raven/raven lean prove quad_store/Bounds.lean` (`logs/033`, exit 0) reports `axiom audit ok: quad_store/Bounds.lean (199 declarations, 186 theorems, only propext/Classical.choice/Quot.sound)` with zero warnings and no `sorry`/`axiom`/`partial`/`unsafe`/`IO`. `.raven/raven lean olean` (`logs/034`, exit 0) publishes the audited `.olean`.
- **Proof obligations covered:** `clampLimit_range`, `satDouble_{range,mul_safe,exact,ge}`, `size_{ok_iff,mul_safe,bytes_exact}`, `grow_{ok_iff,covers,cap,keeps,monotone,geometric,floor,bytes_exact}`, `step_{inv,failure,success,empty}`, `range_{ok_iff,empty_invalid,contained,intermediates,live_mul_safe,diff_safe,first_mul_safe,count_mul_safe,sub_safe,needs_live,mapping}`, `draw_index_bounds` (proving `iid`, `first`, `count`, `first + iid` in `[0, U32_MAX]`, `first + iid < live`, and per-instance 32-byte containment inside `32*live <= capacity`), `box_{ok_iff,contained}`, and `offset_aligned`.
- **Executable correspondence:** `BoundsDriver.lean` (`logs/035`, exit 0, `-DwarningAsError=true`) evaluated all `20,991` manifest rows (`dbl: 119`, `clamp: 15`, `size: 437`, `grow: 2,704`, `range: 11,288`, `box: 6,300`, `chain: 128`). Production `checks.odin` helpers matched all `20,991` Lean rows byte-for-byte in both `-o:none` and `-o:speed` (`actual_rows_none: 20991`, `actual_rows_speed: 20991`).

### 4. Quint Lifecycle Model & ITF Replay (`lifecycle.qnt`, `replay/main.odin`)

- **Model checking & trace generation:** `.raven/raven quint check` (`logs/036`, exit 0), 7 directed Rust-backend scenarios (`logs/037..043`: `scenCold`, `scenGrowth`, `scenFaults`, `scenSpans`, `scenDevices`, `scenReinit`, `scenDrain`; 156 states covering all 17 operations and all 9 reachable error codes), and random simulation via `.raven/raven quint simulate ... safe 32 40 42` (`logs/044`, exit 0; 32 traces / 1,312 states).
- **Replay correspondence:** Replayed through the public `quad_store` operations under `MTL_DEBUG_LAYER=1` and a tracking allocator in both `-o:none` and `-o:speed` (`logs/048, 049, 061, 062`: `REPLAY traces=7 steps=156`, `REPLAY traces=32 steps=1312`, zero leaks, balanced acquisitions/releases).
- **Negative trace rejection:** 8 malformed/corrupted ITF checks per mode (`logs/050..057`, `logs/063..070`) all failed with the expected diagnostics (`action bogus`, `missing states`, `step 0`, `field res`, `field eff`, `field st.acq`, `field st.live`, malformed JSON).

### 5. Unit Tests, GPU Readbacks, and Targeted Semantic Controls

- **Unit & GPU test suite:** `34` tests executed with `-vet`, `QUAD_STORE_TEST_HOOKS=true`, `ODIN_TEST_TRACK_MEMORY=true`, `ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, `ODIN_TEST_THREADS=1`, and `MTL_DEBUG_LAYER=1` in both `-o:none` (`logs/045`, exit 0) and `-o:speed` (`logs/058`, exit 0), with zero memory leaks, zero bad frees, and zero Metal diagnostics beyond the validation-enabled banner.
- **Readback coverage:** 1x and 2x BGRA8Unorm byte-exact parity against `gpu.emit_quads` for ordered overlapping translucent fills (forward and reverse order proven distinct), translucent paint over translucent clear (`alpha = 0.5`), fractional clips and half-pixel ties, misses consuming no slots/padding, nonzero 8-aligned offsets behind magenta sentinel padding and tail records with intervening draws, contiguous counts `1, 127, 128, 129, 255, 256, 257`, analytic CPU painter (0-step opaque with Y-orientation check, <=1-step blended), application scissor preservation (`readback_test.odin`), growth parity, and failed-growth zero-draw readback.
- **Semantic controls (`logs/071..126`):** All `22` controls (15 unit/readback/oracle mutants, 6 replay mutants, and 1 corrupted-ITF control) ran only after the full unmodified baseline passed, verified pristine-copy pass on isolated `.raven/quad_store.5t6r77wl/mut/<case>/` replicas with read-only sibling symlinks, and then failed on the mutated copy with the targeted assertion/correspondence diagnostic (no build errors or crashes).

### 6. Documentation & Migration Map

- `quad_store/design.md` and `quad_store/implementation.md` document the concrete coordinator migration map (`painter.odin`, `build.odin`, `prepare.odin`, `encode.odin`, retirement/error mapping), lifetimes, quiescence precondition, failure handling, and zero invented benchmark claims.

---

## Non-Blocking Notes

1. In `quad_store/implementation.md` line 55, the migration-map summary mentions `gpu.pixel_box(...)`; the actual Gekko `gpu` procedure name (used correctly in `quad_store/design.md`, `quad_store/consumer/consumer.odin`, and `quad_store/rig_test.odin`) is `gpu.quad_pixel_box(...)`.
2. In `quad_store/readback_test.odin` line 171, the comment on the post-failure retry says `"the new span draws"` while the lines assert `upload` and `validate_range` (real GPU draw parity after growth is already verified directly in `growth_between_scenes_keeps_parity` in the same file).
