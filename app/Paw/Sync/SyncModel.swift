import Foundation
import Observation
import SwiftUI

/// The unpushed queue, sending and checking for changes: the pill, the
/// sync sheet and the screens after a sync. It never starts the network or
/// the card without a tap, but for one rule: what a background check left
/// for the person is brought up with the sign-in when paw comes forward
/// (`checkWhatTheBackgroundLeft`). The PIN goes from the sheet's field
/// straight to the core task.
@MainActor @Observable
final class SyncModel {
    let sync: StoreSync
    let address: String
    let queue: ChangeQueue
    /// The server's keys, for Settings.
    let serverKeys: ServerKeysModel

    let keyTask: KeyTaskDriver
    private(set) var running: SyncKind?
    private(set) var progress: TaskProgress?
    private(set) var lastChecked: Date?
    private(set) var failure: SyncFailure?
    /// The server's history was replaced, and the person has not taken it.
    private(set) var replaced = false
    private(set) var refused: [RefusedPath] = []
    private(set) var heldBack: [HeldBack] = []
    /// Held-back changes "Re-encrypt" can do now: their folder's new list
    /// is accepted and paw has every key on it.
    private(set) var reencryptReady = 0
    /// Why held-back changes can't be re-encrypted, by entry: what the core
    /// sees now, and what the last re-encrypt found when it tried.
    private(set) var reencryptLeft: [String: LeftReason] = [:]
    var summary: SyncSummary?
    /// Taking a replaced history is under way, or why it failed.
    private(set) var accepting = false
    var acceptProblem: String?
    /// The GitHub sign-in, which checks for changes without the key when
    /// it is for this store's repository.
    let gitHub: GitHubAccess?
    /// Said in the key sheet when a check fell back to the key.
    private(set) var keyPathNote: String?
    private(set) var backgroundRun: BackgroundRun.Record?

    @ObservationIgnored private let live: LiveStore
    @ObservationIgnored private let requests: Signal<ScreenRequest>
    @ObservationIgnored private let keyPort: KeyPort
    @ObservationIgnored private let copies: LiveCopies
    /// The key task has had its touch: "Connecting" is over.
    @ObservationIgnored private var signedIn = false
    /// Where to go once the sheet has gone.
    @ObservationIgnored private var pendingRoute: Route?
    @ObservationIgnored private var pendingSettings = false
    /// What the last re-encrypt left, and why (only what it found trying).
    @ObservationIgnored private var lastLeft: [LeftHeldBack] = []
    /// The status page is up, or comes up when the key sheet closes.
    private var statusUp = false
    /// When a check last fetched what the server has. Later than
    /// `lastChecked` if it left something for the person.
    @ObservationIgnored private var reachedAt: Date?
    private var keyKind: SyncKind = .refresh
    @ObservationIgnored private let sheetId = UUID()
    private let workQueue = DispatchQueue(label: "paw-sync", qos: .userInitiated)

    init(sync: StoreSync, live: LiveStore, requests: Signal<ScreenRequest>, keyTasks: KeyTaskDrivers,
         copies: LiveCopies, gitHub: GitHubAccess?) {
        self.sync = sync
        queue = ChangeQueue(sync: sync, live: live)
        serverKeys = ServerKeysModel(sync: sync)
        self.live = live
        self.requests = requests
        keyPort = keyTasks.reader.port
        self.copies = copies
        self.gitHub = gitHub
        keyTask = keyTasks.make()
        address = sync.address()
        lastChecked = LastChecked.read(repoDir: live.repoDir)
        recomputeLocal()
        backgroundRun = BackgroundRefresh.lastRun()
        live.changed.subscribe(self) { model, changed in
            model.storeChanged(changed)
        }
    }

    var host: String {
        storeAddressHost(address: address)
    }

    var unpushed: Int {
        queue.unpushed.count
    }

    var sheet: SyncSheet? {
        if keyTask.isShown {
            return SyncSheet(id: sheetId, mode: .key(kind: keyKind))
        }
        return statusUp ? SyncSheet(id: sheetId, mode: .status) : nil
    }

