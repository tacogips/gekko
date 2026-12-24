/- Placement of an anchored popup on one axis pair, in integer device pixels. -/
namespace Gekko.Popup

inductive Flip | toFit | always | never
deriving DecidableEq
inductive Fit | preferred | flipped | clamped
deriving DecidableEq
inductive Align | start | center | fin
deriving DecidableEq

def fits (at' lo hi size : Int) : Bool := decide (lo ≤ at' ∧ at' + size ≤ hi)
def into (at' lo hi size : Int) : Int := max lo (min at' (hi - size))
def sizeOf (want lo hi : Int) : Int := min want (hi - lo)

/-- Position before (above, left of) or after (below, right of) the anchor. -/
def spot (a0 a1 size gap : Int) (after : Bool) : Int :=
  if after then a1 + gap else a0 - gap - size

structure Main where
  pos : Int
  after : Bool
  fit : Fit
deriving DecidableEq

def mainAxis (a0 a1 lo hi size gap : Int) (after : Bool) (flip : Flip) : Main :=
  let want := spot a0 a1 size gap after
  let other := spot a0 a1 size gap (!after)
  if fits want lo hi size then ⟨want, after, .preferred⟩
  else if flip ≠ .never ∧ fits other lo hi size then ⟨other, !after, .flipped⟩
  else if flip = .always then ⟨into other lo hi size, !after, .clamped⟩
  else ⟨into want lo hi size, after, .clamped⟩

def crossAxis (a0 a1 lo hi size : Int) (align : Align) : Int :=
  into (match align with
    | .start => a0
    | .center => (a0 + a1 - size) / 2
    | .fin => a1 - size) lo hi size

theorem size_spec (want lo hi : Int) (hw : 0 < want) (hr : lo < hi) :
    0 < sizeOf want lo hi ∧ sizeOf want lo hi ≤ want ∧ sizeOf want lo hi ≤ hi - lo := by
  unfold sizeOf; omega

theorem into_inside (at' lo hi size : Int) (h : size ≤ hi - lo) :
    lo ≤ into at' lo hi size ∧ into at' lo hi size + size ≤ hi := by
  unfold into; omega

theorem into_fixed (at' lo hi size : Int) (h : fits at' lo hi size = true) :
    into at' lo hi size = at' := by
  unfold fits at h; unfold into; simp at h; omega

/-- The popup is inside the inset safe area for every flip mode and side. -/
theorem main_inside (a0 a1 lo hi size gap : Int) (after : Bool) (flip : Flip)
    (h : size ≤ hi - lo) :
    let m := mainAxis a0 a1 lo hi size gap after flip
    lo ≤ m.pos ∧ m.pos + size ≤ hi := by
  unfold mainAxis
  dsimp only
  split
  · rename_i f; unfold fits at f; simpa using f
  · split
    · rename_i f; have := f.2; unfold fits at this; simpa using this
    · split <;> exact into_inside _ lo hi size h

/-- Unless clamped, the popup keeps the whole gap to the anchor on the reported side. -/
theorem main_clear (a0 a1 lo hi size gap : Int) (after : Bool) (flip : Flip) :
    (mainAxis a0 a1 lo hi size gap after flip).fit = .clamped ∨
    (mainAxis a0 a1 lo hi size gap after flip).pos =
      spot a0 a1 size gap (mainAxis a0 a1 lo hi size gap after flip).after := by
  unfold mainAxis
  dsimp only
  repeat' split
  all_goals simp

theorem spot_disjoint (a0 a1 size gap : Int) (hg : 0 ≤ gap) :
    a1 ≤ spot a0 a1 size gap true ∧ spot a0 a1 size gap false + size ≤ a0 := by
  unfold spot; simp; omega

/-- A side that fits is never given up: clamping needs both allowed sides to fail. -/
theorem main_clamped_only (a0 a1 lo hi size gap : Int) (after : Bool) (flip : Flip) :
    (mainAxis a0 a1 lo hi size gap after flip).fit = .clamped →
      fits (spot a0 a1 size gap after) lo hi size = false ∧
      (flip ≠ .never → fits (spot a0 a1 size gap (!after)) lo hi size = false) := by
  unfold mainAxis
  dsimp only
  split
  · simp
  · rename_i h1
    split
    · simp
    · rename_i h2
      intro _
      refine ⟨by simpa using h1, fun hn => ?_⟩
      cases hf : fits (spot a0 a1 size gap (!after)) lo hi size
      · rfl
      · exact absurd ⟨hn, hf⟩ h2

theorem main_prefers (a0 a1 lo hi size gap : Int) (after : Bool) (flip : Flip)
    (h : fits (spot a0 a1 size gap after) lo hi size = true) :
    mainAxis a0 a1 lo hi size gap after flip = ⟨spot a0 a1 size gap after, after, .preferred⟩ := by
  unfold mainAxis; simp [h]

theorem cross_inside (a0 a1 lo hi size : Int) (align : Align) (h : size ≤ hi - lo) :
    lo ≤ crossAxis a0 a1 lo hi size align ∧ crossAxis a0 a1 lo hi size align + size ≤ hi := by
  unfold crossAxis; exact into_inside _ lo hi size h

/-- The two rules the consumers use today are instances. Bukko `highlight_popover` (gap 6). -/
theorem always_above_is_highlight_popover (a b lo hi h : Int) :
    (mainAxis a b lo hi h 6 false .always).pos =
      if lo ≤ a - 6 - h ∧ a - 6 ≤ hi then a - 6 - h else max lo (min (b + 6) (hi - h)) := by
  unfold mainAxis spot fits into
  simp
  repeat' split
  all_goals first | rfl | omega | (simp; omega)

/-- Bukko `library_menu` (gap 4). -/
theorem to_fit_below_is_library_menu (a b lo hi h : Int) (hr : h ≤ hi - lo) :
    (mainAxis a b lo hi h 4 true .toFit).pos =
      if lo ≤ b + 4 ∧ b + 4 + h ≤ hi then b + 4
      else if lo ≤ a - 4 - h ∧ a - 4 - h + h ≤ hi then a - 4 - h
      else min (max (b + 4) lo) (hi - h) := by
  unfold mainAxis spot fits into
  simp
  repeat' split
  all_goals first | rfl | omega | (simp; omega)

end Gekko.Popup
