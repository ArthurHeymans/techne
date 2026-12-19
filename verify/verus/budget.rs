//! Unbounded Verus verification of `BudgetCore<A>` and `ReservationCore<A>`
//! from `crates/techne-vm/src/alloc/budget.rs`.
//!
//! Why this file mirrors `BudgetCore` instead of `#[path]`-including `budget.rs`:
//! `budget.rs` imports `super::{AccountRef, Entered, pages::Pages}`, `thread_local!`,
//! unstable `std::alloc::{AllocError, Allocator, Layout}`, `Arc::as_ptr`, and
//! `AtomicUsize` with `Ordering::Relaxed`. None of those are directly accepted by Verus.
//! The exec code below mirrors `budget.rs`'s `charge_delta`, `credit_delta`, `State`,
//! `BudgetCore`, and `ReservationCore` transitions faithfully without modifying `budget.rs`.
//!
//! What each reservation token proves:
//! Each `BudgetCore` carries a ghost `id`, a ghost `reservations: Map<int, int>` mapping
//! live `res_id -> bytes`, and a ghost `committed: int` tracking bytes transferred to
//! owning allocations via `commit`. Every `ReservationCore` carries `(budget_id, res_id)`
//! witnessing membership in its owning budget's live reservation map (`live_in`).
//! `inv()` proves `sum_reservations(reservations) + committed == held`, so `absorb`,
//! `commit`, `resize`, `resize_past_limit`, and `drop_release` cannot cross-mix budgets,
//! double-release a reservation, or underflow `held`.
//!
//! Preconditions and scope gaps vs production:
//! - `bytes <= isize::MAX`: required here so production's signed `isize` deltas
//!   (`charge_delta`/`credit_delta`) match the unbounded `int` ledger without sign-bit
//!   wrap. Production also tracks `wrapped_net` modulo `2^64` via two's-complement
//!   wrapping (`lemma_delta_cancels_wrapping` holds for every `usize` including `1 << 63`).
//! - `resize_past_limit`: the no-wrap precondition
//!   `held + (bytes - self.bytes) <= usize::MAX` is NOT enforced by production
//!   `BudgetCore::resize_past_limit` (`AtomicUsize::fetch_add` wraps).
//! - `lifted` thread-local transitions (`LIFTED.replace` / `Restore::drop`) are out of
//!   scope here; `lifted: bool` is held fixed across each transition. Kani checks
//!   `lifted` nesting and restoration in `budget_lifted_and_resize_past_limit_invariants`.
//! - Concurrency: this verifies the sequential atomic-step transition model (including
//!   `checked_add`, ceiling check, and rollback-free error paths). Concurrent interleaving
//!   between `set_limit` and `reserve`'s CAS loop is out of scope, matching the caveat
//!   documented in `budget.rs`'s Kani proof.

use vstd::prelude::*;

