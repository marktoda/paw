import XCTest

/// Re-encrypting a held-back change on the fixture store: another computer
/// gives `work/` a second key paw has the public half of
/// (`-pawSimRemoteChange secondKey`), a change saved in `work` is held
/// back by the send that pulls it, and once the new list is accepted
/// "Re-encrypt 1 change" opens it with the key, a touch, and encrypts it
/// for both.
final class HeldBackTests: PawUITestCase {
    // MARK: Helpers

    /// A change saved in `work`, then a send that pulls the second key's
    /// list and holds it back; the held-back screen with the new list
    /// accepted, offering "Re-encrypt 1 change".
    private func holdBackAChangeAndAcceptTheNewList() {
        launchFixture(extra: ["-pawSimRemoteChange", "secondKey"])
        addEntry("held.example", folder: "work")
        tap("sync-pill")
        expect("sync-sheet-done")
        tap("sync-send")
        passKeySheet(purpose: "Send 1 change", pin: true)
        let row = expect("sync-held-back")
        expectAbsent("sync-send", "A held-back change is never offered to send as it is")
        tapWhenHittable(row.buttons["error-action"].firstMatch, "The held-back row's Review")
        expect("held-back-held.example")
        expectLabel("held-back-should-be-for-held.example", contains: "Not accepted on this iPhone yet.")
        expectAbsent("held-back-reencrypt", "Nothing can be re-encrypted before the new list is accepted")
        tap("held-back-review-held.example")
        tap("recipients-accept")
        expectLabel("held-back-reencrypt", contains: "Re-encrypt 1 change")
    }

    // MARK: Tests

    func testReencryptingAHeldBackChangeLetsItBeSent() {
        holdBackAChangeAndAcceptTheNewList()
        snapshot("reencrypt-offered")
        tap("held-back-reencrypt")
        // The PIN is still held from the send.
        passKeySheet(purpose: "Re-encrypt 1 change", pin: false)
        // The sync sheet stays up, now offering to send it as it is.
        expectLabel("sync-send", contains: "Send 1 change")
        expectGone("sync-held-back")
        snapshot("reencrypted")
        tap("sync-sheet-done")
        expectGone("sync-sheet-done")
        expectLabel("sim-last-app-toast", contains: "Re-encrypted. Not sent yet.")
        expect("held-back-empty")
    }

    func testCancellingTheReencryptLeavesTheChangeHeldBack() {
        holdBackAChangeAndAcceptTheNewList()
        tap("held-back-reencrypt")
        expectLabel("key-sheet-purpose", contains: "Re-encrypt 1 change")
        // The PIN is still held from the send: the touch comes next.
        expect("touch-prompt")
        tap("key-sheet-cancel")
        expectGone("key-sheet-purpose")
        expect("held-back-held.example")
        expectLabel("held-back-reencrypt", contains: "Re-encrypt 1 change")
        expectEnabled("held-back-reencrypt", true)
    }
}
