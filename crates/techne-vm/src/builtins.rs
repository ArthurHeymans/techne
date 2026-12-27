//! Native procedures.
//!
//! Natives receive their arguments as a window of the (rooted) register stack.
//! Allocation can move objects, so natives read arguments again after
//! allocating. Natives that build several objects reserve one block with
//! `Bulk` and carve the objects out of it, so only one collection can happen.

use std::hash::{Hash, Hasher};

use rustc_hash::{FxHashMap, FxHasher};

use crate::{
    heap::{self, Kind, field, header, is_kind, kind_of, len_of, set_field, str_bytes},
    num::{self, N},
    reader::{self, intern, symbol_name},
    value::{Special, Value},
    vm::{Capability, Error, Native, NativeImpl, SpecialObj, Vm, init_ascii_with, init_string, init_string_with},
};

type R = Result<Value, Error>;

pub fn type_error(who: &str, expected: &str, got: Value) -> Error {
    Error::violation(format!("{who}: expected {expected}, got {}", brief(got)))
}

pub fn index_error(who: &str, v: Value, k: Value) -> Error {
    Error::violation(format!("{who}: bad index {} for {}", brief(k), brief(v)))
}

#[inline(always)]
fn arg(vm: &Vm, args: usize, i: usize) -> Value {
    vm.regs[args + i]
}

/// Contiguous allocation carved into several objects.
pub(crate) struct Bulk {
    p: *mut u64,
    old: bool,
}

impl Bulk {
    /// Room for objects totalling `words`: one nursery block when it fits
    /// (at most one collection, here), else objects allocated one by one in
    /// the old generation (which never collects), once admitted
    /// (`Vm::admit`).
    pub fn new(vm: &mut Vm, words: usize) -> Result<Bulk, Error> {
        if words >= vm.heap.nursery_capacity() / 2 {
            vm.admit_items(words, 8, 0)?;
        }
        Ok(Bulk::reserve(vm, words))
    }

    /// `new` without admitting: for what was admitted before.
    pub fn reserve(vm: &mut Vm, words: usize) -> Bulk {
        if words < vm.heap.nursery_capacity() / 2 {
            Bulk { p: vm.reserve_nursery(words), old: false }
        } else {
            Bulk { p: std::ptr::null_mut(), old: true }
        }
    }

    /// A list of small pairs is not one large object. Let it use the
    /// existing nursery rather than individually allocating every pair in
    /// old space above the general bulk allocator's half-nursery cutoff.
    pub fn list(vm: &mut Vm, count: usize) -> Result<Bulk, Error> {
        let words = 3 * count;
        // Preserve bulk admission even when these pairs now fit the
        // nursery: their eventual promotion still consumes old space.
        if words >= vm.heap.nursery_capacity() / 2 {
            vm.admit_items(words, 8, 0)?;
        }
        Ok(Bulk::reserve_list(vm, words))
    }

    /// `list` without admitting: its pair words have already been admitted.
    ///
    /// A large list the nursery has no room left for goes to the old
    /// generation instead of collecting first: a collection here would
    /// promote what the caller still holds (for `reverse` or `append`, a list
    /// as large as this one) only for it to die once the new list is made.
    /// Only while no old-generation cycle runs: during one, the new pairs
    /// would survive it, and the old generation would grow past its pace.
    pub fn reserve_list(vm: &mut Vm, words: usize) -> Bulk {
        let capacity = vm.heap.nursery_capacity();
        let instead_of_collecting = words >= capacity / 2 && !vm.heap.stress && !vm.heap.has_room(words) && vm.heap.old_idle();
        if words <= capacity && !instead_of_collecting {
            Bulk { p: vm.reserve_nursery(words), old: false }
        } else {
            Bulk { p: std::ptr::null_mut(), old: true }
        }
    }
    pub fn take(&mut self, vm: &mut Vm, words: usize) -> *mut u64 {
        if self.old {
            return vm.heap.alloc_old(words);
        }
        let p = self.p;
        self.p = unsafe { p.add(words) };
        p
    }
    pub fn pair(&mut self, vm: &mut Vm, car: Value, cdr: Value) -> Value {
        // In the old generation, long lists of old or immediate values need
        // no remembering (and the next minor collection no scanning).
        let p = if self.old { vm.heap.alloc_old_holding(3, &[car, cdr]) } else { self.take(vm, 3) };
        unsafe {
            *p = header(Kind::Pair, 2, 0);
            set_field(p, 0, car);
            set_field(p, 1, cdr);
        }
        Value::ptr(p)
    }
}

/// If `v` is a pair, return `(car, cdr)`.
#[inline(always)]
fn pair_parts(v: Value) -> Option<(Value, Value)> {
    is_kind(v, Kind::Pair).then(|| unsafe { (field(v.as_ptr(), 0), field(v.as_ptr(), 1)) })
}

/// If `v` is a heap object of `kind`, return its field count.
#[inline(always)]
fn kind_len(v: Value, kind: Kind) -> Option<usize> {
    is_kind(v, kind).then(|| unsafe { len_of(v.as_ptr()) })
}

/// Heap object kind tag, if `v` is a pointer.
#[inline(always)]
fn obj_kind(v: Value) -> Option<u8> {
    v.is_ptr().then(|| unsafe { kind_of(v.as_ptr()) })
}

/// Read field `i` of a value-holding heap object of `kind` if in bounds.
#[inline(always)]
fn obj_field(v: Value, kind: Kind, i: usize) -> Option<Value> {
    debug_assert!(matches!(
        kind,
        Kind::Pair
            | Kind::Vector
            | Kind::Box
            | Kind::Record
            | Kind::Rtd
            | Kind::Ratio
            | Kind::Complex
            | Kind::Dict
            | Kind::Set
            | Kind::Node
    ));
    if !matches!(
        kind,
        Kind::Pair
            | Kind::Vector
            | Kind::Box
            | Kind::Record
            | Kind::Rtd
            | Kind::Ratio
            | Kind::Complex
            | Kind::Dict
            | Kind::Set
            | Kind::Node
    ) || !is_kind(v, kind)
    {
        return None;
    }
    let p = v.as_ptr();
    // SAFETY: `v` has a value-holding `kind` whose `len_of` counts value fields.
    unsafe { (i < len_of(p)).then(|| field(p, i)) }
}

/// Borrow the raw bytes of a string or bytevector.
///
/// # Safety
/// The returned slice borrows the VM heap; callers must not retain it across
/// any allocation, collection, or heap mutation.
#[inline(always)]
unsafe fn obj_bytes<'a>(v: Value) -> Option<&'a [u8]> {
    (is_kind(v, Kind::String) || is_kind(v, Kind::Bytevector)).then(|| unsafe { str_bytes(v.as_ptr()) })
}

/// The length of a proper list; an error for an improper or circular one.
pub(crate) fn list_len(l: Value, who: &str) -> Result<usize, Error> {
    // Brent's cycle detection: keep a checkpoint for successively longer
    // spans. Once inside a cycle, a span at least as long as its period
    // must revisit the checkpoint. Proper lists need only one cdr per pair.
    let (mut cursor, mut checkpoint, mut n) = (l, l, 0usize);
    while let Some((_, next)) = pair_parts(cursor) {
        cursor = next;
        n += 1;
        if cursor == checkpoint {
            return Err(type_error(who, "proper list", l));
        }
        if n.is_power_of_two() {
            checkpoint = cursor;
        }
    }
    if cursor != Value::NIL {
        return Err(type_error(who, "proper list", l));
    }
    Ok(n)
}

pub fn list_values(l: Value) -> Option<Vec<Value>> {
    // Reject cycles before allocating an ever-growing result.
    let len = list_len(l, "list conversion").ok()?;
    let mut out = Vec::with_capacity(len);
    let mut l = l;
    while let Some((car, cdr)) = pair_parts(l) {
        out.push(car);
        l = cdr;
    }
    (l == Value::NIL).then_some(out)
}

/// Human-readable description of a raised object: its irritants each
/// brief, and all of them cut short after four times as much (one object
/// many irritants refer to would make far more text than it holds).
pub fn condition_message(vm: &Vm, v: Value) -> String {
    if let Some((msg, irritants)) = error_object_parts(vm, v) {
        let heap = vm.read_heap();
        let val = heap.value(msg);
        let msg = heap.into_string_bytes(val).unwrap_or_default();
        let mut s = String::from_utf8_lossy(&msg[..msg.len().min(BRIEF)]).into_owned();
        if msg.len() > BRIEF {
            s.push_str("...");
        }
        let end = s.len() + 4 * BRIEF;
        for i in list_items(irritants) {
            if s.len() > end {
                s.push_str(" ...");
                break;
            }
            s.push(' ');
            s.push_str(&brief(i));
        }
        s
    } else {
        format!("uncaught exception: {}", brief(v))
    }
}

/// Message and irritants of an error object.
pub fn error_object_parts(vm: &Vm, v: Value) -> Option<(Value, Value)> {
    if kind_len(v, Kind::Record) != Some(4) || obj_field(v, Kind::Record, 0) != Some(vm.special(SpecialObj::ErrorRtd)) {
        return None;
    }
    let (message, irritants) = (obj_field(v, Kind::Record, 1)?, obj_field(v, Kind::Record, 2)?);
    // Records can be constructed or mutated through Lisp's internal APIs.
    // A descriptor alone does not make these payloads safe to interpret.
    (is_kind(message, Kind::String) && list_len(irritants, "error irritants").is_ok()).then_some((message, irritants))
}

fn list_items(mut l: Value) -> impl Iterator<Item = Value> {
    std::iter::from_fn(move || {
        let (car, cdr) = pair_parts(l)?;
        l = cdr;
        Some(car)
    })
}

/// Borrow a string while the VM cannot collect or mutate its heap.
pub(crate) fn string_arg<'a>(vm: &'a Vm, v: Value, who: &str) -> Result<&'a [u8], Error> {
    let heap = vm.read_heap();
    let val = heap.value(v);
    heap.into_string_bytes(val).ok_or_else(|| type_error(who, "string", v))
}

pub(crate) fn str_arg<'a>(vm: &'a Vm, v: Value, who: &str) -> Result<&'a str, Error> {
    Ok(heap::utf8(string_arg(vm, v, who)?))
}

pub(crate) fn int_arg(v: Value, who: &str) -> Result<i64, Error> {
    if v.is_int() { Ok(v.as_int()) } else { num::integer(v, who) }
}

pub(crate) fn index_arg(v: Value, who: &str) -> Result<usize, Error> {
    let i = int_arg(v, who)?;
    usize::try_from(i).map_err(|_| Error::new(format!("{who}: negative index {i}")))
}

// ----- printing -----

pub fn repr(v: Value) -> String {
    let mut s = String::new();
    print(&mut s, v, true);
    s
}

/// Which objects `write` marks with datum labels.
#[derive(Clone, Copy, PartialEq)]
pub enum Sharing {
    /// Only where a datum contains itself, so that printing ends (`write`,
    /// `display`).
    Cycles,
    /// Every object reached twice (`write-shared`).
    All,
    /// None (`write-simple`): a cycle does not end.
    None,
}

pub fn print(out: &mut String, v: Value, write: bool) {
    print_with(out, v, write, Sharing::Cycles)
}

pub fn print_with(out: &mut String, v: Value, write: bool, sharing: Sharing) {
    print_within(out, v, write, sharing, usize::MAX);
}

/// `print_with`, stopping once `out` holds about `limit` bytes (a
/// datum's shared parts can make far more text than the datum holds, and
/// `Sharing::None` none that ends); whether all of `v` was printed.
pub fn print_within(out: &mut String, v: Value, write: bool, sharing: Sharing, limit: usize) -> bool {
    // Diagnostic prefixes use None: finding all cycle labels first would
    // traverse an entire graph even when only a few bytes were requested.
    let labels = if sharing == Sharing::None { FxHashMap::default() } else { labeled(v, sharing == Sharing::All) };
    let mut printer = Printer { out, write, labels, next: 0, limit, over: false };
    printer.print(v);
    !printer.over
}

/// An upper bound on a number's bits without copying its limbs. Ratios
/// contain integers and complexes contain reals, so this walks at most
/// seven values, independently of the sizes of their numeric payloads.
fn printed_number_bits(v: Value) -> u64 {
    let kind = if is_kind(v, Kind::Ratio) {
        Some(Kind::Ratio)
    } else if is_kind(v, Kind::Complex) {
        Some(Kind::Complex)
    } else {
        None
    };
    if let Some(kind) = kind {
        let (Some(a), Some(b)) = (obj_field(v, kind, 0), obj_field(v, kind, 1)) else {
            return 0;
        };
        printed_number_bits(a).saturating_add(printed_number_bits(b))
    } else {
        num::value_bits(v)
    }
}

/// Bytes of `brief`.
const BRIEF: usize = 4096;

/// `repr` cut short after about 4 KB, with `...`: for messages.
pub fn brief(v: Value) -> String {
    let mut s = String::new();
    if !print_within(&mut s, v, true, Sharing::None, BRIEF) {
        s.push_str("...");
    }
    s
}

/// Fields of an object `print` descends into.
fn children(v: Value) -> &'static [Value] {
    if !v.is_ptr() {
        return &[];
    }
    let p = v.as_ptr();
    unsafe {
        let k = kind_of(p);
        let (from, to) = match k {
            k if k == Kind::Pair as u8 => (0, 2),
            k if k == Kind::Vector as u8
                || k == Kind::Box as u8
                || k == Kind::Dict as u8
                || k == Kind::Set as u8
                || k == Kind::Node as u8 =>
            {
                (0, len_of(p))
            }
            // A continuation's are the stack: its type has no list of names.
            k if k == Kind::Record as u8 && obj_field(field(p, 0), Kind::Rtd, 1) == Some(Value::FALSE) => return &[],
            k if k == Kind::Record as u8 => (1, len_of(p)),
            _ => return &[],
        };
        let n = to.saturating_sub(from);
        std::slice::from_raw_parts(heap::bytes_at(p, 8 * (1 + from), 8 * n).cast::<Value>(), n)
    }
}

/// The objects of `v` that need a label: those inside themselves, or with
/// `shared` every one reached more than once.
fn labeled(v: Value, shared: bool) -> FxHashMap<u64, Option<u32>> {
    enum Step {
        Enter(Value),
        Leave(Value),
    }
    // Absent: unvisited; false: on the current path; true: done.
    let mut state: FxHashMap<u64, bool> = FxHashMap::default();
    let mut labels = FxHashMap::default();
    let mut todo = vec![Step::Enter(v)];
    while let Some(step) = todo.pop() {
        match step {
            Step::Leave(x) => {
                state.insert(x.bits(), true);
            }
            Step::Enter(x) => {
                let fields = children(x);
                if fields.is_empty() {
                    continue;
                }
                match state.get(&x.bits()) {
                    Some(false) => {
                        labels.insert(x.bits(), None);
                    }
                    Some(true) if shared => {
                        labels.insert(x.bits(), None);
                    }
                    Some(true) => {}
                    None => {
                        state.insert(x.bits(), false);
                        todo.push(Step::Leave(x));
                        todo.extend(fields.iter().rev().map(|&f| Step::Enter(f)));
                    }
                }
            }
        }
    }
    labels
}

struct Printer<'a> {
    out: &'a mut String,
    write: bool,
    /// Objects printed with a label, and the label once printed.
    labels: FxHashMap<u64, Option<u32>>,
    next: u32,
    /// Where it stops (`print_within`), and whether it did.
    limit: usize,
    over: bool,
}

