//! The editor in a window on the current desktop: `techne` (or `techne
//! window`), through [`main`].
//!
//! The runtime (VM, documents, Lisp session) runs on its own thread
//! (`host`, which starts a new one with the unsaved edits when it crashes);
//! this thread owns the window, layout and drawing, as a frontend over the
//! presentation protocol (EDITOR.md, section 6). The session's panes are
//! stacked (`screen`), each with its mode line, the minibuffer and the echo
//! area below them.
//! Keys go to the runtime in Emacs notation; clicks and scrolling are
//! resolved here against the pane shown and sent as positions in its
//! revision.
//!
//! `--open FILE` shows the file in the editor running, if there is one, and
//! returns; `--wait` (implying `--open`) returns only once the file is done
//! with, so `techne --wait` serves as `$EDITOR`. With no editor running, it
//! starts one on the file. An editor started opens files for the next.
//!
//! `--attach [FILE]` opens a window on the editor running instead, as
//! `emacsclient --create-frame` does a frame: a session of its own in its
//! runtime, over its socket (`techne_editor::attach`). The window an editor
//! started in closing, the editor runs on for those attached, until the
//! last detaches. `--ssh DEST` attaches to the editor running on another
//! machine, through ssh (`techne attach --stdio` there); `--start` starts
//! one (`techne daemon`) when none runs, here or there.
//!
//! `--bench N` types N keys by itself and reports the time from each key to
//! the frame that shows its effect (with `TECHNE_BENCH_SLOW` set, also each
//! key that took 10 ms or more); `--load` keeps a Lisp task busy in the
//! runtime meanwhile. `headless.scm` runs it in a headless Wayland session.

// Proving wgpu's deeply nested device/buffer handles are Send for readback.
#![recursion_limit = "256"]

mod capture;
mod desktop;
mod keys;
mod layout;
#[cfg(test)]
mod parity;
mod render;
mod screen;

use std::{
    collections::HashMap,
    path::PathBuf,
    process::ExitCode,
    sync::{Arc, mpsc},
    time::{Duration, Instant},
};

use glyphon::Buffer;
use techne_editor::{
    attach::{FrontendArgs, Link, Target},
    host::{Event, File, Host},
    present::{Color, CursorShape, Input, Output, Slant, Style, StyleId, Underline, Weight},
    server,
};
use winit::{
    application::ApplicationHandler,
    event::{ElementState, MouseButton, MouseScrollDelta, WindowEvent},
    event_loop::{ActiveEventLoop, ControlFlow, EventLoop},
    keyboard::ModifiersState,
    raw_window_handle::{HasDisplayHandle, RawDisplayHandle},
    window::{Window, WindowId},
};

use crate::{
    layout::{Layout, Rect},
    render::{FALLBACK_BG, FALLBACK_FG, Renderer, Rgb, TextPiece},
    screen::Screen,
};

#[derive(Clone)]
struct Args {
    common: FrontendArgs,
    bench: Option<usize>,
    load: bool,
    font: String,
    size: f32,
    screenshot: Option<PathBuf>,
    record: Option<PathBuf>,
    stop_recording: bool,
    record_frames: usize,
    record_interval: usize,
}

const USAGE: &str = "usage: techne [--modal] [--font FAMILY] [--size PT] [--bench KEYS] [--load] [--open] [--wait] [FILE]\n\
  techne window --attach [--ssh DEST] [--start] [--modal] [--font FAMILY] [--size PT] [FILE]\n\
  techne window --screenshot NEW.png\n\
  techne window --record NEW-DIR [--record-frames 1..300] [--record-interval 50..10000]\n\
  techne window --stop-recording\n\
Capture commands address an already running editor and print a JSON reply.\n\
Recording saves timestamped PNG frames plus recording.scm (default: 100 frames, 100 ms).";

fn args(args: Vec<String>) -> Result<Args, String> {
    let mut a = Args {
        common: FrontendArgs::default(),
        bench: None,
        load: false,
        font: "monospace".into(),
        size: 15.0,
        screenshot: None,
        record: None,
        stop_recording: false,
        record_frames: 100,
        record_interval: 100,
    };
    let mut it = args.into_iter();
    while let Some(arg) = it.next() {
        if a.common.parse_flag(&arg, &mut it, USAGE)? {
            continue;
        }
        match arg.as_str() {
            "--screenshot" => a.screenshot = Some(PathBuf::from(it.next().ok_or(USAGE)?)),
            "--record" => a.record = Some(PathBuf::from(it.next().ok_or(USAGE)?)),
            "--stop-recording" => a.stop_recording = true,
            "--record-frames" => a.record_frames = it.next().and_then(|n| n.parse().ok()).ok_or(USAGE)?,
            "--record-interval" => a.record_interval = it.next().and_then(|n| n.parse().ok()).ok_or(USAGE)?,
            "--load" => a.load = true,
            "--bench" => a.bench = Some(it.next().and_then(|n| n.parse().ok()).ok_or(USAGE)?),
            "--font" => a.font = it.next().ok_or(USAGE)?,
            "--size" => a.size = it.next().and_then(|n| n.parse().ok()).ok_or(USAGE)?,
            "-h" | "--help" => return Err(USAGE.into()),
            _ if a.common.path.is_none() && !arg.starts_with("--") => a.common.path = Some(PathBuf::from(arg)),
            _ => return Err(USAGE.into()),
        }
    }
    a.common.validate(USAGE)?;
    let controls = a.screenshot.is_some() as u8 + a.record.is_some() as u8 + a.stop_recording as u8;
    if controls > 1
        || (controls > 0 && (a.common.path.is_some() || a.common.open || a.bench.is_some() || a.load))
        || !(1..=300).contains(&a.record_frames)
        || !(50..=10000).contains(&a.record_interval)
        || (a.record.is_none() && (a.record_frames != 100 || a.record_interval != 100))
    {
        return Err(USAGE.into());
    }
    if a.common.attach && (controls > 0 || a.bench.is_some() || a.load) {
        return Err(USAGE.into());
    }
    Ok(a)
}

/// Woken when the runtime has output.
enum Wake {
    Runtime(usize),
    Desktop(usize, String),
    Captured(usize, capture::Completion),
}

/// Latencies from input to the frame that showed it, and to the snapshot.
#[derive(Default)]
struct Latency {
    frame: Vec<Duration>,
    snapshot: Vec<Duration>,
}

impl Latency {
    fn report(&self) {
        let show = |name: &str, v: &[Duration]| {
            let mut v = v.to_vec();
            v.sort();
            if v.is_empty() {
                return;
            }
            let at = |q: f64| v[((v.len() - 1) as f64 * q).round() as usize];
            eprintln!(
                "{name}: n={} p50={:.2}ms p99={:.2}ms max={:.2}ms",
                v.len(),
                at(0.5).as_secs_f64() * 1e3,
                at(0.99).as_secs_f64() * 1e3,
                v[v.len() - 1].as_secs_f64() * 1e3
            );
        };
        show("key to snapshot", &self.snapshot);
        show("key to frame", &self.frame);
    }
}

/// Keys the benchmark types: editing and moving, with jumps across the file.
const BENCH_KEYS: &[&str] =
    &["x", "y", "DEL", "C-n", "M-f", "C-b", "z", "C-n", "C-e", "DEL", "C-a", "C-p", "M->", "a", "DEL", "M-<", "C-n"];

struct Bench {
    keys: usize,
    sent: usize,
    next: Instant,
}

