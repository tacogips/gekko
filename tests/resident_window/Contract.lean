/-
  Contract of the resident window lifecycle (tests/resident_window/design.md, "Proof and
  replay"). Independent definitions on natural numbers of the decisions that
  window/resident_driver.odin `res_step` makes: admission and the serial, quit dominance,
  the single stop gate, the startup sequence, detach, drain, the retirement claim, cleanup
  and the Ended replies. Pure: no IO. Nothing is admitted and no axiom is added.

  Scope. The theorems are universal statements about THESE definitions. They are connected to
  production only by the pairwise comparison of Lean, Quint and Odin at every row of every
  replayed trace (tests/resident_window/check.py). They say nothing about Cocoa delivery or GPU
  completion; those are tested natively.

  A state is a record of naturals (counts, flags and phase codes, see `S`). The serial is two
  32-bit limbs. `step1` is one primitive transition; `rowStep` is one replay row, a fixed
  composition of primitives (the driver feeds the observations of one boundary in a fixed
  order). Phase codes: 0 Idle, 1 Starting, 2 Live, 3 Stopping, 4 Draining, 5 Retiring,
  6 Ended, 7 Done. Primitive codes: 0 turn wait, 1 turn open, 2 turn close, 3 turn quit,
  4 begin, 5 acquire, 6 init enter, 7 go live, 8 stop, 9 fail, 10 native, 11 submit,
  12 finish, 13 detach, 14 drain deadline, 15 retire, 16 cleanup, 17 ended reply,
  18 enter callback, 19 leave callback.
-/
namespace Gekko.Resident
set_option maxHeartbeats 1200000
set_option maxRecDepth 4096

structure S where
  ph : Nat
  ehi : Nat
  elo : Nat
  quit : Nat
  xf : Nat
  starts : Nat
  retires : Nat
  begun : Nat
  initE : Nat
  up : Nat
  acq : Nat
  rel : Nat
  stopped : Nat
  reason : Nat
  err : Nat
  ncl : Nat
  det : Nat
  out : Nat
  depth : Nat
  timed : Nat
  hc : Nat
  nc : Nat
  ended : Nat
  upd : Nat
  endR : Nat
  endE : Nat

def zero : S :=
  { ph := 0, ehi := 0, elo := 0, quit := 0, xf := 0, starts := 0, retires := 0, begun := 0,
    initE := 0, up := 0, acq := 0, rel := 0, stopped := 0, reason := 0, err := 0, ncl := 0,
    det := 0, out := 0, depth := 0, timed := 0, hc := 0, nc := 0, ended := 0, upd := 0,
    endR := 0, endE := 0 }

/-- Idle at max(u64) - 1 with no resources and one earlier attempt retired and delivered. -/
def boundary : S :=
  { zero with ehi := 4294967295, elo := 4294967294, starts := 1, retires := 1, ended := 1, endR := 1 }

def epochVal (s : S) : Nat := s.ehi * 4294967296 + s.elo

def U64Max : Nat := 18446744073709551615

/-! ## Primitive transitions: (next state, effect bits) -/

def same (s : S) : S × Nat := (s, 0)

def pQuit (s : S) : S × Nat :=
  if s.ph = 0 then ({ s with quit := 1, ph := 7 }, 64)
  else if s.ph = 2 then ({ s with quit := 1, stopped := 1, reason := 1, ph := 3 }, 2)
  else ({ s with quit := 1 }, 0)

/-- An open from Idle: exhaustion, a refusal because the request carried a backend, or a
    reservation. The serial moves by exactly one in the last two. -/
def pOpen (s : S) (a : Nat) : S × Nat :=
  if s.ehi = 4294967295 ∧ s.elo = 4294967295 then ({ s with ph := 7, xf := 1 }, 64)
  else if s.elo = 4294967295 then
    if a = 1 then ({ s with ehi := s.ehi + 1, elo := 0, ph := 6, endR := 0, endE := 1 }, 144)
    else
      ({ s with ehi := s.ehi + 1, elo := 0, starts := s.starts + 1, ph := 1, begun := 0,
                initE := 0, up := 0, stopped := 0, reason := 0, err := 0, ncl := 0, det := 0,
                timed := 0, acq := 0, rel := 0, out := 0, hc := 0, nc := 0 }, 1)
  else
    if a = 1 then ({ s with elo := s.elo + 1, ph := 6, endR := 0, endE := 1 }, 144)
    else
      ({ s with elo := s.elo + 1, starts := s.starts + 1, ph := 1, begun := 0,
                initE := 0, up := 0, stopped := 0, reason := 0, err := 0, ncl := 0, det := 0,
                timed := 0, acq := 0, rel := 0, out := 0, hc := 0, nc := 0 }, 1)

/-- A decision for a Live session: close, or wait and open (one owner update). -/
def pLive (s : S) (k : Nat) : S × Nat :=
  if k = 2 then ({ s with stopped := 1, reason := 1, ph := 3 }, 2)
  else ({ s with upd := s.upd + 1 }, 32)

/-- The decision of one turn, k: 0 wait, 1 open, 2 close, 3 quit. -/
def pTurn (s : S) (k a : Nat) : S × Nat :=
  if s.depth ≠ 0 ∨ ¬ (s.ph = 0 ∨ s.ph = 2 ∨ s.ph = 4 ∨ (k = 3 ∧ s.ph = 3)) then same s
  else if k = 3 then pQuit s
  else if s.quit = 1 then same s
  else if s.ph = 0 then (if k = 1 then pOpen s a else same s)
  else if s.ph = 2 then pLive s k
  else same s

def pBegin (s : S) (a : Nat) : S × Nat :=
  if s.depth ≠ 0 ∨ s.ph ≠ 1 ∨ s.begun = 1 then same s
  else if a = 1 then ({ s with ph := 6, retires := s.retires + 1, endR := 0, endE := 1, err := 1 }, 16)
  else ({ s with begun := 1 }, 0)

def pAcquire (s : S) (a : Nat) : S × Nat :=
  if s.ph ≠ 1 ∨ s.begun = 0 ∨ s.stopped = 1 ∨ s.initE = 1 ∨ 5 ≤ s.acq then same s
  else if a = 0 then ({ s with acq := s.acq + 1 }, 0)
  else ({ s with err := 1, stopped := 1, reason := 3, ph := 3 }, 2)

def pInitEnter (s : S) : S × Nat :=
  if s.ph = 1 ∧ s.begun = 1 ∧ s.stopped = 0 ∧ s.acq = 5 ∧ s.initE = 0 then ({ s with initE := 1 }, 0)
  else same s

def pGoLive (s : S) : S × Nat :=
  if s.ph = 1 ∧ s.initE = 1 ∧ s.stopped = 0 ∧ s.up = 0 then ({ s with ph := 2, up := 1 }, 0)
  else same s

def pStop (s : S) (a : Nat) : S × Nat :=
  if 1 ≤ a ∧ a ≤ 3 ∧ ((s.ph = 1 ∧ s.begun = 1) ∨ s.ph = 2) ∧ s.stopped = 0 then
    ({ s with stopped := 1, reason := a, ph := 3 }, 2)
  else same s

def pFail (s : S) : S × Nat :=
  if s.ph = 2 ∨ s.ph = 3 ∨ s.ph = 4 ∨ (s.ph = 1 ∧ s.begun = 1) then ({ s with err := 1 }, 0)
  else same s

def pNative (s : S) (a : Nat) : S × Nat :=
  if a = 1 ∨ s.ncl = 1 ∨ s.det = 1 ∨ ¬ (s.ph = 2 ∨ s.ph = 3 ∨ s.ph = 4 ∨ (s.ph = 1 ∧ s.begun = 1)) then same s
  else if (s.ph = 1 ∨ s.ph = 2) ∧ s.stopped = 0 then
    ({ s with ncl := 1, stopped := 1, reason := 2, ph := 3 }, 2)
  else ({ s with ncl := 1 }, 0)

def pSubmit (s : S) : S × Nat :=
  if s.stopped = 0 ∧ (s.ph = 2 ∨ (s.ph = 1 ∧ s.initE = 1)) then ({ s with out := s.out + 1 }, 0)
  else same s

def pFinish (s : S) : S × Nat :=
  if 0 < s.out ∧ (s.ph = 2 ∨ s.ph = 3 ∨ s.ph = 4 ∨ (s.ph = 1 ∧ s.begun = 1)) then ({ s with out := s.out - 1 }, 0)
  else same s

def pDetach (s : S) : S × Nat :=
  if s.depth = 0 ∧ s.ph = 3 then ({ s with det := 1, ph := 4 }, 4) else same s

def pDrain (s : S) : S × Nat :=
  if s.ph = 4 ∧ 0 < s.out ∧ s.timed = 0 then ({ s with timed := 1, err := 1 }, 0) else same s

def pRetire (s : S) : S × Nat :=
  if s.depth = 0 ∧ s.ph = 4 ∧ s.det = 1 ∧ s.out = 0 then ({ s with ph := 5, retires := s.retires + 1 }, 8)
  else same s

/-- Host close pairs with init entry; the native close happens only if the view was acquired
    and no native close was signalled; every acquired slot is released. -/
def pCleanup (s : S) : S × Nat :=
  if s.depth = 0 ∧ s.ph = 5 then
    if 3 ≤ s.acq ∧ s.ncl = 0 then
      ({ s with hc := (if s.initE = 1 then 1 else s.hc), ncl := 1, nc := 1, rel := s.acq, ph := 6,
                endR := s.reason, endE := s.err }, 16)
    else
      ({ s with hc := (if s.initE = 1 then 1 else s.hc), rel := s.acq, ph := 6,
                endR := s.reason, endE := s.err }, 16)
  else same s

def pEnded (s : S) (a : Nat) : S × Nat :=
  if s.depth = 0 ∧ s.ph = 6 then
    if a = 3 ∨ s.quit = 1 then ({ s with ended := s.ended + 1, quit := 1, ph := 7 }, 64)
    else ({ s with ended := s.ended + 1, ph := 0 }, 0)
  else same s

def pEnter (s : S) : S × Nat :=
  if s.depth = 0 ∧ (s.ph = 2 ∨ s.ph = 3 ∨ s.ph = 4 ∨ (s.ph = 1 ∧ s.begun = 1)) then ({ s with depth := 1 }, 0)
  else same s

def pLeave (s : S) : S × Nat :=
  if s.depth = 1 then ({ s with depth := 0 }, 0) else same s

def step1 (s : S) (o a : Nat) : S × Nat :=
  if s.ph = 7 then same s
  else if o ≤ 3 then pTurn s o a
  else if o = 4 then pBegin s a
  else if o = 5 then pAcquire s a
  else if o = 6 then pInitEnter s
  else if o = 7 then pGoLive s
  else if o = 8 then pStop s a
  else if o = 9 then pFail s
  else if o = 10 then pNative s a
  else if o = 11 then pSubmit s
  else if o = 12 then pFinish s
  else if o = 13 then pDetach s
  else if o = 14 then pDrain s
  else if o = 15 then pRetire s
  else if o = 16 then pCleanup s
  else if o = 17 then pEnded s a
  else if o = 18 then pEnter s
  else if o = 19 then pLeave s
  else same s

/-! ## Replay rows: fixed compositions of primitives -/

def goLive (a : Nat) : List (Nat × Nat) :=
  if a = 0 then [(7, 0)]
  else if a = 1 then [(8, 3), (9, 0)]
  else if a = 2 then [(8, 1)]
  else if a = 3 then [(11, 0), (8, 1)]
  else if a = 4 then [(11, 0), (8, 3), (9, 0)]
  else if a = 5 then [(11, 0), (7, 0)]
  else [(8, 3), (9, 0)]

def initEnter (a : Nat) : List (Nat × Nat) :=
  if a = 0 then [(6, 0)]
  else if a = 1 then [(6, 0), (8, 3), (9, 0)]
  else [(6, 0), (8, 1)]

/-- The primitives of a replay row, or none for an unknown operation. -/
def rowPrims (o : String) (a : Nat) : Option (List (Nat × Nat)) :=
  if o = "turn_wait" then some [(0, 0)]
  else if o = "turn_open" then some [(1, a)]
  else if o = "turn_close" then some [(2, 0)]
  else if o = "turn_quit" then some [(3, 0)]
  else if o = "begin" then some [(4, a)]
  else if o = "acquire" then some [(5, a)]
  else if o = "init_enter" then some (initEnter a)
  else if o = "go_live" then some (goLive a)
  else if o = "req_close" then some [(8, 1)]
  else if o = "native_close" then some (if a = 0 then [(8, 2), (10, 0)] else [(10, 1)])
  else if o = "submit" then some [(11, 0)]
  else if o = "finish" then some (if a = 0 then [(12, 0)] else [(8, 3), (9, 0), (12, 0)])
  else if o = "detach" then some [(13, 0)]
  else if o = "drain_timeout" then some [(14, 0)]
  else if o = "retire" then some [(15, 0)]
  else if o = "cleanup" then some [(16, 0)]
  else if o = "ended_reply" then some [(17, a)]
  else if o = "enter_cb" then some [(18, 0)]
  else if o = "leave_cb" then some [(19, 0)]
  else if o = "stutter" then some []
  else none

def runRow (s : S) : List (Nat × Nat) → S × Nat
  | [] => (s, 0)
  | p :: ps =>
      match step1 s p.1 p.2 with
      | (s', f) =>
          match runRow s' ps with
          | (t, g) => (t, f ||| g)

/-- Outcomes of a callback apply only if the driver actually entered it.
    In particular an early init rejection cannot stop an incomplete startup. -/
def dispatches (s : S) (o : String) : Bool :=
  if o = "init_enter" then decide (s.ph = 1 ∧ s.begun = 1 ∧ s.stopped = 0 ∧ s.acq = 5 ∧ s.initE = 0)
  else if o = "go_live" then decide (s.ph = 1 ∧ s.initE = 1 ∧ s.stopped = 0 ∧ s.up = 0)
  else if o = "finish" then decide (0 < s.out)
  else if o = "submit" then decide (s.ph = 2)
  else true

def rowStep (s : S) (o : String) (a : Nat) : S × Nat :=
  match rowPrims o a with
  | some ps => runRow s (if dispatches s o then ps else [])
  | none => (s, 0)

/-! ## The invariant -/

def Inv (s : S) : Prop :=
  s.det ≤ 1 ∧ s.initE ≤ 1 ∧ s.begun ≤ 1 ∧
  (s.ph = 1 → s.begun = 0 → s.out = 0) ∧
  s.ph ≤ 7 ∧ s.ehi ≤ 4294967295 ∧ s.elo ≤ 4294967295 ∧
  (1 ≤ s.ph → s.ph ≤ 4 → s.starts = s.retires + 1) ∧
  (s.ph = 0 ∨ 5 ≤ s.ph → s.starts = s.retires) ∧
  (s.ph = 2 → s.up = 1 ∧ s.stopped = 0) ∧
  s.reason ≤ 3 ∧ (s.stopped = 0 → s.reason = 0) ∧ (1 ≤ s.reason → s.stopped = 1) ∧
  (s.ph = 1 → s.stopped = 0) ∧
  (3 ≤ s.ph → s.ph ≤ 5 → s.stopped = 1) ∧
  (s.det = 1 → s.stopped = 1) ∧ (s.ph = 3 → s.det = 0) ∧ (s.ph = 4 ∨ s.ph = 5 → s.det = 1) ∧
  s.acq ≤ 5 ∧ s.rel ≤ s.acq ∧
  (1 ≤ s.ph → s.ph ≤ 5 → s.rel = 0) ∧ (s.ph = 0 ∨ 6 ≤ s.ph → s.rel = s.acq) ∧
  (s.initE = 1 → s.begun = 1 ∧ s.acq = 5) ∧ (s.up = 1 → s.initE = 1) ∧
  (s.begun = 0 → s.acq = 0 ∧ s.initE = 0) ∧
  s.hc ≤ 1 ∧ s.nc ≤ 1 ∧ (1 ≤ s.ph → s.ph ≤ 5 → s.hc = 0 ∧ s.nc = 0) ∧
  (s.hc = 1 → s.initE = 1) ∧ (s.nc = 1 → s.ncl = 1 ∧ 3 ≤ s.acq) ∧
  (s.ph = 0 ∨ 6 ≤ s.ph → s.hc = s.initE) ∧
  (0 < s.out → 1 ≤ s.ph ∧ s.ph ≤ 4) ∧
  s.depth ≤ 1 ∧ (s.depth = 1 → 1 ≤ s.ph ∧ s.ph ≤ 4) ∧
  (s.quit = 1 → 3 ≤ s.ph) ∧
  (s.timed = 1 → s.err = 1) ∧
  s.starts ≤ s.ehi * 4294967296 + s.elo ∧
  (s.ph = 0 ∨ s.ph = 7 → s.ended ≤ s.ehi * 4294967296 + s.elo) ∧
  (1 ≤ s.ph → s.ph ≤ 6 → s.ended + 1 ≤ s.ehi * 4294967296 + s.elo)

theorem zero_inv : Inv zero := by
  simp [Inv, zero]

theorem boundary_inv : Inv boundary := by
  simp [Inv, boundary, zero]

/-! ### Preservation by every primitive, by cases on its real branches -/

theorem inv_same (s : S) : Inv s → Inv (same s).1 := by
  intro h
  exact h

theorem inv_pQuit (s : S) (ready : s.ph = 0 ∨ s.ph = 2 ∨ s.ph = 3 ∨ s.ph = 4) : Inv s → Inv (pQuit s).1 := by
  intro h
  rcases ready with phase | phase | phase | phase <;>
    simp [pQuit, Inv, phase] at h ⊢ <;> grind

theorem inv_pOpen (s : S) (a : Nat) (idle : s.ph = 0) : Inv s → Inv (pOpen s a).1 := by
  intro h
  unfold pOpen
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pLive (s : S) (k : Nat) (live : s.ph = 2) : Inv s → Inv (pLive s k).1 := by
  intro h
  unfold pLive
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pTurn (s : S) (k a : Nat) : Inv s → Inv (pTurn s k a).1 := by
  intro h
  unfold pTurn
  repeat' split
  all_goals first
    | exact h
    | exact inv_pQuit s (by omega) h
    | exact inv_pOpen s a (by omega) h
    | exact inv_pLive s k (by omega) h

theorem inv_pBegin (s : S) (a : Nat) : Inv s → Inv (pBegin s a).1 := by
  intro h
  unfold pBegin
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pAcquire (s : S) (a : Nat) : Inv s → Inv (pAcquire s a).1 := by
  intro h
  unfold pAcquire
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pInitEnter (s : S) : Inv s → Inv (pInitEnter s).1 := by
  intro h
  unfold pInitEnter
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pGoLive (s : S) : Inv s → Inv (pGoLive s).1 := by
  intro h
  unfold pGoLive
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pStop (s : S) (a : Nat) : Inv s → Inv (pStop s a).1 := by
  intro h
  unfold pStop
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pFail (s : S) : Inv s → Inv (pFail s).1 := by
  intro h
  unfold pFail
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 46))

