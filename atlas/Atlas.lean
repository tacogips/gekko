/-
  Checked arithmetic, bounds and batch decisions of the Gekko atlas package
  (atlas/design.md, "Checked data path" and "Proof correspondence"; atlas/checks.odin and the
  emission loop in atlas/atlas.odin).

  Scope. The pure decisions the production code calls directly:
    region_ok / upload_check   -> uploadCode        (first-failure order of `upload`)
    draw_geometry / origin_ok  -> drawCode
    facts_ok                   -> verifyCode
    target_native_ok           -> targetCode
    batch_flush                -> flushCode
  and the batch plan the emission loop follows: `split` (flush rule), `runs` (maximal
  equal-scissor runs), `plan` (ordered bind, upload, scissor and draw events) and `statsOf`.
  The Odin tests run the same manifest rows through production and compare with
  atlas/AtlasDriver.lean field by field (ATLAS_CASES / ATLAS_ORACLE). These theorems do NOT
  cover GPU rasterization, blending, floating point, native object lifetime or caller
  synchronization, and they do not verify the compiler, driver or GPU.

  Encoding. Odin bools are Nat codes 0/1, errors are the package order
    0 None, 1 Bad_Input, 2 Not_Ready, 3 Already_Live, 4 Overflow, 5 Foreign, 6 Unsupported, 7 Metal.
  Integers are Lean `Int`, so extreme machine values need no special case; the domain of each
  Odin argument (host int, i32, u32, uintptr) is stated by the driver's inputs. Numerals are
  written inline (16384, 65536, 2147483647, 18446744073709551615 = 2^64 - 1, 85) so that `omega`
  needs no unfolding. This file is pure: no main, IO, partial, unsafe or external implementation.
-/
namespace Gekko.Atlas

/-! ## Upload: checked offsets, dimensions, length, stride and address -/

/-- Exact bytes an accepted upload reads: `(h - 1) * stride + 4 * w`. -/
def uploadSpan (w h stride : Int) : Int := (h - 1) * stride + 4 * w

/-- First-failure order of `atlas.upload` after the nil and slot checks. `hv` is 1 when the slice
has backing storage and `base` is its numeric address (never dereferenced). -/
def uploadCode (dw dh x y w h offset stride len : Int) (hv : Nat) (base : Int) : Nat :=
  if hv = 0 ∨ len < 0 then 1
  else if ¬ (0 < w ∧ w ≤ dw ∧ 0 ≤ x ∧ x ≤ dw - w ∧ 0 < h ∧ h ≤ dh ∧ 0 ≤ y ∧ y ≤ dh - h) then 1
  else if offset < 0 ∨ len < offset then 1
  else if stride < 4 * w ∨ stride % 4 ≠ 0 then 1
  else if 65536 < stride then 6
  else if len - offset < 4 * w ∨ (len - offset - 4 * w) / stride < h - 1 then 1
  else if 18446744073709551615 - base < offset + ((h - 1) * stride + 4 * w) then 4
  else 0

/-- The division test is necessary and sufficient for every row to fit. -/
theorem rows_fit_iff (rem row s k : Int) (hs : 0 < s) :
    k ≤ (rem - row) / s ↔ k * s ≤ rem - row := by
  first
    | exact Int.le_ediv_iff_mul_le hs
    | exact Int.le_ediv_iff_mul_le' hs

/-- Acceptance is exactly the mathematical conjunction. The exclusive byte end is
`offset + (h - 1) * stride + 4 * w` and must fit both the slice and the address space. -/
theorem upload_ok_iff (dw dh x y w h offset stride len : Int) (hv : Nat) (base : Int) :
    uploadCode dw dh x y w h offset stride len hv base = 0 ↔
      (hv ≠ 0 ∧ 0 ≤ len ∧
        (0 < w ∧ w ≤ dw ∧ 0 ≤ x ∧ x ≤ dw - w ∧ 0 < h ∧ h ≤ dh ∧ 0 ≤ y ∧ y ≤ dh - h) ∧
        0 ≤ offset ∧ offset ≤ len ∧ 4 * w ≤ stride ∧ stride % 4 = 0 ∧ stride ≤ 65536 ∧
        4 * w ≤ len - offset ∧ h - 1 ≤ (len - offset - 4 * w) / stride ∧
        offset + ((h - 1) * stride + 4 * w) ≤ 18446744073709551615 - base) := by
  unfold uploadCode
  repeat' split
  all_goals omega

/-- For a valid region and pitch the quotient test equals `offset + span <= len`. -/
theorem upload_span_fits (dw dh x y w h offset stride len : Int) (hv : Nat) (base : Int)
    (hc : uploadCode dw dh x y w h offset stride len hv base = 0) :
    0 ≤ offset ∧ offset + uploadSpan w h stride ≤ len ∧ 0 < uploadSpan w h stride ∧
      offset + uploadSpan w h stride ≤ 18446744073709551615 - base := by
  have e := (upload_ok_iff dw dh x y w h offset stride len hv base).mp hc
  obtain ⟨_, _, _, ho0, _, _, _, _, _, hdiv, _⟩ := e
  have hs : 0 < stride := by omega
  have hk := (rows_fit_iff (len - offset) (4 * w) stride (h - 1) hs).mp hdiv
  unfold uploadSpan
  have hpos : 0 ≤ (h - 1) * stride := by
    have h1 : 0 ≤ h - 1 := by omega
    exact Int.mul_nonneg h1 (Int.le_of_lt hs)
  refine ⟨ho0, ?_, ?_, ?_⟩ <;> omega

/-- The last byte read is inside the slice, with equality at the exact tail. -/
theorem upload_last_byte (dw dh x y w h offset stride len : Int) (hv : Nat) (base : Int)
    (hc : uploadCode dw dh x y w h offset stride len hv base = 0) :
    offset + uploadSpan w h stride - 1 < len := by
  have := upload_span_fits dw dh x y w h offset stride len hv base hc
  omega

/-- A slice one byte shorter than the span is never accepted, whatever the other inputs. -/
theorem upload_one_short_rejects (dw dh x y w h offset stride : Int) (hv : Nat) (base : Int) :
    uploadCode dw dh x y w h offset stride (offset + uploadSpan w h stride - 1) hv base ≠ 0 := by
  intro h0
  have := upload_span_fits dw dh x y w h offset stride (offset + uploadSpan w h stride - 1) hv base h0
  omega

/-- Accepted logical byte count `4 * w * h` is at most 2^30 for texture edges up to 16384. -/
theorem region_bytes_bound (dw dh x y w h : Int) (hdw : dw ≤ 16384) (hdh : dh ≤ 16384)
    (hr : 0 < w ∧ w ≤ dw ∧ 0 ≤ x ∧ x ≤ dw - w ∧ 0 < h ∧ h ≤ dh ∧ 0 ≤ y ∧ y ≤ dh - h) :
    4 * (w * h) ≤ 1073741824 := by
  have hwb : w ≤ 16384 := by omega
  have hhb : h ≤ 16384 := by omega
  have : w * h ≤ 16384 * 16384 := by
    have a : w * h ≤ 16384 * h := Int.mul_le_mul_of_nonneg_right hwb (by omega)
    have b : 16384 * h ≤ 16384 * 16384 := Int.mul_le_mul_of_nonneg_left hhb (by omega)
    omega
  omega

/-- Endpoint form of acceptance: every bound is the mathematical sum bound (`x + w ≤ dw`,
`y + h ≤ dh`, `offset + span ≤ len`, `base + offset + span ≤ 2^64 - 1`) with no subtraction or
division left. This is the statement the production subtraction and quotient tests implement. -/
theorem upload_endpoint_iff (dw dh x y w h offset stride len : Int) (hv : Nat) (base : Int) :
    uploadCode dw dh x y w h offset stride len hv base = 0 ↔
      (hv ≠ 0 ∧ 0 ≤ len ∧
        (0 < w ∧ 0 ≤ x ∧ x + w ≤ dw ∧ 0 < h ∧ 0 ≤ y ∧ y + h ≤ dh) ∧
        0 ≤ offset ∧ 4 * w ≤ stride ∧ stride % 4 = 0 ∧ stride ≤ 65536 ∧
        offset + uploadSpan w h stride ≤ len ∧
        base + (offset + uploadSpan w h stride) ≤ 18446744073709551615) := by
  rw [upload_ok_iff]
  unfold uploadSpan
  constructor
  · rintro ⟨a, b, c, d, e, f, g, hh, i, j, k⟩
    have hs : 0 < stride := by omega
    have hk := (rows_fit_iff (len - offset) (4 * w) stride (h - 1) hs).mp j
    omega
  · intro hx
    by_cases hs : 0 < stride
    · have hk := rows_fit_iff (len - offset) (4 * w) stride (h - 1) hs
      have hpos : 0 ≤ (h - 1) * stride := by
        have h1 : 0 ≤ h - 1 := by omega
        exact Int.mul_nonneg h1 (Int.le_of_lt hs)
      omega
    · omega

/-- Every intermediate of an accepted upload is representable: `4 * w`, `(h - 1) * stride`, the
span and `offset + span` fit a signed 64-bit host int whenever the slice length does; the
exclusive end address fits an unsigned 64-bit address; and the texel coordinates convert
without loss to unsigned. -/
theorem upload_intermediates_fit (dw dh x y w h offset stride len : Int) (hv : Nat) (base : Int)
    (hdw : dw ≤ 16384) (hdh : dh ≤ 16384) (hlen : len ≤ 9223372036854775807) (hbase : 0 ≤ base)
    (hc : uploadCode dw dh x y w h offset stride len hv base = 0) :
    0 < 4 * w ∧ 4 * w ≤ 65536 ∧
    0 ≤ (h - 1) * stride ∧ (h - 1) * stride ≤ 1073676288 ∧
    0 < uploadSpan w h stride ∧ uploadSpan w h stride ≤ 1073741824 ∧
    0 ≤ offset + uploadSpan w h stride ∧ offset + uploadSpan w h stride ≤ 9223372036854775807 ∧
    base + (offset + uploadSpan w h stride) ≤ 18446744073709551615 ∧
    0 ≤ x ∧ x ≤ 16384 ∧ 0 ≤ y ∧ y ≤ 16384 ∧ 0 < w ∧ w ≤ 16384 ∧ 0 < h ∧ h ≤ 16384 := by
  have e := (upload_ok_iff dw dh x y w h offset stride len hv base).mp hc
  have hs0 : 0 < stride := by omega
  have p1 : 0 ≤ (h - 1) * stride := Int.mul_nonneg (by omega) (by omega)
  have p2 : (h - 1) * stride ≤ 16383 * 65536 := by
    have a : (h - 1) * stride ≤ 16383 * stride :=
      Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
    have b : 16383 * stride ≤ 16383 * 65536 :=
      Int.mul_le_mul_of_nonneg_left (by omega) (by omega)
    omega
  have sp := upload_span_fits dw dh x y w h offset stride len hv base hc
  unfold uploadSpan at sp ⊢
  omega

