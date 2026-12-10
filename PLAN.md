# Techne: engineering direction and staged plan

This plan implements [REQUIREMENTS.md](REQUIREMENTS.md). It chooses a direction
without treating untested properties as established facts. There are no
delivery estimates yet: the probes should establish feasibility and expose the
expensive parts before estimating the full application scope.

The governing principle: make behavior replaceable without making user state
disposable.

The interaction goal is: anything native that can be seen should be inspectable;
anything actionable should be composable; automation should remain understandable.
The object microscope, editable lenses and semantic recipes are the principal
additions. History, recovery and attention make them safe to use daily.

## 1. Architectural direction

### A small substrate and a substantial live application world

```text
Human interaction         Existing agents / native agents
        \                         /
      Targets · Selection · Commands · Recipes · Lenses
                         |
               Live application world
       Editor · Org · VCS · Mail · Desktop policy
                         |
       Resources · Documents · Tasks · Work contexts
                         |
                  Rust mechanisms
          /              |                \
 Techne compositor   Local services   Remote node services
```

This is a conceptual separation, not a prescription for one process per box.

- **Compositor process (Techne-owned, Stage 4):** owns Wayland clients, DRM
  and input, rendering, the last applied layout, compiled global keymaps, and
  capture enforcement. Retains a minimal recovery/control path independently of
  application Lisp. Layout policy arrives as transactions.
- **Frontends:** draw presentation snapshots and send input back (EDITOR.md,
  section 6): GPU in a window or as the desktop, terminal, and a remote browser
  frontend. The runtime does not depend on which one is attached.
- **Application runtime:** a restartable process hosting the user's trusted
  world, hosted by Rust. Uses asynchronous services and background workers. No
  blocking remote calls in redisplay, completion, or input handling. An edit
  journal written beside it makes unsaved content survive its termination.
- **Sandboxed worlds:** separate processes for untrusted code such as
  agent-written programs, reached through the node protocol.
- **Node service:** manages resources and processes locally or remotely through
  the same application-facing contracts. A local fast path need not serialize
  every call. Only remote deployments require the transport boundary.
- **Optional node-side Lisp host:** supports inspectable remote services and
  explicit computation near data. Its lifetime can outlive a frontend connection.
- **External tools/agents:** keep their own processes, with adapters mapping
  available capabilities into Techne objects.

Initially target Linux/NixOS for the desktop. Broader remote-platform support is
an extension of the node service, not a reason to delay a useful Linux path.

### The compositor (Stage 4)

A new internal model rather than EWM's, whose core is shaped around Emacs
frames; EWM pieces are reused where they prove sound. Mechanism in Rust, policy
in Lisp:

- **Mechanisms only.** Surfaces, rectangles, focus, input routing, atomic
  layout transactions, animations, capture enforcement and a minimal emergency
  control path independent of Lisp. The compositor keeps the last applied
  layout, so other applications' windows outlive the application runtime; the
  runtime's own views are client surfaces that die with it, so the compositor
  shows placeholders until the restarted runtime recreates them.
- **Invariants stay in the compositor.** Locking, focus authorization, capture
  enforcement and emergency input are enforced there whatever Lisp policy
  requests; the mechanism/policy split is not a security boundary.
- **Window management is a Lisp package** (EDITOR.md, section 8): a window tree
  and placement rules compute rectangles. The default gives the Emacs/EWM feel;
  anyone can write another against the same primitives.
- **The policy channel is a Wayland protocol extension** on the runtime's own
  connection, which it needs anyway to draw native views. One connection does
  not make a layout change atomic by itself: a layout transaction names the
  surfaces taking part, waits for their commits, and applies on all of them in
  one frame, with a timeout; it never waits indefinitely on an arbitrary
  client. (river has moved its window manager into a separate client through a
  protocol; here the compositor also keeps the layout.)
- **Two layers of keymaps.** Global keymaps are compiled in the compositor into
  a prefix state machine: bound keys become commands for the runtime, unbound
  ones go to the focused surface, and a small built-in set works while the
  runtime is down. Editing keymaps stay in the runtime.
- **Inspectable decisions.** Windows, outputs, views and capture sessions are
  typed targets; routing and layout decisions record the keymap and layout
  generation that produced them.
- **Agents under capability.** Metadata, pixel capture, input injection and
  disclosure to a model are separate, target-scoped, revocable grants checked
  at execution. Injected input is bound to its target, never to whatever has
  focus. Lock surfaces and recovery controls are outside agent authority.
- **Lens outputs.** Screen sharing can export an offscreen output containing
  only an authorized lens, not a crop of the desktop.
- **Replayable tests.** Input decisions, transactions and acknowledgements are
  recorded for headless replay.

The tree once held an attributed import of EWM's compositor under
`crates/techne-compositor` (GPL-3.0-or-later, notices intact), parked
for this stage; it is removed until then, since parked code still
costs CI and upkeep, and git keeps it: resurrect it from the history
before its removal. Its core (state, the Emacs-frame layout, focus
handoffs, keyboard capture) will be replaced; its periphery (DRM and
output handling, screencasting and portals, protocol implementations,
input device configuration, the input-method relay, render helpers,
the headless test fixture) is what moves into the new core with its
tests.

### Worlds, packages and the language

A world is one techne-vm instance: its own heap, module graph and granted
capabilities. Natives such as file, environment and process access are granted
per world; `exit` asks the host instead of ending the process. Worlds exchange
data and remote handles, and are called as services in the same way in the
editor's process or on a node; a node hosts worlds, and a call to one there can
fail in ways a local call cannot (doc/remote.md). Hostile code gets a world in a separate process,
until worlds are a boundary between tenants (REQUIREMENTS.md).

