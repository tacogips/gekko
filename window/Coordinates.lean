/-
  Coordinate contract of the Gekko window session (window/design.md, "Lean coordinate
  contract"; window/input.odin `to_top_left`, `from_top_left`, `contains`).

  Scope: exact arithmetic after AppKit has converted the event location into the view's
  local, unflipped coordinates. Coordinates are signed `Int`s in an arbitrary common
  subpoint unit, so any set of dyadic fractional inputs is represented exactly by choosing
  the unit. These theorems do NOT cover floating-point rounding, native transforms or
  event delivery; those are tested in Odin (`window_test.odin`) and by the smoke demo.

  Notation. The view bounds have unflipped origin (a, b) and height H (the width W only
  matters for containment). A local point (u, v) maps to the top-left logical point
  (x, y) = (u - a, H - (v - b)). The backing scale factor is deliberately NOT a parameter
  of the forward or the inverse map: input is never multiplied by it.

  Only core Lean is used (no Mathlib). Nothing is admitted.
-/
namespace Coordinates

/-- Horizontal forward map. -/
def fx (a u : Int) : Int := u - a

/-- Vertical forward map: flips the unflipped local axis into a top-left axis. -/
def fy (b H v : Int) : Int := H - (v - b)

/-- Horizontal inverse map. -/
def gx (a x : Int) : Int := a + x

/-- Vertical inverse map. -/
def gy (b H y : Int) : Int := b + (H - y)

/-- Forward map F on points. -/
def F (a b H u v : Int) : Int × Int := (fx a u, fy b H v)

/-- Inverse map G on points. -/
def G (a b H x y : Int) : Int × Int := (gx a x, gy b H y)

/-! ## Inverse in both directions, for arbitrary signed points (outside drags included) -/

theorem gx_fx (a u : Int) : gx a (fx a u) = u := by
  unfold gx fx
  omega

theorem gy_fy (b H v : Int) : gy b H (fy b H v) = v := by
  unfold gy fy
  omega

theorem fx_gx (a x : Int) : fx a (gx a x) = x := by
  unfold fx gx
  omega

theorem fy_gy (b H y : Int) : fy b H (gy b H y) = y := by
  unfold fy gy
  omega

/-- G ∘ F is the identity on every signed point. -/
theorem G_F (a b H u v : Int) :
    G a b H (F a b H u v).1 (F a b H u v).2 = (u, v) := by
  show (gx a (fx a u), gy b H (fy b H v)) = (u, v)
  rw [gx_fx, gy_fy]

/-- F ∘ G is the identity on every signed point. -/
theorem F_G (a b H x y : Int) :
    F a b H (G a b H x y).1 (G a b H x y).2 = (x, y) := by
  show (fx a (gx a x), fy b H (gy b H y)) = (x, y)
  rw [fx_gx, fy_gy]

/-! ## Translation of the point and the origin together -/

theorem fx_translate (a u d : Int) : fx (a + d) (u + d) = fx a u := by
  unfold fx
  omega

theorem fy_translate (b H v e : Int) : fy (b + e) H (v + e) = fy b H v := by
  unfold fy
  omega

theorem F_translate (a b H u v d e : Int) :
    F (a + d) (b + e) H (u + d) (v + e) = F a b H u v := by
  show (fx (a + d) (u + d), fy (b + e) H (v + e)) = (fx a u, fy b H v)
  rw [fx_translate, fy_translate]

/-! ## Displacements: horizontal unchanged, vertical negated -/

theorem fx_displacement (a u₁ u₂ : Int) : fx a u₂ - fx a u₁ = u₂ - u₁ := by
  unfold fx
  omega

theorem fy_displacement (b H v₁ v₂ : Int) : fy b H v₂ - fy b H v₁ = -(v₂ - v₁) := by
  unfold fy
  omega

/-! ## Half-open containment

  A top-left point is inside the view when `0 ≤ x < W ∧ 0 ≤ y < H`. In local unflipped
  coordinates that is `a ≤ u < a + W ∧ b < v ≤ b + H`: the left and top edges are
  included, the right and bottom edges are excluded. -/

theorem contains_iff (a b W H u v : Int) :
    (0 ≤ fx a u ∧ fx a u < W ∧ 0 ≤ fy b H v ∧ fy b H v < H) ↔
      (a ≤ u ∧ u < a + W ∧ b < v ∧ v ≤ b + H) := by
  unfold fx fy
  omega

/-- The top-left corner `(a, b + H)` of a nonempty view is inside. -/
theorem top_left_included (a b W H : Int) (hW : 0 < W) (hH : 0 < H) :
    0 ≤ fx a a ∧ fx a a < W ∧ 0 ≤ fy b H (b + H) ∧ fy b H (b + H) < H := by
  unfold fx fy
  omega

/-- The right edge `u = a + W` is excluded. -/
theorem right_excluded (a W : Int) : ¬ (fx a (a + W) < W) := by
  unfold fx
  omega

/-- The bottom edge `v = b` (which maps to `y = H`) is excluded. -/
theorem bottom_excluded (b H : Int) : ¬ (fy b H b < H) := by
  unfold fy
  omega

/-- Left and top edges map to zero. -/
theorem left_top_zero (a b H : Int) : fx a a = 0 ∧ fy b H (b + H) = 0 := by
  unfold fx fy
  omega

/-! ## Positive integer scaling of every local coordinate and the bounds

  Scaling the local point, the origin and the height by `k` scales the result by `k`
  componentwise, by distributivity. (This is unrelated to the display backing scale,
  which never enters `F`.) -/

theorem fx_scale (k a u : Int) : fx (k * a) (k * u) = k * fx a u := by
  unfold fx
  rw [Int.mul_sub]

theorem fy_scale (k b H v : Int) : fy (k * b) (k * H) (k * v) = k * fy b H v := by
  unfold fy
  rw [Int.mul_sub, Int.mul_sub]

theorem F_scale (k a b H u v : Int) :
    F (k * a) (k * b) (k * H) (k * u) (k * v) = (k * (F a b H u v).1, k * (F a b H u v).2) := by
  show (fx (k * a) (k * u), fy (k * b) (k * H) (k * v)) = (k * fx a u, k * fy b H v)
  rw [fx_scale, fy_scale]

/-- Scaling by a positive factor preserves containment (so a hit test is unit independent). -/
theorem contains_scale (k a b W H u v : Int) (hk : 0 < k) :
    (0 ≤ fx a u ∧ fx a u < W ∧ 0 ≤ fy b H v ∧ fy b H v < H) →
    (0 ≤ fx (k * a) (k * u) ∧ fx (k * a) (k * u) < k * W ∧
      0 ≤ fy (k * b) (k * H) (k * v) ∧ fy (k * b) (k * H) (k * v) < k * H) := by
  intro h
  rw [fx_scale, fy_scale]
  obtain ⟨h1, h2, h3, h4⟩ := h
  exact ⟨Int.mul_nonneg (Int.le_of_lt hk) h1, Int.mul_lt_mul_of_pos_left h2 hk,
    Int.mul_nonneg (Int.le_of_lt hk) h3, Int.mul_lt_mul_of_pos_left h4 hk⟩

end Coordinates
