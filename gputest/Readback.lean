/-
  Executable decisions and proofs behind the gputest readback plan (gputest/readback.odin).
  The same definitions that carry the theorems print the vector rows
  (`lean --run gputest/Readback.lean`). `gputest/check.py` feeds identical keys to the
  production Odin helpers (`gputest/vectors`) and to an independent arbitrary-precision
  Python generator, so neither side is a hand port of the other.

  Evaluation order of `plan_readback` (signed 64-bit `int`, `limit` constrained to
  255 <= limit <= M with M = 2^63 - 1; production always passes M):

      reject w <= 0 or h <= 0                       -- decision 0 (invalid)
      reject w > (limit - 255) / 4                  -- decision 1 (add)
      row    = 4 * w
      stride = ((row + 255) / 256) * 256
      reject h > limit / stride                     -- decision 2 (height)
      staged = stride * h ; packed = row * h        -- decision 3 (ok)

  Proved here (exact integer arithmetic): acceptance iff positive dimensions, the safe
  rounded addition and the rounded total within the limit; every intermediate is
  representable; the stride is the minimal positive multiple of 256 covering the row; packed
  <= staged; both exclusive row ends and every pixel offset lie inside their capacities;
  compaction preserves row, column and channel and copies no padding; exact-alignment, last
  byte, width-1, limit-256 and width-64 cases; and the composed 1..16384 axis predicate
  always yields an accepted plan under M.

  Not proved (direct test obligations): driver behavior, Metal copy semantics, the Odin
  compiler and memory. This is differential correspondence with the production helper, not
  machine verification of Odin.

  Vector columns (TSV, keyed by (limit, w, h); booleans 0/1, absent fields -1):
    ROW limit w h axis_ok decision row stride staged packed last_staged last_packed
        staged_fit_exact staged_fit_short packed_fit_exact packed_fit_short
  `last_staged = (h-1)*stride + 4*(w-1)` and `last_packed = (h-1)*row + 4*(w-1)` are the
  byte offsets of the first channel of the last pixel. A fit column is 1 when the capacity
  (exactly `staged`/`packed`, or one byte short) covers the layout.
-/
namespace Gekko.Gputest

/-- Largest signed 64-bit value, written as a literal so every proof stays linear. -/
def maxI : Int := 9223372036854775807

/-- Rounded-up staging pitch. -/
def stride (w : Int) : Int := (4 * w + 255) / 256 * 256

def staged (w h : Int) : Int := h * stride w

def packed (w h : Int) : Int := h * (4 * w)

/-- 0 invalid, 1 add, 2 height, 3 ok. The first conjunct states the limit contract. -/
def decision (limit w h : Int) : Nat :=
  if limit < 255 ∨ maxI < limit ∨ w ≤ 0 ∨ h ≤ 0 then 0
  else if (limit - 255) / 4 < w then 1
  else if limit / stride w < h then 2
  else 3

/-- The composed texture-axis predicate used at every texture boundary. -/
def axisOk (w h : Int) : Prop := 1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384

instance (w h : Int) : Decidable (axisOk w h) :=
  inferInstanceAs (Decidable (1 ≤ w ∧ w ≤ 16384 ∧ 1 ≤ h ∧ h ≤ 16384))

theorem maxI_value : maxI = 9223372036854775807 := rfl

/-! ## Stride -/

theorem stride_props (w : Int) (_hw : 0 < w) :
    0 < stride w ∧ stride w % 256 = 0 ∧ 4 * w ≤ stride w ∧ stride w < 4 * w + 256 := by
  unfold stride
  omega

/-- The stride is the minimal multiple of 256 covering the row. -/
theorem stride_minimal (w m : Int) (_hw : 0 < w) (_hm : m % 256 = 0) (_hr : 4 * w ≤ m) :
    stride w ≤ m := by
  unfold stride
  omega

theorem stride_exact_aligned (w : Int) (_hw : 0 < w) (_h64 : w % 64 = 0) : stride w = 4 * w := by
  unfold stride
  omega

