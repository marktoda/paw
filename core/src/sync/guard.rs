//! What paw lets libgit2 write to disk.
//!
//! The repository comes from a host that may be hostile, and the phone's
//! file system (APFS) treats names that differ in Unicode normalisation as
//! one name. A tree that holds a link `café -> ..` and, later, a file
//! `café/recipients` (the second name in NFD) would have checkout follow the
//! link and write next to the store, over paw's own state. So every tree
//! is checked ([`check_tree`]) before it is checked out or committed, every
//! repository is opened or created through [`open`] or [`init`], and every
//! checkout is built from [`checkout`].

use std::collections::HashMap;
use std::path::Path;

use git2::build::CheckoutBuilder;
use git2::{ConfigLevel, Oid, Repository};

use crate::PawError;
use crate::path::{GPG_ID, SCHEMES, folded, is_gpg_id_alias, unsafe_part};
use crate::remote::{RefusedPath, RefusedReason};

/// The repository contains something paw will not check out.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Refused(pub Vec<RefusedPath>);

/// Folders this deep or deeper are refused: no store needs them, and a crafted
/// tree could otherwise make the walk very long.
const MAX_DEPTH: usize = 32;
impl From<Refused> for super::SyncError {
    fn from(refused: Refused) -> Self {
        crate::remote::RemoteFailure::RefusedContent { paths: refused.0 }.into()
    }
}

const TREE: i32 = 0o040000;
const BLOB: i32 = 0o100644;
const BLOB_EXECUTABLE: i32 = 0o100755;
const LINK: i32 = 0o120000;
const GITLINK: i32 = 0o160000;

/// At most this many files and folders are looked at in one tree. A store
/// of thousands of entries is far below it; a few crafted tree objects
/// that name one subtree many times at each level are far above it.
const MAX_ENTRIES: usize = 100_000;
const MAX_PATH_BYTES: usize = 1024;
/// The walk keeps every path (and its folded forms); past this many bytes
/// of paths the tree is refused, so the check itself stays small.
const MAX_TOTAL_PATH_BYTES: usize = 16 << 20;

/// Every path in `tree` paw will not check out, sorted by path; empty if
/// it may be checked out. Executable files are allowed and checked out as
/// plain files (see [`checkout`]): `pass` keeps its extensions, which are
/// executable, in the store.
pub(crate) fn check_tree(repo: &Repository, tree: Oid) -> Result<Vec<RefusedPath>, git2::Error> {
    let mut refused = Vec::new();
    let mut refuse = |path: &str, reasons: Vec<RefusedReason>| {
        refused.push(RefusedPath { path: path.to_owned(), reasons });
    };
    // (scheme, folded path) -> the first path filed under it.
    let mut seen: HashMap<(usize, String), String> = HashMap::new();
    let mut folders = vec![(String::new(), [String::new(), String::new(), String::new()], tree, 0usize)];
    let (mut entries, mut path_bytes) = (0usize, 0usize);
    while let Some((prefix, folded_prefix, id, depth)) = folders.pop() {
        let tree = repo.find_tree(id)?;
        for entry in tree.iter() {
            entries += 1;
            path_bytes += prefix.len() + entry.name_bytes().len() + 1;
            if entries > MAX_ENTRIES || path_bytes > MAX_TOTAL_PATH_BYTES {
                refused.clear();
                refused.push(RefusedPath {
                    path: "/".into(),
                    reasons: vec![RefusedReason::TooBig {
                        max_entries: MAX_ENTRIES as u32,
                        max_mib: (MAX_TOTAL_PATH_BYTES >> 20) as u32,
                    }],
                });
                return Ok(refused);
            }
            let join = |name: &str| if prefix.is_empty() { name.to_owned() } else { format!("{prefix}/{name}") };
            let Ok(name) = std::str::from_utf8(entry.name_bytes()) else {
                refuse(&join(&String::from_utf8_lossy(entry.name_bytes())), vec![RefusedReason::NotUtf8]);
                continue;
            };
            let path = join(name);
            let mode = entry.filemode();
            if name.contains('/') {
                refuse(&path, vec![RefusedReason::HasSlash]);
                continue;
            }
            if path.len() > MAX_PATH_BYTES {
                refuse(&path, vec![RefusedReason::PathTooLong]);
                continue;
            }
            // The folders above were checked already; the name has no slash.
            if let Some(part) = unsafe_part(name) {
                refuse(&path, vec![RefusedReason::UnsafeName { part }]);
                continue;
            }
            if is_gpg_id_alias(name) {
                refuse(&path, vec![RefusedReason::GpgIdAlias]);
                continue;
            }
            let names = folded(name);
            let folded_path: [String; SCHEMES] = std::array::from_fn(|scheme| {
                if folded_prefix[scheme].is_empty() {
                    names[scheme].clone()
                } else {
                    format!("{}/{}", folded_prefix[scheme], names[scheme])
                }
            });
            let mut reasons = Vec::new();
            match mode {
                TREE if name == GPG_ID => reasons.push(RefusedReason::GpgIdNotFile),
                TREE if depth + 1 >= MAX_DEPTH => reasons.push(RefusedReason::NestedTooDeep),
                TREE | BLOB | BLOB_EXECUTABLE => {}
                LINK => reasons.push(RefusedReason::SymbolicLink),
                GITLINK => reasons.push(RefusedReason::Submodule),
                // libgit2 gives every entry one of the modes above (an old
                // `100664` comes as `BLOB`); anything else is refused.
                _ => reasons.push(RefusedReason::NotRegularFile),
            }
            let first = (0..SCHEMES).find_map(|scheme| seen.get(&(scheme, folded_path[scheme].clone())));
            match first {
                Some(first) if *first == path => reasons.push(RefusedReason::AppearsTwice),
                Some(first) => reasons.push(RefusedReason::SameNameAs { first: first.clone() }),
                None => {
                    for (scheme, key) in folded_path.iter().enumerate() {
                        seen.insert((scheme, key.clone()), path.clone());
                    }
                }
            }
            if !reasons.is_empty() {
                refuse(&path, reasons);
            } else if mode == TREE {
                folders.push((path, folded_path, entry.id(), depth + 1));
            }
        }
    }
    refused.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(refused)
}

