# Techne: the editor

Status: design for the editor probe (PLAN.md Stage 1, workstream B), agreed with
Arthur after two independent reviews (GPT-6 Astra) and a study of `../neomacs`
and `../doomconfig`. Section 13 lists what is deliberately left open; the first
slice tests the rest. Where a promise here exceeds what is specified, the
specification wins.

The editor comes before the desktop. It runs hosted in an ordinary window and in
a terminal; later it runs remotely in a browser, and the same window model
becomes the desktop (section 9). Nothing here depends on Wayland.

## 1. What a buffer is

"Buffer" stays the user-facing name for anything you can switch to: a file, an
agenda, a terminal, a conversation. Underneath it is not always mutable text.
Emacs got the uniform interaction right (everything moves, searches, selects and
copies the same way) and the universal mutable-text storage wrong (Magit status
is not text to edit with `inhibit-read-only`).

| Layer | What it is | Examples |
|---|---|---|
| Resource | Durable identity and execution context; no authority | a file, mailbox, repository, conversation |
| Document or model | The authoritative state | a text document (rope); a git model, query result, mail index, terminal grid, conversation log |
| View | One interaction with that state | selections, scroll anchor, folds, input profile; two views of one document differ |
| Presentation | An immutable snapshot of logical rows (section 2) | derived; maps back to targets and source ranges |

Commands act on typed targets. Staging a hunk is an action on a hunk target, and
the status view is presented again from the git model; deleting display text
never stages anything. Closing the last view of a buffer never silently drops a
dirty document or a persistent task.

How applications map:

- **Source file:** text document; edits are revision-checked transactions.
- **VCS status, agenda, mail list:** a model plus a row provider; actions on
  targets (hunk, heading, message). Agenda actions edit the underlying Org text.
- **Terminal application:** the terminal engine's cell grid and bounded
  scrollback. Its rows are fixed-width cell rows with continuation cells for
  wide characters and soft-wrap marks for copying; they are never reflowed.
  Input goes to the PTY; a copy mode selects. (This is the terminal *buffer*;
  the terminal *frontend* is section 6.)
- **REPL, agent conversation:** a log of entries (inputs, results, conditions,
  messages, tool calls) as rows, plus an editable input document.
- **Lens:** rows whose text maps to `{document, revision, anchored range}`
  segments with non-editable separators; editing goes through to those
  documents. Edits across segment boundaries are refused. The documents own
  those edits and their history: undo in a lens undoes its edits' units in
  their documents (and refuses when you changed a document since: undo there
  first); the lens has no history of its own, and a change through it that
  stops part way says so.

### Buffers, modes and options

Three concepts carry what differs between buffers, instead of properties
hung on documents, hooks and per-feature special cases. Agreed with Arthur
after two reviews (Claude Opus 5.5 and GPT-6 Astra); everything here is Lisp
policy, and Rust sees only the resolved display settings of a pane
(section 6).

- **Buffer:** a record: its name, its model (a document or a lens), its
  major mode, the mode's own state (a REPL, an inspector's stack, a view's
  rows) and the view it was last shown in. The buffer list holds buffers;
  the buffer of a document is found by its identity. Killing a buffer
  forgets all of it.
- **Mode:** a named bundle owned by the package that defines it, with one
  parent: keymaps (one for chords, the Emacs profile and modal insert
  state, and one for modal normal and visual states), layers, how to find
  the target at a position, option settings, and language services (the
  module code evaluates in). A buffer has one major mode, chosen from its
  file's name or by whoever makes it; `M-x scheme-mode` changes it. The
  chains so far: fundamental → text, conf, prog → scheme; fundamental →
  special → log (*Messages*, shell output), rows (structured views) →
  inspector; fundamental → lens, itl. A **minor mode** is the same kind of
  bundle without a parent, turned on by a boolean option of its name
  (below), so Doom's `(add-hook 'prog-mode-hook #'todo-mode)` is one
  setting.
