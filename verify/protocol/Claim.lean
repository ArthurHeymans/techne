-- One selected %claim expansion, not advance!, %resume or the scheduler.
-- Opaque payloads have identities but no client operations. The expected
-- dispatch is non-false; the slot at CAS may already be spent.
namespace Claim
inductive V where
  | atom (n : Nat) | args (xs : List Nat) | bit (b : Bool) | unit
  | slot | dispatch | source | target | key | spentMsg | arityMsg
  deriving DecidableEq
inductive Op where
  | pair | empty | head | tail | cas | raise | matchError | action | next
inductive Expr where
  | localVar (i : Nat) | lit (v : V)
  | ite (c yes no : Expr) | seq (a b : Expr) | let1 (i : Nat) (x body : Expr)
  | call (op : Op) (xs : List Expr)
inductive Event where
  | cas (won : Bool) | enter (cell : V) (actual : List V) | next (dst value : V)
  deriving DecidableEq
inductive Outcome where
  | ok (v : V) | wrongArity | consumed | handlerError | stuck
  deriving DecidableEq
structure World where
  slot : V
  log : List Event := []
  deriving DecidableEq
abbrev Run := World → Outcome × World
abbrev Env := List (Nat × V)

def ret (v : V) : Run := fun s => (.ok v, s)
def stop (o : Outcome) : Run := fun s => (o, s)
def bind (p : Run) (k : V → Run) : Run := fun s =>
  match p s with
  | (.ok a, t) => k a t
  | other => other

def applyOp (reply : Option Nat) : Op → List V → Run
  | .pair, [.args xs] => ret (.bit (!xs.isEmpty))
  | .empty, [.args xs] => ret (.bit xs.isEmpty)
  | .head, [.args (x :: _)] => ret (.atom x)
  | .tail, [.args (_ :: xs)] => ret (.args xs)
  | .cas, [.slot, old, new] => fun s =>
    let won := decide (s.slot = old)
    (.ok (.bit won), ⟨if won then new else s.slot, s.log ++ [.cas won]⟩)
  | .raise, [.spentMsg, .source] => stop .consumed
  | .raise, [.arityMsg, .source, .key] => stop .wrongArity
  | .action, vs => fun s =>
    (match reply with | some r => .ok (.atom r) | none => .handlerError,
     {s with log := s.log ++ [.enter s.slot vs]})
  | .next, [to, x] => fun s => (.ok x, {s with log := s.log ++ [.next to x]})
  | _, _ => stop .stuck

def evalArgs (go : Expr → Run) (k : List V → Run) : List Expr → Run
  | [] => k []
  | e :: es => bind (go e) fun v => evalArgs go (fun vs => k (v :: vs)) es

-- Depth exhaustion and unmodelled primitive inputs yield stuck, never a
-- Scheme error that could satisfy an expected failure.
def eval (reply : Option Nat) : Nat → Env → Expr → Run
  | 0, _, _ => stop .stuck
  | fuel+1, env, e =>
    let go := eval reply fuel env
    match e with
    | .lit v => ret v
    | .localVar i => match env.lookup i with | some v => ret v | none => stop .stuck
    | .ite c t f => bind (go c) fun b => match b with | .bit false => go f | _ => go t
    | .seq a b => bind (go a) fun _ => go b
    | .let1 i x body => bind (go x) fun v => eval reply fuel ((i,v) :: env) body
    | .call op xs => evalArgs go (applyOp reply op) xs

def run (code : Expr) (value : Nat) (xs : List Nat) (live : Bool) (reply : Option Nat) :=
  eval reply 64 [(0,.slot),(1,.dispatch),(2,.source),(3,.atom value),(4,.key),(5,.args xs)] code
    ⟨if live then .dispatch else .bit false, []⟩

-- Observable specification
-- Independent of the reflected code.
def spec (arity value : Nat) (xs : List Nat) (live : Bool) (reply : Option Nat) : Outcome × World :=
  if xs.length != arity then (.wrongArity, ⟨if live then .dispatch else .bit false, []⟩)
  else if !live then (.consumed, ⟨.bit false, [.cas false]⟩)
  else
    let log := [Event.cas true, .enter (.bit false) (.atom value :: xs.map V.atom)]
    match reply with
    | none => (.handlerError, ⟨.bit false, log⟩)
    | some r => (.ok (.atom r), ⟨.bit false, log ++ [.next .target (.atom r)]⟩)

-- Concrete replays can see the final slot and calls, not the CAS itself.
-- Keep the full log for positive refinement; omit only CAS in replay checks.
def visible (result : Outcome × World) : Outcome × World :=
  (result.1, {result.2 with log := result.2.log.filter fun e => match e with
    | .cas _ => false
    | _ => true})
end Claim

open Claim
