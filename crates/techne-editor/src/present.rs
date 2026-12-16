//! The presentation wire protocol between the runtime and a frontend
//! (EDITOR.md, section 6): panes, each a view of a text document.
//! (For keyed logical rows of structured views and lenses, see
//! `crate::presentation`.)
//!
//! Everything here is plain data: no handles to runtime objects and no
//! callbacks, even with frontend and runtime in one process. A snapshot is
//! an immutable text (a rope shares its chunks, so it is cheap to send) at a
//! document revision; the frontend lays out only what it shows. Input that
//! the frontend resolved against a snapshot (a click, a scroll) names that
//! snapshot's revision, and the runtime maps it to the current text or
//! refuses it.
//!
//! Rows of a text document are its lines, addressed by source position.
//! The minibuffer's candidates are logical rows (EDITOR.md, section 2) of
//! styled runs in columns; keys and deltas for rows come when a frontend
//! needs to be sent less than a whole snapshot.
//!
//! Faces (EDITOR.md, section 3) are defined in Lisp and composed by the
//! runtime: a snapshot carries a table of resolved styles (`Style`), and
//! text refers to them by id. A style is partial: an attribute it does
//! not set is taken from what is under it, in the end from the pane's
//! default style. Face names never reach a frontend.
//!
//! It is all serializable: a frontend in another process gets it over the
//! editor's socket (`attach`). What is not sent as it is: a pane's text,
//! sent as what changed since the text sent before; an image, sent once
//! while shown, then by its id; and instants, which are the frontend's own
//! (it numbers its keys and clicks, and a snapshot says up to which one it
//! answers).

use std::{sync::Arc, time::Instant};

use serde::{Deserialize, Serialize};
use techne_text::ropey::Rope;

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub enum CursorShape {
    Bar,
    Block,
    Hidden,
}

/// A colour: sRGB, with the ANSI colour (0 to 15) a frontend that has
/// only those should use, when the palette said one.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Color {
    pub rgb: [u8; 3],
    pub ansi: Option<u8>,
}

