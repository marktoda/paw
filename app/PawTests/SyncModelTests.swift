import XCTest
@testable import Paw

/// Sending and checking with the key, on the sync model, against the
/// core's simulated git host that the fixture store syncs with.
@MainActor
final class SyncModelTests: XCTestCase {
    private func syncModel(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws -> SyncModel {
        try XCTUnwrap(fixture.model.storeSession.syncing, "The fixture store should sync", file: file, line: line)
    }

    /// The sheet asks for the PIN and gets it.
    private func passPin(_ sync: SyncModel, file: StaticString = #filePath, line: UInt = #line) async {
        await waitFor("the PIN, the sheet is at \(String(describing: sync.keyStage))", file: file, line: line) {
            sync.keyStage == .pin(triesLeft: 3, forgotten: false)
        }
        sync.keyTask.pin = Fixture.pin
        sync.keyTask.continueWithPin()
    }

    /// The task ends: Done, or the status page after a failure.
    private func waitForTheEnd(_ sync: SyncModel, file: StaticString = #filePath, line: UInt = #line) async {
        await waitFor("the sync to end", timeout: 30, file: file, line: line) {
            sync.running == nil && (sync.keyStage == .done || sync.sheet == nil || sync.sheet?.mode == .status)
        }
    }

    func testThePillBeforeAnyCheckAndWithAChangeWaiting() async throws {
        let fixture = try Fixture()
        let sync = try syncModel(fixture)
        XCTAssertEqual(sync.pillState, .needsKey)
        XCTAssertFalse(sync.canSend)
        try await fixture.add("waiting.example", folder: "web")
        XCTAssertEqual(sync.pillState, .notSent(checked: nil))
        XCTAssertTrue(sync.canSend)

        // With a change waiting the pill shows the status page; with none
        // and no check yet, it goes straight to the key.
        sync.pillTapped()
        XCTAssertEqual(sync.sheet?.mode, .status)
    }

    func testThePillGoesStraightToTheKeyBeforeTheFirstCheck() throws {
        let fixture = try Fixture()
        let sync = try syncModel(fixture)
        sync.pillTapped()
        guard case .key(.refresh)? = sync.sheet?.mode else {
            return XCTFail("The pill should start a check with the key, the sheet is \(String(describing: sync.sheet?.mode))")
        }
        XCTAssertEqual(sync.pillState, .working("Checking for changes\u{2026}"))
        sync.cancelSheet()
        XCTAssertNil(sync.sheet)
        XCTAssertEqual(sync.failure?.problem, "Checking was cancelled.")
        XCTAssertEqual(sync.pillState, .needsKey, "A cancel leaves the pill as it was")
    }

    func testTryAgainAsksForTheKeyAndOpenSettingsAndACancelDoNot() throws {
        let sync = try syncModel(try Fixture())
        let offline = SyncFailure(
            SyncError.Fault(fault: .remote(failure: .unreachable(host: "github.com", detail: "timed out"))),
            during: .send, unpushed: 1, host: "github.com")
        XCTAssertTrue(sync.actionNeedsKey(after: offline))
        let hostKey = SyncFailure(
            SyncError.Fault(fault: .remote(failure: .hostKeyChanged(
                host: "git.example", expected: ["SHA256:aaa"], presented: "SHA256:ccc", bundled: false))),
            during: .refresh, unpushed: 0, host: "git.example")
        XCTAssertFalse(sync.actionNeedsKey(after: hostKey))
        XCTAssertFalse(sync.actionNeedsKey(after: SyncFailure.cancelled(during: .send)))
    }

    func testSendingAsksForThePinOnceEmptiesTheQueueAndASecondSendAsksForNoPin() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let sync = try syncModel(fixture)
        try await fixture.add("sent.example", folder: "web")

        sync.start(.send)
        await passPin(sync)
        await waitForTheEnd(sync)
        XCTAssertNil(sync.failure)
        XCTAssertEqual(model.toast?.text, "Sent")
        await waitFor("the queue to empty") { sync.queue.unpushed.isEmpty }
        XCTAssertNotNil(sync.lastChecked)
        guard case .upToDate = sync.pillState else {
            return XCTFail("The pill should say up to date, it is \(sync.pillState)")
        }

        // A second send in the same run: the PIN is still held.
        try await fixture.add("again.example", folder: "web")
        model.toast = nil
        sync.start(.send)
        var askedForPin = false
        await waitFor("the second send to end", timeout: 30) {
            if case .pin? = sync.keyStage { askedForPin = true }
            return sync.running == nil && model.toast?.text == "Sent"
        }
        XCTAssertFalse(askedForPin, "The PIN is held for the run")
        await waitFor("the queue to empty") { sync.queue.unpushed.isEmpty }
    }

