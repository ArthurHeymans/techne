# Editor packages

In an editor Scheme session:

```scheme
(import (techne package-install))
(package-install! '(github "alice/techne-rust" (tag "v0.3"))) ; illustrative repository
```

`github` is data, not a procedure. Sources are `(github "owner/repo")`,
`(git "https://…")`, or `(local "/absolute/path/to/git/repository")`. Append
`(branch "name")`, `(tag "name")`, or `(commit "full-object-id")` to select a
revision. The default is the repository's HEAD. To give a source a catalog
name, `(register-package-recipe! '(recipe (alice rust-mode) (github "alice/techne-rust")))`
then `(package-install! '(alice rust-mode))`. The name must match the manifest.

A repository may hold several packages, each in a directory of its own (below).
Of such a one, say which to install with `(package (OWNER NAME))` after the place:
`(github "alice/techne-tools" (tag "v0.3") (package (alice rust-mode)))`. A catalog
name says so too, and a repository holding one package needs neither. Dependencies can live in the
same repository or come from other sources declared in the manifest.
Installation pins the transitive dependencies in an immutable world file. Two
packages can share a dependency, but the editor loads only one version of it.

Installation fetches a private checkout and records an immutable world file under
`$XDG_DATA_HOME/techne/packages/worlds/<sha256>.scm` plus a single atomic pointer
in `profile.scm` (`active`, `previous`, `staged`), serialized with an OS file
lock (`.lock`). Existing `world.lock` + `installed.scm` stores are migrated
automatically on first read. Repeating the same `package-install!` declaration
reuses its pin offline, even when another change is staged or a restart is
pending. Package commands accept `#:directory` to select another data directory
(and `#:store` where applicable to override the content-addressed store).

Pure additions activate live immediately when nothing is staged; upgrades and
removals (`package-upgrade!`, `package-remove!`, or `package-install! ...
#:upgrade #t`) stage a new world in `profile.scm` without mutating the running
VM. Call `(package-activate!)` to promote a staged world (`(package-rollback!)`
to return to `previous` and discard any staged world, `(package-discard!)` to
drop `staged`, `(package-status)` to inspect). On startup, the editor restores
the active world before loading `init.scm`, so calling `(package-restore!)` in
an existing `init.scm` is a harmless repeat. An installed declaration reserves
its package identity, commands, option names, modes, file suffixes, actions
(and default actions), global keys, and prefix labels, including while cold;
upgrades are checked against core, built-ins, and other installed packages
before staging.
The store is managed data, not a working tree to edit. There is no central
catalog, dependency solver or automatic update of moving branches in this version.

In the package's directory, the root of a repository holding one package,
put **one datum**, `techne-package.scm`:

```scheme
(package (alice rust-mode)
  (version "0.1.0")
  (editor "rust.scm"
    (commands (rust-check "Check the Rust project."))
    (options (rust-edition "2024" string "Edition used for new projects."))))
```

`commands` advertises public command names and short descriptions. `options`
declares early options as `(name default "doc" #:type S #:directory-safe B
#:user-only B #:merge M)` (or the legacy 4-tuple `(name default schema "doc")`)
and may be left out. `modes`, `actions`, and `keys` are likewise optional;
package global keys live in `package-emacs-map` / `package-modal-map` beneath
`emacs-map` / `modal-map`, so user `(define-key! emacs-map ...)` overrides them
(binding a key to `#f` in `emacs-map` does not hide a package key — rebind it
in `emacs-map` or edit `package-emacs-map`). `rust.scm` imports `(techne editor)` and uses the normal
`define-command`; it need not redeclare its early options. Neither installation
nor completion evaluates this file. First use runs **trusted Scheme code** in
the editor, not in a package sandbox. Review the source before installing.
The form this was first written in, `(package (alice rust-mode) "rust.scm" (COMMAND
...) (OPTION ...))`, is still read and means the same.

## Package directories

A package is a directory with that manifest, for the editor or without it;
`(techne package)` reads one and needs no editor (`lisp/techne/package.sld`).
A repository can hold several, side by side, as `packages/` does here; a
package's directory holds no other package.

```
mail/
  techne-package.scm
  lib/techne/mail/imap.sld  (techne mail imap)
  editor.scm                the editor's entry, if it has one
  tests/
```