impl Color {
    pub const fn new(r: u8, g: u8, b: u8) -> Color {
        Color { rgb: [r, g, b], ansi: None }
    }
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Weight {
    Light,
    Normal,
    Bold,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Slant {
    Normal,
    Italic,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Underline {
    /// No underline, in particular: over a style that has one, this
    /// takes it away, where an unset underline would leave it.
    None,
    Line,
    Curl,
    Dotted,
    Dashed,
    Double,
}

/// How text is drawn, as far as one face (or a composition of faces)
/// says: every attribute may be unset, meaning what is under it decides.
/// Frontends realize a style with what they have: a terminal ignores
/// `family` and `height`, say.
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct Style {
    pub fg: Option<Color>,
    pub bg: Option<Color>,
    pub weight: Option<Weight>,
    pub slant: Option<Slant>,
    pub underline: Option<(Underline, Option<Color>)>,
    pub strike: Option<bool>,
    /// The background and the underline reach the pane's edge when the
    /// style covers a line's end: an underline is then a rule across it.
    pub extend: Option<bool>,
    /// A font family, or `fixed` / `variable`: wherever the style is,
    /// in a frontend with fonts.
    pub family: Option<Arc<str>>,
    /// The text's size, as a percentage of the frontend's; a line is as
    /// tall as its tallest text.
    pub height: Option<u16>,
}

impl Style {
    /// This style with every attribute `over` sets taken from it.
    pub fn patch(&self, over: &Style) -> Style {
        Style {
            fg: over.fg.or(self.fg),
            bg: over.bg.or(self.bg),
            weight: over.weight.or(self.weight),
            slant: over.slant.or(self.slant),
            underline: over.underline.or(self.underline),
            strike: over.strike.or(self.strike),
            extend: over.extend.or(self.extend),
            family: over.family.clone().or_else(|| self.family.clone()),
            height: over.height.or(self.height),
        }
    }

    /// Whether it sets no attribute at all.
    pub fn is_plain(&self) -> bool {
        *self == Style::default()
    }
}

/// A style of a snapshot's table, by its place in it.
pub type StyleId = u32;

/// The styles of what is not buffer text: each the style of the face of
/// its name (`mode-line`, `line-number`...), resolved by the runtime.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Chrome {
    pub region: StyleId,
    pub cursor: StyleId,
    pub cursor_inactive: StyleId,
    pub mode_line: StyleId,
    pub mode_line_inactive: StyleId,
    pub border: StyleId,
    pub line_number: StyleId,
    pub line_number_current: StyleId,
    /// The marker below the end of the text.
    pub eob_marker: StyleId,
    pub completion: StyleId,
    pub completion_selected: StyleId,
    /// The minibuffer's selected candidate (and its input, taken as typed).
    pub selected: StyleId,
    pub prompt: StyleId,
    /// Which-key's popup: a key, the separator after it, and the
    /// description of a prefix (a group of keys).
    pub which_key_key: StyleId,
    pub which_key_separator: StyleId,
    pub which_key_group: StyleId,
}

/// What a frontend shows: panes, one view each, each in its place, and the
/// echo area below them.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Snapshot {
    /// Increases with every snapshot.
    pub id: u64,
    pub panes: Vec<Pane>,
    /// The pane keys go to.
    pub focus: usize,
    /// The echo area: the session's message or prompt.
    pub echo: String,
    /// The minibuffer, while it is open: it has the keys then.
    pub minibuffer: Option<Minibuffer>,
    /// In-buffer completion's popup, while it is open.
    pub completion: Option<Completion>,
    /// The keys that can follow the prefix being typed, while which-key
    /// shows them; the frontend arranges them in columns to fit.
    pub key_hints: Vec<KeyHint>,
    /// When the inputs this snapshot answers were made, so the frontend can
    /// measure input to frame.
    #[serde(skip)]
    pub answers: Vec<Instant>,
    /// The styles the snapshot's text and chrome refer to, by id.
    pub styles: Arc<[Style]>,
    pub chrome: Chrome,
}

impl Snapshot {
    /// The focused pane.
    pub fn pane(&self) -> &Pane {
        &self.panes[self.focus]
    }

    /// The style of the table with id `id`; a plain style for an id the
    /// table does not have (a part kept from an older snapshot).
    pub fn style(&self, id: StyleId) -> Style {
        self.styles.get(id as usize).cloned().unwrap_or_default()
    }
}

/// One view of a document: its text at a revision, the view's selections
/// and scroll anchor, its mode line and highlights.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct Pane {
    /// The view, for inputs addressed to it.
    pub view: u64,
    pub revision: u64,
    #[serde(skip)]
    pub text: Rope,
    /// (anchor, head) byte positions; carets are empty ranges.
    pub selections: Vec<(usize, usize)>,
    pub primary: usize,
    pub cursor: CursorShape,
    /// The scroll anchor: a position on the first visible visual line.
    pub scroll: usize,
    /// The pane's mode line, as Lisp composed it.
    pub status: String,
    /// Highlighted ranges of the text near the scroll anchor: the
    /// session's layers, composed by the runtime into flat ranges that
    /// do not overlap, in order.
    pub layers: Vec<Highlight>,
    /// Text shown in the line that is not the document's (a language
    /// server's inlay hints: a variable's type after its name), by
    /// position, in order; near the scroll anchor, as `layers`.
    pub inlays: Vec<Inlay>,
    /// Lines whose wrapped lines start under a character of theirs, not
    /// at the pane's edge (a list item's under its text), by line, in
    /// order; near the scroll anchor, as `layers`.
    pub hangs: Vec<Hang>,
    /// Images shown as blocks of their own above lines, by position, in
    /// order; near the scroll anchor, as `layers`.
    pub blocks: Vec<Block>,
    /// Half-open byte ranges of whole hidden logical lines (folds), sorted
    /// and non-overlapping. Policy lives in Lisp; frontends skip them.
    #[serde(default)]
    pub folds: Vec<Fold>,
    #[serde(default)]
    pub conceals: Vec<Conceal>,
    /// The pane's default style: what its text is drawn with where no
    /// highlight says otherwise.
    pub default: StyleId,
    /// A visual operation the session asked of this pane, which the
    /// frontend resolves with its layout and answers with `Input::Scroll`
    /// (or `Input::Edge`); set in the snapshot answering the key.
    pub request: Option<ViewRequest>,
    /// Where the pane is, as fractions of the frame's area for panes: the
    /// window tree is Lisp's, the frontend realizes it in lines and cells
    /// (EDITOR.md, section 9).
    pub place: Place,
    /// The display options of the pane's buffer, which the frontend draws
    /// in a gutter beside the text.
    pub display: Display,
}

