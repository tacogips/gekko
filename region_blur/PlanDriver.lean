/-
  Row emitter for the audited definitions in region_blur/Plan.lean. check.py runs it with
  `lean -DwarningAsError=true --run region_blur/PlanDriver.lean` after publishing the audited
  olean. It prints only keyed rows:

    ROW <kind> <k=v ...> | <out=v ...>

  region_blur/plan_test.odin enumerates the same keys independently and compares the
  production procedures with these outputs. Keep both value sets in step.
-/
import region_blur.Plan
open Gekko.RegionBlur

def extents : List Int := [1, 2, 3, 31, 64, 257, 16384]
def factors : List Int := [1, 2, 4, 8, 16, 32]
def halves : List Int := [1, 13, 24]

def starts (extent f : Int) : List Int :=
  ([0, 1, f - 1, f, extent / 2, extent - 2, extent - 1].filter
    (fun x => decide (0 ≤ x ∧ x < extent))).eraseDups

def ends (x0 extent f : Int) : List Int :=
  ([x0 + 1, x0 + 2, x0 + f, extent - 1, extent].filter
    (fun x => decide (x0 < x ∧ x ≤ extent))).eraseDups

def currents : List Int := [0, 64, 128, 16384]
def needs : List Int := [1, 63, 64, 65, 16320, 16321, 16384]

def main : IO Unit := do
  for e in extents do
    for f in factors do
      for h in halves do
        for x0 in starts e f do
          for x1 in ends x0 e f do
            IO.println s!"ROW axis e={e} f={f} h={h} x0={x0} x1={x1} | nlo={needLo x0 f} nhi={needHi x1 f} rlo={runLo x0 f h} rhi={runHi x1 e f h}"
  for cur in currents do
    for need in needs do
      IO.println s!"ROW capacity cur={cur} need={need} | cap={capacityOf cur need}"
