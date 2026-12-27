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


/-! ## Preservation over arbitrary settled tables

`WF` is what a settled table is: each slot is free and empty, pending, or done; live ids are
distinct, issued and nonzero; live owners are distinct and nonzero; and the native counters
equal what the slots hold. Every settled operation preserves it from ANY such table, not only
from the ones the directed traces build. -/

def slotWf (last : Nat) (r : R) : Prop :=
  r = R0 ∨
  (r.ph = 2 ∧ r.ob = 1 ∧ r.sh = 1 ∧ r.st = 0 ∧ r.ln = 0 ∧ 0 < r.id ∧ r.id ≤ last ∧ r.ow ≠ 0) ∨
  (r.ph = 3 ∧ r.ob = 1 ∧ r.sh = 0 ∧ 0 < r.id ∧ r.id ≤ last ∧ r.ow ≠ 0 ∧
    ((r.st = 3 ∧ 0 < r.ln ∧ r.ln < 4096) ∨ ((r.st = 1 ∨ r.st = 2) ∧ r.ln = 0)))

structure WF (t : T) : Prop where
  a : slotWf t.last t.a
  b : slotWf t.last t.b
  distinct : t.a.ph ≠ 0 → t.b.ph ≠ 0 → t.a.id ≠ t.b.id ∧ t.a.ow ≠ t.b.ow
  bal : t.accS = t.relS + (t.a.sh + t.b.sh) ∧ t.accO = t.relO + (t.a.ob + t.b.ob)

theorem wf_balanced (t : T) (h : WF t) : balanced t = true := by
  simp [balanced, ← h.bal.1, ← h.bal.2]

theorem wf_init : WF T0 :=
  ⟨Or.inl rfl, Or.inl rfl, by simp [T0, R0], by decide⟩

theorem slot_mono (l l' : Nat) (r : R) (hl : l ≤ l') (h : slotWf l r) : slotWf l' r := by
  rcases h with h | h | h
  · exact Or.inl h
  · exact Or.inr (Or.inl ⟨h.1, h.2.1, h.2.2.1, h.2.2.2.1, h.2.2.2.2.1, h.2.2.2.2.2.1,
      by omega, h.2.2.2.2.2.2.2⟩)
  · obtain ⟨p, o, s, i, hi, ow, res⟩ := h
    exact Or.inr (Or.inr ⟨p, o, s, i, by omega, ow, res⟩)

/-- A free slot holds nothing and a live one has an issued, nonzero id and owner. -/
theorem slot_facts (l : Nat) (r : R) (h : slotWf l r) :
    (r.ph = 0 → r = R0) ∧ (r.ph ≠ 0 → 0 < r.id ∧ r.id ≤ l ∧ r.ow ≠ 0 ∧ r.ob = 1) := by
  rcases h with h | h | h
  · subst h; simp [R0]
  · exact ⟨fun p => by omega, fun _ => ⟨by omega, by omega, h.2.2.2.2.2.2.2, h.2.1⟩⟩
  · obtain ⟨p, o, _, i, hi, ow, _⟩ := h
    exact ⟨fun q => by omega, fun _ => ⟨i, hi, ow, o⟩⟩

theorem find_cases (t : T) (id : Nat) :
    findId t id = 0 ∨ (findId t id = 1 ∧ t.a.ph ≠ 0 ∧ t.a.id = id) ∨
      (findId t id = 2 ∧ t.b.ph ≠ 0 ∧ t.b.id = id ∧ ¬(t.a.ph ≠ 0 ∧ t.a.id = id)) := by
  unfold findId
  by_cases hz : id = 0
  · simp [hz]
  by_cases ha : t.a.ph ≠ 0 ∧ t.a.id = id
  · simp [hz, ha]
  by_cases hb : t.b.ph ≠ 0 ∧ t.b.id = id
  · simp [hz, ha, hb]
  · simp [hz, ha, hb]

