//! Ports (R7RS 6.13): textual string, file and standard ports, and binary
//! bytevector and file ports.
//!
//! A textual input port is text read so far and, for files and stdin, where
//! more comes from, a line at a time. `read` takes a datum from the text and
//! asks for more lines while the datum is incomplete, so a datum may span
//! lines of a file or of stdin. A binary input port is likewise bytes read
//! so far and where more come from, a block at a time. A read that fails is
//! an error (a `file-error?`), never the end of the input.

use std::{
    any::Any,
    cell::RefCell,
    fs::File,
    io::{BufRead, BufReader, BufWriter, Read, Stdout, Write},
    rc::Rc,
};

use crate::{
    api::Foreign,
    builtins::{Sharing, index_arg, range_args, type_error},
    bytes::{byte_arg, bytes_arg},
    heap::{self, Kind, bytes_mut, is_kind, str_bytes},
    reader,
    value::Value,
    vm::{Capability, Error, ErrorKind, Grants, Vm, held::SMALL},
};

type R = Result<Value, Error>;

/// Where a world's standard output and error go: the process's, or a
/// capture its host reads (`Vm::capture_output`).
pub(crate) enum Standard {
    /// Output buffered, error not (flushing output first).
    Process(BufWriter<Stdout>),
    Captured(Output),
}

/// What a world wrote to its standard output and error, in the order it
/// wrote it, while they were captured (`Vm::capture_output`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Output {
    pub text: String,
    /// Whether some was cut off, past the capture's limit.
    pub truncated: bool,
    limit: usize,
}

impl Standard {
    pub(crate) fn process() -> Standard {
        Standard::Process(BufWriter::with_capacity(1 << 16, std::io::stdout()))
    }

    fn write(&mut self, s: &str, error: bool) -> std::io::Result<()> {
        match self {
            Standard::Process(out) if error => {
                let _ = out.flush();
                std::io::stderr().write_all(s.as_bytes())
            }
            Standard::Process(out) => out.write_all(s.as_bytes()),
            Standard::Captured(o) => {
                let kept = o.kept(s);
                o.text.push_str(&s[..kept]);
                o.truncated |= kept < s.len();
                Ok(())
            }
        }
    }

    /// The bytes of `s` a capture would keep, and those it holds: none if
    /// standard output and error are the process's.
    fn growth(&self, s: &str) -> Option<(usize, usize)> {
        let Standard::Captured(o) = self else { return None };
        Some((o.kept(s), o.text.len()))
    }

    /// Write `s` to standard error, as the error port does.
    pub(crate) fn write_error(&mut self, s: &str) {
        let _ = self.write(s, true);
    }

    pub(crate) fn flush(&mut self) {
        if let Standard::Process(out) = self {
            let _ = out.flush();
        }
    }

    /// Capture from now on, at most `limit` bytes until taken.
    pub(crate) fn capture(&mut self, limit: usize) {
        self.flush();
        *self = Standard::Captured(Output { limit, ..Output::default() });
    }

    /// What was captured since it was last taken; capturing goes on.
    pub(crate) fn take(&mut self) -> Option<Output> {
        let Standard::Captured(o) = self else { return None };
        let limit = o.limit;
        Some(std::mem::replace(o, Output { limit, ..Output::default() }))
    }
}

impl Output {
    /// How much of `s` fits: none once output was cut short, so that what
    /// is kept is a prefix of what was written; else what is left of the
    /// limit, cut at a character's boundary.
    fn kept(&self, s: &str) -> usize {
        if self.truncated {
            return 0;
        }
        s.floor_char_boundary(self.limit - self.text.len())
    }
}

pub enum Port {
    StringOut(String),
    /// Output handed to a Rust function as it is written.
    Sink(Box<dyn FnMut(&str)>),
    FileOut(BufWriter<File>),
    /// The VM's standard output.
    Stdout,
    Stderr,
    In {
        text: String,
        pos: usize,
        /// Where more text comes from: a file or stdin.
        source: Option<Box<dyn BufRead>>,
        /// The world's standard input: the process's, or with no source
        /// in a world without the console.
        console: bool,
        /// `#!fold-case` was read: it holds for the rest of the port.
        fold_case: bool,
        /// A line just read ended in a return, the last text there was: a
        /// linefeed next is of its end.
        after_return: bool,
    },
    /// Binary input: bytes read so far and where more come from.
    BytesIn {
        bytes: Vec<u8>,
        pos: usize,
        source: Option<Box<dyn Read>>,
    },
    BytesOut(Vec<u8>),
    BinaryFileOut(BufWriter<File>),
    Closed {
        input: bool,
        binary: bool,
    },
}

/// How much a binary input port reads from its source at a time.
const BLOCK: usize = 1 << 16;

fn io_error(e: std::io::Error) -> Error {
    Error::new(e.to_string()).with_kind(ErrorKind::File)
}

