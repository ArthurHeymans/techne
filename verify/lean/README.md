# Statically checked Scheme contracts

Import `(techne verify)` in a Scheme file or library. No prover, process
capability or checkout is needed to load or call its procedures.

```scheme
(import (techne verify))
(define-verified-integer (gap a b)
  "Return the distance from A to B."
  #:requires (<= a b)
  #:ensures (r) (= (+ a r) b)
  (- b a))

(define-verified-integer (distance a b)
  "Return the absolute difference between A and B."
  #:requires #t
  #:ensures (r) (>= r 0)
  (if (< a b) (gap a b) (gap b a)))
```

The definition declares a contract. It does **not** mean a proof has run.
Every call checks the argument types, precondition and postcondition.
`(integer-contract gap)` returns a declaration record, or `#f` for an
ordinary procedure. Use `contract-name`, `contract-parameters` and
`contract-result` for the names and `contract-before`, `contract-body`
and `contract-after` for copies of the resolved terms.
The contract follows the procedure, not its name.
Calls capture callees at definition time: replacing `gap` does not change
the `gap` used by an existing `distance`. Redefine `distance` to use the
replacement. An unchecked replacement has no contract.

## Try a proof interactively

In a host REPL with Lean available, use the same prover as the CLI:

```scheme
(import (techne verify prover))
(map car (verification-obligations distance)) ; (gap distance), no Lean launch
(verify distance)                            ; (proved 2 cached 0)
```

Pass a procedure, not a quoted name. The proof covers that procedure and
its captured dependencies. `(procedure-contract proc)` returns a copy of
any declaration; `contract-kind` distinguishes `integer`, `cell` and `scan`.
The regular VM requires only `(techne verify)` to run contracted code.

## State and exceptional exits

```scheme
(define-verified-cell (withdraw! balance cost)
  "Subtract COST or raise without changing BALANCE."
  #:modifies (old new)
  #:requires (and (>= old 0) (>= cost 0))
  #:ensures (r) (and (>= old cost) (= r new (- old cost)))
  #:raises (and (< old cost) (= new old))
  (let ((n (unbox balance)))
    (if (< n cost) (error "insufficient")
        (begin (set-box! balance (- n cost)) (unbox balance)))))
```

The first argument is a private box holding an exact integer. The remaining
arguments are exact integers. `old` and `new` name snapshots of the cell,
not handles. Only the body can access the box. It may read it, write an
integer, call a pure contracted procedure, sequence expressions and signal
`(error "literal message")`. `#:raises` specifies the state on that path.
It neither rolls back a write nor handles the exception for the caller.
The runtime checks the exceptional predicate before re-raising. The proof
assumes no other task accesses the box during the call. It does not infer
ownership, model multiple boxes or prove atomicity.

## Structural induction

The editor uses this declaration in `lisp/editor/merge-spans.scm`:

```scheme
(define-verified-scan (merge-spans spans)
  "Return separate runs covering exactly the positions in SPANS."
  #:sort sort
  #:order (a b x y) (< a x)
  #:join (a b x y) (if (<= x b) (list a (max b y)) #f)
  #:ensures separated-cover)
```

The input is a finite list of two-element lists of exact integers with
start strictly below end. Empty input is allowed. The reflected comparison
and join each receive the endpoints of two spans. A join returns a combined
span or `#f` to finish the open span. The only scan contract so far is
`separated-cover`: every output span is valid, ends strictly before every
later span starts, and the union of half-open intervals is unchanged.

The order rule requires strictly comparing starts; a comparator that breaks
start ties by end is outside this rule. The proof template tries the canonical
merged interval when endpoints touch or overlap and emits the open run
otherwise. A different valid representation may need a different proof.