/-! ## Draw geometry: source region, scissor, origin arithmetic -/

def drawCode (sw sh ax ay w h ox oy l t r b pw ph : Int) : Nat :=
  if ¬ (0 < w ∧ w ≤ sw ∧ 0 ≤ ax ∧ ax ≤ sw - w ∧ 0 < h ∧ h ≤ sh ∧ 0 ≤ ay ∧ ay ≤ sh - h) then 1
  else if ¬ (0 ≤ l ∧ l < r ∧ r ≤ pw ∧ 0 ≤ t ∧ t < b ∧ b ≤ ph) then 1
  else if 2147483647 < ox + w ∨ 2147483647 < (pw - 1) - ox ∨
      2147483647 < oy + h ∨ 2147483647 < (ph - 1) - oy then 4
  else 0

theorem draw_ok_iff (sw sh ax ay w h ox oy l t r b pw ph : Int) :
    drawCode sw sh ax ay w h ox oy l t r b pw ph = 0 ↔
      ((0 < w ∧ w ≤ sw ∧ 0 ≤ ax ∧ ax ≤ sw - w ∧ 0 < h ∧ h ≤ sh ∧ 0 ≤ ay ∧ ay ≤ sh - h) ∧
        (0 ≤ l ∧ l < r ∧ r ≤ pw ∧ 0 ≤ t ∧ t < b ∧ b ≤ ph) ∧
        ox + w ≤ 2147483647 ∧ (pw - 1) - ox ≤ 2147483647 ∧
        oy + h ≤ 2147483647 ∧ (ph - 1) - oy ≤ 2147483647) := by
  unfold drawCode
  repeat' split
  all_goals omega

/-- The three stages are ordered: a bad region wins over a bad scissor, which wins over overflow. -/
theorem draw_region_first (sw sh ax ay w h ox oy l t r b pw ph : Int)
    (hbad : ¬ (0 < w ∧ w ≤ sw ∧ 0 ≤ ax ∧ ax ≤ sw - w ∧ 0 < h ∧ h ≤ sh ∧ 0 ≤ ay ∧ ay ≤ sh - h)) :
    drawCode sw sh ax ay w h ox oy l t r b pw ph = 1 := by
  unfold drawCode
  repeat' split
  all_goals omega

theorem draw_scissor_second (sw sh ax ay w h ox oy l t r b pw ph : Int)
    (hreg : 0 < w ∧ w ≤ sw ∧ 0 ≤ ax ∧ ax ≤ sw - w ∧ 0 < h ∧ h ≤ sh ∧ 0 ≤ ay ∧ ay ≤ sh - h)
    (hbad : ¬ (0 ≤ l ∧ l < r ∧ r ≤ pw ∧ 0 ≤ t ∧ t < b ∧ b ≤ ph)) :
    drawCode sw sh ax ay w h ox oy l t r b pw ph = 1 := by
  unfold drawCode
  rw [ite_eq_right (fun hn => hn hreg), ite_eq_left hbad]

/-- Accepted draws keep every shader difference inside i32, for every target pixel inside the
target and every origin representable as i32 (negative origins included). -/
theorem draw_local_fits (sw sh ax ay w h ox oy l t r b pw ph px py : Int)
    (hd : drawCode sw sh ax ay w h ox oy l t r b pw ph = 0)
    (_hox0 : -2147483648 ≤ ox) (_hoy0 : -2147483648 ≤ oy)
    (hpx : 0 ≤ px ∧ px < pw) (hpy : 0 ≤ py ∧ py < ph) :
    -2147483648 ≤ px - ox ∧ px - ox ≤ 2147483647 ∧
    -2147483648 ≤ py - oy ∧ py - oy ≤ 2147483647 := by
  have e := (draw_ok_iff sw sh ax ay w h ox oy l t r b pw ph).mp hd
  omega

/-- Exact thresholds: an origin of `min(i32) + pixels - 1` fails the subtraction test and
`min(i32) + pixels` passes it. -/
theorem origin_threshold_fails (pw : Int) :
    2147483647 < (pw - 1) - (-2147483648 + (pw - 1)) := by omega

theorem origin_threshold_passes (pw : Int) :
    (pw - 1) - (-2147483648 + pw) ≤ 2147483647 := by omega

/-! ## Texel mapping: the fragment at target pixel p reads exactly one texel inside the region -/

/-- A fragment contributes iff it is inside the scissor and the sprite. -/
def contributes (px ox w l r : Int) : Prop :=
  (l ≤ px ∧ px < r) ∧ (0 ≤ px - ox ∧ px - ox < w)

/-- The texel read lies inside the selected region and hence inside the page. -/
theorem texel_inside_region (sw sh ax ay w h px py ox oy : Int)
    (hreg : 0 < w ∧ w ≤ sw ∧ 0 ≤ ax ∧ ax ≤ sw - w ∧ 0 < h ∧ h ≤ sh ∧ 0 ≤ ay ∧ ay ≤ sh - h)
    (hx : 0 ≤ px - ox ∧ px - ox < w) (hy : 0 ≤ py - oy ∧ py - oy < h) :
    ax ≤ ax + (px - ox) ∧ ax + (px - ox) < ax + w ∧ ax + (px - ox) < sw ∧ 0 ≤ ax + (px - ox) ∧
    ay ≤ ay + (py - oy) ∧ ay + (py - oy) < ay + h ∧ ay + (py - oy) < sh ∧ 0 ≤ ay + (py - oy) := by
  omega

/-- Outside the sprite no texel contributes: left, right, above and below. -/
theorem no_contribution_outside (px ox w l r : Int)
    (h : px < ox ∨ ox + w ≤ px) : ¬ contributes px ox w l r := by
  unfold contributes
  omega

/-- Outside the scissor no texel contributes. -/
theorem no_contribution_scissored (px ox w l r : Int)
    (h : px < l ∨ r ≤ px) : ¬ contributes px ox w l r := by
  unfold contributes
  omega

/-- Disjoint sprite and scissor: nothing contributes anywhere (zero covered pixels). -/
theorem empty_intersection (ox w l r : Int) (h : r ≤ ox ∨ ox + w ≤ l) :
    ∀ px, ¬ contributes px ox w l r := by
  intro px
  unfold contributes
  omega

/-- A one-pixel intersection contributes exactly at that pixel. -/
theorem one_pixel (px ox w l : Int) (hl : l = px) (hs : ox ≤ px ∧ px < ox + w) :
    contributes px ox w l (l + 1) := by
  unfold contributes
  omega

/-! ## Native eligibility, from observed facts -/

/-- Texture verification from observed descriptor facts (all Nat codes). `storage`: 0 Shared,
1 Managed, 2 other. -/
def verifyCode (devSame typ fmt w h rw rh depth levels samples arr rd unified storage fb : Nat) : Nat :=
  if devSame = 1 ∧ typ = 1 ∧ fmt = 1 ∧ w = rw ∧ h = rh ∧ depth = 1 ∧ levels = 1 ∧ samples = 1 ∧
      arr = 1 ∧ rd = 1 ∧ ((unified = 1 ∧ storage = 0) ∨ (unified ≠ 1 ∧ storage = 1)) ∧ fb = 0
  then 1 else 0

theorem verify_iff (devSame typ fmt w h rw rh depth levels samples arr rd unified storage fb : Nat) :
    verifyCode devSame typ fmt w h rw rh depth levels samples arr rd unified storage fb = 1 ↔
      (devSame = 1 ∧ typ = 1 ∧ fmt = 1 ∧ w = rw ∧ h = rh ∧ depth = 1 ∧ levels = 1 ∧ samples = 1 ∧
        arr = 1 ∧ rd = 1 ∧ ((unified = 1 ∧ storage = 0) ∨ (unified ≠ 1 ∧ storage = 1)) ∧ fb = 0) := by
  unfold verifyCode
  repeat' split
  all_goals omega

/-- Raw unsigned attachment extents are checked before any narrowing; memoryless is refused. -/
def targetCode (w h memoryless : Nat) : Nat :=
  if 1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 ∧ memoryless = 0 then 1 else 0

theorem target_iff (w h memoryless : Nat) :
    targetCode w h memoryless = 1 ↔ (1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 ∧ memoryless = 0) := by
  unfold targetCode
  repeat' split
  all_goals omega

/-! ## Flush rule and shader indices -/

/-- The next record opens a new upload iff a batch is open and either the page changes or the
batch holds 85 records. -/
def flushCode (n cur next : Nat) : Nat :=
  if 0 < n ∧ (next ≠ cur ∨ n = 85) then 1 else 0

theorem flush_iff (n cur next : Nat) :
    flushCode n cur next = 1 ↔ (0 < n ∧ (next ≠ cur ∨ n = 85)) := by
  unfold flushCode
  repeat' split
  all_goals omega

/-- Record count of the open batch after consuming one record. -/
def nextCount (n cur next : Nat) : Nat :=
  if 0 < n ∧ (next ≠ cur ∨ n = 85) then 1 else n + 1

/-- A batch never exceeds 85 records and an open batch is never empty. -/
theorem count_bounded (n cur next : Nat) (h : n ≤ 85) :
    1 ≤ nextCount n cur next ∧ nextCount n cur next ≤ 85 := by
  unfold nextCount
  repeat' split
  all_goals omega

/-- No premature split: a flush happens only on a page change or at exactly 85 records. -/
theorem no_premature_flush (n cur next : Nat) (hf : flushCode n cur next = 1) :
    next ≠ cur ∨ n = 85 := by
  have := (flush_iff n cur next).mp hf
  omega

/-- Same page below capacity never flushes: scissor changes alone never split an upload. -/
theorem same_page_no_flush (n cur : Nat) (h : n ≠ 85) : flushCode n cur cur = 0 := by
  unfold flushCode
  repeat' split
  all_goals omega

/-- The live prefix is at most 4080 bytes; one more record would not fit in 4096. -/
theorem live_bytes (n : Nat) (h : n ≤ 85) : 48 * n ≤ 4080 := by omega

theorem next_record_overflows : 4096 < 48 * 86 := by omega

/-- Vertex index selected by the shader: `(vertex_id >> 2) + instance_id`, instance_id including
the base instance. -/
def vertexIndex (start vid iid : Nat) : Nat := (start + vid) / 4 + iid

