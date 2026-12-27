//! Presentations (EDITOR.md, section 2): text made of keyed logical rows
//! (distinct from the frontend wire protocol in `crate::present`),
//! for buffers whose content is not a document of their own: structured
//! views (the inspector, a list of TODOs, a status), lenses of excerpts of
//! documents, a REPL's transcript.
//!
//! A row has a key and runs of text, each with an optional face; a run may
//! be an excerpt of a document, which is edited through to it
//! (`crate::lens`). Columns of rows are aligned when the rows are set, in
//! characters. The text is the rows' texts between line breaks, so a view
//! moves, searches, selects and copies in it as in any text, and a frontend
//! draws it as text; a row's text may hold line breaks of its own (an
//! excerpt of several lines).
//!
//! A row's identity is its key, not its line. Setting new rows changes the
//! text only where rows differ, as one change of the text: carets and scroll
//! anchors on a row that stays follow it, whatever was added or removed
//! around it. A row moved among the others is shown again, not followed.
//! So is a row whose runs now show other places of documents, rather than
//! the ranges shown followed through their edits, and a row in the place
//! of another, even with the same text: an edit made against the text
//! before is refused there rather than applied to what it did not see.
//!
//! A presentation has no history of its own: its revisions are changes of
//! what it shows, kept a bounded number back to map positions of earlier
//! snapshots. What is edited through it is in its sources' histories.

use std::{cell::RefCell, collections::HashMap, ops::Range, rc::Rc};

use techne_text::{Actor, Assoc, ChangeSet, Document, Revision, ropey::Rope};

use crate::faces::{FaceName, FaceRange};

/// How many revisions back positions are mapped.
const KEPT: usize = 1024;

/// What an excerpt shows of its document: `range` at revision `base`.
#[derive(Clone)]
pub(crate) struct Source {
    pub doc: Rc<RefCell<Document>>,
    pub range: Range<usize>,
    pub base: Revision,
}

#[derive(Clone)]
pub(crate) struct Run {
    pub text: String,
    pub face: Option<String>,
    pub source: Option<Source>,
}

#[derive(Clone)]
pub(crate) struct Row {
    pub key: String,
    pub runs: Vec<Run>,
}

impl Row {
    fn text(&self) -> String {
        self.runs.iter().map(|r| r.text.as_str()).collect()
    }

    fn len(&self) -> usize {
        self.runs.iter().map(|r| r.text.len()).sum()
    }

    /// Its excerpts, of a row kept as it was while their documents were
    /// edited: each moved to where its text is now and taken as of the
    /// document's revision now, when the text there is still the text it
    /// shows (else it stays as it was, shown stale). Text inserted where an
    /// excerpt starts is before it. So places, a lens's edits and its
    /// staleness are reckoned from now, not from when it was made: a
    /// document's history need not go back that far.
    fn follow_sources(&mut self) {
        for run in &mut self.runs {
            let Some(src) = &mut run.source else { continue };
            let doc = src.doc.clone();
            let doc = doc.borrow();
            if src.base == doc.revision() {
                continue;
            }
            let Some(entries) = doc.entries_since(src.base) else { continue };
            let map = |p: usize| entries.iter().fold(p, |p, e| e.changes.map_pos(p, Assoc::After));
            let range = map(src.range.start)..map(src.range.end);
            if range.start <= range.end && range.end <= doc.text().len_bytes() && doc.text().byte_slice(range.clone()) == run.text.as_str()
            {
                src.range = range;
                src.base = doc.revision();
            }
        }
    }

    /// Whether its runs show the places `other` showed, followed through
    /// their documents' edits: the same row with other text, changed in place.
    /// Rows that show no document have no such place to differ in, however
    /// their text is cut into runs.
    fn shows_as(&self, other: &Row) -> bool {
        if self.runs.iter().chain(&other.runs).all(|r| r.source.is_none()) {
            return true;
        }
        self.runs.len() == other.runs.len()
            && self.runs.iter().zip(&other.runs).all(|(a, b)| match (&a.source, &b.source) {
                (None, None) => true,
                // A row kept as it was by a splice: the same source.
                (Some(a), Some(b)) if a.base == b.base => Rc::ptr_eq(&a.doc, &b.doc) && a.range == b.range,
                (Some(a), Some(b)) => {
                    debug_assert_eq!(a.base, a.doc.borrow().revision());
                    Rc::ptr_eq(&a.doc, &b.doc) && crate::lens::followed(b).is_ok_and(|range| range == a.range)
                }
                _ => false,
            })
    }
}

/// A run as it is given: text, or an excerpt of a document.
pub enum Content {
    Text(String),
    Excerpt(Rc<RefCell<Document>>, Range<usize>),
}

pub struct RunSpec {
    pub content: Content,
    pub face: Option<String>,
}

/// A row as it is given: its key and columns of runs.
pub struct RowSpec {
    pub key: String,
    pub columns: Vec<Vec<RunSpec>>,
}

