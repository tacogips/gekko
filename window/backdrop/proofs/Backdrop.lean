namespace Backdrop

inductive Surface where
  | solid | transparent | blurred
  deriving DecidableEq, Repr

inductive Reason where
  | normal | reduced | unsupported
  deriving DecidableEq, Repr

open Surface Reason

def resolve (s : Surface) (reduce support : Bool) : Surface × Reason :=
  match s with
  | solid => (solid, normal)
  | transparent => if reduce then (solid, reduced) else (transparent, normal)
  | blurred => if reduce then (solid, reduced) else
      if support then (blurred, normal) else (solid, unsupported)

def chrome (wanted : Bool) (r : Reason) : Bool :=
  if r = normal then wanted else false

theorem accessible (s : Surface) (support : Bool) :
    (resolve s true support).1 = solid := by
  cases s <;> rfl

theorem effect_iff (s : Surface) (reduce support : Bool) :
    (resolve s reduce support).1 = blurred ↔
    s = blurred ∧ reduce = false ∧ support = true := by
  cases s <;> cases reduce <;> cases support <;> decide

theorem fallback (s : Surface) (reduce support wanted : Bool)
    (h : (resolve s reduce support).2 ≠ normal) :
    (resolve s reduce support).1 = solid ∧
    chrome wanted (resolve s reduce support).2 = false := by
  cases s <;> cases reduce <;> cases support <;> cases wanted <;>
    simp [resolve, chrome] at *

def refresh (p : Surface × Reason) (reduce : Bool) : Surface × Reason :=
  if reduce && p.1 != solid then (solid, reduced) else p

theorem sticky (p : Surface × Reason) (b : Bool) :
    refresh (refresh p true) b = refresh p true := by
  rcases p with ⟨s, r⟩
  cases s <;> cases b <;> rfl

theorem refreshSafe (s : Surface) (support : Bool) :
    (refresh (resolve s false support) true).1 = solid := by
  cases s <;> cases support <;> rfl

-- Each node is a successful +1 or an installed hierarchy edge.
-- A failure leaves the previous stack intact. Head is newest.
inductive Token where
  | win | metal | root | effect | effectParent | metalParent | content
  deriving DecidableEq, Repr

open Token

def setup (s : Surface) : List Token :=
  match s with
  | solid => [win, metal, content]
  | transparent => [win, metal, root, metalParent, content]
  | blurred => [win, metal, root, effect, effectParent, metalParent, content]

-- A full prefix includes setContentView but does not certify tracking
-- or window delegate installation. Only the final slot success commits.
def snapshot (p : Surface × Reason) (heldCount : Nat) (delegatesOK : Bool) :
    Option (Surface × Reason) :=
  if heldCount = (setup p.1).length ∧ delegatesOK = true then some p else none

theorem published_iff (p : Surface × Reason) (n : Nat) (ok : Bool) :
    snapshot p n ok = some p ↔ n = (setup p.1).length ∧ ok = true := by
  unfold snapshot
  split
  · rename_i h
    exact ⟨fun _ => h, fun _ => rfl⟩
  · rename_i h
    constructor
    · intro he
      cases he
    · intro hc
      exact False.elim (h hc)

theorem trackingFailure (p : Surface × Reason) :
    snapshot p (setup p.1).length false = none := by
  simp [snapshot]

def acquire : List Token → List Token → List Token
  | [], held => held
  | t :: ts, held => acquire ts (t :: held)

-- Emits one disconnect/release per pop, returning the residual stack.
def unwind : List Token → List Token × List Token
  | [] => ([], [])
  | t :: ts =>
    let rest := unwind ts
    (t :: rest.1, rest.2)

theorem acquired (xs held : List Token) :
    acquire xs held = xs.reverse ++ held := by
  induction xs generalizing held with
  | nil => simp [acquire]
  | cons t ts ih => simp [acquire, ih, List.reverse_cons]

