/-
  Row emitter for Expansion.lean: `ROW doubling n=<levels> | elements=<count or none>`.
  expand_test.odin builds the same documents and compares the production count.
-/
import image_codec.svg.markup.Expansion
open Gekko.Svg

def cap : Nat := 100000

def main : IO Unit := do
  for n in List.range 16 do
    let out := match (document n).checked cap with
      | some v => toString v
      | none => "none"
    IO.println s!"ROW doubling n={n} | elements={out}"
