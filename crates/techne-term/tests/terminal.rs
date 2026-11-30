//! The terminal frontend headless: bytes as a terminal sends them go
//! through `Term` to a runtime, and its snapshots come back as cells.

use std::{sync::mpsc, time::Duration};

use techne_editor::{
    host::{Event, File, Host},
    present::{Color, Highlight, Input, Output, Snapshot, Style as FaceStyle, Weight},
    runtime::Runtime,
};
use techne_term::{Depth, Grid, Style, Term};

/// A cell style's colours, as the faces' palette has them.
fn fg(s: Style) -> Option<[u8; 3]> {
    s.fg.map(|c| c.rgb)
}
fn bg(s: Style) -> Option<[u8; 3]> {
    s.bg.map(|c| c.rgb)
}
const TEXT: [u8; 3] = [0xcd, 0xd6, 0xf4];
const SURFACE: [u8; 3] = [0x45, 0x47, 0x5a];
use techne_text::Document;

/// A terminal frontend and its runtime in one thread.
struct Tty {
    rt: Runtime,
    term: Term,
    grid: Grid,
}

/// The terminal's answers to the startup queries.
const KITTY: &[u8] = b"\x1b[?0u\x1b[?62;22c";
const LEGACY: &[u8] = b"\x1b[?62;22c";

impl Tty {
    /// A terminal on a *scratch* of `text`, without the gutter (the
    /// tests of the gutter turn it on).
    fn new(text: &str, cols: usize, rows: usize) -> Tty {
        Tty::with_gutter(text, cols, rows, false)
    }

    fn with_gutter(text: &str, cols: usize, rows: usize, gutter: bool) -> Tty {
        let mut rt = Runtime::with_document(Document::new(text), "emacs").unwrap();
        if !gutter {
            rt.eval("(set-option! 'line-numbers #f #:mode 'scheme-mode) (set-option! 'eob-marker #f #:mode 'scheme-mode)").unwrap();
        }
        let mut term = Term::new(cols, rows);
        term.set_depth(Depth::Ansi16);
        let bindings = rt.bindings();
        term.output(Output::Snapshot(Box::new(rt.snapshot())));
        let mut tty = Tty { grid: term.draw(), rt, term };
        let report = tty.term.output(Output::Bindings(bindings));
        tty.run(report.into_iter().collect());
        tty
    }

    /// What the terminal sends, then the screen updated.
    fn send(&mut self, bytes: &[u8]) {
        let inputs = self.term.feed(bytes);
        self.run(inputs);
    }

    fn run(&mut self, mut inputs: Vec<Input>) {
        while !inputs.is_empty() {
            for i in inputs.drain(..) {
                self.rt.handle(i);
            }
            inputs.extend(self.term.output(Output::Snapshot(Box::new(self.rt.snapshot()))));
            if let Some(text) = self.rt.clipboard_out() {
                self.term.output(Output::Clipboard(text));
            }
        }
        self.grid = self.term.draw();
    }

    /// The runtime's state now, drawn.
    fn redraw(&mut self) {
        let inputs = self.term.output(Output::Snapshot(Box::new(self.rt.snapshot())));
        self.run(inputs);
        self.grid = self.term.draw();
    }

    fn echo(&self) -> String {
        self.grid.row_text(self.grid.rows - 1)
    }

    fn styles(&self, row: usize) -> Vec<Style> {
        (0..self.grid.cols).map(|c| self.grid.cell(row, c).style).collect()
    }
}

/// A left click (press and release) on a zero-based cell.
fn click(col: usize, row: usize, shift: bool) -> Vec<u8> {
    let b = if shift { 4 } else { 0 };
    format!("\x1b[<{b};{};{}M\x1b[<{b};{};{}m", col + 1, row + 1, col + 1, row + 1).into_bytes()
}