/// Buffer display policy: gutters, end markers and soft wrapping. Frontends
/// realize these without changing source text or logical row identity.
#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq, Eq)]
pub struct Display {
    pub line_numbers: LineNumbers,
    pub eob_marker: Option<String>,
    /// Prefer whitespace breaks; oversized tokens still wrap by grapheme.
    pub word_wrap: bool,
    /// Keep prelaid rows on one visual line, clipping any excess.
    #[serde(default)]
    pub truncate_lines: bool,
    /// Deliver pointer events in pane cells instead of editor clicks.
    #[serde(default)]
    pub report_pointer: bool,
    /// A desktop policy epoch and the window occupying the text area,
    /// or zero for a native pane. Absent outside desktop sessions.
    #[serde(default)]
    pub desktop: Option<DesktopPane>,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub struct DesktopPane {
    pub epoch: usize,
    pub window: usize,
    pub prefix: bool,
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum LineNumbers {
    #[default]
    Off,
    /// Each line's number, from 1.
    Absolute,
    /// How far each line is from the caret's, which shows its own number,
    /// as Emacs's `relative` with `display-line-numbers-current-absolute`.
    Relative,
}

/// Line numbers take at least this many digits, as Arthur's
/// `display-line-numbers-width`.
const NUMBER_WIDTH: usize = 3;

impl Display {
    /// The gutter's width in characters for a text of `lines` lines: the
    /// numbers right-aligned, a space each side, as Emacs pads them. No
    /// gutter without numbers; the marker is drawn where the text would be.
    pub fn gutter(&self, lines: usize) -> usize {
        match self.line_numbers {
            LineNumbers::Off => 0,
            _ => lines.to_string().len().max(NUMBER_WIDTH) + 2,
        }
    }

    /// The gutter's text for line `line` (from 0), the caret on `current`,
    /// in a gutter `width` wide.
    pub fn number(&self, line: usize, current: usize, width: usize) -> String {
        let n = match self.line_numbers {
            LineNumbers::Off => return String::new(),
            LineNumbers::Relative if line != current => line.abs_diff(current),
            _ => line + 1,
        };
        format!("{n:>w$} ", w = width.saturating_sub(1))
    }
}

/// A visual operation on a pane (EDITOR.md, section 6: the frontend
/// resolves it, the runtime applies the semantic positions it gets back).
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq)]
pub enum ViewRequest {
    /// Scroll by screens (negative: up), keeping `context` lines of the
    /// old screen, the caret keeping its place on the screen; a fraction
    /// scrolls that part of a screen.
    Page { screens: f32, context: usize },
    /// Scroll so the caret's line is at the middle, top or bottom.
    Recenter(Recenter),
}

#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub enum Recenter {
    Middle,
    Top,
    Bottom,
}

/// A rectangle in fractions (0 to 1) of an area.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq)]
pub struct Place {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl Place {
    pub const WHOLE: Place = Place { x: 0.0, y: 0.0, w: 1.0, h: 1.0 };
}

impl Pane {
    pub fn head(&self) -> usize {
        self.selections[self.primary].1
    }
}

/// A range of a pane's text drawn with a style of the snapshot's table,
/// over the pane's default style.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Highlight {
    pub from: usize,
    pub to: usize,
    pub style: StyleId,
}

/// Text drawn before the character at `at` (or at the end of its line),
/// with a style of the snapshot's table: shown, never in the text. The
/// caret at `at` is before it; a click on it is at `at`.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Inlay {
    pub at: usize,
    pub text: String,
    pub style: StyleId,
}