impl Port {
    fn is_input(&self) -> bool {
        matches!(self, Port::In { .. } | Port::BytesIn { .. } | Port::Closed { input: true, .. })
    }

    fn is_binary(&self) -> bool {
        matches!(self, Port::BytesIn { .. } | Port::BytesOut(_) | Port::BinaryFileOut(_) | Port::Closed { binary: true, .. })
    }

    /// The unread bytes of a binary input port, reading another block from
    /// its source when none are left; empty at its end.
    fn available_bytes(&mut self) -> Result<&[u8], Error> {
        let Port::BytesIn { bytes, pos, source } = self else { return Err(Error::new("not an open binary input port")) };
        if *pos == bytes.len()
            && let Some(source) = source
        {
            bytes.clear();
            *pos = 0;
            bytes.resize(BLOCK, 0);
            let n = loop {
                match source.read(bytes) {
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
                    r => break r,
                }
            };
            bytes.truncate(*n.as_ref().unwrap_or(&0));
            n.map_err(io_error)?;
        }
        Ok(&bytes[*pos..])
    }

    /// Reads another line from the source into the text; false at its end.
    /// It ends in a linefeed or a return, without waiting for more after
    /// that, from a pipe or a terminal.
    /// The text holds no more than `room` bytes: a longer line (or one that
    /// never ends, from a device) is refused.
    fn refill(&mut self, room: usize) -> Result<bool, Error> {
        let Port::In { text, pos, source: Some(source), .. } = self else { return Ok(false) };
        if *pos == text.len() {
            text.clear();
            *pos = 0;
        }
        let failed = |e: std::io::Error| Error::new(format!("read: {e}")).with_kind(ErrorKind::File);
        let left = room.saturating_sub(text.len());
        let mut line = Vec::new();
        loop {
            let read = match source.fill_buf() {
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                read => read.map_err(failed)?,
            };
            let read = &read[..read.len().min(left + 1 - line.len())];
            let end = memchr::memchr2(b'\n', b'\r', read).map(|i| i + 1 + usize::from(read[i..].starts_with(b"\r\n")));
            let n = end.unwrap_or(read.len());
            line.extend_from_slice(&read[..n]);
            source.consume(n);
            if end.is_some() || n == 0 || line.len() > left {
                break;
            }
        }
        if line.len() > left {
            return Err(Error::new(format!("out of memory: input of more than {} MB", room >> 20)));
        }
        let line = std::str::from_utf8(&line)
            .map_err(|_| failed(std::io::Error::new(std::io::ErrorKind::InvalidData, "stream did not contain valid UTF-8")))?;
        text.push_str(line);
        Ok(!line.is_empty())
    }

    /// Bytes of an output port's buffer.
    fn buffered(&self) -> usize {
        match self {
            Port::StringOut(s) => s.len(),
            Port::BytesOut(b) => b.len(),
            _ => 0,
        }
    }

    /// The unread text, with at least one character unless at the end:
    /// another line once the text is read, within `room`.
    fn available(&mut self, room: usize) -> Result<&str, Error> {
        loop {
            match self {
                Port::In { text, pos, after_return, .. } if *pos < text.len() => {
                    if !std::mem::take(after_return) || !text[*pos..].starts_with('\n') {
                        break;
                    }
                    *pos += 1;
                }
                Port::In { .. } => {
                    if !self.refill(room)? {
                        break;
                    }
                }
                _ => return Err(Error::new("not an open input port")),
            }
        }
        let Port::In { text, pos, .. } = self else { unreachable!() };
        Ok(&text[*pos..])
    }

    fn advance(&mut self, n: usize) {
        if let Port::In { pos, .. } | Port::BytesIn { pos, .. } = self {
            *pos += n;
        }
    }

    /// Whether `#!fold-case` holds from here.
    fn set_fold_case(&mut self, folds: bool) {
        if let Port::In { fold_case, .. } = self {
            *fold_case = folds;
        }
    }

    fn write_bytes(&mut self, b: &[u8]) -> Result<(), Error> {
        match self {
            Port::BytesOut(out) => out.extend_from_slice(b),
            Port::BinaryFileOut(w) => w.write_all(b).map_err(io_error)?,
            _ => return Err(Error::new("not an open binary output port")),
        }
        Ok(())
    }

    fn write(&mut self, standard: &mut Standard, s: &str) -> Result<(), Error> {
        let io = |e: std::io::Error| Error::new(e.to_string()).with_kind(ErrorKind::File);
        match self {
            Port::StringOut(out) => out.push_str(s),
            Port::Sink(f) => f(s),
            Port::FileOut(w) => w.write_all(s.as_bytes()).map_err(io)?,
            Port::Stdout => standard.write(s, false).map_err(io)?,
            Port::Stderr => standard.write(s, true).map_err(io)?,
            _ => return Err(Error::new("not an open output port")),
        }
        Ok(())
    }
}

type PortRef = Foreign<RefCell<Port>>;

