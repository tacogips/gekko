/-
  Checked decisions of the Gekko scene painter (scene_paint/design.md, "Proof correspondence";
  scene_paint/decide.odin).

  Scope: the pure integer/Nat decisions that production calls directly:
    layout_for, list_fits, generation_decide, first_failure (guard order and error codes) and
    the clip-to-pixel coverage rule used by clip_rect + text placement.
  Each Odin procedure is compared with the executable definitions below, row by row, through
  scene_paint/ContractDriver.lean (SCENE_PAINT_ORACLE). These theorems do NOT cover
  floating-point rounding, native shaping or fallback, GPU safety, driver completion, allocator
  behavior or caller synchronization. The clip rule is proved only for the dyadic fixtures the
  driver enumerates (power-of-two logical extents, scales 1 and 2, edges in quarter points),
  where (edge / logical) * pixels is exact in binary floating point.

  Encoding. Integers are Lean `Int`, so the minimum and maximum 64-bit values need no special
  case. Generations are `Nat` (u64 maximum 18446744073709551615).
    layout code: 0 valid, 1 axis outside 1..16384, 2 staging above 2^28 (Capacity).
    generation code: 0 accept, 1 zero, 2 stale (Gen_Decision order).
    error codes (Error enum order): None 0, Bad_Input 1, Not_Ready 2, Already_Initialized 3,
      Stale 4, Capacity 5, Allocation 6, Text 7, Metal 8, GPU 9.
  Only core Lean (`omega`, `split`, `simp`); nothing is admitted. This file is pure: no main, IO
  or external implementation.
-/
namespace Gekko.ScenePaint

/-! ## Capture layout: stride = 4w, pitch = 256 * ceil(4w / 256), staging = pitch * h -/

/-- 256 * ceil(4w/256), written with floor division as 256 * ((4w + 255) / 256). -/
def pitchOf (w : Int) : Int := 256 * ((4 * w + 255) / 256)

def stagingOf (w h : Int) : Int := pitchOf w * h

def layoutCode (w h : Int) : Nat :=
  if w < 1 ∨ 16384 < w ∨ h < 1 ∨ 16384 < h then 1
  else if stagingOf w h ≤ 268435456 then 0 else 2

/-- The published rule: 256 * ceil(4w/256) * h is exactly the staging size. -/
theorem staging_def (w h : Int) : stagingOf w h = 256 * ((4 * w + 255) / 256) * h := rfl

theorem layout_ok_iff (w h : Int) :
    layoutCode w h = 0 ↔
      (1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 ∧ stagingOf w h ≤ 268435456) := by
  unfold layoutCode
  split <;> (try split) <;> omega

theorem layout_bad_axis_iff (w h : Int) :
    layoutCode w h = 1 ↔ (w < 1 ∨ 16384 < w ∨ h < 1 ∨ 16384 < h) := by
  unfold layoutCode
  split <;> (try split) <;> omega

theorem layout_over_iff (w h : Int) :
    layoutCode w h = 2 ↔
      (1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 ∧ 268435456 < stagingOf w h) := by
  unfold layoutCode
  split <;> (try split) <;> omega

theorem layout_total (w h : Int) :
    layoutCode w h = 0 ∨ layoutCode w h = 1 ∨ layoutCode w h = 2 := by
  unfold layoutCode
  split <;> (try split) <;> omega

/-- The aligned pitch is a multiple of 256 that covers a tight row without exceeding it by a
    full alignment unit. -/
theorem pitch_covers (w : Int) (_hw : 1 ≤ w) :
    4 * w ≤ pitchOf w ∧ pitchOf w < 4 * w + 256 ∧ pitchOf w % 256 = 0 := by
  unfold pitchOf
  omega

/-- Every in-range 4-byte pixel lies inside its aligned row. -/
theorem pixel_in_row (w x : Int) (_h0 : 0 ≤ x) (h1 : x < w) : 4 * x + 3 < pitchOf w := by
  unfold pitchOf
  omega

