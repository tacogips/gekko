import ScopedClip
open Gekko.PixelBuffer.ScopedClip

structure Rect where
  x : Int
  y : Int
  w : Int
  h : Int
deriving Repr, DecidableEq

def zeroRect : Rect := ⟨0, 0, 0, 0⟩

structure Case where
  gate : Int
  preflight : Int
  tw : Int
  th : Int
  orient : Int
  dest : Rect
  clip : Rect
  pl : Int
  pt : Int
  pr : Int
  pb : Int

def drawFailStatus : Int → Nat
  | 0 => 0
  | 1 => 4
  | 2 => 14
  | 3 => 19
  | 4 => 20
  | 5 => 18
  | _ => 4

def planRect (tw th : Int) (d c : Rect) : Rect × Bool :=
  let lx := max (max 0 d.x) c.x
  let ly := max (max 0 d.y) c.y
  let hx := min tw (min (d.x + d.w) (c.x + c.w))
  let hy := min th (min (d.y + d.h) (c.y + c.h))
  if hx ≤ lx ∨ hy ≤ ly then (zeroRect, false)
  else (⟨lx, ly, hx - lx, hy - ly⟩, true)

def planAll (tw th : Int) (d c : Rect) (orient : Int) : Nat × Bool × Rect :=
  if tw < 1 ∨ 16384 < tw ∨ th < 1 ∨ 16384 < th then (19, false, zeroRect)
  else if 7 < orient then (4, false, zeroRect)
  else if d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0 then (6, false, zeroRect)
  else if d.x > 9223372036854775807 - d.w ∨ d.y > 9223372036854775807 - d.h ∨
      c.x > 9223372036854775807 - c.w ∨ c.y > 9223372036854775807 - c.h then (8, false, zeroRect)
  else
    let (r, vis) := planRect tw th d c
    (0, vis, r)

def model (c : Case) : Nat × Bool × Rect :=
  let gateVal : Nat :=
    match c.gate with
    | 1 => 2
    | 2 => 1
    | 3 => 16
    | 4 => 17
    | 5 => 18
    | _ => drawFailStatus c.preflight
  let fail : Nat :=
    if gateVal != 0 then gateVal
    else if extentBad c.tw c.th c.pl c.pt c.pr c.pb then 19
    else 0
  if fail != 0 then (fail, false, zeroRect)
  else
    let (st, vis, r) := planAll c.tw c.th c.dest c.clip c.orient
    if st != 0 ∨ !vis then (st, vis, zeroRect)
    else
      let l := max r.x c.pl
      let t := max r.y c.pt
      let rr := min (r.x + r.w) c.pr
      let bb := min (r.y + r.h) c.pb
      if rr ≤ l ∨ bb ≤ t then (0, false, zeroRect)
      else if l = r.x ∧ t = r.y ∧ rr = r.x + r.w ∧ bb = r.y + r.h then (0, true, r)
      else
        let (st2, vis2, r2) := planAll c.tw c.th c.dest ⟨l, t, rr - l, bb - t⟩ c.orient
        (st2, vis2, if vis2 then r2 else zeroRect)

def formatCase (idx : Nat) (c : Case) : String :=
  let (st, vis, r) := model c
  s!"case {idx} {st} {(if vis then 1 else 0)} {r.x} {r.y} {r.w} {r.h}"

def lcgNext (s : Nat) : Nat := (s * 1664525 + 1013904223) % 4294967296

