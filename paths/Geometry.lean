/-
  Discrete invariants behind the prepared path geometry (paths/geometry.odin, encode.odin).
  Natural-number models of counters, the depth-first curve stack, band prefix ranges, the
  scatter pass, row-to-band mapping, half-open clipping, the 4 x 4 coverage count and the
  ordering of filtered draws. Each theorem names the Odin guard it relies on.

  Not covered here (direct tests obligations): floating point flattening, stroke polygon
  construction, shader arithmetic, blend rounding and shader/host layout.
  Self-contained; proofs use `omega`, `simp`, `decide` and basic List lemmas. No sorry and
  no axioms beyond the core ones.
-/
namespace Gekko.Paths

/-! ## Checked counters (`charge`, `scratch_push`, limits on edges, nodes, refs) -/

/-- Checked addition against an inclusive ceiling. -/
def addChecked (a b limit : Nat) : Option Nat :=
  if a + b ≤ limit then some (a + b) else none

/-- A successful checked add is the exact sum and respects the ceiling. -/
theorem addChecked_le (a b l r : Nat) (h : addChecked a b l = some r) :
    r = a + b ∧ r ≤ l := by
  unfold addChecked at h
  by_cases hc : a + b ≤ l
  · rw [ite_eq_left hc] at h
    have h2 : a + b = r := by simpa using h
    omega
  · rw [ite_eq_right hc] at h
    simp at h

/-- A rejected add really exceeds the ceiling, so nothing is truncated or coarsened. -/
theorem addChecked_none (a b l : Nat) (h : addChecked a b l = none) : l < a + b := by
  unfold addChecked at h
  by_cases hc : a + b ≤ l
  · rw [ite_eq_left hc] at h
    simp at h
  · omega

/-- Overflow-free form used by `charge`: with `gen ≤ limit`, `k ≤ limit - gen` is exactly
    `gen + k ≤ limit`, so the comparison itself can never wrap. -/
theorem charge_form_iff (gen k limit : Nat) (h : gen ≤ limit) :
    k ≤ limit - gen ↔ gen + k ≤ limit := by
  omega

/-- An accepted charge keeps the invariant `generated ≤ limit`. -/
theorem charge_invariant (gen k limit : Nat) (h : gen ≤ limit) (hk : k ≤ limit - gen) :
    gen + k ≤ limit := by
  omega

/-- `arc_steps` bounds the step count by the edge limit in floating point before narrowing,
    so `n + 2` stays far below the signed 64-bit ceiling. -/
theorem arc_charge_fits (n edges : Nat) (hn : n ≤ edges) (he : edges ≤ 4611686018427387904) :
    n + 2 < 9223372036854775807 := by
  omega

/-- Merging the last run with the first across a closed seam (`last ++ first[1:]`) keeps
    every vertex exactly once: the shared seam vertex is not duplicated. -/
theorem seam_merge_count (last first : Nat) (hf : 1 ≤ first) :
    last + (first - 1) + 1 = last + first := by
  omega

/-- The whole-draw sample work sum (4096 draws, 2048 bands, one band term each) fits u64. -/
theorem aggregate_work_fits : 4096 * 2048 * (16 * 16384 * 8 * 8192) < 2 ^ 64 := by
  decide

/-- Checked append: pushing into a buffer below capacity keeps `len ≤ cap`. -/
theorem push_within_capacity (len cap : Nat) (h : len < cap) : len + 1 ≤ cap := by
  omega

/-- Capacity growth (`reserve`) at least doubles but never lowers capacity, so after the
    reserve the append fits. -/
theorem grow_fits (len cap : Nat) (h : len = cap) : len < max 16 (cap * 2) ∨ cap = 0 := by
  omega

/-- The largest per-term sample work fits in u64, so checked u64 arithmetic cannot wrap
    for one band term (16 x 16384 x 8 x 8192). -/
theorem band_term_fits : 16 * 16384 * 8 * 8192 < 2 ^ 64 := by
  decide

/-- Reference counts stay below the u32 range for the documented ceiling. -/
theorem refs_fit_u32 : 1048576 < 2 ^ 32 := by
  decide

/-! ## Depth-first curve stack (`flatten_curve`)

  A stack of depths is a function from slot to depth plus a size. The invariant is that
  slot `i` holds a depth of at least `i`. A split pops the top (depth `d`) and pushes its
  right and left children, both at depth `d + 1`, which is exactly what the Odin loop does.
