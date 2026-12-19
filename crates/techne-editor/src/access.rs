//! Documents granted to services, and the changes they propose (PLAN.md,
//! Stage 1, step 8.6). A service never holds a document: it is given
//! snapshots, and through a grant, a number, may propose changes of the
//! text, which the editor's world keeps until someone accepts or rejects
//! them. The authority is this table's, in the editor's world: a grant
//! means something only from the service it was made to, and only to the
//! world that service ran when it was made, so a service started again
//! (after a panic) holds none; grant numbers are never reused.
//!
//! A proposal is a transaction against the revision the service names
//! (its snapshot's, presumably: which snapshots a request carried is not
//! checked yet), one still in the history. It is accepted as an edit by
//! the grant's actor, moved past what changed
//! since (`Document::rebase`): refused, naming who, when that touched the
//! same text. So the journal says who changed what, and undo is the
//! actor's, as for any edit. Accepted with the revision a preview showed
//! (`#:seen`), it is refused if the text changed since. A revoked grant's
//! proposals stay, to read: accepting one takes adopting it.

use std::{
    cell::RefCell,
    collections::{BTreeMap, HashMap, VecDeque},
    rc::{Rc, Weak},
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};

use techne_text::{ChangeSet, Document, Group, OperationId, Revision, Transaction, document::Actor};
use techne_vm::{
    api::{Arg, Foreign, FromValue, IntoValue, Value},
    vm::{Error, Vm},
};

use crate::service::{Service, Snapshot};

/// Identifier of a document grant; never reused.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct GrantId(u64);

impl GrantId {
    fn raw(self) -> u64 {
        self.0
    }
}

impl FromValue for GrantId {
    fn from_arg(arg: Arg<'_>) -> Result<Self, Error> {
        usize::from_arg(arg).map(|id| GrantId(id as u64))
    }
}

impl IntoValue for GrantId {
    fn into_value(self, vm: &mut Vm) -> Result<Value, Error> {
        (self.0 as i64).into_value(vm)
    }
}

/// Identifier of a proposal; never reused.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct ProposalId(u64);

impl std::fmt::Display for ProposalId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}

impl FromValue for ProposalId {
    fn from_arg(arg: Arg<'_>) -> Result<Self, Error> {
        usize::from_arg(arg).map(|id| ProposalId(id as u64))
    }
}

impl IntoValue for ProposalId {
    fn into_value(self, vm: &mut Vm) -> Result<Value, Error> {
        (self.0 as i64).into_value(vm)
    }
}

/// What a grant allows.
enum Right {
    /// Snapshots of the text.
    Read,
    /// Snapshots, and proposing changes as `actor`.
    Stage { actor: Actor },
}

/// How a decided proposal ended.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Outcome {
    Applied,
    Rejected,
    Superseded,
}

impl Outcome {
    fn as_str(self) -> &'static str {
        match self {
            Outcome::Applied => "applied",
            Outcome::Rejected => "rejected",
            Outcome::Superseded => "superseded",
        }
    }
}

struct Grant {
    doc: Weak<RefCell<Document>>,
    /// The service it was made to (`Service::id`).
    service: u64,
    /// That service's generation as it goes on (`Service::generation`),
    /// and what it was when the grant was made: it holds while the two
    /// are the same.
    world: Arc<AtomicU64>,
    generation: u64,
    right: Right,
    revoked: bool,
}

impl Grant {
    /// Whether this grant still has authority: not revoked, and its service
    /// runs the world generation it was made to (does not check [`Right`]).
    fn holds(&self) -> bool {
        !self.revoked && self.world.load(Ordering::SeqCst) == self.generation
    }
}

/// Where a proposal came from, and so what can end it undecided.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Origin {
    /// A service, through its grant: the grant revoked, or its service's
    /// world ended, leaves the proposal revoked.
    Grant(GrantId),
    /// A staged operation: there is no grant to revoke; the proposal is
    /// decided, or rejected when its operation's record is forgotten.
    Operation(OperationId),
}

impl Origin {
    /// Whether what made the proposal still stands.
    fn holds(&self, access: &Access) -> bool {
        match self {
            Origin::Grant(id) => access.grant_holds(*id),
            Origin::Operation(_) => true,
        }
    }
}

/// A proposal waiting to be decided.
#[derive(Clone)]
struct Proposal {
    origin: Origin,
    doc: Weak<RefCell<Document>>,
    tx: Transaction,
    note: String,
}

