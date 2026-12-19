------------------------------- MODULE journal -------------------------------
(*
 * Protocol model of Techne's edit journal crash-consistency and Fence takeover.
 *
 * Grounded in:
 *   - crates/techne-text/src/journal.rs
 *       Fence::revoke, Fence::hold, Lock::acquire, Journal::save_checked,
 *       Journal::clear_held, Journal::materialize_with, Journal::write_held,
 *       parse_journal_bytes, next_raw_record.
 *   - crates/techne-text/src/document.rs
 *       Document::open_with_journal recovery loop,
 *       Document::apply write-before-commit.
 *   - crates/techne-editor/src/host.rs
 *       give_up_unless_answered calling Fence::revoke.
 *
 * Scope & assumptions (matching journal.rs):
 *   - Models process crashes (kernel page cache survives), not power loss.
 *   - write_privately (temp + fsync + renameat) is atomic on disk.
 *   - Hashes are modeled collision-free by the document transaction sequence.
 *   - Single document with up to MaxTx sequential transactions and MaxCrashes
 *     crashes; safety properties only (no liveness/fairness).
 *
 * Explicitly NOT modeled:
 *   - has_tail / Journal::reset_with path in save_checked (edits appended while
 *     encoding asynchronously).
 *   - Journal::record_saving_at / Journal::checkpoint (async remote save path).
 *   - net_clean / base_text recovery in open_with_journal.
 *   - sync_data power-loss durability (append does not call sync_data; only
 *     save_checked does before replacing the target file).
 *   - Non-collision-free hashes (e.g. edit-then-undo producing the original hash).
 *   - Full stalled writer behavior (after FenceRevokeW1, w1 enters "stalled"
 *     and only RefusedAppendAfterRevoke is modeled; in-flight stalled writes
 *     or stalled save_checked attempts are not modeled).
 *)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    MaxTx,       \* Maximum number of distinct transactions (e.g. 2)
    MaxCrashes   \* Maximum crash events to explore (e.g. 1)

Writers == {"w1", "w2"}
TxIds == 1..MaxTx

VARIABLES
    \* --- Disk state ---
    diskState,       \* Sequence of tx IDs persisted in the target file
    jExists,         \* TRUE iff the journal file currently exists on disk
    jBase,           \* Sequence of tx IDs corresponding to FileHeader.base_hash
    jRecords,        \* Valid prefix of records on disk: Seq([kind: {"Tx","Saving"}, ...])
    jTorn,           \* TRUE iff a torn/corrupt trailing record follows jRecords
    lockOwner,       \* "none" or w \in Writers (OS flock on .lock inode)

    \* --- Fence state (one Fence per writer runtime) ---
    fenceRevoked,    \* [Writers -> BOOLEAN]
    fenceHeld,       \* [Writers -> BOOLEAN] (represents MutexGuard from Fence::hold)

    \* --- Per-writer runtime state ---
    wState,          \* [Writers -> {"idle","active","stalled","crashed","taken_over"}]
    wPc,             \* Program counter within an in-flight journal operation
    wPoisoned,       \* [Writers -> BOOLEAN] (Journal.poisoned)
    wPendingTx,      \* [Writers -> 0..MaxTx] (tx being appended or awaiting commit)
    wSavingState,    \* [Writers -> Seq(TxIds)] (target snapshot during save_checked)
    wDocState,       \* [Writers -> Seq(TxIds)] (in-memory document text)
    wHasFile,        \* [Writers -> BOOLEAN] (Journal.file.is_some())
    wReplayed,       \* [Writers -> BOOLEAN] (TRUE after recovery replay completes)

    \* --- Global verification history ---
    nextTx,          \* Next transaction ID to issue
    ackedTxs,        \* Set of tx IDs whose Document::apply returned Ok
    crashes,         \* Number of crashes so far
    takeoverDone     \* TRUE once w1's fence has been revoked and w2 has acquired the lock

vars == <<
    diskState, jExists, jBase, jRecords, jTorn, lockOwner,
    fenceRevoked, fenceHeld,
    wState, wPc, wPoisoned, wPendingTx, wSavingState, wDocState, wHasFile, wReplayed,
    nextTx, ackedTxs, crashes, takeoverDone
>>

\* ---------------------------------------------------------------------------
\* Helpers matching journal.rs and document.rs
\* ---------------------------------------------------------------------------

TxRec(t) == [kind |-> "Tx", tx |-> t]
SavingRec(s) == [kind |-> "Saving", state |-> s]