theorem owner_cases (t : T) (o : Nat) :
    ownerSlot t o = 0 ∨ (ownerSlot t o = 1 ∧ t.a.ph ≠ 0) ∨ (ownerSlot t o = 2 ∧ t.b.ph ≠ 0) := by
  unfold ownerSlot
  by_cases ha : o ≠ 0 ∧ t.a.ph ≠ 0 ∧ t.a.ow = o
  · rw [ite_eq_left ha]; exact Or.inr (Or.inl ⟨rfl, ha.2.1⟩)
  rw [ite_eq_right ha]
  by_cases hb : o ≠ 0 ∧ t.b.ph ≠ 0 ∧ t.b.ow = o
  · rw [ite_eq_left hb]; exact Or.inr (Or.inr ⟨rfl, hb.2.1⟩)
  · rw [ite_eq_right hb]; exact Or.inl rfl

theorem admit_zero (t : T) (m v : Bool) (o : Nat) (h : admit t m v o = 0) :
    o ≠ 0 ∧ busy t o = false ∧ (t.a.ph = 0 ∨ t.b.ph = 0) := by
  unfold admit at h
  split at h
  · contradiction
  split at h
  · contradiction
  split at h
  · contradiction
  split at h
  · contradiction
  rename_i hv hb hf
  refine ⟨fun hz => hv (Or.inr hz), by simpa using hb, ?_⟩
  by_cases ha : t.a.ph = 0
  · exact Or.inl ha
  · exact Or.inr (Classical.byContradiction fun hc => hf ⟨ha, hc⟩)

theorem new_slot (mode id o : Nat) (hi : 0 < id) (ho : o ≠ 0) : slotWf id (newR mode id o) := by
  unfold newR
  split
  · exact Or.inr (Or.inl ⟨rfl, rfl, rfl, rfl, rfl, hi, Nat.le_refl _, ho⟩)
  split
  · exact Or.inr (Or.inr ⟨rfl, rfl, rfl, hi, Nat.le_refl _, ho, Or.inl ⟨rfl, show 0 < 5 by decide, show 5 < 4096 by decide⟩⟩)
  · exact Or.inl rfl

theorem new_resources (mode id o : Nat) :
    1 = (if mode = 0 then 0 else 1) + (newR mode id o).sh ∧
      1 = (if mode ≥ 2 then 1 else 0) + (newR mode id o).ob := by
  unfold newR
  by_cases h0 : mode = 0
  · simp [h0]
  by_cases h1 : mode = 1
  · simp [h1]
  · have h2 : mode ≥ 2 := by omega
    simp [h0, h1, h2, R0]

theorem new_live (mode id o : Nat) (h : (newR mode id o).ph ≠ 0) :
    (newR mode id o).id = id ∧ (newR mode id o).ow = o := by
  unfold newR at *
  split
  · exact ⟨rfl, rfl⟩
  split
  · exact ⟨rfl, rfl⟩
  rename_i h0 h1
  simp [h0, h1, R0] at h

theorem begin_preserves (t : T) (m v : Bool) (o mode : Nat) (h : WF t) :
    WF (beginT t m v o mode).1 := by
  by_cases hc : admit t m v o ≠ 0
  · rw [begin_rejected_unchanged t m v o mode hc]; exact h
  have h0 : admit t m v o = 0 := Classical.not_not.mp hc
  obtain ⟨ho, hb, hfree⟩ := admit_zero t m v o h0
  have hnew := new_slot mode (t.last + 1) o (by omega) ho
  have hres := new_resources mode (t.last + 1) o
  have hlive := new_live mode (t.last + 1) o
  have hfa := slot_facts _ _ h.a
  have hfb := slot_facts _ _ h.b
  have hbal := h.bal
  have hbusy : (t.a.ph ≠ 0 → t.a.ow ≠ o) ∧ (t.b.ph ≠ 0 → t.b.ow ≠ o) := by
    simp [busy] at hb
    exact hb
  by_cases ha : t.a.ph = 0
  · have hz := hfa.1 ha
    have hsh : t.a.sh = 0 := by rw [hz]; rfl
    have hob : t.a.ob = 0 := by rw [hz]; rfl
    simp only [beginT, h0, ha, ne_eq, not_true_eq_false, ite_false, ite_true]
    refine ⟨hnew, slot_mono _ _ _ (Nat.le_succ _) h.b, ?_, ?_⟩
    · intro p q
      have hn := hlive p
      have hqb := hfb.2 q
      exact ⟨by simp only [hn.1]; omega, by simp only [hn.2]; exact fun e => hbusy.2 q e.symm⟩
    · constructor <;> simp only <;> omega
  · have hbz : t.b.ph = 0 := hfree.resolve_left ha
    have hz := hfb.1 hbz
    have hsh : t.b.sh = 0 := by rw [hz]; rfl
    have hob : t.b.ob = 0 := by rw [hz]; rfl
    simp only [beginT, h0, ha, ne_eq, not_true_eq_false, ite_false]
    refine ⟨slot_mono _ _ _ (Nat.le_succ _) h.a, hnew, ?_, ?_⟩
    · intro p q
      have hn := hlive q
      have hpa := hfa.2 p
      exact ⟨by simp only [hn.1]; omega, by simp only [hn.2]; exact hbusy.1 p⟩
    · constructor <;> simp only <;> omega