impl Printer<'_> {
    /// `#n#` for an object already printed, else its `#n=` if it needs one.
    /// Whether the object remains to be printed.
    fn label(&mut self, v: Value) -> bool {
        use std::fmt::Write as _;
        match self.labels.get(&v.bits()) {
            None => true,
            Some(Some(n)) => {
                let _ = write!(self.out, "#{n}#");
                false
            }
            Some(None) => {
                let n = self.next;
                self.next += 1;
                self.labels.insert(v.bits(), Some(n));
                let _ = write!(self.out, "#{n}=");
                true
            }
        }
    }

    fn print(&mut self, v: Value) {
        crate::nested(|| self.print_step(v));
        // Escapes, a symbol's name: what an atom printed past the limit goes.
        if self.out.len() > self.limit {
            let end = self.out.floor_char_boundary(self.limit);
            self.out.truncate(end);
            self.over = true;
        }
    }

    /// The bytes left before the limit; none marks the printer over it.
    fn left(&mut self) -> usize {
        let left = self.limit.saturating_sub(self.out.len());
        self.over |= left == 0;
        left
    }

    /// Bound an atom before escaping it: truncating only the final output
    /// would still copy a symbol's entire (possibly enormous) name.
    fn name(&mut self, name: &str, write: bool) {
        let left = self.left();
        let end = name.floor_char_boundary(left.min(name.len()));
        self.over |= end < name.len();
        if write {
            self.out.push_str(&reader::symbol_repr(&name[..end]));
        } else {
            self.out.push_str(&name[..end]);
        }
    }

    fn print_step(&mut self, v: Value) {
        use std::fmt::Write as _;
        if self.left() == 0 {
            return;
        }
        let write = self.write;
        let out = &mut *self.out;
        if v.is_int() {
            let _ = write!(out, "{}", v.as_int());
        } else if v.is_float() {
            out.push_str(&reader::float_repr(v.as_float()));
        } else if v.is_char() {
            if write {
                out.push_str(&reader::char_repr(v.as_char()));
            } else {
                out.push(v.as_char());
            }
        } else if v.is_symbol() {
            let name = symbol_name(v.as_symbol());
            self.name(&name, write);
        } else if v.is_native() {
            out.push_str("#<procedure>");
        } else if v.is_keyword() {
            out.push_str("#:");
            self.name(&symbol_name(v.as_keyword()), false);
        } else if v.is_cursor() {
            out.push_str(&format!("#<string-cursor {}>", v.as_cursor()));
        } else if let Some(s) = v.as_special() {
            out.push_str(match s {
                Special::Nil => "()",
                Special::False => "#f",
                Special::True => "#t",
                Special::Void => "#<void>",
                Special::Eof => "#<eof>",
                Special::Undefined => "#<undefined>",
                Special::Empty => "#<empty>",
                Special::Unset => "#<unset>",
            });
        } else {
            let Some(k) = obj_kind(v) else {
                out.push_str("#<unknown>");
                return;
            };
            match k {
                k if k == Kind::Pair as u8 => {
                    if !self.label(v) {
                        return;
                    }
                    let Some((car, mut l)) = pair_parts(v) else {
                        return;
                    };
                    self.out.push('(');
                    self.print(car);
                    while !self.labels.contains_key(&l.bits())
                        && !self.over
                        && let Some((head, tail)) = pair_parts(l)
                    {
                        self.out.push(' ');
                        self.print(head);
                        l = tail;
                    }
                    if l != Value::NIL {
                        self.out.push_str(" . ");
                        self.print(l);
                    }
                    self.out.push(')');
                }
                k if k == Kind::Vector as u8 => {
                    if !self.label(v) {
                        return;
                    }
                    self.out.push_str("#(");
                    for (i, &x) in children(v).iter().enumerate() {
                        if self.over {
                            break;
                        }
                        if i > 0 {
                            self.out.push(' ');
                        }
                        self.print(x);
                    }
                    self.out.push(')');
                }
                k if k == Kind::String as u8 => {
                    let s = heap::utf8(unsafe { obj_bytes(v) }.unwrap_or_default());
                    // No more than what fits: a long string's text is not copied.
                    let left = self.limit.saturating_sub(out.len());
                    let s = if s.len() > left {
                        self.over = true;
                        &s[..s.floor_char_boundary(left)]
                    } else {
                        s
                    };
                    if write {
                        out.push_str(&reader::string_repr(s));
                    } else {
                        out.push_str(s);
                    }
                }
                k if k == Kind::Bytevector as u8 => {
                    // Written byte by byte, up to the limit: a long one's
                    // text is never made whole.
                    out.push_str("#u8(");
                    for (i, b) in unsafe { obj_bytes(v) }.unwrap_or_default().iter().enumerate() {
                        if out.len() > self.limit {
                            self.over = true;
                            return;
                        }
                        if i > 0 {
                            out.push(' ');
                        }
                        let _ = write!(out, "{b}");
                    }
                    out.push(')');
                }
                k if k == Kind::BigInt as u8 => {
                    // Preflight BEFORE num::heap_int copies the limbs. A
                    // decimal digit takes fewer than four bits; 256 covers
                    // rounding each of at most four real integer parts up
                    // to a limb, without clipping a value that could fit.
                    if printed_number_bits(v) > (self.limit.saturating_sub(out.len()) as u64).saturating_mul(4).saturating_add(256) {
                        self.over = true;
                        return;
                    }
                    let n = num::heap_int(v);
                    // A decimal digit takes more than three bits.
                    if n.bits() / 3 > self.limit.saturating_sub(out.len()) as u64 {
                        self.over = true;
                        return;
                    }
                    let _ = write!(out, "{}", num::to_string_radix(&n, 10));
                }
                k if k == Kind::Ratio as u8 || k == Kind::Complex as u8 => {
                    if printed_number_bits(v) > (self.limit.saturating_sub(out.len()) as u64).saturating_mul(4).saturating_add(256) {
                        self.over = true;
                        return;
                    }
                    if let Ok(n) = num::num(v, "write") {
                        // As for a big integer: no digits past the limit.
                        if n.bits() / 3 > self.limit.saturating_sub(out.len()) as u64 {
                            self.over = true;
                            return;
                        }
                        out.push_str(&num::to_string_radix(&n, 10));
                    }
                }
                k if k == Kind::Closure as u8 => out.push_str("#<procedure>"),
                k if k == Kind::Box as u8 => {
                    if !self.label(v) {
                        return;
                    }
                    self.out.push_str("#&");
                    if let Some(inner) = obj_field(v, Kind::Box, 0) {
                        self.print(inner);
                    }
                }
                k if k == Kind::Table as u8 => out.push_str("#<hash-table>"),
                k if k == Kind::Dict as u8 || k == Kind::Set as u8 => {
                    if !self.label(v) {
                        return;
                    }
                    self.out.push_str(if k == Kind::Dict as u8 { "{" } else { "#{" });
                    let mut first = true;
                    crate::dict::visit_entries(v, |x| {
                        if self.over {
                            return false;
                        }
                        if !first {
                            self.out.push(' ');
                        }
                        first = false;
                        self.print(x);
                        !self.over
                    });
                    self.out.push('}');
                }
                k if k == Kind::Record as u8 => {
                    if !self.label(v) {
                        return;
                    }
                    let name = obj_field(v, Kind::Record, 0)
                        .and_then(|rtd| obj_field(rtd, Kind::Rtd, 0))
                        .filter(|s| s.is_symbol())
                        .map(|s| symbol_name(s.as_symbol()))
                        .unwrap_or_default();
                    self.out.push_str("#<");
                    self.name(&name, false);
                    let saved = std::mem::replace(&mut self.write, true);
                    for &x in children(v) {
                        if self.over {
                            break;
                        }
                        self.out.push(' ');
                        self.print(x);
                    }
                    self.write = saved;
                    self.out.push('>');
                }
                k if k == Kind::Rtd as u8 => {
                    out.push_str("#<record-type ");
                    if let Some(sym) = obj_field(v, Kind::Rtd, 0).filter(|s| s.is_symbol()) {
                        self.name(&symbol_name(sym.as_symbol()), false);
                    }
                    self.out.push('>');
                }
                k if k == Kind::Foreign as u8 => out.push_str("#<foreign>"),
                _ => out.push_str("#<unknown>"),
            }
        }
    }
}

/// `display`/`write`/`displayln` with an optional port after the value.
fn output(vm: &mut Vm, args: usize, n: usize, write: bool, newline: bool) -> R {
    if n == 0 {
        crate::stdlib::write_out(vm, None, if newline { "\n" } else { "" })?;
    } else {
        crate::ports::display_args(vm, args, (n > 1).then_some(args + 1), write, newline)?;
    }
    Ok(Value::VOID)
}

// ----- equality and hashing -----

#[inline]
pub fn eqv(a: Value, b: Value) -> bool {
    a == b || a.is_ptr() && b.is_ptr() && eqv_within(a, b, 2)
}

/// `eqv`, looking into numbers' parts at most `depth` deep: a complex
/// number's parts are reals, a ratio's integers, so a corrupt heap's
/// number that holds itself is not followed for ever.
fn eqv_within(a: Value, b: Value, depth: u32) -> bool {
    if a == b {
        return true;
    }
    if !a.is_ptr() || !b.is_ptr() {
        return false;
    }
    let (Some(k), Some(kb)) = (obj_kind(a), obj_kind(b)) else {
        return false;
    };
    if k != kb {
        return false;
    }
    match k {
        k if k == Kind::BigInt as u8 => unsafe { bignum_key(a) == bignum_key(b) },
        // Ratios are in lowest terms: equal ones have equal parts. Complex
        // numbers are equal when their parts are.
        k if (k == Kind::Ratio as u8 || k == Kind::Complex as u8) && depth > 0 => {
            let kind = if k == Kind::Ratio as u8 { Kind::Ratio } else { Kind::Complex };
            let (Some(a0), Some(a1), Some(b0), Some(b1)) =
                (obj_field(a, kind, 0), obj_field(a, kind, 1), obj_field(b, kind, 0), obj_field(b, kind, 1))
            else {
                return false;
            };
            eqv_within(a0, b0, depth - 1) && eqv_within(a1, b1, depth - 1)
        }
        _ => false,
    }
}

/// A bignum's sign and limbs (the header's GC flags vary between copies).
///
/// # Safety
/// `v` must be a live `Kind::BigInt` and the returned slice must not outlive
/// the next allocation, collection, or heap mutation.
unsafe fn bignum_key<'a>(v: Value) -> (bool, &'a [u64]) {
    unsafe {
        let p = v.as_ptr();
        let len = len_of(p);
        (*p & heap::NEGATIVE != 0, std::slice::from_raw_parts(heap::bytes_at(p, 8, 8 * len).cast::<u64>(), len))
    }
}

/// `equal?`: the same structure down to `eqv?` leaves. Iterative, and
/// after a budget of steps each pair of objects is compared once, so that
/// circular structure and heavily shared DAGs finish (a pair met again is
/// assumed equal: any difference fails the whole comparison anyway).
pub fn equal(a: Value, b: Value) -> bool {
    const BUDGET: usize = 100_000;
    // Leaves without the work list.
    if eqv(a, b) {
        return true;
    }
    if !a.is_ptr() || !b.is_ptr() {
        return false;
    }
    unsafe {
        let (k, l) = (kind_of(a.as_ptr()), kind_of(b.as_ptr()));
        if k != l {
            return false;
        }
        if k == Kind::String as u8 || k == Kind::Bytevector as u8 {
            return str_bytes(a.as_ptr()) == str_bytes(b.as_ptr());
        }
    }
    let mut todo = vec![(a, b)];
    let mut seen: rustc_hash::FxHashSet<(u64, u64)> = Default::default();
    let mut steps = 0;
    while let Some((a, b)) = todo.pop() {
        if eqv(a, b) {
            continue;
        }
        if !a.is_ptr() || !b.is_ptr() {
            return false;
        }
        let (p, q) = (a.as_ptr(), b.as_ptr());
        unsafe {
            let k = kind_of(p);
            if k != kind_of(q) {
                return false;
            }
            let compound = k == Kind::Pair as u8
                || k == Kind::Vector as u8
                || k == Kind::Box as u8
                || k == Kind::Dict as u8
                || k == Kind::Set as u8
                || k == Kind::Node as u8;
            if !compound {
                if (k == Kind::String as u8 || k == Kind::Bytevector as u8) && str_bytes(p) == str_bytes(q) {
                    continue;
                }
                return false;
            }
            // Of the same length, else not equal (or a corrupt heap's, of
            // kinds whose length does not vary): `q`'s fields are taken by
            // `p`'s indices.
            if k != Kind::Pair as u8 && len_of(p) != len_of(q) {
                return false;
            }
            // Equal tries have the same shape but for the order in
            // collision nodes.
            if k == Kind::Node as u8 && crate::dict::is_collision(p) {
                if !crate::dict::equal_collisions(p, q) {
                    return false;
                }
                continue;
            }
            steps += 1;
            if steps > BUDGET && !seen.insert((a.bits(), b.bits())) {
                continue;
            }
            let n = if k == Kind::Pair as u8 { 2 } else { len_of(p) };
            todo.extend((0..n).rev().map(|i| (field(p, i), field(q, i))));
        }
    }
    true
}

// ----- hash tables -----
//
// A table's fields: live count, slots, used slots (live and deleted), its
// mode, and its equivalence and hash procedures. The mode is how keys are
// compared, `eq?`, `eqv?` or `equal?` natively or else by calling the
// equivalence and hash procedures, and whether keys are weak. Slots are
// key/value pairs, open addressing with linear probing; `EMPTY` keys end a
// probe and `UNDEFINED` ones are deleted. Weak tables keep their slots in
// an ephemeron object, whose entries the collector clears when their key
// dies, so their live count is counted on demand.

#[derive(Clone, Copy, PartialEq)]
enum Equiv {
    Eq = 0,
    Eqv = 1,
    Equal = 2,
    /// The table's own procedures (fields 4 and 5), called from here.
    Custom = 3,
}

/// A table's fields: its count, its slots, the slots used (deleted ones
/// too), its mode, its equivalence and hash procedures, and its version,
/// which every insertion, deletion and rehash changes: a probe that called
/// Scheme, which may change the table, commits only if it did not.
const TABLE_FIELDS: usize = 7;

/// Count a change of table `t`'s keys (`TABLE_FIELDS`), where its fields
/// are being written already.
macro_rules! changed {
    ($t:expr) => {
        set_field($t, 6, Value::int_unchecked((field($t, 6).as_int() + 1) & ((1 << 40) - 1)))
    };
}

const WEAK: i64 = 4;

/// Hash of `v` consistent with `equiv`: identity for objects the
/// equivalence compares by identity, else their contents.
#[inline(always)]
fn mix64(mut h: u64) -> u64 {
    h ^= h >> 33;
    h = h.wrapping_mul(0xff51_afd7_ed55_8ccd);
    h ^ (h >> 33)
}

#[inline(always)]
fn hash_key(vm: &mut Vm, v: Value, equiv: Equiv) -> u64 {
    if !v.is_ptr() {
        return mix64(v.bits());
    }
    if equiv == Equiv::Equal && is_kind(v, Kind::String) {
        if let Some(short) = heap::fast_short_string_hash(v) {
            return mix64(short);
        }
        let mut h = FxHasher::default();
        heap::hash_string_into(v, &mut h);
        return mix64(h.finish());
    }
    let mut h = FxHasher::default();
    hash_into(vm, v, equiv, &mut h, &mut 32);
    mix64(h.finish())
}

/// `hash`: consistent with `equal?`.
pub(crate) fn equal_hash(vm: &mut Vm, v: Value) -> u64 {
    let mut h = FxHasher::default();
    if !v.is_ptr() {
        v.bits().hash(&mut h);
        return h.finish();
    }
    if is_kind(v, Kind::String) {
        heap::hash_string_into(v, &mut h);
        return h.finish();
    }
    hash_into(vm, v, Equiv::Equal, &mut h, &mut 32);
    h.finish()
}

/// Feeds `v` to `h`; `budget` bounds the nodes of a structure hashed, so
/// circular structure hashes too (equal structures share their start).
fn hash_into(vm: &mut Vm, v: Value, equiv: Equiv, h: &mut FxHasher, budget: &mut usize) {
    if !v.is_ptr() {
        v.bits().hash(h);
        return;
    }
    let Some(k) = obj_kind(v) else {
        return;
    };
    match equiv {
        Equiv::Eqv | Equiv::Equal if k == Kind::BigInt as u8 => unsafe { bignum_key(v) }.hash(h),
        Equiv::Eqv | Equiv::Equal if k == Kind::Ratio as u8 || k == Kind::Complex as u8 => {
            k.hash(h);
            // Counted as nodes are: a corrupt heap's number may hold itself.
            if *budget == 0 {
                return;
            }
            *budget -= 1;
            let kind = if k == Kind::Ratio as u8 { Kind::Ratio } else { Kind::Complex };
            if let (Some(a), Some(b)) = (obj_field(v, kind, 0), obj_field(v, kind, 1)) {
                hash_into(vm, a, equiv, h, budget);
                hash_into(vm, b, equiv, h, budget);
            }
        }
        Equiv::Equal if k == Kind::String as u8 || k == Kind::Bytevector as u8 => unsafe { obj_bytes(v) }.unwrap_or_default().hash(h),
        // The entries of a collision node have its hash, in any order.
        Equiv::Equal if k == Kind::Node as u8 && unsafe { crate::dict::is_collision(v.as_ptr()) } => {
            if let Some(hash) = obj_field(v, Kind::Node, 1) {
                (hash.as_int(), kind_len(v, Kind::Node).unwrap_or(0)).hash(h);
            }
        }
        Equiv::Equal
            if k == Kind::Pair as u8
                || k == Kind::Vector as u8
                || k == Kind::Box as u8
                || k == Kind::Dict as u8
                || k == Kind::Set as u8
                || k == Kind::Node as u8 =>
        {
            k.hash(h);
            let items = children(v);
            items.len().hash(h);
            for &item in items {
                if *budget == 0 {
                    return;
                }
                *budget -= 1;
                hash_into(vm, item, equiv, h, budget);
            }
        }
        _ => vm.heap.identity_hash(v.as_ptr()).hash(h),
    }
}