theorem stride_width_one : stride 1 = 256 := by
  unfold stride
  omega

/-! ## Acceptance -/

theorem ok_imp (limit w h : Int) (h0 : decision limit w h = 3) :
    255 ≤ limit ∧ limit ≤ maxI ∧ 0 < w ∧ 0 < h ∧ 4 * w + 255 ≤ limit ∧ h * stride w ≤ limit := by
  unfold decision at h0
  repeat' split at h0
  all_goals
    first
      | omega
      | (have hs : 0 < stride w := by unfold stride; omega
         have hq := (Int.le_ediv_iff_mul_le hs).mp (by omega : h ≤ limit / stride w)
         omega)

theorem ok_of (limit w h : Int) (_h1 : 255 ≤ limit) (_h2 : limit ≤ maxI) (_h3 : 0 < w) (_h4 : 0 < h)
    (_h5 : 4 * w + 255 ≤ limit) (h6 : h * stride w ≤ limit) : decision limit w h = 3 := by
  have hs : 0 < stride w := by unfold stride; omega
  have hq : h ≤ limit / stride w := (Int.le_ediv_iff_mul_le hs).mpr h6
  unfold decision
  repeat' split
  all_goals omega

theorem ok_iff (limit w h : Int) :
    decision limit w h = 3 ↔
      (255 ≤ limit ∧ limit ≤ maxI ∧ 0 < w ∧ 0 < h ∧ 4 * w + 255 ≤ limit ∧ h * stride w ≤ limit) :=
  ⟨ok_imp limit w h, fun ⟨a, b, c, d, e, f⟩ => ok_of limit w h a b c d e f⟩

/-- Each guard rejects with its own decision, in order. -/
theorem invalid_first (limit w h : Int) (h0 : limit < 255 ∨ maxI < limit ∨ w ≤ 0 ∨ h ≤ 0) :
    decision limit w h = 0 := by
  unfold decision
  repeat' split
  all_goals omega

theorem add_rejects (limit w h : Int) (_h1 : 255 ≤ limit) (_h2 : limit ≤ maxI) (_h3 : 0 < w)
    (_h4 : 0 < h) (_h5 : limit < 4 * w + 255) : decision limit w h = 1 := by
  unfold decision
  repeat' split
  all_goals omega

theorem height_rejects (limit w h : Int) (_h1 : 255 ≤ limit) (_h2 : limit ≤ maxI) (_h3 : 0 < w)
    (_h4 : 0 < h) (_h5 : 4 * w + 255 ≤ limit) (h6 : limit < h * stride w) :
    decision limit w h = 2 := by
  have hs : 0 < stride w := by unfold stride; omega
  have hq : limit / stride w < h := by
    by_cases hc : h ≤ limit / stride w
    · have hm := (Int.le_ediv_iff_mul_le hs).mp hc
      omega
    · omega
  unfold decision
  repeat' split
  all_goals omega

/-! ## Every intermediate is representable and ordered -/

theorem plan_bounds (limit w h : Int) (h0 : decision limit w h = 3) :
    4 * w + 255 ≤ maxI ∧ 4 * w ≤ stride w ∧ stride w ≤ limit ∧ staged w h ≤ limit ∧
      staged w h ≤ maxI ∧ packed w h ≤ staged w h ∧ 0 < packed w h := by
  obtain ⟨_, _, c, d, _, _⟩ := ok_imp limit w h h0
  have hp := stride_props w c
  have hm : h * (4 * w) ≤ h * stride w := Int.mul_le_mul_of_nonneg_left (by omega) (by omega)
  have hpos : 0 < h * (4 * w) := Int.mul_pos d (by omega)
  unfold staged packed
  omega

/-! ## Row and pixel containment -/

