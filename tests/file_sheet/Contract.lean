/-
  Contract of the file sheet lifecycle (impl-plans/gekko-sheets/design.md, "Production
  invariants"). Independent definitions on natural numbers of the table decisions that
  dialogs/file_sheet/state implements, for two parents and two record slots. Pure: no IO, no
  new assumption.

  Scope. The theorems are statements about THESE definitions: admission order, the single
  completion of a pending request, one-time consumption, parent isolation and the balance of
  native resources. They are connected to the production code only by the differential
  comparison of tests/file_sheet/Eval.lean with tests/file_sheet/replay (an Odin driver of the
  production state procedures) on a shared corpus, and by the Quint replay. They say nothing
  about AppKit; the host against a controlled presenter is tested in Odin.

  Settled model. Between operations a slot is Free (ph 0), Pending (ph 2: observer and sheet
  live) or Done (ph 3: observer live, sheet released; the result waits to be polled). Setup,
  rollback, pinned frames and Dying are inside one operation. Fields: st 0 none, 1 cancelled,
  2 failed, 3 chosen; ln the path length; ob and sh the live native resources; id the request
  id; ow the owning parent (1 to 3, 0 none).
  Admission codes: 0 admitted, 1 worker, 2 invalid, 3 busy, 4 no record left.
  Poll codes: 0 stale, 1 pending, 2 cancelled, 3 failed, 4 chosen.
-/
namespace Gekko.FileSheet

set_option maxRecDepth 8192

structure R where
  ph : Nat
  st : Nat
  ln : Nat
  ob : Nat
  sh : Nat
  id : Nat
  ow : Nat
  deriving DecidableEq, Repr

structure T where
  a : R
  b : R
  last : Nat
  accS : Nat
  relS : Nat
  accO : Nat
  relO : Nat
  deriving DecidableEq, Repr

def R0 : R := ⟨0, 0, 0, 0, 0, 0, 0⟩
def T0 : T := ⟨R0, R0, 0, 0, 0, 0, 0⟩

def getR (t : T) (k : Nat) : R := if k = 1 then t.a else t.b

def setR (t : T) (k : Nat) (r : R) : T := if k = 1 then { t with a := r } else { t with b := r }

def busy (t : T) (o : Nat) : Bool :=
  (decide (t.a.ph ≠ 0) && decide (t.a.ow = o)) || (decide (t.b.ph ≠ 0) && decide (t.b.ow = o))

/-- Admission: thread, arguments, parent reservation, record storage. -/
def admit (t : T) (main valid : Bool) (o : Nat) : Nat :=
  if main = false then 1
  else if valid = false ∨ o = 0 then 2
  else if busy t o = true then 3
  else if t.a.ph ≠ 0 ∧ t.b.ph ≠ 0 then 4
  else 0

/-- The settled record after a begin of the given mode: 0 normal, 1 inline completion,
2 failure before the sheet start, 3 parent closed during setup. -/
def newR (mode id o : Nat) : R :=
  if mode = 0 then ⟨2, 0, 0, 1, 1, id, o⟩
  else if mode = 1 then ⟨3, 3, 5, 1, 0, id, o⟩
  else R0

def beginT (t : T) (main valid : Bool) (o mode : Nat) : T × Nat :=
  if admit t main valid o ≠ 0 then (t, admit t main valid o)
  else
    let r := newR mode (t.last + 1) o
    let rs := if mode = 0 then 0 else 1
    let ro := if mode ≥ 2 then 1 else 0
    if t.a.ph = 0 then
      ({ t with a := r, last := t.last + 1, accS := t.accS + 1, relS := t.relS + rs,
                accO := t.accO + 1, relO := t.relO + ro }, 0)
    else
      ({ t with b := r, last := t.last + 1, accS := t.accS + 1, relS := t.relS + rs,
                accO := t.accO + 1, relO := t.relO + ro }, 0)

/-- The slot holding a live request with this id (0 none; the zero id never matches). -/
def findId (t : T) (id : Nat) : Nat :=
  if id = 0 then 0
  else if t.a.ph ≠ 0 ∧ t.a.id = id then 1
  else if t.b.ph ≠ 0 ∧ t.b.id = id then 2
  else 0

/-- What publish keeps: a chosen path must be nonempty and shorter than 4096 bytes. -/
def normSt (s n : Nat) : Nat :=
  if s = 3 then (if n = 0 ∨ 4096 ≤ n then 2 else 3) else if s = 1 then 1 else 2

def normLn (s n : Nat) : Nat := if normSt s n = 3 then n else 0

/-- The sheet completion: only a pending request is claimed, once. -/
def completeT (t : T) (id s n : Nat) : T × Nat :=
  let k := findId t id
  if k = 0 then (t, 0)
  else
    let r := getR t k
    if r.ph ≠ 2 then (t, 0)
    else
      ({ setR t k { r with ph := 3, st := normSt s n, ln := normLn s n, sh := 0 } with
          relS := t.relS + 1 }, 1)

/-- Poll: pending stays; a terminal result is consumed once (a short output fails). -/
def pollT (t : T) (id cap : Nat) : T × Nat × Nat :=
  let k := findId t id
  if k = 0 then (t, 0, 0)
  else
    let r := getR t k
    if r.ph = 2 then (t, 1, 0)
    else
      let t' := { setR t k R0 with relO := t.relO + 1 }
      if r.st = 3 then (if cap < r.ln then (t', 3, 0) else (t', 4, r.ln))
      else if r.st = 1 then (t', 2, 0)
      else (t', 3, 0)

/-- Cancel and parent close: consume the handle, release what is still live. The third
component says whether the attached sheet had to be ended. -/
def revokeK (t : T) (k : Nat) : T × Nat × Nat :=
  let r := getR t k
  ({ setR t k R0 with relS := t.relS + r.sh, relO := t.relO + r.ob }, 1, if r.ph = 2 then 1 else 0)

def cancelT (t : T) (id : Nat) : T × Nat × Nat :=
  let k := findId t id
  if k = 0 then (t, 0, 0) else revokeK t k

def ownerSlot (t : T) (o : Nat) : Nat :=
  if o ≠ 0 ∧ t.a.ph ≠ 0 ∧ t.a.ow = o then 1
  else if o ≠ 0 ∧ t.b.ph ≠ 0 ∧ t.b.ow = o then 2
  else 0

def closeT (t : T) (o : Nat) : T × Nat × Nat :=
  let k := ownerSlot t o
  if k = 0 then (t, 0, 0) else revokeK t k

def balanced (t : T) : Bool :=
  decide (t.accS = t.relS + (t.a.sh + t.b.sh)) && decide (t.accO = t.relO + (t.a.ob + t.b.ob))

/-! ## Admission -/

theorem worker_rejected (t : T) (v : Bool) (o : Nat) : admit t false v o = 1 := by
  simp [admit]

theorem invalid_rejected (t : T) (o : Nat) : admit t true false o = 2 := by
  simp [admit]

theorem zero_owner_rejected (t : T) (v : Bool) : admit t true v 0 = 2 := by
  simp [admit]

theorem busy_rejected (t : T) (o : Nat) (hb : busy t o = true) (ho : o ≠ 0) :
    admit t true true o = 3 := by
  simp [admit, hb, ho]

theorem full_rejected (t : T) (o : Nat) (hb : busy t o = false) (ho : o ≠ 0)
    (ha : t.a.ph ≠ 0) (hc : t.b.ph ≠ 0) : admit t true true o = 4 := by
  simp [admit, hb, ho, ha, hc]

theorem admitted (t : T) (o : Nat) (hb : busy t o = false) (ho : o ≠ 0)
    (h : t.a.ph = 0 ∨ t.b.ph = 0) : admit t true true o = 0 := by
  have hc : ¬(t.a.ph ≠ 0 ∧ t.b.ph ≠ 0) := by omega
  simp [admit, hb, ho, hc]

theorem begin_rejected_unchanged (t : T) (m v : Bool) (o mode : Nat)
    (h : admit t m v o ≠ 0) : (beginT t m v o mode).1 = t := by
  simp [beginT, h]

theorem begin_ids_increase (t : T) (m v : Bool) (o mode : Nat) (h : admit t m v o = 0) :
    (beginT t m v o mode).1.last = t.last + 1 := by
  by_cases ha : t.a.ph = 0 <;> simp [beginT, h, ha]

/-! ## Stale handles change nothing -/

theorem find_zero (t : T) : findId t 0 = 0 := by
  simp [findId]

theorem complete_stale (t : T) (id s n : Nat) (h : findId t id = 0) :
    completeT t id s n = (t, 0) := by
  simp [completeT, h]

theorem poll_stale (t : T) (id cap : Nat) (h : findId t id = 0) :
    pollT t id cap = (t, 0, 0) := by
  simp [pollT, h]

theorem cancel_stale (t : T) (id : Nat) (h : findId t id = 0) :
    cancelT t id = (t, 0, 0) := by
  simp [cancelT, h]

theorem close_unknown_owner (t : T) : closeT t 0 = (t, 0, 0) := by
  simp [closeT, ownerSlot]

/-! ## The published payload -/

theorem chosen_empty_fails : normSt 3 0 = 2 := by decide
theorem chosen_4096_fails : normSt 3 4096 = 2 := by decide
theorem chosen_4095_kept : normSt 3 4095 = 3 ∧ normLn 3 4095 = 4095 := by decide
theorem cancel_carries_no_bytes : normSt 1 7 = 1 ∧ normLn 1 7 = 0 := by decide
theorem unexpected_status_fails : normSt 2 7 = 2 ∧ normSt 0 7 = 2 := by decide

/-! ## Directed traces (closed instances over the same definitions) -/

/-- Two parents are independent: cancelling A leaves B pending and every resource balanced. -/
theorem trace_two_owners :
    (cancelT (beginT (beginT T0 true true 1 0).1 true true 2 0).1 1).1 =
      ⟨R0, ⟨2, 0, 0, 1, 1, 2, 2⟩, 2, 2, 1, 2, 1⟩ := by decide

theorem trace_two_owners_balanced :
    balanced (cancelT (beginT (beginT T0 true true 1 0).1 true true 2 0).1 1).1 = true := by decide

theorem trace_other_slot_untouched :
    (cancelT (beginT (beginT T0 true true 1 0).1 true true 2 0).1 2).1.a = ⟨2, 0, 0, 1, 1, 1, 1⟩ := by
  decide

theorem trace_busy_same_owner :
    (beginT (beginT T0 true true 1 0).1 true true 1 0).2 = 3 := by decide

theorem trace_full_table :
    (beginT (beginT (beginT T0 true true 1 0).1 true true 2 0).1 true true 3 0).2 = 4 := by decide

/-- Reuse: after the handle is consumed the parent starts again with a larger id. -/
theorem trace_reuse :
    (beginT (cancelT (beginT T0 true true 1 0).1 1).1 true true 1 0).1 =
      ⟨⟨2, 0, 0, 1, 1, 2, 1⟩, R0, 2, 2, 1, 2, 1⟩ := by decide

/-- Duplicate completion: the second one is refused and changes nothing. -/
theorem trace_duplicate :
    completeT (completeT (beginT T0 true true 1 0).1 1 3 3).1 1 1 0 =
      ((completeT (beginT T0 true true 1 0).1 1 3 3).1, 0) := by decide

theorem trace_complete_state :
    (completeT (beginT T0 true true 1 0).1 1 3 3).1 =
      ⟨⟨3, 3, 3, 1, 0, 1, 1⟩, R0, 1, 1, 1, 1, 0⟩ := by decide

/-- Rollback and a parent closed during setup both leave no live record and balanced counters. -/
theorem trace_rollback :
    beginT T0 true true 1 2 = (⟨R0, R0, 1, 1, 1, 1, 1⟩, 0) := by decide

theorem trace_close_during_setup :
    beginT T0 true true 1 3 = (⟨R0, R0, 1, 1, 1, 1, 1⟩, 0) := by decide

/-- Stale completion: a completion after cancel finds no record. -/
theorem trace_stale_completion :
    completeT (cancelT (beginT T0 true true 1 0).1 1).1 1 3 3 =
      ((cancelT (beginT T0 true true 1 0).1 1).1, 0) := by decide

/-- Inline completion during begin: the result is Done with the sheet already released. -/
theorem trace_inline :
    (beginT T0 true true 1 1).1 = ⟨⟨3, 3, 5, 1, 0, 1, 1⟩, R0, 1, 1, 1, 1, 0⟩ := by decide

/-- Parent close revokes an unread choice, once, with nothing left to end. -/
theorem trace_close_unread :
    closeT (completeT (beginT T0 true true 1 0).1 1 3 3).1 1 =
      (⟨R0, R0, 1, 1, 1, 1, 1⟩, 1, 0) := by decide

theorem trace_close_pending_ends_sheet :
    (closeT (beginT T0 true true 1 0).1 1).2.2 = 1 := by decide

/-- A short output consumes the result as failed; an exact one delivers it. -/
theorem trace_short_poll :
    pollT (completeT (beginT T0 true true 1 0).1 1 3 3).1 1 2 =
      (⟨R0, R0, 1, 1, 1, 1, 1⟩, 3, 0) := by decide

theorem trace_exact_poll :
    pollT (completeT (beginT T0 true true 1 0).1 1 3 3).1 1 3 =
      (⟨R0, R0, 1, 1, 1, 1, 1⟩, 4, 3) := by decide

theorem trace_pending_poll_unchanged :
    pollT (beginT T0 true true 1 0).1 1 64 = ((beginT T0 true true 1 0).1, 1, 0) := by decide

/-- Single delivery: the same handle is stale once consumed. -/
theorem trace_single_delivery :
    (pollT (pollT (completeT (beginT T0 true true 1 0).1 1 3 3).1 1 64).1 1 64).2.1 = 0 := by decide

theorem trace_balanced_after_poll :
    balanced (pollT (completeT (beginT T0 true true 1 0).1 1 3 3).1 1 64).1 = true := by decide

end Gekko.FileSheet