#[inline(always)]
fn same_key(a: Value, b: Value, equiv: Equiv) -> bool {
    // Immediates are the same exactly when their bits are.
    if a == b {
        return true;
    }
    if !a.is_ptr() || !b.is_ptr() {
        return false;
    }
    match equiv {
        Equiv::Eq | Equiv::Custom => false,
        Equiv::Eqv => eqv(a, b),
        Equiv::Equal => heap::fast_string_eq(a, b).unwrap_or_else(|| equal(a, b)),
    }
}

/// Slot index of `key`, or of the slot where it would be inserted (the first
/// deleted slot passed, else the empty slot that ends the probe).
#[inline(always)]
unsafe fn probe(slots: *mut u64, key: Value, hash: u64, equiv: Equiv) -> usize {
    unsafe {
        // Slot counts are powers of two; a stale value's "slots" may have
        // none, and the mask still keeps `i` below the count it read.
        let mask = (len_of(slots) / 2).saturating_sub(1);
        let mut i = (hash as usize) & mask;
        let mut tomb = None;
        // A table always has an empty slot; slots of none's would loop on.
        for _ in 0..=mask {
            let k = field(slots, 2 * i);
            if k == Value::EMPTY {
                return tomb.unwrap_or(i);
            }
            if k == Value::UNDEFINED {
                tomb.get_or_insert(i);
            } else if same_key(k, key, equiv) {
                return i;
            }
            i = (i + 1) & mask;
        }
        tomb.unwrap_or(i)
    }
}

fn is_free(k: Value) -> bool {
    k == Value::EMPTY || k == Value::UNDEFINED
}

#[inline(always)]
fn table_arg(v: Value, who: &str) -> Result<*mut u64, Error> {
    if is_kind(v, Kind::Table) { Ok(v.as_ptr()) } else { Err(type_error(who, "hash table", v)) }
}

#[inline(always)]
fn table_mode(t: *mut u64) -> (Equiv, bool) {
    let mode = unsafe { field(t, 3) }.as_int();
    let equiv = match mode & 3 {
        0 => Equiv::Eq,
        1 => Equiv::Eqv,
        2 => Equiv::Equal,
        _ => Equiv::Custom,
    };
    (equiv, mode & WEAK != 0)
}

/// The slot of the key argument (at 1) in the table argument (at 0), as
/// `probe` finds it, and the table's slots. Native equivalences hash
/// without allocating (at most setting an identity-hash flag); a table's
/// own procedures are called by the prelude, not here.
#[inline(always)]
fn find(vm: &mut Vm, args: usize, who: &str) -> Result<(*mut u64, usize), Error> {
    let t = table_arg(arg(vm, args, 0), who)?;
    let (equiv, _) = table_mode(t);
    if equiv == Equiv::Custom {
        let (operation, value) = match who {
            "hash-table-ref/default" => (0, arg(vm, args, 2)),
            "hash-table-contains?" => (1, Value::FALSE),
            "hash-table-delete!" => (2, Value::FALSE),
            _ => unreachable!(),
        };
        let operands = [arg(vm, args, 0), arg(vm, args, 1), Value::int_unchecked(operation), value];
        return Err(scheme_call(vm, "%custom-table-op", &operands));
    }
    let key = arg(vm, args, 1);
    let hash = hash_key(vm, key, equiv);
    let slots = unsafe { field(t, 1).as_ptr() };
    Ok((slots, unsafe { probe(slots, key, hash, equiv) }))
}

/// The first free slot from `hash` on, for a key not in the table, its
/// slots counted `mask + 1` (a power of two), as `probe` counts them.
unsafe fn free_slot(slots: *mut u64, mask: usize, hash: u64) -> usize {
    unsafe {
        let mut i = (hash as usize) & mask;
        // As `probe`: no further than once round.
        for _ in 0..=mask {
            if is_free(field(slots, 2 * i)) {
                break;
            }
            i = (i + 1) & mask;
        }
        i
    }
}

/// A slot vector of `cap` key/value pairs, all empty.
fn new_slots(b: &mut Bulk, vm: &mut Vm, cap: usize, weak: bool) -> *mut u64 {
    let slots = b.take(vm, 1 + 2 * cap);
    unsafe {
        *slots = header(if weak { Kind::Ephemerons } else { Kind::Vector }, 2 * cap, 0);
        for i in 0..2 * cap {
            set_field(slots, i, Value::EMPTY);
        }
    }
    slots
}

/// `(make-hash-table [equivalence] [hash])`, `(make-weak-hash-table
/// [equivalence])`. The builtin `eq?`, `eqv?`, `equal?`, `string=?` and
/// `char=?` compare natively, and a hash procedure given with them goes
/// unused; any other equivalence is called, with HASH (by default
/// `string-ci-hash` for `string-ci=?`, else `hash`). Strong tables compare
/// with `equal?` by default, weak ones with `eq?`.
fn make_table(vm: &mut Vm, args: usize, n: usize, weak: bool) -> R {
    let who = if weak { "make-weak-hash-table" } else { "make-hash-table" };
    let default_equiv = if weak { "eq?" } else { "equal?" };
    let f = if n > 0 { arg(vm, args, 0) } else { vm.get_global_raw(default_equiv).unwrap_or(Value::FALSE) };
    // The builtin procedures themselves, whatever they are bound to now.
    let name = if f.is_native() { vm.procedure_name_raw(f).unwrap_or_default() } else { "".into() };
    let equiv = match &*name {
        "eq?" => Equiv::Eq,
        "eqv?" | "char=?" => Equiv::Eqv,
        "equal?" | "string=?" => Equiv::Equal,
        _ if vm.is_procedure_raw(f) => Equiv::Custom,
        _ => return Err(type_error(who, "procedure", f)),
    };
    if n > 1 && !vm.is_procedure_raw(arg(vm, args, 1)) {
        return Err(type_error(who, "hash procedure", arg(vm, args, 1)));
    }
    if weak && equiv == Equiv::Custom {
        return Err(type_error(who, "the builtin eq?, eqv?, equal?, string=? or char=?", f));
    }
    let default_hash = match (equiv, &*name) {
        (Equiv::Eq, _) => "hash-by-identity",
        (_, "string-ci=?") => "string-ci-hash",
        _ => "hash",
    };
    let cap = 8;
    let mut b = Bulk::new(vm, 1 + TABLE_FIELDS + 1 + 2 * cap)?;
    let t = b.take(vm, 1 + TABLE_FIELDS);
    let slots = new_slots(&mut b, vm, cap, weak);
    // Read after allocating.
    let equiv_proc = if n > 0 { arg(vm, args, 0) } else { vm.get_global_raw(default_equiv).unwrap_or(Value::FALSE) };
    let hash_proc = if n > 1 { arg(vm, args, 1) } else { vm.get_global_raw(default_hash).unwrap_or(Value::FALSE) };
    unsafe {
        *t = header(Kind::Table, TABLE_FIELDS, 0);
        set_field(t, 0, Value::int_unchecked(0));
        set_field(t, 1, Value::ptr(slots));
        set_field(t, 2, Value::int_unchecked(0));
        set_field(t, 3, Value::int_unchecked(equiv as i64 | if weak { WEAK } else { 0 }));
        set_field(t, 4, equiv_proc);
        set_field(t, 5, hash_proc);
        set_field(t, 6, Value::int_unchecked(0));
    }
    Ok(Value::ptr(t))
}

/// `(hash-table-copy table [mutable?])`: a table with the same procedures
/// and entries; tables are always mutable.
fn hash_copy(vm: &mut Vm, args: usize, _: usize) -> R {
    let t = table_arg(arg(vm, args, 0), "hash-table-copy")?;
    let words = 1 + unsafe { len_of(field(t, 1).as_ptr()) };
    let mut b = Bulk::new(vm, 1 + TABLE_FIELDS + words)?;
    let (copy, slots) = (b.take(vm, 1 + TABLE_FIELDS), b.take(vm, words));
    unsafe {
        let t = arg(vm, args, 0).as_ptr();
        std::ptr::copy_nonoverlapping(t, copy, 1 + TABLE_FIELDS);
        std::ptr::copy_nonoverlapping(heap::bytes_at(field(t, 1).as_ptr(), 0, 8 * words).cast::<u64>(), slots, words);
        // A copied header would carry the original's identity-hash flags.
        *copy = header(Kind::Table, TABLE_FIELDS, 0);
        *slots = header(if table_mode(t).1 { Kind::Ephemerons } else { Kind::Vector }, words - 1, 0);
        set_field(copy, 1, Value::ptr(slots));
    }
    Ok(Value::ptr(copy))
}

/// `hash-table-equivalence-function` (field 4) or
/// `hash-table-hash-function` (field 5).
fn table_proc(vm: &mut Vm, args: usize, i: usize, who: &str) -> R {
    Ok(unsafe { field(table_arg(arg(vm, args, 0), who)?, i) })
}

fn hash_delete(vm: &mut Vm, args: usize, _: usize) -> R {
    let (slots, i) = find(vm, args, "hash-table-delete!")?;
    let t = arg(vm, args, 0).as_ptr();
    unsafe {
        if !is_free(field(slots, 2 * i)) {
            set_field(slots, 2 * i, Value::UNDEFINED);
            set_field(slots, 2 * i + 1, Value::VOID);
            set_field(t, 0, Value::int_unchecked(field(t, 0).as_int() - 1));
            changed!(t);
        }
    }
    Ok(Value::VOID)
}

/// Fast lookup-only probe for `hash-table-ref/default` and `hash-table-contains?`:
/// does not track tombstones and returns the matched value directly.
#[inline(always)]
unsafe fn probe_lookup(slots: *mut u64, key: Value, hash: u64, equiv: Equiv) -> Option<Value> {
    unsafe {
        let mask = (len_of(slots) / 2).saturating_sub(1);
        let mut i = (hash as usize) & mask;
        for _ in 0..=mask {
            let k = field(slots, 2 * i);
            if k == Value::EMPTY {
                return None;
            }
            if k != Value::UNDEFINED && same_key(k, key, equiv) {
                return Some(field(slots, 2 * i + 1));
            }
            i = (i + 1) & mask;
        }
        None
    }
}

fn hash_ref(vm: &mut Vm, args: usize, _: usize) -> R {
    let t = table_arg(arg(vm, args, 0), "hash-table-ref/default")?;
    let (equiv, _) = table_mode(t);
    if equiv == Equiv::Custom {
        let operands = [arg(vm, args, 0), arg(vm, args, 1), Value::int_unchecked(0), arg(vm, args, 2)];
        return Err(scheme_call(vm, "%custom-table-op", &operands));
    }
    let key = arg(vm, args, 1);
    let hash = hash_key(vm, key, equiv);
    Ok(unsafe { probe_lookup(field(t, 1).as_ptr(), key, hash, equiv) }.unwrap_or_else(|| arg(vm, args, 2)))
}

fn hash_contains(vm: &mut Vm, args: usize, _: usize) -> R {
    let t = table_arg(arg(vm, args, 0), "hash-table-contains?")?;
    let (equiv, _) = table_mode(t);
    if equiv == Equiv::Custom {
        let operands = [arg(vm, args, 0), arg(vm, args, 1), Value::int_unchecked(1), Value::FALSE];
        return Err(scheme_call(vm, "%custom-table-op", &operands));
    }
    let key = arg(vm, args, 1);
    let hash = hash_key(vm, key, equiv);
    Ok(Value::bool(unsafe { probe_lookup(field(t, 1).as_ptr(), key, hash, equiv) }.is_some()))
}

fn hash_set(vm: &mut Vm, args: usize, _: usize) -> R {
    let t = table_arg(arg(vm, args, 0), "hash-table-set!")?;
    let (equiv, weak) = table_mode(t);
    if equiv == Equiv::Custom {
        let operands = [arg(vm, args, 0), arg(vm, args, 1), Value::int_unchecked(3), arg(vm, args, 2)];
        return Err(scheme_call(vm, "%custom-table-op", &operands));
    }
    unsafe {
        let used = field(t, 2).as_int() as usize;
        let cap = len_of(field(t, 1).as_ptr()) / 2;
        if (used + 1) * 4 > cap * 3 {
            // Grow: allocate first, then re-read everything. Double the
            // number of key/value slot pairs (or rehash at the same size
            // when most used slots are deleted). The collector clears dead
            // entries of weak tables without counting, so count them here.
            let count = if weak { hash_count(vm, args, 1)?.as_int() as usize } else { field(t, 0).as_int() as usize };
            let new_cap = if count * 2 < cap { cap } else { 2 * cap };
            let mut b = Bulk::new(vm, 1 + 2 * new_cap)?;
            let new = new_slots(&mut b, vm, new_cap, weak);
            let t = arg(vm, args, 0).as_ptr();
            let old = field(t, 1).as_ptr();
            let mut live = 0;
            let mask = (len_of(new) / 2).saturating_sub(1);
            for i in 0..cap {
                let k = field(old, 2 * i);
                if !is_free(k) {
                    let hash = hash_key(vm, k, equiv);
                    let j = free_slot(new, mask, hash);
                    set_field(new, 2 * j, k);
                    set_field(new, 2 * j + 1, field(old, 2 * i + 1));
                    live += 1;
                }
            }
            set_field(t, 0, Value::int_unchecked(live));
            set_field(t, 1, Value::ptr(new));
            set_field(t, 2, Value::int_unchecked(live));
            changed!(t);
            vm.write_barrier(t, Value::ptr(new));
        }
        let t = arg(vm, args, 0).as_ptr();
        let (key, value) = (arg(vm, args, 1), arg(vm, args, 2));
        let hash = hash_key(vm, key, equiv);
        let slots = field(t, 1).as_ptr();
        let i = probe(slots, key, hash, equiv);
        let k = field(slots, 2 * i);
        if is_free(k) {
            set_field(t, 0, Value::int_unchecked(field(t, 0).as_int() + 1));
            changed!(t);
            if k == Value::EMPTY {
                set_field(t, 2, Value::int_unchecked(field(t, 2).as_int() + 1));
            }
            set_field(slots, 2 * i, key);
            if key.is_ptr() {
                vm.write_barrier_slot(slots, slots.add(1 + 2 * i), key);
            }
        }
        set_field(slots, 2 * i + 1, value);
        if value.is_ptr() {
            vm.write_barrier_slot(slots, slots.add(2 + 2 * i), value);
        }
    }
    Ok(Value::VOID)
}

/// Return from Rust before Scheme runs the callback path.
#[cold]
fn scheme_call(vm: &mut Vm, name: &str, operands: &[Value]) -> Error {
    match vm.get_global_raw(name) {
        Some(procedure) => vm.native_tail_call(procedure, operands),
        None => Error::new(format!("{name}: needs the prelude")),
    }
}

fn find_with(vm: &mut Vm, args: usize, assoc: bool) -> R {
    list_len(arg(vm, args, 1), if assoc { "assoc" } else { "member" })?;
    let operands = [arg(vm, args, 0), arg(vm, args, 1), arg(vm, args, 2), Value::bool(assoc)];
    Err(scheme_call(vm, "%find-with", &operands))
}

/// Commit a custom probe only while the table is as Scheme read it: no key
/// inserted, deleted or rehashed since (its version), the slot still the
/// one probed. A callback may change the table, or yield to a task that
/// does, also in a slot the probe already passed.
fn custom_finish(vm: &mut Vm, args: usize, _: usize) -> R {
    let who = "hash-table";
    let t = table_arg(arg(vm, args, 0), who)?;
    let slots = vector_arg(arg(vm, args, 4), who)?;
    let i = index_arg(arg(vm, args, 5), who)?;
    let expected = arg(vm, args, 6);
    let version = arg(vm, args, 7);
    unsafe {
        if field(t, 6) != version || field(t, 1) != Value::ptr(slots) || i >= len_of(slots) / 2 || field(slots, 2 * i) != expected {
            return Err(Error::new("hash-table: table changed during callback"));
        }
        let free = is_free(expected);
        match index_arg(arg(vm, args, 2), who)? {
            0 => Ok(if free { arg(vm, args, 3) } else { field(slots, 2 * i + 1) }),
            1 => Ok(Value::bool(!free)),
            2 => {
                if !free {
                    set_field(slots, 2 * i, Value::UNDEFINED);
                    set_field(slots, 2 * i + 1, Value::VOID);
                    set_field(t, 0, Value::int_unchecked(field(t, 0).as_int() - 1));
                    changed!(t);
                }
                Ok(Value::VOID)
            }
            3 => {
                let (key, value) = (arg(vm, args, 1), arg(vm, args, 3));
                if free {
                    set_field(t, 0, Value::int_unchecked(field(t, 0).as_int() + 1));
                    changed!(t);
                    if expected == Value::EMPTY {
                        set_field(t, 2, Value::int_unchecked(field(t, 2).as_int() + 1));
                    }
                    set_field(slots, 2 * i, key);
                    vm.write_barrier_slot(slots, slots.add(1 + 2 * i), key);
                }
                set_field(slots, 2 * i + 1, value);
                vm.write_barrier_slot(slots, slots.add(2 + 2 * i), value);
                Ok(Value::VOID)
            }
            _ => Err(Error::new("hash-table: unknown operation")),
        }
    }
}

