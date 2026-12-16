/- Independent integer decision model. Arithmetic is unbounded; the explicit
   endpoint limit models the checked i64 arithmetic in the renderer. -/
namespace Gekko.PixelBuffer.RegionModel

structure Rect where
  x : Int
  y : Int
  w : Int
  h : Int
  deriving Repr, DecidableEq

inductive Status where
  | ok | target | input | dimensions | overflow
  deriving Repr, DecidableEq

structure Plan where
  status : Status := .ok
  visible : Bool := false
  x : Int := 0
  y : Int := 0
  w : Int := 0
  h : Int := 0
  deriving Repr, DecidableEq

def maxI : Int := 9223372036854775807

def plan (tw th : Int) (d c : Rect) (orientation : Nat) : Plan :=
  if tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384 then { status := .target }
  else if orientation > 7 then { status := .input }
  else if d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0 then { status := .dimensions }
  else if d.x + d.w > maxI ∨ d.y + d.h > maxI ∨
          c.x + c.w > maxI ∨ c.y + c.h > maxI then { status := .overflow }
  else
    let lx := max 0 (max d.x c.x)
    let ly := max 0 (max d.y c.y)
    let hx := min tw (min (d.x + d.w) (c.x + c.w))
    let hy := min th (min (d.y + d.h) (c.y + c.h))
    if hx ≤ lx ∨ hy ≤ ly then {}
    else { visible := true, x := lx, y := ly, w := hx-lx, h := hy-ly }

/- UV axes retain the original destination size after clipping. -/
structure Axis where
  direction : Int
  start : Int
  denominator : Int
  deriving Repr, DecidableEq

def axes (d : Rect) (lx ly : Int) (orientation : Nat) : Axis × Axis :=
  let xf : Axis := ⟨1, lx - d.x, d.w⟩
  let xr : Axis := ⟨-1, d.x + d.w - lx - 1, d.w⟩
  let yf : Axis := ⟨2, ly - d.y, d.h⟩
  let yr : Axis := ⟨-2, d.y + d.h - ly - 1, d.h⟩
  match orientation with
  | 0 => (xf, yf)
  | 1 => (yf, xr)
  | 2 => (xr, yr)
  | 3 => (yr, xf)
  | 4 => (xr, yf)
  | 5 => (yr, xr)
  | 6 => (xf, yr)
  | _ => (yf, xf)

def sample (a : Axis) (lx ly px py : Int) : Int :=
  if a.direction = 1 then a.start + (px - lx)
  else if a.direction = -1 then a.start - (px - lx)
  else if a.direction = 2 then a.start + (py - ly)
  else a.start - (py - ly)

theorem axes_clip_invariant (d : Rect) (lx ly lx' ly' px py : Int) (o : Nat) :
    sample (axes d lx ly o).1 lx ly px py = sample (axes d lx' ly' o).1 lx' ly' px py ∧
    sample (axes d lx ly o).2 lx ly px py = sample (axes d lx' ly' o).2 lx' ly' px py := by
  simp only [axes]
  split <;> simp [sample] <;> omega

/- For a pixel inside the original destination, all eight orientations map
   both coordinates to valid source cells. This is independent of the clip
   origin: the renderer must retain the original destination dimensions. -/
theorem axes_sample_bounds (d : Rect) (lx ly px py : Int) (o : Nat)
    (xlo : d.x ≤ px) (xhi : px < d.x + d.w)
    (ylo : d.y ≤ py) (yhi : py < d.y + d.h) :
    0 ≤ sample (axes d lx ly o).1 lx ly px py ∧
    sample (axes d lx ly o).1 lx ly px py < (axes d lx ly o).1.denominator ∧
    0 ≤ sample (axes d lx ly o).2 lx ly px py ∧
    sample (axes d lx ly o).2 lx ly px py < (axes d lx ly o).2.denominator := by
  simp only [axes]
  split <;> simp [sample] <;> omega

/- A nonempty clipped intersection starts inside the original destination.
   Consequently both axis starts are representable source-cell indices, even
   when the original rectangle begins far outside the target. -/
theorem clipped_axes_start_bounds (d c : Rect) (tw th : Int) (o : Nat)
    (x_nonempty : max 0 (max d.x c.x) < min tw (min (d.x + d.w) (c.x + c.w)))
    (y_nonempty : max 0 (max d.y c.y) < min th (min (d.y + d.h) (c.y + c.h))) :
    let lx := max 0 (max d.x c.x)
    let ly := max 0 (max d.y c.y)
    0 ≤ sample (axes d lx ly o).1 lx ly lx ly ∧
    sample (axes d lx ly o).1 lx ly lx ly < (axes d lx ly o).1.denominator ∧
    0 ≤ sample (axes d lx ly o).2 lx ly lx ly ∧
    sample (axes d lx ly o).2 lx ly lx ly < (axes d lx ly o).2.denominator := by
  apply axes_sample_bounds
  all_goals omega

/- Every nonempty one-dimensional intersection is positive and remains
   inside the target, even when either input begins outside it. -/
theorem intersection_bounds (target dx cx de ce : Int)
    (nonempty : max 0 (max dx cx) < min target (min de ce)) :
    0 ≤ max 0 (max dx cx) ∧
    0 < min target (min de ce) - max 0 (max dx cx) ∧
    max 0 (max dx cx) +
      (min target (min de ce) - max 0 (max dx cx)) ≤ target := by
  omega

/- A visible interval is also contained in both input intervals.  Together
   with intersection_bounds this rules out drawing outside the destination,
   clip, or target, including when either origin is negative. -/
theorem intersection_input_bounds (target dx cx de ce : Int)
    : dx ≤ max 0 (max dx cx) ∧ cx ≤ max 0 (max dx cx) ∧
    min target (min de ce) ≤ de ∧ min target (min de ce) ≤ ce := by
  omega

