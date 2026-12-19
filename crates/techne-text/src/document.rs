//! A text document: the authoritative text, its revision history and undo.
//!
//! Every change is a revision-checked transaction made by an actor. A
//! transaction must name the revision it was made against; one made against
//! an older revision is refused and can be rebased explicitly. Undo reverses
//! the actor's own last unit of transactions, moved past later edits by
//! anyone, and refuses with the actors involved when those edits touched the
//! same text. With a journal, a transaction is recorded before it is applied.
//!
//! The history is kept whole, unless the document is given a limit
//! (`Document::limit_history`), as a log is: then the oldest revisions are
//! forgotten, with what undo could have reversed there. Bounding every
//! document's history comes with local history (PLAN.md, Stage 2).

use std::{
    collections::HashMap,
    fs, io,
    ops::Range,
    path::{Path, PathBuf},
    sync::Arc,
};

use ropey::Rope;

use crate::{
    change::{Assoc, ChangeSet},
    journal::{self, Journal, Record},
};

pub type Revision = u64;

/// Who made a change: a person, an agent, a package.
pub type Actor = Arc<str>;

/// The operation a change was made in (doc/operations.md): one run of a
/// command, named by the runtime that ran it and a number it never
/// reuses. An actor's undo is its own whatever operations its changes
/// were made in; the operation says what made each.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct OperationId {
    pub runtime: u64,
    pub serial: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Edit,
    Undo,
    Redo,
}

/// Whether an edit starts a new undo unit or joins the actor's last one.
/// Joining only happens when nothing else changed the document in between.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Group {
    New,
    Extend,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Transaction {
    pub base: Revision,
    pub actor: Actor,
    pub changes: ChangeSet,
    pub group: Group,
    /// The operation it is made in, if any.
    pub operation: Option<OperationId>,
}

#[derive(Debug)]
pub enum ApplyError {
    /// Made against `base`; the document is at `head`. Rebase it.
    Stale { base: Revision, head: Revision },
    /// The change is for a text of another length.
    Length { expected: usize, actual: usize },
    /// An edit boundary splits a UTF-8 sequence.
    Boundary { at: usize },
    /// Recording the transaction failed; the document is unchanged.
    Journal(io::Error),
}

#[derive(Debug)]
pub enum UndoError {
    Nothing,
    /// Later edits by these actors touch the text the undo would change.
    Conflict {
        actors: Vec<Actor>,
    },
    /// An operation's changes are not the actor's latest: the actor
    /// changed the text since, in this operation (or none).
    Later {
        operation: Option<OperationId>,
    },
    /// An operation's changes share an undo unit with this one's.
    Joined {
        operation: Option<OperationId>,
    },
    /// An operation's changes were made as several actors, each its own
    /// undo: not one undo.
    Actors {
        actors: Vec<Actor>,
    },
    /// An operation undid changes: redo brings those back, not undoing it.
    Undid,
    Apply(ApplyError),
}

#[derive(Debug)]
pub enum RebaseError {
    /// The revision is no longer in the history.
    Forgotten { base: Revision },
    /// Edits since then by these actors touch the same text.
    Conflict { actors: Vec<Actor> },
}

macro_rules! display {
    ($ty:ty, $self:ident, $f:ident, $body:expr) => {
        impl std::fmt::Display for $ty {
            fn fmt(&$self, $f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                $body
            }
        }
        impl std::error::Error for $ty {}
    };
}

display!(
    ApplyError,
    self,
    f,
    match self {
        ApplyError::Stale { base, head } => write!(f, "made against revision {base}, the document is at {head}"),
        ApplyError::Length { expected, actual } => write!(f, "change for {actual} bytes applied to {expected}"),
        ApplyError::Boundary { at } => write!(f, "byte {at} is inside a character"),
        ApplyError::Journal(e) => write!(f, "could not record the change: {e}"),
    }
);

display!(
    UndoError,
    self,
    f,
    match self {
        UndoError::Nothing => write!(f, "nothing to undo"),
        UndoError::Conflict { actors } => write!(f, "later edits by {} touch the same text", join(actors)),
        UndoError::Later { operation } => write!(f, "changed since, {}; undo that first", in_operation(operation)),
        UndoError::Joined { operation } =>
            write!(f, "its changes share an undo unit with those made {}; undo that one", in_operation(operation)),
        UndoError::Actors { actors } => write!(f, "its changes were made as {}, not as one actor", join(actors)),
        UndoError::Undid => write!(f, "it undid changes, which redo brings back; it is not undone as one"),
        UndoError::Apply(e) => e.fmt(f),
    }
);

display!(
    RebaseError,
    self,
    f,
    match self {
        RebaseError::Forgotten { base } => write!(f, "revision {base} is no longer in the history"),
        RebaseError::Conflict { actors } => write!(f, "edits by {} touch the same text", join(actors)),
    }
);

fn in_operation(operation: &Option<OperationId>) -> String {
    match operation {
        Some(op) => format!("in operation {}", op.serial),
        None => "in no operation".into(),
    }
}

fn join(actors: &[Actor]) -> String {
    actors.iter().map(|a| a.as_ref()).collect::<Vec<_>>().join(", ")
}

/// One applied transaction.
#[derive(Clone, Debug)]
pub struct Entry {
    pub actor: Actor,
    pub operation: Option<OperationId>,
    pub kind: Kind,
    pub changes: ChangeSet,
    inverse: ChangeSet,
}

/// Contiguous history entries undone or redone together.
type Unit = Range<usize>;

#[derive(Default, Debug)]
struct Stacks {
    undo: Vec<Unit>,
    redo: Vec<Unit>,
}

/// Where a document's text is stored.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Place {
    /// A file of this machine, which the document reads and writes.
    File(PathBuf),
    /// A file elsewhere, named by its location (doc/remote.md): its bytes
    /// are read and written by whoever reaches it, not by the document
    /// (`Document::open_remote`, `begin_save`).
    Remote(String),
}

impl Place {
    pub fn display_path(&self) -> String {
        match self {
            Place::File(p) => p.to_string_lossy().into_owned(),
            Place::Remote(s) => s.clone(),
        }
    }
}

/// How a stored document's unsaved edits are retained on disk.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Retention {
    /// Append every transaction to a private journal file on disk.
    Journal,
    /// Keep edits in memory only: never create or write journal or lock files.
    None,
}

#[derive(Debug)]
struct JournalState {
    path: PathBuf,
    journal: Journal,
}

/// Where the document is stored and recorded.
#[derive(Debug)]
struct Storage {
    place: Place,
    journal: Option<JournalState>,
    fence: journal::Fence,
    disk_hash: Option<journal::Hash>,
    disk_len: Option<u64>,
    /// True when the document's text was decoded from stored bytes via a
    /// codec; raw save/reload/revert entry points refuse such documents.
    decoded: bool,
    /// Monotonic counter incremented whenever the document relocates to a new path.
    location_gen: u64,
}

/// A remote document's save under way (`Document::begin_save`).
#[derive(Debug)]
pub struct PendingSave {
    /// What to write (stored bytes, plain or encoded).
    pub bytes: Vec<u8>,
    /// The stored-bytes hash the file must still have (`None`: there must be
    /// no file), unless the save overwrites.
    pub base: Option<journal::Hash>,
    /// Hash of the stored bytes being written.
    disk_hash: journal::Hash,
    /// Length in bytes of the stored bytes being written.
    disk_len: u64,
    /// Hash of the plaintext at `revision`, for journal recovery.
    text_hash: journal::Hash,
    revision: Revision,
    text: Rope,
}

/// Whether saving may replace externally changed text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SaveMode {
    IfUnchanged,
    Overwrite,
}

#[derive(Debug)]
pub enum SaveError {
    ChangedOnDisk,
    Io(io::Error),
}

display!(
    SaveError,
    self,
    f,
    match self {
        SaveError::ChangedOnDisk => write!(f, "the file changed on disk; reload it or explicitly overwrite"),
        SaveError::Io(e) => e.fmt(f),
    }
);

#[derive(Debug)]
pub enum ReloadError {
    /// The text has edits not saved, which reloading would lose.
    Unsaved,
    NotUtf8,
    Io(io::Error),
}

display!(
    ReloadError,
    self,
    f,
    match self {
        ReloadError::Unsaved => write!(f, "the text has unsaved edits"),
        ReloadError::NotUtf8 => write!(f, "the file is not UTF-8"),
        ReloadError::Io(e) => e.fmt(f),
    }
);

impl From<io::Error> for ReloadError {
    fn from(e: io::Error) -> Self {
        Self::Io(e)
    }
}

impl From<io::Error> for SaveError {
    fn from(e: io::Error) -> Self {
        Self::Io(e)
    }
}

/// The canonical file path, including a not-yet-created file's parent.
pub fn file_path(path: &Path) -> io::Result<PathBuf> {
    match fs::canonicalize(path) {
        Ok(path) => Ok(path),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            let parent = path.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new("."));
            let name = path.file_name().ok_or_else(|| io::Error::other("no file name"))?;
            Ok(fs::canonicalize(parent)?.join(name))
        }
        Err(e) => Err(e),
    }
}

/// The bytes of the file at `path`, or none if there is none. Only a
/// regular file is read: it is opened without waiting, so that a FIFO with
/// no writer is refused rather than blocking the reader.
pub fn read_disk_bytes(path: &Path) -> io::Result<Option<Vec<u8>>> {
    disk_bytes_limited(path, None)
}

/// As `read_disk_bytes`, refusing files larger than `max_bytes`.
pub fn read_disk_bytes_bounded(path: &Path, max_bytes: usize) -> io::Result<Option<Vec<u8>>> {
    disk_bytes_limited(path, Some(max_bytes))
}

/// Read the bytes of a pinned canonical `path` by walking every directory
/// component from `/` and the leaf with `O_NOFOLLOW`. Refuses any symlink
/// anywhere along `path`, returning `Ok(None)` only when every parent is a
/// real directory and the leaf does not exist.
pub fn read_disk_bytes_pinned(path: &Path) -> io::Result<Option<Vec<u8>>> {
    read_pinned_bytes(path, None, "reading")
}

/// As `read_disk_bytes_pinned`, refusing files larger than `max_bytes`.
pub fn read_disk_bytes_pinned_bounded(path: &Path, max_bytes: usize) -> io::Result<Option<Vec<u8>>> {
    read_pinned_bytes(path, Some(max_bytes), "reading")
}

/// Verify that a previously canonicalized `path` has canonical formatting,
/// traverses zero symlinks from `/` to the leaf, and (if present) is a regular
/// file. Fails closed before any journal directory or lock file is created.
pub fn verify_pinned_path(path: &Path, action: &str) -> io::Result<()> {
    if let Some(file) = open_pinned_nofollow(path, action)? {
        let kind = file.metadata()?.file_type();
        if kind.is_dir() {
            return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory"));
        }
        if !kind.is_file() {
            return Err(io::Error::other("not a regular file"));
        }
    }
    Ok(())
}

fn disk_bytes(path: &Path) -> io::Result<Option<Vec<u8>>> {
    disk_bytes_limited(path, None)
}

/// Walk every parent component of a canonical absolute `path` from `/` using
/// `O_NOFOLLOW | O_DIRECTORY`, returning an open handle to the parent directory
/// and the leaf entry name. Refuses relative paths, unnormalized paths, and any
/// symlink or non-directory component.
pub fn open_pinned_parent_dir(path: &Path, action: &str) -> io::Result<(rustix::fd::OwnedFd, std::ffi::OsString)> {
    use rustix::fs::{Mode, OFlags, openat};
    use std::path::Component;

    let normalized: PathBuf = path.components().collect();
    if normalized != path {
        return Err(io::Error::other(format!("file target changed on disk while {action}")));
    }
    let mut comps = path.components();
    if !matches!(comps.next(), Some(Component::RootDir)) {
        return Err(io::Error::other(format!("file target changed on disk while {action}")));
    }
    let mut names: Vec<&std::ffi::OsStr> = Vec::new();
    for c in comps {
        match c {
            Component::Normal(n) => names.push(n),
            _ => return Err(io::Error::other(format!("file target changed on disk while {action}"))),
        }
    }
    if names.is_empty() {
        return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory"));
    }

    let mut dir_fd =
        openat(rustix::fs::CWD, "/", OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC, Mode::empty()).map_err(io::Error::from)?;
    for dir_name in &names[..names.len() - 1] {
        dir_fd = match openat(&dir_fd, *dir_name, OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC, Mode::empty()) {
            Ok(fd) => fd,
            Err(rustix::io::Errno::LOOP | rustix::io::Errno::NOTDIR) => {
                return Err(io::Error::other(format!("file target changed on disk while {action}")));
            }
            Err(e) => return Err(io::Error::from(e)),
        };
    }

    let leaf = names[names.len() - 1].to_os_string();
    Ok((dir_fd, leaf))
}

/// Open `leaf` inside `dir_fd` with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`.
/// Returns `Ok(None)` when absent and fails closed if `leaf` is a symlink.
pub fn open_leaf_in_dir(dir_fd: &rustix::fd::OwnedFd, leaf: &std::ffi::OsStr, action: &str) -> io::Result<Option<fs::File>> {
    use rustix::fs::{Mode, OFlags, openat};
    match openat(dir_fd, leaf, OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC, Mode::empty()) {
        Ok(fd) => Ok(Some(fs::File::from(fd))),
        Err(rustix::io::Errno::NOENT) => Ok(None),
        Err(rustix::io::Errno::LOOP) => Err(io::Error::other(format!("file target changed on disk while {action}"))),
        Err(e) => Err(io::Error::from(e)),
    }
}

fn open_pinned_nofollow(path: &Path, action: &str) -> io::Result<Option<fs::File>> {
    let (dir_fd, leaf) = open_pinned_parent_dir(path, action)?;
    open_leaf_in_dir(&dir_fd, &leaf, action)
}

fn read_regular_file_bytes(file: fs::File, max_bytes: Option<usize>) -> io::Result<Vec<u8>> {
    use std::io::Read;
    let meta = file.metadata()?;
    let kind = meta.file_type();
    if kind.is_dir() {
        return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory"));
    }
    if !kind.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    if let Some(limit) = max_bytes
        && meta.len() > limit as u64
    {
        return Err(io::Error::other(format!("file exceeds maximum size of {limit} bytes")));
    }
    let mut bytes = Vec::new();
    match max_bytes {
        Some(limit) => {
            (&file).take((limit as u64).saturating_add(1)).read_to_end(&mut bytes)?;
            if bytes.len() > limit {
                return Err(io::Error::other(format!("file exceeds maximum size of {limit} bytes")));
            }
        }
        None => {
            (&file).read_to_end(&mut bytes)?;
        }
    }
    Ok(bytes)
}

/// Verify that an already-opened file handle is a regular file whose exact byte
/// length and BLAKE3 digest match `(expected_len, expected_hash)`, streaming
/// through a fixed-size buffer with early length and growth checks so a file
/// that grew substantially on disk cannot exhaust memory.
pub fn regular_file_matches_digest(mut file: fs::File, expected_len: u64, expected_hash: journal::Hash) -> io::Result<bool> {
    use std::io::Read;
    let meta = file.metadata()?;
    let kind = meta.file_type();
    if kind.is_dir() {
        return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory"));
    }
    if !kind.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    if meta.len() != expected_len {
        return Ok(false);
    }
    let mut hasher = blake3::Hasher::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total: u64 = 0;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if total > expected_len {
            return Ok(false);
        }
        hasher.update(&buf[..n]);
    }
    Ok(total == expected_len && *hasher.finalize().as_bytes() == expected_hash)
}

/// Stream-hash an already-opened regular file in a fixed-size buffer,
/// returning `Ok(None)` if the file exceeds `max_bytes` (so oversized files
/// cannot exhaust memory during conflict checks).
pub fn stream_regular_file_hash(mut file: fs::File, max_bytes: Option<usize>) -> io::Result<Option<journal::Hash>> {
    use std::io::Read;
    let meta = file.metadata()?;
    let kind = meta.file_type();
    if kind.is_dir() {
        return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory"));
    }
    if !kind.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    if let Some(limit) = max_bytes
        && meta.len() > limit as u64
    {
        return Ok(None);
    }
    let mut hasher = blake3::Hasher::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total: u64 = 0;
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        total = total.saturating_add(n as u64);
        if let Some(limit) = max_bytes
            && total > limit as u64
        {
            return Ok(None);
        }
        hasher.update(&buf[..n]);
    }
    Ok(Some(*hasher.finalize().as_bytes()))
}