    var pillState: SyncPillState {
        if let running {
            return .working(workingText(running, unpushed: unpushed))
        }
        if replaced || !refused.isEmpty {
            return .paused(SyncWords.paused)
        }
        if !heldBack.isEmpty {
            return .paused("\(changeCount(heldBack.count)) held back \u{00B7} Review")
        }
        if let failure, failure.kind != .cancelled {
            return failure.kind == .offline ? .offline(checked: lastChecked) : .failed(failure.pill)
        }
        if unpushed > 0 {
            return .notSent(checked: lastChecked)
        }
        if let lastChecked {
            return .upToDate(checked: lastChecked)
        }
        return checkNeedsKey ? .needsKey : .notChecked
    }

    private func workingText(_ kind: SyncKind, unpushed: Int) -> String {
        let base = kind.working(unpushed: unpushed)
        guard let progress, progress.total > 0 else { return base }
        return "\(base) \(progress.done) of \(progress.total)"
    }

    /// A tap on the pill: the status sheet, or with the disc, straight to
    /// the key sheet that updates the store (design.md 2.3).
    func pillTapped() {
        let state = pillState
        if state == .needsKey || state == .notChecked {
            check()
        } else {
            showStatus()
        }
    }

    func showStatus() {
        guard sheet == nil else { return }
        statusUp = true
    }

    /// Whether "Send" is offered: never for a change that is held back, and
    /// not while the remote needs looking at first.
    var canSend: Bool {
        unpushed > 0 && heldBack.isEmpty && !replaced && refused.isEmpty
    }

    /// Whether "Re-encrypt" is offered: some held-back change can be
    /// re-encrypted now.
    var canReencrypt: Bool {
        !heldBack.isEmpty && reencryptReady > 0
    }

    private func recomputeLocal() {
        // A list that can't be read now keeps what was read last, never
        // "nothing": the core checks them all again before it sends.
        if let found = try? sync.heldBack() { heldBack = found }
        if let found = try? sync.refusedRemote() { refused = found }
        if let found = try? sync.remoteReplaced() { replaced = found }
        recomputeReencrypt()
    }

    private func recomputeReencrypt() {
        // Unreadable: nothing is offered to re-encrypt until it can be read.
        let check: ReencryptCheck? = heldBack.isEmpty ? nil : (try? sync.reencryptCheck())
        reencryptReady = Int(check?.ready ?? 0)
        let held = Set(heldBack.map(\.entry))
        var left: [String: LeftReason] = [:]
        for item in lastLeft + (check?.left ?? []) where held.contains(item.entry) {
            left[item.entry] = item.reason
        }
        reencryptLeft = left
    }

    private func storeChanged(_ changed: StoreChanged) {
        switch changed.change {
        case .synced(let report?, let replaced):
            summarise(report, origin: replaced ? .replaced : .sync, store: changed.store)
        case .wrote:
            // The change it is about may be gone. If not, the next sync
            // says so again.
            if failure?.kind == .nameTaken { failure = nil }
        case .recipientsAccepted, .synced(nil, _), .reencrypted:
            break
        }
        recomputeLocal()
    }

    /// "Re-encrypt 3 changes": the key sheet, then the core's task that
    /// opens each held-back change with the key (a touch each) and encrypts
    /// it for its folder's new list. Only ever started by a tap.
    func startReencrypt() {
        guard canReencrypt else { return }
        start(.reencrypt)
    }

    func start(_ kind: SyncKind) {
        guard running == nil, !accepting else { return }
        let sync = sync
        let job: KeyJob<SyncError> = switch kind {
        case .send: syncJob(.send) { port, listener in sync.sendWithKey(port: port, listener: listener) }
        case .refresh: syncJob(.refresh) { port, listener in sync.refreshWithKey(port: port, listener: listener) }
        case .reencrypt: reencryptJob()
        }
        keyKind = kind
        // The status page, if up, turns into the key sheet.
        statusUp = false
        keyTask.start(job)
    }

