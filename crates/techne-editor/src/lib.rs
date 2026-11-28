//! Documents, presentations and views for techne Lisp.
//!
//! A view is one interaction with a text (EDITOR.md, section 1): an actor
//! and a selection. The text is a document, or a presentation of keyed rows
//! (`presentation`), whose excerpts of documents are edited through to them
//! (`lens`). A view's selection follows other actors' changes on its own
//! (carets stay before insertions into a document, and follow the row they
//! are on through a presentation's); its own edits move its carets past
//! what they insert. Commands, keymaps and the two key profiles are Lisp, in
//! `lisp/editor`; this crate gives them the text core.
//!
//! Positions are byte offsets, opaque to Lisp: it gets them from motions and
//! hands them back, and reads text through `document-substring`. The
//! natives reading text take a document or a presentation alike.
//!
//! `runtime` drives a session for each frontend attached, over the data-only
//! protocol in `present`; `host` runs it for frontends in this process, and
//! `server` opens files in it for other programs. `segment` is what
//! frontends share to scroll by anchor.

mod access;
pub mod attach;
pub mod capture;
mod deadline;
pub mod edits;
pub mod faces;
pub mod hints;
pub mod host;
pub mod images;
pub mod lens;
mod lisp_indent;
mod lsp_text;
pub mod matcher;
pub mod operation;
pub mod present;
pub mod presentation;
mod regexp_search;
mod remote_save;
pub mod rpc;
pub mod runtime;
mod search;
pub mod segment;
pub mod server;
pub mod service;
pub mod syntax;

use std::{
    cell::{Ref, RefCell},
    collections::HashMap,
    path::{Path, PathBuf},
    rc::{Rc, Weak},
    sync::Arc,
};

use presentation::Presentation;
use techne_text::{
    Actor, Assoc, ChangeSet, Document, Group, OperationId, Range, Revision, Selection, Transaction,
    motion::{self, Words},
    ropey::Rope,
};
use techne_vm::{
    api::{Arg, Bytes, Foreign, FromValue, IntoValue, Value},
    regexp::Regexp,
    vm::{Error, Vm},
};

type Doc = Foreign<RefCell<Document>>;
type Pres = Foreign<RefCell<Presentation>>;
type Mat = Foreign<RefCell<matcher::Matcher>>;
type Specs = Foreign<RefCell<lisp_indent::Specs>>;
pub(crate) type Documents = Rc<RefCell<HashMap<PathBuf, Weak<RefCell<Document>>>>>;
pub(crate) type LastRecovery = Rc<RefCell<Option<(u64, techne_text::Recovery)>>>;

/// The document of the file at `path`: the one open already, or opened with
/// the journal `journal` gives, and what was recovered from it then.
pub(crate) fn open_shared(
    documents: &Documents,
    path: &Path,
    journal: impl FnOnce() -> Result<PathBuf, String>,
) -> Result<(Rc<RefCell<Document>>, Option<techne_text::Recovery>), String> {
    let canonical = techne_text::document::file_path(path).map_err(|e| e.to_string())?;
    if let Some(doc) = documents.borrow().get(&canonical).and_then(Weak::upgrade) {
        if doc.borrow().is_decoded() {
            return Err(format!("{}: already open through a codec", path.display()));
        }
        if !doc.borrow().has_journal() {
            return Err(format!("{}: already open without a journal", path.display()));
        }
        return Ok((doc, None));
    }
    let (doc, recovery) = Document::open_pinned(&canonical, &journal()?).map_err(|e| format!("{}: {e}", path.display()))?;
    let doc = Rc::new(RefCell::new(doc));
    documents.borrow_mut().insert(canonical, Rc::downgrade(&doc));
    Ok((doc, Some(recovery)))
}

/// The document of a previously canonicalized and classified file at `path`:
/// the one open already, or opened via directory-handle-relative no-follow
/// verification with the journal `journal` gives. Never re-canonicalizes or
/// adopts a different target path.
pub(crate) fn open_shared_pinned(
    documents: &Documents,
    path: &Path,
    journal: impl FnOnce() -> Result<PathBuf, String>,
) -> Result<(Rc<RefCell<Document>>, Option<techne_text::Recovery>), String> {
    techne_text::document::verify_pinned_path(path, "opening").map_err(|e| format!("{}: {e}", path.display()))?;
    if let Some(doc) = documents.borrow().get(path).and_then(Weak::upgrade) {
        if doc.borrow().is_decoded() {
            return Err(format!("{}: already open through a codec", path.display()));
        }
        if !doc.borrow().has_journal() {
            return Err(format!("{}: already open without a journal", path.display()));
        }
        return Ok((doc, None));
    }
    let (doc, recovery) = Document::open_pinned(path, &journal()?).map_err(|e| format!("{}: {e}", path.display()))?;
    let doc = Rc::new(RefCell::new(doc));
    documents.borrow_mut().insert(path.to_path_buf(), Rc::downgrade(&doc));
    Ok((doc, Some(recovery)))
}

/// Open a pinned canonical `path`, discarding any stale journal at `journal`.
pub(crate) fn open_shared_pinned_discarding_journal(
    documents: &Documents,
    path: &Path,
    journal: impl FnOnce() -> Result<PathBuf, String>,
    expected_digest: Option<&str>,
) -> Result<Rc<RefCell<Document>>, String> {
    techne_text::document::verify_pinned_path(path, "opening").map_err(|e| format!("{}: {e}", path.display()))?;
    if let Some(doc) = documents.borrow().get(path).and_then(Weak::upgrade) {
        if doc.borrow().is_decoded() {
            return Err(format!("{}: already open through a codec", path.display()));
        }
        if !doc.borrow().has_journal() {
            return Err(format!("{}: already open without a journal", path.display()));
        }
        return Ok(doc);
    }
    let doc =
        Document::open_pinned_discarding_journal(path, &journal()?, expected_digest).map_err(|e| format!("{}: {e}", path.display()))?;
    let doc = Rc::new(RefCell::new(doc));
    documents.borrow_mut().insert(path.to_path_buf(), Rc::downgrade(&doc));
    Ok(doc)
}

/// Open a pinned canonical `path`, recovering unsaved edits from its stale
/// journal onto the current file on disk as a dirty edit by `actor`.
pub(crate) fn open_shared_pinned_recovering_journal(
    documents: &Documents,
    path: &Path,
    journal: impl FnOnce() -> Result<PathBuf, String>,
    actor: &str,
    expected_digest: Option<&str>,
) -> Result<Rc<RefCell<Document>>, String> {
    techne_text::document::verify_pinned_path(path, "opening").map_err(|e| format!("{}: {e}", path.display()))?;
    if let Some(doc) = documents.borrow().get(path).and_then(Weak::upgrade) {
        if doc.borrow().is_decoded() {
            return Err(format!("{}: already open through a codec", path.display()));
        }
        if !doc.borrow().has_journal() {
            return Err(format!("{}: already open without a journal", path.display()));
        }
        return Ok(doc);
    }
    let actor = Arc::from(actor);
    let doc = Document::open_pinned_recovering_journal(path, &journal()?, &actor, expected_digest)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let doc = Rc::new(RefCell::new(doc));
    documents.borrow_mut().insert(path.to_path_buf(), Rc::downgrade(&doc));
    Ok(doc)
}

const MAX_JOURNAL_DISK_PROBE_BYTES: usize = 64 * 1024 * 1024;

fn journal_disk_status(info: &techne_text::journal::Info) -> &'static str {
    if info.unreadable {
        return "unknown";
    }
    let Some(path) = info.file_path.as_deref() else {
        return "unknown";
    };
    if !path.starts_with('/') {
        return "unknown";
    }
    let p = Path::new(path);
    // Only probe disk when the journal's own path matches the canonical state-dir
    // journal for the recorded file path (or an explicit inspect of that file).
    let Ok(expected) = runtime::journal_path_ro(p) else {
        return "unknown";
    };
    if expected != info.journal_path {
        return "unknown";
    }
    let Ok(bytes) = techne_text::document::read_disk_bytes_pinned_bounded(p, MAX_JOURNAL_DISK_PROBE_BYTES) else {
        return "unknown";
    };
    let disk_hash = techne_text::journal::hash(bytes.as_deref().unwrap_or(&[]));
    if disk_hash == info.base_hash || info.saving_hashes.contains(&disk_hash) { "matches" } else { "conflict" }
}

fn journal_info_to_value(vm: &mut Vm, info: &techne_text::journal::Info, disk_status: &str) -> Result<Value, Error> {
    let items: Vec<Value> = vec![
        info.journal_path.display().to_string().into_value(vm)?,
        info.file_path.clone().into_value(vm)?,
        info.timestamp_secs.map(|t| t as i64).into_value(vm)?,
        (info.tx_count as i64).into_value(vm)?,
        info.has_base_text.into_value(vm)?,
        info.torn.into_value(vm)?,
        info.unreadable.into_value(vm)?,
        info.locked.into_value(vm)?,
        (info.size_bytes as i64).into_value(vm)?,
        disk_status.to_string().into_value(vm)?,
        info.digest.clone().into_value(vm)?,
    ];
    items.into_value(vm)
}

/// The document of the file at `path`: the one open already (refusing to
/// reuse a non-decoded document or one with a different retention policy),
/// or opened from pre-decoded `text` and stored `raw_bytes`. When `journal`
/// is `None`, fails closed if a journal already exists on disk or is held
/// by another process, without creating any directory or lock file.
pub(crate) fn open_shared_decoded(
    documents: &Documents,
    path: &Path,
    alias: Option<&Path>,
    raw_bytes: Option<&[u8]>,
    text: String,
    journal: Option<impl FnOnce() -> Result<PathBuf, String>>,
) -> Result<(Rc<RefCell<Document>>, Option<techne_text::Recovery>), String> {
    techne_text::document::verify_pinned_path(path, "decoding").map_err(|e| format!("{}: {e}", path.display()))?;
    if let Some(doc) = documents.borrow().get(path).and_then(Weak::upgrade) {
        if !doc.borrow().is_decoded() {
            return Err(format!("{}: already open without a codec", path.display()));
        }
        if journal.is_none() && doc.borrow().has_journal() {
            return Err(format!("{}: already open with a journal", path.display()));
        }
        if journal.is_some() && !doc.borrow().has_journal() {
            return Err(format!("{}: already open without a journal", path.display()));
        }
        return Ok((doc, None));
    }
    let journal_path = match journal {
        Some(f) => Some(f()?),
        None => {
            runtime::check_no_existing_journal(path, alias)?;
            None
        }
    };
    let (doc, recovery) = Document::open_decoded(techne_text::Place::File(path.to_path_buf()), raw_bytes, text, journal_path.as_deref())
        .map_err(|e| format!("{}: {e}", path.display()))?;
    let doc = Rc::new(RefCell::new(doc));
    documents.borrow_mut().insert(path.to_path_buf(), Rc::downgrade(&doc));
    Ok((doc, Some(recovery)))
}

