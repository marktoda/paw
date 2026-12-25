//! Bringing what was fetched into the local branch, without a merge.
//!
//! The local branch is always the remote's tip plus paw's own commits, one
//! per change. After a fetch:
//! - nothing local: the branch and the working copy fast-forward;
//! - local commits and an unchanged remote: nothing to do;
//! - both moved: each local commit is replayed, oldest first, on the
//!   remote's tip (see [`super::history::Replay`]);
//! - the remote's history was replaced: nothing happens until the person
//!   decides ([`accept_replaced_remote`]).
//!
//! All of it is built as new objects first; the branch, index and working
//! copy move last, together, or not at all.

use std::path::Path;

use git2::{Oid, Repository};

use super::guard;
use super::history::{KeptBoth, PawCommit, Replay, ReplayNotes, commits_between, WorkingCopy, ensure_clean, move_branch, paw_commits};
use super::{OpenStore, SyncError, current_branch, git_err};
use crate::fault::Fault;
use crate::files::refs;
use crate::remote::{RefusedPath, RemoteFailure};
use crate::lock::{Exclusive, Shared, StoreDirs};

/// What an integrate did. Entry names are for showing only, never for a
/// log.
#[derive(Debug, Clone, Default, PartialEq, Eq, uniffi::Record)]
pub struct IntegrateReport {
    /// Remote commits the local branch now includes.
    pub fast_forwarded: u32,
    /// Local commits rebuilt on top of the remote's tip.
    pub replayed: u32,
    /// Entries changed on both sides: the remote's version keeps the name.
    pub kept_both: Vec<KeptBoth>,
    /// Entries deleted on the remote but changed here: kept.
    pub kept_local: Vec<String>,
    /// Entries deleted here but changed on the remote: the delete was dropped.
    pub dropped_deletes: Vec<String>,
    /// Each `.gpg-id` (`work/.gpg-id`) that differs between the remote tip
    /// paw saw last and the one it just fetched. paw always says when
    /// recipients change.
    pub recipients_changed: Vec<String>,
    pub added: Vec<String>,
    pub changed: Vec<String>,
    pub removed: Vec<String>,
}

/// Whether `report` holds something the person has to see, more than which
/// entries came in.
#[uniffi::export]
pub fn report_needs_a_look(report: &IntegrateReport) -> bool {
    // Every field named, so that a new one has to be placed.
    let IntegrateReport {
        fast_forwarded: _,
        replayed: _,
        kept_both,
        kept_local,
        dropped_deletes,
        recipients_changed,
        added: _,
        changed: _,
        removed: _,
    } = report;
    !(kept_both.is_empty() && kept_local.is_empty() && dropped_deletes.is_empty() && recipients_changed.is_empty())
}

impl IntegrateReport {
    fn note(&mut self, notes: ReplayNotes) {
        let ReplayNotes { replayed, kept_both, kept_local, dropped_deletes } = notes;
        self.replayed += replayed;
        self.kept_both.extend(kept_both);
        self.kept_local.extend(kept_local);
        self.dropped_deletes.extend(dropped_deletes);
    }

    /// Adds a later integrate's report to this one.
    pub fn absorb(&mut self, later: IntegrateReport) {
        let IntegrateReport {
            fast_forwarded,
            replayed,
            kept_both,
            kept_local,
            dropped_deletes,
            recipients_changed,
            added,
            changed,
            removed,
        } = later;
        self.fast_forwarded += fast_forwarded;
        self.replayed += replayed;
        self.kept_both.extend(kept_both);
        self.kept_local.extend(kept_local);
        self.dropped_deletes.extend(dropped_deletes);
        self.recipients_changed.extend(recipients_changed);
        for entry in added {
            if take(&mut self.removed, &entry) {
                self.changed.push(entry);
            } else {
                self.added.push(entry);
            }
        }
        for entry in changed {
            if !self.added.contains(&entry) && !self.changed.contains(&entry) {
                self.changed.push(entry);
            }
        }
        for entry in removed {
            if !take(&mut self.added, &entry) {
                take(&mut self.changed, &entry);
                self.removed.push(entry);
            }
        }
    }

    fn note_entries(&mut self, repo: &Repository, before: Oid, after: Oid) -> Result<(), SyncError> {
        if before == after {
            return Ok(());
        }
        let tree = |id: Oid| repo.find_commit(id).and_then(|c| c.tree()).map_err(git_err);
        let diff = repo.diff_tree_to_tree(Some(&tree(before)?), Some(&tree(after)?), None).map_err(git_err)?;
        for delta in diff.deltas() {
            let path = |file: git2::DiffFile<'_>| file.path().and_then(Path::to_str).map(str::to_owned);
            let list = match delta.status() {
                git2::Delta::Added => &mut self.added,
                git2::Delta::Deleted => &mut self.removed,
                _ => &mut self.changed,
            };
            let file = if delta.status() == git2::Delta::Deleted { delta.old_file() } else { delta.new_file() };
            if let Some(entry) = path(file).as_deref().and_then(crate::path::listed_entry) {
                list.push(entry.to_owned());
            }
        }
        Ok(())
    }
}

