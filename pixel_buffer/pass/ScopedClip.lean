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
