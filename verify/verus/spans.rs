//! Unbounded Verus verification of `Spans<M>` from `crates/techne-vm/src/alloc/spans.rs`
//! (used by `crates/techne-vm/src/alloc/cage.rs`).
//!
//! Single source of truth: `next_multiple_of_page`, `plan_alloc`, and `plan_free`
//! verify the exact production bodies from `crates/techne-vm/src/alloc/spans/*.rs`
//! via `include!` inside `verus! { ... }` (Verus ignores module-level `include!`,
//! so only function bodies can be included directly without adding `vstd` to Cargo).
//! Outside `verus!`, `mod _prod_sync` checks that `PAGE`, `START`, `AllocPlan`, and
//! `FreePlan` match `crates/techne-vm/src/alloc/spans.rs` at compile time.
//!
//! Still mirrored here: `SortedSpanMap` (unbounded sorted-`Vec` stand-in for
//! `BTreeMap<usize, usize>` in `cage.rs`), plus the thin `Spans` wrapper methods
//! (`new`, `largest`, `used`, `alloc_offset`, `free_offset`) carrying ghost `live` state.
//!
//! Precondition note: `free_offset`'s `len > 0`, `len <= usize::MAX - (PAGE - 1)`, and
//! live-span membership (`old(self).live@.contains((off, round_up_page(len)))`)
//! preconditions are caller obligations of `unsafe Cage::free`; production
//! `Spans::free_offset` does not check them at runtime.

use vstd::prelude::*;