/-- Uniform batch of n: start 0, instances 0 .. n-1. -/
theorem index_uniform (n vid iid : Nat) (hv : vid < 4) (hi : iid < n) : vertexIndex 0 vid iid < n := by
  unfold vertexIndex
  omega

/-- Mixed singleton at record i: start 4 * i, one instance with id 0. -/
theorem index_single (n i vid : Nat) (hv : vid < 4) (hi : i < n) : vertexIndex (4 * i) vid 0 < n := by
  unfold vertexIndex
  omega

/-- Mixed run of k records at i: start 0 and instance ids i .. i + k - 1 (base instance i). -/
theorem index_run (n i k vid j : Nat) (hv : vid < 4) (hj : j < k) (hk : i + k ≤ n) :
    vertexIndex 0 vid (i + j) < n := by
  unfold vertexIndex
  omega

/-- Selected record of a singleton is exactly i and of a run exactly i + j. -/
theorem index_exact (i vid j : Nat) (hv : vid < 4) :
    vertexIndex (4 * i) vid 0 = i ∧ vertexIndex 0 vid (i + j) = i + j := by
  unfold vertexIndex
  omega

/-! ## Batch plan -/

/-- One prepared record as the planner sees it: page index and an abstract scissor id. Id 0 is the
full target; distinct ids are distinct boxes. -/
structure Rec where
  page : Nat
  sc : Nat
  deriving Repr, DecidableEq

/-- Greedy split into upload chunks. `cur` is the open chunk, newest record first. -/
def split : List Rec → List Rec → List (List Rec)
  | [], [] => []
  | c :: cs, [] => [(c :: cs).reverse]
  | [], d :: ds => split [d] ds
  | c :: cs, d :: ds =>
      if d.page ≠ c.page ∨ cs.length + 1 = 85 then (c :: cs).reverse :: split [d] ds
      else split (d :: c :: cs) ds

/-- Flattening the chunks yields the original sequence exactly once, in order. -/
theorem split_flatten : ∀ (ds cur : List Rec), (split cur ds).flatten = cur.reverse ++ ds
  | [], [] => by simp [split]
  | [], c :: cs => by simp [split]
  | d :: ds, [] => by
      have ih := split_flatten ds [d]
      simp [split, ih]
  | d :: ds, c :: cs => by
      have ih1 := split_flatten ds [d]
      have ih2 := split_flatten ds (d :: c :: cs)
      simp only [split]
      split
      · simp [ih1]
      · simp [ih2]

/-- A closed chunk is its reversal: nonempty, bounded and single-page when the open one is. -/
theorem rev_good (cur : List Rec) (hne : cur ≠ []) (hl : cur.length ≤ 85)
    (hu : ∃ p, ∀ r ∈ cur, r.page = p) :
    cur.reverse ≠ [] ∧ cur.reverse.length ≤ 85 ∧ ∃ p, ∀ r ∈ cur.reverse, r.page = p := by
  refine ⟨?_, ?_, ?_⟩
  · intro h
    exact hne (List.reverse_eq_nil_iff.mp h)
  · rw [List.length_reverse]
    exact hl
  · obtain ⟨p, hp⟩ := hu
    exact ⟨p, fun r hr => hp r (List.mem_reverse.mp hr)⟩

/-- Every chunk is nonempty, holds at most 85 records and covers a single page. -/
theorem split_good : ∀ (ds cur : List Rec), cur.length ≤ 85 → (∃ p, ∀ r ∈ cur, r.page = p) →
    ∀ c ∈ split cur ds, c ≠ [] ∧ c.length ≤ 85 ∧ ∃ p, ∀ r ∈ c, r.page = p
  | [], [] => by
      intro _ _ c hc
      simp [split] at hc
  | [], c0 :: cs => by
      intro hl hu c hc
      simp only [split, List.mem_singleton] at hc
      subst hc
      exact rev_good (c0 :: cs) (by simp) hl hu
  | d :: ds, [] => by
      intro _ _ c hc
      simp only [split] at hc
      exact split_good ds [d] (by simp) ⟨d.page, by simp⟩ c hc
  | d :: ds, c0 :: cs => by
      intro hl hu c hc
      simp only [split] at hc
      split at hc
      · rcases List.mem_cons.mp hc with hc | hc
        · subst hc
          exact rev_good (c0 :: cs) (by simp) hl hu
        · exact split_good ds [d] (by simp) ⟨d.page, by simp⟩ c hc
      · rename_i h
        have hlen : (d :: c0 :: cs).length ≤ 85 := by
          simp only [List.length_cons] at hl ⊢
          omega
        have hsame : d.page = c0.page := by omega
        obtain ⟨p, hp⟩ := hu
        have hp0 : c0.page = p := hp c0 (by simp)
        refine split_good ds (d :: c0 :: cs) hlen ⟨p, ?_⟩ c hc
        intro r hr
        simp only [List.mem_cons] at hr
        rcases hr with hr | hr | hr
        · rw [hr]
          omega
        · rw [hr]
          exact hp0
        · exact hp r (List.mem_cons.mpr (Or.inr hr))

theorem split_flush (c : Rec) (cs : List Rec) (d : Rec) (ds : List Rec)
    (h : d.page ≠ c.page ∨ cs.length + 1 = 85) :
    split (c :: cs) (d :: ds) = (c :: cs).reverse :: split [d] ds := by
  simp only [split]
  split <;> first | rfl | (exfalso; rename_i hn; exact hn h)

theorem split_cont (c : Rec) (cs : List Rec) (d : Rec) (ds : List Rec)
    (h : ¬ (d.page ≠ c.page ∨ cs.length + 1 = 85)) :
    split (c :: cs) (d :: ds) = split (d :: c :: cs) ds := by
  simp only [split]
  split <;> first | (exfalso; rename_i hp; exact h hp) | rfl

theorem split_nil_cons (d : Rec) (ds : List Rec) : split [] (d :: ds) = split [d] ds := by
  first
    | rfl
    | simp [split]

/-- A nonempty open chunk always yields a first chunk that contains it. -/
theorem split_head : ∀ (ds cur : List Rec), cur ≠ [] →
    ∃ c rest, split cur ds = c :: rest ∧ ∀ r ∈ cur, r ∈ c
  | [], [] => fun h => (h rfl).elim
  | [], c0 :: cs => fun _ =>
      ⟨(c0 :: cs).reverse, [], by simp [split], fun r hr => List.mem_reverse.mpr hr⟩
  | d :: ds, [] => fun h => (h rfl).elim
  | d :: ds, c0 :: cs => fun _ => by
      by_cases hf : d.page ≠ c0.page ∨ cs.length + 1 = 85
      · exact ⟨(c0 :: cs).reverse, split [d] ds, split_flush c0 cs d ds hf,
          fun r hr => List.mem_reverse.mpr hr⟩
      · obtain ⟨c, rest, e, hm⟩ := split_head ds (d :: c0 :: cs) (by simp)
        exact ⟨c, rest, by rw [split_cont c0 cs d ds hf, e],
          fun r hr => hm r (List.mem_cons.mpr (Or.inr hr))⟩

/-- Adjacent chunks may be separate only when the earlier one is full or the pages differ. -/
def NoPrem : List Rec → List (List Rec) → Prop
  | _, [] => True
  | c1, c2 :: rest =>
      (c1.length = 85 ∨ ∃ r1 ∈ c1, ∃ r2 ∈ c2, r1.page ≠ r2.page) ∧ NoPrem c2 rest

def NoPremature : List (List Rec) → Prop
  | [] => True
  | c :: cs => NoPrem c cs

/-- No premature split: whenever two chunks are adjacent, the first holds exactly 85 records or
the next record's page differs from a record of the first chunk. -/
theorem split_noprem : ∀ (ds cur : List Rec), cur ≠ [] → NoPremature (split cur ds)
  | [], [] => fun h => (h rfl).elim
  | [], c0 :: cs => fun _ => by simp [split, NoPremature, NoPrem]
  | d :: ds, [] => fun h => (h rfl).elim
  | d :: ds, c0 :: cs => fun _ => by
      by_cases hf : d.page ≠ c0.page ∨ cs.length + 1 = 85
      · obtain ⟨c, rest, e, hm⟩ := split_head ds [d] (by simp)
        have ih := split_noprem ds [d] (by simp)
        rw [split_flush c0 cs d ds hf, e]
        rw [e] at ih
        simp only [NoPremature, NoPrem] at ih ⊢
        refine ⟨?_, ih⟩
        rcases hf with hf | hf
        · right
          exact ⟨c0, by simp, d, hm d (by simp), fun h => hf h.symm⟩
        · left
          rw [List.length_reverse]
          simpa using hf
      · rw [split_cont c0 cs d ds hf]
        exact split_noprem ds (d :: c0 :: cs) (by simp)

theorem split_chunks_ne (ds : List Rec) : ∀ c ∈ split [] ds, c ≠ [] := by
  intro c hc
  exact (split_good ds [] (by simp) ⟨0, by simp⟩ c hc).1

theorem split_ne (ds : List Rec) (hne : ds ≠ []) : ∃ c rest, split [] ds = c :: rest := by
  cases ds with
  | nil => exact (hne rfl).elim
  | cons d ds' =>
      obtain ⟨c, rest, e, _⟩ := split_head ds' [d] (by simp)
      exact ⟨c, rest, by rw [split_nil_cons, e]⟩

/-- Length of the run of scissor `sc` at the head of the list. -/
def runLen (sc : Nat) : List Nat → Nat
  | [] => 0
  | x :: xs => if x = sc then 1 + runLen sc xs else 0

theorem runLen_le (sc : Nat) : ∀ l : List Nat, runLen sc l ≤ l.length
  | [] => by simp [runLen]
  | x :: xs => by
      have ih := runLen_le sc xs
      have hl : (x :: xs).length = xs.length + 1 := rfl
      unfold runLen
      repeat' split
      all_goals omega

/-- Maximal equal-scissor runs `(scissor, length)` with an explicit fuel (the list length). -/
def runsF : Nat → List Nat → List (Nat × Nat)
  | 0, _ => []
  | _ + 1, [] => []
  | f + 1, s :: xs => (s, 1 + runLen s xs) :: runsF f (List.drop (runLen s xs) xs)

def runs (l : List Nat) : List (Nat × Nat) := runsF l.length l

/-! ### Runs are maximal, nonempty and expand back to the input -/

