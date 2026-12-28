//! `call/cc`: continuations that can be entered again, any number of times.
//!
//! A continuation is what the caller of `call/cc` had left to do: its
//! stack, as objects on the heap. The stack is copied in segments, each
//! starting where its parent's frames end, and never changed once made:
//!
//!   segment: #(parent start end start-reg  pc bp top ...  register ...)
//!
//! A frame below the running one has not run since it made its call, so
//! once copied (`Frame::sealed`) it stays as copied until it is popped, and
//! a frame pushed in its place is not sealed. So a capture copies the frames
//! above the innermost sealed one only, and shares the rest: deep recursion
//! capturing at every level copies each frame once, and a loop none.
//! Returning costs nothing more than without continuations.
//!
//! Entering one unwinds to the `dynamic-wind`s it shares with the running
//! stack, copies the frames they do not share, and winds into the others.
//! Before and after thunks run as VM frames and can wait.
//!
//! Every frame's closure is in its registers, so a segment keeps the code
//! it runs alive as any reference to a procedure does, and holds no address.
//!
//! What it cannot do is go on with a Rust call that is over, or as another
//! task: a continuation is entered in the dispatch level it was taken in
//! (`Level`), a procedure Rust called or a task. So what a task owns, and the
//! parameters it started with, are those of what runs in it. Nor does it
//! undo effects: a message received stays received.

use super::*;

/// A dispatch level: a call from Rust, on the frames of the levels below
/// it, numbered by a fresh id. The outermost is a task's own, minus the id of
/// its execution, or a host input's, 0: a REPL's input can enter a
/// continuation of one before it.
#[derive(Clone, Copy)]
pub(super) struct Level {
    id: i64,
    /// How many handlers there were when it began.
    handlers: usize,
}

/// The fields of a segment, before its frames.
const PARENT: usize = 0;
const START: usize = 1;
const END: usize = 2;
const START_REG: usize = 3;
const FRAMES: usize = 4;
/// The words of a frame in one: pc and `trace_call`, base, top.
const FRAME: usize = 3;

/// The fields of a continuation's record, after its type, which does not say
/// what they are: the stack, not for a guest to look at.
const K_SEGMENT: usize = 1;
/// How many of the segment's frames, counted from the bottom, are its.
const K_FRAMES: usize = 2;
/// The register its value goes to.
const K_RESULT: usize = 3;
const K_HANDLERS: usize = 4;
const K_LEVEL: usize = 5;
const K_BASE: usize = 6;

/// Handler entries in a continuation: the tag, the entry's id, and what
/// `Installed::save` adds, `ENTRY` words each. They are copied whole at each
/// capture: a program with thousands nested pays for them each time.
#[derive(Clone, Copy, PartialEq)]
enum Saved {
    /// frames target dst
    Guard = 0,
    /// handler guard (void if not one's)
    Proc = 1,
    /// point frames target dst
    Escape = 2,
    /// thunks frames reg
    Wind = 3,
    /// lo condition where (void for a raise that keeps neither)
    Mask = 4,
    /// An after-thunk was running, which cannot be entered again.
    Unwind = 5,
    /// k value frames
    Enter = 6,
}

/// The words of one, unused ones void.
const ENTRY: usize = 6;

impl Saved {
    fn at(saved: Value, at: usize) -> Saved {
        const ALL: [Saved; 7] = [Saved::Guard, Saved::Proc, Saved::Escape, Saved::Wind, Saved::Mask, Saved::Unwind, Saved::Enter];
        ALL[index(saved, at)]
    }
}

/// Where a dispatch loop goes on after an error or a transfer.
pub(super) enum Next {
    Run(*const Code, usize, usize),
    /// The level's own call returns.
    Done(Value),
}

/// What entering a continuation comes to, step by step.
pub(super) enum Entering {
    /// Leave a wind of the running stack: call its after thunk.
    After(After),
    /// The stack is the continuation's, up to a wind to enter: call its
    /// before thunk.
    Before(Root),
    /// The stack is the continuation's: give it the value.
    Entered,
}

fn int(i: usize) -> Value {
    Value::int_unchecked(i as i64)
}

/// Item `i` of a segment or a handlers vector.
fn item(v: Value, i: usize) -> Value {
    unsafe { field(v.as_ptr(), i) }
}

fn index(v: Value, i: usize) -> usize {
    item(v, i).as_int() as usize
}

fn len(v: Value) -> usize {
    unsafe { len_of(v.as_ptr()) }
}