\* Extract the transaction IDs from a record sequence.
RECURSIVE TxList(_)
TxList(recs) ==
    IF recs = <<>> THEN <<>>
    ELSE IF Head(recs).kind = "Tx"
         THEN <<Head(recs).tx>> \o TxList(Tail(recs))
         ELSE TxList(Tail(recs))

\* Keep only Record::Tx entries from a record sequence (matching open_with_journal).
RECURSIVE TxRecs(_)
TxRecs(recs) ==
    IF recs = <<>> THEN <<>>
    ELSE IF Head(recs).kind = "Tx"
         THEN <<Head(recs)>> \o TxRecs(Tail(recs))
         ELSE TxRecs(Tail(recs))

\* Last index i in recs where recs[i] is Saving{state = target}, or 0 if none.
\* Matches open_with_journal (`rposition`).
RECURSIVE LastSavingMatch(_, _, _)
LastSavingMatch(recs, target, idx) ==
    IF idx = 0 THEN 0
    ELSE IF recs[idx].kind = "Saving" /\ recs[idx].state = target
         THEN idx
         ELSE LastSavingMatch(recs, target, idx - 1)

\* Replay parsed journal (base, recs, torn) against target file disk.
\* Matches Document::open_with_journal. Returns [ok, base, unsaved, doc, torn].
\* Note: unsaved keeps only Record::Tx entries, never Record::Saving markers.
ParseAndReplay(exists, base, recs, torn, disk) ==
    IF ~exists THEN
        [ok |-> TRUE, base |-> disk, unsaved |-> <<>>, doc |-> disk, torn |-> FALSE]
    ELSE
        LET matchIdx == LastSavingMatch(recs, disk, Len(recs)) IN
        IF matchIdx > 0 THEN
            LET tail == SubSeq(recs, matchIdx + 1, Len(recs))
                txs  == TxList(tail)
            IN [ok |-> TRUE, base |-> disk, unsaved |-> TxRecs(tail), doc |-> disk \o txs, torn |-> torn]
        ELSE IF base = disk THEN
            LET txs == TxList(recs)
            IN [ok |-> TRUE, base |-> disk, unsaved |-> TxRecs(recs), doc |-> disk \o txs, torn |-> torn]
        ELSE IF TxList(recs) = <<>> THEN
            [ok |-> TRUE, base |-> disk, unsaved |-> <<>>, doc |-> disk, torn |-> torn]
        ELSE
            \* OpenError::JournalMismatch
            [ok |-> FALSE, base |-> base, unsaved |-> <<>>, doc |-> disk, torn |-> torn]

\* Canonical state of the journal on disk (excluding torn bytes, which parser drops).
RecoveredView == ParseAndReplay(jExists, jBase, jRecords, jTorn, diskState)

\* Helper: set of tx IDs present in a sequence.
SeqSet(s) == { s[i] : i \in 1..Len(s) }

\* ---------------------------------------------------------------------------
\* Initial state: w1 holds the OS lock and an active lazy journal on empty doc
\* ---------------------------------------------------------------------------

Init ==
    /\ diskState    = <<>>
    /\ jExists      = FALSE
    /\ jBase        = <<>>
    /\ jRecords     = <<>>
    /\ jTorn        = FALSE
    /\ lockOwner    = "w1"
    /\ fenceRevoked = [w \in Writers |-> FALSE]
    /\ fenceHeld    = [w \in Writers |-> FALSE]
    /\ wState       = [w \in Writers |-> IF w = "w1" THEN "active" ELSE "idle"]
    /\ wPc          = [w \in Writers |-> "ready"]
    /\ wPoisoned    = [w \in Writers |-> FALSE]
    /\ wPendingTx   = [w \in Writers |-> 0]
    /\ wSavingState = [w \in Writers |-> <<>>]
    /\ wDocState    = [w \in Writers |-> <<>>]
    /\ wHasFile     = [w \in Writers |-> FALSE]
    /\ wReplayed    = [w \in Writers |-> (w = "w1")]
    /\ nextTx       = 1
    /\ ackedTxs     = {}
    /\ crashes      = 0
    /\ takeoverDone = FALSE

\* ---------------------------------------------------------------------------
\* Actions: Append transaction (Document::apply + Journal::append)
\* ---------------------------------------------------------------------------

\* Enter Fence::hold() for an append (Journal::append_using).
\* Note: even a stalled/revoked writer may attempt this; Fence::hold fails if revoked.
StartAppend(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "ready"
    /\ ~wPoisoned[w]
    /\ nextTx <= MaxTx
    /\ ~fenceRevoked[w]
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = TRUE]
    /\ wPc' = [wPc EXCEPT ![w] = "appending"]
    /\ wPendingTx' = [wPendingTx EXCEPT ![w] = nextTx]
    /\ nextTx' = nextTx + 1
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, wState, wPoisoned, wSavingState, wDocState,
                   wHasFile, wReplayed, ackedTxs, crashes, takeoverDone>>