- **Option:** a declared value with a default, a type and documentation.
  Settings are made in cells: a buffer, a mode, or global (a view's cell
  is kept in the rule for when a command needs it). The more specific cell
  wins: buffer, then the major mode and its parents, nearest first, then
  global, then the declared default. Within a cell, the user's setting
  beats the one a mode's package made. So `special-mode` turning
  `read-only` on is not undone by a global setting, and a user who wants
  otherwise sets it on that mode. `explain-option` says which cell won and
  who set it. Options are configuration, not state: what a feature
  remembers (an undo history, a REPL's inputs) lives in its own record.
  A buffer's settings are its user's, as its text is: one made by a
  package's command stays when the package is unloaded. A package
  configures buffers through settings of its modes, or global ones,
  which unloading takes back.

Keymaps follow the rule options do: the more specific scope wins (section
4). Hooks remain for reacting to events (after a command, after saving),
never for configuring a buffer.

## 2. One presentation primitive: logical rows

A presentation is an ordered stream of **logical rows**. Providers produce
logical content; **frontends produce visual lines**: wrapping, shaping and
measuring happen only in the frontend, and wrapping never changes a row's
identity. A logical row has:

- a stable key (scroll anchors, folds and row selections survive updates; a
  key, once deleted, is never reused within the presentation);
- text runs: text, a style role, an optional target and an optional source map
  (the source range each run's text came from, or none for generated text);
- section metadata (id, depth) for folding and navigation, not a widget tree;
- or, instead of text, one embedded block of a negotiated type (image, rule,
  progress bar) with intrinsic size constraints; the frontend decides its
  realized size.

This is an experiment with named limits, revisited after the first slice:

- **Columns:** a presentation may declare column stops with declared or bounded
  widths, so lists and logs align with proportional fonts. Widths are never
  found by scanning every row. Tables in the first slice have no spanning or
  wrapped cells.
- **Inline images** inside running text are promoted to their own block rows at
  first; a richer inline layout is not assumed.
- **Two-dimensional content** (a PDF page, a graph) is a block that draws and
  hit-tests itself in the frontend; it exposes targets but gives up the generic
  text features.
- **Side-by-side diffs** are two views plus alignment groups (which rows
  correspond) and coordinated scrolling; padding fills wrapping differences.
- **Bidirectional text** keeps logical order in the source; logical and visual
  cursor motion are separate commands, and a visual selection may paint as
  several rectangles.

Shared semantic operations (motion, search, selection, copy, the target at
point, what an agent is shown) are written once over logical rows; each frontend
supplies a layout adapter for the geometric parts (section 6).

**As built** (`techne_editor::presentation`, `lisp/editor/views.scm`). A
buffer's content is a document or a presentation; a view, its selection and
every motion, search and command work on either. A presentation's text is its
rows' texts between line breaks, so the frontends draw it as any text and the
Emacs-style interaction comes for free; what makes it a presentation is that
rows are keyed. Setting new rows changes the text only where rows differ, row by
key, so a caret, a scroll anchor or another view on a row that stays follows it
through additions, removals and edits of other rows; a row moved among the
others is shown anew. Runs carry a face or an excerpt of a document (a lens),
and the target at a position is found by the row's key, never its line number.
A presentation keeps no undo history: its revisions record displayed text
and source identities, including empty excerpts. They are kept a bounded
number back to map positions and refuse stale edits of retargeted sources.
A long presentation changes a run of its rows at a time
(`presentation-splice-rows!`), the diff worked out between the rows kept
around them: the rows changed are made and compared, the others only
passed over in Rust (their starts counted again, their excerpts moved to
where their text is now), some 40 µs for one row of 16000. It finds the
rows of a range (`presentation-rows-between`) by where they start.
Columns are padded in characters for now (no column stops for proportional
fonts yet), and sections and folding are not built; embedded blocks are
images, as projections (section 3). Frontends still receive text; keys
go to them when a frontend needs row deltas or row-level geometry.

**Rich text, as built** (`lisp/editor/rich.scm`, `markdown.scm`). A
format-neutral tree of headings, paragraphs, lists, quotes, code blocks,
tables and rules, with strong, emphasised, struck, code, link and image
inlines whose text is spans of a document or generated, is rendered once
into a presentation's rows; formats only parse into it. Its look is the
`rich.` faces' (headings in sizes of their own, prose in a variable-pitch
font, code and tables in the fixed one, code coloured in its language);
links are targets, and text from a document is edited through to it, the
markup hidden staying as it was; a row shown again keeps its key while it
shows the same place of its document, so a caret stays on its text. A
list item or a quote wraps under its text, a heading's rule and a
thematic break reach across the pane, and an image of a file shows above
its description once it has loaded, loading when its row is shown.
A buffer of rich text is made of units, its top-level blocks and the
items of its top-level lists, each rendered alone; `rich-splice!` shows
new units in place of old ones, their rows only. Markdown rendered again
(`markdown-render!`) parses from a unit before the first one edits touch
until the parse starts a unit where an old one started, in the same
state, and renders those units: an edit to one item of a list of 8000
takes a millisecond in release, mostly passing over the units' starts. A single huge unit other than a list (a code block
of thousands of lines) is still rendered whole.
Markdown is the first format: `markdown-preview` follows a buffer, and
*eldoc* renders a language server's hover.

## 3. Layers instead of text properties and overlays

Meaning attached to ranges without changing source text, split by purpose:

1. **Annotations (meaning):** syntax classes, diagnostics, links, targets,
   source maps.
2. **Decorations (looks):** style roles, underlines, gutters, selection and
   search highlights, inline hints.
3. **Projections (layout):** folds, replacement displays, virtual lines,
   embedded blocks.

Each layer has an owner scope and generation (PLAN.md, language step 5), so
unloading a package removes its layers. Ranges are anchors with explicit
insertion affinity and deletion behavior, and carry the revision they were
computed for; late results for an old revision or generation are dropped or
revalidated. No layer runs code during layout. Faces become named style roles
resolved by the theme; composition follows layer classes, not priority-number
races. The inspector can answer "why is this underlined" and "who hid these
lines". A view has an explicit read-only editing restriction; commands also
check their buffer's `read-only` option when they edit, never when it is
drawn. Generated writers use separate views and the text primitives.
Neither the option nor the view restriction is a security boundary in the
trusted editor world. Generated text, hidden text and lens separators are
copyable but not editable.

