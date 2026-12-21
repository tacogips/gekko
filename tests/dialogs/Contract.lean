/-
  Contract of the dialogs completion machine (impl-plans/gekko-dialogs/design.md,
  "Presentation and completion"). Independent definitions on natural numbers, options and
  Booleans of the decisions that dialogs/state implements: admission, the single terminal
  transition of an admission, the payload contract, the choice mapping and consumption.
  Pure: no IO. Nothing is admitted and no new assumption is introduced.

  Scope. The theorems are universal statements about THESE definitions. They are connected
  to the production code only by the differential comparison of tests/dialogs/Eval.lean with
  tests/dialogs/replay (an Odin driver of the production transitions) on a shared corpus, and
  by the Quint replay. They say nothing about AppKit focus or memory ownership; those are
  tested in Odin.

  Codes: res 0 Accepted, 1 Cancelled, 2 Invalid, 3 Unavailable, 4 Allocation;
  ph 0 idle, 1 pending, 2 done; kd 0 choose, 1 open; idx none is the empty index.
  `enter` is the admission of dialogs/state (`admit` there).
-/
namespace Gekko.Dialogs

structure M where
  ph : Nat
  kd : Nat
  cnt : Nat
  tok : Nat
  adm : Nat
  cmp : Nat
  res : Nat
  idx : Option Nat
  hp : Bool

def M0 : M := { ph := 0, kd := 0, cnt := 0, tok := 0, adm := 0, cmp := 0, res := 3, idx := none, hp := false }

/-- The payload an Accepted completion must carry. -/
def payOk (k n : Nat) (i : Option Nat) (h : Bool) : Bool :=
  if k = 0 then
    match i with
    | some j => decide (j + 2 ≤ n) && !h
    | none => false
  else i.isNone && h

/-- Admission: thread, then in-progress, then arguments; only a full pass changes the machine. -/
def enter (m : M) (main valid : Bool) (kind count : Nat) : M × Nat :=
  if main = false then (m, 1)
  else if m.ph ≠ 0 then (m, 2)
  else if valid = false then (m, 3)
  else ({ m with ph := 1, kd := kind, cnt := count, tok := m.tok + 1, adm := m.adm + 1,
                 res := 3, idx := none, hp := false }, 0)

/-- Result, index and path presence published by a terminal transition. -/
def outcome (m : M) (o : Nat) (i : Option Nat) (h : Bool) : Nat × Option Nat × Bool :=
  if o = 0 then
    (if payOk m.kd m.cnt i h then (0, i, h) else (3, none, false))
  else (o, none, false)

/-- The first terminal transition of the owning admission publishes; every other one is ignored. -/
def finish (m : M) (t o : Nat) (i : Option Nat) (h : Bool) : M × Bool :=
  if m.ph ≠ 1 ∨ t = 0 ∨ t ≠ m.tok then (m, false)
  else
    ({ m with ph := 2, res := (outcome m o i h).1, idx := (outcome m o i h).2.1,
              hp := (outcome m o i h).2.2, cmp := m.cmp + 1 }, true)

/-- Consumption: once, with the owning token, then empty. -/
def take (m : M) (t : Nat) : M × Bool :=
  if m.ph ≠ 2 ∨ t = 0 ∨ t ≠ m.tok then (m, false)
  else ({ m with ph := 0, res := 3, idx := none, hp := false }, true)

/-- Final reset of the owning admission; an admission still pending counts as completed. -/
def release (m : M) (t : Nat) : M :=
  if t ≠ 0 ∧ t = m.tok ∧ m.ph ≠ 0 then
    { m with ph := 0, res := 3, idx := none, hp := false,
             cmp := if m.ph = 1 then m.cmp + 1 else m.cmp }
  else m

/-- The choice mapping of a native button index (negative means an unexpected response). -/
def choiceRes (n : Nat) (nat : Int) : Nat :=
  if n < 2 ∨ 4 < n ∨ nat < 0 ∨ (n : Int) ≤ nat then 3
  else if nat = (n : Int) - 1 then 1 else 0

