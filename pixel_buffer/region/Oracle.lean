import Region
import Draw

open Gekko.PixelBuffer.RegionModel
open Gekko.PixelBuffer.RegionDraw

def code : Status → Nat
  | .ok => 0
  | .target => 19
  | .input => 4
  | .dimensions => 6
  | .overflow => 8

def bit (b : Bool) : Int := if b then 1 else 0

def render (k : Array Int) : List Int :=
  let d : Rect := ⟨k[2]!, k[3]!, k[4]!, k[5]!⟩
  let c : Rect := ⟨k[6]!, k[7]!, k[8]!, k[9]!⟩
  let o := k[10]!.toNat
  let p := plan k[0]! k[1]! d c o
  let x := k[11]!
  let y := k[12]!
  let coords := if p.visible then axes d p.x p.y o else (⟨0,0,0⟩, ⟨0,0,0⟩)
  let (u,v) := coords
  let ratios :=
    if p.x ≤ x ∧ x < p.x+p.w ∧ p.y ≤ y ∧ y < p.y+p.h then
      [2*sample u p.x p.y x y + 1, 2*u.denominator, 2*sample v p.x p.y x y + 1, 2*v.denominator]
    else [0,0,0,0]
  let i : Input := ⟨k[13]!.toNat, k[14]!.toNat, k[15]!.toNat, k[17]!.toNat,
                    k[18]!.toNat, k[19]!.toNat, k[20]!.toNat, k[21]!.toNat⟩
  let r := finish i (code p.status) p.visible
  let request := if gate i = 0 then code p.status else gate i
  [Int.ofNat (code p.status), bit p.visible, p.x, p.y, p.w, p.h,
   u.direction, u.start, u.denominator, v.direction, v.start, v.denominator] ++ ratios ++
  [Int.ofNat request, bit (gate i == 0 && p.visible), Int.ofNat r.status, bit (r.commands == 1),
   Int.ofNat r.phase, k[14]!, k[16]!, 0,0,0,0,0,0,0,Int.ofNat r.commands,0,0,0]

def main (args : List String) : IO UInt32 := do
  let [file] := args | return 2
  let lines ← IO.FS.lines file
  for line in lines do
    let some cells := (line.splitOn " ").mapM String.toInt? | return 3
    if cells.length != 22 then return 3
    IO.println (line ++ " | " ++ String.intercalate " " ((render cells.toArray).map toString))
  return 0
