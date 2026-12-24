/- Prints the placement rows that popup/place_test.odin replays on `place`. -/
import popup.Place
open Gekko.Popup

def flipOf : Nat → Flip
  | 0 => .toFit
  | 1 => .always
  | _ => .never

def alignOf : Nat → Align
  | 0 => .start
  | 1 => .center
  | _ => .fin

def fitCode : Fit → Nat
  | .preferred => 0
  | .flipped => 1
  | .clamped => 2

def bit (b : Bool) : Nat := if b then 1 else 0

def starts : List Int := [-30, 0, 8, 40, 90, 120]
def widths : List Int := [0, 10]
def ends : List Int := [60, 100]
def wants : List Int := [1, 20, 52, 200]

def main : IO Unit := do
  let lo : Int := 8
  for a0 in starts do
    for w in widths do
      for hi in ends do
        for want in wants do
          let a1 := a0 + w
          let size := sizeOf want lo hi
          for gap in [(0 : Int), 4] do
            for after in [false, true] do
              for flip in [0, 1, 2] do
                let m := mainAxis a0 a1 lo hi size gap after (flipOf flip)
                IO.println s!"ROW main a0={a0} a1={a1} lo={lo} hi={hi} want={want} gap={gap} after={bit after} flip={flip} | pos={m.pos} size={size} after={bit m.after} fit={fitCode m.fit}"
          for align in [0, 1, 2] do
            let pos := crossAxis a0 a1 lo hi size (alignOf align)
            IO.println s!"ROW cross a0={a0} a1={a1} lo={lo} hi={hi} want={want} align={align} | pos={pos} size={size}"
