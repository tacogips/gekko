/-
  Executable decisions and proofs behind the CoreVideo pixel buffer importer
  (pixel_buffer/decisions/decisions.odin). The same definitions that carry the theorems print
  the vector rows: `lean --run pixel_buffer/Decisions.lean KEYS`. `pixel_buffer/check.py`
  generates KEYS independently in Python, feeds the identical keys to this file and to the
  production Odin decisions (`pixel_buffer/vectors`), and compares the ordered rows. Layout rows
  are also checked against an arbitrary-precision Python oracle.

  Layout evaluation order (unsigned, `maxI = 2^63 - 1`, `row = 4 * w`):

      policy > 1                                  -- Input (4)
      fourcc /= BGRA or planar or planes /= 0     -- Format (5)
      w or h outside 1..16384                     -- Dimensions (6)
      any extended pixels                         -- Layout (7)
      pitch < row                                 -- Layout (7)
      pitch > maxI or (h-1) > (maxI-row)/pitch    -- Overflow (8)
      size < span = (h-1)*pitch + row             -- Layout (7)
      surface present                             -- Direct
      Direct_Only without surface                 -- Not_Shareable (9)
      pitch > 65536 or pitch % 4 /= 0             -- Layout (7)
      otherwise                                   -- Copy

  The lifecycle model has two slots; the Odin reducer scans up to sixteen and its unit tests
  cover the wider scan. Status codes: 0 Ok 1 Owner 2 Closed 3 Busy 4 Input 5 Format
  6 Dimensions 7 Layout 8 Overflow 9 Not_Shareable 10 Full 11 Exhausted 12 Allocation
  13 Mapping 14 Device 15 Access 16 Stale 17 Duplicate 18 Phase 19 Target 20 Encoding
  21 Pending 22 GPU_Error. Phases: 0 Vacant 1 Ready 2 Bound 3 In_Flight. Paths: 0 None
  1 Direct 2 Copy. Command observations: 0 Not_Enqueued 1 Submitted 2 Completed 3 Error
  4 Unknown.

  Proved here: layout acceptance implies every guard and every intermediate is representable,
  each row ends inside the span and the declared size, path exclusivity, failure zeros, guard
  precedence witnesses; ticket gating, epoch freshness and exhaustion, generation increase,
  and the acquire/release ledger of every step lifted to all traces from the closed pool.

  Not proved (direct test obligations): that the adapter supplies truthful observations, the
  Odin compiler, CoreVideo and Metal semantics. This is differential correspondence with the
  production reducer, not machine verification of Odin.
-/
set_option linter.all false
set_option maxHeartbeats 1000000

namespace Gekko.PixelBuffer

def maxI : Nat := 9223372036854775807
def maxU : Nat := 18446744073709551615
def fourccBgra : Nat := 1111970369

/-! ## Layout -/

structure LIn where
  fourcc : Nat
  planar : Nat
  planes : Nat
  w : Nat
  h : Nat
  ext : Nat
  pitch : Nat
  size : Nat
  surface : Nat
  policy : Nat

structure LOut where
  st : Nat
  path : Nat
  row : Nat
  packed : Nat
  span : Nat

def layoutStatus (v : LIn) : Nat :=
  if 1 < v.policy then 4
  else if v.fourcc ≠ fourccBgra ∨ v.planar ≠ 0 ∨ v.planes ≠ 0 then 5
  else if v.w < 1 ∨ 16384 < v.w ∨ v.h < 1 ∨ 16384 < v.h then 6
  else if v.ext ≠ 0 then 7
  else if v.pitch < 4 * v.w then 7
  else if maxI < v.pitch ∨ (maxI - 4 * v.w) / v.pitch < v.h - 1 then 8
  else if v.size < (v.h - 1) * v.pitch + 4 * v.w then 7
  else if v.surface ≠ 0 then 0
  else if v.policy = 0 then 9
  else if 65536 < v.pitch ∨ v.pitch % 4 ≠ 0 then 7
  else 0

def layoutPath (v : LIn) : Nat :=
  if layoutStatus v = 0 then (if v.surface ≠ 0 then 1 else 2) else 0

def layout (v : LIn) : LOut :=
  if layoutStatus v = 0 then
    ⟨0, layoutPath v, 4 * v.w, 4 * v.w * v.h, (v.h - 1) * v.pitch + 4 * v.w⟩
  else ⟨layoutStatus v, 0, 0, 0, 0⟩

theorem layout_st (v : LIn) : (layout v).st = layoutStatus v := by
  unfold layout
  split <;> simp_all

/-- The checked division guard is equivalent to the mathematical bound. -/
theorem div_guard (a b c : Nat) (hb : 0 < b) (h : ¬ (a / b < c)) : c * b ≤ a := by
  have h1 : c ≤ a / b := by omega
  exact (Nat.le_div_iff_mul_le hb).mp h1

theorem div_guard_rev (a b c : Nat) (hb : 0 < b) (h : c * b ≤ a) : ¬ (a / b < c) := by
  have h1 : c ≤ a / b := (Nat.le_div_iff_mul_le hb).mpr h
  omega

/-- Success implies every guard held and every intermediate is representable. -/
theorem layout_ok_imp (v : LIn) (h0 : layoutStatus v = 0) :
    v.policy ≤ 1 ∧ v.fourcc = fourccBgra ∧ v.planar = 0 ∧ v.planes = 0 ∧
    1 ≤ v.w ∧ v.w ≤ 16384 ∧ 1 ≤ v.h ∧ v.h ≤ 16384 ∧ v.ext = 0 ∧
    4 * v.w ≤ v.pitch ∧ v.pitch ≤ maxI ∧
    (v.h - 1) * v.pitch + 4 * v.w ≤ maxI ∧
    (v.h - 1) * v.pitch + 4 * v.w ≤ v.size ∧
    (v.surface = 0 → v.policy = 1 ∧ v.pitch ≤ 65536 ∧ v.pitch % 4 = 0) := by
  unfold layoutStatus at h0
  repeat' split at h0
  all_goals first
    | (simp at h0; done)
    | (have hp : 0 < v.pitch := by omega
       have hq := div_guard (maxI - 4 * v.w) v.pitch (v.h - 1) hp (by omega)
       refine ⟨by omega, by omega, by omega, by omega, by omega, by omega, by omega, by omega,
         by omega, by omega, by omega, by omega, by omega, by omega⟩)