struct App {
    args: Args,
    /// The runtime: of this process, or of the editor attached to.
    host: Link,
    events: mpsc::Receiver<Event>,
    renderer: Option<Renderer>,
    layout: Layout,
    screen: Screen,
    reported_viewport: Option<(usize, usize, usize)>,
    /// Mode lines and the echo area, shaped, by their text.
    labels: HashMap<String, Buffer>,
    mods: ModifiersState,
    mouse: (f32, f32),
    mouse_button: Option<usize>,
    /// The window is closing: the runtime ending is no crash.
    quitting: bool,
    /// It closes because the runtime failed, or the editor refused it.
    failed: bool,
    unanswered: Vec<Instant>,
    latency: Latency,
    bench: Option<Bench>,
    /// The Wayland clipboard: kills go to it; what another program put
    /// there is sent to the runtime when the window gets the focus.
    clipboard: Option<smithay_clipboard::Clipboard>,
    captures: Vec<(usize, u64)>,
    capture_worker: capture::Worker,
    capture_in_flight: bool,
    capture_epoch: u64,
    desktop: Option<desktop::Link>,
}

/// Text to draw: a shaped segment of a pane (by its key in the layout's
/// cache) or a label, from (left, top), clipped, in a colour.
#[derive(Clone)]
struct Piece<'a> {
    source: Source<'a>,
    left: f32,
    top: f32,
    clip: Rect,
    color: Rgb,
}

#[derive(Clone)]
enum Source<'a> {
    Segment(&'a str),
    Painted(layout::PaintKey),
    Label(&'a str),
}

/// Whether a style needs pixel geometry rectangles (background, underline or strike).
/// Foreground-only styles paint per glyph via `Attrs::color` and skip `layout::selection`.
fn needs_geometry(style: &Style) -> bool {
    style.bg.is_some() || style.underline.is_some() || style.strike.is_some()
}

/// Emit text pieces for one placed segment: one piece for normal or all-indented
/// segments, or two pieces when only wrapped continuation lines hang.
fn segment_pieces<'a>(p: &layout::Placed, source: Source<'a>, clip: Rect, color: Rgb, pieces: &mut Vec<Piece<'a>>) {
    let Rect { x: left, y: pane_top, w: text_width, .. } = clip;
    if p.indent == 0.0 {
        pieces.push(Piece { source, left, top: pane_top + p.top, clip, color });
    } else if p.indent_first || p.lines.len() <= 1 {
        pieces.push(Piece { source, left: left + p.offset(0), top: pane_top + p.top, clip, color });
    } else {
        let first_line = Rect { x: left, y: pane_top + p.top + p.lines[0].top, w: text_width, h: p.lines[0].height };
        let rest_top = p.lines[1].top;
        let rest = Rect { x: left, y: pane_top + p.top + rest_top, w: text_width, h: p.height() - rest_top };
        if let Some(c) = first_line.intersect(clip) {
            pieces.push(Piece { source: source.clone(), left, top: pane_top + p.top, clip: c, color });
        }
        if let Some(c) = rest.intersect(clip) {
            pieces.push(Piece { source, left: left + p.indent, top: pane_top + p.top, clip: c, color });
        }
    }
}

/// The key a label is shaped under: its text alone when plain, else its
/// weight and slant too, so the mode line's bold and its plain twin
/// elsewhere are two labels.
/// Where a line's decoration is, down from its top: of the line's height
/// and the window's scale.
type Offset = fn(f32, f32) -> f32;

fn label_key(text: &str, style: &Style) -> String {
    match (style.weight.unwrap_or(Weight::Normal), style.slant.unwrap_or(Slant::Normal)) {
        (Weight::Normal, Slant::Normal) => text.to_string(),
        (w, s) => format!("\u{0}{w:?}{s:?}\u{0}{text}"),
    }
}

fn minibuffer_run_style(snap: &techne_editor::present::Snapshot, run: &techne_editor::present::Run, selected: bool) -> Style {
    let style = run.style.map(|id| snap.style(id)).unwrap_or_default();
    if selected { style.patch(&snap.style(snap.chrome.selected)) } else { style }
}

/// Convert a presentation `Color` to an `Rgb`.
fn rgb(c: Color) -> Rgb {
    Rgb(c.rgb[0], c.rgb[1], c.rgb[2])
}

/// Resolve a style's foreground colour over a fallback.
fn style_fg(snap: &techne_editor::present::Snapshot, id: StyleId, fallback: Rgb) -> Rgb {
    snap.style(id).fg.map(rgb).unwrap_or(fallback)
}

/// Shared immutable state for chrome overlay helpers during `App::draw`.
struct DrawCx<'a, 'l> {
    screen: &'a Screen,
    layout: &'l Layout,
    labels: &'a HashMap<String, Buffer>,
    snap: &'a techne_editor::present::Snapshot,
    win_w: f32,
    pad: f32,
    lh: f32,
    scale: f32,
    frame_bg: Rgb,
    frame_fg: Rgb,
}

/// The width of a shaped label.
fn line_width(b: &Buffer) -> f32 {
    b.layout_runs().map(|r| r.line_w).fold(0.0, f32::max)
}

impl App {
    fn scale(&self) -> f32 {
        self.renderer.as_ref().map_or(1.0, |r| r.window.scale_factor() as f32)
    }

    fn pad(&self) -> f32 {
        8.0 * self.scale()
    }

    /// The window's size, and the screen's: text wraps inside the padding.
    fn size(&mut self) -> (f32, f32) {
        let (w, h) = self.renderer.as_ref().map_or((800.0, 600.0), |r| r.size());
        let width = w - 2.0 * self.pad();
        self.screen.set_size(width, h);
        let cw = self.layout.char_width().max(1.0);
        let lh = self.layout.line_height().max(1.0);
        // Allow a cell of rounding at split boundaries in addition to
        // the window's full line-height divider (not a one-cell divider).
        let viewport = ((width / cw).max(1.0) as usize, (h / lh).max(2.0) as usize, (Screen::gap(&self.layout) / cw).ceil() as usize + 1);
        if self.reported_viewport != Some(viewport) {
            self.reported_viewport = Some(viewport);
            self.send(Input::Viewport { columns: viewport.0, rows: viewport.1, split_gap: viewport.2 });
        }
        (w, h)
    }

    fn send(&mut self, input: Input) {
        self.host.send(input);
    }

    fn report_pointer(&mut self, code: usize, release: bool) -> bool {
        // Shift retains editor selection, even in a TUI with mouse reporting.
        if self.mods.shift_key() {
            return false;
        }
        let mods = 8 * usize::from(self.mods.alt_key()) + 16 * usize::from(self.mods.control_key());
        let Some(input) = self.screen.pointer(&self.layout, self.mouse.0 - self.pad(), self.mouse.1, code + mods, release) else {
            return false;
        };
        self.send(input);
        true
    }

    fn redraw(&self) {
        if let Some(r) = &self.renderer {
            r.window.request_redraw();
        }
    }

    fn quit(&mut self, event_loop: &ActiveEventLoop) {
        self.quitting = true;
        event_loop.exit();
    }

    fn take_outputs(&mut self, event_loop: &ActiveEventLoop) {
        while let Ok(event) = self.events.try_recv() {
            match event {
                Event::Output(Output::Snapshot(s)) => {
                    let now = Instant::now();
                    self.latency.snapshot.extend(s.answers.iter().map(|at| now - *at));
                    self.unanswered.extend(s.answers.iter().copied());
                    self.size();
                    for input in self.screen.take(&mut self.layout, *s) {
                        self.send(input);
                    }
                }
                Event::Output(Output::Capture { id, after }) => self.captures.push((id, after)),
                Event::Output(Output::CancelCapture { id }) => self.captures.retain(|(pending, _)| *pending != id),
                // Every key a window gets can be sent.
                Event::Output(Output::Bindings(_) | Output::Session(_)) => {}
                Event::Output(Output::Clipboard(text)) => {
                    if let Some(c) = &self.clipboard {
                        c.store(text);
                    }
                }
                Event::Output(Output::Quit) => self.quit(event_loop),
                Event::Failed(_) if self.quitting => {}
                Event::Failed(e) | Event::Output(Output::Refused(e)) => {
                    eprintln!("techne: {e}");
                    self.failed = true;
                    self.quit(event_loop);
                }
                Event::Ended if self.quitting => {}
                Event::Ended if self.host.restart() => {
                    self.reported_viewport = None;
                    self.captures.clear();
                    self.capture_epoch += 1;
                    if let Some(link) = &mut self.desktop {
                        link.restore(&mut self.host);
                    }
                    eprintln!("techne: the runtime stopped; a new one has the unsaved edits");
                }
                Event::Ended => {
                    eprintln!("techne: the runtime stopped before it had input");
                    self.quit(event_loop);
                }
            }
        }
        self.redraw();
    }

