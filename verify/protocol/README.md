# Protocol verification benchmark

How much proof work does a Scheme author have to do? Run this from the
repository root with a release build that includes the editor:

```sh
nix develop .#lean --command target/release/techne run verify.scm protocol
```

This is an opt-in benchmark, not a way to install `(techne protocol)`.
It prints Scheme data and exits nonzero on any failed check. It uses the
integer verifier's Lean executable resolver, version guard, deadline and
axiom policy. The two positive timings include process startup, not the
Nix shell, mutation checks or fixture tests. No proof cache is used.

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
* **Execution.** The ten original tests run unchanged, including the two-task
  race and stale editor preview. `exercise.scm` also checks 20 traces: each
  complete path directly and split at every active state. It records action
  names and arguments, checks state tags and verifies that wrong arity leaves
  a handle usable while a successful claim spends it. These are tests.

## Manual cost and maintenance

The baseline requires **zero edits to the library or examples, one explicit
ordering policy and zero per-protocol Lean scripts**. All 20 structural
checks and all 17 generated integer obligations run without individual proof
hints. Count the generic work separately. The baseline uses 35 handwritten
Lean tactic lines and 44 lines of definitions and statements. The library
implementation has 105 code-bearing lines out of 136 physical lines. The
ratio of tactic lines to implementation lines is 0.33, not a measure of how
much of the implementation is proved.

The report also counts Scheme lines for projection and path selection,
proof generation and controls, integer clients, the driver and differential
tests. Counts exclude blank and full-line comment lines. Tactics are the
indented lines following each `:= by` in the checked-in model. Generated
text is not handwritten work. Keep these conventions when comparing changes.
Do not combine the different kinds of evidence into a single pass rate.

## Negative controls and remaining gaps

Lean checks that duplicate events break determinism and a trapped state
cannot complete. Adding `#:accept` to `pending` passes all structural checks
but fails the ordering policy. Three independent changes to the staged
**implementation** must also be detected: omitting the static action needs
a replayed counterexample from `techne verify`; skipping a dynamic action
or leaving the dispatch slot live must fail the matching runtime check.
An unrelated error or a prover timeout does not count.

Still unproved: the declaration reader's correspondence with the macro,
expansion for all paths, equivalence of the dispatcher to the abstract
machine, atomicity of the VM's `box-cas!`, and effects of the actual editor
and port handlers. The slot law assumes atomic claims in a serial order and
says nothing about ownership of the original input. A useful next improvement
would move one of the runtime-only mutation checks into the proof column
without adding application annotations.