/-- Every accepted row ends inside the span, hence inside the declared data size. -/
theorem layout_row_end (v : LIn) (y : Nat) (h0 : layoutStatus v = 0) (hy : y < v.h) :
    y * v.pitch + 4 * v.w ≤ (layout v).span ∧ (layout v).span ≤ v.size := by
  have hi := layout_ok_imp v h0
  have hm : y * v.pitch ≤ (v.h - 1) * v.pitch :=
    Nat.mul_le_mul (by omega) (Nat.le_refl v.pitch)
  have hs : (layout v).span = (v.h - 1) * v.pitch + 4 * v.w := by
    simp [layout, h0]
  rw [hs]
  omega

/-- Packed size is the row length times the height. -/
theorem layout_packed (v : LIn) (h0 : layoutStatus v = 0) :
    (layout v).packed = (layout v).row * v.h ∧ (layout v).row = 4 * v.w := by
  simp [layout, h0]

/-- Selected path is exclusive and follows the surface and policy. -/
theorem layout_path (v : LIn) (h0 : layoutStatus v = 0) :
    (layoutPath v = 1 ↔ v.surface ≠ 0) ∧
    (layoutPath v = 2 ↔ v.surface = 0 ∧ v.policy = 1) := by
  have hi := layout_ok_imp v h0
  unfold layoutPath
  rw [if_pos h0]
  by_cases hs : v.surface = 0
  · have h14 := hi.2.2.2.2.2.2.2.2.2.2.2.2.2 hs
    simp [hs]
    omega
  · simp [hs]

theorem layout_policy_first (v : LIn) (h : 1 < v.policy) : layoutStatus v = 4 := by
  unfold layoutStatus
  rw [if_pos h]

theorem layout_format_precedes_dimensions (v : LIn) (h1 : v.policy ≤ 1)
    (h2 : v.fourcc ≠ fourccBgra ∨ v.planar ≠ 0 ∨ v.planes ≠ 0) : layoutStatus v = 5 := by
  unfold layoutStatus
  have h3 : ¬ (1 < v.policy) := by omega
  rw [if_neg h3, if_pos h2]

theorem layout_failure_zero (v : LIn) (h : layoutStatus v ≠ 0) :
    (layout v).path = 0 ∧ (layout v).row = 0 ∧ (layout v).packed = 0 ∧ (layout v).span = 0 := by
  unfold layout
  rw [if_neg h]
  exact ⟨rfl, rfl, rfl, rfl⟩

/-- The spec's boundary cases. w=3, h=2, pitch=16 has span 28: 28 passes, 27 is a Layout failure. -/
theorem witness_exact_span :
    (layout ⟨1111970369, 0, 0, 3, 2, 0, 16, 28, 1, 0⟩).st = 0 := by decide

theorem witness_short_span :
    (layout ⟨1111970369, 0, 0, 3, 2, 0, 16, 27, 1, 0⟩).st = 7 := by decide

theorem witness_overflow :
    (layout ⟨1111970369, 0, 0, 3, 16384, 0, 9223372036854775807, 0, 1, 0⟩).st = 8 := by decide

theorem witness_pitch_below_row :
    (layout ⟨1111970369, 0, 0, 3, 2, 0, 11, 1000, 1, 0⟩).st = 7 := by decide

theorem witness_not_shareable :
    (layout ⟨1111970369, 0, 0, 3, 2, 0, 16, 28, 0, 0⟩).st = 9 := by decide

theorem witness_copy :
    (layout ⟨1111970369, 0, 0, 3, 2, 0, 16, 28, 0, 1⟩).path = 2 := by decide

theorem witness_copy_pitch_limit :
    (layout ⟨1111970369, 0, 0, 3, 1, 0, 65537, 65540, 0, 1⟩).st = 7 := by decide

theorem witness_planar :
    (layout ⟨875704438, 1, 2, 4, 4, 0, 16, 1000, 1, 0⟩).st = 5 := by decide

/-! ## Lifecycle -/

structure Slot where
  ph : Nat
  gen : Nat
  path : Nat
  deriving DecidableEq, Repr

def vac : Slot := ⟨0, 0, 0⟩

def vacOf (sl : Slot) : Slot := ⟨0, sl.gen, 0⟩

structure St where
  last : Nat
  owner : Nat
  cap : Nat
  s0 : Slot
  s1 : Slot
  deriving DecidableEq, Repr

structure Fx where
  epoch : Nat := 0
  poolA : Nat := 0
  poolR : Nat := 0
  inA : Nat := 0
  inR : Nat := 0
  imA : Nat := 0
  imR : Nat := 0
  cmA : Nat := 0
  cmR : Nat := 0
  sub : Nat := 0
  flush : Nat := 0
  deriving DecidableEq, Repr

def addFx (a b : Fx) : Fx :=
  ⟨a.epoch + b.epoch, a.poolA + b.poolA, a.poolR + b.poolR, a.inA + b.inA, a.inR + b.inR,
   a.imA + b.imA, a.imR + b.imR, a.cmA + b.cmA, a.cmR + b.cmR, a.sub + b.sub, a.flush + b.flush⟩