verus! {

pub const PAGE: usize = 4096;
pub const START: usize = 65536; // 64 << 10

pub open spec fn aligned(x: int) -> bool {
    x % (PAGE as int) == 0
}

pub open spec fn round_up_page(len: int) -> int {
    if len == 0 {
        0
    } else {
        let r = len % (PAGE as int);
        if r == 0 { len } else { len + ((PAGE as int) - r) }
    }
}

/// Unbounded sorted-vector implementation of `SpanMap` (mirrors `BTreeMap<usize, usize>`).
/// Unlike Kani's fixed-capacity `ArraySpanMap<const N>`, this holds arbitrarily many spans.
pub struct SortedSpanMap {
    pub entries: Vec<(usize, usize)>,
}

#[verifier::opaque]
pub open spec fn seq_wf(s: Seq<(usize, usize)>) -> bool {
    &&& forall|i: int| 0 <= i < s.len() ==> {
        let (o, l) = (#[trigger] s[i]);
        l > 0 && (o as int) + (l as int) <= usize::MAX as int
    }
    &&& forall|i: int|
        0 <= i < s.len() - 1 ==> {
            let (oi, li) = (#[trigger] s[i]);
            let (oj, _lj) = s[i + 1];
            (oi as int) + (li as int) < (oj as int)
        }
}

proof fn lemma_wf_elem(s: Seq<(usize, usize)>, i: int)
    requires
        seq_wf(s),
        0 <= i < s.len(),
    ensures
        s[i].1 > 0,
        (s[i].0 as int) + (s[i].1 as int) <= usize::MAX as int,
{
    reveal(seq_wf);
}

proof fn lemma_wf_lt(s: Seq<(usize, usize)>, i: int, j: int)
    requires
        seq_wf(s),
        0 <= i < j < s.len(),
    ensures
        (s[i].0 as int) + (s[i].1 as int) < (s[j].0 as int),
    decreases j - i
{
    reveal(seq_wf);
    if i + 1 < j {
        lemma_wf_lt(s, i, j - 1);
    }
}

proof fn lemma_wf_unique_off(s: Seq<(usize, usize)>, i: int, j: int)
    requires
        seq_wf(s),
        0 <= i < s.len(),
        0 <= j < s.len(),
        s[i].0 == s[j].0,
    ensures
        i == j,
{
    if i < j {
        lemma_wf_lt(s, i, j);
    } else if j < i {
        lemma_wf_lt(s, j, i);
    }
}

#[verifier::opaque]
pub open spec fn seq_bounded(s: Seq<(usize, usize)>, top: int) -> bool {
    forall|i: int| 0 <= i < s.len() ==> {
        let (o, l) = (#[trigger] s[i]);
        &&& (o as int) >= START as int
        &&& (o as int) + (l as int) < top
        &&& aligned(o as int)
        &&& aligned(l as int)
    }
}

proof fn lemma_bounded_elem(s: Seq<(usize, usize)>, top: int, i: int)
    requires
        seq_bounded(s, top),
        0 <= i < s.len(),
    ensures
        (s[i].0 as int) >= START as int,
        (s[i].0 as int) + (s[i].1 as int) < top,
        aligned(s[i].0 as int),
        aligned(s[i].1 as int),
{
    reveal(seq_bounded);
}

pub open spec fn seq_sum_from(s: Seq<(usize, usize)>, i: int) -> int
    decreases s.len() - i
{
    if i < 0 || i >= s.len() {
        0
    } else {
        (s[i].1 as int) + seq_sum_from(s, i + 1)
    }
}

pub open spec fn seq_sum(s: Seq<(usize, usize)>) -> int {
    seq_sum_from(s, 0)
}

pub open spec fn seq_max_from(s: Seq<(usize, usize)>, i: int) -> int
    decreases s.len() - i
{
    if i < 0 || i >= s.len() {
        0
    } else {
        let rest = seq_max_from(s, i + 1);
        let cur = s[i].1 as int;
        if cur >= rest { cur } else { rest }
    }
}

pub open spec fn seq_max(s: Seq<(usize, usize)>) -> int {
    seq_max_from(s, 0)
}

#[verifier::opaque]
pub open spec fn seq_disjoint_from(s: Seq<(usize, usize)>, off: int, len: int) -> bool {
    forall|i: int| 0 <= i < s.len() ==> {
        let (o, l) = (#[trigger] s[i]);
        (o as int) + (l as int) <= off || off + len <= (o as int)
    }
}

proof fn lemma_disjoint_elem(s: Seq<(usize, usize)>, off: int, len: int, i: int)
    requires
        seq_disjoint_from(s, off, len),
        0 <= i < s.len(),
    ensures
        (s[i].0 as int) + (s[i].1 as int) <= off || off + len <= (s[i].0 as int),
{
    reveal(seq_disjoint_from);
}

proof fn lemma_sum_nonneg(s: Seq<(usize, usize)>, i: int)
    requires
        0 <= i <= s.len(),
    ensures
        seq_sum_from(s, i) >= 0,
    decreases s.len() - i
{
    if i < s.len() {
        lemma_sum_nonneg(s, i + 1);
    }
}

proof fn lemma_max_nonneg(s: Seq<(usize, usize)>, i: int)
    requires
        0 <= i <= s.len(),
    ensures
        seq_max_from(s, i) >= 0,
    decreases s.len() - i
{
    if i < s.len() {
        lemma_max_nonneg(s, i + 1);
    }
}

proof fn lemma_max_ge_each(s: Seq<(usize, usize)>, i: int, k: int)
    requires
        0 <= i <= k < s.len(),
    ensures
        seq_max_from(s, i) >= s[k].1 as int,
    decreases k - i
{
    if i < k {
        lemma_max_ge_each(s, i + 1, k);
    }
}

proof fn lemma_max_le_sum(s: Seq<(usize, usize)>, i: int)
    requires
        0 <= i <= s.len(),
        seq_wf(s),
    ensures
        seq_max_from(s, i) <= seq_sum_from(s, i),
    decreases s.len() - i
{
    if i < s.len() {
        lemma_max_le_sum(s, i + 1);
        lemma_sum_nonneg(s, i + 1);
    }
}

proof fn lemma_max_witness(s: Seq<(usize, usize)>, i: int)
    requires
        0 <= i < s.len(),
    ensures
        exists|k: int| i <= k < s.len() && (#[trigger] s[k]).1 as int == seq_max_from(s, i),
    decreases s.len() - i
{
    if i + 1 == s.len() {
        assert(s[i].1 as int == seq_max_from(s, i));
    } else {
        lemma_max_witness(s, i + 1);
        let rest = seq_max_from(s, i + 1);
        let cur = s[i].1 as int;
        if cur >= rest {
            assert(s[i].1 as int == seq_max_from(s, i));
        }
    }
}

proof fn lemma_sum_bound_by_range(s: Seq<(usize, usize)>, i: int, lo: int, hi: int)
    requires
        0 <= i <= s.len(),
        seq_wf(s),
        lo <= hi,
        forall|k: int| i <= k < s.len() ==> {
            let (o, l) = (#[trigger] s[k]);
            (o as int) >= lo && (o as int) + (l as int) <= hi
        },
    ensures
        seq_sum_from(s, i) <= hi - lo,
    decreases s.len() - i
{
    if i < s.len() {
        let (o, l) = s[i];
        assert forall|k: int| i + 1 <= k < s.len() implies {
            let (ok, lk) = (#[trigger] s[k]);
            (ok as int) >= (o as int) + (l as int) && (ok as int) + (lk as int) <= hi
        } by {
            lemma_wf_lt(s, i, k);
        };
        lemma_sum_bound_by_range(s, i + 1, (o as int) + (l as int), hi);
    }
}

proof fn lemma_sum_disjoint_plus_span(s: Seq<(usize, usize)>, i: int, lo: int, hi: int, off: int, len: int)
    requires
        0 <= i <= s.len(),
        seq_wf(s),
        lo <= hi,
        off >= lo,
        len >= 0,
        off + len <= hi,
        seq_disjoint_from(s, off, len),
        forall|k: int| i <= k < s.len() ==> {
            let (o, l) = (#[trigger] s[k]);
            (o as int) >= lo && (o as int) + (l as int) <= hi
        },
    ensures
        seq_sum_from(s, i) + len <= hi - lo,
    decreases s.len() - i
{
    if i < s.len() {
        let (o, l) = s[i];
        lemma_disjoint_elem(s, off, len, i);
        assert forall|k: int| i + 1 <= k < s.len() implies {
            let (ok, lk) = (#[trigger] s[k]);
            (ok as int) >= (o as int) + (l as int) && (ok as int) + (lk as int) <= hi
        } by {
            lemma_wf_lt(s, i, k);
        };
        if (o as int) + (l as int) <= off {
            lemma_sum_disjoint_plus_span(s, i + 1, (o as int) + (l as int), hi, off, len);
        } else {
            lemma_sum_bound_by_range(s, i + 1, (o as int) + (l as int), hi);
        }
    }
}

proof fn lemma_sum_from_same_tail(a: Seq<(usize, usize)>, b: Seq<(usize, usize)>, ia: int, ib: int)
    requires
        0 <= ia <= a.len(),
        0 <= ib <= b.len(),
        a.len() - ia == b.len() - ib,
        forall|k: int| 0 <= k < a.len() - ia ==> #[trigger] a[ia + k] == b[ib + k],
    ensures
        seq_sum_from(a, ia) == seq_sum_from(b, ib),
    decreases a.len() - ia
{
    if ia < a.len() {
        assert(a[ia + 0] == b[ib + 0]);
        assert forall|k: int| 0 <= k < a.len() - (ia + 1)
            implies #[trigger] a[ia + 1 + k] == b[ib + 1 + k] by {
            assert(a[ia + (k + 1)] == b[ib + (k + 1)]);
        };
        lemma_sum_from_same_tail(a, b, ia + 1, ib + 1);
    }
}

proof fn lemma_sum_from_remove(s: Seq<(usize, usize)>, i: int, idx: int)
    requires
        0 <= i <= idx < s.len(),
    ensures
        seq_sum_from(s.remove(idx), i) == seq_sum_from(s, i) - (s[idx].1 as int),
    decreases idx - i
{
    let r = s.remove(idx);
    if i == idx {
        assert forall|k: int| 0 <= k < s.len() - (idx + 1)
            implies #[trigger] s[idx + 1 + k] == r[idx + k] by {
            assert(r[idx + k] == s[(idx + k) + 1]);
        };
        lemma_sum_from_same_tail(s, r, idx + 1, idx);
    } else {
        lemma_sum_from_remove(s, i + 1, idx);
    }
}

proof fn lemma_sum_remove(s: Seq<(usize, usize)>, idx: int)
    requires
        0 <= idx < s.len(),
    ensures
        seq_sum(s.remove(idx)) == seq_sum(s) - (s[idx].1 as int),
{
    lemma_sum_from_remove(s, 0, idx);
}

proof fn lemma_sum_insert(s: Seq<(usize, usize)>, idx: int, v: (usize, usize))
    requires
        0 <= idx <= s.len(),
    ensures
        seq_sum(s.insert(idx, v)) == seq_sum(s) + (v.1 as int),
{
    let t = s.insert(idx, v);
    assert(t.remove(idx) =~= s);
    lemma_sum_from_remove(t, 0, idx);
}

impl SortedSpanMap {
    pub open spec fn wf(&self) -> bool {
        seq_wf(self.entries@)
    }

    pub open spec fn bounded(&self, top: int) -> bool {
        seq_bounded(self.entries@, top)
    }

    pub open spec fn sum_spec(&self) -> int {
        seq_sum(self.entries@)
    }

    pub open spec fn max_spec(&self) -> int {
        seq_max(self.entries@)
    }

    pub open spec fn disjoint_from(&self, off: int, len: int) -> bool {
        seq_disjoint_from(self.entries@, off, len)
    }

    pub fn new() -> (s: Self)
        ensures
            s.wf(),
            s.entries.len() == 0,
            s.sum_spec() == 0,
            s.max_spec() == 0,
    {
        proof { reveal(seq_wf); }
        SortedSpanMap { entries: Vec::new() }
    }

    pub fn first_fit(&self, len: usize) -> (res: Option<(usize, usize)>)
        requires
            self.wf(),
        ensures
            match res {
                Some((o, l)) => {
                    &&& l >= len
                    &&& exists|i: int|
                        0 <= i < self.entries.len()
                        && (#[trigger] self.entries[i]) == (o, l)
                        && (forall|j: int| 0 <= j < i ==> (#[trigger] self.entries[j]).1 < len)
                }
                None => forall|i: int| 0 <= i < self.entries.len() ==> (#[trigger] self.entries[i]).1 < len,
            }
    {
        let mut i: usize = 0;
        while i < self.entries.len()
            invariant
                0 <= i <= self.entries.len(),
                self.wf(),
                forall|j: int| 0 <= j < i ==> (#[trigger] self.entries[j]).1 < len,
            decreases self.entries.len() - i
        {
            let (o, l) = self.entries[i];
            if l >= len {
                return Some((o, l));
            }
            i += 1;
        }
        None
    }

    pub fn prev_before(&self, off: usize) -> (res: Option<(usize, usize)>)
        requires
            self.wf(),
        ensures
            match res {
                Some((o, l)) => {
                    &&& o < off
                    &&& exists|i: int|
                        0 <= i < self.entries.len()
                        && (#[trigger] self.entries[i]) == (o, l)
                        && (forall|j: int| i < j < self.entries.len() ==> (#[trigger] self.entries[j]).0 >= off)
                }
                None => forall|i: int| 0 <= i < self.entries.len() ==> (#[trigger] self.entries[i]).0 >= off,
            }
    {
        let mut i: usize = 0;
        let mut prev: Option<(usize, usize)> = None;
        let ghost mut prev_idx: int = -1;
        while i < self.entries.len()
            invariant
                0 <= i <= self.entries.len(),
                self.wf(),
                match prev {
                    Some((o, l)) => {
                        &&& o < off
                        &&& 0 <= prev_idx < i
                        &&& self.entries[prev_idx] == (o, l)
                        &&& forall|j: int| prev_idx < j < i ==> (#[trigger] self.entries[j]).0 >= off
                    }
                    None => forall|j: int| 0 <= j < i ==> (#[trigger] self.entries[j]).0 >= off,
                }
            decreases self.entries.len() - i
        {
            let (o, l) = self.entries[i];
            if o < off {
                prev = Some((o, l));
                proof {
                    prev_idx = i as int;
                }
            }
            i += 1;
        }
        prev
    }

    pub fn remove_span(&mut self, off: usize) -> (res: Option<usize>)
        requires
            old(self).wf(),
        ensures
            final(self).wf(),
            forall|k: int| 0 <= k < final(self).entries.len() ==> (#[trigger] final(self).entries[k]).0 != off,
            match res {
                Some(l) => {
                    &&& l > 0
                    &&& exists|idx: int|
                        0 <= idx < old(self).entries.len()
                        && (#[trigger] old(self).entries[idx]) == (off, l)
                        && final(self).entries@ == old(self).entries@.remove(idx)
                    &&& final(self).sum_spec() == old(self).sum_spec() - (l as int)
                }
                None => {
                    &&& forall|k: int| 0 <= k < old(self).entries.len() ==> (#[trigger] old(self).entries[k]).0 != off
                    &&& final(self).entries@ == old(self).entries@
                    &&& final(self).sum_spec() == old(self).sum_spec()
                }
            }
    {
        let mut i: usize = 0;
        while i < self.entries.len()
            invariant
                0 <= i <= self.entries.len(),
                self.wf(),
                self.entries@ == old(self).entries@,
                forall|j: int| 0 <= j < i ==> (#[trigger] self.entries[j]).0 != off,
            decreases self.entries.len() - i
        {
            if self.entries[i].0 == off {
                let removed = self.entries.remove(i);
                proof {
                    lemma_sum_remove(old(self).entries@, i as int);
                    lemma_wf_elem(old(self).entries@, i as int);
                    assert forall|k: int| 0 <= k < self.entries.len()
                        implies (#[trigger] self.entries[k]).0 != off by {
                        if k < i as int {
                            assert(self.entries[k] == old(self).entries[k]);
                            lemma_wf_lt(old(self).entries@, k, i as int);
                        } else {
                            assert(self.entries[k] == old(self).entries[k + 1]);
                            lemma_wf_lt(old(self).entries@, i as int, k + 1);
                            assert(old(self).entries[i as int].0 < old(self).entries[k + 1].0);
                        }
                    };
                    reveal(seq_wf);
                    assert(seq_wf(self.entries@)) by {
                        assert forall|a: int| 0 <= a < self.entries.len() - 1 implies {
                            let (oa, la) = (#[trigger] self.entries[a]);
                            let (ob, _lb) = self.entries[a + 1];
                            (oa as int) + (la as int) < (ob as int)
                        } by {
                            let oa_idx = if a < i as int { a } else { a + 1 };
                            let ob_idx = if a + 1 < i as int { a + 1 } else { a + 2 };
                            assert(self.entries[a] == old(self).entries[oa_idx]);
                            assert(self.entries[a + 1] == old(self).entries[ob_idx]);
                            lemma_wf_lt(old(self).entries@, oa_idx, ob_idx);
                        };
                    };
                }
                return Some(removed.1);
            }
            i += 1;
        }
        None
    }

    pub fn insert_span(&mut self, off: usize, len: usize)
        requires
            old(self).wf(),
            len > 0,
            (off as int) + (len as int) <= usize::MAX as int,
            forall|k: int| 0 <= k < old(self).entries.len() ==> {
                let (ok, lk) = (#[trigger] old(self).entries[k]);
                (ok as int) + (lk as int) < (off as int) || (off as int) + (len as int) < (ok as int)
            },
        ensures
            final(self).wf(),
            exists|idx: int|
                0 <= idx <= old(self).entries.len()
                && final(self).entries.len() == old(self).entries.len() + 1
                && (#[trigger] final(self).entries[idx]) == (off, len)
                && final(self).entries@ == old(self).entries@.insert(idx, (off, len)),
            final(self).sum_spec() == old(self).sum_spec() + (len as int),
    {
        let mut pos: usize = 0;
        while pos < self.entries.len() && self.entries[pos].0 < off
            invariant
                0 <= pos <= self.entries.len(),
                self.wf(),
                self.entries@ == old(self).entries@,
                forall|j: int| 0 <= j < pos ==> (#[trigger] self.entries[j]).0 < off,
            decreases self.entries.len() - pos
        {
            pos += 1;
        }
        self.entries.insert(pos, (off, len));
        proof {
            lemma_sum_insert(old(self).entries@, pos as int, (off, len));
            assert(self.entries@ == old(self).entries@.insert(pos as int, (off, len)));
            assert(self.entries[pos as int] == (off, len));
            reveal(seq_wf);
            assert(seq_wf(self.entries@)) by {
                assert forall|i: int| 0 <= i < self.entries.len() implies {
                    let (oi, li) = (#[trigger] self.entries[i]);
                    li > 0 && (oi as int) + (li as int) <= usize::MAX as int
                } by {
                    if i < pos as int {
                        assert(self.entries[i] == old(self).entries[i]);
                    } else if i == pos as int {
                        assert(self.entries[i] == (off, len));
                    } else {
                        assert(self.entries[i] == old(self).entries[i - 1]);
                    }
                };
                assert forall|i: int| 0 <= i < self.entries.len() - 1 implies {
                    let (oi, li) = (#[trigger] self.entries[i]);
                    let (oj, _lj) = self.entries[i + 1];
                    (oi as int) + (li as int) < (oj as int)
                } by {
                    if i + 1 < pos as int {
                        assert(self.entries[i] == old(self).entries[i]);
                        assert(self.entries[i + 1] == old(self).entries[i + 1]);
                    } else if i + 1 == pos as int {
                        assert(self.entries[i] == old(self).entries[i]);
                        assert(old(self).entries[i].0 < off);
                    } else if i == pos as int {
                        assert(self.entries[i + 1] == old(self).entries[i]);
                        assert(old(self).entries[i].0 >= off);
                    } else {
                        assert(self.entries[i] == old(self).entries[i - 1]);
                        assert(self.entries[i + 1] == old(self).entries[i]);
                    }
                };
            };
        }
    }

    pub fn max_len(&self) -> (m: usize)
        requires
            self.wf(),
        ensures
            m as int == self.max_spec(),
    {
        let mut m: usize = 0;
        let mut i: usize = self.entries.len();
        while i > 0
            invariant
                0 <= i <= self.entries.len(),
                m as int == seq_max_from(self.entries@, i as int),
            decreases i
        {
            i -= 1;
            let l = self.entries[i].1;
            if l > m {
                m = l;
            }
        }
        m
    }
}

pub struct AllocPlan {
    pub off: usize,
    pub top: usize,
    pub free_bytes: usize,
    pub remove: Option<usize>,
    pub insert: Option<(usize, usize)>,
}

pub struct FreePlan {
    pub top: usize,
    pub free_bytes: usize,
    pub remove_left: Option<usize>,
    pub insert: Option<(usize, usize)>,
}

pub fn next_multiple_of_page(len: usize) -> (r: usize)
    requires
        len <= usize::MAX - (PAGE - 1),
    ensures
        r as int == round_up_page(len as int),
        aligned(r as int),
        r >= len,
        r - len < PAGE,
{
    include!("../../crates/techne-vm/src/alloc/spans/next_multiple_of_page.rs")
}

pub fn plan_alloc(fit: Option<(usize, usize)>, top: usize, free_bytes: usize, len: usize, cap: usize) -> (res: Option<AllocPlan>)
    requires
        top <= cap,
        match fit {
            Some((o, l)) => l >= len && (o as int) + (len as int) <= usize::MAX as int && len <= free_bytes,
            None => true,
        },
    ensures
        match fit {
            Some((o, l)) => match res {
                Some(plan) => {
                    &&& plan.off == o
                    &&& plan.top == top
                    &&& plan.free_bytes == free_bytes - len
                    &&& plan.remove == Some(o)
                    &&& (l > len ==> plan.insert == Some(((o + len) as usize, (l - len) as usize)))
                    &&& (l == len ==> plan.insert.is_none())
                }
                None => false,
            },
            None => {
                if cap - top < len {
                    res.is_none()
                } else {
                    match res {
                        Some(plan) => {
                            &&& plan.off == top
                            &&& plan.top == top + len
                            &&& plan.free_bytes == free_bytes
                            &&& plan.remove.is_none()
                            &&& plan.insert.is_none()
                        }
                        None => false,
                    }
                }
            }
        },
{
    include!("../../crates/techne-vm/src/alloc/spans/plan_alloc.rs")
}

pub fn plan_free(
    top: usize,
    free_bytes: usize,
    mut off: usize,
    mut len: usize,
    right: Option<usize>,
    prev: Option<(usize, usize)>,
) -> (res: FreePlan)
    requires
        (free_bytes as int) + (len as int) <= usize::MAX as int,
        (off as int) + (len as int) <= top as int,
        match right {
            Some(rl) => (off as int) + (len as int) + (rl as int) <= top as int,
            None => true,
        },
        match prev {
            Some((po, pl)) => (po as int) + (pl as int) <= usize::MAX as int,
            None => true,
        },
        ({
            let right_l: int = match right { Some(rl) => rl as int, None => 0 };
            let left_l: int = match prev {
                Some((po, pl)) if (po as int) + (pl as int) == off as int => pl as int,
                _ => 0,
            };
            (len as int) + right_l + left_l <= (free_bytes as int) + (len as int)
        }),
    ensures
        ({
            let right_l: int = match right { Some(rl) => rl as int, None => 0 };
            let merged_left = match prev {
                Some((po, pl)) => (po as int) + (pl as int) == off as int,
                None => false,
            };
            let left_o: int = match prev {
                Some((po, pl)) if (po as int) + (pl as int) == off as int => po as int,
                _ => off as int,
            };
            let left_l: int = match prev {
                Some((po, pl)) if (po as int) + (pl as int) == off as int => pl as int,
                _ => 0,
            };
            let merged_len: int = (len as int) + right_l + left_l;
            let new_fb_pre: int = (free_bytes as int) + (len as int);
            &&& (merged_left ==> res.remove_left == Some(left_o as usize))
            &&& (!merged_left ==> res.remove_left.is_none())
            &&& (left_o + merged_len == top as int ==> {
                &&& res.top as int == left_o
                &&& res.free_bytes as int == new_fb_pre - merged_len
                &&& res.insert.is_none()
            })
            &&& (left_o + merged_len != top as int ==> {
                &&& res.top == top
                &&& res.free_bytes as int == new_fb_pre
                &&& res.insert == Some((left_o as usize, merged_len as usize))
            })
        }),
{
    include!("../../crates/techne-vm/src/alloc/spans/plan_free.rs")
}

pub open spec fn in_span(span: (usize, usize), x: int) -> bool {
    (span.0 as int) <= x && x < (span.0 as int) + (span.1 as int)
}

pub open spec fn spans_disjoint(a: (usize, usize), b: (usize, usize)) -> bool {
    (a.0 as int) + (a.1 as int) <= (b.0 as int)
    || (b.0 as int) + (b.1 as int) <= (a.0 as int)
}

pub open spec fn covered_by_live(live: Set<(usize, usize)>, x: int) -> bool {
    exists|a: (usize, usize)| #[trigger] live.contains(a) && in_span(a, x)
}

pub open spec fn covered_by_free(free: Seq<(usize, usize)>, x: int) -> bool {
    exists|i: int| 0 <= i < free.len() && in_span(#[trigger] free[i], x)
}

#[verifier::opaque]
pub open spec fn live_sum(live: Set<(usize, usize)>) -> int
    decreases live.len()
{
    if live.is_empty() {
        0
    } else {
        let a = live.choose();
        (a.1 as int) + live_sum(live.remove(a))
    }
}

proof fn lemma_live_sum_empty()
    ensures
        live_sum(Set::<(usize, usize)>::empty()) == 0,
{
    reveal(live_sum);
}

proof fn lemma_live_sum_remove(live: Set<(usize, usize)>, a: (usize, usize))
    requires
        live.contains(a),
    ensures
        live_sum(live) == (a.1 as int) + live_sum(live.remove(a)),
    decreases live.len()
{
    reveal(live_sum);
    let c = live.choose();
    if c != a {
        let s1 = live.remove(c);
        let s2 = live.remove(a);
        assert(s1.len() < live.len());
        assert(s2.len() < live.len());
        lemma_live_sum_remove(s1, a);
        lemma_live_sum_remove(s2, c);
        assert(s1.remove(a) =~= s2.remove(c));
    }
}

proof fn lemma_live_sum_insert(live: Set<(usize, usize)>, a: (usize, usize))
    requires
        !live.contains(a),
    ensures
        live_sum(live.insert(a)) == live_sum(live) + (a.1 as int),
{
    let s1 = live.insert(a);
    assert(s1.remove(a) =~= live);
    lemma_live_sum_remove(s1, a);
}

#[verifier::opaque]
pub open spec fn live_wf(live: Set<(usize, usize)>, top: int) -> bool {
    &&& forall|a: (usize, usize)| #[trigger] live.contains(a) ==> {
        &&& a.1 > 0
        &&& (a.0 as int) >= START as int
        &&& (a.0 as int) + (a.1 as int) <= top
        &&& aligned(a.0 as int)
        &&& aligned(a.1 as int)
    }
    &&& forall|a: (usize, usize), b: (usize, usize)|
        #[trigger] live.contains(a) && #[trigger] live.contains(b) && a != b ==>
        spans_disjoint(a, b)
}

#[verifier::opaque]
pub open spec fn live_free_disjoint(live: Set<(usize, usize)>, free: Seq<(usize, usize)>) -> bool {
    forall|a: (usize, usize)| #[trigger] live.contains(a) ==>
        seq_disjoint_from(free, a.0 as int, a.1 as int)
}

#[verifier::opaque]
pub open spec fn spans_cover_range(live: Set<(usize, usize)>, free: Seq<(usize, usize)>, top: int) -> bool {
    forall|x: int| (START as int) <= x < top ==>
        covered_by_live(live, x) || covered_by_free(free, x)
}

pub struct Spans {
    pub top: usize,
    pub free: SortedSpanMap,
    pub free_bytes: usize,
    /// Ghost set of live allocated `(off, rounded_len)` spans (positive length).
    pub live: Ghost<Set<(usize, usize)>>,
}

proof fn lemma_remove_preserves_bounded(s: Seq<(usize, usize)>, idx: int, top: int)
    requires
        0 <= idx < s.len(),
        seq_bounded(s, top),
    ensures
        seq_bounded(s.remove(idx), top),
{
    reveal(seq_bounded);
    let r = s.remove(idx);
    assert forall|k: int| 0 <= k < r.len() implies {
        let (ok, lk) = (#[trigger] r[k]);
        (ok as int) >= START as int
        && (ok as int) + (lk as int) < top
        && aligned(ok as int)
        && aligned(lk as int)
    } by {
        let src = if k < idx { k } else { k + 1 };
        assert(r[k] == s[src]);
    };
}

proof fn lemma_insert_preserves_bounded(s: Seq<(usize, usize)>, idx: int, v: (usize, usize), top: int)
    requires
        0 <= idx <= s.len(),
        seq_bounded(s, top),
        v.0 >= START,
        (v.0 as int) + (v.1 as int) < top,
        aligned(v.0 as int),
        aligned(v.1 as int),
    ensures
        seq_bounded(s.insert(idx, v), top),
{
    reveal(seq_bounded);
    let r = s.insert(idx, v);
    assert forall|k: int| 0 <= k < r.len() implies {
        let (ok, lk) = (#[trigger] r[k]);
        (ok as int) >= START as int
        && (ok as int) + (lk as int) < top
        && aligned(ok as int)
        && aligned(lk as int)
    } by {
        if k < idx {
            assert(r[k] == s[k]);
        } else if k == idx {
            assert(r[k] == v);
        } else {
            assert(r[k] == s[k - 1]);
        }
    };
}

proof fn lemma_alloc_split_proof(
    old_s: Seq<(usize, usize)>,
    idx: int,
    o: usize,
    l: usize,
    len: usize,
    top: int,
)
    requires
        seq_wf(old_s),
        seq_bounded(old_s, top),
        0 <= idx < old_s.len(),
        old_s[idx] == (o, l),
        l >= len,
        aligned(len as int),
    ensures
        seq_bounded(old_s.remove(idx), top),
        l > len ==> forall|k: int| 0 <= k < old_s.remove(idx).len() ==> {
            let (ok, lk) = (#[trigger] old_s.remove(idx)[k]);
            (ok as int) + (lk as int) < (o as int) + (len as int)
            || ((o as int) + (len as int)) + ((l as int) - (len as int)) < (ok as int)
        },
        l == len ==> seq_disjoint_from(old_s.remove(idx), o as int, len as int),
{
    let rem = old_s.remove(idx);
    lemma_remove_preserves_bounded(old_s, idx, top);
    if l > len {
        assert forall|k: int| 0 <= k < rem.len() implies {
            let (ok, lk) = (#[trigger] rem[k]);
            (ok as int) + (lk as int) < (o as int) + (len as int)
            || ((o as int) + (len as int)) + ((l as int) - (len as int)) < (ok as int)
        } by {
            let src = if k < idx { k } else { k + 1 };
            assert(rem[k] == old_s[src]);
            if src < idx {
                lemma_wf_lt(old_s, src, idx);
                assert((old_s[src].0 as int) + (old_s[src].1 as int) < (o as int));
            } else {
                lemma_wf_lt(old_s, idx, src);
                assert((o as int) + (l as int) < (old_s[src].0 as int));
            }
        };
    } else {
        reveal(seq_disjoint_from);
        assert forall|k: int| 0 <= k < rem.len() implies {
            let (ok, lk) = (#[trigger] rem[k]);
            (ok as int) + (lk as int) <= (o as int) || (o as int) + (len as int) <= (ok as int)
        } by {
            let src = if k < idx { k } else { k + 1 };
            assert(rem[k] == old_s[src]);
            if src < idx {
                lemma_wf_lt(old_s, src, idx);
                assert((old_s[src].0 as int) + (old_s[src].1 as int) < (o as int));
            } else {
                lemma_wf_lt(old_s, idx, src);
                assert((o as int) + (l as int) < (old_s[src].0 as int));
            }
        };
    }
}

proof fn lemma_alloc_split_disjoint_after_insert(
    old_s: Seq<(usize, usize)>,
    idx: int,
    ins_idx: int,
    o: usize,
    l: usize,
    len: usize,
)
    requires
        seq_wf(old_s),
        0 <= idx < old_s.len(),
        old_s[idx] == (o, l),
        l > len,
        0 <= ins_idx <= old_s.remove(idx).len(),
    ensures
        seq_disjoint_from(
            old_s.remove(idx).insert(ins_idx, ((o + len) as usize, (l - len) as usize)),
            o as int,
            len as int,
        ),
{
    let r = old_s.remove(idx);
    let t = r.insert(ins_idx, ((o + len) as usize, (l - len) as usize));
    lemma_wf_elem(old_s, idx);
    assert((o as int) + (len as int) <= usize::MAX as int);
    reveal(seq_disjoint_from);
    assert forall|k: int| 0 <= k < t.len() implies {
        let (ok, lk) = (#[trigger] t[k]);
        (ok as int) + (lk as int) <= (o as int) || (o as int) + (len as int) <= (ok as int)
    } by {
        if k == ins_idx {
            assert(t[k] == ((o + len) as usize, (l - len) as usize));
        } else {
            let r_idx = if k < ins_idx { k } else { k - 1 };
            assert(t[k] == r[r_idx]);
            let src = if r_idx < idx { r_idx } else { r_idx + 1 };
            assert(t[k] == old_s[src]);
            if src < idx {
                lemma_wf_lt(old_s, src, idx);
            } else {
                lemma_wf_lt(old_s, idx, src);
            }
        }
    };
}

proof fn lemma_free_nonadj_helper(
    orig_s: Seq<(usize, usize)>,
    orig_off: int,
    orig_len: int,
    new_s: Seq<(usize, usize)>,
    merged_off: int,
    merged_len: int,
    right_idx: int,     // -1 if no right span removed
    left_orig_idx: int, // -1 if no left span removed
    prev_orig_idx: int, // -1 if no prev before orig_off
    prev_ar_idx: int,
)
    requires
        seq_wf(orig_s),
        orig_len > 0,
        seq_disjoint_from(orig_s, orig_off, orig_len),
        right_idx == -1 ==> (forall|i: int| 0 <= i < orig_s.len() ==> (#[trigger] orig_s[i]).0 as int != orig_off + orig_len),
        right_idx != -1 ==> (
            0 <= right_idx < orig_s.len()
            && orig_s[right_idx].0 as int == orig_off + orig_len
        ),
        left_orig_idx == -1 ==> merged_off == orig_off,
        left_orig_idx != -1 ==> (
            0 <= left_orig_idx < orig_s.len()
            && (orig_s[left_orig_idx].0 as int) + (orig_s[left_orig_idx].1 as int) == orig_off
            && merged_off == orig_s[left_orig_idx].0 as int
        ),
        merged_len == (orig_off - merged_off) + orig_len
            + (if right_idx == -1 { 0 } else { orig_s[right_idx].1 as int }),
        prev_orig_idx == -1 ==> (forall|i: int| 0 <= i < orig_s.len() && i != right_idx ==> (#[trigger] orig_s[i]).0 as int >= orig_off),
        prev_orig_idx != -1 ==> {
            &&& 0 <= prev_orig_idx < orig_s.len()
            &&& prev_orig_idx != right_idx
            &&& (orig_s[prev_orig_idx].0 as int) < orig_off
            &&& (forall|j: int| prev_orig_idx < j < orig_s.len() && j != right_idx ==> (#[trigger] orig_s[j]).0 as int >= orig_off)
            &&& (left_orig_idx == -1 ==> (orig_s[prev_orig_idx].0 as int) + (orig_s[prev_orig_idx].1 as int) != orig_off)
            &&& (left_orig_idx != -1 ==> prev_orig_idx == left_orig_idx)
        },
        forall|k: int| 0 <= k < new_s.len() ==> {
            let m = map_back_idx(k, right_idx, left_orig_idx, prev_ar_idx);
            0 <= m < orig_s.len()
            && m != right_idx
            && m != left_orig_idx
            && (#[trigger] new_s[k]) == orig_s[m]
        },
    ensures
        forall|k: int| 0 <= k < new_s.len() ==> {
            let (ok, lk) = (#[trigger] new_s[k]);
            (ok as int) + (lk as int) < merged_off || merged_off + merged_len < (ok as int)
        },
{
    assert forall|k: int| 0 <= k < new_s.len() implies {
        let (ok, lk) = (#[trigger] new_s[k]);
        (ok as int) + (lk as int) < merged_off || merged_off + merged_len < (ok as int)
    } by {
        let (ok, lk) = new_s[k];
        let m = map_back_idx(k, right_idx, left_orig_idx, prev_ar_idx);
        assert(new_s[k] == orig_s[m]);
        lemma_disjoint_elem(orig_s, orig_off, orig_len, m);
        if (ok as int) + (lk as int) <= orig_off {
            if left_orig_idx != -1 {
                if m < left_orig_idx {
                    lemma_wf_lt(orig_s, m, left_orig_idx);
                    assert((orig_s[m].0 as int) + (orig_s[m].1 as int) < (orig_s[left_orig_idx].0 as int));
                } else {
                    lemma_wf_lt(orig_s, left_orig_idx, m);
                    assert((orig_s[left_orig_idx].0 as int) + (orig_s[left_orig_idx].1 as int) < (orig_s[m].0 as int));
                    assert(false);
                }
            } else if prev_orig_idx == -1 {
                lemma_wf_elem(orig_s, m);
                assert(orig_s[m].0 as int >= orig_off);
                assert(false);
            } else if m < prev_orig_idx {
                lemma_wf_lt(orig_s, m, prev_orig_idx);
                assert((orig_s[m].0 as int) + (orig_s[m].1 as int) < (orig_s[prev_orig_idx].0 as int));
                assert((orig_s[prev_orig_idx].0 as int) < orig_off);
            } else if m == prev_orig_idx {
                assert((orig_s[prev_orig_idx].0 as int) + (orig_s[prev_orig_idx].1 as int) != orig_off);
            } else {
                lemma_wf_elem(orig_s, m);
                assert(orig_s[m].0 as int >= orig_off);
                assert(false);
            }
        } else {
            assert(orig_off + orig_len <= (ok as int));
            if right_idx == -1 {
                assert(orig_s[m].0 as int != orig_off + orig_len);
            } else if m < right_idx {
                lemma_wf_lt(orig_s, m, right_idx);
                assert((orig_s[m].0 as int) + (orig_s[m].1 as int) < (orig_s[right_idx].0 as int));
                assert(false);
            } else {
                lemma_wf_lt(orig_s, right_idx, m);
                assert((orig_s[right_idx].0 as int) + (orig_s[right_idx].1 as int) < (orig_s[m].0 as int));
            }
        }
    };
}

pub open spec fn map_back_idx(k: int, right_idx: int, left_orig_idx: int, prev_ar_idx: int) -> int {
    let ar_k = if left_orig_idx == -1 || k < prev_ar_idx { k } else { k + 1 };
    if right_idx == -1 || ar_k < right_idx { ar_k } else { ar_k + 1 }
}

proof fn lemma_free_map_back(
    orig_s: Seq<(usize, usize)>,
    after_right: Seq<(usize, usize)>,
    new_s: Seq<(usize, usize)>,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
)
    requires
        right_idx == -1 ==> after_right == orig_s,
        right_idx != -1 ==> (0 <= right_idx < orig_s.len() && after_right == orig_s.remove(right_idx)),
        left_orig_idx == -1 ==> new_s == after_right,
        left_orig_idx != -1 ==> (
            0 <= prev_ar_idx < after_right.len()
            && left_orig_idx == (if right_idx == -1 || prev_ar_idx < right_idx { prev_ar_idx } else { prev_ar_idx + 1 })
            && new_s == after_right.remove(prev_ar_idx)
        ),
    ensures
        forall|k: int| 0 <= k < new_s.len() ==> {
            let m = map_back_idx(k, right_idx, left_orig_idx, prev_ar_idx);
            0 <= m < orig_s.len()
            && m != right_idx
            && m != left_orig_idx
            && (#[trigger] new_s[k]) == orig_s[m]
        },
{
    assert forall|k: int| 0 <= k < new_s.len() implies {
        let m = map_back_idx(k, right_idx, left_orig_idx, prev_ar_idx);
        0 <= m < orig_s.len()
        && m != right_idx
        && m != left_orig_idx
        && (#[trigger] new_s[k]) == orig_s[m]
    } by {
        let ar_k = if left_orig_idx == -1 || k < prev_ar_idx { k } else { k + 1 };
        assert(new_s[k] == after_right[ar_k]);
        let m = if right_idx == -1 || ar_k < right_idx { ar_k } else { ar_k + 1 };
        assert(after_right[ar_k] == orig_s[m]);
    };
}

proof fn lemma_extract_inserted_bounded(
    pre_ins: Seq<(usize, usize)>,
    post_ins: Seq<(usize, usize)>,
    off: usize,
    len: usize,
    top: int,
)
    requires
        seq_bounded(pre_ins, top),
        off >= START,
        (off as int) + (len as int) < top,
        aligned(off as int),
        aligned(len as int),
        exists|m: int|
            0 <= m <= pre_ins.len()
            && post_ins.len() == pre_ins.len() + 1
            && (#[trigger] post_ins[m]) == (off, len)
            && post_ins == pre_ins.insert(m, (off, len)),
    ensures
        seq_bounded(post_ins, top),
{
    let ins_idx = choose|m: int|
        0 <= m <= pre_ins.len()
        && post_ins.len() == pre_ins.len() + 1
        && (#[trigger] post_ins[m]) == (off, len)
        && post_ins == pre_ins.insert(m, (off, len));
    lemma_insert_preserves_bounded(pre_ins, ins_idx, (off, len), top);
}

proof fn lemma_extract_removed(
    s: Seq<(usize, usize)>,
    after: Seq<(usize, usize)>,
    off: usize,
    l: usize,
) -> (idx: int)
    requires
        exists|i: int| 0 <= i < s.len() && s[i] == (off, l) && after == s.remove(i),
    ensures
        0 <= idx < s.len(),
        s[idx] == (off, l),
        after == s.remove(idx),
{
    choose|i: int| 0 <= i < s.len() && s[i] == (off, l) && after == s.remove(i)
}

proof fn lemma_extract_unique_removed(
    s: Seq<(usize, usize)>,
    after: Seq<(usize, usize)>,
    off: usize,
    l_found: usize,
    known_idx: int,
    known_l: usize,
)
    requires
        seq_wf(s),
        0 <= known_idx < s.len(),
        s[known_idx] == (off, known_l),
        exists|i: int| 0 <= i < s.len() && s[i] == (off, l_found) && after == s.remove(i),
    ensures
        l_found == known_l,
        after == s.remove(known_idx),
{
    let li = choose|i: int| 0 <= i < s.len() && s[i] == (off, l_found) && after == s.remove(i);
    lemma_wf_unique_off(s, li, known_idx);
}

proof fn lemma_extract_prev_orig(
    orig_s: Seq<(usize, usize)>,
    after_right: Seq<(usize, usize)>,
    right_idx: int,
    orig_off: usize,
    prev: Option<(usize, usize)>,
) -> (res: (int, int))
    requires
        right_idx == -1 ==> after_right == orig_s,
        right_idx != -1 ==> (0 <= right_idx < orig_s.len() && after_right == orig_s.remove(right_idx)),
        match prev {
            Some((po, pl)) => {
                &&& po < orig_off
                &&& exists|i: int|
                    0 <= i < after_right.len()
                    && (#[trigger] after_right[i]) == (po, pl)
                    && (forall|j: int| i < j < after_right.len() ==> (#[trigger] after_right[j]).0 >= orig_off)
            }
            None => forall|i: int| 0 <= i < after_right.len() ==> (#[trigger] after_right[i]).0 >= orig_off,
        },
    ensures
        ({
            let (prev_ar_idx, prev_orig_idx) = res;
            match prev {
                Some((po, pl)) => {
                    &&& 0 <= prev_ar_idx < after_right.len()
                    &&& after_right[prev_ar_idx] == (po, pl)
                    &&& 0 <= prev_orig_idx < orig_s.len()
                    &&& prev_orig_idx != right_idx
                    &&& prev_orig_idx == (if right_idx == -1 || prev_ar_idx < right_idx { prev_ar_idx } else { prev_ar_idx + 1 })
                    &&& orig_s[prev_orig_idx] == (po, pl)
                    &&& forall|j: int| prev_orig_idx < j < orig_s.len() && j != right_idx ==> (#[trigger] orig_s[j]).0 as int >= orig_off as int
                }
                None => {
                    &&& prev_ar_idx == -1
                    &&& prev_orig_idx == -1
                    &&& forall|j: int| 0 <= j < orig_s.len() && j != right_idx ==> (#[trigger] orig_s[j]).0 as int >= orig_off as int
                }
            }
        }),
{
    match prev {
        Some((po, pl)) => {
            let pi = choose|i: int|
                0 <= i < after_right.len()
                && (#[trigger] after_right[i]) == (po, pl)
                && (forall|j: int| i < j < after_right.len() ==> (#[trigger] after_right[j]).0 >= orig_off);
            let po_idx = if right_idx == -1 || pi < right_idx { pi } else { pi + 1 };
            assert(orig_s[po_idx] == (po, pl));
            assert forall|j: int| po_idx < j < orig_s.len() && j != right_idx
                implies (#[trigger] orig_s[j]).0 as int >= orig_off as int by {
                let ar_j = if right_idx == -1 || j < right_idx { j } else { j - 1 };
                assert(after_right[ar_j] == orig_s[j]);
                assert(pi < ar_j);
            };
            (pi, po_idx)
        }
        None => {
            assert forall|j: int| 0 <= j < orig_s.len() && j != right_idx
                implies (#[trigger] orig_s[j]).0 as int >= orig_off as int by {
                let ar_j = if right_idx == -1 || j < right_idx { j } else { j - 1 };
                assert(after_right[ar_j] == orig_s[j]);
            };
            (-1, -1)
        }
    }
}

proof fn lemma_free_check_shrink(
    s: Seq<(usize, usize)>,
    off: int,
    len: int,
    top: int,
)
    requires
        seq_bounded(s, top),
        off >= START,
        aligned(off),
        aligned(len),
        off + len == top,
        forall|k: int| 0 <= k < s.len() ==> {
            let (ok, lk) = (#[trigger] s[k]);
            (ok as int) + (lk as int) < off || off + len < (ok as int)
        },
    ensures
        seq_bounded(s, off),
{
    reveal(seq_bounded);
    assert forall|k: int| 0 <= k < s.len() implies {
        let (ok, lk) = (#[trigger] s[k]);
        (ok as int) >= START as int
        && (ok as int) + (lk as int) < off
        && aligned(ok as int)
        && aligned(lk as int)
    } by {
        let (ok, lk) = s[k];
        assert((ok as int) + (lk as int) < off || off + len < (ok as int));
        assert((ok as int) + (lk as int) < top);
    };
}

proof fn lemma_sum_disjoint_bounded(
    s: Seq<(usize, usize)>,
    top: int,
    off: int,
    len: int,
)
    requires
        seq_wf(s),
        seq_bounded(s, top),
        START <= top,
        off >= START,
        len >= 0,
        off + len <= top,
        seq_disjoint_from(s, off, len),
    ensures
        seq_sum(s) + len <= top - START,
{
    reveal(seq_bounded);
    lemma_sum_disjoint_plus_span(s, 0, START as int, top, off, len);
}

proof fn lemma_alloc_bump_post(s: Seq<(usize, usize)>, old_top: int, len: int)
    requires
        seq_bounded(s, old_top),
        len >= 0,
    ensures
        seq_bounded(s, old_top + len),
        seq_disjoint_from(s, old_top, len),
{
    reveal(seq_bounded);
    reveal(seq_disjoint_from);
}

proof fn lemma_live_elem(live: Set<(usize, usize)>, top: int, a: (usize, usize))
    requires
        live_wf(live, top),
        live.contains(a),
    ensures
        a.1 > 0,
        (a.0 as int) >= START as int,
        (a.0 as int) + (a.1 as int) <= top,
        aligned(a.0 as int),
        aligned(a.1 as int),
{
    reveal(live_wf);
}

proof fn lemma_live_disjoint_pair(
    live: Set<(usize, usize)>,
    top: int,
    a: (usize, usize),
    b: (usize, usize),
)
    requires
        live_wf(live, top),
        live.contains(a),
        live.contains(b),
        a != b,
    ensures
        spans_disjoint(a, b),
{
    reveal(live_wf);
}

proof fn lemma_live_free_disjoint_elem(
    live: Set<(usize, usize)>,
    free: Seq<(usize, usize)>,
    a: (usize, usize),
)
    requires
        live_free_disjoint(live, free),
        live.contains(a),
    ensures
        seq_disjoint_from(free, a.0 as int, a.1 as int),
{
    reveal(live_free_disjoint);
}

proof fn lemma_alloc_split_live_wf(
    old_live: Set<(usize, usize)>,
    old_free: Seq<(usize, usize)>,
    top: int,
    idx: int,
    o: usize,
    l: usize,
    len: usize,
)
    requires
        seq_bounded(old_free, top),
        live_wf(old_live, top),
        live_free_disjoint(old_live, old_free),
        0 <= idx < old_free.len(),
        old_free[idx] == (o, l),
        0 < len <= l,
        aligned(len as int),
    ensures
        !old_live.contains((o, len)),
        live_wf(old_live.insert((o, len)), top),
{
    let new_span = (o, len);
    let new_live = old_live.insert(new_span);
    lemma_bounded_elem(old_free, top, idx);
    assert(!old_live.contains(new_span)) by {
        if old_live.contains(new_span) {
            lemma_live_free_disjoint_elem(old_live, old_free, new_span);
            lemma_disjoint_elem(old_free, o as int, len as int, idx);
        }
    };
    reveal(live_wf);
    assert forall|a: (usize, usize), b: (usize, usize)|
        #[trigger] new_live.contains(a) && #[trigger] new_live.contains(b) && a != b
        implies spans_disjoint(a, b) by {
        if a == new_span {
            lemma_live_free_disjoint_elem(old_live, old_free, b);
            lemma_disjoint_elem(old_free, b.0 as int, b.1 as int, idx);
        } else if b == new_span {
            lemma_live_free_disjoint_elem(old_live, old_free, a);
            lemma_disjoint_elem(old_free, a.0 as int, a.1 as int, idx);
        }
    };
}

proof fn lemma_alloc_split_free_disjoint(
    old_live: Set<(usize, usize)>,
    old_free: Seq<(usize, usize)>,
    new_free: Seq<(usize, usize)>,
    idx: int,
    ins_idx: int,
    o: usize,
    l: usize,
    len: usize,
)
    requires
        seq_wf(old_free),
        live_free_disjoint(old_live, old_free),
        0 <= idx < old_free.len(),
        old_free[idx] == (o, l),
        0 < len <= l,
        l == len ==> new_free == old_free.remove(idx),
        l > len ==> (
            0 <= ins_idx <= old_free.remove(idx).len()
            && new_free == old_free.remove(idx).insert(ins_idx, ((o + len) as usize, (l - len) as usize))
        ),
    ensures
        live_free_disjoint(old_live.insert((o, len)), new_free),
{
    let new_span = (o, len);
    let new_live = old_live.insert(new_span);
    lemma_wf_elem(old_free, idx);
    reveal(live_free_disjoint);
    reveal(seq_disjoint_from);
    assert forall|a: (usize, usize)| #[trigger] new_live.contains(a)
        implies seq_disjoint_from(new_free, a.0 as int, a.1 as int) by {
        assert forall|k: int| 0 <= k < new_free.len() implies {
            let (fk, fl) = (#[trigger] new_free[k]);
            (fk as int) + (fl as int) <= (a.0 as int) || (a.0 as int) + (a.1 as int) <= (fk as int)
        } by {
            if a == new_span {
                if l == len {
                    let src = if k < idx { k } else { k + 1 };
                    assert(new_free[k] == old_free[src]);
                    if src < idx { lemma_wf_lt(old_free, src, idx); } else { lemma_wf_lt(old_free, idx, src); }
                } else if k == ins_idx {
                    assert(new_free[k] == ((o + len) as usize, (l - len) as usize));
                } else {
                    let r_idx = if k < ins_idx { k } else { k - 1 };
                    let src = if r_idx < idx { r_idx } else { r_idx + 1 };
                    assert(new_free[k] == old_free[src]);
                    if src < idx { lemma_wf_lt(old_free, src, idx); } else { lemma_wf_lt(old_free, idx, src); }
                }
            } else {
                lemma_live_free_disjoint_elem(old_live, old_free, a);
                if l == len {
                    let src = if k < idx { k } else { k + 1 };
                    assert(new_free[k] == old_free[src]);
                    lemma_disjoint_elem(old_free, a.0 as int, a.1 as int, src);
                } else if k == ins_idx {
                    assert(new_free[k] == ((o + len) as usize, (l - len) as usize));
                    lemma_disjoint_elem(old_free, a.0 as int, a.1 as int, idx);
                } else {
                    let r_idx = if k < ins_idx { k } else { k - 1 };
                    let src = if r_idx < idx { r_idx } else { r_idx + 1 };
                    assert(new_free[k] == old_free[src]);
                    lemma_disjoint_elem(old_free, a.0 as int, a.1 as int, src);
                }
            }
        };
    };
}

proof fn lemma_alloc_split_cover(
    old_live: Set<(usize, usize)>,
    old_free: Seq<(usize, usize)>,
    new_free: Seq<(usize, usize)>,
    top: int,
    idx: int,
    ins_idx: int,
    o: usize,
    l: usize,
    len: usize,
)
    requires
        seq_wf(old_free),
        spans_cover_range(old_live, old_free, top),
        0 <= idx < old_free.len(),
        old_free[idx] == (o, l),
        0 < len <= l,
        l == len ==> new_free == old_free.remove(idx),
        l > len ==> (
            0 <= ins_idx <= old_free.remove(idx).len()
            && new_free == old_free.remove(idx).insert(ins_idx, ((o + len) as usize, (l - len) as usize))
        ),
    ensures
        spans_cover_range(old_live.insert((o, len)), new_free, top),
{
    let new_span = (o, len);
    let new_live = old_live.insert(new_span);
    lemma_wf_elem(old_free, idx);
    reveal(spans_cover_range);
    assert forall|x: int| (START as int) <= x < top
        implies covered_by_live(new_live, x) || covered_by_free(new_free, x) by {
        if covered_by_live(old_live, x) {
            let a = choose|a: (usize, usize)| #[trigger] old_live.contains(a) && in_span(a, x);
            assert(new_live.contains(a) && in_span(a, x));
        } else {
            let i = choose|i: int| 0 <= i < old_free.len() && in_span(#[trigger] old_free[i], x);
            if i == idx {
                if x < (o as int) + (len as int) {
                    assert(new_live.contains(new_span) && in_span(new_span, x));
                } else {
                    assert(l > len);
                    assert(0 <= ins_idx < new_free.len());
                    assert(in_span(new_free[ins_idx], x));
                }
            } else {
                let r_idx = if i < idx { i } else { i - 1 };
                let k = if l == len || r_idx < ins_idx { r_idx } else { r_idx + 1 };
                assert(0 <= k < new_free.len());
                assert(new_free[k] == old_free[i]);
                assert(in_span(new_free[k], x));
            }
        }
    };
}

proof fn lemma_alloc_split_partition(
    old_live: Set<(usize, usize)>,
    old_free: Seq<(usize, usize)>,
    new_free: Seq<(usize, usize)>,
    top: int,
    idx: int,
    ins_idx: int,
    o: usize,
    l: usize,
    len: usize,
)
    requires
        seq_wf(old_free),
        seq_bounded(old_free, top),
        live_wf(old_live, top),
        live_free_disjoint(old_live, old_free),
        spans_cover_range(old_live, old_free, top),
        0 <= idx < old_free.len(),
        old_free[idx] == (o, l),
        0 < len <= l,
        aligned(len as int),
        l == len ==> new_free == old_free.remove(idx),
        l > len ==> (
            0 <= ins_idx <= old_free.remove(idx).len()
            && new_free == old_free.remove(idx).insert(ins_idx, ((o + len) as usize, (l - len) as usize))
        ),
    ensures
        !old_live.contains((o, len)),
        live_wf(old_live.insert((o, len)), top),
        live_free_disjoint(old_live.insert((o, len)), new_free),
        spans_cover_range(old_live.insert((o, len)), new_free, top),
{
    lemma_alloc_split_live_wf(old_live, old_free, top, idx, o, l, len);
    lemma_alloc_split_free_disjoint(old_live, old_free, new_free, idx, ins_idx, o, l, len);
    lemma_alloc_split_cover(old_live, old_free, new_free, top, idx, ins_idx, o, l, len);
}

proof fn lemma_alloc_bump_partition(
    old_live: Set<(usize, usize)>,
    free: Seq<(usize, usize)>,
    old_top: usize,
    len: usize,
)
    requires
        seq_bounded(free, old_top as int),
        live_wf(old_live, old_top as int),
        live_free_disjoint(old_live, free),
        spans_cover_range(old_live, free, old_top as int),
        START <= old_top,
        aligned(old_top as int),
        len > 0,
        aligned(len as int),
        (old_top as int) + (len as int) <= usize::MAX as int,
    ensures
        !old_live.contains((old_top, len)),
        live_wf(old_live.insert((old_top, len)), (old_top as int) + (len as int)),
        live_free_disjoint(old_live.insert((old_top, len)), free),
        spans_cover_range(old_live.insert((old_top, len)), free, (old_top as int) + (len as int)),
{
    let new_span = (old_top, len);
    let new_live = old_live.insert(new_span);
    let new_top = (old_top as int) + (len as int);

    assert(!old_live.contains(new_span)) by {
        if old_live.contains(new_span) {
            lemma_live_elem(old_live, old_top as int, new_span);
        }
    };

    reveal(live_wf);
    assert(live_wf(new_live, new_top)) by {
        assert forall|a: (usize, usize), b: (usize, usize)|
            #[trigger] new_live.contains(a) && #[trigger] new_live.contains(b) && a != b
            implies spans_disjoint(a, b) by {
            if a == new_span {
                lemma_live_elem(old_live, old_top as int, b);
            } else if b == new_span {
                lemma_live_elem(old_live, old_top as int, a);
            }
        };
    };

    reveal(live_free_disjoint);
    reveal(seq_disjoint_from);
    reveal(seq_bounded);
    assert(live_free_disjoint(new_live, free));

    reveal(spans_cover_range);
    assert(spans_cover_range(new_live, free, new_top)) by {
        assert forall|x: int| (START as int) <= x < new_top
            implies covered_by_live(new_live, x) || covered_by_free(free, x) by {
            if x < old_top as int {
                if covered_by_live(old_live, x) {
                    let a = choose|a: (usize, usize)| #[trigger] old_live.contains(a) && in_span(a, x);
                    assert(new_live.contains(a) && in_span(a, x));
                }
            } else {
                assert(new_live.contains(new_span) && in_span(new_span, x));
            }
        };
    };
}

proof fn lemma_live_disjoint_from_merged(
    orig_live: Set<(usize, usize)>,
    orig_free: Seq<(usize, usize)>,
    orig_top: int,
    orig_off: usize,
    orig_len: usize,
    merged_off: usize,
    merged_len: usize,
    right_idx: int,
    left_orig_idx: int,
    a: (usize, usize),
)
    requires
        live_wf(orig_live, orig_top),
        live_free_disjoint(orig_live, orig_free),
        orig_live.contains((orig_off, orig_len)),
        orig_live.contains(a),
        a != (orig_off, orig_len),
        right_idx == -1 || (0 <= right_idx < orig_free.len() && orig_free[right_idx].0 as int == (orig_off as int) + (orig_len as int)),
        left_orig_idx == -1 ==> merged_off == orig_off,
        left_orig_idx != -1 ==> (
            0 <= left_orig_idx < orig_free.len()
            && (orig_free[left_orig_idx].0 as int) + (orig_free[left_orig_idx].1 as int) == orig_off as int
            && merged_off == orig_free[left_orig_idx].0
        ),
        merged_len as int == ((orig_off as int) - (merged_off as int)) + (orig_len as int)
            + (if right_idx == -1 { 0 } else { orig_free[right_idx].1 as int }),
    ensures
        (a.0 as int) + (a.1 as int) <= merged_off as int
            || (merged_off as int) + (merged_len as int) <= (a.0 as int),
{
    lemma_live_disjoint_pair(orig_live, orig_top, a, (orig_off, orig_len));
    lemma_live_free_disjoint_elem(orig_live, orig_free, a);
    lemma_live_elem(orig_live, orig_top, a);
    if (a.0 as int) + (a.1 as int) <= orig_off as int {
        if left_orig_idx != -1 {
            lemma_disjoint_elem(orig_free, a.0 as int, a.1 as int, left_orig_idx);
        }
    } else {
        if right_idx != -1 {
            lemma_disjoint_elem(orig_free, a.0 as int, a.1 as int, right_idx);
        }
    }
}

proof fn lemma_free_live_wf(
    orig_live: Set<(usize, usize)>,
    orig_free: Seq<(usize, usize)>,
    orig_top: int,
    orig_off: usize,
    orig_len: usize,
    merged_off: usize,
    merged_len: usize,
    right_idx: int,
    left_orig_idx: int,
    shrink: bool,
)
    requires
        live_wf(orig_live, orig_top),
        live_free_disjoint(orig_live, orig_free),
        orig_live.contains((orig_off, orig_len)),
        right_idx == -1 || (0 <= right_idx < orig_free.len() && orig_free[right_idx].0 as int == (orig_off as int) + (orig_len as int)),
        left_orig_idx == -1 ==> merged_off == orig_off,
        left_orig_idx != -1 ==> (
            0 <= left_orig_idx < orig_free.len()
            && (orig_free[left_orig_idx].0 as int) + (orig_free[left_orig_idx].1 as int) == orig_off as int
            && merged_off == orig_free[left_orig_idx].0
        ),
        merged_len as int == ((orig_off as int) - (merged_off as int)) + (orig_len as int)
            + (if right_idx == -1 { 0 } else { orig_free[right_idx].1 as int }),
        shrink ==> (merged_off as int) + (merged_len as int) == orig_top,
    ensures
        live_wf(orig_live.remove((orig_off, orig_len)), if shrink { merged_off as int } else { orig_top }),
{
    let freed = (orig_off, orig_len);
    let new_live = orig_live.remove(freed);
    let new_top = if shrink { merged_off as int } else { orig_top };
    assert forall|a: (usize, usize)| #[trigger] new_live.contains(a)
        implies (a.0 as int) + (a.1 as int) <= new_top by {
        lemma_live_elem(orig_live, orig_top, a);
        if shrink {
            lemma_live_disjoint_from_merged(
                orig_live, orig_free, orig_top, orig_off, orig_len,
                merged_off, merged_len, right_idx, left_orig_idx, a,
            );
        }
    };
    reveal(live_wf);
}

#[verifier::opaque]
pub open spec fn free_map_back_ok(
    orig_free: Seq<(usize, usize)>,
    trimmed_free: Seq<(usize, usize)>,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
) -> bool {
    forall|k: int| 0 <= k < trimmed_free.len() ==> {
        let m = map_back_idx(k, right_idx, left_orig_idx, prev_ar_idx);
        0 <= m < orig_free.len()
        && m != right_idx
        && m != left_orig_idx
        && (#[trigger] trimmed_free[k]) == orig_free[m]
    }
}

#[verifier::opaque]
pub open spec fn free_map_fwd_ok(
    orig_free: Seq<(usize, usize)>,
    trimmed_free: Seq<(usize, usize)>,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
) -> bool {
    forall|i: int| 0 <= i < orig_free.len() && i != right_idx && i != left_orig_idx ==> {
        let ar_i = if right_idx == -1 || i < right_idx { i } else { i - 1 };
        let k = if left_orig_idx == -1 || ar_i < prev_ar_idx { ar_i } else { ar_i - 1 };
        0 <= k < trimmed_free.len() && trimmed_free[k] == (#[trigger] orig_free[i])
    }
}

proof fn lemma_free_map_back_elem(
    orig_free: Seq<(usize, usize)>,
    trimmed_free: Seq<(usize, usize)>,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
    k: int,
)
    requires
        free_map_back_ok(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx),
        0 <= k < trimmed_free.len(),
    ensures
        ({
            let m = map_back_idx(k, right_idx, left_orig_idx, prev_ar_idx);
            0 <= m < orig_free.len()
            && m != right_idx
            && m != left_orig_idx
            && trimmed_free[k] == orig_free[m]
        }),
{
    reveal(free_map_back_ok);
    let _x = trimmed_free[k];
}

proof fn lemma_free_map_fwd_elem(
    orig_free: Seq<(usize, usize)>,
    trimmed_free: Seq<(usize, usize)>,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
    i: int,
)
    requires
        free_map_fwd_ok(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx),
        0 <= i < orig_free.len(),
        i != right_idx,
        i != left_orig_idx,
    ensures
        ({
            let ar_i = if right_idx == -1 || i < right_idx { i } else { i - 1 };
            let k = if left_orig_idx == -1 || ar_i < prev_ar_idx { ar_i } else { ar_i - 1 };
            0 <= k < trimmed_free.len() && trimmed_free[k] == orig_free[i]
        }),
{
    reveal(free_map_fwd_ok);
    let _x = orig_free[i];
}

proof fn lemma_free_disjoint(
    orig_live: Set<(usize, usize)>,
    orig_free: Seq<(usize, usize)>,
    trimmed_free: Seq<(usize, usize)>,
    final_free: Seq<(usize, usize)>,
    orig_top: int,
    orig_off: usize,
    orig_len: usize,
    merged_off: usize,
    merged_len: usize,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
    shrink: bool,
)
    requires
        live_wf(orig_live, orig_top),
        live_free_disjoint(orig_live, orig_free),
        orig_live.contains((orig_off, orig_len)),
        right_idx == -1 || (0 <= right_idx < orig_free.len() && orig_free[right_idx].0 as int == (orig_off as int) + (orig_len as int)),
        left_orig_idx == -1 ==> merged_off == orig_off,
        left_orig_idx != -1 ==> (
            0 <= left_orig_idx < orig_free.len()
            && (orig_free[left_orig_idx].0 as int) + (orig_free[left_orig_idx].1 as int) == orig_off as int
            && merged_off == orig_free[left_orig_idx].0
        ),
        merged_len as int == ((orig_off as int) - (merged_off as int)) + (orig_len as int)
            + (if right_idx == -1 { 0 } else { orig_free[right_idx].1 as int }),
        free_map_back_ok(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx),
        shrink ==> final_free == trimmed_free,
        !shrink ==> exists|ins_idx: int|
            0 <= ins_idx <= trimmed_free.len()
            && final_free.len() == trimmed_free.len() + 1
            && (#[trigger] final_free[ins_idx]) == (merged_off, merged_len)
            && final_free == trimmed_free.insert(ins_idx, (merged_off, merged_len)),
    ensures
        live_free_disjoint(orig_live.remove((orig_off, orig_len)), final_free),
{
    let freed = (orig_off, orig_len);
    let new_live = orig_live.remove(freed);
    let ins_opt: int = if shrink {
        -1
    } else {
        choose|ins_idx: int|
            0 <= ins_idx <= trimmed_free.len()
            && final_free.len() == trimmed_free.len() + 1
            && (#[trigger] final_free[ins_idx]) == (merged_off, merged_len)
            && final_free == trimmed_free.insert(ins_idx, (merged_off, merged_len))
    };
    reveal(live_free_disjoint);
    reveal(seq_disjoint_from);
    assert forall|a: (usize, usize)| #[trigger] new_live.contains(a)
        implies seq_disjoint_from(final_free, a.0 as int, a.1 as int) by {
        lemma_live_free_disjoint_elem(orig_live, orig_free, a);
        lemma_live_disjoint_from_merged(
            orig_live, orig_free, orig_top, orig_off, orig_len,
            merged_off, merged_len, right_idx, left_orig_idx, a,
        );
        assert forall|k: int| 0 <= k < final_free.len() implies {
            let (fk, fl) = (#[trigger] final_free[k]);
            (fk as int) + (fl as int) <= (a.0 as int) || (a.0 as int) + (a.1 as int) <= (fk as int)
        } by {
            if shrink {
                lemma_free_map_back_elem(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx, k);
                let m = map_back_idx(k, right_idx, left_orig_idx, prev_ar_idx);
                lemma_disjoint_elem(orig_free, a.0 as int, a.1 as int, m);
            } else if k == ins_opt {
                assert(final_free[k] == (merged_off, merged_len));
            } else {
                let tk = if k < ins_opt { k } else { k - 1 };
                lemma_free_map_back_elem(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx, tk);
                let m = map_back_idx(tk, right_idx, left_orig_idx, prev_ar_idx);
                lemma_disjoint_elem(orig_free, a.0 as int, a.1 as int, m);
            }
        };
    };
}

proof fn lemma_free_cover(
    orig_live: Set<(usize, usize)>,
    orig_free: Seq<(usize, usize)>,
    trimmed_free: Seq<(usize, usize)>,
    final_free: Seq<(usize, usize)>,
    orig_top: int,
    orig_off: usize,
    orig_len: usize,
    merged_off: usize,
    merged_len: usize,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
    shrink: bool,
)
    requires
        spans_cover_range(orig_live, orig_free, orig_top),
        right_idx == -1 || (0 <= right_idx < orig_free.len() && orig_free[right_idx].0 as int == (orig_off as int) + (orig_len as int)),
        left_orig_idx == -1 ==> merged_off == orig_off,
        left_orig_idx != -1 ==> (
            0 <= left_orig_idx < orig_free.len()
            && (orig_free[left_orig_idx].0 as int) + (orig_free[left_orig_idx].1 as int) == orig_off as int
            && merged_off == orig_free[left_orig_idx].0
        ),
        merged_len as int == ((orig_off as int) - (merged_off as int)) + (orig_len as int)
            + (if right_idx == -1 { 0 } else { orig_free[right_idx].1 as int }),
        free_map_fwd_ok(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx),
        left_orig_idx != -1 ==> (
            prev_ar_idx == (if right_idx == -1 || left_orig_idx < right_idx { left_orig_idx } else { left_orig_idx - 1 })
        ),
        shrink ==> (final_free == trimmed_free && (merged_off as int) + (merged_len as int) == orig_top),
        !shrink ==> exists|ins_idx: int|
            0 <= ins_idx <= trimmed_free.len()
            && final_free.len() == trimmed_free.len() + 1
            && (#[trigger] final_free[ins_idx]) == (merged_off, merged_len)
            && final_free == trimmed_free.insert(ins_idx, (merged_off, merged_len)),
    ensures
        spans_cover_range(orig_live.remove((orig_off, orig_len)), final_free, if shrink { merged_off as int } else { orig_top }),
{
    let freed = (orig_off, orig_len);
    let new_live = orig_live.remove(freed);
    let new_top = if shrink { merged_off as int } else { orig_top };
    let ins_opt: int = if shrink {
        -1
    } else {
        choose|ins_idx: int|
            0 <= ins_idx <= trimmed_free.len()
            && final_free.len() == trimmed_free.len() + 1
            && (#[trigger] final_free[ins_idx]) == (merged_off, merged_len)
            && final_free == trimmed_free.insert(ins_idx, (merged_off, merged_len))
    };
    reveal(spans_cover_range);
    assert forall|x: int| (START as int) <= x < new_top
        implies covered_by_live(new_live, x) || covered_by_free(final_free, x) by {
        assert(x < orig_top);
        if covered_by_live(orig_live, x) {
            let a = choose|a: (usize, usize)| #[trigger] orig_live.contains(a) && in_span(a, x);
            if a == freed {
                assert(!shrink);
                assert(0 <= ins_opt < final_free.len());
                assert(in_span(final_free[ins_opt], x));
            } else {
                assert(new_live.contains(a) && in_span(a, x));
            }
        } else {
            let i = choose|i: int| 0 <= i < orig_free.len() && in_span(#[trigger] orig_free[i], x);
            if i == right_idx || i == left_orig_idx {
                assert(!shrink);
                assert(0 <= ins_opt < final_free.len());
                assert(in_span(final_free[ins_opt], x));
            } else {
                lemma_free_map_fwd_elem(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx, i);
                let ar_i = if right_idx == -1 || i < right_idx { i } else { i - 1 };
                let tk = if left_orig_idx == -1 || ar_i < prev_ar_idx { ar_i } else { ar_i - 1 };
                let k = if shrink || tk < ins_opt { tk } else { tk + 1 };
                assert(0 <= k < final_free.len() && final_free[k] == orig_free[i]);
                assert(in_span(final_free[k], x));
            }
        }
    };
}

proof fn lemma_free_partition(
    orig_live: Set<(usize, usize)>,
    orig_free: Seq<(usize, usize)>,
    trimmed_free: Seq<(usize, usize)>,
    final_free: Seq<(usize, usize)>,
    orig_top: int,
    orig_off: usize,
    orig_len: usize,
    merged_off: usize,
    merged_len: usize,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
    shrink: bool,
)
    requires
        seq_wf(orig_free),
        live_wf(orig_live, orig_top),
        live_free_disjoint(orig_live, orig_free),
        spans_cover_range(orig_live, orig_free, orig_top),
        orig_live.contains((orig_off, orig_len)),
        right_idx == -1 || (0 <= right_idx < orig_free.len() && orig_free[right_idx].0 as int == (orig_off as int) + (orig_len as int)),
        left_orig_idx == -1 ==> merged_off == orig_off,
        left_orig_idx != -1 ==> (
            0 <= left_orig_idx < orig_free.len()
            && (orig_free[left_orig_idx].0 as int) + (orig_free[left_orig_idx].1 as int) == orig_off as int
            && merged_off == orig_free[left_orig_idx].0
        ),
        merged_len as int == ((orig_off as int) - (merged_off as int)) + (orig_len as int)
            + (if right_idx == -1 { 0 } else { orig_free[right_idx].1 as int }),
        free_map_back_ok(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx),
        free_map_fwd_ok(orig_free, trimmed_free, right_idx, left_orig_idx, prev_ar_idx),
        left_orig_idx != -1 ==> (
            prev_ar_idx == (if right_idx == -1 || left_orig_idx < right_idx { left_orig_idx } else { left_orig_idx - 1 })
        ),
        shrink ==> (final_free == trimmed_free && (merged_off as int) + (merged_len as int) == orig_top),
        !shrink ==> exists|ins_idx: int|
            0 <= ins_idx <= trimmed_free.len()
            && final_free.len() == trimmed_free.len() + 1
            && (#[trigger] final_free[ins_idx]) == (merged_off, merged_len)
            && final_free == trimmed_free.insert(ins_idx, (merged_off, merged_len)),
    ensures
        live_wf(orig_live.remove((orig_off, orig_len)), if shrink { merged_off as int } else { orig_top }),
        live_free_disjoint(orig_live.remove((orig_off, orig_len)), final_free),
        spans_cover_range(orig_live.remove((orig_off, orig_len)), final_free, if shrink { merged_off as int } else { orig_top }),
{
    lemma_free_live_wf(orig_live, orig_free, orig_top, orig_off, orig_len, merged_off, merged_len, right_idx, left_orig_idx, shrink);
    lemma_free_disjoint(orig_live, orig_free, trimmed_free, final_free, orig_top, orig_off, orig_len, merged_off, merged_len, right_idx, left_orig_idx, prev_ar_idx, shrink);
    lemma_free_cover(orig_live, orig_free, trimmed_free, final_free, orig_top, orig_off, orig_len, merged_off, merged_len, right_idx, left_orig_idx, prev_ar_idx, shrink);
}

proof fn lemma_free_map_fwd_from_removes(
    orig_s: Seq<(usize, usize)>,
    after_right: Seq<(usize, usize)>,
    trimmed_s: Seq<(usize, usize)>,
    right_idx: int,
    left_orig_idx: int,
    prev_ar_idx: int,
)
    requires
        right_idx == -1 ==> after_right == orig_s,
        right_idx != -1 ==> (0 <= right_idx < orig_s.len() && after_right == orig_s.remove(right_idx)),
        left_orig_idx == -1 ==> trimmed_s == after_right,
        left_orig_idx != -1 ==> (
            0 <= prev_ar_idx < after_right.len()
            && left_orig_idx == (if right_idx == -1 || prev_ar_idx < right_idx { prev_ar_idx } else { prev_ar_idx + 1 })
            && trimmed_s == after_right.remove(prev_ar_idx)
        ),
    ensures
        free_map_back_ok(orig_s, trimmed_s, right_idx, left_orig_idx, prev_ar_idx),
        free_map_fwd_ok(orig_s, trimmed_s, right_idx, left_orig_idx, prev_ar_idx),
{
    lemma_free_map_back(orig_s, after_right, trimmed_s, right_idx, left_orig_idx, prev_ar_idx);
    reveal(free_map_back_ok);
    reveal(free_map_fwd_ok);
    assert forall|i: int| 0 <= i < orig_s.len() && i != right_idx && i != left_orig_idx implies {
        let ar_i = if right_idx == -1 || i < right_idx { i } else { i - 1 };
        let k = if left_orig_idx == -1 || ar_i < prev_ar_idx { ar_i } else { ar_i - 1 };
        0 <= k < trimmed_s.len() && trimmed_s[k] == (#[trigger] orig_s[i])
    } by {
        let ar_i = if right_idx == -1 || i < right_idx { i } else { i - 1 };
        assert(after_right[ar_i] == orig_s[i]);
        let k = if left_orig_idx == -1 || ar_i < prev_ar_idx { ar_i } else { ar_i - 1 };
        assert(trimmed_s[k] == after_right[ar_i]);
    };
}

proof fn lemma_alloc_zero_reinsert(
    old_s: Seq<(usize, usize)>,
    new_s: Seq<(usize, usize)>,
    idx: int,
    ins_idx: int,
    o: usize,
    l: usize,
)
    requires
        seq_wf(old_s),
        seq_wf(new_s),
        0 <= idx < old_s.len(),
        old_s[idx] == (o, l),
        0 <= ins_idx <= old_s.remove(idx).len(),
        new_s == old_s.remove(idx).insert(ins_idx, (o, l)),
    ensures
        new_s =~= old_s,
{
    assert(ins_idx == idx) by {
        if ins_idx < idx {
            lemma_wf_lt(old_s, ins_idx, idx);
            reveal(seq_wf);
            assert((new_s[ins_idx].0 as int) + (new_s[ins_idx].1 as int) < (new_s[ins_idx + 1].0 as int));
            assert(new_s[ins_idx + 1] == old_s[ins_idx]);
        } else if ins_idx > idx {
            lemma_wf_lt(old_s, idx, ins_idx);
            reveal(seq_wf);
            assert((new_s[ins_idx - 1].0 as int) + (new_s[ins_idx - 1].1 as int) < (new_s[ins_idx].0 as int));
            assert(new_s[ins_idx - 1] == old_s[ins_idx]);
        }
    };
    assert(new_s =~= old_s);
}

impl Spans {
    pub open spec fn inv(&self, cap: usize) -> bool {
        &&& START <= cap
        &&& aligned(cap as int)
        &&& START <= self.top
        &&& self.top <= cap
        &&& aligned(self.top as int)
        &&& self.free.wf()
        &&& self.free.bounded(self.top as int)
        &&& self.free_bytes as int == self.free.sum_spec()
        &&& live_wf(self.live@, self.top as int)
        &&& live_free_disjoint(self.live@, self.free.entries@)
        &&& spans_cover_range(self.live@, self.free.entries@, self.top as int)
        &&& live_sum(self.live@) == (self.top as int) - (START as int) - (self.free_bytes as int)
    }

    /// Exact largest contiguous allocatable span size.
    pub open spec fn exact_largest(&self, cap: usize) -> int {
        let rest = (cap as int) - (self.top as int);
        let ml = self.free.max_spec();
        if ml >= rest { ml } else { rest }
    }

    pub fn new(cap: usize) -> (s: Self)
        requires
            START <= cap,
            aligned(cap as int),
        ensures
            s.inv(cap),
            s.top == START,
            s.free_bytes == 0,
            s.live@ == Set::<(usize, usize)>::empty(),
            (s.top as int) - (START as int) - (s.free_bytes as int) == 0,
    {
        proof {
            reveal(seq_bounded);
            reveal(live_wf);
            reveal(live_free_disjoint);
            reveal(spans_cover_range);
            lemma_live_sum_empty();
        }
        Spans {
            top: START,
            free: SortedSpanMap::new(),
            free_bytes: 0,
            live: Ghost(Set::empty()),
        }
    }

    pub fn largest(&self, cap: usize) -> (res: usize)
        requires
            self.inv(cap),
        ensures
            res as int == self.exact_largest(cap),
            res <= cap - START,
    {
        let rest = cap - self.top;
        proof {
            lemma_largest_bounds_exact(self, cap);
        }
        // No free span is larger than all of them together.
        if rest >= self.free_bytes {
            rest
        } else {
            let m = self.free.max_len();
            if m >= rest { m } else { rest }
        }
    }

    pub fn used(&self) -> (res: usize)
        requires
            START <= self.top,
            self.free.wf(),
            self.free.bounded(self.top as int),
            self.free_bytes as int == self.free.sum_spec(),
            live_sum(self.live@) == (self.top as int) - (START as int) - (self.free_bytes as int),
        ensures
            res as int == (self.top as int) - (START as int) - (self.free_bytes as int),
            res as int == live_sum(self.live@),
    {
        proof {
            reveal(seq_bounded);
            lemma_sum_bound_by_range(self.free.entries@, 0, START as int, self.top as int);
            lemma_sum_nonneg(self.free.entries@, 0);
        }
        self.top - START - self.free_bytes
    }

    #[verifier::rlimit(20)]
    pub fn alloc_offset(&mut self, len: usize, cap: usize) -> (res: Option<usize>)
        requires
            old(self).inv(cap),
            len <= usize::MAX - (PAGE - 1),
        ensures
            final(self).inv(cap),
            ({
                let aligned_len = round_up_page(len as int);
                match res {
                    Some(off) => {
                        &&& aligned_len <= old(self).exact_largest(cap)
                        &&& START <= off
                        &&& aligned(off as int)
                        &&& (off as int) + aligned_len <= final(self).top as int
                        &&& (off as int) + aligned_len <= cap as int
                        &&& final(self).free.disjoint_from(off as int, aligned_len)
                        &&& (final(self).top as int) - (final(self).free_bytes as int)
                            == (old(self).top as int) - (old(self).free_bytes as int) + aligned_len
                        &&& (aligned_len > 0 ==>
                            final(self).live@ == old(self).live@.insert((off, aligned_len as usize)))
                        &&& (aligned_len == 0 ==> final(self).live@ == old(self).live@)
                    }
                    None => {
                        &&& aligned_len > old(self).exact_largest(cap)
                        &&& final(self).top == old(self).top
                        &&& final(self).free_bytes == old(self).free_bytes
                        &&& final(self).free.entries@ == old(self).free.entries@
                        &&& final(self).live@ == old(self).live@
                    }
                }
            }),
    {
        let len = next_multiple_of_page(len);
        let fit = self.free.first_fit(len);
        let ghost old_s = self.free.entries@;
        let ghost old_live = self.live@;
        proof {
            match fit {
                Some((o, l)) => {
                    let idx = choose|i: int| 0 <= i < old_s.len() && (#[trigger] old_s[i]) == (o, l);
                    lemma_largest_bounds_exact(self, cap);
                    lemma_max_ge_each(old_s, 0, idx);
                    lemma_bounded_elem(old_s, self.top as int, idx);
                    lemma_sum_nonneg(old_s, 0);
                    lemma_alloc_split_proof(old_s, idx, o, l, len, self.top as int);
                }
                None => {
                    if self.free.entries.len() > 0 {
                        lemma_max_witness(self.free.entries@, 0);
                    }
                }
            }
        }
        let plan = plan_alloc(fit, self.top, self.free_bytes, len, cap)?;
        proof {
            match fit {
                Some((o, l)) => {
                    let idx = choose|i: int| 0 <= i < old_s.len() && (#[trigger] old_s[i]) == (o, l);
                    assert(plan.remove == Some(o));
                }
                None => {
                    assert(plan.remove.is_none());
                    assert(plan.insert.is_none());
                }
            }
        }
        if let Some(o) = plan.remove {
            let removed = self.free.remove_span(o);
            proof {
                let (fit_off, fl) = fit.unwrap();
                let idx = choose|i: int| 0 <= i < old_s.len() && (#[trigger] old_s[i]) == (fit_off, fl);
                match removed {
                    Some(rl) => {
                        let r_idx = choose|i: int|
                            0 <= i < old_s.len()
                            && (#[trigger] old_s[i]) == (o, rl)
                            && self.free.entries@ == old_s.remove(i);
                        lemma_wf_unique_off(old_s, r_idx, idx);
                        assert(r_idx == idx);
                        assert(rl == fl);
                    }
                    None => {
                        assert(old_s[idx].0 != o);
                        assert(false);
                    }
                }
                assert(self.free.entries@ == old_s.remove(idx));
            }
        }
        if let Some((rem_off, rem_len)) = plan.insert {
            let ghost pre_ins = self.free.entries@;
            self.free.insert_span(rem_off, rem_len);
            proof {
                let (fit_off, fl) = fit.unwrap();
                let idx = choose|i: int| 0 <= i < old_s.len() && (#[trigger] old_s[i]) == (fit_off, fl);
                let ins_idx = choose|m: int|
                    0 <= m <= pre_ins.len()
                    && self.free.entries.len() == pre_ins.len() + 1
                    && (#[trigger] self.free.entries[m]) == (rem_off, rem_len)
                    && self.free.entries@ == pre_ins.insert(m, (rem_off, rem_len));
                assert(pre_ins == old_s.remove(idx));
                lemma_insert_preserves_bounded(old_s.remove(idx), ins_idx, (rem_off, rem_len), self.top as int);
                lemma_alloc_split_disjoint_after_insert(old_s, idx, ins_idx, fit_off, fl, len);
                if len == 0 {
                    lemma_alloc_zero_reinsert(old_s, self.free.entries@, idx, ins_idx, fit_off, fl);
                } else {
                    lemma_alloc_split_partition(old_live, old_s, self.free.entries@, self.top as int, idx, ins_idx, fit_off, fl, len);
                    lemma_live_sum_insert(old_live, (fit_off, len));
                    self.live = Ghost(old_live.insert((fit_off, len)));
                }
            }
        } else {
            proof {
                match fit {
                    Some((fit_off, fl)) => {
                        let idx = choose|i: int| 0 <= i < old_s.len() && (#[trigger] old_s[i]) == (fit_off, fl);
                        lemma_alloc_split_partition(old_live, old_s, self.free.entries@, self.top as int, idx, -1, fit_off, fl, len);
                        lemma_live_sum_insert(old_live, (fit_off, len));
                        self.live = Ghost(old_live.insert((fit_off, len)));
                    }
                    None => {
                        lemma_alloc_bump_post(self.free.entries@, self.top as int, len as int);
                        if len > 0 {
                            lemma_alloc_bump_partition(old_live, self.free.entries@, self.top, len);
                            lemma_live_sum_insert(old_live, (self.top, len));
                            self.live = Ghost(old_live.insert((self.top, len)));
                        }
                    }
                }
            }
        }
        self.top = plan.top;
        self.free_bytes = plan.free_bytes;
        Some(plan.off)
    }

    #[verifier::rlimit(45)]
    pub fn free_offset(&mut self, off: usize, len: usize, cap: usize)
        requires
            old(self).inv(cap),
            len > 0,
            len <= usize::MAX - (PAGE - 1),
            old(self).live@.contains((off, round_up_page(len as int) as usize)),
        ensures
            final(self).inv(cap),
            final(self).top <= old(self).top,
            final(self).live@ == old(self).live@.remove((off, round_up_page(len as int) as usize)),
            (final(self).top as int) - (final(self).free_bytes as int)
                == (old(self).top as int) - (old(self).free_bytes as int) - round_up_page(len as int),
    {
        let len = next_multiple_of_page(len);
        let ghost orig_off = off;
        let ghost orig_len = len;
        let ghost orig_top = self.top as int;
        let ghost orig_s = self.free.entries@;
        let ghost orig_live = self.live@;

        proof {
            lemma_live_elem(orig_live, orig_top, (orig_off, orig_len));
            lemma_live_free_disjoint_elem(orig_live, orig_s, (orig_off, orig_len));
            lemma_sum_disjoint_bounded(
                orig_s,
                orig_top,
                orig_off as int,
                orig_len as int,
            );
        }

        let right = self.free.remove_span(off + len);
        let ghost after_right = self.free.entries@;
        let ghost mut right_idx: int = -1;
        proof {
            if let Some(l) = right {
                right_idx = lemma_extract_removed(orig_s, after_right, (orig_off + orig_len) as usize, l);
                lemma_bounded_elem(orig_s, self.top as int, right_idx);
                assert((orig_off as int + orig_len as int) + (l as int) < self.top as int);
                lemma_remove_preserves_bounded(orig_s, right_idx, self.top as int);
            }
        }

        let prev = self.free.prev_before(off);
        let ghost (prev_ar_idx, prev_orig_idx) = lemma_extract_prev_orig(
            orig_s,
            after_right,
            right_idx,
            off,
            prev,
        );
        let ghost mut left_orig_idx: int = -1;
        proof {
            lemma_sum_nonneg(after_right, 0);
            if let Some((o, l)) = prev {
                lemma_wf_elem(after_right, prev_ar_idx);
                if (o as int) + (l as int) == off as int {
                    left_orig_idx = prev_orig_idx;
                    lemma_bounded_elem(after_right, self.top as int, prev_ar_idx);
                    lemma_remove_preserves_bounded(after_right, prev_ar_idx, self.top as int);
                    lemma_sum_remove(after_right, prev_ar_idx);
                    lemma_sum_nonneg(after_right.remove(prev_ar_idx), 0);
                }
            }
        }

        let plan = plan_free(self.top, self.free_bytes, off, len, right, prev);

        if let Some(o) = plan.remove_left {
            let removed_l = self.free.remove_span(o);
            proof {
                let (_, l) = prev.unwrap();
                match removed_l {
                    Some(ll) => {
                        lemma_extract_unique_removed(after_right, self.free.entries@, o, ll, prev_ar_idx, l);
                    }
                    None => {
                        assert(after_right[prev_ar_idx].0 != o);
                        assert(false);
                    }
                }
            }
        }

        let ghost trimmed_s = self.free.entries@;
        let ghost merged_off: usize = match plan.insert {
            Some((ins_off, _)) => ins_off,
            None => plan.top,
        };
        let ghost merged_len: usize = match plan.insert {
            Some((_, ins_len)) => ins_len,
            None => (orig_top - (plan.top as int)) as usize,
        };
        proof {
            lemma_free_map_back(orig_s, after_right, trimmed_s, right_idx, left_orig_idx, prev_ar_idx);
            lemma_free_nonadj_helper(
                orig_s,
                orig_off as int,
                orig_len as int,
                trimmed_s,
                merged_off as int,
                merged_len as int,
                right_idx,
                left_orig_idx,
                prev_orig_idx,
                prev_ar_idx,
            );
            lemma_free_map_fwd_from_removes(orig_s, after_right, trimmed_s, right_idx, left_orig_idx, prev_ar_idx);
        }

        if let Some((ins_off, ins_len)) = plan.insert {
            self.free.insert_span(ins_off, ins_len);
            proof {
                lemma_extract_inserted_bounded(trimmed_s, self.free.entries@, ins_off, ins_len, self.top as int);
                lemma_free_partition(
                    orig_live,
                    orig_s,
                    trimmed_s,
                    self.free.entries@,
                    orig_top,
                    orig_off,
                    orig_len,
                    merged_off,
                    merged_len,
                    right_idx,
                    left_orig_idx,
                    prev_ar_idx,
                    false,
                );
                lemma_live_sum_remove(orig_live, (orig_off, orig_len));
                self.live = Ghost(orig_live.remove((orig_off, orig_len)));
            }
        } else {
            proof {
                lemma_free_check_shrink(trimmed_s, merged_off as int, merged_len as int, self.top as int);
                lemma_sum_nonneg(trimmed_s, 0);
                lemma_free_partition(
                    orig_live,
                    orig_s,
                    trimmed_s,
                    trimmed_s,
                    orig_top,
                    orig_off,
                    orig_len,
                    merged_off,
                    merged_len,
                    right_idx,
                    left_orig_idx,
                    prev_ar_idx,
                    true,
                );
                lemma_live_sum_remove(orig_live, (orig_off, orig_len));
                self.live = Ghost(orig_live.remove((orig_off, orig_len)));
            }
        }
        self.top = plan.top;
        self.free_bytes = plan.free_bytes;
    }
}

pub proof fn lemma_largest_bounds_exact(s: &Spans, cap: usize)
    requires
        s.inv(cap),
    ensures
        s.free.max_spec() >= 0,
        s.free.max_spec() <= s.free.sum_spec(),
        s.exact_largest(cap) >= 0,
        s.exact_largest(cap) <= (cap as int) - (START as int),
{
    lemma_max_le_sum(s.free.entries@, 0);
    lemma_sum_nonneg(s.free.entries@, 0);
    lemma_max_nonneg(s.free.entries@, 0);
    if s.free.entries.len() > 0 {
        reveal(seq_bounded);
        lemma_sum_bound_by_range(s.free.entries@, 0, START as int, s.top as int);
    }
}

} // verus!

#[allow(dead_code)]
#[path = "../../crates/techne-vm/src/alloc/spans.rs"]
mod _prod_spans;

#[allow(dead_code)]
mod _prod_sync {
    use super::_prod_spans as prod;

    const _: () = assert!(prod::PAGE == super::PAGE);
    const _: () = assert!(prod::START == super::START);

    fn _alloc_plan(p: prod::AllocPlan) -> super::AllocPlan {
        super::AllocPlan { off: p.off, top: p.top, free_bytes: p.free_bytes, remove: p.remove, insert: p.insert }
    }

    fn _free_plan(p: prod::FreePlan) -> super::FreePlan {
        super::FreePlan { top: p.top, free_bytes: p.free_bytes, remove_left: p.remove_left, insert: p.insert }
    }
}

fn main() {}
