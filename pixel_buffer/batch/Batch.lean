/-
  Independent mathematical model, 12 universally-quantified Lean 4 theorems,
  and canonical TSV differential vector emitter for ordered multi-layer video
  composition (pixel_buffer/decisions/batch.odin).

  Verified with `.raven/raven lean prove pixel_buffer/batch/Batch.lean` and
  `lean -DwarningAsError=true`. Executed positionally via:
      lean --run pixel_buffer/batch/Batch.lean <keys.tsv>
-/

namespace Gekko.PixelBuffer.Batch

def maxSlots : Nat := 16
def maxAxis : Nat := 16384
def maxI : Int := 9223372036854775807

def stOk : Nat := 0
def stOwner : Nat := 1
def stClosed : Nat := 2
def stInput : Nat := 4
def stDimensions : Nat := 6
def stOverflow : Nat := 8
def stDevice : Nat := 14
def stStale : Nat := 16
def stDuplicate : Nat := 17
def stPhase : Nat := 18
def stTarget : Nat := 19
def stEncoding : Nat := 20

structure Slot where
  ph : Nat := 0
  gen : Nat := 0
  path : Nat := 0
  deriving Repr, DecidableEq

def vacSlot : Slot := ⟨0, 0, 0⟩

structure PoolState where
  lastEpoch : Nat
  activeOwner : Nat
  capacity : Nat
  slots : List Slot
  deriving Repr, DecidableEq

def getSlot (s : PoolState) (i : Nat) : Slot :=
  s.slots.getD i vacSlot

def setSlot (s : PoolState) (i : Nat) (v : Slot) : PoolState :=
  { s with slots := s.slots.set i v }

def liveInput (s : PoolState) : Nat :=
  s.slots.countP (fun sl => sl.ph != 0)

def liveImage (s : PoolState) : Nat :=
  s.slots.countP (fun sl => sl.ph != 0)

def liveCmd (s : PoolState) : Nat :=
  s.slots.countP (fun sl => sl.ph >= 2)

def WellFormed (s : PoolState) : Prop :=
  s.slots.length = maxSlots ∧
  s.activeOwner ≤ s.lastEpoch ∧
  s.capacity ≤ maxSlots ∧
  (s.activeOwner = 0 → s.capacity = 0) ∧
  (s.activeOwner ≠ 0 → 1 ≤ s.capacity) ∧
  ∀ i : Nat, i < maxSlots →
    let sl := getSlot s i
    (i ≥ s.capacity → sl = vacSlot) ∧
    (sl.ph = 0 → sl.path = 0) ∧
    (sl.ph ≠ 0 → sl.path ≠ 0 ∧ sl.gen > 0)

structure Rect where
  x : Int
  y : Int
  w : Int
  h : Int
  deriving Repr, DecidableEq

structure Axis where
  dir : Int := 0
  start : Int := 0
  denom : Int := 0
  deriving Repr, DecidableEq

structure RegionPlan where
  status : Nat := 0
  visible : Bool := false
  x : Int := 0
  y : Int := 0
  w : Int := 0
  h : Int := 0
  u : Axis := {}
  v : Axis := {}
  deriving Repr, DecidableEq

def planRegion (tw th : Nat) (d c : Rect) (orientation : Nat) : RegionPlan :=
  if tw < 1 ∨ tw > maxAxis ∨ th < 1 ∨ th > maxAxis then { status := stTarget }
  else if orientation > 7 then { status := stInput }
  else if d.w ≤ 0 ∨ d.h ≤ 0 ∨ c.w < 0 ∨ c.h < 0 then { status := stDimensions }
  else if d.x + d.w > maxI ∨ d.y + d.h > maxI ∨ c.x + c.w > maxI ∨ c.y + c.h > maxI then
    { status := stOverflow }
  else
    let lx := max 0 (max d.x c.x)
    let ly := max 0 (max d.y c.y)
    let hx := min (Int.ofNat tw) (min (d.x + d.w) (c.x + c.w))
    let hy := min (Int.ofNat th) (min (d.y + d.h) (c.y + c.h))
    if hx ≤ lx ∨ hy ≤ ly then {}
    else
      let xf : Axis := ⟨1, lx - d.x, d.w⟩
      let xr : Axis := ⟨-1, d.x + d.w - lx - 1, d.w⟩
      let yf : Axis := ⟨2, ly - d.y, d.h⟩
      let yr : Axis := ⟨-2, d.y + d.h - ly - 1, d.h⟩
      let (u, v) := match orientation with
        | 0 => (xf, yf)
        | 1 => (yf, xr)
        | 2 => (xr, yr)
        | 3 => (yr, xf)
        | 4 => (xr, yf)
        | 5 => (yr, xr)
        | 6 => (xf, yr)
        | _ => (yf, xf)
      { status := stOk, visible := true, x := lx, y := ly, w := hx - lx, h := hy - ly, u := u, v := v }

def drawFailStatus (f : Nat) : Nat :=
  match f with
  | 0 => stOk
  | 1 => stInput
  | 2 => stDevice
  | 3 => stTarget
  | 4 => stEncoding
  | 5 => stPhase
  | _ => stInput

structure Ticket where
  owner : Nat
  gen : Nat
  slot : Nat
  deriving Repr, DecidableEq

structure LayerInput where
  ticket : Ticket
  alpha : Nat
  dest : Rect
  clip : Rect
  orientation : Nat
  sourceFail : Nat
  deriving Repr, DecidableEq

def ticketGate (s : PoolState) (t : Ticket) : Nat :=
  if t.owner ≠ s.activeOwner then stOwner
  else if t.slot ≥ s.capacity ∨ t.gen = 0 then stStale
  else
    let sl := getSlot s t.slot
    if t.gen ≠ sl.gen then stStale
    else if sl.ph = 0 then stDuplicate
    else stOk

def layerError (s : PoolState) (tw th : Nat) (seen : List Nat) (l : LayerInput) : Nat :=
  let g := ticketGate s l.ticket
  if g ≠ 0 then g
  else if (getSlot s l.ticket.slot).ph ≠ 1 then stPhase
  else if l.ticket.slot ∈ seen then stDuplicate
  else if l.alpha > 1 then stInput
  else if l.sourceFail ≠ 0 then drawFailStatus l.sourceFail
  else (planRegion tw th l.dest l.clip l.orientation).status

def alphaRunsAux : Option Nat → List Nat → Nat
  | _, [] => 0
  | prev, a :: rest =>
    (if prev = some a then 0 else 1) + alphaRunsAux (some a) rest

def alphaRuns (alphas : List Nat) : Nat :=
  alphaRunsAux none alphas

def visibleAlphas (tw th : Nat) (layers : List LayerInput) : List Nat :=
  layers.filterMap fun l =>
    let p := planRegion tw th l.dest l.clip l.orientation
    if p.visible then some l.alpha else none

structure BatchEntry where
  slot : Nat
  alpha : Nat
  plan : RegionPlan
  deriving Repr, DecidableEq

structure BatchRequest where
  status : Nat := 0
  count : Nat := 0
  visibleCount : Nat := 0
  pipelineBinds : Nat := 0
  entries : List BatchEntry := []
  deriving Repr, DecidableEq

def prepareLayersAux (s : PoolState) (tw th : Nat) (seen : List Nat)
    (lastAlpha : Option Nat) (visCount binds : Nat) (acc : List BatchEntry)
    : List LayerInput → BatchRequest
  | [] =>
    { status := stOk, count := acc.length, visibleCount := visCount,
      pipelineBinds := binds, entries := acc.reverse }
  | l :: rest =>
    let err := layerError s tw th seen l
    if err ≠ 0 then { status := err }
    else
      let p := planRegion tw th l.dest l.clip l.orientation
      let entry : BatchEntry := ⟨l.ticket.slot, l.alpha, p⟩
      let (nextVis, nextBinds, nextLast) :=
        if p.visible then
          let inc := if lastAlpha = some l.alpha then 0 else 1
          (visCount + 1, binds + inc, some l.alpha)
        else
          (visCount, binds, lastAlpha)
      prepareLayersAux s tw th (l.ticket.slot :: seen) nextLast nextVis nextBinds (entry :: acc) rest

def prepareBatch (s : PoolState) (frameFail tw th : Nat) (layers : List LayerInput) : BatchRequest :=
  if s.activeOwner = 0 then { status := stClosed }
  else if s.capacity < 1 ∨ s.capacity > maxSlots ∨ layers.isEmpty ∨
          layers.length > s.capacity ∨ layers.length > maxSlots then { status := stInput }
  else if frameFail ≠ 0 then { status := drawFailStatus frameFail }
  else if tw < 1 ∨ tw > maxAxis ∨ th < 1 ∨ th > maxAxis then { status := stTarget }
  else prepareLayersAux s tw th [] none 0 0 [] layers