theorem inv_pNative (s : S) (a : Nat) : Inv s → Inv (pNative s a).1 := by
  intro h
  unfold pNative
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 46))

theorem inv_pSubmit (s : S) : Inv s → Inv (pSubmit s).1 := by
  intro h
  unfold pSubmit
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 46))

theorem inv_pFinish (s : S) : Inv s → Inv (pFinish s).1 := by
  intro h
  unfold pFinish
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pDetach (s : S) : Inv s → Inv (pDetach s).1 := by
  intro h
  unfold pDetach
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pDrain (s : S) : Inv s → Inv (pDrain s).1 := by
  intro h
  unfold pDrain
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pRetire (s : S) : Inv s → Inv (pRetire s).1 := by
  intro h
  unfold pRetire
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pCleanup (s : S) : Inv s → Inv (pCleanup s).1 := by
  intro h
  unfold pCleanup
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pEnded (s : S) (a : Nat) : Inv s → Inv (pEnded s a).1 := by
  intro h
  unfold pEnded
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

theorem inv_pEnter (s : S) : Inv s → Inv (pEnter s).1 := by
  intro h
  unfold pEnter
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 46))

theorem inv_pLeave (s : S) : Inv s → Inv (pLeave s).1 := by
  intro h
  unfold pLeave
  repeat' split
  all_goals first | exact h | (simp only [Inv] at h ⊢; grind (splits := 20))