**Faces, as built** (`lisp/editor/faces.scm`, `techne_editor::faces`). A
face is a named, partial set of attributes (colours through a palette,
weight, slant, underline, strike, extend, family, height), declared with
`define-face` and set with `set-face!`, both scope-owned as options are; a
theme is a package of palette and face settings. Names are dotted and a
name nobody declared stands for its longest declared prefix, so a package
specialises a meaning (`link.directory`) and is themed wherever the meaning
is; `explain-face` says where each attribute came from. Layers still
return `(from to face)`, but the runtime alone knows what the names mean:
it takes Lisp's resolved table when its generation changes and composes
overlapping ranges in the order given (tree-sitter syntax at the bottom —
the runtime's own layer, its capture names naming faces by the usual
dotted convention — then a presentation's own faces, then modes least
specific first, then a search's matches: layer classes in the small,
until layers declare theirs), patching attribute by attribute into
flat spans of interned styles. A snapshot carries the style table and the
chrome's styles (mode line, cursor, region, line numbers, popups are faces
like any other); face names never reach a frontend. Each frontend only
realizes styles: the terminal builds SGR at its colour depth, the window
draws backgrounds and underlines as rectangles and foregrounds as coloured
spans, and shapes the text in each style's weight, slant, family and
height: a heading can be larger and prose proportional beside fixed-pitch
code, a line as tall as its tallest text. Its geometry (scrolling,
keeping the caret visible, clicks) is counted from the shaping it draws
(section 7). The terminal has one font and one cell height, and draws
weights, slants and colours. An unknown face is reported once and drawn
plainly. Buffer- and mode-local face settings, the
mode line as styled runs, and "why is this underlined" at a position are
still to come.

**Projections, as built** (`buffer-projections` in `lisp/editor/modes.scm`,
`techne_editor::images`). A mode lays text out with `#:projections`, a
procedure of the visible range as layers are, giving `(hang LINE AT)`, a
line whose wrapped lines start under the character at AT (a list item's
under its text), and `(block AT IMAGE)`, an image shown as a block of its
own above the line AT is on, fitted to the pane's width. Images are
decoded in Rust (`image-load`: PNG, JPEG, GIF, WebP, BMP and SVG, by
one of two decoding threads while the calling task waits, kept by path
and modification time) and are values any mode can show: an image file's
buffer, thumbnails in a listing, a notebook's plots. What one may cost is
bounded before decoding (64 MiB of file, 64 megapixels), and an SVG
reads no other file. The window draws blocks as textured quads and counts
them in its geometry, scrolling and paging in the heights drawn; the
terminal hangs lines in cells and shows no images yet (kitty's protocol
would).
Folds and replacement displays are still to come.

**Syntax, as built** (`lisp/editor/syntax.scm`, `techne_editor::syntax`).
A language is declared in Lisp (`define-language`): a grammar the runtime
has built in, the file suffixes it is for, its highlight queries (the
grammar's own unless given, read first-pattern-wins or last-pattern-wins
as they are written) and a query capturing its definitions. A document's
tree follows the document's own changes: each change since the tree's
revision is replayed onto it and it is parsed again incrementally, within
the snapshot's budget or else on a worker thread; until then the edited
tree is drawn, its nodes moved with the text. Capture names name faces;
a node gets one capture, and nodes inside it paint over it. Lisp reads the
trees (`node-at`, `node-parent`, `node-children`, `syntax-captures`), and
the structural commands are Emacs's for its tree-sitter modes: C-M-f,
C-M-b, C-M-u, C-M-d, C-M-k, C-M-SPC, C-M-a, C-M-e, C-M-h, and C-= to
select the node around the selection; imenu lists the definitions.
Injections (code inside markdown, say) and locals queries are not read
yet.

## 4. Positions and the editing algebra

Coordinate spaces stay separate:

- **source positions:** byte offsets at a document revision;
- **editing units:** graphemes, words, syntax objects;
- **presentation positions:** row key plus an offset inside the row's text,
  plus an affinity (which side of a wrap or a run boundary the caret is on);
- **screen positions:** frontend geometry, never stored.

LSP conversions happen in the LSP adapter. There is no universal "column".

The algebra:

- **Ranges** are half-open source ranges `[start, end)`. Vim's inclusive
  selections are an input-profile view of them; linewise ranges own their
  final newline, and at the end of a file without one, deleting the last line
  removes the preceding newline instead.
- **Selections** are an ordered, normalized set (overlapping ones merge) with a
  primary selection that keeps its identity across merges. A selection is a
  directed anchor/head range, a caret when empty.
- **Motions** return a destination; **operator extents** are computed from a
  motion by the operator's rules (`w` moves to the next word start, `dw`
  deletes to it, `cw` changes only to the end of the word). Text objects
  return extents directly.
- **Operators** consume extents and produce one transaction.
- **Edits name what they saw.** An edit computed from text as it is now and
  applied at once (typing, an operator) goes against the current revision
  (`view-edit!`). One computed from text that may have changed before it is
  applied (a command that waits for a process, a service or an agent) names the
  revision it was computed against (`view-edit-at!`): it is moved past what
  changed since, or refused, naming who changed the same text. `C-u M-|`
  replaces the region with a command's output so.