/// Rehash a custom table from hashes Scheme computed over a snapshot.
/// Validate every key, not merely the count: a callback may replace one.
fn custom_grow(vm: &mut Vm, args: usize, _: usize) -> R {
    let who = "hash-table-set!";
    let t = table_arg(arg(vm, args, 0), who)?;
    let snapshot = vector_arg(arg(vm, args, 1), who)?;
    let hashes = vector_arg(arg(vm, args, 2), who)?;
    let cap = unsafe { len_of(snapshot) } / 2;
    unsafe {
        let old = field(t, 1).as_ptr();
        if len_of(old) != 2 * cap || len_of(hashes) != cap || (0..cap).any(|i| field(old, 2 * i) != field(snapshot, 2 * i)) {
            return Err(Error::new("hash-table-set!: the hash procedure changed the table"));
        }
        for i in 0..cap {
            index_arg(field(hashes, i), who)?;
        }
    }
    let count = unsafe { field(t, 0) }.as_int() as usize;
    let new_cap = if count * 2 < cap { cap } else { 2 * cap };
    let mut bulk = Bulk::new(vm, 1 + 2 * new_cap)?;
    let new = new_slots(&mut bulk, vm, new_cap, false);
    unsafe {
        let t = arg(vm, args, 0).as_ptr();
        let old = field(t, 1).as_ptr();
        let hashes = arg(vm, args, 2).as_ptr();
        let mut live = 0;
        for i in 0..cap {
            let key = field(old, 2 * i);
            if !is_free(key) {
                let j = free_slot(new, new_cap - 1, field(hashes, i).as_int() as u64);
                set_field(new, 2 * j, key);
                set_field(new, 2 * j + 1, field(old, 2 * i + 1));
                live += 1;
            }
        }
        set_field(t, 0, Value::int_unchecked(live));
        set_field(t, 1, Value::ptr(new));
        set_field(t, 2, Value::int_unchecked(live));
        changed!(t);
        vm.write_barrier(t, Value::ptr(new));
    }
    Ok(Value::VOID)
}

fn table_needs_growth(vm: &mut Vm, args: usize, _: usize) -> R {
    let t = table_arg(arg(vm, args, 0), "hash-table-set!")?;
    Ok(Value::bool(unsafe { (field(t, 2).as_int() as usize + 1) * 4 > len_of(field(t, 1).as_ptr()) / 2 * 3 }))
}

fn string_hash(s: &str) -> u64 {
    let mut h = FxHasher::default();
    s.as_bytes().hash(&mut h);
    h.finish()
}

/// A hash as a non-negative fixnum, below the optional bound at 1.
fn bounded_hash(vm: &mut Vm, args: usize, n: usize, h: u64, who: &str) -> R {
    let h = h >> 17;
    if n < 2 {
        return Ok(Value::int_unchecked(h as i64));
    }
    let bound = arg(vm, args, 1);
    match num::num(bound, who) {
        Ok(N::I(b)) if b > 0 && bound.is_int() => Ok(Value::int_unchecked((h % b as u64) as i64)),
        // A bignum bound is above every hash.
        Ok(N::B(b)) if b.sign() == num_bigint::Sign::Plus => Ok(Value::int_unchecked(h as i64)),
        _ => Err(type_error(who, "positive exact integer", bound)),
    }
}

fn hash_count(vm: &mut Vm, args: usize, _: usize) -> R {
    let t = table_arg(arg(vm, args, 0), "hash-table-count")?;
    if !table_mode(t).1 {
        return Ok(unsafe { field(t, 0) });
    }
    let slots = unsafe { field(t, 1).as_ptr() };
    let live = (0..unsafe { len_of(slots) } / 2).filter(|&i| !is_free(unsafe { field(slots, 2 * i) })).count();
    Ok(Value::int_unchecked(live as i64))
}

// ----- numbers -----

fn fold_num(vm: &mut Vm, args: usize, n: usize, init: Value, op: fn(&mut Vm, Value, Value) -> R) -> R {
    let mut acc = init;
    for i in 0..n {
        let x = arg(vm, args, i);
        acc = op(vm, acc, x)?;
    }
    Ok(acc)
}

/// `min` or `max` (`before` orders the one to keep first); inexact if any
/// argument is.
fn extremum(vm: &mut Vm, args: usize, n: usize, before: fn(Value, Value) -> Result<bool, Error>) -> R {
    let best = (1..n).try_fold(arg(vm, args, 0), |m, i| {
        let x = arg(vm, args, i);
        Ok::<_, Error>(if before(x, m)? { x } else { m })
    })?;
    let inexact = (0..n).any(|i| arg(vm, args, i).is_float());
    Ok(if inexact { Value::float(num::num(best, "min")?.f()) } else { best })
}

fn chain(vm: &mut Vm, args: usize, n: usize, cmp: fn(Value, Value) -> Result<bool, Error>) -> R {
    for i in 1..n {
        if !cmp(arg(vm, args, i - 1), arg(vm, args, i))? {
            return Ok(Value::FALSE);
        }
    }
    Ok(Value::TRUE)
}

/// `floor`, `ceiling`, `truncate` or `round`: of a float a float, of a
/// ratio an exact integer.
fn rounding(vm: &mut Vm, args: usize, who: &str, how: num::Rounding, f: fn(f64) -> f64) -> R {
    let v = arg(vm, args, 0);
    match num::real(v, who)? {
        N::F(x) => Ok(Value::float(f(x))),
        N::R(r) => Ok(num::make_integer(vm, &num::round_ratio(&r, how))),
        _ => Ok(v),
    }
}

/// The length of `i` written in `radix` (2 to 36), sign included.
fn int_len(i: i64, radix: u64) -> usize {
    let n = i.unsigned_abs();
    let digits = if radix == 10 { decimal_digits(n) } else { n.checked_ilog(radix).map_or(1, |l| l as usize + 1) };
    digits + usize::from(i < 0)
}

/// The number of decimal digits of `n`: from its bit length, which gives
/// the number of digits of the smallest power of two above it (times
/// log10(2) ~ 1233/4096), less one if it is below the power of ten there.
/// Six instructions; `checked_ilog10` takes about 27.
fn decimal_digits(n: u64) -> usize {
    const POWERS: [u64; 20] = {
        let mut t = [1; 20];
        let mut k = 1;
        while k < 20 {
            t[k] = t[k - 1] * 10;
            k += 1;
        }
        t
    };
    // Zero has a digit; an odd number has as many as its even neighbour
    // below it (powers of ten are even).
    let n = n | 1;
    let guess = ((64 - n.leading_zeros()) * 1233) >> 12;
    guess as usize + usize::from(n >= POWERS[guess as usize])
}

/// The decimal digits of the numbers 0 to 99, in pairs.
const DIGIT_PAIRS: [u8; 200] = {
    let mut t = [0; 200];
    let mut k = 0;
    while k < 100 {
        (t[2 * k], t[2 * k + 1]) = (b'0' + (k / 10) as u8, b'0' + (k % 10) as u8);
        k += 1;
    }
    t
};

/// Writes `i` in `radix` to `out`, which must be of its length
/// (`int_len`); in radix 10 four digits a division.
///
/// # Safety
///
/// `out.len() == int_len(i, radix)`.
unsafe fn write_int(i: i64, radix: u64, out: &mut [u8]) {
    let n = i.unsigned_abs();
    let sign = usize::from(i < 0);
    if radix == 10 {
        debug_assert_eq!(out.len(), decimal_digits(n) + sign);
        // SAFETY: the digits, written from the end, are as many as `out`
        // has room for after the sign (the caller's promise).
        unsafe {
            let pair = |k: u64| DIGIT_PAIRS.as_ptr().add(2 * k as usize);
            let (mut n, mut p) = (n, out.as_mut_ptr().add(out.len()));
            while n >= 10_000 {
                let r = n % 10_000;
                n /= 10_000;
                p = p.sub(4);
                std::ptr::copy_nonoverlapping(pair(r / 100), p, 2);
                std::ptr::copy_nonoverlapping(pair(r % 100), p.add(2), 2);
            }
            if n >= 100 {
                p = p.sub(2);
                std::ptr::copy_nonoverlapping(pair(n % 100), p, 2);
                n /= 100;
            }
            if n >= 10 {
                p = p.sub(2);
                std::ptr::copy_nonoverlapping(pair(n), p, 2);
            } else {
                p = p.sub(1);
                *p = b'0' + n as u8;
            }
            debug_assert_eq!(p, out.as_mut_ptr().add(sign));
        }
    } else {
        out[sign..].iter_mut().rev().fold(n, |n, d| {
            *d = b"0123456789abcdefghijklmnopqrstuvwxyz"[(n % radix) as usize];
            n / radix
        });
    }
    if i < 0 {
        out[0] = b'-';
    }
}

/// A fixnum `i` in `radix` (2 to 36), as a new string written in place.
#[inline(always)]
fn fixnum_string(vm: &mut Vm, i: i64, radix: u64) -> Value {
    let len = int_len(i, radix);
    let p = vm.alloc_fast(heap::string_words(len, true));
    // SAFETY: `len` is `int_len(i, radix)`.
    unsafe { init_ascii_with(p, len, |out| write_int(i, radix, out)) };
    Value::ptr(p)
}

fn number_to_string(vm: &mut Vm, args: usize, n: usize) -> R {
    let v = arg(vm, args, 0);
    // The common case, kept apart from the rest (which needs a larger
    // frame).
    if n == 1 && v.is_int() {
        return Ok(fixnum_string(vm, v.as_int(), 10));
    }
    number_to_string_slow(vm, args, n)
}

#[inline(never)]
fn number_to_string_slow(vm: &mut Vm, args: usize, n: usize) -> R {
    let v = arg(vm, args, 0);
    let radix = if n > 1 { int_arg(arg(vm, args, 1), "number->string")? } else { 10 };
    if v.is_int() && (2..=36).contains(&radix) {
        return Ok(fixnum_string(vm, v.as_int(), radix as u64));
    }
    let n = num::num(v, "number->string")?;
    // A digit takes at least a bit; then the string made of them.
    vm.admit_items(usize::try_from(n.bits()).unwrap_or(usize::MAX), 2, 64)?;
    let v = arg(vm, args, 0);
    let s = match radix {
        _ if !n.is_exact() => repr(v),
        2..=36 => num::to_string_radix(&n, radix as u32),
        r => return Err(Error::new(format!("number->string: unsupported radix {r}"))),
    };
    Ok(vm.make_string_raw(&s))
}

fn exact(vm: &mut Vm, v: Value, who: &str) -> R {
    let n = num::exact(&num::num(v, who)?, who)?;
    Ok(num::from_n(vm, n))
}

/// Whether the integer argument is even.
fn parity(vm: &Vm, args: usize, who: &str) -> Result<bool, Error> {
    let v = arg(vm, args, 0);
    if !num::is_integer(v) {
        return Err(type_error(who, "integer", v));
    }
    Ok(num::big_parity_even(&num::num(v, who)?))
}

fn string_to_number(vm: &mut Vm, args: usize, n: usize) -> R {
    let s = str_arg(vm, arg(vm, args, 0), "string->number")?;
    let radix = if n > 1 { int_arg(arg(vm, args, 1), "string->number")? } else { 10 };
    if !matches!(radix, 2 | 8 | 10 | 16) {
        return Err(Error::new(format!("string->number: unsupported radix {radix}")));
    }
    // A digit takes at most four bits: the number, its temporaries. A ratio
    // is reduced, quadratic in its parts.
    if s.contains('/') && 4 * s.len() as u64 > num::RATIO_BITS {
        return Err(Error::new(format!("string->number: exact ratios are limited to parts of {} bits", num::RATIO_BITS)));
    }
    num::admit_result(vm, 4 * s.len() as u64, "string->number")?;
    let s = str_arg(vm, arg(vm, args, 0), "string->number")?;
    Ok(match num::parse(s, radix as u32) {
        num::Parsed::Number(n) => num::from_n(vm, n),
        _ => Value::FALSE,
    })
}

// ----- lists -----

fn car(vm: &mut Vm, args: usize, _: usize) -> R {
    let p = arg(vm, args, 0);
    if !is_kind(p, Kind::Pair) {
        return Err(type_error("car", "pair", p));
    }
    Ok(unsafe { field(p.as_ptr(), 0) })
}

fn cdr(vm: &mut Vm, args: usize, _: usize) -> R {
    let p = arg(vm, args, 0);
    if !is_kind(p, Kind::Pair) {
        return Err(type_error("cdr", "pair", p));
    }
    Ok(unsafe { field(p.as_ptr(), 1) })
}

/// `v` as a pair or vector to change: of `kind`, and not a literal.
fn changeable(v: Value, kind: Kind, who: &str) -> Result<*mut u64, Error> {
    if heap::is_changeable(v, kind) {
        return Ok(v.as_ptr());
    }
    let what = if kind == Kind::Pair { "pair" } else { "vector" };
    if is_kind(v, kind) {
        return Err(Error::new(format!("{who}: {what} literals cannot be changed")));
    }
    Err(type_error(who, what, v))
}

/// Why `vector-set!` of `v` at `k` failed.
pub fn vector_set_error(v: Value, k: Value) -> Error {
    match changeable(v, Kind::Vector, "vector-set!") {
        Err(e) => e,
        Ok(_) => index_error("vector-set!", v, k),
    }
}

fn set_pair(vm: &mut Vm, args: usize, i: usize, who: &str) -> R {
    let (p, v) = (arg(vm, args, 0), arg(vm, args, 1));
    changeable(p, Kind::Pair, who)?;
    unsafe { set_field(p.as_ptr(), i, v) };
    vm.write_barrier(p.as_ptr(), v);
    Ok(Value::VOID)
}

fn list(vm: &mut Vm, args: usize, n: usize) -> R {
    let mut b = Bulk::list(vm, n)?;
    let mut acc = Value::NIL;
    for i in (0..n).rev() {
        let car = arg(vm, args, i);
        acc = b.pair(vm, car, acc);
    }
    Ok(acc)
}

fn length(vm: &mut Vm, args: usize, _: usize) -> R {
    Ok(Value::int_unchecked(list_len(arg(vm, args, 0), "length")? as i64))
}

/// Copy a validated proper list into fresh pairs, without mutating its input.
/// Admit and reserve the output before construction, then reread the rooted
/// argument after any collection. Census checkpoints cover preparation only.
fn reverse(vm: &mut Vm, args: usize, _: usize) -> R {
    let len = list_len(arg(vm, args, 0), "reverse")?;
    #[cfg(feature = "allocation-census")]
    let before = vm.heap.reverse_checkpoint();
    let mut b = Bulk::list(vm, len)?;
    #[cfg(feature = "allocation-census")]
    vm.heap.count_reverse(before);
    let mut acc = Value::NIL;
    let mut l = arg(vm, args, 0);
    while is_kind(l, Kind::Pair) {
        let (car, next) = unsafe { (field(l.as_ptr(), 0), field(l.as_ptr(), 1)) };
        acc = b.pair(vm, car, acc);
        l = next;
    }
    Ok(acc)
}

fn append(vm: &mut Vm, args: usize, n: usize) -> R {
    if n == 0 {
        return Ok(Value::NIL);
    }
    if n == 2
        && let Some(res) = vm.append2_fast(arg(vm, args, 0), arg(vm, args, 1))
    {
        return Ok(res);
    }
    let total = (0..n - 1).map(|i| list_len(arg(vm, args, i), "append")).sum::<Result<usize, _>>()?;
    // Pairs, and the items gathered first.
    vm.admit_items(total, 32, 0)?;
    let mut b = Bulk::list(vm, total)?;
    let mut result = arg(vm, args, n - 1);
    let items = (0..n - 1).flat_map(|i| list_items(arg(vm, args, i)));
    // The lists were validated above and the bulk allocator cannot collect
    // after reservation. Take the values after reservation, not across it.
    const INLINE_ITEMS: usize = 16;
    if total <= INLINE_ITEMS {
        let mut buf = [Value::NIL; INLINE_ITEMS];
        for (slot, car) in buf[..total].iter_mut().zip(items) {
            *slot = car;
        }
        for &car in buf[..total].iter().rev() {
            result = b.pair(vm, car, result);
        }
    } else {
        let buf: Vec<Value> = items.collect();
        for car in buf.into_iter().rev() {
            result = b.pair(vm, car, result);
        }
    }
    Ok(result)
}

