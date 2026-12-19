//! Opt-in diagnostics at the interpreter/JIT boundary, not instrumentation
//! of generated code. Fixed storage holds no guest values or code pointers.
use super::Vm;
use crate::{
    alloc::Reservation,
    code::{Code, Op},
    heap::{Kind, is_kind},
    jit,
    value::Value,
};

const SITES: usize = 64;
const NAME: usize = 80;

pub(crate) enum Detail {
    Aggregate,
    Sites,
}

struct Site {
    name: [u8; NAME],
    len: usize,
    file: u32,
    pos: u32,
    pc: usize,
    status: u32,
    op: Option<Op>,
    kinds: [&'static str; 2],
    count: u64,
}

/// Exclusive upper bounds for VM pause buckets, in microseconds. The final
/// counter in each histogram counts pauses at or above the last bound.
pub const PAUSE_US: [u64; 12] = [125, 250, 500, 1000, 2000, 4000, 8000, 16000, 32000, 64000, 128000, 256000];

/// Aggregate counts since this world opted in. Native returns count runs,
/// not individual calls within a run. Histograms include VM housekeeping.
#[derive(Clone, Copy, Debug, Default)]
#[non_exhaustive]
pub struct Diagnostics {
    /// Ordinary collection requests, including stress work if configured.
    pub regular: [u64; PAUSE_US.len() + 1],
    /// Forced collections, including memory pressure and code reclamation.
    pub full: [u64; PAUSE_US.len() + 1],
    pub native_returns: u64,
    pub slow_steps: u64,
    pub entry_misses: u64,
    /// Compiler results received, including unsuccessful and cancelled jobs.
    pub compiler_results: u64,
    /// Summed worker elapsed time for these results, not foreground CPU time.
    pub compiler_time: std::time::Duration,
}

#[derive(Clone, Copy)]
pub(super) enum Collection {
    Regular,
    Full,
}

pub(super) struct Stats {
    pub totals: Diagnostics,
    statuses: [u64; 10],
    pub helpers: [u64; 3],
    sites: Option<Box<[Option<Site>; SITES]>>,
    overflow: u64,
    _charged: Option<Reservation>,
}

impl Stats {
    pub(super) fn pause(&mut self, collection: Collection, elapsed: std::time::Duration) {
        let counts = match collection {
            Collection::Regular => &mut self.totals.regular,
            Collection::Full => &mut self.totals.full,
        };
        let micros = elapsed.as_micros();
        let i = PAUSE_US.partition_point(|&bound| u128::from(bound) <= micros);
        counts[i] = counts[i].saturating_add(1);
    }

    fn record(&mut self, code: &Code, pc: usize, status: u32, op: Option<Op>, kinds: [&'static str; 2]) {
        let Some(sites) = &mut self.sites else { return };
        let mut len = code.name.len().min(NAME);
        while !code.name.is_char_boundary(len) {
            len -= 1;
        }
        let name = &code.name.as_bytes()[..len];
        for slot in sites.iter_mut() {
            if let Some(site) = slot {
                if site.name[..site.len] == *name
                    && site.file == code.file
                    && site.pos == code.pos
                    && site.pc == pc
                    && site.status == status
                    && site.kinds == kinds
                {
                    site.count += 1;
                    return;
                }
            } else {
                let mut stored = [0; NAME];
                stored[..len].copy_from_slice(name);
                *slot = Some(Site { name: stored, len, file: code.file, pos: code.pos, pc, status, op, kinds, count: 1 });
                return;
            }
        }
        self.overflow += 1;
    }

    fn report(&self) {
        let Some(sites) = &self.sites else { return };
        eprintln!(
            "jit-stats: boundary-statuses {:?}; helpers [step, call, tail] {:?}; unlisted {}",
            self.statuses, self.helpers, self.overflow
        );
        for site in sites.iter().flatten() {
            let name = std::str::from_utf8(&site.name[..site.len]).expect("a character boundary");
            eprintln!(
                "jit-exit: {} {} file={} pos={} pc={} status={} {:?} {:?}",
                site.count, name, site.file, site.pos, site.pc, site.status, site.op, site.kinds
            );
        }
    }
}

fn kind(v: Value) -> &'static str {
    if v.is_int() {
        "fixnum"
    } else if v.is_float() {
        "float"
    } else if is_kind(v, Kind::BigInt) {
        "bignum"
    } else if is_kind(v, Kind::Pair) {
        "pair"
    } else if is_kind(v, Kind::Vector) {
        "vector"
    } else {
        "other"
    }
}

impl Vm {
    /// Start recording for this world only. Repeated calls preserve counts.
    /// No guest access is granted. A snapshot's child worlds start disabled.
    pub fn enable_diagnostics(&mut self) -> Result<(), super::Error> {
        self.start_diagnostics(Detail::Aggregate)
    }