/-- Every in-range 4-byte pixel lies inside the staging image. -/
theorem pixel_in_image (w h x y : Int) (hx0 : 0 ≤ x) (hx1 : x < w) (_hy0 : 0 ≤ y)
    (hy1 : y < h) : y * pitchOf w + 4 * x + 3 < stagingOf w h := by
  have hrow := pixel_in_row w x hx0 hx1
  have hnn : 0 ≤ pitchOf w := by unfold pitchOf; omega
  have hm : (y + 1) * pitchOf w ≤ h * pitchOf w := by
    first
      | exact Int.mul_le_mul_of_nonneg_right (by omega) hnn
      | exact Int.mul_le_mul (by omega) (Int.le_refl _) hnn (by omega)
  have he : (y + 1) * pitchOf w = y * pitchOf w + pitchOf w := by
    rw [Int.add_mul, Int.one_mul]
  have hs : stagingOf w h = h * pitchOf w := by
    unfold stagingOf
    exact Int.mul_comm _ _
  omega

/-- The tight image never exceeds the staging image. -/
theorem tight_le_staging (w h : Int) (_hw : 1 ≤ w) (hh : 0 ≤ h) :
    4 * w * h ≤ stagingOf w h := by
  have hp : 4 * w ≤ pitchOf w := by unfold pitchOf; omega
  have hm : 4 * w * h ≤ pitchOf w * h := by
    first
      | exact Int.mul_le_mul_of_nonneg_right hp hh
      | exact Int.mul_le_mul hp (Int.le_refl _) hh (by omega)
  exact hm

/-- A valid layout keeps the tight total inside 2^28 too. -/
theorem layout_tight_bounded (w h : Int) (hv : layoutCode w h = 0) :
    4 * w * h ≤ 268435456 := by
  have hk := (layout_ok_iff w h).mp hv
  have ht := tight_le_staging w h (by omega) (by omega)
  omega

def layoutStride (w h : Int) : Int := if layoutCode w h = 0 then 4 * w else 0
def layoutPitch (w h : Int) : Int := if layoutCode w h = 0 then pitchOf w else 0
def layoutTight (w h : Int) : Int := if layoutCode w h = 0 then 4 * w * h else 0
def layoutStaging (w h : Int) : Int := if layoutCode w h = 0 then stagingOf w h else 0

/-- An invalid layout yields no sizes at all. -/
theorem invalid_yields_no_sizes (w h : Int) (hne : layoutCode w h ≠ 0) :
    layoutStride w h = 0 ∧ layoutPitch w h = 0 ∧ layoutTight w h = 0 ∧ layoutStaging w h = 0 := by
  simp [layoutStride, layoutPitch, layoutTight, layoutStaging, hne]

/-! ## List capacity: inclusive budgets, zero permits only the empty list -/

def fitsCode (n cap : Int) : Nat := if 0 ≤ n ∧ 0 ≤ cap ∧ n ≤ cap then 1 else 0

theorem fits_iff (n cap : Int) : fitsCode n cap = 1 ↔ (0 ≤ n ∧ 0 ≤ cap ∧ n ≤ cap) := by
  unfold fitsCode
  split <;> omega

theorem fits_zero_budget (n : Int) : fitsCode n 0 = 1 ↔ n = 0 := by
  unfold fitsCode
  split <;> omega

theorem fits_exact (n : Int) (hn : 0 ≤ n) : fitsCode n n = 1 := by
  unfold fitsCode
  split <;> omega

theorem fits_one_over (cap : Int) (_hc : 0 ≤ cap) : fitsCode (cap + 1) cap = 0 := by
  unfold fitsCode
  split <;> omega

/-- A pair of lists fits iff each length is within its own budget. -/
def pairFitsCode (nf cf nl cl : Int) : Nat :=
  if fitsCode nf cf = 1 ∧ fitsCode nl cl = 1 then 1 else 0

theorem pair_fits_iff (nf cf nl cl : Int) :
    pairFitsCode nf cf nl cl = 1 ↔ (fitsCode nf cf = 1 ∧ fitsCode nl cl = 1) := by
  unfold pairFitsCode
  split <;> omega

/-- Tagged concatenation: indices below `nf` are fills (tag 0) then labels (tag 1). -/
def tagOf (nf k : Nat) : Nat := if k < nf then 0 else 1
def idxOf (nf k : Nat) : Nat := if k < nf then k else k - nf

theorem fills_first (nf k : Nat) (h : k < nf) : tagOf nf k = 0 ∧ idxOf nf k = k := by
  simp [tagOf, idxOf, h]

