/-
  Row emitter for surface/placement/Placement.lean, run by tests/surface_region/check.py.
  tests/surface_region/placement_test.odin enumerates the same keys and compares production.
  Edges are a / b with b a power of two, so their doubles are exact.
-/
import surface.placement.Placement
open Gekko.Surface.Placement

def coverVals : List Int := [-3, 0, 1, 2, 5, 8]

def main : IO Unit := do
  for b in ([1, 2, 4, 8] : List Int) do
    for n in List.range 161 do
      let a : Int := (n : Int) - 80
      IO.println s!"ROW snap a={a} b={b} | px={snap a b}"
  for d in List.range 12 do
    for s in List.range 12 do
      IO.println s!"ROW exact d={d} s={s} | ok={exactCode d s}"
  for l in coverVals do
    for r in coverVals do
      for cl in ([0, 1, 4, 8] : List Int) do
        for cr in ([0, 1, 4, 8] : List Int) do
          IO.println s!"ROW cover l={l} r={r} cl={cl} cr={cr} | lo={coverLo l cl} hi={coverHi r cr 8}"