structure Req where
  op : Nat
  ident : Nat
  reent : Nat
  capArg : Nat
  ready : Nat
  failAt : Nat
  srcNil : Nat
  layStatus : Nat
  layPath : Nat
  afail : Nat
  part : Nat
  dfail : Nat
  cmd : Nat
  tOwner : Nat
  tGen : Nat
  tSlot : Nat

structure Res where
  st : Nat
  idx : Nat := 0
  tOwner : Nat := 0
  tGen : Nat := 0
  tSlot : Nat := 0
  path : Nat := 0
  fx : Fx := {}
  next : St

def getSlot (s : St) (i : Nat) : Slot := if i = 0 then s.s0 else s.s1

def putSlot (s : St) (i : Nat) (v : Slot) : St :=
  if i = 0 then { s with s0 := v } else { s with s1 := v }

def rej (s : St) (c : Nat) : Res := { st := c, next := s }

def failStatus (a : Nat) : Nat :=
  if a = 3 then 13 else if a = 6 ∨ a = 7 then 12 else if 4 ≤ a then 20 else 12

/-- Obligations acquired before init code `a` failed (6 and 7 are the cache and pipeline
descriptor allocation failures). -/
def failPrefix (a : Nat) : Nat := if a = 6 then 2 else if a = 7 then 3 else a - 1

def afStatus (a : Nat) : Nat :=
  if a = 1 then 12 else if a = 2 then 13 else if a = 3 then 14 else if a = 4 then 7 else 15

def dfStatus (d : Nat) : Nat :=
  if d = 1 then 4 else if d = 2 then 14 else if d = 3 then 19 else if d = 4 then 20 else 18

def doInit (s : St) (r : Req) : Res :=
  if s.owner ≠ 0 then rej s 3
  else if r.capArg < 1 ∨ 16 < r.capArg ∨ r.ready = 0 then rej s 4
  else if s.last = maxU then rej s 11
  else if r.failAt ≠ 0 then
    { st := failStatus r.failAt,
      fx := { epoch := 1, poolA := failPrefix r.failAt, poolR := failPrefix r.failAt },
      next := { s with last := s.last + 1 } }
  else
    { st := 0, fx := { epoch := 1, poolA := 5 },
      next := ⟨s.last + 1, s.last + 1, r.capArg, vac, vac⟩ }

def doDestroy (s : St) : Res :=
  if s.owner = 0 then rej s 0
  else if s.s0.ph ≠ 0 ∨ s.s1.ph ≠ 0 then rej s 3
  else { st := 0, fx := { poolR := 5 }, next := ⟨s.last, 0, 0, vac, vac⟩ }

/-- Lowest vacant, unsaturated slot below the capacity, or 2 when there is none. -/
def pick (s : St) : Nat :=
  if 0 < s.cap ∧ s.s0.ph = 0 ∧ s.s0.gen < maxU then 0
  else if 1 < s.cap ∧ s.s1.ph = 0 ∧ s.s1.gen < maxU then 1
  else 2

def anyVacant (s : St) : Bool :=
  decide ((0 < s.cap ∧ s.s0.ph = 0) ∨ (1 < s.cap ∧ s.s1.ph = 0))

def doAcquire (s : St) (r : Req) : Res :=
  if r.srcNil ≠ 0 then rej s 4
  else if r.layStatus ≠ 0 then rej s r.layStatus
  else if pick s = 2 then rej s (if anyVacant s then 11 else 10)
  else if r.afail ≠ 0 then
    { st := afStatus r.afail, next := s,
      fx := { inA := 1, inR := 1,
              imA := (if r.part ≠ 0 then 1 else 0), imR := (if r.part ≠ 0 then 1 else 0),
              flush := (if r.layPath = 1 then 1 else 0) } }
  else
    { st := 0, idx := pick s, tOwner := s.owner, tGen := (getSlot s (pick s)).gen + 1,
      tSlot := pick s, path := r.layPath, fx := { inA := 1, imA := 1 },
      next := putSlot s (pick s) ⟨1, (getSlot s (pick s)).gen + 1, r.layPath⟩ }

def gate (s : St) (r : Req) : Nat :=
  if r.tOwner ≠ s.owner then 1
  else if s.cap ≤ r.tSlot ∨ r.tGen = 0 ∨ r.tGen ≠ (getSlot s r.tSlot).gen then 16
  else if (getSlot s r.tSlot).ph = 0 then 17
  else 0

def relFx (sl : Slot) (cm sub : Nat) : Fx :=
  { inR := 1, imR := 1, cmR := cm, sub := sub, flush := (if sl.path = 1 then 1 else 0) }

def doDraw (s : St) (r : Req) : Res :=
  if gate s r ≠ 0 then rej s (gate s r)
  else if (getSlot s r.tSlot).ph ≠ 1 then rej s 18
  else if r.dfail ≠ 0 then rej s (dfStatus r.dfail)
  else
    { st := 0, path := (getSlot s r.tSlot).path, fx := { cmA := 1 },
      next := putSlot s r.tSlot ⟨2, (getSlot s r.tSlot).gen, (getSlot s r.tSlot).path⟩ }

def doCancel (s : St) (r : Req) : Res :=
  if gate s r ≠ 0 then rej s (gate s r)
  else if (getSlot s r.tSlot).ph = 1 then
    { st := 0, fx := relFx (getSlot s r.tSlot) 0 0,
      next := putSlot s r.tSlot (vacOf (getSlot s r.tSlot)) }
  else if (getSlot s r.tSlot).ph = 2 ∧ r.cmd = 0 then
    { st := 0, fx := relFx (getSlot s r.tSlot) 1 0,
      next := putSlot s r.tSlot (vacOf (getSlot s r.tSlot)) }
  else rej s 18

