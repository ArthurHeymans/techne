//! Heap access between collection, reentry and register-growth boundaries.
//!
//! The callback's invariant lifetime brands its values. Neither a value nor
//! a borrowed heap slice can leave the callback or enter another VM's scope.
//! This context deliberately exposes no `&mut Vm` or collecting operation.
//! Reserved nursery allocation returns `None` rather than collecting.

use std::marker::PhantomData;

use super::Vm;
use crate::{
    heap::{self, Kind, field, header, set_field},
    value::Value,
};

// Invariant, not merely a borrow that Rust could shorten to another scope.
type Brand<'gc> = PhantomData<fn(&'gc ()) -> &'gc ()>;

/// Scoped heap access. Created only by [`Vm::with_heap`].
pub struct HeapAccess<'gc> {
    vm: &'gc mut Vm,
    _brand: Brand<'gc>,
}

/// A value that can only be inspected while its heap-access scope is live.
/// Unlike raw `Value`, it cannot be carried across a collection boundary.
#[derive(Clone, Copy)]
pub struct HeapValue<'gc> {
    value: Value,
    /// Its world's cage, which it is decoded in whichever world is
    /// entered (another's, in a nested access).
    cage: *mut u64,
    brand: Brand<'gc>,
}

impl<'gc> HeapAccess<'gc> {
    #[inline(always)]
    pub(super) fn new(vm: &'gc mut Vm) -> Self {
        Self { vm, _brand: PhantomData }
    }

    #[inline(always)]
    fn value(&self, value: Value) -> HeapValue<'gc> {
        HeapValue { value, cage: self.vm.heap.cage_base().cast(), brand: PhantomData }
    }

    /// A value the host holds, if it is of this world. A heap object is
    /// rooted by it, and nothing moves it while the scope lives.
    pub fn import(&self, value: &crate::api::Value) -> Option<HeapValue<'gc>> {
        self.vm.import_value(value).ok().map(|v| self.value(v))
    }

    /// A raw value, for the VM's tests.
    #[cfg(test)]
    pub(crate) fn immediate(&self, value: Value) -> Option<HeapValue<'gc>> {
        (!value.is_ptr()).then(|| self.value(value))
    }

    /// Allocate a pair only if the reserved nursery has room. Does not
    /// collect, grow registers, call a native, or enter Scheme.
    #[inline(always)]
    pub fn try_cons(&mut self, a: HeapValue<'gc>, b: HeapValue<'gc>) -> Option<HeapValue<'gc>> {
        if !self.vm.heap.has_room(3) {
            return None;
        }
        let p = self.vm.heap.bump(3);
        // The fresh reservation is disjoint from every existing heap view.
        Some(unsafe { self.initialize_pair(p, a, b) })
    }

    /// Copy UTF-8 into the reserved nursery, or return `None` without
    /// collecting when it does not fit.
    #[inline(always)]
    pub fn try_string(&mut self, text: &str) -> Option<HeapValue<'gc>> {
        let ascii = text.is_ascii();
        let words = heap::string_words(text.len(), ascii);
        if !self.vm.heap.has_room(words) {
            return None;
        }
        let p = self.vm.heap.bump(words);
        // The source is valid UTF-8 and the reservation holds its full copy.
        unsafe { super::init_string(p, text.as_bytes(), ascii) };
        Some(self.value(Value::ptr(p)))
    }

    /// Read-only UTF-8. The reference borrows this access context, so it
    /// also excludes mutation and allocation through the context until its
    /// last use. Copy the text when work must cross that borrow boundary.
    #[inline(always)]
    pub fn as_str(&self, value: HeapValue<'gc>) -> Option<&str> {
        value.str_bytes().map(heap::utf8)
    }

    /// Read-only string bytes. The reference borrows this access context, so
    /// it also excludes mutation and allocation through the context until its
    /// last use.
    #[inline(always)]
    pub fn string_bytes(&self, value: HeapValue<'gc>) -> Option<&[u8]> {
        value.str_bytes()
    }

    /// Cached character count; no allocation, mutation, or full UTF-8 scan.
    #[inline(always)]
    pub fn string_length(&self, value: HeapValue<'gc>) -> Option<usize> {
        value.str_len()
    }

    /// Indexed character access with a bounded UTF-8 decode.
    #[inline]
    pub fn string_character(&self, value: HeapValue<'gc>, index: usize) -> Option<char> {
        value.str_char(index)
    }

    /// Indexed character-to-byte conversion, also accepting the end index.
    #[inline]
    pub fn string_offset(&self, value: HeapValue<'gc>, index: usize) -> Option<usize> {
        value.str_offset(index)
    }

    /// Read-only bytevector bytes. The reference borrows this access context,
    /// so it also excludes mutation and allocation through the context until
    /// its last use.
    #[inline(always)]
    pub fn bytevector_bytes(&self, value: HeapValue<'gc>) -> Option<&[u8]> {
        value.bv_bytes()
    }

    /// Mutable bytevector bytes. The slice borrows this access context
    /// exclusively, preventing aliasing reads, mutation, or allocation until
    /// its last use.
    #[inline(always)]
    pub fn bytevector_bytes_mut(&mut self, value: HeapValue<'gc>) -> Option<&mut [u8]> {
        value.is(Kind::Bytevector).then(|| unsafe { heap::bytes_mut(value.ptr()) })
    }

    #[inline(always)]
    pub(crate) fn register(&self, index: usize) -> HeapValue<'gc> {
        self.value(self.vm.regs[index])
    }

    #[inline(always)]
    pub(super) fn store(&mut self, index: usize, value: HeapValue<'gc>) {
        self.vm.regs[index] = value.value;
    }

    /// # Safety
    /// `p` is a fresh, uninitialised three-word allocation in this VM. It
    /// has not crossed a collecting boundary since allocation.
    #[inline(always)]
    pub(super) unsafe fn initialize_pair(&mut self, p: *mut u64, a: HeapValue<'gc>, b: HeapValue<'gc>) -> HeapValue<'gc> {
        unsafe {
            *p = header(Kind::Pair, 2, 0);
            set_field(p, 0, a.value);
            set_field(p, 1, b.value);
        }
        self.value(Value::ptr(p))
    }

    /// # Safety
    /// `p` is a fresh, uninitialised two-word allocation in this VM. It
    /// has not crossed a collecting boundary since allocation.
    #[inline(always)]
    pub(super) unsafe fn initialize_box(&mut self, p: *mut u64, value: HeapValue<'gc>) -> HeapValue<'gc> {
        unsafe {
            *p = header(Kind::Box, 1, 0);
            set_field(p, 0, value.value);
        }
        self.value(Value::ptr(p))
    }
}