def LayerValid (s : PoolState) (tw th : Nat) (l : LayerInput) : Prop :=
  ticketGate s l.ticket = 0 ∧
  (getSlot s l.ticket.slot).ph = 1 ∧
  l.alpha ≤ 1 ∧
  l.sourceFail = 0 ∧
  (planRegion tw th l.dest l.clip l.orientation).status = 0

def BatchEligible (s : PoolState) (frameFail tw th : Nat) (layers : List LayerInput) : Prop :=
  s.activeOwner ≠ 0 ∧
  1 ≤ s.capacity ∧ s.capacity ≤ maxSlots ∧
  1 ≤ layers.length ∧ layers.length ≤ s.capacity ∧
  frameFail = 0 ∧
  1 ≤ tw ∧ tw ≤ maxAxis ∧ 1 ≤ th ∧ th ≤ maxAxis ∧
  (∀ l ∈ layers, LayerValid s tw th l) ∧
  (layers.map (fun l => l.ticket.slot)).Nodup

structure BatchResult where
  status : Nat := 0
  encoded : Nat := 0
  visible : List Bool := []
  cmdAcq : Nat := 0
  nextState : PoolState
  deriving Repr, DecidableEq

def checkFinishEntries (s : PoolState) (seen : List Nat) (visCount : Nat) : List BatchEntry → Nat × Nat
  | [] => (stOk, visCount)
  | e :: rest =>
    if !e.plan.visible then checkFinishEntries s seen visCount rest
    else if e.slot ≥ s.capacity then (stStale, visCount)
    else if e.slot ∈ seen then (stDuplicate, visCount)
    else if (getSlot s e.slot).ph ≠ 1 then (stPhase, visCount)
    else checkFinishEntries s (e.slot :: seen) (visCount + 1) rest

def bindVisibleEntries (s : PoolState) : List BatchEntry → PoolState
  | [] => s
  | e :: rest =>
    let s' := if e.plan.visible then
      let sl := getSlot s e.slot
      setSlot s e.slot { sl with ph := 2 }
    else s
    bindVisibleEntries s' rest

def finishBatch (s : PoolState) (req : BatchRequest) (encFail : Nat) : BatchResult :=
  if req.status ≠ 0 then { status := req.status, nextState := s }
  else if req.visibleCount = 0 then { status := stOk, nextState := s }
  else if encFail ≠ 0 then { status := drawFailStatus encFail, nextState := s }
  else if s.activeOwner = 0 then { status := stClosed, nextState := s }
  else if s.capacity < 1 ∨ s.capacity > maxSlots then { status := stInput, nextState := s }
  else if req.count < 1 ∨ req.count > s.capacity ∨ req.entries.length ≠ req.count then
    { status := stInput, nextState := s }
  else
    let (err, vcount) := checkFinishEntries s [] 0 req.entries
    if err ≠ 0 then { status := err, nextState := s }
    else if vcount ≠ req.visibleCount then { status := stInput, nextState := s }
    else
      let vis := req.entries.map (fun e => e.plan.visible)
      let ns := bindVisibleEntries s req.entries
      { status := stOk, encoded := vcount, visible := vis, cmdAcq := vcount, nextState := ns }

/-! ## Helper Lemmas -/

private theorem drawFailStatus_ne_zero {f : Nat} (hf : f ≠ 0) : drawFailStatus f ≠ 0 := by
  match f with
  | 0 => contradiction
  | 1 | 2 | 3 | 4 | 5 => decide
  | _ + 6 => simp [drawFailStatus, stInput]

private theorem ticketGate_slot_lt {s : PoolState} {t : Ticket} (h : ticketGate s t = 0) :
    t.slot < s.capacity := by
  unfold ticketGate at h
  split at h
  · simp [stOwner] at h
  · split at h
    · simp [stStale] at h
    · omega

private theorem nodup_getElem_ne {α : Type} :
    ∀ {xs : List α}, xs.Nodup → ∀ {i j : Nat} (hi : i < xs.length) (hj : j < xs.length),
      i < j → xs[i] ≠ xs[j]
  | [], _, _, _, hi, _, _ => by simp at hi
  | x :: rest, hnd, i, j, hi, hj, hij => by
    rw [List.nodup_cons] at hnd
    cases i with
    | zero =>
      cases j with
      | zero => omega
      | succ k =>
        simp only [List.getElem_cons_zero, List.getElem_cons_succ]
        intro heq
        exact hnd.1 (heq ▸ List.getElem_mem _)
    | succ m =>
      cases j with
      | zero => omega
      | succ k =>
        simp only [List.getElem_cons_succ]
        exact nodup_getElem_ne hnd.2 (by simp at hi; omega) (by simp at hj; omega) (by omega)