fn port_arg(vm: &mut Vm, v: Value) -> Result<PortRef, Error> {
    vm.get_raw::<PortRef>(v).map_err(|_| type_error("port operation", "port", v))
}

/// For a world started from a template (`Vm::instantiate`): its own
/// standard port in place of the template's `port`, or `None` for any
/// other port (a template holds only the standard ports). The standard
/// input port is the one input port a template can hold: nothing read
/// yet, a source.
pub(crate) fn standard_port_for_world(port: &Rc<dyn Any>, grants: Grants) -> Option<Rc<dyn Any>> {
    let port = port.downcast_ref::<RefCell<Port>>()?.try_borrow().ok()?;
    let fresh = match &*port {
        Port::Stdout => Port::Stdout,
        Port::Stderr => Port::Stderr,
        Port::In { text, pos: 0, console: true, .. } if text.is_empty() => console_port(grants),
        _ => return None,
    };
    Some(Rc::new(RefCell::new(fresh)))
}

/// A world's standard input: the process's with the console, else empty.
fn console_port(grants: Grants) -> Port {
    let source: Option<Box<dyn BufRead>> = grants.has(Capability::Console).then(|| Box::new(BufReader::new(std::io::stdin())) as _);
    Port::In { text: String::new(), pos: 0, source, console: true, fold_case: false, after_return: false }
}

fn make_port(vm: &mut Vm, p: Port) -> R {
    vm.convert_raw(Foreign::new(RefCell::new(p)))
}

/// Room for what an input port and a native reading it gather: what is
/// left, or what is small.
fn input_room(vm: &Vm) -> usize {
    vm.room().max(SMALL)
}

/// An output port that passes what is written to `f` (e.g. to stream a
/// REPL's output to its client).
pub fn make_output_port(vm: &mut Vm, f: impl FnMut(&str) + 'static) -> Result<Value, Error> {
    make_port(vm, Port::Sink(Box::new(f)))
}

/// Task-local keys of the `current-output-port` and `current-input-port`
/// parameters.
pub const OUTPUT_PORT_KEY: i64 = -1;
pub const INPUT_PORT_KEY: i64 = -2;

/// The port a parameterized standard port is set to, if any.
fn parameterized(vm: &Vm, key: i64) -> Option<Value> {
    vm.locals.get(&key).map(|r| r.get()).filter(|v| v.is_truthy())
}

/// Admit growing an in-memory port's buffer by `more` bytes. With the
/// counting allocator what the buffer already holds is counted in what
/// the world holds, so only the growth is admitted; without it the
/// buffer (a Rust allocation) is invisible there, so the buffered total
/// is admitted instead — each write re-admits what is already held,
/// which keeps this one buffer under the limit in both configurations,
/// at some double-counting in neither (growth-only where counting,
/// total-only where not; see `alloc`'s tiers). Without counting this
/// is per-buffer only: it does not aggregate across live ports.
fn admit_buffered(vm: &mut Vm, port: &PortRef, more: usize) -> Result<(), Error> {
    let buffered = {
        let port = port.borrow();
        if !matches!(*port, Port::StringOut(_) | Port::BytesOut(_)) {
            return Ok(());
        }
        port.buffered()
    };
    let size = if cfg!(feature = "counting-allocator") { more } else { buffered.saturating_add(more) };
    vm.admit(size)
}

/// Admit what a capture of standard output and error keeps of `text`
/// (`Vm::capture_output`), as `admit_buffered` admits an in-memory
/// port's growth.
pub(crate) fn admit_standard(vm: &mut Vm, text: &str) -> Result<(), Error> {
    let Some((kept, held)) = vm.out.growth(text) else { return Ok(()) };
    vm.admit(if cfg!(feature = "counting-allocator") { kept } else { held.saturating_add(kept) })
}

/// Write text to `port` (a port value) or to the current output.
pub fn write_out(vm: &mut Vm, port: Option<Value>, text: &str) -> Result<(), Error> {
    match port.or_else(|| parameterized(vm, OUTPUT_PORT_KEY)) {
        None => {
            admit_standard(vm, text)?;
            let _ = vm.out.write(text, false);
            Ok(())
        }
        Some(p) => {
            let port = port_arg(vm, p)?;
            if matches!(*port.borrow(), Port::Stdout | Port::Stderr) {
                admit_standard(vm, text)?;
            }
            admit_buffered(vm, &port, text.len())?;
            port.borrow_mut().write(&mut vm.out, text)
        }
    }
}

/// `display` or `write` of the value in register `reg` and the port in register
/// `port`, which a collection updates.
pub(crate) fn display_args(vm: &mut Vm, reg: usize, port: Option<usize>, write: bool, newline: bool) -> Result<(), Error> {
    write_shared(vm, |vm| vm.regs[reg], |vm| port.map(|p| vm.regs[p]), write, newline, Sharing::Cycles)
}