/// Read the regular file at a pinned canonical `path` via no-follow traversal,
/// returning `Ok(None)` when absent and refusing symlinks, directories,
/// non-regular files, or files exceeding `max_bytes`.
pub fn read_pinned_bytes(path: &Path, max_bytes: Option<usize>, action: &str) -> io::Result<Option<Vec<u8>>> {
    match open_pinned_nofollow(path, action)? {
        Some(file) => Ok(Some(read_regular_file_bytes(file, max_bytes)?)),
        None => Ok(None),
    }
}

/// Verify via directory-handle-relative no-follow open that pinned canonical
/// `path` still holds exact bytes `expected` (or is still absent if `None`),
/// reading at most `expected.len() + 1` bytes so growth cannot exhaust memory.
fn verify_pinned_bytes(path: &Path, expected: Option<&[u8]>, action: &str) -> io::Result<()> {
    use std::io::Read;
    let file_opt = open_pinned_nofollow(path, action)?;
    match (file_opt, expected) {
        (None, None) => Ok(()),
        (Some(_), None) | (None, Some(_)) => Err(io::Error::other(format!("file changed on disk while {action}"))),
        (Some(file), Some(orig)) => {
            let meta = file.metadata()?;
            let kind = meta.file_type();
            if kind.is_dir() {
                return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory"));
            }
            if !kind.is_file() {
                return Err(io::Error::other("not a regular file"));
            }
            if meta.len() != orig.len() as u64 {
                return Err(io::Error::other(format!("file changed on disk while {action}")));
            }
            let mut buf = Vec::with_capacity(orig.len().min(64 * 1024));
            (&file).take((orig.len() as u64).saturating_add(1)).read_to_end(&mut buf)?;
            if buf.as_slice() != orig {
                return Err(io::Error::other(format!("file changed on disk while {action}")));
            }
            Ok(())
        }
    }
}

fn disk_bytes_limited(path: &Path, max_bytes: Option<usize>) -> io::Result<Option<Vec<u8>>> {
    use std::os::unix::fs::OpenOptionsExt;
    let file = match fs::OpenOptions::new().read(true).custom_flags(rustix::fs::OFlags::NONBLOCK.bits() as i32).open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    Ok(Some(read_regular_file_bytes(file, max_bytes)?))
}

/// A move of a document's file, prepared (`Document::prepare_relocation`).
#[derive(Debug)]
pub struct Relocation {
    /// The document it was prepared for.
    document: u64,
    path: PathBuf,
    journal: Option<PathBuf>,
    /// The lock of the journal it moves to, unless it stays or there is none.
    lock: Option<journal::Lock>,
}

impl Relocation {
    /// The id of the document it was prepared for.
    pub fn document(&self) -> u64 {
        self.document
    }
}

#[derive(Debug)]
pub struct Document {
    text: Rope,
    /// The revision before `history[0]`.
    first: Revision,
    history: Vec<Entry>,
    /// The most entries `history` keeps, if bounded.
    limit: Option<usize>,
    stacks: HashMap<Actor, Stacks>,
    storage: Option<Storage>,
    saved: Revision,
    /// The text as it was opened or saved, and whether the text differed
    /// from it at a revision (`is_dirty`).
    saved_text: Rope,
    dirty: std::cell::Cell<Option<(Revision, bool)>>,
    /// Its own, never another's (`fresh_id`).
    id: u64,
    /// Who waits for the next change (`wake_on_change`).
    waiting: Vec<std::task::Waker>,
}

/// The most wakers a document keeps before waking them all.
const MAX_WAITING: usize = 64;

impl Drop for Document {
    fn drop(&mut self) {
        for w in self.waiting.drain(..) {
            w.wake();
        }
    }
}

/// An id no text of this process had before: documents and other texts
/// (an editor's presentations) take theirs from it, so an id remembered
/// past a text's end never names another.
pub fn fresh_id() -> u64 {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
}

/// What opening a document found in its journal.
#[derive(Debug, PartialEq, Eq)]
pub enum Recovery {
    /// No journal, or nothing in it beyond the file.
    Clean,
    /// Unsaved transactions replayed; `torn` when a partial last record was
    /// discarded.
    Replayed { transactions: usize, torn: bool },
}

#[derive(Debug)]
pub enum OpenError {
    Io(io::Error),
    NotUtf8,
    /// The file changed outside Techne since unsaved edits were journaled;
    /// the journal is left in place.
    JournalMismatch,
    /// The journal is not one Techne can read; it is left in place.
    BadJournal,
}

display!(
    OpenError,
    self,
    f,
    match self {
        OpenError::Io(e) => e.fmt(f),
        OpenError::NotUtf8 => write!(f, "the file is not UTF-8"),
        OpenError::JournalMismatch => write!(f, "the file changed since its unsaved edits were journaled"),
        OpenError::BadJournal => write!(f, "the journal is unreadable"),
    }
);

impl From<io::Error> for OpenError {
    fn from(e: io::Error) -> Self {
        OpenError::Io(e)
    }
}

/// Conflict identity captured under the journal lock when `open_with_journal`
/// returns `OpenError::JournalMismatch`.
#[derive(Debug, Clone)]
pub struct JournalConflict {
    pub journal_path: PathBuf,
    pub digest: String,
    pub has_base_text: bool,
}

thread_local! {
    static LAST_CONFLICT: std::cell::RefCell<Option<JournalConflict>> = const { std::cell::RefCell::new(None) };
}

/// Take the conflict identity recorded under the lock by the most recent
/// `OpenError::JournalMismatch` on this thread, if any.
pub fn take_last_journal_conflict() -> Option<JournalConflict> {
    LAST_CONFLICT.with(|c| c.borrow_mut().take())
}

/// Text reconstructed by replaying a journal against its stored base snapshot.
#[derive(Debug, Clone)]
pub struct RecoveredJournal {
    pub path: Option<String>,
    pub base_text: String,
    pub recovered_text: String,
    pub tx_count: usize,
    pub torn: bool,
}

/// Replay `records` starting from `base_text` at `base_revision`.
fn replay_on_base(base_text: &str, base_revision: Revision, records: &[Record]) -> Result<(String, usize), OpenError> {
    let mut doc = Document::new(base_text);
    doc.first = base_revision;
    doc.saved = base_revision;
    let mut tx_count = 0;
    for record in records {
        if let Record::Tx { tx, kind } = record {
            doc.replay(tx.clone(), *kind).map_err(|_| OpenError::BadJournal)?;
            tx_count += 1;
        }
    }
    Ok((doc.text.to_string(), tx_count))
}

impl Document {
    /// An in-memory document, not stored anywhere.
    pub fn new(text: &str) -> Document {
        let text = Rope::from_str(text);
        let saved_text = text.clone();
        Document {
            text,
            first: 0,
            history: Vec::new(),
            limit: None,
            stacks: HashMap::new(),
            storage: None,
            saved: 0,
            saved_text,
            dirty: Default::default(),
            id: fresh_id(),
            waiting: Vec::new(),
        }
    }

    /// Wake `waker` at the next change of the text, or when the document
    /// goes: whoever follows the document (a language server's copy of
    /// it) waits for that instead of asking every so often whether the
    /// revision moved. Woken once; ask again to go on waiting.
    pub fn wake_on_change(&mut self, waker: &std::task::Waker) {
        if self.waiting.iter().any(|w| w.will_wake(waker)) {
            return;
        }
        // A waiter that went (its task cancelled) leaves its waker here;
        // past a few, they are all woken early, which costs a waiter
        // only a look at the revision and asking again.
        if self.waiting.len() >= MAX_WAITING {
            for w in self.waiting.drain(..) {
                w.wake();
            }
        }
        self.waiting.push(waker.clone());
    }

    /// Open `path` (empty if it does not exist), recording edits in
    /// `journal_path`. Unsaved edits a previous session journaled are
    /// replayed.
    pub fn open(path: &Path, journal_path: &Path) -> Result<(Document, Recovery), OpenError> {
        // Own the journal before reading or repairing it, including its tail.
        let journal_path = file_path(journal_path)?;
        let lock = journal::Lock::acquire(&journal_path)?;
        let path = file_path(path)?;
        let bytes = disk_bytes(&path)?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        Document::open_with_journal(Place::File(path), disk_hash, disk_len, text, journal_path, lock, false)
    }

    /// Open a pinned canonical `path` (empty if it does not exist), recording
    /// edits in `journal_path`. Walks every component from `/` with
    /// `O_NOFOLLOW` before and after acquiring the journal lock and never
    /// re-canonicalizes or adopts a different target path.
    pub fn open_pinned(path: &Path, journal_path: &Path) -> Result<(Document, Recovery), OpenError> {
        verify_pinned_path(path, "opening")?;
        let journal_path = file_path(journal_path)?;
        let lock = journal::Lock::acquire(&journal_path)?;
        let bytes = read_pinned_bytes(path, None, "opening")?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        Document::open_with_journal(Place::File(path.to_path_buf()), disk_hash, disk_len, text, journal_path, lock, false)
    }

    /// Open `path` (empty if it does not exist) with `Retention::None`:
    /// edits stay in memory and no journal or lock file is ever created.
    pub fn open_without_journal(path: &Path) -> Result<Document, OpenError> {
        let path = file_path(path)?;
        let bytes = disk_bytes(&path)?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        let mut doc = Document::new(&text);
        doc.storage = Some(Storage {
            place: Place::File(path),
            journal: None,
            fence: journal::Fence::current(),
            disk_hash,
            disk_len,
            decoded: false,
            location_gen: 0,
        });
        Ok(doc)
    }

    /// Open a pinned canonical `path` with `Retention::None` via
    /// directory-handle-relative no-follow open, never adopting a different
    /// target path.
    pub fn open_without_journal_pinned(path: &Path) -> Result<Document, OpenError> {
        let bytes = read_pinned_bytes(path, None, "opening")?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        let mut doc = Document::new(&text);
        doc.storage = Some(Storage {
            place: Place::File(path.to_path_buf()),
            journal: None,
            fence: journal::Fence::current(),
            disk_hash,
            disk_len,
            decoded: false,
            location_gen: 0,
        });
        Ok(doc)
    }

    /// Open the file elsewhere called `name`, whose bytes (`None` if there
    /// is no file) were read there, recording edits in `journal_path` and
    /// replaying those a previous session journaled, as `open` does.
    pub fn open_remote(name: &str, bytes: Option<Vec<u8>>, journal_path: &Path) -> Result<(Document, Recovery), OpenError> {
        let journal_path = file_path(journal_path)?;
        let lock = journal::Lock::acquire(&journal_path)?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        Document::open_with_journal(Place::Remote(name.to_string()), disk_hash, disk_len, text, journal_path, lock, false)
    }

    /// Open the file elsewhere called `name` with `Retention::None`: edits
    /// stay in memory and no journal or lock file is ever created.
    pub fn open_remote_without_journal(name: &str, bytes: Option<Vec<u8>>) -> Result<Document, OpenError> {
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        let mut doc = Document::new(&text);
        doc.storage = Some(Storage {
            place: Place::Remote(name.to_string()),
            journal: None,
            fence: journal::Fence::current(),
            disk_hash,
            disk_len,
            decoded: false,
            location_gen: 0,
        });
        Ok(doc)
    }

    /// Open a document whose stored bytes `raw_bytes` (`None` if the file
    /// does not exist yet) have already been decoded into `text`.
    /// `disk_hash` is computed from `raw_bytes` (the stored representation),
    /// while any journal tracks `text` (the plaintext). When `journal_path`
    /// is `None`, the document uses `Retention::None` and never creates or
    /// reads any journal or lock file.
    ///
    /// For local files, `place` must already be a pinned canonical path: it is
    /// never re-resolved or replaced, and its components and exact stored bytes
    /// are revalidated via directory-handle-relative no-follow opens bounded by
    /// `raw_bytes.len()` both before and after acquiring journal ownership.
    pub fn open_decoded(
        place: Place,
        raw_bytes: Option<&[u8]>,
        text: String,
        journal_path: Option<&Path>,
    ) -> Result<(Document, Recovery), OpenError> {
        let disk_hash = raw_bytes.map(journal::hash);
        let disk_len = raw_bytes.map(|b| b.len() as u64);
        match journal_path {
            None => {
                if let Place::File(p) = &place {
                    verify_pinned_bytes(p, raw_bytes, "decoding")?;
                }
                let mut doc = Document::new(&text);
                doc.storage = Some(Storage {
                    place,
                    journal: None,
                    fence: journal::Fence::current(),
                    disk_hash,
                    disk_len,
                    decoded: true,
                    location_gen: 0,
                });
                Ok((doc, Recovery::Clean))
            }
            Some(jp) => {
                if let Place::File(p) = &place {
                    verify_pinned_bytes(p, raw_bytes, "decoding")?;
                }
                let jp = file_path(jp)?;
                let lock = journal::Lock::acquire(&jp)?;
                if let Place::File(p) = &place {
                    verify_pinned_bytes(p, raw_bytes, "decoding")?;
                }
                Document::open_with_journal(place, disk_hash, disk_len, text, jp, lock, true)
            }
        }
    }

    /// Reconstruct the unsaved text in `journal_path` by replaying its
    /// transactions on its stored base snapshot, without modifying disk.
    /// Returns `Ok(None)` when the journal does not exist or has no stored
    /// base snapshot (legacy v1/v2 journals or files over `MAX_BASE_SNAPSHOT`).
    pub fn recover_journal_text(journal_path: &Path) -> Result<Option<RecoveredJournal>, OpenError> {
        let Some(found) = journal::read(journal_path)? else {
            return Ok(None);
        };
        let Some(meta) = found.meta else {
            return Ok(None);
        };
        let Some(base_text) = meta.base_text else {
            return Ok(None);
        };
        let (recovered_text, tx_count) = replay_on_base(&base_text, found.base_revision, &found.records)?;
        Ok(Some(RecoveredJournal { path: Some(meta.path), base_text, recovered_text, tx_count, torn: found.torn }))
    }

    /// Open a pinned canonical `path`, discarding any existing journal at
    /// `journal_path` and starting a clean lazy journal from the file on disk.
    ///
    /// Refuses symlinks, non-regular files, and files that are not journals.
    /// When `expected_digest` is provided, verifies under the journal lock that
    /// the on-disk journal bytes still match that digest before discarding.
    pub fn open_pinned_discarding_journal(path: &Path, journal_path: &Path, expected_digest: Option<&str>) -> Result<Document, OpenError> {
        verify_pinned_path(path, "opening")?;
        // Check leaf without following symlinks before locking or modifying.
        let _ = journal::read_regular_no_follow(journal_path)?;
        let journal_path = file_path(journal_path)?;
        let lock = journal::Lock::acquire(&journal_path)?;
        let existing = journal::read_regular_no_follow(&journal_path)?;
        if let Some(ref raw) = existing {
            if !journal::has_magic(raw) {
                return Err(OpenError::Io(io::Error::other("refusing to discard a file that is not an edit journal")));
            }
            if let Some(exp) = expected_digest
                && journal::hex_hash(raw) != exp
            {
                return Err(OpenError::Io(io::Error::other("the journal changed since the conflict was reported; open the file again")));
            }
        } else if expected_digest.is_some() {
            return Err(OpenError::Io(io::Error::other("the journal changed since the conflict was reported; open the file again")));
        }
        let bytes = read_pinned_bytes(path, None, "opening")?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        let hash = journal::hash(text.as_bytes());
        let place = Place::File(path.to_path_buf());
        let meta = journal::Meta::new(place.display_path(), &text);
        let mut doc = Document::new(&text);
        let journal = Journal::open_lazy(&journal_path, 0, &hash, Some(meta), &[], lock)?;
        doc.storage = Some(Storage {
            place,
            journal: Some(JournalState { path: journal_path, journal }),
            fence: journal::Fence::current(),
            disk_hash,
            disk_len,
            decoded: false,
            location_gen: 0,
        });
        Ok(doc)
    }