/// The proposals a grant keeps waiting at most.
const PENDING: usize = 256;

/// The decided proposals whose state is kept, the latest.
const DECIDED: usize = 1024;

#[derive(Default)]
pub(crate) struct Access {
    next: u64,
    grants: HashMap<GrantId, Grant>,
    /// Those waiting; decided, a proposal goes, but for its state in
    /// `decided`, until later ones push it out.
    proposals: BTreeMap<ProposalId, Proposal>,
    decided: VecDeque<(ProposalId, Outcome)>,
}

pub(crate) type Shared = Rc<RefCell<Access>>;

impl Access {
    fn fresh(&mut self) -> u64 {
        self.next += 1;
        self.next
    }

    fn fresh_proposal(&mut self) -> ProposalId {
        ProposalId(self.fresh())
    }

    /// Grant `id` as `service`, the one it was made to, holds it now:
    /// neither revoked nor made to an earlier world of it.
    fn held(&self, id: GrantId, service: &Service) -> Result<&Grant, String> {
        let g = self.grants.get(&id).filter(|g| g.service == service.id()).ok_or("no such grant")?;
        if g.holds() { Ok(g) } else { Err("the grant is revoked".into()) }
    }

    /// How many grants `service` holds.
    pub(crate) fn grants_of(&self, service: &Service) -> usize {
        self.grants.values().filter(|g| g.service == service.id() && g.holds()).count()
    }

    /// Whether grant `id` holds.
    fn grant_holds(&self, id: GrantId) -> bool {
        self.grants.get(&id).is_some_and(Grant::holds)
    }

    /// The snapshot of the text of grant `id`, for `service` to read.
    pub(crate) fn snapshot(&self, id: GrantId, service: &Service) -> Result<Snapshot, String> {
        let g = self.held(id, service)?;
        let doc = g.doc.upgrade().ok_or("the document is gone")?;
        let doc = doc.borrow();
        Ok(Snapshot { id: doc.id(), revision: doc.revision(), text: doc.text().clone(), grant: Some(id.raw()) })
    }

    /// File what `service` proposes through grant `id`: `edits` of the
    /// text at revision `base`.
    fn file(
        &mut self,
        service: &Service,
        id: GrantId,
        base: Revision,
        edits: Vec<crate::EditArg>,
        note: String,
    ) -> Result<ProposalId, String> {
        let g = self.held(id, service)?;
        let actor = match &g.right {
            Right::Stage { actor } => actor.clone(),
            Right::Read => return Err("the grant allows reading, not proposing".into()),
        };
        let origin = Origin::Grant(id);
        let pending = self.proposals.values().filter(|p| p.origin == origin).count();
        if pending >= PENDING {
            return Err(format!("{PENDING} proposals of this grant wait already"));
        }
        let doc = g.doc.upgrade().ok_or("the document is gone")?;
        // Its length at `base`, which the edits are of.
        let len = {
            let doc = doc.borrow();
            if base > doc.revision() {
                return Err(format!("revision {base} is not the document's yet"));
            }
            let later = doc.entries_since(base).ok_or("the revision proposed against is no longer in the history")?;
            later.first().map_or(doc.len(), |e| e.changes.len_before())
        };
        let changes = ChangeSet::from_edits(len, crate::edit_args(edits)).map_err(|e| e.to_string())?;
        let tx = Transaction { base, actor, changes, group: Group::New, operation: None };
        let p = Proposal { origin, doc: Rc::downgrade(&doc), tx, note };
        let pid = self.fresh_proposal();
        // Those of documents gone are decided by nobody.
        self.proposals.retain(|_, p| p.doc.strong_count() > 0);
        self.proposals.insert(pid, p);
        Ok(pid)
    }