#[test]
fn version_control_sections_in_the_terminal_grid() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("cache.scm");
    let init = std::process::Command::new("git").current_dir(dir.path()).args(["init", "-q", "-b", "topic/cache"]).output().unwrap();
    assert!(init.status.success());
    std::fs::write(&path, "(define cache 0)\n(define limit 1)\n").unwrap();
    let state = tempfile::tempdir().unwrap();
    let mut rt = Runtime::open(&path, &state.path().join("journal"), "emacs").unwrap().0;
    let mut term = Term::new(72, 24);
    term.output(Output::Snapshot(Box::new(rt.snapshot())));
    let bindings = term.output(Output::Bindings(rt.bindings()));
    let mut t = Tty { grid: term.draw(), rt, term };
    t.run(bindings.into_iter().collect());
    t.send(KITTY);
    t.send(b"\x18vd");
    let screen = |t: &Tty| (0..t.grid.rows).map(|row| t.grid.row_text(row)).collect::<Vec<_>>().join("\n");
    let start = std::time::Instant::now();
    while !screen(&t).contains("▾ Untracked files (1)") {
        t.rt.run_tasks(Duration::from_millis(5)).unwrap();
        t.redraw();
        assert!(start.elapsed() < Duration::from_secs(15), "{}", screen(&t));
    }
    assert!(screen(&t).contains("\n  ▸ cache.scm"), "{}", screen(&t));
    assert!(screen(&t).contains("? all commands"), "{}", screen(&t));
    t.send(b"n\t");
    assert!(screen(&t).contains("▸ Untracked files (1)"), "{}", screen(&t));
    assert!(!screen(&t).contains("\n  ▸ cache.scm"), "{}", screen(&t));
    // A menu shows below the status, its keys in columns.
    t.send(b"c");
    assert!(screen(&t).contains("c  Commit") && screen(&t).contains("Arguments"), "{}", screen(&t));
    println!("Commit menu grid:\n{}", screen(&t));
    t.send(b"\x07");
    println!("Folded VC grid:\n{}", screen(&t));
    t.send(b"\tn\t");
    let start = std::time::Instant::now();
    let (row, sign) = loop {
        if let Some(found) = (0..t.grid.rows).find_map(|row| t.grid.row_text(row).find("+(define cache 0)").map(|col| (row, col))) {
            break found;
        }
        t.rt.run_tasks(Duration::from_millis(5)).unwrap();
        t.redraw();
        assert!(start.elapsed() < Duration::from_secs(15), "{}", screen(&t));
    };
    assert_eq!(sign, 0, "an inline patch starts at the pane's left edge");
    let styles = t.styles(row);
    assert_ne!(fg(styles[sign]), fg(styles[sign + 2]), "the sign and the Scheme keyword keep their own foregrounds");
    assert_eq!(bg(styles[sign]), Some([0x22, 0x35, 0x2d]));
    assert_eq!(bg(styles[sign + 2]), bg(styles[sign]));
    assert_eq!(bg(*styles.last().unwrap()), bg(styles[sign]), "the band extends to the edge");
    println!("Open VC grid:\n{}", screen(&t));
}

#[test]
fn jj_hunk_selector_in_the_terminal_grid() {
    use std::process::Command;
    if !Command::new("jj").arg("version").output().is_ok_and(|o| o.status.success()) {
        return;
    }
    let dir = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let path = dir.path().join("cache.scm");
    let jj = |args: &[&str]| {
        let o = Command::new("jj").current_dir(dir.path()).args(args).output().unwrap();
        assert!(o.status.success(), "{}", String::from_utf8_lossy(&o.stderr));
    };
    jj(&["git", "init", "--no-colocate"]);
    jj(&["config", "set", "--repo", "user.name", "Terminal Test"]);
    jj(&["config", "set", "--repo", "user.email", "test@example.test"]);
    std::fs::write(&path, "(define cache 0)\n").unwrap();
    jj(&["commit", "-m", "Baseline"]);
    std::fs::write(&path, "(define cache 1)\n").unwrap();
    jj(&["describe", "-m", "Set the cache"]);
    let mut rt = Runtime::open(&path, &state.path().join("journal"), "emacs").unwrap().0;
    let mut term = Term::new(100, 16);
    term.output(Output::Snapshot(Box::new(rt.snapshot())));
    let bindings = term.output(Output::Bindings(rt.bindings()));
    let mut t = Tty { grid: term.draw(), rt, term };
    t.run(bindings.into_iter().collect());
    t.send(KITTY);
    let screen = |t: &Tty| (0..t.grid.rows).map(|row| t.grid.row_text(row)).collect::<Vec<_>>().join("\n");
    for (keys, expected) in [
        (b"\x18vd".as_slice(), "Set the cache"),
        (b"nF", "Files of recorded change"),
        (b"nh", "S split selected hunk"),
        (b"nS", "Description for selected hunk of cache.scm"),
    ] {
        t.send(keys);
        let start = std::time::Instant::now();
        while !screen(&t).contains(expected) {
            t.rt.run_tasks(Duration::from_millis(5)).unwrap();
            t.redraw();
            assert!(start.elapsed() < Duration::from_secs(15), "missing {expected}: {}", screen(&t));
        }
    }
    assert!(screen(&t).contains("+ (define cache 1)") || screen(&t).contains("+(define cache 1)"), "{}", screen(&t));
}

#[test]
fn completing_after_an_incomplete_form_keeps_prior_definitions() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("completion.scm");
    std::fs::write(&path, "(define (greet-everyone) 1)\n(greet-e").unwrap();
    let mut rt = Runtime::open(&path, &dir.path().join("journal"), "emacs").unwrap().0;
    let mut term = Term::new(72, 8);
    term.output(Output::Snapshot(Box::new(rt.snapshot())));
    let bindings = term.output(Output::Bindings(rt.bindings()));
    let mut t = Tty { grid: term.draw(), rt, term };
    t.run(bindings.into_iter().collect());
    t.send(KITTY);
    // End of buffer, evaluate its complete prefix, then complete at point.
    t.send(b"\x1b>\x03\x0b\x1b[105;7u");
    let snapshot = t.rt.snapshot();
    assert_eq!(snapshot.completion.unwrap().rows[0].text(0), "greet-everyone");
    let screen = (0..t.grid.rows).map(|row| t.grid.row_text(row)).collect::<Vec<_>>().join("\n");
    assert_eq!(screen.matches("greet-everyone").count(), 2, "definition and popup:\n{screen}");
    println!("Completion grid:\n{screen}");
}