theorem invalid_target (tw th : Int) (d c : Rect) (o : Nat)
    (bad : tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384) :
    plan tw th d c o = { status := .target } := by
  simp [plan, bad]

theorem invalid_orientation (tw th : Int) (d c : Rect) (o : Nat)
    (target : ¬ (tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384)) (bad : o > 7) :
    plan tw th d c o = { status := .input } := by
  simp [plan, target, bad]

theorem invalid_dimensions (tw th : Int) (d c : Rect) (o : Nat)
    (target : ¬ (tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384))
    (orientation : ¬ o > 7)
    (bad : d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0) :
    plan tw th d c o = { status := .dimensions } := by
  simp [plan, target, orientation, bad]

theorem endpoint_overflow (tw th : Int) (d c : Rect) (o : Nat)
    (target : ¬ (tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384))
    (orientation : ¬ o > 7)
    (dimensions : ¬ (d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0))
    (bad : d.x + d.w > maxI ∨ d.y + d.h > maxI ∨
           c.x + c.w > maxI ∨ c.y + c.h > maxI) :
    plan tw th d c o = { status := .overflow } := by
  simp [plan, target, orientation, dimensions, bad]

/- Empty intersections do not encode a draw, including when the rectangles
   merely touch at a half-open edge.  The hypotheses explicitly preserve the
   preceding rejection order. -/
theorem empty_intersection (tw th : Int) (d c : Rect) (o : Nat)
    (target : ¬ (tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384))
    (orientation : ¬ o > 7)
    (dimensions : ¬ (d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0))
    (overflow : ¬ (d.x + d.w > maxI ∨ d.y + d.h > maxI ∨
                    c.x + c.w > maxI ∨ c.y + c.h > maxI))
    (empty : min tw (min (d.x + d.w) (c.x + c.w)) ≤ max 0 (max d.x c.x) ∨
             min th (min (d.y + d.h) (c.y + c.h)) ≤ max 0 (max d.y c.y)) :
    plan tw th d c o = {} := by
  simp [plan, target, orientation, dimensions, overflow, empty]

/- The visible branch exposes exactly the intersection endpoints; its
   dimensions therefore use the same half-open bounds as the scissor. -/
theorem visible_plan (tw th : Int) (d c : Rect) (o : Nat)
    (target : ¬ (tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384))
    (orientation : ¬ o > 7)
    (dimensions : ¬ (d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0))
    (overflow : ¬ (d.x + d.w > maxI ∨ d.y + d.h > maxI ∨
                    c.x + c.w > maxI ∨ c.y + c.h > maxI))
    (x_visible : max 0 (max d.x c.x) < min tw (min (d.x + d.w) (c.x + c.w)))
    (y_visible : max 0 (max d.y c.y) < min th (min (d.y + d.h) (c.y + c.h))) :
    plan tw th d c o = {
      visible := true, x := max 0 (max d.x c.x), y := max 0 (max d.y c.y),
      w := min tw (min (d.x + d.w) (c.x + c.w)) - max 0 (max d.x c.x),
      h := min th (min (d.y + d.h) (c.y + c.h)) - max 0 (max d.y c.y) } := by
  simp [plan, target, orientation, dimensions, overflow, x_visible, y_visible]

/- The actual visible plan, not just the intermediate intersection, is
   contained in the target, destination and clip on both axes. -/
theorem visible_plan_containment (tw th : Int) (d c : Rect) (o : Nat)
    (target : ¬ (tw < 1 ∨ tw > 16384 ∨ th < 1 ∨ th > 16384))
    (orientation : ¬ o > 7)
    (dimensions : ¬ (d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0))
    (overflow : ¬ (d.x + d.w > maxI ∨ d.y + d.h > maxI ∨
                    c.x + c.w > maxI ∨ c.y + c.h > maxI))
    (x_visible : max 0 (max d.x c.x) < min tw (min (d.x + d.w) (c.x + c.w)))
    (y_visible : max 0 (max d.y c.y) < min th (min (d.y + d.h) (c.y + c.h))) :
    let p := plan tw th d c o
    0 ≤ p.x ∧ 0 ≤ p.y ∧ 0 < p.w ∧ 0 < p.h ∧
    d.x ≤ p.x ∧ d.y ≤ p.y ∧ c.x ≤ p.x ∧ c.y ≤ p.y ∧
    p.x + p.w ≤ tw ∧ p.y + p.h ≤ th ∧
    p.x + p.w ≤ d.x + d.w ∧ p.y + p.h ≤ d.y + d.h ∧
    p.x + p.w ≤ c.x + c.w ∧ p.y + p.h ≤ c.y + c.h := by
  rw [visible_plan tw th d c o target orientation dimensions overflow x_visible y_visible]
  simp only
  repeat' constructor <;> omega

/- Concrete boundary witnesses supplement the universally quantified lemmas.
   In particular, a clipped destination keeps its original UV denominator. -/
example : plan 4 2 ⟨-2, 0, 6, 2⟩ ⟨0, 0, 4, 2⟩ 0 =
    { visible := true, x := 0, y := 0, w := 4, h := 2 } := by decide

example : axes ⟨-2, 0, 6, 2⟩ 0 0 0 = (⟨1, 2, 6⟩, ⟨2, 0, 2⟩) := by decide

example : plan 4 2 ⟨0, 0, 2, 2⟩ ⟨2, 0, 2, 2⟩ 0 = {} := by decide

example : plan 4 2 ⟨maxI, 0, 1, 2⟩ ⟨0, 0, 4, 2⟩ 0 =
    { status := .overflow } := by decide

end Gekko.PixelBuffer.RegionModel
