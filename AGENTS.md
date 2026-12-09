# Working in this repository

## Dogfooding

Use `techne tool` for repository inspection, editing and command execution.
No shell/Python fallback: we deliberately dogfood to improve Techne's design,
not to claim efficiency parity.

- Find or build a binary. Start with `(tool-help)`; request `'recipes`, `'guide`
  or a binding's help only when needed. Reuse session state and batch queries.
- Run external programs through Techne's process tools. Launching `techne tool`
  from the harness is transport, not permission to bypass it with shell scripts.
- Report friction and correctness bugs. When blocked, improve the tools in
  reusable Scheme rather than working around them in shell/Python. No prompt
  hill-climbing or benchmark reruns unless requested.

## Scheme first; Rust only when Scheme is not feasible

As an example a terminal emulator:
Write new functionality in Techne's Scheme (`lisp/`), the way
`../el-be-back` is a whole terminal emulator in Elisp: parsers,
protocols, terminal emulation, document formats and their rendering into
presentations, applications. Do not wrap a Rust (or C) library for a
subsystem because one exists.

Use Rust only where Scheme cannot do the job:

- an OS, hardware or GPU boundary (syscalls, PTYs, sockets, drawing);
- a safety invariant the runtime must hold whatever Lisp does
  (capabilities, the journal, revision checks);
- a measured performance need the VM cannot meet, after trying to meet
  it in Scheme.

Keep that Rust a small mechanism with its policy exposed to Lisp, and say
in the commit why it could not be Scheme.

Write tests in Scheme by default with `(techne test)` (`lisp/test.scm`).
Use `(define-test NAME #:timeout 5 #:skip "why" BODY ...)`, omitting options
as needed, and run `techne test FILE`. Registered files may be loaded for
listing and name selection, but neither operation runs test bodies or
scripts. Tests in a file share one heap and run in registration order; each
must pass alone with `-k`. Mark legacy top-level checks with
`(test-file #:script #t)`; the file id is its single test name.
`#:environment 'editor` installs editor natives for headless tests; the
default `vm` selects VM natives and is not a filesystem sandbox.
Check package manifests and docstrings with `techne check` (`(techne checkdoc)`).
Keep Rust tests for the host contracts they actually observe (for example,
frontend snapshots or process reaping). A test that needs host setup can
still keep its scenario and assertions in a `.scm` file.

## Verify as CI does

`verify.scm` runs what CI runs, by step or tier: `techne run verify.scm
--list` names them. Before handing a change off, run
`target/release/techne run verify.scm fast` inside `nix develop`, and the
steps for what you touched (`unsafe` and `miri` for the VM's unsafe code,
`suites-jit` for the compiler, `keyfuzz` for editor commands).

## Look at what you changed, with screenshots

Before handing off a change that affects what is drawn — a frontend,
rendering, layout, faces, a theme, syntax highlighting, anything whose
result is pixels — take screenshots of it and **look at them yourself**.
Tests passing is not a substitute: they do not see colours swapped,
text clipped, underlines under the wrong thing, or a face silently
drawn plain.

The screenshots are for your own verification, not a deliverable. Do
not hand them to the user as the evidence; say what you looked at and
what you saw (and fix what looks wrong before handing off).

How, without touching the desktop:

    nix develop .#window --command \
      target/debug/techne run crates/techne-window/headless.scm COMMAND...

Inside, `grim FILE.png` takes the screenshot and `wtype` types (start
each `wtype` with a key and a pause, `wtype -k Shift_L -s 300 ...`:
keys a new `wtype` sends before the window has its keymap are lost). Run the debug binary
(`target/debug/techne window FILE`) in the background, give it a few
seconds to draw, then `grim`. Read the PNG back and check it against
what the change was supposed to do — including the corners: mode line,
gutter, minibuffer, popups, unfocused panes. For a change both
frontends draw, check the terminal frontend too (its tests' grids, or
a capture of its output), not only the window.