/// Removes `entry` from `list`; whether it was there.
fn take(list: &mut Vec<String>, entry: &str) -> bool {
    let before = list.len();
    list.retain(|e| e != entry);
    list.len() != before
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Integration {
    Integrated(IntegrateReport),
    /// The remote's history no longer contains the tip paw saw last.
    /// Nothing was changed; the person has to choose.
    RemoteReplaced,
}

struct Tips {
    branch: String,
    seen_ref: String,
    head: Oid,
    remote: Option<Oid>,
    seen: Option<Oid>,
}

fn tips(repo: &Repository) -> Result<Tips, SyncError> {
    let (branch, short) = current_branch(repo)?;
    let head = repo.refname_to_id(&branch).map_err(git_err)?;
    let remote = repo.refname_to_id(&refs::remote_tracking(&short)).ok();
    let seen_ref = refs::last_seen(&short);
    let seen = repo.refname_to_id(&seen_ref).ok();
    Ok(Tips { branch, seen_ref, head, remote, seen })
}

#[derive(Clone, Copy)]
struct Fetched {
    remote: Oid,
    /// The remote's tip paw saw last.
    seen: Oid,
}

impl Fetched {
    /// The changes on `head` waiting to be sent, as the queue lists them
    /// ([`super::queue::waiting`]): the paw commits neither the fetched tip
    /// nor the one seen last contains.
    fn waiting<'r>(&self, repo: &'r Repository, head: Oid) -> Result<Vec<PawCommit<'r>>, SyncError> {
        paw_commits(repo, head, &[self.remote, self.seen])
    }

    /// Whether the remote's history no longer contains `seen`.
    fn replaced(&self, repo: &Repository) -> Result<bool, SyncError> {
        Ok(self.seen != self.remote && !repo.graph_descendant_of(self.remote, self.seen).map_err(git_err)?)
    }
}

fn fetched(tips: &Tips) -> Result<Option<Fetched>, SyncError> {
    let Some(remote) = tips.remote else {
        return Ok(None);
    };
    // Every clone records it with the branch. A copy cloned before paw
    // did is set up again rather than guessed at.
    let Some(seen) = tips.seen else {
        return Err(Fault::local("this copy has no record of what it last fetched; start setup again").into());
    };
    Ok(Some(Fetched { remote, seen }))
}

/// What integrating `origin/<branch>` into the current branch would do
/// ([`plan`]).
pub(crate) enum Plan {
    /// The remote has no such branch.
    NothingFetched,
    /// The fetched tip holds what paw will not check out.
    Refused(Vec<RefusedPath>),
    /// The remote's history was replaced: the person has to choose.
    Replaced,
    Land(Landing),
}

/// The new tip, already built, and what moving there does.
pub(crate) struct Landing {
    tips: Tips,
    remote: Oid,
    tip: Oid,
    pub(crate) report: IntegrateReport,
}

/// Works out the integrate, the replay too: it writes objects, and leaves
/// every ref, the index and the working copy alone.
///
/// Fails with [`Fault::Refused`] if a waiting change does not fit on the
/// remote's tip: its name may collide with one added there.
pub(crate) fn plan(_reading: &Shared, store: &OpenStore) -> Result<Plan, SyncError> {
    let repo = &store.repo;
    let tips = tips(repo)?;
    let Some(fetched) = fetched(&tips)? else {
        return Ok(Plan::NothingFetched);
    };
    let (head, remote) = (tips.head, fetched.remote);
    let refused = guard::check_commit(repo, remote).map_err(git_err)?;
    if !refused.is_empty() {
        return Ok(Plan::Refused(refused));
    }
    // Before the local commits are read: taking the new history is also the
    // way out of ones paw would refuse to replay.
    if fetched.replaced(repo)? {
        return Ok(Plan::Replaced);
    }
    let local = fetched.waiting(repo, head)?;
    let remote_is_in_head = head == remote || repo.graph_descendant_of(head, remote).map_err(git_err)?;
    let (onto, local) = if remote_is_in_head { (head, &[][..]) } else { (remote, &local[..]) };
    let mut landing = rebuild(repo, tips, fetched, onto, local)?;
    landing.report.fast_forwarded = commits_between(repo, remote, &[head])?.len() as u32;
    Ok(Plan::Land(landing))
}