    fn draw(&mut self) {
        let (win_w, _) = self.size();
        let (pad, lh, scale) = (self.pad(), self.layout.line_height(), self.scale());
        let width = win_w - 2.0 * pad;
        self.screen.frame(&mut self.layout);
        let Some(snap) = &self.screen.snap else { return };
        // The snapshot's styles, as colours: a style's fg (or bg) over a
        // fallback, resolved here because every piece and rectangle is
        // one colour. Weight, slant, family and height shape the text
        // (`screen::shape_runs`).
        let fg_of = |id: StyleId, fallback: Rgb| style_fg(snap, id, fallback);
        let default = snap.panes.first().map(|p| snap.style(p.default)).unwrap_or_default();
        let frame_fg = default.fg.map(rgb).unwrap_or(FALLBACK_FG);
        let frame_bg = default.bg.map(rgb).unwrap_or(FALLBACK_BG);

        let mut old = std::mem::take(&mut self.labels);
        let minibuffer = snap.minibuffer.iter().flat_map(|m| {
            let runs = m.rows.iter().flat_map(|r| r.columns.iter().flatten()).map(|r| r.text.clone());
            [m.prompt.clone(), m.input.clone(), m.input[..m.caret.min(m.input.len())].to_string()].into_iter().chain(runs)
        });
        let hints = snap.key_hints.iter().flat_map(|h| [h.key.clone(), h.description.clone()]).chain([" : ".to_string()]);
        // Each pane's gutter: line numbers on the first visual line of each
        // line, right-aligned, and the end-of-buffer marker below the text.
        let gutters: Vec<Vec<(f32, String, Option<bool>)>> = snap
            .panes
            .iter()
            .zip(&self.screen.shown)
            .map(|(pane, shown)| {
                let text = &pane.text;
                let current = text.byte_to_line(pane.head());
                let width = pane.display.gutter(text.len_lines());
                let numbers = shown.placed.iter().filter(|_| shown.area.gutter > 0.0).filter_map(|p| {
                    let n = text.byte_to_line(p.seg.start);
                    (text.line_to_byte(n) == p.seg.start)
                        .then(|| (p.top, pane.display.number(n, current, width).trim().to_string(), Some(n == current)))
                });
                let end = shown.placed.last().map_or(0.0, |p| p.top + p.height());
                let rows = ((shown.area.text - end).max(0.0) / lh).ceil() as usize;
                let markers = pane.display.eob_marker.iter().flat_map(|m| (0..rows).map(move |k| (end + k as f32 * lh, m.clone(), None)));
                numbers.chain(markers).collect()
            })
            .collect();
        let texts = snap
            .panes
            .iter()
            .map(|p| p.status.clone())
            .chain([snap.echo.clone()])
            .chain(minibuffer)
            .chain(hints)
            .chain(gutters.iter().flatten().map(|(_, t, _)| t.clone()))
            .chain(snap.completion.iter().flat_map(|c| c.rows.iter().flat_map(|r| r.columns.iter().flatten()).map(|r| r.text.clone())));
        // Chrome in its face's weight and slant: the mode lines, the prompt.
        let mode_line_style = |focused: bool, pane: &techne_editor::present::Pane| {
            let line = if focused { snap.chrome.mode_line } else { snap.chrome.mode_line_inactive };
            snap.style(pane.default).patch(&snap.style(line))
        };
        let status_keys: Vec<String> =
            snap.panes.iter().enumerate().map(|(i, p)| label_key(&p.status, &mode_line_style(i == snap.focus, p))).collect();
        let prompt_style = snap.style(snap.chrome.prompt);
        let prompt_key = snap.minibuffer.as_ref().map(|m| label_key(&m.prompt, &prompt_style));
        let styled = snap
            .panes
            .iter()
            .enumerate()
            .map(|(i, p)| (status_keys[i].clone(), p.status.clone(), mode_line_style(i == snap.focus, p)))
            .chain(snap.minibuffer.iter().map(|m| (label_key(&m.prompt, &prompt_style), m.prompt.clone(), prompt_style.clone())))
            .chain(snap.minibuffer.iter().flat_map(|m| {
                m.rows.iter().enumerate().flat_map(move |(i, row)| {
                    row.columns.iter().flatten().map(move |run| {
                        let style = minibuffer_run_style(snap, run, m.selected == Some(i));
                        (label_key(&run.text, &style), run.text.clone(), style)
                    })
                })
            }));
        let plain = texts.map(|t| (t.clone(), t, Style::default()));
        self.labels = plain
            .chain(styled)
            .map(|(key, text, style)| {
                let (w, s) = (style.weight.unwrap_or(Weight::Normal), style.slant.unwrap_or(Slant::Normal));
                let b = old.remove(&key).unwrap_or_else(|| self.layout.label_styled(&text, width, w, s));
                (key, b)
            })
            .collect();

        let mut rects: Vec<(Rect, Rgb)> = Vec::new();
        let mut pieces: Vec<Piece> = Vec::new();
        // Images: where each is drawn, the part of that shown, and it.
        let mut images: Vec<(Rect, Rect, techne_editor::images::Image)> = Vec::new();
        for (i, (pane, shown)) in snap.panes.iter().zip(&self.screen.shown).enumerate() {
            let focused = i == snap.focus;
            let area = shown.area;
            let pane_left = pad + area.left;
            let left = pad + area.text_left();
            let clip = Rect { x: left, y: area.top, w: area.text_width(), h: area.text };
            let gutter_clip = Rect { x: pane_left, y: area.top, w: area.width, h: area.text };
            for (y, text, number) in &gutters[i] {
                let w = self.labels.get(text).map_or(0.0, line_width);
                let (x, color) = match number {
                    Some(current) => (
                        left - self.layout.char_width() - w,
                        fg_of(if *current { snap.chrome.line_number_current } else { snap.chrome.line_number }, frame_fg),
                    ),
                    None => (pane_left, fg_of(snap.chrome.eob_marker, frame_fg)),
                };
                pieces.push(Piece { source: Source::Label(text), left: x, top: area.top + y, clip: gutter_clip, color });
            }
            let place = |r: Rect| Rect { x: r.x + left, y: r.y + area.top, ..r }.intersect(clip);
            // The pane's own background: panes need not share the frame's
            // (the first pane's, which clears it), once a buffer's
            // default face is its own.
            if let Some(bg) = snap.style(pane.default).bg {
                rects.push((Rect { x: pane_left, y: area.top, w: area.width, h: area.text }, rgb(bg)));
            }
            let pane_fg = snap.style(pane.default).fg.map(rgb).unwrap_or(frame_fg);
            let (first, last) = (shown.placed.first().map_or(0, |p| p.seg.start), shown.placed.last().map_or(0, |p| p.seg.end));
            let layer_start = if shown.placed.is_empty() { pane.layers.len() } else { pane.layers.partition_point(|h| h.to <= first) };
            // Underlines and strikes, drawn after the selections'
            // backgrounds: a region over an underlined link keeps its
            // underline, as its face leaves it unset. Each is (rect, colour,
            // underline?); one a face turns off (`#f`) over a range is
            // taken away there, from what is under it.
            let mut deco: Vec<(Rect, Rgb, bool)> = Vec::new();
            let mut cancel: Vec<(Rect, bool)> = Vec::new();
            let decorate = |style: &Style, covered: &layout::Covered, deco: &mut Vec<(Rect, Rgb, bool)>, cancel: &mut Vec<(Rect, bool)>| {
                // Under the text only: a line break's box is no text. Each
                // line's own height places them: a heading's underline is
                // under the heading.
                let lines = |at: Offset| covered.text.iter().map(move |r| Rect { y: r.y + at(r.h, scale), h: scale.max(1.0), ..*r });
                let (under, strike): (Offset, Offset) = (|h, scale| h - scale.max(1.0) - 1.0, |h, _| h / 2.0);
                match style.underline {
                    Some((Underline::None, _)) => cancel.extend(lines(under).map(|r| (r, true))),
                    Some((_, color)) => {
                        let c = color.map(rgb).or(style.fg.map(rgb)).unwrap_or(pane_fg);
                        deco.extend(lines(under).map(|r| (r, c, true)));
                        // Extending, from each line break it covers to the
                        // pane's edge: a rule across the pane.
                        if style.extend == Some(true) {
                            deco.extend(covered.breaks.iter().map(|r| {
                                (
                                    Rect { x: r.x, y: r.y + under(r.h, scale), w: (area.text_width() - r.x).max(0.0), h: scale.max(1.0) },
                                    c,
                                    true,
                                )
                            }));
                        }
                    }
                    None => {}
                }
                match style.strike {
                    Some(false) => cancel.extend(lines(strike).map(|r| (r, false))),
                    Some(true) => deco.extend(lines(strike).map(|r| (r, style.fg.map(rgb).unwrap_or(pane_fg), false))),
                    None => {}
                }
            };
            // The pane's default face's, under everything else's.
            let default_style = snap.style(pane.default);
            if default_style.underline.is_some_and(|(k, _)| k != Underline::None) || default_style.strike == Some(true) {
                decorate(&default_style, &layout::selection(&self.layout, &shown.placed, first, last), &mut deco, &mut cancel);
            }
            for h in pane.layers[layer_start..].iter().take_while(|h| h.from <= last) {
                let Some(style) = snap.styles.get(h.style as usize) else { continue };
                if !needs_geometry(style) {
                    continue;
                }
                let covered = layout::selection(&self.layout, &shown.placed, h.from, h.to);
                if let Some(bg) = style.bg {
                    let bg = rgb(bg);
                    // An extending background reaches the pane's edge on
                    // the last visual line of each segment whose line
                    // break the range covers (its end is at the break).
                    let extended: Vec<f32> = if style.extend == Some(true) {
                        shown
                            .placed
                            .iter()
                            .filter(|p| h.from <= p.seg.end && h.to > p.seg.end)
                            .map(|p| p.top + p.lines.last().map_or(0.0, |l| l.top))
                            .collect()
                    } else {
                        Vec::new()
                    };
                    for r in covered.all() {
                        let r = if extended.iter().any(|&y| (r.y - y).abs() < 0.5) {
                            Rect { w: (left + area.text_width()) - (r.x + left), ..*r }
                        } else {
                            *r
                        };
                        rects.extend(place(r).map(|r| (r, bg)));
                    }
                }
                decorate(style, &covered, &mut deco, &mut cancel);
            }
            let region = snap.style(snap.chrome.region);
            if needs_geometry(&region) {
                for &(a, h) in pane.selections.iter().filter(|(a, h)| a != h) {
                    let sel = layout::selection(&self.layout, &shown.placed, a.min(h), a.max(h));
                    if let Some(bg) = region.bg {
                        rects.extend(sel.all().filter_map(|r| Some((place(*r)?, rgb(bg)))));
                    }
                    // The region's own decorations, over (or taking away)
                    // what is under it.
                    if region.underline.is_some() || region.strike.is_some() {
                        for r in sel.text.iter().flat_map(|r| [Rect { y: r.y + r.h - scale.max(1.0) - 1.0, h: scale.max(1.0), ..*r }]) {
                            if region.underline.is_some() {
                                cancel.push((r, true));
                            }
                        }
                        for r in sel.text.iter().map(|r| Rect { y: r.y + r.h / 2.0, h: scale.max(1.0), ..*r }) {
                            if region.strike.is_some() {
                                cancel.push((r, false));
                            }
                        }
                        decorate(&region, &sel, &mut deco, &mut Vec::new());
                    }
                }
            }
            // Inlays: backgrounds here; foregrounds are painted per glyph on the segment.
            if shown.placed.iter().any(|p| p.inlays.shown().any(|(_, _, id)| snap.styles.get(id as usize).and_then(|s| s.bg).is_some())) {
                for (r, style) in layout::inlays(&self.layout, &shown.placed) {
                    if let Some(bg) = snap.styles.get(style as usize).and_then(|s| s.bg) {
                        rects.extend(place(r).map(|r| (r, rgb(bg))));
                    }
                }
            }
            for (r, c, under) in deco {
                let kept = cancel.iter().filter(|(_, u)| *u == under).fold(vec![r], |parts, (hole, _)| {
                    parts.into_iter().flat_map(|p| if (p.y - hole.y).abs() < 0.5 { p.minus(*hole) } else { vec![p] }).collect()
                });
                rects.extend(kept.into_iter().filter_map(|r| Some((place(r)?, c))));
            }
            if pane.cursor != CursorShape::Hidden
                && let Some(c) = layout::caret(&self.layout, &shown.placed, &pane.text, pane.head())
            {
                let w = match pane.cursor {
                    CursorShape::Bar => 2.0 * scale,
                    CursorShape::Block => c.w,
                    CursorShape::Hidden => unreachable!("hidden panes have no caret rectangle"),
                };
                let caret = snap.style(if focused && snap.minibuffer.is_none() { snap.chrome.cursor } else { snap.chrome.cursor_inactive });
                let color = caret.bg.or(caret.fg).map(rgb).unwrap_or(pane_fg);
                rects.extend(place(Rect { w, ..c }).map(|r| (r, color)));
            }
            for b in &pane.blocks {
                if let Some((column, cols, rows)) = b.grid {
                    let cw = self.layout.char_width();
                    let line = pane.text.byte_to_line(b.at);
                    if let Some(first) = shown.placed.first() {
                        let first_line = pane.text.byte_to_line(first.seg.start);
                        let at = Rect {
                            x: left + column as f32 * cw,
                            y: area.top + first.top + (line as f32 - first_line as f32) * lh,
                            w: cols as f32 * cw,
                            h: rows as f32 * lh,
                        };
                        if let Some(shown) = at.intersect(clip) {
                            images.push((at, shown, b.image.clone()));
                        }
                    }
                }
            }
            let mut layer_i = layer_start;
            let region_fg = region.fg.map(rgb);
            for p in &shown.placed {
                // Its blocks, above its text.
                images.extend(p.blocks.iter().filter_map(|(r, image)| {
                    let at = Rect { x: r.x + left, y: r.y + area.top, ..*r };
                    Some((at, at.intersect(clip)?, image.clone()))
                }));
                while layer_i < pane.layers.len() && pane.layers[layer_i].to <= p.seg.start {
                    layer_i += 1;
                }
                let mut layer_end = layer_i;
                while layer_end < pane.layers.len() && pane.layers[layer_end].from < p.seg.end {
                    layer_end += 1;
                }
                let colors = layout::segment_colors(p, pane_fg, &pane.layers[layer_i..layer_end], &pane.selections, region_fg, |id| {
                    snap.styles.get(id as usize).and_then(|s| s.fg).map(rgb)
                });
                let source = if colors.is_empty() {
                    Source::Segment(&p.key)
                } else if let Some(key) = self.layout.paint(&p.key, colors) {
                    Source::Painted(key)
                } else {
                    Source::Segment(&p.key)
                };
                segment_pieces(p, source, clip, pane_fg, &mut pieces);
            }
            // The mode line spans the pane and the gaps beside it; a divider
            // is in the middle of the gap on its right.
            let gap = Screen::gap(&self.layout);
            let from = if area.left > 0.0 { pane_left - gap / 2.0 } else { 0.0 };
            let to = if area.gap { pane_left + area.width + gap / 2.0 } else { win_w };
            if area.gap {
                let border = snap.style(snap.chrome.border);
                let color = border.bg.or(border.fg).map(rgb).unwrap_or(frame_bg);
                rects.push((Rect { x: to - scale / 2.0, y: area.top, w: scale, h: area.text + lh }, color));
            }
            if area.mode_line {
                let line = Rect { x: from, y: area.top + area.text, w: to - from, h: lh };
                let style = mode_line_style(focused, pane);
                rects.push((line, style.bg.map(rgb).unwrap_or(frame_bg)));
                pieces.push(Piece {
                    source: Source::Label(&status_keys[i]),
                    left: pane_left,
                    top: line.y,
                    clip: line,
                    color: style.fg.map(rgb).unwrap_or(frame_fg),
                });
            }
        }
        let cx =
            DrawCx { screen: &self.screen, layout: &self.layout, labels: &self.labels, snap, win_w, pad, lh, scale, frame_bg, frame_fg };
        Self::draw_completion(&cx, &mut rects, &mut pieces);
        Self::draw_minibuffer(&cx, prompt_key.as_deref(), &mut rects, &mut pieces);
        Self::draw_hints(&cx, &mut pieces);
        let echo = Rect { x: 0.0, y: self.screen.echo_top(&self.layout), w: win_w, h: lh };
        pieces.push(Piece { source: Source::Label(&snap.echo), left: pad, top: echo.y, clip: echo, color: frame_fg });

        let (fonts, buffers) = self.layout.split();
        let texts: Vec<TextPiece> = pieces
            .iter()
            .filter_map(|p| {
                let buffer = match &p.source {
                    Source::Segment(key) => buffers.get(key)?,
                    Source::Painted(key) => buffers.painted(key)?,
                    Source::Label(text) => self.labels.get(*text)?,
                };
                Some(TextPiece { buffer, left: p.left, top: p.top, clip: p.clip, color: p.color })
            })
            .collect();
        let Some(renderer) = &mut self.renderer else { return };
        let capture = !self.capture_in_flight && self.captures.iter().any(|(_, after)| snap.id >= *after);
        if renderer.draw(fonts, frame_bg, &rects, &images, &texts, capture) {
            if let Some(link) = &mut self.desktop {
                link.place(snap, &self.screen.shown, (pad, Screen::gap(&self.layout), scale), renderer.size(), !self.unanswered.is_empty());
            }
            if capture {
                let readback = renderer.captured.take().unwrap_or_else(|| Err("the renderer did not produce a capture".into()));
                let snap_id = snap.id;
                self.finish_capture(snap_id, readback);
            }
            let now = Instant::now();
            self.latency.frame.extend(self.unanswered.drain(..).map(|at| now - at));
        } else {
            renderer.window.request_redraw();
        }
    }

