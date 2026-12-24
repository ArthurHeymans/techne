//! `techne node` (or the `techne-node` binary): serve the node protocol
//! (see `techne_node::protocol`). As `techne-node`:
//!
//! - `techne-node`: serve one client on stdin/stdout (e.g. `ssh host
//!   techne-node`). When the client goes away (end of input, hangup) it
//!   kills every process it started and exits.
//! - `techne-node --session NAME`: attach stdin/stdout to the session
//!   daemon NAME, starting it if needed. The daemon owns the Lisp VM and
//!   processes; it outlives connections, so a client can reconnect, list the
//!   processes (`ListProcesses`) and attach to them. Processes spawned with
//!   `persist` survive disconnects and keep their newest output
//!   (`RETAIN_BYTES` per stream); the others are killed when the client that
//!   started them goes. The daemon exits on `Shutdown`, or after
//!   `TECHNE_NODE_IDLE_SECS` (default 600) without clients or running
//!   persistent processes. With a systemd user manager it runs in a scope
//!   of its own (`daemon_command`), so stopping what started it does not.
//! - `techne-node --serve-session NAME`: the daemon itself (started by
//!   `--session`, with the same command).
//! - `techne-node --nrepl [HOST:]PORT`: an nREPL server for editors (see
//!   `techne_node::nrepl`); port 0 picks a free one. It prints the usual
//!   "nREPL server started on port …" line and writes `.nrepl-port`.
//!
//! Sockets and daemon logs live in `TECHNE_NODE_DIR`, else
//! `$XDG_RUNTIME_DIR/techne-node`, else `/tmp/techne-node-UID` (mode 0700).
//! Lisp output and diagnostics go to stderr (the log for a daemon); stdout
//! carries only protocol frames.

