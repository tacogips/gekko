/-
  Interval algebra behind Gekko's nested clips (ui/clip stack in scene.odin).

  Scope: integer points only. These theorems say that intersecting endpoint pairs
  (componentwise max of minima, min of maxima) is exactly intersecting the point sets,
  separately for closed [lo, hi] (overlay) and half-open [lo, hi) (ordinary) intervals,
  including disjoint and touching cases. They do NOT prove floating-point semantics;
  the f32 boundaries (rounding, overflow to +Inf, NaN) are tested in Odin.

  Only core Lean is used (no Mathlib); every proof is `unfold` + `omega`.
-/
namespace Geometry

/-- Closed interval membership: lo ≤ x ≤ hi (overlay commands). -/
def Closed (lo hi x : Int) : Prop := lo ≤ x ∧ x ≤ hi

/-- Half-open interval membership: lo ≤ x < hi (ordinary commands). -/
def HalfOpen (lo hi x : Int) : Prop := lo ≤ x ∧ x < hi

/-- An interval whose endpoints are inverted is the distinct empty value. -/
def Inverted (lo hi : Int) : Prop := hi < lo

/-! ## Intersection of endpoint pairs -/

theorem closed_inter (a0 a1 b0 b1 x : Int) :
    Closed (max a0 b0) (min a1 b1) x ↔ Closed a0 a1 x ∧ Closed b0 b1 x := by
  unfold Closed
  omega

theorem halfOpen_inter (a0 a1 b0 b1 x : Int) :
    HalfOpen (max a0 b0) (min a1 b1) x ↔ HalfOpen a0 a1 x ∧ HalfOpen b0 b1 x := by
  unfold HalfOpen
  omega

/-! ## Disjoint intervals never produce a hit -/

theorem closed_disjoint (a0 a1 b0 b1 x : Int) (h : a1 < b0) :
    ¬ Closed (max a0 b0) (min a1 b1) x := by
  unfold Closed
  omega

theorem halfOpen_disjoint (a0 a1 b0 b1 x : Int) (h : a1 ≤ b0) :
    ¬ HalfOpen (max a0 b0) (min a1 b1) x := by
  unfold HalfOpen
  omega

/-! ## Touching intervals -/

/-- Closed intervals that touch share exactly the touching coordinate. -/
theorem closed_touching (a0 a1 b0 b1 x : Int) (ha : a0 ≤ a1) (hb : b0 ≤ b1) (h : a1 = b0) :
    Closed (max a0 b0) (min a1 b1) x ↔ x = a1 := by
  unfold Closed
  omega

/-- The intersection of touching closed intervals is a nonempty zero-width interval. -/
theorem closed_touching_not_inverted (a0 a1 b0 b1 : Int) (ha : a0 ≤ a1) (hb : b0 ≤ b1) (h : a1 = b0) :
    ¬ Inverted (max a0 b0) (min a1 b1) := by
  unfold Inverted
  omega

/-- Half-open intervals that touch share nothing. -/
theorem halfOpen_touching (a0 a1 b0 b1 x : Int) (h : a1 = b0) :
    ¬ HalfOpen (max a0 b0) (min a1 b1) x := by
  unfold HalfOpen
  omega

/-! ## Empty (inverted) intervals contain nothing, in either mode -/

theorem closed_inverted (lo hi x : Int) (h : Inverted lo hi) : ¬ Closed lo hi x := by
  unfold Inverted at h
  unfold Closed
  omega

theorem halfOpen_inverted (lo hi x : Int) (h : Inverted lo hi) : ¬ HalfOpen lo hi x := by
  unfold Inverted at h
  unfold HalfOpen
  omega

/-- A zero-width interval is a line for closed commands and nothing for ordinary ones. -/
theorem closed_zero_width (lo x : Int) : Closed lo lo x ↔ x = lo := by
  unfold Closed
  omega

theorem halfOpen_zero_width (lo x : Int) : ¬ HalfOpen lo lo x := by
  unfold HalfOpen
  omega

/-! ## Inverted intersection ⇔ disjoint or already empty -/

theorem inverted_inter_iff (a0 a1 b0 b1 : Int) :
    Inverted (max a0 b0) (min a1 b1) ↔ a1 < a0 ∨ b1 < b0 ∨ a1 < b0 ∨ b1 < a0 := by
  unfold Inverted
  omega

/-! ## Nested clips -/

/-- Nested clips do not depend on the order in which they are pushed. -/
theorem closed_nested_assoc (a0 a1 b0 b1 c0 c1 x : Int) :
    Closed (max (max a0 b0) c0) (min (min a1 b1) c1) x ↔
      Closed a0 a1 x ∧ Closed b0 b1 x ∧ Closed c0 c1 x := by
  unfold Closed
  omega

theorem halfOpen_nested_assoc (a0 a1 b0 b1 c0 c1 x : Int) :
    HalfOpen (max (max a0 b0) c0) (min (min a1 b1) c1) x ↔
      HalfOpen a0 a1 x ∧ HalfOpen b0 b1 x ∧ HalfOpen c0 c1 x := by
  unfold HalfOpen
  omega

/-- A child clip never admits a point its parent rejects. -/
theorem closed_child_within_parent (a0 a1 b0 b1 x : Int)
    (h : Closed (max a0 b0) (min a1 b1) x) : Closed a0 a1 x :=
  ((closed_inter a0 a1 b0 b1 x).mp h).1

theorem halfOpen_child_within_parent (a0 a1 b0 b1 x : Int)
    (h : HalfOpen (max a0 b0) (min a1 b1) x) : HalfOpen a0 a1 x :=
  ((halfOpen_inter a0 a1 b0 b1 x).mp h).1

/-! ## Two axes: a point is in the clipped rectangle iff it is in both rectangles -/

theorem closed_rect_inter (ax0 ax1 ay0 ay1 cx0 cx1 cy0 cy1 x y : Int) :
    (Closed (max ax0 cx0) (min ax1 cx1) x ∧ Closed (max ay0 cy0) (min ay1 cy1) y) ↔
      ((Closed ax0 ax1 x ∧ Closed ay0 ay1 y) ∧ (Closed cx0 cx1 x ∧ Closed cy0 cy1 y)) := by
  unfold Closed
  omega

theorem halfOpen_rect_inter (ax0 ax1 ay0 ay1 cx0 cx1 cy0 cy1 x y : Int) :
    (HalfOpen (max ax0 cx0) (min ax1 cx1) x ∧ HalfOpen (max ay0 cy0) (min ay1 cy1) y) ↔
      ((HalfOpen ax0 ax1 x ∧ HalfOpen ay0 ay1 y) ∧ (HalfOpen cx0 cx1 x ∧ HalfOpen cy0 cy1 y)) := by
  unfold HalfOpen
  omega

end Geometry
