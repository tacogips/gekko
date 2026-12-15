/-
  Thin oracle driver for the audited definitions in status_item/Contract.lean. check.py
  runs it with `LEAN_PATH=<olean> lean --run status_item/Eval.lean CORPUS` after
  `.raven/raven lean olean status_item/Contract.lean` published the audited module. It only
  decodes the corpus, calls the proved definitions and prints one keyed line per case, in
  exactly the format of status_item/oracle (an Odin driver of the production decisions).
  Only this file performs IO. Malformed input aborts with a nonzero exit.

  Corpus lines: `<id> <kind> <integers...>` (see status_item/oracle/main.odin).
-/
import status_item.Contract
open Gekko.StatusItem

def fail (msg : String) : IO α := throw (IO.userError msg)

def b2n (x : Bool) : Nat := if x then 1 else 0

def nz (n : Nat) : Bool := n != 0

def pairs : List Nat → Option (List (Bool × Nat))
  | [] => some []
  | l :: s :: rest => (pairs rest).map (fun r => (nz l, s) :: r)
  | _ => none

def parseRows : Nat → List Nat → Option (List R × List Nat)
  | 0, xs => some ([], xs)
  | n + 1, k :: i :: f :: rest =>
      (parseRows n rest).map
        (fun (p : List R × List Nat) =>
          (R.mk k i (f % 2 == 1) ((f / 2) % 2 == 1) ((f / 4) % 2 == 1) :: p.1, p.2))
  | _, _ => none

def parseSecs : Nat → List Nat → Option (List (List R))
  | 0, [] => some []
  | 0, _ => none
  | n + 1, m :: xs =>
      match parseRows m xs with
      | none => none
      | some (rows, rest) =>
          match parseSecs n rest with
          | none => none
          | some more => some (rows :: more)
  | _, _ => none

def joinWith (sep : String) : List String → String
  | [] => ""
  | [x] => x
  | x :: rest => x ++ sep ++ joinWith sep rest

def natList (xs : List Nat) : String := joinWith "," (xs.map toString)

def flatText (rs : List R) : String :=
  joinWith ";" (rs.map (fun r => s!"{r.kind}:{r.id}:{b2n r.en}:{b2n r.ck}"))

