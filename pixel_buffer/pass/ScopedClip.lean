/- Axis refinement for decisions.prepare_scoped_region. The input interval
   [lo, hi) is the already visible region plan, not the destination. Apply
   independently on X and Y before selecting the orientation's two axes. -/
namespace Gekko.PixelBuffer.ScopedClip

def left (lo parentLo : Int) := max lo parentLo
def right (hi parentHi : Int) := min hi parentHi

theorem membership (lo hi a b p : Int) :
    (left lo a ≤ p ∧ p < right hi b) ↔ (lo ≤ p ∧ p < hi ∧ a ≤ p ∧ p < b) := by
  unfold left right
  omega

/-- Restricting a visible interval by two clips in either order preserves
exactly the same pixels. This also covers disjoint and empty intervals. -/
theorem successive_clip_membership (lo hi a b c d p : Int) :
    (left (left lo a) c ≤ p ∧ p < right (right hi b) d) ↔
    (left (left lo c) a ≤ p ∧ p < right (right hi d) b) := by
  simp only [left, right]
  omega

/-- Applying the axis intersection independently gives exactly the pixels in
both the original visible rectangle and the parent rectangle. -/
theorem rectangle_membership (lx hx ly hy ax bx ay upperY px py : Int) :
    (left lx ax ≤ px ∧ px < right hx bx ∧
      left ly ay ≤ py ∧ py < right hy upperY) ↔
    ((lx ≤ px ∧ px < hx ∧ ly ≤ py ∧ py < hy) ∧
      (ax ≤ px ∧ px < bx ∧ ay ≤ py ∧ py < upperY)) := by
  have x := membership lx hx ax bx px
  have y := membership ly hy ay upperY py
  omega

theorem skip_iff (lo hi a b : Int) :
    right hi b ≤ left lo a ↔ ¬ ∃ p : Int, lo ≤ p ∧ p < hi ∧ a ≤ p ∧ p < b := by
  constructor
  · rintro h ⟨p, hp⟩
    have := (membership lo hi a b p).mpr hp
    omega
  · intro h
    unfold left right
    apply Classical.byContradiction
    intro hv
    apply h
    exact ⟨max lo a, by omega⟩

/-- The two-dimensional empty-clip test skips exactly when no integer pixel
belongs to both rectangles. This includes empty and merely touching edges. -/
theorem rectangle_skip_iff (lx hx ly hy ax bx ay by_ : Int) :
    (right hx bx ≤ left lx ax ∨ right hy by_ ≤ left ly ay) ↔
    ¬ ∃ px py : Int, (lx ≤ px ∧ px < hx ∧ ly ≤ py ∧ py < hy) ∧
      (ax ≤ px ∧ px < bx ∧ ay ≤ py ∧ py < by_) := by
  rw [skip_iff, skip_iff]
  constructor
  · rintro (hx | hy) ⟨px, py, h⟩
    · exact hx ⟨px, by omega⟩
    · exact hy ⟨py, by omega⟩
  · intro h
    apply Classical.byContradiction
    intro hn
    have x : ∃ px : Int, lx ≤ px ∧ px < hx ∧ ax ≤ px ∧ px < bx := by
      apply Classical.byContradiction
      intro hx
      exact hn (Or.inl hx)
    have y : ∃ py : Int, ly ≤ py ∧ py < hy ∧ ay ≤ py ∧ py < by_ := by
      apply Classical.byContradiction
      intro hy
      exact hn (Or.inr hy)
    obtain ⟨px, hpx⟩ := x
    obtain ⟨py, hpy⟩ := y
    exact h ⟨px, py, by omega⟩

theorem touching_skips (lo hi a b : Int) (edge : hi = a ∨ b = lo ∨ a = b) :
    right hi b ≤ left lo a := by
  unfold left right
  omega

/-- Positive width can be narrowed safely, and reconstructing the upper
endpoint cannot overflow the signed coordinates accepted by plan_region. -/
theorem narrowed_endpoints (lo hi a b size : Int)
    (base : 0 ≤ lo ∧ lo < hi ∧ hi ≤ size) (bound : size ≤ 16384)
    (visible : left lo a < right hi b) :
    let l := left lo a
    let w := right hi b - l
    0 ≤ l ∧ l < size ∧ 1 ≤ w ∧ w ≤ 16384 ∧
      l + w = right hi b ∧ l ≤ 9223372036854775807 - w := by
  dsimp [left, right] at *
  omega

/-- Replanning with the intersected clip is exact. Both changed and
unchanged clips retain the original destination and target bounds. -/
theorem replan (target d n lo hi a b : Int)
    (base : 0 ≤ lo ∧ d ≤ lo ∧ hi ≤ target ∧ hi ≤ d + n) :
    let l := left lo a
    let r := right hi b
    max 0 (max d l) = l ∧ min target (min (d+n) (l+(r-l))) = r := by
  dsimp [left, right]
  omega

-- An odd numerator over twice the original dimension gives a pixel center.
def center (reverse : Bool) (d n origin p : Int) : Int :=
  if reverse then 2 * ((d + n - origin - 1) - (p - origin)) + 1
  else 2 * ((origin - d) + (p - origin)) + 1

theorem same_center (reverse : Bool) (d n lo a p : Int) :
    center reverse d n (left lo a) p = center reverse d n lo p := by
  cases reverse <;> simp [center] <;> omega

theorem source_bounds (reverse : Bool) (d n lo hi a b p : Int)
    (base : d ≤ lo ∧ hi ≤ d+n ∧ n ≤ 9223372036854775807)
    (pixel : left lo a ≤ p ∧ p < right hi b) :
    0 < center reverse d n (left lo a) p ∧
    center reverse d n (left lo a) p < 2*n ∧ 2*n ≤ 18446744073709551615 := by
  have := (membership lo hi a b p).mp pixel
  rw [same_center]
  cases reverse <;> simp [center] <;> omega

/-- Swapping axes and independently reversing each axis covers all eight
rotations/reflections. Equality is exact before any floating-point scaling. -/
def orient (swap : Bool) (x y : Int) := if swap then (y, x) else (x, y)

theorem oriented_center (swap rx ry : Bool) (dx dy w h x y a b px py : Int) :
    orient swap (center rx dx w (left x a) px) (center ry dy h (left y b) py) =
    orient swap (center rx dx w x px) (center ry dy h y py) := by
  rw [same_center, same_center]

end Gekko.PixelBuffer.ScopedClip
