# techne-vm and R7RS

techne-vm implements R7RS-small, but for the liberties under Smaller
choices, below. Conformance is measured by chibi-scheme's R7RS suite, its tests for
SRFI 1, 69, 117 and 133, and the reference implementation tests for
SRFI 113, 115, 128, 130, 132, 133 and 151, against the shipped libraries.
Chibi's SRFI 158 implementation and tests are also loaded unchanged.
These and the r7rs-benchmarks programs are run by
`crates/techne-vm/tests/suites.rs` in every execution mode, except
benchmarks and the large sorting tests in GC stress. Every failure they
still show is listed in
`tests/suites/expected-failures.txt` under the tag of its
deviation, and a test checks that each tag there is documented here.

Libraries (5.6) are supported: `define-library` with `export` (including
`rename` and re-exports of imports), `import`, `begin`, `include`,
`include-ci`, `include-library-declarations` and `cond-expand`, and import
sets with `only`, `except`, `prefix` and `rename`. A library is a module
named by its written name, such as `(srfi 1)`, that sees only what it
imports. Libraries not yet defined are loaded from `a/b.sld` (for `(a b)`)
in the importing file's directory, on `TECHNE_LIBRARY_PATH` or in
Techne's own Lisp: `TECHNE_LISP_DIR`, else `share/techne/lisp` where
Techne is installed, else `lisp/` in the source tree. The R7RS
libraries are views of the root module: `(scheme base)`, `(scheme char)`,
`(scheme complex)`, `(scheme cxr)`, `(scheme case-lambda)`,
`(scheme eval)`, `(scheme file)`, `(scheme inexact)`, `(scheme lazy)`,
`(scheme load)`,
`(scheme process-context)`, `(scheme read)`, `(scheme repl)`,
`(scheme time)`, `(scheme write)` and `(scheme r5rs)`, and so is
`(srfi 69)` (hash tables); `(techne)` is the whole root module.
Techne's own `(srfi 27)` (random numbers), `(srfi 115)` (regular
expressions) and `(srfi 130)` (string cursors) are Scheme libraries in
that directory, such as `lisp/srfi/27.sld`. Also shipped there are
SRFI 1 (lists), 113 (sets and bags), 117 (list queues), 128 (comparators),
132 (sorting), 133 (vectors) and 151 (bitwise operations), from upstream
Scheme implementations. They load only when imported, without the
upstream checkouts or a development shell. Sources, licenses and an
import example are in [lisp/srfi/README.md](../lisp/srfi/README.md).
`(srfi 130)`'s `string-index`, `string-trim`,
`string-split` and the like replace the root module's procedures of those
names, which differ, only where it is imported. Importing another
`(scheme ...)` library is an error, and `cond-expand` knows it is
missing. Syntax (`define`, `lambda`, `if` and the other special forms) is
visible everywhere by its own name, also where an import set leaves it
out; import sets and exports can give it other names. `environment` gives a fresh module seeing only
its imports; `scheme-report-environment` imports `(scheme r5rs)` and
`null-environment` nothing. Ordinary modules (files, the REPL's) see the
whole root module as well as their imports.

## Numbers

Exact numbers are integers (fixnums and bignums) and ratios, inexact
numbers are floats. `/` of exact numbers is exact: `(/ 6 3)` is `2` and
`(/ 1 2)` is `1/2`, and code that wants a float says so with a float
operand or `inexact`. A ratio's arithmetic is exact and allocates, and
its terms can grow; it never becomes a float on its own. Conversions to
floats round to the nearest, and `exact` of a float gives its exact
binary value (`(exact 0.1)` is `3602879701896397/36028797018963968`).
Comparisons between exact and inexact numbers compare exact values.

Non-real numbers are complex, with any two real numbers as parts, so
`1/2+3i` is exact; an exact zero imaginary part makes a number real
(`3+0i` is `3`) and an inexact one does not (`-2.5+0.0i` is not `real?`).
`sqrt`, `log`, `expt`, `asin` and `acos` give complex results outside the
real domain (`(sqrt -4)` is `+2i`), and real ones inside it, as before.
`<` and the other orderings, rounding and integer division take real
numbers only. Ratios and complex numbers live off the fixnum and float
fast paths, as bignums do, so they cost nothing to code that does not use
them.

Exact numbers are bounded: an operation whose result would take more than
2^20 bits (about 315,000 decimal digits), or that would reduce a ratio
with more than one part past 2^17 bits, is refused with an error before
it starts (`num::MAX_BITS`, `num::RATIO_BITS`). A native runs to its end
before a stop reaches its world, and its world's thread runs nothing
else meanwhile: within these bounds every operation ends within about
100 ms (a square root's), where a reduction of two million-bit numbers
took seconds, and powers and parsing far more.

## Continuations

`call/cc` gives a continuation that can be entered again, any number of
times, also once `call/cc` has returned; `dynamic-wind` thunks run on the
way out and in. `call/ec` gives one that only escapes from the call, and is
cheaper. The stack is copied to the heap a segment at a time, sharing what
an earlier continuation copied (`crates/techne-vm/src/vm/continuations.rs`).
What this means beyond R7RS:

- A continuation keeps what it refers to alive, as a closure does: one taken
  in a package keeps that generation of it once it is unloaded.
- It is entered in the task it was taken in, or in a later input if it was
  taken in one (at the REPL). In another task it is an error: what a task
  owns and the parameters it started with are its own.
- One taken in a procedure that Rust called is entered during that call
  only, and one taken in an after thunk that unwinding runs, during that
  thunk only; later is an error the program can catch.
- `(unwind-protect thunk cleanup)` runs CLEANUP once, however THUNK is left
  but by a kill or `emergency-exit`, and neither can be entered again after: for a lock, a
  counter or a file that is let go. Loading a module or a package is one, and
  so is a `for` loop of `(techne sequence)`, which closes what it iterates.
- Entering one does not undo effects: a message received stays received, a
  closed port closed. A `dynamic-wind` that releases a resource in its after
  thunk must take it in its before thunk to be entered again.
- A file's top-level forms are read and evaluated one at a time: entering a
  continuation taken in one goes on with the forms not evaluated yet.

A `guard` none of whose clauses match enters the raise again to raise the
condition there, as R7RS has it: the `dynamic-wind`s in between are left,
entered and maybe left again. Where that cannot be entered (an
`unwind-protect`) the guard raises the condition itself.


## Deviation

This is a choice for the language, not work left.

### `regexp-engine`: regular expressions without look-around

`(srfi 115)` translates SREs to the patterns of Rust's regex crate, whose
matching takes time linear in the text and which searches ropes in place.
It has no look-around and no backreferences (optional in SRFI 115: the
features `regexp-look-around` and `regexp-backrefs` are not provided), and
no grapheme cluster boundaries `bog` and `eog`, though `grapheme` matches
a cluster. Those SREs are errors, and `valid-sre?` says so. Word
boundaries (`bow`, `eow`, `nwb`, `word`) are the engine's, whose words are
also made of combining marks and connector punctuation (`‿`), where SRFI
115's are letters, digits and `_` alone.

## Wrong tests

### `upstream-test-bugs`: tests that expect the wrong result

SRFI 130's tests build their strings from non-ASCII letters (`ÀbÇdÉf`)
when the implementation has the `full-unicode` feature, as Techne does,
but six of them still expect the positions those searches give in
`abcdef`: `À` and `Ç` come after `d` where `a` and `c` come before it.


## Smaller choices

- Literals in code (quoted lists, vectors, strings and bytevectors, and
  their self-evaluating forms) cannot be changed: `set-car!`,
  `vector-set!` and the others raise an error. Data from `read` and from
  constructors can. The check is the kind test these operations already
  make, with the literal flag in its mask.
- Strings are UTF-8 in one block. `string-set!`, `string-fill!` and
  `string-copy!` change the bytes where they are when the new characters
  take as many bytes as the old (always so for ASCII); otherwise the string
  gets new bytes and points to them, keeping its identity, so only a
  string that has changed size pays for an indirection. `string-ref` and
  `string-length` are constant time on ASCII strings and linear otherwise;
  string cursors are the way to walk text: a cursor is a byte offset, of a
  type of its own, so stepping one is constant time whatever the
  characters. String
  literals cannot be changed, and changing a string that is a key of an
  `equal?` hash table loses its entry.
- `utf8->string` refuses invalid UTF-8 (an error naming the byte where
  it starts) rather than replacing it. Bytevector literals, like string
  literals, cannot be changed.
- The standard input and output ports are textual; binary I/O goes
  through bytevector and file ports.
- `current-second` counts from the Unix epoch in UTC, as files and
  protocols do, not in TAI: they are 37 seconds apart.
- Modules but libraries and environments see the root module's names too. A
  program whose own macro defines one of them, not imported, after a use of
  it gets the root's in that use: define it with `define`, or before.
- Where the stack ran out there is no room to call a handler procedure
  (`with-exception-handler`): the handlers outside it hear of the overflow.
  A `guard` takes one with any clause, evaluated once unwound to it, and the
  cleanups on the way run.
- The exponent markers `s`, `f`, `d` and `l` of R5RS read as `e`.
- `write` writes data (numbers, strings, characters, symbols, booleans,
  lists, vectors, bytevectors) as text `read` gives back; other objects (procedures,
  ports, records, hash tables) print as `#<...>`, which does not read. It
  uses datum labels only for cycles; `write-shared` labels all sharing and
  `write-simple` none. Identifiers that could be taken for
  numbers by other readers (`|1+|`, `|+inf.0x|`) are written between bars.
- Floats print with the shortest digits that read back exactly, with an
  exponent outside 1e-6 to 1e21 (`1.0e+21`, `5.0e-324`).
- `string-foldcase` uses Unicode full case folding (`ß` to `ss`) and
  `char-foldcase` its simple one; `digit-value` knows every Unicode decimal digit.
- `features` is `r7rs exact-closed exact-complex ratios complex
  full-unicode`, the operating system and architecture, `techne`,
  `srfi-27`, `srfi-69`, and `regexp-non-greedy` and `regexp-unicode` of
  SRFI 115.
- `exit` and `emergency-exit` ask the host to end the program: the request
  unwinds past every handler (`exit` running `dynamic-wind` exits) to the host,
  which decides what ending means; `techne-vm` exits with the status. They
  need the host-control capability, file procedures and `include` the
  files and loading capabilities, and `get-environment-variable(s)` the
  environment capability; a world without them sees them unbound or
  refused.
