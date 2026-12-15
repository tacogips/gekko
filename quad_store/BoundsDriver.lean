/-
  Thin oracle driver for the audited definitions in quad_store/Bounds.lean. check.py runs it with
  `LEAN_PATH="$RAVEN_LEAN_OLEAN" lean -DwarningAsError=true --run quad_store/BoundsDriver.lean`
  after `.raven/raven lean olean quad_store/Bounds.lean` published the audited module. It only
  decodes the manifest in QUAD_STORE_CASES, calls the audited definitions and serializes. It
  contains no decision of its own. Stdout is strict JSON Lines: one result per manifest id in
  manifest order and one terminal row `{"v":1,"end":true,"count":N}`. Diagnostics go to stderr.

  Manifest rows (whitespace separated, `id kind ints...`):
    dbl    id c
    clamp  id raw
    size   id n limit
    grow   id cap limit n
    range  id cap limit live first count present
    box    id left top right bottom w h
    chain  id limit n1 n2 ...        (starts from capacity 0, live 0)
-/
import quad_store.Bounds
open Gekko.QuadStore

def fail (msg : String) : IO α := throw (IO.userError msg)

def parseInts (ws : List String) : IO (List Int) := do
  match ws.mapM String.toInt? with
  | some xs => pure xs
  | none => fail s!"non-integer field in {ws}"

def row (id : Int) (kind : String) (body : String) : String :=
  s!"\{\"v\":1,\"id\":{id},\"kind\":\"{kind}\",{body}}"

/-- One upload transition per entry: error code, capacity and live count afterwards. -/
def chain (limit : Int) : List Int → Int → List String
  | [], _ => []
  | n :: rest, cap =>
      let cap' := stepCap cap limit n
      s!"[{growCode cap limit n},{cap'},{stepLive cap limit n}]" :: chain limit rest cap'

def handle (line : String) : IO String := do
  let ws := (line.splitOn " ").filter (· ≠ "")
  match ws with
  | idS :: kind :: rest =>
      let some id := idS.toInt? | fail s!"bad id {idS}"
      let xs ← parseInts rest
      match kind, xs with
      | "dbl", [c] => pure (row id kind s!"\"val\":{satDouble c}")
      | "clamp", [raw] => pure (row id kind s!"\"val\":{clampLimit raw}")
      | "size", [n, limit] =>
          pure (row id kind s!"\"err\":{sizeCode n limit},\"bytes\":{sizeBytes n limit}")
      | "grow", [cap, limit, n] =>
          pure (row id kind
            s!"\"err\":{growCode cap limit n},\"want\":{growWant cap limit n},\"bytes\":{growBytes cap limit n}")
      | "range", [cap, limit, live, first, count, present] =>
          let c := rangeCode cap limit live first count present.toNat
          let off : Int := if c = 0 then 32 * first else 0
          let span : Int := if c = 0 then 32 * count else 0
          pure (row id kind s!"\"err\":{c},\"offset\":{off},\"span\":{span}")
      | "box", [l, t, r, b, w, h] =>
          pure (row id kind s!"\"ok\":{boxCode l t r b w h}")
      | "chain", limit :: ns =>
          pure (row id kind s!"\"steps\":[{",".intercalate (chain limit ns 0)}]")
      | _, _ => fail s!"unknown or malformed row {line}"
  | _ => fail s!"malformed row {line}"

def main : IO Unit := do
  let some path ← IO.getEnv "QUAD_STORE_CASES" | fail "QUAD_STORE_CASES is not set"
  let text ← IO.FS.readFile path
  let lines := (text.splitOn "\n").filter (fun l => l ≠ "")
  let mut count := 0
  for line in lines do
    IO.println (← handle line)
    count := count + 1
  if count = 0 then fail "empty manifest"
  IO.println s!"\{\"v\":1,\"end\":true,\"count\":{count}}"