/// [`check_tree`], failing if it refuses anything.
pub(crate) fn refuse(repo: &Repository, tree: Oid) -> Result<(), CheckError> {
    let refused = check_tree(repo, tree)?;
    if refused.is_empty() { Ok(()) } else { Err(CheckError::Refused(Refused(refused))) }
}

/// [`refuse`] for `commit`'s tree.
pub(crate) fn check_commit(repo: &Repository, commit: Oid) -> Result<(), CheckError> {
    refuse(repo, repo.find_commit(commit)?.tree_id())
}

pub(crate) enum CheckError {
    Refused(Refused),
    Git(git2::Error),
}

impl From<git2::Error> for CheckError {
    fn from(error: git2::Error) -> Self {
        Self::Git(error)
    }
}

/// A change paw is making refused, rather than something the remote holds.
impl From<CheckError> for crate::fault::Fault {
    fn from(error: CheckError) -> Self {
        match error {
            CheckError::Refused(Refused(paths)) => Self::Refused { paths },
            CheckError::Git(error) => super::git_err(error).into(),
        }
    }
}

impl From<CheckError> for super::SyncError {
    fn from(error: CheckError) -> Self {
        match error {
            CheckError::Refused(refused) => refused.into(),
            CheckError::Git(error) => super::git_err(error).into(),
        }
    }
}


/// Settings libgit2 reads from the repository's own configuration, and
/// the value paw needs.
const SETTINGS: [(&str, bool); 5] = [
    // A link in a tree is written as a plain file holding its target.
    ("core.symlinks", false),
    // Refuse the HFS+ (ignorable code points) and NTFS (`GIT~1`, `.git.`,
    // `.git::$INDEX_ALLOCATION`) spellings of `.git` on checkout; libgit2
    // only does the HFS+ check by default on macOS.
    ("core.protectHFS", true),
    ("core.protectNTFS", true),
    // No line-ending conversion; entries are ciphertext.
    ("core.autocrlf", false),
    // Executables are checked out as plain files; the difference is not a
    // change.
    ("core.filemode", false),
];

