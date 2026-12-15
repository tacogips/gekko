import text.emphasis.Emphasis
/-
  Independent vector emitter for the audited definitions in text/emphasis/Emphasis.lean.
  check.py runs it as
      lean --run text/emphasis/Vectors.lean
  after `.raven/raven lean olean text/emphasis/Emphasis.lean` published the module. It prints
  only keyed rows on stdout:

      ROW <kind> <id> | <inputs k=v ...> | <expected k=v ...>

  check.py splits each row: the inputs (with the case id) go to the Odin adapter in
  text/emphasis_test.odin, which evaluates the REAL private production decisions; the
  expected columns never reach production. check.py compares the Odin rows with these by
  unique id and exact counts.

  Operands of `box` are numerators over 1024 (exact dyadic f64 values in Odin). Style ids of
  `grp` and `proj` use the table styleOf (below), mirrored by the Odin adapter:
    0 (c0,f0) clear   1 (c1,f0) opaque      2 (c1,f1) opaque oblique
    3 (c1,f3) opaque oblique+bold   4 (c3,f2) half opacity bold
    5 (c0,f3) clear with flags      6 (c2,f2) opaque bold
-/
open Gekko.Text.Styled
open Gekko.Text.Emphasis

def styleOf : Nat → Sty
  | 0 => ⟨0, 0⟩
  | 1 => ⟨1, 0⟩
  | 2 => ⟨1, 1⟩
  | 3 => ⟨1, 3⟩
  | 4 => ⟨3, 2⟩
  | 5 => ⟨0, 3⟩
  | _ => ⟨2, 2⟩

def showSty (s : Sty) : String := s!"{s.c}.{s.f}"

def b2n (b : Bool) : Nat := if b then 1 else 0

/-! ### Bounds -/

def boxOut (l r b t adv asc desc h d sx sy : Int) : String :=
  let code := boxCode l r b t adv asc desc h d sx sy
  if code = 0 then
    match edges l r b t h d sx sy with
    | (x0, x1, y0, y1) =>
      s!"err=0 x0={x0} y0={y0} w={x1 - x0} h={y1 - y0} stride={4 * (x1 - x0)} bytes={4 * (x1 - x0) * (y1 - y0)}"
  else s!"err={code} x0=0 y0=0 w=0 h=0 stride=0 bytes=0"

def emitBox (id : Nat) (l r b t adv asc desc h d sx sy : Int) (tag : String) (code : Nat) : IO Unit := do
  let out : String :=
    if code = 99 then boxOut l r b t adv asc desc h d sx sy
    else s!"err={code} x0=0 y0=0 w=0 h=0 stride=0 bytes=0"
  IO.println s!"ROW box {id} | l={l} r={r} b={b} t={t} adv={adv} asc={asc} desc={desc} h={h} d={d} sx={sx} sy={sy} tag={tag} | {out}"