theorem runLen_spec (s : Nat) : ∀ xs : List Nat,
    xs = List.replicate (runLen s xs) s ++ List.drop (runLen s xs) xs
  | [] => by simp [runLen]
  | x :: xs => by
      have ih := runLen_spec s xs
      by_cases h : x = s
      · have hr : runLen s (x :: xs) = 1 + runLen s xs := by simp [runLen, h]
        have e2 : 1 + runLen s xs = runLen s xs + 1 := Nat.add_comm _ _
        rw [hr, e2, List.replicate_succ, List.drop_succ_cons, List.cons_append, h]
        exact congrArg (List.cons s) ih
      · have hr : runLen s (x :: xs) = 0 := by simp [runLen, h]
        rw [hr]
        simp

/-- The element after a maximal run differs from the run's scissor. -/
theorem runLen_next (s : Nat) : ∀ (xs : List Nat) (y : Nat) (ys : List Nat),
    List.drop (runLen s xs) xs = y :: ys → y ≠ s
  | [], y, ys, h => by simp [runLen] at h
  | x :: xs, y, ys, h => by
      by_cases hx : x = s
      · have hr : runLen s (x :: xs) = 1 + runLen s xs := by simp [runLen, hx]
        rw [hr, Nat.add_comm, List.drop_succ_cons] at h
        exact runLen_next s xs y ys h
      · have hr : runLen s (x :: xs) = 0 := by simp [runLen, hx]
        rw [hr, List.drop_zero] at h
        injection h with h1 h2
        rw [← h1]
        exact hx

def expandRuns : List (Nat × Nat) → List Nat
  | [] => []
  | (s, k) :: rest => List.replicate k s ++ expandRuns rest

theorem runsF_expand : ∀ (f : Nat) (l : List Nat), l.length ≤ f → expandRuns (runsF f l) = l
  | 0, [] => fun _ => by simp [runsF, expandRuns]
  | 0, x :: xs => fun h => by simp at h
  | f + 1, [] => fun _ => by simp [runsF, expandRuns]
  | f + 1, s :: xs => fun h => by
      have hl : (List.drop (runLen s xs) xs).length ≤ f := by
        rw [List.length_drop]
        simp only [List.length_cons] at h
        omega
      have ih := runsF_expand f (List.drop (runLen s xs) xs) hl
      have hs := runLen_spec s xs
      have e2 : 1 + runLen s xs = runLen s xs + 1 := Nat.add_comm _ _
      simp only [runsF, expandRuns, ih]
      rw [e2, List.replicate_succ, List.cons_append]
      exact congrArg (List.cons s) hs.symm

/-- Expanding the runs yields the original scissor sequence exactly. -/
theorem runs_expand (l : List Nat) : expandRuns (runs l) = l :=
  runsF_expand l.length l (Nat.le_refl _)

theorem runsF_pos : ∀ (f : Nat) (l : List Nat), ∀ p ∈ runsF f l, 1 ≤ p.2
  | 0, l => fun p hp => by simp [runsF] at hp
  | f + 1, [] => fun p hp => by simp [runsF] at hp
  | f + 1, s :: xs => fun p hp => by
      simp only [runsF, List.mem_cons] at hp
      rcases hp with hp | hp
      · subst hp
        show 1 ≤ 1 + runLen s xs
        omega
      · exact runsF_pos f _ p hp

/-- Every run is nonempty. -/
theorem runs_pos (l : List Nat) : ∀ p ∈ runs l, 1 ≤ p.2 := runsF_pos l.length l

/-- Adjacent runs carry different scissors. -/
def AdjD : Nat → List (Nat × Nat) → Prop
  | _, [] => True
  | s, (t, _) :: rest => s ≠ t ∧ AdjD t rest

def AdjDistinct : List (Nat × Nat) → Prop
  | [] => True
  | (s, _) :: rest => AdjD s rest

theorem runsF_adj : ∀ (f : Nat) (l : List Nat) (p : Nat), l.length ≤ f →
    (∀ y ys, l = y :: ys → y ≠ p) → AdjD p (runsF f l)
  | 0, l, p => fun _ _ => by simp [runsF, AdjD]
  | f + 1, [], p => fun _ _ => by simp [runsF, AdjD]
  | f + 1, s :: xs, p => fun h hp => by
      have hl : (List.drop (runLen s xs) xs).length ≤ f := by
        rw [List.length_drop]
        simp only [List.length_cons] at h
        omega
      have ih := runsF_adj f (List.drop (runLen s xs) xs) s hl (runLen_next s xs)
      simp only [runsF, AdjD]
      exact ⟨fun e => hp s xs rfl e.symm, ih⟩

/-- Maximality: no two adjacent runs share a scissor, so no run could be extended or merged. -/
theorem runs_adjDistinct (l : List Nat) : AdjDistinct (runs l) := by
  cases l with
  | nil => simp [runs, runsF, AdjDistinct]
  | cons s xs =>
      have hl : (List.drop (runLen s xs) xs).length ≤ xs.length := by
        rw [List.length_drop]
        omega
      have ih := runsF_adj xs.length (List.drop (runLen s xs) xs) s hl (runLen_next s xs)
      simp only [runs, List.length_cons, runsF, AdjDistinct]
      exact ih

theorem expandRuns_length : ∀ rs : List (Nat × Nat),
    (expandRuns rs).length = (rs.map Prod.snd).sum
  | [] => by simp [expandRuns]
  | (s, k) :: rest => by simp [expandRuns, expandRuns_length rest]

/-- The run lengths sum to the number of records. -/
theorem runs_total (l : List Nat) : ((runs l).map Prod.snd).sum = l.length := by
  rw [← expandRuns_length, runs_expand]

theorem runLen_replicate (s : Nat) : ∀ m : Nat, runLen s (List.replicate m s) = m
  | 0 => by simp [runLen]
  | m + 1 => by
      have ih := runLen_replicate s m
      simp [List.replicate_succ, runLen, ih] <;> omega

/-- A uniform scissor list is exactly one run. -/
theorem runs_replicate (s m : Nat) : runs (List.replicate (m + 1) s) = [(s, m + 1)] := by
  have hl := runLen_replicate s m
  have hd : List.drop m (List.replicate m s) = [] := by
    first
      | simp
      | exact List.drop_eq_nil_of_le (by simp)
  have hlen : (List.replicate (m + 1) s).length = m + 1 := by simp
  have hnil : runsF m [] = [] := by cases m <;> simp [runsF]
  unfold runs
  rw [hlen, List.replicate_succ]
  simp only [runsF]
  rw [hl, hd, hnil, Nat.add_comm 1 m]

/-! ### Scissor change lists and last values

`dedupN b l` is the list of scissor ids a binding cache sets when the bound scissor starts at `b`
and the records ask for `l` in order: one set per change, none for a repeat. -/

def dedupN : Nat → List Nat → List Nat
  | _, [] => []
  | b, x :: xs => (if x = b then [] else [x]) ++ dedupN x xs

def lastOr : Nat → List Nat → Nat
  | b, [] => b
  | _, x :: xs => lastOr x xs

theorem dedupN_rep (s : Nat) (rest : List Nat) : ∀ k : Nat,
    dedupN s (List.replicate k s ++ rest) = dedupN s rest
  | 0 => by simp
  | k + 1 => by simp [List.replicate_succ, dedupN, dedupN_rep s rest k]

theorem lastOr_rep (s : Nat) (rest : List Nat) : ∀ k : Nat,
    lastOr s (List.replicate k s ++ rest) = lastOr s rest
  | 0 => by simp
  | k + 1 => by simp [List.replicate_succ, lastOr, lastOr_rep s rest k]

theorem dedup_runsF : ∀ (f : Nat) (l : List Nat) (b : Nat), l.length ≤ f →
    dedupN b ((runsF f l).map Prod.fst) = dedupN b l
  | 0, [] => fun b _ => by simp [runsF, dedupN]
  | 0, x :: xs => fun b h => by simp at h
  | f + 1, [] => fun b _ => by simp [runsF, dedupN]
  | f + 1, s :: xs => fun b h => by
      have hl : (List.drop (runLen s xs) xs).length ≤ f := by
        rw [List.length_drop]
        simp only [List.length_cons] at h
        omega
      have ih := dedup_runsF f (List.drop (runLen s xs) xs) s hl
      have hs := runLen_spec s xs
      have key : dedupN s xs = dedupN s (List.drop (runLen s xs) xs) := by
        have h2 := dedupN_rep s (List.drop (runLen s xs) xs) (runLen s xs)
        rw [← hs] at h2
        exact h2
      simp only [runsF, List.map_cons, dedupN]
      rw [ih, key]

/-- Merging equal neighbours into runs does not change the scissor-change list. -/
theorem dedup_runs (l : List Nat) (b : Nat) : dedupN b ((runs l).map Prod.fst) = dedupN b l :=
  dedup_runsF l.length l b (Nat.le_refl _)

theorem lastOr_runsF : ∀ (f : Nat) (l : List Nat) (b : Nat), l.length ≤ f →
    lastOr b ((runsF f l).map Prod.fst) = lastOr b l
  | 0, [] => fun b _ => by simp [runsF, lastOr]
  | 0, x :: xs => fun b h => by simp at h
  | f + 1, [] => fun b _ => by simp [runsF, lastOr]
  | f + 1, s :: xs => fun b h => by
      have hl : (List.drop (runLen s xs) xs).length ≤ f := by
        rw [List.length_drop]
        simp only [List.length_cons] at h
        omega
      have ih := lastOr_runsF f (List.drop (runLen s xs) xs) s hl
      have hs := runLen_spec s xs
      have key : lastOr s xs = lastOr s (List.drop (runLen s xs) xs) := by
        have h2 := lastOr_rep s (List.drop (runLen s xs) xs) (runLen s xs)
        rw [← hs] at h2
        exact h2
      simp only [runsF, List.map_cons, lastOr]
      rw [ih, key]

theorem lastOr_runs (l : List Nat) (b : Nat) : lastOr b ((runs l).map Prod.fst) = lastOr b l :=
  lastOr_runsF l.length l b (Nat.le_refl _)

theorem dedupN_append : ∀ (xs ys : List Nat) (b : Nat),
    dedupN b (xs ++ ys) = dedupN b xs ++ dedupN (lastOr b xs) ys
  | [], ys, b => by simp [dedupN, lastOr]
  | x :: xs, ys, b => by simp [dedupN, lastOr, dedupN_append xs ys x]

theorem lastOr_append : ∀ (xs ys : List Nat) (b : Nat),
    lastOr b (xs ++ ys) = lastOr (lastOr b xs) ys
  | [], ys, b => by simp [lastOr]
  | x :: xs, ys, b => by simp [lastOr, lastOr_append xs ys x]

theorem dedupN_replicate (b s m : Nat) :
    dedupN b (List.replicate (m + 1) s) = (if s = b then [] else [s]) := by
  have h := dedupN_rep s [] m
  simp only [List.append_nil, dedupN] at h
  simp [List.replicate_succ, dedupN, h]