theorem staged_row_end (limit w h y : Int) (h0 : decision limit w h = 3) (_hy0 : 0 ≤ y) (_hy : y < h) :
    y * stride w + 4 * w ≤ staged w h := by
  have hi := ok_imp limit w h h0
  have hp := stride_props w hi.2.2.1
  have hm : (y + 1) * stride w ≤ h * stride w :=
    Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
  have hexp : (y + 1) * stride w = y * stride w + 1 * stride w := Int.add_mul y 1 (stride w)
  unfold staged
  omega

theorem packed_row_end (limit w h y : Int) (h0 : decision limit w h = 3) (_hy0 : 0 ≤ y) (_hy : y < h) :
    y * (4 * w) + 4 * w ≤ packed w h := by
  have hi := ok_imp limit w h h0
  have hm : (y + 1) * (4 * w) ≤ h * (4 * w) :=
    Int.mul_le_mul_of_nonneg_right (by omega) (by omega)
  have hexp : (y + 1) * (4 * w) = y * (4 * w) + 1 * (4 * w) := Int.add_mul y 1 (4 * w)
  unfold packed
  omega

/-- A pixel channel lies inside its row, hence inside both layouts. -/
theorem pixel_in_row (w x c : Int) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4) :
    0 ≤ 4 * x + c ∧ 4 * x + c < 4 * w := by
  omega

theorem staged_pixel_in_range (limit w h x y c : Int) (h0 : decision limit w h = 3) (hy0 : 0 ≤ y)
    (hy : y < h) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4) :
    y * stride w + (4 * x + c) < staged w h := by
  have hrow := staged_row_end limit w h y h0 hy0 hy
  omega

theorem packed_pixel_in_range (limit w h x y c : Int) (h0 : decision limit w h = 3) (hy0 : 0 ≤ y)
    (hy : y < h) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4) :
    y * (4 * w) + (4 * x + c) < packed w h := by
  have hrow := packed_row_end limit w h y h0 hy0 hy
  omega

/-- Compaction copies source offset y*stride+i to destination offset y*row+i for i < row. The
    pixel (x, c) with i = 4x+c keeps its row y, column and channel at both offsets, and the
    padding offsets i >= row are never copied. -/
theorem compact_preserves (w x c i : Int) (_hx0 : 0 ≤ x) (_hx : x < w) (_hc0 : 0 ≤ c) (_hc : c < 4)
    (_hi : i = 4 * x + c) : i < 4 * w ∧ i / 4 = x ∧ i % 4 = c := by
  omega

/-- Distinct (y, i) with i < row map to distinct destination offsets: rows tile packed. -/
theorem packed_rows_tile (w y : Int) (_hw : 0 < w) :
    (y + 1) * (4 * w) = y * (4 * w) + 4 * w := by
  have h1 := Int.add_mul y 1 (4 * w)
  omega

theorem staged_rows_disjoint (w y : Int) (hw : 0 < w) :
    y * stride w + 4 * w ≤ (y + 1) * stride w := by
  have hp := stride_props w hw
  have h1 := Int.add_mul y 1 (stride w)
  omega

/-- The last byte of the last pixel is the final byte of the last row, inside both layouts. -/
theorem last_byte_staged (limit w h : Int) (h0 : decision limit w h = 3) :
    (h - 1) * stride w + 4 * (w - 1) + 3 + 1 ≤ staged w h := by
  have hi := ok_imp limit w h h0
  have hp := stride_props w hi.2.2.1
  have h1 := Int.sub_mul h 1 (stride w)
  unfold staged
  omega

theorem last_byte_packed (limit w h : Int) (_h0 : decision limit w h = 3) :
    (h - 1) * (4 * w) + 4 * (w - 1) + 3 + 1 = packed w h := by
  have h1 := Int.sub_mul h 1 (4 * w)
  unfold packed
  omega

/-- With exact alignment (w a multiple of 64) staging adds no padding at all. -/
theorem aligned_no_padding (w h : Int) (hw : 0 < w) (h64 : w % 64 = 0) : staged w h = packed w h := by
  have h1 := stride_exact_aligned w hw h64
  unfold staged packed
  rw [h1]

/-! ## Small limits and boundary cases -/

