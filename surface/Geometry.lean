/-
  Checked geometry and bounds decisions of the Gekko surface package
  (surface/design.md, "Geometry and correspondence"; surface/geometry.odin).

  Scope: the pure signed-integer decisions that production calls directly:
    extent_valid, resize_decision, composition_valid, probe_valid, raw_extent_ok.
  Each Odin procedure is compared with the executable definitions below, row by row, through
  surface/GeometryDriver.lean (SURFACE_GEOMETRY_ORACLE). These theorems do NOT cover GPU
  rasterization, floating-point conversion, native object lifetime or caller synchronization.

  Encoding. Odin bool inputs are the Nat codes 0/1. Decisions return Nat codes:
    ok decisions: 1 accept, 0 reject.   resize: 0 reject, 1 reuse, 2 allocate.
  Integers are Lean `Int`, so the minimum and maximum 64-bit values need no special case.
  The per-axis limit is 16384 (MAX_DIM). Only core Lean (`omega`, `split`); nothing is
  admitted. This file is pure: no main, IO or external implementation.
-/
namespace Gekko.Surface

/-! ## Extent -/

def extentCode (w h : Int) : Nat :=
  if 1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 then 1 else 0

theorem extent_iff (w h : Int) :
    extentCode w h = 1 ↔ (1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384) := by
  unfold extentCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

/-! ## Resize: reject an invalid request before equality; reuse iff live and equal -/

def resizeCode (live : Nat) (cw ch rw rh : Int) : Nat :=
  if rw < 1 ∨ 16384 < rw ∨ rh < 1 ∨ 16384 < rh then 0
  else if live = 1 ∧ cw = rw ∧ ch = rh then 1
  else 2

theorem resize_reject_iff (live : Nat) (cw ch rw rh : Int) :
    resizeCode live cw ch rw rh = 0 ↔ extentCode rw rh = 0 := by
  unfold resizeCode extentCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

theorem resize_reuse_iff (live : Nat) (cw ch rw rh : Int) :
    resizeCode live cw ch rw rh = 1 ↔
      (extentCode rw rh = 1 ∧ live = 1 ∧ cw = rw ∧ ch = rh) := by
  unfold resizeCode extentCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

theorem resize_allocate_iff (live : Nat) (cw ch rw rh : Int) :
    resizeCode live cw ch rw rh = 2 ↔
      (extentCode rw rh = 1 ∧ ¬ (live = 1 ∧ cw = rw ∧ ch = rh)) := by
  unfold resizeCode extentCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

/-- The three outcomes are exhaustive. -/
theorem resize_total (live : Nat) (cw ch rw rh : Int) :
    resizeCode live cw ch rw rh = 0 ∨ resizeCode live cw ch rw rh = 1 ∨
      resizeCode live cw ch rw rh = 2 := by
  unfold resizeCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

/-- A request that is never valid is never reused, even when it equals the current size. -/
theorem resize_invalid_never_reuses (live : Nat) (w h : Int)
    (_hbad : w < 1 ∨ 16384 < w ∨ h < 1 ∨ 16384 < h) : resizeCode live w h w h = 0 := by
  unfold resizeCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

/-! ## Composition: source, requested size and actual attachment agree pairwise -/

def composeCode (sw sh ww wh aw ah : Int) : Nat :=
  if 1 ≤ sw ∧ sw ≤ 16384 ∧ 1 ≤ sh ∧ sh ≤ 16384 ∧ ww = sw ∧ wh = sh ∧ aw = sw ∧ ah = sh
  then 1 else 0

theorem compose_iff (sw sh ww wh aw ah : Int) :
    composeCode sw sh ww wh aw ah = 1 ↔
      (1 ≤ sw ∧ sw ≤ 16384 ∧ 1 ≤ sh ∧ sh ≤ 16384 ∧ ww = sw ∧ wh = sh ∧ aw = sw ∧ ah = sh) := by
  unfold composeCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

