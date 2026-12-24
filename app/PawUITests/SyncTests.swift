import XCTest

/// Sending and checking for changes on the fixture store (`-pawFixture 1`),
/// which syncs with the core's simulated git host. `-pawSimRemoteChange`
/// has another computer change the host before paw fetches; the sync
/// sheet's simulator section changes it by hand. The hidden element
/// `sim-remote-summary` says the host's tip and how many logins it saw.
final class SyncTests: PawUITestCase {
    // MARK: Helpers

    private func launch(appearance: String = "light", extra: [String] = []) {
        launchFixture(appearance: appearance, extra: extra)
        expect("sync-pill")
    }

    /// As everywhere, and clear of the sync sheet's Send and Check, which
    /// stay pinned under its list: a row scrolled beneath them would give
    /// them its tap.
    override func tap(_ identifier: String, on screen: String? = nil,
                      file: StaticString = #filePath, line: UInt = #line) {
        let found = scrollTo(identifier, on: screen, file: file, line: line)
        var swipes = 0
        while swipes < 4 && underSyncActions(found, identifier) {
            app.swipeUp()
            swipes += 1
            waitUntilStill(found)
        }
        found.tap()
    }

    /// Whether the element is under the sync sheet's pinned buttons. One
    /// look when the sheet is not up.
    private func underSyncActions(_ found: XCUIElement, _ identifier: String) -> Bool {
        if identifier == "sync-send" || identifier == "sync-check" { return false }
        let buttons = app.buttons.matching(
            NSPredicate(format: "identifier == %@ OR identifier == %@", "sync-send", "sync-check"))
        let count = buttons.count
        guard count > 0 else { return false }
        let bottom = found.frame.maxY
        for index in 0..<count where bottom > buttons.element(boundBy: index).frame.minY {
            return true
        }
        return false
    }

    /// The action button of the inline row `container` (an `ErrorRow`).
    private func tapAction(in container: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = expect(container, file: file, line: line).buttons["error-action"].firstMatch
        tapWhenHittable(button, "\"\(container)\"'s action", file: file, line: line)
    }

    /// The tip and logins of the simulated host, as the debug element says.
    private var remote: String {
        let found = element("sim-remote-summary")
        _ = waitToExist(found, timeout: Self.patience)
        return found.label
    }

    /// Waits until the simulated host's tip and logins are no longer `before`.
    private func expectRemoteMoved(from before: String, _ message: String,
                                   file: StaticString = #filePath, line: UInt = #line) {
        if !waitUntil(timeout: Self.patience, { remote != before }) {
            XCTFail("\(message): it still says \"\(before)\"", file: file, line: line)
        }
    }

    /// Home's pill, then the sync sheet.
    private func openSyncSheet() {
        tap("sync-pill")
        expect("sync-sheet-done")
    }

    // MARK: Sending

    /// That a second send asks for no PIN is SyncModelTests.
    func testSendingAsksForThePinEmptiesTheListAndMovesTheRemote() {
        launch()
        expectLabel("sync-pill", contains: "Updates need your key")
        snapshot("pill-needs-key-light")
        let before = remote

        addEntry("sent.example", folder: "web")
        expectLabel("unpushed-banner", contains: "1 change not sent")
        snapshot("pill-not-sent-light")
        tap("unpushed-banner")
        expect("unpushed-send")
        snapshot("unpushed-send-light")
        tap("unpushed-send")
        passKeySheet(purpose: "Send 1 change", pin: true)
        expectLabel("sim-last-app-toast", contains: "Sent")
        expectGone("unpushed-count")
        expectGone("unpushed-send")
        snapshot("unpushed-after-send-light")
        goBack()
        expectLabel("sync-pill", contains: "Up to date")
        expectRemoteMoved(from: before, "The simulated host's tip should have moved")
        snapshot("pill-up-to-date-light")
        expectGone(element("unpushed-banner"), "Nothing should be waiting")
    }

    func testADroppedConnectionOffersARetryThatSucceeds() {
        launch(extra: ["-pawSimRemoteChange", "add", "-pawSimRemoteDrop", "1"])
        tap("sync-pill")
        passKeySheet(purpose: "Update your store", pin: true)
        expect("sync-failure")
        snapshot("dropped")
        tapAction(in: "sync-failure")
        passKeySheet(purpose: "Update your store", pin: false)
        expect("sync-added-forum.example")
        expectLabel("sync-pill", contains: "Up to date")
    }

    // MARK: Checking for changes

    func testCheckingForChangesNamesARemoteAdditionThatOpensWithTheKey() {
        launch(extra: ["-pawSimRemoteChange", "add"])
        tap("sync-pill")
        passKeySheet(purpose: "Update your store", pin: true)
        expectLabel("sync-summary-title", contains: "1 password changed on your other devices")
        expect("sync-added-forum.example")
        snapshot("summary-added")
        tap("sync-added-forum.example")
        passKeySheet(purpose: "Open forum.example", pin: false)
        expectLabel("entry-title", contains: "forum.example")
        goBack()
        tap("sync-summary-dismiss")
        expectGone("sync-summary-title")
    }

