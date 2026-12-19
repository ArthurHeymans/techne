//! An nREPL server for techne Lisp (`techne-node --nrepl PORT`).
//!
//! Protocol framing (bencode over `(techne bencode)`), session bookkeeping,
//! op dispatch, reply envelope formatting, inspector view formatting, and
//! debugger message formatting live in Scheme (`lisp/techne/nrepl.{sld,scm}`),
//! executed inside an isolated host-side protocol VM with no guest code and
//! `Grants::NONE`.
//!
//! This module is the thin Rust host boundary:
//! - Tokio TCP/stream byte loop and `mpsc` transport;
//! - `InterruptHandle` and stopping running/external executions (`ExecId`);
//! - defense-in-depth principal ownership guards across sessions, running
//!   evaluations, debuggers, and subscribers;
//! - guest VM attachment (`Server::install`, `Server::replace`,
//!   `Server::set_module`, `Server::poll`, `Server::reap`, `Server::retired`)
//!   and `ModuleRef` / `SessionModule` safety;
//! - closed host primitives exposed to the protocol VM and the minimal
//!   guest-side eval/restart kernel (`LISP`).

use std::{
    cell::RefCell,
    collections::{BTreeMap, HashMap, HashSet, VecDeque},
    rc::Rc,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, Instant},
};

use techne_vm::{
    api::{Arg, Bytes, Value},
    complete,
    heap::Kind,
    tasks::{Progress, TaskId},
    vm::{Capability, Error, ExecId, Grants, InterruptHandle, ModuleRef, ROOT_MODULE, Stop, USER_MODULE, Vm},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::{mpsc, oneshot},
};

use crate::lock;

/// The file name of the server's own Lisp code (cut from backtraces).
const INTERNAL: &str = "<nrepl-internal>";

