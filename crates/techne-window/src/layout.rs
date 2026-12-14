//! Layout of a text snapshot in a window: what the frontend owns (EDITOR.md,
//! sections 6 and 7). Shaping and wrapping happen here and only around what
//! is shown, in display segments (`techne_editor::segment`, which also
//! scrolls by anchor); the runtime gets back semantic positions. Shaped
//! segments are cached by their text, the width they wrap at and the
//! shapes over them, so panes of different widths share the cache.
//!
//! Text is shaped in the shapes its styles ask for: weight, slant, font
//! family and size, from any face over it (a heading's, a theme's
//! variable-pitch prose). A visual line is as tall as the tallest text
//! on it. Geometry (scrolling, keeping the caret visible, clicks) is
//! counted from the same shaping that is drawn, the pane's shape runs
//! set beside its inlays (`set_shape`); text beyond the styled window
//! is counted in the pane's base shape until it is shown.

use std::{collections::HashMap, sync::Arc};

use glyphon::{Attrs, Buffer, Cursor, Family, FontSystem, Metrics, Shaping, Style as FontStyle, Weight as FontWeight, Wrap};
use techne_editor::{
    images::Image,
    present::{Block, Conceal, Fold, Hang, Highlight, Inlay, Slant, StyleId, Weight},
    segment::{self, Segment, next_visible_segment, segment_at, visible_pos},
};
use techne_text::{motion, ropey::Rope};

use crate::render::Rgb;

/// The text shaped for a segment: a stray carriage return would start a new
/// line for the shaper, so it is shown as a space (same byte length); inlays
/// are inserted where they belong and concealed spans are omitted.
fn display_text(text: &Rope, seg: Segment, inlays: &[Inlay], conceals: &[Conceal]) -> (String, Inlays) {
    let plain = text.byte_slice(seg.start..seg.end).to_string().replace('\r', " ");
    let ends_line = seg.end == motion::line_end(text, seg.start);
    let own: Vec<&Inlay> = inlays[inlays.partition_point(|i| i.at < seg.start)..]
        .iter()
        .take_while(|i| i.at < seg.end || (ends_line && i.at == seg.end))
        .collect();
    let own_c: Vec<(usize, usize)> = conceals[conceals.partition_point(|c| c.to <= seg.start)..]
        .iter()
        .take_while(|c| c.from < seg.end)
        .filter_map(|c| {
            let a = c.from.max(seg.start) - seg.start;
            let b = c.to.min(seg.end) - seg.start;
            (a < b).then_some((a, b))
        })
        .collect();
    if own.is_empty() && own_c.is_empty() {
        return (plain, Inlays::default());
    }
    let mut shown = String::with_capacity(plain.len() + own.iter().map(|i| i.text.len()).sum::<usize>());
    let mut map = Vec::with_capacity(own.len());
    let mut src = 0usize;
    let mut ii = 0usize;
    let mut ci = 0usize;
    let push_visible = |shown: &mut String, from: usize, to: usize, ci: &mut usize| {
        let mut cur = from;
        while *ci < own_c.len() && own_c[*ci].1 <= cur {
            *ci += 1;
        }
        while cur < to {
            if *ci < own_c.len() && own_c[*ci].0 < to {
                let (cf, ct) = own_c[*ci];
                if cur < cf {
                    shown.push_str(&plain[cur..cf]);
                }
                if ct <= to {
                    cur = ct;
                    *ci += 1;
                } else {
                    cur = to;
                }
            } else {
                shown.push_str(&plain[cur..to]);
                cur = to;
            }
        }
    };
    while ii < own.len() {
        let rel = own[ii].at - seg.start;
        push_visible(&mut shown, src, rel, &mut ci);
        src = rel;
        while ii < own.len() && own[ii].at - seg.start == rel {
            // One line: an inlay's own line breaks would be the shaper's.
            let text = own[ii].text.replace(['\n', '\r'], " ");
            shown.push_str(&text);
            map.push((rel, text.len(), own[ii].style));
            ii += 1;
        }
    }
    push_visible(&mut shown, src, plain.len(), &mut ci);
    (shown, Inlays { inlays: map, conceals: own_c })
}

/// Where a segment's inlays and concealed spans are in its shaped text.
/// Shaped offsets and source offsets differ by preceding inlays (+) and
/// concealed spans (-).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Inlays {
    inlays: Vec<(usize, usize, StyleId)>,
    conceals: Vec<(usize, usize)>,
}

impl Inlays {
    fn hidden_before(&self, t: usize) -> usize {
        self.conceals.iter().take_while(|c| c.0 < t).map(|&(f, to)| to.min(t) - f).sum()
    }

    /// The shaped offset of the character at `t`: after the inlays there.
    pub fn char_at(&self, t: usize) -> usize {
        t - self.hidden_before(t) + self.inlays.iter().filter(|i| i.0 <= t).map(|i| i.1).sum::<usize>()
    }

    /// The shaped offset of the caret at `t`: before the inlays there.
    pub fn caret_at(&self, t: usize) -> usize {
        t - self.hidden_before(t) + self.inlays.iter().filter(|i| i.0 < t).map(|i| i.1).sum::<usize>()
    }

    /// The text position a shaped offset is on: in an inlay, where it is.
    pub fn text_at(&self, d: usize) -> usize {
        let (mut src, mut disp) = (0usize, 0usize);
        let (mut ii, mut ci) = (0usize, 0usize);
        loop {
            let next_i = self.inlays.get(ii).map(|i| i.0);
            let next_c = self.conceals.get(ci).map(|c| c.0);
            let next = match (next_i, next_c) {
                (Some(a), Some(b)) => Some(a.min(b)),
                (a, b) => a.or(b),
            };
            let Some(ev) = next else {
                return src + (d - disp);
            };
            if ev > src {
                let vis = ev - src;
                if d < disp + vis {
                    return src + (d - disp);
                }
                disp += vis;
                src = ev;
            }
            if next_i == Some(src) {
                let len = self.inlays[ii].1;
                if d < disp + len {
                    return src;
                }
                disp += len;
                ii += 1;
            } else if next_c == Some(src) {
                let end = self.conceals[ci].1;
                ci += 1;
                while let Some(&(at, len, _)) = self.inlays.get(ii) {
                    if at >= end {
                        break;
                    }
                    if d < disp + len {
                        return at;
                    }
                    disp += len;
                    ii += 1;
                }
                src = end;
            }
        }
    }

    /// The shaped ranges of the text from `a` to `b` (in the segment),
    /// the inlays between them left out (all of those at one place).
    fn text_ranges(&self, a: usize, b: usize) -> Vec<(usize, usize)> {
        let mut out = Vec::new();
        let mut from = self.char_at(a);
        let mut last = None;
        for &(at, _, _) in self.inlays.iter().filter(|i| a < i.0 && i.0 < b) {
            if last == Some(at) {
                continue;
            }
            last = Some(at);
            let end = self.caret_at(at);
            if from < end {
                out.push((from, end));
            }
            from = self.char_at(at);
        }
        let end = self.caret_at(b).max(from);
        if from < end {
            out.push((from, end));
        }
        out
    }

    /// Whether shaped offsets equal source offsets (no inlays or conceals).
    pub fn is_identity(&self) -> bool {
        self.inlays.is_empty() && self.conceals.is_empty()
    }

    /// Each inlay's shaped range and style: those at one place one after
    /// another.
    pub fn shown(&self) -> impl Iterator<Item = (usize, usize, StyleId)> + '_ {
        let mut at_place = (usize::MAX, 0);
        self.inlays.iter().map(move |&(at, len, style)| {
            if at_place.0 != at {
                at_place = (at, self.caret_at(at));
            }
            let start = at_place.1;
            at_place.1 += len;
            (start, start + len, style)
        })
    }
}

/// A stretch of a segment in one foreground colour, in shaped-text byte offsets.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ColorSpan {
    pub from: usize,
    pub to: usize,
    pub color: Rgb,
}

/// Cache key for a painted copy of a shaped segment: its geometry key plus
/// normalized non-default foreground colour spans.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct PaintKey {
    geom: String,
    colors: Vec<ColorSpan>,
}

struct Shaped {
    buffer: Buffer,
    /// Wrap width used when shaping (`None` when `truncate_lines`).
    wrap_width: Option<f32>,
    base: Shape,
    runs: Vec<RunSpan>,
    /// Byte offsets (in the segment) where its visual lines start.
    starts: Vec<usize>,
    /// Its visual lines, top and height.
    lines: Vec<Line>,
    used: u64,
}

struct Painted {
    buffer: Buffer,
    used: u64,
}

pub struct Buffers<'a> {
    shaped: &'a HashMap<String, Shaped>,
    painted: &'a HashMap<PaintKey, Painted>,
}

impl<'a> Buffers<'a> {
    pub fn get(&self, key: &str) -> Option<&'a Buffer> {
        self.shaped.get(key).map(|s| &s.buffer)
    }

    pub fn painted(&self, key: &PaintKey) -> Option<&'a Buffer> {
        self.painted.get(key).map(|p| &p.buffer)
    }
}

/// What a stretch of text is shaped in: what changes its glyphs, where
/// colours do not. `family` is a font family, `fixed` for the
/// frontend's own or `variable` for a proportional one, or none for
/// the frontend's own; `height` a percentage of its size.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Shape {
    pub weight: Weight,
    pub slant: Slant,
    pub family: Option<Arc<str>>,
    pub height: u16,
}

