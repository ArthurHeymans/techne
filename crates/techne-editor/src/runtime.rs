//! The application runtime: a VM, the documents open in it, and for each
//! frontend attached to it a Lisp session that interprets its keys and
//! arranges views of the documents in its panes (`lisp/editor/main.scm`,
//! what it asks of a session in `host.scm`). The sessions share the
//! documents and buffers (EDITOR.md, section 6).
//!
//! Frontends talk to it only through `present`: inputs in, snapshots out.
//! It is single-threaded; a host runs it on its own thread (`serve`) and
//! moves the data across.

use std::{
    cell::RefCell,
    collections::{BTreeMap, HashMap, HashSet},
    path::{Path, PathBuf},
    rc::Rc,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
        mpsc,
    },
    time::{Duration, Instant},
};

use techne_text::{Assoc, Document, Range, Recovery};
pub use techne_vm::tasks::Progress;
use techne_vm::{
    api::{Arg as Val, Bytes, Foreign, FromValue, IntoValue, Value},
    vm::{Error, ExecId, Grants, InterruptHandle, Stop, Vm},
};

use crate::{
    Text, View,
    faces::{FaceRange, Faces},
    present::{
        Block, Color, Completion, Conceal, CursorShape, Display, Fold, Hang, Inlay, Input, KeyHint, LineNumbers, Minibuffer, Output, Pane,
        Place, Recenter, Row, Run, Slant, Snapshot, Style, Underline, ViewRequest, Weight,
    },
    server::Reply,
};

/// Where the editor's Lisp is: `editor/` in Techne's own
/// (`techne_vm::library::lisp_dir`).
pub fn lisp_dir() -> PathBuf {
    techne_vm::library::lisp_dir().join("editor")
}

/// Load the editor's application, its interface for extensions
/// (`(techne editor)`), and its built-in packages (`builtins.scm` says
/// which), in that order. The editor and process natives must already be
/// installed.
pub fn load_lisp(vm: &mut Vm) -> Result<(), Error> {
    for file in ["main.scm", "api.scm", "builtins.scm"] {
        vm.eval_source(&format!("(require {:?})", lisp_dir().join(file).display().to_string()))?;
    }
    Ok(())
}

/// The journal directory under `state`, made if missing. It is private, as
/// the journals in it are, also when it was made before it had to be.
fn journal_dir(state: &Path) -> std::io::Result<PathBuf> {
    let dir = state.join("techne/journals");
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.recursive(true).create(&dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(dir)
}

fn state_dir() -> std::io::Result<PathBuf> {
    std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .ok_or_else(|| std::io::Error::other("no XDG_STATE_HOME or HOME"))
}

/// The directory where edit journals live, without creating it.
pub fn journals_dir_ro() -> std::io::Result<PathBuf> {
    Ok(state_dir()?.join("techne/journals"))
}

fn journal_named_in(state: &Path, path: &Path) -> std::io::Result<PathBuf> {
    let hash = techne_text::journal::hash(path.as_os_str().as_encoded_bytes());
    let name: String = hash[..12].iter().map(|b| format!("{b:02x}")).collect();
    Ok(journal_dir(state)?.join(format!("{name}.journal")))
}

/// The journal of the file whose true name is `path`, which may not
/// exist yet (`journal_for`).
pub fn journal_named(path: &Path) -> std::io::Result<PathBuf> {
    journal_named_in(&state_dir()?, path)
}

/// Unsaved edits of a file are journaled under the state directory, named by
/// a hash of the file's absolute path.
pub fn journal_for(path: &Path) -> std::io::Result<PathBuf> {
    let canonical = techne_text::document::file_path(path)?;
    let abs = std::path::absolute(path)?;
    journal_for_pinned(&canonical, (abs != canonical).then_some(abs.as_path()))
}

fn journal_for_pinned_in(state: &Path, canonical: &Path, alias: Option<&Path>) -> std::io::Result<PathBuf> {
    let target = journal_named_in(state, canonical)?;
    if let Some(extra) = alias
        && extra != canonical
    {
        let legacy = journal_named_in(state, extra)?;
        if legacy != target && legacy.try_exists()? {
            techne_text::journal::migrate(&legacy, &target)?;
        }
    }
    Ok(target)
}

/// Compute the journal path for a pinned canonical local file `canonical`,
/// migrating any legacy journal stored under `alias` without re-resolving
/// either path on disk.
pub fn journal_for_pinned(canonical: &Path, alias: Option<&Path>) -> std::io::Result<PathBuf> {
    journal_for_pinned_in(&state_dir()?, canonical, alias)
}

/// Compute the journal path for `path` without creating the journal directory
/// or migrating any legacy journal. Used for read-only fail-closed checks
/// before opening a file under `Retention::None`.
pub fn journal_path_ro(path: &Path) -> std::io::Result<PathBuf> {
    let state = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))
        .ok_or_else(|| std::io::Error::other("no XDG_STATE_HOME or HOME"))?;
    let hash = techne_text::journal::hash(path.as_os_str().as_encoded_bytes());
    let name: String = hash[..12].iter().map(|b| format!("{b:02x}")).collect();
    Ok(state.join("techne/journals").join(format!("{name}.journal")))
}

/// Fail closed if a journal (canonical or legacy) already exists on disk or
/// is locked by another process for pinned canonical local `canonical` (and
/// optional `alias`), without re-resolving or creating any directory, journal,
/// or lock file.
pub(crate) fn check_no_existing_journal(canonical: &Path, alias: Option<&Path>) -> Result<(), String> {
    let canonical_j = journal_path_ro(canonical).map_err(|e| format!("{}: {e}", canonical.display()))?;
    techne_text::journal::check_no_journal(&canonical_j).map_err(|e| format!("{}: {e}", canonical.display()))?;
    if let Some(extra) = alias
        && extra != canonical
    {
        let legacy_j = journal_path_ro(extra).map_err(|e| format!("{}: {e}", extra.display()))?;
        if legacy_j != canonical_j {
            techne_text::journal::check_no_journal(&legacy_j).map_err(|e| format!("{}: {e}", extra.display()))?;
        }
    }
    Ok(())
}

/// As `check_no_existing_journal`, for a remote location `name`.
pub(crate) fn check_no_existing_remote_journal(name: &str) -> Result<(), String> {
    let j = journal_path_ro(Path::new(name)).map_err(|e| format!("{name}: {e}"))?;
    techne_text::journal::check_no_journal(&j).map_err(|e| format!("{name}: {e}"))
}

/// How far past a pane's scroll anchor layers are asked for highlights:
/// more than a screen, so that drawing never runs Lisp.
/// How far past the scroll anchor syntax highlights are collected: a
/// screen and then some, as a search's matches are.
const SYNTAX_WINDOW: usize = 16 << 10;

const LAYER_WINDOW: usize = 64 * 1024;

/// Attempts to collect layers while their text and scroll stay put. A
/// callback that keeps editing must not keep a snapshot from finishing.
const LAYER_TRIES: usize = 3;

/// A frontend attached to a runtime, by the number its host gave it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Client(pub u64);

impl Client {
    /// The frontend a runtime is made for by `open` and `with_document`,
    /// which the methods not naming one act for.
    pub const FIRST: Client = Client(0);
}

/// A file to open, and where its unsaved edits are journaled.
#[derive(Clone, Debug)]
pub struct File {
    pub path: PathBuf,
    pub journal: PathBuf,
}

/// What a runtime gets while it serves (`Runtime::serve`).
pub enum Msg {
    /// A frontend attaches (`Runtime::attach`), its inputs interrupted
    /// with `interrupts`. `state` is its session as it last sent it
    /// (`Output::Session`), brought back after a crash.
    Attach {
        client: Client,
        file: Option<File>,
        profile: String,
        state: Option<String>,
        interrupts: Arc<Interrupts>,
    },
    /// An input from an attached frontend, counted in its backlog until
    /// taken.
    Input(Client, Input, Admitted),
    /// Show the file at `path` in the session used last, for another
    /// program (`server`): `reply` gets `Opened`, or `Failed`, and with
    /// `wait`, `Done` once the file is done with. It is dropped after
    /// the last. `id` is the request's, unique to the process.
    Open {
        id: usize,
        path: PathBuf,
        wait: bool,
        reply: mpsc::Sender<Reply>,
    },
    /// Request a screenshot in the selected Scheme session.
    Capture {
        path: PathBuf,
        lease: Arc<crate::capture::Lease>,
        reply: mpsc::Sender<Reply>,
    },
    /// A caller expired or disconnected; retire its jobs even while no
    /// frontend frame is being drawn.
    CaptureCancelled,
    Recording {
        path: Option<PathBuf>,
        frames: usize,
        interval_ms: usize,
        reply: mpsc::Sender<Reply>,
    },
    /// A frontend completed a capture (not interruptible keyboard input).
    Captured {
        client: Client,
        id: usize,
        result: Result<crate::present::CapturedFrame, String>,
    },
    /// Evaluate `source` for another program (`server`): in `module`, in
    /// the session used last or, `detached`, in one no frontend shows, as
    /// an operation run for `principal`. Killed past `deadline`, and
    /// stopped by C-g in any frontend. `reply` gets `Evaluated`,
    /// `EvalFailed` or `Failed`.
    Eval {
        source: String,
        module: String,
        detached: bool,
        principal: String,
        deadline: Duration,
        reply: mpsc::Sender<Reply>,
    },
    /// The program of request `id` stopped waiting (`Open`).
    Gone(usize),
    /// A background task woke. One is queued at a time, however many
    /// tasks wake before the runtime takes it.
    Wake,
    /// End: no frontend is attached, and none will be.
    Stop,
}

pub struct Runtime {
    vm: Vm,
    /// The documents of files, by path, shared by all the sessions.
    documents: crate::Documents,
    /// The recovery result of the most recently opened decoded document,
    /// so `attach` can report replayed edits for codec-backed journaled files.
    last_recovery: crate::LastRecovery,
    /// The document the runtime was opened with.
    doc: Option<Rc<RefCell<Document>>>,
    clients: BTreeMap<Client, Attached>,
    /// The frontend whose session Lisp is called for.
    serving: Client,
    next_id: u64,
    /// Programs whose async open (`Msg::Open`) is still in flight: `(wait, reply)`.
    opening: HashMap<usize, (bool, mpsc::Sender<Reply>)>,
    /// The programs waiting until a file they opened is done with, by the
    /// id of their request, which Lisp knows them by (`Msg::Open`).
    waiting: HashMap<usize, mpsc::Sender<Reply>>,
    captures: HashMap<usize, (Arc<crate::capture::Lease>, mpsc::Sender<Reply>)>,
    /// Issued frame requests, including Scheme's screenshots/recordings.
    /// Reject late/duplicate pixels before copying them into the VM heap.
    outstanding_frames: HashSet<(Client, usize)>,
    /// How long a call into Lisp for a part of a snapshot may run
    /// (`call`).
    deadline: Duration,
    watch: crate::deadline::Watch,
    /// The procedures that ran past their deadline, by name: not called
    /// again until redefined.
    stalled: HashMap<String, Value>,
    /// Errors no command raised, since `take_errors`: of an input outside
    /// its command, of a part of a snapshot, of listing the bindings.
    errors: Vec<String>,
    /// Lisp's faces, composing a snapshot's highlights with them
    /// (`crate::faces`); refreshed when their generation changes.
    faces: Faces,
    /// The face generation whose table failed to be taken, not asked
    /// for again until the faces change (`refresh_faces`).
    faces_failed: Option<u64>,
    /// Tree-sitter syntax: the bottom layer of a document pane's
    /// highlights (`crate::syntax`).
    syntax: crate::syntax::Shared,
}

/// How long a call into Lisp between inputs (a part of a snapshot, the
/// session's state, whether it quit) may run before it is killed: a
/// safety net against a procedure that does not end, not the keystroke
/// budget. Ten times that in a debug build.
pub const PART_DEADLINE: Duration = Duration::from_millis(if cfg!(debug_assertions) { 2500 } else { 250 });