    func testARemoteEditEndsTheFaceIDCopyOfThatEntry() {
        launch(extra: ["-pawSimRemoteChange", "edit"])
        tap("folder-web")
        tap("entry-news.ycombinator.com")
        passKeySheet(purpose: "Open news.ycombinator.com", pin: true)
        expectLabel("entry-title", contains: "news.ycombinator.com")
        goBack()
        goBack()
        expect("face-id-news.ycombinator.com")
        tap("sync-pill")
        passKeySheet(purpose: "Update your store", pin: false)
        expect("sync-changed-news.ycombinator.com")
        expectGone("face-id-news.ycombinator.com")
        expectLabel("sync-summary-ended-copies", contains: "news.ycombinator.com")
        snapshot("face-id-copy-ended")
    }

    func testBothSidesEditingOneEntryKeepsBothAndListsThem() {
        launch(extra: ["-pawSimRemoteChange", "conflict"])
        tap("folder-web")
        tap("entry-example.com")
        passKeySheet(purpose: "Open example.com", pin: true)
        expectLabel("entry-title", contains: "example.com")
        tap("entry-edit")
        type("Edited-here-7", into: "form-password")
        tap("form-save")
        expectGone("form-save")
        goBack()
        goBack()
        openSyncSheet()
        tap("sync-send")
        passKeySheet(purpose: "Send 1 change", pin: false)
        expectLabel("sync-summary-title", contains: "Two versions of example.com were kept")
        expectLabel("sync-kept-both-example.com", contains: "Both versions were kept")
        expect("sync-kept-both-remote-example.com")
        expect("sync-kept-both-local-example.com")
        snapshot("kept-both")
        tap("folder-web")
        expect("entry-example.com")
        let copies = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "entry-example.com (from this iPhone"))
        XCTAssertTrue(waitToExist(copies.firstMatch, timeout: Self.patience),
                      "This iPhone's version should be listed beside it")
    }

    // MARK: What a sync can't do by itself

    func testARefusedRemoteIsExplainedAndTheQueueIsKept() {
        launch(extra: ["-pawSimRemoteChange", "link"])
        addEntry("kept.example", folder: "web")
        tap("unpushed-banner")
        tap("unpushed-send")
        passKeySheet(purpose: "Send 1 change", pin: true)
        expect("sync-refused-remote")
        snapshot("refused-remote-sheet")
        tapAction(in: "sync-refused-remote")
        expectLabel("refused-path", contains: "Web")
        snapshot("refused-remote-screen")
        goBack()
        expectLabel("unpushed-count", contains: "1 change")
        goBack()
        expectLabel("sync-pill", contains: "Sync paused")
    }

    func testReplacedHistoryIsExplainedAndKeepsTheChangesWhenAsked() {
        replaceHistoryWithAChangeWaiting()
        snapshot("replaced-screen")
        tap("replaced-not-now")
        expectGone("replaced-intro")
        expectLabel("sync-pill", contains: "Sync paused")
        snapshot("replaced-paused")
        openSyncSheet()
        tapAction(in: "sync-replaced")
        expect("replaced-intro")
        tap("replaced-keep")
        expectGone("replaced-intro")
        expectLabel("unpushed-banner", contains: "1 change not sent")
        expect("sync-added-new-history-1")

        let before = remote
        openSyncSheet()
        tap("sync-send")
        passKeySheet(purpose: "Send 1 change", pin: false)
        expectLabel("sync-pill", contains: "Up to date")
        expectRemoteMoved(from: before, "The send should have moved the tip")
    }

    func testReplacedHistoryDiscardsTheChangesOnlyAfterAConfirm() {
        replaceHistoryWithAChangeWaiting()
        tap("replaced-discard-button")
        expectLabel("replaced-discard-question", contains: "Discard 1 change?")
        snapshot("replaced-discard-confirm")
        tap("replaced-discard-cancel")
        expect("replaced-discard-button")
        tap("replaced-discard-button")
        tap("replaced-discard-confirm")
        expectGone("replaced-intro")
        expectGone("unpushed-banner")
        expectLabel("sync-pill", contains: "Up to date")
    }

    /// A change waiting, the history replaced on the host, then a send:
    /// paw stops and the careful screen is up.
    private func replaceHistoryWithAChangeWaiting() {
        launch(extra: ["-pawSimRemoteChange", "rewrite"])
        addEntry("waiting.example", folder: "web")
        openSyncSheet()
        showSimulatorControls()
        tap("sim-remote-rewrite")
        expectLabel("sim-remote-status", contains: "Replaced the history.")
        tap("sync-sheet-done")
        expectGone("sync-sheet-done")
        openSyncSheet()
        tap("sync-send")
        passKeySheet(purpose: "Send 1 change", pin: true)
        expect("sync-replaced")
        expectAbsent("sync-send", "Nothing is sent onto a replaced history before the person chooses")
        snapshot("replaced-sheet")
        tapAction(in: "sync-replaced")
        expect("replaced-intro")
        expectLabel("replaced-unpushed", contains: "Your 1 change not sent yet")
    }
}
