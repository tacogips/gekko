/-
  Row emitter for the audited definitions in image_codec/Plan.lean. check.py runs it with
  `lean -DwarningAsError=true --run image_codec/PlanDriver.lean` after publishing the audited
  olean. It prints only keyed rows:

    ROW <kind> <k=v ...> | <out=v ...>

  image_codec/container/plan_test.odin enumerates the same keys independently and compares the
  production procedures with these outputs. Keep both value sets in step.
-/
import image_codec.Plan
open Gekko.ImageCodec

def lens : List Nat := [0, 1, 12, 100]
def ats : List Nat := [0, 1, 11, 12, 100, 101]
def counts : List Nat := [0, 1, 12, 88, 4294967295]

def axes : List Nat := [0, 1, 2048, 8192, 32768, 32769]
def maxAxis : Nat := 32768
def maxPixels : Nat := 67108864

def sources : List (Nat × Nat) := [(1, 1), (2, 1), (3, 7), (4000, 3000), (32768, 1), (1, 32768)]
def boxes : List (Nat × Nat) := [(1, 1), (2, 2), (280, 1024), (1120, 1120), (32768, 32768)]
def targets : List (Nat × Nat) := [(1, 1), (2, 2), (32, 24), (100, 100), (160, 120)]

def main : IO Unit := do
  for len in lens do
    for a in ats do
      for n in counts do
        IO.println s!"ROW range len={len} at={a} n={n} | ok={rangeOk len a n}"
  for w in axes do
    for h in axes do
      IO.println s!"ROW pixels w={w} h={h} | ok={pixelsOk w h maxAxis maxPixels}"
  for (w, h) in sources do
    for (bw, bh) in boxes do
      let r := fitBox w h bw bh
      IO.println s!"ROW fit w={w} h={h} bw={bw} bh={bh} | rw={r.1} rh={r.2}"
  for (d, e) in sources do
    for (w, h) in targets do
      IO.println s!"ROW edge d={d} e={e} w={w} h={h} | edge={edge d e w h}"
  for w in [1, 2, 3, 31, 32, 33, 32768] do
    for bpp in [1, 4, 8, 16, 24, 32] do
      IO.println s!"ROW stride w={w} bpp={bpp} | stride={bmpStride w bpp}"