    /// Open a pinned canonical `path`, replaying the stale journal's stored
    /// base snapshot and applying the recovered text as a single unsaved edit
    /// on top of the current file on disk (so saving writes it cleanly and undo
    /// reverts to the file on disk).
    ///
    /// Replaces the old journal atomically with the new base and replacement
    /// transaction under one lock and fence, so a failure before publication
    /// leaves the original journal intact. When `expected_digest` is provided,
    /// verifies under the lock that the journal has not changed since the
    /// conflict was reported.
    pub fn open_pinned_recovering_journal(
        path: &Path,
        journal_path: &Path,
        actor: &Actor,
        expected_digest: Option<&str>,
    ) -> Result<Document, OpenError> {
        verify_pinned_path(path, "opening")?;
        let _ = journal::read_regular_no_follow(journal_path)?;
        let journal_path = file_path(journal_path)?;
        let lock = journal::Lock::acquire(&journal_path)?;
        if let Some(exp) = expected_digest {
            let raw = journal::read_regular_no_follow(&journal_path)?.ok_or_else(|| {
                OpenError::Io(io::Error::other("the journal changed since the conflict was reported; open the file again"))
            })?;
            if journal::hex_hash(&raw) != exp {
                return Err(OpenError::Io(io::Error::other("the journal changed since the conflict was reported; open the file again")));
            }
        }
        let recovered = Self::recover_journal_text(&journal_path)?.ok_or(OpenError::JournalMismatch)?;
        let bytes = read_pinned_bytes(path, None, "opening")?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        let disk_len = bytes.as_ref().map(|b| b.len() as u64);
        let text = String::from_utf8(bytes.unwrap_or_default()).map_err(|_| OpenError::NotUtf8)?;
        let hash = journal::hash(text.as_bytes());
        let place = Place::File(path.to_path_buf());
        let meta = journal::Meta::new(place.display_path(), &text);
        let mut doc = Document::new(&text);
        let pending_tx = if recovered.recovered_text != text {
            let tx = doc.edit(actor, [(0..doc.len(), recovered.recovered_text)]).expect("whole text is a valid range");
            doc.check(&tx).map_err(|e| OpenError::Io(io::Error::other(e.to_string())))?;
            Some(tx)
        } else {
            None
        };
        let records: Vec<Record> = pending_tx.iter().map(|tx| Record::Tx { tx: tx.clone(), kind: Kind::Edit }).collect();
        let journal = Journal::open_lazy(&journal_path, 0, &hash, Some(meta), &records, lock)?;
        if let Some(tx) = pending_tx {
            doc.commit(tx, Kind::Edit);
        }
        doc.storage = Some(Storage {
            place,
            journal: Some(JournalState { path: journal_path, journal }),
            fence: journal::Fence::current(),
            disk_hash,
            disk_len,
            decoded: false,
            location_gen: 0,
        });
        Ok(doc)
    }

    fn open_with_journal(
        place: Place,
        disk_hash: Option<journal::Hash>,
        disk_len: Option<u64>,
        text: String,
        journal_path: PathBuf,
        lock: journal::Lock,
        decoded: bool,
    ) -> Result<(Document, Recovery), OpenError> {
        LAST_CONFLICT.with(|c| *c.borrow_mut() = None);
        let hash = journal::hash(text.as_bytes());
        let meta = journal::Meta::new(place.display_path(), &text);
        let mut doc = Document::new(&text);
        let mut unsaved = Vec::new();
        let recovery = match journal::read_with_digest(&journal_path)? {
            None => Recovery::Clean,
            Some((found, found_digest)) => {
                // Replay from the journal's base, or from the last save that
                // completed (the file then holds that save's text).
                let start = found.records.iter().rposition(|r| matches!(r, Record::Saving { hash: h } if *h == hash));
                let (skip, first) = match start {
                    Some(i) => (i + 1, found.base_revision + count_tx(&found.records[..i]) as u64),
                    None if found.base_hash == hash => (0, found.base_revision),
                    // No unsaved edits: the file changed elsewhere is the text.
                    None if count_tx(&found.records) == 0 => (found.records.len(), found.base_revision),
                    None => {
                        // If the journal stored its base snapshot, check whether
                        // the edits already match the current disk text, or (when
                        // no Saving marker intervened) were a net no-op back to
                        // the original base (e.g. edited then undone).
                        let has_saving = found.records.iter().any(|r| matches!(r, Record::Saving { .. }));
                        let net_clean = found
                            .meta
                            .as_ref()
                            .and_then(|m| m.base_text.as_deref())
                            .and_then(|base| replay_on_base(base, found.base_revision, &found.records).ok())
                            .is_some_and(|(replayed, _)| {
                                let rh = journal::hash(replayed.as_bytes());
                                rh == hash || (!has_saving && rh == found.base_hash)
                            });
                        if net_clean {
                            (found.records.len(), found.base_revision)
                        } else {
                            let has_base_text = found.meta.as_ref().is_some_and(|m| m.base_text.is_some());
                            LAST_CONFLICT.with(|c| {
                                *c.borrow_mut() =
                                    Some(JournalConflict { journal_path: journal_path.clone(), digest: found_digest, has_base_text });
                            });
                            return Err(OpenError::JournalMismatch);
                        }
                    }
                };
                doc.first = first;
                doc.saved = first;
                for record in found.records.into_iter().skip(skip) {
                    if let Record::Tx { tx, kind } = &record {
                        doc.replay(tx.clone(), *kind).map_err(|_| OpenError::BadJournal)?;
                        unsaved.push(record);
                    }
                }
                match (unsaved.len(), found.torn) {
                    (0, false) => Recovery::Clean,
                    (transactions, torn) => Recovery::Replayed { transactions, torn },
                }
            }
        };
        // Start a fresh lazy journal from the file: clean opens leave no
        // journal file on disk; recovered edits stay unsaved on disk right away.
        let journal = Journal::open_lazy(&journal_path, doc.first, &hash, Some(meta), &unsaved, lock)?;
        doc.storage = Some(Storage {
            place,
            journal: Some(JournalState { path: journal_path, journal }),
            fence: journal::Fence::current(),
            disk_hash,
            disk_len,
            decoded,
            location_gen: 0,
        });
        Ok((doc, recovery))
    }

    pub fn text(&self) -> &Rope {
        &self.text
    }

    /// Identifies the document: no other of this process has or had it.
    pub fn id(&self) -> u64 {
        self.id
    }

    pub fn len(&self) -> usize {
        self.text.len_bytes()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn revision(&self) -> Revision {
        self.first + self.history.len() as u64
    }

    /// The local file the document is stored in.
    pub fn path(&self) -> Option<&Path> {
        match self.place()? {
            Place::File(path) => Some(path),
            Place::Remote(_) => None,
        }
    }

    /// Where the document is stored, if anywhere.
    pub fn place(&self) -> Option<&Place> {
        self.storage.as_ref().map(|s| &s.place)
    }

    /// How a stored document's unsaved edits are retained, or `None` for
    /// an in-memory document with no storage.
    pub fn retention(&self) -> Option<Retention> {
        self.storage.as_ref().map(|s| if s.journal.is_some() { Retention::Journal } else { Retention::None })
    }

    /// Whether the document records transactions in a disk journal.
    pub fn has_journal(&self) -> bool {
        self.storage.as_ref().is_some_and(|s| s.journal.is_some())
    }

    /// Whether the document's text was decoded from stored bytes via a codec.
    pub fn is_decoded(&self) -> bool {
        self.storage.as_ref().is_some_and(|s| s.decoded)
    }

    /// Whether the text differs from what was opened or saved: edits
    /// undone back to it, it is not, as in Emacs.
    pub fn is_dirty(&self) -> bool {
        let rev = self.revision();
        if self.saved == rev {
            return false;
        }
        if let Some((at, dirty)) = self.dirty.get()
            && at == rev
        {
            return dirty;
        }
        let dirty = self.text.len_bytes() != self.saved_text.len_bytes() || self.text != self.saved_text;
        self.dirty.set(Some((rev, dirty)));
        dirty
    }

    /// Keep at most `revisions` of the history from now on (a log's, whose
    /// text is generated), or all of it (`None`). Older revisions are
    /// forgotten: positions and edits made against them are refused
    /// (`RebaseError::Forgotten`), and undo and redo no longer reach the
    /// units that began there. Refused for a document with a journal,
    /// whose replay could not group its undo as forgetting did.
    pub fn limit_history(&mut self, revisions: Option<usize>) -> Result<(), &'static str> {
        if self.has_journal() {
            return Err("a document with a journal keeps its history");
        }
        self.limit = revisions;
        self.forget_beyond_limit();
        Ok(())
    }

    fn forget_beyond_limit(&mut self) {
        let Some(excess) = self.limit.and_then(|l| self.history.len().checked_sub(l)).filter(|&n| n > 0) else { return };
        self.history.drain(..excess);
        self.first += excess as u64;
        let keep = |units: &mut Vec<Unit>| {
            units.retain(|u| u.start >= excess);
            units.iter_mut().for_each(|u| *u = u.start - excess..u.end - excess);
        };
        for s in self.stacks.values_mut() {
            keep(&mut s.undo);
            keep(&mut s.redo);
        }
        self.stacks.retain(|_, s| !s.undo.is_empty() || !s.redo.is_empty());
    }

    /// The history entries after `rev`, oldest first.
    pub fn entries_since(&self, rev: Revision) -> Option<&[Entry]> {
        let i = rev.checked_sub(self.first)? as usize;
        self.history.get(i..)
    }

    /// The text as it was at `rev`: the text now, the changes since
    /// reverted, newest first. `None` when `rev` is no longer in the
    /// history. A rope's clone shares its nodes, so this costs the
    /// changes since, not the text's size.
    pub fn text_at(&self, rev: Revision) -> Option<Rope> {
        let mut text = self.text.clone();
        for e in self.entries_since(rev)?.iter().rev() {
            e.inverse.apply(&mut text);
        }
        Some(text)
    }

    /// Where `pos` at revision `rev` is now, and whether the text around it
    /// was deleted since. `None` when `rev` is no longer in the history, or
    /// `pos` was not a position in the text then.
    pub fn map_pos(&self, pos: usize, assoc: Assoc, rev: Revision) -> Option<(usize, bool)> {
        let entries = self.entries_since(rev)?;
        if pos > entries.first().map_or(self.len(), |e| e.changes.len_before()) {
            return None;
        }
        entries.iter().try_fold((pos, false), |(p, deleted), e| {
            let (q, d) = e.changes.map(p, assoc);
            Some((q, deleted || d))
        })
    }

    /// A transaction against the current revision that makes the edits.
    pub fn edit<I, S>(&self, actor: &Actor, edits: I) -> Result<Transaction, crate::change::EditError>
    where
        I: IntoIterator<Item = (Range<usize>, S)>,
        S: Into<String>,
    {
        Ok(Transaction {
            base: self.revision(),
            actor: actor.clone(),
            changes: ChangeSet::from_edits(self.len(), edits)?,
            group: Group::New,
            operation: None,
        })
    }

    pub fn apply(&mut self, tx: Transaction) -> Result<Revision, ApplyError> {
        self.check(&tx)?;
        if let Some(j) = self.storage.as_mut().and_then(|s| s.journal.as_mut()) {
            j.journal.append(&Record::Tx { tx: tx.clone(), kind: Kind::Edit }).map_err(ApplyError::Journal)?;
        }
        self.commit(tx, Kind::Edit);
        Ok(self.revision())
    }

    /// The transaction moved past every revision since its base.
    pub fn rebase(&self, mut tx: Transaction) -> Result<Transaction, RebaseError> {
        let later = self.entries_since(tx.base).ok_or(RebaseError::Forgotten { base: tx.base })?;
        tx.changes =
            moved_past(tx.changes, later, &self.text, &tx.actor, Assoc::After).map_err(|actors| RebaseError::Conflict { actors })?;
        tx.base = self.revision();
        Ok(tx)
    }

    /// Where `actor`'s unit that undo would reverse starts (the revision
    /// before it): identifies the unit, so that whoever made it through
    /// another view (a lens) can check it is still the one undo takes.
    pub fn undo_top(&self, actor: &Actor) -> Option<Revision> {
        self.stacks.get(actor)?.undo.last().map(|u| self.first + u.start as u64)
    }

    /// The same for the unit redo would make again.
    pub fn redo_top(&self, actor: &Actor) -> Option<Revision> {
        self.stacks.get(actor)?.redo.last().map(|u| self.first + u.start as u64)
    }

    pub fn undo(&mut self, actor: &Actor) -> Result<Revision, UndoError> {
        self.revert(actor, Kind::Undo, None)
    }

    pub fn redo(&mut self, actor: &Actor) -> Result<Revision, UndoError> {
        self.revert(actor, Kind::Redo, None)
    }

    /// Undo `actor`'s last unit, in `operation`.
    pub fn undo_in(&mut self, actor: &Actor, operation: Option<OperationId>) -> Result<Revision, UndoError> {
        self.revert(actor, Kind::Undo, operation)
    }

    /// Redo `actor`'s last unit undone, in `operation`.
    pub fn redo_in(&mut self, actor: &Actor, operation: Option<OperationId>) -> Result<Revision, UndoError> {
        self.revert(actor, Kind::Redo, operation)
    }

    /// Undo `op`'s changes (doc/operations.md, "Undo of an operation"), in
    /// `operation`, as the actor they were made as, which must be one (an
    /// accepted proposal's are its grant's): they must be that actor's
    /// latest undo units, one or several, holding no other operation's
    /// changes. Each unit is undone as `undo` undoes one, newest first,
    /// each a revision of its own; all are recorded in one write before
    /// any is applied, so a journal failure leaves the text as it was.
    pub fn undo_operation(&mut self, op: OperationId, operation: Option<OperationId>) -> Result<Revision, UndoError> {
        let actor = self.operation_actor(op)?;
        let actor = &actor;
        let steps = self.operation_undo(actor, op, operation)?;
        if let Some(j) = self.storage.as_mut().and_then(|s| s.journal.as_mut()) {
            let records: Vec<_> = steps.iter().map(|tx| Record::Tx { tx: tx.clone(), kind: Kind::Undo }).collect();
            j.journal.append_all(&records).map_err(|e| UndoError::Apply(ApplyError::Journal(e)))?;
        }
        for tx in steps {
            self.stacks.get_mut(actor).expect("actor has stacks").undo.pop();
            self.commit(tx, Kind::Undo);
        }
        Ok(self.revision())
    }

    /// Whether `undo_operation` would undo `op`'s changes, and why not,
    /// changing nothing: the number of units it would undo.
    pub fn check_undo_operation(&self, op: OperationId) -> Result<usize, UndoError> {
        let actor = self.operation_actor(op)?;
        self.operation_undo(&actor, op, None).map(|steps| steps.len())
    }

    /// The one actor `op`'s changes were made as. An operation that undid
    /// changes is refused: undoing only its edits would leave those undone.
    fn operation_actor(&self, op: OperationId) -> Result<Actor, UndoError> {
        let mut actors: Vec<Actor> = Vec::new();
        let mut undid = false;
        for e in self.history.iter().filter(|e| e.operation == Some(op)) {
            undid |= e.kind == Kind::Undo;
            if !actors.contains(&e.actor) {
                actors.push(e.actor.clone());
            }
        }
        match actors.len() {
            0 => Err(UndoError::Nothing),
            _ if undid => Err(UndoError::Undid),
            1 => Ok(actors.pop().expect("one")),
            _ => Err(UndoError::Actors { actors }),
        }
    }

    /// `actor`'s undo units holding `op`'s changes, newest first: the top
    /// of its stack, or why they are not.
    fn operation_units(&self, actor: &Actor, op: OperationId) -> Result<Vec<Unit>, UndoError> {
        let ours = |i: usize| self.history[i].operation == Some(op);
        let undo = self.stacks.get(actor).map_or(&[][..], |s| s.undo.as_slice());
        let mut units = Vec::new();
        let mut below = None;
        for unit in undo.iter().rev() {
            match unit.clone().filter(|&i| ours(i)).count() {
                0 => {
                    below = Some(unit.clone());
                    break;
                }
                n if n < unit.len() => {
                    let other = unit.clone().map(|i| self.history[i].operation).find(|o| *o != Some(op)).flatten();
                    return Err(UndoError::Joined { operation: other });
                }
                _ => units.push(unit.clone()),
            }
        }
        // Its changes undo could reverse: not those its undo made.
        let covered: usize = units.iter().map(|u| u.len()).sum();
        let all = self.history.iter().filter(|e| &e.actor == actor && e.operation == Some(op) && e.kind != Kind::Undo).count();
        if covered < all {
            return Err(match below {
                Some(u) => UndoError::Later { operation: self.history[u.end - 1].operation },
                None => UndoError::Nothing,
            });
        }
        if units.is_empty() {
            return Err(UndoError::Nothing);
        }
        Ok(units)
    }