-- Preserve both alternatives without simplifying the nested opcode tree.
theorem inv_choice {c : Prop} [Decidable c] {x y : S × Nat}
    (hx : Inv x.1) (hy : Inv y.1) : Inv (if c then x else y).1 := by
  split <;> assumption

theorem inv_step1 (s : S) (o a : Nat) : Inv s → Inv (step1 s o a).1 := by
  intro h
  unfold step1
  apply inv_choice
  · exact h
  apply inv_choice
  · exact inv_pTurn s o a h
  apply inv_choice
  · exact inv_pBegin s a h
  apply inv_choice
  · exact inv_pAcquire s a h
  apply inv_choice
  · exact inv_pInitEnter s h
  apply inv_choice
  · exact inv_pGoLive s h
  apply inv_choice
  · exact inv_pStop s a h
  apply inv_choice
  · exact inv_pFail s h
  apply inv_choice
  · exact inv_pNative s a h
  apply inv_choice
  · exact inv_pSubmit s h
  apply inv_choice
  · exact inv_pFinish s h
  apply inv_choice
  · exact inv_pDetach s h
  apply inv_choice
  · exact inv_pDrain s h
  apply inv_choice
  · exact inv_pRetire s h
  apply inv_choice
  · exact inv_pCleanup s h
  apply inv_choice
  · exact inv_pEnded s a h
  apply inv_choice
  · exact inv_pEnter s h
  apply inv_choice
  · exact inv_pLeave s h
  exact h

