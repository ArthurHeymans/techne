# Statically checked integer contracts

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
nix develop .#lean --command target/release/techne run verify.scm lean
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

Use a literal docstring, fixed integer parameters, boolean `#:requires` and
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
`lisp/techne/verify/worker.scm` maps terms to predicate transformers in
`lisp/techne/verify/Core.lean`. Each call must establish its precondition
on the path reaching it. Its continuation must work for **every** result
allowed by the postcondition. Lean checks the batch with a 60-second
process deadline. Only `propext`, `Classical.choice` and `Quot.sound` are
allowed in theorem axiom reports.

The theorem concerns mathematical integers. It excludes resource failures,
including the VM's exact-number size limit. We trust the compiler, VM,
reflection and translation, the correspondence of primitive operations to
the model, the loaded code and the Lean toolchain. This is not a verified
compiler or a sandbox. Keep runtime checks enabled.
