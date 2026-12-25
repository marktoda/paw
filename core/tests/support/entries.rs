//! A list of entries, for the tests of names that need no store.

use paw_core::store::tree::EntryRef;

/// Entries at `paths`, in the order a store lists them.
pub fn entries(paths: &[&str]) -> Vec<EntryRef> {
    let mut out: Vec<EntryRef> = paths
        .iter()
        .map(|path| {
            let (folder, name) = path.rsplit_once('/').unwrap_or(("", path));
            EntryRef { path: (*path).into(), name: name.into(), folder: folder.into() }
        })
        .collect();
    out.sort_by(|a, b| a.path.cmp(&b.path));
    out
}
