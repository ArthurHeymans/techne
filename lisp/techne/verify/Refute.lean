namespace Cover
-- A concrete witness for a failed fold. Use only inputs already in order,
-- so the witness does not assume any particular sorting implementation.
def agrees (input : State) (x : Int) (out : Option State) : Bool :=
  match out with
  | none => false
  | some ys =>
    let covers := fun (l : State) => l.any (fun s => decide (s.1 ≤ x ∧ x < s.2))
    decide (ys.Pairwise (fun a b => a.2 < b.1)) && (covers input == covers ys)

theorem rejectPair (a b : Span) (x : Int) {less : Contract.Expr} {step : Transition} {final : Final}
    (ok : a.1 < a.2 ∧ b.1 < b.2 ∧ a.1 ≤ b.1)
    (bad : agrees [a,b] x (finish step final [a,b]) = false) : ¬ Valid less step final := by
  intro h
  have sorted : Sorted less [a,b] [a,b] := by
    refine ⟨List.Perm.refl _, ?_⟩
    simp
    rw [h.1 b a]
    simp [ok.2.2]
  have w : Well [a,b] := by
    intro s hs
    simp at hs
    rcases hs with rfl | rfl
    · exact ok.1
    · exact ok.2.1
  obtain ⟨ys, eq, _, gaps, same⟩ := h.2 _ _ w sorted
  have covers (l : State) : l.any (fun s => decide (s.1 ≤ x ∧ x < s.2)) = true ↔ Covers l x := by
    simp [Covers, Has]
  rw [eq] at bad
  have valid : agrees [a,b] x (some ys) = true := by
    have g : ys.Pairwise (fun a b => a.2 < b.1) := gaps
    simp only [agrees, g, decide_true, Bool.true_and, beq_iff_eq]
    exact Bool.eq_iff_iff.mpr (by rw [covers, covers, same])
  simp [valid] at bad
end Cover