    /// The transactions undoing `op`'s units, each against the revision
    /// the one before makes, or why it cannot be undone.
    fn operation_undo(&self, actor: &Actor, op: OperationId, operation: Option<OperationId>) -> Result<Vec<Transaction>, UndoError> {
        let mut head = self.text.clone();
        let mut done: Vec<Entry> = Vec::new();
        let mut steps = Vec::new();
        for unit in self.operation_units(actor, op)? {
            let inverse = self.history[unit.clone()]
                .iter()
                .rev()
                .map(|e| e.inverse.clone())
                .reduce(|a, b| a.compose(&b))
                .expect("units are not empty");
            // Past every change since the unit, the undoing of those above it too.
            let later: Vec<Entry> = self.history[unit.end..].iter().chain(&done).cloned().collect();
            let changes = moved_past(inverse, &later, &head, actor, Assoc::Before).map_err(|actors| UndoError::Conflict { actors })?;
            let inverse = changes.invert(&head);
            changes.apply(&mut head);
            steps.push(Transaction {
                base: self.revision() + steps.len() as u64,
                actor: actor.clone(),
                changes: changes.clone(),
                group: Group::New,
                operation,
            });
            done.push(Entry { actor: actor.clone(), operation, kind: Kind::Undo, changes, inverse });
        }
        Ok(steps)
    }

    /// Where the change that made revision `rev` is in the text now: the
    /// ranges it wrote, moved past the changes since (a deletion is an
    /// empty range). `None` when `rev` is not a change in the history.
    pub fn change_ranges(&self, rev: Revision) -> Option<Vec<Range<usize>>> {
        let i = rev.checked_sub(self.first + 1)? as usize;
        let e = self.history.get(i)?;
        let later = &self.history[i + 1..];
        // What it wrote is what its inverse replaces, in the text after it.
        Some(
            e.inverse
                .edits()
                .map(|(r, _)| {
                    let start = later.iter().fold(r.start, |p, l| l.changes.map_pos(p, Assoc::After));
                    let end = later.iter().fold(r.end, |p, l| l.changes.map_pos(p, Assoc::Before));
                    start..end.max(start)
                })
                .collect(),
        )
    }

    /// The revision the change that last wrote the character at `pos`
    /// made; `None` when no change in the history wrote it.
    pub fn last_change_at(&self, pos: usize) -> Option<Revision> {
        let mut p = pos.min(self.len());
        for (i, e) in self.history.iter().enumerate().rev() {
            let wrote = e.inverse.edits().any(|(r, _)| r.start <= p && p < r.end);
            if wrote {
                return Some(self.first + i as u64 + 1);
            }
            // Where it was before that change: after text the change
            // deleted there, which its inverse puts back.
            p = e.inverse.map_pos(p, Assoc::After);
        }
        None
    }

    /// The operation the change that made revision `rev` was made in:
    /// `None` when `rev` is not a revision in the history, `Some(None)`
    /// when that change was made in none.
    pub fn operation_at(&self, rev: Revision) -> Option<Option<OperationId>> {
        let i = rev.checked_sub(self.first + 1)? as usize;
        self.history.get(i).map(|e| e.operation)
    }

    /// Save atomically, refusing to overwrite an external change.
    pub fn save(&mut self) -> Result<(), SaveError> {
        self.save_with(SaveMode::IfUnchanged)
    }

    /// Write the text to its file, following the target resolved at open.
    /// `Overwrite` explicitly permits replacing externally changed text.
    pub fn save_with(&mut self, mode: SaveMode) -> Result<(), SaveError> {
        if self.is_decoded() {
            return Err(io::Error::other("a decoded document must be saved through its codec").into());
        }
        let rev = self.revision();
        let bytes = self.text.to_string().into_bytes();
        self.save_encoded_at(mode, rev, &bytes)
    }

    /// Write `encoded_bytes` (the stored representation of the document's text
    /// at `revision`) to its local file, checking the stored bytes on disk
    /// against `disk_hash` when `mode == SaveMode::IfUnchanged`.
    ///
    /// For journaled documents, the disk check, `Saving` record (with the
    /// plaintext hash of `revision`), atomic file write, and journal
    /// checkpoint execute under one revocation fence, preserving any edits
    /// made after `revision` while encoding asynchronously. For
    /// `Retention::None` documents, no journal or lock file is touched and
    /// written files use mode `0o600` (both new files and replacements).
    pub fn save_encoded_at(&mut self, mode: SaveMode, revision: Revision, encoded_bytes: &[u8]) -> Result<(), SaveError> {
        let head = self.revision();
        if revision > head {
            return Err(io::Error::other("the saved revision is ahead of the document").into());
        }
        if revision < self.saved {
            return Err(io::Error::other("a newer revision was already saved").into());
        }
        let saved_text = if revision == head {
            self.text.clone()
        } else {
            self.text_at(revision).ok_or_else(|| io::Error::other("the saved revision is no longer in history"))?
        };
        let text_hash = journal::hash(saved_text.to_string().as_bytes());
        let encoded_hash = journal::hash(encoded_bytes);
        let s = self.storage.as_mut().ok_or_else(|| io::Error::other("the document has no file"))?;
        let Place::File(path) = &s.place else {
            return Err(io::Error::other("a remote document is saved through its endpoint").into());
        };
        let (dir_fd, leaf) = open_pinned_parent_dir(path, "saving")?;
        let expected_disk_hash = s.disk_hash;
        let expected_disk_len = s.disk_len;
        let check = || -> Result<(), SaveError> {
            match open_leaf_in_dir(&dir_fd, &leaf, "saving")? {
                Some(file) => {
                    if mode == SaveMode::IfUnchanged {
                        let (Some(expected_hash), Some(expected_len)) = (expected_disk_hash, expected_disk_len) else {
                            let kind = file.metadata()?.file_type();
                            if kind.is_dir() {
                                return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory").into());
                            }
                            if !kind.is_file() {
                                return Err(io::Error::other("not a regular file").into());
                            }
                            return Err(SaveError::ChangedOnDisk);
                        };
                        if !regular_file_matches_digest(file, expected_len, expected_hash)? {
                            return Err(SaveError::ChangedOnDisk);
                        }
                    } else {
                        let kind = file.metadata()?.file_type();
                        if kind.is_dir() {
                            return Err(io::Error::new(io::ErrorKind::IsADirectory, "is a directory").into());
                        }
                        if !kind.is_file() {
                            return Err(io::Error::other("not a regular file").into());
                        }
                    }
                }
                None => {
                    if mode == SaveMode::IfUnchanged && expected_disk_hash.is_some() {
                        return Err(SaveError::ChangedOnDisk);
                    }
                }
            }
            Ok(())
        };
        let write_target = |private: bool| -> Result<(), SaveError> {
            let no_clobber = mode == SaveMode::IfUnchanged && expected_disk_hash.is_none();
            let res = journal::write_atomically_in_dir(&dir_fd, &leaf, encoded_bytes, private, private && !no_clobber, no_clobber);
            match res {
                Ok(()) => Ok(()),
                Err(e) if no_clobber && e.kind() == io::ErrorKind::AlreadyExists => Err(SaveError::ChangedOnDisk),
                Err(e) => Err(e.into()),
            }
        };
        let next_meta = Some(journal::Meta::new(path.to_string_lossy().into_owned(), &saved_text.to_string()));
        match &mut s.journal {
            Some(j) => {
                j.journal.save_checked(&j.path, revision, &text_hash, revision != head, next_meta, check, || write_target(false))?;
            }
            None => {
                let _held = s.fence.hold()?;
                check()?;
                write_target(true)?;
            }
        }
        s.disk_hash = Some(encoded_hash);
        s.disk_len = Some(encoded_bytes.len() as u64);
        self.saved = revision;
        self.saved_text = saved_text;
        self.dirty.set(None);
        Ok(())
    }

    /// The document's current location generation, incremented on each `relocate`.
    pub fn location_generation(&self) -> u64 {
        self.storage.as_ref().map_or(0, |s| s.location_gen)
    }

    /// Check that this document's revocation fence has not been revoked.
    pub fn check_fence(&self) -> io::Result<()> {
        if let Some(s) = &self.storage {
            let _held = s.fence.hold()?;
        }
        Ok(())
    }

    /// Prepare to follow the file when it moves to `path`, a true name
    /// (`file_path`'s), its edits to be journaled in `journal_path`: that
    /// journal is locked from now on, so nothing changes between this and
    /// the move. Refused when another writer holds it, or it has edits not
    /// saved, which it is never replaced with. For a `Retention::None`
    /// document, no journal or lock is touched.
    pub fn prepare_relocation(&self, path: &Path, journal_path: &Path) -> io::Result<Relocation> {
        let s = self.storage.as_ref().ok_or_else(|| io::Error::other("the document has no file"))?;
        let Some(j) = &s.journal else {
            return Ok(Relocation { document: self.id, path: path.to_path_buf(), journal: None, lock: None });
        };
        let journal = file_path(journal_path)?;
        let lock = if journal == j.path {
            None
        } else {
            let lock = journal::Lock::acquire(&journal)?;
            if journal::has_unsaved(&journal)? {
                return Err(io::Error::other("a journal of unsaved edits is there; open that file to recover them"));
            }
            Some(lock)
        };
        Ok(Relocation { document: self.id, path: path.to_path_buf(), journal: Some(journal), lock })
    }

    /// Follow the file, moved as `r` prepared: saving writes there from now
    /// on. Its journal moves with the edits not yet saved; an error says it
    /// stayed where it was, which it is written in still.
    pub fn relocate(&mut self, r: Relocation) -> io::Result<()> {
        if r.document != self.id {
            return Err(io::Error::other("the move was prepared for another document"));
        }
        let s = self.storage.as_mut().ok_or_else(|| io::Error::other("the document has no file"))?;
        if !matches!(s.place, Place::File(_)) {
            return Err(io::Error::other("a remote document's file is moved through its endpoint"));
        }
        s.place = Place::File(r.path);
        s.location_gen += 1;
        let display_path = s.place.display_path();
        match (s.journal.as_mut(), r.journal, r.lock) {
            (Some(j), Some(new_path), Some(lock)) => {
                j.journal.move_to(&j.path, &new_path, lock, Some(display_path))?;
                j.path = new_path;
                Ok(())
            }
            _ => Ok(()),
        }
    }

    /// Start saving a remote document: record the save in the journal (a
    /// crash after the file is written finds the file matching it), and
    /// return what to write and the revision the file must still have.
    /// Whoever reaches the file writes it, then calls `end_save`; edits
    /// may come in between. A save that failed, or whose outcome is
    /// unknown, leaves the document modified.
    pub fn begin_save(&mut self) -> Result<PendingSave, SaveError> {
        if self.is_decoded() {
            return Err(io::Error::other("a decoded document must be saved through its codec").into());
        }
        let rev = self.revision();
        let bytes = self.text.to_string().into_bytes();
        self.begin_save_encoded(rev, bytes)
    }

    /// Start saving a remote document whose text at `revision` was encoded
    /// into `encoded_bytes`. Records `Saving` with the plaintext hash in any
    /// journal while sending `encoded_bytes` and expecting `disk_hash` on the
    /// remote host.
    pub fn begin_save_encoded(&mut self, revision: Revision, encoded_bytes: Vec<u8>) -> Result<PendingSave, SaveError> {
        let head = self.revision();
        if revision > head {
            return Err(io::Error::other("the saved revision is ahead of the document").into());
        }
        if revision < self.saved {
            return Err(io::Error::other("a newer revision was already saved").into());
        }
        let saved_text = if revision == head {
            self.text.clone()
        } else {
            self.text_at(revision).ok_or_else(|| io::Error::other("the saved revision is no longer in history"))?
        };
        let text_hash = journal::hash(saved_text.to_string().as_bytes());
        let disk_hash = journal::hash(&encoded_bytes);
        let disk_len = encoded_bytes.len() as u64;
        let s = self.storage.as_mut().ok_or_else(|| io::Error::other("the document has no file"))?;
        if !matches!(s.place, Place::Remote(_)) {
            return Err(io::Error::other("a local document saves itself").into());
        }
        match &mut s.journal {
            Some(j) => {
                j.journal.record_saving_at(&j.path, revision, &text_hash, revision != head)?;
            }
            None => {
                let _held = s.fence.hold()?;
            }
        }
        Ok(PendingSave { bytes: encoded_bytes, base: s.disk_hash, disk_hash, disk_len, text_hash, revision, text: saved_text })
    }

    /// The file now has the text `save` sent: that text is the saved one,
    /// and the journal starts from it, keeping the edits made since. An
    /// error says the journal could not start again; the save is done
    /// all the same, and recovery finds the file matching it.
    pub fn end_save(&mut self, save: PendingSave) -> io::Result<()> {
        let disk_hash = save.disk_hash;
        self.end_save_with_hash(save, disk_hash)
    }

    /// As `end_save`, recording `written_disk_hash` (the stored-bytes hash
    /// acknowledged by the remote endpoint) as the document's `disk_hash`.
    pub fn end_save_with_hash(&mut self, save: PendingSave, written_disk_hash: journal::Hash) -> io::Result<()> {
        if save.revision < self.saved {
            return Err(io::Error::other("a newer revision was already saved"));
        }
        self.saved = save.revision;
        self.saved_text = save.text;
        self.dirty.set(None);
        let s = self.storage.as_mut().ok_or_else(|| io::Error::other("the document has no file"))?;
        s.disk_hash = Some(written_disk_hash);
        s.disk_len = Some(save.disk_len);
        let next_meta = Some(journal::Meta::new(s.place.display_path(), &self.saved_text.to_string()));
        match &mut s.journal {
            Some(j) => j.journal.checkpoint(&j.path, save.revision, &save.text_hash, next_meta),
            None => Ok(()),
        }
    }

    /// The hash of the file's bytes as last read or saved, `None` when it
    /// had none, or the document has no file.
    pub fn disk_hash(&self) -> Option<journal::Hash> {
        self.storage.as_ref().and_then(|s| s.disk_hash)
    }

    /// Whether `raw_bytes` (or `None` when absent on disk) matches the
    /// stored `disk_hash` last read or saved for this document.
    pub fn stored_matches(&self, raw_bytes: Option<&[u8]>) -> bool {
        self.storage.as_ref().is_some_and(|s| raw_bytes.map(journal::hash) == s.disk_hash)
    }

    /// Read the file again if it changed on disk since it was opened or
    /// saved, as an edit by `actor`. Refused while there are unsaved edits.
    /// Returns whether the text changed.
    pub fn reload(&mut self, actor: &Actor) -> Result<bool, ReloadError> {
        self.reload_in(actor, None)
    }

    /// As `reload`, in `operation`.
    pub fn reload_in(&mut self, actor: &Actor, operation: Option<OperationId>) -> Result<bool, ReloadError> {
        if self.is_decoded() {
            return Err(io::Error::other("a decoded document must be reloaded through its codec").into());
        }
        let s = self.storage.as_ref().ok_or_else(|| io::Error::other("the document has no file"))?;
        let Place::File(path) = &s.place else {
            return Err(io::Error::other("a remote document is read through its endpoint").into());
        };
        let bytes = if self.is_dirty() { None } else { read_pinned_bytes(path, None, "reloading")? };
        self.reload_bytes_in(actor, bytes, operation)
    }

    /// As `reload`, with the file's bytes (`None`: there is no file) read
    /// by whoever reaches it.
    pub fn reload_bytes(&mut self, actor: &Actor, bytes: Option<Vec<u8>>) -> Result<bool, ReloadError> {
        self.reload_bytes_in(actor, bytes, None)
    }

    /// As `reload_bytes`, in `operation`.
    pub fn reload_bytes_in(&mut self, actor: &Actor, bytes: Option<Vec<u8>>, operation: Option<OperationId>) -> Result<bool, ReloadError> {
        if self.is_decoded() {
            return Err(io::Error::other("a decoded document must be reloaded through its codec").into());
        }
        if self.is_dirty() {
            return Err(ReloadError::Unsaved);
        }
        self.take_file_text(actor, bytes, operation)
    }

    /// As `reload_bytes_in`, when the stored bytes `raw_bytes` have already
    /// been decoded into `text` by a codec.
    pub fn reload_decoded_in(
        &mut self,
        actor: &Actor,
        raw_bytes: Option<&[u8]>,
        text: String,
        operation: Option<OperationId>,
    ) -> Result<bool, ReloadError> {
        if self.is_dirty() {
            return Err(ReloadError::Unsaved);
        }
        if let Some(s) = &self.storage
            && let Place::File(p) = &s.place
        {
            verify_pinned_bytes(p, raw_bytes, "reloading")?;
        }
        self.take_decoded_text(actor, raw_bytes, text, operation)
    }

