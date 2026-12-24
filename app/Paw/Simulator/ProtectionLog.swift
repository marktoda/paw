import Foundation

#if DEBUG && targetEnvironment(simulator)
/// What the app's last `StoreLocation.protect()` asked for, for Settings'
/// readback. The simulator's file system takes the class without recording
/// it, so what can be checked there is that the app asked.
enum ProtectionLog {
    private static var asked: Set<String> = []
    private static var refused = 0

    /// Called by `protect()` itself, on the main thread.
    static func record(_ items: [URL], refused: [URL]) {
        asked = Set(items.map { $0.path })
        self.refused = refused.count
    }

    /// "items 42 · refused 0 · not asked for: none": every item under the
    /// store's folder now, how many the system refused, and the first few
    /// the app asked nothing for. A file made since takes the class of its
    /// folder, so it counts as asked for if its folder was.
    static func summary(of location: StoreLocation) -> String {
        let items = location.allItems()
        let missed = items.filter { url in
            !asked.contains(url.path) && !asked.contains(url.deletingLastPathComponent().path)
        }
        let names = missed.isEmpty ? "none" : missed.prefix(5).map { $0.path }.joined(separator: ", ")
        return "items \(items.count) · refused \(refused) · not asked for: \(names)"
    }
}
#endif