/// The innermost segment two chains share and how many of its frames both
/// have, from their ends `a` and `b` (a segment, or #f, and its frames).
fn shared((mut a, mut na): (Value, usize), (mut b, mut nb): (Value, usize)) -> (Value, usize) {
    let up = |s: Value, n: usize| (item(s, PARENT), n.min(index(s, START)));
    loop {
        if a == Value::FALSE || b == Value::FALSE {
            return (Value::FALSE, 0);
        }
        if a == b {
            return (a, na.min(nb));
        }
        let (sa, sb) = (index(a, START), index(b, START));
        if sa >= sb {
            (a, na) = up(a, na);
        }
        if sb >= sa {
            (b, nb) = up(b, nb);
        }
    }
}

/// The innermost segment of `captured`'s chain with frames still on the
/// stack `frames`, or #f, and how many of them it covers.
fn still_sealed(mut captured: Value, frames: &[Frame]) -> (Value, usize) {
    if captured == Value::FALSE {
        return (captured, 0);
    }
    let n = frames.iter().rposition(|f| f.sealed).map_or(0, |i| i + 1);
    while captured != Value::FALSE && index(captured, START) >= n {
        captured = item(captured, PARENT);
    }
    (captured, n)
}

/// `captured`, for the collector, without the segments that hold registers
/// of frames that returned besides those of live ones, nor those inside
/// them: their live frames are copied again by the next capture.
fn trimmed(captured: Value, frames: &mut [Frame]) -> Value {
    let (captured, mut n) = still_sealed(captured, frames);
    let (mut s, mut kept) = (captured, captured);
    while s != Value::FALSE {
        let (start, parent) = (index(s, START), item(s, PARENT));
        if index(s, END) > n {
            frames[start..].iter_mut().for_each(|f| f.sealed = false);
            kept = parent;
        }
        (s, n) = (parent, start);
    }
    kept
}

impl Vm {
    pub(super) fn enter_level(&mut self, root: bool, handlers: usize) {
        let task = || self.current_task.map(|i| &self.tasks[i]).filter(|t| t.input.is_none()).map_or(0, |t| -(t.exec.0 as i64));
        let id = if root { task() } else { self.fresh_id() };
        self.levels.push(Level { id, handlers });
    }

    pub(super) fn leave_level(&mut self) {
        self.levels.pop();
    }

    /// The innermost segment of the frames still there, and how many it is
    /// of; those of frames that returned are forgotten.
    fn sealed(&mut self) -> (Value, usize) {
        let live = still_sealed(self.captured, &self.frames);
        self.captured = live.0;
        live
    }

    /// Forget the segments no stack needs, for the collector to free: the
    /// running one's and those of tasks that wait.
    pub(super) fn trim_captured(&mut self) {
        self.captured = trimmed(self.captured, &mut self.frames);
        for t in &mut self.tasks {
            t.stack.captured = trimmed(t.stack.captured, &mut t.stack.frames);
        }
    }

    /// The continuation of the procedure running with base `bp`: what its
    /// caller does with its value.
    pub(super) fn capture(&mut self, bp: usize) -> Result<Value, Error> {
        let end = self.frames.len();
        // Making room may collect, which may leave more to copy.
        let (start, words) = loop {
            let (_, start) = self.sealed();
            let first = self.frames.get(start).map_or(bp, |f| f.bp as usize) - 1;
            let words = FRAMES + FRAME * (end - start) + (bp - 1 - first);
            self.admit_items(words, 8, 64)?;
            if self.sealed().1 == start {
                break (start, words);
            }
        };
        if start < end {
            let first = self.frames[start].bp as usize - 1;
            let mut items = Vec::with_capacity(words);
            items.extend([self.captured, int(start), int(end), int(first)]);
            for f in &self.frames[start..end] {
                assert!(std::ptr::eq(self.closure_code(self.regs[f.bp as usize - 1]), f.code), "a frame finds its closure below it");
                items.extend([int((f.pc as usize) << 1 | f.trace_call as usize), int(f.bp as usize), int(f.top as usize)]);
            }
            items.extend_from_slice(&self.regs[first..bp - 1]);
            self.captured = self.sealed_vector(&items);
            self.frames[start..end].iter_mut().for_each(|f| f.sealed = true);
        }
        // The stack may let go of it in a collection from here.
        let segment = self.root(self.captured);
        // Before anything is read: this may collect, as making objects does.
        self.admit_items(ENTRY * self.handlers.len(), 8, 64)?;
        let raises: Vec<_> = self
            .handlers
            .iter()
            .map(|h| match &h.handler {
                Handler::Mask { raised: Some(raised), .. } => Some(raised.at.clone()),
                _ => None,
            })
            .collect();
        let raises: Vec<Option<Root>> = raises
            .into_iter()
            .map(|at| {
                let at = self.make_foreign_raw(at?, "raise");
                Some(self.root(at))
            })
            .collect();
        let mut items = Vec::with_capacity(ENTRY * self.handlers.len());
        self.handlers.iter().zip(&raises).for_each(|(h, at)| h.save(at.as_ref(), &mut items));
        let handlers = self.sealed_vector(&items);
        let level = *self.levels.last().expect("code runs in a dispatch level");
        let k = [segment.get(), int(end), int(bp - 1), handlers, Value::int_unchecked(level.id), int(level.handlers)];
        Ok(self.make_record(self.special(SpecialObj::ReentrantRtd), &k))
    }

