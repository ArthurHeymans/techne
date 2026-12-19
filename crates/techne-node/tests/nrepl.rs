//! The nREPL server, driven over TCP like an editor would.

use std::{
    collections::VecDeque,
    io::{BufRead, BufReader, Read, Write},
    net::TcpStream,
    process::{Child, Command, Stdio},
    time::{Duration, Instant},
};

use techne_node::bencode::{B, dict, parse};

struct Server {
    child: Child,
    port: u16,
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn server() -> Server {
    let dir = std::env::temp_dir().join(format!("techne-nrepl-{}-{}", std::process::id(), rand_suffix()));
    std::fs::create_dir_all(&dir).unwrap();
    let child =
        Command::new(env!("CARGO_BIN_EXE_techne-node")).args(["--nrepl", "0"]).current_dir(&dir).stdout(Stdio::piped()).spawn().unwrap();
    // Owned at once, so a failing check below still kills it.
    let mut server = Server { child, port: 0 };
    let mut line = String::new();
    BufReader::new(server.child.stdout.take().unwrap()).read_line(&mut line).unwrap();
    // "nREPL server started on port N on host H - nrepl://H:N"
    server.port = line.split_whitespace().nth(5).unwrap().parse().unwrap();
    assert_eq!(std::fs::read_to_string(dir.join(".nrepl-port")).unwrap(), server.port.to_string());
    server
}

fn rand_suffix() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
}

struct Client {
    stream: TcpStream,
    buf: Vec<u8>,
    pending: VecDeque<B>,
    next: u64,
    session: String,
}

impl Client {
    fn connect(server: &Server) -> Client {
        Self::connect_port(server.port)
    }

    fn connect_port(port: u16) -> Client {
        let stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut c = Client { stream, buf: Vec::new(), pending: VecDeque::new(), next: 1, session: String::new() };
        let replies = c.request(vec![("op", B::str("clone"))]);
        c.session = replies[0].get("new-session").unwrap().as_str().unwrap().to_string();
        c
    }

    /// Send a message (with this client's session unless one is given);
    /// returns its id.
    fn send(&mut self, mut fields: Vec<(&str, B)>) -> String {
        let id = self.next.to_string();
        self.next += 1;
        fields.push(("id", B::str(&id)));
        if !self.session.is_empty() && !fields.iter().any(|(k, _)| *k == "session") {
            fields.push(("session", B::str(&self.session)));
        }
        let mut bytes = Vec::new();
        dict(fields).encode(&mut bytes);
        self.stream.write_all(&bytes).unwrap();
        id
    }

    fn read_message(&mut self) -> B {
        loop {
            if let Some((msg, used)) = parse(&self.buf).unwrap() {
                self.buf.drain(..used);
                return msg;
            }
            let mut chunk = [0u8; 65536];
            let n = self.stream.read(&mut chunk).expect("a reply in time");
            assert!(n > 0, "server closed the connection");
            self.buf.extend_from_slice(&chunk[..n]);
        }
    }

    /// The next message for `id`.
    fn next_for(&mut self, id: &str) -> B {
        if let Some(i) = self.pending.iter().position(|m| m.get("id").and_then(B::as_str) == Some(id)) {
            return self.pending.remove(i).unwrap();
        }
        loop {
            let msg = self.read_message();
            if msg.get("id").and_then(B::as_str) == Some(id) {
                return msg;
            }
            self.pending.push_back(msg);
        }
    }

    /// Messages for `id` up to and including the one whose status has `done`.
    fn until_done(&mut self, id: &str) -> Vec<B> {
        let mut out = Vec::new();
        loop {
            let msg = self.next_for(id);
            let done = statuses(&msg).contains(&"done".to_string());
            out.push(msg);
            if done {
                return out;
            }
        }
    }

    fn request(&mut self, fields: Vec<(&str, B)>) -> Vec<B> {
        let id = self.send(fields);
        self.until_done(&id)
    }

    fn eval(&mut self, code: &str) -> Vec<B> {
        self.request(vec![("op", B::str("eval")), ("code", B::str(code))])
    }
}

fn statuses(msg: &B) -> Vec<String> {
    match msg.get("status") {
        Some(B::List(l)) => l.iter().filter_map(|s| s.as_str().map(str::to_string)).collect(),
        _ => Vec::new(),
    }
}

/// All values of `key` in `replies`, as strings.
fn field(replies: &[B], key: &str) -> Vec<String> {
    replies.iter().filter_map(|m| m.get(key).and_then(B::as_str).map(str::to_string)).collect()
}

fn has_status(replies: &[B], status: &str) -> bool {
    replies.iter().any(|m| statuses(m).iter().any(|s| s == status))
}