def emitBoxes : IO Unit := do
  let mut id := 0
  -- Finite grid. Advance, ascent and descent follow the union.
  for l in ([0, -2048, 1024] : List Int) do
    for r in ([10240, 40960] : List Int) do
      for b in ([-3072, 0, -1024] : List Int) do
        for t in ([12288, 24576] : List Int) do
          for hd in ([(0, 0), (205, 0), (0, 1024), (205, 683)] : List (Int × Int)) do
            for ss in ([(1024, 1024), (2048, 2048), (1280, 1536)] : List (Int × Int)) do
              emitBox id l r b t r (max t 0) (max (-b) 0) hd.1 hd.2 ss.1 ss.2 "none" 99
              id := id + 1
  -- Dimension, stride and byte caps: width 16384 and height 4096 accepted, one more rejected.
  for r in ([16381, 16382, 16383] : List Int) do
    for ht in ([2046, 2047] : List Int) do
      emitBox id 0 (r * 1024) (-2047 * 1024) (ht * 1024) (r * 1024) (ht * 1024) (2047 * 1024) 0 0 1024 1024 "none" 99
      id := id + 1
  -- Narrow tall box: height limit 16384.
  for ht in ([8190, 8191, 8192] : List Int) do
    emitBox id 0 (4 * 1024) (-8191 * 1024) (ht * 1024) (4 * 1024) (ht * 1024) (8191 * 1024) 0 0 1024 1024 "none" 99
    id := id + 1
  -- Edge guard: far beyond 1e7 (rejected before any narrowing) and large negatives.
  for e in ([9999998, 9999999, 10000000, 10000001, 4000000000] : List Int) do
    emitBox id 0 (e * 1024) (-1024) 1024 1024 1024 1024 0 0 1024 1024 "none" 99
    id := id + 1
    emitBox id (-e * 1024) 1024 (-1024) 1024 1024 1024 1024 0 0 1024 1024 "none" 99
    id := id + 1
    emitBox id 0 1024 (-e * 1024) 1024 1024 1024 (e * 1024) 0 0 1024 1024 "none" 99
    id := id + 1
    emitBox id 0 1024 (-1024) (e * 1024) 1024 (e * 1024) 1024 0 0 1024 1024 "none" 99
    id := id + 1
  -- Shear and bold expansion that only overflows after expansion.
  emitBox id 0 1024 (-1024) (60000 * 1024) 1024 (60000 * 1024) 1024 205 0 (64 * 1024) (64 * 1024) "none" 99
  id := id + 1
  -- Scale bounds: zero, negative, 64 accepted, just above rejected.
  for sx in ([0, -1, 1, 65536, 65537, 1000000] : List Int) do
    emitBox id 0 10240 (-1024) 12288 10240 12288 1024 0 0 sx 1024 "none" 99
    id := id + 1
    emitBox id 0 10240 (-1024) 12288 10240 12288 1024 0 0 1024 sx "none" 99
    id := id + 1
  -- Malformed operands (native), alone and combined with a bad scale (scale wins).
  let base : List Int := [0, 10240, -1024, 12288, 10240, 12288, 1024, 205, 683, 1024, 1024]
  for i in [4, 5, 6, 7, 8] do
    let mut v := base
    v := v.set i (-1)
    for badScale in ([false, true] : List Bool) do
      let sx : Int := if badScale then 0 else 1024
      let code := if badScale then 1 else 3
      emitBox id (v.getD 0 0) (v.getD 1 0) (v.getD 2 0) (v.getD 3 0) (v.getD 4 0) (v.getD 5 0)
        (v.getD 6 0) (v.getD 7 0) (v.getD 8 0) sx 1024 "none" code
      id := id + 1
  emitBox id 10240 0 (-1024) 12288 10240 12288 1024 0 0 1024 1024 "none" 3
  id := id + 1
  emitBox id 0 10240 12288 (-1024) 10240 12288 1024 0 0 1024 1024 "none" 3
  id := id + 1
  -- Nonfinite operands, tagged: any scale field gives 1, any other field gives 3, and a bad
  -- scale beats a nonfinite operand.
  let fields : List String := ["l", "r", "b", "t", "adv", "asc", "desc", "h", "d", "sx", "sy"]
  for f in fields do
    for tg in ["nan", "inf", "ninf"] do
      let code := if f = "sx" ∨ f = "sy" then 1 else 3
      emitBox id 0 10240 (-1024) 12288 10240 12288 1024 0 0 1024 1024 s!"{f}:{tg}" code
      id := id + 1
  emitBox id 0 10240 (-1024) 12288 10240 12288 1024 0 0 0 1024 "l:nan" 1
  id := id + 1

/-! ### Grouping -/

def emitGroups : IO Unit := do
  let alphabet : List Nat := [1, 2, 4, 5]
  let mut seqs : List (List Nat) := [[]]
  let mut frontier : List (List Nat) := [[]]
  for _ in [0:5] do
    let mut next : List (List Nat) := []
    for s in frontier do
      for a in alphabet do
        next := next ++ [s ++ [a]]
    seqs := seqs ++ next
    frontier := next
  seqs := seqs ++ [[1, 1, 1, 1, 1, 1, 1, 1], [1, 2, 1, 2, 1, 2, 1, 2], [5, 5, 0, 0, 5, 3, 3, 6, 6, 4]]
  let mut id := 0
  for s in seqs do
    let styles := s.map styleOf
    let bs := blocks styles
    let spans := String.intercalate ";" (bs.map fun (a, e, k) => s!"{a}-{e}:{showSty k}")
    let seqStr := String.intercalate "," (s.map toString)
    IO.println s!"ROW grp {id} | seq={seqStr} | n={bs.length} spans={spans} strikes={strikeSum bs}"
    id := id + 1

/-! ### Projection and plan -/

def runsOf (l : List (Nat × Nat × Nat)) : List (Run Sty) :=
  l.map fun (lo, hi, sid) => ⟨lo, hi, styleOf sid⟩

def flagsOr (l : List Sty) : Nat := visFlags l