theorem lastOr_replicate (b s : Nat) : ∀ m : Nat, lastOr b (List.replicate (m + 1) s) = s
  | 0 => rfl
  | m + 1 => lastOr_replicate s s m

/-! ## Events -/

/-- Event: kind and three arguments.
  1 pipeline bind; 2 constants upload (records, bytes); 3 texture bind (page);
  4 scissor set (id); 5 instanced draw of a uniform batch (start 0, n instances, base 0);
  6 single strip of a mixed singleton at i (start 4 * i, 1, 0);
  7 base-instance strip of a mixed run (start 0, k instances, base i); 8 final restore. -/
abbrev Ev := Nat × Nat × Nat × Nat

/-- Scissor set only when the bound scissor changes. -/
def preEv (b s : Nat) : List Ev := if s ≠ b then [(4, s, 0, 0)] else []

/-- A run of one record is a single strip at vertex `4 * i`; a longer run is a base-instance strip. -/
def runEv (i k : Nat) : Ev := if k = 1 then (6, 4 * i, 1, 0) else (7, 0, k, i)

/-- Texture bind only when the bound page changes (and always for the first chunk). -/
def texEv (st : Option Nat) (p : Nat) : List Ev := if st = some p then [] else [(3, p, 0, 0)]

/-- Constants upload, conditional texture bind, then the body. -/
def chunkEv (st1 : Option Nat) (p n : Nat) (X : List Ev) : List Ev :=
  [(2, n, 48 * n, 0)] ++ texEv st1 p ++ X

/-- Restore the full scissor only when a narrowed one is still bound. -/
def restEv (sc : Nat) : List Ev := if sc ≠ 0 then [(8, 0, 0, 0)] else []

/-- Events and the new bound scissor for the runs of a mixed chunk starting at record index `i`. -/
def emitRuns : Nat → Nat → List (Nat × Nat) → List Ev × Nat
  | _, b, [] => ([], b)
  | i, b, (s, k) :: rest =>
      let tl := emitRuns (i + k) s rest
      (preEv b s ++ [runEv i k] ++ tl.1, tl.2)

/-- Events of one chunk given the bound texture page (none at the start) and bound scissor. -/
def emitChunk (st : Option Nat × Nat) (c : List Rec) : List Ev × (Option Nat × Nat) :=
  match c with
  | [] => ([], st)
  | r0 :: _ =>
      let n := c.length
      let scs := c.map Rec.sc
      if scs = List.replicate n r0.sc then
        (chunkEv st.1 r0.page n (preEv st.2 r0.sc ++ [(5, 0, n, 0)]), (some r0.page, r0.sc))
      else
        let res := emitRuns 0 st.2 (runs scs)
        (chunkEv st.1 r0.page n res.1, (some r0.page, res.2))

def planChunks : (Option Nat × Nat) → List (List Rec) → List Ev × (Option Nat × Nat)
  | st, [] => ([], st)
  | st, c :: cs =>
      let a := emitChunk st c
      let b := planChunks a.2 cs
      (a.1 ++ b.1, b.2)

/-- The full ordered event list of one span. An empty span does no work. -/
def plan (ds : List Rec) : List Ev :=
  if ds = [] then []
  else
    let res := planChunks (none, 0) (split [] ds)
    [(1, 0, 0, 0)] ++ res.1 ++ restEv res.2.2

/-! ## Event measures (the fold behind `Stats`) -/

def cntK (k : Nat) : List Ev → Nat
  | [] => 0
  | e :: es => (if e.1 = k then 1 else 0) + cntK k es

def sumAK (k : Nat) : List Ev → Nat
  | [] => 0
  | e :: es => (if e.1 = k then e.2.1 else 0) + sumAK k es

def sumBK (k : Nat) : List Ev → Nat
  | [] => 0
  | e :: es => (if e.1 = k then e.2.2.1 else 0) + sumBK k es

/-- First arguments of the events of kind `k`, in order. -/
def idsK (k : Nat) : List Ev → List Nat
  | [] => []
  | e :: es => (if e.1 = k then [e.2.1] else []) ++ idsK k es

/-- Stats folded from events, in the order of `Stats`: draws, flushes, page_switches,
scissor_sets, pipeline_binds, texture_binds, constant_bytes, draw_calls, instances, restores. -/
def statsOf (es : List Ev) : List Nat :=
  let texBinds := cntK 3 es
  [ sumAK 2 es, cntK 2 es, texBinds - (if texBinds = 0 then 0 else 1), cntK 4 es, cntK 1 es,
    texBinds, sumBK 2 es, cntK 5 es + cntK 6 es + cntK 7 es,
    sumBK 5 es + sumBK 6 es + sumBK 7 es, cntK 8 es ]

theorem cntK_append (k : Nat) : ∀ (a b : List Ev), cntK k (a ++ b) = cntK k a + cntK k b
  | [], b => by simp [cntK]
  | e :: a, b => by simp [cntK, cntK_append k a b, Nat.add_assoc]

theorem sumAK_append (k : Nat) : ∀ (a b : List Ev), sumAK k (a ++ b) = sumAK k a + sumAK k b
  | [], b => by simp [sumAK]
  | e :: a, b => by simp [sumAK, sumAK_append k a b, Nat.add_assoc]

theorem sumBK_append (k : Nat) : ∀ (a b : List Ev), sumBK k (a ++ b) = sumBK k a + sumBK k b
  | [], b => by simp [sumBK]
  | e :: a, b => by simp [sumBK, sumBK_append k a b, Nat.add_assoc]

theorem idsK_append (k : Nat) : ∀ (a b : List Ev), idsK k (a ++ b) = idsK k a ++ idsK k b
  | [], b => by simp [idsK]
  | e :: a, b => by simp [idsK, idsK_append k a b]

theorem idsK_length (k : Nat) : ∀ es : List Ev, (idsK k es).length = cntK k es
  | [] => by simp [idsK, cntK]
  | e :: es => by
      have ih := idsK_length k es
      by_cases h : e.1 = k <;> simp [idsK, cntK, h, ih] <;> omega

theorem cntK_zero (k : Nat) : ∀ es : List Ev, (∀ e ∈ es, e.1 ≠ k) → cntK k es = 0
  | [] => fun _ => by simp [cntK]
  | e :: es => fun h => by
      have h1 : e.1 ≠ k := h e (by simp)
      have h2 : cntK k es = 0 := cntK_zero k es (fun x hx => h x (by simp [hx]))
      simp [cntK, h1, h2]

theorem sumAK_zero (k : Nat) : ∀ es : List Ev, (∀ e ∈ es, e.1 ≠ k) → sumAK k es = 0
  | [] => fun _ => by simp [sumAK]
  | e :: es => fun h => by
      have h1 : e.1 ≠ k := h e (by simp)
      have h2 : sumAK k es = 0 := sumAK_zero k es (fun x hx => h x (by simp [hx]))
      simp [sumAK, h1, h2]

theorem sumBK_zero (k : Nat) : ∀ es : List Ev, (∀ e ∈ es, e.1 ≠ k) → sumBK k es = 0
  | [] => fun _ => by simp [sumBK]
  | e :: es => fun h => by
      have h1 : e.1 ≠ k := h e (by simp)
      have h2 : sumBK k es = 0 := sumBK_zero k es (fun x hx => h x (by simp [hx]))
      simp [sumBK, h1, h2]

theorem idsK_nil_of (k : Nat) : ∀ es : List Ev, (∀ e ∈ es, e.1 ≠ k) → idsK k es = []
  | [] => fun _ => by simp [idsK]
  | e :: es => fun h => by
      have h1 : e.1 ≠ k := h e (by simp)
      have h2 : idsK k es = [] := idsK_nil_of k es (fun x hx => h x (by simp [hx]))
      simp [idsK, h1, h2]

/-! ## Record indices selected by draws

The shader draws record `(start + vertex_id) / 4 + instance_id` (`vertexIndex`). Per event kind that
selection is: kind 5 the indices `0 ..< n`, kind 6 the single index `start / 4`, kind 7 the indices
`base ..< base + k` (`index_uniform`, `index_single`, `index_run`, `index_exact`). -/

def seqN : Nat → Nat → List Nat
  | _, 0 => []
  | i, k + 1 => i :: seqN (i + 1) k

theorem seqN_append : ∀ (k m i : Nat), seqN i k ++ seqN (i + k) m = seqN i (k + m)
  | 0, m, i => by simp [seqN]
  | k + 1, m, i => by
      have ih := seqN_append k m (i + 1)
      have e1 : i + 1 + k = i + (k + 1) := by omega
      have e2 : k + 1 + m = (k + m) + 1 := by omega
      rw [e1] at ih
      rw [e2]
      simp only [seqN, List.cons_append]
      rw [ih]

theorem seqN_map (c : Nat) : ∀ (k i : Nat), (seqN i k).map (fun x => x + c) = seqN (i + c) k
  | 0, i => by simp [seqN]
  | k + 1, i => by
      have ih := seqN_map c k (i + 1)
      have e : i + 1 + c = i + c + 1 := by omega
      rw [e] at ih
      simp only [seqN, List.map_cons]
      rw [ih]

/-- Records an event draws, as indices into the most recent constants upload. -/
def drawIdx (e : Ev) : List Nat :=
  if e.1 = 5 ∨ e.1 = 7 then seqN e.2.2.2 e.2.2.1
  else if e.1 = 6 then [e.2.1 / 4] else []

def flatIdx : List Ev → List Nat
  | [] => []
  | e :: es => drawIdx e ++ flatIdx es

theorem flatIdx_append : ∀ (a b : List Ev), flatIdx (a ++ b) = flatIdx a ++ flatIdx b
  | [], b => by simp [flatIdx]
  | e :: a, b => by simp [flatIdx, flatIdx_append a b]

/-- Global record indices selected by a whole event list: each constants upload (kind 2) opens a
batch whose records start after the records of the previous batch. -/
def selFold : Nat → Nat → List Ev → List Nat
  | _, _, [] => []
  | off, cur, e :: es =>
      if e.1 = 2 then selFold (off + cur) e.2.1 es
      else (drawIdx e).map (fun x => x + off) ++ selFold off cur es

theorem selFold_two (off cur n m c : Nat) (es : List Ev) :
    selFold off cur ((2, n, m, c) :: es) = selFold (off + cur) n es := by
  simp [selFold]

