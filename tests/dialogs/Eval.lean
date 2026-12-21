/-
  Thin oracle driver for the audited definitions in tests/dialogs/Contract.lean. check.py runs
  it with `LEAN_PATH=<olean> lean --run tests/dialogs/Eval.lean CORPUS` after
  `.raven/raven lean olean tests/dialogs/Contract.lean` published the audited module. It only
  decodes the corpus, calls the proved definitions and prints one keyed line per step, in
  exactly the format of tests/dialogs/replay `vectors` (an Odin driver of the production
  transitions). Only this file performs IO. Malformed input aborts with a nonzero exit.

  Corpus lines: `T name` starts a trace; `op a b c d` is one step (tests/dialogs/vectors.txt).
-/
import tests.dialogs.Contract
open Gekko.Dialogs

structure St where
  m : M
  code : Int
  tres : Int
  tidx : Int
  thp : Nat

def b2n (b : Bool) : Nat := if b then 1 else 0

def idxInt (i : Option Nat) : Int :=
  match i with
  | some j => (j : Int)
  | none => -1

def optIdx (c : Int) : Option Nat := if c < 0 then none else some c.toNat

def tokOfI (t : Nat) (mode : Int) : Option Nat :=
  if mode = 0 then some t
  else if mode = 1 then some (t - 1)
  else if mode = 2 then some (t + 1)
  else none

def plainSt (m : M) (code : Int) : St := { m := m, code := code, tres := -1, tidx := -1, thp := 0 }

def step (m : M) (op : String) (a b c d : Int) : Option St :=
  if op = "enter" ∨ op = "admit" then
    if 0 ≤ a ∧ a ≤ 1 ∧ 0 ≤ b ∧ b ≤ 1 ∧ 0 ≤ c ∧ c ≤ 1 ∧ 0 ≤ d ∧ d ≤ 5 then
      let r := enter m (decide (a = 1)) (decide (b = 1)) c.toNat d.toNat
      some (plainSt r.1 (r.2 : Int))
    else none
  else if op = "finish" then
    match tokOfI m.tok a with
    | none => none
    | some t =>
      if 0 ≤ b ∧ b ≤ 4 ∧ -1 ≤ c ∧ c ≤ 3 ∧ 0 ≤ d ∧ d ≤ 1 then
        let r := finish m t b.toNat (optIdx c) (decide (d = 1))
        some (plainSt r.1 (if r.2 then 1 else 0))
      else none
  else if op = "native" then
    match tokOfI m.tok a with
    | none => none
    | some t =>
      if -1 ≤ b ∧ b ≤ 5 then
        let r := finish m t (choiceRes m.cnt b) (choiceIdx m.cnt b) false
        some (plainSt r.1 (if r.2 then 1 else 0))
      else none
  else if op = "take" then
    match tokOfI m.tok a with
    | none => none
    | some t =>
      let r := take m t
      if r.2 then
        some { m := r.1, code := 1, tres := (m.res : Int), tidx := idxInt m.idx, thp := b2n m.hp }
      else some { m := r.1, code := 0, tres := 3, tidx := -1, thp := 0 }
  else if op = "release" then
    match tokOfI m.tok a with
    | none => none
    | some t => some (plainSt (release m t) 0)
  else none

def fail (msg : String) : IO α := throw (IO.userError msg)

def parseInt (s : String) : IO Int :=
  match s.toInt? with
  | some v => pure v
  | none => fail s!"bad integer {s}"

def words (line : String) : List String :=
  (line.splitOn " ").filter (fun w => w != "")

def row (name : String) (n : Nat) (op : String) (a b c d : Int) (s : St) : String :=
  s!"V {name} {n} {op} {a} {b} {c} {d} | {s.code} {s.tres} {s.tidx} {s.thp} | {s.m.ph} {s.m.res} {idxInt s.m.idx} {b2n s.m.hp} {s.m.adm} {s.m.cmp} {s.m.tok}"

def run (lines : List String) : IO Nat := do
  let mut m := M0
  let mut name := ""
  let mut n := 0
  let mut rows := 0
  for line in lines do
    let ws := words line
    match ws with
    | [] => pure ()
    | w :: rest =>
      if w.startsWith "#" then
        pure ()
      else if w = "T" then
        match rest with
        | [nm] =>
          name := nm
          n := 0
          m := M0
        | _ => fail s!"malformed trace header: {line}"
      else
        match rest with
        | [sa, sb, sc, sd] =>
          if name = "" then fail s!"step before trace header: {line}"
          let a ← parseInt sa
          let b ← parseInt sb
          let c ← parseInt sc
          let d ← parseInt sd
          match step m w a b c d with
          | none => fail s!"stimulus outside the domain: {line}"
          | some s =>
            n := n + 1
            rows := rows + 1
            m := s.m
            IO.println (row name n w a b c d s)
        | _ => fail s!"malformed corpus line: {line}"
  return rows

def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let text ← IO.FS.readFile path
    let rows ← run (text.splitOn "\n")
    if rows == 0 then fail "empty corpus"
    return 0
  | _ => fail "usage: Eval CORPUS"
