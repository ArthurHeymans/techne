namespace Cover
abbrev Span := Int × Int
def Good (a : Span) := a.1 < a.2
def Has (a : Span) (x : Int) := a.1 ≤ x ∧ x < a.2
def Covers (xs : List Span) (x : Int) := ∃ a ∈ xs, Has a x
def Gap (a b : Span) := a.2 < b.1
def ByStart (a b : Span) := a.1 ≤ b.1
def Well (xs : List Span) := ∀ a ∈ xs, Good a

open Contract
abbrev State := List Span

def first : Op
  | [.stack ((l,h) :: _)] => Core.ret (.pair l h)
  | [.pair l _] | [.last l] => Core.ret (.num l)
  | _ => Core.stop .stuck
def rest : Op
  | [.stack (_ :: xs)] => Core.ret (.stack xs)
  | [.pair _ h] => Core.ret (.last h)
  | _ => Core.stop .stuck
def make : Op
  | [.num l, .num h] => Core.ret (.pair l h)
  | [.pair l h] => Core.ret (.stack [(l,h)])
  | _ => Core.stop .stuck
def push : Op
  | [.pair l h, .stack xs] => Core.ret (.stack ((l,h) :: xs))
  | _ => Core.stop .stuck
def rev : Op
  | [.stack xs] => Core.ret (.stack xs.reverse)
  | _ => Core.stop .stuck
def empty : Op
  | [.stack xs] => Core.ret (.bit xs.isEmpty)
  | _ => Core.stop .stuck

-- Only the join result may be a pair in test position.
def stackEval (e : Expr) (args : List V) : Option State :=
  match evaluate args e 0 with
  | (.ok (.stack xs), 0) => some xs
  | _ => none

def update (step : Expr) (acc : State) (b : Span) :=
  stackEval step [.pair b.1 b.2, .stack acc]

abbrev Transition := State → Span → Option State
abbrev Final := State → Option State
def finish (step : Transition) (final : Final) (xs : State) := (xs.foldlM step []).bind final

def applyPair (e : Expr) (a b : Span) :=
  evaluate [.num a.1, .num a.2, .num b.1, .num b.2] e 0

def Sorted (less : Expr) (xs ys : State) :=
  ys.Perm xs ∧ ys.Pairwise (fun a b => applyPair less b a = (.ok (.bit false), 0))

def Order (less : Expr) := ∀ a b : Span,
  applyPair less a b = (.ok (.bit (decide (a.1 < b.1))), 0)

def Valid (less : Expr) (step : Transition) (final : Final) := Order less ∧
  ∀ input sorted, Well input → Sorted less input sorted →
    ∃ ys, finish step final sorted = some ys ∧ Well ys ∧ ys.Pairwise Gap ∧
      ∀ x, Covers ys x ↔ Covers input x

def Local (step : Transition) := ∀ a b acc, Good a → Good b → ByStart a b →
  ∃ c prev, step (a :: acc) b = some (c :: prev) ∧
    Good c ∧ c.1 ≤ b.1 ∧
    ((prev = acc ∧ c.1 = a.1) ∨ (prev = a :: acc ∧ Gap a c)) ∧
    ∀ x, Has c x ∨ Covers prev x ↔ Has a x ∨ Has b x ∨ Covers acc x

theorem cons (a : Span) (xs : List Span) (x : Int) :
    Covers (a :: xs) x ↔ Has a x ∨ Covers xs x := by simp [Covers]

theorem loop (step : Transition) (localOK : Local step) (cur : Span) (acc rest : State)
    (ok : Good cur) (tail : Well rest) (sorted : (cur :: rest).Pairwise ByStart)
    (done : Well acc) (gaps : acc.Pairwise (fun a b => Gap b a)) (behind : ∀ a ∈ acc, Gap a cur) :
    ∃ ys, rest.foldlM step (cur :: acc) = some ys ∧ Well ys.reverse ∧ ys.reverse.Pairwise Gap ∧
      ∀ x, Covers ys.reverse x ↔ Has cur x ∨ Covers acc x ∨ Covers rest x := by
  induction rest generalizing cur acc with
  | nil =>
    refine ⟨cur :: acc, rfl, ?_, ?_, ?_⟩
    · intro a ha; rcases List.mem_cons.mp (List.mem_reverse.mp ha) with rfl | ha
      · exact ok
      · exact done a ha
    · exact List.pairwise_reverse.mpr (List.pairwise_cons.mpr ⟨behind,gaps⟩)
    · intro x; simp [Covers, or_comm]
  | cons n rest ih =>
    obtain ⟨hc, hn⟩ := List.pairwise_cons.mp sorted
    obtain ⟨c, prev, eq, gc, bound, history, union⟩ := localOK cur n acc ok (tail n (by simp)) (hc n (by simp))
    have gr : Well rest := fun a ha => tail a (by simp [ha])
    obtain ⟨hn, sr⟩ := List.pairwise_cons.mp hn
    have sc : (c :: rest).Pairwise ByStart := List.pairwise_cons.mpr ⟨fun a ha => Int.le_trans bound (hn a ha), sr⟩
    have inv : Well prev ∧ prev.Pairwise (fun a b => Gap b a) ∧ ∀ a ∈ prev, Gap a c := by
      rcases history with ⟨rfl, same⟩ | ⟨rfl, gap⟩
      · exact ⟨done, gaps, fun a ha => by simpa [Gap, same] using behind a ha⟩
      · refine ⟨?_, List.pairwise_cons.mpr ⟨behind, gaps⟩, ?_⟩
        · intro a ha; rcases List.mem_cons.mp ha with rfl | ha
          · exact ok
          · exact done a ha
        · intro a ha; rcases List.mem_cons.mp ha with rfl | ha
          · exact gap
          · exact Int.lt_trans (behind a ha) (Int.lt_trans ok gap)
    obtain ⟨ys, endEq, wy, gy, cover⟩ := ih c prev gc gr sc inv.1 inv.2.1 inv.2.2
    refine ⟨ys, by rw [List.foldlM_cons, eq]; exact endEq, wy, gy, ?_⟩
    intro x; rw [cover, cons]; rw [← or_assoc, union]; simp only [or_assoc, or_left_comm, or_comm]

theorem inductionRule (less : Expr) (step : Transition) (final : Final) (cmp : Order less)
    (init : ∀ b, step [] b = some [b]) (localOK : Local step)
    (endOK : ∀ xs, final xs = some xs.reverse) : Valid less step final := by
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
  | nil => exact ⟨[], endOK [], w, List.Pairwise.nil, same⟩
  | cons c rest =>
    obtain ⟨ys, eq, wy, gaps, cover⟩ := loop step localOK c [] rest
      (w c (by simp)) (fun a ha => w a (by simp [ha])) asc (by simp [Well]) List.Pairwise.nil (by simp)
    refine ⟨ys.reverse, ?_, wy, gaps, ?_⟩
    · unfold finish
      rw [List.foldlM_cons, init]
      change (rest.foldlM step [c]).bind final = some ys.reverse
      rw [eq]
      exact endOK ys
    · intro x; rw [cover, ← same, cons]; simp [Covers]
end Cover
