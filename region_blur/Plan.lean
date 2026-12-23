/-
  Integer plan of one blur axis (region_blur/plan.odin, design "Integer plan").

  Scope: the signed-integer decisions production calls: axis_plan (need and run intervals)
  and capacity_for, plus the index clamp the shader applies to every fetch. The Odin tests
  (region_blur/plan_test.odin) compare the production procedures with the rows PlanDriver.lean
  prints from these definitions. Lean does NOT cover floating-point weights, coverage,
  shader execution, rasterization or object lifetime.

  Integers are Lean `Int`; `/` by a positive divisor is floor division. Only core Lean
  (`omega`), nothing admitted.
-/
namespace Gekko.RegionBlur

/-- The six downsampling factors production chooses. -/
def Factor (f : Int) : Prop := f = 1 ∨ f = 2 ∨ f = 4 ∨ f = 8 ∨ f = 16 ∨ f = 32

/-- The cell read for source pixel `x`. -/
def cell (x f : Int) : Int := (2 * x + 1 - f) / (2 * f)

def needLo (x0 f : Int) : Int := if f = 1 then x0 else cell x0 f
def needHi (x1 f : Int) : Int := if f = 1 then x1 else cell (x1 - 1) f + 2
def runLo (x0 f h : Int) : Int := if f = 1 then max 0 (x0 - h) else needLo x0 f - h
def runHi (x1 extent f h : Int) : Int := if f = 1 then min extent (x1 + h) else needHi x1 f + h

def capacityOf (current need : Int) : Int := max current (min ((need + 63) / 64 * 64) 16384)

def clampIndex (i extent : Int) : Int := min (max i 0) (extent - 1)

/-- Every cell the resolve pass reads for a visible pixel lies in `need`. -/
theorem visible_cells_in_need (x x0 x1 f : Int) (hf : Factor f) (h0 : x0 ≤ x) (h1 : x < x1) :
    needLo x0 f ≤ cell x f ∧ cell x f < needHi x1 f ∧
      (f ≠ 1 → cell x f + 1 < needHi x1 f) := by
  rcases hf with rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [needLo, needHi, cell] <;> omega

/-- `need` lies inside `run`, and for `f > 1` so does `need` widened by the half width. -/
theorem need_in_run (x0 x1 extent f h : Int) (hf : Factor f) (hh : 1 ≤ h) (hh' : h ≤ 24)
    (h0 : 0 ≤ x0) (_h01 : x0 < x1) (h1 : x1 ≤ extent) :
    runLo x0 f h ≤ needLo x0 f ∧ needHi x1 f ≤ runHi x1 extent f h ∧
      (f ≠ 1 → runLo x0 f h ≤ needLo x0 f - h ∧ needHi x1 f + h ≤ runHi x1 extent f h) := by
  rcases hf with rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [runLo, runHi, needLo, needHi, cell] <;> omega

/-- For `f = 1` the run is trimmed to the source. -/
theorem full_resolution_run_inside (x0 x1 extent h : Int) (_h0 : 0 ≤ x0) (_h1 : x1 ≤ extent)
    (_h01 : x0 < x1) (_hh : 1 ≤ h) :
    0 ≤ runLo x0 1 h ∧ runHi x1 extent 1 h ≤ extent := by
  simp [runLo, runHi]; omega

/-- Both intervals are nonempty. -/
theorem intervals_nonempty (x0 x1 extent f h : Int) (hf : Factor f) (hh : 1 ≤ h)
    (h0 : 0 ≤ x0) (_h01 : x0 < x1) (h1 : x1 ≤ extent) :
    needLo x0 f < needHi x1 f ∧ runLo x0 f h < runHi x1 extent f h := by
  rcases hf with rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [runLo, runHi, needLo, needHi, cell] <;> omega

/-- For `f > 1`, `need` has at most `ceil(extent / f) + 2` cells. Floor division is not enough:
extent 7 at factor 4 needs 4 cells. -/
theorem need_bound (x0 x1 extent f : Int) (hf : Factor f) (hf1 : f ≠ 1)
    (h0 : 0 ≤ x0) (_h01 : x0 < x1) (h1 : x1 ≤ extent) :
    needHi x1 f - needLo x0 f ≤ (extent + f - 1) / f + 2 := by
  rcases hf with rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [needLo, needHi, cell] at * <;> omega

/-- Every texture extent (need and run widths) is at most 16384. -/
theorem extents_fit (x0 x1 extent f h : Int) (hf : Factor f) (hh : 1 ≤ h) (hh' : h ≤ 24)
    (h0 : 0 ≤ x0) (h01 : x0 < x1) (h1 : x1 ≤ extent) (hmax : extent ≤ 16384) :
    needHi x1 f - needLo x0 f ≤ 16384 ∧ runHi x1 extent f h - runLo x0 f h ≤ 16384 := by
  rcases hf with rfl | rfl | rfl | rfl | rfl | rfl <;>
    simp [runLo, runHi, needLo, needHi, cell] <;> omega

/-- Capacity covers the need, never shrinks and never exceeds the extent limit. -/
theorem capacity_bounds (current need : Int) (h0 : 0 ≤ current) (hc : current ≤ 16384)
    (hn : 0 ≤ need) (hm : need ≤ 16384) :
    need ≤ capacityOf current need ∧ current ≤ capacityOf current need ∧
      capacityOf current need ≤ 16384 := by
  unfold capacityOf; omega

/-- A clamped index is always inside the source. -/
theorem clamp_inside (i extent : Int) (he : 1 ≤ extent) :
    0 ≤ clampIndex i extent ∧ clampIndex i extent < extent := by
  unfold clampIndex; omega

end Gekko.RegionBlur
