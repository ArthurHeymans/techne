namespace Contract
open Core (ret stop)
inductive V where
  | num (n : Int) | bit (b : Bool) | cell | unit | message
  | pair (lo hi : Int) | last (n : Int) | stack (xs : List (Int × Int))
abbrev Run := Core.Run V Int Unit
abbrev Op := List V → Run
abbrev Expr := Core.Expr V Op
def sem : Core.Sem V Op Int Unit :=
  ⟨(fun v => match v with | .bit b => some b | .pair _ _ => some true | _ => none), fun op => op⟩
def bin (f : Int → Int → Int) : Op
  | [.num a, .num b] => ret (.num (f a b))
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

-- A malformed comparison must not become a false value that not can turn
-- into a proof. Validate the entire tail even if the first test is false.
def chain (f : Int → Int → Bool) : List V → Option Bool
  | [.num x, .num y] => some (f x y)
  | .num x :: .num y :: more =>
    match chain f (.num y :: more) with
    | some b => some (f x y && b)
    | none => none
  | _ => none

def compareAll (f : Int → Int → Bool) : Op := fun xs =>
  match chain f xs with
  | some b => ret (.bit b)
  | none => stop .stuck

example (f : Int → Int → Bool) (x y s : Int) :
    compareAll f [.num x, .num y, .cell] s = (.stuck, s) := by rfl

def negate : Op
  | [.bit b] => ret (.bit (!b))
  | _ => stop .stuck

def Valid (inputs : List Int) (pre body post : Expr) : Prop :=
  let xs := inputs.map V.num
  Core.wp (evaluate xs pre) (fun b _ => truth b = some true → Core.wp (evaluate xs body)
    (fun v _ => match v with | .num x => holds (xs ++ [.num x]) post | _ => False) (fun _ _ => False) 0)
    (fun _ _ => False) 0
-- One exclusive integer cell. Preconditions and both postconditions are
-- pure and receive snapshots as numbers, never references to the store.
def readCell : Op
  | [.cell] => fun s => (.ok (.num s), s)
  | _ => stop .stuck
def writeCell : Op
  | [.cell, .num x] => fun _ => (.ok .unit, x)
  | _ => stop .stuck
def raiseError : Op
  | [.message] => stop (.raised ())
  | _ => stop .stuck

theorem wp_read (q : V → Int → Prop) (ex : Unit → Int → Prop) (s : Int) :
    Core.wp (readCell [.cell]) q ex s ↔ q (.num s) s := by rfl
theorem wp_write (q : V → Int → Prop) (ex : Unit → Int → Prop) (s x : Int) :
    Core.wp (writeCell [.cell,.num x]) q ex s ↔ q .unit x := by rfl

def CellValid (old : Int) (inputs : List Int) (pre body post onError : Expr) : Prop :=
  let args := inputs.map V.num
  let snapshots := V.num old :: args
  Core.wp (evaluate snapshots pre) (fun b _ => truth b = some true →
    Core.wp (evaluate (.cell :: args) body)
      (fun v new => match v with
        | .num x => holds (snapshots ++ [.num x, .num new]) post
        | _ => False)
      (fun _ new => holds (snapshots ++ [.num new]) onError) old)
    (fun _ _ => False) 0

end Contract
open Contract
