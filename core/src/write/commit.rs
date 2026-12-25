//! Committing changes made on this device: what every add, edit, delete
//! and move writes.

use std::path::Path;

use git2::{FileMode, Tree};

use crate::PawError;
use crate::fault::Fault;
use crate::lock::Exclusive;
use crate::path::unsafe_path_err;
use crate::sync::history::{self, WorkingCopy};
use crate::sync::{OpenStore, git_err, guard};

/// Who a commit made on this device is attributed to.
pub struct Author {
    pub name: String,
    pub email: String,
}

/// One commit for [`commit_edits`] to make.
pub(crate) struct NewCommit<'a> {
    pub(crate) edits: Vec<TreeEdit<'a>>,
    /// The subject line, in `pass`'s own wording ("Add given password for
    /// web/example to store.") so the history reads the same whichever
    /// tool wrote it.
    pub(crate) message: String,
}

/// One change to one file in a commit.
pub(crate) enum TreeEdit<'a> {
    Write { path: &'a str, contents: &'a [u8] },
    /// Remove the file `path`, which must be a regular file in the tree.
    Remove { path: &'a str },
    /// Move the file `from` to `to` unchanged: the same blob, so git and
    /// the replay see a rename.
    Rename { from: &'a str, to: &'a str },
}

impl TreeEdit<'_> {
    fn paths(&self) -> Vec<&str> {
        match self {
            Self::Write { path, .. } | Self::Remove { path } => vec![path],
            Self::Rename { from, to } => vec![from, to],
        }
    }
}

/// Checks `path` in the working copy before anything is written there: no
/// link on the way, no file where a folder should be, and no folder where
/// the file should be (checkout would remove it with all it holds). The
/// working copy can differ from the tree, and checkout does follow a folder
/// link it finds there (seen with libgit2 1.9). `symlink_metadata` does not
/// follow links.
fn check_disk_path(dir: &Path, path: &str) -> Result<(), PawError> {
    let mut on_disk = dir.to_path_buf();
    let mut components = path.split('/').peekable();
    while let Some(component) = components.next() {
        on_disk.push(component);
        let is_folder = components.peek().is_some();
        match std::fs::symlink_metadata(&on_disk) {
            Ok(found) if found.is_symlink() || is_folder != found.is_dir() => {
                let why = "a link, a file or a folder in the working copy is in its way";
                return Err(unsafe_path_err(path, why));
            }
            _ => {}
        }
    }
    Ok(())
}

/// Makes `commits` on the current branch, in order, and changes nothing
/// else: only their files are looked at in the working copy, which need not
/// be clean. Either all of them are made, or the branch, the index and the
/// working copy stay as they were. Returns their ids.
///
/// Each commit is built from the tree before it, not from the working copy,
/// and the files reach the working copy through libgit2's checkout. A
/// cloned repository is not trusted and may contain symbolic links, so a
/// path that runs through one, in the tree or on disk, is refused with
/// [`PawError::UnsafePath`] (or [`Fault::Refused`], for a name the tree
/// refuses) before the working copy or the branch is touched.
///
/// `held` is the store's lock: all of it, from reading `HEAD` to moving the
/// branch, is one critical section.
pub(crate) fn commit_edits(
    held: &Exclusive,
    store: &OpenStore,
    commits: &[NewCommit<'_>],
    author: &Author,
) -> Result<Vec<String>, Fault> {
    let repo = &store.repo;
    let head = repo.head().map_err(git_err)?;
    let from = head.peel_to_commit().map_err(git_err)?;
    let signature = git2::Signature::now(&author.name, &author.email).map_err(git_err)?;

    let mut made = Vec::new();
    let mut tip = from.clone();
    for NewCommit { edits, message } in commits {
        let tree = edited(store, &tip.tree().map_err(git_err)?, edits)?;
        let id = repo.commit(None, &signature, &signature, message, &tree, &[&tip]).map_err(git_err)?;
        tip = repo.find_commit(id).map_err(git_err)?;
        made.push(id.to_string());
    }
    // The branch, or `HEAD` itself when it is on none.
    let branch = head.name().map_err(git_err)?;
    let why = format!("commit: {}", tip.summary().ok().flatten().unwrap_or_default());
    history::move_branch(held, store, WorkingCopy::MayHoldChanges, branch, from.id(), tip.id(), None, &why)?;
    Ok(made)
}

/// `base` with `edits` made, once every path is checked.
fn edited<'s>(store: &'s OpenStore, base: &Tree<'_>, edits: &[TreeEdit<'_>]) -> Result<Tree<'s>, Fault> {
    let repo = &store.repo;
    for path in edits.iter().flat_map(TreeEdit::paths) {
        history::check_tree_path(base, path)?;
        check_disk_path(store.dirs.repo_dir(), path)?;
    }
    let mut index = git2::Index::new().map_err(git_err)?;
    index.read_tree(base).map_err(git_err)?;
    for edit in edits {
        let existing = |path: &str| {
            base.get_path(Path::new(path))
                .map(|entry| entry.id())
                .map_err(|_| PawError::Store(format!("there is no file called {path}")))
        };
        match edit {
            TreeEdit::Write { path, contents } => {
                let blob = repo.blob(contents).map_err(git_err)?;
                index
                    .add(&history::index_entry(path, blob, FileMode::Blob.into()))
                    .map_err(git_err)?;
            }
            TreeEdit::Remove { path } => {
                existing(path)?;
                index.remove_path(Path::new(path)).map_err(git_err)?;
            }
            TreeEdit::Rename { from, to } => {
                let blob = existing(from)?;
                index.remove_path(Path::new(from)).map_err(git_err)?;
                index
                    .add(&history::index_entry(to, blob, FileMode::Blob.into()))
                    .map_err(git_err)?;
            }
        }
    }
    let tree = index.write_tree_to(repo).map_err(git_err)?;
    // A new name can collide with one already there (`Web/x` beside `web/`).
    guard::refuse(repo, tree)?;
    Ok(repo.find_tree(tree).map_err(git_err)?)
}