    /// In-buffer completion's popup: below the line of the text it completes,
    /// aligned with its start (above when there is more room there), over the pane's text.
    fn draw_completion<'a>(cx: &DrawCx<'a, '_>, rects: &mut Vec<(Rect, Rgb)>, pieces: &mut Vec<Piece<'a>>) {
        let &DrawCx { screen, layout, labels, snap, win_w, pad, lh, frame_bg, frame_fg, .. } = cx;
        let Some(c) = &snap.completion else { return };
        let Some((pane, shown)) = snap.panes.iter().zip(&screen.shown).find(|(p, _)| p.view == c.view) else { return };
        let Some(caret) = layout::caret(layout, &shown.placed, &pane.text, c.at) else { return };
        let (area, cw) = (shown.area, layout.char_width());
        let w = |t: &str| labels.get(t).map_or(0.0, line_width);
        let columns = c.rows.iter().map(|r| r.columns.len()).max().unwrap_or(0);
        let stops: Vec<f32> = (0..columns)
            .scan(cw * 0.5, |x, k| {
                let stop = *x;
                *x += c
                    .rows
                    .iter()
                    .filter_map(|r| r.columns.get(k))
                    .map(|runs| runs.iter().map(|r| w(&r.text)).sum::<f32>())
                    .fold(0.0, f32::max)
                    + 2.0 * cw;
                Some(stop)
            })
            .collect();
        let ends = c
            .rows
            .iter()
            .filter_map(|r| Some(stops[r.columns.len().checked_sub(1)?] + r.columns.last()?.iter().map(|r| w(&r.text)).sum::<f32>()));
        let width = (ends.fold(0.0, f32::max) + cw * 0.5).max(15.0 * cw).min(win_w - 2.0 * pad);
        let x = (pad + area.text_left() + caret.x).min(win_w - pad - width).max(0.0);
        let (below, above) = (((area.text - caret.y - lh) / lh).floor().max(0.0) as usize, (caret.y / lh).floor() as usize);
        let n = c.rows.len().min(below.max(above));
        let top = if n <= below || below >= above { area.top + caret.y + lh } else { area.top + caret.y - n as f32 * lh };
        let hole = Rect { x, y: top, w: width, h: n as f32 * lh };
        *pieces = std::mem::take(pieces)
            .into_iter()
            .flat_map(|p| p.clip.minus(hole).into_iter().map(move |clip| Piece { clip, ..p.clone() }))
            .collect();
        let popup = snap.style(snap.chrome.completion);
        let popup_fg = popup.fg.map(rgb).unwrap_or(frame_fg);
        rects.push((hole, popup.bg.map(rgb).unwrap_or(frame_bg)));
        for (i, row) in c.rows.iter().take(n).enumerate() {
            let line = Rect { y: top + i as f32 * lh, h: lh, ..hole };
            if c.selected == Some(i) {
                let chosen = popup.patch(&snap.style(snap.chrome.completion_selected));
                rects.push((line, chosen.bg.map(rgb).unwrap_or(frame_bg)));
            }
            for (runs, &stop) in row.columns.iter().zip(&stops) {
                runs.iter().fold(x + stop, |at, run| {
                    let run_style = run.style.map(|id| snap.style(id)).unwrap_or_default();
                    let effective = if c.selected == Some(i) {
                        popup.patch(&run_style).patch(&snap.style(snap.chrome.completion_selected))
                    } else {
                        popup.patch(&run_style)
                    };
                    let color = effective.fg.map(rgb).unwrap_or(popup_fg);
                    pieces.push(Piece { source: Source::Label(&run.text), left: at, top: line.y, clip: line, color });
                    at + w(&run.text)
                });
            }
        }
    }

    /// Minibuffer prompt, input line, caret, and candidate rows.
    fn draw_minibuffer<'a>(cx: &DrawCx<'a, '_>, prompt_key: Option<&'a str>, rects: &mut Vec<(Rect, Rgb)>, pieces: &mut Vec<Piece<'a>>) {
        let &DrawCx { screen, layout, labels, snap, win_w, pad, lh, scale, frame_bg, frame_fg } = cx;
        let Some(m) = &snap.minibuffer else { return };
        let top = screen.minibuffer_top(layout);
        let w = |t: &str| labels.get(t).map_or(0.0, line_width);
        let line = |i: usize| Rect { x: 0.0, y: top + i as f32 * lh, w: win_w, h: lh };
        fn at(text: &str, left: f32, line: Rect, color: Rgb) -> Piece<'_> {
            Piece { source: Source::Label(text), left, top: line.y, clip: line, color }
        }
        let selected = snap.style(snap.chrome.selected);
        let selected_bg = selected.bg.map(rgb).unwrap_or(frame_bg);
        let prompt_key = prompt_key.unwrap_or(&m.prompt);
        let prompt = w(prompt_key);
        if m.input_selected {
            rects.push((line(0), selected_bg));
        }
        pieces.push(at(prompt_key, pad, line(0), style_fg(snap, snap.chrome.prompt, frame_fg)));
        pieces.push(at(
            &m.input,
            pad + prompt,
            line(0),
            if m.input_selected { selected.fg.map(rgb).unwrap_or(frame_fg) } else { frame_fg },
        ));
        let caret = prompt + w(&m.input[..m.caret.min(m.input.len())]);
        let cursor = snap.style(snap.chrome.cursor);
        rects.push((Rect { x: pad + caret, y: top, w: 2.0 * scale, h: lh }, cursor.bg.or(cursor.fg).map(rgb).unwrap_or(frame_fg)));
        let lines = ((screen.echo_top(layout) - top) / lh).round() as usize;
        let shown = &m.rows[..m.rows.len().min(lines.saturating_sub(1))];
        let columns = shown.iter().map(|r| r.columns.len()).max().unwrap_or(0);
        let run_width = |i, run: &techne_editor::present::Run| {
            let style = minibuffer_run_style(snap, run, m.selected == Some(i));
            w(&label_key(&run.text, &style))
        };
        let gap = 2.0 * w(" ").max(lh / 3.0);
        let stops: Vec<f32> = (0..columns)
            .scan(0.0, |x, c| {
                let stop = *x;
                *x += shown
                    .iter()
                    .enumerate()
                    .filter_map(|(i, row)| row.columns.get(c).map(|runs| runs.iter().map(|run| run_width(i, run)).sum::<f32>()))
                    .fold(0.0, f32::max)
                    + gap;
                Some(stop)
            })
            .collect();
        for (i, row) in shown.iter().enumerate() {
            if m.selected == Some(i) {
                rects.push((line(i + 1), selected_bg));
            }
            for (runs, &stop) in row.columns.iter().zip(&stops) {
                let mut x = stop;
                for run in runs {
                    let style = minibuffer_run_style(snap, run, m.selected == Some(i));
                    let shaped = label_key(&run.text, &style);
                    let (key, _) = labels.get_key_value(&shaped).expect("candidate was shaped");
                    if let Some(bg) = style.bg {
                        rects.push((Rect { x: pad + x, w: w(key), ..line(i + 1) }, rgb(bg)));
                    }
                    pieces.push(at(key, pad + x, line(i + 1), style.fg.map(rgb).unwrap_or(frame_fg)));
                    x += w(key);
                }
            }
        }
    }

    /// which-key: keys right-aligned in their column, " : ", what they do.
    fn draw_hints<'a>(cx: &DrawCx<'a, '_>, pieces: &mut Vec<Piece<'a>>) {
        let &DrawCx { screen, layout, snap, win_w, pad, lh, frame_fg, .. } = cx;
        let (cw, top) = (layout.char_width(), screen.hints_top(layout));
        let mut column_left = 0;
        for column in screen.hint_columns(layout) {
            let keys = column.iter().map(|h| h.key.chars().count()).max().unwrap_or(0);
            let descriptions = column.iter().map(|h| h.description.chars().count()).max().unwrap_or(0);
            for (r, h) in column.iter().enumerate() {
                let y = top + r as f32 * lh;
                let key = column_left + keys - h.key.chars().count();
                let line = Rect { x: 0.0, y, w: win_w, h: lh };
                let at = |text: &'static str, chars: usize, color| Piece {
                    source: Source::Label(text),
                    left: pad + chars as f32 * cw,
                    top: y,
                    clip: line,
                    color,
                };
                pieces.push(Piece {
                    source: Source::Label(&h.key),
                    left: pad + key as f32 * cw,
                    top: y,
                    clip: line,
                    color: style_fg(snap, snap.chrome.which_key_key, frame_fg),
                });
                pieces.push(at(" : ", column_left + keys, style_fg(snap, snap.chrome.which_key_separator, frame_fg)));
                let color = match h.face {
                    Some(id) => style_fg(snap, id, frame_fg),
                    None if h.prefix => style_fg(snap, snap.chrome.which_key_group, frame_fg),
                    None => frame_fg,
                };
                pieces.push(Piece {
                    source: Source::Label(&h.description),
                    left: pad + (column_left + keys + 3) as f32 * cw,
                    top: y,
                    clip: line,
                    color,
                });
            }
            column_left += keys + 3 + descriptions + techne_editor::hints::GAP;
        }
    }

    /// Submit a completed GPU frame readback to the capture worker.
    fn finish_capture(&mut self, snapshot: u64, readback: Result<render::Readback, String>) {
        let mut ids = Vec::new();
        self.captures.retain(|(id, after)| {
            if snapshot >= *after {
                ids.push(*id);
                false
            } else {
                true
            }
        });
        let job = capture::Job {
            epoch: self.capture_epoch,
            ids,
            finish: Box::new(move || {
                readback.and_then(|r| r.finish()).map(|mut frame| {
                    frame.snapshot = snapshot;
                    frame
                })
            }),
        };
        match self.capture_worker.submit(job) {
            Ok(()) => self.capture_in_flight = true,
            Err(job) => {
                for id in job.ids {
                    self.host.captured(id, Err("capture worker unavailable".into()));
                }
            }
        }
    }

    fn bench_step(&mut self, event_loop: &ActiveEventLoop) {
        let Some(b) = &mut self.bench else { return };
        let now = Instant::now();
        if b.sent < b.keys {
            if now >= b.next {
                let key = BENCH_KEYS[b.sent % BENCH_KEYS.len()].to_string();
                b.sent += 1;
                b.next = now + Duration::from_millis(12);
                let next = b.next;
                self.send(Input::Key { key, at: now });
                event_loop.set_control_flow(ControlFlow::WaitUntil(next));
            } else {
                event_loop.set_control_flow(ControlFlow::WaitUntil(b.next));
            }
        } else if self.latency.frame.len() >= b.keys {
            self.latency.report();
            if std::env::var_os("TECHNE_BENCH_SLOW").is_some() {
                for (i, d) in self.latency.frame.iter().enumerate().filter(|(_, d)| d.as_millis() >= 10) {
                    eprintln!("slow: key {i} {:?} {:.1}ms", BENCH_KEYS[i % BENCH_KEYS.len()], d.as_secs_f64() * 1e3);
                }
            }
            self.quit(event_loop);
        } else {
            event_loop.set_control_flow(ControlFlow::WaitUntil(now + Duration::from_millis(5)));
        }
    }
}