    /// A vector no guest can change.
    fn sealed_vector(&mut self, items: &[Value]) -> Value {
        let v = self.make_vector_raw(items);
        unsafe { *v.as_ptr() |= heap::IMMUTABLE };
        v
    }

    pub(super) fn is_reentrant(&self, k: Value) -> bool {
        is_kind(k, Kind::Record) && unsafe { field(k.as_ptr(), 0) } == self.special(SpecialObj::ReentrantRtd)
    }

    /// Whether `k` is a continuation that can be entered, or why it cannot.
    pub(crate) fn enterable(&self, k: Value) -> Result<(), Error> {
        if !self.is_reentrant(k) {
            return Err(Error::new("not a continuation of call/cc"));
        }
        let level = item(k, K_LEVEL).as_int();
        // Its level, or one outside: the transfer leaves those within.
        if !self.levels.iter().any(|l| l.id == level && l.handlers == index(k, K_BASE)) {
            let whose = if level > 0 { "a call from the host that is over" } else { "another task" };
            return Err(Error::new(format!("continuation of {whose}")));
        }
        let saved = item(k, K_HANDLERS);
        for at in (self.common_handlers(saved) * ENTRY..len(saved)).step_by(ENTRY) {
            match Saved::at(saved, at) {
                Saved::Unwind => return Err(Error::new("continuation of a cleanup that is over")),
                Saved::Wind if item(item(saved, at + 2), 0) == Value::FALSE => {
                    return Err(Error::new("continuation of an unwind-protect that is over"));
                }
                _ => {}
            }
        }
        Ok(())
    }

    /// The transfer to continuation `k` with `value`, or why it cannot be.
    pub(crate) fn transfer(&mut self, k: Value, value: Value) -> Error {
        self.enterable(k).map_or_else(|refused| refused, |()| self.transfer_checked(k, value))
    }

    fn transfer_checked(&mut self, k: Value, value: Value) -> Error {
        let mut e = Error::new("continuation invoked");
        e.escape = Some((Target::Reentrant(self.root(k)), self.root(value)));
        e
    }

    /// Whether the continuation is of the dispatch level now running.
    pub(super) fn of_this_level(&self, k: Value) -> bool {
        self.levels.last().is_some_and(|l| l.id == item(k, K_LEVEL).as_int())
    }

    /// `condition` raised with the trace of where it was raised, if it can no
    /// longer be raised there: for the handler the continuation `k` was taken
    /// in, or what `raise_origin` gave as `k`.
    pub(crate) fn raise_from(&mut self, k: Value, condition: Value) -> Error {
        let at = if self.is_reentrant(k) {
            // As `raise_origin`, among the handlers of `k`.
            let saved = item(k, K_HANDLERS);
            let raise = |&i: &usize| Saved::at(saved, i) == Saved::Mask && item(saved, i + 4) != Value::VOID;
            let innermost = (0..len(saved)).step_by(ENTRY).rev().find(raise);
            innermost.filter(|i| item(saved, i + 3) == condition).and_then(|i| self.raised_at(item(saved, i + 4)))
        } else {
            self.raised_at(k)
        };
        let mut e = self.raise_error_raw(condition);
        if let Some(at) = at {
            e.trace = at.trace.iter().take(17).cloned().collect();
            // Complete: the frames of this raise are not of that one.
            e.unwinding = true;
        }
        e
    }

    /// Whether the handler running was called once the stack was unwound.
    pub(crate) fn raise_is_over(&self) -> bool {
        let running = self.handlers.iter().rev().find_map(|h| match &**h {
            Handler::Mask { raised, .. } => Some(raised.as_ref()),
            _ => None,
        });
        running.flatten().is_some_and(|r| r.at.unwound)
    }

