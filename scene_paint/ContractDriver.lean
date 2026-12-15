/-
  Row emitter for the audited definitions in scene_paint/Contract.lean. check.py runs it with
  `lean -DwarningAsError=true --run scene_paint/ContractDriver.lean` after
  `.raven/raven lean olean scene_paint/Contract.lean` published the audited module under
  RAVEN_LEAN_OLEAN (also LEAN_PATH). It prints nothing but keyed decision rows on stdout:

    ROW <kind> <k=v ...> | <out=v ...>

  The Odin tests (scene_paint/contract_test.odin) enumerate the same keys independently and
  compare the production decisions with these outputs. Keep every value set in sync with that
  file and with scene_paint/oracle_counts.json:
    layout 289, capacity 400, generation 25, clip 612, admission 305.
-/
import scene_paint.Contract
open Gekko.ScenePaint

def minI : Int := -9223372036854775808
def maxI : Int := 9223372036854775807

def layoutVals : List Int :=
  [minI, -1, 0, 1, 63, 64, 65, 4096, 4097, 8191, 8192, 8193, 16380, 16383, 16384, 16385, maxI]
def countVals : List Int := [-1, 0, 1, 2, 3]
def capVals : List Int := [-1, 0, 1, 2]
def genVals : List Nat := [0, 1, 2, 18446744073709551614, 18446744073709551615]
def commonEdges : List Int := [-8, -2, 0, 1, 2, 3, 5, 6, 7, 10]

/-- Quarter-point edges of one axis: the common list plus seven around the far end 4L. -/
def clipEdges (l : Int) : List Int :=
  commonEdges ++ [4 * l - 3, 4 * l - 2, 4 * l - 1, 4 * l, 4 * l + 1, 4 * l + 2, 4 * l + 8]

def slotMask (i j : Nat) : Nat :=
  (if i < 17 then 2 ^ i else 0) + (if j < 17 then 2 ^ j else 0)

def slotNative (i j : Nat) : Nat := if i = 17 ∨ j = 17 then 8 else 0
def slotLabels (i j : Nat) : Nat := if i = 18 ∨ j = 18 then 7 else 0

def emitAdm (m n l : Nat) : IO Unit :=
  IO.println s!"ROW admission mask={m} native={n} labels={l} | err={firstFailure (factList m n l)}"

def main : IO Unit := do
  for w in layoutVals do
    for h in layoutVals do
      IO.println s!"ROW layout w={w} h={h} | st={layoutCode w h} stride={layoutStride w h} pitch={layoutPitch w h} tight={layoutTight w h} staging={layoutStaging w h}"
  for nf in countVals do
    for cf in capVals do
      for nl in countVals do
        for cl in capVals do
          IO.println s!"ROW capacity fills={nf} quads={cf} labels={nl} maxl={cl} | quads_ok={fitsCode nf cf} labels_ok={fitsCode nl cl} both={pairFitsCode nf cf nl cl}"
  for pub in genVals do
    for req in genVals do
      IO.println s!"ROW generation pub={pub} req={req} | code={genCode pub req} next={genNext pub req}"
  for l in ([8, 16] : List Int) do
    for s in ([1, 2] : List Int) do
      let n : Nat := (l * s).toNat
      for a0 in clipEdges l do
        for a1 in clipEdges l do
          if a0 ≤ a1 then
            let idxs := coverIdx (a0 * s) (a1 * s) n
            let cnt := idxs.length
            let lo := idxs.headD 0
            let hi := if cnt = 0 then 0 else idxs.getLastD 0 + 1
            IO.println s!"ROW clip L={l} s={s} a0={a0} a1={a1} | n={cnt} lo={lo} hi={hi}"
  emitAdm 0 0 0
  for i in List.range 17 do
    emitAdm (2 ^ i) 0 0
  for c in List.range 9 do
    emitAdm 0 (c + 1) 0
  for c in List.range 9 do
    emitAdm 0 0 (c + 1)
  for i in List.range 19 do
    for j in List.range 19 do
      if i < j ∧ ¬ (i = 17 ∧ j = 18) then
        emitAdm (slotMask i j) (slotNative i j) (slotLabels i j)
  for a in List.range 9 do
    for b in List.range 9 do
      emitAdm 0 (a + 1) (b + 1)
  for i in List.range 17 do
    emitAdm (2 ^ i) 8 7
  emitAdm 131071 8 7
