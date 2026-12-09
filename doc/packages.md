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
name says so too, and a repository holding one package needs neither. The
packages it depends on must be beside it in the same repository: they come
with the checkout, at the commit pinned, and are made known with it, their
commands not advertised. The packages installed from one source (the same
place and revision) share one checkout, so two of them depending on a
third find the same one. From two revisions of a repository they do not:
a package is in one directory in an editor, and the second is refused.

Installation fetches a private checkout and records the exact commit under
`$XDG_DATA_HOME/techne/packages` (normally `~/.local/share/techne/packages`).
The same declaration reuses its pin offline. In a fresh editor call
`(package-restore!)` to register the installed packages, or repeat just the
install declarations you want. Both take `#:directory` to select another store.
An installed declaration reserves its package identity, commands, option names,
modes, file suffixes, actions (and default actions), global keys, and prefix
labels, including while cold. Setting an existing option is not redeclaring it. Installation
rejects collisions before publishing the checkout; restore preflights the store.
If a publisher crashes leaving `.publishing` in the store, remove the empty directory
only after confirming that no install is in progress.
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
- **Dependencies.** `(depends ((techne mail) (path "../mail")))` names the
  packages whose libraries this one imports, each by its directory relative
  to this one, which must hold a package of that name. A package's files
  import its own libraries and those of the packages it depends on itself:
  an import of another package's, one a dependency depends on included, is
  refused, saying what the manifest lacks. Libraries no package provides
  (Techne's own) and files in no package are not concerned. There is no
  fetching of dependencies in this version.
- **Without the editor.** `techne run FILE` looks for the nearest manifest
  above FILE and uses that package and what it depends on first, so a
  package's programs and tests import its libraries and its dependencies'.
  `(use-package-directory! DIRECTORY)` does the same from Scheme. No code is
  loaded until something imports it.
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
