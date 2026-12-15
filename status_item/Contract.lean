/-
  Contract of the status item registry (status_item/design.md, "Proof correspondence").
  Independent definitions on natural numbers, lists and Booleans of the decisions that
  status_item/state implements: publication and serials, slot choice, action routing,
  the bounded FIFO, overflow acknowledgement, icon sizes, separator normalization and the
  reentrancy guards. Pure: no IO. Nothing is admitted and no axiom is added.

  Scope. The theorems below are universal statements about THESE definitions. They are
  connected to the production code only by the sampled differential comparison of
  status_item/Eval.lean against status_item/oracle (an Odin driver of the production
  decisions). They say nothing about native ownership, AppKit or the operating system;
  those are tested in Odin.
-/
namespace Gekko.StatusItem

/-- Local conditional rewrites (the library names are deprecated in this toolchain). -/
theorem mite_pos {α : Type} {c : Prop} [Decidable c] {a b : α} (h : c) :
    (if c then a else b) = a := by simp [h]

theorem mite_neg {α : Type} {c : Prop} [Decidable c] {a b : α} (h : ¬ c) :
    (if c then a else b) = b := by simp [h]

def U64Max : Nat := 18446744073709551615
def MaxEvents : Nat := 32
def MaxRows : Nat := 128
def MaxSections : Nat := 16
def MaxDim : Nat := 512

/-! ## Publication, serials and reuse -/

structure Slot where
  live : Bool
  lifetime : Nat
  serial : Nat
  revision : Nat
  queue : List Nat
  overflow : Bool

/-- A successful update: the serial advances, the lifetime is kept, queue and overflow clear. -/
def publish (s : Slot) : Slot :=
  { s with serial := s.serial + 1, revision := s.serial + 1, queue := [], overflow := false }

def updateGate (s : Slot) (specOk : Bool) : Bool :=
  s.live && decide (s.serial < U64Max) && specOk

def tryUpdate (s : Slot) (specOk : Bool) : Slot :=
  if updateGate s specOk then publish s else s

theorem publish_serial_gt (s : Slot) : s.serial < (publish s).serial := by
  show s.serial < s.serial + 1
  exact Nat.lt_succ_self _

theorem publish_revision (s : Slot) : (publish s).revision = (publish s).serial := rfl

theorem publish_lifetime (s : Slot) : (publish s).lifetime = s.lifetime := rfl

theorem publish_clears (s : Slot) : (publish s).queue = [] ∧ (publish s).overflow = false :=
  ⟨rfl, rfl⟩

theorem publish_in_u64 (s : Slot) (h : s.serial < U64Max) : (publish s).serial ≤ U64Max := by
  show s.serial + 1 ≤ U64Max
  exact Nat.succ_le_of_lt h

theorem updateGate_iff (s : Slot) (specOk : Bool) :
    updateGate s specOk = true ↔ (s.live = true ∧ s.serial < U64Max ∧ specOk = true) := by
  simp [updateGate, and_assoc]

/-- A rejected replacement is the identity on the whole slot, FIFO and overflow included. -/
theorem reject_identity (s : Slot) (specOk : Bool) (h : updateGate s specOk = false) :
    tryUpdate s specOk = s := by
  simp [tryUpdate, h]

/-- At U64_MAX a selected live slot cannot update. -/
theorem exhausted_cannot_update (s : Slot) (specOk : Bool) (h : s.serial = U64Max) :
    tryUpdate s specOk = s := by
  apply reject_identity
  simp [updateGate, h]

def attachLifetime (serial : Nat) : Nat := serial + 1

/-- Detach followed by attach: the old token is excluded because the lifetime is fresh. -/
theorem reuse_excludes_old (s : Slot) (h : s.lifetime ≤ s.serial) :
    s.lifetime < attachLifetime s.serial := by
  unfold attachLifetime
  omega

/-! ## Slot choice: lowest vacant slot with a spare serial -/

def choose : List (Bool × Nat) → Nat → Option Nat
  | [], _ => none
  | (live, serial) :: rest, i =>
      if (!live && decide (serial < U64Max)) = true then some i else choose rest (i + 1)

/-- 0 ok, 3 capacity (every slot live), 4 serial exhausted (every vacancy exhausted). -/
def chooseCode (slots : List (Bool × Nat)) : Nat :=
  match choose slots 0 with
  | some _ => 0
  | none => if slots.all (fun p => p.1) = true then 3 else 4

theorem choose_all_live : ∀ (l : List (Bool × Nat)) (i : Nat),
    (∀ p ∈ l, p.1 = true) → choose l i = none
  | [], _, _ => rfl
  | (live, serial) :: rest, i, h => by
      have hl : live = true := h (live, serial) (by simp)
      have ih := choose_all_live rest (i + 1) (fun p hp => h p (by simp [hp]))
      simp [choose, hl, ih]

/-- Full occupancy is reported as Capacity, never as exhaustion. -/
theorem chooseCode_full (l : List (Bool × Nat)) (h : ∀ p ∈ l, p.1 = true) : chooseCode l = 3 := by
  have hall : l.all (fun p => p.1) = true := List.all_eq_true.mpr h
  unfold chooseCode
  rw [choose_all_live l 0 h]
  simp [hall]

theorem choose_first_vacant (rest : List (Bool × Nat)) (i s : Nat) (h : s < U64Max) :
    choose ((false, s) :: rest) i = some i := by
  simp [choose, h]

theorem choose_skips_exhausted (rest : List (Bool × Nat)) (i : Nat) :
    choose ((false, U64Max) :: rest) i = choose rest (i + 1) := by
  simp [choose]

/-- When no vacancy has a spare serial, no slot is chosen at any starting index. -/
theorem choose_exhausted_none : ∀ (l : List (Bool × Nat)) (i : Nat),
    (∀ p ∈ l, p.1 = false → p.2 = U64Max) → choose l i = none
  | [], _, _ => rfl
  | (live, serial) :: rest, i, h => by
      have ih := choose_exhausted_none rest (i + 1) (fun p hp => h p (List.mem_cons_of_mem _ hp))
      have hx := h (live, serial) (by simp)
      cases live with
      | true => simp [choose, ih]
      | false =>
          have hs : serial = U64Max := hx rfl
          simp [choose, hs, ih]

/-- Universal: at least one vacancy and every vacancy exhausted gives code 4 (rejected
    unchanged), whatever the number and position of the live slots. -/
theorem chooseCode_exhausted (l : List (Bool × Nat)) (hex : ∃ p ∈ l, p.1 = false)
    (hall : ∀ p ∈ l, p.1 = false → p.2 = U64Max) : chooseCode l = 4 := by
  have hn := choose_exhausted_none l 0 hall
  have hnot : ¬ (l.all (fun p => p.1) = true) := by
    intro hall'
    obtain ⟨p, hp, hf⟩ := hex
    have h1 := List.all_eq_true.mp hall' p hp
    simp [hf] at h1
  unfold chooseCode
  rw [hn]
  simp [hnot]

theorem exhausted_vacancy_rejects : chooseCode [(false, U64Max), (true, 0)] = 4 := by
  decide

theorem mixed_vacancies_skip : choose [(false, U64Max), (false, 3)] 0 = some 1 := by
  decide

/-! ## Action routing -/

/-- Argument order: mutation, action (the guards that refuse a native action), live,
    lifetime equal, revision equal, receiver is the current target, sender bound to a row,
    row is an action, id nonzero, enabled, queue full. Codes: 0 busy, 1 stale, 2 foreign,
    3 invalid row, 4 disabled, 5 full, 6 accepted. -/
def sendCode (m a l t r v f i z e u : Bool) : Nat :=
  if (m || a) = true then 0
  else if (!(l && t && r)) = true then 1
  else if (!(v && f)) = true then 2
  else if (!(i && z)) = true then 3
  else if (!e) = true then 4
  else if u = true then 5
  else 6