/// The document of the file at `path` with `Retention::None`: the one open
/// already (refusing to reuse a decoded or journaled document), or opened
/// without a journal or lock file after checking no journal exists on disk.
pub(crate) fn open_shared_without_journal(
    documents: &Documents,
    path: &Path,
    alias: Option<&Path>,
) -> Result<Rc<RefCell<Document>>, String> {
    techne_text::document::verify_pinned_path(path, "opening").map_err(|e| format!("{}: {e}", path.display()))?;
    if let Some(doc) = documents.borrow().get(path).and_then(Weak::upgrade) {
        if doc.borrow().is_decoded() {
            return Err(format!("{}: already open through a codec", path.display()));
        }
        if doc.borrow().has_journal() {
            return Err(format!("{}: already open with a journal", path.display()));
        }
        return Ok(doc);
    }
    runtime::check_no_existing_journal(path, alias)?;
    let doc = Document::open_without_journal_pinned(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let doc = Rc::new(RefCell::new(doc));
    documents.borrow_mut().insert(path.to_path_buf(), Rc::downgrade(&doc));
    Ok(doc)
}

struct ReloadState {
    document: u64,
    revision: Revision,
    disk_hash: Option<[u8; 32]>,
    location_gen: u64,
    generation: Option<u64>,
}

/// What a view shows: a document, or a presentation.
#[derive(Clone)]
pub enum Text {
    Document(Rc<RefCell<Document>>),
    Presentation(Rc<RefCell<Presentation>>),
}

impl Text {
    pub fn rope(&self) -> Ref<'_, Rope> {
        match self {
            Text::Document(d) => Ref::map(d.borrow(), Document::text),
            Text::Presentation(p) => Ref::map(p.borrow(), Presentation::text),
        }
    }

    pub fn len(&self) -> usize {
        self.rope().len_bytes()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn revision(&self) -> Revision {
        match self {
            Text::Document(d) => d.borrow().revision(),
            Text::Presentation(p) => p.borrow().revision(),
        }
    }

    /// Where `pos` of the text at `rev` is now (`Document::map_pos`).
    pub fn map_pos(&self, pos: usize, assoc: Assoc, rev: Revision) -> Option<(usize, bool)> {
        match self {
            Text::Document(d) => d.borrow().map_pos(pos, assoc, rev),
            Text::Presentation(p) => p.borrow().map_pos(pos, assoc, rev),
        }
    }

    /// The changes since `rev`, oldest first, or `None` when it is too far
    /// back.
    fn changes_since(&self, rev: Revision) -> Option<Vec<ChangeSet>> {
        match self {
            Text::Document(d) => d.borrow().entries_since(rev).map(|es| es.iter().map(|e| e.changes.clone()).collect()),
            Text::Presentation(p) => p.borrow().changes_since(rev).map(<[ChangeSet]>::to_vec),
        }
    }

    /// Identifies the text: the same for every handle to it, never
    /// another text's, also after it is gone.
    pub fn id(&self) -> u64 {
        match self {
            Text::Document(d) => d.borrow().id(),
            Text::Presentation(p) => p.borrow().id(),
        }
    }

    pub fn document(&self) -> Option<&Rc<RefCell<Document>>> {
        match self {
            Text::Document(d) => Some(d),
            Text::Presentation(_) => None,
        }
    }
}

pub struct View {
    /// Identifies the view in the presentation protocol.
    id: u64,
    text: Text,
    actor: Actor,
    selection: Selection,
    /// A position on the first visible line (EDITOR.md, section 6). It
    /// follows changes like a caret, so text inserted above the screen does
    /// not move what is shown.
    scroll: usize,
    /// The revision the selection and scroll anchor are for.
    revision: Revision,
    /// An explicit editing restriction of this view. Scheme commands also
    /// check the buffer's read-only option at mutation time (EDITOR.md,
    /// section 3); generated writers use separate, unrestricted views.
    read_only: bool,
}

impl View {
    pub fn new(text: Text, actor: &str) -> View {
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let revision = text.revision();
        View { id, text, actor: Arc::from(actor), selection: Selection::single(Range::caret(0)), scroll: 0, revision, read_only: false }
    }

    pub fn of_document(doc: Rc<RefCell<Document>>, actor: &str) -> View {
        View::new(Text::Document(doc), actor)
    }

    pub fn id(&self) -> u64 {
        self.id
    }

    /// Another view of the same text, as this one is now.
    pub fn split(&mut self) -> View {
        self.sync();
        View {
            selection: self.selection.clone(),
            scroll: self.scroll,
            read_only: self.read_only,
            ..View::new(self.text.clone(), &self.actor)
        }
    }

    /// Follow changes made since the selection was last updated. Through a
    /// presentation, a caret where rows were added stays on its row, after
    /// them.
    fn sync(&mut self) {
        let rev = self.text.revision();
        if rev == self.revision {
            return;
        }
        let rows = matches!(self.text, Text::Presentation(_));
        let anchor = if rows { Assoc::After } else { Assoc::Before };
        (self.selection, self.scroll) = match self.text.changes_since(self.revision) {
            Some(changes) => changes.iter().fold((self.selection.clone(), self.scroll), |(s, p), c| {
                (if rows { s.map_own(c) } else { s.map(c) }, c.map_pos(p, anchor))
            }),
            None => (Selection::single(Range::caret(0)), 0),
        };
        self.revision = rev;
    }

    pub fn selection(&mut self) -> &Selection {
        self.sync();
        &self.selection
    }

    pub fn text(&self) -> &Text {
        &self.text
    }

    pub fn scroll(&mut self) -> usize {
        self.sync();
        self.scroll
    }

    /// Scroll to `pos` of the text at `revision`, mapped to the current text.
    /// Refused when that revision is no longer in the history.
    pub fn scroll_to(&mut self, pos: usize, revision: Revision) -> Result<(), String> {
        self.sync();
        let (p, _) = self.text.map_pos(pos, Assoc::Before, revision).ok_or("the scrolled text is gone")?;
        self.scroll = p.min(self.text.len());
        Ok(())
    }

    pub fn set_selection(&mut self, ranges: Vec<Range>, primary: usize) -> Result<(), String> {
        self.sync();
        {
            let text = self.text.rope();
            let on_boundary = |p: usize| p <= text.len_bytes() && text.char_to_byte(text.byte_to_char(p)) == p;
            if let Some(r) = ranges.iter().find(|r| !on_boundary(r.anchor) || !on_boundary(r.head)) {
                return Err(format!("view-set-ranges!: ({} {}) is not a position in the document", r.anchor, r.head));
            }
        }
        if primary >= ranges.len() {
            return Err("view-set-ranges!: no primary range".into());
        }
        self.selection = Selection::new(ranges, primary);
        Ok(())
    }

    /// Apply edits as this view's actor; the view's carets move past them.
    /// Edits that change nothing make no transaction. Through a
    /// presentation they go to its excerpts' documents.
    pub fn edit(&mut self, edits: Vec<(std::ops::Range<usize>, String)>, group: Group) -> Result<Revision, String> {
        self.edit_in(edits, group, None)
    }

    /// As `edit`, in `operation`: its transactions name it.
    pub fn edit_in(
        &mut self,
        edits: Vec<(std::ops::Range<usize>, String)>,
        group: Group,
        operation: Option<OperationId>,
    ) -> Result<Revision, String> {
        self.sync();
        if self.read_only {
            return Err("Buffer is read-only".into());
        }
        let (rev, changes) = match &self.text {
            Text::Presentation(p) => match p.borrow_mut().edit_in(&self.actor, edits, group, operation)? {
                Some(edited) => edited,
                None => return Ok(self.revision),
            },
            Text::Document(d) => {
                let mut doc = d.borrow_mut();
                let mut tx = doc.edit(&self.actor, edits).map_err(|e| e.to_string())?;
                if tx.changes.is_identity() {
                    return Ok(doc.revision());
                }
                tx.group = group;
                tx.operation = operation;
                let changes = tx.changes.clone();
                (doc.apply(tx).map_err(|e| e.to_string())?, changes)
            }
        };
        self.selection = self.selection.map_own(&changes);
        self.scroll = changes.map_pos(self.scroll, Assoc::Before);
        self.revision = rev;
        Ok(rev)
    }

    /// Apply edits made against the text at `base`, as this view's actor:
    /// moved past what changed since, or refused, saying by whom, when that
    /// touched the same text. For a command that looked at the text, waited
    /// (for a process, a service) and then edits what it saw.
    pub fn edit_at(&mut self, base: Revision, edits: Vec<(std::ops::Range<usize>, String)>, group: Group) -> Result<Revision, String> {
        self.edit_at_in(base, edits, group, None)
    }

    /// As `edit_at`, in `operation`.
    pub fn edit_at_in(
        &mut self,
        base: Revision,
        edits: Vec<(std::ops::Range<usize>, String)>,
        group: Group,
        operation: Option<OperationId>,
    ) -> Result<Revision, String> {
        let moved = self.rebase_at(base, edits)?;
        self.edit_in(moved, group, operation)
    }

    /// The edits made against the text at `base`, moved past what changed
    /// since, as `edit_at` would make them now — or why it would refuse
    /// them — without making them.
    pub fn rebase_at(
        &mut self,
        base: Revision,
        edits: Vec<(std::ops::Range<usize>, String)>,
    ) -> Result<Vec<(std::ops::Range<usize>, String)>, String> {
        self.sync();
        if self.read_only {
            return Err("Buffer is read-only".into());
        }
        let gone = "the text the edit was made against is no longer in the history";
        let later = self.text.changes_since(base).ok_or(gone)?;
        let len = later.first().map_or(self.text.len(), ChangeSet::len_before);
        let changes = ChangeSet::from_edits(len, edits).map_err(|e| e.to_string())?;
        let moved = match &self.text {
            Text::Document(d) => {
                let tx = Transaction { base, actor: self.actor.clone(), changes, group: Group::New, operation: None };
                d.borrow().rebase(tx).map_err(|e| format!("Refused: {e} since"))?.changes
            }
            Text::Presentation(p) => p.borrow().rebase(base, changes)?,
        };
        Ok(moved.edits().map(|(r, t)| (r, t.to_string())).collect())
    }

    /// Whether this view and `other` show the same text.
    fn same_text(&self, other: &View) -> bool {
        match (&self.text, &other.text) {
            (Text::Document(a), Text::Document(b)) => Rc::ptr_eq(a, b),
            (Text::Presentation(a), Text::Presentation(b)) => Rc::ptr_eq(a, b),
            _ => false,
        }
    }
}

/// One text's part of `edit_all_at`: its view, the revision its edits
/// were made against, and the edits.
pub type BatchEntry<'a> = (&'a RefCell<View>, Revision, Vec<(std::ops::Range<usize>, String)>);

/// Apply edits to several texts, all or none: each `(view, base, edits)`
/// as `View::edit_at` would, each a change of its own. Every one is
/// rebased first, and none is made if one is refused (`Err((index,
/// why))`); if making one fails then (its journal, say), those made are
/// undone before returning, in this one call — nothing else edits
/// between. A text named twice is refused: its edits are one entry.
/// Each change is made in `operation`.
pub fn edit_all_at(batch: &[BatchEntry<'_>], group: Group, operation: Option<OperationId>) -> Result<Vec<Revision>, (usize, String)> {
    for (i, (v, ..)) in batch.iter().enumerate() {
        if batch[..i].iter().any(|(w, ..)| std::ptr::eq(*w, *v) || w.borrow().same_text(&v.borrow())) {
            return Err((i, "the same text twice".into()));
        }
    }
    let mut moved = Vec::with_capacity(batch.len());
    for (i, (v, base, edits)) in batch.iter().enumerate() {
        moved.push(v.borrow_mut().rebase_at(*base, edits.clone()).map_err(|e| (i, e))?);
    }
    let mut made: Vec<(usize, bool)> = Vec::with_capacity(batch.len());
    for (i, ((v, ..), edits)) in batch.iter().zip(moved).enumerate() {
        let before = v.borrow().text.revision();
        match v.borrow_mut().edit_in(edits, group, operation) {
            Ok(rev) => made.push((i, rev != before)),
            Err(e) => {
                let mut undone = Vec::new();
                for &(j, changed) in made.iter().rev() {
                    if changed && let Err(u) = batch[j].0.borrow_mut().revert_in(true, operation) {
                        undone.push(u);
                    }
                }
                let e = if undone.is_empty() { e } else { format!("{e}; and undoing the others failed: {}", undone.join("; ")) };
                return Err((i, e));
            }
        }
    }
    Ok(batch.iter().map(|(v, ..)| v.borrow().revision).collect())
}

impl View {
    /// Undo or redo this actor's last unit; the caret goes where it changed.
    pub fn revert(&mut self, undo: bool) -> Result<Revision, String> {
        self.revert_in(undo, None)
    }

    /// As `revert`, in `operation`.
    pub fn revert_in(&mut self, undo: bool, operation: Option<OperationId>) -> Result<Revision, String> {
        self.sync();
        if self.read_only {
            return Err("Buffer is read-only".into());
        }
        let before = self.revision;
        let rev = match &self.text {
            Text::Presentation(p) => p.borrow_mut().revert_in(&self.actor, undo, operation)?,
            Text::Document(d) => {
                let mut doc = d.borrow_mut();
                if undo { doc.undo_in(&self.actor, operation) } else { doc.redo_in(&self.actor, operation) }.map_err(|e| e.to_string())?
            }
        };
        if rev == before {
            return Ok(rev);
        }
        let changes = self.text.changes_since(rev - 1).expect("just changed").pop().expect("one change");
        self.scroll = changes.map_pos(self.scroll, Assoc::Before);
        self.selection = match changes.edits().next() {
            // Nothing before the first edit moves.
            Some((r, _)) => Selection::single(Range::caret(r.start)),
            None => self.selection.map(&changes),
        };
        self.revision = rev;
        Ok(rev)
    }
}

/// A text from Lisp: a document or a presentation.
pub(crate) struct TextArg(pub(crate) Text);

impl FromValue for TextArg {
    fn from_arg(v: Arg<'_>) -> Result<Self, Error> {
        if let Some(d) = v.foreign::<RefCell<Document>>() {
            return Ok(TextArg(Text::Document(d)));
        }
        match v.foreign::<RefCell<Presentation>>() {
            Some(p) => Ok(TextArg(Text::Presentation(p))),
            None => Err(Error::new(format!("expected a document or a presentation, got {}", v.brief()))),
        }
    }
}

impl IntoValue for Text {
    fn into_value(self, vm: &mut Vm) -> Result<Value, Error> {
        match self {
            Text::Document(d) => Foreign(d).into_value(vm),
            Text::Presentation(p) => Foreign(p).into_value(vm),
        }
    }
}

/// An integer, a string or a document, for lists of them handed to Lisp.
enum Datum {
    Int(usize),
    Str(String),
    Doc(Rc<RefCell<Document>>),
}

impl IntoValue for Datum {
    fn into_value(self, vm: &mut Vm) -> Result<Value, Error> {
        match self {
            Datum::Int(n) => n.into_value(vm),
            Datum::Str(s) => s.into_value(vm),
            Datum::Doc(d) => Foreign(d).into_value(vm),
        }
    }
}

/// A row of a presentation from Lisp: `(key column ...)`, a column a run or
/// a list of runs, a run a string, `(text face)`, or an excerpt `(document
/// from to)` or `(document from to face)`; a face a symbol or #f.
struct RowArg(presentation::RowSpec);

impl FromValue for RowArg {
    fn from_arg(v: Arg<'_>) -> Result<Self, Error> {
        use presentation::{Content, RunSpec};
        let face = |v: Arg<'_>| v.symbol_name().map(|s| s.to_string());
        let run = |r: Arg<'_>| -> Result<RunSpec, Error> {
            if let Some(text) = r.as_str() {
                return Ok(RunSpec { content: Content::Text(text.to_owned()), face: None });
            }
            let items = list(r)?;
            match items[..] {
                [text, f] => Ok(RunSpec { content: Content::Text(String::from_arg(text)?), face: face(f) }),
                [d, from, to] | [d, from, to, _] => {
                    let f = items.get(3).copied().and_then(face);
                    let range = usize::from_arg(from)?..usize::from_arg(to)?;
                    Ok(RunSpec { content: Content::Excerpt(Doc::from_arg(d)?.0, range), face: f })
                }
                _ => Err(Error::new("a run is a string, (text face) or (document from to [face])")),
            }
        };
        let items = list(v)?;
        let (key, columns) = items.split_first().ok_or_else(|| Error::new("a row is (key column ...)"))?;
        let key = String::from_arg(*key)?;
        let columns = columns
            .iter()
            .map(|&c| {
                // A column of one run, or a list of runs.
                let one = c.as_str().is_some()
                    || c.is_symbol()
                    || c.items().is_some_and(|items| {
                        items.first().is_some_and(|x| x.foreign::<RefCell<Document>>().is_some())
                            || (items.len() == 2 && items[0].as_str().is_some() && (items[1].is_symbol() || items[1].is_false()))
                    });
                if one { run(c).map(|r| vec![r]) } else { list(c)?.into_iter().map(run).collect() }
            })
            .collect::<Result<_, Error>>()?;
        Ok(RowArg(presentation::RowSpec { key, columns }))
    }
}