\* Attempt append when fence has already been revoked: refused (Err).
\* Matches Fence::hold returning an error after Fence::revoke.
RefusedAppendAfterRevoke(w) ==
    /\ wState[w] \in {"active", "stalled"}
    /\ wPc[w] = "ready"
    /\ fenceRevoked[w]
    /\ UNCHANGED vars

\* write_all writes a partial (torn) trailing record onto the journal file
\* (only happens on an already-materialized file; materialize_with is atomic).
PartialWriteAppend(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "appending"
    /\ wHasFile[w]
    /\ jExists
    /\ ~jTorn
    /\ jTorn' = TRUE
    /\ wPc' = [wPc EXCEPT ![w] = "append_failed"]
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPoisoned, wPendingTx,
                   wSavingState, wDocState, wHasFile, wReplayed,
                   nextTx, ackedTxs, crashes, takeoverDone>>

\* write_held calls file.set_len(self.len) successfully after partial write (Journal::write_held).
RollbackPartialOk(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "append_failed"
    /\ jTorn' = FALSE
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ wPendingTx' = [wPendingTx EXCEPT ![w] = 0]
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords, lockOwner,
                   fenceRevoked, wState, wPoisoned, wSavingState, wDocState,
                   wHasFile, wReplayed, nextTx, ackedTxs, crashes, takeoverDone>>

\* write_held fails file.set_len(self.len) and poisons the journal (Journal::write_held).
RollbackPartialPoison(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "append_failed"
    /\ wPoisoned' = [wPoisoned EXCEPT ![w] = TRUE]
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ wPendingTx' = [wPendingTx EXCEPT ![w] = 0]
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, wState, wSavingState, wDocState,
                   wHasFile, wReplayed, nextTx, ackedTxs, crashes, takeoverDone>>

\* write_all finishes (or materialize_with publishes atomically); drops fence.hold()
\* before Document::commit (Document::apply).
CompleteWriteAppend(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "appending"
    /\ ~wPoisoned[w]
    /\ LET rec == TxRec(wPendingTx[w]) IN
       IF ~wHasFile[w] THEN
           \* Journal::materialize_with: atomic temp + rename
           /\ jExists' = TRUE
           /\ jBase' = wDocState[w]
           /\ jRecords' = <<rec>>
           /\ jTorn' = FALSE
           /\ wHasFile' = [wHasFile EXCEPT ![w] = TRUE]
       ELSE
           \* write_held append behind existing valid records
           /\ jExists' = jExists
           /\ jBase' = jBase
           /\ jRecords' = Append(jRecords, rec)
           /\ jTorn' = jTorn
           /\ wHasFile' = wHasFile
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wPc' = [wPc EXCEPT ![w] = "commit_pending"]
    /\ UNCHANGED <<diskState, lockOwner, fenceRevoked, wState, wPoisoned,
                   wPendingTx, wSavingState, wDocState, wReplayed,
                   nextTx, ackedTxs, crashes, takeoverDone>>

\* Document::commit updates memory and acknowledges the transaction to caller.
CommitAck(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "commit_pending"
    /\ wDocState' = [wDocState EXCEPT ![w] = Append(@, wPendingTx[w])]
    /\ ackedTxs' = ackedTxs \cup {wPendingTx[w]}
    /\ wPendingTx' = [wPendingTx EXCEPT ![w] = 0]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPoisoned, wSavingState,
                   wHasFile, wReplayed, nextTx, crashes, takeoverDone>>

\* ---------------------------------------------------------------------------
\* Actions: Save (Journal::save_checked, non-tail path)
\* ---------------------------------------------------------------------------

StartSave(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "ready"
    /\ ~wPoisoned[w]
    /\ ~fenceRevoked[w]
    /\ wDocState[w] # diskState
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = TRUE]
    /\ wSavingState' = [wSavingState EXCEPT ![w] = wDocState[w]]
    /\ wPc' = [wPc EXCEPT ![w] = "save_mark"]
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, wState, wPoisoned, wPendingTx, wDocState,
                   wHasFile, wReplayed, nextTx, ackedTxs, crashes, takeoverDone>>

\* Record Saving { hash } and sync_data() before replacing target file.
WriteSavingMarker(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "save_mark"
    /\ IF wHasFile[w] THEN
           /\ jRecords' = Append(jRecords, SavingRec(wSavingState[w]))
           /\ wPc' = [wPc EXCEPT ![w] = "save_write"]
       ELSE
           \* Lazy journal has no file on disk: write target directly (Journal::save_checked)
           /\ jRecords' = jRecords
           /\ wPc' = [wPc EXCEPT ![w] = "save_write"]
    /\ UNCHANGED <<diskState, jExists, jBase, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPoisoned, wPendingTx,
                   wSavingState, wDocState, wHasFile, wReplayed,
                   nextTx, ackedTxs, crashes, takeoverDone>>

\* Atomic write_atomically_in_dir replaces target file on disk.
WriteTargetFile(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "save_write"
    /\ diskState' = wSavingState[w]
    /\ wPc' = [wPc EXCEPT ![w] = "save_clear"]
    /\ UNCHANGED <<jExists, jBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPoisoned, wPendingTx,
                   wSavingState, wDocState, wHasFile, wReplayed,
                   nextTx, ackedTxs, crashes, takeoverDone>>

\* Journal::clear_held removes journal file and releases fence.hold().
FinishSaveClear(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "save_clear"
    /\ IF wHasFile[w] THEN
           /\ jExists' = FALSE
           /\ jBase' = wSavingState[w]
           /\ jRecords' = <<>>
           /\ jTorn' = FALSE
           /\ wHasFile' = [wHasFile EXCEPT ![w] = FALSE]
       ELSE
           /\ jExists' = jExists
           /\ jBase' = wSavingState[w]
           /\ jRecords' = jRecords
           /\ jTorn' = jTorn
           /\ wHasFile' = wHasFile
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wSavingState' = [wSavingState EXCEPT ![w] = <<>>]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ UNCHANGED <<diskState, lockOwner, fenceRevoked, wState, wPoisoned,
                   wPendingTx, wDocState, wReplayed, nextTx, ackedTxs,
                   crashes, takeoverDone>>

\* ---------------------------------------------------------------------------
\* Actions: Fence revocation, crash, and writer takeover/recovery
\* ---------------------------------------------------------------------------

\* host::give_up_unless_answered -> Fence::revoke:
\* Revoke w1's fence. Blocks while fenceHeld["w1"] is TRUE (MutexGuard held).
\* Sets revoked = TRUE and clears locks (releasing OS flock).
FenceRevokeW1 ==
    /\ wState["w1"] \in {"active", "stalled"}
    /\ ~fenceRevoked["w1"]
    /\ ~fenceHeld["w1"]
    /\ fenceRevoked' = [fenceRevoked EXCEPT !["w1"] = TRUE]
    /\ lockOwner' = IF lockOwner = "w1" THEN "none" ELSE lockOwner
    /\ wState' = [wState EXCEPT !["w1"] = "stalled"]
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords, jTorn,
                   fenceHeld, wPc, wPoisoned, wPendingTx, wSavingState,
                   wDocState, wHasFile, wReplayed, nextTx, ackedTxs,
                   crashes, takeoverDone>>

\* Process crash: w1 dies at any step. If it was mid-append of a Tx or Saving
\* record on a materialized file, the kernel may have persisted a partial (torn)
\* trailing write. Process death releases OS flock.
CrashW1 ==
    /\ wState["w1"] = "active"
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ IF (wPc["w1"] \in {"appending", "save_mark"} /\ wHasFile["w1"] /\ jExists)
       THEN jTorn' \in {jTorn, TRUE}
       ELSE jTorn' = jTorn
    /\ lockOwner' = IF lockOwner = "w1" THEN "none" ELSE lockOwner
    /\ fenceHeld' = [fenceHeld EXCEPT !["w1"] = FALSE]
    /\ wState' = [wState EXCEPT !["w1"] = "crashed"]
    /\ UNCHANGED <<diskState, jExists, jBase, jRecords,
                   fenceRevoked, wPc, wPoisoned, wPendingTx, wSavingState,
                   wDocState, wHasFile, wReplayed, nextTx, ackedTxs,
                   takeoverDone>>

\* Replacement writer w2 acquires lock (Lock::acquire), reads & replays
\* journal (Document::open_with_journal), and atomically rewrites/removes journal
\* via Journal::open_lazy.
RecoverOpenW2 ==
    /\ wState["w2"] = "idle"
    /\ lockOwner = "none"
    /\ LET r == ParseAndReplay(jExists, jBase, jRecords, jTorn, diskState) IN
       /\ r.ok
       /\ lockOwner' = "w2"
       /\ takeoverDone' = TRUE
       /\ wState' = [wState EXCEPT !["w2"] = "active"]
       /\ wReplayed' = [wReplayed EXCEPT !["w2"] = TRUE]
       /\ wDocState' = [wDocState EXCEPT !["w2"] = r.doc]
       /\ jBase' = r.base
       /\ jRecords' = r.unsaved
       /\ jTorn' = FALSE
       /\ IF r.unsaved = <<>> THEN
              /\ jExists' = FALSE
              /\ wHasFile' = [wHasFile EXCEPT !["w2"] = FALSE]
          ELSE
              /\ jExists' = TRUE
              /\ wHasFile' = [wHasFile EXCEPT !["w2"] = TRUE]
    /\ UNCHANGED <<diskState, fenceRevoked, fenceHeld, wPc, wPoisoned,
                   wPendingTx, wSavingState, nextTx, ackedTxs, crashes>>

\* Terminal stuttering step once w2 has finished all txs or fail-closed poisoned.
Done ==
    /\ wState["w2"] = "active"
    /\ wPc["w2"] = "ready"
    /\ (wPoisoned["w2"] \/ (nextTx > MaxTx /\ wDocState["w2"] = diskState))
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Writers :
           \/ StartAppend(w)
           \/ RefusedAppendAfterRevoke(w)
           \/ PartialWriteAppend(w)
           \/ RollbackPartialOk(w)
           \/ RollbackPartialPoison(w)
           \/ CompleteWriteAppend(w)
           \/ CommitAck(w)
           \/ StartSave(w)
           \/ WriteSavingMarker(w)
           \/ WriteTargetFile(w)
           \/ FinishSaveClear(w)
    \/ FenceRevokeW1
    \/ CrashW1
    \/ RecoverOpenW2
    \/ Done

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ jExists \in BOOLEAN
    /\ jTorn \in BOOLEAN
    /\ lockOwner \in Writers \cup {"none"}
    /\ nextTx \in 1..(MaxTx + 1)
    /\ crashes \in 0..MaxCrashes
    /\ takeoverDone \in BOOLEAN
    /\ ackedTxs \subseteq TxIds

\* At most one writer may simultaneously hold an active fence guard.
SingleFenceHolder ==
    Cardinality({ w \in Writers : fenceHeld[w] }) <= 1

\* No two unfenced writers simultaneously have write access (hold fence while
\* another holds lock or is unfenced active after takeover).
SingleUnfencedWriter ==
    /\ (takeoverDone => (fenceRevoked["w1"] \/ wState["w1"] = "crashed"))
    /\ ~(fenceHeld["w1"] /\ lockOwner = "w2")
    /\ ~(fenceHeld["w2"] /\ lockOwner = "w1")

\* An active non-poisoned writer with a pending valid append never sits behind a torn tail.
NoWriteBehindTorn ==
    \A w \in Writers :
        (wState[w] = "active" /\ wPc[w] = "appending" /\ ~wPoisoned[w]) => ~jTorn

\* Every acknowledged transaction must survive in the recovered view of disk + journal,
\* regardless of crashes, partial writes, or fence revocation.
AckedTxsSurvive ==
    LET r == RecoveredView IN
    /\ r.ok
    /\ ackedTxs \subseteq SeqSet(r.doc)

\* Re-parsing the journal produced by recovery is idempotent and has torn = FALSE.
RecoveryIdempotent ==
    LET r1 == RecoveredView IN
    r1.ok =>
        LET r2 == ParseAndReplay(r1.unsaved # <<>>, r1.base, r1.unsaved, FALSE, diskState) IN
        /\ r2.ok
        /\ r2.base = r1.base
        /\ r2.unsaved = r1.unsaved
        /\ r2.doc = r1.doc
        /\ ~r2.torn

\* Once w2 has recovered/taken over and is ready, no torn tail remains on disk
\* (unless w2 itself is currently rolling back a failed partial write).
TornTailClearedAfterRecovery ==
    (wState["w2"] = "active" /\ wPc["w2"] = "ready" /\ ~wPoisoned["w2"]) => ~jTorn

\* A journal write completed before a torn tail stays intact in RecoveredView.
PriorValidRecordsIntact ==
    LET r == RecoveredView IN
    /\ r.ok
    /\ (jExists /\ jBase = diskState) =>
           TxList(r.unsaved) = TxList(jRecords)

\* While a journal has not been saved past, its base + valid tx list matches
\* every acknowledged tx (no silent drop of an acked tx on save or crash).
RecoveryMatchesW2Doc ==
    wReplayed["w2"] /\ wPc["w2"] = "ready" /\ ~wPoisoned["w2"] =>
        ackedTxs \subseteq SeqSet(wDocState["w2"])

=============================================================================