- **Rectangles** are resolved by the frontend from screen geometry into a set
  of source ranges; they are not a permanent range kind. (Deferred: not in the
  first slice.)

Two input profiles share the commands and algebra:

- **Emacs chords** (the default): point and mark are the primary selection and
  its inactive saved anchor.
- **Modal** (Vim-like): normal, insert, visual and operator-pending states.

"Equal" means equal standing in the architecture and an agreed minimal set in
the first slice, not parity with Emacs or evil: insert and delete, motions by
character, word, line and buffer, kill/yank (copy/paste) and registers, undo,
search, and for the modal profile counts, `d`/`c`/`y` with motions and a few
text objects, and `.` for simple changes.

Keymaps resolve through declared scopes with a specified precedence, the more
specific first: transient controls (the minibuffer), the minor modes on in the
buffer (by a buffer or mode setting), the major mode and its parents, the minor
modes on globally, then the profile's own keymap. Each mode has a keymap per
input state: chords (the Emacs profile, modal insert state) and modal normal
state. In normal and visual state the modes' normal keymaps come first, then
the profile's and Vim's own keys; the modes' chord keymaps take what Vim leaves
unused (control and meta chords, RET). One resolver answers for dispatch,
which-key, M-x's key column and the keys a terminal must be able to send; the
inspector shows the winning binding and what it shadows. Prefix keys and operator-pending share
the state machine, but counts, cancellation, failed motions and repeat are
defined per profile. Repeat records intent ("change the next word to this
text"), not raw keys; full intent repeat is deferred. Keyboard macros exist but
are not the basis of repeat or recipes.

## 5. History

Undo belongs to the text document and records transactions with their actor and
operation. Undo reverses your own last transaction if later edits by others do
not conflict with it, and refuses with an explanation if they do; selective
undo around other actors' edits is not promised. Domain actions (staging,
sending mail, running a command) have their own recovery or none; text undo
never pretends to reverse them. Selection and scroll restoration is separate
navigation history.

The edit journal records each transaction before it is acknowledged. Journals
are created lazily on the first edit and removed on a clean save, reload, or
revert, so unmodified files leave no journal behind. After a crash of the
process, acknowledged edits are recovered when the base file still matches; a
torn last record is discarded. Version 3 journals record the file's path,
timestamp, and (up to 4 MiB) a snapshot of the base text, so a changed base
offers recovery choices (recover into buffer, compare, or discard journal)
rather than blocking `find-file`, and net no-op journals (edits undone back to
the original base with no intervening save) are cleaned up automatically on
open.
A journal has one writer, locked through a separate
lock file so replacement does not release ownership. Reopening replaces its
base and recovered records together, never with an intermediate empty journal.
A failed append removes its partial bytes before another append; if repair
fails, further edits are refused. Surviving power loss still needs an fsync
policy, chosen separately (it costs latency). File aliases share a document
within one VM and use the canonical path for automatic journal names. A
legacy alias journal is moved under both locks; an existing destination is
refused, never silently overwritten.

Saving refuses a change of the file's contents since open or the last save,
unless overwrite is explicitly requested (`document-save-overwriting!`). A
save replaces the target resolved at open, preserving mode bits and leaving
symlinks to that target intact, through an exclusively created temporary file.
It does not yet preserve all metadata or hard-link identity, and checking for
external edits is not an atomic compare-and-swap against another writer.

## 6. Frontends and the presentation protocol

The runtime holds documents, views and presentations; a frontend draws
presentations and sends input back over one protocol (as Neovim's UI protocol
lets many GUIs share one editor). Every frontend attachment gets its own views,
so a GPU window and a terminal never fight over one scroll position.

The editor's world has the language, editor procedures, child processes
and TCP sockets. Processes and sockets wait in Lisp tasks, not on the
editor's thread; readiness wakes the runtime to resume them and send new
presentations. Sockets use the process-wide I/O runtime, as `techne run`
does, and still require the network capability. Restricted worlds, such
as the editor fuzzer's, have no network authority. The application loads
`main.scm`, `api.scm` and the built-in packages through one loader, also
used by the documentation check; which packages load is Lisp's
(`builtins.scm`).

**Attachments.** One runtime serves every frontend attached to it, as an
Emacs server serves the frames of its clients. Each attachment has a session
of its own: its panes and their tiling, the focus, the minibuffer, the echo
area, the key profile and the keys of a sequence being typed. The attachments
share everything else: documents, buffers, the kill ring, *Messages*, modes
and packages. Two attachments never share a view: a buffer another attachment
shows gets a view of its own. Code evaluated acts on the session whose input
it handles. A frontend attaches with a file to show, or else shows what the
attachment used last shows; it detaches when it closes or its session quits,
and the runtime ends with the last one. One VM runs them all, so a command
that takes long holds up every attachment, as it does in Emacs.