theorem popped (held : List Token) : unwind held = (held, []) := by
  induction held with
  | nil => rfl
  | cons t ts ih => simp [unwind, ih]

def closeAt (s : Surface) (n : Nat) :=
  unwind (acquire ((setup s).take n) [])

theorem balanced (s : Surface) (n : Nat) :
    closeAt s n = (((setup s).take n).reverse, []) := by
  simp [closeAt, popped, acquired]

theorem onceOnly (s : Surface) (n : Nat) :
    (closeAt s n).1.Nodup := by
  have h : (setup s).reverse.Nodup := by cases s <;> decide
  rw [balanced]
  exact List.Nodup.sublist (List.take_sublist n (setup s)).reverse h

-- Publication of a solid fallback cannot change which objects must be
-- released. A fully installed plan releases the effect exactly when
-- supported blur was admitted, even after a later accessibility change.
def releaseInstalled (s : Surface) (reduce support : Bool) :=
  let plan := setup (resolve s reduce support).1
  (closeAt (resolve s reduce support).1 plan.length).1

theorem releaseEffect (s : Surface) (reduce support : Bool) :
    effect ∈ releaseInstalled s reduce support ↔
    s = blurred ∧ reduce = false ∧ support = true := by
  rw [← effect_iff]
  unfold releaseInstalled
  generalize (resolve s reduce support).1 = m
  cases m <;> decide

theorem repeatClose (s : Surface) (n : Nat) :
    unwind (closeAt s n).2 = ([], []) := by
  simp [balanced, unwind]

theorem reuse (s next : Surface) (n : Nat) :
    acquire (setup next) (closeAt s n).2 = (setup next).reverse := by
  simp [balanced, acquired]

-- Straight channel c and alpha a in units of d. The clear numerator
-- lives over d². Source-over alpha lives over d² as well.
def premul (c a : Nat) := c * a
def over (d src dst : Nat) := src * d + (d - src) * dst

theorem clearBound (d c a : Nat) (hc : c ≤ d) (ha : a ≤ d) :
    premul c a ≤ d * a ∧ d * a ≤ d * d :=
  ⟨Nat.mul_le_mul_right a hc, Nat.mul_le_mul_left d ha⟩

theorem full (d a : Nat) (ha : a ≤ d) : over d a d = d * d := by
  unfold over
  rw [← Nat.add_mul, Nat.add_sub_of_le ha]

theorem overBound (d a b : Nat) (ha : a ≤ d) (hb : b ≤ d) :
    a * d ≤ over d a b ∧ over d a b ≤ d * d := by
  constructor
  · exact Nat.le_add_right _ _
  · calc
      over d a b ≤ over d a d :=
        Nat.add_le_add_left (Nat.mul_le_mul_left (d - a) hb) _
      _ = d * d := full d a ha

-- RGB numerator over d³, compared with alpha in the same units.
def channel (d c a k b : Nat) := premul c a * d + (d - a) * premul k b

theorem channelBound (d c a k b : Nat) (hc : c ≤ d) (hk : k ≤ d) :
    channel d c a k b ≤ over d a b * d := by
  unfold channel over premul
  rw [Nat.add_mul, Nat.mul_assoc (d - a) b d]
  exact Nat.add_le_add
    (Nat.mul_le_mul_right d (by rw [Nat.mul_comm c a]; exact Nat.mul_le_mul_left a hc))
    (Nat.mul_le_mul_left (d - a) (by rw [Nat.mul_comm k b]; exact Nat.mul_le_mul_left b hk))

theorem foreground (d b : Nat) : over d d b = d * d := by
  simp [over]

def byte (num den : Nat) := (255 * num + den / 2) / den

theorem byteBound (num den : Nat) (hd : 0 < den) (hn : num ≤ den) :
    byte num den < 256 := by
  apply (Nat.div_lt_iff_lt_mul hd).2
  omega

end Backdrop