/// Winit has one event loop per process. Each output gets a frontend of
/// the same editor runtime, with its own renderer, viewport and split tree.
struct Frames(Vec<App>);

impl ApplicationHandler<Wake> for Frames {
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        for app in &mut self.0 {
            app.resumed(event_loop);
        }
    }
    fn user_event(&mut self, event_loop: &ActiveEventLoop, event: Wake) {
        let index = match event {
            Wake::Runtime(i) | Wake::Desktop(i, _) | Wake::Captured(i, _) => i,
        };
        if let Some(app) = self.0.get_mut(index) {
            app.user_event(event_loop, event);
        }
    }
    fn window_event(&mut self, event_loop: &ActiveEventLoop, id: WindowId, event: WindowEvent) {
        if let Some(app) = self.0.iter_mut().find(|app| app.renderer.as_ref().is_some_and(|r| r.window.id() == id)) {
            app.window_event(event_loop, id, event);
        }
    }
    fn about_to_wait(&mut self, event_loop: &ActiveEventLoop) {
        let mut next = None;
        for app in &mut self.0 {
            app.about_to_wait(event_loop);
            if let ControlFlow::WaitUntil(time) = event_loop.control_flow() {
                next = Some(next.map_or(time, |t: Instant| t.min(time)));
            }
        }
        if let Some(time) = next {
            event_loop.set_control_flow(ControlFlow::WaitUntil(time));
        }
    }
    fn exiting(&mut self, event_loop: &ActiveEventLoop) {
        for app in &mut self.0 {
            app.exiting(event_loop);
        }
    }
}

