import text.Index

namespace Gekko.Text.Caret

-- The glue mask is indexed by scalar number, including the terminal index.
-- Its interior entries are deliberately arbitrary.
structure Native (ws : Widths) (ns : List Nat) : Prop where
  ordered : ns.Pairwise (· < ·)
  zero : 0 ∈ ns
  last : U ws ws.length ∈ ns
  aligned : ∀ u ∈ ns, ∃ i, i ≤ ws.length ∧ U ws i = u

def stops (ws : Widths) (ns : List Nat) (allow : Nat → Bool) : List Nat :=
  ns.filter fun u => allow (rU ws u)

variable {ws : Widths} {ns : List Nat} {allow : Nat → Bool} {u i : Nat}

theorem intersection (valid : Valid ws) (h : Native ws ns) :
    u ∈ stops ws ns allow ↔
      u ∈ ns ∧ ∃ k, k ≤ ws.length ∧ U ws k = u ∧ allow k = true := by
  rw [stops, List.mem_filter]
  constructor
  · rintro ⟨hu, ha⟩
    obtain ⟨k, hk, rfl⟩ := h.aligned u hu
    rw [rU_U ws valid k hk] at ha
    exact ⟨hu, k, hk, rfl, ha⟩
  · rintro ⟨hu, k, hk, rfl, ha⟩
    exact ⟨hu, by rw [rU_U ws valid k hk, ha]⟩

theorem at_scalar (valid : Valid ws) (hi : i ≤ ws.length) :
    U ws i ∈ stops ws ns allow ↔ U ws i ∈ ns ∧ allow i = true := by
  rw [stops, List.mem_filter, rU_U ws valid i hi]

theorem ordered (h : Native ws ns) :
    (stops ws ns allow).Pairwise (· < ·) :=
  h.ordered.sublist (List.filter_sublist)

theorem scalar_alignment (valid : Valid ws) (h : Native ws ns)
    (hu : u ∈ stops ws ns allow) :
    rU ws u ≤ ws.length ∧ U ws (rU ws u) = u ∧ F ws (G ws u) = u := by
  obtain ⟨_, k, hk, rfl, _⟩ := (intersection valid h).mp hu
  rw [F_G ws valid, rU_U ws valid k hk]
  exact ⟨hk, rfl, rfl⟩

theorem bounded (valid : Valid ws) (h : Native ws ns)
    (hu : u ∈ stops ws ns allow) : u ≤ U ws ws.length := by
  obtain ⟨_, k, hk, rfl, _⟩ := (intersection valid h).mp hu
  exact U_mono ws k ws.length hk

theorem no_surrogate_split (valid : Valid ws) (h : Native ws ns)
    (wide : U ws (i + 1) = U ws i + 2) :
    U ws i + 1 ∉ stops ws ns allow := by
  intro hu
  obtain ⟨_, k, _, he, _⟩ := (intersection valid h).mp hu
  by_cases small : k ≤ i
  · have := U_mono ws k i small
    omega
  · have := U_mono ws (i + 1) k (by omega)
    omega

theorem endpoints (valid : Valid ws) (h : Native ws ns)
    (firstOK : allow 0 = true) (lastOK : allow ws.length = true) :
    0 ∈ stops ws ns allow ∧ U ws ws.length ∈ stops ws ns allow := by
  constructor
  · exact (intersection valid h).mpr ⟨h.zero, 0, Nat.zero_le _, pre_zero _ _, firstOK⟩
  · exact (at_scalar valid (Nat.le_refl _)).mpr ⟨h.last, lastOK⟩

theorem extremes (valid : Valid ws) (h : Native ws ns)
    (firstOK : allow 0 = true) (lastOK : allow ws.length = true) :
    (stops ws ns allow).head? = some 0 ∧
    (stops ws ns allow).getLast? = some (U ws ws.length) := by
  obtain ⟨hz, ht⟩ := endpoints valid h firstOK lastOK
  have ho := ordered (allow := allow) h
  constructor
  · cases e : stops ws ns allow with
    | nil => simp [e] at hz
    | cons x xs =>
      rw [e, List.pairwise_cons] at ho
      rw [e, List.mem_cons] at hz
      rcases hz with rfl | hm
      · rfl
      · have := ho.1 0 hm
        omega
  · rw [← List.head?_reverse]
    have hp := List.pairwise_reverse.mpr ho
    have hm := List.mem_reverse.mpr ht
    cases e : (stops ws ns allow).reverse with
    | nil => simp [e] at hm
    | cons x xs =>
      rw [e, List.pairwise_cons] at hp
      rw [e, List.mem_cons] at hm
      rcases hm with rfl | hm
      · rfl
      · have hx : x ∈ stops ws ns allow := List.mem_reverse.mp (by simp [e])
        have hb := bounded valid h hx
        have hl : U ws ws.length < x := hp.1 _ hm
        omega

theorem empty (h : Native [] ns) (ok : allow 0 = true) :
    stops [] ns allow = [0] := by
  have v : Valid [] := by simp [Valid]
  have hz := (endpoints v h ok ok).1
  have ho := ordered (allow := allow) h
  cases e : stops [] ns allow with
  | nil => simp [e] at hz
  | cons x xs =>
    have hx : x ≤ 0 := bounded v h (by simp [e] : x ∈ stops [] ns allow)
    rw [e, List.pairwise_cons] at ho
    cases xs with
    | nil => simp [Nat.eq_zero_of_le_zero hx]
    | cons y ys =>
      have hy : y ≤ 0 := bounded v h (by simp [e] : y ∈ stops [] ns allow)
      have := ho.1 y (by simp)
      omega

-- In order: empty, a😀b, e + acute + x, two flags, abc with native omission.
def vectors : List (List Nat) := [
  stops [] [0] (fun _ => true),
  stops [(1,1),(4,2),(1,1)] [0,1,3,4] (fun _ => true),
  stops [(1,1),(2,1),(1,1)] [0,1,2,3] (fun k => k != 1),
  stops [(4,2),(4,2),(4,2),(4,2)] [0,2,4,6,8] (fun k => k % 2 == 0),
  stops [(1,1),(1,1),(1,1)] [0,2,3] (fun _ => true)]

theorem vector_values : vectors = [[0],[0,1,3,4],[0,2,3],[0,4,8],[0,2,3]] := by
  decide

end Gekko.Text.Caret