pub struct Presentation {
    pub(crate) rows: Vec<Row>,
    /// Where each row starts in the text.
    starts: Vec<usize>,
    text: Rope,
    /// The revision before `log[0]`.
    first: Revision,
    log: Vec<ChangeSet>,
    /// Source identities invalidated at each change's input positions,
    /// including empty excerpts, which a text change cannot invalidate.
    invalidated: Vec<Vec<Range<usize>>>,
    /// Edits made through it, by actor, for undo (`crate::lens`).
    pub(crate) history: HashMap<Actor, crate::lens::History>,
    /// Its own, never another text's (`techne_text::document::fresh_id`).
    id: u64,
}

impl Default for Presentation {
    fn default() -> Self {
        Presentation::new()
    }
}

impl Presentation {
    pub fn new() -> Presentation {
        Presentation {
            rows: Vec::new(),
            starts: Vec::new(),
            text: Rope::new(),
            first: 0,
            log: Vec::new(),
            invalidated: Vec::new(),
            history: HashMap::new(),
            id: techne_text::document::fresh_id(),
        }
    }

    /// Identifies the presentation among all texts, as `Document::id`.
    pub fn id(&self) -> u64 {
        self.id
    }

    pub fn text(&self) -> &Rope {
        &self.text
    }

    pub fn len(&self) -> usize {
        self.text.len_bytes()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn revision(&self) -> Revision {
        self.first + self.log.len() as u64
    }

    /// The changes after `rev`, oldest first; `None` when that revision is
    /// too far back.
    pub fn changes_since(&self, rev: Revision) -> Option<&[ChangeSet]> {
        let i = rev.checked_sub(self.first)? as usize;
        self.log.get(i..)
    }

    /// Where `pos` at revision `rev` is now, and whether the text around it
    /// was replaced since (as `Document::map_pos`).
    pub fn map_pos(&self, pos: usize, assoc: Assoc, rev: Revision) -> Option<(usize, bool)> {
        let changes = self.changes_since(rev)?;
        if pos > changes.first().map_or(self.len(), |c| c.len_before()) {
            return None;
        }
        let i = (rev - self.first) as usize;
        changes.iter().zip(&self.invalidated[i..]).try_fold((pos, false), |(p, deleted), (c, invalidated)| {
            let invalid = invalidated.iter().any(|r| r.start <= p && p <= r.end);
            let (q, d) = c.map(p, assoc);
            Some((q, deleted || d || invalid))
        })
    }

    /// Show `rows`: the text changes where they differ from the rows shown,
    /// row by key. Keys must differ.
    pub fn set_rows(&mut self, rows: Vec<RowSpec>) -> Result<(), String> {
        let rows = render(rows)?;
        self.show_rows(rows);
        Ok(())
    }

    /// Show `rows` in place of the `remove` rows from row `at`, the others
    /// as they are: what changed in a long presentation, without making
    /// its other rows again. As `set_rows` otherwise (the rows given are
    /// columned among themselves); keys must differ from the others'.
    pub fn splice_rows(&mut self, at: usize, remove: usize, rows: Vec<RowSpec>) -> Result<(), String> {
        let total = self.rows.len();
        let (lo, hi) = (at.min(total), at.min(total) + remove.min(total - at.min(total)));
        let new = render(rows)?;
        // Keys stay unique in the whole presentation, not only in the run.
        let keys: std::collections::HashSet<&str> = new.iter().map(|r| r.key.as_str()).collect();
        if let Some(r) = self.rows[..lo].iter().chain(&self.rows[hi..]).find(|r| keys.contains(r.key.as_str())) {
            return Err(format!("the key {} is a row's outside the rows replaced", r.key));
        }
        // As `show_rows` with the rows outside lo..hi kept: those are its
        // diff's anchors, so it is worked out between them only.
        let (changes, retained) = self.diff_region(lo, hi, &new);
        let mut invalidated: Vec<_> =
            (lo..hi).filter(|i| !retained[i - lo]).map(|i| self.starts[i]..self.starts[i] + self.rows[i].len()).collect();
        // An insertion at the old end must not follow newly appended rows.
        let last_moved = hi == total
            && total > 0
            && if lo < total {
                new.iter().position(|r| r.key == self.rows[total - 1].key).is_some_and(|i| i + 1 < new.len())
            } else {
                !new.is_empty()
            };
        if last_moved {
            invalidated.push(self.len()..self.len());
        }
        if changes.is_identity() && !self.rows[lo..hi].iter().map(|r| &r.key).eq(new.iter().map(|r| &r.key)) {
            invalidated.push(0..self.len());
        }
        let added = new.len();
        self.rows.splice(lo..hi, new);
        self.commit_invalidating(changes, invalidated);
        // The rows kept show their text where it is now.
        for i in (0..lo).chain(lo + added..self.rows.len()) {
            self.rows[i].follow_sources();
        }
        Ok(())
    }

    /// `diff` of the rows `lo..hi` replaced by `rows`, the others kept:
    /// rows kept by key in the region, in their longest order, change in
    /// place; the rows around the region are its fixed ends.
    fn diff_region(&self, lo: usize, hi: usize, rows: &[Row]) -> (ChangeSet, Vec<bool>) {
        let total = self.rows.len();
        let old: HashMap<&str, usize> = (lo..hi).map(|i| (self.rows[i].key.as_str(), i)).collect();
        let pairs: Vec<(usize, usize)> = rows.iter().enumerate().filter_map(|(n, r)| old.get(r.key.as_str()).map(|&o| (n, o))).collect();
        let kept = longest_increasing(&pairs);
        let mut retained = vec![false; hi - lo];
        let end = |o: usize| self.starts[o] + self.rows[o].len();
        let lines = |rows: &[Row]| rows.iter().map(|r| r.text() + "\n").collect::<String>();
        let mut edits: Vec<(Range<usize>, String, bool)> = Vec::new();
        // The row kept before (old index), the first new row after it.
        let mut prev: Option<usize> = lo.checked_sub(1);
        let mut next = 0;
        for &(n, o) in &kept {
            let between = &rows[next..n];
            let text = if prev.is_some() { format!("\n{}", lines(between)) } else { lines(between) };
            let replaced = !between.is_empty() || o > prev.map_or(0, |po| po + 1);
            edits.push((prev.map_or(0, end)..self.starts[o], text, replaced));
            retained[o - lo] = rows[n].shows_as(&self.rows[o]);
            edits.push((self.starts[o]..end(o), rows[n].text(), !retained[o - lo]));
            (prev, next) = (Some(o), n + 1);
        }
        let rest = &rows[next..];
        if hi < total {
            // Up to the row after the region, kept as it is.
            let text = if prev.is_some() { format!("\n{}", lines(rest)) } else { lines(rest) };
            let replaced = !rest.is_empty() || hi > prev.map_or(0, |po| po + 1);
            edits.push((prev.map_or(0, end)..self.starts[hi], text, replaced));
        } else {
            let joined = rest.iter().map(Row::text).collect::<Vec<_>>().join("\n");
            let text = match prev {
                Some(_) if rest.is_empty() => String::new(),
                Some(_) => format!("\n{joined}"),
                None => joined,
            };
            let replaced = !rest.is_empty() || total > prev.map_or(0, |po| po + 1);
            edits.push((prev.map_or(0, end)..self.len(), text, replaced));
        }
        (self.change_rows(edits), retained)
    }

    /// The index of the row of `key`.
    pub fn index_of(&self, key: &str) -> Option<usize> {
        self.rows.iter().position(|r| r.key == key)
    }

    fn show_rows(&mut self, rows: Vec<Row>) {
        let (changes, retained) = self.diff(&rows);
        let mut invalidated: Vec<_> = self
            .rows
            .iter()
            .enumerate()
            .filter(|(i, _)| !retained[*i])
            .map(|(i, old)| self.starts[i]..self.starts[i] + old.len())
            .collect();
        // An insertion at the old end must not follow newly appended
        // rows into another source. Prepending leaves it in its old row.
        if let Some(last) = self.rows.last()
            && rows.iter().position(|r| r.key == last.key).is_some_and(|i| i + 1 < rows.len())
        {
            invalidated.push(self.len()..self.len());
        }
        // New zero-width rows can change meaning without replacing any
        // old row or changing a byte (including the first row added).
        if changes.is_identity() && !self.rows.iter().map(|r| &r.key).eq(rows.iter().map(|r| &r.key)) {
            invalidated.push(0..self.len());
        }
        self.rows = rows;
        self.commit_invalidating(changes, invalidated);
    }

    /// Apply `changes`, which take the text to what the rows say now.
    pub(crate) fn commit(&mut self, changes: ChangeSet) {
        self.commit_invalidating(changes, Vec::new());
    }

    fn commit_invalidating(&mut self, changes: ChangeSet, invalidated: Vec<Range<usize>>) {
        changes.apply(&mut self.text);
        self.starts = self
            .rows
            .iter()
            .scan(0, |at, r| {
                let start = *at;
                *at += r.len() + 1;
                Some(start)
            })
            .collect();
        debug_assert_eq!(self.text.len_bytes(), self.rows.iter().map(|r| r.len() + 1).sum::<usize>().saturating_sub(1));
        if changes.is_identity() && invalidated.is_empty() {
            return;
        }
        self.log.push(changes);
        self.invalidated.push(invalidated);
        if self.log.len() > KEPT {
            let drop = self.log.len() - KEPT;
            self.log.drain(..drop);
            self.invalidated.drain(..drop);
            self.first += drop as u64;
        }
    }

    /// Move edits past both text changes and changes of source identity.
    pub(crate) fn rebase(&self, base: Revision, mut changes: ChangeSet) -> Result<ChangeSet, String> {
        let later = self.changes_since(base).ok_or("the text the edit was made against is no longer in the history")?;
        let i = (base - self.first) as usize;
        for (since, invalidated) in later.iter().zip(&self.invalidated[i..]) {
            if changes.edits().any(|(r, _)| invalidated.iter().any(|bad| r.start <= bad.end && bad.start <= r.end)) {
                return Err("Refused: the source shown there changed since".into());
            }
            changes = changes.transform(since, Assoc::After).map_err(|_| "Refused: the text changed there since".to_string())?;
        }
        Ok(changes)
    }

    /// The change from the text shown to that of `rows`: rows that stay, in
    /// the longest order they keep, are changed in place; the others are
    /// replaced around them.
    fn diff(&self, rows: &[Row]) -> (ChangeSet, Vec<bool>) {
        let old: HashMap<&str, usize> = self.rows.iter().enumerate().map(|(i, r)| (r.key.as_str(), i)).collect();
        let pairs: Vec<(usize, usize)> = rows.iter().enumerate().filter_map(|(n, r)| old.get(r.key.as_str()).map(|&o| (n, o))).collect();
        let kept = longest_increasing(&pairs);
        let mut retained = vec![false; self.rows.len()];
        let joined = |rows: &[Row]| rows.iter().map(Row::text).collect::<Vec<_>>().join("\n");
        let end = |o: usize| self.starts[o] + self.rows[o].len();
        // Each edit says whether rows are replaced in it.
        let mut edits: Vec<(Range<usize>, String, bool)> = Vec::new();
        // Between the previous row kept (old index, new index) and the next.
        let mut prev: Option<(usize, usize)> = None;
        for &(n, o) in &kept {
            let between = &rows[prev.map_or(0, |(pn, _)| pn + 1)..n];
            let text = match prev {
                Some(_) => format!("\n{}", between.iter().map(|r| r.text() + "\n").collect::<String>()),
                None => between.iter().map(|r| r.text() + "\n").collect(),
            };
            let replaced = !between.is_empty() || o > prev.map_or(0, |(_, po)| po + 1);
            edits.push((prev.map_or(0, |(_, po)| end(po))..self.starts[o], text, replaced));
            retained[o] = rows[n].shows_as(&self.rows[o]);
            edits.push((self.starts[o]..end(o), rows[n].text(), !retained[o]));
            prev = Some((n, o));
        }
        let rest = &rows[prev.map_or(0, |(pn, _)| pn + 1)..];
        let text = match prev {
            Some(_) if rest.is_empty() => String::new(),
            Some(_) => format!("\n{}", joined(rest)),
            None => joined(rest),
        };
        let replaced = !rest.is_empty() || self.rows.len() > prev.map_or(0, |(_, po)| po + 1);
        edits.push((prev.map_or(0, |(_, po)| end(po))..self.len(), text, replaced));
        (self.change_rows(edits), retained)
    }

    /// The change making `edits` (in order) of the text, each without what
    /// its old and new text share at either end, so that a row changed in
    /// place keeps the positions around what changed in it.
    pub(crate) fn change(&self, edits: Vec<(Range<usize>, String)>) -> ChangeSet {
        self.change_rows(edits.into_iter().map(|(r, t)| (r, t, false)).collect())
    }

    /// As `change`, but where an edit replaces rows, only the line breaks
    /// around them are kept: the text the rows share is replaced too.
    fn change_rows(&self, edits: Vec<(Range<usize>, String, bool)>) -> ChangeSet {
        let edits = edits.into_iter().map(|(r, new, replaced)| {
            let old = self.text.byte_slice(r.clone()).to_string();
            let shared = |a: &mut dyn Iterator<Item = (char, char)>| -> usize {
                let same = a.take_while(|(a, b)| a == b && (!replaced || *a == '\n'));
                if replaced { same.take(1).count() } else { same.map(|(a, _)| a.len_utf8()).sum() }
            };
            let prefix = shared(&mut old.chars().zip(new.chars()));
            let suffix = shared(&mut old[prefix..].chars().rev().zip(new[prefix..].chars().rev()));
            (r.start + prefix..r.end - suffix, new[prefix..new.len() - suffix].to_string())
        });
        ChangeSet::from_edits(self.len(), edits.filter(|(r, t)| !(r.is_empty() && t.is_empty()))).expect("edits are in order")
    }

    /// The row a position is in, by index: a position on a line break
    /// between rows is the end of the row before.
    fn row_index(&self, pos: usize) -> Option<usize> {
        if self.rows.is_empty() || pos > self.len() {
            return None;
        }
        Some(self.starts.partition_point(|&s| s <= pos) - 1)
    }

    /// The key of the row at `pos`.
    pub fn key_at(&self, pos: usize) -> Option<&str> {
        self.row_index(pos).map(|i| self.rows[i].key.as_str())
    }

    /// Where the row of `key` is: from its start to its end, without the
    /// line break.
    pub fn row_span(&self, key: &str) -> Option<Range<usize>> {
        let i = self.rows.iter().position(|r| r.key == key)?;
        Some(self.starts[i]..self.starts[i] + self.rows[i].len())
    }

    /// The rows overlapping `from..to` (a row ending at `from` among
    /// them): each its key and span, without the line break, in order.
    /// Found by where rows start, not by walking them all.
    pub fn rows_between(&self, from: usize, to: usize) -> Vec<(String, Range<usize>)> {
        let first = self.starts.partition_point(|&s| s <= from).saturating_sub(1);
        (first..self.rows.len())
            .take_while(|&i| self.starts[i] <= to)
            .map(|i| (self.rows[i].key.clone(), self.starts[i]..self.starts[i] + self.rows[i].len()))
            .filter(|(_, r)| r.end >= from)
            .collect()
    }

    /// Each row's key, with where its first excerpt is now in its
    /// document, followed through the document's edits: (key, document
    /// id, position), for rows that have one and whose source can still
    /// be followed.
    pub fn row_sources(&self, rows: Range<usize>) -> Vec<(String, u64, usize)> {
        let rows = rows.start.min(self.rows.len())..rows.end.min(self.rows.len());
        self.rows[rows]
            .iter()
            .filter_map(|row| {
                let source = row.runs.iter().find_map(|r| r.source.as_ref())?;
                // Text inserted where a row starts is before the row: the
                // row is what follows it.
                let doc = source.doc.borrow();
                let entries = doc.entries_since(source.base)?;
                let start = entries.iter().fold(source.range.start, |p, e| e.changes.map_pos(p, techne_text::Assoc::After));
                Some((row.key.clone(), doc.id(), start))
            })
            .collect()
    }

    /// Each run with where it is in the text, in order.
    pub(crate) fn placed(&self) -> impl Iterator<Item = (usize, usize, Range<usize>)> + '_ {
        self.rows.iter().enumerate().flat_map(move |(i, row)| {
            row.runs.iter().enumerate().scan(self.starts[i], move |at, (j, run)| {
                let span = *at..*at + run.text.len();
                *at = span.end;
                Some((i, j, span))
            })
        })
    }