impl App {
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        if self.renderer.is_some() {
            return;
        }
        let title = format!("techne — {}", self.args.common.path.as_ref().map_or("*scratch*".into(), |p| p.display().to_string()));
        let attrs = Window::default_attributes().with_title(title).with_inner_size(winit::dpi::LogicalSize::new(900.0, 700.0));
        let window = Arc::new(event_loop.create_window(attrs).expect("a window"));
        let scale = window.scale_factor() as f32;
        self.layout = Layout::new(self.args.size * scale, &self.args.font);
        self.clipboard = match window.display_handle().map(|h| h.as_raw()) {
            // SAFETY: the display outlives the clipboard: it is dropped in
            // `exiting`, before the event loop closes the connection.
            Ok(RawDisplayHandle::Wayland(h)) => Some(unsafe { smithay_clipboard::Clipboard::new(h.display.as_ptr()) }),
            _ => None,
        };
        self.renderer = Some(Renderer::new(window, event_loop.owned_display_handle()));
        if let Some(b) = &mut self.bench {
            b.next = Instant::now() + Duration::from_millis(300);
        }
        self.redraw();
    }

    fn user_event(&mut self, event_loop: &ActiveEventLoop, event: Wake) {
        match event {
            Wake::Runtime(_) => self.take_outputs(event_loop),
            Wake::Desktop(_, state) => {
                if let Some(link) = &mut self.desktop {
                    link.update(state, &mut self.host);
                }
            }
            Wake::Captured(_, c) => {
                self.capture_in_flight = false;
                // A completion from before a restart must never answer a
                // reused Scheme request id in the new runtime.
                if c.epoch == self.capture_epoch {
                    for id in c.ids {
                        self.host.captured(id, c.result.clone());
                    }
                }
                self.redraw();
            }
        }
    }

    fn window_event(&mut self, event_loop: &ActiveEventLoop, _: WindowId, event: WindowEvent) {
        match event {
            WindowEvent::CloseRequested => self.quit(event_loop),
            WindowEvent::Resized(size) => {
                if let Some(r) = &mut self.renderer {
                    r.resize(size.width, size.height);
                }
                self.redraw();
            }
            WindowEvent::ModifiersChanged(m) => self.mods = m.state(),
            WindowEvent::Focused(focused) => {
                self.send(Input::Focus { focused });
                if focused && let Some(text) = self.clipboard.as_ref().and_then(|c| c.load().ok()) {
                    self.send(Input::Clipboard { text });
                }
                if !focused {
                    self.mouse_button = None;
                    self.screen.release();
                }
            }
            WindowEvent::KeyboardInput { event, .. } if event.state == ElementState::Pressed && self.bench.is_none() => {
                if let Some(key) = keys::key_name(&event.logical_key, self.mods) {
                    self.send(Input::Key { key, at: Instant::now() });
                }
            }
            WindowEvent::CursorMoved { position, .. } => {
                self.mouse = (position.x as f32, position.y as f32);
                if !self.report_pointer(32 + self.mouse_button.unwrap_or(3), false)
                    && let Some(i) = self.screen.drag(&self.layout, self.mouse.0 - self.pad(), self.mouse.1)
                {
                    self.send(i);
                }
            }
            WindowEvent::MouseInput { state, button, .. } => {
                let code = match button {
                    MouseButton::Left => 0,
                    MouseButton::Middle => 1,
                    MouseButton::Right => 2,
                    _ => return,
                };
                let pressed = state == ElementState::Pressed;
                self.mouse_button = pressed.then_some(code);
                if self.report_pointer(code, !pressed) || code != 0 {
                    if !pressed {
                        self.screen.release();
                    }
                    return;
                }
                if pressed {
                    let (x, y) = (self.mouse.0 - self.pad(), self.mouse.1);
                    if let Some(i) = self.screen.press(&self.layout, x, y, self.mods.shift_key()) {
                        self.send(i);
                    }
                } else {
                    self.screen.release();
                }
            }
            WindowEvent::MouseWheel { delta, .. } => {
                let lines = match delta {
                    MouseScrollDelta::LineDelta(_, y) => (-y * 3.0).round() as i64,
                    MouseScrollDelta::PixelDelta(p) => (-p.y as f32 / self.layout.line_height()).round() as i64,
                };
                if lines != 0 && self.report_pointer(if lines < 0 { 64 } else { 65 }, false) {
                    return;
                }
                if let Some(i) = (lines != 0)
                    .then(|| {
                        let x = self.mouse.0 - self.pad();
                        self.screen.wheel(&mut self.layout, x, self.mouse.1, lines)
                    })
                    .flatten()
                {
                    self.send(i);
                    self.redraw();
                }
            }
            WindowEvent::RedrawRequested => self.draw(),
            _ => {}
        }
    }

    /// Wake when a key or click may have waited long enough for its
    /// answer to say the runtime is busy (`host::BUSY_AFTER`), and say it.
    fn about_to_wait(&mut self, event_loop: &ActiveEventLoop) {
        match self.host.busy_from() {
            Some(at) if at > Instant::now() => event_loop.set_control_flow(ControlFlow::WaitUntil(at)),
            busy => {
                if busy.is_some() && self.screen.busy() {
                    self.redraw();
                }
                event_loop.set_control_flow(ControlFlow::Wait);
            }
        }
        self.bench_step(event_loop);
    }

    /// The clipboard goes while the Wayland connection it uses is still
    /// open: the event loop closes it when it returns, before `App` goes.
    fn exiting(&mut self, _: &ActiveEventLoop) {
        self.clipboard = None;
        self.renderer = None;
    }
}