#[test]
fn chords_a_legacy_terminal_cannot_send_are_reported() {
    let mut t = Tty::new("abc", 140, 5);
    t.send(LEGACY);
    assert_eq!(t.grid.row_text(3).trim_end(), "*scratch*  L1  (scheme)");
    let echo = t.echo();
    assert!(echo.starts_with("Keys this terminal cannot send: C-. (xref-find-references), C-/ (undo), C-; (act-at-point), C-= (expand-region), C-? (redo), C-DEL"), "{echo}");
    // C-/ arrives as C-_, which it shares a byte with; a keymap never sees
    // a C-/ that may not have been typed. C-_ is undo too, as in Emacs.
    t.send(b"x\x1f");
    assert_eq!(t.rt.snapshot().pane().text.to_string(), "abc");
    // Input with no name is reported too.
    t.send(b"\x1b[99~");
    assert!(t.echo().contains("Unrecognized input: \\x1b[99~"), "{}", t.echo());
}

#[test]
fn a_kitty_terminal_sends_every_chord() {
    let mut t = Tty::new("abc", 60, 5);
    t.send(KITTY);
    assert!(t.term.paint().contains("\x1b[>5u"), "the protocol is switched on");
    assert!(!t.echo().contains("cannot send"), "{}", t.echo());
    t.send(b"x\x1b[47;5u");
    assert_eq!(t.rt.snapshot().pane().text.to_string(), "abc", "C-/ undid the x");
    t.send(b"\x1b[47:63;6u");
    assert_eq!(t.rt.snapshot().pane().text.to_string(), "xabc", "C-? redid it");
}

#[test]
fn wide_characters_tabs_and_selections_in_cells() {
    let mut t = Tty::new("a\t名x\nnext", 20, 4);
    assert_eq!(t.grid.row_text(0), "a       名x         ");
    assert_eq!(t.grid.cursor, Some((0, 0)));
    // A click on the second cell of 名 puts the caret before it.
    t.send(&click(9, 0, false));
    assert_eq!(t.rt.snapshot().pane().head(), 2);
    assert_eq!(t.grid.cursor, Some((0, 8)));
    // Shift-click past the end of the next line: the selection covers 名, x,
    // the line break (one cell after the line) and "next".
    t.send(&click(15, 1, true));
    assert_eq!(t.rt.snapshot().pane().selections, [(2, 11)]);
    let selected = |row| (0..20).filter(|&c| bg(t.grid.cell(row, c).style) == Some(SURFACE)).collect::<Vec<_>>();
    assert_eq!(selected(0), [8, 9, 10, 11]);
    assert_eq!(selected(1), [0, 1, 2, 3]);
    assert_eq!(t.grid.cursor, Some((1, 4)));
}

#[test]
fn a_click_is_resolved_against_the_frame_it_was_made_on() {
    let mut t = Tty::new("one two three", 30, 3);
    // Text is inserted at the start, but the screen has not caught up: the
    // click on "two" as shown is a click on the old revision.
    let frame = t.grid.clone();
    t.rt.handle(Input::Key { key: "!".into(), at: std::time::Instant::now() });
    t.term.output(Output::Snapshot(Box::new(t.rt.snapshot())));
    assert_eq!(frame.row_text(0).find("two"), Some(4));
    let inputs = t.term.feed(&click(4, 0, false));
    t.run(inputs);
    let s = t.rt.snapshot();
    assert_eq!(s.pane().text.to_string(), "!one two three");
    assert_eq!(s.pane().head(), 5, "on the t of two in the current text");
}

#[test]
fn scrolling_by_anchor() {
    let text: String = (0..40).map(|i| format!("line {i} {}\n", "w".repeat(i % 9))).collect();
    let mut t = Tty::new(&text, 12, 7);
    t.send(KITTY);
    // The wheel scrolls three visual lines, which here are whole lines.
    t.send(b"\x1b[<65;1;1M");
    assert_eq!(t.rt.snapshot().pane().scroll, text.find("line 3").unwrap());
    assert_eq!(t.grid.row_text(0), "line 3 www  ");
    // The caret moved below the screen brings it back as the last row; lines
    // 6 to 8 are wider than the terminal and take two rows each.
    t.send(&b"\x1b[110;5u".repeat(10));
    assert_eq!(t.rt.snapshot().pane().head(), text.find("line 10").unwrap());
    assert_eq!(t.grid.cursor, Some((4, 0)));
    let rows: Vec<String> = (0..5).map(|r| t.grid.row_text(r).trim_end().to_string()).collect();
    assert_eq!(rows, ["ww", "line 8 wwwww", "www", "line 9", "line 10 w"]);
}

