/-
  Limits of pictures and patterns in image_codec/svg/markup: `mul_within`, the number of tiles
  along one axis, and the size of strict base64. Lean covers whole numbers only: not the f64
  extents of the caller, the reader, AppKit or pixels. Only core Lean, nothing admitted.
-/
namespace Gekko.Svg.Picture

/-- `mul_within`: multiplies without forming a product above the cap. -/
def mulWithin (cap a b : Nat) : Option Nat :=
  if b = 0 then some 0 else if a ≤ cap / b then some (a * b) else none

theorem mulWithin_eq (cap a b n : Nat) : mulWithin cap a b = some n ↔ n = a * b ∧ a * b ≤ cap := by
  unfold mulWithin
  split
  · subst b; simp [eq_comm]
  · rename_i h
    have hb : 0 < b := Nat.pos_of_ne_zero h
    split
    · rename_i le
      have := (Nat.le_div_iff_mul_le hb).mp le
      simp [eq_comm, this]
    · rename_i gt
      simp only [reduceCtorEq, false_iff, not_and]
      intro _ le
      exact gt ((Nat.le_div_iff_mul_le hb).mpr le)

/-- `tiles_along`: how many tiles of size `t` an extent `l` is charged for. -/
def tilesAlong (l t : Nat) : Nat := l / t + 2

/-- Tile `k` covers `[k*t, (k+1)*t)`; it meets `[a, a+l)`. -/
def Meets (a l t k : Nat) : Prop := k * t < a + l ∧ a < (k + 1) * t

/-- Wherever the extent starts, the tiles that meet it are no more than the charge. -/
theorem tiles_covered (a l t i j : Nat) (ht : 0 < t) (hi : Meets a l t i) (hj : Meets a l t j) :
    j + 1 - i ≤ tilesAlong l t := by
  unfold Meets at hi hj
  unfold tilesAlong
  by_cases h : j ≤ i + 1
  · generalize l / t = q
    omega
  · obtain ⟨d, rfl⟩ : ∃ d, j = i + 1 + d := ⟨j - (i + 1), by omega⟩
    have e : (i + 1 + d) * t = (i + 1) * t + d * t := Nat.add_mul _ _ _
    have : d * t ≤ l := by omega
    have := (Nat.le_div_iff_mul_le ht).mpr this
    omega

/-- The charge of one painted shape: tiles across times tiles down times elements in a tile. -/
def charge (cap w h tw th elements : Nat) : Option Nat :=
  (mulWithin cap (tilesAlong w tw) (tilesAlong h th)).bind fun n => mulWithin cap n elements

theorem charge_eq (cap w h tw th e n : Nat) (he : 0 < e) :
    charge cap w h tw th e = some n ↔
      n = tilesAlong w tw * tilesAlong h th * e ∧ tilesAlong w tw * tilesAlong h th * e ≤ cap := by
  simp only [charge, Option.bind_eq_some_iff, mulWithin_eq]
  constructor
  · rintro ⟨m, ⟨rfl, _⟩, rfl, h⟩; exact ⟨rfl, h⟩
  · rintro ⟨rfl, h⟩
    exact ⟨_, ⟨rfl, Nat.le_trans (Nat.le_mul_of_pos_right _ he) h⟩, rfl, h⟩

/-- `decoded_size` for `chars` characters, `pads` of them `=`. -/
def decodedSize (chars pads : Nat) : Option Nat :=
  if chars % 4 = 0 ∧ 0 < chars ∧ pads ≤ 2 then some (chars / 4 * 3 - pads) else none

/-- Encoding `n` bytes writes whole groups with the padding that `decodedSize` undoes. -/
theorem decodedSize_encoded (n : Nat) (h : 0 < n) :
    decodedSize ((n + 2) / 3 * 4) ((3 - n % 3) % 3) = some n := by
  unfold decodedSize
  rw [ite_eq_left (by omega)]
  congr 1
  omega

/-- The output never needs more room than three quarters of the text. -/
theorem decodedSize_le (chars pads n : Nat) (h : decodedSize chars pads = some n) :
    0 < n ∧ n ≤ chars / 4 * 3 := by
  unfold decodedSize at h
  split at h
  · simp at h; omega
  · simp at h

end Gekko.Svg.Picture