impl Default for Shape {
    fn default() -> Shape {
        Shape { weight: Weight::Normal, slant: Slant::Normal, family: None, height: 100 }
    }
}

/// A range shaped in a shape of its own, in text positions.
#[derive(Clone, Debug, PartialEq)]
pub struct ShapeRun {
    pub from: usize,
    pub to: usize,
    pub shape: Shape,
}

/// One stretch of a segment in one shape, in bytes from its start: what
/// `shape` works in, a `ShapeRun` clipped to the segment.
type RunSpan = (usize, usize, Shape);

/// A visual line of a placed segment: its top, from the segment's top,
/// and its height, the tallest text on it.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Line {
    pub top: f32,
    pub height: f32,
}

/// A segment placed in the frame, its text `top` pixels from the text
/// area's top, its blocks in the space above that.
#[derive(Clone, Debug)]
pub struct Placed {
    pub seg: Segment,
    pub key: String,
    pub top: f32,
    /// Its visual lines: at least one.
    pub lines: Vec<Line>,
    /// The inlays shaped with it.
    pub inlays: Inlays,
    /// How far right its wrapped lines start: under the character a hang
    /// names. All but its first line, or, for a later piece of a long
    /// line (its first line a wrapped one), all of them.
    pub indent: f32,
    pub indent_first: bool,
    /// Its blocks, each where it is drawn (from the text area's left and
    /// top), above its text.
    pub blocks: Vec<(Rect, Image)>,
}

impl Placed {
    /// Its text's height: its lines'.
    pub fn height(&self) -> f32 {
        self.lines.last().map_or(0.0, |l| l.top + l.height)
    }

    /// How far right visual line `i` of it starts.
    pub fn offset(&self, i: usize) -> f32 {
        if i == 0 && !self.indent_first { 0.0 } else { self.indent }
    }
}

fn family<'a>(name: &'a str, own: &'a str) -> Family<'a> {
    match name {
        "fixed" => family(own, own),
        "monospace" => Family::Monospace,
        "variable" | "sans-serif" => Family::SansSerif,
        "serif" => Family::Serif,
        name => Family::Name(name),
    }
}

/// The fonts installed. Generic monospace is cosmic-text's Noto Sans
/// Mono; where that is not installed, a query for it took the first
/// monospaced face loaded, which may be an oblique or bold one. Name an
/// installed monospaced family instead, so its regular face is found.
fn fonts() -> FontSystem {
    let mut fonts = FontSystem::new();
    let db = fonts.db_mut();
    let wanted = db.family_name(&Family::Monospace).to_string();
    if !db.faces().any(|f| f.families.iter().any(|(name, _)| *name == wanted)) {
        let installed = db.faces().filter(|f| f.monospaced && !f.post_script_name.contains("Emoji")).filter_map(|f| {
            f.families.first().map(|(name, _)| (name.clone(), f.style == FontStyle::Normal && f.weight == FontWeight::NORMAL))
        });
        if let Some(name) = monospace_family(installed) {
            db.set_monospace_family(name);
        }
    }
    fonts
}

/// The family to draw monospace text in, of the monospaced faces
/// installed, each (family, upright and regular?): one with an upright
/// regular face before any other, then the first by name.
fn monospace_family(faces: impl Iterator<Item = (String, bool)>) -> Option<String> {
    faces.map(|(name, regular)| (!regular, name)).min().map(|(_, name)| name)
}

/// The metrics of text `height` percent of `size`.
fn metrics(size: f32, height: u16) -> Metrics {
    let size = size * height as f32 / 100.0;
    Metrics::new(size, (size * 1.35).round())
}

pub struct Layout {
    pub fonts: FontSystem,
    metrics: Metrics,
    family: String,
    width: f32,
    truncate_lines: bool,
    /// The advance of a character of the text's font (for which-key's
    /// columns, laid out in characters).
    char_width: f32,
    cache: HashMap<String, Shaped>,
    painted: HashMap<PaintKey, Painted>,
    frame: u64,
    /// The inlays of the pane being laid out (`set_inlays`), and the
    /// weight and slant of each one's style.
    inlays: Vec<Inlay>,
    inlay_shapes: Vec<(Weight, Slant)>,
    /// The shape of the pane being laid out (`set_shape`): everywhere,
    /// and where its styles ask for more.
    base: Shape,
    runs: Vec<ShapeRun>,
    /// The projections of the pane being laid out (`set_projections`),
    /// and how tall a block may be.
    hangs: Vec<Hang>,
    blocks: Vec<Block>,
    folds: Vec<Fold>,
    conceals: Vec<Conceal>,
    block_height: f32,
}

impl Layout {
    pub fn new(font_size: f32, family: &str) -> Layout {
        let mut layout = Layout {
            fonts: fonts(),
            metrics: metrics(font_size, 100),
            family: family.to_string(),
            width: 0.0,
            truncate_lines: false,
            char_width: 0.0,
            cache: HashMap::new(),
            painted: HashMap::new(),
            frame: 0,
            inlays: Vec::new(),
            inlay_shapes: Vec::new(),
            base: Shape::default(),
            runs: Vec::new(),
            hangs: Vec::new(),
            blocks: Vec::new(),
            folds: Vec::new(),
            conceals: Vec::new(),
            block_height: f32::MAX,
        };
        let sample = layout.label(&"0".repeat(20), f32::MAX);
        layout.char_width = sample.layout_runs().map(|r| r.line_w).fold(0.0, f32::max) / 20.0;
        layout
    }

    pub fn char_width(&self) -> f32 {
        self.char_width
    }

    /// The height of a line of the frontend's text, at its size.
    pub fn line_height(&self) -> f32 {
        self.metrics.line_height
    }

    /// The width text wraps at, from now on (each pane sets its own).
    pub fn set_width(&mut self, width: f32) {
        self.width = width;
    }

    /// Keep one visual row per line of text, clipping at the pane edge.
    pub fn set_truncate_lines(&mut self, truncate: bool) {
        self.truncate_lines = truncate;
    }

    /// The inlays shaped in the text, from now on (each pane sets its
    /// own, with its width): geometry counted with them everywhere.
    /// `shape` gives the weight and slant of an inlay's style.
    pub fn set_inlays(&mut self, inlays: &[Inlay], shape: impl Fn(StyleId) -> (Weight, Slant)) {
        self.inlays.clear();
        self.inlays.extend_from_slice(inlays);
        self.inlay_shapes = inlays.iter().map(|i| shape(i.style)).collect();
    }

    /// The shape of the text from now on: `base` everywhere, `runs` (in
    /// text positions, in order) where its styles ask for more. Each
    /// pane sets its own, as its inlays: geometry is counted in the
    /// shapes drawn, so scrolling, the caret and clicks agree with what
    /// is shown. Text no run covers (beyond the styled window) is
    /// counted in `base`, until it is shown with its runs.
    pub fn set_shape(&mut self, base: Shape, runs: Vec<ShapeRun>) {
        self.base = base;
        self.runs = runs;
    }

    /// The projections of the text from now on (each pane sets its own,
    /// as its inlays): lines hanging under a character, images as blocks
    /// above lines, each at most `block_height` tall (a pane's height).
    pub fn set_projections(&mut self, hangs: &[Hang], blocks: &[Block], block_height: f32) {
        self.hangs.clear();
        self.hangs.extend_from_slice(hangs);
        self.blocks.clear();
        self.blocks.extend_from_slice(blocks);
        self.block_height = block_height;
    }

    /// Set the view's folded byte ranges (sorted, non-overlapping).
    pub fn set_folds(&mut self, folds: &[Fold]) {
        self.folds.clear();
        self.folds.extend_from_slice(folds);
    }

    /// Set the pane's inline concealed byte ranges (sorted, non-overlapping).
    pub fn set_conceals(&mut self, conceals: &[Conceal]) {
        self.conceals.clear();
        self.conceals.extend_from_slice(conceals);
    }

    /// Start a frame: segments not used since the previous one may go, and
    /// shaped words not used for a few hundred frames.
    pub fn begin_frame(&mut self) {
        self.frame += 1;
        self.fonts.shape_run_cache.trim(600);
        let frame = self.frame;
        if self.cache.len() > 2000 {
            self.cache.retain(|_, s| s.used + 2 >= frame);
        }
        if self.painted.len() > 2000 {
            self.painted.retain(|_, p| p.used + 2 >= frame);
        }
    }

    /// The cache key of text shaped at the current width, with the shape
    /// runs that shape it (none, in the plain shape: the key the text has
    /// had all along). Paint attributes are no part of it: a colour never
    /// reshapes.
    fn key(&self, text: &str, base: &Shape, runs: &[RunSpan]) -> String {
        let width = if self.truncate_lines { "clip".into() } else { (self.width.round() as u32).to_string() };
        let mut key = format!("{width}\u{0}{text}");
        if *base != Shape::default() || !runs.is_empty() {
            key.push_str(&format!("\u{0}{base:?}"));
            for (from, to, s) in runs {
                key.push_str(&format!(";{from}-{to}:{s:?}"));
            }
        }
        key
    }

