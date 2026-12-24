import XCTest

/// The main screens in dark, for their pictures: setup's first screens,
/// Home, the key sheet, an entry, the sync sheet and the AutoFill list.
/// Nothing compares the pictures; they are looked at in the CI report.
/// What each screen does is tested in light, by the other classes.
final class DarkTests: PawUITestCase {
    func testTheMainScreensInDark() {
        launchSetup(appearance: "dark")
        setupToAddress(shots: true)
        snapshot("setup-address")
        app.terminate()

        launchFixture(appearance: "dark")
        snapshot("home")
        tap("folder-web")
        tap("entry-github.com")
        pinField()
        snapshot("key-sheet-pin")
        enterPin(Self.pin)
        expect("touch-prompt")
        snapshot("key-sheet-touch")
        tapSimulated("simulated-touch")
        expectLabel("entry-title", contains: "github.com")
        expectGone("key-sheet-purpose")
        snapshot("entry")
        goBack()
        goBack()

        // The pill checks with the key first (the PIN is held); once up to
        // date it opens the sync sheet.
        expectLabel("sync-pill", contains: "Updates need your key")
        tap("sync-pill")
        passKeySheet(purpose: "Update your store", pin: false)
        expectLabel("sync-pill", contains: "Up to date")
        tap("sync-pill")
        expect("sync-sheet-done")
        snapshot("sync-sheet")
        app.terminate()

        launchProvider(["-pawHostProvider", "https://github.com"], appearance: "dark")
        expect(row("web/github.com"))
        snapshot("autofill-list")
    }
}
