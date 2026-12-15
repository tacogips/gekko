/-
  Thin oracle driver for the audited definitions in atlas/Atlas.lean. check.py runs it with
  `LEAN_PATH="$RAVEN_LEAN_OLEAN" lean -DwarningAsError=true --run atlas/AtlasDriver.lean`
  after `.raven/raven lean olean atlas/Atlas.lean` published the audited module. It only decodes
  the manifest in ATLAS_CASES, calls the audited definitions and serializes. It contains no
  decision of its own. Stdout is strict JSON Lines: one result per manifest id in manifest order
  and one terminal row `{"v":1,"end":true,"count":N}`. Diagnostics go to stderr.

  Manifest rows (whitespace separated, `id kind ints...`):
    upload  id dw dh x y w h offset stride len hv base
    draw    id sw sh ax ay w h ox oy l t r b pw ph
    verify  id devSame typ fmt w h rw rh depth levels samples arr rd unified storage fb
    target  id w h memoryless
    flush   id n cur next
    batch   id n page0 sc0 page1 sc1 ...
-/
import atlas.Atlas
open Gekko.Atlas

def fail (msg : String) : IO α := throw (IO.userError msg)

def parseInts (ws : List String) : IO (List Int) := do
  match ws.mapM String.toInt? with
  | some xs => pure xs
  | none => fail s!"non-integer field in {ws}"

def jarr (xs : List Nat) : String := "[" ++ ",".intercalate (xs.map toString) ++ "]"

def jev (e : Ev) : String := s!"[{e.1},{e.2.1},{e.2.2.1},{e.2.2.2}]"

def row (id : Int) (kind : String) (body : String) : String :=
  s!"\{\"v\":1,\"id\":{id},\"kind\":\"{kind}\",{body}}"

def pairs : List Int → IO (List Rec)
  | [] => pure []
  | p :: s :: rest => do
      if p < 0 || s < 0 then fail "negative page or scissor id"
      let tl ← pairs rest
      pure ({ page := p.toNat, sc := s.toNat } :: tl)
  | _ => fail "odd number of batch fields"

def handle (line : String) : IO String := do
  let ws := (line.splitOn " ").filter (· ≠ "")
  match ws with
  | idS :: kind :: rest =>
      let some id := idS.toInt? | fail s!"bad id {idS}"
      let xs ← parseInts rest
      match kind, xs with
      | "upload", [dw, dh, x, y, w, h, off, st, len, hv, base] =>
          let c := uploadCode dw dh x y w h off st len hv.toNat base
          let span : Int := if c = 0 then uploadSpan w h st else 0
          pure (row id kind s!"\"err\":{c},\"span\":{span}")
      | "draw", [sw, sh, ax, ay, w, h, ox, oy, l, t, r, b, pw, ph] =>
          pure (row id kind s!"\"err\":{drawCode sw sh ax ay w h ox oy l t r b pw ph}")
      | "verify", [a, b, c, d, e, f, g, i, j, k, l, m, n, o, q] =>
          pure (row id kind
            s!"\"ok\":{verifyCode a.toNat b.toNat c.toNat d.toNat e.toNat f.toNat g.toNat i.toNat j.toNat k.toNat l.toNat m.toNat n.toNat o.toNat q.toNat}")
      | "target", [w, h, ml] =>
          pure (row id kind s!"\"ok\":{targetCode w.toNat h.toNat ml.toNat}")
      | "flush", [n, cur, next] =>
          pure (row id kind s!"\"flush\":{flushCode n.toNat cur.toNat next.toNat}")
      | "batch", n :: fields =>
          let recs ← pairs fields
          if recs.length ≠ n.toNat then fail s!"batch {id}: declared {n} records, got {recs.length}"
          let es := plan recs
          let st := statsOf es
          pure (row id kind s!"\"events\":[{",".intercalate (es.map jev)}],\"stats\":{jarr st}")
      | _, _ => fail s!"unknown or malformed row {line}"
  | _ => fail s!"malformed row {line}"

def main : IO Unit := do
  let some path ← IO.getEnv "ATLAS_CASES" | fail "ATLAS_CASES is not set"
  let text ← IO.FS.readFile path
  let lines := (text.splitOn "\n").filter (fun l => l ≠ "")
  let mut count := 0
  for line in lines do
    IO.println (← handle line)
    count := count + 1
  if count = 0 then fail "empty manifest"
  IO.println s!"\{\"v\":1,\"end\":true,\"count\":{count}}"