private theorem layerError_eq_zero_iff (s : PoolState) (tw th : Nat) (seen : List Nat) (l : LayerInput) :
    layerError s tw th seen l = 0 ↔ LayerValid s tw th l ∧ l.ticket.slot ∉ seen := by
  unfold layerError LayerValid
  dsimp only
  constructor
  · intro h
    split at h
    · exact absurd h ‹_›
    · split at h
      · simp [stPhase] at h
      · split at h
        · simp [stDuplicate] at h
        · split at h
          · simp [stInput] at h
          · split at h
            · exact absurd h (drawFailStatus_ne_zero ‹_›)
            · refine ⟨⟨Classical.not_not.mp ‹_›, Classical.not_not.mp ‹_›, by omega,
                Classical.not_not.mp ‹_›, h⟩, ‹_›⟩
  · rintro ⟨⟨hg, hph, ha, hsf, hp⟩, hns⟩
    have ha' : ¬ l.alpha > 1 := by omega
    simp [hg, hph, hns, ha', hsf, hp]

private theorem layerError_congr_seen {s : PoolState} {tw th : Nat} {s1 s2 : List Nat} {l : LayerInput}
    (h : ∀ x, x ∈ s1 ↔ x ∈ s2) :
    layerError s tw th s1 l = layerError s tw th s2 l := by
  unfold layerError
  simp only [h]

private theorem prepareLayersAux_status_ok_iff (s : PoolState) (tw th : Nat)
    (layers : List LayerInput) :
    ∀ (seen : List Nat) (lastAlpha : Option Nat) (visCount binds : Nat) (acc : List BatchEntry),
      (prepareLayersAux s tw th seen lastAlpha visCount binds acc layers).status = 0 ↔
      (∀ l ∈ layers, LayerValid s tw th l) ∧
      (∀ l ∈ layers, l.ticket.slot ∉ seen) ∧
      (layers.map (fun l => l.ticket.slot)).Nodup := by
  induction layers with
  | nil =>
    intro seen lastAlpha visCount binds acc
    simp [prepareLayersAux, stOk]
  | cons l rest ih =>
    intro seen lastAlpha visCount binds acc
    simp only [prepareLayersAux]
    split
    · rename_i herr
      constructor
      · intro h; exact absurd h herr
      · rintro ⟨hv, hns, _⟩
        have h0 : layerError s tw th seen l = 0 :=
          (layerError_eq_zero_iff s tw th seen l).mpr ⟨hv l List.mem_cons_self, hns l List.mem_cons_self⟩
        exact absurd h0 herr
    · rename_i herr
      have h0 : layerError s tw th seen l = 0 := Classical.not_not.mp herr
      have ⟨hvl, hnsl⟩ := (layerError_eq_zero_iff s tw th seen l).mp h0
      rw [ih]
      constructor
      · rintro ⟨hvr, hnsr, hnd⟩
        refine ⟨?_, ?_, ?_⟩
        · intro x hx
          rcases List.mem_cons.mp hx with rfl | hx
          · exact hvl
          · exact hvr x hx
        · intro x hx
          rcases List.mem_cons.mp hx with rfl | hx
          · exact hnsl
          · intro hmem; exact hnsr x hx (List.mem_cons_of_mem _ hmem)
        · rw [List.map_cons, List.nodup_cons]
          refine ⟨?_, hnd⟩
          intro hmem
          rcases List.mem_map.mp hmem with ⟨x, hx, heq⟩
          exact hnsr x hx (heq ▸ List.mem_cons_self)
      · rintro ⟨hv, hns, hnd⟩
        rw [List.map_cons, List.nodup_cons] at hnd
        refine ⟨fun x hx => hv x (List.mem_cons_of_mem _ hx), ?_, hnd.2⟩
        intro x hx hmem
        rcases List.mem_cons.mp hmem with heq | hmem
        · exact hnd.1 (List.mem_map.mpr ⟨x, hx, heq⟩)
        · exact hns x (List.mem_cons_of_mem _ hx) hmem

private theorem prepareLayersAux_ok_eq (s : PoolState) (tw th : Nat)
    (layers : List LayerInput) :
    ∀ (seen : List Nat) (lastAlpha : Option Nat) (visCount binds : Nat) (acc : List BatchEntry),
      (∀ l ∈ layers, LayerValid s tw th l) →
      (∀ l ∈ layers, l.ticket.slot ∉ seen) →
      (layers.map (fun l => l.ticket.slot)).Nodup →
      prepareLayersAux s tw th seen lastAlpha visCount binds acc layers = {
        status := stOk,
        count := acc.length + layers.length,
        visibleCount := visCount + layers.countP (fun l => (planRegion tw th l.dest l.clip l.orientation).visible),
        pipelineBinds := binds + alphaRunsAux lastAlpha (visibleAlphas tw th layers),
        entries := acc.reverse ++ layers.map (fun l => ⟨l.ticket.slot, l.alpha, planRegion tw th l.dest l.clip l.orientation⟩)
      } := by
  induction layers with
  | nil =>
    intro seen lastAlpha visCount binds acc _ _ _
    simp [prepareLayersAux, visibleAlphas, alphaRunsAux]
  | cons l rest ih =>
    intro seen lastAlpha visCount binds acc hv hns hnd
    have hvl := hv l List.mem_cons_self
    have hnsl := hns l List.mem_cons_self
    have h0 : layerError s tw th seen l = 0 :=
      (layerError_eq_zero_iff s tw th seen l).mpr ⟨hvl, hnsl⟩
    rw [List.map_cons, List.nodup_cons] at hnd
    have hvr : ∀ x ∈ rest, LayerValid s tw th x := fun x hx => hv x (List.mem_cons_of_mem _ hx)
    have hnsr : ∀ x ∈ rest, x.ticket.slot ∉ l.ticket.slot :: seen := by
      intro x hx hmem
      rcases List.mem_cons.mp hmem with heq | hmem
      · exact hnd.1 (List.mem_map.mpr ⟨x, hx, heq⟩)
      · exact hns x (List.mem_cons_of_mem _ hx) hmem
    simp only [prepareLayersAux, h0, ne_eq, not_true_eq_false, ↓reduceIte]
    cases hvis : (planRegion tw th l.dest l.clip l.orientation).visible
    · simp only [Bool.false_eq_true, ↓reduceIte]
      rw [ih (l.ticket.slot :: seen) lastAlpha visCount binds
        (⟨l.ticket.slot, l.alpha, planRegion tw th l.dest l.clip l.orientation⟩ :: acc) hvr hnsr hnd.2]
      simp [visibleAlphas, hvis, Nat.add_left_comm, Nat.add_comm]
    · simp only [↓reduceIte]
      rw [ih (l.ticket.slot :: seen) (some l.alpha) (visCount + 1)
        (binds + if lastAlpha = some l.alpha then 0 else 1)
        (⟨l.ticket.slot, l.alpha, planRegion tw th l.dest l.clip l.orientation⟩ :: acc) hvr hnsr hnd.2]
      simp [visibleAlphas, hvis, alphaRunsAux, Nat.add_assoc, Nat.add_left_comm, Nat.add_comm]

private theorem prepareLayersAux_prefix_fail (s : PoolState) (tw th : Nat)
    (pfx : List LayerInput) (bad : LayerInput) (tail : List LayerInput) :
    ∀ (seen : List Nat) (lastAlpha : Option Nat) (visCount binds : Nat) (acc : List BatchEntry),
      (∀ l ∈ pfx, LayerValid s tw th l) →
      (∀ l ∈ pfx, l.ticket.slot ∉ seen) →
      (pfx.map (fun l => l.ticket.slot)).Nodup →
      layerError s tw th (pfx.map (fun l => l.ticket.slot) ++ seen) bad ≠ 0 →
      prepareLayersAux s tw th seen lastAlpha visCount binds acc (pfx ++ bad :: tail) =
        { status := layerError s tw th (pfx.map (fun l => l.ticket.slot) ++ seen) bad } := by
  induction pfx with
  | nil =>
    intro seen lastAlpha visCount binds acc _ _ _ hbad
    simp only [List.nil_append, List.map_nil] at hbad ⊢
    simp [prepareLayersAux, hbad]
  | cons l rest ih =>
    intro seen lastAlpha visCount binds acc hv hns hnd hbad
    have hvl := hv l List.mem_cons_self
    have hnsl := hns l List.mem_cons_self
    have h0 : layerError s tw th seen l = 0 :=
      (layerError_eq_zero_iff s tw th seen l).mpr ⟨hvl, hnsl⟩
    rw [List.map_cons, List.nodup_cons] at hnd
    have hvr : ∀ x ∈ rest, LayerValid s tw th x := fun x hx => hv x (List.mem_cons_of_mem _ hx)
    have hnsr : ∀ x ∈ rest, x.ticket.slot ∉ l.ticket.slot :: seen := by
      intro x hx hmem
      rcases List.mem_cons.mp hmem with heq | hmem
      · exact hnd.1 (List.mem_map.mpr ⟨x, hx, heq⟩)
      · exact hns x (List.mem_cons_of_mem _ hx) hmem
    have hseen_eq : ∀ x, x ∈ rest.map (fun a => a.ticket.slot) ++ l.ticket.slot :: seen ↔
        x ∈ (l :: rest).map (fun a => a.ticket.slot) ++ seen := by
      intro x
      simp only [List.map_cons, List.mem_append, List.mem_cons]
      constructor
      · rintro (h | h | h)
        · exact Or.inl (Or.inr h)
        · exact Or.inl (Or.inl h)
        · exact Or.inr h
      · rintro ((h | h) | h)
        · exact Or.inr (Or.inl h)
        · exact Or.inl h
        · exact Or.inr (Or.inr h)
    have hcongr : layerError s tw th (rest.map (fun a => a.ticket.slot) ++ l.ticket.slot :: seen) bad =
        layerError s tw th ((l :: rest).map (fun a => a.ticket.slot) ++ seen) bad :=
      layerError_congr_seen hseen_eq
    simp only [List.cons_append, prepareLayersAux, h0, ne_eq, not_true_eq_false, ↓reduceIte]
    rw [ih (l.ticket.slot :: seen) _ _ _ _ hvr hnsr hnd.2 (hcongr.symm ▸ hbad), hcongr]

private theorem alphaRunsAux_le (alphas : List Nat) :
    ∀ (prev : Option Nat), alphaRunsAux prev alphas ≤ alphas.length := by
  induction alphas with
  | nil => intro _; simp [alphaRunsAux]
  | cons a rest ih =>
    intro prev
    simp only [alphaRunsAux, List.length_cons]
    have h := ih (some a)
    split <;> omega

private theorem alphaRunsAux_pos {a : Nat} {rest : List Nat} :
    1 ≤ alphaRunsAux none (a :: rest) := by
  simp [alphaRunsAux]

private theorem alphaRunsAux_const (a : Nat) (xs : List Nat) :
    (∀ x ∈ xs, x = a) → alphaRunsAux (some a) xs = 0 := by
  induction xs with
  | nil => intro _; simp [alphaRunsAux]
  | cons x rest ih =>
    intro h
    have hx : x = a := h x List.mem_cons_self
    subst hx
    simp only [alphaRunsAux, ↓reduceIte, Nat.zero_add]
    exact ih (fun y hy => h y (List.mem_cons_of_mem _ hy))

private theorem visibleAlphas_length (tw th : Nat) (layers : List LayerInput) :
    (visibleAlphas tw th layers).length =
      layers.countP (fun l => (planRegion tw th l.dest l.clip l.orientation).visible) := by
  induction layers with
  | nil => simp [visibleAlphas]
  | cons l rest ih =>
    simp only [visibleAlphas, List.filterMap_cons, List.countP_cons]
    cases (planRegion tw th l.dest l.clip l.orientation).visible <;> simp [← ih, visibleAlphas]

private theorem countP_set_eq {α : Type} (p : α → Bool) (xs : List α) (i : Nat) (v : α)
    (hi : i < xs.length) :
    (xs.set i v).countP p + (if p xs[i] then 1 else 0) =
      xs.countP p + (if p v then 1 else 0) := by
  induction xs generalizing i with
  | nil => simp at hi
  | cons x rest ih =>
    cases i with
    | zero =>
      simp only [List.set_cons_zero, List.countP_cons, List.getElem_cons_zero]
      omega
    | succ j =>
      simp only [List.set_cons_succ, List.countP_cons, List.getElem_cons_succ]
      have hj : j < rest.length := by simp at hi; omega
      have h := ih j hj
      omega

private theorem getSlot_setSlot (s : PoolState) (i j : Nat) (v : Slot)
    (hi : i < s.slots.length) :
    getSlot (setSlot s i v) j = if j = i then v else getSlot s j := by
  unfold getSlot setSlot
  by_cases heq : j = i
  · subst heq
    simp [List.getD_eq_getElem?_getD, List.getElem?_set_self hi]
  · simp [List.getD_eq_getElem?_getD, List.getElem?_set_ne (Ne.symm heq), heq]

private theorem checkFinishEntries_ok (s : PoolState) (entries : List BatchEntry) :
    ∀ (seen : List Nat) (vc : Nat),
      (∀ e ∈ entries, e.plan.visible = true → e.slot < s.capacity ∧ (getSlot s e.slot).ph = 1) →
      (∀ e ∈ entries, e.slot ∉ seen) →
      (entries.map (fun e => e.slot)).Nodup →
      checkFinishEntries s seen vc entries =
        (stOk, vc + entries.countP (fun e => e.plan.visible)) := by
  induction entries with
  | nil =>
    intro seen vc _ _ _
    simp [checkFinishEntries]
  | cons e rest ih =>
    intro seen vc hv hns hnd
    rw [List.map_cons, List.nodup_cons] at hnd
    have hvr : ∀ x ∈ rest, x.plan.visible = true → x.slot < s.capacity ∧ (getSlot s x.slot).ph = 1 :=
      fun x hx => hv x (List.mem_cons_of_mem _ hx)
    simp only [checkFinishEntries, List.countP_cons]
    cases hvis : e.plan.visible
    · simp only [Bool.not_false, ↓reduceIte]
      rw [ih seen vc hvr (fun x hx => hns x (List.mem_cons_of_mem _ hx)) hnd.2]
      simp
    · simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte]
      have ⟨hlt, hph⟩ := hv e List.mem_cons_self hvis
      have hge : ¬ e.slot ≥ s.capacity := by omega
      have hnse : e.slot ∉ seen := hns e List.mem_cons_self
      have hnsr : ∀ x ∈ rest, x.slot ∉ e.slot :: seen := by
        intro x hx hmem
        rcases List.mem_cons.mp hmem with heq | hmem
        · exact hnd.1 (List.mem_map.mpr ⟨x, hx, heq⟩)
        · exact hns x (List.mem_cons_of_mem _ hx) hmem
      simp only [hge, ↓reduceIte, hnse, hph, ne_eq, not_true_eq_false]
      rw [ih (e.slot :: seen) (vc + 1) hvr hnsr hnd.2]
      simp [Nat.add_assoc, Nat.add_comm]