/// The elements of a list (or a vector).
fn list(v: Arg<'_>) -> Result<Vec<Arg<'_>>, Error> {
    v.items().ok_or_else(|| v.type_error("list"))
}

/// An edit from Lisp: `(from to text)`.
#[derive(Clone)]
pub(crate) struct EditArg(usize, usize, String);

impl FromValue for EditArg {
    fn from_arg(v: Arg<'_>) -> Result<Self, Error> {
        match list(v)?[..] {
            [from, to, text] => Ok(EditArg(usize::from_arg(from)?, usize::from_arg(to)?, String::from_arg(text)?)),
            _ => Err(Error::new("an edit is (from to text)".to_string())),
        }
    }
}

type ViewArg = Foreign<RefCell<View>>;

/// One of a batch of edits: (view base edits).
pub(crate) struct BatchArg(ViewArg, i64, Vec<EditArg>);

impl FromValue for BatchArg {
    fn from_arg(v: Arg<'_>) -> Result<Self, Error> {
        match list(v)?[..] {
            [view, base, edits] => Ok(BatchArg(ViewArg::from_arg(view)?, i64::from_arg(base)?, Vec::<EditArg>::from_arg(edits)?)),
            _ => Err(Error::new("a batch's entry is (view base edits)".to_string())),
        }
    }
}

/// Define the editor procedures in `vm`.
pub fn install(vm: &mut Vm) {
    install_with(vm, Documents::default(), LastRecovery::default(), syntax::Shared::default());
}

pub(crate) fn install_with(vm: &mut Vm, documents: Documents, last_recovery: LastRecovery, trees: syntax::Shared) {
    syntax::install(vm, trees);
    images::install(vm);
    capture::install(vm);
    rpc::install(vm);
    vm.name_foreign_type::<RefCell<Document>>("document");
    vm.name_foreign_type::<RefCell<Presentation>>("presentation");
    vm.name_foreign_type::<RefCell<View>>("view");
    let access = access::Shared::default();
    let current = operation::Current::default();
    operation::install(vm, current.clone());
    service::install(vm, access.clone());
    access::install(vm, access.clone(), current.clone());

    techne_vm::procedures! { vm;
        /// Return a new document holding TEXT, with no file.
        "(make-document text)" => |text: String| Foreign::new(RefCell::new(Document::new(&text)));
    }
    techne_vm::procedures! { vm;
        /// In a handler procedure (`with-exception-handler`): the frames
        /// where the condition it runs for was raised, innermost first, as
        /// "name (file:line:col)". Empty elsewhere. A `guard` unwinds them
        /// before its clauses run, so only a handler can still see them.
        #[vm]
        "(%raise-backtrace)" => |vm: &mut Vm| -> Vec<String> { vm.raise_backtrace().to_vec() };
    }
    techne_vm::procedures! { vm;
        /// Keep at most REVISIONS of DOCUMENT's history, or all of it when
        /// REVISIONS is #f: a log's, which would otherwise keep every line
        /// it ever had, deleted ones too. Older revisions are forgotten,
        /// with what undo could reverse there. Refused for a file's document,
        /// whose journal keeps it whole.
        "(document-limit-history! document revisions)" => |d: Doc, revisions: Option<usize>| -> Result<(), String> {
            d.borrow_mut().limit_history(revisions).map_err(|e| format!("document-limit-history!: {e}"))
        };
    }
    let explicit_documents = documents.clone();
    vm.requiring(techne_vm::vm::Capability::Files, |vm| {
        techne_vm::procedures! { vm;
            /// Open the file at PATH as a document, journaling its edits to JOURNAL.
            /// Unsaved edits found in JOURNAL are replayed.
            "(open-document path journal)" => move |path: String, journal: String| -> Result<Doc, String> {
                open_shared(&explicit_documents, Path::new(&path), || Ok(PathBuf::from(journal))).map(|(d, _)| Foreign(d))
            };
        }
    });
    // The text natives take a document or a presentation: both are text a
    // view shows. Texts are the same when their ids are (each handle Lisp
    // gets is a new object).
    techne_vm::procedures! { vm;
        /// Return a number identifying TEXT, a document or a presentation.
        /// Each handle Lisp gets is a new object; compare texts by this.
        "(document-id text)" => |t: TextArg| t.0.id() as i64;
    }
    techne_vm::procedures! { vm;
        /// Return the whole of TEXT, a document or a presentation.
        "(document-string text)" => |t: TextArg| t.0.rope().to_string();
    }
    techne_vm::procedures! { vm;
        /// Return the length of TEXT in bytes.
        "(document-length text)" => |t: TextArg| t.0.len();
    }
    techne_vm::procedures! { vm;
        /// Return the revision of TEXT, which each change increases.
        "(document-revision text)" => |t: TextArg| t.0.revision() as i64;
    }
    techne_vm::procedures! { vm;
        /// Return #t if TEXT is a document with edits not yet saved.
        "(document-dirty? text)" => |t: TextArg| t.0.document().is_some_and(|d| d.borrow().is_dirty());
    }
    techne_vm::procedures! { vm;
        /// Return the file TEXT was opened from, or #f.
        "(document-path text)" => |t: TextArg| t.0.document().and_then(|d| match d.borrow().place()? {
            techne_text::Place::File(p) => Some(p.display().to_string()),
            techne_text::Place::Remote(name) => Some(name.clone()),
        });
        /// Return the retention policy of TEXT: `journal`, `none`, or #f if unbacked.
        "(document-retention text)" => |t: TextArg| t.0.document().and_then(|d| match d.borrow().retention() {
            Some(techne_text::Retention::Journal) => Some(Value::symbol("journal")),
            Some(techne_text::Retention::None) => Some(Value::symbol("none")),
            None => None,
        });
        /// Return the BLAKE3 hash of TEXT's stored bytes on disk as a bytevector, or #f.
        "(document-disk-hash text)" => |t: TextArg| t.0.document().and_then(|d| d.borrow().disk_hash().map(|h| Bytes(h.to_vec())));
        /// Return #t if RAW-BYTES (bytevector or #f for absent) matches TEXT's stored disk hash.
        "(%document-stored-matches? text raw-bytes)" => |t: TextArg, raw_bytes: Option<Bytes>| t.0.document().is_some_and(|d| d.borrow().stored_matches(raw_bytes.as_ref().map(|b| b.0.as_slice())));
        /// Return #t if TEXT is a codec-decoded document whose raw I/O paths are locked.
        "(document-decoded? text)" => |t: TextArg| t.0.document().is_some_and(|d| d.borrow().is_decoded());
        /// Return TEXT's location generation, incremented each time the document relocates.
        "(document-location-generation text)" => |t: TextArg| t.0.document().map_or(0i64, |d| d.borrow().location_generation() as i64);
    }
    techne_vm::procedures! { vm;
        /// Return the part of TEXT between the byte positions FROM and TO.
        "(document-substring text from to)" => |t: TextArg, from: usize, to: usize| -> Result<String, String> {
            let t = t.0.rope();
            let ok = |p: usize| p <= t.len_bytes() && t.char_to_byte(t.byte_to_char(p)) == p;
            if from > to || !ok(from) || !ok(to) {
                return Err(format!("document-substring: bad range {from} {to}"));
            }
            Ok(t.byte_slice(from..to).to_string())
        };
    }
    // Positions and changes as a language server counts them
    // (`lsp_text`): over the rope, without making the text one string.
    techne_vm::procedures! { vm;
        /// Return POSITION of TEXT as (line column), from 0 as LSP counts
        /// them: COLUMN in ENCODING's units, "utf-16" or "utf-8".
        "(document-lsp-position text position encoding)" => |t: TextArg, pos: usize, encoding: String| -> Vec<usize> {
            let (line, column) = lsp_text::position(&t.0.rope(), pos, lsp_text::Encoding::named(Some(&encoding)));
            vec![line, column]
        };
        /// Return the positions of DOCUMENT as of REVISION at POINTS, each
        /// (line column) as `document-lsp-position` counts them in ENCODING.
        /// A column past its line's end is the end, one inside a character
        /// before it. Return #f when that revision is no longer in the
        /// history. What a server says it says of the text it was sent:
        /// read against that text, then mapped through the edits since.
        "(document-lsp-offsets document revision encoding points)" => |d: Doc, revision: i64, encoding: String, points: Vec<Vec<usize>>| -> Result<Option<Vec<usize>>, String> {
            let encoding = lsp_text::Encoding::named(Some(&encoding));
            let d = d.0.borrow();
            let text = if revision as Revision == d.revision() { d.text().clone() } else {
                match d.text_at(revision as Revision) {
                    Some(text) => text,
                    None => return Ok(None),
                }
            };
            points
                .into_iter()
                .map(|p| match p[..] {
                    [line, column] => Ok(lsp_text::offset(&text, line, column, encoding)),
                    _ => Err("document-lsp-offsets: a point is (line column)".to_string()),
                })
                .collect::<Result<_, _>>()
                .map(Some)
        };
        /// Return the changes that took DOCUMENT from REVISION to now, as a
        /// language server applies them: each (start-line start-column
        /// end-line end-column text), its range in the text the ones before
        /// it left, columns in ENCODING. Return #f when that revision is no
        /// longer in the history.
        "(document-lsp-changes document revision encoding)" => |d: Doc, revision: i64, encoding: String| -> Option<Vec<Vec<Datum>>> {
            let encoding = lsp_text::Encoding::named(Some(&encoding));
            let d = d.0.borrow();
            let before = d.text_at(revision as Revision)?;
            let changes = crate::edits::since(&d, revision as Revision)?;
            Some(
                lsp_text::changes(before, &changes, encoding)
                    .into_iter()
                    .map(|c| {
                        vec![Datum::Int(c.start.0), Datum::Int(c.start.1), Datum::Int(c.end.0), Datum::Int(c.end.1), Datum::Str(c.text)]
                    })
                    .collect(),
            )
        };
    }
    // Waiting for a document to change, woken by the change itself.
    vm.register_async("document-await-change", 2, |vm: &mut Vm, args: techne_vm::api::Args<'_>| {
        let watched = args.get::<Doc>(vm, 0).and_then(|d| Ok((Rc::downgrade(&d.0), args.get::<i64>(vm, 1)?)));
        async move {
            let (doc, revision) = watched.map_err(|e| e.msg.clone())?;
            Ok::<_, String>(
                std::future::poll_fn(move |cx| {
                    let Some(d) = doc.upgrade() else { return std::task::Poll::Ready(None) };
                    let mut d = d.borrow_mut();
                    if d.revision() as i64 != revision {
                        return std::task::Poll::Ready(Some(d.revision() as i64));
                    }
                    d.wake_on_change(cx.waker());
                    std::task::Poll::Pending
                })
                .await,
            )
        }
    });
    techne_vm::document! { vm;
        /// Wait until DOCUMENT is past REVISION; return its revision then.
        /// Return #f once the document is gone. The waiting is the calling
        /// task's, woken by the edit: following a document costs nothing
        /// while it holds still.
        "(document-await-change document revision)";
    }
    // Where `pos` of the text at `revision` is now; #f when that revision
    // is no longer in the history.
    techne_vm::procedures! { vm;
        /// Return where POSITION of TEXT as of REVISION is now.
        /// Return #f when that revision is no longer in the history.
        "(document-map-position text position revision)" => |t: TextArg, pos: usize, revision: i64| {
            t.0.map_pos(pos, Assoc::Before, revision as Revision).map(|(p, _)| p)
        };
    }
    // Matching the minibuffer's candidates (`matcher`).
    techne_vm::procedures! { vm;
        /// Return a matcher of the strings TEXTS, for the minibuffer.
        /// Entries are numbered from 0, in the order of TEXTS.
        "(make-matcher texts)" => |texts: Vec<String>| Foreign::new(RefCell::new(matcher::Matcher::new(texts)));
        /// Return a matcher of the non-empty lines of TEXT.
        /// `matcher-line` gives each entry's start and line number.
        "(lines-matcher text)" => |t: TextArg| Foreign::new(RefCell::new(matcher::Matcher::of_lines(&t.0.rope())));
        /// Return a matcher of the non-empty lines of each of TEXTS, in
        /// order. `matcher-line` gives each entry's start and line number in
        /// its text, and the index of its text in TEXTS.
        "(texts-lines-matcher texts)" => |ts: Vec<TextArg>| {
            let ropes: Vec<_> = ts.iter().map(|t| t.0.rope()).collect();
            Foreign::new(RefCell::new(matcher::Matcher::of_lines_of(ropes.iter().map(|r| &**r))))
        };
        /// Match PATTERN against MATCHER's entries; return how many match.
        /// Each word of PATTERN must occur, without case unless it has an
        /// upper-case letter.
        "(matcher-filter! matcher pattern)" => |m: Mat, pattern: String| m.0.borrow_mut().filter(&pattern);
        /// Match parsed Orderless PARTS against MATCHER's entries; return
        /// how many match. Each part is `(kind text fold?)` with KIND
        /// `"literal"`, `"flex"`, `"literal-or-regexp"`, or `"regexp"`.
        #[vm]
        "(matcher-filter-parts! matcher parts)" => |vm: &mut Vm, m: Mat, parts: techne_vm::api::Value| -> Result<usize, Error> {
            let techne_vm::data::Data::List(items) = vm.to_data(&parts, 64 << 20)? else {
                return Err(Error::new("matcher-filter-parts!: parts must be a list"));
            };
            let parsed = matcher::parse_filter_parts(&items, true).map_err(Error::new)?;
            Ok(m.0.borrow_mut().filter_parts(&parsed))
        };
        /// Return a matcher of MATCHER's entries that filters on its own.
        "(matcher-copy matcher)" => |m: Mat| Foreign::new(RefCell::new(m.0.borrow().copy()));
        /// Return the number of entries of MATCHER.
        "(matcher-size matcher)" => |m: Mat| m.0.borrow().len();
        /// Return the entry that match K of MATCHER's last pattern is.
        /// K counts the matches from 0, in the entries' order.
        "(matcher-match matcher k)" => |m: Mat, k: usize| -> Result<usize, String> {
            m.0.borrow().matches().get(k).map(|&e| e as usize).ok_or_else(|| format!("no match {k}"))
        };
        /// Return the first entry of MATCHER whose text is TEXT, or #f.
        "(matcher-find matcher text)" => |m: Mat, text: String| m.0.borrow().find(&text);
        /// Return the text of ENTRY of MATCHER.
        "(matcher-text matcher entry)" => |m: Mat, e: usize| -> Result<String, String> {
            m.0.borrow().text(e).map(str::to_string).ok_or_else(|| format!("no entry {e}"))
        };
        /// Return the start and line number of ENTRY of MATCHER.
        /// MATCHER is a lines matcher; the result is a list (start number
        /// text), numbers counting from 1, TEXT the index of its text.
        "(matcher-line matcher entry)" => |m: Mat, e: usize| -> Result<Vec<usize>, String> {
            m.0.borrow().line(e).map(|(start, n, text)| vec![start, n, text]).ok_or_else(|| format!("no line entry {e}"))
        };
    }
    // Every line: (start text number), the text without its line break.
    techne_vm::procedures! { vm;
        /// Return COUNT lines of TEXT from the line POSITION is on, each
        /// (start line number), as `document-lines` gives them: fewer at
        /// the end of the text. What a parser reading on from a place needs,
        /// without every line.
        "(document-lines-from text position count)" => |t: TextArg, pos: usize, count: usize| {
            let t = t.0.rope();
            let first = t.byte_to_line(pos.min(t.len_bytes()));
            (first..t.len_lines().min(first.saturating_add(count)))
                .map(|i| {
                    let line = t.line(i).to_string();
                    let text = line.strip_suffix('\n').unwrap_or(&line);
                    (t.line_to_byte(i), text.strip_suffix('\r').unwrap_or(text).to_string(), i + 1)
                })
                .filter(|(start, text, _)| !(text.is_empty() && *start == t.len_bytes() && *start > 0))
                .map(|(start, text, n)| vec![Datum::Int(start), Datum::Str(text), Datum::Int(n)])
                .collect::<Vec<_>>()
        };
        /// Return every line of TEXT as (start line number).
        /// LINE is without its line break; numbers count from 1.
        "(document-lines text)" => |t: TextArg| {
            let t = t.0.rope();
            (0..t.len_lines())
                .map(|i| {
                    let line = t.line(i).to_string();
                    let text = line.strip_suffix('\n').unwrap_or(&line);
                    (t.line_to_byte(i), text.strip_suffix('\r').unwrap_or(text).to_string(), i + 1)
                })
                .filter(|(start, text, _)| !(text.is_empty() && *start == t.len_bytes() && *start > 0))
                .map(|(start, text, n)| vec![Datum::Int(start), Datum::Str(text), Datum::Int(n)])
                .collect::<Vec<_>>()
        };
    }
    let moved_documents = documents.clone();
    let pinned_documents = documents.clone();
    let discard_documents = documents.clone();
    let recover_documents = documents.clone();
    let private_documents = documents.clone();
    let decoded_documents = documents.clone();
    let remote_documents = documents.clone();
    let remote_decoded_documents = documents.clone();
    let remote_private_documents = documents.clone();
    let reload_current = current.clone();
    let reload_decoded_current = current.clone();
    let revert_current = current.clone();
    let save_current = current.clone();
    let save_encoded_current = current.clone();
    let overwrite_current = current.clone();
    let remote_current = current.clone();
    vm.requiring(techne_vm::vm::Capability::Files, |vm| {
        techne_vm::procedures! { vm;
            /// Prepare DOCUMENT to follow its file when it moves to PATH.
            /// PATH is the true name it will have (`file-truename`'s, which
            /// may not exist yet). The journal of its unsaved edits there is
            /// locked until `document-relocate!` or `relocation-cancel!`;
            /// it is an error if it cannot be, or holds unsaved edits.
            "(document-prepare-relocation document path)" => |d: Doc, path: String| -> Result<Foreign<RefCell<Option<techne_text::Relocation>>>, String> {
                let p = Path::new(&path);
                let doc = d.borrow();
                let journal = if doc.has_journal() {
                    runtime::journal_named(p).map_err(|e| format!("{path}: {e}"))?
                } else {
                    runtime::check_no_existing_journal(p, None)?;
                    PathBuf::new()
                };
                doc.prepare_relocation(p, &journal).map(|r| Foreign::new(RefCell::new(Some(r)))).map_err(|e| format!("{path}: {e}"))
            };
            /// Give up RELOCATION, unlocking the journal it prepared.
            "(relocation-cancel! relocation)" => |r: Foreign<RefCell<Option<techne_text::Relocation>>>| { r.borrow_mut().take(); };
            /// Make DOCUMENT follow its file, moved as RELOCATION prepared.
            /// Saving writes there from now on. Return #f, or what kept its
            /// journal where it was, which it is written in still.
            "(document-relocate! document relocation)" => move |d: Doc, r: Foreign<RefCell<Option<techne_text::Relocation>>>| -> Result<Option<String>, String> {
                if r.borrow().as_ref().is_some_and(|r| r.document() != d.borrow().id()) {
                    return Err("document-relocate!: the relocation was prepared for another document".into());
                }
                let r = r.borrow_mut().take().ok_or("document-relocate!: the relocation was used")?;
                let problem = d.borrow_mut().relocate(r).err().map(|e| e.to_string());
                let canonical = d.borrow().path().map(Path::to_path_buf);
                let mut documents = moved_documents.borrow_mut();
                documents.retain(|_, w| !w.upgrade().is_some_and(|o| Rc::ptr_eq(&o, &d.0)));
                if let Some(c) = canonical {
                    documents.insert(c, Rc::downgrade(&d.0));
                }
                Ok(problem)
            };
            /// Write DOCUMENT to its file, refusing an external change.
            #[vm]
            "(document-save! document)" => move |vm: &mut Vm, d: Doc| save_current.commit(vm, "document-save!", |op| {
                let written = d.borrow_mut().save();
                match written {
                    Ok(()) => {
                        saved(op, &d.borrow());
                        (Ok(()), true)
                    }
                    Err(e) => (Err(e.to_string()), false),
                }
            });
            /// Write DOCUMENT to its file even if it changed on disk.
            #[vm]
            "(document-save-overwriting! document)" => move |vm: &mut Vm, d: Doc| overwrite_current.commit(vm, "document-save-overwriting!", |op| {
                let written = d.borrow_mut().save_with(techne_text::SaveMode::Overwrite);
                match written {
                    Ok(()) => {
                        saved(op, &d.borrow());
                        (Ok(()), true)
                    }
                    Err(e) => (Err(e.to_string()), false),
                }
            });
            /// Write encoded BYTES for DOCUMENT at REVISION to its local file,
            /// refusing an external change unless OVERWRITE is true.
            /// If EXPECTED-LOC-GEN is an integer, refuse if DOCUMENT relocated since.
            #[vm]
            "(%document-save-encoded! document revision bytes overwrite expected-loc-gen)" => move |vm: &mut Vm, d: Doc, revision: i64, bytes: Bytes, overwrite: bool, expected_loc_gen: Option<i64>| save_encoded_current.commit(vm, "document-save-encoded!", |op| {
                if revision < 0 {
                    return (Err("document-save-encoded!: negative revision".into()), false);
                }
                if let Some(expected) = expected_loc_gen
                    && d.borrow().location_generation() as i64 != expected
                {
                    return (Err("document relocated while encoding; save again".into()), false);
                }
                let mode = if overwrite { techne_text::SaveMode::Overwrite } else { techne_text::SaveMode::IfUnchanged };
                let written = d.borrow_mut().save_encoded_at(mode, revision as Revision, &bytes.0);
                match written {
                    Ok(()) => {
                        saved(op, &d.borrow());
                        (Ok(()), true)
                    }
                    Err(e) => (Err(e.to_string()), false),
                }
            });
            /// Read DOCUMENT's file again if it changed on disk.
            /// It is an edit by "disk", refused while DOCUMENT has unsaved
            /// edits. Return #t if the text changed.
            #[vm]
            "(document-reload! document)" => move |vm: &mut Vm, d: Doc| reload_current.commit(vm, "document-reload!", |op| {
                let reloaded = d.borrow_mut().reload_in(&Arc::from("disk"), op.map(|o| o.id()));
                match reloaded {
                    Ok(changed) => {
                        if let Some(op) = op.filter(|_| changed) {
                            op.changed(&d.0, d.borrow().revision());
                        }
                        (Ok(changed), changed)
                    }
                    Err(e) => (Err(e.to_string()), false),
                }
            });
            /// Read DOCUMENT's file again, its unsaved edits replaced by
            /// the file's text as one edit by ACTOR, which undo takes back.
            /// Return #t if the text changed.
            #[vm]
            "(document-revert! document actor)" => move |vm: &mut Vm, d: Doc, actor: String| revert_current.commit(vm, "document-revert!", |op| {
                let reverted = d.borrow_mut().revert_in(&Arc::from(actor.as_str()), op.map(|o| o.id()));
                match reverted {
                    Ok(changed) => {
                        if let Some(op) = op.filter(|_| changed) {
                            op.changed(&d.0, d.borrow().revision());
                        }
                        (Ok(changed), changed)
                    }
                    Err(e) => (Err(e.to_string()), false),
                }
            });
            /// Snapshot DOCUMENT's state before reading and decoding its local file.
            "(%local-reload-prepare document)" => |d: Doc| -> Foreign<ReloadState> {
                let doc = d.borrow();
                Foreign::new(ReloadState {
                    document: doc.id(),
                    revision: doc.revision(),
                    disk_hash: doc.disk_hash(),
                    location_gen: doc.location_generation(),
                    generation: None,
                })
            };
            /// Finish reloading or reverting a local codec-backed DOCUMENT from
            /// STATE (from `%local-reload-prepare`), RAW-BYTES, and decoded TEXT.
            #[vm]
            "(%document-reload-decoded! document state raw-bytes text revert-as)" => move |vm: &mut Vm, d: Doc, state: Foreign<ReloadState>, raw_bytes: Option<Bytes>, text: String, revert_as: Option<String>| reload_decoded_current.commit(vm, "document-reload-decoded!", |op| {
                if state.0.document != d.borrow().id() || state.0.generation.is_some() {
                    return (Err("document-reload-decoded!: invalid reload state".into()), false);
                }
                if (d.borrow().revision(), d.borrow().disk_hash(), d.borrow().location_generation())
                    != (state.0.revision, state.0.disk_hash, state.0.location_gen)
                {
                    return (Err("the document changed while its file was read; read it again".into()), false);
                }
                let id = op.as_ref().map(|o| o.id());
                let raw = raw_bytes.as_ref().map(|b| b.0.as_slice());
                let res = match revert_as {
                    Some(actor) => d.borrow_mut().revert_decoded_in(&Arc::from(actor.as_str()), raw, text, id),
                    None => d.borrow_mut().reload_decoded_in(&Arc::from("disk"), raw, text, id),
                };
                match res {
                    Ok(changed) => {
                        if let Some(op) = op.filter(|_| changed) {
                            op.changed(&d.0, d.borrow().revision());
                        }
                        (Ok(changed), changed)
                    }
                    Err(e) => (Err(e.to_string()), false),
                }
            });
            /// Return the canonical UTF-8 file path of PATH (including a non-existent
            /// file's canonical parent), following symlinks.
            "(%canonical-file-path path)" => |path: String| -> Result<String, String> {
                techne_text::document::file_path(Path::new(&path))
                    .and_then(|p| {
                        p.into_os_string()
                            .into_string()
                            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "canonical path is not valid UTF-8"))
                    })
                    .map_err(|e| format!("{path}: {e}"))
            };
            /// Return the raw bytes of the pinned regular file at PATH, or #f.
            /// When MAX-BYTES is an integer, refuse files larger than MAX-BYTES.
            "(%read-file-bytes path max-bytes)" => |path: String, max_bytes: Option<i64>| -> Result<Option<Bytes>, String> {
                let p = Path::new(&path);
                let bytes = match max_bytes {
                    Some(n) if n < 0 => return Err("read-file-bytes: negative max-bytes".into()),
                    Some(n) => techne_text::document::read_disk_bytes_pinned_bounded(p, n as usize),
                    None => techne_text::document::read_disk_bytes_pinned(p),
                };
                bytes.map(|opt| opt.map(Bytes)).map_err(|e| format!("{path}: {e}"))
            };
            /// Return the file at PATH as a document, with its unsaved edits.
            /// The edits come from its journal in the state directory.
            "(open-file path)" => move |path: String| -> Result<Doc, String> {
                let p = Path::new(&path);
                open_shared(&documents, p, || runtime::journal_for(p).map_err(|e| format!("{path}: {e}"))).map(|(d, _)| Foreign(d))
            };
            /// Return the pinned canonical file at PATH as a journaled document.
            /// JOURNAL overrides the journal path; ALIAS migrates a legacy journal.
            "(%open-file-pinned path journal alias)" => move |path: String, journal: Option<String>, alias: Option<String>| -> Result<Doc, String> {
                let p = Path::new(&path);
                let alias_p = alias.as_deref().map(Path::new);
                open_shared_pinned(&pinned_documents, p, || match journal {
                    Some(jp) => Ok(PathBuf::from(jp)),
                    None => runtime::journal_for_pinned(p, alias_p).map_err(|e| format!("{path}: {e}")),
                })
                .map(|(d, _)| Foreign(d))
            };
            /// Take the conflict identity (journal-path digest has-base-text)
            /// recorded under lock by the most recent JournalMismatch, or #f.
            #[vm]
            "(%take-last-journal-conflict)" => |vm: &mut Vm| -> Result<Value, String> {
                match techne_text::document::take_last_journal_conflict() {
                    None => Ok(Value::FALSE),
                    Some(c) => {
                        let items: Vec<Value> = vec![
                            c.journal_path.display().to_string().into_value(vm).map_err(|e| e.to_string())?,
                            c.digest.into_value(vm).map_err(|e| e.to_string())?,
                            c.has_base_text.into_value(vm).map_err(|e| e.to_string())?,
                        ];
                        items.into_value(vm).map_err(|e| e.to_string())
                    }
                }
            };
            /// Open the pinned canonical file at PATH, discarding any stale journal.
            /// When EXPECTED-DIGEST is a string, verifies under lock that the
            /// journal bytes still match before discarding. Never migrates a
            /// legacy journal before digest verification.
            "(%open-file-discarding-journal path journal alias expected-digest)" => move |path: String, journal: Option<String>, alias: Option<String>, expected_digest: Option<String>| -> Result<Doc, String> {
                let p = Path::new(&path);
                let alias_p = alias.as_deref().map(Path::new);
                open_shared_pinned_discarding_journal(
                    &discard_documents,
                    p,
                    || match journal {
                        Some(jp) => {
                            if !jp.ends_with(".journal") {
                                return Err(format!("{jp}: not a journal file path"));
                            }
                            Ok(PathBuf::from(jp))
                        }
                        None => {
                            let primary = runtime::journal_path_ro(p).map_err(|e| format!("{path}: {e}"))?;
                            if primary.exists() {
                                Ok(primary)
                            } else if let Some(a) = alias_p.filter(|a| *a != p) {
                                let leg = runtime::journal_path_ro(a).map_err(|e| format!("{}: {e}", a.display()))?;
                                Ok(if leg.exists() { leg } else { primary })
                            } else {
                                Ok(primary)
                            }
                        }
                    },
                    expected_digest.as_deref(),
                )
                .map(Foreign)
            };
            /// Open the pinned canonical file at PATH, replaying its stale journal's
            /// stored base snapshot as unsaved edits by ACTOR on top of the disk file.
            /// When EXPECTED-DIGEST is a string, verifies under lock that the
            /// journal bytes still match before replacing. Never migrates a
            /// legacy journal before digest verification.
            "(%open-file-recovering-journal path journal alias actor expected-digest)" => move |path: String, journal: Option<String>, alias: Option<String>, actor: String, expected_digest: Option<String>| -> Result<Doc, String> {
                let p = Path::new(&path);
                let alias_p = alias.as_deref().map(Path::new);
                open_shared_pinned_recovering_journal(
                    &recover_documents,
                    p,
                    || match journal {
                        Some(jp) => {
                            if !jp.ends_with(".journal") {
                                return Err(format!("{jp}: not a journal file path"));
                            }
                            Ok(PathBuf::from(jp))
                        }
                        None => {
                            let primary = runtime::journal_path_ro(p).map_err(|e| format!("{path}: {e}"))?;
                            if primary.exists() {
                                Ok(primary)
                            } else if let Some(a) = alias_p.filter(|a| *a != p) {
                                let leg = runtime::journal_path_ro(a).map_err(|e| format!("{}: {e}", a.display()))?;
                                Ok(if leg.exists() { leg } else { primary })
                            } else {
                                Ok(primary)
                            }
                        }
                    },
                    &actor,
                    expected_digest.as_deref(),
                )
                .map(Foreign)
            };
            /// Inspect the journal for PATH without locking or modifying it.
            /// Returns a 10-element list (journal-path file-path timestamp tx-count
            /// has-base-text torn unreadable locked size matches-disk), or #f.
            #[vm]
            "(%journal-inspect path journal alias)" => |vm: &mut Vm, path: String, journal: Option<String>, alias: Option<String>| -> Result<Value, String> {
                let p = Path::new(&path);
                let jp = match journal {
                    Some(j) => PathBuf::from(j),
                    None => {
                        let primary = runtime::journal_path_ro(p).map_err(|e| format!("{path}: {e}"))?;
                        if primary.exists() {
                            primary
                        } else if let Some(a) = alias.as_deref().filter(|a| *a != path) {
                            let leg = runtime::journal_path_ro(Path::new(a)).map_err(|e| format!("{a}: {e}"))?;
                            if leg.exists() { leg } else { primary }
                        } else {
                            primary
                        }
                    }
                };
                match techne_text::journal::inspect(&jp).map_err(|e| format!("{path}: {e}"))? {
                    None => Ok(Value::FALSE),
                    Some(info) => {
                        let status = journal_disk_status(&info);
                        journal_info_to_value(vm, &info, status).map_err(|e| e.to_string())
                    }
                }
            };
            /// Replay the journal for PATH against its stored base snapshot and
            /// return the recovered text string, or #f if no base snapshot exists.
            "(%journal-recovered-text path journal alias)" => |path: String, journal: Option<String>, alias: Option<String>| -> Result<Option<String>, String> {
                let p = Path::new(&path);
                let jp = match journal {
                    Some(j) => PathBuf::from(j),
                    None => {
                        let primary = runtime::journal_path_ro(p).map_err(|e| format!("{path}: {e}"))?;
                        if primary.exists() {
                            primary
                        } else if let Some(a) = alias.as_deref().filter(|a| *a != path) {
                            let leg = runtime::journal_path_ro(Path::new(a)).map_err(|e| format!("{a}: {e}"))?;
                            if leg.exists() { leg } else { primary }
                        } else {
                            primary
                        }
                    }
                };
                Ok(Document::recover_journal_text(&jp)
                    .map_err(|e| format!("{path}: {e}"))?
                    .map(|r| r.recovered_text))
            };
            /// List all journal files in the state directory as a list of
            /// 10-element inspection lists.
            #[vm]
            "(%journal-list)" => |vm: &mut Vm| -> Result<Value, String> {
                let dir = runtime::journals_dir_ro().map_err(|e| e.to_string())?;
                let infos = techne_text::journal::list_dir(&dir).map_err(|e| e.to_string())?;
                let mut out = Vec::with_capacity(infos.len());
                for info in &infos {
                    let status = journal_disk_status(info);
                    out.push(journal_info_to_value(vm, info, status).map_err(|e| e.to_string())?);
                }
                out.into_value(vm).map_err(|e| e.to_string())
            };
            /// Delete an unlocked regular journal file inside the state journal
            /// directory (never following symlinks or deleting .lock files).
            "(%journal-delete journal-path)" => |journal_path: String| -> Result<bool, String> {
                let dir = runtime::journals_dir_ro().map_err(|e| e.to_string())?;
                let p = Path::new(&journal_path);
                if p.parent() != Some(dir.as_path()) {
                    return Err(format!("{journal_path}: not inside the edit journal directory"));
                }
                let leaf = p.file_name().ok_or_else(|| format!("{journal_path}: invalid journal name"))?;
                techne_text::journal::remove_in_dir(&dir, leaf, false).map_err(|e| format!("{journal_path}: {e}"))
            };
            /// Atomically prune all unlocked, readable, non-torn, empty journals
            /// in the state journal directory, verifying emptiness under lock.
            "(%journal-prune-empty)" => || -> Result<i64, String> {
                let dir = runtime::journals_dir_ro().map_err(|e| e.to_string())?;
                let entries = match std::fs::read_dir(&dir) {
                    Ok(e) => e,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(0),
                    Err(e) => return Err(e.to_string()),
                };
                let mut removed = 0i64;
                for entry in entries.flatten() {
                    let name = entry.file_name();
                    if name.to_str().is_some_and(|s| s.ends_with(".journal"))
                        && matches!(techne_text::journal::remove_in_dir(&dir, &name, true), Ok(true))
                    {
                        removed += 1;
                    }
                }
                Ok(removed)
            };
            /// Return the file at PATH as a Retention::None document with no journal.
            /// Optional ALIAS (a string or #f) is also checked for legacy journals.
            "(%open-file-without-journal path alias)" => move |path: String, alias: Option<String>| -> Result<Doc, String> {
                let p = Path::new(&path);
                let alias_p = alias.as_deref().map(Path::new);
                open_shared_without_journal(&private_documents, p, alias_p).map(Foreign)
            };
            /// Return a local document at PATH opened from RAW-BYTES and decoded TEXT.
            /// JOURNAL is #f for Retention::None, #t for the default state-dir journal,
            /// or a string giving an explicit journal path. Optional ALIAS (a string
            /// or #f) is also checked for legacy journals when JOURNAL is #f.
            #[vm]
            "(%open-file-decoded path raw-bytes text journal alias)" => move |vm: &mut Vm, path: String, raw_bytes: Option<Bytes>, text: String, journal: Value, alias: Option<String>| -> Result<Doc, String> {
                let p = Path::new(&path);
                let alias_p = alias.as_deref().map(Path::new);
                let explicit: Option<PathBuf> = if journal.is_false() {
                    None
                } else if let Ok(s) = vm.get::<String>(&journal) {
                    Some(PathBuf::from(s))
                } else {
                    None
                };
                let journal_fn: Option<Box<dyn FnOnce() -> Result<PathBuf, String>>> = if journal.is_false() {
                    None
                } else if let Some(override_path) = explicit {
                    Some(Box::new(move || Ok(override_path)))
                } else {
                    let path_owned = path.clone();
                    let alias_owned = alias.clone();
                    Some(Box::new(move || {
                        runtime::journal_for_pinned(Path::new(&path_owned), alias_owned.as_deref().map(Path::new))
                            .map_err(|e| format!("{path_owned}: {e}"))
                    }))
                };
                let (doc, recovery) = open_shared_decoded(
                    &decoded_documents,
                    p,
                    alias_p,
                    raw_bytes.as_ref().map(|b| b.0.as_slice()),
                    text,
                    journal_fn,
                )?;
                if let Some(rec) = recovery {
                    *last_recovery.borrow_mut() = Some((doc.borrow().id(), rec));
                }
                Ok(Foreign(doc))
            };
        }
    });
    // Files on other machines (doc/remote.md): read and written through
    // their node, which Lisp gives with the path there.
    vm.requiring(techne_vm::vm::Capability::Files, |vm| {
        let saving = remote_save::Saves::default();
        let open_saving = saving.clone();
        let prepare_open_saving = saving.clone();
        let finish_open_saving = saving.clone();
        let finish_private_saving = saving.clone();
        let save_encoded_saving = saving.clone();
        let prepare_reload_saving = saving.clone();
        let finish_reload_saving = saving.clone();
        let reload_remote_decoded_current = remote_current.clone();
        let save_remote_encoded_current = remote_current.clone();
        techne_vm::procedures! { vm;
            /// Settle pending remote saves for NAME and return its generation.
            "(%remote-open-prepare name)" => move |name: String| -> Result<i64, String> {
                prepare_open_saving.settle_location(&name)?;
                Ok(prepare_open_saving.generation_location(&name) as i64)
            };
            /// Finish opening a remote document NAME from GENERATION, RAW-BYTES,
            /// and decoded TEXT. When JOURNAL is #f, uses Retention::None.
            "(%open-remote-file-decoded name generation raw-bytes text journal)" => move |name: String, generation: i64, raw_bytes: Option<Bytes>, text: String, journal: bool| -> Result<Doc, String> {
                if generation < 0 {
                    return Err("open-remote-file-decoded: negative generation".into());
                }
                let key = PathBuf::from(&name);
                finish_open_saving
                    .finish_open_decoded(
                        &remote_decoded_documents,
                        &name,
                        generation as u64,
                        raw_bytes.as_ref().map(|b| b.0.as_slice()),
                        text,
                        journal.then_some(|| runtime::journal_named(&key).map_err(|e| format!("{name}: {e}"))),
                    )
                    .map(Foreign)
            };
            /// Finish opening a remote document NAME with Retention::None (no
            /// codec, no journal) from GENERATION and RAW-BYTES.
            "(%open-remote-file-without-journal name generation raw-bytes)" => move |name: String, generation: i64, raw_bytes: Option<Bytes>| -> Result<Doc, String> {
                if generation < 0 {
                    return Err("open-remote-file-without-journal: negative generation".into());
                }
                finish_private_saving
                    .finish_open_without_journal(
                        &remote_private_documents,
                        &name,
                        generation as u64,
                        raw_bytes.map(|b| b.0),
                    )
                    .map(Foreign)
            };
            /// Settle pending remote saves for DOCUMENT and snapshot its reload state.
            "(%remote-reload-prepare document)" => move |d: Doc| -> Result<Foreign<ReloadState>, String> {
                prepare_reload_saving.settle(&d.0)?;
                let generation = prepare_reload_saving.generation(&d.0)?;
                let doc = d.borrow();
                Ok(Foreign::new(ReloadState {
                    document: doc.id(),
                    revision: doc.revision(),
                    disk_hash: doc.disk_hash(),
                    location_gen: doc.location_generation(),
                    generation: Some(generation),
                }))
            };
            /// Finish reloading or reverting a remote codec-backed DOCUMENT from
            /// STATE (from `%remote-reload-prepare`), RAW-BYTES, and decoded TEXT.
            #[vm]
            "(%document-reload-remote-decoded! document state raw-bytes text revert-as)" => move |vm: &mut Vm, d: Doc, state: Foreign<ReloadState>, raw_bytes: Option<Bytes>, text: String, revert_as: Option<String>| reload_remote_decoded_current.commit(vm, "document-reload-remote-decoded!", |op| {
                let Some(generation) = state.0.generation else {
                    return (Err("document-reload-remote-decoded!: invalid reload state".into()), false);
                };
                if state.0.document != d.borrow().id() {
                    return (Err("document-reload-remote-decoded!: state is for another document".into()), false);
                }
                if let Err(e) = finish_reload_saving.settle(&d.0) {
                    return (Err(e), false);
                }
                let cur_gen = match finish_reload_saving.generation(&d.0) {
                    Ok(g) => g,
                    Err(e) => return (Err(e), false),
                };
                if (d.borrow().revision(), d.borrow().disk_hash(), d.borrow().location_generation(), cur_gen)
                    != (state.0.revision, state.0.disk_hash, state.0.location_gen, generation)
                {
                    return (Err("the document changed while its file was read; read it again".into()), false);
                }
                let id = op.as_ref().map(|o| o.id());
                let raw = raw_bytes.as_ref().map(|b| b.0.as_slice());
                let res = match revert_as {
                    Some(actor) => d.borrow_mut().revert_decoded_in(&Arc::from(actor.as_str()), raw, text, id),
                    None => d.borrow_mut().reload_decoded_in(&Arc::from("disk"), raw, text, id),
                };
                match res {
                    Ok(changed) => {
                        if let Some(op) = op.filter(|_| changed) {
                            op.changed(&d.0, d.borrow().revision());
                        }
                        (Ok(changed), changed)
                    }
                    Err(e) => (Err(e.to_string()), false),
                }
            });
        }
        vm.register_async("%open-remote-file", 3, move |vm: &mut Vm, args: techne_vm::api::Args<'_>| {
            let documents = remote_documents.clone();
            let saving = open_saving.clone();
            let request = (|| {
                let node: Foreign<techne_node::NodeRef> = args.get(vm, 0)?;
                let path: String = args.get(vm, 1)?;
                let name: String = args.get(vm, 2)?;
                Ok::<_, Error>((node, path, name))
            })();
            async move {
                let (node, path, name) = request.map_err(|e| e.into_inner().msg)?;
                let key = PathBuf::from(&name);
                saving
                    .open(
                        &documents,
                        &name,
                        move || {
                            let read = node.0.0.read_file_pinned(path.into_bytes());
                            async move { read.await.map(|file| file.map(|(bytes, _)| bytes)) }
                        },
                        || runtime::journal_named(&key).map_err(|e| format!("{name}: {e}")),
                    )
                    .await
                    .map(Foreign)
            }
        });
        let reload_saving = saving.clone();
        let reload_remote_current = remote_current.clone();
        let save_remote_current = remote_current.clone();
        vm.register_async("%document-save-remote!", 4, move |vm: &mut Vm, args: techne_vm::api::Args<'_>| {
            let saving = saving.clone();
            // Refused while its operation ends; a write made counts as its.
            let op = save_remote_current.committing(vm, "document-save-remote!");
            let request = (|| {
                let op = op.map_err(Error::new)?;
                let d: Doc = args.get(vm, 0)?;
                let node: Foreign<techne_node::NodeRef> = args.get(vm, 1)?;
                let path: String = args.get(vm, 2)?;
                let overwrite: bool = args.get(vm, 3)?;
                let private = !d.borrow().has_journal();
                let name = path.clone();
                saving
                    .start(&d.0, move |save| {
                        let expect = match (overwrite, save.base) {
                            (true, _) => techne_node::protocol::Expect::Any,
                            (false, None) => techne_node::protocol::Expect::Absent,
                            (false, Some(h)) => techne_node::protocol::Expect::Hash(h),
                        };
                        node.0.0.write_file_tracked_pinned(path.into_bytes(), save.bytes.clone(), expect, private)
                    })
                    .map_err(Error::new)
                    .map(|saved| (op, name, saved))
            })();
            async move {
                let (op, d_name, saved) = request.map_err(|e| e.into_inner().msg)?;
                let done = saved.await;
                if let Some(op) = op
                    && done.is_ok()
                {
                    op.saved(&d_name);
                }
                done
            }
        });
        vm.register_async("%document-save-remote-encoded!", 7, move |vm: &mut Vm, args: techne_vm::api::Args<'_>| {
            let saving = save_encoded_saving.clone();
            let op = save_remote_encoded_current.committing(vm, "document-save-remote-encoded!");
            let request = (|| {
                let op = op.map_err(Error::new)?;
                let d: Doc = args.get(vm, 0)?;
                let node: Foreign<techne_node::NodeRef> = args.get(vm, 1)?;
                let path: String = args.get(vm, 2)?;
                let revision: i64 = args.get(vm, 3)?;
                let bytes: Bytes = args.get(vm, 4)?;
                let overwrite: bool = args.get(vm, 5)?;
                let expected_loc_gen: Option<i64> = args.get(vm, 6)?;
                if revision < 0 {
                    return Err(Error::new("document-save-remote-encoded!: negative revision"));
                }
                if let Some(expected) = expected_loc_gen
                    && d.borrow().location_generation() as i64 != expected
                {
                    return Err(Error::new("document relocated while encoding; save again"));
                }
                let private = !d.borrow().has_journal();
                let name = path.clone();
                saving
                    .start_encoded(&d.0, revision as Revision, bytes.0, move |save| {
                        let expect = match (overwrite, save.base) {
                            (true, _) => techne_node::protocol::Expect::Any,
                            (false, None) => techne_node::protocol::Expect::Absent,
                            (false, Some(h)) => techne_node::protocol::Expect::Hash(h),
                        };
                        node.0.0.write_file_tracked_pinned(path.into_bytes(), save.bytes.clone(), expect, private)
                    })
                    .map_err(Error::new)
                    .map(|saved| (op, name, saved))
            })();
            async move {
                let (op, d_name, saved) = request.map_err(|e| e.into_inner().msg)?;
                let done = saved.await;
                if let Some(op) = op
                    && done.is_ok()
                {
                    op.saved(&d_name);
                }
                done
            }
        });
        vm.register_async("%document-reload-remote!", 4, move |vm: &mut Vm, args: techne_vm::api::Args<'_>| {
            let saving = reload_saving.clone();
            // The operation the file is read in, which the change is made in.
            let op = reload_remote_current.committing(vm, "document-reload-remote!");
            let request = (|| {
                let op = op.map_err(Error::new)?;
                let d: Doc = args.get(vm, 0)?;
                let node: Foreign<techne_node::NodeRef> = args.get(vm, 1)?;
                let path: String = args.get(vm, 2)?;
                let revert_as: Option<String> = args.get(vm, 3)?;
                saving.settle(&d.0).map_err(Error::new)?;
                // What the document was when the file was asked for.
                let before = (
                    d.borrow().revision(),
                    d.borrow().disk_hash(),
                    d.borrow().location_generation(),
                    saving.generation(&d.0).map_err(Error::new)?,
                );
                Ok::<_, Error>((op, d, before, revert_as, node.0.0.read_file_pinned(path.into_bytes())))
            })();
            async move {
                let (op, d, before, revert_as, read) = request.map_err(|e| e.into_inner().msg)?;
                let bytes = read.await?.map(|(bytes, _)| bytes);
                saving.settle(&d.0)?;
                let now = (
                    d.borrow().revision(),
                    d.borrow().disk_hash(),
                    d.borrow().location_generation(),
                    saving.generation(&d.0)?,
                );
                if now != before {
                    return Err("the document changed while its file was read; read it again".to_string());
                }
                // Ended while the file was read: made in none.
                let op = op.filter(|o| !o.ended());
                if let Some(op) = &op {
                    op.check_open("document-reload-remote!")?;
                }
                let id = op.as_ref().map(|o| o.id());
                let changed = match revert_as {
                    Some(actor) => d.borrow_mut().revert_bytes_in(&Arc::from(actor.as_str()), bytes, id),
                    None => d.borrow_mut().reload_bytes_in(&Arc::from("disk"), bytes, id),
                }
                .map_err(|e| e.to_string())?;
                if let Some(op) = op
                    && changed
                {
                    op.changed(&d.0, d.borrow().revision());
                }
                Ok(changed)
            }
        });
        techne_vm::document! { vm;
            /// Return the document of the file at PATH on NODE, called NAME.
            /// NAME is its location; it is opened once, with its journal.
            "(%open-remote-file node path name)";
            /// Write the remote DOCUMENT to PATH on NODE, refusing an external
            /// change unless OVERWRITE.
            "(%document-save-remote! document node path overwrite)";
            /// Write encoded BYTES for remote DOCUMENT at REVISION to PATH on
            /// NODE, refusing an external change unless OVERWRITE.
            /// If EXPECTED-LOC-GEN is an integer, refuse if DOCUMENT relocated since.
            "(%document-save-remote-encoded! document node path revision bytes overwrite expected-loc-gen)";
            /// Read the remote DOCUMENT's file at PATH on NODE again. With
            /// REVERT-AS, an actor, its unsaved edits are replaced by the
            /// file's text as that actor's edit; else it is refused while
            /// it has any.
            "(%document-reload-remote! document node path revert-as)";
        }
    });
    // The spans (start end) of the text's top-level data, as the VM's
    // reader finds them; up to a malformed datum.
    techne_vm::procedures! { vm;
        /// Return the spans (start end) of the top-level data of TEXT.
        /// They are read as the VM reads them, up to a malformed datum.
        "(document-forms text)" => |t: TextArg| {
            syntax(&t.0).iter().map(|f| vec![f.span.0 as usize, f.span.1 as usize]).collect::<Vec<_>>()
        };
    }
    // The span (start end) of the datum that ends last before a position,
    // in the innermost list around it, as Emacs's eval-last-sexp takes it.
    techne_vm::procedures! { vm;
        /// Return the span (start end) of the datum before POSITION in TEXT.
        /// It is the last datum ending before POSITION in the innermost list
        /// around it, as Emacs's `eval-last-sexp` takes it; #f if none.
        "(document-datum-before text position)" => |t: TextArg, pos: usize| -> Option<Vec<usize>> {
            use techne_vm::reader::{Syntax, SyntaxKind};
            fn before(items: &[&Syntax], pos: u32) -> Option<(u32, u32)> {
                match items.iter().find(|s| s.span.0 < pos && pos < s.span.1) {
                    Some(s) => match &s.kind {
                        SyntaxKind::List(items, tail) => before(&items.iter().chain(tail.as_deref()).collect::<Vec<_>>(), pos),
                        SyntaxKind::Vector(items) | SyntaxKind::Dict(items) | SyntaxKind::Set(items) => before(&items.iter().collect::<Vec<_>>(), pos),
                        SyntaxKind::Labeled(_, inner) => before(&[inner], pos),
                        SyntaxKind::Atom(_) => None,
                    },
                    None => items.iter().rev().find(|s| s.span.1 <= pos).map(|s| s.span),
                }
            }
            let forms = syntax(&t.0);
            before(&forms.iter().collect::<Vec<_>>(), pos as u32).map(|(a, b)| vec![a as usize, b as usize])
        };
    }
    // Lisp indentation (`lisp_indent`): the specs of the heads indenting a
    // body, and the edits indenting lines.
    techne_vm::procedures! { vm;
        /// Return a table of how forms indent, holding Scheme's own.
        /// See `indent-spec-set!`.
        "(make-indent-specs)" => || Foreign::new(RefCell::new(lisp_indent::default_specs()));
        /// Make the form named NAME, a string, have N distinguished
        /// arguments in SPECS: they indent by 4, its body by 2. With N #f,
        /// it is a call again (but names starting with \"def\" have a body).
        "(indent-spec-set! specs name n)" => |specs: Specs, name: String, n: Option<usize>| {
            let mut specs = specs.borrow_mut();
            match n {
                Some(n) => specs.insert(name, n),
                None => specs.remove(&name),
            };
        };
        /// Return the span (start end) of the top-level form around POSITION
        /// in TEXT, or the last before it: from the line opening a list in
        /// its first column to where it closes, the text's end if it does
        /// not. #f if there is none.
        "(lisp-form-around text position)" => |t: TextArg, pos: usize| {
            lisp_indent::form_around(&t.0.rope(), pos).map(|r| vec![r.start, r.end])
        };
        /// Return the edits (from to text) indenting the lines starting at
        /// STARTS, sorted, in TEXT as Lisp: each replaces a line's leading
        /// blanks. Lines right already, and in strings, are left.
        "(lisp-indent-edits text starts specs)" => |t: TextArg, starts: Vec<usize>, specs: Specs| -> Result<Vec<Vec<Datum>>, String> {
            let rope = t.0.rope();
            if let Some(p) = starts.iter().find(|&&p| !char_boundary(&rope, p)) {
                return Err(format!("position {p} is not a character's start in the text"));
            }
            Ok(lisp_indent::edits(&rope, &starts, &specs.borrow())
                .into_iter()
                .map(|(from, to, text)| vec![Datum::Int(from), Datum::Int(to), Datum::Str(text)])
                .collect::<Vec<_>>())
        };
    }
    // Panics, as a native with a bug would: the world is retired and the
    // runtime ends (for testing that a frontend recovers: the restarted
    // runtime replays the journal).
    techne_vm::procedures! { vm;
        "(%crash-runtime)" => || -> i64 { panic!("%crash-runtime") };
    }
    // Returns once the file at `path` exists, as a native stuck in a system
    // call: no kill reaches it (for testing that the host replaces such a
    // runtime, and ignores it once it goes on).
    techne_vm::procedures! { vm;
        "(%hang-runtime path)" => |path: String| -> i64 {
            while !std::path::Path::new(&path).exists() {
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            0
        };
    }

    // Motions: (motion text position ...) -> position. A position is a
    // character's boundary: inside one, a motion would panic.
    let at = |t: &Text, pos: usize| -> Result<(), String> {
        let len = t.len();
        let rope = t.rope();
        if pos > len {
            Err(format!("position {pos} past the end ({len})"))
        } else if rope.char_to_byte(rope.byte_to_char(pos)) != pos {
            Err(format!("position {pos} is inside a character"))
        } else {
            Ok(())
        }
    };
    macro_rules! motion {
        ($name:literal, |$t:ident, $p:ident $(, $a:ident: $ty:ty)*| $body:expr) => {
            vm.register_fn($name, move |t: TextArg, $p: usize $(, $a: $ty)*| -> Result<_, String> {
                at(&t.0, $p)?;
                let rope = t.0.rope();
                let $t = &*rope;
                Ok($body)
            });
        };
    }
    motion!("next-grapheme", |t, p| motion::next_grapheme(t, p));
    motion!("prev-grapheme", |t, p| motion::prev_grapheme(t, p));
    motion!("word-end", |t, p, style: String| motion::word_end(t, p, words(&style)?));
    motion!("next-word-start", |t, p, style: String| motion::next_word_start(t, p, words(&style)?));
    motion!("word-start", |t, p, style: String| motion::word_start(t, p, words(&style)?));
    motion!("word-object", |t, p, style: String, around: bool| span(motion::word_object(t, p, words(&style)?, around)));
    motion!("line-start", |t, p| motion::line_start(t, p));
    motion!("line-end", |t, p| motion::line_end(t, p));
    motion!("line-span", |t, p| span(motion::line_span(t, p)));
    motion!("column", |t, p| motion::column(t, p));
    motion!("line-number", |t, p| t.byte_to_line(p) + 1);
    motion!("line-down", |t, p, count: i64, goal: usize| motion::line_down(t, p, count as isize, goal));
    motion!("search-text", |t, p, needle: String, forward: bool, fold: bool| motion::search(t, p, &needle, forward, fold).map(span));
    // The start of the character a byte is in: a position for the motions,
    // from a byte count.
    techne_vm::procedures! { vm;
        /// Return the start of the character byte POSITION of TEXT is in.
        /// That is POSITION itself when a character starts there.
        "(char-start text position)" => |t: TextArg, pos: usize| -> Result<usize, String> {
            let rope = t.0.rope();
            if pos > rope.len_bytes() {
                return Err(format!("position {pos} past the end ({})", rope.len_bytes()));
            }
            Ok(rope.char_to_byte(rope.byte_to_char(pos)))
        };
    }
    techne_vm::document! { vm;
        /// Return the position after the grapheme at POSITION in TEXT.
        "(next-grapheme text position)";
        /// Return the position of the grapheme before POSITION in TEXT.
        "(prev-grapheme text position)";
        /// Return the end of the word at or after POSITION in TEXT.
        /// STYLE, "emacs" or "vim", says what a word is.
        "(word-end text position style)";
        /// Return the start of the word after POSITION in TEXT.
        /// STYLE, "emacs" or "vim", says what a word is.
        "(next-word-start text position style)";
        /// Return the start of the word at or before POSITION in TEXT.
        /// STYLE, "emacs" or "vim", says what a word is.
        "(word-start text position style)";
        /// Return the span (start end) of the word at POSITION in TEXT.
        /// STYLE, "emacs" or "vim", says what a word is; with AROUND, the
        /// space after it is included, as Vim's aw.
        "(word-object text position style around)";
        /// Return the start of the line of POSITION in TEXT.
        "(line-start text position)";
        /// Return the end of the line of POSITION in TEXT, before its break.
        "(line-end text position)";
        /// Return the span (start end) of the line of POSITION in TEXT.
        /// It includes the line break.
        "(line-span text position)";
        /// Return the column of POSITION in TEXT, in graphemes from 0.
        "(column text position)";
        /// Return the line of POSITION in TEXT, counting from 1.
        "(line-number text position)";
        /// Return the position COUNT lines below POSITION in TEXT.
        /// A negative COUNT goes up; the position is at the column GOAL, or the
        /// line's end if it is shorter.
        "(line-down text position count goal)";
        /// Return the span (start end) of the next NEEDLE from POSITION, or #f.
        /// It searches TEXT forward or, with FORWARD #f, backward; with FOLD,
        /// letters match whatever their case.
        "(search-text text position needle forward fold)";
    }
    // Regular expressions (SRFI 115's regexps) over the rope.
    let stop = vm.interrupt_handle();
    vm.register_fn("search-text-regexp", move |t: TextArg, pos: usize, re: Foreign<Regexp>, forward: bool| {
        at(&t.0, pos)?;
        let rope = t.0.rope();
        let found = regexp_search::search(&rope, &re, pos, forward, stop.flag());
        stopped(&stop, found).map(|m| m.map(span))
    });
    let stop = vm.interrupt_handle();
    vm.register_fn("search-text-regexp-all", move |t: TextArg, re: Foreign<Regexp>, from: usize, to: usize| {
        let rope = t.0.rope();
        let found = regexp_search::search_all(&rope, &re, from.min(rope.len_bytes()), to.min(rope.len_bytes()), stop.flag());
        stopped(&stop, found).map(|ms| ms.into_iter().map(span).collect::<Vec<_>>())
    });
    let stop = vm.interrupt_handle();
    vm.register_fn("string-search-regexp", move |text: String, re: Foreign<Regexp>| {
        let found = regexp_search::search(&Rope::from_str(&text), &re, 0, true, stop.flag());
        stopped(&stop, found).map(|m| m.map(span))
    });
    techne_vm::document! { vm;
        /// Return the span (start end) of REGEXP's first match in STRING, or #f.
        /// The span is in bytes.
        "(string-search-regexp string regexp)";
        /// Return the span (start end) of the next REGEXP from POSITION, or #f.
        /// It searches TEXT forward or, with FORWARD #f, backward: then the
        /// match is the last before POSITION of those found, not overlapping,
        /// from the start of TEXT. REGEXP is compiled by `regexp` of `(srfi 115)`.
        "(search-text-regexp text position regexp forward)";
        /// Return the spans (start end) of REGEXP's matches in TEXT.
        /// The matches start from FROM to before TO and do not overlap; empty
        /// ones are left out.
        "(search-text-regexp-all text regexp from to)";
    }
    techne_vm::procedures! { vm;
        /// Return the regular expression PATTERN, written as Perl and Rust's
        /// regex crate write them, compiled, for `string-search-regexp`
        /// and `search-text-regexp`, and as the regexps of `(srfi 115)`;
        /// it has no SRE, so `regexp->sre` of it is #f.
        "(string->regexp pattern)" => |pattern: String| -> Result<Foreign<Regexp>, String> {
            Regexp::new(&pattern, "#f".into(), Vec::new()).map(Foreign::new).map_err(|e| format!("string->regexp: {e}"))
        };
    }
    techne_vm::procedures! { vm;
        /// Return the spans (start end) of NEEDLE in TEXT from FROM to TO.
        /// With FOLD, letters match whatever their case.
        "(search-text-all text needle from to fold)" => |t: TextArg, needle: String, from: usize, to: usize, fold: bool| -> Result<Vec<Vec<usize>>, String> {
            let rope = t.0.rope();
            let to = to.min(rope.len_bytes());
            if !char_boundary(&rope, from) || !char_boundary(&rope, to) {
                return Err(format!("{from} {to} is not a span of characters in the text"));
            }
            Ok(motion::search_all(&rope, from, to, &needle, fold).into_iter().map(span).collect::<Vec<_>>())
        };
    }
    techne_vm::procedures! { vm;
        /// Return the starts of the lines of TEXT containing NEEDLE, in
        /// order, at most LIMIT of them. With FOLD, letters match whatever
        /// their case.
        "(lines-containing text needle fold limit)" => |t: TextArg, needle: String, fold: bool, limit: usize| {
            motion::lines_containing(&t.0.rope(), &needle, fold, limit)
        };
    }

    // Views.
    techne_vm::procedures! { vm;
        /// Return a new view of TEXT, a document or a presentation.
        /// Its edits are recorded as ACTOR's.
        "(make-view text actor)" => |t: TextArg, actor: String| Foreign::new(RefCell::new(View::new(t.0, &actor)));
    }
    techne_vm::procedures! { vm;
        /// Return a new view of VIEW's document with VIEW's carets and scroll.
        "(view-split view)" => |v: ViewArg| Foreign::new(RefCell::new(v.borrow_mut().split()));
    }
    techne_vm::procedures! { vm;
        /// Return a number identifying VIEW; compare views by it.
        "(view-id view)" => |v: ViewArg| v.borrow().id as i64;
    }
    techne_vm::procedures! { vm;
        /// Return the position of the first text VIEW shows.
        "(view-scroll view)" => |v: ViewArg| v.borrow_mut().scroll();
    }
    techne_vm::procedures! { vm;
        /// Make VIEW show its document from POSITION.
        "(view-set-scroll! view position)" => |v: ViewArg, pos: usize| {
            let revision = v.borrow().text.revision();
            v.borrow_mut().scroll_to(pos, revision)
        };
    }
    techne_vm::procedures! { vm;
        /// Return the text VIEW shows: a document or a presentation.
        "(view-document view)" => |v: ViewArg| v.borrow().text.clone();
    }
    techne_vm::procedures! { vm;
        /// Return the ranges of VIEW's selection, each (anchor head).
        "(view-ranges view)" => |v: ViewArg| {
            v.borrow_mut().selection().ranges().iter().map(|r| vec![r.anchor, r.head]).collect::<Vec<_>>()
        };
    }
    techne_vm::procedures! { vm;
        /// Return the index of the primary range of VIEW's selection.
        "(view-primary view)" => |v: ViewArg| v.borrow_mut().selection().primary_index();
    }
    techne_vm::procedures! { vm;
        /// Make RANGES, each (anchor head), the selection of VIEW.
        /// PRIMARY is the index of the primary range.
        "(view-set-ranges! view ranges primary)" => |v: ViewArg, ranges: Vec<Vec<usize>>, primary: usize| {
            let ranges = ranges
                .into_iter()
                .map(|r| match r[..] {
                    [anchor, head] => Ok(Range::new(anchor, head)),
                    _ => Err("view-set-ranges!: a range is (anchor head)".to_string()),
                })
                .collect::<Result<Vec<_>, _>>()?;
            v.borrow_mut().set_selection(ranges, primary)
        };
    }
    // Edits of the text as it is now (a command that edits what it just
    // looked at), and of the text at a revision (one that waited between).
    techne_vm::procedures! { vm;
        /// Return the operation the change that made REVISION of DOCUMENT was
        /// made in, as (runtime serial): `operation-runtime` and
        /// `operation-serial` name an operation of this runtime so. Return #f
        /// when it was made in none, or REVISION is not a change in DOCUMENT's
        /// history.
        #[vm]
        "(document-operation document revision)" => |vm: &mut Vm, d: Doc, revision: usize| -> Result<Value, Error> {
            let id = d.borrow().operation_at(revision as Revision).flatten();
            operation::id_value(vm, id)
        };
    }
    techne_vm::procedures! { vm;
        /// Return the revision of DOCUMENT the change that last wrote the
        /// character at POSITION made, or #f if no change it remembers did.
        "(document-change-at document position)" => |d: Doc, position: usize| d.borrow().last_change_at(position).map(|r| r as i64);
    }
    techne_vm::procedures! { vm;
        /// Return where the change that made REVISION of DOCUMENT is now:
        /// the spans it wrote, each (from to), moved past the changes since;
        /// a deletion is an empty span. #f when REVISION is not a change in
        /// DOCUMENT's history.
        "(document-change-spans document revision)" => |d: Doc, revision: usize| {
            d.borrow().change_ranges(revision as Revision).map(|rs| rs.into_iter().map(|r| vec![r.start, r.end]).collect::<Vec<_>>())
        };
    }
    let c = current.clone();
    let staging = access.clone();
    techne_vm::procedures! { vm;
        /// Make EDITS, each (from to text), in VIEW's document as one change.
        /// GROUP is "new" for a new undo unit or "extend" to join the last one.
        /// Return the new revision; raise an error if the edit is refused (the
        /// view is read-only, or a lens cannot make it).
        #[vm]
        "(view-edit! view edits group)" => move |vm: &mut Vm, v: ViewArg, edits: Vec<EditArg>, group: String| -> Result<i64, String> {
            let group = self::group("view-edit!", &group)?;
            if let Some(op) = c.get(vm).filter(|o| o.staged()) {
                let base = v.borrow().text.revision();
                return staging.borrow_mut().stage(&op, &[(&v.0, base, edit_args(edits))]).map(|r| r[0]);
            }
            view_commit(&c, vm, "view-edit!", &v, |v, op| v.edit_in(edit_args(edits), group, op))
        };
    }
    let c = current.clone();
    let staging = access.clone();
    techne_vm::procedures! { vm;
        /// Make EDITS, made against the text at revision BASE, in VIEW.
        /// They are moved past what changed since, or refused, saying by whom,
        /// when that touched the same text. This is for a command that looked at
        /// the text, waited, then edits what it saw. GROUP is as `view-edit!`
        /// takes it. Return the new revision.
        #[vm]
        "(view-edit-at! view base edits group)" => move |vm: &mut Vm, v: ViewArg, base: i64, edits: Vec<EditArg>, group: String| -> Result<i64, String> {
            let group = self::group("view-edit-at!", &group)?;
            if let Some(op) = c.get(vm).filter(|o| o.staged()) {
                return staging.borrow_mut().stage(&op, &[(&v.0, base as Revision, edit_args(edits))]).map(|r| r[0]);
            }
            view_commit(&c, vm, "view-edit-at!", &v, |v, op| v.edit_at_in(base as Revision, edit_args(edits), group, op))
        };
    }
    techne_vm::procedures! { vm;
        /// Return EDITS, made against the text at revision BASE, as
        /// `view-edit-at!` would make them in VIEW now, moved past what
        /// changed since; raise its error where it would refuse them. Nothing
        /// is edited.
        "(view-rebase-at view base edits)" => |v: ViewArg, base: i64, edits: Vec<EditArg>| -> Result<Vec<Vec<Datum>>, String> {
            let moved = v.borrow_mut().rebase_at(base as Revision, edit_args(edits))?;
            Ok(moved.into_iter().map(|(r, t)| vec![Datum::Int(r.start), Datum::Int(r.end), Datum::Str(t)]).collect())
        };
    }
    let c = current.clone();
    let staging = access.clone();
    techne_vm::procedures! { vm;
        /// Make each of BATCH, a list of (view base edits), as `view-edit-at!`
        /// does, all or none. Each is rebased first, and none made if one is
        /// refused; if making one fails, those made are undone. Return the
        /// new revisions, or raise an error "views-edit-at!: INDEX: why",
        /// INDEX the first entry refused, from 0.
        #[vm]
        "(views-edit-at! batch group)" => move |vm: &mut Vm, batch: Vec<BatchArg>, group: String| -> Result<Vec<i64>, String> {
            let g = self::group("views-edit-at!", &group)?;
            let views: Vec<_> = batch.iter().map(|b| (&*b.0 .0, b.1 as Revision, edit_args(b.2.clone()))).collect();
            if let Some(op) = c.get(vm).filter(|o| o.staged()) {
                return staging.borrow_mut().stage(&op, &views);
            }
            c.commit(vm, "views-edit-at!", |op| {
                let before: Vec<_> = views.iter().map(|(v, ..)| Before::of(&v.borrow(), op)).collect();
                let done = edit_all_at(&views, g, op.map(|o| o.id()))
                    .map(|revs| revs.into_iter().map(|r| r as i64).collect())
                    .map_err(|(i, why)| format!("views-edit-at!: {i}: {why}"));
                let mut changed = false;
                for ((v, ..), before) in views.iter().zip(before) {
                    changed |= before.record(&v.borrow(), op);
                }
                (done, changed)
            })
        };
    }
    techne_vm::procedures! { vm;
        /// Return #t if VIEW refuses edits.
        "(view-read-only? view)" => |v: ViewArg| v.borrow().read_only;
    }
    techne_vm::procedures! { vm;
        /// Make VIEW refuse edits if READ-ONLY is true.
        "(set-view-read-only! view read-only)" => |v: ViewArg, read_only: bool| v.borrow_mut().read_only = read_only;
    }
    let c = current.clone();
    techne_vm::procedures! { vm;
        /// Undo OPERATION's changes in DOCUMENTS, in the current operation.
        /// EARLIEST is, for each, the revision its first change there made.
        /// Every document is checked before any changes, in this one call,
        /// so that no task changes one in between: that revision must still
        /// be in its history (so all are, the oldest forgotten first), and
        /// they must be the latest undo units of the one actor they were made
        /// as, holding no other operation's changes, untouched by any
        /// later change. Then each is undone in turn, each unit a revision,
        /// until one fails (its journal). Return a string for each
        /// document: \"undone\", \"refused: WHY\", \"failed: WHY\" or
        /// \"untouched\".
        #[vm]
        "(documents-undo-operation! documents earliest operation)" =>
            move |vm: &mut Vm, docs: Vec<Doc>, earliest: Vec<usize>, target: Foreign<operation::Operation>| -> Result<Vec<String>, String> {
                if docs.len() != earliest.len() {
                    return Err("documents-undo-operation!: a revision for each document".into());
                }
                let id = target.id();
                for (i, (d, &first)) in docs.iter().zip(&earliest).enumerate() {
                    let d = d.borrow();
                    let why = if d.operation_at(first as Revision) != Some(Some(id)) {
                        Some("some of its changes are no longer in the history".to_string())
                    } else {
                        d.check_undo_operation(id).err().map(|e| e.to_string())
                    };
                    if let Some(why) = why {
                        let mut out = vec!["untouched".to_string(); docs.len()];
                        out[i] = format!("refused: {why}");
                        return Ok(out);
                    }
                }
                c.commit(vm, "documents-undo-operation!", |op| {
                    let mut out: Vec<String> = Vec::new();
                    let mut changed = false;
                    for d in &docs {
                        if out.last().is_some_and(|s| s != "undone") {
                            out.push("untouched".into());
                            continue;
                        }
                        let before = d.borrow().revision();
                        let done = d.borrow_mut().undo_operation(id, op.map(|o| o.id()));
                        let after = d.borrow().revision();
                        if let Some(op) = op {
                            for rev in before + 1..=after {
                                op.changed(&d.0, rev);
                            }
                        }
                        changed |= after != before;
                        out.push(match done {
                            Ok(_) => "undone".into(),
                            Err(e) => format!("failed: {e}"),
                        });
                    }
                    (Ok(out), changed)
                })
            };
    }
    let c = current.clone();
    techne_vm::procedures! { vm;
        /// Undo the last change of VIEW's document; return the new revision.
        #[vm]
        "(view-undo! view)" => move |vm: &mut Vm, v: ViewArg| view_commit(&c, vm, "view-undo!", &v, |v, op| v.revert_in(true, op));
    }
    let c = current.clone();
    techne_vm::procedures! { vm;
        /// Redo the last change undone in VIEW's document; return the revision.
        #[vm]
        "(view-redo! view)" => move |vm: &mut Vm, v: ViewArg| view_commit(&c, vm, "view-redo!", &v, |v, op| v.revert_in(false, op));
    }

    // Presentations: rows by key (presentation.rs), excerpts edited through
    // (lens.rs).
    techne_vm::procedures! { vm;
        /// Return a new presentation, without rows.
        "(make-presentation)" => || Foreign::new(RefCell::new(Presentation::new()));
    }
    techne_vm::procedures! { vm;
        /// Return #t if OBJ is a presentation.
        #[vm]
        "(presentation? obj)" => |vm: &mut Vm, v: Value| vm.get::<Pres>(&v).is_ok();
        /// Return #t if OBJ is a document.
        #[vm]
        "(document? obj)" => |vm: &mut Vm, v: Value| vm.get::<Doc>(&v).is_ok();
    }
    techne_vm::procedures! { vm;
        /// Make ROWS what PRESENTATION shows, changing its text where they differ.
        /// A row is (key column ...), its key a string, unique; a column is a
        /// run or a list of runs, a run a string, (text face), or an excerpt
        /// (document from to [face]). Carets on a row that stays follow it.
        "(presentation-set-rows! presentation rows)" => |p: Pres, rows: Vec<RowArg>| p.borrow_mut().set_rows(rows.into_iter().map(|r| r.0).collect());
        /// Show ROWS in PRESENTATION in place of the REMOVE rows from row AT
        /// (an index), the others as they are, as `presentation-set-rows!`
        /// shows rows: what changed in a long presentation, without making
        /// its other rows again. The rows are columned among themselves.
        "(presentation-splice-rows! presentation at remove rows)" => |p: Pres, at: usize, remove: usize, rows: Vec<RowArg>| {
            p.borrow_mut().splice_rows(at, remove, rows.into_iter().map(|r| r.0).collect())
        };
    }
    techne_vm::procedures! { vm;
        /// Return the key of the row of PRESENTATION at POSITION, or #f.
        "(presentation-key-at presentation position)" => |p: Pres, pos: usize| p.borrow().key_at(pos).map(str::to_string);
    }
    techne_vm::procedures! { vm;
        /// Return the span (start end) of the row KEY of PRESENTATION, or #f.
        /// It is without the line break.
        "(presentation-row-span presentation key)" => |p: Pres, key: String| p.borrow().row_span(&key).map(span);
        /// Return the rows of PRESENTATION overlapping FROM to TO, each
        /// (key start end), without its line break, in order. Its cost is
        /// the rows returned, not the presentation's: for what is shown.
        "(presentation-rows-between presentation from to)" => |p: Pres, from: usize, to: usize| {
            p.borrow().rows_between(from, to).into_iter().map(|(k, r)| vec![Datum::Str(k), Datum::Int(r.start), Datum::Int(r.end)]).collect::<Vec<_>>()
        };
        /// Return where COUNT rows of PRESENTATION from row FROM (an index)
        /// show their documents now: for each row with an excerpt, (key
        /// document-id position), the position its first excerpt starts at,
        /// followed through the document's edits since. A maker of rows
        /// gives a row showing the same place the same key, so carets stay
        /// on it.
        "(presentation-row-sources presentation from count)" => |p: Pres, from: usize, count: usize| {
            p.borrow().row_sources(from..from.saturating_add(count)).into_iter().map(|(k, d, at)| vec![Datum::Str(k), Datum::Int(d as usize), Datum::Int(at)]).collect::<Vec<_>>()
        };
        /// Return the index of the row KEY of PRESENTATION, or #f.
        "(presentation-row-index presentation key)" => |p: Pres, key: String| p.borrow().index_of(&key);
        /// Return how many rows PRESENTATION has.
        "(presentation-row-count presentation)" => |p: Pres| p.borrow().rows.len();
    }
    techne_vm::procedures! { vm;
        /// Show the documents of PRESENTATION's excerpts as they are now.
        /// This includes where they changed under it.
        "(presentation-refresh! presentation)" => |p: Pres| p.borrow_mut().refresh();
    }
    techne_vm::procedures! { vm;
        /// Return the documents PRESENTATION's excerpts show, each once.
        "(presentation-sources presentation)" => |p: Pres| p.borrow().sources().into_iter().map(Foreign).collect::<Vec<_>>();
    }
    // Where a position is in the document an excerpt shows: (document
    // position), or #f.
    techne_vm::procedures! { vm;
        /// Return where POSITION of PRESENTATION is in an excerpt's document.
        /// The result is (document position): in the excerpt at POSITION, else
        /// the first of its row (for a position in its label); #f if none.
        "(presentation-source-at presentation position)" => |p: Pres, pos: usize| {
            p.borrow().source_at(pos).map(|(d, at)| vec![Datum::Doc(d), Datum::Int(at)])
        };
    }
}