    /// Read the file again, its unsaved edits replaced by its text, as
    /// one edit by `actor` in `operation`, which undo takes back; the
    /// journal starts again from the file, as at a reload. Returns
    /// whether the text changed.
    pub fn revert_in(&mut self, actor: &Actor, operation: Option<OperationId>) -> Result<bool, ReloadError> {
        if self.is_decoded() {
            return Err(io::Error::other("a decoded document must be reverted through its codec").into());
        }
        let s = self.storage.as_ref().ok_or_else(|| io::Error::other("the document has no file"))?;
        let Place::File(path) = &s.place else {
            return Err(io::Error::other("a remote document is read through its endpoint").into());
        };
        let bytes = read_pinned_bytes(path, None, "reverting")?;
        self.revert_bytes_in(actor, bytes, operation)
    }

    /// As `revert_in`, with the file's bytes read by whoever reaches it.
    pub fn revert_bytes_in(&mut self, actor: &Actor, bytes: Option<Vec<u8>>, operation: Option<OperationId>) -> Result<bool, ReloadError> {
        if self.is_decoded() {
            return Err(io::Error::other("a decoded document must be reverted through its codec").into());
        }
        self.take_file_text(actor, bytes, operation)
    }

    /// As `revert_bytes_in`, when the stored bytes `raw_bytes` have already
    /// been decoded into `text` by a codec.
    pub fn revert_decoded_in(
        &mut self,
        actor: &Actor,
        raw_bytes: Option<&[u8]>,
        text: String,
        operation: Option<OperationId>,
    ) -> Result<bool, ReloadError> {
        if let Some(s) = &self.storage
            && let Place::File(p) = &s.place
        {
            verify_pinned_bytes(p, raw_bytes, "reverting")?;
        }
        self.take_decoded_text(actor, raw_bytes, text, operation)
    }

    fn take_file_text(&mut self, actor: &Actor, bytes: Option<Vec<u8>>, operation: Option<OperationId>) -> Result<bool, ReloadError> {
        let s = self.storage.as_ref().ok_or_else(|| io::Error::other("the document has no file"))?;
        let disk_hash = bytes.as_ref().map(|b| journal::hash(b));
        if disk_hash == s.disk_hash && !self.is_dirty() {
            return Ok(false);
        }
        let text = String::from_utf8(bytes.clone().unwrap_or_default()).map_err(|_| ReloadError::NotUtf8)?;
        self.take_decoded_text(actor, bytes.as_deref(), text, operation)
    }

    fn take_decoded_text(
        &mut self,
        actor: &Actor,
        raw_bytes: Option<&[u8]>,
        text: String,
        operation: Option<OperationId>,
    ) -> Result<bool, ReloadError> {
        let s = self.storage.as_ref().ok_or_else(|| io::Error::other("the document has no file"))?;
        let disk_hash = raw_bytes.map(journal::hash);
        if disk_hash == s.disk_hash && !self.is_dirty() {
            return Ok(false);
        }
        let hash = journal::hash(text.as_bytes());
        let next_meta = Some(journal::Meta::new(s.place.display_path(), &text));
        let tx = Transaction { operation, ..self.edit(actor, [(0..self.len(), text)]).expect("the whole text is a range of it") };
        // The journal starts again from the file, as at open; first, so
        // that a failure changes nothing.
        let next = self.revision() + 1;
        let s = self.storage.as_mut().expect("checked above");
        if let Some(j) = &mut s.journal {
            j.journal.reset(&j.path, next, &hash, next_meta)?;
        }
        s.disk_hash = disk_hash;
        s.disk_len = raw_bytes.map(|b| b.len() as u64);
        self.commit(tx, Kind::Edit);
        self.saved = self.revision();
        self.saved_text = self.text.clone();
        Ok(true)
    }

    /// Validate a transaction without journaling or applying it.
    pub fn check(&self, tx: &Transaction) -> Result<(), ApplyError> {
        let head = self.revision();
        if tx.base != head {
            return Err(ApplyError::Stale { base: tx.base, head });
        }
        if tx.changes.len_before() != self.len() {
            return Err(ApplyError::Length { expected: self.len(), actual: tx.changes.len_before() });
        }
        let inside = |b: usize| self.text.char_to_byte(self.text.byte_to_char(b)) != b;
        match tx.changes.edits().flat_map(|(r, _)| [r.start, r.end]).find(|&b| inside(b)) {
            Some(at) => Err(ApplyError::Boundary { at }),
            None => Ok(()),
        }
    }

    fn commit(&mut self, tx: Transaction, kind: Kind) {
        let inverse = tx.changes.invert(&self.text);
        tx.changes.apply(&mut self.text);
        let index = self.history.len();
        let extends = kind == Kind::Edit
            && tx.group == Group::Extend
            && self.history.last().is_some_and(|e| e.actor == tx.actor && e.kind == Kind::Edit);
        let stacks = self.stacks.entry(tx.actor.clone()).or_default();
        match kind {
            Kind::Edit => {
                stacks.redo.clear();
                match stacks.undo.last_mut() {
                    Some(unit) if extends && unit.end == index => unit.end += 1,
                    _ => stacks.undo.push(index..index + 1),
                }
            }
            Kind::Undo => stacks.redo.push(index..index + 1),
            Kind::Redo => stacks.undo.push(index..index + 1),
        }
        self.history.push(Entry { actor: tx.actor, operation: tx.operation, kind, changes: tx.changes, inverse });
        self.forget_beyond_limit();
        for w in self.waiting.drain(..) {
            w.wake();
        }
    }

    fn revert(&mut self, actor: &Actor, kind: Kind, operation: Option<OperationId>) -> Result<Revision, UndoError> {
        let stacks = self.stacks.get(actor);
        let unit = match kind {
            Kind::Undo => stacks.and_then(|s| s.undo.last()),
            _ => stacks.and_then(|s| s.redo.last()),
        }
        .cloned()
        .ok_or(UndoError::Nothing)?;
        let inverse =
            self.history[unit.clone()].iter().rev().map(|e| e.inverse.clone()).reduce(|a, b| a.compose(&b)).expect("units are not empty");
        // Restored text goes back before insertions at its position: those
        // came after it was first there.
        let changes = moved_past(inverse, &self.history[unit.end..], &self.text, actor, Assoc::Before)
            .map_err(|actors| UndoError::Conflict { actors })?;
        let tx = Transaction { base: self.revision(), actor: actor.clone(), changes, group: Group::New, operation };
        if let Some(j) = self.storage.as_mut().and_then(|s| s.journal.as_mut()) {
            j.journal.append(&Record::Tx { tx: tx.clone(), kind }).map_err(|e| UndoError::Apply(ApplyError::Journal(e)))?;
        }
        let stacks = self.stacks.get_mut(actor).expect("actor has stacks");
        match kind {
            Kind::Undo => stacks.undo.pop(),
            _ => stacks.redo.pop(),
        };
        self.commit(tx, kind);
        Ok(self.revision())
    }

    /// Apply a journaled transaction, rebuilding the undo stacks as they were.
    fn replay(&mut self, tx: Transaction, kind: Kind) -> Result<(), ApplyError> {
        self.check(&tx)?;
        if kind != Kind::Edit {
            let stacks = self.stacks.entry(tx.actor.clone()).or_default();
            match kind {
                Kind::Undo => stacks.undo.pop(),
                _ => stacks.redo.pop(),
            };
        }
        self.commit(tx, kind);
        Ok(())
    }
}

fn count_tx(records: &[Record]) -> usize {
    records.iter().filter(|r| matches!(r, Record::Tx { .. })).count()
}