/// Run the editor in a window, with the command line's arguments after the
/// command's name.
pub fn main(mut args: Vec<String>) -> ExitCode {
    let frames = if args.first().is_some_and(|s| s == "--desktop-client") {
        let Some(n @ 1..=8) = args.get(1).and_then(|n| n.parse::<usize>().ok()) else {
            eprintln!("techne: invalid desktop frame count");
            return ExitCode::from(2);
        };
        args.drain(..2);
        Some(n)
    } else {
        None
    };
    let args = match self::args(args) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e}");
            return ExitCode::from(2);
        }
    };
    let capture = args.screenshot.is_some() || args.record.is_some() || args.stop_recording;
    if capture {
        let result = (|| {
            let socket = server::socket().ok_or("no XDG_RUNTIME_DIR for the editor socket")?;
            if let Some(path) = &args.screenshot {
                return server::capture(&socket, path);
            }
            let request = if let Some(path) = &args.record {
                server::Request::Record {
                    path: std::path::absolute(path).map_err(|e| e.to_string())?,
                    frames: args.record_frames,
                    interval_ms: args.record_interval,
                }
            } else {
                server::Request::StopRecording
            };
            server::request(&socket, &request)
        })();
        return match result {
            Ok(reply) => {
                println!("{}", serde_json::to_string(&reply).expect("a capture reply"));
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("techne: {e}");
                ExitCode::FAILURE
            }
        };
    }
    if let Some(opened) = args.common.path.as_deref().filter(|_| args.common.open).and_then(|p| server::open_running(p, args.common.wait)) {
        if let Err(e) = opened {
            eprintln!("techne: {e}");
            return ExitCode::FAILURE;
        }
        return ExitCode::SUCCESS;
    }
    // A benchmark's edits are journaled in a temporary file, so they never
    // turn up as unsaved edits of the real one.
    // Only the runtime owner resolves the file and touches its journal.
    let file = args.common.path.clone().filter(|_| !args.common.attach).map(|path| {
        let journal = if args.bench.is_some() {
            std::env::temp_dir().join(format!("techne-bench-{}.journal", std::process::id()))
        } else {
            PathBuf::new()
        };
        File { path, journal }
    });
    let event_loop = EventLoop::<Wake>::with_user_event().build().expect("an event loop");
    let proxy = event_loop.create_proxy();
    let desktop = if let Some(count) = frames {
        match desktop::Link::open(proxy.clone(), count) {
            Ok(link) => Some(link),
            Err(e) => {
                eprintln!("desktop link: {e}");
                return ExitCode::FAILURE;
            }
        }
    } else {
        None
    };
    let (tx, events) = mpsc::channel();
    let load = args.load;
    let launch = desktop.as_ref().map(desktop::Link::launcher);
    let controls = desktop.as_ref().map(|link| (link.frame_selector(), link.interceptor()));
    let setup = move |rt: &mut techne_editor::runtime::Runtime| {
        if let Some(send) = &launch
            && let Err(e) = rt.install_desktop_launcher(send.clone())
        {
            eprintln!("techne: desktop launcher: {e}");
        }
        if let Some((select, intercept)) = &controls
            && let Err(e) = rt.install_desktop_controls(select.clone(), intercept.clone())
        {
            eprintln!("techne: desktop controls: {e}");
        }
        rt.setup_user_session();
        if load {
            // Allocates and computes forever, yielding only when preempted.
            let busy =
                "(lambda () (let loop ((i 0) (acc '())) (loop (+ i 1) (if (> (length acc) 200) '() (cons (make-vector 16 i) acc)))))";
            if let Err(e) = rt.spawn(busy) {
                eprintln!("techne: --load: {e}");
            }
        }
    };
    let delivery = |index, tx: mpsc::Sender<Event>| {
        let proxy = proxy.clone();
        move |e| {
            let _ = tx.send(e);
            let _ = proxy.send_event(Wake::Runtime(index));
        }
    };
    let deliver = delivery(0, tx);
    let (host, _listener) = if args.common.attach {
        let target = args.common.ssh.clone().map_or(Target::Here, Target::Ssh);
        match techne_editor::attach::attach_to(&target, args.common.start, &args.common.profile, args.common.path.as_deref(), deliver) {
            Ok(remote) => (Link::Remote(remote), None),
            Err(server::OpenError::NotRunning) => {
                eprintln!("techne: no editor is running to attach to (--start starts one)");
                return ExitCode::FAILURE;
            }
            Err(server::OpenError::Failed(e)) => {
                eprintln!("techne: {e}");
                return ExitCode::FAILURE;
            }
        }
    } else {
        let host = Host::start(file.clone(), args.common.profile.clone(), setup, deliver);
        // A benchmark's window opens no files for others.
        let listener = args.bench.is_none().then(|| server::listen_for(&host)).flatten();
        (Link::Local(host), listener)
    };
    let cleanup_bench = args.bench.is_some();
    let frame = |index, host, events, desktop| {
        let capture_proxy = proxy.clone();
        let capture_worker = capture::Worker::new(move |c| {
            let _ = capture_proxy.send_event(Wake::Captured(index, c));
        });
        let bench = args.bench.map(|keys| Bench { keys, sent: 0, next: Instant::now() });
        App {
            args: args.clone(),
            host,
            events,
            renderer: None,
            layout: Layout::new(15.0, "monospace"),
            screen: Screen::default(),
            reported_viewport: None,
            labels: HashMap::new(),
            mods: ModifiersState::empty(),
            mouse: (0.0, 0.0),
            mouse_button: None,
            quitting: false,
            failed: false,
            unanswered: Vec::new(),
            latency: Latency::default(),
            bench,
            clipboard: None,
            captures: Vec::new(),
            capture_worker,
            capture_in_flight: false,
            capture_epoch: 0,
            desktop,
        }
    };
    let count = frames.unwrap_or(1);
    let mut frames = Frames(Vec::with_capacity(count));
    if let (Some(link), Link::Local(owner)) = (&desktop, &host) {
        for index in 1..count {
            let (tx, events) = mpsc::channel();
            let attached = owner.attach(file.clone(), args.common.profile.clone(), delivery(index, tx));
            frames.0.push(frame(index, Link::Local(attached), events, Some(link.frame(index))));
        }
    }
    frames.0.insert(0, frame(0, host, events, desktop));
    event_loop.run_app(&mut frames).expect("the event loop");
    let failed = frames.0.iter().any(|app| app.failed);
    let host = frames.0.remove(0).host;
    for app in frames.0 {
        if let Link::Local(child) = app.host {
            child.close();
        }
    }
    let keep_serving = matches!(&host, Link::Local(h) if h.attached() > 1);
    if keep_serving {
        eprintln!("techne: windows attached from other processes keep the editor running until they close");
    }
    host.close();
    if let Some(f) = file.filter(|_| !keep_serving && cleanup_bench) {
        let _ = std::fs::remove_file(&f.journal);
    }
    if failed { ExitCode::FAILURE } else { ExitCode::SUCCESS }
}