fn write_shared(
    vm: &mut Vm,
    value: impl Fn(&Vm) -> Value,
    port: impl Fn(&Vm) -> Option<Value>,
    write: bool,
    newline: bool,
    sharing: Sharing,
) -> Result<(), Error> {
    let mut s = vm.printed(value, write, sharing)?;
    if newline {
        s.push('\n');
    }
    let port = port(vm);
    write_out(vm, port, &s)
}

/// The input port argument `i`, else the current input port.
fn input_port(vm: &mut Vm, args: usize, n: usize, i: usize) -> Result<PortRef, Error> {
    let v = if n > i {
        vm.regs[args + i]
    } else {
        match parameterized(vm, INPUT_PORT_KEY) {
            Some(p) => p,
            None => vm.global_value_raw("%stdin")?,
        }
    };
    port_arg(vm, v)
}

fn arg(vm: &Vm, args: usize, i: usize) -> Value {
    vm.regs[args + i]
}

fn string(v: Value, who: &str) -> Result<String, Error> {
    if is_kind(v, Kind::String) {
        Ok(String::from_utf8_lossy(unsafe { str_bytes(v.as_ptr()) }).into_owned())
    } else {
        Err(type_error(who, "string", v))
    }
}

fn read_line(vm: &mut Vm, args: usize, n: usize) -> R {
    // The port's text, the line gathered, and the string made of it.
    let room = input_room(vm) / 3;
    let p = input_port(vm, args, n, 0)?;
    let line = {
        let mut port = p.borrow_mut();
        let mut line = String::new();
        loop {
            let rest = port.available(room)?;
            if rest.is_empty() {
                break (!line.is_empty()).then_some(line);
            }
            // A line ends in a linefeed, a return, or both.
            match memchr::memchr2(b'\n', b'\r', rest.as_bytes()) {
                Some(i) => {
                    line.push_str(&rest[..i]);
                    let end = if rest[i..].starts_with("\r\n") { 2 } else { 1 };
                    let last = i + end == rest.len() && rest.ends_with('\r');
                    port.advance(i + end);
                    if let Port::In { after_return, .. } = &mut *port {
                        *after_return = last;
                    }
                    break Some(line);
                }
                None => {
                    let k = rest.len();
                    line.push_str(rest);
                    port.advance(k);
                }
            }
            if line.len() > room {
                return Err(vm.refusal(line.len()));
            }
        }
    };
    Ok(line.map_or(Value::EOF, |line| vm.make_string_raw(&line)))
}

fn read_char(vm: &mut Vm, args: usize, n: usize, consume: bool) -> R {
    let room = input_room(vm);
    let p = input_port(vm, args, n, 0)?;
    let c = {
        let mut port = p.borrow_mut();
        let c = port.available(room)?.chars().next();
        if consume && let Some(c) = c {
            port.advance(c.len_utf8());
        }
        c
    };
    Ok(c.map_or(Value::EOF, Value::char))
}

fn read_string(vm: &mut Vm, args: usize, n: usize) -> R {
    let k = crate::num::integer(arg(vm, args, 0), "read-string")?.max(0) as usize;
    // The port's text, the characters gathered, and the string.
    let room = input_room(vm) / 3;
    let p = input_port(vm, args, n, 1)?;
    let out = {
        let mut port = p.borrow_mut();
        let mut out = String::new();
        let mut count = 0;
        while count < k {
            let rest = port.available(room)?;
            let Some(c) = rest.chars().next() else { break };
            out.push(c);
            port.advance(c.len_utf8());
            count += 1;
            if out.len() > room {
                return Err(vm.refusal(out.len()));
            }
        }
        (count > 0 || k == 0).then_some(out)
    };
    Ok(out.map_or(Value::EOF, |out| vm.make_string_raw(&out)))
}

/// Everything left in the port.
fn read_all(vm: &mut Vm, args: usize, n: usize) -> R {
    // The text, a copy of it and the string.
    let room = input_room(vm) / 3;
    let p = input_port(vm, args, n, 0)?;
    let rest = {
        let mut port = p.borrow_mut();
        while port.refill(room)? {}
        let rest = port.available(room)?.to_owned();
        port.advance(rest.len());
        rest
    };
    Ok(vm.make_string_raw(&rest))
}

