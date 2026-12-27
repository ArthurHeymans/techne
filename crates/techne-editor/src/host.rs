//! The runtime on its own thread (`Runtime::serve`), shared by the
//! frontends attached to it, each through a `Host` (EDITOR.md, section 6):
//! `Host::start` starts it with a first frontend, `Host::attach` attaches
//! another. It ends when the last one detaches.
//!
//! A runtime that ends while frontends are attached crashed: each of them
//! gets `Event::Ended`, and the first to ask (`restart`) starts a new one,
//! to which every frontend is attached again. The new runtime opens their
//! files with their journals, so it has the unsaved edits back, and
//! restores each session's state as the old one last sent it
//! (`Output::Session`): the other files it had open, with theirs, its
//! panes, carets and scroll anchors. The frontends keep their windows or
//! terminals and draw the new runtime's snapshots. A frontend attached
//! without a file shows what the frontend used last shows, and the first
//! an empty *scratch* buffer, which is not journaled.
//!
//! C-g breaks an evaluation that does not end, from the frontend's thread,
//! as the key itself waits behind it, and discards the frontend's inputs
//! queued before it (`runtime::Interrupts`); a second C-g kills one that
//! caught the break, and closing kills it. The last frontend closing leaves
//! behind only a runtime stuck in a Rust native, which no kill reaches.
//!
//! Lisp the runtime calls between inputs is killed at its deadline
//! (`runtime::PART_DEADLINE`, `runtime::OPEN_DEADLINE`). A runtime that a
//! kill does not reach (stuck in a Rust native, or in a call that is no
//! input's and not yet past its deadline, as restoring a session) is
//! given up: when the
//! second C-g has not been answered after `KILL_WAIT`, its journals are
//! taken from it (`journal::Fence`), its thread is left to itself, and the
//! frontends get `Event::Ended` as for a crash, to restart. Not one stuck
//! writing a journal: what it writes cannot be taken from it.
//!
//! A frontend whose key or click has waited `BUSY_AFTER` for its answer
//! (`Host::busy_from`) says so in its echo area, which needs nothing of
//! the runtime that keeps it waiting.
//!
//! What a frontend sends waits for the runtime in a backlog of at most
//! `BACKLOG_INPUTS` inputs and `BACKLOG_BYTES` bytes (`runtime::Backlog`):
//! past that, its inputs are discarded, and the runtime says how many
//! when it next answers the frontend. C-g and closing are never discarded, so a
//! frontend can always stop what keeps the runtime busy, or leave.

use std::{
    collections::{BTreeMap, VecDeque},
    sync::{Arc, Mutex, Weak, mpsc},
    thread::JoinHandle,
    time::{Duration, Instant},
};

pub use crate::runtime::File;
use techne_text::journal::Fence;

use crate::{
    present::{Input, Output},
    runtime::{Backlog, Client, Interrupts, Msg, Runtime},
};

/// How long closing waits for the runtime to end.
const CLOSE_WAIT: Duration = Duration::from_secs(2);

/// How long a kill (a second C-g) may take before the runtime is given up.
const KILL_WAIT: Duration = Duration::from_secs(2);

/// How long an input waits for its answer before the frontend says the
/// runtime is busy.
pub const BUSY_AFTER: Duration = Duration::from_millis(500);

/// What the echo area of a frontend says then.
pub const BUSY: &str = "Busy (C-g to stop)";

/// The most inputs of a frontend waiting for the runtime.
pub const BACKLOG_INPUTS: usize = 1024;

/// The most bytes they may hold; one input larger is taken alone.
pub const BACKLOG_BYTES: usize = 4 << 20;

/// What a frontend gets from the runtime.
#[derive(Debug)]
pub enum Event {
    Output(Output),
    /// The frontend could not attach (its file could not be opened, or
    /// the editor could not load): nothing more comes.
    Failed(String),
    /// The runtime stopped while the frontend was attached: it crashed.
    Ended,
}

type Deliver = Arc<dyn Fn(Event) + Send + Sync>;
type Setup = Arc<dyn Fn(&mut Runtime) + Send + Sync>;

pub(crate) const DAEMON_STOPPED: &str = "the editor was stopped";

/// A frontend's attachment to the runtime.
pub struct Host {
    shared: Arc<Mutex<Shared>>,
    client: Client,
    /// The runtime it was last attached to, by its generation.
    generation: u64,
}

/// A live runtime serving inputs on its own thread.
struct Running {
    generation: u64,
    inputs: mpsc::Sender<Msg>,
    thread: Option<JoinHandle<()>>,
    /// Over this runtime's journals.
    fence: Fence,
    /// Inputs sent to this runtime, by all its frontends.
    sent: u64,
}

/// Lifecycle phase of the host's runtime.
///
/// Couples generation, input sender, thread handle, and journal fence so
/// impossible combinations (such as a live sender without a runtime, or a
/// given-up runtime that still accepts inputs) are unrepresentable.
#[derive(Default)]
enum Phase {
    /// No runtime has been started yet.
    #[default]
    Idle,
    /// A runtime ran and is no longer accepting inputs.
    Down {
        /// Generation of the last runtime started.
        last: u64,
        /// Last runtime's thread handle until joined; `None` if given up.
        thread: Option<JoinHandle<()>>,
        /// Inputs counted for the last runtime.
        sent: u64,
    },
    /// A runtime is actively serving inputs.
    Serving(Running),
}

/// The runtime, and the frontends attached to it.
pub(crate) struct Shared {
    setup: Setup,
    phase: Phase,
    /// Monotonic counter for runtime generations; never reused across rollbacks.
    next_generation: u64,
    /// The runtime given up, if one was: survives a subsequent `spawn` so
    /// callers waiting on an older generation still know it was abandoned.
    given_up: Option<u64>,
    /// Held while delivering outputs, so that none of a runtime given up
    /// comes after its frontends are told it ended.
    order: Arc<Mutex<()>>,
    frontends: BTreeMap<Client, Frontend>,
    next_client: u64,
    /// The generation of the runtime whose thread ended last.
    ended: u64,
    /// Whether it runs with no frontend attached, as a daemon (`Daemon`):
    /// the last detaching does not stop it.
    daemon: bool,
    /// Unlike a missing input sender after a crash, shutdown is final.
    stopping: bool,
}

impl Shared {
    /// The generation of the current or most recently started runtime (0 if `Idle`).
    pub(crate) fn generation(&self) -> u64 {
        match &self.phase {
            Phase::Idle => 0,
            Phase::Down { last, .. } => *last,
            Phase::Serving(r) => r.generation,
        }
    }

    /// Whether a runtime is currently accepting inputs.
    fn is_running(&self) -> bool {
        matches!(self.phase, Phase::Serving(_))
    }

    /// Whether `generation` is the runtime currently accepting inputs.
    fn is_serving(&self, generation: u64) -> bool {
        matches!(&self.phase, Phase::Serving(r) if r.generation == generation)
    }

