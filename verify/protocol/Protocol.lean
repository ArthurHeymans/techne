-- A declaration projects to control flow. Labels and states are interned
-- separately. State zero is the first active state. No action semantics.
structure Edge where
  src : Nat
  event : Nat
  arity : Nat
  dst : Nat

structure Machine where
  active : List Nat
  final : List Nat
  edges : List Edge

def path (m : Machine) (s : Nat) (goal : Nat → Bool) : Nat → Bool
  | 0 => goal s
  | n+1 => goal s || m.edges.any fun e => e.src == s && path m e.dst goal n

def states (m : Machine) := m.active ++ m.final

def distinctStates (m : Machine) := decide (states m).Nodup
def deterministic (m : Machine) := decide ((m.edges.map fun e => (e.src, e.event)).Nodup)
def closed (m : Machine) := m.edges.all fun e => m.active.contains e.src && (states m).contains e.dst
def reachable (m : Machine) := (states m).all fun s => path m 0 (· == s) (states m).length
def canFinish (m : Machine) := m.active.all fun s => path m s m.final.contains (states m).length

abbrev Request := Nat × Nat

def step (m : Machine) (s : Nat) (r : Request) : Option Nat :=
  (m.edges.find? fun e => e.src == s && e.event == r.1 && e.arity == r.2).map Edge.dst

def run (m : Machine) (s : Nat) : List Request → Option Nat
  | [] => some s
  | e :: es => (step m s e).bind (fun t => run m t es)

-- A suspended slot is claimed atomically. Invalid requests leave it live.
-- Count claims of THIS slot, not successes on a subsequently issued handle.
def wins (m : Machine) (slot : Option Nat) : List Request → Nat
  | [] => 0
  | e :: es => match slot.bind (fun s => step m s e) with
    | none => wins m slot es
    | some _ => 1 + wins m none es

-- A certificate for 'first before second': states reachable before first
-- contain the initial state, exclude second and are closed under other steps.
def cut (m : Machine) (first : Nat) :=
  let restricted := {m with edges := m.edges.filter fun e => e.event != first}
  (states m).filter fun s => path restricted 0 (· == s) (states m).length

def ordered (m : Machine) (first second : Nat) : Bool :=
  let c := cut m first
  c.contains 0 && m.edges.all fun e =>
    !(c.contains e.src) || (e.event != second && (e.event == first || c.contains e.dst))

theorem splitRun (m : Machine) (s : Nat) (xs ys : List Request) :
    run m s (xs ++ ys) = (run m s xs).bind (fun t => run m t ys) := by
  induction xs generalizing s with
  | nil => rfl
  | cons e xs ih => cases h : step m s e <;> simp [run, h, ih]

theorem once (m : Machine) (h : Option Nat) (xs : List Request) :
    wins m h xs ≤ (if h.isSome then 1 else 0) := by
  induction xs generalizing h with
  | nil => simp [wins]
  | cons e es ih =>
    cases h with
    | none => simpa [wins] using ih none
    | some s =>
      cases hs : step m s e with
      | none => simpa [wins, hs] using ih (some s)
      | some t => have hz := ih none; simp at hz; simp [wins, hs, hz]

-- If the prefix contains no first event, second cannot be the next step.
theorem before (m : Machine) (a b : Nat) (ok : ordered m a b = true)
    (xs : List Request) (n : Nat) (absent : ∀ r ∈ xs, r.1 ≠ a) :
    run m 0 (xs ++ [(b,n)]) = none := by
  simp [ordered, List.all_eq_true] at ok
  have aux (s : Nat) (hs : s ∈ cut m a) (r : Request) (t : Nat) (ht : step m s r = some t) :
      r.1 ≠ b ∧ (r.1 = a ∨ t ∈ cut m a) := by
    unfold step at ht
    obtain ⟨e, he, rfl⟩ := Option.map_eq_some_iff.mp ht
    have h := List.find?_some he
    simp at h
    have edge := ok.2 e (List.mem_of_find?_eq_some he)
    simp [h.1.1, h.1.2, hs] at edge
    exact edge
  suffices ∀ s ∈ cut m a, run m s (xs ++ [(b,n)]) = none from this 0 ok.1
  induction xs with
  | nil =>
    intro s hs
    cases h : step m s (b,n) with
    | none => simp [run, h]
    | some t => exact absurd rfl (aux s hs (b,n) t h).1
  | cons r rs ih =>
    intro s hs
    cases h : step m s r with
    | none => simp [run, h]
    | some t =>
      have ht := (aux s hs r t h).2.resolve_left (absent r (by simp))
      simpa [run, h] using ih (fun x hx => absent x (by simp [hx])) t ht
