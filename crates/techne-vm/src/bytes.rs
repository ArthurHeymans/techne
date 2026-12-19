//! Bytevectors (R7RS 6.9): bytes in one heap object, a raw kind like
//! strings, so the collector never scans them. Literals (`#u8(...)`) are
//! immutable.

use crate::{
    builtins::{index_arg, int_arg, range_args, str_arg, type_error},
    heap::{self, Kind, is_kind},
    value::Value,
    vm::{Error, Vm},
};

type R = Result<Value, Error>;

fn arg(vm: &Vm, args: usize, i: usize) -> Value {
    vm.regs[args + i]
}

/// The bytes of bytevector `v`, borrowing the VM so nothing can collect
/// or mutate it: for natives, not the embedding API (`api::Bytes`).
pub(crate) fn bytes_arg<'a>(vm: &'a Vm, v: Value, who: &str) -> Result<&'a [u8], Error> {
    let heap = vm.read_heap();
    let val = heap.value(v);
    heap.into_bytevector_bytes(val).ok_or_else(|| type_error(who, "bytevector", v))
}

/// Ensure bytevector `v` can be changed: literals are refused.
fn check_mutable_bytevector(vm: &Vm, v: Value, who: &str) -> Result<(), Error> {
    bytes_arg(vm, v, who)?;
    let p = v.as_ptr();
    if unsafe { *p } & heap::IMMUTABLE != 0 {
        return Err(Error::new(format!("{who}: bytevector literals cannot be changed")));
    }
    Ok(())
}

pub fn byte_arg(v: Value, who: &str) -> Result<u8, Error> {
    match int_arg(v, who) {
        Ok(b @ 0..=255) if v.is_int() => Ok(b as u8),
        _ => Err(type_error(who, "byte (an exact integer from 0 to 255)", v)),
    }
}

/// The bytes of bytevector argument 0 in the optional range at 1.
fn byte_range<'a>(vm: &'a Vm, args: usize, n: usize, who: &str) -> Result<&'a [u8], Error> {
    let bytes = bytes_arg(vm, arg(vm, args, 0), who)?;
    let (a, b) = range_args(vm, args, n, 1, bytes.len(), who)?;
    Ok(&bytes[a..b])
}

/// Admit a copy of the range `byte_range` gives, with the bytes gathered
/// first.
fn admit_copy(vm: &mut Vm, args: usize, n: usize, who: &str) -> Result<(), Error> {
    let len = byte_range(vm, args, n, who)?.len();
    vm.admit_items(len, 2, 64)
}

fn make_bytevector(vm: &mut Vm, args: usize, n: usize) -> R {
    let len = index_arg(arg(vm, args, 0), "make-bytevector")?;
    let fill = if n > 1 { byte_arg(arg(vm, args, 1), "make-bytevector")? } else { 0 };
    // The bytes, then the bytevector made of them.
    vm.admit_items(len, 2, 64)?;
    Ok(vm.make_bytevector_raw(&vec![fill; len]))
}

fn bytevector(vm: &mut Vm, args: usize, n: usize) -> R {
    let bytes = (0..n).map(|i| byte_arg(arg(vm, args, i), "bytevector")).collect::<Result<Vec<_>, _>>()?;
    Ok(vm.make_bytevector_raw(&bytes))
}

fn u8_ref(vm: &mut Vm, args: usize, _: usize) -> R {
    let (v, k) = (arg(vm, args, 0), arg(vm, args, 1));
    let bytes = bytes_arg(vm, v, "bytevector-u8-ref")?;
    let i = index_arg(k, "bytevector-u8-ref")?;
    bytes.get(i).map(|&b| Value::int_unchecked(b as i64)).ok_or_else(|| crate::builtins::index_error("bytevector-u8-ref", v, k))
}