theorem send_busy_first (m a l t r v f i z e u : Bool) (h : (m || a) = true) :
    sendCode m a l t r v f i z e u = 0 := by
  cases m <;> cases a <;> simp_all [sendCode]

/-- Accepted exactly when no guard is set, the token matches, the sender is bound to an
    enabled action row with a nonzero id, and room remains. -/
theorem send_accepted_iff (m a l t r v f i z e u : Bool) :
    sendCode m a l t r v f i z e u = 6 ↔
      (m = false ∧ a = false ∧ l = true ∧ t = true ∧ r = true ∧ v = true ∧ f = true ∧
        i = true ∧ z = true ∧ e = true ∧ u = false) := by
  cases m <;> cases a <;> cases l <;> cases t <;> cases r <;> cases v <;> cases f <;>
    cases i <;> cases z <;> cases e <;> cases u <;> decide

theorem send_stale_before_foreign (m a l t r v f i z e u : Bool)
    (hb : (m || a) = false) (hs : (l && t && r) = false) : sendCode m a l t r v f i z e u = 1 := by
  cases m <;> cases a <;> cases l <;> cases t <;> cases r <;> simp_all [sendCode]

theorem send_full_only_when_valid (m a l t r v f i z e : Bool) :
    sendCode m a l t r v f i z e true = 5 →
      (m = false ∧ a = false ∧ l = true ∧ t = true ∧ r = true ∧ v = true ∧ f = true ∧
        i = true ∧ z = true ∧ e = true) := by
  cases m <;> cases a <;> cases l <;> cases t <;> cases r <;> cases v <;> cases f <;>
    cases i <;> cases z <;> cases e <;> decide

/-- Queue and overflow after a send with the given code. -/
def sendStep (code id : Nat) (q : List Nat) (ovf : Bool) : List Nat × Bool :=
  if code = 6 then (q ++ [id], ovf) else if code = 5 then (q, true) else (q, ovf)

theorem send_accept_appends (id : Nat) (q : List Nat) (ovf : Bool) :
    sendStep 6 id q ovf = (q ++ [id], ovf) := by
  simp [sendStep]

/-- A full valid send changes only the overflow bit. -/
theorem send_full_sets_only_overflow (id : Nat) (q : List Nat) (ovf : Bool) :
    sendStep 5 id q ovf = (q, true) := by
  simp [sendStep]

/-- Busy, stale, foreign, invalid-row and disabled sends preserve FIFO and overflow. -/
theorem send_rejected_preserves (code id : Nat) (q : List Nat) (ovf : Bool) (h : code ≤ 4) :
    sendStep code id q ovf = (q, ovf) := by
  have h6 : code ≠ 6 := by omega
  have h5 : code ≠ 5 := by omega
  simp [sendStep, h6, h5]

theorem accepted_bounded (q : List Nat) (id : Nat) (h : q.length < MaxEvents) :
    (q ++ [id]).length ≤ MaxEvents := by
  simp [MaxEvents] at h ⊢
  omega

/-! ## FIFO and overflow acknowledgement -/

def pop : List Nat → Option Nat × List Nat
  | [] => (none, [])
  | x :: xs => (some x, xs)

theorem pop_head (x : Nat) (xs : List Nat) : pop (x :: xs) = (some x, xs) := rfl

theorem pop_empty : pop [] = (none, []) := rfl

theorem pop_shrinks (q : List Nat) : (pop q).2.length ≤ q.length := by
  cases q <;> simp [pop]

/-- take_overflow on a slot. `busy` is the Observe guard (mutation or action in progress).
    Codes follow status_item/oracle: 0 ok, 1 invalid handle, 6 busy. Result: code, returned
    bit, slot after. Only a busy-free valid call returns the prior bit and clears it. -/
def takeSlot (busy valid : Bool) (s : Slot) : Nat × Bool × Slot :=
  if busy = true then (6, false, s)
  else if valid = true then (0, s.overflow, { s with overflow := false })
  else (1, false, s)

theorem take_returns_prior_and_clears (s : Slot) :
    takeSlot false true s = (0, s.overflow, { s with overflow := false }) := by
  simp [takeSlot]

theorem take_invalid_preserves (s : Slot) : takeSlot false false s = (1, false, s) := by
  simp [takeSlot]

theorem take_busy_preserves (valid : Bool) (s : Slot) : takeSlot true valid s = (6, false, s) := by
  simp [takeSlot]

/-- Whatever the guards and handle, the FIFO and serials are never touched. -/
theorem take_keeps_fifo (b v : Bool) (s : Slot) :
    (takeSlot b v s).2.2.queue = s.queue ∧ (takeSlot b v s).2.2.serial = s.serial ∧
    (takeSlot b v s).2.2.lifetime = s.lifetime := by
  cases b <;> cases v <;> simp [takeSlot]

/-! ## Icons -/

abbrev iconSpec (w h len : Nat) : Prop :=
  (w = 0 ∧ h = 0 ∧ len = 0) ∨ (1 ≤ w ∧ w ≤ MaxDim ∧ 1 ≤ h ∧ h ≤ MaxDim ∧ len = w * h * 4)

def iconOk (w h len : Nat) : Bool := decide (iconSpec w h len)

theorem iconOk_iff (w h len : Nat) : iconOk w h len = true ↔ iconSpec w h len := by
  unfold iconOk
  exact decide_eq_true_iff

/-- An accepted icon has exactly the packed length, bounded by 512 × 512 × 4. -/
theorem icon_bounded (w h len : Nat) (hs : iconSpec w h len) : len ≤ 1048576 := by
  rcases hs with ⟨_, _, _⟩ | ⟨_, h2, _, h4, h5⟩
  · omega
  · subst h5
    have hm : w * h * 4 ≤ MaxDim * MaxDim * 4 :=
      Nat.mul_le_mul (Nat.mul_le_mul h2 h4) (Nat.le_refl 4)
    exact Nat.le_trans hm (by decide)

theorem icon_present_exact (w h len : Nat) (hs : iconSpec w h len) (hp : 1 ≤ w) : len = w * h * 4 := by
  rcases hs with ⟨_, _, _⟩ | ⟨_, _, _, _, h5⟩
  · omega
  · exact h5

/-- Every byte offset `y * (w * 4) + x` of an accepted nonempty icon lies inside the buffer. -/
theorem icon_offset_bounded (w h len x y : Nat) (hs : iconSpec w h len) (hp : 1 ≤ w)
    (hy : y < h) (hx : x < w * 4) : y * (w * 4) + x < len := by
  have hl := icon_present_exact w h len hs hp
  rw [hl]
  have h1 : (y + 1) * (w * 4) ≤ h * (w * 4) := Nat.mul_le_mul_right (w * 4) (Nat.succ_le_of_lt hy)
  have h2 : (y + 1) * (w * 4) = y * (w * 4) + w * 4 := by rw [Nat.add_mul, Nat.one_mul]
  have h3 : w * h * 4 = h * (w * 4) := by
    rw [Nat.mul_assoc]
    exact Nat.mul_left_comm w h 4
  omega

/-! ## Separator normalization -/

structure R where
  kind : Nat
  id : Nat
  en : Bool
  ck : Bool
  title : Bool

def sepRow : R := ⟨1, 0, false, false, false⟩

/-- One row of a section. `prevSep` is true at the start, so a leading separator is rejected
    exactly like a consecutive one. `seen` holds the action ids so far (uniqueness across
    sections). -/
def rowOk (seen : List Nat) (prevSep : Bool) (r : R) : Option (List Nat × Bool) :=
  if r.kind = 0 then
    if r.id ≠ 0 ∧ r.title = true ∧ r.id ∉ seen then some (seen ++ [r.id], false) else none
  else if r.kind = 1 then
    if r.id = 0 ∧ r.title = false ∧ r.en = false ∧ r.ck = false ∧ prevSep = false then
      some (seen, true)
    else none
  else none