fn list_tail(vm: &mut Vm, args: usize, _: usize) -> R {
    let mut l = arg(vm, args, 0);
    for _ in 0..index_arg(arg(vm, args, 1), "list-tail")? {
        if !is_kind(l, Kind::Pair) {
            return Err(Error::violation("list-tail: list too short"));
        }
        l = unsafe { field(l.as_ptr(), 1) };
    }
    Ok(l)
}

fn list_ref(vm: &mut Vm, args: usize, n: usize) -> R {
    let tail = list_tail(vm, args, n)?;
    if !is_kind(tail, Kind::Pair) {
        return Err(Error::violation("list-ref: index out of range"));
    }
    Ok(unsafe { field(tail.as_ptr(), 0) })
}

/// The first pair of list `l` whose car satisfies `hit`, or #f; an error
/// for an improper or circular list without one.
fn find_pair(l: Value, who: &str, hit: impl Fn(Value) -> bool) -> R {
    let next = |v: Value| unsafe { field(v.as_ptr(), 1) };
    let (mut fast, mut slow, mut n) = (l, l, 0usize);
    while is_kind(fast, Kind::Pair) {
        if hit(unsafe { field(fast.as_ptr(), 0) }) {
            return Ok(fast);
        }
        fast = next(fast);
        n += 1;
        if n % 2 == 0 {
            slow = next(slow);
            if fast == slow {
                return Err(type_error(who, "proper list", l));
            }
        }
    }
    if fast == Value::NIL { Ok(Value::FALSE) } else { Err(type_error(who, "proper list", l)) }
}

fn mem_generic(vm: &mut Vm, args: usize, who: &str, eq: fn(Value, Value) -> bool) -> R {
    let x = arg(vm, args, 0);
    find_pair(arg(vm, args, 1), who, |item| eq(x, item))
}

fn ass_generic(vm: &mut Vm, args: usize, who: &str, eq: fn(Value, Value) -> bool) -> R {
    let x = arg(vm, args, 0);
    let pair = find_pair(arg(vm, args, 1), who, |e| is_kind(e, Kind::Pair) && eq(x, unsafe { field(e.as_ptr(), 0) }))?;
    Ok(if pair.is_truthy() { unsafe { field(pair.as_ptr(), 0) } } else { pair })
}

// ----- vectors -----

fn make_vector(vm: &mut Vm, args: usize, n: usize) -> R {
    let len = index_arg(arg(vm, args, 0), "make-vector")?;
    vm.admit_items(len, 8, 8)?;
    let p = Bulk::new(vm, 1 + len)?.take(vm, 1 + len);
    let fill = if n > 1 { arg(vm, args, 1) } else { Value::int_unchecked(0) };
    let flags = if fill.is_int() { crate::heap::VECTOR_FIXNUM } else { 0 };
    unsafe {
        *p = header(Kind::Vector, len, flags);
        for i in 0..len {
            set_field(p, i, fill);
        }
    }
    Ok(Value::ptr(p))
}

fn vector(vm: &mut Vm, args: usize, n: usize) -> R {
    let p = Bulk::new(vm, 1 + n)?.take(vm, 1 + n);
    let mut all_int = true;
    unsafe {
        for i in 0..n {
            let v = arg(vm, args, i);
            all_int &= v.is_int();
            set_field(p, i, v);
        }
        *p = header(Kind::Vector, n, if all_int { crate::heap::VECTOR_FIXNUM } else { 0 });
    }
    Ok(Value::ptr(p))
}

fn vector_arg(v: Value, who: &str) -> Result<*mut u64, Error> {
    if is_kind(v, Kind::Vector) { Ok(v.as_ptr()) } else { Err(type_error(who, "vector", v)) }
}

fn vector_length(vm: &mut Vm, args: usize, _: usize) -> R {
    Ok(Value::int_unchecked(unsafe { len_of(vector_arg(arg(vm, args, 0), "vector-length")?) } as i64))
}

fn vector_ref(vm: &mut Vm, args: usize, _: usize) -> R {
    let (v, k) = (arg(vm, args, 0), arg(vm, args, 1));
    let p = vector_arg(v, "vector-ref")?;
    let i = index_arg(k, "vector-ref")?;
    if i >= unsafe { len_of(p) } {
        return Err(index_error("vector-ref", v, k));
    }
    Ok(unsafe { field(p, i) })
}

fn vector_set(vm: &mut Vm, args: usize, _: usize) -> R {
    let (v, k, x) = (arg(vm, args, 0), arg(vm, args, 1), arg(vm, args, 2));
    let p = changeable(v, Kind::Vector, "vector-set!")?;
    let i = index_arg(k, "vector-set!")?;
    if i >= unsafe { len_of(p) } {
        return Err(index_error("vector-set!", v, k));
    }
    unsafe {
        if !x.is_int() {
            *p &= !crate::heap::VECTOR_FIXNUM;
        }
        set_field(p, i, x);
        vm.write_barrier_slot(p, p.add(1 + i), x);
    }
    Ok(Value::VOID)
}

fn list_to_vector(vm: &mut Vm, args: usize, _: usize) -> R {
    let len = list_len(arg(vm, args, 0), "list->vector")?;
    let p = Bulk::new(vm, 1 + len)?.take(vm, 1 + len);
    let mut all_int = true;
    unsafe {
        for (i, x) in list_items(arg(vm, args, 0)).enumerate() {
            all_int &= x.is_int();
            set_field(p, i, x);
        }
        *p = header(Kind::Vector, len, if all_int { crate::heap::VECTOR_FIXNUM } else { 0 });
    }
    Ok(Value::ptr(p))
}

// ----- strings and characters -----

fn char_arg(v: Value, who: &str) -> Result<char, Error> {
    if v.is_char() { Ok(v.as_char()) } else { Err(type_error(who, "char", v)) }
}

fn string_length(vm: &mut Vm, args: usize, _: usize) -> R {
    let len = vm.heap_access(|heap| heap.string_length(heap.register(args)));
    let len = len.ok_or_else(|| type_error("string-length", "string", arg(vm, args, 0)))?;
    Ok(Value::int_unchecked(len as i64))
}

fn string_ref(vm: &mut Vm, args: usize, _: usize) -> R {
    let (v, k) = (arg(vm, args, 0), arg(vm, args, 1));
    if !is_kind(v, Kind::String) {
        return Err(type_error("string-ref", "string", v));
    }
    let i = index_arg(k, "string-ref")?;
    let c = vm.heap_access(|heap| heap.string_character(heap.register(args), i));
    c.map(Value::char).ok_or_else(|| index_error("string-ref", v, k))
}

/// Replaces characters `start..start + text's length` of the string at
/// argument 0 by `text`, in place; literals are refused. When the new
/// characters take as many UTF-8 bytes as the old (always for ASCII) the
/// bytes change where they are; otherwise the string gets new bytes, as
/// another string it points to, and keeps its identity.
fn string_mutate(vm: &mut Vm, args: usize, start: usize, text: &str, who: &str) -> R {
    let s = arg(vm, args, 0);
    let bytes = string_arg(vm, s, who)?;
    if unsafe { *s.as_ptr() } & heap::IMMUTABLE != 0 {
        return Err(Error::new(format!("{who}: string literals cannot be changed")));
    }
    let (a, b) = char_range(vm, s, start, start + text.chars().count(), who)?;
    if b - a == text.len() {
        unsafe { heap::str_replace(s.as_ptr(), a, text.as_bytes()) };
        return Ok(Value::VOID);
    }
    let new = [&bytes[..a], text.as_bytes(), &bytes[b..]].concat();
    let replacement = vm.make_string_raw(std::str::from_utf8(&new).expect("character-aligned string replacement"));
    // Allocating may have moved the string.
    let s = arg(vm, args, 0);
    unsafe { heap::str_redirect(s.as_ptr(), replacement) };
    vm.write_barrier(s.as_ptr(), replacement);
    Ok(Value::VOID)
}

fn string_set(vm: &mut Vm, args: usize, _: usize) -> R {
    let k = index_arg(arg(vm, args, 1), "string-set!")?;
    let c = char_arg(arg(vm, args, 2), "string-set!")?;
    string_mutate(vm, args, k, c.encode_utf8(&mut [0; 4]), "string-set!")
}

fn string_fill(vm: &mut Vm, args: usize, n: usize) -> R {
    let c = char_arg(arg(vm, args, 1), "string-fill!")?;
    let len = str_arg(vm, arg(vm, args, 0), "string-fill!")?.chars().count();
    let (a, b) = range_args(vm, args, n, 2, len, "string-fill!")?;
    vm.admit_items(b - a, 2 * c.len_utf8(), 0)?;
    string_mutate(vm, args, a, &c.to_string().repeat(b - a), "string-fill!")
}

/// `(string-copy! to at from [start end])`.
fn string_copy_into(vm: &mut Vm, args: usize, n: usize) -> R {
    let at = index_arg(arg(vm, args, 1), "string-copy!")?;
    // The characters, the text, and the string's new bytes.
    vm.admit_items(string_arg(vm, arg(vm, args, 2), "string-copy!")?.len(), 12, 0)?;
    let from: Vec<char> = str_arg(vm, arg(vm, args, 2), "string-copy!")?.chars().collect();
    let (a, b) = range_args(vm, args, n, 3, from.len(), "string-copy!")?;
    let text: String = from[a..b].iter().collect();
    string_mutate(vm, args, at, &text, "string-copy!")
}

/// Byte range of characters `start..end` of a string value.
fn char_range(vm: &Vm, v: Value, start: usize, end: usize, who: &str) -> Result<(usize, usize), Error> {
    let bytes = string_arg(vm, v, who)?;
    if unsafe { heap::str_is_ascii(v.as_ptr()) } {
        if start > end || end > bytes.len() {
            return Err(Error::new(format!("{who}: range {start}..{end} out of bounds")));
        }
        return Ok((start, end));
    }
    let heap = vm.read_heap();
    let s = heap.value(v);
    let a = heap.string_offset(s, start);
    let b = heap.string_offset(s, end);
    match (a, b) {
        (Some(a), Some(b)) if start <= end => Ok((a, b)),
        _ => Err(Error::new(format!("{who}: range {start}..{end} out of bounds"))),
    }
}

fn substring(vm: &mut Vm, args: usize, n: usize) -> R {
    let start = index_arg(arg(vm, args, 1), "substring")?;
    let end = if n > 2 { index_arg(arg(vm, args, 2), "substring")? } else { string_length(vm, args, 1)?.as_int() as usize };
    copy_chars(vm, args, start, end, "substring")
}

fn string_copy(vm: &mut Vm, args: usize, n: usize) -> R {
    string_arg(vm, arg(vm, args, 0), "string-copy")?;
    let len = string_length(vm, args, 1)?.as_int() as usize;
    let (start, end) = range_args(vm, args, n, 1, len, "string-copy")?;
    copy_chars(vm, args, start, end, "string-copy")
}

/// A new string of characters `start..end` of string argument 0.
#[inline]
fn copy_chars(vm: &mut Vm, args: usize, start: usize, end: usize, who: &str) -> R {
    let (a, b) = char_range(vm, arg(vm, args, 0), start, end, who)?;
    vm.admit_string(b - a)?;
    let ascii = heap::is_ascii_string(arg(vm, args, 0)) || string_arg(vm, arg(vm, args, 0), who)?[a..b].is_ascii();
    let p = vm.alloc(heap::string_words(b - a, ascii));
    unsafe { init_string(p, &str_bytes(arg(vm, args, 0).as_ptr())[a..b], ascii) };
    Ok(Value::ptr(p))
}

fn string_append(vm: &mut Vm, args: usize, n: usize) -> R {
    let total = (0..n).map(|i| string_arg(vm, arg(vm, args, i), "string-append").map(|s| s.len())).sum::<Result<usize, _>>()?;
    vm.admit_string(total)?;
    let ascii = (0..n).all(|i| heap::is_ascii_string(arg(vm, args, i)));
    let words = heap::string_words(total, ascii);
    let p = Bulk::new(vm, words)?.take(vm, words);
    unsafe {
        init_string_with(p, total, ascii, |out| {
            (0..n).map(|i| str_bytes(arg(vm, args, i).as_ptr())).fold(0, |at, s| {
                out[at..at + s.len()].copy_from_slice(s);
                at + s.len()
            });
        })
    };
    Ok(Value::ptr(p))
}

fn string_cmp(vm: &mut Vm, args: usize, n: usize, ok: fn(std::cmp::Ordering) -> bool, who: &str) -> R {
    for i in 1..n {
        let (a, b) = (string_arg(vm, arg(vm, args, i - 1), who)?, string_arg(vm, arg(vm, args, i), who)?);
        if !ok(a.cmp(b)) {
            return Ok(Value::FALSE);
        }
    }
    Ok(Value::TRUE)
}

/// Admit what changing the case of string argument 0 takes: up to three
/// times its bytes (`ß` to `SS`, ligatures), and the string made of them.
pub(crate) fn admit_changed(vm: &mut Vm, args: usize, who: &str) -> Result<(), Error> {
    let len = string_arg(vm, arg(vm, args, 0), who)?.len();
    vm.admit_string(len.saturating_mul(6))
}

fn list_to_string(vm: &mut Vm, args: usize, _: usize) -> R {
    // A string of at most four bytes a character.
    let len = list_len(arg(vm, args, 0), "list->string")?;
    vm.admit_string(len.saturating_mul(4))?;
    let (bytes, ascii) = list_items(arg(vm, args, 0)).try_fold((0, true), |(bytes, ascii), v| {
        let c = char_arg(v, "list->string")?;
        Ok::<_, Error>((bytes + c.len_utf8(), ascii && c.is_ascii()))
    })?;
    let p = vm.alloc(heap::string_words(bytes, ascii));
    let chars = list_items(arg(vm, args, 0)).map(Value::as_char);
    unsafe { init_string_with(p, bytes, ascii, |out| _ = chars.fold(0, |at, c| at + c.encode_utf8(&mut out[at..]).len())) };
    Ok(Value::ptr(p))
}

fn make_string(vm: &mut Vm, args: usize, n: usize) -> R {
    let len = index_arg(arg(vm, args, 0), "make-string")?;
    let c = if n > 1 { char_arg(arg(vm, args, 1), "make-string")? } else { ' ' };
    vm.admit_string(len.saturating_mul(c.len_utf8()))?;
    let ascii = len == 0 || c.is_ascii();
    let p = vm.alloc(heap::string_words(len * c.len_utf8(), ascii));
    unsafe { init_string_with(p, len * c.len_utf8(), ascii, |out| out.chunks_exact_mut(c.len_utf8()).for_each(|b| _ = c.encode_utf8(b))) };
    Ok(Value::ptr(p))
}

fn string_to_symbol(vm: &mut Vm, args: usize, _: usize) -> R {
    let name = str_arg(vm, arg(vm, args, 0), "string->symbol")?;
    if let Some(id) = crate::reader::lookup(name) {
        return Ok(Value::symbol(id));
    }
    vm.admit(name.len() + crate::reader::SYMBOL_BYTES + crate::reader::intern_growth())?;
    // The collection `admit` may run moves the string.
    Ok(Value::symbol(intern(str_arg(vm, arg(vm, args, 0), "string->symbol")?)))
}

fn symbol_to_string(vm: &mut Vm, args: usize, _: usize) -> R {
    let v = arg(vm, args, 0);
    if !v.is_symbol() {
        return Err(type_error("symbol->string", "symbol", v));
    }
    let name = symbol_name(v.as_symbol());
    Ok(vm.make_string_raw(&name))
}

fn string_prefix(vm: &mut Vm, args: usize, _: usize) -> R {
    let (p, s) = (string_arg(vm, arg(vm, args, 0), "string-prefix?")?, string_arg(vm, arg(vm, args, 1), "string-prefix?")?);
    Ok(Value::bool(s.starts_with(p)))
}

fn string_suffix(vm: &mut Vm, args: usize, _: usize) -> R {
    let (suf, s) = (string_arg(vm, arg(vm, args, 0), "string-suffix?")?, string_arg(vm, arg(vm, args, 1), "string-suffix?")?);
    Ok(Value::bool(s.ends_with(suf)))
}

fn char_pred(vm: &mut Vm, args: usize, who: &str, f: fn(char) -> bool) -> R {
    Ok(Value::bool(f(char_arg(arg(vm, args, 0), who)?)))
}

// ----- boxes, I/O, misc -----

fn make_box(vm: &mut Vm, args: usize, _: usize) -> R {
    let p = vm.alloc(2);
    unsafe {
        *p = header(Kind::Box, 1, 0);
        set_field(p, 0, arg(vm, args, 0));
    }
    Ok(Value::ptr(p))
}

fn box_arg(v: Value, who: &str) -> Result<*mut u64, Error> {
    if is_kind(v, Kind::Box) { Ok(v.as_ptr()) } else { Err(type_error(who, "box", v)) }
}