#[test]
fn panes_with_their_mode_lines() {
    let text: String = (0..30).map(|i| format!("line {i}\n")).collect();
    // Eleven rows for panes: six for the first (five of text and its mode
    // line), five for the second, then the echo area.
    let mut t = Tty::new(&text, 30, 12);
    t.send(KITTY);
    // C-x 2 splits, C-x o focuses the lower pane; then x is typed there.
    t.send(b"\x1b[120;5u2\x1b[120;5uox");
    let rows: Vec<String> = [0, 4, 6, 9].iter().map(|&r| t.grid.row_text(r).trim_end().to_string()).collect();
    assert_eq!(rows, ["xline 0", "line 4", "xline 0", "line 3"], "the edit shows in both panes");
    assert!(t.grid.row_text(5).starts_with("*scratch*  [+]  L1"));
    assert!(t.grid.row_text(10).starts_with("*scratch*  [+]  L1"));
    assert!(t.styles(5).iter().all(|&s| bg(s) == Some([0x26, 0x26, 0x38])), "mode-line.inactive's background");
    assert!(t.styles(10).iter().all(|&s| bg(s) == Some(SURFACE)), "the focused pane's mode line");
    assert_eq!(t.grid.cursor, Some((6, 1)));
    // The upper pane's caret is drawn in its text.
    assert_eq!((0..5).flat_map(|r| t.styles(r)).filter(|&s| bg(s) == Some([0x7f, 0x84, 0x9c])).count(), 1, "cursor.inactive's background");

    // The wheel over the upper pane scrolls it alone; a click there focuses
    // it.
    t.send(b"\x1b[<65;1;2M");
    let s = t.rt.snapshot();
    assert_eq!((s.panes[0].scroll, s.panes[1].scroll), (text.find("line 3").unwrap() + 1, 0));
    t.send(&click(2, 1, false));
    let s = t.rt.snapshot();
    assert_eq!(s.focus, 0);
    assert_eq!(s.pane().head(), text.find("line 4").unwrap() + 3);
    assert_eq!(s.panes[1].head(), 1, "the other pane's caret stays");
    assert!(t.styles(5).iter().all(|&s| bg(s) == Some(SURFACE)));
}

#[test]
fn highlights_as_sgr_attributes() {
    let mut t = Tty::new("(define x \"str\") ; note\nnext\nlast\n", 40, 4);
    // Highlights as the runtime composes them: on the first line, and one
    // on the third, which is not shown. Their styles join the snapshot's
    // table, with the ANSI colours the palette gives them.
    let mut s = t.rt.snapshot();
    let mut styles: Vec<FaceStyle> = s.styles.iter().cloned().collect();
    let mut id = |style: FaceStyle| {
        styles.push(style);
        (styles.len() - 1) as u32
    };
    let keyword =
        id(FaceStyle { fg: Some(Color { rgb: [0xcb, 0xa6, 0xf7], ansi: Some(5) }), weight: Some(Weight::Bold), ..FaceStyle::default() });
    let string = id(FaceStyle { fg: Some(Color { rgb: [0xa6, 0xe3, 0xa1], ansi: Some(2) }), ..FaceStyle::default() });
    let comment = id(FaceStyle {
        fg: Some(Color { rgb: [0x7f, 0x84, 0x9c], ansi: Some(8) }),
        slant: Some(techne_editor::present::Slant::Italic),
        ..FaceStyle::default()
    });
    let error =
        id(FaceStyle { fg: Some(Color { rgb: [0xf3, 0x8b, 0xa8], ansi: Some(1) }), weight: Some(Weight::Bold), ..FaceStyle::default() });
    let h = |from, to, style| Highlight { from, to, style };
    s.panes[0].layers = vec![h(1, 7, keyword), h(10, 15, string), h(17, 23, comment), h(29, 33, error)];
    s.styles = styles.into();
    t.term.output(Output::Snapshot(Box::new(s)));
    t.grid = t.term.draw();
    let fgs = |row| t.styles(row).iter().map(|&s| fg(s)).collect::<Vec<_>>();
    let row0 = fgs(0);
    assert_eq!(row0[0], Some(TEXT));
    assert!(row0[1..7].iter().all(|&c| c == Some([0xcb, 0xa6, 0xf7])), "keyword over define");
    assert_eq!(row0[7], Some(TEXT));
    assert!(row0[10..15].iter().all(|&c| c == Some([0xa6, 0xe3, 0xa1])));
    assert_eq!(row0[15], Some(TEXT));
    assert!(row0[17..23].iter().all(|&c| c == Some([0x7f, 0x84, 0x9c])));
    assert!(t.styles(0)[17..23].iter().all(|s| s.italic), "the comment is italic");
    assert_eq!(row0[23], Some(TEXT));
    let painted = t.term.paint();
    assert!(painted.contains("\x1b[0;1;35;40mdefine"), "{painted:?}");
    assert!(painted.contains("\x1b[0;32;40m\"str\""), "{painted:?}");
    assert!(painted.contains("\x1b[0;3;90;40m; note"), "{painted:?}");
    assert!(!painted.contains("1;31"), "the third line is not drawn: {painted:?}");
}

