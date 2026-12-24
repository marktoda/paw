import Foundation
import Observation

/// The changes saved on this iPhone and not sent yet. Each change to the
/// queue is announced on the live store like any other write.
@MainActor @Observable
final class ChangeQueue {
    /// Newest first.
    private(set) var unpushed: [QueueItem] = []
    /// Why the queue could not be read, said on the list.
    private(set) var problem: String?
    /// The last read failed: `unpushed` is what was read before.
    private(set) var unreadable = false

    @ObservationIgnored private let sync: StoreSync
    @ObservationIgnored private let live: LiveStore

    init(sync: StoreSync, live: LiveStore) {
        self.sync = sync
        self.live = live
        read()
        live.changed.subscribe(self) { queue, changed in
            if changed.change.rewritesEntries {
                queue.read()
            }
        }
    }

    /// How many changes would be lost by removing the store; `nil` when
    /// the queue can't be read, so nobody is told nothing will be lost.
    var unsentCount: Int? {
        unreadable ? nil : unpushed.count
    }

    private func read() {
        do {
            unpushed = try sync.unpushed()
            unreadable = false
            problem = nil
        } catch {
            unreadable = true
            problem = describe(error)
        }
    }

    /// Takes back the newest change.
    func undoLast() throws {
        try change { try $0.undoLast() }
    }

    func discard(_ id: String) throws {
        try change { try $0.discard(id: id) }
    }

    func discardAll() throws {
        try change { try $0.discardAll() }
    }

    /// Every change to the queue: it takes the store lock, so it runs
    /// inside background time (`BackgroundTime`).
    private func change<T>(_ run: (StoreSync) throws -> T) throws {
        _ = try BackgroundTime.run("Change") { try run(sync) }
        live.announce(.wrote(renamed: nil))
    }
}