def choiceIdx (n : Nat) (nat : Int) : Option Nat :=
  if choiceRes n nat = 0 then some nat.toNat else none

/-! ## Admission -/

theorem worker_rejected (m : M) (v : Bool) (k c : Nat) : enter m false v k c = (m, 1) := by
  simp [enter]

theorem nested_rejected (m : M) (v : Bool) (k c : Nat) (hm : m.ph ≠ 0) :
    enter m true v k c = (m, 2) := by
  simp [enter, hm]

theorem invalid_rejected (m : M) (k c : Nat) (hm : m.ph = 0) :
    enter m true false k c = (m, 3) := by
  simp [enter, hm]

theorem enter_pending (m : M) (k c : Nat) (hm : m.ph = 0) :
    (enter m true true k c).2 = 0 ∧ (enter m true true k c).1.ph = 1 ∧
    (enter m true true k c).1.tok = m.tok + 1 ∧ (enter m true true k c).1.res = 3 ∧
    (enter m true true k c).1.idx = none ∧ (enter m true true k c).1.hp = false := by
  simp [enter, hm]

/-! ## One-shot completion -/

theorem finish_not_pending (m : M) (t o : Nat) (i : Option Nat) (h : Bool) (hn : m.ph ≠ 1) :
    finish m t o i h = (m, false) := by
  simp [finish, hn]

theorem finish_stale (m : M) (t o : Nat) (i : Option Nat) (h : Bool) (hs : t ≠ m.tok) :
    finish m t o i h = (m, false) := by
  simp [finish, hs]

theorem finish_zero_token (m : M) (o : Nat) (i : Option Nat) (h : Bool) :
    finish m 0 o i h = (m, false) := by
  simp [finish]

theorem finish_live (m : M) (t o : Nat) (i : Option Nat) (h : Bool)
    (h1 : m.ph = 1) (h2 : t = m.tok) (h3 : t ≠ 0) :
    finish m t o i h =
      ({ m with ph := 2, res := (outcome m o i h).1, idx := (outcome m o i h).2.1,
                hp := (outcome m o i h).2.2, cmp := m.cmp + 1 }, true) := by
  have hc : ¬(m.ph ≠ 1 ∨ t = 0 ∨ t ≠ m.tok) := by omega
  simp only [finish, hc, ↓reduceIte]

/-- Only the first terminal transition publishes: a second one changes nothing. -/
theorem second_finish_ignored (m : M) (t o : Nat) (i : Option Nat) (h : Bool) (t' o' : Nat)
    (i' : Option Nat) (h' : Bool) (h1 : m.ph = 1) (h2 : t = m.tok) (h3 : t ≠ 0) :
    finish (finish m t o i h).1 t' o' i' h' = ((finish m t o i h).1, false) := by
  apply finish_not_pending
  rw [finish_live m t o i h h1 h2 h3]
  simp

/-- A successful completion counts exactly one completion and reaches the done phase. -/
theorem finish_counts_once (m : M) (t o : Nat) (i : Option Nat) (h : Bool)
    (h1 : m.ph = 1) (h2 : t = m.tok) (h3 : t ≠ 0) :
    (finish m t o i h).2 = true ∧ (finish m t o i h).1.ph = 2 ∧
    (finish m t o i h).1.cmp = m.cmp + 1 ∧ (finish m t o i h).1.adm = m.adm := by
  rw [finish_live m t o i h h1 h2 h3]
  simp

/-! ## Cancellation and payload contract -/

theorem outcome_nonaccepted (m : M) (o : Nat) (i : Option Nat) (h : Bool)
    (hr : (outcome m o i h).1 ≠ 0) :
    (outcome m o i h).2.1 = none ∧ (outcome m o i h).2.2 = false := by
  by_cases ho : o = 0
  · by_cases hp : payOk m.kd m.cnt i h = true
    · simp [outcome, ho, hp] at hr
    · simp [outcome, ho, hp]
  · simp [outcome, ho]

