namespace Contract
open Core (ret stop)
inductive V where
  | num (n : Int) | bit (b : Bool) | cell | unit | message
  | pair (lo hi : Int) | last (hi : Int) | stack (xs : List (Int × Int))
abbrev Run := Core.Run V Int Unit
abbrev Op := List V → Run
abbrev Expr := Core.Expr V Op
def sem : Core.Sem V Op Int Unit :=
  ⟨(fun v => match v with | .bit b => some b | _ => none), fun op => op⟩
def bin (f : Int → Int → Int) : Op
  | [.num a, .num b] => ret (.num (f a b))
  | _ => stop .stuck
def cmp (f : Int → Int → Bool) : Op
  | [.num a, .num b] => ret (.bit (f a b))
  | _ => stop .stuck

def env (xs : List V) (i : Nat := 0) : List (Nat × V) :=
  match xs with | [] => [] | x :: rest => (i,x) :: env rest (i+1)
def evaluate (xs : List V) (e : Expr) := Core.eval sem 256 (env xs) e

def truth (v : V) : Option Bool := sem.truth v
def holds (xs : List V) (e : Expr) : Prop :=
  Core.wp (evaluate xs e) (fun v _ => truth v = some true) (fun _ _ => False) 0

-- Each syntactic call gets a distinct universally quantified answer. The
-- caller must establish the precondition even on paths with unused results.
-- Only a reply disallowed by the postcondition may prune the continuation.
def invoke (pre post : Expr) (reply : Int) : Op := fun xs =>
  Core.bind (evaluate xs pre) fun b => Core.choose (truth b)
    (Core.bind (evaluate (xs ++ [.num reply]) post) fun p => Core.choose (truth p)
      (ret (.num reply)) (stop .outside)) (stop .stuck)

def chain (f : Int → Int → Bool) : List V → Bool
  | [.num _] => true
  | .num x :: .num y :: more => f x y && chain f (.num y :: more)
  | _ => false

def compareAll (f : Int → Int → Bool) : Op := fun xs => ret (.bit (chain f xs))
def negate : Op
  | [.bit b] => ret (.bit (!b))
  | _ => stop .stuck

def Valid (inputs : List Int) (pre body post : Expr) : Prop :=
  let xs := inputs.map V.num
  Core.wp (evaluate xs pre) (fun b _ => truth b = some true → Core.wp (evaluate xs body)
    (fun v _ => match v with | .num x => holds (xs ++ [.num x]) post | _ => False) (fun _ _ => False) 0)
    (fun _ _ => False) 0
end Contract
open Contract