private theorem bindVisibleEntries_props (entries : List BatchEntry) :
    ∀ (s : PoolState),
      WellFormed s →
      (∀ e ∈ entries, e.plan.visible = true → e.slot < s.capacity ∧ (getSlot s e.slot).ph = 1) →
      (entries.map (fun e => e.slot)).Nodup →
      let ns := bindVisibleEntries s entries
      WellFormed ns ∧
      ns.lastEpoch = s.lastEpoch ∧
      ns.activeOwner = s.activeOwner ∧
      ns.capacity = s.capacity ∧
      liveInput ns = liveInput s ∧
      liveImage ns = liveImage s ∧
      liveCmd ns = liveCmd s + entries.countP (fun e => e.plan.visible) ∧
      ∀ i : Nat, i < maxSlots →
        getSlot ns i =
          if ∃ e ∈ entries, e.slot = i ∧ e.plan.visible = true then
            { getSlot s i with ph := 2 }
          else
            getSlot s i := by
  induction entries with
  | nil =>
    intro s hwf _ _
    simp [bindVisibleEntries, hwf]
  | cons e rest ih =>
    intro s hwf hv hnd
    rw [List.map_cons, List.nodup_cons] at hnd
    simp only [bindVisibleEntries, List.countP_cons]
    cases hvis : e.plan.visible
    · simp only [Bool.false_eq_true, ↓reduceIte, Nat.add_zero]
      have hvr : ∀ x ∈ rest, x.plan.visible = true → x.slot < s.capacity ∧ (getSlot s x.slot).ph = 1 :=
        fun x hx => hv x (List.mem_cons_of_mem _ hx)
      have ⟨hwf', hle, hao, hcap, hin, him, hcm, hget⟩ := ih s hwf hvr hnd.2
      refine ⟨hwf', hle, hao, hcap, hin, him, hcm, ?_⟩
      intro i hi
      rw [hget i hi]
      have hex : (∃ x ∈ e :: rest, x.slot = i ∧ x.plan.visible = true) ↔
          (∃ x ∈ rest, x.slot = i ∧ x.plan.visible = true) := by
        constructor
        · rintro ⟨x, hx, h1, h2⟩
          rcases List.mem_cons.mp hx with rfl | hx
          · simp [hvis] at h2
          · exact ⟨x, hx, h1, h2⟩
        · rintro ⟨x, hx, h1, h2⟩
          exact ⟨x, List.mem_cons_of_mem _ hx, h1, h2⟩
      simp only [hex]
    · simp only [↓reduceIte]
      have ⟨hlt, hph⟩ := hv e List.mem_cons_self hvis
      have hlen : s.slots.length = maxSlots := hwf.1
      have hcap_le : s.capacity ≤ maxSlots := hwf.2.2.1
      have helt : e.slot < s.slots.length := by omega
      let s1 := setSlot s e.slot { getSlot s e.slot with ph := 2 }
      have hget1 : ∀ j, getSlot s1 j = if j = e.slot then { getSlot s e.slot with ph := 2 } else getSlot s j :=
        fun j => getSlot_setSlot s e.slot j _ helt
      have hwf1 : WellFormed s1 := by
        obtain ⟨h1, h2, h3, h4, h5, h6⟩ := hwf
        refine ⟨by simp [s1, setSlot, h1], h2, h3, h4, h5, ?_⟩
        intro i hi
        rw [hget1 i]
        by_cases heq : i = e.slot
        · subst heq
          have ⟨_, _, hnz⟩ := h6 e.slot hi
          have ⟨hpa, hgn⟩ := hnz (by omega)
          simp only [↓reduceIte]
          have hlt1 : e.slot < s1.capacity := hlt
          refine ⟨fun hge => absurd hge (by omega), fun h => by simp at h, fun _ => ⟨hpa, hgn⟩⟩
        · simp only [heq, ↓reduceIte]
          exact h6 i hi
      have hvr1 : ∀ x ∈ rest, x.plan.visible = true → x.slot < s1.capacity ∧ (getSlot s1 x.slot).ph = 1 := by
        intro x hx hxv
        have ⟨hxlt, hxph⟩ := hv x (List.mem_cons_of_mem _ hx) hxv
        have hne : x.slot ≠ e.slot := fun heq => hnd.1 (List.mem_map.mpr ⟨x, hx, heq⟩)
        refine ⟨hxlt, ?_⟩
        simp only [hget1 x.slot, hne, ↓reduceIte]
        exact hxph
      have hget_elem : s.slots[e.slot] = getSlot s e.slot := by
        unfold getSlot
        simp [List.getD_eq_getElem?_getD, helt]
      have hin1 : liveInput s1 = liveInput s := by
        have hc := countP_set_eq (fun sl : Slot => sl.ph != 0) s.slots e.slot
          { getSlot s e.slot with ph := 2 } helt
        rw [hget_elem, hph] at hc
        change liveInput s1 + (if (1 != 0) = true then 1 else 0) =
          liveInput s + (if (2 != 0) = true then 1 else 0) at hc
        have hc1 : (if (1 != 0) = true then 1 else 0) = 1 := by decide
        have hc2 : (if (2 != 0) = true then 1 else 0) = 1 := by decide
        rw [hc1, hc2] at hc
        omega
      have him1 : liveImage s1 = liveImage s := hin1
      have hcm1 : liveCmd s1 = liveCmd s + 1 := by
        have hc := countP_set_eq (fun sl : Slot => sl.ph >= 2) s.slots e.slot
          { getSlot s e.slot with ph := 2 } helt
        rw [hget_elem, hph] at hc
        change liveCmd s1 + (if (1 >= 2) = true then 1 else 0) =
          liveCmd s + (if (2 >= 2) = true then 1 else 0) at hc
        have hc1 : (if (1 >= 2) = true then 1 else 0) = 0 := by decide
        have hc2 : (if (2 >= 2) = true then 1 else 0) = 1 := by decide
        rw [hc1, hc2] at hc
        omega
      have ⟨hwf', hle, hao, hcap, hin, him, hcm, hget⟩ := ih s1 hwf1 hvr1 hnd.2
      refine ⟨hwf', hle, hao, hcap, hin.trans hin1, him.trans him1, ?_, ?_⟩
      · change liveCmd (bindVisibleEntries s1 rest) = liveCmd s + (List.countP (fun e => e.plan.visible) rest + 1)
        rw [hcm, hcm1]
        omega
      · intro i hi
        rw [hget i hi]
        by_cases heq : i = e.slot
        · subst heq
          have hnot_rest : ¬ ∃ x ∈ rest, x.slot = e.slot ∧ x.plan.visible = true := by
            rintro ⟨x, hx, hxs, _⟩
            exact hnd.1 (List.mem_map.mpr ⟨x, hx, hxs⟩)
          have h_in_cons : ∃ x ∈ e :: rest, x.slot = e.slot ∧ x.plan.visible = true :=
            ⟨e, List.mem_cons_self, rfl, hvis⟩
          simp only [hnot_rest, ↓reduceIte, h_in_cons, hget1 e.slot]
        · have hex : (∃ x ∈ e :: rest, x.slot = i ∧ x.plan.visible = true) ↔
              (∃ x ∈ rest, x.slot = i ∧ x.plan.visible = true) := by
            constructor
            · rintro ⟨x, hx, h1, h2⟩
              rcases List.mem_cons.mp hx with rfl | hx
              · exact absurd h1.symm heq
              · exact ⟨x, hx, h1, h2⟩
            · rintro ⟨x, hx, h1, h2⟩
              exact ⟨x, List.mem_cons_of_mem _ hx, h1, h2⟩
          simp only [hget1 i, heq, ↓reduceIte, hex]