theorem inv_runRow (ps : List (Nat × Nat)) : ∀ s : S, Inv s → Inv (runRow s ps).1 := by
  induction ps with
  | nil =>
      intro s h
      exact h
  | cons p ps ih =>
      intro s h
      have h1 : Inv (step1 s p.1 p.2).1 := inv_step1 s p.1 p.2 h
      unfold runRow
      cases hs : step1 s p.1 p.2 with
      | mk s' f =>
          rw [hs] at h1
          dsimp only
          cases hr : runRow s' ps with
          | mk t g =>
              have h2 := ih s' h1
              rw [hr] at h2
              exact h2

theorem inv_rowStep (s : S) (o : String) (a : Nat) : Inv s → Inv (rowStep s o a).1 := by
  intro h
  unfold rowStep
  split
  · rename_i ps _
    exact inv_runRow (if dispatches s o then ps else []) s h
  · exact h

theorem early_init_has_no_effect (s : S) (a : Nat) (h : s.acq < 5) :
    rowStep s "init_enter" a = (s, 0) := by
  have h5 : s.acq ≠ 5 := by omega
  simp [rowStep, rowPrims, dispatches, h5, runRow]

theorem unsolicited_finish_has_no_effect (s : S) (a : Nat) (h : s.out = 0) :
    rowStep s "finish" a = (s, 0) := by
  simp [rowStep, rowPrims, dispatches, h, runRow]