fn read_datum(vm: &mut Vm, args: usize, n: usize) -> R {
    let room = input_room(vm);
    let p = input_port(vm, args, n, 0)?;
    // What the text reads as may take far more than it.
    let meter = crate::vm::meter::Meter::new(vm);
    let datum = {
        let mut port = p.borrow_mut();
        let fold_case = matches!(*port, Port::In { fold_case: true, .. });
        loop {
            let rest = port.available(room)?;
            // Read again from here with more text, it folds as it did.
            let mut folds = fold_case;
            let read = reader::read_next_metered(rest, &mut folds, Some(&meter));
            match read {
                Ok(None) if port.refill(room)? => {}
                Ok(None) => {
                    let k = port.available(room)?.len();
                    port.advance(k);
                    port.set_fold_case(folds);
                    break None;
                }
                Ok(Some((datum, used))) => {
                    port.advance(used);
                    port.set_fold_case(folds);
                    break Some(datum);
                }
                Err(e) if e.starts_with(reader::INCOMPLETE) && port.refill(room)? => {}
                Err(e) => {
                    drop(port);
                    return Err(meter.error(vm).unwrap_or_else(|| Error::new(format!("read: {e}")).with_kind(ErrorKind::Read)));
                }
            }
        }
    };
    Ok(match datum {
        None => Value::EOF,
        Some(d) => vm.datum(&d),
    })
}

fn char_ready(vm: &mut Vm, args: usize, n: usize) -> R {
    let p = input_port(vm, args, n, 0)?;
    let port = p.borrow();
    Ok(Value::bool(match &*port {
        Port::In { text, pos, source, .. } => *pos < text.len() || source.is_none(),
        _ => return Err(Error::new("char-ready?: not an open input port")),
    }))
}

fn get_output_string(vm: &mut Vm, args: usize, _: usize) -> R {
    let p = port_arg(vm, arg(vm, args, 0))?;
    // A copy of the text, and the string.
    let len = p.borrow().buffered();
    vm.admit_items(len, 2, 64)?;
    let text = match &*p.borrow() {
        Port::StringOut(s) => s.clone(),
        _ => return Err(Error::new("get-output-string: not a string output port")),
    };
    Ok(vm.make_string_raw(&text))
}

fn get_output_bytevector(vm: &mut Vm, args: usize, _: usize) -> R {
    let p = port_arg(vm, arg(vm, args, 0))?;
    let len = p.borrow().buffered();
    vm.admit_items(len, 2, 64)?;
    let bytes = match &*p.borrow() {
        Port::BytesOut(b) => b.clone(),
        _ => return Err(Error::new("get-output-bytevector: not a bytevector output port")),
    };
    Ok(vm.make_bytevector_raw(&bytes))
}

/// The binary input port argument `i`, else the current input port.
fn binary_input(vm: &mut Vm, args: usize, n: usize, i: usize) -> Result<PortRef, Error> {
    input_port(vm, args, n, i)
}

/// The output port argument `i`, else the current output port.
fn output_port(vm: &mut Vm, args: usize, n: usize, i: usize) -> Result<PortRef, Error> {
    let v = if n > i {
        arg(vm, args, i)
    } else {
        match parameterized(vm, OUTPUT_PORT_KEY) {
            Some(p) => p,
            None => return Err(Error::new("the standard output is not a binary port")),
        }
    };
    port_arg(vm, v)
}

fn read_u8(vm: &mut Vm, args: usize, n: usize, consume: bool) -> R {
    let p = binary_input(vm, args, n, 0)?;
    let mut port = p.borrow_mut();
    let b = port.available_bytes()?.first().copied();
    if consume && b.is_some() {
        port.advance(1);
    }
    Ok(b.map_or(Value::EOF, |b| Value::int_unchecked(b as i64)))
}

/// Reads up to `k` bytes, fewer only at the end of the input; refused past
/// `room`.
fn read_up_to(port: &mut Port, k: usize, room: usize) -> Result<Vec<u8>, Error> {
    let mut out = Vec::new();
    while out.len() < k {
        let rest = port.available_bytes()?;
        if rest.is_empty() {
            break;
        }
        let take = rest.len().min(k - out.len());
        // Checked before copying, the last part too.
        if out.len() + take > room {
            return Err(Error::new(format!("out of memory: input of more than {} MB", room >> 20)));
        }
        out.extend_from_slice(&rest[..take]);
        port.advance(take);
    }
    Ok(out)
}

fn read_bytevector(vm: &mut Vm, args: usize, n: usize) -> R {
    let k = index_arg(arg(vm, args, 0), "read-bytevector")?;
    // The bytes, and the bytevector.
    let room = input_room(vm) / 2;
    let p = binary_input(vm, args, n, 1)?;
    let bytes = read_up_to(&mut p.borrow_mut(), k, room)?;
    Ok(if bytes.is_empty() && k > 0 { Value::EOF } else { vm.make_bytevector_raw(&bytes) })
}

/// `(read-bytevector! bv [port start end])`: the number of bytes read.
fn read_bytevector_into(vm: &mut Vm, args: usize, n: usize) -> R {
    let v = arg(vm, args, 0);
    let len = bytes_arg(vm, v, "read-bytevector!")?.len();
    if unsafe { *v.as_ptr() } & heap::IMMUTABLE != 0 {
        return Err(Error::new("read-bytevector!: bytevector literals cannot be changed"));
    }
    let (a, b) = range_args(vm, args, n, 2, len, "read-bytevector!")?;
    let p = binary_input(vm, args, n, 1)?;
    // Up to the bytevector's length, which is held already.
    let bytes = read_up_to(&mut p.borrow_mut(), b - a, usize::MAX)?;
    if bytes.is_empty() && b > a {
        return Ok(Value::EOF);
    }
    // Reading allocates nothing, so `v` has not moved.
    unsafe { bytes_mut(v.as_ptr())[a..a + bytes.len()].copy_from_slice(&bytes) };
    Ok(Value::int_unchecked(bytes.len() as i64))
}