def doPoll (s : St) (r : Req) : Res :=
  if gate s r ≠ 0 then rej s (gate s r)
  else if (getSlot s r.tSlot).ph = 1 then rej s 18
  else if r.cmd = 1 then
    if (getSlot s r.tSlot).ph = 2 then
      { st := 21, fx := { sub := 1 },
        next := putSlot s r.tSlot ⟨3, (getSlot s r.tSlot).gen, (getSlot s r.tSlot).path⟩ }
    else rej s 21
  else if r.cmd = 2 ∨ r.cmd = 3 then
    { st := (if r.cmd = 2 then 0 else 22),
      fx := relFx (getSlot s r.tSlot) 1 (if (getSlot s r.tSlot).ph = 2 then 1 else 0),
      next := putSlot s r.tSlot (vacOf (getSlot s r.tSlot)) }
  else rej s 21

def apply (s : St) (r : Req) : Res :=
  if r.ident ≠ 0 then rej s 1
  else if r.reent ≠ 0 then rej s 3
  else if r.op = 0 then doInit s r
  else if r.op = 1 then doDestroy s
  else if s.owner = 0 then rej s 2
  else if r.op = 2 then doAcquire s r
  else if r.op = 3 then doDraw s r
  else if r.op = 4 then doCancel s r
  else doPoll s r

def closed0 : St := ⟨0, 0, 0, vac, vac⟩

/-! ### Gate and single-step properties -/

theorem gate_foreign (s : St) (r : Req) (h : r.tOwner ≠ s.owner) : gate s r = 1 := by
  unfold gate
  rw [if_pos h]

theorem gate_stale (s : St) (r : Req) (h5 : r.tOwner = s.owner)
    (h6 : s.cap ≤ r.tSlot ∨ r.tGen = 0 ∨ r.tGen ≠ (getSlot s r.tSlot).gen) : gate s r = 16 := by
  unfold gate
  have c1 : ¬ (r.tOwner ≠ s.owner) := fun h => h h5
  rw [if_neg c1, if_pos h6]

theorem gate_ok (s : St) (r : Req) (h : gate s r = 0) : (getSlot s r.tSlot).ph ≠ 0 := by
  unfold gate at h
  repeat' split at h
  all_goals omega

theorem closed_rejects (s : St) (r : Req) (h1 : r.ident = 0) (h2 : r.reent = 0) (h3 : 2 ≤ r.op)
    (h4 : s.owner = 0) : (apply s r).st = 2 ∧ (apply s r).next = s ∧ (apply s r).fx = {} := by
  have a : r.op ≠ 0 := by omega
  have b : r.op ≠ 1 := by omega
  simp [apply, rej, h1, h2, h4, a, b]

theorem identity_first (s : St) (r : Req) (h : r.ident ≠ 0) :
    (apply s r).st = 1 ∧ (apply s r).next = s ∧ (apply s r).fx = {} := by
  simp [apply, rej, h]

theorem reentry_second (s : St) (r : Req) (h0 : r.ident = 0) (h : r.reent ≠ 0) :
    (apply s r).st = 3 ∧ (apply s r).next = s ∧ (apply s r).fx = {} := by
  simp [apply, rej, h0, h]

/-- A ticket from another owner is rejected with no effect, for every ticket operation. -/
theorem foreign_owner_rejected_draw (s : St) (r : Req) (h5 : r.tOwner ≠ s.owner) :
    (doDraw s r).st = 1 ∧ (doDraw s r).next = s ∧ (doDraw s r).fx = {} := by
  simp [doDraw, rej, gate_foreign s r h5]

theorem foreign_owner_rejected_cancel (s : St) (r : Req) (h5 : r.tOwner ≠ s.owner) :
    (doCancel s r).st = 1 ∧ (doCancel s r).next = s ∧ (doCancel s r).fx = {} := by
  simp [doCancel, rej, gate_foreign s r h5]

theorem foreign_owner_rejected_poll (s : St) (r : Req) (h5 : r.tOwner ≠ s.owner) :
    (doPoll s r).st = 1 ∧ (doPoll s r).next = s ∧ (doPoll s r).fx = {} := by
  simp [doPoll, rej, gate_foreign s r h5]

/-- A same-owner ticket whose generation differs from the slot's, including zero, is Stale. -/
theorem stale_rejected_draw (s : St) (r : Req) (h5 : r.tOwner = s.owner)
    (h6 : s.cap ≤ r.tSlot ∨ r.tGen = 0 ∨ r.tGen ≠ (getSlot s r.tSlot).gen) :
    (doDraw s r).st = 16 ∧ (doDraw s r).next = s ∧ (doDraw s r).fx = {} := by
  simp [doDraw, rej, gate_stale s r h5 h6]

theorem stale_rejected_cancel (s : St) (r : Req) (h5 : r.tOwner = s.owner)
    (h6 : s.cap ≤ r.tSlot ∨ r.tGen = 0 ∨ r.tGen ≠ (getSlot s r.tSlot).gen) :
    (doCancel s r).st = 16 ∧ (doCancel s r).next = s ∧ (doCancel s r).fx = {} := by
  simp [doCancel, rej, gate_stale s r h5 h6]

theorem stale_rejected_poll (s : St) (r : Req) (h5 : r.tOwner = s.owner)
    (h6 : s.cap ≤ r.tSlot ∨ r.tGen = 0 ∨ r.tGen ≠ (getSlot s r.tSlot).gen) :
    (doPoll s r).st = 16 ∧ (doPoll s r).next = s ∧ (doPoll s r).fx = {} := by
  simp [doPoll, rej, gate_stale s r h5 h6]

