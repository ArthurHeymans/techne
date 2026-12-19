//! Unbounded Verus verification of `Builder::push` and `ChangeSet::map` from
//! `crates/techne-text/src/change.rs`.
//!
//! Why this file mirrors `ChangeSet` instead of `#[path]`-including `change.rs`:
//! `change.rs` depends on `ropey::Rope`, `String`, `std::error::Error`, and iterator
//! combinators (`peekable`, `from_fn`) that Verus does not accept directly.
//! This model replaces `Op::Insert(String)` with length-only `Op::Insert(usize)` and
//! verifies only `Builder::push` and `ChangeSet::map` (not `from_edits`, `map_pos`,
//! `invert`, `compose`, `edits`, or string-content preservation).

use vstd::prelude::*;

verus! {

#[derive(PartialEq, Eq)]
pub enum Op {
    Retain(usize),
    Delete(usize),
    /// Byte length of the inserted text (`s.len()` in `change.rs`).
    Insert(usize),
}

#[derive(PartialEq, Eq)]
pub enum Assoc {
    Before,
    After,
}

pub open spec fn op_len(op: Op) -> nat {
    match op {
        Op::Retain(n) | Op::Delete(n) | Op::Insert(n) => n as nat,
    }
}

pub open spec fn op_before(op: Op) -> nat {
    match op {
        Op::Retain(n) | Op::Delete(n) => n as nat,
        Op::Insert(_) => 0,
    }
}

pub open spec fn op_after(op: Op) -> nat {
    match op {
        Op::Retain(n) | Op::Insert(n) => n as nat,
        Op::Delete(_) => 0,
    }
}

pub open spec fn same_kind(a: Op, b: Op) -> bool {
    match (a, b) {
        (Op::Retain(_), Op::Retain(_)) => true,
        (Op::Delete(_), Op::Delete(_)) => true,
        (Op::Insert(_), Op::Insert(_)) => true,
        _ => false,
    }
}

/// Adjacent pair order allowed in canonical form:
/// no two adjacent ops of one kind, and never `Delete` followed by `Insert`.
pub open spec fn valid_pair(a: Op, b: Op) -> bool {
    !same_kind(a, b) && !matches!((a, b), (Op::Delete(_), Op::Insert(_)))
}

pub open spec fn is_canonical(ops: Seq<Op>) -> bool {
    &&& forall|i: int| 0 <= i < ops.len() ==> op_len(#[trigger] ops[i]) > 0
    &&& forall|i: int| 0 <= i < ops.len() - 1 ==> valid_pair(#[trigger] ops[i], ops[i + 1])
}

pub open spec fn sum_before_prefix(ops: Seq<Op>, k: int) -> nat
    recommends 0 <= k <= ops.len()
    decreases k
{
    if k <= 0 {
        0
    } else {
        sum_before_prefix(ops, k - 1) + op_before(ops[k - 1])
    }
}

pub open spec fn sum_after_prefix(ops: Seq<Op>, k: int) -> nat
    recommends 0 <= k <= ops.len()
    decreases k
{
    if k <= 0 {
        0
    } else {
        sum_after_prefix(ops, k - 1) + op_after(ops[k - 1])
    }
}

pub open spec fn sum_before(ops: Seq<Op>) -> nat {
    sum_before_prefix(ops, ops.len() as int)
}

pub open spec fn sum_after(ops: Seq<Op>) -> nat {
    sum_after_prefix(ops, ops.len() as int)
}

proof fn lemma_sum_prefix_push(s: Seq<Op>, op: Op, k: int)
    requires
        0 <= k <= s.len(),
    ensures
        sum_before_prefix(s.push(op), k) == sum_before_prefix(s, k),
        sum_after_prefix(s.push(op), k) == sum_after_prefix(s, k),
    decreases k
{
    if k > 0 {
        lemma_sum_prefix_push(s, op, k - 1);
    }
}

proof fn lemma_sum_push(s: Seq<Op>, op: Op)
    ensures
        sum_before(s.push(op)) == sum_before(s) + op_before(op),
        sum_after(s.push(op)) == sum_after(s) + op_after(op),
{
    let t = s.push(op);
    lemma_sum_prefix_push(s, op, s.len() as int);
    assert(t[s.len() as int] == op);
}

proof fn lemma_prefix_monotone(ops: Seq<Op>, a: int, b: int)
    requires 0 <= a <= b <= ops.len()
    ensures
        sum_before_prefix(ops, a) <= sum_before_prefix(ops, b),
        sum_after_prefix(ops, a) <= sum_after_prefix(ops, b),
    decreases b - a
{
    if a < b {
        lemma_prefix_monotone(ops, a, b - 1);
    }
}

proof fn lemma_canonical_push(s: Seq<Op>, op: Op)
    requires
        is_canonical(s),
        op_len(op) > 0,
        s.len() == 0 || valid_pair(s.last(), op),
    ensures
        is_canonical(s.push(op)),
{
    let t = s.push(op);
    assert forall|i: int| 0 <= i < t.len() - 1
        implies valid_pair(#[trigger] t[i], t[i + 1]) by {
        if i == t.len() - 2 {
            assert(t[i] == s.last());
            assert(t[i + 1] == op);
        } else {
            assert(t[i] == s[i]);
            assert(t[i + 1] == s[i + 1]);
        }
    };
}

proof fn lemma_canonical_replace_last(s: Seq<Op>, op: Op)
    requires
        s.len() > 0,
        is_canonical(s),
        op_len(op) > 0,
        same_kind(s.last(), op),
    ensures
        is_canonical(s.drop_last().push(op)),
{
    let p = s.drop_last();
    let t = p.push(op);
    assert forall|i: int| 0 <= i < t.len() - 1
        implies valid_pair(#[trigger] t[i], t[i + 1]) by {
        if i == t.len() - 2 {
            assert(valid_pair(s[i], s[i + 1]));
            assert(t[i] == s[i]);
            assert(t[i + 1] == op);
        } else {
            assert(t[i] == s[i]);
            assert(t[i + 1] == s[i + 1]);
        }
    };
}

pub struct Builder {
    pub ops: Vec<Op>,
    pub len_before: usize,
    pub len_after: usize,
}

impl Builder {
    pub open spec fn inv(&self) -> bool {
        &&& is_canonical(self.ops@)
        &&& self.len_before as nat == sum_before(self.ops@)
        &&& self.len_after as nat == sum_after(self.ops@)
    }

    pub fn new() -> (b: Self)
        ensures
            b.inv(),
            b.ops.len() == 0,
            b.len_before == 0,
            b.len_after == 0,
    {
        Builder { ops: Vec::new(), len_before: 0, len_after: 0 }
    }

    /// Length-only mirror of `Builder::push` in `crates/techne-text/src/change.rs:362-387`.
    /// Preserves canonical form and exact `len_before`/`len_after` sums for every sequence
    /// of ops (unbounded length).
    pub fn push(&mut self, op: Op)
        requires
            old(self).inv(),
            (old(self).len_before as int) + (op_before(op) as int) <= usize::MAX as int,
            (old(self).len_after as int) + (op_after(op) as int) <= usize::MAX as int,
        ensures
            final(self).inv(),
            final(self).len_before as nat == old(self).len_before as nat + op_before(op),
            final(self).len_after as nat == old(self).len_after as nat + op_after(op),
    {
        match op {
            Op::Retain(0) | Op::Delete(0) | Op::Insert(0) => return,
            Op::Retain(n) => {
                self.len_before += n;
                self.len_after += n;
            }
            Op::Delete(n) => self.len_before += n,
            Op::Insert(n) => self.len_after += n,
        }

        let ghost before_ops = self.ops@;
        if self.ops.len() == 0 {
            proof {
                lemma_sum_push(before_ops, op);
                lemma_canonical_push(before_ops, op);
            }
            self.ops.push(op);
            return;
        }

        let last = self.ops.pop().unwrap();
        let ghost base = self.ops@;
        proof {
            assert(before_ops =~= base.push(last));
            lemma_sum_push(base, last);
            assert(op_before(last) <= sum_before(before_ops));
            assert(op_after(last) <= sum_after(before_ops));
            assert(is_canonical(base));
        }

        match (last, op) {
            (Op::Retain(a), Op::Retain(b)) => {
                proof {
                    lemma_canonical_replace_last(before_ops, Op::Retain((a + b) as usize));
                    lemma_sum_push(base, Op::Retain((a + b) as usize));
                }
                self.ops.push(Op::Retain(a + b));
                assert(self.inv());
            }
            (Op::Delete(a), Op::Delete(b)) => {
                proof {
                    lemma_canonical_replace_last(before_ops, Op::Delete((a + b) as usize));
                    lemma_sum_push(base, Op::Delete((a + b) as usize));
                }
                self.ops.push(Op::Delete(a + b));
                assert(self.inv());
            }
            (Op::Insert(a), Op::Insert(b)) => {
                proof {
                    lemma_canonical_replace_last(before_ops, Op::Insert((a + b) as usize));
                    lemma_sum_push(base, Op::Insert((a + b) as usize));
                }
                self.ops.push(Op::Insert(a + b));
                assert(self.inv());
            }
            (Op::Delete(del_n), Op::Insert(ins_n)) => {
                // An insertion goes before a deletion at the same position.
                if self.ops.len() > 0 {
                    let prev = self.ops.pop().unwrap();
                    let ghost prefix = self.ops@;
                    match prev {
                        Op::Insert(a) => {
                            proof {
                                assert(base =~= prefix.push(Op::Insert(a)));
                                lemma_sum_push(prefix, Op::Insert(a));
                                assert(a + ins_n <= usize::MAX);
                                lemma_canonical_replace_last(base, Op::Insert((a + ins_n) as usize));
                                lemma_sum_push(prefix, Op::Insert((a + ins_n) as usize));
                            }
                            self.ops.push(Op::Insert(a + ins_n));
                        }
                        other => {
                            proof {
                                assert(base =~= prefix.push(other));
                                assert(valid_pair(other, Op::Delete(del_n)));
                                assert(matches!(other, Op::Retain(_)));
                                assert(valid_pair(base.last(), Op::Insert(ins_n)));
                                lemma_canonical_push(base, Op::Insert(ins_n));
                                lemma_sum_push(base, Op::Insert(ins_n));
                            }
                            self.ops.push(other);
                            self.ops.push(Op::Insert(ins_n));
                        }
                    }
                } else {
                    proof {
                        lemma_canonical_push(base, Op::Insert(ins_n));
                        lemma_sum_push(base, Op::Insert(ins_n));
                    }
                    self.ops.push(Op::Insert(ins_n));
                }
                let ghost s_ins = self.ops@;
                proof {
                    assert(sum_before(s_ins) == sum_before(base));
                    assert(sum_after(s_ins) == sum_after(base) + (ins_n as nat));
                    assert(match s_ins.last() { Op::Insert(_) => true, _ => false });
                    assert(valid_pair(s_ins.last(), Op::Delete(del_n)));
                    lemma_canonical_push(s_ins, Op::Delete(del_n));
                    lemma_sum_push(s_ins, Op::Delete(del_n));
                }
                self.ops.push(Op::Delete(del_n));
                assert(self.inv());
            }
            (prev, next) => {
                proof {
                    lemma_canonical_push(before_ops, next);
                    lemma_sum_push(before_ops, next);
                }
                self.ops.push(prev);
                self.ops.push(next);
                assert(self.inv());
            }
        }
    }
}

/// Recursive specification of `ChangeSet::map` starting at op index `i`.
pub open spec fn map_from(ops: Seq<Op>, i: int, pos: int, assoc: Assoc) -> (int, bool)
    decreases ops.len() - i
{
    let old = sum_before_prefix(ops, i) as int;
    let new = sum_after_prefix(ops, i) as int;
    if i < 0 || i >= ops.len() {
        (new + (pos - old), false)
    } else {
        match ops[i] {
            Op::Retain(n) => {
                if old + (n as int) > pos {
                    (new + (pos - old), false)
                } else {
                    map_from(ops, i + 1, pos, assoc)
                }
            }
            Op::Delete(n) => {
                if old + (n as int) > pos {
                    (new, pos > old)
                } else {
                    map_from(ops, i + 1, pos, assoc)
                }
            }
            Op::Insert(_n) => {
                if old == pos && matches!(assoc, Assoc::Before) {
                    (new, false)
                } else {
                    map_from(ops, i + 1, pos, assoc)
                }
            }
        }
    }
}

pub open spec fn map_spec(ops: Seq<Op>, pos: int, assoc: Assoc) -> (int, bool) {
    map_from(ops, 0, pos, assoc)
}

/// Declarative characterization of `deleted`: `pos` lies strictly inside some
/// `Delete(n)` op's original byte range `(start, start + n)`.
/// Endpoints (`pos == start` or `pos == start + n`) return `false`.
pub open spec fn strictly_deleted_from(ops: Seq<Op>, i: int, pos: int) -> bool
    decreases ops.len() - i
{
    if i < 0 || i >= ops.len() {
        false
    } else {
        let start = sum_before_prefix(ops, i) as int;
        match ops[i] {
            Op::Delete(n) if start < pos && pos < start + (n as int) => true,
            _ => strictly_deleted_from(ops, i + 1, pos),
        }
    }
}

pub open spec fn strictly_deleted(ops: Seq<Op>, pos: int) -> bool {
    strictly_deleted_from(ops, 0, pos)
}

/// Declarative equivalence: `strictly_deleted_from(ops, i, pos)` iff some op
/// at index `k >= i` is a `Delete(n)` containing `pos` strictly inside.
proof fn lemma_strictly_deleted_equiv(ops: Seq<Op>, i: int, pos: int)
    requires
        0 <= i <= ops.len(),
    ensures
        strictly_deleted_from(ops, i, pos) <==> (exists|k: int|
            i <= k < ops.len() && match #[trigger] ops[k] {
                Op::Delete(n) => {
                    let start = sum_before_prefix(ops, k) as int;
                    start < pos && pos < start + (n as int)
                }
                _ => false,
            }),
    decreases ops.len() - i
{
    if i < ops.len() {
        lemma_strictly_deleted_equiv(ops, i + 1, pos);
        if strictly_deleted_from(ops, i, pos) {
            let start = sum_before_prefix(ops, i) as int;
            match ops[i] {
                Op::Delete(n) if start < pos && pos < start + (n as int) => {
                    assert(i <= i < ops.len());
                    assert(ops[i] == Op::Delete(n));
                }
                _ => {
                    let k = choose|k: int|
                        i + 1 <= k < ops.len() && match #[trigger] ops[k] {
                            Op::Delete(n) => {
                                let s = sum_before_prefix(ops, k) as int;
                                s < pos && pos < s + (n as int)
                            }
                            _ => false,
                        };
                    assert(i <= k < ops.len());
                }
            }
        }
    }
}

proof fn lemma_strictly_deleted_none_before(ops: Seq<Op>, i: int, pos: int)
    requires
        0 <= i <= ops.len(),
        pos <= sum_before_prefix(ops, i) as int,
    ensures
        !strictly_deleted_from(ops, i, pos),
    decreases ops.len() - i
{
    if i < ops.len() {
        lemma_prefix_monotone(ops, i, i + 1);
        lemma_strictly_deleted_none_before(ops, i + 1, pos);
    }
}

proof fn lemma_map_from_deleted(ops: Seq<Op>, i: int, pos: int, assoc: Assoc)
    requires
        0 <= i <= ops.len(),
        sum_before_prefix(ops, i) as int <= pos,
        pos <= sum_before(ops) as int,
    ensures
        map_from(ops, i, pos, assoc).1 == strictly_deleted_from(ops, i, pos),
    decreases ops.len() - i
{
    if i < ops.len() {
        let old = sum_before_prefix(ops, i) as int;
        match ops[i] {
            Op::Retain(n) => {
                if old + (n as int) > pos {
                    lemma_strictly_deleted_none_before(ops, i + 1, pos);
                } else {
                    lemma_map_from_deleted(ops, i + 1, pos, assoc);
                }
            }
            Op::Delete(n) => {
                if old + (n as int) > pos {
                    lemma_strictly_deleted_none_before(ops, i + 1, pos);
                } else {
                    lemma_map_from_deleted(ops, i + 1, pos, assoc);
                }
            }
            Op::Insert(_n) => {
                if old == pos && matches!(assoc, Assoc::Before) {
                    lemma_strictly_deleted_none_before(ops, i + 1, pos);
                } else {
                    lemma_map_from_deleted(ops, i + 1, pos, assoc);
                }
            }
        }
    }
}

proof fn lemma_map_from_ge_new(ops: Seq<Op>, i: int, pos: int, assoc: Assoc)
    requires
        0 <= i <= ops.len(),
        sum_before_prefix(ops, i) as int <= pos,
        pos <= sum_before(ops) as int,
    ensures
        map_from(ops, i, pos, assoc).0 >= sum_after_prefix(ops, i) as int,
        map_from(ops, i, pos, assoc).0 <= sum_after(ops) as int,
    decreases ops.len() - i
{
    if i < ops.len() {
        let old = sum_before_prefix(ops, i) as int;
        let new = sum_after_prefix(ops, i) as int;
        lemma_prefix_monotone(ops, i + 1, ops.len() as int);
        match ops[i] {
            Op::Retain(n) => {
                if old + (n as int) > pos {
                    assert(new + (pos - old) < new + (n as int));
                } else {
                    lemma_map_from_ge_new(ops, i + 1, pos, assoc);
                }
            }
            Op::Delete(n) => {
                if old + (n as int) > pos {
                } else {
                    lemma_map_from_ge_new(ops, i + 1, pos, assoc);
                }
            }
            Op::Insert(_n) => {
                if old == pos && matches!(assoc, Assoc::Before) {
                } else {
                    lemma_map_from_ge_new(ops, i + 1, pos, assoc);
                }
            }
        }
    }
}

proof fn lemma_map_from_monotone(ops: Seq<Op>, i: int, p1: int, p2: int, assoc: Assoc)
    requires
        0 <= i <= ops.len(),
        sum_before_prefix(ops, i) as int <= p1,
        p1 <= p2,
        p2 <= sum_before(ops) as int,
    ensures
        map_from(ops, i, p1, assoc).0 <= map_from(ops, i, p2, assoc).0,
    decreases ops.len() - i
{
    if i < ops.len() {
        let old = sum_before_prefix(ops, i) as int;
        match ops[i] {
            Op::Retain(n) => {
                if old + (n as int) > p1 {
                    if old + (n as int) <= p2 {
                        lemma_map_from_ge_new(ops, i + 1, p2, assoc);
                    }
                } else {
                    lemma_map_from_monotone(ops, i + 1, p1, p2, assoc);
                }
            }
            Op::Delete(n) => {
                if old + (n as int) > p1 {
                    if old + (n as int) <= p2 {
                        lemma_map_from_ge_new(ops, i + 1, p2, assoc);
                    }
                } else {
                    lemma_map_from_monotone(ops, i + 1, p1, p2, assoc);
                }
            }
            Op::Insert(_n) => {
                if old == p1 && matches!(assoc, Assoc::Before) {
                    lemma_map_from_ge_new(ops, i, p2, assoc);
                } else if old == p2 && matches!(assoc, Assoc::Before) {
                    // Since old <= p1 <= p2 == old, we have p1 == old too, contradiction.
                    assert(false);
                } else {
                    lemma_map_from_monotone(ops, i + 1, p1, p2, assoc);
                }
            }
        }
    }
}

proof fn lemma_map_from_assoc_le(ops: Seq<Op>, i: int, pos: int)
    requires
        0 <= i <= ops.len(),
        sum_before_prefix(ops, i) as int <= pos,
        pos <= sum_before(ops) as int,
    ensures
        map_from(ops, i, pos, Assoc::Before).0 <= map_from(ops, i, pos, Assoc::After).0,
    decreases ops.len() - i
{
    if i < ops.len() {
        let old = sum_before_prefix(ops, i) as int;
        match ops[i] {
            Op::Retain(n) => {
                if old + (n as int) <= pos {
                    lemma_map_from_assoc_le(ops, i + 1, pos);
                }
            }
            Op::Delete(n) => {
                if old + (n as int) <= pos {
                    lemma_map_from_assoc_le(ops, i + 1, pos);
                }
            }
            Op::Insert(_n) => {
                if old == pos {
                    lemma_map_from_ge_new(ops, i + 1, pos, Assoc::After);
                } else {
                    lemma_map_from_assoc_le(ops, i + 1, pos);
                }
            }
        }
    }
}

proof fn lemma_map_from_start_before(ops: Seq<Op>, i: int)
    requires
        0 <= i <= ops.len(),
        is_canonical(ops),
        sum_before_prefix(ops, i) == 0,
        sum_after_prefix(ops, i) == 0,
    ensures
        map_from(ops, i, 0, Assoc::Before) == (0int, false),
    decreases ops.len() - i
{
    if i < ops.len() {
        assert(op_len(ops[i]) > 0);
        match ops[i] {
            Op::Retain(_n) | Op::Delete(_n) | Op::Insert(_n) => {}
        }
    }
}

proof fn lemma_map_from_end_after(ops: Seq<Op>, i: int)
    requires
        0 <= i <= ops.len(),
        sum_before_prefix(ops, i) <= sum_before(ops),
    ensures
        map_from(ops, i, sum_before(ops) as int, Assoc::After) == (sum_after(ops) as int, false),
    decreases ops.len() - i
{
    if i < ops.len() {
        lemma_prefix_monotone(ops, i + 1, ops.len() as int);
        lemma_map_from_end_after(ops, i + 1);
    }
}

/// Exact mirror of `ChangeSet::map` (`crates/techne-text/src/change.rs:240-267`)
/// with length-only `Op::Insert(usize)`.
/// Proves no overflow/underflow, exact agreement with `map_spec`, bounds,
/// monotonicity, anchoring (`Assoc::Before` <= `Assoc::After` plus endpoints),
/// and exact `deleted` flag semantics (`strictly_deleted`) for every canonical
/// `ChangeSet` of any length and any `pos <= len_before`.
pub fn map(ops: &Vec<Op>, len_before: usize, len_after: usize, pos: usize, assoc: Assoc) -> (res: (usize, bool))
    requires
        is_canonical(ops@),
        len_before as nat == sum_before(ops@),
        len_after as nat == sum_after(ops@),
        pos <= len_before,
    ensures
        res.0 <= len_after,
        res.0 as int == map_spec(ops@, pos as int, assoc).0,
        res.1 == map_spec(ops@, pos as int, assoc).1,
        res.1 == strictly_deleted(ops@, pos as int),
        res.1 <==> (exists|k: int|
            0 <= k < ops@.len() && match #[trigger] ops@[k] {
                Op::Delete(n) => {
                    let start = sum_before_prefix(ops@, k) as int;
                    start < (pos as int) && (pos as int) < start + (n as int)
                }
                _ => false,
            }),
        pos == 0 && matches!(assoc, Assoc::Before) ==> res == (0usize, false),
        pos == len_before && matches!(assoc, Assoc::After) ==> res == (len_after, false),
        map_spec(ops@, pos as int, Assoc::Before).0 <= map_spec(ops@, pos as int, Assoc::After).0,
        forall|p: int| 0 <= p <= (pos as int) ==> (#[trigger] map_spec(ops@, p, assoc)).0 <= res.0 as int,
        forall|p: int| (pos as int) <= p <= (len_before as int) ==> res.0 as int <= (#[trigger] map_spec(ops@, p, assoc)).0,
{
    proof {
        lemma_map_from_deleted(ops@, 0, pos as int, assoc);
        lemma_strictly_deleted_equiv(ops@, 0, pos as int);
        lemma_map_from_assoc_le(ops@, 0, pos as int);
        if pos == 0 && matches!(assoc, Assoc::Before) {
            lemma_map_from_start_before(ops@, 0);
        }
        if pos == len_before && matches!(assoc, Assoc::After) {
            lemma_map_from_end_after(ops@, 0);
        }
        assert forall|p: int| 0 <= p <= (pos as int)
            implies (#[trigger] map_spec(ops@, p, assoc)).0 <= map_spec(ops@, pos as int, assoc).0 by {
            lemma_map_from_monotone(ops@, 0, p, pos as int, assoc);
        };
        assert forall|p: int| (pos as int) <= p <= (len_before as int)
            implies map_spec(ops@, pos as int, assoc).0 <= (#[trigger] map_spec(ops@, p, assoc)).0 by {
            lemma_map_from_monotone(ops@, 0, pos as int, p, assoc);
        };
    }
    let mut old: usize = 0;
    let mut new: usize = 0;
    let mut i: usize = 0;
    while i < ops.len()
        invariant
            0 <= i <= ops.len(),
            old <= len_before,
            new <= len_after,
            old as nat == sum_before_prefix(ops@, i as int),
            new as nat == sum_after_prefix(ops@, i as int),
            old <= pos,
            pos <= len_before,
            len_before as nat == sum_before(ops@),
            len_after as nat == sum_after(ops@),
            map_from(ops@, i as int, pos as int, assoc) == map_spec(ops@, pos as int, assoc),
            map_spec(ops@, pos as int, assoc).1 == strictly_deleted(ops@, pos as int),
            strictly_deleted(ops@, pos as int) <==> (exists|k: int|
                0 <= k < ops@.len() && match #[trigger] ops@[k] {
                    Op::Delete(n) => {
                        let start = sum_before_prefix(ops@, k) as int;
                        start < (pos as int) && (pos as int) < start + (n as int)
                    }
                    _ => false,
                }),
            map_spec(ops@, pos as int, Assoc::Before).0 <= map_spec(ops@, pos as int, Assoc::After).0,
            pos == 0 && matches!(assoc, Assoc::Before) ==> map_spec(ops@, pos as int, assoc) == (0int, false),
            pos == len_before && matches!(assoc, Assoc::After) ==> map_spec(ops@, pos as int, assoc) == (len_after as int, false),
            forall|p: int| 0 <= p <= (pos as int) ==> (#[trigger] map_spec(ops@, p, assoc)).0 <= map_spec(ops@, pos as int, assoc).0,
            forall|p: int| (pos as int) <= p <= (len_before as int) ==> map_spec(ops@, pos as int, assoc).0 <= (#[trigger] map_spec(ops@, p, assoc)).0,
        decreases ops.len() - i
    {
        proof {
            lemma_prefix_monotone(ops@, (i + 1) as int, ops@.len() as int);
        }
        match &ops[i] {
            Op::Retain(n) => {
                let n = *n;
                if old + n > pos {
                    return (new + (pos - old), false);
                }
                old += n;
                new += n;
            }
            Op::Delete(n) => {
                let n = *n;
                if old + n > pos {
                    return (new, pos > old);
                }
                old += n;
            }
            Op::Insert(n) => {
                let n = *n;
                if old == pos && matches!(assoc, Assoc::Before) {
                    return (new, false);
                }
                new += n;
            }
        }
        i += 1;
    }
    (new + (pos - old), false)
}

} // verus!

fn main() {}
