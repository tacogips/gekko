/-
  Integer decisions of image_codec/container/plan.odin: output size, thumbnail edge and
  range checks. Naturals are unbounded; machine bounds are explicit hypotheses. Lean does
  NOT cover ImageIO, CoreGraphics, the framing scanners, pixel values or object lifetime.
  Only core Lean, nothing admitted.
-/
namespace Gekko.ImageCodec

/-- `range_ok`: `[at, at + n)` lies inside `len`, without forming `at + n`. -/
def rangeOk (len at_ n : Nat) : Bool := decide (at_ ≤ len ∧ n ≤ len - at_)

/-- `pixels_ok`: positive axes, axis limit, then the pixel limit by division. -/
def pixelsOk (w h maxAxis maxPixels : Nat) : Bool :=
  decide (0 < w ∧ 0 < h ∧ w ≤ maxAxis ∧ h ≤ maxAxis ∧ w ≤ maxPixels / h)

/-- `fit_box`: largest proportional size inside the box, floored, never enlarged. -/
def fitBox (w h bw bh : Nat) : Nat × Nat :=
  if w ≤ bw ∧ h ≤ bh then (w, h)
  else if bw * h ≤ bh * w then (bw, max 1 (h * bw / w))
  else (max 1 (w * bh / h), bh)

/-- `thumbnail_edge` for source `d × e` and target `w × h`. -/
def edge (d e w h : Nat) : Nat :=
  max 1 (min (max d e) (max ((min w d * max d e + d - 1) / d) ((min h e * max d e + e - 1) / e)))

theorem rangeOk_iff (len at_ n : Nat) : rangeOk len at_ n = true ↔ at_ + n ≤ len := by
  simp [rangeOk]; omega

theorem pixelsOk_iff (w h a p : Nat) :
    pixelsOk w h a p = true ↔ 0 < w ∧ 0 < h ∧ w ≤ a ∧ h ≤ a ∧ w * h ≤ p := by
  simp only [pixelsOk, decide_eq_true_eq]
  constructor
  · rintro ⟨hw, hh, h1, h2, h3⟩
    exact ⟨hw, hh, h1, h2, (Nat.le_div_iff_mul_le hh).mp h3⟩
  · rintro ⟨hw, hh, h1, h2, h3⟩
    exact ⟨hw, hh, h1, h2, (Nat.le_div_iff_mul_le hh).mpr h3⟩

/-- Under the 64 Mi pixel ceiling the byte count is at most 256 MiB. -/
theorem bytes_fit (w h a p : Nat) (hp : p ≤ 67108864) (ok : pixelsOk w h a p = true) :
    4 * (w * h) ≤ 268435456 := by
  have := ((pixelsOk_iff w h a p).mp ok).2.2.2.2
  omega

theorem fit_inside (w h bw bh : Nat) (hw : 0 < w) (hh : 0 < h) (hbw : 0 < bw) (hbh : 0 < bh) :
    0 < (fitBox w h bw bh).1 ∧ 0 < (fitBox w h bw bh).2 ∧
    (fitBox w h bw bh).1 ≤ bw ∧ (fitBox w h bw bh).2 ≤ bh ∧
    (fitBox w h bw bh).1 ≤ w ∧ (fitBox w h bw bh).2 ≤ h := by
  unfold fitBox
  split
  · rename_i c; exact ⟨hw, hh, c.1, c.2, Nat.le_refl _, Nat.le_refl _⟩
  · rename_i c
    split
    · rename_i l
      have wle : bw ≤ w := by
        apply Nat.le_of_not_lt; intro lt
        have h1 : bh * w < bh * bw := Nat.mul_lt_mul_of_pos_left lt hbh
        have h2 : bw * h < bw * bh := by rw [Nat.mul_comm bw bh]; omega
        have h3 : h < bh := Nat.lt_of_mul_lt_mul_left h2
        exact c ⟨by omega, by omega⟩
      have a1 : h * bw / w ≤ bh :=
        Nat.div_le_of_le_mul (by rw [Nat.mul_comm h bw, Nat.mul_comm w bh]; exact l)
      have a2 : h * bw / w ≤ h :=
        Nat.div_le_of_le_mul (by rw [Nat.mul_comm w h]; exact Nat.mul_le_mul_left h wle)
      exact ⟨hbw, by omega, Nat.le_refl _, by omega, wle, by omega⟩
    · rename_i l
      have hle : bh ≤ h := by
        apply Nat.le_of_not_lt; intro lt
        have h1 : bw * h < bw * bh := Nat.mul_lt_mul_of_pos_left lt hbw
        have h2 : bh * w < bh * bw := by rw [Nat.mul_comm bh bw]; omega
        have h3 : w < bw := Nat.lt_of_mul_lt_mul_left h2
        exact c ⟨by omega, by omega⟩
      have a1 : w * bh / h ≤ bw :=
        Nat.div_le_of_le_mul (by rw [Nat.mul_comm w bh, Nat.mul_comm h bw]; omega)
      have a2 : w * bh / h ≤ w :=
        Nat.div_le_of_le_mul (by rw [Nat.mul_comm h w]; exact Nat.mul_le_mul_left w hle)
      exact ⟨by omega, hbh, by omega, Nat.le_refl _, by omega, hle⟩