    /// "Try again" on the status page, after a failure.
    func retryFailed() {
        guard let failure else { return }
        switch failure.during {
        case .refresh: check()
        case .send: start(.send)
        case .reencrypt: startReencrypt()
        }
    }

    /// Cancel, or the sheet swiped away. A command waiting for a touch
    /// cannot be stopped; the core throws its answer away. The queue is
    /// left as it was.
    func cancelSheet() {
        if keyTask.isShown {
            keyTask.cancel()
            if running != nil {
                failure = SyncFailure.cancelled(during: keyKind)
                stoppedQuietly()
            }
        }
        statusUp = false
        keyPathNote = nil
    }

    func sheetDismissed() {
        if let route = pendingRoute {
            pendingRoute = nil
            requests.send(.show(route))
        }
        if pendingSettings {
            pendingSettings = false
            requests.send(.settings)
        }
    }

    func go(to route: Route) {
        pendingRoute = route
        cancelSheet()
    }

    func openSettings() {
        pendingSettings = true
        cancelSheet()
    }

    /// What a sync that went through brought back, said on the pill, the
    /// status page and the card on Home. `true` if it needs looking at.
    private func absorb(_ report: SyncReport, kind: SyncKind) -> Bool {
        lastLeft = []
        let now = Date()
        reachedAt = now
        if report.state != .remoteReplaced {
            recordChecked(now)
        }
        if kind == .send, report.pushed > 0 {
            requests.send(.toast("Sent"))
        }
        live.announce(.synced(report.integration, replaced: false))
        return switch report.state {
        case .remoteReplaced: true
        case .waiting: kind == .send && !heldBack.isEmpty
        case .upToDate: false
        }
    }

    private func recordChecked(_ at: Date) {
        LastChecked.record(at, repoDir: live.repoDir)
        lastChecked = at
    }

    /// A re-encrypt that ran to the end. Always back to the status page
    /// after: what is left held back is said there, and Send is there once
    /// none is.
    private func reencrypted(_ outcome: KeyOutcome) -> Bool {
        guard case .reencrypted(let report) = outcome else {
            lastLeft = []
            return true
        }
        lastLeft = report.left
        if report.reencrypted > 0 {
            requests.send(.toast("Re-encrypted. Not sent yet."))
        }
        return true
    }

    /// paw is on screen again, or a background check ended while it was:
    /// what background checks brought in shows in the lists, and what they
    /// left for the person comes up as a check from the pill would.
    func cameForward() {
        let run = BackgroundRefresh.lastRun()
        // A check that ran fetched, even if it brought nothing in: what
        // is refused or held back may differ.
        let ranSince = run != backgroundRun
        backgroundRun = run
        lastChecked = LastChecked.read(repoDir: live.repoDir)
        // A run that left something for the person fetched too.
        let left = run.flatMap { $0.outcome == .paused ? $0.at : nil }
        reachedAt = [reachedAt, lastChecked, left].compactMap { $0 }.max()
        // A check that failed before one that reached the server no longer
        // matters; a failed send still does.
        if let reachedAt, let failure, failure.during == .refresh, failure.at < reachedAt {
            self.failure = nil
        }
        guard running == nil, !accepting else { return }
        let pending = BackgroundRefresh.takePending()
        if pending.changed || ranSince {
            live.announce(.synced(nil, replaced: false))
        }
        if pending.needsLook {
            checkWhatTheBackgroundLeft()
        }
    }

    /// The one time paw starts the network without a tap: a background
    /// check found something only the person can decide (two versions
    /// kept, a delete that didn't happen, a changed list of keys). With the
    /// sign-in, no key, it is checked for again, so it comes up as a check
    /// from the pill would bring it up. Without the sign-in, or if it has
    /// ended, it waits for a tap: the key is never asked for by itself.
    private func checkWhatTheBackgroundLeft() {
        if checksWithSignIn {
            checkWithSignIn(orWithKey: false)
        }
    }

    /// The GitHub sign-in is for this store's repository: checking needs
    /// no key.
    var checksWithSignIn: Bool {
        gitHub?.covers(address: address) ?? false
    }