A running editor opens files for other programs, as `emacsclient` does:
`techne --open --wait FILE` shows the file in the attachment used last and
returns when it is done with (`C-x #`, killing its buffer, or `:wq`), so it
serves as `$EDITOR`. With no editor running, it starts one on the file.
`techne eval FORM` evaluates code in it, as `emacsclient --eval` does: in
the attachment used last, so that what it shows is shown where the user
looks, or `--detached` in a session no frontend shows; as an operation
run for the principal the program names, bounded by a deadline and
stopped by C-g in any attachment. This is how agents look at and act on
the editor in use; `*Server log*` shows what they evaluated, and the
option `server-eval` turns it off.

**Transport.** In the runtime's process an attachment is a channel, and the
protocol's data is passed as it is, not encoded. Out of it, messages use the
node protocol's framing (`crates/techne-node`: MessagePack, each message
framed by its length) over a byte stream: a unix socket in a private
directory on the same machine, `ssh host techne attach` over stdio from
another. Authentication and encryption are ssh's; Techne opens no network port
of its own. The same holds for the other remote, a local editor working on
another machine's files and processes through a node there, as TRAMP does
(PLAN.md, "Remote execution"): both are the node protocol over ssh. An
attachment from afar waits a network round trip for every key; one over the
node keeps typing local, and is what to use for editing remote files. Attaching
is for coming back to a session: its buffers, unsaved edits and processes.
Built so far: frontends in the runtime's process, and socket requests for
opening files, evaluating code and capturing the selected session; and
attaching from another process on the same machine (`techne window
--attach`, `techne term --attach`; `crates/techne-editor/src/attach.rs`).
A pane's text crosses as one splice from the text that view was last sent,
an image once, and a snapshot waiting behind a newer one not at all. The
process the runtime started in serves those attached until the last
detaches, once its own frontend closes. From another machine, a frontend
attaches through ssh (`--ssh DEST`): `ssh DEST techne attach --stdio`
relays the protocol to the socket there, and the version both speak is
checked first. `techne daemon` runs a runtime with no frontend, as
`emacs --daemon` does, started again here when it crashes with none
attached; `--start` starts one where a frontend attaches, if none runs.

**The protocol.** Everything in it is serializable data: no native pointers or
callbacks, even when frontend and runtime share a process.

- **Snapshots and deltas:** each presentation version has an id and names its
  base. A delta applies atomically to its base; a frontend missing the base asks
  for a full snapshot. A snapshot is bound to the model revision it was made
  from, including rows materialized lazily later.
  Snapshot collection may run Lisp that edits the text. Positional state
  and text are captured together after the calls; layers are retried a
  bounded number of times when their text or scroll changes. Stalled
  callback layers are reused only for the same revision and scroll;
  presentation-owned faces are always recomputed. Panes are individually
  consistent; callbacks for later panes can observe newer revisions of a
  shared document.
- **Pixel capture:** Scheme queues a bounded capture request, sent after
  its fresh snapshot with that snapshot's id as a lower bound. A window
  captures the same scene it draws, using an offscreen GPU attachment,
  and answers with the actual snapshot id, dimensions and PNG bytes.
  GPU completion and encoding run on a single bounded worker, outside the
  window's event loop; a runtime epoch prevents old completions answering
  request ids reused after a restart. A terminal refuses pixel capture.
  Scheme saves files and owns recording cadence, metadata and limits.
  Native code reads GPU pixels, performs bulk PNG encoding (a Scheme
  prototype's CRC/Adler passes alone took 27.6 seconds per 1600x1000 RGBA
  frame), and serializes cancellation with atomic filesystem publication.
  External requests carry a native expiry lease: caller timeout or EOF
  forbids late publication even before the runtime consumes cancellation;
  Scheme and frontend queue slots are then retired. A publication that
  already won is acknowledged as success, never as a false timeout. Captures
  observe the editor, not the compositor or other windows; independent
  desktop capture remains useful for end-to-end comparison.
- **Lazy rows:** the frontend requests rows around an anchor, lays them out,
  and requests more until the viewport is full. Providers support seeking,
  ranges and cancellation, and never run Lisp on the frame path.
- **Geometry is versioned, not queried.** The frontend reports a layout identity
  (snapshot id, viewport, scale and font configuration, layout epoch). Input
  events carry the identity they were made against. Visual operations (vertical
  motion, a click, page down, "what is visible") are resolved by the frontend
  into semantic positions; the runtime applies them, re-resolves them, or
  rejects them if their snapshot is stale. Vertical motion keeps a
  frontend-specific preferred horizontal position.
- **Scroll position** is an anchor (row key plus offset inside the row), never
  a pixel position.
- **Lifetime and flow:** the frontend acknowledges which snapshot is active;
  the runtime keeps referenced snapshots for a bounded time. Queues are bounded;
  pending deltas coalesce without losing what later deltas depend on. After a
  reconnect, the frontend starts from a full snapshot.
