/-
  Independent mathematical specification, audited Lean 4 proofs, and canonical TSV vector emitter
  for the bounded linear staging Copy optimization in pixel_buffer/decisions/staging.odin.

  Proves all 10 required theorems using only standard Lean axioms (propext, Classical.choice,
  Quot.sound), with zero sorry, admit, axiom, or native_decide:
    1. plan_invalid_none
    2. plan_linear_bounds
    3. plan_row_safety
    4. plan_contiguous_equiv
    5. plan_fallback_total
    6. prepare_progress
    7. step_preserves_well_formed
    8. no_live_overwrite_or_evict
    9. conservation_and_rollback
   10. trace_preservation

  Scope boundary: proves the pure decision model and arithmetic. Odin compilation, CoreVideo/Metal
  observations, actual mem.copy execution, and GPU sampling are verified by vectors, replay,
  native validation tests, and mutations.
-/
set_option maxHeartbeats 1600000

namespace Gekko.PixelBuffer.Optimization

abbrev maxSlots : Nat := 16
abbrev maxAxis : Nat := 16384
abbrev copyPitchLimit : Nat := 65536
abbrev copyIdleMaxBytes : Nat := 67108864 -- 64 * 1024 * 1024
abbrev maxU64 : Nat := 18446744073709551615
abbrev maxI64 : Nat := 9223372036854775807

/-! ## Staging Planner -/

structure StagingPlan where
  kind : Nat         -- 0 None, 1 Linear, 2 Tiled
  width : Nat
  height : Nat
  rowBytes : Nat
  dstPitch : Nat
  backingBytes : Nat
  contiguous : Bool
  deriving DecidableEq, Repr

def zeroPlan : StagingPlan := ⟨0, 0, 0, 0, 0, 0, false⟩

def isPow2Align (a : Nat) : Bool :=
  a == 4 || a == 8 || a == 16 || a == 32 || a == 64 || a == 128 || a == 256 ||
  a == 512 || a == 1024 || a == 2048 || a == 4096 || a == 8192 ||
  a == 16384 || a == 32768 || a == 65536

def alignPitch (row align : Nat) : Nat :=
  ((row + align - 1) / align) * align

def planCopyStaging (w h srcPitch unified linearAlign maxBufferLen forceTiled : Nat) : StagingPlan :=
  if w < 1 ∨ w > maxAxis ∨ h < 1 ∨ h > maxAxis then zeroPlan
  else if srcPitch < 4 * w ∨ srcPitch > copyPitchLimit ∨ srcPitch % 4 ≠ 0 then zeroPlan
  else if forceTiled = 0 ∧ unified ≠ 0 ∧ isPow2Align linearAlign = true then
    if 4 * w ≤ alignPitch (4 * w) linearAlign ∧
       alignPitch (4 * w) linearAlign ≤ copyPitchLimit ∧
       alignPitch (4 * w) linearAlign * h ≤ maxBufferLen then
      ⟨1, w, h, 4 * w,
       alignPitch (4 * w) linearAlign,
       alignPitch (4 * w) linearAlign * h,
       decide (srcPitch = 4 * w ∧ alignPitch (4 * w) linearAlign = 4 * w)⟩
    else
      ⟨2, w, h, 4 * w, 4 * w, (4 * w) * h, false⟩
  else
    ⟨2, w, h, 4 * w, 4 * w, (4 * w) * h, false⟩

def validCopyGeom (w h srcPitch : Nat) : Prop :=
  1 ≤ w ∧ w ≤ maxAxis ∧ 1 ≤ h ∧ h ≤ maxAxis ∧
  4 * w ≤ srcPitch ∧ srcPitch ≤ copyPitchLimit ∧ srcPitch % 4 = 0

def validPlan (p : StagingPlan) : Prop :=
  1 ≤ p.width ∧ p.width ≤ maxAxis ∧ 1 ≤ p.height ∧ p.height ≤ maxAxis ∧
  p.rowBytes = 4 * p.width ∧
  ((p.kind = 1 ∧ p.rowBytes ≤ p.dstPitch ∧ p.dstPitch ≤ copyPitchLimit ∧
    p.dstPitch % 4 = 0 ∧ p.backingBytes = p.dstPitch * p.height) ∨
   (p.kind = 2 ∧ p.dstPitch = p.rowBytes ∧ p.backingBytes = p.rowBytes * p.height ∧
    p.contiguous = false))

def validPlanBool (p : StagingPlan) : Bool :=
  if p.width < 1 || p.width > maxAxis || p.height < 1 || p.height > maxAxis then false
  else if p.rowBytes != 4 * p.width then false
  else if p.kind == 1 then
    p.dstPitch >= 4 * p.width && p.dstPitch <= copyPitchLimit && p.dstPitch % 4 == 0 &&
    p.backingBytes == p.dstPitch * p.height
  else if p.kind == 2 then
    p.dstPitch == 4 * p.width && p.backingBytes == (4 * p.width) * p.height && !p.contiguous
  else false