    /// Whether `generation` was explicitly given up via `give_up_unless_answered`.
    ///
    /// Unlike `is_abandoned`, this stays `false` when `generation` ended
    /// normally and a newer runtime was later started, so finishing `Eval` and
    /// `Open` calls can still deliver their results.
    pub(crate) fn was_given_up(&self, generation: u64) -> bool {
        self.given_up == Some(generation)
    }

    /// Whether `generation` was given up or superseded by a newer runtime.
    pub(crate) fn is_abandoned(&self, generation: u64) -> bool {
        self.generation() != generation || self.was_given_up(generation)
    }

    /// Send `msg` to the serving runtime, returning its generation if sent.
    pub(crate) fn send(&self, msg: Msg) -> Option<u64> {
        let Phase::Serving(r) = &self.phase else { return None };
        r.inputs.send(msg).is_ok().then_some(r.generation)
    }

    /// How many inputs were counted for the current or most recent runtime.
    fn sent(&self) -> u64 {
        match &self.phase {
            Phase::Idle => 0,
            Phase::Down { sent, .. } => *sent,
            Phase::Serving(r) => r.sent,
        }
    }

    /// Take the current or last runtime's thread handle to join it unlocked.
    fn take_thread(&mut self) -> Option<JoinHandle<()>> {
        match &mut self.phase {
            Phase::Idle => None,
            Phase::Down { thread, .. } => thread.take(),
            Phase::Serving(r) => r.thread.take(),
        }
    }

    /// Remove `Serving(r)` (matching `expected`, if given) from `self.phase`,
    /// leaving `Phase::Idle` for the caller to replace.
    fn take_serving(&mut self, expected: Option<u64>) -> Option<Running> {
        match std::mem::take(&mut self.phase) {
            Phase::Serving(r) if expected.is_none_or(|g| r.generation == g) => Some(r),
            other => {
                self.phase = other;
                None
            }
        }
    }

    /// Transition `Serving(generation)` to `Down` (normal end or startup failure).
    /// Returns `true` if `generation` was still serving.
    fn mark_ended(&mut self, generation: u64) -> bool {
        let Some(r) = self.take_serving(Some(generation)) else { return false };
        self.phase = Phase::Down { last: r.generation, thread: r.thread, sent: r.sent };
        true
    }

    /// Transition `Serving(generation)` to `Down` (marked given up) and drop
    /// its thread handle so it is never joined. Returns `true` if `generation`
    /// was still serving.
    fn mark_given_up(&mut self, generation: u64) -> bool {
        let Some(r) = self.take_serving(Some(generation)) else { return false };
        self.given_up = Some(r.generation);
        self.phase = Phase::Down { last: r.generation, thread: None, sent: r.sent };
        true
    }

    /// Transition `Serving` to `Down`, returning its input sender (if it was
    /// serving) and leaving its thread handle in `Down`.
    fn stop_inputs(&mut self) -> Option<mpsc::Sender<Msg>> {
        let r = self.take_serving(None)?;
        self.phase = Phase::Down { last: r.generation, thread: r.thread, sent: r.sent };
        Some(r.inputs)
    }
}

struct Frontend {
    file: Option<File>,
    profile: String,
    deliver: Deliver,
    /// Its session's state as the runtime last sent it.
    state: Option<String>,
    /// Its inputs' in the running runtime.
    interrupts: Arc<Interrupts>,
    /// Its inputs the running runtime has not taken yet.
    backlog: Arc<Backlog>,
    /// The inputs it sent to the running runtime.
    sent: u64,
    /// When the keys and clicks it sent that are not answered yet were
    /// made, in order.
    waiting: VecDeque<Instant>,
    /// When its last C-g was made.
    quit: Option<Instant>,
}

impl Host {
    /// Start a runtime on a new thread, `setup` it, and attach a frontend:
    /// it shows `file`, opened with its journal (or an empty *scratch*
    /// buffer), its keys read by `profile`. `deliver` gets its outputs.
    pub fn start(
        file: Option<File>,
        profile: String,
        setup: impl Fn(&mut Runtime) + Send + Sync + 'static,
        deliver: impl Fn(Event) + Send + Sync + 'static,
    ) -> Host {
        let shared = shared(Arc::new(setup), false);
        attach(&shared, file, profile, Arc::new(deliver)).expect("a new local host is not stopping")
    }

    /// Attach another frontend to this one's runtime, as `start` attaches
    /// the first. Without `file`, it shows what the frontend used last
    /// shows.
    pub fn attach(&self, file: Option<File>, profile: String, deliver: impl Fn(Event) + Send + Sync + 'static) -> Host {
        attach(&self.shared, file, profile, Arc::new(deliver)).expect("a local host is not a daemon")
    }

    /// Open files in this runtime for other programs (`server`) that ask
    /// on `socket`, unless an editor listens there already (None then).
    /// It is listened on until the `Listener` is dropped.
    pub fn listen(&self, socket: &std::path::Path) -> std::io::Result<Option<crate::server::Listener>> {
        crate::server::listen(self.shared.clone(), socket)
    }

    /// Complete a capture, outside the interruptible keystroke backlog.
    /// Old frontend results cannot enter a restarted runtime.
    pub fn captured(&self, id: usize, result: Result<crate::present::CapturedFrame, String>) {
        let s = self.shared.lock().expect("the host");
        if s.is_serving(self.generation) {
            let _ = s.send(Msg::Captured { client: self.client, id, result });
        }
    }

    /// Send an input. C-g also interrupts the frontend's input the runtime
    /// is handling, and discards those queued before it.
    pub fn send(&mut self, input: Input) {
        self.sent(input);
    }

    /// `send`, saying whether the input was sent: not when the backlog was
    /// full, or the frontend is detached.
    pub(crate) fn sent(&mut self, input: Input) -> bool {
        let mut s = self.shared.lock().expect("the host");
        let s = &mut *s;
        let generation = s.generation();
        let Some(f) = s.frontends.get_mut(&self.client) else { return false };
        if let Input::Key { key, at } = &input
            && key == "C-g"
        {
            f.interrupts.interrupt_before(f.sent);
            // A second while the first waits: unless it is answered soon,
            // the kill did not reach what the runtime is doing.
            if f.quit.is_some_and(|q| f.waiting.contains(&q)) {
                give_up_unless_answered(Arc::downgrade(&self.shared), generation, self.client, *at);
            }
            f.quit = Some(*at);
        }
        let control = matches!(&input, Input::Key { key, .. } if key == "C-g") || matches!(input, Input::Close);
        if !control && !admits(&f.backlog, &input) {
            f.backlog.discard();
            return false;
        }
        if let Some(at) = input.instant() {
            f.waiting.push_back(at);
        }
        f.sent += 1;
        let admitted = f.backlog.admit(&input);
        match &mut s.phase {
            Phase::Serving(r) => {
                r.sent += 1;
                let _ = r.inputs.send(Msg::Input(self.client, input, admitted));
            }
            Phase::Down { sent, .. } => {
                *sent += 1;
            }
            Phase::Idle => {}
        }
        true
    }

    /// The runtime this frontend is attached to, by its generation: a new
    /// one after a restart.
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// How many frontends are attached to the runtime, this one included.
    pub fn attached(&self) -> usize {
        self.shared.lock().expect("the host").frontends.len()
    }