    /// The runs' faces between `from` and `to`, and excerpts whose source
    /// changed under them since they were shown, as `warning.stale`; the
    /// names interned by `name`.
    pub fn highlights(&self, from: usize, to: usize, name: &mut dyn FnMut(&str) -> FaceName) -> Vec<FaceRange> {
        let first = self.row_index(from).unwrap_or(0);
        let mut out = Vec::new();
        for (i, row) in self.rows.iter().enumerate().skip(first).take_while(|(i, _)| self.starts[*i] < to) {
            let mut at = self.starts[i];
            for run in &row.runs {
                let span = at..at + run.text.len();
                at = span.end;
                if span.start >= span.end || span.start >= to || span.end <= from {
                    continue;
                }
                let face = match &run.source {
                    Some(s) if crate::lens::now(s).is_err() => Some("warning.stale"),
                    _ => run.face.as_deref(),
                };
                if let Some(face) = face {
                    out.push(FaceRange { from: span.start, to: span.end, face: name(face) });
                }
            }
        }
        out
    }
}

/// The rows' runs with excerpts read and columns aligned: each column but
/// a row's last is padded to the widest of its kind, plus two spaces.
fn render(rows: Vec<RowSpec>) -> Result<Vec<Row>, String> {
    let run = |spec: RunSpec| -> Result<Run, String> {
        Ok(match spec.content {
            Content::Text(text) => Run { text, face: spec.face, source: None },
            Content::Excerpt(doc, range) => {
                let (text, base) = {
                    let d = doc.borrow();
                    let t = d.text();
                    let ok = |p: usize| p <= t.len_bytes() && t.char_to_byte(t.byte_to_char(p)) == p;
                    if range.start > range.end || !ok(range.start) || !ok(range.end) {
                        return Err(format!("{}..{} is not in the document", range.start, range.end));
                    }
                    (t.byte_slice(range.clone()).to_string(), d.revision())
                };
                Run { text, face: spec.face, source: Some(Source { doc, range, base }) }
            }
        })
    };
    let rows = rows
        .into_iter()
        .map(|r| Ok((r.key, r.columns.into_iter().map(|c| c.into_iter().map(run).collect()).collect::<Result<Vec<Vec<Run>>, String>>()?)))
        .collect::<Result<Vec<_>, String>>()?;
    let width = |c: &[Run]| c.iter().map(|r| r.text.chars().count()).sum::<usize>();
    let widths = rows.iter().fold(Vec::<usize>::new(), |mut w, (_, columns)| {
        for (i, c) in columns.iter().enumerate().take(columns.len().saturating_sub(1)) {
            if w.len() <= i {
                w.push(0);
            }
            w[i] = w[i].max(width(c));
        }
        w
    });
    let mut seen = std::collections::HashSet::new();
    rows.into_iter()
        .map(|(key, columns)| {
            if !seen.insert(key.clone()) {
                return Err(format!("two rows have the key {key:?}"));
            }
            let last = columns.len().saturating_sub(1);
            let runs = columns
                .into_iter()
                .enumerate()
                .flat_map(|(i, c)| {
                    let pad = if i < last { widths[i] + 2 - width(&c) } else { 0 };
                    c.into_iter().chain((pad > 0).then(|| Run { text: " ".repeat(pad), face: None, source: None }))
                })
                .collect();
            Ok(Row { key, runs })
        })
        .collect()
}