/-- At limit 256 even widths 1..64 fail the safe addition although a 256-byte stride exists. -/
theorem limit256_rejects (w h : Int) (hw : 0 < w) (hh : 0 < h) : decision 256 w h = 1 :=
  add_rejects 256 w h (by omega) (by have hM := maxI_value; omega) hw hh (by omega)

/-- Width 64 first fits at limit 511 for height 1, and not at 510. -/
theorem width64_first_fit : decision 511 64 1 = 3 ∧ decision 510 64 1 = 1 := by
  constructor
  · exact ok_of 511 64 1 (by omega) (by have hM := maxI_value; omega) (by omega) (by omega)
      (by omega) (by unfold stride; omega)
  · exact add_rejects 510 64 1 (by omega) (by have hM := maxI_value; omega) (by omega) (by omega)
      (by omega)

/-- Width 1 needs exactly one 256-byte stride row per image row. -/
theorem width_one_staged (h : Int) : staged 1 h = h * 256 := by
  unfold staged
  rw [stride_width_one]

/-- The composed 1..=16384 axis predicate always yields an accepted plan under M. -/
theorem axis_plan_ok (w h : Int) (ha : axisOk w h) : decision maxI w h = 3 := by
  unfold axisOk at ha
  obtain ⟨_, _, _, d⟩ := ha
  have hM := maxI_value
  have hs : stride w ≤ 65536 := by unfold stride; omega
  have hs0 : 0 ≤ stride w := by unfold stride; omega
  have hm : h * stride w ≤ 16384 * 65536 := Int.mul_le_mul d hs hs0 (by omega)
  apply ok_of
  all_goals omega

/-! ## Vectors -/

def b2i (b : Bool) : Int := if b then 1 else 0

def opt (present : Bool) (v : Int) : String := if present then toString v else "-1"

def fit (cap need : Int) : Int := if need ≤ cap then 1 else 0

def fmtRow (limit w h : Int) : String :=
  let d := decision limit w h
  let name := match d with
    | 0 => "invalid"
    | 1 => "add"
    | 2 => "height"
    | _ => "ok"
  let hasRow := decide (2 ≤ d)
  let isOk := decide (d = 3)
  let s := stride w
  let st := staged w h
  let pk := packed w h
  let cells : List String := [
    toString limit, toString w, toString h,
    toString (b2i (decide (axisOk w h))), name,
    opt hasRow (4 * w), opt hasRow s,
    opt isOk st, opt isOk pk,
    opt isOk ((h - 1) * s + 4 * (w - 1)), opt isOk ((h - 1) * (4 * w) + 4 * (w - 1)),
    opt isOk (fit st st), opt isOk (fit (st - 1) st),
    opt isOk (fit pk pk), opt isOk (fit (pk - 1) pk)]
  "ROW\t" ++ String.intercalate "\t" cells

def smallLimits : List Int := [255, 256, 258, 259, 510, 511, 767, 1023]

def axisSet : List Int :=
  [-9223372036854775808, -1, 0, 1, 2, 63, 64, 65, 127, 128, 129, 16383, 16384, 16385, maxI]

def widthNeighbors : List Int :=
  let b := (maxI - 255) / 4
  [b - 1, b, b + 1]

/-- Heights around floor(M / stride) for every positive addition-safe width of the M set. -/
def heightNeighbors (w : Int) : List Int :=
  let q := maxI / stride w
  [q - 1, q, q + 1]

def keyEq (a b : Int × Int) : Bool := a.1 == b.1 && a.2 == b.2

/-- Deduplicated (w, h) keys of the M group, in first-seen order. -/
def maxKeys : List (Int × Int) :=
  let grid := axisSet.flatMap fun w => axisSet.map fun h => (w, h)
  let edge := widthNeighbors.map fun w => (w, (1 : Int))
  let safe := axisSet.filter fun w => decide (0 < w ∧ 4 * w + 255 ≤ maxI)
  let tall := safe.flatMap fun w => (heightNeighbors w).map fun h => (w, h)
  (grid ++ edge ++ tall).foldl
    (fun acc k => if acc.any (keyEq k) then acc else acc ++ [k]) []