/// Minimal guest-side eval/restart kernel installed into the guest VM's root
/// module. Protocol framing, sessions, op dispatch, and message formatting run
/// in the isolated protocol VM (`lisp/techne/nrepl.scm`), never here.
const LISP: &str = r#"
(define *1 #f) (define *2 #f) (define *3 #f) (define *e #f)
(define (%nrepl-interrupt? c)
  (and (error-object? c) (equal? (error-object-message c) "interrupted")))
(define (%nrepl-condition-type c)
  (cond ((file-error? c) "file error")
        ((read-error? c) "read error")
        ((error-object? c) "error")
        (else (call-with-output-string (lambda (p) (display (type-of c) p))))))
(define (%nrepl-thunk key port debug name source module)
  (lambda () (%nrepl-run key port debug name source module)))
(define (%nrepl-run key port debug name source module)
  ;; Evaluation KEY, in a task of its own; `%nrepl-done` reports it.
  ;; DEBUG: 0 never pauses, 1 pauses on an error the code has restarts
  ;; for, 2 on every error. A `retry` restart evaluates the input again
  ;; (after a redefinition, say).
  (parameterize ((current-output-port port))
    (when (%nrepl-in-module key)
      (let* ((trace '())
             (result
              (let again ()
                (guard (e (#t (set! *e e) (list 'error e)))
                  (restart-case
                   (let* ((mine (car (compute-restarts)))
                          (v (with-exception-handler
                              (lambda (c)
                                (set! trace (%nrepl-backtrace))
                                (if (and (not (%nrepl-interrupt? c))
                                         (or (= debug 2)
                                             (and (= debug 1) (not (eq? (car (compute-restarts)) mine)))))
                                    (%nrepl-debug key c mine trace)
                                    (raise c)))
                              (lambda () (%eval-forms (%read-forms source module name))))))
                     (unless (eq? v (if #f #f))
                       (set! *3 *2) (set! *2 *1) (set! *1 v))
                     (list 'ok v))
                   (retry () (again)))))))
        (%nrepl-done key result trace (current-module))))))

;; The debugger: the evaluation's task waits for the client's choice, a
;; restart (index . arguments source) or `abort`, on a channel of its own.
(define %nrepl-choices (make-hash-table))
(define (%nrepl-own-restarts mine)
  ;; This evaluation's restarts: down to its own `retry`, MINE.
  (let loop ((rs (compute-restarts)) (acc '()))
    (cond ((null? rs) (reverse acc))
          ((eq? (car rs) mine) (reverse (cons (car rs) acc)))
          (else (loop (cdr rs) (cons (car rs) acc))))))
(define (%nrepl-debug key c mine trace)
  ;; The channel is registered before the client hears of the debugger:
  ;; a choice it sends at once finds it.
  (let* ((restarts (%nrepl-own-restarts mine))
         (choices (make-channel 1))
         (id (%nrepl-debug-id key)))
    (hash-table-set! %nrepl-choices id choices)
    (let ((choice (dynamic-wind
                   (lambda () #f)
                   (lambda () (if (%nrepl-debug-open id c restarts trace) (channel-recv choices) 'abort))
                   (lambda () (%nrepl-forget id) (%nrepl-debug-close key id)))))
      (if (pair? choice)
          (%nrepl-invoke restarts choice (current-module))
          (raise c)))))
(define (%nrepl-invoke restarts choice module)
  ;; The restart CHOICE picks, with its arguments evaluated in MODULE.
  (apply invoke-restart (list-ref restarts (car choice))
         (if (equal? (cdr choice) "")
             '()
             (%nrepl-eval-in module "<restart arguments>" (string-append "(list " (cdr choice) ")")))))
(define (%nrepl-debug-request c)
  ;; A debugger for C, raised in a task no evaluation waits for (a request
  ;; a host serves), with every restart there is, for the client
  ;; subscribed; #f if none is, or it aborts. Restart arguments are
  ;; evaluated in the module new sessions evaluate in.
  (let* ((restarts (compute-restarts))
         (choices (make-channel 1))
         (id (%nrepl-debug-id 0))
         (module #f))
    (hash-table-set! %nrepl-choices id choices)
    (let ((choice (dynamic-wind
                   (lambda () #f)
                   (lambda ()
                     (set! module (%nrepl-debug-request-open id c restarts))
                     (if module (channel-recv choices) 'abort))
                   (lambda () (%nrepl-forget id) (%nrepl-debug-close 0 id)))))
      (and (pair? choice) (%nrepl-invoke restarts choice module)))))
(define (%nrepl-choose id choice)
  (let ((choices (hash-table-ref/default %nrepl-choices id #f)))
    (and choices (begin (channel-send choices choice) #t))))
(define (%nrepl-forget id)
  ;; Closed and drained, the channel's slot is free again.
  (let ((choices (hash-table-ref/default %nrepl-choices id #f)))
    (when choices
      (hash-table-delete! %nrepl-choices id)
      (channel-close choices)
      (let drain () (unless (eof-object? (channel-recv choices)) (drain))))))
"#;

/// The sessions a principal may have at once (mirrors Scheme `nrepl-max-sessions`).
const SESSIONS: usize = 16;

/// Most jobs `Server::poll` handles at once.
const JOBS_PER_POLL: usize = 64;

/// At most this many parts of a value are shown (and held).
const MAX_PARTS: usize = 500;

/// Maximum total queued TCP input bytes awaiting the protocol VM thread.
const MAX_PENDING_INPUT_BYTES: usize = 4 * 1024 * 1024;

/// Read buffer size per TCP `read` call.
const READ_CHUNK_SIZE: usize = 64 * 1024;

/// Maximum UTF-8 bytes sent for an inspector top-level value preview.
const INSPECT_VALUE_LIMIT: usize = 2000;

/// Maximum UTF-8 bytes sent for each inspector part preview.
const INSPECT_PART_LIMIT: usize = 200;

/// Answers to one request: every message carries its raw canonical bencode
/// `id` bytes (never parsed in Rust) and `session`.
#[derive(Clone)]
struct ReplyTarget {
    conn: u64,
    id_wire: Option<Vec<u8>>,
    session: Option<String>,
    /// Authoritative principal captured from Rust's connection table
    /// (`Remote::serve_stream_as`), never from Scheme input.
    principal: Option<String>,
}

impl ReplyTarget {
    fn emit(&self, proto: &ProtoTx, event: ProtoEvent) {
        proto.send_ctrl(ProtoCtrl::Event(Box::new(event)));
    }

    fn error(&self, proto: &ProtoTx, message: impl Into<String>, statuses: &[&'static str]) {
        self.emit(proto, ProtoEvent::Error { target: self.clone(), message: message.into(), statuses: statuses.to_vec() });
    }
}

enum ProtoEvent {
    Output {
        target: ReplyTarget,
        text: String,
    },
    EvalValue {
        target: ReplyTarget,
        value: Option<String>,
        ns: String,
    },
    EvalError {
        target: ReplyTarget,
        message: String,
        trace: Vec<String>,
        interrupted: bool,
    },
    Status {
        target: ReplyTarget,
        statuses: Vec<&'static str>,
    },
    Error {
        target: ReplyTarget,
        message: String,
        statuses: Vec<&'static str>,
    },
    Complete {
        target: ReplyTarget,
        candidates: Vec<(String, &'static str, String)>,
    },
    Info {
        target: ReplyTarget,
        kind: &'static str,
        sym: String,
        ns: String,
        found: bool,
        arglists: Option<String>,
        doc: String,
        file: Option<String>,
        line: i64,
        column: i64,
        params: Vec<String>,
        type_name: &'static str,
    },
    InspectView {
        target: ReplyTarget,
        title: Option<String>,
        value: String,
        parts: Vec<(String, String)>,
        depth: i64,
    },
    DebugOpen {
        target: ReplyTarget,
        debug_id: u64,
        condition: String,
        condition_type: String,
        restarts: Vec<(String, String)>,
        trace: Vec<String>,
    },
    DebugEnd {
        target: ReplyTarget,
        debug_id: u64,
    },
}

impl ProtoEvent {
    fn conn(&self) -> u64 {
        match self {
            ProtoEvent::Output { target, .. }
            | ProtoEvent::EvalValue { target, .. }
            | ProtoEvent::EvalError { target, .. }
            | ProtoEvent::Status { target, .. }
            | ProtoEvent::Error { target, .. }
            | ProtoEvent::Complete { target, .. }
            | ProtoEvent::Info { target, .. }
            | ProtoEvent::InspectView { target, .. }
            | ProtoEvent::DebugOpen { target, .. }
            | ProtoEvent::DebugEnd { target, .. } => target.conn,
        }
    }

    fn is_terminal(&self) -> bool {
        matches!(
            self,
            ProtoEvent::EvalValue { .. }
                | ProtoEvent::EvalError { .. }
                | ProtoEvent::Status { .. }
                | ProtoEvent::Error { .. }
                | ProtoEvent::Complete { .. }
                | ProtoEvent::Info { .. }
                | ProtoEvent::InspectView { .. }
        )
    }
}

enum ProtoCtrl {
    Connect { conn: u64, principal: Option<String>, out: mpsc::UnboundedSender<Vec<u8>>, close: oneshot::Sender<()> },
    Disconnect { conn: u64 },
    Event(Box<ProtoEvent>),
}

enum ProtoInput {
    Bytes { conn: u64, data: Vec<u8>, _permit: tokio::sync::OwnedSemaphorePermit },
    ReadEof { conn: u64 },
}

enum ProtoMsg {
    Ctrl(ProtoCtrl),
    Input(ProtoInput),
}

#[derive(Default)]
struct ProtoQueueState {
    ctrl: VecDeque<ProtoCtrl>,
    input: VecDeque<ProtoInput>,
    closed: bool,
}

struct ProtoQueue {
    state: Mutex<ProtoQueueState>,
    ready: Condvar,
}

impl ProtoQueue {
    fn new() -> Self {
        Self { state: Mutex::default(), ready: Condvar::new() }
    }

    fn send_ctrl(&self, msg: ProtoCtrl) {
        let mut state = lock(&self.state);
        if !state.closed {
            state.ctrl.push_back(msg);
            self.ready.notify_one();
        }
    }

    fn send_input(&self, msg: ProtoInput) {
        let mut state = lock(&self.state);
        if !state.closed {
            state.input.push_back(msg);
            self.ready.notify_one();
        }
    }

    fn close(&self) {
        let mut state = lock(&self.state);
        state.closed = true;
        self.ready.notify_all();
    }

    /// Always pops control/disconnect/guest-reply events before TCP input
    /// chunks, so control and replies never stall behind a full input queue.
    fn recv(&self) -> Option<ProtoMsg> {
        let mut state = lock(&self.state);
        loop {
            if let Some(msg) = state.ctrl.pop_front() {
                return Some(ProtoMsg::Ctrl(msg));
            }
            if state.closed {
                return None;
            }
            if let Some(msg) = state.input.pop_front() {
                return Some(ProtoMsg::Input(msg));
            }
            state = self.ready.wait(state).unwrap_or_else(|e| e.into_inner());
        }
    }
}

/// Sending handle to the protocol VM thread. Kept outside `Shared` so the
/// protocol thread never retains its own sender and exits once `Server` and
/// all `Remote`s are dropped.
struct ProtoTx {
    queue: Arc<ProtoQueue>,
    input_budget: Arc<tokio::sync::Semaphore>,
}

impl ProtoTx {
    fn new(queue: Arc<ProtoQueue>, budget: usize) -> Self {
        Self { queue, input_budget: Arc::new(tokio::sync::Semaphore::new(budget)) }
    }

    fn send_ctrl(&self, msg: ProtoCtrl) {
        self.queue.send_ctrl(msg);
    }

    fn send_input(&self, msg: ProtoInput) {
        self.queue.send_input(msg);
    }
}

impl Drop for ProtoTx {
    fn drop(&mut self) {
        self.queue.close();
    }
}

struct ConnState {
    principal: Option<String>,
    out: mpsc::UnboundedSender<Vec<u8>>,
    /// Set once the client half-closes its write side (TCP read EOF).
    read_eof: bool,
    /// Number of accepted async jobs whose terminal reply has not been sent.
    pending: usize,
    /// Dropped when the connection is closed from the protocol side so the
    /// Tokio reader task exits promptly.
    _close: oneshot::Sender<()>,
}

enum DebugCmd {
    Restart(usize, String),
    Abort,
}

enum Inspect {
    Code(String),
    /// The condition a debugger waits with.
    Condition(u64),
    Part(usize),
    Pop,
}

enum Job {
    Eval {
        name: String,
        source: String,
        ns: Option<String>,
        debug: u8,
        reply: ReplyTarget,
    },
    /// Tasks may run again: a future they wait on is ready, or a stop.
    Wake,
    Complete {
        prefix: String,
        ns: Option<String>,
        reply: ReplyTarget,
    },
    Info {
        sym: String,
        kind: &'static str,
        ns: Option<String>,
        reply: ReplyTarget,
    },
    Inspect {
        action: Inspect,
        reply: ReplyTarget,
    },
    CloseSession(String),
    Debug {
        id: u64,
        cmd: DebugCmd,
        reply: Option<ReplyTarget>,
    },
}

impl Job {
    /// Where it is answered, if it is.
    fn reply(&self) -> Option<&ReplyTarget> {
        match self {
            Job::Eval { reply, .. } | Job::Complete { reply, .. } | Job::Info { reply, .. } | Job::Inspect { reply, .. } => Some(reply),
            Job::Debug { reply, .. } => reply.as_ref(),
            Job::Wake | Job::CloseSession(_) => None,
        }
    }
}

/// State shared across the network tasks, protocol VM thread, and guest VM thread.
struct Shared {
    jobs: Mutex<std::sync::mpsc::Sender<Job>>,
    /// Called after a job is posted: the world's owner runs `Server::poll`.
    wake: Box<dyn Fn() + Send + Sync>,
    /// Authoritative session ownership map (defense-in-depth alongside Scheme).
    sessions: Mutex<HashMap<String, Option<String>>>,
    /// The `techne-debug-subscribe` requests, in the order they came.
    subscribers: Mutex<Vec<ReplyTarget>>,
    /// Evaluations in progress, by key (in the order they started).
    running: Mutex<BTreeMap<u64, Running>>,
    debuggers: Mutex<Debuggers>,
    next: AtomicU64,
}

impl Shared {
    fn post(&self, job: Job) {
        let _ = lock(&self.jobs).send(job);
        (self.wake)();
    }

    fn session_allowed(&self, session: &Option<String>, principal: &Option<String>) -> bool {
        match session {
            Some(s) => lock(&self.sessions).get(s) == Some(principal),
            None => principal.is_none(),
        }
    }
}

/// The debuggers waiting for a choice, and the connections gone.
#[derive(Default)]
struct Debuggers {
    waiting: HashMap<u64, Waiting>,
    /// Connections that ended: a debugger opened for one afterwards would
    /// wait for ever, so it is not opened.
    gone: HashSet<u64>,
}

struct Waiting {
    conn: u64,
    /// Whose it is: no one else chooses for it, or inspects it.
    principal: Option<String>,
    /// How many restarts it offers.
    restarts: usize,
}

/// An evaluation in progress, for `interrupt`.
struct Running {
    session: Option<String>,
    principal: Option<String>,
    /// Canonical bencode bytes of its request's `id`.
    id_wire: Option<Vec<u8>>,
    /// The execution of its task, and the interrupt handle of its world:
    /// a world the server moved from keeps its own.
    exec: Option<(ExecId, InterruptHandle)>,
}

/// A debugger of a task no evaluation waits for.
struct External {
    /// The subscription told.
    reply: ReplyTarget,
    task: TaskId,
    /// The task's execution, stopped if the server moves to another world.
    exec: Option<ExecId>,
}

/// An evaluation in progress, on the VM thread.
struct Evaluation {
    reply: ReplyTarget,
    task: TaskId,
    /// The exact module instance captured when the evaluation was admitted.
    module: ModuleRef,
}

/// A session's saved module state.
#[derive(Clone, Copy)]
enum SessionModule {
    Live(ModuleRef),
    /// The module retired while an evaluation ran in it.
    Retired,
}

/// An inspected value and its labelled parts (guest VM roots).
struct Shown {
    value: Value,
    parts: Vec<(String, Value)>,
}

/// State of the guest VM thread.
struct State {
    /// The interrupt handle of the world.
    interrupt: InterruptHandle,
    shared: Arc<Shared>,
    /// Weak handle to the protocol VM thread (`Server` and `Remote` hold
    /// the strong `Arc`, so guest VM closures never keep the thread alive).
    proto: std::sync::Weak<ProtoTx>,
    /// The evaluations in progress, by key.
    evals: RefCell<HashMap<u64, Evaluation>>,
    inspectors: RefCell<HashMap<Option<String>, Vec<Shown>>>,
    /// The conditions of the debuggers waiting, by id.
    conditions: RefCell<HashMap<u64, Value>>,
    /// The evaluation of each debugger, by id, from its id's making to its
    /// end: closed with it if its task ends without closing it (killed).
    debugger_evals: RefCell<HashMap<u64, u64>>,
    /// Each session's current module instance.
    modules: RefCell<HashMap<Option<String>, SessionModule>>,
    /// The debuggers of tasks no evaluation waits for, by id: the
    /// subscription told, and the task, closed with it if it ends without
    /// closing it (killed).
    external: RefCell<HashMap<u64, External>>,
    /// A new session's module (`Server::set_module`).
    default_module: std::cell::Cell<Option<ModuleRef>>,
    /// Why the world is retired (poisoned), once it is: what is asked
    /// from then on fails, and no Lisp runs.
    retired: RefCell<Option<String>>,
}

impl State {
    fn emit(&self, reply: &ReplyTarget, event: ProtoEvent) {
        if let Some(proto) = self.proto.upgrade() {
            reply.emit(&proto, event);
        }
    }

    fn error(&self, reply: &ReplyTarget, message: impl Into<String>, statuses: &[&'static str]) {
        if let Some(proto) = self.proto.upgrade() {
            reply.error(&proto, message, statuses);
        }
    }

    /// The session's current module slot, if that exact instance is still live.
    fn session_module(&self, vm: &Vm, session: &Option<String>) -> Result<u32, Error> {
        match self.modules.borrow().get(session).copied() {
            Some(SessionModule::Live(saved)) => vm.resolve_module(saved).ok_or_else(|| Error::new("session module is no longer live")),
            Some(SessionModule::Retired) => Err(Error::new("session module is no longer live")),
            None => self
                .default_module
                .get()
                .and_then(|default| vm.resolve_module(default))
                .ok_or_else(|| Error::new("default module is no longer live")),
        }
    }

    /// The module a request names with `ns` (loaded if needed), or else the
    /// session's.
    fn module(&self, vm: &mut Vm, ns: &Option<String>, session: &Option<String>) -> Result<u32, Error> {
        match ns {
            Some(ns) => vm.find_module(ns),
            None => self.session_module(vm, session),
        }
    }

    /// Like `module`, for requests that must not load files.
    fn loaded_module(&self, vm: &Vm, ns: &Option<String>, session: &Option<String>) -> Result<u32, Error> {
        match ns.as_deref().and_then(|ns| vm.loaded_module(ns)) {
            Some(m) => Ok(m),
            None => self.session_module(vm, session),
        }
    }
}

fn condition_text(vm: &mut Vm, c: &Value) -> String {
    vm.call_global("condition/report-string", std::slice::from_ref(c))
        .ok()
        .and_then(|s| vm.get::<String>(&s).ok())
        .unwrap_or_else(|| vm.repr(c))
}

/// Start an evaluation: a task of its own runs it (`%nrepl-run`), so it
/// can wait (for a debugger's choice, a process, a timer) while others go
/// on, and reports it (`finish`).
fn start_eval(vm: &mut Vm, state: &Rc<State>, name: String, source: String, ns: Option<String>, debug: u8, reply: ReplyTarget) {
    let module = match state.module(vm, &ns, &reply.session) {
        Ok(m) => m,
        Err(e) => return state.error(&reply, e.to_string(), &["namespace-not-found"]),
    };
    let Some(module_ref) = vm.module_ref(module) else {
        return state.error(&reply, "session module is no longer live", &["namespace-not-found"]);
    };
    let key = state.shared.next.fetch_add(1, Ordering::Relaxed);
    let sink = reply.clone();
    let weak_proto = state.proto.clone();
    let task = techne_vm::stdlib::make_output_port(vm, move |text| {
        if let Some(proto) = weak_proto.upgrade() {
            sink.emit(&proto, ProtoEvent::Output { target: sink.clone(), text: text.to_string() });
        }
    })
    .and_then(|port| {
        let module = vm.module_name(module);
        let args = [
            Value::fixnum(key as i64).expect("a key"),
            port,
            Value::fixnum(i64::from(debug)).expect("a small integer"),
            vm.make_string(&name)?,
            vm.make_string(&source)?,
            vm.make_string(&module)?,
        ];
        let thunk = vm.call_global("%nrepl-thunk", &args)?;
        vm.try_spawn(&thunk)
    });
    match task {
        Ok(task) => {
            let exec = vm.task_execution(&task).map(|e| (e, state.interrupt.clone()));
            let running =
                Running { session: reply.session.clone(), principal: reply.principal.clone(), id_wire: reply.id_wire.clone(), exec };
            lock(&state.shared.running).insert(key, running);
            state.evals.borrow_mut().insert(key, Evaluation { reply, task, module: module_ref });
        }
        Err(e) => state.error(&reply, e.to_string(), &[]),
    }
}

/// Report evaluation `key`: RESULT is (ok value) or (error condition),
/// TRACE where the condition was raised, MODULE the one current at its end.
fn finish(vm: &mut Vm, state: &Rc<State>, key: u64, result: &Value, trace: &[String], module: &str) {
    let Some(eval) = state.evals.borrow_mut().remove(&key) else { return };
    lock(&state.shared.running).remove(&key);
    let reply = eval.reply;
    let after = vm.module_ref(vm.current_module()).map_or(SessionModule::Retired, SessionModule::Live);
    state.modules.borrow_mut().insert(reply.session.clone(), after);
    let parts: Vec<Value> = vm.get(result).unwrap_or_default();
    match &parts[..] {
        [tag, v] if tag.symbol_name().as_deref() == Some("ok") => {
            let value = (!v.is_void()).then(|| vm.repr(v));
            state.emit(&reply, ProtoEvent::EvalValue { target: reply.clone(), value, ns: module.to_string() });
        }
        [_, condition] => {
            let message = condition_text(vm, condition);
            report_error(state, &reply, &message, trace);
        }
        _ => state.error(&reply, "the evaluation reported nothing", &[]),
    }
}

/// Report an evaluation that failed with MESSAGE, raised at TRACE.
fn report_error(state: &State, reply: &ReplyTarget, message: &str, trace: &[String]) {
    let interrupted = message == techne_vm::vm::INTERRUPTED;
    state.emit(reply, ProtoEvent::EvalError { target: reply.clone(), message: message.to_string(), trace: trace.to_vec(), interrupted });
}

/// Report the evaluations whose task ended without reporting (killed, say).
fn report_ended(vm: &mut Vm, state: &Rc<State>) {
    let tasks: Vec<(u64, TaskId)> = state.external.borrow().iter().map(|(id, e)| (*id, e.task.clone())).collect();
    for (id, task) in tasks {
        if vm.task_result(&task).is_some() {
            let _ = vm.call_global("%nrepl-forget", &[Value::fixnum(id as i64).expect("an id")]);
            debug_close(state, 0, id);
        }
    }
    let ended: Vec<(u64, Result<Value, Error>)> = {
        let evals = state.evals.borrow();
        evals.iter().filter_map(|(k, e)| vm.task_result(&e.task).map(|r| (*k, r))).collect()
    };
    for (key, result) in ended {
        let debuggers: Vec<u64> = state.debugger_evals.borrow().iter().filter(|(_, k)| **k == key).map(|(id, _)| *id).collect();
        for id in debuggers {
            let _ = vm.call_global("%nrepl-forget", &[Value::fixnum(id as i64).expect("an id")]);
            debug_close(state, key, id);
        }
        let Some(eval) = state.evals.borrow_mut().remove(&key) else { continue };
        lock(&state.shared.running).remove(&key);
        match result {
            Ok(_) => state.emit(&eval.reply, ProtoEvent::EvalValue { target: eval.reply.clone(), value: None, ns: String::new() }),
            Err(e) => report_error(state, &eval.reply, &e.msg, &[]),
        }
    }
}

/// `%nrepl-debug-open`: debugger `id` for evaluation `key`, paused on
/// `condition` with `restarts` and `trace`. False if the client has gone.
fn debug_open(
    vm: &mut Vm,
    state: &Rc<State>,
    key: u64,
    id: u64,
    condition: Value,
    restarts: &[Value],
    trace: &[String],
) -> Result<bool, Error> {
    let Some(reply) = state.evals.borrow().get(&key).map(|e| e.reply.clone()) else { return Ok(false) };
    debug_open_for(vm, state, &reply, id, condition, restarts, trace)
}

/// The client that last subscribed to debuggers, still connected.
fn subscriber(shared: &Shared) -> Option<ReplyTarget> {
    lock(&shared.subscribers).last().cloned()
}

/// Debugger `id` told to `reply`.
fn debug_open_for(
    vm: &mut Vm,
    state: &Rc<State>,
    reply: &ReplyTarget,
    id: u64,
    condition: Value,
    restarts: &[Value],
    trace: &[String],
) -> Result<bool, Error> {
    let mut described = Vec::with_capacity(restarts.len());
    for r in restarts {
        let name = vm.call_global("restart-name", std::slice::from_ref(r))?;
        let formals = vm.call_global("restart-formals", std::slice::from_ref(r))?;
        described.push((vm.repr(&name), vm.repr(&formals)));
    }
    {
        let mut debuggers = lock(&state.shared.debuggers);
        if debuggers.gone.contains(&reply.conn) {
            return Ok(false);
        }
        debuggers.waiting.insert(id, Waiting { conn: reply.conn, principal: reply.principal.clone(), restarts: restarts.len() });
    }
    let message = condition_text(vm, &condition);
    let kind = vm
        .call_global("%nrepl-condition-type", std::slice::from_ref(&condition))
        .ok()
        .and_then(|t| vm.get::<String>(&t).ok())
        .unwrap_or_default();
    state.conditions.borrow_mut().insert(id, condition);
    state.emit(
        reply,
        ProtoEvent::DebugOpen {
            target: reply.clone(),
            debug_id: id,
            condition: message,
            condition_type: kind,
            restarts: described,
            trace: trace.to_vec(),
        },
    );
    Ok(true)
}

/// `%nrepl-debug-close`: debugger `id` of evaluation `key` ended.
fn debug_close(state: &Rc<State>, key: u64, id: u64) {
    lock(&state.shared.debuggers).waiting.remove(&id);
    state.conditions.borrow_mut().remove(&id);
    state.debugger_evals.borrow_mut().remove(&id);
    if let Some(external) = state.external.borrow_mut().remove(&id) {
        state.emit(&external.reply, ProtoEvent::DebugEnd { target: external.reply.clone(), debug_id: id });
    } else if let Some(eval) = state.evals.borrow().get(&key) {
        state.emit(&eval.reply, ProtoEvent::DebugEnd { target: eval.reply.clone(), debug_id: id });
    }
}

/// Hand debugger `id` the client's choice; once only. Emits `done` (or
/// `no-debugger` + `error` + `done`) to `reply` once the guest VM applies it.
fn choose(vm: &mut Vm, state: &Rc<State>, id: u64, cmd: DebugCmd, reply: Option<ReplyTarget>) {
    if lock(&state.shared.debuggers).waiting.remove(&id).is_none() {
        if let Some(reply) = reply {
            state.error(&reply, format!("no debugger {id} is waiting"), &["no-debugger"]);
        }
        return;
    }
    let choice = match cmd {
        DebugCmd::Abort => Ok(Value::symbol("abort")),
        DebugCmd::Restart(i, args) => {
            let i = Value::fixnum(i as i64).expect("an index");
            vm.make_string(&args).and_then(|args| vm.call_global("cons", &[i, args]))
        }
    };
    let applied = choice.and_then(|c| vm.call_global("%nrepl-choose", &[Value::fixnum(id as i64).expect("an id"), c]));
    if let Some(reply) = reply {
        match applied {
            Ok(v) if v.is_truthy() => {
                state.emit(&reply, ProtoEvent::Status { target: reply.clone(), statuses: vec!["done"] });
            }
            Ok(_) => state.error(&reply, format!("no debugger {id} is waiting"), &["no-debugger"]),
            Err(e) => state.error(&reply, e.to_string(), &["no-debugger"]),
        }
    }
}

/// The user's frames where the condition a handler runs for was raised.
fn user_backtrace(vm: &Vm) -> Vec<String> {
    let mut frames: Vec<String> =
        vm.raise_backtrace().iter().take_while(|f| !f.contains(INTERNAL) && !f.starts_with("%eval-forms ")).cloned().collect();
    while frames.last().is_some_and(|f| f.starts_with("with-exception-handler (")) {
        frames.pop();
    }
    frames
}

fn is_procedure(vm: &mut Vm, v: &Value) -> bool {
    vm.call_global("procedure?", std::slice::from_ref(v)).is_ok_and(|r| r.is_truthy())
}

fn complete(vm: &mut Vm, proto: &ProtoTx, module: u32, prefix: &str, reply: &ReplyTarget) {
    let ns = vm.module_name(module);
    let candidates = vm
        .completions(module)
        .into_iter()
        .filter(|(n, _)| n.starts_with(prefix))
        .take(500)
        .map(|(name, kind)| {
            let kind = match kind {
                complete::Kind::Syntax => "special-form",
                complete::Kind::Macro => "macro",
                complete::Kind::Procedure => "function",
                complete::Kind::Variable => "var",
            };
            (name.to_string(), kind, ns.to_string())
        })
        .collect();
    reply.emit(proto, ProtoEvent::Complete { target: reply.clone(), candidates });
}

fn info(vm: &mut Vm, proto: &ProtoTx, module: u32, sym: &str, kind: &'static str, reply: &ReplyTarget) {
    let v = vm.get_global_in(module, sym);
    let proc_info = v.as_ref().filter(|v| is_procedure(vm, v)).and_then(|v| vm.procedure_info(v));
    let described = vm.describe_binding(module, sym);
    let ns = vm.module_name(module);
    if described.ends_with(": unbound") {
        reply.emit(
            proto,
            ProtoEvent::Info {
                target: reply.clone(),
                kind,
                sym: sym.to_string(),
                ns: ns.to_string(),
                found: false,
                arglists: None,
                doc: String::new(),
                file: None,
                line: 0,
                column: 0,
                params: Vec::new(),
                type_name: "",
            },
        );
        return;
    }
    let (arglists, doc, file, line, column, params) = match &proc_info {
        Some(i) if !i.native => (
            Some(format!("({})", i.params.join(" "))),
            i.doc.as_deref().unwrap_or_default().to_string(),
            i.file.as_deref().map(str::to_string),
            i.line as i64,
            i.column as i64,
            i.params.iter().map(|p| p.to_string()).collect(),
        ),
        _ => (None, described, None, 0, 0, Vec::new()),
    };
    let type_name = match (&proc_info, &v) {
        (Some(_), _) => "function",
        (None, Some(_)) => "variable",
        (None, None) if techne_vm::compiler::is_special_form(sym) => "special-form",
        _ => "macro",
    };
    reply.emit(
        proto,
        ProtoEvent::Info {
            target: reply.clone(),
            kind,
            sym: sym.to_string(),
            ns: ns.to_string(),
            found: true,
            arglists,
            doc: if kind == "eldoc" { proc_info.as_ref().and_then(|i| i.doc.as_deref()).unwrap_or_default().to_string() } else { doc },
            file,
            line,
            column,
            params,
            type_name,
        },
    );
}

/// Part `i` of `f`, or void if a failed look gave fewer.
fn field(f: &[Value], i: usize) -> Value {
    f.get(i).cloned().unwrap_or(Value::VOID)
}

/// The labelled parts of a value, for the inspector: only those shown are held.
fn parts(vm: &mut Vm, v: &Value) -> (String, Vec<(String, Value)>) {
    let numbered = |items: Vec<Value>| items.into_iter().enumerate().map(|(i, x)| (i.to_string(), x)).collect();
    fn first(items: Vec<Arg<'_>>) -> (usize, Vec<Value>) {
        (items.len(), items.iter().take(MAX_PARTS).map(Arg::value).collect())
    }
    let kind = vm.inspect(v, |a| a.kind()).ok().flatten();
    match kind {
        Some(Kind::Pair) => match vm.inspect(v, |a| a.items().map(first)).ok().flatten() {
            Some((n, items)) => (format!("list of {n} elements"), numbered(items)),
            None => {
                let f = vm.inspect(v, |a| a.fields().iter().map(Arg::value).collect::<Vec<_>>()).unwrap_or_default();
                ("pair".into(), vec![("car".into(), field(&f, 0)), ("cdr".into(), field(&f, 1))])
            }
        },
        Some(Kind::Vector) => {
            let (n, items) = vm.inspect(v, |a| first(a.fields())).unwrap_or_default();
            (format!("vector of {n} elements"), numbered(items))
        }
        Some(Kind::Record) => {
            let (name, names, fields) = vm
                .inspect(v, |a| {
                    let f = a.fields();
                    let rtd = f.first().map(Arg::fields).unwrap_or_default();
                    let names = rtd.get(1).and_then(Arg::items).unwrap_or_default().iter().map(Arg::brief).collect::<Vec<_>>();
                    (rtd.first().map(Arg::brief).unwrap_or_default(), names, first(f.get(1..).unwrap_or_default().to_vec()).1)
                })
                .unwrap_or_default();
            let parts = fields
                .into_iter()
                .enumerate()
                .map(|(i, x)| (names.get(i).cloned().unwrap_or_else(|| format!("field {}", i + 1)), x))
                .collect();
            (format!("record {name}"), parts)
        }
        Some(Kind::Rtd | Kind::Box) => {
            let f = vm.inspect(v, |a| a.fields().iter().map(Arg::value).collect::<Vec<_>>()).unwrap_or_default();
            match kind {
                Some(Kind::Rtd) => ("record type".into(), vec![("name".into(), field(&f, 0)), ("fields".into(), field(&f, 1))]),
                _ => ("box".into(), vec![("contents".into(), field(&f, 0))]),
            }
        }
        Some(Kind::Table) => {
            let alist = vm.call_global("hash-table->alist", std::slice::from_ref(v)).unwrap_or(Value::NIL);
            let (n, parts) = vm
                .inspect(&alist, |a| {
                    let entries = a.items().unwrap_or_default();
                    let parts = entries.iter().take(MAX_PARTS).filter_map(|e| match e.fields()[..] {
                        [k, v] => Some((k.brief(), v.value())),
                        _ => None,
                    });
                    (entries.len(), parts.collect())
                })
                .unwrap_or_default();
            (format!("hash table of {n} entries"), parts)
        }
        Some(Kind::Dict) => {
            let (n, parts) = vm
                .inspect(v, |a| {
                    let entries = a.dict_entries();
                    (entries.len() / 2, entries.chunks(2).take(MAX_PARTS).map(|e| (e[0].brief(), e[1].value())).collect())
                })
                .unwrap_or_default();
            (format!("dict of {n} entries"), parts)
        }
        Some(Kind::Set) => {
            let (n, items) = vm.inspect(v, |a| first(a.dict_entries())).unwrap_or_default();
            (format!("set of {n} elements"), numbered(items))
        }
        Some(Kind::Closure) => {
            let mut parts = Vec::new();
            let mut title = "procedure".to_string();
            if let Some(i) = vm.procedure_info(v) {
                title = format!("procedure {}", i.name);
                let mut text = vec![("parameters".to_string(), format!("({})", i.params.join(" ")))];
                if let Some(doc) = &i.doc {
                    text.push(("documentation".into(), doc.to_string()));
                }
                if let Some(file) = &i.file {
                    text.push(("defined at".into(), format!("{file}:{}:{}", i.line, i.column)));
                }
                for (label, s) in text {
                    if let Ok(s) = vm.make_string(&s) {
                        parts.push((label, s));
                    }
                }
            }
            let captured = vm.inspect(v, |a| first(a.fields()).1).unwrap_or_default();
            parts.extend(captured.into_iter().enumerate().map(|(i, x)| (format!("captured {}", i + 1), x)));
            (title, parts)
        }
        Some(Kind::String) => ("string".into(), Vec::new()),
        _ => {
            let ty = vm.call_global("type-of", std::slice::from_ref(v)).map(|t| vm.repr(&t)).unwrap_or_default();
            (ty, Vec::new())
        }
    }
}

fn show(vm: &mut Vm, value: Value) -> Shown {
    let (_, parts) = parts(vm, &value);
    Shown { value, parts }
}

/// Truncate `s` to at most `max_bytes` of UTF-8 on a char boundary, appending `...` when clipped.
fn clip_preview(mut s: String, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s;
    }
    let mut cut = max_bytes;
    while cut > 0 && !s.is_char_boundary(cut) {
        cut -= 1;
    }
    s.truncate(cut);
    s.push_str("...");
    s
}

fn send_view(vm: &mut Vm, proto: &ProtoTx, stack: &[Shown], reply: &ReplyTarget) {
    let Some(top) = stack.last() else {
        reply
            .emit(proto, ProtoEvent::InspectView { target: reply.clone(), title: None, value: String::new(), parts: Vec::new(), depth: 0 });
        return;
    };
    let (title, _) = parts(vm, &top.value);
    let encoded_parts = top.parts.iter().map(|(label, v)| (label.clone(), clip_preview(vm.repr(v), INSPECT_PART_LIMIT))).collect();
    reply.emit(
        proto,
        ProtoEvent::InspectView {
            target: reply.clone(),
            title: Some(title),
            value: clip_preview(vm.repr(&top.value), INSPECT_VALUE_LIMIT),
            parts: encoded_parts,
            depth: stack.len() as i64,
        },
    );
}

fn inspect(vm: &mut Vm, state: &Rc<State>, action: Inspect, reply: &ReplyTarget) {
    let key = reply.session.clone();
    match action {
        Inspect::Code(code) => {
            let module = match state.session_module(vm, &key) {
                Ok(m) => m,
                Err(e) => return state.error(reply, e.to_string(), &["namespace-not-found"]),
            };
            match vm.eval_in(module, "<inspect>", &code) {
                Ok(v) => {
                    let shown = show(vm, v);
                    state.inspectors.borrow_mut().insert(key.clone(), vec![shown]);
                }
                Err(e) => return state.error(reply, e.to_string(), &[]),
            }
        }
        Inspect::Condition(id) => match state.conditions.borrow().get(&id).cloned() {
            Some(c) => {
                let shown = show(vm, c);
                state.inspectors.borrow_mut().insert(key.clone(), vec![shown]);
            }
            None => return state.error(reply, format!("no debugger {id} is waiting"), &["no-debugger"]),
        },
        Inspect::Part(i) => {
            let part = state.inspectors.borrow().get(&key).and_then(|s| s.last()).and_then(|top| top.parts.get(i)).map(|(_, v)| v.clone());
            match part {
                Some(v) => {
                    let shown = show(vm, v);
                    state.inspectors.borrow_mut().entry(key.clone()).or_default().push(shown);
                }
                None => return state.error(reply, format!("no part {i}"), &[]),
            }
        }
        Inspect::Pop => {
            let mut inspectors = state.inspectors.borrow_mut();
            if let Some(stack) = inspectors.get_mut(&key)
                && stack.len() > 1
            {
                stack.pop();
            }
        }
    }
    let stack = state.inspectors.borrow_mut().remove(&key).unwrap_or_default();
    if let Some(proto) = state.proto.upgrade() {
        send_view(vm, &proto, &stack, reply);
    }
    state.inspectors.borrow_mut().insert(key, stack);
}

fn handle(vm: &mut Vm, state: &Rc<State>, job: Job) {
    match job {
        Job::Eval { name, source, ns, debug, reply } => start_eval(vm, state, name, source, ns, debug, reply),
        Job::Wake => {}
        Job::Complete { prefix, ns, reply } => match state.loaded_module(vm, &ns, &reply.session) {
            Ok(module) => {
                if let Some(proto) = state.proto.upgrade() {
                    complete(vm, &proto, module, &prefix, &reply);
                }
            }
            Err(e) => state.error(&reply, e.to_string(), &["namespace-not-found"]),
        },
        Job::Info { sym, kind, ns, reply } => match state.loaded_module(vm, &ns, &reply.session) {
            Ok(module) => {
                if let Some(proto) = state.proto.upgrade() {
                    info(vm, &proto, module, &sym, kind, &reply);
                }
            }
            Err(e) => state.error(&reply, e.to_string(), &["namespace-not-found"]),
        },
        Job::Inspect { action, reply } => inspect(vm, state, action, &reply),
        Job::CloseSession(s) => {
            let s = Some(s);
            state.inspectors.borrow_mut().remove(&s);
            state.modules.borrow_mut().remove(&s);
        }
        Job::Debug { id, cmd, reply } => choose(vm, state, id, cmd, reply),
    }
}

/// The nREPL service of a world someone else drives: [`Server::install`]
/// it, then in turn [`Server::poll`], a slice of the world's tasks, and
/// [`Server::reap`]. Serve the network side ([`Remote::serve`]) on another
/// thread.
pub struct Server {
    rx: std::sync::mpsc::Receiver<Job>,
    /// Keeps the protocol VM thread alive across `Server::replace` and until
    /// `Server` and all `Remote`s are dropped (never stored strongly in `State`
    /// so guest VM closures cannot extend its lifetime).
    proto: Arc<ProtoTx>,
    state: Rc<State>,
}

/// The network side of a [`Server`], which can be sent to another thread.
#[derive(Clone)]
pub struct Remote {
    shared: Arc<Shared>,
    proto: Arc<ProtoTx>,
}

impl Server {
    /// Install the service into `vm`: its guest eval/restart kernel in the
    /// root module and an isolated host-side protocol VM running
    /// `(techne nrepl)` + `(techne bencode)` with `Grants::NONE`.
    pub fn install(vm: &mut Vm, wake: impl Fn() + Send + Sync + 'static) -> Result<Server, Error> {
        Self::install_inner(vm, wake).map(|(server, _)| server)
    }

    fn install_inner(vm: &mut Vm, wake: impl Fn() + Send + Sync + 'static) -> Result<(Server, std::thread::JoinHandle<()>), Error> {
        let (jobs, rx) = std::sync::mpsc::channel();
        let queue = Arc::new(ProtoQueue::new());
        let proto = Arc::new(ProtoTx::new(queue.clone(), MAX_PENDING_INPUT_BYTES));
        let shared = Arc::new(Shared {
            jobs: Mutex::new(jobs),
            wake: Box::new(wake),
            sessions: Mutex::new(HashMap::new()),
            subscribers: Mutex::default(),
            running: Mutex::default(),
            debuggers: Mutex::default(),
            next: AtomicU64::new(1),
        });
        let state = attach(vm, shared.clone(), Arc::downgrade(&proto))?;
        let handle = spawn_proto(shared, queue)?;
        Ok((Server { rx, proto, state }, handle))
    }

    /// Move the service to `vm`, a world in place of the one it was in:
    /// the isolated protocol VM, clients, and sessions stay intact while
    /// work running in the previous world fails with `why`.
    pub fn replace(self, vm: &mut Vm, why: &str) -> Result<Server, (Server, Error)> {
        let state = match attach(vm, self.state.shared.clone(), Arc::downgrade(&self.proto)) {
            Ok(state) => state,
            Err(e) => return Err((self, e)),
        };
        if self.state.retired.borrow().is_none() {
            retire(&self.state, why.to_string());
        }
        Ok(Server { rx: self.rx, proto: self.proto, state })
    }

    /// Evaluate in `module` from now on where a request names none and its
    /// session has not changed module (`in-module`): `user` until then.
    pub fn set_module(&self, module: ModuleRef) {
        self.state.default_module.set(Some(module));
    }

    /// The network side, to serve from another thread.
    pub fn remote(&self) -> Remote {
        Remote { shared: self.state.shared.clone(), proto: self.proto.clone() }
    }

    /// Handle waiting requests up to a bound: returns whether more wait.
    pub fn poll(&self, vm: &mut Vm) -> bool {
        for _ in 0..JOBS_PER_POLL {
            match self.rx.try_recv() {
                Ok(job) => self.handle(vm, job),
                Err(_) => return false,
            }
        }
        true
    }

    /// Report evaluations whose tasks ended. A poisoned world retires the server.
    pub fn reap(&self, vm: &mut Vm) {
        let state = &self.state;
        if state.retired.borrow().is_none() {
            match vm.poisoned() {
                Some(why) => retire(state, format!("the world is retired: {why}")),
                None => report_ended(vm, state),
            }
        }
    }

    /// Whether the world is retired: nothing more runs in it.
    pub fn retired(&self) -> bool {
        self.state.retired.borrow().is_some()
    }

    fn handle(&self, vm: &mut Vm, job: Job) {
        match &*self.state.retired.borrow() {
            Some(why) => {
                if let Some(reply) = job.reply() {
                    reply.error(&self.proto, why.clone(), &[]);
                }
            }
            None => handle(vm, &self.state, job),
        }
    }

    fn wait(&self, vm: &mut Vm, until: Option<Instant>) -> bool {
        let job = match until {
            Some(at) => match self.rx.recv_timeout(at.saturating_duration_since(Instant::now())) {
                Ok(job) => job,
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => return true,
                Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => return false,
            },
            None => match self.rx.recv() {
                Ok(job) => job,
                Err(_) => return false,
            },
        };
        self.handle(vm, job);
        true
    }
}

/// Attach the service's guest-side state, natives, and minimal kernel to `vm`.
fn attach(vm: &mut Vm, shared: Arc<Shared>, proto: std::sync::Weak<ProtoTx>) -> Result<Rc<State>, Error> {
    let state = Rc::new(State {
        shared,
        proto,
        interrupt: vm.interrupt_handle(),
        evals: RefCell::new(HashMap::new()),
        inspectors: RefCell::new(HashMap::new()),
        conditions: RefCell::new(HashMap::new()),
        debugger_evals: RefCell::new(HashMap::new()),
        modules: RefCell::new(HashMap::new()),
        default_module: std::cell::Cell::new(vm.module_ref(USER_MODULE)),
        external: RefCell::new(HashMap::new()),
        retired: RefCell::new(None),
    });
    let s = state.clone();
    techne_vm::procedures! { vm;
        #[vm]
        "(%nrepl-done key result trace module)" => move |vm: &mut Vm, key: i64, result: Value, trace: Vec<String>, module: String| {
            finish(vm, &s, key as u64, &result, &trace, &module);
        };
    }
    techne_vm::procedures! { vm;
        #[vm]
        "(%nrepl-backtrace)" => |vm: &mut Vm| -> Vec<String> { user_backtrace(vm) };
    }
    let s = state.clone();
    techne_vm::procedures! { vm;
        #[vm]
        "(%nrepl-debug-id key)" => move |_vm: &mut Vm, key: i64| -> i64 {
            let id = s.shared.next.fetch_add(1, Ordering::Relaxed);
            s.debugger_evals.borrow_mut().insert(id, key as u64);
            id as i64
        };
    }
    let s = state.clone();
    techne_vm::procedures! { vm;
        #[vm]
        "(%nrepl-debug-open id condition restarts trace)" =>
            move |vm: &mut Vm, id: i64, c: Value, restarts: Vec<Value>, trace: Vec<String>| -> Result<bool, Error> {
                let Some(key) = s.debugger_evals.borrow().get(&(id as u64)).copied() else { return Ok(false) };
                debug_open(vm, &s, key, id as u64, c, &restarts, &trace)
            };
    }
    let s = state.clone();
    techne_vm::procedures! { vm;
        #[vm]
        "(%nrepl-debug-request-open id condition restarts)" =>
            move |vm: &mut Vm, id: i64, c: Value, restarts: Vec<Value>| -> Result<Value, Error> {
                if s.retired.borrow().is_some() {
                    return Ok(Value::FALSE);
                }
                let (Some(reply), Some(task)) = (subscriber(&s.shared), vm.running_task()) else { return Ok(Value::FALSE) };
                let Some(default) = s.default_module.get().and_then(|m| vm.resolve_module(m)) else {
                    return Ok(Value::FALSE);
                };
                let trace = user_backtrace(vm);
                let exec = vm.task_execution(&task);
                s.external.borrow_mut().insert(id as u64, External { reply: reply.clone(), task, exec });
                if !debug_open_for(vm, &s, &reply, id as u64, c, &restarts, &trace)? {
                    return Ok(Value::FALSE);
                }
                let module = vm.module_name(default);
                vm.make_string(&module)
            };
    }
    let s = state.clone();
    let s_in = state.clone();
    techne_vm::procedures! { vm;
        #[vm]
        "(%nrepl-debug-close key id)" => move |_vm: &mut Vm, key: i64, id: i64| { debug_close(&s, key as u64, id as u64); };
        #[vm]
        "(%nrepl-in-module key)" => move |vm: &mut Vm, key: i64| -> Result<bool, Error> {
            if vm.caller_source_name() != Some(INTERNAL) {
                return Err(Error::new("%nrepl-in-module: restricted to nREPL"));
            }
            let key = key as u64;
            let Some(module_ref) = s_in.evals.borrow().get(&key).map(|e| e.module) else {
                return Ok(false);
            };
            match vm.resolve_module(module_ref) {
                Some(m) => {
                    vm.set_current_module(m);
                    Ok(true)
                }
                None => {
                    if let Some(eval) = s_in.evals.borrow_mut().remove(&key) {
                        lock(&s_in.shared.running).remove(&key);
                        s_in.error(&eval.reply, "session module is no longer live", &["namespace-not-found"]);
                    }
                    Ok(false)
                }
            }
        };
        #[vm]
        "(%nrepl-eval-in module name source)" => |vm: &mut Vm, module: String, name: String, source: String| -> Result<Value, Error> {
            if vm.caller_source_name() != Some(INTERNAL) {
                return Err(Error::new("%nrepl-eval-in: restricted to nREPL"));
            }
            let m = vm.find_module(&module)?;
            vm.eval_in(m, &name, &source)
        };
    }
    // In the root module, so `*1` and the helpers are seen from every module.
    vm.eval_in(ROOT_MODULE, INTERNAL, LISP)?;
    Ok(state)
}

/// Retire the server: debuggers closed and evaluations failed, without
/// running Lisp in the guest VM.
fn retire(state: &Rc<State>, why: String) {
    let external: Vec<(u64, Option<ExecId>)> = state.external.borrow().iter().map(|(id, e)| (*id, e.exec)).collect();
    for (id, exec) in external {
        if let Some(exec) = exec {
            state.interrupt.stop(exec, Stop::Break);
        }
        debug_close(state, 0, id);
    }
    let debuggers: Vec<(u64, u64)> = state.debugger_evals.borrow().iter().map(|(id, key)| (*id, *key)).collect();
    for (id, key) in debuggers {
        debug_close(state, key, id);
    }
    for (_, eval) in state.evals.borrow_mut().drain() {
        state.error(&eval.reply, why.clone(), &[]);
    }
    lock(&state.shared.running).clear();
    *state.retired.borrow_mut() = Some(why);
}

// --- Isolated protocol VM host (`(techne nrepl)` + `(techne bencode)`) ---

fn spawn_proto(shared: Arc<Shared>, queue: Arc<ProtoQueue>) -> Result<std::thread::JoinHandle<()>, Error> {
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let handle = std::thread::Builder::new()
        .name("techne-nrepl-proto".into())
        .spawn(move || proto_thread(shared, queue, ready_tx))
        .map_err(|e| Error::new(format!("nREPL protocol thread: {e}")))?;
    ready_rx.recv().map_err(|_| Error::new("nREPL protocol VM did not start"))?.map_err(Error::new)?;
    Ok(handle)
}

fn session_id(shared: &Shared) -> String {
    let n = shared.next.fetch_add(1, Ordering::Relaxed);
    let t = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    format!("{:08x}-{:04x}-{:012x}", (t >> 32) as u32, n as u16, t as u64 & 0xffff_ffff_ffff)
}

fn conn_target(
    conns: &RefCell<HashMap<u64, ConnState>>,
    shared: &Shared,
    conn: u64,
    id_wire: Option<Bytes>,
    session: Option<String>,
) -> Option<ReplyTarget> {
    let principal = conns.borrow().get(&conn)?.principal.clone();
    if !shared.session_allowed(&session, &principal) {
        return None;
    }
    Some(ReplyTarget { conn, id_wire: id_wire.map(|b| b.0), session, principal })
}

fn mark_conn_gone(shared: &Shared, conn: u64) -> Vec<u64> {
    let mut debuggers = lock(&shared.debuggers);
    debuggers.gone.insert(conn);
    lock(&shared.subscribers).retain(|r| r.conn != conn);
    debuggers.waiting.iter().filter(|(_, w)| w.conn == conn).map(|(id, _)| *id).collect()
}

fn disconnect_conn(conns: &RefCell<HashMap<u64, ConnState>>, shared: &Shared, conn: u64) {
    conns.borrow_mut().remove(&conn);
    for id in mark_conn_gone(shared, conn) {
        shared.post(Job::Debug { id, cmd: DebugCmd::Abort, reply: None });
    }
}

fn close_input_conn(conns: &RefCell<HashMap<u64, ConnState>>, shared: &Shared, conn: u64) {
    for id in mark_conn_gone(shared, conn) {
        shared.post(Job::Debug { id, cmd: DebugCmd::Abort, reply: None });
    }
    let close_now = match conns.borrow_mut().get_mut(&conn) {
        Some(st) => {
            st.read_eof = true;
            st.pending == 0
        }
        None => false,
    };
    if close_now {
        disconnect_conn(conns, shared, conn);
    }
}

fn post_tracked(conns: &RefCell<HashMap<u64, ConnState>>, shared: &Shared, conn: u64, job: Job) {
    shared.post(job);
    if let Some(st) = conns.borrow_mut().get_mut(&conn) {
        st.pending += 1;
    }
}

fn make_proto_vm(shared: &Arc<Shared>, conns: &Rc<RefCell<HashMap<u64, ConnState>>>) -> Result<(Vm, Value), Error> {
    let mut vm = Vm::with_grants(Grants::NONE);
    let lisp_dir = techne_vm::library::lisp_dir();
    vm.confine_reading(lisp_dir)?;
    // Grant `Loading` solely while loading Techne's own protocol libraries
    // from `lisp_dir`, then revoke it so runtime handles messages with NONE.
    vm.set_grant(Capability::Loading, true);
    let loaded = vm
        .find_module(&lisp_dir.join("techne/nrepl.sld").to_string_lossy())
        .and_then(|_| vm.eval_in(USER_MODULE, "<nrepl-proto>", "(import (techne nrepl))"));
    vm.set_grant(Capability::Loading, false);
    loaded?;

    let c = conns.clone();
    let s = shared.clone();
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-send conn bytes)" => move |_vm: &mut Vm, conn: i64, bytes: Bytes| {
            let conn = conn as u64;
            let failed = {
                let borrow = c.borrow();
                match borrow.get(&conn) {
                    Some(state) => state.out.send(bytes.0).is_err(),
                    None => false,
                }
            };
            if failed {
                disconnect_conn(&c, &s, conn);
            }
        };
    }
    let s = shared.clone();
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-next-session-id)" => move |_vm: &mut Vm| -> String { session_id(&s) };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-register-session conn session)" => move |_vm: &mut Vm, conn: i64, session: String| -> bool {
            let Some(principal) = c.borrow().get(&(conn as u64)).map(|st| st.principal.clone()) else { return false };
            let mut sessions = lock(&s.sessions);
            if principal.is_some() && sessions.values().filter(|owner| *owner == &principal).count() >= SESSIONS {
                return false;
            }
            sessions.insert(session, principal);
            true
        };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-close-session conn session)" => move |_vm: &mut Vm, conn: i64, session: String| {
            let Some(principal) = c.borrow().get(&(conn as u64)).map(|st| st.principal.clone()) else { return };
            let mut sessions = lock(&s.sessions);
            if sessions.get(&session) == Some(&principal) {
                sessions.remove(&session);
                drop(sessions);
                s.post(Job::CloseSession(session));
            }
        };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        "(%host-eval conn id-wire session name source ns debug)" =>
            move |conn: i64, id_wire: Option<Bytes>, session: Option<String>, name: String, source: String, ns: Option<String>, debug: i64| {
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return };
                post_tracked(&c, &s, conn as u64, Job::Eval { name, source, ns, debug: debug.clamp(0, 2) as u8, reply });
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-interrupt conn session iid-wire)" =>
            move |_vm: &mut Vm, conn: i64, session: Option<String>, iid_wire: Option<Bytes>| -> Value {
                let Some(principal) = c.borrow().get(&(conn as u64)).map(|st| st.principal.clone()) else {
                    return Value::symbol("session-idle");
                };
                if !s.session_allowed(&session, &principal) {
                    return Value::symbol("session-idle");
                }
                let exec = {
                    let running = lock(&s.running);
                    let mine: Vec<&Running> = running.values().filter(|r| r.session == session && r.principal == principal).collect();
                    match iid_wire.as_ref().map(|b| b.0.as_slice()) {
                        Some(wanted) => match mine.iter().find(|r| r.id_wire.as_deref() == Some(wanted)) {
                            Some(r) => Ok(r.exec.clone()),
                            None if mine.is_empty() => Err("session-idle"),
                            None => Err("interrupt-id-mismatch"),
                        },
                        None => mine.last().map(|r| r.exec.clone()).ok_or("session-idle"),
                    }
                };
                match exec {
                    Ok(exec) => {
                        if let Some((exec, interrupt)) = exec {
                            interrupt.stop(exec, Stop::Break);
                        }
                        Value::symbol("ok")
                    }
                    Err(why) => Value::symbol(why),
                }
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-complete conn id-wire session prefix ns)" =>
            move |_vm: &mut Vm, conn: i64, id_wire: Option<Bytes>, session: Option<String>, prefix: String, ns: Option<String>| {
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return };
                post_tracked(&c, &s, conn as u64, Job::Complete { prefix, ns, reply });
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        "(%host-info conn id-wire session kind sym ns)" =>
            move |conn: i64, id_wire: Option<Bytes>, session: Option<String>, kind: String, sym: String, ns: Option<String>| {
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return };
                let kind = match kind.as_str() {
                    "lookup" => "lookup",
                    "info" => "info",
                    _ => "eldoc",
                };
                post_tracked(&c, &s, conn as u64, Job::Info { sym, kind, ns, reply });
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-inspect-code conn id-wire session code)" =>
            move |_vm: &mut Vm, conn: i64, id_wire: Option<Bytes>, session: Option<String>, code: String| {
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return };
                post_tracked(&c, &s, conn as u64, Job::Inspect { action: Inspect::Code(code), reply });
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-inspect-part conn id-wire session index)" =>
            move |_vm: &mut Vm, conn: i64, id_wire: Option<Bytes>, session: Option<String>, index: i64| {
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return };
                if let Ok(index) = usize::try_from(index) {
                    post_tracked(&c, &s, conn as u64, Job::Inspect { action: Inspect::Part(index), reply });
                }
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-inspect-pop conn id-wire session)" =>
            move |_vm: &mut Vm, conn: i64, id_wire: Option<Bytes>, session: Option<String>| {
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return };
                post_tracked(&c, &s, conn as u64, Job::Inspect { action: Inspect::Pop, reply });
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-inspect-condition conn id-wire session debug-id)" =>
            move |_vm: &mut Vm, conn: i64, id_wire: Option<Bytes>, session: Option<String>, debug_id: i64| -> bool {
                if debug_id < 0 {
                    return false;
                }
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return false };
                let allowed = lock(&s.debuggers)
                    .waiting
                    .get(&(debug_id as u64))
                    .is_some_and(|w| w.principal == reply.principal);
                if allowed {
                    post_tracked(&c, &s, conn as u64, Job::Inspect { action: Inspect::Condition(debug_id as u64), reply });
                    true
                } else {
                    false
                }
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-debug-subscribe conn id-wire session)" =>
            move |_vm: &mut Vm, conn: i64, id_wire: Option<Bytes>, session: Option<String>| {
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return };
                let mut subscribers = lock(&s.subscribers);
                subscribers.retain(|r| r.conn != reply.conn);
                subscribers.push(reply);
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-debugger-restarts conn debug-id)" => move |_vm: &mut Vm, conn: i64, debug_id: i64| -> Value {
            if debug_id < 0 {
                return Value::FALSE;
            }
            let Some(principal) = c.borrow().get(&(conn as u64)).map(|st| st.principal.clone()) else {
                return Value::FALSE;
            };
            lock(&s.debuggers)
                .waiting
                .get(&(debug_id as u64))
                .filter(|w| w.principal == principal)
                .and_then(|w| Value::fixnum(w.restarts as i64))
                .unwrap_or(Value::FALSE)
        };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        "(%host-debug-choose conn id-wire session debug-id restart args)" =>
            move |conn: i64, id_wire: Option<Bytes>, session: Option<String>, debug_id: i64, restart: Option<i64>, args: String| -> bool {
                if debug_id < 0 {
                    return false;
                }
                let Some(reply) = conn_target(&c, &s, conn as u64, id_wire, session) else { return false };
                let restarts = lock(&s.debuggers)
                    .waiting
                    .get(&(debug_id as u64))
                    .filter(|w| w.principal == reply.principal)
                    .map(|w| w.restarts);
                let Some(restarts) = restarts else { return false };
                let cmd = match restart {
                    None => DebugCmd::Abort,
                    Some(index) => match usize::try_from(index) {
                        Ok(i) if i < restarts => DebugCmd::Restart(i, args),
                        _ => return false,
                    },
                };
                post_tracked(&c, &s, conn as u64, Job::Debug { id: debug_id as u64, cmd, reply: Some(reply) });
                true
            };
    }
    let (c, s) = (conns.clone(), shared.clone());
    techne_vm::procedures! { vm;
        #[vm]
        "(%host-disconnect conn)" => move |_vm: &mut Vm, conn: i64| {
            disconnect_conn(&c, &s, conn as u64);
        };
    }

    let srv = vm.eval_in(
        USER_MODULE,
        "<nrepl-proto>",
        "(make-nrepl-server
           (dict 'send %host-send
                 'next-session-id %host-next-session-id
                 'register-session %host-register-session
                 'close-session %host-close-session
                 'eval %host-eval
                 'interrupt %host-interrupt
                 'complete %host-complete
                 'info %host-info
                 'inspect-code %host-inspect-code
                 'inspect-part %host-inspect-part
                 'inspect-pop %host-inspect-pop
                 'inspect-condition %host-inspect-condition
                 'debug-subscribe %host-debug-subscribe
                 'debugger-restarts %host-debugger-restarts
                 'debug-choose %host-debug-choose
                 'disconnect %host-disconnect))",
    )?;
    Ok((vm, srv))
}

fn opt_string(vm: &mut Vm, s: Option<&str>) -> Result<Value, Error> {
    match s {
        Some(s) => vm.make_string(s),
        None => Ok(Value::FALSE),
    }
}

fn opt_bytes(vm: &mut Vm, b: Option<&[u8]>) -> Result<Value, Error> {
    match b {
        Some(b) => vm.make_bytevector(b),
        None => Ok(Value::FALSE),
    }
}

fn string_list(vm: &mut Vm, items: &[String]) -> Result<Value, Error> {
    let vals: Vec<Value> = items.iter().map(|s| vm.make_string(s)).collect::<Result<_, _>>()?;
    vm.make_list(&vals)
}

fn string_pair_list(vm: &mut Vm, items: &[(String, String)]) -> Result<Value, Error> {
    let pairs: Vec<Value> = items
        .iter()
        .map(|(a, b)| {
            let a = vm.make_string(a)?;
            let b = vm.make_string(b)?;
            vm.make_list(&[a, b])
        })
        .collect::<Result<_, _>>()?;
    vm.make_list(&pairs)
}

fn target_args(vm: &mut Vm, target: &ReplyTarget) -> Result<[Value; 3], Error> {
    Ok([
        Value::fixnum(target.conn as i64).expect("conn id"),
        opt_bytes(vm, target.id_wire.as_deref())?,
        opt_string(vm, target.session.as_deref())?,
    ])
}

fn emit_proto_event(vm: &mut Vm, srv: &Value, event: ProtoEvent) -> Result<(), Error> {
    match event {
        ProtoEvent::Output { target, text } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let text = vm.make_string(&text)?;
            vm.call_global("nrepl-emit-output!", &[srv.clone(), conn, id, sess, text])?;
        }
        ProtoEvent::EvalValue { target, value, ns } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let value = opt_string(vm, value.as_deref())?;
            let ns = vm.make_string(&ns)?;
            vm.call_global("nrepl-emit-eval-value!", &[srv.clone(), conn, id, sess, value, ns])?;
        }
        ProtoEvent::EvalError { target, message, trace, interrupted } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let message = vm.make_string(&message)?;
            let trace = string_list(vm, &trace)?;
            vm.call_global("nrepl-emit-eval-error!", &[srv.clone(), conn, id, sess, message, trace, Value::bool(interrupted)])?;
        }
        ProtoEvent::Status { target, statuses } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let status_vals: Vec<Value> = statuses.iter().map(|s| vm.make_string(s)).collect::<Result<_, _>>()?;
            let statuses = vm.make_list(&status_vals)?;
            vm.call_global("nrepl-emit-status!", &[srv.clone(), conn, id, sess, statuses])?;
        }
        ProtoEvent::Error { target, message, statuses } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let message = vm.make_string(&message)?;
            let status_vals: Vec<Value> = statuses.iter().map(|s| vm.make_string(s)).collect::<Result<_, _>>()?;
            let statuses = vm.make_list(&status_vals)?;
            vm.call_global("nrepl-emit-error!", &[srv.clone(), conn, id, sess, message, statuses])?;
        }
        ProtoEvent::Complete { target, candidates } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let items: Vec<Value> = candidates
                .iter()
                .map(|(name, kind, ns)| {
                    let name = vm.make_string(name)?;
                    let kind = vm.make_string(kind)?;
                    let ns = vm.make_string(ns)?;
                    vm.make_list(&[name, kind, ns])
                })
                .collect::<Result<_, _>>()?;
            let list = vm.make_list(&items)?;
            vm.call_global("nrepl-emit-completions!", &[srv.clone(), conn, id, sess, list])?;
        }
        ProtoEvent::Info { target, kind, sym, ns, found, arglists, doc, file, line, column, params, type_name } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let args = [
                srv.clone(),
                conn,
                id,
                sess,
                vm.make_string(kind)?,
                vm.make_string(&sym)?,
                vm.make_string(&ns)?,
                Value::bool(found),
                opt_string(vm, arglists.as_deref())?,
                vm.make_string(&doc)?,
                opt_string(vm, file.as_deref())?,
                vm.make_int(line)?,
                vm.make_int(column)?,
                string_list(vm, &params)?,
                vm.make_string(type_name)?,
            ];
            vm.call_global("nrepl-emit-info!", &args)?;
        }
        ProtoEvent::InspectView { target, title, value, parts, depth } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let args = [
                srv.clone(),
                conn,
                id,
                sess,
                opt_string(vm, title.as_deref())?,
                vm.make_string(&value)?,
                string_pair_list(vm, &parts)?,
                vm.make_int(depth)?,
            ];
            vm.call_global("nrepl-emit-inspect-view!", &args)?;
        }
        ProtoEvent::DebugOpen { target, debug_id, condition, condition_type, restarts, trace } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let args = [
                srv.clone(),
                conn,
                id,
                sess,
                vm.make_int(debug_id as i64)?,
                vm.make_string(&condition)?,
                vm.make_string(&condition_type)?,
                string_pair_list(vm, &restarts)?,
                string_list(vm, &trace)?,
            ];
            vm.call_global("nrepl-emit-debug-open!", &args)?;
        }
        ProtoEvent::DebugEnd { target, debug_id } => {
            let [conn, id, sess] = target_args(vm, &target)?;
            let did = vm.make_int(debug_id as i64)?;
            vm.call_global("nrepl-emit-debug-end!", &[srv.clone(), conn, id, sess, did])?;
        }
    }
    Ok(())
}

fn proto_thread(shared: Arc<Shared>, queue: Arc<ProtoQueue>, ready_tx: std::sync::mpsc::Sender<Result<(), String>>) {
    let conns: Rc<RefCell<HashMap<u64, ConnState>>> = Rc::default();
    let (mut vm, srv) = match make_proto_vm(&shared, &conns) {
        Ok(pair) => {
            let _ = ready_tx.send(Ok(()));
            pair
        }
        Err(e) => {
            let _ = ready_tx.send(Err(e.to_string()));
            return;
        }
    };
    while let Some(msg) = queue.recv() {
        match msg {
            ProtoMsg::Ctrl(ProtoCtrl::Connect { conn, principal, out, close }) => {
                conns.borrow_mut().insert(conn, ConnState { principal, out, read_eof: false, pending: 0, _close: close });
            }
            ProtoMsg::Input(ProtoInput::Bytes { conn, data, _permit }) => {
                let Some(principal) = conns.borrow().get(&conn).map(|st| st.principal.clone()) else { continue };
                let ok = (|| -> Result<bool, Error> {
                    let principal_val = opt_string(&mut vm, principal.as_deref())?;
                    let chunk = vm.make_bytevector(&data)?;
                    let res = vm.call_global(
                        "nrepl-handle-bytes!",
                        &[srv.clone(), Value::fixnum(conn as i64).expect("conn id"), principal_val, chunk],
                    )?;
                    Ok(res.is_truthy())
                })()
                .unwrap_or(false);
                if !ok {
                    let _ = vm.call_global("nrepl-disconnect!", &[srv.clone(), Value::fixnum(conn as i64).expect("conn id")]);
                }
            }
            ProtoMsg::Input(ProtoInput::ReadEof { conn }) => {
                if !conns.borrow().contains_key(&conn) {
                    continue;
                }
                let _ = vm.call_global("nrepl-close-input!", &[srv.clone(), Value::fixnum(conn as i64).expect("conn id")]);
                close_input_conn(&conns, &shared, conn);
            }
            ProtoMsg::Ctrl(ProtoCtrl::Disconnect { conn }) => {
                let _ = vm.call_global("nrepl-disconnect!", &[srv.clone(), Value::fixnum(conn as i64).expect("conn id")]);
            }
            ProtoMsg::Ctrl(ProtoCtrl::Event(event)) => {
                let conn = event.conn();
                let terminal = event.is_terminal();
                let _ = emit_proto_event(&mut vm, &srv, *event);
                if terminal {
                    let close_now = match conns.borrow_mut().get_mut(&conn) {
                        Some(st) => {
                            st.pending = st.pending.saturating_sub(1);
                            st.read_eof && st.pending == 0
                        }
                        None => false,
                    };
                    if close_now {
                        disconnect_conn(&conns, &shared, conn);
                    }
                }
            }
        }
    }
}

// --- Tokio transport boundary ---

impl Remote {
    /// Serve nREPL on `addr` (e.g. "127.0.0.1:7888"; port 0 picks one).
    pub fn serve(self, addr: &str, ready: impl FnOnce(std::net::SocketAddr)) -> std::io::Result<()> {
        let Remote { shared: _, proto } = self;
        techne_process::runtime().block_on(async {
            let listener = tokio::net::TcpListener::bind(addr).await?;
            ready(listener.local_addr()?);
            loop {
                let (stream, _) = listener.accept().await?;
                let _ = stream.set_nodelay(true);
                tokio::spawn(connection(stream, proto.clone(), NEXT_CONNECTION.fetch_add(1, Ordering::Relaxed), None));
            }
        })
    }

    /// Serve one client on `stream`, a connection relayed from elsewhere.
    pub fn serve_stream(&self, stream: impl AsyncRead + AsyncWrite + Send + 'static) {
        self.serve_stream_as(stream, None)
    }

    /// [`Remote::serve_stream`], for `principal` if given.
    pub fn serve_stream_as(&self, stream: impl AsyncRead + AsyncWrite + Send + 'static, principal: Option<String>) {
        let proto = self.proto.clone();
        techne_process::runtime().spawn(connection(stream, proto, NEXT_CONNECTION.fetch_add(1, Ordering::Relaxed), principal));
    }

    /// Have the world's owner poll, as a request arriving does.
    fn wake(&self) {
        self.shared.post(Job::Wake);
    }
}

/// The number of the next client connected, whichever way.
static NEXT_CONNECTION: AtomicU64 = AtomicU64::new(1);

async fn connection(stream: impl AsyncRead + AsyncWrite + Send + 'static, proto: Arc<ProtoTx>, conn: u64, principal: Option<String>) {
    let (mut r, mut w) = tokio::io::split(stream);
    let (out, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
    let (close_tx, close_rx) = oneshot::channel::<()>();
    proto.send_ctrl(ProtoCtrl::Connect { conn, principal, out, close: close_tx });
    let writer_proto = proto.clone();
    let writer = tokio::spawn(async move {
        let mut failed = false;
        while let Some(bytes) = rx.recv().await {
            if w.write_all(&bytes).await.is_err() {
                failed = true;
                break;
            }
        }
        if failed {
            writer_proto.send_ctrl(ProtoCtrl::Disconnect { conn });
        } else {
            let _ = w.shutdown().await;
        }
    });
    let mut chunk = vec![0u8; READ_CHUNK_SIZE];
    tokio::pin!(close_rx);
    let read_eof = loop {
        tokio::select! {
            _ = &mut close_rx => break false,
            res = r.read(&mut chunk) => match res {
                Ok(0) => break true,
                Err(_) => break false,
                Ok(n) => {
                    let permit = tokio::select! {
                        _ = &mut close_rx => break false,
                        permit = proto.input_budget.clone().acquire_many_owned(n as u32) => match permit {
                            Ok(permit) => permit,
                            Err(_) => break false,
                        },
                    };
                    proto.send_input(ProtoInput::Bytes { conn, data: chunk[..n].to_vec(), _permit: permit });
                }
            }
        }
    };
    if read_eof {
        proto.send_input(ProtoInput::ReadEof { conn });
    } else {
        proto.send_ctrl(ProtoCtrl::Disconnect { conn });
    }
    let _ = writer.await;
}

/// The server's own world, on its thread.
fn vm_thread(remote_tx: std::sync::mpsc::Sender<Remote>) {
    let mut vm = Vm::with_grants(Grants::ALL.without(Capability::HostControl));
    crate::install(&mut vm).expect("node library");
    let remote: Arc<std::sync::OnceLock<Remote>> = Arc::default();
    let woken = remote.clone();
    vm.set_wake_notifier(move || {
        if let Some(r) = woken.get() {
            r.wake();
        }
    });
    let server = Server::install(&mut vm, || {}).expect("nREPL helpers");
    let _ = remote.set(server.remote());
    let _ = remote_tx.send(server.remote());
    loop {
        server.poll(&mut vm);
        let progress = vm.run_tasks_for(Duration::from_millis(10));
        server.reap(&mut vm);
        if server.retired() {
            while server.wait(&mut vm, None) {}
            return;
        }
        let Ok(progress) = progress else { return };
        if matches!(progress, Progress::OutOfTime) {
            continue;
        }
        let until = vm.next_timer();
        if !server.wait(&mut vm, until) {
            return;
        }
    }
}

/// Serve nREPL on `addr` (e.g. "127.0.0.1:7888"; port 0 picks one), with
/// a world of its own on a thread of its own.
pub fn serve(addr: &str, ready: impl FnOnce(std::net::SocketAddr)) -> std::io::Result<()> {
    start()?.serve(addr, ready)
}

/// A server with a world of its own on a thread of its own, serving no one yet.
pub fn start() -> std::io::Result<Remote> {
    let (remote_tx, remote_rx) = std::sync::mpsc::channel();
    std::thread::Builder::new().name("techne-nrepl-vm".into()).spawn(move || vm_thread(remote_tx))?;
    remote_rx.recv().map_err(|_| std::io::Error::other("the VM did not start"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proto_thread_survives_replace_and_exits_after_server_and_remote_drop() {
        let mut vm1 = Vm::with_grants(Grants::NONE);
        let (server, handle) = Server::install_inner(&mut vm1, || {}).unwrap();
        let remote = server.remote();

        let mut vm2 = Vm::with_grants(Grants::NONE);
        let server = server.replace(&mut vm2, "replaced").map_err(|(_, e)| e).unwrap();
        assert!(!handle.is_finished(), "protocol thread must survive Server::replace");

        drop(server);
        std::thread::sleep(Duration::from_millis(50));
        assert!(!handle.is_finished(), "protocol thread must stay alive while Remote exists");

        drop(remote);
        let deadline = Instant::now() + Duration::from_secs(2);
        while !handle.is_finished() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(handle.is_finished(), "protocol thread did not exit after Server and Remote dropped");
        handle.join().unwrap();
    }

    #[test]
    fn proto_queue_prioritizes_ctrl_over_full_input_budget() {
        let queue = Arc::new(ProtoQueue::new());
        let tx = ProtoTx::new(queue.clone(), 8);

        let permit = tx.input_budget.clone().try_acquire_many_owned(8).unwrap();
        tx.send_input(ProtoInput::Bytes { conn: 1, data: vec![0u8; 8], _permit: permit });
        assert!(tx.input_budget.clone().try_acquire_many_owned(1).is_err(), "budget should be exhausted");

        tx.send_ctrl(ProtoCtrl::Disconnect { conn: 1 });
        assert!(matches!(queue.recv(), Some(ProtoMsg::Ctrl(ProtoCtrl::Disconnect { conn: 1 }))));

        match queue.recv() {
            Some(ProtoMsg::Input(ProtoInput::Bytes { conn: 1, data, _permit })) => {
                assert_eq!(data.len(), 8);
            }
            _ => panic!("expected queued input chunk"),
        }
        assert!(tx.input_budget.clone().try_acquire_many_owned(8).is_ok(), "permit should return after handling chunk");
    }

    #[test]
    fn inspect_view_clips_previews_before_queuing() {
        let mut vm = Vm::with_grants(Grants::NONE);
        let v = vm.eval_source(&format!("(vector \"{}\" \"{}\")", "λ".repeat(150), "a".repeat(2500))).unwrap();
        let shown = show(&mut vm, v);
        let queue = Arc::new(ProtoQueue::new());
        let tx = ProtoTx::new(queue.clone(), 64);
        let reply = ReplyTarget { conn: 1, id_wire: None, session: None, principal: None };
        send_view(&mut vm, &tx, &[shown], &reply);

        let Some(ProtoMsg::Ctrl(ProtoCtrl::Event(ev))) = queue.recv() else { panic!("expected InspectView") };
        let ProtoEvent::InspectView { parts, value, .. } = *ev else { panic!("expected InspectView") };
        assert_eq!(value.len(), INSPECT_VALUE_LIMIT + 3);
        assert!(value.ends_with("..."));
        assert_eq!(parts.len(), 2);
        // Leading quote + 99 two-byte lambdas = 199 bytes <= 200.
        assert_eq!(parts[0].1, format!("\"{}...", "λ".repeat(99)));
        assert_eq!(parts[1].1.len(), INSPECT_PART_LIMIT + 3);
        assert!(parts[1].1.ends_with("..."));
    }
}
