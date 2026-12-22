# Protocol verification benchmark

How much proof work does a Scheme author have to do? Run this from the
repository root with a release build that includes the editor:

```sh
nix develop .#lean --command target/release/techne run verify.scm protocol
```

This is an opt-in benchmark, not a way to install `(techne protocol)`.
It prints Scheme data and exits nonzero on any failed check. It uses the
integer verifier's Lean executable resolver, version guard, deadline and
axiom policy. The three timings include process startup. The model and claim
batches include their controls. The static timing covers the generated client
only. None includes the Nix shell or original tests. No proof cache is used.

## Fixed input

`fixture/` contains the four files added under `lisp/` by the protocol
experiment on gmktec-k11, snapshot `9e788ccbf8cfcd5a5c6cdf28d9ca08434777a87c`.
Their SHA-256 digests are pinned in `benchmark.scm`. Don't change the inputs
to make a proof easier. A new fixture needs a separate baseline. The driver
stages an isolated copy of the current Techne libraries, overlays the frozen
files, and removes the tree on exit. This preserves the editor tests' relative
imports and keeps the mutants out of the checkout.

## What counts as evidence

* **Declaration model.** `declarations.scm` reads the four literal protocol
  declarations in the two test files. The model contains nine edges, with
  state, event, arity and destination. `proofs.scm` generates five obligations
  per declaration: distinct states, deterministic events, closed transitions,
  reachable states and a path to completion from each active state. A path
  need not visit a state twice, so searching up to the number of states
  suffices for these existence checks. This is not a termination guarantee:
  the output protocol can keep writing forever.
* **Unbounded laws.** `Protocol.lean` proves that running concatenated inputs
  equals running the prefix then the suffix, that an abstract atomic slot can
  be claimed at most once, and that a checked ordering certificate excludes
  a second event before the first. The review policy is one line of Scheme
  data: `(review #:preview #:accept)`. Its proof holds for arbitrary prefix
  lengths and argument counts. The same generator checks a renamed state and
  reversed edge order. Neither change needs an edit to a proof or policy.
* **Actual expansion, selected paths.** `static.scm` generates nine integer
  handlers and eight complete literal paths covering every edge. `techne
  verify` checks the compiler's expansion of each path against an independently
  constructed fold over the edges. At each step the handler multiplies the
  accumulated value by ten and adds a handler tag, then does the same for
  each argument. The equality holds for all integer seeds and payloads, not
  just the runtime examples. This checks an observable result, not a general
  theorem about the expander, arbitrary handlers or evaluation order.
* **One selected dynamic edge.** `claim-probe.scm` includes the staged
  library to reach its private `%claim` macro. `%closed-code` returns a
  compiled procedure, the compiler's resolved expression and its captured
  callees. The probe checks primitive identities and uses distinct source and
  destination labels. `claims.scm` serializes the expression as data, not a
  handwritten copy of the transition. `Claim.lean` supplies the primitive
  operations to the shared `lisp/techne/verify/Eval.lean` evaluator and checks
  the result, slot and ordered call log against an independent specification.
  See the scope below.
* **Execution.** The ten original tests run unchanged, including the two-task
  race and stale editor preview. `exercise.scm` also checks 20 traces: each
  complete path directly and split at every active state. It records action
  names and arguments, checks state tags and verifies that wrong arity leaves
  a handle usable while a successful claim spends it. These are tests.

## Manual cost and maintenance

The baseline requires **zero edits to the library or examples, one explicit
ordering policy and zero per-protocol Lean scripts**. All 20 structural
checks and all 17 generated integer obligations run without individual proof
hints. The graph model uses 35 handwritten Lean tactic lines and 44 lines
of definitions and statements. The library implementation has 105 code-bearing
lines out of 136 physical lines. Dividing proof lines by library lines hides
work in the translation and semantics. Report those costs separately.

The shared evaluator and serializer now live in `lisp/techne/verify/`.
Report them separately from the benchmark adapter: moving shared code out
of a fixture is not a reduction in total work. The initial standalone
claim step added 67 Lean lines of semantics and
replay support, 8 of specification, 44 Scheme lines for reflection and
execution, and 120 for serialization, generation and controls. The latter
includes one proof template for all arities: split on slot and handler
outcome, then split just enough list constructors to decide arity and close
by definitional equality. An arbitrary tail remains in the too-long case.
The benchmark checks the next arity beyond the fixture without another
proof template. Let-binding the handler result must still prove; changing
the order in which the macro allocates fresh names must yield identical IR.

The report also counts Scheme lines for projection and path selection,
proof generation and controls, integer clients, the driver and differential
tests. Counts exclude blank and full-line comment lines. Tactics are the
indented lines following each `:= by` in the checked-in model. Generated
text is not handwritten work. Keep these conventions when comparing changes.
Do not combine the different kinds of evidence into a single pass rate.

## Negative controls and remaining gaps

Lean checks that duplicate events break determinism and a trapped state
cannot complete. Adding `#:accept` to `pending` passes all structural checks
but fails the ordering policy. Omitting the static action needs a replayed
counterexample from `techne verify`.

For each arity in the fixture, the claim proof covers every proper argument
list of opaque tokens. Wrong arity must raise without touching the slot.
A lost claim must raise without entering the action. A winner must clear
the slot before entering the action with exactly the original arguments.
If the action raises, the slot stays spent and the continuation is not called.
Otherwise the continuation receives the destination and the action's result.
An unsupported operation or exhausted evaluator depth cannot count as any
of these outcomes.

Seven changes to the staged `%claim` must each produce a concrete witness:
keep the slot live, skip the action, pass the wrong destination, reverse two
arguments, ignore a lost claim, call the handler twice, or enter it before
claiming the slot. Lean must establish both that the observed execution of
the reflected closure agrees with the model and that it differs from the
specification. The replay observes entry, continuation and final slot, not
the CAS instruction itself. The original two runtime checks remain in place.
A shadowed CAS is unsupported, not refuted. A prover timeout, malformed
report or unexpected failure aborts the benchmark.

The proof starts **after event selection**. As a boundary check, corrupting
the destination supplied by `%resume` must leave the isolated claim probe
unchanged but fail the end-to-end runtime test. The step assumes a private
slot holding the expected non-false dispatch or `#f` at atomic CAS. It
models the handler and continuation as procedure calls, not arbitrary syntax
or handler effects. It trusts compiler reflection, serialization, primitive
semantics and the VM. It does not prove the `advance!` guard, dispatch wiring,
late binding, all macro expansions or ownership of the underlying input.