def runFifo : List Nat → List Nat → Bool → List String → List String × List Nat × Bool
  | [], q, o, outs => (outs.reverse, q, o)
  | 0 :: rest, q, o, outs =>
      match pop q with
      | (some x, q') => runFifo rest q' o (toString x :: outs)
      | (none, _) => runFifo rest q o ("-1" :: outs)
  | k :: rest, q, o, outs =>
      let code := sendCode false false true true true true true true true true
        (decide (MaxEvents ≤ q.length))
      let r := sendStep code k q o
      runFifo rest r.1 r.2 ((if code == 6 then "1" else "0") :: outs)

def serialAt (slots : List (Bool × Nat)) (i : Nat) : Nat := (slots.getD i (false, 0)).2

def lastOr0 (q : List Nat) : Nat := q.getLast?.getD 0

def handle (line : String) : IO String := do
  let ws := (line.splitOn " ").filter (· ≠ "")
  match ws with
  | idS :: kind :: rest =>
      let some id := idS.toNat? | fail s!"bad id {idS}"
      let some v := rest.mapM String.toNat? | fail s!"bad integer in {line}"
      match kind, v with
      | "sel", _ =>
          let some slots := pairs v | fail s!"malformed sel {id}"
          if slots.length != 16 then fail s!"sel {id}: need 16 slots"
          let code := chooseCode slots
          let slot : Int := match choose slots 0 with | some i => Int.ofNat i | none => -1
          pure s!"{id} sel res={code} slot={slot}"
      | "att", _ =>
          if v.length != 33 then fail s!"att {id}: need 33 fields"
          let some slots := pairs (v.take 32) | fail s!"malformed att {id}"
          let specOk := nz (v.getD 32 0)
          let code := attCode slots specOk
          let (slot, life) : Int × Nat :=
            if code == 0 then
              match choose slots 0 with
              | some i => (Int.ofNat i, serialAt slots i + 1)
              | none => (-1, 0)
            else (-1, 0)
          pure s!"{id} att res={code} slot={slot} life={life}"
      | "upd", [valid, life, serial, specOk] =>
          let s : Slot := ⟨true, life, serial, serial, [1, 2, 3], true⟩
          let s' := if nz valid then tryUpdate s (nz specOk) else s
          let code := updCode (nz valid) serial (nz specOk)
          pure s!"{id} upd res={code} serial={s'.serial} rev={s'.revision} life={s'.lifetime} count={s'.queue.length} ovf={b2n s'.overflow}"
      | "send", [mask, live, ltEq, revEq, recv, k, rid, en, found, count, _head, ovf] =>
          let m := (mask % 2) == 1
          let a := (mask / 8) % 2 == 1
          let q := (List.range count).map (fun x => 1000 + x)
          let code := sendCode m a (nz live) (nz ltEq) (nz revEq) (nz recv) (nz found) (k == 0)
            (nz rid) (nz en) (decide (MaxEvents ≤ q.length))
          let r := sendStep code rid q (nz ovf)
          pure s!"{id} send out={code} count={r.1.length} ovf={b2n r.2} tail={lastOr0 r.1}"
      | "take", [mask, valid, count, ovf] =>
          let b := busyB (mask % 2 == 1) ((mask / 2) % 2 == 1) ((mask / 4) % 2 == 1)
            ((mask / 8) % 2 == 1) 1
          let q := (List.range count).map (fun x => 1000 + x)
          let s : Slot := ⟨true, 5, 7, 7, q, nz ovf⟩
          let r := takeSlot b (nz valid) s
          pure s!"{id} take res={r.1} ret={b2n r.2.1} ovf={b2n r.2.2.overflow} count={r.2.2.queue.length}"
      | "fifo", _ :: ops =>
          let (outs, q, o) := runFifo ops [] false []
          pure s!"{id} fifo out={joinWith "," outs} final={natList q} ovf={b2n o}"
      | "norm", nsec :: xs =>
          let some secs := parseSecs nsec xs | fail s!"malformed norm {id}"
          match normalize secs with
          | some flat => pure s!"{id} norm ok=1 flat={flatText flat}"
          | none => pure s!"{id} norm ok=0 flat="
      | "icon", [w, h, len] =>
          pure s!"{id} icon ok={b2n (iconOk w h len)}"
      | "guard", [mask, entry] =>
          let r := busyB (mask % 2 == 1) ((mask / 2) % 2 == 1) ((mask / 4) % 2 == 1) ((mask / 8) % 2 == 1) entry
          pure s!"{id} guard busy={b2n r}"
      | "reuse", [serial] =>
          let others : List (Bool × Nat) := List.replicate 15 (true, 0)
          let r1 := chooseCode ((false, serial) :: others)
          let l1 := serial + 1
          let r2 := chooseCode ((false, l1) :: others)
          let l2 := if r2 == 0 then l1 + 1 else 0
          let old := if r2 == 0 && l2 == l1 then 1 else 0
          let new := if r2 == 0 then 1 else 0
          pure s!"{id} reuse r1={r1} l1={l1} r2={r2} l2={l2} old={old} new={new}"
      | _, _ => fail s!"unknown or malformed case {line}"
  | _ => fail s!"malformed line {line}"

def main (args : List String) : IO UInt32 := do
  let [path] := args | do
    IO.eprintln "usage: lean --run status_item/Eval.lean CORPUS"
    pure 2
  let text ← IO.FS.readFile path
  let mut count := 0
  for line in text.splitOn "\n" do
    if line.isEmpty then continue
    IO.println (← handle line)
    count := count + 1
  IO.eprintln s!"EVAL cases={count}"
  pure 0