    /// When the runtime is busy, as far as this frontend can tell: then its
    /// oldest key or click not answered has waited `BUSY_AFTER`.
    pub fn busy_from(&self) -> Option<Instant> {
        let s = self.shared.lock().expect("the host");
        s.frontends.get(&self.client)?.waiting.front().map(|at| *at + BUSY_AFTER)
    }

    /// After `Ended`: start a new runtime with every frontend attached
    /// again, unless another frontend did already. Not when the runtime
    /// ended before it had any input, as it would again.
    pub fn restart(&mut self) -> bool {
        let shared = self.shared.clone();
        // The thread is joined unlocked: it locks as it ends.
        let thread = {
            let mut s = shared.lock().expect("the host");
            if s.stopping {
                return false;
            }
            if s.generation() != self.generation {
                return self.restarted(&s);
            }
            s.take_thread()
        };
        if let Some(t) = thread {
            let _ = t.join();
        }
        let mut s = shared.lock().expect("the host");
        if s.generation() != self.generation {
            return self.restarted(&s);
        }
        if s.stopping || s.sent() == 0 {
            return false;
        }
        spawn(&shared, &mut s);
        self.generation = s.generation();
        true
    }

    /// Another frontend restarted the runtime: whether this one is
    /// attached to the new one.
    fn restarted(&mut self, s: &Shared) -> bool {
        self.generation = s.generation();
        s.frontends.contains_key(&self.client)
    }

    /// Detach, killing what the runtime evaluates for this frontend. The
    /// last frontend waits for the runtime to end; one still running after
    /// `CLOSE_WAIT` (stuck in a Rust native) is left to end with the
    /// process.
    pub fn close(self) {
        let thread = {
            let mut s = self.shared.lock().expect("the host");
            let f = s.frontends.remove(&self.client);
            if let Some(f) = &f {
                let _ = s.send(Msg::Input(self.client, Input::Close, f.backlog.admit(&Input::Close)));
                f.interrupts.kill_before(f.sent);
            }
            if !s.frontends.is_empty() || s.daemon {
                return;
            }
            if let Some(tx) = s.stop_inputs() {
                let _ = tx.send(Msg::Stop);
            }
            s.take_thread()
        };
        if let Some(t) = thread {
            let deadline = Instant::now() + CLOSE_WAIT;
            while !t.is_finished() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(10));
            }
            if t.is_finished() {
                let _ = t.join();
            }
        }
    }
}