    func testCancellingASendLeavesTheQueueIntact() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let sync = try syncModel(fixture)
        try await fixture.add("cancel.example", folder: "web")
        sync.start(.send)
        await waitFor("the PIN") { sync.keyStage == .pin(triesLeft: 3, forgotten: false) }
        sync.cancelSheet()
        XCTAssertNil(sync.sheet)
        XCTAssertEqual(sync.failure?.kind, .cancelled)
        XCTAssertEqual(sync.failure?.problem, "Sending was cancelled.")
        XCTAssertEqual(model.storeSession.syncing?.queue.unpushed.count, 1)
        XCTAssertEqual(sync.pillState, .notSent(checked: nil))
    }

    func testRefusedPushesAreWordedAndTheChangesStayQueued() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let sync = try syncModel(fixture)
        SimRemoteHandle.shared.setRefusesPushes(true)
        defer { SimRemoteHandle.shared.setRefusesPushes(false) }
        try await fixture.add("refused.example", folder: "web")

        sync.start(.send)
        await passPin(sync)
        await waitForTheEnd(sync)
        let failure = try XCTUnwrap(sync.failure)
        XCTAssertEqual(failure.kind, .pushRefused)
        XCTAssertTrue(failure.problem.hasSuffix("refused your changes"), failure.problem)
        XCTAssertTrue(failure.nextStep.contains("Your change is saved on this iPhone."), failure.nextStep)
        XCTAssertEqual(sync.sheet?.mode, .status, "The sheet turns into the status page")
        XCTAssertEqual(model.storeSession.syncing?.queue.unpushed.count, 1)
        XCTAssertEqual(sync.pillState, .failed("Not sent \u{00B7} refused"))
    }

    func testCheckingNamesWhatAnotherComputerAdded() async throws {
        let fixture = try Fixture()
        let model = fixture.model
        let sync = try syncModel(fixture)
        _ = try SimRemoteHandle.shared.apply(.add)

        sync.check()
        await passPin(sync)
        await waitFor("the summary", timeout: 30) { sync.summary != nil }
        XCTAssertNil(sync.failure)
        XCTAssertEqual(sync.summary?.added, ["web/forum.example"])
        XCTAssertEqual(sync.summary?.title, "1 password changed on your other devices")
        let web = try model.storeSession.live.listing("web").get().entries.map(\.path)
        XCTAssertTrue(web.contains("web/forum.example"), "The list reads the store again")
    }

    func testAHistoryPutBackUnpausesSyncWithAChangeWaiting() async throws {
        let fixture = try Fixture()
        let sync = try syncModel(fixture)
        try addToHost("README")
        sync.check()
        await passPin(sync)
        await waitForTheEnd(sync)
        try await fixture.add("waiting.example", folder: "web")

        try replaceHost(fixture, adding: "OTHER")
        sync.check()
        await waitFor("the replaced history", timeout: 30) { sync.running == nil && sync.replaced != nil }
        XCTAssertFalse(sync.canSend)

        try replaceHost(fixture, adding: "README")
        sync.check()
        await waitForTheEnd(sync)
        XCTAssertNil(sync.failure)
        XCTAssertNil(sync.replaced)
        XCTAssertTrue(sync.canSend)
        XCTAssertEqual(sync.pillState, .notSent(checked: sync.lastChecked))
    }

    func testAReplacedHistoryStillPausesSyncAfterARelaunch() async throws {
        let fixture = try Fixture()
        let sync = try syncModel(fixture)
        try addToHost("README")
        sync.check()
        await passPin(sync)
        await waitForTheEnd(sync)
        try await fixture.add("waiting.example", folder: "web")
        let level = try XCTUnwrap(sync.lastChecked)
        try replaceHost(fixture, adding: "OTHER")
        sync.check()
        await waitFor("the replaced history", timeout: 30) { sync.running == nil && sync.replaced != nil }
        XCTAssertEqual(sync.lastChecked, level, "The store is not as the server has it")

        let session = fixture.model.storeSession
        let relaunched = SyncModel(
            sync: sync.sync, live: session.live, requests: session.requests,
            keyTasks: session.keyTasks, copies: session.copies, gitHub: nil)
        XCTAssertEqual(relaunched.pillState, .paused(SyncWords.paused))
        XCTAssertFalse(relaunched.canSend)

        relaunched.acceptReplaced(keepChanges: true)
        await waitFor("the new history") { !relaunched.accepting }
        XCTAssertNil(relaunched.replaced)
        XCTAssertNil(sync.replaced, "Every model of the store hears of it")
        XCTAssertTrue(relaunched.canSend)
    }

    func testABackgroundCheckThatGotThroughClearsAnOlderFailedCheck() async throws {
        let fixture = try Fixture()
        let sync = try syncModel(fixture)
        let host = try XCTUnwrap(SimRemoteHandle.shared.host)
        host.setRepositoryNotFound(notFound: true)
        sync.check()
        await passPin(sync)
        await waitForTheEnd(sync)
        XCTAssertEqual(sync.failure?.kind, .repositoryGone)

        backgroundCheck(.upToDate, at: Date(timeIntervalSinceNow: -3_600), fixture)
        sync.cameForward()
        XCTAssertEqual(sync.failure?.kind, .repositoryGone, "That check came before the failure")

        backgroundCheck(.upToDate, at: Date(), fixture)
        sync.cameForward()
        XCTAssertNil(sync.failure)
        XCTAssertEqual(sync.pillState, .upToDate(checked: try XCTUnwrap(sync.lastChecked)))
    }

    func testABackgroundCheckThatFoundSomethingToDecideAlsoClearsAnOlderFailedCheck() async throws {
        let fixture = try Fixture()
        let sync = try syncModel(fixture)
        let host = try XCTUnwrap(SimRemoteHandle.shared.host)
        host.setRepositoryNotFound(notFound: true)
        sync.check()
        await passPin(sync)
        await waitForTheEnd(sync)

        backgroundCheck(.paused, at: Date(), fixture)
        sync.cameForward()
        XCTAssertNil(sync.failure)
        XCTAssertNil(sync.lastChecked, "The store is not as the server has it")
    }

    func testABackgroundCheckLeavesAFailedSendOnThePill() async throws {
        let fixture = try Fixture()
        let sync = try syncModel(fixture)
        SimRemoteHandle.shared.setRefusesPushes(true)
        defer { SimRemoteHandle.shared.setRefusesPushes(false) }
        try await fixture.add("refused.example", folder: "web")
        sync.start(.send)
        await passPin(sync)
        await waitForTheEnd(sync)

        backgroundCheck(.upToDate, at: Date(), fixture)
        sync.cameForward()
        XCTAssertEqual(sync.failure?.kind, .pushRefused)
    }

    /// What a background check that ended so leaves for the next open.
    private func backgroundCheck(_ outcome: BackgroundRun.Outcome, at: Date, _ fixture: Fixture) {
        addTeardownBlock { BackgroundRefresh.forgetLastRun() }
        if outcome == .upToDate {
            LastChecked.record(at, repoDir: fixture.model.storeSession.live.repoDir)
        }
        BackgroundRefresh.record(BackgroundRun(record: .init(at: at, outcome: outcome), changed: false, needsLook: false))
    }

    /// Commits a file named `name` to the git host. Commit times there are
    /// fixed, so the same files make the same history.
    private func addToHost(_ name: String) throws {
        let host = try XCTUnwrap(SimRemoteHandle.shared.host)
        _ = try host.commitFile(path: name, contents: Data("\(name)\n".utf8), message: "Add \(name).")
    }

    /// Serves another history on the git host's port: the fixture store and
    /// the file `name`.
    private func replaceHost(_ fixture: Fixture, adding name: String) throws {
        let sim = SimRemoteHandle.shared
        let port = try XCTUnwrap(sim.host?.port())
        // The host lets its port go once nothing holds it.
        sim.register(try SimRemote.start(key: fixture.key), key: fixture.key)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        sim.register(try SimRemote.serve(key: fixture.key, dir: dir.path, port: port), key: fixture.key)
        try addToHost(name)
    }
}

private extension SyncModel {
    /// The key sheet's stage, `nil` when the sheet is not following a task.
    var keyStage: KeySheetStage? {
        if case .key? = sheet?.mode { return keyTask.stage }
        return nil
    }
}