def goRows (seen : List Nat) (prevSep : Bool) : List R → Option (List Nat × Bool)
  | [] => some (seen, prevSep)
  | r :: rest =>
      match rowOk seen prevSep r with
      | none => none
      | some (s, p) => goRows s p rest

def sectionOk (seen : List Nat) (rows : List R) : Option (List Nat) :=
  if (rows.isEmpty || decide (MaxRows < rows.length)) = true then none
  else
    match goRows seen true rows with
    | some (s, false) => some s
    | _ => none

def allOk (seen : List Nat) : List (List R) → Bool
  | [] => true
  | s :: rest =>
      match sectionOk seen s with
      | none => false
      | some seen' => allOk seen' rest

def flatten : List (List R) → List R
  | [] => []
  | [s] => s
  | s :: rest => s ++ [sepRow] ++ flatten rest

def normalize (secs : List (List R)) : Option (List R) :=
  if MaxSections < secs.length then none
  else if allOk [] secs = false then none
  else if MaxRows < (flatten secs).length then none
  else some (flatten secs)

theorem zero_sections_empty : normalize [] = some [] := by
  rfl

theorem empty_section_rejected (seen : List Nat) : sectionOk seen [] = none := by
  simp [sectionOk]

theorem separator_after_separator_rejected (seen : List Nat) (r : R) (h : r.kind = 1) :
    rowOk seen true r = none := by
  simp [rowOk, h]

theorem trailing_separator_rejected (seen : List Nat) (rows : List R) (s : List Nat)
    (h : goRows seen true rows = some (s, true)) : sectionOk seen rows = none := by
  unfold sectionOk
  split
  · rfl
  · simp [h]

theorem one_section_is_itself (s : List R) : flatten [s] = s := rfl

/-! ### Universal normalization theorems

  `Good prev rows`: scanning `rows` after a previous row whose separator status is `prev`
  never meets a separator directly after a separator (or after the start, when `prev` is
  true). `endSep prev rows` is the separator status after the last row. `actionIds` lists
  the action ids in order. -/

def actionIds (rs : List R) : List Nat := (rs.filter (fun r => r.kind == 0)).map (fun r => r.id)

/-- Unique and nonzero. -/
def Fresh (l : List Nat) : Prop := l.Nodup ∧ ∀ x ∈ l, x ≠ 0

def Good : Bool → List R → Prop
  | _, [] => True
  | prev, r :: rest => (r.kind = 1 → prev = false) ∧ Good (r.kind == 1) rest

def endSep : Bool → List R → Bool
  | p, [] => p
  | _, r :: rest => endSep (r.kind == 1) rest

theorem endSep_append (p : Bool) (a b : List R) : endSep p (a ++ b) = endSep (endSep p a) b := by
  induction a generalizing p with
  | nil => rfl
  | cons r rest ih => exact ih _

theorem Good_append (p : Bool) (a b : List R) :
    Good p (a ++ b) ↔ Good p a ∧ Good (endSep p a) b := by
  induction a generalizing p with
  | nil => simp [Good, endSep]
  | cons r rest ih => simp only [List.cons_append, Good, endSep, ih, and_assoc]

theorem actionIds_cons_action (r : R) (rest : List R) (h : r.kind = 0) :
    actionIds (r :: rest) = r.id :: actionIds rest := by
  simp [actionIds, h]

theorem actionIds_cons_other (r : R) (rest : List R) (h : r.kind ≠ 0) :
    actionIds (r :: rest) = actionIds rest := by
  simp [actionIds, h]

theorem actionIds_append (a b : List R) : actionIds (a ++ b) = actionIds a ++ actionIds b := by
  simp [actionIds, List.filter_append, List.map_append]

theorem actionIds_sep : actionIds [sepRow] = [] := by
  simp [actionIds, sepRow]

theorem nodup_snoc : ∀ (l : List Nat) (x : Nat), l.Nodup → x ∉ l → (l ++ [x]).Nodup := by
  intro l x
  induction l with
  | nil => intro _ _; simp [List.nodup_cons]
  | cons y ys ih =>
      intro hu hx
      rw [List.nodup_cons] at hu
      rw [List.cons_append, List.nodup_cons]
      refine ⟨?_, ih hu.2 (fun h => hx (List.mem_cons_of_mem y h))⟩
      intro h
      rcases List.mem_append.mp h with h | h
      · exact hu.1 h
      · have hyx : y = x := List.mem_singleton.mp h
        exact hx (by simp [hyx])

theorem fresh_snoc (seen : List Nat) (x : Nat) (hf : Fresh seen) (hx : x ≠ 0) (hn : x ∉ seen) :
    Fresh (seen ++ [x]) := by
  refine ⟨nodup_snoc seen x hf.1 hn, ?_⟩
  intro y hy
  rcases List.mem_append.mp hy with hy | hy
  · exact hf.2 y hy
  · have hyx : y = x := List.mem_singleton.mp hy
    rw [hyx]
    exact hx

theorem ite_t {α : Type} {c : Prop} [Decidable c] (h : c) (a b : α) : (if c then a else b) = a := by
  simp [h]

theorem ite_f {α : Type} {c : Prop} [Decidable c] (h : ¬ c) (a b : α) : (if c then a else b) = b := by
  simp [h]

theorem rowOk_spec (seen : List Nat) (prev : Bool) (r : R) (s : List Nat) (p : Bool)
    (h : rowOk seen prev r = some (s, p)) :
    (r.kind = 0 ∧ r.id ≠ 0 ∧ r.id ∉ seen ∧ s = seen ++ [r.id] ∧ p = false) ∨
    (r.kind = 1 ∧ prev = false ∧ s = seen ∧ p = true) := by
  unfold rowOk at h
  by_cases h0 : r.kind = 0
  · left
    rw [ite_t h0] at h
    by_cases hc : r.id ≠ 0 ∧ r.title = true ∧ r.id ∉ seen
    · rw [ite_t hc] at h
      have hh : (seen ++ [r.id], false) = (s, p) := Option.some.inj h
      have hs : seen ++ [r.id] = s := congrArg Prod.fst hh
      have hp : false = p := congrArg Prod.snd hh
      exact ⟨h0, hc.1, hc.2.2, hs.symm, hp.symm⟩
    · rw [ite_f hc] at h
      simp at h
  · by_cases h1 : r.kind = 1
    · right
      rw [ite_f h0, ite_t h1] at h
      by_cases hc : r.id = 0 ∧ r.title = false ∧ r.en = false ∧ r.ck = false ∧ prev = false
      · rw [ite_t hc] at h
        have hh : (seen, true) = (s, p) := Option.some.inj h
        have hs : seen = s := congrArg Prod.fst hh
        have hp : true = p := congrArg Prod.snd hh
        exact ⟨h1, hc.2.2.2.2, hs.symm, hp.symm⟩
      · rw [ite_f hc] at h
        simp at h
    · rw [ite_f h0, ite_f h1] at h
      simp at h

