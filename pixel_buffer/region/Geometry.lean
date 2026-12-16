/- Integer geometry for the one-pass pixel buffer overlay.
   The renderer performs the two interval intersections independently.
   Pixel indices here refer to centers, before conversion to Float32. -/
namespace Gekko.PixelBuffer.Region

def low (d c : Int) := max 0 (max d c)
def high (t d n c m : Int) := min t (min (d+n) (c+m))

def inside (p t d n c m : Int) : Prop :=
  0 ≤ p ∧ p < t ∧ d ≤ p ∧ p < d+n ∧ c ≤ p ∧ p < c+m

theorem endpoint_check (x n : Int) (origin : -9223372036854775808 ≤ x) (len : 0 ≤ n) :
    x ≤ 9223372036854775807 - n ↔
      -9223372036854775808 ≤ x+n ∧ x+n ≤ 9223372036854775807 := by omega

theorem scissor_exact (p t d n c m : Int) :
    low d c ≤ p ∧ p < high t d n c m ↔ inside p t d n c m := by
  unfold low high inside
  omega

theorem skip_exact (t d n c m : Int) :
    high t d n c m ≤ low d c ↔ ¬ ∃ p, inside p t d n c m := by
  constructor
  · rintro h ⟨p,hp⟩
    rw [← scissor_exact] at hp
    omega
  · intro h
    apply Classical.byContradiction
    intro invalid
    exact h ⟨low d c, (scissor_exact ..).mp (by omega)⟩

theorem narrow (t d n c m : Int) (size : t ≤ 16384)
    (draw : low d c < high t d n c m) :
    0 ≤ low d c ∧ low d c < 16384 ∧ 0 < high t d n c m - low d c ∧
    high t d n c m - low d c ≤ 16384 := by
  unfold low high at *
  omega

def cell (rev : Bool) (d n l p : Int) :=
  if rev then (d+n-l-1) - (p-l) else (l-d) + (p-l)

theorem cell_index (rev : Bool) (d n l p : Int) :
    cell rev d n l p = if rev then n-1-(p-d) else p-d := by
  cases rev <;> simp [cell] <;> omega

theorem clip_invariant (rev : Bool) (d n l l' p : Int) :
    cell rev d n l p = cell rev d n l' p := by
  rw [cell_index, cell_index]

-- The odd numerator describes the center without dividing or rounding.  This
-- form also covers reversed axes and rectangles whose origins are negative.
theorem center_ratio (rev : Bool) (d n l p : Int) :
    2 * cell rev d n l p + 1 =
      if rev then 2 * (n - 1 - (p - d)) + 1 else 2 * (p - d) + 1 := by
  rw [cell_index]
  cases rev <;> simp

theorem clipped_center_ratio (rev : Bool) (d n l l' p : Int) :
    (2 * cell rev d n l p + 1) * (2 * n) =
      (2 * cell rev d n l' p + 1) * (2 * n) := by
  rw [clip_invariant rev d n l l' p]

theorem bounded_center (rev : Bool) (d n l p : Int) (a : d ≤ l) (b : l ≤ p)
    (c : p < d+n) (size : n ≤ 9223372036854775807) :
    0 ≤ l-d ∧ l-d < n ∧ 0 ≤ d+n-l-1 ∧ d+n-l-1 < n ∧
    0 ≤ cell rev d n l p ∧ cell rev d n l p < n ∧
    0 < 2 * cell rev d n l p + 1 ∧ 2 * cell rev d n l p + 1 < 2*n ∧
    2*n ≤ 18446744073709551615 := by
  rw [cell_index]
  split <;> omega

theorem full_identity (n p : Int) : 2 * cell false 0 n 0 p + 1 = 2*p+1 := by
  simp [cell]

inductive Turn where
  | none | right | half | left

-- Rotate an optionally reflected source into the destination grid.
def forward (turn : Turn) (mirror : Bool) (w h x y : Int) : Int × Int :=
  let u := if mirror then w-1-x else x
  match turn with
  | .none => (u,y)
  | .right => (h-1-y,u)
  | .half => (w-1-u,h-1-y)
  | .left => (y,w-1-u)

-- Independent inverse table in destination coordinate order.
def inverse (turn : Turn) (mirror : Bool) (w h : Int) (p : Int × Int) : Int × Int :=
  let (x,y) := p
  match mirror, turn with
  | false, .none => (x,y)
  | false, .right => (y,h-1-x)
  | false, .half => (w-1-x,h-1-y)
  | false, .left => (w-1-y,x)
  | true, .none => (w-1-x,y)
  | true, .right => (w-1-y,h-1-x)
  | true, .half => (x,h-1-y)
  | true, .left => (y,x)

theorem all_orientations (turn : Turn) (mirror : Bool) (w h x y : Int) :
    inverse turn mirror w h (forward turn mirror w h x y) = (x,y) := by
  cases turn <;> cases mirror <;> simp [forward, inverse] <;> omega

end Gekko.PixelBuffer.Region