theorem cancellation_has_no_payload (m : M) (t : Nat) (i : Option Nat) (h : Bool)
    (h1 : m.ph = 1) (h2 : t = m.tok) (h3 : t ≠ 0) :
    (finish m t 1 i h).1.res = 1 ∧ (finish m t 1 i h).1.idx = none ∧
    (finish m t 1 i h).1.hp = false := by
  rw [finish_live m t 1 i h h1 h2 h3]
  simp [outcome]

theorem outcome_choose_bound (m : M) (o : Nat) (i : Option Nat) (h : Bool)
    (hk : m.kd = 0) (hr : (outcome m o i h).1 = 0) :
    ∃ j, (outcome m o i h).2.1 = some j ∧ j + 2 ≤ m.cnt := by
  by_cases ho : o = 0
  · by_cases hp : payOk m.kd m.cnt i h = true
    · cases i with
      | none => simp [payOk, hk] at hp
      | some j =>
        simp [payOk, hk] at hp
        exact ⟨j, by simp [outcome, ho, payOk, hk, hp], hp.1⟩
    · simp [outcome, ho, hp] at hr
  · simp [outcome, ho] at hr

/-- An accepted choice carries an index below the last (cancel) button. -/
theorem accepted_index_bounded (m : M) (t o : Nat) (i : Option Nat) (h : Bool)
    (h1 : m.ph = 1) (h2 : t = m.tok) (h3 : t ≠ 0) (hk : m.kd = 0)
    (hr : (finish m t o i h).1.res = 0) :
    ∃ j, (finish m t o i h).1.idx = some j ∧ j + 2 ≤ m.cnt := by
  rw [finish_live m t o i h h1 h2 h3] at hr ⊢
  exact outcome_choose_bound m o i h hk hr

theorem choice_accept_bounds (n : Nat) (nat : Int) (hr : choiceRes n nat = 0) :
    2 ≤ n ∧ n ≤ 4 ∧ 0 ≤ nat ∧ nat + 2 ≤ (n : Int) ∧ choiceIdx n nat = some nat.toNat := by
  have hr0 := hr
  unfold choiceRes at hr
  by_cases hbad : n < 2 ∨ 4 < n ∨ nat < 0 ∨ (n : Int) ≤ nat
  · simp only [hbad, ↓reduceIte] at hr <;> omega
  · by_cases hc : nat = (n : Int) - 1
    · exfalso
      split at hr <;> (try split at hr) <;> omega
    · refine ⟨by omega, by omega, by omega, by omega, ?_⟩
      simp [choiceIdx, hr0]

theorem choice_last_cancels (n : Nat) (h2 : 2 ≤ n) (h4 : n ≤ 4) :
    choiceRes n ((n : Int) - 1) = 1 ∧ choiceIdx n ((n : Int) - 1) = none := by
  have hn : ¬(n < 2 ∨ 4 < n ∨ ((n : Int) - 1) < 0 ∨ (n : Int) ≤ (n : Int) - 1) := by omega
  have hr1 : choiceRes n ((n : Int) - 1) = 1 := by
    unfold choiceRes
    simp only [hn, ↓reduceIte]
  constructor
  · exact hr1
  · simp [choiceIdx, hr1]

theorem choice_bad_count (n : Nat) (nat : Int) (hn : n < 2 ∨ 4 < n) : choiceRes n nat = 3 := by
  have hc : n < 2 ∨ 4 < n ∨ nat < 0 ∨ (n : Int) ≤ nat := by omega
  unfold choiceRes
  simp only [hc, ↓reduceIte]

/-! ## Consumption and reset -/

theorem take_not_done (m : M) (t : Nat) (hn : m.ph ≠ 2) : take m t = (m, false) := by
  simp [take, hn]

theorem take_resets (m : M) (t : Nat) (h1 : m.ph = 2) (h2 : t = m.tok) (h3 : t ≠ 0) :
    (take m t).2 = true ∧ (take m t).1.ph = 0 ∧ (take m t).1.res = 3 ∧
    (take m t).1.idx = none ∧ (take m t).1.hp = false := by
  subst h2
  simp [take, h1, h3]