/// How long the calls into Lisp that open files may run before they are
/// killed: starting a session, restoring one, opening a file for another
/// program. Ten times that in a debug build.
pub const OPEN_DEADLINE: Duration = Duration::from_millis(if cfg!(debug_assertions) { 100_000 } else { 10_000 });

/// How long a batch of inputs may take before the runtime answers with
/// snapshots, taking the inputs still queued after: a flood of inputs
/// does not keep the frontends from being drawn.
const BATCH: Duration = Duration::from_millis(50);

/// The nursery window of the editor's world (`Vm::set_nursery_window`):
/// minor collections short enough for interaction, at some throughput
/// (runtime/TECHNE-VM.md, "Results").
const NURSERY_WINDOW: usize = 2 << 20;

/// The errors no command raised a runtime keeps, at most: all a session
/// that never asks for them holds.
const ERRORS_MAX: usize = 64;

/// The error of a call into Lisp that was not made: its procedure ran past
/// its deadline before and has not been redefined since.
const STALLED: &str = "ran past its deadline; not called until redefined";

/// The call was killed at its deadline, or not made because it was before.
fn stalled(e: &Error) -> bool {
    e.is_kill() || e.msg == STALLED
}

/// What a part of a snapshot is: its value, its last good value if its
/// call stalled, else what `failed` makes of the error.
fn part<T>(result: Result<T, Error>, last: Option<T>, failed: impl FnOnce(Error) -> T) -> T {
    match result {
        Ok(v) => v,
        Err(e) if stalled(&e) && last.is_some() => last.expect("checked"),
        Err(e) => failed(e),
    }
}

/// A frontend attached, and its session.
struct Attached {
    session: Value,
    /// The panes' views, by id, as of the last snapshot.
    views: HashMap<u64, Rc<RefCell<View>>>,
    /// When the inputs not yet answered by a snapshot were made.
    pending: Vec<Instant>,
    /// The session's state as last sent.
    state: Option<String>,
    /// Which of its inputs are interrupted (`Interrupts`).
    interrupts: Arc<Interrupts>,
    /// The number of its next input (`Interrupts`).
    next: u64,
    /// The last snapshot sent: a part whose call stalled keeps its value.
    last: Option<Snapshot>,
    /// Only Scheme's layers: presentation-owned faces are always recomputed.
    layers: HashMap<u64, (u64, usize, Vec<FaceRange>)>,
    /// Each view's syntax language as Lisp last said: kept when a later
    /// `pane-display` stalls, so the syntax layer does not go with it.
    languages: HashMap<u64, Option<String>>,
    /// Where its host counts the inputs it sends: those it refused are
    /// reported as it is answered. Known once one of its inputs is taken.
    backlog: Option<Arc<Backlog>>,
}

impl Attached {
    /// The runtime took `input`: the next snapshot answers it, whether it
    /// was handled or not (discarded by C-g, or its session failed), so
    /// the frontend never waits on it.
    fn taken(&mut self, input: &Input) {
        if let Some(at) = input.instant() {
            self.pending.push(at);
        }
    }
}

/// Stops a frontend's inputs from another thread, as C-g does in Emacs: a
/// key whose command evaluates forever is broken, and the inputs queued
/// behind it are discarded. A frontend's inputs are numbered from 0 in the
/// order it sends them, and each is handled as an execution of its own
/// (`techne_vm::stop`): C-g reaches that execution only, not another
/// frontend's command, a background task or what runs between inputs (a
/// snapshot). A command may catch the break and go on; stopping it again,
/// as a second C-g does, kills it.
#[derive(Default)]
pub struct Interrupts(Mutex<Gate>);

#[derive(Default)]
struct Gate {
    /// Inputs numbered below are stopped or discarded.
    before: u64,
    /// The input being handled, its execution, and whether it was broken.
    handling: Option<(u64, ExecId, bool)>,
    /// What runs for no input that C-g stops too (`hold`), and whether it
    /// was broken.
    held: Option<(ExecId, bool)>,
    stop: Option<InterruptHandle>,
}

impl Interrupts {
    /// Stop the inputs numbered below `n`: the one being handled is broken
    /// (it raises the condition "interrupted", which its command shows as
    /// its error), or killed if it was broken already; those not handled
    /// yet are discarded. What runs held (`hold`) is stopped so too.
    pub fn interrupt_before(&self, n: u64) {
        self.stop_before(n, false);
    }

    /// Kill the input being handled if it is numbered below `n`, and
    /// discard those after it that are: the frontend is closing. What runs
    /// held is no input of this frontend's, and runs on.
    pub fn kill_before(&self, n: u64) {
        self.stop_before(n, true);
    }

    fn stop_before(&self, n: u64, kill: bool) {
        let mut gate = self.0.lock().expect("the gate");
        let gate = &mut *gate;
        gate.before = gate.before.max(n);
        let Some(stop) = &gate.stop else { return };
        if let Some((k, exec, broken)) = &mut gate.handling
            && *k < gate.before
        {
            stop.stop(*exec, if kill || *broken { Stop::Kill } else { Stop::Break });
            *broken = true;
        }
        // Whatever N is: this is called as C-g is typed, not when the
        // runtime takes it, so this one was typed while it ran.
        if !kill && let Some((exec, broken)) = &mut gate.held {
            stop.stop(*exec, if *broken { Stop::Kill } else { Stop::Break });
            *broken = true;
        }
    }

    /// Start handling input `k` as the execution `exec`; false when it is
    /// discarded.
    fn start(&self, k: u64, exec: ExecId) -> bool {
        let mut gate = self.0.lock().expect("the gate");
        let go = k >= gate.before;
        gate.handling = go.then_some((k, exec, false));
        go
    }

    /// Let C-g reach `exec`, which runs no input of this frontend (another
    /// program's evaluation): a C-g sent from now on breaks it, and a
    /// second kills it, as they would an input's. Until `release`.
    fn hold(&self, exec: ExecId) {
        self.0.lock().expect("the gate").held = Some((exec, false));
    }

    /// What `hold` held has ended.
    fn release(&self) {
        self.0.lock().expect("the gate").held = None;
    }

    /// Input `k` was handled.
    fn end(&self) {
        self.0.lock().expect("the gate").handling = None;
    }
}

/// What a frontend sent that its runtime has not taken yet: the inputs and
/// their bytes, which the host bounds (`host::Host::send`).
#[derive(Debug, Default)]
pub struct Backlog {
    inputs: AtomicUsize,
    bytes: AtomicUsize,
    /// Inputs refused since the runtime last reported them.
    discarded: AtomicUsize,
}

impl Backlog {
    /// The inputs, and their bytes.
    pub fn len(&self) -> (usize, usize) {
        (self.inputs.load(Ordering::Acquire), self.bytes.load(Ordering::Acquire))
    }

    /// Count `input`, until the `Admitted` returned is dropped (the runtime
    /// took it, or ended).
    pub fn admit(self: &Arc<Self>, input: &Input) -> Admitted {
        let bytes = weight(input);
        self.inputs.fetch_add(1, Ordering::AcqRel);
        self.bytes.fetch_add(bytes, Ordering::AcqRel);
        Admitted { backlog: self.clone(), bytes }
    }

    /// Count an input refused, which the runtime reports when it next
    /// answers the frontend (`take_discarded`).
    pub fn discard(&self) {
        self.discarded.fetch_add(1, Ordering::AcqRel);
    }

    /// The inputs refused since this was last asked.
    pub fn take_discarded(&self) -> usize {
        self.discarded.swap(0, Ordering::AcqRel)
    }
}

/// An input counted in its frontend's backlog (`Backlog::admit`).
#[derive(Debug)]
pub struct Admitted {
    backlog: Arc<Backlog>,
    bytes: usize,
}

impl Drop for Admitted {
    fn drop(&mut self) {
        self.backlog.inputs.fetch_sub(1, Ordering::AcqRel);
        self.backlog.bytes.fetch_sub(self.bytes, Ordering::AcqRel);
    }
}

/// The bytes an input holds while queued: what it allocated, spare
/// capacity included.
pub(crate) fn weight(input: &Input) -> usize {
    std::mem::size_of::<Input>()
        + match input {
            Input::Key { key, .. } | Input::Desktop { state: key } => key.capacity(),
            Input::Unsendable { keys } => {
                keys.capacity() * std::mem::size_of::<String>() + keys.iter().map(String::capacity).sum::<usize>()
            }
            Input::Unrecognized { input: text } | Input::Clipboard { text } | Input::Text { text, .. } => text.capacity(),
            Input::Click { .. }
            | Input::Scroll { .. }
            | Input::Edge { .. }
            | Input::Viewport { .. }
            | Input::Pointer { .. }
            | Input::Focus { .. }
            | Input::Close => 0,
        }
}

/// The Lisp procedures the runtime calls, by name: each is looked up when
/// it is called, so redefining one while running takes effect at once.
const PROCS: [&str; 51] = [
    "editor-restore-packages!",
    "editor-desktop!",
    "editor-pointer!",
    "editor-focus-event!",
    "editor-cancel-capture!",
    "editor-cancel-captures!",
    "editor-record!",
    "editor-stop-record!",
    "editor-capture-request!",
    "editor-take-captures!",
    "editor-captured!",
    "editor-open!",
    "%attach-file-visit!",
    "keep-histories!",
    "editor-take-opened!",
    "editor-take-failed!",
    "editor-take-done!",
    "editor-forget!",
    "editor-detach!",
    "editor-select!",
    "editor-completion",
    "pane-display",
    "editor-press",
    "editor-viewport!",
    "editor-click",
    "editor-panes",
    "editor-focus",
    "pane-status",
    "echo-line",
    "pane-layers",
    "pane-inlays",
    "pane-projections",
    "pane-folds",
    "face-table",
    "face-generation",
    "cursor-shape",
    "session-quit?",
    "editor-message!",
    "bound-keys",
    "editor-unsendable!",
    "editor-minibuffer",
    "editor-pane-places",
    "editor-key-hints",
    "editor-take-request!",
    "editor-paged!",
    "editor-insert-text!",
    "editor-session-state",
    "editor-restore!",
    "editor-clipboard!",
    "editor-clipboard-out",
    "editor-take-violations!",
];

impl Runtime {
    /// Open `path` with its journal and start a session with the named key
    /// profile ("emacs" or "modal").
    pub fn open(path: &Path, journal: &Path, profile: &str) -> Result<(Runtime, Recovery), String> {
        let mut runtime = Runtime::new().map_err(|e| e.to_string())?;
        let file = File { path: path.to_owned(), journal: journal.to_owned() };
        let recovery = runtime.attach(Client::FIRST, Some(&file), profile)?.unwrap_or(Recovery::Clean);
        Ok((runtime, recovery))
    }

    /// A runtime with a session over `doc`, keys read by `profile`.
    pub fn with_document(doc: Document, profile: &str) -> Result<Runtime, Error> {
        Runtime::with_document_granted(doc, profile, Grants::ALL)
    }

    /// As `with_document`, the runtime's world granted only `grants`: what
    /// it is not granted its natives refuse (a fuzzer's runtime neither
    /// writes files nor starts processes).
    pub fn with_document_granted(doc: Document, profile: &str, grants: Grants) -> Result<Runtime, Error> {
        let mut runtime = Runtime::granted(grants)?;
        let doc = Rc::new(RefCell::new(doc));
        if let Some(path) = doc.borrow().path() {
            runtime.documents.borrow_mut().insert(path.to_owned(), Rc::downgrade(&doc));
        }
        runtime.doc = Some(doc.clone());
        runtime.start_session(Client::FIRST, Some(View::of_document(doc, "user")), profile)?;
        Ok(runtime)
    }

    /// A runtime with the editor loaded and no frontend attached.
    pub fn new() -> Result<Runtime, Error> {
        Runtime::granted(Grants::ALL)
    }