theorem norm_done (s n : Nat) :
    (normSt s n = 3 ∧ 0 < normLn s n ∧ normLn s n < 4096) ∨
      ((normSt s n = 1 ∨ normSt s n = 2) ∧ normLn s n = 0) := by
  unfold normLn normSt
  by_cases h3 : s = 3
  · by_cases hn : n = 0 ∨ 4096 ≤ n
    · simp [h3, hn]
    · simp [h3, hn]; omega
  by_cases h1 : s = 1
  · simp [h1]
  · simp [h3, h1]

/-- Claiming a pending slot turns it into a done one that holds no sheet. -/
theorem done_slot (l s n : Nat) (r : R) (h : slotWf l r) (hp : r.ph = 2) :
    slotWf l { r with ph := 3, st := normSt s n, ln := normLn s n, sh := 0 } ∧
      r.sh = 1 := by
  rcases h with h | h | h
  · rw [h] at hp; simp [R0] at hp
  · obtain ⟨_, ob, sh, _, _, i, hi, ow⟩ := h
    exact ⟨Or.inr (Or.inr ⟨rfl, ob, rfl, i, hi, ow, norm_done s n⟩), sh⟩
  · omega

theorem complete_preserves (t : T) (id s n : Nat) (h : WF t) : WF (completeT t id s n).1 := by
  have hbal := h.bal
  rcases find_cases t id with hk | ⟨hk, hl, _⟩ | ⟨hk, hl, _, _⟩
  · rw [complete_stale t id s n hk]; exact h
  · by_cases hp : t.a.ph = 2
    · have hd := done_slot _ s n _ h.a hp
      have h1 := hd.2
      simp only [completeT, hk, getR, setR, hp, ne_eq, not_true_eq_false, ite_false, ite_true,
        Nat.one_ne_zero]
      refine ⟨hd.1, h.b, fun _ q => h.distinct hl q, ?_⟩
      constructor <;> simp only <;> omega
    · simpa [completeT, hk, getR, hp] using h
  · by_cases hp : t.b.ph = 2
    · have hd := done_slot _ s n _ h.b hp
      have h1 := hd.2
      simp only [completeT, hk, getR, setR, hp, ne_eq, not_true_eq_false, ite_false,
        show (2 : Nat) ≠ 0 by decide, show (2 : Nat) ≠ 1 by decide]
      refine ⟨h.a, hd.1, fun p _ => h.distinct p hl, ?_⟩
      constructor <;> simp only <;> omega
    · simpa [completeT, hk, getR, hp] using h

/-- Freeing one live slot and counting exactly what it held. -/
theorem free_a (t : T) (h : WF t) :
    WF { t with a := R0, relS := t.relS + t.a.sh, relO := t.relO + t.a.ob } := by
  have hbal := h.bal
  refine ⟨Or.inl rfl, h.b, by simp [R0], ?_⟩
  constructor <;> simp only [R0] <;> omega

