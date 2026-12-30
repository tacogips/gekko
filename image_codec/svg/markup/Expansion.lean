/-
  The expansion budget of image_codec/svg/markup/graph.odin. A drawing is unfolded into a forest:
  each element has its own cost, then what it holds (children and referenced elements), then its
  siblings. Lean covers the bounded sum only: not the reader, the reference lookup, the memo
  table, AppKit or pixels. Only core Lean, nothing admitted.
-/
namespace Gekko.Svg

inductive Forest where
  | nil
  | cons (own : Nat) (inner rest : Forest)

/-- The true cost of the unfolded drawing. -/
def Forest.size : Forest → Nat
  | .nil => 0
  | .cons own inner rest => own + inner.size + rest.size

/-- `sum_within`: adds without forming a sum above the cap. -/
def sumWithin (cap a b : Nat) : Option Nat :=
  if a ≤ cap ∧ b ≤ cap - a then some (a + b) else none

/-- The production order of additions, stopping at the first refusal. -/
def Forest.checked (cap : Nat) : Forest → Option Nat
  | .nil => some 0
  | .cons own inner rest =>
    (inner.checked cap).bind fun i =>
    (rest.checked cap).bind fun r =>
    (sumWithin cap own i).bind fun a => sumWithin cap a r

theorem sumWithin_eq (cap a b n : Nat) : sumWithin cap a b = some n ↔ n = a + b ∧ a + b ≤ cap := by
  unfold sumWithin
  split <;> simp <;> omega

/-- Accepted exactly when the true cost is within the cap, and then the reported cost is exact. -/
theorem checked_iff (cap : Nat) (f : Forest) (n : Nat) :
    f.checked cap = some n ↔ n = f.size ∧ f.size ≤ cap := by
  induction f generalizing n with
  | nil => simp [Forest.checked, Forest.size]; omega
  | cons own inner rest hi hr =>
    simp only [Forest.checked, Forest.size, Option.bind_eq_some_iff, sumWithin_eq, hi, hr]
    constructor
    · rintro ⟨i, ⟨rfl, _⟩, r, ⟨rfl, _⟩, a, ⟨rfl, _⟩, rfl, h⟩; exact ⟨rfl, h⟩
    · rintro ⟨rfl, h⟩
      exact ⟨_, ⟨rfl, by omega⟩, _, ⟨rfl, by omega⟩, _, ⟨rfl, by omega⟩, rfl, h⟩

/-- A refusal means that the true cost is above the cap. -/
theorem refused_iff (cap : Nat) (f : Forest) : f.checked cap = none ↔ cap < f.size := by
  cases h : f.checked cap with
  | none =>
    simp only [true_iff]
    apply Nat.lt_of_not_le
    intro le
    have := (checked_iff cap f f.size).mpr ⟨rfl, le⟩
    simp [h] at this
  | some n => have := (checked_iff cap f n).mp h; simp; omega

/-- `n` levels, each holding two references to the level below; a reference costs `ref`. -/
def doubling (own ref leaf : Nat) : Nat → Forest
  | 0 => .cons leaf .nil .nil
  | n + 1 => .cons own (.cons ref (doubling own ref leaf n) (.cons ref (doubling own ref leaf n) .nil)) .nil

theorem doubling_size (own ref leaf n : Nat) :
    (doubling own ref leaf (n + 1)).size = own + 2 * ref + 2 * (doubling own ref leaf n).size := by
  simp [doubling, Forest.size]; omega

/-- The cost at least doubles, so a short file can ask for any amount of work. -/
theorem doubling_grows (own ref leaf n : Nat) (h : 0 < leaf) :
    2 ^ n ≤ (doubling own ref leaf n).size := by
  induction n with
  | zero => simp [doubling, Forest.size]; omega
  | succ n ih => rw [doubling_size, Nat.pow_succ]; omega

/-- Every level of `doubling 1 2 1`, as `defs` holds them. A `use` costs 2: it becomes two groups. -/
def levels : Nat → Forest
  | 0 => .cons 1 .nil .nil
  | n + 1 => .cons 1 (.cons 2 (doubling 1 2 1 n) (.cons 2 (doubling 1 2 1 n) .nil)) (levels n)

/-- The elements of the test document: `svg`, `defs` with the levels, and one `use` of the top level. -/
def document (n : Nat) : Forest :=
  .cons 1 (.cons 1 (levels n) (.cons 2 (doubling 1 2 1 n) .nil)) .nil

theorem doubling_exact (n : Nat) : (doubling 1 2 1 n).size + 5 = 6 * 2 ^ n := by
  induction n with
  | zero => simp [doubling, Forest.size]
  | succ n ih => rw [doubling_size, Nat.pow_succ]; omega

theorem levels_exact (n : Nat) : (levels n).size + 5 * n + 11 = 12 * 2 ^ n := by
  induction n with
  | zero => simp [levels, Forest.size]
  | succ n ih =>
    have h := doubling_exact n
    simp only [levels, Forest.size, Nat.pow_succ]; omega

theorem document_exact (n : Nat) : (document n).size + 5 * n + 12 = 18 * 2 ^ n := by
  have h1 := doubling_exact n
  have h2 := levels_exact n
  simp only [document, Forest.size]; omega

end Gekko.Svg
