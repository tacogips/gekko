/-
  Row emitter for Picture.lean, compared with production by picture_test.odin:
  `ROW charge w=.. h=.. tw=.. th=.. e=.. | work=<count or none>` and
  `ROW base64 chars=.. pads=.. | bytes=<count or none>`.
-/
import image_codec.svg.markup.Picture
open Gekko.Svg.Picture

def cap : Nat := 100000

def cell : Option Nat → String
  | some v => toString v
  | none => "none"

def main : IO Unit := do
  for (w, h) in [(1, 1), (64, 40), (500, 500), (504, 360)] do
    for (tw, th) in [(1, 1), (2, 2), (7, 3), (72, 72), (1000, 1000)] do
      for e in [1, 3, 25000, 25001] do
        IO.println s!"ROW charge w={w} h={h} tw={tw} th={th} e={e} | work={cell (charge cap w h tw th e)}"
  for chars in List.range 13 do
    for pads in List.range 4 do
      IO.println s!"ROW base64 chars={chars} pads={pads} | bytes={cell (decodedSize chars pads)}"