/// Run the terminal frontend over a runtime thread until a snapshot meets
/// `done`.
fn until(host: &mut Host, term: &mut Term, events: &mpsc::Receiver<Event>, done: impl Fn(&Snapshot) -> bool) -> Vec<Event> {
    let mut others = Vec::new();
    while !term.snapshot().is_some_and(&done) {
        match events.recv_timeout(Duration::from_secs(60)).expect("an event from the runtime") {
            Event::Output(o) => term.output(o).into_iter().for_each(|i| host.send(i)),
            e => others.push(e),
        }
    }
    others
}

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
    let mut term = Term::new(40, 6);
    let text = |s: &Snapshot| s.pane().text.to_string();
    for i in term.feed(KITTY).into_iter().chain(term.feed(b"(%crash-runtime)")) {
        host.send(i);
    }
    until(&mut host, &mut term, &events, |s| text(s) == "(%crash-runtime)");
    // C-x C-e evaluates the form, which ends the runtime thread as a crash
    // would.
    for i in term.feed(b"\x18\x05") {
        host.send(i);
    }
    while !matches!(events.recv_timeout(Duration::from_secs(60)).expect("the runtime to end"), Event::Ended) {}
    assert!(host.restart(), "restarted after input");
    term.restarted();
    until(&mut host, &mut term, &events, |s| s.echo.contains("Recovered"));
    assert_eq!(text(term.snapshot().unwrap()), "(%crash-runtime)");
    let screen = term.paint();
    assert!(screen.contains("(%crash-runtime)") && screen.contains("Recovered"), "all of the screen is painted again");
    // The new runtime takes input.
    for i in term.feed(b"\x1b[101;5u!") {
        host.send(i);
    }
    until(&mut host, &mut term, &events, |s| text(s) == "(%crash-runtime)!");
    host.close();
}

#[test]
fn a_runtime_that_ends_before_any_input_is_not_restarted() {
    let dir = tempfile::tempdir().unwrap();
    let (tx, events) = mpsc::channel();
    // A directory cannot be opened as a file.
    let mut host = Host::start(
        Some(File { path: dir.path().to_path_buf(), journal: dir.path().join("f.journal") }),
        "emacs".into(),
        |_| {},
        move |e| {
            let _ = tx.send(e);
        },
    );
    assert!(matches!(events.recv().unwrap(), Event::Failed(_)));
    // Nothing more comes for it.
    assert!(events.recv().is_err());
    assert!(!host.restart());
}

#[test]
fn the_minibuffer_is_drawn_below_the_panes() {
    let mut t = Tty::new("abc", 60, 12);
    t.send(KITTY);
    // Anchored, so delete-forward-char is left out.
    t.send(b"\x1bx^forward-");
    // Input line, then the candidates in two columns; the panes shrank.
    let row = |t: &Tty, r: usize| t.grid.row_text(r).trim_end().to_string();
    assert_eq!(row(&t, 7), "1/3 M-x ^forward-");
    assert_eq!(t.grid.cursor, Some((7, 17)));
    assert!(row(&t, 8).starts_with("forward-char (C-f)    Move forward by"), "{}", row(&t, 8));
    assert!(row(&t, 9).starts_with("forward-sexp (C-M-f)  Move over"), "{}", row(&t, 9));
    assert!(row(&t, 10).starts_with("forward-word (M-f)    Move to the end"), "{}", row(&t, 10));
    assert_eq!(bg(t.styles(8)[0]), Some(SURFACE), "the selected candidate");
    assert!(t.styles(10)[..8].iter().all(|&s| fg(s) == Some([0x89, 0xdc, 0xeb]) && s.bold), "what matched, in match's colour");
    assert!(t.styles(10)[13..18].iter().all(|&s| fg(s) == Some([0x94, 0xe2, 0xd5])), "its key, in key's colour");
    assert_eq!(fg(t.styles(10)[22]), Some([0x7f, 0x84, 0x9c]), "the documentation is in a column of its own");
    assert_eq!(row(&t, 6), "*scratch*  L1  (scheme)", "the mode line is above the minibuffer");
    // Moving the caret in the input moves the cursor.
    t.send(b"\x01");
    assert_eq!(t.grid.cursor, Some((7, 8)));
    t.send(b"\x0e\x0e\r");
    assert_eq!(t.rt.snapshot().pane().head(), 3, "forward-word ran");
    assert_eq!(row(&t, 10), "*scratch*  L1  (scheme)", "the minibuffer is gone");
}