/-! ### Reachable traces -/

/-- Reachable states: one of the two fixtures, then any number of replay rows. -/
inductive Reach : S → Prop where
  | start0 : Reach zero
  | start1 : Reach boundary
  | row (s : S) (o : String) (a : Nat) : Reach s → Reach (rowStep s o a).1

theorem reach_inv (s : S) : Reach s → Inv s := by
  intro h
  induction h with
  | start0 => exact zero_inv
  | start1 => exact boundary_inv
  | row s' o a _ ih => exact inv_rowStep s' o a ih

/-! ### Named properties -/

/-- At most one session is owned, and starts minus retirements counts it. -/
theorem owned_count (s : S) (h : Reach s) :
    (1 ≤ s.ph ∧ s.ph ≤ 4 → s.starts = s.retires + 1) ∧ (s.ph = 0 ∨ 5 ≤ s.ph → s.starts = s.retires) := by
  have i := reach_inv s h
  unfold Inv at i
  grind

/-- Live implies a successful startup and no stop. -/
theorem live_means_started (s : S) (h : Reach s) : s.ph = 2 → s.up = 1 ∧ s.stopped = 0 := by
  have i := reach_inv s h
  unfold Inv at i
  grind

/-- Quit excludes later starts: a latched quit means the session is already stopping, ended
    or done, never Idle. -/
theorem quit_excludes_idle (s : S) (h : Reach s) : s.quit = 1 → 3 ≤ s.ph := by
  have i := reach_inv s h
  unfold Inv at i
  grind

/-- A requested wait or close never raises the serial or starts anything. -/
theorem serial_in_u64 (s : S) (h : Reach s) : epochVal s ≤ U64Max := by
  have i := reach_inv s h
  unfold Inv at i
  unfold epochVal U64Max
  grind

/-- Cleanup releases exactly what was acquired: at the delivered Ended every slot is out. -/
theorem ended_released (s : S) (h : Reach s) : s.ph = 6 → s.rel = s.acq := by
  have i := reach_inv s h
  unfold Inv at i
  grind

/-- The host close pairs with init entry. -/
theorem host_close_pairs_init (s : S) (h : Reach s) : 6 ≤ s.ph → s.hc = s.initE := by
  have i := reach_inv s h
  unfold Inv at i
  grind

/-- Nothing is outstanding unless a session is owned: no release with work in flight. -/
theorem outstanding_needs_session (s : S) (h : Reach s) : 0 < s.out → 1 ≤ s.ph ∧ s.ph ≤ 4 := by
  have i := reach_inv s h
  unfold Inv at i
  grind

/-- A callback on the stack implies an owned session. -/
theorem depth_needs_session (s : S) (h : Reach s) : s.depth = 1 → 1 ≤ s.ph ∧ s.ph ≤ 4 := by
  have i := reach_inv s h
  unfold Inv at i
  grind

/-- At most one Ended per admitted attempt. -/
theorem ended_at_most_once (s : S) (h : Reach s) : 1 ≤ s.ph → s.ph ≤ 6 → s.ended + 1 ≤ epochVal s := by
  have i := reach_inv s h
  unfold Inv at i
  unfold epochVal
  grind


/-! ### Branch results -/

theorem open_reserves (s : S) (a : Nat) (h0 : s.ph = 0) (hd : s.depth = 0) (hq : s.quit = 0)
    (hx : ¬ (s.ehi = 4294967295 ∧ s.elo = 4294967295)) (ha : a ≠ 1) :
    (pTurn s 1 a).1.ph = 1 ∧ (pTurn s 1 a).1.starts = s.starts + 1 ∧
    epochVal (pTurn s 1 a).1 = epochVal s + 1 ∧ (pTurn s 1 a).2 = 1 := by
  unfold pTurn pOpen epochVal
  by_cases hl : s.elo = 4294967295
  · have hi : s.ehi ≠ 4294967295 := fun eq => hx ⟨eq, hl⟩
    simp [h0, hd, hq, hi, hl, ha]
    omega
  · simp [h0, hd, hq, hl, ha]
    omega