/// The wrapped lines of the line starting at `line` start where the
/// character at `at` (on its first visual line) does: they hang under it.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub struct Hang {
    pub line: usize,
    pub at: usize,
}

/// A half-open byte range `[from, to)` of hidden whole logical lines in a
/// view. `from` is a line start; `to` is a line start or the end of text.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fold {
    pub from: usize,
    pub to: usize,
}

/// A half-open byte range `[from, to)` of source text hidden inline within a
/// single logical line (never crossing a line break). Frontends omit these
/// bytes from shaped/terminal text while mapping carets, selections, and clicks
/// back to source offsets.
#[derive(Serialize, Deserialize, Clone, Copy, Debug, PartialEq, Eq)]
pub struct Conceal {
    pub from: usize,
    pub to: usize,
}

/// An image shown as a block of its own above the line `at` is on, as
/// wide as the pane allows (EDITOR.md, section 2's embedded blocks). Not
/// in the text: the caret and clicks are on the line below it.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Block {
    pub at: usize,
    pub image: crate::images::Image,
    /// Column, width and height in grid cells; an overlay, not a block.
    #[serde(default)]
    pub grid: Option<(usize, usize, usize)>,
}

/// The minibuffer (EDITOR.md, section 10): a prompt, the input being
/// typed and the candidates that match it, as many as the session shows.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Minibuffer {
    pub prompt: String,
    pub input: String,
    /// The caret in the input, a byte position.
    pub caret: usize,
    pub rows: Arc<[Row]>,
    /// The row of the candidate RET would take.
    pub selected: Option<usize>,
    /// RET takes the input as typed: it is selected, as vertico's prompt.
    pub input_selected: bool,
}

/// What completes the text before a pane's caret (Corfu's popup): rows of
/// candidates, drawn below the line of `at` (above it when there is no
/// room), aligned with `at`, the start of the text they complete.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Completion {
    pub view: u64,
    pub at: usize,
    pub rows: Arc<[Row]>,
    /// The row of the selected candidate, which is in the text; none
    /// until one is chosen.
    pub selected: Option<usize>,
}

/// A key that can follow a prefix, and what it does: a command's name, or
/// a prefix's (`+file`).
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct KeyHint {
    pub key: String,
    pub description: String,
    pub prefix: bool,
    /// The style the description is drawn in, when it has one of its own.
    #[serde(default)]
    pub face: Option<StyleId>,
}

/// A logical row: columns of styled text. A frontend aligns the columns
/// of the rows it shows, the first at the left, each next one after the
/// widest of the one before.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Row {
    pub columns: Vec<Vec<Run>>,
}

impl Row {
    /// The text of a column.
    pub fn text(&self, column: usize) -> String {
        self.columns.get(column).map(|c| c.iter().map(|r| r.text.as_str()).collect()).unwrap_or_default()
    }
}