theorem goRows_spec : ∀ (rows : List R) (seen : List Nat) (prev : Bool) (s : List Nat) (p : Bool),
    goRows seen prev rows = some (s, p) → Fresh seen →
    Good prev rows ∧ p = endSep prev rows ∧ s = seen ++ actionIds rows ∧ Fresh s ∧
      (∀ r ∈ rows, r.kind = 0 ∨ r.kind = 1)
  | [], seen, prev, s, p, h, hf => by
      have hh : (seen, prev) = (s, p) := Option.some.inj h
      have hs : seen = s := congrArg Prod.fst hh
      have hp : prev = p := congrArg Prod.snd hh
      subst hs
      subst hp
      refine ⟨trivial, rfl, ?_, hf, ?_⟩
      · simp [actionIds]
      · intro r hr
        simp at hr
  | r :: rest, seen, prev, s, p, h, hf => by
      cases hr : rowOk seen prev r with
      | none =>
          simp [goRows, hr] at h
      | some sp =>
          obtain ⟨s', p'⟩ := sp
          have h2 : goRows s' p' rest = some (s, p) := by simpa [goRows, hr] using h
          rcases rowOk_spec seen prev r s' p' hr with ⟨hk, hz, hn, hs', hp'⟩ | ⟨hk, hpv, hs', hp'⟩
          · subst hs'
            subst hp'
            have hfs' : Fresh (seen ++ [r.id]) := fresh_snoc seen r.id hf hz hn
            obtain ⟨hG, hE, hS, hF, hK⟩ := goRows_spec rest (seen ++ [r.id]) false s p h2 hfs'
            have hk1 : (r.kind == 1) = false := by simp [hk]
            refine ⟨⟨?_, ?_⟩, ?_, ?_, hF, ?_⟩
            · intro h1
              rw [hk] at h1
              exact absurd h1 (by decide)
            · rw [hk1]
              exact hG
            · show p = endSep (r.kind == 1) rest
              rw [hk1]
              exact hE
            · rw [actionIds_cons_action r rest hk, hS]
              simp
            · intro x hx
              rcases List.mem_cons.mp hx with hx | hx
              · subst hx
                exact Or.inl hk
              · exact hK x hx
          · rw [hs'] at h2
            subst hp'
            have hk1 : (r.kind == 1) = true := by simp [hk]
            have hk0 : r.kind ≠ 0 := by rw [hk]; decide
            obtain ⟨hG, hE, hS, hF, hK⟩ := goRows_spec rest seen true s p h2 hf
            refine ⟨⟨fun _ => hpv, ?_⟩, ?_, ?_, hF, ?_⟩
            · rw [hk1]
              exact hG
            · show p = endSep (r.kind == 1) rest
              rw [hk1]
              exact hE
            · rw [actionIds_cons_other r rest hk0]
              exact hS
            · intro x hx
              rcases List.mem_cons.mp hx with hx | hx
              · subst hx
                exact Or.inr hk
              · exact hK x hx

theorem sectionOk_spec (seen : List Nat) (rows : List R) (s : List Nat)
    (h : sectionOk seen rows = some s) (hf : Fresh seen) :
    rows ≠ [] ∧ rows.length ≤ MaxRows ∧ Good true rows ∧ endSep true rows = false ∧
      s = seen ++ actionIds rows ∧ Fresh s ∧ (∀ r ∈ rows, r.kind = 0 ∨ r.kind = 1) := by
  unfold sectionOk at h
  by_cases hc : (rows.isEmpty || decide (MaxRows < rows.length)) = true
  · rw [ite_t hc] at h
    simp at h
  · rw [ite_f hc] at h
    have hne : rows ≠ [] := by
      intro e
      apply hc
      simp [e]
    have hle : rows.length ≤ MaxRows :=
      Nat.not_lt.mp (fun hlt => hc (by simp [hlt]))
    cases hr : goRows seen true rows with
    | none =>
        rw [hr] at h
        simp at h
    | some sp =>
        obtain ⟨s', p'⟩ := sp
        rw [hr] at h
        cases p' with
        | true => simp at h
        | false =>
            have hs : s' = s := by simpa using h
            obtain ⟨hG, hE, hS, hF, hK⟩ := goRows_spec rows seen true s' false hr hf
            subst hs
            exact ⟨hne, hle, hG, hE.symm, hS, hF, hK⟩

theorem flatten_two (s t : List R) (rest : List (List R)) :
    flatten (s :: t :: rest) = s ++ [sepRow] ++ flatten (t :: rest) := rfl

theorem good_join (s F : List R) (hG : Good true s) (hE : endSep true s = false)
    (hG2 : Good true F) :
    Good true (s ++ [sepRow] ++ F) ∧ endSep true (s ++ [sepRow] ++ F) = endSep true F := by
  have hE2 : endSep true (s ++ [sepRow]) = true := by
    simp [endSep_append, endSep, sepRow]
  constructor
  · rw [Good_append, Good_append, hE2]
    exact ⟨⟨hG, by rw [hE]; simp [Good, sepRow]⟩, hG2⟩
  · rw [endSep_append, hE2]

theorem allOk_spec : ∀ (secs : List (List R)) (seen : List Nat), allOk seen secs = true →
    Fresh seen →
    (secs ≠ [] → Good true (flatten secs) ∧ endSep true (flatten secs) = false) ∧
    Fresh (seen ++ actionIds (flatten secs)) ∧
    (∀ r ∈ flatten secs, r.kind = 0 ∨ r.kind = 1) := by
  intro secs
  induction secs with
  | nil =>
      intro seen _ hf
      refine ⟨fun h => absurd rfl h, ?_, ?_⟩
      · simpa [flatten, actionIds] using hf
      · intro r hr
        simp [flatten] at hr
  | cons s rest ih =>
      intro seen hok hf
      have hok1 : (match sectionOk seen s with | none => false | some seen' => allOk seen' rest)
          = true := by
        first
          | exact hok
          | (simp only [allOk] at hok; exact hok)
      cases hs : sectionOk seen s with
      | none =>
          rw [hs] at hok1
          simp at hok1
      | some seen' =>
          rw [hs] at hok1
          obtain ⟨_, _, hG, hE, hS, hF, hK⟩ := sectionOk_spec seen s seen' hs hf
          obtain ⟨ihG, ihF, ihK⟩ := ih seen' hok1 hF
          have hfl : actionIds (flatten (s :: rest)) = actionIds s ++ actionIds (flatten rest) := by
            cases rest with
            | nil =>
                have e : flatten [s] = s := rfl
                rw [e]
                simp [flatten, actionIds]
            | cons t rr =>
                rw [flatten_two, actionIds_append, actionIds_append, actionIds_sep]
                simp
          have hfresh : Fresh (seen ++ actionIds (flatten (s :: rest))) := by
            rw [hfl, ← List.append_assoc, ← hS]
            exact ihF
          refine ⟨?_, hfresh, ?_⟩
          · intro _
            cases rest with
            | nil =>
                have e : flatten [s] = s := rfl
                rw [e]
                exact ⟨hG, hE⟩
            | cons t rr =>
                obtain ⟨ihG1, ihG2⟩ := ihG (by simp)
                obtain ⟨j1, j2⟩ := good_join s (flatten (t :: rr)) hG hE ihG1
                rw [flatten_two]
                exact ⟨j1, by rw [j2]; exact ihG2⟩
          · intro r hr
            cases rest with
            | nil =>
                have e : flatten [s] = s := rfl
                rw [e] at hr
                exact hK r hr
            | cons t rr =>
                rw [flatten_two] at hr
                rcases List.mem_append.mp hr with hr | hr
                · rcases List.mem_append.mp hr with hr | hr
                  · exact hK r hr
                  · have hrs : r = sepRow := List.mem_singleton.mp hr
                    subst hrs
                    exact Or.inr rfl
                · exact ihK r hr

theorem normalize_facts (secs : List (List R)) (flat : List R) (h : normalize secs = some flat) :
    flat = flatten secs ∧ flat.length ≤ MaxRows ∧ allOk [] secs = true := by
  unfold normalize at h
  by_cases h1 : MaxSections < secs.length
  · rw [ite_t h1] at h
    simp at h
  · rw [ite_f h1] at h
    by_cases h2 : allOk [] secs = false
    · rw [ite_t h2] at h
      simp at h
    · rw [ite_f h2] at h
      by_cases h3 : MaxRows < (flatten secs).length
      · rw [ite_t h3] at h
        simp at h
      · rw [ite_f h3] at h
        have e : flatten secs = flat := Option.some.inj h
        refine ⟨e.symm, ?_, ?_⟩
        · rw [← e]
          exact Nat.not_lt.mp h3
        · simpa using h2

/-- Rendered rows are bounded. -/
theorem normalize_length_le (secs : List (List R)) (flat : List R)
    (h : normalize secs = some flat) : flat.length ≤ MaxRows :=
  (normalize_facts secs flat h).2.1

theorem normalize_good (secs : List (List R)) (flat : List R) (h : normalize secs = some flat) :
    Good true flat ∧ (flat = [] ∨ endSep true flat = false) := by
  obtain ⟨he, _, hok⟩ := normalize_facts secs flat h
  have hsp := allOk_spec secs [] hok (by simp [Fresh])
  cases secs with
  | nil =>
      rw [he]
      simp [flatten, Good]
  | cons _ _ =>
      obtain ⟨hg, _, _⟩ := hsp
      obtain ⟨g1, g2⟩ := hg (by simp)
      rw [he]
      exact ⟨g1, Or.inr g2⟩

/-- Accepted sections never start with a separator. -/
theorem normalize_no_leading_sep (secs : List (List R)) (flat : List R)
    (h : normalize secs = some flat) : ∀ r rest, flat = r :: rest → r.kind ≠ 1 := by
  intro r rest e hk
  have hg := (normalize_good secs flat h).1
  rw [e] at hg
  obtain ⟨g1, _⟩ := hg
  exact absurd (g1 hk) (by decide)

/-- Nor end with one. -/
theorem normalize_no_trailing_sep (secs : List (List R)) (flat : List R)
    (h : normalize secs = some flat) : ∀ pre r, flat = pre ++ [r] → r.kind ≠ 1 := by
  intro pre r e hk
  rcases (normalize_good secs flat h).2 with he | he
  · rw [e] at he
    simp at he
  · rw [e, endSep_append] at he
    have h2 : (r.kind == 1) = false := he
    simp [hk] at h2

/-- Nor contain two adjacent separators. -/
theorem normalize_no_consecutive_sep (secs : List (List R)) (flat : List R)
    (h : normalize secs = some flat) :
    ∀ pre a b post, flat = pre ++ a :: b :: post → ¬ (a.kind = 1 ∧ b.kind = 1) := by
  rintro pre a b post e ⟨ha, hb⟩
  have hg := (normalize_good secs flat h).1
  rw [e, Good_append] at hg
  obtain ⟨_, hg2⟩ := hg
  obtain ⟨_, g2⟩ := hg2
  obtain ⟨g3, _⟩ := g2
  have h2 : (a.kind == 1) = false := g3 hb
  simp [ha] at h2

/-- Action ids of a normalized menu are unique and nonzero. -/
theorem normalize_ids_unique_nonzero (secs : List (List R)) (flat : List R)
    (h : normalize secs = some flat) :
    (actionIds flat).Nodup ∧ ∀ x ∈ actionIds flat, x ≠ 0 := by
  obtain ⟨he, _, hok⟩ := normalize_facts secs flat h
  obtain ⟨_, hF, _⟩ := allOk_spec secs [] hok (by simp [Fresh])
  rw [List.nil_append] at hF
  rw [he]
  exact hF

/-- Only action rows and separator rows are ever accepted. -/
theorem normalize_row_kinds (secs : List (List R)) (flat : List R)
    (h : normalize secs = some flat) : ∀ r ∈ flat, r.kind = 0 ∨ r.kind = 1 := by
  obtain ⟨he, _, hok⟩ := normalize_facts secs flat h
  obtain ⟨_, _, hK⟩ := allOk_spec secs [] hok (by simp [Fresh])
  rw [he]
  exact hK

/-! ## Route membership of queued events

  A configuration is the current route list and the FIFO. The invariant: the FIFO is within
  its bound and every queued id is the id of a CURRENT ENABLED action route. Each transition
  preserves it. A successful update replaces the routes and clears the FIFO first (publish),
  detach clears both, pop only removes, and send appends the id of the route that passed
  the acceptance decision. -/

structure Cfg where
  routes : List R
  queue : List Nat

def EnabledId (routes : List R) (id : Nat) : Prop :=
  ∃ r ∈ routes, r.kind = 0 ∧ r.en = true ∧ r.id = id ∧ id ≠ 0

def Inv (c : Cfg) : Prop :=
  c.queue.length ≤ MaxEvents ∧ ∀ x ∈ c.queue, EnabledId c.routes x

def publishCfg (routes : List R) (_ : Cfg) : Cfg := ⟨routes, []⟩

def detachCfg (_ : Cfg) : Cfg := ⟨[], []⟩

def popCfg (c : Cfg) : Cfg := ⟨c.routes, (pop c.queue).2⟩

def sendCfg (c : Cfg) (code id : Nat) : Cfg := ⟨c.routes, (sendStep code id c.queue false).1⟩

theorem inv_publish (routes : List R) (c : Cfg) : Inv (publishCfg routes c) := by
  refine ⟨?_, ?_⟩
  · show ([] : List Nat).length ≤ MaxEvents
    exact Nat.zero_le _
  · intro x hx
    exact absurd hx (by simp [publishCfg])

theorem inv_detach (c : Cfg) : Inv (detachCfg c) := by
  refine ⟨?_, ?_⟩
  · show ([] : List Nat).length ≤ MaxEvents
    exact Nat.zero_le _
  · intro x hx
    exact absurd hx (by simp [detachCfg])

theorem pop_tail_mem (q : List Nat) (x : Nat) (h : x ∈ (pop q).2) : x ∈ q := by
  cases q with
  | nil => simp [pop] at h
  | cons y ys => exact List.mem_cons_of_mem y h

theorem inv_pop (c : Cfg) (hinv : Inv c) : Inv (popCfg c) := by
  refine ⟨Nat.le_trans (pop_shrinks c.queue) hinv.1, ?_⟩
  intro x hx
  exact hinv.2 x (pop_tail_mem c.queue x hx)

theorem send_step_inv (c : Cfg) (r : R) (hr : r ∈ c.routes) (code : Nat) (hinv : Inv c)
    (h6 : code = 6 → (r.kind == 0) = true ∧ r.en = true ∧ (r.id != 0) = true ∧
      c.queue.length < MaxEvents) : Inv (sendCfg c code r.id) := by
  by_cases h : code = 6
  · obtain ⟨hk, he, hz, hl⟩ := h6 h
    have hq : (sendStep code r.id c.queue false).1 = c.queue ++ [r.id] := by
      simp [sendStep, h]
    show (sendStep code r.id c.queue false).1.length ≤ MaxEvents ∧
      ∀ x ∈ (sendStep code r.id c.queue false).1, EnabledId c.routes x
    rw [hq]
    refine ⟨?_, ?_⟩
    · have hlen : (c.queue ++ [r.id]).length = c.queue.length + 1 := by simp
      have hl' : c.queue.length < 32 := hl
      show (c.queue ++ [r.id]).length ≤ 32
      omega
    · intro x hx
      rcases List.mem_append.mp hx with hx | hx
      · exact hinv.2 x hx
      · have hxr : x = r.id := List.mem_singleton.mp hx
        subst hxr
        exact ⟨r, hr, beq_iff_eq.mp hk, he, rfl, bne_iff_ne.mp hz⟩
  · have hq : (sendStep code r.id c.queue false).1 = c.queue := by
      by_cases h5 : code = 5 <;> simp [sendStep, h, h5]
    show (sendStep code r.id c.queue false).1.length ≤ MaxEvents ∧
      ∀ x ∈ (sendStep code r.id c.queue false).1, EnabledId c.routes x
    rw [hq]
    exact hinv

/-- Whatever the guard and token booleans, a send of the row `r` of the current routes
    preserves the invariant: a new id is queued only when the acceptance decision passes,
    which needs an enabled action row with a nonzero id and room. -/
theorem inv_send (c : Cfg) (r : R) (hr : r ∈ c.routes) (m a l t rv v f : Bool) (hinv : Inv c) :
    Inv (sendCfg c (sendCode m a l t rv v f (r.kind == 0) (r.id != 0) r.en
      (decide (MaxEvents ≤ c.queue.length))) r.id) := by
  refine send_step_inv c r hr _ hinv ?_
  intro h6
  have hacc := (send_accepted_iff m a l t rv v f (r.kind == 0) (r.id != 0) r.en
    (decide (MaxEvents ≤ c.queue.length))).mp h6
  obtain ⟨_, _, _, _, _, _, _, hi, hz, he, hu⟩ := hacc
  exact ⟨hi, he, hz, Nat.lt_of_not_le (of_decide_eq_false hu)⟩

/-! ## Guards -/

/-- Entries: 0 mutation, 1 observe, 2 dispatch, 3 pump, 4 action. -/
def busyB (m d p a : Bool) (entry : Nat) : Bool :=
  if entry = 3 then m || d || p || a
  else if entry = 2 then m || d || a
  else m || a

theorem dispatch_busy_implies_pump_busy (m d p a : Bool) :
    busyB m d p a 2 = true → busyB m d p a 3 = true := by
  cases m <;> cases d <;> cases p <;> cases a <;> decide

theorem pump_free_means_all_free (m d p a : Bool) :
    busyB m d p a 3 = false → (m = false ∧ d = false ∧ p = false ∧ a = false) := by
  cases m <;> cases d <;> cases p <;> cases a <;> decide

/-! ## Executable definitions used by status_item/Eval.lean -/

def updCode (valid : Bool) (serial : Nat) (specOk : Bool) : Nat :=
  if !valid then 1 else if serial == U64Max then 4 else if !specOk then 2 else 0

def attCode (slots : List (Bool × Nat)) (specOk : Bool) : Nat :=
  let c := chooseCode slots
  if c != 0 then c else if specOk then 0 else 2

/-- The update code is 0 exactly when the model update gate passes for a valid handle. -/
theorem updCode_zero_iff (valid : Bool) (serial : Nat) (specOk : Bool) :
    updCode valid serial specOk = 0 ↔ (valid = true ∧ serial ≠ U64Max ∧ specOk = true) := by
  unfold updCode
  by_cases h : serial = U64Max <;> cases valid <;> cases specOk <;> simp [h]

/-! ## Media: image pairs, the aggregate budget and the text limits

  Descriptors are independent natural numbers, raw binary64 bit patterns and flags, so a
  decision never depends on a floating point comparison. `neg` marks a signed-invalid
  length: the magnitude is then meaningless and the member is never present. Absence is
  the canonical all-zero descriptor only. Costs are optional: `none` is an invalid member
  or pair. -/

def MaxString : Nat := 1024
def MaxTooltip : Nat := 16384
def MaxStripW : Nat := 4096
def MaxStripH : Nat := 512
def Budget : Nat := 16777216
/-- Binary64 bit patterns of 1.0, 2.0 and 8.0. Positive finite values order like their bits. -/
def OneBits : Nat := 0x3FF0000000000000
def TwoBits : Nat := 0x4000000000000000
def EightBits : Nat := 0x4020000000000000

structure Desc where
  w : Nat
  h : Nat
  bits : Nat
  tmpl : Bool
  ptr : Bool
  neg : Bool
  len : Nat

/-- Canonical absence: both dimensions zero, scale bits +0, nil data, no length, no template. -/
def absentD (d : Desc) : Bool :=
  d.w == 0 && d.h == 0 && d.bits == 0 && !d.tmpl && !d.ptr && !d.neg && d.len == 0

def bothAbsent (a b : Desc) : Bool := absentD a && absentD b

theorem absent_canonical (d : Desc) :
    absentD d = true ↔
      (d.w = 0 ∧ d.h = 0 ∧ d.bits = 0 ∧ d.tmpl = false ∧ d.ptr = false ∧ d.neg = false ∧ d.len = 0) := by
  simp [absentD, and_assoc]

/-- A present member inside the extent: readable data, a non-negative length and exactly
    four bytes per pixel. -/
def memberOk (mw mh : Nat) (d : Desc) : Bool :=
  decide (1 ≤ d.w ∧ d.w ≤ mw ∧ 1 ≤ d.h ∧ d.h ≤ mh ∧ d.len = d.w * d.h * 4) && d.ptr && !d.neg

def memberCost (mw mh : Nat) (d : Desc) : Option Nat :=
  if memberOk mw mh d = true then some d.len else none

theorem memberOk_iff (mw mh : Nat) (d : Desc) :
    memberOk mw mh d = true ↔
      ((1 ≤ d.w ∧ d.w ≤ mw ∧ 1 ≤ d.h ∧ d.h ≤ mh ∧ d.len = d.w * d.h * 4) ∧ d.ptr = true ∧
        d.neg = false) := by
  simp [memberOk, and_assoc]

/-- A present cost is the packed product, inside the requested extent. -/
theorem member_cost_packed (mw mh : Nat) (d : Desc) (c : Nat) (h : memberCost mw mh d = some c) :
    c = d.w * d.h * 4 ∧ d.w ≤ mw ∧ d.h ≤ mh ∧ 1 ≤ d.w ∧ 1 ≤ d.h := by
  unfold memberCost at h
  by_cases hk : memberOk mw mh d = true
  · rw [mite_pos hk] at h
    have hc : d.len = c := Option.some.inj h
    obtain ⟨⟨h1, h2, h3, h4, h5⟩, _, _⟩ := (memberOk_iff mw mh d).mp hk
    exact ⟨by rw [← hc]; exact h5, h2, h4, h1, h3⟩
  · rw [mite_neg hk] at h
    exact absurd h (by simp)

theorem member_cost_bounded (mw mh : Nat) (d : Desc) (c : Nat) (h : memberCost mw mh d = some c) :
    c ≤ mw * mh * 4 := by
  obtain ⟨hc, hw, hh, _, _⟩ := member_cost_packed mw mh d c h
  rw [hc]
  exact Nat.mul_le_mul (Nat.mul_le_mul hw hh) (Nat.le_refl 4)

/-- The two members of a pair: exact scale bits 1.0 then 2.0, equal template, exactly
    doubled width and height, and each a present member of the destination extent. -/
def completeB (a b : Desc) (mw mh : Nat) : Bool :=
  !absentD a && !absentD b && a.bits == OneBits && b.bits == TwoBits && a.tmpl == b.tmpl &&
    b.w == 2 * a.w && b.h == 2 * a.h && memberOk mw mh a && memberOk mw mh b

theorem complete_iff (a b : Desc) (mw mh : Nat) :
    completeB a b mw mh = true ↔
      (absentD a = false ∧ absentD b = false ∧ a.bits = OneBits ∧ b.bits = TwoBits ∧
        a.tmpl = b.tmpl ∧ b.w = 2 * a.w ∧ b.h = 2 * a.h ∧ memberOk mw mh a = true ∧
        memberOk mw mh b = true) := by
  simp [completeB, and_assoc]

/-- Cost and presence of one pair; `none` rejects. Absence of both is free and not present. -/
def pairCost (a b : Desc) (mw mh : Nat) : Option (Nat × Bool) :=
  if bothAbsent a b = true then some (0, false)
  else if completeB a b mw mh = true then some (a.len + b.len, true)
  else none

def pairAccept (a b : Desc) (mw mh : Nat) : Bool := bothAbsent a b || completeB a b mw mh

theorem pair_accept_eq (a b : Desc) (mw mh : Nat) :
    (pairCost a b mw mh).isSome = pairAccept a b mw mh := by
  unfold pairCost pairAccept
  cases h1 : bothAbsent a b <;> cases h2 : completeB a b mw mh <;> simp

/-- Acceptance iff both members are canonical zeros or two complete members. -/
theorem pair_accept_iff (a b : Desc) (mw mh : Nat) :
    pairAccept a b mw mh = true ↔
      ((absentD a = true ∧ absentD b = true) ∨
        (absentD a = false ∧ absentD b = false ∧ a.bits = OneBits ∧ b.bits = TwoBits ∧
          a.tmpl = b.tmpl ∧ b.w = 2 * a.w ∧ b.h = 2 * a.h ∧ memberOk mw mh a = true ∧
          memberOk mw mh b = true)) := by
  unfold pairAccept bothAbsent
  simp only [Bool.or_eq_true, Bool.and_eq_true]
  rw [complete_iff]

/-- A missing sibling is rejected, whichever side is missing. -/
theorem pair_one_sided_rejected (a b : Desc) (mw mh : Nat) (ha : absentD a = true)
    (hb : absentD b = false) : pairAccept a b mw mh = false := by
  simp [pairAccept, bothAbsent, completeB, ha, hb]

theorem pair_one_sided_rejected_sym (a b : Desc) (mw mh : Nat) (ha : absentD a = false)
    (hb : absentD b = true) : pairAccept a b mw mh = false := by
  simp [pairAccept, bothAbsent, completeB, ha, hb]

theorem pair_present_facts (a b : Desc) (mw mh c : Nat) (h : pairCost a b mw mh = some (c, true)) :
    completeB a b mw mh = true ∧ c = a.len + b.len := by
  unfold pairCost at h
  by_cases h1 : bothAbsent a b = true
  · rw [mite_pos h1] at h
    simp at h
  · rw [mite_neg h1] at h
    by_cases h2 : completeB a b mw mh = true
    · rw [mite_pos h2] at h
      simp at h
      exact ⟨h2, h.symm⟩
    · rw [mite_neg h2] at h
      exact absurd h (by simp)

/-- Present pair: cost is the sum of both packed products and the second member has
    exactly doubled extents inside the destination bounds. -/
theorem pair_cost_packed (a b : Desc) (mw mh c : Nat) (h : pairCost a b mw mh = some (c, true)) :
    c = a.w * a.h * 4 + b.w * b.h * 4 ∧ b.w = 2 * a.w ∧ b.h = 2 * a.h ∧ b.w ≤ mw ∧ b.h ≤ mh ∧
      1 ≤ a.w ∧ 1 ≤ a.h := by
  obtain ⟨hc, hcost⟩ := pair_present_facts a b mw mh c h
  obtain ⟨_, _, _, _, _, hw, hh, ha, hb⟩ := (complete_iff a b mw mh).mp hc
  obtain ⟨⟨a1, a2, a3, a4, a5⟩, _, _⟩ := (memberOk_iff mw mh a).mp ha
  obtain ⟨⟨b1, b2, b3, b4, b5⟩, _, _⟩ := (memberOk_iff mw mh b).mp hb
  exact ⟨by rw [hcost, a5, b5], hw, hh, b2, b4, a1, a3⟩

/-- Equal extents at both resolutions: halving the second member gives the first, so both
    representations have the same point size. -/
theorem pair_equal_points (aw ah bw bh : Nat) (hw : bw = 2 * aw) (hh : bh = 2 * ah) :
    bw / 2 = aw ∧ bh / 2 = ah := by
  omega

/-- Every active row of a copy ends inside the plane: `y * stride + 4 * w ≤ plane` for
    `y < h` when the packed row fits the stride and `stride ≤ plane / h`. -/
theorem row_end_bounded (w h y stride plane : Nat) (hs : 4 * w ≤ stride) (hp : stride ≤ plane / h)
    (hy : y < h) : y * stride + 4 * w ≤ plane := by
  have hy' : y + 1 ≤ h := by omega
  have h2 : (y + 1) * stride ≤ h * stride := Nat.mul_le_mul_right stride hy'
  have h3 : h * stride ≤ h * (plane / h) := Nat.mul_le_mul_left h hp
  have h4 : h * (plane / h) ≤ plane := Nat.mul_div_le plane h
  have h5 : (y + 1) * stride ≤ plane := Nat.le_trans h2 (Nat.le_trans h3 h4)
  have h6 : (y + 1) * stride = y * stride + stride := by rw [Nat.add_mul, Nat.one_mul]
  omega

/-- The stated maxima, as concrete evaluations of the executable definitions. -/
theorem max_strip_pair_cost :
    pairCost ⟨2048, 256, OneBits, false, true, false, 2097152⟩
      ⟨4096, 512, TwoBits, false, true, false, 8388608⟩ MaxStripW MaxStripH =
        some (10485760, true) := by
  decide

theorem max_menu_pair_cost :
    pairCost ⟨256, 256, OneBits, false, true, false, 262144⟩
      ⟨512, 512, TwoBits, false, true, false, 1048576⟩ MaxDim MaxDim = some (1310720, true) := by
  decide

theorem largest_member_is_8_mib : memberCost MaxStripW MaxStripH ⟨4096, 512, OneBits, false, true, false, 8388608⟩ =
    some 8388608 := by
  decide

/-- Legacy single icon: absence is free; present needs a scale of 1 through 8 inclusive
    (unsigned bits) and a 512 × 512 member. -/
def legacyScaleOk (bits : Nat) : Bool := decide (OneBits ≤ bits ∧ bits ≤ EightBits)

def legacyCost (d : Desc) : Option Nat :=
  if absentD d = true then some 0
  else if (legacyScaleOk d.bits && memberOk MaxDim MaxDim d) = true then some d.len
  else none

/-- Button media: the legacy icon and the strip pair are exclusive. -/
def buttonCost (legacy one two : Desc) : Option Nat :=
  match legacyCost legacy, pairCost one two MaxStripW MaxStripH with
  | some lc, some (sc, sp) => if (!absentD legacy && sp) = true then none else some (lc + sc)
  | _, _ => none

theorem button_conflict_rejected (legacy one two : Desc) (sc : Nat)
    (hp : pairCost one two MaxStripW MaxStripH = some (sc, true)) (hl : absentD legacy = false) :
    buttonCost legacy one two = none := by
  unfold buttonCost
  rw [hp]
  cases hc : legacyCost legacy <;> simp [hl]

/-! ### The aggregate budget -/

/-- Remaining-budget fold over already valid costs: each cost must fit, then is debited. -/
def debitFold : Nat → List Nat → Option Nat
  | r, [] => some r
  | r, c :: rest => if c ≤ r then debitFold (r - c) rest else none

theorem debit_fold_eq : ∀ (cs : List Nat) (r : Nat),
    debitFold r cs = if cs.sum ≤ r then some (r - cs.sum) else none
  | [], r => by simp [debitFold]
  | c :: rest, r => by
      have ih := debit_fold_eq rest (r - c)
      by_cases hc : c ≤ r
      · have e : debitFold r (c :: rest) = debitFold (r - c) rest := by simp [debitFold, hc]
        rw [e, ih, List.sum_cons]
        by_cases h2 : rest.sum ≤ r - c
        · have h3 : c + rest.sum ≤ r := by omega
          rw [mite_pos h2, mite_pos h3]
          have e2 : r - c - rest.sum = r - (c + rest.sum) := by omega
          rw [e2]
        · have h3 : ¬ (c + rest.sum ≤ r) := by omega
          rw [mite_neg h2, mite_neg h3]
      · have h3 : ¬ (c + rest.sum ≤ r) := by omega
        rw [List.sum_cons, mite_neg h3]
        simp [debitFold, hc]

/-- Success iff the mathematical sum fits the allowance. -/
theorem debit_fold_success_iff (cs : List Nat) (r : Nat) :
    (debitFold r cs).isSome = true ↔ cs.sum ≤ r := by
  rw [debit_fold_eq]
  by_cases h : cs.sum ≤ r <;> simp [h]

/-- On success the remainder is exact. -/
theorem debit_fold_remainder (cs : List Nat) (r r' : Nat) (h : debitFold r cs = some r') :
    r' = r - cs.sum ∧ cs.sum ≤ r := by
  rw [debit_fold_eq] at h
  by_cases hc : cs.sum ≤ r
  · rw [mite_pos hc] at h
    exact ⟨(Option.some.inj h).symm, hc⟩
  · rw [mite_neg hc] at h
    exact absurd h (by simp)

/-- An excess in a late position is rejected whatever precedes it. -/
theorem budget_late_row_rejected (cs : List Nat) (c r : Nat) (h : r < cs.sum + c) :
    debitFold r (cs ++ [c]) = none := by
  rw [debit_fold_eq, List.sum_append, List.sum_cons, List.sum_nil]
  have hn : ¬ (cs.sum + (c + 0) ≤ r) := by omega
  rw [mite_neg hn]

/-- Costs of members, invalid ones as `none`, traversed in order. -/
def traverseOpt : List (Option Nat) → Option (List Nat)
  | [] => some []
  | none :: _ => none
  | some c :: rest => (traverseOpt rest).map (fun l => c :: l)

theorem traverse_invalid_rejected : ∀ (cs : List (Option Nat)), none ∈ cs → traverseOpt cs = none
  | [], h => absurd h (by simp)
  | none :: _, _ => rfl
  | some c :: rest, h => by
      have h' : none ∈ rest := by simpa using h
      simp [traverseOpt, traverse_invalid_rejected rest h']

theorem traverse_map_some : ∀ (l : List Nat), traverseOpt (l.map some) = some l
  | [] => rfl
  | c :: rest => by simp [traverseOpt, traverse_map_some rest]

/-- One revision: every member cost valid, then the fold over the allowance. -/
def revisionRemaining (cs : List (Option Nat)) : Option Nat :=
  match traverseOpt cs with
  | none => none
  | some l => debitFold Budget l

theorem revision_invalid_rejected (cs : List (Option Nat)) (h : none ∈ cs) :
    revisionRemaining cs = none := by
  simp [revisionRemaining, traverse_invalid_rejected cs h]

theorem revision_remainder_exact (l : List Nat) :
    revisionRemaining (l.map some) = if l.sum ≤ Budget then some (Budget - l.sum) else none := by
  unfold revisionRemaining
  rw [traverse_map_some]
  exact debit_fold_eq l Budget

theorem revision_late_excess (l : List Nat) (c : Nat) (h : Budget < l.sum + c) :
    revisionRemaining ((l.map some) ++ [some c]) = none := by
  have e : (l.map some) ++ [some c] = (l ++ [c]).map some := by simp
  rw [e, revision_remainder_exact, List.sum_append, List.sum_cons, List.sum_nil]
  have hb : Budget = 16777216 := rfl
  have hn : ¬ (l.sum + (c + 0) ≤ Budget) := by omega
  rw [mite_neg hn]

/-- Twelve maximal menu pairs and a 512 × 512 legacy icon fill 16 MiB exactly; a minimum
    pair (20 bytes) on top is rejected. -/
theorem exact_fill_accepted :
    debitFold Budget (List.replicate 12 1310720 ++ [1048576]) = some 0 := by
  rw [debit_fold_eq]
  decide

theorem exact_fill_plus_min_rejected :
    debitFold Budget (List.replicate 12 1310720 ++ [1048576, 20]) = none := by
  rw [debit_fold_eq]
  decide

theorem twelve_rows_accepted : (debitFold Budget (List.replicate 12 1310720)).isSome = true := by
  rw [debit_fold_eq]
  decide

theorem thirteen_rows_rejected : debitFold Budget (List.replicate 13 1310720) = none := by
  rw [debit_fold_eq]
  decide

theorem strip_four_rows_accepted :
    (debitFold Budget (10485760 :: List.replicate 4 1310720)).isSome = true := by
  rw [debit_fold_eq]
  decide

theorem strip_five_rows_rejected :
    debitFold Budget (10485760 :: List.replicate 5 1310720) = none := by
  rw [debit_fold_eq]
  decide

/-! ### Text -/

structure Txt where
  len : Nat
  nul : Bool
  valid : Bool

/-- Byte limit, no NUL, well-formed UTF-8, each stated independently. -/
def textOk (limit : Nat) (t : Txt) : Bool := decide (t.len ≤ limit) && !t.nul && t.valid

theorem text_accepts_iff (limit : Nat) (t : Txt) :
    textOk limit t = true ↔ (t.len ≤ limit ∧ t.nul = false ∧ t.valid = true) := by
  simp [textOk, and_assoc]

theorem tooltip_inclusive_limit : textOk MaxTooltip ⟨16384, false, true⟩ = true := by
  decide

theorem tooltip_over_limit_rejected (t : Txt) (h : MaxTooltip < t.len) :
    textOk MaxTooltip t = false := by
  have hb : MaxTooltip = 16384 := rfl
  have hn : ¬ (t.len ≤ MaxTooltip) := by omega
  simp [textOk, hn]

/-- The label bound stays 1024 while the tooltip admits 1025 bytes. -/
theorem label_bound_independent :
    textOk MaxTooltip ⟨1025, false, true⟩ = true ∧ textOk MaxString ⟨1025, false, true⟩ = false ∧
      textOk MaxString ⟨1024, false, true⟩ = true := by
  decide

/-! ### A whole revision -/

structure MRow where
  kind : Nat
  id : Nat
  en : Bool
  ck : Bool
  title : Txt
  one : Desc
  two : Desc

structure MSpec where
  title : Txt
  tip : Txt
  legacy : Desc
  one : Desc
  two : Desc
  secs : List (List MRow)

/-- The abstract flags of the deterministic text fixtures of the corpus: 0 ASCII fill,
    1 valid multibyte suffix, 2 an embedded zero byte, 3 an incomplete terminal sequence,
    4 all two-byte scalars. -/
def txtOf (len sel : Nat) : Txt := ⟨len, sel == 2 && len != 0, !(sel == 3 && len != 0)⟩

/-- Structural view of a row: a separator's title flag is "nonempty"; an action's is
    "nonempty and within the label bound". -/
def toR (m : MRow) : R :=
  ⟨m.kind, m.id, m.en, m.ck,
    if m.kind == 1 then decide (m.title.len ≠ 0)
    else decide (m.title.len ≠ 0) && textOk MaxString m.title⟩

/-- Media cost of one row: actions carry no image or one complete pair, separators nothing. -/
def rowMedia (m : MRow) : Option Nat :=
  if m.kind == 0 then (pairCost m.one m.two MaxDim MaxDim).map (fun p => p.1)
  else if m.kind == 1 then (if bothAbsent m.one m.two = true then some 0 else none)
  else none

theorem separator_with_images_rejected (m : MRow) (hk : m.kind = 1)
    (h : bothAbsent m.one m.two = false) : rowMedia m = none := by
  simp [rowMedia, hk, h]

def structOk (s : MSpec) : Option (List R) := normalize (s.secs.map (fun sec => sec.map toR))

def mediaCosts (s : MSpec) : List (Option Nat) :=
  buttonCost s.legacy s.one s.two :: (s.secs.map (fun sec => sec.map rowMedia)).flatten

def mediaSpecOk (s : MSpec) : Bool :=
  textOk MaxString s.title && textOk MaxTooltip s.tip && (revisionRemaining (mediaCosts s)).isSome &&
    (structOk s).isSome

/-- A failed media validation changes nothing of the modeled slot: generations, queued
    actions and the sticky overflow bit. -/
theorem media_failure_preserves_slot (s : Slot) (spec : MSpec) (h : mediaSpecOk spec = false) :
    tryUpdate s (mediaSpecOk spec) = s := by
  apply reject_identity
  simp [updateGate, h]

theorem media_failure_preserves_queue (s : Slot) (spec : MSpec) (h : mediaSpecOk spec = false) :
    (tryUpdate s (mediaSpecOk spec)).queue = s.queue ∧
      (tryUpdate s (mediaSpecOk spec)).overflow = s.overflow ∧
      (tryUpdate s (mediaSpecOk spec)).revision = s.revision := by
  rw [media_failure_preserves_slot s spec h]
  exact ⟨rfl, rfl, rfl⟩

end Gekko.StatusItem