    fn shape(&mut self, text: &str, base: &Shape, runs: &[RunSpan]) -> &Shaped {
        let frame = self.frame;
        let key = &self.key(text, base, runs);
        if !self.cache.contains_key(key) {
            let wrap_width = (!self.truncate_lines).then(|| self.width.max(1.0));
            let buffer = build_buffer_with(&mut self.fonts, &self.family, self.metrics.font_size, wrap_width, text, base, runs, &[]);
            let starts = buffer.layout_runs().map(|r| r.glyphs.iter().map(|g| g.start).min().unwrap_or(0)).collect();
            let mut lines: Vec<Line> = buffer.layout_runs().map(|r| Line { top: r.line_top, height: r.line_height }).collect();
            if lines.is_empty() {
                lines.push(Line { top: 0.0, height: metrics(self.metrics.font_size, base.height).line_height });
            }
            self.cache.insert(
                key.to_string(),
                Shaped { buffer, wrap_width, base: base.clone(), runs: runs.to_vec(), starts, lines, used: frame },
            );
        }
        let s = self.cache.get_mut(key).expect("just inserted");
        s.used = frame;
        s
    }

    /// A painted copy of the shaped segment `geom` with per-glyph foreground
    /// colours applied via `Attrs::color`, cached independently of geometry.
    pub fn paint(&mut self, geom: &str, colors: Vec<ColorSpan>) -> Option<PaintKey> {
        let key = PaintKey { geom: geom.to_string(), colors };
        if let Some(entry) = self.painted.get_mut(&key) {
            entry.used = self.frame;
            return Some(key);
        }
        let shaped = self.cache.get(geom)?;
        let text = shaped.buffer.lines.first().map_or("", |l| l.text());
        let buffer = build_buffer_with(
            &mut self.fonts,
            &self.family,
            self.metrics.font_size,
            shaped.wrap_width,
            text,
            &shaped.base,
            &shaped.runs,
            &key.colors,
        );
        self.painted.insert(key.clone(), Painted { buffer, used: self.frame });
        Some(key)
    }

    /// `attrs`, without borrowing the whole layout (its font system is
    /// borrowed to shape).
    fn attrs_of<'a>(own: &'a str, size: f32) -> impl Fn(&'a Shape) -> Attrs<'a> {
        move |shape: &'a Shape| {
            let attrs = Attrs::new()
                .family(family(shape.family.as_deref().unwrap_or(own), own))
                .weight(match shape.weight {
                    Weight::Light => FontWeight::LIGHT,
                    Weight::Normal => FontWeight::NORMAL,
                    Weight::Bold => FontWeight::BOLD,
                })
                .style(match shape.slant {
                    Slant::Normal => FontStyle::Normal,
                    Slant::Italic => FontStyle::Italic,
                });
            // Every span its own size, the base's too: a run at 100% over
            // a larger base is set back to the frontend's size.
            attrs.metrics(metrics(size, shape.height))
        }
    }

    /// Text shaped on one line in the text's font, as mode lines, the
    /// echo area and the minibuffer are: they line up with the text and
    /// with each other.
    pub fn label(&mut self, text: &str, width: f32) -> Buffer {
        self.label_styled(text, width, Weight::Normal, Slant::Normal)
    }

    /// A label in a weight and slant: chrome whose face asks for them
    /// (the mode line's bold). Its width is its own, so it is measured
    /// from this buffer, not a plain one.
    pub fn label_styled(&mut self, text: &str, width: f32, weight: Weight, slant: Slant) -> Buffer {
        let mut b = Buffer::new(&mut self.fonts, self.metrics);
        b.set_size(Some(width), Some(self.metrics.line_height));
        let shape = Shape { weight, slant, ..Shape::default() };
        let attrs = Layout::attrs_of(&self.family, self.metrics.font_size)(&shape);
        b.set_text(text, &attrs, Shaping::Advanced, None);
        b.shape_until_scroll(&mut self.fonts, false);
        b
    }

    pub fn buffer(&self, key: &str) -> Option<&Buffer> {
        self.cache.get(key).map(|s| &s.buffer)
    }

    #[cfg(test)]
    pub fn painted_buffer(&self, key: &PaintKey) -> Option<&Buffer> {
        self.painted.get(key).map(|p| &p.buffer)
    }

    #[cfg(test)]
    pub fn cache_counts(&self) -> (usize, usize) {
        (self.cache.len(), self.painted.len())
    }

    /// The font system, and the shaped buffers to draw with it.
    pub fn split(&mut self) -> (&mut FontSystem, Buffers<'_>) {
        (&mut self.fonts, Buffers { shaped: &self.cache, painted: &self.painted })
    }

    /// The segment `s` as shaped: its text with its inlays, where they
    /// are, and the runs over it (the text's, around the inlays, and
    /// each inlay in its own style's weight and slant).
    fn segment(&self, text: &Rope, s: Segment) -> (String, Inlays, Vec<RunSpan>) {
        let (shown, map) = display_text(text, s, &self.inlays, &self.conceals);
        let first = self.inlays.partition_point(|i| i.at < s.start);
        let mut own: Vec<RunSpan> = self
            .runs
            .iter()
            .filter(|r| r.from < s.end && r.to > s.start)
            .flat_map(|r| {
                map.text_ranges(r.from.max(s.start) - s.start, r.to.min(s.end) - s.start)
                    .into_iter()
                    .filter(|(a, b)| a < b)
                    .map(|(a, b)| (a, b, r.shape.clone()))
            })
            .chain(
                map.shown()
                    .zip(&self.inlay_shapes[first..])
                    .filter(|(_, (w, sl))| (*w, *sl) != (self.base.weight, self.base.slant))
                    .map(|((a, b, _), &(w, sl))| (a, b, Shape { weight: w, slant: sl, ..self.base.clone() })),
            )
            .collect();
        own.sort_by_key(|r| r.0);
        (shown, map, own)
    }

    /// The segment's shaping: its key, its line starts (in the text) and
    /// its lines, its inlays, and how far its wrapped lines are indented.
    /// A segment starting a line that hangs is shaped at its full width
    /// to find where its hang point is, then again that much narrower,
    /// its wrapped lines drawn that much to the right.
    fn shaped(&mut self, text: &Rope, s: Segment) -> (String, Vec<usize>, Vec<Line>, Inlays, f32) {
        let (shown, map, runs) = self.segment(text, s);
        let base = self.base.clone();
        let mut key = self.key(&shown, &base, &runs);
        self.shape(&shown, &base, &runs);
        let indent = self.hang_x(text, s, &key, &map);
        let later = indent > 0.0 && !self.starts_line(text, s);
        if indent > 0.0 && (later || self.cache[&key].starts.len() > 1) {
            let width = self.width;
            self.width = width - indent;
            key = self.key(&shown, &base, &runs);
            self.shape(&shown, &base, &runs);
            self.width = width;
        }
        let indent = if later || self.cache[&key].starts.len() > 1 { indent } else { 0.0 };
        let shaped = &self.cache[&key];
        let mut starts: Vec<usize> = shaped.starts.iter().map(|&st| s.start + map.text_at(st)).collect();
        if starts.is_empty() {
            starts.push(s.start);
        }
        // A line that starts in an inlay starts at the text it is
        // before: several can start there, and each counts
        // (`segment::scroll_lines`).
        starts[0] = s.start;
        let lines = shaped.lines.clone();
        (key, starts, lines, map, indent)
    }

    fn starts_line(&self, text: &Rope, s: Segment) -> bool {
        text.line_to_byte(text.byte_to_line(s.start)) == s.start
    }

    /// How far right the wrapped lines of segment `s` (shaped under `key`,
    /// its inlays `map`) start, if its line hangs: where the hang point
    /// is on the line's first visual line, within the first half of the
    /// width (past it, lines wrap at the edge). A later piece of a long
    /// line hangs where its first piece does.
    fn hang_x(&mut self, text: &Rope, s: Segment, key: &str, map: &Inlays) -> f32 {
        let line = text.line_to_byte(text.byte_to_line(s.start));
        let Ok(i) = self.hangs.binary_search_by_key(&line, |h| h.line) else { return 0.0 };
        let at = self.hangs[i].at;
        let x = if line == s.start {
            if at > s.end {
                return 0.0;
            }
            let idx = map.caret_at(at - s.start);
            self.cache[key].buffer.layout_runs().next().and_then(|r| r.cursor_position(&Cursor::new(0, idx))).unwrap_or(0.0)
        } else {
            let first = segment_at(text, line);
            if at > first.end {
                return 0.0;
            }
            let (shown, first_map, runs) = self.segment(text, first);
            let base = self.base.clone();
            let first_key = self.key(&shown, &base, &runs);
            self.shape(&shown, &base, &runs);
            let idx = first_map.caret_at(at - first.start);
            self.cache[&first_key].buffer.layout_runs().next().and_then(|r| r.cursor_position(&Cursor::new(0, idx))).unwrap_or(0.0)
        };
        if x > 0.0 && x < self.width * 0.5 { x } else { 0.0 }
    }

    /// The blocks above the segment `s`, if it starts a line: those of
    /// positions on its line, fitted to the width, each (width, height).
    fn blocks_of(&self, text: &Rope, s: Segment) -> Vec<(f32, f32, Image)> {
        if text.line_to_byte(text.byte_to_line(s.start)) != s.start {
            return Vec::new();
        }
        let end = motion::line_end(text, s.start);
        let first = self.blocks.partition_point(|b| b.at < s.start);
        self.blocks[first..]
            .iter()
            .take_while(|b| b.at <= end)
            .filter(|b| b.grid.is_none())
            .map(|b| {
                let (w, h) = b.image.size();
                let scale = (self.width / w as f32).min(self.block_height / h as f32).min(1.0);
                ((w as f32 * scale).max(1.0), (h as f32 * scale).max(1.0), b.image.clone())
            })
            .collect()
    }

    /// Where the segment's visual lines start, as positions in the text.
    pub fn visual_starts(&mut self, text: &Rope, seg: Segment) -> Vec<usize> {
        self.shaped(text, seg).1
    }

    /// A gap above and below a block, from the text.
    fn block_gap(&self) -> f32 {
        (self.line_height() * 0.25).round()
    }

    /// The segments to show from the scroll anchor down to `height`.
    pub fn frame(&mut self, text: &Rope, anchor: usize, height: f32) -> Vec<Placed> {
        let anchor = visible_pos(text, &self.folds, anchor);
        let first = segment_at(text, anchor);
        let (_, starts, lines, _, _) = self.shaped(text, first);
        // From the anchor's line: its segment's blocks are above the
        // frame unless the anchor is on its first line.
        let line = segment::line_index(&starts, anchor);
        let pad = self.pad_of(&self.blocks_of(text, first));
        let mut y = if line == 0 {
            // Its blocks above it, as many as fit with the line: the line
            // is what the anchor shows.
            (height - pad - lines.first().map_or(0.0, |l| l.height)).min(0.0)
        } else {
            -lines.get(line).map_or(0.0, |l| l.top) - pad
        };
        let mut placed = Vec::new();
        let mut seg = Some(first);
        while let Some(s) = seg {
            if y >= height {
                break;
            }
            let (key, _, lines, inlays, indent) = self.shaped(text, s);
            let found = self.blocks_of(text, s);
            let pad = self.pad_of(&found);
            let gap = self.block_gap();
            let mut at = y + gap;
            let blocks = found
                .into_iter()
                .map(|(w, h, image)| {
                    let r = Rect { x: 0.0, y: at, w, h };
                    at += h + gap;
                    (r, image)
                })
                .collect();
            let indent_first = indent > 0.0 && !self.starts_line(text, s);
            let p = Placed { seg: s, key, top: y + pad, lines, inlays, indent, indent_first, blocks };
            y = p.top + p.height();
            placed.push(p);
            seg = next_visible_segment(text, s, &self.folds);
        }
        placed
    }

    /// The space blocks take above their line, their gaps included.
    fn pad_of(&self, blocks: &[(f32, f32, Image)]) -> f32 {
        if blocks.is_empty() { 0.0 } else { blocks.iter().map(|b| b.1 + self.block_gap()).sum::<f32>() + self.block_gap() }
    }

    /// The scroll anchor `n` visual lines further down (up when negative).
    pub fn scroll_lines(&mut self, text: &Rope, anchor: usize, n: i64) -> usize {
        let folds = self.folds.clone();
        segment::scroll_lines_folded(text, anchor, n, &folds, &mut |seg| self.visual_starts(text, seg))
    }

    /// The scroll anchor `dy` pixels further down (up when negative), at
    /// a visual line's start, counted in the heights drawn (blocks too).
    /// Down: the first line at or past `dy`, at least one line on. Up: as
    /// far as lines go without `anchor` moving more than `dy` down.
    pub fn scroll_pixels(&mut self, text: &Rope, anchor: usize, dy: f32) -> usize {
        let lh = self.line_height();
        if dy >= 0.0 {
            let placed = self.frame(text, anchor, 2.0 * dy + 4.0 * lh);
            for p in &placed {
                let starts = self.visual_starts(text, p.seg);
                for (i, l) in p.lines.iter().enumerate() {
                    let y = p.top + l.top;
                    if y > 0.5 && y >= dy - 0.5 && starts[i] != anchor {
                        return starts[i];
                    }
                }
            }
            return self.scroll_lines(text, anchor, ((dy / lh) as i64).max(1));
        }
        let mut at = anchor;
        for _ in 0..4096 {
            let prev = self.scroll_lines(text, at, -1);
            if prev == at {
                break;
            }
            let placed = self.frame(text, prev, -dy + 4.0 * lh);
            match caret(self, &placed, text, anchor) {
                Some(c) if c.y <= -dy + 0.5 => at = prev,
                _ => break,
            }
        }
        // At least a line up, as down: a line under images taller than
        // the distance is still gone to.
        if at == anchor { self.scroll_lines(text, anchor, -1) } else { at }
    }

    /// A new scroll anchor that shows `head`, if it is off screen: at the
    /// top when it is above, at the bottom when it is below. Nothing when
    /// the frame from `anchor` shows its line whole, whatever the lines'
    /// heights. Lines are counted at the frontend's height first, then
    /// the frame from that anchor is checked, taller lines (a heading's,
    /// a line under images) scrolling further, but never past `head`.
    pub fn keep_visible(&mut self, text: &Rope, anchor: usize, head: usize, height: f32) -> Option<usize> {
        let placed = self.frame(text, anchor, height);
        if caret(self, &placed, text, head).is_some_and(|c| c.y >= -0.5 && c.y + c.h <= height + 0.5) {
            return None;
        }
        let fit = (height / self.line_height()).floor() as usize;
        let folds = self.folds.clone();
        let counted = segment::keep_visible_folded(text, anchor, head, fit, &folds, &mut |seg| self.visual_starts(text, seg));
        let mut at = counted.unwrap_or(anchor);
        for _ in 0..fit.max(1) {
            let placed = self.frame(text, at, height);
            // Below the frame: not placed at all, or past its bottom.
            let below = match caret(self, &placed, text, head) {
                Some(c) => c.y > 0.0 && c.y + c.h > height + 0.5,
                None => placed.last().is_some_and(|p| head > p.seg.end),
            };
            let next = if below { self.scroll_lines(text, at, 1) } else { at };
            if next == at || next > head {
                break;
            }
            at = next;
        }
        (at != anchor).then_some(at)
    }
}