/-- Init success reserves exactly the next epoch and the new owner is that fresh epoch. -/
theorem init_fresh (s : St) (r : Req) (hb : s.last ≤ maxU) (h : (doInit s r).st = 0) :
    (doInit s r).next.last = s.last + 1 ∧ (doInit s r).next.owner = s.last + 1 ∧
    s.last < maxU ∧ s.owner = 0 := by
  unfold doInit at h ⊢
  by_cases c1 : s.owner ≠ 0
  · exfalso
    rw [if_pos c1] at h
    have h' : (3 : Nat) = 0 := h
    omega
  · by_cases c2 : r.capArg < 1 ∨ 16 < r.capArg ∨ r.ready = 0
    · exfalso
      rw [if_neg c1, if_pos c2] at h
      have h' : (4 : Nat) = 0 := h
      omega
    · by_cases c3 : s.last = maxU
      · exfalso
        rw [if_neg c1, if_neg c2, if_pos c3] at h
        have h' : (11 : Nat) = 0 := h
        omega
      · by_cases c4 : r.failAt ≠ 0
        · exfalso
          rw [if_neg c1, if_neg c2, if_neg c3, if_pos c4] at h
          have h' : failStatus r.failAt = 0 := h
          unfold failStatus at h'
          repeat' split at h'
          all_goals omega
        · rw [if_neg c1, if_neg c2, if_neg c3, if_neg c4]
          refine ⟨rfl, rfl, ?_, ?_⟩
          · omega
          · omega

/-- Exhaustion never wraps: at the maximum epoch Init is rejected and nothing changes. -/
theorem init_exhausted (s : St) (r : Req) (h4 : s.owner = 0) (h5 : 1 ≤ r.capArg)
    (h6 : r.capArg ≤ 16) (h7 : r.ready ≠ 0) (h8 : s.last = maxU) :
    (doInit s r).st = 11 ∧ (doInit s r).next = s ∧ (doInit s r).fx = {} := by
  have a : ¬ (r.capArg < 1 ∨ 16 < r.capArg ∨ r.ready = 0) := by omega
  have c1 : ¬ (s.owner ≠ 0) := fun h => h h4
  unfold doInit
  rw [if_neg c1, if_neg a, if_pos h8]
  exact ⟨rfl, rfl, rfl⟩

/-- Destroy preserves the process-wide epoch in every case. -/
theorem destroy_preserves_last (s : St) : (doDestroy s).next.last = s.last := by
  unfold doDestroy
  split
  · rfl
  · split <;> rfl

/-- Destroy never discards a live slot. -/
theorem destroy_busy_preserves (s : St) (h3 : s.owner ≠ 0) (h4 : s.s0.ph ≠ 0 ∨ s.s1.ph ≠ 0) :
    (doDestroy s).st = 3 ∧ (doDestroy s).next = s ∧ (doDestroy s).fx = {} := by
  simp [doDestroy, rej, h3, h4]

theorem pick_ok (s : St) (h : pick s ≠ 2) :
    (getSlot s (pick s)).ph = 0 ∧ (getSlot s (pick s)).gen < maxU ∧ pick s < s.cap := by
  by_cases c0 : 0 < s.cap ∧ s.s0.ph = 0 ∧ s.s0.gen < maxU
  · have e : pick s = 0 := by unfold pick; rw [if_pos c0]
    rw [e]
    simp [getSlot]
    omega
  · by_cases c1 : 1 < s.cap ∧ s.s1.ph = 0 ∧ s.s1.gen < maxU
    · have e : pick s = 1 := by unfold pick; rw [if_neg c0, if_pos c1]
      rw [e]
      simp [getSlot]
      omega
    · exfalso
      apply h
      unfold pick
      rw [if_neg c0, if_neg c1]

/-- A successful Acquire strictly increases the generation of a vacant, unsaturated slot. -/
theorem acquire_gen (s : St) (r : Req) (h : (doAcquire s r).st = 0) :
    (getSlot s (pick s)).ph = 0 ∧ (getSlot s (pick s)).gen < maxU ∧ pick s < s.cap ∧
      (doAcquire s r).tGen = (getSlot s (pick s)).gen + 1 ∧ (doAcquire s r).tSlot = pick s := by
  unfold doAcquire at h ⊢
  by_cases c1 : r.srcNil ≠ 0
  · exfalso
    rw [if_pos c1] at h
    have h' : (4 : Nat) = 0 := h
    omega
  · by_cases c2 : r.layStatus ≠ 0
    · exfalso
      rw [if_neg c1, if_pos c2] at h
      have h' : r.layStatus = 0 := h
      exact c2 h'
    · by_cases c3 : pick s = 2
      · exfalso
        rw [if_neg c1, if_neg c2, if_pos c3] at h
        simp only [rej] at h
        repeat' split at h
        all_goals omega
      · by_cases c4 : r.afail ≠ 0
        · exfalso
          rw [if_neg c1, if_neg c2, if_neg c3, if_pos c4] at h
          have h' : afStatus r.afail = 0 := h
          unfold afStatus at h'
          repeat' split at h'
          all_goals omega
        · have hp := pick_ok s c3
          rw [if_neg c1, if_neg c2, if_neg c3, if_neg c4]
          exact ⟨hp.1, hp.2.1, hp.2.2, rfl, rfl⟩

/-! ### Ledger -/

def cnt (sl : Slot) : Nat := if sl.ph = 0 then 0 else 1
def cmc (sl : Slot) : Nat := if 2 ≤ sl.ph then 1 else 0
def livePool (s : St) : Nat := if s.owner = 0 then 0 else 5
def liveIn (s : St) : Nat := cnt s.s0 + cnt s.s1
def liveCm (s : St) : Nat := cmc s.s0 + cmc s.s1

/-- Acquisitions minus releases equal the live obligations, and a closed pool owns no slot. -/
def Bal (s : St) (t : Fx) : Prop :=
  livePool s + t.poolR = t.poolA ∧ liveIn s + t.inR = t.inA ∧ liveIn s + t.imR = t.imA ∧
  liveCm s + t.cmR = t.cmA ∧ (s.owner = 0 → s.s0.ph = 0 ∧ s.s1.ph = 0)