/// The document's data as the VM's reader finds them, up to a malformed
/// datum.
fn syntax(t: &Text) -> Vec<techne_vm::reader::Syntax> {
    let text = t.rope().to_string();
    techne_vm::reader::read_syntax_prefix(&text)
}

/// Record in OP, if any, that DOC was written.
fn saved(op: Option<&Rc<operation::Operation>>, doc: &Document) {
    if let Some(op) = op {
        op.saved(&doc.path().map_or_else(|| doc.place().map_or("?".into(), |p| format!("{p:?}")), |p| p.display().to_string()));
    }
}

/// Change VIEW's text with `change`, in the current operation; return the
/// new revision.
fn view_commit(
    current: &operation::Current,
    vm: &Vm,
    who: &str,
    v: &ViewArg,
    change: impl FnOnce(&mut View, Option<OperationId>) -> Result<Revision, String>,
) -> Result<i64, String> {
    current.commit(vm, who, |op| {
        let mut v = v.borrow_mut();
        let before = Before::of(&v, op);
        let done = change(&mut v, op.map(|o| o.id())).map(|rev| rev as i64);
        let changed = before.record(&v, op);
        (done, changed)
    })
}

/// A view's text as it was before a commit, to tell what the commit
/// changed.
struct Before {
    revision: Revision,
    /// Through a lens: the sources' revisions, to tell which it changed.
    sources: Vec<(Rc<RefCell<Document>>, Revision)>,
}