/// Which placed segment shows `pos`; at a piece boundary of a long line the
/// later piece.
pub fn placed_at(placed: &[Placed], pos: usize) -> Option<&Placed> {
    placed.iter().rev().find(|p| p.seg.start <= pos && pos <= p.seg.end)
}

/// The text position at (x, y) in the text area.
pub fn hit(layout: &Layout, placed: &[Placed], x: f32, y: f32) -> Option<usize> {
    let p = placed.iter().find(|p| y < p.top + p.height()).or(placed.last())?;
    // On its blocks: on its line.
    if y < p.top {
        return Some(p.seg.start);
    }
    let buffer = layout.buffer(&p.key)?;
    let line = p.lines.iter().position(|l| y - p.top < l.top + l.height).unwrap_or(p.lines.len().saturating_sub(1));
    let cursor = buffer.hit((x - p.offset(line)).max(0.0), y - p.top)?;
    Some(p.seg.start + p.inlays.text_at(cursor.index).min(p.seg.end - p.seg.start))
}

/// A rectangle in pixels.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl Rect {
    /// The part of this rectangle in `other`, if any.
    pub fn intersect(self, other: Rect) -> Option<Rect> {
        let (x, y) = (self.x.max(other.x), self.y.max(other.y));
        let (right, bottom) = ((self.x + self.w).min(other.x + other.w), (self.y + self.h).min(other.y + other.h));
        (right > x && bottom > y).then_some(Rect { x, y, w: right - x, h: bottom - y })
    }

    /// This rectangle without `hole`: up to four rectangles (the bands
    /// above and below it, and beside it between them).
    pub fn minus(self, hole: Rect) -> Vec<Rect> {
        let Some(h) = self.intersect(hole) else { return vec![self] };
        let (right, bottom) = (self.x + self.w, self.y + self.h);
        [
            Rect { h: h.y - self.y, ..self },
            Rect { y: h.y + h.h, h: bottom - (h.y + h.h), ..self },
            Rect { y: h.y, w: h.x - self.x, h: h.h, ..self },
            Rect { x: h.x + h.w, y: h.y, w: right - (h.x + h.w), h: h.h },
        ]
        .into_iter()
        .filter(|r| r.w > 0.0 && r.h > 0.0)
        .collect()
    }
}

/// The caret at `pos`: its left edge, top, and the width of the character
/// it is on (for a block cursor).
pub fn caret(layout: &Layout, placed: &[Placed], text: &Rope, pos: usize) -> Option<Rect> {
    let p = placed_at(placed, pos)?;
    let buffer = layout.buffer(&p.key)?;
    // Before the inlays at the caret; as wide as the character after them.
    let rel = pos - p.seg.start;
    let idx = p.inlays.caret_at(rel);
    let lh = p.lines.first().map_or(layout.line_height(), |l| l.height);
    let (on, next) = if pos < p.seg.end {
        (p.inlays.char_at(rel), p.inlays.caret_at(motion::next_grapheme(text, pos).min(p.seg.end) - p.seg.start))
    } else {
        (idx, idx)
    };
    for (i, run) in buffer.layout_runs().enumerate() {
        if let Some(x) = run.cursor_position(&Cursor::new(0, idx)) {
            let w = run.highlight(Cursor::new(0, on), Cursor::new(0, next)).map(|(_, w)| w).next().unwrap_or(lh * 0.5);
            return Some(Rect { x: x + p.offset(i), y: p.top + run.line_top, w, h: run.line_height });
        }
    }
    Some(Rect { x: 0.0, y: p.top, w: lh * 0.5, h: lh })
}

/// What covers a range of text on screen: the rectangles over its text,
/// and a narrow box after each line whose break the range holds.
#[derive(Debug, Default)]
pub struct Covered {
    pub text: Vec<Rect>,
    pub breaks: Vec<Rect>,
}