theorem put_in (s : St) (i : Nat) (v : Slot) :
    liveIn (putSlot s i v) + cnt (getSlot s i) = liveIn s + cnt v := by
  by_cases h : i = 0 <;> simp [liveIn, putSlot, getSlot, h] <;> omega

theorem put_cm (s : St) (i : Nat) (v : Slot) :
    liveCm (putSlot s i v) + cmc (getSlot s i) = liveCm s + cmc v := by
  by_cases h : i = 0 <;> simp [liveCm, putSlot, getSlot, h] <;> omega

theorem put_owner (s : St) (i : Nat) (v : Slot) : (putSlot s i v).owner = s.owner := by
  by_cases h : i = 0 <;> simp [putSlot, h]

theorem put_pool (s : St) (i : Nat) (v : Slot) : livePool (putSlot s i v) = livePool s := by
  unfold livePool
  rw [put_owner]

theorem bal_rej (s : St) (t : Fx) (c : Nat) (hb : Bal s t) :
    Bal (rej s c).next (addFx t (rej s c).fx) := by
  obtain ⟨h1, h2, h3, h4, h5⟩ := hb
  exact ⟨by simp [rej, addFx]; omega, by simp [rej, addFx]; omega,
    by simp [rej, addFx]; omega, by simp [rej, addFx]; omega, h5⟩

theorem bal_same (s : St) (t fx : Fx) (hb : Bal s t) (hp : fx.poolA = fx.poolR)
    (hi : fx.inA = fx.inR) (hm : fx.imA = fx.imR) (hc : fx.cmA = fx.cmR) :
    Bal s (addFx t fx) := by
  obtain ⟨h1, h2, h3, h4, h5⟩ := hb
  exact ⟨by simp only [addFx]; omega, by simp only [addFx]; omega,
    by simp only [addFx]; omega, by simp only [addFx]; omega, h5⟩

theorem bal_last (s : St) (t : Fx) (L : Nat) (hb : Bal s t) : Bal { s with last := L } t := by
  obtain ⟨h1, h2, h3, h4, h5⟩ := hb
  exact ⟨h1, h2, h3, h4, h5⟩

/-- Replacing one slot: the per-slot deltas must match the effects. -/
theorem bal_put (s : St) (t : Fx) (i : Nat) (v : Slot) (fx : Fx) (hb : Bal s t) (ho : s.owner ≠ 0)
    (hp : fx.poolA = 0 ∧ fx.poolR = 0)
    (hi : cnt v + fx.inR = cnt (getSlot s i) + fx.inA)
    (hm : cnt v + fx.imR = cnt (getSlot s i) + fx.imA)
    (hc : cmc v + fx.cmR = cmc (getSlot s i) + fx.cmA) :
    Bal (putSlot s i v) (addFx t fx) := by
  obtain ⟨h1, h2, h3, h4, _h5⟩ := hb
  have e1 := put_in s i v
  have e2 := put_cm s i v
  have e3 := put_pool s i v
  obtain ⟨hp1, hp2⟩ := hp
  refine ⟨by simp only [addFx]; omega, by simp only [addFx]; omega,
    by simp only [addFx]; omega, by simp only [addFx]; omega, ?_⟩
  intro h0
  rw [put_owner] at h0
  exact absurd h0 ho