def main : IO Unit := do
  let mut idx : Nat := 0
  let baseDest : Rect := ⟨1, 1, 4, 3⟩
  let baseClip : Rect := ⟨0, 0, 8, 6⟩
  -- Family A: gate x preflight x orientation.
  for gate in [0, 1, 2, 3, 4, 5] do
    for pre in [0, 1, 2, 3, 4, 5] do
      for orient in [0, 7, 8] do
        IO.println (formatCase idx ⟨gate, pre, 8, 6, orient, baseDest, baseClip, 0, 0, 8, 6⟩)
        idx := idx + 1
  -- Family B: target extents x parent boxes.
  let parentsB : List (Int × Int × Int × Int) :=
    [(0,0,8,6), (-1,0,8,6), (0,-1,8,6), (2,0,1,6), (0,2,8,1), (0,0,9,6), (0,0,8,7), (8,6,8,6)]
  for tw in [0, 1, 8, 16384, 16385] do
    for th in [1, 6, 16385] do
      for (pl, pt, pr, pb) in parentsB do
        IO.println (formatCase idx ⟨0, 0, tw, th, 0, baseDest, baseClip, pl, pt, pr, pb⟩)
        idx := idx + 1
  -- Family C: orientations x dimension/overflow destinations.
  let maxI : Int := 9223372036854775807
  let destsC : List Rect :=
    [⟨1,1,4,3⟩, ⟨1,1,0,3⟩, ⟨1,1,4,0⟩, ⟨1,1,-1,3⟩, ⟨1,1,4,-1⟩,
     ⟨maxI,1,1,3⟩, ⟨1,maxI,4,1⟩, ⟨1,1,4,3⟩, ⟨1,1,4,3⟩]
  let clipsC : List Rect :=
    [⟨0,0,8,6⟩, ⟨0,0,8,6⟩, ⟨0,0,8,6⟩, ⟨0,0,8,6⟩, ⟨0,0,8,6⟩,
     ⟨0,0,8,6⟩, ⟨0,0,8,6⟩, ⟨maxI,0,1,6⟩, ⟨0,maxI,8,1⟩]
  for orient in [0, 1, 2, 3, 4, 5, 6, 7, 8, 255] do
    for (d, c) in List.zip destsC clipsC do
      IO.println (formatCase idx ⟨0, 0, 8, 6, orient, d, c, 0, 0, 8, 6⟩)
      idx := idx + 1
  -- Family D: destination/clip pairs x parents x orientations.
  let pairsD : List (Rect × Rect) :=
    [(⟨1,1,4,3⟩, ⟨0,0,8,6⟩), (⟨-2,0,6,6⟩, ⟨0,0,8,6⟩), (⟨6,4,6,6⟩, ⟨0,0,8,6⟩),
     (⟨2,1,3,3⟩, ⟨5,0,1,6⟩), (⟨2,1,3,3⟩, ⟨5,1,0,3⟩), (⟨0,0,8,6⟩, ⟨3,2,2,2⟩),
     (⟨4,0,4,6⟩, ⟨0,0,4,6⟩), (⟨0,5,8,1⟩, ⟨0,0,8,5⟩), (⟨1,1,4,3⟩, ⟨1,1,4,3⟩),
     (⟨-4,-3,6,5⟩, ⟨0,0,8,6⟩)]
  let parentsD : List (Int × Int × Int × Int) :=
    [(0,0,8,6), (2,1,6,5), (6,0,8,6), (0,5,8,6), (4,2,4,6), (8,6,8,6)]
  for (d, c) in pairsD do
    for (pl, pt, pr, pb) in parentsD do
      for orient in [0, 3] do
        IO.println (formatCase idx ⟨0, 0, 8, 6, orient, d, c, pl, pt, pr, pb⟩)
        idx := idx + 1
  -- Family E: seeded LCG supplement (mirrors scoped_clip_vector/main.odin).
  let mut state : Nat := 41
  let dims : List Int := [0, 1, 2, 8, 16, 16384, 16385]
  let orients : List Int := [0, 1, 2, 3, 4, 5, 6, 7, 8, 255]
  for _ in [:200] do
    state := lcgNext state; let gate := (state % 6 : Int)
    state := lcgNext state; let pre := (state % 6 : Int)
    state := lcgNext state; let tw := dims[state % 7]!
    state := lcgNext state; let th := dims[state % 7]!
    state := lcgNext state; let orient := orients[state % 10]!
    state := lcgNext state; let dx := (state % 20 : Int) - 5
    state := lcgNext state; let dy := (state % 16 : Int) - 4
    state := lcgNext state; let dw := (state % 10 : Int) - 2
    state := lcgNext state; let dh := (state % 9 : Int) - 2
    state := lcgNext state; let cx := (state % 20 : Int) - 5
    state := lcgNext state; let cy := (state % 16 : Int) - 4
    state := lcgNext state; let cw := (state % 12 : Int) - 2
    state := lcgNext state; let ch := (state % 11 : Int) - 2
    state := lcgNext state; let pl := (state % 12 : Int) - 2
    state := lcgNext state; let pt := (state % 10 : Int) - 2
    state := lcgNext state; let pr := (state % 14 : Int) - 2
    state := lcgNext state; let pb := (state % 12 : Int) - 2
    IO.println (formatCase idx ⟨gate, pre, tw, th, orient, ⟨dx, dy, dw, dh⟩, ⟨cx, cy, cw, ch⟩, pl, pt, pr, pb⟩)
    idx := idx + 1