impl Covered {
    /// Every rectangle, the text's and the breaks'.
    pub fn all(&self) -> impl Iterator<Item = &Rect> {
        self.text.iter().chain(&self.breaks)
    }
}

/// What covers the range [from, to).
pub fn selection(layout: &Layout, placed: &[Placed], from: usize, to: usize) -> Covered {
    let mut covered = Covered::default();
    for p in placed.iter().filter(|p| from <= p.seg.end && to > p.seg.start) {
        let Some(buffer) = layout.buffer(&p.key) else { continue };
        let (a, b) = (from.max(p.seg.start) - p.seg.start, to.min(p.seg.end) - p.seg.start);
        let mut last = None;
        for (i, run) in buffer.layout_runs().enumerate() {
            let dx = p.offset(i);
            // The text's, not the inlays among it.
            for (a, b) in p.inlays.text_ranges(a, b) {
                for (x, w) in run.highlight(Cursor::new(0, a), Cursor::new(0, b)) {
                    covered.text.push(Rect { x: x + dx, y: p.top + run.line_top, w, h: run.line_height });
                }
            }
            last = Some((run.line_w + dx, p.top + run.line_top, run.line_height));
        }
        if to > p.seg.end
            && let Some((x, y, h)) = last
        {
            covered.breaks.push(Rect { x, y, w: layout.line_height() * 0.4, h });
        }
    }
    covered
}

/// Where the inlays are drawn, and with which style.
pub fn inlays(layout: &Layout, placed: &[Placed]) -> Vec<(Rect, StyleId)> {
    let mut out = Vec::new();
    for p in placed {
        let Some(buffer) = layout.buffer(&p.key) else { continue };
        for (a, b, style) in p.inlays.shown() {
            for (i, run) in buffer.layout_runs().enumerate() {
                for (x, w) in run.highlight(Cursor::new(0, a), Cursor::new(0, b)) {
                    out.push((Rect { x: x + p.offset(i), y: p.top + run.line_top, w, h: run.line_height }, style));
                }
            }
        }
    }
    out
}

/// Shape `text` once, combining shape runs and optional foreground colour spans
/// into `set_rich_text`. Colour boundaries never split `Attrs::compatible` runs.
#[allow(clippy::too_many_arguments)]
fn build_buffer_with(
    fonts: &mut FontSystem,
    own_family: &str,
    font_size: f32,
    wrap_width: Option<f32>,
    text: &str,
    base: &Shape,
    runs: &[RunSpan],
    colors: &[ColorSpan],
) -> Buffer {
    let mut buffer = Buffer::new(fonts, metrics(font_size, base.height));
    match wrap_width {
        None => {
            buffer.set_wrap(Wrap::None);
            buffer.set_size(None, None);
        }
        Some(w) => {
            buffer.set_wrap(Wrap::WordOrGlyph);
            buffer.set_size(Some(w), None);
        }
    }
    let floor = |i: usize| (0..=i.min(text.len())).rev().find(|&i| text.is_char_boundary(i)).unwrap_or(0);
    let ceil = |i: usize| (i.min(text.len())..=text.len()).find(|&i| text.is_char_boundary(i)).unwrap_or(text.len());
    let mut spans: Vec<(&str, &Shape, Option<Rgb>)> = Vec::new();
    let mut at = 0usize;
    let mut ri = 0usize;
    let mut ci = 0usize;
    while at < text.len() {
        while ri < runs.len() && ceil(runs[ri].1) <= at {
            ri += 1;
        }
        while ci < colors.len() && ceil(colors[ci].to) <= at {
            ci += 1;
        }
        let (shape, r_end) = match runs.get(ri) {
            Some((from, to, s)) => {
                let (f, t) = (floor(*from), ceil(*to));
                if at < f { (base, f) } else { (s, t) }
            }
            None => (base, text.len()),
        };
        let (color, c_end) = match colors.get(ci) {
            Some(c) => {
                let (f, t) = (floor(c.from), ceil(c.to));
                if at < f { (None, f) } else { (Some(c.color), t) }
            }
            None => (None, text.len()),
        };
        let next = r_end.min(c_end).min(text.len());
        if next > at {
            spans.push((&text[at..next], shape, color));
            at = next;
        } else if ri < runs.len() && ceil(runs[ri].1) <= at {
            ri += 1;
        } else if ci < colors.len() && ceil(colors[ci].to) <= at {
            ci += 1;
        } else {
            break;
        }
    }
    if spans.is_empty() {
        spans.push((text, base, None));
    }
    let attrs_of = Layout::attrs_of(own_family, font_size);
    let default_attrs = attrs_of(base);
    buffer.set_rich_text(
        spans.iter().map(|(t, s, c)| {
            let a = attrs_of(s);
            (
                *t,
                match c {
                    Some(rgb) => a.color(rgb.glyphon()),
                    None => a,
                },
            )
        }),
        &default_attrs,
        Shaping::Advanced,
        None,
    );
    buffer.shape_until_scroll(fonts, false);
    buffer
}

/// Apply `color` (or clear back to the default foreground when `None`) over
/// `[from, to)` in a sorted, non-overlapping, adjacent-merged list of colour spans.
pub fn overlay_color(spans: &mut Vec<ColorSpan>, from: usize, to: usize, color: Option<Rgb>) {
    if from >= to {
        return;
    }
    if spans.last().is_none_or(|last| last.to <= from) {
        if let Some(color) = color {
            if let Some(last) = spans.last_mut()
                && last.to == from
                && last.color == color
            {
                last.to = to;
            } else {
                spans.push(ColorSpan { from, to, color });
            }
        }
        return;
    }
    let mut out: Vec<ColorSpan> = Vec::with_capacity(spans.len() + 2);
    let push = |out: &mut Vec<ColorSpan>, span: ColorSpan| {
        if span.from >= span.to {
            return;
        }
        if let Some(last) = out.last_mut()
            && last.to == span.from
            && last.color == span.color
        {
            last.to = span.to;
        } else {
            out.push(span);
        }
    };
    let mut inserted = false;
    for &s in spans.iter() {
        if s.to <= from {
            push(&mut out, s);
        } else if s.from >= to {
            if !inserted {
                if let Some(color) = color {
                    push(&mut out, ColorSpan { from, to, color });
                }
                inserted = true;
            }
            push(&mut out, s);
        } else {
            if s.from < from {
                push(&mut out, ColorSpan { from: s.from, to: from, color: s.color });
            }
            if !inserted {
                if let Some(color) = color {
                    push(&mut out, ColorSpan { from, to, color });
                }
                inserted = true;
            }
            if s.to > to {
                push(&mut out, ColorSpan { from: to, to: s.to, color: s.color });
            }
        }
    }
    if !inserted && let Some(color) = color {
        push(&mut out, ColorSpan { from, to, color });
    }
    *spans = out;
}

/// Foreground colour spans for a placed segment in shaped-text byte coordinates,
/// normalized with `pane_fg` omitted (rendered via `TextArea::default_color`).
/// Precedence: `pane_fg` < `layers` < `selections` (`region_fg`) < `inlays`.
pub fn segment_colors(
    p: &Placed,
    pane_fg: Rgb,
    layers: &[Highlight],
    selections: &[(usize, usize)],
    region_fg: Option<Rgb>,
    fg_of: impl Fn(StyleId) -> Option<Rgb>,
) -> Vec<ColorSpan> {
    let mut spans = Vec::new();
    let identity = p.inlays.is_identity();
    for h in layers {
        if h.from >= p.seg.end || h.to <= p.seg.start {
            continue;
        }
        let Some(fg) = fg_of(h.style) else { continue };
        let color = (fg != pane_fg).then_some(fg);
        let a = h.from.max(p.seg.start) - p.seg.start;
        let b = h.to.min(p.seg.end) - p.seg.start;
        if identity {
            overlay_color(&mut spans, a, b, color);
        } else {
            for (sa, sb) in p.inlays.text_ranges(a, b) {
                overlay_color(&mut spans, sa, sb, color);
            }
        }
    }
    if let Some(fg) = region_fg {
        let color = (fg != pane_fg).then_some(fg);
        for &(a, h) in selections {
            if a == h {
                continue;
            }
            let (from, to) = (a.min(h), a.max(h));
            if from >= p.seg.end || to <= p.seg.start {
                continue;
            }
            let sa = from.max(p.seg.start) - p.seg.start;
            let sb = to.min(p.seg.end) - p.seg.start;
            if identity {
                overlay_color(&mut spans, sa, sb, color);
            } else {
                for (ra, rb) in p.inlays.text_ranges(sa, sb) {
                    overlay_color(&mut spans, ra, rb, color);
                }
            }
        }
    }
    if !p.inlays.inlays.is_empty() {
        for (a, b, style) in p.inlays.shown() {
            let color = fg_of(style).filter(|&c| c != pane_fg);
            overlay_color(&mut spans, a, b, color);
        }
    }
    spans
}