fn box_value(v: Value, who: &str) -> R {
    Ok(unsafe { field(box_arg(v, who)?, 0) })
}

fn update_box(vm: &mut Vm, args: usize, n: usize) -> R {
    let cas = n == 3;
    let who = if cas { "box-cas!" } else { "set-box!" };
    let b = box_arg(arg(vm, args, 0), who)?;
    if cas && box_value(Value::ptr(b), who)? != arg(vm, args, 1) {
        return Ok(Value::FALSE);
    }
    let v = arg(vm, args, n - 1);
    unsafe { set_field(b, 0, v) };
    vm.write_barrier(b, v);
    Ok(if cas { Value::TRUE } else { Value::VOID })
}

fn read_lines(vm: &mut Vm, args: usize, _: usize) -> R {
    let path = str_arg(vm, arg(vm, args, 0), "read-lines")?.to_owned();
    vm.check_os_files("read-lines")?;
    // The text, the strings of its lines and the pairs (for lines of at
    // least eight bytes; shorter ones are admitted with the list).
    let text = vm.read_file_admitted(&path, 6)?;
    // For each line, short ones too: its slice, a string's header, a pair.
    vm.admit_items(text.lines().count(), 64, 0)?;
    let lines: Vec<_> = text.lines().map(|line| (line, line.is_ascii())).collect();
    let words: usize = lines.iter().map(|(line, ascii)| 3 + heap::string_words(line.len(), *ascii)).sum();
    let mut b = Bulk::new(vm, words)?;
    let mut acc = Value::NIL;
    for (line, ascii) in lines.iter().rev() {
        let s = b.take(vm, heap::string_words(line.len(), *ascii));
        unsafe { init_string(s, line.as_bytes(), *ascii) };
        acc = b.pair(vm, Value::ptr(s), acc);
    }
    Ok(acc)
}

fn error(vm: &mut Vm, args: usize, n: usize) -> R {
    let mut msg = String::new();
    if !print_within(&mut msg, arg(vm, args, 0), false, Sharing::None, BRIEF) {
        msg.push_str("...");
    }
    let irritants = vm.regs[args + 1..args + n].to_vec();
    let obj = vm.make_error_object_raw(&msg, &irritants);
    Err(vm.raise_error_raw(obj))
}

fn gc_stats(vm: &mut Vm, _: usize, _: usize) -> R {
    // The statistics hold how long collections took.
    vm.need(crate::vm::Capability::Clock, "gc-stats")?;
    let s = format!("{:?}\n", vm.heap.stats);
    #[cfg(feature = "allocation-census")]
    let s = {
        use std::fmt::Write as _;
        let mut s = s;
        if let Some(census) = vm.heap.allocation_census() {
            writeln!(&mut s, "allocation-census: {census:?}").expect("writing a string");
        }
        s
    };
    crate::ports::admit_standard(vm, &s)?;
    vm.out.write_error(&s);
    Ok(Value::VOID)
}

/// `(collect-garbage)`: a minor collection and a slice of old-generation
/// work; `(collect-garbage 'full)` completes a whole cycle.
fn collect_garbage(vm: &mut Vm, args: usize, n: usize) -> R {
    if n > 0 && arg(vm, args, 0) == Value::symbol(intern("full")) {
        vm.full_collect_raw();
    } else {
        vm.collect_raw();
    }
    Ok(Value::VOID)
}

fn type_pred(vm: &mut Vm, args: usize, k: Kind) -> R {
    Ok(Value::bool(is_kind(arg(vm, args, 0), k)))
}

// ----- R7RS procedures beyond the core -----

/// Optional `start`/`end` arguments at `i` and `i + 1`, within `0..=len`.
pub(crate) fn range_args(vm: &Vm, args: usize, n: usize, i: usize, len: usize, who: &str) -> Result<(usize, usize), Error> {
    let start = if n > i { index_arg(arg(vm, args, i), who)? } else { 0 };
    let end = if n > i + 1 { index_arg(arg(vm, args, i + 1), who)? } else { len };
    if start > end || end > len {
        return Err(Error::new(format!("{who}: range {start}..{end} out of bounds 0..{len}")));
    }
    Ok((start, end))
}

/// The characters of string argument 0 in the optional range at 1, once
/// admitted with `per` more bytes for each (what the caller makes of them).
fn string_range(vm: &mut Vm, args: usize, n: usize, who: &str, per: usize) -> Result<Vec<char>, Error> {
    let len = str_arg(vm, arg(vm, args, 0), who)?.chars().count();
    let (a, b) = range_args(vm, args, n, 1, len, who)?;
    vm.admit_items(b - a, 4 + per, 0)?;
    Ok(str_arg(vm, arg(vm, args, 0), who)?.chars().skip(a).take(b - a).collect())
}

/// The elements of vector argument 0 in the optional range at `i`, once
/// admitted with `per` more bytes for each.
fn vector_range(vm: &mut Vm, args: usize, n: usize, i: usize, who: &str, per: usize) -> Result<Vec<Value>, Error> {
    let len = unsafe { len_of(vector_arg(arg(vm, args, 0), who)?) };
    let (a, b) = range_args(vm, args, n, i, len, who)?;
    vm.admit_items(b - a, 8 + per, 0)?;
    let p = vector_arg(arg(vm, args, 0), who)?;
    Ok((a..b).map(|k| unsafe { field(p, k) }).collect())
}

/// `(vector-copy! to at from [start end])`, overlapping ranges included.
fn vector_copy_into(vm: &mut Vm, args: usize, n: usize) -> R {
    let to = changeable(arg(vm, args, 0), Kind::Vector, "vector-copy!")?;
    let at = index_arg(arg(vm, args, 1), "vector-copy!")?;
    let from = vector_arg(arg(vm, args, 2), "vector-copy!")?;
    let (a, b) = range_args(vm, args, n, 3, unsafe { len_of(from) }, "vector-copy!")?;
    if at + (b - a) > unsafe { len_of(to) } {
        return Err(Error::new("vector-copy!: not enough room in the target"));
    }
    let items: Vec<Value> = (a..b).map(|k| unsafe { field(from, k) }).collect();
    if items.iter().any(|x| !x.is_int()) {
        heap::clear_vector_fixnum(to);
    }
    for (k, &x) in items.iter().enumerate() {
        unsafe { set_field(to, at + k, x) };
        vm.write_barrier(to, x);
    }
    Ok(Value::VOID)
}

fn vector_fill_range(vm: &mut Vm, args: usize, n: usize) -> R {
    let (p, x) = (changeable(arg(vm, args, 0), Kind::Vector, "vector-fill!")?, arg(vm, args, 1));
    let len = unsafe { len_of(p) };
    let (a, b) = range_args(vm, args, n, 2, len, "vector-fill!")?;
    if !x.is_int() && a < b {
        heap::clear_vector_fixnum(p);
    } else if x.is_int() && a == 0 && b == len {
        heap::set_vector_fixnum(p, true);
    }
    for k in a..b {
        unsafe { set_field(p, k, x) };
    }
    vm.write_barrier(p, x);
    Ok(Value::VOID)
}

/// Simple case folding: the full folding when it is one character, else
/// the lowercase character (`ẞ` to `ß`, where full folding gives `ss`).
fn fold_char(c: char) -> char {
    let single = |it: &mut dyn Iterator<Item = char>| match (it.next(), it.next()) {
        (Some(f), None) => Some(f),
        _ => None,
    };
    single(&mut caseless::Caseless::default_case_fold(std::iter::once(c))).or_else(|| single(&mut c.to_lowercase())).unwrap_or(c)
}

/// Install the `c[ad]r` combinations of three and four letters, except `caddr` and
/// `cdddr`: natives cost nothing at startup, unlike prelude definitions.
/// (Those two, and the shorter ones, are in the prelude, where the compiler
/// inlines `car` and `cdr`.)
fn install_cxrs(vm: &mut Vm) {
    for len in 3..=4 {
        for bits in 0..1u32 << len {
            // Letters from the left; the rightmost is applied first.
            let path: String = (0..len).map(|i| if bits >> (len - 1 - i) & 1 == 0 { 'a' } else { 'd' }).collect();
            let name = format!("c{path}r");
            if name == "caddr" || name == "cdddr" {
                continue;
            }
            let who = name.clone();
            // `caddr` is (car (cdr (cdr PAIR))).
            let nested = path.chars().rev().fold("PAIR".to_string(), |acc, step| format!("(c{step}r {acc})"));
            let f = std::rc::Rc::new(move |vm: &mut Vm, a: usize, _: usize| {
                path.chars().rev().try_fold(arg(vm, a, 0), |x, step| {
                    if !is_kind(x, Kind::Pair) {
                        return Err(type_error(&who, "pair", x));
                    }
                    Ok(unsafe { field(x.as_ptr(), if step == 'a' { 0 } else { 1 }) })
                })
            });
            // Made once for the program, not for each world.
            static DOCS: std::sync::Mutex<Vec<(String, &'static crate::vm::NativeDoc)>> = std::sync::Mutex::new(Vec::new());
            let doc = {
                let mut docs = DOCS.lock().unwrap_or_else(|e| e.into_inner());
                match docs.iter().find(|(n, _)| *n == name) {
                    Some((_, doc)) => *doc,
                    None => {
                        let doc: &'static crate::vm::NativeDoc = Box::leak(Box::new(crate::vm::NativeDoc {
                            params: &["pair"],
                            doc: Box::leak(format!("Return {nested}.").into_boxed_str()),
                            file: concat!(env!("CARGO_MANIFEST_DIR"), "/src/builtins.rs"),
                            line: line!(),
                        }));
                        docs.push((name.clone(), doc));
                        doc
                    }
                }
            };
            vm.define_native(Native { name: name.as_str().into(), f: NativeImpl::Boxed(f), min: 1, max: Some(1), doc: Some(doc) });
        }
    }
}

pub fn fold_string(s: &str) -> String {
    caseless::default_case_fold_str(s)
}

/// `char=?` and the like, any number of arguments, folded with `ci`.
fn char_chain(vm: &mut Vm, args: usize, n: usize, who: &str, ci: bool, ok: fn(std::cmp::Ordering) -> bool) -> R {
    if n == 2 && !ci {
        return Ok(Value::bool(ok(char_arg(arg(vm, args, 0), who)?.cmp(&char_arg(arg(vm, args, 1), who)?))));
    }
    let get = |i| char_arg(arg(vm, args, i), who).map(|c| if ci { fold_char(c) } else { c });
    for i in 1..n {
        if !ok(get(i - 1)?.cmp(&get(i)?)) {
            return Ok(Value::FALSE);
        }
    }
    Ok(Value::TRUE)
}

/// Zeros of the Unicode decimal digit (Nd) runs, which have ten digits each.
const DIGIT_ZEROS: &[u32] = &[
    0x30, 0x660, 0x6f0, 0x7c0, 0x966, 0x9e6, 0xa66, 0xae6, 0xb66, 0xbe6, 0xc66, 0xce6, 0xd66, 0xde6, 0xe50, 0xed0, 0xf20, 0x1040, 0x1090,
    0x17e0, 0x1810, 0x1946, 0x19d0, 0x1a80, 0x1a90, 0x1b50, 0x1bb0, 0x1c40, 0x1c50, 0xa620, 0xa8d0, 0xa900, 0xa9d0, 0xa9f0, 0xaa50, 0xabf0,
    0xff10, 0x104a0, 0x10d30, 0x10d40, 0x11066, 0x110f0, 0x11136, 0x111d0, 0x112f0, 0x11450, 0x114d0, 0x11650, 0x116c0, 0x116d0, 0x116da,
    0x11730, 0x118e0, 0x11950, 0x11bf0, 0x11c50, 0x11d50, 0x11da0, 0x11f50, 0x16130, 0x16a60, 0x16ac0, 0x16b50, 0x16d70, 0x1ccf0, 0x1d7ce,
    0x1d7d8, 0x1d7e2, 0x1d7ec, 0x1d7f6, 0x1e140, 0x1e2f0, 0x1e4f0, 0x1e5f1, 0x1e950, 0x1fbf0,
];

fn digit_value(c: char) -> Option<i64> {
    let c = c as u32;
    DIGIT_ZEROS.iter().find(|&&z| (z..z + 10).contains(&c)).map(|z| (c - z) as i64)
}

/// Integer arguments as big integers, and whether any was inexact.
fn integers(vm: &Vm, args: usize, n: usize, who: &str) -> Result<(Vec<num_bigint::BigInt>, bool), Error> {
    let mut inexact = false;
    let ints = (0..n)
        .map(|i| {
            let v = arg(vm, args, i);
            match num::num(v, who)? {
                N::I(i) => Ok(i.into()),
                N::B(b) => Ok(b),
                N::F(f) if f.fract() == 0.0 && f.is_finite() => {
                    inexact = true;
                    Ok(<num_bigint::BigInt as num_traits::FromPrimitive>::from_f64(f).expect("finite"))
                }
                N::R(_) | N::F(_) | N::C(_) => Err(type_error(who, "integer", v)),
            }
        })
        .collect::<Result<_, _>>()?;
    Ok((ints, inexact))
}

fn int_result(vm: &mut Vm, b: &num_bigint::BigInt, inexact: bool) -> Value {
    use num_traits::ToPrimitive;
    if inexact { Value::float(b.to_f64().unwrap_or(f64::NAN)) } else { num::make_integer(vm, b) }
}

fn gcd_lcm(vm: &mut Vm, args: usize, n: usize, lcm: bool) -> R {
    use num_traits::Signed;
    use num_traits::Zero;
    // Before copying them: the arguments may be one number many times.
    let who = if lcm { "lcm" } else { "gcd" };
    // Quadratic in the numbers' size when two are large, as a ratio's
    // reduction (`num::RATIO_BITS`).
    if (0..n).filter(|&i| num::value_bits(arg(vm, args, i)) > num::RATIO_BITS).count() > 1 {
        return Err(Error::new(format!("{who}: exact numbers are limited to one of more than {} bits", num::RATIO_BITS)));
    }
    num::admit_result(vm, (0..n).map(|i| num::value_bits(arg(vm, args, i))).sum(), who)?;
    let (ints, inexact) = integers(vm, args, n, if lcm { "lcm" } else { "gcd" })?;
    let start = num_bigint::BigInt::from(if lcm { 1 } else { 0 });
    let r = ints.iter().fold(start, |acc, x| {
        if !lcm {
            num::gcd(&acc, x)
        } else if acc.is_zero() || x.is_zero() {
            0.into()
        } else {
            (&acc / num::gcd(&acc, x) * x).abs()
        }
    });
    Ok(int_result(vm, &r, inexact))
}

/// `floor-quotient`: the quotient rounded towards negative infinity.
fn floor_quotient(vm: &mut Vm, args: usize, _: usize) -> R {
    use num_integer::Integer;
    let (ints, inexact) = integers(vm, args, 2, "floor-quotient")?;
    if ints[1] == 0.into() {
        return Err(Error::new("floor-quotient: division by zero"));
    }
    let q = ints[0].div_floor(&ints[1]);
    Ok(int_result(vm, &q, inexact))
}

/// `(exact-integer-sqrt n)`'s root.
fn isqrt(vm: &mut Vm, args: usize, _: usize) -> R {
    let v = arg(vm, args, 0);
    let (ints, inexact) = integers(vm, args, 1, "exact-integer-sqrt")?;
    if inexact || ints[0] < 0.into() {
        return Err(type_error("exact-integer-sqrt", "exact non-negative integer", v));
    }
    Ok(num::make_integer(vm, &ints[0].sqrt()))
}

/// `numerator` or `denominator`: of an exact number, or of a float's exact
/// binary fraction (as floats).
fn ratio_part(vm: &mut Vm, args: usize, numerator: bool) -> R {
    let v = arg(vm, args, 0);
    match num::real(v, "numerator")? {
        N::R(r) => Ok(num::make_integer(vm, if numerator { r.numer() } else { r.denom() })),
        N::F(f) if f.is_finite() && f.fract() != 0.0 => {
            let (mut m, mut e) = (f, 0);
            while m.fract() != 0.0 {
                m *= 2.0;
                e += 1;
            }
            Ok(Value::float(if numerator { m } else { 2f64.powi(e) }))
        }
        _ if numerator => Ok(v),
        N::F(_) => Ok(Value::float(1.0)),
        _ => Ok(Value::int_unchecked(1)),
    }
}

/// The simplest number in `[lo, hi]` of floats: fewest digits in the
/// continued fraction (Stern-Brocot).
fn simplest(lo: f64, hi: f64) -> f64 {
    if lo > 0.0 {
        let fl = lo.floor();
        if fl == lo || fl < hi.floor() {
            if fl == lo { fl } else { fl + 1.0 }
        } else {
            fl + 1.0 / simplest(1.0 / (hi - fl), 1.0 / (lo - fl))
        }
    } else if hi < 0.0 {
        -simplest(-hi, -lo)
    } else {
        0.0
    }
}