impl<'gc> HeapValue<'gc> {
    /// Its object's address, in its world's cage.
    #[inline(always)]
    fn ptr(&self) -> *mut u64 {
        self.value.as_ptr_near(self.cage)
    }

    /// Whether it is an object of kind `k`, read in its world's cage.
    #[inline(always)]
    fn is(&self, k: Kind) -> bool {
        self.value.is_ptr() && unsafe { heap::kind_of(self.ptr()) } == k as u8
    }

    #[inline(always)]
    pub fn as_int(self) -> Option<i64> {
        self.value.is_int().then(|| self.value.as_int())
    }

    #[inline(always)]
    pub fn as_float(self) -> Option<f64> {
        self.value.is_float().then(|| self.value.as_float())
    }

    #[inline(always)]
    pub fn as_pair(self) -> Option<(Self, Self)> {
        self.is(Kind::Pair).then(|| unsafe {
            let p = self.ptr();
            (Self { value: field(p, 0), ..self }, Self { value: field(p, 1), ..self })
        })
    }

    #[inline(always)]
    pub fn as_box(self) -> Option<Self> {
        self.is(Kind::Box).then(|| unsafe { Self { value: field(self.ptr(), 0), ..self } })
    }

    #[inline(always)]
    fn str_bytes(self) -> Option<&'gc [u8]> {
        self.is(Kind::String).then(|| unsafe { heap::str_bytes(self.ptr()) })
    }

    #[inline(always)]
    fn str_len(self) -> Option<usize> {
        self.is(Kind::String).then(|| unsafe { heap::str_len(self.ptr()) })
    }

    #[inline]
    fn str_char(self, index: usize) -> Option<char> {
        self.is(Kind::String).then(|| unsafe { heap::str_ref(self.ptr(), index) }).flatten()
    }

    #[inline]
    fn str_offset(self, index: usize) -> Option<usize> {
        self.is(Kind::String).then(|| unsafe { heap::str_offset(self.ptr(), index) }).flatten()
    }

    #[inline(always)]
    fn bv_bytes(self) -> Option<&'gc [u8]> {
        self.is(Kind::Bytevector).then(|| unsafe { heap::str_bytes(self.ptr()) })
    }
}

/// Read-only scoped heap access for internal `&Vm` callers that cannot take
/// `&mut Vm`. Holding `&'gc Vm` excludes collection, allocation, and mutation
/// until this context and any slice borrowed from it end.
pub(crate) struct HeapRead<'gc> {
    vm: &'gc Vm,
    _brand: Brand<'gc>,
}

impl<'gc> HeapRead<'gc> {
    #[inline(always)]
    pub(crate) fn register(&self, index: usize) -> HeapValue<'gc> {
        self.value(self.vm.regs[index])
    }

    /// Wrap a raw value already known to be live in this VM's current scope.
    /// Crate-internal bridge for `&Vm` helpers that still accept `Value`.
    #[inline(always)]
    pub(crate) fn value(&self, value: Value) -> HeapValue<'gc> {
        HeapValue { value, cage: self.vm.heap.cage_base().cast(), brand: PhantomData }
    }

    #[inline]
    pub(crate) fn string_offset(&self, value: HeapValue<'gc>, index: usize) -> Option<usize> {
        value.str_offset(index)
    }

    #[inline(always)]
    pub(crate) fn into_string_bytes(self, value: HeapValue<'gc>) -> Option<&'gc [u8]> {
        value.str_bytes()
    }

    #[inline(always)]
    pub(crate) fn into_bytevector_bytes(self, value: HeapValue<'gc>) -> Option<&'gc [u8]> {
        value.bv_bytes()
    }
}

impl Vm {
    /// Read-only scoped heap access for internal `&Vm` callers.
    #[inline(always)]
    pub(crate) fn read_heap(&self) -> HeapRead<'_> {
        HeapRead { vm: self, _brand: PhantomData }
    }
}