theorem free_b (t : T) (h : WF t) :
    WF { t with b := R0, relS := t.relS + t.b.sh, relO := t.relO + t.b.ob } := by
  have hbal := h.bal
  refine ⟨h.a, Or.inl rfl, by simp [R0], ?_⟩
  constructor <;> simp only [R0] <;> omega

theorem done_resources (l : Nat) (r : R) (h : slotWf l r) (h0 : r.ph ≠ 0) (h2 : r.ph ≠ 2) :
    r.sh = 0 ∧ r.ob = 1 := by
  rcases h with h | h | h
  · rw [h] at h0; simp [R0] at h0
  · omega
  · exact ⟨h.2.2.1, h.2.1⟩

/-- A consuming poll empties the slot that held the id and touches only the observer counter. -/
theorem poll_table (t : T) (id cap : Nat) (hk : findId t id ≠ 0)
    (hp : (getR t (findId t id)).ph ≠ 2) :
    ∃ released, (pollT t id cap).1 = { setR t (findId t id) R0 with relO := released } := by
  simp only [pollT, ite_eq_right hk, ite_eq_right hp]
  split
  · split <;> exact ⟨_, rfl⟩
  split <;> exact ⟨_, rfl⟩

/-- A poll of a pending request changes nothing; a terminal one, whatever it returns, releases
the observer exactly once. -/
theorem poll_preserves (t : T) (id cap : Nat) (h : WF t) : WF (pollT t id cap).1 := by
  rcases find_cases t id with hk | ⟨hk, hl, _⟩ | ⟨hk, hl, _, _⟩
  · rw [poll_stale t id cap hk]; exact h
  · by_cases hp : t.a.ph = 2
    · simpa [pollT, hk, getR, hp] using h
    · have hr := done_resources _ _ h.a hl hp
      have e : (pollT t id cap).1 = { t with a := R0, relO := t.relO + 1 } := by
        by_cases h3 : t.a.st = 3 <;> by_cases h1 : t.a.st = 1 <;> by_cases hc : cap < t.a.ln <;>
          simp [pollT, hk, getR, setR, hp, h3, h1, hc]
      have hf := free_a t h
      rw [hr.1, hr.2] at hf
      rw [e]
      exact hf
  · by_cases hp : t.b.ph = 2
    · simpa [pollT, hk, getR, hp] using h
    · have hr := done_resources _ _ h.b hl hp
      have e : (pollT t id cap).1 = { t with b := R0, relO := t.relO + 1 } := by
        by_cases h3 : t.b.st = 3 <;> by_cases h1 : t.b.st = 1 <;> by_cases hc : cap < t.b.ln <;>
          simp [pollT, hk, getR, setR, hp, h3, h1, hc]
      have hf := free_b t h
      rw [hr.1, hr.2] at hf
      rw [e]
      exact hf

theorem cancel_preserves (t : T) (id : Nat) (h : WF t) : WF (cancelT t id).1 := by
  rcases find_cases t id with hk | ⟨hk, _, _⟩ | ⟨hk, _, _, _⟩
  · rw [cancel_stale t id hk]; exact h
  · simpa [cancelT, revokeK, hk, getR, setR] using free_a t h
  · simpa [cancelT, revokeK, hk, getR, setR] using free_b t h

theorem close_preserves (t : T) (o : Nat) (h : WF t) : WF (closeT t o).1 := by
  rcases owner_cases t o with hk | ⟨hk, _⟩ | ⟨hk, _⟩
  · simpa [closeT, hk] using h
  · simpa [closeT, revokeK, hk, getR, setR] using free_a t h
  · simpa [closeT, revokeK, hk, getR, setR] using free_b t h

/-! ## Single delivery across later operations -/

inductive Op where
  | begin (main valid : Bool) (o mode : Nat)
  | complete (id s n : Nat)
  | poll (id cap : Nat)
  | cancel (id : Nat)
  | close (o : Nat)

def applyOp (t : T) : Op → T
  | .begin m v o mode => (beginT t m v o mode).1
  | .complete id s n => (completeT t id s n).1
  | .poll id cap => (pollT t id cap).1
  | .cancel id => (cancelT t id).1
  | .close o => (closeT t o).1