fn rationalize(vm: &mut Vm, args: usize, _: usize) -> R {
    let (x, y) = (num::real(arg(vm, args, 0), "rationalize")?, num::real(arg(vm, args, 1), "rationalize")?);
    if x.is_exact() && y.is_exact() {
        let (x, y) = (x.rat(), num_traits::Signed::abs(&y.rat()));
        let r = num::simplest(&num::rat_add(x.clone(), -y.clone()), &num::rat_add(x, y));
        return Ok(num::from_n(vm, num::from_rational(r)));
    }
    Ok(Value::float(simplest(x.f() - y.f().abs(), x.f() + y.f().abs())))
}

/// `exit` and `emergency-exit`: a request to the host to end the program
/// with a status (an integer, `#t` for success or `#f` for failure). It
/// unwinds past every handler to the host, which decides what ending means.
fn exit(vm: &mut Vm, args: usize, n: usize) -> R {
    exit_as(vm, args, n, "exit", crate::vm::ErrorKind::Exit)
}

/// `exit` without the `dynamic-wind` after thunks on the way.
fn emergency_exit(vm: &mut Vm, args: usize, n: usize) -> R {
    exit_as(vm, args, n, "emergency-exit", crate::vm::ErrorKind::EmergencyExit)
}

fn exit_as(vm: &mut Vm, args: usize, n: usize, who: &str, kind: fn(i32) -> crate::vm::ErrorKind) -> R {
    let code = match (n > 0).then(|| arg(vm, args, 0)) {
        None | Some(Value::TRUE) => 0,
        Some(Value::FALSE) => 1,
        Some(v) => int_arg(v, who)? as i32,
    };
    vm.flush();
    Err(Error::new(format!("{who} {code}")).with_kind(kind(code)))
}