theorem bal_init (s : St) (r : Req) (t : Fx) (hb : Bal s t) :
    Bal (doInit s r).next (addFx t (doInit s r).fx) := by
  have hb' := hb
  obtain ⟨h1, h2, h3, h4, h5⟩ := hb
  unfold doInit
  by_cases c1 : s.owner ≠ 0
  · rw [if_pos c1]; exact bal_rej s t 3 hb'
  · rw [if_neg c1]
    by_cases c2 : r.capArg < 1 ∨ 16 < r.capArg ∨ r.ready = 0
    · rw [if_pos c2]; exact bal_rej s t 4 hb'
    · rw [if_neg c2]
      by_cases c3 : s.last = maxU
      · rw [if_pos c3]; exact bal_rej s t 11 hb'
      · rw [if_neg c3]
        by_cases c4 : r.failAt ≠ 0
        · rw [if_pos c4]
          exact bal_last s _ _ (bal_same s t _ hb' rfl rfl rfl rfl)
        · rw [if_neg c4]
          have e0 : s.owner = 0 := by omega
          have p0 := h5 e0
          have l0 : livePool s = 0 := by simp [livePool, e0]
          have l1 : liveIn s = 0 := by simp [liveIn, cnt, p0.1, p0.2]
          have l2 : liveCm s = 0 := by simp [liveCm, cmc, p0.1, p0.2]
          refine ⟨?_, ?_, ?_, ?_, ?_⟩
          · simp [livePool, addFx]; omega
          · simp [liveIn, cnt, vac, addFx]; omega
          · simp [liveIn, cnt, vac, addFx]; omega
          · simp [liveCm, cmc, vac, addFx]; omega
          · intro h0
            simp at h0

theorem bal_destroy (s : St) (t : Fx) (hb : Bal s t) :
    Bal (doDestroy s).next (addFx t (doDestroy s).fx) := by
  have hb' := hb
  obtain ⟨h1, h2, h3, h4, h5⟩ := hb
  unfold doDestroy
  by_cases c1 : s.owner = 0
  · rw [if_pos c1]; exact bal_rej s t 0 hb'
  · rw [if_neg c1]
    by_cases c2 : s.s0.ph ≠ 0 ∨ s.s1.ph ≠ 0
    · rw [if_pos c2]; exact bal_rej s t 3 hb'
    · rw [if_neg c2]
      have p0 : s.s0.ph = 0 := by omega
      have p1 : s.s1.ph = 0 := by omega
      have l0 : livePool s = 5 := by simp [livePool, c1]
      have l1 : liveIn s = 0 := by simp [liveIn, cnt, p0, p1]
      have l2 : liveCm s = 0 := by simp [liveCm, cmc, p0, p1]
      refine ⟨?_, ?_, ?_, ?_, ?_⟩
      · simp [livePool, addFx]; omega
      · simp [liveIn, cnt, vac, addFx]; omega
      · simp [liveIn, cnt, vac, addFx]; omega
      · simp [liveCm, cmc, vac, addFx]; omega
      · intro _
        simp [vac]

theorem bal_acquire (s : St) (r : Req) (t : Fx) (hb : Bal s t) (ho : s.owner ≠ 0) :
    Bal (doAcquire s r).next (addFx t (doAcquire s r).fx) := by
  unfold doAcquire
  by_cases c1 : r.srcNil ≠ 0
  · rw [if_pos c1]; exact bal_rej s t 4 hb
  · rw [if_neg c1]
    by_cases c2 : r.layStatus ≠ 0
    · rw [if_pos c2]; exact bal_rej s t _ hb
    · rw [if_neg c2]
      by_cases c3 : pick s = 2
      · rw [if_pos c3]; exact bal_rej s t _ hb
      · rw [if_neg c3]
        by_cases c4 : r.afail ≠ 0
        · rw [if_pos c4]
          exact bal_same s t _ hb rfl rfl rfl rfl
        · rw [if_neg c4]
          have hp := pick_ok s c3
          exact bal_put s t (pick s) _ _ hb ho ⟨rfl, rfl⟩
            (by simp [cnt, hp.1]) (by simp [cnt, hp.1]) (by simp [cmc, hp.1])

theorem bal_draw (s : St) (r : Req) (t : Fx) (hb : Bal s t) (ho : s.owner ≠ 0) :
    Bal (doDraw s r).next (addFx t (doDraw s r).fx) := by
  unfold doDraw
  by_cases c1 : gate s r ≠ 0
  · rw [if_pos c1]; exact bal_rej s t _ hb
  · rw [if_neg c1]
    by_cases c2 : (getSlot s r.tSlot).ph ≠ 1
    · rw [if_pos c2]; exact bal_rej s t 18 hb
    · rw [if_neg c2]
      by_cases c3 : r.dfail ≠ 0
      · rw [if_pos c3]; exact bal_rej s t _ hb
      · rw [if_neg c3]
        have hph : (getSlot s r.tSlot).ph = 1 := by omega
        exact bal_put s t r.tSlot _ _ hb ho ⟨rfl, rfl⟩
          (by simp [cnt, hph]) (by simp [cnt, hph]) (by simp [cmc, hph])

theorem bal_cancel (s : St) (r : Req) (t : Fx) (hb : Bal s t) (ho : s.owner ≠ 0) :
    Bal (doCancel s r).next (addFx t (doCancel s r).fx) := by
  unfold doCancel
  by_cases c1 : gate s r ≠ 0
  · rw [if_pos c1]; exact bal_rej s t _ hb
  · rw [if_neg c1]
    by_cases c2 : (getSlot s r.tSlot).ph = 1
    · rw [if_pos c2]
      exact bal_put s t r.tSlot _ _ hb ho ⟨rfl, rfl⟩
        (by simp [cnt, vacOf, c2, relFx]) (by simp [cnt, vacOf, c2, relFx])
        (by simp [cmc, vacOf, c2, relFx])
    · rw [if_neg c2]
      by_cases c3 : (getSlot s r.tSlot).ph = 2 ∧ r.cmd = 0
      · rw [if_pos c3]
        exact bal_put s t r.tSlot _ _ hb ho ⟨rfl, rfl⟩
          (by simp [cnt, vacOf, c3.1, relFx]) (by simp [cnt, vacOf, c3.1, relFx])
          (by simp [cmc, vacOf, c3.1, relFx])
      · rw [if_neg c3]; exact bal_rej s t 18 hb

theorem bal_poll (s : St) (r : Req) (t : Fx) (hb : Bal s t) (ho : s.owner ≠ 0) :
    Bal (doPoll s r).next (addFx t (doPoll s r).fx) := by
  unfold doPoll
  by_cases c1 : gate s r ≠ 0
  · rw [if_pos c1]; exact bal_rej s t _ hb
  · rw [if_neg c1]
    have hg : gate s r = 0 := by omega
    have hne := gate_ok s r hg
    by_cases c2 : (getSlot s r.tSlot).ph = 1
    · rw [if_pos c2]; exact bal_rej s t 18 hb
    · rw [if_neg c2]
      by_cases c3 : r.cmd = 1
      · rw [if_pos c3]
        by_cases c4 : (getSlot s r.tSlot).ph = 2
        · rw [if_pos c4]
          exact bal_put s t r.tSlot _ _ hb ho ⟨rfl, rfl⟩
            (by simp [cnt, c4]) (by simp [cnt, c4]) (by simp [cmc, c4])
        · rw [if_neg c4]; exact bal_rej s t 21 hb
      · rw [if_neg c3]
        by_cases c5 : r.cmd = 2 ∨ r.cmd = 3
        · rw [if_pos c5]
          have hge : 2 ≤ (getSlot s r.tSlot).ph := by omega
          exact bal_put s t r.tSlot _ _ hb ho ⟨rfl, rfl⟩
            (by simp [cnt, vacOf, relFx]; omega) (by simp [cnt, vacOf, relFx]; omega)
            (by simp [cmc, vacOf, relFx]; omega)
        · rw [if_neg c5]; exact bal_rej s t 21 hb

/-- Every step, accepted or rejected, preserves the acquire/release ledger. -/
theorem step_bal (s : St) (r : Req) (t : Fx) (hb : Bal s t) :
    Bal (apply s r).next (addFx t (apply s r).fx) := by
  unfold apply
  by_cases c1 : r.ident ≠ 0
  · rw [if_pos c1]; exact bal_rej s t 1 hb
  · rw [if_neg c1]
    by_cases c2 : r.reent ≠ 0
    · rw [if_pos c2]; exact bal_rej s t 3 hb
    · rw [if_neg c2]
      by_cases c3 : r.op = 0
      · rw [if_pos c3]; exact bal_init s r t hb
      · rw [if_neg c3]
        by_cases c4 : r.op = 1
        · rw [if_pos c4]; exact bal_destroy s t hb
        · rw [if_neg c4]
          by_cases c5 : s.owner = 0
          · rw [if_pos c5]; exact bal_rej s t 2 hb
          · rw [if_neg c5]
            by_cases c6 : r.op = 2
            · rw [if_pos c6]; exact bal_acquire s r t hb c5
            · rw [if_neg c6]
              by_cases c7 : r.op = 3
              · rw [if_pos c7]; exact bal_draw s r t hb c5
              · rw [if_neg c7]
                by_cases c8 : r.op = 4
                · rw [if_pos c8]; exact bal_cancel s r t hb c5
                · rw [if_neg c8]; exact bal_poll s r t hb c5

/-- States reachable from the closed pool with the cumulative effects of the steps taken. -/
inductive Reach : St → Fx → Prop
  | start : Reach closed0 {}
  | step {s : St} {t : Fx} (r : Req) : Reach s t → Reach (apply s r).next (addFx t (apply s r).fx)

/-- Over every trace from empty, acquisitions minus releases equal live obligations. -/
theorem reach_bal {s : St} {t : Fx} (h : Reach s t) : Bal s t := by
  induction h with
  | start => simp [Bal, closed0, livePool, liveIn, liveCm, cnt, cmc, vac]
  | step r _ ih => exact step_bal _ r _ ih

/-- A trace that ends closed has released everything it acquired. -/
theorem reach_closed_released {s : St} {t : Fx} (h : Reach s t) (hc : s.owner = 0) :
    t.poolA = t.poolR ∧ t.inA = t.inR ∧ t.imA = t.imR ∧ t.cmA = t.cmR := by
  obtain ⟨h1, h2, h3, h4, h5⟩ := reach_bal h
  have p := h5 hc
  have l0 : livePool s = 0 := by simp [livePool, hc]
  have l1 : liveIn s = 0 := by simp [liveIn, cnt, p.1, p.2]
  have l2 : liveCm s = 0 := by simp [liveCm, cmc, p.1, p.2]
  omega

/-! ## Vectors -/

def join (xs : List Nat) : String := String.intercalate "\t" (xs.map toString)

def cellsOf (line : String) : Option (String × List Nat) :=
  match line.splitOn "\t" with
  | [] => none
  | tag :: rest => (rest.mapM String.toNat?).map fun ns => (tag, ns)

def layoutRow : List Nat → Option String
  | [fc, pl, pn, w, h, ex, pi, sz, sf, po] =>
    let o := layout ⟨fc, pl, pn, w, h, ex, pi, sz, sf, po⟩
    some ("L\t" ++ join ([fc, pl, pn, w, h, ex, pi, sz, sf, po] ++
      [o.st, o.path, o.row, o.packed, o.span]))
  | _ => none

def transRow : List Nat → Option String
  | [op, ident, reent, owner, last, cap, capArg, ready, failAt, srcNil, layStatus, layPath,
        afail, part, dfail, cmd, tOwner, tGen, tSlot, p0, g0, a0, p1, g1, a1] =>
    let s : St := ⟨last, owner, cap, ⟨p0, g0, a0⟩, ⟨p1, g1, a1⟩⟩
    let r : Req := ⟨op, ident, reent, capArg, ready, failAt, srcNil, layStatus, layPath, afail,
      part, dfail, cmd, tOwner, tGen, tSlot⟩
    let o := apply s r
    let n := o.next
    some ("T\t" ++ join ([op, ident, reent, owner, last, cap, capArg, ready, failAt, srcNil,
      layStatus, layPath, afail, part, dfail, cmd, tOwner, tGen, tSlot, p0, g0, a0, p1, g1, a1] ++
      [o.st, o.idx, o.tOwner, o.tGen, o.tSlot, o.path,
      o.fx.epoch, o.fx.poolA, o.fx.poolR, o.fx.inA, o.fx.inR, o.fx.imA, o.fx.imR, o.fx.cmA,
      o.fx.cmR, o.fx.sub, o.fx.flush,
      n.last, n.owner, n.cap, n.s0.ph, n.s0.gen, n.s0.path, n.s1.ph, n.s1.gen, n.s1.path]))
  | _ => none

def runLine (line : String) : Except String String :=
  match cellsOf line with
  | none => .error s!"undecodable key row: {line}"
  | some ("L", ns) =>
    match layoutRow ns with
    | some r => .ok r
    | none => .error s!"bad layout key arity {ns.length}"
  | some ("T", ns) =>
    match transRow ns with
    | some r => .ok r
    | none => .error s!"bad transition key arity {ns.length}"
  | some (tag, _) => .error s!"unknown key tag {tag}"

end Gekko.PixelBuffer

open Gekko.PixelBuffer in
def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let text ← IO.FS.readFile path
    let mut bad := false
    for line in text.splitOn "\n" do
      if line.isEmpty then
        continue
      match runLine line with
      | .ok row => IO.println row
      | .error e =>
        IO.eprintln e
        bad := true
    return (if bad then 1 else 0)
  | _ =>
    IO.eprintln "usage: lean --run pixel_buffer/Decisions.lean KEYS"
    return 2
