import text.Styled
/-
  Pure models behind text/emphasis.odin. Nothing here certifies Core Text glyph indices,
  IEEE rounding, the binary-search code, allocator behavior or Metal output; Vectors.lean
  evaluates these definitions independently and check.py compares them with the actual Odin
  decisions.

  1. Effective style projection: instantiating the generic `Gekko.Text.Styled` laws for a
     complete style value (`project_style`, `lookup_style_end`).
  2. Span grouping: the grouping accumulator emits maximal blocks that expand back to the
     input style sequence (`expand_blocks`).
  3. Checked bounds: acceptance of the padded pixel box implies bounded dimensions, stride
     and byte product (`limit_ok`); an edge outside the guard rejects (`limit_reject_*`).

  Only `omega`, `simp`, `rfl`, `decide` and plain induction are used. No sorry, no axioms.
-/
namespace Gekko.Text.Emphasis

open Gekko.Text.Styled

/-! ### Styles -/

/-- A style is a color id and the flag bits (1 oblique, 2 bold). Color id 0 is fully
transparent; id 3 has half opacity; ids 1 and 2 are opaque. -/
structure Sty where
  c : Nat
  f : Nat
  deriving DecidableEq, Repr

def alphaOf (c : Nat) : Nat := if c = 0 then 0 else if c = 3 then 1 else 2

def visible (s : Sty) : Bool := decide (0 < alphaOf s.c)

/-- Defined flag bits only (mask 3). -/
def flagsValid (f : Nat) : Bool := decide (f < 4)

/-- Strikes drawn for one visible span: one, or two with bold. -/
def strikes (s : Sty) : Nat := if visible s then (if s.f / 2 % 2 = 1 then 2 else 1) else 0

/-- Effective style at a safe stop: gaps take the default, projected runs their own style. -/
def effective (ss : List Nat) (d : Sty) (rs : List (Run Sty)) (s : Nat) : Sty :=
  lookup d (project ss rs) s

/-- Projection never changes the style (color AND flags) of any safe stop. -/
theorem project_style (ss : List Nat) (L : Nat) (d : Sty) (hv : Stops ss L)
    (s : Nat) (hs : s ∈ ss) (rs : List (Run Sty)) (hw : Within L rs) :
    effective ss d rs s = lookup d rs s :=
  project_lookup ss L d hv s hs rs hw

/-- Nothing is styled at the end offset. -/
theorem lookup_style_end (L : Nat) (d : Sty) (rs : List (Run Sty)) (hw : Within L rs) :
    lookup d rs L = d :=
  lookup_end L d rs hw

/-- A matched run owns its stops uniquely, flags included. -/
theorem owner_style (ss : List Nat) (L : Nat) (d : Sty) (hv : Stops ss L)
    (rs : List (Run Sty)) (hd : Disj rs) (hw : Within L rs) (s : Nat) (hs : s ∈ ss)
    (r : Run Sty) (hr : r ∈ rs) (h1 : r.lo ≤ s) (h2 : s < r.hi) :
    effective ss d rs s = r.color :=
  projected_owner ss L d hv rs hd hw s hs r hr h1 h2

/-- Partition of [0, L) into default gaps and runs, in order, after projection. -/
def segs (d : Sty) (L : Nat) : Nat → List (Run Sty) → List Sty
  | pos, [] => if pos < L then [d] else []
  | pos, r :: rs => (if pos < r.lo then [d] else []) ++ [r.color] ++ segs d L r.hi rs

/-- Union of the flags of visible segments; transparent segments contribute nothing. -/
def visFlags : List Sty → Nat
  | [] => 0
  | s :: r => (if visible s then s.f else 0) ||| visFlags r

theorem visFlags_transparent (s : Sty) (r : List Sty) (h : visible s = false) :
    visFlags (s :: r) = visFlags r := by
  simp [visFlags, h]

theorem visFlags_nil : visFlags [] = 0 := rfl