pub(crate) fn install(vm: &mut Vm) {
    install_cxrs(vm);
    crate::natives! { vm;
        /// Return the sum of NUMBERS, 0 if there are none.
        "(+ . numbers)" => |vm: &mut Vm, a, n| fold_num(vm, a, n, Value::int_unchecked(0), num::add);
        /// Return the product of NUMBERS, 1 if there are none.
        "(* . numbers)" => |vm: &mut Vm, a, n| fold_num(vm, a, n, Value::int_unchecked(1), num::mul);
        /// Subtract NUMBERS from NUMBER, or negate NUMBER if alone.
        "(- number . numbers)" => |vm: &mut Vm, a, n| if n == 1 { num::sub(vm, Value::int_unchecked(0), arg(vm, a, 0)) } else {
            let first = arg(vm, a, 0); fold_num(vm, a + 1, n - 1, first, num::sub) };
        /// Divide NUMBER by NUMBERS, or return its reciprocal if alone.
        "(/ number . numbers)" => |vm: &mut Vm, a, n| if n == 1 { num::div(vm, Value::int_unchecked(1), arg(vm, a, 0)) } else {
            let first = arg(vm, a, 0); fold_num(vm, a + 1, n - 1, first, num::div) };
        /// Return #t if NUMBER and NUMBERS are strictly increasing.
        "(< number . numbers)" => |vm: &mut Vm, a, n| chain(vm, a, n, num::lt);
        /// Return #t if NUMBER and NUMBERS never decrease.
        "(<= number . numbers)" => |vm: &mut Vm, a, n| chain(vm, a, n, num::le);
        /// Return #t if NUMBER and NUMBERS are strictly decreasing.
        "(> number . numbers)" => |vm: &mut Vm, a, n| chain(vm, a, n, |x, y| num::lt(y, x));
        /// Return #t if NUMBER and NUMBERS never increase.
        "(>= number . numbers)" => |vm: &mut Vm, a, n| chain(vm, a, n, |x, y| num::le(y, x));
        /// Return #t if NUMBER and NUMBERS are all numerically equal.
        "(= number . numbers)" => |vm: &mut Vm, a, n| chain(vm, a, n, num::num_eq);
        /// Return N divided by D, truncated toward zero.
        "(quotient n d)" => |vm: &mut Vm, a, _| num::quotient(vm, arg(vm, a, 0), arg(vm, a, 1));
        /// Return the remainder of N by D, with the sign of N.
        "(remainder n d)" => |vm: &mut Vm, a, _| num::remainder(vm, arg(vm, a, 0), arg(vm, a, 1));
        /// Return N modulo D, with the sign of D.
        "(modulo n d)" => |vm: &mut Vm, a, _| num::modulo(vm, arg(vm, a, 0), arg(vm, a, 1));
        /// Return the absolute value of X.
        "(abs x)" => |vm: &mut Vm, a, _| { let n = num::real(arg(vm, a, 0), "abs")?; Ok(num::abs(vm, n)) };
        /// Return the smallest of X and XS.
        /// The result is inexact if any of them is.
        "(min x . xs)" => |vm: &mut Vm, a, n| extremum(vm, a, n, num::lt);
        /// Return the largest of X and XS.
        /// The result is inexact if any of them is.
        "(max x . xs)" => |vm: &mut Vm, a, n| extremum(vm, a, n, |x, y| num::lt(y, x));
        /// Return Z as an exact number; the old name of `exact`.
        "(inexact->exact z)" => |vm: &mut Vm, a, _| exact(vm, arg(vm, a, 0), "inexact->exact");
        /// Return Z as an exact number.
        "(exact z)" => |vm: &mut Vm, a, _| exact(vm, arg(vm, a, 0), "exact");
        /// Return the largest integer not greater than X.
        "(floor x)" => |vm: &mut Vm, a, _| rounding(vm, a, "floor", num::Rounding::Floor, f64::floor);
        /// Return the smallest integer not less than X.
        "(ceiling x)" => |vm: &mut Vm, a, _| rounding(vm, a, "ceiling", num::Rounding::Ceiling, f64::ceil);
        /// Return the integer nearest X, the even one on a tie.
        "(round x)" => |vm: &mut Vm, a, _| rounding(vm, a, "round", num::Rounding::Round, f64::round_ties_even);
        /// Return X with its fraction dropped, toward zero.
        "(truncate x)" => |vm: &mut Vm, a, _| rounding(vm, a, "truncate", num::Rounding::Truncate, f64::trunc);
        /// Return #t if OBJ is a number.
        "(number? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(num::is_number(arg(vm, a, 0))));
        /// Return #t if OBJ is an integer, exact or not.
        "(integer? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(num::is_integer(arg(vm, a, 0))));
        /// Return #t if Z is zero.
        "(zero? z)" => |vm: &mut Vm, a, _| Ok(Value::bool(num::num_eq(arg(vm, a, 0), Value::int_unchecked(0))?));
        /// Return #t if X is greater than zero.
        "(positive? x)" => |vm: &mut Vm, a, _| Ok(Value::bool(num::lt(Value::int_unchecked(0), arg(vm, a, 0))?));
        /// Return #t if X is less than zero.
        "(negative? x)" => |vm: &mut Vm, a, _| Ok(Value::bool(num::lt(arg(vm, a, 0), Value::int_unchecked(0))?));
        /// Return #t if the integer N is even.
        "(even? n)" => |vm: &mut Vm, a, _| Ok(Value::bool(parity(vm, a, "even?")?));
        /// Return #t if the integer N is odd.
        "(odd? n)" => |vm: &mut Vm, a, _| Ok(Value::bool(!parity(vm, a, "odd?")?));
        /// Return Z written as a string, in RADIX (from 2 to 36, default 10).
        "(number->string z [radix])" => number_to_string;
        /// Return the greatest common divisor of NS, 0 if there are none.
        "(gcd . ns)" => |vm: &mut Vm, a, n| gcd_lcm(vm, a, n, false);
        /// Return the least common multiple of NS, 1 if there are none.
        "(lcm . ns)" => |vm: &mut Vm, a, n| gcd_lcm(vm, a, n, true);
        /// Return N divided by D, rounded down.
        "(floor-quotient n d)" => floor_quotient;
        /// Return the remainder of N by D, with the sign of D.
        "(floor-remainder n d)" => |vm: &mut Vm, a, _| num::modulo(vm, arg(vm, a, 0), arg(vm, a, 1));
        /// Return N divided by D, truncated toward zero.
        "(truncate-quotient n d)" => |vm: &mut Vm, a, _| num::quotient(vm, arg(vm, a, 0), arg(vm, a, 1));
        /// Return the remainder of N by D, with the sign of N.
        "(truncate-remainder n d)" => |vm: &mut Vm, a, _| num::remainder(vm, arg(vm, a, 0), arg(vm, a, 1));
        "(%exact-integer-sqrt n)" => isqrt;
        /// Return the numerator of Q in lowest terms.
        "(numerator q)" => |vm: &mut Vm, a, _| ratio_part(vm, a, true);
        /// Return the denominator of Q in lowest terms.
        "(denominator q)" => |vm: &mut Vm, a, _| ratio_part(vm, a, false);
        /// Return the simplest rational that differs from X by at most Y.
        "(rationalize x y)" => rationalize;
        /// Return the number STRING writes in RADIX (2, 8, 10 or 16), or #f.
        "(string->number string [radix])" => string_to_number;

        /// Return a new pair of A and B.

        "(cons a b)" => |vm: &mut Vm, a, _| { let (x, y) = (arg(vm, a, 0), arg(vm, a, 1)); Ok(vm.alloc_pair_raw(x, y)) };
        /// Return the first element of PAIR.
        "(car pair)" => car;
        /// Return the second element of PAIR.
        "(cdr pair)" => cdr;
        /// Store OBJ as the first element of PAIR.
        "(set-car! pair obj)" => |vm: &mut Vm, a, _| set_pair(vm, a, 0, "set-car!");
        /// Store OBJ as the second element of PAIR.
        "(set-cdr! pair obj)" => |vm: &mut Vm, a, _| set_pair(vm, a, 1, "set-cdr!");
        /// Return a new list of OBJS.
        "(list . objs)" => list;
        /// Return the number of elements of LIST.
        "(length list)" => length;
        /// Return a new list of the elements of LIST in reverse order.
        "(reverse list)" => reverse;
        /// Return the elements of LISTS in one list.
        /// The last of them is shared, not copied, and may be any object.
        "(append . lists)" => append;
        /// Return LIST without its first K elements.
        "(list-tail list k)" => list_tail;
        /// Return element K of LIST, counting from 0.
        "(list-ref list k)" => list_ref;
        /// Return #t if OBJ is the empty list.
        "(null? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0) == Value::NIL));
        /// Return #t if OBJ is a pair.
        "(pair? obj)" => |vm: &mut Vm, a, _| type_pred(vm, a, Kind::Pair);
        /// Return #t if OBJ is a proper list: finite, ending in ().
        "(list? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(list_len(arg(vm, a, 0), "").is_ok()));
        /// Return the first tail of LIST whose car is OBJ by `eq?`, or #f.
        "(memq obj list)" => |vm: &mut Vm, a, _| mem_generic(vm, a, "memq", |x, y| x == y);
        /// Return the first tail of LIST whose car is OBJ by `eqv?`, or #f.
        "(memv obj list)" => |vm: &mut Vm, a, _| mem_generic(vm, a, "memv", eqv);
        /// Return the first tail of LIST whose car is OBJ, or #f.
        /// Elements are compared with COMPARE, `equal?` by default.
        "(member obj list [compare])" => |vm: &mut Vm, a, n| if n == 3 { find_with(vm, a, false) } else { mem_generic(vm, a, "member", equal) };
        /// Return the first pair of ALIST whose car is KEY by `eq?`, or #f.
        "(assq key alist)" => |vm: &mut Vm, a, _| ass_generic(vm, a, "assq", |x, y| x == y);
        /// Return the first pair of ALIST whose car is KEY by `eqv?`, or #f.
        "(assv key alist)" => |vm: &mut Vm, a, _| ass_generic(vm, a, "assv", eqv);
        /// Return the first pair of ALIST whose car is KEY, or #f.
        /// Keys are compared with COMPARE, `equal?` by default.
        "(assoc key alist [compare])" => |vm: &mut Vm, a, n| if n == 3 { find_with(vm, a, true) } else { ass_generic(vm, a, "assoc", equal) };

        /// Return #t if A and B are the same object.

        "(eq? a b)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0) == arg(vm, a, 1)));
        /// Return #t if A and B are the same object or equal numbers or chars.
        "(eqv? a b)" => |vm: &mut Vm, a, _| Ok(Value::bool(eqv(arg(vm, a, 0), arg(vm, a, 1))));
        /// Return #t if A and B have the same structure and contents.
        "(equal? a b)" => |vm: &mut Vm, a, _| Ok(Value::bool(equal(arg(vm, a, 0), arg(vm, a, 1))));
        /// Return #t if OBJ is #f, else #f.
        "(not obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0).is_false()));
        /// Return #t if OBJ is #t or #f.
        "(boolean? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(matches!(arg(vm, a, 0), Value::TRUE | Value::FALSE)));
        /// Return #t if OBJ is a symbol.
        "(symbol? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0).is_symbol()));
        /// Return #t if OBJ is a string.
        "(string? obj)" => |vm: &mut Vm, a, _| type_pred(vm, a, Kind::String);
        /// Return #t if OBJ is a character.
        "(char? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0).is_char()));
        /// Return #t if OBJ is a vector.
        "(vector? obj)" => |vm: &mut Vm, a, _| type_pred(vm, a, Kind::Vector);
        /// Return #t if OBJ can be called.
        "(procedure? obj)" => |vm: &mut Vm, a, _| { let v = arg(vm, a, 0); Ok(Value::bool(vm.is_procedure_raw(v))) };

        /// Return a new vector of K elements, each FILL.

        "(make-vector k [fill])" => make_vector;
        /// Return a new vector of OBJS.
        "(vector . objs)" => vector;
        /// Return the number of elements of VECTOR.
        "(vector-length vector)" => vector_length;
        /// Return element K of VECTOR, counting from 0.
        "(vector-ref vector k)" => vector_ref;
        /// Store OBJ as element K of VECTOR.
        "(vector-set! vector k obj)" => vector_set;
        /// Return a list of the elements of VECTOR from START to END.
        "(vector->list vector [start] [end])" => |vm: &mut Vm, a, n| { let items = vector_range(vm, a, n, 1, "vector->list", 24)?; Ok(vm.make_list_raw(&items)) };
        /// Return a string of the characters of VECTOR from START to END.
        "(vector->string vector [start] [end])" => |vm: &mut Vm, a, n| {
            let s = vector_range(vm, a, n, 1, "vector->string", 8)?.into_iter().map(|c| char_arg(c, "vector->string")).collect::<Result<String, _>>()?;
            Ok(vm.make_string_raw(&s)) };
        /// Return a vector of the characters of STRING from START to END.
        "(string->vector string [start] [end])" => |vm: &mut Vm, a, n| { let items: Vec<Value> = string_range(vm, a, n, "string->vector", 16)?.into_iter().map(Value::char).collect(); Ok(vm.make_vector_raw(&items)) };
        /// Copy the elements of FROM from START to END into TO at AT.
        "(vector-copy! to at from [start] [end])" => vector_copy_into;
        /// Store FILL in the elements of VECTOR from START to END.
        "(vector-fill! vector fill [start] [end])" => vector_fill_range;
        /// Return a new vector of the elements of LIST.
        "(list->vector list)" => list_to_vector;

        /// Return the number of characters of STRING.
        /// This takes constant time for both ASCII and Unicode strings.
        "(string-length string)" => string_length;
        /// Return character K of STRING, counting from 0.
        /// This takes constant time: a sparse index bounds Unicode decoding
        /// independently of K. String cursors also support linear scans.
        "(string-ref string k)" => string_ref;
        /// Return a new string of the characters of STRING from START to END.
        "(substring string start [end])" => substring;
        /// Return a new string of the characters of STRINGS in order.
        "(string-append . strings)" => string_append;
        /// Return #t if STRING and STRINGS are all the same.
        "(string=? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, |o| o.is_eq(), "string=?");
        /// Return #t if STRING and STRINGS are in increasing order.
        "(string<? string . strings)" => |vm: &mut Vm, a, n| string_cmp(vm, a, n, |o| o.is_lt(), "string<?");
        /// Return a list of the characters of STRING from START to END.
        "(string->list string [start] [end])" => |vm: &mut Vm, a, n| { let items: Vec<Value> = string_range(vm, a, n, "string->list", 32)?.into_iter().map(Value::char).collect(); Ok(vm.make_list_raw(&items)) };
        /// Return a new string of the characters of LIST.
        "(list->string list)" => list_to_string;
        /// Return a new string of K characters, each CHAR.
        "(make-string k [char])" => make_string;
        /// Store CHAR as character K of STRING.
        "(string-set! string k char)" => string_set;
        /// Store CHAR in the characters of STRING from START to END.
        "(string-fill! string char [start] [end])" => string_fill;
        /// Copy the characters of FROM from START to END into TO at AT.
        "(string-copy! to at from [start] [end])" => string_copy_into;
        /// Return a new string of the characters of STRING from START to END.
        "(string-copy string [start] [end])" => string_copy;
        /// Return the symbol named STRING.
        "(string->symbol string)" => string_to_symbol;
        /// Return the name of SYMBOL as a string.
        "(symbol->string symbol)" => symbol_to_string;
        /// Return #t if STRING starts with PREFIX.
        "(string-prefix? prefix string)" => string_prefix;
        /// Return #t if STRING ends with SUFFIX.
        "(string-suffix? suffix string)" => string_suffix;
        /// Return #t if CHAR and CHARS are all the same.
        "(char=? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char=?", false, |o| o.is_eq());
        /// Return #t if CHAR and CHARS are in increasing order.
        "(char<? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char<?", false, |o| o.is_lt());
        /// Return #t if CHAR and CHARS are in decreasing order.
        "(char>? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char>?", false, |o| o.is_gt());
        /// Return #t if CHAR and CHARS never decrease.
        "(char<=? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char<=?", false, |o| o.is_le());
        /// Return #t if CHAR and CHARS never increase.
        "(char>=? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char>=?", false, |o| o.is_ge());
        /// Return #t if CHAR and CHARS are all the same, ignoring case.
        "(char-ci=? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char-ci=?", true, |o| o.is_eq());
        /// Return #t if CHAR and CHARS are in increasing order, ignoring case.
        "(char-ci<? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char-ci<?", true, |o| o.is_lt());
        /// Return #t if CHAR and CHARS are in decreasing order, ignoring case.
        "(char-ci>? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char-ci>?", true, |o| o.is_gt());
        /// Return #t if CHAR and CHARS never decrease, ignoring case.
        "(char-ci<=? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char-ci<=?", true, |o| o.is_le());
        /// Return #t if CHAR and CHARS never increase, ignoring case.
        "(char-ci>=? char . chars)" => |vm: &mut Vm, a, n| char_chain(vm, a, n, "char-ci>=?", true, |o| o.is_ge());
        /// Return CHAR case-folded, for comparing without case.
        "(char-foldcase char)" => |vm: &mut Vm, a, _| Ok(Value::char(fold_char(char_arg(arg(vm, a, 0), "char-foldcase")?)));
        /// Return the digit CHAR stands for, or #f if it is not a digit.
        "(digit-value char)" => |vm: &mut Vm, a, _| Ok(digit_value(char_arg(arg(vm, a, 0), "digit-value")?).map_or(Value::FALSE, Value::int_unchecked));
        /// Return STRING case-folded, for comparing without case.
        "(string-foldcase string)" => |vm: &mut Vm, a, _| { admit_changed(vm, a, "string-foldcase")?; let s = fold_string(str_arg(vm, arg(vm, a, 0), "string-foldcase")?); Ok(vm.make_string_raw(&s)) };
        /// Return the Unicode scalar value of CHAR.
        "(char->integer char)" => |vm: &mut Vm, a, _| Ok(Value::int_unchecked(char_arg(arg(vm, a, 0), "char->integer")? as i64));
        /// Return the character whose Unicode scalar value is N.
        "(integer->char n)" => |vm: &mut Vm, a, _| {
            let i = int_arg(arg(vm, a, 0), "integer->char")?;
            u32::try_from(i).ok().and_then(char::from_u32).map(Value::char).ok_or_else(|| Error::new("integer->char: invalid code point")) };
        /// Return #t if CHAR is a letter.
        "(char-alphabetic? char)" => |vm: &mut Vm, a, _| char_pred(vm, a, "char-alphabetic?", char::is_alphabetic);
        /// Return #t if CHAR is a digit.
        "(char-numeric? char)" => |vm: &mut Vm, a, _| char_pred(vm, a, "char-numeric?", char::is_numeric);
        /// Return #t if CHAR is whitespace.
        "(char-whitespace? char)" => |vm: &mut Vm, a, _| char_pred(vm, a, "char-whitespace?", char::is_whitespace);

        /// Return a new box holding OBJ.

        "(box obj)" => make_box;
        /// Return what BOX holds.
        "(unbox box)" => |vm: &mut Vm, a, _| box_value(arg(vm, a, 0), "unbox");
        /// Make BOX hold OBJ.
        "(set-box! box obj)" => update_box;

        /// If BOX holds EXPECTED (`eq?`), replace it with OBJ and return #t;
        /// otherwise return #f. The check and write cannot be preempted.
        /// Unlike a Scheme lock, no killed task can leave it held.
        "(box-cas! box expected obj)" => update_box;

        /// Return a new hash table comparing keys with EQUIVALENCE.

        /// EQUIVALENCE is `equal?` by default. The built-in `eq?`, `eqv?`,

        /// `equal?`, `string=?` and `char=?` compare natively; any other
        /// equivalence procedure is called, with HASH giving equal hashes
        /// for equivalent keys (by default `string-ci-hash` for `string-ci=?`
        /// and `hash` otherwise).
        "(make-hash-table [equivalence] [hash])" => |vm: &mut Vm, a, n| make_table(vm, a, n, false);
        /// Return a new hash table whose keys do not keep their entries alive.
        /// EQUIVALENCE is a built-in one `make-hash-table` takes, `eq?` by
        /// default; an entry goes when nothing else holds its key.
        "(make-weak-hash-table [equivalence])" => |vm: &mut Vm, a, n| make_table(vm, a, n, true);
        /// Return a new hash table with the procedures and entries of TABLE.
        /// MUTABLE? is ignored: tables are always mutable.
        "(hash-table-copy table [mutable?])" => hash_copy;
        /// Return the equivalence procedure TABLE compares keys with.
        "(hash-table-equivalence-function table)" => |vm: &mut Vm, a, _| table_proc(vm, a, 4, "hash-table-equivalence-function");
        /// Return the hash procedure of TABLE's keys.
        "(hash-table-hash-function table)" => |vm: &mut Vm, a, _| table_proc(vm, a, 5, "hash-table-hash-function");
        /// Return a hash of OBJ by identity, as `eq?` compares.
        /// With BOUND, the hash is below it.
        "(hash-by-identity obj [bound])" => |vm: &mut Vm, a, n| { let h = hash_key(vm, arg(vm, a, 0), Equiv::Eq); bounded_hash(vm, a, n, h, "hash-by-identity") };
        /// Return a hash of OBJ by contents, as `equal?` compares.
        /// With BOUND, the hash is below it.
        "(hash obj [bound])" => |vm: &mut Vm, a, n| { let h = equal_hash(vm, arg(vm, a, 0)); bounded_hash(vm, a, n, h, "hash") };
        /// Return a hash of STRING, as `string=?` compares.
        /// With BOUND, the hash is below it.
        "(string-hash string [bound])" => |vm: &mut Vm, a, n| { let h = string_hash(str_arg(vm, arg(vm, a, 0), "string-hash")?); bounded_hash(vm, a, n, h, "string-hash") };
        /// Return a hash of STRING ignoring case, as `string-ci=?` compares.
        /// With BOUND, the hash is below it.
        "(string-ci-hash string [bound])" => |vm: &mut Vm, a, n| { admit_changed(vm, a, "string-ci-hash")?; let h = string_hash(&fold_string(str_arg(vm, arg(vm, a, 0), "string-ci-hash")?)); bounded_hash(vm, a, n, h, "string-ci-hash") };
        /// Read TABLE's slot vector for custom probes in Scheme.
        "(%hash-table-slots table)" => |vm: &mut Vm, a, _| table_proc(vm, a, 1, "hash-table");
        "(%hash-table-version table)" => |vm: &mut Vm, a, _| table_proc(vm, a, 6, "hash-table");
        "(%hash-key-state key)" => |vm: &mut Vm, a, _| Ok(Value::int_unchecked(match arg(vm, a, 0) { Value::EMPTY => 0, Value::UNDEFINED => 1, _ => 2 }));
        "(%hash-code value)" => |vm: &mut Vm, a, _| {
            let v = arg(vm, a, 0);
            let mut h = FxHasher::default();
            if !v.is_ptr() { v.bits().hash(&mut h); } else { hash_into(vm, v, Equiv::Eqv, &mut h, &mut 32); }
            Ok(Value::int_unchecked((h.finish() & ((1 << 47) - 1)) as i64))
        };
        "(%hash-table-needs-growth? table)" => table_needs_growth;
        "(%hash-table-grow! table snapshot hashes)" => custom_grow;
        "(%hash-table-finish table key operation value slots index expected version)" => custom_finish;
        /// Return KEY's value in TABLE, or DEFAULT when it has no entry.
        "(hash-table-ref/default table key default)" => hash_ref;
        /// Make VALUE the value of KEY in TABLE.
        "(hash-table-set! table key value)" => hash_set;
        /// Return the number of entries of TABLE.
        "(hash-table-count table)" => hash_count;
        /// Return #t if TABLE has an entry for KEY.
        "(hash-table-contains? table key)" => hash_contains;
        /// Remove the entry for KEY from TABLE, if there is one.
        "(hash-table-delete! table key)" => hash_delete;

        /// Write OBJ to PORT for people: strings and chars as they are.

        "(display obj [port])" => |vm: &mut Vm, a, n| output(vm, a, n, false, false);
        /// Write OBJ to PORT as `read` reads it back.
        /// Shared structure and cycles are written with datum labels.
        "(write obj [port])" => |vm: &mut Vm, a, n| output(vm, a, n, true, false);
        /// Write OBJ to PORT as `display` does, then a newline.
        "(displayln [obj] [port])" => |vm: &mut Vm, a, n| output(vm, a, n, false, true);
        /// Write a newline to PORT.
        "(newline [port])" => |vm: &mut Vm, a, n| { let p = (n > 0).then(|| arg(vm, a, 0)); crate::stdlib::write_out(vm, p, "\n")?; Ok(Value::VOID) };
        /// Raise an error object with MESSAGE and IRRITANTS.
        "(error message . irritants)" => error;
        /// Return the unspecified value, whatever IGNORED is.
        "(void . ignored)" => |_: &mut Vm, _, _| Ok(Value::VOID);
        /// Print the garbage collector's counts and times to the error port.
        "(gc-stats)" => gc_stats;
        /// Collect garbage: a minor collection and a slice of the old space.
        /// With HOW the symbol `full`, complete a whole cycle.
        "(collect-garbage [how])" => collect_garbage;
    }
    vm.requiring(Capability::Files, |vm| {
        crate::natives! { vm;
            /// Return the lines of the file at PATH, without their newlines.
            "(read-lines path)" => read_lines;
            /// Return the lines of the file at PATH, without their newlines.
            "(file->lines path)" => read_lines;
        }
    });
    vm.requiring(Capability::HostControl, |vm| {
        crate::natives! { vm;
            /// End the program with STATUS: an integer, #t (success) or #f.
            /// Handlers and `dynamic-wind` exits run first; the host decides what
            /// ending means.
            "(exit [status])" => exit;
            /// End the program with STATUS, as `exit` does.
            "(emergency-exit [status])" => emergency_exit;
        }
    });
    crate::stdlib::install(vm);
    crate::bytes::install(vm);
    crate::dict::install(vm);
    crate::json::install(vm);
    crate::complex::install(vm);
    crate::cursors::install(vm);
    crate::crypto::install(vm);
    crate::time::install(vm);
    crate::regexp::install(vm);
    crate::ports::install(vm);
    crate::tasks::install(vm);
    crate::vm::scopes::install(vm);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nursery_bulk_lists_still_require_memory_admission() {
        let mut vm = Vm::bare();
        let _world = vm.enter_account();
        vm.full_collect_raw();
        vm.set_memory_limit(vm.held().total());
        let count = vm.heap.nursery_capacity() / 4;
        assert!(Bulk::list(&mut vm, count).is_err());
    }

    #[test]
    fn bulk_lists_use_all_of_the_existing_nursery_and_survive_collection() {
        for fits in [true, false] {
            let mut vm = Vm::bare();
            let _world = vm.enter_account();
            let capacity = vm.heap.nursery_capacity();
            let count = if fits { capacity / 4 } else { capacity / 3 + 1 };
            let mut bulk = Bulk::list(&mut vm, count).unwrap();
            assert_eq!(bulk.old, !fits);
            let mut list = Value::NIL;
            for i in 0..count {
                list = bulk.pair(&mut vm, Value::int_unchecked(i as i64), list);
            }
            let list = vm.root(list);
            vm.full_collect_raw();
            let items = list_values(list.get()).unwrap();
            assert_eq!(items.len(), count);
            assert_eq!(items.first().unwrap().as_int(), count as i64 - 1);
            assert_eq!(items.last().unwrap().as_int(), 0);
        }
    }

    #[test]
    fn a_large_list_without_room_goes_old_rather_than_promoting_what_is_held() {
        let mut vm = Vm::bare();
        let _world = vm.enter_account();
        vm.full_collect_raw();
        let count = vm.heap.nursery_capacity() / 6 + 1;
        // Over half the nursery, held as `reverse` holds its argument.
        let held = vm.make_list_raw(&vec![Value::int_unchecked(7); count]);
        let held = vm.root(held);
        let (minors, promoted) = (vm.heap.stats.minor, vm.heap.stats.promoted_words);
        let mut bulk = Bulk::list(&mut vm, count).unwrap();
        assert!(bulk.old);
        assert_eq!((vm.heap.stats.minor, vm.heap.stats.promoted_words), (minors, promoted), "nothing collected");
        let mut list = Value::NIL;
        for i in 0..count {
            list = bulk.pair(&mut vm, Value::int_unchecked(i as i64), list);
        }
        let list = vm.root(list);
        // A small list still collects to make room.
        let filler = vm.make_list_raw(&vec![Value::NIL; count - 10]);
        let _filler = vm.root(filler);
        assert_eq!(vm.heap.stats.minor, minors);
        Bulk::list(&mut vm, 100).unwrap();
        assert!(vm.heap.stats.minor > minors);
        vm.full_collect_raw();
        assert_eq!(list_values(list.get()).unwrap().len(), count);
        assert_eq!(list_values(held.get()).unwrap().len(), count);
    }

    /// Printing stops at its limit for every kind of value, escapes, symbols
    /// and ratios included.
    #[test]
    fn printing_stops_at_its_limit() {
        let mut vm = Vm::new();
        let _world = vm.enter_account();
        for src in [
            "(make-string 4096 #\\newline)",
            "(string->symbol (make-string 20000 #\\a))",
            "(/ (expt 3 20000) (expt 2 20000))",
            "(make-bytevector 4096 255)",
        ] {
            let v = vm.eval_source_raw(src).unwrap();
            let mut out = String::new();
            let whole = print_within(&mut out, v, true, Sharing::Cycles, 64);
            assert!(!whole && out.len() <= 64, "{src}: {} bytes", out.len());
        }
    }

    /// With an already admitted output buffer, clipping a large number
    /// needs no allocation at all. Refuse the next allocation to catch
    /// copying numeric limbs before checking the diagnostic bound.
    #[cfg(feature = "counting-allocator")]
    #[test]
    fn clipped_numbers_do_not_copy_numeric_payloads() {
        crate::alloc::contain_out_of_memory();
        let mut vm = Vm::new();
        let _world = vm.enter_account();
        for source in ["(expt 2 500000)", "(/ (expt 2 500000) 3)", "(make-rectangular (/ (expt 2 500000) 3) 1)"] {
            let value = vm.eval_source_raw(source).unwrap();
            let mut out = String::with_capacity(64);
            let account = crate::alloc::Account::new().unwrap();
            account.set_limits(1, 1, std::sync::Arc::new(|| {}));
            let entered = account.enter();
            let held = std::hint::black_box(vec![0u8; 16]);
            assert!(account.held() > 1); // Arm the next-allocation refusal.
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| print_within(&mut out, value, true, Sharing::None, 3)));
            drop(entered);
            drop(held);
            assert!(matches!(result, Ok(false)), "{source}: printing allocated or did not clip");
            assert!(out.len() <= 3);
        }
    }

    /// Fixnums in decimal around each power of ten, and in other radices,
    /// as Rust writes them.
    #[test]
    fn fixnum_digits() {
        let max = (1i64 << 47) - 1;
        let powers = (0..15).map(|k| 10i64.pow(k));
        let around = powers.flat_map(|p| [p - 1, p, p + 1]).chain([0, max, -max - 1]);
        for i in around.flat_map(|i| [i, -i]).filter(|i| (-max - 1..=max).contains(i)) {
            for radix in [10, 2, 7, 16, 36] {
                let mut out = vec![0; int_len(i, radix)];
                unsafe { write_int(i, radix, &mut out) };
                let expected = num::to_string_radix(&N::I(i), radix as u32);
                assert_eq!(std::str::from_utf8(&out).unwrap(), expected, "{i} in radix {radix}");
            }
        }
    }
}