    /// A runtime whose world is granted only `grants`.
    pub fn granted(grants: Grants) -> Result<Runtime, Error> {
        let documents = crate::Documents::default();
        let last_recovery = crate::LastRecovery::default();
        let syntax = crate::syntax::Shared::default();
        let mut vm = Vm::with_grants(grants);
        crate::install_with(&mut vm, documents.clone(), last_recovery.clone(), syntax.clone());
        techne_node::install(&mut vm)?;
        techne_net::install(&mut vm)?;
        load_lisp(&mut vm)?;
        for name in PROCS {
            if vm.get_global(name).is_none() {
                return Err(Error::new(format!("main.scm does not define {name}")));
            }
        }
        // Loaded with the default window, for throughput; interactive
        // from here.
        vm.set_nursery_window(NURSERY_WINDOW);
        let watch = crate::deadline::Watch::new(vm.interrupt_handle());
        Ok(Runtime {
            vm,
            documents,
            last_recovery,
            doc: None,
            clients: BTreeMap::new(),
            serving: Client::FIRST,
            next_id: 0,
            opening: HashMap::new(),
            waiting: HashMap::new(),
            captures: HashMap::new(),
            outstanding_frames: HashSet::new(),
            deadline: PART_DEADLINE,
            watch,
            stalled: HashMap::new(),
            errors: Vec::new(),
            faces: Faces::empty(),
            faces_failed: None,
            syntax,
        })
    }

    /// Inspect `f` for canonical path, codec match (on canonical or raw path),
    /// and private profile requirement. Fails closed on unrepresentable
    /// non-UTF-8 paths or any matcher error.
    fn inspect_attach_file(&mut self, f: &File) -> Result<(PathBuf, String, String, bool, bool), String> {
        let canonical = techne_text::document::file_path(&f.path).map_err(|e| format!("{}: {e}", f.path.display()))?;
        let path_str = canonical
            .clone()
            .into_os_string()
            .into_string()
            .map_err(|_| format!("{}: canonical path is not valid UTF-8", f.path.display()))?;
        let raw_str = std::path::absolute(&f.path)
            .map_err(|e| format!("{}: {e}", f.path.display()))?
            .into_os_string()
            .into_string()
            .map_err(|_| format!("{}: path is not valid UTF-8", f.path.display()))?;
        let has_codec = if self.vm.get_global("codec-for-path").is_some() {
            let canon_codec = self
                .call_within("codec-for-path", &[Arg::Str(path_str.clone())], OPEN_DEADLINE)
                .map_err(|e| format!("{}: codec matcher failed: {e}", f.path.display()))?
                .is_truthy();
            let raw_codec = if !canon_codec && raw_str != path_str {
                self.call_within("codec-for-path", &[Arg::Str(raw_str.clone())], OPEN_DEADLINE)
                    .map_err(|e| format!("{}: codec matcher failed: {e}", f.path.display()))?
                    .is_truthy()
            } else {
                false
            };
            canon_codec || raw_codec
        } else {
            false
        };
        let is_private = if self.vm.get_global("private-path?").is_some() {
            let canon_priv = self
                .call_within("private-path?", &[Arg::Str(path_str.clone())], OPEN_DEADLINE)
                .map_err(|e| format!("{}: privacy check failed: {e}", f.path.display()))?
                .is_truthy();
            let raw_priv = if !canon_priv && raw_str != path_str {
                self.call_within("private-path?", &[Arg::Str(raw_str.clone())], OPEN_DEADLINE)
                    .map_err(|e| format!("{}: privacy check failed: {e}", f.path.display()))?
                    .is_truthy()
            } else {
                false
            };
            canon_priv || raw_priv
        } else {
            false
        };
        Ok((canonical, path_str, raw_str, has_codec, is_private))
    }

    /// Attach a frontend as `client`, its keys read by `profile`: its
    /// session shows `file`, opened with its journal unless it is open
    /// already, and without one what the current session shows. Returns
    /// what was recovered from the journal when the file was opened.
    pub fn attach(&mut self, client: Client, file: Option<&File>, profile: &str) -> Result<Option<Recovery>, String> {
        let opened = match file {
            None => None,
            Some(f) => {
                let (canonical, canon_str, abs_str, has_codec, is_private) = self.inspect_attach_file(f)?;
                if has_codec || is_private {
                    self.last_recovery.borrow_mut().take();
                    let alias_arg = if abs_str != canon_str { Arg::Str(abs_str) } else { Arg::Bool(false) };
                    let journal_arg = if !is_private && !f.journal.as_os_str().is_empty() {
                        let journal_str =
                            f.journal.to_str().ok_or_else(|| format!("{}: journal path is not valid UTF-8", f.journal.display()))?;
                        Arg::Str(journal_str.to_string())
                    } else {
                        Arg::Bool(false)
                    };
                    let val = if self.vm.get_global("%attach-file-document").is_some() {
                        self.call_within("%attach-file-document", &[Arg::Str(canon_str), journal_arg, alias_arg], OPEN_DEADLINE)
                            .map_err(|e| e.to_string())?
                    } else {
                        self.call_within("file-document", &[Arg::Str(canon_str)], OPEN_DEADLINE).map_err(|e| e.to_string())?
                    };
                    let doc: Foreign<RefCell<Document>> = self.vm.get(&val).map_err(|e| e.to_string())?;
                    let recovery = self.last_recovery.borrow_mut().take().filter(|(id, _)| *id == doc.0.borrow().id()).map(|(_, r)| r);
                    Some((doc.0, recovery))
                } else {
                    let abs = std::path::absolute(&f.path).ok();
                    let alias = abs.as_deref().filter(|a| *a != canonical.as_path());
                    Some(crate::open_shared_pinned(&self.documents, &canonical, || {
                        if f.journal.as_os_str().is_empty() {
                            journal_for_pinned(&canonical, alias).map_err(|e| format!("{}: {e}", canonical.display()))
                        } else {
                            Ok(f.journal.clone())
                        }
                    })?)
                }
            }
        };
        if let Some((doc, _)) = &opened
            && self.doc.is_none()
        {
            self.doc = Some(doc.clone());
        }
        let (view, recovery) = opened.map_or((None, None), |(doc, r)| (Some(View::of_document(doc, "user")), r));
        self.start_session(client, view, profile).map_err(|e| e.to_string())?;
        if let Some(Recovery::Replayed { transactions, .. }) = &recovery {
            self.message(&format!("Recovered {transactions} unsaved edits from the journal")).map_err(|e| e.to_string())?;
        }
        Ok(recovery)
    }

    /// Attach a frontend inside `serve` (`Msg::Attach`): fast non-codec files
    /// attach synchronously as `attach` does, while codec-backed files start
    /// the session immediately and return `(canonical, journal_arg, alias_arg)`
    /// to launch asynchronously via `%attach-file-visit!` without blocking the
    /// daemon or re-resolving the classified path.
    fn attach_live(&mut self, client: Client, file: Option<&File>, profile: &str) -> Result<Option<(String, Arg, Arg)>, String> {
        if let Some(f) = file {
            let (_canonical, canon_str, abs_str, has_codec, is_private) = self.inspect_attach_file(f)?;
            if has_codec {
                let alias_arg = if abs_str != canon_str { Arg::Str(abs_str) } else { Arg::Bool(false) };
                let journal_arg = if !is_private && !f.journal.as_os_str().is_empty() {
                    let journal_str =
                        f.journal.to_str().ok_or_else(|| format!("{}: journal path is not valid UTF-8", f.journal.display()))?;
                    Arg::Str(journal_str.to_string())
                } else {
                    Arg::Bool(false)
                };
                self.start_session(client, None, profile).map_err(|e| e.to_string())?;
                return Ok(Some((canon_str, journal_arg, alias_arg)));
            }
        }
        self.attach(client, file, profile)?;
        Ok(None)
    }

    fn start_session(&mut self, client: Client, view: Option<View>, profile: &str) -> Result<(), Error> {
        let view = view.map(|v| Rc::new(RefCell::new(v)));
        let args = [view.clone().map_or(Arg::Bool(false), Arg::View), Arg::Str(profile.to_string())];
        let session = self.call_within("start-session", &args, OPEN_DEADLINE)?;
        let views = view.map(|v| {
            let id = v.borrow().id();
            (id, v)
        });
        let views = views.into_iter().collect();
        let attached = Attached {
            session,
            views,
            pending: Vec::new(),
            state: None,
            interrupts: Arc::default(),
            next: 0,
            last: None,
            layers: HashMap::new(),
            languages: HashMap::new(),
            backlog: None,
        };
        self.clients.insert(client, attached);
        self.serving = client;
        Ok(())
    }

    /// Detach `client`: its session ends; the buffers it showed stay.
    pub fn detach(&mut self, client: Client) {
        if self.clients.contains_key(&client) {
            self.serving = client;
            let cancelled =
                self.call("editor-cancel-captures!", &[Arg::Session]).and_then(|v| self.vm.get::<Vec<usize>>(&v)).unwrap_or_default();
            for id in cancelled {
                if let Some((lease, reply)) = self.captures.remove(&id) {
                    let answer = lease.cancel().unwrap_or_else(|| Reply::Failed("the frontend detached before capture completed".into()));
                    let _ = reply.send(answer);
                }
            }
            if let Err(e) = self.call("editor-detach!", &[Arg::Session]) {
                eprintln!("techne: editor-detach!: {e}");
            }
            self.clients.remove(&client);
            self.outstanding_frames.retain(|(owner, _)| *owner != client);
        }
    }