/-- Pairwise agreement: the requested size also equals the actual attachment. -/
theorem compose_pairwise (sw sh ww wh aw ah : Int)
    (h : composeCode sw sh ww wh aw ah = 1) : ww = aw ∧ wh = ah := by
  unfold composeCode at h
  split at h <;> omega

/-- Accepted destinations are positive and subtracting one is safe. -/
theorem compose_positive (sw sh ww wh aw ah : Int)
    (h : composeCode sw sh ww wh aw ah = 1) :
    1 ≤ aw ∧ 1 ≤ ah ∧ 0 ≤ aw - 1 ∧ aw - 1 < aw ∧ 0 ≤ ah - 1 ∧ ah - 1 < ah ∧
      aw - 1 ≤ 16383 ∧ ah - 1 ≤ 16383 := by
  unfold composeCode at h
  split at h <;> omega

/-- The shader clamp `min(xy, extent - 1)` is the identity for every in-bounds pixel. -/
theorem clamp_identity (x w : Int) (_h0 : 0 ≤ x) (_h1 : x < w) : min x (w - 1) = x := by
  first
    | omega
    | exact Int.min_eq_left (by omega)

theorem clamp_identity_pixel (aw ah x y : Int) (hx0 : 0 ≤ x) (hx1 : x < aw) (hy0 : 0 ≤ y)
    (hy1 : y < ah) : min x (aw - 1) = x ∧ min y (ah - 1) = y :=
  ⟨clamp_identity x aw hx0 hx1, clamp_identity y ah hy0 hy1⟩

/-- For an accepted composition every pixel of the (equal) source is read unchanged. -/
theorem compose_clamp_identity (sw sh ww wh aw ah x y : Int)
    (h : composeCode sw sh ww wh aw ah = 1) (hx0 : 0 ≤ x) (hx1 : x < aw) (hy0 : 0 ≤ y)
    (hy1 : y < ah) : min x (sw - 1) = x ∧ min y (sh - 1) = y := by
  have e := (compose_iff sw sh ww wh aw ah).mp h
  obtain ⟨_, _, _, _, _, _, _haw, _hah⟩ := e
  have hx : x < sw := by omega
  have hy : y < sh := by omega
  exact clamp_identity_pixel sw sh x y hx0 hx hy0 hy

/-! ## Probe -/

def probeCode (w h x y : Int) : Nat :=
  if 1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 ∧ 0 ≤ x ∧ x < w ∧ 0 ≤ y ∧ y < h then 1 else 0

theorem probe_iff (w h x y : Int) :
    probeCode w h x y = 1 ↔
      (1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384 ∧ 0 ≤ x ∧ x < w ∧ 0 ≤ y ∧ y < h) := by
  unfold probeCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

/-- Accepted origins are nonnegative and representable, and the 1x1 region fits. -/
theorem probe_origin (w h x y : Int) (hp : probeCode w h x y = 1) :
    0 ≤ x ∧ 0 ≤ y ∧ x ≤ 16383 ∧ y ≤ 16383 ∧ x + 1 ≤ w ∧ y + 1 ≤ h := by
  unfold probeCode at hp
  split at hp <;> omega

/-! ## Raw unsigned attachment extents, guarded before any conversion to a signed int -/

def rawCode (w h : Nat) : Nat :=
  if w ≤ 16384 ∧ h ≤ 16384 then 1 else 0

theorem raw_iff (w h : Nat) : rawCode w h = 1 ↔ (w ≤ 16384 ∧ h ≤ 16384) := by
  unfold rawCode
  split <;> (try split) <;> (try split) <;> (try split) <;> omega

/-- An accepted raw extent converts to a signed value inside the extent limit. -/
theorem raw_convertible (w h : Nat) (hr : rawCode w h = 1) :
    (w : Int) ≤ 16384 ∧ (h : Int) ≤ 16384 ∧ 0 ≤ (w : Int) ∧ 0 ≤ (h : Int) := by
  unfold rawCode at hr
  split at hr <;> omega

end Gekko.Surface