verus! {

#[derive(PartialEq, Eq)]
pub struct AllocError;

/// Total, width-independent two's-complement cast matching Rust's `u as isize`.
pub open spec fn to_isize(u: usize) -> isize {
    if u <= isize::MAX as usize {
        u as isize
    } else {
        ((u as int) - ((usize::MAX as int) + 1)) as isize
    }
}

/// Total, width-independent two's-complement wrapping addition matching `isize::wrapping_add`.
pub open spec fn wrapping_add_isize(a: isize, b: isize) -> isize {
    let s = (a as int) + (b as int);
    if s > isize::MAX as int {
        (s - ((usize::MAX as int) + 1)) as isize
    } else if s < isize::MIN as int {
        (s + ((usize::MAX as int) + 1)) as isize
    } else {
        s as isize
    }
}

/// Total, width-independent two's-complement wrapping subtraction matching `isize::wrapping_sub`.
pub open spec fn wrapping_sub_isize(a: isize, b: isize) -> isize {
    let s = (a as int) - (b as int);
    if s > isize::MAX as int {
        (s - ((usize::MAX as int) + 1)) as isize
    } else if s < isize::MIN as int {
        (s + ((usize::MAX as int) + 1)) as isize
    } else {
        s as isize
    }
}

/// Exact spec of `charge_delta(bytes: usize) -> isize` in `budget.rs:31-33`.
pub open spec fn charge_delta_spec(bytes: usize) -> isize {
    to_isize(bytes)
}

/// Exact spec of `credit_delta(bytes: usize) -> isize` in `budget.rs:36-38`.
pub open spec fn credit_delta_spec(bytes: usize) -> isize {
    wrapping_sub_isize(0isize, to_isize(bytes))
}

/// Exact mirror of `charge_delta(bytes: usize) -> isize` in `budget.rs:31-33`.
pub fn charge_delta(bytes: usize) -> (d: isize)
    ensures
        d == charge_delta_spec(bytes),
        bytes <= isize::MAX ==> d as int == bytes as int,
{
    if bytes <= isize::MAX as usize {
        bytes as isize
    } else {
        let off = (bytes - (isize::MAX as usize)) - 1;
        isize::MIN + (off as isize)
    }
}

/// Exact mirror of `credit_delta(bytes: usize) -> isize` in `budget.rs:36-38`.
pub fn credit_delta(bytes: usize) -> (d: isize)
    ensures
        d == credit_delta_spec(bytes),
        bytes <= isize::MAX ==> d as int == -(bytes as int),
{
    let x = charge_delta(bytes);
    0isize.wrapping_sub(x)
}

/// In two's complement, `charge_delta(bytes) + credit_delta(bytes) == 0` for every
/// `usize`, including `1 << (usize::BITS - 1)`.
pub proof fn lemma_delta_cancels_wrapping(bytes: usize)
    ensures
        wrapping_add_isize(charge_delta_spec(bytes), credit_delta_spec(bytes)) == 0isize,
{
    assert((isize::MIN as int) == -((isize::MAX as int) + 1));
    assert(((usize::MAX as int) + 1) == 2 * ((isize::MAX as int) + 1));
}

/// Adding a charge delta and immediately adding its matching credit delta preserves
/// `wrapped_net` identically for every `usize`.
proof fn lemma_wrapped_add_charge_credit(acc: isize, bytes: usize)
    ensures
        wrapping_add_isize(
            wrapping_add_isize(acc, charge_delta_spec(bytes)),
            credit_delta_spec(bytes),
        ) == acc,
{
    lemma_delta_cancels_wrapping(bytes);
}

/// In two's complement, adding `charge_delta_spec(bytes)` to `to_isize(held)` equals
/// `to_isize(held + bytes)` when `held + bytes <= usize::MAX`.
proof fn lemma_wrapped_charge_matches_held(held: usize, bytes: usize)
    requires
        (held as int) + (bytes as int) <= usize::MAX as int,
    ensures
        wrapping_add_isize(to_isize(held), charge_delta_spec(bytes)) == to_isize((held + bytes) as usize),
{
}

/// In two's complement, adding `credit_delta_spec(bytes)` to `to_isize(held)` equals
/// `to_isize(held - bytes)` when `bytes <= held`.
proof fn lemma_wrapped_credit_matches_held(held: usize, bytes: usize)
    requires
        bytes <= held,
    ensures
        wrapping_add_isize(to_isize(held), credit_delta_spec(bytes)) == to_isize((held - bytes) as usize),
{
}

/// Ghost ledger recording unbounded `int` account traffic alongside the wrapped
/// two's-complement `isize` accumulator (mirrors `RecordingAccount` with
/// `charge_delta`/`credit_delta`).
pub struct GhostAccount {
    pub charges: int,
    pub credits: int,
    pub charged_bytes: int,
    pub credited_bytes: int,
    pub wrapped_net: isize,
}

impl GhostAccount {
    pub open spec fn empty() -> GhostAccount {
        GhostAccount {
            charges: 0,
            credits: 0,
            charged_bytes: 0,
            credited_bytes: 0,
            wrapped_net: 0isize,
        }
    }

    pub open spec fn charge(self, bytes: usize) -> GhostAccount {
        GhostAccount {
            charges: self.charges + 1,
            credits: self.credits,
            charged_bytes: self.charged_bytes + (bytes as int),
            credited_bytes: self.credited_bytes,
            wrapped_net: wrapping_add_isize(self.wrapped_net, charge_delta_spec(bytes)),
        }
    }

    pub open spec fn credit(self, bytes: usize) -> GhostAccount {
        GhostAccount {
            charges: self.charges,
            credits: self.credits + 1,
            charged_bytes: self.charged_bytes,
            credited_bytes: self.credited_bytes + (bytes as int),
            wrapped_net: wrapping_add_isize(self.wrapped_net, credit_delta_spec(bytes)),
        }
    }

    pub open spec fn net(self) -> int {
        self.charged_bytes - self.credited_bytes
    }
}

/// Charging and then crediting `bytes` cancels both the unbounded `int` net and the
/// wrapping `isize` accumulator (via `lemma_delta_cancels_wrapping`).
pub proof fn lemma_charge_credit_cancel(a: GhostAccount, bytes: usize)
    ensures
        a.charge(bytes).credit(bytes).net() == a.net(),
        a.charge(bytes).credit(bytes).wrapped_net == a.wrapped_net,
{
    lemma_wrapped_add_charge_credit(a.wrapped_net, bytes);
}

/// Sum of values in a finite `Map<int, int>` of live reservations.
pub open spec fn sum_map(m: Map<int, int>) -> int
    decreases m.dom().len()
{
    if m.dom().is_empty() {
        0
    } else {
        let k = m.dom().choose();
        m[k] + sum_map(m.remove(k))
    }
}

proof fn lemma_sum_map_remove(m: Map<int, int>, k: int)
    requires
        m.contains_key(k),
    ensures
        sum_map(m) == m[k] + sum_map(m.remove(k)),
    decreases m.dom().len()
{
    let c = m.dom().choose();
    if c == k {
    } else {
        let m1 = m.remove(c);
        assert(m1.dom() =~= m.dom().remove(c));
        assert(m1.dom().len() < m.dom().len());
        assert(m1.contains_key(k));
        lemma_sum_map_remove(m1, k);
        let m2 = m.remove(k);
        assert(m2.dom() =~= m.dom().remove(k));
        assert(m2.dom().len() < m.dom().len());
        assert(m2.contains_key(c));
        lemma_sum_map_remove(m2, c);
        assert(m1.remove(k) =~= m2.remove(c));
    }
}

proof fn lemma_sum_map_insert_new(m: Map<int, int>, k: int, v: int)
    requires
        !m.contains_key(k),
    ensures
        sum_map(m.insert(k, v)) == sum_map(m) + v,
{
    let m1 = m.insert(k, v);
    assert(m1.dom() =~= m.dom().insert(k));
    assert(m1.remove(k) =~= m);
    lemma_sum_map_remove(m1, k);
}

proof fn lemma_sum_map_update(m: Map<int, int>, k: int, v: int)
    requires
        m.contains_key(k),
    ensures
        sum_map(m.insert(k, v)) == sum_map(m) - m[k] + v,
{
    let base = m.remove(k);
    lemma_sum_map_remove(m, k);
    assert(m.insert(k, v) =~= base.insert(k, v));
    assert(base.dom() =~= m.dom().remove(k));
    lemma_sum_map_insert_new(base, k, v);
}

proof fn lemma_sum_map_nonneg(m: Map<int, int>)
    requires
        forall|id: int| #[trigger] m.contains_key(id) ==> m[id] >= 0,
    ensures
        sum_map(m) >= 0,
    decreases m.dom().len()
{
    if !m.dom().is_empty() {
        let k = m.dom().choose();
        lemma_sum_map_nonneg(m.remove(k));
    }
}

proof fn lemma_sum_map_ge_elem(m: Map<int, int>, k: int)
    requires
        m.contains_key(k),
        forall|id: int| #[trigger] m.contains_key(id) ==> m[id] >= 0,
    ensures
        m[k] <= sum_map(m),
{
    lemma_sum_map_remove(m, k);
    lemma_sum_map_nonneg(m.remove(k));
}

/// Sequential model of `BudgetCore<A>`.
/// `lifted` models `LIFTED.get() == Arc::as_ptr(&self.0).cast()` on the current thread
/// (held fixed per transition; thread-local push/pop is out of scope here).
pub struct BudgetCore {
    pub held: usize,
    pub limit: usize,
    pub lifted: bool,
    pub id: Ghost<int>,
    pub next_res_id: Ghost<int>,
    pub reservations: Ghost<Map<int, int>>,
    pub committed: Ghost<int>,
    pub account: Ghost<GhostAccount>,
}

/// Sequential model of `ReservationCore<A>` (mirrors `budget.rs:132-177`).
/// Note: in production, `ReservationCore` holds an `Arc` clone of `BudgetCore` and
/// releases `self.bytes` on `Drop`. Here callers pass `&mut BudgetCore` explicitly
/// and call `drop_release` (mirroring `Drop::drop`).
pub struct ReservationCore {
    pub bytes: usize,
    pub budget_id: Ghost<int>,
    pub res_id: Ghost<int>,
}

impl ReservationCore {
    pub open spec fn live_in(&self, budget: &BudgetCore) -> bool {
        &&& self.budget_id@ == budget.id@
        &&& budget.reservations@.contains_key(self.res_id@)
        &&& budget.reservations@[self.res_id@] == self.bytes as int
    }

    pub fn bytes(&self) -> (b: usize)
        ensures
            b == self.bytes,
    {
        self.bytes
    }

    /// Exact mirror of `ReservationCore::resize`.
    /// On refusal, both `self` and `budget` (including account counters and ledger) are untouched.
    pub fn resize(&mut self, budget: &mut BudgetCore, bytes: usize) -> (res: Result<(), AllocError>)
        requires
            old(budget).inv(),
            old(self).live_in(old(budget)),
            bytes <= isize::MAX,
            old(self).bytes <= isize::MAX,
        ensures
            final(budget).inv(),
            final(budget).id@ == old(budget).id@,
            final(budget).limit == old(budget).limit,
            final(budget).lifted == old(budget).lifted,
            final(budget).committed@ == old(budget).committed@,
            match res {
                Ok(()) => {
                    &&& final(self).live_in(final(budget))
                    &&& final(self).bytes == bytes
                    &&& final(self).budget_id@ == old(self).budget_id@
                    &&& final(self).res_id@ == old(self).res_id@
                    &&& (final(budget).held as int)
                        == (old(budget).held as int) - (old(self).bytes as int) + (bytes as int)
                    &&& final(self).bytes <= final(budget).held
                    &&& final(budget).reservations@
                        == old(budget).reservations@.insert(old(self).res_id@, bytes as int)
                    &&& (bytes <= old(self).bytes || old(budget).lifted || final(budget).held <= old(budget).limit)
                    &&& (bytes == old(self).bytes ==> final(budget).account@ == old(budget).account@)
                    &&& (bytes > old(self).bytes ==>
                        final(budget).account@ == old(budget).account@.charge((bytes - old(self).bytes) as usize))
                    &&& (bytes < old(self).bytes ==>
                        final(budget).account@ == old(budget).account@.credit((old(self).bytes - bytes) as usize))
                }
                Err(AllocError) => {
                    &&& bytes > old(self).bytes
                    &&& ((old(budget).held as int) + ((bytes - old(self).bytes) as int) > usize::MAX as int
                        || (!old(budget).lifted
                            && (old(budget).held as int) + ((bytes - old(self).bytes) as int) > old(budget).limit as int))
                    &&& final(self).live_in(final(budget))
                    &&& final(self).bytes == old(self).bytes
                    &&& final(self).budget_id@ == old(self).budget_id@
                    &&& final(self).res_id@ == old(self).res_id@
                    &&& final(budget).held == old(budget).held
                    &&& final(budget).account@ == old(budget).account@
                    &&& final(budget).reservations@ == old(budget).reservations@
                }
            }
    {
        if bytes > self.bytes {
            let delta = bytes - self.bytes;
            let ghost old_res = budget.reservations@;
            let ghost rid = self.res_id@;
            let extra = budget.reserve(delta)?;
            self.absorb(extra, budget);
            proof {
                assert(budget.reservations@ =~= old_res.insert(rid, bytes as int));
            }
        } else {
            let delta = self.bytes - bytes;
            proof {
                lemma_sum_map_ge_elem(budget.reservations@, self.res_id@);
                lemma_sum_map_update(budget.reservations@, self.res_id@, bytes as int);
                budget.reservations = Ghost(budget.reservations@.insert(self.res_id@, bytes as int));
                budget.committed = Ghost(budget.committed@ + (delta as int));
            }
            budget.release_committed(delta);
            self.bytes = bytes;
        }
        Ok(())
    }

    /// Exact mirror of `ReservationCore::absorb`.
    /// Requires both reservations to belong to `budget` (mirroring
    /// `assert!(Arc::ptr_eq(&self.budget.0, &other.budget.0))`) and to be distinct live
    /// entries. Transfers `other`'s bytes into `self` without touching `held`, `limit`,
    /// `committed`, or the account sink.
    pub fn absorb(&mut self, mut other: ReservationCore, budget: &mut BudgetCore)
        requires
            old(budget).inv(),
            old(self).live_in(old(budget)),
            other.live_in(old(budget)),
            old(self).res_id@ != other.res_id@,
        ensures
            final(budget).inv(),
            final(budget).id@ == old(budget).id@,
            final(budget).limit == old(budget).limit,
            final(budget).lifted == old(budget).lifted,
            final(budget).held == old(budget).held,
            final(budget).committed@ == old(budget).committed@,
            final(budget).account@ == old(budget).account@,
            final(budget).next_res_id@ == old(budget).next_res_id@,
            final(self).budget_id@ == old(self).budget_id@,
            final(self).res_id@ == old(self).res_id@,
            final(self).bytes == old(self).bytes + other.bytes,
            final(self).bytes <= final(budget).held,
            final(self).live_in(final(budget)),
            final(budget).reservations@ == old(budget).reservations@
                .remove(other.res_id@)
                .insert(old(self).res_id@, (old(self).bytes as int) + (other.bytes as int)),
    {
        proof {
            let m0 = budget.reservations@;
            lemma_sum_map_remove(m0, other.res_id@);
            let m1 = m0.remove(other.res_id@);
            assert(m1.dom() =~= m0.dom().remove(other.res_id@));
            assert(m1.contains_key(self.res_id@));
            assert(m1[self.res_id@] == self.bytes as int);
            lemma_sum_map_ge_elem(m1, self.res_id@);
            let combined = (self.bytes as int) + (other.bytes as int);
            lemma_sum_map_update(m1, self.res_id@, combined);
            budget.reservations = Ghost(m1.insert(self.res_id@, combined));
        }
        self.bytes = self.bytes + other.bytes;
        other.bytes = 0;
    }

    /// Exact mirror of `ReservationCore::resize_past_limit`.
    /// NOTE: the no-wrap precondition is NOT enforced in production (`fetch_add` wraps).
    pub fn resize_past_limit(&mut self, budget: &mut BudgetCore, bytes: usize)
        requires
            old(budget).inv(),
            old(self).live_in(old(budget)),
            bytes <= isize::MAX,
            old(self).bytes <= isize::MAX,
            bytes <= old(self).bytes
                || (old(budget).held as int) + ((bytes - old(self).bytes) as int) <= usize::MAX as int,
        ensures
            final(budget).inv(),
            final(budget).id@ == old(budget).id@,
            final(budget).limit == old(budget).limit,
            final(budget).lifted == old(budget).lifted,
            final(budget).committed@ == old(budget).committed@,
            final(self).live_in(final(budget)),
            final(self).bytes == bytes,
            final(self).budget_id@ == old(self).budget_id@ ,
            final(self).res_id@ == old(self).res_id@,
            (final(budget).held as int)
                == (old(budget).held as int) - (old(self).bytes as int) + (bytes as int),
            final(self).bytes <= final(budget).held,
            final(budget).reservations@
                == old(budget).reservations@.insert(old(self).res_id@, bytes as int),
    {
        if bytes > self.bytes {
            let more = bytes - self.bytes;
            proof {
                lemma_sum_map_ge_elem(budget.reservations@, self.res_id@);
                lemma_wrapped_charge_matches_held(budget.held, more);
                lemma_sum_map_update(budget.reservations@, self.res_id@, bytes as int);
            }
            let _d = charge_delta(more);
            budget.held = budget.held + more;
            budget.account = Ghost(budget.account@.charge(more));
            budget.reservations = Ghost(budget.reservations@.insert(self.res_id@, bytes as int));
            self.bytes = bytes;
        } else {
            let delta = self.bytes - bytes;
            proof {
                lemma_sum_map_ge_elem(budget.reservations@, self.res_id@);
                lemma_sum_map_update(budget.reservations@, self.res_id@, bytes as int);
                budget.reservations = Ghost(budget.reservations@.insert(self.res_id@, bytes as int));
                budget.committed = Ghost(budget.committed@ + (delta as int));
            }
            budget.release_committed(delta);
            self.bytes = bytes;
            proof {
                lemma_sum_map_ge_elem(budget.reservations@, self.res_id@);
                lemma_sum_map_nonneg(budget.reservations@);
            }
        }
    }

    /// Exact mirror of `ReservationCore::commit`: moves `self.bytes` from the live
    /// reservation map into `budget.committed`, zeroes `self.bytes`, and runs the
    /// equivalent of `Drop::drop` (`release(0)`), leaving `budget.held` and
    /// `budget.account` untouched.
    pub fn commit(mut self, budget: &mut BudgetCore)
        requires
            old(budget).inv(),
            self.live_in(old(budget)),
        ensures
            final(budget).inv(),
            final(budget).id@ == old(budget).id@,
            final(budget).limit == old(budget).limit,
            final(budget).lifted == old(budget).lifted,
            final(budget).held == old(budget).held,
            final(budget).account@ == old(budget).account@,
            final(budget).next_res_id@ == old(budget).next_res_id@,
            final(budget).reservations@ == old(budget).reservations@.remove(self.res_id@),
            final(budget).committed@ == old(budget).committed@ + (self.bytes as int),
    {
        let ghost committed_bytes = self.bytes as int;
        proof {
            lemma_sum_map_remove(budget.reservations@, self.res_id@);
            budget.reservations = Ghost(budget.reservations@.remove(self.res_id@));
            budget.committed = Ghost(budget.committed@ + committed_bytes);
        }
        self.bytes = 0;
        // Mirrors `Drop::drop` after `self.bytes = 0`: releases 0 bytes (no-op).
        budget.release_committed(self.bytes);
    }

    /// Exact mirror of `Drop for ReservationCore`.
    pub fn drop_release(self, budget: &mut BudgetCore)
        requires
            old(budget).inv(),
            self.live_in(old(budget)),
            self.bytes <= isize::MAX,
        ensures
            final(budget).inv(),
            final(budget).id@ == old(budget).id@,
            final(budget).limit == old(budget).limit,
            final(budget).lifted == old(budget).lifted,
            final(budget).held == old(budget).held - self.bytes,
            final(budget).committed@ == old(budget).committed@,
            final(budget).reservations@ == old(budget).reservations@.remove(self.res_id@),
            self.bytes == 0 ==> final(budget).account@ == old(budget).account@,
            self.bytes != 0 ==> final(budget).account@ == old(budget).account@.credit(self.bytes),
    {
        proof {
            lemma_sum_map_remove(budget.reservations@, self.res_id@);
            lemma_sum_map_nonneg(budget.reservations@.remove(self.res_id@));
            budget.reservations = Ghost(budget.reservations@.remove(self.res_id@));
            budget.committed = Ghost(budget.committed@ + (self.bytes as int));
        }
        budget.release_committed(self.bytes);
    }
}

impl BudgetCore {
    pub open spec fn inv(&self) -> bool {
        &&& forall|id: int| #[trigger] self.reservations@.contains_key(id) ==>
            id < self.next_res_id@ && self.reservations@[id] >= 0
        &&& self.committed@ >= 0
        &&& sum_map(self.reservations@) + self.committed@ == self.held as int
        &&& self.account@.net() == self.held as int
        &&& self.account@.wrapped_net == to_isize(self.held)
        &&& self.account@.charged_bytes >= self.account@.credited_bytes
        &&& self.account@.charges >= 0
        &&& self.account@.credits >= 0
    }

    pub fn new(limit: usize, id: Ghost<int>) -> (b: Self)
        ensures
            b.inv(),
            b.id@ == id@,
            b.held == 0,
            b.limit == limit,
            !b.lifted,
            b.reservations@ == Map::<int, int>::empty(),
            b.committed@ == 0,
            b.account@ == GhostAccount::empty(),
    {
        let b = BudgetCore {
            held: 0,
            limit,
            lifted: false,
            id,
            next_res_id: Ghost(0),
            reservations: Ghost(Map::empty()),
            committed: Ghost(0),
            account: Ghost(GhostAccount::empty()),
        };
        proof {
            assert(b.reservations@.dom() =~= Set::<int>::empty());
            assert(sum_map(b.reservations@) == 0);
        }
        b
    }

    pub fn held(&self) -> (h: usize)
        requires
            self.inv(),
        ensures
            h == self.held,
            h as int == self.account@.net(),
            to_isize(h) == self.account@.wrapped_net,
    {
        self.held
    }

    pub fn limit(&self) -> (l: usize)
        ensures
            l == self.limit,
    {
        self.limit
    }

    /// Lowering the limit never revokes existing allocations; it refuses further growth.
    pub fn set_limit(&mut self, limit: usize)
        requires
            old(self).inv(),
        ensures
            final(self).inv(),
            final(self).id@ == old(self).id@,
            final(self).limit == limit,
            final(self).held == old(self).held,
            final(self).lifted == old(self).lifted,
            final(self).reservations@ == old(self).reservations@,
            final(self).committed@ == old(self).committed@,
            final(self).next_res_id@ == old(self).next_res_id@,
            final(self).account@ == old(self).account@,
    {
        self.limit = limit;
    }

    pub fn headroom(&self) -> (h: usize)
        requires
            self.inv(),
        ensures
            self.lifted ==> h == usize::MAX,
            !self.lifted && self.held >= self.limit ==> h == 0,
            !self.lifted && self.held < self.limit ==> h == self.limit - self.held,
    {
        if self.lifted {
            usize::MAX
        } else if self.limit > self.held {
            self.limit - self.held
        } else {
            0
        }
    }

    /// Exact mirror of `BudgetCore::reserve` (sequential CAS step).
    /// Requires `bytes <= isize::MAX` so signed `charge_delta(bytes)` matches `+bytes`
    /// in the unbounded `int` ledger without sign-bit wrap.
    pub fn reserve(&mut self, bytes: usize) -> (res: Result<ReservationCore, AllocError>)
        requires
            old(self).inv(),
            bytes <= isize::MAX,
        ensures
            final(self).inv(),
            final(self).id@ == old(self).id@,
            final(self).limit == old(self).limit,
            final(self).lifted == old(self).lifted,
            final(self).committed@ == old(self).committed@,
            match res {
                Ok(r) => {
                    &&& r.bytes == bytes
                    &&& r.budget_id@ == old(self).id@
                    &&& r.res_id@ == old(self).next_res_id@
                    &&& r.live_in(final(self))
                    &&& final(self).next_res_id@ == old(self).next_res_id@ + 1
                    &&& final(self).reservations@
                        == old(self).reservations@.insert(old(self).next_res_id@, bytes as int)
                    &&& (old(self).held as int) + (bytes as int) <= usize::MAX as int
                    &&& final(self).held == old(self).held + bytes
                    &&& (bytes == 0 || old(self).lifted || final(self).held <= old(self).limit)
                    &&& (bytes == 0 ==> final(self).account@ == old(self).account@)
                    &&& (bytes != 0 ==> final(self).account@ == old(self).account@.charge(bytes))
                }
                Err(AllocError) => {
                    &&& bytes != 0
                    &&& ((old(self).held as int) + (bytes as int) > usize::MAX as int
                        || (!old(self).lifted && (old(self).held as int) + (bytes as int) > old(self).limit as int))
                    &&& final(self).held == old(self).held
                    &&& final(self).account@ == old(self).account@
                    &&& final(self).reservations@ == old(self).reservations@
                    &&& final(self).next_res_id@ == old(self).next_res_id@
                }
            }
    {
        if bytes != 0 {
            let held = self.held;
            let next = match held.checked_add(bytes) {
                Some(n) if n <= self.limit || self.lifted => n,
                _ => return Err(AllocError),
            };
            proof {
                lemma_wrapped_charge_matches_held(held, bytes);
            }
            let _d = charge_delta(bytes);
            self.held = next;
            self.account = Ghost(self.account@.charge(bytes));
        }
        let ghost rid = self.next_res_id@;
        proof {
            assert(!self.reservations@.contains_key(rid));
            lemma_sum_map_insert_new(self.reservations@, rid, bytes as int);
            self.reservations = Ghost(self.reservations@.insert(rid, bytes as int));
            self.next_res_id = Ghost(rid + 1);
        }
        Ok(ReservationCore { bytes, budget_id: self.id, res_id: Ghost(rid) })
    }

    /// Exact mirror of `BudgetCore::release` for committed allocation bytes.
    /// Requires `bytes <= self.committed@` (proving committed releases cannot eat
    /// into live reservations or underflow `held`) and `bytes <= isize::MAX`.
    pub fn release_committed(&mut self, bytes: usize)
        requires
            old(self).inv(),
            bytes as int <= old(self).committed@,
            bytes <= isize::MAX,
        ensures
            final(self).inv(),
            final(self).id@ == old(self).id@,
            final(self).limit == old(self).limit,
            final(self).lifted == old(self).lifted,
            final(self).held == old(self).held - bytes,
            final(self).reservations@ == old(self).reservations@,
            final(self).next_res_id@ == old(self).next_res_id@,
            final(self).committed@ == old(self).committed@ - (bytes as int),
            bytes == 0 ==> final(self).account@ == old(self).account@,
            bytes != 0 ==> final(self).account@ == old(self).account@.credit(bytes),
    {
        if bytes != 0 {
            proof {
                lemma_sum_map_nonneg(self.reservations@);
                lemma_wrapped_credit_matches_held(self.held, bytes);
            }
            let _d = credit_delta(bytes);
            self.held = self.held - bytes;
            self.committed = Ghost(self.committed@ - (bytes as int));
            self.account = Ghost(self.account@.credit(bytes));
        }
    }
}

/// Unbounded conservation theorem: for any `n` arbitrary reservations created in sequence
/// (each `<= isize::MAX`, succeeding iff within limit and no overflow, leaving state
/// unchanged on error) and then released, `held` tracks the exact live sum and returns
/// to 0 with exact unbounded account balance (`net == 0`) and wrapped `isize` balance (`0`).
pub fn verify_unbounded_reserve_and_release_all(limit: usize, reqs: &Vec<usize>)
    requires
        forall|i: int| 0 <= i < reqs.len() ==> (#[trigger] reqs[i]) <= isize::MAX,
{
    let mut budget = BudgetCore::new(limit, Ghost(0));
    let mut active: Vec<ReservationCore> = Vec::new();

    let mut i: usize = 0;
    while i < reqs.len()
        invariant
            budget.inv(),
            budget.id@ == 0,
            budget.limit == limit,
            !budget.lifted,
            budget.committed@ == 0,
            budget.held <= limit,
            forall|k: int| 0 <= k < reqs.len() ==> (#[trigger] reqs[k]) <= isize::MAX,
            forall|k: int| 0 <= k < active.len() ==> (#[trigger] active[k]).live_in(&budget),
            forall|k: int| 0 <= k < active.len() ==> (#[trigger] active[k]).bytes <= isize::MAX,
            forall|j: int, k: int| 0 <= j < k < active.len() ==>
                (#[trigger] active[j]).res_id@ != (#[trigger] active[k]).res_id@,
            forall|id: int| #[trigger] budget.reservations@.contains_key(id) ==>
                exists|k: int| 0 <= k < active.len() && (#[trigger] active[k]).res_id@ == id,
        decreases reqs.len() - i
    {
        let req = reqs[i];
        match budget.reserve(req) {
            Ok(r) => {
                let ghost old_res = budget.reservations@;
                let ghost old_active = active@;
                let ghost rid = r.res_id@;
                active.push(r);
                proof {
                    assert forall|id: int| #[trigger] budget.reservations@.contains_key(id)
                        implies exists|k: int| 0 <= k < active.len() && (#[trigger] active[k]).res_id@ == id by {
                        if id == rid {
                            let last = active.len() - 1;
                            assert(active[last].res_id@ == rid);
                        } else {
                            assert(old_res.contains_key(id));
                            let k = choose|k: int| 0 <= k < old_active.len() && (#[trigger] old_active[k]).res_id@ == id;
                            assert(0 <= k < active.len() && active[k].res_id@ == id);
                        }
                    };
                }
            }
            Err(_) => {}
        }
        i += 1;
    }
    verify_release_all(&mut budget, &mut active);
    assert(budget.held == 0);
    assert(budget.account@.net() == 0);
    assert(budget.account@.wrapped_net == 0isize);
}

/// Unbounded release conservation: given a live budget whose `active` reservations
/// account for every entry in `budget.reservations@` (with `committed == 0`), releasing
/// them all returns `held == 0`, `account.net() == 0`, `account.wrapped_net == 0`, and
/// an empty reservation map.
pub fn verify_release_all(budget: &mut BudgetCore, active: &mut Vec<ReservationCore>)
    requires
        old(budget).inv(),
        old(budget).committed@ == 0,
        forall|k: int| 0 <= k < old(active).len() ==> (#[trigger] old(active)[k]).live_in(old(budget)),
        forall|k: int| 0 <= k < old(active).len() ==> (#[trigger] old(active)[k]).bytes <= isize::MAX,
        forall|j: int, k: int| 0 <= j < k < old(active).len() ==>
            (#[trigger] old(active)[j]).res_id@ != (#[trigger] old(active)[k]).res_id@,
        forall|id: int| #[trigger] old(budget).reservations@.contains_key(id) ==>
            exists|k: int| 0 <= k < old(active).len() && (#[trigger] old(active)[k]).res_id@ == id,
    ensures
        final(budget).inv(),
        final(budget).held == 0,
        final(budget).account@.net() == 0,
        final(budget).account@.wrapped_net == 0isize,
        final(budget).reservations@ == Map::<int, int>::empty(),
        final(active).len() == 0,
{
    while active.len() > 0
        invariant
            budget.inv(),
            budget.committed@ == 0,
            forall|k: int| 0 <= k < active.len() ==> (#[trigger] active[k]).live_in(budget),
            forall|k: int| 0 <= k < active.len() ==> (#[trigger] active[k]).bytes <= isize::MAX,
            forall|j: int, k: int| 0 <= j < k < active.len() ==>
                (#[trigger] active[j]).res_id@ != (#[trigger] active[k]).res_id@,
            forall|id: int| #[trigger] budget.reservations@.contains_key(id) ==>
                exists|k: int| 0 <= k < active.len() && (#[trigger] active[k]).res_id@ == id,
        decreases active.len()
    {
        let ghost old_active = active@;
        let ghost old_res = budget.reservations@;
        let r = active.pop().unwrap();
        let ghost rid = r.res_id@;
        proof {
            assert(forall|k: int| 0 <= k < active.len() ==> (#[trigger] active[k]).res_id@ != rid);
        }
        r.drop_release(budget);
        proof {
            assert forall|id: int| #[trigger] budget.reservations@.contains_key(id)
                implies exists|k: int| 0 <= k < active.len() && (#[trigger] active[k]).res_id@ == id by {
                assert(id != rid);
                assert(old_res.contains_key(id));
                let k = choose|k: int| 0 <= k < old_active.len() && (#[trigger] old_active[k]).res_id@ == id;
                assert(k != old_active.len() - 1);
                assert(0 <= k < active.len() && active[k].res_id@ == id);
            };
        }
    }
    proof {
        assert forall|id: int| !budget.reservations@.contains_key(id) by {};
        assert(budget.reservations@ =~= Map::<int, int>::empty());
        assert(sum_map(budget.reservations@) == 0);
    }
}

} // verus!

fn main() {}
