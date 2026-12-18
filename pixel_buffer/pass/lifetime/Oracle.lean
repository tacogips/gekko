import PassLifetime
open Gekko.PixelBuffer.PassLifetime

def code : Phase → Nat
  | .idle => 0
  | .opening => 1
  | .body => 2
  | .painting => 3
  | .drawing => 4
  | .closing => 5

def bit (m k : Nat) : Bool := m.testBit k

def emit (tag : String) (initial : State) (input : Nat) (s : State) (status : Nat)
    (event := false) : IO Unit :=
  IO.println s!"{tag} {code initial.phase} {initial.first} {input} {code s.phase} {s.last} {s.active} {s.first} {s.owed.toNat} {status} {event.toNat}"

def main : IO Unit := do
  for phase in [Phase.idle, .opening, .body, .painting, .drawing, .closing] do
    for prior in [:23] do
      let s : State := ⟨phase, limit, limit, prior, true⟩
      for n in [0, limit-1, limit] do
        let init := {s with last := n, active := 0}
        let (after, st) := reserve init
        emit "reserve" init n after st
      for m in [:64] do
        let p : Probe := ⟨bit m 0, bit m 1, bit m 2, bit m 3, bit m 4, bit m 5⟩
        let (st, first) := admit s p
        let next := {s with first := first}
        emit "admit" s m next st
        for child in [Phase.painting, .drawing, .closing] do
          let legal := child = .painting ∨ child = .drawing
          let accepted := st = 0 ∧ legal
          emit "enter" s (m*10 + code child) (if accepted then {next with phase := child} else next)
            (if st ≠ 0 then st else if legal then 0 else 4)
      for m in [:8] do
        let (st, call, first) := preparePaint s (bit m 0) (bit m 1) (bit m 2)
        emit "paint" s m {s with first := first} st call
        emit "observe" s m s (openingObservation (bit m 0) (bit m 1) (bit m 2))
      for created in [false, true] do
        for result in [:23] do
          let st := if phase ≠ .opening then 3 else if result = 0 ∧ !created then 20 else result
          emit "open" s (created.toNat*100 + result) (opened s created result) st
        let init := {s with owed := created}
        let (taken, event) := takeEnd init
        emit "take" init created.toNat taken 0 event
        emit "finish" init created.toNat (finish init) (if phase = .closing ∧ !created then prior else 3)
      for raw in [0, 1, 22, 23, 255] do
        let legal := phase = .painting ∨ phase = .drawing
        let err := latch prior (normalize raw)
        emit "return" s raw (if legal then {s with first := err, phase := .body} else s)
          (if legal then err else 3)
        for m in [:4] do
          let next := leave s (bit m 0) (bit m 1) raw
          emit "leave" s (raw*10 + m) next (if phase = .body then next.first else 3)
