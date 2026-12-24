import XCTest

/// The background check with the GitHub sign-in. iOS never runs a
/// `BGAppRefreshTask` in the simulator, so `-pawSimBackgroundRefresh 1`
/// runs the task's body each time paw goes to the background. Against the
/// core's simulated GitHub (`-pawSimGitHub`); nothing talks to the real one.
final class BackgroundRefreshTests: PawUITestCase {
    func testABackgroundCheckBringsInARemoteChangeWithoutTheKey() {
        // A change waits on the server: `web/forum.example`.
        launchSetup(extra: [
            "-pawSimGitHub", "signedOut", "-pawSimRemoteChange", "add", "-pawSimBackgroundRefresh", "1",
        ])
        setUpThroughGitHub()
        expectText("folder-web", contains: "web, folder, 6 passwords")

        backgroundAndReturn()

        expectText("folder-web", contains: "web, folder, 7 passwords")
        waitForKeyTasksToEnd()
        expectAbsent("key-sheet-purpose", "A background check never asks for the key")
        expectAbsent("pin-field", "A background check never asks for the PIN")
        tap("folder-web")
        expect("entry-forum.example")
        goBack()
        tap("sync-pill")
        expect("sync-sheet")
        expectLabel("sync-background", contains: "Brought in changes")
        expectLabel("sync-last-checked", contains: "Just now")
        snapshot("sync-sheet-background")
    }
}
