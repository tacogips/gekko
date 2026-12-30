/-
  Integer placement of a source rectangle (surface/placement/placement.odin).

  Scope: snap (for an edge that is an exact fraction of device pixels), exact, cover, texel and
  the filter coordinate. The Odin tests compare the production procedures with the rows
  PlacementDriver.lean prints from these definitions. Lean does NOT cover floating-point
  conversion, shader execution, rasterization or object lifetime.
-/
namespace Gekko.Surface.Placement

/-- First pixel whose center is not left of the edge `a / b`: ceil(a / b - 1 / 2). -/
def snap (a b : Int) : Int := -((b - 2 * a) / (2 * b))

/-- One axis is drawn without scaling when the extents differ by at most one pixel. -/
def exactCode (d s : Int) : Nat := if d - s ≤ 1 ∧ s - d ≤ 1 then 1 else 0

def coverLo (l cl : Int) : Int := max l cl
def coverHi (r cr n : Int) : Int := min (min r cr) n

/-- The source index read for pixel `p` when drawing without scaling. -/
def texel (p l s : Int) : Int := max 0 (min (p - l) (s - 1))

/-- A pixel lies right of the snapped edge exactly when its center does. -/
theorem snap_center (a b p : Int) (hb : 0 < b) : snap a b ≤ p ↔ 2 * a ≤ (2 * p + 1) * b := by
  have h2 : 0 < 2 * b := by omega
  have key : -p ≤ (b - 2 * a) / (2 * b) ↔ -p * (2 * b) ≤ b - 2 * a := Int.le_ediv_iff_mul_le h2
  have e1 : -p * (2 * b) = -(2 * (p * b)) := by
    rw [Int.neg_mul, Int.mul_left_comm]
  have e2 : (2 * p + 1) * b = 2 * (p * b) + b := by
    rw [Int.add_mul, Int.one_mul, Int.mul_assoc]
  rw [e1] at key
  rw [e2]
  unfold snap
  constructor
  · intro h
    have := key.mp (by omega)
    omega
  · intro h
    have := key.mpr (by omega)
    omega

/-- Snapping keeps the order of edges, so abutting rectangles abut in pixels. -/
theorem snap_mono (a c b : Int) (hb : 0 < b) (h : a ≤ c) : snap a b ≤ snap c b := by
  have hc := (snap_center c b (snap c b) hb).mp (Int.le_refl _)
  exact (snap_center a b (snap c b) hb).mpr (by omega)

/-- A whole number of pixels is kept. -/
theorem snap_whole (k b : Int) (hb : 0 < b) : snap (k * b) b = k := by
  have h1 : snap (k * b) b ≤ k := (snap_center (k * b) b k hb).mpr (by
    rw [Int.add_mul, Int.one_mul, Int.mul_assoc]; omega)
  have h2 : ¬ snap (k * b) b ≤ k - 1 := fun h => by
    have := (snap_center (k * b) b (k - 1) hb).mp h
    have e : (2 * (k - 1) + 1) * b = 2 * (k * b) - b := by
      rw [show 2 * (k - 1) + 1 = 2 * k - 1 by omega, Int.sub_mul, Int.one_mul, Int.mul_assoc]
    omega
  omega

/-- A source made for the extent, rounded either way, is drawn without scaling wherever the
rectangle lies: only the two edges are given, the source differs by less than one pixel. -/
theorem rounded_source_is_exact (a c b s : Int) (hb : 0 < b)
    (hlo : (s - 1) * b < c - a) (hhi : c - a < (s + 1) * b) :
    exactCode (snap c b - snap a b) s = 1 := by
  have ha1 := (snap_center a b (snap a b) hb).mp (Int.le_refl _)
  have hc1 := (snap_center c b (snap c b) hb).mp (Int.le_refl _)
  have ha2 : ¬ 2 * a ≤ (2 * (snap a b - 1) + 1) * b := fun h => by
    have := (snap_center a b (snap a b - 1) hb).mpr h; omega
  have hc2 : ¬ 2 * c ≤ (2 * (snap c b - 1) + 1) * b := fun h => by
    have := (snap_center c b (snap c b - 1) hb).mpr h; omega
  generalize snap a b = l at *
  generalize snap c b = r at *
  have el : (2 * l + 1) * b = 2 * (l * b) + b := by rw [Int.add_mul, Int.one_mul, Int.mul_assoc]
  have er : (2 * r + 1) * b = 2 * (r * b) + b := by rw [Int.add_mul, Int.one_mul, Int.mul_assoc]
  have el' : (2 * (l - 1) + 1) * b = 2 * (l * b) - b := by
    rw [show 2 * (l - 1) + 1 = 2 * l - 1 by omega, Int.sub_mul, Int.one_mul, Int.mul_assoc]
  have er' : (2 * (r - 1) + 1) * b = 2 * (r * b) - b := by
    rw [show 2 * (r - 1) + 1 = 2 * r - 1 by omega, Int.sub_mul, Int.one_mul, Int.mul_assoc]
  rw [Int.sub_mul, Int.one_mul] at hlo
  rw [Int.add_mul, Int.one_mul] at hhi
  have up : (r - l - s) * b < 2 * b := by rw [Int.sub_mul, Int.sub_mul]; omega
  have dn : -2 * b < (r - l - s) * b := by rw [Int.sub_mul, Int.sub_mul]; omega
  have u := Int.lt_of_mul_lt_mul_right up (Int.le_of_lt hb)
  have d := Int.lt_of_mul_lt_mul_right dn (Int.le_of_lt hb)
  unfold exactCode
  split <;> omega

/-- The covered pixels are those of the rectangle, the clip and the target. -/
theorem cover_iff (p l r cl cr n : Int) (hcl : 0 ≤ cl) :
    (coverLo l cl ≤ p ∧ p < coverHi r cr n) ↔
      (l ≤ p ∧ p < r ∧ cl ≤ p ∧ p < cr ∧ 0 ≤ p ∧ p < n) := by
  unfold coverLo coverHi; omega

/-- Clips that do not overlap give boxes that do not overlap. -/
theorem cover_disjoint (l r ar bl n : Int) (h : ar ≤ bl) :
    coverHi r ar n ≤ coverLo l bl := by
  unfold coverLo coverHi; omega

/-- Every read is inside the source. -/
theorem texel_inside (p l s : Int) (hs : 1 ≤ s) : 0 ≤ texel p l s ∧ texel p l s < s := by
  unfold texel; omega

/-- Inside the source, pixel `l + i` reads texel `i`: no scaling and no shift. -/
theorem texel_identity (i l s : Int) (h0 : 0 ≤ i) (h1 : i < s) : texel (l + i) l s = i := by
  unfold texel; omega

/-- The filter coordinate (2 (p - l) + 1) / (2 d) of a covered pixel lies strictly in (0, 1). -/
theorem filter_inside (p l r : Int) (h0 : l ≤ p) (h1 : p < r) :
    0 < 2 * (p - l) + 1 ∧ 2 * (p - l) + 1 < 2 * (r - l) := by omega

end Gekko.Surface.Placement