theorem selFold_noTwo : ∀ (es : List Ev) (off cur : Nat) (rest : List Ev), cntK 2 es = 0 →
    selFold off cur (es ++ rest) = (flatIdx es).map (fun x => x + off) ++ selFold off cur rest
  | [], off, cur, rest, _ => by simp [flatIdx]
  | e :: es, off, cur, rest, h => by
      have hne : e.1 ≠ 2 := by
        intro he
        have h2 := h
        simp [cntK, he] at h2 <;> omega
      have h' : cntK 2 es = 0 := by
        have h2 := h
        simp [cntK, hne] at h2 <;> omega
      simp only [List.cons_append, selFold, hne, ↓reduceIte, flatIdx, List.map_append,
        List.append_assoc]
      rw [selFold_noTwo es off cur rest h']

theorem selFold_snoc8 : ∀ (E : List Ev) (off cur : Nat),
    selFold off cur (E ++ [(8, 0, 0, 0)]) = selFold off cur E
  | [], off, cur => by simp [selFold, drawIdx]
  | e :: es, off, cur => by simp [selFold, selFold_snoc8 es]

/-! ### Facts about the helper events -/

theorem preEv_eq (b s : Nat) (h : s = b) : preEv b s = [] := by simp [preEv, h]
theorem preEv_ne (b s : Nat) (h : s ≠ b) : preEv b s = [(4, s, 0, 0)] := by simp [preEv, h]
theorem runEv_one (i : Nat) : runEv i 1 = (6, 4 * i, 1, 0) := by simp [runEv]
theorem runEv_ne (i k : Nat) (h : k ≠ 1) : runEv i k = (7, 0, k, i) := by simp [runEv, h]
theorem texEv_eq (st : Option Nat) (p : Nat) (h : st = some p) : texEv st p = [] := by
  simp [texEv, h]
theorem texEv_ne (st : Option Nat) (p : Nat) (h : st ≠ some p) : texEv st p = [(3, p, 0, 0)] := by
  simp [texEv, h]

theorem preEv_kind (b s : Nat) : ∀ e ∈ preEv b s, e.1 = 4 := by
  intro e he
  by_cases h : s = b
  · rw [preEv_eq b s h] at he
    simp at he
  · rw [preEv_ne b s h] at he
    simp at he
    subst he
    rfl

theorem runEv_kind (i k : Nat) : (runEv i k).1 = 6 ∨ (runEv i k).1 = 7 := by
  by_cases h : k = 1
  · subst h
    rw [runEv_one]
    simp
  · rw [runEv_ne i k h]
    simp

theorem preEv_draw (b s : Nat) :
    cntK 6 (preEv b s) = 0 ∧ cntK 7 (preEv b s) = 0 ∧
    sumBK 6 (preEv b s) = 0 ∧ sumBK 7 (preEv b s) = 0 := by
  by_cases h : s = b
  · rw [preEv_eq b s h]
    simp [cntK, sumBK]
  · rw [preEv_ne b s h]
    simp [cntK, sumBK]

theorem runEv_draw (i k : Nat) :
    cntK 6 [runEv i k] + cntK 7 [runEv i k] = 1 ∧
    sumBK 6 [runEv i k] + sumBK 7 [runEv i k] = k := by
  by_cases h : k = 1
  · subst h
    rw [runEv_one]
    simp [cntK, sumBK]
  · rw [runEv_ne i k h]
    simp [cntK, sumBK]

theorem flatIdx_preEv (b s : Nat) : flatIdx (preEv b s) = [] := by
  by_cases h : s = b
  · rw [preEv_eq b s h]
    simp [flatIdx]
  · rw [preEv_ne b s h]
    simp [flatIdx, drawIdx]

theorem idsK_preEv (b s : Nat) : idsK 4 (preEv b s) = (if s = b then [] else [s]) := by
  by_cases h : s = b
  · rw [preEv_eq b s h]
    simp [idsK, h]
  · rw [preEv_ne b s h]
    simp [idsK, h]

theorem flatIdx_runEv (i k : Nat) : flatIdx [runEv i k] = seqN i k := by
  by_cases h : k = 1
  · subst h
    rw [runEv_one]
    simp [flatIdx, drawIdx, seqN] <;> omega
  · rw [runEv_ne i k h]
    simp [flatIdx, drawIdx]

theorem idsK_runEv (i k : Nat) : idsK 4 [runEv i k] = [] := by
  by_cases h : k = 1
  · subst h
    rw [runEv_one]
    simp [idsK]
  · rw [runEv_ne i k h]
    simp [idsK]

/-- The shader indices of a mixed singleton and of a base-instance run are the recorded indices. -/
theorem drawIdx_shader (i vid j : Nat) (hv : vid < 4) :
    drawIdx (6, 4 * i, 1, 0) = [i] ∧ vertexIndex (4 * i) vid 0 = i ∧
    vertexIndex 0 vid (i + j) = i + j := by
  have h := index_exact i vid j hv
  refine ⟨?_, h.1, h.2⟩
  simp [drawIdx] <;> omega

theorem emitRuns_nil (i b : Nat) : emitRuns i b [] = ([], b) := by simp [emitRuns]

theorem emitRuns_ev (i b s k : Nat) (rest : List (Nat × Nat)) :
    (emitRuns i b ((s, k) :: rest)).1 =
      preEv b s ++ [runEv i k] ++ (emitRuns (i + k) s rest).1 := by
  first
    | rfl
    | simp [emitRuns]

theorem emitRuns_st (i b s k : Nat) (rest : List (Nat × Nat)) :
    (emitRuns i b ((s, k) :: rest)).2 = (emitRuns (i + k) s rest).2 := by
  first
    | rfl
    | simp [emitRuns]

/-! ### The mixed branch (`emitRuns`) -/

/-- A mixed chunk emits only scissor sets and strip draws. -/
theorem emitRuns_kinds : ∀ (rs : List (Nat × Nat)) (i b : Nat),
    ∀ e ∈ (emitRuns i b rs).1, e.1 = 4 ∨ e.1 = 6 ∨ e.1 = 7
  | [], i, b => by
      intro e he
      simp [emitRuns] at he
  | (s, k) :: rest, i, b => by
      intro e he
      rw [emitRuns_ev] at he
      simp only [List.mem_append, List.mem_singleton] at he
      rcases he with (he | he) | he
      · exact Or.inl (preEv_kind b s e he)
      · subst he
        rcases runEv_kind i k with h | h
        · exact Or.inr (Or.inl h)
        · exact Or.inr (Or.inr h)
      · exact emitRuns_kinds rest (i + k) s e he

/-- One strip draw per run; the strip instance counts add up to the run lengths. -/
theorem emitRuns_draws : ∀ (rs : List (Nat × Nat)) (i b : Nat),
    cntK 6 (emitRuns i b rs).1 + cntK 7 (emitRuns i b rs).1 = rs.length ∧
    sumBK 6 (emitRuns i b rs).1 + sumBK 7 (emitRuns i b rs).1 = (rs.map Prod.snd).sum
  | [], i, b => by simp [emitRuns, cntK, sumBK]
  | (s, k) :: rest, i, b => by
      obtain ⟨ih1, ih2⟩ := emitRuns_draws rest (i + k) s
      obtain ⟨p1, p2, p3, p4⟩ := preEv_draw b s
      obtain ⟨d1, d2⟩ := runEv_draw i k
      rw [emitRuns_ev]
      simp only [cntK_append, sumBK_append, List.length_cons, List.map_cons, List.sum_cons]
      refine ⟨?_, ?_⟩ <;> omega

/-- Flattened record indices, the scissor-change list and the final bound scissor of the runs. -/
theorem emitRuns_idx : ∀ (rs : List (Nat × Nat)) (i b : Nat),
    flatIdx (emitRuns i b rs).1 = seqN i ((rs.map Prod.snd).sum) ∧
    idsK 4 (emitRuns i b rs).1 = dedupN b (rs.map Prod.fst) ∧
    (emitRuns i b rs).2 = lastOr b (rs.map Prod.fst)
  | [], i, b => by simp [emitRuns, flatIdx, idsK, seqN, dedupN, lastOr]
  | (s, k) :: rest, i, b => by
      obtain ⟨h1, h2, h3⟩ := emitRuns_idx rest (i + k) s
      refine ⟨?_, ?_, ?_⟩
      · rw [emitRuns_ev, flatIdx_append, flatIdx_append, flatIdx_preEv, flatIdx_runEv, h1]
        simp only [List.map_cons, List.sum_cons, List.nil_append]
        exact seqN_append k _ i
      · rw [emitRuns_ev, idsK_append, idsK_append, idsK_preEv, idsK_runEv, h2]
        simp [dedupN]
      · rw [emitRuns_st, h3]
        try (first
          | rfl
          | simp [lastOr])

/-! ### Chunk facts -/

/-- What a chunk body (everything after the constants upload and texture bind) must satisfy. -/
def BodyOK (X : List Ev) (n : Nat) (ids : List Nat) : Prop :=
  cntK 1 X = 0 ∧ cntK 2 X = 0 ∧ idsK 3 X = [] ∧ cntK 8 X = 0 ∧ sumAK 2 X = 0 ∧
  sumBK 2 X = 0 ∧ idsK 4 X = ids ∧ flatIdx X = seqN 0 n ∧
  sumBK 5 X + sumBK 6 X + sumBK 7 X = n ∧ 1 ≤ cntK 5 X + cntK 6 X + cntK 7 X

/-- What a whole chunk's events satisfy. -/
def ChunkEv (st1 : Option Nat) (p n : Nat) (ids : List Nat) (E : List Ev) : Prop :=
  (∃ T, E = (2, n, 48 * n, 0) :: T ∧ cntK 2 T = 0 ∧ flatIdx T = seqN 0 n) ∧
  cntK 1 E = 0 ∧ cntK 8 E = 0 ∧ cntK 2 E = 1 ∧ sumAK 2 E = n ∧ sumBK 2 E = 48 * n ∧
  idsK 3 E = (if st1 = some p then [] else [p]) ∧ idsK 4 E = ids ∧
  sumBK 5 E + sumBK 6 E + sumBK 7 E = n ∧ 1 ≤ cntK 5 E + cntK 6 E + cntK 7 E

theorem chunk_assemble (st1 : Option Nat) (p n : Nat) (ids : List Nat) (X : List Ev)
    (hb : BodyOK X n ids) : ChunkEv st1 p n ids (chunkEv st1 p n X) := by
  obtain ⟨b1, b2, b3, b8, bA, bB, bI, bF, bS, bC⟩ := hb
  unfold ChunkEv
  by_cases h : st1 = some p
  · have hE : chunkEv st1 p n X = (2, n, 48 * n, 0) :: X := by
      simp [chunkEv, texEv_eq st1 p h]
    rw [hE]
    refine ⟨⟨X, rfl, b2, bF⟩, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
      simp [cntK, sumAK, sumBK, idsK, h, b1, b2, b3, b8, bA, bB, bI, bS, bC] <;> omega
  · have hE : chunkEv st1 p n X = (2, n, 48 * n, 0) :: ((3, p, 0, 0) :: X) := by
      simp [chunkEv, texEv_ne st1 p h]
    rw [hE]
    refine ⟨⟨(3, p, 0, 0) :: X, rfl, ?_, ?_⟩, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
    all_goals
      simp [cntK, sumAK, sumBK, idsK, flatIdx, drawIdx, h, b1, b2, b3, b8, bA, bB, bI, bF, bS, bC]
    all_goals omega

theorem uniform_body (b s m : Nat) :
    BodyOK (preEv b s ++ [(5, 0, m + 1, 0)]) (m + 1) (dedupN b (List.replicate (m + 1) s)) := by
  rw [dedupN_replicate]
  by_cases h : s = b
  · rw [preEv_eq b s h]
    simp [BodyOK, cntK, sumAK, sumBK, idsK, flatIdx, drawIdx, h]
  · rw [preEv_ne b s h]
    simp [BodyOK, cntK, sumAK, sumBK, idsK, flatIdx, drawIdx, h]

theorem mixed_body (b : Nat) (scs : List Nat) (hn : 1 ≤ scs.length) :
    BodyOK (emitRuns 0 b (runs scs)).1 scs.length (dedupN b scs) := by
  have hk := emitRuns_kinds (runs scs) 0 b
  have hd := emitRuns_draws (runs scs) 0 b
  have hx := emitRuns_idx (runs scs) 0 b
  have ht := runs_total scs
  have hz : ∀ j, j ≠ 4 → j ≠ 6 → j ≠ 7 → ∀ e ∈ (emitRuns 0 b (runs scs)).1, e.1 ≠ j := by
    intro j h4 h6 h7 e he
    rcases hk e he with h | h | h <;> omega
  have h5 : sumBK 5 (emitRuns 0 b (runs scs)).1 = 0 :=
    sumBK_zero 5 _ (hz 5 (by decide) (by decide) (by decide))
  have c5 : cntK 5 (emitRuns 0 b (runs scs)).1 = 0 :=
    cntK_zero 5 _ (hz 5 (by decide) (by decide) (by decide))
  have hpos : 1 ≤ (runs scs).length := by
    cases h1 : runs scs with
    | nil =>
        rw [h1] at ht
        simp only [List.map_nil, List.sum_nil] at ht
        omega
    | cons a l => simp
  refine ⟨cntK_zero 1 _ (hz 1 (by decide) (by decide) (by decide)),
    cntK_zero 2 _ (hz 2 (by decide) (by decide) (by decide)),
    idsK_nil_of 3 _ (hz 3 (by decide) (by decide) (by decide)),
    cntK_zero 8 _ (hz 8 (by decide) (by decide) (by decide)),
    sumAK_zero 2 _ (hz 2 (by decide) (by decide) (by decide)),
    sumBK_zero 2 _ (hz 2 (by decide) (by decide) (by decide)), ?_, ?_, ?_, ?_⟩
  · rw [hx.2.1, dedup_runs]
  · rw [hx.1, ht]
  · omega
  · omega

theorem emitChunk_uni (st : Option Nat × Nat) (r0 : Rec) (tl : List Rec)
    (h : (r0 :: tl).map Rec.sc = List.replicate (r0 :: tl).length r0.sc) :
    emitChunk st (r0 :: tl) =
      (chunkEv st.1 r0.page (r0 :: tl).length (preEv st.2 r0.sc ++ [(5, 0, (r0 :: tl).length, 0)]),
        (some r0.page, r0.sc)) := by
  simp only [emitChunk, h, ↓reduceIte]

theorem emitChunk_mix (st : Option Nat × Nat) (r0 : Rec) (tl : List Rec)
    (h : ¬ ((r0 :: tl).map Rec.sc = List.replicate (r0 :: tl).length r0.sc)) :
    emitChunk st (r0 :: tl) =
      (chunkEv st.1 r0.page (r0 :: tl).length (emitRuns 0 st.2 (runs ((r0 :: tl).map Rec.sc))).1,
        (some r0.page, (emitRuns 0 st.2 (runs ((r0 :: tl).map Rec.sc))).2)) := by
  simp only [emitChunk, h, ↓reduceIte]

/-- Every nonempty chunk: one constants upload first, a texture bind only on a page change, the
scissor sets of the scissor-change list, draws that cover each record once in order, no
pipeline bind or restore, and the new binding state. -/
theorem emitChunk_facts (st : Option Nat × Nat) (r0 : Rec) (tl : List Rec) :
    ChunkEv st.1 r0.page (r0 :: tl).length (dedupN st.2 ((r0 :: tl).map Rec.sc))
      (emitChunk st (r0 :: tl)).1 ∧
    (emitChunk st (r0 :: tl)).2 = (some r0.page, lastOr st.2 ((r0 :: tl).map Rec.sc)) := by
  by_cases hu : (r0 :: tl).map Rec.sc = List.replicate (r0 :: tl).length r0.sc
  · rw [emitChunk_uni st r0 tl hu]
    have hl : (r0 :: tl).length = tl.length + 1 := rfl
    have hb := uniform_body st.2 r0.sc tl.length
    have hb' : BodyOK (preEv st.2 r0.sc ++ [(5, 0, (r0 :: tl).length, 0)]) (r0 :: tl).length
        (dedupN st.2 ((r0 :: tl).map Rec.sc)) := by
      rw [hu, hl]
      exact hb
    refine ⟨chunk_assemble _ _ _ _ _ hb', ?_⟩
    have hlast : lastOr st.2 ((r0 :: tl).map Rec.sc) = r0.sc := by
      rw [hu, hl, lastOr_replicate]
    exact congrArg (Prod.mk (some r0.page)) hlast.symm
  · rw [emitChunk_mix st r0 tl hu]
    have hn : 1 ≤ ((r0 :: tl).map Rec.sc).length := by simp
    have hb := mixed_body st.2 ((r0 :: tl).map Rec.sc) hn
    have hlen : ((r0 :: tl).map Rec.sc).length = (r0 :: tl).length := by simp
    rw [hlen] at hb
    refine ⟨chunk_assemble _ _ _ _ _ hb, ?_⟩
    have hx := (emitRuns_idx (runs ((r0 :: tl).map Rec.sc)) 0 st.2).2.2
    have hlast : (emitRuns 0 st.2 (runs ((r0 :: tl).map Rec.sc))).2 =
        lastOr st.2 ((r0 :: tl).map Rec.sc) := by
      rw [hx, lastOr_runs]
    exact congrArg (Prod.mk (some r0.page)) hlast

/-- Uniform shortcut equivalence: for a chunk whose scissors all equal `s`, the one instanced draw
makes the same scissor transition, selects the same records and ends with the same bound scissor
as the mixed run emission. -/
theorem uniform_shortcut_equiv (b s m : Nat) :
    idsK 4 (preEv b s ++ [(5, 0, m + 1, 0)]) =
      idsK 4 (emitRuns 0 b (runs (List.replicate (m + 1) s))).1 ∧
    flatIdx (preEv b s ++ [(5, 0, m + 1, 0)]) =
      flatIdx (emitRuns 0 b (runs (List.replicate (m + 1) s))).1 ∧
    s = (emitRuns 0 b (runs (List.replicate (m + 1) s))).2 := by
  rw [runs_replicate s m]
  obtain ⟨h1, h2, h3⟩ := emitRuns_idx [(s, m + 1)] 0 b
  refine ⟨?_, ?_, ?_⟩
  · rw [h2]
    by_cases h : s = b <;> simp [idsK_append, idsK_preEv, idsK, dedupN, h]
  · rw [h1, flatIdx_append, flatIdx_preEv]
    simp [flatIdx, drawIdx]
  · rw [h3]
    simp [lastOr]

/-! ### Chunk sequences: binding cache, indices across draw calls, counters -/

/-- Texture binds a cache emits for a sequence of chunk pages. -/
def dedupA : Option Nat → List Nat → List Nat
  | _, [] => []
  | b, p :: ps => (if b = some p then [] else [p]) ++ dedupA (some p) ps

def pageOf : List Rec → Nat
  | [] => 0
  | r :: _ => r.page

theorem planChunks_ev (st : Option Nat × Nat) (c : List Rec) (cs : List (List Rec)) :
    (planChunks st (c :: cs)).1 = (emitChunk st c).1 ++ (planChunks (emitChunk st c).2 cs).1 := by
  first
    | rfl
    | simp [planChunks]

theorem planChunks_st (st : Option Nat × Nat) (c : List Rec) (cs : List (List Rec)) :
    (planChunks st (c :: cs)).2 = (planChunks (emitChunk st c).2 cs).2 := by
  first
    | rfl
    | simp [planChunks]

theorem planChunks_facts : ∀ (L : List (List Rec)) (st : Option Nat × Nat),
    (∀ c ∈ L, c ≠ []) →
    cntK 1 (planChunks st L).1 = 0 ∧ cntK 8 (planChunks st L).1 = 0 ∧
    cntK 2 (planChunks st L).1 = L.length ∧
    sumAK 2 (planChunks st L).1 = (L.map List.length).sum ∧
    sumBK 2 (planChunks st L).1 = 48 * (L.map List.length).sum ∧
    idsK 3 (planChunks st L).1 = dedupA st.1 (L.map pageOf) ∧
    idsK 4 (planChunks st L).1 = dedupN st.2 ((L.flatten).map Rec.sc) ∧
    sumBK 5 (planChunks st L).1 + sumBK 6 (planChunks st L).1 + sumBK 7 (planChunks st L).1 =
      (L.map List.length).sum ∧
    (planChunks st L).2.2 = lastOr st.2 ((L.flatten).map Rec.sc) ∧
    (∀ off cur, selFold off cur (planChunks st L).1 = seqN (off + cur) ((L.map List.length).sum))
  | [], st => fun _ => by
      simp [planChunks, cntK, sumAK, sumBK, idsK, dedupA, dedupN, lastOr, selFold, seqN]
  | c :: cs, st => fun hne => by
      cases c with
      | nil => exact (hne [] (by simp) rfl).elim
      | cons r0 tl =>
          have hne' : ∀ x ∈ cs, x ≠ [] := fun x hx => hne x (by simp [hx])
          obtain ⟨hC, hF⟩ := emitChunk_facts st r0 tl
          obtain ⟨⟨T, hE, hT2, hTf⟩, c1, c8, c2, sA, sB, i3, i4, sBD, cD⟩ := hC
          have ih := planChunks_facts cs (emitChunk st (r0 :: tl)).2 hne'
          rw [hF] at ih
          dsimp only at ih
          obtain ⟨j1, j8, j2, jA, jB, j3, j4, jBD, jL, jS⟩ := ih
          have e1 := planChunks_ev st (r0 :: tl) cs
          have e2 := planChunks_st st (r0 :: tl) cs
          rw [hF] at e1 e2
          simp only [List.map_cons] at jA jB jBD
          refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
          · rw [e1, cntK_append]
            omega
          · rw [e1, cntK_append]
            omega
          · rw [e1, cntK_append]
            simp only [List.length_cons]
            omega
          · rw [e1, sumAK_append]
            simp only [List.map_cons, List.sum_cons]
            omega
          · rw [e1, sumBK_append]
            simp only [List.map_cons, List.sum_cons]
            omega
          · rw [e1, idsK_append, i3, j3]
            simp [dedupA, pageOf]
          · rw [e1, idsK_append, i4, j4]
            rw [List.flatten_cons, List.map_append, dedupN_append]
          · rw [e1, sumBK_append 5, sumBK_append 6, sumBK_append 7]
            simp only [List.map_cons, List.sum_cons]
            omega
          · rw [e2, jL]
            rw [List.flatten_cons, List.map_append, lastOr_append]
          · intro off cur
            rw [e1, hE, List.cons_append, selFold_two, selFold_noTwo T _ _ _ hT2, hTf,
              seqN_map, jS (off + cur) _, Nat.zero_add]
            simp only [List.map_cons, List.sum_cons]
            exact seqN_append _ _ _

theorem restEv_prop (sc : Nat) :
    cntK 1 (restEv sc) = 0 ∧ cntK 2 (restEv sc) = 0 ∧
    cntK 8 (restEv sc) = (if sc ≠ 0 then 1 else 0) ∧
    sumAK 2 (restEv sc) = 0 ∧ sumBK 2 (restEv sc) = 0 ∧
    idsK 3 (restEv sc) = [] ∧ idsK 4 (restEv sc) = [] ∧
    sumBK 5 (restEv sc) = 0 ∧ sumBK 6 (restEv sc) = 0 ∧ sumBK 7 (restEv sc) = 0 := by
  by_cases h : sc = 0
  · have e : restEv sc = [] := by simp [restEv, h]
    rw [e]
    simp [cntK, sumAK, sumBK, idsK, h]
  · have e : restEv sc = [(8, 0, 0, 0)] := by simp [restEv, h]
    rw [e]
    simp [cntK, sumAK, sumBK, idsK, h]

theorem open_prop :
    cntK 1 ([(1, 0, 0, 0)] : List Ev) = 1 ∧ cntK 2 ([(1, 0, 0, 0)] : List Ev) = 0 ∧
    cntK 8 ([(1, 0, 0, 0)] : List Ev) = 0 ∧
    sumAK 2 ([(1, 0, 0, 0)] : List Ev) = 0 ∧ sumBK 2 ([(1, 0, 0, 0)] : List Ev) = 0 ∧
    idsK 3 ([(1, 0, 0, 0)] : List Ev) = [] ∧ idsK 4 ([(1, 0, 0, 0)] : List Ev) = [] ∧
    sumBK 5 ([(1, 0, 0, 0)] : List Ev) = 0 ∧ sumBK 6 ([(1, 0, 0, 0)] : List Ev) = 0 ∧
    sumBK 7 ([(1, 0, 0, 0)] : List Ev) = 0 := by
  simp [cntK, sumAK, sumBK, idsK]

theorem selFold_plan (E : List Ev) (sc off cur : Nat) :
    selFold off cur ([(1, 0, 0, 0)] ++ E ++ restEv sc) = selFold off cur E := by
  by_cases h : sc = 0
  · have e : restEv sc = [] := by simp [restEv, h]
    rw [e]
    simp [selFold, drawIdx]
  · have e : restEv sc = [(8, 0, 0, 0)] := by simp [restEv, h]
    rw [e]
    have e2 : ([(1, 0, 0, 0)] ++ E ++ [(8, 0, 0, 0)] : List Ev) =
        (1, 0, 0, 0) :: (E ++ [(8, 0, 0, 0)]) := by simp
    rw [e2]
    simp [selFold, drawIdx, selFold_snoc8]

theorem plan_nil : plan [] = [] := by simp [plan]

theorem plan_ne (ds : List Rec) (hne : ds ≠ []) :
    plan ds = [(1, 0, 0, 0)] ++ (planChunks (none, 0) (split [] ds)).1 ++
      restEv (planChunks (none, 0) (split [] ds)).2.2 := by
  first
    | (simp [plan, hne]; done)
    | (unfold plan; rw [if_neg hne])

theorem dedupA_none_pos (p : Nat) (ps : List Nat) : 1 ≤ (dedupA none (p :: ps)).length := by
  simp [dedupA] <;> omega

/-- The plan of a nonempty span, against the specification: one pipeline bind first, one constants
upload per chunk, texture binds exactly where the chunk page differs from the bound one (and for
the first chunk), scissor sets exactly where the target scissor differs from the bound one, every
record drawn exactly once in input order across all draw calls, and a final full-scissor restore
exactly when the last scissor is not the full target. -/
theorem plan_facts (ds : List Rec) (hne : ds ≠ []) :
    cntK 1 (plan ds) = 1 ∧
    cntK 8 (plan ds) = (if lastOr 0 (ds.map Rec.sc) ≠ 0 then 1 else 0) ∧
    cntK 2 (plan ds) = (split [] ds).length ∧
    sumAK 2 (plan ds) = ds.length ∧ sumBK 2 (plan ds) = 48 * ds.length ∧
    idsK 3 (plan ds) = dedupA none ((split [] ds).map pageOf) ∧
    idsK 4 (plan ds) = dedupN 0 (ds.map Rec.sc) ∧
    sumBK 5 (plan ds) + sumBK 6 (plan ds) + sumBK 7 (plan ds) = ds.length ∧
    selFold 0 0 (plan ds) = seqN 0 ds.length ∧
    plan ds = [(1, 0, 0, 0)] ++ (planChunks (none, 0) (split [] ds)).1 ++
      restEv (lastOr 0 (ds.map Rec.sc)) := by
  obtain ⟨p1, p8, p2, pA, pB, p3, p4, pBD, pL, pS⟩ :=
    planChunks_facts (split [] ds) (none, 0) (split_chunks_ne ds)
  dsimp only at p3 p4 pL
  have hf : (split [] ds).flatten = ds := by
    have h := split_flatten ds []
    simpa using h
  have hlen : ((split [] ds).map List.length).sum = ds.length := by
    have h : (split [] ds).flatten.length = ((split [] ds).map List.length).sum :=
      List.length_flatten
    rw [hf] at h
    exact h.symm
  rw [hf] at p4 pL
  rw [hlen] at pA pB pBD
  have pS' := pS 0 0
  rw [hlen] at pS'
  simp only [Nat.add_zero] at pS'
  have hshape : plan ds = [(1, 0, 0, 0)] ++ (planChunks (none, 0) (split [] ds)).1 ++
      restEv (lastOr 0 (ds.map Rec.sc)) := by
    rw [plan_ne ds hne, pL]
  obtain ⟨r1, r2, r8, rA, rB, r3, r4, r5, r6, r7⟩ := restEv_prop (lastOr 0 (ds.map Rec.sc))
  obtain ⟨o1, o2, o8, oA, oB, o3, o4, o5, o6, o7⟩ := open_prop
  rw [hshape]
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, rfl⟩
  · rw [cntK_append, cntK_append]
    omega
  · rw [cntK_append, cntK_append]
    omega
  · rw [cntK_append, cntK_append]
    omega
  · rw [sumAK_append, sumAK_append]
    omega
  · rw [sumBK_append, sumBK_append]
    omega
  · rw [idsK_append, idsK_append, o3, r3, p3]
    simp
  · rw [idsK_append, idsK_append, o4, r4, p4]
    simp
  · rw [sumBK_append 5, sumBK_append 5, sumBK_append 6, sumBK_append 6, sumBK_append 7,
      sumBK_append 7]
    omega
  · rw [selFold_plan, pS']

/-- Counter relationships of the whole plan against the specification (design "Proof
correspondence"): `draws = instances = records`, `constant_bytes = 48 * records`,
`flushes = chunks`, one pipeline bind, `page_switches = texture_binds - 1`, scissor sets as the
scissor-change list, and a restore exactly when the last scissor is not full. -/
theorem plan_stats (ds : List Rec) (hne : ds ≠ []) :
    statsOf (plan ds) =
      [ds.length, (split [] ds).length,
       (dedupA none ((split [] ds).map pageOf)).length - 1,
       (dedupN 0 (ds.map Rec.sc)).length, 1,
       (dedupA none ((split [] ds).map pageOf)).length,
       48 * ds.length, cntK 5 (plan ds) + cntK 6 (plan ds) + cntK 7 (plan ds), ds.length,
       if lastOr 0 (ds.map Rec.sc) ≠ 0 then 1 else 0] := by
  obtain ⟨f1, f8, f2, fA, fB, f3, f4, fBD, _, _⟩ := plan_facts ds hne
  have t3 : cntK 3 (plan ds) = (dedupA none ((split [] ds).map pageOf)).length := by
    rw [← idsK_length, f3]
  have t4 : cntK 4 (plan ds) = (dedupN 0 (ds.map Rec.sc)).length := by
    rw [← idsK_length, f4]
  have tpos : 1 ≤ (dedupA none ((split [] ds).map pageOf)).length := by
    obtain ⟨c, rest, e⟩ := split_ne ds hne
    rw [e]
    simp only [List.map_cons]
    exact dedupA_none_pos _ _
  have hs : statsOf (plan ds) =
      [sumAK 2 (plan ds), cntK 2 (plan ds),
       cntK 3 (plan ds) - (if cntK 3 (plan ds) = 0 then 0 else 1), cntK 4 (plan ds),
       cntK 1 (plan ds), cntK 3 (plan ds), sumBK 2 (plan ds),
       cntK 5 (plan ds) + cntK 6 (plan ds) + cntK 7 (plan ds),
       sumBK 5 (plan ds) + sumBK 6 (plan ds) + sumBK 7 (plan ds), cntK 8 (plan ds)] := rfl
  have hnz : ¬ ((dedupA none ((split [] ds).map pageOf)).length = 0) := by omega
  rw [hs, fA, f2, t3, t4, f1, fB, fBD, f8] <;> simp only [hnz, ↓reduceIte]

/-- Draws, flushes and the fold agree on an empty span: it does no work. -/
theorem plan_nil_stats : statsOf (plan []) = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0] := by
  simp [plan, statsOf, cntK, sumAK, sumBK]

end Gekko.Atlas
