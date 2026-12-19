------------------------------ MODULE retire_gen ------------------------------
(*
 * Protocol model of Techne VM package generation retirement and GC reachability.
 *
 * Grounded in:
 *   - runtime/TECHNE-VM.md (package generation retirement section)
 *   - crates/techne-vm/src/vm.rs
 *       VmRoots::retained
 *       VmRoots::reclaim
 *       Vm::new_module
 *       Vm::new_global
 *       Vm::define_var / Vm::global_var
 *       Vm::retire_generation
 *       Vm::retire_module
 *       Vm::release_dead_modules
 *       Vm::collect_with
 *       Vm::add_code
 *   - crates/techne-vm/src/heap.rs
 *       Heap::remark (ephemeron/retained fixed-point loop)
 *
 * Note on Vm::dead_modules:
 *   VmRoots::reclaim pushes dead retired modules into Vm::dead_modules, and
 *   Vm::collect_with drains it synchronously via Vm::release_dead_modules.
 *   Because dead_modules is never observable across VM operations, RunGc models
 *   remark + reclaim + release_dead_modules as one atomic transition.
 *
 * Configuration constant RetiredGlobalMode \in {"forbid", "track", "leak"}:
 *   - "track"  matches the post-fix Vm::new_global semantics: allocating a global
 *              in an already-retired module sets global_rooted = FALSE and tracks
 *              the global in Vm::retired for that module.
 *   - "leak"   matches the pre-fix bug: Vm::new_global leaves global_rooted = TRUE
 *              and omits the global from Vm::retired, violating
 *              NoOrphanedGlobalForFreeModule when the retired module is reclaimed.
 *   - "forbid" (optional / legacy) forbids Vm::new_global on retired modules.
 *)
EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Modules,            \* Module slots > USER_MODULE (e.g. {1, 2})
    Globals,            \* Global variable slots (e.g. {1, 2})
    Codes,              \* Code object slots (e.g. {"c1", "c2"})
    RetiredGlobalMode   \* "forbid" | "track" | "leak"

ASSUME RetiredGlobalMode \in {"forbid", "track", "leak"}

NoModule == 0
NoCode == "no_code"
NoObj == "none"

\* Ephemeron key values (abstract heap object "k1")
Objs == {"k1"}
AllVals == Codes \cup Objs \cup {NoObj}

VARIABLES
    \* --- Module table ---
    mFree,          \* Set of free module slots (free_modules)
    mRetired,       \* [Modules -> BOOLEAN] (modules[m].retired)
    mImports,       \* [Modules -> SUBSET Modules] (modules[m].imports / macro deps)

    \* --- Global table ---
    gFree,          \* Set of free global slots (free_globals)
    gOwner,         \* [Globals -> Modules \cup {NoModule}] (global_module)
    gRooted,        \* [Globals -> BOOLEAN] (global_rooted)
    gVal,           \* [Globals -> AllVals] (globals[g])

    \* --- Retired tracking (Vm::retired; DOMAIN retiredMap is the active retired set) ---
    retiredMap,     \* [activeRetired -> SUBSET Globals]

    \* --- Code objects ---
    cFree,          \* Set of free code slots (free_codes)
    cUses,          \* [Codes -> SUBSET Modules] (code.uses captured in add_code)
    cRooted,        \* [Codes -> BOOLEAN] (running frame / task / closure root)

    \* --- Pinned modules (current_module, saved_modules, live tasks, held_modules) ---
    pinned,         \* SUBSET Modules

    \* --- Ephemeron table (single entry modeling Heap::remark fixed point) ---
    ephActive,      \* BOOLEAN
    ephKey,         \* Objs \cup {NoObj}
    ephVal,         \* Codes \cup {NoCode}

    \* --- Ghost: tracks whether a reclaim step just ran ---
    lastReclaimed   \* SUBSET Modules

vars == <<
    mFree, mRetired, mImports,
    gFree, gOwner, gRooted, gVal,
    retiredMap,
    cFree, cUses, cRooted,
    pinned, ephActive, ephKey, ephVal,
    lastReclaimed
>>

\* ---------------------------------------------------------------------------
\* Exact least fixed point of Heap::remark + VmRoots::retained
\* ---------------------------------------------------------------------------