/// The longest run of `(new, old)` pairs (in new order) whose old indices
/// increase.
fn longest_increasing(pairs: &[(usize, usize)]) -> Vec<(usize, usize)> {
    // For each length, the index of the pair ending the best run so far.
    let mut tails: Vec<usize> = Vec::new();
    let mut before = vec![None; pairs.len()];
    for (i, &(_, o)) in pairs.iter().enumerate() {
        let k = tails.partition_point(|&t| pairs[t].1 < o);
        before[i] = k.checked_sub(1).map(|k| tails[k]);
        if k == tails.len() {
            tails.push(i);
        } else {
            tails[k] = i;
        }
    }
    let mut out = Vec::new();
    let mut at = tails.last().copied();
    while let Some(i) = at {
        out.push(pairs[i]);
        at = before[i];
    }
    out.reverse();
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(key: &str, columns: &[&str]) -> RowSpec {
        RowSpec {
            key: key.into(),
            columns: columns.iter().map(|c| vec![RunSpec { content: Content::Text(c.to_string()), face: None }]).collect(),
        }
    }

    fn text(p: &Presentation) -> String {
        p.text().to_string()
    }

    #[test]
    fn a_splice_shows_what_setting_every_row_does() {
        // Splices at the start, middle and end, adding, removing, keeping
        // and changing rows: the text, and where positions go, are those
        // of setting the whole list.
        let base = |p: &mut Presentation| {
            p.set_rows((0..6).map(|i| row(&format!("r{i}"), &[&format!("row {i}")])).collect()).unwrap();
        };
        // Each (at, remove, rows put there as (key, text)).
        type Splice<'a> = (usize, usize, Vec<(&'a str, &'a str)>);
        let cases: Vec<Splice> = vec![
            (0, 0, vec![("new", "new row")]),
            (0, 2, vec![("r1", "row 1 changed"), ("x", "x")]),
            (2, 2, vec![("r3", "row 3"), ("r2", "row 2")]),
            (3, 0, vec![]),
            (3, 3, vec![]),
            (6, 0, vec![("end1", "e1"), ("end2", "e2")]),
            (4, 2, vec![("r5", "row 5!")]),
            (0, 6, vec![]),
            (5, 1, vec![("r5", "row 5")]),
        ];
        for (at, remove, new) in cases {
            let spec = |rows: &[(&str, &str)]| rows.iter().map(|(k, t)| row(k, &[t])).collect::<Vec<_>>();
            let mut whole = Presentation::new();
            base(&mut whole);
            let mut spliced = Presentation::new();
            base(&mut spliced);
            let rev = whole.revision();
            let keys: Vec<(String, String)> = whole.rows.iter().map(|r| (r.key.clone(), r.text())).collect();
            let mut all: Vec<(&str, &str)> = keys.iter().map(|(k, t)| (k.as_str(), t.as_str())).collect();
            all.splice(at..at + remove, new.iter().copied());
            whole.set_rows(spec(&all)).unwrap();
            spliced.splice_rows(at, remove, spec(&new)).unwrap();
            assert_eq!(text(&spliced), text(&whole), "splice {at} {remove} {new:?}");
            for pos in 0..=base_len() {
                for assoc in [Assoc::Before, Assoc::After] {
                    assert_eq!(spliced.map_pos(pos, assoc, rev), whole.map_pos(pos, assoc, rev), "splice {at} {remove} {new:?}: {pos}");
                }
            }
        }
        fn base_len() -> usize {
            (0..6).map(|i| format!("row {i}").len() + 1).sum::<usize>() - 1
        }
    }

    #[test]
    fn a_splice_keeps_keys_unique() {
        let mut p = Presentation::new();
        p.set_rows(vec![row("a", &["a"]), row("b", &["b"])]).unwrap();
        assert!(p.splice_rows(1, 0, vec![row("a", &["again"])]).is_err());
        assert_eq!(text(&p), "a\nb", "nothing changed");
        p.splice_rows(0, 1, vec![row("a", &["a2"])]).unwrap();
        assert_eq!(text(&p), "a2\nb", "a key in the rows replaced may come back");
    }

    #[test]
    fn the_rows_of_a_range_are_found_by_where_they_start() {
        let mut p = Presentation::new();
        p.set_rows((0..1000).map(|i| row(&format!("k{i}"), &[&format!("row {i:03}")])).collect()).unwrap();
        // Each row 7 bytes and its line break: row 100 at 800.
        let keys = |from, to| p.rows_between(from, to).into_iter().map(|(k, r)| (k, r.start, r.end)).collect::<Vec<_>>();
        assert_eq!(keys(800, 810), [("k100".to_string(), 800, 807), ("k101".to_string(), 808, 815)]);
        assert_eq!(keys(807, 807), [("k100".to_string(), 800, 807)], "a row's end is in it");
        assert_eq!(keys(0, 0), [("k0".to_string(), 0, 7)]);
        assert_eq!(keys(7999, 9000), [("k999".to_string(), 7992, 7999)]);
    }

    #[test]
    fn columns_align_and_rows_keep_their_identity() {
        let mut p = Presentation::new();
        p.set_rows(vec![row("a", &["a", "one"]), row("b", &["bbb", "two"])]).unwrap();
        assert_eq!(text(&p), "a    one\nbbb  two");
        let rev = p.revision();
        // A caret on the start of b and one inside it.
        let (start, inside) = (9, 14);
        p.set_rows(vec![row("z", &["z", "new"]), row("b", &["bbb", "two!"]), row("c", &["c", "three"])]).unwrap();
        assert_eq!(text(&p), "z    new\nbbb  two!\nc    three");
        assert_eq!(p.map_pos(start, Assoc::After, rev), Some((9, false)), "b's start follows b");
        assert_eq!(p.map_pos(inside, Assoc::After, rev), Some((14, false)));
        assert_eq!(p.key_at(14), Some("b"));
        assert_eq!(p.key_at(18), Some("b"), "the end of a row is in it");
        assert_eq!(p.row_span("c"), Some(19..29));
    }

    /// A tag put in a row is another run in it, not another row.
    #[test]
    fn a_caret_stays_in_a_row_that_gains_a_run() {
        let runs = |texts: &[&str]| RowSpec {
            key: "r".into(),
            columns: vec![texts.iter().map(|t| RunSpec { content: Content::Text(t.to_string()), face: None }).collect()],
        };
        let mut p = Presentation::new();
        p.set_rows(vec![runs(&["o ", "change"])]).unwrap();
        let rev = p.revision();
        p.set_rows(vec![runs(&["o ", "TAG ", "change"])]).unwrap();
        assert_eq!(p.map_pos(0, Assoc::After, rev), Some((0, false)), "the row's start");
        assert_eq!(p.map_pos(4, Assoc::After, rev), Some((8, false)), "inside what stayed");
    }

    /// The same text in a row of another key, or of other documents, is
    /// another row: positions in the old one are no longer there.
    #[test]
    fn a_row_with_the_same_text_but_another_identity_is_replaced() {
        let excerpt = |key: &str, d: &Rc<RefCell<Document>>| RowSpec {
            key: key.into(),
            columns: vec![vec![RunSpec { content: Content::Excerpt(d.clone(), 0..3), face: None }]],
        };
        let (a, b) = (Rc::new(RefCell::new(Document::new("abc"))), Rc::new(RefCell::new(Document::new("abc"))));
        let mut p = Presentation::new();
        p.set_rows(vec![row("x", &["head"]), excerpt("e", &a)]).unwrap();
        let rev = p.revision();
        p.set_rows(vec![row("x", &["head"]), excerpt("e", &a)]).unwrap();
        assert_eq!(p.revision(), rev, "nothing changed");
        p.set_rows(vec![row("x", &["head"]), excerpt("e", &b)]).unwrap();
        assert_eq!(text(&p), "head\nabc");
        assert_eq!(p.map_pos(6, Assoc::After, rev), Some((8, true)), "a's row is gone");
        assert_eq!(p.map_pos(2, Assoc::After, rev), Some((2, false)), "the head stays");
        let rev = p.revision();
        p.set_rows(vec![row("x", &["head"]), row("y", &["abc"])]).unwrap();
        assert_eq!(p.map_pos(6, Assoc::After, rev), Some((8, true)), "so is a row of another key");
    }

    fn excerpt(d: &Rc<RefCell<Document>>, range: Range<usize>) -> RowSpec {
        RowSpec { key: "excerpt".into(), columns: vec![vec![RunSpec { content: Content::Excerpt(d.clone(), range), face: None }]] }
    }

    #[test]
    fn retargeting_an_excerpt_refuses_edits_of_its_old_source() {
        use crate::{Text, View};
        use techne_text::Group;

        // Equal text, and unequal text with a shared prefix, must both
        // replace the row rather than preserve its old source positions.
        for text in ["abc abc", "abc apt"] {
            let d = Rc::new(RefCell::new(Document::new(text)));
            let p = Rc::new(RefCell::new(Presentation::new()));
            p.borrow_mut().set_rows(vec![excerpt(&d, 0..3)]).unwrap();
            let rev = p.borrow().revision();
            let mut view = View::new(Text::Presentation(p.clone()), "user");
            p.borrow_mut().set_rows(vec![excerpt(&d, 4..7)]).unwrap();
            assert!(p.borrow().revision() > rev);
            assert!(p.borrow().map_pos(1, Assoc::After, rev).unwrap().1);
            assert!(view.edit_at(rev, vec![(0..1, "X".into())], Group::New).is_err());
            assert_eq!(d.borrow().text().to_string(), text);
        }
    }

    #[test]
    fn empty_and_newline_only_excerpts_invalidate_old_insertions() {
        use crate::{Text, View};
        use techne_text::Group;

        for (text, old, new) in [("abc abc", 0..0, 4..4), ("\nabc\n", 0..1, 4..5)] {
            let d = Rc::new(RefCell::new(Document::new(text)));
            let p = Rc::new(RefCell::new(Presentation::new()));
            p.borrow_mut().set_rows(vec![excerpt(&d, old)]).unwrap();
            let rev = p.borrow().revision();
            let mut view = View::new(Text::Presentation(p.clone()), "user");
            p.borrow_mut().set_rows(vec![excerpt(&d, new)]).unwrap();
            assert!(p.borrow().revision() > rev);
            assert!(p.borrow().map_pos(0, Assoc::After, rev).unwrap().1);
            assert!(view.edit_at(rev, vec![(0..0, "X".into())], Group::New).is_err());
            assert_eq!(d.borrow().text().to_string(), text);
        }
    }

    #[test]
    fn moved_sources_invalidate_stale_insertions_even_when_another_row_changes() {
        use crate::{Text, View};
        use techne_text::Group;

        for source in ["", "\n", "abc"] {
            let a = Rc::new(RefCell::new(Document::new(source)));
            let b = Rc::new(RefCell::new(Document::new(source)));
            let entry = |key: &str, d: &Rc<RefCell<Document>>| RowSpec {
                key: key.into(),
                columns: vec![vec![RunSpec { content: Content::Excerpt(d.clone(), 0..source.len()), face: None }]],
            };
            let p = Rc::new(RefCell::new(Presentation::new()));
            p.borrow_mut().set_rows(vec![entry("a", &a), entry("b", &b), row("c", &["x"])]).unwrap();
            let rev = p.borrow().revision();
            let mut view = View::new(Text::Presentation(p.clone()), "user");
            // The longest kept sequence is a,c: b is shown anew. The
            // unrelated change of c must not hide that semantic change.
            p.borrow_mut().set_rows(vec![entry("b", &b), entry("a", &a), row("c", &["y"])]).unwrap();
            let start = source.len() + 1;
            assert!(p.borrow().map_pos(start, Assoc::After, rev).unwrap().1);
            assert!(view.edit_at(rev, vec![(start..start, "X".into())], Group::New).unwrap_err().contains("source shown"));
            assert_eq!(a.borrow().text().to_string(), source);
            assert_eq!(b.borrow().text().to_string(), source);
        }
    }

    #[test]
    fn stale_end_insertions_cannot_cross_an_appended_row_boundary() {
        use crate::{Text, View};
        use techne_text::Group;

        for source in ["", "abc"] {
            for append in [false, true] {
                let a = Rc::new(RefCell::new(Document::new(source)));
                let b = Rc::new(RefCell::new(Document::new("xyz")));
                let p = Rc::new(RefCell::new(Presentation::new()));
                p.borrow_mut().set_rows(vec![excerpt(&a, 0..source.len())]).unwrap();
                let rev = p.borrow().revision();
                let mut view = View::new(Text::Presentation(p.clone()), "user");
                let original = excerpt(&a, 0..source.len());
                let mut added = excerpt(&b, 0..3);
                added.key = "added".into();
                p.borrow_mut().set_rows(if append { vec![original, added] } else { vec![added, original] }).unwrap();
                let end = source.len();
                assert_eq!(p.borrow().map_pos(end, Assoc::After, rev).unwrap().1, append);
                let edited = view.edit_at(rev, vec![(end..end, "X".into())], Group::New);
                if append {
                    assert!(edited.unwrap_err().contains("source shown"));
                    assert_eq!(a.borrow().text().to_string(), source);
                    // A current edit at that boundary still edits a, not b.
                    let current = p.borrow().revision();
                    view.edit_at(current, vec![(end..end, "X".into())], Group::New).unwrap();
                } else {
                    edited.unwrap();
                }
                assert_eq!(a.borrow().text().to_string(), format!("{source}X"));
                assert_eq!(b.borrow().text().to_string(), "xyz");
            }
        }
    }

    #[test]
    fn an_excerpt_following_its_source_keeps_its_identity() {
        use crate::{Text, View};
        use techne_text::Group;

        let d = Rc::new(RefCell::new(Document::new("abc abc")));
        let p = Rc::new(RefCell::new(Presentation::new()));
        p.borrow_mut().set_rows(vec![excerpt(&d, 4..7)]).unwrap();
        let rev = p.borrow().revision();
        let mut view = View::new(Text::Presentation(p.clone()), "user");
        view.set_selection(vec![techne_text::Range::caret(1)], 0).unwrap();
        let tx = d.borrow().edit(&"other".into(), [(0..0, "zz")]).unwrap();
        d.borrow_mut().apply(tx).unwrap();
        p.borrow_mut().set_rows(vec![excerpt(&d, 6..9)]).unwrap();
        assert_eq!(p.borrow().revision(), rev);
        assert_eq!(view.selection().ranges()[0].head, 1);
        view.edit_at(rev, vec![(0..3, "XYZ".into())], Group::New).unwrap();
        assert_eq!(d.borrow().text().to_string(), "zzabc XYZ");
    }

    #[test]
    fn rows_that_stay_are_followed_where_others_come_and_go() {
        let mut p = Presentation::new();
        let rows = |keys: &[&str]| keys.iter().map(|k| row(k, &[k])).collect::<Vec<_>>();
        p.set_rows(rows(&["a", "b", "c", "d"])).unwrap();
        let rev = p.revision();
        p.set_rows(rows(&["x", "c", "a", "d", "y"])).unwrap();
        assert_eq!(text(&p), "x\nc\na\nd\ny");
        // a and d keep their order (as long a run as c and d); c moved.
        assert_eq!(p.map_pos(0, Assoc::After, rev), Some((4, false)), "a");
        assert_eq!(p.map_pos(6, Assoc::After, rev), Some((6, false)), "d");
        assert!(p.map_pos(4, Assoc::After, rev).unwrap().1, "c was shown again");
        let first = p.revision();
        p.set_rows(rows(&["x", "c", "a", "d", "y"])).unwrap();
        assert_eq!(p.revision(), first, "the same rows change nothing");
        assert!(p.set_rows(rows(&["a", "a"])).is_err(), "keys differ");
    }

    #[test]
    fn faces_of_runs() {
        let mut p = Presentation::new();
        let face = |t: &str, f: &str| RunSpec { content: Content::Text(t.into()), face: Some(f.into()) };
        p.set_rows(vec![RowSpec { key: "k".into(), columns: vec![vec![face("label", "comment")], vec![face("value", "string")]] }])
            .unwrap();
        let mut faces = crate::faces::Faces::empty();
        let h = p.highlights(0, p.len(), &mut |n| faces.name(n));
        assert_eq!(h.iter().map(|h| (h.from, h.to, faces.name_text(h.face))).collect::<Vec<_>>(), [(0, 5, "comment"), (7, 12, "string")]);
    }
}