#[cfg(test)]
mod tests {
    #[test]
    fn monospace_falls_back_to_a_family_with_an_upright_regular_face() {
        let faces = |list: &[(&str, bool)]| list.iter().map(|(n, r)| (n.to_string(), *r)).collect::<Vec<_>>().into_iter();
        // An earlier family with only an oblique face loses to one with a regular face.
        assert_eq!(
            super::monospace_family(faces(&[("Aardvark Mono", false), ("DejaVu Sans Mono", false), ("DejaVu Sans Mono", true)])),
            Some("DejaVu Sans Mono".into())
        );
        // Among families with regular faces, the first by name, whatever the order found.
        assert_eq!(super::monospace_family(faces(&[("Zed Mono", true), ("Fira Mono", true)])), Some("Fira Mono".into()));
        // None regular: still one, by name.
        assert_eq!(super::monospace_family(faces(&[("B Mono", false), ("A Mono", false)])), Some("A Mono".into()));
        assert_eq!(super::monospace_family(faces(&[])), None);
    }

    use super::*;

    #[test]
    fn a_rectangle_with_a_hole() {
        let r = Rect { x: 0.0, y: 0.0, w: 10.0, h: 10.0 };
        let parts = r.minus(Rect { x: 2.0, y: 3.0, w: 4.0, h: 20.0 });
        assert_eq!(
            parts,
            [Rect { x: 0.0, y: 0.0, w: 10.0, h: 3.0 }, Rect { x: 0.0, y: 3.0, w: 2.0, h: 7.0 }, Rect { x: 6.0, y: 3.0, w: 4.0, h: 7.0 }]
        );
        assert_eq!(r.minus(Rect { x: 20.0, ..r }), [r]);
    }

    #[test]
    fn frames_scroll_and_keep_the_caret_visible() {
        let text: String = (0..100).map(|i| format!("line {i}\n")).collect();
        let t = Rope::from_str(&text);
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(800.0);
        let lh = l.line_height();
        let placed = l.frame(&t, 0, 10.0 * lh);
        assert_eq!(placed.len(), 10);
        assert_eq!(l.scroll_lines(&t, 0, 3), t.line_to_byte(3));
        assert_eq!(l.scroll_lines(&t, t.line_to_byte(3), -5), 0);
        // The caret on line 50, far below: its line is centred.
        let head = t.line_to_byte(50) + 2;
        assert_eq!(l.keep_visible(&t, 0, head, 10.0 * lh), Some(t.line_to_byte(45)));
        assert_eq!(l.keep_visible(&t, t.line_to_byte(41), head, 10.0 * lh), None);
        // Near, within ten lines: scrolled just enough, to the last line or
        // the first.
        assert_eq!(l.keep_visible(&t, t.line_to_byte(35), head, 10.0 * lh), Some(t.line_to_byte(41)));
        assert_eq!(l.keep_visible(&t, t.line_to_byte(60), head, 10.0 * lh), Some(t.line_to_byte(50)));
        assert_eq!(l.keep_visible(&t, t.line_to_byte(80), head, 10.0 * lh), Some(t.line_to_byte(45)));
    }

    #[test]
    fn inlays_shape_in_the_line_and_map_back() {
        let t = Rope::from_str("let x = 1;\n");
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(800.0);
        let plain = l.frame(&t, 0, 1000.0);
        l.set_inlays(&[Inlay { at: 5, text: ": i32".into(), style: 7 }], |_| (Weight::Normal, Slant::Normal));
        let placed = l.frame(&t, 0, 1000.0);
        assert_ne!(placed[0].key, plain[0].key, "shaped with the inlay");
        let drawn = inlays(&l, &placed);
        assert_eq!(drawn.len(), 1);
        assert_eq!(drawn[0].1, 7, "in its style");
        let inlay = drawn[0].0;
        // The caret at its place is before it, where it was without it;
        // one on, past it.
        let at = caret(&l, &placed, &t, 5).unwrap();
        let after = caret(&l, &placed, &t, 6).unwrap();
        l.set_inlays(&[], |_| (Weight::Normal, Slant::Normal));
        let plain_at = caret(&l, &plain, &t, 5).unwrap();
        let plain_after = caret(&l, &plain, &t, 6).unwrap();
        l.set_inlays(&[Inlay { at: 5, text: ": i32".into(), style: 7 }], |_| (Weight::Normal, Slant::Normal));
        assert!((at.x - plain_at.x).abs() < 0.5 && (inlay.x - at.x).abs() < 0.5, "{at:?} {plain_at:?} {inlay:?}");
        assert!((after.x - plain_after.x - inlay.w).abs() < 0.5, "{after:?} {plain_after:?} {inlay:?}");
        // A click on it is at its place.
        assert_eq!(hit(&l, &placed, inlay.x + inlay.w / 2.0, at.y + 1.0), Some(5));
        // A range over it covers the text, not the inlay.
        let width = |c: Covered| c.text.iter().map(|r| r.w).sum::<f32>();
        let with = width(selection(&l, &placed, 4, 7));
        let without = width(selection(&l, &plain, 4, 7));
        assert!((with - without).abs() < 0.5, "{with} {without}");
    }

    #[test]
    fn inlays_at_one_place_follow_one_another() {
        let map = Inlays { inlays: vec![(5, 2, 1), (5, 3, 2)], conceals: vec![] };
        assert_eq!(map.shown().collect::<Vec<_>>(), [(5, 7, 1), (7, 10, 2)]);
        assert_eq!(map.text_ranges(0, 10), [(0, 5), (10, 15)]);
        assert_eq!(map.caret_at(5), 5);
        assert_eq!(map.char_at(5), 10);
        assert_eq!(map.text_at(8), 5);
    }

    #[test]
    fn conceals_hide_link_syntax_and_map_offsets() {
        let t = Rope::from_str("See [[https://x.y][link]] and *bold*");
        let seg = segment_at(&t, 0);
        let conceals = vec![
            Conceal { from: 4, to: 19 },  // [[https://x.y][
            Conceal { from: 23, to: 25 }, // ]]
            Conceal { from: 30, to: 31 }, // *
            Conceal { from: 35, to: 36 }, // *
        ];
        let (shown, map) = display_text(&t, seg, &[], &conceals);
        assert_eq!(shown, "See link and bold");
        assert_eq!(map.char_at(19), 4);
        assert_eq!(map.caret_at(23), 8);
        assert_eq!(map.text_at(4), 19);
        assert_eq!(map.text_at(13), 31);
        assert_eq!(map.text_ranges(19, 23), [(4, 8)]);
        assert_eq!(map.text_ranges(31, 35), [(13, 17)]);
    }

    #[test]
    fn wrapping_hit_testing_and_carets() {
        let t = Rope::from_str(&"word ".repeat(40));
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(200.0);
        let placed = l.frame(&t, 0, 1000.0);
        assert_eq!(placed.len(), 1);
        assert!(placed[0].lines.len() > 3, "a long line wraps");
        let starts = l.visual_starts(&t, placed[0].seg);
        // The second visual line starts at a word.
        assert_eq!(starts[1] % 5, 0);
        let c = caret(&l, &placed, &t, starts[1]).unwrap();
        let pos = hit(&l, &placed, c.x + 1.0, c.y + 1.0).unwrap();
        assert_eq!(pos, starts[1]);
        // Scrolling by one visual line moves into the wrapped line.
        assert_eq!(l.scroll_lines(&t, 0, 1), starts[1]);
    }

    #[test]
    fn prelaid_grid_rows_do_not_gain_visual_rows_in_the_window() {
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(160.0);
        let t = Rope::from_str(&format!("{}\nnext row\n", "📁 file ".repeat(8)));
        assert!(l.frame(&t, 0, 1000.0)[0].lines.len() > 1);
        l.set_truncate_lines(true);
        let placed = l.frame(&t, 0, 1000.0);
        assert_eq!(placed[0].lines.len(), 1);
        assert_eq!(placed[1].top, l.line_height());
        l.set_truncate_lines(false);
        assert!(l.frame(&t, 0, 1000.0)[0].lines.len() > 1);
    }

    fn bold(from: usize, to: usize) -> ShapeRun {
        ShapeRun { from, to, shape: Shape { weight: Weight::Bold, slant: Slant::Italic, ..Shape::default() } }
    }

    #[test]
    fn geometry_is_counted_in_the_shapes_drawn() {
        // In a proportional font bold is wider than plain text: the
        // styled buffer wraps differently, and what is counted (visual
        // lines, carets, clicks) is that buffer's, the one drawn.
        let t = Rope::from_str(&"word ".repeat(40));
        let mut l = Layout::new(14.0, "sans-serif");
        l.set_width(200.0);
        let plain = l.frame(&t, 0, 1000.0);
        l.set_shape(Shape::default(), vec![bold(0, t.len_bytes())]);
        let styled = l.frame(&t, 0, 1000.0);
        assert_ne!(plain[0].key, styled[0].key, "another buffer is shaped");
        let drawn = l.buffer(&styled[0].key).expect("shaped").layout_runs().count();
        assert_eq!(styled[0].lines.len(), drawn);
        assert_eq!(l.visual_starts(&t, styled[0].seg).len(), drawn);
        let starts = l.visual_starts(&t, styled[0].seg);
        let c = caret(&l, &styled, &t, starts[1]).unwrap();
        assert_eq!(hit(&l, &styled, c.x + 1.0, c.y + 1.0), Some(starts[1]));
    }

