/-
  Row emitter for the audited definitions in surface/Geometry.lean. check.py runs it with
  `lean -DwarningAsError=true --run surface/GeometryDriver.lean` after
  `.raven/raven lean olean surface/Geometry.lean` published the audited module under
  RAVEN_LEAN_OLEAN (also LEAN_PATH). It prints nothing but keyed decision rows on stdout:

    ROW <kind> <k=v ...> | <out=v ...>

  The Odin tests (surface/geometry_test.odin) enumerate the same keys independently and compare
  the production helpers with these outputs. Keep every value set in sync with that file.
-/
import surface.Geometry
open Gekko.Surface

def minI : Int := -9223372036854775808
def maxI : Int := 9223372036854775807

def extentVals : List Int := [minI, -1, 0, 1, 2, 3, 5, 257, 16383, 16384, 16385, maxI]
def sizeVals : List Int := [minI, -1, 0, 1, 3, 16384, 16385, maxI]
def composeVals : List Int := [-1, 0, 1, 3, 16384, 16385]
-- Disjoint from the small enumeration (0 to 5): no key appears twice.
def probeBigDims : List Int := [minI, -1, 16384, 16385, maxI]
def probeBigCoords : List Int := [minI, -1, 0, 1, 16383, 16384, 16385, maxI]
def rawVals : List Nat := [0, 1, 16383, 16384, 16385, 9223372036854775808, 18446744073709551615]

def main : IO Unit := do
  for w in extentVals do
    for h in extentVals do
      IO.println s!"ROW extent w={w} h={h} | ok={extentCode w h}"
  for live in [0, 1] do
    for cw in sizeVals do
      for ch in sizeVals do
        for rw in sizeVals do
          for rh in sizeVals do
            IO.println s!"ROW resize live={live} cw={cw} ch={ch} rw={rw} rh={rh} | act={resizeCode live cw ch rw rh}"
  for sw in composeVals do
    for sh in composeVals do
      for ww in composeVals do
        for wh in composeVals do
          for aw in composeVals do
            for ah in composeVals do
              IO.println s!"ROW compose sw={sw} sh={sh} ww={ww} wh={wh} aw={aw} ah={ah} | ok={composeCode sw sh ww wh aw ah}"
  for wn in ([0, 1, 2, 3, 4, 5] : List Nat) do
    for hn in ([0, 1, 2, 3, 4, 5] : List Nat) do
      let w : Int := wn
      let h : Int := hn
      for xn in List.range (wn + 3) do
        for yn in List.range (hn + 3) do
          let x : Int := (xn : Int) - 1
          let y : Int := (yn : Int) - 1
          IO.println s!"ROW probe w={w} h={h} x={x} y={y} | ok={probeCode w h x y}"
  for w in probeBigDims do
    for h in probeBigDims do
      for x in probeBigCoords do
        for y in probeBigCoords do
          IO.println s!"ROW probe w={w} h={h} x={x} y={y} | ok={probeCode w h x y}"
  for w in rawVals do
    for h in rawVals do
      IO.println s!"ROW raw w={w} h={h} | ok={rawCode w h}"