impl Host {
    /// Detach, as `close`; then, while frontends in other processes are
    /// attached (`attach`), wait for them to detach, the runtime serving
    /// them, and for it to end after the last. So closing the window an
    /// editor was started in leaves the others it serves, as closing an
    /// Emacs frame leaves the other frames. Once the last has detached, the
    /// runtime is waited for `CLOSE_WAIT` at most, as `close` waits: one
    /// stuck in a Rust native, or given up, may never end.
    pub fn close_outliving(self) {
        let shared = self.shared.clone();
        self.close();
        let mut alone = None;
        loop {
            {
                let s = shared.lock().expect("the host");
                let generation = s.generation();
                let ended = s.ended == generation || s.was_given_up(generation);
                if s.frontends.is_empty() {
                    let since = *alone.get_or_insert_with(Instant::now);
                    if ended || since.elapsed() >= CLOSE_WAIT {
                        return;
                    }
                }
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

fn shared(setup: Setup, daemon: bool) -> Arc<Mutex<Shared>> {
    Arc::new(Mutex::new(Shared {
        setup,
        phase: Phase::Idle,
        next_generation: 0,
        given_up: None,
        order: Arc::default(),
        frontends: BTreeMap::new(),
        next_client: 0,
        ended: 0,
        daemon,
        stopping: false,
    }))
}

/// A runtime run with no frontend attached, as `emacs --daemon` runs:
/// frontends attach to it over its socket (`listen`, `attach`), and it
/// runs on when the last detaches, until it is told to stop. One that
/// crashes with none attached is started again here; with some, they
/// start it again, as they do a runtime of their own.
pub struct Daemon {
    shared: Arc<Mutex<Shared>>,
}

/// The most times a daemon's runtime is started again within
/// `RESTARTS_WITHIN` before the daemon gives up.
const RESTARTS: usize = 5;
const RESTARTS_WITHIN: Duration = Duration::from_secs(60);

impl Daemon {
    /// Start a runtime on a new thread, `setup` it, with no frontend.
    pub fn start(setup: impl Fn(&mut Runtime) + Send + Sync + 'static) -> Daemon {
        let shared = shared(Arc::new(setup), true);
        spawn(&shared, &mut shared.lock().expect("the host"));
        Daemon { shared }
    }

    /// Serve other programs, and frontends of other processes, on
    /// `socket`, as `Host::listen`.
    pub fn listen(&self, socket: &std::path::Path) -> std::io::Result<Option<crate::server::Listener>> {
        crate::server::listen(self.shared.clone(), socket)
    }

    /// Run until `stop` says to: start the runtime again when it ended with
    /// no frontend attached to do it. An error when it keeps ending.
    pub fn run(&self, stop: impl Fn() -> bool) -> Result<(), String> {
        let mut restarts: VecDeque<Instant> = VecDeque::new();
        while !stop() {
            std::thread::sleep(Duration::from_millis(100));
            let ended = {
                let mut s = self.shared.lock().expect("the host");
                if s.is_running() || !s.frontends.is_empty() {
                    continue;
                }
                s.take_thread()
            };
            // Joined unlocked: it locks as it ends. One given up is left.
            if let Some(t) = ended.filter(|t| t.is_finished()) {
                let _ = t.join();
            }
            restarts.retain(|at| at.elapsed() < RESTARTS_WITHIN);
            if restarts.len() >= RESTARTS {
                return Err(format!("the runtime stopped {RESTARTS} times within {} s", RESTARTS_WITHIN.as_secs()));
            }
            restarts.push_back(Instant::now());
            let mut s = self.shared.lock().expect("the host");
            if !s.is_running() && s.frontends.is_empty() {
                spawn(&self.shared, &mut s);
            }
        }
        Ok(())
    }

    /// Stop the runtime, detaching the frontends attached, and wait for it
    /// `CLOSE_WAIT` at most, as the last frontend closing does.
    pub fn stop(self) {
        let thread = {
            let mut s = self.shared.lock().expect("the host");
            // Accepted socket requests and restart callbacks can outlive
            // the listener. Close admission before taking the sender.
            s.stopping = true;
            let frontends = std::mem::take(&mut s.frontends);
            if let Some(tx) = s.stop_inputs() {
                // Each detaches as it does closing, its session's state
                // (minibuffer histories) kept, before the runtime stops.
                for (&client, f) in &frontends {
                    f.interrupts.kill_before(f.sent);
                    let _ = tx.send(Msg::Input(client, Input::Close, f.backlog.admit(&Input::Close)));
                }
                let _ = tx.send(Msg::Stop);
            }
            let thread = s.take_thread();
            drop(s);
            for frontend in frontends.into_values() {
                (frontend.deliver)(Event::Failed(DAEMON_STOPPED.into()));
            }
            thread
        };
        if let Some(t) = thread {
            let deadline = Instant::now() + CLOSE_WAIT;
            while !t.is_finished() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(10));
            }
            if t.is_finished() {
                let _ = t.join();
            }
        }
    }
}

/// Attach a frontend, starting a runtime if needed, unless the daemon is stopping.
pub(crate) fn attach(shared: &Arc<Mutex<Shared>>, file: Option<File>, profile: String, deliver: Deliver) -> Option<Host> {
    let mut s = shared.lock().expect("the host");
    if s.stopping {
        return None;
    }
    let client = Client(s.next_client);
    s.next_client += 1;
    let interrupts = Arc::<Interrupts>::default();
    let frontend = Frontend {
        file: file.clone(),
        profile: profile.clone(),
        deliver,
        state: None,
        interrupts: interrupts.clone(),
        backlog: Arc::default(),
        sent: 0,
        waiting: VecDeque::new(),
        quit: None,
    };
    s.frontends.insert(client, frontend);
    match &s.phase {
        Phase::Serving(r) => {
            let _ = r.inputs.send(Msg::Attach { client, file, profile, state: None, interrupts });
        }
        Phase::Idle | Phase::Down { .. } => spawn(shared, &mut s),
    }
    Some(Host { shared: shared.clone(), client, generation: s.generation() })
}

/// Start a new runtime, with every frontend in `s` attached to it.
fn spawn(shared: &Arc<Mutex<Shared>>, s: &mut Shared) {
    /// Tells the frontends attached that the runtime ended, unless it was
    /// told to: when dropped, also while a panic unwinds.
    struct Ending(Arc<Mutex<Shared>>, u64);
    impl Drop for Ending {
        fn drop(&mut self) {
            let delivers: Vec<Deliver> = {
                let mut s = self.0.lock().unwrap_or_else(|e| e.into_inner());
                if !s.mark_ended(self.1) {
                    return;
                }
                s.frontends.values().map(|f| f.deliver.clone()).collect()
            };
            delivers.iter().for_each(|d| d(Event::Ended));
        }
    }
    s.next_generation += 1;
    let generation = s.next_generation;
    let fence = Fence::default();
    let (tx, rx) = mpsc::channel();
    for (&client, f) in &mut s.frontends {
        f.interrupts = Arc::default();
        // What the old runtime holds is not this one's to take: a runtime
        // given up may hold it as long as its thread runs.
        f.backlog = Arc::default();
        f.sent = 0;
        // What the old runtime had not answered, the new one never will.
        f.waiting.clear();
        let attach = Msg::Attach {
            client,
            file: f.file.clone(),
            profile: f.profile.clone(),
            state: f.state.clone(),
            interrupts: f.interrupts.clone(),
        };
        let _ = tx.send(attach);
    }
    let thread = {
        let (wake, setup, shared, fence) = (tx.clone(), s.setup.clone(), shared.clone(), fence.clone());
        // The VM is not Send: the runtime is made on its own thread.
        std::thread::Builder::new()
            .name("runtime".into())
            .spawn(move || {
                /// Says the runtime's thread ended, however it ends: dropped
                /// last, also while a panic unwinds.
                struct Ended(Arc<Mutex<Shared>>, u64);
                impl Drop for Ended {
                    fn drop(&mut self) {
                        let mut s = self.0.lock().unwrap_or_else(|e| e.into_inner());
                        s.ended = s.ended.max(self.1);
                    }
                }
                let _ended = Ended(shared.clone(), generation);
                let ending = Ending(shared.clone(), generation);
                fence.enter();
                match Runtime::new() {
                    Ok(mut rt) => {
                        setup(&mut rt);
                        rt.serve(rx, wake, |client, o| route(&shared, generation, client, o));
                    }
                    Err(e) => {
                        // Unless a newer runtime has taken over meanwhile.
                        let delivers: Vec<Deliver> = {
                            let mut s = shared.lock().expect("the host");
                            if s.generation() != generation {
                                return;
                            }
                            s.mark_ended(generation);
                            std::mem::take(&mut s.frontends).into_values().map(|f| f.deliver).collect()
                        };
                        delivers.iter().for_each(|d| d(Event::Failed(e.to_string())));
                    }
                }
                drop(ending);
            })
            .expect("a thread for the runtime")
    };
    s.phase = Phase::Serving(Running { generation, inputs: tx, thread: Some(thread), fence, sent: 0 });
}

/// Whether `backlog` has room for `input`: one input over the bytes is
/// taken when nothing else waits.
fn admits(backlog: &Backlog, input: &Input) -> bool {
    let (inputs, bytes) = backlog.len();
    inputs == 0 || (inputs < BACKLOG_INPUTS && bytes.saturating_add(crate::runtime::weight(input)) <= BACKLOG_BYTES)
}

/// Give the runtime of `generation` up if `client`'s C-g made at `at` is
/// not answered after `KILL_WAIT`: take its journals from it, leave its
/// thread to itself, and tell the frontends it ended, to restart.
fn give_up_unless_answered(shared: Weak<Mutex<Shared>>, generation: u64, client: Client, at: Instant) {
    std::thread::spawn(move || {
        std::thread::sleep(KILL_WAIT);
        let Some(shared) = shared.upgrade() else { return };
        let fence = {
            let s = shared.lock().expect("the host");
            let waiting = s.frontends.get(&client).is_some_and(|f| f.waiting.contains(&at));
            let Phase::Serving(r) = &s.phase else { return };
            if r.generation != generation || !waiting {
                return;
            }
            r.fence.clone()
        };
        // While it is still the runtime running, so that none starts that
        // would open the journals before they are released; the host is
        // not locked, as this waits for a journal write under way.
        fence.revoke();
        let order = shared.lock().expect("the host").order.clone();
        let _order = order.lock().unwrap_or_else(|e| e.into_inner());
        let delivers: Vec<Deliver> = {
            let mut s = shared.lock().expect("the host");
            // Given up even if it answered meanwhile: its journals are gone.
            if !s.mark_given_up(generation) {
                return;
            }
            s.frontends.values().map(|f| f.deliver.clone()).collect()
        };
        delivers.iter().for_each(|d| d(Event::Ended));
    });
}

/// Deliver an output of the runtime of `generation` to its frontend. One
/// whose session quit, or that could not attach, is detached; with the
/// last one gone, the runtime is told to stop.
fn route(shared: &Mutex<Shared>, generation: u64, client: Client, output: Output) {
    let order = shared.lock().expect("the host").order.clone();
    let _order = order.lock().unwrap_or_else(|e| e.into_inner());
    let deliver = {
        let mut s = shared.lock().expect("the host");
        // Unless it is no longer the runtime running, or was given up.
        if s.is_abandoned(generation) {
            return;
        }
        let event = match output {
            Output::Session(state) => {
                if let Some(f) = s.frontends.get_mut(&client) {
                    f.state = Some(state);
                }
                return;
            }
            Output::Refused(e) => Event::Failed(e),
            Output::Snapshot(snapshot) => {
                // Inputs are answered in order; one discarded by C-g is
                // answered with it.
                if let (Some(f), Some(last)) = (s.frontends.get_mut(&client), snapshot.answers.iter().max()) {
                    f.waiting.retain(|at| at > last);
                }
                Event::Output(Output::Snapshot(snapshot))
            }
            o => Event::Output(o),
        };
        let detached = matches!(event, Event::Failed(_) | Event::Output(Output::Quit));
        let deliver =
            if detached { s.frontends.remove(&client).map(|f| f.deliver) } else { s.frontends.get(&client).map(|f| f.deliver.clone()) };
        if detached
            && s.frontends.is_empty()
            && !s.daemon
            && let Some(tx) = s.stop_inputs()
        {
            let _ = tx.send(Msg::Stop);
        }
        deliver.map(|d| (d, event))
    };
    if let Some((d, event)) = deliver {
        d(event);
    }
}

#[cfg(test)]
mod tests {
    use std::time::{Duration, Instant};

    use crate::present::Snapshot;

    use super::*;

    fn wait_before(events: &mpsc::Receiver<Event>, deadline: Instant, done: impl Fn(&Event) -> bool, what: &str) -> Event {
        let mut last = None;
        loop {
            let remaining = deadline
                .checked_duration_since(Instant::now())
                .unwrap_or_else(|| panic!("timed out waiting for {what}; last snapshot: {last:?}"));
            let event = events.recv_timeout(remaining).unwrap_or_else(|e| panic!("waiting for {what}: {e}; last snapshot: {last:?}"));
            if done(&event) {
                return event;
            }
            match event {
                Event::Output(Output::Snapshot(s)) => last = Some(s),
                Event::Failed(e) => panic!("waiting for {what}: {e}; last snapshot: {last:?}"),
                Event::Ended => panic!("the runtime ended while waiting for {what}; last snapshot: {last:?}"),
                _ => {}
            }
        }
    }

    fn snapshot(events: &mpsc::Receiver<Event>, done: impl Fn(&Snapshot) -> bool) -> Snapshot {
        match wait_before(
            events,
            Instant::now() + Duration::from_secs(60),
            |e| matches!(e, Event::Output(Output::Snapshot(s)) if done(s)),
            "a matching snapshot",
        ) {
            Event::Output(Output::Snapshot(s)) => *s,
            _ => unreachable!("the predicate only accepts snapshots"),
        }
    }

    fn ended(events: &mpsc::Receiver<Event>) {
        wait_before(events, Instant::now() + Duration::from_secs(60), |e| matches!(e, Event::Ended), "the runtime to end");
    }

    #[test]
    #[should_panic(expected = "timed out waiting for an expected event")]
    fn expired_wait_does_not_keep_receiving_events() {
        let (tx, events) = mpsc::channel();
        tx.send(Event::Output(Output::Session("still active".into()))).unwrap();
        wait_before(&events, Instant::now() - Duration::from_secs(1), |_| false, "an expected event");
    }

    /// The restart path: the runtime crashes on input
    /// (`%crash-runtime`, evaluated by C-x C-e), the host starts another with
    /// the unsaved edits.
    #[test]
    fn a_crashed_runtime_is_restarted_with_the_unsaved_edits() {
        let dir = tempfile::tempdir().unwrap();
        let (path, journal) = (dir.path().join("f.txt"), dir.path().join("f.journal"));
        std::fs::write(&path, "").unwrap();
        let (tx, events) = mpsc::channel();
        let mut host = Host::start(
            Some(File { path, journal }),
            "emacs".into(),
            |_| {},
            move |e| {
                let _ = tx.send(e);
            },
        );
        let key = |host: &mut Host, k: &str| host.send(Input::Key { key: k.into(), at: std::time::Instant::now() });
        "(%crash-runtime)".chars().for_each(|c| key(&mut host, &c.to_string()));
        snapshot(&events, |s| s.pane().text == "(%crash-runtime)");
        key(&mut host, "C-x");
        key(&mut host, "C-e");
        ended(&events);
        assert!(host.restart());
        let s = snapshot(&events, |_| true);
        assert_eq!(s.pane().text.to_string(), "(%crash-runtime)");
        assert!(s.echo.contains("Recovered"), "{}", s.echo);
        host.close();
    }

    /// A runtime that a kill does not reach, stuck in a Rust native, is
    /// given up after the second C-g: a new one takes its journal over,
    /// with the unsaved edits. Nothing the old one does when it goes on
    /// reaches the frontend.
    #[test]
    fn a_runtime_no_kill_reaches_is_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let (path, journal) = (dir.path().join("f.txt"), dir.path().join("f.journal"));
        std::fs::write(&path, "").unwrap();
        let (events, deliver) = channel();
        let mut host = Host::start(
            Some(File { path, journal }),
            "emacs".into(),
            |rt| drop(rt.eval("(define-key! emacs-map \"<f5>\" 'eval-last-sexp)").unwrap()),
            deliver,
        );
        let socket = dir.path().join("socket");
        let _listener = host.listen(&socket).unwrap().expect("no other editor listens");
        snapshot(&events, |_| true);
        let release = dir.path().join("release");
        evaluate_running(&mut host, &events, &format!("(%hang-runtime {:?})", release.display().to_string()));
        // A program asking for a file the runtime will never answer.
        let other = dir.path().join("other.txt");
        let (opened, opening) = mpsc::channel();
        std::thread::spawn(move || opened.send(crate::server::open(&socket, &other, false)));
        let start = Instant::now();
        for _ in 0..2 {
            host.send(Input::Key { key: "C-g".into(), at: Instant::now() });
        }
        ended(&events);
        assert!(start.elapsed() >= KILL_WAIT, "{:?}", start.elapsed());
        // It goes on: it answers the C-gs and the program asking, to no one.
        std::fs::write(&release, "").unwrap();
        let late: Vec<Event> = std::iter::from_fn(|| events.recv_timeout(Duration::from_secs(1)).ok()).collect();
        assert!(late.is_empty(), "{late:?}");
        let refused = opening.recv_timeout(Duration::from_secs(60)).expect("the program asking is answered");
        assert!(matches!(&refused, Err(crate::server::OpenError::Failed(e)) if e.contains("restarted")), "{refused:?}");
        assert!(host.restart());
        let s = snapshot(&events, |_| true);
        assert!(s.pane().text.to_string().contains("(%hang-runtime"), "{}", s.pane().text);
        assert!(s.echo.contains("Recovered"), "{}", s.echo);
        host.close();
    }

    /// The session comes back too: the other file opened, its unsaved
    /// edit, both panes with their carets, the focus.
    #[test]
    fn a_restarted_runtime_brings_the_session_back() {
        let dir = tempfile::tempdir().unwrap();
        let (a, b) = (dir.path().join("a.txt"), dir.path().join("b.txt"));
        std::fs::write(&a, "").unwrap();
        std::fs::write(&b, "one\n").unwrap();
        // Journals of files opened from Lisp go under the state directory.
        unsafe { std::env::set_var("XDG_STATE_HOME", dir.path().join("state")) };
        let (tx, events) = mpsc::channel();
        let mut host = Host::start(
            Some(File { path: a, journal: dir.path().join("a.journal") }),
            "emacs".into(),
            |_| {},
            move |e| {
                let _ = tx.send(e);
            },
        );
        let keys =
            |host: &mut Host, ks: &str| ks.split(' ').for_each(|k| host.send(Input::Key { key: k.into(), at: std::time::Instant::now() }));
        let text =
            |host: &mut Host, t: &str| t.chars().for_each(|c| host.send(Input::Key { key: c.into(), at: std::time::Instant::now() }));
        keys(&mut host, "C-x C-f");
        text(&mut host, "b.txt");
        keys(&mut host, "RET C-e");
        text(&mut host, "!");
        keys(&mut host, "C-x 2 C-x o C-x b RET");
        text(&mut host, "(%crash-runtime)");
        let s = snapshot(&events, |s| s.pane().text == "(%crash-runtime)");
        assert_eq!((s.panes.len(), s.focus), (2, 1));
        keys(&mut host, "C-x C-e");
        ended(&events);
        assert!(host.restart());
        let s = snapshot(&events, |_| true);
        let texts: Vec<String> = s.panes.iter().map(|p| p.text.to_string()).collect();
        assert_eq!(texts, ["one!\n", "(%crash-runtime)"]);
        assert_eq!((s.focus, s.panes[0].head(), s.panes[1].head()), (1, 4, 16));
        host.close();
    }

    /// Without a file, the session starts on an empty *scratch* buffer,
    /// from which files can be opened.
    #[test]
    fn starting_without_a_file() {
        let (tx, events) = mpsc::channel();
        let host = Host::start(
            None,
            "emacs".into(),
            |_| {},
            move |e| {
                let _ = tx.send(e);
            },
        );
        let s = snapshot(&events, |_| true);
        assert_eq!(s.pane().text.to_string(), "");
        assert!(s.pane().status.starts_with("*scratch*"), "{}", s.pane().status);
        host.close();
    }

    /// C-g interrupts an evaluation that never ends, and the session goes
    /// on; closing interrupts one too, and ends the runtime.
    #[test]
    fn a_stuck_evaluation_is_interrupted() {
        let (tx, events) = mpsc::channel();
        let mut host = Host::start(
            None,
            "emacs".into(),
            // One key evaluates, so no C-g can come between its keys.
            |rt| drop(rt.eval("(define-key! emacs-map \"<f5>\" 'eval-last-sexp)").unwrap()),
            move |e| {
                let _ = tx.send(e);
            },
        );
        let key = |host: &mut Host, k: &str| host.send(Input::Key { key: k.into(), at: std::time::Instant::now() });
        // Typed once more each time: waiting for that, not for a text the
        // last time left already.
        let typed = std::cell::Cell::new(0);
        let stuck = |host: &mut Host| {
            "(let loop () (loop))".chars().for_each(|c| key(host, &if c == ' ' { "SPC".into() } else { c.to_string() }));
            typed.set(typed.get() + 1);
            snapshot(&events, |s| s.pane().text.to_string().matches("(let loop () (loop))").count() == typed.get());
            key(host, "<f5>");
        };
        // One C-g, sent at once: the evaluation is discarded or interrupted,
        // whether or not it has started.
        stuck(&mut host);
        key(&mut host, "C-g");
        snapshot(&events, |s| s.echo == "Quit");
        // One C-g once it runs; what was typed meanwhile is discarded.
        stuck(&mut host);
        std::thread::sleep(Duration::from_millis(200));
        key(&mut host, "y");
        key(&mut host, "C-g");
        let s = snapshot(&events, |s| s.echo == "Quit");
        assert!(s.pane().text.to_string().ends_with("(loop))"), "{}", s.pane().text);
        key(&mut host, "x");
        snapshot(&events, |s| s.pane().text.to_string().ends_with("(loop))x"));
        // Busy, a while after the key that is not answered.
        let sent = Instant::now();
        stuck(&mut host);
        let busy = host.busy_from().expect("busy");
        assert!(busy >= sent + BUSY_AFTER, "{:?}", busy - sent);
        key(&mut host, "C-g");
        snapshot(&events, |s| s.echo == "Quit");
        assert_eq!(host.busy_from(), None);
        key(&mut host, "RET");
        stuck(&mut host);
        std::thread::sleep(Duration::from_millis(100));
        let start = Instant::now();
        host.close();
        assert!(start.elapsed() < CLOSE_WAIT, "the runtime ended by itself");
        // It ended as it was told to: no frontend is told it crashed.
        assert!(!events.try_iter().any(|e| matches!(e, Event::Ended)));
    }

    /// A key the runtime takes but cannot handle, as its session fails, is
    /// answered all the same: the frontend is not left busy.
    #[test]
    fn a_key_that_fails_is_answered() {
        let (mut host, events) = evaluating_host();
        snapshot(&events, |_| true);
        evaluate(&mut host, &events, "(define (editor-select! s) (error \"no\"))");
        host.send(Input::Key { key: "x".into(), at: Instant::now() });
        let deadline = Instant::now() + Duration::from_secs(60);
        while host.busy_from().is_some() {
            assert!(Instant::now() < deadline, "x is never answered");
            std::thread::sleep(Duration::from_millis(5));
        }
        host.close();
    }

    /// The evaluation of `src` started with <f5>, in `host`, once its text
    /// is in the pane.
    fn evaluate(host: &mut Host, events: &mpsc::Receiver<Event>, src: &str) {
        let key = |host: &mut Host, k: &str| host.send(Input::Key { key: k.into(), at: Instant::now() });
        src.chars().for_each(|c| key(host, &if c == ' ' { "SPC".into() } else { c.to_string() }));
        snapshot(events, |s| s.pane().text.to_string().ends_with(src));
        key(host, "<f5>");
    }

    /// With <f5> evaluating the expression before point.
    fn evaluating_host() -> (Host, mpsc::Receiver<Event>) {
        let (tx, events) = mpsc::channel();
        let host = Host::start(
            None,
            "emacs".into(),
            |rt| drop(rt.eval("(define-key! emacs-map \"<f5>\" 'eval-last-sexp)").unwrap()),
            move |e| {
                let _ = tx.send(e);
            },
        );
        (host, events)
    }

    /// Catches every break, and says it runs from within its guard: a
    /// break before it is there is not caught, and quits it.
    const STUBBORN: &str = "(let loop () (guard (e (#t #f)) MARK (let spin () (spin))) (loop))";

    /// Evaluate `src` once it has written a file, where its `MARK` is or
    /// else first, and wait for that: then it runs.
    fn evaluate_running(host: &mut Host, events: &mpsc::Receiver<Event>, src: &str) {
        let marker = std::env::temp_dir().join(format!("techne-running-{}-{:?}", std::process::id(), std::thread::current().id()));
        let _ = std::fs::remove_file(&marker);
        let path = marker.display().to_string();
        let mark = format!("(call-with-output-file {path:?} (lambda (p) (write 1 p)))");
        let src = if src.contains("MARK") { src.replace("MARK", &mark) } else { format!("(begin {mark} {src})") };
        evaluate(host, events, &src);
        let deadline = Instant::now() + Duration::from_secs(60);
        while !marker.exists() {
            assert!(Instant::now() < deadline, "{src} did not start");
            std::thread::sleep(Duration::from_millis(5));
        }
        let _ = std::fs::remove_file(&marker);
    }

    /// An evaluation that catches the break goes on after one C-g, and is
    /// killed by the next; closing kills one too.
    #[test]
    fn a_second_c_g_kills_an_evaluation_catching_the_first() {
        let (mut host, events) = evaluating_host();
        let key = |host: &mut Host, k: &str| host.send(Input::Key { key: k.into(), at: Instant::now() });
        evaluate_running(&mut host, &events, STUBBORN);
        // Snapshots of the typing, sent before it ran.
        events.try_iter().for_each(drop);
        key(&mut host, "C-g");
        std::thread::sleep(Duration::from_millis(200));
        assert!(!events.try_iter().any(|e| matches!(e, Event::Output(Output::Snapshot(_)))), "still running");
        key(&mut host, "C-g");
        key(&mut host, "x");
        snapshot(&events, |s| s.pane().text.to_string().ends_with("(loop))x"));
        // The C-g keys quit too, after: the kill is in *Messages*.
        key(&mut host, "C-h");
        key(&mut host, "e");
        snapshot(&events, |s| s.pane().text.to_string().contains("Quit (killed)"));
        key(&mut host, "C-x");
        key(&mut host, "b");
        key(&mut host, "RET");
        evaluate_running(&mut host, &events, STUBBORN);
        let start = Instant::now();
        host.close();
        assert!(start.elapsed() < CLOSE_WAIT, "the runtime ended by itself");
    }

    /// C-g breaks the command it is for, not a background task running
    /// while it waits, which catches every break it gets.
    #[test]
    fn a_background_task_does_not_take_a_commands_c_g() {
        let (mut host, events) = evaluating_host();
        let key = |host: &mut Host, k: &str| host.send(Input::Key { key: k.into(), at: Instant::now() });
        evaluate(
            &mut host,
            &events,
            "(define t (spawn (lambda () (let l () (guard (e (#t (set! taken #t))) (let s () (sleep 1) (s))) (l)))))",
        );
        key(&mut host, "RET");
        evaluate(&mut host, &events, "(define taken #f)");
        key(&mut host, "RET");
        evaluate_running(&mut host, &events, "(let s () (sleep 1) (s))");
        key(&mut host, "C-g");
        snapshot(&events, |s| s.echo == "Quit");
        key(&mut host, "RET");
        evaluate(&mut host, &events, "taken");
        snapshot(&events, |s| s.echo.contains("#f"));
        host.close();
    }

    /// Closing a frontend whose command caught the break kills it, so the
    /// other frontends go on.
    #[test]
    fn closing_kills_for_the_others() {
        let (a, a_events) = evaluating_host();
        snapshot(&a_events, |_| true);
        let (b_events, deliver) = channel();
        let mut b = a.attach(None, "emacs".into(), deliver);
        snapshot(&b_events, |_| true);
        evaluate_running(&mut b, &b_events, STUBBORN);
        b.close();
        let mut a = a;
        let key = |host: &mut Host, k: &str| host.send(Input::Key { key: k.into(), at: Instant::now() });
        key(&mut a, "C-e");
        key(&mut a, "x");
        snapshot(&a_events, |s| s.pane().text.to_string().ends_with("(loop))x"));
        a.close();
    }

    /// Output a background task writes is drawn when it comes, with no
    /// input to answer: the task wakes the runtime.
    #[test]
    fn background_work_is_drawn_as_it_finishes() {
        let (tx, events) = mpsc::channel();
        let mut host = Host::start(
            None,
            "emacs".into(),
            |_| {},
            move |e| {
                let _ = tx.send(e);
            },
        );
        let key = |host: &mut Host, k: &str| host.send(Input::Key { key: k.into(), at: std::time::Instant::now() });
        key(&mut host, "M-&");
        for c in "sleep 0.3; echo done".chars() {
            let k = if c == ' ' { "SPC".to_string() } else { c.to_string() };
            key(&mut host, &k);
        }
        key(&mut host, "RET");
        snapshot(&events, |s| s.panes.len() == 2 && s.panes[1].text == "done\n");
        host.close();
    }

    /// Inputs sent while the runtime is busy wait in a bounded backlog:
    /// past it, they are discarded and counted, and when the command ends
    /// the runtime says how many, with no input after them to say it.
    /// C-g still gets through a full backlog.
    #[test]
    fn the_backlog_of_a_busy_runtime_is_bounded() {
        let (mut host, events) = evaluating_host();
        let release = tempfile::NamedTempFile::new().unwrap().into_temp_path();
        std::fs::remove_file(&release).unwrap();
        let wait = format!("(let w () (unless (file-exists? {:?}) (sleep 10) (w)))", release.display().to_string());
        evaluate_running(&mut host, &events, &wait);
        (0..BACKLOG_INPUTS + 100).for_each(|_| host.send(Input::Key { key: "a".into(), at: Instant::now() }));
        {
            let s = host.shared.lock().unwrap();
            let f = &s.frontends[&host.client];
            assert_eq!(f.backlog.len().0, BACKLOG_INPUTS);
            assert_eq!(f.waiting.len(), BACKLOG_INPUTS + 1);
        }
        std::fs::write(&release, "").unwrap();
        snapshot(&events, |s| s.echo == "Discarded 100 inputs sent while the editor was busy");
        snapshot(&events, |s| s.pane().text.to_string().ends_with(&"a".repeat(BACKLOG_INPUTS)));
        assert_eq!(host.shared.lock().unwrap().frontends[&host.client].backlog.len(), (0, 0));
        // Full again, C-g is admitted and stops what runs.
        evaluate_running(&mut host, &events, "(let s () (sleep 1) (s))");
        (0..BACKLOG_INPUTS + 1).for_each(|_| host.send(Input::Key { key: "a".into(), at: Instant::now() }));
        host.send(Input::Key { key: "C-g".into(), at: Instant::now() });
        snapshot(&events, |s| s.echo.starts_with("Discarded 1 inputs") || s.echo == "Quit");
        host.close();
    }

    /// An input's weight counts what it allocated: a list of keys is not
    /// taken for the bytes of its names alone.
    #[test]
    fn an_input_weighs_what_it_allocated() {
        let keys: Vec<String> = (0..1000).map(|_| String::from("C-x")).collect();
        let weight = crate::runtime::weight(&Input::Unsendable { keys });
        assert!(weight >= 1000 * (std::mem::size_of::<String>() + 3), "{weight}");
    }

    /// Inputs queued while the runtime was busy are answered in batches:
    /// the frontend is drawn while it works through them.
    #[test]
    fn queued_inputs_are_answered_in_batches() {
        let (events, deliver) = channel();
        let setup = |rt: &mut Runtime| {
            rt.eval(
                "(define-key! emacs-map \"<f5>\" 'eval-last-sexp)
                 (define slow 0)
                 (define-command (slow-count s n) \"Count, slowly.\"
                   (sleep 5) (set! slow (+ slow 1)) (message! s (number->string slow)))
                 (define-key! emacs-map \"<f6>\" 'slow-count)",
            )
            .unwrap();
        };
        let mut host = Host::start(None, "emacs".into(), setup, deliver);
        let release = tempfile::NamedTempFile::new().unwrap().into_temp_path();
        std::fs::remove_file(&release).unwrap();
        let wait = format!("(let w () (unless (file-exists? {:?}) (sleep 10) (w)))", release.display().to_string());
        evaluate_running(&mut host, &events, &wait);
        (0..40).for_each(|_| host.send(Input::Key { key: "<f6>".into(), at: Instant::now() }));
        std::fs::write(&release, "").unwrap();
        let counts = std::cell::RefCell::new(Vec::new());
        snapshot(&events, |s| {
            counts.borrow_mut().extend(s.echo.parse::<u32>());
            s.echo == "40"
        });
        let counts = counts.into_inner();
        assert!(counts.iter().any(|&n| n < 40), "answered only once all were handled: {counts:?}");
        host.close();
    }

    fn channel() -> (mpsc::Receiver<Event>, impl Fn(Event) + Send + Sync + 'static) {
        let (tx, events) = mpsc::channel();
        (events, move |e| {
            let _ = tx.send(e);
        })
    }

    fn keys(host: &mut Host, keys: &str) {
        keys.split(' ').for_each(|k| host.send(Input::Key { key: k.into(), at: Instant::now() }));
    }

    fn text(host: &mut Host, text: &str) {
        text.chars().for_each(|c| host.send(Input::Key { key: c.into(), at: Instant::now() }));
    }

    /// Two frontends on one runtime: what one types, the other shows; one
    /// quitting leaves the other, and the last one quitting ends the
    /// runtime.
    #[test]
    fn frontends_attach_to_one_runtime() {
        let (a_events, deliver) = channel();
        let mut a = Host::start(None, "emacs".into(), |_| {}, deliver);
        snapshot(&a_events, |_| true);
        let (b_events, deliver) = channel();
        let mut b = a.attach(None, "modal".into(), deliver);
        snapshot(&b_events, |_| true);
        text(&mut a, "hi");
        snapshot(&b_events, |s| s.pane().text == "hi");
        keys(&mut b, ": q RET");
        wait_before(&b_events, Instant::now() + Duration::from_secs(60), |e| matches!(e, Event::Output(Output::Quit)), "b to quit");
        b.close();
        text(&mut a, "!");
        snapshot(&a_events, |s| s.pane().text == "hi!");
        keys(&mut a, "C-x C-c");
        wait_before(&a_events, Instant::now() + Duration::from_secs(60), |e| matches!(e, Event::Output(Output::Quit)), "a to quit");
        let thread = a.shared.lock().unwrap().take_thread().unwrap();
        let deadline = Instant::now() + Duration::from_secs(60);
        while !thread.is_finished() {
            assert!(Instant::now() < deadline, "the runtime did not end");
            std::thread::sleep(Duration::from_millis(10));
        }
        a.close();
    }

    /// A runtime crashing takes every frontend's session down: each is
    /// brought back in the new runtime, whichever frontend restarts it.
    #[test]
    fn a_restart_brings_every_frontend_back() {
        let dir = tempfile::tempdir().unwrap();
        let (path, journal) = (dir.path().join("f.txt"), dir.path().join("f.journal"));
        std::fs::write(&path, "").unwrap();
        let (a_events, deliver) = channel();
        let mut a = Host::start(Some(File { path, journal }), "emacs".into(), |_| {}, deliver);
        let (b_events, deliver) = channel();
        let mut b = a.attach(None, "emacs".into(), deliver);
        keys(&mut b, "C-x 2");
        text(&mut a, "(%crash-runtime)");
        snapshot(&b_events, |s| s.panes.len() == 2 && s.pane().text == "(%crash-runtime)");
        keys(&mut a, "C-x C-e");
        ended(&a_events);
        ended(&b_events);
        assert!(b.restart());
        assert!(a.restart(), "restarted already");
        let s = snapshot(&a_events, |_| true);
        assert_eq!((s.panes.len(), s.pane().text.to_string()), (1, "(%crash-runtime)".into()));
        snapshot(&b_events, |s| s.panes.len() == 2);
        a.close();
        b.close();
    }

    /// A frontend sending Close is detached, as one whose session quits.
    #[test]
    fn closing_by_input_detaches() {
        let (a_events, deliver) = channel();
        let a = Host::start(None, "emacs".into(), |_| {}, deliver);
        snapshot(&a_events, |_| true);
        let (b_events, deliver) = channel();
        let mut b = a.attach(None, "emacs".into(), deliver);
        snapshot(&b_events, |_| true);
        b.send(Input::Close);
        wait_before(&b_events, Instant::now() + Duration::from_secs(60), |e| matches!(e, Event::Output(Output::Quit)), "b to quit");
        assert_eq!(a.shared.lock().unwrap().frontends.len(), 1);
        a.close();
    }

    /// A normal shutdown followed by a new runtime must not mark the earlier
    /// generation as given up, so in-flight `Eval`/`Open` calls can finish.
    #[test]
    fn superseding_a_normally_stopped_runtime_is_not_given_up() {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("socket");
        let (a_events, deliver) = channel();
        let a = Host::start(None, "emacs".into(), |_| {}, deliver);
        let shared = a.shared.clone();
        let _listener = a.listen(&socket).unwrap().expect("no other editor listens");
        snapshot(&a_events, |_| true);
        let started = dir.path().join("started");
        let release = dir.path().join("release");
        let code = format!(
            "(begin (close-port (open-output-file {:?})) (let loop () (unless (file-exists? {:?}) (loop))) 42)",
            started.display().to_string(),
            release.display().to_string(),
        );
        let sock_clone = socket.clone();
        let eval_thread = std::thread::spawn(move || {
            let req =
                crate::server::Request::Eval { source: code, module: None, detached: true, principal: None, timeout_ms: Some(15_000) };
            crate::server::eval(&sock_clone, &req)
        });
        let deadline = Instant::now() + Duration::from_secs(20);
        while !started.exists() {
            assert!(Instant::now() < deadline, "eval did not start");
            std::thread::sleep(Duration::from_millis(10));
        }
        // Close the last frontend (transitions G=1 to Down without giving it up),
        // then attach a new frontend (spawns G=2) while G=1 is still finishing eval.
        a.close();
        let (b_events, deliver) = channel();
        let b = attach(&shared, None, "emacs".into(), Arc::new(deliver)).unwrap();
        assert_eq!(b.generation(), 2);
        assert!(!shared.lock().unwrap().was_given_up(1));
        assert!(shared.lock().unwrap().is_abandoned(1));
        // Hold past server::GONE_CHECK (1s) so Eval polls was_given_up while G=2 is serving.
        std::thread::sleep(Duration::from_millis(1500));
        std::fs::write(&release, "").unwrap();
        let eval_res = eval_thread.join().unwrap().unwrap();
        assert_eq!(eval_res.result.unwrap(), "42");
        snapshot(&b_events, |_| true);
        b.close();
    }
}
