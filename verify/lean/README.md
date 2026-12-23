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
any declaration; `contract-kind` distinguishes `integer`, `cell`, `total`
and `theorem`.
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

## Lists, recursion and your own theorems

`define-total` defines an ordinary procedure that the prover can reason
about. `define-theorem` defines a predicate and claims that it returns #t
for every argument of its declared types. Specifications, lemmas and proof
hints are all Scheme:

```scheme
(define-total (append2 (xs (List A)) (ys (List A))) (List A)
  "Return XS followed by YS." #:forall (A)
  (match xs ['() ys] [(cons x rest) (cons x (append2 rest ys))]))

(define-theorem (append-length (xs (List A)) (ys (List A)))
  "Appending adds the lengths." #:forall (A) #:by (induction xs)
  (= (length (append2 xs ys)) (+ (length xs) (length ys))))

(append-length '(1 2) '(3))          ; #t, one instance, no prover
(find-counterexample append-length)  ; #f, a bounded search, not a proof
(verify append-length)               ; (proved 2 cached 0)
```

Types are values: `Integer`, `Boolean`, `(List T)` and `(Tuple T ...)`, a
list with one element per type. Use `define` to name one. `#:forall`
declares type variables.

A body uses integers, booleans, lists, `if`, `cond`, `let`, `match`, `and`,
`or`, `not`, `implies`, `equal?`, `length`, integer comparisons, `+`, `-`,
`*`, `min`, `max` and calls to total procedures, including its own. It cannot
use `car` or `cdr` unless a test on the same list has excluded the empty
one, and a `match` must cover every value. Loading the definition checks
this. Lean checks that recursion ends. If it does not decrease a list
argument, give `#:measure` an integer expression that decreases on each
call while it is positive.

A proof tries one search after the hint given with `#:by`:

- `(induction xs)` for a statement about a list parameter.
- `(recursion f x ...)` to follow the recursive calls of `(f x ...)`.

`#:use (lemma ...)` names earlier theorems it may use. If a proof fails,
state the missing step as another theorem. Lean's `grind` applies a lemma
where it finds terms that look like parts of it. It may choose a comparison
as such a part and then miss places where the lemma would help. If so, write
the comparison last: `(implies (all-from? k xs) (or (all-from? j xs)
(< k j)))`, not `(implies (and (<= j k) (all-from? k xs)) (all-from? j xs))`.
The verifier first runs every
theorem on many small inputs, which usually finds the arguments that make a
false one fail. The search stops after five seconds. A false theorem it
misses is only reported as unproved.

`#:requires` gives a total procedure a condition on its arguments:

```scheme
(define-total (item (xs (List A)) (i Integer)) A
  "Return item I of XS, from 0." #:forall (A)
  #:requires (and (<= 0 i) (< i (length xs)))
  (match xs
    ['() (error "No such item")]
    [(cons x rest) (if (= i 0) x (item rest (- i 1)))]))
```

The body may rely on it: `(car xs)` is allowed after `#:requires (pair?
xs)`, and recursion may end because of it. `(error "message")` marks a case
that cannot happen. The verifier proves, as the goal `(calls NAME)`, that no
`error` is reached and that each call of a total procedure meets its
precondition, on the path that leads to it. This includes recursive calls
and calls in theorems, so `(or (null? xs) (= (head xs) (car xs)))` is fine
and the same with the operands swapped is not. If a caller needs a theorem
for this, such as that its argument is sorted, it names it with `#:use`. A
precondition may call a procedure that has one, if that is met for all
arguments: `(and (pair? xs) (< 0 (head xs)))`.

Loading the file already decides where `car` and `cdr` are allowed, so it
has to see the test itself, as `(pair? xs)`. If a procedure such as
`nonempty?` hides it, match on the list and put an `error` in the case for
the empty one. `error` takes one literal string, and the other branches or
the declared result have to give its type. The theorems of `#:use` may also
show that an `error` is not reached. They do not help to prove that
recursion ends. If that needs a fact, test for it and put an `error` in the
other branch. The hint `#:by` of a theorem is not used for its calls.

A total procedure checks neither its arguments nor its precondition when it
runs. The proofs only cover arguments of the declared types that meet it.
Code that is not proved has to see to that itself.

`(techne sorting)` has `sort-by-key`, a stable sort of lists of
`(KEY ITEM)` by integer key. `verify/sorting/theorems.scm` proves that its
keys ascend and that, for each key, the entries are those of the input in
the same order. A total procedure cannot take a procedure such as `<`.

`lisp/editor/merge-spans.scm` uses it to merge highlight spans.
`verify/spans/theorems.scm` proves that `merge-spans` returns separate,
nonempty runs covering the same positions as any input. Nothing in the
verifier knows about sorting or spans.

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

The second command discovers Scheme sources mentioning a definition form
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

Each pure call of a contracted integer procedure gets a distinct
universally quantified candidate result. The caller must establish the
precondition on the path reaching it, even if the result is ignored. Only a
candidate forbidden by the callee's postcondition may prune that path. The
verifier checks the callee separately.

Total procedures do not use that evaluator. `total.scm` prints each one as
a Lean function and each theorem as a proposition, with its lemmas as
hypotheses. The lemmas are checked separately. We trust this translation,
so checking a procedure also compares the Lean function with the compiled
one on up to 40 sample inputs, which include the constants in the code and
those next to them. It leaves out slow runs and prints `(not-sampled NAME)`
if none are left. This and the search for counterexamples run even
if the proof is cached, since they depend on the VM and not only on Lean.
Equality is `equal?`. A type variable stands for any type with elements and
an equality that agrees with `equal?`.

Lean checks groups of obligations with a 60-second deadline per process.
A single obligation is never split. Only `propext`, `Classical.choice` and
`Quot.sound` are allowed in theorem axiom reports.

Theorems concern mathematical integers and finite lists. They exclude
resource failures, including the VM's exact-number size limit. We trust the compiler, VM,
reflection and translation, the correspondence of primitive operations to
the model, the loaded code and the Lean toolchain. This is not a verified
compiler or a sandbox. Keep runtime checks enabled.