fn u8_ready(vm: &mut Vm, args: usize, n: usize) -> R {
    let p = binary_input(vm, args, n, 0)?;
    let port = p.borrow();
    Ok(Value::bool(match &*port {
        Port::BytesIn { bytes, pos, source } => *pos < bytes.len() || source.is_none(),
        _ => return Err(Error::new("u8-ready?: not an open binary input port")),
    }))
}

fn write_u8(vm: &mut Vm, args: usize, n: usize) -> R {
    let b = byte_arg(arg(vm, args, 0), "write-u8")?;
    let p = output_port(vm, args, n, 1)?;
    write_bytes(vm, &p, &[b])
}

/// `(write-bytevector bv [port start end])`.
fn write_bytevector(vm: &mut Vm, args: usize, n: usize) -> R {
    let bytes = bytes_arg(vm, arg(vm, args, 0), "write-bytevector")?;
    let (a, b) = range_args(vm, args, n, 2, bytes.len(), "write-bytevector")?;
    vm.admit_items(b - a, 1, 0)?;
    let bytes = bytes_arg(vm, arg(vm, args, 0), "write-bytevector")?[a..b].to_vec();
    let p = output_port(vm, args, n, 1)?;
    write_bytes(vm, &p, &bytes)
}

fn write_bytes(vm: &mut Vm, p: &PortRef, bytes: &[u8]) -> R {
    admit_buffered(vm, p, bytes.len())?;
    p.borrow_mut().write_bytes(bytes).map(|()| Value::VOID)
}

fn close_port(vm: &mut Vm, args: usize, _: usize) -> R {
    let p = port_arg(vm, arg(vm, args, 0))?;
    let mut port = p.borrow_mut();
    if let Port::FileOut(w) | Port::BinaryFileOut(w) = &mut *port {
        w.flush().map_err(io_error)?;
    }
    if !matches!(*port, Port::Stdout | Port::Stderr) {
        let (input, binary) = (port.is_input(), port.is_binary());
        *port = Port::Closed { input, binary };
    }
    drop(port);
    Ok(Value::VOID)
}

fn port_test(vm: &mut Vm, args: usize, test: fn(&Port) -> bool) -> R {
    let v = arg(vm, args, 0);
    Ok(Value::bool(vm.get_raw::<PortRef>(v).is_ok_and(|p| test(&p.borrow()))))
}

fn write_string(vm: &mut Vm, args: usize, n: usize) -> R {
    // A copy of the string, and the part written.
    vm.admit_items(crate::builtins::string_arg(vm, arg(vm, args, 0), "write-string")?.len(), 2, 0)?;
    let s = string(arg(vm, args, 0), "write-string")?;
    let len = s.chars().count();
    let bound = |vm: &Vm, i: usize, default: usize| -> Result<usize, Error> {
        if n > i { Ok(crate::num::integer(arg(vm, args, i), "write-string")?.clamp(0, len as i64) as usize) } else { Ok(default) }
    };
    let (start, end) = (bound(vm, 2, 0)?, bound(vm, 3, len)?);
    let part: String = s.chars().skip(start).take(end.saturating_sub(start)).collect();
    let p = (n > 1).then(|| arg(vm, args, 1));
    write_out(vm, p, &part)?;
    Ok(Value::VOID)
}

/// Flushes the port argument, or the current output port.
fn flush(vm: &mut Vm, args: usize, n: usize) -> R {
    vm.flush();
    let port = if n > 0 { Some(arg(vm, args, 0)) } else { parameterized(vm, OUTPUT_PORT_KEY) };
    if let Some(p) = port {
        let p = port_arg(vm, p)?;
        if let Port::FileOut(w) | Port::BinaryFileOut(w) = &mut *p.borrow_mut() {
            w.flush().map_err(io_error)?;
        }
    }
    Ok(Value::VOID)
}

fn file_error(path: &str, e: std::io::Error) -> Error {
    Error::new(format!("{path}: {e}")).with_kind(ErrorKind::File)
}

/// That the host OS file at `path` may be read here (`Vm::confine_reading`,
/// `Vm::install_bundle`, `Vm::snapshot`): refuses under `BundleVfs` or
/// `ReadingAccess::DenyAll`, and outside a confined reading root.
fn readable(vm: &Vm, path: &str, who: &str) -> Result<(), Error> {
    vm.check_os_files(who)?;
    if vm.may_read_os(std::path::Path::new(path)) { Ok(()) } else { Err(file_error(path, std::io::ErrorKind::NotFound.into())) }
}

