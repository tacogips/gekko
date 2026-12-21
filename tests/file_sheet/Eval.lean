/-
  Thin oracle driver for the audited definitions in tests/file_sheet/Contract.lean. check.py
  runs it with `LEAN_PATH=<olean> lean --run tests/file_sheet/Eval.lean CORPUS` after
  `.raven/raven lean olean tests/file_sheet/Contract.lean` published the audited module. It
  only decodes the corpus, calls the proved definitions and prints one keyed line per step, in
  exactly the format of tests/file_sheet/replay `vectors` (an Odin driver of the production
  state procedures). Only this file performs IO. Malformed input aborts with a nonzero exit.

  Corpus lines: `T name` starts a trace; `op a b c d` is one step (tests/file_sheet/vectors.txt).
  Token modes: 0 to 2 the handle last returned for parent 1 to 3, 3 the next (future) id,
  4 the zero request. Handles are kept after consumption on purpose: they are then stale.
-/
import tests.file_sheet.Contract
open Gekko.FileSheet

structure St where
  t : T
  h1 : Nat
  h2 : Nat
  h3 : Nat
  code : Nat
  aux : Nat
  unch : Nat

def S0 : St := { t := T0, h1 := 0, h2 := 0, h3 := 0, code := 0, aux := 0, unch := 1 }

def tokOf (s : St) (mode : Int) : Option Nat :=
  if mode = 0 then some s.h1
  else if mode = 1 then some s.h2
  else if mode = 2 then some s.h3
  else if mode = 3 then some (s.t.last + 1)
  else if mode = 4 then some 0
  else none

def bAux (mode : Nat) : Nat :=
  if mode = 0 then 1 else if mode = 1 then 2 else if mode = 2 then 0 else 3

def setHandle (s : St) (o v : Nat) : St :=
  if o = 1 then { s with h1 := v } else if o = 2 then { s with h2 := v } else { s with h3 := v }

def finish (s : St) (t' : T) (code aux : Nat) : St :=
  { s with t := t', code := code, aux := aux, unch := if t' = s.t then 1 else 0 }

def step (s : St) (op : String) (a b c d : Int) : Option St :=
  if op = "begin" then
    if 0 ≤ a ∧ a ≤ 3 ∧ 0 ≤ b ∧ b ≤ 1 ∧ 0 ≤ c ∧ c ≤ 1 ∧ 0 ≤ d ∧ d ≤ 3 then
      let r := beginT s.t (decide (c = 1)) (decide (b = 1)) a.toNat d.toNat
      let s1 := finish s r.1 r.2 (if r.2 = 0 then bAux d.toNat else 0)
      if r.2 = 0 ∧ (d = 0 ∨ d = 1) then some (setHandle s1 a.toNat (s.t.last + 1)) else some s1
    else none
  else if op = "complete" then
    match tokOf s a with
    | none => none
    | some id =>
      if 1 ≤ b ∧ b ≤ 3 ∧ 0 ≤ c ∧ c ≤ 4096 then
        let r := completeT s.t id b.toNat c.toNat
        some (finish s r.1 r.2 r.2)
      else none
  else if op = "poll" then
    match tokOf s a with
    | none => none
    | some id =>
      if 0 ≤ b ∧ b ≤ 4096 then
        let r := pollT s.t id b.toNat
        some (finish s r.1 r.2.1 r.2.2)
      else none
  else if op = "cancel" then
    match tokOf s a with
    | none => none
    | some id =>
      let r := cancelT s.t id
      some (finish s r.1 r.2.1 r.2.2)
  else if op = "close" then
    if 0 ≤ a ∧ a ≤ 3 then
      let r := closeT s.t a.toNat
      some (finish s r.1 r.2.1 r.2.2)
    else none
  else none

def fail (msg : String) : IO α := throw (IO.userError msg)

def parseInt (s : String) : IO Int :=
  match s.toInt? with
  | some v => pure v
  | none => fail s!"bad integer {s}"

def words (line : String) : List String :=
  (line.splitOn " ").filter (fun w => w != "")

def slot (r : R) : String :=
  s!"{r.ph} {r.st} {r.ln} {r.ob} {r.sh} {r.id} {r.ow}"

def row (name : String) (n : Nat) (op : String) (a b c d : Int) (s : St) : String :=
  s!"V {name} {n} {op} {a} {b} {c} {d} | {s.code} {s.aux} {s.unch} | {slot s.t.a} {slot s.t.b} {s.t.last} {s.t.accS} {s.t.relS} {s.t.accO} {s.t.relO} {s.h1} {s.h2} {s.h3}"

def run (lines : List String) : IO Nat := do
  let mut s := S0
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
          s := S0
        | _ => fail s!"malformed trace header: {line}"
      else
        match rest with
        | [sa, sb, sc, sd] =>
          if name = "" then fail s!"step before trace header: {line}"
          let a ← parseInt sa
          let b ← parseInt sb
          let c ← parseInt sc
          let d ← parseInt sd
          match step s w a b c d with
          | none => fail s!"stimulus outside the domain: {line}"
          | some s' =>
            n := n + 1
            rows := rows + 1
            s := s'
            IO.println (row name n w a b c d s')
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
