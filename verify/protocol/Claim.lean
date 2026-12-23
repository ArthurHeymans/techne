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
abbrev Expr := Core.Expr V Op
inductive Event where
  | cas (won : Bool) | enter (cell : V) (actual : List V) | next (dst value : V)
  deriving DecidableEq
inductive Failure where | wrongArity | consumed | handlerError deriving DecidableEq
abbrev Outcome := Core.Outcome V Failure
structure World where
  slot : V
  log : List Event := []
  deriving DecidableEq
abbrev Run := Core.Run V World Failure
open Core (ret stop)

def applyOp (reply : Option Nat) : Op → List V → Run
  | .pair, [.args xs] => ret (.bit (!xs.isEmpty))
  | .empty, [.args xs] => ret (.bit xs.isEmpty)
  | .head, [.args (x :: _)] => ret (.atom x)
  | .tail, [.args (_ :: xs)] => ret (.args xs)
  | .cas, [.slot, old, new] => fun s =>
    let won := decide (s.slot = old)
    (.ok (.bit won), ⟨if won then new else s.slot, s.log ++ [.cas won]⟩)
  | .raise, [.spentMsg, .source] => stop (.raised .consumed)
  | .raise, [.arityMsg, .source, .key] => stop (.raised .wrongArity)
  | .action, vs => fun s =>
    (match reply with | some r => .ok (.atom r) | none => (.raised .handlerError),
     {s with log := s.log ++ [.enter s.slot vs]})
  | .next, [to, x] => fun s => (.ok x, {s with log := s.log ++ [.next to x]})
  | _, _ => stop .stuck

def sem (reply : Option Nat) : Core.Sem V Op World Failure :=
  ⟨(fun v => some (match v with | .bit false => false | _ => true)), applyOp reply⟩

def run (code : Expr) (value : Nat) (xs : List Nat) (live : Bool) (reply : Option Nat) :=
  Core.eval (sem reply) 64 [(0,.slot),(1,.dispatch),(2,.source),(3,.atom value),(4,.key),(5,.args xs)] code
    ⟨if live then .dispatch else .bit false, []⟩

-- Observable specification
-- Independent of the reflected code.
def spec (arity value : Nat) (xs : List Nat) (live : Bool) (reply : Option Nat) : Outcome × World :=
  if xs.length != arity then ((.raised .wrongArity), ⟨if live then .dispatch else .bit false, []⟩)
  else if !live then ((.raised .consumed), ⟨.bit false, [.cas false]⟩)
  else
    let log := [Event.cas true, .enter (.bit false) (.atom value :: xs.map V.atom)]
    match reply with
    | none => ((.raised .handlerError), ⟨.bit false, log⟩)
    | some r => (.ok (.atom r), ⟨.bit false, log ++ [.next .target (.atom r)]⟩)

-- Concrete replays can see the final slot and calls, not the CAS itself.
-- Keep the full log for positive refinement; omit only CAS in replay checks.
def visible (result : Outcome × World) : Outcome × World :=
  (result.1, {result.2 with log := result.2.log.filter fun e => match e with
    | .cas _ => false
    | _ => true})
end Claim

open Claim