    pub(crate) fn start_diagnostics(&mut self, detail: Detail) -> Result<(), super::Error> {
        if let Some(stats) = &self.jit_stats {
            if matches!(detail, Detail::Sites) && stats.sites.is_none() {
                return Err(super::Error::new("request JIT sites before enabling aggregate diagnostics"));
            }
            return Ok(());
        }
        let bytes = size_of::<Stats>()
            + match detail {
                Detail::Aggregate => 0,
                Detail::Sites => size_of::<[Option<Site>; SITES]>(),
            };
        self.admit_without_collecting(bytes)?;
        let budget = self.regs.budget();
        let charged = budget.charge(bytes).map_err(|_| self.refusal(bytes))?;
        let _account = budget.enter();
        self.jit_stats = Some(Box::new(Stats {
            totals: Diagnostics::default(),
            statuses: [0; 10],
            helpers: [0; 3],
            sites: match detail {
                Detail::Aggregate => None,
                Detail::Sites => Some(Box::new(std::array::from_fn(|_| None))),
            },
            overflow: 0,
            _charged: charged,
        }));
        Ok(())
    }

    /// Copy the counters without allocating or calling into the guest.
    pub fn diagnostics(&self) -> Option<Diagnostics> {
        let s = self.jit_stats.as_ref()?;
        Some(Diagnostics {
            native_returns: s.statuses[jit::RETURNED as usize],
            slow_steps: s.statuses[jit::STEP as usize],
            entry_misses: s.statuses[jit::INTERPRET as usize],
            ..s.totals
        })
    }

    /// Called only after registers have been published/rederived, before
    /// executing a slow instruction or resuming the interpreter. Without
    /// diagnostics this is one test, inline: every return from native
    /// code passes here.
    #[inline(always)]
    pub(super) fn note_jit_exit(&mut self, code: *const Code, pc: usize, bp: usize, status: u32) {
        if self.jit_stats.is_some() {
            self.record_jit_exit(code, pc, bp, status);
        }
    }

    #[cold]
    #[inline(never)]
    fn record_jit_exit(&mut self, code: *const Code, pc: usize, bp: usize, status: u32) {
        let Some(stats) = &mut self.jit_stats else { return };
        stats.statuses[status as usize] += 1;
        if status == jit::RETURNED || stats.sites.is_none() {
            return;
        }
        let code = unsafe { &*code };
        let at = if matches!(status, jit::ERROR | jit::WAIT | jit::RESUME | jit::RET_MOVED) { pc.saturating_sub(1) } else { pc };
        let op = code.jit.ops.get().and_then(|ops| ops.get(at)).copied();
        let read = |r: u16| self.regs.get(bp + r as usize).copied().map_or("missing", kind);
        // Operand classes are meaningful for STEP only; other exits can
        // have overwritten the destination with a call's result already.
        let kinds = if status == jit::STEP {
            match op {
                Some(
                    Op::Add { a, b, .. }
                    | Op::Sub { a, b, .. }
                    | Op::Mul { a, b, .. }
                    | Op::Quo { a, b, .. }
                    | Op::Rem { a, b, .. }
                    | Op::Mod { a, b, .. }
                    | Op::Lt { a, b, .. }
                    | Op::Le { a, b, .. }
                    | Op::NumEq { a, b, .. }
                    | Op::JNLt { a, b, .. }
                    | Op::JNLe { a, b, .. }
                    | Op::JNNumEq { a, b, .. },
                ) => [read(a), read(b)],
                Some(Op::AddI { a, .. } | Op::SubI { a, .. } | Op::JNLtI { a, .. } | Op::JNGtI { a, .. } | Op::JNEqI { a, .. }) => {
                    [read(a), "fixnum"]
                }
                Some(Op::VRef { v, i, .. } | Op::VSet { v, i, .. }) => [read(v), read(i)],
                Some(Op::Car { a, .. } | Op::Cdr { a, .. }) => [read(a), "-"],
                _ => ["-", "-"],
            }
        } else {
            ["-", "-"]
        };
        stats.record(code, pc, status, op, kinds);
    }