/// Kills go to the clipboard through the terminal (OSC 52); what another
/// program put there is read when the terminal gets the focus.
#[test]
fn the_system_clipboard() {
    let mut t = Tty::new("hello world", 60, 5);
    t.send(KITTY);
    t.term.paint();
    t.send(b"\x1bd");
    assert!(t.term.paint().contains("\x1b]52;c;aGVsbG8=\x07"), "hello, in base64");
    t.term.read_clipboard_with(|| Some("pasted".into()));
    t.send(b"\x1b[I\x19");
    assert_eq!(t.rt.snapshot().pane().text.to_string(), "pasted world");
}

/// Panes side by side, a divider between them.
#[test]
fn panes_side_by_side() {
    let mut t = Tty::new("left and right", 41, 5);
    t.send(KITTY);
    t.send(b"\x18"); // C-x
    t.send(b"3");
    let row = |t: &Tty, r: usize| t.grid.row_text(r).trim_end().to_string();
    assert_eq!(row(&t, 0), "left and right      │left and right");
    assert!(row(&t, 3).starts_with("*scratch*  L1  (schem*scratch*  L1  (sche"), "{}", row(&t, 3));
    // A click in the right one focuses it.
    t.send(&click(25, 0, false));
    assert_eq!(t.rt.snapshot().focus, 1);
    assert_eq!(t.rt.snapshot().pane().head(), 4);
}

/// which-key: after a prefix and a pause, the keys that can follow it in
/// columns above the echo area.
#[test]
fn which_key_columns() {
    let mut t = Tty::new("", 120, 20);
    t.send(KITTY);
    t.send(b"\x18");
    while t.rt.run_tasks(std::time::Duration::ZERO).unwrap() == techne_editor::runtime::Progress::OutOfTime {}
    std::thread::sleep(std::time::Duration::from_millis(1100));
    t.rt.run_tasks(std::time::Duration::from_millis(10)).unwrap();
    t.run(Vec::new());
    t.term.output(Output::Snapshot(Box::new(t.rt.snapshot())));
    t.grid = t.term.draw();
    let screen: Vec<String> = (0..20).map(|r| t.grid.row_text(r)).collect();
    let first = screen.iter().position(|r| r.starts_with("# : server-edit")).unwrap_or_else(|| panic!("{screen:#?}"));
    let hints = &screen[first..19];
    assert!(hints.iter().any(|r| r.contains("C-f : find-file")), "{hints:#?}");
    assert!(hints.iter().any(|r| r.contains("v : +vc")), "a named prefix: {hints:#?}");
    assert_eq!(screen[19].trim_end(), "C-x-");
    // The panes made room.
    assert!(screen[first - 1].starts_with("*scratch*"), "{screen:#?}");
}

/// PageDown and PageUp (C-v, M-v) scroll by a screen less two lines, the
/// caret keeping its place on the screen; C-l recenters. As Emacs.
#[test]
fn paging_and_recentering() {
    let text: String = (0..30).map(|i| format!("line {i}\n")).collect();
    let mut t = Tty::new(&text, 40, 10);
    t.send(KITTY);
    let first = |t: &Tty| t.grid.row_text(0).trim_end().to_string();
    let caret = |t: &mut Tty| {
        let s = t.rt.snapshot();
        s.pane().text.byte_to_line(s.pane().head())
    };
    t.send(b"\x0e"); // C-n: the caret on the second row
    t.send(b"\x1b[6~");
    assert_eq!((first(&t).as_str(), caret(&mut t)), ("line 6", 7), "8 rows less 2 of context");
    t.send(b"\x16"); // C-v
    assert_eq!((first(&t).as_str(), caret(&mut t)), ("line 12", 13));
    t.send(b"\x1bv"); // M-v
    assert_eq!((first(&t).as_str(), caret(&mut t)), ("line 6", 7));
    t.send(b"\x1b[5~");
    t.send(b"\x1b[5~");
    assert_eq!(first(&t), "line 0");
    assert_eq!(t.echo().trim_end(), "Beginning of buffer");
    // C-l: the caret's line to the middle, then the top, then the bottom.
    t.send(b"\x1b>\x0c");
    assert_eq!(first(&t), "line 26");
    t.send(b"\x0c");
    assert_eq!(first(&t), "");
    t.send(b"\x0c");
    assert_eq!(first(&t), "line 23");
    t.send(b"\x16");
    assert_eq!(t.echo().trim_end(), "End of buffer");
}

/// C-x 2 as Emacs (split-window-keep-point, scroll-conservatively 10):
/// both panes keep the caret, and the caret, now far below their smaller
/// screens, is centred in both. Emacs gives the same starts.
#[test]
fn splitting_keeps_the_caret_as_emacs() {
    let text: String = (0..200).map(|i| format!("line {i}\n")).collect();
    let mut t = Tty::new(&text, 60, 44);
    t.send(KITTY);
    let s = t.rt.snapshot();
    let line = |n: usize| s.pane().text.line_to_byte(n);
    let (view, revision) = (s.pane().view, s.pane().revision);
    t.run(vec![Input::Scroll { view, revision, anchor: line(10), caret: Some(line(45)) }]);
    assert_eq!(t.grid.row_text(0).trim_end(), "line 10");
    assert_eq!(t.grid.cursor, Some((35, 0)));
    t.send(b"\x182");
    assert_eq!(t.grid.row_text(0).trim_end(), "line 35");
    assert_eq!(t.grid.row_text(22).trim_end(), "line 35");
    assert_eq!(t.grid.cursor, Some((10, 0)));
}

