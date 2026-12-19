------------------------------- MODULE journal -------------------------------
(*
 * Protocol model of Techne's edit journal crash-consistency and Fence takeover.
 *
 * Grounded in:
 *   - crates/techne-text/src/journal.rs
 *       Fence::revoke, Fence::hold, Lock::acquire, Journal::save_checked
 *       (both non-tail and has_tail / reset_with paths),
 *       Journal::record_saving_at, Journal::checkpoint, Journal::clear_held,
 *       Journal::reset_with, Journal::materialize_with, Journal::write_held,
 *       split_at_revision, parse_journal_bytes, next_raw_record.
 *   - crates/techne-text/src/document.rs
 *       Document::open_with_journal (including net_clean / base_text recovery),
 *       Document::apply, Document::save_encoded_at, Document::begin_save_encoded,
 *       Document::end_save_with_hash, replay_on_base.
 *   - crates/techne-editor/src/host.rs
 *       give_up_unless_answered calling Fence::revoke.
 *
 * Scope & assumptions (matching journal.rs):
 *   - Models process crashes (kernel page cache survives), not power loss.
 *   - write_privately (temp + fsync + renameat) is atomic on disk.
 *   - Single document with up to MaxTx sequential transactions and MaxCrashes
 *     crashes; safety properties only (no liveness/fairness).
 *   - Feature constants control extended paths so journal.cfg stays fast:
 *       ModelTailSave     - has_tail / Journal::reset_with in save_checked
 *       ModelRemoteSave   - record_saving_at + async write + checkpoint
 *       ModelNetClean     - net_clean / base_text recovery + external changes
 *       AllowUndoSameText - edits may return to a prior text (equal-text,
 *                           different-history, e.g. edit-then-undo)
 *       AllowNoMetaBase   - journal may lack Meta::base_text (v1/v2 or >4 MiB)
 *       MaxExtChanges     - upper bound on external file overwrites
 *       MaxRemoteFails    - upper bound on failed remote saves (prevents
 *                           unbounded Saving-marker append loops)
 *
 * Explicitly NOT modeled:
 *   - sync_data power-loss durability (append does not call sync_data; only
 *     save_checked and record_saving_at do before replacing the target file).
 *   - Hash collisions between distinct byte strings (blake3). Equal text from
 *     different histories (edit-then-undo) IS modeled when AllowUndoSameText
 *     is TRUE.
 *   - Full stalled writer behavior (after FenceRevokeW1, w1 enters "stalled"
 *     and only RefusedAppendAfterRevoke is modeled; in-flight stalled writes
 *     or stalled save_checked attempts are not modeled).
 *   - Multiple simultaneous pending remote saves (one slot per writer; failed
 *     saves leave their Saving marker behind so a later save can overlap it).
 *   - Non-UTF-8 files, symlinks, ACLs, relocation, or codecs.
 *)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    MaxTx,              \* Maximum number of distinct transactions (e.g. 2)
    MaxCrashes,         \* Maximum crash events to explore (e.g. 1)
    MaxExtChanges,      \* Maximum external file overwrites (0 or 1)
    MaxRemoteFails,     \* Maximum failed remote saves (0 or 1)
    ModelTailSave,      \* TRUE to enable has_tail / reset_with in save_checked
    ModelRemoteSave,    \* TRUE to enable record_saving_at + checkpoint
    ModelNetClean,      \* TRUE to enable net_clean / base_text recovery branch
    AllowUndoSameText,  \* TRUE to allow edit returning to prior text (e.g. undo)
    AllowNoMetaBase     \* TRUE to explore journals with Meta::base_text = None

Writers == {"w1", "w2"}
TxIds == 1..MaxTx
Texts == {"A", "B", "C"}
NoMeta == "none"
MetaVals == Texts \cup {NoMeta}

VARIABLES
    \* --- Disk state ---
    diskState,       \* Text in Texts persisted in the target file
    jExists,         \* TRUE iff the journal file currently exists on disk
    jBaseRev,        \* FileHeader.base_revision (also Journal.base_revision)
    jBaseHash,       \* FileHeader.base_hash (also Journal.base_hash)
    jMetaBase,       \* Meta.base_text (Texts or "none", also Journal.meta.base_text)
    jRecords,        \* Valid prefix of records on disk: Seq([kind: {"Tx","Saving"}, ...])
    jTorn,           \* TRUE iff a torn/corrupt trailing record follows jRecords
    lockOwner,       \* "none" or w \in Writers (OS flock on .lock inode)

    \* --- Fence state (one Fence per writer runtime) ---
    fenceRevoked,    \* [Writers -> BOOLEAN]
    fenceHeld,       \* [Writers -> BOOLEAN] (represents MutexGuard from Fence::hold)

    \* --- Per-writer runtime state ---
    wState,          \* [Writers -> {"idle","active","stalled","crashed"}]
    wPc,             \* Program counter within an in-flight journal operation
    wPoisoned,       \* [Writers -> BOOLEAN] (Journal.poisoned)
    wPendingTx,      \* [Writers -> 0..MaxTx] (tx being appended or awaiting commit)
    wPendingTo,      \* [Writers -> Texts] (target text of pending tx)
    wSaveRev,        \* [Writers -> Nat] (target revision during save_checked)
    wSaveText,       \* [Writers -> Texts] (target text during save_checked)
    wSaveHasTail,    \* [Writers -> BOOLEAN] (has_tail flag for save_checked)
    wSaveTail,       \* [Writers -> Seq(Records)] (found.records[split..] held across write)
    wRemoteSave,     \* [Writers -> [active: BOOLEAN, rev: Nat, hash: Texts, base: Texts, written: BOOLEAN]]
    wExpectedDisk,   \* [Writers -> Texts] (Storage.disk_hash for IfUnchanged checks)
    wFirst,          \* [Writers -> Nat] (Document.first)
    wSavedRev,       \* [Writers -> Nat] (Document.saved)
    wBaseText,       \* [Writers -> Texts] (text at wFirst[w])
    wHistory,        \* [Writers -> Seq(Texts)] (text after each committed entry since wFirst)
    wDocText,        \* [Writers -> Texts] (in-memory document text at head)
    wHasFile,        \* [Writers -> BOOLEAN] (Journal.file.is_some())
    wReplayed,       \* [Writers -> BOOLEAN] (TRUE after recovery replay completes)
    wMetaEnabled,    \* [Writers -> BOOLEAN] (whether writer stores Meta::base_text)

    \* --- Global verification history ---
    nextTx,          \* Next transaction ID to issue
    ackedTxs,        \* Set of tx IDs whose Document::apply returned Ok
    expectedText,    \* Logical text of last committed (or recovered) state
    pendingWriteText,\* Logical text of last CompleteWriteAppend (before CommitAck)
    crashes,         \* Number of crashes so far
    extChanges,      \* Number of external target overwrites so far
    remoteFails,     \* Number of failed remote saves so far
    extChanged,      \* TRUE once an external overwrite (or stale post-takeover write) changed disk
    takeoverDone,    \* TRUE once w1's fence has been revoked and w2 has acquired the lock
    bugFlag          \* "none" or name of an unexpected internal error path hit