/// `changes` moved past `later` (the entries up to `head`, the current
/// text), or the other actors whose edits it conflicts with. Later edits are
/// composed and reduced to what they actually changed, so edits that cancel
/// (an undone change and its undo) do not conflict.
fn moved_past(changes: ChangeSet, later: &[Entry], head: &Rope, actor: &Actor, ties: Assoc) -> Result<ChangeSet, Vec<Actor>> {
    // Composed backwards from `head`, where the text is known, then inverted.
    let Some(back) = later.iter().rev().map(|e| e.inverse.clone()).reduce(|a, b| a.compose(&b)) else {
        return Ok(changes);
    };
    let composed = back.minimized(head).invert(head);
    changes.transform(&composed, ties).map_err(|_| {
        let mut actors: Vec<Actor> = Vec::new();
        for e in later.iter().filter(|e| &e.actor != actor) {
            if !actors.contains(&e.actor) {
                actors.push(e.actor.clone());
            }
        }
        if actors.is_empty() {
            actors.push(actor.clone());
        }
        actors
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn actor(name: &str) -> Actor {
        Arc::from(name)
    }

    fn edit(doc: &mut Document, who: &Actor, range: Range<usize>, text: &str) -> Revision {
        let tx = doc.edit(who, [(range, text)]).unwrap();
        doc.apply(tx).unwrap()
    }

    #[test]
    fn text_at_an_earlier_revision() {
        let mut doc = Document::new("one two");
        let who: Actor = Arc::from("a");
        let first = doc.revision();
        let second = edit(&mut doc, &who, 0..3, "uno");
        edit(&mut doc, &who, 3..3, ",");
        assert_eq!(doc.text_at(first).unwrap().to_string(), "one two");
        assert_eq!(doc.text_at(second).unwrap().to_string(), "uno two");
        assert_eq!(doc.text_at(doc.revision()).unwrap().to_string(), "uno, two");
        assert!(doc.text_at(99).is_none());
    }

    /// A FIFO with no writer would block the reader for ever: it is refused.
    #[test]
    fn only_regular_files_are_opened() {
        let dir = tempfile::tempdir().unwrap();
        let fifo = dir.path().join("fifo");
        rustix::fs::mknodat(rustix::fs::CWD, &fifo, rustix::fs::FileType::Fifo, rustix::fs::Mode::from_raw_mode(0o600), 0).unwrap();
        let journal = dir.path().join("journal");
        assert!(matches!(Document::open(&fifo, &journal), Err(OpenError::Io(e)) if e.to_string() == "not a regular file"));
        assert!(matches!(Document::open(dir.path(), &journal), Err(OpenError::Io(e)) if e.kind() == io::ErrorKind::IsADirectory));
    }

    #[test]
    fn stale_transactions_are_refused_and_rebase() {
        let (me, agent) = (actor("me"), actor("agent"));
        let mut doc = Document::new("hello world");
        let mine = doc.edit(&me, [(0..0, ">> ")]).unwrap();
        edit(&mut doc, &agent, 6..11, "there");
        assert!(matches!(doc.apply(mine.clone()), Err(ApplyError::Stale { base: 0, head: 1 })));
        doc.apply(doc.rebase(mine).unwrap()).unwrap();
        assert_eq!(doc.text().to_string(), ">> hello there");
    }

    /// A log's history keeps its last revisions, undos counted: what is
    /// older, and the text it deleted, is forgotten, with the undo units
    /// that began there; what is kept maps and undoes as before.
    #[test]
    fn a_limited_history_forgets_its_oldest_revisions() {
        let me = actor("me");
        let mut doc = Document::new("");
        doc.limit_history(Some(2)).unwrap();
        for i in 0..4 {
            edit(&mut doc, &me, 0..0, &i.to_string());
        }
        assert_eq!((doc.text().to_string(), doc.revision()), ("3210".into(), 4));
        assert_eq!(doc.entries_since(2).map(<[_]>::len), Some(2));
        assert!(doc.entries_since(1).is_none() && doc.map_pos(0, Assoc::Before, 1).is_none());
        let stale = Transaction {
            base: 1,
            actor: me.clone(),
            changes: ChangeSet::from_edits(3, [(0..0, "x")]).unwrap(),
            group: Group::New,
            operation: None,
        };
        assert!(matches!(doc.rebase(stale), Err(RebaseError::Forgotten { base: 1 })));
        assert_eq!(doc.map_pos(0, Assoc::After, 2), Some((2, false)));
        doc.undo(&me).unwrap();
        assert_eq!(doc.text().to_string(), "210");
        // The undo is a revision too: the one before it was forgotten.
        assert!(matches!(doc.undo(&me), Err(UndoError::Nothing)), "what undo reverses there is forgotten");
        assert_eq!(doc.history.len(), 2);
        // A journal's replay would not forget as it did: refused.
        let dir = tempfile::tempdir().unwrap();
        let (mut stored, _) = Document::open(&dir.path().join("f"), &dir.path().join("j")).unwrap();
        assert!(stored.limit_history(Some(2)).is_err());
    }

    #[test]
    fn undo_steps_around_other_actors() {
        let (me, agent) = (actor("me"), actor("agent"));
        let mut doc = Document::new("ab");
        edit(&mut doc, &me, 1..1, "XYZ");
        edit(&mut doc, &agent, 5..5, "!");
        edit(&mut doc, &agent, 0..0, "<");
        doc.undo(&me).unwrap();
        assert_eq!(doc.text().to_string(), "<ab!");
        doc.redo(&me).unwrap();
        assert_eq!(doc.text().to_string(), "<aXYZb!");
    }

    #[test]
    fn undo_refuses_when_others_touched_the_text() {
        let (me, agent) = (actor("me"), actor("agent"));
        let mut doc = Document::new("ab");
        edit(&mut doc, &me, 1..1, "XYZ");
        edit(&mut doc, &agent, 2..3, "y");
        let before = doc.text().to_string();
        match doc.undo(&me) {
            Err(UndoError::Conflict { actors }) => assert_eq!(actors, [agent]),
            other => panic!("expected a conflict, got {other:?}"),
        }
        assert_eq!(doc.text().to_string(), before);
    }

    #[test]
    fn undo_units_group_and_undo_in_order() {
        let me = actor("me");
        let mut doc = Document::new("");
        for (i, c) in "abc".chars().enumerate() {
            let mut tx = doc.edit(&me, [(i..i, c.to_string())]).unwrap();
            tx.group = if i == 0 { Group::New } else { Group::Extend };
            doc.apply(tx).unwrap();
        }
        edit(&mut doc, &me, 3..3, " d");
        doc.undo(&me).unwrap();
        assert_eq!(doc.text().to_string(), "abc");
        doc.undo(&me).unwrap();
        assert_eq!(doc.text().to_string(), "");
        assert!(matches!(doc.undo(&me), Err(UndoError::Nothing)));
        doc.redo(&me).unwrap();
        doc.redo(&me).unwrap();
        assert_eq!(doc.text().to_string(), "abc d");
    }

    #[test]
    fn a_new_edit_drops_the_redo_stack() {
        let me = actor("me");
        let mut doc = Document::new("");
        edit(&mut doc, &me, 0..0, "a");
        doc.undo(&me).unwrap();
        edit(&mut doc, &me, 0..0, "b");
        assert!(matches!(doc.redo(&me), Err(UndoError::Nothing)));
    }

    #[test]
    fn edits_inside_characters_are_refused() {
        let me = actor("me");
        let mut doc = Document::new("é");
        let tx = doc.edit(&me, [(1..1, "x")]).unwrap();
        assert!(matches!(doc.apply(tx), Err(ApplyError::Boundary { at: 1 })));
    }

    fn stored(text: &str) -> (tempfile::TempDir, PathBuf, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let (path, journal) = (dir.path().join("f.txt"), dir.path().join("f.journal"));
        fs::write(&path, text).unwrap();
        (dir, path, journal)
    }

    #[test]
    fn a_crash_inside_save_keeps_the_saved_text() {
        let me = actor("me");
        let (_dir, path, journal) = stored("a");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 1..1, "b");
        // What save does before starting a new journal.
        let hash = journal::hash(b"ab");
        doc.storage.as_mut().unwrap().journal.as_mut().unwrap().journal.append(&Record::Saving { hash }).unwrap();
        journal::write_atomically(&path, b"ab").unwrap();
        drop(doc);
        let (doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!((doc.text().to_string(), recovery, doc.is_dirty()), ("ab".into(), Recovery::Clean, false));
    }

    #[test]
    fn a_failed_save_keeps_the_edits_unsaved() {
        let me = actor("me");
        let (_dir, path, journal) = stored("a");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 1..1, "b");
        let hash = journal::hash(b"ab");
        doc.storage.as_mut().unwrap().journal.as_mut().unwrap().journal.append(&Record::Saving { hash }).unwrap();
        edit(&mut doc, &me, 2..2, "c");
        drop(doc);
        let (doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!(doc.text().to_string(), "abc");
        assert_eq!(recovery, Recovery::Replayed { transactions: 2, torn: false });
    }

    #[test]
    fn changes_name_their_operations_after_recovery() {
        let me = actor("me");
        let (_dir, path, journal) = stored("a");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        let op = |serial| Some(OperationId { runtime: 7, serial });
        let tx = Transaction { operation: op(1), ..doc.edit(&me, [(1..1, "b")]).unwrap() };
        let typed = doc.apply(tx).unwrap();
        let plain = edit(&mut doc, &me, 2..2, "c");
        let undone = doc.undo_in(&me, op(2)).unwrap();
        assert_eq!(doc.operation_at(typed), Some(op(1)));
        drop(doc);
        let (doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!(recovery, Recovery::Replayed { transactions: 3, torn: false });
        assert_eq!(doc.text().to_string(), "ab");
        assert_eq!((doc.operation_at(typed), doc.operation_at(plain), doc.operation_at(undone)), (Some(op(1)), Some(None), Some(op(2))));
        assert_eq!(doc.operation_at(undone + 1), None, "not a revision yet");
        assert_eq!(doc.operation_at(0), None, "the base is no change");
    }

    fn in_op(doc: &mut Document, who: &Actor, serial: u64, group: Group, at: Range<usize>, text: &str) -> Revision {
        let tx = Transaction { operation: Some(OperationId { runtime: 7, serial }), group, ..doc.edit(who, [(at, text)]).unwrap() };
        doc.apply(tx).unwrap()
    }
    const fn op_id(serial: u64) -> OperationId {
        OperationId { runtime: 7, serial }
    }

    #[test]
    fn an_operation_is_undone_whole_past_others_changes() {
        let (me, other) = (actor("me"), actor("other"));
        let (_dir, path, journal) = stored("abc");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        in_op(&mut doc, &me, 1, Group::New, 0..0, "X");
        in_op(&mut doc, &me, 1, Group::New, 4..4, "Y");
        // Elsewhere in the text, by someone else: moved past, not refused.
        edit(&mut doc, &other, 2..2, "-");
        in_op(&mut doc, &me, 1, Group::New, 2..2, "Z");
        assert_eq!(doc.text().to_string(), "XaZ-bcY");
        assert_eq!(doc.check_undo_operation(op_id(1)).unwrap(), 3);
        let before = doc.revision();
        let rev = doc.undo_operation(op_id(1), Some(op_id(2))).unwrap();
        assert_eq!(doc.text().to_string(), "a-bc");
        assert_eq!(rev, before + 3, "a revision for each unit");
        assert_eq!(doc.operation_at(rev), Some(Some(op_id(2))));
        assert!(matches!(doc.undo_operation(op_id(1), None), Err(UndoError::Nothing)));
        assert!(matches!(doc.undo_operation(op_id(2), None), Err(UndoError::Undid)), "an undo is redone, not undone");
        // An operation that undid one change and made another: refused, unchanged.
        let mut mixed = Document::new("abc");
        in_op(&mut mixed, &me, 1, Group::New, 0..0, "X");
        mixed.undo_in(&me, Some(op_id(2))).unwrap();
        in_op(&mut mixed, &me, 2, Group::New, 3..3, "Y");
        assert!(matches!(mixed.undo_operation(op_id(2), None), Err(UndoError::Undid)));
        assert_eq!(mixed.text().to_string(), "abcY");
        // Redo brings back the units, one at a time.
        doc.redo(&me).unwrap();
        assert_eq!(doc.text().to_string(), "Xa-bc");
        drop(doc);
        let (doc, _) = Document::open(&path, &journal).unwrap();
        assert_eq!(doc.text().to_string(), "Xa-bc", "replayed, stacks and all");
    }

    #[test]
    fn an_operation_not_the_latest_or_joined_is_refused_unchanged() {
        let (me, other) = (actor("me"), actor("other"));
        let mut doc = Document::new("abc");
        in_op(&mut doc, &me, 1, Group::New, 0..0, "X");
        in_op(&mut doc, &me, 2, Group::New, 4..4, "Y");
        let text = doc.text().to_string();
        assert!(matches!(doc.undo_operation(op_id(1), None), Err(UndoError::Later { operation: Some(o) }) if o == op_id(2)));
        assert_eq!(doc.text().to_string(), text);
        // Typing joined across two operations' changes in one unit.
        in_op(&mut doc, &me, 3, Group::New, 0..0, "1");
        in_op(&mut doc, &me, 4, Group::Extend, 1..1, "2");
        assert!(matches!(doc.undo_operation(op_id(4), None), Err(UndoError::Joined { operation: Some(o) }) if o == op_id(3)));
        // Another actor's change over the same text.
        let mut doc = Document::new("abc");
        in_op(&mut doc, &me, 1, Group::New, 1..2, "B");
        edit(&mut doc, &other, 1..2, "b!");
        let text = doc.text().to_string();
        assert!(
            matches!(doc.check_undo_operation(op_id(1)), Err(UndoError::Conflict { ref actors }) if actors == std::slice::from_ref(&other))
        );
        assert!(matches!(doc.undo_operation(op_id(1), None), Err(UndoError::Conflict { .. })));
        assert_eq!(doc.text().to_string(), text);
        assert!(matches!(doc.undo_operation(op_id(9), None), Err(UndoError::Nothing)));
        // One operation's changes as two actors: two undos, refused as one.
        let mut doc = Document::new("abc");
        in_op(&mut doc, &me, 1, Group::New, 0..0, "X");
        in_op(&mut doc, &other, 1, Group::New, 4..4, "Y");
        assert!(matches!(doc.undo_operation(op_id(1), None), Err(UndoError::Actors { ref actors }) if actors.len() == 2));
        assert_eq!(doc.text().to_string(), "XabcY");
        // Made as another actor alone (a proposal's grant): undone as it.
        let mut doc = Document::new("abc");
        in_op(&mut doc, &other, 1, Group::New, 0..0, "X");
        doc.undo_operation(op_id(1), None).unwrap();
        assert_eq!(doc.text().to_string(), "abc");
    }

    #[test]
    fn the_change_that_wrote_a_character_and_where_a_change_is_now() {
        let me = actor("me");
        let mut doc = Document::new("abc");
        let x = edit(&mut doc, &me, 1..1, "X");
        let y = edit(&mut doc, &me, 4..4, "YY");
        let gone = edit(&mut doc, &me, 0..1, "");
        assert_eq!(doc.text().to_string(), "XbcYY");
        assert_eq!(
            (doc.last_change_at(0), doc.last_change_at(1), doc.last_change_at(3), doc.last_change_at(5)),
            (Some(x), None, Some(y), None)
        );
        let one = |r: Range<usize>| Some(std::iter::once(r).collect::<Vec<_>>());
        assert_eq!(doc.change_ranges(x), one(0..1));
        assert_eq!(doc.change_ranges(y), one(3..5));
        assert_eq!(doc.change_ranges(gone), one(0..0), "a deletion, where it was");
        assert_eq!(doc.change_ranges(gone + 1), None);
    }

    #[test]
    fn a_journal_of_the_first_version_is_recovered() {
        let me = actor("me");
        let (_dir, path, journal) = stored("a");
        // Genuine v1 journal: version 1 header + TAG_TX only (no TAG_META).
        let mut raw = Vec::new();
        raw.extend_from_slice(b"TXJOURNL");
        raw.extend_from_slice(&1u32.to_le_bytes());
        raw.extend_from_slice(&0u32.to_le_bytes());
        raw.extend_from_slice(&0u64.to_le_bytes());
        raw.extend_from_slice(&journal::hash(b"a"));
        // Build TAG_TX payload: insert "b" at byte 1 of "a" (len 1).
        let mut payload = Vec::new();
        payload.push(1u8); // TAG_TX
        payload.extend_from_slice(&0u64.to_le_bytes()); // base = 0
        payload.push(0u8); // Kind::Edit
        payload.push(0u8); // Group::New
        payload.extend_from_slice(&(me.len() as u32).to_le_bytes());
        payload.extend_from_slice(me.as_bytes());
        payload.extend_from_slice(&2u32.to_le_bytes()); // 2 ops: Retain(1), Insert("b")
        payload.push(0u8); // OP_RETAIN
        payload.extend_from_slice(&1u64.to_le_bytes());
        payload.push(2u8); // OP_INSERT
        payload.extend_from_slice(&1u32.to_le_bytes());
        payload.extend_from_slice(b"b");
        raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        raw.extend_from_slice(&crc32fast::hash(&payload).to_le_bytes());
        raw.extend_from_slice(&payload);
        fs::write(&journal, &raw).unwrap();

        let (doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!((doc.text().to_string(), recovery), ("ab".into(), Recovery::Replayed { transactions: 1, torn: false }));
        // Opening wrote it again, as version 3 with metadata.
        assert_eq!(fs::read(&journal).unwrap()[8..12], 3u32.to_le_bytes());
        let info = journal::inspect(&journal).unwrap().unwrap();
        assert!(info.has_base_text);
        assert_eq!(info.file_path.as_deref(), Some(path.to_str().unwrap()));
    }

    #[test]
    fn a_moved_file_keeps_its_unsaved_edits() {
        let me = actor("me");
        let (dir, path, journal) = stored("a");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 1..1, "b");
        let (moved, moved_journal) = (dir.path().join("g.txt"), dir.path().join("g.journal"));
        let r = doc.prepare_relocation(&dir.path().canonicalize().unwrap().join("g.txt"), &moved_journal).unwrap();
        fs::rename(&path, &moved).unwrap();
        doc.relocate(r).unwrap();
        assert!(!journal.exists());
        // Moved dirty journal persists the new file path in its metadata.
        let moved_canon = dir.path().canonicalize().unwrap().join("g.txt");
        let info = journal::inspect(&moved_journal).unwrap().unwrap();
        assert_eq!(info.file_path.as_deref(), Some(moved_canon.to_str().unwrap()));
        edit(&mut doc, &me, 2..2, "c");
        drop(doc);
        let (mut doc, recovery) = Document::open(&moved, &moved_journal).unwrap();
        assert_eq!((doc.text().to_string(), recovery), ("abc".into(), Recovery::Replayed { transactions: 2, torn: false }));
        doc.save().unwrap();
        assert_eq!(fs::read_to_string(&moved).unwrap(), "abc");
        assert!(!path.exists(), "nothing is written where it was");
    }

    #[test]
    fn a_move_never_replaces_unsaved_edits_journaled_there() {
        let me = actor("me");
        let (dir, path, journal) = stored("a");
        let (other, other_journal) = (dir.path().join("g.txt"), dir.path().join("g.journal"));
        fs::write(&other, "g").unwrap();
        let (mut there, _) = Document::open(&other, &other_journal).unwrap();
        edit(&mut there, &me, 1..1, "h");
        drop(there);
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 1..1, "x");
        assert!(doc.prepare_relocation(&other, &other_journal).is_err());
        assert!(journal.exists());
        assert!(other_journal.exists());
    }

    #[test]
    fn a_file_changed_elsewhere_leaves_the_journal_alone() {
        let me = actor("me");
        let (_dir, path, journal) = stored("a");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 1..1, "b");
        drop(doc);
        fs::write(&path, "changed").unwrap();
        let kept = fs::read(&journal).unwrap();
        assert!(matches!(Document::open(&path, &journal), Err(OpenError::JournalMismatch)));
        assert_eq!(fs::read(&journal).unwrap(), kept);
    }

    #[test]
    fn lazy_journal_lifecycle_and_net_noop_recovery() {
        let me = actor("me");
        let (_dir, path, journal) = stored("hello");
        // Clean open does not create a journal file on disk.
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        assert!(!journal.exists());
        // First edit materializes it with v3 metadata.
        edit(&mut doc, &me, 5..5, " world");
        assert!(journal.exists());
        let info = journal::inspect(&journal).unwrap().unwrap();
        assert_eq!(info.file_path.as_deref(), Some(path.to_str().unwrap()));
        assert!(info.has_base_text);
        assert_eq!(info.tx_count, 1);
        // Save removes the journal file.
        doc.save().unwrap();
        assert!(!journal.exists());
        // Edit then undo, then drop + external file change: net no-op opens
        // cleanly without JournalMismatch and removes the stale journal.
        edit(&mut doc, &me, 0..0, "temp");
        assert!(journal.exists());
        doc.undo(&me).unwrap();
        assert!(!doc.is_dirty());
        drop(doc);
        fs::write(&path, "changed externally").unwrap();
        let (doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!(recovery, Recovery::Clean);
        assert_eq!(doc.text().to_string(), "changed externally");
        assert!(!journal.exists());
    }

    #[test]
    fn mismatched_journal_can_be_recovered_or_discarded() {
        let me = actor("me");
        let (_dir, path, journal) = stored("line1\nline2\n");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 6..6, "unsaved\n");
        drop(doc);
        fs::write(&path, "line1\nexternal\n").unwrap();
        assert!(matches!(Document::open(&path, &journal), Err(OpenError::JournalMismatch)));

        // Inspect/replay without touching disk.
        let rec = Document::recover_journal_text(&journal).unwrap().unwrap();
        assert_eq!(rec.base_text, "line1\nline2\n");
        assert_eq!(rec.recovered_text, "line1\nunsaved\nline2\n");

        // Recover into buffer: dirty against current disk, undo reverts to disk.
        let digest = journal::inspect(&journal).unwrap().unwrap().digest;
        let mut recovered = Document::open_pinned_recovering_journal(&path, &journal, &me, Some(&digest)).unwrap();
        assert!(recovered.is_dirty());
        assert_eq!(recovered.text().to_string(), "line1\nunsaved\nline2\n");
        recovered.undo(&me).unwrap();
        assert_eq!(recovered.text().to_string(), "line1\nexternal\n");
        assert!(!recovered.is_dirty());
        recovered.save().unwrap();
        drop(recovered);
        assert!(!journal.exists());

        // Discard path: create another conflict, verify stale digest is refused,
        // then discard with the current digest.
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 0..0, "stale ");
        drop(doc);
        fs::write(&path, "fresh\n").unwrap();
        assert!(matches!(Document::open(&path, &journal), Err(OpenError::JournalMismatch)));
        assert!(Document::open_pinned_discarding_journal(&path, &journal, Some("wrong-digest")).is_err());
        assert!(journal.exists());
        let digest2 = journal::inspect(&journal).unwrap().unwrap().digest;
        let clean = Document::open_pinned_discarding_journal(&path, &journal, Some(&digest2)).unwrap();
        assert!(!clean.is_dirty());
        assert_eq!(clean.text().to_string(), "fresh\n");
        assert!(!journal.exists());
    }

    #[test]
    fn interrupted_save_then_edit_back_to_original_base_is_not_discarded() {
        let me = actor("me");
        let (_dir, path, journal) = stored("A");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        // Edit A -> B, record Saving(B) without checkpointing, then edit B -> A.
        edit(&mut doc, &me, 0..1, "B");
        let rev_b = doc.revision();
        let hash_b = journal::hash(b"B");
        doc.storage.as_mut().unwrap().journal.as_mut().unwrap().journal.record_saving_at(&journal, rev_b, &hash_b, false).unwrap();
        edit(&mut doc, &me, 0..1, "A");
        drop(doc);
        // External writer puts C on disk. Replay ends at A, which matches the
        // original base, NOT the saved B — must preserve the conflict!
        fs::write(&path, "C").unwrap();
        assert!(matches!(Document::open(&path, &journal), Err(OpenError::JournalMismatch)));
        assert!(journal.exists());
    }

    #[cfg(unix)]
    #[test]
    fn recovery_failure_leaves_original_journal_intact() {
        use std::os::unix::fs::PermissionsExt;
        let me = actor("me");
        let (_dir, path, journal) = stored("base");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 4..4, "+unsaved");
        drop(doc);
        fs::write(&path, "external").unwrap();
        let original = fs::read(&journal).unwrap();

        // Make the journal directory read-only: Lock::acquire succeeds on the
        // existing .lock file, and failure occurs during atomic replacement
        // staging/publication — the original journal must remain intact.
        let jdir = journal.parent().unwrap();
        fs::set_permissions(jdir, fs::Permissions::from_mode(0o500)).unwrap();
        let res = Document::open_pinned_recovering_journal(&path, &journal, &me, None);
        fs::set_permissions(jdir, fs::Permissions::from_mode(0o700)).unwrap();
        assert!(matches!(res, Err(OpenError::Io(ref e)) if e.kind() == io::ErrorKind::PermissionDenied));
        assert_eq!(fs::read(&journal).unwrap(), original);
        assert_eq!(Document::recover_journal_text(&journal).unwrap().unwrap().recovered_text, "base+unsaved");
    }

    #[cfg(unix)]
    #[test]
    fn remove_in_dir_refuses_symlinks_nonempty_and_keeps_lock_inode() {
        use std::os::unix::fs::symlink;
        let me = actor("me");
        let (dir, path, journal) = stored("a");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 1..1, "b");
        drop(doc);

        let jdir = journal.parent().unwrap();
        let jleaf = journal.file_name().unwrap();
        // require_empty refuses a non-empty journal.
        assert!(!journal::remove_in_dir(jdir, jleaf, true).unwrap());
        assert!(journal.exists());

        // Explicit removal deletes the journal payload but keeps the .lock inode.
        let lock_path = jdir.join(format!("{}.lock", jleaf.to_str().unwrap()));
        let lock_ino_before = std::os::unix::fs::MetadataExt::ino(&fs::metadata(&lock_path).unwrap());
        assert!(journal::remove_in_dir(jdir, jleaf, false).unwrap());
        assert!(!journal.exists());
        assert!(lock_path.exists());
        let lock_ino_after = std::os::unix::fs::MetadataExt::ino(&fs::metadata(&lock_path).unwrap());
        assert_eq!(lock_ino_before, lock_ino_after);

        // Symlink named *.journal is refused and target is untouched.
        let victim = dir.path().join("victim.txt");
        fs::write(&victim, "keep").unwrap();
        let link = jdir.join("evil.journal");
        symlink(&victim, &link).unwrap();
        assert!(journal::remove_in_dir(jdir, std::ffi::OsStr::new("evil.journal"), false).is_err());
        assert_eq!(fs::read(&victim).unwrap(), b"keep");
    }

    #[test]
    fn a_file_changed_elsewhere_without_unsaved_edits_opens() {
        let (_dir, path, journal) = stored("a");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &actor("me"), 1..1, "b");
        doc.save().unwrap();
        drop(doc);
        fs::write(&path, "changed").unwrap();
        let (doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!((recovery, doc.text().to_string(), doc.is_dirty()), (Recovery::Clean, "changed".into(), false));
    }

    #[test]
    fn saving_writes_the_bytes_and_cleans_the_journal() {
        let me = actor("me");
        let (_dir, path, journal) = stored("line\r\nnext");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 4..4, "!");
        assert!(doc.is_dirty());
        // Undone back to the text opened, it has nothing to save; again,
        // it does.
        doc.undo(&me).unwrap();
        assert!(!doc.is_dirty());
        doc.redo(&me).unwrap();
        assert!(doc.is_dirty());
        doc.save().unwrap();
        assert!(!doc.is_dirty());
        assert_eq!(fs::read(&path).unwrap(), b"line!\r\nnext");
        drop(doc);
        let (doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!((recovery, doc.is_dirty()), (Recovery::Clean, false));
    }

    #[test]
    fn reloading_takes_the_file_changed_elsewhere() {
        let me = actor("me");
        let (_dir, path, journal) = stored("old");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        assert!(!doc.reload(&me).unwrap());
        // With an on-disk journal (edited then undone so reload is allowed),
        // failing to clear the journal on a read-only dir changes nothing.
        edit(&mut doc, &me, 0..0, "x");
        doc.undo(&me).unwrap();
        fs::write(&path, "new text").unwrap();
        let dir = path.parent().unwrap();
        let mode = |m| fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(m)).unwrap();
        mode(0o500);
        let failed = doc.reload(&me);
        mode(0o700);
        assert!(failed.is_err());
        assert_eq!(doc.text().to_string(), "old");
        assert!(doc.reload(&me).unwrap());
        assert_eq!((doc.text().to_string(), doc.is_dirty()), ("new text".into(), false));
        // It saves over the file, and opens again clean.
        edit(&mut doc, &me, 0..0, "!");
        doc.save().unwrap();
        drop(doc);
        let (mut doc, recovery) = Document::open(&path, &journal).unwrap();
        assert_eq!((recovery, doc.text().to_string()), (Recovery::Clean, "!new text".into()));
        // Unsaved edits are not lost to it.
        edit(&mut doc, &me, 0..1, "");
        fs::write(&path, "elsewhere").unwrap();
        assert!(matches!(doc.reload(&me), Err(ReloadError::Unsaved)));
        assert_eq!(doc.text().to_string(), "new text");
    }

    #[test]
    fn reverting_replaces_unsaved_edits_as_an_edit_undo_takes_back() {
        let me = actor("me");
        let (_dir, path, journal) = stored("base");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &me, 4..4, "!");
        fs::write(&path, "external").unwrap();
        assert!(doc.revert_in(&me, None).unwrap());
        assert_eq!((doc.text().to_string(), doc.is_dirty()), ("external".into(), false));
        // A save now writes over what it read, not refused.
        edit(&mut doc, &me, 0..0, ">");
        doc.save().unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), ">external");
        // Undo takes the edits back, the reverting one too, and they are
        // journaled: the text opens again as it was before the revert.
        doc.undo(&me).unwrap();
        doc.undo(&me).unwrap();
        assert_eq!((doc.text().to_string(), doc.is_dirty()), ("base!".into(), true));
        drop(doc);
        let (doc, _) = Document::open(&path, &journal).unwrap();
        assert_eq!(doc.text().to_string(), "base!");
        // Unchanged and clean, there is nothing to revert.
        let (_dir, path, journal) = stored("same");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        assert!(!doc.revert_in(&me, None).unwrap());
    }

    #[test]
    fn save_refuses_external_changes_before_recording_anything() {
        let (_dir, path, journal) = stored("base");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &actor("me"), 4..4, "!");
        fs::write(&path, "external").unwrap();
        let before = fs::read(&journal).unwrap();
        assert!(matches!(doc.save(), Err(SaveError::ChangedOnDisk)));
        assert_eq!(fs::read(&journal).unwrap(), before);
        assert_eq!(fs::read_to_string(&path).unwrap(), "external");
        assert!(doc.is_dirty());
        doc.save_with(SaveMode::Overwrite).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "base!");
    }

    /// Revoking the fence of a thread's journals hands them over: its
    /// documents record nothing more, and another can open them.
    #[test]
    fn a_revoked_journal_is_handed_over() {
        let (_dir, path, journal) = stored("base");
        let fence = journal::Fence::default();
        fence.enter();
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        edit(&mut doc, &actor("me"), 4..4, "!");
        fence.revoke();
        let tx = doc.edit(&actor("me"), [(0..0, "x".to_string())]).unwrap();
        assert!(matches!(doc.apply(tx), Err(ApplyError::Journal(_))));
        assert!(doc.save().is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), "base", "not saved");
        journal::Fence::default().enter();
        let (other, _) = Document::open(&path, &journal).unwrap();
        assert_eq!(other.text().to_string(), "base!", "the edit before is recovered");
    }

    #[test]
    fn journal_ownership_survives_a_save() {
        let (_dir, path, journal) = stored("base");
        let (mut doc, _) = Document::open(&path, &journal).unwrap();
        for saved in [false, true] {
            if saved {
                doc.save().unwrap();
            }
            assert!(matches!(Document::open(&path, &journal), Err(OpenError::Io(e)) if e.kind() == io::ErrorKind::WouldBlock));
        }
        drop(doc);
        assert!(Document::open(&path, &journal).is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn save_preserves_permissions_and_follows_symlinks() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let (dir, path, journal) = stored("base");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o750)).unwrap();
        let link = dir.path().join("link");
        symlink(&path, &link).unwrap();
        let (mut doc, _) = Document::open(&link, &journal).unwrap();
        edit(&mut doc, &actor("me"), 4..4, "!");
        doc.save().unwrap();
        assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
        assert_eq!(fs::read_to_string(&path).unwrap(), "base!");
        assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o750);
    }

    #[test]
    fn positions_map_across_revisions() {
        let (me, agent) = (actor("me"), actor("agent"));
        let mut doc = Document::new("one two three");
        edit(&mut doc, &agent, 0..4, "");
        edit(&mut doc, &me, 0..0, "zero ");
        assert_eq!(doc.map_pos(4, Assoc::Before, 0), Some((0, false)));
        assert_eq!(doc.map_pos(4, Assoc::After, 0), Some((5, false)));
        assert_eq!(doc.map_pos(2, Assoc::After, 0), Some((5, true)));
        assert_eq!(doc.map_pos(2, Assoc::Before, 7), None);
        assert_eq!(doc.map_pos(14, Assoc::Before, 0), None);
    }

    /// A remote save that finished starts the journal from the saved text:
    /// the file changed elsewhere afterwards is the text when opened again,
    /// never the saved edits replayed over it. Edits made while the file
    /// was written stay unsaved.
    #[test]
    fn a_finished_remote_save_starts_the_journal_from_it() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let journal = dir.path().join("f.journal");
        let (mut doc, _) = Document::open_remote("/m:h:/f", Some(b"a".to_vec()), &journal).unwrap();
        edit(&mut doc, &me, 1..1, "b");
        let save = doc.begin_save().unwrap();
        assert_eq!((save.bytes.as_slice(), save.base), (&b"ab"[..], Some(journal::hash(b"a"))));
        edit(&mut doc, &me, 2..2, "c");
        doc.end_save(save).unwrap();
        assert!(doc.is_dirty());
        drop(doc);
        // The file has what was saved: the edit since comes back.
        let (doc, recovery) = Document::open_remote("/m:h:/f", Some(b"ab".to_vec()), &journal).unwrap();
        assert_eq!((doc.text().to_string(), recovery), ("abc".into(), Recovery::Replayed { transactions: 1, torn: false }));
        drop(doc);
        // Saved, then the file put back elsewhere: that is the text.
        let (mut doc, _) = Document::open_remote("/m:h:/f", Some(b"ab".to_vec()), &journal).unwrap();
        let save = doc.begin_save().unwrap();
        doc.end_save(save).unwrap();
        drop(doc);
        let (doc, recovery) = Document::open_remote("/m:h:/f", Some(b"a".to_vec()), &journal).unwrap();
        assert_eq!((doc.text().to_string(), recovery, doc.is_dirty()), ("a".into(), Recovery::Clean, false));
    }

    #[test]
    fn repeated_failed_remote_saves_coalesce_saving_markers() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let journal = dir.path().join("f.journal");
        let (mut doc, _) = Document::open_remote("/m:h:/f", Some(b"a".to_vec()), &journal).unwrap();
        edit(&mut doc, &me, 1..1, "b");

        // Repeated failed saves at rev 1 keep one trailing Saving marker.
        let _failed1 = doc.begin_save().unwrap();
        let size_after_first = fs::metadata(&journal).unwrap().len();
        let _failed2 = doc.begin_save().unwrap();
        let _failed3 = doc.begin_save().unwrap();
        assert_eq!(fs::metadata(&journal).unwrap().len(), size_after_first);
        let info = journal::inspect(&journal).unwrap().unwrap();
        assert_eq!(info.saving_hashes, vec![journal::hash(b"ab")]);

        // Intervening edits back to the same text ("ab" -> "a" -> "ab", rev 3)
        // must record a new Saving marker; retrying at rev 3 coalesces again.
        edit(&mut doc, &me, 1..2, "");
        let rev3 = edit(&mut doc, &me, 1..1, "b");
        let _failed4 = doc.begin_save().unwrap();
        let size_after_rev3 = fs::metadata(&journal).unwrap().len();
        let _failed5 = doc.begin_save().unwrap();
        assert_eq!(fs::metadata(&journal).unwrap().len(), size_after_rev3);
        let info = journal::inspect(&journal).unwrap().unwrap();
        assert_eq!(info.saving_hashes, vec![journal::hash(b"ab"), journal::hash(b"ab")]);

        // Retrying an older revision with tail edits (has_tail = true) must not
        // splice a duplicate Saving marker or rewrite the journal.
        edit(&mut doc, &me, 2..2, "c");
        let size_with_tail = fs::metadata(&journal).unwrap().len();
        let _failed_tail = doc.begin_save_encoded(rev3, b"ab".to_vec()).unwrap();
        assert_eq!(fs::metadata(&journal).unwrap().len(), size_with_tail);
        let info = journal::inspect(&journal).unwrap().unwrap();
        assert_eq!(info.saving_hashes, vec![journal::hash(b"ab"), journal::hash(b"ab")]);

        // Recovery matches the rev 3 Saving marker, replaying only the tail edit.
        drop(doc);
        let (reopened, recovery) = Document::open_remote("/m:h:/f", Some(b"ab".to_vec()), &journal).unwrap();
        assert_eq!(recovery, Recovery::Replayed { transactions: 1, torn: false });
        assert_eq!(reopened.text().to_string(), "abc");
    }

    #[test]
    fn retention_none_never_creates_journal_and_checks_disk_hash() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("secret.txt");
        let mut doc = Document::open_without_journal(&path).unwrap();
        assert_eq!(doc.retention(), Some(Retention::None));
        assert!(!doc.has_journal());
        assert_eq!(doc.disk_hash(), None);
        edit(&mut doc, &me, 0..0, "top-secret");
        assert!(doc.is_dirty());
        doc.undo(&me).unwrap();
        assert!(!doc.is_dirty());
        doc.redo(&me).unwrap();
        assert!(doc.is_dirty());
        doc.save().unwrap();
        assert!(!doc.is_dirty());
        assert_eq!(fs::read_to_string(&path).unwrap(), "top-secret");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        }
        // Only the target file exists in the directory: zero journal or lock files.
        let entries: Vec<_> = fs::read_dir(dir.path()).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(entries, vec![std::ffi::OsStr::new("secret.txt")]);

        // External modification is refused by checked save.
        fs::write(&path, "external").unwrap();
        edit(&mut doc, &me, 10..10, "!");
        assert!(matches!(doc.save(), Err(SaveError::ChangedOnDisk)));
        // Revert replaces with external bytes and updates disk_hash.
        assert!(doc.revert_in(&me, None).unwrap());
        assert_eq!(doc.text().to_string(), "external");
        assert!(!doc.is_dirty());

        // Relocating an unjournaled document touches no journal or lock path.
        let moved = dir.path().join("moved.txt");
        let unused_journal = dir.path().join("never-created.journal");
        let reloc = doc.prepare_relocation(&moved, &unused_journal).unwrap();
        fs::rename(&path, &moved).unwrap();
        doc.relocate(reloc).unwrap();
        assert_eq!(doc.path(), Some(moved.as_path()));
        assert!(!unused_journal.exists());
        assert!(!dir.path().join("never-created.journal.lock").exists());
    }

    #[test]
    fn decoded_document_separates_disk_hash_from_journal_text_hash_and_preserves_concurrent_edits() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("notes.txt.coded");
        let journal = dir.path().join("notes.journal");
        let encode = |s: &str| {
            let mut v = b"CODED:".to_vec();
            v.extend(s.bytes().rev());
            v
        };
        let initial_stored = encode("hello");
        fs::write(&path, &initial_stored).unwrap();

        let (mut doc, rec) =
            Document::open_decoded(Place::File(path.clone()), Some(&initial_stored), "hello".into(), Some(&journal)).unwrap();
        assert_eq!(rec, Recovery::Clean);
        assert_eq!(doc.retention(), Some(Retention::Journal));
        assert_eq!(doc.disk_hash(), Some(journal::hash(&initial_stored)));

        // Edit to rev 1, capture rev 1 for async encode, then make concurrent edit rev 2!
        let rev1 = edit(&mut doc, &me, 5..5, " world");
        let encoded_rev1 = encode("hello world");
        let _rev2 = edit(&mut doc, &me, 11..11, "!!!");

        // Saving rev 1 writes rev 1's encoded bytes and keeps rev 2 dirty & in the journal!
        doc.save_encoded_at(SaveMode::IfUnchanged, rev1, &encoded_rev1).unwrap();
        assert_eq!(fs::read(&path).unwrap(), encoded_rev1);
        assert_eq!(doc.disk_hash(), Some(journal::hash(&encoded_rev1)));
        assert!(doc.is_dirty(), "concurrent edit after rev1 must remain unsaved");

        // Reopening recovers the concurrent edit `!!!` on top of decoded `hello world`!
        drop(doc);
        let disk_now = fs::read(&path).unwrap();
        let (mut reopened, rec) =
            Document::open_decoded(Place::File(path.clone()), Some(&disk_now), "hello world".into(), Some(&journal)).unwrap();
        assert_eq!(rec, Recovery::Replayed { transactions: 1, torn: false });
        assert_eq!(reopened.text().to_string(), "hello world!!!");
        assert!(reopened.is_dirty());

        // External change to stored bytes causes ChangedOnDisk on save_encoded_at.
        let external_stored = encode("outside");
        fs::write(&path, &external_stored).unwrap();
        let rev_now = reopened.revision();
        let attempt = encode(&reopened.text().to_string());
        assert!(matches!(reopened.save_encoded_at(SaveMode::IfUnchanged, rev_now, &attempt), Err(SaveError::ChangedOnDisk)));

        // Decoded revert updates text and disk_hash.
        assert!(reopened.revert_decoded_in(&me, Some(&external_stored), "outside".into(), None).unwrap());
        assert_eq!(reopened.text().to_string(), "outside");
        assert_eq!(reopened.disk_hash(), Some(journal::hash(&external_stored)));
        assert!(!reopened.is_dirty());
    }

    #[test]
    fn remote_encoded_save_records_written_hash_and_keeps_concurrent_edits() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let journal = dir.path().join("r.journal");
        let stored0 = b"ENC:a".to_vec();
        let (mut doc, _) = Document::open_decoded(Place::Remote("/m:h:/f.enc".into()), Some(&stored0), "a".into(), Some(&journal)).unwrap();
        let rev1 = edit(&mut doc, &me, 1..1, "b");
        let _rev2 = edit(&mut doc, &me, 2..2, "c");
        let stored1 = b"ENC:ab".to_vec();
        let pending = doc.begin_save_encoded(rev1, stored1.clone()).unwrap();
        assert_eq!(pending.base, Some(journal::hash(&stored0)));
        assert_eq!(pending.bytes, stored1);
        let endpoint_hash = journal::hash(b"ENDPOINT-WRITTEN");
        doc.end_save_with_hash(pending, endpoint_hash).unwrap();
        assert_eq!(doc.disk_hash(), Some(endpoint_hash));
        assert!(doc.is_dirty());
        drop(doc);
        let (reopened, rec) =
            Document::open_decoded(Place::Remote("/m:h:/f.enc".into()), Some(&stored1), "ab".into(), Some(&journal)).unwrap();
        assert_eq!(rec, Recovery::Replayed { transactions: 1, torn: false });
        assert_eq!(reopened.text().to_string(), "abc");
    }

    #[test]
    fn decoded_document_refuses_raw_save_reload_revert_and_remote_monotonicity() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("doc.enc");
        let journal = dir.path().join("doc.journal");
        fs::write(&path, b"ENC:hello").unwrap();

        let (mut doc, _) = Document::open_decoded(Place::File(path.clone()), Some(b"ENC:hello"), "hello".into(), Some(&journal)).unwrap();
        assert!(doc.is_decoded());
        edit(&mut doc, &me, 5..5, "!");
        assert!(matches!(doc.save(), Err(SaveError::Io(e)) if e.to_string().contains("codec")));
        assert!(matches!(doc.save_with(SaveMode::Overwrite), Err(SaveError::Io(e)) if e.to_string().contains("codec")));
        assert!(matches!(doc.begin_save(), Err(SaveError::Io(e)) if e.to_string().contains("codec")));
        assert!(matches!(doc.reload(&me), Err(ReloadError::Io(e)) if e.to_string().contains("codec")));
        assert!(matches!(doc.reload_bytes(&me, Some(b"raw".to_vec())), Err(ReloadError::Io(e)) if e.to_string().contains("codec")));
        assert!(matches!(doc.revert_in(&me, None), Err(ReloadError::Io(e)) if e.to_string().contains("codec")));
        assert!(
            matches!(doc.revert_bytes_in(&me, Some(b"raw".to_vec()), None), Err(ReloadError::Io(e)) if e.to_string().contains("codec"))
        );
        // Disk file untouched by refused raw saves.
        assert_eq!(fs::read(&path).unwrap(), b"ENC:hello");

        // Non-codec remote private document is not decoded and supports raw begin_save / end_save
        // while rejecting out-of-order stale revisions.
        let mut rdoc = Document::open_remote_without_journal("/m:h:/secret.txt", Some(b"v0".to_vec())).unwrap();
        assert!(!rdoc.is_decoded());
        assert!(!rdoc.has_journal());
        let _r1 = edit(&mut rdoc, &me, 2..2, "1");
        let stale = rdoc.begin_save().unwrap();
        let _r2 = edit(&mut rdoc, &me, 3..3, "2");
        let newer = rdoc.begin_save().unwrap();
        rdoc.end_save(newer).unwrap();
        assert!(matches!(rdoc.end_save(stale), Err(e) if e.to_string().contains("newer")));
    }

    #[test]
    fn revoked_fence_refuses_retention_none_encoded_save() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("priv.sbox");
        fs::write(&path, b"ENC:init").unwrap();

        let prev = journal::Fence::current();
        let fence = journal::Fence::default();
        fence.enter();
        let mut doc = Document::open_decoded(Place::File(path.clone()), Some(b"ENC:init"), "init".into(), None).unwrap().0;
        prev.enter();
        edit(&mut doc, &me, 4..4, "2");
        fence.revoke();
        let err = doc.save_encoded_at(SaveMode::Overwrite, doc.revision(), b"ENC:init2").unwrap_err();
        assert!(matches!(err, SaveError::Io(e) if e.to_string().contains("taken over")));
        assert_eq!(fs::read(&path).unwrap(), b"ENC:init");
    }

    #[test]
    fn crash_between_journal_rewrites_with_pending_edits_recovers_cleanly() {
        let me = actor("me");
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("notes.coded");
        let journal = dir.path().join("notes.journal");
        let encode = |s: &str| format!("ENC:{s}").into_bytes();
        let stored0 = encode("hello");
        fs::write(&path, &stored0).unwrap();

        // Case 1: Crash AFTER first rewrite (Saving inserted between tx1 and tx2), BEFORE file write.
        {
            let (mut doc, _) = Document::open_decoded(Place::File(path.clone()), Some(&stored0), "hello".into(), Some(&journal)).unwrap();
            let rev1 = edit(&mut doc, &me, 5..5, " world");
            let _rev2 = edit(&mut doc, &me, 11..11, "!!!");
            // record_saving_at with has_tail = true performs the exact first rewrite of save_checked.
            let text1_hash = journal::hash(b"hello world");
            doc.storage.as_mut().unwrap().journal.as_mut().unwrap().journal.record_saving_at(&journal, rev1, &text1_hash, true).unwrap();
            // Simulate crash before writing encoded rev1 to disk.
            drop(doc);

            let disk_now = fs::read(&path).unwrap();
            let (reopened, rec) =
                Document::open_decoded(Place::File(path.clone()), Some(&disk_now), "hello".into(), Some(&journal)).unwrap();
            assert_eq!(rec, Recovery::Replayed { transactions: 2, torn: false });
            assert_eq!(reopened.text().to_string(), "hello world!!!");
            assert!(reopened.is_dirty());
        }

        // Case 2: Crash AFTER first rewrite AND AFTER file write (rev1 on disk), BEFORE second rewrite.
        {
            let stored1 = encode("hello world");
            let path2 = dir.path().join("notes2.coded");
            let journal2 = dir.path().join("notes2.journal");
            fs::write(&path2, &stored0).unwrap();
            let (mut doc, _) = Document::open_decoded(Place::File(path2.clone()), Some(&stored0), "hello".into(), Some(&journal2)).unwrap();
            let rev1 = edit(&mut doc, &me, 5..5, " world");
            let _rev2 = edit(&mut doc, &me, 11..11, "!!!");
            let text1_hash = journal::hash(b"hello world");
            doc.storage.as_mut().unwrap().journal.as_mut().unwrap().journal.record_saving_at(&journal2, rev1, &text1_hash, true).unwrap();
            // Write encoded rev1 to disk, then crash before the second rewrite resets base to rev1.
            journal::write_atomically(&path2, &stored1).unwrap();
            drop(doc);

            let disk_now = fs::read(&path2).unwrap();
            assert_eq!(disk_now, stored1);
            let (reopened, rec) =
                Document::open_decoded(Place::File(path2.clone()), Some(&disk_now), "hello world".into(), Some(&journal2)).unwrap();
            assert_eq!(rec, Recovery::Replayed { transactions: 1, torn: false });
            assert_eq!(reopened.text().to_string(), "hello world!!!");
            assert!(reopened.is_dirty());
        }
    }

    #[test]
    fn open_pinned_and_decoded_refuse_parent_and_leaf_symlinks_and_bound_verification() {
        let dir = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();
        let real_pub = root.join("pub");
        let real_priv = root.join("priv");
        fs::create_dir(&real_pub).unwrap();
        fs::create_dir(&real_priv).unwrap();
        let priv_file = real_priv.join("item.txt");
        fs::write(&priv_file, b"IDENTICAL").unwrap();

        // Swap parent directory to a symlink pointing at `real_priv` (identical bytes!).
        let swapped_dir = root.join("swapped");
        std::os::unix::fs::symlink(&real_priv, &swapped_dir).unwrap();
        let through_symlink_parent = swapped_dir.join("item.txt");
        let j_decoded = root.join("decoded.journal");
        let err =
            Document::open_decoded(Place::File(through_symlink_parent.clone()), Some(b"IDENTICAL"), "IDENTICAL".into(), Some(&j_decoded))
                .unwrap_err();
        assert!(matches!(err, OpenError::Io(e) if e.to_string().contains("file target changed on disk")));
        assert!(!j_decoded.exists(), "must not create journal when parent dir is a symlink");
        assert!(!root.join("decoded.journal.lock").exists(), "must not create lock when parent dir is a symlink");

        // `open_pinned` refuses both parent-dir symlink and leaf symlink without creating journal/lock.
        let j_raw_parent = root.join("raw-parent.journal");
        let err = Document::open_pinned(&through_symlink_parent, &j_raw_parent).unwrap_err();
        assert!(matches!(err, OpenError::Io(e) if e.to_string().contains("file target changed on disk")));
        assert!(!j_raw_parent.exists());
        assert!(!root.join("raw-parent.journal.lock").exists());

        let leaf_link = real_pub.join("leaf-link.txt");
        std::os::unix::fs::symlink(&priv_file, &leaf_link).unwrap();
        let j_raw_leaf = root.join("raw-leaf.journal");
        let err = Document::open_pinned(&leaf_link, &j_raw_leaf).unwrap_err();
        assert!(matches!(err, OpenError::Io(e) if e.to_string().contains("file target changed on disk")));
        assert!(!j_raw_leaf.exists());
        assert!(!root.join("raw-leaf.journal.lock").exists());

        // `open_without_journal_pinned` also refuses symlinked parent and leaf.
        assert!(Document::open_without_journal_pinned(&through_symlink_parent).is_err());
        assert!(Document::open_without_journal_pinned(&leaf_link).is_err());

        // Bounded verification rejects a file that grew or appeared during decode.
        let grown = real_pub.join("grown.bin");
        fs::write(&grown, vec![b'X'; 4096]).unwrap();
        let j_grown = root.join("grown.journal");
        let err = Document::open_decoded(Place::File(grown.clone()), Some(b"XXXX"), "XXXX".into(), Some(&j_grown)).unwrap_err();
        assert!(matches!(err, OpenError::Io(e) if e.to_string().contains("file changed on disk while decoding")));
        assert!(!j_grown.exists());
        assert!(!root.join("grown.journal.lock").exists());

        let err = Document::open_decoded(Place::File(grown), None, String::new(), Some(&j_grown)).unwrap_err();
        assert!(matches!(err, OpenError::Io(e) if e.to_string().contains("file changed on disk while decoding")));
        assert!(!j_grown.exists());
    }

    #[test]
    fn reload_revert_and_save_refuse_parent_and_leaf_symlinks() {
        let dir = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();
        let pub_dir = root.join("pub");
        let priv_dir = root.join("priv");
        fs::create_dir(&pub_dir).unwrap();
        fs::create_dir(&priv_dir).unwrap();

        let pub_file = pub_dir.join("note.txt");
        let priv_file = priv_dir.join("secret.txt");
        fs::write(&pub_file, "public").unwrap();
        fs::write(&priv_file, "SECRET").unwrap();

        // 1. Leaf replaced with symlink to private file: reload, revert, and save must fail closed.
        let j1 = root.join("j1.journal");
        let (mut doc, _) = Document::open_pinned(&pub_file, &j1).unwrap();
        fs::remove_file(&pub_file).unwrap();
        std::os::unix::fs::symlink(&priv_file, &pub_file).unwrap();

        let err = doc.reload(&actor("disk")).unwrap_err();
        assert!(matches!(err, ReloadError::Io(e) if e.to_string().contains("file target changed on disk while reloading")));
        assert_eq!(doc.text().to_string(), "public");

        let err = doc.revert_in(&actor("me"), None).unwrap_err();
        assert!(matches!(err, ReloadError::Io(e) if e.to_string().contains("file target changed on disk while reverting")));
        assert_eq!(doc.text().to_string(), "public");

        edit(&mut doc, &actor("me"), 6..6, "!");
        let err = doc.save_with(SaveMode::Overwrite).unwrap_err();
        assert!(matches!(err, SaveError::Io(e) if e.to_string().contains("file target changed on disk while saving")));
        assert_eq!(fs::read_to_string(&priv_file).unwrap(), "SECRET");

        // 2. Parent directory swapped with symlink to private dir:
        //    both matching-bytes existing file and absent new file must refuse save, reload, revert
        //    and leave zero files or temp files in `priv_dir`.
        let pub2 = root.join("pub2");
        let pub2_bak = root.join("pub2.bak");
        let priv2 = root.join("priv2");
        fs::create_dir(&pub2).unwrap();
        fs::create_dir(&priv2).unwrap();
        let existing_pub = pub2.join("same.txt");
        let existing_priv = priv2.join("same.txt");
        let new_pub = pub2.join("new.txt");
        fs::write(&existing_pub, "SAME").unwrap();
        fs::write(&existing_priv, "SAME").unwrap();

        let j2 = root.join("j2.journal");
        let j3 = root.join("j3.journal");
        let (mut d_existing, _) = Document::open_pinned(&existing_pub, &j2).unwrap();
        let (mut d_new, _) = Document::open_pinned(&new_pub, &j3).unwrap();

        fs::rename(&pub2, &pub2_bak).unwrap();
        std::os::unix::fs::symlink(&priv2, &pub2).unwrap();

        assert!(d_existing.reload(&actor("disk")).is_err());
        assert!(d_existing.revert_in(&actor("me"), None).is_err());

        edit(&mut d_existing, &actor("me"), 4..4, "-edited");
        let err = d_existing.save().unwrap_err();
        assert!(matches!(err, SaveError::Io(e) if e.to_string().contains("file target changed on disk while saving")));
        assert_eq!(fs::read_to_string(&existing_priv).unwrap(), "SAME");

        edit(&mut d_new, &actor("me"), 0..0, "created");
        let err = d_new.save().unwrap_err();
        assert!(matches!(err, SaveError::Io(e) if e.to_string().contains("file target changed on disk while saving")));
        assert!(!priv2.join("new.txt").exists());

        // Verify no stray temp files were created in `priv2`.
        let entries: Vec<_> = fs::read_dir(&priv2).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(entries, vec![std::ffi::OsString::from("same.txt")]);
    }

    #[test]
    fn save_conflict_streams_without_reading_oversized_growth_and_preserves_0600_cleanly() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();
        let target = root.join("secret.txt");
        let journal = root.join("secret.journal");
        fs::write(&target, "hello").unwrap();
        fs::set_permissions(&target, fs::Permissions::from_mode(0o600)).unwrap();

        let (mut doc, _) = Document::open_pinned(&target, &journal).unwrap();
        edit(&mut doc, &actor("me"), 5..5, " world");
        doc.save().unwrap();
        assert_eq!(fs::read_to_string(&target).unwrap(), "hello world");
        assert_eq!(target.metadata().unwrap().permissions().mode() & 0o777, 0o600);

        // No leftover staging directories after save.
        let mut names: Vec<_> = fs::read_dir(&root).unwrap().map(|e| e.unwrap().file_name()).collect();
        names.sort();
        assert!(!names.iter().any(|n| n.to_string_lossy().starts_with(".techne-stage-")));

        // Same-length external modification is rejected as ChangedOnDisk.
        fs::write(&target, "HELLO WORLD").unwrap();
        edit(&mut doc, &actor("me"), 11..11, "!");
        assert!(matches!(doc.save(), Err(SaveError::ChangedOnDisk)));

        // Huge sparse growth (4 GiB) is rejected immediately without reading into memory.
        let f = fs::OpenOptions::new().write(true).open(&target).unwrap();
        f.set_len(4u64 << 30).unwrap();
        drop(f);
        assert!(matches!(doc.save(), Err(SaveError::ChangedOnDisk)));
    }
}