theorem validPlanBool_iff (p : StagingPlan) : validPlanBool p = true ↔ validPlan p := by
  unfold validPlanBool validPlan
  split
  · rename_i h1
    simp only [Bool.or_eq_true, decide_eq_true_eq] at h1
    constructor
    · intro h; simp at h
    · intro h; omega
  · rename_i h1
    simp only [Bool.or_eq_true, decide_eq_true_eq, not_or] at h1
    split
    · rename_i h2
      have hne : p.rowBytes ≠ 4 * p.width := by simpa using h2
      constructor
      · intro h; simp at h
      · intro h; omega
    · rename_i h2
      have hr : p.rowBytes = 4 * p.width := by simpa using h2
      split
      · rename_i hk1
        have hk1' : p.kind = 1 := by simpa using hk1
        simp only [Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq]
        constructor
        · intro ⟨⟨⟨ha, hb⟩, hc⟩, hd⟩
          exact ⟨by omega, by omega, by omega, by omega, hr, Or.inl ⟨hk1', by omega, hb, hc, hd⟩⟩
        · intro ⟨_, _, _, _, _, hor⟩
          rcases hor with ⟨_, ha, hb, hc, hd⟩ | ⟨h2k, _⟩
          · exact ⟨⟨⟨by omega, hb⟩, hc⟩, hd⟩
          · omega
      · rename_i hk1
        have hk1' : p.kind ≠ 1 := by simpa using hk1
        split
        · rename_i hk2
          have hk2' : p.kind = 2 := by simpa using hk2
          simp only [Bool.and_eq_true, beq_iff_eq, Bool.not_eq_true']
          constructor
          · intro ⟨⟨ha, hb⟩, hc⟩
            exact ⟨by omega, by omega, by omega, by omega, hr, Or.inr ⟨hk2', by omega, by rw [hr]; exact hb, hc⟩⟩
          · intro ⟨_, _, _, _, _, hor⟩
            rcases hor with ⟨h1k, _⟩ | ⟨_, ha, hb, hc⟩
            · omega
            · exact ⟨⟨by omega, by rw [← hr]; exact hb⟩, hc⟩
        · rename_i hk2
          have hk2' : p.kind ≠ 2 := by simpa using hk2
          constructor
          · intro h; simp at h
          · intro ⟨_, _, _, _, _, hor⟩
            rcases hor with ⟨h1k, _⟩ | ⟨h2k, _⟩ <;> omega

theorem isPow2Align_props (a : Nat) (h : isPow2Align a = true) :
    4 ≤ a ∧ a ≤ copyPitchLimit ∧ a % 4 = 0 ∧ copyPitchLimit % a = 0 ∧ (∃ k, 2 ≤ k ∧ k ≤ 16 ∧ a = 2 ^ k) := by
  unfold isPow2Align at h
  simp only [Bool.or_eq_true, beq_iff_eq] at h
  rcases h with ((((((((((((((rfl | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl) | rfl)
  · exact ⟨by decide, by decide, rfl, rfl, ⟨2, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨3, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨4, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨5, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨6, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨7, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨8, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨9, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨10, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨11, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨12, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨13, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨14, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨15, by decide, by decide, rfl⟩⟩
  · exact ⟨by decide, by decide, rfl, rfl, ⟨16, by decide, by decide, rfl⟩⟩

theorem isPow2Align_ceil_le (row a : Nat) (hr : row ≤ copyPitchLimit) (ha : isPow2Align a = true) :
    row ≤ ((row + a - 1) / a) * a ∧ ((row + a - 1) / a) * a ≤ copyPitchLimit := by
  have ⟨h4, _, _, hdiv, _⟩ := isPow2Align_props a ha
  have hpos : 0 < a := by omega
  constructor
  · have hdm := Nat.div_add_mod (row + a - 1) a
    have hlt := Nat.mod_lt (row + a - 1) hpos
    rw [Nat.mul_comm] at hdm
    omega
  · have hdm := Nat.div_add_mod copyPitchLimit a
    rw [hdiv, Nat.add_zero, Nat.mul_comm] at hdm
    have hlt : row + a - 1 < (copyPitchLimit / a + 1) * a := by
      rw [Nat.add_mul, Nat.one_mul, hdm]; omega
    have hq_lt : (row + a - 1) / a < copyPitchLimit / a + 1 :=
      Nat.div_lt_of_lt_mul (by rw [Nat.mul_comm]; exact hlt)
    have hq_le : (row + a - 1) / a ≤ copyPitchLimit / a := by omega
    calc ((row + a - 1) / a) * a ≤ (copyPitchLimit / a) * a := Nat.mul_le_mul_right a hq_le
      _ = copyPitchLimit := hdm

/-- Theorem 1: Invalid Copy inputs always return the exact zero StagingPlan (kind = 0). -/
theorem plan_invalid_none (w h srcPitch unified linearAlign maxBufferLen forceTiled : Nat)
    (hbad : w < 1 ∨ w > maxAxis ∨ h < 1 ∨ h > maxAxis ∨
            srcPitch < 4 * w ∨ srcPitch > copyPitchLimit ∨ srcPitch % 4 ≠ 0) :
    planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled = zeroPlan := by
  unfold planCopyStaging
  split
  · rfl
  · rename_i h1
    split
    · rfl
    · rename_i h2; omega

/-- Theorem 2: Whenever planCopyStaging returns Linear (kind = 1), geometry, power-of-two
    alignment, destination pitch divisibility, and overflow-free backing bounds all hold. -/
theorem plan_linear_bounds (w h srcPitch unified linearAlign maxBufferLen forceTiled : Nat)
    (hlin : (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).kind = 1) :
    let p := planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled
    validCopyGeom w h srcPitch ∧
    isPow2Align linearAlign = true ∧
    4 * w ≤ p.dstPitch ∧ p.dstPitch ≤ copyPitchLimit ∧
    p.dstPitch % linearAlign = 0 ∧ p.dstPitch % 4 = 0 ∧
    p.dstPitch = ((4 * w + linearAlign - 1) / linearAlign) * linearAlign ∧
    p.backingBytes = p.dstPitch * h ∧
    p.backingBytes ≤ maxBufferLen ∧
    p.backingBytes ≤ 2 ^ 30 ∧
    p.backingBytes < maxI64 := by
  dsimp only
  unfold planCopyStaging at hlin ⊢
  split at hlin
  · simp [zeroPlan] at hlin
  · rename_i haxes
    rw [ite_eq_right_iff.mpr (fun hc => absurd hc haxes)]
    split at hlin
    · simp [zeroPlan] at hlin
    · rename_i hpitch
      rw [ite_eq_right_iff.mpr (fun hc => absurd hc hpitch)]
      split at hlin
      · rename_i hcfg
        rw [ite_eq_left_iff.mpr (fun hc => absurd hcfg hc)]
        split at hlin
        · rename_i hfit
          rw [ite_eq_left_iff.mpr (fun hc => absurd hfit hc)]
          dsimp only
          have hap : alignPitch (4 * w) linearAlign = ((4 * w + linearAlign - 1) / linearAlign) * linearAlign := rfl
          have ha := isPow2Align_props linearAlign hcfg.2.2
          have hdiv_align : (alignPitch (4 * w) linearAlign) % linearAlign = 0 := by
            rw [hap]; exact Nat.mul_mod_left _ _
          have hdiv4 : (alignPitch (4 * w) linearAlign) % 4 = 0 := by
            rw [hap, Nat.mul_mod, ha.2.2.1, Nat.mul_zero, Nat.zero_mod]
          have hceil := isPow2Align_ceil_le (4 * w) linearAlign (by dsimp only [maxAxis, copyPitchLimit] at *; omega) hcfg.2.2
          have hmul_le : alignPitch (4 * w) linearAlign * h ≤ copyPitchLimit * maxAxis :=
            Nat.mul_le_mul hfit.2.1 (by omega)
          have h230 : copyPitchLimit * maxAxis ≤ 2 ^ 30 := by dsimp only [copyPitchLimit, maxAxis]; omega
          have hlt64 : 2 ^ 30 < maxI64 := by dsimp only [maxI64]; omega
          refine ⟨⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩,
                  hcfg.2.2, by rw [hap]; exact hceil.1, hfit.2.1, hdiv_align, hdiv4, hap, rfl, hfit.2.2,
                  Nat.le_trans hmul_le h230,
                  Nat.lt_of_le_of_lt (Nat.le_trans hmul_le h230) hlt64⟩
        · simp at hlin
      · simp at hlin

/-- Helper: Any non-None plan produced by planCopyStaging satisfies validPlan and validCopyGeom. -/
theorem plan_non_none_valid (w h srcPitch unified linearAlign maxBufferLen forceTiled : Nat)
    (hok : (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).kind ≠ 0) :
    let p := planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled
    validCopyGeom w h srcPitch ∧ validPlan p ∧
    p.width = w ∧ p.height = h ∧ p.rowBytes = 4 * w := by
  dsimp only
  unfold planCopyStaging at hok ⊢
  split at hok
  · simp [zeroPlan] at hok
  · rename_i haxes
    rw [ite_eq_right_iff.mpr (fun hc => absurd hc haxes)]
    split at hok
    · simp [zeroPlan] at hok
    · rename_i hpitch
      rw [ite_eq_right_iff.mpr (fun hc => absurd hc hpitch)]
      split at hok
      · rename_i hcfg
        rw [ite_eq_left_iff.mpr (fun hc => absurd hcfg hc)]
        split at hok
        · rename_i hfit
          rw [ite_eq_left_iff.mpr (fun hc => absurd hfit hc)]
          dsimp only
          have hap : alignPitch (4 * w) linearAlign = ((4 * w + linearAlign - 1) / linearAlign) * linearAlign := rfl
          have ha := isPow2Align_props linearAlign hcfg.2.2
          have hdiv4 : (alignPitch (4 * w) linearAlign) % 4 = 0 := by
            rw [hap, Nat.mul_mod, ha.2.2.1, Nat.mul_zero, Nat.zero_mod]
          refine ⟨⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩,
                  ?_, rfl, rfl, rfl⟩
          unfold validPlan; dsimp only
          exact ⟨by omega, by omega, by omega, by omega, rfl, Or.inl ⟨rfl, hfit.1, hfit.2.1, hdiv4, rfl⟩⟩
        · rename_i hnfit
          rw [ite_eq_right_iff.mpr (fun hc => absurd hc hnfit)]
          dsimp only
          refine ⟨⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩,
                  ?_, rfl, rfl, rfl⟩
          unfold validPlan; dsimp only
          exact ⟨by omega, by omega, by omega, by omega, rfl, Or.inr ⟨rfl, rfl, rfl, rfl⟩⟩
      · rename_i hncfg
        rw [ite_eq_right_iff.mpr (fun hc => absurd hc hncfg)]
        dsimp only
        refine ⟨⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩,
                ?_, rfl, rfl, rfl⟩
        unfold validPlan; dsimp only
        exact ⟨by omega, by omega, by omega, by omega, rfl, Or.inr ⟨rfl, rfl, rfl, rfl⟩⟩

/-- Theorem 3: For every valid Copy layout (kind ≠ 0), every row y < h reads strictly inside
    [0, span) ⊆ [0, dataSize) (never reading final row padding), writes strictly inside
    [0, backingBytes), and distinct rows write disjoint destination intervals. -/
theorem plan_row_safety (w h srcPitch unified linearAlign maxBufferLen forceTiled dataSize : Nat)
    (hok : (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).kind ≠ 0)
    (hspan : (h - 1) * srcPitch + 4 * w ≤ dataSize) :
    let p := planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled
    (∀ y, y < h →
      y * srcPitch + p.rowBytes ≤ (h - 1) * srcPitch + 4 * w ∧
      (h - 1) * srcPitch + 4 * w ≤ dataSize ∧
      y * p.dstPitch + p.rowBytes ≤ p.backingBytes) ∧
    (∀ y1 y2, y1 < h → y2 < h → y1 < y2 →
      y1 * p.dstPitch + p.rowBytes ≤ y2 * p.dstPitch) := by
  have h := plan_non_none_valid w h srcPitch unified linearAlign maxBufferLen forceTiled hok
  dsimp only at h ⊢
  obtain ⟨_, hvp, _, hh, hr⟩ := h
  have hdst_ge : (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).rowBytes ≤
                 (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch := by
    rcases hvp.2.2.2.2.2 with h1 | h2
    · exact h1.2.1
    · omega
  have hback : (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).backingBytes =
               (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch * h := by
    rcases hvp.2.2.2.2.2 with h1 | h2
    · rw [h1.2.2.2.2, hh]
    · rw [h2.2.2.1, h2.2.1, hh]
  constructor
  · intro y hy
    have hysrc : y * srcPitch ≤ (h - 1) * srcPitch := Nat.mul_le_mul_right srcPitch (by omega)
    have hstep : y * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch +
                 (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch =
                 (y + 1) * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch := by
      rw [Nat.add_mul, Nat.one_mul]
    have hmul : (y + 1) * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch ≤
                h * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch :=
      Nat.mul_le_mul_right _ (by omega)
    have hcomm : h * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch =
                 (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch * h :=
      Nat.mul_comm _ _
    refine ⟨by omega, hspan, ?_⟩
    rw [hback]
    omega
  · intro y1 y2 _ _ hlt
    have hstep : y1 * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch +
                 (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch =
                 (y1 + 1) * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch := by
      rw [Nat.add_mul, Nat.one_mul]
    have hmul : (y1 + 1) * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch ≤
                y2 * (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).dstPitch :=
      Nat.mul_le_mul_right _ (by omega)
    omega

/-- Theorem 4: Whenever contiguous = true, the single interval [0, row * h) covers the exact
    union of per-row source and destination ranges for 0 ≤ y < h. -/
theorem plan_contiguous_equiv (w h srcPitch unified linearAlign maxBufferLen forceTiled : Nat)
    (hc : (planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled).contiguous = true) :
    let p := planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled
    p.kind = 1 ∧ srcPitch = p.rowBytes ∧ p.dstPitch = p.rowBytes ∧
    p.backingBytes = p.rowBytes * h ∧
    (∀ y x, y < h → x < p.rowBytes →
      y * srcPitch + x < p.rowBytes * h ∧ y * p.dstPitch + x = y * srcPitch + x) ∧
    (∀ off, off < p.rowBytes * h →
      ∃ y x, y < h ∧ x < p.rowBytes ∧ off = y * srcPitch + x ∧ off = y * p.dstPitch + x) := by
  dsimp only
  unfold planCopyStaging at hc ⊢
  split at hc
  · simp [zeroPlan] at hc
  · rename_i haxes
    rw [ite_eq_right_iff.mpr (fun h0 => absurd h0 haxes)]
    split at hc
    · simp [zeroPlan] at hc
    · rename_i hpitch
      rw [ite_eq_right_iff.mpr (fun h0 => absurd h0 hpitch)]
      split at hc
      · rename_i hcfg
        rw [ite_eq_left_iff.mpr (fun h0 => absurd hcfg h0)]
        split at hc
        · rename_i hfit
          rw [ite_eq_left_iff.mpr (fun h0 => absurd hfit h0)]
          dsimp only at hc ⊢
          have hpair : srcPitch = 4 * w ∧ alignPitch (4 * w) linearAlign = 4 * w := by
            simpa using hc
          have hrow_pos : 0 < 4 * w := by omega
          refine ⟨rfl, hpair.1, hpair.2, by rw [hpair.2], ?_, ?_⟩
          · intro y x hy hx
            rw [hpair.1, hpair.2]
            have h1 : (y + 1) * (4 * w) ≤ h * (4 * w) := Nat.mul_le_mul_right (4 * w) (by omega)
            have h2 : y * (4 * w) + 4 * w = (y + 1) * (4 * w) := by rw [Nat.add_mul, Nat.one_mul]
            have h3 : h * (4 * w) = 4 * w * h := Nat.mul_comm h (4 * w)
            exact ⟨by omega, rfl⟩
          · intro off hoff
            refine ⟨off / (4 * w), off % (4 * w), ?_, Nat.mod_lt off hrow_pos, ?_, ?_⟩
            · exact Nat.div_lt_of_lt_mul hoff
            · rw [hpair.1, Nat.mul_comm]
              exact (Nat.div_add_mod off (4 * w)).symm
            · rw [hpair.2, Nat.mul_comm]
              exact (Nat.div_add_mod off (4 * w)).symm
        · simp at hc
      · simp at hc

/-- Theorem 5: For valid Copy geometry, non-unified devices, invalid alignments,
    backing > maxBufferLen, or forceTiled always select Tiled (kind = 2) and never Linear/None. -/
theorem plan_fallback_total (w h srcPitch unified linearAlign maxBufferLen forceTiled : Nat)
    (hgeom : validCopyGeom w h srcPitch)
    (hfb : unified = 0 ∨ isPow2Align linearAlign = false ∨
           (((4 * w + linearAlign - 1) / linearAlign) * linearAlign) * h > maxBufferLen ∨
           forceTiled ≠ 0) :
    let p := planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled
    p.kind = 2 ∧ p.dstPitch = 4 * w ∧ p.backingBytes = 4 * w * h ∧ p.contiguous = false := by
  rcases hgeom with ⟨hw1, hw2, hh1, hh2, hp1, hp2, hp4⟩
  dsimp only
  unfold planCopyStaging
  have h1 : ¬ (w < 1 ∨ w > maxAxis ∨ h < 1 ∨ h > maxAxis) := by omega
  have h2 : ¬ (srcPitch < 4 * w ∨ srcPitch > copyPitchLimit ∨ srcPitch % 4 ≠ 0) := by omega
  rw [ite_eq_right_iff.mpr (fun hc => absurd hc h1)]
  rw [ite_eq_right_iff.mpr (fun hc => absurd hc h2)]
  split
  · rename_i hcfg
    have hbig : (((4 * w + linearAlign - 1) / linearAlign) * linearAlign) * h > maxBufferLen := by
      rcases hfb with hu | ha | hb | hf
      · exact absurd hu hcfg.2.1
      · rw [ha] at hcfg; simp at hcfg
      · exact hb
      · exact absurd hcfg.1 hf
    have hnfit : ¬ (4 * w ≤ alignPitch (4 * w) linearAlign ∧
                    alignPitch (4 * w) linearAlign ≤ copyPitchLimit ∧
                    alignPitch (4 * w) linearAlign * h ≤ maxBufferLen) := by
      unfold alignPitch; omega
    rw [ite_eq_right_iff.mpr (fun hc => absurd hc hnfit)]
    exact ⟨rfl, rfl, rfl, rfl⟩
  · exact ⟨rfl, rfl, rfl, rfl⟩

/-! ## Bounded Retirement-Gated Staging State Machine -/

structure StagingEntry where
  phase : Nat        -- 0 Empty, 1 Idle, 2 In_Use
  kind : Nat         -- 0 None, 1 Linear, 2 Tiled
  width : Nat
  height : Nat
  dstPitch : Nat
  backingBytes : Nat
  ownerSlot : Nat
  ownerGen : Nat
  lastUsedSeq : Nat
  deriving DecidableEq, Repr

def emptyEntry : StagingEntry := ⟨0, 0, 0, 0, 0, 0, 0, 0, 0⟩

structure StagingState where
  capacity : Nat
  nextSeq : Nat
  inUseCount : Nat
  idleCount : Nat
  idleBytes : Nat
  liveBytes : Nat
  highWaterEntries : Nat
  highWaterBytes : Nat
  entries : Nat → StagingEntry

def emptyStagingState : StagingState :=
  ⟨0, 0, 0, 0, 0, 0, 0, 0, fun _ => emptyEntry⟩

structure StagingPrep where
  mode : Nat       -- 0 Unavailable, 1 Hit, 2 Alloc_Empty, 3 Alloc_Evict
  index : Nat
  evictBytes : Nat
  deriving DecidableEq, Repr

structure StagingEffects where
  allocated : Nat := 0
  released : Nat := 0
  reused : Nat := 0
  evicted : Nat := 0
  parked : Nat := 0
  allocatedBytes : Nat := 0
  releasedBytes : Nat := 0
  releaseMask : Nat := 0
  deriving DecidableEq, Repr

def zeroFx : StagingEffects := {}

def addStagingFx (a b : StagingEffects) : StagingEffects :=
  { allocated := a.allocated + b.allocated
    released := a.released + b.released
    reused := a.reused + b.reused
    evicted := a.evicted + b.evicted
    parked := a.parked + b.parked
    allocatedBytes := a.allocatedBytes + b.allocatedBytes
    releasedBytes := a.releasedBytes + b.releasedBytes
    releaseMask := a.releaseMask ||| b.releaseMask }

def validCapacity (c : Nat) : Bool := 1 ≤ c && c ≤ maxSlots

def setEntry (f : Nat → StagingEntry) (idx : Nat) (v : StagingEntry) : Nat → StagingEntry :=
  fun i => if i = idx then v else f i

def stagingOpen (capacity : Nat) : StagingState :=
  if validCapacity capacity then
    { emptyStagingState with capacity := capacity }
  else
    emptyStagingState

def matchesPlan (e : StagingEntry) (p : StagingPlan) : Bool :=
  e.phase == 1 && e.kind == p.kind && e.width == p.width && e.height == p.height && e.dstPitch == p.dstPitch

/-- Scan 0..<n left-to-right for MRU matching Idle entry (lowest index tie-break). -/
def scanHitLoop (entries : Nat → StagingEntry) (p : StagingPlan) (i rem : Nat) (best : Option (Nat × Nat)) : Option (Nat × Nat) :=
  match rem with
  | 0 => best
  | rem' + 1 =>
    let e := entries i
    let best' :=
      if matchesPlan e p then
        match best with
        | none => some (i, e.lastUsedSeq)
        | some (_, bseq) => if e.lastUsedSeq > bseq then some (i, e.lastUsedSeq) else best
      else best
    scanHitLoop entries p (i + 1) rem' best'

/-- Scan 0..<n left-to-right for lowest Empty entry. -/
def scanEmptyLoop (entries : Nat → StagingEntry) (i rem : Nat) : Option Nat :=
  match rem with
  | 0 => none
  | rem' + 1 =>
    if (entries i).phase == 0 then some i
    else scanEmptyLoop entries (i + 1) rem'

/-- Scan 0..<n left-to-right for LRU Idle entry (lowest index tie-break). -/
def scanLruIdleLoop (entries : Nat → StagingEntry) (i rem : Nat) (best : Option (Nat × Nat)) : Option (Nat × Nat) :=
  match rem with
  | 0 => best
  | rem' + 1 =>
    let e := entries i
    let best' :=
      if e.phase == 1 then
        match best with
        | none => some (i, e.lastUsedSeq)
        | some (_, bseq) => if e.lastUsedSeq < bseq then some (i, e.lastUsedSeq) else best
      else best
    scanLruIdleLoop entries (i + 1) rem' best'

def stagingPrepare (st : StagingState) (p : StagingPlan) : StagingPrep :=
  if !validCapacity st.capacity || !validPlanBool p then ⟨0, 0, 0⟩
  else
    match scanHitLoop st.entries p 0 st.capacity none with
    | some (idx, _) => ⟨1, idx, 0⟩
    | none =>
      match scanEmptyLoop st.entries 0 st.capacity with
      | some idx => ⟨2, idx, 0⟩
      | none =>
        match scanLruIdleLoop st.entries 0 st.capacity none with
        | some (idx, _) => ⟨3, idx, (st.entries idx).backingBytes⟩
        | none => ⟨0, 0, 0⟩

def stagingEvictForMiss (st : StagingState) (prep : StagingPrep) : StagingState × StagingEffects :=
  if !validCapacity st.capacity || prep.mode != 3 || prep.index >= st.capacity then (st, zeroFx)
  else
    let e := st.entries prep.index
    if e.phase != 1 then (st, zeroFx)
    else
      let b := e.backingBytes
      let st' : StagingState :=
        { st with
          idleCount := st.idleCount - 1
          idleBytes := st.idleBytes - b
          liveBytes := st.liveBytes - b
          entries := setEntry st.entries prep.index emptyEntry }
      (st', { released := 1, evicted := 1, releasedBytes := b, releaseMask := 1 <<< prep.index })

def hasOwnerSlotLoop (entries : Nat → StagingEntry) (slot i rem : Nat) : Bool :=
  match rem with
  | 0 => false
  | rem' + 1 =>
    let e := entries i
    if e.phase == 2 && e.ownerSlot == slot then true
    else hasOwnerSlotLoop entries slot (i + 1) rem'

def stagingCommit (st : StagingState) (prep : StagingPrep) (p : StagingPlan) (slot gen : Nat) : StagingState × StagingEffects :=
  if !validCapacity st.capacity || !validPlanBool p || prep.index >= st.capacity ||
     slot >= st.capacity || gen == 0 || hasOwnerSlotLoop st.entries slot 0 st.capacity then
    (st, zeroFx)
  else
    let e := st.entries prep.index
    if prep.mode == 1 then
      if e.phase != 1 || e.kind != p.kind || e.width != p.width || e.height != p.height ||
         e.dstPitch != p.dstPitch || e.backingBytes != p.backingBytes then
        (st, zeroFx)
      else
        let e' : StagingEntry := { e with phase := 2, ownerSlot := slot, ownerGen := gen }
        let st' : StagingState :=
          { st with
            idleCount := st.idleCount - 1
            inUseCount := st.inUseCount + 1
            idleBytes := st.idleBytes - e.backingBytes
            entries := setEntry st.entries prep.index e' }
        (st', { reused := 1 })
    else if prep.mode == 2 || prep.mode == 3 then
      if e.phase != 0 then (st, zeroFx)
      else
        let e' : StagingEntry := ⟨2, p.kind, p.width, p.height, p.dstPitch, p.backingBytes, slot, gen, 0⟩
        let newInUse := st.inUseCount + 1
        let newLive := st.liveBytes + p.backingBytes
        let st' : StagingState :=
          { st with
            inUseCount := newInUse
            liveBytes := newLive
            highWaterEntries := max st.highWaterEntries (newInUse + st.idleCount)
            highWaterBytes := max st.highWaterBytes newLive
            entries := setEntry st.entries prep.index e' }
        (st', { allocated := 1, allocatedBytes := p.backingBytes })
    else
      (st, zeroFx)

def stagingAbort (st : StagingState) (prep : StagingPrep) (allocatedFresh invalidReused : Bool) (p : StagingPlan) :
    StagingState × StagingEffects :=
  if !validCapacity st.capacity || prep.index >= st.capacity || (allocatedFresh && invalidReused) then
    (st, zeroFx)
  else if allocatedFresh then
    if (prep.mode != 2 && prep.mode != 3) || (st.entries prep.index).phase != 0 || !validPlanBool p then
      (st, zeroFx)
    else
      (st, { allocated := 1, released := 1, allocatedBytes := p.backingBytes, releasedBytes := p.backingBytes, releaseMask := 0 })
  else if invalidReused then
    if prep.mode != 1 || (st.entries prep.index).phase != 1 then
      (st, zeroFx)
    else
      let b := (st.entries prep.index).backingBytes
      let st' : StagingState :=
        { st with
          idleCount := st.idleCount - 1
          idleBytes := st.idleBytes - b
          liveBytes := st.liveBytes - b
          entries := setEntry st.entries prep.index emptyEntry }
      (st', { released := 1, releasedBytes := b, releaseMask := 1 <<< prep.index })
  else
    (st, zeroFx)

/-- Bounded eviction loop for stagingRetire (structural termination on fuel = capacity). -/
def retireEvictLoop (fuel : Nat) (st : StagingState) (bytes : Nat) (fx : StagingEffects) : StagingState × StagingEffects :=
  match fuel with
  | 0 => (st, fx)
  | fuel' + 1 =>
    if st.idleBytes + bytes ≤ copyIdleMaxBytes then (st, fx)
    else
      match scanLruIdleLoop st.entries 0 st.capacity none with
      | none => (st, fx)
      | some (vic, _) =>
        let vb := (st.entries vic).backingBytes
        let st' : StagingState :=
          { st with
            idleCount := st.idleCount - 1
            idleBytes := st.idleBytes - vb
            liveBytes := st.liveBytes - vb
            entries := setEntry st.entries vic emptyEntry }
        let fx' : StagingEffects :=
          { fx with
            released := fx.released + 1
            evicted := fx.evicted + 1
            releasedBytes := fx.releasedBytes + vb
            releaseMask := fx.releaseMask ||| (1 <<< vic) }
        retireEvictLoop fuel' st' bytes fx'

def stagingRetire (st : StagingState) (entryIdx slot gen : Nat) : StagingState × StagingEffects :=
  if !validCapacity st.capacity || entryIdx >= st.capacity || slot >= st.capacity || gen == 0 then
    (st, zeroFx)
  else
    let e := st.entries entryIdx
    if e.phase != 2 || e.ownerSlot != slot || e.ownerGen != gen then
      (st, zeroFx)
    else
      let b := e.backingBytes
      if b > copyIdleMaxBytes then
        let st' : StagingState :=
          { st with
            inUseCount := st.inUseCount - 1
            liveBytes := st.liveBytes - b
            entries := setEntry st.entries entryIdx emptyEntry }
        (st', { released := 1, releasedBytes := b, releaseMask := 1 <<< entryIdx })
      else
        let (st1, fx1) := retireEvictLoop st.capacity st b zeroFx
        let seq := if st1.nextSeq < maxU64 then st1.nextSeq + 1 else maxU64
        let e1 := st1.entries entryIdx
        let e2 : StagingEntry := { e1 with phase := 1, ownerSlot := 0, ownerGen := 0, lastUsedSeq := seq }
        let st2 : StagingState :=
          { st1 with
            nextSeq := seq
            inUseCount := st1.inUseCount - 1
            idleCount := st1.idleCount + 1
            idleBytes := st1.idleBytes + b
            entries := setEntry st1.entries entryIdx e2 }
        (st2, { fx1 with parked := 1 })

def closeScanLoop (entries : Nat → StagingEntry) (i rem : Nat) (fx : StagingEffects) : StagingEffects :=
  match rem with
  | 0 => fx
  | rem' + 1 =>
    let e := entries i
    let fx' :=
      if e.phase == 1 then
        { fx with
          released := fx.released + 1
          releasedBytes := fx.releasedBytes + e.backingBytes
          releaseMask := fx.releaseMask ||| (1 <<< i) }
      else fx
    closeScanLoop entries (i + 1) rem' fx'

def stagingClose (st : StagingState) : StagingState × StagingEffects :=
  if !validCapacity st.capacity then (emptyStagingState, zeroFx)
  else if st.inUseCount != 0 then (st, zeroFx)
  else (emptyStagingState, closeScanLoop st.entries 0 st.capacity zeroFx)

/-! ## Counting Summaries & Scan Lemmas -/

def countPhaseFrom (entries : Nat → StagingEntry) (ph i rem : Nat) : Nat :=
  match rem with
  | 0 => 0
  | rem' + 1 => (if (entries i).phase = ph then 1 else 0) + countPhaseFrom entries ph (i + 1) rem'

def sumPhaseBytesFrom (entries : Nat → StagingEntry) (ph i rem : Nat) : Nat :=
  match rem with
  | 0 => 0
  | rem' + 1 => (if (entries i).phase = ph then (entries i).backingBytes else 0) + sumPhaseBytesFrom entries ph (i + 1) rem'

def sumLiveBytesFrom (entries : Nat → StagingEntry) (i rem : Nat) : Nat :=
  match rem with
  | 0 => 0
  | rem' + 1 => (if (entries i).phase ≠ 0 then (entries i).backingBytes else 0) + sumLiveBytesFrom entries (i + 1) rem'

def countPhase (entries : Nat → StagingEntry) (ph cap : Nat) : Nat := countPhaseFrom entries ph 0 cap
def sumPhaseBytes (entries : Nat → StagingEntry) (ph cap : Nat) : Nat := sumPhaseBytesFrom entries ph 0 cap
def sumLiveBytes (entries : Nat → StagingEntry) (cap : Nat) : Nat := sumLiveBytesFrom entries 0 cap

theorem countPhaseFrom_set (entries : Nat → StagingEntry) (ph idx : Nat) (v : StagingEntry) (i rem : Nat) :
    countPhaseFrom (setEntry entries idx v) ph i rem + (if i ≤ idx ∧ idx < i + rem ∧ (entries idx).phase = ph then 1 else 0) =
    countPhaseFrom entries ph i rem + (if i ≤ idx ∧ idx < i + rem ∧ v.phase = ph then 1 else 0) := by
  induction rem generalizing i with
  | zero =>
    have h1 : ¬ (i ≤ idx ∧ idx < i + 0 ∧ (entries idx).phase = ph) := by omega
    have h2 : ¬ (i ≤ idx ∧ idx < i + 0 ∧ v.phase = ph) := by omega
    simp only [countPhaseFrom, h1, h2, ↓reduceIte]
  | succ rem' ih =>
    simp only [countPhaseFrom, setEntry]
    have hih := ih (i + 1)
    by_cases heq : i = idx
    · subst heq
      have hnot : ¬ (i + 1 ≤ i ∧ i < i + 1 + rem' ∧ (entries i).phase = ph) := by omega
      have hnot2 : ¬ (i + 1 ≤ i ∧ i < i + 1 + rem' ∧ v.phase = ph) := by omega
      simp only [hnot, hnot2, ↓reduceIte, Nat.add_zero] at hih
      have hrng : i ≤ i ∧ i < i + (rem' + 1) := by omega
      simp only [↓reduceIte, hrng, true_and]
      by_cases hp1 : (entries i).phase = ph <;> by_cases hp2 : v.phase = ph <;> simp [hp1, hp2] <;> omega
    · have h1 : (i ≤ idx ∧ idx < i + (rem' + 1)) ↔ (i + 1 ≤ idx ∧ idx < i + 1 + rem') := by omega
      simp only [heq, ↓reduceIte]
      by_cases hcond : i + 1 ≤ idx ∧ idx < i + 1 + rem'
      · have hcond' : i ≤ idx ∧ idx < i + (rem' + 1) := h1.mpr hcond
        simp only [hcond, hcond', true_and] at hih ⊢
        omega
      · have hn1 : ¬ (i + 1 ≤ idx ∧ idx < i + 1 + rem' ∧ (entries idx).phase = ph) := fun hc => hcond ⟨hc.1, hc.2.1⟩
        have hn2 : ¬ (i + 1 ≤ idx ∧ idx < i + 1 + rem' ∧ v.phase = ph) := fun hc => hcond ⟨hc.1, hc.2.1⟩
        have hn3 : ¬ (i ≤ idx ∧ idx < i + (rem' + 1) ∧ (entries idx).phase = ph) := fun hc => hcond (h1.mp ⟨hc.1, hc.2.1⟩)
        have hn4 : ¬ (i ≤ idx ∧ idx < i + (rem' + 1) ∧ v.phase = ph) := fun hc => hcond (h1.mp ⟨hc.1, hc.2.1⟩)
        simp only [hn1, hn2, ↓reduceIte] at hih
        simp only [hn3, hn4, ↓reduceIte]
        omega

theorem sumPhaseBytesFrom_set (entries : Nat → StagingEntry) (ph idx : Nat) (v : StagingEntry) (i rem : Nat) :
    sumPhaseBytesFrom (setEntry entries idx v) ph i rem +
      (if i ≤ idx ∧ idx < i + rem ∧ (entries idx).phase = ph then (entries idx).backingBytes else 0) =
    sumPhaseBytesFrom entries ph i rem +
      (if i ≤ idx ∧ idx < i + rem ∧ v.phase = ph then v.backingBytes else 0) := by
  induction rem generalizing i with
  | zero =>
    have h1 : ¬ (i ≤ idx ∧ idx < i + 0 ∧ (entries idx).phase = ph) := by omega
    have h2 : ¬ (i ≤ idx ∧ idx < i + 0 ∧ v.phase = ph) := by omega
    simp only [sumPhaseBytesFrom, h1, h2, ↓reduceIte]
  | succ rem' ih =>
    simp only [sumPhaseBytesFrom, setEntry]
    have hih := ih (i + 1)
    by_cases heq : i = idx
    · subst heq
      have hnot : ¬ (i + 1 ≤ i ∧ i < i + 1 + rem' ∧ (entries i).phase = ph) := by omega
      have hnot2 : ¬ (i + 1 ≤ i ∧ i < i + 1 + rem' ∧ v.phase = ph) := by omega
      simp only [hnot, hnot2, ↓reduceIte, Nat.add_zero] at hih
      have hrng : i ≤ i ∧ i < i + (rem' + 1) := by omega
      simp only [↓reduceIte, hrng, true_and]
      by_cases hp1 : (entries i).phase = ph <;> by_cases hp2 : v.phase = ph <;> simp [hp1, hp2] <;> omega
    · have h1 : (i ≤ idx ∧ idx < i + (rem' + 1)) ↔ (i + 1 ≤ idx ∧ idx < i + 1 + rem') := by omega
      simp only [heq, ↓reduceIte]
      by_cases hcond : i + 1 ≤ idx ∧ idx < i + 1 + rem'
      · have hcond' : i ≤ idx ∧ idx < i + (rem' + 1) := h1.mpr hcond
        simp only [hcond, hcond', true_and] at hih ⊢
        omega
      · have hn1 : ¬ (i + 1 ≤ idx ∧ idx < i + 1 + rem' ∧ (entries idx).phase = ph) := fun hc => hcond ⟨hc.1, hc.2.1⟩
        have hn2 : ¬ (i + 1 ≤ idx ∧ idx < i + 1 + rem' ∧ v.phase = ph) := fun hc => hcond ⟨hc.1, hc.2.1⟩
        have hn3 : ¬ (i ≤ idx ∧ idx < i + (rem' + 1) ∧ (entries idx).phase = ph) := fun hc => hcond (h1.mp ⟨hc.1, hc.2.1⟩)
        have hn4 : ¬ (i ≤ idx ∧ idx < i + (rem' + 1) ∧ v.phase = ph) := fun hc => hcond (h1.mp ⟨hc.1, hc.2.1⟩)
        simp only [hn1, hn2, ↓reduceIte] at hih
        simp only [hn3, hn4, ↓reduceIte]
        omega

theorem sumLiveBytesFrom_set (entries : Nat → StagingEntry) (idx : Nat) (v : StagingEntry) (i rem : Nat) :
    sumLiveBytesFrom (setEntry entries idx v) i rem +
      (if i ≤ idx ∧ idx < i + rem ∧ (entries idx).phase ≠ 0 then (entries idx).backingBytes else 0) =
    sumLiveBytesFrom entries i rem +
      (if i ≤ idx ∧ idx < i + rem ∧ v.phase ≠ 0 then v.backingBytes else 0) := by
  induction rem generalizing i with
  | zero =>
    have h1 : ¬ (i ≤ idx ∧ idx < i + 0 ∧ (entries idx).phase ≠ 0) := by omega
    have h2 : ¬ (i ≤ idx ∧ idx < i + 0 ∧ v.phase ≠ 0) := by omega
    simp only [sumLiveBytesFrom, h1, h2, ↓reduceIte]
  | succ rem' ih =>
    simp only [sumLiveBytesFrom, setEntry]
    have hih := ih (i + 1)
    by_cases heq : i = idx
    · subst heq
      have hnot : ¬ (i + 1 ≤ i ∧ i < i + 1 + rem' ∧ (entries i).phase ≠ 0) := by omega
      have hnot2 : ¬ (i + 1 ≤ i ∧ i < i + 1 + rem' ∧ v.phase ≠ 0) := by omega
      simp only [hnot, hnot2, ↓reduceIte, Nat.add_zero] at hih
      have hrng : i ≤ i ∧ i < i + (rem' + 1) := by omega
      simp only [↓reduceIte, hrng, true_and]
      by_cases hp1 : (entries i).phase ≠ 0 <;> by_cases hp2 : v.phase ≠ 0 <;> simp [hp1, hp2] <;> omega
    · have h1 : (i ≤ idx ∧ idx < i + (rem' + 1)) ↔ (i + 1 ≤ idx ∧ idx < i + 1 + rem') := by omega
      simp only [heq, ↓reduceIte]
      by_cases hcond : i + 1 ≤ idx ∧ idx < i + 1 + rem'
      · have hcond' : i ≤ idx ∧ idx < i + (rem' + 1) := h1.mpr hcond
        simp only [hcond, hcond', true_and] at hih ⊢
        omega
      · have hn1 : ¬ (i + 1 ≤ idx ∧ idx < i + 1 + rem' ∧ (entries idx).phase ≠ 0) := fun hc => hcond ⟨hc.1, hc.2.1⟩
        have hn2 : ¬ (i + 1 ≤ idx ∧ idx < i + 1 + rem' ∧ v.phase ≠ 0) := fun hc => hcond ⟨hc.1, hc.2.1⟩
        have hn3 : ¬ (i ≤ idx ∧ idx < i + (rem' + 1) ∧ (entries idx).phase ≠ 0) := fun hc => hcond (h1.mp ⟨hc.1, hc.2.1⟩)
        have hn4 : ¬ (i ≤ idx ∧ idx < i + (rem' + 1) ∧ v.phase ≠ 0) := fun hc => hcond (h1.mp ⟨hc.1, hc.2.1⟩)
        simp only [hn1, hn2, ↓reduceIte] at hih
        simp only [hn3, hn4, ↓reduceIte]
        omega

/-- Specialized update equations at i = 0, idx < cap. -/
theorem countPhase_set (entries : Nat → StagingEntry) (ph idx cap : Nat) (v : StagingEntry) (hidx : idx < cap) :
    countPhase (setEntry entries idx v) ph cap + (if (entries idx).phase = ph then 1 else 0) =
    countPhase entries ph cap + (if v.phase = ph then 1 else 0) := by
  have h := countPhaseFrom_set entries ph idx v 0 cap
  have hr : 0 ≤ idx ∧ idx < 0 + cap := by omega
  simp only [hr, true_and] at h
  exact h

theorem sumPhaseBytes_set (entries : Nat → StagingEntry) (ph idx cap : Nat) (v : StagingEntry) (hidx : idx < cap) :
    sumPhaseBytes (setEntry entries idx v) ph cap + (if (entries idx).phase = ph then (entries idx).backingBytes else 0) =
    sumPhaseBytes entries ph cap + (if v.phase = ph then v.backingBytes else 0) := by
  have h := sumPhaseBytesFrom_set entries ph idx v 0 cap
  have hr : 0 ≤ idx ∧ idx < 0 + cap := by omega
  simp only [hr, true_and] at h
  exact h

theorem sumLiveBytes_set (entries : Nat → StagingEntry) (idx cap : Nat) (v : StagingEntry) (hidx : idx < cap) :
    sumLiveBytes (setEntry entries idx v) cap + (if (entries idx).phase ≠ 0 then (entries idx).backingBytes else 0) =
    sumLiveBytes entries cap + (if v.phase ≠ 0 then v.backingBytes else 0) := by
  have h := sumLiveBytesFrom_set entries idx v 0 cap
  have hr : 0 ≤ idx ∧ idx < 0 + cap := by omega
  simp only [hr, true_and] at h
  exact h

theorem countPhaseFrom_le_rem (entries : Nat → StagingEntry) (i rem : Nat)
    (hph : ∀ k, i ≤ k → k < i + rem → (entries k).phase ≤ 2) :
    countPhaseFrom entries 0 i rem + countPhaseFrom entries 1 i rem + countPhaseFrom entries 2 i rem = rem := by
  induction rem generalizing i with
  | zero => simp [countPhaseFrom]
  | succ rem' ih =>
    simp only [countPhaseFrom]
    have hi := hph i (by omega) (by omega)
    have hih := ih (i + 1) (fun k hk1 hk2 => hph k (by omega) (by omega))
    by_cases h0 : (entries i).phase = 0
    · simp [h0]; omega
    · by_cases h1 : (entries i).phase = 1
      · simp [h1]; omega
      · have h2 : (entries i).phase = 2 := by omega
        simp [h2]; omega

theorem countPhaseFrom_mem (entries : Nat → StagingEntry) (ph idx i rem : Nat)
    (hlo : i ≤ idx) (hhi : idx < i + rem) (heq : (entries idx).phase = ph) :
    1 ≤ countPhaseFrom entries ph i rem := by
  induction rem generalizing i with
  | zero => omega
  | succ rem' ih =>
    simp only [countPhaseFrom]
    by_cases h : i = idx
    · subst h; simp [heq]
    · have := ih (i + 1) (by omega) (by omega)
      omega

theorem sumPhaseBytesFrom_mem (entries : Nat → StagingEntry) (ph idx i rem : Nat)
    (hlo : i ≤ idx) (hhi : idx < i + rem) (heq : (entries idx).phase = ph) :
    (entries idx).backingBytes ≤ sumPhaseBytesFrom entries ph i rem := by
  induction rem generalizing i with
  | zero => omega
  | succ rem' ih =>
    simp only [sumPhaseBytesFrom]
    by_cases h : i = idx
    · subst h; simp [heq]
    · have := ih (i + 1) (by omega) (by omega)
      omega

theorem sumLiveBytesFrom_mem (entries : Nat → StagingEntry) (idx i rem : Nat)
    (hlo : i ≤ idx) (hhi : idx < i + rem) (hne : (entries idx).phase ≠ 0) :
    (entries idx).backingBytes ≤ sumLiveBytesFrom entries i rem := by
  induction rem generalizing i with
  | zero => omega
  | succ rem' ih =>
    simp only [sumLiveBytesFrom]
    by_cases h : i = idx
    · subst h; simp [hne]
    · have := ih (i + 1) (by omega) (by omega)
      omega

theorem scanHitLoop_spec (entries : Nat → StagingEntry) (p : StagingPlan) (i rem : Nat)
    (best : Option (Nat × Nat))
    (hbest : ∀ idx seq, best = some (idx, seq) → idx < i ∧ matchesPlan (entries idx) p = true) :
    ∀ idx seq, scanHitLoop entries p i rem best = some (idx, seq) →
      idx < i + rem ∧ matchesPlan (entries idx) p = true := by
  induction rem generalizing i best with
  | zero =>
    intro idx seq h
    simp only [scanHitLoop] at h
    have ⟨hl, hm⟩ := hbest idx seq h
    exact ⟨by omega, hm⟩
  | succ rem' ih =>
    intro idx seq h
    unfold scanHitLoop at h
    have hnext : ∀ idx' seq', (if matchesPlan (entries i) p then
        match best with
        | none => some (i, (entries i).lastUsedSeq)
        | some (_, bseq) => if (entries i).lastUsedSeq > bseq then some (i, (entries i).lastUsedSeq) else best
      else best) = some (idx', seq') → idx' < i + 1 ∧ matchesPlan (entries idx') p = true := by
      intro idx' seq' hb
      by_cases hm : matchesPlan (entries i) p = true
      · simp only [hm, ↓reduceIte] at hb
        cases best with
        | none =>
          injection hb with hp; injection hp with hi _; subst hi
          exact ⟨by omega, hm⟩
        | some val =>
          rcases val with ⟨bi, bs⟩
          by_cases hgt : (entries i).lastUsedSeq > bs
          · simp only [hgt, ↓reduceIte] at hb
            injection hb with hp; injection hp with hi _; subst hi
            exact ⟨by omega, hm⟩
          · simp only [hgt, ↓reduceIte] at hb
            have ⟨hl, hm'⟩ := hbest idx' seq' hb
            exact ⟨by omega, hm'⟩
      · simp only [hm] at hb
        have ⟨hl, hm'⟩ := hbest idx' seq' hb
        exact ⟨by omega, hm'⟩
    have ⟨hl, hm⟩ := ih (i + 1) _ hnext idx seq h
    exact ⟨by omega, hm⟩

theorem scanEmptyLoop_spec (entries : Nat → StagingEntry) (i rem : Nat) :
    (∀ idx, scanEmptyLoop entries i rem = some idx → i ≤ idx ∧ idx < i + rem ∧ (entries idx).phase = 0) ∧
    (scanEmptyLoop entries i rem = none → ∀ k, i ≤ k → k < i + rem → (entries k).phase ≠ 0) := by
  induction rem generalizing i with
  | zero =>
    constructor
    · intro idx h; simp [scanEmptyLoop] at h
    · intro _ k h1 h2; omega
  | succ rem' ih =>
    unfold scanEmptyLoop
    by_cases hz : ((entries i).phase == 0) = true
    · simp only [hz, ↓reduceIte]
      have hz' : (entries i).phase = 0 := by simpa using hz
      constructor
      · intro idx h; injection h with h; subst h; exact ⟨by omega, by omega, hz'⟩
      · intro h; simp at h
    · simp only [hz]
      have hnz : (entries i).phase ≠ 0 := by simpa using hz
      obtain ⟨hsome, hnone⟩ := ih (i + 1)
      constructor
      · intro idx h
        have ⟨h1, h2, h3⟩ := hsome idx h
        exact ⟨by omega, by omega, h3⟩
      · intro h k hk1 hk2
        by_cases hk : k = i
        · subst hk; exact hnz
        · exact hnone h k (by omega) (by omega)

theorem scanLruIdleLoop_spec (entries : Nat → StagingEntry) (i rem : Nat)
    (best : Option (Nat × Nat))
    (hbest : ∀ idx seq, best = some (idx, seq) → idx < i ∧ (entries idx).phase = 1) :
    (∀ idx seq, scanLruIdleLoop entries i rem best = some (idx, seq) →
      idx < i + rem ∧ (entries idx).phase = 1) ∧
    (scanLruIdleLoop entries i rem best = none →
      best = none ∧ ∀ k, i ≤ k → k < i + rem → (entries k).phase ≠ 1) := by
  induction rem generalizing i best with
  | zero =>
    constructor
    · intro idx seq h; simp only [scanLruIdleLoop] at h
      have ⟨h1, h2⟩ := hbest idx seq h; exact ⟨by omega, h2⟩
    · intro h; simp only [scanLruIdleLoop] at h; exact ⟨h, fun k hk1 hk2 => by omega⟩
  | succ rem' ih =>
    unfold scanLruIdleLoop
    have hnext : ∀ idx' seq', (if (entries i).phase == 1 then
        match best with
        | none => some (i, (entries i).lastUsedSeq)
        | some (_, bseq) => if (entries i).lastUsedSeq < bseq then some (i, (entries i).lastUsedSeq) else best
      else best) = some (idx', seq') → idx' < i + 1 ∧ (entries idx').phase = 1 := by
      intro idx' seq' hb
      by_cases hm : ((entries i).phase == 1) = true
      · simp only [hm, ↓reduceIte] at hb
        have hm' : (entries i).phase = 1 := by simpa using hm
        cases best with
        | none =>
          injection hb with hp; injection hp with hi _; subst hi
          exact ⟨by omega, hm'⟩
        | some val =>
          rcases val with ⟨bi, bs⟩
          by_cases hlt : (entries i).lastUsedSeq < bs
          · simp only [hlt, ↓reduceIte] at hb
            injection hb with hp; injection hp with hi _; subst hi
            exact ⟨by omega, hm'⟩
          · simp only [hlt, ↓reduceIte] at hb
            have ⟨h1, h2⟩ := hbest idx' seq' hb
            exact ⟨by omega, h2⟩
      · simp only [hm] at hb
        have ⟨h1, h2⟩ := hbest idx' seq' hb
        exact ⟨by omega, h2⟩
    obtain ⟨hsome, hnone⟩ := ih (i + 1) _ hnext
    constructor
    · intro idx seq h
      have ⟨h1, h2⟩ := hsome idx seq h
      exact ⟨by omega, h2⟩
    · intro h
      have ⟨hb_none, hrest⟩ := hnone h
      by_cases hi1 : ((entries i).phase == 1) = true
      · simp only [hi1, ↓reduceIte] at hb_none
        cases best with
        | none => simp at hb_none
        | some val =>
          rcases val with ⟨bi, bs⟩
          by_cases hlt : (entries i).lastUsedSeq < bs <;> simp [hlt] at hb_none
      · simp only [hi1] at hb_none
        have hni1 : (entries i).phase ≠ 1 := by simpa using hi1
        refine ⟨hb_none, fun k hk1 hk2 => ?_⟩
        by_cases hk : k = i
        · subst hk; exact hni1
        · exact hrest k (by omega) (by omega)

theorem hasOwnerSlotLoop_spec (entries : Nat → StagingEntry) (slot i rem : Nat) :
    hasOwnerSlotLoop entries slot i rem = true ↔
      ∃ k, i ≤ k ∧ k < i + rem ∧ (entries k).phase = 2 ∧ (entries k).ownerSlot = slot := by
  induction rem generalizing i with
  | zero =>
    simp only [hasOwnerSlotLoop, Bool.false_eq_true, false_iff]
    intro ⟨k, hk1, hk2, _, _⟩; omega
  | succ rem' ih =>
    unfold hasOwnerSlotLoop; dsimp only
    split
    · rename_i h
      simp only [true_iff]
      simp only [Bool.and_eq_true, beq_iff_eq] at h
      exact ⟨i, by omega, by omega, h.1, h.2⟩
    · rename_i h
      rw [ih (i + 1)]
      constructor
      · intro ⟨k, hk1, hk2, hp, ho⟩; exact ⟨k, by omega, by omega, hp, ho⟩
      · intro ⟨k, hk1, hk2, hp, ho⟩
        by_cases hki : k = i
        · subst hki; simp [hp, ho] at h
        · exact ⟨k, by omega, by omega, hp, ho⟩

theorem closeScanLoop_spec (entries : Nat → StagingEntry) (i rem : Nat) (fx : StagingEffects) :
    (closeScanLoop entries i rem fx).allocated = fx.allocated ∧
    (closeScanLoop entries i rem fx).released = fx.released + countPhaseFrom entries 1 i rem ∧
    (closeScanLoop entries i rem fx).allocatedBytes = fx.allocatedBytes ∧
    (closeScanLoop entries i rem fx).releasedBytes = fx.releasedBytes + sumPhaseBytesFrom entries 1 i rem := by
  induction rem generalizing i fx with
  | zero => simp [closeScanLoop, countPhaseFrom, sumPhaseBytesFrom]
  | succ rem' ih =>
    unfold closeScanLoop; dsimp only
    simp only [countPhaseFrom, sumPhaseBytesFrom]
    split
    · rename_i h
      have h' : (entries i).phase = 1 := by simpa using h
      simp only [h', ↓reduceIte]
      have ⟨h1, h2, h3, h4⟩ := ih (i + 1) { fx with
        released := fx.released + 1
        releasedBytes := fx.releasedBytes + (entries i).backingBytes
        releaseMask := fx.releaseMask ||| (1 <<< i) }
      dsimp only at h1 h2 h3 h4
      exact ⟨h1, by omega, h3, by omega⟩
    · rename_i h
      have h' : (entries i).phase ≠ 1 := by simpa using h
      simp only [h', ↓reduceIte]
      have ⟨h1, h2, h3, h4⟩ := ih (i + 1) fx
      exact ⟨h1, by omega, h3, by omega⟩

/-! ## Staging Well-Formedness & Theorem 6 (`prepare_progress`) -/

def EntryValid (cap : Nat) (e : StagingEntry) : Prop :=
  (e.phase = 0 ∧ e = emptyEntry) ∨
  (e.phase = 1 ∧ (e.kind = 1 ∨ e.kind = 2) ∧ e.ownerSlot = 0 ∧ e.ownerGen = 0 ∧
   0 < e.backingBytes ∧ e.backingBytes ≤ copyIdleMaxBytes ∧ e.backingBytes = e.dstPitch * e.height) ∨
  (e.phase = 2 ∧ (e.kind = 1 ∨ e.kind = 2) ∧ e.ownerSlot < cap ∧ 0 < e.ownerGen ∧
   0 < e.backingBytes ∧ e.backingBytes = e.dstPitch * e.height)

def StagingWF (st : StagingState) : Prop :=
  (st.capacity = 0 →
    st.inUseCount = 0 ∧ st.idleCount = 0 ∧ st.idleBytes = 0 ∧ st.liveBytes = 0 ∧
    (∀ i, st.entries i = emptyEntry)) ∧
  (st.capacity ≠ 0 →
    validCapacity st.capacity = true ∧
    (∀ i, i < st.capacity → EntryValid st.capacity (st.entries i)) ∧
    (∀ i, i ≥ st.capacity → st.entries i = emptyEntry) ∧
    st.inUseCount = countPhase st.entries 2 st.capacity ∧
    st.idleCount = countPhase st.entries 1 st.capacity ∧
    st.idleBytes = sumPhaseBytes st.entries 1 st.capacity ∧
    st.liveBytes = sumLiveBytes st.entries st.capacity ∧
    st.idleBytes ≤ copyIdleMaxBytes ∧
    st.inUseCount + st.idleCount ≤ st.capacity ∧
    st.inUseCount + st.idleCount ≤ st.highWaterEntries ∧
    st.liveBytes ≤ st.highWaterBytes)

theorem entryValid_phase_le_2 {cap : Nat} {e : StagingEntry} (h : EntryValid cap e) : e.phase ≤ 2 := by
  rcases h with h0 | h1 | h2 <;> omega

theorem count_zero_iff_forall_ne (entries : Nat → StagingEntry) (ph i rem : Nat) :
    countPhaseFrom entries ph i rem = 0 ↔ ∀ k, i ≤ k → k < i + rem → (entries k).phase ≠ ph := by
  induction rem generalizing i with
  | zero =>
    simp only [countPhaseFrom, true_iff]
    intro k hk1 hk2; omega
  | succ rem' ih =>
    simp only [countPhaseFrom]
    constructor
    · intro h k hk1 hk2
      by_cases hki : k = i
      · subst hki; intro heq; simp [heq] at h
      · have h0 : countPhaseFrom entries ph (i + 1) rem' = 0 := by omega
        exact (ih (i + 1)).mp h0 k (by omega) (by omega)
    · intro hall
      have hi : (entries i).phase ≠ ph := hall i (by omega) (by omega)
      have hrest : countPhaseFrom entries ph (i + 1) rem' = 0 :=
        (ih (i + 1)).mpr (fun k hk1 hk2 => hall k (by omega) (by omega))
      simp [hi, hrest]

theorem sumLive_eq_idle_plus_inUse (entries : Nat → StagingEntry) (i rem : Nat)
    (hph : ∀ k, i ≤ k → k < i + rem → (entries k).phase ≤ 2) :
    sumLiveBytesFrom entries i rem = sumPhaseBytesFrom entries 1 i rem + sumPhaseBytesFrom entries 2 i rem := by
  induction rem generalizing i with
  | zero => simp [sumLiveBytesFrom, sumPhaseBytesFrom]
  | succ rem' ih =>
    simp only [sumLiveBytesFrom, sumPhaseBytesFrom]
    have hi := hph i (by omega) (by omega)
    have hih := ih (i + 1) (fun k hk1 hk2 => hph k (by omega) (by omega))
    by_cases h0 : (entries i).phase = 0
    · simp [h0]; omega
    · by_cases h1 : (entries i).phase = 1
      · simp [h1]; omega
      · have h2 : (entries i).phase = 2 := by omega
        simp [h2]; omega

/-- Theorem 6: In any well-formed open staging state with inUseCount < capacity and valid plan,
    stagingPrepare never returns Unavailable; Hit selects a matching Idle entry, Alloc_Empty
    selects an Empty entry, and Alloc_Evict selects an Idle entry. -/
theorem prepare_progress (st : StagingState) (p : StagingPlan)
    (hwf : StagingWF st) (hopen : st.capacity ≠ 0) (hfree : st.inUseCount < st.capacity)
    (hvp : validPlan p) :
    let prep := stagingPrepare st p
    prep.mode ≠ 0 ∧ prep.index < st.capacity ∧
    (prep.mode = 1 → matchesPlan (st.entries prep.index) p = true ∧ (st.entries prep.index).phase = 1) ∧
    (prep.mode = 2 → (st.entries prep.index).phase = 0) ∧
    (prep.mode = 3 → (st.entries prep.index).phase = 1) := by
  obtain ⟨hcap, hev, _, hin, _, _, _, _, _, _, _⟩ := hwf.2 hopen
  have hvpb : validPlanBool p = true := (validPlanBool_iff p).mpr hvp
  dsimp only
  unfold stagingPrepare
  simp only [hcap, hvpb, Bool.not_true, Bool.or_self, Bool.false_eq_true, ↓reduceIte]
  cases hhit : scanHitLoop st.entries p 0 st.capacity none with
  | some val =>
    rcases val with ⟨idx, seq⟩
    have ⟨hidx, hmat⟩ := scanHitLoop_spec st.entries p 0 st.capacity none (fun _ _ h => by simp at h) idx seq hhit
    have hp1 : (st.entries idx).phase = 1 := by
      unfold matchesPlan at hmat
      simp only [Bool.and_eq_true, beq_iff_eq] at hmat
      exact hmat.1.1.1.1
    dsimp only
    refine ⟨by omega, by omega, fun _ => ⟨hmat, hp1⟩, fun h => by omega, fun h => by omega⟩
  | none =>
    cases hemp : scanEmptyLoop st.entries 0 st.capacity with
    | some idx =>
      have ⟨_, hidx, hp0⟩ := (scanEmptyLoop_spec st.entries 0 st.capacity).1 idx hemp
      dsimp only
      refine ⟨by omega, by omega, fun h => by omega, fun _ => hp0, fun h => by omega⟩
    | none =>
      have hno0 := (scanEmptyLoop_spec st.entries 0 st.capacity).2 hemp
      cases hlru : scanLruIdleLoop st.entries 0 st.capacity none with
      | some val =>
        rcases val with ⟨idx, seq⟩
        have ⟨hidx, hp1⟩ := (scanLruIdleLoop_spec st.entries 0 st.capacity none (fun _ _ h => by simp at h)).1 idx seq hlru
        dsimp only
        refine ⟨by omega, by omega, fun h => by omega, fun h => by omega, fun _ => hp1⟩
      | none =>
        have ⟨_, hno1⟩ := (scanLruIdleLoop_spec st.entries 0 st.capacity none (fun _ _ h => by simp at h)).2 hlru
        have hc0 : countPhaseFrom st.entries 0 0 st.capacity = 0 :=
          (count_zero_iff_forall_ne st.entries 0 0 st.capacity).mpr (fun k hk1 hk2 => hno0 k hk1 hk2)
        have hc1 : countPhaseFrom st.entries 1 0 st.capacity = 0 :=
          (count_zero_iff_forall_ne st.entries 1 0 st.capacity).mpr (fun k hk1 hk2 => hno1 k hk1 hk2)
        have hsum := countPhaseFrom_le_rem st.entries 0 st.capacity
          (fun k _ hk2 => entryValid_phase_le_2 (hev k (by omega)))
        dsimp only [countPhase] at hin
        omega

/-! ## Coupled Pool + Staging Model -/

structure PoolSlot where
  phase : Nat  -- 0 Vacant, 1 Ready, 2 Bound, 3 In_Flight
  gen : Nat
  path : Nat   -- 0 None, 1 Direct, 2 Copy
  deriving DecidableEq, Repr

def vacantSlot : PoolSlot := ⟨0, 0, 0⟩

def setSlot (f : Nat → PoolSlot) (idx : Nat) (v : PoolSlot) : Nat → PoolSlot :=
  fun i => if i = idx then v else f i

def setMap (f : Nat → Nat) (idx : Nat) (v : Nat) : Nat → Nat :=
  fun i => if i = idx then v else f i

structure CoupledState where
  owner : Nat
  cap : Nat
  slots : Nat → PoolSlot
  st : StagingState
  slotMap : Nat → Nat  -- zero-safe slot_to_entry_plus1: 0 = none, k+1 = entry k
  physAlloc : Nat
  physRel : Nat
  physAllocB : Nat
  physRelB : Nat
  logUpAcq : Nat
  logUpRel : Nat

def closedCoupled : CoupledState :=
  { owner := 0
    cap := 0
    slots := fun _ => vacantSlot
    st := emptyStagingState
    slotMap := fun _ => 0
    physAlloc := 0
    physRel := 0
    physAllocB := 0
    physRelB := 0
    logUpAcq := 0
    logUpRel := 0 }

def WellFormed (cs : CoupledState) : Prop :=
  StagingWF cs.st ∧
  cs.st.capacity = cs.cap ∧
  (cs.owner = 0 ↔ cs.cap = 0) ∧
  (∀ s, s ≥ cs.cap → cs.slots s = vacantSlot ∧ cs.slotMap s = 0) ∧
  (∀ s, s < cs.cap →
    ((cs.slots s).phase = 0 ∧ (cs.slots s).path = 0 ∧ cs.slotMap s = 0) ∨
    (1 ≤ (cs.slots s).phase ∧ (cs.slots s).phase ≤ 3 ∧ (cs.slots s).gen > 0 ∧
     (cs.slots s).path = 1 ∧ cs.slotMap s = 0) ∨
    (1 ≤ (cs.slots s).phase ∧ (cs.slots s).phase ≤ 3 ∧ (cs.slots s).gen > 0 ∧
     (cs.slots s).path = 2 ∧
     ∃ k, k < cs.cap ∧ cs.slotMap s = k + 1 ∧
          (cs.st.entries k).phase = 2 ∧ (cs.st.entries k).ownerSlot = s ∧
          (cs.st.entries k).ownerGen = (cs.slots s).gen)) ∧
  (∀ k, k < cs.cap → (cs.st.entries k).phase = 2 →
    let e := cs.st.entries k
    e.ownerSlot < cs.cap ∧
    1 ≤ (cs.slots e.ownerSlot).phase ∧ (cs.slots e.ownerSlot).phase ≤ 3 ∧
    (cs.slots e.ownerSlot).path = 2 ∧ (cs.slots e.ownerSlot).gen = e.ownerGen ∧
    cs.slotMap e.ownerSlot = k + 1) ∧
  cs.physRel ≤ cs.physAlloc ∧
  cs.physAlloc - cs.physRel = cs.st.inUseCount + cs.st.idleCount ∧
  cs.physRelB ≤ cs.physAllocB ∧
  cs.physAllocB - cs.physRelB = cs.st.liveBytes ∧
  cs.logUpRel ≤ cs.logUpAcq ∧
  cs.logUpAcq - cs.logUpRel = cs.st.inUseCount

def hasLiveSlotLoop (slots : Nat → PoolSlot) (i rem : Nat) : Bool :=
  match rem with
  | 0 => false
  | rem' + 1 =>
    if (slots i).phase != 0 then true
    else hasLiveSlotLoop slots (i + 1) rem'

theorem hasLiveSlotLoop_false_iff (slots : Nat → PoolSlot) (i rem : Nat) :
    hasLiveSlotLoop slots i rem = false ↔ ∀ s, i ≤ s → s < i + rem → (slots s).phase = 0 := by
  induction rem generalizing i with
  | zero =>
    simp only [hasLiveSlotLoop, true_iff]
    intro s h1 h2; omega
  | succ rem' ih =>
    unfold hasLiveSlotLoop
    split
    · rename_i h
      have h' : (slots i).phase ≠ 0 := by simpa using h
      constructor
      · intro hc; simp at hc
      · intro hall; exact absurd (hall i (by omega) (by omega)) h'
    · rename_i h
      have h' : (slots i).phase = 0 := by simpa using h
      rw [ih (i + 1)]
      constructor
      · intro hall s hs1 hs2
        by_cases hsi : s = i
        · subst hsi; exact h'
        · exact hall s (by omega) (by omega)
      · intro hall s hs1 hs2
        exact hall s (by omega) (by omega)

def applyPhysFx (cs : CoupledState) (st' : StagingState) (fx : StagingEffects) : CoupledState :=
  { cs with
    st := st'
    physAlloc := cs.physAlloc + fx.allocated
    physRel := cs.physRel + fx.released
    physAllocB := cs.physAllocB + fx.allocatedBytes
    physRelB := cs.physRelB + fx.releasedBytes }

inductive CoupledAction where
  | openPool (cap : Nat)
  | acquireDirect (slot : Nat)
  | acquireCopyOk (slot : Nat) (plan : StagingPlan)
  | acquireCopyAbort (slot : Nat) (plan : StagingPlan) (failStage : Nat)
  | draw (slot : Nat)
  | cancelReady (slot : Nat)
  | cancelBoundDiscard (slot : Nat)
  | pollSubmit (slot : Nat)
  | pollTerminal (slot : Nat)
  | destroy
  | noopBadCommit (prep : StagingPrep) (plan : StagingPlan) (slot gen : Nat)

def retireCopyIfNeeded (cs : CoupledState) (slot : Nat) : CoupledState × StagingEffects :=
  let m := cs.slotMap slot
  if m = 0 then (cs, zeroFx)
  else
    let (st', fx) := stagingRetire cs.st (m - 1) slot (cs.slots slot).gen
    let cs1 := applyPhysFx cs st' fx
    ({ cs1 with slotMap := setMap cs.slotMap slot 0, logUpRel := cs.logUpRel + 1 }, fx)

def coupledStep (cs : CoupledState) (act : CoupledAction) : CoupledState × StagingEffects :=
  match act with
  | .openPool cap =>
    if cs.owner ≠ 0 || !validCapacity cap then (cs, zeroFx)
    else
      ({ cs with
         owner := cs.owner + 1
         cap := cap
         slots := fun _ => vacantSlot
         st := stagingOpen cap
         slotMap := fun _ => 0 }, zeroFx)
  | .acquireDirect slot =>
    if cs.owner = 0 || slot >= cs.cap || (cs.slots slot).phase != 0 then (cs, zeroFx)
    else
      let g := (cs.slots slot).gen + 1
      ({ cs with slots := setSlot cs.slots slot ⟨1, g, 1⟩ }, zeroFx)
  | .acquireCopyOk slot plan =>
    if cs.owner = 0 || slot >= cs.cap || (cs.slots slot).phase != 0 || !validPlanBool plan then (cs, zeroFx)
    else
      let prep := stagingPrepare cs.st plan
      if prep.mode == 0 then (cs, zeroFx)
      else
        let (st1, evFx) := if prep.mode == 3 then stagingEvictForMiss cs.st prep else (cs.st, zeroFx)
        let g := (cs.slots slot).gen + 1
        let (st2, cmFx) := stagingCommit st1 prep plan slot g
        let totFx := addStagingFx evFx cmFx
        let cs1 := applyPhysFx cs st2 totFx
        ({ cs1 with
           slots := setSlot cs.slots slot ⟨1, g, 2⟩
           slotMap := setMap cs.slotMap slot (prep.index + 1)
           logUpAcq := cs.logUpAcq + 1 }, totFx)
  | .acquireCopyAbort slot plan failStage =>
    if cs.owner = 0 || slot >= cs.cap || (cs.slots slot).phase != 0 || !validPlanBool plan then (cs, zeroFx)
    else
      let prep := stagingPrepare cs.st plan
      if prep.mode == 0 then (cs, zeroFx)
      else
        let (st1, evFx) := if prep.mode == 3 then stagingEvictForMiss cs.st prep else (cs.st, zeroFx)
        let (allocFresh, invReused) :=
          if prep.mode == 1 then
            if failStage == 2 then (false, true) else (false, false)
          else
            if failStage == 1 then (true, false) else (false, false)
        let (st2, abFx) := stagingAbort st1 prep allocFresh invReused plan
        let totFx := addStagingFx evFx abFx
        let cs1 := applyPhysFx cs st2 totFx
        let partialImg := if failStage == 0 && prep.mode != 1 then 0 else 1
        ({ cs1 with logUpAcq := cs.logUpAcq + partialImg, logUpRel := cs.logUpRel + partialImg }, totFx)
  | .draw slot =>
    if cs.owner = 0 || slot >= cs.cap || (cs.slots slot).phase != 1 then (cs, zeroFx)
    else
      let sl := cs.slots slot
      ({ cs with slots := setSlot cs.slots slot { sl with phase := 2 } }, zeroFx)
  | .cancelReady slot =>
    if cs.owner = 0 || slot >= cs.cap || (cs.slots slot).phase != 1 then (cs, zeroFx)
    else
      let sl := cs.slots slot
      let csVac := { cs with slots := setSlot cs.slots slot ⟨0, sl.gen, 0⟩ }
      retireCopyIfNeeded csVac slot
  | .cancelBoundDiscard slot =>
    if cs.owner = 0 || slot >= cs.cap || (cs.slots slot).phase != 2 then (cs, zeroFx)
    else
      let sl := cs.slots slot
      let csVac := { cs with slots := setSlot cs.slots slot ⟨0, sl.gen, 0⟩ }
      retireCopyIfNeeded csVac slot
  | .pollSubmit slot =>
    if cs.owner = 0 || slot >= cs.cap || (cs.slots slot).phase != 2 then (cs, zeroFx)
    else
      let sl := cs.slots slot
      ({ cs with slots := setSlot cs.slots slot { sl with phase := 3 } }, zeroFx)
  | .pollTerminal slot =>
    if cs.owner = 0 || slot >= cs.cap || ((cs.slots slot).phase != 2 && (cs.slots slot).phase != 3) then (cs, zeroFx)
    else
      let sl := cs.slots slot
      let csVac := { cs with slots := setSlot cs.slots slot ⟨0, sl.gen, 0⟩ }
      retireCopyIfNeeded csVac slot
  | .destroy =>
    if cs.owner = 0 then (cs, zeroFx)
    else if hasLiveSlotLoop cs.slots 0 cs.cap then (cs, zeroFx)
    else
      let (st', fx) := stagingClose cs.st
      let cs1 := applyPhysFx cs st' fx
      ({ cs1 with owner := 0, cap := 0, slots := fun _ => vacantSlot, slotMap := fun _ => 0 }, fx)
  | .noopBadCommit prep plan slot gen =>
    if cs.owner = 0 || prep.mode != 3 || prep.index >= cs.cap || (cs.st.entries prep.index).phase == 0 then (cs, zeroFx)
    else
      let (st', fx) := stagingCommit cs.st prep plan slot gen
      (applyPhysFx cs st' fx, fx)

/-! ## Step-Level Lemmas for Evict, Commit, Abort, Retire, Close -/

theorem evictForMiss_props (st : StagingState) (prep : StagingPrep) (hwf : StagingWF st) :
    let (st', fx) := stagingEvictForMiss st prep
    StagingWF st' ∧ st'.capacity = st.capacity ∧
    st'.inUseCount = st.inUseCount ∧
    st'.inUseCount + st'.idleCount + fx.released = st.inUseCount + st.idleCount + fx.allocated ∧
    st'.liveBytes + fx.releasedBytes = st.liveBytes + fx.allocatedBytes ∧
    (∀ k, (st.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (∀ k, (st'.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (prep.mode = 3 → prep.index < st.capacity → (st.entries prep.index).phase = 1 →
      (st'.entries prep.index).phase = 0) := by
  unfold stagingEvictForMiss; dsimp only
  split
  · rename_i hg; dsimp only [zeroFx]
    refine ⟨hwf, rfl, rfl, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl, ?_⟩
    intro hm hi _
    have hopen : st.capacity ≠ 0 := by omega
    have hvc := (hwf.2 hopen).1
    simp [hvc, hm, Nat.not_le.mpr hi] at hg
  · rename_i hg
    have hvc : validCapacity st.capacity = true := by
      revert hg; cases validCapacity st.capacity <;> simp
    have hcap0 : st.capacity ≠ 0 := by unfold validCapacity at hvc; simp at hvc; omega
    have hidx : prep.index < st.capacity := by
      revert hg; simp only [hvc, Bool.not_true, Bool.false_or]; intro h
      by_cases hlt : prep.index < st.capacity
      · exact hlt
      · have hge : prep.index ≥ st.capacity := by omega
        simp [hge] at h
    split
    · rename_i hp1; dsimp only [zeroFx]
      refine ⟨hwf, rfl, rfl, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl, ?_⟩
      intro _ _ h1; simp [h1] at hp1
    · rename_i hp1; dsimp only
      have h1 : (st.entries prep.index).phase = 1 := by simpa using hp1
      obtain ⟨_, hev, hhi, hin, hidle, hib, hlb, hcapb, hocc, hhwe, hhwb⟩ := hwf.2 hcap0
      have hmem1 : 1 ≤ st.idleCount := by
        rw [hidle]; exact countPhaseFrom_mem st.entries 1 prep.index 0 st.capacity (by omega) (by omega) h1
      have hmemb : (st.entries prep.index).backingBytes ≤ st.idleBytes := by
        rw [hib]; exact sumPhaseBytesFrom_mem st.entries 1 prep.index 0 st.capacity (by omega) (by omega) h1
      have hmeml : (st.entries prep.index).backingBytes ≤ st.liveBytes := by
        rw [hlb]; exact sumLiveBytesFrom_mem st.entries prep.index 0 st.capacity (by omega) (by omega) (by omega)
      have hc1 := countPhase_set st.entries 1 prep.index st.capacity emptyEntry hidx
      have hc2 := countPhase_set st.entries 2 prep.index st.capacity emptyEntry hidx
      have hsb := sumPhaseBytes_set st.entries 1 prep.index st.capacity emptyEntry hidx
      have hsl := sumLiveBytes_set st.entries prep.index st.capacity emptyEntry hidx
      have hc1_eq : countPhase (setEntry st.entries prep.index emptyEntry) 1 st.capacity + 1 = countPhase st.entries 1 st.capacity := by
        simpa [h1, emptyEntry] using hc1
      have hc2_eq : countPhase (setEntry st.entries prep.index emptyEntry) 2 st.capacity = countPhase st.entries 2 st.capacity := by
        simpa [h1, emptyEntry] using hc2
      have hsb_eq : sumPhaseBytes (setEntry st.entries prep.index emptyEntry) 1 st.capacity + (st.entries prep.index).backingBytes =
                    sumPhaseBytes st.entries 1 st.capacity := by
        simpa [h1, emptyEntry] using hsb
      have hsl_eq : sumLiveBytes (setEntry st.entries prep.index emptyEntry) st.capacity + (st.entries prep.index).backingBytes =
                    sumLiveBytes st.entries st.capacity := by
        simpa [h1, emptyEntry] using hsl
      refine ⟨?_, rfl, rfl, by omega, by omega, ?_, ?_, ?_⟩
      · dsimp only [StagingWF]
        refine ⟨fun h => absurd h hcap0, fun _ => ⟨hvc, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩⟩
        · intro i hi; unfold setEntry
          by_cases h : i = prep.index
          · simp [h, EntryValid, emptyEntry]
          · simp [h]; exact hev i hi
        · intro i hi; unfold setEntry
          have h : i ≠ prep.index := by omega
          simp [h]; exact hhi i hi
      · intro k hk2; unfold setEntry
        have h : k ≠ prep.index := by intro heq; subst heq; omega
        simp [h]
      · intro k hk2; unfold setEntry at hk2 ⊢
        by_cases h : k = prep.index
        · simp [h, emptyEntry] at hk2
        · simp [h]
      · intro _ _ _; unfold setEntry; simp [emptyEntry]

theorem commit_props (st : StagingState) (prep : StagingPrep) (p : StagingPlan) (slot gen : Nat)
    (hwf : StagingWF st) :
    let (st', fx) := stagingCommit st prep p slot gen
    StagingWF st' ∧ st'.capacity = st.capacity ∧
    st'.inUseCount + st'.idleCount + fx.released = st.inUseCount + st.idleCount + fx.allocated ∧
    st'.liveBytes + fx.releasedBytes = st.liveBytes + fx.allocatedBytes ∧
    (∀ k, (st.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (prep.mode = 3 → (st.entries prep.index).phase ≠ 0 → st' = st ∧ fx = zeroFx) := by
  unfold stagingCommit; dsimp only
  split
  · dsimp only [zeroFx]
    exact ⟨hwf, rfl, by omega, by omega, fun _ _ => rfl, fun _ _ => ⟨rfl, rfl⟩⟩
  · rename_i hg
    have hvc : validCapacity st.capacity = true := by revert hg; cases validCapacity st.capacity <;> simp
    have hvp : validPlan p := (validPlanBool_iff p).mp (by
      revert hg; simp only [hvc, Bool.not_true, Bool.false_or]; cases validPlanBool p <;> simp)
    have hcap0 : st.capacity ≠ 0 := by unfold validCapacity at hvc; simp at hvc; omega
    have hvpb : validPlanBool p = true := (validPlanBool_iff p).mpr hvp
    simp only [hvc, hvpb, Bool.not_true, Bool.false_or, Bool.or_eq_true, decide_eq_true_eq, beq_iff_eq, not_or] at hg
    have hidx : prep.index < st.capacity := by omega
    have hslot : slot < st.capacity := by omega
    have hgen : gen ≠ 0 := hg.1.2
    obtain ⟨_, hev, hhi, hin, hidle, hib, hlb, hcapb, hocc, hhwe, hhwb⟩ := hwf.2 hcap0
    split
    · rename_i hm1
      have hm1' : prep.mode = 1 := by simpa using hm1
      split
      · dsimp only [zeroFx]
        exact ⟨hwf, rfl, by omega, by omega, fun _ _ => rfl, fun h => by omega⟩
      · rename_i hbad; dsimp only
        have hp1 : (st.entries prep.index).phase = 1 := by
          simp only [Bool.or_eq_true, bne_iff_ne, not_or] at hbad; omega
        have hvalid_e := hev prep.index hidx
        have he1 : ((st.entries prep.index).kind = 1 ∨ (st.entries prep.index).kind = 2) ∧
                   0 < (st.entries prep.index).backingBytes ∧
                   (st.entries prep.index).backingBytes = (st.entries prep.index).dstPitch * (st.entries prep.index).height := by
          rcases hvalid_e with h0 | h1 | h2
          · omega
          · exact ⟨h1.2.1, h1.2.2.2.2.1, h1.2.2.2.2.2.2⟩
          · omega
        let e' : StagingEntry := { st.entries prep.index with phase := 2, ownerSlot := slot, ownerGen := gen }
        have hmem1 : 1 ≤ st.idleCount := by
          rw [hidle]; exact countPhaseFrom_mem st.entries 1 prep.index 0 st.capacity (by omega) (by omega) hp1
        have hmemb : (st.entries prep.index).backingBytes ≤ st.idleBytes := by
          rw [hib]; exact sumPhaseBytesFrom_mem st.entries 1 prep.index 0 st.capacity (by omega) (by omega) hp1
        have hc1 := countPhase_set st.entries 1 prep.index st.capacity e' hidx
        have hc2 := countPhase_set st.entries 2 prep.index st.capacity e' hidx
        have hsb := sumPhaseBytes_set st.entries 1 prep.index st.capacity e' hidx
        have hsl := sumLiveBytes_set st.entries prep.index st.capacity e' hidx
        have hc1_eq : countPhase (setEntry st.entries prep.index e') 1 st.capacity + 1 = countPhase st.entries 1 st.capacity := by
          simpa [e', hp1] using hc1
        have hc2_eq : countPhase (setEntry st.entries prep.index e') 2 st.capacity = countPhase st.entries 2 st.capacity + 1 := by
          simpa [e', hp1] using hc2
        have hsb_eq : sumPhaseBytes (setEntry st.entries prep.index e') 1 st.capacity + (st.entries prep.index).backingBytes =
                      sumPhaseBytes st.entries 1 st.capacity := by
          simpa [e', hp1] using hsb
        have hsl_eq : sumLiveBytes (setEntry st.entries prep.index e') st.capacity = sumLiveBytes st.entries st.capacity := by
          have hsl' : sumLiveBytes (setEntry st.entries prep.index e') st.capacity + (st.entries prep.index).backingBytes =
                      sumLiveBytes st.entries st.capacity + (st.entries prep.index).backingBytes := by
            simpa [e', hp1] using hsl
          omega
        dsimp only [e'] at hc1_eq hc2_eq hsb_eq hsl_eq
        dsimp only [StagingWF]
        refine ⟨⟨fun h => absurd h hcap0, fun _ => ⟨hvc, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩⟩,
                rfl, by omega, by omega, ?_, fun h => by omega⟩
        · intro i hi; unfold setEntry
          by_cases h : i = prep.index
          · simp only [h, ↓reduceIte]; exact Or.inr (Or.inr ⟨rfl, he1.1, hslot, Nat.pos_of_ne_zero hgen, he1.2.1, he1.2.2⟩)
          · simp only [h, ↓reduceIte]; exact hev i hi
        · intro i hi; unfold setEntry
          have h : i ≠ prep.index := by omega
          simp [h]; exact hhi i hi
        · intro k hk2; unfold setEntry
          have h : k ≠ prep.index := by intro heq; subst heq; omega
          simp [h]
    · split
      · split
        · dsimp only [zeroFx]
          exact ⟨hwf, rfl, by omega, by omega, fun _ _ => rfl, fun _ _ => ⟨rfl, rfl⟩⟩
        · rename_i _ _ hp0; dsimp only
          have hz : (st.entries prep.index).phase = 0 := by simpa using hp0
          let e' : StagingEntry := ⟨2, p.kind, p.width, p.height, p.dstPitch, p.backingBytes, slot, gen, 0⟩
          have hkind : p.kind = 1 ∨ p.kind = 2 := by
            rcases hvp.2.2.2.2.2 with h1 | h2
            · exact Or.inl h1.1
            · exact Or.inr h2.1
          have hmul_eq : p.backingBytes = p.dstPitch * p.height := by
            rcases hvp.2.2.2.2.2 with h1 | h2
            · exact h1.2.2.2.2
            · rw [h2.2.2.1, h2.2.1]
          have hbytes : 0 < p.backingBytes := by
            rcases hvp.2.2.2.2.2 with h1 | h2
            · have hdp_pos : 0 < p.dstPitch := by have := hvp.1; have := hvp.2.2.2.2.1; have := h1.2.1; omega
              have hh_pos : 0 < p.height := hvp.2.2.1
              rw [h1.2.2.2.2]; exact Nat.mul_pos hdp_pos hh_pos
            · have hr_pos : 0 < p.rowBytes := by have := hvp.1; have := hvp.2.2.2.2.1; omega
              have hh_pos : 0 < p.height := hvp.2.2.1
              rw [h2.2.2.1]; exact Nat.mul_pos hr_pos hh_pos
          have hc0 := countPhaseFrom_mem st.entries 0 prep.index 0 st.capacity (by omega) (by omega) hz
          have htot := countPhaseFrom_le_rem st.entries 0 st.capacity
            (fun k _ hk2 => entryValid_phase_le_2 (hev k (by omega)))
          have hc1 := countPhase_set st.entries 1 prep.index st.capacity e' hidx
          have hc2 := countPhase_set st.entries 2 prep.index st.capacity e' hidx
          have hsb := sumPhaseBytes_set st.entries 1 prep.index st.capacity e' hidx
          have hsl := sumLiveBytes_set st.entries prep.index st.capacity e' hidx
          have hc1_eq : countPhase (setEntry st.entries prep.index e') 1 st.capacity = countPhase st.entries 1 st.capacity := by
            simpa [e', hz] using hc1
          have hc2_eq : countPhase (setEntry st.entries prep.index e') 2 st.capacity = countPhase st.entries 2 st.capacity + 1 := by
            simpa [e', hz] using hc2
          have hsb_eq : sumPhaseBytes (setEntry st.entries prep.index e') 1 st.capacity = sumPhaseBytes st.entries 1 st.capacity := by
            simpa [e', hz] using hsb
          have hsl_eq : sumLiveBytes (setEntry st.entries prep.index e') st.capacity = sumLiveBytes st.entries st.capacity + p.backingBytes := by
            simpa [e', hz] using hsl
          dsimp only [e', countPhase] at hin hidle hc1_eq hc2_eq hsb_eq hsl_eq
          refine ⟨?_, rfl, by omega, by omega, ?_, fun _ hne => absurd hz hne⟩
          · dsimp only [StagingWF]
            refine ⟨fun h => absurd h hcap0, fun _ => ⟨hvc, ?_, ?_, by dsimp only [countPhase]; omega,
                    by dsimp only [countPhase]; omega, by omega, by omega, by omega, by omega, by omega, by omega⟩⟩
            · intro i hi; unfold setEntry
              by_cases h : i = prep.index
              · simp only [h, ↓reduceIte]; exact Or.inr (Or.inr ⟨rfl, hkind, hslot, Nat.pos_of_ne_zero hgen, hbytes, hmul_eq⟩)
              · simp only [h, ↓reduceIte]; exact hev i hi
            · intro i hi; unfold setEntry
              have h : i ≠ prep.index := by omega
              simp [h]; exact hhi i hi
          · intro k hk2; unfold setEntry
            have h : k ≠ prep.index := by intro heq; subst heq; omega
            simp [h]
      · dsimp only [zeroFx]
        exact ⟨hwf, rfl, by omega, by omega, fun _ _ => rfl, fun _ _ => ⟨rfl, rfl⟩⟩

theorem abort_props (st : StagingState) (prep : StagingPrep) (af ir : Bool) (p : StagingPlan)
    (hwf : StagingWF st) :
    let (st', fx) := stagingAbort st prep af ir p
    StagingWF st' ∧ st'.capacity = st.capacity ∧
    st'.inUseCount = st.inUseCount ∧
    st'.liveBytes ≤ st.liveBytes ∧
    st'.inUseCount + st'.idleCount + fx.released = st.inUseCount + st.idleCount + fx.allocated ∧
    st'.liveBytes + fx.releasedBytes = st.liveBytes + fx.allocatedBytes ∧
    (∀ k, (st.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (∀ k, (st'.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (af = true → fx.releaseMask = 0) ∧
    (af = false → ir = true → validCapacity st.capacity = true → prep.index < st.capacity →
     prep.mode = 1 → (st.entries prep.index).phase = 1 → fx.releaseMask = 1 <<< prep.index) := by
  unfold stagingAbort; dsimp only
  split
  · rename_i hg; dsimp only [zeroFx]
    refine ⟨hwf, rfl, rfl, Nat.le_refl _, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl, fun _ => rfl, ?_⟩
    intro haf hir hvc hidx _ _
    simp [haf, hir, hvc, Nat.not_le.mpr hidx] at hg
  · rename_i hg
    have hvc : validCapacity st.capacity = true := by revert hg; cases validCapacity st.capacity <;> simp
    have hcap0 : st.capacity ≠ 0 := by unfold validCapacity at hvc; simp at hvc; omega
    simp only [hvc, Bool.not_true, Bool.false_or, Bool.or_eq_true, decide_eq_true_eq, not_or] at hg
    have hidx : prep.index < st.capacity := by omega
    split
    · rename_i haf
      split
      · dsimp only [zeroFx]
        exact ⟨hwf, rfl, rfl, Nat.le_refl _, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl,
               fun _ => rfl, fun h => by rw [h] at haf; simp at haf⟩
      · dsimp only
        exact ⟨hwf, rfl, rfl, Nat.le_refl _, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl,
               fun _ => rfl, fun h => by rw [h] at haf; simp at haf⟩
    · rename_i haf
      split
      · rename_i hir
        split
        · rename_i hbad; dsimp only [zeroFx]
          refine ⟨hwf, rfl, rfl, Nat.le_refl _, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl,
                  fun h => absurd h haf, ?_⟩
          intro _ _ _ _ hm hp1; simp [hm, hp1] at hbad
        · rename_i hbad; dsimp only
          have h1 : (st.entries prep.index).phase = 1 := by
            simp only [Bool.or_eq_true, bne_iff_ne, not_or] at hbad; omega
          obtain ⟨_, hev, hhi, hin, hidle, hib, hlb, hcapb, hocc, hhwe, hhwb⟩ := hwf.2 hcap0
          have hmem1 : 1 ≤ st.idleCount := by
            rw [hidle]; exact countPhaseFrom_mem st.entries 1 prep.index 0 st.capacity (by omega) (by omega) h1
          have hmemb : (st.entries prep.index).backingBytes ≤ st.idleBytes := by
            rw [hib]; exact sumPhaseBytesFrom_mem st.entries 1 prep.index 0 st.capacity (by omega) (by omega) h1
          have hmeml : (st.entries prep.index).backingBytes ≤ st.liveBytes := by
            rw [hlb]; exact sumLiveBytesFrom_mem st.entries prep.index 0 st.capacity (by omega) (by omega) (by omega)
          have hc1 := countPhase_set st.entries 1 prep.index st.capacity emptyEntry hidx
          have hc2 := countPhase_set st.entries 2 prep.index st.capacity emptyEntry hidx
          have hsb := sumPhaseBytes_set st.entries 1 prep.index st.capacity emptyEntry hidx
          have hsl := sumLiveBytes_set st.entries prep.index st.capacity emptyEntry hidx
          have hc1_eq : countPhase (setEntry st.entries prep.index emptyEntry) 1 st.capacity + 1 = countPhase st.entries 1 st.capacity := by
            simpa [h1, emptyEntry] using hc1
          have hc2_eq : countPhase (setEntry st.entries prep.index emptyEntry) 2 st.capacity = countPhase st.entries 2 st.capacity := by
            simpa [h1, emptyEntry] using hc2
          have hsb_eq : sumPhaseBytes (setEntry st.entries prep.index emptyEntry) 1 st.capacity + (st.entries prep.index).backingBytes =
                        sumPhaseBytes st.entries 1 st.capacity := by
            simpa [h1, emptyEntry] using hsb
          have hsl_eq : sumLiveBytes (setEntry st.entries prep.index emptyEntry) st.capacity + (st.entries prep.index).backingBytes =
                        sumLiveBytes st.entries st.capacity := by
            simpa [h1, emptyEntry] using hsl
          dsimp only [StagingWF]
          refine ⟨⟨fun h => absurd h hcap0, fun _ => ⟨hvc, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩⟩,
                  rfl, rfl, by omega, by omega, by omega, ?_, ?_, fun h => absurd h haf, fun _ _ _ _ _ _ => rfl⟩
          · intro i hi; unfold setEntry
            by_cases h : i = prep.index
            · simp [h, EntryValid, emptyEntry]
            · simp [h]; exact hev i hi
          · intro i hi; unfold setEntry
            have h : i ≠ prep.index := by omega
            simp [h]; exact hhi i hi
          · intro k hk2; unfold setEntry
            have h : k ≠ prep.index := by intro heq; subst heq; omega
            simp [h]
          · intro k hk2; unfold setEntry at hk2 ⊢
            by_cases h : k = prep.index
            · simp [h, emptyEntry] at hk2
            · simp [h]
      · rename_i hir; dsimp only [zeroFx]
        exact ⟨hwf, rfl, rfl, Nat.le_refl _, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl,
               fun h => absurd h haf, fun _ h => absurd h hir⟩

theorem retireEvictLoop_props (fuel : Nat) (st : StagingState) (bytes : Nat) (fx : StagingEffects)
    (hwf : StagingWF st) (hopen : st.capacity ≠ 0) (hbytes : bytes ≤ copyIdleMaxBytes)
    (hfuel : st.idleCount ≤ fuel) :
    let (st', fx') := retireEvictLoop fuel st bytes fx
    StagingWF st' ∧ st'.capacity = st.capacity ∧ st'.inUseCount = st.inUseCount ∧
    st'.idleBytes + bytes ≤ copyIdleMaxBytes ∧
    st'.inUseCount + st'.idleCount + fx'.released = st.inUseCount + st.idleCount + fx.released ∧
    st'.liveBytes + fx'.releasedBytes = st.liveBytes + fx.releasedBytes ∧
    fx'.allocated = fx.allocated ∧ fx'.allocatedBytes = fx.allocatedBytes ∧
    (∀ k, (st.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (∀ k, (st'.entries k).phase = 2 → st'.entries k = st.entries k) := by
  induction fuel generalizing st fx with
  | zero =>
    unfold retireEvictLoop; dsimp only
    obtain ⟨_, _, _, _, hidle, hib, _, _, _, _, _⟩ := hwf.2 hopen
    have hc0 : countPhaseFrom st.entries 1 0 st.capacity = 0 := by dsimp only [countPhase] at hidle; omega
    have hno1 := (count_zero_iff_forall_ne st.entries 1 0 st.capacity).mp hc0
    have hsum0 : sumPhaseBytesFrom st.entries 1 0 st.capacity = 0 := by
      have aux : ∀ i rem, (∀ k, i ≤ k → k < i + rem → (st.entries k).phase ≠ 1) →
                 sumPhaseBytesFrom st.entries 1 i rem = 0 := by
        intro i rem hall
        induction rem generalizing i with
        | zero => simp [sumPhaseBytesFrom]
        | succ r' ih' =>
          simp only [sumPhaseBytesFrom]
          have hi := hall i (by omega) (by omega)
          simp [hi, ih' (i + 1) (fun k hk1 hk2 => hall k (by omega) (by omega))]
      exact aux 0 st.capacity (fun k hk1 hk2 => hno1 k hk1 hk2)
    dsimp only [sumPhaseBytes] at hib
    exact ⟨hwf, rfl, rfl, by omega, by omega, by omega, rfl, rfl, fun _ _ => rfl, fun _ _ => rfl⟩
  | succ fuel' ih =>
    unfold retireEvictLoop; dsimp only
    split
    · rename_i hfit; dsimp only
      exact ⟨hwf, rfl, rfl, hfit, by omega, by omega, rfl, rfl, fun _ _ => rfl, fun _ _ => rfl⟩
    · rename_i hfit
      cases hlru : scanLruIdleLoop st.entries 0 st.capacity none with
      | none =>
        obtain ⟨_, _, _, _, _, hib, _, _, _, _, _⟩ := hwf.2 hopen
        have ⟨_, hno1⟩ := (scanLruIdleLoop_spec st.entries 0 st.capacity none (fun _ _ h => by simp at h)).2 hlru
        have hsum0 : sumPhaseBytesFrom st.entries 1 0 st.capacity = 0 := by
          have aux : ∀ i rem, (∀ k, i ≤ k → k < i + rem → (st.entries k).phase ≠ 1) →
                     sumPhaseBytesFrom st.entries 1 i rem = 0 := by
            intro i rem hall
            induction rem generalizing i with
            | zero => simp [sumPhaseBytesFrom]
            | succ r' ih' =>
              simp only [sumPhaseBytesFrom]
              have hi := hall i (by omega) (by omega)
              simp [hi, ih' (i + 1) (fun k hk1 hk2 => hall k (by omega) (by omega))]
          exact aux 0 st.capacity (fun k hk1 hk2 => hno1 k hk1 hk2)
        dsimp only [sumPhaseBytes] at hib
        omega
      | some val =>
        rcases val with ⟨vic, vseq⟩
        have ⟨hvic, hp1⟩ := (scanLruIdleLoop_spec st.entries 0 st.capacity none (fun _ _ h => by simp at h)).1 vic vseq hlru
        have hvic' : vic < st.capacity := by omega
        obtain ⟨hvc, hev, hhi, hin, hidle, hib, hlb, hcapb, hocc, hhwe, hhwb⟩ := hwf.2 hopen
        have hmem1 : 1 ≤ st.idleCount := by
          rw [hidle]; exact countPhaseFrom_mem st.entries 1 vic 0 st.capacity (by omega) (by omega) hp1
        have hmemb : (st.entries vic).backingBytes ≤ st.idleBytes := by
          rw [hib]; exact sumPhaseBytesFrom_mem st.entries 1 vic 0 st.capacity (by omega) (by omega) hp1
        have hmeml : (st.entries vic).backingBytes ≤ st.liveBytes := by
          rw [hlb]; exact sumLiveBytesFrom_mem st.entries vic 0 st.capacity (by omega) (by omega) (by omega)
        have hc1 := countPhase_set st.entries 1 vic st.capacity emptyEntry hvic'
        have hc2 := countPhase_set st.entries 2 vic st.capacity emptyEntry hvic'
        have hsb := sumPhaseBytes_set st.entries 1 vic st.capacity emptyEntry hvic'
        have hsl := sumLiveBytes_set st.entries vic st.capacity emptyEntry hvic'
        have hc1_eq : countPhase (setEntry st.entries vic emptyEntry) 1 st.capacity + 1 = countPhase st.entries 1 st.capacity := by
          simpa [hp1, emptyEntry] using hc1
        have hc2_eq : countPhase (setEntry st.entries vic emptyEntry) 2 st.capacity = countPhase st.entries 2 st.capacity := by
          simpa [hp1, emptyEntry] using hc2
        have hsb_eq : sumPhaseBytes (setEntry st.entries vic emptyEntry) 1 st.capacity + (st.entries vic).backingBytes =
                      sumPhaseBytes st.entries 1 st.capacity := by
          simpa [hp1, emptyEntry] using hsb
        have hsl_eq : sumLiveBytes (setEntry st.entries vic emptyEntry) st.capacity + (st.entries vic).backingBytes =
                      sumLiveBytes st.entries st.capacity := by
          simpa [hp1, emptyEntry] using hsl
        let st1 : StagingState :=
          { st with
            idleCount := st.idleCount - 1
            idleBytes := st.idleBytes - (st.entries vic).backingBytes
            liveBytes := st.liveBytes - (st.entries vic).backingBytes
            entries := setEntry st.entries vic emptyEntry }
        let fx1 : StagingEffects :=
          { fx with
            released := fx.released + 1
            evicted := fx.evicted + 1
            releasedBytes := fx.releasedBytes + (st.entries vic).backingBytes
            releaseMask := fx.releaseMask ||| (1 <<< vic) }
        have hwf1 : StagingWF st1 := by
          dsimp only [StagingWF, st1]
          refine ⟨fun h => absurd h hopen, fun _ => ⟨hvc, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩⟩
          · intro i hi; unfold setEntry
            by_cases h : i = vic
            · simp [h, EntryValid, emptyEntry]
            · simp [h]; exact hev i hi
          · intro i hi; unfold setEntry
            have h : i ≠ vic := by omega
            simp [h]; exact hhi i hi
        have hih := ih st1 fx1 hwf1 hopen (by dsimp only [st1]; omega)
        dsimp only at hih ⊢
        obtain ⟨hwf2, hcap2, hin2, hfit2, hcnt2, hlb2, ha2, hab2, hpres2, hrev2⟩ := hih
        dsimp only [st1, fx1] at hcnt2 hlb2 ha2 hab2
        refine ⟨hwf2, hcap2, hin2, hfit2, by omega, by omega, ha2, hab2, ?_, ?_⟩
        · intro k hk2
          have hkne : k ≠ vic := by intro heq; subst heq; omega
          have hk2' : (st1.entries k).phase = 2 := by simp [st1, setEntry, hkne, hk2]
          rw [hpres2 k hk2']
          simp [st1, setEntry, hkne]
        · intro k hk2
          have heq := hrev2 k hk2
          rw [heq] at hk2 ⊢
          by_cases h : k = vic
          · simp [st1, setEntry, h, emptyEntry] at hk2
          · simp [st1, setEntry, h]

theorem retire_props (st : StagingState) (entryIdx slot gen : Nat) (hwf : StagingWF st) :
    let (st', fx) := stagingRetire st entryIdx slot gen
    StagingWF st' ∧ st'.capacity = st.capacity ∧
    st'.inUseCount + st'.idleCount + fx.released = st.inUseCount + st.idleCount + fx.allocated ∧
    st'.liveBytes + fx.releasedBytes = st.liveBytes + fx.allocatedBytes ∧
    (∀ k, k ≠ entryIdx → (st.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (∀ k, (st'.entries k).phase = 2 → st'.entries k = st.entries k) ∧
    (validCapacity st.capacity = true → entryIdx < st.capacity → slot < st.capacity → gen ≠ 0 →
      (st.entries entryIdx).phase = 2 → (st.entries entryIdx).ownerSlot = slot →
      (st.entries entryIdx).ownerGen = gen →
      st'.inUseCount + 1 = st.inUseCount ∧ (st'.entries entryIdx).phase ≠ 2 ∧
      fx.allocated = 0 ∧ fx.allocatedBytes = 0) := by
  unfold stagingRetire; dsimp only
  split
  · rename_i hg; dsimp only [zeroFx]
    refine ⟨hwf, rfl, by omega, by omega, fun _ _ _ => rfl, fun _ _ => rfl, ?_⟩
    intro hvc hi hs hgn _ _ _
    simp [hvc, Nat.not_le.mpr hi, Nat.not_le.mpr hs, hgn] at hg
  · rename_i hg
    have hvc : validCapacity st.capacity = true := by revert hg; cases validCapacity st.capacity <;> simp
    have hcap0 : st.capacity ≠ 0 := by unfold validCapacity at hvc; simp at hvc; omega
    simp only [hvc, Bool.not_true, Bool.false_or, Bool.or_eq_true, decide_eq_true_eq, beq_iff_eq, not_or] at hg
    have hidx : entryIdx < st.capacity := by omega
    split
    · rename_i hbad; dsimp only [zeroFx]
      refine ⟨hwf, rfl, by omega, by omega, fun _ _ _ => rfl, fun _ _ => rfl, ?_⟩
      intro _ _ _ _ hp2 hos hog
      simp [hp2, hos, hog] at hbad
    · rename_i hbad
      have hp2 : (st.entries entryIdx).phase = 2 := by
        simp only [Bool.or_eq_true, bne_iff_ne, not_or] at hbad; omega
      obtain ⟨_, hev, hhi, hin, hidle, hib, hlb, hcapb, hocc, hhwe, hhwb⟩ := hwf.2 hcap0
      have he_valid := hev entryIdx hidx
      have he2 : ((st.entries entryIdx).kind = 1 ∨ (st.entries entryIdx).kind = 2) ∧
                 0 < (st.entries entryIdx).backingBytes ∧
                 (st.entries entryIdx).backingBytes = (st.entries entryIdx).dstPitch * (st.entries entryIdx).height := by
        rcases he_valid with h0 | h1 | h2
        · omega
        · omega
        · exact ⟨h2.2.1, h2.2.2.2.2.1, h2.2.2.2.2.2⟩
      split
      · rename_i hover; dsimp only
        have hmem2 : 1 ≤ st.inUseCount := by
          rw [hin]; exact countPhaseFrom_mem st.entries 2 entryIdx 0 st.capacity (by omega) (by omega) hp2
        have hmeml : (st.entries entryIdx).backingBytes ≤ st.liveBytes := by
          rw [hlb]; exact sumLiveBytesFrom_mem st.entries entryIdx 0 st.capacity (by omega) (by omega) (by omega)
        have hc1 := countPhase_set st.entries 1 entryIdx st.capacity emptyEntry hidx
        have hc2 := countPhase_set st.entries 2 entryIdx st.capacity emptyEntry hidx
        have hsb := sumPhaseBytes_set st.entries 1 entryIdx st.capacity emptyEntry hidx
        have hsl := sumLiveBytes_set st.entries entryIdx st.capacity emptyEntry hidx
        have hc1_eq : countPhase (setEntry st.entries entryIdx emptyEntry) 1 st.capacity = countPhase st.entries 1 st.capacity := by
          simpa [hp2, emptyEntry] using hc1
        have hc2_eq : countPhase (setEntry st.entries entryIdx emptyEntry) 2 st.capacity + 1 = countPhase st.entries 2 st.capacity := by
          simpa [hp2, emptyEntry] using hc2
        have hsb_eq : sumPhaseBytes (setEntry st.entries entryIdx emptyEntry) 1 st.capacity = sumPhaseBytes st.entries 1 st.capacity := by
          simpa [hp2, emptyEntry] using hsb
        have hsl_eq : sumLiveBytes (setEntry st.entries entryIdx emptyEntry) st.capacity + (st.entries entryIdx).backingBytes =
                      sumLiveBytes st.entries st.capacity := by
          simpa [hp2, emptyEntry] using hsl
        dsimp only [StagingWF]
        refine ⟨⟨fun h => absurd h hcap0, fun _ => ⟨hvc, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega, by omega, by omega⟩⟩,
                rfl, by omega, by omega, ?_, ?_, ?_⟩
        · intro i hi; unfold setEntry
          by_cases h : i = entryIdx
          · simp [h, EntryValid, emptyEntry]
          · simp [h]; exact hev i hi
        · intro i hi; unfold setEntry
          have h : i ≠ entryIdx := by omega
          simp [h]; exact hhi i hi
        · intro k hkne _; unfold setEntry; simp [hkne]
        · intro k hk2; unfold setEntry at hk2 ⊢
          by_cases h : k = entryIdx
          · simp [h, emptyEntry] at hk2
          · simp [h]
        · intro _ _ _ _ _ _ _; unfold setEntry; exact ⟨by omega, by simp [emptyEntry], rfl, rfl⟩
      · rename_i hover; dsimp only
        have hble : (st.entries entryIdx).backingBytes ≤ copyIdleMaxBytes := by omega
        have hloop := retireEvictLoop_props st.capacity st (st.entries entryIdx).backingBytes zeroFx hwf hcap0 hble (by omega)
        dsimp only at hloop ⊢
        obtain ⟨hwf1, hcap1, hin1, hfit1, hcnt1, hlb1, ha1, hab1, hpres1, hrev1⟩ := hloop
        let st1 := (retireEvictLoop st.capacity st (st.entries entryIdx).backingBytes zeroFx).1
        have hopen1 : st1.capacity ≠ 0 := by dsimp only [st1]; omega
        obtain ⟨hvc1, hev1, hhi1, hin1c, hidle1c, hib1c, hlb1c, hcapb1, hocc1, hhwe1, hhwb1⟩ := hwf1.2 hopen1
        have he1_eq : st1.entries entryIdx = st.entries entryIdx := hpres1 entryIdx hp2
        have he1_p2 : (st1.entries entryIdx).phase = 2 := by rw [he1_eq]; exact hp2
        have hidx1 : entryIdx < st1.capacity := by dsimp only [st1]; omega
        let seq := if st1.nextSeq < maxU64 then st1.nextSeq + 1 else maxU64
        let e2 : StagingEntry := { st1.entries entryIdx with phase := 1, ownerSlot := 0, ownerGen := 0, lastUsedSeq := seq }
        have hmem2 : 1 ≤ st1.inUseCount := by
          rw [hin1c]; exact countPhaseFrom_mem st1.entries 2 entryIdx 0 st1.capacity (by omega) (by omega) he1_p2
        have hc1 := countPhase_set st1.entries 1 entryIdx st1.capacity e2 hidx1
        have hc2 := countPhase_set st1.entries 2 entryIdx st1.capacity e2 hidx1
        have hsb := sumPhaseBytes_set st1.entries 1 entryIdx st1.capacity e2 hidx1
        have hsl := sumLiveBytes_set st1.entries entryIdx st1.capacity e2 hidx1
        have hc1_eq : countPhase (setEntry st1.entries entryIdx e2) 1 st1.capacity = countPhase st1.entries 1 st1.capacity + 1 := by
          simpa [e2, he1_p2] using hc1
        have hc2_eq : countPhase (setEntry st1.entries entryIdx e2) 2 st1.capacity + 1 = countPhase st1.entries 2 st1.capacity := by
          simpa [e2, he1_p2] using hc2
        have hsb_eq : sumPhaseBytes (setEntry st1.entries entryIdx e2) 1 st1.capacity =
                      sumPhaseBytes st1.entries 1 st1.capacity + (st.entries entryIdx).backingBytes := by
          have hsb' : sumPhaseBytes (setEntry st1.entries entryIdx e2) 1 st1.capacity =
                      sumPhaseBytes st1.entries 1 st1.capacity + (st1.entries entryIdx).backingBytes := by
            simpa [e2, he1_p2] using hsb
          rw [he1_eq] at hsb'; exact hsb'
        have hsl_eq : sumLiveBytes (setEntry st1.entries entryIdx e2) st1.capacity = sumLiveBytes st1.entries st1.capacity := by
          have hsl' : sumLiveBytes (setEntry st1.entries entryIdx e2) st1.capacity + (st1.entries entryIdx).backingBytes =
                      sumLiveBytes st1.entries st1.capacity + (st1.entries entryIdx).backingBytes := by
            simpa [e2, he1_p2] using hsl
          omega
        have he2_kind : e2.kind = 1 ∨ e2.kind = 2 := by simp [e2, he1_eq, he2.1]
        have he2_pos : 0 < e2.backingBytes := by simp [e2, he1_eq, he2.2.1]
        have he2_le : e2.backingBytes ≤ copyIdleMaxBytes := by simp [e2, he1_eq, hble]
        have he2_mul : e2.backingBytes = e2.dstPitch * e2.height := by simp [e2, he1_eq, he2.2.2]
        have hz_a : zeroFx.allocated = 0 := rfl
        have hz_r : zeroFx.released = 0 := rfl
        have hz_ab : zeroFx.allocatedBytes = 0 := rfl
        have hz_rb : zeroFx.releasedBytes = 0 := rfl
        dsimp only [e2, seq, st1] at hin1c hidle1c hib1c hlb1c hcapb1 hocc1 hhwe1 hhwb1 hmem2 hc1_eq hc2_eq hsb_eq hsl_eq he2_kind he2_pos he2_le he2_mul
        dsimp only [StagingWF]
        refine ⟨⟨fun h => absurd h hopen1, fun _ => ⟨hvc1, ?_, ?_, by omega, by omega,
                by omega, by omega, by omega, by omega, by omega, by omega⟩⟩,
                hcap1, by omega, by omega, ?_, ?_, ?_⟩
        · intro i hi; unfold setEntry
          by_cases h : i = entryIdx
          · simp only [h, ↓reduceIte]
            exact Or.inr (Or.inl ⟨rfl, he2_kind, rfl, rfl, he2_pos, he2_le, he2_mul⟩)
          · simp only [h, ↓reduceIte]; exact hev1 i hi
        · intro i hi; unfold setEntry
          have h : i ≠ entryIdx := by omega
          simp [h]; exact hhi1 i hi
        · intro k hkne hk2; unfold setEntry; simp only [hkne, ↓reduceIte]; exact hpres1 k hk2
        · intro k hk2; unfold setEntry at hk2 ⊢
          by_cases h : k = entryIdx
          · simp only [h, ↓reduceIte] at hk2; omega
          · simp only [h, ↓reduceIte] at hk2 ⊢; exact hrev1 k hk2
        · intro _ _ _ _ _ _ _; unfold setEntry; exact ⟨by omega, by simp, ha1, hab1⟩

theorem close_props (st : StagingState) (hwf : StagingWF st) :
    let (st', fx) := stagingClose st
    StagingWF st' ∧
    st'.inUseCount + st'.idleCount + fx.released = st.inUseCount + st.idleCount + fx.allocated ∧
    st'.liveBytes + fx.releasedBytes = st.liveBytes + fx.allocatedBytes ∧
    (st.inUseCount = 0 →
      st' = emptyStagingState ∧ st'.idleCount = 0 ∧ st'.liveBytes = 0 ∧
      fx.released = st.idleCount ∧ fx.releasedBytes = st.liveBytes) := by
  unfold stagingClose; dsimp only
  split
  · rename_i hvc; dsimp only [zeroFx]
    have h0 : st.capacity = 0 := by
      by_cases hcz : st.capacity = 0
      · exact hcz
      · exfalso; have h1 := (hwf.2 hcz).1; simp [h1] at hvc
    obtain ⟨hin, hidle, _, hlb, _⟩ := hwf.1 h0
    have hwf0 : StagingWF emptyStagingState :=
      ⟨fun _ => ⟨rfl, rfl, rfl, rfl, fun _ => rfl⟩, fun h => absurd rfl h⟩
    exact ⟨hwf0, by simp [emptyStagingState]; omega, by simp [emptyStagingState]; omega,
           fun _ => ⟨rfl, rfl, rfl, by omega, by omega⟩⟩
  · rename_i hvc
    have hvc' : validCapacity st.capacity = true := by simpa using hvc
    have hopen : st.capacity ≠ 0 := by unfold validCapacity at hvc'; simp at hvc'; omega
    split
    · rename_i hin0; dsimp only [zeroFx]
      have hne : st.inUseCount ≠ 0 := by simpa using hin0
      exact ⟨hwf, by omega, by omega, fun h => absurd h hne⟩
    · rename_i hin0; dsimp only
      have hz : st.inUseCount = 0 := by simpa using hin0
      obtain ⟨_, hev, _, hin, hidle, hib, hlb, _, _, _, _⟩ := hwf.2 hopen
      have hc20 : countPhaseFrom st.entries 2 0 st.capacity = 0 := by dsimp only [countPhase] at hin; omega
      have hno2 := (count_zero_iff_forall_ne st.entries 2 0 st.capacity).mp hc20
      have hsum20 : sumPhaseBytesFrom st.entries 2 0 st.capacity = 0 := by
        have aux : ∀ i rem, (∀ k, i ≤ k → k < i + rem → (st.entries k).phase ≠ 2) →
                   sumPhaseBytesFrom st.entries 2 i rem = 0 := by
          intro i rem hall
          induction rem generalizing i with
          | zero => simp [sumPhaseBytesFrom]
          | succ r' ih' =>
            simp only [sumPhaseBytesFrom]
            have hi := hall i (by omega) (by omega)
            simp [hi, ih' (i + 1) (fun k hk1 hk2 => hall k (by omega) (by omega))]
        exact aux 0 st.capacity (fun k hk1 hk2 => hno2 k hk1 hk2)
      have hlive_eq := sumLive_eq_idle_plus_inUse st.entries 0 st.capacity
        (fun k _ hk2 => entryValid_phase_le_2 (hev k (by omega)))
      dsimp only [countPhase] at hidle
      dsimp only [sumPhaseBytes] at hib
      dsimp only [sumLiveBytes] at hlb
      have hcs := closeScanLoop_spec st.entries 0 st.capacity zeroFx
      have hcs_a : (closeScanLoop st.entries 0 st.capacity zeroFx).allocated = 0 := hcs.1
      have hcs_r : (closeScanLoop st.entries 0 st.capacity zeroFx).released = countPhaseFrom st.entries 1 0 st.capacity := by
        simpa [zeroFx] using hcs.2.1
      have hcs_ab : (closeScanLoop st.entries 0 st.capacity zeroFx).allocatedBytes = 0 := hcs.2.2.1
      have hcs_rb : (closeScanLoop st.entries 0 st.capacity zeroFx).releasedBytes = sumPhaseBytesFrom st.entries 1 0 st.capacity := by
        simpa [zeroFx] using hcs.2.2.2
      have hwf0 : StagingWF emptyStagingState :=
        ⟨fun _ => ⟨rfl, rfl, rfl, rfl, fun _ => rfl⟩, fun h => absurd rfl h⟩
      refine ⟨hwf0, ?_, ?_, fun _ => ⟨rfl, rfl, rfl, by omega, by omega⟩⟩
      · simp only [emptyStagingState]; omega
      · simp only [emptyStagingState]; omega

/-! ## Theorems 7, 8, 9, 10 -/

theorem closedCoupled_wf : WellFormed closedCoupled := by
  refine ⟨⟨fun _ => ⟨rfl, rfl, rfl, rfl, fun _ => rfl⟩, fun h => absurd rfl h⟩,
          rfl, by simp [closedCoupled], fun _ _ => ⟨rfl, rfl⟩,
          fun s hs => by simp [closedCoupled] at hs,
          fun k hk => by simp [closedCoupled] at hk,
          Nat.le_refl 0, rfl, Nat.le_refl 0, rfl, Nat.le_refl 0, rfl⟩

theorem retireCopyIfNeeded_wf (cs : CoupledState) (slot : Nat) (hwf : WellFormed cs)
    (hopen : cs.owner ≠ 0) (hslot : slot < cs.cap)
    (hlive : 1 ≤ (cs.slots slot).phase ∧ (cs.slots slot).phase ≤ 3) :
    let sl := cs.slots slot
    let csVac := { cs with slots := setSlot cs.slots slot ⟨0, sl.gen, 0⟩ }
    WellFormed (retireCopyIfNeeded csVac slot).1 := by
  obtain ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩ := hwf
  have hcap0 : cs.cap ≠ 0 := fun h => hopen (hown.mpr h)
  have hstcap0 : cs.st.capacity ≠ 0 := by omega
  have hvc := (hstwf.2 hstcap0).1
  unfold retireCopyIfNeeded; dsimp only
  rcases hlt slot hslot with hvac | hdir | hcopy
  · omega
  · have hmap0 : cs.slotMap slot = 0 := hdir.2.2.2.2
    simp only [hmap0, ↓reduceIte]
    dsimp only [WellFormed]
    refine ⟨hstwf, hcap, hown, ?_, ?_, ?_, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · intro s hs; unfold setSlot
      have hne : s ≠ slot := by omega
      simp only [hne, ↓reduceIte]; exact hge s hs
    · intro s hs; unfold setSlot
      by_cases heq : s = slot
      · subst heq; simp [hmap0]
      · simp only [heq, ↓reduceIte]; exact hlt s hs
    · intro k hk hp2
      have hr := hrev k hk hp2
      have hne : (cs.st.entries k).ownerSlot ≠ slot := by
        intro heq; have := hr.2.2.2.1; rw [heq] at this; omega
      unfold setSlot; simp only [hne, ↓reduceIte]; exact hr
  · rcases hcopy with ⟨_, _, hgen, _, k, hkcap, hmap, hkp2, hkos, hkog⟩
    have hne0 : ¬ (k + 1 = 0) := by omega
    have hgen_eq : (setSlot cs.slots slot ⟨0, (cs.slots slot).gen, 0⟩ slot).gen = (cs.slots slot).gen := by
      unfold setSlot; simp
    simp only [hmap, hne0, ↓reduceIte, Nat.add_sub_cancel, hgen_eq]
    have hret := retire_props cs.st k slot (cs.slots slot).gen hstwf
    dsimp only at hret
    obtain ⟨hstwf', hcap', hcnt', hlb', hpres', hrev', hsucc⟩ := hret
    have ⟨hin_dec, hknp2, hfx_a, hfx_ab⟩ := hsucc hvc (by omega) (by omega) (by omega) hkp2 hkos hkog
    dsimp only [WellFormed, applyPhysFx]
    refine ⟨hstwf', by omega, hown, ?_, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega⟩
    · intro s hs; unfold setSlot setMap
      have hne : s ≠ slot := by omega
      simp only [hne, ↓reduceIte]; exact hge s hs
    · intro s hs; unfold setSlot setMap
      by_cases heq : s = slot
      · subst heq; simp
      · simp only [heq, ↓reduceIte]
        rcases hlt s hs with h1 | h2 | h3
        · exact Or.inl h1
        · exact Or.inr (Or.inl h2)
        · rcases h3 with ⟨p1, p2, p3, p4, k', hk', hm', hkp', hkos', hkog'⟩
          have hkne : k' ≠ k := by intro h; subst h; exact heq (by omega)
          have heq' := hpres' k' hkne hkp'
          exact Or.inr (Or.inr ⟨p1, p2, p3, p4, k', hk', hm', by rw [heq']; exact hkp',
                                by rw [heq']; exact hkos', by rw [heq']; exact hkog'⟩)
    · intro k' hk' hp2'
      have heq' := hrev' k' hp2'
      have hkne : k' ≠ k := by intro h; subst h; exact hknp2 hp2'
      have hp2_orig : (cs.st.entries k').phase = 2 := by rw [← heq']; exact hp2'
      have hr := hrev k' hk' hp2_orig
      have hos_ne : (cs.st.entries k').ownerSlot ≠ slot := by
        intro h
        have hmap_eq : cs.slotMap slot = k' + 1 := by rw [← h]; exact hr.2.2.2.2.2
        omega
      rw [heq']
      unfold setSlot setMap
      simp only [hos_ne, ↓reduceIte]
      exact hr

/-- Theorem 7: Every coupled transition (open, acquire Direct/Copy hit/miss/evict/abort,
    draw, cancel Ready/Bound, poll pending/terminal, destroy busy/ok, and out-of-domain no-op
    commits) preserves WellFormed (I1–I6). -/
theorem step_preserves_well_formed (cs : CoupledState) (act : CoupledAction) (hwf : WellFormed cs) :
    WellFormed (coupledStep cs act).1 := by
  obtain ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩ := hwf
  cases act with
  | openPool cap =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg; dsimp only
      have hown0 : cs.owner = 0 := by revert hg; cases cs.owner <;> simp
      have hvc : validCapacity cap = true := by revert hg; simp only [hown0]; cases validCapacity cap <;> simp
      have hcap0 : cs.cap = 0 := hown.mp hown0
      have hst0 := hstwf.1 (by omega)
      have hcap_pos : cap ≠ 0 := by unfold validCapacity at hvc; simp at hvc; omega
      have hopen_wf : StagingWF (stagingOpen cap) := by
        unfold stagingOpen; simp only [hvc, ↓reduceIte]
        dsimp only [StagingWF, emptyStagingState]
        refine ⟨fun h => absurd h hcap_pos, fun _ => ⟨hvc, fun _ _ => Or.inl ⟨rfl, rfl⟩,
                fun _ _ => rfl, ?_, ?_, ?_, ?_, by dsimp only [copyIdleMaxBytes]; omega, by omega, by omega, by omega⟩⟩
        · have aux : ∀ i rem, countPhaseFrom (fun _ => emptyEntry) 2 i rem = 0 := by
            intro i rem; induction rem generalizing i with
            | zero => rfl
            | succ r ih => simp [countPhaseFrom, emptyEntry]; exact ih (i + 1)
          exact (aux 0 cap).symm
        · have aux : ∀ i rem, countPhaseFrom (fun _ => emptyEntry) 1 i rem = 0 := by
            intro i rem; induction rem generalizing i with
            | zero => rfl
            | succ r ih => simp [countPhaseFrom, emptyEntry]; exact ih (i + 1)
          exact (aux 0 cap).symm
        · have aux : ∀ i rem, sumPhaseBytesFrom (fun _ => emptyEntry) 1 i rem = 0 := by
            intro i rem; induction rem generalizing i with
            | zero => rfl
            | succ r ih => simp [sumPhaseBytesFrom, emptyEntry]; exact ih (i + 1)
          exact (aux 0 cap).symm
        · have aux : ∀ i rem, sumLiveBytesFrom (fun _ => emptyEntry) i rem = 0 := by
            intro i rem; induction rem generalizing i with
            | zero => rfl
            | succ r ih => simp [sumLiveBytesFrom, emptyEntry]; exact ih (i + 1)
          exact (aux 0 cap).symm
      dsimp only [WellFormed]
      refine ⟨hopen_wf, by simp [stagingOpen, hvc], by omega,
              fun _ _ => ⟨rfl, rfl⟩,
              fun _ _ => Or.inl ⟨rfl, rfl, rfl⟩,
              fun k _ hp2 => by simp [stagingOpen, hvc, emptyStagingState, emptyEntry] at hp2,
              hpa, by simp [stagingOpen, hvc, emptyStagingState]; omega,
              hpb, by simp [stagingOpen, hvc, emptyStagingState]; omega,
              hla, by simp [stagingOpen, hvc, emptyStagingState]; omega⟩
  | acquireDirect slot =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg; dsimp only
      simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, not_or] at hg
      have hslot : slot < cs.cap := by omega
      have hph0 : (cs.slots slot).phase = 0 := by omega
      have hmap0 : cs.slotMap slot = 0 := by
        rcases hlt slot hslot with h1 | h2 | h3
        · exact h1.2.2
        · omega
        · omega
      dsimp only [WellFormed]
      refine ⟨hstwf, hcap, hown, ?_, ?_, ?_, hpa, hpc, hpb, hpbc, hla, hlc⟩
      · intro s hs; unfold setSlot
        have hne : s ≠ slot := by omega
        simp only [hne, ↓reduceIte]; exact hge s hs
      · intro s hs; unfold setSlot
        by_cases heq : s = slot
        · subst heq; exact Or.inr (Or.inl ⟨by simp, by simp, by simp, by simp, hmap0⟩)
        · simp only [heq, ↓reduceIte]; exact hlt s hs
      · intro k hk hp2
        have hr := hrev k hk hp2
        have hne : (cs.st.entries k).ownerSlot ≠ slot := by
          intro h; have := hr.2.1; rw [h] at this; omega
        unfold setSlot; simp only [hne, ↓reduceIte]; exact hr
  | acquireCopyOk slot plan =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg
      simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, Bool.not_eq_true', not_or] at hg
      have hown_ne : cs.owner ≠ 0 := hg.1.1.1
      have hcap0 : cs.cap ≠ 0 := fun h => hown_ne (hown.mpr h)
      have hslot : slot < cs.cap := by omega
      have hph0 : (cs.slots slot).phase = 0 := by omega
      have hvpb : validPlanBool plan = true := by
        cases hvb : validPlanBool plan
        · exfalso; exact hg.2 hvb
        · rfl
      have hvp : validPlan plan := (validPlanBool_iff plan).mp hvpb
      let prep := stagingPrepare cs.st plan
      split
      · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
      · rename_i hpm0; dsimp only
        have hpm_ne : prep.mode ≠ 0 := by simpa using hpm0
        have hvc := (hstwf.2 (by omega)).1
        have hev_orig := (hstwf.2 (by omega)).2.1
        have hprep_spec : prep.index < cs.st.capacity ∧
            ((prep.mode = 1 ∧ matchesPlan (cs.st.entries prep.index) plan = true) ∨
             (prep.mode = 2 ∧ (cs.st.entries prep.index).phase = 0) ∨
             (prep.mode = 3 ∧ (cs.st.entries prep.index).phase = 1)) := by
          unfold prep stagingPrepare at hpm_ne ⊢
          simp only [hvc, hvpb, Bool.not_true, Bool.or_self, Bool.false_eq_true, ↓reduceIte] at hpm_ne ⊢
          cases hh : scanHitLoop cs.st.entries plan 0 cs.st.capacity none with
          | some val =>
            rcases val with ⟨idx, seq⟩
            dsimp only
            have ⟨h1, h2⟩ := scanHitLoop_spec cs.st.entries plan 0 cs.st.capacity none (fun _ _ h => by simp at h) idx seq hh
            exact ⟨by omega, Or.inl ⟨rfl, h2⟩⟩
          | none =>
            simp only [hh] at hpm_ne ⊢
            cases he : scanEmptyLoop cs.st.entries 0 cs.st.capacity with
            | some idx =>
              dsimp only
              have ⟨_, h1, h2⟩ := (scanEmptyLoop_spec cs.st.entries 0 cs.st.capacity).1 idx he
              exact ⟨by omega, Or.inr (Or.inl ⟨rfl, h2⟩)⟩
            | none =>
              simp only [he] at hpm_ne ⊢
              cases hl : scanLruIdleLoop cs.st.entries 0 cs.st.capacity none with
              | some val =>
                rcases val with ⟨idx, seq⟩
                dsimp only
                have ⟨h1, h2⟩ := (scanLruIdleLoop_spec cs.st.entries 0 cs.st.capacity none (fun _ _ h => by simp at h)).1 idx seq hl
                exact ⟨by omega, Or.inr (Or.inr ⟨rfl, h2⟩)⟩
              | none => simp [hl] at hpm_ne
        let st1 := (if prep.mode == 3 then stagingEvictForMiss cs.st prep else (cs.st, zeroFx)).1
        let evFx := (if prep.mode == 3 then stagingEvictForMiss cs.st prep else (cs.st, zeroFx)).2
        have hst1_props : StagingWF st1 ∧ st1.capacity = cs.st.capacity ∧ st1.inUseCount = cs.st.inUseCount ∧
            st1.inUseCount + st1.idleCount + evFx.released = cs.st.inUseCount + cs.st.idleCount + evFx.allocated ∧
            st1.liveBytes + evFx.releasedBytes = cs.st.liveBytes + evFx.allocatedBytes ∧
            (∀ k, (cs.st.entries k).phase = 2 → st1.entries k = cs.st.entries k) ∧
            (∀ k, (st1.entries k).phase = 2 → st1.entries k = cs.st.entries k) ∧
            (prep.mode = 3 → (st1.entries prep.index).phase = 0) := by
          dsimp only [st1, evFx]
          split
          · rename_i hm3
            have hm3' : prep.mode = 3 := by simpa using hm3
            have hp1 : (cs.st.entries prep.index).phase = 1 := by
              rcases hprep_spec.2 with h1 | h2 | h3 <;> omega
            have hev := evictForMiss_props cs.st prep hstwf
            dsimp only at hev
            exact ⟨hev.1, hev.2.1, hev.2.2.1, hev.2.2.2.1, hev.2.2.2.2.1, hev.2.2.2.2.2.1, hev.2.2.2.2.2.2.1,
                   fun _ => hev.2.2.2.2.2.2.2 hm3' hprep_spec.1 hp1⟩
          · rename_i hm3; dsimp only [zeroFx]
            have hm3' : prep.mode ≠ 3 := by simpa using hm3
            exact ⟨hstwf, rfl, rfl, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl, fun h => absurd h hm3'⟩
        obtain ⟨hst1_wf, hst1_cap, hst1_in, hst1_cnt, hst1_lb, hst1_pres, hst1_rev, hst1_emp⟩ := hst1_props
        have hno_own1 : hasOwnerSlotLoop st1.entries slot 0 st1.capacity = false := by
          cases ht : hasOwnerSlotLoop st1.entries slot 0 st1.capacity
          · rfl
          · exfalso
            obtain ⟨k, _, hk, hp2, hos⟩ := (hasOwnerSlotLoop_spec st1.entries slot 0 st1.capacity).mp ht
            have heq := hst1_rev k hp2
            have hp2' : (cs.st.entries k).phase = 2 := by rw [← heq]; exact hp2
            have hos' : (cs.st.entries k).ownerSlot = slot := by rw [← heq]; exact hos
            have hr := hrev k (by omega) hp2'
            dsimp only at hr
            rw [hos'] at hr; omega
        let g := (cs.slots slot).gen + 1
        have hcm := commit_props st1 prep plan slot g hst1_wf
        dsimp only at hcm
        obtain ⟨hst2_wf, hst2_cap, hst2_cnt, hst2_lb, hst2_pres, _⟩ := hcm
        let st2 := (stagingCommit st1 prep plan slot g).1
        let cmFx := (stagingCommit st1 prep plan slot g).2
        have hcommit_eff : st2.inUseCount = st1.inUseCount + 1 ∧
            (st2.entries prep.index).phase = 2 ∧
            (st2.entries prep.index).ownerSlot = slot ∧
            (st2.entries prep.index).ownerGen = g ∧
            (∀ k, k ≠ prep.index → st2.entries k = st1.entries k) := by
          unfold st2 stagingCommit
          have hg2 : (!validCapacity st1.capacity || !validPlanBool plan || prep.index >= st1.capacity ||
                      slot >= st1.capacity || g == 0 || hasOwnerSlotLoop st1.entries slot 0 st1.capacity) = false := by
            have hidx1 : prep.index < st1.capacity := by omega
            have hslot1 : slot < st1.capacity := by omega
            have hvc1 : validCapacity st1.capacity = true := by rw [hst1_cap]; exact hvc
            have hg_ne0 : (g == 0) = false := by simp [g]
            simp [hvc1, hvpb, Nat.not_le.mpr hidx1, Nat.not_le.mpr hslot1, hg_ne0, hno_own1]
          simp only [hg2, Bool.false_eq_true, ↓reduceIte]
          rcases hprep_spec.2 with ⟨hm1, hmat⟩ | ⟨hm2, hp0⟩ | ⟨hm3, _⟩
          · have hst1_eq : st1 = cs.st := by simp [st1, hm1]
            simp only [hm1, beq_self_eq_true, ↓reduceIte]
            unfold matchesPlan at hmat
            simp only [Bool.and_eq_true, beq_iff_eq] at hmat
            obtain ⟨⟨⟨⟨he_p, he_k⟩, he_w⟩, he_h⟩, he_dp⟩ := hmat
            have he_val := hev_orig prep.index hprep_spec.1
            have he_mul : (cs.st.entries prep.index).backingBytes = (cs.st.entries prep.index).dstPitch * (cs.st.entries prep.index).height := by
              rcases he_val with h0 | h1 | h2
              · omega
              · exact h1.2.2.2.2.2.2
              · omega
            have hp_mul : plan.backingBytes = plan.dstPitch * plan.height := by
              rcases hvp.2.2.2.2.2 with h1 | h2
              · exact h1.2.2.2.2
              · rw [h2.2.2.1, h2.2.1]
            have he_bb : (st1.entries prep.index).backingBytes = plan.backingBytes := by
              rw [hst1_eq, he_mul, he_dp, he_h, hp_mul]
            have hnbad : ((st1.entries prep.index).phase != 1 || (st1.entries prep.index).kind != plan.kind ||
                          (st1.entries prep.index).width != plan.width || (st1.entries prep.index).height != plan.height ||
                          (st1.entries prep.index).dstPitch != plan.dstPitch ||
                          (st1.entries prep.index).backingBytes != plan.backingBytes) = false := by
              simp [hst1_eq, he_p, he_k, he_w, he_h, he_dp, he_bb.symm]
            simp only [hnbad, Bool.false_eq_true, ↓reduceIte]
            exact ⟨trivial, by unfold setEntry; simp, by unfold setEntry; simp, by unfold setEntry; simp,
                   fun k hne => by unfold setEntry; simp [hne]⟩
          · have hst1_eq : st1 = cs.st := by simp [st1, hm2]
            simp only [hm2, show (2 == 1) = false by rfl, Bool.false_eq_true, ↓reduceIte,
                       show (2 == 2 || 2 == 3) = true by rfl, hst1_eq, hp0, show (0 != 0) = false by rfl]
            exact ⟨trivial, by unfold setEntry; simp, by unfold setEntry; simp, by unfold setEntry; simp,
                   fun k hne => by unfold setEntry; simp [hne]⟩
          · have hp0' : (st1.entries prep.index).phase = 0 := hst1_emp hm3
            simp only [hm3, show (3 == 1) = false by rfl, Bool.false_eq_true, ↓reduceIte,
                       show (3 == 2 || 3 == 3) = true by rfl, hp0', show (0 != 0) = false by rfl]
            exact ⟨trivial, by unfold setEntry; simp, by unfold setEntry; simp, by unfold setEntry; simp,
                   fun k hne => by unfold setEntry; simp [hne]⟩
        obtain ⟨hin2, hp2_new, hos_new, hog_new, hother2⟩ := hcommit_eff
        dsimp only [st2, cmFx, st1, evFx, g, prep] at hst2_cap hst2_cnt hst2_lb hin2 hp2_new hos_new hog_new hother2 hst1_cap hst1_in hst1_cnt hst1_lb hprep_spec
        dsimp only [WellFormed, applyPhysFx, addStagingFx]
        refine ⟨hst2_wf, by omega, hown, ?_, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega⟩
        · intro s hs; unfold setSlot setMap
          have hne : s ≠ slot := by omega
          simp only [hne, ↓reduceIte]; exact hge s hs
        · intro s hs; unfold setSlot setMap
          by_cases heq : s = slot
          · subst heq
            exact Or.inr (Or.inr ⟨by simp, by simp, by simp, by simp, prep.index, by dsimp only [prep]; omega, by dsimp only [prep]; simp, hp2_new, hos_new, by simp only [↓reduceIte]; exact hog_new⟩)
          · simp only [heq, ↓reduceIte]
            rcases hlt s hs with h1 | h2 | h3
            · exact Or.inl h1
            · exact Or.inr (Or.inl h2)
            · rcases h3 with ⟨p1, p2, p3, p4, k', hk', hm', hkp', hkos', hkog'⟩
              have heq1 := hst1_pres k' hkp'
              have hkp1 : (st1.entries k').phase = 2 := by rw [heq1]; exact hkp'
              have heq2 := hst2_pres k' hkp1
              exact Or.inr (Or.inr ⟨p1, p2, p3, p4, k', hk', hm', by rw [heq2, heq1]; exact hkp',
                                    by rw [heq2, heq1]; exact hkos', by rw [heq2, heq1]; exact hkog'⟩)
        · intro k hk hp2'
          by_cases hki : k = prep.index
          · subst hki
            dsimp only [prep]
            unfold setSlot setMap
            simp only [hos_new, ↓reduceIte]
            exact ⟨hslot, by simp, by simp, by simp, hog_new.symm, by simp⟩
          · have heq2 := hother2 k hki
            have hp2_1 : (st1.entries k).phase = 2 := by rw [← heq2]; exact hp2'
            have heq1 := hst1_rev k hp2_1
            have hp2_0 : (cs.st.entries k).phase = 2 := by rw [← heq1]; exact hp2_1
            have hr := hrev k hk hp2_0
            dsimp only at hr
            have hos_ne : (cs.st.entries k).ownerSlot ≠ slot := by intro h; rw [h] at hr; omega
            rw [heq2, heq1]
            unfold setSlot setMap
            simp only [hos_ne, ↓reduceIte]
            exact hr
  | acquireCopyAbort slot plan failStage =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · let prep := stagingPrepare cs.st plan
      split
      · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
      · dsimp only
        let st1 := (if prep.mode == 3 then stagingEvictForMiss cs.st prep else (cs.st, zeroFx)).1
        let evFx := (if prep.mode == 3 then stagingEvictForMiss cs.st prep else (cs.st, zeroFx)).2
        have hst1 : StagingWF st1 ∧ st1.capacity = cs.st.capacity ∧ st1.inUseCount = cs.st.inUseCount ∧
            st1.inUseCount + st1.idleCount + evFx.released = cs.st.inUseCount + cs.st.idleCount + evFx.allocated ∧
            st1.liveBytes + evFx.releasedBytes = cs.st.liveBytes + evFx.allocatedBytes ∧
            (∀ k, (cs.st.entries k).phase = 2 → st1.entries k = cs.st.entries k) ∧
            (∀ k, (st1.entries k).phase = 2 → st1.entries k = cs.st.entries k) := by
          dsimp only [st1, evFx]
          split
          · have hev := evictForMiss_props cs.st prep hstwf; dsimp only at hev
            exact ⟨hev.1, hev.2.1, hev.2.2.1, hev.2.2.2.1, hev.2.2.2.2.1, hev.2.2.2.2.2.1, hev.2.2.2.2.2.2.1⟩
          · dsimp only [zeroFx]
            exact ⟨hstwf, rfl, rfl, by omega, by omega, fun _ _ => rfl, fun _ _ => rfl⟩
        obtain ⟨hst1_wf, hst1_cap, hst1_in, hst1_cnt, hst1_lb, hst1_pres, hst1_rev⟩ := hst1
        let af := (if prep.mode == 1 then if failStage == 2 then (false, true) else (false, false)
                   else if failStage == 1 then (true, false) else (false, false)).1
        let ir := (if prep.mode == 1 then if failStage == 2 then (false, true) else (false, false)
                   else if failStage == 1 then (true, false) else (false, false)).2
        have hab := abort_props st1 prep af ir plan hst1_wf
        dsimp only at hab
        obtain ⟨hst2_wf, hst2_cap, hst2_in, _, hst2_cnt, hst2_lb, hst2_pres, hst2_rev, _, _⟩ := hab
        dsimp only [af, ir, st1, evFx, prep] at hst2_cap hst2_in hst2_cnt hst2_lb hst1_cap hst1_in hst1_cnt hst1_lb
        dsimp only [WellFormed, applyPhysFx, addStagingFx]
        refine ⟨hst2_wf, by omega, hown, hge, ?_, ?_, by omega, by omega, by omega, by omega, by omega, by omega⟩
        · intro s hs
          rcases hlt s hs with h1 | h2 | h3
          · exact Or.inl h1
          · exact Or.inr (Or.inl h2)
          · rcases h3 with ⟨p1, p2, p3, p4, k', hk', hm', hkp', hkos', hkog'⟩
            have heq1 := hst1_pres k' hkp'
            have hkp1 : (st1.entries k').phase = 2 := by rw [heq1]; exact hkp'
            have heq2 := hst2_pres k' hkp1
            exact Or.inr (Or.inr ⟨p1, p2, p3, p4, k', hk', hm', by rw [heq2, heq1]; exact hkp',
                                  by rw [heq2, heq1]; exact hkos', by rw [heq2, heq1]; exact hkog'⟩)
        · intro k hk hp2'
          have heq2 := hst2_rev k hp2'
          have hp2_1 : (st1.entries k).phase = 2 := by rw [← heq2]; exact hp2'
          have heq1 := hst1_rev k hp2_1
          have hp2_0 : (cs.st.entries k).phase = 2 := by rw [← heq1]; exact hp2_1
          rw [heq2, heq1]
          exact hrev k hk hp2_0
  | draw slot =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg; dsimp only
      simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, not_or] at hg
      have hslot : slot < cs.cap := by omega
      have hph1 : (cs.slots slot).phase = 1 := by omega
      dsimp only [WellFormed]
      refine ⟨hstwf, hcap, hown, ?_, ?_, ?_, hpa, hpc, hpb, hpbc, hla, hlc⟩
      · intro s hs; unfold setSlot
        have hne : s ≠ slot := by omega
        simp only [hne, ↓reduceIte]; exact hge s hs
      · intro s hs; unfold setSlot
        by_cases heq : s = slot
        · subst heq; simp only [↓reduceIte]
          rcases hlt s hs with h1 | h2 | h3
          · omega
          · exact Or.inr (Or.inl ⟨by omega, by omega, h2.2.2.1, h2.2.2.2.1, h2.2.2.2.2⟩)
          · rcases h3 with ⟨_, _, hgen, hpath, k, hk, hmap, hkp, hkos, hkog⟩
            exact Or.inr (Or.inr ⟨by omega, by omega, hgen, hpath, k, hk, hmap, hkp, hkos, hkog⟩)
        · simp only [heq, ↓reduceIte]; exact hlt s hs
      · intro k hk hp2
        have hr := hrev k hk hp2
        unfold setSlot
        by_cases heq : (cs.st.entries k).ownerSlot = slot
        · simp only [heq, ↓reduceIte] at hr ⊢
          exact ⟨hr.1, by omega, by omega, hr.2.2.2.1, hr.2.2.2.2.1, hr.2.2.2.2.2⟩
        · simp only [heq, ↓reduceIte]; exact hr
  | cancelReady slot =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg
      simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, not_or] at hg
      exact retireCopyIfNeeded_wf cs slot ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
        hg.1.1 (by omega) ⟨by omega, by omega⟩
  | cancelBoundDiscard slot =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg
      simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, not_or] at hg
      exact retireCopyIfNeeded_wf cs slot ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
        hg.1.1 (by omega) ⟨by omega, by omega⟩
  | pollSubmit slot =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg; dsimp only
      simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, not_or] at hg
      have hslot : slot < cs.cap := by omega
      have hph2 : (cs.slots slot).phase = 2 := by omega
      dsimp only [WellFormed]
      refine ⟨hstwf, hcap, hown, ?_, ?_, ?_, hpa, hpc, hpb, hpbc, hla, hlc⟩
      · intro s hs; unfold setSlot
        have hne : s ≠ slot := by omega
        simp only [hne, ↓reduceIte]; exact hge s hs
      · intro s hs; unfold setSlot
        by_cases heq : s = slot
        · subst heq; simp only [↓reduceIte]
          rcases hlt s hs with h1 | h2 | h3
          · omega
          · exact Or.inr (Or.inl ⟨by omega, by omega, h2.2.2.1, h2.2.2.2.1, h2.2.2.2.2⟩)
          · rcases h3 with ⟨_, _, hgen, hpath, k, hk, hmap, hkp, hkos, hkog⟩
            exact Or.inr (Or.inr ⟨by omega, by omega, hgen, hpath, k, hk, hmap, hkp, hkos, hkog⟩)
        · simp only [heq, ↓reduceIte]; exact hlt s hs
      · intro k hk hp2
        have hr := hrev k hk hp2
        unfold setSlot
        by_cases heq : (cs.st.entries k).ownerSlot = slot
        · simp only [heq, ↓reduceIte] at hr ⊢
          exact ⟨hr.1, by omega, by omega, hr.2.2.2.1, hr.2.2.2.2.1, hr.2.2.2.2.2⟩
        · simp only [heq, ↓reduceIte]; exact hr
  | pollTerminal slot =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg
      simp only [Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, bne_iff_ne, not_or] at hg
      have hph23 : (cs.slots slot).phase = 2 ∨ (cs.slots slot).phase = 3 := by
        by_cases h2 : (cs.slots slot).phase = 2
        · exact Or.inl h2
        · by_cases h3 : (cs.slots slot).phase = 3
          · exact Or.inr h3
          · exfalso; exact hg.2 ⟨h2, h3⟩
      exact retireCopyIfNeeded_wf cs slot ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
        hg.1.1 (by omega) ⟨by omega, by omega⟩
  | destroy =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hown0
      split
      · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
      · rename_i hlive; dsimp only
        have hlive_f : hasLiveSlotLoop cs.slots 0 cs.cap = false := by
          cases hv : hasLiveSlotLoop cs.slots 0 cs.cap
          · rfl
          · exfalso; exact hlive hv
        have hall_vac := (hasLiveSlotLoop_false_iff cs.slots 0 cs.cap).mp hlive_f
        have hcap0 : cs.cap ≠ 0 := fun h => hown0 (hown.mpr h)
        have hst_in0 : cs.st.inUseCount = 0 := by
          have hin := (hstwf.2 (by omega)).2.2.2.1
          have hc0 : countPhaseFrom cs.st.entries 2 0 cs.st.capacity = 0 := by
            rw [count_zero_iff_forall_ne]
            intro k _ hk hp2
            have hr := hrev k (by omega) hp2
            have hv := hall_vac (cs.st.entries k).ownerSlot (by omega) (by omega)
            omega
          dsimp only [countPhase] at hin; omega
        have hcl := close_props cs.st hstwf
        dsimp only at hcl
        obtain ⟨hstwf', hcnt', hlb', hdrain⟩ := hcl
        obtain ⟨hemp', hidle0, hlb0, hfx_r, hfx_rb⟩ := hdrain hst_in0
        have hfx_a : (stagingClose cs.st).2.allocated = 0 ∧ (stagingClose cs.st).2.allocatedBytes = 0 := by
          unfold stagingClose
          have hvc := (hstwf.2 (by omega)).1
          simp [hvc, hst_in0, closeScanLoop_spec, zeroFx]
        dsimp only [WellFormed, applyPhysFx]
        refine ⟨hstwf', by rw [hemp']; rfl, by simp, fun _ _ => ⟨rfl, rfl⟩,
                fun _ hs => by omega, fun _ hk => by omega,
                by omega, by rw [hemp']; simp [emptyStagingState]; omega,
                by omega, by rw [hemp']; simp [emptyStagingState]; omega,
                hla, by rw [hemp']; simp [emptyStagingState]; omega⟩
  | noopBadCommit prep plan slot gen =>
    unfold coupledStep; dsimp only
    split
    · exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩
    · rename_i hg; dsimp only
      simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, beq_iff_eq, not_or] at hg
      have hm3 : prep.mode = 3 := by omega
      have hne0 : (cs.st.entries prep.index).phase ≠ 0 := hg.2
      have hcm := commit_props cs.st prep plan slot gen hstwf
      dsimp only at hcm
      have ⟨hst_eq, hfx_eq⟩ := hcm.2.2.2.2.2 hm3 hne0
      rw [hst_eq, hfx_eq]
      simp only [applyPhysFx, zeroFx, Nat.add_zero]
      exact ⟨hstwf, hcap, hown, hge, hlt, hrev, hpa, hpc, hpb, hpbc, hla, hlc⟩

/-- Theorem 8: Neither stagingPrepare (Hit/Alloc_Evict), stagingEvictForMiss, stagingCommit,
    stagingAbort, nor stagingRetire's eviction loop ever selects or mutates an In_Use entry
    (other than the retiring entry itself in stagingRetire); and stagingCommit with Alloc_Evict
    on a non-Empty entry is a strict no-op. -/
theorem no_live_overwrite_or_evict (st : StagingState) (p : StagingPlan) (prep : StagingPrep)
    (slot gen entryIdx : Nat) (af ir : Bool) (hwf : StagingWF st) :
    ((stagingPrepare st p).mode = 1 ∨ (stagingPrepare st p).mode = 3 →
      (st.entries (stagingPrepare st p).index).phase = 1) ∧
    (∀ k, (st.entries k).phase = 2 → (stagingEvictForMiss st prep).1.entries k = st.entries k) ∧
    (∀ k, (st.entries k).phase = 2 → (stagingCommit st prep p slot gen).1.entries k = st.entries k) ∧
    (∀ k, (st.entries k).phase = 2 → (stagingAbort st prep af ir p).1.entries k = st.entries k) ∧
    (∀ k, k ≠ entryIdx → (st.entries k).phase = 2 → (stagingRetire st entryIdx slot gen).1.entries k = st.entries k) ∧
    (prep.mode = 3 → (st.entries prep.index).phase ≠ 0 →
      stagingCommit st prep p slot gen = (st, zeroFx)) := by
  refine ⟨?_, (evictForMiss_props st prep hwf).2.2.2.2.2.1,
          (commit_props st prep p slot gen hwf).2.2.2.2.1,
          (abort_props st prep af ir p hwf).2.2.2.2.2.2.1,
          (retire_props st entryIdx slot gen hwf).2.2.2.2.1,
          fun hm3 hne => Prod.ext ((commit_props st prep p slot gen hwf).2.2.2.2.2 hm3 hne).1
                                  ((commit_props st prep p slot gen hwf).2.2.2.2.2 hm3 hne).2⟩
  intro hmode
  unfold stagingPrepare at hmode ⊢
  split at hmode
  · simp at hmode
  · rename_i hg
    rw [ite_eq_right_iff.mpr (fun hc => absurd hc hg)]
    cases hh : scanHitLoop st.entries p 0 st.capacity none with
    | some val =>
      rcases val with ⟨idx, seq⟩
      have ⟨_, hmat⟩ := scanHitLoop_spec st.entries p 0 st.capacity none (fun _ _ h => by simp at h) idx seq hh
      unfold matchesPlan at hmat
      simp only [Bool.and_eq_true, beq_iff_eq] at hmat
      exact hmat.1.1.1.1
    | none =>
      simp only [hh] at hmode ⊢
      cases he : scanEmptyLoop st.entries 0 st.capacity with
      | some idx => simp [he] at hmode
      | none =>
        simp only [he] at hmode ⊢
        cases hl : scanLruIdleLoop st.entries 0 st.capacity none with
        | some val =>
          rcases val with ⟨idx, seq⟩
          exact ((scanLruIdleLoop_spec st.entries 0 st.capacity none (fun _ _ h => by simp at h)).1 idx seq hl).2
        | none => simp [hl] at hmode

/-- Theorem 9: Every staging transition obeys exact entry & byte conservation; stagingAbort
    preserves inUseCount and never increases liveBytes, with exact releaseMask semantics;
    and stagingClose drains all Idle entries when inUseCount = 0. -/
theorem conservation_and_rollback (st : StagingState) (p : StagingPlan) (prep : StagingPrep)
    (slot gen entryIdx : Nat) (af ir : Bool) (hwf : StagingWF st) :
    (let (s1, f1) := stagingEvictForMiss st prep
     s1.inUseCount + s1.idleCount + f1.released = st.inUseCount + st.idleCount + f1.allocated ∧
     s1.liveBytes + f1.releasedBytes = st.liveBytes + f1.allocatedBytes) ∧
    (let (s2, f2) := stagingCommit st prep p slot gen
     s2.inUseCount + s2.idleCount + f2.released = st.inUseCount + st.idleCount + f2.allocated ∧
     s2.liveBytes + f2.releasedBytes = st.liveBytes + f2.allocatedBytes) ∧
    (let (s3, f3) := stagingAbort st prep af ir p
     s3.inUseCount = st.inUseCount ∧ s3.liveBytes ≤ st.liveBytes ∧
     s3.inUseCount + s3.idleCount + f3.released = st.inUseCount + st.idleCount + f3.allocated ∧
     s3.liveBytes + f3.releasedBytes = st.liveBytes + f3.allocatedBytes ∧
     (af = true → f3.releaseMask = 0) ∧
     (af = false → ir = true → validCapacity st.capacity = true → prep.index < st.capacity →
      prep.mode = 1 → (st.entries prep.index).phase = 1 → f3.releaseMask = 1 <<< prep.index)) ∧
    (let (s4, f4) := stagingRetire st entryIdx slot gen
     s4.inUseCount + s4.idleCount + f4.released = st.inUseCount + st.idleCount + f4.allocated ∧
     s4.liveBytes + f4.releasedBytes = st.liveBytes + f4.allocatedBytes) ∧
    (let (s5, f5) := stagingClose st
     s5.inUseCount + s5.idleCount + f5.released = st.inUseCount + st.idleCount + f5.allocated ∧
     s5.liveBytes + f5.releasedBytes = st.liveBytes + f5.allocatedBytes ∧
     (st.inUseCount = 0 → s5.idleCount = 0 ∧ s5.liveBytes = 0 ∧
      f5.released = st.idleCount ∧ f5.releasedBytes = st.liveBytes)) := by
  have he := evictForMiss_props st prep hwf
  have hc := commit_props st prep p slot gen hwf
  have ha := abort_props st prep af ir p hwf
  have hr := retire_props st entryIdx slot gen hwf
  have hcl := close_props st hwf
  exact ⟨⟨he.2.2.2.1, he.2.2.2.2.1⟩,
         ⟨hc.2.2.1, hc.2.2.2.1⟩,
         ⟨ha.2.2.1, ha.2.2.2.1, ha.2.2.2.2.1, ha.2.2.2.2.2.1,
          ha.2.2.2.2.2.2.2.2.1, ha.2.2.2.2.2.2.2.2.2⟩,
         ⟨hr.2.2.1, hr.2.2.2.1⟩,
         ⟨hcl.2.1, hcl.2.2.1, fun hz =>
           let ⟨_, hi0, hl0, hfr, hfrb⟩ := hcl.2.2.2 hz
           ⟨hi0, hl0, hfr, hfrb⟩⟩⟩

def runTrace : CoupledState → List CoupledAction → CoupledState
  | cs, [] => cs
  | cs, a :: rest => runTrace (coupledStep cs a).1 rest

/-- Theorem 10: Inductive trace preservation from the closed initial state over arbitrary
    finite action sequences: WellFormed, data-race freedom, and physical/logical conservation
    hold at every state, and closing the pool balances all physical and logical ledgers to 0. -/
theorem trace_preservation (acts : List CoupledAction) :
    let final := runTrace closedCoupled acts
    WellFormed final ∧
    (final.owner = 0 →
      final.physAlloc = final.physRel ∧
      final.physAllocB = final.physRelB ∧
      final.logUpAcq = final.logUpRel) := by
  have haux : ∀ (cs : CoupledState) (xs : List CoupledAction), WellFormed cs → WellFormed (runTrace cs xs) := by
    intro cs xs
    induction xs generalizing cs with
    | nil => intro h; exact h
    | cons a rest ih =>
      intro h
      exact ih (coupledStep cs a).1 (step_preserves_well_formed cs a h)
  have hwf := haux closedCoupled acts closedCoupled_wf
  refine ⟨hwf, ?_⟩
  intro hclosed
  obtain ⟨hstwf, hcap, hown, _, _, _, hpa, hpc, hpb, hpbc, hla, hlc⟩ := hwf
  have hc0 : (runTrace closedCoupled acts).cap = 0 := hown.mp hclosed
  have hst0 := hstwf.1 (by omega)
  omega

/-! ## Canonical TSV Vector Emitter (`lean --run`) -/

def joinNat (xs : List Nat) : String := String.intercalate "\t" (xs.map toString)

def cellsOf (line : String) : Option (String × List Nat) :=
  match line.splitOn "\t" with
  | [] => none
  | tag :: rest => (rest.mapM String.toNat?).map fun ns => (tag, ns)

def planRow : List Nat → Option String
  | [w, h, srcPitch, unified, linearAlign, maxBufferLen, forceTiled] =>
    let p := planCopyStaging w h srcPitch unified linearAlign maxBufferLen forceTiled
    let c := if p.contiguous then 1 else 0
    some ("P\t" ++ joinNat [w, h, srcPitch, unified, linearAlign, maxBufferLen, forceTiled,
      p.kind, p.width, p.height, p.rowBytes, p.dstPitch, p.backingBytes, c])
  | _ => none

def decodeEntry : List Nat → StagingEntry
  | [ph, k, w, h, dp, bb, os, og, seq] => ⟨ph, k, w, h, dp, bb, os, og, seq⟩
  | _ => emptyEntry

def encodeEntry (e : StagingEntry) : List Nat :=
  [e.phase, e.kind, e.width, e.height, e.dstPitch, e.backingBytes, e.ownerSlot, e.ownerGen, e.lastUsedSeq]

def encodeState3 (st : StagingState) : List Nat :=
  [st.capacity, st.nextSeq, st.inUseCount, st.idleCount, st.idleBytes, st.liveBytes,
   st.highWaterEntries, st.highWaterBytes] ++
  encodeEntry (st.entries 0) ++ encodeEntry (st.entries 1) ++ encodeEntry (st.entries 2)

def encodeFx (fx : StagingEffects) : List Nat :=
  [fx.allocated, fx.released, fx.reused, fx.evicted, fx.parked,
   fx.allocatedBytes, fx.releasedBytes, fx.releaseMask]

def stagingRow (ns : List Nat) : Option String :=
  if ns.length != 52 then none
  else
    let op := ns[0]!
    let capArg := ns[1]!
    let plan : StagingPlan := ⟨ns[2]!, ns[3]!, ns[4]!, ns[5]!, ns[6]!, ns[7]!, ns[8]! != 0⟩
    let prepIn : StagingPrep := ⟨ns[9]!, ns[10]!, ns[11]!⟩
    let slot := ns[12]!
    let gen := ns[13]!
    let allocFresh := ns[14]! != 0
    let invReused := ns[15]! != 0
    let entryIdx := ns[16]!
    let e0 := decodeEntry (ns.extract 25 34)
    let e1 := decodeEntry (ns.extract 34 43)
    let e2 := decodeEntry (ns.extract 43 52)
    let entriesFn : Nat → StagingEntry := fun i =>
      if i = 0 then e0 else if i = 1 then e1 else if i = 2 then e2 else emptyEntry
    let st : StagingState :=
      ⟨ns[17]!, ns[18]!, ns[19]!, ns[20]!, ns[21]!, ns[22]!, ns[23]!, ns[24]!, entriesFn⟩
    let (prepOut, stOut, fxOut) : StagingPrep × StagingState × StagingEffects :=
      match op with
      | 0 => (⟨0, 0, 0⟩, stagingOpen capArg, zeroFx)
      | 1 => (stagingPrepare st plan, st, zeroFx)
      | 2 =>
        let (s', f') := stagingEvictForMiss st prepIn
        (⟨0, 0, 0⟩, s', f')
      | 3 =>
        let (s', f') := stagingCommit st prepIn plan slot gen
        (⟨0, 0, 0⟩, s', f')
      | 4 =>
        let (s', f') := stagingAbort st prepIn allocFresh invReused plan
        (⟨0, 0, 0⟩, s', f')
      | 5 =>
        let (s', f') := stagingRetire st entryIdx slot gen
        (⟨0, 0, 0⟩, s', f')
      | 6 =>
        let (s', f') := stagingClose st
        (⟨0, 0, 0⟩, s', f')
      | 7 =>
        let pr := stagingPrepare st plan
        let (s1, f1) := if pr.mode == 3 then stagingEvictForMiss st pr else (st, zeroFx)
        let (s2, f2) := stagingCommit s1 pr plan slot gen
        (pr, s2, addStagingFx f1 f2)
      | 8 =>
        let pr := stagingPrepare st plan
        let (s1, f1) := if pr.mode == 3 then stagingEvictForMiss st pr else (st, zeroFx)
        let (s2, f2) := stagingAbort s1 pr true false plan
        (pr, s2, addStagingFx f1 f2)
      | _ => (⟨0, 0, 0⟩, st, zeroFx)
    let outCells := [prepOut.mode, prepOut.index, prepOut.evictBytes] ++ encodeFx fxOut ++ encodeState3 stOut
    some ("S\t" ++ joinNat (ns ++ outCells))

def runLine (line : String) : Except String String :=
  match cellsOf line with
  | none => .error s!"undecodable key row: {line}"
  | some ("P", ns) =>
    match planRow ns with
    | some r => .ok r
    | none => .error s!"bad plan key arity {ns.length}"
  | some ("S", ns) =>
    match stagingRow ns with
    | some r => .ok r
    | none => .error s!"bad staging key arity {ns.length}"
  | some (tag, _) => .error s!"unknown key tag {tag}"

end Gekko.PixelBuffer.Optimization

open Gekko.PixelBuffer.Optimization in
def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let text ← IO.FS.readFile path
    let mut bad := false
    for line in text.splitOn "\n" do
      if line.isEmpty then
        continue
      match runLine line with
      | .ok row => IO.println row
      | .error e =>
        IO.eprintln e
        bad := true
    return (if bad then 1 else 0)
  | _ =>
    IO.eprintln "usage: lean --run pixel_buffer/optimization/Staging.lean KEYS"
    return 2