- **Display settings:** each pane carries the display options resolved for
  its buffer (line numbers: absolute, relative or none; the marker drawn on
  lines past the end of the text, Vim's `~`). The frontend draws them in a
  gutter; line numbers are never put into the text, so copying, search and
  source maps never see them.
- **Input:** keys, committed text, IME composition and bracketed paste are
  distinct events.
- **Clipboard:** the system clipboard is the frontend's: text killed goes
  out to it, and what another program put there comes in, as the newest
  kill, when the frontend gets the focus (a terminal writes it with OSC 52
  and reads it with `wl-paste` when it can).
- **Capabilities:** each frontend declares what it has (proportional fonts,
  images, true color, key protocol, block types). Presentations degrade instead
  of the design shrinking: blocks fall back to text, column stops become cell
  columns, images use the kitty or sixel protocols where a terminal has them.
  Keys a terminal cannot send (some chords; the kitty keyboard protocol helps)
  are handled by the key normalizer, not the keymaps.

What an agent is shown of "the visible region" is a versioned observation (the
source and target ranges visible, and how much of each), not a live property or
a grant of access. Logical excerpts are preferred unless visibility matters.

**Frontends and their order:**

1. **GPU** (section 7), first; in the runtime's process for the hosted editor.
2. **Terminal**, small and early in the probe: it tests cell geometry, key
   limits and the protocol before the protocol freezes. Its tests run headless.
3. **Browser**: a DOM frontend to a native runtime. `techne web` serves static
   assets on loopback, authenticates an exact-origin WebSocket with an ephemeral
   token, then attaches through the existing private editor socket. The gateway
   is Scheme (`lisp/web/gateway.scm`): HTTP, the WebSocket, authentication,
   which inputs a browser may send, and the bounded JSON it is shown. Rust only
   attaches it to the editor, whose socket speaks the editor's own protocol. It
   accepts only frontend input, not editor-server requests. The browser draws
   the desktop's panes, faces, gutters, cursors, mode lines, minibuffer and
   completion in HTML so the text remains accessible. Browser input resolves
   clicks and page/scroll requests to source positions. It sends bounded full
   text snapshots over loopback. Compiling Techne to WebAssembly or serving
   untrusted remote users is not a goal of this frontend.

**What survives what.** A frontend in the runtime's process dies with it: after
a runtime crash the hosted window is recreated with views, scroll anchors and
unsaved text recovered from the journal. A frontend in its own process (a
terminal frontend, a browser, possibly later the GPU one) can keep its window
and show a disconnected state until the runtime returns.

## 7. The GPU frontend

Following neomacs, which proves the stack (GPL-3.0; any code borrowed
from it must retain its upstream license):

- `wgpu`; text shaped with `cosmic-text` and rasterized with `swash` into a
  glyph atlas through `glyphon`, drawn as instanced quads; on a render
  thread separate from Lisp.
- Frames are scheduled by damage and animation, not a busy loop. No Lisp, I/O
  or whole-document walk on the frame path.
- Proportional fonts from the start; monospace is the default style, not an
  assumption. Hit-testing and paging use shaped geometry: the shaping
  drawn, in each style's family and size, a visual line as tall as its
  tallest text. Vertical motion
  does not yet: it moves by logical lines and grapheme columns, in Lisp, the
  same in both frontends; motion by wrapped and proportional display lines
  is to be resolved by the frontend, as section 6 says, kept apart from the
  semantic motion commands use.
- Variable row heights keep a height index and scroll anchors, so an image
  loading above the viewport does not move the reader.
- Huge files: layout only around the viewport. Long lines: horizontally bounded
  work and an explicit policy for pathological lines.

neomacs' layout engine is ~220k lines because it reproduces Emacs display
properties and overlays exactly; avoiding those semantics (section 3) is what
keeps ours small.

## 8. The terminal frontend

Cells instead of glyph geometry: grapheme widths from Unicode tables, wide
characters taking two cells, column stops rounded to cells. Embedded blocks show
their text fallback unless the terminal supports kitty or sixel images. It reads
keys through the kitty keyboard protocol when available and otherwise accepts
that some chords do not exist (the key normalizer reports them unbindable).

## 9. Windows, and later the desktop

The window tree is Lisp, like Emacs' `window.el`: splits, "where does this
buffer go", the frame and strip arrangement. Lisp computes rectangles in
abstract units; the frontend realizes them:

- **hosted, terminal or browser:** one window, screen or page; the frontend
  draws all the editor's windows inside it;
- **desktop:** the editor keeps one canvas. `lisp/editor/desktop.scm` assigns
  an external toplevel to a view in the same split tree. The frontend returns
  its drawn text rectangle to the compositor, which places that client's
  surface above the canvas. Mode lines and the minibuffer stay in the editor.

The default window manager is a Lisp package with the Emacs/EWM feel; others
can write their own against the same primitives. In the first slice the tree
is in `lisp/editor/session.scm`, its commands in `windows.scm` (splits below
and right, C-x 0/1/2/3 as in Emacs) and each pane in the presentation protocol carries its place.

## 10. Minibuffer and completion

The reference look is Arthur's current Doom setup (Vertico, Orderless, Consult,
Embark, Marginalia, nerd-icons, Corfu, Transient, which-key, popup rules). It
is a design reference, not a compatibility commitment. The pieces map as:

- **Minibuffer:** a view with an input document and a candidate row list.
- **Candidates** carry targets, so Embark-style actions apply to them directly.
- **Annotations (Marginalia):** columns derived from the candidate's type.
- **Preview (Consult):** showing the target in the focused pane while moving;
  cancelling puts the pane back.