theorem labels_after (nf k : Nat) (h : nf ≤ k) : tagOf nf k = 1 ∧ idxOf nf k = k - nf := by
  have h' : ¬ k < nf := by omega
  simp [tagOf, idxOf, h']

/-- Distinct positions never share a (tag, index) pair. -/
theorem tagged_injective (nf a b : Nat) (ht : tagOf nf a = tagOf nf b)
    (hi : idxOf nf a = idxOf nf b) : a = b := by
  by_cases ha : a < nf <;> by_cases hb : b < nf
  · have h1 := fills_first nf a ha
    have h2 := fills_first nf b hb
    omega
  · have h1 := fills_first nf a ha
    have h2 := labels_after nf b (by omega)
    omega
  · have h1 := labels_after nf a (by omega)
    have h2 := fills_first nf b hb
    omega
  · have h1 := labels_after nf a (by omega)
    have h2 := labels_after nf b (by omega)
    omega

/-- Stable order: a later position has a larger tag, or the same tag and a larger index. -/
theorem tagged_ordered (nf a b : Nat) (hab : a < b) :
    tagOf nf a < tagOf nf b ∨ (tagOf nf a = tagOf nf b ∧ idxOf nf a < idxOf nf b) := by
  by_cases ha : a < nf <;> by_cases hb : b < nf
  · have h1 := fills_first nf a ha
    have h2 := fills_first nf b hb
    omega
  · have h1 := fills_first nf a ha
    have h2 := labels_after nf b (by omega)
    omega
  · omega
  · have h1 := labels_after nf a (by omega)
    have h2 := labels_after nf b (by omega)
    omega

/-- No gaps: every fill index appears at its own position. -/
theorem fill_present (nf nl i : Nat) (h : i < nf) :
    ∃ k, k < nf + nl ∧ tagOf nf k = 0 ∧ idxOf nf k = i := by
  have h1 := fills_first nf i h
  exact ⟨i, by omega, h1.1, h1.2⟩

/-- No gaps: every label index appears right after the fills. -/
theorem label_present (nf nl j : Nat) (h : j < nl) :
    ∃ k, k < nf + nl ∧ tagOf nf k = 1 ∧ idxOf nf k = j := by
  have h1 := labels_after nf (nf + j) (by omega)
  refine ⟨nf + j, by omega, h1.1, ?_⟩
  have h2 := h1.2
  omega

/-! ## Generation: nonzero, at least the published high-water mark -/

def genCode (pub req : Nat) : Nat := if req = 0 then 1 else if req < pub then 2 else 0

/-- The published mark after the call: the request when accepted, else unchanged. -/
def genNext (pub req : Nat) : Nat := if genCode pub req = 0 then req else pub

theorem gen_accept_iff (pub req : Nat) : genCode pub req = 0 ↔ (1 ≤ req ∧ pub ≤ req) := by
  unfold genCode
  split <;> (try split) <;> omega

/-- Zero is rejected before the comparison, even when it is also below the mark. -/
theorem gen_zero_beats_stale (pub : Nat) : genCode pub 0 = 1 := by
  unfold genCode
  simp

theorem gen_stale_iff (pub req : Nat) : genCode pub req = 2 ↔ (1 ≤ req ∧ req < pub) := by
  unfold genCode
  split <;> (try split) <;> omega

/-- Equal generation permits repaint, resize and changed overlays. -/
theorem gen_equal_accepted (g : Nat) (hg : 1 ≤ g) : genCode g g = 0 := by
  have := (gen_accept_iff g g).mpr (by omega)
  exact this

theorem gen_next_ge (pub req : Nat) : pub ≤ genNext pub req := by
  have h := gen_accept_iff pub req
  unfold genNext
  split <;> omega

theorem gen_next_rejected (pub req : Nat) (hne : genCode pub req ≠ 0) : genNext pub req = pub := by
  unfold genNext
  simp [hne]

theorem gen_next_accepted (pub req : Nat) (hok : genCode pub req = 0) : genNext pub req = req := by
  unfold genNext
  simp [hok]

/-- Repeated acceptance cannot regress the mark. -/
theorem gen_no_regress (p r1 r2 : Nat) (h1 : genCode p r1 = 0)
    (h2 : genCode (genNext p r1) r2 = 0) : p ≤ r2 := by
  have e : genNext p r1 = r1 := gen_next_accepted p r1 h1
  rw [e] at h2
  have a1 := (gen_accept_iff p r1).mp h1
  have a2 := (gen_accept_iff r1 r2).mp h2
  omega

theorem gen_max_u64 : genCode 18446744073709551615 18446744073709551615 = 0 := by
  first
    | decide
    | simp [genCode]

/-! ## Clip coverage on dyadic fixtures

  A target axis has logical length L and N = L * s pixels (s = 1 or 2). A clip edge is a quarter
  point a / 4. The center of pixel i is at (i + 1/2) / s points from the origin, so
  a / 4 <= center  iff  a * s <= 4 i + 2  (multiply by 4 s > 0), and
  center < a / 4   iff  4 i + 2 < a * s.
  With m = a * s the production edge pixel is clamp(ceil((e / L) * N - 1/2), 0, N) =
  clamp(ceil((m - 2) / 4), 0, N) = clamp((m + 1) / 4, 0, N) because e / L * N = e * s.
-/

def edgeOf (m n : Int) : Int := max 0 (min n ((m + 1) / 4))

/-- Half-open coverage by centers: pixel i is included iff its center lies in [e0, e1). -/
def centerIn (m0 m1 i : Int) : Prop := m0 ≤ 4 * i + 2 ∧ 4 * i + 2 < m1

/-- The production edge formula selects exactly the pixels whose centers are covered. -/
theorem cover_iff (m0 m1 n i : Int) (h0 : 0 ≤ i) (h1 : i < n) :
    centerIn m0 m1 i ↔ (edgeOf m0 n ≤ i ∧ i < edgeOf m1 n) := by
  unfold centerIn edgeOf
  omega

/-- An empty or inverted interval covers no pixel. -/
theorem cover_empty (m0 m1 i : Int) (h : m1 ≤ m0) : ¬ centerIn m0 m1 i := by
  unfold centerIn
  omega

/-- A clip entirely beyond the last center covers nothing of the target. -/
theorem cover_off_right (m0 m1 n i : Int) (h : 4 * n - 2 < m0) (hi : i < n) :
    ¬ centerIn m0 m1 i := by
  unfold centerIn
  omega

/-- A clip that ends before the first center covers nothing of the target. -/
theorem cover_off_left (m0 m1 i : Int) (h : m1 ≤ 2) (hi : 0 ≤ i) : ¬ centerIn m0 m1 i := by
  unfold centerIn
  omega

/-- Covered pixels form one interval: between two covered pixels every pixel is covered. -/
theorem cover_convex (m0 m1 i j k : Int) (hij : i ≤ j) (hjk : j ≤ k)
    (hi : centerIn m0 m1 i) (hk : centerIn m0 m1 k) : centerIn m0 m1 j := by
  unfold centerIn at *
  omega

/-- Executable coverage used by the driver: indices of covered pixels of an N pixel axis. -/
def covered (m0 m1 : Int) (i : Nat) : Bool :=
  decide (m0 ≤ 4 * (i : Int) + 2 ∧ 4 * (i : Int) + 2 < m1)

def coverIdx (m0 m1 : Int) (n : Nat) : List Nat :=
  (List.range n).filter (fun i => covered m0 m1 i)

/-! ## First failing guard -/

/-- The code of the first nonzero entry, zero when every guard passes. -/
def firstFailure : List Nat → Nat
  | [] => 0
  | c :: rest => if c = 0 then firstFailure rest else c

theorem ff_nil : firstFailure [] = 0 := rfl

theorem ff_cons_zero (rest : List Nat) : firstFailure (0 :: rest) = firstFailure rest := by
  simp [firstFailure]

theorem ff_cons_nonzero (c : Nat) (rest : List Nat) (h : c ≠ 0) :
    firstFailure (c :: rest) = c := by
  simp [firstFailure, h]

/-- Zero exactly when every guard passes. -/
theorem ff_zero_iff (l : List Nat) : firstFailure l = 0 ↔ ∀ c ∈ l, c = 0 := by
  induction l with
  | nil => simp [firstFailure]
  | cons c rest ih =>
    by_cases hc : c = 0
    · subst hc
      rw [ff_cons_zero, ih]
      constructor
      · intro h x hx
        cases List.mem_cons.mp hx with
        | inl e => exact e
        | inr e => exact h x e
      · intro h x hx
        exact h x (List.mem_cons.mpr (Or.inr hx))
    · rw [ff_cons_nonzero c rest hc]
      constructor
      · intro h
        exact absurd h hc
      · intro h
        exact absurd (h c (List.mem_cons.mpr (Or.inl rfl))) hc

/-- With only passing guards before it, the first failing guard decides. -/
theorem ff_prefix (pre rest : List Nat) (c : Nat) (hpre : ∀ x ∈ pre, x = 0) (hc : c ≠ 0) :
    firstFailure (pre ++ c :: rest) = c := by
  induction pre with
  | nil => exact ff_cons_nonzero c rest hc
  | cons x pre ih =>
    have hx : x = 0 := hpre x (List.mem_cons.mpr (Or.inl rfl))
    subst hx
    rw [List.cons_append, ff_cons_zero]
    exact ih (fun y hy => hpre y (List.mem_cons.mpr (Or.inr hy)))

/-- Guards after a failure never change the result. -/
theorem ff_ignores_suffix (a b : List Nat) (h : firstFailure a ≠ 0) :
    firstFailure (a ++ b) = firstFailure a := by
  induction a with
  | nil => exact absurd rfl h
  | cons c rest ih =>
    by_cases hc : c = 0
    · subst hc
      rw [List.cons_append, ff_cons_zero, ff_cons_zero]
      rw [ff_cons_zero] at h
      exact ih h
    · rw [List.cons_append, ff_cons_nonzero c _ hc, ff_cons_nonzero c rest hc]

/-- Guards before an all-passing prefix are skipped. -/
theorem ff_skip_clear (a b : List Nat) (ha : ∀ x ∈ a, x = 0) :
    firstFailure (a ++ b) = firstFailure b := by
  induction a with
  | nil => rfl
  | cons c rest ih =>
    have hc : c = 0 := ha c (List.mem_cons.mpr (Or.inl rfl))
    subst hc
    rw [List.cons_append, ff_cons_zero]
    exact ih (fun y hy => ha y (List.mem_cons.mpr (Or.inr hy)))

/-- A reported failure is one of the guard codes. -/
theorem ff_mem (l : List Nat) (h : firstFailure l ≠ 0) : firstFailure l ∈ l := by
  induction l with
  | nil => exact absurd rfl h
  | cons c rest ih =>
    by_cases hc : c = 0
    · subst hc
      rw [ff_cons_zero] at h ⊢
      exact List.mem_cons.mpr (Or.inr (ih h))
    · rw [ff_cons_nonzero c rest hc]
      exact List.mem_cons.mpr (Or.inl rfl)

/-- Guard order of Facts in decide.odin. Bit i of `m` is the boolean guard i; `native` and
    `labels` are the codes carried by their own ordered procedures:
    0 painter_nil 1, 1 painter_zero 2, 2 mode_conflict 2, 3 scene_nil 1, 4 scene_not_ready 2,
    5 gen_zero 1, 6 gen_stale 4, 7 geometry_bad 1, 8 clear_bad 1, 9 capture_dim_bad 1,
    10 capture_layout_over 5, 11 metrics_bad 1, native, 12 scale_bad 1, 13 labels_over 5,
    14 project_closed 2, 15 project_short 5, 16 label_scale 1, labels. -/
def g (m i c : Nat) : Nat := if (m / 2 ^ i) % 2 = 1 then c else 0

def factList (m native labels : Nat) : List Nat :=
  [g m 0 1, g m 1 2, g m 2 2, g m 3 1, g m 4 2, g m 5 1, g m 6 4, g m 7 1, g m 8 1, g m 9 1,
   g m 10 5, g m 11 1, native, g m 12 1, g m 13 5, g m 14 2, g m 15 5, g m 16 1, labels]

theorem admission_all_clear : firstFailure (factList 0 0 0) = 0 := by
  first
    | decide
    | rfl
    | simp [factList, g, firstFailure]

/-- A passing run reports no native or label failure. -/
theorem admission_clear_implies_codes (m n l : Nat) (h : firstFailure (factList m n l) = 0) :
    n = 0 ∧ l = 0 := by
  have hz := (ff_zero_iff (factList m n l)).mp h
  exact ⟨hz n (by simp [factList]), hz l (by simp [factList])⟩

end Gekko.ScenePaint