/// Takes precedence over every `.gitattributes` in the repository, so the
/// remote cannot have checkout convert line endings (`text`, `eol`,
/// `crlf`), expand `$Id$` (`ident`) or run a filter in a file.
const ATTRIBUTES: &str = "# Written by paw: the store is ciphertext, so checkout converts nothing.\n\
* -text -crlf -ident -filter\n";

pub(crate) fn harden(repo: &Repository) -> Result<(), PawError> {
    let config = repo.config().map_err(super::git_err)?;
    let mut local = config.open_level(ConfigLevel::Local).map_err(super::git_err)?;
    for (name, value) in SETTINGS {
        if local.get_bool(name).ok() != Some(value) {
            local.set_bool(name, value).map_err(super::git_err)?;
        }
    }
    let info = repo.path().join("info");
    let attributes = info.join("attributes");
    if std::fs::read_to_string(&attributes).ok().as_deref() != Some(ATTRIBUTES) {
        let io = |e: std::io::Error| PawError::Git(format!("could not write {}: {e}", attributes.display()));
        std::fs::create_dir_all(&info).map_err(io)?;
        std::fs::write(&attributes, ATTRIBUTES).map_err(io)?;
    }
    Ok(())
}

/// Opens the repository at `dir` with paw's settings applied.
pub(crate) fn open(dir: &Path) -> Result<Repository, PawError> {
    let repo = Repository::open(dir).map_err(super::git_err)?;
    harden(&repo)?;
    Ok(repo)
}

/// Creates a repository at `dir` with paw's settings applied.
pub(crate) fn init(dir: &Path) -> Result<Repository, PawError> {
    let repo = Repository::init(dir).map_err(super::git_err)?;
    harden(&repo)?;
    Ok(repo)
}