fn open_input_file(vm: &mut Vm, args: usize, _: usize) -> R {
    let path = string(arg(vm, args, 0), "open-input-file")?;
    readable(vm, &path, "open-input-file")?;
    let f = File::open(&path).map_err(|e| file_error(&path, e))?;
    make_port(
        vm,
        Port::In {
            text: String::new(),
            pos: 0,
            source: Some(Box::new(BufReader::new(f))),
            console: false,
            fold_case: false,
            after_return: false,
        },
    )
}

fn open_output_file(vm: &mut Vm, args: usize, _: usize) -> R {
    let path = string(arg(vm, args, 0), "open-output-file")?;
    vm.check_os_files("open-output-file")?;
    let f = File::create(&path).map_err(|e| file_error(&path, e))?;
    make_port(vm, Port::FileOut(BufWriter::new(f)))
}

fn open_binary_input_file(vm: &mut Vm, args: usize, _: usize) -> R {
    let path = string(arg(vm, args, 0), "open-binary-input-file")?;
    readable(vm, &path, "open-binary-input-file")?;
    let f = File::open(&path).map_err(|e| file_error(&path, e))?;
    make_port(vm, Port::BytesIn { bytes: Vec::new(), pos: 0, source: Some(Box::new(f)) })
}

fn open_binary_output_file(vm: &mut Vm, args: usize, _: usize) -> R {
    let path = string(arg(vm, args, 0), "open-binary-output-file")?;
    vm.check_os_files("open-binary-output-file")?;
    let f = File::create(&path).map_err(|e| file_error(&path, e))?;
    make_port(vm, Port::BinaryFileOut(BufWriter::new(f)))
}