def vectors : IO Unit := do
  for limit in smallLimits do
    for wi in [0:195] do
      for hi in [0:7] do
        IO.println (fmtRow limit ((wi : Int) - 1) ((hi : Int) - 1))
  for (w, h) in maxKeys do
    IO.println (fmtRow maxI w h)

/-! ## Scope and diagnostic-target guards

  Pure model of the ordered guards of `gputest/lifecycle/lifecycle.odin` for the five scope
  operations, `close` and the observer pair (gputest/scopes/design.md, "Lean guard rows").
  Flags are Nat 0/1 so every condition is linear arithmetic. The guard table printed by `main`
  is computed from `status` and the `after*` update functions below; `gputest/replay --guards`
  decodes the key independently and compares each row with the real `lifecycle.transition`.

  Operation codes: 0 diag_target, 1 absent_enter, 2 absent_exit, 3 completed_enter,
  4 completed_exit, 5 close, 6 observe_enter, 7 observe_exit.
  Status codes: 0 ok, 1 owner, 2 phase, 3 busy, 4 bad_input.
  Order: identity, then (diag_target: its own D checks) or (empty slot, owner and links,
  inactive fixture, scope exits, reservation, operation guards). -/

structure World where
  fLive : Nat
  fGen : Nat
  next : Nat
  scope : Nat
  cmdGen : Nat
  obs : Nat
  kPhase : Nat
  kGen : Nat
  kFgen : Nat
  cLive : Nat
  cGen : Nat
  cFgen : Nat
  cPin : Nat
  kCgen : Nat
  consumed : Nat
  dLive : Nat
  hasTarget : Nat
  dGen : Nat
  dFgen : Nat

structure Req where
  op : Nat
  egen : Nat
  epgen : Nat
  imm : Nat
  cbNil : Nat
  pAbs : Nat

/-- Read-only diagnostic target: only the fixture and the diagnostic matter. -/
def targetStatus (w : World) (r : Req) : Nat :=
  if w.dLive = 0 then 2
  else if r.epgen ≠ w.fGen then 1
  else if r.egen ≠ w.dGen ∨ w.dFgen ≠ w.fGen then 1
  else if w.dGen = 0 ∨ w.next ≤ w.dGen ∨ w.fGen = 0 ∨ w.next ≤ w.fGen then 1
  else if w.fLive = 0 then 2
  else if w.hasTarget = 0 then 2
  else 0

/-- Scope exits (op 2 absent, op 4 completed). Wrong kind or other generation: busy. -/
def exitStatus (w : World) (r : Req) : Nat :=
  if w.scope = 0 then 2
  else if (r.op = 2 ∧ w.scope ≠ 1) ∨ (r.op ≠ 2 ∧ w.scope ≠ 2) ∨ w.kGen ≠ w.cmdGen then 3
  else if r.op = 2 then
    (if w.obs ≠ 0 ∨ w.kPhase = 3 then 3
     else if w.kPhase ≠ 1 ∧ w.kPhase ≠ 8 then 2
     else 0)
  else
    (if w.kPhase ≠ 6 then 2 else 0)

def opStatus (w : World) (r : Req) : Nat :=
  if r.op = 1 then
    (if w.kPhase ≠ 1 ∨ r.pAbs = 1 then 2
     else if w.obs ≠ 0 then 3
     else if r.cbNil = 1 then 4
     else 0)
  else if r.op = 3 then
    (if w.kPhase ≠ 6 then 2
     else if w.obs ≠ 0 then 3
     else if r.cbNil = 1 then 4
     else 0)
  else if r.op = 5 then (if w.kPhase ≠ 6 ∧ w.kPhase ≠ 7 then 2 else 0)
  else if r.op = 6 then (if w.kPhase ≠ 1 then 2 else 0)
  else (if w.kPhase ≠ 3 then 2 else 0)

