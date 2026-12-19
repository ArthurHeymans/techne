# Protocol Models

Bounded TLA+ safety models (TLC 2.19 via `nixpkgs#tlaplus`) for Techne's two
core state machines, grounded in the Rust source by symbol name. Safety
properties only; no liveness or fairness properties are checked.

## Running

```sh
cd verify/models
nix shell nixpkgs#tlaplus --command tlc -cleanup -workers auto -config journal.cfg journal.tla
nix shell nixpkgs#tlaplus --command tlc -cleanup -workers auto -config journal_extended.cfg journal.tla
nix shell nixpkgs#tlaplus --command tlc -cleanup -workers auto -config retire_gen.cfg retire_gen.tla
nix shell nixpkgs#tlaplus --command tlc -cleanup -workers auto -config retire_gen_bug.cfg retire_gen.tla
```

The `tlc` job in `.github/workflows/ci.yml` runs all four configs, asserting exit 12 and the `NoOrphanedGlobalForFreeModule` violation for `retire_gen_bug.cfg`.

## Results

| Config | Bounds | Result | States (generated / distinct) | Depth | Time |
|---|---|---|---|---|---|
| `journal.cfg` | `MaxTx = 2`, `MaxCrashes = 1`, base path (`MaxExtChanges = 0`, `MaxRemoteFails = 0`, extended flags `FALSE`), safety-only | Pass | 629 / 419 | 19 | 2s |
| `journal_extended.cfg` | `MaxTx = 2`, `MaxCrashes = 1`, `MaxExtChanges = 1`, `MaxRemoteFails = 1`, `ModelTailSave`, `ModelRemoteSave`, `ModelNetClean`, `AllowUndoSameText`, `AllowNoMetaBase` all `TRUE`, safety-only | Pass | 1,468,838 / 591,522 | 24 | 10s |
| `retire_gen.cfg` (`RetiredGlobalMode = "track"`) | `Modules = {1, 2}`, `Globals = {1, 2}`, `Codes = {"c1", "c2"}`, safety-only | Pass | 2,242,461 / 178,504 | 16 | 7s |
| `retire_gen_bug.cfg` (`RetiredGlobalMode = "leak"`) | `Modules = {1, 2}`, `Globals = {1, 2}`, `Codes = {"c1", "c2"}`, safety-only | Fail: `NoOrphanedGlobalForFreeModule` | 2,721 / 1,275 | 7 | 0s |

## Models

### `journal.tla` — Edit journal crash-consistency & `Fence` takeover

Grounded in:
- `crates/techne-text/src/journal.rs`: `Fence::revoke`, `Fence::hold`,
  `Lock::acquire`, `Journal::save_checked` (non-tail and `has_tail` /
  `reset_with`), `Journal::record_saving_at`, `Journal::checkpoint`,
  `Journal::clear_held`, `Journal::reset_with`, `Journal::materialize_with`,
  `Journal::write_held`, `split_at_revision`, `parse_journal_bytes`,
  `next_raw_record`.
- `crates/techne-text/src/document.rs`: `Document::open_with_journal`
  (including `net_clean` / `base_text` recovery), `Document::apply`,
  `Document::save_encoded_at`, `Document::begin_save_encoded`,
  `Document::end_save_with_hash`, `replay_on_base`.
- `crates/techne-editor/src/host.rs`: `give_up_unless_answered`.

Bounded configs (`journal.cfg` for the fast base path; `journal_extended.cfg`
with all extended paths enabled; safety-only invariants):
- `TypeOK`
- `SingleFenceHolder`
- `SingleUnfencedWriter`
- `NoWriteBehindTorn`
- `NeverBadJournal`
- `AckedTxsSurvive`
- `RecoveryIdempotent`
- `TornTailClearedAfterRecovery`
- `PriorValidRecordsIntact`
- `RecoveryMatchesW2Doc`
- `NetCleanFailClosed`
- `NoInternalError`

Modeled behavior:
- `ParseAndReplay` keeps only `Record::Tx` entries in `unsaved`, matching the
  recovery loop in `Document::open_with_journal` (never `Record::Saving`).
- `CrashW1` can nondeterministically tear either an `"appending"` `Tx` write or
  a non-tail `"save_mark"` `Saving` write on a materialized journal file.