    #[test]
    fn a_larger_size_makes_its_line_taller() {
        // A heading at twice the size: its line is as tall as it, the
        // lines below start under it, and carets and clicks follow.
        let t = Rope::from_str("Title\nbody text\nmore\n");
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(800.0);
        let lh = l.line_height();
        l.set_shape(Shape::default(), vec![ShapeRun { from: 0, to: 5, shape: Shape { height: 200, ..Shape::default() } }]);
        let placed = l.frame(&t, 0, 1000.0);
        let title = placed[0].height();
        assert!(title > 1.8 * lh, "{title} {lh}");
        assert_eq!(placed[1].top, title);
        assert!((placed[1].height() - lh).abs() < 0.5);
        let c = caret(&l, &placed, &t, 6).unwrap();
        assert!((c.y - title).abs() < 0.5 && (c.h - lh).abs() < 0.5, "{c:?}");
        assert_eq!(hit(&l, &placed, 1.0, title + 1.0), Some(6));
        assert!(caret(&l, &placed, &t, 1).unwrap().h > 1.8 * lh, "the heading's caret is its height");
        // Scrolled to the second line, the heading is above the frame.
        let placed = l.frame(&t, 6, 1000.0);
        assert_eq!(placed[0].seg.start, 6);
        assert_eq!(placed[0].top, 0.0);
    }

    #[test]
    fn taller_lines_keep_the_caret_visible() {
        // Ten lines fit at the plain height; at twice it, five do: the
        // caret on the eighth is scrolled to, not taken as visible.
        let text: String = (0..20).map(|i| format!("line {i}\n")).collect();
        let t = Rope::from_str(&text);
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(800.0);
        let lh = l.line_height();
        l.set_shape(Shape { height: 200, ..Shape::default() }, Vec::new());
        let head = t.line_to_byte(8);
        let anchor = l.keep_visible(&t, 0, head, 10.0 * lh).expect("scrolled");
        let placed = l.frame(&t, anchor, 10.0 * lh);
        let c = caret(&l, &placed, &t, head).unwrap();
        assert!(c.y >= 0.0 && c.y + c.h <= 10.0 * lh + 0.5, "{c:?}");
    }

    #[test]
    fn fallback_glyphs_are_counted_as_drawn() {
        // Text the font has no glyphs for falls back to another, whose
        // bold may well be wider: still, the lines counted are the
        // lines drawn.
        let t = Rope::from_str(&"\u{939}\u{93f}\u{928}\u{94d}\u{926}\u{940} x ".repeat(30));
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(79.0);
        l.set_shape(Shape::default(), vec![bold(0, t.len_bytes())]);
        let styled = l.frame(&t, 0, 5000.0);
        let buffer = l.buffer(&styled[0].key).expect("shaped");
        assert_eq!(buffer.layout_runs().count(), l.visual_starts(&t, styled[0].seg).len());
    }

    #[test]
    fn resizing_keeps_the_anchor_on_the_first_line() {
        let text: String = (0..50).map(|i| format!("{i} {}\n", "word ".repeat(i % 30))).collect();
        let t = Rope::from_str(&text);
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(900.0);
        let anchor = l.scroll_lines(&t, 0, 40);
        for width in [300.0, 1200.0, 150.0] {
            l.set_width(width);
            let placed = l.frame(&t, anchor, 500.0);
            let first = &placed[0];
            let starts = l.visual_starts(&t, first.seg);
            let line = starts.iter().rposition(|&s| s <= anchor).unwrap();
            assert_eq!(first.top + first.lines[line].top, 0.0, "width {width}");
        }
    }

    #[test]
    fn a_hanging_line_wraps_under_its_hang_point() {
        let t = Rope::from_str(&format!("- {}\nnext\n", "word ".repeat(30)));
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(200.0);
        l.set_projections(&[Hang { line: 0, at: 2 }], &[], 1000.0);
        let placed = l.frame(&t, 0, 1000.0);
        let p = &placed[0];
        assert!(p.indent > 0.0 && p.lines.len() > 2, "{p:?}");
        let starts = l.visual_starts(&t, p.seg);
        let c = caret(&l, &placed, &t, starts[1]).unwrap();
        assert!((c.x - p.indent).abs() < 0.5, "the second line starts under the first word: {c:?}");
        assert_eq!(hit(&l, &placed, 1.0, c.y + 1.0), Some(starts[1]), "left of the hang point: its first character");
        assert_eq!(hit(&l, &placed, c.x + 1.0, c.y + 1.0), Some(starts[1]));
        // Every wrapped line fits the width, indented.
        let buffer = l.buffer(&p.key).unwrap();
        assert!(buffer.layout_runs().skip(1).all(|r| r.line_w + p.indent <= 200.5));
    }

    #[test]
    fn a_block_takes_its_height_above_its_line() {
        let t = Rope::from_str("first\nsecond\nthird\n");
        let svg = br#"<svg xmlns="http://www.w3.org/2000/svg" width="400" height="100"></svg>"#;
        let image = techne_editor::images::decode(std::path::Path::new("x.svg"), svg).unwrap();
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(200.0);
        l.set_projections(&[], &[Block { at: 6, image: image.clone(), grid: None }], 1000.0);
        let placed = l.frame(&t, 0, 1000.0);
        let (r, shown) = &placed[1].blocks[0];
        assert_eq!(*shown, image);
        assert_eq!((r.w, r.h), (200.0, 50.0), "fitted to the width");
        assert!(r.y >= placed[0].height() && placed[1].top >= r.y + r.h, "between the lines: {r:?} {:?}", placed[1]);
        // A click on it is on its line; the caret is on the text.
        assert_eq!(hit(&l, &placed, 10.0, r.y + 10.0), Some(6));
        assert!(caret(&l, &placed, &t, 6).unwrap().y >= placed[1].top);
        // Scrolled to its line, the block shows; to the line after, not.
        assert!(!l.frame(&t, 6, 1000.0)[0].blocks.is_empty());
        assert_eq!(l.frame(&t, 6, 1000.0)[0].blocks[0].0.y, l.block_gap());
        assert!(l.frame(&t, 13, 1000.0)[0].blocks.is_empty());
    }

    #[test]
    fn a_line_under_blocks_taller_than_the_pane_is_shown() {
        // Two 80-pixel images above "first" in a 100-pixel pane: the
        // frame from its start shows the line, the images cut above it,
        // and keeping its caret visible does not scroll past it.
        let t = Rope::from_str("first\nsecond\n");
        let svg = br#"<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80"></svg>"#;
        let image = techne_editor::images::decode(std::path::Path::new("x.svg"), svg).unwrap();
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(400.0);
        l.set_projections(&[], &[Block { at: 0, image: image.clone(), grid: None }, Block { at: 0, image, grid: None }], 1000.0);
        let placed = l.frame(&t, 0, 100.0);
        let c = caret(&l, &placed, &t, 0).unwrap();
        assert!(c.y >= 0.0 && c.y + c.h <= 100.5, "{c:?}");
        assert_eq!(l.keep_visible(&t, 0, 0, 100.0), None);
        assert_eq!(l.keep_visible(&t, 6, 0, 100.0), Some(0), "scrolled back to it");
        assert_eq!(l.scroll_pixels(&t, 6, -100.0), 0, "a page up goes to it");
    }

    #[test]
    fn every_piece_of_a_long_line_hangs() {
        let t = Rope::from_str(&format!("- {}\n", "word ".repeat(1000)));
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(300.0);
        l.set_projections(&[Hang { line: 0, at: 2 }], &[], 1000.0);
        let first = l.frame(&t, 0, 100.0);
        let indent = first[0].indent;
        assert!(indent > 0.0);
        let later = segment_at(&t, 5000);
        assert!(later.start > 0, "a later piece");
        let placed = l.frame(&t, later.start, 100.0);
        assert!((placed[0].indent - indent).abs() < 0.01 && placed[0].indent_first, "{:?}", placed[0]);
        assert!(caret(&l, &placed, &t, later.start).unwrap().x >= indent - 0.01);
    }

    #[test]
    fn a_run_at_the_frontends_size_over_a_larger_base_is_that_size() {
        let t = Rope::from_str("small\nlarge\n");
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(800.0);
        let lh = l.line_height();
        l.set_shape(Shape { height: 200, ..Shape::default() }, vec![ShapeRun { from: 0, to: 5, shape: Shape::default() }]);
        let placed = l.frame(&t, 0, 1000.0);
        assert!((placed[0].height() - lh).abs() < 0.5, "{} {lh}", placed[0].height());
        assert!(placed[1].height() > 1.8 * lh);
    }

    #[test]
    fn paging_moves_by_the_heights_drawn() {
        // Lines twice as tall: a page down from the top starts at the
        // first line not shown whole, not a page of plain lines on.
        let text: String = (0..100).map(|i| format!("line {i}\n")).collect();
        let t = Rope::from_str(&text);
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(800.0);
        let lh = l.line_height();
        l.set_shape(Shape { height: 200, ..Shape::default() }, Vec::new());
        let height = 10.0 * lh;
        let shown_whole = l.frame(&t, 0, height).iter().filter(|p| p.top + p.height() <= height + 0.5).count();
        let next = l.scroll_pixels(&t, 0, height);
        assert_eq!(t.byte_to_line(next), shown_whole, "{shown_whole} lines were shown");
        assert_eq!(l.scroll_pixels(&t, next, -height), 0, "and back");
    }