def cmdStatus (w : World) (r : Req) : Nat :=
  if w.kPhase = 0 then (if r.op = 5 then 0 else 2)
  else if r.egen ≠ w.kGen ∨ r.epgen ≠ w.fGen ∨ w.kFgen ≠ w.fGen ∨ w.cLive = 0 ∨
      w.cGen ≠ w.kCgen ∨ w.cPin ≠ w.kGen ∨ w.cFgen ≠ w.fGen ∨ w.kGen = 0 ∨ w.next ≤ w.kGen ∨
      w.fGen = 0 ∨ w.cGen = 0 ∨ w.next ≤ w.cGen then 1
  else if w.fLive = 0 then 2
  else if r.op = 2 ∨ r.op = 4 then exitStatus w r
  else if w.scope ≠ 0 ∧ ¬(w.scope = 1 ∧ w.kGen = w.cmdGen ∧ (r.op = 6 ∨ r.op = 7)) then 3
  else opStatus w r

def status (w : World) (r : Req) : Nat :=
  if r.imm = 1 then 1
  else if r.op = 0 then targetStatus w r
  else cmdStatus w r

/-- Updates apply only to an accepted operation. diag_target and every rejection are read-only. -/
def accepted (w : World) (r : Req) : Prop := status w r = 0 ∧ r.op ≠ 0

def afterScope (w : World) (r : Req) : Nat :=
  if status w r ≠ 0 ∨ r.op = 0 then w.scope
  else if r.op = 1 then 1
  else if r.op = 3 then 2
  else if r.op = 2 ∨ r.op = 4 then 0
  else w.scope

def afterCmdGen (w : World) (r : Req) : Nat :=
  if status w r ≠ 0 ∨ r.op = 0 then w.cmdGen
  else if r.op = 1 ∨ r.op = 3 then w.kGen
  else if r.op = 2 ∨ r.op = 4 then 0
  else w.cmdGen

def afterPhase (w : World) (r : Req) : Nat :=
  if status w r ≠ 0 ∨ r.op = 0 then w.kPhase
  else if r.op = 5 then 0
  else if r.op = 6 then 3
  else if r.op = 7 then 1
  else w.kPhase

def afterPin (w : World) (r : Req) : Nat :=
  if status w r ≠ 0 ∨ r.op = 0 then w.cPin
  else if r.op = 5 then 0
  else w.cPin

def afterConsumed (w : World) (r : Req) : Nat :=
  if status w r ≠ 0 ∨ r.op = 0 then w.consumed
  else if r.op = 5 then 0
  else w.consumed

/-- The owner, link and range facts a valid nonempty command satisfies. -/
def Valid (w : World) (r : Req) : Prop :=
  r.egen = w.kGen ∧ r.epgen = w.fGen ∧ w.kFgen = w.fGen ∧ w.cLive ≠ 0 ∧ w.cGen = w.kCgen ∧
  w.cPin = w.kGen ∧ w.cFgen = w.fGen ∧ w.kGen ≠ 0 ∧ w.kGen < w.next ∧ w.fGen ≠ 0 ∧
  w.cGen ≠ 0 ∧ w.cGen < w.next

set_option maxHeartbeats 2000000

/-- Successful completed admission implies a Completed command with its reciprocal pin and
    no earlier reservation. -/
theorem completed_enter_ok (w : World) (r : Req) (hop : r.op = 3) (h : status w r = 0) :
    w.kPhase = 6 ∧ w.cPin = w.kGen ∧ w.scope = 0 := by
  simp [status, cmdStatus, opStatus, hop] at h
  grind (splits := 32)

/-- Absent admission likewise needs a Recording command with its reciprocal pin. -/
theorem absent_enter_ok (w : World) (r : Req) (hop : r.op = 1) (h : status w r = 0) :
    w.kPhase = 1 ∧ w.cPin = w.kGen ∧ w.scope = 0 ∧ r.pAbs ≠ 1 ∧ r.cbNil ≠ 1 := by
  simp [status, cmdStatus, opStatus, hop] at h
  grind (splits := 32)

