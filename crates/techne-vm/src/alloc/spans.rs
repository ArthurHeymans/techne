//! Pure, std-free, `unsafe`-free core of the cage span allocator.
//!
//! `next_multiple_of_page`, `plan_alloc`, and `plan_free` keep their bodies in
//! `spans/*.rs` so `verify/verus/spans.rs` verifies the exact same source code
//! via `include!` without adding `vstd` to Cargo dependencies.

pub(crate) const PAGE: usize = 4096;
/// Spans start here: no object is at the base.
pub(crate) const START: usize = 64 << 10;

pub(crate) trait SpanMap: Default {
    fn first_fit(&self, len: usize) -> Option<(usize, usize)>;
    fn prev_before(&self, off: usize) -> Option<(usize, usize)>;
    fn insert_span(&mut self, off: usize, len: usize);
    fn remove_span(&mut self, off: usize) -> Option<usize>;
    fn max_len(&self) -> usize;
    fn sum_len(&self) -> usize;
}

pub(crate) struct AllocPlan {
    pub(crate) off: usize,
    pub(crate) top: usize,
    pub(crate) free_bytes: usize,
    pub(crate) remove: Option<usize>,
    pub(crate) insert: Option<(usize, usize)>,
}

pub(crate) struct FreePlan {
    pub(crate) top: usize,
    pub(crate) free_bytes: usize,
    pub(crate) remove_left: Option<usize>,
    pub(crate) insert: Option<(usize, usize)>,
}

pub(crate) fn next_multiple_of_page(len: usize) -> usize {
    include!("spans/next_multiple_of_page.rs")
}

pub(crate) fn plan_alloc(fit: Option<(usize, usize)>, top: usize, free_bytes: usize, len: usize, cap: usize) -> Option<AllocPlan> {
    include!("spans/plan_alloc.rs")
}

// Verus (rustc 1.100.1) rejects `if let ... &&` let-chains in conditions.
#[allow(clippy::collapsible_if)]
pub(crate) fn plan_free(
    top: usize,
    free_bytes: usize,
    mut off: usize,
    mut len: usize,
    right: Option<usize>,
    prev: Option<(usize, usize)>,
) -> FreePlan {
    include!("spans/plan_free.rs")
}

pub(crate) struct Spans<M> {
    /// Everything from here on is untouched.
    pub(crate) top: usize,
    /// Free spans below `top` by offset, none adjacent to another or to `top`.
    pub(crate) free: M,
    /// Their bytes.
    pub(crate) free_bytes: usize,
}

impl<M: SpanMap> Spans<M> {
    pub(crate) fn new() -> Self {
        Spans { top: START, free: M::default(), free_bytes: 0 }
    }

    pub(crate) fn largest(&self, cap: usize) -> usize {
        let rest = cap - self.top;
        // No free span is larger than all of them together.
        if rest >= self.free_bytes { rest } else { self.free.max_len().max(rest) }
    }

    pub(crate) fn used(&self) -> usize {
        debug_assert_eq!(self.free_bytes, self.free.sum_len());
        self.top - START - self.free_bytes
    }

    pub(crate) fn alloc_offset(&mut self, len: usize, cap: usize) -> Option<usize> {
        let len = next_multiple_of_page(len);
        let fit = self.free.first_fit(len);
        let plan = plan_alloc(fit, self.top, self.free_bytes, len, cap)?;
        if let Some(o) = plan.remove {
            self.free.remove_span(o);
        }
        if let Some((o, l)) = plan.insert {
            self.free.insert_span(o, l);
        }
        self.top = plan.top;
        self.free_bytes = plan.free_bytes;
        Some(plan.off)
    }

    pub(crate) fn free_offset(&mut self, off: usize, len: usize) {
        let len = next_multiple_of_page(len);
        let right = self.free.remove_span(off + len);
        let prev = self.free.prev_before(off);
        let plan = plan_free(self.top, self.free_bytes, off, len, right, prev);
        if let Some(o) = plan.remove_left {
            self.free.remove_span(o);
        }
        if let Some((o, l)) = plan.insert {
            self.free.insert_span(o, l);
        }
        self.top = plan.top;
        self.free_bytes = plan.free_bytes;
    }
}