theorem open_refused_by_backend (s : S) (h0 : s.ph = 0) (hd : s.depth = 0) (hq : s.quit = 0)
    (hx : ¬ (s.ehi = 4294967295 ∧ s.elo = 4294967295)) :
    (pTurn s 1 1).1.ph = 6 ∧ (pTurn s 1 1).1.starts = s.starts ∧
    epochVal (pTurn s 1 1).1 = epochVal s + 1 ∧ (pTurn s 1 1).1.endE = 1 := by
  unfold pTurn pOpen epochVal
  by_cases hl : s.elo = 4294967295
  · have hi : s.ehi ≠ 4294967295 := fun eq => hx ⟨eq, hl⟩
    simp [h0, hd, hq, hi, hl]
    omega
  · simp [h0, hd, hq, hl]
    omega

theorem open_at_max_exhausts (s : S) (a : Nat) (h0 : s.ph = 0) (hd : s.depth = 0) (hq : s.quit = 0)
    (hh : s.ehi = 4294967295) (hl : s.elo = 4294967295) :
    (pTurn s 1 a).1.ph = 7 ∧ (pTurn s 1 a).1.xf = 1 ∧ (pTurn s 1 a).1.ehi = 4294967295 ∧
    (pTurn s 1 a).1.elo = 4294967295 ∧ (pTurn s 1 a).1.starts = s.starts := by
  simp [pTurn, pOpen, h0, hd, hq, hh, hl]

theorem quit_dominates_open (s : S) (a : Nat) (h : s.quit = 1) : (pTurn s 1 a).1 = s := by
  simp [pTurn, same, h]

theorem quit_from_idle_is_done (s : S) (a : Nat) (h0 : s.ph = 0) (hd : s.depth = 0) :
    (pTurn s 3 a).1.ph = 7 ∧ (pTurn s 3 a).1.quit = 1 := by
  simp [pTurn, pQuit, h0, hd]

theorem quit_from_live_stops_once (s : S) (a : Nat) (h2 : s.ph = 2) (hd : s.depth = 0) :
    (pTurn s 3 a).1.ph = 3 ∧ (pTurn s 3 a).1.quit = 1 ∧ (pTurn s 3 a).1.stopped = 1 ∧ (pTurn s 3 a).2 = 2 := by
  simp [pTurn, pQuit, h2, hd]

/-- A stop observed in the same turn (native close, hook close, failure) must not drop the
    terminal request: Quit at depth zero while Stopping latches `quit` and changes nothing else
    (phase, stop reason, failure and every counter stay as they were), with no effect bit. -/
theorem quit_in_stopping_latches (s : S) (a : Nat) (h3 : s.ph = 3) (hd : s.depth = 0) :
    (pTurn s 3 a).1 = { s with quit := 1 } ∧ (pTurn s 3 a).2 = 0 := by
  simp [pTurn, pQuit, h3, hd]

/-- Other turn decisions are still ignored while Stopping. -/
theorem stopping_ignores_nonquit_turns (s : S) (k a : Nat) (h3 : s.ph = 3) (hk : k ≠ 3) :
    (pTurn s k a).1 = s := by
  simp [pTurn, same, h3, hk]

theorem live_wait_keeps_session(s : S) (k a : Nat) (h2 : s.ph = 2) (hd : s.depth = 0) (hq : s.quit = 0)
    (hk : k = 0 ∨ k = 1) :
    (pTurn s k a).1.ph = 2 ∧ (pTurn s k a).1.starts = s.starts ∧ (pTurn s k a).1.upd = s.upd + 1 ∧
    (pTurn s k a).2 = 32 := by
  rcases hk with hk | hk
  · subst hk
    simp [pTurn, pLive, h2, hd, hq]
  · subst hk
    simp [pTurn, pLive, h2, hd, hq]

theorem live_close_requests_stop (s : S) (a : Nat) (h2 : s.ph = 2) (hd : s.depth = 0) (hq : s.quit = 0) :
    (pTurn s 2 a).1.ph = 3 ∧ (pTurn s 2 a).1.reason = 1 ∧ (pTurn s 2 a).2 = 2 := by
  simp [pTurn, pLive, h2, hd, hq]

theorem draining_ignores_open_and_close (s : S) (k a : Nat) (h4 : s.ph = 4) (hq : s.quit = 0)
    (hk : k = 0 ∨ k = 1 ∨ k = 2) : (pTurn s k a).1 = s := by
  rcases hk with hk | hk | hk
  all_goals
    subst hk
    simp [pTurn, same, h4, hq]

theorem turn_at_depth_refused (s : S) (k a : Nat) (hd : s.depth ≠ 0) : (pTurn s k a).1 = s := by
  simp [pTurn, same, hd]

theorem begin_refusal_retires (s : S) (hd : s.depth = 0) (h1 : s.ph = 1) (hb : s.begun = 0) :
    (pBegin s 1).1.ph = 6 ∧ (pBegin s 1).1.retires = s.retires + 1 ∧ (pBegin s 1).1.acq = s.acq ∧
    (pBegin s 1).1.begun = 0 := by
  simp [pBegin, hd, h1, hb]

theorem acquire_failure_stops (s : S) (h1 : s.ph = 1) (hb : s.begun = 1) (hs : s.stopped = 0)
    (hi : s.initE = 0) (hq : s.acq < 5) :
    (pAcquire s 1).1.ph = 3 ∧ (pAcquire s 1).1.reason = 3 ∧ (pAcquire s 1).1.err = 1 ∧ (pAcquire s 1).1.acq = s.acq := by
  have h5 : ¬ (5 ≤ s.acq) := by omega
  simp [pAcquire, h1, hb, hs, hi, h5]