/// Text drawn with a style (as `Highlight`), or plainly.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
pub struct Run {
    pub text: String,
    pub style: Option<StyleId>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
pub enum Input {
    /// Frontend geometry in approximate fixed-width text cells. Scheme owns
    /// responsive layout policy; native frontends only report the boundary.
    Viewport { columns: usize, rows: usize, split_gap: usize },
    /// A key in Emacs notation (`"a"`, `"C-x"`, `"M-<"`, `"RET"`, `"<left>"`).
    Key {
        key: String,
        #[serde(skip, default = "Instant::now")]
        at: Instant,
    },
    /// Put the caret of `view` at `pos` of the text at `revision` (a click),
    /// or extend its selection to it; the view gets the focus.
    Click {
        view: u64,
        revision: u64,
        pos: usize,
        extend: bool,
        #[serde(skip, default = "Instant::now")]
        at: Instant,
    },
    /// Scroll `view` so that `anchor` of the text at `revision` is on its
    /// first visible line; with `caret`, its caret goes there too (paging).
    Scroll { view: u64, revision: u64, anchor: usize, caret: Option<usize> },
    /// A page request found `view` already at the end of its text (or the
    /// start, `end` false): nothing scrolled.
    Edge { view: u64, end: bool },
    /// Bound key sequences (from `Output::Bindings`) that this frontend
    /// cannot send, as its key normalizer found: the session reports them.
    /// Keymaps never see a stand-in key instead.
    Unsendable { keys: Vec<String> },
    /// Input the key normalizer could not name (an escape sequence it does
    /// not know), as it came: reported rather than dropped.
    Unrecognized { input: String },
    /// Insert exactly this committed text, without consulting the kill ring.
    Text {
        text: String,
        #[serde(skip, default = "Instant::now")]
        at: Instant,
    },
    /// What the system clipboard holds, when it may have changed (another
    /// program put text there): it becomes the newest kill.
    Clipboard { text: String },
    /// A pointer event in a pane's text grid. Code uses xterm button bits.
    Pointer { view: u64, column: usize, row: usize, code: usize, release: bool },
    /// The frontend gained or lost focus.
    Focus { focused: bool },
    /// Local only. An attached editor client is not a desktop controller.
    #[serde(skip)]
    Desktop { state: String },
    /// The frontend is closing: it detaches.
    Close,
}

impl Input {
    /// Inputs that participate in frontend-to-frame latency and acknowledgments.
    pub(crate) fn instant(&self) -> Option<Instant> {
        match self {
            Self::Key { at, .. } | Self::Click { at, .. } | Self::Text { at, .. } => Some(*at),
            _ => None,
        }
    }
}

/// Pixels captured from a successfully drawn frame, encoded as sRGB PNG.
#[derive(Serialize, Deserialize, Clone, Debug)]
pub struct CapturedFrame {
    pub snapshot: u64,
    pub width: u32,
    pub height: u32,
    #[serde(with = "serde_bytes")]
    pub png: Vec<u8>,
}

#[derive(Serialize, Deserialize, Debug)]
pub enum Output {
    Snapshot(Box<Snapshot>),
    /// Capture a frame showing this snapshot or a newer one. Complete via
    /// `Host::captured`, including on frontends without pixel capture.
    Capture {
        id: usize,
        after: u64,
    },
    /// Forget a cancelled request. A readback already in flight may finish;
    /// the runtime ignores its result and its lease forbids publishing it.
    CancelCapture {
        id: usize,
    },
    /// The key sequences the session binds in Emacs notation, sent when a
    /// frontend attaches, so that its key normalizer can report those it
    /// cannot send.
    Bindings(Vec<String>),
    /// What the session needs to come back after a crash (its buffers,
    /// panes, carets and scroll anchors), as data Lisp reads back; sent
    /// when it changes. The host keeps it; frontends ignore it.
    Session(String),
    /// Text killed: the frontend puts it on the system clipboard.
    Clipboard(String),
    /// The session asked to quit: the frontend is detached.
    Quit,
    /// The frontend could not attach (its file could not be opened), and
    /// why: nothing else comes.
    Refused(String),
}

/// What a frontend should scroll or resolve after receiving a new snapshot.
#[derive(Debug, Default, PartialEq)]
pub struct SnapshotPlan {
    /// Panes whose caret should be kept visible (excluding panes with a `ViewRequest`).
    pub scroll: Vec<usize>,
    /// Panes with an explicit scroll/recenter request from the runtime.
    pub requests: Vec<(usize, ViewRequest)>,
}

/// Decide which panes need caret visibility checks and which have explicit
/// view requests when transitioning from `old` to `new`.
///
/// A snapshot that answers input scrolls panes whose caret it may have moved
/// off screen: the focused pane when its caret or text changed, a new pane,
/// every pane when there are more or fewer. Late reflows on the focused pane
/// (inlays, hangs, or frontend-specific `extra_reflowed`) also keep the caret
/// visible.
pub fn snapshot_plan(old: Option<&Snapshot>, new: &Snapshot, extra_reflowed: impl Fn(&Snapshot, &Pane, &Pane) -> bool) -> SnapshotPlan {
    let moved = |i: usize, p: &Pane| {
        let before = old.and_then(|o| Some((o, o.panes.iter().find(|q| q.view == p.view)?)));
        before
            .is_none_or(|(o, q)| o.panes.len() != new.panes.len() || (i == new.focus && (q.head() != p.head() || q.revision != p.revision)))
    };
    let reflowed = |i: usize, p: &Pane| {
        i == new.focus
            && old
                .and_then(|o| Some((o, o.panes.iter().find(|q| q.view == p.view)?)))
                .is_some_and(|(o, q)| q.inlays != p.inlays || q.hangs != p.hangs || extra_reflowed(o, q, p))
    };
    let requests: Vec<(usize, ViewRequest)> = new.panes.iter().enumerate().filter_map(|(i, p)| Some((i, p.request?))).collect();
    let scroll: Vec<usize> = new
        .panes
        .iter()
        .enumerate()
        .filter(|&(i, p)| !requests.iter().any(|(j, _)| *j == i) && ((!new.answers.is_empty() && moved(i, p)) || reflowed(i, p)))
        .map(|(i, _)| i)
        .collect();
    SnapshotPlan { scroll, requests }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pane(view: u64, head: usize, revision: u64) -> Pane {
        Pane {
            view,
            place: Place { x: 0.0, y: 0.0, w: 1.0, h: 1.0 },
            revision,
            text: Rope::from_str("hello world\n"),
            scroll: 0,
            request: None,
            selections: vec![(head, head)],
            primary: 0,
            cursor: CursorShape::Bar,
            default: 0,
            layers: Vec::new(),
            inlays: Vec::new(),
            hangs: Vec::new(),
            blocks: Vec::new(),
            folds: Vec::new(),
            conceals: Vec::new(),
            display: Display::default(),
            status: String::new(),
        }
    }

    fn snap(panes: Vec<Pane>, focus: usize, answered: bool) -> Snapshot {
        Snapshot {
            id: 1,
            focus,
            panes,
            styles: Arc::from([Style::default()]),
            chrome: Chrome::default(),
            minibuffer: None,
            completion: None,
            key_hints: Vec::new(),
            echo: String::new(),
            answers: if answered { vec![Instant::now()] } else { Vec::new() },
        }
    }

    #[test]
    fn snapshot_plan_excludes_requested_pane_and_handles_reflow_and_pane_count() {
        let old = snap(vec![pane(1, 0, 1), pane(2, 0, 1)], 0, true);

        // Explicit request excludes pane 0 from `scroll`.
        let mut p0 = pane(1, 3, 2);
        p0.request = Some(ViewRequest::Recenter(Recenter::Middle));
        let new = snap(vec![p0, pane(2, 0, 1)], 0, true);
        let plan = snapshot_plan(Some(&old), &new, |_, _, _| false);
        assert!(plan.scroll.is_empty());
        assert_eq!(plan.requests, vec![(0, ViewRequest::Recenter(Recenter::Middle))]);

        // Pane count change scrolls every pane when answering input.
        let single = snap(vec![pane(1, 0, 1)], 0, true);
        assert_eq!(snapshot_plan(Some(&old), &single, |_, _, _| false).scroll, vec![0]);

        // Late hang reflow only scrolls the focused pane, even without answers.
        let mut p1_hang = pane(2, 0, 1);
        p1_hang.hangs.push(Hang { line: 0, at: 2 });
        let unfocused_hang = snap(vec![pane(1, 0, 1), p1_hang.clone()], 0, false);
        assert!(snapshot_plan(Some(&old), &unfocused_hang, |_, _, _| false).scroll.is_empty());
        let focused_hang = snap(vec![pane(1, 0, 1), p1_hang], 1, false);
        assert_eq!(snapshot_plan(Some(&old), &focused_hang, |_, _, _| false).scroll, vec![1]);

        // Conceal window change alone does not pull scroll back to caret.
        let mut p0_conceal = pane(1, 0, 1);
        p0_conceal.conceals.push(Conceal { from: 0, to: 3 });
        let conceal_only = snap(vec![p0_conceal, pane(2, 0, 1)], 0, false);
        assert!(snapshot_plan(Some(&old), &conceal_only, |_, _, _| false).scroll.is_empty());
    }
}
