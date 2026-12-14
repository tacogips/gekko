/-
  Color range projection behind text/styled.odin.

  `ss` models the safe caret stops of a shaped line as strictly increasing UTF-8 byte
  offsets that contain 0 and the byte length `L`. A color run is a half-open interval
  `[lo, hi)` carrying a color. `ceilStop` is the first stop at or after an offset: the
  "project up" rule that gives a grapheme the color at its first byte. The theorems say
  that projecting every endpoint upward and dropping the intervals that become empty
  never changes which run (or the default) owns a stop, that order and disjointness
  survive, and that nothing is painted at the end offset.

  Signed validation (negative, reversed, out-of-bounds and interior-byte offsets) happens
  before this model; `Index.lean` covers scalar conversions. Nothing here certifies
  Core Text glyph indices, raster coverage or Metal output.

  Only `omega`, `simp`, `rfl`, `decide` and plain induction are used. No sorry, no axioms
  beyond the core ones.
-/
namespace Gekko.Text.Styled

/-- Strictly increasing. -/
def Sorted : List Nat → Prop
  | [] => True
  | s :: ss => (∀ t, t ∈ ss → s < t) ∧ Sorted ss

/-- Valid stops for a line of byte length `L`. -/
structure Stops (ss : List Nat) (L : Nat) : Prop where
  sorted : Sorted ss
  bound : ∀ s, s ∈ ss → s ≤ L
  last : L ∈ ss
  zero : 0 ∈ ss

/-- First stop at or after `x` (just `x` when none qualifies). -/
def ceilStop : List Nat → Nat → Nat
  | [], x => x
  | s :: ss, x => if x ≤ s then s else ceilStop ss x

theorem ceil_cons_le (s : Nat) (ss : List Nat) (x : Nat) (h : x ≤ s) :
    ceilStop (s :: ss) x = s := by
  simp [ceilStop, h]

theorem ceil_cons_gt (s : Nat) (ss : List Nat) (x : Nat) (h : ¬ x ≤ s) :
    ceilStop (s :: ss) x = ceilStop ss x := by
  simp [ceilStop, h]

/-! ### Stop arithmetic -/

/-- Never moves down. -/
theorem ceil_ge : ∀ (ss : List Nat) (x : Nat), x ≤ ceilStop ss x := by
  intro ss
  induction ss with
  | nil =>
    intro x
    simp [ceilStop]
  | cons s ss ih =>
    intro x
    by_cases h : x ≤ s
    · rw [ceil_cons_le s ss x h]
      exact h
    · rw [ceil_cons_gt s ss x h]
      exact ih x

theorem ceil_mem_aux : ∀ (ss : List Nat) (x L : Nat),
    (∀ s, s ∈ ss → s ≤ L) → L ∈ ss → x ≤ L → ceilStop ss x ∈ ss := by
  intro ss
  induction ss with
  | nil =>
    intro x L _ hL _
    simp at hL
  | cons s ss ih =>
    intro x L hb hL hx
    by_cases h : x ≤ s
    · rw [ceil_cons_le s ss x h]
      simp
    · rw [ceil_cons_gt s ss x h]
      have hLs : L ∈ ss := by
        rcases List.mem_cons.mp hL with e | m
        · exfalso
          omega
        · exact m
      have hb' : ∀ t, t ∈ ss → t ≤ L := fun t ht => hb t (by simp [ht])
      have := ih x L hb' hLs hx
      simp [this]

/-- The result is a stop. -/
theorem ceil_mem (ss : List Nat) (L x : Nat) (hv : Stops ss L) (hx : x ≤ L) :
    ceilStop ss x ∈ ss :=
  ceil_mem_aux ss x L hv.bound hv.last hx

/-- It is the least stop at or after `x`. -/
theorem ceil_least : ∀ (ss : List Nat) (x s : Nat),
    Sorted ss → s ∈ ss → x ≤ s → ceilStop ss x ≤ s := by
  intro ss
  induction ss with
  | nil =>
    intro x s _ hs _
    simp at hs
  | cons t ss ih =>
    intro x s hsorted hs hx
    obtain ⟨h1, h2⟩ := hsorted
    by_cases h : x ≤ t
    · rw [ceil_cons_le t ss x h]
      rcases List.mem_cons.mp hs with e | m
      · omega
      · have := h1 s m
        omega
    · rw [ceil_cons_gt t ss x h]
      have hs' : s ∈ ss := by
        rcases List.mem_cons.mp hs with e | m
        · exfalso
          omega
        · exact m
      exact ih x s h2 hs' hx