- **Matching (Orderless):** parts of the input, in any order. Many candidates
  (the lines of a large file) are a table matched natively and made
  candidates only when shown, within the keystroke budget.
- **Asynchronous sources (consult-ripgrep):** candidates that come later,
  from a task (`async-source`), typically a service's answer: each input
  cancels the request for the one before. `search-project` searches a
  project's files this way, in a service of its own.
- **Export (Embark):** candidates that are locations become an editable lens.
- **Argument controls (Transient):** generated from command schemas
  ([doc/operations.md](doc/operations.md), "Rehearsing").
- **In-buffer completion (Corfu):** a popup over the same candidate protocol.
  What completes at a position is a service of the buffer's mode; for Lisp
  it is the language's (the names a module sees, with their kinds), the same
  the REPL and nREPL complete with.

The first slice has the minibuffer, candidates with targets and actions,
annotations, preview, matching and export (`lisp/editor/minibuffer.scm`,
`targets.scm`, `lens.scm`); its layout follows Vertico's. In-buffer
completion (`completion.scm`) follows Arthur's Corfu: it opens by itself
after two characters and a pause, the selected candidate goes in the text,
M-SPC puts in a separator after which another part matches (Orderless's
parts, in any order), and it completes in Scheme buffers and itl. Screenshots of the
Doom setup, taken in an off-screen session, remain the reference for the
rest.

## 11. Extensions and user control

The goal is a solid base and an ecosystem that flourishes as Emacs' did: not by
copying Emacs' design, but by giving users as much control as Emacs does.

**Nothing privileged.** Everything written in Lisp can be read, redefined and
replaced while running: commands, keymaps, views, themes, the minibuffer, the
modal profile, the window manager. The built-in features are packages written
against the same public interfaces extensions use; if a built-in needs an
interface, so may anyone. Rust mechanisms expose their policy points to Lisp.
Only safety invariants are closed: capability checks, the journal, revision
checks on writes, and the compositor's locking, focus and capture rules.

**Explicit, owned extension points:**

- commands and target actions (a new target type gets completion, actions at
  point and agent context at once);
