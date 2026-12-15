/-
  Interval facts behind the quad coverage rules in geometry.odin / design.md.
  A pixel span is the half-open range [lo, hi) of pixel indices. Edges are produced by one
  monotone rule (`edge_to_pixel`), so the facts below are stated over arbitrary natural edges.
  Proofs use `omega`, `unfold` and basic List lemmas (filtered order via `List.Pairwise.sublist`); no sorry, no axioms beyond the core ones.
-/
namespace Gekko.Metal

def InSpan (lo hi p : Nat) : Prop := lo ≤ p ∧ p < hi

/-- Adjacent spans sharing an edge cover the union exactly (no gap). -/
theorem span_partition (a b c p : Nat) (h1 : a ≤ b) (h2 : b ≤ c) :
    InSpan a c p ↔ InSpan a b p ∨ InSpan b c p := by
  unfold InSpan; omega

/-- Adjacent spans sharing an edge never both contain a pixel (no double blend). -/
theorem span_disjoint (a b c p : Nat) : ¬ (InSpan a b p ∧ InSpan b c p) := by
  unfold InSpan; omega

/-- A span whose far edge is within the target stays inside the target. -/
theorem span_in_target (l r n p : Nat) (h : r ≤ n) (hp : InSpan l r p) : p < n := by
  unfold InSpan at hp; omega

/-- Intersecting bounds, clip and viewport edges is membership in all three. -/
theorem span_intersection (a b c d e f p : Nat) :
    InSpan (max a (max c e)) (min b (min d f)) p ↔
      InSpan a b p ∧ InSpan c d p ∧ InSpan e f p := by
  unfold InSpan; omega

/-- A nonempty span is emitted only when lo < hi, and then it has at least one pixel. -/
theorem span_nonempty (lo hi : Nat) (h : lo < hi) : ∃ p, InSpan lo hi p :=
  ⟨lo, by unfold InSpan; omega⟩

/-- Early rejection (lower edge not below upper edge, before any division, or a collapsed
    pixel span afterwards) leaves no covered pixel, so the skip is sound for any rule. -/
theorem span_empty (lo hi p : Nat) (h : hi ≤ lo) : ¬ InSpan lo hi p := by
  unfold InSpan; omega

/-- The collapse test `left ≥ right` on mapped pixel edges is exactly an empty pixel span. -/
theorem collapse_iff_empty (l r : Nat) : r ≤ l ↔ ∀ p, ¬ InSpan l r p := by
  constructor
  · intro h p; exact span_empty l r p h
  · intro h
    by_cases hle : r ≤ l
    · exact hle
    · exact False.elim (h l (by unfold InSpan; omega))

/-- Clamping an edge to the target keeps it in range. -/
theorem clamp_in_range (v n : Nat) : min v n ≤ n := by omega

/-- Edge clamping is monotone, so ordered logical edges give ordered pixel edges. -/
theorem clamp_monotone (a b n : Nat) (h : a ≤ b) : min a n ≤ min b n := by omega

/-- Removing quads that miss a pixel preserves strict submission order. -/
theorem order_preserved (count : Nat) (covers : Nat → Bool) :
    ((List.range count).filter covers).Pairwise (· < ·) :=
  List.Pairwise.sublist List.filter_sublist List.pairwise_lt_range

end Gekko.Metal