/-! ## Audited Theorem Inventory (12 Universally-Quantified Theorems) -/

/-- 1. Closed pool (`activeOwner = 0`) rejects with `Closed (2)`, preserving state and `cmdAcq = 0`. -/
theorem batch_closed_rejected (s : PoolState) (frameFail tw th encFail : Nat) (layers : List LayerInput)
    (hclosed : s.activeOwner = 0) :
    let req := prepareBatch s frameFail tw th layers
    let res := finishBatch s req encFail
    req.status = stClosed ∧ res.status = stClosed ∧ res.nextState = s ∧
    res.encoded = 0 ∧ res.visible = [] ∧ res.cmdAcq = 0 := by
  simp [prepareBatch, finishBatch, hclosed, stClosed]

/-- 2. Live pool with invalid capacity or layer count rejects with `Input (4)`, preserving state. -/
theorem batch_count_bounds (s : PoolState) (frameFail tw th encFail : Nat) (layers : List LayerInput)
    (hlive : s.activeOwner ≠ 0)
    (hbad : s.capacity < 1 ∨ s.capacity > maxSlots ∨ layers = [] ∨
            layers.length > s.capacity ∨ layers.length > maxSlots) :
    let req := prepareBatch s frameFail tw th layers
    let res := finishBatch s req encFail
    req.status = stInput ∧ res.status = stInput ∧ res.nextState = s ∧
    res.encoded = 0 ∧ res.visible = [] ∧ res.cmdAcq = 0 := by
  have hcond : s.capacity < 1 ∨ s.capacity > maxSlots ∨ layers.isEmpty = true ∨
      layers.length > s.capacity ∨ layers.length > maxSlots := by
    rcases hbad with h | h | rfl | h | h
    · exact Or.inl h
    · exact Or.inr (Or.inl h)
    · exact Or.inr (Or.inr (Or.inl rfl))
    · exact Or.inr (Or.inr (Or.inr (Or.inl h)))
    · exact Or.inr (Or.inr (Or.inr (Or.inr h)))
  have hreq : prepareBatch s frameFail tw th layers = { status := stInput } := by
    unfold prepareBatch
    simp only [hlive, hcond, ↓reduceIte]
  dsimp only
  rw [hreq]
  simp [finishBatch, stInput]

/-- 3. Live pool with valid count and `frameFail ≠ 0` rejects with `drawFailStatus frameFail`
    regardless of target extents `(tw, th)` or layer validity/visibility. -/