fn u8_set(vm: &mut Vm, args: usize, _: usize) -> R {
    let (v, k) = (arg(vm, args, 0), arg(vm, args, 1));
    let i = index_arg(k, "bytevector-u8-set!")?;
    let b = byte_arg(arg(vm, args, 2), "bytevector-u8-set!")?;
    check_mutable_bytevector(vm, v, "bytevector-u8-set!")?;
    let written = vm.heap_access(|mut heap| {
        let bytes = heap.bytevector_bytes_mut(heap.register(args)).expect("checked bytevector");
        match bytes.get_mut(i) {
            Some(slot) => {
                *slot = b;
                true
            }
            None => false,
        }
    });
    if written { Ok(Value::VOID) } else { Err(crate::builtins::index_error("bytevector-u8-set!", v, k)) }
}

/// `(bytevector-copy! to at from [start end])`, overlapping ranges included.
fn copy_into(vm: &mut Vm, args: usize, n: usize) -> R {
    let to = arg(vm, args, 0);
    check_mutable_bytevector(vm, to, "bytevector-copy!")?;
    let at = index_arg(arg(vm, args, 1), "bytevector-copy!")?;
    let from = bytes_arg(vm, arg(vm, args, 2), "bytevector-copy!")?;
    let (a, b) = range_args(vm, args, n, 3, from.len(), "bytevector-copy!")?;
    let len = unsafe { heap::bytes_len(to.as_ptr()) };
    if at + (b - a) > len {
        return Err(Error::new("bytevector-copy!: not enough room in the target"));
    }
    // `from` and `to` may be the same object: copy through raw pointers.
    unsafe { std::ptr::copy(from.as_ptr().add(a), heap::bytes_at(to.as_ptr(), 8 + at, b - a), b - a) };
    Ok(Value::VOID)
}

fn append(vm: &mut Vm, args: usize, n: usize) -> R {
    let total = (0..n).map(|i| bytes_arg(vm, arg(vm, args, i), "bytevector-append").map(<[u8]>::len)).sum::<Result<usize, _>>()?;
    vm.admit_items(total, 2, 64)?;
    let mut out = Vec::with_capacity(total);
    for i in 0..n {
        out.extend_from_slice(bytes_arg(vm, arg(vm, args, i), "bytevector-append")?);
    }
    Ok(vm.make_bytevector_raw(&out))
}

/// `utf8->string`: invalid UTF-8 is an error, naming where it starts.
fn utf8_to_string(vm: &mut Vm, args: usize, n: usize) -> R {
    admit_copy(vm, args, n, "utf8->string")?;
    let bytes = byte_range(vm, args, n, "utf8->string")?;
    match std::str::from_utf8(bytes) {
        Ok(s) => {
            let s = s.to_owned();
            Ok(vm.make_string_raw(&s))
        }
        Err(e) => Err(Error::new(format!("utf8->string: invalid UTF-8 at byte {}", e.valid_up_to()))),
    }
}

/// `string->utf8`: the range is in characters.
fn string_to_utf8(vm: &mut Vm, args: usize, n: usize) -> R {
    vm.admit_items(str_arg(vm, arg(vm, args, 0), "string->utf8")?.len(), 2, 64)?;
    let s = str_arg(vm, arg(vm, args, 0), "string->utf8")?;
    let len = s.chars().count();
    let (a, b) = range_args(vm, args, n, 1, len, "string->utf8")?;
    let offset = |k: usize| s.char_indices().nth(k).map_or(s.len(), |(i, _)| i);
    let bytes = s.as_bytes()[offset(a)..offset(b)].to_vec();
    Ok(vm.make_bytevector_raw(&bytes))
}