theorem apply_preserves (t : T) (op : Op) (h : WF t) : WF (applyOp t op) := by
  cases op with
  | «begin» m v o mode => exact begin_preserves t m v o mode h
  | complete id s n => exact complete_preserves t id s n h
  | poll id cap => exact poll_preserves t id cap h
  | cancel id => exact cancel_preserves t id h
  | close o => exact close_preserves t o h

/-- Every table reachable from the empty one is well formed, hence balanced. -/
theorem reachable_wf (ops : List Op) (t : T) (h : WF t) : WF (ops.foldl applyOp t) := by
  induction ops generalizing t with
  | nil => exact h
  | cons op rest ih => exact ih _ (apply_preserves t op h)

/-- The id was issued and no live slot carries it. -/
def Absent (t : T) (id : Nat) : Prop :=
  id ≤ t.last ∧ (t.a.ph ≠ 0 → t.a.id ≠ id) ∧ (t.b.ph ≠ 0 → t.b.id ≠ id)

theorem absent_stale (t : T) (id : Nat) (h : Absent t id) : findId t id = 0 := by
  rcases find_cases t id with hk | ⟨_, hl, he⟩ | ⟨_, hl, he, _⟩
  · exact hk
  · exact absurd he (h.2.1 hl)
  · exact absurd he (h.2.2 hl)

theorem absent_free (t : T) (id k relS relO : Nat) (h : Absent t id) :
    Absent { setR t k R0 with relS := relS, relO := relO } id := by
  unfold setR
  split
  · exact ⟨h.1, by simp [R0], h.2.2⟩
  · exact ⟨h.1, h.2.1, by simp [R0]⟩

theorem absent_apply (t : T) (id : Nat) (op : Op) (h : Absent t id) : Absent (applyOp t op) id := by
  cases op with
  | «begin» m v o mode =>
    show Absent (beginT t m v o mode).1 id
    by_cases hc : admit t m v o ≠ 0
    · rw [begin_rejected_unchanged t m v o mode hc]; exact h
    have h0 : admit t m v o = 0 := Classical.not_not.mp hc
    have hlive := new_live mode (t.last + 1) o
    have hle := h.1
    have hnew : (newR mode (t.last + 1) o).ph ≠ 0 → (newR mode (t.last + 1) o).id ≠ id := by
      intro p
      rw [(hlive p).1]
      omega
    by_cases ha : t.a.ph = 0
    · simp only [beginT, h0, ha, ne_eq, not_true_eq_false, ite_false, ite_true]
      exact ⟨Nat.le_succ_of_le hle, hnew, h.2.2⟩
    · simp only [beginT, h0, ha, ne_eq, not_true_eq_false, ite_false]
      exact ⟨Nat.le_succ_of_le hle, h.2.1, hnew⟩
  | complete i s n =>
    show Absent (completeT t i s n).1 id
    rcases find_cases t i with hk | ⟨hk, hl, _⟩ | ⟨hk, hl, _, _⟩
    · rw [complete_stale t i s n hk]; exact h
    · by_cases hp : t.a.ph = 2
      · simp only [completeT, hk, getR, setR, hp, ne_eq, not_true_eq_false, ite_false, ite_true,
          Nat.one_ne_zero]
        exact ⟨h.1, fun _ => h.2.1 hl, h.2.2⟩
      · simpa [completeT, hk, getR, hp] using h
    · by_cases hp : t.b.ph = 2
      · simp only [completeT, hk, getR, setR, hp, ne_eq, not_true_eq_false, ite_false,
          show (2 : Nat) ≠ 0 by decide, show (2 : Nat) ≠ 1 by decide]
        exact ⟨h.1, h.2.1, fun _ => h.2.2 hl⟩
      · simpa [completeT, hk, getR, hp] using h
  | poll i cap =>
    show Absent (pollT t i cap).1 id
    by_cases hk : findId t i = 0
    · rw [poll_stale t i cap hk]; exact h
    by_cases hp : (getR t (findId t i)).ph = 2
    · simpa [pollT, hk, hp] using h
    · obtain ⟨released, e⟩ := poll_table t i cap hk hp
      rw [e]
      exact absent_free t id _ t.relS released h
  | cancel i =>
    show Absent (cancelT t i).1 id
    by_cases hk : findId t i = 0
    · rw [cancel_stale t i hk]; exact h
    simp only [cancelT, ite_eq_right hk, revokeK]
    exact absent_free t id _ _ _ h
  | close o =>
    show Absent (closeT t o).1 id
    by_cases hk : ownerSlot t o = 0
    · simpa [closeT, hk] using h
    simp only [closeT, ite_eq_right hk, revokeK]
    exact absent_free t id _ _ _ h

