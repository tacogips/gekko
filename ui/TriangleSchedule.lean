namespace TriangleSchedule

inductive Event (α β : Type) where
  | rect : α → Event α β
  | triangle : β → Event α β
  deriving DecidableEq, Repr

-- Each entry gives the number of rectangles since the previous triangle.
def emit {α β : Type} (rects : List α) : List (Nat × β) → List (Event α β)
  | [] => rects.map Event.rect
  | (n, t) :: rest =>
      (rects.take n).map Event.rect ++ [Event.triangle t] ++ emit (rects.drop n) rest

def rectangles {α β : Type} : List (Event α β) → List α
  | [] => []
  | .rect r :: rest => r :: rectangles rest
  | .triangle _ :: rest => rectangles rest

def triangles {α β : Type} : List (Event α β) → List β
  | [] => []
  | .rect _ :: rest => triangles rest
  | .triangle t :: rest => t :: triangles rest

@[simp] theorem rectangles_append {α β : Type} (a b : List (Event α β)) :
    rectangles (a ++ b) = rectangles a ++ rectangles b := by
  induction a with
  | nil => rfl
  | cons x xs ih => cases x <;> simp [rectangles, ih]

@[simp] theorem triangles_append {α β : Type} (a b : List (Event α β)) :
    triangles (a ++ b) = triangles a ++ triangles b := by
  induction a with
  | nil => rfl
  | cons x xs ih => cases x <;> simp [triangles, ih]

@[simp] theorem rectangles_map {α β : Type} (xs : List α) :
    rectangles (xs.map (Event.rect : α → Event α β)) = xs := by
  induction xs <;> simp_all [rectangles]

@[simp] theorem triangles_map {α β : Type} (xs : List α) :
    triangles (xs.map (Event.rect : α → Event α β)) = [] := by
  induction xs <;> simp_all [triangles]

-- The first triangle follows exactly the requested pre of the remaining
-- rectangles; the suffix recursively preserves the same rule for every entry.
theorem triangle_position {α β : Type} (rs : List α) (n : Nat) (t : β)
    (rest : List (Nat × β)) :
    emit rs ((n, t) :: rest) =
      (rs.take n).map Event.rect ++ [Event.triangle t] ++ emit (rs.drop n) rest := by
  rfl

theorem rectangles_once {α β : Type} (rs : List α) (ts : List (Nat × β)) :
    rectangles (emit rs ts) = rs := by
  induction ts generalizing rs with
  | nil => simp [emit]
  | cons p rest ih =>
    rcases p with ⟨n, t⟩
    simp only [emit, rectangles_append, rectangles_map, rectangles, ih]
    simp

theorem triangles_in_order {α β : Type} (rs : List α) (ts : List (Nat × β)) :
    triangles (emit rs ts) = ts.map Prod.snd := by
  induction ts generalizing rs with
  | nil => simp [emit]
  | cons p rest ih =>
    rcases p with ⟨n, t⟩
    simp only [emit, triangles_append, triangles_map, triangles, List.nil_append, ih, List.map_cons, List.cons_append, List.nil_append]

-- Rectangle offset at a triangle, with each request clamped to what remains.
def advance (total : Nat) : List (Nat × β) → Nat
  | [] => 0
  | (n, _) :: rest => min n total + advance (total - n) rest

theorem mixed_position {α β : Type} (rs : List α) (before after : List (Nat × β))
    (n : Nat) (t : β) :
    ∃ pre suffix,
      emit rs (before ++ (n, t) :: after) = pre ++ Event.triangle t :: suffix ∧
      (rectangles pre).length =
        advance rs.length (before ++ [(n, t)]) ∧
      triangles pre = before.map Prod.snd := by
  induction before generalizing rs with
  | nil =>
    refine ⟨(rs.take n).map Event.rect, emit (rs.drop n) after, ?_, ?_, ?_⟩
    · simp [emit]
    · simp only [rectangles_map, List.length_take, advance, Nat.add_zero, List.nil_append]
    · exact triangles_map _
  | cons p rest ih =>
    rcases p with ⟨k, v⟩
    obtain ⟨pre, suffix, h, hr, ht⟩ := ih (rs.drop k)
    refine ⟨(rs.take k).map Event.rect ++ [Event.triangle v] ++ pre, suffix, ?_, ?_, ?_⟩
    · simp only [List.cons_append, emit, h, List.append_assoc, List.cons_append, List.nil_append]
    · simp only [rectangles_append, rectangles_map, rectangles,
        List.length_append, List.length_take, hr, List.length_drop]
      simp [advance]
    · simp only [triangles_append, triangles_map, triangles, List.nil_append, List.map_cons, ht, List.cons_append, List.nil_append]

example : emit [10, 20] [(0, 1), (0, 2), (2, 3), (0, 4)] =
    [.triangle 1, .triangle 2, .rect 10, .rect 20, .triangle 3, .triangle 4] := by decide
end TriangleSchedule