// Bulk octet conversions are a VM mechanism, not MIME policy. Real-mail
// profiling after Scheme batching found per-byte conversion consumed most
// parsing time; callers must not need one VM/native call per wire byte.
fn latin1_to_string(vm: &mut Vm, args: usize, n: usize) -> R {
    let len = byte_range(vm, args, n, "latin1->string")?.len();
    // UTF-8 expansion, temporary output and indexed VM string, conservatively.
    vm.admit_items(len, 5, 64)?;
    let bytes = byte_range(vm, args, n, "latin1->string")?;
    let text: String = if bytes.is_ascii() {
        std::str::from_utf8(bytes).expect("ASCII is UTF-8").to_owned()
    } else {
        bytes.iter().map(|&b| char::from(b)).collect()
    };
    Ok(vm.make_string_raw(&text))
}

fn string_to_latin1(vm: &mut Vm, args: usize, n: usize) -> R {
    // Fallible collection can retain spare Vec capacity as well as the VM copy.
    vm.admit_items(str_arg(vm, arg(vm, args, 0), "string->latin1")?.len(), 3, 64)?;
    let len = vm.heap_access(|heap| heap.string_length(heap.register(args))).expect("checked string");
    let (start, end) = range_args(vm, args, n, 1, len, "string->latin1")?;
    let bytes = vm.heap_access(|heap| {
        let value = heap.register(args);
        let from = heap.string_offset(value, start).expect("checked character range");
        let to = heap.string_offset(value, end).expect("checked character range");
        let text = &heap.as_str(value).expect("checked string")[from..to];
        if text.is_ascii() {
            Ok(text.as_bytes().to_vec())
        } else {
            text.chars()
                .map(|c| u8::try_from(u32::from(c)).map_err(|_| Error::new("string->latin1: character outside Latin-1")))
                .collect::<Result<Vec<_>, _>>()
        }
    })?;
    Ok(vm.make_bytevector_raw(&bytes))
}

pub fn install(vm: &mut Vm) {
    crate::natives! { vm;
        /// Return #t if OBJ is a bytevector.
        "(bytevector? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(is_kind(arg(vm, a, 0), Kind::Bytevector)));
        /// Return a new bytevector of K bytes, each BYTE.
        "(make-bytevector k [byte])" => make_bytevector;
        /// Return a new bytevector of BYTES.
        "(bytevector . bytes)" => bytevector;
        /// Return the number of bytes of BYTEVECTOR.
        "(bytevector-length bytevector)" => |vm: &mut Vm, a, _| Ok(Value::int_unchecked(bytes_arg(vm, arg(vm, a, 0), "bytevector-length")?.len() as i64));
        /// Return byte K of BYTEVECTOR, counting from 0.
        "(bytevector-u8-ref bytevector k)" => u8_ref;
        /// Store BYTE as byte K of BYTEVECTOR.
        "(bytevector-u8-set! bytevector k byte)" => u8_set;
        /// Return a new bytevector of the bytes of BYTEVECTOR from START to END.
        "(bytevector-copy bytevector [start] [end])" => |vm: &mut Vm, a, n| { admit_copy(vm, a, n, "bytevector-copy")?; let b = byte_range(vm, a, n, "bytevector-copy")?.to_vec(); Ok(vm.make_bytevector_raw(&b)) };
        /// Copy the bytes of FROM from START to END into TO at AT.
        "(bytevector-copy! to at from [start] [end])" => copy_into;
        /// Return a new bytevector of the bytes of BYTEVECTORS in order.
        "(bytevector-append . bytevectors)" => append;
        /// Return the string BYTEVECTOR encodes in UTF-8, from START to END.
        "(utf8->string bytevector [start] [end])" => utf8_to_string;
        /// Return the UTF-8 encoding of STRING from START to END.
        "(string->utf8 string [start] [end])" => string_to_utf8;
        /// Return the Latin-1 decoding of BYTEVECTOR from byte START to END, preserving every octet.
        "(latin1->string bytevector [start] [end])" => latin1_to_string;
        /// Encode characters START to END of STRING as Latin-1; reject characters above U+00FF.
        "(string->latin1 string [start] [end])" => string_to_latin1;
    }
}