theorem absent_reachable (ops : List Op) (t : T) (id : Nat) (h : Absent t id) :
    Absent (ops.foldl applyOp t) id := by
  induction ops generalizing t with
  | nil => exact h
  | cons op rest ih => exact ih _ (absent_apply t id op h)

theorem consumed_absent (t : T) (id cap : Nat) (h : WF t) (hk : findId t id ≠ 0)
    (hp : (getR t (findId t id)).ph ≠ 2) : Absent (pollT t id cap).1 id := by
  obtain ⟨released, e⟩ := poll_table t id cap hk hp
  rw [e]
  have hfa := slot_facts _ _ h.a
  have hfb := slot_facts _ _ h.b
  rcases find_cases t id with hz | ⟨e, hl, he⟩ | ⟨e, hl, he, hna⟩
  · exact absurd hz hk
  · simp only [e, setR, ite_true]
    have := (hfa.2 hl).2.1
    exact ⟨show id ≤ t.last by omega, by simp [R0], fun q => show t.b.id ≠ id by have := (h.distinct hl q).1; omega⟩
  · simp only [e, setR, show (2 : Nat) ≠ 1 by decide, ite_false]
    have := (hfb.2 hl).2.1
    exact ⟨show id ≤ t.last by omega, fun p q => hna ⟨p, q⟩, by simp [R0]⟩

/-- Consuming a result, a short one included, makes its id stale for ever: no later sequence of
operations finds it again. -/
theorem consumed_stays_stale (t : T) (id cap : Nat) (ops : List Op) (h : WF t)
    (hk : findId t id ≠ 0) (hp : (getR t (findId t id)).ph ≠ 2) :
    findId (ops.foldl applyOp (pollT t id cap).1) id = 0 :=
  absent_stale _ _ (absent_reachable ops _ id (consumed_absent t id cap h hk hp))

/-- A short output is one of those consuming polls: it reports failure. -/
theorem short_poll_fails (t : T) (id cap : Nat) (hk : findId t id ≠ 0)
    (hp : (getR t (findId t id)).ph ≠ 2) (hs : (getR t (findId t id)).st = 3)
    (hc : cap < (getR t (findId t id)).ln) : (pollT t id cap).2.1 = 3 := by
  simp [pollT, hk, hp, hs, hc]

/-- A second completion of the same id is refused and changes nothing. -/
theorem duplicate_complete_refused (t : T) (id s n s' n' : Nat) (h : (completeT t id s n).2 = 1) :
    completeT (completeT t id s n).1 id s' n' = ((completeT t id s n).1, 0) := by
  have hz : id ≠ 0 := by
    intro e
    rw [e, complete_stale t 0 s n (find_zero t)] at h
    simp at h
  rcases find_cases t id with hk | ⟨hk, hl, he⟩ | ⟨hk, hl, he, hna⟩
  · rw [complete_stale t id s n hk] at h
    simp at h
  · by_cases hp : t.a.ph = 2
    · simp [completeT, findId, getR, setR, hp, hz, he]
    · simp [completeT, hk, getR, hp] at h
  · by_cases hp : t.b.ph = 2
    · simp [completeT, findId, getR, setR, hp, hz, he, hna]
    · simp [completeT, hk, getR, hp] at h

end Gekko.FileSheet