use std::{
    collections::{HashMap, VecDeque},
    future::Future,
    path::PathBuf,
    pin::Pin,
    process::ExitCode,
    rc::Rc,
    sync::{
        Arc, Condvar, Mutex,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use crate::protocol::{self, Arg, Message, Outcome, ProcInfo, Reply, Request, Response, handshake, read_frame, write_response};
use techne_process::{Process, Retain};
use techne_vm::{
    api::Value,
    vm::{ExecId, PendingExecution, Stop, Vm},
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    sync::{Notify, mpsc, oneshot},
};

/// Evaluation and application with captured output. `%node-classify`
/// returns `(status payload output)`: status `value` (payload: the value),
/// `void`, or `error` (payload: the message). Rust classifies the value
/// before writing it, using the same bounded conversion as the client.
const LISP: &str = r#"
(define (%written v) (call-with-output-string (lambda (p) (write v p))))
(define (%node-read s) (read (open-input-string s)))
(define (%node-classify thunk)
  (let* ((port (open-output-string))
         (result (parameterize ((current-output-port port))
                   (guard (e (#t (list 'error (if (error-object? e) (condition/report-string e) (%written e)))))
                     (let ((v (thunk)))
                       (cond ((eq? v (if #f #f)) (list 'void ""))
                             (else (list 'value v))))))))
    (append result (list (get-output-string port)))))
(define (%node-eval source module) (%node-classify (lambda () (eval-source source module "<node>"))))
(define (%node-apply f args) (%node-classify (lambda () (apply f args))))
;; Shut the root scope, and with it what Lisp started: processes, tasks.
(define (%node-shutdown-scopes)
  (let loop ((s (current-scope)))
    (if (scope-parent s) (loop (scope-parent s)) (scope-shutdown! s))))
"#;

/// Connection id 0: requests not tied to a connection.
type ConnId = u64;

struct Queue {
    jobs: VecDeque<Job>,
    /// The evaluation currently running on the VM thread, if any.
    running: Option<(ConnId, ExecId)>,
    /// Set when `Node` drops so the VM thread can drain and exit.
    closed: bool,
    /// Cleared when the VM thread exits so later or queued jobs fail immediately.
    alive: bool,
}

struct VmQueue {
    state: Mutex<Queue>,
    wake: Condvar,
}

struct CloseQueue(Arc<VmQueue>);

impl Drop for CloseQueue {
    fn drop(&mut self) {
        let mut q = crate::lock(&self.0.state);
        q.closed = true;
        self.0.wake.notify_one();
    }
}

struct VmExit(Arc<VmQueue>);

impl Drop for VmExit {
    fn drop(&mut self) {
        let mut q = crate::lock(&self.0.state);
        q.alive = false;
        q.running = None;
        let dropped: Vec<Job> = q.jobs.drain(..).collect();
        drop(q);
        drop(dropped);
    }
}

enum Job {
    Eval {
        exec: PendingExecution,
        source: String,
        module: Option<String>,
        conn: ConnId,
        reply: oneshot::Sender<Response>,
    },
    Apply {
        exec: PendingExecution,
        f: u64,
        args: Vec<Arg>,
        conn: ConnId,
        reply: oneshot::Sender<Response>,
    },
    Describe(String, oneshot::Sender<Response>),
    DescribeHandle(u64, oneshot::Sender<Response>),
    Release(u64),
    /// A connection ended: release the handles it held.
    ReleaseConn(ConnId),
    /// The node ends: shut what Lisp started, then say so.
    Shutdown(oneshot::Sender<Response>),
}

impl Job {
    fn eval(&self) -> Option<(ConnId, ExecId)> {
        match self {
            Job::Eval { conn, exec, .. } | Job::Apply { conn, exec, .. } => Some((*conn, exec.id())),
            _ => None,
        }
    }
}

/// Values the node holds for clients.
#[derive(Default)]
struct Handles {
    values: HashMap<u64, (Value, ConnId)>,
    next: u64,
}

/// Turn `%node-classify`'s result into a reply.
fn classified(vm: &mut Vm, handles: &mut Handles, conn: ConnId, result: Result<Value, techne_vm::vm::Error>) -> Response {
    let result = result.map_err(|e| e.into_inner().msg)?;
    let parts: Vec<Value> = vm.get(&result).map_err(|e| e.to_string())?;
    let status = vm.repr(&parts[0]);
    let text = |vm: &mut Vm, i: usize| -> Result<String, String> { vm.get(&parts[i]).map_err(|e: techne_vm::vm::Error| e.to_string()) };
    match status.as_str() {
        "value" => {
            let outcome = match vm.to_written_data(&parts[1], crate::MAX_DATA) {
                Ok(Some(written)) => Outcome::Data(written),
                data => {
                    let written = match data {
                        Err(_) => "#<value past data limits>".to_string(),
                        _ => vm.brief(&parts[1]),
                    };
                    handles.next += 1;
                    let id = handles.next;
                    handles.values.insert(id, (parts[1].clone(), conn));
                    Outcome::Handle { id, written }
                }
            };
            Ok(Reply::Evaluated { outcome, output: text(vm, 2)? })
        }
        "void" => Ok(Reply::Evaluated { outcome: Outcome::Void, output: text(vm, 2)? }),
        _ => Err(text(vm, 1)?),
    }
}

fn apply(vm: &mut Vm, handles: &Handles, f: u64, args: Vec<Arg>) -> Result<Value, techne_vm::vm::Error> {
    let held = |id: u64| {
        handles
            .values
            .get(&id)
            .map(|(r, _)| r.clone())
            .ok_or_else(|| techne_vm::vm::Error::new(format!("no remote value {id} on this node (released?)")))
    };
    let f = held(f)?;
    let mut values = Vec::with_capacity(args.len());
    for a in args {
        values.push(match a {
            Arg::Handle(id) => held(id)?,
            Arg::Data(s) => {
                let s = vm.make_string(&s)?;
                vm.call_global("%node-read", &[s])?
            }
        });
    }
    let list = vm.make_list(&values)?;
    vm.call_global("%node-apply", &[f, list])
}

fn vm_thread(queue: Arc<VmQueue>, ready: std::sync::mpsc::Sender<techne_vm::vm::InterruptHandle>) {
    let _exit = VmExit(queue.clone());
    // Trusted, but `exit` must not end the node and its processes.
    let mut vm = Vm::with_grants(techne_vm::vm::Grants::ALL.without(techne_vm::vm::Capability::HostControl));
    crate::tools::install(&mut vm);
    techne_process::install(&mut vm).expect("process library");
    vm.eval_in(techne_vm::vm::ROOT_MODULE, "<techne-node>", LISP).expect("node helpers");
    // One request's source, in its module; `in-module` lasts for the request.
    let mut h = Handles::default();
    // Handles held, as of the end of the last job (for tests).
    let count = Rc::new(std::cell::Cell::new(0i64));
    let reader = count.clone();
    techne_vm::procedures! { vm;
        "(%node-handle-count)" => move || reader.get();
    }
    let _ = ready.send(vm.interrupt_handle());
    // Between requests, Lisp's tasks go on (a watchdog, a process's output
    // drained): every few milliseconds while any wait, rarely when none.
    let mut waiting = false;
    loop {
        let job = {
            let mut q = crate::lock(&queue.state);
            if q.jobs.is_empty() && !q.closed {
                let timeout = Duration::from_millis(if waiting { 10 } else { 250 });
                q = queue.wake.wait_timeout_while(q, timeout, |q| q.jobs.is_empty() && !q.closed).unwrap_or_else(|e| e.into_inner()).0;
            }
            match q.jobs.pop_front() {
                Some(job) => {
                    q.running = job.eval();
                    Some(job)
                }
                None if q.closed => break,
                None => None,
            }
        };
        let Some(job) = job else {
            waiting = !matches!(vm.run_tasks_for(Duration::from_millis(20)), Ok(techne_vm::tasks::Progress::Finished) | Err(_));
            continue;
        };
        waiting = true;
        match job {
            Job::Shutdown(reply) => {
                let done = vm.call_global("%node-shutdown-scopes", &[]).map(|_| Reply::Unit).map_err(|e| e.to_string());
                let _ = vm.run_tasks_for(Duration::from_millis(200));
                let _ = reply.send(done);
                continue;
            }
            Job::Eval { exec, source, module, conn, reply } => {
                let result = vm.run_execution(exec, |vm| {
                    let src = vm.make_string(&source)?;
                    let module = vm.make_string(module.as_deref().unwrap_or("user"))?;
                    vm.call_global("%node-eval", &[src, module])
                });
                crate::lock(&queue.state).running = None;
                let _ = reply.send(classified(&mut vm, &mut h, conn, result));
            }
            Job::Apply { exec, f, args, conn, reply } => {
                let result = vm.run_execution(exec, |vm| apply(vm, &h, f, args));
                crate::lock(&queue.state).running = None;
                let _ = reply.send(classified(&mut vm, &mut h, conn, result));
            }
            Job::Describe(name, reply) => {
                let _ = reply.send(Ok(Reply::Text(vm.describe_binding(techne_vm::vm::USER_MODULE, &name))));
            }
            Job::DescribeHandle(id, reply) => {
                let text = h.values.get(&id).map(|(v, _)| {
                    let name = vm.procedure_name(v).unwrap_or_else(|| "value".into());
                    vm.describe_value(&name, v)
                });
                let _ = reply.send(text.map(Reply::Text).ok_or_else(|| format!("no remote value {id} on this node")));
            }
            Job::Release(id) => {
                h.values.remove(&id);
            }
            Job::ReleaseConn(conn) => h.values.retain(|_, (_, c)| *c != conn),
        }
        count.set(h.values.len() as i64);
        // A slice for tasks after each request too: requests arriving one
        // after another must not hold a watchdog back.
        let _ = vm.run_tasks_for(Duration::from_millis(2));
    }
}

struct Entry {
    process: Arc<Process>,
    command: Vec<String>,
    pty: bool,
    persistent: bool,
    /// The connection that started it (killed with it unless persistent).
    owner: ConnId,
}

enum Action {
    Ready(Response),
    Run(Pin<Box<dyn Future<Output = Response> + Send>>),
}

struct Node {
    queue: CloseQueue,
    interrupt: techne_vm::vm::InterruptHandle,
    procs: Mutex<HashMap<u64, Entry>>,
    next: AtomicU64,
    clients: AtomicUsize,
    shutdown: Notify,
}

impl Node {
    fn start() -> Arc<Node> {
        let (ready, ready_rx) = std::sync::mpsc::channel();
        let queue = Arc::new(VmQueue {
            state: Mutex::new(Queue { jobs: VecDeque::new(), running: None, closed: false, alive: true }),
            wake: Condvar::new(),
        });
        let vm_queue = queue.clone();
        std::thread::Builder::new().name("techne-node-vm".into()).spawn(move || vm_thread(vm_queue, ready)).expect("VM thread");
        let interrupt = ready_rx.recv().expect("VM started");
        Arc::new(Node {
            queue: CloseQueue(queue),
            interrupt,
            procs: Mutex::new(HashMap::new()),
            next: AtomicU64::new(1),
            clients: AtomicUsize::new(0),
            shutdown: Notify::new(),
        })
    }

    async fn recv_vm(rx: oneshot::Receiver<Response>) -> Response {
        rx.await.unwrap_or_else(|_| Err("the node's VM has stopped".to_string()))
    }

    fn wait_vm(rx: oneshot::Receiver<Response>) -> Action {
        Action::Run(Box::pin(Self::recv_vm(rx)))
    }

    fn post(&self, job: Job) {
        let mut q = crate::lock(&self.queue.0.state);
        if !q.alive {
            drop(q);
            drop(job);
            return;
        }
        q.jobs.push_back(job);
        self.queue.0.wake.notify_one();
    }

    fn enqueue_vm(&self, job: impl FnOnce(oneshot::Sender<Response>) -> Job) -> oneshot::Receiver<Response> {
        let (tx, rx) = oneshot::channel();
        self.post(job(tx));
        rx
    }

    fn enqueue_eval(&self, job: impl FnOnce(PendingExecution, oneshot::Sender<Response>) -> Job) -> Action {
        let exec = self.interrupt.new_execution();
        Self::wait_vm(self.enqueue_vm(|tx| job(exec, tx)))
    }

    /// Break the running evaluation (if any) and any queued evaluation whose
    /// owner matches `include_queued`. Holds `queue.state` across stop
    /// delivery so the VM thread cannot advance to a targeted queued job first.
    fn interrupt_matching(&self, include_queued: impl Fn(ConnId) -> bool) {
        let q = crate::lock(&self.queue.0.state);
        if let Some((_, exec)) = q.running {
            self.interrupt.stop(exec, Stop::Break);
        }
        for job in &q.jobs {
            if let Some((owner, exec)) = job.eval()
                && include_queued(owner)
            {
                self.interrupt.stop(exec, Stop::Break);
            }
        }
    }

    fn interrupt_conn(&self, conn: ConnId) {
        self.interrupt_matching(|owner| owner == conn);
    }

    fn interrupt_all(&self) {
        self.interrupt_matching(|_| true);
    }

    fn process(&self, id: u64) -> Result<Arc<Process>, String> {
        crate::lock(&self.procs).get(&id).map(|e| e.process.clone()).ok_or_else(|| format!("no process {id} on this node"))
    }

    fn running_persistent(&self) -> bool {
        crate::lock(&self.procs).values().any(|e| e.persistent && !e.process.exited())
    }

    /// A connection ended: kill what it started (unless persistent) and
    /// release its handles.
    fn disconnect(&self, conn: ConnId) {
        crate::lock(&self.procs).retain(|_, e| {
            if e.owner == conn && !e.persistent {
                e.process.kill();
                false
            } else {
                true
            }
        });
        self.post(Job::ReleaseConn(conn));
    }

    fn kill_all(&self) {
        for (_, e) in crate::lock(&self.procs).drain() {
            e.process.kill();
        }
    }

    /// Dispatch `request` for `conn`. All VM-bound requests and interrupts
    /// take their place in `queue` synchronously so frame order is preserved.
    fn dispatch(self: &Arc<Self>, conn: ConnId, request: Request) -> Action {
        match request {
            Request::Eval { source, module } => self.enqueue_eval(|exec, reply| Job::Eval { exec, source, module, conn, reply }),
            Request::Apply { f, args } => self.enqueue_eval(|exec, reply| Job::Apply { exec, f, args, conn, reply }),
            Request::Describe { name } => Self::wait_vm(self.enqueue_vm(|tx| Job::Describe(name, tx))),
            Request::DescribeHandle { id } => Self::wait_vm(self.enqueue_vm(|tx| Job::DescribeHandle(id, tx))),
            Request::ReleaseHandle { id } => {
                self.post(Job::Release(id));
                Action::Ready(Ok(Reply::Unit))
            }
            Request::Interrupt => {
                self.interrupt_conn(conn);
                Action::Ready(Ok(Reply::Unit))
            }
            // Said done once what Lisp started is stopped: a client
            // restarting the session must not leave processes behind.
            // An evaluation running on is interrupted after a second, and
            // the node ends after five whatever its VM does.
            Request::Shutdown => {
                let rx = self.enqueue_vm(Job::Shutdown);
                let node = self.clone();
                Action::Run(Box::pin(async move {
                    let job = Self::recv_vm(rx);
                    tokio::pin!(job);
                    let done = tokio::select! {
                        done = &mut job => done,
                        _ = tokio::time::sleep(Duration::from_secs(1)) => {
                            node.interrupt_all();
                            tokio::time::timeout(Duration::from_secs(4), job)
                                .await
                                .unwrap_or_else(|_| Err("the node's VM did not stop in time".into()))
                        }
                    };
                    node.shutdown.notify_one();
                    done
                }))
            }
            Request::Spawn { program, args, pty, persist, directory, environment } => {
                let node = self.clone();
                Action::Run(Box::pin(async move {
                    let retain = if persist { Retain::Ring(techne_process::RETAIN_BYTES) } else { Retain::Queue };
                    let place =
                        techne_process::Place { directory: directory.map(|d| crate::fs::expand(&d)), environment, ..Default::default() };
                    let p =
                        Process::spawn_in(&program, &args, pty, retain, &place).map_err(|e| format!("process-spawn: {program}: {e}"))?;
                    let pid = p.pid() as i64;
                    let proc = node.next.fetch_add(1, Ordering::Relaxed);
                    let command = std::iter::once(program).chain(args).collect();
                    let entry = Entry { process: Arc::new(p), command, pty, persistent: persist, owner: conn };
                    crate::lock(&node.procs).insert(proc, entry);
                    Ok(Reply::Spawned { proc, pid })
                }))
            }
            Request::ListProcesses => {
                let procs = crate::lock(&self.procs);
                let mut list: Vec<ProcInfo> = procs
                    .iter()
                    .map(|(id, e)| ProcInfo {
                        proc: *id,
                        pid: e.process.pid() as i64,
                        command: e.command.clone(),
                        pty: e.pty,
                        persistent: e.persistent,
                        exit: e.process.exit(),
                        dropped: e.process.dropped(),
                    })
                    .collect();
                list.sort_by_key(|p| p.proc);
                Action::Ready(Ok(Reply::Processes(list)))
            }
            Request::Attach { proc } => Action::Ready(self.process(proc).map(|p| Reply::Spawned { proc, pid: p.pid() as i64 })),
            Request::Read { proc, stream } => {
                let p = self.process(proc);
                Action::Run(Box::pin(async move { Ok(Reply::Chunk(p?.read(stream).await?)) }))
            }
            Request::Write { proc, data } => {
                let p = self.process(proc);
                Action::Run(Box::pin(async move { p?.write(data).await.map(|_| Reply::Unit) }))
            }
            Request::CloseInput { proc } => Action::Ready(self.process(proc).map(|p| {
                p.close_input();
                Reply::Unit
            })),
            Request::Signal { proc, signal } => Action::Ready((|| {
                let sig = techne_process::signal_named(&signal)?;
                self.process(proc)?.signal(sig).map_err(|e| format!("process-signal: {e}"))?;
                Ok(Reply::Unit)
            })()),
            Request::PasswordMode { proc } => Action::Ready(self.process(proc).map(|p| Reply::Bool(p.password_mode()))),
            Request::Resize { proc, rows, cols } => {
                Action::Ready(self.process(proc).and_then(|p| p.resize(rows, cols).map(|_| Reply::Unit)))
            }
            Request::Dropped { proc } => Action::Ready(self.process(proc).map(|p| Reply::Int(p.dropped() as i64))),
            Request::Wait { proc } => {
                let p = self.process(proc);
                Action::Run(Box::pin(async move { Ok(Reply::Exit(p?.wait().await)) }))
            }
            Request::Exited { proc } => Action::Ready(self.process(proc).map(|p| Reply::Bool(p.exited()))),
            Request::Kill { proc } => Action::Ready(self.process(proc).map(|p| {
                p.kill();
                Reply::Unit
            })),
            Request::Stat { path } => Action::Run(Box::pin(blocking(move || crate::fs::stat(&path).map(Reply::Stat), "stat"))),
            Request::ReadFile { path, pinned } => Action::Run(Box::pin(blocking(
                move || {
                    let res = if pinned { crate::fs::read_pinned(&path) } else { crate::fs::read(&path) };
                    res.map(|f| Reply::File(f.map(|(bytes, hash)| protocol::FileData { bytes, hash })))
                },
                "read",
            ))),
            Request::WriteFile { path, data, expect, private, pinned } => Action::Run(Box::pin(blocking(
                move || {
                    let res = if pinned {
                        crate::fs::write_pinned(&path, &data, expect, private)
                    } else {
                        crate::fs::write(&path, &data, expect, private)
                    };
                    res.map(|r| match r {
                        Ok(hash) => Reply::Written(hash),
                        Err(crate::fs::Conflict(now)) => Reply::Conflict(now),
                    })
                },
                "write",
            ))),
            Request::CanonicalPath { path } => Action::Run(Box::pin(blocking(
                move || crate::fs::canonical_path(&path).map(|p| Reply::Path(Some(p.into_os_string().into_encoded_bytes()))),
                "canonical",
            ))),
            Request::ListDirectory { path } => Action::Run(Box::pin(blocking(move || crate::fs::list(&path).map(Reply::Entries), "list"))),
            Request::FindUp { directory, names } => Action::Run(Box::pin(blocking(
                move || Ok(Reply::Path(crate::fs::find_up(&directory, &names).map(|p| p.into_os_string().into_encoded_bytes()))),
                "find",
            ))),
            Request::Release { proc } => {
                let mut procs = crate::lock(&self.procs);
                if let Some(e) = procs.get(&proc) {
                    if !e.persistent {
                        e.process.kill();
                    }
                    if !e.persistent || e.process.exited() {
                        procs.remove(&proc);
                    }
                }
                Action::Ready(Ok(Reply::Unit))
            }
        }
    }
}

/// Run a file operation off the protocol's threads; its error says which.
async fn blocking(f: impl FnOnce() -> std::io::Result<Reply> + Send + 'static, what: &str) -> Response {
    match tokio::task::spawn_blocking(f).await {
        Ok(result) => result.map_err(|e| format!("{what}: {e}")),
        Err(e) => Err(format!("{what}: {e}")),
    }
}

/// Serve one connection until it ends.
async fn serve(mut input: impl AsyncRead + Unpin, mut out: impl AsyncWrite + Unpin + Send + 'static, node: Arc<Node>, conn: ConnId) {
    if let Err(e) = handshake(&mut input, &mut out, Some(crate::fs::facts())).await {
        eprintln!("{e}");
        return;
    }
    let (tx, mut rx) = mpsc::unbounded_channel::<Message<Response>>();
    let releasing = node.clone();
    let writer = tokio::spawn(async move {
        let mut out = out;
        while let Some(msg) = rx.recv().await {
            // Too large to send: the remote value it named is no one's.
            let released = |msg: &Message<Response>| {
                if let Ok(Reply::Evaluated { outcome: Outcome::Handle { id, .. }, .. }) = &msg.body {
                    releasing.post(Job::Release(*id));
                }
            };
            if write_response(&mut out, &msg, released).await.is_err() {
                break;
            }
        }
    });
    while let Ok(Some(Message { id, body })) = read_frame::<Message<Request>>(&mut input).await {
        match node.dispatch(conn, body) {
            Action::Ready(body) if id != 0 => {
                let _ = tx.send(Message { id, body });
            }
            Action::Ready(_) => {}
            Action::Run(fut) => {
                let tx = tx.clone();
                tokio::spawn(async move {
                    let body = fut.await;
                    if id != 0 {
                        let _ = tx.send(Message { id, body });
                    }
                });
            }
        }
    }
    drop(tx);
    writer.abort();
}

/// One client on stdin/stdout; everything ends with it.
fn serve_stdio() {
    // Keep the real stdout for frames; anything else printed goes to stderr.
    let stdout = rustix::io::dup(std::io::stdout()).expect("dup stdout");
    rustix::stdio::dup2_stdout(std::io::stderr()).expect("redirect stdout");
    let node = Node::start();
    techne_process::runtime().block_on(async {
        let out = tokio::fs::File::from_std(std::fs::File::from(stdout));
        let mut hangup = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup()).expect("SIGHUP handler");
        tokio::select! {
            _ = serve(tokio::io::stdin(), out, node.clone(), 1) => {}
            _ = hangup.recv() => {}
            _ = node.shutdown.notified() => {}
        }
    });
    // The client is gone: its processes must not outlive it.
    node.kill_all();
    std::process::exit(0);
}

fn session_dir() -> PathBuf {
    let dir = std::env::var_os("TECHNE_NODE_DIR").map(PathBuf::from).unwrap_or_else(|| match std::env::var_os("XDG_RUNTIME_DIR") {
        Some(run) => PathBuf::from(run).join("techne-node"),
        None => PathBuf::from(format!("/tmp/techne-node-{}", rustix::process::getuid().as_raw())),
    });
    std::fs::create_dir_all(&dir).expect("session directory");
    use std::os::unix::fs::PermissionsExt;
    let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
    dir
}

fn check_name(name: &str) {
    if name.is_empty() || !name.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c)) || name.starts_with('.') {
        eprintln!("techne node: bad session name {name:?}");
        std::process::exit(2);
    }
}

/// The session daemon: serve connections on the session socket.
fn serve_session(name: &str) {
    let dir = session_dir();
    // Hold a per-session lock through cleanup. Otherwise simultaneous
    // starters can unlink the winner after their own bind fails. Keep the
    // lock file itself: unlinking it could create two independent locks.
    let lock = match std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true).open(dir.join(format!("{name}.lock")))
    {
        Ok(lock) => lock,
        Err(e) => {
            eprintln!("techne node: session {name}: lock: {e}");
            return;
        }
    };
    match lock.try_lock() {
        Ok(()) => {}
        Err(std::fs::TryLockError::WouldBlock) => return,
        Err(e) => {
            eprintln!("techne node: session {name}: lock: {e}");
            return;
        }
    }
    let socket = dir.join(format!("{name}.sock"));
    // Another daemon already serves this session.
    if std::os::unix::net::UnixStream::connect(&socket).is_ok() {
        return;
    }
    let _ = std::fs::remove_file(&socket);
    let idle = Duration::from_secs(std::env::var("TECHNE_NODE_IDLE_SECS").ok().and_then(|s| s.parse().ok()).unwrap_or(600));
    let node = Node::start();
    techne_process::runtime().block_on(async {
        let Ok(listener) = tokio::net::UnixListener::bind(&socket) else { return };
        let next_conn = AtomicU64::new(1);
        let mut idle_since = Instant::now();
        let mut tick = tokio::time::interval(Duration::from_millis(500));
        loop {
            tokio::select! {
                accepted = listener.accept() => {
                    let Ok((stream, _)) = accepted else { continue };
                    let conn = next_conn.fetch_add(1, Ordering::Relaxed);
                    let node = node.clone();
                    node.clients.fetch_add(1, Ordering::SeqCst);
                    tokio::spawn(async move {
                        let (r, w) = stream.into_split();
                        serve(r, w, node.clone(), conn).await;
                        node.disconnect(conn);
                        node.clients.fetch_sub(1, Ordering::SeqCst);
                    });
                }
                _ = node.shutdown.notified() => break,
                _ = tick.tick() => {
                    if node.clients.load(Ordering::SeqCst) > 0 || node.running_persistent() {
                        idle_since = Instant::now();
                    } else if idle_since.elapsed() >= idle {
                        break;
                    }
                }
            }
        }
    });
    let _ = std::fs::remove_file(&socket);
    // Idle, or shut down (then this finds the scopes shut already).
    let _ = techne_process::runtime()
        .block_on(async { tokio::time::timeout(Duration::from_secs(5), Node::recv_vm(node.enqueue_vm(Job::Shutdown))).await });
    node.kill_all();
    std::process::exit(0);
}

/// Whether to start a session daemon in a systemd scope of its own: when
/// the user has a systemd manager and `systemd-run`, unless
/// `TECHNE_NODE_SCOPE` is 0.
fn scoped_daemon() -> bool {
    std::env::var_os("TECHNE_NODE_SCOPE").is_none_or(|v| v != "0")
        && std::env::var_os("XDG_RUNTIME_DIR").is_some_and(|d| std::path::Path::new(&d).join("systemd/private").exists())
        && std::env::var_os("PATH").is_some_and(|p| std::env::split_paths(&p).any(|d| d.join("systemd-run").is_file()))
}

/// The command starting session NAME's daemon, as COMMAND was run;
/// SCOPED, through `systemd-run --scope`, which moves itself into a new
/// scope and runs it there. `setsid` frees the daemon from a terminal and
/// a process group, not from the cgroup of what started it: stopping that
/// unit (an agent's run, a terminal's scope) killed the daemon, during a
/// call, and every definition the session held.
fn daemon_command(command: &[&str], name: &str, scoped: bool) -> std::io::Result<std::process::Command> {
    let exe = std::env::current_exe()?;
    let mut daemon = if scoped {
        let mut c = std::process::Command::new("systemd-run");
        c.args(["--user", "--scope", "--quiet", "--collect", "--"]).arg(exe);
        c
    } else {
        std::process::Command::new(exe)
    };
    daemon.args(&command[1..]).args(["--serve-session", name]);
    Ok(daemon)
}

/// Relay stdin/stdout to the session daemon, starting it if needed: with
/// COMMAND, how this command was run.
fn attach(command: &[&str], name: &str) {
    let dir = session_dir();
    let socket = dir.join(format!("{name}.sock"));
    let connect = || std::os::unix::net::UnixStream::connect(&socket);
    let start = |scoped: bool| -> std::io::Result<std::process::Child> {
        let log = std::fs::OpenOptions::new().create(true).append(true).open(dir.join(format!("{name}.log")))?;
        let mut daemon = daemon_command(command, name, scoped)?;
        daemon.stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(log);
        // Its own session: it must not die with this connection's terminal
        // or process group.
        unsafe {
            use std::os::unix::process::CommandExt;
            daemon.pre_exec(|| rustix::process::setsid().map(|_| ()).map_err(Into::into));
        }
        daemon.spawn()
    };
    let stream = connect().or_else(|_| {
        let mut scoped = scoped_daemon();
        let mut child = match start(scoped) {
            Ok(child) => child,
            Err(_) if scoped => {
                scoped = false;
                start(false)?
            }
            Err(e) => return Err(e),
        };
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            match connect() {
                Ok(s) => return Ok(s),
                Err(e) if Instant::now() > deadline => return Err(e),
                Err(_) => {
                    // `systemd-run` that cannot make the scope (no user
                    // bus) fails at once: start the daemon unscoped.
                    if scoped && matches!(child.try_wait(), Ok(Some(status)) if !status.success()) {
                        scoped = false;
                        child = start(false)?;
                    }
                    std::thread::sleep(Duration::from_millis(20))
                }
            }
        }
    });
    let stream = match stream {
        Ok(s) => s,
        Err(e) => {
            eprintln!("techne node: cannot reach session {name}: {e}");
            std::process::exit(1);
        }
    };
    stream.set_nonblocking(true).expect("nonblocking socket");
    techne_process::runtime().block_on(async {
        let stream = tokio::net::UnixStream::from_std(stream).expect("socket");
        let (mut r, mut w) = stream.into_split();
        let (mut stdin, mut stdout) = (tokio::io::stdin(), tokio::io::stdout());
        tokio::select! {
            _ = tokio::io::copy(&mut stdin, &mut w) => {}
            _ = tokio::io::copy(&mut r, &mut stdout) => {}
        }
    });
    std::process::exit(0);
}

/// Serve as a node, with the command line's arguments after the command's
/// name. COMMAND is how the command was run (`["techne", "node"]`, or
/// `["techne-node"]`): the session daemon is started the same way.
pub fn main(command: &[&str], args: Vec<String>) -> ExitCode {
    let name = command.join(" ");
    let _ = crate::fs::ARGUMENTS.set(command[1..].iter().map(|s| s.to_string()).collect());
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        [] => serve_stdio(),
        ["--session", session] => {
            check_name(session);
            attach(command, session)
        }
        ["--serve-session", session] => {
            check_name(session);
            serve_session(session)
        }
        ["--nrepl", addr] => {
            let addr = if addr.contains(':') { addr.to_string() } else { format!("127.0.0.1:{addr}") };
            let result = crate::nrepl::serve(&addr, |bound| {
                // The port file first: clients may act on the line at once.
                let _ = std::fs::write(".nrepl-port", bound.port().to_string());
                println!("nREPL server started on port {} on host {} - nrepl://{bound}", bound.port(), bound.ip());
            });
            if let Err(e) = result {
                eprintln!("{name}: nREPL on {addr}: {e}");
                return ExitCode::FAILURE;
            }
        }
        _ => {
            eprintln!("usage: {name} [--session NAME | --nrepl [HOST:]PORT]");
            return ExitCode::from(2);
        }
    }
    ExitCode::SUCCESS
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn late_interrupt_from_another_connection_leaves_queued_eval_alone() {
        let mut vm = Vm::new();
        let interrupt = vm.interrupt_handle();
        let retired = interrupt.new_execution();
        let retired_id = retired.id();
        drop(retired);
        let other = interrupt.new_execution();
        let own = interrupt.new_execution();
        let (tx1, _rx1) = oneshot::channel();
        let (tx2, _rx2) = oneshot::channel();
        let queue = Arc::new(VmQueue {
            state: Mutex::new(Queue {
                jobs: VecDeque::from([
                    Job::Eval { exec: other, source: "1".into(), module: None, conn: 1, reply: tx1 },
                    Job::Eval { exec: own, source: "2".into(), module: None, conn: 2, reply: tx2 },
                ]),
                running: Some((2, retired_id)),
                closed: false,
                alive: true,
            }),
            wake: Condvar::new(),
        });
        let node = Node {
            queue: CloseQueue(queue.clone()),
            interrupt,
            procs: Mutex::new(HashMap::new()),
            next: AtomicU64::new(1),
            clients: AtomicUsize::new(0),
            shutdown: Notify::new(),
        };

        // Connection 2 interrupts after its own running evaluation has retired,
        // while connection 1 has an unstarted evaluation queued ahead of
        // connection 2's own queued evaluation.
        node.interrupt_conn(2);

        let mut q = crate::lock(&queue.state);
        let Some(Job::Eval { exec: other, .. }) = q.jobs.pop_front() else { panic!("other job") };
        let Some(Job::Eval { exec: own, .. }) = q.jobs.pop_front() else { panic!("own job") };
        drop(q);

        // Connection 1's queued evaluation is untouched; connection 2's own is interrupted.
        assert_eq!(vm.run_execution(other, |_| Ok(1)).unwrap(), 1);
        let err = vm.run_execution(own, |_| Ok(2)).unwrap_err();
        assert_eq!(err.msg, "interrupted");
    }
}
