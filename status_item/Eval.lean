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

/-! ### Media records

  `<id> media <grp> <title: len sel> <tip: len sel> <legacy D> <strip one D> <strip two D>
  <nsec> (<nrows> (<kind> <id> <flags> <title: len sel> <one D> <two D>)*)*` where a
  descriptor D is `w h scale_bits template ptr neg len`: independent naturals, raw binary64
  bits, 0/1 flags for template, readable data and a signed-invalid length, and the length
  magnitude. A text is `len sel` with the fixture selector of `txtOf`. The flags are derived
  here from the specified fixture construction; nothing computed by Odin is consumed. -/

def bit : Nat → Option Bool
  | 0 => some false
  | 1 => some true
  | _ => none

def takeT : List Nat → Option (Txt × List Nat)
  | len :: sel :: rest =>
      -- degenerate (length, selector) pairs cannot be built from the fixture and are rejected
      -- here and in oracle/main.odin alike
      if sel ≤ 4 && !((sel == 1 && len < 2) || ((sel == 2 || sel == 3) && len < 1) || (sel == 4 && len < 2))
      then some (txtOf len sel, rest) else none
  | _ => none

def takeD : List Nat → Option (Desc × List Nat)
  | w :: h :: bits :: t :: p :: s :: m :: rest => do
      let t' ← bit t
      let p' ← bit p
      let s' ← bit s
      some (⟨w, h, bits, t', p', s', m⟩, rest)
  | _ => none

def parseMRows : Nat → List Nat → Option (List MRow × List Nat)
  | 0, xs => some ([], xs)
  | n + 1, k :: i :: f :: rest => do
      guard (f < 4)
      let (t, r1) ← takeT rest
      let (d1, r2) ← takeD r1
      let (d2, r3) ← takeD r2
      let (rows, r4) ← parseMRows n r3
      some (⟨k, i, f % 2 == 1, (f / 2) % 2 == 1, t, d1, d2⟩ :: rows, r4)
  | _, _ => none

def parseMSecs : Nat → List Nat → Option (List (List MRow))
  | 0, [] => some []
  | 0, _ => none
  | n + 1, m :: xs => do
      let (rows, rest) ← parseMRows m xs
      let more ← parseMSecs n rest
      some (rows :: more)
  | _, _ => none

def parseMedia (v : List Nat) : Option (Nat × MSpec) :=
  match v with
  | grp :: r0 => do
      let (bt, r1) ← takeT r0
      let (tp, r2) ← takeT r1
      let (lg, r3) ← takeD r2
      let (o, r4) ← takeD r3
      let (t2, r5) ← takeD r4
      match r5 with
      | nsec :: r6 => do
          let secs ← parseMSecs nsec r6
          some (grp, ⟨bt, tp, lg, o, t2, secs⟩)
      | [] => none
  | [] => none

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
      | "media", _ =>
          let some (grp, spec) := parseMedia v | fail s!"malformed media {id}"
          let ok := mediaSpecOk spec
          let flat : List R := if ok then (structOk spec).getD [] else []
          let s : Slot := ⟨true, 1, 1, 1, [1, 2, 3], true⟩
          let s' := tryUpdate s ok
          let att := attCode (List.replicate 16 (false, 0)) ok
          let upd := updCode true 1 ok
          pure s!"{id} media grp={grp} ok={b2n ok} att={att} upd={upd} rev={s'.revision} cnt={s'.queue.length} ovf={b2n s'.overflow} n={flat.length} ids={natList (flat.map (fun r => r.id))}"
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