    #[test]
    fn per_glyph_foreground_colors_preserve_precedence_inlays_conceals_and_theme() {
        let t = Rope::from_str("let [[hide]]x = 1;\n");
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(800.0);
        l.set_conceals(&[Conceal { from: 4, to: 12 }]);
        // Two inlays at x's end (byte 13): one with its own fg, one with default fg (None).
        l.set_inlays(&[Inlay { at: 13, text: ": i32".into(), style: 3 }, Inlay { at: 13, text: "!".into(), style: 4 }], |_| {
            (Weight::Normal, Slant::Normal)
        });
        let placed = l.frame(&t, 0, 1000.0);
        let p = &placed[0];
        // Shaped text is "let x: i32! = 1;" (bytes: "let " 0..4, "x" 4..5, ": i32" 5..10, "!" 10..11, " = 1;" 11..16).
        let pane_fg = Rgb(200, 200, 200);
        let layer_fg = Rgb(220, 80, 80);
        let region_fg = Rgb(20, 20, 20);
        let inlay_fg = Rgb(80, 180, 240);
        let fg_of = |id: StyleId| match id {
            1 => Some(layer_fg),
            2 => Some(pane_fg),
            3 => Some(inlay_fg),
            _ => None,
        };
        let layers = vec![Highlight { from: 0, to: 3, style: 2 }, Highlight { from: 12, to: 18, style: 1 }];
        // Without region_fg, selection leaves layer fg intact; inlays still take their own / default fg.
        let no_region_fg = segment_colors(p, pane_fg, &layers, &[(12, 16)], None, fg_of);
        assert_eq!(
            no_region_fg,
            [
                ColorSpan { from: 4, to: 5, color: layer_fg },
                ColorSpan { from: 5, to: 10, color: inlay_fg },
                ColorSpan { from: 11, to: 16, color: layer_fg },
            ]
        );
        // With region_fg, selection overrides layer fg over [12..16), but inlays keep their own / default fg.
        let with_region_fg = segment_colors(p, pane_fg, &layers, &[(12, 16)], Some(region_fg), fg_of);
        assert_eq!(
            with_region_fg,
            [
                ColorSpan { from: 4, to: 5, color: region_fg },
                ColorSpan { from: 5, to: 10, color: inlay_fg },
                ColorSpan { from: 11, to: 14, color: region_fg },
                ColorSpan { from: 14, to: 16, color: layer_fg },
            ]
        );
        let geom_before = l.cache_counts().0;
        let key = l.paint(&p.key, with_region_fg).expect("painted");
        let buf = l.painted_buffer(&key).expect("cached");
        let glyph_at = |byte: usize| {
            buf.layout_runs().flat_map(|r| r.glyphs.iter()).find(|g| g.start <= byte && byte < g.end).expect("glyph").color_opt
        };
        assert_eq!(glyph_at(0), None, "style matching pane_fg uses default_color");
        assert_eq!(glyph_at(4), Some(region_fg.glyphon()), "selection overrides layer fg");
        assert_eq!(glyph_at(5), Some(inlay_fg.glyphon()), "inlay keeps its own fg over selection");
        assert_eq!(glyph_at(10), None, "inlay without fg falls back to pane_fg, not region_fg");
        assert_eq!(glyph_at(14), Some(layer_fg.glyphon()), "layer fg past selection");
        // Theme update: changing pane_fg and layer fg updates painted glyphs without adding geometry entries.
        let new_pane_fg = Rgb(10, 10, 10);
        let new_layer_fg = Rgb(40, 200, 90);
        let updated = segment_colors(p, new_pane_fg, &layers, &[], None, |id| match id {
            1 => Some(new_layer_fg),
            2 => Some(pane_fg),
            3 => Some(inlay_fg),
            _ => None,
        });
        let key2 = l.paint(&p.key, updated).expect("repainted");
        let buf2 = l.painted_buffer(&key2).expect("cached");
        let glyph2_at = |byte: usize| {
            buf2.layout_runs().flat_map(|r| r.glyphs.iter()).find(|g| g.start <= byte && byte < g.end).expect("glyph").color_opt
        };
        assert_eq!(glyph2_at(0), Some(pane_fg.glyphon()), "old pane_fg highlight now differs from new pane_fg");
        assert_eq!(glyph2_at(4), Some(new_layer_fg.glyphon()));
        assert_eq!(l.cache_counts().0, geom_before, "paint updates never grow geometry cache");
    }

    #[test]
    fn paint_only_updates_preserve_geometry_and_reuse_caches_on_dense_colored_output() {
        let palette =
            [Rgb(110, 120, 140), Rgb(240, 200, 80), Rgb(230, 100, 110), Rgb(110, 210, 120), Rgb(120, 160, 240), Rgb(220, 180, 90)];
        let mut text = String::new();
        let mut layers = Vec::new();
        for row in 0..45 {
            let start = text.len();
            let line = format!(".rw-r--r-- {:>4}k arthur 14 Dec 13:48 file-{row:02}.scm\n", row + 1);
            // 12 dense foreground-only spans per row, matching `eza -al` permission + column styling.
            for (i, &(a, b)) in
                [(0, 1), (1, 2), (2, 3), (3, 4), (4, 5), (5, 7), (7, 8), (8, 10), (11, 16), (17, 23), (24, 36), (37, 48)].iter().enumerate()
            {
                layers.push(Highlight { from: start + a, to: start + b, style: (i % palette.len()) as StyleId });
            }
            text.push_str(&line);
        }
        let rope = Rope::from_str(&text);
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(1200.0);
        l.begin_frame();
        let placed = l.frame(&rope, 0, 2000.0);
        assert_eq!(placed.len(), 46, "45 colored rows plus trailing empty line");
        let geom_count = l.cache_counts().0;
        let pane_fg = Rgb(205, 214, 244);
        let mut paint_keys = Vec::new();
        for p in &placed[..45] {
            let colors = segment_colors(p, pane_fg, &layers, &[], None, |id| Some(palette[id as usize]));
            assert!(colors.len() >= 10, "expected dense colour spans: {}", colors.len());
            let key = l.paint(&p.key, colors).expect("painted");
            let geom_buf = l.buffer(&p.key).expect("geom");
            let paint_buf = l.painted_buffer(&key).expect("paint");
            let geom_runs: Vec<_> = geom_buf.layout_runs().map(|r| (r.line_top, r.line_height, r.glyphs.len())).collect();
            let paint_runs: Vec<_> = paint_buf.layout_runs().map(|r| (r.line_top, r.line_height, r.glyphs.len())).collect();
            assert_eq!(paint_runs, geom_runs, "painting must preserve line geometry and glyph count");
            paint_keys.push(key);
        }
        assert_eq!(l.cache_counts(), (geom_count, 45));
        // Second frame with identical dense colours hits both geometry and paint caches.
        l.begin_frame();
        let placed2 = l.frame(&rope, 0, 2000.0);
        for (p, prev) in placed2[..45].iter().zip(&paint_keys) {
            let colors = segment_colors(p, pane_fg, &layers, &[], None, |id| Some(palette[id as usize]));
            let key = l.paint(&p.key, colors).expect("hit");
            assert_eq!(&key, prev);
        }
        assert_eq!(l.cache_counts(), (geom_count, 45), "unchanged dense colored frame reuses both caches");
    }

    #[test]
    fn per_glyph_colors_preserve_unicode_bidi_and_ligature_shaping() {
        let t = Rope::from_str("café 日本語 abc שלום def -> != ===\n");
        let mut l = Layout::new(14.0, "monospace");
        l.set_width(1200.0);
        let placed = l.frame(&t, 0, 1000.0);
        let p = &placed[0];
        let s = t.line(0).to_string();
        let hebrew_start = s.find("שלום").unwrap();
        let hebrew_end = hebrew_start + "שלום".len();
        let arrow_start = s.find("->").unwrap();
        let neq_start = s.find("!=").unwrap();
        let c_utf8 = Rgb(100, 220, 120);
        let c_rtl = Rgb(240, 120, 120);
        let c_op = Rgb(120, 160, 250);
        let c_op2 = Rgb(250, 200, 90);
        // Colour boundary inside "->" and across UTF-8 and BiDi runs must not break shaping.
        let colors = vec![
            ColorSpan { from: 0, to: "café".len(), color: c_utf8 },
            ColorSpan { from: hebrew_start, to: hebrew_end, color: c_rtl },
            ColorSpan { from: arrow_start, to: arrow_start + 1, color: c_op },
            ColorSpan { from: arrow_start + 1, to: neq_start + 2, color: c_op2 },
        ];
        let key = l.paint(&p.key, colors).expect("painted");
        let geom = l.buffer(&p.key).unwrap();
        let painted = l.painted_buffer(&key).unwrap();
        let geom_glyphs: Vec<_> = geom.layout_runs().flat_map(|r| r.glyphs.iter().map(|g| (g.start, g.end, g.x.to_bits()))).collect();
        let paint_glyphs: Vec<_> = painted.layout_runs().flat_map(|r| r.glyphs.iter().map(|g| (g.start, g.end, g.x.to_bits()))).collect();
        assert_eq!(paint_glyphs, geom_glyphs, "per-glyph colours must not alter shaping, BiDi or ligature positions");
        let rtl_glyphs: Vec<_> =
            painted.layout_runs().flat_map(|r| r.glyphs.iter()).filter(|g| g.start >= hebrew_start && g.start < hebrew_end).collect();
        assert!(!rtl_glyphs.is_empty());
        assert!(rtl_glyphs.iter().all(|g| g.color_opt == Some(c_rtl.glyphon())), "every RTL glyph gets the Hebrew span colour");
        let utf8_glyphs: Vec<_> = painted.layout_runs().flat_map(|r| r.glyphs.iter()).filter(|g| g.start < "café".len()).collect();
        assert!(utf8_glyphs.iter().all(|g| g.color_opt == Some(c_utf8.glyphon())));
    }
}