#[cfg(test)]
mod chrome_tests {
    use super::*;

    #[test]
    fn selected_minibuffer_runs_keep_their_font_and_colour_roles() {
        let mut rt = techne_editor::runtime::Runtime::with_document(techne_text::Document::new(""), "emacs").unwrap();
        for key in std::iter::once("M-x".to_string()).chain("forward-".chars().map(|c| c.to_string())) {
            rt.handle(Input::Key { key, at: Instant::now() });
        }
        let snap = rt.snapshot();
        let row = &snap.minibuffer.as_ref().unwrap().rows[0];
        let command = minibuffer_run_style(&snap, &row.columns[0][0], true);
        let help = minibuffer_run_style(&snap, &row.columns[1][0], true);
        assert_eq!(command.weight, Some(Weight::Bold));
        assert_eq!(help.slant, Some(Slant::Italic));
        assert_ne!(command.fg, help.fg);
        for run in row.columns.iter().flatten() {
            let plain = minibuffer_run_style(&snap, run, false);
            let selected = minibuffer_run_style(&snap, run, true);
            assert_eq!(plain.fg, selected.fg, "selection must not flatten command/key/help colours");
            assert_eq!(label_key(&run.text, &plain), label_key(&run.text, &selected), "selection keeps each shaped font");
            assert!(selected.bg.is_some());
        }
    }

    #[test]
    fn dense_colored_segments_emit_single_piece_and_hanging_indents_emit_two() {
        assert!(!needs_geometry(&Style { fg: Some(Color::new(255, 0, 0)), ..Style::default() }));
        assert!(needs_geometry(&Style { bg: Some(Color::new(10, 20, 30)), ..Style::default() }));
        assert!(needs_geometry(&Style { underline: Some((Underline::None, None)), ..Style::default() }));
        assert!(needs_geometry(&Style { strike: Some(false), ..Style::default() }));

        let text = techne_text::ropey::Rope::from_str(&format!("- {}\nplain line\n", "word ".repeat(30)));
        let mut layout = Layout::new(14.0, "monospace");
        layout.set_width(200.0);
        layout.set_projections(&[techne_editor::present::Hang { line: 0, at: 2 }], &[], 1000.0);
        let placed = layout.frame(&text, 0, 1000.0);
        let clip = Rect { x: 10.0, y: 0.0, w: 200.0, h: 1000.0 };
        let fg = Rgb(200, 200, 200);
        let paint = layout.paint(&placed[1].key, vec![layout::ColorSpan { from: 0, to: 5, color: Rgb(255, 0, 0) }]).unwrap();
        let mut plain_pieces = Vec::new();
        segment_pieces(&placed[1], Source::Painted(paint), clip, fg, &mut plain_pieces);
        assert_eq!(plain_pieces.len(), 1, "non-hanging colored segment draws in a single piece");
        assert_eq!(plain_pieces[0].left, 10.0);

        let hang_paint = layout.paint(&placed[0].key, vec![layout::ColorSpan { from: 0, to: 10, color: Rgb(0, 255, 0) }]).unwrap();
        let mut hang_pieces = Vec::new();
        segment_pieces(&placed[0], Source::Painted(hang_paint), clip, fg, &mut hang_pieces);
        assert_eq!(hang_pieces.len(), 2, "hanging wrapped segment draws first line and indented tail");
        assert_eq!(hang_pieces[0].left, 10.0);
        assert!((hang_pieces[1].left - (10.0 + placed[0].indent)).abs() < 0.01);
    }
}