LiveModules == Modules \ (mFree \cup DOMAIN retiredMap)
LiveCodes == Codes \ cFree

\* One monotone step of marking codes, heap objects, and retired modules.
StepMark(state) ==
    LET mc  == state.codes
        mo  == state.objs
        ur  == state.usedRet
        \* Direct code roots + ephemeron wakeup when key is marked
        mc1 == mc
               \cup { c \in LiveCodes : cRooted[c] }
               \cup (IF ephActive /\ ephKey \in mo /\ ephVal \in LiveCodes
                     THEN {ephVal} ELSE {})
        \* Retired modules reached from pinned, live modules' imports,
        \* marked codes' uses, and already-used retired modules' imports.
        ur1 == ur
               \cup { m \in pinned : m \in DOMAIN retiredMap }
               \cup { m \in DOMAIN retiredMap :
                        \E lm \in LiveModules : m \in mImports[lm] }
               \cup { m \in DOMAIN retiredMap :
                        \E c \in mc1 : m \in cUses[c] }
               \cup { m \in DOMAIN retiredMap :
                        \E rm \in ur : m \in mImports[rm] }
        \* Globals of newly/already used retired modules shade their values
        \* (VmRoots::retained).
        shadedVals == { gVal[g] : g \in UNION { retiredMap[m] : m \in ur1 } }
        mc2 == mc1 \cup (shadedVals \cap LiveCodes)
        mo2 == mo  \cup (shadedVals \cap Objs)
    IN [codes |-> mc2, objs |-> mo2, usedRet |-> ur1]

\* Iterate StepMark to least fixed point (bounded by lattice height).
MaxIter == Cardinality(Modules) + Cardinality(Codes) + Cardinality(Objs) + 2

RECURSIVE FixMark(_, _)
FixMark(state, n) ==
    IF n = 0 THEN state
    ELSE LET next == StepMark(state) IN
         IF next = state THEN state ELSE FixMark(next, n - 1)

InitialMark ==
    LET directGlobals == { g \in (Globals \ gFree) : gRooted[g] }
        directVals    == { gVal[g] : g \in directGlobals }
    IN [ codes   |-> { c \in LiveCodes : cRooted[c] } \cup (directVals \cap LiveCodes),
         objs    |-> directVals \cap Objs,
         usedRet |-> {} ]

MarkResult == FixMark(InitialMark, MaxIter)

\* ---------------------------------------------------------------------------
\* Independent declarative reachability specification
\* (transitive closure over roots, global values, cUses, imports, pins, and
\*  the ephemeron edge — does NOT call StepMark or MarkResult, and follows
\*  gOwner rather than retiredMap).
\* ---------------------------------------------------------------------------

ValNode(v) == IF v \in Codes THEN <<"c", v>> ELSE <<"o", v>>

AllNodes ==
    { <<"m", m>> : m \in Modules }
    \cup { <<"c", c>> : c \in Codes }
    \cup { <<"o", o>> : o \in Objs }

