import text.boundaries.Caret

namespace Gekko.Text.Sweep

-- Count increments, stopping at the first prefix >= u or one past the table.
def advances (ws : Widths) (u k : Nat) : Nat → Nat
  | 0 => 0
  | n+1 => if U ws k < u then advances ws u (k+1) n + 1 else 0

def delta (ws : Widths) (u k : Nat) :=
  advances ws u k (ws.length + 1 - k)

-- The second component counts all increments, including on failure.
def scan (ws : Widths) (a : Nat → Bool) (k : Nat) :
    List Nat → Option (List Nat) × Nat
  | [] => (some [], 0)
  | u :: us =>
    let d := delta ws u k
    let j := k + d
    if j ≤ ws.length ∧ U ws j = u then
      let tail := scan ws a j us
      (if a j then tail.1.map (u :: ·) else tail.1, d + tail.2)
    else (none, d)

def sweep (ws : Widths) (ns : List Nat) (a : Nat → Bool) :=
  (scan ws a 0 ns).1

variable {ws : Widths} {a : Nat → Bool} {ns out : List Nat} {u k : Nat}

theorem budget (ws : Widths) (u k n : Nat) : advances ws u k n ≤ n := by
  induction n generalizing k with
  | zero => exact Nat.le_refl _
  | succ n ih =>
    rw [advances]
    split
    · exact Nat.succ_le_succ (ih _)
    · omega

theorem linear (ws : Widths) (a : Nat → Bool) (ns : List Nat)
    (start : k ≤ ws.length + 1) :
    k + (scan ws a k ns).2 ≤ ws.length + 1 := by
  induction ns generalizing k with
  | nil => exact start
  | cons u us ih =>
    have hd : delta ws u k ≤ ws.length + 1 - k := budget _ _ _ _
    simp only [scan]
    split
    · exact Nat.add_assoc _ _ _ ▸ ih (k := k + delta ws u k) (by omega)
    · change k + delta ws u k ≤ _
      omega

-- Every earlier prefix was strictly smaller. An exact witness must be
-- reached before the remaining capacity runs out.
theorem reaches (v : Valid ws) (i n : Nat) (hi : i ≤ ws.length)
    (capacity : i < k + n) (lower : k ≤ i) :
    k + advances ws (U ws i) k n = i := by
  induction n generalizing k with
  | zero => omega
  | succ n ih =>
    rw [advances]
    by_cases e : k = i
    · simp [e]
    · have h := U_strict ws v k (by omega)
      have m := U_mono ws (k+1) i (by omega)
      rw [ite_eq_left (show U ws k < U ws i by omega)]
      have := ih (k := k+1) (by omega) (by omega)
      omega

def Aligned (ws : Widths) (u : Nat) := ∃ i, i ≤ ws.length ∧ U ws i = u

theorem exact_lookup (v : Valid ws)
    (before : ∀ i, i < k → U ws i < u) :
    (k + delta ws u k ≤ ws.length ∧ U ws (k + delta ws u k) = u) ↔
    U ws (rU ws u) = u := by
  constructor
  · rintro ⟨h, e⟩
    exact (congrArg (U ws) (show rU ws u = k + delta ws u k by
      exact (congrArg (rU ws) e.symm).trans (rU_U ws v _ h))).trans e
  · intro e
    have h := rU_le ws u
    have low : k ≤ rU ws u := by
      apply Nat.le_of_not_lt
      intro bad
      have := before _ bad
      omega
    have hit : k + delta ws u k = rU ws u := by
      unfold delta
      conv => lhs; arg 2; arg 2; rw [← e]
      exact reaches v _ _ h (by omega) low
    rw [hit]
    exact ⟨h, e⟩

theorem scan_iff (v : Valid ws) (ord : ns.Pairwise (· < ·))
    (before : ∀ u ∈ ns, ∀ i, i < k → U ws i < u) :
    (scan ws a k ns).1 = some out ↔
    (∀ u ∈ ns, Aligned ws u) ∧ out = Caret.stops ws ns a := by
  induction ns generalizing k out with
  | nil => simp [scan, Caret.stops, eq_comm]
  | cons u us ih =>
    obtain ⟨lt, rest⟩ := List.pairwise_cons.mp ord
    let j := k + delta ws u k
    have lookup := exact_lookup (k := k) (u := u) v (before u (by simp))
    simp only [scan]
    split
    · rename_i hit
      have eq : rU ws u = j := by
        have he : U ws j = u := hit.2
        exact (congrArg (rU ws) he.symm).trans (rU_U ws v j hit.1)
      have next : ∀ x ∈ us, ∀ i, i < j → U ws i < x := by
        intro x hx i hi
        exact Nat.lt_of_le_of_lt (U_mono ws i j (Nat.le_of_lt hi))
          (hit.2.symm ▸ lt x hx)
      have ok : Aligned ws u := ⟨j, hit⟩
      have tail := fun ys => @ih ys j rest next
      change (if a j then ((scan ws a j us).1.map (u :: ·)) else
        (scan ws a j us).1) = some out ↔ _
      simp only [List.forall_mem_cons, ok, true_and, Caret.stops, List.filter_cons, eq]
      cases ha : a j with
      | false => simpa [ha, Caret.stops] using tail out
      | true =>
        simp only [ite_true, Option.map_eq_some_iff]
        simp only [tail, Caret.stops]
        constructor
        · rintro ⟨ys, ⟨okys, rfl⟩, rfl⟩
          exact ⟨okys, rfl⟩
        · rintro ⟨okys, rfl⟩
          exact ⟨_, ⟨okys, rfl⟩, rfl⟩
    · rename_i miss
      have bad : ¬ Aligned ws u := by
        rintro ⟨i, hi, e⟩
        apply miss
        apply lookup.mpr
        rw [← e, rU_U ws v _ hi]
      simp [bad]