/// A forced checkout that writes every file as a plain, non-executable file.
pub(crate) fn checkout<'cb>() -> CheckoutBuilder<'cb> {
    let mut builder = CheckoutBuilder::new();
    builder.force().file_perm(0o644);
    builder
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt;

    use super::*;
    use crate::path::same_file;

    /// Pairs a case- or normalisation-insensitive file system may take for
    /// one name; lower-casing alone misses most of them.
    const ONE_NAME: [(&str, &str); 12] = [
        ("Caf\u{e9}", "cafe\u{301}"),
        ("a\u{200c}b", "ab"),
        ("stra\u{df}e", "STRASSE"),
        ("stra\u{df}e", "strasse"),
        ("\u{17f}ecret", "secret"),
        ("\u{212a}ey", "key"),
        ("\u{3c3}\u{3bf}\u{3c6}\u{3bf}\u{3c2}", "\u{3c3}\u{3bf}\u{3c6}\u{3bf}\u{3c3}"),
        ("\u{3a3}", "\u{3c2}"),
        ("\u{131}", "i"),
        ("\u{130}", "i\u{307}"),
        ("\u{fb01}le", "file"),
        ("\u{fb01}le", "FILE"),
    ];

    #[test]
    fn folding_matches_case_and_normalisation() {
        for (a, b) in ONE_NAME {
            assert!(same_file(a, b), "{a:?} {b:?}");
        }
        assert!(!same_file("a.", "a"));
        assert!(!same_file("caf\u{e9}", "cafe"));
    }

    /// A tree of `(path, mode)` built through an index, so any names go.
    fn tree_of(repo: &Repository, files: &[(&str, i32)]) -> Oid {
        let mut index = git2::Index::new().unwrap();
        for (path, mode) in files {
            let blob = repo.blob(b"x").unwrap();
            index.add(&crate::sync::history::index_entry(path, blob, *mode as u32)).unwrap();
        }
        index.write_tree_to(repo).unwrap()
    }

    #[test]
    fn names_that_are_one_name_on_an_iphone_are_refused() {
        let (_dir, repo) = new_repo(true);
        for (a, b) in ONE_NAME {
            // Siblings.
            let refused = check_tree(&repo, tree_of(&repo, &[(a, BLOB), (b, BLOB)])).unwrap();
            assert_eq!(refused.len(), 1, "{a:?} {b:?}: {refused:?}");
            assert!(matches!(refused[0].reasons[..], [RefusedReason::SameNameAs { .. }]), "{refused:?}");
            // A link, then a file through it under the other spelling.
            let through = format!("{b}/recipients");
            let refused = check_tree(&repo, tree_of(&repo, &[(a, LINK), (&through, BLOB)])).unwrap();
            let says = |r: &RefusedPath, reason: fn(&RefusedReason) -> bool| r.reasons.iter().any(reason);
            assert!(refused.iter().any(|r| says(r, |x| matches!(x, RefusedReason::SameNameAs { .. }))), "{a:?} {b:?}: {refused:?}");
            assert!(refused.iter().any(|r| r.path == a && says(r, |x| *x == RefusedReason::SymbolicLink)), "{refused:?}");
        }
    }

    #[test]
    fn a_tree_that_names_one_subtree_many_times_is_refused_quickly() {
        let (_dir, repo) = new_repo(true);
        // 12 tree objects; 4^11, about four million, paths.
        let blob = repo.blob(b"x").unwrap();
        let mut builder = repo.treebuilder(None).unwrap();
        builder.insert("a.gpg", blob, BLOB).unwrap();
        let mut tree = builder.write().unwrap();
        for _ in 0..11 {
            let mut builder = repo.treebuilder(None).unwrap();
            for name in ["a", "b", "c", "d"] {
                builder.insert(name, tree, TREE).unwrap();
            }
            tree = builder.write().unwrap();
        }
        let started = std::time::Instant::now();
        let refused = check_tree(&repo, tree).unwrap();
        let took = started.elapsed();

        assert_eq!(refused.len(), 1, "{refused:?}");
        assert_eq!(refused[0].reasons, [RefusedReason::TooBig { max_entries: 100_000, max_mib: 16 }], "{refused:?}");
        // Stopped at the cap: well under a minute even unoptimised, on a busy machine.
        assert!(took < std::time::Duration::from_secs(60), "{took:?}");
    }

    #[test]
    fn folders_nested_too_deeply_are_refused() {
        let (_dir, repo) = new_repo(true);
        let deep = vec!["d"; 40].join("/") + "/a.gpg";
        let refused = check_tree(&repo, tree_of(&repo, &[(&deep, BLOB)])).unwrap();
        assert_eq!(refused.len(), 1, "{refused:?}");
        assert_eq!(refused[0].reasons, [RefusedReason::NestedTooDeep]);
        let fine = vec!["d"; 30].join("/") + "/a.gpg";
        assert!(check_tree(&repo, tree_of(&repo, &[(&fine, BLOB)])).unwrap().is_empty());
    }

    /// A repository at a fresh directory, hardened or as libgit2 makes it.
    fn new_repo(hardened: bool) -> (tempfile::TempDir, Repository) {
        let dir = tempfile::tempdir().unwrap();
        let repo = if hardened { init(dir.path()).unwrap() } else { Repository::init(dir.path()).unwrap() };
        (dir, repo)
    }

    /// Hardened repositories, one made by paw and one libgit2 made that paw
    /// opened.
    fn hardened_repos() -> [(tempfile::TempDir, Repository); 2] {
        let (dir, unhardened) = new_repo(false);
        // On by default in libgit2, so off here to see paw turn it on.
        unhardened.config().unwrap().set_bool("core.protectNTFS", false).unwrap();
        drop(unhardened);
        let opened = open(dir.path()).unwrap();
        [new_repo(true), (dir, opened)]
    }

    /// Checks out a tree of `(path, mode, contents)` straight through
    /// libgit2, bypassing [`check_tree`]: what the settings alone do.
    fn checkout_files(repo: &Repository, files: &[(&str, i32, &[u8])]) -> Result<(), git2::Error> {
        let tree = repo.find_tree(raw_tree(repo, files))?;
        repo.checkout_tree(tree.as_object(), Some(&mut checkout()))
    }

    /// The tree written straight into the object database, as a fetch
    /// brings it: libgit2 refuses to build one with some of these names.
    fn raw_tree(repo: &Repository, files: &[(&str, i32, &[u8])]) -> Oid {
        let mut entries: Vec<(String, i32, Oid)> = Vec::new();
        for (path, mode, contents) in files {
            entries.push(match path.split_once('/') {
                Some((folder, rest)) => (folder.into(), TREE, raw_tree(repo, &[(rest, *mode, contents)])),
                None => ((*path).into(), *mode, repo.blob(contents).unwrap()),
            });
        }
        let mut bytes = Vec::new();
        for (name, mode, id) in entries {
            bytes.extend_from_slice(format!("{mode:o} {name}\0").as_bytes());
            bytes.extend_from_slice(id.as_bytes());
        }
        repo.odb().unwrap().write(git2::ObjectType::Tree, &bytes).unwrap()
    }

    #[test]
    fn a_link_is_checked_out_as_a_plain_file() {
        let (dir, repo) = new_repo(false);
        checkout_files(&repo, &[("up", LINK, b"..")]).unwrap();
        assert!(dir.path().join("up").is_symlink(), "libgit2 alone makes the link on Linux");

        for (dir, repo) in hardened_repos() {
            checkout_files(&repo, &[("up", LINK, b"..")]).unwrap();
            assert!(!dir.path().join("up").is_symlink());
            assert_eq!(std::fs::read(dir.path().join("up")).unwrap(), b"..");
        }
    }

    #[test]
    fn hfs_and_ntfs_spellings_of_dot_git_are_refused_by_checkout() {
        const HFS: [&str; 2] = [".g\u{200c}it/config", ".gi\u{feff}t/config"];
        for name in HFS {
            let (dir, repo) = new_repo(false);
            checkout_files(&repo, &[(name, BLOB, b"[core]\n")]).unwrap();
            assert!(dir.path().join(name).exists(), "libgit2 alone writes {name:?} on Linux");
        }
        for name in HFS.into_iter().chain(["GIT~1/config", ".git./config"]) {
            for (dir, repo) in hardened_repos() {
                assert!(checkout_files(&repo, &[(name, BLOB, b"[core]\n")]).is_err(), "{name:?}");
                assert!(!dir.path().join(name).exists(), "{name:?}");
            }
        }
    }

    #[test]
    fn the_remote_attributes_cannot_change_ciphertext_on_checkout() {
        let ciphertext: &[u8] = b"\x85\x01\x0c\nline\n$Id$\n\r\n";
        for attributes in ["*.gpg text eol=crlf\n", "*.gpg eol=crlf\n", "web/* -text\n*.gpg text eol=crlf\n"] {
            let files: [(&str, i32, &[u8]); 2] =
                [(".gitattributes", BLOB, attributes.as_bytes()), ("web/a.gpg", BLOB, ciphertext)];
            let (dir, repo) = new_repo(false);
            // The attributes are read from the working copy: check them out first.
            checkout_files(&repo, &files[..1]).unwrap();
            checkout_files(&repo, &files).unwrap();
            let unprotected = std::fs::read(dir.path().join("web/a.gpg")).unwrap();
            assert_ne!(unprotected, ciphertext, "libgit2 alone rewrites the entry for {attributes:?}");

            for (dir, repo) in hardened_repos() {
                checkout_files(&repo, &files[..1]).unwrap();
                checkout_files(&repo, &files).unwrap();
                assert_eq!(std::fs::read(dir.path().join("web/a.gpg")).unwrap(), ciphertext, "{attributes:?}");
            }
        }
    }

    #[test]
    fn an_executable_is_checked_out_as_a_plain_file_and_is_no_change() {
        let (dir, repo) = new_repo(true);
        let mut index = git2::Index::new().unwrap();
        let blob = repo.blob(b"#!/bin/sh\n").unwrap();
        index.add(&crate::sync::history::index_entry(".extensions/x.bash", blob, BLOB_EXECUTABLE as u32)).unwrap();
        let tree = repo.find_tree(index.write_tree_to(&repo).unwrap()).unwrap();
        let signature = git2::Signature::now("t", "t@example.com").unwrap();
        repo.commit(Some("HEAD"), &signature, &signature, "x", &tree, &[]).unwrap();
        repo.checkout_head(Some(&mut checkout())).unwrap();

        let mode = std::fs::metadata(dir.path().join(".extensions/x.bash")).unwrap().permissions().mode();
        assert_eq!(mode & 0o111, 0, "{mode:o}");
        assert!(check_tree(&repo, tree.id()).unwrap().is_empty());
        crate::sync::history::ensure_clean(&repo).unwrap();
    }
}