theorem ceilDiv_mul_ge (a d : Nat) (hd : 0 < d) : a ≤ d * ((a + d - 1) / d) := by
  have h := Nat.div_add_mod (a + d - 1) d
  have h2 := Nat.mod_lt (a + d - 1) hd
  omega

theorem ceilDiv_le (a d k : Nat) (hd : 0 < d) (hk : a ≤ d * k) : (a + d - 1) / d ≤ k := by
  apply Nat.le_of_not_lt
  intro hc
  have hlt : k + 1 ≤ (a + d - 1) / d := by omega
  have h1 : d * (k + 1) ≤ d * ((a + d - 1) / d) := Nat.mul_le_mul_left d hlt
  have h2 := Nat.div_add_mod (a + d - 1) d
  have h3 : d * (k + 1) = d * k + d := by rw [Nat.mul_add, Nat.mul_one]
  omega

theorem edge_bounds (d e w h : Nat) (_ : 0 < d) (_ : 0 < e) :
    1 ≤ edge d e w h ∧ edge d e w h ≤ max d e := by
  unfold edge; omega

/-- The requested edge is large enough for both target axes, capped at the source. -/
theorem edge_sufficient (d e w h : Nat) (hd : 0 < d) (he : 0 < e) :
    min w d * max d e ≤ edge d e w h * d ∧ min h e * max d e ≤ edge d e w h * e := by
  have a1 := ceilDiv_mul_ge (min w d * max d e) d hd
  have a2 := ceilDiv_mul_ge (min h e * max d e) e he
  have c1 := ceilDiv_le _ d _ hd (Nat.mul_le_mul_right (max d e) (Nat.min_le_right w d))
  have c2 := ceilDiv_le _ e _ he (Nat.mul_le_mul_right (max d e) (Nat.min_le_right h e))
  have g1 : (min w d * max d e + d - 1) / d ≤ edge d e w h := by unfold edge; omega
  have g2 : (min h e * max d e + e - 1) / e ≤ edge d e w h := by unfold edge; omega
  have p1 := Nat.mul_le_mul_right d g1
  have p2 := Nat.mul_le_mul_right e g2
  have m1 := Nat.mul_comm d ((min w d * max d e + d - 1) / d)
  have m2 := Nat.mul_comm e ((min h e * max d e + e - 1) / e)
  constructor <;> omega

/-- No smaller positive edge is enough. -/
theorem edge_least (d e w h k : Nat) (hd : 0 < d) (he : 0 < e) (hk : 0 < k)
    (k1 : min w d * max d e ≤ k * d) (k2 : min h e * max d e ≤ k * e) :
    edge d e w h ≤ k := by
  have c1 := Nat.mul_comm d k
  have c2 := Nat.mul_comm e k
  have r1 := ceilDiv_le (min w d * max d e) d k hd (by omega)
  have r2 := ceilDiv_le (min h e * max d e) e k he (by omega)
  unfold edge; omega

def bmpStride (w bpp : Nat) : Nat := (w * bpp + 31) / 32 * 4

theorem bmp_stride_alignment (w bpp : Nat) : bmpStride w bpp % 4 = 0 := by
  simp [bmpStride]

theorem bmp_stride_bounds (w bpp : Nat) :
    w * bpp ≤ 8 * bmpStride w bpp ∧ 8 * bmpStride w bpp < w * bpp + 32 := by
  unfold bmpStride
  have h := Nat.div_add_mod (w * bpp + 31) 32
  have r := Nat.mod_lt (w * bpp + 31) (by decide : 0 < 32)
  omega

theorem bmp_pixel_bytes_fit (w bpp h : Nat) (hw : w < 2^31) (hb : bpp ≤ 32)
    (hh : h ≤ 2^31) : bmpStride w bpp * h < 2^64 := by
  have prod := Nat.mul_le_mul (show w ≤ 2147483647 by omega) hb
  have stride : bmpStride w bpp ≤ 8589934588 := by unfold bmpStride; omega
  have bytes := Nat.mul_le_mul stride hh
  exact Nat.lt_of_le_of_lt bytes (by decide)

end Gekko.ImageCodec