A world does not depend on where it runs: in the editor's process, in a
separate process with OS limits, or on a remote node, it is spawned with
capabilities, given data and answered with handles the same way. The node
service brings remote files and processes to local code, as TRAMP does; a
world on a node brings code to them, with its limits and grants. The same
language and tools reach a laptop, one's own servers or a cloud host; the
boundary claimed is the one there: in-process worlds isolate faults and
resources between code one trusts, untrusted or multi-tenant code needs a
process or virtual machine boundary around its world, until the runtime
confines a world as REQUIREMENTS.md asks ("Worlds as a boundary between
tenants"): then tenants alike in trust share a process. CPU budgets per world
and cheap world startup come with the worlds that need them.

A package is a set of modules with an owning scope (after Racket's custodians)
and a generation. Loading stages the new generation with its registrations
unpublished, then publishes atomically; failure leaves the previous generation
in place. Success shuts the previous generation's scope: its tasks are
cancelled and its processes killed. Work that must outlive a reload moves to a
longer-lived scope first, and keeps its generation, as existing closures do;
upgrade points are explicit indirections (registries). Grace periods for a
retiring generation's tasks can come later, if a workload needs them.
Unloading shuts a generation now; its code is reclaimed when unreachable.

Unsaved content survives the runtime through an append-only edit journal kept
by the Rust document primitives, not through a separate document process.
Introduce a separate document authority only if the journal proves insufficient.

### Separate resource, document, and view

A resource identifies something being worked with. A document owns editable
content and versions. A view presents content or an external application.
Do not force a Wayland surface into a mutable-text abstraction.

A project associates resources, views, processes, agents, and execution context.
Multiple views can share a document; switching presentation must not duplicate
ownership of user data. Keep the initial object kinds concrete rather than
building a universal graph database before useful applications exist.

A work context is a saved collection of references, navigation and attention
preferences, possibly spanning projects. It does not own copies of their resources
or replace execution context. Task lifetime is explicit: closing a context cannot
implicitly kill a persistent task or grant it new authority.

Distinguish persistent references (resource/entity identity and best-effort source
anchors) from live handles (owner and generation). A restored reference is resolved
and reauthorized, not treated as a still-valid pointer. Resolution reports missing,
inaccessible, stale or ambiguous targets rather than silently picking another one.

### Lenses are views, not alternative stores

Implement the first lens as source-backed text excerpts over versioned documents.
Each segment maps to a document and tracked range. Edits resolve through document
operations and their conflict checks; duplicate or overlapping excerpts must not
apply the same edit twice. Multi-document edits have an explicit changeset/result,
without claiming atomic remote filesystem writes.

Queries may update asynchronously. Freeze and validate the intended target set
when applying an operation so a refreshing view cannot silently change its scope.
Structured lenses such as agendas provide typed actions rather than arbitrary
writeback through every calculated column. Indexes remain derived and rebuildable.

An agent receives a versioned snapshot or explicitly supported live resource
access, never the assumption that its context automatically updates when a lens
does. A lens is a context-selection tool, not a security boundary.

### Commands and targets precede applications

Build contextual action discovery, argument acquisition, selection, search,
preview, and action results once. Native applications supply target types and
operations. Availability can depend on capabilities and current state.

Use the same command implementation for interactive and programmatic use, with
separate admission/permission checks for external callers. Some operations need
confirmation or cannot sensibly apply to multiple targets; metadata must say so.

Give commands stable names, argument/result schemas, source/package ownership,
and declared effects. Build transient-like argument controls from these contracts,
with custom controls where useful. Preview is optional and explicit; a preview
must not accidentally perform the irreversible operation it claims to describe.

Recipes compose these named commands with explicit data flow and parameters.
Start with sequential composition, not a general workflow language. Record only
supported operations and redacted arguments; resolve dynamic targets deliberately.
On replay, validate command compatibility, resolve targets, check revisions and
reauthorize effects. Changed commands or uncertain partial completion require an
explicit decision. Recipes invoke the existing task executor and return the same
results/conditions as manual commands.

### The object microscope is the common inspection UI

Register inspector views and actions through the normal package-owned registry.
Expose identity, owner/generation, capabilities, source definitions and associated
tasks. Retain bounded decision provenance at important dispatch points: keymap
resolution, action availability, layout rules and query matches. Prefer current
explanations or explicit recorded facts to speculative reconstruction.

Source navigation and live redefinition reuse the editor/REPL. Cheap inspection
uses metadata; remote or expensive views load asynchronously and are cancellable.
Inspection does not implicitly grant access to sensitive content or turn a
read-only inspection into arbitrary evaluation. External targets show only the
metadata and actions their adapters support.

### Async services with explicit authority

Application APIs return results, tasks, or streams without concealing blocking
network access in ordinary object field reads. Streams have bounded queues and
backpressure. Cancellation distinguishes abandoning a wait from stopping a task.

All document writes carry a base revision or an equivalent conflict check.
Agent changes can be staged and reviewed, but shell commands and external effects
are not falsely presented as reversible transactions.

A permissions dialog is not a sandbox. A package with unrestricted native FFI or
a spawned shell can escape a host-API allowlist. Worlds hold only granted
capabilities, but claim isolation only where runtime or OS boundaries actually
enforce it: against hostile code that means a separate process for now.

### History, recovery and attention share operation identity

Use a small operation record linking command, actor, target revisions, task, work
context and outcome. Correlation IDs connect these records to document history
and bounded diagnostic traces. This is not a global event-sourced system; document
storage and task ownership remain authoritative.

Keep undo separate from retained document revisions and version control. Snapshot
policy applies before capture, including to recipes, agent context and logs.
Provide retention limits, sensitive-resource exclusions, deletion and redaction.
History for remote documents must respect whether local content retention is
allowed; remote authority is not permission to cache everything locally.

Restoration is a new revision-aware operation, with conflicts surfaced. Track
supported declarative configuration overrides against a pinned baseline and allow
saving them; do not promise to serialize arbitrary live mutations or credentials.

Conditions identify the failing operation and offer explicitly implemented
recovery actions. Pending recoveries are resumable task state, not necessarily
captured Lisp continuations. Revalidate authority and target state on recovery;
an uncertain external effect cannot be replayed simply because the UI says retry.

Progress and attention are orthogonal task properties. Route informational updates,
requests for decisions and allowed urgent interruptions through context-aware,
programmable policy. Start with a task/decision list in the hosted workbench;
desktop notifications are a later presentation of that same model. Coalesce noisy
updates without losing pending decisions. The recovery/control path for a stalled
runtime remains available outside ordinary Lisp attention routing.

### Semantic transfer and resumable contexts

Use the same reference resolver for links, clipboard targets, recipe arguments
and saved work contexts. Transfer plain text plus typed representations where
supported. Optional snapshots are explicit and subject to disclosure policy.
Treat incoming clipboard payloads as untrusted data: resolving a reference neither
executes embedded code nor grants its sender's authority.

Save reference sets, navigation and presentation preferences rather than heaps or
process handles. Resuming a context resolves resources, reports missing ones and
reattaches to persistent tasks through their supervisor. It must not rerun recipes,
relaunch side-effecting commands or resend messages merely to reconstruct a view.

### Remote execution without distributed-memory semantics

[doc/remote.md](doc/remote.md) designs it: locations in TRAMP's syntax, routes
of hops whose methods are defined in Lisp, endpoints reporting what they are,
execution contexts, and a negotiated protocol over SSH. Its file and process
engine is shared with TRAMP-RPC; Emacs compatibility behavior stays there.

A process has stable logical identity, node/backend metadata, streams, lifecycle,
and supported control operations. Transport parsing queues events; it does not
run arbitrary application callbacks inline. Output, EOF, and exit ordering are
specified and tested independently of UI code.

Persistent tasks belong to a supervisor, not a transport. Reconnection explicitly
reattaches to known task identities. Keep connection generations distinct so stale
replies cannot mutate replacement objects. Use sequenced output with bounded
replay and explicit gaps. A lost reply may leave an operation's outcome unknown;
there is no blanket exactly-once guarantee.

Remote Lisp starts with explicit service/module entry points, serializable
values, remote handles, inspection, and evaluation on a chosen node. Record the
code generation used by long-running tasks. Redefinition affects subsequent
calls under documented semantics; it does not silently rewrite active stacks.
Arbitrary heap persistence and automatic state migration are deferred.

### Security and threat model

A single Techne world is one trust domain. Isolation between mutually untrusted
code belongs at the **world** boundary (separate heaps, separate host
capabilities, separate processes/containers), never inside one shared Scheme
world. Scopes exist for lifecycle and ownership (clean unloading, cancellation,
and shadowing), not as an intra-VM security sandbox.

Within a world, security enforces two concrete boundaries:

1. **Untrusted repository and external inputs** (`.techne.scm`, `.envrc`,
   `.editorconfig`, remote files, clipboard payloads, and external agent RPCs):
   treat data as data, gate code execution and dangerous settings behind
   explicit user trust with TOCTOU-checked hashes, run credential helpers in a
   user-trusted working directory with a clean baseline environment, and keep
   `#:user-only` options off limits to project files, buffer/mode overrides,
   and non-`"user"` principals.
2. **Accidental secret leakage**: opaque secret boxes do not print plaintext,
   private buffers fail closed (no disk journals, no recovery files, no
   unencrypted swap, no accidental agent/LSP disclosure), and helper processes
   keep credentials off argv and out of logs.

Do not add intra-VM root-authority tokens, scope-identity privilege gates,
root-only parameters, or defensive value cloning to defend one loaded Scheme
module in a world against another.

## 2. Implementation candidates, not product requirements

| Need | Initial candidate / reuse strategy |
| --- | --- |
| Systems substrate | Rust |
| Live application language | techne-vm, Techne's own runtime ([runtime/TECHNE-VM.md](runtime/TECHNE-VM.md), [runtime/R7RS.md](runtime/R7RS.md)) |
| Compositor | Techne's own on Smithay: a new core reusing EWM's backends and protocols; niri as engineering reference |
| Rendering/text | `wgpu`, `cosmic-text` and `swash`, after neomacs (EDITOR.md, section 7); a terminal frontend |
| Text storage/parsing | Existing rope/incremental parsing libraries where suitable; preserve source text |
| Databases | Turso (SQLite's format, in Rust, asynchronous I/O), probed first; rusqlite as fallback (Stage 1, workstream C) |
| Language intelligence | LSP plus structural parsing |
| Remote connection | SSH and TRAMP-style routes; MessagePack protocol and file/process engine shared with TRAMP-RPC (doc/remote.md) |
| Terminal | Emulator in Scheme, as `../el-be-back` is in Elisp; PTYs in Rust |
| Git/Jujutsu | Their supported commands/interfaces first; no new VCS engine |
| Email | Existing indexing, synchronization, and sending backend(s) |
| Agents | One existing-agent adapter first; native orchestration later |
| Browser | Existing browser; extension/native-messaging bridge where justified |
| Reproducibility | Nix development environment and pinned dependencies |

Do focused library research before implementation. Do not select rendering,
terminal, Lisp, or Org libraries solely because they are written in Rust.

## 3. Staged delivery

### Stage 0 — Runtime and process contracts (done)

techne-vm replaced everything below Steel's parser; design, results and the
gate status are in [runtime/TECHNE-VM.md](runtime/TECHNE-VM.md). The Steel
modernization that preceded it is in `runtime/history/`. Two of the four
platform probes are done: the native process contract (`crates/techne-process`)
and persistence through node sessions (`crates/techne-node`). The other two
move on: the compositor boundary to Stage 4, the interaction contracts to
Stage 2.

No further JIT speed work until a Techne workload measures a need. The known
gaps to Chez (bintrees 1.7×, hof 1.3×) do not block anything.

### Stage 1 — Language foundations and the editor probe

Two workstreams run side by side, so the language is shaped by a real consumer
rather than by Common Lisp completeness, and a third builds the libraries both
the editor and the service use. A language step is done only when its
acceptance test passes. Steps not needed by the probe or by Stage 2 wait.
Workstream A owns `crates/techne-vm` (with `techne-node` for A1); workstream B
owns the editor's crates; workstream C owns `lisp/techne`, the crates it
adds, and the natives it puts in `techne-vm`.

**Workstream A — language.** Each step is one change. Every step adds its
tests to the Scheme suites (`crates/techne-vm/tests/suites`), which run in all
execution modes in CI.

0. **Conformance baseline** (done: [runtime/R7RS.md](runtime/R7RS.md)).
   Chibi-scheme's R7RS suite and the r7rs-benchmarks programs run in CI;
   `expected-failures.txt` records what fails. Fix the bugs they found
   (symbol and string printing, `(_ . args)` patterns, `(... ...)` escapes,
   `list?` and `equal?` on circular or shared structure, continuations as
   procedures, I/O errors reported as end of file) and decide each deviation
   from R7RS once, in writing: `/` on integers (decided: exact, with
   ratios), strings (decided: UTF-8, changed in place at any size through
   an indirection once they change size; `string-ref` stays, with
   documented cost), complex numbers (decided: built in, off the fast
   paths), escape-only continuations. Support
   R7RS `define-library` and `import` over the module system, so portable
   libraries (SRFI reference implementations) load unchanged instead of
   being rewritten.
   *Acceptance:* every entry left in `expected-failures.txt` is a documented
   deviation; `read` gives back every datum `write` prints.
1. **Evaluate in a chosen module** (done). REPL, nREPL, `node-eval` and Lisp
   `eval` take a module; completion, `help` and definition lookup follow it.
   *Acceptance:* two modules define the same name; two sessions inspect and
   redefine their own binding without touching the other.
2. **Worlds with granted capabilities** (done). A VM is built from a pure core
   plus granted native sets (files, environment, processes, network, evaluation
   and loading, host control). `exit` requests termination from the host; module
   loading goes through a granted loader.
   *Acceptance:* a restricted world cannot reach files, environment, processes
   or host termination through direct calls, imports or values handed to it.
3. **Bounded channels and select** (done). Capacity in messages and bytes; close,
   cancellation and rendezvous semantics; `select` commits exactly one winner
   and deregisters the losers. A few scheduler classes with fairness, not
   arbitrary priorities.
   *Acceptance:* a flooded channel with stalled consumers stays bounded;
   cancelling removes waiters; select between data and timeout never loses or
   duplicates a delivery.
4. **Identity and weak tables** (done). Identity hashes stable across
   nursery moves, `eq`/`eqv`/`equal` hash tables with any key, ephemeron
   weak-key tables.
   *Acceptance:* lookups survive minor and full collections; a weak table
   whose value refers to its key does not keep an unreachable cycle alive.
5. **Owned scopes** (done; no finalizer fallback yet). Custodian-like
   scopes own commands, keymaps, hooks, subscriptions, tasks, processes,
   timers and channels; shutting a scope removes them. Documents and
   persistent tasks can move to a longer-lived owner. Finalizers are a leak
   fallback, not the cleanup protocol.
   *Acceptance:* loading and unloading a sample mode a hundred times leaves no
   registrations, tasks or processes behind; late callbacks from an unloaded
   mode cannot affect its replacement.
6. **Packages and generations** (done). Staged load, atomic publish,
   previous generation kept on failure and shut after success. Documented
   redefinition of records (new type identity unless migrated), macros
   (dependents re-expanded) and primitives (sealed; shadowing instead of
   redefining what is inlined). JIT code is tagged with its generation.
   *Acceptance:* a failing reload changes nothing visible; a successful one
   switches commands, while a task moved to a longer-lived scope finishes on
   its own generation and the others are cancelled.
7. **Reclaim code** (done; see the Heap section of
   [runtime/TECHNE-VM.md](runtime/TECHNE-VM.md)). Bytecode, constants,
   globals, JIT code and debug metadata
   of retired generations are freed when unreachable; delayed JIT results for
   retired code are discarded. A "why is this retained" query exists.
   *Acceptance:* a thousand load/use/unload cycles plateau in memory, and
   retained closures stay safe.
   *Tested* by `crates/techne-vm/tests/reclaim.rs` (2,000 cycles: codes,
   globals, modules, source files, JIT arenas and the heap level off; also
   with everything compiled) and `tests/suites/lang/reclaim.scm` in every
   mode, GC stress included. Every evaluation's code and text is reclaimed
   too, not only packages': redefining in the editor no longer accumulates.
8. **Execution and memory limits.** Stopping is addressed to an
   *execution*: every entry into Lisp (an input, a part of a snapshot, a
   REPL or nREPL evaluation, a package load, a task) has an id never
   reused, a stack and dynamic state of its own, a budget and a stop
   state. Executions are one axis, custody another: a scope owns
   resources, an execution runs code, and stopping a command does not
   take what it started on purpose (the shell `M-x shell` starts). Two
   stops: a *break*, a catchable request at the execution's next check
   (the first C-g), and a *kill*, which nothing catches and which runs no
   Lisp cleanup (no handler, no after thunk): the execution's stack is
   dropped, its waits abandoned, and a task joining it gets a catchable
   "task killed". Resources are released by their owners, never by the
   killed code. Last, the host restarts a world a kill cannot reach,
   from the journals and sessions as after a crash. Live evaluation stays
   in the world of the module evaluated in, the editor's for the
   editor's code; separate worlds are for isolation asked for
   (untrusted packages, agents), with OS limits for process worlds.
   Commands of one world run one at a time; background tasks run
   between them and while one waits. In order, one change each:
   1. executions: targeted break and kill in the VM, `task-kill`,
      interpreter, JIT and scheduler checking one stop state; the
      editor's first C-g breaks the input's execution, the second kills
      it, and a background task never takes a command's C-g.
      `run_tasks_for` keeps to its budget between tasks, a round cut short
      going on where it stopped;
   2. bounded host entry points: each Lisp call of the runtime is an
      execution with a deadline (an input none: it waits for C-g; a part
      of a snapshot 250 ms, then its last good value, and it is not
      called again until redefined: done, `Runtime::call_part`, the
      deadline a safety net rather than the keystroke budget); frontends
      are told "busy" without Lisp (done: a key or click waiting 500
      ms for its answer, `Host::busy_from`); a watchdog restarts a
      runtime a kill does not reach (in a long native, or in a call with
      no deadline: restoring a session, opening a file), first revoking
      its journals so two threads never write one (done: a second C-g
      not answered in 2 s, `journal::Fence`);
   3. memory limits, a per-world budget of what is held, counted where
      memory is allocated and checked on slow paths only. At the limit an allocation is refused, not blamed on
      whoever allocated most (which picks long-lived code or a cache, not
      the flood): one full collection, then a catchable error before
      anything is allocated; the world stays under pressure until room
      comes back, and an execution refused again and again is killed. With
      no execution running nothing is killed: growth is refused and the
      pressure reported. Giving a runtime up frees nothing (its thread
      keeps its memory), so it is no remedy here. In steps:
      a. the heap: what it holds counted (nursery, old blocks, large
         objects), empty blocks released, `Vm::admit` before allocations
         whose size an argument gives (done: `make-vector`, `make-string`,
         `make-bytevector`; 4 GiB by default, `TECHNE_MEMORY_MB`);
      b. what the world holds besides the heap, counted by the allocator
         rather than by hand, which did not converge (done: each world has
         an account the global allocator charges every block to, through
         a trailer, also when another thread frees it; the VM enters it
         while it runs, collects or allocates in the old generation, the
         JIT thread while it compiles; machine code, mapped apart, is
         counted by the JIT; growing a stack, spawning, making a channel
         or a symbol admitted; compiling skipped without room);
      c. what can make far more than its arguments hold admitted before it
         is made (done: sizes from arguments, conversions many times their
         input, replacements, bignum arithmetic and powers, files and input,
         a line at a time within the room left; printing stops at the room
         left, and error messages show values briefly, many irritants cut
         short; documents and presentations are made by natives in the
         world's executions, so charged to it, and an edit is never refused
         halfway, refusals coming at checks; process output waits in
         bounded queues);
      d. pressure (done: collections and large objects check what the
         world holds, and past the limit the allocator raises a flag the
         VM looks at in its checks, without collecting; found over, the
         world collects fully, and each step of growth past that (a 64th
         of the limit, at least 8 MB) refuses the running execution with
         a catchable "out of memory" stop, the third refusal or one past twice the
         limit a kill; with no execution running nothing is refused;
         requests under 64 KB are admitted unchecked; the editor's echo
         area reports the pressure; past three times the limit, which only
         a native allocating on reaches, the allocator ends the program,
         restarted from its journals as after a crash);
      e. reading, expansion and compilation metered in steps and output
         size (done: a meter counts the parts the reader, the expander
         (matching and templates), the compiler, constants and the
         conversion of data for `eval` and `environment` make, and every
         1024, or after a long copy, delivers a stop pending for the
         execution and refuses what they make past the room left when
         they began; stack segments grown for deep recursion are counted
         for the world; `include` and `require` are admitted as files
         are; a `match` list pattern makes code linear in its length.
         Aliases an expansion introduces are symbols never freed, for
         later);
      f. finished tasks' and closed channels' slots reused, their handles
         generation-tagged (done: a finished task's result goes into its
         Lisp object, which a Rust `TaskId` roots, and its slot to the
         next task spawned, so the result stays while someone can still
         join it; a channel closed and drained frees its slot, and its
         object, of an older generation then, reads as closed and empty);
      g. explicit allocator ownership (done: `alloc::Budget` supplies
         fallible reservations and the standard Rust allocator API; nursery,
         old blocks, large objects, register/task stacks and globals' value
         buffers use it without trailers, charging the existing account
         once. Register growth and task stack creation reserve fallibly.
         The budget refuses growth past the world's ceiling, three times
         its limit, without interception: a collection is admitted before
         it relocates (what the nursery holds must fit), then not refused
         halfway, and a world refused past its ceiling ends, not the
         process. Codes, source texts and the module and global tables
         are charged to the budget while they live, by hand as symbols
         are, where interception does not count them, and growing the
         tables looks at the world's memory at once, as `environment`
         grows them far between checks.
         The JIT's machine code is charged to the budget as it is made,
         with an estimate of what the compiler keeps for it, and compiling
         reserves what it takes while it runs (some 40 KB an instruction,
         measured), and is skipped without room for that. So what the
         runtime keeps for a world counts without global interception,
         some of it as estimates (codes, tables, the compiler's), but for
         small lazy indexes (a source file's lines). Interception is
         opt-in: libraries leave it off, and applications keep it on, as
         only it counts what natives allocate for a world (an editor's
         documents, ports, wrapped libraries). Measured on the benchmarks over
         rusty_alloc alone, it costs 0.1 to 3% of instructions (7% on
         starting) and up to 3% of wall time, and the two together take
         fewer instructions than the system allocator);
   4. custody in Rust, in steps:
      a. scopes in a table in Rust (done: what they own with a native
         cleanup, tasks, channels and processes, they release without
         running Lisp; the Lisp cleanups left run in a task of their own,
         stopped past `scope-cleanup-budget`; timers and futures are the
         tasks waiting on them);
      b. children of an execution explicit (`spawn #:child`), killed
         with it (done: a top-level execution or a task ending killed
         kills its unfinished children, theirs following as they end;
         other tasks stay, as before);
   5. no native calls back into Scheme: `eval` and `load` compile a form
      at a time from a Scheme loop and tail-call it (done for `eval`,
      `eval-source`, packages and their literal top-level `require`,
      `import`, `include` and `define-library`; library dependencies load
      before their bodies, each body form called by the same loop.
      Libraries publish only on success; all import paths reject an
      unfinished load, and a failed load is unregistered for retry.
      Lexical `include` stays a compile-time source splice, which runs
      no code and keeps the lexical bindings. Host/compiler fallbacks,
      including macro-produced loads and `environment`, still nest),
      `member`, `assoc` and custom hash tables
      probe in Scheme (done: their callbacks can wait; the default
      comparisons stay native), handlers (done: the raising frame calls
      them, with or without the prelude, so a handler in a task can wait;
      synchronous host calls are confined to `vm/host.rs`) and after
      thunks (done: resumable VM calls while unwinding; a cleanup error or
      escape replaces the pending transfer, kill/poison drops it without
      further Lisp). Inputs and the REPL then run as tasks,
      and the nested schedulers go (done: a host input is a task started
      in place on the host's stack, driven by the one scheduler at the
      host boundary only when it waits, and never preempted; modules the
      host loads are inputs too; `(run-tasks)` waits for the others;
      a native's callback refuses to wait or to run the scheduler).
      Natives also stop using `unsafe`
      (started:
      string and bytevector argument views, including cursor and crypto
      views, borrow the VM, so keeping them across mutable VM access is
      a compile error; raw values and other fields still need migration).
      A CI ratchet counts occurrences outside the VM core and only lets
      them fall. The target is `unsafe` confined to the core (`heap.rs`
      and `heap/`, `vm.rs` and `vm/`, `jit.rs`, `alloc.rs` and `alloc/`),
      which Miri checks every night (the check is in place:
      its first run found heap blocks held as `Box` while written through
      raw pointers, and a leak for each world made);
   6. worlds supervised: each in-process world on a thread of its own,
      with its limits, stop and restart; data and revocable,
      generation-tagged document capabilities between them; process
      worlds with OS limits (started: services, `techne_editor::service`,
      worlds asked with data and document snapshots, cancelled, bounded
      and restarted; `examples/sibling.rs` found a request's round trip
      some 6 µs and copying data the cost that matters: a service keeping
      its index and answering small questions held keys' p99 under 0.6 ms
      where the same indexing in the editor's world reached 4.6 ms, and
      copying all 20,000 definitions back 9 ms; `search-project` searches
      a project's files in one, given the files capability, as you type,
      each key cancelling the search before; a service's world has a
      memory limit of its own, 512 MB unless it says otherwise, and a
      request that loops, floods memory or catches the stops it is given
      ends in an error while the editor and other services answer on,
      `tests/service.rs`; a document is granted to a service to read or
      to stage changes, `access.rs`: grant numbers never reused, held by
      the service's world they were made to, so a world stopped or
      restarted holds none; a proposal is a transaction against the
      revision the service names, kept in the editor's world, accepted as
      an edit by the grant's actor moved past what changed since, or
      refused naming who touched the same text, or once the text changed
      since a preview if accepted as seen; a revoked grant's proposals
      stay, accepted only to adopt them; services are listed, each telling
      its state, starts, memory held, grants and last failure as data for
      the inspector, and stopped, restarted and closed, closed when the
      scope that made them is shut; process worlds wait for a consumer
      running hostile code and the data notation).
   *Acceptance:* an infinite loop, an allocation flood and code that catches
   interrupts each cannot stall the editor; stopping their world leaves other
   worlds, documents and the compositor working.
9. **Data notation and persistent collections.** (Dicts and sets done:
   `{key value ...}` and `#{obj ...}`, `crates/techne-vm/src/dict.rs`;
   persistent vectors wait for a consumer.) Persistent maps, sets and
   vectors with literals; a versioned, non-evaluating notation with bounded
   size and depth and allowlisted tags. Node and compositor messages move to it.
   References are data, never authority. Waits for a consumer: process
   worlds (step 8.6) or the compositor's messages, not before.
   *Acceptance:* shared command and layout fixtures round-trip byte for byte;
   executable or oversized payloads are rejected.
10. **Recovery contracts.** Typed condition hierarchy; restarts with argument
    schemas, applicability, expiry and required authority. Deferred recovery is
    operation state, not a captured continuation. Built with the first
    documents in Stage 2; designed in [doc/operations.md](doc/operations.md),
    "Recovery".
    *Acceptance:* a stale document edit offers recovery; after another edit or
    a revoked capability, the old choice is revalidated and refused or redone.

General-purpose language work, each step scheduled when a slice or package
needs it, not before:

11. **Bytevectors and binary ports** (done: `crates/techne-vm/src/bytes.rs`,
    `ports.rs`, `crates/techne-process`). Byte I/O for processes, files and
    protocols; UTF-8 decoding across buffer boundaries with an explicit policy
    for invalid input; partial reads; I/O errors distinct from end of file.
    Done ahead of the slices that need it, so that the data notation (step 9)
    has bytes from its first version.
    *Acceptance:* arbitrary bytes round-trip exactly through files and
    processes; a UTF-8 sequence split across reads decodes once.
    *Tested* in the R7RS suites and `crates/techne-process/tests/probe.rs`.
    `utf8->string` refuses invalid UTF-8; `process-read` decodes text with
    invalid bytes as U+FFFD, and `process-read-bytes` gives the bytes.
12. **Text: cursors and regular expressions** (done: SRFI 130 over native
    cursors; SRFI 115 over `regex-cursor`, searching strings and documents'
    ropes, `search-text-regexp`). String cursors (SRFI 130 style)
    for linear traversal and slicing; compiled regular expressions with
    captures and replacement over strings and over ropes without flattening
    them (Rust's `regex-cursor`, as Helix does); an `rx`-like s-expression
    syntax as a plain library. Searches are interruptible.
    *Acceptance:* traversing a non-ASCII string is linear; a match spanning
    rope chunks is found; a search over a large rope stops on interrupt.
13. **Sequences and iteration** (done: `lisp/techne/sequence.sld`,
    `lisp/techne/sequence.scm`). A small sequence protocol (next element,
    end, early exit with cleanup) and `for`, `for/list`, `for/fold` over
    lists, vectors, strings, hash tables, rope lines and matches, without
    building intermediate lists. No general lazy-stream framework.
    *Acceptance:* iterating a rope's lines uses bounded memory and can be
    suspended in a task and exited early with its cleanup run.
14. **Owned advice.** Around, before and after advice on named functions and
    commands, owned by the package that adds it (step 5), ordered, listed by
    the inspector and removed on unload; method combination on generics only
    when a consumer needs it. Advice cannot reach sealed primitives (step 6).
    *Acceptance:* unloading a package removes exactly its advice; the
    inspector shows who changed a function.
15. **Procedural macros.** Explicit-renaming macros on the existing
    Clinger-Rees renaming, when an authoring form (`define-command`,
    `define-mode`) cannot be written with `syntax-rules`. Expansion is
    bounded, reports macro origins in errors, and the language server learns
    binding forms from expansion.
    *Acceptance:* an authoring macro stays hygienic across renamed imports,
    and its errors point at the user's source.

The schemas of step 10 are a small shared vocabulary for values (types,
ranges, choices, records), used by command arguments, options and restart
arguments alike, so that a human and an agent invoking a command get the same
validation; not one semantic system for options, recovery and serialization.
The vocabulary exists (`lisp/schema.scm`, schemas as data, with JSON Schema
for agents); options and command arguments use it. Command argument forms
and staged document edits are built (`doc/operations.md`, step 6);
live restart arguments and agent authority checks are still ahead.

**Workstream B — editor probe** (EDITOR.md). Narrow vertical slices: every
slice ends with something visible or usable, and general machinery (keyed
deltas, layers, projections) is added only when a slice needs it.

1. **Text core and command semantics** (done: `crates/techne-text`,
   `crates/techne-editor`, `lisp/editor`). Rust, exposed to Lisp: file round trip,
   rope, revisions, anchors with insertion affinity, transactions with actor,
   undo that refuses on conflict, the edit journal. A few editing commands run
   through both key profiles in a headless harness.
   *Acceptance:* differential fuzzing against a plain string model, including
   anchor positions; a process killed mid-edit recovers every acknowledged
   transaction and discards a torn last record; the same scripted scenario in
   both profiles gives the same document, selections and undo grouping, and the
   same result when cancelled midway.
2. **Minimal GPU editor** (done: `crates/techne-window`). One view, full
   snapshots, insertion and deletion, shaping with proportional fonts,
   wrapping, selection, scrolling by anchor.
   *Acceptance:* on the daily hardware, a 100k-line file, a file with one 1 MB
   line and a file of mixed-width Unicode all scroll and edit within the
   budgets (p99 keystroke to frame, REQUIREMENTS.md); resizing keeps the scroll
   anchor; a click made against a stale snapshot is re-resolved or rejected,
   never applied to the wrong text.
   *Measured* with `crates/techne-window/bench.sh`, now `bench.scm` (Ryzen 9 8945HS, Radeon
   780M, headless sway), p99 key to frame: 1.6 ms on 100k lines, 3.5 ms on
   the 1 MB line, 1.6 ms on mixed Unicode, 4.4 ms on 100k lines with a busy
   Lisp task (key to snapshot 3.1 ms there, 0.2 ms otherwise).
3. **Small terminal frontend** (done: `crates/techne-term`). The same view in
   cells: grapheme widths, wide characters, column stops, key limits.
   *Acceptance:* the headless terminal tests show the same semantic state as the
   GPU frontend for a scripted session; unsendable chords are reported, not
   silently lost.
4. **Two views and the live loop** (done: panes in the presentation
   protocol, `lisp/editor/api.scm` as the library `(techne editor)`,
   `lisp/editor/examples`, `techne_editor::host`). Two views of one document;
   evaluate in the file's module, invoke, inspect the result, redefine, jump
   to definitions.
   *Acceptance:* redefining a command changes the next invocation without a
   restart; edits in one view appear in the other with each view's selections
   and scroll anchor intact; a runtime crash recreates the window with unsaved
   text restored. The first two canonical extension examples (EDITOR.md,
   section 11: a command on the region, a minor mode with a keymap and a
   highlighting layer) are written with the authoring layer, each about as
   short as its Emacs Lisp equivalent, and reload and unload cleanly.
   *Tested* in `crates/techne-editor/tests/live.rs`, the terminal tests and
   the window/terminal parity test (split, focus, click in the other pane).
   A restarted runtime also brings back the session: the files it had
   open, with their unsaved edits, its panes, carets, scroll anchors and
   focus (`techne_editor::host`; lenses and views are not kept).
   The inspector (`lisp/editor/inspect.scm`; `C-c c k` or Geiser's `C-c
   C-d C-d` on a name, `C-c M-i` on the last result) is a structured view:
   type, documentation, definition (a location), the command's keys, and
   the value's parts, each inspected in turn with RET, `l` going back.
   *Left open:* the inspector does not yet show owners (package, scope)
   or what a binding shadows.
5. **Minibuffer and one lens** (done: `lisp/editor/minibuffer.scm`,
   `targets.scm`, `buffers.scm`, `lens.scm`, `techne_editor::lens`).
   Completion with candidate targets and actions; one editable search lens;
   keyed deltas and layers as these need them.
   *Acceptance:* open files, switch buffers, split, act on a candidate; an edit
   through the lens lands in its source documents; an edit whose source
   changed underneath is refused with an explanation. The other two canonical
   examples (a structured view with targets and actions, a completion source
   with preview) are as short as their Emacs Lisp equivalents.
   *Tested* in `crates/techne-editor/tests/minibuffer.rs` and `lens.rs`, the
   lens's unit tests and the terminal tests. The minibuffer is Vertico-like
   with Orderless matching, Marginalia-like annotations and Consult-like
   preview; C-; acts on a candidate's target (Embark), and C-c C-e exports
   location candidates as a lens. The search lens (M-s o) checks each
   excerpt against its source's history: edits of generated text, across
   excerpts, or of an excerpt whose source changed are refused. A
   structured view is a presentation of generated rows only, so read-only.
   Since the architecture review, rows are keyed (EDITOR.md, section 2, "As
   built"): a view made again keeps carets on their rows, and lenses keep no
   history of their own.
   *Left open:* snapshots are whole (no deltas yet; nothing needed them); a
   structured view aligns its columns with spaces, in the text, rather than
   with column stops. Minibuffer histories (`#:history`; M-p and M-n go
   through the commands run by name, files found, searches, shell
   commands and expressions evaluated, M-p then RET taking the same
   again, the commands and files taken before listed first) are kept
   across runs, as Emacs's savehist keeps them. Matching is native
   (`techne_editor::matcher`): candidates are a table whose texts are
   matched in Rust, typing narrows the last matches
   and deleting goes back to those of the shorter input, and a candidate
   is made only when shown or selected; searching the lines of a 100k-line
   file opens in 2 ms and takes 1.5 ms for its slowest key (it took 112 ms
   to open and 80 ms for the first key before, slice 7). Searching all
   buffers matches their lines natively too, and `search-project`
   searches a project's files as you type, in a service (step 8.6 of the
   language foundations); the search lens (M-s o) covers open buffers
   only.
6. **Buffers, modes and options** (done: `lisp/editor/modes.scm`,
   `options.scm`; EDITOR.md, section 1, "Buffers, modes and options").
   What differs between buffers was properties hung on
   documents, keymaps looked up in five places with five orders, and minor
   modes on for the whole session; this replaces them with buffer records,
   major modes with one parent, declared options resolved by cell, and one
   key resolver. Then the first options shown by frontends: line numbers
   and the `~` past the end of the text, as Arthur's Doom has them
   (absolute numbers in programming, text and configuration buffers; `~`
   in programming and text buffers). In order, one change each:
   1. buffer records and major modes, keymaps per input state and one
      resolver; the editor's own buffers (*Messages*, lenses, views, the
      inspector, itl) become modes, and the Scheme keys move to
      `scheme-mode`;
   2. options: `define-option`, `set-option!`, `option`,
      `explain-option`, `describe-option`; minor modes on per buffer as
      boolean options; read-only as one;
   3. display settings in the presentation protocol, drawn in a gutter by
      both frontends;
   4. hooks as owned named events, the first after each key
      (which-key's).
   *Acceptance:* `C-M-x` and `C-c C-k` are undefined in a text buffer, as
   in Arthur's Emacs (where `C-x C-e` stays global); RET evaluates in
   itl in both profiles; the inspector has the keys of every structured
   view; `todo-mode` on for `prog-mode` highlights in a Scheme buffer and
   not in *Messages*; line numbers and `~` appear where Arthur's Doom shows
   them, in both frontends; redefining `pane-status` while running changes
   the next mode line.
   *Tested* in `crates/techne-editor/tests/modes.rs`, the terminal's
   gutter test and the window/terminal parity test, which now runs with a
   gutter.
   *Deferred:* saving options changed while running, a Customize-like
   interface, settings per view, choosing a mode from a file's first line,
   and a mode's setup and teardown (until a language server needs them).
7. **Keystroke budgets in CI.** The runtime's share of a keystroke (input
   to the snapshot showing it) is held to the 4 ms budget of
   REQUIREMENTS.md by CI, not only by benchmarks run by hand on the daily
   hardware (slice 2). Wall time on a shared runner is noise, so CI judges
   instructions, which are deterministic; about 28 million make 4 ms on the
   daily hardware (the search's first key: 567 M instructions, 80 ms). In
   order:
   1. named workloads (done: `crates/techne-editor/examples/keys.rs`):
      typing and moving in a 100k-line file and a 1 MB line, both
      profiles, opening the line search over 100k lines, its first key,
      narrowing and deleting, a line yanked into it, `M-x`. CI counts
      instructions per key for each (`runtime/bench/icount.scm`), flags a
      5% regression as for the VM, and shows the wall times;
   2. a hard budget (done: `runtime/bench/icount.scm`): a workload over
      28 M instructions per key fails CI, unless it is listed as a known
      violation with the slice that will fix it. None is listed: the
      line search, the one there was, matches natively now (slice 5);
      opening it takes 20 M instructions, its keys 7 to 25 M (a line of
      common words yanked into it), typing and moving about 1 M;
   3. fuzzing (done: `crates/techne-editor/examples/keyfuzz.rs`):
      seeded random key sequences drawn from the keys bound in each
      profile and mode, over a corpus (a 100k-line file, a 1 MB line,
      mixed Unicode, Scheme with deep nesting, many buffers, an open
      minibuffer and line search), each in a process of its own. An
      error no command raised (of an input outside its command, of a part
      of a snapshot), a violation a command or hook raised (a mistake in
      the editor's code, `violation?`, not a failure it reports), a crash
      or a hang fails, shrunk to a short `keyfuzz replay` sequence.
      `keyfuzz count` counts the instructions of each key under
      callgrind, but those of keys running the user's code, and fails on
      a key over the budget, its prefix shrunk while it stays over: what
      remains is a workload to add. It collects before each key, so that
      a collection's pause, judged by its own budget, falls in a key only
      if the key allocates for it. Both run in CI from fixed seeds and
      nightly from new ones. What they found is fixed, but for two
      limits a view whose rows are made as they are shown would lift:
      `apropos` shows its first hundred names, and a lens of lines takes
      at most 200, as views make every row at once (some 100,000
      instructions a row). A pattern of several common words, from no
      narrower input (TAB completing to a line, C-y yanking one), took
      30 to 45 M, each part searched in each line; each part now narrows
      what the parts before left, found in all the text at once.
   *Acceptance:* a change that makes a key in the corpus exceed the budget
   fails CI with a short key sequence reproducing it; the known violations
   are listed in one place, each with its plan.
   *Known violation:* typing in a syntax-coloured file (`keys` workloads
   `type-rust`, `type-rust-big`: some 38 to 40 M a key) — each edit
   collects the window's captures again, 22 M over its 16 KiB of Rust.
   The plan: collect again only where the tree changed (tree-sitter's
   changed ranges), the rest of the window's captures mapped through the
   edit as layers are. `keyfuzz`'s own (`KNOWN_SLOW`): search-all-buffers
   narrowing over a line of a megabyte (72 M, as on main: the matcher
   takes the line whole; the plan, matching the part of a long line shown
   rather than all of it), opening completion-at-point (some 39 M:
   Scheme's source builds and sorts every name; the plan, cache the
   names by the module's generation). Filtering an open completion popup
   now uses the minibuffer's incremental matcher: keyfuzz's six-key
   `buffers` reproducer fell from 28.33 M to 20.66 M, with named
   `completion-filter` and `completion-delete` workloads (20.67 M and
   20.36 M). Completing the input to a whole line at once (TAB, 29.3 M
   over a 100k-line file) searches each of its words over every line, as
   `search-yank-line` does just within the budget; the plan, searching
   them all in one pass. Other known cases are indenting after an open
   bracket (as on main, by TAB, RET or C-M-\: the scan starts at the
   list's opening line), a session's first definition motion, which
   compiles its language's definitions query (the plan: compile it on
   the worker when the language is first used), and indent-sexp on an
   unclosed list (50 M, as on main: it reindents to the end of the
   buffer; the plan, indenting what is shown first, the rest in a task).

Language steps the slices need: none for slices 1 to 3 beyond what exists;
for slice 4, identity and weak tables (4) for the inspector, and owned scopes
(5) with enough of packages (6) that its minor mode reloads and unloads
cleanly; regular expressions (12) and iteration (13) as the canonical
examples need them to be as short as their Emacs Lisp equivalents.

**Workstream C — libraries the editor and the service share.** Each
library here has two consumers: the editor (Org, agents, indexes) and the
serverless runtime ([doc/serverless.md](doc/serverless.md)). Rules:

- **Thin natives, thick Scheme.** Rust for effects on the OS, security
  invariants, databases of rules one should not maintain (time zones) and
  loops over bulk bytes; what is composed over them is Scheme, where it is
  metered, stoppable, inspectable and redefinable. A native takes and
  returns data, admits what it makes, bounds its work and, over long
  inputs, checks for stops.
- **Values are data.** Instants are exact integers, digests bytevectors,
  responses dicts; foreign objects only for live resources (a database, an
  egress binding), so that snapshots, `equal?` and crossing worlds work.
- **Computing is pure; the clock and entropy are granted.** Hashing and
  calendar arithmetic work in every world; reading the clock or random
  bytes needs a capability, so a deployment's initialization can run
  without them and a host can coarsen the clock.
- **I/O through bindings.** Effects go through a value naming a resource,
  served directly in the editor and in `techne cloud dev`, and by the
  supervisor's broker in a cloud worker: the Lisp code is the same.
- **Imported, not global.** A library is imported (`(techne crypto)`);
  its natives are `%`-prefixed in the root. Each lands with a consumer.
- **Reuse.** Portable R7RS libraries where Scheme suffices (chibi's edit
  distance, SXML, `show`) are vendored as the SRFIs are
  ([lisp/srfi/README.md](lisp/srfi/README.md)); Rust crates where speed,
  constant time, a rule database or agreement with the broker matter.

In order, one change each:

1. **Encodings and digests** (done: `lisp/techne/crypto.sld` over
   `crates/techne-vm/src/crypto.rs`), `(techne crypto)`: base64 (standard and
   URL-safe), hex, SHA-256 and SHA-512, HMAC, comparison in constant time;
   RustCrypto's crates. First consumers: Org IDs and content hashes, webhook
   signatures.
   *Acceptance:* the vectors of RFC 4648, FIPS 180-4 and RFC 4231 in every
   mode; hashing a large bytevector stops on interrupt.
2. **The clock and entropy as capabilities** (done: `Vm::need`,
   `Vm::set_grant`, `Vm::set_clock_resolution`; `random-bytes` in
   `(techne crypto)`, `lisp/techne/uuid.sld`). `current-second`,
   `current-jiffy`, `current-milliseconds`, `random-source-randomize!`,
   then `random-bytes` and UUIDs (v4, v7) need them; a host may coarsen
   the clock. Unlike the other grants, these are checked when called, not
   when natives are registered, as loading is: a snapshot made without
   them (a deployment's initialization) starts worlds that have them.
   *Acceptance:* each is refused in a world not granted them, and works
   in a world started from such a world's snapshot with them granted.
3. **Time** (done: `lisp/techne/time.sld` over
   `crates/techne-vm/src/time.rs`), `(techne time)` over jiff, its time zone database bundled
   (sandboxed workers have no `/usr/share/zoneinfo`): instants, durations,
   civil dates and times, zones, RFC 3339, month arithmetic that clamps.
   `lisp/org/date.scm` moves onto it.
   *Acceptance:* the Org tests pass unchanged; times across daylight saving
   changes come out right.
4. **Fetch**, `techne-fetch`: hyper and rustls behind an egress trait,
   URLs parsed by the `url` crate (as the broker checks them, so the two
   cannot disagree), bodies whole or streamed (server-sent events).
   First consumer: an agent buffer streaming a model's reply.
   *Acceptance:* a streamed body is read with bounded memory, a slow
   reader holds the connection back rather than buffering, and
   cancelling the task closes the connection.
5. **Storage**, `techne-store` on Turso (SQLite in Rust, its file format),
   a probe first; it touches only its own crate, so it may run alongside
   the steps above. One engine owns a database at a time; statements are
   stepped from tasks, which suspend on I/O. A transaction a killed task
   leaves is rolled back by Rust, when its statement or connection is
   dropped, not by Lisp cleanup, which a kill does not run. Turso's `IO`
   trait reads local files in the editor and, in a worker, possibly pages
   the broker serves (doc/serverless.md, "Storage"). Its default features
   stay off: they install mimalloc as the global allocator, which would
   bypass the worlds' accounts. The Lisp API is SQL text, parameters and
   rows as data; Turso's own features (`BEGIN CONCURRENT`, change capture,
   incremental views, full-text and vector search) are separate procedures,
   used when a consumer needs them, the experimental ones only for derived
   indexes that can be rebuilt. A database written under MVCC is
   checkpointed before SQLite's tools read it; rusqlite could replace
   Turso for the portable part.
   *Acceptance:* a query doing much work before its first row is stopped
   within a bound; a task killed mid-statement or mid-commit leaves the
   database consistent and usable; its memory is charged to the world;
   after a checkpoint, `sqlite3` reads the committed rows and
   `PRAGMA integrity_check` passes.

Iteration (language step 13), in Racket's forms, which agents know, comes
when the first library or example needs it.

Then, each when its consumer comes: JSON-RPC over streams (the language
server client, MCP both ways, the service's JSON operations), project
search with ripgrep's crates into a lens, diffs (imara-diff), tree-sitter
highlighting layers, the data notation (step 9).

**Exit:** develop Techne's Lisp in Techne for a working session (EDITOR.md,
section 12), in both key profiles and both frontends; crash the runtime and
recover unsaved text. Keystroke, GC and restart budgets are measured and
recorded.
*Measured* (startup and restart: `crates/techne-editor/examples/restart.rs`,
on the daily hardware, Ryzen 9 8945HS): a runtime starts on a file to its
first snapshot in 21 ms warm (p99 28 ms; budget 100 ms). Restarted after a
crash, a session of the 30 files of `lisp/editor` open with unsaved edits,
2,000 characters typed into one, two panes, is back, journals replayed, in
80 ms (p99 91 ms): the restart target is 150 ms for such a session, held
from now on. Keystrokes and GC pauses: slice 2's measurements and CI's
instruction budget (slice 7).

### Stage 2 — A daily-use hosted slice

Build the shared primitives in vertical slices, running hosted in a window,
and in a terminal once that frontend exists.

- Document editing, save/reload/conflict handling, undo, multiple views and
  bounded local history, with sensitive-resource exclusions applied before
  capture.
- Typed selection and completion, contextual actions, argument controls,
  optional previews and actionable results. One lens: editable search excerpts.
- Object microscope, ownership/source lookup, REPL and evaluation in modules.
- Local/remote project context, resource browsing, search and terminals.
  Locations and execution contexts come first, so that nothing else is
  built local-only (doc/remote.md, "Order of work").
- Named commands with argument/result schemas, also exposed to agents through
  an MCP adapter: inspection, versioned reads and staged edits first, never
  unrestricted evaluation. MCP is an adapter, not the internal command model,
  and comes last in this stage: grants and staged proposals (step 8.6) work
  from Lisp without it, and an agent editing over MCP is this stage's exit.
- Operation identity, structured conditions with recovery choices, and a
  discoverable list of pending decisions ([doc/operations.md](doc/operations.md):
  commands with contracts, every run an operation that is a target).
- Packages with owned registrations; declarative configuration overrides that
  can be compared with the baseline and saved.
- Package distribution: packages from source pinned in a lockfile, declared
  dependencies and capabilities, interfaces marked stable or experimental
  (EDITOR.md, section 11).

*Under way*, local first: project search (`search-project`), directory
and buffer listings (dired, dirvish and ibuffer, `packages/`),
shell commands with bounded output (`lisp/editor/shell.scm`),
minibuffer histories, and compiling (`packages/compile/`):
a command remembered per project, its output in *compilation*, whose
`file:line:column` places are location targets, with next and previous
error. The output is parsed for places, not yet for what kind of message
names them (error, warning, note).

Commands with contracts now have argument forms (`M-x command-form`),
operation replay through a form, and staged document edits with read-only
diff review. An asynchronous two-file LSP rename can be staged, reviewed
and accepted past a disjoint human edit; stale previews and conflicts
refuse before any file changes. The acceptance is its own operation,
linked to the staged one, and undo checks every document. Settings and
external effects cannot be staged; this is not an agent sandbox.
The next operations steps are agent principals and native authority checks,
then the MCP adapter (`doc/operations.md`, steps 7 and 8).

**Exit:** open a remote project, refine search results into a lens, edit through
it, run a build and act on its output. Inspect and redefine the responsible
command. An agent applies a staged edit over MCP while a human edits the same
document, without silent loss. Recover an uncommitted edit from history and
restart the runtime without losing unsaved work. Nothing blocks the UI.

### Stage 3 — Agent and version-control development loop

- Integrate one existing agent with native conversation/task views and explicit
  mapping of its actual capabilities; avoid maintaining several shallow adapters.
- Provide revision-aware editor operations, reviewable changes and activity logs
  linked to document history. Supply lens snapshots as agent context when supported.
- Build actionable Git/Jujutsu status, diffs, history and common operations.
- Add language-server diagnostics/navigation and project-scoped execution.
- Run remote tools and agents in the project's remote environment; run
  agent-written programs in sandboxed worlds.
- Use source-backed lenses for diff/search/diagnostic views where meaningful;
  historical content remains read-only unless an explicit apply action exists.
- Route agent approvals and failures into the pending-decisions and recovery UI.

**Exit:** carry out a real local and remote code-change workflow with an agent,
review the result and use version control, including a concurrent human edit and
a disconnect/reconnect case without silent data loss. Inspect the origin of a
tracked change, restore it safely, and resolve an approval without focus theft.

### Stage 4 — Become the desktop

This stage builds the compositor (section 1, "The compositor") and makes it
the daily session.

- Host native views and ordinary Wayland applications in one layout/navigation
  system; expose application windows as actionable targets.
- Global command routing and focus through compiled keymaps; standard
  clipboard with text formats. Present pending decisions as notifications rather
  than introducing a second task/approval system.
- Extend the microscope to native UI ownership, keymap decisions, layout rules
  and external-window metadata; do not claim inspection of opaque app internals.
- Validate multi-monitor hotplug/scaling, input configuration, locking, suspend/
  resume, fullscreen, and screen sharing on the actual target hardware.
- Capability-scoped capture and input for agents; lens outputs for sharing.
- Add shell/editor handoff and browser integration incrementally.

**Exit:** safely use Techne as the daily compositor, including recovery after a
failed live-code experiment and a runtime restart that keeps every window.
Inspect why a native view is positioned as it is, and handle background
decisions without unsolicited focus changes. Keep the old desktop available as
a fallback. Ordinary Emacs can remain a guest application until native Org/mail
meet the replacement requirements; this does not require an Elisp compatibility
layer.

### Stage 5 — Native Org and personal information workflows

Org is a substantial workstream, not a small parser feature. Preserve source text
as authoritative; syntax trees and indexes are derived and rebuildable.
`lisp/org` is an early start on dates, parsing and agenda queries.

Deliver in useful vertical slices:

1. Lossless editing/folding, headings, properties, timestamps, links and TODOs.
2. Capture, stable node IDs, linked notes, backlinks and external-change handling.
3. Agenda, scheduling, recurrence, habits and queries with correct date semantics.
4. Tables, Babel execution/results/tangling and the required export formats.
5. Calendar synchronization with explicit recurrence, timezone, conflict and
   deletion handling; avoid treating synchronization as simple file copying.

Babel uses the native execution model, including remote contexts and execution
approval. Opening a document must not implicitly grant its code execution rights.

Introduce native email views/actions using an existing backend. Connect email
and Org through shared references and actions; add patch workflows where
needed. Owning the mail storage/sync engine can wait. Agenda and linked-note
results become lenses using explicit heading operations; inspectors can explain
query membership.

**Exit:** complete the established Org and email workflows on representative data,
with supported behavior checked against references and unsupported syntax kept
intact. Follow an email reference into a note, inspect an agenda match and act
on it at the source; unavailable links must be explained.

### Stage 6 — Recipes, contexts, semantic transfer and deeper automation

These build on the primitives above once real workflows ask for them:

- Semantic recipes: sequential, parameterized compositions of named commands,
  validated on replay as described in section 1.
- Resumable work contexts that restore references, navigation, desktop layout
  and task reattachment without replaying side effects.
- Semantic clipboard and durable links through the shared reference resolver.
- Programmable attention routing over the pending-decisions model.
- Native agents composed from the same task, command, context and permission
  APIs; remote live Lisp services with explicit ownership and generations.
- Supported state migrations across package generations.

**Exit:** a user or authorized agent records and safely replays a recipe,
resumes an interrupted context after a restart, and develops and inspects a
remote service live, without a separate automation framework or an implicit
distributed heap.

## 4. Coherence and dependency map

Applications consume shared primitives instead of implementing parallel systems.
Core means the contract is foundational, not that its complete UI ships at once.

| Capability | Shared foundation | First usable slice | Later extension |
| --- | --- | --- | --- |
| Live replacement | Worlds, packages, owned scopes, edit journal | Stage 1 probe | Stage 6 state migration |
| Object microscope | Identity, ownership, registrations, source metadata | Stage 2 commands/resources | Stage 4 UI/layout; Stage 5 queries; Stage 6 remote services |
| Editable lenses | Versioned documents, source anchors, typed targets | Stage 2 search excerpts | Stage 3 diagnostics/diffs; Stage 5 Org views |
| Safe history | Document revisions, operation identity, retention policy | Stage 2 document/config recovery | Stage 3 agent-change attribution |
| Interactive recovery | Conditions and restarts, task state, authorization | Stage 2 recovery choices, pending decisions | Stage 3 agent approvals; Stage 6 attention routing |
| Agent access | Command schemas, capabilities, sandboxed worlds | Stage 2 MCP adapter | Stage 3 agent loop; Stage 4 capture/input |
| Semantic recipes | Named commands, arguments/results, task executor | Stage 6 | — |
| Semantic clipboard/links | Reference resolver, typed targets, disclosure policy | Stage 4 plain clipboard | Stage 6 semantic transfer |
| Work contexts | Saved references, task supervisor, navigation | Stage 6 | — |
| Remote access | Locations, routes, endpoints, execution contexts, shared engine and protocol | Stage 2 remote project | Stage 3 remote tools and agents; Stage 6 remote services |

Persist documents and declared records, not a universal object heap. Compose
commands, not simulated UI interaction. Reattach tasks, do not replay their side
effects. Resolve references, do not turn them into bearer credentials. These rules
keep remote operation, live programming and the new interaction ideas compatible.

## 5. Validation and scope discipline

- Use end-to-end workflow acceptance cases plus focused contract tests, rather
  than matching package counts or generating a test for every removed feature.
- Measure the responsiveness budgets in REQUIREMENTS.md from the Stage 1 probe
  onwards, then under output floods, slow networks and agent workloads. CI
  holds the keystroke budget in instructions, with fuzzed key sequences
  (Stage 1, slice 7).
- Measure warm startup and a restart to a usable session (journals replayed,
  session restored) in wall time, not only instructions. Only past their
  budgets, weigh lazy packages (autoloads), a boot image (the editor's
  world after loading its Lisp, persisted) and a cache of compiled code
  against each other; deployments already start from snapshots. Reusing
  the editor's world first means separating what initialization defines
  from what it starts (tasks, as `vc`'s refresh) and from natives holding
  one world's state, without giving up replacing a runtime stuck in a
  native with one on a new thread.
- Kill and restart the application runtime as a routine test, not a disaster
  drill: windows, unsaved content and persistent tasks must survive it.
- Exercise dropped connections, stale replies, disk errors, stalled tasks, and
  crashes before relying on persistence or claims of safe recovery.
- Audit authentication, authorization and data disclosure before exposing remote
  evaluation or broad agent actions. SSH access alone is not an agent policy.
- Test selected Org semantics and round trips against fixtures/reference behavior;
  do not use an entire personal mail/notes archive as an unreviewed test corpus.
- Test lens edits against stale/overlapping ranges and asynchronously changing
  queries. Verify read-only projections cannot accidentally mutate sources.
- Exercise recipe replay after command changes, permission revocation and uncertain
  completion; prevent automatic replay of potentially completed effects and report
  partial outcomes explicitly.
- Verify history exclusions apply before recording, restoration checks revisions,
  and saved contexts/clipboard payloads do not smuggle credentials or execution.
- Check inspection, notifications and query updates remain bounded under load;
  pending decisions must remain discoverable even when updates are coalesced.
- Check licenses before incorporating reference implementations.
- Defer collaborative editing, universal object graphs, transparent task migration,
  automatic closure shipping, and universal transactional undo until concrete
  workflows demonstrate a need.

The first useful milestone is not “all of Doom rewritten.” It is a small live
workbench whose commands, objects and process model already behave coherently
across humans, agents, local execution and remote execution.