impl Before {
    fn of(v: &View, op: Option<&Rc<operation::Operation>>) -> Before {
        let sources = match v.text() {
            Text::Presentation(p) if op.is_some() => p
                .borrow()
                .sources()
                .into_iter()
                .map(|d| {
                    let rev = d.borrow().revision();
                    (d, rev)
                })
                .collect(),
            _ => Vec::new(),
        };
        Before { revision: v.text().revision(), sources }
    }

    /// Record in `op` what `v`'s text changed since; return whether it
    /// did. Through a lens, an edit of several documents can fail after
    /// changing some: the presentation shows those.
    fn record(self, v: &View, op: Option<&Rc<operation::Operation>>) -> bool {
        let changed = v.text().revision() != self.revision;
        if let Some(op) = op.filter(|_| changed) {
            match v.text() {
                Text::Document(d) => op.changed(d, d.borrow().revision()),
                // The sources it changed: each one's last change, if this
                // operation's.
                Text::Presentation(_) => {
                    for (d, before) in self.sources {
                        let rev = d.borrow().revision();
                        if rev != before && d.borrow().operation_at(rev) == Some(Some(op.id())) {
                            op.changed(&d, rev);
                        }
                    }
                }
            }
        }
        changed
    }
}

pub(crate) fn edit_args(edits: Vec<EditArg>) -> Vec<(std::ops::Range<usize>, String)> {
    edits.into_iter().map(|EditArg(from, to, text)| (from..to, text)).collect()
}