-/

def Inv (n : Nat) (f : Nat → Nat) : Prop := ∀ i, i < n → i ≤ f i

/-- Stack after replacing the top slot `n - 1` by its two children. -/
def splitTop (n : Nat) (f : Nat → Nat) (i : Nat) : Nat :=
  if i + 1 = n ∨ i = n then f (n - 1) + 1 else f i

theorem split_inv (n : Nat) (f : Nat → Nat) (hn : 1 ≤ n) (h : Inv n f) :
    Inv (n + 1) (splitTop n f) := by
  intro i hi
  unfold splitTop
  by_cases hc : i + 1 = n ∨ i = n
  · rw [ite_eq_left hc]
    have h1 := h (n - 1) (by omega)
    omega
  · rw [ite_eq_right hc]
    exact h i (by omega)

/-- Popping a finished leaf keeps the invariant. -/
theorem pop_inv (n : Nat) (f : Nat → Nat) (h : Inv n f) : Inv (n - 1) f := by
  intro i hi
  exact h i (by omega)

/-- With every depth at most `D`, the stack holds at most `D + 1` entries. This is why
    `stack: [MAX_CURVE_DEPTH + 2]Bez` suffices. -/
theorem stack_bound (n D : Nat) (f : Nat → Nat) (hn : 1 ≤ n) (h : Inv n f)
    (hD : ∀ i, i < n → f i ≤ D) : n ≤ D + 1 := by
  have h1 := h (n - 1) (by omega)
  have h2 := hD (n - 1) (by omega)
  omega

/-- A split is only taken below the depth limit (`b.depth >= max_depth` is an error), so
    children never exceed it. -/
theorem split_depth_le (n D : Nat) (f : Nat → Nat) (hd : f (n - 1) < D)
    (hall : ∀ i, i < n → f i ≤ D) : ∀ i, i < n + 1 → splitTop n f i ≤ D := by
  intro i hi
  unfold splitTop
  by_cases hc : i + 1 = n ∨ i = n
  · rw [ite_eq_left hc]
    omega
  · rw [ite_eq_right hc]
    exact hall i (by omega)

/-! ## Band prefix ranges (`build_geometry` count, prefix sum, scatter, `verify_bands`) -/

/-- Offsets are monotone: a prefix sum of nonnegative counts. -/
def Mono (off : Nat → Nat) : Prop := ∀ a b, a ≤ b → off a ≤ off b

/-- Every live slot below the terminal offset lies in some band range. -/
theorem band_exists (off : Nat → Nat) :
    ∀ (B s : Nat), off 0 ≤ s → s < off B → ∃ b, b < B ∧ off b ≤ s ∧ s < off (b + 1) := by
  intro B
  induction B with
  | zero =>
    intro s h0 h1
    omega
  | succ k ih =>
    intro s h0 h1
    by_cases hc : s < off k
    · obtain ⟨b, hb, h2, h3⟩ := ih s h0 hc
      exact ⟨b, by omega, h2, h3⟩
    · exact ⟨k, by omega, by omega, h1⟩

/-- Ranges of different bands never share a slot, so each slot belongs to one band. -/
theorem band_unique (off : Nat → Nat) (hm : Mono off) (b1 b2 s : Nat)
    (h1 : off b1 ≤ s ∧ s < off (b1 + 1)) (h2 : off b2 ≤ s ∧ s < off (b2 + 1)) : b1 = b2 := by
  rcases Nat.lt_trichotomy b1 b2 with h | h | h
  · have h3 := hm (b1 + 1) b2 (by omega)
    omega
  · exact h
  · have h3 := hm (b2 + 1) b1 (by omega)
    omega

/-- Scatter writes stay in range: the j-th reference of band `b` lands inside the band's
    own range, which ends at or below the total reference count. -/
theorem scatter_in_range (off : Nat → Nat) (hm : Mono off) (B b j : Nat) (hb : b < B)
    (hj : j < off (b + 1) - off b) : off b ≤ off b + j ∧ off b + j < off (b + 1) ∧
      off (b + 1) ≤ off B := by
  have h1 := hm (b + 1) B (by omega)
  have h2 := hm b (b + 1) (by omega)
  omega