`Scan.lean` proves a structural induction rule over arbitrary list lengths.
`contract-scan` exposes the reflected comparator, complete fold step and
finalizer. The automatic proof checks the initial empty accumulator,
replacement or emission of a run, and the final reversal. It assumes that
the captured `sort` returns an ordered permutation, the prelude's `fold`
implements a left fold, and no other task mutates the input. The checker
does not verify arbitrary named `let` loops or the sorting code.
`verify/spans/tests.scm` checks that boundary independently and requires
concrete failures for both adjacency and containment mutations. For an
uncached scan, the verifier first tries small pairs. If it finds a runtime
violation it asks Lean to prove the **negation** of the universal contract
using that pair. An unsuccessful refutation is not a proof of correctness.
If no witness is found, the original induction proof is still required.

## Checking a build

With Lean 4.34.1 on PATH, run `techne verify FILE...` on **trusted** files.
Files share one package, found above the files or chosen with `--package DIR`.
The verifier uses `techne run` to set up the package, including `--locked`
and `--store DIR` for offline dependency resolution. Use `--` before files
whose names start with a dash.
This loads and executes the files, including their imports. Use a small
entry file importing the libraries to check if application startup has side
effects. The command checks the declarations collected during this load and
their callees. It rejects an empty batch or a binding changed during the
load. It does not certify future loads, unexecuted definitions or live names.

From the repository root with a release build, use the pinned toolchain:

```sh
nix develop .#lean --command target/release/techne verify lisp/web/viewport.scm
nix develop .#lean --command target/release/techne run verify.scm lean protocol spans
```

The second command discovers Scheme sources mentioning the definition form
with `git grep`, excluding the macro library, driver and negative tests.
It checks each source separately, then tests a separate library, a changed
callee and callers with insufficient guarantees. CI runs this step without
reusing results.
`--cache TRUSTED-DIR` is opt-in. Use a private directory and a pinned
toolchain. The verifier resolves `TECHNE_LEAN` or looks for `lean` on
PATH. The cache is trusted build state, not portable proof evidence. Each
key covers the executable's path and digest, model, proof script, resolved
obligation and the callee summaries it uses. Changing shared libraries or
a wrapper's dependencies without changing the executable requires a fresh
cache. The Nix shell pins the entire toolchain.
Even a cached caller needs successful checks of its captured callees.

The command prints the parameter names for each Lean goal. A failed batch
exits nonzero. On proof failure it also tries a small set of concrete inputs
and reports a counterexample only after replaying a contract violation in
Techne. A timeout or unsolved goal alone does not refute a contract.

## Scope and trust

For `define-verified-integer` use a literal docstring, fixed integer parameters, boolean `#:requires` and
`#:ensures` expressions and a single integer body. The result binder is
visible only in the postcondition. Use exact integer and boolean literals,
`if`, `let`, `let*`, `and`, `or`, `not`, `implies`, comparisons including
chains, `min`, `max`, `+`, `-` and multiplication by literals. Bodies can
call previously contracted module procedures. Recursive definitions,
indirect calls, external lexical captures, mutation and unmodeled operations
are rejected. An impossible precondition makes the theorem vacuous.

`%closed-code` in `crates/techne-vm/src/compiler/reflect.rs` reflects the
same resolved expressions the VM compiles. It captures the actual callee
values for both consumers. The Scheme library checks sorts and identities.
`lisp/techne/verify/expr.scm` encodes expression data. `Eval.lean` evaluates
that data in a domain with primitive operations and a store. It also derives
the weakest precondition rules from execution. The same evaluator runs the
protocol benchmark's claim steps. Running out of expression depth or getting
stuck does not count as a modeled exception or a proof.

Each pure call gets a distinct universally quantified candidate result.
The caller must establish the precondition on the path reaching it, even
if the result is ignored. Only a candidate forbidden by the callee's
postcondition may prune that path. The verifier checks the callee separately.
Lean checks groups of obligations with a 60-second deadline per process.
A single obligation is never split. Only `propext`, `Classical.choice` and
`Quot.sound` are allowed in theorem axiom reports.

The theorem concerns mathematical integers. It excludes resource failures,
including the VM's exact-number size limit. We trust the compiler, VM,
reflection and translation, the correspondence of primitive operations to
the model, the loaded code and the Lean toolchain. This is not a verified
compiler or a sandbox. Keep runtime checks enabled.
