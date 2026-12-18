-- One detached session. Only the serialized owner applies events.
namespace Retirement

inductive Phase where
  | waiting | releasing | done
  deriving DecidableEq

structure State where
  phase : Phase
  debt : Nat
  timed : Bool

inductive Event where
  | sample (remaining : Nat) (expired ready : Bool)
  | returned

inductive Effect where
  | hold | release | destroy
  deriving DecidableEq

def start (n : Nat) : State := ⟨.waiting, n, false⟩

def step (s : State) (e : Event) : State × Effect :=
  match s.phase, e with
  | .waiting, .sample n late ready =>
    if n > s.debt then (s, .hold)
    else if n = 0 then
      if ready then (⟨.releasing, 0, s.timed⟩, .release)
      else (⟨.waiting, 0, s.timed⟩, .hold)
    else (⟨.waiting, n, s.timed || late⟩, .hold)
  | .releasing, .returned => (⟨.done, s.debt, s.timed⟩, .destroy)
  | _, _ => (s, .hold)

def nextState (s : State) (e : Event) := (step s e).1
def effect (s : State) (e : Event) := (step s e).2

theorem release_gate (s : State) (e : Event) :
    effect s e = .release ↔ s.phase = .waiting ∧
      ∃ late, e = .sample 0 late true := by
  rcases s with ⟨p, d, t⟩
  cases p <;> cases e with
  | returned => simp [effect, step]
  | sample n l r =>
    cases n <;> cases r <;> simp [effect, step] <;> split <;> simp