pub fn install(vm: &mut Vm) {
    crate::natives! { vm;
        "(%output-port-key)" => |_: &mut Vm, _, _| Ok(Value::int_unchecked(OUTPUT_PORT_KEY));
        "(%input-port-key)" => |_: &mut Vm, _, _| Ok(Value::int_unchecked(INPUT_PORT_KEY));
        "(%stdout)" => |vm: &mut Vm, _, _| make_port(vm, Port::Stdout);
        "(%stderr)" => |vm: &mut Vm, _, _| make_port(vm, Port::Stderr);
        /// Return a new port collecting what is written to it as a string.
        "(open-output-string)" => |vm: &mut Vm, _, _| make_port(vm, Port::StringOut(String::new()));
        /// Return a new port reading the characters of STRING.
        "(open-input-string string)" => |vm: &mut Vm, a, _| {
            vm.admit_items(crate::builtins::string_arg(vm, arg(vm, a, 0), "open-input-string")?.len(), 1, 0)?;
            let text = string(arg(vm, a, 0), "open-input-string")?;
            make_port(vm, Port::In { text, pos: 0, source: None, console: false, fold_case: false, after_return: false }) };
        /// Return what was written to PORT, from `open-output-string`.
        "(get-output-string port)" => get_output_string;
        /// Close PORT; closing it again does nothing.
        "(close-port port)" => close_port;
        /// Close PORT, an input port.
        "(close-input-port port)" => close_port;
        /// Close PORT, an output port, writing what it buffers.
        "(close-output-port port)" => close_port;
        /// Return #t if OBJ is a port.
        "(port? obj)" => |vm: &mut Vm, a, _| port_test(vm, a, |_| true);
        /// Return #t if OBJ is an input port.
        "(input-port? obj)" => |vm: &mut Vm, a, _| port_test(vm, a, Port::is_input);
        /// Return #t if OBJ is an output port.
        "(output-port? obj)" => |vm: &mut Vm, a, _| port_test(vm, a, |p| !p.is_input());
        /// Return #t if OBJ is a port of characters.
        "(textual-port? obj)" => |vm: &mut Vm, a, _| port_test(vm, a, |p| !p.is_binary());
        /// Return #t if OBJ is a port of bytes.
        "(binary-port? obj)" => |vm: &mut Vm, a, _| port_test(vm, a, Port::is_binary);
        /// Return #t if PORT is an input port that is not closed.
        "(input-port-open? port)" => |vm: &mut Vm, a, _| port_test(vm, a, |p| matches!(p, Port::In { .. } | Port::BytesIn { .. }));
        /// Return a new binary port reading the bytes of BYTEVECTOR.
        "(open-input-bytevector bytevector)" => |vm: &mut Vm, a, _| {
            vm.admit_items(bytes_arg(vm, arg(vm, a, 0), "open-input-bytevector")?.len(), 1, 0)?;
            let bytes = bytes_arg(vm, arg(vm, a, 0), "open-input-bytevector")?.to_vec();
            make_port(vm, Port::BytesIn { bytes, pos: 0, source: None }) };
        /// Return a new binary port collecting what is written to it.
        "(open-output-bytevector)" => |vm: &mut Vm, _, _| make_port(vm, Port::BytesOut(Vec::new()));
        /// Return what was written to PORT, from `open-output-bytevector`.
        "(get-output-bytevector port)" => get_output_bytevector;
        /// Return the next byte from the binary PORT, or the eof object.
        "(read-u8 [port])" => |vm: &mut Vm, a, n| read_u8(vm, a, n, true);
        /// Return the next byte from the binary PORT without consuming it.
        "(peek-u8 [port])" => |vm: &mut Vm, a, n| read_u8(vm, a, n, false);
        /// Return #t if reading a byte from PORT would not wait.
        "(u8-ready? [port])" => u8_ready;
        /// Return the next K bytes from the binary PORT, fewer at its end.
        /// At the end, return the eof object.
        "(read-bytevector k [port])" => read_bytevector;
        /// Read bytes from PORT into BYTEVECTOR from START to END.
        /// Return how many were read, or the eof object at the end.
        "(read-bytevector! bytevector [port] [start] [end])" => read_bytevector_into;
        /// Write BYTE to the binary PORT.
        "(write-u8 byte [port])" => write_u8;
        /// Write the bytes of BYTEVECTOR from START to END to PORT.
        "(write-bytevector bytevector [port] [start] [end])" => write_bytevector;
        /// Return #t if PORT is an output port that is not closed.
        "(output-port-open? port)" => |vm: &mut Vm, a, _| port_test(vm, a, |p| !p.is_input() && !matches!(p, Port::Closed { .. }));
        /// Return the next line from PORT without its newline, or the eof object.
        "(read-line [port])" => read_line;
        /// Return the next character from PORT, or the eof object.
        "(read-char [port])" => |vm: &mut Vm, a, n| read_char(vm, a, n, true);
        /// Return the next character from PORT without consuming it.
        "(peek-char [port])" => |vm: &mut Vm, a, n| read_char(vm, a, n, false);
        /// Return #t if reading a character from PORT would not wait.
        "(char-ready? [port])" => char_ready;
        /// Return the next K characters from PORT, fewer at its end.
        /// At the end, return the eof object.
        "(read-string k [port])" => read_string;
        /// Return the next datum from PORT, or the eof object.
        "(read [port])" => read_datum;
        /// Return the rest of PORT as one string.
        "(read-string-all [port])" => read_all;
        /// Write the characters of STRING from START to END to PORT.
        "(write-string string [port] [start] [end])" => write_string;
        /// Write CHAR to PORT.
        "(write-char char [port])" => |vm: &mut Vm, a, n| {
            let c = arg(vm, a, 0);
            if !c.is_char() { return Err(type_error("write-char", "char", c)) }
            let p = (n > 1).then(|| arg(vm, a, 1));
            write_out(vm, p, c.as_char().encode_utf8(&mut [0; 4]))?; Ok(Value::VOID) };
        /// Write OBJ to PORT with datum labels for all shared structure.
        "(write-shared obj [port])" => |vm: &mut Vm, a, n| { write_shared(vm, |vm| vm.regs[a], |vm| (n > 1).then(|| vm.regs[a + 1]), true, false, Sharing::All)?; Ok(Value::VOID) };
        /// Write OBJ to PORT without datum labels; it must have no cycles.
        "(write-simple obj [port])" => |vm: &mut Vm, a, n| { write_shared(vm, |vm| vm.regs[a], |vm| (n > 1).then(|| vm.regs[a + 1]), true, false, Sharing::None)?; Ok(Value::VOID) };
        /// Return the eof object.
        "(eof-object)" => |_: &mut Vm, _, _| Ok(Value::EOF);
        /// Return #t if OBJ is the eof object.
        "(eof-object? obj)" => |vm: &mut Vm, a, _| Ok(Value::bool(arg(vm, a, 0) == Value::EOF));
        /// Write what PORT buffers.
        "(flush-output [port])" => flush;
        /// Write what PORT buffers.
        "(flush-output-port [port])" => flush;
        // Stdin as a port: a line at a time, when a reader asks. It takes the
        // stdin lock only while reading, so several VMs can each have one.
        // Without the console, an empty port: reading the process's input
        // would block the thread, every world on it.
        "(%make-stdin)" => |vm: &mut Vm, _, _| { let port = console_port(vm.grants()); make_port(vm, port) };
    }
    vm.requiring(Capability::Files, |vm| {
        crate::natives! { vm;
            /// Return a new port reading the file at PATH.
            "(open-input-file path)" => open_input_file;
            /// Return a new port writing the file at PATH, replacing it.
            "(open-output-file path)" => open_output_file;
            /// Return a new binary port reading the file at PATH.
            "(open-binary-input-file path)" => open_binary_input_file;
            /// Return a new binary port writing the file at PATH, replacing it.
            "(open-binary-output-file path)" => open_binary_output_file;
        }
    });
}
