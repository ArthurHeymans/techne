namespace Core
inductive Expr (V Op : Type) where
  | localVar (i : Nat) | lit (v : V)
  | ite (c yes no : Expr V Op) | seq (a b : Expr V Op) | let1 (i : Nat) (x body : Expr V Op)
  | call (op : Op) (xs : List (Expr V Op))

-- A failed operation is distinct from a modeled exception. Outside is
-- reserved for a proposed callee result forbidden by its proved summary.
inductive Outcome (V E : Type) where
  | ok (value : V) | raised (reason : E) | stuck | timeout | outside
  deriving DecidableEq
abbrev Run (V S E : Type) := S → Outcome V E × S
structure Sem (V Op S E : Type) where
  truth : V → Option Bool
  apply : Op → List V → Run V S E

variable {V Op S E : Type}
def ret (v : V) : Run V S E := fun s => (.ok v, s)
def stop (o : Outcome V E) : Run V S E := fun s => (o, s)
def bind (p : Run V S E) (k : V → Run V S E) : Run V S E := fun s =>
  match p s with
  | (.ok a, t) => k a t
  | other => other

def args (go : Expr V Op → Run V S E) (k : List V → Run V S E) : List (Expr V Op) → Run V S E
  | [] => k []
  | x :: xs => bind (go x) fun v => args go (fun vs => k (v :: vs)) xs

def choose (c : Option Bool) (t f : Run V S E) : Run V S E :=
  match c with
  | some b => if b then t else f
  | none => stop .stuck

-- Fuel bounds syntax depth only. Structural folds recurse on the input
-- list, never on this budget. A timeout cannot discharge an obligation.
def eval (sem : Sem V Op S E) : Nat → List (Nat × V) → Expr V Op → Run V S E
  | 0, _, _ => stop .timeout
  | n+1, env, e =>
    let go := eval sem n env
    match e with
    | .lit v => ret v
    | .localVar i => match env.lookup i with | some v => ret v | none => stop .stuck
    | .ite c t f => bind (go c) fun b => choose (sem.truth b) (go t) (go f)
    | .seq a b => bind (go a) fun _ => go b
    | .let1 i x body => bind (go x) fun v => eval sem n ((i,v) :: env) body
    | .call op xs => args go (sem.apply op) xs

def wp (p : Run V S E) (q : V → S → Prop) (ex : E → S → Prop) (s : S) : Prop :=
  match p s with
  | (.ok v, t) => q v t
  | (.raised e, t) => ex e t
  | (.outside, _) => True
  | _ => False

theorem wp_bind (p : Run V S E) (k : V → Run V S E) (q : V → S → Prop) (ex : E → S → Prop) (s : S) :
    wp (bind p k) q ex s ↔ wp p (fun v => wp (k v) q ex) ex s := by
  unfold wp bind
  cases p s with | mk o t => cases o <;> rfl

theorem wp_ret (v : V) (q : V → S → Prop) (ex : E → S → Prop) (s : S) :
    wp (ret v) q ex s ↔ q v s := by rfl

theorem wp_choose (b : Bool) (t f : Run V S E) (q : V → S → Prop) (ex : E → S → Prop) (s : S) :
    wp (choose (some b) t f) q ex s ↔ (b = true → wp t q ex s) ∧ (b = false → wp f q ex s) := by
  cases b <;> simp [choose]

theorem wp_stop (o : Outcome V E) (q : V → S → Prop) (ex : E → S → Prop) (s : S) :
    wp (stop o) q ex s ↔ (match o with
      | .ok v => q v s
      | .raised e => ex e s
      | .outside => True
      | _ => False) := by cases o <;> rfl

end Core