    /// Where `condition`, which the handler running is called for, was first
    /// raised, for `raise_from`, which says no more than that; or #f.
    pub(crate) fn raise_origin(&mut self, condition: Value) -> Value {
        let at = self.innermost_raise().filter(|r| r.payload.get() == condition).map(|r| r.at.clone());
        at.map_or(Value::FALSE, |at| self.make_foreign_raw(at, "raise"))
    }

    fn raised_at(&self, v: Value) -> Option<Rc<RaisedAt>> {
        self.foreign_raw(v).and_then(|(at, _)| at.clone().downcast().ok())
    }

    /// How many handler entries the running stack and `saved` have in
    /// common. What is below an entry stays while it is installed: the same
    /// one in both, those below are the same.
    fn common_handlers(&self, saved: Value) -> usize {
        let n = self.handlers.len().min(len(saved) / ENTRY);
        (0..n).rev().find(|&i| item(saved, i * ENTRY + 1).as_int() == self.handlers[i].id).map_or(0, |i| i + 1)
    }

    /// The next step of entering `k`, for the transfer `e`.
    pub(super) fn enter_continuation(&mut self, k: &Root, e: &mut Error, base_frames: usize) -> Result<Entering, Error> {
        let common = self.common_handlers(item(k.get(), K_HANDLERS));
        if let Some(after) = self.next_wind(common, e, base_frames) {
            return Ok(Entering::After(after));
        }
        // What may fail, before anything changes: the error is raised where
        // the transfer was. From here nothing does, `call_before` included.
        let entered = item(k.get(), K_HANDLERS);
        let winds = (common * ENTRY..len(entered)).step_by(ENTRY).any(|at| Saved::at(entered, at) == Saved::Wind);
        let room = if winds { self.enter_wind_room()? } else { 0 };
        self.restore_frames(k.get(), base_frames, room)?;
        self.handlers.truncate(common);
        // What is left of its handlers: up to a wind, which is entered
        // before what is inside it.
        let saved = item(k.get(), K_HANDLERS);
        for at in (common * ENTRY..len(saved)).step_by(ENTRY) {
            if Saved::at(saved, at) == Saved::Wind {
                return Ok(Entering::Before(self.root(item(item(saved, at + 2), 0))));
            }
            self.restore_handler(saved, at);
        }
        Ok(Entering::Entered)
    }

    /// The before thunk the VM called to enter a wind returned to the helper
    /// that called it (`Handler::Enter`): the wind is entered, and the rest of
    /// the continuation.
    pub(crate) fn wind_entered(&mut self) -> Error {
        let (k, value) = match self.handlers.last().map(|h| &h.handler) {
            Some(Handler::Enter { k, value, frames_len }) if *frames_len == self.frames.len() => (k.clone(), value.clone()),
            _ => return Error::new("%wind-entered: no wind is being entered"),
        };
        self.handlers.pop();
        // Those it has in common with the stack are all the stack has.
        self.restore_handler(item(k.get(), K_HANDLERS), self.handlers.len() * ENTRY);
        self.transfer_checked(k.get(), value.get())
    }

    /// The register the value of `k` goes to.
    pub(super) fn result_register(k: Value) -> usize {
        index(k, K_RESULT)
    }

    /// Make the stack `k`'s, keeping the frames it shares with it.
    /// It changes nothing if it fails, for want of registers: those of `k`,
    /// and `room` for a call where it was taken.
    fn restore_frames(&mut self, k: Value, base_frames: usize, room: usize) -> Result<(), Error> {
        let (segment, end) = (item(k, K_SEGMENT), index(k, K_FRAMES));
        let live = self.sealed();
        // The frames below a dispatch level stay, copied or not.
        let common = shared(live, (segment, end)).1.max(base_frames.min(end));
        // Its last frame's window is above what was copied: registers dead
        // to it, which must still be values.
        let result = index(k, K_RESULT);
        let window = if end == 0 { 0 } else { index(segment, FRAMES + FRAME * (end - 1 - index(segment, START)) + 2) };
        let top = window.max(result + 1);
        self.ensure_regs(top.max(result + 1 + room))?;
        // Nothing fails or allocates from here: `k` and its segments stay
        // where they are.
        self.frames.truncate(common);
        let mut segments = Vec::new();
        let (mut s, mut to) = (segment, end);
        while to > common {
            segments.push((s, to));
            to = to.min(index(s, START));
            s = item(s, PARENT);
        }
        for &(s, to) in segments.iter().rev() {
            let (start, all) = (index(s, START), index(s, END));
            let frame = |i: usize| FRAMES + FRAME * (i - start);
            let base = |i: usize| index(s, frame(i) + 1);
            let from = start.max(common);
            for i in from..to {
                let bp = base(i);
                let (pc, top) = (index(s, frame(i)), index(s, frame(i) + 2));
                let code = self.closure_code(item(s, frame(all) + bp - 1 - index(s, START_REG)));
                self.frames.push(Frame {
                    code,
                    pc: (pc >> 1) as u32,
                    bp: bp as u32,
                    top: top as u32,
                    trace_call: pc & 1 == 1,
                    sealed: true,
                });
            }
            // Its registers, up to those of the frame after them.
            let first = base(from) - 1;
            let last = if to < all { base(to) - 1 } else { index(s, START_REG) + len(s) - frame(all) };
            let at = frame(all) + first - index(s, START_REG);
            for (i, r) in (first..last).enumerate() {
                self.regs[r] = item(s, at + i);
            }
        }
        self.captured = segment;
        self.regs[result..top].fill(Value::VOID);
        self.stack_top = top;
        Ok(())
    }

