/-
  Thin oracle driver for the audited definitions in layout/Layout.lean. check.py runs it with
  `LEAN_PATH="$RAVEN_LEAN_OLEAN" lean -DwarningAsError=true --run layout/LayoutDriver.lean`
  after `.raven/raven lean olean layout/Layout.lean` published the audited module. It only decodes
  the manifest in LAYOUT_CASES, calls the audited definitions and serializes. It contains no
  decision of its own. Stdout is strict JSON Lines: one result per manifest id in manifest order
  and one terminal row `{"v":1,"end":true,"count":N}`. Diagnostics go to stderr.

  Manifest rows (whitespace separated integers after the id and kind, all lengths in ticks):
    fit    id wrap gap inner n b1 .. bn
    grow   id gap inner n base1 cap1 weight1 .. basen capn weightn
    snap   id scale left width
    align  id mode inner size           (mode 0 Start, 1 Center, 2 End, 3 Stretch)
-/
import layout.Layout
open Gekko.Layout

def fail (msg : String) : IO α := throw (IO.userError msg)

def parseInts (ws : List String) : IO (List Int) := do
  match ws.mapM String.toInt? with
  | some xs => pure xs
  | none => fail s!"non-integer field in {ws}"

def jarr (xs : List Int) : String := "[" ++ ",".intercalate (xs.map toString) ++ "]"

def row (id : Int) (kind : String) (body : String) : String :=
  s!"\{\"v\":1,\"id\":{id},\"kind\":\"{kind}\",{body}}"

def triples : List Int → IO (List (Int × Int × Int))
  | [] => pure []
  | b :: c :: w :: rest => do
      let tl ← triples rest
      pure ((b, c, w) :: tl)
  | _ => fail "grow fields are not a multiple of three"

def handle (line : String) : IO String := do
  let ws := (line.splitOn " ").filter (· ≠ "")
  match ws with
  | idS :: kind :: rest =>
      let some id := idS.toInt? | fail s!"bad id {idS}"
      let xs ← parseInts rest
      match kind, xs with
      | "fit", wrap :: gap :: inner :: n :: bases =>
          if bases.length ≠ n.toNat then fail s!"fit {id}: declared {n} bases"
          let lines := lineNos (wrap ≠ 0) gap inner bases 0 0 0
          let xsOut := placeX gap bases lines 0 0
          pure (row id kind s!"\"lines\":{jarr (lines.map (fun (l : Nat) => Int.ofNat l))},\"x\":{jarr xsOut}")
      | "grow", gap :: inner :: n :: fields =>
          let ch ← triples fields
          if ch.length ≠ n.toNat then fail s!"grow {id}: declared {n} children"
          pure (row id kind s!"\"shares\":{jarr (growLine gap inner ch)}")
      | "snap", [scale, left, width] =>
          let s0 := snap scale left
          pure (row id kind s!"\"start\":{s0},\"span\":{snap scale (left + width) - s0}")
      | "align", [mode, inner, size] =>
          let r := alignCase mode inner size
          pure (row id kind s!"\"off\":{r.1},\"w\":{r.2}")
      | _, _ => fail s!"unknown or malformed row {line}"
  | _ => fail s!"malformed row {line}"

def main : IO Unit := do
  let some path ← IO.getEnv "LAYOUT_CASES" | fail "LAYOUT_CASES is not set"
  let text ← IO.FS.readFile path
  let lines := (text.splitOn "\n").filter (fun l => l ≠ "")
  let mut count := 0
  for line in lines do
    IO.println (← handle line)
    count := count + 1
  if count = 0 then fail "empty manifest"
  IO.println s!"\{\"v\":1,\"end\":true,\"count\":{count}}"