- `journal_extended.cfg` additionally exercises:
  - `has_tail` / `Journal::reset_with` in `Journal::save_checked`
    (`ModelTailSave`),
  - `Journal::record_saving_at` / `Journal::checkpoint` async remote save with
    up to `MaxRemoteFails` aborted saves leaving stale `Saving` markers
    (`ModelRemoteSave`),
  - `net_clean` / `Meta::base_text` recovery and up to `MaxExtChanges` external
    file overwrites (`ModelNetClean`),
  - equal-text edits across different histories such as edit-then-undo
    (`AllowUndoSameText`),
  - journals lacking `Meta::base_text` (`AllowNoMetaBase`).
- `MaxRemoteFails` is required because `begin_save_encoded` permits repeated
  remote saves at `revision == self.saved`; without bounding failed remote
  saves, `RemoteBeginSave` + `RemoteSaveFail` appends `Record::Saving`
  markers unboundedly (the same happens in real Rust on repeated failed remote
  saves until a save succeeds and `checkpoint` compacts the journal).
- When `ModelRemoteSave` and `ModelNetClean` are both enabled, `Done` also
  allows termination if `w2` has an unwritten remote save whose CAS base no
  longer matches `diskState` and `remoteFails = MaxRemoteFails`, keeping TLC
  deadlock checking enabled for all other states.

Assumptions & explicitly NOT modeled:
- Process crashes only (kernel page cache survives). `sync_data` power-loss
  durability is not modeled (append does not call `sync_data`; only
  `Journal::save_checked` and `Journal::record_saving_at` do before replacing
  the target file).
- Hash collisions between distinct byte strings (blake3).
- Full `stalled` writer behavior (after `FenceRevokeW1`, `w1` enters `"stalled"`
  and only `RefusedAppendAfterRevoke` is modeled; in-flight stalled writes or
  stalled `save_checked` attempts are not modeled).
- Multiple simultaneous pending remote saves (one slot per writer; failed saves
  leave their `Saving` marker behind so a later save can overlap it).
- Non-UTF-8 files, symlinks, ACLs, relocation, or codecs.

### `retire_gen.tla` — Package generation retirement & GC reachability

Grounded in:
- `runtime/TECHNE-VM.md` (package generation retirement section).
- `crates/techne-vm/src/vm.rs`: `VmRoots::retained`, `VmRoots::reclaim`,
  `Vm::new_module`, `Vm::new_global`, `Vm::define_var`, `Vm::global_var`,
  `Vm::retire_generation`, `Vm::retire_module`, `Vm::release_dead_modules`,
  `Vm::collect_with`, `Vm::add_code`.
- `crates/techne-vm/src/heap.rs`: `Heap::remark`.

`Vm::dead_modules` is populated by `VmRoots::reclaim` and drained synchronously
by `Vm::release_dead_modules` inside `Vm::collect_with`, so it is not modeled
as cross-operation state. Active retired modules are represented directly by
`DOMAIN retiredMap`. Global values may change after allocation via `SetGlobal`.

Bounded check (`Modules = {1, 2}`, `Globals = {1, 2}`, `Codes = {"c1", "c2"}`,
safety-only invariants):
- `TypeOK`
- `LiveCodePreservesUsedModules`
- `LiveImportPreservesTarget`
- `PinnedModuleNeverFreed`
- `MarkPreservesReachableModules` (independent transitive closure over
  `RootNodes` and `GraphEdges` built from global values via `gOwner`, `cUses`,
  `mImports`, `pinned`, and the ephemeron edge — does not call `StepMark` or
  `MarkResult`)
- `FreeGlobalsUnowned`
- `UnrootedGlobalIsRetired`
- `RetiredSetConsistent`
- `NoOrphanedGlobalForFreeModule`
- `UnreferencedRetiredReclaimable` (`retire_gen.cfg`)

Modes (`RetiredGlobalMode`):
- `"track"` (`retire_gen.cfg`, post-fix `Vm::new_global`): allocating a global
  on a retired module sets `global_rooted = FALSE` and adds the global to
  `retiredMap[m]`. All invariants pass.
- `"leak"` (`retire_gen_bug.cfg`, pre-fix bug): allocating a global on a
  pinned retired module leaves `global_rooted = TRUE` and omits it from
  `retiredMap[m]`. Violates `NoOrphanedGlobalForFreeModule` in 8 states once the
  module unpins and is reclaimed into `free_modules`.
- `"forbid"` (optional / legacy): forbids `Vm::new_global` on retired modules.