/-! ### Grouping -/

/-- Maximal equal-style blocks `(start, end, style)` of one native run, accumulator form. -/
def goBlocks {α : Type} [DecidableEq α] : Nat → Nat → α → List α → List (Nat × Nat × α)
  | start, cur, key, [] => [(start, cur, key)]
  | start, cur, key, x :: xs =>
    if x = key then goBlocks start (cur + 1) key xs
    else (start, cur, key) :: goBlocks cur (cur + 1) x xs

def blocks {α : Type} [DecidableEq α] : List α → List (Nat × Nat × α)
  | [] => []
  | x :: xs => goBlocks 0 1 x xs

/-- Expands blocks back to the style sequence. -/
def expand {α : Type} : List (Nat × Nat × α) → List α
  | [] => []
  | (s, e, k) :: r => List.replicate (e - s) k ++ expand r

theorem expand_goBlocks {α : Type} [DecidableEq α] :
    ∀ (xs : List α) (s c : Nat) (k : α), s ≤ c →
      expand (goBlocks s c k xs) = List.replicate (c - s) k ++ xs := by
  intro xs
  induction xs with
  | nil =>
    intro s c k _
    simp [goBlocks, expand]
  | cons x xs ih =>
    intro s c k hsc
    by_cases h : x = k
    · subst h
      have step : goBlocks s c x (x :: xs) = goBlocks s (c + 1) x xs := by
        simp [goBlocks]
      rw [step, ih s (c + 1) x (by omega)]
      have e : c + 1 - s = (c - s) + 1 := by omega
      rw [e, List.replicate_succ']
      simp
    · have step : goBlocks s c k (x :: xs) = (s, c, k) :: goBlocks c (c + 1) x xs := by
        simp [goBlocks, h]
      rw [step]
      simp [expand, ih c (c + 1) x (by omega)]

/-- Grouping neither adds nor loses glyphs and never reorders them. -/
theorem expand_blocks {α : Type} [DecidableEq α] (xs : List α) : expand (blocks xs) = xs := by
  cases xs with
  | nil => rfl
  | cons x xs =>
    simp only [blocks]
    rw [expand_goBlocks xs 0 1 x (by omega)]
    simp

/-- Number of emitted strikes of a block list (visible blocks only). -/
def strikeSum : List (Nat × Nat × Sty) → Nat
  | [] => 0
  | (_, _, k) :: r => strikes k + strikeSum r

/-! ### Checked bounds -/

/-- Outcome of the padded edge checks: 0 accepted, 2 too large. Edges are device pixels. -/
def limitCode (a b c d : Int) : Nat :=
  if a.natAbs < 10000000 ∧ b.natAbs < 10000000 ∧ c.natAbs < 10000000 ∧ d.natAbs < 10000000 then
    (if 1 ≤ b - a ∧ b - a ≤ 16384 ∧ 1 ≤ d - c ∧ d - c ≤ 16384 ∧
        (d - c).toNat ≤ 268435456 / (4 * (b - a).toNat) then 0 else 2)
  else 2

theorem limit_ok (a b c d : Int) (h : limitCode a b c d = 0) :
    1 ≤ b - a ∧ b - a ≤ 16384 ∧ 1 ≤ d - c ∧ d - c ≤ 16384 ∧
    (4 * (b - a).toNat) * (d - c).toNat ≤ 268435456 := by
  unfold limitCode at h
  by_cases h1 : a.natAbs < 10000000 ∧ b.natAbs < 10000000 ∧ c.natAbs < 10000000 ∧ d.natAbs < 10000000
  · rw [ite_eq_left h1] at h
    by_cases h2 : 1 ≤ b - a ∧ b - a ≤ 16384 ∧ 1 ≤ d - c ∧ d - c ≤ 16384 ∧
        (d - c).toNat ≤ 268435456 / (4 * (b - a).toNat)
    · have hle := h2.2.2.2.2
      have h3 : (d - c).toNat * (4 * (b - a).toNat) ≤ 268435456 :=
        Nat.le_trans (Nat.mul_le_mul_right _ hle) (Nat.div_mul_le_self _ _)
      refine ⟨h2.1, h2.2.1, h2.2.2.1, h2.2.2.2.1, ?_⟩
      rw [Nat.mul_comm]
      exact h3
    · rw [ite_eq_right h2] at h
      exact absurd h (by decide)
  · rw [ite_eq_right h1] at h
    exact absurd h (by decide)

/-- Any edge at or beyond the guard rejects, before any narrowing. -/
theorem limit_reject_a (a b c d : Int) (h : ¬ a.natAbs < 10000000) : limitCode a b c d = 2 := by
  unfold limitCode
  rw [ite_eq_right (fun h' => h h'.1)]

theorem limit_reject_b (a b c d : Int) (h : ¬ b.natAbs < 10000000) : limitCode a b c d = 2 := by
  unfold limitCode
  rw [ite_eq_right (fun h' => h h'.2.1)]

theorem limit_reject_c (a b c d : Int) (h : ¬ c.natAbs < 10000000) : limitCode a b c d = 2 := by
  unfold limitCode
  rw [ite_eq_right (fun h' => h h'.2.2.1)]

theorem limit_reject_d (a b c d : Int) (h : ¬ d.natAbs < 10000000) : limitCode a b c d = 2 := by
  unfold limitCode
  rw [ite_eq_right (fun h' => h h'.2.2.2)]

/-- Floor and ceiling of an exact rational `a / n` for positive `n`. -/
def floorDiv (a : Int) (n : Nat) : Int := a / (n : Int)
def ceilDiv (a : Int) (n : Nat) : Int := -((-a) / (n : Int))

theorem floor_le (a : Int) (n : Nat) (hn : 0 < n) : floorDiv a n * (n : Int) ≤ a := by
  unfold floorDiv
  exact Int.ediv_mul_le a (by omega)

/-- Dyadic scale of the vectors: operands are numerators over 1024. -/
def U : Nat := 1024

/-- Padded device edges. All operands are numerators over 1024, shear `h` and bold
displacement `d` are nonnegative. Shared by Vectors.lean. -/
def edges (l r b t h d sx sy : Int) : Int × Int × Int × Int :=
  let lo : Int := l * 1024 + min 0 (h * b)
  let hi : Int := r * 1024 + max 0 (h * t) + d * 1024
  (floorDiv (lo * sx) (1024 * 1024 * 1024) - 1,
   ceilDiv (hi * sx) (1024 * 1024 * 1024) + 1,
   floorDiv (-t * sy) (1024 * 1024) - 1,
   ceilDiv (-b * sy) (1024 * 1024) + 1)

/-- Error code: 0 none, 1 bad input (scale), 3 native (malformed operand), 2 too large. -/
def boxCode (l r b t adv asc desc h d sx sy : Int) : Nat :=
  if ¬ (0 < sx ∧ sx ≤ 64 * 1024 ∧ 0 < sy ∧ sy ≤ 64 * 1024) then 1
  else if adv < 0 ∨ asc < 0 ∨ desc < 0 ∨ h < 0 ∨ d < 0 ∨ r < l ∨ t < b then 3
  else
    match edges l r b t h d sx sy with
    | (x0, x1, y0, y1) => limitCode x0 x1 y0 y1

/-- Scale rejection takes precedence over every operand. -/
theorem box_scale_first (l r b t adv asc desc h d sx sy : Int)
    (hs : ¬ (0 < sx ∧ sx ≤ 64 * 1024 ∧ 0 < sy ∧ sy ≤ 64 * 1024)) :
    boxCode l r b t adv asc desc h d sx sy = 1 := by
  unfold boxCode
  rw [ite_eq_left hs]

end Gekko.Text.Emphasis