theorem init_enter_marks_entry (s : S) (h : s.ph = 1 ∧ s.begun = 1 ∧ s.stopped = 0 ∧ s.acq = 5 ∧ s.initE = 0) :
    (pInitEnter s).1.initE = 1 ∧ (pInitEnter s).1.ph = 1 := by
  simp [pInitEnter, h.1, h.2.1, h.2.2.1, h.2.2.2.1, h.2.2.2.2]

theorem stopped_start_is_never_live (s : S) (hs : s.stopped = 1) : (pGoLive s).1 = s := by
  simp [pGoLive, same, hs]

theorem stop_reason_is_fixed (s : S) (a : Nat) (hs : s.stopped = 1) : (pStop s a).1 = s := by
  simp [pStop, same, hs]

theorem stale_event_ignored (s : S) : (pNative s 1).1 = s := by
  simp [pNative, same]

theorem native_after_detach_ignored (s : S) (a : Nat) (hd : s.det = 1) : (pNative s a).1 = s := by
  simp [pNative, same, hd]

theorem second_native_close_ignored (s : S) (a : Nat) (hn : s.ncl = 1) : (pNative s a).1 = s := by
  simp [pNative, same, hn]

theorem submission_frozen_by_stop (s : S) (hs : s.stopped = 1) : (pSubmit s).1 = s := by
  simp [pSubmit, same, hs]

theorem detach_only_when_stopping (s : S) (h : s.ph ≠ 3) : (pDetach s).1 = s := by
  simp [pDetach, same, h]

theorem detach_refused_in_callback (s : S) (h : s.depth ≠ 0) : (pDetach s).1 = s := by
  simp [pDetach, same, h]

theorem retire_blocked_by_outstanding (s : S) (h : s.out ≠ 0) : (pRetire s).1 = s := by
  simp [pRetire, same, h]

theorem retire_needs_detach (s : S) (h : s.det ≠ 1) : (pRetire s).1 = s := by
  simp [pRetire, same, h]

theorem retire_refused_in_callback (s : S) (h : s.depth ≠ 0) : (pRetire s).1 = s := by
  simp [pRetire, same, h]

theorem timeout_never_releases (s : S) : (pDrain s).1.ph = s.ph ∧ (pDrain s).1.rel = s.rel := by
  unfold pDrain
  split
  · exact ⟨rfl, rfl⟩
  · exact ⟨rfl, rfl⟩

theorem cleanup_needs_claim (s : S) (h : s.ph ≠ 5) : (pCleanup s).1 = s := by
  simp [pCleanup, same, h]

theorem cleanup_refused_in_callback (s : S) (h : s.depth ≠ 0) : (pCleanup s).1 = s := by
  simp [pCleanup, same, h]

theorem cleanup_releases_everything (s : S) (hd : s.depth = 0) (h5 : s.ph = 5) :
    (pCleanup s).1.rel = s.acq ∧ (pCleanup s).1.ph = 6 ∧ (pCleanup s).2 = 16 := by
  unfold pCleanup
  by_cases hc : 3 ≤ s.acq ∧ s.ncl = 0
  · simp [hd, h5, hc]
  · simp [hd, h5, hc]

theorem cleanup_closes_host_iff_init (s : S) (hd : s.depth = 0) (h5 : s.ph = 5) (hz : s.hc = 0) :
    ((pCleanup s).1.hc = 1 ↔ s.initE = 1) := by
  unfold pCleanup
  by_cases hc : 3 ≤ s.acq ∧ s.ncl = 0
  · by_cases hi : s.initE = 1
    · simp [hd, h5, hc, hi]
    · simp [hd, h5, hc, hi, hz]
  · by_cases hi : s.initE = 1
    · simp [hd, h5, hc, hi]
    · simp [hd, h5, hc, hi, hz]

theorem no_second_native_close (s : S) (hd : s.depth = 0) (h5 : s.ph = 5) (hn : s.ncl = 1) :
    (pCleanup s).1.nc = s.nc := by
  have hc : ¬ (3 ≤ s.acq ∧ s.ncl = 0) := by omega
  simp [pCleanup, hd, h5, hc]

theorem ended_delivered_once (s : S) (a : Nat) (hd : s.depth = 0) (h6 : s.ph = 6) :
    (pEnded s a).1.ended = s.ended + 1 := by
  unfold pEnded
  by_cases hq : a = 3 ∨ s.quit = 1
  · simp [hd, h6, hq]
  · simp [hd, h6, hq]

theorem ended_not_delivered_elsewhere (s : S) (a : Nat) (h : s.ph ≠ 6) : (pEnded s a).1 = s := by
  simp [pEnded, same, h]

theorem ended_reply_payload_ignored (s : S) (a : Nat) (hq : s.quit = 0) (ha : a ≠ 3) :
    (pEnded s a).1 = (pEnded s 0).1 := by
  unfold pEnded
  by_cases hg : s.depth = 0 ∧ s.ph = 6
  · simp [hg.1, hg.2, hq, ha]
  · simp [hg, same]

theorem ended_quit_is_terminal (s : S) (hd : s.depth = 0) (h6 : s.ph = 6) :
    (pEnded s 3).1.ph = 7 ∧ (pEnded s 3).2 = 64 := by
  simp [pEnded, hd, h6]

theorem quit_latched_ended_is_terminal (s : S) (a : Nat) (hd : s.depth = 0) (h6 : s.ph = 6) (hq : s.quit = 1) :
    (pEnded s a).1.ph = 7 := by
  simp [pEnded, hd, h6, hq]