    fn restore_handler(&mut self, saved: Value, at: usize) {
        let n = |i: usize| index(saved, at + i);
        // A guard and an escape point are of the frame that was running
        // then, which made a call since.
        let landing = |vm: &Vm, frames_len: usize| (vm.frames[frames_len].code, vm.frames[frames_len].bp as usize);
        let handler = match Saved::at(saved, at) {
            Saved::Guard => {
                let (code, bp) = landing(self, n(2));
                Handler::Guard { frames_len: n(2), code, bp, target: n(3) as u32, dst: n(4) as u16 }
            }
            Saved::Escape => {
                let (code, bp) = landing(self, n(3));
                Handler::Escape { point: item(saved, at + 2).as_int(), frames_len: n(3), code, bp, target: n(4) as u32, dst: n(5) as u16 }
            }
            Saved::Proc => {
                let guard = Some(item(saved, at + 3)).filter(|v| *v != Value::VOID).map(|v| v.as_int() as usize);
                Handler::Proc { handler: self.root(item(saved, at + 2)), guard }
            }
            Saved::Wind => Handler::Wind { thunks: self.root(item(saved, at + 2)), frames_len: n(3), reg: n(4) },
            Saved::Mask => {
                let at_ = self.raised_at(item(saved, at + 4));
                let raised = at_.map(|at_| Rc::new(Raised { payload: self.root(item(saved, at + 3)), at: at_ }));
                Handler::Mask { lo: n(2), raised }
            }
            Saved::Enter => Handler::Enter { k: self.root(item(saved, at + 2)), value: self.root(item(saved, at + 3)), frames_len: n(4) },
            Saved::Unwind => unreachable!("refused by `enterable`"),
        };
        self.handlers.push(Installed { id: item(saved, at + 1).as_int(), handler });
    }
}

impl Installed {
    /// Its words in a continuation; `at` is where the condition a handler
    /// runs for was raised.
    fn save(&self, at: Option<&Root>, out: &mut Vec<Value>) {
        let mut entry = |tag: Saved, words: &[Value]| {
            out.extend([int(tag as usize), Value::int_unchecked(self.id)]);
            out.extend_from_slice(words);
            out.resize(out.len().next_multiple_of(ENTRY), Value::VOID);
        };
        match &self.handler {
            Handler::Guard { frames_len, target, dst, .. } => {
                entry(Saved::Guard, &[int(*frames_len), int(*target as usize), int(*dst as usize)]);
            }
            Handler::Proc { handler, guard } => entry(Saved::Proc, &[handler.get(), guard.map_or(Value::VOID, int)]),
            Handler::Escape { point, frames_len, target, dst, .. } => {
                entry(Saved::Escape, &[Value::int_unchecked(*point), int(*frames_len), int(*target as usize), int(*dst as usize)]);
            }
            Handler::Wind { thunks, frames_len, reg } => entry(Saved::Wind, &[thunks.get(), int(*frames_len), int(*reg)]),
            Handler::Mask { lo, raised } => {
                let condition = raised.as_ref().map_or(Value::VOID, |r| r.payload.get());
                entry(Saved::Mask, &[int(*lo), condition, at.map_or(Value::VOID, Root::get)]);
            }
            Handler::Unwind { .. } => entry(Saved::Unwind, &[]),
            Handler::Enter { k, value, frames_len } => entry(Saved::Enter, &[k.get(), value.get(), int(*frames_len)]),
        }
    }
}