theorem batch_frame_precedence (s : PoolState) (frameFail tw th encFail : Nat) (layers : List LayerInput)
    (hlive : s.activeOwner ≠ 0)
    (hcapLo : 1 ≤ s.capacity) (hcapHi : s.capacity ≤ maxSlots)
    (hlenLo : 1 ≤ layers.length) (hlenHi : layers.length ≤ s.capacity)
    (hff : frameFail ≠ 0) :
    let req := prepareBatch s frameFail tw th layers
    let res := finishBatch s req encFail
    req.status = drawFailStatus frameFail ∧ res.status = drawFailStatus frameFail ∧
    res.nextState = s ∧ res.encoded = 0 ∧ res.visible = [] ∧ res.cmdAcq = 0 := by
  have hne : layers.isEmpty = false := by
    cases layers with
    | nil => simp at hlenLo
    | cons _ _ => rfl
  have hno_cnt : ¬ (s.capacity < 1 ∨ s.capacity > maxSlots ∨ layers.isEmpty = true ∨
      layers.length > s.capacity ∨ layers.length > maxSlots) := by
    simp only [hne, Bool.false_eq_true, false_or, maxSlots] at *
    omega
  have hdf : drawFailStatus frameFail ≠ 0 := drawFailStatus_ne_zero hff
  have hreq : prepareBatch s frameFail tw th layers = { status := drawFailStatus frameFail } := by
    unfold prepareBatch
    have hff' : (frameFail ≠ 0) = True := eq_true hff
    simp only [hlive, hno_cnt, hff', ↓reduceIte]
  dsimp only
  rw [hreq]
  simp [finishBatch, hdf]

/-- 4. Live pool with valid count, `frameFail = 0`, and out-of-range target extent rejects with
    `Target (19)` regardless of layer validity or visibility (Priority 8 > Priority 9). -/
theorem batch_target_extent_precedence (s : PoolState) (tw th encFail : Nat) (layers : List LayerInput)
    (hlive : s.activeOwner ≠ 0)
    (hcapLo : 1 ≤ s.capacity) (hcapHi : s.capacity ≤ maxSlots)
    (hlenLo : 1 ≤ layers.length) (hlenHi : layers.length ≤ s.capacity)
    (hbadTarget : tw < 1 ∨ tw > maxAxis ∨ th < 1 ∨ th > maxAxis) :
    let req := prepareBatch s 0 tw th layers
    let res := finishBatch s req encFail
    req.status = stTarget ∧ res.status = stTarget ∧
    res.nextState = s ∧ res.encoded = 0 ∧ res.visible = [] ∧ res.cmdAcq = 0 := by
  have hne : layers.isEmpty = false := by
    cases layers with
    | nil => simp at hlenLo
    | cons _ _ => rfl
  have hno_cnt : ¬ (s.capacity < 1 ∨ s.capacity > maxSlots ∨ layers.isEmpty = true ∨
      layers.length > s.capacity ∨ layers.length > maxSlots) := by
    simp only [hne, Bool.false_eq_true, false_or, maxSlots] at *
    omega
  have hreq : prepareBatch s 0 tw th layers = { status := stTarget } := by
    unfold prepareBatch
    simp only [hlive, hno_cnt, ne_eq, not_true_eq_false, hbadTarget, ↓reduceIte]
  dsimp only
  rw [hreq]
  simp [finishBatch, stTarget]

/-- 5. `prepareBatch` succeeds (`status = 0`) iff `BatchEligible` holds for the frame and all layers. -/
theorem batch_prepare_ok_iff_eligible (s : PoolState) (frameFail tw th : Nat) (layers : List LayerInput) :
    (prepareBatch s frameFail tw th layers).status = 0 ↔
    BatchEligible s frameFail tw th layers := by
  unfold prepareBatch BatchEligible
  split
  · rename_i h1
    simp [h1, stClosed]
  · rename_i h1
    split
    · rename_i h2
      constructor
      · intro h; simp [stInput] at h
      · rintro ⟨_, hc1, hc2, hl1, hl2, _⟩
        have hne : layers.isEmpty = false := by
          cases layers with
          | nil => simp at hl1
          | cons _ _ => rfl
        simp only [hne, Bool.false_eq_true, false_or, maxSlots] at h2 hc2
        omega
    · rename_i h2
      have hne : layers.isEmpty = false := by
        cases he : layers.isEmpty
        · rfl
        · exact absurd (Or.inr (Or.inr (Or.inl he))) h2
      have hlenLo : 1 ≤ layers.length := by
        cases layers with
        | nil => simp at hne
        | cons _ _ => simp
      split
      · rename_i h3
        constructor
        · intro h; exact absurd h (drawFailStatus_ne_zero h3)
        · rintro ⟨_, _, _, _, _, hff, _⟩; exact absurd hff h3
      · rename_i h3
        have hff : frameFail = 0 := Classical.not_not.mp h3
        split
        · rename_i h4
          constructor
          · intro h; simp [stTarget] at h
          · rintro ⟨_, _, _, _, _, _, htw1, htw2, hth1, hth2, _⟩
            dsimp [maxAxis] at *; omega
        · rename_i h4
          rw [prepareLayersAux_status_ok_iff]
          constructor
          · rintro ⟨hv, _, hnd⟩
            simp only [hne, Bool.false_eq_true, false_or, maxSlots, maxAxis] at *
            exact ⟨h1, by omega, by omega, hlenLo, by omega, hff,
              by omega, by omega, by omega, by omega, hv, hnd⟩
          · rintro ⟨_, _, _, _, _, _, _, _, _, _, hv, hnd⟩
            exact ⟨hv, fun _ _ => List.not_mem_nil, hnd⟩

/-- 6. Deterministic index-order first-failure precedence on valid frame and target extents. -/
theorem batch_first_failure_precedence (s : PoolState) (tw th : Nat)
    (pfx : List LayerInput) (bad : LayerInput) (tail : List LayerInput)
    (hlive : s.activeOwner ≠ 0)
    (hcapLo : 1 ≤ s.capacity) (hcapHi : s.capacity ≤ maxSlots)
    (hlenHi : (pfx ++ bad :: tail).length ≤ s.capacity)
    (htwLo : 1 ≤ tw) (htwHi : tw ≤ maxAxis)
    (hthLo : 1 ≤ th) (hthHi : th ≤ maxAxis)
    (hpfxValid : ∀ l ∈ pfx, LayerValid s tw th l)
    (hpfxNodup : (pfx.map (fun l => l.ticket.slot)).Nodup)
    (hbad : layerError s tw th (pfx.map (fun l => l.ticket.slot)) bad ≠ 0) :
    (prepareBatch s 0 tw th (pfx ++ bad :: tail)).status =
      layerError s tw th (pfx.map (fun l => l.ticket.slot)) bad := by
  have hne : (pfx ++ bad :: tail).isEmpty = false := by
    cases pfx <;> rfl
  have hno_cnt : ¬ (s.capacity < 1 ∨ s.capacity > maxSlots ∨ (pfx ++ bad :: tail).isEmpty = true ∨
      (pfx ++ bad :: tail).length > s.capacity ∨ (pfx ++ bad :: tail).length > maxSlots) := by
    simp only [hne, Bool.false_eq_true, false_or, maxSlots] at *
    omega
  have hno_tgt : ¬ (tw < 1 ∨ tw > maxAxis ∨ th < 1 ∨ th > maxAxis) := by
    dsimp [maxAxis] at *; omega
  have hprep : prepareBatch s 0 tw th (pfx ++ bad :: tail) =
      prepareLayersAux s tw th [] none 0 0 [] (pfx ++ bad :: tail) := by
    unfold prepareBatch
    simp only [hlive, hno_cnt, ne_eq, not_true_eq_false, hno_tgt, ↓reduceIte]
  rw [hprep]
  have hbad' : layerError s tw th (pfx.map (fun l => l.ticket.slot) ++ []) bad ≠ 0 := by
    simpa using hbad
  rw [prepareLayersAux_prefix_fail s tw th pfx bad tail [] none 0 0 []
    hpfxValid (fun _ _ => List.not_mem_nil) hpfxNodup hbad']
  simp

/-- 7. Any batch containing two distinct indices targeting the same slot is rejected
    (including when either or both layers clip empty). -/
theorem batch_duplicate_slot_rejected (s : PoolState) (frameFail tw th : Nat)
    (layers : List LayerInput) (i j : Nat) (li lj : LayerInput)
    (hij : i < j)
    (hi : layers[i]? = some li)
    (hj : layers[j]? = some lj)
    (hsame : li.ticket.slot = lj.ticket.slot) :
    (prepareBatch s frameFail tw th layers).status ≠ 0 := by
  intro hok
  have helig := (batch_prepare_ok_iff_eligible s frameFail tw th layers).mp hok
  have hnd : (layers.map (fun l => l.ticket.slot)).Nodup := helig.2.2.2.2.2.2.2.2.2.2.2
  have hi_lt : i < layers.length := (List.getElem?_eq_some_iff.mp hi).1
  have hj_lt : j < layers.length := (List.getElem?_eq_some_iff.mp hj).1
  have hmi : (layers.map (fun l => l.ticket.slot))[i]'(by simpa using hi_lt) = li.ticket.slot := by
    have hli : layers[i]'hi_lt = li := (List.getElem?_eq_some_iff.mp hi).2
    simp [hli]
  have hmj : (layers.map (fun l => l.ticket.slot))[j]'(by simpa using hj_lt) = lj.ticket.slot := by
    have hlj : layers[j]'hj_lt = lj := (List.getElem?_eq_some_iff.mp hj).2
    simp [hlj]
  have hneq := nodup_getElem_ne hnd (by simpa using hi_lt) (by simpa using hj_lt) hij
  exact hneq (by rw [hmi, hmj, hsame])

private theorem prepareBatch_of_eligible (s : PoolState) (frameFail tw th : Nat)
    (layers : List LayerInput) (helig : BatchEligible s frameFail tw th layers) :
    prepareBatch s frameFail tw th layers = {
      status := stOk,
      count := layers.length,
      visibleCount := layers.countP (fun l => (planRegion tw th l.dest l.clip l.orientation).visible),
      pipelineBinds := alphaRunsAux none (visibleAlphas tw th layers),
      entries := layers.map (fun l => ⟨l.ticket.slot, l.alpha, planRegion tw th l.dest l.clip l.orientation⟩)
    } := by
  obtain ⟨hlive, hc1, hc2, hl1, hl2, hff, htw1, htw2, hth1, hth2, hv, hnd⟩ := helig
  have hne : layers.isEmpty = false := by
    cases layers with
    | nil => simp at hl1
    | cons _ _ => rfl
  have hno_cnt : ¬ (s.capacity < 1 ∨ s.capacity > maxSlots ∨ layers.isEmpty = true ∨
      layers.length > s.capacity ∨ layers.length > maxSlots) := by
    simp only [hne, Bool.false_eq_true, false_or, maxSlots] at *
    omega
  have hno_tgt : ¬ (tw < 1 ∨ tw > maxAxis ∨ th < 1 ∨ th > maxAxis) := by
    dsimp [maxAxis] at *; omega
  have hprep : prepareBatch s frameFail tw th layers =
      prepareLayersAux s tw th [] none 0 0 [] layers := by
    unfold prepareBatch
    simp only [hlive, hno_cnt, hff, ne_eq, not_true_eq_false, hno_tgt, ↓reduceIte]
  rw [hprep, prepareLayersAux_ok_eq s tw th layers [] none 0 0 [] hv (fun _ _ => List.not_mem_nil) hnd]
  simp

/-- 8. Eligible all-hidden batch has `visibleCount = 0`, `pipelineBinds = 0`, and `finishBatch`
    is a no-op returning `Ok`, `encoded = 0`, `cmdAcq = 0`, `nextState = s` regardless of `encFail`. -/
theorem batch_all_hidden_noop (s : PoolState) (frameFail tw th : Nat) (layers : List LayerInput)
    (helig : BatchEligible s frameFail tw th layers)
    (hhidden : ∀ l ∈ layers, (planRegion tw th l.dest l.clip l.orientation).visible = false) :
    let req := prepareBatch s frameFail tw th layers
    req.status = stOk ∧ req.visibleCount = 0 ∧ req.pipelineBinds = 0 ∧
    ∀ encFail : Nat, finishBatch s req encFail = { status := stOk, encoded := 0, visible := [], cmdAcq := 0, nextState := s } := by
  have hcnt : layers.countP (fun l => (planRegion tw th l.dest l.clip l.orientation).visible) = 0 := by
    rw [List.countP_eq_zero]
    intro l hl
    simp [hhidden l hl]
  have hva : visibleAlphas tw th layers = [] := by
    have hlen := visibleAlphas_length tw th layers
    rw [hcnt] at hlen
    exact List.eq_nil_of_length_eq_zero hlen
  have hreq : prepareBatch s frameFail tw th layers = {
      status := stOk,
      count := layers.length,
      visibleCount := 0,
      pipelineBinds := 0,
      entries := layers.map (fun l => ⟨l.ticket.slot, l.alpha, planRegion tw th l.dest l.clip l.orientation⟩)
    } := by
    rw [prepareBatch_of_eligible s frameFail tw th layers helig, hcnt, hva]
    rfl
  refine ⟨by rw [hreq], by rw [hreq], by rw [hreq], ?_⟩
  intro encFail
  rw [hreq]
  simp [finishBatch, stOk]

/-- 9. Prepared visible batch with `encFail ≠ 0` rolls back cleanly with `drawFailStatus encFail`. -/
theorem batch_encoder_rollback (s : PoolState) (frameFail tw th encFail : Nat) (layers : List LayerInput)
    (hok : (prepareBatch s frameFail tw th layers).status = 0)
    (hvis : (prepareBatch s frameFail tw th layers).visibleCount > 0)
    (hef : encFail ≠ 0) :
    finishBatch s (prepareBatch s frameFail tw th layers) encFail =
      { status := drawFailStatus encFail, encoded := 0, visible := [], cmdAcq := 0, nextState := s } := by
  have hvc : (prepareBatch s frameFail tw th layers).visibleCount ≠ 0 := by omega
  unfold finishBatch
  simp [hok, hvc, hef]

/-- 10. Eligible visible batch with `encFail = 0` commits atomically, preserves `WellFormed`,
    conserves `liveInput`/`liveImage`, increases `liveCmd` by `cmdAcq = encoded`, transitions
    visible slots `Ready -> Bound`, and leaves hidden/unreferenced slots unchanged. -/
theorem batch_commit_transition_and_conservation (s : PoolState) (frameFail tw th : Nat)
    (layers : List LayerInput)
    (hwf : WellFormed s)
    (helig : BatchEligible s frameFail tw th layers)
    (hvis : (prepareBatch s frameFail tw th layers).visibleCount > 0) :
    let req := prepareBatch s frameFail tw th layers
    let res := finishBatch s req 0
    res.status = stOk ∧
    res.encoded = req.visibleCount ∧
    res.visible = layers.map (fun l => (planRegion tw th l.dest l.clip l.orientation).visible) ∧
    res.cmdAcq = res.encoded ∧
    WellFormed res.nextState ∧
    liveInput res.nextState = liveInput s ∧
    liveImage res.nextState = liveImage s ∧
    liveCmd res.nextState = liveCmd s + res.cmdAcq ∧
    ∀ i : Nat, i < maxSlots →
      getSlot res.nextState i =
        if ∃ l ∈ layers, l.ticket.slot = i ∧ (planRegion tw th l.dest l.clip l.orientation).visible = true then
          { getSlot s i with ph := 2 }
        else
          getSlot s i := by
  have hreq := prepareBatch_of_eligible s frameFail tw th layers helig
  obtain ⟨hlive, hc1, hc2, hl1, hl2, _, _, _, _, _, hv, hnd⟩ := helig
  let entries := layers.map (fun l => BatchEntry.mk l.ticket.slot l.alpha (planRegion tw th l.dest l.clip l.orientation))
  have hvc_pos : layers.countP (fun l => (planRegion tw th l.dest l.clip l.orientation).visible) > 0 := by
    rw [hreq] at hvis; exact hvis
  have hent_valid : ∀ e ∈ entries, e.plan.visible = true → e.slot < s.capacity ∧ (getSlot s e.slot).ph = 1 := by
    intro e he _
    rcases List.mem_map.mp he with ⟨l, hl, rfl⟩
    have hvl := hv l hl
    exact ⟨ticketGate_slot_lt hvl.1, hvl.2.1⟩
  have hent_nodup : (entries.map (fun e => e.slot)).Nodup := by
    have hmap : entries.map (fun e => e.slot) = layers.map (fun l => l.ticket.slot) := by
      simp [entries, List.map_map, Function.comp_def]
    rw [hmap]; exact hnd
  have hent_cnt : entries.countP (fun e => e.plan.visible) =
      layers.countP (fun l => (planRegion tw th l.dest l.clip l.orientation).visible) := by
    simp [entries, List.countP_map, Function.comp_def]
  have hchk : checkFinishEntries s [] 0 entries =
      (stOk, entries.countP (fun e => e.plan.visible)) := by
    have h := checkFinishEntries_ok s entries [] 0 hent_valid (fun _ _ => List.not_mem_nil) hent_nodup
    simpa using h
  have hres : finishBatch s (prepareBatch s frameFail tw th layers) 0 = {
      status := stOk,
      encoded := entries.countP (fun e => e.plan.visible),
      visible := entries.map (fun e => e.plan.visible),
      cmdAcq := entries.countP (fun e => e.plan.visible),
      nextState := bindVisibleEntries s entries
    } := by
    rw [hreq]
    unfold finishBatch
    have hvc_ne : layers.countP (fun l => (planRegion tw th l.dest l.clip l.orientation).visible) ≠ 0 := by omega
    have hcap_ok : ¬ (s.capacity < 1 ∨ s.capacity > maxSlots) := by dsimp [maxSlots] at *; omega
    have hlen_ok : ¬ (layers.length < 1 ∨ layers.length > s.capacity ∨ entries.length ≠ layers.length) := by
      have helen : entries.length = layers.length := by simp [entries]
      omega
    have hst : stOk = 0 := rfl
    change (if stOk ≠ 0 then _
      else if layers.countP (fun (l : LayerInput) => (planRegion tw th l.dest l.clip l.orientation).visible) = 0 then _
      else if (0 : Nat) ≠ 0 then _
      else if s.activeOwner = 0 then _
      else if s.capacity < 1 ∨ s.capacity > maxSlots then _
      else if layers.length < 1 ∨ layers.length > s.capacity ∨ entries.length ≠ layers.length then _
      else
        let (err, vcount) := checkFinishEntries s [] 0 entries
        if err ≠ 0 then _
        else if vcount ≠ layers.countP (fun (l : LayerInput) => (planRegion tw th l.dest l.clip l.orientation).visible) then _
        else _) = _
    simp only [hst, ne_eq, not_true_eq_false, ↓reduceIte, hvc_ne, hlive, hcap_ok, hlen_ok, hchk, hent_cnt]
    change ({
      status := stOk,
      encoded := (checkFinishEntries s [] 0 entries).snd,
      visible := entries.map (fun e => e.plan.visible),
      cmdAcq := (checkFinishEntries s [] 0 entries).snd,
      nextState := bindVisibleEntries s entries
    } : BatchResult) = _
    rw [hchk]
    simp [stOk, hent_cnt]
  have ⟨hwf', _, _, _, hin, him, hcm, hget⟩ := bindVisibleEntries_props entries s hwf hent_valid hent_nodup
  have hvis_map : entries.map (fun e => e.plan.visible) =
      layers.map (fun l => (planRegion tw th l.dest l.clip l.orientation).visible) := by
    simp [entries, List.map_map, Function.comp_def]
  dsimp only
  rw [hres, hreq]
  dsimp only
  rw [hent_cnt, hvis_map]
  refine ⟨rfl, rfl, rfl, rfl, hwf', hin, him, ?_, ?_⟩
  · rw [← hent_cnt]; exact hcm
  · intro i hi
    rw [hget i hi]
    have hex : (∃ e ∈ entries, e.slot = i ∧ e.plan.visible = true) ↔
        (∃ l ∈ layers, l.ticket.slot = i ∧ (planRegion tw th l.dest l.clip l.orientation).visible = true) := by
      constructor
      · rintro ⟨e, he, h1, h2⟩
        rcases List.mem_map.mp he with ⟨l, hl, rfl⟩
        exact ⟨l, hl, h1, h2⟩
      · rintro ⟨l, hl, h1, h2⟩
        exact ⟨⟨l.ticket.slot, l.alpha, planRegion tw th l.dest l.clip l.orientation⟩,
          List.mem_map.mpr ⟨l, hl, rfl⟩, h1, h2⟩
    simp only [hex]

/-- 11. Exact consecutive-deduplicated pipeline bind accounting on any valid batch,
    including hidden-layer transparency and uniform-alpha single bind. -/
theorem batch_pipeline_binds_exact (s : PoolState) (frameFail tw th : Nat) (layers : List LayerInput)
    (helig : BatchEligible s frameFail tw th layers) :
    let req := prepareBatch s frameFail tw th layers
    req.pipelineBinds = alphaRuns (visibleAlphas tw th layers) ∧
    (req.visibleCount = 0 → req.pipelineBinds = 0) ∧
    (req.visibleCount > 0 → 1 ≤ req.pipelineBinds ∧ req.pipelineBinds ≤ req.visibleCount) ∧
    (∀ a : Nat, (∀ x ∈ visibleAlphas tw th layers, x = a) → req.visibleCount > 0 → req.pipelineBinds = 1) := by
  have hreq := prepareBatch_of_eligible s frameFail tw th layers helig
  dsimp only
  rw [hreq]
  dsimp only
  have hvlen := visibleAlphas_length tw th layers
  refine ⟨rfl, ?_, ?_, ?_⟩
  · intro h0
    have hnil : visibleAlphas tw th layers = [] := List.eq_nil_of_length_eq_zero (by omega)
    simp [hnil, alphaRunsAux]
  · intro hpos
    cases hva : visibleAlphas tw th layers with
    | nil =>
      rw [hva] at hvlen
      simp at hvlen
      omega
    | cons a rest =>
      refine ⟨alphaRunsAux_pos, ?_⟩
      have hle := alphaRunsAux_le (a :: rest) none
      rw [← hvlen, hva]
      exact hle
  · intro a hall hpos
    cases hva : visibleAlphas tw th layers with
    | nil =>
      rw [hva] at hvlen
      simp at hvlen
      omega
    | cons x rest =>
      have hx : x = a := hall x (hva ▸ List.mem_cons_self)
      subst hx
      have hrest : ∀ y ∈ rest, y = x := fun y hy => hall y (hva ▸ List.mem_cons_of_mem _ hy)
      simp [alphaRunsAux, alphaRunsAux_const x rest hrest]

/-- 12. For every input where `finishBatch` rejects (`status ≠ 0`), state is preserved and
    `encoded = 0`, `visible = []`, `cmdAcq = 0`. -/
theorem batch_rejection_preserves_state (s : PoolState) (req : BatchRequest) (encFail : Nat)
    (hrej : (finishBatch s req encFail).status ≠ 0) :
    (finishBatch s req encFail).nextState = s ∧
    (finishBatch s req encFail).encoded = 0 ∧
    (finishBatch s req encFail).visible = [] ∧
    (finishBatch s req encFail).cmdAcq = 0 := by
  revert hrej
  unfold finishBatch
  split
  · intro _; simp
  · split
    · intro h; simp [stOk] at h
    · split
      · intro _; simp
      · split
        · intro _; simp
        · split
          · intro _; simp
          · split
            · intro _; simp
            · dsimp only
              cases checkFinishEntries s [] 0 req.entries with
              | mk err vc =>
                split
                · intro _; simp
                · split
                  · intro _; simp
                  · intro h; simp [stOk] at h

/-! ## Canonical TSV Differential Vector Emitter

  Input line format (tab-separated canonical base-10 integers, 55 + 14 * n_layers fields):
    Prefix (7 fields):
      owner, capacity, frame_fail, tw, th, enc_fail, n_layers
    Initial 16 slots (48 fields = 16 * 3):
      ph_0, gen_0, path_0, ..., ph_15, gen_15, path_15
    Per-layer inputs (14 fields * n_layers):
      t_owner, t_gen, t_slot, alpha, dx, dy, dw, dh, cx, cy, cw, ch, orient, source_fail

  Output line format:
    <exact_input_line>\t|\t<outputs>
  where <outputs> is tab-separated canonical base-10 integers:
    Summary (7 fields):
      req.status, req.count, req.visible_count, req.pipeline_binds,
      res.status, res.encoded, res.cmd_acq
    Post-state 16 slots (48 fields = 16 * 3):
      ph_0, gen_0, path_0, ..., ph_15, gen_15, path_15
    Per-entry results (14 fields * req.count):
      res_vis_i, slot_i, plan_status_i, plan_vis_i, px_i, py_i, pw_i, ph_i,
      u_dir_i, u_start_i, u_denom_i, v_dir_i, v_start_i, v_denom_i
-/

private def parseNat (s : String) : Option Nat :=
  s.toNat?

private def parseInt (s : String) : Option Int :=
  s.toInt?

private def parseSlots (xs : List String) (n : Nat) : Option (List Slot × List String) :=
  match n with
  | 0 => some ([], xs)
  | k + 1 =>
    match xs with
    | p :: g :: a :: rest => do
      let ph ← parseNat p
      let gen ← parseNat g
      let path ← parseNat a
      let (more, rem) ← parseSlots rest k
      return (⟨ph, gen, path⟩ :: more, rem)
    | _ => none

private def parseLayers (xs : List String) (n : Nat) : Option (List LayerInput × List String) :=
  match n with
  | 0 => some ([], xs)
  | k + 1 =>
    match xs with
    | to :: tg :: ts :: al :: dx :: dy :: dw :: dh :: cx :: cy :: cw :: ch :: ori :: sf :: rest => do
      let tOwner ← parseNat to
      let tGen ← parseNat tg
      let tSlot ← parseNat ts
      let alpha ← parseNat al
      let rdx ← parseInt dx
      let rdy ← parseInt dy
      let rdw ← parseInt dw
      let rdh ← parseInt dh
      let rcx ← parseInt cx
      let rcy ← parseInt cy
      let rcw ← parseInt cw
      let rch ← parseInt ch
      let orient ← parseNat ori
      let sFail ← parseNat sf
      let (more, rem) ← parseLayers rest k
      let l : LayerInput := {
        ticket := ⟨tOwner, tGen, tSlot⟩,
        alpha := alpha,
        dest := ⟨rdx, rdy, rdw, rdh⟩,
        clip := ⟨rcx, rcy, rcw, rch⟩,
        orientation := orient,
        sourceFail := sFail
      }
      return (l :: more, rem)
    | _ => none

private def b2n (b : Bool) : Nat := if b then 1 else 0

private def slotFields (slots : List Slot) : List String :=
  slots.flatMap fun sl => [toString sl.ph, toString sl.gen, toString sl.path]

private def entryFields (entries : List BatchEntry) (vis : List Bool) : List String :=
  (entries.zipIdx).flatMap fun (e, i) =>
    let rv := b2n (vis.getD i false)
    let p := e.plan
    [toString rv, toString e.slot, toString p.status, toString (b2n p.visible),
     toString p.x, toString p.y, toString p.w, toString p.h,
     toString p.u.dir, toString p.u.start, toString p.u.denom,
     toString p.v.dir, toString p.v.start, toString p.v.denom]

def evalVectorLine (line : String) : Except String String :=
  match line.splitOn "\t" with
  | own :: cap :: ff :: twS :: thS :: ef :: nS :: rest =>
    let parsed : Option String := do
      let owner ← parseNat own
      let capacity ← parseNat cap
      let frameFail ← parseNat ff
      let tw ← parseNat twS
      let th ← parseNat thS
      let encFail ← parseNat ef
      let nLayers ← parseNat nS
      let (slots, rem1) ← parseSlots rest maxSlots
      let (layers, rem2) ← parseLayers rem1 nLayers
      if !rem2.isEmpty then none
      let s : PoolState := { lastEpoch := owner, activeOwner := owner, capacity := capacity, slots := slots }
      let req := prepareBatch s frameFail tw th layers
      let res := finishBatch s req encFail
      let summary : List String := [
        toString req.status, toString req.count, toString req.visibleCount,
        toString req.pipelineBinds, toString res.status, toString res.encoded,
        toString res.cmdAcq
      ]
      let outFields := summary ++ slotFields res.nextState.slots ++ entryFields req.entries res.visible
      return line ++ "\t|\t" ++ String.intercalate "\t" outFields
    match parsed with
    | some out => .ok out
    | none => .error s!"malformed vector line: {line}"
  | _ => .error s!"too few fields in vector line: {line}"

end Gekko.PixelBuffer.Batch

open Gekko.PixelBuffer.Batch in
def main (args : List String) : IO UInt32 := do
  match args with
  | [path] =>
    let text ← IO.FS.readFile path
    let mut bad := false
    for line in text.splitOn "\n" do
      if line.isEmpty then
        continue
      match evalVectorLine line with
      | .ok row => IO.println row
      | .error e =>
        IO.eprintln e
        bad := true
    return (if bad then 1 else 0)
  | _ =>
    IO.eprintln "usage: lean --run pixel_buffer/batch/Batch.lean <keys.tsv>"
    return 2