    /// Whether `check()` asks for the key, so its button carries the disc.
    var checkNeedsKey: Bool {
        !checksWithSignIn
    }

    /// Whether the step offered after `failure` asks for the key (the disc
    /// on its button): Try again does, but for a check the sign-in makes;
    /// Open Settings doesn't.
    func actionNeedsKey(after failure: SyncFailure) -> Bool {
        switch failure.step {
        case .tryAgain?: failure.during != .refresh || checkNeedsKey
        case .openSettings?, nil: false
        }
    }

    /// Checks for changes: with the sign-in when it covers this store,
    /// otherwise with the key.
    func check() {
        if checkNeedsKey {
            start(.refresh)
        } else {
            checkWithSignIn(orWithKey: true)
        }
    }

    /// Fetches over HTTPS with the sign-in and integrates as the key's
    /// check does, with no key sheet. Sends nothing. If the sign-in has
    /// ended, the check goes on with the key when `orWithKey`, and the key
    /// sheet says why; otherwise it has failed.
    private func checkWithSignIn(orWithKey: Bool) {
        guard running == nil, !accepting, let gitHub else { return }
        taskStarting(.refresh)
        keyPathNote = nil
        gitHub.run({ try $0.refreshStore() }) { [weak self] checked in
            self?.checkedWithSignIn(checked, orWithKey: orWithKey)
        }
    }

    private func checkedWithSignIn(_ result: Result<SyncReport, Error>, orWithKey: Bool) {
        running = nil
        switch result {
        case .success(let report):
            if absorb(report, kind: .refresh) {
                // Over the key sheet if one is up, and staying once it closes.
                statusUp = true
            }
        case .failure(let error):
            if orWithKey, case .Fault(.remote(let failure))? = error as? SyncError, signInEnded(failure) {
                start(.refresh)
                keyPathNote = "Your GitHub sign-in ended, so this check uses your key."
                return
            }
            if let error = error as? SyncError {
                // It went to GitHub over HTTPS, whatever host the store's
                // SSH address names (ssh.github.com, say).
                failure = SyncFailure(error, during: .refresh, unpushed: unpushed, host: "github.com")
            } else {
                failure = SyncFailure.signInCheckFailed(error, unpushed: unpushed)
            }
            recomputeLocal()
        }
    }

    /// A sync stopped before announcing anything: what it may have left
    /// refused or held back is read here.
    private func stoppedQuietly() {
        running = nil
        recomputeLocal()
    }

    /// The card on Home: what a sync brought in, and which Face ID copies
    /// it ended because their entry's text changed (the core finds them,
    /// off the main thread).
    private func summarise(_ report: IntegrateReport, origin: SyncSummary.Origin, store: PassStore) {
        let cache = copies.cache
        let listed = copies.list.map(\.entry)
        workQueue.async { [weak self] in
            var summary = SyncSummary(origin: origin, report: report)
            // An entry that can't be read is gone, and its copy with it, or
            // the store is, which Home says.
            if let cache {
                for entry in listed {
                    if case .stale? = try? store.faceIdStatus(copies: cache, entry: entry) {
                        summary.endedCopies.append(entry)
                    }
                }
            }
            let handoff = Handoff(value: summary)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Asking the core about a stale copy removes it.
                    if !handoff.value.endedCopies.isEmpty { self.copies.reread() }
                    if !handoff.value.isEmpty || !handoff.value.endedCopies.isEmpty {
                        self.summary = handoff.value
                    }
                }
            }
        }
    }

    /// Takes the git remote's new history, keeping this iPhone's waiting
    /// changes (replayed onto it) or discarding them. Local work only: no
    /// key, no network.
    func acceptReplaced(keepChanges: Bool) {
        guard replaced, running == nil, !accepting else { return }
        accepting = true
        acceptProblem = nil
        let sync = sync
        let time = BackgroundTime.begin("Sync")
        workQueue.async { [weak self] in
            let result = Handoff(value: Result { try sync.acceptReplacedRemote(keepChanges: keepChanges) })
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    time.end()
                    self?.accepted(result.value, keepChanges: keepChanges)
                }
            }
        }
    }

    private func accepted(_ result: Result<IntegrateReport, Error>, keepChanges: Bool) {
        accepting = false
        switch result {
        case .success(let report):
            failure = nil
            // The store is now as the server had it then.
            if let reachedAt { recordChecked(reachedAt) }
            live.announce(.synced(report, replaced: true))
            requests.send(.leave(.sync(.replaced)))
            requests.send(.toast(keepChanges ? "Using the new store. Your changes are kept." : "Using the new store."))
        case .failure(let error):
            acceptProblem = describe(error)
            recomputeLocal()
        }
    }

    /// "Not now" on the replaced screen: sync stays paused.
    func notNow() {
        requests.send(.leave(.sync(.replaced)))
    }
}