fn group(name: &str, group: &str) -> Result<Group, String> {
    match group {
        "new" => Ok(Group::New),
        "extend" => Ok(Group::Extend),
        g => Err(format!("{name}: group is new or extend, not {g}")),
    }
}

fn words(style: &str) -> Result<Words, String> {
    match style {
        "emacs" => Ok(Words::Emacs),
        "vim" => Ok(Words::Vim),
        s => Err(format!("word style is emacs or vim, not {s}")),
    }
}

/// A search's result; an interrupt that stopped it is taken, as the
/// condition the search raises instead.
fn stopped<T>(stop: &techne_vm::vm::InterruptHandle, found: Result<T, String>) -> Result<T, String> {
    if found.as_ref().is_err_and(|e| e == techne_vm::vm::INTERRUPTED) {
        stop.take();
    }
    found
}

/// Whether byte `p` of `rope` is a character's start (or its end): a
/// position natives may slice at.
fn char_boundary(rope: &techne_text::ropey::Rope, p: usize) -> bool {
    p <= rope.len_bytes() && rope.char_to_byte(rope.byte_to_char(p)) == p
}

fn span(r: std::ops::Range<usize>) -> Vec<usize> {
    vec![r.start, r.end]
}

#[cfg(test)]
mod batch_tests {
    use super::*;