#[test]
fn agent_queries_reuse_the_live_world_across_requests_and_connections() {
    let server = server();
    let dir = tempfile::tempdir().unwrap();
    std::fs::write(dir.path().join("source.txt"), "before").unwrap();
    let mut c = Client::connect(&server);
    let init = format!(
        "(import (techne tools)) (define p (tool-project {:?})) (define r (tool-read p \"source.txt\")) (define h (tool-ref r (quote handle))) (define (helper) (tool-ref (tool-read p \"source.txt\") (quote text)))",
        dir.path().to_str().unwrap()
    );
    let result = c.eval(&init);
    assert!(!has_status(&result, "eval-error"), "{result:?}");
    assert_eq!(field(&c.eval("(helper)"), "value"), [r#""before""#]);
    std::fs::write(dir.path().join("source.txt"), "after").unwrap();
    assert_eq!(field(&c.eval("(helper)"), "value"), [r#""after""#]);
    c.eval("(define (helper) (tool-ref (tool-expand p h) (quote text)))");
    assert_eq!(field(&c.eval("(helper)"), "value"), [r#""before""#]);
    drop(c);
    let mut c = Client::connect(&server);
    assert_eq!(field(&c.eval("(helper)"), "value"), [r#""before""#]);
    let result = c.eval("(tool-ref (tool-process-result (tool-run p \"printf\" (quote (\"done\")))) (quote status))");
    assert_eq!(field(&result, "value"), ["0"], "{result:?}");
}

#[test]
fn standard_operations() {
    let server = server();
    let mut c = Client::connect(&server);
    let described = c.request(vec![("op", B::str("describe"))]);
    let ops = described[0].get("ops").unwrap();
    for op in ["eval", "interrupt", "completions", "lookup", "techne-debug-restart", "techne-inspect"] {
        assert!(ops.get(op).is_some(), "describe lists {op}");
    }
    // Values, printed output, *1.
    let r = c.eval("(display \"hi\") (+ 1 2)");
    assert_eq!(field(&r, "out"), ["hi"]);
    assert_eq!(field(&r, "value"), ["3"]);
    assert_eq!(field(&c.eval("(list *1 \"s\")"), "value"), [r#"(3 "s")"#]);
    // Errors: message and frames, ex, eval-error.
    let r = c.eval("(define (inner x) (car x))\n(define (outer y) (list (inner y)))\n(outer 5)");
    let err = field(&r, "err").concat();
    assert!(err.contains("car: expected pair, got 5") && err.contains("in inner") && err.contains("in outer"), "{err}");
    assert!(has_status(&r, "eval-error") && field(&r, "ex") == ["error"]);
    assert_eq!(field(&c.eval("(error-object-message *e)"), "value"), [r#""car: expected pair, got 5""#]);
    // Completions, info, eldoc, lookup with the client's file and line (the
    // column is that of the definition's signature).
    let r = c.request(vec![
        ("op", B::str("eval")),
        ("code", B::str("(define (area w h) \"Area of a W by H rectangle.\" (* w h))")),
        ("file", B::str("/src/shapes.scm")),
        ("line", B::Int(10)),
        ("column", B::Int(3)),
    ]);
    assert!(has_status(&r, "done") && !has_status(&r, "eval-error"));
    let r = c.request(vec![("op", B::str("completions")), ("prefix", B::str("string-app"))]);
    let Some(B::List(cands)) = r[0].get("completions") else { panic!("{r:?}") };
    assert!(
        cands
            .iter()
            .any(|c| c.get("candidate").and_then(B::as_str) == Some("string-append")
                && c.get("type").and_then(B::as_str) == Some("function"))
    );
    let r = c.request(vec![("op", B::str("info")), ("sym", B::str("area"))]);
    assert_eq!(field(&r, "arglists-str"), ["(w h)"]);
    assert_eq!(field(&r, "doc"), ["Area of a W by H rectangle."]);
    assert_eq!(field(&r, "file"), ["/src/shapes.scm"]);
    assert_eq!((r[0].get("line").and_then(B::as_int), r[0].get("column").and_then(B::as_int)), (Some(10), Some(11)));
    let r = c.request(vec![("op", B::str("eldoc")), ("sym", B::str("area"))]);
    assert_eq!(r[0].get("eldoc"), Some(&B::List(vec![B::List(vec![B::str("w"), B::str("h")])])));
    let r = c.request(vec![("op", B::str("lookup")), ("sym", B::str("when"))]);
    assert!(r[0].get("info").and_then(|i| i.get("doc")).and_then(B::as_str).unwrap().contains("special form"));
    assert!(has_status(&c.request(vec![("op", B::str("info")), ("sym", B::str("no-such-thing"))]), "no-info"));
    // load-file names the file in definitions.
    let r = c.request(vec![
        ("op", B::str("load-file")),
        ("file", B::str("(define x 1)\n\n(define (g) \"G.\" x)\n'loaded")),
        ("file-path", B::str("/src/g.scm")),
    ]);
    assert_eq!(field(&r, "value"), ["loaded"]);
    let r = c.request(vec![("op", B::str("lookup")), ("sym", B::str("g"))]);
    let info = r[0].get("info").unwrap();
    assert_eq!((info.get("file").and_then(B::as_str), info.get("line").and_then(B::as_int)), (Some("/src/g.scm"), Some(3)));
    assert!(has_status(&c.request(vec![("op", B::str("frobnicate"))]), "unknown-op"));
    assert!(has_status(&c.request(vec![("op", B::str("eval")), ("code", B::str("1")), ("session", B::str("nope"))]), "unknown-session"));
}

#[test]
fn output_streams_and_interrupts() {
    let server = server();
    let mut c = Client::connect(&server);
    // Output arrives while the evaluation is still running.
    let start = Instant::now();
    let id = c.send(vec![("op", B::str("eval")), ("code", B::str("(display \"early\") (sleep 400) (display \"late\") 'end"))]);
    let first = c.next_for(&id);
    assert_eq!(first.get("out").and_then(B::as_str), Some("early"));
    assert!(start.elapsed() < Duration::from_millis(300), "streamed, not buffered: {:?}", start.elapsed());
    let rest = c.until_done(&id);
    assert_eq!(field(&rest, "out"), ["late"]);
    assert_eq!(field(&rest, "value"), ["end"]);
    // Interrupting a runaway evaluation.
    let id = c.send(vec![("op", B::str("eval")), ("code", B::str("(let loop () (loop))"))]);
    std::thread::sleep(Duration::from_millis(100));
    let r = c.request(vec![("op", B::str("interrupt")), ("interrupt-id", B::str(&id))]);
    assert!(has_status(&r, "done") && !has_status(&r, "session-idle"));
    let r = c.until_done(&id);
    assert!(has_status(&r, "interrupted"), "{r:?}");
    assert_eq!(field(&c.eval("(+ 40 2)"), "value"), ["42"]);
    assert!(has_status(&c.request(vec![("op", B::str("interrupt"))]), "session-idle"));
}

fn debug_eval(c: &mut Client, code: &str) -> (String, B) {
    let id = c.send(vec![("op", B::str("eval")), ("code", B::str(code)), ("techne-debug", B::Int(1))]);
    let paused = c.next_for(&id);
    assert!(statuses(&paused).contains(&"techne-debug".to_string()), "{paused:?}");
    (id, paused)
}

#[test]
fn debugger_with_restarts() {
    let server = server();
    let mut c = Client::connect(&server);
    let code = "(define (risky x) (restart-case (+ 1 (error \"boom\" x)) (use-value (v) v) (skip () 'skipped)))\n(list (risky 5) 'after)";
    // Without the flag an error is an error.
    assert!(has_status(&c.eval(code), "eval-error"));
    // With it, the evaluation pauses at the error with its restarts.
    let (id, paused) = debug_eval(&mut c, code);
    assert_eq!(paused.get("condition").and_then(B::as_str), Some("boom 5"));
    let Some(B::List(restarts)) = paused.get("restarts") else { panic!() };
    let described: Vec<(String, String)> = restarts
        .iter()
        .map(|r| (r.get("name").and_then(B::as_str).unwrap().into(), r.get("params").and_then(B::as_str).unwrap().into()))
        .collect();
    // The code's restarts, then the evaluation's own `retry`.
    assert_eq!(described, [("use-value".to_string(), "v".to_string()), ("skip".into(), String::new()), ("retry".into(), String::new())]);
    assert_eq!(paused.get("condition-type").and_then(B::as_str), Some("error"));
    let Some(B::List(frames)) = paused.get("frames") else { panic!() };
    assert!(frames.iter().any(|f| f.as_str().unwrap().starts_with("risky")), "{frames:?}");
    // Frames as parts too, for clients to show their source.
    let Some(B::List(frames)) = paused.get("frame-list") else { panic!() };
    let risky = frames.iter().find(|f| f.get("name").and_then(B::as_str) == Some("risky")).expect("a frame of risky");
    assert_eq!(risky.get("file").and_then(B::as_str), Some("<nrepl>"));
    assert_eq!(risky.get("line").and_then(B::as_int), Some(1));
    assert!(risky.get("column").and_then(B::as_int).is_some());
    // The inspector on the condition.
    let r = c.request(vec![("op", B::str("techne-debug-inspect")), ("debug-id", paused.get("debug-id").unwrap().clone())]);
    assert!(field(&r, "value").concat().contains("boom"), "{r:?}");
    // While paused: evaluation and inspection still work.
    assert_eq!(field(&c.eval("(* 6 7)"), "value"), ["42"]);
    let r = c.request(vec![("op", B::str("techne-inspect")), ("code", B::str("(vector 1 2)"))]);
    assert_eq!(field(&r, "title"), ["vector of 2 elements"]);
    // Choose use-value with an argument: the evaluation continues.
    let debug_id = paused.get("debug-id").unwrap().clone();
    let r = c.request(vec![
        ("op", B::str("techne-debug-restart")),
        ("debug-id", debug_id.clone()),
        ("restart", B::Int(0)),
        ("args", B::str("(* 10 4)")),
    ]);
    assert!(has_status(&r, "done"));
    let r = c.until_done(&id);
    assert_eq!(field(&r, "value"), ["(40 after)"]);
    // Its end was announced.
    assert!(r.iter().any(|m| statuses(m).contains(&"techne-debug-end".to_string()) && m.get("debug-id") == Some(&debug_id)), "{r:?}");
    // A stale debugger id is refused.
    let r = c.request(vec![("op", B::str("techne-debug-abort")), ("debug-id", debug_id)]);
    assert!(has_status(&r, "no-debugger"));
    // Abort: the error comes back as an ordinary eval error.
    let (id, paused) = debug_eval(&mut c, "(list (risky 6))");
    c.request(vec![("op", B::str("techne-debug-abort")), ("debug-id", paused.get("debug-id").unwrap().clone())]);
    let r = c.until_done(&id);
    assert!(has_status(&r, "eval-error") && field(&r, "err").concat().contains("boom 6"), "{r:?}");
    // An interrupt stops a paused evaluation where it waits.
    let (id, _) = debug_eval(&mut c, "(risky 7)");
    c.request(vec![("op", B::str("interrupt")), ("interrupt-id", B::str(&id))]);
    let r = c.until_done(&id);
    assert!(has_status(&r, "interrupted"), "{r:?}");
    assert!(r.iter().any(|m| statuses(m).contains(&"techne-debug-end".to_string())), "{r:?}");
    // Errors without restarts do not pause.
    let r = c.request(vec![("op", B::str("eval")), ("code", B::str("(car 1)")), ("techne-debug", B::Int(1))]);
    assert!(has_status(&r, "eval-error"));
    // Evaluations are tasks of their own: two wait in their debuggers, each
    // for its own choice, while others run, an interrupted one included;
    // a choice reaches only its debugger, in any order.
    let (first, paused) = debug_eval(&mut c, "(list (risky 9) 'first)");
    let first_id = paused.get("debug-id").unwrap().clone();
    let (second, paused) = debug_eval(&mut c, "(list (risky 10) 'second)");
    let second_id = paused.get("debug-id").unwrap().clone();
    let looping = c.send(vec![("op", B::str("eval")), ("code", B::str("(let loop () (loop))"))]);
    std::thread::sleep(Duration::from_millis(100));
    assert_eq!(field(&c.eval("(* 6 7)"), "value"), ["42"]);
    c.request(vec![("op", B::str("interrupt")), ("interrupt-id", B::str(&looping))]);
    assert!(has_status(&c.until_done(&looping), "interrupted"));
    c.request(vec![("op", B::str("techne-debug-restart")), ("debug-id", second_id), ("restart", B::Int(1)), ("args", B::str(""))]);
    assert_eq!(field(&c.until_done(&second), "value"), ["(skipped second)"]);
    c.request(vec![("op", B::str("techne-debug-restart")), ("debug-id", first_id), ("restart", B::Int(0)), ("args", B::str("5"))]);
    assert_eq!(field(&c.until_done(&first), "value"), ["(5 first)"]);
    // A restart's index is checked: the debugger still waits.
    let (id, paused) = debug_eval(&mut c, "(risky 13)");
    let debug_id = paused.get("debug-id").unwrap().clone();
    let r = c.request(vec![("op", B::str("techne-debug-restart")), ("debug-id", debug_id.clone()), ("restart", B::Int(9))]);
    assert!(has_status(&r, "no-restart"), "{r:?}");
    c.request(vec![("op", B::str("techne-debug-abort")), ("debug-id", debug_id)]);
    assert!(has_status(&c.until_done(&id), "eval-error"));
    // Killed while its debugger waits: the debugger goes with it.
    let id = c.send(vec![("op", B::str("eval")), ("code", B::str("(define me (current-task)) (car 1)")), ("techne-debug", B::Int(2))]);
    let paused = c.next_for(&id);
    let debug_id = paused.get("debug-id").unwrap().clone();
    c.eval("(task-kill me)");
    let r = c.until_done(&id);
    assert!(r.iter().any(|m| statuses(m).contains(&"techne-debug-end".to_string()) && m.get("debug-id") == Some(&debug_id)), "{r:?}");
    assert!(has_status(&r, "eval-error"), "{r:?}");
    let r = c.request(vec![("op", B::str("techne-debug-inspect")), ("debug-id", debug_id.clone())]);
    assert!(has_status(&r, "no-debugger"), "{r:?}");
    assert!(has_status(&c.request(vec![("op", B::str("techne-debug-abort")), ("debug-id", debug_id)]), "no-debugger"));
    // An evaluation that waits holds up no other.
    let slow = c.send(vec![("op", B::str("eval")), ("code", B::str("(sleep 300) 'slow"))]);
    let start = Instant::now();
    assert_eq!(field(&c.eval("'quick"), "value"), ["quick"]);
    assert!(start.elapsed() < Duration::from_millis(250), "{:?}", start.elapsed());
    assert_eq!(field(&c.until_done(&slow), "value"), ["slow"]);
    // A huge line or column is clamped, not padded out.
    let r = c.request(vec![("op", B::str("eval")), ("code", B::str("'far")), ("line", B::Int(i64::MAX)), ("column", B::Int(i64::MAX))]);
    assert_eq!(field(&r, "value"), ["far"]);
    // With "techne-debug": 2 every error pauses, with the evaluation's
    // `retry`: redefine, retry, and the evaluation goes on.
    c.eval("(define (shaky) (car 1))");
    let id = c.send(vec![("op", B::str("eval")), ("code", B::str("(list (shaky) 'done)")), ("techne-debug", B::Int(2))]);
    let paused = c.next_for(&id);
    assert!(statuses(&paused).contains(&"techne-debug".to_string()), "{paused:?}");
    let Some(B::List(restarts)) = paused.get("restarts") else { panic!() };
    assert_eq!(restarts.len(), 1);
    c.eval("(define (shaky) 'fixed)");
    c.request(vec![("op", B::str("techne-debug-restart")), ("debug-id", paused.get("debug-id").unwrap().clone()), ("restart", B::Int(0))]);
    assert_eq!(field(&c.until_done(&id), "value"), ["(fixed done)"]);
    // A client that disappears while paused does not block the server.
    let mut gone = Client::connect(&server);
    debug_eval(&mut gone, "(risky 8)");
    drop(gone);
    assert_eq!(field(&c.eval("(+ 1 1)"), "value"), ["2"]);
}

/// Tracing uses ordinary output messages, belonging to the call's request,
/// not to the connection that installed the wrapper. No new wire operation.
#[test]
fn tracing_streams_and_preserves_the_live_debugger() {
    let server = server();
    let mut a = Client::connect(&server);
    let mut b = Client::connect(&server);
    let setup = a.eval(
        "(import (techne debug))
         (define (traced x)
           (restart-case (if (number? x) (+ x 1) (error \"trace failure\"))
             (use-value (v) v)))
         (trace traced)",
    );
    assert!(!has_status(&setup, "eval-error"), "{setup:?}");
    let r = a.eval("(traced 4)");
    assert_eq!(field(&r, "value"), ["5"]);
    let output = field(&r, "out").concat();
    assert!(output.contains("; trace ") && output.contains("phase call") && output.contains("phase return"), "{r:?}");
    let r = b.eval("(traced 8)");
    assert_eq!(field(&r, "value"), ["9"]);
    assert!(field(&r, "out").concat().contains("; trace "), "{r:?}");
    assert!(field(&a.eval("'unrelated"), "out").is_empty());
    let r = b.eval("(parameterize ((current-trace-log #f)) (traced 9))");
    assert_eq!(field(&r, "value"), ["10"]);
    assert!(field(&r, "out").is_empty());

    let id = a.send(vec![("op", B::str("eval")), ("code", B::str("(traced 'fail)")), ("techne-debug", B::Int(2))]);
    let mut output = String::new();
    let paused = loop {
        let msg = a.next_for(&id);
        if let Some(text) = msg.get("out").and_then(B::as_str) {
            output.push_str(text);
        }
        if has_status(std::slice::from_ref(&msg), "techne-debug") {
            break msg;
        }
        assert!(!has_status(std::slice::from_ref(&msg), "done"), "{msg:?}");
    };
    assert!(output.contains("phase condition"), "{output}");
    assert_eq!(field(&b.eval("(traced 10)"), "value"), ["11"]);
    a.request(vec![
        ("op", B::str("techne-debug-restart")),
        ("debug-id", paused.get("debug-id").unwrap().clone()),
        ("restart", B::Int(0)),
        ("args", B::str("41")),
    ]);
    let r = a.until_done(&id);
    assert_eq!(field(&r, "value"), ["41"]);
    assert!(field(&r, "out").concat().contains("phase return"), "{r:?}");

    let r = a.eval(
        "(parameterize ((current-trace-log (make-trace-log #:limit 3)))
           (do ((i 0 (+ i 1))) ((= i 100)) (traced i)))",
    );
    assert!(!has_status(&r, "eval-error"), "{r:?}");
    let output = field(&r, "out").concat();
    assert_eq!(output.matches("trace limit reached").count(), 1, "{output}");
    assert_eq!(output.lines().count(), 4, "{output}");
    a.eval("(untrace traced)");
    assert!(field(&b.eval("(traced 1)"), "out").is_empty());
    let refused = a.eval("(trace +)");
    assert!(has_status(&refused, "eval-error"), "{refused:?}");
    assert_eq!(field(&a.eval("(trace)"), "value"), ["()"]);
}

#[test]
fn inspector() {
    let server = server();
    let mut c = Client::connect(&server);
    c.eval("(define-record-type point (make-point x y) point? (x point-x) (y point-y))");
    let inspect = |c: &mut Client, fields: Vec<(&str, B)>| {
        let r = c.request(fields);
        let parts = match r[0].get("parts") {
            Some(B::List(ps)) => ps
                .iter()
                .map(|p| match p {
                    B::List(lv) => (lv[0].as_str().unwrap().to_string(), lv[1].as_str().unwrap().to_string()),
                    _ => panic!(),
                })
                .collect(),
            _ => Vec::new(),
        };
        (field(&r, "title").concat(), parts, r[0].get("depth").and_then(B::as_int))
    };
    let (title, parts, depth) =
        inspect(&mut c, vec![("op", B::str("techne-inspect")), ("code", B::str("(list (make-point 1 2) (vector 'a \"b\"))"))]);
    assert_eq!((title.as_str(), depth), ("list of 2 elements", Some(1)));
    assert_eq!(parts[1], ("1".to_string(), "#(a \"b\")".to_string()));
    let (title, parts, depth) = inspect(&mut c, vec![("op", B::str("techne-inspect-part")), ("index", B::Int(0))]);
    assert_eq!((title.as_str(), depth), ("record point", Some(2)));
    assert_eq!(parts, [("x".to_string(), "1".to_string()), ("y".to_string(), "2".to_string())]);
    let (title, _, depth) = inspect(&mut c, vec![("op", B::str("techne-inspect-pop"))]);
    assert_eq!((title.as_str(), depth), ("list of 2 elements", Some(1)));
    // Procedures show their signature, documentation and captured values.
    c.eval("(define (adder n) \"Add N.\" (lambda (x) (+ x n)))");
    let (title, parts, _) = inspect(&mut c, vec![("op", B::str("techne-inspect")), ("code", B::str("adder"))]);
    assert_eq!(title, "procedure adder");
    assert!(
        parts.contains(&("parameters".to_string(), "\"(n)\"".to_string()))
            && parts.contains(&("documentation".to_string(), "\"Add N.\"".to_string()))
    );
    let (_, parts, _) = inspect(&mut c, vec![("op", B::str("techne-inspect")), ("code", B::str("(adder 5)"))]);
    assert!(parts.contains(&("captured 1".to_string(), "5".to_string())), "{parts:?}");
    // Hash tables by entry.
    let (title, parts, _) = inspect(
        &mut c,
        vec![("op", B::str("techne-inspect")), ("code", B::str("(let ((h (make-hash-table))) (hash-table-set! h 'k 9) h)"))],
    );
    assert_eq!((title.as_str(), parts), ("hash table of 1 entries", vec![("k".to_string(), "9".to_string())]));
}

#[test]
fn sessions_in_modules() {
    let dir = std::env::temp_dir().join(format!("techne-nrepl-modules-{}-{}", std::process::id(), rand_suffix()));
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("a.scm"), "(define (greet) \"Greeting of a.\" \"a\")").unwrap();
    std::fs::write(dir.join("b.scm"), "(define (greet) \"b\")").unwrap();
    let a = dir.join("a.scm").canonicalize().unwrap().to_string_lossy().into_owned();
    let b = dir.join("b.scm").canonicalize().unwrap().to_string_lossy().into_owned();
    let server = server();
    let mut one = Client::connect(&server);
    let mut two = Client::connect(&server);
    let eval_ns =
        |c: &mut Client, code: &str, ns: &str| c.request(vec![("op", B::str("eval")), ("code", B::str(code)), ("ns", B::str(ns))]);

    // An `ns` names a file's module (loaded on first use); replies say where.
    let r = eval_ns(&mut one, "(greet)", &a);
    assert_eq!((field(&r, "value"), field(&r, "ns")), (vec!["\"a\"".to_string()], vec![a.clone()]));
    assert_eq!(field(&eval_ns(&mut two, "(greet)", &b), "value"), ["\"b\""]);
    // Each session stays in its module: redefining in one leaves the other.
    one.eval("(define (greet) \"Second greeting of a.\" \"a2\")");
    assert_eq!(field(&one.eval("(greet)"), "value"), ["\"a2\""]);
    assert_eq!(field(&two.eval("(greet)"), "value"), ["\"b\""]);

    // Completion and lookup follow the session's module, or an `ns`.
    let complete = |c: &mut Client, ns: Option<&str>| {
        let mut req = vec![("op", B::str("completions")), ("prefix", B::str("gree"))];
        if let Some(ns) = ns {
            req.push(("ns", B::str(ns)));
        }
        let r = c.request(req);
        match r[0].get("completions") {
            Some(B::List(l)) => l.iter().filter_map(|d| d.get("candidate").and_then(B::as_str).map(str::to_string)).collect::<Vec<_>>(),
            _ => panic!("{r:?}"),
        }
    };
    assert_eq!(complete(&mut one, None), ["greet"]);
    let mut three = Client::connect(&server);
    assert!(complete(&mut three, None).is_empty(), "greet is not in user");
    assert_eq!(complete(&mut three, Some(&b)), ["greet"]);
    let info = two.request(vec![("op", B::str("info")), ("sym", B::str("greet"))]);
    assert_eq!(field(&info, "file"), std::slice::from_ref(&b));
    let info = three.request(vec![("op", B::str("eldoc")), ("sym", B::str("greet")), ("ns", B::str(&a))]);
    assert_eq!(field(&info, "docstring"), ["Second greeting of a."]);

    // in-module switches a session for later evaluations.
    let r = three.eval(&format!("(in-module {a:?})"));
    assert!(has_status(&r, "done") && !has_status(&r, "error"), "{r:?}");
    let r = three.eval("(greet)");
    assert_eq!((field(&r, "value"), field(&r, "ns")), (vec!["\"a2\"".to_string()], vec![a.clone()]));
    let r = eval_ns(&mut three, "1", "no-such-module.scm");
    assert!(has_status(&r, "namespace-not-found"), "{r:?}");
}

#[test]
fn exit_does_not_end_the_server() {
    let server = server();
    let mut c = Client::connect(&server);
    let r = c.eval("(exit 3)");
    assert!(field(&r, "err").iter().any(|e| e.contains("not granted")), "{r:?}");
    assert_eq!(field(&c.eval("(+ 1 2)"), "value"), ["3"]);
}

enum VmCmd {
    StageAndPublish(std::path::PathBuf, std::sync::mpsc::Sender<(u32, u32, usize)>),
    SetDefaultModule(u32, std::sync::mpsc::Sender<()>),
    Retire(u32, std::sync::mpsc::Sender<usize>),
    Collect(std::sync::mpsc::Sender<usize>),
    PollPaused(bool, std::sync::mpsc::Sender<()>),
    WaitWakeAndPoll(std::sync::mpsc::Sender<()>),
    EvalIn(u32, String, std::sync::mpsc::Sender<()>),
    CheckHealthy(std::sync::mpsc::Sender<Option<String>>),
    Stop,
}

struct ModuleHarness {
    port: u16,
    cmd_tx: std::sync::mpsc::Sender<VmCmd>,
    vm_thread: Option<std::thread::JoinHandle<()>>,
}

impl ModuleHarness {
    fn start() -> Self {
        use techne_vm::vm::{Capability, Grants, Vm};

        let (cmd_tx, cmd_rx) = std::sync::mpsc::channel();
        let (port_tx, port_rx) = std::sync::mpsc::channel();
        let vm_thread = std::thread::spawn(move || {
            let mut vm = Vm::with_grants(Grants::ALL.without(Capability::HostControl));
            techne_node::install(&mut vm).expect("node library");
            let (wake_tx, wake_rx) = std::sync::mpsc::channel();
            let server = techne_node::nrepl::Server::install(&mut vm, move || {
                let _ = wake_tx.send(());
            })
            .expect("nREPL helpers");
            let remote = server.remote();
            std::thread::spawn(move || {
                let _ = remote.serve("127.0.0.1:0", |addr| {
                    let _ = port_tx.send(addr.port());
                });
            });
            let mut paused = false;
            loop {
                if !paused {
                    while server.poll(&mut vm) {}
                    let _ = vm.run_tasks_for(Duration::from_millis(10));
                    server.reap(&mut vm);
                }
                match cmd_rx.recv_timeout(Duration::from_millis(5)) {
                    Ok(VmCmd::StageAndPublish(path, reply)) => {
                        let (module, generation) = vm.stage_package(&path).expect("stage package");
                        vm.publish_staged();
                        let _ = reply.send((module, generation, vm.live_modules()));
                    }
                    Ok(VmCmd::SetDefaultModule(module, reply)) => {
                        let mref = vm.module_ref(module).expect("live default module");
                        server.set_module(mref);
                        let _ = reply.send(());
                    }
                    Ok(VmCmd::Retire(generation, reply)) => {
                        vm.retire_generation(generation);
                        let _ = reply.send(vm.live_modules());
                    }
                    Ok(VmCmd::Collect(reply)) => {
                        vm.full_collect();
                        let _ = reply.send(vm.live_modules());
                    }
                    Ok(VmCmd::PollPaused(value, reply)) => {
                        paused = value;
                        if value {
                            while wake_rx.try_recv().is_ok() {}
                        }
                        let _ = reply.send(());
                    }
                    Ok(VmCmd::WaitWakeAndPoll(reply)) => {
                        wake_rx.recv_timeout(Duration::from_secs(5)).expect("job wake");
                        while server.poll(&mut vm) {}
                        let _ = reply.send(());
                    }
                    Ok(VmCmd::EvalIn(module, code, reply)) => {
                        vm.eval_in(module, "<test>", &code).expect("eval_in");
                        let _ = reply.send(());
                    }
                    Ok(VmCmd::CheckHealthy(reply)) => {
                        let _ = reply.send(vm.poisoned().map(str::to_string));
                    }
                    Ok(VmCmd::Stop) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
                }
            }
        });
        let port = port_rx.recv().unwrap();
        Self { port, cmd_tx, vm_thread: Some(vm_thread) }
    }

    fn stage_and_publish(&self, path: &std::path::Path) -> (u32, u32, usize) {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::StageAndPublish(path.to_path_buf(), tx)).unwrap();
        rx.recv().unwrap()
    }

    fn set_default_module(&self, module: u32) {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::SetDefaultModule(module, tx)).unwrap();
        rx.recv().unwrap();
    }

    fn retire(&self, generation: u32) -> usize {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::Retire(generation, tx)).unwrap();
        rx.recv().unwrap()
    }

    fn collect(&self) -> usize {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::Collect(tx)).unwrap();
        rx.recv().unwrap()
    }

    fn set_paused(&self, paused: bool) {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::PollPaused(paused, tx)).unwrap();
        rx.recv().unwrap();
    }

    fn wait_wake_and_poll(&self) {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::WaitWakeAndPoll(tx)).unwrap();
        rx.recv().unwrap();
    }

    fn eval_in(&self, module: u32, code: &str) {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::EvalIn(module, code.to_string(), tx)).unwrap();
        rx.recv().unwrap();
    }

    fn assert_healthy(&self) {
        let (tx, rx) = std::sync::mpsc::channel();
        self.cmd_tx.send(VmCmd::CheckHealthy(tx)).unwrap();
        assert_eq!(rx.recv().unwrap(), None, "world should remain healthy");
    }
}

impl Drop for ModuleHarness {
    fn drop(&mut self) {
        let _ = self.cmd_tx.send(VmCmd::Stop);
        if let Some(handle) = self.vm_thread.take() {
            handle.join().unwrap();
        }
    }
}

fn assert_stale_module(c: &mut Client, phase: &str) {
    for req in [
        vec![("op", B::str("techne-inspect")), ("code", B::str("tag"))],
        vec![("op", B::str("eval")), ("code", B::str("tag"))],
        vec![("op", B::str("completions")), ("prefix", B::str("ta"))],
        vec![("op", B::str("info")), ("sym", B::str("tag"))],
    ] {
        let op = req[0].1.as_str().unwrap().to_string();
        let r = c.request(req);
        assert!(has_status(&r, "error") && has_status(&r, "namespace-not-found"), "{phase} {op}: {r:?}");
        assert!(field(&r, "err").concat().contains("no longer live"), "{phase} {op}: {r:?}");
        assert!(field(&r, "value").is_empty(), "{phase} {op}: {r:?}");
    }
}

fn write_pkg(dir: &std::path::Path, name: &str, body: &str) -> (std::path::PathBuf, String) {
    let pkg = dir.join(name);
    std::fs::create_dir_all(&pkg).unwrap();
    let main = pkg.join("main.scm");
    std::fs::write(&main, body).unwrap();
    let canonical = main.canonicalize().unwrap().to_string_lossy().into_owned();
    (main, canonical)
}

#[test]
fn retired_collected_or_reused_session_module_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let (a_main, a_name) = write_pkg(dir.path(), "pkg-a", "(define tag \"pkg-a\")\n");
    let (b_main, b_name) = write_pkg(dir.path(), "pkg-b", "(define tag \"pkg-b\")\n");

    let h = ModuleHarness::start();
    let mut c = Client::connect_port(h.port);

    // Stage pkg-a and select it as the session's module.
    let (slot_a, gen_a, live_with_a) = h.stage_and_publish(&a_main);

    let r = c.request(vec![("op", B::str("eval")), ("code", B::str("tag")), ("ns", B::str(&a_name))]);
    assert_eq!((field(&r, "value"), field(&r, "ns")), (vec!["\"pkg-a\"".to_string()], vec![a_name]));
    let r = c.request(vec![("op", B::str("techne-inspect")), ("code", B::str("tag"))]);
    assert_eq!(field(&r, "value"), ["\"pkg-a\""], "{r:?}");

    // Retired, before GC.
    h.retire(gen_a);
    assert_stale_module(&mut c, "retired");

    // Collected (slot freed).
    let live_after_gc = h.collect();
    assert!(live_after_gc < live_with_a, "expected retired module slot to be reclaimed: {live_after_gc} vs {live_with_a}");
    assert_stale_module(&mut c, "collected");

    // Reused by a brand-new module occupying the exact same slot.
    let (slot_b, _gen_b, _live_with_b) = h.stage_and_publish(&b_main);
    assert_eq!(slot_b, slot_a, "expected pkg-b to reuse freed slot {slot_a}");
    assert_stale_module(&mut c, "slot-reused");

    // Explicitly selecting pkg-b recovers cleanly and sees pkg-b.
    let r = c.request(vec![("op", B::str("eval")), ("code", B::str("tag")), ("ns", B::str(&b_name))]);
    assert_eq!((field(&r, "value"), field(&r, "ns")), (vec!["\"pkg-b\"".to_string()], vec![b_name]));
    let r = c.request(vec![("op", B::str("techne-inspect")), ("code", B::str("tag"))]);
    assert_eq!(field(&r, "value"), ["\"pkg-b\""], "{r:?}");

    h.assert_healthy();
}

#[test]
fn retired_collected_or_reused_default_module_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let (a_main, _a_name) = write_pkg(dir.path(), "pkg-a", "(define tag \"pkg-a\")\n");
    let (b_main, _b_name) = write_pkg(dir.path(), "pkg-b", "(define tag \"pkg-b\")\n");

    let h = ModuleHarness::start();
    let (slot_a, gen_a, live_with_a) = h.stage_and_publish(&a_main);
    h.set_default_module(slot_a);

    let mut initial = Client::connect_port(h.port);
    let r = initial.eval("tag");
    assert_eq!(field(&r, "value"), ["\"pkg-a\""], "{r:?}");

    h.retire(gen_a);
    let mut retired = Client::connect_port(h.port);
    assert_stale_module(&mut retired, "default-retired");

    let live_after_gc = h.collect();
    assert!(live_after_gc < live_with_a, "expected retired default module slot to be reclaimed: {live_after_gc} vs {live_with_a}");
    let mut collected = Client::connect_port(h.port);
    assert_stale_module(&mut collected, "default-collected");

    let (slot_b, _gen_b, _live_with_b) = h.stage_and_publish(&b_main);
    assert_eq!(slot_b, slot_a, "expected pkg-b to reuse freed slot {slot_a}");
    let mut reused = Client::connect_port(h.port);
    assert_stale_module(&mut reused, "default-reused");

    h.assert_healthy();
}

#[test]
fn module_retired_between_admission_and_start_is_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let (a_main, a_name) = write_pkg(dir.path(), "pkg-a", "(define tag \"pkg-a\")\n");
    let (b_main, _b_name) = write_pkg(dir.path(), "pkg-b", "(define tag \"pkg-b\")\n");

    let h = ModuleHarness::start();
    let (slot_a, gen_a, live_with_a) = h.stage_and_publish(&a_main);
    let mut c = Client::connect_port(h.port);

    // Pause the VM loop after selecting pkg-a so the next eval is admitted by
    // poll() without running its first task step yet.
    let r = c.request(vec![("op", B::str("eval")), ("code", B::str("tag")), ("ns", B::str(&a_name))]);
    assert_eq!(field(&r, "value"), ["\"pkg-a\""], "{r:?}");

    h.set_paused(true);
    let id = c.send(vec![("op", B::str("eval")), ("code", B::str("tag"))]);
    h.wait_wake_and_poll();

    // Retire, collect, and reuse pkg-a's slot before the admitted task runs.
    h.retire(gen_a);
    let live_after_gc = h.collect();
    assert!(live_after_gc < live_with_a, "expected retired module slot to be reclaimed: {live_after_gc} vs {live_with_a}");
    let (slot_b, _gen_b, _live_with_b) = h.stage_and_publish(&b_main);
    assert_eq!(slot_b, slot_a, "expected pkg-b to reuse freed slot {slot_a}");

    h.set_paused(false);
    let r = c.until_done(&id);
    assert!(has_status(&r, "error") && has_status(&r, "namespace-not-found"), "{r:?}");
    assert!(field(&r, "err").concat().contains("no longer live"), "{r:?}");
    assert!(field(&r, "value").is_empty(), "{r:?}");

    h.assert_healthy();
}

#[test]
fn module_retired_mid_eval_keeps_session_stale_and_in_module_switches() {
    let dir = tempfile::tempdir().unwrap();
    let (a_main, a_name) = write_pkg(dir.path(), "pkg-a", "(define tag \"pkg-a-v1\")\n(define ch (make-channel 1))\n");
    let (b_main, b_name) = write_pkg(dir.path(), "pkg-b", "(define tag \"pkg-b\")\n");

    let h = ModuleHarness::start();
    let (slot_a, gen_a, _live_with_a) = h.stage_and_publish(&a_main);
    let (_slot_b, _gen_b, _live_with_b) = h.stage_and_publish(&b_main);
    let mut c = Client::connect_port(h.port);

    let r = c.request(vec![("op", B::str("eval")), ("code", B::str("tag")), ("ns", B::str(&a_name))]);
    assert_eq!(field(&r, "value"), ["\"pkg-a-v1\""], "{r:?}");

    // Start an eval that blocks in pkg-a v1.
    let id = c.send(vec![("op", B::str("eval")), ("code", B::str("(begin (display \"ready\") (channel-recv ch) tag)"))]);
    loop {
        let msg = c.next_for(&id);
        if msg.get("out").and_then(B::as_str) == Some("ready") {
            break;
        }
    }

    // Retire v1 and publish v2 under the exact same canonical path name while
    // the eval is still running in v1.
    h.retire(gen_a);
    std::fs::write(&a_main, "(define tag \"pkg-a-v2\")\n").unwrap();
    let (slot_a2, _gen_a2, _live_with_a2) = h.stage_and_publish(&a_main);
    assert_ne!(slot_a2, slot_a, "v2 must occupy a different slot while v1 is pinned");

    // Unblock v1 and verify the in-flight eval completes with v1's binding.
    h.eval_in(slot_a, "(channel-send ch 'go)");
    let r = c.until_done(&id);
    assert_eq!(field(&r, "value"), ["\"pkg-a-v1\""], "{r:?}");

    // The session must remain stale rather than silently switching to v2 or user.
    assert_stale_module(&mut c, "mid-eval-retired");

    // Explicitly switching with (in-module ...) inside an eval updates the session.
    let switch_code = format!("(in-module \"{b_name}\")");
    let r = c.request(vec![("op", B::str("eval")), ("code", B::str(&switch_code)), ("ns", B::str(&a_name))]);
    assert!(has_status(&r, "done") && !has_status(&r, "error"), "{r:?}");
    let r = c.eval("tag");
    assert_eq!((field(&r, "value"), field(&r, "ns")), (vec!["\"pkg-b\"".to_string()], vec![b_name]), "{r:?}");

    h.assert_healthy();
}

#[test]
fn eval_reply_is_delivered_after_client_half_close() {
    let s = server();
    let mut stream = TcpStream::connect(("127.0.0.1", s.port)).unwrap();
    stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
    let mut bytes = Vec::new();
    dict(vec![("op", B::str("eval")), ("id", B::str("hc-1")), ("code", B::str("(begin (sleep 50) (+ 20 22))"))]).encode(&mut bytes);
    stream.write_all(&bytes).unwrap();
    stream.shutdown(std::net::Shutdown::Write).unwrap();

    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).unwrap();
    let mut rest = raw.as_slice();
    let mut msgs = Vec::new();
    while let Some((msg, used)) = parse(rest).unwrap() {
        msgs.push(msg);
        rest = &rest[used..];
    }
    assert!(rest.is_empty(), "trailing unparsed bytes: {rest:?}");
    assert_eq!(field(&msgs, "value"), ["42"], "{msgs:?}");
    assert!(has_status(&msgs, "done"), "{msgs:?}");
}
