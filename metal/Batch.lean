/-
  Model of the ordered batching loop in renderer.odin (`encode_quads_stats`).
  Input items are `Option α`: `none` is a quad that `quad_pixel_box` rejects (skipped, no slot,
  no flush), `some r` is a visible record appended to the stack batch. A batch holds at most
  127 records of 32 bytes (4064 bytes, below Metal's 4096 byte setVertexBytes limit).
  The model proves sequence and size facts only; the shader, record layout and blending are
  checked by the device readback tests in batch_test.odin.
  Self-contained: own `flat`/`vis`, structural recursion, `omega` and `simp`. No sorry, no axioms.
-/
namespace Gekko.Metal.Batch

variable {α : Type}

/-- Concatenate submitted batches in submission order. -/
def flat : List (List α) → List α
  | [] => []
  | b :: bs => b ++ flat bs

/-- The visible records of the input, in input order (misses filtered out). -/
def vis : List (Option α) → List α
  | [] => []
  | none :: xs => vis xs
  | some x :: xs => x :: vis xs

/-- Loop state: submitted batches `done` and the live prefix `tail` of the stack array. -/
structure State (α : Type) where
  done : List (List α)
  tail : List α

def State.empty : State α := ⟨[], []⟩

/-- One loop iteration: skip leaves state unchanged; a hit appends and flushes at 127. -/
def step (s : State α) : Option α → State α
  | none => s
  | some x =>
    if s.tail.length + 1 = 127 then ⟨s.done ++ [s.tail ++ [x]], []⟩
    else ⟨s.done, s.tail ++ [x]⟩

/-- Final flush: only a nonempty tail is submitted. -/
def finish (s : State α) : List (List α) :=
  match s.tail with
  | [] => s.done
  | _ => s.done ++ [s.tail]

def run (s : State α) : List (Option α) → State α
  | [] => s
  | o :: xs => run (step s o) xs

/-- Loop-boundary invariant: every submitted batch is full and the live prefix is below 127. -/
def Inv (s : State α) : Prop := (∀ b ∈ s.done, b.length = 127) ∧ s.tail.length < 127

theorem flat_append (a b : List (List α)) : flat (a ++ b) = flat a ++ flat b := by
  induction a with
  | nil => simp [flat]
  | cons x xs ih => simp [flat, ih, List.append_assoc]

theorem inv_empty : Inv (State.empty : State α) := by
  simp [Inv, State.empty]

theorem inv_step (s : State α) (o : Option α) (h : Inv s) : Inv (step s o) := by
  obtain ⟨h1, h2⟩ := h
  cases o with
  | none => exact ⟨h1, h2⟩
  | some x =>
    by_cases hc : s.tail.length + 1 = 127
    · refine ⟨?_, ?_⟩
      · intro b hb
        simp [step, hc] at hb
        rcases hb with hb | hb
        · exact h1 b hb
        · subst hb
          simp <;> omega
      · simp [step, hc]
    · refine ⟨?_, ?_⟩
      · intro b hb
        simp [step, hc] at hb
        exact h1 b hb
      · simp [step, hc] <;> omega

/-- One step preserves the concatenation (`flatten done ++ tail`) plus the visible record. -/
theorem step_flat (s : State α) (o : Option α) :
    flat (step s o).done ++ (step s o).tail = flat s.done ++ s.tail ++ vis [o] := by
  cases o with
  | none => simp [step, vis]
  | some x =>
    by_cases hc : s.tail.length + 1 = 127
    · simp [step, hc, flat_append, flat, vis, List.append_assoc]
    · simp [step, hc, vis, List.append_assoc]

/-- Invariant plus ordered flattening for the whole loop, from any invariant state. -/
theorem run_spec (xs : List (Option α)) : ∀ s : State α, Inv s →
    Inv (run s xs) ∧
      flat (run s xs).done ++ (run s xs).tail = flat s.done ++ s.tail ++ vis xs := by
  induction xs with
  | nil =>
    intro s h
    exact ⟨h, by simp [run, vis]⟩
  | cons o xs ih =>
    intro s h
    obtain ⟨hi, hf⟩ := ih (step s o) (inv_step s o h)
    refine ⟨hi, ?_⟩
    show flat (run (step s o) xs).done ++ (run (step s o) xs).tail = _
    rw [hf, step_flat s o]
    cases o <;> simp [vis, List.append_assoc]

theorem finish_flat (s : State α) : flat (finish s) = flat s.done ++ s.tail := by
  cases ht : s.tail with
  | nil => simp [finish, ht]
  | cons y ys => simp [finish, ht, flat_append, flat]

/-- Every submitted batch has 1..127 records. -/
theorem finish_bounds (s : State α) (h : Inv s) :
    ∀ b ∈ finish s, 1 ≤ b.length ∧ b.length ≤ 127 := by
  obtain ⟨h1, h2⟩ := h
  intro b hb
  cases ht : s.tail with
  | nil =>
    simp [finish, ht] at hb
    have := h1 b hb
    omega
  | cons y ys =>
    simp [finish, ht] at hb
    rcases hb with hb | hb
    · have := h1 b hb
      omega
    · subst hb
      rw [ht] at h2
      simp only [List.length_cons] at h2 ⊢
      omega

/-- Each inline payload (32 bytes per record) is strictly below 4 KiB. -/
theorem payload_lt (n : Nat) (h : 1 ≤ n ∧ n ≤ 127) : n * 32 < 4096 := by
  omega

theorem flat_length : ∀ bs : List (List α), (∀ b ∈ bs, b.length = 127) →
    (flat bs).length = 127 * bs.length
  | [], _ => by simp [flat]
  | b :: bs, h => by
    have hb := h b (by simp)
    have ih := flat_length bs (fun c hc => h c (by simp [hc]))
    simp only [flat, List.length_append, List.length_cons, hb, ih]
    omega

/-- Number of draws is ceil(V / 127). -/
theorem finish_length (s : State α) (hi : Inv s) :
    (finish s).length = ((flat s.done ++ s.tail).length + 126) / 127 := by
  obtain ⟨h1, h2⟩ := hi
  have hl := flat_length s.done h1
  have hv : (flat s.done ++ s.tail).length = (flat s.done).length + s.tail.length := by
    simp
  have hfl : (finish s).length = s.done.length + (if s.tail = [] then 0 else 1) := by
    cases ht : s.tail <;> simp [finish, ht]
  by_cases he : s.tail = []
  · rw [hv, hl, hfl]
    simp [he]
    omega
  · have hne : s.tail.length ≠ 0 := fun h0 => he (List.eq_nil_of_length_eq_zero h0)
    simp [he] at hfl
    omega

/-- Main result: flattening the submitted batches yields exactly the visible records in
    input order (duplicates kept), every batch has 1..127 records and a payload below 4 KiB,
    and the draw count is ceil(V / 127). -/
theorem batching_correct (xs : List (Option α)) :
    flat (finish (run State.empty xs)) = vis xs ∧
    (∀ b ∈ finish (run State.empty xs),
        1 ≤ b.length ∧ b.length ≤ 127 ∧ b.length * 32 < 4096) ∧
    (finish (run State.empty xs)).length = ((vis xs).length + 126) / 127 := by
  obtain ⟨hi, hf⟩ := run_spec xs State.empty inv_empty
  have hf' : flat (run State.empty xs).done ++ (run State.empty xs).tail = vis xs := by
    simpa [State.empty, flat] using hf
  refine ⟨?_, ?_, ?_⟩
  · rw [finish_flat, hf']
  · intro b hb
    have hb' := finish_bounds _ hi b hb
    exact ⟨hb'.1, hb'.2, payload_lt _ hb'⟩
  · rw [finish_length _ hi, hf']

/-! ## CPU packing candidate (pack.odin variants 1 and 2)

  The reference maps every input through one rule that itself tests the pass-wide target
  predicate (`gate`). The candidate tests the predicate once and skips the loop when it
  fails, and rejects early on cheap predicates that each imply a reference miss. These
  theorems relate sequences of `Option` records only. They say nothing about IEEE-754
  rounding, the Odin code generator, Metal copies or blending; pack_test.odin checks those
  by differential comparison against the scalar oracle and by device readback. -/

section Packing

variable {β : Type}

/-- Reference per-input rule: the pass predicate is re-tested for every input. -/
def gate (pass : Bool) (f : β → Option α) (x : β) : Option α :=
  match pass with
  | true => f x
  | false => none

/-- Candidate per-input rule: an early reject returns `none` before the remaining work. -/
def early (rej : β → Bool) (f : β → Option α) (x : β) : Option α :=
  match rej x with
  | true => none
  | false => f x

def refItems (pass : Bool) (f : β → Option α) (xs : List β) : List (Option α) :=
  xs.map (gate pass f)

/-- Candidate loop: one outer branch on the pass predicate; a failing predicate returns
    the initial state untouched (no batch, no flush), from any initial state. -/
def candRun (pass : Bool) (g : β → Option α) (s : State α) (xs : List β) : State α :=
  match pass with
  | true => run s (xs.map g)
  | false => s

/-- Inputs that all miss leave the state unchanged. -/
theorem run_none_list (g : β → Option α) (hg : ∀ x, g x = none) (xs : List β) :
    ∀ s : State α, run s (xs.map g) = s := by
  induction xs with
  | nil => intro s; rfl
  | cons x xs ih =>
    intro s
    show run (step s (g x)) (xs.map g) = s
    rw [hg x]
    exact ih s

theorem map_congr_fn {γ : Type} (f g : β → γ) (h : ∀ x, f x = g x) (xs : List β) :
    xs.map f = xs.map g := by
  have : f = g := funext h
  rw [this]

/-- An early reject that implies a reference miss changes no result. -/
theorem early_eq (rej : β → Bool) (f : β → Option α)
    (hr : ∀ x, rej x = true → f x = none) (x : β) : early rej f x = f x := by
  unfold early
  cases h : rej x with
  | true => exact (hr x h).symm
  | false => rfl

/-- Hoisting the pass predicate and rejecting early gives the reference state exactly,
    from any initial state (including the all-`none` case, which returns immediately). -/
theorem cand_eq_ref (pass : Bool) (rej : β → Bool) (f : β → Option α)
    (hr : ∀ x, rej x = true → f x = none) (s : State α) (xs : List β) :
    candRun pass (early rej f) s xs = run s (refItems pass f xs) := by
  cases pass with
  | true =>
    show run s (xs.map (early rej f)) = run s (xs.map (gate true f))
    rw [map_congr_fn (early rej f) (gate true f) (fun x => early_eq rej f hr x) xs]
  | false =>
    show s = run s (xs.map (gate false f))
    exact (run_none_list (gate false f) (fun x => rfl) xs s).symm

/-- The candidate's batches are exactly those of the reference: same flattened visible
    sequence (duplicates and order kept), batch sizes 1..127 below 4 KiB, same draw count. -/
theorem candidate_batching_correct (pass : Bool) (rej : β → Bool) (f : β → Option α)
    (hr : ∀ x, rej x = true → f x = none) (xs : List β) :
    flat (finish (candRun pass (early rej f) State.empty xs)) = vis (refItems pass f xs) ∧
    (∀ b ∈ finish (candRun pass (early rej f) State.empty xs),
        1 ≤ b.length ∧ b.length ≤ 127 ∧ b.length * 32 < 4096) ∧
    (finish (candRun pass (early rej f) State.empty xs)).length =
      ((vis (refItems pass f xs)).length + 126) / 127 := by
  rw [cand_eq_ref pass rej f hr State.empty xs]
  exact batching_correct (refItems pass f xs)

/-- A cheap predicate implied by the full reference predicate may be tested first. -/
theorem early_and_full (e r : Bool) (h : r = true → e = true) : (e && r) = r := by
  cases e <;> cases r <;> simp_all

/-- The reference accepts when the target and the five per-quad conditions hold. The
    candidate's early alpha/extent checks (`e`) are each implied by those conditions. -/
theorem predicate_decomposition (target rb rc cv nz e : Bool)
    (he : (target && rb && rc && cv && nz) = true → e = true) :
    (e && (target && rb && rc && cv && nz)) = (target && rb && rc && cv && nz) :=
  early_and_full e _ he

/-- Paired edge lanes: lane 0 carries the x axis and lane 1 the y axis. Mapping the pairs
    (left,top) and (right,bottom) lane-wise and interleaving gives the scalar tuple
    (L,T,R,B), for arbitrary axis functions. -/
def lane2 {γ δ : Type} (fx fy : γ → δ) (p : γ × γ) : δ × δ := (fx p.1, fy p.2)

def interleave2 {δ : Type} (lo hi : δ × δ) : δ × δ × δ × δ := (lo.1, lo.2, hi.1, hi.2)

theorem paired_edges_scalar {γ δ : Type} (fx fy : γ → δ) (l t r b : γ) :
    interleave2 (lane2 fx fy (l, t)) (lane2 fx fy (r, b)) = (fx l, fy t, fx r, fy b) := rfl

/-- Four NDC lanes [left, right, top, bottom]: a shared stage `s` (2p / size) followed by
    the x rule on lanes 0 and 1 and the y rule on lanes 2 and 3. Each lane equals the
    scalar computation of its own input; the subtraction direction never mixes. -/
def ndcLanes {γ δ : Type} (s : γ → γ) (px py : γ → δ) (v : Fin 4 → γ) : Fin 4 → δ :=
  fun i => if i.val < 2 then px (s (v i)) else py (s (v i))

theorem ndc_lanes_scalar {γ δ : Type} (s : γ → γ) (px py : γ → δ) (v : Fin 4 → γ) :
    ndcLanes s px py v 0 = px (s (v 0)) ∧ ndcLanes s px py v 1 = px (s (v 1)) ∧
    ndcLanes s px py v 2 = py (s (v 2)) ∧ ndcLanes s px py v 3 = py (s (v 3)) := by
  refine ⟨?_, ?_, ?_, ?_⟩ <;> first | rfl | simp [ndcLanes]

end Packing

/-- The bounded packing loop stops immediately on the last hit that fills
    the destination. The suffix is the unconsumed source, including any
    misses immediately after that hit. -/
def packPrefix : Nat → List (Option α) → List α × List (Option α)
  | 0, xs => ([], xs)
  | _ + 1, [] => ([], [])
  | k + 1, none :: xs => packPrefix (k + 1) xs
  | k + 1, some x :: xs =>
    let r := packPrefix k xs
    (x :: r.1, r.2)

theorem prefix_correct (xs : List (Option α)) (k : Nat) :
    (packPrefix k xs).1 = (vis xs).take k ∧
    vis (packPrefix k xs).2 = (vis xs).drop k ∧
    (packPrefix k xs).2.length ≤ xs.length ∧
    (k > 0 → xs ≠ [] → (packPrefix k xs).2.length < xs.length) := by
  induction xs generalizing k with
  | nil => cases k <;> simp [packPrefix, vis]
  | cons x xs ih =>
    cases k with
    | zero => simp [packPrefix]
    | succ k =>
      cases x with
      | none =>
        have h := ih (k+1)
        simp only [packPrefix, vis, List.length_cons]
        exact ⟨h.1, h.2.1, Nat.le.step h.2.2.1, fun _ _ => Nat.lt_succ_of_le h.2.2.1⟩
      | some x =>
        have h := ih k
        simp only [packPrefix, vis, List.take_succ_cons, List.drop_succ_cons, List.length_cons]
        exact ⟨congrArg (List.cons x) h.1, h.2.1, Nat.le.step h.2.2.1,
          fun _ _ => Nat.lt_succ_of_le h.2.2.1⟩

theorem prefix_resume (xs : List (Option α)) (k : Nat) :
    (packPrefix k xs).1 ++ vis (packPrefix k xs).2 = vis xs := by
  obtain ⟨out, rest, _⟩ := prefix_correct xs k
  rw [out, rest, List.take_append_drop]

end Gekko.Metal.Batch