/-- Stays inside the line. -/
theorem ceil_le_length (ss : List Nat) (L x : Nat) (hv : Stops ss L) (hx : x ≤ L) :
    ceilStop ss x ≤ L :=
  hv.bound _ (ceil_mem ss L x hv hx)

/-- Monotone. -/
theorem ceil_mono (ss : List Nat) (L a b : Nat) (hv : Stops ss L) (hab : a ≤ b) (hb : b ≤ L) :
    ceilStop ss a ≤ ceilStop ss b := by
  have hm := ceil_mem ss L b hv hb
  have hg := ceil_ge ss b
  exact ceil_least ss a (ceilStop ss b) hv.sorted hm (by omega)

/-- Stops are fixed. -/
theorem ceil_fix (ss : List Nat) (L s : Nat) (hv : Stops ss L) (hs : s ∈ ss) :
    ceilStop ss s = s := by
  have h1 := ceil_least ss s s hv.sorted hs (Nat.le_refl s)
  have h2 := ceil_ge ss s
  omega

/-- Idempotent. -/
theorem ceil_idem (ss : List Nat) (L x : Nat) (hv : Stops ss L) (hx : x ≤ L) :
    ceilStop ss (ceilStop ss x) = ceilStop ss x :=
  ceil_fix ss L _ hv (ceil_mem ss L x hv hx)

/-- The key lemma: a stop is in the projected interval exactly when it is in the
original one. -/
theorem ceil_key (ss : List Nat) (L a b s : Nat) (hv : Stops ss L) (hs : s ∈ ss)
    (_hab : a ≤ b) (_hb : b ≤ L) :
    (ceilStop ss a ≤ s ∧ s < ceilStop ss b) ↔ (a ≤ s ∧ s < b) := by
  have ga := ceil_ge ss a
  have gb := ceil_ge ss b
  constructor
  · intro h
    obtain ⟨h1, h2⟩ := h
    constructor
    · omega
    · by_cases hc : s < b
      · exact hc
      · exfalso
        have := ceil_least ss b s hv.sorted hs (by omega)
        omega
  · intro h
    obtain ⟨h1, h2⟩ := h
    constructor
    · exact ceil_least ss a s hv.sorted hs h1
    · omega

/-! ### Lists of runs -/

structure Run (α : Type) where
  lo : Nat
  hi : Nat
  color : α

/-- Color at stop `s`: the first matching run, else the default `d`. -/
def lookup {α : Type} (d : α) : List (Run α) → Nat → α
  | [], _ => d
  | r :: rs, s => if r.lo ≤ s ∧ s < r.hi then r.color else lookup d rs s

/-- Every run is ordered and inside the line. -/
def Within {α : Type} (L : Nat) : List (Run α) → Prop
  | [] => True
  | r :: rs => r.lo ≤ r.hi ∧ r.hi ≤ L ∧ Within L rs