/// Line numbers in a gutter beside the text, on the first visual line of
/// each line, and ~ on the rows past the end, as Arthur's Doom shows them
/// in programming buffers; a click in the gutter is on its line's start.
#[test]
fn line_numbers_and_the_end_of_the_text() {
    let mut t = Tty::with_gutter("one\ntwo is a long line\n", 16, 7, true);
    t.send(KITTY);
    let row = |t: &Tty, r: usize| t.grid.row_text(r).trim_end().to_string();
    let rows: Vec<String> = (0..5).map(|r| row(&t, r)).collect();
    assert_eq!(rows, ["   1 one", "   2 two is a lo", "     ng line", "   3", "~"]);
    assert!(t.styles(1)[..5].iter().all(|&s| fg(s) == Some([0x6c, 0x70, 0x86])), "line numbers in line-number's colour");
    assert!(t.styles(0)[..5].iter().all(|&s| fg(s) == Some(TEXT)), "the caret's line in line-number.current's");
    assert_eq!(t.grid.cursor, Some((0, 5)));
    t.send(&click(1, 1, false));
    assert_eq!(t.rt.snapshot().pane().head(), 4);
    // Relative to the caret's line, which shows its own.
    t.rt.eval("(set-option! 'line-numbers 'relative #:buffer (current-buffer (current-session)))").unwrap();
    t.send(b"\x0e");
    let rows: Vec<String> = (0..4).map(|r| row(&t, r)).collect();
    assert_eq!(rows, ["   2 one", "   1 two is a lo", "     ng line", "   3"]);
}

/// The completion popup, under the text it completes and aligned with its
/// start, the selected candidate marked.
#[test]
fn the_completion_popup() {
    let mut t = Tty::new("", 40, 8);
    t.send(KITTY);
    t.send(b"(string-up\x1b[105;7u"); // C-M-i
    let row = |t: &Tty, r: usize| t.grid.row_text(r).trim_end().to_string();
    assert_eq!(row(&t, 1), "  string-upcase  procedure");
    assert!(t.styles(1)[1..27].iter().all(|&s| bg(s) == Some([0x31, 0x32, 0x44])), "the popup in completion's background");
    // Each run in its own face over the popup's: what matched as the
    // minibuffer shows it, the rest plain.
    assert!(t.styles(1)[2..11].iter().all(|&s| fg(s) == Some([0x89, 0xdc, 0xeb]) && s.bold), "what matched, in match's colour");
    assert!(!t.styles(1)[11].bold, "the rest of the name is not a match");
    assert_eq!(t.grid.cursor, Some((0, 10)), "the caret stays in the text");
    t.send(b"\t");
    assert_eq!(row(&t, 0), "(string-upcase");
    assert_eq!(bg(t.styles(1)[1]), Some([0x00, 0x41, 0x5e]), "completion.selected's background");
    t.send(b"\r");
    assert_eq!(row(&t, 1), "", "taken, closed");
}

