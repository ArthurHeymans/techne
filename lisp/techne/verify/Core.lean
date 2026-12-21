/- Predicate transformers for the resolved, nonrecursive integer fragment.
   A term satisfies a continuation when it can run safely and every result
   satisfies the continuation. A call must establish the callee's precondition;
   its caller has to handle *every* result allowed by the postcondition. -/
namespace Contract
abbrev Term (α : Type) := (α → Prop) → Prop

def val (x : α) : Term α := fun k => k x
def bind (x : Term α) (f : α → Term β) : Term β := fun k => x (fun a => f a k)
def binary (f : α → β → γ) (x : Term α) (y : Term β) : Term γ :=
  bind x fun a => bind y fun b => val (f a b)
def branch (p : Term Prop) (yes no : Term α) : Term α :=
  fun k => p (fun b => (b → yes k) ∧ (¬ b → no k))
def invoke (pre : Term Prop) (post : Int → Term Prop) : Term Int :=
  fun k => pre (fun p => p ∧ ∀ r, post r id → k r)
def Valid (pre : Term Prop) (body : Term Int) (post : Int → Term Prop) : Prop :=
  pre (fun p => p → body (fun r => post r id))


end Contract
open Contract