    #[inline]
    pub(crate) fn note_jit_helper(&mut self, helper: usize) {
        if let Some(stats) = &mut self.jit_stats {
            stats.helpers[helper] += 1;
        }
    }

    pub(crate) fn report_jit_stats(&self) {
        if let Some(stats) = &self.jit_stats {
            stats.report();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diagnostics_belong_to_one_world() {
        let mut vm = Vm::new();
        assert!(vm.diagnostics().is_none());
        vm.enable_diagnostics().unwrap();
        vm.collect();
        vm.full_collect();
        vm.enable_diagnostics().unwrap();
        let d = vm.diagnostics().unwrap();
        assert_eq!(d.regular.iter().sum::<u64>(), 1);
        assert_eq!(d.full.iter().sum::<u64>(), 1);
        let mut child = vm.snapshot().unwrap().world();
        assert!(child.diagnostics().is_none());
        child.set_memory_limit(child.held().total());
        assert!(child.enable_diagnostics().is_err());
        assert!(child.diagnostics().is_none());
    }

    #[test]
    fn overflow_is_counted_without_changing_the_result() {
        let mut vm = Vm::new();
        let _world = vm.enter_account();
        vm.start_diagnostics(Detail::Sites).unwrap();
        vm.set_jit(Some(1));
        let value = vm.eval_source("(define (overflow x) (+ x 1)) (overflow 140737488355327)").unwrap();
        assert_eq!(vm.repr(&value), "140737488355328");
        let stats = vm.jit_stats.as_ref().unwrap();
        assert!(stats.statuses[jit::STEP as usize] > 0);
        assert!(vm.diagnostics().unwrap().compiler_results > 0);
        assert!(stats.sites.as_ref().unwrap().iter().flatten().any(|s| s.status == jit::STEP && s.kinds == ["fixnum", "fixnum"]));
    }

    #[test]
    fn site_storage_is_bounded_and_unicode_names_are_truncated_safely() {
        let mut vm = Vm::new();
        let _world = vm.enter_account();
        vm.set_jit(None);
        let name = format!("{}🦀", "a".repeat(NAME - 1));
        let f = vm.eval_source_raw(&format!("(define ({name} x) x) {name}")).unwrap();
        let code = vm.closure_code(f);
        vm.start_diagnostics(Detail::Sites).unwrap();
        for pc in 0..SITES + 10 {
            vm.note_jit_exit(code, pc, 0, jit::EXIT);
        }
        let stats = vm.jit_stats.as_ref().unwrap();
        let sites = stats.sites.as_ref().unwrap();
        assert_eq!(sites.iter().flatten().count(), SITES);
        assert_eq!(stats.overflow, 10);
        assert_eq!(stats.statuses[jit::EXIT as usize], (SITES + 10) as u64);
        for site in sites.iter().flatten() {
            assert_eq!(site.len, NAME - 1);
            assert!(std::str::from_utf8(&site.name[..site.len]).is_ok());
        }
    }
}
