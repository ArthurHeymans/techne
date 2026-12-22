-- A structural list scan. None is failure; some none emits the open run;
-- some (some c) replaces it by c. There is no bound on list length.
def scan {α : Type} (join : α → α → Option (Option α)) (cur : α) (acc : List α) : List α → Option (List α)
  | [] => some (cur :: acc).reverse
  | n :: rest => match join cur n with
    | none => none
    | some none => scan join n (cur :: acc) rest
    | some (some c) => scan join c acc rest

namespace Cover
abbrev Span := Int × Int
abbrev Join := Span → Span → Option (Option Span)
def Good (a : Span) := a.1 < a.2
def Has (a : Span) (x : Int) := a.1 ≤ x ∧ x < a.2
def Covers (xs : List Span) (x : Int) := ∃ a ∈ xs, Has a x
def Gap (a b : Span) := a.2 < b.1
def ByStart (a b : Span) := a.1 ≤ b.1
def Well (xs : List Span) := ∀ a ∈ xs, Good a

def Local (join : Join) := ∀ a b, Good a → Good b → ByStart a b →
  match join a b with
  | some none => Gap a b
  | some (some c) => Good c ∧ c.1 = a.1 ∧ ∀ x, Has c x ↔ Has a x ∨ Has b x
  | none => False

theorem cons (a : Span) (xs : List Span) (x : Int) :
    Covers (a :: xs) x ↔ Has a x ∨ Covers xs x := by simp [Covers]

theorem loop (join : Join) (step : Local join) (cur : Span) (acc rest : List Span)
    (ok : Good cur) (tail : Well rest) (sorted : (cur :: rest).Pairwise ByStart)
    (done : Well acc) (gaps : acc.Pairwise (fun a b => Gap b a)) (behind : ∀ a ∈ acc, Gap a cur) :
    ∃ ys, scan join cur acc rest = some ys ∧ Well ys ∧ ys.Pairwise Gap ∧
      ∀ x, Covers ys x ↔ Has cur x ∨ Covers acc x ∨ Covers rest x := by
  induction rest generalizing cur acc with
  | nil =>
    refine ⟨_, rfl, ?_, ?_, ?_⟩
    · intro a ha; rcases List.mem_cons.mp (List.mem_reverse.mp ha) with rfl | ha
      · exact ok
      · exact done a ha
    · exact List.pairwise_reverse.mpr (List.pairwise_cons.mpr ⟨behind,gaps⟩)
    · intro x; simp [Covers, or_comm]
  | cons n rest ih =>
    obtain ⟨hc, hn⟩ := List.pairwise_cons.mp sorted
    have ord := hc n (by simp)
    have gn := tail n (by simp)
    have gr : Well rest := fun a ha => tail a (by simp [ha])
    have localOK := step cur n ok gn ord
    cases h : join cur n with
    | none => simp [h] at localOK
    | some v => cases v with
      | none =>
        simp [h] at localOK
        have prev : ∀ a ∈ cur :: acc, Gap a n := by
          intro a ha
          rcases List.mem_cons.mp ha with rfl | ha
          · exact localOK
          · exact Int.lt_of_lt_of_le (behind a ha) ord
        have wa : Well (cur :: acc) := by
          intro a ha; rcases List.mem_cons.mp ha with rfl | ha
          · exact ok
          · exact done a ha
        obtain ⟨ys, eq, wy, gy, cover⟩ := ih n (cur :: acc) gn gr hn wa (List.pairwise_cons.mpr ⟨behind,gaps⟩) prev
        refine ⟨ys, by simp [scan, h, eq], wy, gy, ?_⟩
        intro x; rw [cover, cons, cons]; grind
      | some c =>
        simp only [h] at localOK
        obtain ⟨gc, start, union⟩ := localOK
        have sc : (c :: rest).Pairwise ByStart := by
          apply List.pairwise_cons.mpr
          exact ⟨fun a ha => by simpa [ByStart, start] using hc a (by simp [ha]), (List.pairwise_cons.mp hn).2⟩
        have prev : ∀ a ∈ acc, Gap a c := fun a ha => by simpa [Gap, start] using behind a ha
        obtain ⟨ys, eq, wy, gy, cover⟩ := ih c acc gc gr sc done gaps prev
        refine ⟨ys, by simp [scan, h, eq], wy, gy, ?_⟩
        intro x; rw [cover, union, cons]; grind

open Contract

def applyPair (e : Expr) (a b : Span) :=
  evaluate [.num a.1, .num a.2, .num b.1, .num b.2] e 0

def makePair : Op
  | [.num l, .num h] => Core.ret (.pair l h)
  | _ => Core.stop .stuck

def step (e : Expr) (a b : Span) : Option (Option Span) :=
  match applyPair e a b with
  | (.ok (.bit false), 0) => some none
  | (.ok (.pair l h), 0) => some (some (l,h))
  | _ => none

def finish (join : Join) : List Span → Option (List Span)
  | [] => some []
  | c :: rest => scan join c [] rest

-- The callback must implement strict ordering on starts. The sort routine
-- itself is trusted only for permutation and ordering under that comparator.
def Order (less : Expr) := ∀ a b : Span,
  applyPair less a b = (.ok (.bit (decide (a.1 < b.1))), 0)
def Sorted (less : Expr) (xs ys : List Span) :=
  ys.Perm xs ∧ ys.Pairwise (fun a b => applyPair less b a = (.ok (.bit false), 0))

def Valid (less combine : Expr) := Order less ∧
  ∀ input sorted, Well input → Sorted less input sorted →
    ∃ ys, finish (step combine) sorted = some ys ∧ Well ys ∧ ys.Pairwise Gap ∧
      ∀ x, Covers ys x ↔ Covers input x

theorem inductionRule (less combine : Expr) (cmp : Order less) (localOK : Local (step combine)) : Valid less combine := by
  refine ⟨cmp, ?_⟩
  intro input sorted wf h
  obtain ⟨perm, ordered⟩ := h
  have same (x : Int) : Covers sorted x ↔ Covers input x := by simp only [Covers, perm.mem_iff]
  have w : Well sorted := fun a ha => wf a (perm.mem_iff.mp ha)
  have asc : sorted.Pairwise ByStart := by
    apply List.Pairwise.imp _ ordered
    intro a b hba
    rw [cmp] at hba
    simpa [ByStart] using hba
  cases sorted with
  | nil => exact ⟨[], rfl, w, List.Pairwise.nil, same⟩
  | cons c rest =>
    obtain ⟨ys, eq, wy, gaps, cover⟩ := loop (step combine) localOK c [] rest
      (w c (by simp)) (fun a ha => w a (by simp [ha])) asc (by simp [Well]) List.Pairwise.nil (by simp)
    refine ⟨ys, eq, wy, gaps, ?_⟩
    intro x
    rw [cover, ← same, cons]
    simp [Covers]
end Cover
