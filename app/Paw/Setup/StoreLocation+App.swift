import Foundation

extension StoreLocation {
    /// Makes the folders, keeps them out of device backups and protects
    /// them at rest.
    func prepare() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try manager.createDirectory(at: copiesDir, withIntermediateDirectories: true)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var folder = root
        try folder.setResourceValues(excluded)
        protect()
    }

    /// Gives every folder and file under `root` (the Face ID copies, the
    /// pinned keys, the enrolled key, the known hosts, the cloned store)
    /// `NSFileProtectionComplete`: unreadable while the iPhone is locked.
    /// Set per item with `FileManager`, which needs no data-protection
    /// entitlement (the provisioning profile's entitlements are what
    /// `scripts/install.sh` signs with). A file created later in a
    /// protected folder takes the folder's class; this runs again when
    /// Home opens after setup, to catch any that didn't.
    ///
    /// Returns the items the system refused.
    @discardableResult
    func protect() -> [URL] {
        let manager = FileManager.default
        let items = allItems()
        let refused = items.filter { url in
            (try? manager.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)) == nil
        }
        #if DEBUG && targetEnvironment(simulator)
        ProtectionLog.record(items, refused: refused)
        #endif
        return refused
    }

    /// `root` and everything under it.
    func allItems() -> [URL] {
        var items = [root]
        if let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in walker {
                items.append(url)
            }
        }
        return items
    }

    /// "Remove this store from this iPhone": the downloaded store, its
    /// state and the Face ID copies' files.
    func removeAll() throws {
        let manager = FileManager.default
        for folder in [stateDir, copiesDir] where manager.fileExists(atPath: folder.path) {
            try manager.removeItem(at: folder)
        }
    }
}