/-- Sorted and disjoint: each run ends no later than any later run starts. -/
def Disj {α : Type} : List (Run α) → Prop
  | [] => True
  | r :: rs => (∀ r', r' ∈ rs → r.hi ≤ r'.lo) ∧ Disj rs

/-- Projects endpoints up to stops and drops the intervals that become empty. -/
def project {α : Type} (ss : List Nat) : List (Run α) → List (Run α)
  | [] => []
  | r :: rs =>
    if ceilStop ss r.lo < ceilStop ss r.hi then
      ⟨ceilStop ss r.lo, ceilStop ss r.hi, r.color⟩ :: project ss rs
    else project ss rs

theorem project_keep {α : Type} (ss : List Nat) (r : Run α) (rs : List (Run α))
    (h : ceilStop ss r.lo < ceilStop ss r.hi) :
    project ss (r :: rs) = ⟨ceilStop ss r.lo, ceilStop ss r.hi, r.color⟩ :: project ss rs := by
  simp [project, h]

theorem project_drop {α : Type} (ss : List Nat) (r : Run α) (rs : List (Run α))
    (h : ¬ ceilStop ss r.lo < ceilStop ss r.hi) :
    project ss (r :: rs) = project ss rs := by
  simp [project, h]

/-- Projection never changes the color of any stop, with or without gaps. -/
theorem project_lookup {α : Type} (ss : List Nat) (L : Nat) (d : α) (hv : Stops ss L)
    (s : Nat) (hs : s ∈ ss) :
    ∀ rs : List (Run α), Within L rs → lookup d (project ss rs) s = lookup d rs s := by
  intro rs
  induction rs with
  | nil =>
    intro _
    simp [project, lookup]
  | cons r rs ih =>
    intro hw
    obtain ⟨h1, h2, h3⟩ := hw
    have key := ceil_key ss L r.lo r.hi s hv hs h1 h2
    by_cases hne : ceilStop ss r.lo < ceilStop ss r.hi
    · rw [project_keep ss r rs hne]
      simp only [lookup]
      by_cases hm : r.lo ≤ s ∧ s < r.hi
      · have hm' : ceilStop ss r.lo ≤ s ∧ s < ceilStop ss r.hi := key.mpr hm
        rw [ite_eq_left hm', ite_eq_left hm]
      · have hm' : ¬ (ceilStop ss r.lo ≤ s ∧ s < ceilStop ss r.hi) := fun h => hm (key.mp h)
        rw [ite_eq_right hm', ite_eq_right hm]
        exact ih h3
    · rw [project_drop ss r rs hne]
      simp only [lookup]
      have hm : ¬ (r.lo ≤ s ∧ s < r.hi) := by
        intro h
        have h' := key.mpr h
        obtain ⟨a, b⟩ := h'
        exact hne (by omega)
      rw [ite_eq_right hm]
      exact ih h3

theorem within_mem {α : Type} (L : Nat) :
    ∀ (rs : List (Run α)) (q : Run α), Within L rs → q ∈ rs → q.lo ≤ q.hi ∧ q.hi ≤ L := by
  intro rs
  induction rs with
  | nil =>
    intro q _ hq
    simp at hq
  | cons r rs ih =>
    intro q hw hq
    obtain ⟨h1, h2, h3⟩ := hw
    rcases List.mem_cons.mp hq with e | m
    · rw [e]
      exact ⟨h1, h2⟩
    · exact ih q h3 m

/-- Every projected run comes from an original run with projected endpoints. -/
theorem mem_project {α : Type} (ss : List Nat) :
    ∀ (rs : List (Run α)) (r' : Run α), r' ∈ project ss rs →
      ∃ q, q ∈ rs ∧ r'.lo = ceilStop ss q.lo ∧ r'.hi = ceilStop ss q.hi := by
  intro rs
  induction rs with
  | nil =>
    intro r' h
    simp [project] at h
  | cons r rs ih =>
    intro r' h
    by_cases hne : ceilStop ss r.lo < ceilStop ss r.hi
    · rw [project_keep ss r rs hne] at h
      rcases List.mem_cons.mp h with e | m
      · exact ⟨r, by simp, by simp [e], by simp [e]⟩
      · obtain ⟨q, hq, e1, e2⟩ := ih r' m
        exact ⟨q, by simp [hq], e1, e2⟩
    · rw [project_drop ss r rs hne] at h
      obtain ⟨q, hq, e1, e2⟩ := ih r' h
      exact ⟨q, by simp [hq], e1, e2⟩

/-- Projection preserves ordering inside the line. -/
theorem project_within {α : Type} (ss : List Nat) (L : Nat) (hv : Stops ss L) :
    ∀ rs : List (Run α), Within L rs → Within L (project ss rs) := by
  intro rs
  induction rs with
  | nil =>
    intro _
    simp [project, Within]
  | cons r rs ih =>
    intro hw
    obtain ⟨h1, h2, h3⟩ := hw
    by_cases hne : ceilStop ss r.lo < ceilStop ss r.hi
    · rw [project_keep ss r rs hne]
      have hle := ceil_le_length ss L r.hi hv h2
      simp only [Within]
      exact ⟨by omega, hle, ih h3⟩
    · rw [project_drop ss r rs hne]
      exact ih h3

/-- Projection preserves sorted disjointness. -/
theorem project_disj {α : Type} (ss : List Nat) (L : Nat) (hv : Stops ss L) :
    ∀ rs : List (Run α), Disj rs → Within L rs → Disj (project ss rs) := by
  intro rs
  induction rs with
  | nil =>
    intro _ _
    simp [project, Disj]
  | cons r rs ih =>
    intro hd hw
    obtain ⟨hd1, hd2⟩ := hd
    obtain ⟨h1, h2, h3⟩ := hw
    by_cases hne : ceilStop ss r.lo < ceilStop ss r.hi
    · rw [project_keep ss r rs hne]
      simp only [Disj]
      refine ⟨fun r' hr' => ?_, ih hd2 h3⟩
      obtain ⟨q, hq, e1, _⟩ := mem_project ss rs r' hr'
      rw [e1]
      have hqw := within_mem L rs q h3 hq
      exact ceil_mono ss L r.hi q.lo hv (hd1 q hq) (by omega)
    · rw [project_drop ss r rs hne]
      exact ih hd2 h3

/-- With disjoint runs, a matching run owns the stop. -/
theorem lookup_of_match {α : Type} (d : α) (s : Nat) :
    ∀ (rs : List (Run α)) (r : Run α), Disj rs → r ∈ rs → r.lo ≤ s → s < r.hi →
      lookup d rs s = r.color := by
  intro rs
  induction rs with
  | nil =>
    intro r _ hr _ _
    simp at hr
  | cons r0 rs ih =>
    intro r hd hr h1 h2
    obtain ⟨hd1, hd2⟩ := hd
    simp only [lookup]
    by_cases hm : r0.lo ≤ s ∧ s < r0.hi
    · rw [ite_eq_left hm]
      rcases List.mem_cons.mp hr with e | m
      · rw [e]
      · exfalso
        have := hd1 r m
        obtain ⟨_, hm2⟩ := hm
        omega
    · rw [ite_eq_right hm]
      rcases List.mem_cons.mp hr with e | m
      · exfalso
        rw [e] at h1 h2
        exact hm ⟨h1, h2⟩
      · exact ih r hd2 m h1 h2

/-- Nothing is painted at the end offset: the default owns it. -/
theorem lookup_end {α : Type} (L : Nat) (d : α) :
    ∀ rs : List (Run α), Within L rs → lookup d rs L = d := by
  intro rs
  induction rs with
  | nil =>
    intro _
    simp [lookup]
  | cons r rs ih =>
    intro hw
    obtain ⟨h1, h2, h3⟩ := hw
    simp only [lookup]
    have hm : ¬ (r.lo ≤ L ∧ L < r.hi) := by omega
    rw [ite_eq_right hm]
    exact ih h3

/-- The projected list owns each stop uniquely, whatever run matched originally. -/
theorem projected_owner {α : Type} (ss : List Nat) (L : Nat) (d : α) (hv : Stops ss L)
    (rs : List (Run α)) (hd : Disj rs) (hw : Within L rs) (s : Nat) (hs : s ∈ ss)
    (r : Run α) (hr : r ∈ rs) (h1 : r.lo ≤ s) (h2 : s < r.hi) :
    lookup d (project ss rs) s = r.color := by
  rw [project_lookup ss L d hv s hs rs hw]
  exact lookup_of_match d s rs r hd hr h1 h2

/-! ### Concrete cases -/

-- Decomposed "e" plus U+0301 has stops [0, 3]. A mark-only range [1, 3) projects to
-- the empty interval [3, 3) and disappears; [0, 1) covers the base and the mark.
example : ceilStop [0, 3] 1 = 3 := by first | rfl | decide
example : ceilStop [0, 3] 3 = 3 := by first | rfl | decide
example : ceilStop [0, 3] 0 = 0 := by first | rfl | decide
-- "a😀b" has stops [0, 1, 5, 6]; a boundary at byte 3 inside the emoji rounds up to 5.
example : ceilStop [0, 1, 5, 6] 3 = 5 := by first | rfl | decide
example : ceilStop [0, 1, 5, 6] 6 = 6 := by first | rfl | decide

end Gekko.Text.Styled