    /// The frontends attached.
    pub fn clients(&self) -> impl Iterator<Item = Client> + '_ {
        self.clients.keys().copied()
    }

    /// The document the runtime was opened with.
    pub fn document(&self) -> Option<&Rc<RefCell<Document>>> {
        self.doc.as_ref()
    }

    /// Interrupt the inputs of `client` with `interrupts` when it serves.
    pub fn set_interrupts(&mut self, client: Client, interrupts: Arc<Interrupts>) {
        if let Some(a) = self.clients.get_mut(&client) {
            a.interrupts = interrupts;
        }
    }

    /// Act for `client`: the methods that do not name one act for it.
    pub fn select(&mut self, client: Client) -> Result<(), Error> {
        if !self.clients.contains_key(&client) {
            return Err(Error::new(format!("no frontend {} is attached", client.0)));
        }
        self.serving = client;
        self.call("editor-select!", &[Arg::Session]).map(drop)
    }

    /// Handle one input of the frontend acted for. Errors in Lisp outside
    /// a command become the session's message rather than ending the
    /// session. Returns `Output::Quit` when the session quits.
    pub fn handle(&mut self, input: Input) -> Option<Output> {
        if let Some(a) = self.clients.get_mut(&self.serving) {
            a.taken(&input);
        }
        let exec = self.vm.new_execution();
        self.handle_as(exec, input, false)
    }

    /// Handle `input` as the execution `exec` (`Vm::new_execution`), which
    /// stops reach (`Interrupts`), the session acted for selected first
    /// with `select`; its error, if any, is shown after it.
    fn handle_as(&mut self, exec: ExecId, input: Input, select: bool) -> Option<Output> {
        if matches!(input, Input::Close) {
            self.vm.discard_execution(exec);
            return Some(Output::Quit);
        }
        self.vm.enter_execution(exec);
        let selected = if select { self.call("editor-select!", &[Arg::Session]).map(drop) } else { Ok(()) };
        let result = selected.and_then(|()| self.handle_input(input));
        self.vm.leave_execution(exec);
        if let Err(e) = result {
            if !e.is_kill() && !e.is_interrupt() {
                self.note_error(format!("input: {e}"));
            }
            let _ = self.message(&if e.is_kill() { "Quit (killed)".to_string() } else { e.to_string() });
        }
        self.quitting().then_some(Output::Quit)
    }

    fn handle_input(&mut self, input: Input) -> Result<(), Error> {
        let views = self.clients.get(&self.serving).map(|a| a.views.clone()).unwrap_or_default();
        match input {
            Input::Desktop { state } => self.call("editor-desktop!", &[Arg::Session, Arg::Str(state)]).map(drop),
            Input::Key { key, .. } => self.call("editor-press", &[Arg::Session, Arg::Str(key)]).map(drop),
            Input::Click { view, revision, pos, extend, .. } => {
                // Re-resolve a click on an older snapshot; refuse one whose
                // text is gone rather than apply it to other text.
                match views.get(&view).cloned() {
                    None => self.message("The pane clicked on is gone"),
                    Some(v) => {
                        let mapped = v.borrow().text().map_pos(pos, Assoc::Before, revision);
                        match mapped {
                            Some((p, false)) => {
                                let args = [Arg::Session, Arg::View(v), Arg::Int(p), Arg::Bool(extend)];
                                self.call("editor-click", &args).map(drop)
                            }
                            _ => self.message("The text clicked on has changed"),
                        }
                    }
                }
            }
            Input::Scroll { view, revision, anchor, caret } => match views.get(&view).cloned() {
                Some(v) => {
                    let scrolled = v.borrow_mut().scroll_to(anchor, revision).map_err(Error::new);
                    let mapped = caret.and_then(|p| v.borrow().text().map_pos(p, Assoc::Before, revision));
                    match (scrolled, mapped) {
                        (Ok(()), Some((p, _))) => self.call("editor-paged!", &[Arg::Session, Arg::View(v), Arg::Int(p)]).map(drop),
                        (result, _) => result,
                    }
                }
                None => Ok(()),
            },
            Input::Edge { view, end } => match views.get(&view) {
                Some(_) => self.message(if end { "End of buffer" } else { "Beginning of buffer" }),
                None => Ok(()),
            },
            Input::Unsendable { keys } => self.call("editor-unsendable!", &[Arg::Session, Arg::Strs(keys)]).map(drop),
            Input::Unrecognized { input } => self.message(&format!("Unrecognized input: {input}")),
            Input::Clipboard { text } => self.call("editor-clipboard!", &[Arg::Session, Arg::Str(text)]).map(drop),
            Input::Viewport { columns, rows, split_gap } => {
                self.call("editor-viewport!", &[Arg::Session, Arg::Int(columns), Arg::Int(rows), Arg::Int(split_gap)]).map(drop)
            }
            Input::Pointer { view, column, row, code, release } => {
                if let Some(v) = views.get(&view).cloned() {
                    self.call(
                        "editor-pointer!",
                        &[Arg::Session, Arg::View(v), Arg::Int(column), Arg::Int(row), Arg::Int(code), Arg::Bool(release)],
                    )
                    .map(drop)
                } else {
                    Ok(())
                }
            }
            Input::Focus { focused } => self.call("editor-focus-event!", &[Arg::Session, Arg::Bool(focused)]).map(drop),
            Input::Text { text, .. } => self.call("editor-insert-text!", &[Arg::Session, Arg::Str(text)]).map(drop),
            Input::Close => Ok(()),
        }
    }

    /// Whether the session acted for has been asked to end.
    fn quitting(&mut self) -> bool {
        self.call("session-quit?", &[Arg::Session]).is_ok_and(|v| v.is_truthy())
    }

    /// The key sequences the session binds, in Emacs notation, sorted.
    pub fn bindings(&mut self) -> Vec<String> {
        let keys = self.call("bound-keys", &[Arg::Session]).and_then(|v| self.vm.get(&v));
        let mut keys: Vec<String> = match keys {
            Ok(keys) => keys,
            Err(e) => {
                self.note_error(format!("bound-keys: {e}"));
                Vec::new()
            }
        };
        keys.sort();
        keys
    }

    /// Serve the frontends attached and those attaching: each gets a
    /// snapshot and the bindings when it attaches, then its inputs are
    /// handled as they come. Every batch of messages is answered with a
    /// snapshot for each frontend, as an input of one may change what
    /// another shows. Between inputs, background Lisp tasks run; when one
    /// wakes (a process wrote, a timer fired) the frontends get a snapshot
    /// too, so their effects show as they happen. `wake` is a sender of
    /// `inputs`, for the VM to say a task woke. `send` delivers an output
    /// to a frontend and wakes it. A frontend whose session quits gets
    /// `Output::Quit` and is detached. Returns on `Msg::Stop`, or when no
    /// more can come.
    pub fn serve(mut self, inputs: mpsc::Receiver<Msg>, wake: mpsc::Sender<Msg>, send: impl Fn(Client, Output)) {
        // A task waking queues `Wake` unless one is queued already: wakes
        // as often as output comes do not pile up.
        let woken = Arc::new(AtomicBool::new(false));
        let theirs = woken.clone();
        // The syntax worker landing a tree wakes it too: the tree is
        // installed by the snapshot that follows.
        self.syntax.borrow_mut().set_wake(wake.clone());
        self.vm.set_wake_notifier(move || {
            if !theirs.swap(true, Ordering::AcqRel) {
                let _ = wake.send(Msg::Wake);
            }
        });
        let stop = self.vm.interrupt_handle();
        for a in self.clients.values() {
            a.interrupts.0.lock().expect("the gate").stop = Some(stop.clone());
        }
        let mut greet: Vec<Client> = self.clients().collect();
        let Ok(mut progress) = self.run_tasks(Duration::ZERO) else { return };
        self.answer(&mut greet, &send);
        loop {
            // Busy tasks run between inputs; waiting ones until a timer.
            let first = match progress {
                Progress::OutOfTime => match inputs.try_recv() {
                    Ok(m) => Some(m),
                    Err(mpsc::TryRecvError::Empty) => {
                        progress = match self.run_tasks(Duration::from_millis(2)) {
                            Ok(p) => p,
                            Err(_) => return,
                        };
                        if progress == Progress::OutOfTime {
                            continue;
                        }
                        None
                    }
                    Err(mpsc::TryRecvError::Disconnected) => return,
                },
                Progress::Blocked if self.vm.next_timer().is_some() => {
                    let wait = self.vm.next_timer().map_or(Duration::ZERO, |t| t.saturating_duration_since(Instant::now()));
                    match inputs.recv_timeout(wait) {
                        Ok(m) => Some(m),
                        Err(mpsc::RecvTimeoutError::Timeout) => None,
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    }
                }
                _ => match inputs.recv() {
                    Ok(m) => Some(m),
                    Err(_) => return,
                },
            };
            // The inputs queued, for `BATCH` at most: those after wait for
            // the next batch, the frontends answered between.
            let batch = Instant::now() + BATCH;
            let queued = first.into_iter().chain(std::iter::from_fn(|| (Instant::now() < batch).then(|| inputs.try_recv().ok()).flatten()));
            for msg in queued {
                self.cancel_captures(&send);
                match msg {
                    Msg::CaptureCancelled => {}
                    Msg::Wake => woken.store(false, Ordering::Release),
                    Msg::Stop => return,
                    Msg::Attach { client, file, profile, state, interrupts } => match self.attach_live(client, file.as_ref(), &profile) {
                        Ok(pending_open) => {
                            interrupts.0.lock().expect("the gate").stop = Some(stop.clone());
                            self.set_interrupts(client, interrupts);
                            if let Some(e) = state.and_then(|s| self.restore(&s).err()) {
                                let _ = self.message(&format!("The session could not be restored: {e}"));
                            }
                            if let Some((canon_str, journal_arg, alias_arg)) = pending_open
                                && let Err(e) = self.call_within(
                                    "%attach-file-visit!",
                                    &[Arg::Session, Arg::Str(canon_str), journal_arg, alias_arg],
                                    OPEN_DEADLINE,
                                )
                            {
                                let _ = self.message(&e.to_string());
                            }
                            greet.push(client);
                        }
                        Err(e) => send(client, Output::Refused(e)),
                    },
                    Msg::Open { id, path, wait, reply } => self.open_for(id, &path, wait, reply),
                    Msg::Eval { source, module, detached, principal, deadline, reply } => {
                        let _ = reply.send(self.eval_for(source, module, detached, principal, deadline));
                    }
                    Msg::Capture { path, lease, reply } => {
                        if !lease.active() {
                            let _ = reply.send(Reply::Failed("capture cancelled or expired".into()));
                            continue;
                        }
                        let requested = self
                            .call("editor-capture-request!", &[Arg::Str(path.display().to_string()), Arg::Lease(lease.clone())])
                            .and_then(|v| self.vm.get::<usize>(&v));
                        match requested {
                            Ok(id) => {
                                self.captures.insert(id, (lease, reply));
                            }
                            Err(e) => {
                                let _ = reply.send(Reply::Failed(e.to_string()));
                            }
                        }
                    }
                    Msg::Recording { path, frames, interval_ms, reply } => {
                        // Both operations sync and replace recording.scm. Give them
                        // the same file I/O deadline as publishing a captured frame.
                        let result = if let Some(path) = path {
                            let args = [Arg::Str(path.display().to_string()), Arg::Int(frames), Arg::Int(interval_ms)];
                            self.call_within("editor-record!", &args, OPEN_DEADLINE)
                        } else {
                            self.call_within("editor-stop-record!", &[], OPEN_DEADLINE)
                        };
                        let answer = match result.and_then(|v| self.vm.get::<String>(&v)) {
                            Ok(path) => Reply::Recording { path },
                            Err(e) => Reply::Failed(e.to_string()),
                        };
                        let _ = reply.send(answer);
                    }
                    Msg::Captured { client, id, result } => {
                        if !self.outstanding_frames.remove(&(client, id)) || !self.clients.contains_key(&client) {
                            continue;
                        }
                        self.serving = client;
                        let (snapshot, width, height, png, error) = match result {
                            Ok(f) => (f.snapshot, f.width, f.height, f.png, String::new()),
                            Err(e) => (0, 0, 0, Vec::new(), e),
                        };
                        let args = [
                            Arg::Session,
                            Arg::Int(id),
                            Arg::Int(snapshot as usize),
                            Arg::Int(width as usize),
                            Arg::Int(height as usize),
                            Arg::Bytes(png),
                            Arg::Str(error),
                        ];
                        let saved =
                            self.call_within("editor-captured!", &args, OPEN_DEADLINE).and_then(|v| self.vm.get::<Option<String>>(&v));
                        if let Some((lease, reply)) = self.captures.remove(&id) {
                            let answer = lease.cancel().unwrap_or_else(|| match saved {
                                Ok(Some(path)) => Reply::Captured { path, snapshot, width, height },
                                Ok(None) => Reply::Failed("capture cancelled".into()),
                                Err(e) => Reply::Failed(e.to_string()),
                            });
                            let _ = reply.send(answer);
                        } else if let Err(e) = saved {
                            let _ = self.message(&format!("Capture: {e}"));
                        }
                    }
                    Msg::Gone(id) => {
                        let was_opening = self.opening.remove(&id).is_some();
                        let was_waiting = self.waiting.remove(&id).is_some();
                        if was_opening || was_waiting {
                            let _ = self.call("editor-forget!", &[Arg::Int(id)]);
                        }
                    }
                    Msg::Input(client, input, admitted) => {
                        let Some(a) = self.clients.get_mut(&client) else { continue };
                        // What it refused is reported when it is answered.
                        a.backlog.get_or_insert_with(|| admitted.backlog.clone());
                        // Taken: out of the frontend's backlog.
                        drop(admitted);
                        if matches!(input, Input::Close) {
                            self.detach(client);
                            send(client, Output::Quit);
                            continue;
                        }
                        a.taken(&input);
                        let (k, interrupts) = (a.next, a.interrupts.clone());
                        a.next += 1;
                        let exec = self.vm.new_execution();
                        self.serving = client;
                        if interrupts.start(k, exec) {
                            // Selected within the input: C-g reaches it.
                            self.handle_as(exec, input, true);
                            interrupts.end();
                        } else {
                            self.vm.discard_execution(exec);
                        }
                    }
                }
            }
            progress = match self.run_tasks(Duration::ZERO) {
                Ok(p) => p,
                Err(_) => return,
            };
            // A native panicked: the world refuses to run anything more,
            // answering the frontends included. End, as a crash would, for
            // the host to start another runtime that replays the journals.
            if self.vm.poisoned().is_some() {
                return;
            }
            self.answer(&mut greet, &send);
        }
    }

    /// Drop expired external jobs in both Scheme and their frontend. Native
    /// leases already prevent publication; this also releases all queue slots.
    fn cancel_captures(&mut self, send: &impl Fn(Client, Output)) {
        let cancelled: Vec<_> = self.captures.iter().filter_map(|(&id, (lease, _))| (!lease.active()).then_some(id)).collect();
        for id in cancelled {
            if let Some((lease, reply)) = self.captures.remove(&id) {
                for client in self.clients().collect::<Vec<_>>() {
                    self.outstanding_frames.remove(&(client, id));
                    self.serving = client;
                    if self.call("editor-cancel-capture!", &[Arg::Session, Arg::Int(id)]).is_ok_and(|v| v.is_truthy()) {
                        send(client, Output::CancelCapture { id });
                        break;
                    }
                }
                let _ = reply.send(lease.cancel().unwrap_or_else(|| Reply::Failed("capture cancelled or expired".into())));
            }
        }
    }

    /// Show the file at `path` for another program (`Msg::Open`).
    fn open_for(&mut self, id: usize, path: &Path, wait: bool, reply: mpsc::Sender<Reply>) {
        let Some(path_str) = path.to_str() else {
            let _ = reply.send(Reply::Failed("path is not valid UTF-8".into()));
            return;
        };
        let args = [Arg::Str(path_str.to_string()), Arg::Int(id), Arg::Bool(wait)];
        match self.call_within("editor-open!", &args, OPEN_DEADLINE) {
            Ok(v) => {
                let pending = self.vm.get::<String>(&v).is_ok_and(|s| s == "pending");
                if pending {
                    self.opening.insert(id, (wait, reply));
                } else {
                    let _ = reply.send(Reply::Opened);
                    if wait {
                        self.waiting.insert(id, reply);
                    }
                }
            }
            Err(e) => {
                let _ = reply.send(Reply::Failed(e.to_string()));
            }
        }
    }

    /// Evaluate for another program (`Msg::Eval`), as an execution of its
    /// own: killed past `deadline`, as what runs between inputs is, but
    /// not kept from running again; and stopped by a C-g in any frontend,
    /// as a command is, since the editor waits for it. What it comes to is
    /// Lisp's to say (`editor-eval!`).
    fn eval_for(&mut self, source: String, module: String, detached: bool, principal: String, deadline: Duration) -> Reply {
        let exec = self.vm.new_execution();
        self.watch.arm(exec, Instant::now() + deadline);
        let gates: Vec<Arc<Interrupts>> = self.clients.values().map(|a| a.interrupts.clone()).collect();
        gates.iter().for_each(|g| g.hold(exec));
        self.vm.enter_execution(exec);
        let args = [Arg::Str(source), Arg::Str(module), Arg::Bool(detached), Arg::Str(principal)];
        let result = self.call_now("editor-eval!", &args).and_then(|v| self.vm.get::<Vec<String>>(&v));
        self.vm.leave_execution(exec);
        gates.iter().for_each(|g| g.release());
        match result {
            Ok(v) => match <[String; 3]>::try_from(v) {
                Ok([kind, text, output]) if kind == "value" => Reply::Evaluated { value: text, output },
                Ok([_, error, output]) => Reply::EvalFailed { error, output },
                Err(v) => Reply::Failed(format!("editor-eval! answered {v:?}")),
            },
            // Lisp is told, to end what the evaluation left running.
            Err(e) if e.is_kill() => {
                let error = format!("killed: it ran past {} ms, or C-g stopped it", deadline.as_millis());
                let _ = self.call("editor-eval-ended!", &[Arg::Str(error.clone())]);
                Reply::EvalFailed { error, output: String::new() }
            }
            Err(e) => Reply::Failed(e.to_string()),
        }
    }

    /// Answer every frontend with a snapshot, those in `greet`, attached
    /// since, with the bindings too; detach those whose session quit. Tell
    /// the programs waiting for files done with since.
    fn answer(&mut self, greet: &mut Vec<Client>, send: &impl Fn(Client, Output)) {
        let opened = self.call("editor-take-opened!", &[]).and_then(|v| self.vm.get::<Vec<usize>>(&v)).unwrap_or_default();
        for id in opened {
            if let Some((wait, reply)) = self.opening.remove(&id) {
                let _ = reply.send(Reply::Opened);
                if wait {
                    self.waiting.insert(id, reply);
                }
            }
        }
        let failed = self.call("editor-take-failed!", &[]).and_then(|v| self.vm.get::<Vec<Vec<String>>>(&v)).unwrap_or_default();
        for pair in failed {
            if let Some(id) = pair.first().and_then(|s| s.parse::<usize>().ok()) {
                let msg = pair.get(1).cloned().unwrap_or_else(|| "open failed".into());
                if let Some((_, reply)) = self.opening.remove(&id) {
                    let _ = reply.send(Reply::Failed(msg));
                } else if let Some(reply) = self.waiting.remove(&id) {
                    let _ = reply.send(Reply::Failed(msg));
                }
            }
        }
        let done = self.call("editor-take-done!", &[]).and_then(|v| self.vm.get::<Vec<usize>>(&v)).unwrap_or_default();
        for id in done {
            if let Some(reply) = self.waiting.remove(&id) {
                let _ = reply.send(Reply::Done);
            }
        }
        for client in self.clients().collect::<Vec<_>>() {
            self.serving = client;
            if self.quitting() {
                send(client, Output::Quit);
                self.detach(client);
                continue;
            }
            let discarded = self.clients.get(&client).and_then(|a| a.backlog.as_ref()).map_or(0, |b| b.take_discarded());
            if discarded > 0 {
                let _ = self.message(&format!("Discarded {discarded} inputs sent while the editor was busy"));
            }
            let snapshot = self.snapshot();
            let after = snapshot.id;
            send(client, Output::Snapshot(Box::new(snapshot)));
            let captures =
                self.call("editor-take-captures!", &[Arg::Session]).and_then(|v| self.vm.get::<Vec<usize>>(&v)).unwrap_or_default();
            for id in captures {
                self.outstanding_frames.insert((client, id));
                send(client, Output::Capture { id, after });
            }
            if greet.contains(&client) {
                send(client, Output::Bindings(self.bindings()));
            }
            if let Some(text) = self.clipboard_out() {
                send(client, Output::Clipboard(text));
            }
            if let Some(state) = self.changed_state() {
                send(client, Output::Session(state));
            }
        }
        greet.clear();
    }

    /// Text killed since last asked, for the system clipboard.
    pub fn clipboard_out(&mut self) -> Option<String> {
        let v = self.call("editor-clipboard-out", &[Arg::Session]).ok()?;
        self.vm.get::<Option<String>>(&v).ok().flatten()
    }

    /// The session's state for coming back after a crash, if it changed
    /// since it was last asked for.
    pub fn changed_state(&mut self) -> Option<String> {
        let state = self.call("editor-session-state", &[Arg::Session]).and_then(|v| self.vm.get::<String>(&v)).ok()?;
        let a = self.clients.get_mut(&self.serving)?;
        (a.state.as_ref() != Some(&state)).then(|| {
            a.state = Some(state.clone());
            state
        })
    }

    /// Bring back a session from its state (`Output::Session`): its files
    /// are opened again, with their unsaved edits, in its panes.
    pub fn restore(&mut self, state: &str) -> Result<(), Error> {
        self.call_within("editor-restore!", &[Arg::Session, Arg::Str(state.to_string())], OPEN_DEADLINE).map(drop)
    }

    /// Run background Lisp tasks for about `budget`: with none, one task's
    /// time slice.
    pub fn run_tasks(&mut self, budget: Duration) -> Result<Progress, Error> {
        self.vm.run_tasks_for(budget)
    }

    /// Evaluate source in the user module, as the session's code would (for
    /// hosts and tests); the result as `write` shows it.
    pub fn eval(&mut self, source: &str) -> Result<String, Error> {
        self.vm.eval_source(source).map(|v| self.vm.repr(&v))
    }

    /// A supervised window can hand applications to the display. This is a
    /// process operation even though the actual spawn is in another process.
    pub fn install_desktop_launcher(
        &mut self,
        launch: impl Fn(Vec<String>, Option<String>) -> Result<(), String> + 'static,
    ) -> Result<(), Error> {
        self.vm.requiring(techne_vm::vm::Capability::Processes, |vm| {
            vm.register_fn("%desktop-launch!", launch);
        });
        self.eval("(editor-set-launcher! %desktop-launch!)").map(drop)
    }

    /// A supervised window can move the keyboard to another output and
    /// name the keys that leave an application. Scheme chooses both.
    pub fn install_desktop_controls(
        &mut self,
        select_frame: impl Fn(i64) -> Result<(), String> + 'static,
        intercept: impl Fn(Vec<Vec<String>>) -> Result<(), String> + 'static,
    ) -> Result<(), Error> {
        self.vm.register_fn("%desktop-select-frame!", select_frame);
        self.vm.register_fn("%desktop-intercept!", intercept);
        self.eval("(editor-set-desktop-controls! %desktop-select-frame! %desktop-intercept!)").map(drop)
    }

    /// Frontend setup, once per runtime, before opening the first file.
    /// A broken personal configuration must not prevent recovery.
    pub fn setup_user_session(&mut self) {
        if let Err(e) = self.call_within("editor-restore-packages!", &[], OPEN_DEADLINE) {
            eprintln!("techne: packages: {e}");
        }
        if let Err(e) = self.call_within("editor-load-init!", &[], OPEN_DEADLINE) {
            eprintln!("techne: init: {e}");
        }
        if let Err(e) = self.keep_histories(None) {
            eprintln!("techne: history: {e}");
        }
    }

    /// Keep the minibuffer histories across runs, as Emacs's savehist
    /// (`keep-histories!`), in the file at `path`, else in the editor's
    /// state. The frontends keep them; a runtime made otherwise, a test's,
    /// does not unless asked.
    pub fn keep_histories(&mut self, path: Option<&Path>) -> Result<(), Error> {
        let path = path.map_or(Arg::Bool(false), |p| Arg::Str(p.display().to_string()));
        self.call("keep-histories!", &[path]).map(drop)
    }

    /// Bytes the world holds (`techne_vm::vm::Vm::held`).
    pub fn held(&self) -> usize {
        self.vm.held().total()
    }

    /// Set the most bytes the world is to hold (`Vm::set_memory_limit`).
    pub fn set_memory_limit(&mut self, bytes: usize) {
        self.vm.set_memory_limit(bytes);
    }

    /// Start a Lisp task from source evaluating to a procedure of no
    /// arguments (used to put the editor under load).
    pub fn spawn(&mut self, source: &str) -> Result<(), Error> {
        let f = self.vm.eval_source(source)?;
        self.vm.try_spawn(&f).map(drop)
    }

    /// Grant or revoke `cap`, one checked when used (`Vm::set_grant`):
    /// a fuzzer revokes loading once the editor has loaded.
    pub fn set_grant(&mut self, cap: techne_vm::vm::Capability, granted: bool) {
        self.vm.set_grant(cap, granted);
    }

    /// Read no file outside `dir` in the world (`Vm::confine_reading`).
    pub fn confine_reading(&mut self, dir: &Path) -> Result<(), Error> {
        self.vm.confine_reading(dir)
    }

    /// What the frontend acted for shows now.
    pub fn snapshot(&mut self) -> Snapshot {
        self.next_id += 1;
        self.refresh_faces();
        let client = self.serving;
        let previous = self.clients.get_mut(&client).and_then(|a| a.last.take());
        let last = previous.as_ref();
        // Failing that, the last snapshot's panes, in order.
        let last_views = |rt: &Runtime| -> Vec<Rc<RefCell<View>>> {
            let Some(a) = rt.clients.get(&client) else { return Vec::new() };
            let ordered: Vec<_> = last.into_iter().flat_map(|s| &s.panes).filter_map(|p| a.views.get(&p.view).cloned()).collect();
            if ordered.is_empty() { a.views.values().take(1).cloned().collect() } else { ordered }
        };
        let views = self.pane_views();
        let views = self.noted("editor-panes", views).unwrap_or_else(|_| last_views(self));
        if let Some(a) = self.clients.get_mut(&client) {
            a.views = views.iter().map(|v| (v.borrow().id(), v.clone())).collect();
            a.layers.retain(|id, _| a.views.contains_key(id));
            a.languages.retain(|id, _| a.views.contains_key(id));
        }
        // Syntax trees of documents that are gone go with them.
        self.syntax.borrow_mut().retain();
        self.syntax.borrow_mut().begin_snapshot();
        let places = self.places();
        let places =
            part(self.noted("editor-pane-places", places), last.map(|s| s.panes.iter().map(|p| p.place).collect()), |_| Vec::new());
        let panes = views
            .iter()
            .enumerate()
            .map(|(i, v)| {
                let id = v.borrow().id();
                let was = last.and_then(|s| s.panes.iter().find(|p| p.view == id));
                Pane { place: places.get(i).copied().unwrap_or(Place::WHOLE), ..self.pane(v, was) }
            })
            .collect();
        let focus = self.call("editor-focus", &[Arg::Session]).and_then(|v| self.vm.get::<usize>(&v));
        let focus = part(self.noted("editor-focus", focus), last.map(|s| s.focus), |_| 0).min(views.len().saturating_sub(1));
        let echo = self.call("echo-line", &[Arg::Session]).and_then(|v| self.vm.get::<String>(&v));
        let echo = part(self.noted("echo-line", echo), last.map(|s| s.echo.clone()), |e| format!("echo-line: {e}"));
        let minibuffer = self.minibuffer();
        let minibuffer = part(self.noted("editor-minibuffer", minibuffer), last.map(|s| s.minibuffer.clone()), |e| {
            Some(Minibuffer {
                prompt: format!("editor-minibuffer: {e} "),
                input: String::new(),
                caret: 0,
                rows: Arc::default(),
                selected: None,
                input_selected: false,
            })
        });
        let key_hints = self.key_hints();
        let key_hints = part(self.noted("editor-key-hints", key_hints), last.map(|s| s.key_hints.clone()), |_| Vec::new());
        let completion = self.completion();
        let completion = part(self.noted("editor-completion", completion), last.map(|s| s.completion.clone()), |_| None);
        let answers = self.clients.get_mut(&client).map(|a| std::mem::take(&mut a.pending)).unwrap_or_default();
        // Under memory pressure the echo area says so, which needs no Lisp.
        let shown = match self.vm.pressure() {
            Some(held) => {
                let note = format!("Out of memory: {} MB held, past the limit of {} MB", held.total() >> 20, self.vm.memory_limit() >> 20);
                if echo.is_empty() { note } else { format!("{echo} ({note})") }
            }
            None => echo.clone(),
        };
        for name in self.faces.take_unknown() {
            self.note_error(format!("unknown face: {name}"));
        }
        let chrome = self.faces.chrome();
        let styles = self.faces.table();
        let snapshot = Snapshot { id: self.next_id, panes, focus, echo: shown, minibuffer, completion, key_hints, answers, styles, chrome };
        if let Some(a) = self.clients.get_mut(&client) {
            a.last = Some(Snapshot { answers: Vec::new(), echo, ..snapshot.clone() });
        }
        snapshot
    }

    /// The open minibuffer: Lisp gives `(prompt input-view rows selected)`
    /// or #f.
    fn minibuffer(&mut self) -> Result<Option<Minibuffer>, Error> {
        let v = self.call("editor-minibuffer", &[Arg::Session])?;
        if v.is_false() {
            return Ok(None);
        }
        let (prompt, view, rows, selected, input_selected) = decode(&mut self.vm, &v, |v| {
            let [prompt, view, rows, selected, input_selected] = list(v)?[..] else {
                return Err(Error::new("the minibuffer is (prompt view rows selected input-selected?)"));
            };
            let rows = list(rows)?.into_iter().map(named_row).collect::<Result<Vec<_>, _>>()?;
            Ok((
                String::from_arg(prompt)?,
                Foreign::<RefCell<View>>::from_arg(view)?,
                rows,
                Option::<usize>::from_arg(selected)?,
                input_selected.is_truthy(),
            ))
        })?;
        let rows = self.styled(rows);
        let (input, caret) = {
            let mut v = view.borrow_mut();
            let s = v.selection();
            let caret = s.ranges()[s.primary_index()].head;
            (v.text().rope().to_string(), caret)
        };
        Ok(Some(Minibuffer { prompt, input, caret, selected: selected.filter(|&i| i < rows.len()), input_selected, rows: rows.into() }))
    }

    /// In-buffer completion's popup: Lisp gives `(view at rows selected)`
    /// or #f.
    fn completion(&mut self) -> Result<Option<Completion>, Error> {
        let v = self.call("editor-completion", &[Arg::Session])?;
        if v.is_false() {
            return Ok(None);
        }
        let (view, at, rows, selected) = decode(&mut self.vm, &v, |v| {
            let [view, at, rows, selected] = list(v)?[..] else {
                return Err(Error::new("a completion is (view at rows selected)"));
            };
            let view = Foreign::<RefCell<View>>::from_arg(view)?.borrow().id();
            let rows = list(rows)?.into_iter().map(named_row).collect::<Result<Vec<_>, _>>()?;
            let selected = Option::<usize>::from_arg(selected)?.filter(|&i| i < rows.len());
            Ok((view, usize::from_arg(at)?, rows, selected))
        })?;
        Ok(Some(Completion { view, at, rows: self.styled(rows).into(), selected }))
    }

    /// The keys which-key shows: Lisp gives `(key description prefix?)`,
    /// or `(key description prefix? face)` to draw the description in a
    /// face (a TODO keyword in its own, say).
    fn key_hints(&mut self) -> Result<Vec<KeyHint>, Error> {
        let list = self.call("editor-key-hints", &[Arg::Session])?;
        let hints = decode(&mut self.vm, &list, |hints| {
            self::list(hints)?
                .into_iter()
                .map(|h| {
                    let parts = self::list(h)?;
                    match parts[..] {
                        [key, description, prefix, ..] if parts.len() <= 4 => Ok((
                            String::from_arg(key)?,
                            String::from_arg(description)?,
                            prefix.is_truthy(),
                            parts.get(3).and_then(|&f| name(f)),
                        )),
                        _ => Err(Error::new("a key hint is (key description prefix? [face])")),
                    }
                })
                .collect::<Result<Vec<_>, _>>()
        })?;
        Ok(hints
            .into_iter()
            .map(|(key, description, prefix, face)| KeyHint {
                key,
                description,
                prefix,
                face: face.and_then(|f| self.faces.face_id_of(&f)),
            })
            .collect())
    }

    /// Where the panes are: Lisp gives `(x y w h)` for each.
    fn places(&mut self) -> Result<Vec<Place>, Error> {
        let list = self.call("editor-pane-places", &[Arg::Session])?;
        self.vm
            .get::<Vec<Vec<f64>>>(&list)?
            .into_iter()
            .map(|p| match p[..] {
                [x, y, w, h] => Ok(Place { x: x as f32, y: y as f32, w: w as f32, h: h as f32 }),
                _ => Err(Error::new("a place is (x y w h)")),
            })
            .collect()
    }

    /// The views the session shows, in order.
    fn pane_views(&mut self) -> Result<Vec<Rc<RefCell<View>>>, Error> {
        let list = self.call("editor-panes", &[Arg::Session])?;
        let views = self.vm.get::<Vec<Foreign<RefCell<View>>>>(&list)?;
        if views.is_empty() {
            return Err(Error::new("editor-panes: no panes"));
        }
        Ok(views.into_iter().map(|v| v.0).collect())
    }

    /// The pane of `view`, keeping stalled parts from `was`. Lisp may
    /// edit while it runs: layers are retried a bounded number of times,
    /// and positional state and text are read together after all calls.
    fn pane(&mut self, view: &Rc<RefCell<View>>, was: Option<&Pane>) -> Pane {
        let status = self.call("pane-status", &[Arg::Session, Arg::View(view.clone())]).and_then(|v| self.vm.get::<String>(&v));
        let status = part(self.noted("pane-status", status), was.map(|p| p.status.clone()), |e| format!("pane-status: {e}"));
        let cursor = self.call("cursor-shape", &[Arg::Session, Arg::View(view.clone())]).map(|v| match v.symbol_name().as_deref() {
            Some("block") => CursorShape::Block,
            Some("hidden") => CursorShape::Hidden,
            _ => CursorShape::Bar,
        });
        let cursor = part(self.noted("cursor-shape", cursor), was.map(|p| p.cursor), |_| CursorShape::Bar);
        let view_id = view.borrow().id();
        let last_language = self.clients.get(&self.serving).and_then(|a| a.languages.get(&view_id)).cloned().flatten();
        let display = self.call("pane-display", &[Arg::Session, Arg::View(view.clone())]).and_then(|v| decode(&mut self.vm, &v, display));
        let display = self.noted("pane-display", display);
        if let Ok((_, language)) = &display
            && let Some(a) = self.clients.get_mut(&self.serving)
        {
            a.languages.insert(view_id, language.clone());
        }
        let (display, language) = part(display, was.map(|p| (p.display.clone(), last_language)), |_| (Default::default(), None));
        // This consumes a request, so it must not be retried with layers.
        let request =
            self.call("editor-take-request!", &[Arg::Session, Arg::View(view.clone())]).and_then(|v| self.vm.inspect(&v, request));
        let request = self.noted("editor-take-request!", request).ok().flatten();
        let mut found = None;
        for _ in 0..LAYER_TRIES {
            let (revision, scroll, len) = {
                let mut v = view.borrow_mut();
                (v.text().revision(), v.scroll(), v.text().len())
            };
            // Fetch the view's full fold set BEFORE picking the layer window so
            // visible lines after large folds still get highlights and inlays.
            let raw_folds =
                self.call("pane-folds", &[Arg::Session, Arg::View(view.clone())]).and_then(|v| decode(&mut self.vm, &v, fold_ranges));
            let raw_folds = self.noted("pane-folds", raw_folds).unwrap_or_default();
            let mut end = scroll.saturating_add(LAYER_WINDOW).min(len);
            for &(f, t) in &raw_folds {
                if f < end && t > scroll {
                    let hidden = t.min(len).saturating_sub(f.max(scroll));
                    end = end.saturating_add(hidden).min(len);
                }
            }
            let window = [Arg::Session, Arg::View(view.clone()), Arg::Int(scroll), Arg::Int(end)];
            let layers = self.call("pane-layers", &window).and_then(|v| decode(&mut self.vm, &v, highlights));
            let layers = self.noted("pane-layers", layers);
            // From the start of the anchor's segment: the frontends lay
            // out all of it, and an inlay before the anchor in it changes
            // how it wraps.
            let seg_start = {
                let v = view.borrow();
                let rope = v.text().rope();
                crate::segment::segment_at(&rope, crate::segment::snap(&rope, scroll.min(len))).start
            };
            let inlay_window = [Arg::Session, Arg::View(view.clone()), Arg::Int(seg_start), Arg::Int(end)];
            let inlays = self.call("pane-inlays", &inlay_window).and_then(|v| decode(&mut self.vm, &v, inlays));
            let inlays = self.noted("pane-inlays", inlays).unwrap_or_default();
            let projections = self.call("pane-projections", &inlay_window).and_then(|v| decode(&mut self.vm, &v, projections));
            let projections = self.noted("pane-projections", projections).unwrap_or_default();
            let mut v = view.borrow_mut();
            if v.text().revision() == revision && v.scroll() == scroll {
                found = Some((revision, scroll, layers, (inlays, projections, raw_folds)));
                break;
            }
        }
        if found.is_none() {
            self.note_error("pane-layers: the text or scroll changed under it".into());
        }
        // No Lisp runs between these reads: positions, revision and rope
        // belong to one state, even when a callback just edited the text.
        let (id, selections, primary, scroll, text, revision, rope) = {
            let mut v = view.borrow_mut();
            let s = v.selection();
            let selections = s.ranges().iter().map(|r: &Range| (r.anchor, r.head)).collect();
            let primary = s.primary_index();
            let scroll = v.scroll();
            let text = v.text().clone();
            let revision = text.revision();
            let rope = text.rope().clone();
            (v.id(), selections, primary, scroll, text, revision, rope)
        };
        let found = found.filter(|(rev, at, _, _)| *rev == revision && *at == scroll);
        let len = rope.len_bytes();
        // Inlays where the text has a character boundary, in order.
        // Projections on character boundaries, in order: a hang's line at
        // a line's start.
        let boundary = |at: usize| at <= len && rope.try_byte_to_char(at).is_ok_and(|c| rope.char_to_byte(c) == at);
        let (mut hangs, mut blocks, mut raw_conceals) = (Vec::new(), Vec::new(), Vec::new());
        for p in found.as_ref().map(|(_, _, _, (_, p, _))| p.as_slice()).unwrap_or_default() {
            match p {
                Projection::Hang(line, at) if boundary(*line) && boundary(*at) && line <= at => {
                    let start = rope.line_to_byte(rope.byte_to_line(*line));
                    if start == *line {
                        hangs.push(Hang { line: *line, at: *at });
                    }
                }
                Projection::Block(at, image, grid) if boundary(*at) => blocks.push(Block { at: *at, image: image.clone(), grid: *grid }),
                Projection::Conceal(from, to)
                    if *from < *to
                        && *to <= len
                        && boundary(*from)
                        && boundary(*to)
                        && rope.byte_to_line(*from) == rope.byte_to_line(*to) =>
                {
                    raw_conceals.push(Conceal { from: *from, to: *to });
                }
                _ => {}
            }
        }
        hangs.sort_by_key(|h| h.line);
        hangs.dedup_by_key(|h| h.line);
        blocks.sort_by_key(|b| b.at);
        raw_conceals.sort_by_key(|c| (c.from, c.to));
        let mut conceals: Vec<Conceal> = Vec::with_capacity(raw_conceals.len());
        for c in raw_conceals {
            if let Some(last) = conceals.last_mut().filter(|last| c.from <= last.to) {
                last.to = last.to.max(c.to);
            } else {
                conceals.push(c);
            }
        }
        let line_start = |at: usize| at == 0 || (at <= len && rope.byte(at - 1) == b'\n');
        let line_end = |at: usize| at == len || line_start(at);
        let mut raw_folds: Vec<Fold> = found
            .as_ref()
            .map(|(_, _, _, (_, _, fs))| {
                fs.iter()
                    .filter(|(f, t)| *f < *t && *t <= len && boundary(*f) && boundary(*t) && line_start(*f) && line_end(*t))
                    .map(|(f, t)| Fold { from: *f, to: *t })
                    .collect()
            })
            .unwrap_or_default();
        raw_folds.sort_by_key(|f| (f.from, f.to));
        let mut folds: Vec<Fold> = Vec::with_capacity(raw_folds.len());
        for f in raw_folds {
            if let Some(last) = folds.last_mut().filter(|last| f.from <= last.to) {
                last.to = last.to.max(f.to);
            } else {
                folds.push(f);
            }
        }
        let mut inlays: Vec<Inlay> = found
            .as_ref()
            .map(|(_, _, _, (inlays, _, _))| {
                inlays
                    .iter()
                    .filter(|(at, text, _)| {
                        *at <= len && !text.is_empty() && rope.try_byte_to_char(*at).is_ok_and(|c| rope.char_to_byte(c) == *at)
                    })
                    .map(|(at, text, face)| Inlay { at: *at, text: text.clone(), style: self.faces.face_id_of(face).unwrap_or(0) })
                    .collect()
            })
            .unwrap_or_default();
        inlays.sort_by_key(|i| i.at);
        let found = found.map(|(rev, at, layers, _)| {
            let layers = layers.map(|layers| {
                layers.iter().map(|(from, to, face)| FaceRange { from: *from, to: *to, face: self.faces.name(face) }).collect::<Vec<_>>()
            });
            (rev, at, layers)
        });
        let cached = self.clients.get_mut(&self.serving).map(|a| &mut a.layers);
        let layers = match found {
            Some((_, _, Ok(layers))) => {
                if let Some(cached) = cached {
                    cached.insert(id, (revision, scroll, layers.clone()));
                }
                layers
            }
            Some((_, _, Err(e))) if stalled(&e) => cached
                .and_then(|cached| cached.get(&id))
                .filter(|(rev, at, _)| *rev == revision && *at == scroll)
                .map(|(_, _, layers)| layers.clone())
                .unwrap_or_default(),
            _ => {
                if let Some(cached) = cached {
                    cached.remove(&id);
                }
                Vec::new()
            }
        };
        let end = scroll.saturating_add(LAYER_WINDOW).min(len);
        let own = match &text {
            Text::Presentation(p) => p.borrow().highlights(scroll, end, &mut |name| self.faces.name(name)),
            Text::Document(_) => Vec::new(),
        };
        // Syntax at the bottom (documents only), then the presentation's
        // own faces, then the buffer's layers, then a search's matches
        // (pane-layers' order): composed attribute by attribute, the
        // later over the earlier.
        let syntax = match (&text, &language) {
            (Text::Document(d), Some(language)) => {
                // A screen and then some, as a search's matches are.
                let syntax_end = scroll.saturating_add(SYNTAX_WINDOW).min(end);
                self.syntax.borrow_mut().highlights(d, language, scroll, syntax_end, &mut self.faces)
            }
            _ => Vec::new(),
        };
        let named: Vec<FaceRange> = syntax.into_iter().chain(own).chain(layers).filter(|h| h.from < h.to && h.to <= len).collect();
        let layers = self.faces.compose(&named);
        let default = self.faces.default_id();
        Pane {
            request,
            view: id,
            revision,
            text: rope,
            selections,
            primary,
            cursor,
            scroll,
            status,
            layers,
            inlays,
            hangs,
            blocks,
            folds,
            conceals,
            default,
            place: Place::WHOLE,
            display,
        }
    }

    /// Rows with their faces' names resolved to styles.
    fn styled(&mut self, rows: Vec<NamedRow>) -> Vec<Row> {
        rows.into_iter()
            .map(|columns| Row {
                columns: columns
                    .into_iter()
                    .map(|runs| {
                        runs.into_iter().map(|(text, face)| Run { text, style: face.and_then(|f| self.faces.face_id_of(&f)) }).collect()
                    })
                    .collect(),
            })
            .collect()
    }

    /// Take Lisp's face table when its generation has changed: a face or
    /// a palette entry was defined or set. A generation whose table
    /// failed (a face that does not resolve, a call past its deadline)
    /// is not asked for again until the faces change once more: asking
    /// every snapshot would repeat the failure, and its note, for ever.
    fn refresh_faces(&mut self) {
        let generation = self.call("face-generation", &[]).and_then(|v| self.vm.get::<usize>(&v)).map(|g| g as u64);
        let Ok(generation) = self.noted("face-generation", generation) else { return };
        if generation == self.faces.generation && generation != 0 || Some(generation) == self.faces_failed {
            return;
        }
        // The faces changed: a face-table that once ran past its
        // deadline is called again for them.
        self.stalled.remove("face-table");
        let table = self.call("face-table", &[]).and_then(|v| decode(&mut self.vm, &v, face_table));
        match self.noted("face-table", table) {
            Ok(table) => {
                self.faces_failed = None;
                self.faces.set_table(generation, table);
            }
            Err(_) => self.faces_failed = Some(generation),
        }
    }

    /// Show `text` as the session's message.
    pub fn message(&mut self, text: &str) -> Result<(), Error> {
        self.call("editor-message!", &[Arg::Session, Arg::Str(text.to_string())]).map(drop)
    }

    /// Call the Lisp procedure `name`. Within an input, as the input's
    /// execution, which C-g stops. Between inputs (a part of a snapshot,
    /// the session's state, whether it quit), as an execution of its own,
    /// killed past the runtime's deadline (`PART_DEADLINE`): then its
    /// procedure is not called again until it is redefined, and *Messages*
    /// says so; the snapshot keeps that part as it last was. So nothing the
    /// runtime calls between inputs can keep it from the next.
    fn call(&mut self, name: &str, args: &[Arg]) -> Result<Value, Error> {
        self.call_within(name, args, self.deadline)
    }

    /// `call`, killed between inputs past `deadline`.
    fn call_within(&mut self, name: &str, args: &[Arg], deadline: Duration) -> Result<Value, Error> {
        if self.vm.running_execution() != ExecId(0) {
            return self.call_now(name, args);
        }
        let f = self.vm.get_global(name).ok_or_else(|| Error::new(format!("{name} is not defined")))?;
        match self.stalled.get(name) {
            Some(g) if *g == f => return Err(Error::new(STALLED)),
            Some(_) => drop(self.stalled.remove(name)),
            None => {}
        }
        let exec = self.vm.new_execution();
        self.watch.arm(exec, Instant::now() + deadline);
        self.vm.enter_execution(exec);
        let result = self.call_now(name, args);
        self.vm.leave_execution(exec);
        if result.as_ref().is_err_and(Error::is_kill) {
            self.stalled.insert(name.to_string(), f);
            // With a deadline too: a reporter that stalls is not called
            // again either.
            let text = format!("{name} {STALLED} ({} ms)", deadline.as_millis());
            let _ = self.call("editor-message!", &[Arg::Session, Arg::Str(text)]);
        }
        result
    }

    /// `result`, its error kept for `take_errors` as the failure of the
    /// snapshot's part `what`; but for a call not made because it stalled
    /// before, whose kill was kept then.
    fn noted<T>(&mut self, what: &str, result: Result<T, Error>) -> Result<T, Error> {
        if let Err(e) = &result
            && e.msg != STALLED
        {
            self.note_error(format!("{what}: {}", if e.is_kill() { "killed at its deadline" } else { &e.msg }));
        }
        result
    }

    /// Keep `error` for `take_errors`, the latest `ERRORS_MAX` of them.
    fn note_error(&mut self, error: String) {
        if self.errors.len() == ERRORS_MAX {
            self.errors.remove(0);
        }
        self.errors.push(error);
    }

    /// What went wrong outside commands since the last call, and the
    /// violations commands and hooks raised (`take-violations!`): mistakes
    /// in the editor, which a command reporting a failure is not.
    pub fn take_errors(&mut self) -> Vec<String> {
        let violations = self.call("editor-take-violations!", &[Arg::Session]).and_then(|v| self.vm.get::<Vec<String>>(&v));
        let violations = violations.unwrap_or_else(|e| vec![format!("editor-take-violations!: {e}")]);
        std::mem::take(&mut self.errors).into_iter().chain(violations).collect()
    }

    /// Change how long a call into Lisp for a part of a snapshot may run
    /// (`PART_DEADLINE`).
    pub fn set_part_deadline(&mut self, deadline: Duration) {
        self.deadline = deadline;
    }

    /// Change how long one snapshot may spend in the syntax layer
    /// (parsing and collecting its captures), as `set_part_deadline`
    /// changes its Lisp parts'.
    pub fn set_syntax_budget(&mut self, budget: Duration) {
        self.syntax.borrow_mut().set_budget(budget);
    }

    /// Call the Lisp procedure `name` as what runs now: only `call_within`
    /// does, which bounds it.
    fn call_now(&mut self, name: &str, args: &[Arg]) -> Result<Value, Error> {
        let f = self.vm.get_global(name).ok_or_else(|| Error::new(format!("{name} is not defined")))?;
        let mut values = Vec::with_capacity(args.len());
        for a in args {
            let v = match a {
                Arg::Session => match self.clients.get(&self.serving) {
                    Some(a) => a.session.clone(),
                    None => return Err(Error::new(format!("no frontend {} is attached", self.serving.0))),
                },
                Arg::Str(s) => s.as_str().into_value(&mut self.vm)?,
                Arg::Int(n) => (*n).into_value(&mut self.vm)?,
                Arg::Bool(b) => (*b).into_value(&mut self.vm)?,
                Arg::Strs(v) => v.clone().into_value(&mut self.vm)?,
                Arg::Bytes(v) => Bytes(v.clone()).into_value(&mut self.vm)?,
                Arg::Lease(v) => Foreign::new(v.clone()).into_value(&mut self.vm)?,
                Arg::View(v) => Foreign(v.clone()).into_value(&mut self.vm)?,
            };
            values.push(v);
        }
        self.vm.call_input(&f, &values)
    }
}