- keymaps in declared scopes, and whole input profiles;
- row providers (views), layers, completion sources;
- hooks: named events with documented arguments;
- advice: around, before and after commands and functions, owned by the
  package that added it, removed with it, and listed by the inspector ("who
  changed this function");
- frontend block types, in Rust, for content rows cannot express.

Every registration belongs to its package's scope and generation (PLAN.md,
language steps 5 and 6), so reloading replaces it and unloading removes it.
Registrations of one name stack rather than destroy each other: a package's
command, key binding, hook, action or option setting (global or a mode's)
over yours shadows yours, and unloading the package uncovers it again. A key
binding under another's key (`C-f x` under `C-f`) makes that key a prefix
while it lasts. A scope keeps one entry per name,
so evaluating a definition again replaces it; a package's next generation takes
the place of the previous one's entries, so a reload never comes out above an
override made since. `explain-option` lists what a setting shadows.

Ownership carries through dispatch: a command, hook, action, mode procedure or
minibuffer callback runs in the scope that registered it, so the tasks and
processes it starts belong to its package and stop with it, whoever invoked it
(a key, M-x, an agent). Work meant to outlive a reload moves itself to a
longer-lived scope (`scope-transfer!`). Loading a package publishes its
registrations atomically, and a load that fails shuts what the new
generation owned; what its top-level code did beyond that (changing another
module's state, writing a file) is not undone. A buffer a package made
outlives it: user documents are never the package's, and a generated view
stays, inert, showing what it last showed, until the package's command shows
it again in the same buffer. A package may adopt its views itself when it
reloads, as `vc` does.

**Simple things stay simple.** A thin authoring layer hides the parts a small
extension does not care about: `define-command`, `define-mode` and
`define-minor-mode` (section 1), `define-option`, `define-target`,
`define-view`, `define-completion-source`, `define-layer`. Four
canonical examples are acceptance tests (PLAN.md, Stage 1 slices 4 and 5), each
about as short as its Emacs Lisp equivalent:

1. a command acting on the region;
2. a minor mode with a keymap and a highlighting layer;
3. a structured view ("TODOs in this project") with targets and actions;
4. a minibuffer completion source with preview.

All four exist, in `lisp/editor/examples`, written against the library
`(techne editor)` and loaded as packages (`load-package`), so reloading
replaces them and unloading removes their commands, key bindings, modes,
layers and actions. The second:

```scheme
(import (techne editor))

(define-command (next-todo s n)
  "Move to the next TODO."
  (goto-next! s "TODO"))

(define (todos doc from to)
  (map (lambda (m) (list (car m) (cadr m) 'warning)) (search-all doc "TODO" from to)))

(define-minor-mode todo-mode
  "Highlight TODOs; C-c t moves to the next one."
  #:keys '(("C-c t" next-todo))
  #:layer todos)
```

Turned on in every programming buffer, as a Doom hook would: `(set-option!
'todo-mode #t #:mode 'prog-mode)`.

The third, a structured view: its rows are generated text, read-only, each
with a target.

```scheme
(define (todos path)
  (let loop ((lines (guard (e (#t '())) (file->lines path))) (n 1) (acc '()))
    (cond ((null? lines) (reverse acc))
          ((string-contains (car lines) "TODO")
           (loop (cdr lines) (+ n 1)
                 (cons (row (string-append (file-name path) ":" (number->string n)) (string-trim (car lines))
                            #:target (target 'location (file-location path n)))
                       acc)))
          (else (loop (cdr lines) (+ n 1) acc)))))

(define-view (directory-todos s)
  "TODO comments in the files of this buffer's directory."
  (let ((dir (default-directory s)))
    (append-map (lambda (name) (if (string-suffix? "/" name) '() (todos (string-append dir name))))
                (directory-list dir))))
```

Jumping to a TODO, searching, copying and acting on it from the minibuffer come
from the location target, with no further code.

**Discoverable.** Docstrings and `help` for everything, built-ins written in
Rust included, keys in them shown as the user's profile binds them; the
inspector shows where a thing is defined, which package owns it, what it
shadows and why a key is bound; source navigation and evaluation in the module
work on built-ins as on one's own code. Documentation follows one convention,
which checkdoc, the language server and the tests check.

**Packages.** A package is a set of modules with an owner scope, a generation,
declared dependencies and declared capabilities. Packages come from source
(git), pinned in a lockfile, as Doom and elpaca pin today; reproducible builds
through Nix are possible, not required. Interfaces are marked stable or
experimental so extension authors know what they may rely on. Untrusted packages
run in a restricted world with only the capabilities they declare and the user
grants. Rust extensions are crates linked into the runtime for now; loading them
dynamically comes later, under the same capabilities.

**Testable.** The headless frontend and test helpers let a package test its
commands and views without a window.

## 12. The first slice

Techne's own Lisp, on a general text editor: open and save files, recover unsaved
edits after a crash, undo, two views of one document, incremental search,
completion in the minibuffer, evaluation in the file's module, inspecting
results, jumping to definitions, and one editable search lens. The GPU frontend
and a small terminal frontend; both key profiles at the minimal set of section
4. The loop: edit a command, evaluate it, invoke it, inspect it, revise it,
without a restart. Org files must open and survive edits byte for byte; agenda
and rich Org come later.

Deferred past the first slice: rectangles, full intent repeat, a Transient
equivalent, general embedded blocks, selective undo around other
actors' edits, the browser frontend.

## 13. Hardest to change later, and still open

Settled in the first slice, because they are hardest to change later:

1. Authority and identity: documents own content, views do not; resource
   references are not live handles; every write has a conflict contract.
2. Positions and selections: source ranges, anchors, presentation positions
   with affinity, selection sets; geometry owned by frontends and versioned.
3. Command and history semantics: commands act on targets; text undo, domain
   recovery and irreversible effects are different contracts.

Open, to be decided by the first slice: whether logical rows suffice (or a
second primitive is needed); the fsync policy of the journal; whether the GPU
frontend moves to its own process.

Decided since (PLAN.md, Stage 1, step 8): a command is an execution, and C-g
stops that execution, not the VM. Commands of a world still run one at a
time, as in Emacs, so the state attachments share (the buffer list, the kill
ring) needs no rule for interleaving; a slow command holds up every frontend
of its world until it ends or is stopped. Files are read on the runtime's
thread meanwhile; only regular files are, so that a FIFO cannot block it.

Not built yet: edits from outside the runtime, an agent's over MCP
(PLAN.md, Stage 2) or another process's. A prototype, since dropped (its
native boundary is now the checked values of `techne_vm::api`), put a
document behind an owner taking commands, and found these rules:

- A session is provisioned with a grant to read or edit; the session's
  principal is the actor of its edits, not anything the edit says.
  Revoking edit rights keeps read rights, so the session can reconcile.
- Admission copies a bounded payload into storage charged to the owner;
  queues, replies and snapshots are bounded and charged too. Closing a
  session or releasing a grant never waits behind a full queue.
- Submitting means admitted, not sent. A snapshot taken for
  reconciliation waits until every edit the session had admitted has an
  outcome, even one whose reply was dropped. Cancelling stops waiting; it
  does not undo.
- An edit is applied only once the document has its new revision. A
  journal failure is indeterminate: the document becomes unavailable
  until it is reopened and replayed, never retried by guess.

Built of the flow control of section 6: a frontend's inputs wait for the
runtime in a backlog bounded in inputs and bytes; past it they are
discarded, and the runtime says how many, but C-g and closing always get
through. The runtime takes queued inputs for a batch of at most 50 ms, then
answers with snapshots, so a flood of inputs does not keep the frontends
from being drawn; tasks waking queue one wake however many there are. What
it calls in Lisp between inputs has a deadline, as a part of a snapshot
does. Logs (*Messages*, the output buffers of shell commands) keep only
their last revisions (`log-history`), so text *Messages* drops is not kept
for undo, and a command the editor waits for keeps a bounded part of its
output (`shell-output-max`). Not built yet: inputs do not coalesce, the
snapshots sent to a frontend wait unbounded until it takes them (it takes
all it has before it draws, and runs no Lisp), and an output buffer keeps
all its text, as Emacs's do, so a sustained producer of process output
still costs memory without a bound until that output is budgeted.