vars == <<
    diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
    fenceRevoked, fenceHeld,
    wState, wPc, wPoisoned, wPendingTx, wPendingTo,
    wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
    wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
    nextTx, ackedTxs, expectedText, pendingWriteText,
    crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag
>>

\* ---------------------------------------------------------------------------
\* Helpers matching journal.rs and document.rs
\* ---------------------------------------------------------------------------

TxRec(id, baseRev, fromText, toText) ==
    [kind |-> "Tx", tx |-> id, baseRev |-> baseRev, from |-> fromText, to |-> toText]

SavingRec(h) == [kind |-> "Saving", hash |-> h]

IdleRemoteSave == [active |-> FALSE, rev |-> 0, hash |-> "A", base |-> "A", written |-> FALSE]

\* Current head revision of writer w (Document::revision).
WRev(w) == wFirst[w] + Len(wHistory[w])

\* Text at revision r for writer w (Document::text_at).
TextAt(w, r) ==
    IF r = wFirst[w] THEN wBaseText[w]
    ELSE wHistory[w][r - wFirst[w]]

\* Candidate next texts for a transaction from curText.
NextTexts(curText, txId) ==
    IF AllowUndoSameText
    THEN { t \in Texts : t # curText }
    ELSE \* Collision-free progression for the fast base model (A -> B -> C).
         IF curText = "A" THEN {"B"}
         ELSE IF curText = "B" THEN {"C"}
         ELSE { t \in Texts : t # curText }

\* Count Record::Tx entries in a record sequence (document.rs: count_tx).
RECURSIVE CountTx(_)
CountTx(recs) ==
    IF recs = <<>> THEN 0
    ELSE (IF Head(recs).kind = "Tx" THEN 1 ELSE 0) + CountTx(Tail(recs))

\* Extract the transaction IDs from a record sequence.
RECURSIVE TxList(_)
TxList(recs) ==
    IF recs = <<>> THEN <<>>
    ELSE IF Head(recs).kind = "Tx"
         THEN <<Head(recs).tx>> \o TxList(Tail(recs))
         ELSE TxList(Tail(recs))

\* Keep only Record::Tx entries from a record sequence (open_with_journal).
RECURSIVE TxRecs(_)
TxRecs(recs) ==
    IF recs = <<>> THEN <<>>
    ELSE IF Head(recs).kind = "Tx"
         THEN <<Head(recs)>> \o TxRecs(Tail(recs))
         ELSE TxRecs(Tail(recs))

\* Whether recs contains any Record::Saving marker (document.rs:1075).
RECURSIVE HasSaving(_)
HasSaving(recs) ==
    IF recs = <<>> THEN FALSE
    ELSE Head(recs).kind = "Saving" \/ HasSaving(Tail(recs))

\* Last index i in recs where recs[i] is Saving{hash = target}, or 0 if none.
\* Matches open_with_journal (`rposition`).
RECURSIVE LastSavingMatch(_, _, _)
LastSavingMatch(recs, target, idx) ==
    IF idx = 0 THEN 0
    ELSE IF recs[idx].kind = "Saving" /\ recs[idx].hash = target
         THEN idx
         ELSE LastSavingMatch(recs, target, idx - 1)

\* Last index i in recs where recs[i] is Saving{hash = target} AND
\* baseRev + tx_count(recs[1..i-1]) = targetRev, or 0 if none.
\* Matches Journal::checkpoint (journal.rs:606-617).
RECURSIVE LastSavingAtRevRec(_, _, _, _, _, _)
LastSavingAtRevRec(recs, idx, txCount, baseRev, targetRev, targetHash) ==
    IF idx > Len(recs) THEN 0
    ELSE LET r == recs[idx]
             nextTxCount == IF r.kind = "Tx" THEN txCount + 1 ELSE txCount
             here == IF r.kind = "Saving" /\ r.hash = targetHash /\ baseRev + txCount = targetRev
                     THEN idx ELSE 0
             later == LastSavingAtRevRec(recs, idx + 1, nextTxCount, baseRev, targetRev, targetHash)
         IN IF later > 0 THEN later ELSE here

LastSavingAtRev(baseRev, recs, targetRev, targetHash) ==
    LastSavingAtRevRec(recs, 1, 0, baseRev, targetRev, targetHash)

\* split_at_revision (journal.rs:934-949). Returns 0..Len(recs), or -1 on error.
RECURSIVE SplitAtRevHelper(_, _, _, _)
SplitAtRevHelper(recs, idx, seen, needed) ==
    IF idx > Len(recs) THEN -1
    ELSE IF recs[idx].kind = "Tx" THEN
        IF seen + 1 = needed THEN idx
        ELSE SplitAtRevHelper(recs, idx + 1, seen + 1, needed)
    ELSE SplitAtRevHelper(recs, idx + 1, seen, needed)

SplitAtRevision(baseRev, recs, targetRev) ==
    IF targetRev < baseRev THEN -1
    ELSE LET needed == targetRev - baseRev IN
         IF needed = 0 THEN 0
         ELSE SplitAtRevHelper(recs, 1, 0, needed)

\* Replay records from (curText, curRev), matching Document::replay / replay_on_base.
RECURSIVE ReplayFrom(_, _, _)
ReplayFrom(curText, curRev, recs) ==
    IF recs = <<>> THEN [ok |-> TRUE, text |-> curText, rev |-> curRev]
    ELSE LET r == Head(recs) IN
         IF r.kind = "Tx" THEN
             IF r.baseRev = curRev /\ r.from = curText
             THEN ReplayFrom(r.to, curRev + 1, Tail(recs))
             ELSE [ok |-> FALSE, text |-> curText, rev |-> curRev]
         ELSE ReplayFrom(curText, curRev, Tail(recs))

\* Replay parsed journal against target file disk.
\* Matches Document::open_with_journal (document.rs:1059-1110).
ParseAndReplay(exists, baseRev, baseHash, metaBase, recs, torn, disk) ==
    IF ~exists THEN
        [ok |-> TRUE, mismatch |-> FALSE, baseRev |-> 0, baseHash |-> disk,
         unsaved |-> <<>>, doc |-> disk, torn |-> FALSE, netClean |-> FALSE]
    ELSE
        LET matchIdx == LastSavingMatch(recs, disk, Len(recs)) IN
        IF matchIdx > 0 THEN
            LET prefix == SubSeq(recs, 1, matchIdx - 1)
                tail   == SubSeq(recs, matchIdx + 1, Len(recs))
                first  == baseRev + CountTx(prefix)
                rep    == ReplayFrom(disk, first, tail)
            IN IF rep.ok
               THEN [ok |-> TRUE, mismatch |-> FALSE, baseRev |-> first, baseHash |-> disk,
                     unsaved |-> TxRecs(tail), doc |-> rep.text, torn |-> torn, netClean |-> FALSE]
               ELSE [ok |-> FALSE, mismatch |-> FALSE, baseRev |-> baseRev, baseHash |-> baseHash,
                     unsaved |-> <<>>, doc |-> disk, torn |-> torn, netClean |-> FALSE]
        ELSE IF baseHash = disk THEN
            LET rep == ReplayFrom(disk, baseRev, recs)
            IN IF rep.ok
               THEN [ok |-> TRUE, mismatch |-> FALSE, baseRev |-> baseRev, baseHash |-> disk,
                     unsaved |-> TxRecs(recs), doc |-> rep.text, torn |-> torn, netClean |-> FALSE]
               ELSE [ok |-> FALSE, mismatch |-> FALSE, baseRev |-> baseRev, baseHash |-> baseHash,
                     unsaved |-> <<>>, doc |-> disk, torn |-> torn, netClean |-> FALSE]
        ELSE IF CountTx(recs) = 0 THEN
            [ok |-> TRUE, mismatch |-> FALSE, baseRev |-> baseRev, baseHash |-> disk,
             unsaved |-> <<>>, doc |-> disk, torn |-> torn, netClean |-> FALSE]
        ELSE IF ModelNetClean /\ metaBase # NoMeta /\
                LET rb == ReplayFrom(metaBase, baseRev, recs) IN
                rb.ok /\ (rb.text = disk \/ (~HasSaving(recs) /\ rb.text = baseHash))
             THEN
                 \* net_clean (document.rs:1075-1086): discard journal, open disk text cleanly.
                 [ok |-> TRUE, mismatch |-> FALSE, baseRev |-> baseRev, baseHash |-> disk,
                  unsaved |-> <<>>, doc |-> disk, torn |-> torn, netClean |-> TRUE]
        ELSE
            \* OpenError::JournalMismatch
            [ok |-> FALSE, mismatch |-> TRUE, baseRev |-> baseRev, baseHash |-> baseHash,
             unsaved |-> <<>>, doc |-> disk, torn |-> torn, netClean |-> FALSE]

\* Canonical state of the journal on disk (excluding torn bytes, which parser drops).
RecoveredView ==
    ParseAndReplay(jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, diskState)

\* ---------------------------------------------------------------------------
\* Initial state: w1 holds the OS lock and an active lazy journal on "A"
\* ---------------------------------------------------------------------------

Init ==
    /\ \E hasMeta \in (IF AllowNoMetaBase THEN {TRUE, FALSE} ELSE {TRUE}) :
           /\ jMetaBase = IF hasMeta THEN "A" ELSE NoMeta
           /\ wMetaEnabled = [w \in Writers |-> hasMeta]
    /\ diskState        = "A"
    /\ jExists          = FALSE
    /\ jBaseRev         = 0
    /\ jBaseHash        = "A"
    /\ jRecords         = <<>>
    /\ jTorn            = FALSE
    /\ lockOwner        = "w1"
    /\ fenceRevoked     = [w \in Writers |-> FALSE]
    /\ fenceHeld        = [w \in Writers |-> FALSE]
    /\ wState           = [w \in Writers |-> IF w = "w1" THEN "active" ELSE "idle"]
    /\ wPc              = [w \in Writers |-> "ready"]
    /\ wPoisoned        = [w \in Writers |-> FALSE]
    /\ wPendingTx       = [w \in Writers |-> 0]
    /\ wPendingTo       = [w \in Writers |-> "A"]
    /\ wSaveRev         = [w \in Writers |-> 0]
    /\ wSaveText        = [w \in Writers |-> "A"]
    /\ wSaveHasTail     = [w \in Writers |-> FALSE]
    /\ wSaveTail        = [w \in Writers |-> <<>>]
    /\ wRemoteSave      = [w \in Writers |-> IdleRemoteSave]
    /\ wExpectedDisk    = [w \in Writers |-> "A"]
    /\ wFirst           = [w \in Writers |-> 0]
    /\ wSavedRev        = [w \in Writers |-> 0]
    /\ wBaseText        = [w \in Writers |-> "A"]
    /\ wHistory         = [w \in Writers |-> <<>>]
    /\ wDocText         = [w \in Writers |-> "A"]
    /\ wHasFile         = [w \in Writers |-> FALSE]
    /\ wReplayed        = [w \in Writers |-> (w = "w1")]
    /\ nextTx           = 1
    /\ ackedTxs         = {}
    /\ expectedText     = "A"
    /\ pendingWriteText = "A"
    /\ crashes          = 0
    /\ extChanges       = 0
    /\ remoteFails      = 0
    /\ extChanged       = FALSE
    /\ takeoverDone     = FALSE
    /\ bugFlag          = "none"

\* ---------------------------------------------------------------------------
\* Actions: Append transaction (Document::apply + Journal::append)
\* ---------------------------------------------------------------------------

StartAppend(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "ready"
    /\ ~wPoisoned[w]
    /\ nextTx <= MaxTx
    /\ ~fenceRevoked[w]
    /\ \E target \in NextTexts(wDocText[w], nextTx) :
           /\ fenceHeld' = [fenceHeld EXCEPT ![w] = TRUE]
           /\ wPc' = [wPc EXCEPT ![w] = "appending"]
           /\ wPendingTx' = [wPendingTx EXCEPT ![w] = nextTx]
           /\ wPendingTo' = [wPendingTo EXCEPT ![w] = target]
           /\ nextTx' = nextTx + 1
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, wState, wPoisoned,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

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
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

RollbackPartialOk(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "append_failed"
    /\ jTorn' = FALSE
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ wPendingTx' = [wPendingTx EXCEPT ![w] = 0]
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, lockOwner,
                   fenceRevoked, wState, wPoisoned, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

RollbackPartialPoison(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "append_failed"
    /\ wPoisoned' = [wPoisoned EXCEPT ![w] = TRUE]
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ wPendingTx' = [wPendingTx EXCEPT ![w] = 0]
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, wState, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* write_all finishes (or materialize_with publishes atomically); drops fence.hold()
\* before Document::commit (Document::apply).
CompleteWriteAppend(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "appending"
    /\ ~wPoisoned[w]
    /\ LET rec == TxRec(wPendingTx[w], WRev(w), wDocText[w], wPendingTo[w]) IN
       IF ~wHasFile[w] THEN
           \* Journal::materialize_with: atomic temp + rename using Journal's base_rev/base_hash/meta
           /\ jExists' = TRUE
           /\ jRecords' = <<rec>>
           /\ jTorn' = FALSE
           /\ wHasFile' = [wHasFile EXCEPT ![w] = TRUE]
       ELSE
           /\ jExists' = jExists
           /\ jRecords' = Append(jRecords, rec)
           /\ jTorn' = jTorn
           /\ wHasFile' = wHasFile
    /\ pendingWriteText' = wPendingTo[w]
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wPc' = [wPc EXCEPT ![w] = "commit_pending"]
    /\ UNCHANGED <<diskState, jBaseRev, jBaseHash, jMetaBase, lockOwner,
                   fenceRevoked, wState, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* Document::commit updates memory and acknowledges the transaction to caller.
CommitAck(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "commit_pending"
    /\ wDocText' = [wDocText EXCEPT ![w] = wPendingTo[w]]
    /\ wHistory' = [wHistory EXCEPT ![w] = Append(@, wPendingTo[w])]
    /\ ackedTxs' = ackedTxs \cup {wPendingTx[w]}
    /\ expectedText' = wPendingTo[w]
    /\ pendingWriteText' = wPendingTo[w]
    /\ wPendingTx' = [wPendingTx EXCEPT ![w] = 0]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPoisoned, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* ---------------------------------------------------------------------------
\* Actions: Local Save (Document::save_encoded_at + Journal::save_checked)
\* ---------------------------------------------------------------------------

StartSave(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "ready"
    /\ ~wPoisoned[w]
    /\ ~fenceRevoked[w]
    /\ ~wRemoteSave[w].active
    /\ LET revDomain ==
               IF ModelTailSave
               THEN { r \in wSavedRev[w]..WRev(w) :
                          (r > wSavedRev[w] \/ TextAt(w, r) # diskState)
                          /\ (r = WRev(w) \/ TextAt(w, r) # wExpectedDisk[w]) }
               ELSE IF wDocText[w] # diskState THEN {WRev(w)} ELSE {}
       IN
       \E snapRev \in revDomain :
           LET snapText == TextAt(w, snapRev)
               hasTail  == (snapRev # WRev(w))
           IN
           /\ fenceHeld' = [fenceHeld EXCEPT ![w] = TRUE]
           /\ wSaveRev' = [wSaveRev EXCEPT ![w] = snapRev]
           /\ wSaveText' = [wSaveText EXCEPT ![w] = snapText]
           /\ wSaveHasTail' = [wSaveHasTail EXCEPT ![w] = hasTail]
           /\ wSaveTail' = [wSaveTail EXCEPT ![w] = <<>>]
           /\ wPc' = [wPc EXCEPT ![w] = "save_mark"]
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, wState, wPoisoned, wPendingTx, wPendingTo,
                   wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* save_checked: check() (ChangedOnDisk if external overwrite) then record Saving
\* either by append_held (has_tail = FALSE) or reset_with (has_tail = TRUE).
WriteSavingMarker(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "save_mark"
    /\ IF diskState # wExpectedDisk[w] THEN
           \* SaveMode::IfUnchanged fails with SaveError::ChangedOnDisk before mutating journal.
           /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
           /\ wSaveHasTail' = [wSaveHasTail EXCEPT ![w] = FALSE]
           /\ wSaveTail' = [wSaveTail EXCEPT ![w] = <<>>]
           /\ wPc' = [wPc EXCEPT ![w] = "ready"]
           /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn,
                          wPoisoned, wHasFile, bugFlag>>
       ELSE IF ~wSaveHasTail[w] THEN
           IF wHasFile[w] THEN
               /\ jRecords' = Append(jRecords, SavingRec(wSaveText[w]))
               /\ wPc' = [wPc EXCEPT ![w] = "save_write"]
               /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jTorn,
                              fenceHeld, wPoisoned, wSaveHasTail, wSaveTail, wHasFile, bugFlag>>
           ELSE
               \* Lazy journal has no file on disk: write target directly (journal.rs:549-554)
               /\ wPc' = [wPc EXCEPT ![w] = "save_write"]
               /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn,
                              fenceHeld, wPoisoned, wSaveHasTail, wSaveTail, wHasFile, bugFlag>>
       ELSE
           \* has_tail = TRUE (journal.rs:557-563): read, split_at_revision, reset_with(with_saving)
           LET split == SplitAtRevision(jBaseRev, jRecords, wSaveRev[w]) IN
           IF ~jExists \/ split < 0 THEN
               /\ bugFlag' = "save_tail_split_failed"
               /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
               /\ wSaveHasTail' = [wSaveHasTail EXCEPT ![w] = FALSE]
               /\ wSaveTail' = [wSaveTail EXCEPT ![w] = <<>>]
               /\ wPc' = [wPc EXCEPT ![w] = "ready"]
               /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn,
                              wPoisoned, wHasFile>>
           ELSE
               LET withSaving == SubSeq(jRecords, 1, split)
                                 \o <<SavingRec(wSaveText[w])>>
                                 \o SubSeq(jRecords, split + 1, Len(jRecords))
                   tail       == SubSeq(jRecords, split + 1, Len(jRecords))
               IN
               /\ jExists' = TRUE
               /\ jRecords' = withSaving
               /\ jTorn' = FALSE
               /\ wHasFile' = [wHasFile EXCEPT ![w] = TRUE]
               /\ wPoisoned' = [wPoisoned EXCEPT ![w] = FALSE]
               /\ wSaveTail' = [wSaveTail EXCEPT ![w] = tail]
               /\ wPc' = [wPc EXCEPT ![w] = "save_write"]
               /\ UNCHANGED <<jBaseRev, jBaseHash, jMetaBase, fenceHeld, wSaveHasTail, bugFlag>>
    /\ UNCHANGED <<diskState, lockOwner, fenceRevoked, wState, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone>>

\* Atomic write_atomically_in_dir replaces target file on disk.
WriteTargetFile(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "save_write"
    /\ diskState' = wSaveText[w]
    /\ wPc' = [wPc EXCEPT ![w] = "save_clear"]
    /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* Finish save_checked: clear_held (non-tail or empty tail) or reset_with(tail) (journal.rs:548-570).
FinishSaveClear(w) ==
    /\ wState[w] = "active"
    /\ wPc[w] = "save_clear"
    /\ LET nextMeta == IF wMetaEnabled[w] THEN wSaveText[w] ELSE NoMeta IN
       IF ~wSaveHasTail[w] THEN
           IF wHasFile[w] THEN
               /\ jExists' = FALSE
               /\ jBaseRev' = wSaveRev[w]
               /\ jBaseHash' = wSaveText[w]
               /\ jMetaBase' = nextMeta
               /\ jRecords' = <<>>
               /\ jTorn' = FALSE
               /\ wHasFile' = [wHasFile EXCEPT ![w] = FALSE]
           ELSE
               /\ jExists' = jExists
               /\ jBaseRev' = wSaveRev[w]
               /\ jBaseHash' = wSaveText[w]
               /\ jMetaBase' = nextMeta
               /\ jRecords' = jRecords
               /\ jTorn' = jTorn
               /\ wHasFile' = wHasFile
       ELSE
           IF wSaveTail[w] = <<>> THEN
               \* clear_held (journal.rs:566-567)
               /\ jExists' = FALSE
               /\ jBaseRev' = wSaveRev[w]
               /\ jBaseHash' = wSaveText[w]
               /\ jMetaBase' = nextMeta
               /\ jRecords' = <<>>
               /\ jTorn' = FALSE
               /\ wHasFile' = [wHasFile EXCEPT ![w] = FALSE]
           ELSE
               \* reset_with(base_revision, hash, next_meta, tail) (journal.rs:568-569)
               /\ jExists' = TRUE
               /\ jBaseRev' = wSaveRev[w]
               /\ jBaseHash' = wSaveText[w]
               /\ jMetaBase' = nextMeta
               /\ jRecords' = wSaveTail[w]
               /\ jTorn' = FALSE
               /\ wHasFile' = [wHasFile EXCEPT ![w] = TRUE]
    /\ wSavedRev' = [wSavedRev EXCEPT ![w] = wSaveRev[w]]
    /\ wExpectedDisk' = [wExpectedDisk EXCEPT ![w] = wSaveText[w]]
    /\ fenceHeld' = [fenceHeld EXCEPT ![w] = FALSE]
    /\ wSaveRev' = [wSaveRev EXCEPT ![w] = 0]
    /\ wSaveText' = [wSaveText EXCEPT ![w] = "A"]
    /\ wSaveHasTail' = [wSaveHasTail EXCEPT ![w] = FALSE]
    /\ wSaveTail' = [wSaveTail EXCEPT ![w] = <<>>]
    /\ wPc' = [wPc EXCEPT ![w] = "ready"]
    /\ UNCHANGED <<diskState, lockOwner, fenceRevoked, wState, wPoisoned,
                   wPendingTx, wPendingTo, wRemoteSave,
                   wFirst, wBaseText, wHistory, wDocText, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* ---------------------------------------------------------------------------
\* Actions: Remote Save (begin_save_encoded / record_saving_at / end_save_with_hash / checkpoint)
\* ---------------------------------------------------------------------------

RemoteBeginSave(w) ==
    /\ ModelRemoteSave
    /\ wState[w] = "active"
    /\ wPc[w] = "ready"
    /\ ~wPoisoned[w]
    /\ ~fenceRevoked[w]
    /\ ~wRemoteSave[w].active
    /\ \E snapRev \in wSavedRev[w]..WRev(w) :
           LET snapText == TextAt(w, snapRev)
               hasTail  == (snapRev # WRev(w))
           IN
           /\ IF ~hasTail THEN
                  IF ~wHasFile[w] THEN
                      \* materialize_with([Saving]) (journal.rs:584 -> 696-698)
                      /\ jExists' = TRUE
                      /\ jRecords' = <<SavingRec(snapText)>>
                      /\ jTorn' = FALSE
                      /\ wHasFile' = [wHasFile EXCEPT ![w] = TRUE]
                      /\ bugFlag' = bugFlag
                  ELSE
                      /\ jExists' = jExists
                      /\ jRecords' = Append(jRecords, SavingRec(snapText))
                      /\ jTorn' = jTorn
                      /\ wHasFile' = wHasFile
                      /\ bugFlag' = bugFlag
              ELSE
                  \* record_saving_at has_tail = TRUE (journal.rs:590-596)
                  LET split == SplitAtRevision(jBaseRev, jRecords, snapRev) IN
                  IF ~jExists \/ split < 0 THEN
                      /\ bugFlag' = "remote_tail_split_failed"
                      /\ UNCHANGED <<jExists, jRecords, jTorn, wHasFile>>
                  ELSE
                      LET withSaving == SubSeq(jRecords, 1, split)
                                        \o <<SavingRec(snapText)>>
                                        \o SubSeq(jRecords, split + 1, Len(jRecords))
                      IN
                      /\ jExists' = TRUE
                      /\ jRecords' = withSaving
                      /\ jTorn' = FALSE
                      /\ wHasFile' = [wHasFile EXCEPT ![w] = TRUE]
                      /\ bugFlag' = bugFlag
           /\ wRemoteSave' = [wRemoteSave EXCEPT ![w] =
                  [active |-> (bugFlag' = bugFlag), rev |-> snapRev,
                   hash |-> snapText, base |-> wExpectedDisk[w], written |-> FALSE]]
    /\ UNCHANGED <<diskState, jBaseRev, jBaseHash, jMetaBase, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPc, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone>>

\* Remote endpoint applies the in-flight write (CAS against PendingSave.base).
\* Only modeled while the issuing writer still owns the journal (post-takeover
\* stale network writes are equivalent to ExternalChange).
RemoteWriteTarget(w) ==
    /\ ModelRemoteSave
    /\ wRemoteSave[w].active
    /\ ~wRemoteSave[w].written
    /\ diskState = wRemoteSave[w].base
    /\ ~(w = "w1" /\ takeoverDone)
    /\ diskState' = wRemoteSave[w].hash
    /\ wRemoteSave' = [wRemoteSave EXCEPT ![w].written = TRUE]
    /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPc, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* Remote save failed or aborted before writing: Saving marker stays in journal.
RemoteSaveFail(w) ==
    /\ ModelRemoteSave
    /\ remoteFails < MaxRemoteFails
    /\ wState[w] = "active"
    /\ wRemoteSave[w].active
    /\ ~wRemoteSave[w].written
    /\ remoteFails' = remoteFails + 1
    /\ wRemoteSave' = [wRemoteSave EXCEPT ![w] = IdleRemoteSave]
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPc, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, extChanged, takeoverDone, bugFlag>>

\* end_save_with_hash + Journal::checkpoint (document.rs:1708-1723, journal.rs:602-624).
\* Note: checkpoint does NOT check self.poisoned; clear_held/reset_with clears it.
RemoteEndSave(w) ==
    /\ ModelRemoteSave
    /\ wState[w] = "active"
    /\ wPc[w] = "ready"
    /\ ~fenceRevoked[w]
    /\ wRemoteSave[w].active
    /\ wRemoteSave[w].written
    /\ LET rs       == wRemoteSave[w]
           nextMeta == IF wMetaEnabled[w] THEN rs.hash ELSE NoMeta
           after    == IF jExists THEN LastSavingAtRev(jBaseRev, jRecords, rs.rev, rs.hash) ELSE 0
       IN
       /\ rs.rev >= wSavedRev[w]
       /\ wSavedRev' = [wSavedRev EXCEPT ![w] = rs.rev]
       /\ wExpectedDisk' = [wExpectedDisk EXCEPT ![w] = rs.hash]
       /\ wRemoteSave' = [wRemoteSave EXCEPT ![w] = IdleRemoteSave]
       /\ IF ~jExists \/ after = 0 THEN
              /\ bugFlag' = "checkpoint_missing"
              /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn,
                             wPoisoned, wHasFile>>
          ELSE
              LET tail == SubSeq(jRecords, after + 1, Len(jRecords)) IN
              IF tail = <<>> THEN
                  \* clear_held (journal.rs:619-620)
                  /\ jExists' = FALSE
                  /\ jBaseRev' = rs.rev
                  /\ jBaseHash' = rs.hash
                  /\ jMetaBase' = nextMeta
                  /\ jRecords' = <<>>
                  /\ jTorn' = FALSE
                  /\ wHasFile' = [wHasFile EXCEPT ![w] = FALSE]
                  /\ wPoisoned' = [wPoisoned EXCEPT ![w] = FALSE]
                  /\ bugFlag' = bugFlag
              ELSE
                  \* reset_with(base_revision, hash, next_meta, tail) (journal.rs:621-622)
                  /\ jExists' = TRUE
                  /\ jBaseRev' = rs.rev
                  /\ jBaseHash' = rs.hash
                  /\ jMetaBase' = nextMeta
                  /\ jRecords' = tail
                  /\ jTorn' = FALSE
                  /\ wHasFile' = [wHasFile EXCEPT ![w] = TRUE]
                  /\ wPoisoned' = [wPoisoned EXCEPT ![w] = FALSE]
                  /\ bugFlag' = bugFlag
    /\ UNCHANGED <<diskState, lockOwner, fenceRevoked, fenceHeld, wState, wPc,
                   wPendingTx, wPendingTo, wSaveRev, wSaveText, wSaveHasTail, wSaveTail,
                   wFirst, wBaseText, wHistory, wDocText, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone>>

\* ---------------------------------------------------------------------------
\* Actions: External file modification (for net_clean / JournalMismatch)
\* ---------------------------------------------------------------------------

ExternalChange ==
    /\ ModelNetClean
    /\ extChanges < MaxExtChanges
    /\ ~fenceHeld["w1"]
    /\ ~fenceHeld["w2"]
    /\ \E t \in Texts :
           /\ t # diskState
           /\ diskState' = t
    /\ extChanges' = extChanges + 1
    /\ extChanged' = TRUE
    /\ UNCHANGED <<jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, lockOwner,
                   fenceRevoked, fenceHeld, wState, wPc, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, remoteFails, takeoverDone, bugFlag>>

\* ---------------------------------------------------------------------------
\* Actions: Fence revocation, crash, and writer takeover/recovery
\* ---------------------------------------------------------------------------

FenceRevokeW1 ==
    /\ wState["w1"] \in {"active", "stalled"}
    /\ ~fenceRevoked["w1"]
    /\ ~fenceHeld["w1"]
    /\ fenceRevoked' = [fenceRevoked EXCEPT !["w1"] = TRUE]
    /\ lockOwner' = IF lockOwner = "w1" THEN "none" ELSE lockOwner
    /\ wState' = [wState EXCEPT !["w1"] = "stalled"]
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn,
                   fenceHeld, wPc, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   crashes, extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

CrashW1 ==
    /\ wState["w1"] = "active"
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ IF (wPc["w1"] = "appending" \/ (wPc["w1"] = "save_mark" /\ ~wSaveHasTail["w1"]))
          /\ wHasFile["w1"] /\ jExists
       THEN jTorn' \in {jTorn, TRUE}
       ELSE jTorn' = jTorn
    /\ lockOwner' = IF lockOwner = "w1" THEN "none" ELSE lockOwner
    /\ fenceHeld' = [fenceHeld EXCEPT !["w1"] = FALSE]
    /\ wState' = [wState EXCEPT !["w1"] = "crashed"]
    /\ UNCHANGED <<diskState, jExists, jBaseRev, jBaseHash, jMetaBase, jRecords,
                   fenceRevoked, wPc, wPoisoned, wPendingTx, wPendingTo,
                   wSaveRev, wSaveText, wSaveHasTail, wSaveTail, wRemoteSave, wExpectedDisk,
                   wFirst, wSavedRev, wBaseText, wHistory, wDocText, wHasFile, wReplayed, wMetaEnabled,
                   nextTx, ackedTxs, expectedText, pendingWriteText,
                   extChanges, remoteFails, extChanged, takeoverDone, bugFlag>>

\* Replacement writer w2 acquires lock (Lock::acquire), reads & replays
\* journal (Document::open_with_journal), and atomically rewrites/removes journal
\* via Journal::open_lazy.
RecoverOpenW2 ==
    /\ wState["w2"] = "idle"
    /\ lockOwner = "none"
    /\ LET r == ParseAndReplay(jExists, jBaseRev, jBaseHash, jMetaBase, jRecords, jTorn, diskState) IN
       /\ r.ok
       /\ lockOwner' = "w2"
       /\ takeoverDone' = TRUE
       /\ wState' = [wState EXCEPT !["w2"] = "active"]
       /\ wReplayed' = [wReplayed EXCEPT !["w2"] = TRUE]
       /\ wFirst' = [wFirst EXCEPT !["w2"] = r.baseRev]
       /\ wSavedRev' = [wSavedRev EXCEPT !["w2"] = r.baseRev]
       /\ wBaseText' = [wBaseText EXCEPT !["w2"] = diskState]
       /\ wHistory' = [wHistory EXCEPT !["w2"] =
              [i \in 1..Len(r.unsaved) |-> r.unsaved[i].to]]
       /\ wDocText' = [wDocText EXCEPT !["w2"] = r.doc]
       /\ wExpectedDisk' = [wExpectedDisk EXCEPT !["w2"] = diskState]
       /\ jBaseRev' = r.baseRev
       /\ jBaseHash' = diskState
       /\ jMetaBase' = IF wMetaEnabled["w2"] THEN diskState ELSE NoMeta
       /\ jRecords' = r.unsaved
       /\ jTorn' = FALSE
       /\ expectedText' = r.doc
       /\ pendingWriteText' = r.doc
       /\ IF r.unsaved = <<>> THEN
              /\ jExists' = FALSE
              /\ wHasFile' = [wHasFile EXCEPT !["w2"] = FALSE]
          ELSE
              /\ jExists' = TRUE
              /\ wHasFile' = [wHasFile EXCEPT !["w2"] = TRUE]
    /\ UNCHANGED <<diskState, fenceRevoked, fenceHeld, wPc, wPoisoned,
                   wPendingTx, wPendingTo, wSaveRev, wSaveText, wSaveHasTail, wSaveTail,
                   wRemoteSave, wMetaEnabled,
                   nextTx, ackedTxs, crashes, extChanges, remoteFails, extChanged, bugFlag>>

Done ==
    \/ (/\ wState["w2"] = "active"
        /\ wPc["w2"] = "ready"
        /\ (~wRemoteSave["w2"].active
            \/ (remoteFails = MaxRemoteFails
                /\ ~wRemoteSave["w2"].written
                /\ diskState # wRemoteSave["w2"].base))
        /\ (wPoisoned["w2"] \/ (nextTx > MaxTx /\ (wDocText["w2"] = diskState \/ extChanged)))
        /\ UNCHANGED vars)
    \/ (/\ wState["w2"] = "idle"
        /\ lockOwner = "none"
        /\ ~RecoveredView.ok
        /\ RecoveredView.mismatch
        /\ UNCHANGED vars)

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
           \/ RemoteBeginSave(w)
           \/ RemoteWriteTarget(w)
           \/ RemoteSaveFail(w)
           \/ RemoteEndSave(w)
    \/ ExternalChange
    \/ FenceRevokeW1
    \/ CrashW1
    \/ RecoverOpenW2
    \/ Done

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ diskState \in Texts
    /\ jExists \in BOOLEAN
    /\ jBaseRev \in Nat
    /\ jBaseHash \in Texts
    /\ jMetaBase \in MetaVals
    /\ jTorn \in BOOLEAN
    /\ lockOwner \in Writers \cup {"none"}
    /\ nextTx \in 1..(MaxTx + 1)
    /\ crashes \in 0..MaxCrashes
    /\ extChanges \in 0..MaxExtChanges
    /\ remoteFails \in 0..MaxRemoteFails
    /\ extChanged \in BOOLEAN
    /\ takeoverDone \in BOOLEAN
    /\ ackedTxs \subseteq TxIds
    /\ bugFlag = "none"

SingleFenceHolder ==
    Cardinality({ w \in Writers : fenceHeld[w] }) <= 1

SingleUnfencedWriter ==
    /\ (takeoverDone => (fenceRevoked["w1"] \/ wState["w1"] = "crashed"))
    /\ ~(fenceHeld["w1"] /\ lockOwner = "w2")
    /\ ~(fenceHeld["w2"] /\ lockOwner = "w1")

NoWriteBehindTorn ==
    \A w \in Writers :
        (wState[w] = "active" /\ wPc[w] = "appending" /\ ~wPoisoned[w]) => ~jTorn

\* No valid execution may ever produce OpenError::BadJournal (only ok or JournalMismatch).
NeverBadJournal ==
    LET r == RecoveredView IN
    r.ok \/ r.mismatch

\* Without an external overwrite, recovery always succeeds and preserves the
\* exact logical document text (including committed and pre-commit written txs).
AckedTxsSurvive ==
    ~extChanged =>
        LET r == RecoveredView
            owner == IF takeoverDone THEN "w2" ELSE "w1"
            target == IF wPc[owner] = "commit_pending" THEN pendingWriteText ELSE expectedText
        IN
        /\ r.ok
        /\ r.doc = target

\* Re-parsing the journal produced by recovery (open_lazy) is idempotent.
RecoveryIdempotent ==
    LET r1 == RecoveredView IN
    r1.ok =>
        LET r2 == ParseAndReplay(r1.unsaved # <<>>, r1.baseRev, diskState, diskState, r1.unsaved, FALSE, diskState) IN
        /\ r2.ok
        /\ r2.unsaved = r1.unsaved
        /\ r2.doc = r1.doc
        /\ ~r2.torn
        /\ (r1.unsaved # <<>> => (r2.baseRev = r1.baseRev /\ r2.baseHash = diskState))

TornTailClearedAfterRecovery ==
    (wState["w2"] = "active" /\ wPc["w2"] = "ready" /\ ~wPoisoned["w2"]) => ~jTorn

\* Valid records before a torn tail (and after any matching Saving marker) stay intact.
PriorValidRecordsIntact ==
    LET r == RecoveredView
        m == LastSavingMatch(jRecords, diskState, Len(jRecords))
    IN
    /\ (~extChanged => r.ok)
    /\ (jExists /\ r.ok /\ m = 0 /\ jBaseHash = diskState) =>
           TxList(r.unsaved) = TxList(jRecords)
    /\ (jExists /\ r.ok /\ m > 0) =>
           TxList(r.unsaved) = TxList(SubSeq(jRecords, m + 1, Len(jRecords)))

\* Once w2 has recovered and is ready without external changes, its in-memory
\* text matches the expected text (and if ready without pending write, disk+journal).
RecoveryMatchesW2Doc ==
    (wReplayed["w2"] /\ wPc["w2"] = "ready" /\ ~wPoisoned["w2"] /\ ~extChanged) =>
        wDocText["w2"] = expectedText

\* net_clean may only accept an externally changed file when Meta::base_text is
\* present and replaying yields either the exact disk text or (with no Saving
\* marker) the original base text.
NetCleanFailClosed ==
    LET r == RecoveredView
        m == LastSavingMatch(jRecords, diskState, Len(jRecords))
    IN
    (extChanged /\ jExists /\ r.ok /\ m = 0 /\ jBaseHash # diskState /\ CountTx(jRecords) > 0) =>
        /\ r.netClean
        /\ jMetaBase # NoMeta
        /\ LET rb == ReplayFrom(jMetaBase, jBaseRev, jRecords) IN
           /\ rb.ok
           /\ (rb.text = diskState \/ (~HasSaving(jRecords) /\ rb.text = jBaseHash))

\* Remote endpoint never holds an uncommitted text silently dropped without a
\* matching Saving marker or journal base.
NoInternalError ==
    bugFlag = "none"

=============================================================================