/// Text shown in the line and not in it (a language server's types):
/// drawn in its face, wrapping with the line; the caret before it, a
/// click on it at its place, highlights and the region beside it.
#[test]
fn inlays_are_drawn_in_the_line() {
    let mut t = Tty::new("let x = 1;\nlet yy = 2;\n", 20, 6);
    t.rt.eval(
        "(define-minor-mode hints-mode \"Types, for a test.\"
           #:inlays (lambda (d from to) (list (list 5 \": i32\" 'shadow) (list 17 \": a-very-long-type\" 'shadow))))
         (set-option! 'hints-mode #t)",
    )
    .unwrap();
    t.send(KITTY);
    t.redraw();
    assert_eq!(t.grid.row_text(0).trim_end(), "let x: i32 = 1;");
    // The second's inlay wraps, as text would.
    assert_eq!(t.grid.row_text(1).trim_end(), "let yy: a-very-long-");
    assert_eq!(t.grid.row_text(2).trim_end(), "type = 2;");
    let shadow = t.styles(0)[5];
    assert!(t.styles(0)[5..10].iter().all(|&s| s == shadow) && shadow != t.styles(0)[4], "drawn in its face");
    // The caret at the inlay's place is before it; one character on is
    // after it.
    t.rt.eval("(view-set-ranges! (session-view (current-session)) '((5 5)) 0)").unwrap();
    t.redraw();
    assert_eq!(t.grid.cursor, Some((0, 5)));
    t.rt.eval("(view-set-ranges! (session-view (current-session)) '((6 6)) 0)").unwrap();
    t.redraw();
    assert_eq!(t.grid.cursor, Some((0, 11)));
    // A click on it is at its place.
    t.send(&click(7, 0, false));
    assert_eq!(t.rt.snapshot().pane().head(), 5);
    // The region over it marks the text, not the inlay.
    t.rt.eval("(view-set-ranges! (session-view (current-session)) '((4 7)) 0)").unwrap();
    t.redraw();
    let region = t.styles(0)[4];
    assert_ne!(region, t.styles(0)[3]);
    assert_eq!(t.styles(0)[6], shadow, "the inlay keeps its face");
    assert_eq!(t.styles(0)[10], region, "the text after it is in the region");
}

#[test]
fn command_forms_and_staged_diffs_draw_as_rows_without_editing_the_source() {
    let mut t = Tty::new("alpha\nbeta\n", 110, 26);
    t.send(KITTY);
    t.rt.eval(
        r#"
      (define source (session-document (current-session)))
      (define-command (replace-word s at text) "Replace the word at AT with TEXT."
        #:arguments '((at location) (text string #:default "ALPHA"))
        #:effects '(read edit) #:stageable #t
        (view-edit-at! (make-view (location-document at) "user")
                       (document-revision (location-document at))
                       (list (list (location-position at) (+ 5 (location-position at)) text)) "new"))
      (open-command-form! (current-session) 'replace-word)
    "#,
    )
    .unwrap();
    t.redraw();
    let screen = |t: &Tty| (0..t.grid.rows).map(|r| t.grid.row_text(r).trim_end().to_string()).collect::<Vec<_>>().join("\n");
    let form = screen(&t);
    assert!(form.contains("RET apply") && form.contains("[1] at") && form.contains("[2] text") && form.contains("ALPHA"), "{form}");
    println!("Argument form grid:\n{form}");
    // C-c C-s invokes stage, not an edit of either the form or its source.
    t.send(b"\x03\x13");
    assert_eq!(t.rt.eval("(document-string source)").unwrap(), "\"alpha\\nbeta\\n\"");
    t.rt.eval(
        "(define staged (find (lambda (r) (eq? (record-command r) 'replace-word)) (kept-operation-records)))
               (review-operation-proposals (current-session) staged)",
    )
    .unwrap();
    t.redraw();
    let review = screen(&t);
    assert!(review.contains("C-c C-c accept all") && review.contains("-alpha") && review.contains("+ALPHA"), "{review}");
    for (text, colour) in [("-alpha", [0xf3, 0x8b, 0xa8]), ("+ALPHA", [0xa6, 0xe3, 0xa1])] {
        let (r, c) = (0..t.grid.rows).find_map(|r| t.grid.row_text(r).find(text).map(|c| (r, c))).unwrap();
        assert_eq!(fg(t.grid.cell(r, c).style), Some(colour), "{text} has its diff face");
    }
    println!("Staged review grid:\n{review}");
    t.send(b"\x03\x03");
    assert_eq!(t.rt.eval("(document-string source)").unwrap(), "\"ALPHA\\nbeta\\n\"");
}

#[test]
fn a_form_file_reader_draws_the_source_directory_and_returns_to_the_form() {
    let dir = tempfile::tempdir().unwrap();
    let project = dir.path().join("project");
    std::fs::create_dir(&project).unwrap();
    let path = project.join("source.scm");
    std::fs::write(&path, "").unwrap();
    let mut t = Tty::new("", 160, 20);
    t.send(KITTY);
    t.rt.eval(&format!("(show-document! (current-session) (file-document {:?}))", path.display().to_string())).unwrap();
    // The file reader shows the source directory abbreviated (~/...),
    // which on a runner whose temp dir is under $HOME differs from the
    // literal path: ask the editor what it shows.
    let prefix = t.rt.eval("(abbreviate-path (default-directory (current-session)))").unwrap();
    let prefix = prefix.trim_matches('"').to_string();
    t.rt.eval("(open-command-form! (current-session) 'find-file)").unwrap();
    t.redraw();
    t.send(b"1");
    let row = (0..t.grid.rows)
        .find(|&r| t.grid.row_text(r).contains(&format!("Find file: {prefix}")))
        .expect("the source directory is visible in the input");
    assert_eq!(t.rt.snapshot().minibuffer.unwrap().input, prefix);
    assert_eq!(t.grid.cursor.unwrap().0, row, "the caret is on the input, not on a form row");
    let screen = (0..t.grid.rows).map(|r| t.grid.row_text(r).trim_end().to_string()).collect::<Vec<_>>().join("\n");
    println!("Source-directory prompt grid:\n{screen}");
    t.send(b"\x07");
    assert!(t.rt.snapshot().minibuffer.is_none());
    assert!(t.rt.snapshot().pane().status.contains("command-form"));
    assert_eq!(std::fs::read_to_string(path).unwrap(), "", "reading and aborting makes no edit");
}