- **Identity & libraries.** A package is named `(owner name)` — two ASCII
  component symbols (printed as `owner/name`), with an optional
  `(version "...")` string. The package `(techne mail)` owns the libraries
  whose names begin with `(techne mail)`: `(techne mail imap)` is
  `lib/techne/mail/imap.sld` in its directory and nowhere else. They belong
  to the world, not to a generation: one instance, whoever imports them,
  staying when the package is reloaded or unloaded. A package cannot use the
  reserved owners `scheme` or `srfi`, shadow a core library under
  `lisp/techne/`, or take a name another directory already has.
- **Dependencies & overrides.** `(depends ((owner pkg) <source>) ...)` names
  the packages whose libraries this one imports. Each source is either
  `(path "relative/dir")` or a Git source: `(github "owner/repo" [ref]
  [(package (owner pkg))])`, `(git "https://…" …)`, or `(local "/abs/path" …)`
  (root manifests only). A package's files import its own libraries and those
  of the packages it depends on directly: transitive dependencies are refused.
  One version per `(owner pkg)` per world: diamond conflicts fail at lock
  time naming both dependency chains, and a root manifest may resolve them
  with `(override ((owner pkg) <source>) ...)`.
- **Lockfiles & content-addressed store.** `(techne lock)` resolves the
  transitive dependency graph, materializes each Git dependency into the
  immutable content-addressed store (`$TECHNE_PACKAGE_STORE`, else
  `$XDG_DATA_HOME/techne/packages/store/<tree-sha256>`), and writes pure-data
  `techne.lock`. Editor installations use the same store and record
  `profile.scm` and `worlds/<sha256>.scm` under `$XDG_DATA_HOME/techne/packages`.
  - `techne lock [DIR] [--check | --frozen | --update] [--store DIR]`
    resolves and writes `techne.lock`, verifies offline (`--check`),
    hydrates missing store entries by exact locked commit (`--frozen`), or
    re-resolves moving refs (`--update`).
  - `techne run --locked [--package DIR] [--store DIR] FILE [ARGS...]`
    verifies `techne.lock` and every `tree-sha256` strictly offline without
    Git or network access, locking VM library resolution to stdlib and
    verified package providers (for reproducible resolution; use `--without`
    for capability restrictions). Library lookup always checks Techne's own
    `lisp/` first so stdlib cannot be shadowed, package `include` stays
    within the package root, and package prefixes are owned by their
    registered provider.
  - `techne lsp` reads `techne.lock`, root `(override ...)`, and the store
    as pure data without evaluating package code.
- **Without the editor.** `techne run FILE` looks for the nearest manifest
  above FILE and uses that package and its path dependencies (`techne run
  --locked` for locked Git/store projects). `(use-package-directory!
  DIRECTORY)` and `(use-locked-package! DIRECTORY)` do the same from Scheme.
  No code is loaded until something imports it.
- **In the editor.** The `editor` clause of `techne-package.scm` is pure
  data and supports `(commands ...)`, `(options ...)`, `(modes ...)`,
  `(actions ...)`, and `(keys (emacs ...) (modal ...))` (with `(prefix
  "KEYS" "label")` for which-key labels). Options are declared early
  (either `(name default "doc" #:type S #:directory-safe B #:user-only B
  #:merge M)` or the legacy 4-tuple `(name default schema "doc")`),
  commands, modes, and actions are offered lazily, and global keys are
  bound in `package-emacs-map` / `package-modal-map` beneath user bindings
  in `emacs-map` / `modal-map` (`advertise-package!`). Installed packages
  and every built-in package under `packages/` (`(techne compile)`,
  `(techne dired)`, `(techne ibuffer)`, `(techne mail)`,
  `(techne markdown-preview)`, `(techne org)`, `(techne terminal)`,
  `(techne vc)`) use the
  same declarative manifest with no bootstrap code.
  The entry and the files it requires from its directory, other than `lib/`,
  load as a generation and reload with the package. The packages Techne
  ships are advertised at start without `(techne package)`, to keep startup
  in its budget: its tests check their manifests and that they depend on
  nothing.

For core editor subsystems under `lisp/editor/` (`lsp`, `direnv`,
`project-settings`), `register-command-package!` registers lazy runtime
commands from a local path. Keep
options and global bindings available early; package-private modes and hooks
needed only after opening a view can live with its implementation. An agent,
check-only or staged invocation cannot activate an unloaded package. A user's
normal invocation activates before argument acquisition/validation, and then
uses the real contract and operation. `unload-package` unloads the running
implementation, not the installed declarations or checkout.