extension SyncModel {
    private func syncJob(_ kind: SyncKind,
                         _ begin: @escaping (KeyPort, KeyTaskListener) -> KeyTask) -> KeyJob<SyncError> {
        let port = keyPort
        var job = keyJob(kind) { listener in
            begin(port, listener)
        } working: { [weak self] progress in
            guard let self else { return ("", nil) }
            self.progress = progress
            let message = !signedIn && progress == nil
                ? "Connecting to \(host)\u{2026}" : kind.working(unpushed: unpushed)
            return (message, progress.map(\.counted))
        } done: { [weak self] outcome in
            guard let self, case .synced(let report) = outcome else { return false }
            return absorb(report, kind: kind)
        }
        job.stageShown = { [weak self] stage in
            if stage == .touch {
                self?.signedIn = true
            }
        }
        return job
    }

    private func reencryptJob() -> KeyJob<SyncError> {
        let sync = sync
        let port = keyPort
        var job = keyJob(.reencrypt) { listener in
            sync.reencryptWithKey(port: port, listener: listener)
        } working: { [weak self] progress in
            guard let self else { return ("", nil) }
            // The key's answer clears it; the count goes on.
            if let progress { self.progress = progress }
            return (SyncKind.reencrypt.working(unpushed: unpushed), nil)
        } done: { [weak self] outcome in
            self?.reencrypted(outcome) ?? false
        }
        job.starting = { [weak self] in
            self?.taskStarting(.reencrypt)
            self?.lastLeft = []
        }
        // It may have rewritten some changes however it ended, the last of
        // them after its Cancel.
        job.afterEnd = { [weak self] in
            self?.live.announce(.reencrypted)
        }
        return job
    }

    /// What sending, checking and re-encrypting share: the sheet's words,
    /// background time, and how a failure or a cancel ends. `done` says
    /// whether what the task did needs looking at on the status page.
    private func keyJob(_ kind: SyncKind,
                        begin: @escaping (KeyTaskListener) -> KeyTask,
                        working: @escaping (TaskProgress?) -> (message: String, progress: String?),
                        done: @escaping (KeyOutcome) -> Bool) -> KeyJob<SyncError> {
        KeyJob(
            begin: begin,
            words: { [weak self] in
                syncKeyWords(during: kind, unpushed: self?.unpushed ?? 0)
            },
            working: working,
            ended: { [weak self] end in
                self?.ended(end, kind: kind, done: done) ?? .close
            },
            hold: { BackgroundTime.begin("Sync") },
            starting: { [weak self] in
                self?.taskStarting(kind)
            })
    }

    private func taskStarting(_ kind: SyncKind) {
        failure = nil
        running = kind
        progress = nil
        signedIn = false
    }

    private func ended(_ end: KeyTaskEnd<SyncError>, kind: SyncKind,
                       done: (KeyOutcome) -> Bool) -> KeySheetAfterEnd {
        switch end {
        case .done(let outcome):
            running = nil
            if done(outcome) {
                statusUp = true
            }
            return .standard
        case .stepFailed(let error):
            failure = SyncFailure(error, during: kind, unpushed: unpushed, host: host)
            stoppedQuietly()
            statusUp = true
            return .close
        case .cancelled:
            cancelSheet()
            return .close
        case .failed:
            stoppedQuietly()
            return .standard
        }
    }
}