/-- Counting writes through the cursor never overruns the band: after `j` writes the
    cursor is `off b + j`, still within the range while `j < count`. -/
theorem cursor_bounded (lo hi j : Nat) (h : j < hi - lo) : lo + j < hi := by
  omega

/-- Every stored edge id is below the edge count (ids come from `range edges`). -/
theorem ids_valid (E : Nat) (p : Nat → Bool) : ∀ x ∈ (List.range E).filter p, x < E := by
  intro x hx
  exact List.mem_range.mp (List.mem_filter.mp hx).1

/-- Within one band edge ids are written in increasing edge order, hence strictly
    increasing and unique (the check in `verify_bands`). -/
theorem band_ids_strict (E : Nat) (p : Nat → Bool) :
    ((List.range E).filter p).Pairwise (· < ·) :=
  List.Pairwise.sublist List.filter_sublist List.pairwise_lt_range

/-! ## Rows and bands (`band_of_row`, `plan_draw`) -/

/-- Any target row selects a valid band, including the partial last band. -/
theorem row_band_valid (row H : Nat) (h : row < H) : row / 8 < (H + 7) / 8 := by
  omega

/-- A row lies inside the 8 row range of its band. -/
theorem row_in_band (row : Nat) : 8 * (row / 8) ≤ row ∧ row < 8 * (row / 8) + 8 := by
  omega

/-- The bands cover every row of the target and the last band reaches at most 7 rows
    past it. -/
theorem bands_cover (H : Nat) : H ≤ 8 * ((H + 7) / 8) ∧ 8 * ((H + 7) / 8) < H + 8 := by
  omega

/-- A band index below the band count has a nonempty start row inside the target. -/
theorem band_start_in_target (b H : Nat) (h : b < (H + 7) / 8) : 8 * b < H := by
  omega

/-! ## Half-open clipping (`plan_draw`) -/

def InSpan (lo hi p : Nat) : Prop := lo ≤ p ∧ p < hi

/-- Intersecting the geometry box, the clip box and the target is membership in all. -/
theorem span_intersection (a b c d e f p : Nat) :
    InSpan (max a (max c e)) (min b (min d f)) p ↔
      InSpan a b p ∧ InSpan c d p ∧ InSpan e f p := by
  unfold InSpan
  omega

/-- A draw box whose far edge is within the target stays inside the target. -/
theorem box_in_target (l r n p : Nat) (h : r ≤ n) (hp : InSpan l r p) : p < n := by
  unfold InSpan at hp
  omega

/-- Clamped edges are within the target and keep their order. -/
theorem clamp_in_range (v n : Nat) : min v n ≤ n := by
  omega

theorem clamp_monotone (a b n : Nat) (h : a ≤ b) : min a n ≤ min b n := by
  omega

/-- Adjacent spans sharing an edge never both contain a pixel. -/
theorem span_disjoint (a b c p : Nat) : ¬ (InSpan a b p ∧ InSpan b c p) := by
  unfold InSpan
  omega

/-! ## Coverage count (`path_fragment`) -/

/-- Sample slot `4 j + i` of the 4 x 4 lattice is below 16. -/
theorem lattice_slot (i j : Nat) (hi : i < 4) (hj : j < 4) : 4 * j + i < 16 := by
  omega

/-- The selected sample count is at most 16, so coverage is at most 1. -/
theorem coverage_le (p : Nat → Bool) : ((List.range 16).filter p).length ≤ 16 := by
  have h := List.length_filter_le p (List.range 16)
  rw [List.length_range] at h
  exact h

/-! ## Draw order (`validate_draws`, `emit_validated`) -/

/-- Skipping invisible draws preserves strict submission order and uniqueness: a visible
    draw index appears once, and in the order it was submitted. -/
theorem order_preserved (count : Nat) (covers : Nat → Bool) :
    ((List.range count).filter covers).Pairwise (· < ·) :=
  List.Pairwise.sublist List.filter_sublist List.pairwise_lt_range

/-- Every emitted draw index is a submitted index. -/
theorem emitted_submitted (count : Nat) (covers : Nat → Bool) :
    ∀ x ∈ (List.range count).filter covers, x < count := by
  intro x hx
  exact List.mem_range.mp (List.mem_filter.mp hx).1

end Gekko.Paths