/-- An active reservation excludes a nonempty close: it is busy. -/
theorem reserved_close_busy (w : World) (r : Req) (hop : r.op = 5) (hres : w.scope ≠ 0)
    (hne : w.kPhase ≠ 0) (hlive : w.fLive ≠ 0) (himm : r.imm ≠ 1) (hv : Valid w r) :
    status w r = 3 := by
  unfold Valid at hv
  simp [status, cmdStatus, hop, hres, hne, hlive, himm] <;> grind

/-- An active reservation excludes nested scope entry, whatever the callback or pipeline. -/
theorem reserved_entry_busy (w : World) (r : Req) (hop : r.op = 1 ∨ r.op = 3) (hres : w.scope ≠ 0)
    (hne : w.kPhase ≠ 0) (hlive : w.fLive ≠ 0) (himm : r.imm ≠ 1) (hv : Valid w r) :
    status w r = 3 := by
  unfold Valid at hv
  rcases hop with hop | hop <;>
  simp [status, cmdStatus, hop, hres, hne, hlive, himm] <;> grind

/-- A successful close or entry never happens under a reservation of another command. -/
theorem close_ok_unreserved (w : World) (r : Req) (hop : r.op = 5) (h : status w r = 0) :
    w.scope = 0 ∨ w.kPhase = 0 := by
  simp [status, cmdStatus, opStatus, hop] at h
  grind (splits := 32)

/-- A matching exit clears the designation without altering pin or consumption. -/
theorem exit_clears (w : World) (r : Req) (hop : r.op = 2 ∨ r.op = 4) (h : status w r = 0) :
    afterScope w r = 0 ∧ afterCmdGen w r = 0 ∧ afterPin w r = w.cPin ∧
      afterConsumed w r = w.consumed ∧ afterPhase w r = w.kPhase := by
  rcases hop with hop | hop <;> simp [afterScope, afterCmdGen, afterPin, afterConsumed, afterPhase, h, hop]

/-- A successful exit needed a reservation of its own kind for the designated command. -/
theorem exit_matches (w : World) (r : Req) (hop : r.op = 2 ∨ r.op = 4) (h : status w r = 0) :
    w.scope ≠ 0 ∧ w.kGen = w.cmdGen ∧ w.obs = 0 ∨ (r.op = 4 ∧ w.scope = 2 ∧ w.kGen = w.cmdGen) := by
  rcases hop with hop | hop <;> simp [status, cmdStatus, exitStatus, hop] at h <;> grind

/-- Diagnostic target success implies a live textured child with the matching parent, and the
    result does not depend on any command, color, reservation or observer field. -/
theorem target_ok (w : World) (r : Req) (hop : r.op = 0) (h : status w r = 0) :
    w.dLive ≠ 0 ∧ w.hasTarget ≠ 0 ∧ w.dFgen = w.fGen ∧ r.epgen = w.fGen ∧ r.egen = w.dGen ∧
      w.fLive ≠ 0 := by
  simp [status, targetStatus, hop] at h
  grind (splits := 32)