def emitProj : IO Unit := do
  let stopSets : List (Nat × List Nat) :=
    [(6, [0, 1, 2, 3, 4, 5, 6]), (6, [0, 3, 6]), (6, [0, 1, 5, 6]), (2, [0, 2]), (3, [0, 1, 3])]
  let runSets : List (List (Nat × Nat × Nat)) :=
    [ [], [(0, 6, 2)], [(0, 1, 2)], [(1, 3, 3)], [(1, 6, 2)], [(0, 2, 2), (2, 4, 3), (4, 6, 4)],
      [(0, 1, 5), (3, 6, 6)], [(1, 2, 0)], [(0, 3, 1), (3, 6, 1)], [(2, 3, 4)], [(4, 5, 5)],
      [(0, 1, 2), (1, 2, 1), (2, 3, 2)], [(5, 6, 3)], [(3, 3, 3)], [(0, 2, 4), (3, 5, 4)] ]
  let mut id := 0
  for (len, ss) in stopSets do
    for dsid in ([0, 1, 4] : List Nat) do
      for raw in runSets do
        -- Keep only run lists that are sorted, disjoint, nonempty, in range for this line.
        let ok := raw.all (fun (lo, hi, _) => lo < hi ∧ hi ≤ len) &&
          (raw.zip (raw.drop 1)).all (fun ((_, h1, _), (l2, _, _)) => h1 ≤ l2)
        if ok then
          let d : Sty := ⟨(styleOf dsid).c, 0⟩
          let rs := runsOf raw
          let proj := project ss rs
          let segments := segs d len 0 proj
          let styles := String.intercalate "," (ss.map fun s => showSty (lookup d proj s))
          let first := segments.headD d
          let scan := scanStops ss len d rs
          let vis := scan.any visible
          let multi := segments.any fun s => s.c != first.c
          let visSegs := segments.filter visible
          let common := visSegs.all fun s => alphaOf s.c = alphaOf (visSegs.headD d).c
          let mode := if !vis then 0 else if flagsOr scan != 0 then 3 else if multi then 2 else 1
          let rawStr := String.intercalate ";" (raw.map fun (lo, hi, sid) => s!"{lo}-{hi}:{sid}")
          let stopStr := String.intercalate "," (ss.map toString)
          IO.println s!"ROW proj {id} | len={len} stops={stopStr} def={dsid} runs={rawStr} | styles={styles} vis={b2n vis} multi={b2n multi} flags={flagsOr scan} mode={mode} common={b2n common} first={showSty first}"
          id := id + 1

/-! ### Flag mask -/

def emitFlags : IO Unit := do
  let mut id := 0
  for f in ([0, 1, 2, 3, 4, 5, 7, 8, 127, 128, 255] : List Nat) do
    IO.println s!"ROW flags {id} | bits={f} | ok={b2n (flagsValid f)}"
    id := id + 1

/-! ### Scalar-aligned range validation and UTF-16 lookup

The shared fixture is A, a supplementary emoji, e with a combining acute,
and 日. The accent has a scalar prefix but no separate caret stop.
-/
def scalarBytes : List Int := [0, 1, 5, 6, 8, 11]

def emitRanges : IO Unit := do
  let mut id := 0
  for prior in ([0, 1, 5] : List Int) do
    for li in [:14] do
      for hi in [:14] do
        let a := (li : Int) - 1
        let b := (hi : Int) - 1
        for bits in ([3, 4] : List Nat) do
          let ok := decide (prior ≤ a ∧ a < b ∧ a ∈ scalarBytes ∧ b ∈ scalarBytes) && flagsValid bits
          let err := if ok then 0 else 4
          IO.println s!"ROW range {id} | prev={prior} lo={a} hi={b} bits={bits} | err={err}"
          id := id + 1

def emitUnits : IO Unit := do
  let rs := runsOf [(1, 5, 3), (5, 6, 2), (6, 8, 4), (8, 11, 6)]
  let units : List (Int × Nat) := [(0, 0), (1, 1), (3, 5), (4, 6), (5, 8)]
  let stops := [0, 1, 5, 8, 11]
  for id in [:9] do
    let u := (id : Int) - 1
    let expected := match units.find? (fun row => row.1 == u) with
      | none => "err=8 style=0.0"
      | some (_, byte) =>
        let stop := stops.foldl (fun prev x => if x ≤ byte then x else prev) 0
        s!"err=0 style={showSty (lookup (styleOf 1) rs stop)}"
    IO.println s!"ROW unit {id} | unit={u} | {expected}"

/-- Exact integer rectangles. The tagged overflow cases model the result of
adding two largest finite f64 values, separately on each axis. -/
def emitUnion : IO Unit := do
  let mut id := 0
  for tag in ["finite", "sumX", "sumY", "null", "nan"] do
    for w in ([-1, 0, 3, 20] : List Int) do
      for h in ([-1, 0, 2, 18] : List Int) do
        let expected :=
          if tag == "null" then "err=0 l=0 r=10 b=-2 t=8"
          else if tag != "finite" || w < 0 || h < 0 then "err=7 l=0 r=0 b=0 t=0"
          else if w == 0 && h == 0 then "err=0 l=0 r=10 b=-2 t=8"
          else s!"err=0 l=-3 r={max 10 (w - 3)} b=-4 t={max 8 (h - 4)}"
        IO.println s!"ROW union {id} | tag={tag} w={w} h={h} | {expected}"
        id := id + 1

def main : IO Unit := do
  emitBoxes
  emitGroups
  emitProj
  emitFlags
  emitRanges
  emitUnits
  emitUnion