RootNodes ==
    { <<"m", m>> : m \in (pinned \cup LiveModules) }
    \cup { <<"c", c>> : c \in { c \in LiveCodes : cRooted[c] } }
    \cup { ValNode(gVal[g]) :
               g \in { g \in (Globals \ gFree) : gRooted[g] /\ gVal[g] # NoObj } }

GraphEdges ==
    UNION { { << <<"c", c>>, <<"m", m>> >> : m \in cUses[c] }
            : c \in LiveCodes }
    \cup UNION { { << <<"m", m1>>, <<"m", m2>> >> : m2 \in mImports[m1] }
                 : m1 \in (Modules \ mFree) }
    \cup UNION { { << <<"m", m>>, ValNode(gVal[g]) >> :
                       g \in { g \in (Globals \ gFree) : gOwner[g] = m /\ gVal[g] # NoObj } }
                 : m \in (Modules \ mFree) }
    \cup (IF ephActive /\ ephKey \in Objs /\ ephVal \in LiveCodes
          THEN { << <<"o", ephKey>>, <<"c", ephVal>> >> }
          ELSE {})

RECURSIVE ReachClosure(_, _)
ReachClosure(reached, k) ==
    IF k = 0 THEN reached
    ELSE LET next == reached \cup { e[2] : e \in { p \in GraphEdges : p[1] \in reached } }
         IN IF next = reached THEN reached ELSE ReachClosure(next, k - 1)

ReachableNodes == ReachClosure(RootNodes, Cardinality(AllNodes))

\* ---------------------------------------------------------------------------
\* Initial state
\* ---------------------------------------------------------------------------

Init ==
    /\ mFree         = Modules
    /\ mRetired      = [m \in Modules |-> FALSE]
    /\ mImports      = [m \in Modules |-> {}]
    /\ gFree         = Globals
    /\ gOwner        = [g \in Globals |-> NoModule]
    /\ gRooted       = [g \in Globals |-> FALSE]
    /\ gVal          = [g \in Globals |-> NoObj]
    /\ retiredMap    = [m \in {} |-> {}]
    /\ cFree         = Codes
    /\ cUses         = [c \in Codes |-> {}]
    /\ cRooted       = [c \in Codes |-> FALSE]
    /\ pinned        = {}
    /\ ephActive     = FALSE
    /\ ephKey        = NoObj
    /\ ephVal        = NoCode
    /\ lastReclaimed = {}

\* ---------------------------------------------------------------------------
\* Actions
\* ---------------------------------------------------------------------------

\* Allocate a fresh module slot (Vm::new_module).
CreateModule(m) ==
    /\ m \in mFree
    /\ mFree'    = mFree \ {m}
    /\ mRetired' = [mRetired EXCEPT ![m] = FALSE]
    /\ mImports' = [mImports EXCEPT ![m] = {}]
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<gFree, gOwner, gRooted, gVal, retiredMap,
                   cFree, cUses, cRooted, pinned, ephActive, ephKey, ephVal>>

\* Allocate a global variable in module m (Vm::new_global).
\*   - "track": post-fix vm.rs; allocating on a retired module sets
\*              global_rooted = FALSE and appends g to Vm::retired[m].
\*              (In Rust, new_global also checks dead_modules defensively,
\*               though collect_with drains dead_modules synchronously.)
\*   - "leak":  pre-fix bug; leaves global_rooted = TRUE outside Vm::retired.
\*   - "forbid": disallows allocation on retired modules.
AllocGlobal(g, m, v) ==
    /\ g \in gFree
    /\ m \in Modules \ mFree
    /\ \/ ~mRetired[m]
       \/ (RetiredGlobalMode \in {"track", "leak"} /\ m \in pinned)
    /\ v \in (LiveCodes \cup Objs \cup {NoObj})
    /\ gFree'   = gFree \ {g}
    /\ gOwner'  = [gOwner EXCEPT ![g] = m]
    /\ gVal'    = [gVal EXCEPT ![g] = v]
    /\ IF mRetired[m] /\ RetiredGlobalMode = "track" THEN
           /\ gRooted'    = [gRooted EXCEPT ![g] = FALSE]
           /\ retiredMap' = [retiredMap EXCEPT ![m] = @ \cup {g}]
       ELSE
           /\ gRooted'    = [gRooted EXCEPT ![g] = TRUE]
           /\ retiredMap' = retiredMap
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, mImports,
                   cFree, cUses, cRooted, pinned, ephActive, ephKey, ephVal>>

\* Mutate an allocated global's value (modeling set! / define! updating a slot).
SetGlobal(g, v) ==
    /\ g \in Globals \ gFree
    /\ v \in (LiveCodes \cup Objs \cup {NoObj})
    /\ v # gVal[g]
    /\ gVal' = [gVal EXCEPT ![g] = v]
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, mImports, gFree, gOwner, gRooted,
                   retiredMap, cFree, cUses, cRooted, pinned,
                   ephActive, ephKey, ephVal>>

\* Non-retired module m1 imports a binding from live module m2.
AddImport(m1, m2) ==
    /\ m1 \in LiveModules
    /\ m2 \in LiveModules
    /\ m1 # m2
    /\ m2 \notin mImports[m1]
    /\ mImports' = [mImports EXCEPT ![m1] = @ \cup {m2}]
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, gFree, gOwner, gRooted, gVal,
                   retiredMap, cFree, cUses, cRooted,
                   pinned, ephActive, ephKey, ephVal>>

\* Compile code object c referencing global g (Vm::add_code).
CreateCode(c, g, rooted) ==
    /\ c \in cFree
    /\ g \in Globals \ gFree
    /\ gOwner[g] \in Modules \ mFree
    /\ cFree'   = cFree \ {c}
    /\ cUses'   = [cUses EXCEPT ![c] = {gOwner[g]}]
    /\ cRooted' = [cRooted EXCEPT ![c] = rooted]
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, mImports, gFree, gOwner, gRooted, gVal,
                   retiredMap, pinned, ephActive, ephKey, ephVal>>

DropCodeRoot(c) ==
    /\ c \in LiveCodes
    /\ cRooted[c]
    /\ cRooted' = [cRooted EXCEPT ![c] = FALSE]
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, mImports, gFree, gOwner, gRooted, gVal,
                   retiredMap, cFree, cUses, pinned,
                   ephActive, ephKey, ephVal>>

\* Register an ephemeron entry ("k1" -> c) to model Heap::remark fixed point.
AddEphemeron(c) ==
    /\ ~ephActive
    /\ c \in LiveCodes
    /\ ephActive' = TRUE
    /\ ephKey'    = "k1"
    /\ ephVal'    = c
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, mImports, gFree, gOwner, gRooted, gVal,
                   retiredMap, cFree, cUses, cRooted, pinned>>

\* Evaluation enters/leaves module m (Vm::pinned_modules).
PinModule(m) ==
    /\ m \in Modules \ mFree
    /\ m \notin pinned
    /\ pinned' = pinned \cup {m}
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, mImports, gFree, gOwner, gRooted, gVal,
                   retiredMap, cFree, cUses, cRooted,
                   ephActive, ephKey, ephVal>>

UnpinModule(m) ==
    /\ m \in pinned
    /\ pinned' = pinned \ {m}
    /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mRetired, mImports, gFree, gOwner, gRooted, gVal,
                   retiredMap, cFree, cUses, cRooted,
                   ephActive, ephKey, ephVal>>

\* Retire module m (Vm::retire_module).
RetireModule(m) ==
    /\ m \in LiveModules
    /\ LET owned == { g \in (Globals \ gFree) : gOwner[g] = m } IN
       /\ mRetired'   = [mRetired EXCEPT ![m] = TRUE]
       /\ gRooted'    = [g \in Globals |-> IF g \in owned THEN FALSE ELSE gRooted[g]]
       /\ retiredMap' = [x \in (DOMAIN retiredMap) \cup {m} |->
                             IF x = m THEN owned ELSE retiredMap[x]]
       /\ lastReclaimed' = {}
    /\ UNCHANGED <<mFree, mImports, gFree, gOwner, gVal,
                   cFree, cUses, cRooted, pinned, ephActive, ephKey, ephVal>>

\* Run one full GC cycle: Heap::remark + VmRoots::retained + VmRoots::reclaim
\* + Vm::release_dead_modules (synchronous inside Vm::collect_with; dead_modules
\* is not observable across operations).
RunGc ==
    /\ (DOMAIN retiredMap # {} \/ LiveCodes # {})
    /\ LET res       == MarkResult
           deadMods  == (DOMAIN retiredMap) \ res.usedRet
           deadGlobs == UNION { retiredMap[m] : m \in deadMods }
           deadCodes == LiveCodes \ res.codes
       IN
       /\ deadMods # {} \/ deadCodes # {}
       /\ retiredMap' = [m \in (DOMAIN retiredMap) \ deadMods |-> retiredMap[m]]
       /\ mFree'      = mFree \cup deadMods
       /\ mImports'   = [m \in Modules |-> IF m \in deadMods THEN {} ELSE mImports[m]]
       /\ gFree'      = gFree \cup deadGlobs
       /\ gOwner'     = [g \in Globals |-> IF g \in deadGlobs THEN NoModule ELSE gOwner[g]]
       /\ gRooted'    = [g \in Globals |-> IF g \in deadGlobs THEN FALSE ELSE gRooted[g]]
       /\ gVal'       = [g \in Globals |-> IF g \in deadGlobs THEN NoObj ELSE gVal[g]]
       /\ cFree'      = cFree \cup deadCodes
       /\ cUses'      = [c \in Codes |-> IF c \in deadCodes THEN {} ELSE cUses[c]]
       /\ cRooted'    = [c \in Codes |-> IF c \in deadCodes THEN FALSE ELSE cRooted[c]]
       /\ ephActive'  = IF ephActive /\ ephKey \notin res.objs THEN FALSE ELSE ephActive
       /\ ephKey'     = IF ephActive /\ ephKey \notin res.objs THEN NoObj ELSE ephKey
       /\ ephVal'     = IF ephActive /\ ephKey \notin res.objs THEN NoCode ELSE ephVal
       /\ lastReclaimed' = deadMods
       /\ UNCHANGED <<mRetired, pinned>>

Next ==
    \/ \E m \in Modules :
           CreateModule(m) \/ PinModule(m) \/ UnpinModule(m) \/ RetireModule(m)
    \/ \E g \in Globals, m \in Modules, v \in AllVals :
           AllocGlobal(g, m, v)
    \/ \E g \in Globals, v \in AllVals :
           SetGlobal(g, v)
    \/ \E m1, m2 \in Modules :
           AddImport(m1, m2)
    \/ \E c \in Codes, g \in Globals, r \in BOOLEAN :
           CreateCode(c, g, r)
    \/ \E c \in Codes :
           DropCodeRoot(c) \/ AddEphemeron(c)
    \/ RunGc

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Safety Invariants
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ mFree \subseteq Modules
    /\ gFree \subseteq Globals
    /\ cFree \subseteq Codes
    /\ DOMAIN retiredMap \subseteq Modules
    /\ \A m \in DOMAIN retiredMap : retiredMap[m] \subseteq Globals
    /\ pinned \subseteq Modules
    /\ ephActive \in BOOLEAN

\* No live (rooted) code ever loses a module in its uses set.
LiveCodePreservesUsedModules ==
    \A c \in LiveCodes :
        cRooted[c] => cUses[c] \cap mFree = {}

\* No live (non-retired) module ever loses a module it imports.
LiveImportPreservesTarget ==
    \A m \in LiveModules :
        mImports[m] \cap mFree = {}

\* No pinned module (running evaluation) is ever freed.
PinnedModuleNeverFreed ==
    pinned \cap mFree = {}

\* Independent reachability invariant: no module or code reachable by
\* transitive closure from RootNodes over GraphEdges (global values, cUses,
\* imports, pins, ephemeron) is ever freed, nor does a reachable code lose
\* any module in its uses set.
MarkPreservesReachableModules ==
    /\ \A m \in Modules :
           <<"m", m>> \in ReachableNodes => m \notin mFree
    /\ \A c \in Codes :
           <<"c", c>> \in ReachableNodes => (c \in LiveCodes /\ cUses[c] \cap mFree = {})

\* Every free global slot has NO_MODULE owner and is unrooted (release_dead_modules).
FreeGlobalsUnowned ==
    \A g \in gFree : gOwner[g] = NoModule /\ ~gRooted[g]

\* Every allocated unrooted global must belong to a retired module tracked in Vm::retired.
UnrootedGlobalIsRetired ==
    \A g \in (Globals \ gFree) :
        ~gRooted[g] => (gOwner[g] \in DOMAIN retiredMap /\ g \in retiredMap[gOwner[g]])

\* DOMAIN retiredMap matches exactly the non-free modules marked retired.
RetiredSetConsistent ==
    \A m \in Modules :
        (m \in DOMAIN retiredMap) <=> (mRetired[m] /\ m \notin mFree)

\* KEY INVARIANT (violated by RetiredGlobalMode = "leak"):
\* No global slot may remain owned by a module that has been freed into mFree.
\* Violating this leaks the global root and causes the next module reusing slot m
\* to silently inherit the dead module's global.
NoOrphanedGlobalForFreeModule ==
    \A g \in (Globals \ gFree) : gOwner[g] \notin mFree

\* After a GC cycle runs, any retired module that was NOT in MarkResult.usedRet
\* must have been freed (reclaimability / no stuck garbage).
UnreferencedRetiredReclaimable ==
    LET res == MarkResult IN
    (lastReclaimed # {}) =>
        \A m \in DOMAIN retiredMap : m \in res.usedRet

=============================================================================