theorem take_once (m : M) (t : Nat) (h1 : m.ph = 2) (h2 : t = m.tok) (h3 : t ≠ 0) :
    take (take m t).1 t = ((take m t).1, false) := by
  apply take_not_done
  have hc : ¬(m.ph ≠ 2 ∨ t = 0 ∨ t ≠ m.tok) := by omega
  simp only [take, hc, ↓reduceIte] <;> simp

theorem release_resets (m : M) (t : Nat) (h1 : t ≠ 0) (h2 : t = m.tok) (h3 : m.ph ≠ 0) :
    (release m t).ph = 0 ∧ (release m t).res = 3 ∧ (release m t).idx = none ∧
    (release m t).hp = false := by
  subst h2
  simp [release, h1, h3]

/-! ## Reuse and staleness -/

theorem reuse_after_failure (m : M) (t : Nat) (k c : Nat)
    (h1 : m.ph = 1) (h2 : t = m.tok) (h3 : t ≠ 0) :
    (enter (take (finish m t 4 none false).1 t).1 true true k c).2 = 0 := by
  have hf := finish_live m t 4 none false h1 h2 h3
  have hm1 : (finish m t 4 none false).1.ph = 2 := by simp [hf]
  have ht1 : (finish m t 4 none false).1.tok = m.tok := by simp [hf]
  have hc : ¬((finish m t 4 none false).1.ph ≠ 2 ∨ t = 0 ∨ t ≠ (finish m t 4 none false).1.tok) := by
    omega
  have hph : (take (finish m t 4 none false).1 t).1.ph = 0 := by
    simp only [take, hc, ↓reduceIte]
  simp [enter, hph]

theorem previous_token_stale (m : M) (hm : m.ph = 0) (k c o : Nat) (i : Option Nat) (h : Bool) :
    finish (enter m true true k c).1 m.tok o i h = ((enter m true true k c).1, false) := by
  apply finish_stale
  simp [enter, hm]

/-! ## Counting invariant: one completion per admission -/

def Inv (m : M) : Prop :=
  m.cmp ≤ m.adm ∧ (m.ph = 1 → m.adm = m.cmp + 1) ∧ (m.ph ≠ 1 → m.adm = m.cmp) ∧ m.ph ≤ 2

theorem inv_zero : Inv M0 := by
  simp [Inv, M0]

theorem inv_enter (m : M) (hI : Inv m) (main valid : Bool) (k c : Nat) :
    Inv (enter m main valid k c).1 := by
  unfold enter
  split
  · exact hI
  · split
    · exact hI
    · split
      · exact hI
      · obtain ⟨a1, a2, a3, a4⟩ := hI
        refine ⟨?_, ?_, ?_, ?_⟩ <;> (try simp) <;> omega

theorem inv_finish (m : M) (hI : Inv m) (t o : Nat) (i : Option Nat) (h : Bool) :
    Inv (finish m t o i h).1 := by
  unfold finish
  split
  · exact hI
  · rename_i hc
    obtain ⟨a1, a2, a3, a4⟩ := hI
    have hp : m.ph = 1 := by omega
    refine ⟨?_, ?_, ?_, ?_⟩ <;> (try simp) <;> omega

theorem inv_take (m : M) (hI : Inv m) (t : Nat) : Inv (take m t).1 := by
  unfold take
  split
  · exact hI
  · rename_i hc
    obtain ⟨a1, a2, a3, a4⟩ := hI
    have hp : m.ph = 2 := by omega
    refine ⟨?_, ?_, ?_, ?_⟩ <;> (try simp) <;> omega

theorem inv_release (m : M) (hI : Inv m) (t : Nat) : Inv (release m t) := by
  unfold release
  split
  · obtain ⟨a1, a2, a3, a4⟩ := hI
    by_cases hp1 : m.ph = 1
    · refine ⟨?_, ?_, ?_, ?_⟩ <;> (try simp [hp1]) <;> omega
    · refine ⟨?_, ?_, ?_, ?_⟩ <;> (try simp [hp1]) <;> omega
  · exact hI

end Gekko.Dialogs