    fn view(text: &str) -> (Rc<RefCell<Document>>, RefCell<View>) {
        let d = Rc::new(RefCell::new(Document::new(text)));
        let v = RefCell::new(View::of_document(d.clone(), "user"));
        (d, v)
    }

    #[test]
    fn a_batch_is_made_all_or_none() {
        let (a, va) = view("one two");
        let (b, vb) = view("three");
        let base_a = a.borrow().revision();
        let base_b = b.borrow().revision();
        // Typed in A since: edits elsewhere move past it.
        va.borrow_mut().edit(vec![(0..0, ">".into())], Group::New).unwrap();
        let made = edit_all_at(&[(&va, base_a, vec![(4..7, "2".into())]), (&vb, base_b, vec![(0..5, "3".into())])], Group::New, None);
        assert!(made.is_ok(), "{made:?}");
        assert_eq!((a.borrow().text().to_string(), b.borrow().text().to_string()), (">one 2".to_string(), "3".to_string()));
        // One refused (its text changed under it): none made.
        let (base_a, base_b) = (a.borrow().revision(), b.borrow().revision());
        vb.borrow_mut().edit(vec![(0..1, "4".into())], Group::New).unwrap();
        let refused = edit_all_at(&[(&va, base_a, vec![(0..1, "<".into())]), (&vb, base_b, vec![(0..1, "x".into())])], Group::New, None);
        assert_eq!(refused.map_err(|(i, _)| i), Err(1));
        assert_eq!((a.borrow().text().to_string(), b.borrow().text().to_string()), (">one 2".to_string(), "4".to_string()));
        // Overlapping edits, and a text named twice, are refused too.
        let base_a = a.borrow().revision();
        assert!(edit_all_at(&[(&va, base_a, vec![(0..3, "x".into()), (1..2, "y".into())])], Group::New, None).is_err());
        assert_eq!(edit_all_at(&[(&va, base_a, vec![]), (&va, base_a, vec![])], Group::New, None).map_err(|(i, _)| i), Err(1));
        assert_eq!(a.borrow().text().to_string(), ">one 2");
    }
}