theorem done_is_absorbing (s : S) (o a : Nat) (h : s.ph = 7) : step1 s o a = (s, 0) := by
  simp [step1, same, h]

/-! ### Conditional progress: callbacks return, the owner keeps stepping, submissions finish -/

/-- From a stopped session with no outstanding work, detach, the retirement claim, cleanup
    and the Ended follow in that order. This is the no-work case. -/
theorem progress_without_work (s : S) (h3 : s.ph = 3) (hd : s.depth = 0) (ho : s.out = 0) :
    (pCleanup (pRetire (pDetach s).1).1).1.ph = 6 := by
  simp [pDetach, pRetire, pCleanup, h3, hd, ho]
  split <;> rfl

/-- With outstanding work, finishing it enables the same claim: a completion removes one unit. -/
theorem completion_reduces_outstanding (s : S) (h4 : s.ph = 4) (ho : 0 < s.out) :
    (pFinish s).1.out + 1 = s.out := by
  simp [pFinish, h4, ho]
  omega

theorem drained_session_retires (s : S) (hd : s.depth = 0) (h4 : s.ph = 4) (hdet : s.det = 1) (ho : s.out = 0) :
    (pRetire s).1.ph = 5 := by
  simp [pRetire, hd, h4, hdet, ho]

/-! ### Constructive paths (concrete primitive sequences, checked by kernel evaluation) -/

def runPrims (s : S) : List (Nat × Nat) → S
  | [] => s
  | p :: ps =>
      match step1 s p.1 p.2 with
      | (s', _) => runPrims s' ps

/-- A rejected open, then a retry that fronts, a native close, a reopen and a terminal quit
    from the second window, in the production order of primitives. -/
def pathAll : List (Nat × Nat) :=
  [ (1, 0), (4, 0), (5, 0), (5, 0), (5, 0), (5, 0), (5, 0), (6, 0), (8, 3), (9, 0), (13, 0), (15, 0),
    (16, 0), (17, 0), (1, 0), (4, 0), (5, 0), (5, 0), (5, 0), (5, 0), (5, 0), (6, 0), (7, 0), (8, 2),
    (10, 0), (13, 0), (15, 0), (16, 0), (17, 0), (1, 0), (4, 0), (5, 0), (5, 0), (5, 0), (5, 0), (5, 0),
    (6, 0), (7, 0), (3, 0), (13, 0), (15, 0), (16, 0), (17, 0) ]

theorem path_rejected_open_ends_without_live :
    (runPrims zero (pathAll.take 14)).ph = 0 ∧ (runPrims zero (pathAll.take 14)).endE = 1 ∧
    (runPrims zero (pathAll.take 14)).up = 0 ∧ (runPrims zero (pathAll.take 14)).hc = 1 := by
  decide +kernel

theorem path_native_close_then_reopen :
    (runPrims zero (pathAll.take 29)).ph = 0 ∧ (runPrims zero (pathAll.take 29)).endR = 2 ∧
    (runPrims zero (pathAll.take 29)).starts = 2 ∧ (runPrims zero (pathAll.take 29)).ended = 2 := by
  decide +kernel

theorem path_terminal_quit_from_live :
    (runPrims zero pathAll).ph = 7 ∧ (runPrims zero pathAll).quit = 1 ∧
    (runPrims zero pathAll).starts = 3 ∧ (runPrims zero pathAll).retires = 3 ∧
    (runPrims zero pathAll).ended = 3 ∧ (runPrims zero pathAll).endR = 1 := by
  decide +kernel

/-- A live session whose native close was observed, then the same turn returns Quit: the quit
    is latched while Stopping, so after the drain the Ended is terminal (Done, not Idle) and the
    first stop reason (native close) is preserved. -/
theorem path_quit_in_stopping :
    (runPrims zero [(1, 0), (4, 0), (5, 0), (5, 0), (5, 0), (5, 0), (5, 0), (6, 0), (7, 0), (8, 2), (10, 0),
                    (3, 0), (13, 0), (15, 0), (16, 0), (17, 0)]).ph = 7 ∧
    (runPrims zero [(1, 0), (4, 0), (5, 0), (5, 0), (5, 0), (5, 0), (5, 0), (6, 0), (7, 0), (8, 2), (10, 0),
                    (3, 0), (13, 0), (15, 0), (16, 0), (17, 0)]).quit = 1 ∧
    (runPrims zero [(1, 0), (4, 0), (5, 0), (5, 0), (5, 0), (5, 0), (5, 0), (6, 0), (7, 0), (8, 2), (10, 0),
                    (3, 0), (13, 0), (15, 0), (16, 0), (17, 0)]).endR = 2 ∧
    (runPrims zero [(1, 0), (4, 0), (5, 0), (5, 0), (5, 0), (5, 0), (5, 0), (6, 0), (7, 0), (8, 2), (10, 0),
                    (3, 0), (13, 0), (15, 0), (16, 0), (17, 0)]).ended = 1 := by
  decide +kernel

/-- Idle at max - 1: one open is admitted, the next open exhausts without a wrap. -/
theorem path_serial_boundary :
    (runPrims boundary [(1, 0)]).ehi = 4294967295 ∧ (runPrims boundary [(1, 0)]).elo = 4294967295 ∧
    (runPrims boundary [(1, 0), (4, 0), (5, 1), (13, 0), (15, 0), (16, 0), (17, 0), (1, 0)]).ph = 7 ∧
    (runPrims boundary [(1, 0), (4, 0), (5, 1), (13, 0), (15, 0), (16, 0), (17, 0), (1, 0)]).xf = 1 := by
  decide +kernel

end Gekko.Resident