    /// Stage a batch without changing any document or view. Validate the
    /// whole batch before publishing; one operation keeps one proposal per
    /// document. Subsequent, disjoint edits merge against the unchanged text.
    pub(crate) fn stage(&mut self, op: &crate::operation::Operation, batch: &[crate::BatchEntry<'_>]) -> Result<Vec<i64>, String> {
        op.check_open("stage")?;
        if op.ended() {
            return Err("stage: the operation has ended".into());
        }
        let mut planned = Vec::new();
        let mut revisions = Vec::new();
        let mut documents = Vec::new();
        for (view, base, edits) in batch {
            let mut v = view.borrow_mut();
            let doc = v.text.document().cloned().ok_or("stage: editing through a presentation is not supported")?;
            if documents.iter().any(|d| Rc::ptr_eq(d, &doc)) {
                return Err("stage: the same document twice in a batch".into());
            }
            documents.push(doc.clone());
            let mut edits = v.rebase_at(*base, edits.clone())?;
            let existing =
                self.proposals.iter().find(|(_, p)| p.origin == Origin::Operation(op.id()) && p.doc.ptr_eq(&Rc::downgrade(&doc)));
            if let Some((_, p)) = existing {
                let old = doc.borrow().rebase(p.tx.clone()).map_err(|e| format!("Refused: {e} since"))?;
                edits.extend(old.changes.edits().map(|(r, t)| (r, t.to_string())));
                edits.sort_by_key(|(r, _)| r.start);
            }
            let mut tx = doc.borrow().edit(&v.actor, edits).map_err(|e| e.to_string())?;
            tx.operation = Some(op.id());
            revisions.push(doc.borrow().revision() as i64);
            if !tx.changes.is_identity() {
                planned.push((
                    existing.map(|(&id, _)| id),
                    Proposal {
                        origin: Origin::Operation(op.id()),
                        doc: Rc::downgrade(&doc),
                        tx,
                        note: format!("{} (operation {})", op.command_name(), op.id().serial),
                    },
                ));
            }
        }
        self.proposals.retain(|_, p| p.doc.strong_count() > 0);
        let pending = self.proposals.values().filter(|p| matches!(p.origin, Origin::Operation(_))).count();
        let added = planned.iter().filter(|(id, _)| id.is_none()).count();
        if pending + added > PENDING || op.proposal_count() + added > PENDING {
            return Err(format!("stage: at most {PENDING} operation proposals may wait, or belong to one operation"));
        }
        for (replacing, p) in planned {
            // An identity names immutable proposal contents, not merely a
            // document revision: staging itself never advances that revision.
            // Retiring the old identity also invalidates direct native accepts.
            let id = self.fresh_proposal();
            if let Some(old) = replacing {
                self.decide(old, Outcome::Superseded);
            }
            self.proposals.insert(id, p);
            op.proposed(id, replacing);
        }
        Ok(revisions)
    }

    fn proposal(&self, id: ProposalId) -> Result<&Proposal, String> {
        match self.proposals.get(&id) {
            Some(p) => Ok(p),
            None if self.decided.iter().any(|&(d, _)| d == id) => Err("the proposal was decided".into()),
            None => Err("no such proposal".into()),
        }
    }

    /// Proposal `id` decided, `how`: it goes, its state kept a while.
    fn decide(&mut self, id: ProposalId, how: Outcome) {
        self.proposals.remove(&id);
        if self.decided.len() == DECIDED {
            self.decided.pop_front();
        }
        self.decided.push_back((id, how));
    }

    /// Proposal `id` moved past what changed since: the document's head,
    /// and the transaction against it.
    fn rebased(&self, id: ProposalId) -> Result<(Rc<RefCell<Document>>, Transaction), String> {
        let p = self.proposal(id)?;
        let doc = p.doc.upgrade().ok_or("the document is gone")?;
        let tx = doc.borrow().rebase(p.tx.clone()).map_err(|e| format!("Refused: {e} since"))?;
        Ok((doc, tx))
    }
}

/// A text or a grant, as `service-call` is given them.
pub(crate) enum Given {
    Text(crate::TextArg),
    Grant(GrantId),
}

impl FromValue for Given {
    fn from_arg(v: Arg<'_>) -> Result<Self, Error> {
        GrantId::from_arg(v).map(Given::Grant).or_else(|_| crate::TextArg::from_arg(v).map(Given::Text))
    }
}

const PROCEDURES: &str = r#"
(define (document-grant document right #:to service #:actor [actor #f])
  "Grant SERVICE DOCUMENT with RIGHT; return the grant, a number.
RIGHT is read, to have snapshots of its text, or stage, to propose
changes too, which wait for someone to accept them as edits by ACTOR
(service: and the service's name if not given). Pass the grant to
`service-call` where a document would go: the service's snapshot names
it (`snapshot-grant`). It holds while the service's world does, until
`grant-revoke!`."
  (%document-grant document (symbol->string right) service (or actor (string-append "service:" (service-name service)))))

(define (proposal-accept! proposal #:seen [seen #f] #:adopt [adopt #f])
  "Make PROPOSAL's changes as one edit; return the new revision.
They are moved past what changed since, and made by the grant's actor:
refused, saying by whom, if that touched the same text, and refused if
the text changed since revision SEEN, given (what `proposal-preview`
showed). A revoked grant's proposal is accepted only to ADOPT it, on
this world's authority."
  (%proposal-accept! proposal seen adopt))
"#;

pub(crate) fn install(vm: &mut Vm, access: Shared, current: crate::operation::Current) {
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// A grant of DOCUMENT to SERVICE, RIGHT read or stage, its
        /// changes by ACTOR (`document-grant`).
        "(%document-grant document right service actor)" => move |d: Foreign<RefCell<Document>>, right: String, service: Foreign<Service>, actor: String| -> Result<GrantId, String> {
            let right = match right.as_str() {
                "read" => Right::Read,
                "stage" => Right::Stage { actor: actor.into() },
                r => return Err(format!("document-grant: the right is read or stage, not {r}")),
            };
            let mut access = a.borrow_mut();
            let id = GrantId(access.fresh());
            let world = service.0.generation();
            let generation = world.load(Ordering::SeqCst);
            let grant = Grant { doc: Rc::downgrade(&d.0), service: service.0.id(), world, generation, right, revoked: false };
            access.grants.insert(id, grant);
            Ok(id)
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Revoke GRANT: its service has no more snapshots through it, nor
        /// proposes through it, and what it proposed is accepted only to
        /// adopt it.
        "(grant-revoke! grant)" => move |id: GrantId| -> Result<(), String> {
            a.borrow_mut().grants.get_mut(&id).map(|g| g.revoked = true).ok_or_else(|| "grant-revoke!: no such grant".to_string())
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// File what SERVICE proposes through GRANT, held by it: EDITS, each
        /// (from to text), of the text at revision BASE, with a NOTE saying
        /// what for. Return the proposal, a number.
        "(proposal-file! service grant base edits note)" => move |service: Foreign<Service>, grant: GrantId, base: usize, edits: Vec<crate::EditArg>, note: String| -> Result<ProposalId, String> {
            a.borrow_mut().file(&service.0, grant, base as Revision, edits, note).map_err(|e| format!("proposal-file!: {e}"))
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Return the proposals for DOCUMENT waiting to be decided, oldest
        /// first.
        "(proposals document)" => move |d: Foreign<RefCell<Document>>| -> Vec<ProposalId> {
            let id = d.0.borrow().id();
            let access = a.borrow();
            access.proposals.iter().filter(|(_, p)| p.doc.upgrade().is_some_and(|d| d.borrow().id() == id)).map(|(&k, _)| k).collect()
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Return what PROPOSAL is: pending, revoked (its grant was, or its
        /// service's world ended), applied, rejected or superseded (merged
        /// into a new proposal identity); decided long ago, no longer known.
        "(proposal-state proposal)" => move |id: ProposalId| -> Result<&'static str, String> {
            let access = a.borrow();
            if let Some(&(_, how)) = access.decided.iter().find(|&&(d, _)| d == id) {
                return Ok(how.as_str());
            }
            let p = access.proposal(id)?;
            Ok(if p.origin.holds(&access) { "pending" } else { "revoked" })
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Return PROPOSAL's note.
        "(proposal-note proposal)" => move |id: ProposalId| -> Result<String, String> { Ok(a.borrow().proposal(id)?.note.clone()) };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Return PROPOSAL's changes as they would be made now, as
        /// (revision ((from to text) ...)): the revision they are of, and
        /// each change of the text at it. Refused, saying by whom, if what
        /// changed since touched the same text.
        #[vm]
        "(proposal-preview proposal)" => move |vm: &mut Vm, id: ProposalId| -> Result<Value, Error> {
            let (_, tx) = a.borrow().rebased(id).map_err(Error::new)?;
            let edits = tx
                .changes
                .edits()
                .map(|(r, t)| {
                    let parts = [r.start.into_value(vm)?, r.end.into_value(vm)?, t.into_value(vm)?];
                    vm.make_list(&parts)
                })
                .collect::<Result<Vec<_>, Error>>()?;
            let edits = vm.make_list(&edits)?;
            let base = (tx.base as usize).into_value(vm)?;
            vm.make_list(&[base, edits])
        };
    }
    let a = access.clone();
    let c = current.clone();
    techne_vm::procedures! { vm;
        /// Accept PROPOSAL (`proposal-accept!`).
        #[vm]
        "(%proposal-accept! proposal seen adopt)" => move |vm: &mut Vm, id: ProposalId, seen: Option<usize>, adopt: bool| -> Result<i64, String> {
            let (doc, mut tx) = {
                let access = a.borrow();
                let p = access.proposal(id)?;
                if !adopt && !p.origin.holds(&access) {
                    return Err("proposal-accept!: the grant is revoked; adopt the proposal to accept it".into());
                }
                access.rebased(id)?
            };
            if seen.is_some_and(|seen| seen as Revision != doc.borrow().revision()) {
                return Err("proposal-accept!: the text changed since the preview".into());
            }
            // Made in the operation accepting it, by the grant's actor.
            let rev = c.commit(vm, "proposal-accept!", |op| {
                tx.operation = op.map(|o| o.id());
                let applied = doc.borrow_mut().apply(tx);
                match applied {
                    Ok(rev) => {
                        if let Some(op) = op {
                            op.changed(&doc, rev);
                        }
                        (Ok(rev), true)
                    }
                    Err(e) => (Err(format!("proposal-accept!: {e}")), false),
                }
            })?;
            a.borrow_mut().decide(id, Outcome::Applied);
            Ok(rev as i64)
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Return the document PROPOSAL would change, or refuse if closed.
        "(proposal-document proposal)" => move |id: ProposalId| -> Result<Foreign<RefCell<Document>>, String> {
            a.borrow().proposal(id)?.doc.upgrade().map(Foreign).ok_or("the document is gone".into())
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Accept PROPOSALS as previewed at SEEN, a revision per proposal.
        /// Every proposal is checked before any document changes, without a
        /// task running between. Refused for duplicates, revoked grants,
        /// conflicts or a stale preview. A journal failure can still leave
        /// a partial result: the error says how many were applied, recorded
        /// in the current operation; the others stay pending.
        #[vm]
        "(proposals-accept! proposals seen)" => move |vm: &mut Vm, ids: Vec<ProposalId>, seen: Vec<usize>| -> Result<Vec<i64>, String> {
            if ids.len() != seen.len() || ids.is_empty() {
                return Err("proposals-accept!: give a preview revision for each proposal".into());
            }
            let mut plans = Vec::new();
            {
                let access = a.borrow();
                for (&id, &seen) in ids.iter().zip(&seen) {
                    let p = access.proposal(id)?;
                    if !p.origin.holds(&access) {
                        return Err("proposals-accept!: a grant is revoked".into());
                    }
                    let (doc, tx) = access.rebased(id)?;
                    if doc.borrow().revision() != seen as Revision {
                        return Err(format!("proposals-accept!: proposal {id}: the text changed since the preview"));
                    }
                    if plans.iter().any(|(d, _): &(Rc<RefCell<Document>>, Transaction)| Rc::ptr_eq(d, &doc)) {
                        return Err("proposals-accept!: the same document twice".into());
                    }
                    plans.push((doc, tx));
                }
            }
            current.commit(vm, "proposals-accept!", |op| {
                let mut revisions = Vec::new();
                for (&id, (doc, mut tx)) in ids.iter().zip(plans) {
                    tx.operation = op.map(|o| o.id());
                    let result = doc.borrow_mut().apply(tx);
                    match result {
                        Ok(rev) => {
                            if let Some(op) = op { op.changed(&doc, rev); }
                            a.borrow_mut().decide(id, Outcome::Applied);
                            revisions.push(rev as i64);
                        }
                        Err(e) => return (Err(format!("proposals-accept!: applied {} of {}; proposal {id} failed: {e}", revisions.len(), ids.len())), !revisions.is_empty()),
                    }
                }
                (Ok(revisions), true)
            })
        };
    }
    let a = access.clone();
    techne_vm::procedures! { vm;
        /// Reject PROPOSAL: it is not made, nor offered any more.
        "(proposal-reject! proposal)" => move |id: ProposalId| -> Result<(), String> {
            let mut access = a.borrow_mut();
            access.proposal(id).map_err(|e| format!("proposal-reject!: {e}"))?;
            access.decide(id, Outcome::Rejected);
            Ok(())
        };
    }
    vm.eval_in(techne_vm::vm::ROOT_MODULE, "<techne-editor access>", PROCEDURES).expect("the access procedures");
}