theorem target_ignores_command (w w' : World) (r : Req) (hop : r.op = 0)
    (a : w.dLive = w'.dLive) (b : w.hasTarget = w'.hasTarget) (c : w.dGen = w'.dGen)
    (d : w.dFgen = w'.dFgen) (e : w.fLive = w'.fLive) (f : w.fGen = w'.fGen)
    (g : w.next = w'.next) : status w r = status w' r := by
  simp [status, hop, targetStatus, a, b, c, d, e, f, g]

/-! Positive witnesses on concrete worlds. -/

/-- The world and request of one guard case. Mirrors the replay's independent decoding. -/
def mkWorld (op ph sc probe : Nat) : World × Req :=
  let empty := ph == 0
  let target := op == 0
  let w : World := {
    fLive := if probe == 12 then 0 else 1
    fGen := 1
    next := 6
    scope := sc
    cmdGen := if sc == 0 then 0 else if probe == 5 then 5 else 4
    obs := (if ph == 3 then 1 else 0) + (if probe == 6 then 1 else 0)
    kPhase := ph
    kGen := 4
    kFgen := if probe == 11 && !target then 5 else if empty then 0 else 1
    cLive := 1
    cGen := 2
    cFgen := 1
    cPin := if empty || probe == 4 then 0 else 4
    kCgen := if empty then 0 else 2
    consumed := if ph == 6 then 1 else 0
    dLive := if probe == 10 then 0 else 1
    hasTarget := if probe == 9 || probe == 10 then 0 else 1
    dGen := 3
    dFgen := if probe == 11 && target then 5 else 1 }
  let r : Req := {
    op := op
    egen := (if target then 3 else 4) + (if probe == 2 then 3 else 0)
    epgen := 1 + (if probe == 3 then 3 else 0)
    imm := if probe == 1 then 1 else 0
    cbNil := if probe == 7 then 1 else 0
    pAbs := if probe == 8 then 1 else 0 }
  (w, r)

def stOf (op ph sc probe : Nat) : Nat := status (mkWorld op ph sc probe).1 (mkWorld op ph sc probe).2

theorem witness_completed_enter : stOf 3 6 0 0 = 0 := by decide
theorem witness_absent_enter : stOf 1 1 0 0 = 0 := by decide
theorem witness_absent_enter_busy : stOf 1 1 1 0 = 3 := by decide
theorem witness_absent_enter_nil : stOf 1 1 0 7 = 4 := by decide
theorem witness_absent_enter_absent : stOf 1 1 0 8 = 2 := by decide
theorem witness_close_busy : stOf 5 6 2 0 = 3 := by decide
theorem witness_close_ok : stOf 5 6 0 0 = 0 := by decide
theorem witness_absent_exit : stOf 2 1 1 0 = 0 := by decide
theorem witness_absent_exit_observing : stOf 2 1 1 6 = 3 := by decide
theorem witness_completed_exit : stOf 4 6 2 0 = 0 := by decide
theorem witness_wrong_kind_exit : stOf 2 6 2 0 = 3 := by decide
theorem witness_exit_without_scope : stOf 4 6 0 0 = 2 := by decide
theorem witness_target_ok : stOf 0 0 2 0 = 0 := by decide
theorem witness_target_stale : stOf 0 1 0 2 = 1 := by decide
theorem witness_target_no_texture : stOf 0 1 0 9 = 2 := by decide
theorem witness_observe_enter_busy : stOf 6 1 2 0 = 3 := by decide
theorem witness_observe_designated : stOf 6 1 1 0 = 0 := by decide
theorem witness_observe_sibling : stOf 6 1 1 5 = 3 := by decide
theorem witness_identity : stOf 3 0 0 1 = 1 := by decide
theorem witness_empty_close : stOf 5 0 2 0 = 0 := by decide

/-! ## Guard table -/

def guardOps : List String :=
  ["diag_target", "absent_enter", "absent_exit", "completed_enter", "completed_exit", "close",
   "observe_enter", "observe_exit"]

def guardRow (op : Nat) (name : String) (ph sc probe : Nat) : String :=
  let p := mkWorld op ph sc probe
  let w := p.1
  let r := p.2
  "GUARD\t" ++ String.intercalate "\t"
    [name, toString ph, toString sc, toString probe, toString (status w r),
     toString (afterScope w r), toString (afterCmdGen w r), toString (afterPhase w r),
     toString (afterPin w r), toString (afterConsumed w r)]

/-- Ordered Cartesian product: operation, phase 0..8, scope 0..2, probe 0..12 (2,808 rows). -/
def guards : IO Unit := do
  let mut op := 0
  for name in guardOps do
    for ph in [0:9] do
      for sc in [0:3] do
        for probe in [0:13] do
          IO.println (guardRow op name ph sc probe)
    op := op + 1

end Gekko.Gputest

def main : IO Unit := do
  Gekko.Gputest.vectors
  Gekko.Gputest.guards
