# Protocol Models

Bounded TLA+ safety models (TLC 2.19 via `nixpkgs#tlaplus`) for Techne's two
core state machines, grounded in the Rust source by symbol name. Safety
properties only; no liveness or fairness properties are checked.

## Running

```sh
cd verify/models
nix shell nixpkgs#tlaplus --command tlc -cleanup -workers auto -config journal.cfg journal.tla
nix shell nixpkgs#tlaplus --command tlc -cleanup -workers auto -config retire_gen.cfg retire_gen.tla
nix shell nixpkgs#tlaplus --command tlc -cleanup -workers auto -config retire_gen_bug.cfg retire_gen.tla
```

## Results

| Config | Bounds | Result | States (generated / distinct) | Depth |
|---|---|---|---|---|
| `journal.cfg` | `MaxTx = 2`, `MaxCrashes = 1`, safety-only | Pass | 548 / 392 | 19 |
| `retire_gen.cfg` (`RetiredGlobalMode = "track"`) | `Modules = {1, 2}`, `Globals = {1, 2}`, `Codes = {"c1", "c2"}`, safety-only | Pass | 2,242,461 / 178,504 | 16 |
| `retire_gen_bug.cfg` (`RetiredGlobalMode = "leak"`) | `Modules = {1, 2}`, `Globals = {1, 2}`, `Codes = {"c1", "c2"}`, safety-only | Fail: `NoOrphanedGlobalForFreeModule` | 2,907 / 1,297 | 8 |

## Models

### `journal.tla` — Edit journal crash-consistency & `Fence` takeover

Grounded in:
- `crates/techne-text/src/journal.rs`: `Fence::revoke`, `Fence::hold`,
  `Lock::acquire`, `Journal::save_checked`, `Journal::clear_held`,
  `Journal::materialize_with`, `Journal::write_held`, `parse_journal_bytes`,
  `next_raw_record`.
- `crates/techne-text/src/document.rs`: `Document::open_with_journal`,
  `Document::apply`.
- `crates/techne-editor/src/host.rs`: `give_up_unless_answered`.

Bounded check (`journal.cfg`: `MaxTx = 2`, `MaxCrashes = 1`, single document,
safety-only invariants):
- `TypeOK`
- `SingleFenceHolder`
- `SingleUnfencedWriter`
- `NoWriteBehindTorn`
- `AckedTxsSurvive`
- `RecoveryIdempotent`
- `TornTailClearedAfterRecovery`
- `PriorValidRecordsIntact`
- `RecoveryMatchesW2Doc`

Modeled recovery behavior:
- `ParseAndReplay` keeps only `Record::Tx` entries in `unsaved`, matching the
  recovery loop in `Document::open_with_journal` (never `Record::Saving`).
- `CrashW1` can nondeterministically tear either an `"appending"` `Tx` write or
  a `"save_mark"` `Saving` write on a materialized journal file.

Assumptions & explicitly NOT modeled:
- Process crashes only (kernel page cache survives). `sync_data` power-loss
  durability is not modeled (append does not call `sync_data`; only
  `Journal::save_checked` does before replacing the target file).
- `has_tail` / `Journal::reset_with` path in `Journal::save_checked` (edits
  appended while encoding asynchronously).
- `Journal::record_saving_at` / `Journal::checkpoint` (async remote save path).
- `net_clean` / `base_text` recovery in `Document::open_with_journal`.
- Non-collision-free hashes (e.g. edit-then-undo producing the original hash).
- Full `stalled` writer behavior (after `FenceRevokeW1`, `w1` enters `"stalled"`
  and only `RefusedAppendAfterRevoke` is modeled; in-flight stalled writes or
  stalled `save_checked` attempts are not modeled).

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