theorem success_iff (v : Valid ws) (ord : ns.Pairwise (· < ·)) :
    sweep ws ns a = some out ↔
    (∀ x ∈ ns, Aligned ws x) ∧ out = Caret.stops ws ns a :=
  scan_iff v ord (by intros; omega)

theorem rejects_gap (v : Valid ws) (ord : ns.Pairwise (· < ·))
    (mem : u ∈ ns) (gap : ¬ Aligned ws u) : sweep ws ns a = none := by
  cases e : sweep ws ns a with
  | none => rfl
  | some ys => exact absurd (((success_iff v ord).mp e).1 u mem) gap

theorem rejects_surrogate (v : Valid ws) (ord : ns.Pairwise (· < ·))
    (wide : U ws (k+1) = U ws k + 2) (mem : U ws k + 1 ∈ ns) :
    sweep ws ns a = none := by
  apply rejects_gap v ord mem
  rintro ⟨i, _, e⟩
  by_cases h : i ≤ k
  · have := U_mono ws i k h
    omega
  · have := U_mono ws (k+1) i (by omega)
    omega

theorem matches_rank (v : Valid ws) (h : Caret.Native ws ns) :
    sweep ws ns a = some (Caret.stops ws ns a) :=
  (success_iff v h.ordered).mpr ⟨h.aligned, rfl⟩

theorem intersection (v : Valid ws) (ord : ns.Pairwise (· < ·))
    (ok : sweep ws ns a = some out) :
    u ∈ out ↔ u ∈ ns ∧ ∃ i, i ≤ ws.length ∧ U ws i = u ∧ a i = true := by
  obtain ⟨align, rfl⟩ := (success_iff v ord).mp ok
  rw [Caret.stops, List.mem_filter]
  constructor
  · rintro ⟨mem, yes⟩
    obtain ⟨i, hi, rfl⟩ := align u mem
    rw [rU_U ws v i hi] at yes
    exact ⟨mem, i, hi, rfl, yes⟩
  · rintro ⟨mem, i, hi, rfl, yes⟩
    exact ⟨mem, by rw [rU_U ws v i hi, yes]⟩

theorem ordered (v : Valid ws) (ord : ns.Pairwise (· < ·))
    (ok : sweep ws ns a = some out) : out.Pairwise (· < ·) := by
  rw [((success_iff v ord).mp ok).2]
  exact ord.sublist List.filter_sublist

theorem scalar_alignment (v : Valid ws) (ord : ns.Pairwise (· < ·))
    (ok : sweep ws ns a = some out) (mem : u ∈ out) :
    rU ws u ≤ ws.length ∧ U ws (rU ws u) = u ∧ F ws (G ws u) = u := by
  obtain ⟨_, i, hi, rfl, _⟩ := (intersection v ord ok).mp mem
  rw [F_G ws v, rU_U ws v i hi]
  exact ⟨hi, rfl, rfl⟩

theorem endpoints (v : Valid ws) (ord : ns.Pairwise (· < ·))
    (zero : 0 ∈ ns) (last : U ws ws.length ∈ ns)
    (firstOK : a 0 = true) (lastOK : a ws.length = true)
    (ok : sweep ws ns a = some out) :
    out.head? = some 0 ∧ out.getLast? = some (U ws ws.length) := by
  obtain ⟨align, rfl⟩ := (success_iff v ord).mp ok
  exact Caret.extremes v ⟨ord, zero, last, align⟩ firstOK lastOK

theorem empty (ok : a 0 = true) : sweep [] [0] a = some [0] := by
  simp [sweep, scan, delta, advances, U, pre, ok]

def vectors : List (List Nat) := [
  (sweep [] [0] (fun _ => true)).getD [],
  (sweep [(1,1),(4,2),(1,1)] [0,1,3,4] (fun _ => true)).getD [],
  (sweep [(1,1),(2,1),(1,1)] [0,1,2,3] (· != 1)).getD [],
  (sweep [(4,2),(4,2),(4,2),(4,2)] [0,2,4,6,8] (fun i => i % 2 == 0)).getD [],
  (sweep [(1,1),(1,1),(1,1)] [0,2,3] (fun _ => true)).getD [],
  (sweep [(4,2),(2,1)] [0,1,3] (· != 1)).getD []]

theorem vector_values : vectors = [[0],[0,1,3,4],[0,2,3],[0,4,8],[0,2,3],[]] := by
  decide

end Gekko.Text.Sweep