/// Rebuilds `local` on `onto`, as new objects only.
fn rebuild(
    repo: &Repository,
    tips: Tips,
    Fetched { remote, seen }: Fetched,
    onto: Oid,
    local: &[PawCommit<'_>],
) -> Result<Landing, SyncError> {
    let mut report = IntegrateReport { recipients_changed: recipients_changes(repo, seen, remote)?, ..Default::default() };
    let mut replay = Replay::onto(repo, onto)?;
    for commit in local {
        replay.apply(commit)?;
    }
    let tip = replay.tip();
    report.note(replay.notes);
    report.note_entries(repo, tips.head, tip)?;
    Ok(Landing { tips, remote, tip, report })
}

impl Landing {
    /// Moves the branch, index and working copy to the new tip together,
    /// and last-seen to the remote's.
    pub(crate) fn land(self, held: &Exclusive, store: &OpenStore, why: &str) -> Result<IntegrateReport, SyncError> {
        let Self { tips, remote, tip, report } = self;
        ensure_clean(&store.repo)?;
        move_branch(held, store, WorkingCopy::Clean, &tips.branch, tips.head, tip, Some((&tips.seen_ref, remote)), why)?;
        Ok(report)
    }
}

/// Whether the history last fetched is a replaced one the person has not
/// taken ([`accept_replaced_remote`]). A sync that ended with
/// [`Integration::RemoteReplaced`] ended because of it.
pub fn remote_replaced(dirs: &StoreDirs) -> Result<bool, SyncError> {
    let _reading = dirs.shared()?;
    let store = OpenStore::open(dirs)?;
    let repo = &store.repo;
    match fetched(&tips(repo)?)? {
        Some(fetched) => fetched.replaced(repo),
        None => Ok(false),
    }
}

/// The fetched tip holds `paths`, which paw will not check out.
fn refused_content(paths: Vec<RefusedPath>) -> SyncError {
    RemoteFailure::RefusedContent { paths }.into()
}

/// The reflog's word for an integrate.
pub(crate) const INTEGRATE: &str = "paw: integrate";

/// Integrates what was fetched, whatever it reports.
///
/// Fails as [`plan`] does, and with [`RemoteFailure::RefusedContent`] if the
/// remote's tip holds something paw will not check out
/// ([`super::refused_remote`]). The branch, the working copy and the
/// unpushed changes then stay as they were.
pub(crate) fn integrate(held: &Exclusive, store: &OpenStore) -> Result<Integration, SyncError> {
    match plan(held, store)? {
        Plan::NothingFetched => Ok(Integration::Integrated(IntegrateReport::default())),
        Plan::Refused(paths) => Err(refused_content(paths)),
        Plan::Replaced => Ok(Integration::RemoteReplaced),
        Plan::Land(landing) => Ok(Integration::Integrated(landing.land(held, store, INTEGRATE)?)),
    }
}

/// After [`Integration::RemoteReplaced`], takes the remote's new history:
/// with this device's unpushed changes replayed onto it (`keep_changes`),
/// or without them.
pub fn accept_replaced_remote(dirs: &StoreDirs, keep_changes: bool) -> Result<IntegrateReport, SyncError> {
    let held = dirs.exclusive()?;
    let store = OpenStore::open(dirs)?;
    let repo = &store.repo;
    let tips = tips(repo)?;
    let Some(fetched) = fetched(&tips)? else {
        return Ok(IntegrateReport::default());
    };
    let refused = guard::check_commit(repo, fetched.remote).map_err(git_err)?;
    if !refused.is_empty() {
        return Err(refused_content(refused));
    }
    let local = if keep_changes { fetched.waiting(repo, tips.head)? } else { Vec::new() };
    rebuild(repo, tips, fetched, fetched.remote, &local)?.land(&held, &store, "paw: take replaced remote")
}

fn recipients_changes(repo: &Repository, before: Oid, after: Oid) -> Result<Vec<String>, SyncError> {
    if before == after {
        return Ok(Vec::new());
    }
    let old = repo.find_commit(before).and_then(|c| c.tree()).map_err(git_err)?;
    let new = repo.find_commit(after).and_then(|c| c.tree()).map_err(git_err)?;
    let diff = repo.diff_tree_to_tree(Some(&old), Some(&new), None).map_err(git_err)?;
    let mut changes = Vec::new();
    for delta in diff.deltas() {
        let path = delta
            .new_file()
            .path()
            .or_else(|| delta.old_file().path())
            .and_then(Path::to_str)
            .unwrap_or_default();
        // One in a hidden folder too: paw keeps no entries there, but `pass`
        // on a computer can, encrypted for whoever it names.
        if crate::path::split(path).1 != crate::path::GPG_ID {
            continue;
        }
        changes.push(path.to_owned());
    }
    Ok(changes)
}
