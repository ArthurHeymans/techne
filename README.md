# Techne

A live, programmable environment in the spirit of Emacs: an editor first,
later the desktop, extended and inspected in its own Lisp while it runs.
[REQUIREMENTS.md](REQUIREMENTS.md) says what it must be,
[PLAN.md](PLAN.md) how to get there, [EDITOR.md](EDITOR.md) designs the
editor, [doc/remote.md](doc/remote.md) how it reaches other machines,
[doc/operations.md](doc/operations.md) commands, the operations they leave and recovery. [doc/manual.org](doc/manual.org) says how to use it, and the
editor itself, under C-h, what each command, procedure and option does.
[Native mail](doc/mail.org) reads IMAP or Maildir, caches/searches with SQLite,
and presents messages with the markdown preview's rich reader; `M-x mail`
opens its dashboard of groups, accounts and folders.
[Terminal buffers](doc/terminal.md) run an interactive shell or a full-screen
program in either frontend; open one with `M-x terminal`.

[Editor packages](doc/packages.md) can be installed from Git and activated on first use.
A package is a directory with a manifest, its libraries and the packages it
depends on, for the editor or for a program without it; those Techne ships
are in [packages](packages).

The Lisp is meant to be a general-purpose language in its own right,
embeddable from Rust. Its runtime is described in
[runtime/TECHNE-VM.md](runtime/TECHNE-VM.md). Its
[shipped Scheme libraries](lisp/srfi/README.md) include lists, sets and
bags, comparators, sorting, vectors, bitwise operations, random sources,
string cursors and regular expressions; [lisp/techne](lisp/techne) adds
base64, hex, SHA-2 digests, HMACs and random bytes (`(techne crypto)`),
UUIDs (`(techne uuid)`), time zones and RFC 3339 (`(techne time)`),
file paths' directories, names and extensions (`(techne path)`),
schemas (`(techne schema)`) and HTTP requests and responses
(`(techne http)`). A deployment imports them too, though it reads no
other file outside its own.

## Try the editor

```sh
nix develop .#window
cargo build -p techne-cli
target/debug/techne window README.md  # or: target/debug/techne term README.md
```

With the default Emacs keys, type `C-c s p` to search the project. Type
`search-project`, move through the matches to preview them, then press
`C-c C-e` to edit the matching lines in a lens. The edits change the source
buffers. Save them explicitly. To inspect the command, type `C-h k C-c s p`.
See the [manual](doc/manual.org) for evaluating Scheme in the running editor.

## Try the private Wayland desktop

In `nix develop .#window`:

```sh
cargo build -p techne-cli --features desktop
target/debug/techne desktop --nested README.md -- foot
```

This opens a window on your existing desktop. The editor and Foot share
one split tree. Click a pane or use `C-x o` to switch. The compositor can
also run without a host window. See [desktop tools](doc/desktop.md) for
Scheme examples, capture tests and current limits.

## Crates