/// Decode `v` with `f`, looking at it in place.
fn decode<T>(vm: &mut Vm, v: &Value, f: impl FnOnce(Val<'_>) -> Result<T, Error>) -> Result<T, Error> {
    vm.inspect(v, f)?
}

/// The elements of a list (or a vector).
fn list(v: Val<'_>) -> Result<Vec<Val<'_>>, Error> {
    v.items().ok_or_else(|| v.type_error("list"))
}

fn name(v: Val<'_>) -> Option<String> {
    v.symbol_name().map(|s| s.to_string())
}

/// A highlight from Lisp, its face's name not yet interned.
type NamedRange = (usize, usize, Rc<str>);

/// Highlights from Lisp: a list of `(from to face)`, the face a symbol.
fn highlights(v: Val<'_>) -> Result<Vec<NamedRange>, Error> {
    list(v)?
        .into_iter()
        .map(|h| match list(h)?[..] {
            [from, to, face] if face.is_symbol() => {
                Ok((usize::from_arg(from)?, usize::from_arg(to)?, face.symbol_name().expect("a symbol")))
            }
            _ => Err(Error::new("a highlight is (from to face)")),
        })
        .collect()
}

/// Inlays from Lisp: each (position text face).
fn inlays(v: Val<'_>) -> Result<Vec<(usize, String, Rc<str>)>, Error> {
    list(v)?
        .into_iter()
        .map(|h| match list(h)?[..] {
            [at, text, face] if face.is_symbol() => {
                Ok((usize::from_arg(at)?, String::from_arg(text)?, face.symbol_name().expect("a symbol")))
            }
            _ => Err(Error::new("an inlay is (position text face)")),
        })
        .collect()
}

/// How Lisp lays out text (`buffer-projections`).
enum Projection {
    Hang(usize, usize),
    Block(usize, crate::images::Image, Option<(usize, usize, usize)>),
    Conceal(usize, usize),
}

/// Fold ranges from Lisp: each (from to) in UTF-8 bytes.
fn fold_ranges(v: Val<'_>) -> Result<Vec<(usize, usize)>, Error> {
    list(v)?
        .into_iter()
        .map(|f| match list(f)?.as_slice() {
            [from, to] => Ok((usize::from_arg(*from)?, usize::from_arg(*to)?)),
            _ => Err(f.type_error("(from to)")),
        })
        .collect()
}

/// Projections from Lisp: each (hang line at) or (block at image).
fn projections(v: Val<'_>) -> Result<Vec<Projection>, Error> {
    list(v)?
        .into_iter()
        .map(|p| {
            let items = list(p)?;
            match (items.first().and_then(|n| name(*n)).as_deref(), items.get(1..).unwrap_or_default()) {
                (Some("hang"), [line, at]) => Ok(Projection::Hang(usize::from_arg(*line)?, usize::from_arg(*at)?)),
                (Some("block"), [at, image]) => {
                    let image = image.foreign::<crate::images::Image>().ok_or_else(|| image.type_error("image"))?;
                    Ok(Projection::Block(usize::from_arg(*at)?, (*image).clone(), None))
                }
                (Some("grid-image"), [at, column, cols, rows, image]) => {
                    let image = image.foreign::<crate::images::Image>().ok_or_else(|| image.type_error("image"))?;
                    let grid =
                        (usize::from_arg(*column)?.min(512), usize::from_arg(*cols)?.clamp(1, 512), usize::from_arg(*rows)?.clamp(1, 256));
                    Ok(Projection::Block(usize::from_arg(*at)?, (*image).clone(), Some(grid)))
                }
                (Some("conceal"), [from, to]) => Ok(Projection::Conceal(usize::from_arg(*from)?, usize::from_arg(*to)?)),
                _ => Err(Error::new(
                    "a projection is (hang line at), (block at image), (grid-image at column cols rows image), or (conceal from to)",
                )),
            }
        })
        .collect()
}

/// A switch from Lisp: #f unset, #t on, the symbol `none' off.
fn switch(v: Val<'_>) -> Option<bool> {
    match name(v).as_deref() {
        Some("none") => Some(false),
        _ if v.is_false() => None,
        _ => Some(true),
    }
}

/// A colour from Lisp: #f, or `(r g b ansi)` with ansi #f or 0 to 15.
fn color(v: Val<'_>) -> Result<Option<Color>, Error> {
    if v.is_false() {
        return Ok(None);
    }
    let byte = |v: Val<'_>| usize::from_arg(v).map(|n| n.min(255) as u8);
    match list(v)?[..] {
        [r, g, b, ansi] => {
            Ok(Some(Color { rgb: [byte(r)?, byte(g)?, byte(b)?], ansi: Option::<usize>::from_arg(ansi)?.map(|n| n.min(15) as u8) }))
        }
        _ => Err(Error::new("a colour is #f or (r g b ansi)")),
    }
}

/// The face table from Lisp: a list of `(name fg bg weight slant
/// underline strike extend family height)`, each face resolved through
/// its inheritance and the palette; an attribute it does not set is #f,
/// an underline `(style colour)`.
fn face_table(v: Val<'_>) -> Result<Vec<(String, Style)>, Error> {
    list(v)?
        .into_iter()
        .map(|f| {
            let [face, fg, bg, weight, slant, underline, strike, extend, family, height] = list(f)?[..] else {
                return Err(Error::new("a face is (name fg bg weight slant underline strike extend family height)"));
            };
            let underline = match underline.is_false() {
                true => None,
                false => match list(underline)?[..] {
                    [style, c] => Some((
                        match name(style).as_deref() {
                            Some("none") => Underline::None,
                            Some("curl") => Underline::Curl,
                            Some("dotted") => Underline::Dotted,
                            Some("dashed") => Underline::Dashed,
                            Some("double") => Underline::Double,
                            _ => Underline::Line,
                        },
                        color(c)?,
                    )),
                    _ => return Err(Error::new("an underline is #f or (style colour)")),
                },
            };
            Ok((
                name(face).ok_or_else(|| Error::new("a face's name is a symbol"))?,
                Style {
                    fg: color(fg)?,
                    bg: color(bg)?,
                    weight: match name(weight).as_deref() {
                        Some("light") => Some(Weight::Light),
                        Some("normal") => Some(Weight::Normal),
                        Some("bold") => Some(Weight::Bold),
                        _ => None,
                    },
                    slant: match name(slant).as_deref() {
                        Some("normal") => Some(Slant::Normal),
                        Some("italic") => Some(Slant::Italic),
                        _ => None,
                    },
                    underline,
                    // A switch is #f (unset), #t, or `none' (off, in
                    // particular, over a style under it).
                    strike: switch(strike),
                    extend: switch(extend),
                    family: Option::<String>::from_arg(family)?.map(Into::into),
                    height: Option::<usize>::from_arg(height)?.map(|n| n.min(u16::MAX as usize) as u16),
                },
            ))
        })
        .collect()
}

/// A pane's display options and syntax language from Lisp:
/// `(line-numbers eob-marker language truncate-lines)`.
/// The language is the runtime's, not a frontend's: `Display` (in the
/// snapshot) does not carry it.
fn display(v: Val<'_>) -> Result<(Display, Option<String>), Error> {
    let fields = list(v)?;
    let (numbers, marker, language, options) = match fields.as_slice() {
        [numbers, marker, language, options @ ..] if options.len() <= 3 || options.len() == 6 => (*numbers, *marker, *language, options),
        _ => return Err(Error::new("expected (line-numbers eob-marker language [word-wrap [truncate-lines [report-pointer]]])")),
    };
    let line_numbers = match name(numbers).as_deref() {
        Some("absolute") => LineNumbers::Absolute,
        Some("relative") => LineNumbers::Relative,
        _ => LineNumbers::Off,
    };
    let flag = |i: usize| options.get(i).is_some_and(|v| !v.is_false());
    Ok((
        Display {
            line_numbers,
            eob_marker: Option::<String>::from_arg(marker)?,
            word_wrap: flag(0),
            truncate_lines: flag(1),
            report_pointer: flag(2),
            desktop: match options {
                [_, _, _, epoch, id, pending] => Some(crate::present::DesktopPane {
                    epoch: usize::from_arg(*epoch)?,
                    window: usize::from_arg(*id)?,
                    prefix: !pending.is_false(),
                }),
                _ => None,
            },
        },
        name(language),
    ))
}

/// A view request from Lisp: `(page screens context)`, `(recenter where)`,
/// or #f.
fn request(v: Val<'_>) -> Option<ViewRequest> {
    let items = list(v).ok()?;
    match (name(*items.first()?)?.as_str(), &items[1..]) {
        ("page", &[screens, context]) => {
            Some(ViewRequest::Page { screens: f64::from_arg(screens).ok()? as f32, context: usize::from_arg(context).ok()? })
        }
        ("recenter", &[at]) => Some(ViewRequest::Recenter(match name(at)?.as_str() {
            "top" => Recenter::Top,
            "bottom" => Recenter::Bottom,
            _ => Recenter::Middle,
        })),
        _ => None,
    }
}

/// A row from Lisp before its faces are resolved: columns of runs, a run
/// its text and the name of its face, if any.
type NamedRow = Vec<Vec<(String, Option<String>)>>;

/// A row from Lisp: a list of columns, each a string or a list of runs,
/// a run a string or `(text face)`, the face a symbol or #f.
fn named_row(v: Val<'_>) -> Result<NamedRow, Error> {
    let run = |r: Val<'_>| -> Result<(String, Option<String>), Error> {
        if let Some(text) = r.as_str() {
            return Ok((text.to_owned(), None));
        }
        match list(r)?[..] {
            [text, face] => Ok((String::from_arg(text)?, name(face))),
            _ => Err(Error::new("a run is a string or (text face)")),
        }
    };
    list(v)?
        .into_iter()
        .map(|c| if c.as_str().is_some() { run(c).map(|r| vec![r]) } else { list(c)?.into_iter().map(run).collect() })
        .collect()
}

enum Arg {
    Session,
    View(Rc<RefCell<View>>),
    Str(String),
    Int(usize),
    Bool(bool),
    Strs(Vec<String>),
    Bytes(Vec<u8>),
    Lease(Arc<crate::capture::Lease>),
}

#[cfg(all(test, unix))]
mod tests {
    use std::os::unix::fs::PermissionsExt;

    use super::*;

    #[test]
    fn the_journal_directory_is_private_also_when_it_was_not() {
        let state = tempfile::tempdir().unwrap();
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        let dir = journal_dir(state.path()).unwrap();
        assert_eq!(mode(&dir), 0o700);
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(mode(&journal_dir(state.path()).unwrap()), 0o700);
    }

    #[test]
    fn journal_for_pinned_migrates_legacy_alias_without_resolving() {
        let state = tempfile::tempdir().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let root = std::fs::canonicalize(dir.path()).unwrap();
        let target = root.join("target.txt");
        let alias = root.join("alias.txt");
        std::fs::write(&target, "hello").unwrap();

        // Create a legacy journal keyed by `alias` containing an unsaved edit.
        let legacy_j = journal_named_in(state.path(), &alias).unwrap();
        {
            let (mut doc, _) = Document::open_pinned(&target, &legacy_j).unwrap();
            let tx = doc.edit(&Arc::from("me"), [(5..5, " world".to_string())]).unwrap();
            doc.apply(tx).unwrap();
        }
        assert!(legacy_j.exists());

        // Even with no symlink (or a retargeted/removed alias), `journal_for_pinned`
        // migrates `legacy_j` -> `journal_named_in(state, target)` without re-resolving.
        let migrated = journal_for_pinned_in(state.path(), &target, Some(&alias)).unwrap();
        assert_eq!(migrated, journal_named_in(state.path(), &target).unwrap());
        assert!(!legacy_j.exists(), "legacy alias journal should be migrated away");
        assert!(migrated.exists(), "canonical journal should exist after migration");

        let (recovered, rec) = Document::open_pinned(&target, &migrated).unwrap();
        assert!(matches!(rec, techne_text::Recovery::Replayed { transactions: 1, torn: false }));
        assert_eq!(recovered.text().to_string(), "hello world");
    }
}