theorem destroy_gate (s : State) (e : Event) :
    effect s e = .destroy ↔ s.phase = .releasing ∧ e = .returned := by
  rcases s with ⟨p, d, t⟩
  cases p <;> cases e <;> simp [effect, step] <;> (repeat' split) <;> simp

theorem expiry (d n : Nat) (t r : Bool) (hp : 0 < n) (hd : n ≤ d) :
    step ⟨.waiting, d, t⟩ (.sample n true r) =
      (⟨.waiting, n, true⟩, .hold) := by
  simp [step, Nat.not_lt.mpr hd, Nat.ne_of_gt hp]

theorem deferral (d : Nat) (t l : Bool) :
    step ⟨.waiting, d, t⟩ (.sample 0 l false) =
      (⟨.waiting, 0, t⟩, .hold) := by
  simp [step]

theorem sticky (s : State) (e : Event) (h : s.timed = true) :
    (nextState s e).timed = true := by
  rcases s with ⟨p, d, t⟩
  change t = true at h
  subst t
  cases p <;> cases e <;> simp [nextState, step] <;> (repeat' split) <;> rfl

-- Actual remaining work can fall between the acquire sample and the decision.
def Covers (s : State) (actual : Nat) : Prop :=
  actual ≤ s.debt ∧ (s.phase ≠ .waiting → s.debt = 0)

def Honest (e : Event) (actual : Nat) : Prop :=
  match e with
  | .sample n _ _ => actual ≤ n
  | .returned => True

theorem initial (n : Nat) : Covers (start n) n := by simp [Covers, start]

theorem preservation (s : State) (e : Event) (a b : Nat)
    (h : Covers s a) (dec : b ≤ a) (obs : Honest e b) :
    Covers (nextState s e) b := by
  rcases s with ⟨p, d, t⟩
  have bound : b ≤ d := Nat.le_trans dec h.1
  cases p <;> cases e <;> simp [Covers, Honest, nextState, step] at h obs ⊢ <;>
    (repeat' split) <;> simp_all <;> omega

theorem safe (s : State) (e : Event) (a b : Nat)
    (h : Covers s a) (dec : b ≤ a) (obs : Honest e b)
    (fires : effect s e ≠ .hold) : b = 0 := by
  cases he : effect s e with
  | hold => exact False.elim (fires he)
  | release =>
    obtain ⟨_, l, rfl⟩ := (release_gate s e).mp he
    exact Nat.eq_zero_of_le_zero obs
  | destroy =>
    have hp := ((destroy_gate s e).mp he).1
    have hz := h.2 (by simp [hp])
    exact Nat.eq_zero_of_le_zero (hz ▸ Nat.le_trans dec h.1 : b ≤ 0)

-- A ghost ledger counts emitted effects, including on malformed event streams.
def Ledger (s : State) (r k : Nat) : Prop :=
  match s.phase with
  | .waiting => r = 0 ∧ k = 0
  | .releasing => r = 1 ∧ k = 0
  | .done => r = 1 ∧ k = 1

def hit (x y : Effect) : Nat := if x = y then 1 else 0

theorem account (s : State) (e : Event) (r k : Nat) (h : Ledger s r k) :
    Ledger (nextState s e) (r + hit (effect s e) .release)
      (k + hit (effect s e) .destroy) := by
  rcases s with ⟨p, d, t⟩
  cases p <;> cases e <;> simp [Ledger, nextState, effect, step] at h ⊢ <;>
    (repeat' split) <;> simp_all [hit]

def run (s : State) (es : List Event) := es.foldl nextState s

def count (x : Effect) (s : State) : List Event → Nat
  | [] => 0
  | e :: es => hit (effect s e) x + count x (nextState s e) es

theorem history (es : List Event) (s : State) (r k : Nat) (h : Ledger s r k) :
    Ledger (run s es) (r + count .release s es) (k + count .destroy s es) := by
  induction es generalizing s r k with
  | nil => exact h
  | cons e es ih =>
    simpa [run, count, Nat.add_assoc] using ih _ _ _ (account s e r k h)

theorem once (n : Nat) (es : List Event) :
    count .destroy (start n) es ≤ count .release (start n) es ∧
    count .release (start n) es ≤ 1 := by
  have h := history es (start n) 0 0 (by simp [Ledger, start])
  unfold Ledger at h
  split at h <;> omega

theorem terminal (s : State) (e : Event) (h : s.phase = .done) :
    step s e = (s, .hold) := by simp [step, h]

-- Fair suffix: owner observes completion and consent, dependent release returns.
-- Any finite delays, errors, expiries or deferrals can precede this suffix.
theorem discharge (s : State) (l : Bool) :
    (nextState (nextState s (.sample 0 l true)) .returned).phase = .done := by
  rcases s with ⟨p, d, t⟩
  cases p <;> simp [nextState, step]

theorem conditional_liveness (n : Nat) (xs : List Event) (l : Bool) :
    (run (start n) (xs ++ [.sample 0 l true, .returned])).phase = .done := by
  simp only [run, List.foldl_append, List.foldl_cons, List.foldl_nil]
  exact discharge _ l

end Retirement

namespace Retirement

theorem stale (d n : Nat) (t l r : Bool) (h : d < n) :
    step ⟨.waiting, d, t⟩ (.sample n l r) =
      (⟨.waiting, d, t⟩, .hold) := by simp [step, h]

-- The caller supplies a nonnegative elapsed duration and remaining sleep slots.
def delay (budget elapsed slots : Nat) : Nat :=
  if slots = 0 then 0 else min 1000000 (budget - elapsed)

theorem bounded_delay (budget elapsed slots : Nat) :
    delay budget elapsed slots ≤ 1000000 ∧
    delay budget elapsed slots ≤ budget - elapsed ∧
    (elapsed ≥ budget ∨ slots = 0 → delay budget elapsed slots = 0) := by
  unfold delay
  split <;> omega

-- Scalar output for differential checks. Inputs are generated independently
-- of Odin. The four columns are phase, debt, timeout and effect.
def vector (p d t op n late ready : Nat) : List Nat :=
  let phase : Phase := if p = 0 then .waiting else if p = 1 then .releasing else .done
  let e : Event := if op = 0 then .sample n (late == 1) (ready == 1) else .returned
  let (s, f) := step ⟨phase, d, t == 1⟩ e
  let ph := match s.phase with
    | .waiting => 0
    | .releasing => 1
    | .done => 2
  let fx := match f with
    | .hold => 0
    | .release => 1
    | .destroy => 2
  [ph, s.debt, if s.timed then 1 else 0, fx]

end Retirement