| crate | what |
|---|---|
| `techne-cli` | the `techne` binary: the editor and the other crates' commands as subcommands (`techne help`) |
| `techne-vm` | the Lisp: reader, hygienic macros, compiler, interpreter, Cranelift JIT, generational GC, tasks, worlds; `techne run` and `techne repl` |
| `techne-text` | text documents: changes, revisions, anchors, undo, the edit journal |
| `techne-syntax` | tree-sitter grammars and query helpers shared by the editor and source tools |
| `techne-editor` | documents and views for Lisp, and the runtime frontends attach to; the commands and key profiles are in `lisp/editor` |
| `techne-window` | `techne window`: the editor in a GPU window (winit, wgpu, glyphon) |
| `techne-desktop` | Private headless and nested Wayland outputs (Smithay) |
| `techne-term` | `techne term`: the editor in a terminal, in cells, with the kitty keyboard protocol where there is one |
| `techne-lsp` | `techne lsp`: language server for other editors (Techne's own asks the running VM) |
| `techne-process` | child processes with pipes or a pty |
| `techne-net` | TCP listeners and connections, including verified TLS streams, for the Lisp |
| `techne-store` | bounded asynchronous SQLite/FTS5 primitives; schema and application policy stay Scheme |
| `techne-node` | `techne node`: remote evaluation and processes, sessions, nREPL server |
| `techne-host` | serving deployments from worlds: instances started from snapshots, each request under a lifetime (doc/serverless.md) |
| `techne-sandbox` | a worker process confining itself before it reads tenant code (namespaces, Landlock, seccomp), and the cgroups its supervisor puts workers in |
| `techne-vm-macros` | `natives!` and `procedures!`: natives defined with their signature and docstring, as Emacs's `DEFUN` |

`editors/emacs` has an Emacs client for the nREPL server.

## Building and testing

Everything runs in the flake's dev shell. Nix and rustup use the nightly
pinned in `rust-toolchain.toml` for allocator API work; Miri and the coverage
LLVM tools come from the same toolchain.

```sh
nix develop                     # Rust, valgrind, chez and the pinned test suites
cargo test --release            # all crates
nix develop .#window            # plus what the editor window needs at run time
cargo build --release -p techne-cli                        # target/release/techne
cargo build --release -p techne-cli --no-default-features  # without the editor's frontends, for servers
nix build                       # the package: result/bin/techne, its Lisp in result/share/techne
techne cloud dev app.scm        # serve a deployment (doc/serverless.md) locally, deploying on save
techne cloud dev app.scm --nrepl 0  # ... from a dev world, with an nREPL server for Emacs into it
techne cloud dev app.scm --nrepl 0 --debug  # ... as in production, the nREPL server in a debug instance beside
techne cloud dev app.scm --nrepl 0 --auth   # ... its nREPL clients authenticating with a token
techne cloud dev app.scm --ops 0   # ... serving the operations on its deployments, for the two below
techne cloud deployments app.scm   # the deployments published, the latest first
techne cloud rollback app.scm      # publish the one before again (or the one given by id)
techne cloud serve --state DIR --domain cloud.example   # a cloud of tenants: PROJECT.TENANT.cloud.example, a worker each
techne cloud invite --state DIR acme                    # ... a tenant invited: a token for its projects
techne cloud serve --state DIR --domain cloud.example --nrepl 7888   # ... with an nREPL into projects in production, for their tokens
techne cloud deploy app.scm --to http://127.0.0.1:8788 --tenant acme --project shop   # ... a project uploaded and published
```

`techne-vm`, `techne-node` and `techne-lsp` also build binaries of their own,
which their tests run. The counting allocator, which charges Rust
allocations to the world making them (`counting-allocator` in
`crates/techne-vm/Cargo.toml`), is the application's choice: `techne`
installs it, library crates do not, and their tests turn it on. Those
three binaries need it too: `cargo test -p techne-node` alone skips the
tests running them, `--features counting-allocator` builds them.

`crates/techne-vm/tests/suites.rs` runs the Scheme suites: our own
(`crates/techne-vm/tests/suites/lang`), chibi-scheme's R7RS conformance tests and the
r7rs-benchmarks programs in default, interpreter-only, first-call JIT and
GC-stress modes, plus explicit unoptimized interpreter/JIT modes. All must
agree.
`crates/techne-vm/tests/suites/expected-failures.txt` lists what fails today; any change to
that set fails the run. Useful variables:

- `TECHNE_TEST_MODES=default,jit` selects modes; `no-ir-interp,no-ir-jit`
  checks the unoptimized baseline;
- `TECHNE_BLESS=1` rewrites the expected failures from the run;
- `TECHNE_FUZZ_SEEDS`, `TECHNE_FUZZ_START` size the JIT fuzzer (`crates/techne-vm/tests/fuzz.rs`).
- `TECHNE_GC_VERIFY=1` checks the heap before and after every collection
  and names the slot of a stale or missing root (with
  `TECHNE_GC_STRESS=1`, at every allocation).

Everything the editor loads is documented: every name a module provides,
every built-in, command, mode, option and hook has a docstring following
the convention in [runtime/TECHNE-VM.md](runtime/TECHNE-VM.md)
("Docstrings"). `techne check --all` fails on
anything missing or wrong, as M-x checkdoc shows it and the language
server warns while a file is edited; `crates/techne-editor/tests/help.rs` checks that every
key and name the manual refers to exists. CI also builds the Rust
documentation with warnings denied and checks spelling with `typos`.

The language server reads `lisp/runtime-catalog.json` for the names,
descriptions and macros the node, network and editor libraries add to
the plain language, with the shapes that the macros' files declare.
It does not link those hosts or run their code. The editor tests check
that the committed catalog agrees with a VM with those libraries and
`editor/api.scm` loaded. After changing that interface, refresh it with:

```sh
TECHNE_UPDATE_CATALOG=1 cargo test --release -p techne-editor --test runtime_catalog
```

The catalog is installed with the rest of `lisp/`. The server reports an
error and exits if it cannot read it. Lisp source locations are expanded
against the installed Lisp directory; native source locations against
the build tree, as the VM reports them.

## Performance

Wall time on a shared machine or CI runner depends on the load, so CI compares
instruction counts instead: `runtime/bench/icount.scm` runs each benchmark
under cachegrind with the JIT and with the interpreter and reports the work of
the longest GC pause; it also counts the instructions per request of the HTTP
benchmark's server (`runtime/bench/http`) on in-memory connections, and per
key of the editor's keystrokes. Repeat runs agree to about 0.01%; CI keeps the
history on the `gh-pages` branch and fails a pull request that regresses a
number by more than 5%. For wall-clock comparisons with other implementations
on a quiet machine, see `runtime/bench/run.sh`.

The [language-IR optimization study](runtime/bench/ir/README.md) surveys
Scheme/Lisp compilers and measures paired source transformations in Techne,
with warmed JIT/interpreter microbenchmarks and reproducible raw results.
The [end-to-end follow-up](runtime/bench/ir/END-TO-END.md) measures actual
compiler passes and their compilation, HTTP and editor costs. After
[correctness fixes](runtime/bench/ir/CORRECTNESS.md) and the
[corrected rerun](runtime/bench/ir/CORRECTED.md), all eight passes are enabled
by default, excluding the root boot module. `TECHNE_IR=0` disables them;
individual pass selections and `all,root` remain developer controls.
The [cached-world follow-up](runtime/bench/ir/CACHED.md) preserves logical
inline frames and tests compiled snapshot reuse. Its GC regression is
[fixed in JIT register-root handling](runtime/bench/ir/GC.md).

## License

Techne-authored code and documentation are dual-licensed under
[MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option
(`MIT OR Apache-2.0`).

Imported code retains its original licenses and notices. In particular,
imported Scheme libraries retain their
[upstream licenses](lisp/srfi/README.md#upstream-sources).
See [LICENSE](LICENSE) for the scope of the dual license.

Unless explicitly stated otherwise, contributions intentionally submitted
for inclusion in Techne-authored code are offered under both licenses.
